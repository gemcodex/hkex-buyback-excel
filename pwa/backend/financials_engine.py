"""
HKEX 5-Year 3-Statement Financials & Live Valuation Engine.

Data sources (all verified reachable, zero auth required):
  1. Eastmoney HK F10 Datacenter Batch API
     - RPT_HKF10_FN_MAININDICATOR  (annual + latest interim / TTM ratios)
     - RPT_HKF10_FN_INCOME_PC      (5-year annual income statement)
     - RPT_HKF10_FN_BALANCE_PC     (5-year annual balance sheet)
     - RPT_HKF10_FN_CASHFLOW_PC    (5-year annual cash flow statement)
     NOTE: Verified empirically across 16 HKEX stocks (incl. HKD-native 00001/
     00016/00388 and USD-native 00005/01299) that Eastmoney HK F10 PC reports
     ALL financial statement amounts (revenue, profit, assets, equity, OCF,
     EPS, BPS, line items) normalized in RMB (CNY), even though MAININDICATOR's
     CURRENCY field reflects the stock's trading currency (typically "HKD").
     TOTAL_MARKET_CAP, HKSK_MARKET_CAP, and DPS_HKD are in HKD.
  2. Tencent Live HK Quotes (https://qt.gtimg.cn/q=hk00700,...)
     Verified field indices (GBK-decoded, ~ delimited):
       [3]=price, [4]=prev_close, [30]=quote_time, [31]=change, [32]=change_pct,
       [33]=day_high, [34]=day_low, [37]=turnover, [39]=pe_static (LYR),
       [44]=hk_mkt_cap_yi, [45]=total_mkt_cap_yi, [47]=div_yield_pct,
       [48]=high_52w, [49]=low_52w, [57]=pe_ttm, [58]=pb,
       [69]=total_shares, [70]=hk_shares, [75]=quote_currency
  3. Live FX rates (https://open.er-api.com/v6/latest/HKD) with safe fallback.

Disk cache lives strictly outside the repo at /tmp/hkex_fin_cache.json.
"""

from __future__ import annotations

import json
import logging
import math
import os
import re
import time
from concurrent.futures import ThreadPoolExecutor, as_completed
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any, Dict, Iterable, List, Optional, Sequence, Tuple
from urllib.error import HTTPError, URLError
from urllib.parse import urlencode
from urllib.request import Request, urlopen

logger = logging.getLogger(__name__)

HKT = timezone(timedelta(hours=8))

EASTMONEY_DATA_URL = "https://datacenter.eastmoney.com/securities/api/data/v1/get"
TENCENT_QUOTE_URL = "https://qt.gtimg.cn/q="
FX_API_URL = "https://open.er-api.com/v6/latest/HKD"

DEFAULT_CACHE_PATH = Path("/tmp/hkex_fin_cache.json")
CACHE_SCHEMA_VERSION = 1

EM_BATCH_SIZE = 10
EM_MAX_WORKERS = 4
EM_PAGE_SIZE = 500
EM_ANNUAL_START_DATE = "2021-01-01"
EM_INTERIM_START_DATE = "2025-06-01"
QUOTE_BATCH_SIZE = 40

DEFAULT_FX_TO_HKD: Dict[str, float] = {
    "HKD": 1.0,
    "RMB": 1.08,
    "CNY": 1.08,
    "USD": 7.78,
    "GBP": 9.85,
    "EUR": 8.25,
}

USER_AGENT = (
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
    "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"
)

CODE_5DIGIT_RE = re.compile(r"^\d{5}$")

# ---------------------------------------------------------------------------
# Simplified -> Hong Kong Traditional Chinese financial terminology dictionary
# ---------------------------------------------------------------------------

ORG_TYPE_S2T: Dict[str, str] = {
    "一般企业": "一般企業",
    "银行": "銀行",
    "保险": "保險",
    "证券": "證券",
    "其他金融": "其他金融",
    "信托": "信託",
    "房地产": "房地產",
    "一般企業": "一般企業",
    "銀行": "銀行",
    "保險": "保險",
    "證券": "證券",
}

FINANCIAL_ORG_TYPES = {"銀行", "保險", "證券", "其他金融", "信託"}

REPORT_TYPE_S2T: Dict[str, str] = {
    "年报": "年報",
    "中报": "中期業績",
    "一季报": "第一季業績",
    "三季报": "第三季業績",
    "季报": "季報",
    "年": "年",
}

TERM_S2T: Dict[str, str] = {
    # General Income Statement
    "营业额": "營業額",
    "其他营业收入": "其他營業收入",
    "营运收入": "營業總收入",
    "营业总收入": "營業總收入",
    "营运支出": "營業成本",
    "营业成本": "營業成本",
    "毛利": "毛利",
    "其他收益": "其他收益",
    "销售及分销费用": "銷售及分銷費用",
    "行政开支": "行政及研發開支",
    "经营溢利": "經營溢利",
    "利息收入": "利息收入",
    "利息支出": "利息支出",
    "融资成本": "融資成本",
    "应占联营公司溢利": "應佔聯營公司溢利",
    "应占合营公司溢利": "應佔合營公司溢利",
    "溢利其他项目": "其他非經營項目",
    "除税前溢利": "除稅前溢利",
    "税项": "所得稅項",
    "持续经营业务税后利润": "持續經營業務稅後溢利",
    "除税后溢利": "除稅後溢利",
    "少数股东损益": "少數股東損益",
    "股东应占溢利": "股東應佔溢利",
    "每股基本盈利": "每股基本盈利",
    "每股摊薄盈利": "每股攤薄盈利",
    "其他全面收益": "其他全面收益",
    "全面收益总额": "全面收益總額",
    "非控股权益应占全面收益总额": "非控股權益應佔全面收益總額",
    "本公司拥有人应占全面收益总额": "本公司擁有人應佔全面收益總額",
    # Bank Income Statement
    "净利息收入": "淨利息收入",
    "手续费及佣金收入": "手續費及佣金收入",
    "手续费及佣金开支": "手續費及佣金開支",
    "手续费及佣金净收入": "手續費及佣金淨收入",
    "其他经营收入": "其他經營收入",
    "指定为以公允价值计量且其变动计入损益的金融工具净收益": "公允價值及交易淨收益",
    "保险业务收入": "保險業務收入",
    "经营收入总额": "經營收入總額",
    "经营收入": "經營收入",
    "其他收入": "其他收入",
    "行政支出": "行政支出",
    "折旧摊销": "折舊及攤銷",
    "折旧和摊销": "折舊及攤銷",
    "员工薪酬": "員工薪酬開支",
    "员工成本": "員工成本",
    "经营支出总额": "經營支出總額",
    "永久资本证券持有人应占溢利": "永久資本證券持有人應佔溢利",
    # Insurance Income Statement
    "毛承保保费及保单费收入": "毛承保保費收入",
    "减:分保费": "減：分保費",
    "净承保保费及保单费收入": "淨承保保費收入",
    "净已赚保费": "淨已賺保費",
    "投资收益": "投資收益",
    "佣金收入": "佣金收入",
    "佣金支出": "佣金支出",
    "赔付支出": "賠付支出",
    "行政及一般费用": "行政及一般費用",
    "其他营业费用": "其他營業費用",
    "提取保险责任准备金": "提取保險責任準備金",
    "投资支出": "投資支出",
    "汇兑损失": "匯兌損失",
    # Balance Sheet
    "物业厂房及设备": "物業、廠房及設備",
    "固定资产": "固定資產",
    "投资物业": "投資物業",
    "无形资产": "無形資產",
    "商誉": "商譽",
    "土地使用权": "土地使用權",
    "在建工程": "在建工程",
    "递延税项资产": "遞延稅項資產",
    "递延所得税资产": "遞延所得稅資產",
    "预付款项": "預付款項",
    "联营公司权益": "聯營公司權益",
    "合营公司权益": "合營公司權益",
    "指定以公允价值记账之金融资产": "以公允價值記賬金融資產",
    "以公允价值计量的金融资产": "以公允價值計量金融資產",
    "中长期存款": "中長期存款",
    "非流动资产合计": "非流動資產合計",
    "存货": "存貨",
    "应收帐款": "應收賬款",
    "应收账款": "應收賬款",
    "预付款按金及其他应收款": "預付款、按金及其他應收款",
    "受限制存款及现金": "受限制存款及現金",
    "现金及等价物": "現金及等價物",
    "现金及现金等价物": "現金及現金等價物",
    "库存现金及短期资金": "庫存現金及短期資金",
    "短期存款": "短期存款",
    "定期存款": "定期存款",
    "流动资产合计": "流動資產合計",
    "总资产": "總資產",
    "应付帐款": "應付賬款",
    "应付账款": "應付賬款",
    "应付票据": "應付票據",
    "应付税项": "應付稅項",
    "应交税金": "應交稅金",
    "融资租赁负债(流动)": "融資租賃負債（流動）",
    "融资租赁负债(非流动)": "融資租賃負債（非流動）",
    "递延收入(流动)": "遞延收入（流動）",
    "递延收入(非流动)": "遞延收入（非流動）",
    "短期贷款": "短期借款",
    "长期贷款": "長期借款",
    "银行贷款及透支": "銀行貸款及透支",
    "长期银行贷款": "長期銀行貸款",
    "可转换票据及债券": "可轉換票據及債券",
    "应付票据(非流动)": "應付票據及債券（非流動）",
    "已发行债券": "已發行債券",
    "借款": "借款",
    "流动负债合计": "流動負債合計",
    "非流动负债合计": "非流動負債合計",
    "净流动资产": "淨流動資產",
    "总负债": "總負債",
    "递延税项负债": "遞延稅項負債",
    "少数股东权益": "少數股東權益",
    "非控股股东权益": "非控股股東權益",
    "净资产": "淨資產",
    "股本": "股本",
    "股本溢价": "股本溢價",
    "保留溢利(累计亏损)": "保留溢利（累計虧損）",
    "其他储备": "其他儲備",
    "储备": "儲備",
    "库存股": "庫存股",
    "股东权益": "歸屬母公司股東權益",
    "归属于母公司股东权益": "歸屬母公司股東權益",
    "股东权益合计": "股東權益合計",
    "总权益": "總權益",
    # Bank / Insurance Balance Sheet
    "交易用途资产": "交易用途資產",
    "客户贷款及其他款项": "客戶貸款及其他款項",
    "客户贷款及垫款净额": "客戶貸款及墊款淨額",
    "证券投资": "證券投資",
    "拆出资金": "拆出資金",
    "客户存款": "客戶存款",
    "客户存款及保证金": "客戶存款及保證金",
    "银行同业及其他金融机构存款(负债)": "銀行同業及其他金融機構存款",
    "交易性金融负债": "交易性金融負債",
    "保险负债": "保險負債",
    "保险合同负债": "保險合約負債",
    "保险合同资产": "保險合約資產",
    "保险准备金": "保險準備金",
    "再保险资产": "再保險資產",
    "卖出回购金融资产": "賣出回購金融資產",
    "预收款项": "預收款項／保證金",
    # Cash Flow Statement
    "除税前溢利(业务利润)": "除稅前溢利",
    "加:折旧及摊销": "折舊及攤銷",
    "加:减值及拨备": "減值及撥備",
    "营运资金变动前经营溢利": "營運資金變動前經營溢利",
    "经营产生现金": "經營產生現金",
    "已付税项": "已付稅項",
    "经营业务现金净额": "經營業務現金淨額",
    "购建固定资产": "購建固定資產",
    "购建无形资产及其他资产": "購建無形及其他資產",
    "收购附属公司": "收購附屬公司",
    "出售附属公司": "出售附屬公司",
    "投资业务现金净额": "投資業務現金淨額",
    "融资前现金净额": "融資前現金淨額",
    "新增借款": "新增借款",
    "偿还借款": "償還借款",
    "发行债券": "發行債券",
    "赎回债券": "贖回債券",
    "发行股份": "發行股份",
    "已付股息(融资)": "已付股息",
    "回购股份": "回購股份現金支出",
    "偿还融资租赁": "償還融資租賃",
    "融资业务现金净额": "融資業務現金淨額",
    "现金净额": "現金及等價物變動淨額",
    "期末现金": "期末現金及等價物",
    "期初现金": "期初現金及等價物",
}

CHAR_S2T = str.maketrans({
    "营": "營", "业": "業", "收": "收", "总": "總", "开": "開", "支": "支",
    "销": "銷", "费": "費", "损": "損", "税": "稅", "后": "後", "东": "東",
    "权": "權", "属": "屬", "应": "應", "占": "佔", "联": "聯", "合": "合",
    "项": "項", "摊": "攤", "净": "淨", "额": "額", "续": "續", "佣": "佣",
    "银": "銀", "行": "行", "险": "險", "证": "證", "券": "券", "计": "計",
    "量": "量", "变": "變", "动": "動", "资": "資", "产": "產", "负": "負",
    "债": "債", "亏": "虧", "厂": "廠", "设": "設", "备": "備", "无": "無",
    "递": "遞", "预": "預", "账": "賬", "帐": "賬", "货": "貨", "款": "款",
    "现": "現", "储": "儲", "贷": "貸", "短": "短", "长": "長", "期": "期",
    "购": "購", "回": "回", "股": "股", "发": "發", "兑": "兌", "赔": "賠",
    "付": "付", "润": "潤", "专": "專", "转": "轉", "换": "換", "誉": "譽",
    "国": "國", "内": "內", "经": "經", "务": "務", "减": "減", "值": "值",
    "拨": "撥", "报": "報", "亿": "億", "万": "萬", "币": "幣", "团": "團",
    "控": "控", "记": "記", "单": "單", "保": "保", "证": "證", "险": "險",
    "卖": "賣", "买": "買", "偿": "償", "还": "還", "租": "租", "赁": "賃",
    "进": "進", "对": "對", "与": "與", "为": "為", "于": "於", "其": "其",
    "他": "他", "体": "體", "华": "華", "广": "廣", "电": "電", "车": "車",
    "港": "港", "铁": "鐵", "陆": "陸", "远": "遠", "海": "海", "网": "網",
})


