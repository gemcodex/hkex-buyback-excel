import SwiftUI

private enum ScreenerPreset: String, CaseIterable, Identifiable {
    case all = "全部"
    case cashCow = "現金牛高股東回報"
    case deepDiscount = "抄公司底・破淨真註銷"
    case streakKing = "連續猛烈回購王"
    case freshJoin = "今日破冰新加入"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .all: return "square.grid.2x2"
        case .cashCow: return "dollarsign.circle.fill"
        case .deepDiscount: return "arrow.down.right.circle.fill"
        case .streakKing: return "flame.fill"
        case .freshJoin: return "sparkles"
        }
    }

    var hint: String {
        switch self {
        case .all: return "所有回購股"
        case .cashCow: return "股東回報≥6%・FCF正"
        case .deepDiscount: return "PB<1・低於均價・真註銷"
        case .streakKing: return "連買≥5日・持續護盤"
        case .freshJoin: return "新加入／強勢重啟"
        }
    }
}

private enum ScreenerSortOption: String, CaseIterable, Identifiable {
    case alphaDesc = "Alpha 分數"
    case shareholderYieldDesc = "股東總回報"
    case ttmBuybackDesc = "TTM 回購額"
    case buybackYieldDesc = "回購收益率"
    case vwapDiscountAsc = "均價折讓最深"
    case streakDesc = "連續回購日數"
    case latestBuybackDesc = "最新單日金額"
    case divYieldDesc = "股息率"
    case peAsc = "PE 低→高"
    case pbAsc = "PB 低→高"

    var id: String { rawValue }
}

private struct ScreenerFilters {
    var minTtmBuybackHkd: Double = 0
    var minBuybackYieldPct: Double = 0
    var minShareholderYieldPct: Double = 0
    var maxPriceVsVwap90dPct: Double? = nil
    var minCancelPurityPct: Double = 0
    var maxPeTtm: Double? = nil
    var maxPb: Double? = nil
    var minRoePct: Double = 0
    var requirePositiveFcf: Bool = false
    var requireNetCash: Bool = false
    var watchlistOnly: Bool = false
    var mandateAlertOnly: Bool = false

    var activeCount: Int {
        var n = 0
        if minTtmBuybackHkd > 0 { n += 1 }
        if minBuybackYieldPct > 0 { n += 1 }
        if minShareholderYieldPct > 0 { n += 1 }
        if maxPriceVsVwap90dPct != nil { n += 1 }
        if minCancelPurityPct > 0 { n += 1 }
        if maxPeTtm != nil { n += 1 }
        if maxPb != nil { n += 1 }
        if minRoePct > 0 { n += 1 }
        if requirePositiveFcf { n += 1 }
        if requireNetCash { n += 1 }
        if watchlistOnly { n += 1 }
        if mandateAlertOnly { n += 1 }
        return n
    }
}

struct BuybackScreenerView: View {
    @EnvironmentObject private var db: ProDatabaseService
    @EnvironmentObject private var subscription: SubscriptionManager

    var onOpenProTab: () -> Void
    var onOpenCompany: (String) -> Void

    @State private var searchText: String = ""
    @State private var preset: ScreenerPreset = .all
    @State private var sortOption: ScreenerSortOption = .alphaDesc
    @State private var filters = ScreenerFilters()
    @State private var showingFilterSheet = false

    private var filteredCompanies: [ProCompanySummary] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let strippedQ = q.drop(while: { $0 == "0" })

