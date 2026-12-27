"""
HKEX Main Board Share Repurchase Report Engine.

Fetches official HKEXnews daily Share Repurchase Report (.xls) and official
HKEX Traditional Chinese stock name list, performs QA verification, and exports
the exact 6-sheet Chinese analysis workbook (.xlsx).
"""

from __future__ import annotations

import hashlib
import io
import json
import math
import re
import time
from collections import Counter
from dataclasses import dataclass, field
from datetime import date, datetime, timedelta, timezone
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen

import openpyxl
from openpyxl.styles import Alignment, Border, Font, PatternFill, Side
from openpyxl.utils import get_column_letter
import xlrd

HKT = timezone(timedelta(hours=8))

HKEX_REPORT_URL_TEMPLATE = (
    "https://www3.hkexnews.hk/reports/sharerepur/documents/SRRPT{yyyymmdd}.xls"
)
HKEX_ACTIVE_STOCKS_ZH_URL = (
    "https://www1.hkexnews.hk/ncms/script/eds/activestock_sehk_c.json"
)
HKEX_LIST_OF_SECURITIES_ZH_URL = (
    "https://www.hkex.com.hk/chi/services/trading/securities/securitieslists/"
    "ListOfSecurities_c.xlsx"
)

USER_AGENT = (
    "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) "
    "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
)

ANALYSIS_HEADERS = [
    "累計回購佔授權決議日已發行股本比例",
    "五位文字股號",
    "官方核實繁體中文公司名稱",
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
]

ANALYSIS_COL_WIDTHS = {
    1: 18.0,
    2: 12.0,
    3: 24.0,
    4: 16.0,
    5: 16.0,
    6: 11.0,
    7: 11.0,
    8: 9.0,
    9: 14.0,
    10: 16.0,
    11: 16.0,
    12: 16.0,
    13: 12.0,
}

OFFICIAL_COL_WIDTHS = {
    1: 46.0,
    2: 10.0,
    3: 10.0,
    4: 14.0,
    5: 18.0,
    6: 18.0,
    7: 18.0,
    8: 18.0,
    9: 18.0,
    10: 18.0,
    11: 18.0,
    12: 18.0,
    13: 18.0,
    14: 18.0,
}

DATE_RE = re.compile(r"^\d{4}/\d{2}/\d{2}$")
CURR_NUM_RE = re.compile(r"^\s*([A-Za-z]+)\s*([0-9,]+(?:\.[0-9]+)?)\s*$")
NUM_RE = re.compile(r"^\s*([0-9,]+(?:\.[0-9]+)?)\s*$")

CURRENCY_ZH = {
    "HKD": "港元",
    "RMB": "元人民幣",
    "CNY": "元人民幣",
    "USD": "美元",
    "GBP": "英鎊",
    "EUR": "歐元",
}


@dataclass
class BuybackRecord:
    """Single parsed share repurchase record from HKEX official XLS."""

    row_index: int
    company_en: str
    code: str
    name_zh: str
    name_matched: bool
    sec_type: str
    trading_date: str  # YYYY/MM/DD
    shares: Optional[int]
    high_price: Optional[float]
    low_price: Optional[float]
    aggregate_price: Optional[float]
    currency: str
    method: str
    total_repurchased: Optional[int]
    for_cancellation: Optional[int]
    for_treasury: Optional[int]
    cumulative_shares: Any  # Optional[int] or str (e.g. 'Note 1 & 2')
    cumulative_pct: Optional[float]  # already divided by 100 (e.g. 0.010329)

    def to_analysis_row(self) -> List[Any]:
        return [
            self.cumulative_pct,
            self.code,
            self.name_zh,
            self.aggregate_price,
            self.shares,
            self.high_price,
            self.low_price,
            self.currency,
            self.method,
            self.for_cancellation,
            self.for_treasury,
            self.cumulative_shares,
            self.sec_type,
        ]

    def to_dict(self) -> Dict[str, Any]:
        vwap = None
        if self.aggregate_price is not None and self.shares and self.shares > 0:
            vwap = self.aggregate_price / self.shares
        return {
            "row_index": self.row_index,
            "company_en": self.company_en,
            "code": self.code,
            "name_zh": self.name_zh,
            "name_matched": self.name_matched,
            "sec_type": self.sec_type,
            "trading_date": self.trading_date.replace("/", "-"),
            "shares": self.shares,
            "high_price": self.high_price,
            "low_price": self.low_price,
            "vwap": round(vwap, 6) if vwap is not None else None,
            "aggregate_price": self.aggregate_price,
            "currency": self.currency,
            "method": self.method,
            "total_repurchased": self.total_repurchased,
            "for_cancellation": self.for_cancellation,
            "for_treasury": self.for_treasury,
            "cumulative_shares": self.cumulative_shares,
            "cumulative_pct": self.cumulative_pct,
        }


def _json_safe_cell(val: Any) -> Any:
    if isinstance(val, float) and not math.isfinite(val):
        return None
    return val


