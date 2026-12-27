"""
HKEX Main Board Historical Share Repurchase Collector & Analytics Builder.

Collects all official HKEXnews Main Board daily buyback reports (SRRPT*.xls)
from 2024-01-02 through HKT today, handles both pre- and post-2024-06-11
schemas via buyback_engine.parse_official_xls, deduplicates delayed
re-publications while preserving multi-tranche same-day rows, emits compact
annual ledger shards (ledger_{YYYY}.json), and computes per-company stats,
market series, and multi-window trading-day diffs.
"""

from __future__ import annotations

import argparse
import bisect
import json
import re
import sys
import time
from collections import Counter, defaultdict
from concurrent.futures import ThreadPoolExecutor, as_completed
from datetime import date, timedelta
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence, Set, Tuple
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen

# Ensure sibling buyback_engine is importable when invoked as a script or module
_BACKEND_DIR = Path(__file__).resolve().parent
if str(_BACKEND_DIR) not in sys.path:
    sys.path.insert(0, str(_BACKEND_DIR))

import buyback_engine as eng  # noqa: E402

START_PUBLISH_DATE = date(2024, 1, 2)
MIN_TRADING_DATE = "2024-01-01"

TMP_XLS_CACHE_DIR = Path("/tmp/hkex_raw_xls_cache")
MISSING_DATES_CACHE_FILE = TMP_XLS_CACHE_DIR / "_missing_dates.json"
LOCAL_XLS_DIR = Path(__file__).resolve().parents[1] / "public" / "data" / "xls"

OLE2_MAGIC = b"\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1"

_METHOD_NOTE_RE = re.compile(r"\s*\([^)]*note[^)]*\)\s*", re.IGNORECASE)
_UK_VENUE_TOKENS = ("turquoise", "london stock exchange", "aquis", "cboe europe")

DEFAULT_FX_TO_HKD: Dict[str, float] = {
    "HKD": 1.0,
    "RMB": 1.08,
    "CNY": 1.08,
    "USD": 7.78,
    "GBP": 9.85,
    "EUR": 8.25,
    "MYR": 1.75,
}

LEDGER_COLUMNS: List[str] = [
    "td",
    "pd",
    "code",
    "shares",
    "agg",
    "high",
    "low",
    "curr",
    "amt_hkd",
    "cancel",
    "treasury",
    "cum_sh",
    "cum_pct",
    "method",
    "late",
]

# Column indices in each compact ledger row
IDX_TD = 0
IDX_PD = 1
IDX_CODE = 2
IDX_SHARES = 3
IDX_AGG = 4
IDX_HIGH = 5
IDX_LOW = 6
IDX_CURR = 7
IDX_AMT_HKD = 8
IDX_CANCEL = 9
IDX_TREASURY = 10
IDX_CUM_SH = 11
IDX_CUM_PCT = 12
IDX_METHOD = 13
IDX_LATE = 14


def _normalize_fx(fx_to_hkd: Optional[Dict[str, float]]) -> Dict[str, float]:
    eff = dict(DEFAULT_FX_TO_HKD)
    if fx_to_hkd:
        for k, v in fx_to_hkd.items():
            try:
                rate = float(v)
            except (TypeError, ValueError):
                continue
            if rate > 0:
                eff[str(k).upper().strip()] = rate
        # Keep RMB and CNY synchronized if only one was provided
        if "CNY" in fx_to_hkd and "RMB" not in fx_to_hkd:
            eff["RMB"] = eff["CNY"]
        elif "RMB" in fx_to_hkd and "CNY" not in fx_to_hkd:
            eff["CNY"] = eff["RMB"]
    return eff


def _iter_weekdays(start_d: date, end_d: date) -> List[date]:
    out: List[date] = []
    cur = start_d
    while cur <= end_d:
        if cur.weekday() < 5:
            out.append(cur)
        cur += timedelta(days=1)
    return out


def _load_missing_dates_cache() -> Set[str]:
    if not MISSING_DATES_CACHE_FILE.exists():
        return set()
    try:
        data = json.loads(MISSING_DATES_CACHE_FILE.read_text(encoding="utf-8"))
        if isinstance(data, list):
            return {str(d) for d in data}
    except Exception:
        pass
    return set()


def _save_missing_dates_cache(missing: Set[str]) -> None:
    try:
        TMP_XLS_CACHE_DIR.mkdir(parents=True, exist_ok=True)
        MISSING_DATES_CACHE_FILE.write_text(
            json.dumps(sorted(missing), separators=(",", ":")),
            encoding="utf-8",
        )
    except Exception:
        pass


def _is_valid_xls_bytes(data: bytes) -> bool:
    return len(data) >= 512 and data.startswith(OLE2_MAGIC)


def _fetch_one_xls(
    pub_date: date,
    known_missing: Set[str],
    negative_cache_cutoff: date,
    retries: int = 3,
    timeout: int = 20,
) -> Tuple[str, str, Optional[bytes], Optional[str]]:
    """
    Fetch raw XLS bytes for a single publish date.

    Returns (pub_date_iso, status, raw_bytes, error_msg)
    where status is one of: "local", "cache", "fetched", "missing", "error".
    """
    iso = pub_date.isoformat()
    compact = pub_date.strftime("%Y%m%d")

    # 1. Reuse existing repo xls file if present
    local_path = LOCAL_XLS_DIR / f"{iso}.xls"
    if local_path.exists():
        try:
            raw = local_path.read_bytes()
            if _is_valid_xls_bytes(raw):
                return (iso, "local", raw, None)
        except Exception:
            pass

    # 2. Reuse /tmp cache
    tmp_path = TMP_XLS_CACHE_DIR / f"SRRPT{compact}.xls"
    if tmp_path.exists():
        try:
            raw = tmp_path.read_bytes()
            if _is_valid_xls_bytes(raw):
                return (iso, "cache", raw, None)
        except Exception:
            pass

    # 3. Skip permanently known holidays/missing dates strictly older than cutoff
    if iso in known_missing and pub_date <= negative_cache_cutoff:
        return (iso, "missing", None, None)

    # 4. Download from HKEXnews with retry + exponential backoff
    url = eng.build_report_url(pub_date)
    last_err: Optional[str] = None
    for attempt in range(retries):
        try:
            req = Request(url, headers={"User-Agent": eng.USER_AGENT})
            with urlopen(req, timeout=timeout) as resp:
                raw = resp.read()
            if _is_valid_xls_bytes(raw):
                try:
                    TMP_XLS_CACHE_DIR.mkdir(parents=True, exist_ok=True)
                    tmp_path.write_bytes(raw)
                except Exception:
                    pass
                return (iso, "fetched", raw, None)
            last_err = f"Invalid XLS payload ({len(raw)} bytes)"
            # Non-OLE2 response (e.g. HTML 404/maintenance page) - backoff before retry
        except HTTPError as exc:
            if exc.code == 404:
                return (iso, "missing", None, None)
            last_err = f"HTTP {exc.code}"
            if exc.code not in (429, 500, 502, 503, 504):
                return (iso, "error", None, last_err)
        except (URLError, TimeoutError, OSError) as exc:
            last_err = str(exc)

        if attempt < retries - 1:
            time.sleep(0.5 * (2**attempt))

    return (iso, "error", None, last_err or "download failed")


