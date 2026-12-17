--
-- yabt.engine: 单 VM 事件驱动回测引擎（驱动 sibyl Bot）
--
-- 职责边界：
--   - 换月决策完全由 Bot:select_contract(bctx, logical_inst, day, candidates) 决定；
--   - yabt 负责从前一日 .ybt O(1) 提取合约收盘 OI/成交量候选列表，并在换月日加载新旧双腿合约；
--   - 可通过 cfg.roll_rehydrate（默认 true）控制换月日是否用新合约自身近 W 天历史重暖机，
--     精确模拟实盘每日盘前冷启动效果（配 false 可做裸拼接对照实验）。
--
-- 确定性保证：全链路零 pairs 遍历，零系统时间依赖。
--
local sibyl       = require "sibyl"
local time        = sibyl.time
local instruments = sibyl.instruments
local feed        = require "yabt.feed"
local clock_mod   = require "yabt.clock"
local broker_mod  = require "yabt.sim.broker"
local portfolio_m = require "yabt.portfolio"

local M = {}

local function create_bot(cfg)
    if cfg.bot ~= nil then
        local b = cfg.bot
        if type(b) ~= "table" then
            error("yabt.engine: cfg.bot must be a sibyl Bot blueprint or instance", 3)
        end
        if b._is_sibyl_bot_instance then
            return b
        end
        if type(b.new) == "function" then
            return b.new(cfg.bot_params or {})
        end
        error("yabt.engine: cfg.bot must provide .new() or be a Bot instance", 3)
    end
    if cfg.strategy ~= nil then
        local b_cls = sibyl.new_bot {
            name            = cfg.strategy.name or "bot",
            strategy        = cfg.strategy,
            strategy_params = cfg.strategy_params,
            executor        = cfg.executor,
            executor_params = cfg.executor_params,
        }
        return b_cls.new(cfg.bot_params or {})
    end
    error("yabt.engine: cfg.bot or cfg.strategy is required", 3)
end

local function load_candidates_from_path(path)
    local f, err = feed.open(path)
    if not f then
        error("yabt.engine: " .. tostring(err), 3)
    end
    local cands = feed.extract_day_candidates(f)
    f:close()
    return cands
end