@dataclass
class BuybackReportResult:
    """Complete parsed & analyzed HKEX daily buyback report."""

    publish_date: str  # YYYY-MM-DD
    target_trading_date: str  # YYYY-MM-DD
    source_url: str
    raw_bytes: bytes
    sha256: str
    official_rows: List[List[Any]]
    all_records: List[BuybackRecord]
    target_records: List[BuybackRecord]
    late_records: List[BuybackRecord]
    sorted_by_pct: List[BuybackRecord]
    sorted_by_amount: List[BuybackRecord]
    date_distribution: Dict[str, int]
    currency_totals: Dict[str, Dict[str, Any]]
    qa: Dict[str, Any] = field(default_factory=dict)

    @property
    def xlsx_filename(self) -> str:
        return (
            f"HKEX_股份回購分析_登載日_{self.publish_date}"
            f"_交易日_{self.target_trading_date}.xlsx"
        )

    @property
    def xls_filename(self) -> str:
        compact = self.publish_date.replace("-", "")
        return (
            f"HKEX_官方主板回購_登載日_{self.publish_date}"
            f"_交易日_{self.target_trading_date}_SRRPT{compact}.xls"
        )

    def to_api_dict(self) -> Dict[str, Any]:
        return {
            "publish_date": self.publish_date,
            "target_trading_date": self.target_trading_date,
            "source_url": self.source_url,
            "xlsx_filename": self.xlsx_filename,
            "xls_filename": self.xls_filename,
            "file_size_bytes": len(self.raw_bytes),
            "sha256": self.sha256,
            "total_official_rows": len(self.all_records),
            "target_count": len(self.target_records),
            "target_unique_codes": len({r.code for r in self.target_records}),
            "late_count": len(self.late_records),
            "date_distribution": self.date_distribution,
            "currency_totals": self.currency_totals,
            "qa": self.qa,
            "analysis_headers": ANALYSIS_HEADERS,
            "records": [r.to_dict() for r in self.target_records],
            "sorted_by_pct_records": [r.to_dict() for r in self.sorted_by_pct],
            "sorted_by_amount_records": [r.to_dict() for r in self.sorted_by_amount],
            "official_rows": [[_json_safe_cell(v) for v in row] for row in self.official_rows],
            "mapping_rows": [list(row) for row in build_mapping_rows(self, price_decimals=2)],
            "source_rows": [[k, _json_safe_cell(v)] for k, v in build_source_rows(self)],
            "late_records": [r.to_dict() for r in self.late_records],
        }


class StockNameCache:
    """In-memory cache for official HKEX Traditional Chinese stock names."""

    def __init__(self, ttl_seconds: int = 3600 * 6):
        self.ttl_seconds = ttl_seconds
        self._names: Dict[str, str] = {}
        self._fetched_at: float = 0.0
        self._loaded_xlsx_fallback: bool = False

    def get_names(self, force_refresh: bool = False) -> Dict[str, str]:
        now = time.time()
        if not force_refresh and self._names and (now - self._fetched_at) < self.ttl_seconds:
            return self._names

        names: Dict[str, str] = {}
        try:
            data = _http_get(HKEX_ACTIVE_STOCKS_ZH_URL, timeout=15)
            items = json.loads(data.decode("utf-8"))
            for item in items:
                code = str(item.get("c", "")).strip()
                name = str(item.get("n", "")).strip()
                if code and name:
                    names[code.zfill(5)] = name
        except Exception:
            if self._names:
                return self._names

        if names:
            self._names = names
            self._fetched_at = now
            self._loaded_xlsx_fallback = False
        return self._names

    def fill_missing_from_official_xlsx(self, missing_codes: List[str]) -> Dict[str, str]:
        """Fallback to HKEX ListOfSecurities_c.xlsx if any code is absent from JSON."""
        if not missing_codes or self._loaded_xlsx_fallback:
            return self._names
        try:
            raw = _http_get(HKEX_LIST_OF_SECURITIES_ZH_URL, timeout=25)
            wb = openpyxl.load_workbook(io.BytesIO(raw), read_only=True, data_only=True)
            ws = wb.active
            for row in ws.iter_rows(min_row=3, values_only=True):
                if not row or len(row) < 2:
                    continue
                raw_code = str(row[0] or "").strip()
                raw_name = str(row[1] or "").strip()
                if raw_code.isdigit() and raw_name:
                    code5 = raw_code.zfill(5)
                    if code5 not in self._names:
                        self._names[code5] = raw_name
            wb.close()
            self._loaded_xlsx_fallback = True
        except Exception:
            pass
        return self._names


_STOCK_NAME_CACHE = StockNameCache()
_REPORT_DATE_CACHE: Dict[str, Tuple[float, List[str]]] = {}
_DATE_HAS_ROWS_CACHE: Dict[str, Tuple[float, bool]] = {}


def _http_get(url: str, timeout: int = 20) -> bytes:
    req = Request(url, headers={"User-Agent": USER_AGENT})
    with urlopen(req, timeout=timeout) as resp:
        return resp.read()


def _http_head_exists(url: str, timeout: int = 8) -> bool:
    req = Request(url, method="HEAD", headers={"User-Agent": USER_AGENT})
    try:
        with urlopen(req, timeout=timeout) as resp:
            return resp.status == 200
    except (HTTPError, URLError, TimeoutError):
        return False