        let matched = db.companies.filter { c in
            // Search box
            if !q.isEmpty {
                let strippedCode = c.code.drop(while: { $0 == "0" })
                let hit = c.code.contains(q)
                    || (!strippedQ.isEmpty && strippedCode.contains(strippedQ))
                    || c.nameZh.lowercased().contains(q)
                    || c.companyEn.lowercased().contains(q)
                if !hit { return false }
            }

            // Preset rules
            let vwapDiff = db.effectivePriceVsVwap90dPct(for: c)
            let diffStat = db.effectiveDiffStatus(for: c)
            switch preset {
            case .all: break
            case .cashCow:
                let sy = c.shareholderYieldPct ?? 0
                let fcfOk = (c.fcfLatestHkd ?? 0) > 0 || c.isFinancialOrg
                if sy < 6.0 || !fcfOk { return false }
            case .deepDiscount:
                let pbOk = (c.pb ?? 99) < 1.0 && (c.pb ?? 0) > 0
                let vwapOk = (vwapDiff ?? 99) <= 0.0
                let purityOk = (c.cancelPurityPct ?? 0) >= 80.0
                if !(pbOk && vwapOk && purityOk) { return false }
            case .streakKing:
                if c.streakDays < 5 { return false }
            case .freshJoin:
                if diffStat != "new_first_time" && diffStat != "new_resumed" { return false }
            }

            // Custom filter sheet
            if filters.minTtmBuybackHkd > 0 && c.buybackTtmHkd < filters.minTtmBuybackHkd { return false }
            if filters.minBuybackYieldPct > 0 && (c.buybackYieldTtmPct ?? -999) < filters.minBuybackYieldPct { return false }
            if filters.minShareholderYieldPct > 0 && (c.shareholderYieldPct ?? -999) < filters.minShareholderYieldPct { return false }
            if let maxV = filters.maxPriceVsVwap90dPct {
                guard let vd = vwapDiff, vd <= maxV else { return false }
            }
            if filters.minCancelPurityPct > 0 && (c.cancelPurityPct ?? -1) < filters.minCancelPurityPct { return false }
            if let maxPE = filters.maxPeTtm {
                guard let pe = c.peTtm, pe > 0, pe <= maxPE else { return false }
            }
            if let maxPB = filters.maxPb {
                guard let pb = c.pb, pb > 0, pb <= maxPB else { return false }
            }
            if filters.minRoePct > 0 && (c.roe ?? -999) < filters.minRoePct { return false }
            if filters.requirePositiveFcf && (c.fcfLatestHkd ?? 0) <= 0 { return false }
            if filters.requireNetCash && (c.netCashHkd ?? 0) <= 0 { return false }
            if filters.watchlistOnly && !db.isWatched(c.code) { return false }
            if filters.mandateAlertOnly && !(c.mandateAlert ?? ((c.mandatePct ?? 0) >= 0.08)) { return false }

            return true
        }

