import Foundation

// MARK: - Navigation Tabs

enum ProTab: String, CaseIterable, Identifiable, Hashable {
    case overview = "總覽"
    case diff = "異動對比"
    case screener = "篩選搜尋"
    case financials = "三年三表"
    case pro = "報表與Pro"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .overview: return "chart.bar.xaxis"
        case .diff: return "arrow.left.arrow.right.circle"
        case .screener: return "slider.horizontal.3"
        case .financials: return "doc.text.magnifyingglass"
        case .pro: return "crown.fill"
        }
    }
}

// MARK: - Manifest & Market Series

struct MarketMonthlyPoint: Codable, Identifiable, Hashable {
    let month: String
    let hkdTotal: Double
    let rmbTotalHkd: Double
    let totalHkd: Double
    let records: Int
    let companies: Int

    var id: String { month }

    enum CodingKeys: String, CodingKey {
        case month
        case hkdTotal = "hkd_total"
        case rmbTotalHkd = "rmb_total_hkd"
        case totalHkd = "total_hkd"
        case records
        case companies
    }

    init(
        month: String,
        hkdTotal: Double = 0,
        rmbTotalHkd: Double = 0,
        totalHkd: Double = 0,
        records: Int = 0,
        companies: Int = 0
    ) {
        self.month = month
        self.hkdTotal = hkdTotal
        self.rmbTotalHkd = rmbTotalHkd
        self.totalHkd = totalHkd
        self.records = records
        self.companies = companies
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        month = try c.decodeIfPresent(String.self, forKey: .month) ?? ""
        hkdTotal = try c.decodeIfPresent(Double.self, forKey: .hkdTotal) ?? 0
        rmbTotalHkd = try c.decodeIfPresent(Double.self, forKey: .rmbTotalHkd) ?? 0
        totalHkd = try c.decodeIfPresent(Double.self, forKey: .totalHkd) ?? (hkdTotal + rmbTotalHkd)
        records = try c.decodeIfPresent(Int.self, forKey: .records) ?? 0
        companies = try c.decodeIfPresent(Int.self, forKey: .companies) ?? 0
    }
}

struct MarketYearlyPoint: Codable, Identifiable, Hashable {
    let year: Int
    let totalHkd: Double
    let records: Int
    let companies: Int
    let cancelShares: Int
    let treasuryShares: Int

    var id: Int { year }

    enum CodingKeys: String, CodingKey {
        case year
        case totalHkd = "total_hkd"
        case records
        case companies
        case cancelShares = "cancel_shares"
        case treasuryShares = "treasury_shares"
    }

    init(
        year: Int,
        totalHkd: Double = 0,
        records: Int = 0,
        companies: Int = 0,
        cancelShares: Int = 0,
        treasuryShares: Int = 0
    ) {
        self.year = year
        self.totalHkd = totalHkd
        self.records = records
        self.companies = companies
        self.cancelShares = cancelShares
        self.treasuryShares = treasuryShares
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let intYear = try? c.decode(Int.self, forKey: .year) {
            year = intYear
        } else if let strYear = try? c.decode(String.self, forKey: .year), let parsed = Int(strYear) {
            year = parsed
        } else {
            year = 0
        }
        totalHkd = try c.decodeIfPresent(Double.self, forKey: .totalHkd) ?? 0
        records = try c.decodeIfPresent(Int.self, forKey: .records) ?? 0
        companies = try c.decodeIfPresent(Int.self, forKey: .companies) ?? 0
        cancelShares = try c.decodeIfPresent(Int.self, forKey: .cancelShares) ?? 0
        treasuryShares = try c.decodeIfPresent(Int.self, forKey: .treasuryShares) ?? 0
    }
}

struct ProManifest: Codable, Hashable {
    let version: String?
    let updatedAtHkt: String
    let latestPublishDate: String?
    let latestTradingDate: String
    let totalTradingDays: Int?
    let tradingDates: [String]
    let years: [Int]
    let ledgerShards: [String: String]?
    let companyCount: Int?
    let totalRecords: Int?
    let fxToHkd: [String: Double]?
    let marketMonthly: [MarketMonthlyPoint]
    let marketYearly: [MarketYearlyPoint]

    enum CodingKeys: String, CodingKey {
        case version
        case updatedAtHkt = "updated_at_hkt"
        case latestPublishDate = "latest_publish_date"
        case latestTradingDate = "latest_trading_date"
        case totalTradingDays = "total_trading_days"
        case tradingDates = "trading_dates"
        case years
        case ledgerShards = "ledger_shards"
        case companyCount = "company_count"
        case totalRecords = "total_records"
        case fxToHkd = "fx_to_hkd"
        case marketMonthly = "market_monthly"
        case marketYearly = "market_yearly"
    }

    private enum AltCodingKeys: String, CodingKey {
        case totalCompanies = "total_companies"
        case schemaVersion = "schema_version"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let alt = try decoder.container(keyedBy: AltCodingKeys.self)
        if let v = try c.decodeIfPresent(String.self, forKey: .version) {
            version = v
        } else if let sv = try? alt.decodeIfPresent(Int.self, forKey: .schemaVersion) {
            version = String(sv)
        } else if let svStr = try alt.decodeIfPresent(String.self, forKey: .schemaVersion) {
            version = svStr
        } else {
            version = nil
        }
        updatedAtHkt = try c.decodeIfPresent(String.self, forKey: .updatedAtHkt) ?? ""
        latestPublishDate = try c.decodeIfPresent(String.self, forKey: .latestPublishDate)
        latestTradingDate = try c.decodeIfPresent(String.self, forKey: .latestTradingDate) ?? ""
        let dates = try c.decodeIfPresent([String].self, forKey: .tradingDates) ?? []
        tradingDates = dates
        totalTradingDays = try c.decodeIfPresent(Int.self, forKey: .totalTradingDays) ?? (dates.isEmpty ? nil : dates.count)
        if let intYears = try? c.decodeIfPresent([Int].self, forKey: .years) {
            years = intYears
        } else {
            years = [2024, 2025, 2026]
        }
        ledgerShards = try c.decodeIfPresent([String: String].self, forKey: .ledgerShards)
        let cc = try c.decodeIfPresent(Int.self, forKey: .companyCount)
        let tc = try alt.decodeIfPresent(Int.self, forKey: .totalCompanies)
        companyCount = cc ?? tc
        totalRecords = try c.decodeIfPresent(Int.self, forKey: .totalRecords)
        fxToHkd = try c.decodeIfPresent([String: Double].self, forKey: .fxToHkd)
        marketMonthly = try c.decodeIfPresent([MarketMonthlyPoint].self, forKey: .marketMonthly) ?? []
        marketYearly = try c.decodeIfPresent([MarketYearlyPoint].self, forKey: .marketYearly) ?? []
    }
}