def _has_buyback_rows(raw_bytes: bytes) -> bool:
    """Return True iff the official HKEX XLS payload contains >=1 buyback data row."""
    if not raw_bytes or len(raw_bytes) < 512:
        return False
    try:
        book = xlrd.open_workbook(file_contents=raw_bytes)
        if book.nsheets == 0:
            return False
        sh = book.sheet_by_index(0)
        header_row_idx: Optional[int] = None
        for r in range(sh.nrows):
            first_cell = str(sh.cell_value(r, 0) or "").strip() if sh.ncols > 0 else ""
            if first_cell.startswith("Company"):
                header_row_idx = r
                break
        data_start_idx = (header_row_idx + 1) if header_row_idx is not None else 0
        for r in range(data_start_idx, sh.nrows):
            if sh.ncols < 9:
                continue
            raw_code_cell = sh.cell_value(r, 1)
            if isinstance(raw_code_cell, float) and raw_code_cell.is_integer():
                code_raw = str(int(raw_code_cell))
            else:
                code_raw = str(raw_code_cell or "").strip()
                if re.fullmatch(r"\d+(?:\.0+)?", code_raw):
                    code_raw = str(int(float(code_raw)))
            tdate_raw = str(sh.cell_value(r, 3) or "").strip()
            if code_raw.isdigit() and DATE_RE.match(tdate_raw):
                return True
        return False
    except Exception:
        return False


def _report_date_has_rows(d: date, today: date) -> bool:
    """Check whether publish date `d` has a valid non-empty HKEX buyback report."""
    iso = d.isoformat()
    now = time.time()
    ttl = 1800.0 if (today - d).days <= 2 else 86400.0
    cached = _DATE_HAS_ROWS_CACHE.get(iso)
    if cached and (now - cached[0]) < ttl:
        return cached[1]

    url = build_report_url(d)
    try:
        raw = _http_get(url, timeout=12)
        has_rows = _has_buyback_rows(raw)
        _DATE_HAS_ROWS_CACHE[iso] = (now, has_rows)
        return has_rows
    except HTTPError as exc:
        if exc.code == 404:
            # Avoid permanently caching today/yesterday in case HKEX hasn't published yet
            if (today - d).days >= 2:
                _DATE_HAS_ROWS_CACHE[iso] = (now, False)
        return False
    except (URLError, TimeoutError, OSError):
        return False


def hkt_today() -> date:
    return datetime.now(HKT).date()


def build_report_url(publish_date: date | str) -> str:
    if isinstance(publish_date, date):
        yyyymmdd = publish_date.strftime("%Y%m%d")
    else:
        yyyymmdd = publish_date.replace("-", "").replace("/", "")
    return HKEX_REPORT_URL_TEMPLATE.format(yyyymmdd=yyyymmdd)


def find_available_publish_dates(limit: int = 12, max_lookback_days: int = 45) -> List[str]:
    """Scan backward from HKT today to find non-empty HKEX Main Board buyback report dates.

    Empty holiday stub `.xls` files (e.g. Hong Kong public holiday templates returning
    HTTP 200 with 0 buyback rows such as SRRPT20261225.xls) are skipped.
    """
    today = hkt_today()
    cache_key = f"{today.isoformat()}:{limit}:{max_lookback_days}"
    now = time.time()
    cached = _REPORT_DATE_CACHE.get(cache_key)
    if cached and (now - cached[0]) < 300:
        return cached[1]

    found: List[str] = []
    for offset in range(max_lookback_days):
        d = today - timedelta(days=offset)
        if d.weekday() >= 5:  # Saturday/Sunday never have Main Board daily reports
            continue
        if _report_date_has_rows(d, today):
            found.append(d.isoformat())
            if len(found) >= limit:
                break

    if found:
        _REPORT_DATE_CACHE[cache_key] = (now, found)
    return found


def find_latest_publish_date(max_lookback_days: int = 15) -> str:
    dates = find_available_publish_dates(limit=1, max_lookback_days=max_lookback_days)
    if not dates:
        raise RuntimeError("無法在最近 15 天內找到港交所官方主板回購報告，請稍後再試。")
    return dates[0]


def _parse_int(val: Any) -> Optional[int]:
    if val is None:
        return None
    if isinstance(val, (int, float)):
        return int(round(val))
    s = str(val).strip().replace(",", "")
    if not s or s == "-":
        return None
    if re.fullmatch(r"-?\d+(?:\.0+)?", s):
        return int(float(s))
    return None


def _parse_float(val: Any) -> Optional[float]:
    if val is None:
        return None
    if isinstance(val, (int, float)):
        return float(val)
    s = str(val).strip().replace(",", "")
    if not s or s == "-":
        return None
    try:
        return float(s)
    except ValueError:
        return None


