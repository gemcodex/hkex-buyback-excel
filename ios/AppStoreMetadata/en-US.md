# App Store Metadata — English (`en-US`)

## Basic Info
- **App Name (<=30 chars)**: `HKEX Buyback Pro`
- **Subtitle (<=30 chars)**: `Daily Buyback & 3Y Valuation`
- **Primary Category**: `Finance`
- **Secondary Category**: `Business`
- **Age Rating**: `4+`
- **Bundle ID**: `hk.investor.HKEXBuybackMonitor`
- **Version / Build**: `2.1.0` (`210`)

## Promotional Text (<=170 chars)
Auto-sync HKEX Main Board buybacks daily. Unlock T vs T-1 diff radars, streak alerts, 4 strategy screeners, 3Y 3-statement financials & 6-sheet Excel export. 7-day trial.

## Keywords (<=100 chars, comma-separated)
hkex,buyback,share repurchase,hong kong stocks,tencent,hsbc,financials,valuation,dividend,yield,xls

## Description
HKEX Buyback Pro is built for Hong Kong equity investors and fundamental analysts. It tracks official Hong Kong Exchanges and Clearing Limited (HKEXnews) Main Board daily share buyback reports (`SRRPT*.xls`) alongside public financial statements so you can spot capital-return signals with institutional clarity.

### Key Features
1. **Daily Auto-Updating Overview**
   - Uses iOS Background App Refresh (`BGAppRefreshTask`) to sync newly published HKEX trading day reports automatically
   - Covers 600+ Hong Kong-listed buyback issuers and 42,000+ official records from 2024–2026
   - Unified HKD charts comparing monthly trends, yearly totals, cancellation vs. treasury share splits
   - Includes a bundled offline seed overview for instant launch even without network access

2. **Trading-Day Diff & Streak Radar (Pro)**
   - Compare `T vs T-1`, `5D vs Prev 5D`, `20D vs Prev 20D`, or any custom date pair across 2024–2026
   - Highlights first-time entrants, resumed buybacks, paused issuers, broken streaks, and continuing buyers
   - Maintain a local watchlist with optional on-device local notifications (zero tracking, zero ads)

3. **Strategy Screener & Exact 5-Digit Stock Search**
   - 4 built-in preset strategies: Cash Cow High Shareholder Yield, Deep Discount Net-Cash Cancellers, Streak Kings, and Fresh Entrants
   - 12 fundamental & valuation filters: TTM buyback HKD, shareholder yield, 90D VWAP discount, cancellation purity, PE/PB/ROE, FCF, and net cash
   - Exact 5-digit stock-code matching (`00005` returns only HSBC Holdings, never substring false positives)

4. **3-Year 3-Statement Financials & Buyback Ledger (Pro; Free Samples: 00700 & 00005)**
   - Inspect 3 fiscal years plus latest interim Income Statement, Balance Sheet, Cash Flow Statement, and key ratios
   - Cross-check live prices against currency-matched 90D VWAP bands, 10% AGM mandate consumption, and funding quality

5. **Direct HKEX Daily Report & 6-Sheet Chinese Excel Export (Free)**
   - Parses official HKEX BIFF8 `.xls` files directly on iPhone (automatically skips 0-row public holiday stubs)
   - One-tap export of a QA-checked 6-sheet `.xlsx` report plus the original official `.xls` file

### Subscriptions (Subscription Group `21500001`)
- **Annual Plan (`hk.buyback.pro.yearly.168`, Save 22%)**: `HK$168.00 / year` (~HK$14/month), 7-day free trial for eligible new subscribers, Family Sharing enabled
- **Monthly Plan (`hk.buyback.pro.monthly.18`)**: `HK$18.00 / month`, 7-day free trial for eligible new subscribers, Family Sharing enabled

### Auto-Renewable Subscription Terms
Payment is charged to your Apple ID account at confirmation of purchase. Eligible new subscribers receive a 7-day free trial. Subscriptions automatically renew unless canceled at least 24 hours before the end of the current period or trial. Your account will be charged for renewal within 24 hours prior to the end of the current period. You can manage or cancel your subscription anytime in your App Store Account Settings. Any unused portion of a free trial period is forfeited when purchasing a subscription.

### Non-Investment-Advice Disclaimer
All buyback records, financial figures, and automated metrics are compiled from public sources solely for informational and research purposes. Nothing in this app constitutes investment advice, solicitation, or a recommendation to buy or sell any security. Investing involves risk; please verify official filings and make independent decisions.

## What's New in 2.1.0
- Added Annual Plan (HK$168/year, save 22%) and Offer Code redemption support
- Added iOS Background App Refresh (`BGAppRefreshTask`) and opt-in local watchlist / new trading-day alerts
- Added compact offline seed overview for instant cold starts
- Fixed exact 5-digit stock-code search (`00005`) and automatic skipping of 0-row holiday `.xls` stubs
- Hardened StoreKit 2 Release gating, App Store Guideline 3.1.2(c) disclosures, Privacy Manifest, and hosted legal pages

## Required URLs
- **Privacy Policy URL**: `https://gemcodex.github.io/hkex-buyback-excel/privacy.html`
- **Terms of Use (EULA) URL**: `https://gemcodex.github.io/hkex-buyback-excel/terms.html`
- **Support URL**: `https://gemcodex.github.io/hkex-buyback-excel/support.html`

## App Review Notes
1. **No Login Required / Public Data**: Core data comes directly from public HKEXnews `SRRPT*.xls` filings and the public read-only JSON database at `https://gemcodex.github.io/hkex-buyback-excel/data/db/`.
2. **Free Tier & Sample Access**: Free users can access Overview, direct HKEX Daily Report + 6-sheet Excel export, top 3 T vs T-1 diff rows, top 15 screener results, and full 3Y 3-statement financials for `00700` (Tencent) and `00005` (HSBC).
3. **StoreKit 2 Testing**: Both auto-renewable products (`hk.buyback.pro.monthly.18` and `hk.buyback.pro.yearly.168`, 7-day free trial, Family Sharing) belong to Subscription Group `21500001`. Sandbox Apple IDs can test purchase, upgrade/downgrade, Restore Purchases, and Offer Code redemption. All DEBUG preview switches are compiled out via `#if DEBUG` in Release builds.
4. **Privacy & Notifications**: Zero tracking, zero advertising, zero third-party analytics SDKs, and zero collected personal data (declared in `PrivacyInfo.xcprivacy`). Notifications are strictly opt-in local alerts.
5. **Financial Information Only**: No brokerage execution, trading tips, or personalized financial advice is offered.
