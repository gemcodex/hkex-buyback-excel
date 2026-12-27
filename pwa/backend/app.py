"""FastAPI server for the HKEX Share Buyback Monitor iPhone PWA."""

from __future__ import annotations

import asyncio
from contextlib import asynccontextmanager
import hashlib
import hmac
import html
import json
import logging
import os
import re
import sys
import time
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple
from urllib.parse import parse_qs, quote

from fastapi import FastAPI, HTTPException, Query, Request
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse, Response
from fastapi.staticfiles import StaticFiles

import buyback_engine as eng
import history_collector as hc

logger = logging.getLogger(__name__)

PUBLIC_DIR = Path(__file__).resolve().parents[1] / "public"
DB_DIR = PUBLIC_DIR / "data" / "db"
FIN_DIR = DB_DIR / "financials"
SCRIPTS_DIR = Path(__file__).resolve().parents[2] / "scripts"

ISO_DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")

# TTL + mtime cache for static DB JSON files
_JSON_CACHE: Dict[str, Tuple[float, float, Any]] = {}
_LEDGER_CACHE: Dict[str, Any] = {"sig": None, "ts": 0.0, "columns": hc.LEDGER_COLUMNS, "rows": []}
DB_CACHE_TTL = 300.0


def _load_db_json(path: Path) -> Any:
    if not path.exists():
        raise FileNotFoundError(f"Database file not found: {path.name}")
    key = str(path)
    now = time.time()
    mtime = path.stat().st_mtime
    hit = _JSON_CACHE.get(key)
    if hit and hit[0] == mtime and (now - hit[1]) < DB_CACHE_TTL:
        return hit[2]
    data = json.loads(path.read_text(encoding="utf-8"))
    _JSON_CACHE[key] = (mtime, now, data)
    return data


def _load_all_ledger_rows() -> Tuple[List[str], List[List[Any]]]:
    shard_paths = sorted(DB_DIR.glob("ledger_*.json"))
    if not shard_paths:
        raise FileNotFoundError("No ledger_YYYY.json shards found in database directory.")
    sig = tuple((str(p), p.stat().st_mtime) for p in shard_paths)
    now = time.time()
    if _LEDGER_CACHE["sig"] == sig and (now - float(_LEDGER_CACHE["ts"])) < DB_CACHE_TTL:
        return _LEDGER_CACHE["columns"], _LEDGER_CACHE["rows"]

    columns = list(hc.LEDGER_COLUMNS)
    rows: List[List[Any]] = []
    for p in shard_paths:
        payload = json.loads(p.read_text(encoding="utf-8"))
        if isinstance(payload, dict):
            if payload.get("columns"):
                columns = list(payload["columns"])
            shard_rows = payload.get("rows") or []
            if isinstance(shard_rows, list):
                rows.extend(shard_rows)
    _LEDGER_CACHE["sig"] = sig
    _LEDGER_CACHE["ts"] = now
    _LEDGER_CACHE["columns"] = columns
    _LEDGER_CACHE["rows"] = rows
    return columns, rows


def _normalize_code(raw: str) -> str:
    s = str(raw or "").strip().upper()
    if s.endswith(".HK"):
        s = s[:-3]
    if s.isdigit() and len(s) <= 5:
        return s.zfill(5)
    return s


def _load_companies_list() -> List[Dict[str, Any]]:
    data = _load_db_json(DB_DIR / "companies.json")
    if isinstance(data, list):
        return data
    return []


def _load_financial_entry(code5: str) -> Optional[Dict[str, Any]]:
    bucket = code5[-1] if code5 and code5[-1].isdigit() else "0"
    shard_path = FIN_DIR / f"fin_{bucket}.json"
    if not shard_path.exists():
        return None
    shard = _load_db_json(shard_path)
    if isinstance(shard, dict):
        return shard.get(code5)
    return None


