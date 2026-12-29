# App Store Connect & Automated Release Setup Guide (`v2.1.0`)

This guide walks through the one-time Apple Developer / App Store Connect setup required to enable automated signed builds & uploads via `.github/workflows/ios-appstore-release.yml` (or locally via `ios/scripts/archive_and_upload.sh`).

> **Security Note**: Never commit Apple Team IDs, API Key IDs, Issuer IDs, or `.p8` private keys into Git. Store them strictly as GitHub Actions Repository Secrets.

---

## 1. Prerequisites
- Active **Apple Developer Program** membership (Organization or Individual).
- App Record created in **App Store Connect**:
  - Platform: `iOS`
  - Primary Language: `Traditional Chinese (zh-Hant)` (add `English (U.S.)` localization)
  - Bundle ID: `hk.investor.HKEXBuybackMonitor` (register under **Certificates, Identifiers & Profiles** if not already created)
  - SKU: e.g. `HKEX-BUYBACK-PRO-IOS`
  - Name: `港股回購 Pro`

---

## 2. Create App Store Connect API Key & Configure GitHub Secrets

1. Sign in to **App Store Connect** → **Users and Access** → **Integrations** → **App Store Connect API**.
2. Click **+** (**Generate API Key**), name it `HKEXBuybackCI`, access role **App Manager** (minimum required to upload builds via `xcrun altool` and manage provisioning via `-allowProvisioningUpdates`).
3. Download the `AuthKey_<KEY_ID>.p8` file **once** (Apple does not allow re-downloading).
4. Record:
   - **Team ID**: Apple Developer Portal → Membership Details (10 uppercase alphanumeric chars)
   - **Key ID**: from the API Key table
   - **Issuer ID**: shown at the top of the App Store Connect API page
5. Base64-encode your `.p8` key without line wraps:
   - **macOS**: `base64 -i AuthKey_<KEY_ID>.p8 | tr -d '\n' | pbcopy`
   - **Linux**: `base64 -w 0 AuthKey_<KEY_ID>.p8`
6. Open GitHub repo **`gemcodex/hkex-buyback-excel`** → **Settings** → **Secrets and variables** → **Actions** → add these **4 Repository Secrets**:

| Secret Name | Value Source | Required |
|---|---|---|
| `APPLE_TEAM_ID` | 10-char Apple Developer Team ID | Yes |
| `ASC_KEY_ID` | App Store Connect API Key ID | Yes |
| `ASC_ISSUER_ID` | App Store Connect API Issuer ID (UUID) | Yes |
| `ASC_KEY_P8_BASE64` | Single-line Base64 of `AuthKey_<KEY_ID>.p8` | Yes |

Once all 4 secrets exist, the next push touching `ios/**` (or manual **Run workflow** dispatch on `ios-appstore-release.yml`) automatically runs:
1. `xcode-build-verify` (`macos-latest` / `macos-26`, Xcode 16+/26+ Debug + Release Simulator verification)
2. `check-asc-secrets` (`ubuntu-latest` preflight)
3. `appstore-archive-upload` (`macos-latest` / `macos-26` signed archive, export with `ios/ExportOptions.plist`, and upload via `xcrun altool --upload-app`)

---

## 3. Configure Subscriptions (Group `21500001`)

Under **App Store Connect → Monetization → Subscriptions**, create Subscription Group **`HKEX Buyback Pro`** (local StoreKit reference ID `21500001`), then add **2 auto-renewable subscriptions**:

| Reference Name | Product ID | Duration | Group Level | Hong Kong Price | Introductory Offer | Family Sharing |
|---|---|---|---|---|---|---|
| HKEX Buyback Pro Yearly (HK$168) | `hk.buyback.pro.yearly.168` | 1 Year (`P1Y`) | Level 1 (Recommended) | `HK$168.00` | 7-Day Free Trial (`P1W`) | Enabled |
| HKEX Buyback Pro Monthly (HK$18) | `hk.buyback.pro.monthly.18` | 1 Month (`P1M`) | Level 2 | `HK$18.00` | 7-Day Free Trial (`P1W`) | Enabled |

For both products:
- Add **Traditional Chinese (`zh-Hant`)** and **English (`en-US`)** display names & descriptions from `zh-Hant.md` / `en-US.md`.
- Upload a subscription review screenshot (you can use `screenshots/05_pro_paywall.png`).
- Verify availability across target storefronts (Hong Kong & global).
- Optionally configure **Offer Codes** for promotional campaigns (already wired via `.offerCodeRedemption(isPresented:)` in `ProPaywallView.swift`).
- Submit both subscriptions **together with the first app version (`2.1.0`)**.

---

## 4. App Privacy & Export Compliance Answers

### App Privacy (matches `ios/HKEXBuybackApp/PrivacyInfo.xcprivacy`)
- **Do you or your third-party partners collect data from this app?**: **No** (`Data Not Collected`)
- **Tracking (`NSPrivacyTracking`)**: **No** (`false`)
- **Required Reason API declared**: `NSPrivacyAccessedAPICategoryUserDefaults` with reason `CA92.1` (local watchlist, sync timestamps, notification preference)

### Export Compliance
- `Info.plist` already declares **`ITSAppUsesNonExemptEncryption = false`** (app only uses standard HTTPS/TLS provided by Apple OS).

---

## 5. Manual Release Checklist (Before Clicking "Add for Review")
- [ ] Confirm GitHub Actions `ios-appstore-release.yml` passed green on `macos-latest` (`macos-26`, Xcode 16+/26+)
- [ ] Confirm TestFlight build `2.1.0 (210)` finished processing in App Store Connect
- [ ] Install on a real iPhone via TestFlight: verify Sandbox Monthly & Annual purchases, Restore Purchases, Manage Subscriptions, Offer Code sheet, `00005` exact search, offline cold start, and opt-in notification toggle
- [ ] Upload all **5 screenshots** from `ios/AppStoreMetadata/screenshots/` (`1290×2796` 24-bit RGB opaque PNG) to the **6.7" / 6.9" iPhone** slot
- [ ] Verify live URLs return HTTP 200:
  - `https://gemcodex.github.io/hkex-buyback-excel/privacy.html`
  - `https://gemcodex.github.io/hkex-buyback-excel/terms.html`
  - `https://gemcodex.github.io/hkex-buyback-excel/support.html`
- [ ] Paste `zh-Hant.md` and `en-US.md` metadata + App Review Notes
- [ ] Confirm Release build contains **zero** demo/preview bypass toggle
- [ ] Select build `2.1.0 (210)` and submit with the Paid Applications Agreement **Active** (Banking & Tax completed)

---

## 6. Optional Local Upload on macOS
```bash
export APPLE_TEAM_ID="YOUR_TEAM_ID"
export ASC_KEY_ID="YOUR_KEY_ID"
export ASC_ISSUER_ID="YOUR_ISSUER_ID"
export ASC_KEY_P8_PATH="/path/to/AuthKey_YOUR_KEY_ID.p8"
./ios/scripts/archive_and_upload.sh
```
(Pass `SKIP_UPLOAD=1` to build and export the `.ipa` locally without uploading.)
