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
local config_mod  = require "yabt.config"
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
            symbol          = cfg.symbol,
            symbols         = cfg.symbols,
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

    local data_source = cfg.data_dir
    if data_source == nil then
        data_source = config_mod.load().data_dir
    end
    local resolved_data_dir = type(data_source) == "string" and feed.expand_path(data_source) or nil

    local all_days = feed.scan_dir(data_source)
    if #all_days == 0 then
        local hint = resolved_data_dir
            and string.format("'%s' (set cfg.data_dir or %s)", resolved_data_dir, config_mod.CONFIG_PATH)
            or "data_dir"
        error("yabt.engine: no .ybt files found in " .. hint, 2)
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

    -- 分类订阅标的：逻辑标的（如 IM.main）vs 具体合约（如 IM2509），并前置校验费率配置（R7）
    local logical_list  = {}
    local concrete_list = {}
    for i = 1, #plan.symbols do
        local sym = plan.symbols[i]
        local spec = instruments.get(sym)
        portfolio:validate_product_fee(spec.product)
        if spec.is_logical then
            logical_list[#logical_list + 1] = { sym = sym, product = spec.product }
        else
            concrete_list[#concrete_list + 1] = spec.contract
        end
    end

    -- 为首个回放日准备前一日（T-1）合约候选摘要（R1：严禁读取首日自身收盘信息选约）
    local initial_contracts = cfg.initial_contracts
    local prev_candidates   = cfg.initial_candidates
    if #logical_list > 0 and prev_candidates == nil and start_idx > 1 then
        prev_candidates = load_candidates_from_path(all_days[start_idx - 1].path)
    end

    local function has_initial_contracts_for_all()
        if type(initial_contracts) ~= "table" then return false end
        for i = 1, #logical_list do
            local c = initial_contracts[logical_list[i].sym]
            if type(c) ~= "string" or c == "" then
                return false
            end
        end
        return true
    end

    -- 同步初始账户状态
    bot:on_account(portfolio:account_snapshot())

    local active_logical   = {} -- logical_sym -> current bound concrete contract
    local cur_day          = nil
    local in_warmup        = false
    local total_ticks      = 0
    local warmup_executed  = 0
    local skipped_days     = {}
    local first_formal_day = nil
    local last_formal_day  = nil
    local data_files_by_day = {}
    local data_file_days    = {}

    local function record_data_file(ybt_file)
        local d = ybt_file.trading_day
        if data_files_by_day[d] then
            return
        end
        local sym_sig = {}
        for i = 0, ybt_file.nsymbols - 1 do
            local s = ybt_file.symbols[i]
            sym_sig[#sym_sig + 1] = s.name .. ":" .. tostring(s.count)
        end
        table.sort(sym_sig)
        data_files_by_day[d] = {
            day      = d,
            bytes    = ybt_file._len,
            nrows    = ybt_file.nrows,
            nsymbols = ybt_file.nsymbols,
            sym_sig  = table.concat(sym_sig, ","),
        }
        data_file_days[#data_file_days + 1] = d
    end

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
                    broker:cancel(act.order_id, ts_us, clock)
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
        if ev.kind == "order_cancel" then
            broker:process_cancel(ev.payload.order_id, ts, clock)
        elseif ev.kind == "order_event" then
            local p = ev.payload
            if p.event_type == "order" then
                bot:on_order(p.order, ts)
            elseif p.event_type == "fill" then
                portfolio:on_fill(p.fill, cur_day)
                bot:on_account(portfolio:account_snapshot())
                bot:on_fill(p.fill, ts)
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

    -- 仅对换月后的新合约回溯近 req_warmup 天历史静默重暖机（不干扰同 Bot 内其他合约与正式时钟）
    local function rehydrate_new_contract(logical_sym, new_c, all_idx, restore_ts)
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
                bot:set_now(restore_ts)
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
        bot:set_now(restore_ts)
    end

    -- 逐交易日回放
    for di = 1, #days do
        local drec    = days[di]
        local all_idx = start_idx + di - 1
        cur_day = drec.day

        -- R1：订阅逻辑标的但缺少 T-1 候选且未显式提供盘前 initial_contracts 时，
        -- 仅收集当日收盘候选供次日使用，跳过当日回放，杜绝首日未来函数。
        local need_bootstrap = (#logical_list > 0)
            and (prev_candidates == nil)
            and (not has_initial_contracts_for_all())

        if need_bootstrap then
            prev_candidates = load_candidates_from_path(drec.path)
            skipped_days[#skipped_days + 1] = {
                day    = cur_day,
                reason = "no_prev_candidates",
            }
            if cfg.logger then
                cfg.logger("yabt", "warn", string.format(
                    "skipping %d for candidate bootstrap (no T-1 candidates and no initial_contracts)",
                    cur_day
                ))
            end
        else
            if drec.is_warmup and not in_warmup then
                bot:begin_warmup()
                in_warmup = true
            elseif (not drec.is_warmup) and in_warmup then
                bot:end_warmup()
                in_warmup = false
            end

            if drec.is_warmup then
                warmup_executed = warmup_executed + 1
            else
                if not first_formal_day then first_formal_day = cur_day end
                last_formal_day = cur_day
            end

            local day_start_ts = time.day_base_us(cur_day)
            clock:set_now(day_start_ts)
            bot:set_now(day_start_ts)

            -- 1. 由 Bot:select_contract（或首日显式 initial_contracts）决定当日逻辑标的对应具体合约
            local contract_set = {}
            for i = 1, #concrete_list do
                contract_set[concrete_list[i]] = true
            end

            local pending_rolls = {}
            for i = 1, #logical_list do
                local item  = logical_list[i]
                local new_c
                if prev_candidates == nil and initial_contracts and initial_contracts[item.sym] then
                    local spec = instruments.get(initial_contracts[item.sym])
                    if not spec.contract then
                        error("yabt.engine: initial_contracts[" .. item.sym .. "] must be concrete contract", 2)
                    end
                    new_c = spec.contract
                else
                    local cands = prev_candidates and prev_candidates[item.product] or {}
                    new_c = bot:select_contract(item.sym, cur_day, cands)
                end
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

            -- 2. 先绑定新合约并按需用新合约自身历史重暖机，再触发 on_roll（让策略在 on_roll 内能读到新合约指标），最后进入 on_day_begin
            for i = 1, #pending_rolls do
                local r = pending_rolls[i]
                bot:set_active_contract(r.sym, r.new_c)
                if (not in_warmup) and roll_rehydrate then
                    rehydrate_new_contract(r.sym, r.new_c, all_idx, day_start_ts)
                end
                bot:on_roll(r.sym, r.old_c, r.new_c, day_start_ts)
                drain_actions(day_start_ts)
            end

            bot:on_day_begin(cur_day, day_start_ts)
            drain_actions(day_start_ts)
            sync_bar_flush()

            -- 3. 打开当日 .ybt 并按时间片回放
            local f, ferr = feed.open(drec.path)
            if not f then
                error("yabt.engine: " .. tostring(ferr), 2)
            end
            record_data_file(f)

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

            -- R4：日终时刻单调不减，不得在盘后事件排空后回拨时钟
            local eod_ts = clock:now()
            if last_slice_ts > eod_ts then
                eod_ts = last_slice_ts
            end
            clock:set_now(eod_ts)
            bot:on_day_end(cur_day, eod_ts)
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
    end

    if in_warmup then
        bot:end_warmup()
    end
    bot:stop()

    local snap = portfolio:account_snapshot()
    local daily = portfolio:get_daily()
    local trades = portfolio:get_trades()
    local orders = broker:get_orders()

    table.sort(data_file_days)
    local data_files = {}
    for i = 1, #data_file_days do
        data_files[i] = data_files_by_day[data_file_days[i]]
    end

    local strategies_meta = {}
    for i = 1, #bot._strategies do
        local srec = bot._strategies[i]
        strategies_meta[i] = {
            id      = srec.id,
            name    = srec.instance and srec.instance.name or srec.id,
            symbol  = srec.symbol,
            symbols = srec.symbols,
            weight  = srec.weight,
            params  = srec.instance and srec.instance.params or nil,
        }
    end

    local exec_cfg = cfg.execution or {}
    local meta = {
        bot_id            = bot._id,
        symbols           = plan.symbols,
        strategies        = strategies_meta,
        executor          = {
            name   = bot._executor and bot._executor.name or "executor",
            params = bot._executor and bot._executor.params or nil,
        },
        roll_rehydrate    = roll_rehydrate,
        initial_contracts = cfg.initial_contracts,
        execution         = {
            latency_ms          = exec_cfg.latency_ms ~= nil and exec_cfg.latency_ms or 500,
            response_latency_ms = exec_cfg.response_latency_ms or 0,
            slippage_ticks      = exec_cfg.slippage_ticks ~= nil and exec_cfg.slippage_ticks or 1,
            book_size           = exec_cfg.book_size == true,
        },
        fees              = cfg.fees,
        data_files        = data_files,
    }

    return {
        summary = {
            from_day         = first_formal_day or days[warmup_actual + 1].day,
            to_day           = last_formal_day  or days[#days].day,
            trading_days     = #daily,
            warmup_days_req  = req_warmup,
            warmup_days_act  = warmup_executed,
            skipped_days     = skipped_days,
            ticks_processed  = total_ticks,
            initial_capital  = cfg.initial_capital or 1000000,
            final_equity     = snap.equity,
            net_pnl          = snap.equity - (cfg.initial_capital or 1000000),
            realized_pnl     = snap.realized_pnl,
            unrealized_pnl   = snap.unrealized_pnl,
            valuation_status = snap.valuation_status,
            total_fees       = snap.total_fees,
            total_orders     = #orders,
            total_trades     = #trades,
        },
        meta     = meta,
        data_dir = resolved_data_dir,
        orders   = orders,
        trades   = trades,
        daily    = daily,
    }
end

return M