def _parse_currency_number(val: Any) -> Tuple[str, Optional[float]]:
    if val is None:
        return "", None
    if isinstance(val, (int, float)):
        return "", float(val)
    s = str(val).strip()
    if not s or s == "-":
        return "", None
    m = CURR_NUM_RE.match(s)
    if m:
        curr = m.group(1).upper()
        num_str = m.group(2).replace(",", "")
        num = float(num_str)
        if num.is_integer():
            return curr, int(num)
        return curr, num
    m2 = NUM_RE.match(s)
    if m2:
        num = float(m2.group(1).replace(",", ""))
        if num.is_integer():
            return "", int(num)
        return "", num
    return "", None


def _clean_cell_val(val: Any) -> Any:
    if isinstance(val, str):
        return val if val != "" else None
    return val


def _currency_rank(curr: str) -> Tuple[int, str]:
    c = (curr or "").upper()
    if c == "HKD":
        return (0, c)
    if c == "RMB":
        return (1, c)
    return (2, c)


def parse_official_xls(
    raw_bytes: bytes,
    publish_date: str,
    source_url: str,
    stock_names: Optional[Dict[str, str]] = None,
) -> BuybackReportResult:
    """Parse HKEX official SRRPT*.xls bytes and run complete analysis + QA."""
    sha256_hex = hashlib.sha256(raw_bytes).hexdigest()
    book = xlrd.open_workbook(file_contents=raw_bytes)
    if book.nsheets == 0:
        official_rows: List[List[Any]] = []
        return BuybackReportResult(
            publish_date=publish_date,
            target_trading_date="",
            source_url=source_url,
            raw_bytes=raw_bytes,
            sha256=sha256_hex,
            official_rows=official_rows,
            all_records=[],
            target_records=[],
            late_records=[],
            sorted_by_pct=[],
            sorted_by_amount=[],
            date_distribution={},
            currency_totals={},
            qa={
                "missing_zh_names": 0,
                "high_lt_low_errors": 0,
                "vwap_exception_count": 0,
                "vwap_exception_notes": "無",
                "cancel_treasury_failed": 0,
                "cancel_treasury_checkable": 0,
                "cancel_treasury_blank": 0,
                "pct_format_anomaly": 0,
            },
        )

    caller_provided_names = stock_names is not None
    if stock_names is None:
        stock_names = dict(_STOCK_NAME_CACHE.get_names())

    sh = book.sheet_by_index(0)

    official_rows: List[List[Any]] = []
    for r in range(sh.nrows):
        row_vals = [_clean_cell_val(sh.cell_value(r, c)) for c in range(sh.ncols)]
        official_rows.append(row_vals)

    # Dynamically locate header row (row index 2 in 2024 files, row index 4 in newer files)
    header_row_idx: Optional[int] = None
    for r_idx, row in enumerate(official_rows):
        first_cell = str(row[0] or "").strip() if row else ""
        if first_cell.startswith("Company"):
            header_row_idx = r_idx
            break

    # Detect pre-2024-06-11 (11-column, pre-Treasury-Shares) vs post-2024-06-11 (14-column) schema
    is_legacy_11col = sh.ncols == 11
    if not is_legacy_11col and sh.ncols < 14 and header_row_idx is not None:
        hdr_row = official_rows[header_row_idx]
        col9_hdr = str(hdr_row[9] or "").lower() if len(hdr_row) > 9 else ""
        if "total" not in col9_hdr:
            is_legacy_11col = True

    data_start_idx = (header_row_idx + 1) if header_row_idx is not None else 0

    # Locate data rows (any row with col 3 matching YYYY/MM/DD and numeric stock code)
    parsed_raw: List[Tuple[int, List[Any], str]] = []
    for r_idx in range(data_start_idx, len(official_rows)):
        row = official_rows[r_idx]
        if len(row) < 9:
            continue
        raw_code_cell = row[1]
        if isinstance(raw_code_cell, float) and raw_code_cell.is_integer():
            code_raw = str(int(raw_code_cell))
        else:
            code_raw = str(raw_code_cell or "").strip()
            if re.fullmatch(r"\d+(?:\.0+)?", code_raw):
                code_raw = str(int(float(code_raw)))
        tdate_raw = str(row[3] or "").strip()
        if code_raw.isdigit() and DATE_RE.match(tdate_raw):
            parsed_raw.append((r_idx, row, code_raw.zfill(5)))

    if not parsed_raw:
        return BuybackReportResult(
            publish_date=publish_date,
            target_trading_date="",
            source_url=source_url,
            raw_bytes=raw_bytes,
            sha256=sha256_hex,
            official_rows=official_rows,
            all_records=[],
            target_records=[],
            late_records=[],
            sorted_by_pct=[],
            sorted_by_amount=[],
            date_distribution={},
            currency_totals={},
            qa={
                "missing_zh_names": 0,
                "high_lt_low_errors": 0,
                "vwap_exception_count": 0,
                "vwap_exception_notes": "無",
                "cancel_treasury_failed": 0,
                "cancel_treasury_checkable": 0,
                "cancel_treasury_blank": 0,
                "pct_format_anomaly": 0,
            },
        )

    # Check if any stock codes are missing from stock_names and try official XLSX fallback
    if not caller_provided_names:
        missing_codes = [
            code5 for _, _, code5 in parsed_raw if code5 not in stock_names
        ]
        if missing_codes:
            fallback = _STOCK_NAME_CACHE.fill_missing_from_official_xlsx(missing_codes)
            for code5 in missing_codes:
                if code5 in fallback:
                    stock_names[code5] = fallback[code5]

    min_cols = 11 if is_legacy_11col else 14
    all_records: List[BuybackRecord] = []
    for r_idx, row, code5 in parsed_raw:
        padded = row + [None] * max(0, min_cols - len(row))
        company_en = str(padded[0] or "").strip()
        sec_type = str(padded[2] or "").strip()
        trading_date = str(padded[3] or "").strip()
        shares = _parse_int(padded[4])

        curr_f, high_p = _parse_currency_number(padded[5])
        curr_g, low_p = _parse_currency_number(padded[6])
        curr_h, agg_p = _parse_currency_number(padded[7])
        currency = curr_h or curr_f or curr_g or "HKD"

        # Official HKEX reports emit '-' (or blank) for lowest price on single-price trades
        if low_p is None and high_p is not None:
            low_p = high_p

        method = str(padded[8] or "").strip()
        if is_legacy_11col:
            # Pre-2024-06-11: Treasury shares reform not yet effective
            total_rep = shares
            for_cancel = shares
            for_treasury = 0
            cum_raw = padded[9]
            pct_raw = _parse_float(padded[10])
        else:
            total_rep = _parse_int(padded[9])
            for_cancel = _parse_int(padded[10])
            for_treasury = _parse_int(padded[11])
            cum_raw = padded[12]
            pct_raw = _parse_float(padded[13])

        cum_int = _parse_int(cum_raw)
        if cum_int is not None:
            cum_shares: Any = cum_int
        else:
            cum_str = str(cum_raw or "").strip()
            cum_shares = cum_str if cum_str else None

        cum_pct = round(pct_raw / 100.0, 10) if pct_raw is not None else None

        zh_name = stock_names.get(code5)
        name_matched = bool(zh_name)
        display_name = zh_name if zh_name else company_en

        all_records.append(
            BuybackRecord(
                row_index=r_idx + 1,
                company_en=company_en,
                code=code5,
                name_zh=display_name,
                name_matched=name_matched,
                sec_type=sec_type,
                trading_date=trading_date,
                shares=shares,
                high_price=float(high_p) if high_p is not None else None,
                low_price=float(low_p) if low_p is not None else None,
                aggregate_price=agg_p,
                currency=currency,
                method=method,
                total_repurchased=total_rep,
                for_cancellation=for_cancel,
                for_treasury=for_treasury,
                cumulative_shares=cum_shares,
                cumulative_pct=cum_pct,
            )
        )

    # Date distribution & target trading date (latest trading date present)
    date_counts = Counter(rec.trading_date for rec in all_records)
    date_distribution = dict(sorted(date_counts.items()))
    target_tdate_slash = max(date_distribution.keys())
    target_tdate_iso = target_tdate_slash.replace("/", "-")

    target_records = [r for r in all_records if r.trading_date == target_tdate_slash]
    late_records = [r for r in all_records if r.trading_date != target_tdate_slash]

    # Exact sorting rules matching user's existing monitoring sheets
    sorted_by_pct = sorted(
        target_records,
        key=lambda r: (
            r.cumulative_pct is None,
            -(r.cumulative_pct if r.cumulative_pct is not None else 0.0),
            r.code,
        ),
    )

    sorted_by_amount = sorted(
        target_records,
        key=lambda r: (
            _currency_rank(r.currency),
            -(float(r.aggregate_price) if r.aggregate_price is not None else 0.0),
            r.code,
        ),
    )

    # Currency totals on target trading date
    currency_totals: Dict[str, Dict[str, Any]] = {}
    for curr in sorted({r.currency for r in target_records}, key=_currency_rank):
        curr_rows = [r for r in target_records if r.currency == curr]
        total_amt = round(sum(float(r.aggregate_price or 0) for r in curr_rows), 2)
        total_sh = sum(int(r.shares or 0) for r in curr_rows)
        currency_totals[curr] = {
            "count": len(curr_rows),
            "unique_codes": len({r.code for r in curr_rows}),
            "total_amount": total_amt,
            "total_shares": total_sh,
        }

    # QA verification (identical criteria to user's reference 來源與說明 sheet)
    missing_zh_count = sum(1 for r in target_records if not r.name_matched)
    high_low_err = sum(
        1
        for r in target_records
        if r.high_price is not None and r.low_price is not None and r.high_price < r.low_price
    )

    vwap_exceptions: List[str] = []
    for r in target_records:
        if (
            r.aggregate_price is not None
            and r.shares
            and r.shares > 0
            and r.high_price is not None
            and r.low_price is not None
        ):
            vwap = float(r.aggregate_price) / float(r.shares)
            unit = CURRENCY_ZH.get(r.currency, r.currency)
            if vwap > r.high_price + 1e-9:
                diff = vwap - r.high_price
                vwap_exceptions.append(
                    f"{r.code}{r.name_zh}：官方總代價／股數為{vwap:.7f}{unit}，"
                    f"較官方最高價{r.high_price:g}{unit}高{diff:.7f}{unit}；"
                    "可能包含交易徵費等，保留官方數據並列為QA例外。"
                )
            elif vwap < r.low_price - 1e-9:
                diff = r.low_price - vwap
                vwap_exceptions.append(
                    f"{r.code}{r.name_zh}：官方總代價／股數為{vwap:.7f}{unit}，"
                    f"較官方最低價{r.low_price:g}{unit}低{diff:.7f}{unit}；"
                    "保留官方數據並列為QA例外。"
                )

    cancel_treasury_checkable = 0
    cancel_treasury_failed = 0
    cancel_treasury_blank = 0
    for r in target_records:
        if (
            r.for_cancellation is not None
            and r.for_treasury is not None
            and r.total_repurchased is not None
        ):
            cancel_treasury_checkable += 1
            if r.for_cancellation + r.for_treasury != r.total_repurchased:
                cancel_treasury_failed += 1
        else:
            cancel_treasury_blank += 1

    pct_anomaly = sum(
        1
        for r in target_records
        if r.cumulative_pct is not None and (r.cumulative_pct < 0 or r.cumulative_pct > 1.0)
    )

    qa = {
        "missing_zh_names": missing_zh_count,
        "high_lt_low_errors": high_low_err,
        "vwap_exception_count": len(vwap_exceptions),
        "vwap_exception_notes": "；".join(vwap_exceptions) if vwap_exceptions else "無",
        "cancel_treasury_failed": cancel_treasury_failed,
        "cancel_treasury_checkable": cancel_treasury_checkable,
        "cancel_treasury_blank": cancel_treasury_blank,
        "pct_format_anomaly": pct_anomaly,
    }

    return BuybackReportResult(
        publish_date=publish_date,
        target_trading_date=target_tdate_iso,
        source_url=source_url,
        raw_bytes=raw_bytes,
        sha256=sha256_hex,
        official_rows=official_rows,
        all_records=all_records,
        target_records=target_records,
        late_records=late_records,
        sorted_by_pct=sorted_by_pct,
        sorted_by_amount=sorted_by_amount,
        date_distribution=date_distribution,
        currency_totals=currency_totals,
        qa=qa,
    )