def to_hk_traditional(text: Optional[str]) -> str:
    """Translate Eastmoney Simplified Chinese financial labels to HK Traditional."""
    if not text:
        return ""
    s = str(text).strip()
    if s in TERM_S2T:
        return TERM_S2T[s]
    for k, v in REPORT_TYPE_S2T.items():
        if k in s:
            s = s.replace(k, v)
    return s.translate(CHAR_S2T)


def normalize_org_type(raw: Optional[str]) -> str:
    """Map Eastmoney ORG_TYPE to clean HK Traditional Chinese label."""
    if not raw:
        return "一般企業"
    s = str(raw).strip()
    return ORG_TYPE_S2T.get(s, to_hk_traditional(s))


def infer_org_type_from_codes(
    income_codes: Iterable[str], balance_codes: Iterable[str]
) -> str:
    """Fallback org-type inference from Eastmoney STD_ITEM_CODE prefix."""
    for c in list(income_codes) + list(balance_codes):
        cs = str(c or "")
        if cs.startswith("001"):
            return "銀行"
        if cs.startswith("002"):
            return "保險"
        if cs.startswith("003"):
            return "證券"
    return "一般企業"


# ---------------------------------------------------------------------------
# Numeric & HTTP utilities
# ---------------------------------------------------------------------------

def _to_float(val: Any) -> Optional[float]:
    if val is None or val == "" or isinstance(val, bool):
        return None
    try:
        f = float(val)
    except (TypeError, ValueError):
        return None
    if math.isnan(f) or math.isinf(f):
        return None
    return f


def _round(val: Optional[float], digits: int = 2) -> Optional[float]:
    if val is None or math.isnan(val) or math.isinf(val):
        return None
    return round(val, digits)


def _round_amt(val: Optional[float]) -> Optional[float]:
    if val is None or math.isnan(val) or math.isinf(val):
        return None
    if abs(val) >= 1000:
        return round(val, 0)
    return round(val, 4)


def _clamp(val: float, lo: float, hi: float) -> float:
    return max(lo, min(hi, val))


def _pct_change(cur: Optional[float], prev: Optional[float]) -> Optional[float]:
    if cur is None or prev is None or prev == 0:
        return None
    return _round((cur - prev) / abs(prev) * 100.0, 2)


def _cagr_pct(
    latest: Optional[float], earliest: Optional[float], span_years: float
) -> Optional[float]:
    if (
        latest is None
        or earliest is None
        or span_years <= 0
        or latest <= 0
        or earliest <= 0
    ):
        return None
    try:
        return _round(((latest / earliest) ** (1.0 / span_years) - 1.0) * 100.0, 2)
    except (ValueError, ZeroDivisionError, OverflowError):
        return None


def _http_get_bytes(
    url: str,
    headers: Optional[Dict[str, str]] = None,
    timeout: int = 20,
    max_retries: int = 3,
    backoff_base: float = 0.8,
) -> bytes:
    hdrs = {"User-Agent": USER_AGENT}
    if headers:
        hdrs.update(headers)
    last_err: Optional[Exception] = None
    for attempt in range(max_retries):
        try:
            req = Request(url, headers=hdrs)
            with urlopen(req, timeout=timeout) as resp:
                return resp.read()
        except HTTPError as exc:
            last_err = exc
            # Do not retry client errors other than 408/429
            if exc.code not in (408, 429, 500, 502, 503, 504):
                raise
        except (URLError, TimeoutError, OSError) as exc:
            last_err = exc
        if attempt + 1 < max_retries:
            sleep_s = backoff_base * (2 ** attempt)
            time.sleep(sleep_s)
    raise RuntimeError(f"GET failed after {max_retries} attempts for {url}: {last_err}")


def _http_get_json(
    url: str,
    headers: Optional[Dict[str, str]] = None,
    timeout: int = 25,
    max_retries: int = 3,
) -> Dict[str, Any]:
    last_err: Optional[Exception] = None
    for attempt in range(max_retries):
        try:
            raw = _http_get_bytes(
                url, headers=headers, timeout=timeout, max_retries=1
            )
            return json.loads(raw.decode("utf-8", errors="replace"))
        except Exception as exc:
            last_err = exc
            if attempt + 1 < max_retries:
                time.sleep(0.8 * (2 ** attempt))
    raise RuntimeError(f"JSON GET failed for {url}: {last_err}")


def _normalize_code(code: str) -> str:
    s = str(code or "").strip().upper()
    if s.endswith(".HK"):
        s = s[:-3]
    if s.isdigit() and len(s) <= 5:
        return s.zfill(5)
    return s


def _chunked(seq: Sequence[str], size: int) -> List[List[str]]:
    return [list(seq[i : i + size]) for i in range(0, len(seq), size)]


# ---------------------------------------------------------------------------
# FX Rates & Tencent Live HK Quotes
# ---------------------------------------------------------------------------

def fetch_fx_to_hkd(timeout: int = 12) -> Dict[str, float]:
    """
    Fetch live FX conversion rates expressed as '1 unit of currency = X HKD'.
    Falls back cleanly to DEFAULT_FX_TO_HKD on any network error.
    """
    fx = dict(DEFAULT_FX_TO_HKD)
    try:
        data = _http_get_json(FX_API_URL, timeout=timeout, max_retries=2)
        rates = data.get("rates") if isinstance(data, dict) else None
        if isinstance(rates, dict):
            for ccy in ("HKD", "CNY", "USD", "GBP", "EUR", "JPY", "SGD"):
                r = _to_float(rates.get(ccy))
                if r and r > 0:
                    fx[ccy] = round(1.0 / r, 6)
            fx["HKD"] = 1.0
            if "CNY" in fx:
                fx["RMB"] = fx["CNY"]
    except Exception as exc:
        logger.warning("FX API fetch failed (%s); using fallback rates.", exc)
    return fx


def _parse_tencent_quote_line(line: str) -> Optional[Dict[str, Any]]:
    if '="' not in line:
        return None
    left, rest = line.split('="', 1)
    payload = rest.rstrip().rstrip('";')
    if not payload:
        return None
    parts = payload.split("~")
    if len(parts) < 46:
        return None

    code_raw = parts[2].strip() if len(parts) > 2 else ""
    if not code_raw:
        # fallback from variable key v_hk00700
        m = re.search(r"hk(\d+)", left)
        code_raw = m.group(1) if m else ""
    code = _normalize_code(code_raw)
    if not code:
        return None

    price = _to_float(parts[3]) if len(parts) > 3 else None
    prev_close = _to_float(parts[4]) if len(parts) > 4 else None
    if (price is None or price <= 0) and prev_close and prev_close > 0:
        price = prev_close

    change = _to_float(parts[31]) if len(parts) > 31 else None
    change_pct = _to_float(parts[32]) if len(parts) > 32 else None
    day_high = _to_float(parts[33]) if len(parts) > 33 else None
    day_low = _to_float(parts[34]) if len(parts) > 34 else None
    volume = _to_float(parts[36]) if len(parts) > 36 else None
    turnover = _to_float(parts[37]) if len(parts) > 37 else None

    # Verified Tencent HK field indices:
    # [39] = LYR/static PE, [44] = HK mkt cap (yi), [45] = total mkt cap (yi),
    # [47] = dividend yield %, [48] = 52W high, [49] = 52W low,
    # [57] = PE TTM, [58] = PB, [69] = total shares, [70] = HK shares, [75] = currency.
    pe_static = _to_float(parts[39]) if len(parts) > 39 else None
    hk_mkt_cap_yi = _to_float(parts[44]) if len(parts) > 44 else None
    total_mkt_cap_yi = _to_float(parts[45]) if len(parts) > 45 else None
    div_yield = _to_float(parts[47]) if len(parts) > 47 else None
    high_52w = _to_float(parts[48]) if len(parts) > 48 else None
    low_52w = _to_float(parts[49]) if len(parts) > 49 else None
    pe_ttm = _to_float(parts[57]) if len(parts) > 57 else None
    pb = _to_float(parts[58]) if len(parts) > 58 else None
    lot_size = _to_float(parts[60]) if len(parts) > 60 else None
    total_shares = _to_float(parts[69]) if len(parts) > 69 else None
    hk_shares = _to_float(parts[70]) if len(parts) > 70 else None
    quote_currency = (parts[75].strip().upper() if len(parts) > 75 and parts[75].strip() else "HKD")
    quote_time = parts[30].strip() if len(parts) > 30 else ""

    if pe_static is not None and pe_static == 0:
        pe_static = None
    if pe_ttm is not None and pe_ttm == 0:
        pe_ttm = None
    if pb is not None and pb == 0:
        pb = None
    if high_52w is not None and high_52w <= 0:
        high_52w = None
    if low_52w is not None and low_52w <= 0:
        low_52w = None
    if div_yield is not None and div_yield < 0:
        div_yield = None
    if hk_mkt_cap_yi is not None and hk_mkt_cap_yi <= 0:
        hk_mkt_cap_yi = None
    if total_mkt_cap_yi is not None and total_mkt_cap_yi <= 0:
        total_mkt_cap_yi = None

    return {
        "code": code,
        "name": parts[1].strip() if len(parts) > 1 else "",
        "name_en": parts[46].strip() if len(parts) > 46 else "",
        "price": price,
        "prev_close": prev_close,
        "change": change,
        "change_pct": change_pct,
        "day_high": day_high if (day_high and day_high > 0) else None,
        "day_low": day_low if (day_low and day_low > 0) else None,
        "volume": volume,
        "turnover": turnover,
        "pe_ttm": pe_ttm,
        "pe_static": pe_static,
        "pb": pb,
        "hk_mkt_cap_yi": hk_mkt_cap_yi,
        "total_mkt_cap_yi": total_mkt_cap_yi,
        "div_yield": div_yield,
        "high_52w": high_52w,
        "low_52w": low_52w,
        "lot_size": int(lot_size) if lot_size else None,
        "total_shares": total_shares if (total_shares and total_shares > 0) else None,
        "hk_shares": hk_shares if (hk_shares and hk_shares > 0) else None,
        "quote_currency": quote_currency,
        "quote_time": quote_time,
    }


def fetch_live_quotes(
    codes: Sequence[str], batch_size: int = QUOTE_BATCH_SIZE, max_workers: int = 4
) -> Dict[str, Dict[str, Any]]:
    """Fetch live HKEX quotes from Tencent qt.gtimg.cn in batches of 40."""
    norm_codes = sorted({_normalize_code(c) for c in codes if CODE_5DIGIT_RE.match(_normalize_code(c))})
    if not norm_codes:
        return {}

    batches = _chunked(norm_codes, batch_size)
    results: Dict[str, Dict[str, Any]] = {}

    def _fetch_batch(batch: List[str]) -> Dict[str, Dict[str, Any]]:
        out: Dict[str, Dict[str, Any]] = {}
        url = TENCENT_QUOTE_URL + ",".join(f"hk{c}" for c in batch)
        try:
            raw = _http_get_bytes(
                url,
                headers={"Referer": "https://gu.qq.com/"},
                timeout=15,
                max_retries=3,
                backoff_base=0.5,
            )
            text = raw.decode("gbk", errors="replace")
            for line in text.splitlines():
                parsed = _parse_tencent_quote_line(line)
                if parsed:
                    out[parsed["code"]] = parsed
        except Exception as exc:
            logger.warning("Tencent quote batch failed (%d codes): %s", len(batch), exc)
        return out

    workers = min(max_workers, max(1, len(batches)))
    if workers == 1:
        for b in batches:
            results.update(_fetch_batch(b))
    else:
        with ThreadPoolExecutor(max_workers=workers) as ex:
            futs = [ex.submit(_fetch_batch, b) for b in batches]
            for fut in as_completed(futs):
                results.update(fut.result())
    return results


# ---------------------------------------------------------------------------
# Eastmoney HK F10 Datacenter Batch Client
# ---------------------------------------------------------------------------

def _eastmoney_query_all_pages(
    report_name: str,
    filter_expr: str,
    page_size: int = EM_PAGE_SIZE,
    sort_columns: str = "REPORT_DATE",
    sort_types: str = "-1",
) -> List[Dict[str, Any]]:
    """Query Eastmoney datacenter and paginate through pageNumber=1..pages."""
    headers = {"Referer": "https://emweb.securities.eastmoney.com/"}
    all_rows: List[Dict[str, Any]] = []
    page = 1
    total_pages = 1
    while page <= total_pages:
        params = {
            "reportName": report_name,
            "columns": "ALL",
            "filter": filter_expr,
            "pageNumber": str(page),
            "pageSize": str(page_size),
            "sortTypes": sort_types,
            "sortColumns": sort_columns,
            "source": "F10",
            "client": "PC",
        }
        url = f"{EASTMONEY_DATA_URL}?{urlencode(params)}"
        data = _http_get_json(url, headers=headers, timeout=25, max_retries=3)
        result = data.get("result") if isinstance(data, dict) else None
        if not result or not isinstance(result, dict):
            break
        rows = result.get("data") or []
        if not isinstance(rows, list) or not rows:
            break
        all_rows.extend(rows)
        if page == 1:
            pages = int(result.get("pages") or 1)
            total_pages = max(1, min(pages, 40))  # defensive cap
        page += 1
    return all_rows