def _load_existing_ledger(output_db_dir: Path) -> Tuple[List[List[Any]], Dict[str, Dict[str, str]]]:
    """Load existing ledger_*.json shards and optional companies.json metadata."""
    rows: List[List[Any]] = []
    for shard_path in sorted(output_db_dir.glob("ledger_*.json")):
        try:
            payload = json.loads(shard_path.read_text(encoding="utf-8"))
            shard_rows = payload.get("rows", [])
            if isinstance(shard_rows, list):
                for r in shard_rows:
                    if isinstance(r, list) and len(r) == len(LEDGER_COLUMNS):
                        rows.append(r)
        except Exception:
            continue

    company_meta: Dict[str, Dict[str, str]] = {}
    comp_path = output_db_dir / "companies.json"
    if comp_path.exists():
        try:
            data = json.loads(comp_path.read_text(encoding="utf-8"))
            items = data.get("companies", data) if isinstance(data, dict) else data
            if isinstance(items, list):
                for item in items:
                    if isinstance(item, dict) and item.get("code"):
                        c = str(item["code"]).zfill(5)
                        company_meta[c] = {
                            "company_en": str(item.get("company_en") or ""),
                            "sec_type": str(item.get("sec_type") or "ORD"),
                            "name_zh": str(item.get("name_zh") or ""),
                        }
            elif isinstance(items, dict):
                for k, item in items.items():
                    if isinstance(item, dict):
                        c = str(item.get("code") or k).zfill(5)
                        company_meta[c] = {
                            "company_en": str(item.get("company_en") or ""),
                            "sec_type": str(item.get("sec_type") or "ORD"),
                            "name_zh": str(item.get("name_zh") or ""),
                        }
        except Exception:
            pass

    return rows, company_meta


def _dedup_key_base(
    code: str,
    td_iso: str,
    curr: str,
    method: str,
    shares: int,
    agg: Optional[float],
) -> Tuple[str, str, str, str, int, float]:
    return (code, td_iso, curr, method, shares, round(float(agg or 0.0), 2))


def _normalize_method(method: str) -> str:
    return _METHOD_NOTE_RE.sub("", method or "").strip().lower()


def _is_vwap_sane(row: List[Any]) -> bool:
    agg = row[IDX_AGG]
    sh = row[IDX_SHARES]
    high = row[IDX_HIGH]
    low = row[IDX_LOW]
    if agg is None or not sh or sh <= 0 or high is None or low is None:
        return True
    vwap = float(agg) / float(sh)
    return (float(low) * 0.85) <= vwap <= (float(high) * 1.15)


def _deduplicate_rows(rows: List[List[Any]]) -> List[List[Any]]:
    """
    Deduplicate compact ledger rows across publish dates while keeping
    identical multi-tranche same-day rows within the same publish report.

    Normalizes trailing '(Note ...)' annotations on method so HKEX revised
    re-publications never double-count; when a later report carries a revised
    Note entry for the same (code, td, curr, method_norm, shares, seq), it
    supersedes the earlier row as long as its implied VWAP is sane (fixing
    e.g. the 2026-05-21 03939 1,000x typo).
    """
    by_pd: Dict[str, List[List[Any]]] = defaultdict(list)
    for r in rows:
        by_pd[str(r[IDX_PD])].append(r)

    exact_seen: Set[Tuple[str, str, str, str, int, float, int]] = set()
    revision_slot: Dict[Tuple[str, str, str, str, int, int], int] = {}
    out: List[List[Any]] = []

    for pd in sorted(by_pd.keys()):
        exact_counter: Counter[Tuple[str, str, str, str, int, float]] = Counter()
        slot_counter: Counter[Tuple[str, str, str, str, int]] = Counter()
        for r in by_pd[pd]:
            td_iso = str(r[IDX_TD])
            if td_iso < MIN_TRADING_DATE or td_iso > pd:
                continue
            shares = r[IDX_SHARES]
            if not isinstance(shares, int) or shares <= 0:
                continue
            method_raw = str(r[IDX_METHOD] or "")
            method_norm = _normalize_method(method_raw)
            curr = str(r[IDX_CURR])
            code = str(r[IDX_CODE])
            agg_rounded = round(float(r[IDX_AGG] or 0.0), 2)

            exact_base = (code, td_iso, curr, method_norm, shares, agg_rounded)
            exact_seq = exact_counter[exact_base]
            exact_counter[exact_base] += 1
            exact_key = (*exact_base, exact_seq)

            slot_base = (code, td_iso, curr, method_norm, shares)
            slot_seq = slot_counter[slot_base]
            slot_counter[slot_base] += 1
            slot_key = (*slot_base, slot_seq)

            if exact_key in exact_seen:
                continue

            is_revised_note = "note" in method_raw.lower()
            prev_idx = revision_slot.get(slot_key)
            if prev_idx is not None and is_revised_note:
                prev_row = out[prev_idx]
                prev_sane = _is_vwap_sane(prev_row)
                new_sane = _is_vwap_sane(r)
                # Prefer revised official row unless it introduces a broken VWAP
                if new_sane or not prev_sane:
                    updated = list(r)
                    # Preserve original timely publish date/late flag if already reported on time
                    updated[IDX_LATE] = min(int(prev_row[IDX_LATE] or 0), int(r[IDX_LATE] or 0))
                    out[prev_idx] = updated
                exact_seen.add(exact_key)
                continue

            exact_seen.add(exact_key)
            revision_slot.setdefault(slot_key, len(out))
            out.append(r)

    out.sort(key=lambda r: (r[IDX_TD], r[IDX_PD], r[IDX_CODE], r[IDX_CURR], r[IDX_METHOD]))
    return out


