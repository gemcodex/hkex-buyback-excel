import SwiftUI
import UIKit
#if canImport(Charts)
import Charts
#endif

@MainActor
final class BuybackViewModel: ObservableObject {
    @Published var availableDates: [String] = []
    @Published var selectedDateISO: String = ""
    @Published var pickerDate: Date = Date()
    @Published var report: BuybackReportResult?
    @Published var selectedTab: BuybackSortTab = .byAmount
    @Published var selectedCurrency: String = "ALL"
    @Published var searchText: String = ""
    @Published var isLoading: Bool = false
    @Published var errorMessage: String?
    @Published var liveQuotes: [String: LiveStockQuote] = [:]

    private static let hktFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = TimeZone(identifier: "Asia/Hong_Kong")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    func buybackMcapRatio(for rec: BuybackRecord) -> Double? {
        guard let q = liveQuotes[rec.code],
              let mcapYi = q.totalMktCapYi, mcapYi > 0,
              let agg = rec.aggregatePrice else { return nil }
        let fxToHkd: [String: Double] = ["HKD": 1.0, "RMB": 1.08, "CNY": 1.08, "USD": 7.78, "GBP": 9.85, "EUR": 8.25]
        let mcapHkd = (mcapYi * 100_000_000.0) * (fxToHkd[q.currency.uppercased()] ?? 1.0)
        let aggHkd = agg * (fxToHkd[rec.currency.uppercased()] ?? 1.0)
        guard mcapHkd > 0 else { return nil }
        return aggHkd / mcapHkd
    }

    var filteredRecords: [BuybackRecord] {
        guard let report else { return [] }
        let base: [BuybackRecord]
        switch selectedTab {
        case .byAmount: base = report.sortedByAmount
        case .byMcapPct:
            base = report.targetRecords.sorted { a, b in
                let ra = buybackMcapRatio(for: a)
                let rb = buybackMcapRatio(for: b)
                switch (ra, rb) {
                case let (x?, y?): return x != y ? x > y : a.code < b.code
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil): return a.code < b.code
                }
            }
        case .byPct: base = report.sortedByPct
        case .officialOrder: base = report.targetRecords
        }