def _build_secucode_filter(secucodes: Sequence[str], extra: str = "") -> str:
    quoted = ",".join(f'"{sc}"' for sc in secucodes)
    return f"(SECUCODE in ({quoted})){extra}"


# Fields retained in disk cache to keep /tmp/hkex_fin_cache.json compact & fast
_MAIN_CACHE_FIELDS = (
    "SECUCODE", "SECURITY_CODE", "REPORT_DATE", "DATE_TYPE_CODE", "REPORT_TYPE",
    "FISCAL_YEAR", "ORG_TYPE", "CURRENCY",
    "OPERATE_INCOME", "OPERATE_INCOME_YOY", "GROSS_PROFIT", "GROSS_PROFIT_YOY",
    "HOLDER_PROFIT", "HOLDER_PROFIT_YOY", "OPERATE_PROFIT", "PRETAX_PROFIT",
    "GROSS_PROFIT_RATIO", "NET_PROFIT_RATIO", "ROE_AVG", "ROE_YEARLY",
    "ROIC_YEARLY", "ROA", "DEBT_ASSET_RATIO",
    "TOTAL_ASSETS", "TOTAL_LIABILITIES", "TOTAL_PARENT_EQUITY",
    "NETCASH_OPERATE", "NETCASH_INVEST", "NETCASH_FINANCE", "END_CASH",
    "BASIC_EPS", "DILUTED_EPS", "EPS_TTM", "BPS", "DIVI_RATIO",
    "DPS_HKD", "DPS_HKD_LY", "DIVIDEND_RATE",
    "TOTAL_MARKET_CAP", "HKSK_MARKET_CAP", "PE_TTM", "PB_TTM",
    "ISSUED_COMMON_SHARES", "HK_COMMON_SHARES",
    "NET_INTEREST_INCOME", "FEE_COMMISSION_INCOME", "PREMIUM_INCOME",
)


def _compact_main_row(row: Dict[str, Any]) -> Dict[str, Any]:
    return {k: row.get(k) for k in _MAIN_CACHE_FIELDS if row.get(k) is not None}


def _compact_stmt_rows(rows: Sequence[Dict[str, Any]]) -> Dict[str, Dict[str, Dict[str, List[Any]]]]:
    """
    Group raw statement rows into:
      {code: {report_date_iso: {std_item_code: [std_item_name, amount]}}}
    """
    grouped: Dict[str, Dict[str, Dict[str, List[Any]]]] = {}
    for r in rows:
        sc = str(r.get("SECUCODE") or "")
        code = _normalize_code(sc or str(r.get("SECURITY_CODE") or ""))
        dt = str(r.get("REPORT_DATE") or "")[:10]
        item_code = str(r.get("STD_ITEM_CODE") or "").strip()
        item_name = str(r.get("STD_ITEM_NAME") or "").strip()
        amt = _to_float(r.get("AMOUNT"))
        if not code or not dt or not item_code or amt is None:
            continue
        by_dt = grouped.setdefault(code, {})
        by_item = by_dt.setdefault(dt, {})
        # Keep first non-null row (Eastmoney sorts newest/primary first)
        if item_code not in by_item:
            by_item[item_code] = [item_name, amt]
    return grouped


def _fetch_eastmoney_batch(batch_codes: List[str]) -> Dict[str, Dict[str, Any]]:
    secucodes = [f"{c}.HK" for c in batch_codes]
    out: Dict[str, Dict[str, Any]] = {
        c: {
            "main_annual": [],
            "main_recent": [],
            "income": {},
            "balance": {},
            "cashflow": {},
        }
        for c in batch_codes
    }

    annual_extra = f'(DATE_TYPE_CODE="001")(REPORT_DATE>=\'{EM_ANNUAL_START_DATE}\')'
    recent_extra = f"(REPORT_DATE>='{EM_INTERIM_START_DATE}')"

    # 1. Main indicator (annual)
    had_error = False
    try:
        rows = _eastmoney_query_all_pages(
            "RPT_HKF10_FN_MAININDICATOR",
            _build_secucode_filter(secucodes, annual_extra),
        )
        seen_dt: Dict[str, set] = {}
        for r in rows:
            c = _normalize_code(str(r.get("SECUCODE") or r.get("SECURITY_CODE") or ""))
            dt = str(r.get("REPORT_DATE") or "")[:10]
            if c in out and dt and dt not in seen_dt.setdefault(c, set()):
                seen_dt[c].add(dt)
                out[c]["main_annual"].append(_compact_main_row(r))
    except Exception as exc:
        had_error = True
        logger.warning("Eastmoney MAININDICATOR(annual) failed for %s: %s", batch_codes[:3], exc)

    # 2. Main indicator (recent interim / TTM)
    try:
        rows = _eastmoney_query_all_pages(
            "RPT_HKF10_FN_MAININDICATOR",
            _build_secucode_filter(secucodes, recent_extra),
        )
        seen_rec: Dict[str, set] = {}
        for r in rows:
            c = _normalize_code(str(r.get("SECUCODE") or r.get("SECURITY_CODE") or ""))
            dt = str(r.get("REPORT_DATE") or "")[:10]
            dtype = str(r.get("DATE_TYPE_CODE") or "")
            key = (dt, dtype)
            if c in out and dt and key not in seen_rec.setdefault(c, set()):
                seen_rec[c].add(key)
                out[c]["main_recent"].append(_compact_main_row(r))
    except Exception as exc:
        had_error = True
        logger.warning("Eastmoney MAININDICATOR(recent) failed for %s: %s", batch_codes[:3], exc)

    # 3. Income, Balance, Cashflow annual statements
    for field, report_name in (
        ("income", "RPT_HKF10_FN_INCOME_PC"),
        ("balance", "RPT_HKF10_FN_BALANCE_PC"),
        ("cashflow", "RPT_HKF10_FN_CASHFLOW_PC"),
    ):
        try:
            rows = _eastmoney_query_all_pages(
                report_name,
                _build_secucode_filter(secucodes, annual_extra),
            )
            grouped = _compact_stmt_rows(rows)
            for c, dt_map in grouped.items():
                if c in out:
                    out[c][field] = dt_map
        except Exception as exc:
            had_error = True
            logger.warning("Eastmoney %s failed for %s: %s", report_name, batch_codes[:3], exc)

    if had_error:
        for payload in out.values():
            payload["_partial_error"] = True

    return out


# ---------------------------------------------------------------------------
# Disk cache (/tmp/hkex_fin_cache.json)
# ---------------------------------------------------------------------------

def load_fin_cache(cache_path: Path = DEFAULT_CACHE_PATH) -> Dict[str, Any]:
    if not cache_path.exists():
        return {"version": CACHE_SCHEMA_VERSION, "stocks": {}}
    try:
        with cache_path.open("r", encoding="utf-8") as fh:
            data = json.load(fh)
        if not isinstance(data, dict) or data.get("version") != CACHE_SCHEMA_VERSION:
            return {"version": CACHE_SCHEMA_VERSION, "stocks": {}}
        if not isinstance(data.get("stocks"), dict):
            data["stocks"] = {}
        return data
    except Exception as exc:
        logger.warning("Failed reading financial cache %s: %s", cache_path, exc)
        return {"version": CACHE_SCHEMA_VERSION, "stocks": {}}


def save_fin_cache(cache_data: Dict[str, Any], cache_path: Path = DEFAULT_CACHE_PATH) -> None:
    try:
        cache_path.parent.mkdir(parents=True, exist_ok=True)
        tmp_path = cache_path.with_suffix(".tmp")
        with tmp_path.open("w", encoding="utf-8") as fh:
            json.dump(cache_data, fh, ensure_ascii=False, separators=(",", ":"))
        os.replace(tmp_path, cache_path)
    except Exception as exc:
        logger.warning("Failed writing financial cache %s: %s", cache_path, exc)


def _is_cache_fresh(entry: Optional[Dict[str, Any]], max_age_days: float, now_ts: float) -> bool:
    if not entry or not isinstance(entry, dict):
        return False
    fetched_ts = _to_float(entry.get("fetched_ts"))
    if fetched_ts is None:
        return False
    age_days = (now_ts - fetched_ts) / 86400.0
    if age_days > max_age_days:
        return False
    if entry.get("_partial_error"):
        return False
    # Treat entries that have neither annual main nor statement rows as stale after 1 day
    has_data = bool(
        entry.get("main_annual")
        or entry.get("income")
        or entry.get("balance")
        or entry.get("cashflow")
    )
    if not has_data and age_days > 1.0:
        return False
    return True


def fetch_eastmoney_financials(
    codes: Sequence[str],
    cache_path: Path = DEFAULT_CACHE_PATH,
    max_age_days: float = 7.0,
    force_refresh: bool = False,
    batch_size: int = EM_BATCH_SIZE,
    max_workers: int = EM_MAX_WORKERS,
) -> Dict[str, Dict[str, Any]]:
    """
    Fetch Eastmoney 3Y 3-statement + main indicator data for `codes`, using
    /tmp/hkex_fin_cache.json for incremental refresh.
    """
    norm_codes = sorted({_normalize_code(c) for c in codes if CODE_5DIGIT_RE.match(_normalize_code(c))})
    cache = load_fin_cache(cache_path)
    cached_stocks: Dict[str, Dict[str, Any]] = cache.get("stocks", {})
    now_ts = time.time()

    to_fetch: List[str] = []
    for c in norm_codes:
        if force_refresh or not _is_cache_fresh(cached_stocks.get(c), max_age_days, now_ts):
            to_fetch.append(c)

    if to_fetch:
        batches = _chunked(to_fetch, max(1, batch_size))
        workers = min(max(1, max_workers), len(batches))
        fetched_count = 0
        completed_batches = 0
        with ThreadPoolExecutor(max_workers=workers) as ex:
            futs = {ex.submit(_fetch_eastmoney_batch, b): b for b in batches}
            for fut in as_completed(futs):
                completed_batches += 1
                batch_data = fut.result()
                ts_now = time.time()
                for c, payload in batch_data.items():
                    is_partial = bool(payload.pop("_partial_error", False))
                    has_any = bool(
                        payload.get("main_annual")
                        or payload.get("main_recent")
                        or payload.get("income")
                        or payload.get("balance")
                        or payload.get("cashflow")
                    )
                    # Do not clobber good cached data if a transient error returned empty/partial
                    if is_partial and c in cached_stocks:
                        continue
                    if has_any or c not in cached_stocks:
                        if is_partial:
                            payload["_partial_error"] = True
                        else:
                            payload["fetched_ts"] = ts_now
                            payload["fetched_at"] = datetime.now(HKT).isoformat(timespec="seconds")
                        cached_stocks[c] = payload
                        fetched_count += 1
                if completed_batches % 10 == 0 or completed_batches == len(batches):
                    cache["stocks"] = cached_stocks
                    cache["updated_at"] = datetime.now(HKT).isoformat(timespec="seconds")
                    save_fin_cache(cache, cache_path)
                    logger.info(
                        "Eastmoney progress: %d/%d batches (%d refreshed)",
                        completed_batches,
                        len(batches),
                        fetched_count,
                    )
        logger.info(
            "Eastmoney fetch complete: %d refreshed, %d from cache (%d total requested).",
            fetched_count,
            len(norm_codes) - len(to_fetch),
            len(norm_codes),
        )

    return {c: cached_stocks[c] for c in norm_codes if c in cached_stocks}


# ---------------------------------------------------------------------------
# Statement row extraction specs (supporting 一般企業 / 銀行 / 保險 / 證券)
# ---------------------------------------------------------------------------

def _get_item(stmt_dt: Dict[str, List[Any]], *codes: str) -> Optional[float]:
    for c in codes:
        v = stmt_dt.get(c)
        if v is not None:
            return _to_float(v[1])
    return None


def _sum_items(stmt_dt: Dict[str, List[Any]], *codes: str) -> Optional[float]:
    found = False
    total = 0.0
    for c in codes:
        v = stmt_dt.get(c)
        if v is not None:
            fv = _to_float(v[1])
            if fv is not None:
                total += fv
                found = True
    return total if found else None


def _make_statement_row(
    key: str,
    label: str,
    display_years: List[str],
    raw_by_year: Dict[str, Optional[float]],
    all_years_desc: List[str],
    is_bold: bool = False,
    is_pct: bool = False,
) -> Optional[Dict[str, Any]]:
    # Skip rows that have zero data across all displayed years
    if not any(raw_by_year.get(y) is not None for y in display_years):
        return None
    values: Dict[str, Optional[float]] = {}
    yoy: Dict[str, Optional[float]] = {}
    for y in display_years:
        cur = raw_by_year.get(y)
        values[y] = _round(cur, 2) if is_pct else _round_amt(cur)
        # Find prior annual period in all_years_desc (sorted newest -> oldest)
        prev: Optional[float] = None
        if y in all_years_desc:
            idx = all_years_desc.index(y)
            if idx + 1 < len(all_years_desc):
                prev = raw_by_year.get(all_years_desc[idx + 1])
        if cur is not None and prev is not None:
            if is_pct:
                yoy[y] = _round(cur - prev, 2)
            else:
                yoy[y] = _pct_change(cur, prev)
        else:
            yoy[y] = None
    return {
        "label": label,
        "key": key,
        "is_bold": is_bold,
        "is_pct": is_pct,
        "values": values,
        "yoy": yoy,
    }


