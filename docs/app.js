(() => {
  "use strict";

  const STORAGE_KEYS = {
    watchlist: "hkbb_watchlist_v1",
    proMode: "hkbb_pro_mode_v1",
    theme: "color-scheme",
  };

  const DEFAULT_ANALYSIS_HEADERS = [
    "累計比例",
    "股號",
    "公司名稱",
    "回購總代價原幣",
    "回購股數",
    "最高價",
    "最低價",
    "幣種",
    "方式",
    "擬註銷",
    "庫存股",
    "授權下累計回購股數",
    "證券類別",
  ];

  const HEADER_ALIAS = {
    "累計回購佔授權決議日已發行股本比例": "累計比例",
    "五位文字股號": "股號",
    "官方核實繁體中文公司名稱": "公司名稱",
  };

  const ANALYSIS_SHEETS = new Set(["raw", "pct", "amount"]);
  const FREE_COMPANY_DEMOS = new Set(["00700", "00005"]);
  const desktopTableMq = window.matchMedia("(min-width: 768px)");

  const DEFAULT_FX = { HKD: 1.0, RMB: 1.08, CNY: 1.08, USD: 7.78, GBP: 9.85, EUR: 8.25 };

  // Global App State
  const state = {
    view: "overview", // overview | diff | screener | company | pro
    prevView: null,
    staticMode:
      window.location.hostname.endsWith(".github.io") ||
      window.location.pathname.includes("/docs/"),
    proMode: loadProMode(), // "pro" (default 7-day trial preview) | "free"
    selectedPlan: "yearly", // "yearly" (HK$168/年) | "monthly" (HK$18/月)
    offerCodeNote: "",
    watchlist: loadWatchlist(),

    // Cloud v2 DB
    manifest: null,
    companies: [],
    companyMap: new Map(),
    diffLatest: null,
    dbLoaded: false,
    dbError: null,
    fxToHkd: { ...DEFAULT_FX },

    // Live quotes
    liveQuoteStatus: "idle", // idle | loading | connected | offline
    liveQuoteTime: "",
    liveQuoteCount: 0,

    // Lazy caches
    finShardCache: new Map(), // digit -> object
    finDirectCache: new Map(), // code -> object
    ledgerCache: new Map(), // year -> { cols, rows }

    // Overview UI
    chartMode: "monthly", // monthly | yearly
    kingMode: "latest", // latest | d30 | yield | sy | all

    // Diff UI
    diffMode: "t_vs_t1", // t_vs_t1 | 5d_vs_prev5d | 20d_vs_prev20d | custom
    diffSubTab: "newly_joined", // newly_joined | paused | streak_paused | continuing
    diffJoinedFilter: "all", // all | first_time | resumed
    customDateA: "",
    customDateB: "",
    customDiffResult: null,
    customDiffLoading: false,

    // Screener UI
    scrQuery: "",
    scrPreset: "", // "" | cash_cow | dip_cancel | streak_king | fresh_break
    scrDrawerOpen: false,
    scrPeriod: "ttm", // latest | 7d | 30d | 90d | ytd | ttm | 2024 | 2025 | 2026 | all
    scrMinAmtYi: "",
    scrMinBuybackYield: "",
    scrMinSy: "",
    scrMinStreak: "",
    scrBelowVwap: false,
    scrCancelOnly: false,
    scrDiffStatus: "all",
    scrMaxPe: "",
    scrMaxPb: "",
    scrMinDiv: "",
    scrMinRoe: "",
    scrPositiveFcf: false,
    scrNetCashOnly: false,
    scrFcfCover1x: false,
    scrWatchOnly: false,
    scrSort: "alpha_desc",
    scrLimit: 40,
    scrInitialized: false,

    // Company 360 UI
    selectedCode: "00700",
    stmtTab: "income", // income | balance | cashflow | highlights
    companyDetail: null,
    companyDetailLoading: false,
    timelineYear: "ALL",
    timelineRows: [],
    timelineLoading: false,
    timelineLoadedYears: new Set(),
    companyInitialized: false,

    // Pro / Excel UI
    proSubTab: "excel", // excel | membership
    excelDates: [],
    excelDate: null,
    excelReport: null,
    excelSheet: "amount",
    excelQuery: "",
    excelFreezeLeft: desktopTableMq.matches,
    excelFreezeUserToggled: false,
    excelSelectedRowKey: null,
    excelReqId: 0,
    proInitialized: false,
  };

  // DOM refs
  const appMain = document.getElementById("app-main");
  const tooltipEl = document.getElementById("chart-tooltip");
  const toastEl = document.getElementById("toast");
  const proDialog = document.getElementById("pro-dialog");
  const alphaDialog = document.getElementById("alpha-dialog");
  const viewEls = {
    overview: document.getElementById("view-overview"),
    diff: document.getElementById("view-diff"),
    screener: document.getElementById("view-screener"),
    company: document.getElementById("view-company"),
    pro: document.getElementById("view-pro"),
  };

  // ==========================================================================
  // Persistence & Utilities
  // ==========================================================================
  function loadWatchlist() {
    try {
      const raw = localStorage.getItem(STORAGE_KEYS.watchlist);
      if (raw === null) return new Set(["00700", "00005", "01299"]);
      const arr = JSON.parse(raw);
      return new Set(Array.isArray(arr) ? arr.map(normCode).filter(Boolean) : []);
    } catch (_) {
      return new Set(["00700", "00005", "01299"]);
    }
  }

  function saveWatchlist() {
    try {
      localStorage.setItem(STORAGE_KEYS.watchlist, JSON.stringify([...state.watchlist]));
    } catch (_) {}
  }

  function loadProMode() {
    try {
      const val = localStorage.getItem(STORAGE_KEYS.proMode);
      return val === "free" ? "free" : "pro";
    } catch (_) {
      return "pro";
    }
  }

  function saveProMode(mode) {
    state.proMode = mode === "free" ? "free" : "pro";
    try {
      localStorage.setItem(STORAGE_KEYS.proMode, state.proMode);
    } catch (_) {}
    updateGlobalProChrome();
  }

  function isPro() {
    return state.proMode === "pro";
  }

  function normCode(c) {
    const s = String(c ?? "").trim();
    if (!s) return "";
    return /^\d+$/.test(s) ? s.padStart(5, "0") : s.toUpperCase();
  }

  function matchesStockQuery(item, rawQuery, includeCurrency = false) {
    const q = String(rawQuery ?? "").trim().toLowerCase();
    if (!q) return true;
    const code = normCode(item?.code);
    const nameZh = String(item?.name_zh ?? "").toLowerCase();
    const companyEn = String(item?.company_en ?? "").toLowerCase();
    if (/^\d{1,5}$/.test(q)) {
      return code === q.padStart(5, "0") || nameZh.includes(q) || companyEn.includes(q);
    }
    if (
      code.toLowerCase().includes(q) ||
      nameZh.includes(q) ||
      companyEn.includes(q)
    ) {
      return true;
    }
    return includeCurrency && String(item?.currency ?? "").toLowerCase().includes(q);
  }

  function escapeHtml(str) {
    return String(str ?? "")
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;")
      .replace(/'/g, "&#39;");
  }

  function isNum(v) {
    return typeof v === "number" && Number.isFinite(v);
  }

  function fmtHkdCompact(val) {
    if (!isNum(val)) return "—";
    const abs = Math.abs(val);
    const sign = val < 0 ? "-" : "";
    if (abs >= 1e12) return `${sign}$${(abs / 1e12).toFixed(2)}兆`;
    if (abs >= 1e8) return `${sign}$${(abs / 1e8).toFixed(abs >= 1e10 ? 1 : 2)}億`;
    if (abs >= 1e4) return `${sign}$${(abs / 1e4).toFixed(0)}萬`;
    return `${sign}$${Math.round(abs).toLocaleString("en-US")}`;
  }

  function fmtYiPlain(val, digits = 2) {
    if (!isNum(val)) return "—";
    return (val / 1e8).toLocaleString("en-US", {
      minimumFractionDigits: digits,
      maximumFractionDigits: digits,
    });
  }

  function fmtStmtVal(val, isPct) {
    if (!isNum(val)) return "—";
    if (isPct) return `${val.toFixed(2)}%`;
    const abs = Math.abs(val);
    const sign = val < 0 ? "-" : "";
    if (abs >= 1e8) return `${sign}${(abs / 1e8).toLocaleString("en-US", { maximumFractionDigits: abs >= 1e10 ? 1 : 2 })}億`;
    if (abs >= 1e4) return `${sign}${(abs / 1e4).toLocaleString("en-US", { maximumFractionDigits: 0 })}萬`;
    return `${sign}${abs.toLocaleString("en-US", { maximumFractionDigits: 2 })}`;
  }

  function fmtPct(val, digits = 2, showSign = false) {
    if (!isNum(val)) return "—";
    const prefix = showSign && val > 0 ? "+" : "";
    return `${prefix}${val.toFixed(digits)}%`;
  }

  function fmtNum(val, digits = 2) {
    if (!isNum(val)) return "—";
    return val.toLocaleString("en-US", { minimumFractionDigits: digits, maximumFractionDigits: digits });
  }

  function fmtInt(val) {
    if (!isNum(val)) return "—";
    return Math.round(val).toLocaleString("en-US");
  }

  function fmtPrice(val) {
    if (!isNum(val)) return "—";
    return val.toLocaleString("en-US", {
      minimumFractionDigits: val < 10 ? 3 : 2,
      maximumFractionDigits: val < 10 ? 3 : 2,
    });
  }

  function fmtExcelPct(val) {
    if (val == null || val === "") return "";
    return `${(Number(val) * 100).toFixed(4)}%`;
  }

  function fmtExcelInt(val) {
    if (val == null || val === "") return "";
    if (typeof val === "string") return val;
    return Math.round(Number(val)).toLocaleString("en-US");
  }

  function fmtExcelPrice(val) {
    if (val == null || val === "") return "";
    return Number(val).toLocaleString("en-US", { minimumFractionDigits: 2, maximumFractionDigits: 2 });
  }

  function fmtMandatePct(val) {
    if (!isNum(val)) return "—";
    return `${(val * 100).toFixed(2)}%`;
  }

  function signedClass(val) {
    if (!isNum(val) || val === 0) return "";
    return val > 0 ? "positive" : "negative";
  }

  function currencyRank(curr) {
    const c = String(curr || "").toUpperCase();
    if (c === "HKD") return 0;
    if (c === "RMB" || c === "CNY") return 1;
    return 2;
  }

  function shortYear(dt) {
    const s = String(dt || "");
    const m = s.match(/^(\d{4})/);
    return m ? m[1] : s;
  }

  function fyLabel(dt) {
    const s = String(dt || "");
    if (!s) return "—";
    const m = s.match(/^(\d{4})-(\d{2})/);
    if (!m) return s;
    return m[2] === "12" ? `FY${m[1]}` : `${m[1]}/${m[2]}`;
  }

  function alphaColor(score) {
    if (!isNum(score)) return "var(--muted)";
    if (score >= 75) return "var(--green)";
    if (score >= 55) return "var(--navy)";
    if (score >= 40) return "var(--amber)";
    return "var(--red)";
  }

  function renderAlphaRing(score, size = 40, interactive = false) {
    const s = isNum(score) ? Math.max(0, Math.min(100, Math.round(score))) : null;
    const stroke = 3.5;
    const r = (size - stroke) / 2;
    const circ = 2 * Math.PI * r;
    const offset = s == null ? circ : circ * (1 - s / 100);
    const col = alphaColor(s);
    const label = s == null ? "—" : String(s);
    const svg = `
      <svg width="${size}" height="${size}" viewBox="0 0 ${size} ${size}" aria-hidden="true">
        <circle cx="${size / 2}" cy="${size / 2}" r="${r}" fill="none" stroke="var(--surface-2)" stroke-width="${stroke}" />
        <circle cx="${size / 2}" cy="${size / 2}" r="${r}" fill="none" stroke="${col}" stroke-width="${stroke}"
          stroke-linecap="round" stroke-dasharray="${circ.toFixed(1)}" stroke-dashoffset="${offset.toFixed(1)}"
          transform="rotate(-90 ${size / 2} ${size / 2})" />
        <text x="50%" y="50%" dominant-baseline="central" text-anchor="middle"
          fill="${col}" font-size="${Math.round(size * 0.31)}" font-weight="800" class="tabular">${label}</text>
      </svg>
    `;
    if (!interactive) return svg;
    return `<button type="button" class="alpha-ring-btn" data-action="open-alpha" aria-label="Alpha 評分 ${label} 分，點擊查看五大支柱">${svg}<span class="alpha-ring-caption">Alpha 評分 ⓘ</span></button>`;
  }

  function fundingPillClass(tag) {
    const t = String(tag || "");
    if (t.includes("現金牛")) return "pill-green";
    if (t.includes("穩健")) return "pill-navy";
    if (t.includes("借債")) return "pill-red";
    if (t.includes("金融")) return "pill-gold";
    return "pill-muted";
  }

  function valTagClass(tag) {
    const t = String(tag || "");
    if (t.includes("低估") || t.includes("現金牛")) return "pill-green";
    if (t.includes("合理")) return "pill-navy";
    if (t.includes("偏高")) return "pill-red";
    return "pill-muted";
  }

  function diffStatusBadge(c) {
    const st = c.diff_status;
    if (st === "newly_joined") return `<span class="pill pill-green">🌟 首次破冰</span>`;
    if (st === "resumed") return `<span class="pill pill-green">🔄 暫停重啟</span>`;
    if (st === "continuing") return `<span class="pill pill-navy">🔥 連買 ${fmtInt(c.streak_days || 1)} 日</span>`;
    if (st === "paused") return `<span class="pill pill-red">⏸ 當日暫停</span>`;
    if (st === "streak_paused") return `<span class="pill pill-amber">⚠️ 斷纜預警</span>`;
    return "";
  }

  let toastTimer = null;
  function showToast(msg) {
    if (!toastEl) return;
    toastEl.textContent = msg;
    toastEl.classList.add("show");
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => toastEl.classList.remove("show"), 2600);
  }

  function hideTooltip() {
    if (tooltipEl) tooltipEl.hidden = true;
  }

  function showTooltip(html, clientX, clientY) {
    if (!tooltipEl) return;
    tooltipEl.innerHTML = html;
    tooltipEl.hidden = false;
    const pad = 12;
    const rect = tooltipEl.getBoundingClientRect();
    let x = clientX + 12;
    let y = clientY - rect.height - 12;
    if (x + rect.width + pad > window.innerWidth) x = Math.max(pad, window.innerWidth - rect.width - pad);
    if (y < pad) y = Math.min(window.innerHeight - rect.height - pad, clientY + 14);
    tooltipEl.style.left = `${x}px`;
    tooltipEl.style.top = `${y}px`;
  }

  // Light-dismiss fallback for browsers without <dialog closedby="any"> (e.g. Safari)
  function attachDialogLightDismiss(dialog) {
    if (!dialog || "closedBy" in HTMLDialogElement.prototype) return;
    const isOutside = (e) => {
      const r = dialog.getBoundingClientRect();
      return e.clientX < r.left || e.clientX > r.right || e.clientY < r.top || e.clientY > r.bottom;
    };
    let pressedOutside = false;
    dialog.addEventListener("pointerdown", (e) => {
      pressedOutside = isOutside(e);
    });
    dialog.addEventListener("pointerup", (e) => {
      if (pressedOutside && isOutside(e)) dialog.close();
    });
  }

  attachDialogLightDismiss(proDialog);
  attachDialogLightDismiss(alphaDialog);

  // ==========================================================================
  // Fetch & Data Layer
  // ==========================================================================
  async function fetchApiJson(url) {
    let res;
    try {
      res = await fetch(url, { cache: "no-store" });
    } catch (_) {
      const err = new Error("API unavailable");
      err.isApiUnavailable = true;
      throw err;
    }
    const ct = res.headers.get("content-type") || "";
    if (!ct.includes("application/json")) {
      const err = new Error(`Non-JSON response (HTTP ${res.status})`);
      err.isApiUnavailable = true;
      throw err;
    }
    const data = await res.json().catch(() => null);
    if (!res.ok) {
      const err = new Error(data?.detail || `載入失敗（HTTP ${res.status}）`);
      err.isApiJsonError = true;
      throw err;
    }
    if (!data) {
      const err = new Error("Invalid JSON");
      err.isApiUnavailable = true;
      throw err;
    }
    return data;
  }

  async function fetchStaticJson(url) {
    const res = await fetch(url, { cache: "no-store" });
    if (!res.ok) throw new Error(`HTTP ${res.status} (${url})`);
    return res.json();
  }

  async function fetchSmartJson(apiUrl, staticUrl) {
    if (!state.staticMode && apiUrl) {
      try {
        return await fetchApiJson(apiUrl);
      } catch (err) {
        if (!err?.isApiJsonError) state.staticMode = true;
        else throw err;
      }
    }
    return fetchStaticJson(staticUrl);
  }

  function normalizeDiffPayload(raw) {
    if (!raw) return null;
    if (raw.diffs && typeof raw.diffs === "object") return raw.diffs;
    return raw;
  }

  async function loadCoreDb(force = false) {
    if (state.dbLoaded && !force) return;
    state.dbError = null;
    try {
      const [manifest, rawCompanies, rawDiff] = await Promise.all([
        fetchSmartJson("./api/v2/manifest", "./data/db/manifest.json"),
        fetchSmartJson("./api/v2/companies", "./data/db/companies.json"),
        fetchSmartJson("./api/v2/diff?mode=t_vs_t1", "./data/db/diff_latest.json").catch(() => null),
      ]);

      state.manifest = manifest;
      if (manifest?.fx_to_hkd && typeof manifest.fx_to_hkd === "object") {
        state.fxToHkd = { ...DEFAULT_FX, ...manifest.fx_to_hkd };
      }
      const list = Array.isArray(rawCompanies)
        ? rawCompanies
        : Array.isArray(rawCompanies?.companies)
          ? rawCompanies.companies
          : [];
      state.companies = list;
      state.companyMap = new Map(list.map((c) => [normCode(c.code), c]));
      state.diffLatest = normalizeDiffPayload(rawDiff);
      state.dbLoaded = true;

      if (!state.companyMap.has(state.selectedCode) && list.length) {
        state.selectedCode = state.companyMap.has("00700") ? "00700" : normCode(list[0].code);
      }

      const tds = manifest?.trading_dates || [];
      if (tds.length && !state.customDateA) {
        state.customDateA = tds[tds.length - 1];
        state.customDateB = tds.length >= 2 ? tds[tds.length - 2] : tds[0];
      }

      updateGlobalSyncChrome();
      updateDiffBadges();
      renderCurrentView();

      // Non-blocking background live quote overlay
      refreshLiveQuotesInBackground();
    } catch (err) {
      state.dbError = err?.message || "無法載入 2024–2026 回購資料庫";
      updateGlobalSyncChrome();
      renderCurrentView();
    }
  }

  // Lazy Load 3-Year 3-Statements Shard
  async function loadCompanyFinancials(code) {
    const c = normCode(code);
    if (!c) return null;
    if (state.finDirectCache.has(c)) return state.finDirectCache.get(c);

    if (!state.staticMode) {
      try {
        const direct = await fetchApiJson(`./api/v2/financials/${encodeURIComponent(c)}`);
        const entry = direct?.financials || direct;
        if (entry && (entry.years || entry.income_statement)) {
          state.finDirectCache.set(c, entry);
          return entry;
        }
      } catch (err) {
        if (!err?.isApiJsonError) state.staticMode = true;
      }
    }

    const digit = c.slice(-1);
    if (!/^\d$/.test(digit)) return null;
    let shard = state.finShardCache.get(digit);
    if (!shard) {
      try {
        shard = await fetchStaticJson(`./data/db/financials/fin_${digit}.json`);
        state.finShardCache.set(digit, shard || {});
      } catch (_) {
        shard = {};
        state.finShardCache.set(digit, shard);
      }
    }
    const found = shard[c] || null;
    if (found) state.finDirectCache.set(c, found);
    return found;
  }

  // Lazy Load Annual Ledger Shard (2024 / 2025 / 2026)
  async function loadLedgerYear(year) {
    const y = String(year);
    if (state.ledgerCache.has(y)) return state.ledgerCache.get(y);
    try {
      const data = await fetchStaticJson(`./data/db/ledger_${encodeURIComponent(y)}.json`);
      const cols = Array.isArray(data?.columns)
        ? data.columns
        : ["td", "pd", "code", "shares", "agg", "high", "low", "curr", "amt_hkd", "cancel", "treasury", "cum_sh", "cum_pct", "method", "late"];
      const idx = {};
      cols.forEach((name, i) => { idx[name] = i; });
      const parsed = { year: y, cols, idx, rows: Array.isArray(data?.rows) ? data.rows : [] };
      state.ledgerCache.set(y, parsed);
      return parsed;
    } catch (_) {
      return null;
    }
  }

  // ==========================================================================
  // Live Intraday Quote Overlay (Tencent qt.gtimg.cn, GBK decoded)
  // ==========================================================================
  function parseTencentLine(line) {
    const eq = line.indexOf('="');
    if (eq < 0) return null;
    const payload = line.slice(eq + 2).trim().replace(/";?$/, "");
    if (!payload) return null;
    const parts = payload.split("~");
    if (parts.length < 46) return null;
    const code = normCode(parts[2]);
    if (!code) return null;

    const toF = (v) => {
      if (v == null || v === "" || v === "-") return null;
      const n = Number(v);
      return Number.isFinite(n) ? n : null;
    };

    let price = toF(parts[3]);
    const prevClose = toF(parts[4]);
    if ((!price || price <= 0) && prevClose && prevClose > 0) price = prevClose;
    if (!price || price <= 0) return null;

    const peStatic = toF(parts[39]);
    const peTtm = parts.length > 57 ? toF(parts[57]) : null;
    const totalMcapYi = toF(parts[45]);
    const hkMcapYi = toF(parts[44]);
    const divYield = parts.length > 47 ? toF(parts[47]) : null;
    const high52w = parts.length > 48 ? toF(parts[48]) : null;
    const low52w = parts.length > 49 ? toF(parts[49]) : null;
    const pb = parts.length > 58 ? toF(parts[58]) : null;
    const quoteCurrency = parts.length > 75 && parts[75] ? parts[75].trim().toUpperCase() : "HKD";

    return {
      code,
      price,
      changePct: toF(parts[32]),
      quoteTime: (parts[30] || "").trim(),
      peTtm: peTtm && peTtm > 0 ? peTtm : peStatic && peStatic > 0 ? peStatic : null,
      pb: pb && pb > 0 ? pb : null,
      divYield: divYield != null && divYield >= 0 ? divYield : null,
      high52w,
      low52w,
      marketCapHkd: totalMcapYi && totalMcapYi > 0 ? totalMcapYi * 1e8 : hkMcapYi && hkMcapYi > 0 ? hkMcapYi * 1e8 : null,
      quoteCurrency,
    };
  }

  function applyQuoteToCompany(c, q) {
    const fx = state.fxToHkd[q.quoteCurrency] || 1.0;
    const priceHkd = q.price * fx;
    c.price = Math.round(priceHkd * 1000) / 1000;
    if (isNum(q.changePct)) c.change_pct = q.changePct;
    if (q.quoteCurrency) c.quote_currency = q.quoteCurrency;
    if (isNum(q.high52w) && q.high52w > 0) c.high_52w = Math.round(q.high52w * fx * 1000) / 1000;
    if (isNum(q.low52w) && q.low52w > 0) c.low_52w = Math.round(q.low52w * fx * 1000) / 1000;
    if (isNum(q.marketCapHkd) && q.marketCapHkd > 0) c.market_cap_hkd = q.marketCapHkd * fx;
    if (isNum(q.peTtm)) c.pe_ttm = Math.round(q.peTtm * 100) / 100;
    if (isNum(q.pb)) c.pb = Math.round(q.pb * 100) / 100;
    if (isNum(q.divYield)) c.dividend_yield_pct = Math.round(q.divYield * 100) / 100;

    if (isNum(c.market_cap_hkd) && c.market_cap_hkd > 0) {
      if (isNum(c.buyback_ttm_hkd)) {
        c.buyback_yield_ttm_pct = Math.round((c.buyback_ttm_hkd / c.market_cap_hkd) * 10000) / 100;
      }
      if (isNum(c.dividend_yield_pct) || isNum(c.buyback_yield_ttm_pct)) {
        c.shareholder_yield_pct = Math.round(((c.dividend_yield_pct || 0) + (c.buyback_yield_ttm_pct || 0)) * 100) / 100;
      }
      if (isNum(c.net_cash_hkd)) {
        c.net_cash_to_mcap_pct = Math.round((c.net_cash_hkd / c.market_cap_hkd) * 10000) / 100;
      }
    }
    if (isNum(c.vwap_90d_hkd) && c.vwap_90d_hkd > 0 && isNum(c.price)) {
      c.price_vs_vwap_90d_pct = Math.round(((c.price - c.vwap_90d_hkd) / c.vwap_90d_hkd) * 10000) / 100;
    }
    if (isNum(c.vwap_all_hkd) && c.vwap_all_hkd > 0 && isNum(c.price)) {
      c.price_vs_vwap_all_pct = Math.round(((c.price - c.vwap_all_hkd) / c.vwap_all_hkd) * 10000) / 100;
    }
  }

  let quoteBusy = false;
  async function refreshLiveQuotesInBackground(priorityOnly = false) {
    if (quoteBusy || !state.companies.length) return;
    quoteBusy = true;
    state.liveQuoteStatus = "loading";
    updateGlobalSyncChrome();

    const ordered = [];
    const seen = new Set();
    const push = (code) => {
      const c = normCode(code);
      if (c && /^\d{5}$/.test(c) && !seen.has(c) && state.companyMap.has(c)) {
        seen.add(c);
        ordered.push(c);
      }
    };
    push(state.selectedCode);
    state.watchlist.forEach(push);
    state.companies.forEach((c) => push(c.code));

    const target = priorityOnly ? ordered.slice(0, 80) : ordered.slice(0, 240);
    const batches = [];
    for (let i = 0; i < target.length; i += 40) batches.push(target.slice(i, i + 40));

    let updatedCount = 0;
    let latestTime = "";
    const decoder = typeof TextDecoder !== "undefined" ? new TextDecoder("gbk") : null;

    for (const batch of batches) {
      try {
        const url = `https://qt.gtimg.cn/q=${batch.map((c) => `hk${c}`).join(",")}`;
        const ctrl = new AbortController();
        const timer = setTimeout(() => ctrl.abort(), 7000);
        const res = await fetch(url, { signal: ctrl.signal, cache: "no-store" });
        clearTimeout(timer);
        if (!res.ok) continue;
        const buf = await res.arrayBuffer();
        const text = decoder ? decoder.decode(buf) : new TextDecoder("utf-8").decode(buf);
        for (const line of text.split(/\r?\n/)) {
          const q = parseTencentLine(line);
          if (!q) continue;
          const comp = state.companyMap.get(q.code);
          if (comp) {
            applyQuoteToCompany(comp, q);
            updatedCount += 1;
            if (q.quoteTime && q.quoteTime > latestTime) latestTime = q.quoteTime;
          }
        }
      } catch (_) {
        // Offline or blocked CORS — fail silently and keep static valuation snapshot
        break;
      }
    }

    quoteBusy = false;
    if (updatedCount > 0) {
      state.liveQuoteStatus = "connected";
      state.liveQuoteCount = updatedCount;
      state.liveQuoteTime = latestTime;
      updateGlobalSyncChrome();
      // Gently refresh active view only if user isn't actively typing inside screener input
      const activeTag = document.activeElement?.tagName;
      if (state.view === "overview") renderOverview();
      else if (state.view === "company" && activeTag !== "INPUT") renderCompanyBody();
      else if (state.view === "screener" && activeTag !== "INPUT") renderScreenerResults();
    } else {
      state.liveQuoteStatus = "offline";
      updateGlobalSyncChrome();
    }
  }

  // ==========================================================================
  // Chrome & Navigation
  // ==========================================================================
  function updateGlobalSyncChrome() {
    const m = state.manifest;
    const dot = document.getElementById("sidebar-sync-dot");
    const txt = document.getElementById("sidebar-sync-text");
    if (dot && txt) {
      if (state.dbError) {
        dot.className = "sync-dot warn";
        txt.textContent = "資料庫待同步";
      } else if (m) {
        dot.className = "sync-dot pulse";
        txt.textContent = `${m.latest_trading_date || "—"} · ${m.total_companies || 0} 家`;
      } else {
        dot.className = "sync-dot";
        txt.textContent = "連線中…";
      }
    }
    updateGlobalProChrome();
  }

  function updateGlobalProChrome() {
    const sideStatus = document.getElementById("sidebar-pro-status");
    const headerBtn = document.getElementById("btn-pro-header");
    if (sideStatus) sideStatus.textContent = isPro() ? "Pro 試用啟用" : "免費版預覽";
    if (headerBtn) headerBtn.textContent = isPro() ? "PRO ✓" : "HK$18/月";
  }

  function updateDiffBadges() {
    const t = state.diffLatest?.t_vs_t1;
    const n = (t?.newly_joined?.length || 0) + (t?.streak_paused?.length || 0);
    const sideBadge = document.getElementById("sidebar-diff-badge");
    const botDot = document.getElementById("bottom-diff-dot");
    if (sideBadge) {
      sideBadge.hidden = n === 0;
      sideBadge.textContent = String(n);
    }
    if (botDot) botDot.hidden = n === 0;
  }

  function navigateTo(view, opts = {}) {
    if (!viewEls[view]) return;
    if (opts.fromUser && state.view !== view) {
      state.prevView = state.view;
    } else if (opts.keepPrev) {
      state.prevView = state.view;
    }
    state.view = view;
    hideTooltip();

    Object.entries(viewEls).forEach(([k, el]) => {
      el.hidden = k !== view;
    });

    document.querySelectorAll("[data-nav]").forEach((btn) => {
      if (btn.dataset.nav === view) btn.setAttribute("aria-current", "page");
      else btn.removeAttribute("aria-current");
    });

    if (opts.diffSubTab) state.diffSubTab = opts.diffSubTab;
    if (opts.diffMode) state.diffMode = opts.diffMode;
    if (opts.code) {
      state.selectedCode = normCode(opts.code);
      state.companyDetail = null;
      state.timelineRows = [];
      state.timelineLoadedYears = new Set();
    }
    if (opts.proSubTab) state.proSubTab = opts.proSubTab;

    renderCurrentView();
    if (view !== "pro" || state.proSubTab === "membership") {
      appMain.scrollTop = 0;
    }
  }

  function openCompany(code) {
    const c = normCode(code);
    if (!c) return;
    state.prevView = state.view;
    navigateTo("company", { code: c, keepPrev: true });
    loadAndShowCompanyDetails(c);
  }

  function renderCurrentView() {
    if (state.view === "overview") renderOverview();
    else if (state.view === "diff") renderDiffView();
    else if (state.view === "screener") renderScreenerView();
    else if (state.view === "company") renderCompanyView();
    else if (state.view === "pro") renderProView();
  }

  function toggleWatchlist(code) {
    const c = normCode(code);
    if (!c) return;
    if (state.watchlist.has(c)) {
      state.watchlist.delete(c);
      showToast(`已將 ${c} 移出自選股`);
    } else {
      state.watchlist.add(c);
      showToast(`⭐ 已加入自選股：${c}`);
    }
    saveWatchlist();
    document.querySelectorAll(`[data-star="${CSS.escape(c)}"]`).forEach((btn) => {
      const w = state.watchlist.has(c);
      btn.classList.toggle("watched", w);
      btn.textContent = w ? "★" : "☆";
      btn.setAttribute("aria-label", w ? `移出自選 ${c}` : `加入自選 ${c}`);
    });
    if (state.view === "screener" && state.scrWatchOnly) renderScreenerResults();
    if (state.view === "pro" && state.proSubTab === "membership") renderMembershipPane();
  }

  function starBtnHtml(code) {
    const c = normCode(code);
    const w = state.watchlist.has(c);
    return `<button type="button" class="star-btn ${w ? "watched" : ""}" data-action="star" data-star="${escapeHtml(c)}" aria-label="${w ? "移出自選" : "加入自選"} ${escapeHtml(c)}" title="${w ? "移出自選" : "加入自選"}">${w ? "★" : "☆"}</button>`;
  }

  // ==========================================================================
  // View 1: Overview (總覽)
  // ==========================================================================
  function renderOverview() {
    const host = viewEls.overview;
    if (state.dbError) {
      host.innerHTML = `
        <div class="status-box">
          <div style="font-size:15px;font-weight:800;color:var(--text);margin-bottom:6px">暫時未能讀取 2024–2026 回購資料庫</div>
          <div style="margin-bottom:12px">${escapeHtml(state.dbError)}</div>
          <div style="display:flex;gap:8px;justify-content:center;flex-wrap:wrap">
            <button type="button" class="btn btn-primary" data-action="retry-db">重新載入</button>
            <button type="button" class="btn" data-action="go-excel">前往 6 分頁中文 Excel</button>
          </div>
        </div>
      `;
      return;
    }
    if (!state.manifest || !state.companies.length) return;

    const m = state.manifest;
    const yearly = m.market_yearly || [];
    const monthly = m.market_monthly || [];
    const totalAllHkd = yearly.reduce((s, y) => s + (y.total_hkd || 0), 0);
    const latestYearObj = yearly[yearly.length - 1] || {};
    const ytdHkd = latestYearObj.total_hkd || 0;
    const ytdLabel = latestYearObj.year || (m.latest_trading_date || "").slice(0, 4);
    const latestTd = m.latest_trading_date || "—";
    const latestDayHkd = state.companies.reduce((s, c) => s + (c.buyback_latest_hkd || 0), 0);
    const latestDayCount = state.companies.filter((c) => (c.buyback_latest_hkd || 0) > 0).length;

    const cancelSum = yearly.reduce((s, y) => s + (y.cancel_shares || 0), 0);
    const treasSum = yearly.reduce((s, y) => s + (y.treasury_shares || 0), 0);
    const cancelPct = cancelSum + treasSum > 0 ? (cancelSum / (cancelSum + treasSum)) * 100 : null;

    const liveLabel =
      state.liveQuoteStatus === "connected"
        ? `🟢 即時報價 ${state.liveQuoteCount} 隻`
        : state.liveQuoteStatus === "loading"
          ? "↻ 疊加即時報價中…"
          : "基準靜態估值";

    const diffT = state.diffLatest?.t_vs_t1 || {};
    const joined = diffT.newly_joined || [];
    const streakPaused = diffT.streak_paused || [];

    const kings = getKingList(state.kingMode);

    host.innerHTML = `
      <div class="sync-strip">
        <div class="sync-strip-left">
          <span class="sync-dot ${state.liveQuoteStatus === "offline" ? "warn" : "pulse"}"></span>
          <div class="tabular">
            <strong>每日自動更新資料庫</strong> · 2024-01-01 至今 <strong>${fmtInt((m.trading_dates || []).length)}</strong> 交易日 ／ <strong>${fmtInt(m.total_records)}</strong> 筆紀錄 ／ <strong>${fmtInt(m.total_companies)}</strong> 家公司
          </div>
        </div>
        <div class="sync-strip-right tabular">
          <span class="pill pill-muted">${escapeHtml(liveLabel)}</span>
          <span class="muted">${escapeHtml(m.updated_at_hkt || "")}</span>
          <button type="button" class="btn btn-sm" data-action="refresh-all">刷新</button>
          <button type="button" class="btn btn-sm btn-gold" data-action="open-pro-dialog">${isPro() ? "Pro 已啟用" : "HK$18/月"}</button>
        </div>
      </div>

      <div class="kpi-grid tabular">
        <div class="kpi-card">
          <div class="kpi-label">2024–2026 累計回購總額</div>
          <div class="kpi-value text-navy">${fmtHkdCompact(totalAllHkd)}</div>
          <div class="kpi-sub">涵蓋 ${yearly.length || 3} 個完整曆年 · 等值港元</div>
        </div>
        <div class="kpi-card">
          <div class="kpi-label">${escapeHtml(String(ytdLabel))} YTD 回購總額</div>
          <div class="kpi-value">${fmtHkdCompact(ytdHkd)}</div>
          <div class="kpi-sub">${fmtInt(latestYearObj.companies || 0)} 家公司 · ${fmtInt(latestYearObj.records || 0)} 筆</div>
        </div>
        <div class="kpi-card">
          <div class="kpi-label">最新交易日回購 (${escapeHtml(latestTd.slice(5))})</div>
          <div class="kpi-value positive">${fmtHkdCompact(latestDayHkd)}</div>
          <div class="kpi-sub">登載日 ${escapeHtml((m.latest_publish_date || "").slice(5))} · ${fmtInt(latestDayCount)} 家出手</div>
        </div>
        <div class="kpi-card">
          <div class="kpi-label">全期真註銷比例 &amp; 公司數</div>
          <div class="kpi-value gold-text">${cancelPct == null ? "—" : `${cancelPct.toFixed(1)}%`}</div>
          <div class="kpi-sub">覆蓋 ${fmtInt(m.financials_covered || 0)} / ${fmtInt(m.total_companies || 0)} 家三年三表</div>
        </div>
      </div>

      <div class="card">
        <div class="section-head">
          <div>
            <h2 class="section-title">2024–2026 全市場回購趨勢</h2>
            <div class="section-sub">拆解港幣（HKD）與人民幣（RMB 折合港元）月度回購規模</div>
          </div>
          <div class="pill-strip" role="tablist" aria-label="圖表檢視切換">
            <button type="button" class="seg-pill" role="tab" aria-selected="${state.chartMode === "monthly"}" data-action="chart-mode" data-mode="monthly">月度趨勢</button>
            <button type="button" class="seg-pill" role="tab" aria-selected="${state.chartMode === "yearly"}" data-action="chart-mode" data-mode="yearly">年度對比</button>
          </div>
        </div>
        ${state.chartMode === "monthly" ? renderMonthlyChartHtml(monthly) : renderYearlyChartHtml(yearly)}
      </div>

      <div class="card">
        <div class="section-head">
          <div>
            <h2 class="section-title">⚡ 今日異動焦點卡</h2>
            <div class="section-sub">${escapeHtml(diffT.label || "T vs T-1")} · 一鍵跳轉異動雷達</div>
          </div>
          <button type="button" class="link-action" data-action="go-diff" data-sub="newly_joined">查看全部 →</button>
        </div>
        <div class="radar-grid">
          <div class="radar-box">
            <div class="radar-box-head">
              <div class="radar-box-title positive">🌟 新加入／重啟 <span class="pill pill-green tabular">${joined.length}</span></div>
              <button type="button" class="link-action" data-action="go-diff" data-sub="newly_joined">詳情</button>
            </div>
            <div class="radar-chips">
              ${
                joined.length
                  ? joined.slice(0, 3).map((item) => `
                    <button type="button" class="radar-chip" data-action="open-company" data-code="${escapeHtml(item.code)}">
                      <span style="min-width:0;display:flex;align-items:center;gap:6px">
                        <span class="pill ${item.sub_type === "first_time" ? "pill-green" : "pill-navy"}">${item.sub_type === "first_time" ? "破冰" : "重啟"}</span>
                        <strong class="stock-code tabular">${escapeHtml(item.code)}</strong>
                        <span style="overflow:hidden;text-overflow:ellipsis;white-space:nowrap;font-weight:700">${escapeHtml(item.name_zh)}</span>
                      </span>
                      <span class="tabular fw-700 nowrap">${fmtHkdCompact(item.amount_hkd)}</span>
                    </button>
                  `).join("")
                  : `<div class="empty-inline">今日暫無新加入回購公司</div>`
              }
            </div>
          </div>

          <div class="radar-box">
            <div class="radar-box-head">
              <div class="radar-box-title amber-text">⏸️ 高頻斷纜預警 <span class="pill pill-amber tabular">${streakPaused.length}</span></div>
              <button type="button" class="link-action" data-action="go-diff" data-sub="streak_paused">詳情</button>
            </div>
            <div class="radar-chips">
              ${
                streakPaused.length
                  ? streakPaused.slice(0, 3).map((item) => `
                    <button type="button" class="radar-chip" data-action="open-company" data-code="${escapeHtml(item.code)}">
                      <span style="min-width:0;display:flex;align-items:center;gap:6px">
                        <span class="pill pill-amber tabular">停 ${fmtInt(item.days_since_last_buyback || 3)}日</span>
                        <strong class="stock-code tabular">${escapeHtml(item.code)}</strong>
                        <span style="overflow:hidden;text-overflow:ellipsis;white-space:nowrap;font-weight:700">${escapeHtml(item.name_zh)}</span>
                      </span>
                      <span class="tabular muted fw-700 nowrap">前 ${fmtInt(item.prev_active_days || 0)}日活躍</span>
                    </button>
                  `).join("")
                  : `<div class="empty-inline">今日暫無高頻斷纜預警</div>`
              }
            </div>
          </div>
        </div>
      </div>

      <div class="card card-lazy">
        <div class="section-head">
          <div>
            <h2 class="section-title">🏆 回購王者榜</h2>
            <div class="section-sub">點擊任何股票直達「三年三表」與回購均價錨點</div>
          </div>
          <button type="button" class="link-action" data-action="go-screener">完整篩選 →</button>
        </div>
        <div class="pill-strip" role="tablist" aria-label="回購王者榜排行維度">
          ${[
            ["latest", "最新日"],
            ["d30", "近30日"],
            ["yield", "TTM回購率"],
            ["sy", "總股東回報"],
            ["all", "2024–2026累計"],
          ].map(([k, lbl]) => `
            <button type="button" class="seg-pill" role="tab" aria-selected="${state.kingMode === k}" data-action="king-mode" data-mode="${k}">${lbl}</button>
          `).join("")}
        </div>
        <div class="stock-list">
          ${kings.map((c, idx) => renderKingRow(c, idx, state.kingMode)).join("")}
        </div>
      </div>

      <div class="card card-lazy">
        <div class="section-head">
          <div>
            <h2 class="section-title">為何勝過港交所與同業 100 倍？</h2>
            <div class="section-sub">零廣告 · 專為港股投資者打造的機構級回購與估值終端</div>
          </div>
          <span class="pill pill-gold">HK$18/月</span>
        </div>
        <div class="compare-grid">
          <div class="compare-row compare-head">
            <div>核心維度</div>
            <div>港交所官網 / AAStocks / 同業</div>
            <div>港股回購 Pro（本站）</div>
          </div>
          ${[
            ["歷史資料庫", "每日孤立 .xls，無跨年時序彙總", "2024–2026 全市場自動同步雲端時序庫"],
            ["幣種與均價", "混幣直接加總或以英倫成交扭曲港股均價", "嚴格分幣折算港元 + HKD 分段 VWAP 錨點"],
            ["異動雷達", "無新加入、暫停或業績靜默期斷纜提醒", "T vs T-1 / 5日 / 20日 / 自選雙日異動對比"],
            ["10% 授權上限", "不追蹤 AGM 授權進度與庫存股比例", "即時 10% 授權進度條 + 真註銷純度百分比"],
            ["三表與估值", "回購數據與 PE/PB/FCF/ROE 財報完全脫節", "iPhone 直向 4 欄三年三表 + FCF 資金品質評估"],
            ["策略選股", "欠缺量化條件篩選與股東總回報排序", "4 大一鍵大師策略 + 16 項多因子篩選 + CSV 匯出"],
            ["閱讀體驗", "滿版彈窗廣告、手機橫向難以對照 Excel", "零廣告 Apple HIG 介面 + 6 分頁凍結欄中文 Excel"],
          ].map(([dim, oldT, newT]) => `
            <div class="compare-row">
              <div class="compare-dim">${dim}</div>
              <div class="compare-old">${oldT}</div>
              <div class="compare-new">${newT}</div>
            </div>
          `).join("")}
        </div>
      </div>
    `;
  }

  function renderMonthlyChartHtml(monthly) {
    if (!monthly.length) return `<div class="empty-inline">暫無月度數據</div>`;
    const W = Math.max(640, monthly.length * 24 + 54);
    const H = 228;
    const padL = 44;
    const padR = 12;
    const padT = 18;
    const padB = 34;
    const innerW = W - padL - padR;
    const innerH = H - padT - padB;
    const maxVal = Math.max(...monthly.map((d) => d.total_hkd || 0), 1e8);
    const step = innerW / monthly.length;
    const barW = Math.max(8, Math.min(20, step * 0.68));

    const yTicks = [0, 0.25, 0.5, 0.75, 1];
    const gridLines = yTicks.map((t) => {
      const y = padT + innerH * (1 - t);
      const lbl = Math.round((maxVal * t) / 1e8);
      return `
        <line x1="${padL}" x2="${W - padR}" y1="${y.toFixed(1)}" y2="${y.toFixed(1)}" stroke="var(--border)" stroke-dasharray="${t === 0 ? "0" : "3 3"}" />
        <text x="${padL - 6}" y="${(y + 4).toFixed(1)}" text-anchor="end" fill="var(--muted)" font-size="10" class="tabular">${lbl}億</text>
      `;
    }).join("");

    const bars = monthly.map((d, i) => {
      const x = padL + i * step + (step - barW) / 2;
      const hkd = d.hkd_total || 0;
      const rmb = d.rmb_total_hkd || 0;
      const tot = d.total_hkd || hkd + rmb;
      const hkdH = (hkd / maxVal) * innerH;
      const rmbH = (rmb / maxVal) * innerH;
      const otherH = Math.max(0, (Math.max(0, tot - hkd - rmb) / maxVal) * innerH);
      const yHkd = padT + innerH - hkdH;
      const yRmb = yHkd - rmbH;
      const yOther = yRmb - otherH;
      const tip = escapeHtml(
        `<strong>${d.month}</strong><br>` +
        `總計：${fmtHkdCompact(tot)}<br>` +
        `港幣：${fmtHkdCompact(hkd)}<br>` +
        `人民幣折港元：${fmtHkdCompact(rmb)}<br>` +
        `${fmtInt(d.companies || 0)} 家公司 · ${fmtInt(d.records || 0)} 筆`
      );
      const showLbl = i === 0 || i === monthly.length - 1 || d.month.endsWith("-01") || d.month.endsWith("-07");
      const shortLbl = d.month.endsWith("-01") ? d.month.slice(0, 4) : d.month.slice(2);
      return `
        <g data-tip="${tip}" style="cursor:pointer">
          <rect x="${(padL + i * step).toFixed(1)}" y="${padT}" width="${step.toFixed(1)}" height="${innerH}" fill="transparent" />
          ${hkdH > 0 ? `<rect x="${x.toFixed(1)}" y="${yHkd.toFixed(1)}" width="${barW.toFixed(1)}" height="${hkdH.toFixed(1)}" rx="2" fill="var(--blue)" />` : ""}
          ${rmbH > 0 ? `<rect x="${x.toFixed(1)}" y="${yRmb.toFixed(1)}" width="${barW.toFixed(1)}" height="${rmbH.toFixed(1)}" rx="2" fill="var(--gold)" />` : ""}
          ${otherH > 0 ? `<rect x="${x.toFixed(1)}" y="${yOther.toFixed(1)}" width="${barW.toFixed(1)}" height="${otherH.toFixed(1)}" rx="1" fill="var(--muted)" />` : ""}
          ${showLbl ? `<text x="${(x + barW / 2).toFixed(1)}" y="${H - 12}" text-anchor="middle" fill="${d.month.endsWith("-01") ? "var(--text)" : "var(--muted)"}" font-size="${d.month.endsWith("-01") ? "10.5" : "9.5"}" font-weight="${d.month.endsWith("-01") ? "700" : "500"}" class="tabular">${shortLbl}</text>` : ""}
        </g>
      `;
    }).join("");

    return `
      <div class="chart-legend">
        <span class="legend-item"><span class="legend-swatch" style="background:var(--blue)"></span>港元回購 (HKD)</span>
        <span class="legend-item"><span class="legend-swatch" style="background:var(--gold)"></span>人民幣回購 (折合 HKD)</span>
        <span class="legend-item"><span class="legend-swatch" style="background:var(--muted)"></span>其他外幣 (USD/GBP 等)</span>
        <span class="muted" style="margin-left:auto;font-size:11px">輕觸或懸停柱體查看詳情</span>
      </div>
      <div class="chart-wrap">
        <svg viewBox="0 0 ${W} ${H}" class="chart-svg" style="width:100%" role="img" aria-label="2024至2026月度回購堆疊柱狀圖">
          ${gridLines}
          ${bars}
        </svg>
      </div>
    `;
  }

  function renderYearlyChartHtml(yearly) {
    if (!yearly.length) return `<div class="empty-inline">暫無年度數據</div>`;
    const maxVal = Math.max(...yearly.map((y) => y.total_hkd || 0), 1e8);
    const W = 540;
    const H = 190;
    const padL = 50;
    const padR = 20;
    const padT = 22;
    const padB = 34;
    const innerW = W - padL - padR;
    const innerH = H - padT - padB;
    const step = innerW / yearly.length;
    const barW = Math.min(82, step * 0.52);

    const bars = yearly.map((y, i) => {
      const cx = padL + i * step + step / 2;
      const h = ((y.total_hkd || 0) / maxVal) * innerH;
      const yy = padT + innerH - h;
      const totSh = (y.cancel_shares || 0) + (y.treasury_shares || 0);
      const cpct = totSh > 0 ? ((y.cancel_shares || 0) / totSh) * 100 : 100;
      const tip = escapeHtml(
        `<strong>${y.year} 全年</strong><br>` +
        `總回購：${fmtHkdCompact(y.total_hkd)}<br>` +
        `公司數：${fmtInt(y.companies)} 家<br>` +
        `筆數：${fmtInt(y.records)} 筆<br>` +
        `真註銷佔比：${cpct.toFixed(1)}%`
      );
      return `
        <g data-tip="${tip}" style="cursor:pointer">
          <rect x="${(cx - barW / 2).toFixed(1)}" y="${yy.toFixed(1)}" width="${barW.toFixed(1)}" height="${h.toFixed(1)}" rx="6" fill="${i === yearly.length - 1 ? "var(--gold)" : "var(--blue)"}" />
          <text x="${cx.toFixed(1)}" y="${(yy - 6).toFixed(1)}" text-anchor="middle" fill="var(--text)" font-size="11.5" font-weight="800" class="tabular">${fmtYiPlain(y.total_hkd, 0)}億</text>
          <text x="${cx.toFixed(1)}" y="${H - 12}" text-anchor="middle" fill="var(--text)" font-size="12" font-weight="700" class="tabular">${y.year}</text>
        </g>
      `;
    }).join("");

    const cards = yearly.map((y) => {
      const totSh = (y.cancel_shares || 0) + (y.treasury_shares || 0);
      const cpct = totSh > 0 ? ((y.cancel_shares || 0) / totSh) * 100 : null;
      return `
        <div class="yearly-card tabular">
          <div style="display:flex;justify-content:space-between;align-items:center">
            <strong style="font-size:15px">${y.year} 年</strong>
            <span class="pill pill-green">${cpct == null ? "—" : `真註銷 ${cpct.toFixed(1)}%`}</span>
          </div>
          <div style="font-size:19px;font-weight:800;color:var(--navy)">${fmtHkdCompact(y.total_hkd)}</div>
          <div class="muted" style="font-size:11px">${fmtInt(y.companies)} 家公司 · ${fmtInt(y.records)} 筆成交</div>
        </div>
      `;
    }).join("");

    return `
      <div class="chart-wrap">
        <svg viewBox="0 0 ${W} ${H}" class="chart-svg" role="img" aria-label="2024至2026年度回購金額對比">
          <line x1="${padL}" x2="${W - padR}" y1="${padT + innerH}" y2="${padT + innerH}" stroke="var(--border-strong)" />
          ${bars}
        </svg>
      </div>
      <div class="yearly-cards">${cards}</div>
    `;
  }

  function getKingList(mode) {
    const arr = [...state.companies];
    if (mode === "latest") arr.sort((a, b) => (b.buyback_latest_hkd || 0) - (a.buyback_latest_hkd || 0));
    else if (mode === "d30") arr.sort((a, b) => (b.buyback_30d_hkd || 0) - (a.buyback_30d_hkd || 0));
    else if (mode === "yield") arr.sort((a, b) => (b.buyback_yield_ttm_pct || -1) - (a.buyback_yield_ttm_pct || -1));
    else if (mode === "sy") arr.sort((a, b) => (b.shareholder_yield_pct || -1) - (a.shareholder_yield_pct || -1));
    else arr.sort((a, b) => (b.buyback_all_hkd || 0) - (a.buyback_all_hkd || 0));
    return arr.slice(0, 10);
  }

  function renderKingRow(c, idx, mode) {
    let metric = fmtHkdCompact(c.buyback_latest_hkd);
    let sub = isNum(c.price) ? `HK$${fmtPrice(c.price)} ${fmtPct(c.change_pct, 2, true)}` : "";
    if (mode === "d30") metric = fmtHkdCompact(c.buyback_30d_hkd);
    else if (mode === "yield") {
      metric = fmtPct(c.buyback_yield_ttm_pct, 2);
      sub = `TTM ${fmtHkdCompact(c.buyback_ttm_hkd)}`;
    } else if (mode === "sy") {
      metric = fmtPct(c.shareholder_yield_pct, 2);
      sub = `息 ${fmtPct(c.dividend_yield_pct, 1)} + 回購 ${fmtPct(c.buyback_yield_ttm_pct, 1)}`;
    } else if (mode === "all") metric = fmtHkdCompact(c.buyback_all_hkd);

    const rankCls = idx === 0 ? "top1" : idx === 1 ? "top2" : idx === 2 ? "top3" : "";
    const vwapDisc = c.price_vs_vwap_90d_pct;
    return `
      <div class="stock-row" data-action="open-company" data-code="${escapeHtml(c.code)}" role="button" tabindex="0">
        <span class="rank-num ${rankCls} tabular">${idx + 1}</span>
        ${renderAlphaRing(c.alpha_score, 38)}
        <div class="stock-row-main">
          <div class="stock-row-top">
            <span class="stock-code tabular">${escapeHtml(c.code)}</span>
            <span class="stock-name">${escapeHtml(c.name_zh)}</span>
          </div>
          <div class="stock-row-tags tabular">
            ${diffStatusBadge(c)}
            ${isNum(c.cancel_purity_pct) ? `<span class="pill ${c.cancel_purity_pct >= 99 ? "pill-green" : "pill-muted"}">註銷 ${c.cancel_purity_pct.toFixed(0)}%</span>` : ""}
            ${isNum(vwapDisc) ? `<span class="pill ${vwapDisc <= 0 ? "pill-green" : "pill-muted"}">vs均價 ${fmtPct(vwapDisc, 1, true)}</span>` : ""}
          </div>
        </div>
        <div class="stock-row-right tabular">
          <div class="stock-metric-primary ${mode === "yield" || mode === "sy" ? "positive" : ""}">${metric}</div>
          <div class="stock-metric-sub ${mode === "latest" || mode === "d30" || mode === "all" ? signedClass(c.change_pct) : ""}">${sub}</div>
        </div>
        ${starBtnHtml(c.code)}
      </div>
    `;
  }

  // ==========================================================================
  // View 2: Trading-Day Diff Radar (異動對比)
  // ==========================================================================
  function getActiveDiffBundle() {
    if (state.diffMode === "custom") return state.customDiffResult;
    return state.diffLatest?.[state.diffMode] || null;
  }

  function renderDiffView() {
    const host = viewEls.diff;
    if (!state.manifest) {
      host.innerHTML = `<div class="status-box">正在載入異動雷達數據…</div>`;
      return;
    }

    const tds = state.manifest.trading_dates || [];
    const bundle = getActiveDiffBundle();
    const joinedAll = bundle?.newly_joined || [];
    const pausedAll = bundle?.paused || [];
    const spAll = bundle?.streak_paused || [];
    const contAll = bundle?.continuing || [];

    const filteredJoined =
      state.diffJoinedFilter === "all"
        ? joinedAll
        : joinedAll.filter((x) => x.sub_type === state.diffJoinedFilter);

    const activeRawList =
      state.diffSubTab === "newly_joined"
        ? filteredJoined
        : state.diffSubTab === "paused"
          ? pausedAll
          : state.diffSubTab === "streak_paused"
            ? spAll
            : contAll;

    const lockedMode = !isPro() && state.diffMode !== "t_vs_t1";
    const limitedFreeList = !isPro() && state.diffMode === "t_vs_t1";
    const displayList = lockedMode ? [] : limitedFreeList ? activeRawList.slice(0, 3) : activeRawList;

    const dateOptionsHtml = (selected) =>
      [...tds].reverse().map((d) =>
        `<option value="${escapeHtml(d)}" ${d === selected ? "selected" : ""}>${escapeHtml(d)}</option>`
      ).join("");

    host.innerHTML = `
      <div class="card">
        <div class="section-head">
          <div>
            <h2 class="section-title">⚡ 回購異動對比雷達</h2>
            <div class="section-sub">即時捕捉首次破冰、暫停後重啟、高頻斷纜預警與持續加減碼</div>
          </div>
        </div>

        <div class="pill-strip" role="tablist" aria-label="對比區間">
          ${[
            ["t_vs_t1", "T vs T-1"],
            ["5d_vs_prev5d", "近5日 vs 前5日"],
            ["20d_vs_prev20d", "近20日 vs 前20日"],
            ["custom", "自選雙日"],
          ].map(([k, lbl]) => `
            <button type="button" class="seg-pill" role="tab" aria-selected="${state.diffMode === k}" data-action="diff-mode" data-mode="${k}">${lbl}</button>
          `).join("")}
        </div>

        ${state.diffMode === "custom" ? `
          <div class="custom-diff-bar">
            <div class="field-group">
              <label for="diff-date-a">期間 A（新交易日）</label>
              <select id="diff-date-a" class="select-ctrl tabular">${dateOptionsHtml(state.customDateA)}</select>
            </div>
            <div class="field-group">
              <label for="diff-date-b">期間 B（對比基準日）</label>
              <select id="diff-date-b" class="select-ctrl tabular">${dateOptionsHtml(state.customDateB)}</select>
            </div>
            <button type="button" class="btn btn-primary" data-action="run-custom-diff" ${state.customDiffLoading ? "disabled" : ""}>
              ${state.customDiffLoading ? "計算中…" : "立即計算異動"}
            </button>
          </div>
          <div class="muted" style="font-size:11px">支援 2024-01-01 至今任意兩個交易日，按需懶加載年度明細分片於本機瀏覽器即時運算。</div>
        ` : ""}

        ${bundle ? `
          <div class="diff-period-banner tabular">
            <span>${escapeHtml(bundle.label || "")}</span>
            <span>新加入 ${joinedAll.length} · 暫停 ${pausedAll.length} · 斷纜 ${spAll.length} · 持續 ${contAll.length}</span>
          </div>
        ` : ""}

        <div class="underline-tabs" role="tablist" aria-label="異動分類">
          ${[
            ["newly_joined", "🟢 新加入／重啟", joinedAll.length],
            ["paused", "🔴 當日暫停", pausedAll.length],
            ["streak_paused", "⏸️ 斷纜預警", spAll.length],
            ["continuing", "🔥 持續加減碼", contAll.length],
          ].map(([k, lbl, cnt]) => `
            <button type="button" class="u-tab" role="tab" aria-selected="${state.diffSubTab === k}" data-action="diff-sub" data-sub="${k}">
              ${lbl}<span class="u-tab-count tabular">${cnt}</span>
            </button>
          `).join("")}
        </div>

        ${state.diffSubTab === "newly_joined" ? `
          <div class="pill-strip">
            ${[
              ["all", `全部 (${joinedAll.length})`],
              ["first_time", `🌟 首次破冰 (${joinedAll.filter((x) => x.sub_type === "first_time").length})`],
              ["resumed", `🔄 暫停後重啟 (${joinedAll.filter((x) => x.sub_type === "resumed").length})`],
            ].map(([k, lbl]) => `
              <button type="button" class="toggle-chip ${state.diffJoinedFilter === k ? "active" : ""}" data-action="diff-joined-filter" data-filter="${k}">${lbl}</button>
            `).join("")}
          </div>
        ` : ""}
      </div>

      ${lockedMode ? `
        <div class="lock-banner">
          <div>
            <div style="font-weight:800;font-size:14px">🔒 升級 Pro 解鎖 5日／20日／自選雙日歷史異動</div>
            <div class="muted" style="font-size:12px">目前為免費版預覽模式，可於「報表與Pro」切回試用體驗完整功能。</div>
          </div>
          <button type="button" class="btn btn-gold" data-action="open-pro-dialog">免費試用 7 日 · HK$18/月</button>
        </div>
      ` : ""}

      <div class="diff-cards">
        ${
          state.customDiffLoading
            ? `<div class="status-box" style="grid-column:1/-1">正在懶加載年度交易分片並比對兩日異動…</div>`
            : displayList.length
              ? displayList.map((item) => renderDiffCard(item, state.diffSubTab)).join("")
              : !lockedMode
                ? `<div class="card empty-inline" style="grid-column:1/-1">此區間目前沒有符合條件的異動股票。</div>`
                : ""
        }
      </div>

      ${limitedFreeList && activeRawList.length > 3 ? `
        <div class="lock-banner">
          <div>
            <div style="font-weight:800;font-size:13.5px">免費版預覽前 3 隻（尚餘 ${activeRawList.length - 3} 隻）</div>
            <div class="muted" style="font-size:12px">升級港股回購 Pro（HK$18/月）查看全市場所有異動訊號。</div>
          </div>
          <button type="button" class="btn btn-gold btn-sm" data-action="open-pro-dialog">解鎖全部</button>
        </div>
      ` : ""}
    `;
  }

  function renderDiffCard(item, subTab) {
    const comp = state.companyMap.get(normCode(item.code));
    const sy = comp?.shareholder_yield_pct;
    const mandatePct = isNum(item.mandate_pct) ? item.mandate_pct : comp?.mandate_pct;
    const exhaust = isNum(mandatePct) ? Math.min(100, (mandatePct / 0.10) * 100) : 0;

    if (subTab === "newly_joined") {
      const isFirst = item.sub_type === "first_time";
      return `
        <div class="diff-card" data-action="open-company" data-code="${escapeHtml(item.code)}">
          <div class="diff-card-top">
            <div>
              <div style="display:flex;align-items:center;gap:6px;flex-wrap:wrap">
                <span class="pill ${isFirst ? "pill-green" : "pill-navy"}">${isFirst ? "🌟 首次破冰" : "🔄 暫停重啟"}</span>
                <span class="stock-code tabular">${escapeHtml(item.code)}</span>
                <strong>${escapeHtml(item.name_zh || comp?.name_zh || item.code)}</strong>
              </div>
              <div class="muted tabular" style="font-size:11px;margin-top:3px">
                ${isNum(item.days_since_prev) ? `距上次出手 ${item.days_since_prev} 交易日` : "60 交易日內首次回購"}
              </div>
            </div>
            ${starBtnHtml(item.code)}
          </div>
          <div class="diff-card-metrics tabular">
            <div class="mini-kv"><span class="mini-k">回購金額</span><span class="mini-v positive">${fmtHkdCompact(item.amount_hkd)}</span></div>
            <div class="mini-kv"><span class="mini-k">期間均價</span><span class="mini-v">${isNum(item.vwap_hkd) ? `HK$${fmtPrice(item.vwap_hkd)}` : "—"}</span></div>
            <div class="mini-kv"><span class="mini-k">總股東回報</span><span class="mini-v">${isNum(sy) ? fmtPct(sy, 2) : "—"}</span></div>
          </div>
          <div style="display:flex;gap:6px;flex-wrap:wrap;font-size:11px" class="tabular">
            ${isNum(item.cancel_purity_pct) ? `<span class="pill ${item.cancel_purity_pct >= 99 ? "pill-green" : "pill-muted"}">註銷純度 ${item.cancel_purity_pct.toFixed(0)}%</span>` : ""}
            ${isNum(mandatePct) ? `<span class="pill pill-muted">授權已用 ${fmtMandatePct(mandatePct)}</span>` : ""}
          </div>
        </div>
      `;
    }

    if (subTab === "paused") {
      return `
        <div class="diff-card" data-action="open-company" data-code="${escapeHtml(item.code)}">
          <div class="diff-card-top">
            <div>
              <div style="display:flex;align-items:center;gap:6px;flex-wrap:wrap">
                <span class="pill pill-red">🔴 當日暫停</span>
                <span class="stock-code tabular">${escapeHtml(item.code)}</span>
                <strong>${escapeHtml(item.name_zh || comp?.name_zh || item.code)}</strong>
              </div>
              <div class="muted tabular" style="font-size:11px;margin-top:3px">最後回購日：${escapeHtml(item.last_buyback_date || "—")}</div>
            </div>
            ${starBtnHtml(item.code)}
          </div>
          <div class="diff-card-metrics tabular">
            <div class="mini-kv"><span class="mini-k">前期金額</span><span class="mini-v">${fmtHkdCompact(item.prev_amount_hkd)}</span></div>
            <div class="mini-kv"><span class="mini-k">此前連買</span><span class="mini-v">${fmtInt(item.prev_streak || 0)} 日</span></div>
            <div class="mini-kv"><span class="mini-k">授權進度</span><span class="mini-v ${mandatePct >= 0.08 ? "amber-text" : ""}">${fmtMandatePct(mandatePct)}</span></div>
          </div>
        </div>
      `;
    }

    if (subTab === "streak_paused") {
      return `
        <div class="diff-card" data-action="open-company" data-code="${escapeHtml(item.code)}">
          <div class="diff-card-top">
            <div>
              <div style="display:flex;align-items:center;gap:6px;flex-wrap:wrap">
                <span class="pill pill-amber">⏸️ 斷纜預警</span>
                <span class="stock-code tabular">${escapeHtml(item.code)}</span>
                <strong>${escapeHtml(item.name_zh || comp?.name_zh || item.code)}</strong>
              </div>
              <div class="muted tabular" style="font-size:11px;margin-top:3px">疑似業績靜默期／額度接近上限 · 最後出手 ${escapeHtml(item.last_buyback_date || "—")}</div>
            </div>
            ${starBtnHtml(item.code)}
          </div>
          <div class="diff-card-metrics tabular">
            <div class="mini-kv"><span class="mini-k">已停買</span><span class="mini-v amber-text">${fmtInt(item.days_since_last_buyback || 3)} 交易日</span></div>
            <div class="mini-kv"><span class="mini-k">前25日活躍</span><span class="mini-v">${fmtInt(item.prev_active_days || 0)} 日</span></div>
            <div class="mini-kv"><span class="mini-k">授權進度</span><span class="mini-v ${mandatePct >= 0.08 ? "red" : ""}">${fmtMandatePct(mandatePct)}</span></div>
          </div>
        </div>
      `;
    }

    // continuing
    const dAmt = item.delta_amount_pct;
    const dVwap = item.delta_vwap_pct;
    return `
      <div class="diff-card" data-action="open-company" data-code="${escapeHtml(item.code)}">
        <div class="diff-card-top">
          <div>
            <div style="display:flex;align-items:center;gap:6px;flex-wrap:wrap">
              <span class="pill pill-navy tabular">🔥 連買 ${fmtInt(item.streak_days || 1)} 日</span>
              <span class="stock-code tabular">${escapeHtml(item.code)}</span>
              <strong>${escapeHtml(item.name_zh || comp?.name_zh || item.code)}</strong>
            </div>
            <div style="display:flex;gap:6px;margin-top:4px" class="tabular">
              ${isNum(dAmt) ? `<span class="pill ${dAmt >= 0 ? "pill-green" : "pill-red"}">Δ金額 ${fmtPct(dAmt, 1, true)}</span>` : ""}
              ${isNum(dVwap) ? `<span class="pill pill-muted">Δ均價 ${fmtPct(dVwap, 1, true)}</span>` : ""}
            </div>
          </div>
          ${starBtnHtml(item.code)}
        </div>
        <div class="diff-card-metrics tabular">
          <div class="mini-kv"><span class="mini-k">本期金額</span><span class="mini-v">${fmtHkdCompact(item.amount_a_hkd)}</span></div>
          <div class="mini-kv"><span class="mini-k">前期金額</span><span class="mini-v">${fmtHkdCompact(item.amount_b_hkd)}</span></div>
          <div class="mini-kv"><span class="mini-k">本期均價</span><span class="mini-v">${isNum(item.vwap_a_hkd) ? `HK$${fmtPrice(item.vwap_a_hkd)}` : "—"}</span></div>
        </div>
        <div style="display:flex;align-items:center;gap:8px;font-size:11px" class="tabular">
          <span class="muted nowrap">10%授權 ${fmtMandatePct(mandatePct)}</span>
          <div class="progress-track" style="flex:1"><div class="progress-fill ${mandatePct >= 0.08 ? "amber" : ""}" style="width:${exhaust.toFixed(1)}%"></div></div>
        </div>
      </div>
    `;
  }

  async function runCustomDiff() {
    const a = state.customDateA;
    const b = state.customDateB;
    if (!a || !b || a === b) {
      showToast("請選擇兩個不同的交易日期");
      return;
    }
    state.customDiffLoading = true;
    renderDiffView();

    const yearsNeeded = new Set();
    const minY = Number(Math.min(a.slice(0, 4), b.slice(0, 4)));
    const maxY = Number(Math.max(a.slice(0, 4), b.slice(0, 4)));
    for (let y = Math.max(2024, minY - 1); y <= maxY; y++) yearsNeeded.add(String(y));

    const loaded = await Promise.all([...yearsNeeded].map(loadLedgerYear));
    const rows = [];
    let idx = null;
    for (const l of loaded) {
      if (!l) continue;
      idx = l.idx;
      for (const r of l.rows) rows.push(r);
    }

    if (!idx || !rows.length) {
      state.customDiffLoading = false;
      showToast("未能載入相關年度交易明細");
      renderDiffView();
      return;
    }

    const aggForDate = (targetTd) => {
      const map = new Map();
      for (const r of rows) {
        if (r[idx.td] !== targetTd) continue;
        const code = normCode(r[idx.code]);
        const prev = map.get(code) || { amt: 0, shares: 0, hkdAmt: 0, hkdSh: 0 };
        const amtHkd = Number(r[idx.amt_hkd] || 0);
        const sh = Number(r[idx.shares] || 0);
        prev.amt += amtHkd;
        prev.shares += sh;
        if (String(r[idx.curr] || "").toUpperCase() === "HKD" && sh > 0) {
          prev.hkdAmt += amtHkd;
          prev.hkdSh += sh;
        }
        map.set(code, prev);
      }
      return map;
    };

    const tds = state.manifest?.trading_dates || [];
    const tdPos = new Map(tds.map((d, i) => [d, i]));
    const codeDates = new Map();
    for (const r of rows) {
      const c = normCode(r[idx.code]);
      let s = codeDates.get(c);
      if (!s) { s = new Set(); codeDates.set(c, s); }
      s.add(r[idx.td]);
    }

    const aIdx = tdPos.get(a) ?? tds.length - 1;
    const look60 = new Set(tds.slice(Math.max(0, aIdx - 60), aIdx));
    const latest3 = new Set(tds.slice(Math.max(0, aIdx - 2), aIdx + 1));
    const prev25Start = Math.max(0, aIdx - 2 - 25);
    const prev25 = new Set(tds.slice(prev25Start, Math.max(0, aIdx - 2)));

    const endingStreak = (dateSet, endI) => {
      let st = 0;
      for (let i = endI; i >= 0; i--) {
        if (dateSet.has(tds[i])) st++;
        else break;
      }
      return st;
    };

    const mapA = aggForDate(a);
    const mapB = aggForDate(b);

    const newly_joined = [];
    for (const [code, ea] of mapA) {
      if (mapB.has(code)) continue;
      const comp = state.companyMap.get(code) || {};
      const ds = codeDates.get(code) || new Set();
      let prevLatest = null;
      for (const d of ds) if (d < a && (!prevLatest || d > prevLatest)) prevLatest = d;
      const isResumed = [...ds].some((d) => look60.has(d));
      const daysSince = prevLatest && tdPos.has(prevLatest) ? aIdx - tdPos.get(prevLatest) : null;
      newly_joined.push({
        code,
        name_zh: comp.name_zh || code,
        amount_hkd: ea.amt,
        shares: ea.shares,
        vwap_hkd: ea.hkdSh > 0 ? ea.hkdAmt / ea.hkdSh : null,
        sub_type: isResumed ? "resumed" : "first_time",
        days_since_prev: daysSince,
        cancel_purity_pct: comp.cancel_purity_pct ?? null,
        mandate_pct: comp.mandate_pct ?? null,
      });
    }
    newly_joined.sort((x, y) => y.amount_hkd - x.amount_hkd);

    const paused = [];
    for (const [code, eb] of mapB) {
      if (mapA.has(code)) continue;
      const comp = state.companyMap.get(code) || {};
      const ds = codeDates.get(code) || new Set();
      const bIdx = tdPos.get(b) ?? 0;
      paused.push({
        code,
        name_zh: comp.name_zh || code,
        prev_amount_hkd: eb.amt,
        prev_shares: eb.shares,
        prev_streak: endingStreak(ds, bIdx),
        last_buyback_date: comp.last_buyback_date || b,
        mandate_pct: comp.mandate_pct ?? null,
      });
    }
    paused.sort((x, y) => y.prev_amount_hkd - x.prev_amount_hkd);

    const streak_paused = [];
    for (const [code, ds] of codeDates) {
      if ([...ds].some((d) => latest3.has(d))) continue;
      const active25 = [...ds].filter((d) => prev25.has(d));
      if (active25.length < 3) continue;
      const comp = state.companyMap.get(code) || {};
      const lastD = active25.sort().pop();
      const daysSince = tdPos.has(lastD) ? aIdx - tdPos.get(lastD) : null;
      streak_paused.push({
        code,
        name_zh: comp.name_zh || code,
        prev_active_days: active25.length,
        last_buyback_date: lastD,
        days_since_last_buyback: daysSince,
        mandate_pct: comp.mandate_pct ?? null,
      });
    }
    streak_paused.sort((x, y) => y.prev_active_days - x.prev_active_days);

    const continuing = [];
    for (const [code, ea] of mapA) {
      const eb = mapB.get(code);
      if (!eb) continue;
      const comp = state.companyMap.get(code) || {};
      const vwapA = ea.hkdSh > 0 ? ea.hkdAmt / ea.hkdSh : null;
      const vwapB = eb.hkdSh > 0 ? eb.hkdAmt / eb.hkdSh : null;
      continuing.push({
        code,
        name_zh: comp.name_zh || code,
        amount_a_hkd: ea.amt,
        amount_b_hkd: eb.amt,
        delta_amount_pct: eb.amt > 0 ? ((ea.amt - eb.amt) / eb.amt) * 100 : null,
        vwap_a_hkd: vwapA,
        vwap_b_hkd: vwapB,
        delta_vwap_pct: vwapA != null && vwapB ? ((vwapA - vwapB) / vwapB) * 100 : null,
        streak_days: endingStreak(codeDates.get(code) || new Set(), aIdx),
        mandate_pct: comp.mandate_pct ?? null,
      });
    }
    continuing.sort((x, y) => y.amount_a_hkd - x.amount_a_hkd);

    state.customDiffResult = {
      label: `自選對比：${a} vs ${b}`,
      period_a: [a],
      period_b: [b],
      newly_joined,
      paused,
      streak_paused,
      continuing,
    };
    state.customDiffLoading = false;
    renderDiffView();
    showToast(`已完成 ${a} vs ${b} 異動對比`);
  }

  // ==========================================================================
  // View 3: Multi-Factor Screener (篩選搜尋)
  // ==========================================================================
  function periodAmount(c, period) {
    if (period === "latest") return c.buyback_latest_hkd || 0;
    if (period === "7d") return c.buyback_7d_hkd || 0;
    if (period === "30d") return c.buyback_30d_hkd || 0;
    if (period === "90d") return c.buyback_90d_hkd || 0;
    if (period === "ytd") return c.buyback_ytd_hkd || 0;
    if (period === "2024") return c.buyback_2024_hkd || 0;
    if (period === "2025") return c.buyback_2025_hkd || 0;
    if (period === "2026") return c.buyback_2026_hkd || 0;
    if (period === "all") return c.buyback_all_hkd || 0;
    return c.buyback_ttm_hkd || 0;
  }

  function applyStrategyPreset(preset) {
    // Reset numeric filters first
    state.scrPreset = state.scrPreset === preset ? "" : preset;
    state.scrMinAmtYi = "";
    state.scrMinBuybackYield = "";
    state.scrMinSy = "";
    state.scrMinStreak = "";
    state.scrBelowVwap = false;
    state.scrCancelOnly = false;
    state.scrDiffStatus = "all";
    state.scrMaxPe = "";
    state.scrMaxPb = "";
    state.scrMinDiv = "";
    state.scrMinRoe = "";
    state.scrPositiveFcf = false;
    state.scrNetCashOnly = false;
    state.scrFcfCover1x = false;
    state.scrWatchOnly = false;
    state.scrLimit = 40;

    if (state.scrPreset === "cash_cow") {
      state.scrMinSy = "6";
      state.scrPositiveFcf = true;
      state.scrNetCashOnly = true;
      state.scrSort = "sy_desc";
    } else if (state.scrPreset === "dip_cancel") {
      state.scrBelowVwap = true;
      state.scrMaxPb = "1.2";
      state.scrCancelOnly = true;
      state.scrSort = "vwap_asc";
    } else if (state.scrPreset === "streak_king") {
      state.scrMinStreak = "3";
      state.scrPeriod = "30d";
      state.scrSort = "streak_desc";
    } else if (state.scrPreset === "fresh_break") {
      state.scrDiffStatus = "joined_or_resumed";
      state.scrPeriod = "latest";
      state.scrSort = "amt_desc";
    } else {
      state.scrSort = "alpha_desc";
    }
    renderScreenerView();
  }

  function getScreenedCompanies() {
    const minAmt = state.scrMinAmtYi !== "" ? Number(state.scrMinAmtYi) * 1e8 : null;
    const minBy = state.scrMinBuybackYield !== "" ? Number(state.scrMinBuybackYield) : null;
    const minSy = state.scrMinSy !== "" ? Number(state.scrMinSy) : null;
    const minStreak = state.scrMinStreak !== "" ? Number(state.scrMinStreak) : null;
    const maxPe = state.scrMaxPe !== "" ? Number(state.scrMaxPe) : null;
    const maxPb = state.scrMaxPb !== "" ? Number(state.scrMaxPb) : null;
    const minDiv = state.scrMinDiv !== "" ? Number(state.scrMinDiv) : null;
    const minRoe = state.scrMinRoe !== "" ? Number(state.scrMinRoe) : null;

    const list = state.companies.filter((c) => {
      if (!matchesStockQuery(c, state.scrQuery)) return false;
      if (state.scrWatchOnly && !state.watchlist.has(normCode(c.code))) return false;
      if (minAmt != null && periodAmount(c, state.scrPeriod) < minAmt) return false;
      if (minBy != null && (c.buyback_yield_ttm_pct ?? -1) < minBy) return false;
      if (minSy != null && (c.shareholder_yield_pct ?? -1) < minSy) return false;
      if (minStreak != null && (c.streak_days ?? 0) < minStreak) return false;
      if (state.scrBelowVwap) {
        const d90 = c.price_vs_vwap_90d_pct;
        const dall = c.price_vs_vwap_all_pct;
        if (!((isNum(d90) && d90 <= 0) || (isNum(dall) && dall <= 0))) return false;
      }
      if (state.scrCancelOnly && (c.cancel_purity_pct ?? 0) < 95) return false;
      if (state.scrDiffStatus === "joined_or_resumed") {
        if (c.diff_status !== "newly_joined" && c.diff_status !== "resumed") return false;
      } else if (state.scrDiffStatus !== "all" && c.diff_status !== state.scrDiffStatus) {
        return false;
      }
      if (maxPe != null && (!isNum(c.pe_ttm) || c.pe_ttm <= 0 || c.pe_ttm > maxPe)) return false;
      if (maxPb != null && (!isNum(c.pb) || c.pb <= 0 || c.pb > maxPb)) return false;
      if (minDiv != null && (c.dividend_yield_pct ?? -1) < minDiv) return false;
      if (minRoe != null && (c.roe ?? -999) < minRoe) return false;
      if (state.scrPositiveFcf && !(isNum(c.fcf_latest_hkd) && c.fcf_latest_hkd > 0)) return false;
      if (state.scrNetCashOnly && !(isNum(c.net_cash_hkd) && c.net_cash_hkd > 0)) return false;
      if (state.scrFcfCover1x && !(isNum(c.fcf_buyback_coverage) && c.fcf_buyback_coverage >= 1)) return false;
      return true;
    });

    const sort = state.scrSort;
    list.sort((a, b) => {
      if (sort === "alpha_desc") return (b.alpha_score ?? -1) - (a.alpha_score ?? -1);
      if (sort === "amt_desc") return periodAmount(b, state.scrPeriod) - periodAmount(a, state.scrPeriod);
      if (sort === "by_desc") return (b.buyback_yield_ttm_pct ?? -1) - (a.buyback_yield_ttm_pct ?? -1);
      if (sort === "sy_desc") return (b.shareholder_yield_pct ?? -1) - (a.shareholder_yield_pct ?? -1);
      if (sort === "vwap_asc") return (a.price_vs_vwap_90d_pct ?? 999) - (b.price_vs_vwap_90d_pct ?? 999);
      if (sort === "streak_desc") return (b.streak_days ?? 0) - (a.streak_days ?? 0) || periodAmount(b, state.scrPeriod) - periodAmount(a, state.scrPeriod);
      if (sort === "mandate_desc") return (b.mandate_pct ?? -1) - (a.mandate_pct ?? -1);
      if (sort === "pe_asc") return (isNum(a.pe_ttm) && a.pe_ttm > 0 ? a.pe_ttm : 9999) - (isNum(b.pe_ttm) && b.pe_ttm > 0 ? b.pe_ttm : 9999);
      if (sort === "pb_asc") return (isNum(a.pb) && a.pb > 0 ? a.pb : 9999) - (isNum(b.pb) && b.pb > 0 ? b.pb : 9999);
      if (sort === "roe_desc") return (b.roe ?? -999) - (a.roe ?? -999);
      return 0;
    });

    return list;
  }

  function countActiveFilters() {
    let n = 0;
    if (state.scrMinAmtYi !== "") n++;
    if (state.scrMinBuybackYield !== "") n++;
    if (state.scrMinSy !== "") n++;
    if (state.scrMinStreak !== "") n++;
    if (state.scrBelowVwap) n++;
    if (state.scrCancelOnly) n++;
    if (state.scrDiffStatus !== "all") n++;
    if (state.scrMaxPe !== "") n++;
    if (state.scrMaxPb !== "") n++;
    if (state.scrMinDiv !== "") n++;
    if (state.scrMinRoe !== "") n++;
    if (state.scrPositiveFcf) n++;
    if (state.scrNetCashOnly) n++;
    if (state.scrFcfCover1x) n++;
    if (state.scrWatchOnly) n++;
    return n;
  }

  function renderScreenerView() {
    const host = viewEls.screener;
    const activeCnt = countActiveFilters();
    const presets = [
      ["cash_cow", "🏆 現金牛高股東回報", "總回報 ≥6% · FCF>0 · 淨現金"],
      ["dip_cancel", "💎 抄公司底・破淨註銷", "現價低於均價 · PB≤1.2 · 真註銷"],
      ["streak_king", "🔥 連續猛烈回購王", "連買 ≥3 日 · 近30日發力"],
      ["fresh_break", "🌟 今日破冰新加入", "今日首次或重啟回購"],
    ];

    host.innerHTML = `
      <div class="card">
        <div class="search-omnibox">
          <svg viewBox="0 0 24 24" class="search-ico" aria-hidden="true"><circle cx="11" cy="11" r="7" fill="none" stroke="currentColor" stroke-width="2"/><path d="M20 20l-4-4" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"/></svg>
          <input id="scr-search-input" type="search" class="input-ctrl" placeholder="搜尋股號／名稱（700、騰訊、HSBC）" value="${escapeHtml(state.scrQuery)}" autocomplete="off" />
          <button type="button" id="scr-search-clear" class="search-clear-btn ${state.scrQuery ? "visible" : ""}" aria-label="清除搜尋">×</button>
        </div>

        <div class="preset-grid">
          ${presets.map(([k, title, desc]) => `
            <button type="button" class="preset-btn ${state.scrPreset === k ? "active" : ""}" data-action="scr-preset" data-preset="${k}">
              <span class="preset-title">${title}</span>
              <span class="preset-desc">${desc}</span>
            </button>
          `).join("")}
        </div>

        <div class="screener-toolbar">
          <div style="display:flex;align-items:center;gap:6px;flex-wrap:wrap">
            <button type="button" class="btn btn-sm" data-action="toggle-scr-drawer">
              篩選器 ${activeCnt ? `<span class="pill pill-navy tabular">${activeCnt}</span>` : ""} ${state.scrDrawerOpen ? "▲" : "▼"}
            </button>
            <button type="button" class="btn btn-sm" data-action="reset-scr">重設</button>
            <span class="muted tabular" id="scr-count-label" style="font-size:12px;font-weight:700">—</span>
          </div>
          <div style="display:flex;align-items:center;gap:6px;flex-wrap:wrap">
            <select id="scr-sort-select" class="select-ctrl" style="width:auto;min-height:32px;padding:4px 8px;font-size:12px" aria-label="排序方式">
              ${[
                ["alpha_desc", "排序：Alpha 評分"],
                ["amt_desc", "排序：區間回購金額"],
                ["sy_desc", "排序：總股東回報率"],
                ["by_desc", "排序：TTM 回購率"],
                ["vwap_asc", "排序：均價折讓最深"],
                ["streak_desc", "排序：連買天數"],
                ["mandate_desc", "排序：10% 授權進度"],
                ["pe_asc", "排序：PE 低→高"],
                ["pb_asc", "排序：PB 低→高"],
                ["roe_desc", "排序：ROE 高→低"],
              ].map(([k, lbl]) => `<option value="${k}" ${state.scrSort === k ? "selected" : ""}>${lbl}</option>`).join("")}
            </select>
            <button type="button" class="btn btn-sm" data-action="export-csv">匯出 CSV</button>
          </div>
        </div>

        <div class="filter-drawer" id="scr-filter-drawer" ${state.scrDrawerOpen ? "" : "hidden"}>
          <div class="filter-grid">
            <div class="field-group">
              <label for="f-period">回購金額區間</label>
              <select id="f-period" class="select-ctrl" data-filter-key="scrPeriod">
                ${[
                  ["latest", "最新交易日"],
                  ["7d", "近 7 日"],
                  ["30d", "近 30 日"],
                  ["90d", "近 90 日"],
                  ["ytd", "今年 YTD"],
                  ["ttm", "近 12 月 TTM"],
                  ["2024", "2024 全年"],
                  ["2025", "2025 全年"],
                  ["2026", "2026 YTD"],
                  ["all", "2024–2026 全期"],
                ].map(([k, l]) => `<option value="${k}" ${state.scrPeriod === k ? "selected" : ""}>${l}</option>`).join("")}
              </select>
            </div>
            <div class="field-group">
              <label for="f-min-amt">最少回購（億港元）</label>
              <input id="f-min-amt" type="number" step="0.1" min="0" class="input-ctrl tabular" data-filter-key="scrMinAmtYi" value="${escapeHtml(state.scrMinAmtYi)}" placeholder="例如 0.5" />
            </div>
            <div class="field-group">
              <label for="f-min-by">最低回購率 (%)</label>
              <input id="f-min-by" type="number" step="0.5" min="0" class="input-ctrl tabular" data-filter-key="scrMinBuybackYield" value="${escapeHtml(state.scrMinBuybackYield)}" placeholder="例如 2" />
            </div>
            <div class="field-group">
              <label for="f-min-sy">最低總股東回報 (%)</label>
              <input id="f-min-sy" type="number" step="0.5" min="0" class="input-ctrl tabular" data-filter-key="scrMinSy" value="${escapeHtml(state.scrMinSy)}" placeholder="例如 6" />
            </div>
            <div class="field-group">
              <label for="f-min-streak">最少連買天數</label>
              <input id="f-min-streak" type="number" step="1" min="0" class="input-ctrl tabular" data-filter-key="scrMinStreak" value="${escapeHtml(state.scrMinStreak)}" placeholder="例如 3" />
            </div>
            <div class="field-group">
              <label for="f-diff">異動狀態</label>
              <select id="f-diff" class="select-ctrl" data-filter-key="scrDiffStatus">
                ${[
                  ["all", "全部"],
                  ["joined_or_resumed", "新加入／重啟"],
                  ["newly_joined", "僅首次破冰"],
                  ["resumed", "僅暫停重啟"],
                  ["continuing", "持續回購"],
                  ["paused", "當日暫停"],
                  ["streak_paused", "斷纜預警"],
                ].map(([k, l]) => `<option value="${k}" ${state.scrDiffStatus === k ? "selected" : ""}>${l}</option>`).join("")}
              </select>
            </div>
            <div class="field-group">
              <label for="f-max-pe">最高 PE (TTM)</label>
              <input id="f-max-pe" type="number" step="1" min="0" class="input-ctrl tabular" data-filter-key="scrMaxPe" value="${escapeHtml(state.scrMaxPe)}" placeholder="例如 15" />
            </div>
            <div class="field-group">
              <label for="f-max-pb">最高 PB</label>
              <input id="f-max-pb" type="number" step="0.1" min="0" class="input-ctrl tabular" data-filter-key="scrMaxPb" value="${escapeHtml(state.scrMaxPb)}" placeholder="例如 1.2" />
            </div>
            <div class="field-group">
              <label for="f-min-div">最低股息率 (%)</label>
              <input id="f-min-div" type="number" step="0.5" min="0" class="input-ctrl tabular" data-filter-key="scrMinDiv" value="${escapeHtml(state.scrMinDiv)}" placeholder="例如 3" />
            </div>
            <div class="field-group">
              <label for="f-min-roe">最低 ROE (%)</label>
              <input id="f-min-roe" type="number" step="1" class="input-ctrl tabular" data-filter-key="scrMinRoe" value="${escapeHtml(state.scrMinRoe)}" placeholder="例如 10" />
            </div>
          </div>

          <div class="toggle-chips">
            ${[
              ["scrBelowVwap", "現價 < 回購均價 (抄底)"],
              ["scrCancelOnly", "≥95% 真註銷"],
              ["scrPositiveFcf", "FCF > 0"],
              ["scrNetCashOnly", "淨現金 > 0"],
              ["scrFcfCover1x", "FCF 覆蓋回購 ≥ 1x"],
              ["scrWatchOnly", "⭐ 只看自選"],
            ].map(([k, lbl]) => `
              <button type="button" class="toggle-chip ${state[k] ? "active" : ""}" data-action="scr-toggle" data-key="${k}">${lbl}</button>
            `).join("")}
          </div>
        </div>
      </div>

      <div id="screener-results"></div>
    `;

    // Bind live search input cleanly without rebuilding whole view
    const inp = document.getElementById("scr-search-input");
    const clr = document.getElementById("scr-search-clear");
    if (inp) {
      inp.addEventListener("input", () => {
        state.scrQuery = inp.value;
        state.scrLimit = 40;
        if (clr) clr.classList.toggle("visible", !!state.scrQuery);
        renderScreenerResults();
      });
    }
    if (clr) {
      clr.addEventListener("click", () => {
        state.scrQuery = "";
        state.scrLimit = 40;
        if (inp) { inp.value = ""; inp.focus(); }
        clr.classList.remove("visible");
        renderScreenerResults();
      });
    }
    const sortSel = document.getElementById("scr-sort-select");
    if (sortSel) {
      sortSel.addEventListener("change", () => {
        state.scrSort = sortSel.value;
        renderScreenerResults();
      });
    }
    document.querySelectorAll("[data-filter-key]").forEach((el) => {
      el.addEventListener(el.tagName === "SELECT" ? "change" : "input", () => {
        state[el.dataset.filterKey] = el.value;
        state.scrPreset = "";
        state.scrLimit = 40;
        renderScreenerResults();
      });
    });

    renderScreenerResults();
  }

  function renderScreenerResults() {
    const resEl = document.getElementById("screener-results");
    const cntEl = document.getElementById("scr-count-label");
    if (!resEl) return;

    const all = getScreenedCompanies();
    const freeLimited = !isPro() && all.length > 15;
    const capped = !isPro() ? all.slice(0, 15) : all.slice(0, state.scrLimit);
    if (cntEl) cntEl.textContent = `符合 ${all.length} 家`;

    if (!all.length) {
      resEl.innerHTML = `<div class="card empty-inline">找不到符合條件的港股回購公司，試放寬篩選條件。</div>`;
      return;
    }

    const periodNames = {
      latest: "最新日", "7d": "7D", "30d": "30D", "90d": "90D",
      ytd: "YTD", ttm: "TTM", "2024": "2024", "2025": "2025", "2026": "2026", all: "全期",
    };
    const pName = periodNames[state.scrPeriod] || "TTM";

    resEl.innerHTML = `
      <div class="screener-list">
        ${capped.map((c) => {
          const exhaust = isNum(c.mandate_exhaustion_pct) ? Math.min(100, c.mandate_exhaustion_pct) : 0;
          return `
            <div class="scr-card" data-action="open-company" data-code="${escapeHtml(c.code)}">
              <div class="scr-card-head">
                ${renderAlphaRing(c.alpha_score, 38)}
                <div style="flex:1;min-width:0">
                  <div style="display:flex;align-items:center;gap:6px;flex-wrap:wrap">
                    <span class="stock-code tabular">${escapeHtml(c.code)}</span>
                    <strong style="overflow:hidden;text-overflow:ellipsis;white-space:nowrap">${escapeHtml(c.name_zh)}</strong>
                  </div>
                  <div class="tabular" style="font-size:11.5px;color:var(--muted)">
                    ${isNum(c.price) ? `HK$${fmtPrice(c.price)} <span class="${signedClass(c.change_pct)} fw-700">${fmtPct(c.change_pct, 2, true)}</span>` : "暫無報價"}
                    ${isNum(c.market_cap_hkd) ? ` · 市值 ${fmtHkdCompact(c.market_cap_hkd)}` : ""}
                  </div>
                </div>
                ${starBtnHtml(c.code)}
              </div>

              <div class="scr-card-metrics tabular">
                <div class="mini-kv"><span class="mini-k">${pName}回購</span><span class="mini-v">${fmtHkdCompact(periodAmount(c, state.scrPeriod))}</span></div>
                <div class="mini-kv"><span class="mini-k">股東回報</span><span class="mini-v positive">${fmtPct(c.shareholder_yield_pct, 2)}</span></div>
                <div class="mini-kv"><span class="mini-k">vs 90D均價</span><span class="mini-v ${isNum(c.price_vs_vwap_90d_pct) ? (c.price_vs_vwap_90d_pct <= 0 ? "positive" : "") : ""}">${fmtPct(c.price_vs_vwap_90d_pct, 1, true)}</span></div>
                <div class="mini-kv"><span class="mini-k">PE / PB</span><span class="mini-v">${isNum(c.pe_ttm) ? c.pe_ttm.toFixed(1) : "—"} / ${isNum(c.pb) ? c.pb.toFixed(2) : "—"}</span></div>
              </div>

              <div style="display:flex;align-items:center;gap:6px;flex-wrap:wrap" class="tabular">
                ${diffStatusBadge(c)}
                ${c.funding_quality_tag ? `<span class="pill ${fundingPillClass(c.funding_quality_tag)}">${escapeHtml(c.funding_quality_tag)}</span>` : ""}
                ${c.valuation_tag ? `<span class="pill ${valTagClass(c.valuation_tag)}">${escapeHtml(c.valuation_tag)}</span>` : ""}
                ${isNum(c.cancel_purity_pct) ? `<span class="pill pill-muted">註銷 ${c.cancel_purity_pct.toFixed(0)}%</span>` : ""}
              </div>
              ${isNum(c.mandate_pct) ? `
                <div style="display:flex;align-items:center;gap:8px;font-size:10.5px" class="tabular">
                  <span class="muted nowrap">10%授權 ${fmtMandatePct(c.mandate_pct)}</span>
                  <div class="progress-track" style="flex:1"><div class="progress-fill ${c.mandate_alert ? "amber" : ""}" style="width:${exhaust.toFixed(1)}%"></div></div>
                </div>
              ` : ""}
            </div>
          `;
        }).join("")}
      </div>

      ${freeLimited ? `
        <div class="lock-banner" style="margin-top:10px">
          <div>
            <div style="font-weight:800;font-size:13.5px">免費版顯示前 15 筆（共 ${all.length} 家符合條件）</div>
            <div class="muted" style="font-size:12px">升級 Pro 解鎖全市場結果與 CSV 匯出。</div>
          </div>
          <button type="button" class="btn btn-gold btn-sm" data-action="open-pro-dialog">HK$18/月 解鎖</button>
        </div>
      ` : all.length > state.scrLimit ? `
        <div style="text-align:center;margin-top:12px">
          <button type="button" class="btn" data-action="scr-more">顯示更多（已顯示 ${capped.length} / ${all.length}）</button>
        </div>
      ` : ""}
    `;
  }

  function exportScreenerCsv() {
    if (!isPro()) {
      openProDialog();
      return;
    }
    const list = getScreenedCompanies();
    if (!list.length) {
      showToast("沒有可匯出的篩選結果");
      return;
    }
    const headers = [
      "股號", "名稱", "英文名", "現價_HKD", "漲跌幅_%", "市值_HKD", "Alpha評分",
      "最新日回購_HKD", "30日回購_HKD", "TTM回購_HKD", "2024-2026累計_HKD",
      "TTM回購率_%", "股息率_%", "總股東回報率_%", "vs90D均價_%", "真註銷比例_%",
      "連買天數", "10%授權已用_%", "PE_TTM", "PB", "PS_TTM", "ROE_%",
      "FCF覆蓋回購_x", "資金品質", "估值標籤", "異動狀態",
    ];
    const csvCell = (v) => {
      const s = v == null ? "" : String(v);
      return /[",\n]/.test(s) ? `"${s.replace(/"/g, '""')}"` : s;
    };
    const rows = list.map((c) => [
      c.code, c.name_zh, c.company_en, c.price, c.change_pct, c.market_cap_hkd, c.alpha_score,
      c.buyback_latest_hkd, c.buyback_30d_hkd, c.buyback_ttm_hkd, c.buyback_all_hkd,
      c.buyback_yield_ttm_pct, c.dividend_yield_pct, c.shareholder_yield_pct, c.price_vs_vwap_90d_pct, c.cancel_purity_pct,
      c.streak_days, isNum(c.mandate_pct) ? (c.mandate_pct * 100).toFixed(4) : "", c.pe_ttm, c.pb, c.ps_ttm, c.roe,
      c.fcf_buyback_coverage, c.funding_quality_tag, c.valuation_tag, c.diff_status,
    ].map(csvCell).join(","));

    const csv = "\uFEFF" + headers.map(csvCell).join(",") + "\n" + rows.join("\n");
    const blob = new Blob([csv], { type: "text/csv;charset=utf-8;" });
    const url = URL.createObjectURL(blob);
    const a = document.createElement("a");
    a.href = url;
    a.download = `港股回購Pro_篩選結果_${state.manifest?.latest_trading_date || "export"}.csv`;
    document.body.appendChild(a);
    a.click();
    a.remove();
    setTimeout(() => URL.revokeObjectURL(url), 1000);
    showToast(`已匯出 ${list.length} 隻港股 CSV`);
  }

  // ==========================================================================
  // View 4: Company 360 & 3-Year 3-Statements (三年三表)
  // ==========================================================================
  function renderCompanyView() {
    const host = viewEls.company;
    const c = state.companyMap.get(state.selectedCode) || state.companies[0];
    if (!c) {
      host.innerHTML = `<div class="status-box">正在載入公司資料…</div>`;
      return;
    }
    state.selectedCode = normCode(c.code);

    const popular = ["00700", "00005", "01299", "01810", "09988"].filter((k) => state.companyMap.has(k));

    host.innerHTML = `
      <div class="company-topbar">
        ${state.prevView && state.prevView !== "company" ? `<button type="button" class="btn btn-sm" data-action="go-back">← 返回</button>` : ""}
        <div class="company-picker-wrap">
          <input id="company-switch-input" type="search" class="input-ctrl" placeholder="切換股票：輸入股號或名稱（${escapeHtml(c.code)} ${escapeHtml(c.name_zh)}）" autocomplete="off" />
          <div id="company-switch-drop" class="picker-dropdown" hidden></div>
        </div>
        ${starBtnHtml(c.code)}
      </div>
      <div class="pill-strip">
        ${popular.map((k) => {
          const pc = state.companyMap.get(k);
          return `<button type="button" class="seg-pill ${k === state.selectedCode ? "active" : ""}" data-action="open-company" data-code="${k}">${k} ${escapeHtml((pc?.name_zh || "").slice(0, 4))}</button>`;
        }).join("")}
      </div>
      <div id="company-body"></div>
    `;

    // Quick-switcher autocomplete
    const inp = document.getElementById("company-switch-input");
    const drop = document.getElementById("company-switch-drop");
    if (inp && drop) {
      const showMatches = () => {
        const q = inp.value.trim();
        const matches = (q
          ? state.companies.filter((x) => matchesStockQuery(x, q))
          : state.companies
        ).slice(0, 12);

        if (!matches.length) {
          drop.innerHTML = `<div class="empty-inline">找不到符合股票</div>`;
        } else {
          drop.innerHTML = matches.map((x) => `
            <button type="button" class="picker-item" data-action="open-company" data-code="${escapeHtml(x.code)}">
              <span><strong class="stock-code tabular">${escapeHtml(x.code)}</strong> ${escapeHtml(x.name_zh)}</span>
              <span class="muted tabular" style="font-size:11.5px">${fmtHkdCompact(x.buyback_ttm_hkd)}</span>
            </button>
          `).join("");
        }
        drop.hidden = false;
      };
      inp.addEventListener("focus", showMatches);
      inp.addEventListener("input", showMatches);
      inp.addEventListener("blur", () => setTimeout(() => { drop.hidden = true; }, 180));
    }

    renderCompanyBody();
    if (!state.companyDetail && !state.companyDetailLoading) {
      loadAndShowCompanyDetails(state.selectedCode);
    }
  }

  async function loadAndShowCompanyDetails(code) {
    const c = normCode(code);
    state.companyDetailLoading = true;
    renderCompanyBody();
    const detail = await loadCompanyFinancials(c);
    if (state.selectedCode !== c) return;
    state.companyDetail = detail;
    state.companyDetailLoading = false;
    renderCompanyBody();

    // Auto-load latest year ledger for timeline (compact, fast)
    if (!state.timelineLoadedYears.size && state.manifest?.years?.length) {
      const latestY = String(Math.max(...state.manifest.years.map(Number)));
      await loadCompanyTimelineYear(c, latestY);
    }
  }

  async function loadCompanyTimelineYear(code, year) {
    const c = normCode(code);
    const y = String(year);
    if (state.timelineLoadedYears.has(y)) return;
    state.timelineLoading = true;
    renderCompanyTimelineSlot();
    const ledger = await loadLedgerYear(y);
    if (state.selectedCode !== c) return;
    state.timelineLoadedYears.add(y);
    if (ledger) {
      const idx = ledger.idx;
      for (const r of ledger.rows) {
        if (normCode(r[idx.code]) === c) {
          state.timelineRows.push({
            td: r[idx.td],
            pd: r[idx.pd],
            shares: r[idx.shares],
            agg: r[idx.agg],
            high: r[idx.high],
            low: r[idx.low],
            curr: r[idx.curr],
            amt_hkd: r[idx.amt_hkd],
            cancel: r[idx.cancel],
            treasury: r[idx.treasury],
            cum_pct: r[idx.cum_pct],
            method: r[idx.method],
            late: r[idx.late],
          });
        }
      }
      state.timelineRows.sort((a, b) => String(b.td).localeCompare(String(a.td)));
    }
    state.timelineLoading = false;
    renderCompanyTimelineSlot();
  }

  function renderCompanyBody() {
    const host = document.getElementById("company-body");
    if (!host) return;
    const c = state.companyMap.get(state.selectedCode);
    if (!c) return;

    const lockedFin = !isPro() && !FREE_COMPANY_DEMOS.has(normCode(c.code));
    const vwapLow = c.min_price_hkd;
    const vwapHigh = c.max_price_hkd;
    const vwap90 = c.vwap_90d_hkd;
    const vwapAll = c.vwap_all_hkd;
    const price = c.price;

    // Position markers inside [min..max] range expanded slightly if live price sits outside
    let anchorHtml = `<div class="muted" style="font-size:12px">暫無港元分段回購均價資料（可能僅有非港元交易）</div>`;
    if (isNum(vwapLow) && isNum(vwapHigh) && vwapHigh >= vwapLow) {
      const lo = Math.min(vwapLow, isNum(price) ? price : vwapLow);
      const hi = Math.max(vwapHigh, isNum(price) ? price : vwapHigh);
      const span = Math.max(hi - lo, hi * 0.02, 0.01);
      const pos = (v) => Math.max(3, Math.min(97, ((v - lo) / span) * 100));
      anchorHtml = `
        <div class="vwap-track-wrap">
          <div class="vwap-track">
            ${isNum(vwapAll) ? `<span class="vwap-marker all" style="left:${pos(vwapAll).toFixed(1)}%" title="全期 VWAP HK$${fmtPrice(vwapAll)}"></span>` : ""}
            ${isNum(vwap90) ? `<span class="vwap-marker" style="left:${pos(vwap90).toFixed(1)}%" title="90D VWAP HK$${fmtPrice(vwap90)}"></span>` : ""}
            ${isNum(price) ? `
              <div class="vwap-price-pin" style="left:${pos(price).toFixed(1)}%">
                <span class="vwap-pin-tag tabular">現價 $${fmtPrice(price)}</span>
                <span class="vwap-pin-dot"></span>
              </div>
            ` : ""}
          </div>
          <div class="vwap-ends tabular">
            <span>最低 $${fmtPrice(vwapLow)}</span>
            <span style="color:var(--navy);font-weight:700">${isNum(vwap90) ? `90D 均價 $${fmtPrice(vwap90)}` : ""}</span>
            <span style="color:var(--gold);font-weight:700">${isNum(vwapAll) ? `全期均價 $${fmtPrice(vwapAll)}` : ""}</span>
            <span>最高 $${fmtPrice(vwapHigh)}</span>
          </div>
        </div>
        <div style="display:flex;gap:6px;flex-wrap:wrap" class="tabular">
          ${isNum(c.price_vs_vwap_90d_pct) ? `<span class="pill ${c.price_vs_vwap_90d_pct <= 0 ? "pill-green" : "pill-amber"}">${c.price_vs_vwap_90d_pct <= 0 ? "💎 折讓抄底" : "溢價"} vs 90D均價 ${fmtPct(c.price_vs_vwap_90d_pct, 2, true)}</span>` : ""}
          ${isNum(c.price_vs_vwap_all_pct) ? `<span class="pill ${c.price_vs_vwap_all_pct <= 0 ? "pill-green" : "pill-muted"}">vs 全期均價 ${fmtPct(c.price_vs_vwap_all_pct, 2, true)}</span>` : ""}
          ${c.has_hkd_tranche === false ? `<span class="pill pill-amber">無純港元回購紀錄，顯示主幣種換算</span>` : `<span class="pill pill-muted">僅統計 HKD 分段防匯率失真</span>`}
        </div>
      `;
    }

    const exhaust = isNum(c.mandate_exhaustion_pct) ? Math.min(100, c.mandate_exhaustion_pct) : 0;
    const cancelPct = isNum(c.cancel_purity_pct) ? Math.min(100, Math.max(0, c.cancel_purity_pct)) : null;
    const det = state.companyDetail;
    const fcfYield = det?.valuation_detail?.fcf_yield_pct ?? (isNum(c.fcf_latest_hkd) && isNum(c.market_cap_hkd) && c.market_cap_hkd > 0 ? (c.fcf_latest_hkd / c.market_cap_hkd) * 100 : null);

    const scorecard = [
      ["總股東回報率", fmtPct(c.shareholder_yield_pct, 2), `息 ${fmtPct(c.dividend_yield_pct, 1)} + 回購 ${fmtPct(c.buyback_yield_ttm_pct, 1)}`, true],
      ["PE (TTM)", isNum(c.pe_ttm) ? c.pe_ttm.toFixed(2) : "—", "市盈率", false],
      ["PB", isNum(c.pb) ? c.pb.toFixed(2) : "—", "市賬率", false],
      ["PS (TTM)", isNum(c.ps_ttm) ? c.ps_ttm.toFixed(2) : "—", "市銷率", false],
      ["P / FCF", isNum(c.p_fcf) ? c.p_fcf.toFixed(2) : "—", "股價/自由現金流", false],
      ["EV / EBIT", isNum(c.ev_ebit) ? c.ev_ebit.toFixed(2) : "—", "企業倍數", false],
      ["FCF Yield", fmtPct(fcfYield, 2), "自由現金流率", false],
      ["FCF 回購覆蓋", isNum(c.fcf_buyback_coverage) ? `${c.fcf_buyback_coverage.toFixed(2)}x` : "—", c.funding_quality_tag || "", true],
      ["淨現金 / 市值", fmtPct(c.net_cash_to_mcap_pct, 1), fmtHkdCompact(c.net_cash_hkd), false],
      ["52 週高低", isNum(c.high_52w) && isNum(c.low_52w) ? `${fmtPrice(c.low_52w)}–${fmtPrice(c.high_52w)}` : "—", "港元", false],
      ["ROE", fmtPct(c.roe, 2), isNum(c.roe_3y_avg ?? c.roe_5y_avg) ? `均 ${(c.roe_3y_avg ?? c.roe_5y_avg).toFixed(1)}%` : "", false],
      ["ROIC", fmtPct(c.roic, 2), "投入資本回報", false],
      ["毛利率", fmtPct(c.gross_margin, 2), "最新年度", false],
      ["淨利率", fmtPct(c.net_margin, 2), "最新年度", false],
      ["資產負債率", fmtPct(c.debt_asset_ratio, 2), "總負債/總資產", false],
      ["類型 / 幣種", escapeHtml(c.org_type || "一般企業"), `財報幣種 ${escapeHtml(c.fin_currency || "—")}`, false],
    ];

    host.innerHTML = `
      <div class="company-hero">
        <div class="company-hero-top">
          <div style="min-width:0">
            <div style="display:flex;align-items:center;gap:6px;flex-wrap:wrap;margin-bottom:4px">
              <span class="pill pill-navy tabular">${escapeHtml(c.code)}</span>
              ${c.org_type ? `<span class="pill pill-muted">${escapeHtml(c.org_type)}</span>` : ""}
              ${c.funding_quality_tag ? `<span class="pill ${fundingPillClass(c.funding_quality_tag)}">${escapeHtml(c.funding_quality_tag)}</span>` : ""}
              ${c.valuation_tag ? `<span class="pill ${valTagClass(c.valuation_tag)}">${escapeHtml(c.valuation_tag)}</span>` : ""}
              ${diffStatusBadge(c)}
            </div>
            <h2 class="company-name-zh">${escapeHtml(c.name_zh)}</h2>
            <div class="company-name-en">${escapeHtml(c.company_en || "")}</div>
          </div>
          ${renderAlphaRing(c.alpha_score, 62, true)}
        </div>

        <div class="hero-price-row tabular">
          <span class="hero-price">${isNum(c.price) ? `HK$${fmtPrice(c.price)}` : "—"}</span>
          <span class="hero-chg ${signedClass(c.change_pct)}">${isNum(c.change_pct) ? fmtPct(c.change_pct, 2, true) : ""}</span>
          <span class="muted" style="font-size:12.5px">市值 ${fmtHkdCompact(c.market_cap_hkd)} · TTM 回購 ${fmtHkdCompact(c.buyback_ttm_hkd)}</span>
        </div>

        <div class="vwap-anchor-box">
          <div style="display:flex;justify-content:space-between;align-items:center;gap:6px;flex-wrap:wrap">
            <strong style="font-size:13px">CFO 回購成本錨點（HKD VWAP 區間）</strong>
            <span class="muted tabular" style="font-size:11px">2024–2026 共 ${fmtInt(c.active_days || 0)} 交易日 / ${fmtInt(c.tx_count || 0)} 筆</span>
          </div>
          ${anchorHtml}
        </div>

        <div class="dual-gauge-grid tabular">
          <div class="vwap-anchor-box" style="gap:6px">
            <div style="display:flex;justify-content:space-between;font-size:12px">
              <strong>10% AGM 授權耗用</strong>
              <span class="fw-700 ${c.mandate_alert ? "red" : "text-navy"}">${fmtMandatePct(c.mandate_pct)} (${exhaust.toFixed(0)}%)</span>
            </div>
            <div class="progress-track"><div class="progress-fill ${c.mandate_alert ? "red" : exhaust >= 50 ? "amber" : ""}" style="width:${exhaust.toFixed(1)}%"></div></div>
            <div class="muted" style="font-size:10.5px">${c.mandate_alert ? "⚠️ 已逼近 10% 上限，留意停買風險" : "距離年度回購授權上限 10%"}</div>
          </div>
          <div class="vwap-anchor-box" style="gap:6px">
            <div style="display:flex;justify-content:space-between;font-size:12px">
              <strong>真註銷純度</strong>
              <span class="fw-700 ${cancelPct != null && cancelPct >= 90 ? "positive" : "gold-text"}">${cancelPct == null ? "—" : `${cancelPct.toFixed(1)}%`}</span>
            </div>
            <div class="progress-track"><div class="progress-fill ${cancelPct != null && cancelPct >= 90 ? "green" : "gold"}" style="width:${(cancelPct ?? 0).toFixed(1)}%"></div></div>
            <div class="muted" style="font-size:10.5px">註銷直接提升 EPS，庫存股保留再出售彈性</div>
          </div>
        </div>
      </div>

      <div class="card">
        <div class="section-head">
          <div>
            <h3 class="section-title">16 項機構級估值與回購體質</h3>
            <div class="section-sub">總股東回報 = 股息率 + TTM 回購率 · ${escapeHtml(state.liveQuoteStatus === "connected" ? "已疊加即時市價" : "基準收市快照")}</div>
          </div>
        </div>
        <div class="scorecard-grid tabular">
          ${scorecard.map(([k, v, n, hi]) => `
            <div class="score-tile ${hi ? "highlight" : ""}">
              <span class="score-k">${k}</span>
              <span class="score-v">${v}</span>
              ${n ? `<span class="score-note">${n}</span>` : ""}
            </div>
          `).join("")}
        </div>
      </div>

      ${lockedFin ? `
        <div class="lock-banner">
          <div>
            <div style="font-weight:800;font-size:14.5px">🔒 解鎖 ${escapeHtml(c.code)} ${escapeHtml(c.name_zh)} 三年三表與逐日明細</div>
            <div class="muted" style="font-size:12px">免費版開放 00700 騰訊控股及 00005 匯豐控股示範。升級港股回購 Pro（HK$18/月）查看全市場財報與明細。</div>
          </div>
          <button type="button" class="btn btn-gold" data-action="open-pro-dialog">免費試用 7 日 · HK$18/月</button>
        </div>
      ` : `
        <div class="card" id="company-statements-card">
          ${renderStatementsSection(det)}
        </div>
        <div class="card card-lazy" id="company-timeline-card">
          ${renderTimelineSection(c)}
        </div>
      `}
    `;
  }

  function renderStatementsSection(det) {
    if (state.companyDetailLoading) {
      return `<div class="empty-inline">正在懶加載三年三表財報分片…</div>`;
    }
    if (!det || !Array.isArray(det.years) || !det.years.length) {
      return `<div class="empty-inline">此公司暫無完整三年三表財報數據（可能為新上市或資料源未覆蓋）。</div>`;
    }

    const years = det.years.slice(0, 3);
    const hl = det.highlights_3y || det.highlights_5y || null;
    const interim = det.latest_interim;

    const chartHtml = hl ? renderFinTrendSvg(hl, years, det.currency) : "";

    let tableHtml = "";
    if (state.stmtTab === "highlights") {
      tableHtml = renderHighlightsTable(hl, years);
    } else {
      const rows =
        state.stmtTab === "income"
          ? det.income_statement
          : state.stmtTab === "balance"
            ? det.balance_sheet
            : det.cashflow_statement;
      tableHtml = renderStatementTable(rows || [], years);
    }

    return `
      <div class="section-head">
        <div>
          <h3 class="section-title">簡潔三年三表（4 欄直向適配）</h3>
          <div class="section-sub">報表幣種：${escapeHtml(det.currency || "原幣")} · 科目固定於左側，顯示最近 3 個完整年度及 YoY 變化</div>
        </div>
      </div>

      ${interim && interim.report_date ? `
        <div class="interim-strip tabular">
          <span class="pill pill-navy">${escapeHtml(interim.report_type || "最新中期")}</span>
          <strong>${escapeHtml(interim.report_date)}</strong>
          <span>營收 ${fmtStmtVal(interim.revenue, false)}</span>
          <span>淨利 ${fmtStmtVal(interim.net_profit, false)}</span>
          ${isNum(interim.ocf) ? `<span>經營現金流 ${fmtStmtVal(interim.ocf, false)}</span>` : ""}
          ${isNum(interim.roe) ? `<span>ROE ${interim.roe.toFixed(2)}%</span>` : ""}
        </div>
      ` : ""}

      ${chartHtml}

      <div class="underline-tabs" role="tablist" aria-label="三年三表分頁">
        ${[
          ["income", "損益表 (3年)"],
          ["balance", "資產負債表 (3年)"],
          ["cashflow", "現金流量表 (3年)"],
          ["highlights", "核心指標 (3年)"],
        ].map(([k, lbl]) => `
          <button type="button" class="u-tab" role="tab" aria-selected="${state.stmtTab === k}" data-action="stmt-tab" data-tab="${k}">${lbl}</button>
        `).join("")}
      </div>

      ${tableHtml}
    `;
  }

  function renderFinTrendSvg(hl, years, currency) {
    const revArr = years.map((y) => {
      const i = (hl.years || []).indexOf(y);
      return i >= 0 ? hl.revenue?.[i] : null;
    });
    const npArr = years.map((y) => {
      const i = (hl.years || []).indexOf(y);
      return i >= 0 ? hl.net_profit?.[i] : null;
    });
    const fcfArr = years.map((y) => {
      const i = (hl.years || []).indexOf(y);
      return i >= 0 ? hl.fcf?.[i] : null;
    });

    const revAsc = [...revArr].reverse();
    const npAsc = [...npArr].reverse();
    const fcfAsc = [...fcfArr].reverse();
    const yrsAsc = [...years].reverse();

    const vals = [...revAsc, ...npAsc, ...fcfAsc].filter(isNum);
    if (!vals.length) return "";
    const maxV = Math.max(...vals.map((v) => Math.max(0, v)), 1);
    const minV = Math.min(...vals.map((v) => Math.min(0, v)), 0);
    const span = Math.max(maxV - minV, 1);

    const W = 540;
    const H = 185;
    const padL = 52;
    const padR = 16;
    const padT = 18;
    const padB = 30;
    const innerW = W - padL - padR;
    const innerH = H - padT - padB;
    const zeroY = padT + (maxV / span) * innerH;
    const grpW = innerW / yrsAsc.length;
    const bW = Math.min(28, grpW * 0.24);

    const seriesMeta = [
      { name: "營收", data: revAsc, col: "var(--blue)" },
      { name: "淨利", data: npAsc, col: "var(--gold)" },
      { name: "FCF", data: fcfAsc, col: "var(--green)" },
    ];

    const groups = yrsAsc.map((y, gi) => {
      const gx = padL + gi * grpW + grpW / 2;
      const bars = seriesMeta.map((s, si) => {
        const v = s.data[gi];
        if (!isNum(v)) return "";
        const h = (Math.abs(v) / span) * innerH;
        const yy = v >= 0 ? zeroY - h : zeroY;
        const bx = gx + (si - 1) * (bW + 4) - bW / 2;
        const tip = escapeHtml(`<strong>${fyLabel(y)} ${s.name}</strong><br>${fmtStmtVal(v, false)} ${currency || ""}`);
        return `<rect x="${bx.toFixed(1)}" y="${yy.toFixed(1)}" width="${bW.toFixed(1)}" height="${Math.max(2, h).toFixed(1)}" rx="3" fill="${s.col}" data-tip="${tip}" style="cursor:pointer" />`;
      }).join("");
      return `${bars}<text x="${gx.toFixed(1)}" y="${H - 10}" text-anchor="middle" fill="var(--text-2)" font-size="11.5" font-weight="700" class="tabular">${fyLabel(y)}</text>`;
    }).join("");

    return `
      <div class="chart-legend" style="margin-top:2px">
        <span class="legend-item"><span class="legend-swatch" style="background:var(--blue)"></span>營業收入</span>
        <span class="legend-item"><span class="legend-swatch" style="background:var(--gold)"></span>歸母淨利</span>
        <span class="legend-item"><span class="legend-swatch" style="background:var(--green)"></span>自由現金流 FCF</span>
        <span class="muted" style="margin-left:auto;font-size:10.5px">${escapeHtml(currency || "")}</span>
      </div>
      <div class="chart-wrap">
        <svg viewBox="0 0 ${W} ${H}" class="chart-svg" role="img" aria-label="三年營收淨利與自由現金流對比圖">
          <line x1="${padL}" x2="${W - padR}" y1="${zeroY.toFixed(1)}" y2="${zeroY.toFixed(1)}" stroke="var(--border-strong)" />
          <text x="${padL - 6}" y="${padT + 4}" text-anchor="end" fill="var(--muted)" font-size="10" class="tabular">${fmtStmtVal(maxV, false)}</text>
          <text x="${padL - 6}" y="${(zeroY + 4).toFixed(1)}" text-anchor="end" fill="var(--muted)" font-size="10" class="tabular">0</text>
          ${groups}
        </svg>
      </div>
    `;
  }

  function renderStatementTable(rows, years) {
    if (!rows.length) return `<div class="empty-inline">此報表暫無資料。</div>`;
    return `
      <div class="stmt-table-wrap">
        <table class="stmt-table tabular">
          <thead>
            <tr>
              <th>科目</th>
              ${years.map((y) => `<th>${fyLabel(y)}</th>`).join("")}
            </tr>
          </thead>
          <tbody>
            ${rows.map((r) => `
              <tr class="${r.is_bold ? "row-bold" : ""}">
                <td>${escapeHtml(r.label || r.key || "")}</td>
                ${years.map((y) => {
                  const val = r.values?.[y];
                  const yoy = r.yoy?.[y];
                  return `
                    <td>
                      <span class="${isNum(val) && val < 0 ? "negative" : ""}">${fmtStmtVal(val, r.is_pct)}</span>
                      ${isNum(yoy) ? `<span class="stmt-yoy ${signedClass(yoy)}">${fmtPct(yoy, 1, true)}</span>` : ""}
                    </td>
                  `;
                }).join("")}
              </tr>
            `).join("")}
          </tbody>
        </table>
      </div>
    `;
  }

  function renderHighlightsTable(hl, years) {
    if (!hl) return `<div class="empty-inline">暫無三年核心指標摘要。</div>`;
    const items = [
      ["營業總收入", "revenue", false, true],
      ["歸母淨利潤", "net_profit", false, true],
      ["經營現金流 OCF", "ocf", false, true],
      ["資本開支 CapEx", "capex", false, false],
      ["自由現金流 FCF", "fcf", false, true],
      ["總資產", "total_assets", false, false],
      ["現金及等價物", "cash", false, false],
      ["總有息負債", "total_debt", false, false],
      ["淨現金", "net_cash", false, true],
      ["股東權益", "equity", false, false],
      ["每股盈利 EPS", "eps", false, false],
      ["每股派息 DPS", "dps", false, false],
      ["每股淨資產 BPS", "bps", false, false],
      ["ROE (%)", "roe", true, true],
      ["毛利率 (%)", "gross_margin", true, false],
      ["淨利率 (%)", "net_margin", true, false],
      ["資產負債率 (%)", "debt_asset_ratio", true, false],
    ];
    return `
      <div class="stmt-table-wrap">
        <table class="stmt-table tabular">
          <thead>
            <tr>
              <th>核心指標</th>
              ${years.map((y) => `<th>${fyLabel(y)}</th>`).join("")}
            </tr>
          </thead>
          <tbody>
            ${items.map(([lbl, key, isPct, bold]) => {
              const arr = hl[key] || [];
              return `
                <tr class="${bold ? "row-bold" : ""}">
                  <td>${lbl}</td>
                  ${years.map((y) => {
                    const i = (hl.years || []).indexOf(y);
                    const val = i >= 0 ? arr[i] : null;
                    return `<td class="${isNum(val) && val < 0 ? "negative" : ""}">${fmtStmtVal(val, isPct)}</td>`;
                  }).join("")}
                </tr>
              `;
            }).join("")}
          </tbody>
        </table>
      </div>
    `;
  }

  function renderTimelineSection(c) {
    const yearsAvail = (state.manifest?.years || [2024, 2025, 2026]).map(String).sort().reverse();
    const annualCards = [
      ["2024", c.buyback_2024_hkd || 0],
      ["2025", c.buyback_2025_hkd || 0],
      ["2026", c.buyback_2026_hkd || 0],
    ];

    // Monthly SVG chart from company.monthly_hkd
    const mEntries = Object.entries(c.monthly_hkd || {}).sort((a, b) => a[0].localeCompare(b[0]));
    let mChart = "";
    if (mEntries.length) {
      const W = Math.max(480, mEntries.length * 19 + 40);
      const H = 136;
      const padL = 38;
      const padB = 24;
      const innerH = H - 14 - padB;
      const maxV = Math.max(...mEntries.map(([, v]) => v || 0), 1);
      const step = (W - padL - 10) / mEntries.length;
      const bw = Math.max(6, Math.min(14, step * 0.68));
      mChart = `
        <div class="chart-wrap">
          <svg viewBox="0 0 ${W} ${H}" class="chart-svg" style="min-width:${mEntries.length > 18 ? "460px" : "100%"}" role="img" aria-label="個股月度回購柱狀圖">
            <line x1="${padL}" x2="${W - 10}" y1="${14 + innerH}" y2="${14 + innerH}" stroke="var(--border-strong)" />
            <text x="${padL - 5}" y="20" text-anchor="end" fill="var(--muted)" font-size="9.5" class="tabular">${fmtHkdCompact(maxV).replace("$", "")}</text>
            ${mEntries.map(([mo, v], i) => {
              const h = ((v || 0) / maxV) * innerH;
              const x = padL + i * step + (step - bw) / 2;
              const y = 14 + innerH - h;
              const tip = escapeHtml(`<strong>${mo}</strong><br>${fmtHkdCompact(v)}`);
              const showL = i === 0 || i === mEntries.length - 1 || mo.endsWith("-01");
              return `
                <g data-tip="${tip}" style="cursor:pointer">
                  <rect x="${x.toFixed(1)}" y="${y.toFixed(1)}" width="${bw.toFixed(1)}" height="${Math.max(1.5, h).toFixed(1)}" rx="2" fill="var(--navy)" />
                  ${showL ? `<text x="${(x + bw / 2).toFixed(1)}" y="${H - 7}" text-anchor="middle" fill="var(--muted)" font-size="9" class="tabular">${mo.slice(2)}</text>` : ""}
                </g>
              `;
            }).join("")}
          </svg>
        </div>
      `;
    }

    return `
      <div class="section-head">
        <div>
          <h3 class="section-title">2024–2026 個股回購時間軸與逐日明細</h3>
          <div class="section-sub">累計總額 ${fmtHkdCompact(c.buyback_all_hkd)} · 最高連買 ${fmtInt(c.max_streak_days || 0)} 交易日</div>
        </div>
      </div>

      <div class="yearly-cards tabular">
        ${annualCards.map(([y, v]) => `
          <div class="yearly-card">
            <span class="muted" style="font-size:11px;font-weight:700">${y} 年回購</span>
            <strong style="font-size:16px">${fmtHkdCompact(v)}</strong>
          </div>
        `).join("")}
      </div>

      ${mChart}

      <div style="display:flex;align-items:center;justify-content:space-between;flex-wrap:wrap;gap:6px">
        <div class="pill-strip">
          <button type="button" class="toggle-chip ${state.timelineYear === "ALL" ? "active" : ""}" data-action="tl-year" data-year="ALL">已載入全部</button>
          ${yearsAvail.map((y) => `
            <button type="button" class="toggle-chip ${state.timelineYear === y ? "active" : ""}" data-action="tl-year" data-year="${y}">
              ${y}${state.timelineLoadedYears.has(y) ? "" : " ↓"}
            </button>
          `).join("")}
        </div>
        <button type="button" class="btn btn-sm" data-action="tl-load-all">載入全部年份</button>
      </div>

      <div id="company-timeline-table">${renderTimelineTableHtml()}</div>
    `;
  }

  function renderCompanyTimelineSlot() {
    const el = document.getElementById("company-timeline-table");
    if (el) el.innerHTML = renderTimelineTableHtml();
    // Refresh year pill chips state if card exists
    const card = document.getElementById("company-timeline-card");
    if (card) {
      card.querySelectorAll("[data-action='tl-year']").forEach((btn) => {
        const y = btn.dataset.year;
        btn.classList.toggle("active", y === state.timelineYear);
        if (y !== "ALL") btn.textContent = state.timelineLoadedYears.has(y) ? y : `${y} ↓`;
      });
    }
  }

  function renderTimelineTableHtml() {
    if (state.timelineLoading) return `<div class="empty-inline">正在懶加載逐日回購明細…</div>`;
    const filtered = state.timelineRows.filter(
      (r) => state.timelineYear === "ALL" || String(r.td).startsWith(state.timelineYear)
    );
    if (!filtered.length) return `<div class="empty-inline">此年份暫無成交紀錄（點擊上方年份按鈕可按需下載歷史分片）。</div>`;
    return `
      <div class="ledger-wrap">
        <table class="ledger-table tabular">
          <thead>
            <tr>
              <th>交易日</th>
              <th>回購股數</th>
              <th>等值港元</th>
              <th>原幣 / 金額</th>
              <th>最高–最低價</th>
              <th>擬註銷 / 庫存</th>
              <th>累計比例</th>
            </tr>
          </thead>
          <tbody>
            ${filtered.slice(0, 200).map((r) => `
              <tr>
                <td>${escapeHtml(r.td)}${r.late ? ` <span class="pill pill-amber">補報</span>` : ""}</td>
                <td>${fmtInt(r.shares)}</td>
                <td class="fw-700">${fmtHkdCompact(r.amt_hkd)}</td>
                <td>${escapeHtml(r.curr || "")} ${fmtInt(r.agg)}</td>
                <td>${fmtPrice(r.high)}–${fmtPrice(r.low)}</td>
                <td>${fmtInt(r.cancel)} / ${fmtInt(r.treasury)}</td>
                <td>${fmtExcelPct(r.cum_pct)}</td>
              </tr>
            `).join("")}
          </tbody>
        </table>
      </div>
      ${filtered.length > 200 ? `<div class="muted" style="font-size:11px;margin-top:4px">顯示最近 200 筆（共 ${filtered.length} 筆）</div>` : ""}
    `;
  }

  // ==========================================================================
  // View 5: Reports & Pro (6-Sheet Excel + HK$18/月 Membership & Settings)
  // ==========================================================================
  function renderProView() {
    const host = viewEls.pro;
    if (!state.proInitialized) {
      host.innerHTML = `
        <div class="pro-top-bar">
          <div class="underline-tabs" role="tablist" aria-label="報表與會員切換" style="border-bottom:0">
            <button type="button" class="u-tab" role="tab" id="pro-tab-excel" aria-selected="${state.proSubTab === "excel"}" data-action="pro-sub" data-sub="excel">📑 6 分頁中文 Excel</button>
            <button type="button" class="u-tab" role="tab" id="pro-tab-member" aria-selected="${state.proSubTab === "membership"}" data-action="pro-sub" data-sub="membership">♛ Pro 會員 (HK$18/月) &amp; 設定</button>
          </div>
        </div>

        <div id="pro-pane-excel" class="pro-subpane" ${state.proSubTab === "excel" ? "" : "hidden"}>
          <section class="control-deck" aria-label="日期與工作表切換">
            <div class="date-panel-top">
              <div class="date-meta" id="excel-date-meta">正在偵測港交所最新登載日…</div>
              <input id="excel-custom-date" class="date-input tabular" type="date" aria-label="自選登載日" />
            </div>
            <div class="date-pills" id="excel-date-pills"></div>
            <nav class="sheet-tabs" id="excel-sheet-tabs" role="tablist" aria-label="Excel 工作表分頁">
              <button class="sheet-tab" role="tab" type="button" data-sheet="raw" aria-selected="false">完整回購資料</button>
              <button class="sheet-tab" role="tab" type="button" data-sheet="pct" aria-selected="false">按累計比例排序</button>
              <button class="sheet-tab active" role="tab" type="button" data-sheet="amount" aria-selected="true">按原幣回購金額排序</button>
              <button class="sheet-tab" role="tab" type="button" data-sheet="official" aria-selected="false">官方原始欄位</button>
              <button class="sheet-tab" role="tab" type="button" data-sheet="mapping" aria-selected="false">欄位翻譯對照</button>
              <button class="sheet-tab" role="tab" type="button" data-sheet="source" aria-selected="false">來源與說明</button>
            </nav>
            <div class="sheet-toolbar">
              <div class="excel-search-box">
                <input id="excel-search-input" class="excel-search-input" type="search" placeholder="搜尋股號或中英文名稱（如 01810、小米）" autocomplete="off" />
                <button id="excel-search-clear" class="search-clear-btn" type="button" aria-label="清除搜尋">×</button>
              </div>
              <div class="toolbar-right">
                <span class="result-count tabular" id="excel-result-count">—</span>
                <button id="excel-btn-freeze" class="freeze-btn" type="button" aria-pressed="false">凍結左欄</button>
              </div>
            </div>
          </section>
          <div class="sheet-viewport" id="excel-sheet-viewport" aria-label="中文回購 Excel 表格">
            <div class="status-box">正在載入當日中文回購 Excel…</div>
          </div>
        </div>

        <div id="pro-pane-membership" class="pro-subpane" ${state.proSubTab === "membership" ? "" : "hidden"}>
          <div class="pro-settings-scroll" id="pro-membership-body"></div>
        </div>
      `;

      bindExcelEvents();
      state.proInitialized = true;
      loadExcelInitial();
    }

    // Sync active sub-tab
    document.getElementById("pro-tab-excel")?.setAttribute("aria-selected", String(state.proSubTab === "excel"));
    document.getElementById("pro-tab-member")?.setAttribute("aria-selected", String(state.proSubTab === "membership"));
    const pExcel = document.getElementById("pro-pane-excel");
    const pMem = document.getElementById("pro-pane-membership");
    if (pExcel) pExcel.hidden = state.proSubTab !== "excel";
    if (pMem) pMem.hidden = state.proSubTab !== "membership";

    if (state.proSubTab === "membership") renderMembershipPane();
  }

  function renderMembershipPane() {
    const body = document.getElementById("pro-membership-body");
    if (!body) return;
    const m = state.manifest;
    const watched = [...state.watchlist].map((k) => state.companyMap.get(k) || { code: k, name_zh: k });
    let storedTheme = "system";
    try {
      const t = localStorage.getItem(STORAGE_KEYS.theme);
      if (t === "light" || t === "dark") storedTheme = t;
    } catch (_) {}

    const isYearly = state.selectedPlan !== "monthly";
    body.innerHTML = `
      <div class="pro-hero-card">
        <div style="display:flex;justify-content:space-between;align-items:flex-start;gap:10px;flex-wrap:wrap">
          <div>
            <span class="pill" style="background:rgba(246,211,101,0.22);color:#f6d365">♛ 港股回購 PRO · v2.1</span>
            <h2 style="font-size:21px;font-weight:800;margin-top:6px">機構級港股回購與三年三表終端</h2>
          </div>
          <div style="text-align:right" class="tabular">
            <div class="pro-price-big">${isYearly ? 'HK$168<span style="font-size:13px;font-weight:600">/年</span>' : 'HK$18<span style="font-size:13px;font-weight:600">/月</span>'}</div>
            <div class="muted" style="font-size:11.5px;color:rgba(255,255,255,0.82)">${isYearly ? "折合 HK$14/月 · 省 22%" : "彈性按月訂閱"} · 首 7 日免費試用</div>
          </div>
        </div>
        <div class="plan-grid tabular" role="radiogroup" aria-label="訂閱方案">
          <button type="button" class="plan-card ${isYearly ? "active" : ""}" data-action="select-plan" data-plan="yearly" role="radio" aria-checked="${isYearly}">
            <span class="plan-badge">省 22%</span>
            <div class="plan-title">年費方案</div>
            <div class="plan-price">HK$168<span>/年</span></div>
            <div class="plan-sub">折合 HK$14/月 · 7 日試用</div>
          </button>
          <button type="button" class="plan-card ${!isYearly ? "active" : ""}" data-action="select-plan" data-plan="monthly" role="radio" aria-checked="${!isYearly}">
            <div class="plan-title">月費方案</div>
            <div class="plan-price">HK$18<span>/月</span></div>
            <div class="plan-sub">隨時取消 · 7 日試用</div>
          </button>
        </div>
        <p class="muted" style="margin:0;font-size:12.5px;color:rgba(255,255,255,0.85)">零廣告、無追蹤。解鎖 2024–2026 完整歷史時序、T vs T-1 / 5日 / 20日 / 自選雙日異動雷達、4 大策略選股、全港股三年三表財報與即時疊加估值。</p>
        <div style="display:flex;gap:8px;flex-wrap:wrap">
          <button type="button" class="btn btn-gold" data-action="open-pro-dialog">${isPro() ? "Pro 體驗中 · 管理方案" : `免費試用 7 日，其後 ${isYearly ? "HK$168/年" : "HK$18/月"}`}</button>
          <button type="button" class="btn" style="background:rgba(255,255,255,0.14);border-color:rgba(255,255,255,0.24);color:#fff" data-action="restore-pro">恢復購買</button>
          <button type="button" class="btn" style="background:rgba(255,255,255,0.14);border-color:rgba(255,255,255,0.24);color:#fff" data-action="focus-offer-code">兌換優惠碼</button>
        </div>
      </div>

      <div class="card">
        <div class="section-head">
          <div>
            <h3 class="section-title">🔔 每日背景自動刷新與通知預覽</h3>
            <div class="section-sub">對應 iOS 原生 BGAppRefreshTask · 自選股本機通知（零伺服器追蹤）</div>
          </div>
          <button type="button" class="btn btn-sm btn-primary" data-action="test-push-notif">模擬推送通知</button>
        </div>
        <div class="offer-row">
          <input id="offer-code-input" class="offer-input" type="text" placeholder="輸入測試優惠碼（例：HKEXPRO7）" autocomplete="off" />
          <button type="button" class="btn btn-sm" data-action="redeem-offer-code">兌換預覽</button>
        </div>
        ${state.offerCodeNote ? `<div class="muted" style="font-size:12px;margin-top:6px;color:var(--green)">${escapeHtml(state.offerCodeNote)}</div>` : ""}
      </div>

      <div class="card">
        <div class="section-head">
          <div>
            <h3 class="section-title">Free vs Pro（HK$18/月 · HK$168/年）預覽切換</h3>
            <div class="section-sub">預設為「7天免費試用 / Pro 已啟用」，可隨時切換比較免費版權限</div>
          </div>
        </div>
        <div class="theme-seg">
          <button type="button" class="${isPro() ? "active" : ""}" data-action="set-pro-mode" data-mode="pro">Pro 已啟用（完整體驗）</button>
          <button type="button" class="${!isPro() ? "active" : ""}" data-action="set-pro-mode" data-mode="free">免費版預覽</button>
          <button type="button" data-action="open-pro-dialog">訂閱說明</button>
        </div>
        <div class="compare-grid pro-compare-grid" style="margin-top:4px">
          <div class="compare-row compare-head"><div>功能</div><div>免費版</div><div>Pro 方案</div></div>
          ${[
            ["總覽 + 6 分頁中文 Excel", "完整開放", "完整開放"],
            ["T vs T-1 異動雷達", "前 3 隻預覽", "全市場無限"],
            ["5日 / 20日 / 自選雙日", "需升級", "2024–2026 任選"],
            ["篩選器 & CSV 匯出", "前 15 筆", "全部 + 一鍵 CSV"],
            ["三年三表 & 逐日明細", "00700 / 00005", "全港股回購公司"],
          ].map(([f, fr, pr]) => `
            <div class="compare-row">
              <div class="compare-dim">${f}</div>
              <div class="compare-old">${fr}</div>
              <div class="compare-new">${pr}</div>
            </div>
          `).join("")}
        </div>
      </div>

      <div class="card">
        <div class="section-head">
          <div>
            <h3 class="section-title">⭐ 自選股管理 (${watched.length})</h3>
            <div class="section-sub">本機保存，自動疊加即時報價與估值</div>
          </div>
          ${watched.length ? `<button type="button" class="btn btn-sm" data-action="clear-watchlist">清空</button>` : ""}
        </div>
        ${
          watched.length
            ? watched.map((w) => `
              <div class="watch-row tabular">
                <button type="button" class="link-action" style="text-align:left;padding:4px 0;color:var(--text)" data-action="open-company" data-code="${escapeHtml(w.code)}">
                  <strong class="stock-code">${escapeHtml(w.code)}</strong> ${escapeHtml(w.name_zh || w.code)}
                  ${isNum(w.price) ? `<span class="muted" style="margin-left:6px">HK$${fmtPrice(w.price)}</span>` : ""}
                </button>
                <button type="button" class="btn btn-sm" data-action="star" data-star="${escapeHtml(w.code)}">移除</button>
              </div>
            `).join("")
            : `<div class="empty-inline">暫未加入自選股，可於任意列表點擊「☆」追蹤。</div>`
        }
      </div>

      <div class="card">
        <h3 class="section-title">外觀設定</h3>
        <div class="theme-seg">
          <button type="button" class="${storedTheme === "system" ? "active" : ""}" data-action="set-theme" data-theme="system">跟隨系統</button>
          <button type="button" class="${storedTheme === "light" ? "active" : ""}" data-action="set-theme" data-theme="light">淺色</button>
          <button type="button" class="${storedTheme === "dark" ? "active" : ""}" data-action="set-theme" data-theme="dark">深色</button>
        </div>
      </div>

      <div class="card">
        <div class="section-head">
          <div>
            <h3 class="section-title">每日自動更新資料庫狀態</h3>
            <div class="section-sub">由 GitHub Actions 每個交易日自動同步港交所官方報告與財報</div>
          </div>
          <button type="button" class="btn btn-sm btn-primary" data-action="clear-cache-refresh">強制更新快取</button>
        </div>
        <div class="scorecard-grid tabular">
          <div class="score-tile"><span class="score-k">最後更新 (HKT)</span><span class="score-v" style="font-size:12px">${escapeHtml(m?.updated_at_hkt || "—")}</span></div>
          <div class="score-tile"><span class="score-k">最新交易日</span><span class="score-v" style="font-size:13.5px">${escapeHtml(m?.latest_trading_date || "—")}</span></div>
          <div class="score-tile"><span class="score-k">總交易日 / 紀錄</span><span class="score-v" style="font-size:13.5px">${fmtInt((m?.trading_dates || []).length)} / ${fmtInt(m?.total_records || 0)}</span></div>
          <div class="score-tile"><span class="score-k">三年三表覆蓋</span><span class="score-v" style="font-size:13.5px">${fmtInt(m?.financials_covered || 0)} / ${fmtInt(m?.total_companies || 0)}</span></div>
        </div>
        <div class="muted" style="font-size:11px">匯率基準：1 RMB ≈ ${Number(state.fxToHkd.RMB || 1.08).toFixed(4)} HKD · 1 USD ≈ ${Number(state.fxToHkd.USD || 7.78).toFixed(4)} HKD · 1 GBP ≈ ${Number(state.fxToHkd.GBP || 9.85).toFixed(4)} HKD</div>
      </div>

      <div class="card">
        <h3 class="section-title">App Store 合規與免責聲明</h3>
        <div class="legal-links-row">
          <a href="./privacy.html" target="_blank" rel="noopener">私隱政策</a>
          <a href="./terms.html" target="_blank" rel="noopener">使用條款 (EULA)</a>
          <a href="./support.html" target="_blank" rel="noopener">技術支援</a>
          <a href="./preview.html" target="_blank" rel="noopener">iPhone 外框預覽台</a>
        </div>
        <p class="muted" style="font-size:11.5px;margin:6px 0 0;line-height:1.5">
          訂閱確認後將向 Apple 帳戶扣款；除非於當前週期結束前至少 24 小時關閉自動續訂，否則將自動續期。合資格新訂戶享首 7 日免費試用，價格視各國家／地區 App Store 而定。本工具整理之公開 HKEXnews 數據僅供研究參考，不構成任何投資建議。
        </p>
      </div>
    `;
  }

  // Preserved 6-Sheet Traditional Chinese Excel Viewer
  function bindExcelEvents() {
    document.getElementById("excel-date-pills")?.addEventListener("click", (e) => {
      const btn = e.target.closest(".date-pill");
      if (!btn?.dataset.date) return;
      if (btn.dataset.date !== state.excelDate || !state.excelReport) loadExcelReport(btn.dataset.date);
    });
    document.getElementById("excel-custom-date")?.addEventListener("change", (e) => {
      if (e.target.value) loadExcelReport(e.target.value);
    });
    document.getElementById("excel-sheet-tabs")?.addEventListener("click", (e) => {
      const tab = e.target.closest(".sheet-tab");
      if (!tab?.dataset.sheet || tab.dataset.sheet === state.excelSheet) return;
      state.excelSheet = tab.dataset.sheet;
      state.excelSelectedRowKey = null;
      renderExcelSheet();
      const vp = document.getElementById("excel-sheet-viewport");
      if (vp) { vp.scrollTop = 0; vp.scrollLeft = 0; }
    });
    const si = document.getElementById("excel-search-input");
    const sc = document.getElementById("excel-search-clear");
    si?.addEventListener("input", () => {
      state.excelQuery = si.value;
      sc?.classList.toggle("visible", state.excelQuery.length > 0);
      renderExcelSheet();
    });
    sc?.addEventListener("click", () => {
      state.excelQuery = "";
      if (si) si.value = "";
      sc.classList.remove("visible");
      renderExcelSheet();
    });
    document.getElementById("excel-btn-freeze")?.addEventListener("click", () => {
      state.excelFreezeUserToggled = true;
      state.excelFreezeLeft = !state.excelFreezeLeft;
      updateExcelFreezeButton();
      document.querySelector(".excel-table.analysis-table")?.classList.toggle("freeze-left", state.excelFreezeLeft);
    });
    document.getElementById("excel-sheet-viewport")?.addEventListener("click", (e) => {
      if (e.target.closest("a")) return;
      const tr = e.target.closest("tbody tr");
      if (!tr || tr.classList.contains("raw-note-row")) return;
      const rk = tr.dataset.rowKey;
      if (!rk) return;
      const vp = document.getElementById("excel-sheet-viewport");
      const prev = vp?.querySelector("tbody tr.is-selected");
      if (state.excelSelectedRowKey === rk) {
        state.excelSelectedRowKey = null;
        tr.classList.remove("is-selected");
        return;
      }
      prev?.classList.remove("is-selected");
      state.excelSelectedRowKey = rk;
      tr.classList.add("is-selected");
    });
  }

  async function loadExcelInitial() {
    try {
      const meta = await fetchSmartJson("./api/dates?limit=15", "./data/dates.json");
      state.excelDates = meta?.dates || [];
      renderExcelDatePills();
    } catch (_) {}
    await loadExcelReport(state.excelDates[0] || null);
  }

  function renderExcelDatePills() {
    const el = document.getElementById("excel-date-pills");
    if (!el) return;
    el.innerHTML = state.excelDates.map((d) =>
      `<button class="date-pill tabular ${d === state.excelDate ? "active" : ""}" data-date="${escapeHtml(d)}" type="button">${escapeHtml(d.slice(5))}</button>`
    ).join("");
  }

  function updateExcelFreezeButton() {
    const btn = document.getElementById("excel-btn-freeze");
    if (!btn) return;
    const isAnalysis = ANALYSIS_SHEETS.has(state.excelSheet);
    btn.hidden = !isAnalysis;
    btn.classList.toggle("active", state.excelFreezeLeft);
    btn.setAttribute("aria-pressed", String(state.excelFreezeLeft));
    btn.textContent = state.excelFreezeLeft ? "已鎖左欄" : "凍結左欄";
  }

  async function loadExcelReport(publishDate = null) {
    const reqId = ++state.excelReqId;
    const vp = document.getElementById("excel-sheet-viewport");
    const cnt = document.getElementById("excel-result-count");
    if (publishDate) {
      state.excelDate = publishDate;
      renderExcelDatePills();
    }
    if (cnt) cnt.textContent = "—";
    if (vp) vp.innerHTML = `<div class="status-box">正在產生當日 6 分頁中文回購 Excel…</div>`;

    try {
      let data = null;
      if (!state.staticMode) {
        try {
          const qs = publishDate ? `?date=${encodeURIComponent(publishDate)}` : "";
          data = await fetchApiJson(`./api/report${qs}`);
        } catch (err) {
          if (err?.isApiJsonError) throw err;
          state.staticMode = true;
        }
      }
      if (reqId !== state.excelReqId) return;
      if (!data) {
        if (!state.excelDates.length) {
          const meta = await fetchStaticJson("./data/dates.json");
          state.excelDates = meta.dates || [];
          renderExcelDatePills();
        }
        const target = publishDate || state.excelDates[0];
        if (!target) throw new Error("尚未同步港交所主板回購報告。");
        data = await fetchStaticJson(`./data/reports/${encodeURIComponent(target)}.json`);
      }
      if (reqId !== state.excelReqId) return;
      state.excelReport = data;
      state.excelDate = data.publish_date;
      if (!state.excelDates.includes(data.publish_date)) {
        state.excelDates = [data.publish_date, ...state.excelDates].sort().reverse();
      }
      renderExcelDatePills();
      const metaEl = document.getElementById("excel-date-meta");
      const customInp = document.getElementById("excel-custom-date");
      if (metaEl) {
        const late = data.late_count > 0 ? ` · 補報 <strong>${data.late_count}</strong> 筆` : "";
        metaEl.innerHTML = `登載日 <strong>${escapeHtml(data.publish_date)}</strong> · 交易日 <strong>${escapeHtml(data.target_trading_date)}</strong> · <strong>${data.target_count}</strong> 筆${late}`;
      }
      if (customInp) customInp.value = data.publish_date;
      renderExcelSheet();
      if (vp) { vp.scrollTop = 0; vp.scrollLeft = 0; }
    } catch (err) {
      if (reqId !== state.excelReqId) return;
      if (vp) vp.innerHTML = `<div class="status-box">${escapeHtml(err.message)}</div>`;
    }
  }

  function renderExcelSheet() {
    document.querySelectorAll("#excel-sheet-tabs .sheet-tab").forEach((btn) => {
      const act = btn.dataset.sheet === state.excelSheet;
      btn.classList.toggle("active", act);
      btn.setAttribute("aria-selected", String(act));
    });
    updateExcelFreezeButton();
    const r = state.excelReport;
    const vp = document.getElementById("excel-sheet-viewport");
    const cnt = document.getElementById("excel-result-count");
    if (!r || !vp) return;

    if (ANALYSIS_SHEETS.has(state.excelSheet)) {
      let list =
        state.excelSheet === "raw"
          ? [...(r.records || [])]
          : state.excelSheet === "pct"
            ? Array.isArray(r.sorted_by_pct_records)
              ? [...r.sorted_by_pct_records]
              : [...(r.records || [])].sort((a, b) => (b.cumulative_pct ?? -1) - (a.cumulative_pct ?? -1))
            : Array.isArray(r.sorted_by_amount_records)
              ? [...r.sorted_by_amount_records]
              : [...(r.records || [])].sort((a, b) => currencyRank(a.currency) - currencyRank(b.currency) || (b.aggregate_price ?? 0) - (a.aggregate_price ?? 0));

      if (state.excelQuery.trim()) {
        list = list.filter((rec) => matchesStockQuery(rec, state.excelQuery, true));
      }
      if (cnt) cnt.textContent = `${list.length} 筆`;
      if (!list.length) { vp.innerHTML = `<div class="status-box">找不到符合條件的回購紀錄。</div>`; return; }

      const rawHeaders = Array.isArray(r.analysis_headers) && r.analysis_headers.length === 13 ? r.analysis_headers : DEFAULT_ANALYSIS_HEADERS;
      const headers = rawHeaders.map((h) => HEADER_ALIAS[h] || h);
      const head = headers.map((h, i) => `<th scope="col" class="${i < 3 ? `col-freeze-${i + 1}` : ""}">${escapeHtml(h)}</th>`).join("");
      const body = list.map((rec, idx) => {
        const rk = `${state.excelSheet}:${rec.row_index ?? idx}:${rec.code}`;
        return `
          <tr data-row-key="${escapeHtml(rk)}" class="${state.excelSelectedRowKey === rk ? "is-selected" : ""}">
            <td class="align-right tabular col-freeze-1">${escapeHtml(fmtExcelPct(rec.cumulative_pct))}</td>
            <td class="align-center tabular col-freeze-2 col-code">${escapeHtml(rec.code)}</td>
            <td class="align-left col-freeze-3 col-name" title="${escapeHtml(rec.company_en)}">${escapeHtml(rec.name_zh)}</td>
            <td class="align-right tabular">${escapeHtml(fmtExcelInt(rec.aggregate_price))}</td>
            <td class="align-right tabular">${escapeHtml(fmtExcelInt(rec.shares))}</td>
            <td class="align-right tabular">${escapeHtml(fmtExcelPrice(rec.high_price))}</td>
            <td class="align-right tabular">${escapeHtml(fmtExcelPrice(rec.low_price))}</td>
            <td class="align-center">${escapeHtml(rec.currency)}</td>
            <td class="align-center">${escapeHtml(rec.method)}</td>
            <td class="align-right tabular">${escapeHtml(fmtExcelInt(rec.for_cancellation))}</td>
            <td class="align-right tabular">${escapeHtml(fmtExcelInt(rec.for_treasury))}</td>
            <td class="align-right tabular">${escapeHtml(typeof rec.cumulative_shares === "number" ? fmtExcelInt(rec.cumulative_shares) : rec.cumulative_shares ?? "")}</td>
            <td class="align-center">${escapeHtml(rec.sec_type)}</td>
          </tr>
        `;
      }).join("");
      vp.innerHTML = `<table class="excel-table analysis-table ${state.excelFreezeLeft ? "freeze-left" : ""}"><thead><tr>${head}</tr></thead><tbody>${body}</tbody></table>`;
      return;
    }

    if (state.excelSheet === "official") {
      const off = r.official_rows || [];
      if (!off.length) { if (cnt) cnt.textContent = "0 筆"; vp.innerHTML = `<div class="status-box">無官方原始欄位。</div>`; return; }
      let hIdx = off.findIndex((row) => String(row?.[0] ?? "").trim().startsWith("Company"));
      if (hIdx < 0) hIdx = Math.min(4, off.length - 1);
      const hRow = off[hIdx] || [];
      const cols = Math.max(14, hRow.length);
      const head = Array.from({ length: cols }, (_, i) => `<th scope="col">${escapeHtml(hRow[i] ?? "")}</th>`).join("");
      const parts = [];
      let n = 0;
      for (let i = hIdx + 1; i < off.length; i++) {
        const row = off[i] || [];
        if (row.every((v) => v == null || String(v).trim() === "")) continue;
        const first = String(row[0] ?? "").trim();
        const restBlank = row.slice(1).every((v) => v == null || String(v).trim() === "");
        if (first && restBlank) {
          if (!q || first.toLowerCase().includes(q)) parts.push(`<tr class="raw-note-row"><td colspan="${cols}" class="wrap-cell raw-note-cell">${escapeHtml(row[0])}</td></tr>`);
          continue;
        }
        if (q && !row.some((v) => String(v ?? "").toLowerCase().includes(q))) continue;
        n++;
        const rk = `official:${i}`;
        parts.push(`<tr data-row-key="${rk}" class="${state.excelSelectedRowKey === rk ? "is-selected" : ""}">${Array.from({ length: cols }, (_, ci) => `<td class="${ci === 0 ? "align-left" : ci === 1 ? "align-center tabular col-code" : ci === 2 || ci === 3 || ci === 8 ? "align-center" : "align-right tabular"}">${escapeHtml(row[ci] ?? "")}</td>`).join("")}</tr>`);
      }
      if (cnt) cnt.textContent = `${n} 筆`;
      vp.innerHTML = `<table class="excel-table official-table"><thead><tr>${head}</tr></thead><tbody>${parts.join("")}</tbody></table>`;
      return;
    }

    if (state.excelSheet === "mapping") {
      const rows = (r.mapping_rows || []).filter((row) => !q || row.some((c) => String(c ?? "").toLowerCase().includes(q)));
      if (cnt) cnt.textContent = `${rows.length} 筆`;
      vp.innerHTML = `<table class="excel-table mapping-table"><thead><tr><th>分析欄</th><th>中文欄名</th><th>官方原始欄／口徑</th><th>說明</th></tr></thead><tbody>${rows.map((row, i) => `<tr data-row-key="map:${i}"><td class="align-center col-code">${escapeHtml(row[0] ?? "")}</td><td class="align-left col-name">${escapeHtml(row[1] ?? "")}</td><td class="align-left">${escapeHtml(row[2] ?? "")}</td><td class="align-left wrap-cell">${escapeHtml(row[3] ?? "")}</td></tr>`).join("")}</tbody></table>`;
      return;
    }

    const rows = (r.source_rows || []).filter(([k, v]) => !q || String(k ?? "").toLowerCase().includes(q) || String(v ?? "").toLowerCase().includes(q));
    if (cnt) cnt.textContent = `${rows.length} 項`;
    vp.innerHTML = `<table class="excel-table source-table"><thead><tr><th>項目</th><th>內容</th></tr></thead><tbody>${rows.map(([k, v], i) => {
      const valHtml = k === "官方來源" && v
        ? `<a href="${escapeHtml(v)}" target="_blank" rel="noopener" class="sheet-link">${escapeHtml(v)}</a>`
        : escapeHtml(typeof v === "number" ? v.toLocaleString("en-US", { maximumFractionDigits: 2 }) : v ?? "");
      return `<tr data-row-key="src:${i}"><td class="align-left col-name">${escapeHtml(k ?? "")}</td><td class="align-left wrap-cell tabular">${valHtml}</td></tr>`;
    }).join("")}</tbody></table>`;
  }

  // ==========================================================================
  // Modals (Native <dialog>)
  // ==========================================================================
  function openProDialog() {
    const body = document.getElementById("pro-dialog-body");
    if (!body || !proDialog) return;
    const isYearly = state.selectedPlan !== "monthly";
    body.innerHTML = `
      <div class="dialog-head">
        <h2 id="pro-dialog-title" style="font-size:18px;font-weight:800">♛ 港股回購 Pro · v2.1</h2>
        <button type="button" class="dialog-close" data-action="close-dialog" aria-label="關閉">×</button>
      </div>
      <div style="background:linear-gradient(135deg,#0e2c49,#18446c);color:#fff;padding:15px;border-radius:14px">
        <div style="font-size:26px;font-weight:800" class="tabular">${isYearly ? 'HK$168<span style="font-size:13px;font-weight:600"> / 年</span>' : 'HK$18<span style="font-size:13px;font-weight:600"> / 月</span>'}</div>
        <div style="font-size:12px;opacity:.88;margin-top:2px">${isYearly ? "折合 HK$14/月（省 22%）· " : ""}首 7 天免費試用 · iOS App Store 自動續訂 · 網頁版預覽免費開放</div>
        <div class="plan-grid tabular" style="margin-top:10px" role="radiogroup" aria-label="選擇方案">
          <button type="button" class="plan-card ${isYearly ? "active" : ""}" data-action="select-plan-dialog" data-plan="yearly" role="radio" aria-checked="${isYearly}">
            <span class="plan-badge">省 22%</span>
            <div class="plan-title">年費</div>
            <div class="plan-price">HK$168<span>/年</span></div>
            <div class="plan-sub">7 日試用</div>
          </button>
          <button type="button" class="plan-card ${!isYearly ? "active" : ""}" data-action="select-plan-dialog" data-plan="monthly" role="radio" aria-checked="${!isYearly}">
            <div class="plan-title">月費</div>
            <div class="plan-price">HK$18<span>/月</span></div>
            <div class="plan-sub">7 日試用</div>
          </button>
        </div>
      </div>
      <ul style="margin:0;padding-left:18px;font-size:12.5px;color:var(--text-2);display:flex;flex-direction:column;gap:4px">
        <li>解鎖 2024–2026 完整回購異動雷達（5日 / 20日 / 自選雙日）</li>
        <li>解鎖四大選股策略、16 項多因子篩選器與 CSV 匯出</li>
        <li>解鎖全港股回購公司「三年三表」與逐日交易明細</li>
        <li>零廣告、每日背景自動更新港交所報告與自選股通知</li>
      </ul>
      <div style="display:flex;flex-direction:column;gap:8px">
        <button type="button" class="btn btn-gold" data-action="activate-pro-demo">
          ${isPro() ? "✓ 已啟用 Pro 試用體驗" : `模擬 StoreKit 2 試用 7 日（其後 ${isYearly ? "HK$168/年" : "HK$18/月"}）`}
        </button>
        <div style="display:flex;gap:8px">
          <button type="button" class="btn" style="flex:1" data-action="switch-free-demo">切換免費版預覽</button>
          <button type="button" class="btn" style="flex:1" data-action="close-dialog">稍後再說</button>
        </div>
      </div>
      <div class="legal-links-row" style="justify-content:center;font-size:11.5px;padding-top:2px">
        <a href="./privacy.html" target="_blank" rel="noopener">私隱政策</a>
        <a href="./terms.html" target="_blank" rel="noopener">使用條款 (EULA)</a>
        <a href="./support.html" target="_blank" rel="noopener">技術支援</a>
      </div>
      <div class="muted" style="font-size:10.5px;line-height:1.45;text-align:center">公開數據僅供研究參考，不構成投資建議。</div>
    `;
    if (!proDialog.open) proDialog.showModal();
  }

  function openAlphaDialog() {
    const c = state.companyMap.get(state.selectedCode);
    const body = document.getElementById("alpha-dialog-body");
    if (!c || !body || !alphaDialog) return;
    const b = c.alpha_breakdown || {};
    const pillars = [
      ["總股東回報率", b.shareholder_yield ?? 0, 25, "var(--green)"],
      ["均價折讓 (抄公司底)", b.vwap_discount ?? 0, 20, "var(--navy)"],
      ["FCF 資金品質與覆蓋", b.quality_fcf ?? 0, 25, "var(--blue)"],
      ["估值與 ROE 質素", b.valuation_roe ?? 0, 15, "var(--gold)"],
      ["真註銷純度與連買", b.purity_streak ?? 0, 15, "var(--amber)"],
    ];
    body.innerHTML = `
      <div class="dialog-head">
        <h2 id="alpha-dialog-title" style="font-size:17px;font-weight:800">${escapeHtml(c.code)} ${escapeHtml(c.name_zh)} · Alpha 評分</h2>
        <button type="button" class="dialog-close" data-action="close-dialog" aria-label="關閉">×</button>
      </div>
      <div style="display:flex;align-items:center;gap:14px">
        ${renderAlphaRing(c.alpha_score, 68)}
        <div>
          <div style="font-size:15px;font-weight:800">${escapeHtml(c.valuation_tag || "待評估")}</div>
          <div class="muted" style="font-size:12px">${escapeHtml(c.funding_quality_tag || "綜合量化評分（滿分 100）")}</div>
        </div>
      </div>
      <div style="display:flex;flex-direction:column;gap:10px" class="tabular">
        ${pillars.map(([lbl, val, max, col]) => `
          <div class="pillar-row">
            <div class="pillar-head"><span>${lbl}</span><span>${val} / ${max}</span></div>
            <div class="progress-track"><div class="progress-fill" style="width:${Math.min(100, (val / max) * 100).toFixed(1)}%;background:${col}"></div></div>
          </div>
        `).join("")}
      </div>
      <div class="muted" style="font-size:11px">評分僅供研究參考，不構成任何投資建議。</div>
    `;
    if (!alphaDialog.open) alphaDialog.showModal();
  }

  // ==========================================================================
  // Theme Control (Modern Web Guidance meta[name="color-scheme"])
  // ==========================================================================
  function applyTheme(choice) {
    const meta = document.querySelector('meta[name="color-scheme"]');
    const root = document.documentElement;
    if (choice === "system") {
      try { localStorage.removeItem(STORAGE_KEYS.theme); } catch (_) {}
      if (meta) meta.content = "light dark";
      root.removeAttribute("data-theme");
      showToast("已切換為跟隨系統外觀");
    } else if (choice === "light" || choice === "dark") {
      try { localStorage.setItem(STORAGE_KEYS.theme, choice); } catch (_) {}
      if (meta) meta.content = choice;
      root.setAttribute("data-theme", choice);
      showToast(choice === "dark" ? "已切換為深色外觀" : "已切換為淺色外觀");
    }
    if (state.view === "pro" && state.proSubTab === "membership") renderMembershipPane();
  }

  function toggleThemeTwoState() {
    const root = document.documentElement;
    const explicit = root.getAttribute("data-theme");
    const sysDark = window.matchMedia("(prefers-color-scheme: dark)").matches;
    const currentlyDark = explicit === "dark" || (!explicit && sysDark);
    const target = currentlyDark ? "light" : "dark";
    const matchesSys = (target === "dark") === sysDark;
    applyTheme(matchesSys ? "system" : target);
  }

  async function refreshAll(clearCaches = false) {
    const icons = [document.getElementById("btn-refresh"), document.getElementById("btn-refresh-desktop")];
    icons.forEach((b) => b?.classList.add("spinning"));
    showToast(clearCaches ? "正在清除快取並重新同步…" : "正在更新資料庫與即時報價…");
    if (clearCaches && "caches" in window) {
      try {
        const keys = await caches.keys();
        await Promise.all(keys.map((k) => caches.delete(k)));
      } catch (_) {}
    }
    state.finShardCache.clear();
    state.finDirectCache.clear();
    state.ledgerCache.clear();
    state.companyDetail = null;
    state.timelineLoadedYears = new Set();
    state.timelineRows = [];
    await loadCoreDb(true);
    if (state.proInitialized) await loadExcelInitial();
    icons.forEach((b) => b?.classList.remove("spinning"));
  }

  // ==========================================================================
  // Event Delegation
  // ==========================================================================
  document.addEventListener("click", (e) => {
    // Bottom / Sidebar Navigation
    const navBtn = e.target.closest("[data-nav]");
    if (navBtn) {
      navigateTo(navBtn.dataset.nav, { fromUser: true });
      return;
    }

    // Action dispatch
    const actEl = e.target.closest("[data-action]");
    if (!actEl) return;
    const act = actEl.dataset.action;

    if (act === "star") {
      e.stopPropagation();
      toggleWatchlist(actEl.dataset.star);
      return;
    }
    if (act === "open-company") {
      openCompany(actEl.dataset.code);
      return;
    }
    if (act === "go-back") {
      navigateTo(state.prevView || "overview");
      return;
    }
    if (act === "retry-db" || act === "refresh-all") {
      refreshAll(false);
      return;
    }
    if (act === "clear-cache-refresh") {
      refreshAll(true);
      return;
    }
    if (act === "go-excel") {
      navigateTo("pro", { proSubTab: "excel" });
      return;
    }
    if (act === "go-diff") {
      navigateTo("diff", { diffSubTab: actEl.dataset.sub || "newly_joined" });
      return;
    }
    if (act === "go-screener") {
      navigateTo("screener");
      return;
    }
    if (act === "chart-mode") {
      state.chartMode = actEl.dataset.mode;
      renderOverview();
      return;
    }
    if (act === "king-mode") {
      state.kingMode = actEl.dataset.mode;
      renderOverview();
      return;
    }
    if (act === "diff-mode") {
      state.diffMode = actEl.dataset.mode;
      renderDiffView();
      return;
    }
    if (act === "diff-sub") {
      state.diffSubTab = actEl.dataset.sub;
      renderDiffView();
      return;
    }
    if (act === "diff-joined-filter") {
      state.diffJoinedFilter = actEl.dataset.filter;
      renderDiffView();
      return;
    }
    if (act === "run-custom-diff") {
      state.customDateA = document.getElementById("diff-date-a")?.value || state.customDateA;
      state.customDateB = document.getElementById("diff-date-b")?.value || state.customDateB;
      runCustomDiff();
      return;
    }
    if (act === "scr-preset") {
      applyStrategyPreset(actEl.dataset.preset);
      return;
    }
    if (act === "toggle-scr-drawer") {
      state.scrDrawerOpen = !state.scrDrawerOpen;
      const dr = document.getElementById("scr-filter-drawer");
      if (dr) dr.hidden = !state.scrDrawerOpen;
      actEl.innerHTML = `篩選器 ${countActiveFilters() ? `<span class="pill pill-navy tabular">${countActiveFilters()}</span>` : ""} ${state.scrDrawerOpen ? "▲" : "▼"}`;
      return;
    }
    if (act === "reset-scr") {
      state.scrQuery = "";
      state.scrPreset = "";
      state.scrPeriod = "ttm";
      state.scrMinAmtYi = "";
      state.scrMinBuybackYield = "";
      state.scrMinSy = "";
      state.scrMinStreak = "";
      state.scrBelowVwap = false;
      state.scrCancelOnly = false;
      state.scrDiffStatus = "all";
      state.scrMaxPe = "";
      state.scrMaxPb = "";
      state.scrMinDiv = "";
      state.scrMinRoe = "";
      state.scrPositiveFcf = false;
      state.scrNetCashOnly = false;
      state.scrFcfCover1x = false;
      state.scrWatchOnly = false;
      state.scrSort = "alpha_desc";
      state.scrLimit = 40;
      renderScreenerView();
      return;
    }
    if (act === "scr-toggle") {
      const k = actEl.dataset.key;
      state[k] = !state[k];
      state.scrPreset = "";
      state.scrLimit = 40;
      actEl.classList.toggle("active", state[k]);
      renderScreenerResults();
      return;
    }
    if (act === "scr-more") {
      state.scrLimit += 40;
      renderScreenerResults();
      return;
    }
    if (act === "export-csv") {
      exportScreenerCsv();
      return;
    }
    if (act === "stmt-tab") {
      state.stmtTab = actEl.dataset.tab;
      const card = document.getElementById("company-statements-card");
      if (card) card.innerHTML = renderStatementsSection(state.companyDetail);
      return;
    }
    if (act === "tl-year") {
      const y = actEl.dataset.year;
      state.timelineYear = y;
      if (y !== "ALL" && !state.timelineLoadedYears.has(y)) {
        loadCompanyTimelineYear(state.selectedCode, y);
      } else {
        renderCompanyTimelineSlot();
      }
      return;
    }
    if (act === "tl-load-all") {
      const years = (state.manifest?.years || [2024, 2025, 2026]).map(String);
      Promise.all(years.map((y) => loadCompanyTimelineYear(state.selectedCode, y)));
      return;
    }
    if (act === "pro-sub") {
      state.proSubTab = actEl.dataset.sub;
      renderProView();
      return;
    }
    if (act === "open-pro-dialog") {
      openProDialog();
      return;
    }
    if (act === "open-alpha") {
      openAlphaDialog();
      return;
    }
    if (act === "close-dialog") {
      actEl.closest("dialog")?.close();
      return;
    }
    if (act === "select-plan") {
      state.selectedPlan = actEl.dataset.plan === "monthly" ? "monthly" : "yearly";
      renderMembershipPane();
      return;
    }
    if (act === "select-plan-dialog") {
      state.selectedPlan = actEl.dataset.plan === "monthly" ? "monthly" : "yearly";
      openProDialog();
      return;
    }
    if (act === "focus-offer-code") {
      const inp = document.getElementById("offer-code-input");
      if (inp) {
        inp.scrollIntoView({ behavior: "smooth", block: "center" });
        setTimeout(() => inp.focus(), 200);
      }
      return;
    }
    if (act === "redeem-offer-code") {
      const inp = document.getElementById("offer-code-input");
      const code = (inp?.value || "").trim().toUpperCase();
      if (!code) {
        showToast("請先輸入優惠碼（測試可用 HKEXPRO7）");
        inp?.focus();
        return;
      }
      saveProMode("pro");
      state.offerCodeNote = `✓ 已於預覽模式模擬兌換「${code}」，解鎖 Pro 完整功能（正式版經 App Store Offer Codes 驗證）。`;
      showToast(`✓ 已模擬兌換優惠碼 ${code}`);
      renderCurrentView();
      return;
    }
    if (act === "test-push-notif") {
      triggerSimulatedPushNotification();
      return;
    }
    if (act === "activate-pro-demo") {
      saveProMode("pro");
      proDialog?.close();
      const label = state.selectedPlan === "monthly" ? "HK$18/月" : "HK$168/年";
      showToast(`✓ 已啟用 Pro 試用模式（${label} 預覽）`);
      renderCurrentView();
      return;
    }
    if (act === "switch-free-demo") {
      saveProMode("free");
      proDialog?.close();
      showToast("已切換為免費版預覽模式");
      renderCurrentView();
      return;
    }
    if (act === "set-pro-mode") {
      saveProMode(actEl.dataset.mode);
      showToast(isPro() ? "已切換為 Pro 完整體驗" : "已切換為免費版預覽");
      renderCurrentView();
      return;
    }
    if (act === "restore-pro") {
      saveProMode("pro");
      showToast("✓ 已恢復港股回購 Pro 會員權限（預覽）");
      renderCurrentView();
      return;
    }
    if (act === "clear-watchlist") {
      state.watchlist.clear();
      saveWatchlist();
      renderMembershipPane();
      showToast("已清空自選股");
      return;
    }
    if (act === "set-theme") {
      applyTheme(actEl.dataset.theme);
    }
  });

  // Header & Sidebar fixed controls
  document.getElementById("btn-theme")?.addEventListener("click", toggleThemeTwoState);
  document.getElementById("btn-theme-desktop")?.addEventListener("click", toggleThemeTwoState);
  document.getElementById("btn-refresh")?.addEventListener("click", () => refreshAll(false));
  document.getElementById("btn-refresh-desktop")?.addEventListener("click", () => refreshAll(false));
  document.getElementById("btn-pro-header")?.addEventListener("click", openProDialog);
  document.getElementById("sidebar-pro-btn")?.addEventListener("click", () => navigateTo("pro", { proSubTab: "membership" }));

  // Keyboard activation for clickable rows
  document.addEventListener("keydown", (e) => {
    if (e.key !== "Enter" && e.key !== " ") return;
    const row = e.target.closest("[role='button'][data-action]");
    if (!row || row.tagName === "BUTTON") return;
    e.preventDefault();
    row.click();
  });

  // SVG Chart Interactive Tooltip Delegation (hover + iPhone tap)
  document.addEventListener("pointerover", (e) => {
    if (e.pointerType === "touch") return;
    const g = e.target.closest("[data-tip]");
    if (!g) return;
    showTooltip(g.dataset.tip, e.clientX, e.clientY);
  });
  document.addEventListener("pointermove", (e) => {
    if (e.pointerType === "touch" || tooltipEl.hidden) return;
    const g = e.target.closest("[data-tip]");
    if (!g) { hideTooltip(); return; }
    showTooltip(g.dataset.tip, e.clientX, e.clientY);
  });
  document.addEventListener("pointerout", (e) => {
    if (e.pointerType === "touch") return;
    if (e.target.closest("[data-tip]")) hideTooltip();
  });
  document.addEventListener("pointerdown", (e) => {
    const g = e.target.closest("[data-tip]");
    if (g && e.pointerType === "touch") {
      showTooltip(g.dataset.tip, e.clientX, e.clientY);
    } else if (!g && !tooltipEl.hidden) {
      hideTooltip();
    }
  });
  appMain.addEventListener("scroll", hideTooltip, { passive: true });

  // Sync theme changes across tabs
  window.addEventListener("storage", (e) => {
    if (e.key === STORAGE_KEYS.theme) {
      const val = e.newValue;
      const meta = document.querySelector('meta[name="color-scheme"]');
      if (val === "light" || val === "dark") {
        if (meta) meta.content = val;
        document.documentElement.setAttribute("data-theme", val);
      } else {
        if (meta) meta.content = "light dark";
        document.documentElement.removeAttribute("data-theme");
      }
    }
  });

  desktopTableMq.addEventListener("change", (e) => {
    if (!state.excelFreezeUserToggled) {
      state.excelFreezeLeft = e.matches;
      updateExcelFreezeButton();
      document.querySelector(".excel-table.analysis-table")?.classList.toggle("freeze-left", state.excelFreezeLeft);
    }
  });

  // Register Service Worker with relative path for subpath hosting
  if ("serviceWorker" in navigator) {
    navigator.serviceWorker.register("./sw.js").catch(() => {});
  }

  // Simulated iOS BGAppRefreshTask / Watchlist Push Notification Banner (Preview)
  let pushBannerTimer = null;
  function triggerSimulatedPushNotification() {
    let banner = document.getElementById("ios-push-banner");
    if (!banner) {
      banner = document.createElement("div");
      banner.id = "ios-push-banner";
      banner.className = "ios-push-banner";
      banner.setAttribute("role", "status");
      banner.setAttribute("aria-live", "polite");
      banner.innerHTML = `
        <img src="./icon.svg" alt="" class="ios-push-ico" />
        <div class="ios-push-body">
          <div class="ios-push-top"><span>港股回購 PRO</span><span>剛剛</span></div>
          <div class="ios-push-title" id="ios-push-title"></div>
          <div class="ios-push-msg" id="ios-push-msg"></div>
        </div>
      `;
      banner.addEventListener("click", () => {
        banner.classList.remove("show");
        navigateTo("diff");
      });
      document.body.appendChild(banner);
    }
    const m = state.manifest;
    const watchedFirst = [...state.watchlist].map((k) => state.companyMap.get(k)).find(Boolean);
    const joinedCnt = state.diffLatest?.t_vs_t1?.newly_joined?.length || 0;
    const td = m?.latest_trading_date || "最新交易日";
    const titleEl = document.getElementById("ios-push-title");
    const msgEl = document.getElementById("ios-push-msg");
    if (titleEl) {
      titleEl.textContent = watchedFirst
        ? `自選股更新：${watchedFirst.code} ${watchedFirst.name_zh || ""}`
        : `港交所已更新（${td}）`;
    }
    if (msgEl) {
      const amtTxt = watchedFirst && isNum(watchedFirst.buyback_latest_hkd) && watchedFirst.buyback_latest_hkd > 0
        ? `當日回購 ${fmtMoneyYi(watchedFirst.buyback_latest_hkd)} · `
        : "";
      msgEl.textContent = `${amtTxt}偵測到 ${joinedCnt} 家新加入／重啟回購，輕觸查看異動雷達。`;
    }
    banner.classList.remove("show");
    void banner.offsetWidth;
    banner.classList.add("show");
    clearTimeout(pushBannerTimer);
    pushBannerTimer = setTimeout(() => banner.classList.remove("show"), 5500);
  }

  // Same-origin postMessage bridge for preview.html interactive iPhone studio
  window.addEventListener("message", (e) => {
    if (e.origin !== window.location.origin) return;
    const data = e.data;
    if (!data || data.type !== "hkex-preview-cmd") return;
    if (data.cmd === "navigate" && ["overview", "diff", "screener", "company", "pro"].includes(data.value)) {
      if (data.value === "pro") {
        navigateTo("pro", { proSubTab: "membership" });
      } else {
        navigateTo(data.value);
      }
    } else if (data.cmd === "pro-mode" && (data.value === "pro" || data.value === "free")) {
      saveProMode(data.value);
      showToast(isPro() ? "♛ 已切換為 Pro 完整體驗" : "🔒 已切換為免費版權限閘門預覽");
      renderCurrentView();
    } else if (data.cmd === "theme") {
      toggleThemeTwoState();
    } else if (data.cmd === "test-push") {
      triggerSimulatedPushNotification();
    }
  });

  // Boot
  updateGlobalProChrome();
  loadCoreDb(false);
})();