def _convert_report_to_rows(
    report: eng.BuybackReportResult,
    eff_fx: Dict[str, float],
) -> Tuple[List[List[Any]], Dict[str, Dict[str, str]]]:
    """Convert one parsed BuybackReportResult into compact ledger rows + company meta."""
    pd_iso = report.publish_date
    valid_records = [
        rec
        for rec in report.all_records
        if (
            rec.shares is not None
            and rec.shares > 0
            and MIN_TRADING_DATE <= rec.trading_date.replace("/", "-") <= pd_iso
        )
    ]
    if not valid_records:
        return [], {}

    target_td = max(rec.trading_date.replace("/", "-") for rec in valid_records)
    rows: List[List[Any]] = []
    meta: Dict[str, Dict[str, str]] = {}

    for rec in valid_records:
        td_iso = rec.trading_date.replace("/", "-")
        curr = (rec.currency or "HKD").upper().strip()
        method_str = rec.method or ""
        agg_val = round(float(rec.aggregate_price), 2) if rec.aggregate_price is not None else None
        high_val = round(float(rec.high_price), 4) if rec.high_price is not None else None
        low_val = round(float(rec.low_price), 4) if rec.low_price is not None else None
        if low_val is None and high_val is not None:
            low_val = high_val

        # Guard against rare HKEX filings tagging UK venue (e.g. HSBC Turquoise) GBP trades as HKD
        method_low = method_str.lower()
        if (
            curr == "HKD"
            and any(tok in method_low for tok in _UK_VENUE_TOKENS)
            and high_val is not None
            and high_val < 25.0
        ):
            curr = "GBP"

        fx = eff_fx.get(curr, 1.0)
        amt_hkd = round(agg_val * fx, 2) if agg_val is not None else 0.0
        cum_sh = rec.cumulative_shares if isinstance(rec.cumulative_shares, int) else None
        cum_pct = round(float(rec.cumulative_pct), 8) if rec.cumulative_pct is not None else None
        is_late = 1 if td_iso != target_td else 0

        rows.append(
            [
                td_iso,
                pd_iso,
                rec.code,
                int(rec.shares),
                agg_val,
                high_val,
                low_val,
                curr,
                amt_hkd,
                int(rec.for_cancellation) if rec.for_cancellation is not None else None,
                int(rec.for_treasury) if rec.for_treasury is not None else None,
                cum_sh,
                cum_pct,
                method_str,
                is_late,
            ]
        )

        if rec.code not in meta:
            meta[rec.code] = {
                "company_en": rec.company_en or "",
                "sec_type": rec.sec_type or "ORD",
                "name_zh": rec.name_zh if rec.name_matched else "",
            }

    return rows, meta


def _write_ledger_shards(output_db_dir: Path, rows: List[List[Any]]) -> List[str]:
    output_db_dir.mkdir(parents=True, exist_ok=True)
    by_year: Dict[int, List[List[Any]]] = defaultdict(list)
    for r in rows:
        year = int(str(r[IDX_TD])[:4])
        if year >= 2024:
            by_year[year].append(r)

    written: List[str] = []
    for year in sorted(by_year.keys()):
        payload = {
            "year": year,
            "columns": LEDGER_COLUMNS,
            "rows": by_year[year],
        }
        filename = f"ledger_{year}.json"
        (output_db_dir / filename).write_text(
            json.dumps(payload, ensure_ascii=False, separators=(",", ":")),
            encoding="utf-8",
        )
        written.append(filename)
    return written


def _max_consecutive_run(sorted_indices: Sequence[int]) -> int:
    if not sorted_indices:
        return 0
    best = 1
    cur = 1
    for i in range(1, len(sorted_indices)):
        if sorted_indices[i] == sorted_indices[i - 1] + 1:
            cur += 1
            if cur > best:
                best = cur
        else:
            cur = 1
    return best


def _ending_streak(active_set: Set[str], trading_dates: Sequence[str], end_idx: int) -> int:
    streak = 0
    i = end_idx
    while i >= 0 and trading_dates[i] in active_set:
        streak += 1
        i -= 1
    return streak


