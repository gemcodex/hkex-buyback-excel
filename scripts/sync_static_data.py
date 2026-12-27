#!/usr/bin/env python3
"""Sync HKEX 2024-2026 buyback database, 3-year 3-statement financials, live valuations,
and recent 6-sheet Excel reports into static assets (plus optional docs/ mirror for GitHub Pages)."""

from __future__ import annotations

import argparse
import json
import logging
import shutil
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any, Dict, List, Set, Tuple

ROOT = Path(__file__).resolve().parents[1]
BACKEND_DIR = ROOT / "pwa" / "backend"
PUBLIC_DIR = ROOT / "pwa" / "public"
DOCS_DIR = ROOT / "docs"

sys.path.insert(0, str(BACKEND_DIR))
import buyback_engine as eng  # noqa: E402
import financials_engine as fin  # noqa: E402
import history_collector as hc  # noqa: E402

HKT = timezone(timedelta(hours=8))

DIFF_TAGS: Dict[str, str] = {
    "newly_joined": "首次破冰",
    "resumed": "暫停重啟",
    "continuing": "持續回購",
    "paused": "當日暫停",
    "streak_paused": "斷纜預警",
    "inactive": "近期靜止",
}


def _write_json_compact(path: Path, payload: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(
        json.dumps(payload, ensure_ascii=False, separators=(",", ":")),
        encoding="utf-8",
    )


def _write_report_assets(
    report: eng.BuybackReportResult,
    reports_dir: Path,
    xlsx_dir: Path,
    xls_dir: Path,
) -> None:
    pub_date = report.publish_date
    api_dict = report.to_api_dict()
    _write_json_compact(reports_dir / f"{pub_date}.json", api_dict)
    xlsx_bytes = eng.export_analysis_xlsx(report, price_decimals=2)
    (xlsx_dir / f"{pub_date}.xlsx").write_bytes(xlsx_bytes)
    (xls_dir / f"{pub_date}.xls").write_bytes(report.raw_bytes)


def _remove_report_assets(
    pub_date: str,
    reports_dir: Path,
    xlsx_dir: Path,
    xls_dir: Path,
) -> None:
    for p in (
        reports_dir / f"{pub_date}.json",
        xlsx_dir / f"{pub_date}.xlsx",
        xls_dir / f"{pub_date}.xls",
    ):
        if p.exists():
            p.unlink()


def _build_diff_status_map(t_vs_t1: Dict[str, Any]) -> Dict[str, Tuple[str, str]]:
    """Map each company code to (diff_status, diff_tag) from latest T vs T-1 bundle."""
    status_map: Dict[str, Tuple[str, str]] = {}

    for item in t_vs_t1.get("streak_paused") or []:
        code = str(item.get("code") or "").zfill(5)
        if code:
            status_map[code] = ("streak_paused", DIFF_TAGS["streak_paused"])

    for item in t_vs_t1.get("paused") or []:
        code = str(item.get("code") or "").zfill(5)
        if code:
            status_map[code] = ("paused", DIFF_TAGS["paused"])

    for item in t_vs_t1.get("continuing") or []:
        code = str(item.get("code") or "").zfill(5)
        if code:
            status_map[code] = ("continuing", DIFF_TAGS["continuing"])

    for item in t_vs_t1.get("newly_joined") or []:
        code = str(item.get("code") or "").zfill(5)
        if not code:
            continue
        if item.get("sub_type") == "resumed":
            status_map[code] = ("resumed", DIFF_TAGS["resumed"])
        else:
            status_map[code] = ("newly_joined", DIFF_TAGS["newly_joined"])

    return status_map


def _extract_years_from_shards(db_dir: Path) -> List[int]:
    years: List[int] = []
    for p in sorted(db_dir.glob("ledger_*.json")):
        suffix = p.stem.replace("ledger_", "")
        if suffix.isdigit():
            years.append(int(suffix))
    return years


def _refresh_recent_reports(
    data_dir: Path,
    limit_reports: int,
) -> List[str]:
    reports_dir = data_dir / "reports"
    xlsx_dir = data_dir / "xlsx"
    xls_dir = data_dir / "xls"
    for d in (reports_dir, xlsx_dir, xls_dir):
        d.mkdir(parents=True, exist_ok=True)

    dates = eng.find_available_publish_dates(limit=limit_reports, max_lookback_days=45)
    if not dates:
        raise RuntimeError("No non-empty HKEX buyback publish dates found.")

    processed: Set[str] = set()
    for pub_date in dates:
        print(f"[sync] Fetching HKEX buyback report for {pub_date} ...")
        try:
            report = eng.fetch_and_analyze_report(pub_date)
        except FileNotFoundError:
            print(f"[sync] Skipping empty/holiday report for {pub_date}")
            _remove_report_assets(pub_date, reports_dir, xlsx_dir, xls_dir)
            continue
        _write_report_assets(report, reports_dir, xlsx_dir, xls_dir)
        processed.add(pub_date)

    # Refresh archived non-empty .xls files and remove any empty holiday stubs
    for xls_file in sorted(xls_dir.glob("*.xls"), reverse=True):
        arch_date = xls_file.stem
        if arch_date in processed:
            continue
        print(f"[sync] Refreshing archived report JSON for {arch_date} ...")
        report = eng.parse_official_xls(
            raw_bytes=xls_file.read_bytes(),
            publish_date=arch_date,
            source_url=eng.build_report_url(arch_date),
        )
        if not report.all_records:
            print(f"[sync] Removing empty archived holiday stub {arch_date}")
            _remove_report_assets(arch_date, reports_dir, xlsx_dir, xls_dir)
            continue
        _write_report_assets(report, reports_dir, xlsx_dir, xls_dir)
        processed.add(arch_date)

    all_dates = sorted((p.stem for p in reports_dir.glob("*.json")), reverse=True)
    meta = {
        "dates": all_dates,
        "latest": all_dates[0],
        "hkt_today": eng.hkt_today().isoformat(),
        "updated_at_hkt": datetime.now(HKT).strftime("%Y-%m-%d %H:%M:%S HKT"),
    }
    (data_dir / "dates.json").write_text(
        json.dumps(meta, ensure_ascii=False, indent=2),
        encoding="utf-8",
    )
    return all_dates


def main(
    full: bool = False,
    no_docs_mirror: bool = False,
    limit_reports: int = 15,
    max_age_days: float = 7.0,
) -> None:
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")

    data_dir = PUBLIC_DIR / "data"
    db_dir = data_dir / "db"
    fin_shards_dir = db_dir / "financials"
    db_dir.mkdir(parents=True, exist_ok=True)
    fin_shards_dir.mkdir(parents=True, exist_ok=True)

    # 1. Fetch live FX rates once so history_collector & financials_engine match exactly
    fx = fin.fetch_fx_to_hkd()
    print(f"[sync] FX to HKD: {json.dumps(fx, ensure_ascii=False)}")

    # 2. Build/update 2024-2026 HKEX buyback ledger & stats
    is_full = full or not (db_dir / "ledger_2024.json").exists()
    print(f"[sync] Collecting HKEX buyback history (full={is_full}) ...")
    hist = hc.collect_history(
        output_db_dir=db_dir,
        fx_to_hkd=fx,
        full=is_full,
        write_shards=True,
    )
    company_stats: Dict[str, Dict[str, Any]] = hist["company_stats"]
    diffs: Dict[str, Any] = hist["diffs"]
    print(
        f"[sync] History ready: mode={hist['stats']['mode']}, "
        f"trading_dates={hist['stats']['total_trading_dates']}, "
        f"rows={hist['stats']['total_rows']}, "
        f"companies={hist['stats']['total_companies']}, "
        f"latest_pd={hist['latest_publish_date']}, latest_td={hist['latest_trading_date']}, "
        f"failed={len(hist['stats']['failed_dates'])}, elapsed={hist['stats']['elapsed_seconds']}s"
    )
    if hist["stats"]["failed_dates"]:
        print(f"[sync] WARNING failed_dates: {hist['stats']['failed_dates'][:10]}")

    # 3. Fetch 3-year 3-statement financials, live quotes & valuation summaries
    codes = list(company_stats.keys())
    print(f"[sync] Fetching 3-year 3-statement financials & quotes for {len(codes)} companies ...")
    valuation_summaries, fin_stats = fin.build_financials_and_valuations(
        codes=codes,
        buyback_stats=company_stats,
        fx_to_hkd=fx,
        max_age_days=max_age_days,
        output_shards_dir=fin_shards_dir,
    )
    print(
        f"[sync] Financials ready: with_financials={fin_stats['with_financials']}/{fin_stats['total_codes']}, "
        f"with_live_quotes={fin_stats['with_live_quotes']}, "
        f"org_types={json.dumps(fin_stats['org_type_counts'], ensure_ascii=False)}"
    )

    # 4. Merge company stats + valuation summaries + latest diff status
    diff_status_map = _build_diff_status_map(diffs.get("t_vs_t1") or {})
    companies: List[Dict[str, Any]] = []
    for code, bstat in company_stats.items():
        merged = dict(bstat)
        val = valuation_summaries.get(code)
        if val:
            merged.update(val)
        d_status, d_tag = diff_status_map.get(code, ("inactive", DIFF_TAGS["inactive"]))
        merged["diff_status"] = d_status
        merged["diff_tag"] = d_tag
        companies.append(merged)

    companies.sort(
        key=lambda c: (
            -(float(c.get("buyback_ttm_hkd") or 0.0)),
            -(float(c.get("buyback_all_hkd") or 0.0)),
            str(c.get("code") or ""),
        )
    )
    _write_json_compact(db_dir / "companies.json", companies)

    # 5. Write diff_latest.json
    _write_json_compact(db_dir / "diff_latest.json", diffs)

    # 6. Write manifest.json (schema_version: 2)
    now_hkt = datetime.now(HKT).strftime("%Y-%m-%d %H:%M:%S HKT")
    years = _extract_years_from_shards(db_dir)
    manifest: Dict[str, Any] = {
        "schema_version": 2,
        "updated_at_hkt": now_hkt,
        "hkt_today": eng.hkt_today().isoformat(),
        "start_date": "2024-01-01",
        "latest_trading_date": hist["latest_trading_date"],
        "latest_publish_date": hist["latest_publish_date"],
        "trading_dates": hist["trading_dates"],
        "years": years,
        "total_records": len(hist["rows"]),
        "total_companies": len(companies),
        "financials_covered": fin_stats["with_financials"],
        "financial_years_count": 3,
        "market_monthly": hist["market_series"]["market_monthly"],
        "market_yearly": hist["market_series"]["market_yearly"],
        "fx_to_hkd": fx,
    }
    _write_json_compact(db_dir / "manifest.json", manifest)

    # 7. Refresh latest non-empty 6-sheet Excel reports
    all_dates = _refresh_recent_reports(data_dir, limit_reports=limit_reports)

    # 8. Mirror pwa/public -> docs/ for GitHub Pages unless skipped
    if no_docs_mirror:
        print("[sync] --no-docs-mirror set; skipping docs/ mirror.")
    else:
        if DOCS_DIR.exists():
            shutil.rmtree(DOCS_DIR)
        shutil.copytree(PUBLIC_DIR, DOCS_DIR)
        (DOCS_DIR / ".nojekyll").write_text("", encoding="utf-8")
        print(f"[sync] Mirrored pwa/public -> docs/ ({len(all_dates)} report dates).")

    print(
        f"[sync] DONE: {len(hist['trading_dates'])} trading dates, "
        f"{len(hist['rows'])} records, {len(companies)} companies, "
        f"{fin_stats['with_financials']} w/ 3Y financials, "
        f"{len(all_dates)} 6-sheet Excel reports."
    )


def _cli() -> None:
    parser = argparse.ArgumentParser(
        description="Sync HKEX 2024-2026 buyback DB, 3Y 3-statement financials & recent 6-sheet Excel reports."
    )
    parser.add_argument(
        "--full",
        action="store_true",
        help="Force full 2024-01-01..present ledger backfill (auto-enabled if ledger_2024.json is missing).",
    )
    parser.add_argument(
        "--no-docs-mirror",
        action="store_true",
        help="Do not mirror pwa/public/ into docs/.",
    )
    parser.add_argument(
        "--limit-reports",
        type=int,
        default=15,
        help="Number of latest non-empty 6-sheet Excel reports to fetch (default: 15).",
    )
    parser.add_argument(
        "--max-age-days",
        type=float,
        default=7.0,
        help="Max age in days for cached Eastmoney financials in /tmp/hkex_fin_cache.json (default: 7).",
    )
    args = parser.parse_args()
    main(
        full=args.full,
        no_docs_mirror=args.no_docs_mirror,
        limit_reports=args.limit_reports,
        max_age_days=args.max_age_days,
    )


if __name__ == "__main__":
    _cli()