// MARK: - Company Summary & Valuation

struct AlphaBreakdown: Codable, Hashable {
    let shareholderYield: Double?
    let vwapDiscount: Double?
    let qualityFcf: Double?
    let valuationRoe: Double?
    let purityStreak: Double?

    enum CodingKeys: String, CodingKey {
        case shareholderYield = "shareholder_yield"
        case vwapDiscount = "vwap_discount"
        case qualityFcf = "quality_fcf"
        case valuationRoe = "valuation_roe"
        case purityStreak = "purity_streak"
    }
}

struct ProCompanySummary: Codable, Identifiable, Hashable {
    let code: String
    let nameZh: String
    let companyEn: String
    let secType: String
    let primaryCurrency: String
    let firstBuybackDate: String?
    let lastBuybackDate: String?
    let activeDays: Int
    let txCount: Int

    // Buyback Windows (HKD)
    let buybackLatestHkd: Double
    let buyback7dHkd: Double
    let buyback30dHkd: Double
    let buyback90dHkd: Double
    let buybackYtdHkd: Double
    let buybackTtmHkd: Double
    let buyback2024Hkd: Double
    let buyback2025Hkd: Double
    let buyback2026Hkd: Double
    let buybackAllHkd: Double

    // Shares & Cancellation Purity
    let sharesLatest: Int?
    let sharesTtm: Int?
    let sharesAll: Int?
    let sharesCancelAll: Int?
    let sharesTreasuryAll: Int?
    let sharesCancelTtm: Int?
    let sharesTreasuryTtm: Int?
    let cancelPurityPct: Double?

    // Currency-matched HKD VWAP Band
    let vwap90dHkd: Double?
    let vwapAllHkd: Double?
    let minPriceHkd: Double?
    let maxPriceHkd: Double?
    let hasHkdTranche: Bool?
    let vwapPrimaryAll: Double?
    let primaryVwapCurr: String?

    // Mandate & Streak
    let mandatePct: Double?
    let mandateExhaustionPct: Double?
    let mandateAlert: Bool?
    let streakDays: Int
    let maxStreakDays: Int?
    let daysSinceLastBuyback: Int?
    let monthlyHkd: [String: Double]?
    let diffStatus: String?

    // Live Quote & Valuation
    let price: Double?
    let changePct: Double?
    let quoteCurrency: String?
    let high52w: Double?
    let low52w: Double?
    let marketCapHkd: Double?
    let hkMarketCapHkd: Double?
    let peTtm: Double?
    let pb: Double?
    let psTtm: Double?
    let pFcf: Double?
    let evEbit: Double?
    let dividendYieldPct: Double?
    let buybackYieldTtmPct: Double?
    let shareholderYieldPct: Double?
    let priceVsVwap90dPct: Double?
    let priceVsVwapAllPct: Double?

    // Quality, Profitability & Cashflow
    let roe: Double?
    let roe5yAvg: Double?
    let roic: Double?
    let grossMargin: Double?
    let netMargin: Double?
    let debtAssetRatio: Double?
    let netCashHkd: Double?
    let netCashToMcapPct: Double?
    let fcfLatestHkd: Double?
    let ocfLatestHkd: Double?
    let fcfBuybackCoverage: Double?
    let fundingQualityTag: String?
    let revenueYoy: Double?
    let profitYoy: Double?
    let revenueCagr5y: Double?
    let profitCagr5y: Double?
    let orgType: String?
    let finCurrency: String?
    let fiscalYearLatest: String?

    // Alpha & Tag
    let alphaScore: Int?
    let alphaBreakdown: AlphaBreakdown?
    let valuationTag: String?

    var id: String { code }

    enum CodingKeys: String, CodingKey {
        case code
        case nameZh = "name_zh"
        case companyEn = "company_en"
        case secType = "sec_type"
        case primaryCurrency = "primary_currency"
        case firstBuybackDate = "first_buyback_date"
        case lastBuybackDate = "last_buyback_date"
        case activeDays = "active_days"
        case txCount = "tx_count"
        case buybackLatestHkd = "buyback_latest_hkd"
        case buyback7dHkd = "buyback_7d_hkd"
        case buyback30dHkd = "buyback_30d_hkd"
        case buyback90dHkd = "buyback_90d_hkd"
        case buybackYtdHkd = "buyback_ytd_hkd"
        case buybackTtmHkd = "buyback_ttm_hkd"
        case buyback2024Hkd = "buyback_2024_hkd"
        case buyback2025Hkd = "buyback_2025_hkd"
        case buyback2026Hkd = "buyback_2026_hkd"
        case buybackAllHkd = "buyback_all_hkd"
        case sharesLatest = "shares_latest"
        case sharesTtm = "shares_ttm"
        case sharesAll = "shares_all"
        case sharesCancelAll = "shares_cancel_all"
        case sharesTreasuryAll = "shares_treasury_all"
        case sharesCancelTtm = "shares_cancel_ttm"
        case sharesTreasuryTtm = "shares_treasury_ttm"
        case cancelPurityPct = "cancel_purity_pct"
        case vwap90dHkd = "vwap_90d_hkd"
        case vwapAllHkd = "vwap_all_hkd"
        case minPriceHkd = "min_price_hkd"
        case maxPriceHkd = "max_price_hkd"
        case hasHkdTranche = "has_hkd_tranche"
        case vwapPrimaryAll = "vwap_primary_all"
        case primaryVwapCurr = "primary_vwap_curr"
        case mandatePct = "mandate_pct"
        case mandateExhaustionPct = "mandate_exhaustion_pct"
        case mandateAlert = "mandate_alert"
        case streakDays = "streak_days"
        case maxStreakDays = "max_streak_days"
        case daysSinceLastBuyback = "days_since_last_buyback"
        case monthlyHkd = "monthly_hkd"
        case diffStatus = "diff_status"
        case price
        case changePct = "change_pct"
        case quoteCurrency = "quote_currency"
        case high52w = "high_52w"
        case low52w = "low_52w"
        case marketCapHkd = "market_cap_hkd"
        case hkMarketCapHkd = "hk_market_cap_hkd"
        case peTtm = "pe_ttm"
        case pb
        case psTtm = "ps_ttm"
        case pFcf = "p_fcf"
        case evEbit = "ev_ebit"
        case dividendYieldPct = "dividend_yield_pct"
        case buybackYieldTtmPct = "buyback_yield_ttm_pct"
        case shareholderYieldPct = "shareholder_yield_pct"
        case priceVsVwap90dPct = "price_vs_vwap_90d_pct"
        case priceVsVwapAllPct = "price_vs_vwap_all_pct"
        case roe
        case roe5yAvg = "roe_5y_avg"
        case roic
        case grossMargin = "gross_margin"
        case netMargin = "net_margin"
        case debtAssetRatio = "debt_asset_ratio"
        case netCashHkd = "net_cash_hkd"
        case netCashToMcapPct = "net_cash_to_mcap_pct"
        case fcfLatestHkd = "fcf_latest_hkd"
        case ocfLatestHkd = "ocf_latest_hkd"
        case fcfBuybackCoverage = "fcf_buyback_coverage"
        case fundingQualityTag = "funding_quality_tag"
        case revenueYoy = "revenue_yoy"
        case profitYoy = "profit_yoy"
        case revenueCagr5y = "revenue_cagr_5y"
        case profitCagr5y = "profit_cagr_5y"
        case orgType = "org_type"
        case finCurrency = "fin_currency"
        case fiscalYearLatest = "fiscal_year_latest"
        case alphaScore = "alpha_score"
        case alphaBreakdown = "alpha_breakdown"
        case valuationTag = "valuation_tag"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        code = try c.decode(String.self, forKey: .code)
        companyEn = try c.decodeIfPresent(String.self, forKey: .companyEn) ?? ""
        nameZh = try c.decodeIfPresent(String.self, forKey: .nameZh) ?? companyEn
        secType = try c.decodeIfPresent(String.self, forKey: .secType) ?? "ORD"
        primaryCurrency = try c.decodeIfPresent(String.self, forKey: .primaryCurrency) ?? "HKD"
        firstBuybackDate = try c.decodeIfPresent(String.self, forKey: .firstBuybackDate)
        lastBuybackDate = try c.decodeIfPresent(String.self, forKey: .lastBuybackDate)
        activeDays = try c.decodeIfPresent(Int.self, forKey: .activeDays) ?? 0
        txCount = try c.decodeIfPresent(Int.self, forKey: .txCount) ?? 0