def build_company_buyback_stats(
    rows: List[List[Any]],
    trading_dates: Sequence[str],
    stock_names: Optional[Dict[str, str]] = None,
    fx_to_hkd: Optional[Dict[str, float]] = None,
    company_meta: Optional[Dict[str, Dict[str, str]]] = None,
) -> Dict[str, Dict[str, Any]]:
    """Build per-company aggregated buyback statistics across 2024-latest."""
    if not rows:
        return {}

    eff_fx = _normalize_fx(fx_to_hkd)
    names = stock_names or {}
    meta_map = company_meta or {}

    sorted_tds = sorted(set(trading_dates)) if trading_dates else sorted({r[IDX_TD] for r in rows})
    if not sorted_tds:
        return {}

    td_idx = {d: i for i, d in enumerate(sorted_tds)}
    latest_td_str = sorted_tds[-1]
    latest_d = date.fromisoformat(latest_td_str)
    latest_idx = len(sorted_tds) - 1

    cut_7d = (latest_d - timedelta(days=6)).isoformat()
    cut_30d = (latest_d - timedelta(days=29)).isoformat()
    cut_90d = (latest_d - timedelta(days=89)).isoformat()
    cut_ytd = f"{latest_d.year}-01-01"
    cut_ttm = (latest_d - timedelta(days=364)).isoformat()

    by_code: Dict[str, List[List[Any]]] = defaultdict(list)
    for r in rows:
        by_code[str(r[IDX_CODE])].append(r)

    stats: Dict[str, Dict[str, Any]] = {}
    for code in sorted(by_code.keys()):
        c_rows = by_code[code]
        # Deterministic chronological order for latest mandate_pct lookup
        c_rows_sorted = sorted(c_rows, key=lambda r: (r[IDX_TD], r[IDX_PD]))

        curr_amt_hkd: Dict[str, float] = defaultdict(float)
        monthly_hkd: Dict[str, float] = defaultdict(float)
        active_dates: Set[str] = set()

        buyback_latest = 0.0
        buyback_7d = 0.0
        buyback_30d = 0.0
        buyback_90d = 0.0
        buyback_ytd = 0.0
        buyback_ttm = 0.0
        buyback_2024 = 0.0
        buyback_2025 = 0.0
        buyback_2026 = 0.0
        buyback_all = 0.0

        shares_latest = 0
        shares_ttm = 0
        shares_all = 0
        shares_cancel_all = 0
        shares_treasury_all = 0
        shares_cancel_ttm = 0
        shares_treasury_ttm = 0

        hkd_agg_90d = 0.0
        hkd_sh_90d = 0
        hkd_agg_all = 0.0
        hkd_sh_all = 0
        hkd_min_p: Optional[float] = None
        hkd_max_p: Optional[float] = None
        has_hkd_tranche = False

        curr_agg_all: Dict[str, float] = defaultdict(float)
        curr_sh_all: Dict[str, int] = defaultdict(int)

        latest_mandate_pct: Optional[float] = None

        for r in c_rows_sorted:
            td = str(r[IDX_TD])
            yr = td[:4]
            ym = td[:7]
            sh = int(r[IDX_SHARES] or 0)
            agg = r[IDX_AGG]
            high = r[IDX_HIGH]
            low = r[IDX_LOW]
            curr = str(r[IDX_CURR] or "HKD").upper()
            amt = r[IDX_AMT_HKD]
            if amt is None:
                amt = float(agg) * eff_fx.get(curr, 1.0) if agg is not None else 0.0
            else:
                amt = float(amt)
            cancel = int(r[IDX_CANCEL] or 0)
            treasury = int(r[IDX_TREASURY] or 0)
            cum_pct = r[IDX_CUM_PCT]

            active_dates.add(td)
            curr_amt_hkd[curr] += amt
            if amt > 0:
                monthly_hkd[ym] += amt

            buyback_all += amt
            shares_all += sh
            shares_cancel_all += cancel
            shares_treasury_all += treasury

            if yr == "2024":
                buyback_2024 += amt
            elif yr == "2025":
                buyback_2025 += amt
            elif yr == "2026":
                buyback_2026 += amt

            if td >= cut_ytd:
                buyback_ytd += amt
            if td >= cut_ttm:
                buyback_ttm += amt
                shares_ttm += sh
                shares_cancel_ttm += cancel
                shares_treasury_ttm += treasury
            if td >= cut_90d:
                buyback_90d += amt
            if td >= cut_30d:
                buyback_30d += amt
            if td >= cut_7d:
                buyback_7d += amt
            if td == latest_td_str:
                buyback_latest += amt
                shares_latest += sh

            if agg is not None and agg > 0 and sh > 0:
                curr_agg_all[curr] += float(agg)
                curr_sh_all[curr] += sh

            # Strict currency-matched HKD tranche pricing
            if curr == "HKD":
                has_hkd_tranche = True
                if agg is not None and agg > 0 and sh > 0:
                    hkd_agg_all += float(agg)
                    hkd_sh_all += sh
                    if td >= cut_90d:
                        hkd_agg_90d += float(agg)
                        hkd_sh_90d += sh
                low_cand = float(low) if low is not None and low > 0 else (
                    float(high) if high is not None and high > 0 else None
                )
                high_cand = float(high) if high is not None and high > 0 else low_cand
                if low_cand is not None:
                    hkd_min_p = low_cand if hkd_min_p is None else min(hkd_min_p, low_cand)
                if high_cand is not None:
                    hkd_max_p = high_cand if hkd_max_p is None else max(hkd_max_p, high_cand)

            if cum_pct is not None:
                pct_f = float(cum_pct)
                if 0.0 <= pct_f <= 1.0:
                    latest_mandate_pct = pct_f

        # Primary currency ranked by total HKD-equivalent spend (stable tie-break)
        primary_currency = max(
            curr_amt_hkd.keys(),
            key=lambda c: (curr_amt_hkd[c], c == "HKD", c),
        )

        # Cancellation purity: prefer TTM if available, else all-time
        ttm_tagged = shares_cancel_ttm + shares_treasury_ttm
        all_tagged = shares_cancel_all + shares_treasury_all
        if ttm_tagged > 0:
            cancel_purity_pct: Optional[float] = round(shares_cancel_ttm / ttm_tagged * 100.0, 2)
        elif all_tagged > 0:
            cancel_purity_pct = round(shares_cancel_all / all_tagged * 100.0, 2)
        else:
            cancel_purity_pct = None

        vwap_90d_hkd = round(hkd_agg_90d / hkd_sh_90d, 4) if hkd_sh_90d > 0 else None
        vwap_all_hkd = round(hkd_agg_all / hkd_sh_all, 4) if hkd_sh_all > 0 else None

        if has_hkd_tranche and vwap_all_hkd is not None:
            primary_vwap_curr = "HKD"
            vwap_primary_all: Optional[float] = vwap_all_hkd
        else:
            primary_vwap_curr = primary_currency
            p_sh = curr_sh_all.get(primary_currency, 0)
            vwap_primary_all = (
                round(curr_agg_all[primary_currency] / p_sh, 4) if p_sh > 0 else None
            )

        mandate_exhaustion_pct = (
            round(min(100.0, latest_mandate_pct / 0.10 * 100.0), 2)
            if latest_mandate_pct is not None
            else None
        )
        mandate_alert = bool(latest_mandate_pct is not None and latest_mandate_pct >= 0.08)

        sorted_active = sorted(active_dates)
        first_bb = sorted_active[0]
        last_bb = sorted_active[-1]
        active_indices = sorted(td_idx[d] for d in active_dates if d in td_idx)
        max_streak = _max_consecutive_run(active_indices)
        streak_days = _ending_streak(active_dates, sorted_tds, latest_idx)
        days_since_last = (latest_idx - td_idx[last_bb]) if last_bb in td_idx else 0

        meta = meta_map.get(code, {})
        company_en = meta.get("company_en", "")
        sec_type = meta.get("sec_type", "") or "ORD"
        name_zh = names.get(code) or meta.get("name_zh") or company_en or code

        stats[code] = {
            "code": code,
            "name_zh": name_zh,
            "company_en": company_en,
            "sec_type": sec_type,
            "primary_currency": primary_currency,
            "first_buyback_date": first_bb,
            "last_buyback_date": last_bb,
            "active_days": len(active_dates),
            "tx_count": len(c_rows_sorted),
            "buyback_latest_hkd": round(buyback_latest, 2),
            "buyback_7d_hkd": round(buyback_7d, 2),
            "buyback_30d_hkd": round(buyback_30d, 2),
            "buyback_90d_hkd": round(buyback_90d, 2),
            "buyback_ytd_hkd": round(buyback_ytd, 2),
            "buyback_ttm_hkd": round(buyback_ttm, 2),
            "buyback_2024_hkd": round(buyback_2024, 2),
            "buyback_2025_hkd": round(buyback_2025, 2),
            "buyback_2026_hkd": round(buyback_2026, 2),
            "buyback_all_hkd": round(buyback_all, 2),
            "shares_latest": shares_latest,
            "shares_ttm": shares_ttm,
            "shares_all": shares_all,
            "shares_cancel_all": shares_cancel_all,
            "shares_treasury_all": shares_treasury_all,
            "shares_cancel_ttm": shares_cancel_ttm,
            "shares_treasury_ttm": shares_treasury_ttm,
            "cancel_purity_pct": cancel_purity_pct,
            "vwap_90d_hkd": vwap_90d_hkd,
            "vwap_all_hkd": vwap_all_hkd,
            "min_price_hkd": round(hkd_min_p, 4) if hkd_min_p is not None else None,
            "max_price_hkd": round(hkd_max_p, 4) if hkd_max_p is not None else None,
            "has_hkd_tranche": has_hkd_tranche,
            "vwap_primary_all": vwap_primary_all,
            "primary_vwap_curr": primary_vwap_curr,
            "mandate_pct": round(latest_mandate_pct, 8) if latest_mandate_pct is not None else None,
            "mandate_exhaustion_pct": mandate_exhaustion_pct,
            "mandate_alert": mandate_alert,
            "streak_days": streak_days,
            "max_streak_days": max_streak,
            "days_since_last_buyback": days_since_last,
            "monthly_hkd": {m: round(v, 2) for m, v in sorted(monthly_hkd.items())},
        }

    return stats