def _build_income_rows(
    org_type: str,
    display_years: List[str],
    all_years_desc: List[str],
    income_map: Dict[str, Dict[str, List[Any]]],
    main_map: Dict[str, Dict[str, Any]],
) -> List[Dict[str, Any]]:
    def _val_map(fn) -> Dict[str, Optional[float]]:
        return {y: fn(income_map.get(y, {}), main_map.get(y, {})) for y in all_years_desc}

    def _rev(inc: Dict, mn: Dict) -> Optional[float]:
        return _get_item(inc, "004001999", "004001001", "001003999", "002003999", "003003999") or _to_float(mn.get("OPERATE_INCOME"))

    def _np(inc: Dict, mn: Dict) -> Optional[float]:
        return _get_item(inc, "004025002", "001025002", "002014002", "003015002") or _to_float(mn.get("HOLDER_PROFIT"))

    def _net_margin(inc: Dict, mn: Dict) -> Optional[float]:
        nm = _to_float(mn.get("NET_PROFIT_RATIO"))
        if nm is not None:
            return nm
        rev = _rev(inc, mn)
        npt = _get_item(inc, "004012999", "001012999", "002013999", "003012999") or _np(inc, mn)
        if rev and rev > 0 and npt is not None:
            return npt / rev * 100.0
        return None

    if org_type == "銀行":
        specs = [
            ("interest_income", "利息收入", False, False, lambda i, m: _get_item(i, "001001001")),
            ("interest_expense", "利息支出", False, False, lambda i, m: _get_item(i, "001001002")),
            ("net_interest_income", "淨利息收入", True, False, lambda i, m: _get_item(i, "001001999") or _to_float(m.get("NET_INTEREST_INCOME"))),
            ("fee_income", "手續費及佣金淨收入", False, False, lambda i, m: _get_item(i, "001002999") or _to_float(m.get("FEE_COMMISSION_INCOME"))),
            ("trading_fv_gain", "公允價值及交易淨收益", False, False, lambda i, m: _get_item(i, "001003007")),
            ("revenue", "經營收入總額", True, False, _rev),
            ("staff_cost", "員工薪酬開支", False, False, lambda i, m: _get_item(i, "001005003")),
            ("admin_expense", "行政支出", False, False, lambda i, m: _get_item(i, "001005001")),
            ("operating_expense", "經營支出總額", False, False, lambda i, m: _get_item(i, "001005999")),
            ("operating_profit", "經營溢利", True, False, lambda i, m: _get_item(i, "001010999") or _to_float(m.get("OPERATE_PROFIT"))),
            ("associates_profit", "應佔聯營公司溢利", False, False, lambda i, m: _get_item(i, "001011001")),
            ("pretax_profit", "除稅前溢利", True, False, lambda i, m: _get_item(i, "001011999") or _to_float(m.get("PRETAX_PROFIT"))),
            ("tax", "所得稅項", False, False, lambda i, m: _get_item(i, "001012001")),
            ("net_profit_total", "除稅後溢利", False, False, lambda i, m: _get_item(i, "001012999")),
            ("minority_interest", "少數股東損益", False, False, lambda i, m: _get_item(i, "001025001")),
            ("net_profit", "股東應佔溢利", True, False, _np),
            ("net_margin", "淨利率 (%)", False, True, _net_margin),
            ("eps_basic", "每股基本盈利", False, False, lambda i, m: _get_item(i, "001027002") or _to_float(m.get("BASIC_EPS"))),
            ("eps_diluted", "每股攤薄盈利", False, False, lambda i, m: _get_item(i, "001027003") or _to_float(m.get("DILUTED_EPS"))),
        ]
    elif org_type == "保險":
        specs = [
            ("gross_premium", "毛承保保費收入", False, False, lambda i, m: _get_item(i, "002001001") or _to_float(m.get("PREMIUM_INCOME"))),
            ("net_premium", "淨已賺保費", True, False, lambda i, m: _get_item(i, "002002999", "002001999")),
            ("investment_income", "投資收益", False, False, lambda i, m: _get_item(i, "002003001")),
            ("interest_income", "利息收入", False, False, lambda i, m: _get_item(i, "002003004")),
            ("commission_income", "佣金收入", False, False, lambda i, m: _get_item(i, "002003003")),
            ("revenue", "經營收入總額", True, False, _rev),
            ("claims_expense", "賠付支出", False, False, lambda i, m: _get_item(i, "002007001")),
            ("interest_expense", "利息支出", False, False, lambda i, m: _get_item(i, "002007007")),
            ("operating_expense", "經營支出總額", False, False, lambda i, m: _get_item(i, "002007999")),
            ("operating_profit", "經營溢利", True, False, lambda i, m: _get_item(i, "002010999") or _to_float(m.get("OPERATE_PROFIT"))),
            ("associates_profit", "應佔聯營公司溢利", False, False, lambda i, m: _get_item(i, "002011001")),
            ("pretax_profit", "除稅前溢利", True, False, lambda i, m: _get_item(i, "002011999") or _to_float(m.get("PRETAX_PROFIT"))),
            ("tax", "所得稅項", False, False, lambda i, m: _get_item(i, "002012001")),
            ("net_profit_total", "除稅後溢利", False, False, lambda i, m: _get_item(i, "002013999")),
            ("minority_interest", "少數股東損益", False, False, lambda i, m: _get_item(i, "002014001")),
            ("net_profit", "股東應佔溢利", True, False, _np),
            ("net_margin", "淨利率 (%)", False, True, _net_margin),
            ("eps_basic", "每股基本盈利", False, False, lambda i, m: _get_item(i, "002027002") or _to_float(m.get("BASIC_EPS"))),
            ("eps_diluted", "每股攤薄盈利", False, False, lambda i, m: _get_item(i, "002027003") or _to_float(m.get("DILUTED_EPS"))),
        ]
    elif org_type == "證券":
        specs = [
            ("core_revenue", "經營收入", False, False, lambda i, m: _get_item(i, "003001999")),
            ("other_income", "其他收入", False, False, lambda i, m: _get_item(i, "003002001")),
            ("revenue", "經營收入總額", True, False, _rev),
            ("staff_cost", "員工成本", False, False, lambda i, m: _get_item(i, "003007003")),
            ("depreciation", "折舊及攤銷", False, False, lambda i, m: _get_item(i, "003007004")),
            ("operating_expense", "經營支出總額", False, False, lambda i, m: _get_item(i, "003007999")),
            ("operating_profit", "經營溢利", True, False, lambda i, m: _get_item(i, "003010999") or _to_float(m.get("OPERATE_PROFIT"))),
            ("associates_profit", "應佔聯營／合營溢利", False, False, lambda i, m: _sum_items(i, "003011001", "003011002")),
            ("finance_cost", "融資成本", False, False, lambda i, m: _get_item(i, "003011006")),
            ("pretax_profit", "除稅前溢利", True, False, lambda i, m: _get_item(i, "003011999") or _to_float(m.get("PRETAX_PROFIT"))),
            ("tax", "所得稅項", False, False, lambda i, m: _get_item(i, "003012001")),
            ("net_profit_total", "除稅後溢利", False, False, lambda i, m: _get_item(i, "003012999")),
            ("minority_interest", "少數股東損益", False, False, lambda i, m: _get_item(i, "003015001")),
            ("net_profit", "股東應佔溢利", True, False, _np),
            ("net_margin", "淨利率 (%)", False, True, _net_margin),
            ("eps_basic", "每股基本盈利", False, False, lambda i, m: _get_item(i, "003027002") or _to_float(m.get("BASIC_EPS"))),
            ("eps_diluted", "每股攤薄盈利", False, False, lambda i, m: _get_item(i, "003027003") or _to_float(m.get("DILUTED_EPS"))),
        ]
    else:
        def _gross_margin(inc: Dict, mn: Dict) -> Optional[float]:
            gm = _to_float(mn.get("GROSS_PROFIT_RATIO"))
            if gm is not None:
                return gm
            rev = _rev(inc, mn)
            gp = _get_item(inc, "004007999") or _to_float(mn.get("GROSS_PROFIT"))
            if rev and rev > 0 and gp is not None:
                return gp / rev * 100.0
            return None

        specs = [
            ("revenue", "營業總收入", True, False, _rev),
            ("cost_of_revenue", "營業成本", False, False, lambda i, m: _get_item(i, "004005001")),
            ("gross_profit", "毛利", True, False, lambda i, m: _get_item(i, "004007999") or _to_float(m.get("GROSS_PROFIT"))),
            ("gross_margin", "毛利率 (%)", False, True, _gross_margin),
            ("selling_expense", "銷售及分銷費用", False, False, lambda i, m: _get_item(i, "004010003")),
            ("admin_expense", "行政及研發開支", False, False, lambda i, m: _get_item(i, "004010004")),
            ("operating_profit", "經營溢利", True, False, lambda i, m: _get_item(i, "004010999") or _to_float(m.get("OPERATE_PROFIT"))),
            ("interest_income", "利息收入", False, False, lambda i, m: _get_item(i, "004011200")),
            ("finance_cost", "融資成本", False, False, lambda i, m: _get_item(i, "004011201")),
            ("associates_profit", "應佔聯營及合營溢利", False, False, lambda i, m: _sum_items(i, "004011202", "004011203")),
            ("pretax_profit", "除稅前溢利", True, False, lambda i, m: _get_item(i, "004011999") or _to_float(m.get("PRETAX_PROFIT"))),
            ("tax", "所得稅項", False, False, lambda i, m: _get_item(i, "004012001")),
            ("net_profit_total", "除稅後溢利", False, False, lambda i, m: _get_item(i, "004012999")),
            ("minority_interest", "少數股東損益", False, False, lambda i, m: _get_item(i, "004025001")),
            ("net_profit", "股東應佔溢利", True, False, _np),
            ("net_margin", "淨利率 (%)", False, True, _net_margin),
            ("eps_basic", "每股基本盈利", False, False, lambda i, m: _get_item(i, "004027002") or _to_float(m.get("BASIC_EPS"))),
            ("eps_diluted", "每股攤薄盈利", False, False, lambda i, m: _get_item(i, "004027003") or _to_float(m.get("DILUTED_EPS"))),
        ]

    rows: List[Dict[str, Any]] = []
    for key, label, is_bold, is_pct, fn in specs:
        row = _make_statement_row(key, label, display_years, _val_map(fn), all_years_desc, is_bold, is_pct)
        if row:
            rows.append(row)
    return rows


def _extract_cash_rmb(bal: Dict[str, List[Any]], mn: Dict[str, Any], org_type: str) -> Optional[float]:
    if org_type == "銀行":
        return _get_item(bal, "001001001") or _to_float(mn.get("END_CASH"))
    if org_type == "保險":
        return _sum_items(bal, "002001001", "002001019") or _to_float(mn.get("END_CASH"))
    if org_type == "證券":
        return _get_item(bal, "003002010") or _to_float(mn.get("END_CASH"))
    # General enterprise: include unrestricted cash & equivalents + short/mid-long term deposits
    # (critical for HK tech like 00700 and 01810 holding large term deposit balances)
    c = _sum_items(bal, "004002010", "004002011", "004001030")
    if c is not None:
        return c
    return _to_float(mn.get("END_CASH"))


def _extract_debt_rmb(bal: Dict[str, List[Any]], org_type: str) -> Optional[float]:
    if org_type == "銀行":
        return _get_item(bal, "001002009")
    if org_type == "保險":
        return _sum_items(bal, "002002008", "002002013")
    if org_type == "證券":
        return _sum_items(bal, "003007010", "003007006", "003015001", "003015005")
    # General enterprise interest-bearing debt:
    # ST loans + ST notes + ST lease + LT loans + convertible bonds + LT notes + LT lease
    return _sum_items(
        bal,
        "004011010", "004011002", "004011006",
        "004020001", "004020007", "004020018", "004020005",
    )


def _extract_minority_equity_rmb(bal: Dict[str, List[Any]], org_type: str) -> float:
    val = _get_item(bal, "004027999", "001003001", "002003001", "003021001")
    return val if (val and val > 0) else 0.0