        buybackLatestHkd = try c.decodeIfPresent(Double.self, forKey: .buybackLatestHkd) ?? 0
        buyback7dHkd = try c.decodeIfPresent(Double.self, forKey: .buyback7dHkd) ?? 0
        buyback30dHkd = try c.decodeIfPresent(Double.self, forKey: .buyback30dHkd) ?? 0
        buyback90dHkd = try c.decodeIfPresent(Double.self, forKey: .buyback90dHkd) ?? 0
        buybackYtdHkd = try c.decodeIfPresent(Double.self, forKey: .buybackYtdHkd) ?? 0
        buybackTtmHkd = try c.decodeIfPresent(Double.self, forKey: .buybackTtmHkd) ?? 0
        buyback2024Hkd = try c.decodeIfPresent(Double.self, forKey: .buyback2024Hkd) ?? 0
        buyback2025Hkd = try c.decodeIfPresent(Double.self, forKey: .buyback2025Hkd) ?? 0
        buyback2026Hkd = try c.decodeIfPresent(Double.self, forKey: .buyback2026Hkd) ?? 0
        buybackAllHkd = try c.decodeIfPresent(Double.self, forKey: .buybackAllHkd) ?? 0

        sharesLatest = try c.decodeIfPresent(Int.self, forKey: .sharesLatest)
        sharesTtm = try c.decodeIfPresent(Int.self, forKey: .sharesTtm)
        sharesAll = try c.decodeIfPresent(Int.self, forKey: .sharesAll)
        sharesCancelAll = try c.decodeIfPresent(Int.self, forKey: .sharesCancelAll)
        sharesTreasuryAll = try c.decodeIfPresent(Int.self, forKey: .sharesTreasuryAll)
        sharesCancelTtm = try c.decodeIfPresent(Int.self, forKey: .sharesCancelTtm)
        sharesTreasuryTtm = try c.decodeIfPresent(Int.self, forKey: .sharesTreasuryTtm)
        cancelPurityPct = try c.decodeIfPresent(Double.self, forKey: .cancelPurityPct)

        vwap90dHkd = try c.decodeIfPresent(Double.self, forKey: .vwap90dHkd)
        vwapAllHkd = try c.decodeIfPresent(Double.self, forKey: .vwapAllHkd)
        minPriceHkd = try c.decodeIfPresent(Double.self, forKey: .minPriceHkd)
        maxPriceHkd = try c.decodeIfPresent(Double.self, forKey: .maxPriceHkd)
        hasHkdTranche = try c.decodeIfPresent(Bool.self, forKey: .hasHkdTranche)
        vwapPrimaryAll = try c.decodeIfPresent(Double.self, forKey: .vwapPrimaryAll)
        primaryVwapCurr = try c.decodeIfPresent(String.self, forKey: .primaryVwapCurr)

        mandatePct = try c.decodeIfPresent(Double.self, forKey: .mandatePct)
        mandateExhaustionPct = try c.decodeIfPresent(Double.self, forKey: .mandateExhaustionPct)
        mandateAlert = try c.decodeIfPresent(Bool.self, forKey: .mandateAlert)
        streakDays = try c.decodeIfPresent(Int.self, forKey: .streakDays) ?? 0
        maxStreakDays = try c.decodeIfPresent(Int.self, forKey: .maxStreakDays)
        daysSinceLastBuyback = try c.decodeIfPresent(Int.self, forKey: .daysSinceLastBuyback)
        monthlyHkd = try c.decodeIfPresent([String: Double].self, forKey: .monthlyHkd)
        diffStatus = try c.decodeIfPresent(String.self, forKey: .diffStatus)