def build_market_series(rows: List[List[Any]]) -> Dict[str, List[Dict[str, Any]]]:
    """Build market-wide monthly and yearly HKD-equivalent buyback series."""
    monthly_acc: Dict[str, Dict[str, Any]] = {}
    yearly_acc: Dict[int, Dict[str, Any]] = {}

    for r in rows:
        td = str(r[IDX_TD])
        ym = td[:7]
        yr = int(td[:4])
        curr = str(r[IDX_CURR] or "HKD").upper()
        amt = float(r[IDX_AMT_HKD] or 0.0)
        code = str(r[IDX_CODE])
        cancel = int(r[IDX_CANCEL] or 0)
        treasury = int(r[IDX_TREASURY] or 0)

        m_entry = monthly_acc.get(ym)
        if m_entry is None:
            m_entry = {
                "hkd_total": 0.0,
                "rmb_total_hkd": 0.0,
                "total_hkd": 0.0,
                "records": 0,
                "codes": set(),
            }
            monthly_acc[ym] = m_entry
        if curr == "HKD":
            m_entry["hkd_total"] += amt
        elif curr in ("RMB", "CNY"):
            m_entry["rmb_total_hkd"] += amt
        m_entry["total_hkd"] += amt
        m_entry["records"] += 1
        m_entry["codes"].add(code)

        y_entry = yearly_acc.get(yr)
        if y_entry is None:
            y_entry = {
                "total_hkd": 0.0,
                "records": 0,
                "codes": set(),
                "cancel_shares": 0,
                "treasury_shares": 0,
            }
            yearly_acc[yr] = y_entry
        y_entry["total_hkd"] += amt
        y_entry["records"] += 1
        y_entry["codes"].add(code)
        y_entry["cancel_shares"] += cancel
        y_entry["treasury_shares"] += treasury

    market_monthly = [
        {
            "month": ym,
            "hkd_total": round(monthly_acc[ym]["hkd_total"], 2),
            "rmb_total_hkd": round(monthly_acc[ym]["rmb_total_hkd"], 2),
            "total_hkd": round(monthly_acc[ym]["total_hkd"], 2),
            "records": monthly_acc[ym]["records"],
            "companies": len(monthly_acc[ym]["codes"]),
        }
        for ym in sorted(monthly_acc.keys())
    ]

    market_yearly = [
        {
            "year": yr,
            "total_hkd": round(yearly_acc[yr]["total_hkd"], 2),
            "records": yearly_acc[yr]["records"],
            "companies": len(yearly_acc[yr]["codes"]),
            "cancel_shares": yearly_acc[yr]["cancel_shares"],
            "treasury_shares": yearly_acc[yr]["treasury_shares"],
        }
        for yr in sorted(yearly_acc.keys())
    ]

    return {
        "market_monthly": market_monthly,
        "market_yearly": market_yearly,
    }