def fetch_and_analyze_report(publish_date: Optional[str] = None) -> BuybackReportResult:
    """Fetch official HKEX Main Board buyback XLS for publish_date (or latest) and analyze."""
    if not publish_date:
        publish_date = find_latest_publish_date()
    else:
        # Normalize YYYYMMDD or YYYY/MM/DD to YYYY-MM-DD
        clean = publish_date.strip().replace("/", "-")
        if len(clean) == 8 and clean.isdigit():
            clean = f"{clean[:4]}-{clean[4:6]}-{clean[6:8]}"
        publish_date = clean

    url = build_report_url(publish_date)
    try:
        raw_bytes = _http_get(url, timeout=20)
    except HTTPError as exc:
        if exc.code == 404:
            raise FileNotFoundError(
                f"登載日 {publish_date} 並無港交所主板回購報告（可能為週末、公眾假期或尚未公佈）。"
            ) from exc
        raise RuntimeError(f"下載港交所官方報告失敗（HTTP {exc.code}）。") from exc

    result = parse_official_xls(raw_bytes=raw_bytes, publish_date=publish_date, source_url=url)
    if not result.all_records:
        raise FileNotFoundError(
            f"登載日 {publish_date} 為港交所公眾假期或無主板回購紀錄（官方檔案含 0 筆數據）。"
        )
    return result