        price = try c.decodeIfPresent(Double.self, forKey: .price)
        changePct = try c.decodeIfPresent(Double.self, forKey: .changePct)
        quoteCurrency = try c.decodeIfPresent(String.self, forKey: .quoteCurrency)
        high52w = try c.decodeIfPresent(Double.self, forKey: .high52w)
        low52w = try c.decodeIfPresent(Double.self, forKey: .low52w)
        marketCapHkd = try c.decodeIfPresent(Double.self, forKey: .marketCapHkd)
        hkMarketCapHkd = try c.decodeIfPresent(Double.self, forKey: .hkMarketCapHkd)
        peTtm = try c.decodeIfPresent(Double.self, forKey: .peTtm)
        pb = try c.decodeIfPresent(Double.self, forKey: .pb)
        psTtm = try c.decodeIfPresent(Double.self, forKey: .psTtm)
        pFcf = try c.decodeIfPresent(Double.self, forKey: .pFcf)
        evEbit = try c.decodeIfPresent(Double.self, forKey: .evEbit)
        dividendYieldPct = try c.decodeIfPresent(Double.self, forKey: .dividendYieldPct)
        buybackYieldTtmPct = try c.decodeIfPresent(Double.self, forKey: .buybackYieldTtmPct)
        shareholderYieldPct = try c.decodeIfPresent(Double.self, forKey: .shareholderYieldPct)
        priceVsVwap90dPct = try c.decodeIfPresent(Double.self, forKey: .priceVsVwap90dPct)
        priceVsVwapAllPct = try c.decodeIfPresent(Double.self, forKey: .priceVsVwapAllPct)

        roe = try c.decodeIfPresent(Double.self, forKey: .roe)
        roe5yAvg = try c.decodeIfPresent(Double.self, forKey: .roe5yAvg)
        roic = try c.decodeIfPresent(Double.self, forKey: .roic)
        grossMargin = try c.decodeIfPresent(Double.self, forKey: .grossMargin)
        netMargin = try c.decodeIfPresent(Double.self, forKey: .netMargin)
        debtAssetRatio = try c.decodeIfPresent(Double.self, forKey: .debtAssetRatio)
        netCashHkd = try c.decodeIfPresent(Double.self, forKey: .netCashHkd)
        netCashToMcapPct = try c.decodeIfPresent(Double.self, forKey: .netCashToMcapPct)
        fcfLatestHkd = try c.decodeIfPresent(Double.self, forKey: .fcfLatestHkd)
        ocfLatestHkd = try c.decodeIfPresent(Double.self, forKey: .ocfLatestHkd)
        fcfBuybackCoverage = try c.decodeIfPresent(Double.self, forKey: .fcfBuybackCoverage)
        fundingQualityTag = try c.decodeIfPresent(String.self, forKey: .fundingQualityTag)
        revenueYoy = try c.decodeIfPresent(Double.self, forKey: .revenueYoy)
        profitYoy = try c.decodeIfPresent(Double.self, forKey: .profitYoy)
        revenueCagr5y = try c.decodeIfPresent(Double.self, forKey: .revenueCagr5y)
        profitCagr5y = try c.decodeIfPresent(Double.self, forKey: .profitCagr5y)
        orgType = try c.decodeIfPresent(String.self, forKey: .orgType)
        finCurrency = try c.decodeIfPresent(String.self, forKey: .finCurrency)
        fiscalYearLatest = try c.decodeIfPresent(String.self, forKey: .fiscalYearLatest)

        alphaScore = try c.decodeIfPresent(Int.self, forKey: .alphaScore)
        alphaBreakdown = try c.decodeIfPresent(AlphaBreakdown.self, forKey: .alphaBreakdown)
        valuationTag = try c.decodeIfPresent(String.self, forKey: .valuationTag)
    }

    var effectiveMandateExhaustionPct: Double {
        if let m = mandateExhaustionPct { return min(100, max(0, m)) }
        if let pct = mandatePct { return min(100, max(0, (pct / 0.10) * 100.0)) }
        return 0
    }

    var isBelowVwap90d: Bool {
        if let d = priceVsVwap90dPct { return d < 0 }
        return false
    }

    var isFinancialOrg: Bool {
        let t = orgType ?? ""
        return t.contains("银行") || t.contains("銀行") || t.contains("保险") || t.contains("保險") || t.lowercased().contains("bank") || t.lowercased().contains("insur")
    }
}

// MARK: - Trading Day Diff Models

struct DiffJoinedItem: Codable, Identifiable, Hashable {
    let code: String
    let nameZh: String
    let amountHkd: Double
    let shares: Int?
    let vwapHkd: Double?
    let subType: String
    let daysSincePrev: Int?
    let cancelPurityPct: Double?
    let mandatePct: Double?

    var id: String { code }

    enum CodingKeys: String, CodingKey {
        case code
        case nameZh = "name_zh"
        case amountHkd = "amount_hkd"
        case shares
        case vwapHkd = "vwap_hkd"
        case subType = "sub_type"
        case daysSincePrev = "days_since_prev"
        case cancelPurityPct = "cancel_purity_pct"
        case mandatePct = "mandate_pct"
    }

    init(
        code: String,
        nameZh: String,
        amountHkd: Double,
        shares: Int?,
        vwapHkd: Double?,
        subType: String,
        daysSincePrev: Int?,
        cancelPurityPct: Double?,
        mandatePct: Double?
    ) {
        self.code = code
        self.nameZh = nameZh
        self.amountHkd = amountHkd
        self.shares = shares
        self.vwapHkd = vwapHkd
        self.subType = subType
        self.daysSincePrev = daysSincePrev
        self.cancelPurityPct = cancelPurityPct
        self.mandatePct = mandatePct
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        code = try c.decode(String.self, forKey: .code)
        nameZh = try c.decodeIfPresent(String.self, forKey: .nameZh) ?? code
        amountHkd = try c.decodeIfPresent(Double.self, forKey: .amountHkd) ?? 0
        shares = try c.decodeIfPresent(Int.self, forKey: .shares)
        vwapHkd = try c.decodeIfPresent(Double.self, forKey: .vwapHkd)
        subType = try c.decodeIfPresent(String.self, forKey: .subType) ?? "resumed"
        daysSincePrev = try c.decodeIfPresent(Int.self, forKey: .daysSincePrev)
        cancelPurityPct = try c.decodeIfPresent(Double.self, forKey: .cancelPurityPct)
        mandatePct = try c.decodeIfPresent(Double.self, forKey: .mandatePct)
    }
}

struct DiffPausedItem: Codable, Identifiable, Hashable {
    let code: String
    let nameZh: String
    let prevAmountHkd: Double
    let prevShares: Int?
    let prevStreak: Int?
    let lastBuybackDate: String?
    let mandatePct: Double?

    var id: String { code }