def _build_balance_rows(
    org_type: str,
    display_years: List[str],
    all_years_desc: List[str],
    bal_map: Dict[str, Dict[str, List[Any]]],
    main_map: Dict[str, Dict[str, Any]],
) -> List[Dict[str, Any]]:
    def _val_map(fn) -> Dict[str, Optional[float]]:
        return {y: fn(bal_map.get(y, {}), main_map.get(y, {})) for y in all_years_desc}

    def _debt_ratio(b: Dict, m: Dict) -> Optional[float]:
        dr = _to_float(m.get("DEBT_ASSET_RATIO"))
        if dr is not None:
            return dr
        ta = _get_item(b, "004009999", "001001999", "002001999", "003005999") or _to_float(m.get("TOTAL_ASSETS"))
        tl = _get_item(b, "004025999", "001002999", "002002999", "003019999") or _to_float(m.get("TOTAL_LIABILITIES"))
        if ta and ta > 0 and tl is not None:
            return tl / ta * 100.0
        return None

    if org_type == "銀行":
        specs = [
            ("cash", "庫存現金及短期資金", True, False, lambda b, m: _get_item(b, "001001001")),
            ("interbank_assets", "拆出資金", False, False, lambda b, m: _get_item(b, "001001021")),
            ("loans", "客戶貸款及其他款項", True, False, lambda b, m: _get_item(b, "001001007")),
            ("investments", "證券投資", False, False, lambda b, m: _get_item(b, "001001010")),
            ("trading_assets", "交易用途資產", False, False, lambda b, m: _get_item(b, "001001004")),
            ("fv_assets", "公允價值金融資產", False, False, lambda b, m: _get_item(b, "001001005")),
            ("total_assets", "總資產", True, False, lambda b, m: _get_item(b, "001001999") or _to_float(m.get("TOTAL_ASSETS"))),
            ("deposits", "客戶存款", True, False, lambda b, m: _get_item(b, "001002001")),
            ("interbank_deposits", "銀行同業存款", False, False, lambda b, m: _get_item(b, "001002002")),
            ("bonds_issued", "已發行債券", False, False, lambda b, m: _get_item(b, "001002009")),
            ("insurance_liabilities", "保險負債", False, False, lambda b, m: _get_item(b, "001002018")),
            ("total_liabilities", "總負債", True, False, lambda b, m: _get_item(b, "001002999") or _to_float(m.get("TOTAL_LIABILITIES"))),
            ("equity", "歸屬母公司股東權益", True, False, lambda b, m: _get_item(b, "001009999") or _to_float(m.get("TOTAL_PARENT_EQUITY"))),
            ("total_equity", "股東權益合計", False, False, lambda b, m: _get_item(b, "001011999")),
            ("debt_asset_ratio", "資產負債率 (%)", False, True, _debt_ratio),
            ("bps", "每股淨資產", False, False, lambda b, m: _to_float(m.get("BPS"))),
        ]
    elif org_type == "保險":
        specs = [
            ("cash", "現金及現金等價物", True, False, lambda b, m: _get_item(b, "002001001")),
            ("term_deposits", "定期存款", False, False, lambda b, m: _get_item(b, "002001019")),
            ("fv_assets", "公允價值金融資產", True, False, lambda b, m: _get_item(b, "002001024")),
            ("loans", "客戶貸款及墊款淨額", False, False, lambda b, m: _get_item(b, "002001008")),
            ("reinsurance_assets", "再保險資產", False, False, lambda b, m: _get_item(b, "002001012")),
            ("investment_property", "投資物業", False, False, lambda b, m: _get_item(b, "002001025")),
            ("total_assets", "總資產", True, False, lambda b, m: _get_item(b, "002001999") or _to_float(m.get("TOTAL_ASSETS"))),
            ("insurance_liabilities", "保險合約負債", True, False, lambda b, m: _get_item(b, "002002001")),
            ("customer_deposits", "客戶存款及保證金", False, False, lambda b, m: _get_item(b, "002002018")),
            ("borrowings", "借款", False, False, lambda b, m: _get_item(b, "002002008")),
            ("repo_liabilities", "賣出回購金融資產", False, False, lambda b, m: _get_item(b, "002002013")),
            ("total_liabilities", "總負債", True, False, lambda b, m: _get_item(b, "002002999") or _to_float(m.get("TOTAL_LIABILITIES"))),
            ("equity", "歸屬母公司股東權益", True, False, lambda b, m: _get_item(b, "002009999") or _to_float(m.get("TOTAL_PARENT_EQUITY"))),
            ("total_equity", "股東權益合計", False, False, lambda b, m: _get_item(b, "002011999")),
            ("debt_asset_ratio", "資產負債率 (%)", False, True, _debt_ratio),
            ("bps", "每股淨資產", False, False, lambda b, m: _to_float(m.get("BPS"))),
        ]
    elif org_type == "證券":
        specs = [
            ("cash", "現金及等價物", True, False, lambda b, m: _get_item(b, "003002010")),
            ("accounts_receivable", "應收賬款", False, False, lambda b, m: _get_item(b, "003002003")),
            ("fv_assets_current", "流動公允價值金融資產", False, False, lambda b, m: _get_item(b, "003002014")),
            ("current_assets", "流動資產合計", True, False, lambda b, m: _get_item(b, "003002999")),
            ("non_current_assets", "非流動資產合計", False, False, lambda b, m: _get_item(b, "003001999")),
            ("total_assets", "總資產", True, False, lambda b, m: _get_item(b, "003005999") or _to_float(m.get("TOTAL_ASSETS"))),
            ("accounts_payable", "應付賬款", False, False, lambda b, m: _get_item(b, "003007001")),
            ("client_advances", "預收款項／保證金", False, False, lambda b, m: _get_item(b, "003007009")),
            ("current_liabilities", "流動負債合計", True, False, lambda b, m: _get_item(b, "003007999")),
            ("non_current_liabilities", "非流動負債合計", False, False, lambda b, m: _get_item(b, "003015999")),
            ("total_liabilities", "總負債", True, False, lambda b, m: _get_item(b, "003019999") or _to_float(m.get("TOTAL_LIABILITIES"))),
            ("equity", "歸屬母公司股東權益", True, False, lambda b, m: _get_item(b, "003025999") or _to_float(m.get("TOTAL_PARENT_EQUITY"))),
            ("total_equity", "股東權益合計", False, False, lambda b, m: _get_item(b, "003029999")),
            ("debt_asset_ratio", "資產負債率 (%)", False, True, _debt_ratio),
            ("bps", "每股淨資產", False, False, lambda b, m: _to_float(m.get("BPS"))),
        ]
    else:
        specs = [
            ("cash", "現金及等價物", True, False, lambda b, m: _get_item(b, "004002010") or _to_float(m.get("END_CASH"))),
            ("short_term_deposits", "短期存款", False, False, lambda b, m: _get_item(b, "004002011")),
            ("accounts_receivable", "應收賬款", False, False, lambda b, m: _get_item(b, "004002003")),
            ("inventory", "存貨", False, False, lambda b, m: _get_item(b, "004002001")),
            ("current_assets", "流動資產合計", True, False, lambda b, m: _get_item(b, "004002999")),
            ("ppe", "物業、廠房及設備", False, False, lambda b, m: _get_item(b, "004001002")),
            ("intangibles", "無形資產及商譽", False, False, lambda b, m: _sum_items(b, "004001004", "004001005")),
            ("associates", "聯營及合營公司權益", False, False, lambda b, m: _sum_items(b, "004001013", "004001016")),
            ("long_term_deposits", "中長期存款", False, False, lambda b, m: _get_item(b, "004001030")),
            ("non_current_assets", "非流動資產合計", False, False, lambda b, m: _get_item(b, "004001999")),
            ("total_assets", "總資產", True, False, lambda b, m: _get_item(b, "004009999") or _to_float(m.get("TOTAL_ASSETS"))),
            ("short_term_debt", "短期有息負債", False, False, lambda b, m: _sum_items(b, "004011010", "004011002", "004011006")),
            ("accounts_payable", "應付賬款", False, False, lambda b, m: _get_item(b, "004011001")),
            ("current_liabilities", "流動負債合計", True, False, lambda b, m: _get_item(b, "004011999")),
            ("long_term_debt", "長期有息負債及債券", False, False, lambda b, m: _sum_items(b, "004020001", "004020007", "004020018", "004020005")),
            ("non_current_liabilities", "非流動負債合計", False, False, lambda b, m: _get_item(b, "004020999")),
            ("total_liabilities", "總負債", True, False, lambda b, m: _get_item(b, "004025999") or _to_float(m.get("TOTAL_LIABILITIES"))),
            ("equity", "歸屬母公司股東權益", True, False, lambda b, m: _get_item(b, "004030999") or _to_float(m.get("TOTAL_PARENT_EQUITY"))),
            ("total_equity", "總權益", False, False, lambda b, m: _get_item(b, "004036999", "004028999")),
            ("debt_asset_ratio", "資產負債率 (%)", False, True, _debt_ratio),
            ("bps", "每股淨資產", False, False, lambda b, m: _to_float(m.get("BPS"))),
        ]

    rows: List[Dict[str, Any]] = []
    for key, label, is_bold, is_pct, fn in specs:
        row = _make_statement_row(key, label, display_years, _val_map(fn), all_years_desc, is_bold, is_pct)
        if row:
            rows.append(row)
    return rows


def _extract_capex_outflow_rmb(cf: Dict[str, List[Any]]) -> Optional[float]:
    """Return CapEx as positive cash expenditure (abs magnitude)."""
    total_neg = 0.0
    found = False
    for code in ("005005", "005006", "005007"):
        v = _get_item(cf, code)
        if v is not None:
            found = True
            total_neg += abs(v) if v < 0 else -v
    if not found:
        return None
    return max(0.0, total_neg)


def _build_cashflow_rows(
    display_years: List[str],
    all_years_desc: List[str],
    cf_map: Dict[str, Dict[str, List[Any]]],
    main_map: Dict[str, Dict[str, Any]],
) -> List[Dict[str, Any]]:
    def _val_map(fn) -> Dict[str, Optional[float]]:
        return {y: fn(cf_map.get(y, {}), main_map.get(y, {})) for y in all_years_desc}

    def _ocf(cf: Dict, m: Dict) -> Optional[float]:
        return _get_item(cf, "003999") if _get_item(cf, "003999") is not None else _to_float(m.get("NETCASH_OPERATE"))

    def _capex_signed(cf: Dict, _m: Dict) -> Optional[float]:
        cx = _extract_capex_outflow_rmb(cf)
        return -cx if cx is not None else None

    def _fcf(cf: Dict, m: Dict) -> Optional[float]:
        ocf = _ocf(cf, m)
        if ocf is None:
            return None
        cx = _extract_capex_outflow_rmb(cf)
        return ocf - (cx if cx is not None else 0.0)

    specs = [
        ("pretax_profit", "除稅前溢利", False, False, lambda c, m: _get_item(c, "001001") or _to_float(m.get("PRETAX_PROFIT"))),
        ("depreciation", "折舊及攤銷", False, False, lambda c, m: _get_item(c, "001009")),
        ("op_profit_before_wc", "營運資金變動前經營溢利", False, False, lambda c, m: _get_item(c, "001999")),
        ("cash_from_ops", "經營產生現金", False, False, lambda c, m: _get_item(c, "002999")),
        ("tax_paid", "已付稅項", False, False, lambda c, m: _get_item(c, "003003")),
        ("ocf", "經營業務現金淨額", True, False, _ocf),
        ("capex", "資本開支", False, False, _capex_signed),
        ("fcf", "自由現金流 (FCF)", True, False, _fcf),
        ("acquisitions", "收購附屬公司", False, False, lambda c, m: _get_item(c, "005009")),
        ("investment_cf", "投資業務現金淨額", True, False, lambda c, m: _get_item(c, "005999") if _get_item(c, "005999") is not None else _to_float(m.get("NETCASH_INVEST"))),
        ("debt_issued", "新增借款", False, False, lambda c, m: _get_item(c, "007001")),
        ("debt_repaid", "償還借款", False, False, lambda c, m: _get_item(c, "007002")),
        ("dividends_paid", "已付股息", False, False, lambda c, m: _get_item(c, "007004")),
        ("buyback_paid", "回購股份現金支出", False, False, lambda c, m: _get_item(c, "007008")),
        ("financing_cf", "融資業務現金淨額", True, False, lambda c, m: _get_item(c, "007999") if _get_item(c, "007999") is not None else _to_float(m.get("NETCASH_FINANCE"))),
        ("net_cash_change", "現金及等價物變動淨額", False, False, lambda c, m: _get_item(c, "010999")),
        ("end_cash", "期末現金及等價物", True, False, lambda c, m: _get_item(c, "011999") or _to_float(m.get("END_CASH"))),
    ]

    rows: List[Dict[str, Any]] = []
    for key, label, is_bold, is_pct, fn in specs:
        row = _make_statement_row(key, label, display_years, _val_map(fn), all_years_desc, is_bold, is_pct)
        if row:
            rows.append(row)
    return rows


# ---------------------------------------------------------------------------
# Alpha Score & Valuation Scoring
# ---------------------------------------------------------------------------

