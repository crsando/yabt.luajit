# AGENT.md

给在本仓库工作的人和 agent 看的工作约定。先读这里，再读 [docs/design.md](docs/design.md) 和 [docs/plan.md](docs/plan.md)。

## 项目是什么

yabt（Yet Another Back-Tester）：LuaJIT 写的国内 CTP 期货回测引擎，tick 驱动，面向 5 分钟到 1 小时的 swing 策略，策略代码在回测和实盘之间共用。当前进度看 [docs/plan.md](docs/plan.md)。

相关项目（**只读，不要改**；需要它们改动时写进 design.md §7.3，由用户决定）：

- `~/src/ctp.luajit`：实盘行情和交易
- `~/src/service.lua`：actor 运行时
- `~/src/kline`：tick 清洗，数据在 `~/data/kline`（只读）

## 常用命令

```bash
make test        # 离线测试，不依赖 ~/data
make sample      # 导出 2025-09 到 .cache/ticks（约 714M）
make bench       # 压测，需要先 make sample
```

## 铁律

这些规则都是回测可信度的底线，违反了结果就不能信。

1. **无未来函数。** 策略只能经 `on_tick` 参数和 `ctx` 拿行情。`entry_latency` 必须大于 0，产生信号的那个快照不能成交。
2. **确定性。** 同样输入和配置，`trades.csv` 字节相同。影响结果的路径上**禁止 `pairs` 遍历**（已实测每次运行顺序不同），禁止读真实时间，随机数只用记录在 manifest 里的种子。
3. **不虚构流动性。** 盘口价为 0 就是没有对手盘，不前填。同一份盘口量不能用两次。
4. **事件顺序**按 [design.md §5](docs/design.md#5-时间与事件顺序)，不要为了方便调整。时间正好等于 T 的定时器在 T 的策略回调之后触发；`ctx` 的下单只进队列，不直接调柜台。
5. **账目用独立方式验证。** 测试的 expected 由手工算出或由另一份独立实现算出，不能由被测代码生成。
6. **近似必须标记。** 结算价是估算的就写 `estimated`；缺数据就说缺，不用默认值悄悄顶替。
7. **费用和保证金必须显式配置。** 配置里漏了某个品种的费率就报错，不默认为 0。

## 性能约定

- 热路径是 `feed → engine → on_tick`：tick 用 FFI 指针，不建 table、不建闭包、不用字符串拼接，每合约状态用按编号索引的数组。
- 改了热路径就跑 `make bench`，结果有变化追加到 [docs/benchmarks.md](docs/benchmarks.md)。用 `luajit -jv` 检查 trace abort（grep `TRACE ---`）。JIT 关闭时慢 39 倍，一个 NYI 就可能毁掉性能。
- 协程不进 `on_tick`（trace 不能跨 resume/yield）。
- C 只在压测证明必要时才写，先记录 before/after。

## 改动规则

- **格式同步**：`yabt_tick_t` 的定义在 `lua/yabt/tickfile.lua` 和 `tools/export_ticks.py` 两处，改一处必须改另一处并提升版本号。
- **依赖边界**：`lua/yabt/` 里只有 `live/` 和 `pool.lua` 可以 `require "service"` 或 `require "ctp"`。引擎和策略不能依赖它们。
- **实盘相关**：任何可能发出真实报单的代码，运行前都要用户明确确认。凭据在 `~/.ctp.luajit/accounts.lua`，不要读取内容，不要写进仓库和日志。
- 数据、缓存、运行产物不进 git（`.cache/`、`runs/`）。

## 代码风格

跟 ctp.luajit、service.lua 保持一致：

- LuaJIT 2.1（Lua 5.1 语义），4 空格缩进，模块返回 `local M = {}`。
- 文件开头注释说清楚这个模块干什么、怎么用。
- 注释写为什么，不写做了什么；中文。
- 纯函数优先，方便离线测试。
- 错误：编程错误用 `error`/`assert`；运行时可预期的失败返回 `nil, err`。

## 测试

- 每个模块配离线测试，放 `tests/`，测试用小的手工数据，不依赖 `~/data`。
- 依赖真实数据的检查放 `tools/`（比如 `verify_ticks.py`），不进 `make test`。
- 修 bug 先写能复现的测试。
- **汇报时说清实际验证了什么**：跑了哪些命令、结果如何；没验证的就说没验证。

## 文档

- [docs/design.md](docs/design.md)：架构和决定。决定变了就更新，并写明原因。
- [docs/execution-model.md](docs/execution-model.md)：成交和账户语义。**改撮合行为必须同步改这里。**
- [docs/data.md](docs/data.md)：数据格式、数据实测。
- [docs/bars.md](docs/bars.md)：K 线区间、标签、对齐和 1 分钟源的规范。**改 K 线合成必须同步改这里。**
- [docs/plan.md](docs/plan.md)：里程碑，完成就打勾。
- [docs/benchmarks.md](docs/benchmarks.md)：压测记录，只追加。
- [docs/references.md](docs/references.md)、[docs/research-engines.md](docs/research-engines.md)、[docs/research-nautilus.md](docs/research-nautilus.md)、[docs/research-bars.md](docs/research-bars.md)：参考资料。引用外部规则要标明来源和核实状态。

事实、推断、未验证要分清楚。

## 已知的坑

- `tick.sym` 是**当天文件内**的编号，每天不同。跨日状态要按 `inst` 记。
- 中金所同一天所有合约时间戳相同，相位每天可能不同（100/600、400/900、0/500；实盘 300/800），不要依赖毫秒值。
- 清洗数据里 NULL 价格在 `.ybt` 中是 0。
- 收盘后快照可能带持仓调整（kline 02 §2.1），统计持仓量只用连续竞价（`flags & 7 == 0`）。
- TS 最小变动价位 20231107 从 0.005 改为 0.002；IM 上市 20220722，TL 上市 20230421。
- 国债到期合约最后交易日 11:30 收盘。
- service.lua：`call` 没有超时；每个 pool 最多 32 个 service 且 ID 不复用；idle hook 出错会停止 service。
- `S.place` 下单前有两次走 1 次/秒流控的查询，可能多等 1–2 秒。swing 可以接受，但 `latency_ms` 不能设得过小。
- 暂时不区分平今平昨手续费，别把这当成真实成本结论。