        return matched.sorted { a, b in
            switch sortOption {
            case .alphaDesc:
                return (a.alphaScore ?? -1) != (b.alphaScore ?? -1)
                    ? (a.alphaScore ?? -1) > (b.alphaScore ?? -1)
                    : a.buybackTtmHkd > b.buybackTtmHkd
            case .shareholderYieldDesc:
                return (a.shareholderYieldPct ?? -999) > (b.shareholderYieldPct ?? -999)
            case .ttmBuybackDesc:
                return a.buybackTtmHkd > b.buybackTtmHkd
            case .buybackYieldDesc:
                return (a.buybackYieldTtmPct ?? -999) > (b.buybackYieldTtmPct ?? -999)
            case .vwapDiscountAsc:
                return (db.effectivePriceVsVwap90dPct(for: a) ?? 999) < (db.effectivePriceVsVwap90dPct(for: b) ?? 999)
            case .streakDesc:
                return a.streakDays != b.streakDays ? a.streakDays > b.streakDays : a.buyback30dHkd > b.buyback30dHkd
            case .latestBuybackDesc:
                return a.buybackLatestHkd > b.buybackLatestHkd
            case .divYieldDesc:
                return (a.dividendYieldPct ?? -999) > (b.dividendYieldPct ?? -999)
            case .peAsc:
                let pa = (a.peTtm ?? -1) > 0 ? (a.peTtm ?? 99999) : 99999
                let pbVal = (b.peTtm ?? -1) > 0 ? (b.peTtm ?? 99999) : 99999
                return pa < pbVal
            case .pbAsc:
                let pa = (a.pb ?? -1) > 0 ? (a.pb ?? 99999) : 99999
                let pbVal = (b.pb ?? -1) > 0 ? (b.pb ?? 99999) : 99999
                return pa < pbVal
            }
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 10) {
                    omniboxBar
                    presetsStrip
                    sortAndCountBar

                    if preset != .all && !subscription.isPro {
                        ProLockBannerCard(
                            title: "解鎖四大回購大師策略預設",
                            subtitle: "「\(preset.rawValue)」屬 Pro 專屬量化策略。升級 HK$18/月即享全部預設策略與 12 項進階財務篩選。"
                        ) {
                            onOpenProTab()
                        }
                    } else if filteredCompanies.isEmpty {
                        ProEmptyStateCard(
                            systemImage: "magnifyingglass",
                            title: "未找到符合條件的公司",
                            message: "試放寬估值／均價篩選條件或切換策略預設。",
                            buttonTitle: "重設篩選"
                        ) {
                            preset = .all
                            searchText = ""
                            filters = ScreenerFilters()
                        }
                    } else {
                        let visibleCount = subscription.isPro ? filteredCompanies.count : min(15, filteredCompanies.count)
                        LazyVStack(spacing: 8) {
                            ForEach(Array(filteredCompanies.prefix(visibleCount))) { comp in
                                ScreenerRowCard(
                                    company: comp,
                                    livePrice: db.effectivePrice(for: comp),
                                    changePct: db.effectiveChangePct(for: comp),
                                    vwapDiffPct: db.effectivePriceVsVwap90dPct(for: comp),
                                    diffStatus: db.effectiveDiffStatus(for: comp),
                                    isWatched: db.isWatched(comp.code),
                                    onToggleWatch: { db.toggleWatchlist(code: comp.code) },
                                    onTap: { onOpenCompany(comp.code) }
                                )
                            }
                        }

                        if !subscription.isPro && filteredCompanies.count > 15 {
                            ProLockBannerCard(
                                title: "尚有 \(filteredCompanies.count - 15) 隻公司結果未顯示",
                                subtitle: "免費版僅顯示前 15 筆搜尋結果。升級港股回購 Pro 解鎖全市場回購數據與進階篩選器。"
                            ) {
                                onOpenProTab()
                            }
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("篩選搜尋")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingFilterSheet = true
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "slider.horizontal.3")
                            if filters.activeCount > 0 {
                                Text("\(filters.activeCount)")
                                    .font(.caption2.weight(.bold).monospacedDigit())
                            }
                        }
                    }
                }
            }
            .sheet(isPresented: $showingFilterSheet) {
                ScreenerFilterSheet(filters: $filters)
            }
        }
    }

    private var omniboxBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("搜尋股號（如 700 / 00700）、中文或英文名", text: $searchText)
                .textInputAutocapitalization(.never)
                .disableAutocorrection(true)
            if !searchText.isEmpty {
                Button { searchText = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var presetsStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(ScreenerPreset.allCases) { p in
                    let active = p == preset
                    Button {
                        preset = p
                        if p == .cashCow { sortOption = .shareholderYieldDesc }
                        else if p == .deepDiscount { sortOption = .vwapDiscountAsc }
                        else if p == .streakKing { sortOption = .streakDesc }
                        else if p == .freshJoin { sortOption = .latestBuybackDesc }
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 4) {
                                Image(systemName: p.icon)
                                    .font(.caption)
                                Text(p.rawValue)
                                    .font(.caption.weight(.bold))
                                    .lineLimit(1)
                            }
                            Text(p.hint)
                                .font(.caption2)
                                .opacity(active ? 0.85 : 0.7)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 8)
                        .background(active ? Color("AccentColor") : Color(.secondarySystemGroupedBackground))
                        .foregroundColor(active ? .white : .primary)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                }
            }
        }
    }

    private var sortAndCountBar: some View {
        HStack {
            Text("符合 \(filteredCompanies.count) 隻")
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(.secondary)
            if filters.activeCount > 0 {
                Button("清除 \(filters.activeCount) 項篩選") {
                    filters = ScreenerFilters()
                }
                .font(.caption2.weight(.semibold))
                .foregroundColor(.orange)
            }
            Spacer()
            Menu {
                ForEach(ScreenerSortOption.allCases) { opt in
                    Button {
                        sortOption = opt
                    } label: {
                        if opt == sortOption {
                            Label(opt.rawValue, systemImage: "checkmark")
                        } else {
                            Text(opt.rawValue)
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.up.arrow.down")
                    Text(sortOption.rawValue)
                }
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(Capsule())
            }
        }
    }
}

private struct ScreenerRowCard: View {
    let company: ProCompanySummary
    let livePrice: Double?
    let changePct: Double?
    let vwapDiffPct: Double?
    let diffStatus: String?
    let isWatched: Bool
    let onToggleWatch: () -> Void
    let onTap: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 9) {
                AlphaScoreRing(score: company.alphaScore, size: 44)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(company.code)
                            .font(.caption.weight(.bold).monospacedDigit())
                            .foregroundColor(Color("AccentColor"))
                        Text(company.nameZh)
                            .font(.headline)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }
                    HStack(spacing: 5) {
                        if let badge = ProFormatter.diffStatusBadge(diffStatus) {
                            ProPillBadge(text: badge.label, color: badge.isPositive ? .green : .orange)
                        }
                        if company.streakDays >= 3 {
                            ProPillBadge(text: "連買\(company.streakDays)日", color: .orange)
                        }
                        if let fq = company.fundingQualityTag {
                            ProPillBadge(text: fq, color: fundingQualityColor(fq))
                        }
                    }
                }

                Spacer(minLength: 4)

                VStack(alignment: .trailing, spacing: 3) {
                    Button(action: onToggleWatch) {
                        Image(systemName: isWatched ? "star.fill" : "star")
                            .foregroundColor(isWatched ? .orange : .secondary)
                    }
                    .buttonStyle(.plain)

                    if let px = livePrice {
                        let chg = changePct ?? 0
                        Text("$\(BuybackFormatter.formatPrice(px))")
                            .font(.caption.weight(.bold).monospacedDigit())
                        Text("\(chg >= 0 ? "+" : "")\(String(format: "%.2f%%", chg))")
                            .font(.caption2.monospacedDigit())
                            .foregroundColor(signedColor(chg))
                    }
                }
            }

            HStack(spacing: 0) {
                miniMetric("TTM 回購", ProFormatter.hkdCurrencyCompact(company.buybackTtmHkd))
                Spacer()
                miniMetric("股東回報", ProFormatter.pct(company.shareholderYieldPct, decimals: 1), color: .green)
                Spacer()
                miniMetric("較90日均價", ProFormatter.pct(vwapDiffPct, decimals: 1, signed: true), color: (vwapDiffPct ?? 0) <= 0 ? .green : .orange)
                Spacer()
                miniMetric("PE / PB", "\(ProFormatter.ratio(company.peTtm, decimals: 1, suffix: "")) / \(ProFormatter.ratio(company.pb, decimals: 2, suffix: ""))")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color(.tertiarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
    }

    private func miniMetric(_ title: String, _ value: String, color: Color = .primary) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.weight(.bold).monospacedDigit())
                .foregroundColor(color)
                .lineLimit(1)
        }
    }
}