def build_mapping_rows(
    report: BuybackReportResult,
    price_decimals: int = 2,
) -> List[Tuple[str, str, str, str]]:
    """Build Sheet 5 (欄位翻譯對照) rows shared by API and XLSX export."""
    gap_note = (
        "未匹配時保留英文；本輪未有缺口"
        if report.qa["missing_zh_names"] == 0
        else f"未匹配時保留英文；本輪缺口{report.qa['missing_zh_names']}筆"
    )
    price_note = (
        "原幣每股最高價（畫面固定顯示兩位小數，保留底層精度）"
        if price_decimals == 2
        else "原幣每股最高價"
    )
    low_price_note = (
        "原幣每股最低價（畫面固定顯示兩位小數，保留底層精度）"
        if price_decimals == 2
        else "原幣每股最低價"
    )
    return [
        ("A", "累計回購佔授權決議日已發行股本比例", "N欄", "官方百分比除以100後以百分比格式顯示"),
        ("B", "五位文字股號", "B欄", "固定五位文字股號"),
        ("C", "官方核實繁體中文公司名稱", "官方繁中證券名單", gap_note),
        ("D", "回購總代價原幣", "H欄", "按原幣保存精度；畫面以整數千位分隔顯示"),
        ("E", "回購股數", "E欄", "當筆回購股數，不按股號去重"),
        ("F", "最高價", "F欄", price_note),
        ("G", "最低價", "G欄", low_price_note),
        ("H", "幣種", "F／G／H欄貨幣前綴", "HKD、RMB或其他原幣"),
        ("I", "方式", "I欄", "官方回購方式"),
        ("J", "擬註銷", "K欄", "多筆同公司同幣種時，官方只在最後一筆顯示彙總"),
        ("K", "庫存股", "L欄", "多筆同公司同幣種時，官方只在最後一筆顯示彙總"),
        ("L", "授權下累計回購股數", "M欄", "授權下累計回購股數"),
        ("M", "證券類別", "C欄", "證券類別"),
    ]