def _compute_alpha_score(
    *,
    is_financial: bool,
    shareholder_yield_pct: Optional[float],
    price_vs_vwap_90d_pct: Optional[float],
    price_vs_vwap_all_pct: Optional[float],
    fcf_buyback_coverage: Optional[float],
    fcf_latest_hkd: Optional[float],
    net_cash_to_mcap_pct: Optional[float],
    net_margin: Optional[float],
    debt_asset_ratio: Optional[float],
    roe: Optional[float],
    roe_5y_avg: Optional[float],
    profit_yoy: Optional[float],
    profit_cagr_5y: Optional[float],
    pe_ttm: Optional[float],
    pb: Optional[float],
    cancel_purity_pct: Optional[float],
    streak_days: int,
    mandate_exhaustion_pct: Optional[float],
    net_profit_positive: bool,
) -> Tuple[int, Dict[str, int]]:
    # 1. Shareholder Yield (0..25)
    sy = shareholder_yield_pct or 0.0
    if sy <= 0:
        s_yield = 0.0
    elif sy <= 4.0:
        s_yield = sy / 4.0 * 10.0
    elif sy <= 8.0:
        s_yield = 10.0 + (sy - 4.0) / 4.0 * 10.0
    elif sy <= 12.0:
        s_yield = 20.0 + (sy - 8.0) / 4.0 * 5.0
    else:
        s_yield = 25.0

    # 2. VWAP Discount vs Company Buyback Cost (0..20)
    disc = price_vs_vwap_90d_pct if price_vs_vwap_90d_pct is not None else price_vs_vwap_all_pct
    if disc is None:
        s_vwap = 5.0
    elif disc <= -15.0:
        s_vwap = 20.0
    elif disc <= 0.0:
        s_vwap = 13.0 + (-disc / 15.0) * 7.0
    elif disc <= 10.0:
        s_vwap = 13.0 - (disc / 10.0) * 6.0
    elif disc <= 25.0:
        s_vwap = 7.0 - ((disc - 10.0) / 15.0) * 5.0
    else:
        s_vwap = max(0.0, 2.0 - (disc - 25.0) / 20.0 * 2.0)

    # 3. Quality / FCF / Balance Sheet (0..25)
    if is_financial:
        roe_ref = roe if roe is not None else (roe_5y_avg if roe_5y_avg is not None else 0.0)
        if roe_ref >= 14.0:
            s_q = 12.0
        elif roe_ref >= 10.0:
            s_q = 9.0 + (roe_ref - 10.0) / 4.0 * 3.0
        elif roe_ref >= 7.0:
            s_q = 6.0 + (roe_ref - 7.0) / 3.0 * 3.0
        elif roe_ref > 0:
            s_q = roe_ref / 7.0 * 6.0
        else:
            s_q = 0.0

        g_ref = profit_yoy if profit_yoy is not None else profit_cagr_5y
        if g_ref is not None:
            if g_ref >= 10.0:
                s_q += 7.0
            elif g_ref >= 0.0:
                s_q += 4.0 + g_ref / 10.0 * 3.0
            elif g_ref >= -10.0:
                s_q += 1.5
        else:
            s_q += 2.5

        if net_profit_positive:
            s_q += 4.0
        if net_margin is not None:
            if net_margin >= 15.0:
                s_q += 2.0
            elif net_margin > 0:
                s_q += 1.0
    else:
        s_q = 0.0
        cov = fcf_buyback_coverage
        if cov is not None:
            if cov >= 3.0:
                s_q += 10.0
            elif cov >= 1.5:
                s_q += 8.0 + (cov - 1.5) / 1.5 * 2.0
            elif cov >= 1.0:
                s_q += 5.0 + (cov - 1.0) / 0.5 * 3.0
            elif cov > 0:
                s_q += cov * 4.0
        elif fcf_latest_hkd is not None and fcf_latest_hkd > 0:
            s_q += 7.0

        nc_pct = net_cash_to_mcap_pct
        if nc_pct is not None:
            if nc_pct >= 20.0:
                s_q += 7.0
            elif nc_pct >= 5.0:
                s_q += 5.0 + (nc_pct - 5.0) / 15.0 * 2.0
            elif nc_pct >= 0.0:
                s_q += 3.5 + (nc_pct / 5.0) * 1.5
            elif nc_pct >= -15.0:
                s_q += 2.0
            elif nc_pct >= -30.0:
                s_q += 1.0

        if fcf_latest_hkd is not None and fcf_latest_hkd > 0:
            s_q += 4.0
        if net_margin is not None:
            if net_margin >= 15.0:
                s_q += 2.0
            elif net_margin >= 8.0:
                s_q += 1.0
        if debt_asset_ratio is not None:
            if debt_asset_ratio <= 50.0:
                s_q += 2.0
            elif debt_asset_ratio <= 65.0:
                s_q += 1.0

    # 4. Valuation & ROE (0..15)
    s_val = 0.0
    if pe_ttm is not None and pe_ttm > 0:
        if pe_ttm <= 8.0:
            s_val += 8.0
        elif pe_ttm <= 12.0:
            s_val += 6.0 + (12.0 - pe_ttm) / 4.0 * 2.0
        elif pe_ttm <= 18.0:
            s_val += 3.5 + (18.0 - pe_ttm) / 6.0 * 2.5
        elif pe_ttm <= 30.0:
            s_val += 1.0 + (30.0 - pe_ttm) / 12.0 * 2.5
        else:
            s_val += 0.5
    if pb is not None and pb > 0:
        if pb <= 0.8:
            pb_pts = 4.0
        elif pb <= 1.2:
            pb_pts = 3.0 + (1.2 - pb) / 0.4 * 1.0
        elif pb <= 2.5:
            pb_pts = 1.5 + (2.5 - pb) / 1.3 * 1.5
        else:
            pb_pts = 0.5
        if (roe or 0.0) >= 18.0:
            pb_pts = min(4.0, pb_pts + 1.0)
        s_val += pb_pts
    roe_avg = roe_5y_avg if roe_5y_avg is not None else roe
    if roe_avg is not None:
        if roe_avg >= 15.0:
            s_val += 3.0
        elif roe_avg >= 10.0:
            s_val += 2.0
        elif roe_avg >= 6.0:
            s_val += 1.0

    # 5. Buyback Purity, Streak & Mandate Execution (0..15)
    s_pur = 0.0
    if cancel_purity_pct is not None:
        if cancel_purity_pct >= 95.0:
            s_pur += 8.0
        elif cancel_purity_pct >= 80.0:
            s_pur += 6.5
        elif cancel_purity_pct >= 50.0:
            s_pur += 4.0
        else:
            s_pur += 1.5
    else:
        s_pur += 2.0

    if streak_days >= 20:
        s_pur += 4.0
    elif streak_days >= 10:
        s_pur += 3.0
    elif streak_days >= 5:
        s_pur += 2.0
    elif streak_days >= 1:
        s_pur += 1.0

    if mandate_exhaustion_pct is not None:
        if 5.0 <= mandate_exhaustion_pct <= 90.0:
            s_pur += 3.0
        elif 1.0 <= mandate_exhaustion_pct < 5.0:
            s_pur += 1.5
        elif mandate_exhaustion_pct > 90.0:
            s_pur += 1.0

    bd = {
        "shareholder_yield": int(round(_clamp(s_yield, 0, 25))),
        "vwap_discount": int(round(_clamp(s_vwap, 0, 20))),
        "quality_fcf": int(round(_clamp(s_q, 0, 25))),
        "valuation_roe": int(round(_clamp(s_val, 0, 15))),
        "purity_streak": int(round(_clamp(s_pur, 0, 15))),
    }
    total = int(_clamp(sum(bd.values()), 0, 100))
    return total, bd


def _classify_funding_quality(
    is_financial: bool,
    fcf_latest_hkd: Optional[float],
    ocf_latest_hkd: Optional[float],
    buyback_ttm_hkd: float,
    fcf_buyback_coverage: Optional[float],
    net_cash_hkd: Optional[float],
) -> str:
    if is_financial:
        return "金融業資本充足"
    if fcf_latest_hkd is None and ocf_latest_hkd is None:
        return "資料不足"
    if (
        fcf_latest_hkd is not None
        and fcf_latest_hkd > 0
        and (buyback_ttm_hkd <= 0 or (fcf_buyback_coverage is not None and fcf_buyback_coverage >= 1.5))
        and (net_cash_hkd is not None and net_cash_hkd >= 0)
    ):
        return "現金牛真回購"
    if (
        fcf_latest_hkd is not None
        and fcf_latest_hkd > 0
        and (buyback_ttm_hkd <= 0 or (fcf_buyback_coverage is not None and fcf_buyback_coverage >= 0.8))
    ):
        return "穩健自籌"
    if (fcf_latest_hkd is not None and fcf_latest_hkd < 0) or (
        buyback_ttm_hkd > 0 and fcf_buyback_coverage is not None and fcf_buyback_coverage < 0.8
    ):
        return "借債回購警示"
    return "穩健自籌"


def _classify_valuation_tag(
    alpha_score: int,
    pe_ttm: Optional[float],
    pb: Optional[float],
    price_vs_vwap_90d_pct: Optional[float],
    shareholder_yield_pct: Optional[float],
    funding_quality_tag: str,
    has_financials: bool,
) -> str:
    if not has_financials and pe_ttm is None and pb is None:
        return "待評估"
    if alpha_score >= 70 and (
        (price_vs_vwap_90d_pct is not None and price_vs_vwap_90d_pct <= -3.0)
        or (pb is not None and 0 < pb < 1.0)
        or (pe_ttm is not None and 0 < pe_ttm < 10.0)
    ):
        return "抄公司底・深度低估"
    if alpha_score >= 60 and (
        (shareholder_yield_pct is not None and shareholder_yield_pct >= 5.0)
        or funding_quality_tag == "現金牛真回購"
    ):
        return "現金牛高股東回報"
    if (pe_ttm is not None and (pe_ttm > 28.0 or pe_ttm < 0)) or alpha_score < 38:
        return "估值偏高"
    return "穩健合理"


def _compute_fair_value_band(
    *,
    org_type: str,
    price_hkd: Optional[float],
    pe_ttm: Optional[float],
    pb: Optional[float],
    roe: Optional[float],
    roe_5y_avg: Optional[float],
    profit_cagr_5y: Optional[float],
    bps_rmb: Optional[float],
    rmb_to_hkd: float,
) -> Dict[str, Any]:
    bps_hkd = (price_hkd / pb) if (price_hkd and pb and pb > 0) else (bps_rmb * rmb_to_hkd if bps_rmb else None)
    roe_anchor = roe_5y_avg if roe_5y_avg is not None else roe

    if org_type in ("銀行", "保險") and bps_hkd and bps_hkd > 0:
        fair_pb = _clamp((roe_anchor or 10.0) / 10.0, 0.45, 2.80)
        mid = bps_hkd * fair_pb
        return {
            "low": _round(mid * 0.85, 2),
            "mid": _round(mid, 2),
            "high": _round(mid * 1.15, 2),
            "method": "ROE 對應市賬率模型 (P/B)",
        }

    if price_hkd and pe_ttm and pe_ttm > 0:
        eps_hkd = price_hkd / pe_ttm
        # For cyclical names with falling earnings vs peak 5Y average ROE, anchor conservatively.
        if roe is not None and roe_5y_avg is not None and roe_5y_avg > roe * 1.35:
            roe_eff = roe * 0.7 + roe_5y_avg * 0.3
        else:
            roe_eff = roe_anchor if roe_anchor is not None else 10.0
        roe_pts = _clamp((roe_eff - 8.0) * 0.35, 0.0, 6.0)
        g = profit_cagr_5y or 0.0
        if g >= 0:
            growth_pts = _clamp(g * 0.2, 0.0, 4.0)
        else:
            growth_pts = _clamp(g * 0.12, -2.5, 0.0)
        target_pe = _clamp(10.0 + roe_pts + growth_pts, 7.0, 22.0)
        mid = eps_hkd * target_pe
        return {
            "low": _round(eps_hkd * max(5.5, target_pe * 0.8), 2),
            "mid": _round(mid, 2),
            "high": _round(eps_hkd * (target_pe * 1.2), 2),
            "method": "盈利質素與 ROE 對應市盈率 (P/E)",
        }

    if bps_hkd and bps_hkd > 0:
        return {
            "low": _round(bps_hkd * 0.8, 2),
            "mid": _round(bps_hkd * 1.0, 2),
            "high": _round(bps_hkd * 1.2, 2),
            "method": "每股淨資產錨定估值 (P/B 1.0x)",
        }

    return {"low": None, "mid": None, "high": None, "method": "資料不足"}


# ---------------------------------------------------------------------------
# Per-Company Builder & Sharded Output
# ---------------------------------------------------------------------------

def _pick_latest_main_row(main_recent: List[Dict[str, Any]], main_annual: List[Dict[str, Any]]) -> Optional[Dict[str, Any]]:
    combined = list(main_recent) + list(main_annual)
    if not combined:
        return None
    # Sort newest REPORT_DATE first; tie-break preferring fuller record with PE_TTM
    combined.sort(
        key=lambda r: (
            str(r.get("REPORT_DATE") or "")[:10],
            1 if r.get("PE_TTM") is not None else 0,
            1 if r.get("TOTAL_MARKET_CAP") is not None else 0,
        ),
        reverse=True,
    )
    return combined[0]


