# yabt WebUI

基于 FastAPI + Uvicorn 的只读回测结果查看与逐笔审计工作台，零前端构建工具。

## 启动

使用 `uv` 管理和运行 Python（见根目录 [pyproject.toml](../pyproject.toml)，已注册 `yabt-webui` 命令）：

```bash
make web
# 或直接调用脚本命令并自定义目录、监听地址与端口：
uv run yabt-webui --runs-dir ~/data/yabt/runs --data-dir ~/data/yabt/ticks --host 0.0.0.0 --port 8765
```

默认监听 `0.0.0.0:8765`（允许局域网访问；如需仅限本机请加 `--host 127.0.0.1`），自动读取 `~/.yabt.luajit/config.lua` 中的 `runs_dir` 和 `data_dir`（不存在时默认 `~/data/yabt/runs` 与 `~/data/yabt/ticks`）。接口文档可访问 `/docs`。

## 主要功能

- **试验台账与多运行对比**：读取 `index.jsonl`（兼容未登记子目录）并标记 `latest`；勾选 2–6 次运行可同图对比归一化净值，自动提取 `manifest.json` 配置差异。
- **概览**：核心 KPI、联动净值/水下回撤双图（标注换月日）、日度盈亏分布、月度收益表、主连换月双腿摩擦明细。
- **按合约分段 K 线复盘**：按真实合约分段展示真实价格（避免近远月贴水断层），后端调用 `webui/export_bars.lua` 复用 `sibyl.bars` 同口径合成 K 线，浅灰标出暖机/重暖机区间并打点标注买卖与换月成交；点击成交行自动定位到对应 K 线。
- **成交审计**：Python 独立从 `trades.csv` 重建持仓、手续费与已实现盈亏并与 `manifest.json` 逐分核对，同时检查信号→成交延迟、实测滑点与同品种合仓敞口。
- **委托链路与复现配置**：按状态/原因筛选异常委托，结构化展示 `manifest.json`。

## 文件说明

| 文件 | 职责 |
|---|---|
| `webui/server.py` | FastAPI + Uvicorn 服务端，提供只读 JSON API、静态资源托管与 K 线 LRU 缓存 |
| `webui/data.py` | 读取 `runs/`、独立账本核对、KPI 计算、换月识别、多运行配置 diff |
| `webui/export_bars.lua` | 复用 `yabt.feed` + `sibyl.bars` 同口径合成单合约 K 线 JSON |
| `webui/static/` | 原生 `index.html`、`style.css`、`app.js` 与离线版 Lightweight Charts v4.2.3 |
| `webui/test_webui.py` | 离线单元测试与 HTTP 接口集成测试（已纳入 `make test`） |