def _run_background_sync_once() -> None:
    """Refresh static DB incrementally when running standalone outside Vercel."""
    if str(SCRIPTS_DIR) not in sys.path:
        sys.path.insert(0, str(SCRIPTS_DIR))
    import sync_static_data  # noqa: E402

    sync_static_data.main(full=False, no_docs_mirror=True, limit_reports=15, max_age_days=7.0)


def _should_auto_sync() -> bool:
    manifest_path = DB_DIR / "manifest.json"
    if not manifest_path.exists():
        return True
    try:
        manifest = _load_db_json(manifest_path)
        updated_str = str(manifest.get("updated_at_hkt") or "")
        today_str = eng.hkt_today().isoformat()
        now_hkt = eng.datetime.now(eng.HKT)
        if now_hkt.weekday() >= 5:
            return False
        # Sync after 08:30 HKT if not updated today, or after 18:15 HKT if last sync was morning
        if not updated_str.startswith(today_str):
            return now_hkt.hour >= 9 or (now_hkt.hour == 8 and now_hkt.minute >= 35)
        if now_hkt.hour >= 18 and len(updated_str) >= 13:
            last_hour = int(updated_str[11:13])
            return last_hour < 18
        return False
    except Exception:
        return False


async def _background_updater_loop() -> None:
    # Delay initial check so server startup and health checks stay instantaneous
    await asyncio.sleep(60)
    while True:
        try:
            if _should_auto_sync():
                logger.info("Background auto-sync starting...")
                await asyncio.to_thread(_run_background_sync_once)
                _JSON_CACHE.clear()
                _LEDGER_CACHE["sig"] = None
                logger.info("Background auto-sync completed.")
        except asyncio.CancelledError:
            raise
        except Exception as exc:
            logger.warning("Background auto-sync skipped due to error: %s", exc)
        await asyncio.sleep(1800)


@asynccontextmanager
async def lifespan(_app: FastAPI):
    task: Optional[asyncio.Task[None]] = None
    if not os.environ.get("VERCEL") and os.environ.get("DISABLE_AUTO_SYNC") != "1":
        task = asyncio.create_task(_background_updater_loop())
    try:
        yield
    finally:
        if task is not None:
            task.cancel()
            try:
                await task
            except asyncio.CancelledError:
                pass


app = FastAPI(title="港股回購監察 API", version="2.0.0", lifespan=lifespan)

app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_methods=["GET"],
    allow_headers=["*"],
)

COOKIE_NAME = "gemcodex_auth"
TOKEN_CONTEXT = b"gemcodex-private-v1"
COOKIE_MAX_AGE = 31536000


def _sha256_bytes(val: str) -> bytes:
    return hashlib.sha256(val.encode("utf-8")).digest()


def _safe_equal(a: str, b: str) -> bool:
    return hmac.compare_digest(_sha256_bytes(a), _sha256_bytes(b))


def _compute_token(password: str) -> str:
    return hmac.new(password.encode("utf-8"), TOKEN_CONTEXT, hashlib.sha256).hexdigest()


def _sanitize_next(raw: Optional[str]) -> str:
    if not raw or not isinstance(raw, str):
        return "/"
    if not raw.startswith("/") or raw.startswith("//") or raw.startswith("/\\") or raw.startswith("/__auth"):
        return "/"
    return raw


def _is_https(request: Request) -> bool:
    return (
        request.url.scheme == "https"
        or request.headers.get("x-forwarded-proto", "").lower() == "https"
    )