    enum CodingKeys: String, CodingKey {
        case code
        case nameZh = "name_zh"
        case prevAmountHkd = "prev_amount_hkd"
        case prevShares = "prev_shares"
        case prevStreak = "prev_streak"
        case lastBuybackDate = "last_buyback_date"
        case mandatePct = "mandate_pct"
    }

    init(
        code: String,
        nameZh: String,
        prevAmountHkd: Double,
        prevShares: Int?,
        prevStreak: Int?,
        lastBuybackDate: String?,
        mandatePct: Double?
    ) {
        self.code = code
        self.nameZh = nameZh
        self.prevAmountHkd = prevAmountHkd
        self.prevShares = prevShares
        self.prevStreak = prevStreak
        self.lastBuybackDate = lastBuybackDate
        self.mandatePct = mandatePct
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        code = try c.decode(String.self, forKey: .code)
        nameZh = try c.decodeIfPresent(String.self, forKey: .nameZh) ?? code
        prevAmountHkd = try c.decodeIfPresent(Double.self, forKey: .prevAmountHkd) ?? 0
        prevShares = try c.decodeIfPresent(Int.self, forKey: .prevShares)
        prevStreak = try c.decodeIfPresent(Int.self, forKey: .prevStreak)
        lastBuybackDate = try c.decodeIfPresent(String.self, forKey: .lastBuybackDate)
        mandatePct = try c.decodeIfPresent(Double.self, forKey: .mandatePct)
    }
}

struct DiffContinuingItem: Codable, Identifiable, Hashable {
    let code: String
    let nameZh: String
    let amountAHkd: Double
    let amountBHkd: Double
    let deltaAmountPct: Double?
    let vwapAHkd: Double?
    let vwapBHkd: Double?
    let deltaVwapPct: Double?
    let streakDays: Int?
    let mandatePct: Double?

    var id: String { code }

    enum CodingKeys: String, CodingKey {
        case code
        case nameZh = "name_zh"
        case amountAHkd = "amount_a_hkd"
        case amountBHkd = "amount_b_hkd"
        case deltaAmountPct = "delta_amount_pct"
        case vwapAHkd = "vwap_a_hkd"
        case vwapBHkd = "vwap_b_hkd"
        case deltaVwapPct = "delta_vwap_pct"
        case streakDays = "streak_days"
        case mandatePct = "mandate_pct"
    }

    init(
        code: String,
        nameZh: String,
        amountAHkd: Double,
        amountBHkd: Double,
        deltaAmountPct: Double?,
        vwapAHkd: Double?,
        vwapBHkd: Double?,
        deltaVwapPct: Double?,
        streakDays: Int?,
        mandatePct: Double?
    ) {
        self.code = code
        self.nameZh = nameZh
        self.amountAHkd = amountAHkd
        self.amountBHkd = amountBHkd
        self.deltaAmountPct = deltaAmountPct
        self.vwapAHkd = vwapAHkd
        self.vwapBHkd = vwapBHkd
        self.deltaVwapPct = deltaVwapPct
        self.streakDays = streakDays
        self.mandatePct = mandatePct
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        code = try c.decode(String.self, forKey: .code)
        nameZh = try c.decodeIfPresent(String.self, forKey: .nameZh) ?? code
        amountAHkd = try c.decodeIfPresent(Double.self, forKey: .amountAHkd) ?? 0
        amountBHkd = try c.decodeIfPresent(Double.self, forKey: .amountBHkd) ?? 0
        deltaAmountPct = try c.decodeIfPresent(Double.self, forKey: .deltaAmountPct)
        vwapAHkd = try c.decodeIfPresent(Double.self, forKey: .vwapAHkd)
        vwapBHkd = try c.decodeIfPresent(Double.self, forKey: .vwapBHkd)
        deltaVwapPct = try c.decodeIfPresent(Double.self, forKey: .deltaVwapPct)
        streakDays = try c.decodeIfPresent(Int.self, forKey: .streakDays)
        mandatePct = try c.decodeIfPresent(Double.self, forKey: .mandatePct)
    }
}

struct TradingDayDiffBundle: Codable, Hashable {
    let label: String
    let periodA: [String]
    let periodB: [String]
    let newlyJoined: [DiffJoinedItem]
    let paused: [DiffPausedItem]
    let streakPaused: [DiffPausedItem]
    let continuing: [DiffContinuingItem]

    enum CodingKeys: String, CodingKey {
        case label
        case periodA = "period_a"
        case periodB = "period_b"
        case newlyJoined = "newly_joined"
        case paused
        case streakPaused = "streak_paused"
        case continuing
    }

    init(
        label: String,
        periodA: [String],
        periodB: [String],
        newlyJoined: [DiffJoinedItem],
        paused: [DiffPausedItem],
        streakPaused: [DiffPausedItem],
        continuing: [DiffContinuingItem]
    ) {
        self.label = label
        self.periodA = periodA
        self.periodB = periodB
        self.newlyJoined = newlyJoined
        self.paused = paused
        self.streakPaused = streakPaused
        self.continuing = continuing
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
        periodA = try c.decodeIfPresent([String].self, forKey: .periodA) ?? []
        periodB = try c.decodeIfPresent([String].self, forKey: .periodB) ?? []
        newlyJoined = try c.decodeIfPresent([DiffJoinedItem].self, forKey: .newlyJoined) ?? []
        paused = try c.decodeIfPresent([DiffPausedItem].self, forKey: .paused) ?? []
        streakPaused = try c.decodeIfPresent([DiffPausedItem].self, forKey: .streakPaused) ?? []
        continuing = try c.decodeIfPresent([DiffContinuingItem].self, forKey: .continuing) ?? []
    }
}

struct TradingDayDiffResponse: Codable, Hashable {
    let tVsT1: TradingDayDiffBundle?
    let fiveDVsPrev5D: TradingDayDiffBundle?
    let twentyDVsPrev20D: TradingDayDiffBundle?

    enum CodingKeys: String, CodingKey {
        case tVsT1 = "t_vs_t1"
        case fiveDVsPrev5D = "5d_vs_prev5d"
        case twentyDVsPrev20D = "20d_vs_prev20d"
    }

    private enum WrapperKeys: String, CodingKey {
        case diffs
    }

