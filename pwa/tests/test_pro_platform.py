"""Comprehensive verification suite for HKEX Buyback Pro (2024-2026 DB, 3Y 3-statements, API, iOS)."""

from __future__ import annotations

import json
import os
import re
import socket
import subprocess
import sys
import time
import unittest
import urllib.error
import urllib.request
from collections import Counter
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
BACKEND_DIR = REPO_ROOT / "pwa" / "backend"
PUBLIC_DIR = REPO_ROOT / "pwa" / "public"
DOCS_DIR = REPO_ROOT / "docs"
DB_DIR = PUBLIC_DIR / "data" / "db"
FIN_DIR = DB_DIR / "financials"
XLS_CACHE_DIR = Path("/tmp/hkex_raw_xls_cache")
IOS_DIR = REPO_ROOT / "ios"
PBXPROJ_PATH = IOS_DIR / "HKEXBuybackApp.xcodeproj" / "project.pbxproj"

sys.path.insert(0, str(BACKEND_DIR))
import buyback_engine as eng  # noqa: E402


def _load_xls_bytes(publish_date: str) -> bytes:
    compact = publish_date.replace("-", "")
    candidates = [
        XLS_CACHE_DIR / f"SRRPT{compact}.xls",
        PUBLIC_DIR / "data" / "xls" / f"{publish_date}.xls",
    ]
    for path in candidates:
        if path.exists():
            return path.read_bytes()
    url = f"https://www3.hkexnews.hk/reports/sharerepur/documents/SRRPT{compact}.xls"
    return eng.http_get_bytes(url, timeout=20)