def _render_shell(title: str, body: str) -> str:
    return f"""<!DOCTYPE html>
<html lang="zh-Hant-HK">
<head>
  <meta charset="UTF-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1.0, viewport-fit=cover" />
  <title>{html.escape(title)}</title>
  <meta name="apple-mobile-web-app-capable" content="yes" />
  <meta name="apple-mobile-web-app-status-bar-style" content="black-translucent" />
  <meta name="apple-mobile-web-app-title" content="港股回購" />
  <meta name="theme-color" content="#1F4E78" />
  <meta name="robots" content="noindex, nofollow" />
  <link rel="manifest" href="/manifest.json" />
  <link rel="apple-touch-icon" href="/icon.svg" />
  <link rel="icon" type="image/svg+xml" href="/icon.svg" />
  <style>
    :root {{ color-scheme: dark; }}
    * {{ box-sizing: border-box; }}
    body {{
      margin: 0;
      min-height: 100dvh;
      display: flex;
      align-items: center;
      justify-content: center;
      padding: max(20px, env(safe-area-inset-top)) 20px max(24px, env(safe-area-inset-bottom));
      background: radial-gradient(circle at top, #1F4E78 0%, #0A1929 68%);
      color: #f1f5f9;
      font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang HK", "Noto Sans TC", sans-serif;
    }}
    .card {{
      width: 100%;
      max-width: 400px;
      background: rgba(14, 34, 58, 0.94);
      border: 1px solid rgba(148, 163, 184, 0.24);
      border-radius: 20px;
      padding: 28px 24px;
      box-shadow: 0 24px 48px rgba(0, 0, 0, 0.45);
    }}
    .badge {{
      display: inline-block;
      padding: 4px 10px;
      border-radius: 999px;
      background: rgba(246, 211, 101, 0.16);
      color: #F6D365;
      font-size: 12px;
      font-weight: 600;
      margin-bottom: 12px;
    }}
    h1 {{ margin: 0 0 8px; font-size: 22px; line-height: 1.3; }}
    p {{ margin: 0 0 18px; font-size: 14px; line-height: 1.55; color: #cbd5e1; }}
    .err {{
      margin: 0 0 14px;
      padding: 10px 12px;
      border-radius: 10px;
      background: rgba(239, 68, 68, 0.18);
      border: 1px solid rgba(248, 113, 113, 0.45);
      color: #fecaca;
      font-size: 13.5px;
    }}
    label {{ display: block; margin-bottom: 6px; font-size: 13px; color: #94a3b8; }}
    input[type="password"], input[type="url"] {{
      width: 100%;
      padding: 13px 14px;
      border-radius: 12px;
      border: 1px solid rgba(148, 163, 184, 0.35);
      background: #091524;
      color: #ffffff;
      font-size: 16px;
      outline: none;
      margin-bottom: 16px;
    }}
    input[type="password"]:focus, input[type="url"]:focus {{
      border-color: #F6D365;
      box-shadow: 0 0 0 3px rgba(246, 211, 101, 0.2);
    }}
    button, .btn-secondary {{
      width: 100%;
      display: inline-block;
      text-align: center;
      text-decoration: none;
      padding: 13px 16px;
      border: 0;
      border-radius: 12px;
      font-size: 15.5px;
      font-weight: 600;
      cursor: pointer;
    }}
    button {{ background: linear-gradient(135deg, #1F4E78, #2563eb); color: #ffffff; }}
    .btn-secondary {{
      margin-top: 10px;
      background: rgba(148, 163, 184, 0.15);
      color: #e2e8f0;
      border: 1px solid rgba(148, 163, 184, 0.25);
      font-size: 14px;
    }}
    code {{ padding: 2px 6px; border-radius: 6px; background: rgba(148, 163, 184, 0.18); font-size: 13px; }}
  </style>
</head>
<body>
  <main class="card">{body}</main>
</body>
</html>"""


