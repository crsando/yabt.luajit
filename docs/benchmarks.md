# 压测记录

新的测量追加到后面，不要覆盖旧记录。

## 2026-11-05：tick 进入策略的方式、actor 开销

**环境**：Apple M4 Max（16 核）、51G 内存；LuaJIT 2.1.1793383622 arm64；service.lua `4bfc5a9`。
**数据**：2025-09 共 22 天、11,690,866 tick、714M `.ybt`，page cache 已预热。

**复现**：

```bash
make sample              # 导出 202509 到 .cache/ticks
make bench
```

### 单 VM 回放（`bench/replay.lua`，3 遍取最快）

| 场景 | tick 数 | 耗时 | 速度 |
|---|---|---|---|
| A 单合约段、指针循环、内联 EMA（上限） | 2,321,955 | 0.005s | 433 M/s |
| B 28 合约 k 路归并 + `on_tick(cdata)` + 每合约 EMA | 11,690,866 | 0.518s | **22.55 M/s** |
| C 只归并 IF+IM + `on_tick(cdata)` | 4,431,283 | 0.127s | 34.99 M/s |
| D B + 每 tick 检查 4 张挂单 | 11,690,866 | 0.572s | 20.45 M/s |
| E B 但每 tick 转成 Lua table | 11,690,866 | 0.628s | 18.62 M/s |
| A，`-joff` | 2,321,955 | 0.196s | 11.86 M/s |
| B，`-joff` | 11,690,866 | 20.252s | 0.58 M/s |

- B 就是引擎的上限，不含时间片分组、market 更新和撮合。
- E 不能说明 table 便宜：这里的 table 没有逃逸，很可能被 allocation sinking 消除了。真实策略把 tick 传到别处时不会这么好看。
- JIT 开和关差 39 倍，所以热路径上的 trace abort 比什么都贵。

### service.lua 消息（`bench/actor.lua`，真实墙钟，20250902 一天的数据）

| 场景 | 数量 | 耗时 | 速度 |
|---|---|---|---|
| `call` 往返，一个数字 | 200,000 | 1.560s | 0.128 M/s（7.8µs） |
| `call` 往返，tick table（逐 tick lock-step） | 200,000 | 1.873s | **0.107 M/s**（9.4µs） |
| `send` tick table + 定期等清空（不 lock-step） | 500,000 | 0.402s | 1.244 M/s |
| `call` 零拷贝批量，1 tick/消息 | 200,000 | 1.610s | 0.124 M/s |
| `call` 零拷贝批量，16 tick/消息 | 1,600,000 | 0.808s | 1.98 M/s |
| `call` 零拷贝批量，256 tick/消息 | 4,202,496 | 0.141s | 29.8 M/s |
| `call` 零拷贝批量，4096 tick/消息 | 4,194,304 | 0.017s | 243 M/s |

- 零拷贝批量的 worker 只算 EMA，不做归并，所以和表一的 B 不能直接比，只能说明消息开销可以被批量摊薄。
- service.lua 的 RPC 本身不慢（7.8µs 的跨线程往返），只是 tick 频率下放不下。

### 复测与 trace 检查

同一天第二次运行：B 21.96 M/s，lock-step 0.107 M/s，波动约 3%。

`luajit -jv` 的 abort 记录长这样：`[TRACE --- file:line -- 原因]`，统计时 grep `TRACE ---`，不要 grep `abort`。这次看到的 abort 有 `NYI: bytecode FNEW`（`replay.lua:93`，每个文件新建 closure）、`NYI: bytecode UCLO`（`tickfile.lua:117`）和 `leaving loop in root trace`。前两种发生在按文件切换的初始化路径上，不是每 tick 都发生，但说明**热路径上建闭包就会打断 trace**。

### 结论

全部 4.74 亿 tick：单 VM 约 21 秒，逐 tick lock-step 约 74 分钟。→ tick 主循环留在单 VM，actor 用在粗粒度，见 [design.md §2](design.md#2-核心决定)。

## 2026-12-17：M2 完整引擎（R1–R8 修复后）全年验收与 JIT 核查

**版本**：`yabt.luajit` `78a7628` + `sibyl.luajit` `1ef414d`（含 `day_end` 不盘后重试修正）。
**数据**：2025-09 样本（`bench-replay`）与 2025 全年 IM.main（243 交易日 + 13 天暖机，7,232,719 ticks）。

| 场景 | tick 数 | 耗时 | 速度 | 备注 |
|---|---:|---:|---:|---|
| `bench/replay.lua` B（全市场 28 合约归并） | 11,690,866 | 0.559s | **20.90 M/s** | 稳态复测 |
| `bench/replay.lua` D（B + 4 挂单） | 11,690,866 | 0.622s | **18.80 M/s** | 稳态复测 |
| `examples/run_demo.lua` 2025 全年 IM（完整引擎 + 15m/60m K线 + EMA + 换月重暖机） | 7,232,719 | 3.112s（热盘）/ ~2.0s（`-jp` 二次热盘） | **2.3–3.6 M/s** | 含 256 个日文件 mmap 开闭与落盘 |
| `examples/run_demo.lua` 2025-09 13 日（`-joff`） | 765,069 | 1.873s | 0.41 M/s | JIT 关闭对照 |

- `luajit -jp=vf` 采样结果（2025 全年 IM）：**92% Compiled**、5% JIT Compiler、3% C code（`open`/`close`）、**0% Interpreted / 0% GC**。
- `luajit -jv` 仅见按日切换/初始化路径上的少量 `FNEW`/`UCLO` 与短循环退出，单合约热路径 `feed.lua:185` 稳定编译为根 trace。