def _find_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def _http_json(url: str, timeout: float = 15.0) -> tuple[int, object]:
    req = urllib.request.Request(url, headers={"Accept": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            body = resp.read().decode("utf-8")
            return resp.status, json.loads(body)
    except urllib.error.HTTPError as exc:
        body = exc.read().decode("utf-8", errors="replace")
        try:
            payload = json.loads(body)
        except Exception:
            payload = {"raw": body}
        return exc.code, payload


class TestBuybackParsingSchemas(unittest.TestCase):
    def test_pre_reform_11col_2024_01_03(self) -> None:
        raw = _load_xls_bytes("2024-01-03")
        report = eng.parse_official_xls(
            raw_bytes=raw,
            publish_date="2024-01-03",
            source_url="https://www3.hkexnews.hk/reports/sharerepur/documents/SRRPT20240103.xls",
        )
        self.assertGreater(len(report.all_records), 0)
        self.assertGreater(len(report.target_records), 0)
        self.assertEqual(report.target_trading_date, "2024-01-02")
        for rec in report.all_records:
            self.assertEqual(rec.for_cancellation, rec.shares)
            self.assertEqual(rec.for_treasury, 0)
            self.assertEqual(rec.total_repurchased, rec.shares)
            if rec.high_price is not None:
                self.assertIsNotNone(rec.low_price)
                self.assertGreaterEqual(rec.high_price, rec.low_price)

    def test_post_reform_14col_2024_06_12(self) -> None:
        raw = _load_xls_bytes("2024-06-12")
        report = eng.parse_official_xls(
            raw_bytes=raw,
            publish_date="2024-06-12",
            source_url="https://www3.hkexnews.hk/reports/sharerepur/documents/SRRPT20240612.xls",
        )
        self.assertGreater(len(report.all_records), 0)
        self.assertGreater(len(report.target_records), 0)
        self.assertEqual(report.target_trading_date, "2024-06-11")
        has_cancel_or_treasury = any(
            (r.for_cancellation or 0) > 0 or (r.for_treasury or 0) > 0
            for r in report.all_records
        )
        self.assertTrue(has_cancel_or_treasury)
        # On Day 1 of HKEX's 2024-06-11 treasury shares reform, official SRRPT20240612.xls
        # contains 2 issuer filing typos (09959 & 01945 pasted cumulative shares into col 10).
        self.assertGreater(report.qa.get("cancel_treasury_checkable", 0), 35)
        mismatched_codes = sorted(
            r.code
            for r in report.all_records
            if r.total_repurchased is not None
            and r.for_cancellation is not None
            and r.for_treasury is not None
            and r.for_cancellation + r.for_treasury != r.total_repurchased
        )
        self.assertEqual(mismatched_codes, ["01945", "09959"])
        self.assertEqual(report.qa.get("cancel_treasury_failed", 0), 2)

    def test_latest_report_2026_12_24(self) -> None:
        raw = _load_xls_bytes("2026-12-24")
        report = eng.parse_official_xls(
            raw_bytes=raw,
            publish_date="2026-12-24",
            source_url="https://www3.hkexnews.hk/reports/sharerepur/documents/SRRPT20261224.xls",
        )
        self.assertGreater(len(report.target_records), 50)
        self.assertEqual(report.target_trading_date, "2026-12-23")
        self.assertEqual(report.qa.get("high_lt_low_errors", 0), 0)
        self.assertEqual(report.qa.get("cancel_treasury_failed", 0), 0)

    def test_holiday_stub_2026_12_25_raises_file_not_found(self) -> None:
        with self.assertRaises(FileNotFoundError):
            eng.fetch_and_analyze_report("2026-12-25")


class TestDatabaseIntegrity(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.manifest = json.loads((DB_DIR / "manifest.json").read_text(encoding="utf-8"))
        cls.companies = json.loads((DB_DIR / "companies.json").read_text(encoding="utf-8"))
        cls.diff_latest = json.loads((DB_DIR / "diff_latest.json").read_text(encoding="utf-8"))
        cls.ledgers = {
            yr: json.loads((DB_DIR / f"ledger_{yr}.json").read_text(encoding="utf-8"))
            for yr in (2024, 2025, 2026)
        }
        cls.fin_shards = {
            d: json.loads((FIN_DIR / f"fin_{d}.json").read_text(encoding="utf-8"))
            for d in range(10)
        }
        cls.companies_by_code = {c["code"]: c for c in cls.companies}

    def test_manifest_and_ledger_counts(self) -> None:
        trading_dates = self.manifest["trading_dates"]
        self.assertGreater(len(trading_dates), 700)
        self.assertTrue(trading_dates[0].startswith("2024-01"))
        self.assertEqual(trading_dates[-1], self.manifest["latest_trading_date"])
        self.assertGreaterEqual(self.manifest["latest_trading_date"], "2026-12-25")
        self.assertGreaterEqual(self.manifest["latest_publish_date"], "2026-12-28")
        self.assertEqual(self.manifest.get("financial_years_count"), 3)
        self.assertEqual(trading_dates, sorted(set(trading_dates)))

        ledger_total = sum(len(shard["rows"]) for shard in self.ledgers.values())
        self.assertEqual(self.manifest["total_records"], ledger_total)
        self.assertEqual(self.manifest["total_companies"], len(self.companies))
        for yr, shard in self.ledgers.items():
            self.assertEqual(shard["year"], yr)
            self.assertEqual(len(shard["columns"]), 15)
            self.assertGreater(len(shard["rows"]), 0)
            self.assertTrue(all(len(r) == 15 for r in shard["rows"]))
            # 2026-12-25 is a HK public holiday stub publish_date (never emitted as pd).
            self.assertFalse(any(r[1] == "2026-12-25" for r in shard["rows"]))
            if yr == 2026:
                td_2026_12_25 = [r for r in shard["rows"] if r[0] == "2026-12-25"]
                self.assertGreater(len(td_2026_12_25), 0)
                for row in td_2026_12_25:
                    # Legitimate Mainland A-share RMB buybacks reported in post-holiday SRRPT20261228.xls.
                    self.assertNotEqual(row[7], "HKD", f"Unexpected HKD row on HK holiday 2026-12-25: {row}")
                    self.assertEqual(row[7], "RMB", f"Expected RMB A-share row on 2026-12-25: {row}")
                    self.assertGreaterEqual(row[1], "2026-12-28", f"Unexpected publish_date for 2026-12-25 row: {row}")

    def test_three_year_three_statements_all_shards(self) -> None:
        covered_entries = 0
        over_3 = []
        empty_stubs = []
        misaligned = []
        for d, shard in self.fin_shards.items():
            for code, entry in shard.items():
                self.assertEqual(code[-1], str(d))
                years = entry.get("years") or []
                if len(years) > 3:
                    over_3.append((code, len(years)))
                elif len(years) == 0:
                    empty_stubs.append(code)
                else:
                    covered_entries += 1
                h3 = entry.get("highlights_3y") or {}
                h5 = entry.get("highlights_5y") or {}
                if h3.get("years") != years or h5.get("years") != years:
                    misaligned.append((code, years, h3.get("years"), h5.get("years")))
                for key, arr in h3.items():
                    if isinstance(arr, list) and len(arr) != len(years):
                        misaligned.append((code, f"h3.{key}", len(arr), len(years)))
                for key, arr in h5.items():
                    if isinstance(arr, list) and len(arr) != len(years):
                        misaligned.append((code, f"h5.{key}", len(arr), len(years)))

        self.assertEqual(over_3, [], f"Companies with >3 annual years: {over_3[:10]}")
        self.assertEqual(sorted(empty_stubs), ["00435", "00823", "01426"], f"Unexpected empty stubs: {empty_stubs}")
        self.assertEqual(misaligned, [], f"Misaligned highlights: {misaligned[:10]}")
        self.assertEqual(self.manifest["financials_covered"], covered_entries)

        for code, expected_org in (("00700", "一般企業"), ("00005", "銀行"), ("01299", "保險")):
            entry = self.fin_shards[int(code[-1])][code]
            self.assertEqual(entry["org_type"], expected_org)
            self.assertGreater(len(entry["income_statement"]), 8)
            self.assertGreater(len(entry["balance_sheet"]), 8)
            self.assertGreater(len(entry["cashflow_statement"]), 8)

    def test_diff_set_invariants(self) -> None:
        for mode in ("t_vs_t1", "5d_vs_prev5d", "20d_vs_prev20d"):
            bundle = self.diff_latest[mode]
            self.assertGreater(len(bundle["period_a"]), 0, mode)
            self.assertGreater(len(bundle["period_b"]), 0, mode)
            joined = {x["code"] for x in bundle["newly_joined"]}
            paused = {x["code"] for x in bundle["paused"]}
            continuing = {x["code"] for x in bundle["continuing"]}
            self.assertEqual(joined & paused, set(), f"{mode}: joined & paused overlap")
            self.assertEqual(joined & continuing, set(), f"{mode}: joined & continuing overlap")
            self.assertEqual(paused & continuing, set(), f"{mode}: paused & continuing overlap")

    def test_valuation_math_sanity(self) -> None:
        for code in ("00700", "00005"):
            c = self.companies_by_code[code]
            div_y = c.get("dividend_yield_pct")
            buy_y = c.get("buyback_yield_ttm_pct")
            sh_y = c.get("shareholder_yield_pct")
            self.assertIsNotNone(div_y)
            self.assertIsNotNone(buy_y)
            self.assertIsNotNone(sh_y)
            self.assertAlmostEqual(sh_y, div_y + buy_y, delta=0.05)

            alpha = c.get("alpha_score")
            self.assertIsNotNone(alpha)
            self.assertGreaterEqual(alpha, 0)
            self.assertLessEqual(alpha, 100)

            price = c.get("price")
            self.assertIsNotNone(price)
            for vwap_key, pct_key in (
                ("vwap_90d_hkd", "price_vs_vwap_90d_pct"),
                ("vwap_all_hkd", "price_vs_vwap_all_pct"),
            ):
                vwap = c.get(vwap_key)
                pct = c.get(pct_key)
                if vwap and pct is not None:
                    expected_pct = (price - vwap) / vwap * 100.0
                    self.assertAlmostEqual(pct, expected_pct, delta=0.15, msg=f"{code} {pct_key}")

    def test_file_sizes_and_docs_mirror(self) -> None:
        for root in (PUBLIC_DIR, DOCS_DIR):
            oversized = [
                (str(p), p.stat().st_size)
                for p in root.rglob("*")
                if p.is_file() and p.stat().st_size > 5 * 1024 * 1024
            ]
            self.assertEqual(oversized, [], f"Files > 5 MB in {root}: {oversized}")
        self.assertTrue((DOCS_DIR / ".nojekyll").exists())
        pub_files = {str(p.relative_to(PUBLIC_DIR)) for p in PUBLIC_DIR.rglob("*") if p.is_file()}
        doc_files = {str(p.relative_to(DOCS_DIR)) for p in DOCS_DIR.rglob("*") if p.is_file()}
        self.assertEqual(doc_files - pub_files, {".nojekyll"})
        self.assertEqual(pub_files - doc_files, set())


class TestFastAPIEndpoints(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.proc = None
        cls.client = None
        try:
            import httpx  # noqa: F401
            from fastapi.testclient import TestClient
            import app as fastapi_app

            os.environ["DISABLE_AUTO_SYNC"] = "1"
            cls.client = TestClient(fastapi_app.app)
        except Exception:
            cls.port = _find_free_port()
            cls.base_url = f"http://127.0.0.1:{cls.port}"
            env = dict(os.environ)
            env["DISABLE_AUTO_SYNC"] = "1"
            env.pop("ACCESS_PASSWORD", None)
            cls.proc = subprocess.Popen(
                [
                    sys.executable,
                    "-m",
                    "uvicorn",
                    "app:app",
                    "--host",
                    "127.0.0.1",
                    "--port",
                    str(cls.port),
                ],
                cwd=str(BACKEND_DIR),
                env=env,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
            )
            deadline = time.time() + 15.0
            while time.time() < deadline:
                try:
                    code, _ = _http_json(f"{cls.base_url}/api/health", timeout=2.0)
                    if code == 200:
                        return
                except Exception:
                    time.sleep(0.25)
            raise RuntimeError("uvicorn failed to start within 15s")

    @classmethod
    def tearDownClass(cls) -> None:
        if cls.proc is not None:
            cls.proc.terminate()
            try:
                cls.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                cls.proc.kill()
                cls.proc.wait(timeout=5)

    def _get(self, path: str) -> tuple[int, object]:
        if self.client is not None:
            resp = self.client.get(path)
            return resp.status_code, resp.json()
        return _http_json(f"{self.base_url}{path}")

    def test_v1_endpoints(self) -> None:
        st, body = self._get("/api/health")
        self.assertEqual(st, 200)
        self.assertEqual(body["status"], "ok")

        st, body = self._get("/api/dates")
        self.assertEqual(st, 200)
        self.assertIn("2026-12-24", body["dates"])
        self.assertNotIn("2026-12-25", body["dates"])

        st, _ = self._get("/api/report?date=2026-12-25")
        self.assertEqual(st, 404)

    def test_v2_endpoints(self) -> None:
        st, manifest = self._get("/api/v2/manifest")
        self.assertEqual(st, 200)
        self.assertGreaterEqual(manifest["latest_trading_date"], "2026-12-25")
        self.assertGreaterEqual(manifest["latest_publish_date"], "2026-12-28")

        st, companies = self._get("/api/v2/companies")
        self.assertEqual(st, 200)
        self.assertEqual(len(companies), manifest["total_companies"])

        st, scr = self._get("/api/v2/screener?preset=cash_cow&min_shareholder_yield=5&sort=shareholder_yield")
        self.assertEqual(st, 200)
        self.assertGreater(scr["total"], 0)
        self.assertTrue(all((x.get("shareholder_yield_pct") or 0) >= 5 for x in scr["items"]))

        st, diff = self._get("/api/v2/diff?mode=custom&date_a=2026-12-23&date_b=2024-12-23")
        self.assertEqual(st, 200)
        self.assertEqual(diff["period_a"], ["2026-12-23"])
        self.assertEqual(diff["period_b"], ["2024-12-23"])
        self.assertGreater(
            len(diff["newly_joined"]) + len(diff["paused"]) + len(diff["continuing"]),
            0,
        )

        st, comp = self._get("/api/v2/company/00700")
        self.assertEqual(st, 200)
        self.assertEqual(comp["code"], "00700")
        self.assertEqual(len(comp["financials"]["years"]), 3)
        self.assertGreater(len(comp["transactions"]), 100)

        st, fin = self._get("/api/v2/financials/00005")
        self.assertEqual(st, 200)
        self.assertEqual(fin["org_type"], "銀行")
        self.assertEqual(len(fin["years"]), 3)

        st, _ = self._get("/api/v2/company/99999")
        self.assertEqual(st, 404)


class TestIOSProjectIntegrity(unittest.TestCase):
    def test_pbxproj_integrity_and_swift_labels(self) -> None:
        text = PBXPROJ_PATH.read_text(encoding="utf-8")

        # Balanced braces (ignore strings/comments loosely; pbxproj uses simple ASCII syntax)
        cleaned = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
        cleaned = re.sub(r'"(?:\\.|[^"\\])*"', '""', cleaned)
        self.assertEqual(cleaned.count("{"), cleaned.count("}"), "Unbalanced braces in project.pbxproj")
        self.assertEqual(cleaned.count("("), cleaned.count(")"), "Unbalanced parens in project.pbxproj")

        # Unique 24-hex object definitions inside `objects = { ... };`
        obj_section_match = re.search(r"objects = \{(.*)\};\s*rootObject", text, flags=re.S)
        self.assertIsNotNone(obj_section_match)
        obj_text = obj_section_match.group(1)
        defined_ids = re.findall(r"^\t\t([A-F0-9]{24}) (?:/\*.*?\*/ )?= \{", obj_text, flags=re.M)
        counts = Counter(defined_ids)
        dups = {k: v for k, v in counts.items() if v > 1}
        self.assertEqual(dups, {}, f"Duplicate UUIDs in pbxproj: {dups}")

        swift_files = sorted(p.name for p in (IOS_DIR / "HKEXBuybackApp").rglob("*.swift"))
        self.assertEqual(len(swift_files), 20, f"Expected 20 Swift files, found {len(swift_files)}: {swift_files}")

        build_phase_match = re.search(
            r"isa = PBXSourcesBuildPhase;.*?files = \((.*?)\);",
            text,
            flags=re.S,
        )
        self.assertIsNotNone(build_phase_match)
        sources_block = build_phase_match.group(1)

        for name in swift_files:
            ref_hits = re.findall(rf"path = {re.escape(name)};", text)
            self.assertEqual(len(ref_hits), 1, f"PBXFileReference count for {name}: {len(ref_hits)}")
            src_hits = re.findall(rf"/\* {re.escape(name)} in Sources \*/", sources_block)
            self.assertEqual(len(src_hits), 1, f"PBXSourcesBuildPhase count for {name}: {len(src_hits)}")

        storekit_refs = re.findall(r"path = HKEXBuybackPro\.storekit;", text)
        self.assertEqual(len(storekit_refs), 1, "HKEXBuybackPro.storekit PBXFileReference must appear once")
        res_phase_match = re.search(
            r"isa = PBXResourcesBuildPhase;.*?files = \((.*?)\);",
            text,
            flags=re.S,
        )
        self.assertIsNotNone(res_phase_match)
        # Keep .storekit out of the shipped app bundle (referenced only via .xcscheme LaunchAction).
        self.assertEqual(
            len(re.findall(r"HKEXBuybackPro\.storekit in Resources", res_phase_match.group(1))),
            0,
            "HKEXBuybackPro.storekit must NOT be embedded in PBXResourcesBuildPhase",
        )

        # Swift label sanity: no stray 五年三表, highlights_5y Codable key preserved
        found_highlights_5y = False
        for path in (IOS_DIR / "HKEXBuybackApp").rglob("*.swift"):
            content = path.read_text(encoding="utf-8")
            self.assertNotIn("五年三表", content, f"Stray 五年三表 in {path}")
            if "highlights_5y" in content:
                found_highlights_5y = True
        self.assertTrue(found_highlights_5y, "highlights_5y Codable key missing from Swift models")


class TestLegalPagesAndPWASearch(unittest.TestCase):
    def test_legal_and_support_pages_bilingual_disclosures(self) -> None:
        required_tokens = {
            "privacy.html": [
                'name="color-scheme" content="light dark"',
                'lang="en"',
                "NSPrivacyTracking",
                "UserDefaults",
                "CA92.1",
                "StoreKit 2",
                "2026-12-28",
                "./support.html",
            ],
            "terms.html": [
                'name="color-scheme" content="light dark"',
                'lang="en"',
                "3.1.2(c)",
                "HK$18.00",
                "HK$168.00",
                "hk.buyback.pro.monthly.18",
                "hk.buyback.pro.yearly.168",
                "stdeula",
                "非投資建議免責聲明",
                "Not Investment Advice",
                "HKEXnews",
                "Eastmoney",
                "2026-12-28",
            ],
            "support.html": [
                'name="color-scheme" content="light dark"',
                'lang="en"',
                "08:35",
                "10:05",
                "18:15",
                "BGAppRefreshTask",
                "Restore Purchases",
                "https://github.com/gemcodex/hkex-buyback-excel/issues",
                "2026-12-25",
                "非投資建議免責聲明",
                "./privacy.html",
                "./terms.html",
            ],
        }
        for filename, tokens in required_tokens.items():
            pub_path = PUBLIC_DIR / filename
            doc_path = DOCS_DIR / filename
            self.assertTrue(pub_path.exists(), f"Missing {pub_path}")
            self.assertTrue(doc_path.exists(), f"Missing {doc_path}")
            pub_bytes = pub_path.read_bytes()
            self.assertEqual(pub_bytes, doc_path.read_bytes(), f"{filename} differs between pwa/public and docs")
            text = pub_bytes.decode("utf-8")
            for token in tokens:
                self.assertIn(token, text, f"Missing required disclosure {token!r} in {filename}")

    def test_pwa_search_fixes_leading_zero_substring_bug(self) -> None:
        app_js = (PUBLIC_DIR / "app.js").read_text(encoding="utf-8")
        self.assertNotIn('.replace(/^0+/, "").includes(stripped)', app_js)
        self.assertNotIn('const stripped = q.replace(/^0+/, "");', app_js)
        self.assertIn("function matchesStockQuery(", app_js)
        self.assertGreaterEqual(len(re.findall(r"\bmatchesStockQuery\(", app_js)), 4)

        index_html = (PUBLIC_DIR / "index.html").read_text(encoding="utf-8")
        sw_js = (PUBLIC_DIR / "sw.js").read_text(encoding="utf-8")
        self.assertIn("app.js?v=6", index_html)
        self.assertIn("styles.css?v=6", index_html)
        self.assertIn('CACHE_NAME = "hkex-buyback-pwa-v6"', sw_js)
        self.assertIn("app.js?v=6", sw_js)

        fn_match = re.search(
            r"(function normCode\(c\)\s*\{.*?\n  \}\n\n  function matchesStockQuery\(.*?\n  \})",
            app_js,
            flags=re.S,
        )
        self.assertIsNotNone(fn_match, "Could not extract normCode/matchesStockQuery from app.js")
        js_check = fn_match.group(1) + """
const fs = require("fs");
const companies = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
const codes = (q, incCur = false) => companies.filter((c) => matchesStockQuery(c, q, incCur)).map((c) => c.code);
const synthetic = [
  { code: "00001", name_zh: "長和", company_en: "CKH HOLDINGS", currency: "HKD" },
  { code: "00005", name_zh: "匯豐控股", company_en: "HSBC HOLDINGS", currency: "HKD" },
  { code: "00700", name_zh: "騰訊控股", company_en: "TENCENT", currency: "HKD" },
  { code: "01361", name_zh: "361度", company_en: "361 DEGREES", currency: "HKD" },
  { code: "00358", name_zh: "江西銅業", company_en: "JIANGXI COPPER", currency: "RMB" },
];
const sc = (q, incCur = false) => synthetic.filter((c) => matchesStockQuery(c, q, incCur)).map((c) => c.code);
console.log(JSON.stringify({
  db_00005: codes("00005"),
  db_00001: codes("00001"),
  db_700: codes("700"),
  db_hsbc: codes("HSBC"),
  db_tencent_zh: codes("騰訊"),
  syn_00001: sc("00001"),
  syn_361: sc("361"),
  syn_rmb_cur: sc("RMB", true),
  syn_rmb_nocur: sc("RMB", false),
  empty_match: matchesStockQuery(synthetic[0], "   "),
}));
"""
        proc = subprocess.run(
            ["node", "-e", js_check, str(DB_DIR / "companies.json")],
            capture_output=True,
            text=True,
            check=True,
        )
        res = json.loads(proc.stdout)
        self.assertEqual(res["db_00005"], ["00005"])
        self.assertEqual(res["db_00001"], [])
        self.assertEqual(res["db_700"], ["00700"])
        self.assertEqual(res["db_hsbc"], ["00005"])
        self.assertEqual(res["db_tencent_zh"], ["00700"])
        self.assertEqual(res["syn_00001"], ["00001"])
        self.assertEqual(res["syn_361"], ["01361"])
        self.assertEqual(res["syn_rmb_cur"], ["00358"])
        self.assertEqual(res["syn_rmb_nocur"], [])
        self.assertTrue(res["empty_match"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