def _render_login_html(next_path: str, error_msg: str = "") -> str:
    safe_next = _sanitize_next(next_path)
    err_html = f'<div class="err">{html.escape(error_msg)}</div>' if error_msg else ""
    return _render_shell(
        "私人驗證｜港股回購監察",
        f"""
        <span class="badge">Private Access</span>
        <h1>港股回購監察</h1>
        <p>此監察 App 已設為私人瀏覽。請輸入你的存取密碼以於此裝置解鎖。</p>
        {err_html}
        <form method="post" action="/__auth/login">
          <input type="hidden" name="next" value="{html.escape(safe_next, quote=True)}" />
          <label for="access-pw">私人存取密碼</label>
          <input id="access-pw" type="password" name="password" autocomplete="current-password" placeholder="輸入私人存取密碼" required autofocus />
          <button type="submit">解鎖進入（記住此 iPhone 一年）</button>
        </form>
        """,
    )


def _render_missing_env_html() -> str:
    return _render_shell(
        "尚未設定存取密碼｜港股回購監察",
        """
        <span class="badge">503 未完成設定</span>
        <h1>尚未設定私人存取密碼</h1>
        <p>為確保回購數據與即時估值不會對外公開，系統於設定密碼前已自動鎖定存取。</p>
        <p>請於 Vercel 專案 <strong>Settings → Environment Variables</strong> 新增 <code>ACCESS_PASSWORD</code>，設定你自訂的密碼後按 <strong>Redeploy</strong> 即可啟用。</p>
        """,
    )


def _render_models_linker_html() -> str:
    return _render_shell(
        "設定股票研究模型總控台連結",
        """
        <span class="badge">App 互通設定</span>
        <h1>連結私人「股票研究模型總控台」</h1>
        <p>貼上你部署好的私人 <code>stock-research-models</code> Vercel 網址，之後點擊「模型庫 ↗」便會自動跳轉。</p>
        <form id="linker-form">
          <label for="models-url">股票研究模型總控台 Vercel 網址</label>
          <input id="models-url" type="url" placeholder="https://your-models-app.vercel.app" required />
          <button type="submit">儲存並開啟股票研究模型</button>
        </form>
        <a class="btn-secondary" href="/">返回港股回購監察</a>
        <script>
          (function () {
            var KEY = "gemcodex_models_url";
            var params = new URLSearchParams(window.location.search);
            var edit = params.get("edit") === "1";
            var saved = "";
            try { saved = localStorage.getItem(KEY) || ""; } catch (e) {}
            var input = document.getElementById("models-url");
            if (saved) input.value = saved;
            if (!edit && saved && /^https?:\\/\\//i.test(saved)) {
              window.location.replace(saved);
              return;
            }
            document.getElementById("linker-form").addEventListener("submit", function (ev) {
              ev.preventDefault();
              var val = (input.value || "").trim();
              if (!/^https?:\\/\\//i.test(val)) {
                alert("請輸入以 https:// 開頭的完整網址");
                return;
              }
              try { localStorage.setItem(KEY, val); } catch (e) {}
              window.location.href = val;
            });
          })();
        </script>
        """,
    )


def _handle_go_models() -> Response:
    configured = os.environ.get("MODELS_APP_URL", "").strip()
    if configured and configured.lower().startswith(("http://", "https://")):
        return Response(
            status_code=302,
            headers={"Location": configured, "Cache-Control": "private, no-store"},
        )
    return HTMLResponse(
        content=_render_models_linker_html(),
        status_code=200,
        headers={"Cache-Control": "private, no-store"},
    )