    init(
        tVsT1: TradingDayDiffBundle? = nil,
        fiveDVsPrev5D: TradingDayDiffBundle? = nil,
        twentyDVsPrev20D: TradingDayDiffBundle? = nil
    ) {
        self.tVsT1 = tVsT1
        self.fiveDVsPrev5D = fiveDVsPrev5D
        self.twentyDVsPrev20D = twentyDVsPrev20D
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let directT = try c.decodeIfPresent(TradingDayDiffBundle.self, forKey: .tVsT1)
        let direct5 = try c.decodeIfPresent(TradingDayDiffBundle.self, forKey: .fiveDVsPrev5D)
        let direct20 = try c.decodeIfPresent(TradingDayDiffBundle.self, forKey: .twentyDVsPrev20D)
        if directT != nil || direct5 != nil || direct20 != nil {
            tVsT1 = directT
            fiveDVsPrev5D = direct5
            twentyDVsPrev20D = direct20
        } else {
            let wc = try decoder.container(keyedBy: WrapperKeys.self)
            if let nested = try wc.decodeIfPresent([String: TradingDayDiffBundle].self, forKey: .diffs) {
                tVsT1 = nested["t_vs_t1"]
                fiveDVsPrev5D = nested["5d_vs_prev5d"]
                twentyDVsPrev20D = nested["20d_vs_prev20d"]
            } else {
                tVsT1 = nil
                fiveDVsPrev5D = nil
                twentyDVsPrev20D = nil
            }
        }
    }
}

// MARK: - 5-Year 3-Statement Financials

struct StatementRow: Codable, Identifiable, Hashable {
    let label: String
    let key: String?
    let isBold: Bool
    let isPct: Bool
    let values: [String: Double?]
    let yoy: [String: Double?]?

    var id: String { key ?? label }

    enum CodingKeys: String, CodingKey {
        case label
        case key
        case isBold = "is_bold"
        case isPct = "is_pct"
        case values
        case yoy
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
        key = try c.decodeIfPresent(String.self, forKey: .key)
        isBold = try c.decodeIfPresent(Bool.self, forKey: .isBold) ?? false
        isPct = try c.decodeIfPresent(Bool.self, forKey: .isPct) ?? false
        values = try c.decodeIfPresent([String: Double?].self, forKey: .values) ?? [:]
        yoy = try c.decodeIfPresent([String: Double?].self, forKey: .yoy)
    }
}

struct LatestInterim: Codable, Hashable {
    let reportDate: String?
    let reportType: String?
    let revenue: Double?
    let netProfit: Double?
    let eps: Double?
    let ocf: Double?
    let roe: Double?

    enum CodingKeys: String, CodingKey {
        case reportDate = "report_date"
        case reportType = "report_type"
        case revenue
        case netProfit = "net_profit"
        case eps
        case ocf
        case roe
    }
}

struct Highlights5Y: Codable, Hashable {
    let years: [String]
    let revenue: [Double?]
    let netProfit: [Double?]
    let ocf: [Double?]
    let capex: [Double?]
    let fcf: [Double?]
    let totalAssets: [Double?]
    let totalDebt: [Double?]
    let cash: [Double?]
    let netCash: [Double?]
    let equity: [Double?]
    let eps: [Double?]
    let dps: [Double?]
    let bps: [Double?]
    let roe: [Double?]
    let grossMargin: [Double?]
    let netMargin: [Double?]
    let debtAssetRatio: [Double?]

    enum CodingKeys: String, CodingKey {
        case years
        case revenue
        case netProfit = "net_profit"
        case ocf
        case capex
        case fcf
        case totalAssets = "total_assets"
        case totalDebt = "total_debt"
        case cash
        case netCash = "net_cash"
        case equity
        case eps
        case dps
        case bps
        case roe
        case grossMargin = "gross_margin"
        case netMargin = "net_margin"
        case debtAssetRatio = "debt_asset_ratio"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        years = try c.decodeIfPresent([String].self, forKey: .years) ?? []
        revenue = try c.decodeIfPresent([Double?].self, forKey: .revenue) ?? []
        netProfit = try c.decodeIfPresent([Double?].self, forKey: .netProfit) ?? []
        ocf = try c.decodeIfPresent([Double?].self, forKey: .ocf) ?? []
        capex = try c.decodeIfPresent([Double?].self, forKey: .capex) ?? []
        fcf = try c.decodeIfPresent([Double?].self, forKey: .fcf) ?? []
        totalAssets = try c.decodeIfPresent([Double?].self, forKey: .totalAssets) ?? []
        totalDebt = try c.decodeIfPresent([Double?].self, forKey: .totalDebt) ?? []
        cash = try c.decodeIfPresent([Double?].self, forKey: .cash) ?? []
        netCash = try c.decodeIfPresent([Double?].self, forKey: .netCash) ?? []
        equity = try c.decodeIfPresent([Double?].self, forKey: .equity) ?? []
        eps = try c.decodeIfPresent([Double?].self, forKey: .eps) ?? []
        dps = try c.decodeIfPresent([Double?].self, forKey: .dps) ?? []
        bps = try c.decodeIfPresent([Double?].self, forKey: .bps) ?? []
        roe = try c.decodeIfPresent([Double?].self, forKey: .roe) ?? []
        grossMargin = try c.decodeIfPresent([Double?].self, forKey: .grossMargin) ?? []
        netMargin = try c.decodeIfPresent([Double?].self, forKey: .netMargin) ?? []
        debtAssetRatio = try c.decodeIfPresent([Double?].self, forKey: .debtAssetRatio) ?? []
    }
}

struct VwapBand: Codable, Hashable {
    let min: Double?
    let vwap90d: Double?
    let vwapAll: Double?
    let max: Double?
    let currency: String?

    enum CodingKeys: String, CodingKey {
        case min
        case vwap90d = "vwap_90d"
        case vwapAll = "vwap_all"
        case max
        case currency
    }
}

struct FairValueBand: Codable, Hashable {
    let low: Double?
    let mid: Double?
    let high: Double?
    let method: String?
}

struct ValuationDetail: Codable, Hashable {
    let price: Double?
    let marketCapHkd: Double?
    let peTtm: Double?
    let pb: Double?
    let psTtm: Double?
    let pFcf: Double?
    let evEbit: Double?
    let dividendYieldPct: Double?
    let buybackYieldTtmPct: Double?
    let shareholderYieldPct: Double?
    let fcfYieldPct: Double?
    let fcfBuybackCoverage: Double?
    let fundingQualityTag: String?
    let vwapBand: VwapBand?
    let fairValueBand: FairValueBand?
    let alphaScore: Int?
    let alphaBreakdown: AlphaBreakdown?

