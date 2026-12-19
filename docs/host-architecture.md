# yabt 回测宿主架构与设计取舍（接入 `sibyl.luajit`）

> **状态**：v0.2（M2 最小闭环已落地并验收，2026-12-17）。
> **关联文档**：[docs/design.md](design.md)、[docs/plan.md](plan.md)、[docs/execution-model.md](execution-model.md)、[sibyl/docs/design.md](../../sibyl.luajit/docs/design.md)、[sibyl/docs/time.md](../../sibyl.luajit/docs/time.md)、[sibyl/docs/data-format.md](../../sibyl.luajit/docs/data-format.md)。

---

## 1. 职责边界：`sibyl.luajit` vs `yabt.luajit`

随着领域层独立成 [sibyl.luajit](../../sibyl.luajit)，`yabt.luajit` 不再重复实现标的规则、K 线合成、指标计算或策略上下文，而是聚焦为**单 VM 极速回测宿主**：

```text
用户 Strategy / Bot（require "sibyl"）
        │
        ▼  bot:start / get_plan / begin_warmup / on_slice / on_roll / drain_actions
yabt.luajit（纯回测宿主，零领域逻辑重复）
  ├── config.lua      全局默认配置（~/.yabt.luajit/config.lua，默认 ~/data/yabt/{ticks,runs}）
  ├── tickfile.lua    mmap 零拷贝读 .ybt（直接复用 sibyl_tick_t 64B）
  ├── feed.lua        多日多合约 k 路归并（支持 ~/ 路径展开）+ 暖机切片 + O(1) 收盘 OI/成交量候选提取
  ├── clock.lua       虚拟时钟 + 确定性最小堆（K线兜底收线 / 定时器 / 延迟回报）
  ├── sim/broker.lua  阶段一模拟撮合（对手价 + 滑点 + latency_ms > 0，CTP 回报顺序）
  ├── portfolio.lua   简化账本（持仓、均价成本、已实现/浮盈、手续费、日频快照）
  ├── engine.lua      严格按 5 步时间片顺序驱动 sibyl Bot
  └── runner.lua      yabt.run(cfg) 统一入口、默认 runs_dir 自动归档（latest + index.jsonl）与 print_summary
```

---

## 2. 两项核心设计取舍

### 2.1 日期与时间：内部两轨制，边界兼容 ISO 字符串

完整说明见 [sibyl/docs/time.md](../../sibyl.luajit/docs/time.md)：

- **交易日（Trading Day）**：内部统一为 `YYYYMMDD` 整数（Lua `number` / FFI `int32_t`，如 `20250701`）。
  - **为什么不用字符串**：避免 `"2025-07-01"` 与 CTP `"20250701"` 混用导致静默不等，且 4 字节 FFI 结构体无需字符串分配；
  - **为什么不用 `int64_t` 时间戳**：LuaJIT 的 `int64_t`（`cdata`）按对象地址而非数值哈希，不能直接做 Lua table key（如 `dominant[day]` 会返回 `nil`），且交易日是日历标签而非物理瞬间（夜盘交易日早于自然日零点），并存在 UTC vs UTC+8 的 8 小时歧义；
  - **边界体验**：配置入口（`from`/`to`）通过 `sibyl.time.parse_day` 同时兼容 `20250701`、`"20250701"`、`"2025-07-01"`；落盘给人和 Python/pandas 看的 `daily.csv` / `manifest.json` 格式化为 `"2025-07-01"`。
- **物理时刻 / 时长**：内部统一为 UTC epoch 微秒 `int64_t`（`ts_us`），固定按北京时间（`UTC+8`）纯整数换算，禁用 `os.date`，100% 跨平台确定性。

### 2.2 主连合约 `IM.main`：品种默认换月规则 + Bot 决策 + 宿主双腿加载

- **禁止在数据层拼接物理“主连 tick 文件”**：换月日当天需要同时用旧合约真实盘口平旧仓、新合约真实盘口开新仓（若旧合约封板平不掉，次日仍需跟踪旧合约盘口）。`.ybt` 中永远只存真实具体合约 tick。
- **不再维护外部 `dominant.csv`，换月决策回归 Executor 层**：
  - **`sibyl.instruments`** 为每个品种维护只读的默认 `roll` 特征元数据（如中金所股指与国债默认 `by = "oi"`、`monotonic = true`、`major = { 3, 6, 9, 12 }`，以及按自然日计算的 `days_before_expiry` 兜底阈值）；无 `major` 的品种按全部合约的 OI 正常切换；
  - **`Executor:select_contract(ctx, logical_inst, day, candidates)`** 负责根据上日收盘 `candidates`（回测由 `yabt` 从 `D-1.ybt` O(1) 提取，实盘由盘前行情查询提供）选出当日具体合约；`templates/simple_executor.lua` 提供默认 OI + `major` 实现，实盘自定义 Executor 可自由覆盖；
  - **`yabt` 宿主层** 每天加载 `今日活跃合约 ∪ 持仓/在途旧合约`；缺少 `T-1` 候选且未传 `initial_contracts` 时默认跳过首日仅采集收盘连续竞价候选（杜绝首日未来函数）；换月日默认按 `roll_rehydrate = true` 先绑定新合约并用其自身近 `W` 天历史重暖机，再触发 `bot:on_roll`（彻底消除 200+ 点贴水假跳空，策略在 `on_roll` 内即可读到新合约指标；也可配 `roll_rehydrate = false` 做裸拼接对照）。