@app.middleware("http")
async def private_access_middleware(request: Request, call_next):
    path = request.url.path
    if path in ("/manifest.json", "/icon.svg"):
        return await call_next(request)

    is_https = _is_https(request)

    if path == "/__auth/logout":
        resp = Response(
            status_code=303,
            headers={"Location": "/", "Cache-Control": "private, no-store"},
        )
        resp.set_cookie(
            key=COOKIE_NAME,
            value="",
            max_age=0,
            path="/",
            httponly=True,
            samesite="lax",
            secure=is_https,
        )
        return resp

    access_pw = os.environ.get("ACCESS_PASSWORD", "")
    if not access_pw:
        if os.environ.get("VERCEL"):
            return HTMLResponse(
                content=_render_missing_env_html(),
                status_code=503,
                headers={"Cache-Control": "private, no-store"},
            )
        if path == "/go/models":
            return _handle_go_models()
        return await call_next(request)

    expected_token = _compute_token(access_pw)

    if path == "/__auth/login":
        if request.method != "POST":
            return Response(
                status_code=303,
                headers={"Location": "/", "Cache-Control": "private, no-store"},
            )
        raw_body = (await request.body()).decode("utf-8", errors="replace")
        form = parse_qs(raw_body, keep_blank_values=True)
        submitted = (form.get("password") or [""])[0]
        safe_next = _sanitize_next((form.get("next") or ["/"])[0])
        if _safe_equal(submitted, access_pw):
            resp = Response(
                status_code=303,
                headers={"Location": safe_next, "Cache-Control": "private, no-store"},
            )
            resp.set_cookie(
                key=COOKIE_NAME,
                value=expected_token,
                max_age=COOKIE_MAX_AGE,
                path="/",
                httponly=True,
                samesite="lax",
                secure=is_https,
            )
            return resp
        return HTMLResponse(
            content=_render_login_html(safe_next, "密碼不正確，請重新輸入。"),
            status_code=401,
            headers={"Cache-Control": "private, no-store"},
        )

    cookie_val = request.cookies.get(COOKIE_NAME, "")
    if cookie_val and _safe_equal(cookie_val, expected_token):
        if path == "/go/models":
            return _handle_go_models()
        resp = await call_next(request)
        resp.headers["Cache-Control"] = "private, no-store"
        return resp

    if path.startswith("/api/") or path.endswith(".json"):
        return JSONResponse(
            content={"detail": "Unauthorized"},
            status_code=401,
            headers={"Cache-Control": "private, no-store"},
        )

    next_target = path + (f"?{request.url.query}" if request.url.query else "")
    return HTMLResponse(
        content=_render_login_html(next_target),
        status_code=401,
        headers={"Cache-Control": "private, no-store"},
    )


# Short TTL report cache so repeated tabs/downloads don't re-hit HKEXnews unnecessarily
_REPORT_CACHE: Dict[str, Tuple[float, eng.BuybackReportResult]] = {}
REPORT_CACHE_TTL = 600


def _get_cached_report(publish_date: Optional[str]) -> eng.BuybackReportResult:
    key = publish_date or "__latest__"
    now = time.time()
    hit = _REPORT_CACHE.get(key)
    if hit and (now - hit[0]) < REPORT_CACHE_TTL:
        return hit[1]
    report = eng.fetch_and_analyze_report(publish_date)
    _REPORT_CACHE[report.publish_date] = (now, report)
    if not publish_date:
        _REPORT_CACHE["__latest__"] = (now, report)
    return report


# ---------------------------------------------------------------------------
# v1 Endpoints (preserved unchanged)
# ---------------------------------------------------------------------------

@app.get("/api/health")
def health() -> Dict[str, str]:
    return {"status": "ok", "hkt_today": eng.hkt_today().isoformat()}


@app.get("/api/dates")
def get_available_dates(limit: int = Query(default=12, ge=1, le=25)) -> JSONResponse:
    dates = eng.find_available_publish_dates(limit=limit)
    return JSONResponse({"dates": dates, "hkt_today": eng.hkt_today().isoformat()})


@app.get("/api/report")
def get_report(date: Optional[str] = Query(default=None)) -> JSONResponse:
    try:
        report = _get_cached_report(date)
        return JSONResponse(report.to_api_dict())
    except FileNotFoundError as exc:
        raise HTTPException(status_code=404, detail=str(exc)) from exc
    except Exception as exc:
        raise HTTPException(status_code=502, detail=str(exc)) from exc


