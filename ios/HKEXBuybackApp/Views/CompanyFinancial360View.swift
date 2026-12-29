import SwiftUI
#if canImport(Charts)
import Charts
#endif

private enum StatementTab: String, CaseIterable, Identifiable {
    case income = "損益表"
    case balance = "資產負債表"
    case cashflow = "現金流量表"
    case highlights = "關鍵指標"

    var id: String { rawValue }
}

struct CompanyFinancial360View: View {
    @EnvironmentObject private var db: ProDatabaseService
    @EnvironmentObject private var subscription: SubscriptionManager

    let initialCode: String
    var showCompanyPicker: Bool = false
    var onOpenProTab: () -> Void

    @State private var currentCode: String = ""
    @State private var searchInput: String = ""
    @State private var detail: CompanyFinancialDetail?
    @State private var timeline: [LedgerRow] = []
    @State private var statementTab: StatementTab = .income
    @State private var timelineYearFilter: String = "ALL"
    @State private var isLoadingDetail: Bool = false

    private static let freeSampleCodes: Set<String> = ["00700", "00005"]

    private var activeCode: String {
        currentCode.isEmpty ? initialCode : currentCode
    }

    private var company: ProCompanySummary? {
        db.company(for: activeCode)
    }

    private var canViewFullFinancials: Bool {
        subscription.isPro || Self.freeSampleCodes.contains(activeCode)
    }