def _aggregate_period(
    rows: List[List[Any]],
    period_set: Set[str],
) -> Dict[str, Dict[str, Any]]:
    agg_map: Dict[str, Dict[str, Any]] = {}
    for r in rows:
        td = str(r[IDX_TD])
        if td not in period_set:
            continue
        code = str(r[IDX_CODE])
        entry = agg_map.get(code)
        if entry is None:
            entry = {
                "amount_hkd": 0.0,
                "shares": 0,
                "hkd_agg": 0.0,
                "hkd_sh": 0,
                "dates": set(),
            }
            agg_map[code] = entry
        sh = int(r[IDX_SHARES] or 0)
        entry["amount_hkd"] += float(r[IDX_AMT_HKD] or 0.0)
        entry["shares"] += sh
        entry["dates"].add(td)
        if str(r[IDX_CURR] or "").upper() == "HKD" and r[IDX_AGG] is not None and r[IDX_AGG] > 0 and sh > 0:
            entry["hkd_agg"] += float(r[IDX_AGG])
            entry["hkd_sh"] += sh

    for entry in agg_map.values():
        entry["amount_hkd"] = round(entry["amount_hkd"], 2)
        entry["vwap_hkd"] = (
            round(entry["hkd_agg"] / entry["hkd_sh"], 4) if entry["hkd_sh"] > 0 else None
        )
    return agg_map


def compute_trading_day_diff(
    rows: List[List[Any]],
    trading_dates: Sequence[str],
    company_stats: Dict[str, Dict[str, Any]],
    mode: str = "t_vs_t1",
    date_a: Optional[str] = None,
    date_b: Optional[str] = None,
) -> Dict[str, Any]:
    """
    Compute trading-day buyback diffs across newly_joined, paused,
    streak_paused, and continuing cohorts.
    """
    sorted_tds = list(trading_dates) if trading_dates else sorted({r[IDX_TD] for r in rows})
    if not sorted_tds:
        return {
            "label": "",
            "period_a": [],
            "period_b": [],
            "newly_joined": [],
            "paused": [],
            "streak_paused": [],
            "continuing": [],
        }

    td_idx = {d: i for i, d in enumerate(sorted_tds)}

    if date_a and date_b:
        period_a = [date_a]
        period_b = [date_b]
        label = f"{date_a} vs {date_b}"
    elif mode == "5d_vs_prev5d":
        period_a = sorted_tds[-5:]
        period_b = sorted_tds[-10:-5]
        label = (
            f"近5日 ({period_a[0]}~{period_a[-1]}) vs 前5日 ({period_b[0]}~{period_b[-1]})"
            if period_b
            else f"近5日 ({period_a[0]}~{period_a[-1]})"
        )
    elif mode == "20d_vs_prev20d":
        period_a = sorted_tds[-20:]
        period_b = sorted_tds[-40:-20]
        label = (
            f"近20日 ({period_a[0]}~{period_a[-1]}) vs 前20日 ({period_b[0]}~{period_b[-1]})"
            if period_b
            else f"近20日 ({period_a[0]}~{period_a[-1]})"
        )
    else:
        period_a = sorted_tds[-1:]
        period_b = sorted_tds[-2:-1]
        label = f"{period_a[0]} vs {period_b[0]}" if period_b else period_a[0]

    set_a = set(period_a)
    set_b = set(period_b)
    agg_a = _aggregate_period(rows, set_a)
    agg_b = _aggregate_period(rows, set_b)

    # Index active dates per code across entire ledger for prior lookbacks & streaks
    code_dates: Dict[str, Set[str]] = defaultdict(set)
    for r in rows:
        code_dates[str(r[IDX_CODE])].add(str(r[IDX_TD]))

    a_start = period_a[0]
    a_start_idx = td_idx[a_start] if a_start in td_idx else bisect.bisect_left(sorted_tds, a_start)
    lookback_60_set = set(sorted_tds[max(0, a_start_idx - 60) : a_start_idx])

    a_end = period_a[-1]
    a_end_idx = (
        td_idx[a_end] if a_end in td_idx else max(0, bisect.bisect_right(sorted_tds, a_end) - 1)
    )

    newly_joined: List[Dict[str, Any]] = []
    for code, ea in agg_a.items():
        if code in agg_b:
            continue
        cs = company_stats.get(code, {})
        c_dates = code_dates.get(code, set())
        prior_dates = [d for d in c_dates if d < a_start]
        if any(d in lookback_60_set for d in prior_dates):
            sub_type = "resumed"
        else:
            sub_type = "first_time"

        if prior_dates:
            prev_d = max(prior_dates)
            prev_idx = td_idx.get(prev_d)
            days_since_prev: Optional[int] = (a_start_idx - prev_idx) if prev_idx is not None else None
        else:
            days_since_prev = None

        newly_joined.append(
            {
                "code": code,
                "name_zh": cs.get("name_zh", code),
                "amount_hkd": ea["amount_hkd"],
                "shares": ea["shares"],
                "vwap_hkd": ea["vwap_hkd"],
                "sub_type": sub_type,
                "days_since_prev": days_since_prev,
                "cancel_purity_pct": cs.get("cancel_purity_pct"),
                "mandate_pct": cs.get("mandate_pct"),
            }
        )
    newly_joined.sort(key=lambda x: (-x["amount_hkd"], x["code"]))

    paused: List[Dict[str, Any]] = []
    for code, eb in agg_b.items():
        if code in agg_a:
            continue
        cs = company_stats.get(code, {})
        c_dates = code_dates.get(code, set())
        last_b_date = max(eb["dates"])
        prev_streak = _ending_streak(c_dates, sorted_tds, td_idx[last_b_date]) if last_b_date in td_idx else 0
        paused.append(
            {
                "code": code,
                "name_zh": cs.get("name_zh", code),
                "prev_amount_hkd": eb["amount_hkd"],
                "prev_shares": eb["shares"],
                "prev_streak": prev_streak,
                "last_buyback_date": cs.get("last_buyback_date", last_b_date),
                "mandate_pct": cs.get("mandate_pct"),
            }
        )
    paused.sort(key=lambda x: (-x["prev_amount_hkd"], x["code"]))

    # Streak-paused: active >= 3 distinct days in the 25 trading days preceding latest 3 days,
    # AND absent on ALL 3 latest trading days (anchored at period_a[-1]).
    latest_3_start = max(0, a_end_idx - 2)
    latest_3_set = set(sorted_tds[latest_3_start : a_end_idx + 1])
    prev_25_start = max(0, latest_3_start - 25)
    prev_25_list = sorted_tds[prev_25_start:latest_3_start]
    prev_25_set = set(prev_25_list)

    prev_25_agg = _aggregate_period(rows, prev_25_set) if prev_25_set else {}
    streak_paused: List[Dict[str, Any]] = []
    for code, ep in prev_25_agg.items():
        if len(ep["dates"]) < 3:
            continue
        c_dates = code_dates.get(code, set())
        if any(d in latest_3_set for d in c_dates):
            continue
        cs = company_stats.get(code, {})
        last_p_date = max(ep["dates"])
        last_p_idx = td_idx.get(last_p_date)
        prev_streak = _ending_streak(c_dates, sorted_tds, last_p_idx) if last_p_idx is not None else 0
        days_since = (a_end_idx - last_p_idx) if last_p_idx is not None else None
        streak_paused.append(
            {
                "code": code,
                "name_zh": cs.get("name_zh", code),
                "prev_active_days": len(ep["dates"]),
                "prev_amount_hkd": ep["amount_hkd"],
                "prev_shares": ep["shares"],
                "prev_streak": prev_streak,
                "last_buyback_date": cs.get("last_buyback_date", last_p_date),
                "days_since_last_buyback": days_since,
                "mandate_pct": cs.get("mandate_pct"),
            }
        )
    streak_paused.sort(key=lambda x: (-x["prev_active_days"], -x["prev_amount_hkd"], x["code"]))

    continuing: List[Dict[str, Any]] = []
    for code, ea in agg_a.items():
        eb = agg_b.get(code)
        if eb is None:
            continue
        cs = company_stats.get(code, {})
        amt_a = ea["amount_hkd"]
        amt_b = eb["amount_hkd"]
        delta_amt_pct = round((amt_a - amt_b) / amt_b * 100.0, 2) if amt_b > 0 else None
        vwap_a = ea["vwap_hkd"]
        vwap_b = eb["vwap_hkd"]
        delta_vwap_pct = (
            round((vwap_a - vwap_b) / vwap_b * 100.0, 2)
            if vwap_a is not None and vwap_b is not None and vwap_b > 0
            else None
        )
        c_dates = code_dates.get(code, set())
        streak_at_a = _ending_streak(c_dates, sorted_tds, a_end_idx)
        continuing.append(
            {
                "code": code,
                "name_zh": cs.get("name_zh", code),
                "amount_a_hkd": amt_a,
                "amount_b_hkd": amt_b,
                "delta_amount_pct": delta_amt_pct,
                "vwap_a_hkd": vwap_a,
                "vwap_b_hkd": vwap_b,
                "delta_vwap_pct": delta_vwap_pct,
                "streak_days": streak_at_a,
                "mandate_pct": cs.get("mandate_pct"),
            }
        )
    continuing.sort(key=lambda x: (-x["amount_a_hkd"], x["code"]))

    return {
        "label": label,
        "period_a": period_a,
        "period_b": period_b,
        "newly_joined": newly_joined,
        "paused": paused,
        "streak_paused": streak_paused,
        "continuing": continuing,
    }