@app.get("/api/export/xlsx")
def export_xlsx(
    date: Optional[str] = Query(default=None),
    price_decimals: int = Query(default=2, ge=2, le=4),
) -> Response:
    try:
        report = _get_cached_report(date)
        xlsx_bytes = eng.export_analysis_xlsx(report, price_decimals=price_decimals)
        encoded = quote(report.xlsx_filename)
        return Response(
            content=xlsx_bytes,
            media_type="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
            headers={
                "Content-Disposition": f"attachment; filename=\"HKEX_Buyback_{report.publish_date}.xlsx\"; filename*=UTF-8''{encoded}",
                "Cache-Control": "private, no-store",
            },
        )
    except FileNotFoundError as exc:
        raise HTTPException(status_code=404, detail=str(exc)) from exc
    except Exception as exc:
        raise HTTPException(status_code=502, detail=str(exc)) from exc


@app.get("/api/export/xls")
def export_raw_xls(date: Optional[str] = Query(default=None)) -> Response:
    try:
        report = _get_cached_report(date)
        encoded = quote(report.xls_filename)
        return Response(
            content=report.raw_bytes,
            media_type="application/vnd.ms-excel",
            headers={
                "Content-Disposition": f"attachment; filename=\"SRRPT{report.publish_date.replace('-', '')}.xls\"; filename*=UTF-8''{encoded}",
                "Cache-Control": "private, no-store",
            },
        )
    except FileNotFoundError as exc:
        raise HTTPException(status_code=404, detail=str(exc)) from exc
    except Exception as exc:
        raise HTTPException(status_code=502, detail=str(exc)) from exc


# ---------------------------------------------------------------------------
# v2 Endpoints (2024-2026 DB, Screener, Diff, Company 360 & 3Y Financials)
# ---------------------------------------------------------------------------

PERIOD_FIELD_MAP: Dict[str, str] = {
    "latest": "buyback_latest_hkd",
    "7d": "buyback_7d_hkd",
    "30d": "buyback_30d_hkd",
    "90d": "buyback_90d_hkd",
    "ytd": "buyback_ytd_hkd",
    "ttm": "buyback_ttm_hkd",
    "2024": "buyback_2024_hkd",
    "2025": "buyback_2025_hkd",
    "2026": "buyback_2026_hkd",
    "all": "buyback_all_hkd",
}


@app.get("/api/v2/manifest")
def get_v2_manifest() -> JSONResponse:
    try:
        return JSONResponse(_load_db_json(DB_DIR / "manifest.json"))
    except FileNotFoundError as exc:
        raise HTTPException(status_code=404, detail=str(exc)) from exc


@app.get("/api/v2/companies")
def get_v2_companies() -> JSONResponse:
    try:
        return JSONResponse(_load_companies_list())
    except FileNotFoundError as exc:
        raise HTTPException(status_code=404, detail=str(exc)) from exc


