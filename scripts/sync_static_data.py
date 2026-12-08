#!/usr/bin/env python3
"""Pre-fetch recent HKEX daily share buyback reports into static JSON/XLSX/XLS assets
and mirror pwa/public into docs/ for zero-backend GitHub Pages hosting."""

from __future__ import annotations

import json
import shutil
import sys
from datetime import datetime, timezone, timedelta
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BACKEND_DIR = ROOT / "pwa" / "backend"
PUBLIC_DIR = ROOT / "pwa" / "public"
DOCS_DIR = ROOT / "docs"

sys.path.insert(0, str(BACKEND_DIR))
import buyback_engine as eng  # noqa: E402


def _write_report_assets(
    report: eng.BuybackReportResult,
    reports_dir: Path,
    xlsx_dir: Path,
    xls_dir: Path,
) -> None:
    pub_date = report.publish_date
    api_dict = report.to_api_dict()
    (reports_dir / f"{pub_date}.json").write_text(
        json.dumps(api_dict, ensure_ascii=False, separators=(",", ":")),
        encoding="utf-8",
    )
    xlsx_bytes = eng.export_analysis_xlsx(report, price_decimals=2)
    (xlsx_dir / f"{pub_date}.xlsx").write_bytes(xlsx_bytes)
    xls_path = xls_dir / f"{pub_date}.xls"
    xls_path.write_bytes(report.raw_bytes)


def main(limit: int = 12) -> None:
    data_dir = PUBLIC_DIR / "data"
    reports_dir = data_dir / "reports"
    xlsx_dir = data_dir / "xlsx"
    xls_dir = data_dir / "xls"
    for d in (reports_dir, xlsx_dir, xls_dir):
        d.mkdir(parents=True, exist_ok=True)

    dates = eng.find_available_publish_dates(limit=limit)
    if not dates:
        raise RuntimeError("No HKEX buyback publish dates found.")

    processed = set()
    for pub_date in dates:
        print(f"[sync] Fetching HKEX buyback report for {pub_date} ...")
        report = eng.fetch_and_analyze_report(pub_date)
        _write_report_assets(report, reports_dir, xlsx_dir, xls_dir)
        processed.add(pub_date)

    # Re-parse any older archived .xls files so every cached date has full 6-sheet JSON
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
        _write_report_assets(report, reports_dir, xlsx_dir, xls_dir)
        processed.add(arch_date)

    all_dates = sorted((p.stem for p in reports_dir.glob("*.json")), reverse=True)
    hkt = timezone(timedelta(hours=8))
    meta = {
        "dates": all_dates,
        "latest": all_dates[0],
        "hkt_today": eng.hkt_today().isoformat(),
        "updated_at_hkt": datetime.now(hkt).strftime("%Y-%m-%d %H:%M:%S HKT"),
    }
    (data_dir / "dates.json").write_text(
        json.dumps(meta, ensure_ascii=False, indent=2),
        encoding="utf-8",
    )

    # Sync pwa/public -> docs/ for GitHub Pages
    if DOCS_DIR.exists():
        shutil.rmtree(DOCS_DIR)
    shutil.copytree(PUBLIC_DIR, DOCS_DIR)
    (DOCS_DIR / ".nojekyll").write_text("", encoding="utf-8")
    print(f"[sync] Completed {len(all_dates)} dates -> pwa/public/data & docs/")


if __name__ == "__main__":
    main()