---

## 3. 时间片主循环顺序（`engine.lua`）

每个时间片 `T` 严格遵守确定性顺序（无 `pairs` 遍历）：

1. **触发 `< T` 的堆事件**（按 `(ts_us, kind_priority, seq)` 升序）：
   - `ORDER_CANCEL`（撤单到达独立事件：无后续行情也能按时撤单，早于快照到达优先于该快照成交）
   - `ORDER_EVENT`（延迟回报：`on_order` 先于 `on_fill`，同步事件时间）
   - `BAR_FLUSH`（K 线兜底收线：`bot:flush_bars(ev_ts)`）
   - `TIMER`（策略 / Bot 定时器：`bot:on_timer(owner, tag, ev_ts)`）
   - 每次回调后立即排空 `bot:drain_actions()` 并入队。
2. **撮合检查（`SimBroker:match_slice(T, entries)`）**：
   - 仅撮合 `arrive_ts <= T` 且该合约在时间片 `T` 有连续竞价 tick（`flags & 7 == 0`）的在途单；
   - 对手价为 `0`（封板）绝不成交；
   - 阶段一默认 `book_size = false`（无条件全成 + `slippage_ticks` 滑点），支持配成 `book_size = true` 限制为盘口一档量；
   - 生成的回报按 `T + response_latency` 入堆（默认 `response_latency = 0` 即在步骤 4 紧随时间片 `T` 送达，可配正值模拟下行回报延迟）。
3. **推行情切片**：`bot:on_slice(T, entries)`（Bot 容器内部依次完成：更新截面 → K 线与指标 → `Strategy:on_bar/on_tick` → `Executor:on_target_change/on_tick`）。
4. **触发 `== T` 的堆事件**（让整点定时器和同刻回报能看到 `T` 的完整截面），并排空新动作。
5. **排空 `bot:drain_actions()`**：
   - 委托/撤单赋 `arrive_ts = T + entry_latency`（启动强制校验 `entry_latency > 0`，杜绝同快照成交）；
   - `set_timer` / `cancel_timer` 写入 `clock`；
   - 同步 `bot:next_close_ts()` 到 `clock`。

### 暖机与 mmap 内存安全

- `day < from_day` 期间：`bot:begin_warmup()`，仅推进 `on_day_begin` / `on_slice` / `flush_bars` / `on_day_end`（以及主力切换绑定），不撮合、不记账；
- 每日 `on_day_end(day)` 结束后、关闭当天 `.ybt` mmap 文件前，调用 `bot:clear_quotes()` 清除当天 `const sibyl_tick_t *` 引用，杜绝跨日悬垂指针。

---

## 4. 阶段一简化口径（M2 最小闭环）

- **撮合**：主动吃单（IOC/FAK/GFD 吃单），`latency_ms > 0`（默认 `500`）、`slippage_ticks`（默认 `1`，按 `sibyl.instruments` 查当日 `tick_size`）、`book_size`（默认 `false`，可选 `true`）；GFD 未成单日终自动撤单。
- **账本**：净持仓、加权均价成本、已实现盈亏、按日终最后有效价（`last > 0`）盯市的浮动盈亏、按品种配置的单边费率（`rate` 按成交额或 `per_lot` 按手）；保证金冻结与官方/VWAP 结算价留到 M3。
- **默认配置与自动归档**：未传 `data_dir`/`out_dir` 时自动读取 `~/.yabt.luajit/config.lua`（不存在则默认 `~/data/yabt/ticks` 与 `~/data/yabt/runs`，均支持 `~/` 展开）；默认按 `runs_dir/YYYY-MM-DD/HHMMSS-<bot>-<8位短哈希>/` 输出 4 份确定性文件并维护 `latest` 软链与 `index.jsonl` 试验台账；显式传 `out_dir = "path"` 写到指定目录，传 `save = false` / `out_dir = false` 则纯内存运行（适合单测与扫参）。内置 `yabt.print_summary(res)` 与通用 CLI `tools/run.lua`（`argparse`）。