        return base.filter { rec in
            if selectedCurrency != "ALL" && rec.currency != selectedCurrency {
                return false
            }
            let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !q.isEmpty else { return true }
            let strippedQ = q.drop(while: { $0 == "0" })
            let strippedCode = rec.code.drop(while: { $0 == "0" })
            return rec.code.contains(q)
                || (!strippedQ.isEmpty && strippedCode.contains(strippedQ))
                || rec.nameZh.lowercased().contains(q)
                || rec.companyEn.lowercased().contains(q)
        }
    }

    var availableCurrencies: [String] {
        guard let report else { return ["ALL", "HKD", "RMB"] }
        return ["ALL"] + report.currencyTotals.map(\.currency)
    }

    func initialLoad() async {
        async let datesTask = HKEXService.shared.findAvailablePublishDates(limit: 10)
        await loadReport(publishDate: nil, forceRefresh: false)
        let dates = await datesTask
        if !dates.isEmpty {
            availableDates = dates
        } else if !selectedDateISO.isEmpty {
            availableDates = [selectedDateISO]
        }
    }

    func refreshQuotes() async {
        guard let report else { return }
        let codes = report.targetRecords.map(\.code)
        let fetched = await HKEXService.shared.fetchLiveQuotes(codes: codes)
        if !fetched.isEmpty {
            liveQuotes.merge(fetched) { _, new in new }
        }
    }

    func loadReport(publishDate: String?, forceRefresh: Bool = false) async {
        isLoading = true
        errorMessage = nil
        do {
            let result = try await HKEXService.shared.fetchReport(publishDate: publishDate, forceRefresh: forceRefresh)
            report = result
            selectedDateISO = result.publishDate
            if let d = Self.hktFormatter.date(from: result.publishDate) {
                pickerDate = d
            }
            if !availableDates.contains(result.publishDate) {
                availableDates = ([result.publishDate] + availableDates).sorted(by: >)
            }
            if !availableCurrencies.contains(selectedCurrency) {
                selectedCurrency = "ALL"
            }
            Task { await refreshQuotes() }
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    func loadSelectedPickerDate() async {
        let iso = Self.hktFormatter.string(from: pickerDate)
        await loadReport(publishDate: iso, forceRefresh: false)
    }
}

// MARK: - Root 5-Tab Pro App Shell

struct ContentView: View {
    @EnvironmentObject private var db: ProDatabaseService
    @EnvironmentObject private var subscription: SubscriptionManager

    @State private var selectedTab: ProTab = .overview
    @State private var activeFinancialCode: String = "00700"

    var body: some View {
        TabView(selection: $selectedTab) {
            OverviewTabView(
                onSelectTab: { tab in selectedTab = tab },
                onOpenCompany: { code in
                    activeFinancialCode = code
                    selectedTab = .financials
                }
            )
            .tabItem {
                Label(ProTab.overview.rawValue, systemImage: ProTab.overview.systemImage)
            }
            .tag(ProTab.overview)

            TradingDayDiffView(
                onOpenProTab: { selectedTab = .pro },
                onOpenCompany: { code in
                    activeFinancialCode = code
                    selectedTab = .financials
                }
            )
            .tabItem {
                Label(ProTab.diff.rawValue, systemImage: ProTab.diff.systemImage)
            }
            .tag(ProTab.diff)

            BuybackScreenerView(
                onOpenProTab: { selectedTab = .pro },
                onOpenCompany: { code in
                    activeFinancialCode = code
                    selectedTab = .financials
                }
            )
            .tabItem {
                Label(ProTab.screener.rawValue, systemImage: ProTab.screener.systemImage)
            }
            .tag(ProTab.screener)

            NavigationStack {
                CompanyFinancial360View(
                    initialCode: activeFinancialCode,
                    showCompanyPicker: true,
                    onOpenProTab: { selectedTab = .pro }
                )
            }
            .tabItem {
                Label(ProTab.financials.rawValue, systemImage: ProTab.financials.systemImage)
            }
            .tag(ProTab.financials)

            ProPaywallView(
                onOpenCompany: { code in
                    activeFinancialCode = code
                    selectedTab = .financials
                }
            )
            .tabItem {
                Label(ProTab.pro.rawValue, systemImage: ProTab.pro.systemImage)
            }
            .tag(ProTab.pro)
        }
        .tint(Color("AccentColor"))
    }
}

// MARK: - Tab 1: Overview

private enum KingWindow: String, CaseIterable, Identifiable {
    case ttm = "TTM"
    case y2026 = "2026"
    case d90 = "90日"
    case latest = "最新單日"

    var id: String { rawValue }
}

struct OverviewTabView: View {
    @EnvironmentObject private var db: ProDatabaseService
    @EnvironmentObject private var subscription: SubscriptionManager

    var onSelectTab: (ProTab) -> Void
    var onOpenCompany: (String) -> Void

    @State private var kingWindow: KingWindow = .ttm

    private var totalAllHkd: Double {
        if let yearly = db.manifest?.marketYearly, !yearly.isEmpty {
            return yearly.reduce(0) { $0 + $1.totalHkd }
        }
        return db.companies.reduce(0) { $0 + $1.buybackAllHkd }
    }

    private var total2026Hkd: Double {
        if let y26 = db.manifest?.marketYearly.first(where: { $0.year == 2026 }) {
            return y26.totalHkd
        }
        return db.companies.reduce(0) { $0 + $1.buyback2026Hkd }
    }

    private var latestDayTotalHkd: Double {
        db.companies.reduce(0) { $0 + $1.buybackLatestHkd }
    }

    private var latestDayCount: Int {
        db.companies.filter { $0.buybackLatestHkd > 0 }.count
    }

    private var topKings: [ProCompanySummary] {
        let sorted = db.companies.sorted { a, b in
            kingValue(a) > kingValue(b)
        }
        return Array(sorted.filter { kingValue($0) > 0 }.prefix(8))
    }

    private func kingValue(_ c: ProCompanySummary) -> Double {
        switch kingWindow {
        case .ttm: return c.buybackTtmHkd
        case .y2026: return c.buyback2026Hkd
        case .d90: return c.buyback90dHkd
        case .latest: return c.buybackLatestHkd
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    syncStatusBanner

                    if let err = db.lastError, db.companies.isEmpty {
                        ProEmptyStateCard(
                            systemImage: "icloud.slash",
                            title: "未能連線雲端回購資料庫",
                            message: err,
                            buttonTitle: "重試同步"
                        ) {
                            Task { await db.syncFromCloud(forceRefresh: true) }
                        }
                        whyBetterCard
                    } else if db.isLoading && db.companies.isEmpty {
                        VStack(spacing: 12) {
                            ProgressView()
                            Text("正在載入 2024–2026 港股回購與估值資料庫…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 44)
                    } else {
                        kpiGrid
                        monthlyChartCard
                        yearlyStripCard
                        signalHighlightsCard
                        topBuybackKingsCard
                        whyBetterCard
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("港股回購 Pro")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        onSelectTab(.pro)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: subscription.isPro ? "crown.fill" : "sparkles")
                            Text(subscription.isPro ? (subscription.hasActiveEntitlement ? "Pro" : "Pro 預覽") : "HK$18/月")
                                .font(.caption.weight(.bold))
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(subscription.isPro ? Color.orange.opacity(0.18) : Color("AccentColor").opacity(0.14))
                        .foregroundColor(subscription.isPro ? .orange : Color("AccentColor"))
                        .clipShape(Capsule())
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await db.syncFromCloud(forceRefresh: true) }
                    } label: {
                        if db.isLoading {
                            ProgressView()
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .disabled(db.isLoading)
                }
            }
            .refreshable {
                await db.syncFromCloud(forceRefresh: true)
            }
        }
    }

    private var syncStatusBanner: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(db.lastError == nil ? Color.green : Color.orange)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text(db.manifest != nil
                     ? "最新交易日 \(db.manifest?.latestTradingDate ?? "—") · 每日自動同步"
                     : "雲端資料庫待連線")
                    .font(.caption.weight(.semibold).monospacedDigit())
                Text("上次更新：\(db.lastSyncDisplay)\(db.isRefreshingQuotes ? " · 即時報價更新中" : "")")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("官方日報") {
                onSelectTab(.pro)
            }
            .font(.caption.weight(.semibold))
            .buttonStyle(.bordered)
            .controlSize(.mini)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var kpiGrid: some View {
        let cols = [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]
        let compCount = db.manifest?.companyCount ?? db.companies.count
        let totalRecs = db.manifest?.totalRecords ?? db.companies.reduce(0) { $0 + $1.txCount }

        return LazyVGrid(columns: cols, spacing: 8) {
            kpiCard(
                title: "2024–2026 累計回購",
                value: ProFormatter.hkdCurrencyCompact(totalAllHkd),
                subtitle: "跨越 \(db.manifest?.totalTradingDays ?? db.manifest?.tradingDates.count ?? 0) 個交易日",
                accent: Color("AccentColor")
            )
            kpiCard(
                title: "2026 年度回購額",
                value: ProFormatter.hkdCurrencyCompact(total2026Hkd),
                subtitle: "折合港元統一計算",
                accent: .green
            )
            kpiCard(
                title: "涵蓋回購上市公司",
                value: "\(BuybackFormatter.formatInt(compCount)) 隻",
                subtitle: "累計 \(BuybackFormatter.formatInt(totalRecs)) 筆官方紀錄",
                accent: .orange
            )
            kpiCard(
                title: "最新單日回購",
                value: ProFormatter.hkdCurrencyCompact(latestDayTotalHkd),
                subtitle: "當日出手 \(latestDayCount) 隻",
                accent: Color("AccentColor")
            )
        }
    }

    private func kpiCard(title: String, value: String, subtitle: String, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(value)
                .font(.title3.weight(.bold).monospacedDigit())
                .foregroundColor(accent)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(subtitle)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var monthlyChartCard: some View {
        let series = Array((db.manifest?.marketMonthly ?? []).suffix(18))
        return VStack(alignment: .leading, spacing: 10) {
            ProSectionHeader(
                title: "港股月度回購總額趨勢（港元億）",
                subtitle: "2024–2026 近 18 個月 · 官方主板數據折算",
                trailingText: "\(series.count) 個月"
            )

            if series.isEmpty {
                Text("暫無月度圖表數據")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 16)
            } else if #available(iOS 16.0, *) {
                #if canImport(Charts)
                Chart(series) { point in
                    BarMark(
                        x: .value("月份", String(point.month.dropFirst(2))),
                        y: .value("港元", point.hkdTotal / 100_000_000.0)
                    )
                    .foregroundStyle(by: .value("幣種", "HKD"))
                    BarMark(
                        x: .value("月份", String(point.month.dropFirst(2))),
                        y: .value("人民幣折算", point.rmbTotalHkd / 100_000_000.0)
                    )
                    .foregroundStyle(by: .value("幣種", "RMB/其他"))
                }
                .chartForegroundStyleScale([
                    "HKD": Color("AccentColor"),
                    "RMB/其他": Color.orange
                ])
                .chartXAxis {
                    AxisMarks { value in
                        if value.index % 3 == 0 {
                            AxisValueLabel()
                                .font(.system(size: 9))
                        }
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .leading) { value in
                        AxisGridLine()
                        AxisValueLabel {
                            if let d = value.as(Double.self) {
                                Text("\(Int(d))億")
                                    .font(.system(size: 9))
                            }
                        }
                    }
                }
                .frame(height: 185)
                #else
                fallbackMonthlyBars(series: series)
                #endif
            } else {
                fallbackMonthlyBars(series: series)
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func fallbackMonthlyBars(series: [MarketMonthlyPoint]) -> some View {
        let maxTotal = max(1.0, series.map(\.totalHkd).max() ?? 1.0)
        return HStack(alignment: .bottom, spacing: 4) {
            ForEach(series) { pt in
                VStack(spacing: 3) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color("AccentColor"))
                        .frame(height: max(4, CGFloat(pt.totalHkd / maxTotal) * 140))
                    Text(String(pt.month.suffix(2)))
                        .font(.system(size: 8))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .frame(height: 165)
    }

    private var yearlyStripCard: some View {
        let yearly = (db.manifest?.marketYearly ?? []).sorted { $0.year < $1.year }
        return Group {
            if !yearly.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ProSectionHeader(title: "2024–2026 年度回購對比", subtitle: "註銷股數 vs 庫存股改革")
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(yearly) { y in
                                let totSh = max(1, y.cancelShares + y.treasuryShares)
                                let cancelPct = Double(y.cancelShares) / Double(totSh) * 100.0
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("\(y.year) 年")
                                        .font(.caption.weight(.bold))
                                        .foregroundColor(Color("AccentColor"))
                                    Text(ProFormatter.hkdCurrencyCompact(y.totalHkd))
                                        .font(.subheadline.weight(.bold).monospacedDigit())
                                    Text("\(y.companies) 隻 · \(y.records) 筆")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                    Text("註銷比例 \(String(format: "%.1f%%", cancelPct))")
                                        .font(.caption2.weight(.semibold).monospacedDigit())
                                        .foregroundColor(cancelPct >= 75 ? .green : .orange)
                                }
                                .padding(11)
                                .frame(minWidth: 148, alignment: .leading)
                                .background(Color(.tertiarySystemGroupedBackground))
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                        }
                    }
                }
                .padding(14)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
        }
    }

    private var signalHighlightsCard: some View {
        let tDiff = db.diffLatest?.tVsT1
        let joinedCount = tDiff?.newlyJoined.count ?? 0
        let firstTimeCount = tDiff?.newlyJoined.filter { $0.subType == "first_time" }.count ?? 0
        let pausedCount = tDiff?.paused.count ?? 0
        let streakPausedCount = tDiff?.streakPaused.count ?? 0

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                ProSectionHeader(title: "今日異動訊號雷達", subtitle: tDiff?.label ?? "T vs T-1 交易日對比")
                Button("查看全部") {
                    onSelectTab(.diff)
                }
                .font(.caption.weight(.semibold))
            }

            HStack(spacing: 8) {
                signalTile(title: "新加入/重啟", count: joinedCount, detail: "破冰 \(firstTimeCount)", color: .green)
                signalTile(title: "當日暫停", count: pausedCount, detail: "昨日有買", color: .orange)
                signalTile(title: "斷纜預警", count: streakPausedCount, detail: "連買急停", color: .red)
            }

            if let highlights = tDiff?.newlyJoined.prefix(3), !highlights.isEmpty {
                VStack(spacing: 6) {
                    ForEach(Array(highlights)) { item in
                        Button {
                            onOpenCompany(item.code)
                        } label: {
                            HStack {
                                ProPillBadge(
                                    text: item.subType == "first_time" ? "首次破冰" : "重啟回購",
                                    color: .green
                                )
                                Text("\(item.code) \(item.nameZh)")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer()
                                Text(ProFormatter.hkdCurrencyCompact(item.amountHkd))
                                    .font(.caption.weight(.bold).monospacedDigit())
                                    .foregroundStyle(.primary)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(Color(.tertiarySystemGroupedBackground))
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func signalTile(title: String, count: Int, detail: String, color: Color) -> some View {
        Button {
            onSelectTab(.diff)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text("\(count)")
                    .font(.title2.weight(.bold).monospacedDigit())
                    .foregroundColor(color)
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(color.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var topBuybackKingsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                ProSectionHeader(title: "回購王龍虎榜", subtitle: "點擊查看三年三表與估值錨點")
                Button("篩選全部") {
                    onSelectTab(.screener)
                }
                .font(.caption.weight(.semibold))
            }

            Picker("回購區間", selection: $kingWindow) {
                ForEach(KingWindow.allCases) { w in
                    Text(w.rawValue).tag(w)
                }
            }
            .pickerStyle(.segmented)

            ForEach(Array(topKings.enumerated()), id: \.element.id) { idx, comp in
                Button {
                    onOpenCompany(comp.code)
                } label: {
                    HStack(spacing: 10) {
                        Text("\(idx + 1)")
                            .font(.caption.weight(.bold).monospacedDigit())
                            .frame(width: 22, height: 22)
                            .background(idx < 3 ? Color.orange.opacity(0.18) : Color.secondary.opacity(0.12))
                            .foregroundColor(idx < 3 ? .orange : .secondary)
                            .clipShape(Circle())

                        AlphaScoreRing(score: comp.alphaScore, size: 40)

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                Text(comp.code)
                                    .font(.caption.weight(.bold).monospacedDigit())
                                    .foregroundColor(Color("AccentColor"))
                                Text(comp.nameZh)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                            }
                            HStack(spacing: 6) {
                                if let tag = comp.valuationTag {
                                    Text(tag)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                if let sy = comp.shareholderYieldPct {
                                    Text("股東回報 \(String(format: "%.1f%%", sy))")
                                        .font(.caption2.weight(.semibold).monospacedDigit())
                                        .foregroundColor(.green)
                                }
                            }
                        }

                        Spacer(minLength: 4)

                        VStack(alignment: .trailing, spacing: 2) {
                            Text(ProFormatter.hkdCurrencyCompact(kingValue(comp)))
                                .font(.subheadline.weight(.bold).monospacedDigit())
                                .foregroundStyle(.primary)
                            if let px = db.effectivePrice(for: comp) {
                                let chg = db.effectiveChangePct(for: comp) ?? 0
                                Text("$\(BuybackFormatter.formatPrice(px)) \(chg >= 0 ? "+" : "")\(String(format: "%.2f%%", chg))")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundColor(signedColor(chg))
                            }
                        }
                    }
                    .padding(.vertical, 6)
                }
                .buttonStyle(.plain)

                if idx < topKings.count - 1 {
                    Divider()
                }
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var whyBetterCard: some View {
        let rows: [(String, String, String)] = [
            ("歷史跨度", "僅逐日下載 .xls", "2024–2026 完整雲端時序"),
            ("異動與斷纜", "需自行人手比對", "T vs T-1 / 5D / 20D / 斷纜雷達"),
            ("均價錨點", "缺乏跨日幣種換算", "同幣種港元 VWAP 區間對比現價"),
            ("財務與估值", "無財報數據", "三年三表＋PE/PB/P-FCF/ROE"),
            ("資金品質", "分不清真假回購", "FCF 回購覆蓋率＋註銷純度"),
            ("報表匯出", "英文零散格式", "一鍵 6 分頁繁中 QA Excel")
        ]

        return VStack(alignment: .leading, spacing: 10) {
            ProSectionHeader(
                title: "為何勝過港交所網站 100 倍",
                subtitle: "機構級研究工作流，HK$18/月即享"
            )

            HStack {
                Text("維度").font(.caption2.weight(.bold)).frame(width: 74, alignment: .leading)
                Text("港交所原網").font(.caption2.weight(.bold)).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                Text("港股回購 Pro").font(.caption2.weight(.bold)).foregroundColor(Color("AccentColor")).frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()

            ForEach(rows, id: \.0) { dim, hkex, pro in
                HStack(alignment: .top, spacing: 8) {
                    Text(dim)
                        .font(.caption.weight(.semibold))
                        .frame(width: 74, alignment: .leading)
                    Text(hkex)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(pro)
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.green)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 2)
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

struct ShareFileItem: Identifiable {
    let id = UUID()
    let url: URL
}

struct ActivityShareSheet: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