@app.get("/api/v2/screener")
def get_v2_screener(
    q: Optional[str] = Query(default=None),
    period: str = Query(default="ttm"),
    min_amount: Optional[float] = Query(default=None),
    min_buyback_yield: Optional[float] = Query(default=None),
    min_shareholder_yield: Optional[float] = Query(default=None),
    min_div_yield: Optional[float] = Query(default=None),
    min_streak: Optional[int] = Query(default=None),
    below_vwap: bool = Query(default=False),
    cancel_only: bool = Query(default=False),
    diff_status: Optional[str] = Query(default=None),
    max_pe: Optional[float] = Query(default=None),
    max_pb: Optional[float] = Query(default=None),
    min_roe: Optional[float] = Query(default=None),
    positive_fcf: bool = Query(default=False),
    net_cash: bool = Query(default=False),
    sort: str = Query(default="alpha_score"),
    limit: int = Query(default=200, ge=1, le=2000),
) -> JSONResponse:
    try:
        companies = _load_companies_list()
    except FileNotFoundError as exc:
        raise HTTPException(status_code=404, detail=str(exc)) from exc

    norm_period = period.strip().lower()
    amt_field = PERIOD_FIELD_MAP.get(norm_period, "buyback_ttm_hkd")
    q_norm = q.strip().lower() if q and q.strip() else ""
    q_digits = q_norm.lstrip("0") if q_norm.isdigit() else ""
    allowed_statuses = (
        {s.strip().lower() for s in diff_status.split(",") if s.strip()}
        if diff_status
        else set()
    )

    filtered: List[Dict[str, Any]] = []
    for c in companies:
        if q_norm:
            code = str(c.get("code") or "").lower()
            name_zh = str(c.get("name_zh") or "").lower()
            company_en = str(c.get("company_en") or "").lower()
            matched = (
                q_norm in code
                or q_norm in name_zh
                or q_norm in company_en
                or (q_digits and q_digits in code.lstrip("0"))
            )
            if not matched:
                continue

        amt = float(c.get(amt_field) or 0.0)
        if min_amount is not None and amt < min_amount:
            continue

        by = c.get("buyback_yield_ttm_pct")
        if min_buyback_yield is not None and (by is None or float(by) < min_buyback_yield):
            continue

        sy = c.get("shareholder_yield_pct")
        if min_shareholder_yield is not None and (sy is None or float(sy) < min_shareholder_yield):
            continue

        dy = c.get("dividend_yield_pct")
        if min_div_yield is not None and (dy is None or float(dy) < min_div_yield):
            continue

        if min_streak is not None and int(c.get("streak_days") or 0) < min_streak:
            continue

        if below_vwap:
            dv = c.get("price_vs_vwap_90d_pct")
            if dv is None:
                dv = c.get("price_vs_vwap_all_pct")
            if dv is None or float(dv) >= 0:
                continue

        if cancel_only:
            cp = c.get("cancel_purity_pct")
            if cp is None or float(cp) < 99.99:
                continue

        if allowed_statuses:
            if str(c.get("diff_status") or "").lower() not in allowed_statuses:
                continue

        if max_pe is not None:
            pe = c.get("pe_ttm")
            if pe is None or float(pe) <= 0 or float(pe) > max_pe:
                continue

        if max_pb is not None:
            pb = c.get("pb")
            if pb is None or float(pb) <= 0 or float(pb) > max_pb:
                continue

        if min_roe is not None:
            roe = c.get("roe")
            if roe is None or float(roe) < min_roe:
                continue

        if positive_fcf:
            fcf = c.get("fcf_latest_hkd")
            if fcf is None or float(fcf) <= 0:
                continue

        if net_cash:
            nc = c.get("net_cash_hkd")
            if nc is None or float(nc) <= 0:
                continue

        filtered.append(c)

    sort_key = sort.strip().lower()

    def _desc(field: str):
        return lambda x: (x.get(field) is None, -(float(x[field]) if x.get(field) is not None else 0.0), str(x.get("code") or ""))

    def _asc_pos(field: str):
        return lambda x: (
            x.get(field) is None or float(x[field]) <= 0,
            float(x[field]) if (x.get(field) is not None and float(x[field]) > 0) else 1e18,
            str(x.get("code") or ""),
        )

    def _asc_nullable(field: str):
        return lambda x: (x.get(field) is None, float(x[field]) if x.get(field) is not None else 1e18, str(x.get("code") or ""))

    sort_fns = {
        "alpha_score": _desc("alpha_score"),
        "amount": _desc(amt_field),
        "buyback_yield": _desc("buyback_yield_ttm_pct"),
        "shareholder_yield": _desc("shareholder_yield_pct"),
        "vwap_discount": _asc_nullable("price_vs_vwap_90d_pct"),
        "streak": _desc("streak_days"),
        "mandate_pct": _desc("mandate_pct"),
        "pe": _asc_pos("pe_ttm"),
        "pb": _asc_pos("pb"),
        "roe": _desc("roe"),
    }
    filtered.sort(key=sort_fns.get(sort_key, sort_fns["alpha_score"]))

    return JSONResponse({
        "total": len(filtered),
        "period": norm_period,
        "sort": sort_key,
        "items": filtered[:limit],
    })