    private var quickPickCompanies: [ProCompanySummary] {
        var result: [ProCompanySummary] = []
        let watched = db.watchedCompanies
        result.append(contentsOf: watched)
        for sample in ["00700", "00005", "01299", "01810", "09988"] {
            if let c = db.company(for: sample), !result.contains(where: { $0.code == c.code }) {
                result.append(c)
            }
        }
        return Array(result.prefix(8))
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                if showCompanyPicker {
                    companyPickerBar
                }

                if let comp = company {
                    heroHeaderCard(comp)
                    alphaCard(comp)
                    vwapAndMandateCard(comp)
                    valuationScorecard(comp)

                    if canViewFullFinancials {
                        highlightsChartCard
                        statementsCard
                        timelineCard
                    } else {
                        ProLockBannerCard(
                            title: "解鎖 \(comp.code) \(comp.nameZh) 三年三表與 2024–2026 回購明細",
                            subtitle: "免費版完整開放 00700 騰訊控股與 00005 匯豐控股示範。升級港股回購 Pro（HK$18/月起）解鎖全部港股損益表、資產負債表、現金流量表與歷史逐日成交紀錄。"
                        ) {
                            onOpenProTab()
                        }
                    }
                } else {
                    ProEmptyStateCard(
                        systemImage: "doc.text.magnifyingglass",
                        title: "請選擇港股上市公司",
                        message: "可從上方輸入股號或從總覽／異動／篩選點擊任何回購股。"
                    )
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, 28)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(company.map { "\($0.code) \($0.nameZh)" } ?? "三年三表")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if let comp = company {
                    Button {
                        db.toggleWatchlist(code: comp.code)
                    } label: {
                        Image(systemName: db.isWatched(comp.code) ? "star.fill" : "star")
                            .foregroundColor(db.isWatched(comp.code) ? .orange : .primary)
                    }
                }
            }
        }
        .task(id: activeCode) {
            await loadCompanyData(code: activeCode)
        }
        .onChange(of: initialCode) { newCode in
            if showCompanyPicker && newCode != currentCode {
                currentCode = newCode
            }
        }
    }

    private var companyPickerBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("跳轉股號或名稱（如 00700 / 1299 / 匯豐）", text: $searchInput)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                    .onSubmit { resolveSearchJump() }
                if !searchInput.isEmpty {
                    Button("前往") { resolveSearchJump() }
                        .font(.caption.weight(.bold))
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))

            if !quickPickCompanies.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(quickPickCompanies) { c in
                            let selected = c.code == activeCode
                            Button {
                                currentCode = c.code
                            } label: {
                                HStack(spacing: 4) {
                                    if db.isWatched(c.code) {
                                        Image(systemName: "star.fill").font(.system(size: 9))
                                    }
                                    Text("\(c.code) \(c.nameZh)")
                                        .lineLimit(1)
                                }
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(selected ? Color("AccentColor") : Color(.secondarySystemGroupedBackground))
                                .foregroundColor(selected ? .white : .primary)
                                .clipShape(Capsule())
                            }
                        }
                    }
                }
            }
        }
    }

    private func heroHeaderCard(_ comp: ProCompanySummary) -> some View {
        let px = db.effectivePrice(for: comp)
        let chg = db.effectiveChangePct(for: comp)
        let mcap = db.effectiveMarketCapHkd(for: comp)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(comp.code)
                            .font(.caption.weight(.bold).monospacedDigit())
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color("AccentColor").opacity(0.14))
                            .foregroundColor(Color("AccentColor"))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                        if let org = comp.orgType, !org.isEmpty {
                            ProPillBadge(text: org, color: .secondary)
                        }
                        if Self.freeSampleCodes.contains(comp.code) && !subscription.isPro {
                            ProPillBadge(text: "免費示範", color: .green)
                        }
                    }
                    Text(comp.nameZh)
                        .font(.title3.weight(.bold))
                    Text(comp.companyEn)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 2) {
                    Text(px.map { "HK$\(BuybackFormatter.formatPrice($0))" } ?? "—")
                        .font(.title2.weight(.bold).monospacedDigit())
                    if let chg {
                        Text("\(chg >= 0 ? "+" : "")\(String(format: "%.2f%%", chg))")
                            .font(.caption.weight(.bold).monospacedDigit())
                            .foregroundColor(signedColor(chg))
                    }
                    Text("總市值 \(ProFormatter.hkdCurrencyCompact(mcap))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 6) {
                if let vt = comp.valuationTag {
                    ProPillBadge(text: vt, color: Color("AccentColor"))
                }
                if let fq = comp.fundingQualityTag {
                    ProPillBadge(text: fq, color: fundingQualityColor(fq))
                }
                if let purity = comp.cancelPurityPct {
                    ProPillBadge(text: "註銷純度 \(String(format: "%.0f%%", purity))", color: purity >= 80 ? .green : .orange)
                }
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func alphaCard(_ comp: ProCompanySummary) -> some View {
        let bd = detail?.valuationDetail?.alphaBreakdown ?? comp.alphaBreakdown
        return HStack(spacing: 14) {
            AlphaScoreRing(score: detail?.valuationDetail?.alphaScore ?? comp.alphaScore, size: 68)

            VStack(alignment: .leading, spacing: 6) {
                Text("Alpha 回購品質總評（0–100）")
                    .font(.subheadline.weight(.bold))
                breakdownBar("股東總回報", value: bd?.shareholderYield, maxVal: 25, color: .green)
                breakdownBar("均價折讓", value: bd?.vwapDiscount, maxVal: 20, color: Color("AccentColor"))
                breakdownBar("現金流品質", value: bd?.qualityFcf, maxVal: 25, color: .teal)
                breakdownBar("估值與 ROE", value: bd?.valuationRoe, maxVal: 15, color: .orange)
                breakdownBar("註銷與連買", value: bd?.purityStreak, maxVal: 15, color: .purple)
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func breakdownBar(_ title: String, value: Double?, maxVal: Double, color: Color) -> some View {
        let v = value ?? 0
        return HStack(spacing: 6) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(width: 68, alignment: .leading)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.15))
                    Capsule().fill(color)
                        .frame(width: geo.size.width * CGFloat(min(1, max(0, v / maxVal))))
                }
            }
            .frame(height: 6)
            Text("\(Int(v.rounded()))/\(Int(maxVal))")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 34, alignment: .trailing)
        }
    }

    private func vwapAndMandateCard(_ comp: ProCompanySummary) -> some View {
        let livePx = db.effectivePrice(for: comp)
        let vwap90 = comp.vwap90dHkd
        let minP = comp.minPriceHkd
        let maxP = comp.maxPriceHkd
        let diffPct = db.effectivePriceVsVwap90dPct(for: comp)

        return VStack(alignment: .leading, spacing: 12) {
            ProSectionHeader(
                title: "管理層回購均價錨點（HKD）",
                subtitle: "現價較 90 日均價：\(ProFormatter.pct(diffPct, decimals: 2, signed: true))"
            )

            if let lo = minP, let hi = maxP, hi > lo {
                let span = hi - lo
                let vwapFrac = vwap90.map { min(1, max(0, ($0 - lo) / span)) }
                let pxFrac = livePx.map { min(1, max(0, ($0 - lo) / span)) }

                VStack(spacing: 6) {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(
                                    LinearGradient(
                                        colors: [Color.green.opacity(0.35), Color("AccentColor").opacity(0.25), Color.orange.opacity(0.35)],
                                        startPoint: .leading,
                                        endPoint: .trailing
                                    )
                                )
                                .frame(height: 12)
                                .frame(maxHeight: .infinity, alignment: .center)

                            if let vf = vwapFrac {
                                Rectangle()
                                    .fill(Color("AccentColor"))
                                    .frame(width: 3, height: 22)
                                    .offset(x: max(0, geo.size.width * CGFloat(vf) - 1.5))
                            }

                            if let pf = pxFrac {
                                Circle()
                                    .fill((diffPct ?? 0) <= 0 ? Color.green : Color.orange)
                                    .overlay(Circle().stroke(Color.white, lineWidth: 2))
                                    .frame(width: 16, height: 16)
                                    .offset(x: max(0, geo.size.width * CGFloat(pf) - 8))
                            }
                        }
                    }
                    .frame(height: 24)

                    HStack {
                        Text("最低 $\(BuybackFormatter.formatPrice(lo))")
                        Spacer()
                        if let v = vwap90 {
                            Text("90D均價 $\(BuybackFormatter.formatPrice(v))")
                                .foregroundColor(Color("AccentColor"))
                                .fontWeight(.semibold)
                        }
                        Spacer()
                        Text("最高 $\(BuybackFormatter.formatPrice(hi))")
                    }
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
            } else {
                Text(comp.hasHkdTranche == false
                     ? "此股份主要於外幣市場回購（\(comp.primaryVwapCurr ?? comp.primaryCurrency) 均價：\(BuybackFormatter.formatPrice(comp.vwapPrimaryAll))），避免跨幣種誤導。"
                     : "暫無足夠港元區間價格數據。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Divider()

            MandateProgressBar(
                exhaustionPct: comp.effectiveMandateExhaustionPct,
                mandatePct: comp.mandatePct
            )

            HStack {
                Text("FCF 回購覆蓋率：\(ProFormatter.ratio(comp.fcfBuybackCoverage, decimals: 2, suffix: "x"))")
                    .font(.caption.weight(.semibold).monospacedDigit())
                Spacer()
                if let fcf = comp.fcfLatestHkd {
                    Text("最新 FCF：\(ProFormatter.hkdCurrencyCompact(fcf, currency: comp.finCurrency ?? "HKD"))")
                        .font(.caption.monospacedDigit())
                        .foregroundColor(fcf >= 0 ? .green : .red)
                }
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func valuationScorecard(_ comp: ProCompanySummary) -> some View {
        let items: [(String, String, Color)] = [
            ("PE (TTM)", ProFormatter.ratio(comp.peTtm, decimals: 2), .primary),
            ("PB", ProFormatter.ratio(comp.pb, decimals: 2), (comp.pb ?? 99) < 1 && (comp.pb ?? 0) > 0 ? .green : .primary),
            ("PS (TTM)", ProFormatter.ratio(comp.psTtm, decimals: 2), .primary),
            ("P/FCF", ProFormatter.ratio(comp.pFcf, decimals: 2), .primary),
            ("EV/EBIT", ProFormatter.ratio(comp.evEbit, decimals: 2), .primary),
            ("股息率", ProFormatter.pct(comp.dividendYieldPct, decimals: 2), .green),
            ("回購收益率", ProFormatter.pct(comp.buybackYieldTtmPct, decimals: 2), Color("AccentColor")),
            ("股東總回報", ProFormatter.pct(comp.shareholderYieldPct, decimals: 2), .green),
            ("ROE", ProFormatter.pct(comp.roe, decimals: 2), .primary),
            ("5年平均ROE", ProFormatter.pct(comp.roe5yAvg, decimals: 2), .primary),
            ("毛利率", ProFormatter.pct(comp.grossMargin, decimals: 1), .primary),
            ("淨利率", ProFormatter.pct(comp.netMargin, decimals: 1), .primary),
            ("資產負債率", ProFormatter.pct(comp.debtAssetRatio, decimals: 1), .primary),
            ("淨現金", ProFormatter.hkdCurrencyCompact(comp.netCashHkd, currency: comp.finCurrency ?? "HKD"), (comp.netCashHkd ?? 0) >= 0 ? .green : .orange),
            ("淨現金/市值", ProFormatter.pct(comp.netCashToMcapPct, decimals: 1), .primary),
            ("連續回購", "\(comp.streakDays) 日", comp.streakDays >= 5 ? .orange : .primary)
        ]

        let cols = [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]
        return VStack(alignment: .leading, spacing: 10) {
            ProSectionHeader(title: "估值與基本面記分牌", subtitle: comp.fiscalYearLatest.map { "財報基準：\($0)（\(comp.finCurrency ?? "原幣")）" })
            LazyVGrid(columns: cols, spacing: 8) {
                ForEach(items, id: \.0) { label, value, color in
                    HStack {
                        Text(label)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(value)
                            .font(.caption.weight(.bold).monospacedDigit())
                            .foregroundColor(color)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color(.tertiarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var highlightsChartCard: some View {
        let h = detail?.highlights5y
        return Group {
            if let h, !h.years.isEmpty {
                let points: [(year: String, rev: Double, np: Double, fcf: Double)] = Array(
                    zip(h.years.indices, h.years).map { idx, yr in
                        let r = idx < h.revenue.count ? (h.revenue[idx] ?? 0) : 0
                        let p = idx < h.netProfit.count ? (h.netProfit[idx] ?? 0) : 0
                        let f = idx < h.fcf.count ? (h.fcf[idx] ?? 0) : 0
                        return (ProFormatter.shortYear(yr), r / 1e8, p / 1e8, f / 1e8)
                    }.reversed()
                )

                VStack(alignment: .leading, spacing: 10) {
                    ProSectionHeader(title: "三年營收／淨利／FCF 趨勢", subtitle: "單位：億（\(detail?.currency ?? "原幣")）")
                    if #available(iOS 16.0, *) {
                        #if canImport(Charts)
                        Chart {
                            ForEach(points, id: \.year) { pt in
                                BarMark(
                                    x: .value("年度", pt.year),
                                    y: .value("金額", pt.np)
                                )
                                .foregroundStyle(by: .value("指標", "歸母淨利"))
                                .position(by: .value("指標", "歸母淨利"))

                                BarMark(
                                    x: .value("年度", pt.year),
                                    y: .value("金額", pt.fcf)
                                )
                                .foregroundStyle(by: .value("指標", "自由現金流"))
                                .position(by: .value("指標", "自由現金流"))
                            }
                        }
                        .chartForegroundStyleScale([
                            "歸母淨利": Color("AccentColor"),
                            "自由現金流": Color.green
                        ])
                        .frame(height: 170)
                        #endif
                    }
                }
                .padding(14)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
        }
    }

    private var statementsCard: some View {
        let years = detail?.years ?? []
        let rows: [StatementRow] = {
            switch statementTab {
            case .income: return detail?.incomeStatement ?? []
            case .balance: return detail?.balanceSheet ?? []
            case .cashflow: return detail?.cashflowStatement ?? []
            case .highlights: return []
            }
        }()

        return VStack(alignment: .leading, spacing: 10) {
            ProSectionHeader(
                title: "三年三表深度財務",
                subtitle: "左右滑動檢視年度（單位：\(detail?.currency ?? "原幣")）"
            )

            if let interim = detail?.latestInterim, let rDate = interim.reportDate {
                HStack(spacing: 8) {
                    ProPillBadge(text: interim.reportType ?? "最新中期", color: Color("AccentColor"))
                    Text("\(rDate) · 營收 \(ProFormatter.statementAmount(interim.revenue, isPct: false)) · 淨利 \(ProFormatter.statementAmount(interim.netProfit, isPct: false))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Picker("報表類型", selection: $statementTab) {
                ForEach(StatementTab.allCases) { t in
                    Text(t.rawValue).tag(t)
                }
            }
            .pickerStyle(.segmented)

            if isLoadingDetail {
                ProgressView("載入三年三表分片…")
                    .padding(.vertical, 28)
                    .frame(maxWidth: .infinity)
            } else if statementTab == .highlights {
                highlightsTableView
            } else if years.isEmpty || rows.isEmpty {
                Text("此公司暫無完整 \(statementTab.rawValue) 數據。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 20)
            } else {
                stickyStatementTable(years: years, rows: rows)
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func stickyStatementTable(years: [String], rows: [StatementRow]) -> some View {
        HStack(alignment: .top, spacing: 0) {
            // Sticky left label column
            VStack(alignment: .leading, spacing: 0) {
                Text("項目")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 124, height: 32, alignment: .leading)
                Divider()
                ForEach(rows) { row in
                    Text(row.label)
                        .font(.caption2.weight(row.isBold ? .bold : .regular))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .frame(width: 124, height: 36, alignment: .leading)
                    Divider()
                }
            }
            .background(Color(.secondarySystemGroupedBackground))

            // Horizontally scrolling year columns
            ScrollView(.horizontal, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 0) {
                        ForEach(years, id: \.self) { yr in
                            Text(ProFormatter.shortYear(yr))
                                .font(.caption2.weight(.bold).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 86, height: 32, alignment: .trailing)
                        }
                    }
                    Divider()
                    ForEach(rows) { row in
                        HStack(spacing: 0) {
                            ForEach(years, id: \.self) { yr in
                                let val = row.values[yr] ?? nil
                                Text(ProFormatter.statementAmount(val, isPct: row.isPct))
                                    .font(.caption2.weight(row.isBold ? .bold : .regular).monospacedDigit())
                                    .foregroundColor((val ?? 0) < 0 ? .red : .primary)
                                    .frame(width: 86, height: 36, alignment: .trailing)
                            }
                        }
                        Divider()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var highlightsTableView: some View {
        if let h = detail?.highlights5y, !h.years.isEmpty {
            let metrics: [(String, [Double?], Bool)] = [
                ("營業總收入", h.revenue, false),
                ("歸母淨利潤", h.netProfit, false),
                ("經營現金流", h.ocf, false),
                ("資本開支", h.capex, false),
                ("自由現金流", h.fcf, false),
                ("總資產", h.totalAssets, false),
                ("有息負債", h.totalDebt, false),
                ("現金及等價物", h.cash, false),
                ("淨現金", h.netCash, false),
                ("股東權益", h.equity, false),
                ("EPS", h.eps, false),
                ("DPS", h.dps, false),
                ("BPS", h.bps, false),
                ("ROE", h.roe, true),
                ("毛利率", h.grossMargin, true),
                ("淨利率", h.netMargin, true),
                ("資產負債率", h.debtAssetRatio, true)
            ]

            HStack(alignment: .top, spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    Text("指標").font(.caption2.weight(.bold)).foregroundStyle(.secondary).frame(width: 108, height: 32, alignment: .leading)
                    Divider()
                    ForEach(metrics, id: \.0) { title, _, _ in
                        Text(title).font(.caption2.weight(.semibold)).frame(width: 108, height: 32, alignment: .leading)
                        Divider()
                    }
                }
                ScrollView(.horizontal, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 0) {
                            ForEach(h.years, id: \.self) { yr in
                                Text(ProFormatter.shortYear(yr))
                                    .font(.caption2.weight(.bold).monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .frame(width: 82, height: 32, alignment: .trailing)
                            }
                        }
                        Divider()
                        ForEach(metrics, id: \.0) { _, vals, isPct in
                            HStack(spacing: 0) {
                                ForEach(h.years.indices, id: \.self) { idx in
                                    let val = idx < vals.count ? vals[idx] : nil
                                    Text(ProFormatter.statementAmount(val, isPct: isPct))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundColor((val ?? 0) < 0 ? .red : .primary)
                                        .frame(width: 82, height: 32, alignment: .trailing)
                                }
                            }
                            Divider()
                        }
                    }
                }
            }
        } else {
            Text("暫無三年關鍵指標摘要。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var timelineCard: some View {
        let filtered = timeline.filter { row in
            timelineYearFilter == "ALL" || row.td.hasPrefix(timelineYearFilter)
        }
        return VStack(alignment: .leading, spacing: 10) {
            ProSectionHeader(
                title: "2024–2026 公司逐日回購紀錄",
                subtitle: "顯示最新 \(min(40, filtered.count)) / 共 \(filtered.count) 筆",
                trailingText: db.isLoadingLedger ? "載入中…" : nil
            )

            Picker("年度", selection: $timelineYearFilter) {
                Text("全部").tag("ALL")
                Text("2026").tag("2026")
                Text("2025").tag("2025")
                Text("2024").tag("2024")
            }
            .pickerStyle(.segmented)

            if filtered.isEmpty {
                Text(db.isLoadingLedger ? "正在下載年度帳本分片…" : "此篩選年度內無官方回購紀錄。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 16)
            } else {
                ForEach(Array(filtered.prefix(40))) { row in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                Text(row.td)
                                    .font(.caption.weight(.bold).monospacedDigit())
                                if row.late == 1 {
                                    ProPillBadge(text: "補報", color: .orange)
                                }
                                ProPillBadge(text: row.curr, color: .secondary)
                            }
                            Text("股數 \(BuybackFormatter.formatInt(row.shares)) · 價位 \(BuybackFormatter.formatPrice(row.low))–\(BuybackFormatter.formatPrice(row.high))")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(ProFormatter.hkdCurrencyCompact(row.amtHkd))
                                .font(.caption.weight(.bold).monospacedDigit())
                            if let pct = row.cumPct {
                                Text("累計 \(ProFormatter.decimalPctFromFraction(pct))")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundColor(.orange)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                    Divider()
                }
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func resolveSearchJump() {
        let q = searchInput.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return }
        let strippedQ = q.drop(while: { $0 == "0" })
        if let found = db.companies.first(where: { c in
            let sc = c.code.drop(while: { $0 == "0" })
            return c.code == q || (!strippedQ.isEmpty && sc == strippedQ) || c.nameZh.lowercased().contains(q) || c.companyEn.lowercased().contains(q)
        }) {
            currentCode = found.code
            searchInput = ""
        }
    }

    private func loadCompanyData(code: String) async {
        guard !code.isEmpty else { return }
        if db.liveQuotes[code] == nil {
            await db.refreshLiveQuotes(extraCodes: [code])
        }
        guard canViewFullFinancials else {
            detail = nil
            timeline = []
            return
        }
        isLoadingDetail = true
        async let finTask = db.fetchFinancialDetail(for: code)
        async let tlTask = db.fetchCompanyTimeline(code: code)
        detail = await finTask
        timeline = await tlTask
        isLoadingDetail = false
    }
}
