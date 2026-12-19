LUAJIT ?= luajit
UV ?= uv
PREFIX ?= /usr/local
LUA_DIR := $(DESTDIR)$(PREFIX)/share/lua/5.1
SAMPLE_MONTH ?= 202509
CACHE ?= .cache/ticks
SAMPLE_DAY ?= 20250902

SIBYL_LUA ?= ../sibyl.luajit/lua

export LUA_PATH := lua/?.lua;lua/?/init.lua;$(SIBYL_LUA)/?.lua;$(SIBYL_LUA)/?/init.lua;tests/?.lua;./?.lua;;

.PHONY: test install uninstall sample demo dual-ma web bench bench-replay bench-actor clean help

help:
	@echo "make test      离线测试（Lua 引擎 + WebUI）"
	@echo "make install   安装纯 Lua 模块到 $(LUA_DIR)/yabt"
	@echo "make uninstall 卸载 $(LUA_DIR)/yabt"
	@echo "make sample    导出 $(SAMPLE_MONTH) 到 $(CACHE)"
	@echo "make demo      运行示例策略回测（ema_trend，IM.main 真实 tick）"
	@echo "make dual-ma   运行简单双均线策略回测（dual_ma，便于核对引擎）"
	@echo "make web       启动只读 WebUI（http://0.0.0.0:8765，允许局域网访问）"
	@echo "make bench     压测（先 make sample）"
	@echo "make clean     删除 .cache"

install:
	mkdir -p $(LUA_DIR)/yabt
	cp -R lua/yabt/. $(LUA_DIR)/yabt/

uninstall:
	rm -rf $(LUA_DIR)/yabt

test:
	@for f in tests/*_test.lua; do \
		echo "==> $$f"; \
		$(LUAJIT) "$$f" || exit 1; \
	done
	@echo "==> webui/test_webui.py"
	$(UV) run python -m unittest webui/test_webui.py

sample:
	tools/export_ticks.py --month $(SAMPLE_MONTH) --out $(CACHE)

demo:
	$(LUAJIT) examples/run_demo.lua

dual-ma:
	$(LUAJIT) examples/dual_ma.lua

web:
	$(UV) run python -m webui.server

bench: bench-replay bench-actor

bench-replay:
	$(LUAJIT) bench/replay.lua $(CACHE)

bench-actor:
	SERVICE_LOG_LEVEL=warn $(LUAJIT) bench/actor.lua $(CACHE)/CFFEX/$(shell echo $(SAMPLE_DAY) | cut -c1-4)/$(SAMPLE_DAY).ybt

clean:
	rm -rf .cache
