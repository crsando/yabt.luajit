LUAJIT ?= luajit
SAMPLE_MONTH ?= 202509
CACHE ?= .cache/ticks
SAMPLE_DAY ?= 20250902

SIBYL_LUA ?= ../sibyl.luajit/lua

export LUA_PATH := lua/?.lua;lua/?/init.lua;$(SIBYL_LUA)/?.lua;$(SIBYL_LUA)/?/init.lua;tests/?.lua;./?.lua;;

.PHONY: test sample demo dual-ma bench bench-replay bench-actor clean help

help:
	@echo "make test      离线测试"
	@echo "make sample    导出 $(SAMPLE_MONTH) 到 $(CACHE)"
	@echo "make demo      运行示例策略回测（ema_trend，IM.main 真实 tick）"
	@echo "make dual-ma   运行简单双均线策略回测（dual_ma，便于核对引擎）"
	@echo "make bench     压测（先 make sample）"
	@echo "make clean     删除 .cache"

test:
	@for f in tests/*_test.lua; do \
		echo "==> $$f"; \
		$(LUAJIT) "$$f" || exit 1; \
	done

sample:
	tools/export_ticks.py --month $(SAMPLE_MONTH) --out $(CACHE)

demo:
	@test -d $(CACHE)/CFFEX/2025 || $(MAKE) sample
	$(LUAJIT) examples/run_demo.lua

dual-ma:
	@test -d $(HOME)/data/yabt/ticks/CFFEX/2025 || test -d $(CACHE)/CFFEX/2025 || $(MAKE) sample
	$(LUAJIT) examples/run_dual_ma.lua

bench: bench-replay bench-actor

bench-replay:
	$(LUAJIT) bench/replay.lua $(CACHE)

bench-actor:
	SERVICE_LOG_LEVEL=warn $(LUAJIT) bench/actor.lua $(CACHE)/CFFEX/$(shell echo $(SAMPLE_DAY) | cut -c1-4)/$(SAMPLE_DAY).ybt

clean:
	rm -rf .cache