private struct ScreenerFilterSheet: View {
    @Binding var filters: ScreenerFilters
    @Environment(\.dismiss) private var dismiss

    private let minAmountOptions: [(String, Double)] = [
        ("不限", 0), ("1 億+", 1e8), ("5 億+", 5e8), ("10 億+", 1e9), ("50 億+", 5e9)
    ]

    var body: some View {
        NavigationStack {
            Form {
                Section("回購力度與品質") {
                    Picker("TTM 最低回購額", selection: $filters.minTtmBuybackHkd) {
                        ForEach(minAmountOptions, id: \.1) { label, val in
                            Text(label).tag(val)
                        }
                    }
                    HStack {
                        Text("最低回購收益率")
                        Spacer()
                        Text("\(String(format: "%.1f%%", filters.minBuybackYieldPct))").monospacedDigit().foregroundStyle(.secondary)
                    }
                    Slider(value: $filters.minBuybackYieldPct, in: 0...10, step: 0.5)

                    HStack {
                        Text("最低股東總回報（股息+回購）")
                        Spacer()
                        Text("\(String(format: "%.1f%%", filters.minShareholderYieldPct))").monospacedDigit().foregroundStyle(.secondary)
                    }
                    Slider(value: $filters.minShareholderYieldPct, in: 0...15, step: 0.5)

                    HStack {
                        Text("最低註銷純度")
                        Spacer()
                        Text("\(Int(filters.minCancelPurityPct))%").monospacedDigit().foregroundStyle(.secondary)
                    }
                    Slider(value: $filters.minCancelPurityPct, in: 0...100, step: 10)
                }

                Section("估值與均價折讓") {
                    Picker("現價較 90 日均價", selection: $filters.maxPriceVsVwap90dPct) {
                        Text("不限").tag(Double?.none)
                        Text("低於均價 (≤ 0%)").tag(Double?.some(0.0))
                        Text("折讓 ≥ 5% (≤ -5%)").tag(Double?.some(-5.0))
                        Text("折讓 ≥ 10% (≤ -10%)").tag(Double?.some(-10.0))
                    }
                    Picker("PE (TTM) 上限", selection: $filters.maxPeTtm) {
                        Text("不限").tag(Double?.none)
                        Text("≤ 8x").tag(Double?.some(8.0))
                        Text("≤ 12x").tag(Double?.some(12.0))
                        Text("≤ 18x").tag(Double?.some(18.0))
                        Text("≤ 25x").tag(Double?.some(25.0))
                    }
                    Picker("PB 上限", selection: $filters.maxPb) {
                        Text("不限").tag(Double?.none)
                        Text("破淨 ≤ 1.0x").tag(Double?.some(1.0))
                        Text("≤ 1.5x").tag(Double?.some(1.5))
                        Text("≤ 2.5x").tag(Double?.some(2.5))
                    }
                    HStack {
                        Text("最低 ROE")
                        Spacer()
                        Text("\(Int(filters.minRoePct))%").monospacedDigit().foregroundStyle(.secondary)
                    }
                    Slider(value: $filters.minRoePct, in: 0...30, step: 2)
                }

                Section("安全墊與自選") {
                    Toggle("僅限自由現金流 FCF > 0", isOn: $filters.requirePositiveFcf)
                    Toggle("僅限淨現金 > 0", isOn: $filters.requireNetCash)
                    Toggle("僅限自選觀察股", isOn: $filters.watchlistOnly)
                    Toggle("僅限 10% 授權高消耗預警 (≥8%)", isOn: $filters.mandateAlertOnly)
                }

                Section {
                    Button("全部重設", role: .destructive) {
                        filters = ScreenerFilters()
                    }
                }
            }
            .navigationTitle("進階篩選")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("套用") { dismiss() }
                }
            }
        }
    }
}
