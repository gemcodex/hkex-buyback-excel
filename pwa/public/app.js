(() => {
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
  const desktopMq = window.matchMedia("(min-width: 768px)");

  const state = {
    dates: [],
    selectedDate: null,
    report: null,
    sheet: "amount", // "raw" | "pct" | "amount" | "official" | "mapping" | "source"
    query: "",
    freezeLeft: desktopMq.matches,
    freezeUserToggled: false,
    selectedRowKey: null,
    loading: false,
    staticMode: window.location.hostname.endsWith(".github.io"),
  };

  let activeReqId = 0;

  const els = {
    dateMeta: document.getElementById("date-meta"),
    customDate: document.getElementById("custom-date"),
    datePills: document.getElementById("date-pills"),
    sheetTabs: document.getElementById("sheet-tabs"),
    searchInput: document.getElementById("search-input"),
    searchClear: document.getElementById("search-clear"),
    resultCount: document.getElementById("result-count"),
    btnFreeze: document.getElementById("btn-freeze"),
    sheetViewport: document.getElementById("sheet-viewport"),
    btnRefresh: document.getElementById("btn-refresh"),
    btnTheme: document.getElementById("btn-theme"),
    toast: document.getElementById("toast"),
  };

  let toastTimer = null;
  function showToast(msg) {
    els.toast.textContent = msg;
    els.toast.classList.add("show");
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => els.toast.classList.remove("show"), 2600);
  }

  function escapeHtml(str) {
    return String(str ?? "")
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;");
  }

  // Exact Excel cell formatters matching buyback_engine.py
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
    return Number(val).toLocaleString("en-US", {
      minimumFractionDigits: 2,
      maximumFractionDigits: 2,
    });
  }

  function currencyRank(curr) {
    const c = String(curr || "").toUpperCase();
    if (c === "HKD") return 0;
    if (c === "RMB") return 1;
    return 2;
  }

  function renderDatePills() {
    els.datePills.innerHTML = state.dates
      .map((d) => {
        const short = d.slice(5);
        const active = d === state.selectedDate ? "active" : "";
        return `<button class="date-pill tabular ${active}" data-date="${escapeHtml(d)}" type="button">${escapeHtml(short)}</button>`;
      })
      .join("");
  }

  function renderDateMeta() {
    const r = state.report;
    if (!r) return;
    const latePart =
      r.late_count > 0 ? ` · 補報 <strong>${r.late_count}</strong> 筆` : "";
    els.dateMeta.innerHTML =
      `登載日 <strong>${escapeHtml(r.publish_date)}</strong> · ` +
      `目標交易日 <strong>${escapeHtml(r.target_trading_date)}</strong> · ` +
      `紀錄 <strong>${r.target_count}</strong> 筆${latePart}`;
    els.customDate.value = r.publish_date;
  }

  function updateTabUI() {
    const tabs = els.sheetTabs.querySelectorAll(".sheet-tab");
    let activeEl = null;
    tabs.forEach((btn) => {
      const isActive = btn.dataset.sheet === state.sheet;
      btn.classList.toggle("active", isActive);
      btn.setAttribute("aria-selected", isActive ? "true" : "false");
      if (isActive) activeEl = btn;
    });
    if (activeEl && typeof activeEl.scrollIntoView === "function") {
      activeEl.scrollIntoView({ inline: "center", block: "nearest" });
    }
  }

  function updateFreezeButton() {
    const isAnalysis = ANALYSIS_SHEETS.has(state.sheet);
    els.btnFreeze.hidden = !isAnalysis;
    els.btnFreeze.classList.toggle("active", state.freezeLeft);
    els.btnFreeze.setAttribute("aria-pressed", state.freezeLeft ? "true" : "false");
    els.btnFreeze.textContent = state.freezeLeft ? "已鎖左欄" : "凍結左欄";
  }

  function getAnalysisRecords(sheetKey) {
    const r = state.report;
    if (!r) return [];
    let list;
    if (sheetKey === "raw") {
      list = [...(r.records || [])];
    } else if (sheetKey === "pct") {
      if (Array.isArray(r.sorted_by_pct_records)) {
        list = [...r.sorted_by_pct_records];
      } else {
        list = [...(r.records || [])].sort((a, b) => {
          const aNull = a.cumulative_pct == null ? 1 : 0;
          const bNull = b.cumulative_pct == null ? 1 : 0;
          if (aNull !== bNull) return aNull - bNull;
          if ((b.cumulative_pct ?? 0) !== (a.cumulative_pct ?? 0)) {
            return (b.cumulative_pct ?? 0) - (a.cumulative_pct ?? 0);
          }
          return a.code.localeCompare(b.code);
        });
      }
    } else {
      if (Array.isArray(r.sorted_by_amount_records)) {
        list = [...r.sorted_by_amount_records];
      } else {
        list = [...(r.records || [])].sort((a, b) => {
          const ra = currencyRank(a.currency);
          const rb = currencyRank(b.currency);
          if (ra !== rb) return ra - rb;
          if (a.currency !== b.currency) return a.currency.localeCompare(b.currency);
          if ((b.aggregate_price ?? 0) !== (a.aggregate_price ?? 0)) {
            return (b.aggregate_price ?? 0) - (a.aggregate_price ?? 0);
          }
          return a.code.localeCompare(b.code);
        });
      }
    }

    const q = state.query.trim().toLowerCase();
    if (!q) return list;
    const stripped = q.replace(/^0+/, "");
    return list.filter(
      (rec) =>
        (rec.code || "").toLowerCase().includes(q) ||
        (stripped && (rec.code || "").replace(/^0+/, "").includes(stripped)) ||
        (rec.name_zh || "").toLowerCase().includes(q) ||
        (rec.company_en || "").toLowerCase().includes(q) ||
        (rec.currency || "").toLowerCase().includes(q) ||
        (rec.sec_type || "").toLowerCase().includes(q)
    );
  }

  function renderAnalysisSheet(sheetKey) {
    const rows = getAnalysisRecords(sheetKey);
    els.resultCount.textContent = `${rows.length} 筆`;

    if (!rows.length) {
      els.sheetViewport.innerHTML = `<div class="status-box">找不到符合條件的回購紀錄。</div>`;
      return;
    }

    const rawHeaders =
      Array.isArray(state.report.analysis_headers) && state.report.analysis_headers.length === 13
        ? state.report.analysis_headers
        : DEFAULT_ANALYSIS_HEADERS;
    const headers = rawHeaders.map((h) => HEADER_ALIAS[h] || h);

    const headCells = headers
      .map((h, i) => {
        const freezeCls = i < 3 ? `col-freeze-${i + 1}` : "";
        return `<th scope="col" class="${freezeCls}">${escapeHtml(h)}</th>`;
      })
      .join("");

    const bodyRows = rows
      .map((rec, idx) => {
        const rowKey = `${sheetKey}:${rec.row_index ?? idx}:${rec.code}`;
        const selCls = state.selectedRowKey === rowKey ? "is-selected" : "";
        const aggTitle =
          rec.aggregate_price != null && !Number.isInteger(rec.aggregate_price)
            ? ` title="精確原幣金額：${escapeHtml(rec.aggregate_price)}"`
            : "";
        const cumSharesVal =
          typeof rec.cumulative_shares === "number"
            ? fmtExcelInt(rec.cumulative_shares)
            : rec.cumulative_shares ?? "";

        return `
          <tr data-row-key="${escapeHtml(rowKey)}" class="${selCls}">
            <td class="align-right tabular col-freeze-1">${escapeHtml(fmtExcelPct(rec.cumulative_pct))}</td>
            <td class="align-center tabular col-freeze-2 col-code">${escapeHtml(rec.code)}</td>
            <td class="align-left col-freeze-3 col-name" title="${escapeHtml(rec.company_en)}">${escapeHtml(rec.name_zh)}</td>
            <td class="align-right tabular"${aggTitle}>${escapeHtml(fmtExcelInt(rec.aggregate_price))}</td>
            <td class="align-right tabular">${escapeHtml(fmtExcelInt(rec.shares))}</td>
            <td class="align-right tabular">${escapeHtml(fmtExcelPrice(rec.high_price))}</td>
            <td class="align-right tabular">${escapeHtml(fmtExcelPrice(rec.low_price))}</td>
            <td class="align-center">${escapeHtml(rec.currency)}</td>
            <td class="align-center">${escapeHtml(rec.method)}</td>
            <td class="align-right tabular">${escapeHtml(fmtExcelInt(rec.for_cancellation))}</td>
            <td class="align-right tabular">${escapeHtml(fmtExcelInt(rec.for_treasury))}</td>
            <td class="align-right tabular">${escapeHtml(cumSharesVal)}</td>
            <td class="align-center">${escapeHtml(rec.sec_type)}</td>
          </tr>
        `;
      })
      .join("");

    const freezeCls = state.freezeLeft ? "freeze-left" : "";
    els.sheetViewport.innerHTML = `
      <table class="excel-table analysis-table ${freezeCls}">
        <thead><tr>${headCells}</tr></thead>
        <tbody>${bodyRows}</tbody>
      </table>
    `;
  }

  function renderOfficialSheet() {
    const officialRows = state.report?.official_rows || [];
    if (!officialRows.length) {
      els.resultCount.textContent = "0 筆";
      els.sheetViewport.innerHTML = `<div class="status-box">找不到官方原始欄位資料。</div>`;
      return;
    }

    let headerIdx = officialRows.findIndex((row) =>
      String(row?.[0] ?? "").trim().startsWith("Company")
    );
    if (headerIdx < 0) {
      headerIdx = Math.min(4, officialRows.length - 1);
    }

    const headerRow = officialRows[headerIdx] || [];
    const colCount = Math.max(14, headerRow.length);
    const headCells = Array.from({ length: colCount }, (_, i) => {
      const label = headerRow[i] == null ? "" : String(headerRow[i]);
      return `<th scope="col">${escapeHtml(label)}</th>`;
    }).join("");

    const q = state.query.trim().toLowerCase();
    const stripped = q.replace(/^0+/, "");

    const bodyParts = [];
    let dataRowCount = 0;

    for (let i = headerIdx + 1; i < officialRows.length; i++) {
      const row = officialRows[i] || [];
      const isAllBlank = row.every((v) => v == null || String(v).trim() === "");
      if (isAllBlank) continue;

      const firstText = String(row[0] ?? "").trim();
      const restBlank = row.slice(1).every((v) => v == null || String(v).trim() === "");
      const isSingleNote = firstText !== "" && restBlank;

      if (isSingleNote) {
        if (!q || firstText.toLowerCase().includes(q)) {
          bodyParts.push(
            `<tr class="raw-note-row"><td colspan="${colCount}" class="wrap-cell raw-note-cell">${escapeHtml(row[0])}</td></tr>`
          );
        }
        continue;
      }

      if (q) {
        const codeCell = String(row[1] ?? "").trim().toLowerCase();
        const codeMatch = stripped && codeCell.replace(/^0+/, "").includes(stripped);
        const anyCellMatch = row.some((v) => String(v ?? "").toLowerCase().includes(q));
        if (!codeMatch && !anyCellMatch) continue;
      }

      dataRowCount += 1;
      const rowKey = `official:${i}`;
      const selCls = state.selectedRowKey === rowKey ? "is-selected" : "";
      const tds = Array.from({ length: colCount }, (_, cIdx) => {
        const val = row[cIdx];
        const text = val == null ? "" : String(val);
        let cls = "align-right tabular";
        if (cIdx === 0) cls = "align-left";
        else if (cIdx === 1) cls = "align-center tabular col-code";
        else if (cIdx === 2 || cIdx === 3 || cIdx === 8) cls = "align-center";
        return `<td class="${cls}">${escapeHtml(text)}</td>`;
      }).join("");

      bodyParts.push(`<tr data-row-key="${rowKey}" class="${selCls}">${tds}</tr>`);
    }

    els.resultCount.textContent = `${dataRowCount} 筆`;

    if (!bodyParts.length) {
      els.sheetViewport.innerHTML = `<div class="status-box">找不到符合條件的官方原始紀錄。</div>`;
      return;
    }

    els.sheetViewport.innerHTML = `
      <table class="excel-table official-table">
        <thead><tr>${headCells}</tr></thead>
        <tbody>${bodyParts.join("")}</tbody>
      </table>
    `;
  }

  function renderMappingSheet() {
    const allRows = state.report?.mapping_rows || [];
    const q = state.query.trim().toLowerCase();
    const rows = q
      ? allRows.filter((row) => row.some((cell) => String(cell ?? "").toLowerCase().includes(q)))
      : allRows;

    els.resultCount.textContent = `${rows.length} 筆`;

    if (!rows.length) {
      els.sheetViewport.innerHTML = `<div class="status-box">找不到符合條件的欄位對照項目。</div>`;
      return;
    }

    const headers = ["分析欄", "中文欄名", "官方原始欄／口徑", "說明"];
    const headCells = headers.map((h) => `<th scope="col">${escapeHtml(h)}</th>`).join("");

    const bodyRows = rows
      .map((row, idx) => {
        const rowKey = `mapping:${idx}:${row[0] ?? idx}`;
        const selCls = state.selectedRowKey === rowKey ? "is-selected" : "";
        return `
          <tr data-row-key="${escapeHtml(rowKey)}" class="${selCls}">
            <td class="align-center col-code">${escapeHtml(row[0] ?? "")}</td>
            <td class="align-left col-name">${escapeHtml(row[1] ?? "")}</td>
            <td class="align-left">${escapeHtml(row[2] ?? "")}</td>
            <td class="align-left wrap-cell">${escapeHtml(row[3] ?? "")}</td>
          </tr>
        `;
      })
      .join("");

    els.sheetViewport.innerHTML = `
      <table class="excel-table mapping-table">
        <thead><tr>${headCells}</tr></thead>
        <tbody>${bodyRows}</tbody>
      </table>
    `;
  }

  function formatSourceValueHtml(key, val) {
    if (key === "官方來源" && val) {
      const safe = escapeHtml(val);
      return `<a href="${safe}" target="_blank" rel="noopener" class="sheet-link">${safe}</a>`;
    }
    if (typeof val === "number") {
      if (String(key).includes("回購總代價")) {
        return escapeHtml(val.toLocaleString("en-US", { maximumFractionDigits: 2 }));
      }
      if (Number.isInteger(val)) {
        return escapeHtml(val.toLocaleString("en-US"));
      }
      return escapeHtml(String(val));
    }
    return escapeHtml(val == null ? "" : val);
  }

  function renderSourceSheet() {
    const allRows = state.report?.source_rows || [];
    const q = state.query.trim().toLowerCase();
    const rows = q
      ? allRows.filter(
          ([k, v]) =>
            String(k ?? "").toLowerCase().includes(q) ||
            String(v ?? "").toLowerCase().includes(q)
        )
      : allRows;

    els.resultCount.textContent = `${rows.length} 項`;

    if (!rows.length) {
      els.sheetViewport.innerHTML = `<div class="status-box">找不到符合條件的來源或核對項目。</div>`;
      return;
    }

    const headCells = ["項目", "內容"]
      .map((h) => `<th scope="col">${escapeHtml(h)}</th>`)
      .join("");

    const bodyRows = rows
      .map(([k, v], idx) => {
        const rowKey = `source:${idx}:${k ?? idx}`;
        const selCls = state.selectedRowKey === rowKey ? "is-selected" : "";
        return `
          <tr data-row-key="${escapeHtml(rowKey)}" class="${selCls}">
            <td class="align-left col-name">${escapeHtml(k ?? "")}</td>
            <td class="align-left wrap-cell tabular">${formatSourceValueHtml(k, v)}</td>
          </tr>
        `;
      })
      .join("");

    els.sheetViewport.innerHTML = `
      <table class="excel-table source-table">
        <thead><tr>${headCells}</tr></thead>
        <tbody>${bodyRows}</tbody>
      </table>
    `;
  }

  function renderSheet() {
    updateTabUI();
    updateFreezeButton();

    if (!state.report) return;

    if (ANALYSIS_SHEETS.has(state.sheet)) {
      renderAnalysisSheet(state.sheet);
    } else if (state.sheet === "official") {
      renderOfficialSheet();
    } else if (state.sheet === "mapping") {
      renderMappingSheet();
    } else {
      renderSourceSheet();
    }
  }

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
      const err = new Error("API returned invalid JSON");
      err.isApiUnavailable = true;
      throw err;
    }
    return data;
  }

  async function fetchStaticJson(url) {
    const res = await fetch(url, { cache: "no-store" });
    if (!res.ok) {
      throw new Error(`HTTP ${res.status}`);
    }
    return res.json();
  }

  async function loadReport(publishDate = null) {
    const reqId = ++activeReqId;
    state.loading = true;
    state.selectedRowKey = null;

    if (publishDate) {
      state.selectedDate = publishDate;
      renderDatePills();
    }

    els.resultCount.textContent = "—";
    els.sheetViewport.innerHTML = `<div class="status-box">正在連線港交所官方伺服器產生當日中文回購 Excel…</div>`;

    try {
      let data = null;
      if (!state.staticMode) {
        try {
          const qs = publishDate ? `?date=${encodeURIComponent(publishDate)}` : "";
          data = await fetchApiJson(`./api/report${qs}`);
        } catch (err) {
          if (err && err.isApiJsonError) {
            throw err;
          }
          state.staticMode = true;
        }
      }

      if (reqId !== activeReqId) return;

      if (!data) {
        if (!state.dates.length) {
          const meta = await fetchStaticJson("./data/dates.json");
          if (reqId !== activeReqId) return;
          state.dates = meta.dates || [];
          renderDatePills();
        }
        const targetDate = publishDate || state.dates[0];
        if (!targetDate) {
          throw new Error("目前尚未同步任何港交所主板回購報告。");
        }
        try {
          data = await fetchStaticJson(
            `./data/reports/${encodeURIComponent(targetDate)}.json`
          );
        } catch (_) {
          throw new Error(
            `登載日 ${targetDate} 並無港交所主板回購報告（可能為週末、公眾假期或尚未公佈）。`
          );
        }
      }

      if (reqId !== activeReqId) return;

      state.report = data;
      state.selectedDate = data.publish_date;
      if (!state.dates.includes(data.publish_date)) {
        state.dates = [data.publish_date, ...state.dates].sort().reverse();
      }
      renderDatePills();
      renderDateMeta();
      renderSheet();
      els.sheetViewport.scrollTop = 0;
      els.sheetViewport.scrollLeft = 0;
    } catch (err) {
      if (reqId !== activeReqId) return;
      state.report = null;
      els.sheetViewport.innerHTML = `<div class="status-box">${escapeHtml(err.message)}</div>`;
      showToast(err.message);
    } finally {
      if (reqId === activeReqId) {
        state.loading = false;
      }
    }
  }

  // Event bindings
  els.datePills.addEventListener("click", (e) => {
    const btn = e.target.closest(".date-pill");
    if (!btn) return;
    const d = btn.dataset.date;
    if (d && (d !== state.selectedDate || !state.report)) {
      loadReport(d);
    }
  });

  els.customDate.addEventListener("change", () => {
    if (els.customDate.value) {
      loadReport(els.customDate.value);
    }
  });

  els.sheetTabs.addEventListener("click", (e) => {
    const tabBtn = e.target.closest(".sheet-tab");
    if (!tabBtn) return;
    const nextSheet = tabBtn.dataset.sheet;
    if (!nextSheet || nextSheet === state.sheet) return;
    state.sheet = nextSheet;
    state.selectedRowKey = null;
    renderSheet();
    els.sheetViewport.scrollTop = 0;
    els.sheetViewport.scrollLeft = 0;
  });

  els.searchInput.addEventListener("input", () => {
    state.query = els.searchInput.value;
    els.searchClear.classList.toggle("visible", state.query.length > 0);
    renderSheet();
  });

  els.searchClear.addEventListener("click", () => {
    els.searchInput.value = "";
    state.query = "";
    els.searchClear.classList.remove("visible");
    renderSheet();
  });

  els.btnFreeze.addEventListener("click", () => {
    state.freezeUserToggled = true;
    state.freezeLeft = !state.freezeLeft;
    updateFreezeButton();
    const table = els.sheetViewport.querySelector(".excel-table.analysis-table");
    if (table) {
      table.classList.toggle("freeze-left", state.freezeLeft);
    }
  });

  desktopMq.addEventListener("change", (e) => {
    if (!state.freezeUserToggled) {
      state.freezeLeft = e.matches;
      updateFreezeButton();
      const table = els.sheetViewport.querySelector(".excel-table.analysis-table");
      if (table) {
        table.classList.toggle("freeze-left", state.freezeLeft);
      }
    }
  });

  // Full-row highlight on tap/click without opening modals
  els.sheetViewport.addEventListener("click", (e) => {
    if (e.target.closest("a")) return;
    const tr = e.target.closest("tbody tr");
    if (!tr || tr.classList.contains("raw-note-row")) return;
    const rowKey = tr.dataset.rowKey;
    if (!rowKey) return;

    const prevSelected = els.sheetViewport.querySelector("tbody tr.is-selected");
    if (state.selectedRowKey === rowKey) {
      state.selectedRowKey = null;
      tr.classList.remove("is-selected");
      return;
    }
    if (prevSelected) prevSelected.classList.remove("is-selected");
    state.selectedRowKey = rowKey;
    tr.classList.add("is-selected");
  });

  els.btnRefresh.addEventListener("click", async () => {
    showToast("正在重新抓取港交所資料…");
    if (state.staticMode) {
      try {
        const meta = await fetchStaticJson("./data/dates.json");
        state.dates = meta.dates || [];
        renderDatePills();
      } catch (_) {}
    }
    loadReport(state.selectedDate);
  });

  els.btnTheme.addEventListener("click", () => {
    const root = document.documentElement;
    const current = root.getAttribute("data-theme");
    const isDark =
      current === "dark" ||
      (!current && window.matchMedia("(prefers-color-scheme: dark)").matches);
    root.setAttribute("data-theme", isDark ? "light" : "dark");
    showToast(isDark ? "已切換為淺色外觀" : "已切換為深色外觀");
  });

  // Register Service Worker with relative path for subpath hosting
  if ("serviceWorker" in navigator) {
    navigator.serviceWorker.register("./sw.js").catch(() => {});
  }

  // Initial load: align active tab, fetch recent dates & latest report in parallel
  async function init() {
    updateTabUI();
    updateFreezeButton();

    const datesPromise = (async () => {
      try {
        let fetchedDates = [];
        if (!state.staticMode) {
          try {
            const d = await fetchApiJson("./api/dates?limit=15");
            fetchedDates = d.dates || [];
          } catch (err) {
            if (!err?.isApiJsonError) {
              state.staticMode = true;
            }
          }
        }
        if (state.staticMode) {
          const meta = await fetchStaticJson("./data/dates.json");
          fetchedDates = meta.dates || [];
        }
        if (state.selectedDate && !fetchedDates.includes(state.selectedDate)) {
          state.dates = [state.selectedDate, ...fetchedDates].sort().reverse();
        } else {
          state.dates = fetchedDates;
        }
        renderDatePills();
      } catch (_) {}
    })();

    await Promise.all([datesPromise, loadReport(null)]);
  }

  init();
})();