@app.get("/api/v2/diff")
def get_v2_diff(
    mode: str = Query(default="t_vs_t1"),
    date_a: Optional[str] = Query(default=None),
    date_b: Optional[str] = Query(default=None),
) -> JSONResponse:
    norm_mode = mode.strip().lower()
    try:
        if norm_mode == "custom" or (date_a and date_b):
            if not date_a or not date_b:
                raise HTTPException(
                    status_code=400,
                    detail="Both date_a and date_b (YYYY-MM-DD) are required for custom diff mode.",
                )
            if not ISO_DATE_RE.match(date_a) or not ISO_DATE_RE.match(date_b):
                raise HTTPException(
                    status_code=400,
                    detail="date_a and date_b must use YYYY-MM-DD format.",
                )
            manifest = _load_db_json(DB_DIR / "manifest.json")
            companies = _load_companies_list()
            company_map = {str(c.get("code") or "").zfill(5): c for c in companies}
            _cols, rows = _load_all_ledger_rows()
            diff_res = hc.compute_trading_day_diff(
                rows=rows,
                trading_dates=manifest.get("trading_dates") or [],
                company_stats=company_map,
                mode="custom",
                date_a=date_a,
                date_b=date_b,
            )
            return JSONResponse(diff_res)

        diff_latest = _load_db_json(DB_DIR / "diff_latest.json")
        if norm_mode not in diff_latest:
            raise HTTPException(
                status_code=400,
                detail=f"Invalid diff mode '{mode}'. Choose t_vs_t1, 5d_vs_prev5d, 20d_vs_prev20d, or custom.",
            )
        return JSONResponse(diff_latest[norm_mode])
    except FileNotFoundError as exc:
        raise HTTPException(status_code=404, detail=str(exc)) from exc


@app.get("/api/v2/financials/{code}")
def get_v2_financials(code: str) -> JSONResponse:
    code5 = _normalize_code(code)
    entry = _load_financial_entry(code5)
    if entry is None:
        raise HTTPException(status_code=404, detail=f"No financial data found for {code5}.")
    return JSONResponse(entry)


@app.get("/api/v2/company/{code}")
def get_v2_company(code: str) -> JSONResponse:
    code5 = _normalize_code(code)
    company: Optional[Dict[str, Any]] = None
    try:
        for c in _load_companies_list():
            if str(c.get("code") or "").zfill(5) == code5:
                company = c
                break
    except FileNotFoundError as exc:
        raise HTTPException(status_code=404, detail=str(exc)) from exc

    financials = _load_financial_entry(code5)
    if company is None and financials is None:
        raise HTTPException(status_code=404, detail=f"Company {code5} not found.")

    transactions: List[List[Any]] = []
    columns = list(hc.LEDGER_COLUMNS)
    try:
        columns, all_rows = _load_all_ledger_rows()
        transactions = [r for r in all_rows if str(r[hc.IDX_CODE]) == code5]
        transactions.sort(key=lambda r: (str(r[hc.IDX_TD]), str(r[hc.IDX_PD])), reverse=True)
    except FileNotFoundError:
        pass

    return JSONResponse({
        "code": code5,
        "company": company,
        "financials": financials,
        "ledger_columns": columns,
        "transactions": transactions,
    })


if PUBLIC_DIR.exists():
    @app.get("/")
    def index_page() -> FileResponse:
        return FileResponse(PUBLIC_DIR / "index.html")

    app.mount("/", StaticFiles(directory=str(PUBLIC_DIR), html=True), name="public")


if __name__ == "__main__":
    import uvicorn

    port = int(os.environ.get("PORT", "8787"))
    uvicorn.run("app:app", host="0.0.0.0", port=port, reload=False)
