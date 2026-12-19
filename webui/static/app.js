(() => {
  "use strict";

  const COMPARE_COLORS = ["#2563eb", "#dc2626", "#059669", "#d97706", "#7c3aed", "#0891b2"];
  const CONTRACT_PALETTE = [
    { bg: "#eff6ff", fg: "#1d4ed8", bd: "#bfdbfe" },
    { bg: "#fef3c7", fg: "#b45309", bd: "#fde68a" },
    { bg: "#f3e8ff", fg: "#6d28d9", bd: "#ddd6fe" },
    { bg: "#ecfdf5", fg: "#047857", bd: "#a7f3d0" },
    { bg: "#fce7f3", fg: "#be185d", bd: "#fbcfe8" },
  ];

  const state = {
    meta: null,
    runs: [],
    selectedRunId: null,
    compareIds: new Set(),
    inCompareMode: false,
    activeTab: "overview",
    detail: null,
    daily: null,
    trades: null,
    orders: null,
    klineContract: null,
    klineData: null,
    charts: {},
  };

  const $ = (id) => document.getElementById(id);

  function esc(v) {
    return String(v ?? "")
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;");
  }

  function fmtNum(v, digits = 2) {
    if (v === null || v === undefined || Number.isNaN(Number(v))) return "—";
    return Number(v).toLocaleString("en-US", {
      minimumFractionDigits: digits,
      maximumFractionDigits: digits,
    });
  }

  function fmtSigned(v, digits = 2) {
    if (v === null || v === undefined || Number.isNaN(Number(v))) return "—";
    const n = Number(v);
    const s = fmtNum(Math.abs(n), digits);
    if (n > 0) return "+" + s;
    if (n < 0) return "-" + s;
    return s;
  }

  function pnlClass(v) {
    if (v === null || v === undefined) return "";
    const n = Number(v);
    if (n > 1e-9) return "pos";
    if (n < -1e-9) return "neg";
    return "";
  }

  function contractStyle(contract) {
    let h = 0;
    for (let i = 0; i < contract.length; i++) h = (h * 31 + contract.charCodeAt(i)) >>> 0;
    const c = CONTRACT_PALETTE[h % CONTRACT_PALETTE.length];
    return `background:${c.bg};color:${c.fg};border-color:${c.bd}`;
  }

  async function apiGet(url) {
    const resp = await fetch(url);
    const data = await resp.json();
    if (!resp.ok) throw new Error(data.detail || data.error || `HTTP ${resp.status}`);
    return data;
  }

  function destroyChart(key) {
    if (state.charts[key]) {
      try { state.charts[key].remove(); } catch (_) {}
      delete state.charts[key];
    }
  }

  function makeChart(key, el, opts = {}) {
    destroyChart(key);
    el.innerHTML = "";
    const chart = LightweightCharts.createChart(el, {
      width: el.clientWidth || 720,
      height: el.clientHeight || 300,
      layout: {
        background: { type: "solid", color: "#ffffff" },
        textColor: "#475569",
        fontFamily: 'ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace',
        fontSize: 11,
      },
      grid: {
        vertLines: { color: "#f1f5f9" },
        horzLines: { color: "#f1f5f9" },
      },
      rightPriceScale: { borderColor: "#e2e8f0" },
      timeScale: { borderColor: "#e2e8f0", timeVisible: Boolean(opts.timeVisible), secondsVisible: false },
      crosshair: { mode: LightweightCharts.CrosshairMode.Normal },
      ...opts.extra,
    });
    state.charts[key] = chart;
    return chart;
  }

  window.addEventListener("resize", () => {
    for (const [key, chart] of Object.entries(state.charts)) {
      const el = $(`${key}-chart`) || $(key);
      if (el && el.clientWidth > 0) {
        chart.applyOptions({ width: el.clientWidth });
      }
    }
  });

  // ---------------- Sidebar ----------------

  function updateCompareButtons() {
    const n = state.compareIds.size;
    const btn = $("btn-compare");
    const clr = $("btn-clear-compare");
    btn.textContent = `对比已选 (${n})`;
    btn.classList.toggle("hidden", n < 2);
    clr.classList.toggle("hidden", n === 0);
  }

  function getFilteredRuns() {
    const q = $("run-search").value.trim().toLowerCase();
    const sort = $("run-sort").value;
    let list = state.runs.slice();
    if (q) {
      list = list.filter((r) =>
        (r.bot_id || "").toLowerCase().includes(q) ||
        (r.run_id || "").toLowerCase().includes(q) ||
        (r.symbols || []).join(" ").toLowerCase().includes(q) ||
        (r.from_day || "").includes(q) ||
        (r.to_day || "").includes(q)
      );
    }
    if (sort === "return_desc") list.sort((a, b) => b.return_pct - a.return_pct);
    else if (sort === "return_asc") list.sort((a, b) => a.return_pct - b.return_pct);
    else if (sort === "trades_desc") list.sort((a, b) => b.total_trades - a.total_trades);
    return list;
  }

  function renderRunsList() {
    const list = getFilteredRuns();
    $("runs-count").textContent = `共 ${list.length} 条回测记录（总计 ${state.runs.length}）`;
    const box = $("runs-list");
    if (list.length === 0) {
      box.innerHTML = `<div class="muted" style="padding:12px;">没有匹配的记录</div>`;
      return;
    }

    box.innerHTML = list.map((r) => {
      const active = !state.inCompareMode && r.run_id === state.selectedRunId ? "active" : "";
      const checked = state.compareIds.has(r.run_id) ? "checked" : "";
      const syms = (r.symbols || []).join(", ") || "—";
      const latest = r.is_latest ? `<span class="badge badge-accent">NEW</span>` : "";
      return `
        <div class="run-item ${active}" data-run-id="${esc(r.run_id)}">
          <div class="run-item-top">
            <div class="run-item-left">
              <input class="run-chk" type="checkbox" data-chk-id="${esc(r.run_id)}" ${checked} />
              <span class="run-item-name" title="${esc(r.run_id)}">${esc(r.bot_id)}</span>
              ${latest}
            </div>
            <span class="run-item-ret num ${pnlClass(r.net_pnl)}">${fmtSigned(r.return_pct, 2)}%</span>
          </div>
          <div class="run-item-meta num">
            <span>${esc(syms)} · ${esc(r.from_day)}..${esc(r.to_day)}</span>
          </div>
          <div class="run-item-meta num">
            <span>${esc((r.run_at || "").slice(5, 16))}</span>
            <span>${r.total_trades} 笔 · ${fmtSigned(r.net_pnl, 0)}</span>
          </div>
        </div>
      `;
    }).join("");

    box.querySelectorAll(".run-chk").forEach((chk) => {
      chk.addEventListener("click", (e) => {
        e.stopPropagation();
        const id = chk.dataset.chkId;
        if (chk.checked) {
          if (state.compareIds.size >= 6) {
            chk.checked = false;
            return;
          }
          state.compareIds.add(id);
        } else {
          state.compareIds.delete(id);
        }
        updateCompareButtons();
      });
    });

    box.querySelectorAll(".run-item").forEach((el) => {
      el.addEventListener("click", () => {
        selectRun(el.dataset.runId);
      });
    });
  }

  // ---------------- Single Run ----------------

  async function selectRun(runId) {
    state.inCompareMode = false;
    state.selectedRunId = runId;
    state.klineContract = null;
    state.klineData = null;
    $("compare-view").classList.add("hidden");
    $("empty-state").classList.add("hidden");
    $("detail-view").classList.remove("hidden");
    renderRunsList();

    const enc = encodeURIComponent(runId);
    const [detail, daily, trades, orders] = await Promise.all([
      apiGet(`/api/runs/${enc}`),
      apiGet(`/api/runs/${enc}/daily`),
      apiGet(`/api/runs/${enc}/trades`),
      apiGet(`/api/runs/${enc}/orders`),
    ]);

    state.detail = detail;
    state.daily = daily;
    state.trades = trades;
    state.orders = orders;

    renderRunHeader();
    renderOverview();
    renderTradesAudit();
    renderOrders();
    renderManifest();
    renderKlineSegments();

    if (state.activeTab === "kline") {
      loadKlineForActiveContract();
    }
  }

  function renderRunHeader() {
    const { meta, manifest, audit, rolls } = state.detail;
    $("run-title").textContent = meta.bot_id || "bot";
    $("run-latest-badge").classList.toggle("hidden", !meta.is_latest);

    const ab = $("run-audit-badge");
    if (audit.status === "OK") {
      ab.className = "badge badge-ok";
      ab.textContent = "独立账本核对 OK";
    } else {
      ab.className = "badge badge-err";
      ab.textContent = "账本核对异常 MISMATCH";
    }

    const rb = $("run-roll-badge");
    if (rolls.length > 0) {
      rb.classList.remove("hidden");
      rb.textContent = `换月 ${rolls.length} 次`;
    } else {
      rb.classList.add("hidden");
    }

    const syms = (manifest.symbols || []).join(", ");
    $("run-subtitle").textContent =
      `${meta.run_id} · ${syms} · ${manifest.from_day} .. ${manifest.to_day} (${manifest.trading_days} 交易日, 暖机 ${manifest.warmup_days_act}/${manifest.warmup_days_req} 天)`;
  }

  function renderOverview() {
    const { kpis, monthly, rolls } = state.detail;
    const { daily } = state.daily;

    const cards = [
      {
        label: "期末权益 / 净盈亏",
        value: fmtNum(kpis.final_equity, 2),
        cls: pnlClass(kpis.net_pnl),
        sub: `净盈亏 ${fmtSigned(kpis.net_pnl, 2)} (${fmtSigned(kpis.return_pct, 2)}%)`,
      },
      {
        label: "最大回撤",
        value: `${fmtNum(kpis.max_drawdown_pct, 2)}%`,
        cls: kpis.max_drawdown < 0 ? "neg" : "",
        sub: `${fmtNum(kpis.max_drawdown, 2)} · 最长回撤 ${kpis.max_drawdown_days} 天`,
      },
      {
        label: "年化夏普 / 卡尔玛",
        value: kpis.sharpe !== null ? fmtNum(kpis.sharpe, 2) : "—",
        cls: pnlClass(kpis.sharpe),
        sub: `年化 ${fmtSigned(kpis.ann_return_pct, 1)}% · 波动 ${kpis.ann_vol_pct !== null ? fmtNum(kpis.ann_vol_pct, 1) + "%" : "—"}`,
      },
      {
        label: "已实现 / 浮动盈亏",
        value: fmtSigned(kpis.realized_pnl, 2),
        cls: pnlClass(kpis.realized_pnl),
        sub: `浮盈 ${fmtSigned(kpis.unrealized_pnl, 2)} · 初始 ${fmtNum(kpis.initial_capital, 0)}`,
      },
      {
        label: "总手续费",
        value: fmtNum(kpis.total_fees, 2),
        cls: "",
        sub: kpis.fee_to_gross_pct !== null ? `占毛盈亏绝对值 ${fmtNum(kpis.fee_to_gross_pct, 2)}%` : "零费率/无盈亏",
      },
      {
        label: "日胜率 / 盈亏比",
        value: kpis.win_rate_pct !== null ? `${fmtNum(kpis.win_rate_pct, 1)}%` : "—",
        cls: "",
        sub: `盈 ${kpis.win_days} / 亏 ${kpis.loss_days} / 平 ${kpis.flat_days} · PF ${kpis.profit_factor !== null ? fmtNum(kpis.profit_factor, 2) : "—"}`,
      },
      {
        label: "委托 / 成交",
        value: `${kpis.total_orders} / ${kpis.total_trades}`,
        cls: "",
        sub: `未全成委托 ${state.detail.order_stats.non_filled} 笔`,
      },
      {
        label: "估值与风控健康",
        value: kpis.bad_valuation_days === 0 ? "正常" : `${kpis.bad_valuation_days} 日缺价`,
        cls: kpis.bad_valuation_days === 0 ? "" : "pos",
        sub: `换月 ${rolls.length} 次 · 换月费用 ${fmtNum(state.detail.audit.total_roll_fees, 2)}`,
      },
    ];

    $("kpi-grid").innerHTML = cards.map((c) => `
      <div class="kpi-card">
        <div class="kpi-label">${esc(c.label)}</div>
        <div class="kpi-value num ${c.cls}">${esc(c.value)}</div>
        <div class="kpi-sub num">${esc(c.sub)}</div>
      </div>
    `).join("");

    // Equity & Drawdown linked charts
    const eqEl = $("equity-chart");
    const ddEl = $("drawdown-chart");
    const eqChart = makeChart("equity", eqEl);
    const ddChart = makeChart("drawdown", ddEl);

    const eqSeries = eqChart.addAreaSeries({
      lineColor: "#2563eb",
      topColor: "rgba(37, 99, 235, 0.22)",
      bottomColor: "rgba(37, 99, 235, 0.01)",
      lineWidth: 2,
    });
    eqSeries.setData(daily.map((d) => ({ time: d.trading_day, value: d.equity })));

    const rollMarkers = rolls
      .filter((r) => daily.some((d) => d.trading_day === r.trading_day))
      .map((r) => ({
        time: r.trading_day,
        position: "aboveBar",
        color: "#d97706",
        shape: "circle",
        text: `${r.old_contract}→${r.new_contract}`,
      }));
    if (rollMarkers.length > 0) eqSeries.setMarkers(rollMarkers);

    const ddSeries = ddChart.addAreaSeries({
      lineColor: "#059669",
      topColor: "rgba(5, 150, 105, 0.02)",
      bottomColor: "rgba(5, 150, 105, 0.22)",
      lineWidth: 1.5,
    });
    ddSeries.setData(daily.map((d) => ({ time: d.trading_day, value: d.drawdown_pct })));

    // Sync time scales
    let syncing = false;
    eqChart.timeScale().subscribeVisibleLogicalRangeChange((range) => {
      if (syncing || !range) return;
      syncing = true;
      ddChart.timeScale().setVisibleLogicalRange(range);
      syncing = false;
    });
    ddChart.timeScale().subscribeVisibleLogicalRangeChange((range) => {
      if (syncing || !range) return;
      syncing = true;
      eqChart.timeScale().setVisibleLogicalRange(range);
      syncing = false;
    });
    eqChart.timeScale().fitContent();
    ddChart.timeScale().fitContent();

    // Daily PnL Histogram
    const pnlChart = makeChart("daily-pnl", $("daily-pnl-chart"));
    const pnlSeries = pnlChart.addHistogramSeries({});
    pnlSeries.setData(daily.map((d) => ({
      time: d.trading_day,
      value: d.daily_pnl,
      color: d.daily_pnl >= 0 ? "rgba(220, 38, 38, 0.78)" : "rgba(5, 150, 105, 0.78)",
    })));
    pnlChart.timeScale().fitContent();

    // Monthly table
    $("monthly-table").innerHTML = `
      <thead>
        <tr>
          <th>月份</th><th class="right">交易日</th><th class="right">成交</th>
          <th class="right">月盈亏</th><th class="right">收益率</th><th class="right">手续费</th>
        </tr>
      </thead>
      <tbody>
        ${monthly.map((m) => `
          <tr class="num">
            <td>${esc(m.month)}</td>
            <td class="right">${m.days}</td>
            <td class="right">${m.trades}</td>
            <td class="right ${pnlClass(m.pnl)}">${fmtSigned(m.pnl, 2)}</td>
            <td class="right ${pnlClass(m.return_pct)}">${fmtSigned(m.return_pct, 2)}%</td>
            <td class="right">${fmtNum(m.fees, 2)}</td>
          </tr>
        `).join("")}
      </tbody>
    `;

    // Rolls card
    const rollsCard = $("rolls-card");
    if (rolls.length === 0) {
      rollsCard.classList.add("hidden");
    } else {
      rollsCard.classList.remove("hidden");
      $("rolls-table").innerHTML = `
        <thead>
          <tr>
            <th>换月日</th><th>品种</th><th>旧合约 → 新合约</th>
            <th class="right">旧腿价</th><th class="right">新腿价</th>
            <th class="right">跨月价差(新-旧)</th><th class="right">双腿笔数</th><th class="right">换月费用</th>
          </tr>
        </thead>
        <tbody>
          ${rolls.map((r) => `
            <tr class="num">
              <td>${esc(r.trading_day)}</td>
              <td>${esc(r.product)}</td>
              <td>
                <span class="contract-pill" style="${contractStyle(r.old_contract)}">${esc(r.old_contract)}</span>
                →
                <span class="contract-pill" style="${contractStyle(r.new_contract)}">${esc(r.new_contract)}</span>
              </td>
              <td class="right">${fmtNum(r.old_price, 2)}</td>
              <td class="right">${fmtNum(r.new_price, 2)}</td>
              <td class="right ${pnlClass(r.basis)}">${fmtSigned(r.basis, 2)}</td>
              <td class="right">${r.legs}</td>
              <td class="right">${fmtNum(r.roll_fees, 2)}</td>
            </tr>
          `).join("")}
        </tbody>
      `;
    }
  }

  // ---------------- K-line Contract-Native Replay ----------------

  function renderKlineSegments() {
    const segs = state.detail.segments || [];
    const bar = $("contract-segments");
    if (segs.length === 0) {
      bar.innerHTML = `<span class="muted">本次回测无成交合约</span>`;
      return;
    }
    if (!state.klineContract || !segs.some((s) => s.contract === state.klineContract)) {
      state.klineContract = segs[0].contract;
    }

    // Also match strategy primary period if present in manifest
    const s0 = (state.detail.manifest.strategies || [])[0];
    const stratPeriod = s0 && s0.params && s0.params.period;
    const pSel = $("kline-period");
    if (stratPeriod && [...pSel.options].some((o) => o.value === stratPeriod) && !pSel.dataset.userChanged) {
      pSel.value = stratPeriod;
    }

    bar.innerHTML = segs.map((s) => `
      <button class="segment-btn ${s.contract === state.klineContract ? "active" : ""}" data-seg="${esc(s.contract)}" type="button">
        <strong>${esc(s.contract)}</strong>
        <span class="seg-meta num">${esc(s.first_day.slice(5))}..${esc(s.last_day.slice(5))} · ${s.trade_count}笔 · ${fmtSigned(s.realized_pnl, 0)}</span>
      </button>
    `).join("");

    bar.querySelectorAll(".segment-btn").forEach((btn) => {
      btn.addEventListener("click", () => {
        state.klineContract = btn.dataset.seg;
        renderKlineSegments();
        loadKlineForActiveContract();
      });
    });
  }

  async function loadKlineForActiveContract(focusTradeId = null) {
    const statusEl = $("kline-status");
    const detailEl = $("kline-trade-detail");
    detailEl.classList.add("hidden");

    if (!state.klineContract) {
      statusEl.textContent = "无可展示的合约分段。";
      statusEl.classList.remove("hidden");
      return;
    }

    const period = $("kline-period").value;
    const warmup = $("kline-warmup").value;
    statusEl.textContent = `正在用 sibyl.bars 合成 ${state.klineContract} (${period}) K 线...`;
    statusEl.classList.remove("hidden");

    try {
      const enc = encodeURIComponent(state.selectedRunId);
      const url = `/api/runs/${enc}/bars?contract=${encodeURIComponent(state.klineContract)}&period=${encodeURIComponent(period)}&warmup_days=${encodeURIComponent(warmup)}`;
      const data = await apiGet(url);
      state.klineData = data;
      statusEl.classList.add("hidden");
      renderKlineChart(data, focusTradeId);
    } catch (err) {
      destroyChart("kline");
      statusEl.textContent = `无法加载 K 线：${err.message}`;
      statusEl.classList.remove("hidden");
    }
  }

  function renderKlineChart(data, focusTradeId = null) {
    const bars = data.bars || [];
    const markers = data.markers || [];
    const statusEl = $("kline-status");

    if (bars.length === 0) {
      destroyChart("kline");
      statusEl.textContent = `${data.contract} 在 ${data.from_day}..${data.to_day} 无连续竞价 K 线数据。`;
      statusEl.classList.remove("hidden");
      return;
    }

    const chart = makeChart("kline", $("kline-chart"), { timeVisible: true });
    const candle = chart.addCandlestickSeries({
      upColor: "#dc2626",
      downColor: "#059669",
      borderUpColor: "#dc2626",
      borderDownColor: "#059669",
      wickUpColor: "#dc2626",
      wickDownColor: "#059669",
    });

    candle.setData(bars.map((b) => {
      if (b.warmup) {
        return {
          time: b.time,
          open: b.open,
          high: b.high,
          low: b.low,
          close: b.close,
          color: b.close >= b.open ? "rgba(220,38,38,0.28)" : "rgba(5,150,105,0.28)",
          borderColor: b.close >= b.open ? "rgba(220,38,38,0.45)" : "rgba(5,150,105,0.45)",
          wickColor: "#94a3b8",
        };
      }
      return { time: b.time, open: b.open, high: b.high, low: b.low, close: b.close };
    }));

    const vol = chart.addHistogramSeries({
      priceFormat: { type: "volume" },
      priceScaleId: "",
    });
    vol.priceScale().applyOptions({ scaleMargins: { top: 0.82, bottom: 0 } });
    vol.setData(bars.map((b) => ({
      time: b.time,
      value: b.volume,
      color: b.warmup
        ? "rgba(148, 163, 184, 0.28)"
        : (b.close >= b.open ? "rgba(220, 38, 38, 0.25)" : "rgba(5, 150, 105, 0.25)"),
    })));

    // Render B/S markers
    candle.setMarkers(markers.map((m) => ({
      time: m.time,
      position: m.side === "buy" ? "belowBar" : "aboveBar",
      color: m.is_roll ? "#d97706" : (m.side === "buy" ? "#dc2626" : "#059669"),
      shape: m.side === "buy" ? "arrowUp" : "arrowDown",
      text: `${m.is_roll ? "ROLL " : ""}${m.side === "buy" ? "B" : "S"}${m.qty}@${fmtNum(m.price, 1)}`,
    })));

    chart.timeScale().fitContent();

    function focusMarker(m) {
      const idx = bars.findIndex((b) => b.time === m.time);
      if (idx >= 0) {
        const from = Math.max(0, idx - 22);
        const to = Math.min(bars.length - 1, idx + 22);
        chart.timeScale().setVisibleLogicalRange({ from, to });
      }
      const box = $("kline-trade-detail");
      box.classList.remove("hidden");
      box.innerHTML = `
        <strong>${esc(m.trade_id)} (${esc(m.contract)})</strong>
        <span class="${m.side === "buy" ? "side-buy" : "side-sell"}">${m.side.toUpperCase()} ${m.qty} @ ${fmtNum(m.price, 2)}</span>
        <span class="num">对手盘: ${fmtNum(m.opp_quote, 2)} | 滑点: ${fmtSigned(m.realized_slip, 2)}</span>
        <span class="num">信号: ${esc(m.signal_ts)} → 成交: ${esc(m.fill_ts)}</span>
        <span class="num ${pnlClass(m.realized_pnl)}">已实现: ${fmtSigned(m.realized_pnl, 2)} | 费用: ${fmtNum(m.fee, 2)} | 仓位: ${m.pos_after}</span>
      `;
    }

    // Contract trades strip
    $("kline-trades-title").textContent = `${data.contract} 成交明细（共 ${markers.length} 笔，点击定位到对应 K 线）`;
    $("kline-trades-table").innerHTML = `
      <thead>
        <tr>
          <th>ID</th><th>方向</th><th class="right">手数</th><th class="right">成交价</th>
          <th class="right">对手盘</th><th class="right">滑点</th><th class="right">已实现盈亏</th>
          <th class="right">仓位</th><th>信号时间(BJ)</th><th>成交时间(BJ)</th>
        </tr>
      </thead>
      <tbody>
        ${markers.map((m, i) => `
          <tr class="num clickable ${m.is_roll ? "row-roll" : ""}" data-midx="${i}">
            <td>${esc(m.trade_id)} ${m.is_roll ? '<span class="badge badge-warn">ROLL</span>' : ""}</td>
            <td class="${m.side === "buy" ? "side-buy" : "side-sell"}">${esc(m.side)}</td>
            <td class="right">${m.qty}</td>
            <td class="right">${fmtNum(m.price, 2)}</td>
            <td class="right">${fmtNum(m.opp_quote, 2)}</td>
            <td class="right">${fmtSigned(m.realized_slip, 2)}</td>
            <td class="right ${pnlClass(m.realized_pnl)}">${fmtSigned(m.realized_pnl, 2)}</td>
            <td class="right">${m.pos_after}</td>
            <td>${esc(m.signal_ts)}</td>
            <td>${esc(m.fill_ts)}</td>
          </tr>
        `).join("")}
      </tbody>
    `;

    $("kline-trades-table").querySelectorAll("tr[data-midx]").forEach((tr) => {
      tr.addEventListener("click", () => {
        focusMarker(markers[Number(tr.dataset.midx)]);
      });
    });

    if (focusTradeId) {
      const target = markers.find((m) => m.trade_id === focusTradeId);
      if (target) focusMarker(target);
    }
  }

  // ---------------- Trades Audit ----------------

  function renderTradesAudit() {
    const { audit, trades } = state.trades;
    const banner = $("audit-banner");
    banner.className = `audit-banner ${audit.status === "OK" ? "ok" : "err"}`;
    banner.innerHTML = `
      <div>
        <strong>独立账本核对：${esc(audit.status)}</strong>
        <span class="num" style="margin-left:10px;">
          权益差 ${audit.equity_diff} · 费用差 ${audit.fees_diff} ·
          ${audit.independent_pnl_verified ? "Python 独立重算" : "汇总"}盈亏差 ${audit.realized_pnl_diff} ·
          同刻/倒退成交 ${audit.bad_timing_count} 笔
        </span>
      </div>
      <div class="num">
        实测滑点：均 ${audit.avg_slip !== null ? fmtSigned(audit.avg_slip, 3) : "—"} /
        最小 ${audit.min_slip !== null ? fmtSigned(audit.min_slip, 3) : "—"} /
        最大 ${audit.max_slip !== null ? fmtSigned(audit.max_slip, 3) : "—"}
      </div>
    `;

    // Populate contract filter
    const sel = $("trade-contract-filter");
    const prev = sel.value;
    const contracts = [...new Set(trades.map((t) => t.contract))];
    sel.innerHTML = `<option value="">全部合约 (${contracts.length})</option>` +
      contracts.map((c) => `<option value="${esc(c)}">${esc(c)}</option>`).join("");
    if (contracts.includes(prev)) sel.value = prev;

    drawTradesTable();
  }

  function drawTradesTable() {
    const cFilter = $("trade-contract-filter").value;
    const rollOnly = $("trade-roll-only").checked;
    const badOnly = $("trade-bad-only").checked;

    let list = state.trades.trades;
    if (cFilter) list = list.filter((t) => t.contract === cFilter);
    if (rollOnly) list = list.filter((t) => t.is_roll);
    if (badOnly) list = list.filter((t) => t.delay_ms !== null && t.delay_ms <= 0);

    $("trades-table").innerHTML = `
      <thead>
        <tr>
          <th>ID</th><th>合约</th><th>方向</th><th class="right">手数</th>
          <th class="right">成交价</th><th class="right">对手盘</th><th class="right">实测滑点</th>
          <th class="right">延迟(ms)</th><th class="right">手续费</th>
          <th class="right">已实现盈亏</th><th class="right">合约仓位</th><th class="right">品种净仓</th>
          <th>信号时间(BJ)</th><th>成交时间(BJ)</th><th>操作</th>
        </tr>
      </thead>
      <tbody>
        ${list.map((t) => {
          const bad = t.delay_ms !== null && t.delay_ms <= 0;
          const rowCls = bad ? "row-bad" : (t.is_roll ? "row-roll" : "");
          return `
            <tr class="num ${rowCls}">
              <td>${esc(t.trade_id)}</td>
              <td>
                <span class="contract-pill" style="${contractStyle(t.contract)}">${esc(t.contract)}</span>
                ${t.is_roll ? '<span class="badge badge-warn">ROLL</span>' : ""}
              </td>
              <td class="${t.side === "buy" ? "side-buy" : "side-sell"}">${esc(t.side)}</td>
              <td class="right">${t.qty}</td>
              <td class="right">${fmtNum(t.price, 2)}</td>
              <td class="right">${fmtNum(t.opp_quote, 2)}</td>
              <td class="right">${fmtSigned(t.realized_slip, 2)}</td>
              <td class="right ${bad ? "pos" : ""}">${t.delay_ms !== null ? t.delay_ms : "—"}</td>
              <td class="right">${fmtNum(t.fee, 2)}</td>
              <td class="right ${pnlClass(t.realized_pnl)}">${fmtSigned(t.realized_pnl, 2)}</td>
              <td class="right">${t.pos_after}</td>
              <td class="right">${t.product_pos_after}</td>
              <td>${esc(t.signal_ts)}</td>
              <td>${esc(t.fill_ts)}</td>
              <td><button class="btn btn-xs btn-jump-kline" data-contract="${esc(t.contract)}" data-tid="${esc(t.trade_id)}" type="button">看K线</button></td>
            </tr>
          `;
        }).join("")}
      </tbody>
    `;

    $("trades-table").querySelectorAll(".btn-jump-kline").forEach((btn) => {
      btn.addEventListener("click", () => {
        state.klineContract = btn.dataset.contract;
        switchTab("kline", btn.dataset.tid);
      });
    });
  }

  // ---------------- Orders ----------------

  function renderOrders() {
    const { stats } = state.orders;
    const pills = [
      `<div class="stat-pill">总委托 <strong class="num">${stats.total}</strong></div>`,
      ...Object.entries(stats.by_status || {}).map(
        ([k, v]) => `<div class="stat-pill">${esc(k)}: <strong class="num">${v}</strong></div>`
      ),
      ...Object.entries(stats.by_reason || {}).map(
        ([k, v]) => `<div class="stat-pill badge-warn">reason=${esc(k)}: <strong class="num">${v}</strong></div>`
      ),
    ];
    $("order-stats-bar").innerHTML = pills.join("");
    drawOrdersTable();
  }

  function drawOrdersTable() {
    const st = $("order-status-filter").value;
    const nonFilled = $("order-non-filled").checked;
    let list = state.orders.orders;
    if (st) list = list.filter((o) => o.status === st);
    if (nonFilled) list = list.filter((o) => o.status !== "filled");

    $("orders-table").innerHTML = `
      <thead>
        <tr>
          <th>委托号</th><th>合约</th><th>方向</th><th class="right">委量</th>
          <th class="right">成/余</th><th>TIF</th><th>状态</th><th>原因</th>
          <th class="right">均价</th><th>信号时间(BJ)</th><th>到达时间(BJ)</th><th>终态时间(BJ)</th>
        </tr>
      </thead>
      <tbody>
        ${list.map((o) => `
          <tr class="num ${o.status !== "filled" ? "row-roll" : ""}">
            <td>${esc(o.order_id)}</td>
            <td><span class="contract-pill" style="${contractStyle(o.contract)}">${esc(o.contract)}</span></td>
            <td class="${o.side === "buy" ? "side-buy" : "side-sell"}">${esc(o.side)}</td>
            <td class="right">${o.qty}</td>
            <td class="right">${o.filled_qty} / ${o.leaves_qty}</td>
            <td>${esc(o.tif)}</td>
            <td><span class="badge ${o.status === "filled" ? "badge-ok" : "badge-warn"}">${esc(o.status)}</span></td>
            <td>${esc(o.reason || "—")}</td>
            <td class="right">${o.avg_price !== null ? fmtNum(o.avg_price, 2) : "—"}</td>
            <td>${esc(o.signal_ts)}</td>
            <td>${esc(o.arrive_ts)}</td>
            <td>${esc(o.fill_ts || "—")}</td>
          </tr>
        `).join("")}
      </tbody>
    `;
  }

  // ---------------- Manifest ----------------

  function renderManifest() {
    const m = state.detail.manifest;
    const exec = m.execution || {};
    const repos = m.repos || {};
    const data = m.data || {};

    const kvCard = (title, rows) => `
      <div class="card">
        <div class="card-header"><h3>${esc(title)}</h3></div>
        <table class="kv-table num">
          <tbody>
            ${rows.map(([k, v]) => `<tr><td>${esc(k)}</td><td>${esc(typeof v === "object" && v !== null ? JSON.stringify(v) : String(v ?? "—"))}</td></tr>`).join("")}
          </tbody>
        </table>
      </div>
    `;

    $("manifest-cards").innerHTML =
      kvCard("执行与费率参数", [
        ["bot_id", m.bot_id],
        ["symbols", (m.symbols || []).join(", ")],
        ["from / to", `${m.from_day} .. ${m.to_day} (${m.trading_days} 天)`],
        ["warmup", `${m.warmup_days_act} / ${m.warmup_days_req} 天`],
        ["roll_rehydrate", m.roll_rehydrate],
        ["latency_ms", exec.latency_ms],
        ["response_latency_ms", exec.response_latency_ms],
        ["slippage_ticks", exec.slippage_ticks],
        ["book_size", exec.book_size],
        ["fees", m.fees],
      ]) +
      kvCard("策略、执行器与版本指纹", [
        ["strategies", m.strategies],
        ["executor", m.executor],
        ["data.fingerprint", data.fingerprint],
        ["data.days_loaded", data.days_loaded],
        ["yabt.rev", repos.yabt ? `${repos.yabt.rev || "installed"}${repos.yabt.dirty ? " (dirty)" : ""}` : "—"],
        ["sibyl.rev", repos.sibyl ? `${repos.sibyl.rev || "installed"}${repos.sibyl.dirty ? " (dirty)" : ""}` : "—"],
        ["luajit", m.luajit],
        ["run_dir", state.detail.run_dir],
      ]);

    $("manifest-raw").textContent = JSON.stringify(m, null, 2);
  }

  // ---------------- Compare Mode ----------------

  async function openCompareMode() {
    const ids = [...state.compareIds];
    if (ids.length < 2) return;
    state.inCompareMode = true;
    $("detail-view").classList.add("hidden");
    $("empty-state").classList.add("hidden");
    $("compare-view").classList.remove("hidden");
    renderRunsList();

    const data = await apiGet(`/api/compare?ids=${encodeURIComponent(ids.join(","))}`);
    const chart = makeChart("compare", $("compare-chart"));
    const legend = [];

    data.runs.forEach((r, idx) => {
      const color = COMPARE_COLORS[idx % COMPARE_COLORS.length];
      const series = chart.addLineSeries({ color, lineWidth: 2 });
      series.setData(r.curve.map((pt) => ({ time: pt.day, value: pt.nav })));
      legend.push(`
        <span class="legend-item num">
          <span class="legend-swatch" style="background:${color}"></span>
          ${esc(r.bot_id)} (${esc(r.run_id.slice(-15))})
        </span>
      `);
    });
    chart.timeScale().fitContent();
    $("compare-legend").innerHTML = legend.join("");

    // KPI table
    $("compare-kpi-table").innerHTML = `
      <thead>
        <tr>
          <th>Run</th><th>区间</th><th class="right">收益率</th><th class="right">净盈亏</th>
          <th class="right">最大回撤</th><th class="right">夏普</th><th class="right">成交笔数</th>
          <th class="right">手续费</th><th>账本核对</th>
        </tr>
      </thead>
      <tbody>
        ${data.runs.map((r, idx) => {
          const color = COMPARE_COLORS[idx % COMPARE_COLORS.length];
          const k = r.kpis;
          return `
            <tr class="num">
              <td><span class="legend-swatch" style="display:inline-block;background:${color};margin-right:6px;"></span>${esc(r.bot_id)} <span class="muted">${esc(r.run_id)}</span></td>
              <td>${esc(r.from_day)}..${esc(r.to_day)}</td>
              <td class="right ${pnlClass(k.return_pct)}">${fmtSigned(k.return_pct, 2)}%</td>
              <td class="right ${pnlClass(k.net_pnl)}">${fmtSigned(k.net_pnl, 2)}</td>
              <td class="right neg">${fmtNum(k.max_drawdown_pct, 2)}%</td>
              <td class="right">${k.sharpe !== null ? fmtNum(k.sharpe, 2) : "—"}</td>
              <td class="right">${k.total_trades}</td>
              <td class="right">${fmtNum(k.total_fees, 2)}</td>
              <td><span class="badge ${r.audit_ok ? "badge-ok" : "badge-err"}">${r.audit_ok ? "OK" : "MISMATCH"}</span></td>
            </tr>
          `;
        }).join("")}
      </tbody>
    `;

    // Manifest diff table
    if (data.config_diff.length === 0) {
      $("compare-diff-table").innerHTML = `<tbody><tr><td class="muted">所选运行的配置完全一致（无差异项）。</td></tr></tbody>`;
    } else {
      $("compare-diff-table").innerHTML = `
        <thead>
          <tr>
            <th>配置项</th>
            ${data.runs.map((r) => `<th>${esc(r.bot_id)} <span class="muted">${esc(r.run_id.slice(-12))}</span></th>`).join("")}
          </tr>
        </thead>
        <tbody>
          ${data.config_diff.map((d) => `
            <tr class="num">
              <td><strong>${esc(d.key)}</strong></td>
              ${data.runs.map((r) => {
                const v = d.values[r.run_id];
                const txt = v === undefined ? "—" : (typeof v === "object" ? JSON.stringify(v) : String(v));
                return `<td>${esc(txt)}</td>`;
              }).join("")}
            </tr>
          `).join("")}
        </tbody>
      `;
    }
  }

  // ---------------- Tabs & Boot ----------------

  function switchTab(tab, focusTradeId = null) {
    state.activeTab = tab;
    document.querySelectorAll("#detail-tabs .tab").forEach((b) => {
      b.classList.toggle("active", b.dataset.tab === tab);
    });
    document.querySelectorAll(".tab-panel").forEach((p) => {
      p.classList.toggle("hidden", p.id !== `tab-${tab}`);
    });
    if (tab === "overview" && state.detail) {
      renderOverview();
    } else if (tab === "kline" && state.detail) {
      renderKlineSegments();
      loadKlineForActiveContract(focusTradeId);
    }
  }

  async function refreshAll(keepSelection = true) {
    const [meta, runsRes] = await Promise.all([apiGet("/api/meta"), apiGet("/api/runs")]);
    state.meta = meta;
    state.runs = runsRes.runs || [];
    $("meta-runs-dir").textContent = meta.runs_dir || "";

    if (state.runs.length === 0) {
      $("detail-view").classList.add("hidden");
      $("compare-view").classList.add("hidden");
      $("empty-state").classList.remove("hidden");
      renderRunsList();
      return;
    }

    renderRunsList();
    if (!state.inCompareMode) {
      const target = (keepSelection && state.selectedRunId && state.runs.some((r) => r.run_id === state.selectedRunId))
        ? state.selectedRunId
        : state.runs[0].run_id;
      await selectRun(target);
    }
  }

  function bindEvents() {
    $("btn-refresh").addEventListener("click", () => refreshAll(true));
    $("run-search").addEventListener("input", renderRunsList);
    $("run-sort").addEventListener("change", renderRunsList);
    $("btn-compare").addEventListener("click", openCompareMode);
    $("btn-clear-compare").addEventListener("click", () => {
      state.compareIds.clear();
      updateCompareButtons();
      renderRunsList();
    });
    $("btn-exit-compare").addEventListener("click", () => {
      if (state.selectedRunId) selectRun(state.selectedRunId);
      else if (state.runs.length > 0) selectRun(state.runs[0].run_id);
    });

    document.querySelectorAll("#detail-tabs .tab").forEach((btn) => {
      btn.addEventListener("click", () => switchTab(btn.dataset.tab));
    });

    $("kline-period").addEventListener("change", () => {
      $("kline-period").dataset.userChanged = "1";
      loadKlineForActiveContract();
    });
    $("kline-warmup").addEventListener("change", () => loadKlineForActiveContract());

    $("trade-contract-filter").addEventListener("change", drawTradesTable);
    $("trade-roll-only").addEventListener("change", drawTradesTable);
    $("trade-bad-only").addEventListener("change", drawTradesTable);
    $("order-status-filter").addEventListener("change", drawOrdersTable);
    $("order-non-filled").addEventListener("change", drawOrdersTable);
  }

  bindEvents();
  refreshAll(false).catch((err) => {
    $("runs-count").textContent = "加载失败: " + err.message;
  });
})();