def _build_company_output(
    code: str,
    raw_em: Optional[Dict[str, Any]],
    quote: Optional[Dict[str, Any]],
    bstats: Dict[str, Any],
    fx_to_hkd: Dict[str, float],
    updated_at: str,
) -> Tuple[Dict[str, Any], Dict[str, Any]]:
    rmb_to_hkd = fx_to_hkd.get("RMB") or fx_to_hkd.get("CNY") or DEFAULT_FX_TO_HKD["RMB"]

    raw_em = raw_em or {}
    main_annual_list: List[Dict[str, Any]] = raw_em.get("main_annual") or []
    main_recent_list: List[Dict[str, Any]] = raw_em.get("main_recent") or []
    income_map: Dict[str, Dict[str, List[Any]]] = raw_em.get("income") or {}
    bal_map: Dict[str, Dict[str, List[Any]]] = raw_em.get("balance") or {}
    cf_map: Dict[str, Dict[str, List[Any]]] = raw_em.get("cashflow") or {}

    main_map: Dict[str, Dict[str, Any]] = {}
    for r in main_annual_list:
        dt = str(r.get("REPORT_DATE") or "")[:10]
        if dt and dt not in main_map:
            main_map[dt] = r

    latest_main = _pick_latest_main_row(main_recent_list, main_annual_list)

    # Determine org_type
    raw_org = (latest_main or {}).get("ORG_TYPE") or (main_annual_list[0].get("ORG_TYPE") if main_annual_list else None)
    if raw_org:
        org_type = normalize_org_type(raw_org)
    else:
        any_inc_codes = next(iter(income_map.values()), {}).keys()
        any_bal_codes = next(iter(bal_map.values()), {}).keys()
        org_type = infer_org_type_from_codes(any_inc_codes, any_bal_codes)
    is_financial = org_type in FINANCIAL_ORG_TYPES

    # Collect sorted annual dates (desc) and take up to 3 latest for display
    # (older fetched years remain in all_years_desc so YoY % on all 3 displayed years is exact)
    all_years_desc = sorted(
        set(main_map.keys()) | set(income_map.keys()) | set(bal_map.keys()) | set(cf_map.keys()),
        reverse=True,
    )
    display_years = all_years_desc[:3]
    fiscal_year_latest = display_years[0] if display_years else None
    has_financials = bool(display_years)

    # Statement currency: Eastmoney HK F10 PC reports all monetary items in RMB
    fin_currency = "RMB"

    # Build standardized 3 statements
    income_rows = _build_income_rows(org_type, display_years, all_years_desc, income_map, main_map)
    balance_rows = _build_balance_rows(org_type, display_years, all_years_desc, bal_map, main_map)
    cashflow_rows = _build_cashflow_rows(display_years, all_years_desc, cf_map, main_map)

    # Build aligned highlights_5y arrays (all monetary values in fin_currency = RMB)
    h_rev: List[Optional[float]] = []
    h_np: List[Optional[float]] = []
    h_ocf: List[Optional[float]] = []
    h_capex: List[Optional[float]] = []
    h_fcf: List[Optional[float]] = []
    h_assets: List[Optional[float]] = []
    h_debt: List[Optional[float]] = []
    h_cash: List[Optional[float]] = []
    h_net_cash: List[Optional[float]] = []
    h_equity: List[Optional[float]] = []
    h_eps: List[Optional[float]] = []
    h_dps: List[Optional[float]] = []
    h_bps: List[Optional[float]] = []
    h_roe: List[Optional[float]] = []
    h_gpm: List[Optional[float]] = []
    h_npm: List[Optional[float]] = []
    h_dar: List[Optional[float]] = []

    def _rev_for(y: str) -> Optional[float]:
        inc = income_map.get(y, {})
        mn = main_map.get(y, {})
        return _get_item(inc, "004001999", "004001001", "001003999", "002003999", "003003999") or _to_float(mn.get("OPERATE_INCOME"))

    def _np_for(y: str) -> Optional[float]:
        inc = income_map.get(y, {})
        mn = main_map.get(y, {})
        return _get_item(inc, "004025002", "001025002", "002014002", "003015002") or _to_float(mn.get("HOLDER_PROFIT"))

    for y in display_years:
        mn = main_map.get(y, {})
        bal = bal_map.get(y, {})
        inc = income_map.get(y, {})
        cf = cf_map.get(y, {})

        rev = _rev_for(y)
        np_val = _np_for(y)
        ocf = _get_item(cf, "003999")
        if ocf is None:
            ocf = _to_float(mn.get("NETCASH_OPERATE"))
        capex = _extract_capex_outflow_rmb(cf)
        fcf = (ocf - (capex if capex is not None else 0.0)) if ocf is not None else None
        assets = _get_item(bal, "004009999", "001001999", "002001999", "003005999") or _to_float(mn.get("TOTAL_ASSETS"))
        debt = _extract_debt_rmb(bal, org_type)
        cash = _extract_cash_rmb(bal, mn, org_type)
        net_cash = (cash - (debt if debt is not None else 0.0)) if (cash is not None) else None
        equity = _get_item(bal, "004030999", "001009999", "002009999", "003025999") or _to_float(mn.get("TOTAL_PARENT_EQUITY"))
        eps = _get_item(inc, "004027002", "001027002", "002027002", "003027002") or _to_float(mn.get("BASIC_EPS"))

        # Annual DPS in RMB: Eastmoney backfills latest TTM onto both DPS_HKD and
        # DIVI_RATIO across historical rows, so derive historical cash DPS from
        # cashflow dividends paid (007004) divided by fiscal-year implied shares.
        dps_val: Optional[float] = None
        div_paid = _get_item(cf, "007004")
        if div_paid == 0:
            dps_val = 0.0
        elif div_paid is not None:
            implied_sh = (np_val / eps) if (np_val and eps and np_val * eps > 0) else None
            sh = implied_sh or _to_float(mn.get("ISSUED_COMMON_SHARES")) or ((quote or {}).get("total_shares"))
            if sh and sh > 0:
                dps_val = abs(div_paid) / sh
        elif not is_financial and y == fiscal_year_latest and latest_main:
            # Fallback to TTM DPS_HKD converted to RMB only if cashflow dividend row is absent
            dps_hkd = _to_float(latest_main.get("DPS_HKD"))
            if dps_hkd is not None and dps_hkd >= 0 and rmb_to_hkd > 0:
                dps_val = dps_hkd / rmb_to_hkd

        bps = _to_float(mn.get("BPS"))
        roe = _to_float(mn.get("ROE_AVG")) or _to_float(mn.get("ROE_YEARLY"))
        gpm = _to_float(mn.get("GROSS_PROFIT_RATIO"))
        if gpm is None and not is_financial and rev and rev > 0:
            gp = _get_item(inc, "004007999") or _to_float(mn.get("GROSS_PROFIT"))
            if gp is not None:
                gpm = gp / rev * 100.0
        npm = _to_float(mn.get("NET_PROFIT_RATIO"))
        if npm is None and rev and rev > 0 and np_val is not None:
            npm = np_val / rev * 100.0
        dar = _to_float(mn.get("DEBT_ASSET_RATIO"))
        if dar is None and assets and assets > 0:
            liab = _get_item(bal, "004025999", "001002999", "002002999", "003019999") or _to_float(mn.get("TOTAL_LIABILITIES"))
            if liab is not None:
                dar = liab / assets * 100.0

        h_rev.append(_round_amt(rev))
        h_np.append(_round_amt(np_val))
        h_ocf.append(_round_amt(ocf))
        h_capex.append(_round_amt(capex))
        h_fcf.append(_round_amt(fcf))
        h_assets.append(_round_amt(assets))
        h_debt.append(_round_amt(debt))
        h_cash.append(_round_amt(cash))
        h_net_cash.append(_round_amt(net_cash))
        h_equity.append(_round_amt(equity))
        h_eps.append(_round(eps, 4))
        h_dps.append(_round(dps_val, 4))
        h_bps.append(_round(bps, 4))
        h_roe.append(_round(roe, 2))
        h_gpm.append(_round(gpm, 2))
        h_npm.append(_round(npm, 2))
        h_dar.append(_round(dar, 2))

    # Latest interim (if strictly newer than latest annual period)
    latest_interim: Optional[Dict[str, Any]] = None
    if latest_main:
        lm_dt = str(latest_main.get("REPORT_DATE") or "")[:10]
        lm_type = str(latest_main.get("DATE_TYPE_CODE") or "")
        if lm_dt and (not fiscal_year_latest or lm_dt > fiscal_year_latest) and lm_type != "001":
            latest_interim = {
                "report_date": lm_dt,
                "report_type": to_hk_traditional(latest_main.get("REPORT_TYPE")),
                "revenue": _round_amt(_to_float(latest_main.get("OPERATE_INCOME"))),
                "net_profit": _round_amt(_to_float(latest_main.get("HOLDER_PROFIT"))),
                "eps": _round(_to_float(latest_main.get("BASIC_EPS")), 4),
                "ocf": _round_amt(_to_float(latest_main.get("NETCASH_OPERATE"))),
                "roe": _round(_to_float(latest_main.get("ROE_AVG")), 2),
            }

    # Growth metrics (YoY latest annual + CAGR across fetched annual span)
    revenue_yoy: Optional[float] = None
    profit_yoy: Optional[float] = None
    if fiscal_year_latest:
        rev_cur = _rev_for(fiscal_year_latest)
        np_cur = _np_for(fiscal_year_latest)
        if len(all_years_desc) >= 2:
            prev_y = all_years_desc[1]
            revenue_yoy = _pct_change(rev_cur, _rev_for(prev_y))
            profit_yoy = _pct_change(np_cur, _np_for(prev_y))
        if revenue_yoy is None:
            revenue_yoy = _round(_to_float(main_map.get(fiscal_year_latest, {}).get("OPERATE_INCOME_YOY")), 2)
        if profit_yoy is None:
            profit_yoy = _round(_to_float(main_map.get(fiscal_year_latest, {}).get("HOLDER_PROFIT_YOY")), 2)

    revenue_cagr_5y: Optional[float] = None
    profit_cagr_5y: Optional[float] = None
    if len(display_years) >= 2:
        newest_y = display_years[0]
        oldest_y = display_years[-1]
        span = max(1.0, (int(newest_y[:4]) - int(oldest_y[:4])))
        revenue_cagr_5y = _cagr_pct(_rev_for(newest_y), _rev_for(oldest_y), span)
        profit_cagr_5y = _cagr_pct(_np_for(newest_y), _np_for(oldest_y), span)

    # Live quote + Eastmoney fallback for market cap / multiples
    q = quote or {}
    quote_currency = q.get("quote_currency") or "HKD"
    quote_fx = fx_to_hkd.get(quote_currency, 1.0)

    price_raw = q.get("price")
    price_hkd = (price_raw * quote_fx) if (price_raw is not None and price_raw > 0) else None
    change_pct = _round(q.get("change_pct"), 2)
    high_52w = _round(q.get("high_52w"), 3)
    low_52w = _round(q.get("low_52w"), 3)

    total_mcap_hkd: Optional[float] = None
    if q.get("total_mkt_cap_yi"):
        total_mcap_hkd = q["total_mkt_cap_yi"] * 1e8 * quote_fx
    elif latest_main and _to_float(latest_main.get("TOTAL_MARKET_CAP")):
        total_mcap_hkd = _to_float(latest_main.get("TOTAL_MARKET_CAP"))

    hk_mcap_hkd: Optional[float] = None
    if q.get("hk_mkt_cap_yi"):
        hk_mcap_hkd = q["hk_mkt_cap_yi"] * 1e8 * quote_fx
    elif latest_main and _to_float(latest_main.get("HKSK_MARKET_CAP")):
        hk_mcap_hkd = _to_float(latest_main.get("HKSK_MARKET_CAP"))

    if price_hkd is None and total_mcap_hkd and latest_main:
        sh = _to_float(latest_main.get("ISSUED_COMMON_SHARES"))
        if sh and sh > 0:
            price_hkd = total_mcap_hkd / sh

    pe_ttm = q.get("pe_ttm")
    if pe_ttm is None and latest_main:
        pe_ttm = _to_float(latest_main.get("PE_TTM"))
    if pe_ttm is None:
        pe_ttm = q.get("pe_static")

    pb = q.get("pb")
    if pb is None and latest_main:
        pb = _to_float(latest_main.get("PB_TTM"))

    div_yield_pct = q.get("div_yield")
    if div_yield_pct is None and latest_main:
        div_yield_pct = _to_float(latest_main.get("DIVIDEND_RATE"))
    if div_yield_pct is None and latest_main and price_hkd and price_hkd > 0:
        dps_hkd = _to_float(latest_main.get("DPS_HKD"))
        if dps_hkd is not None and dps_hkd >= 0:
            div_yield_pct = dps_hkd / price_hkd * 100.0

    # Latest annual monetary metrics converted RMB -> HKD for apples-to-apples valuation
    latest_rev_rmb = h_rev[0] if h_rev else None
    latest_np_rmb = h_np[0] if h_np else None
    latest_ocf_rmb = h_ocf[0] if h_ocf else None
    latest_fcf_rmb = h_fcf[0] if h_fcf else None
    latest_cash_rmb = h_cash[0] if h_cash else None
    latest_debt_rmb = h_debt[0] if h_debt else None
    latest_net_cash_rmb = h_net_cash[0] if h_net_cash else None
    latest_bps_rmb = h_bps[0] if h_bps else (_to_float((latest_main or {}).get("BPS")))

    rev_hkd = latest_rev_rmb * rmb_to_hkd if latest_rev_rmb is not None else None
    ocf_latest_hkd = latest_ocf_rmb * rmb_to_hkd if latest_ocf_rmb is not None else None
    fcf_latest_hkd = latest_fcf_rmb * rmb_to_hkd if latest_fcf_rmb is not None else None
    net_cash_hkd = (
        latest_net_cash_rmb * rmb_to_hkd
        if (not is_financial and latest_net_cash_rmb is not None)
        else None
    )
    debt_hkd = latest_debt_rmb * rmb_to_hkd if latest_debt_rmb is not None else None
    cash_hkd = latest_cash_rmb * rmb_to_hkd if latest_cash_rmb is not None else None

    ps_ttm = (total_mcap_hkd / rev_hkd) if (total_mcap_hkd and rev_hkd and rev_hkd > 0) else None
    p_fcf = (
        (total_mcap_hkd / fcf_latest_hkd)
        if (not is_financial and total_mcap_hkd and fcf_latest_hkd and fcf_latest_hkd > 0)
        else None
    )
    fcf_yield_pct = (
        (fcf_latest_hkd / total_mcap_hkd * 100.0)
        if (not is_financial and total_mcap_hkd and total_mcap_hkd > 0 and fcf_latest_hkd is not None)
        else None
    )
    net_cash_to_mcap_pct = (
        (net_cash_hkd / total_mcap_hkd * 100.0)
        if (not is_financial and total_mcap_hkd and total_mcap_hkd > 0 and net_cash_hkd is not None)
        else None
    )

    # EV / EBIT (non-financials only, all in HKD)
    ev_ebit: Optional[float] = None
    if not is_financial and total_mcap_hkd and fiscal_year_latest:
        ebit_rmb = _get_item(income_map.get(fiscal_year_latest, {}), "004010999") or _to_float(
            main_map.get(fiscal_year_latest, {}).get("OPERATE_PROFIT")
        )
        if ebit_rmb and ebit_rmb > 0:
            ebit_hkd = ebit_rmb * rmb_to_hkd
            minority_hkd = _extract_minority_equity_rmb(bal_map.get(fiscal_year_latest, {}), org_type) * rmb_to_hkd
            ev_hkd = total_mcap_hkd + (debt_hkd or 0.0) - (cash_hkd or 0.0) + minority_hkd
            if ev_hkd > 0:
                ev_ebit = ev_hkd / ebit_hkd

    # Quality / margin / profitability ratios (latest annual)
    roe = h_roe[0] if (h_roe and h_roe[0] is not None) else _round(_to_float((latest_main or {}).get("ROE_AVG")), 2)
    valid_roes = [x for x in h_roe if x is not None]
    roe_5y_avg = _round(sum(valid_roes) / len(valid_roes), 2) if valid_roes else roe
    roic = None
    if fiscal_year_latest:
        roic = _round(_to_float(main_map.get(fiscal_year_latest, {}).get("ROIC_YEARLY")), 2)
    if roic is None and latest_main:
        roic = _round(_to_float(latest_main.get("ROIC_YEARLY")), 2)
    gross_margin = h_gpm[0] if h_gpm else None
    net_margin = h_npm[0] if h_npm else None
    debt_asset_ratio = h_dar[0] if h_dar else None

    # Merge buyback metrics (HKD-denominated from history_collector.py)
    buyback_ttm_hkd = _to_float(bstats.get("buyback_ttm_hkd"))
    if buyback_ttm_hkd is None:
        buyback_ttm_hkd = _to_float(bstats.get("buyback_all_hkd")) or 0.0
    buyback_yield_ttm_pct = (
        (buyback_ttm_hkd / total_mcap_hkd * 100.0)
        if (total_mcap_hkd and total_mcap_hkd > 0 and buyback_ttm_hkd >= 0)
        else None
    )
    shareholder_yield_pct: Optional[float] = None
    if div_yield_pct is not None or buyback_yield_ttm_pct is not None:
        shareholder_yield_pct = (div_yield_pct or 0.0) + (buyback_yield_ttm_pct or 0.0)

    # HKD VWAP band & discount (never mix GBP/RMB tranches with HKD stock price)
    vwap_90d_hkd = _to_float(bstats.get("vwap_90d_hkd"))
    vwap_all_hkd = _to_float(bstats.get("vwap_all_hkd"))
    min_price_hkd = _to_float(bstats.get("min_price_hkd"))
    max_price_hkd = _to_float(bstats.get("max_price_hkd"))
    price_vs_vwap_90d_pct = (
        (price_hkd - vwap_90d_hkd) / vwap_90d_hkd * 100.0
        if (price_hkd and vwap_90d_hkd and vwap_90d_hkd > 0)
        else None
    )
    price_vs_vwap_all_pct = (
        (price_hkd - vwap_all_hkd) / vwap_all_hkd * 100.0
        if (price_hkd and vwap_all_hkd and vwap_all_hkd > 0)
        else None
    )

    fcf_buyback_coverage: Optional[float] = None
    if not is_financial and fcf_latest_hkd is not None and buyback_ttm_hkd > 0:
        fcf_buyback_coverage = fcf_latest_hkd / buyback_ttm_hkd

    funding_quality_tag = _classify_funding_quality(
        is_financial=is_financial,
        fcf_latest_hkd=fcf_latest_hkd,
        ocf_latest_hkd=ocf_latest_hkd,
        buyback_ttm_hkd=buyback_ttm_hkd,
        fcf_buyback_coverage=fcf_buyback_coverage,
        net_cash_hkd=net_cash_hkd,
    )

    alpha_score, alpha_breakdown = _compute_alpha_score(
        is_financial=is_financial,
        shareholder_yield_pct=shareholder_yield_pct,
        price_vs_vwap_90d_pct=price_vs_vwap_90d_pct,
        price_vs_vwap_all_pct=price_vs_vwap_all_pct,
        fcf_buyback_coverage=fcf_buyback_coverage,
        fcf_latest_hkd=fcf_latest_hkd,
        net_cash_to_mcap_pct=net_cash_to_mcap_pct,
        net_margin=net_margin,
        debt_asset_ratio=debt_asset_ratio,
        roe=roe,
        roe_5y_avg=roe_5y_avg,
        profit_yoy=profit_yoy,
        profit_cagr_5y=profit_cagr_5y,
        pe_ttm=pe_ttm,
        pb=pb,
        cancel_purity_pct=_to_float(bstats.get("cancel_purity_pct")),
        streak_days=int(bstats.get("streak_days") or 0),
        mandate_exhaustion_pct=_to_float(bstats.get("mandate_exhaustion_pct")),
        net_profit_positive=(latest_np_rmb is not None and latest_np_rmb > 0),
    )

    valuation_tag = _classify_valuation_tag(
        alpha_score=alpha_score,
        pe_ttm=pe_ttm,
        pb=pb,
        price_vs_vwap_90d_pct=price_vs_vwap_90d_pct,
        shareholder_yield_pct=shareholder_yield_pct,
        funding_quality_tag=funding_quality_tag,
        has_financials=has_financials,
    )

    fair_value_band = _compute_fair_value_band(
        org_type=org_type,
        price_hkd=price_hkd,
        pe_ttm=pe_ttm,
        pb=pb,
        roe=roe,
        roe_5y_avg=roe_5y_avg,
        profit_cagr_5y=profit_cagr_5y,
        bps_rmb=latest_bps_rmb,
        rmb_to_hkd=rmb_to_hkd,
    )

    summary: Dict[str, Any] = {
        "price": _round(price_hkd, 3),
        "change_pct": change_pct,
        "quote_currency": quote_currency,
        "high_52w": high_52w,
        "low_52w": low_52w,
        "market_cap_hkd": _round_amt(total_mcap_hkd),
        "hk_market_cap_hkd": _round_amt(hk_mcap_hkd),
        "pe_ttm": _round(pe_ttm, 2),
        "pb": _round(pb, 2),
        "ps_ttm": _round(ps_ttm, 2),
        "p_fcf": _round(p_fcf, 2),
        "ev_ebit": _round(ev_ebit, 2),
        "dividend_yield_pct": _round(div_yield_pct, 2),
        "buyback_yield_ttm_pct": _round(buyback_yield_ttm_pct, 2),
        "shareholder_yield_pct": _round(shareholder_yield_pct, 2),
        "price_vs_vwap_90d_pct": _round(price_vs_vwap_90d_pct, 2),
        "price_vs_vwap_all_pct": _round(price_vs_vwap_all_pct, 2),
        "roe": _round(roe, 2),
        "roe_3y_avg": _round(roe_5y_avg, 2),
        "roe_5y_avg": _round(roe_5y_avg, 2),
        "roic": _round(roic, 2),
        "gross_margin": _round(gross_margin, 2),
        "net_margin": _round(net_margin, 2),
        "debt_asset_ratio": _round(debt_asset_ratio, 2),
        "net_cash_hkd": _round_amt(net_cash_hkd),
        "net_cash_to_mcap_pct": _round(net_cash_to_mcap_pct, 2),
        "fcf_latest_hkd": _round_amt(fcf_latest_hkd),
        "ocf_latest_hkd": _round_amt(ocf_latest_hkd),
        "fcf_buyback_coverage": _round(fcf_buyback_coverage, 2),
        "funding_quality_tag": funding_quality_tag,
        "revenue_yoy": revenue_yoy,
        "profit_yoy": profit_yoy,
        "revenue_cagr_3y": revenue_cagr_5y,
        "profit_cagr_3y": profit_cagr_5y,
        "revenue_cagr_5y": revenue_cagr_5y,
        "profit_cagr_5y": profit_cagr_5y,
        "org_type": org_type,
        "fin_currency": fin_currency,
        "fiscal_year_latest": fiscal_year_latest,
        "alpha_score": alpha_score,
        "alpha_breakdown": alpha_breakdown,
        "valuation_tag": valuation_tag,
    }

    highlights_3y_payload: Dict[str, Any] = {
        "years": display_years,
        "revenue": h_rev,
        "net_profit": h_np,
        "ocf": h_ocf,
        "capex": h_capex,
        "fcf": h_fcf,
        "total_assets": h_assets,
        "total_debt": h_debt,
        "cash": h_cash,
        "net_cash": h_net_cash,
        "equity": h_equity,
        "eps": h_eps,
        "dps": h_dps,
        "bps": h_bps,
        "roe": h_roe,
        "gross_margin": h_gpm,
        "net_margin": h_npm,
        "debt_asset_ratio": h_dar,
    }

    shard_entry: Dict[str, Any] = {
        "code": code,
        "currency": fin_currency,
        "org_type": org_type,
        "updated_at": updated_at,
        "years": display_years,
        "latest_interim": latest_interim,
        "highlights_3y": highlights_3y_payload,
        "highlights_5y": highlights_3y_payload,  # Kept for iOS Codable compatibility (3-year aligned)
        "income_statement": income_rows,
        "balance_sheet": balance_rows,
        "cashflow_statement": cashflow_rows,
        "valuation_detail": {
            "price": summary["price"],
            "market_cap_hkd": summary["market_cap_hkd"],
            "pe_ttm": summary["pe_ttm"],
            "pb": summary["pb"],
            "ps_ttm": summary["ps_ttm"],
            "p_fcf": summary["p_fcf"],
            "ev_ebit": summary["ev_ebit"],
            "dividend_yield_pct": summary["dividend_yield_pct"],
            "buyback_yield_ttm_pct": summary["buyback_yield_ttm_pct"],
            "shareholder_yield_pct": summary["shareholder_yield_pct"],
            "fcf_yield_pct": _round(fcf_yield_pct, 2),
            "fcf_buyback_coverage": summary["fcf_buyback_coverage"],
            "funding_quality_tag": funding_quality_tag,
            "vwap_band": {
                "min": _round(min_price_hkd, 3),
                "vwap_90d": _round(vwap_90d_hkd, 3),
                "vwap_all": _round(vwap_all_hkd, 3),
                "max": _round(max_price_hkd, 3),
                "currency": "HKD",
            },
            "fair_value_band": fair_value_band,
            "alpha_score": alpha_score,
            "alpha_breakdown": alpha_breakdown,
        },
    }
    return summary, shard_entry