    enum CodingKeys: String, CodingKey {
        case price
        case marketCapHkd = "market_cap_hkd"
        case peTtm = "pe_ttm"
        case pb
        case psTtm = "ps_ttm"
        case pFcf = "p_fcf"
        case evEbit = "ev_ebit"
        case dividendYieldPct = "dividend_yield_pct"
        case buybackYieldTtmPct = "buyback_yield_ttm_pct"
        case shareholderYieldPct = "shareholder_yield_pct"
        case fcfYieldPct = "fcf_yield_pct"
        case fcfBuybackCoverage = "fcf_buyback_coverage"
        case fundingQualityTag = "funding_quality_tag"
        case vwapBand = "vwap_band"
        case fairValueBand = "fair_value_band"
        case alphaScore = "alpha_score"
        case alphaBreakdown = "alpha_breakdown"
    }
}

struct CompanyFinancialDetail: Codable, Identifiable, Hashable {
    let code: String
    let currency: String?
    let orgType: String?
    let updatedAt: String?
    let years: [String]
    let latestInterim: LatestInterim?
    let highlights5y: Highlights5Y?
    let incomeStatement: [StatementRow]
    let balanceSheet: [StatementRow]
    let cashflowStatement: [StatementRow]
    let valuationDetail: ValuationDetail?

    var id: String { code }

    enum CodingKeys: String, CodingKey {
        case code
        case currency
        case orgType = "org_type"
        case updatedAt = "updated_at"
        case years
        case latestInterim = "latest_interim"
        case highlights5y = "highlights_5y"
        case incomeStatement = "income_statement"
        case balanceSheet = "balance_sheet"
        case cashflowStatement = "cashflow_statement"
        case valuationDetail = "valuation_detail"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        code = try c.decodeIfPresent(String.self, forKey: .code) ?? ""
        currency = try c.decodeIfPresent(String.self, forKey: .currency)
        orgType = try c.decodeIfPresent(String.self, forKey: .orgType)
        updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt)
        years = try c.decodeIfPresent([String].self, forKey: .years) ?? []
        latestInterim = try c.decodeIfPresent(LatestInterim.self, forKey: .latestInterim)
        highlights5y = try c.decodeIfPresent(Highlights5Y.self, forKey: .highlights5y)
        incomeStatement = try c.decodeIfPresent([StatementRow].self, forKey: .incomeStatement) ?? []
        balanceSheet = try c.decodeIfPresent([StatementRow].self, forKey: .balanceSheet) ?? []
        cashflowStatement = try c.decodeIfPresent([StatementRow].self, forKey: .cashflowStatement) ?? []
        valuationDetail = try c.decodeIfPresent(ValuationDetail.self, forKey: .valuationDetail)
    }
}

// MARK: - Annual Compact Ledger Shard (15 Columns)

struct LedgerRow: Codable, Identifiable, Hashable {
    let td: String          // 0: Trading date YYYY-MM-DD
    let pd: String          // 1: Publish date YYYY-MM-DD
    let code: String        // 2: 5-digit stock code
    let shares: Int?        // 3: Shares repurchased
    let agg: Double?        // 4: Aggregate price (original currency)
    let high: Double?       // 5: High price (original currency)
    let low: Double?        // 6: Low price (original currency)
    let curr: String        // 7: Currency
    let amtHkd: Double?     // 8: Aggregate price converted to HKD
    let cancel: Int?        // 9: For cancellation
    let treasury: Int?      // 10: For treasury
    let cumSh: Int?         // 11: Cumulative shares (int if numeric)
    let cumShText: String?  // 11: Fallback note string
    let cumPct: Double?     // 12: Cumulative mandate pct (e.g. 0.015 = 1.5%)
    let method: String      // 13: Method
    let late: Int           // 14: 1 if late filing, else 0

    var id: String {
        "\(td)_\(pd)_\(code)_\(shares ?? 0)_\(Int((agg ?? 0).rounded()))_\(curr)_\(late)"
    }

    var vwap: Double? {
        guard let a = agg, let s = shares, s > 0 else { return nil }
        return a / Double(s)
    }

    var vwapHkd: Double? {
        guard let a = amtHkd, let s = shares, s > 0 else { return nil }
        return a / Double(s)
    }

    init(
        td: String,
        pd: String,
        code: String,
        shares: Int?,
        agg: Double?,
        high: Double?,
        low: Double?,
        curr: String,
        amtHkd: Double?,
        cancel: Int?,
        treasury: Int?,
        cumSh: Int?,
        cumShText: String? = nil,
        cumPct: Double?,
        method: String,
        late: Int
    ) {
        self.td = td
        self.pd = pd
        self.code = code
        self.shares = shares
        self.agg = agg
        self.high = high
        self.low = low
        self.curr = curr
        self.amtHkd = amtHkd
        self.cancel = cancel
        self.treasury = treasury
        self.cumSh = cumSh
        self.cumShText = cumShText
        self.cumPct = cumPct
        self.method = method
        self.late = late
    }

    init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()

        func nextString() -> String {
            guard !c.isAtEnd else { return "" }
            if (try? c.decodeNil()) == true { return "" }
            if let s = try? c.decode(String.self) { return s }
            if let i = try? c.decode(Int.self) { return String(i) }
            if let d = try? c.decode(Double.self) { return String(d) }
            return ""
        }

        func nextOptionalInt() -> Int? {
            guard !c.isAtEnd else { return nil }
            if (try? c.decodeNil()) == true { return nil }
            if let i = try? c.decode(Int.self) { return i }
            if let d = try? c.decode(Double.self) { return Int(d.rounded()) }
            if let s = try? c.decode(String.self) {
                return Int(s.replacingOccurrences(of: ",", with: ""))
            }
            return nil
        }

        func nextOptionalDouble() -> Double? {
            guard !c.isAtEnd else { return nil }
            if (try? c.decodeNil()) == true { return nil }
            if let d = try? c.decode(Double.self) { return d }
            if let i = try? c.decode(Int.self) { return Double(i) }
            if let s = try? c.decode(String.self) {
                return Double(s.replacingOccurrences(of: ",", with: ""))
            }
            return nil
        }

        td = nextString()
        pd = nextString()
        code = nextString()
        shares = nextOptionalInt()
        agg = nextOptionalDouble()
        high = nextOptionalDouble()
        low = nextOptionalDouble()
        let rawCurr = nextString().trimmingCharacters(in: .whitespacesAndNewlines)
        curr = rawCurr.isEmpty ? "HKD" : rawCurr.uppercased()
        amtHkd = nextOptionalDouble()
        cancel = nextOptionalInt()
        treasury = nextOptionalInt()