function M.run(cfg)
    if type(cfg) ~= "table" then
        error("yabt.engine: cfg must be a table", 2)
    end

    local bot       = create_bot(cfg)
    local broker    = broker_mod.new(cfg.execution)
    local portfolio = portfolio_m.new({
        initial_capital = cfg.initial_capital,
        fees            = cfg.fees,
    })
    local clock     = clock_mod.new()

    if bot._phase == "init" then
        bot:start()
    end

    local all_days = feed.scan_dir(cfg.data_dir)
    if #all_days == 0 then
        error("yabt.engine: no .ybt files found in data_dir", 2)
    end

    local ref_day = cfg.from and time.parse_day(cfg.from) or all_days[1].day
    local plan = bot:get_plan(ref_day)
    local req_warmup = cfg.warmup_days ~= nil and cfg.warmup_days or plan.warmup_days
    local days, warmup_actual, start_idx = feed.plan_days(all_days, cfg.from, cfg.to, req_warmup)
    if #days == 0 then
        error("yabt.engine: no trading days matched [from, to]", 2)
    end

    local roll_rehydrate = (cfg.roll_rehydrate ~= false)

    if warmup_actual < req_warmup and cfg.logger then
        cfg.logger("yabt", "warn", string.format(
            "requested warmup_days=%d, only %d available before %d",
            req_warmup, warmup_actual, ref_day
        ))
    end

    -- 分类订阅标的：逻辑标的（如 IM.main）vs 具体合约（如 IM2509）
    local logical_list  = {}
    local concrete_list = {}
    for i = 1, #plan.symbols do
        local sym = plan.symbols[i]
        local spec = instruments.get(sym)
        if spec.is_logical then
            logical_list[#logical_list + 1] = { sym = sym, product = spec.product }
        else
            concrete_list[#concrete_list + 1] = spec.contract
        end
    end

    -- 为首个回放日准备前一日（T-1）合约候选摘要
    local prev_candidates = nil
    if #logical_list > 0 then
        if start_idx > 1 then
            prev_candidates = load_candidates_from_path(all_days[start_idx - 1].path)
        else
            -- 全库最首日无 T-1 文件时，用首日文件初始化冷启动
            prev_candidates = load_candidates_from_path(all_days[1].path)
        end
    end

    -- 同步初始账户状态
    bot:on_account(portfolio:account_snapshot())

    local active_logical = {} -- logical_sym -> current bound concrete contract
    local cur_day = nil
    local in_warmup = false
    local total_ticks = 0

    local function sync_bar_flush()
        clock:set_bar_flush(bot:next_close_ts())
    end

    local function drain_actions(ts_us)
        if not bot:has_actions() then
            return
        end
        local actions = bot:drain_actions()
        for i = 1, #actions do
            local act = actions[i]
            local atype = act.type
            if atype == "buy" or atype == "sell" then
                if not in_warmup then
                    broker:submit(act, ts_us)
                end
            elseif atype == "cancel" then
                if not in_warmup then
                    broker:cancel(act.order_id, ts_us)
                end
            elseif atype == "set_timer" then
                local fire_ts = act.absolute and act.value or (ts_us + act.value)
                clock:set_timer(act.owner, fire_ts, act.tag)
            elseif atype == "cancel_timer" then
                clock:cancel_timer(act.owner, act.tag)
            end
        end
    end

    local function dispatch_event(ev)
        local ts = ev.ts_us
        clock:set_now(ts)
        if ev.kind == "order_event" then
            local p = ev.payload
            if p.event_type == "order" then
                bot:on_order(p.order)
            elseif p.event_type == "fill" then
                portfolio:on_fill(p.fill, cur_day)
                bot:on_account(portfolio:account_snapshot())
                bot:on_fill(p.fill)
            end
            drain_actions(ts)
        elseif ev.kind == "bar_flush" then
            bot:flush_bars(ts)
            drain_actions(ts)
        elseif ev.kind == "timer" then
            local p = ev.payload
            bot:on_timer(p.owner, p.tag, ts)
            drain_actions(ts)
        end
        sync_bar_flush()
    end

    local function drain_clock_before(limit_ts)
        while true do
            local next_ts = clock:peek_ts()
            if not next_ts or next_ts >= limit_ts then
                break
            end
            dispatch_event(clock:pop())
        end
    end

    local function drain_clock_upto(limit_ts)
        while true do
            local next_ts = clock:peek_ts()
            if not next_ts or next_ts > limit_ts then
                break
            end
            dispatch_event(clock:pop())
        end
    end

    -- 仅对换月后的新合约回溯近 req_warmup 天历史静默重暖机（不干扰同 Bot 内其他合约）
    local function rehydrate_new_contract(logical_sym, new_c, all_idx)
        bot:reset_series(logical_sym)
        if req_warmup <= 0 or all_idx <= 1 then
            return
        end
        local h_start = all_idx - req_warmup
        if h_start < 1 then h_start = 1 end
        local h_end = all_idx - 1
        local single_set = { [new_c] = true }

        bot:begin_warmup()
        for hi = h_start, h_end do
            local hrec = all_days[hi]
            local hf, herr = feed.open(hrec.path)
            if not hf then
                bot:end_warmup()
                error("yabt.engine: " .. tostring(herr), 3)
            end
            bot:rehydrate_day_begin(new_c, hrec.day)
            feed.replay_file(hf, single_set, function(ts_us, entries)
                bot:on_slice(ts_us, entries)
            end)
            bot:rehydrate_day_end(new_c)
            bot:clear_quotes()
            hf:close()
        end
        bot:end_warmup()
    end

    -- 逐交易日回放
    for di = 1, #days do
        local drec    = days[di]
        local all_idx = start_idx + di - 1
        cur_day = drec.day

        if drec.is_warmup and not in_warmup then
            bot:begin_warmup()
            in_warmup = true
        elseif (not drec.is_warmup) and in_warmup then
            bot:end_warmup()
            in_warmup = false
        end

        local day_start_ts = time.day_base_us(cur_day)
        clock:set_now(day_start_ts)

        -- 1. 由 Bot:select_contract 决定当日逻辑标的对应具体合约，并构造当日需加载合约集合
        local contract_set = {}
        for i = 1, #concrete_list do
            contract_set[concrete_list[i]] = true
        end

        local pending_rolls = {}
        for i = 1, #logical_list do
            local item  = logical_list[i]
            local cands = prev_candidates and prev_candidates[item.product] or {}
            local new_c = bot:select_contract(item.sym, cur_day, cands)
            contract_set[new_c] = true
            local old_c = active_logical[item.sym]
            if old_c == nil then
                bot:set_active_contract(item.sym, new_c)
                active_logical[item.sym] = new_c
            elseif old_c ~= new_c then
                -- 换月日：旧合约也必须留在当天行情集合里以便平仓撮合
                contract_set[old_c] = true
                pending_rolls[#pending_rolls + 1] = {
                    sym = item.sym, old_c = old_c, new_c = new_c,
                }
                active_logical[item.sym] = new_c
            end
        end

        -- 叠加当前仍有持仓或在途委托的合约（例如旧合约换月日封板未平完）
        local open_cs = portfolio:open_contracts()
        for i = 1, #open_cs do
            contract_set[open_cs[i]] = true
        end
        local work_cs = broker:working_contracts()
        for i = 1, #work_cs do
            contract_set[work_cs[i]] = true
        end

        -- 2. 先触发换月，按需用新合约自身历史重暖机，再进入 on_day_begin
        for i = 1, #pending_rolls do
            local r = pending_rolls[i]
            bot:on_roll(r.sym, r.old_c, r.new_c)
            drain_actions(day_start_ts)
            if (not in_warmup) and roll_rehydrate then
                rehydrate_new_contract(r.sym, r.new_c, all_idx)
            end
        end

        bot:on_day_begin(cur_day)
        drain_actions(day_start_ts)
        sync_bar_flush()

        -- 3. 打开当日 .ybt 并按时间片回放
        local f, ferr = feed.open(drec.path)
        if not f then
            error("yabt.engine: " .. tostring(ferr), 2)
        end

        local last_slice_ts = day_start_ts
        local day_ticks = feed.replay_file(f, contract_set, function(ts_us, entries)
            last_slice_ts = ts_us

            -- Step 1: 触发 < T 的堆事件（空堆快速跳过）
            local next_ev_ts = clock:peek_ts()
            if next_ev_ts and next_ev_ts < ts_us then
                drain_clock_before(ts_us)
            end

            -- Step 2: 撮合 arrive_ts <= T 且在 T 有连续竞价 tick 的在途单
            clock:set_now(ts_us)
            if not in_warmup then
                if #entries == 1 then
                    local e1 = entries[1]
                    portfolio:mark_price(e1.contract, e1.tick.last)
                else
                    for i = 1, #entries do
                        local e = entries[i]
                        portfolio:mark_price(e.contract, e.tick.last)
                    end
                end
                if broker._working_count > 0 then
                    broker:match_slice(ts_us, entries, cur_day, clock)
                end
            end

            -- Step 3: 推行情给 sibyl Bot（更新截面 → K线与指标 → Strategy → Bot）
            bot:on_slice(ts_us, entries)
            if bot:has_actions() then
                drain_actions(ts_us)
            end
            sync_bar_flush()

            -- Step 4: 触发 == T 的堆事件（空堆快速跳过）
            local eq_ts = clock:peek_ts()
            if eq_ts and eq_ts <= ts_us then
                drain_clock_upto(ts_us)
            end
        end)
        total_ticks = total_ticks + day_ticks

        -- 4. 日终收尾：提取今日各合约收盘 OI/成交量供明日 Bot:select_contract 使用
        if #logical_list > 0 then
            prev_candidates = feed.extract_day_candidates(f)
        end

        local day_cutoff = time.at(cur_day, 23, 59, 59)
        drain_clock_upto(day_cutoff)

        local eod_ts = last_slice_ts
        clock:set_now(eod_ts)
        bot:on_day_end(cur_day)
        drain_actions(eod_ts)

        if not in_warmup then
            broker:on_day_end(eod_ts, clock)
            drain_clock_upto(day_cutoff)
            portfolio:snapshot_day(cur_day)
            bot:on_account(portfolio:account_snapshot())
        end

        -- 关键安全步骤：关闭当天 .ybt mmap 前清除裸指针引用，避免跨日悬垂指针
        bot:clear_quotes()
        f:close()
    end

    bot:stop()

    local snap = portfolio:account_snapshot()
    local daily = portfolio:get_daily()
    local trades = portfolio:get_trades()
    local orders = broker:get_orders()

    return {
        summary = {
            from_day        = days[warmup_actual + 1].day,
            to_day          = days[#days].day,
            trading_days    = #daily,
            warmup_days_req = req_warmup,
            warmup_days_act = warmup_actual,
            ticks_processed = total_ticks,
            initial_capital = cfg.initial_capital or 1000000,
            final_equity    = snap.equity,
            net_pnl         = snap.equity - (cfg.initial_capital or 1000000),
            realized_pnl    = snap.realized_pnl,
            unrealized_pnl  = snap.unrealized_pnl,
            total_fees      = snap.total_fees,
            total_orders    = #orders,
            total_trades    = #trades,
        },
        orders = orders,
        trades = trades,
        daily  = daily,
    }
end

return M