def build_source_rows(report: BuybackReportResult) -> List[Tuple[str, Any]]:
    """Build Sheet 6 (來源與說明) rows shared by API and XLSX export."""
    source_rows: List[Tuple[str, Any]] = [
        ("官方來源", report.source_url),
        ("登載日", report.publish_date),
        ("目標交易日", report.target_trading_date),
        ("官方原始檔大小（bytes）", len(report.raw_bytes)),
        ("官方原始檔SHA256", report.sha256),
        ("官方全部資料列", len(report.all_records)),
        ("目標交易日紀錄", len(report.target_records)),
        ("目標交易日唯一股號", len({r.code for r in report.target_records})),
        ("補報紀錄", len(report.late_records)),
        ("日期分布", json.dumps(report.date_distribution, ensure_ascii=False, separators=(",", ":"))),
    ]

    # Currency totals rows (always show HKD, RMB if present, plus any other currencies)
    for curr, stats in report.currency_totals.items():
        source_rows.append((f"{curr}回購總代價", stats["total_amount"]))
        source_rows.append((f"{curr}回購股數", stats["total_shares"]))

    source_rows.extend(
        [
            ("繁中名稱缺口", report.qa["missing_zh_names"]),
            ("最高價≥最低價異常", report.qa["high_lt_low_errors"]),
            ("VWAP範圍例外", report.qa["vwap_exception_count"]),
            ("VWAP例外說明", report.qa["vwap_exception_notes"]),
            ("註銷＋庫存核對失敗", report.qa["cancel_treasury_failed"]),
            ("註銷＋庫存可核對紀錄", report.qa["cancel_treasury_checkable"]),
            ("註銷／庫存空白紀錄", report.qa["cancel_treasury_blank"]),
            ("百分比格式異常", report.qa["pct_format_anomaly"]),
            ("分析表欄數", "A:M共13欄；N/O永久取消"),
            ("補報處理", "官方原始資料完整保留；前三張分析表只納入目標交易日。"),
        ]
    )
    return source_rows