def build_financials_and_valuations(
    codes: Sequence[str],
    buyback_stats: Optional[Dict[str, Dict[str, Any]]] = None,
    fx_to_hkd: Optional[Dict[str, float]] = None,
    max_age_days: float = 7.0,
    output_shards_dir: Optional[str | Path] = None,
    cache_path: Path = DEFAULT_CACHE_PATH,
    force_refresh: bool = False,
) -> Tuple[Dict[str, Dict[str, Any]], Dict[str, Any]]:
    """
    Fetch 5-year 3-statement financials (cached in /tmp) + live HK quotes + FX,
    compute valuation summaries and Alpha scores, and optionally write sharded
    JSON files (`fin_0.json`..`fin_9.json`) into `output_shards_dir`.

    Returns:
      (valuation_summaries_by_code, shard_stats)
    """
    buyback_stats = buyback_stats or {}
    norm_codes = sorted({_normalize_code(c) for c in codes if c and str(c).strip()})
    numeric_codes = [c for c in norm_codes if CODE_5DIGIT_RE.match(c)]

    if fx_to_hkd is None:
        fx_to_hkd = fetch_fx_to_hkd()
    else:
        merged_fx = dict(DEFAULT_FX_TO_HKD)
        merged_fx.update(fx_to_hkd)
        if "CNY" in merged_fx and "RMB" not in fx_to_hkd:
            merged_fx["RMB"] = merged_fx["CNY"]
        elif "RMB" in merged_fx and "CNY" not in fx_to_hkd:
            merged_fx["CNY"] = merged_fx["RMB"]
        fx_to_hkd = merged_fx

    quotes = fetch_live_quotes(numeric_codes)
    em_data = fetch_eastmoney_financials(
        numeric_codes,
        cache_path=cache_path,
        max_age_days=max_age_days,
        force_refresh=force_refresh,
    )

    updated_at = datetime.now(HKT).isoformat(timespec="seconds")
    summaries: Dict[str, Dict[str, Any]] = {}
    shards: Dict[str, Dict[str, Dict[str, Any]]] = {str(d): {} for d in range(10)}
    org_counts: Dict[str, int] = {}
    with_fin = 0
    with_quote = 0

    for code in norm_codes:
        raw_em = em_data.get(code)
        quote = quotes.get(code)
        bstats = buyback_stats.get(code) or {}

        summary, entry = _build_company_output(
            code=code,
            raw_em=raw_em,
            quote=quote,
            bstats=bstats,
            fx_to_hkd=fx_to_hkd,
            updated_at=updated_at,
        )
        summaries[code] = summary
        if entry["years"]:
            with_fin += 1
        if quote and quote.get("price"):
            with_quote += 1
        ot = summary["org_type"]
        org_counts[ot] = org_counts.get(ot, 0) + 1

        bucket = code[-1] if code and code[-1].isdigit() else "0"
        shards[bucket][code] = entry

    shard_files: Dict[str, Dict[str, Any]] = {}
    if output_shards_dir is not None:
        out_dir = Path(output_shards_dir)
        out_dir.mkdir(parents=True, exist_ok=True)
        for d in range(10):
            key = str(d)
            fpath = out_dir / f"fin_{key}.json"
            payload = shards[key]
            with fpath.open("w", encoding="utf-8") as fh:
                json.dump(payload, fh, ensure_ascii=False, separators=(",", ":"))
            shard_files[f"fin_{key}.json"] = {
                "companies": len(payload),
                "bytes": fpath.stat().st_size,
            }

    shard_stats: Dict[str, Any] = {
        "total_codes": len(norm_codes),
        "with_financials": with_fin,
        "with_live_quotes": with_quote,
        "org_type_counts": org_counts,
        "rmb_to_hkd": fx_to_hkd.get("RMB", DEFAULT_FX_TO_HKD["RMB"]),
        "fx_to_hkd": fx_to_hkd,
        "updated_at": updated_at,
        "shards": shard_files,
    }
    return summaries, shard_stats


if __name__ == "__main__":
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
    sample_codes = ["00700", "01810", "09988", "00005", "01299", "01919"]
    sums, stats = build_financials_and_valuations(sample_codes, max_age_days=7)
    print(json.dumps({"stats": stats, "summaries": sums}, ensure_ascii=False, indent=2))