        var parsedCumInt: Int? = nil
        var parsedCumText: String? = nil
        if !c.isAtEnd {
            if (try? c.decodeNil()) == true {
                parsedCumInt = nil
            } else if let i = try? c.decode(Int.self) {
                parsedCumInt = i
            } else if let d = try? c.decode(Double.self) {
                parsedCumInt = Int(d.rounded())
            } else if let s = try? c.decode(String.self) {
                let clean = s.replacingOccurrences(of: ",", with: "").trimmingCharacters(in: .whitespaces)
                if let i = Int(clean) {
                    parsedCumInt = i
                } else if !clean.isEmpty {
                    parsedCumText = clean
                }
            }
        }
        cumSh = parsedCumInt
        cumShText = parsedCumText

        cumPct = nextOptionalDouble()
        method = nextString()

        if !c.isAtEnd {
            if (try? c.decodeNil()) == true {
                late = 0
            } else if let i = try? c.decode(Int.self) {
                late = i
            } else if let b = try? c.decode(Bool.self) {
                late = b ? 1 : 0
            } else {
                late = 0
            }
        } else {
            late = 0
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.unkeyedContainer()
        try c.encode(td)
        try c.encode(pd)
        try c.encode(code)
        try c.encode(shares)
        try c.encode(agg)
        try c.encode(high)
        try c.encode(low)
        try c.encode(curr)
        try c.encode(amtHkd)
        try c.encode(cancel)
        try c.encode(treasury)
        if let cumSh {
            try c.encode(cumSh)
        } else if let cumShText {
            try c.encode(cumShText)
        } else {
            try c.encodeNil()
        }
        try c.encode(cumPct)
        try c.encode(method)
        try c.encode(late)
    }
}

struct LedgerShard: Codable, Hashable {
    let year: Int
    let columns: [String]
    let rows: [LedgerRow]

    enum CodingKeys: String, CodingKey {
        case year
        case columns
        case rows
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        year = try c.decodeIfPresent(Int.self, forKey: .year) ?? 0
        columns = try c.decodeIfPresent([String].self, forKey: .columns) ?? []
        rows = try c.decodeIfPresent([LedgerRow].self, forKey: .rows) ?? []
    }
}

// MARK: - Pro Formatting Helpers

enum ProFormatter {
    static func hkdCompact(_ amount: Double?) -> String {
        guard let amount, amount.isFinite else { return "—" }
        let absVal = abs(amount)
        let sign = amount < 0 ? "-" : ""
        if absVal >= 100_000_000_000 {
            return String(format: "%@%.2f 千億", sign, absVal / 100_000_000_000)
        } else if absVal >= 100_000_000 {
            return String(format: "%@%.2f 億", sign, absVal / 100_000_000)
        } else if absVal >= 10_000 {
            return String(format: "%@%.0f 萬", sign, absVal / 10_000)
        }
        return String(format: "%@%.0f", sign, absVal)
    }

    static func hkdCurrencyCompact(_ amount: Double?, currency: String = "HKD") -> String {
        guard let amount, amount.isFinite else { return "—" }
        let prefix: String
        switch currency.uppercased() {
        case "RMB", "CNY": prefix = "¥"
        case "USD": prefix = "US$"
        case "GBP": prefix = "£"
        case "EUR": prefix = "€"
        default: prefix = "HK$"
        }
        return "\(prefix)\(hkdCompact(amount))"
    }

    static func ratio(_ value: Double?, decimals: Int = 2, suffix: String = "x") -> String {
        guard let value, value.isFinite else { return "—" }
        return String(format: "%.\(decimals)f%@", value, suffix)
    }

    static func pct(_ value: Double?, decimals: Int = 2, signed: Bool = false) -> String {
        guard let value, value.isFinite else { return "—" }
        let sign = signed && value > 0 ? "+" : ""
        return String(format: "%@%.\(decimals)f%%", sign, value)
    }

    static func decimalPctFromFraction(_ value: Double?, decimals: Int = 2) -> String {
        guard let value, value.isFinite else { return "—" }
        return String(format: "%.\(decimals)f%%", value * 100.0)
    }

    static func statementAmount(_ value: Double?, isPct: Bool) -> String {
        guard let value, value.isFinite else { return "—" }
        if isPct {
            return String(format: "%.2f%%", value)
        }
        let absVal = abs(value)
        let sign = value < 0 ? "-" : ""
        if absVal >= 100_000_000 {
            return String(format: "%@%.2f億", sign, absVal / 100_000_000)
        } else if absVal >= 10_000 {
            return String(format: "%@%.0f萬", sign, absVal / 10_000)
        }
        return String(format: "%@%.2f", sign, absVal)
    }

    static func shortYear(_ isoDate: String) -> String {
        guard isoDate.count >= 4 else { return isoDate }
        let yr = String(isoDate.prefix(4))
        if isoDate.count >= 7 {
            let mm = isoDate.dropFirst(5).prefix(2)
            if mm != "12" {
                return "\(yr) (\(mm)月)"
            }
        }
        return yr
    }

    static func diffStatusBadge(_ status: String?) -> (label: String, isPositive: Bool, isWarning: Bool)? {
        switch status {
        case "new_first_time": return ("首次破冰", true, false)
        case "new_resumed": return ("強勢重啟", true, false)
        case "continuing": return ("持續回購", true, false)
        case "paused": return ("當日暫停", false, true)
        case "streak_paused": return ("斷纜預警", false, true)
        default: return nil
        }
    }
}

// MARK: - Exact 5-Digit Stock Code Search Matcher

enum StockSearchMatcher {
    static func matches(code: String, nameZh: String, companyEn: String, query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return true }
        let paddedCode = pad5(code)
        if q.count <= 5 && q.allSatisfy({ $0.isASCII && $0.isNumber }) {
            let paddedQuery = pad5(q)
            return paddedCode == paddedQuery
                || nameZh.lowercased().contains(q)
                || companyEn.lowercased().contains(q)
        }
        return paddedCode.contains(q)
            || nameZh.lowercased().contains(q)
            || companyEn.lowercased().contains(q)
    }

    static func pad5(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count < 5,
              trimmed.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return trimmed.lowercased()
        }
        return String(repeating: "0", count: 5 - trimmed.count) + trimmed
    }
}