def export_analysis_xlsx(
    report: BuybackReportResult,
    price_decimals: int = 2,
) -> bytes:
    """
    Generate the exact 6-sheet Chinese HKEX buyback analysis workbook (.xlsx).

    Matches user's existing monitoring template:
      1. 完整回購資料
      2. 按累計比例排序
      3. 按原幣回購金額排序
      4. 官方原始欄位
      5. 欄位翻譯對照
      6. 來源與說明
    """
    wb = openpyxl.Workbook()
    # Remove default sheet
    wb.remove(wb.active)

    navy_fill = PatternFill(fill_type="solid", start_color="FF1F4E78", end_color="FF1F4E78")
    thin_gray = Side(style="thin", color="FFD9D9D9")
    thin_navy = Side(style="thin", color="FF1F4E78")

    title_font = Font(name="Arial", size=14, bold=True, color="FF1F1F1F")
    subtitle_font = Font(name="Arial", size=10, bold=False, color="FF666666")
    header_font = Font(name="Arial", size=10, bold=True, color="FFFFFFFF")
    data_font = Font(name="Arial", size=10, bold=False, color="FF1F1F1F")
    raw_header_font = Font(name="Arial", size=9, bold=True, color="FFFFFFFF")
    raw_data_font = Font(name="Arial", size=9, bold=False, color="FF1F1F1F")

    price_fmt = "#,##0.00" if price_decimals == 2 else "0.0000"
    col_formats = {
        1: ("0.0000%", "right"),
        2: ("@", "center"),
        3: ("General", None),
        4: ("#,##0", "right"),
        5: ("#,##0", "right"),
        6: (price_fmt, "right"),
        7: (price_fmt, "right"),
        8: ("General", "center"),
        9: ("General", "center"),
        10: ("#,##0", "right"),
        11: ("#,##0", "right"),
        12: ("#,##0", "right"),
        13: ("General", "center"),
    }

    def _build_analysis_sheet(
        sheet_name: str,
        title_text: str,
        records: List[BuybackRecord],
    ) -> None:
        ws = wb.create_sheet(title=sheet_name)
        ws.views.sheetView[0].showGridLines = False
        ws.freeze_panes = "D6"

        for col_idx, width in ANALYSIS_COL_WIDTHS.items():
            ws.column_dimensions[get_column_letter(col_idx)].width = width

        c_title = ws.cell(2, 1, title_text)
        c_title.font = title_font

        c_sub = ws.cell(
            3,
            1,
            f"登載日：{report.publish_date}\u3000目標交易日：{report.target_trading_date}\u3000紀錄：{len(records)}筆",
        )
        c_sub.font = subtitle_font

        ws.row_dimensions[5].height = 44.0
        for col_idx, header in enumerate(ANALYSIS_HEADERS, start=1):
            cell = ws.cell(5, col_idx, header)
            cell.font = header_font
            cell.fill = navy_fill
            cell.alignment = Alignment(horizontal="center", vertical="center", wrap_text=True)
            cell.border = Border(
                top=thin_navy,
                bottom=thin_navy,
                left=thin_navy if col_idx == 1 else None,
                right=thin_navy if col_idx == len(ANALYSIS_HEADERS) else None,
            )

        for offset, rec in enumerate(records):
            row_num = 6 + offset
            values = rec.to_analysis_row()
            for col_idx, val in enumerate(values, start=1):
                cell = ws.cell(row_num, col_idx, val)
                cell.font = data_font
                fmt, h_align = col_formats[col_idx]
                if col_idx == 12 and isinstance(val, str):
                    cell.number_format = "General"
                else:
                    cell.number_format = fmt
                cell.alignment = Alignment(horizontal=h_align, vertical="center")
                cell.border = Border(top=thin_gray, bottom=thin_gray)

    # Sheets 1, 2, 3
    _build_analysis_sheet(
        "完整回購資料",
        "HKEX主板股份回購｜完整回購資料",
        report.target_records,
    )
    _build_analysis_sheet(
        "按累計比例排序",
        "HKEX主板股份回購｜按累計回購比例排序",
        report.sorted_by_pct,
    )
    _build_analysis_sheet(
        "按原幣回購金額排序",
        "HKEX主板股份回購｜按原幣回購金額排序",
        report.sorted_by_amount,
    )

    # Sheet 4: 官方原始欄位
    ws_raw = wb.create_sheet(title="官方原始欄位")
    ws_raw.views.sheetView[0].showGridLines = False
    raw_header_row = 5
    for idx, row_vals in enumerate(report.official_rows):
        first_cell = str(row_vals[0] or "").strip() if row_vals else ""
        if first_cell.startswith("Company"):
            raw_header_row = idx + 1
            break
    ws_raw.freeze_panes = f"A{raw_header_row + 1}"
    for col_idx, width in OFFICIAL_COL_WIDTHS.items():
        ws_raw.column_dimensions[get_column_letter(col_idx)].width = width
    ws_raw.row_dimensions[raw_header_row].height = 95.0

    for r_idx, row_vals in enumerate(report.official_rows, start=1):
        for c_idx, val in enumerate(row_vals, start=1):
            cell = ws_raw.cell(r_idx, c_idx, val)
            if r_idx == raw_header_row:
                cell.font = raw_header_font
                cell.fill = navy_fill
                cell.alignment = Alignment(horizontal="center", vertical="center", wrap_text=True)
            else:
                cell.font = raw_data_font

    # Sheet 5: 欄位翻譯對照
    ws_map = wb.create_sheet(title="欄位翻譯對照")
    ws_map.views.sheetView[0].showGridLines = False
    ws_map.freeze_panes = "A6"
    for col_letter, width in [("A", 12.0), ("B", 30.0), ("C", 27.0), ("D", 58.0)]:
        ws_map.column_dimensions[col_letter].width = width

    ws_map.cell(2, 1, "欄位翻譯對照").font = Font(name="Arial", size=14, bold=True)
    for c_idx, h in enumerate(["分析欄", "中文欄名", "官方原始欄／口徑", "說明"], start=1):
        cell = ws_map.cell(5, c_idx, h)
        cell.font = header_font
        cell.fill = navy_fill
        cell.alignment = Alignment(horizontal="center", vertical="center")

    mapping_rows = build_mapping_rows(report, price_decimals=price_decimals)
    for offset, row_tuple in enumerate(mapping_rows):
        r_num = 6 + offset
        for c_idx, val in enumerate(row_tuple, start=1):
            cell = ws_map.cell(r_num, c_idx, val)
            cell.font = Font(name="Arial", size=10)
            if c_idx == 1:
                cell.alignment = Alignment(horizontal="center")
            elif c_idx == 4:
                cell.alignment = Alignment(wrap_text=True)

    # Sheet 6: 來源與說明
    ws_src = wb.create_sheet(title="來源與說明")
    ws_src.views.sheetView[0].showGridLines = False
    ws_src.freeze_panes = "A6"
    ws_src.column_dimensions["A"].width = 28.0
    ws_src.column_dimensions["B"].width = 92.0

    ws_src.cell(2, 1, "來源與說明").font = Font(name="Arial", size=14, bold=True)
    for c_idx, h in enumerate(["項目", "內容"], start=1):
        cell = ws_src.cell(5, c_idx, h)
        cell.font = header_font
        cell.fill = navy_fill
        cell.alignment = Alignment(horizontal="center")

    source_rows = build_source_rows(report)

    for offset, (k, v) in enumerate(source_rows):
        r_num = 6 + offset
        c1 = ws_src.cell(r_num, 1, k)
        c2 = ws_src.cell(r_num, 2, v)
        c1.font = Font(name="Arial", size=10)
        c2.font = Font(name="Arial", size=10)
        c2.alignment = Alignment(wrap_text=True)

    buf = io.BytesIO()
    wb.save(buf)
    return buf.getvalue()