def build_all_diffs(
    rows: List[List[Any]],
    trading_dates: Sequence[str],
    company_stats: Dict[str, Dict[str, Any]],
) -> Dict[str, Dict[str, Any]]:
    """Build standard t_vs_t1, 5d_vs_prev5d, and 20d_vs_prev20d diff bundles."""
    return {
        "t_vs_t1": compute_trading_day_diff(rows, trading_dates, company_stats, mode="t_vs_t1"),
        "5d_vs_prev5d": compute_trading_day_diff(
            rows, trading_dates, company_stats, mode="5d_vs_prev5d"
        ),
        "20d_vs_prev20d": compute_trading_day_diff(
            rows, trading_dates, company_stats, mode="20d_vs_prev20d"
        ),
    }


def collect_history(
    output_db_dir: str | Path,
    fx_to_hkd: Optional[Dict[str, float]] = None,
    full: bool = False,
    max_workers: int = 16,
    stock_names: Optional[Dict[str, str]] = None,
    write_shards: bool = True,
) -> Dict[str, Any]:
    """
    Collect HKEX Main Board buyback reports (2024-01-02..today), deduplicate,
    persist annual ledger_{YYYY}.json shards, and build analytics + diffs.
    """
    t0 = time.time()
    out_dir = Path(output_db_dir)
    eff_fx = _normalize_fx(fx_to_hkd)
    today = eng.hkt_today()
    negative_cache_cutoff = today - timedelta(days=3)

    # Load stock names once upfront (caller can pass dict to stay offline)
    if stock_names is None:
        names_map = dict(eng._STOCK_NAME_CACHE.get_names())
        allow_xlsx_fallback = True
    else:
        names_map = dict(stock_names)
        allow_xlsx_fallback = False

    # Load existing ledger for incremental mode
    existing_rows: List[List[Any]] = []
    company_meta: Dict[str, Dict[str, str]] = {}
    if not full:
        existing_rows, company_meta = _load_existing_ledger(out_dir)

    did_full = full or not existing_rows
    if did_full:
        fetch_start = START_PUBLISH_DATE
    else:
        latest_existing_pd = max(str(r[IDX_PD]) for r in existing_rows)
        fetch_start = max(
            START_PUBLISH_DATE,
            date.fromisoformat(latest_existing_pd) - timedelta(days=5),
        )

    candidate_dates = _iter_weekdays(fetch_start, today)
    known_missing = _load_missing_dates_cache()

    fetched_blobs: Dict[str, bytes] = {}
    fetched_count = 0
    local_count = 0
    cache_count = 0
    missing_count = 0
    failed_dates: List[str] = []
    new_missing = set(known_missing)

    with ThreadPoolExecutor(max_workers=max(1, max_workers)) as pool:
        futures = {
            pool.submit(_fetch_one_xls, d, known_missing, negative_cache_cutoff): d
            for d in candidate_dates
        }
        for fut in as_completed(futures):
            d = futures[fut]
            iso, status, raw, err = fut.result()
            if status == "fetched" and raw is not None:
                fetched_blobs[iso] = raw
                fetched_count += 1
                new_missing.discard(iso)
            elif status == "local" and raw is not None:
                fetched_blobs[iso] = raw
                local_count += 1
                new_missing.discard(iso)
            elif status == "cache" and raw is not None:
                fetched_blobs[iso] = raw
                cache_count += 1
                new_missing.discard(iso)
            elif status == "missing":
                missing_count += 1
                if d <= negative_cache_cutoff:
                    new_missing.add(iso)
            else:
                failed_dates.append(f"{iso}:{err}")

    if new_missing != known_missing:
        _save_missing_dates_cache(new_missing)

    # Parse fetched XLS reports chronologically so earliest publish_date wins during dedup
    parsed_new_rows: List[List[Any]] = []
    refetched_pds: Set[str] = set()
    missing_name_codes: Set[str] = set()
    parse_errors: List[str] = []

    for pd_iso in sorted(fetched_blobs.keys()):
        raw = fetched_blobs[pd_iso]
        url = eng.build_report_url(pd_iso)
        try:
            report = eng.parse_official_xls(
                raw_bytes=raw,
                publish_date=pd_iso,
                source_url=url,
                stock_names=names_map,
            )
        except Exception as exc:
            parse_errors.append(f"{pd_iso}:{exc}")
            continue
        refetched_pds.add(pd_iso)
        rep_rows, rep_meta = _convert_report_to_rows(report, eff_fx)
        parsed_new_rows.extend(rep_rows)
        for code, info in rep_meta.items():
            prev = company_meta.get(code)
            if prev is None or (info.get("company_en") and not prev.get("company_en")):
                company_meta[code] = info
            elif info.get("company_en"):
                company_meta[code]["company_en"] = info["company_en"]
            if info.get("sec_type"):
                company_meta[code]["sec_type"] = info["sec_type"]
            if info.get("name_zh"):
                company_meta[code]["name_zh"] = info["name_zh"]
            if code not in names_map:
                missing_name_codes.add(code)

    # One-time fallback to ListOfSecurities_c.xlsx if any stock codes lacked Chinese names
    if allow_xlsx_fallback and missing_name_codes:
        fallback = eng._STOCK_NAME_CACHE.fill_missing_from_official_xlsx(
            sorted(missing_name_codes)
        )
        for code in missing_name_codes:
            if code in fallback:
                names_map[code] = fallback[code]
                if code in company_meta:
                    company_meta[code]["name_zh"] = fallback[code]

    # Merge existing (outside refreshed publish dates) + newly parsed rows, then deduplicate
    if did_full:
        merged_rows = parsed_new_rows
    else:
        kept_existing = [r for r in existing_rows if str(r[IDX_PD]) not in refetched_pds]
        merged_rows = kept_existing + parsed_new_rows

    all_rows = _deduplicate_rows(merged_rows)
    trading_dates = sorted({str(r[IDX_TD]) for r in all_rows})
    publish_dates = sorted({str(r[IDX_PD]) for r in all_rows})
    latest_td = trading_dates[-1] if trading_dates else ""
    latest_pd = publish_dates[-1] if publish_dates else ""

    shard_files = _write_ledger_shards(out_dir, all_rows) if write_shards else []

    company_stats = build_company_buyback_stats(
        rows=all_rows,
        trading_dates=trading_dates,
        stock_names=names_map,
        fx_to_hkd=eff_fx,
        company_meta=company_meta,
    )
    market_series = build_market_series(all_rows)
    diffs = build_all_diffs(all_rows, trading_dates, company_stats)

    return {
        "rows": all_rows,
        "columns": LEDGER_COLUMNS,
        "trading_dates": trading_dates,
        "publish_dates": publish_dates,
        "latest_publish_date": latest_pd,
        "latest_trading_date": latest_td,
        "company_stats": company_stats,
        "market_series": market_series,
        "diffs": diffs,
        "fx_to_hkd": eff_fx,
        "stock_names": names_map,
        "shard_files": shard_files,
        "stats": {
            "mode": "full" if did_full else "incremental",
            "fetched_reports": fetched_count,
            "reused_local_xls": local_count,
            "reused_tmp_cache": cache_count,
            "missing_404_dates": missing_count,
            "failed_dates": failed_dates + parse_errors,
            "total_rows": len(all_rows),
            "total_companies": len(company_stats),
            "total_trading_dates": len(trading_dates),
            "elapsed_seconds": round(time.time() - t0, 2),
        },
    }


def _cli() -> None:
    parser = argparse.ArgumentParser(
        description="Collect HKEX Main Board buyback history (2024-01-02..today)."
    )
    parser.add_argument(
        "--output-db-dir",
        type=Path,
        default=Path(__file__).resolve().parents[1] / "public" / "data" / "db",
        help="Directory to read/write ledger_YYYY.json shards.",
    )
    parser.add_argument(
        "--full",
        action="store_true",
        help="Force full rebuild from 2024-01-02 instead of incremental refresh.",
    )
    parser.add_argument(
        "--max-workers",
        type=int,
        default=16,
        help="Concurrent download workers.",
    )
    parser.add_argument(
        "--no-shards",
        action="store_true",
        help="Do not write ledger_YYYY.json files.",
    )
    args = parser.parse_args()

    result = collect_history(
        output_db_dir=args.output_db_dir,
        full=args.full,
        max_workers=args.max_workers,
        write_shards=not args.no_shards,
    )
    print(json.dumps({
        "latest_publish_date": result["latest_publish_date"],
        "latest_trading_date": result["latest_trading_date"],
        "shard_files": result["shard_files"],
        "stats": result["stats"],
        "market_yearly": result["market_series"]["market_yearly"],
    }, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    _cli()
