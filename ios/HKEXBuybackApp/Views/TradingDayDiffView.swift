import SwiftUI

private enum DiffRangeMode: String, CaseIterable, Identifiable {
    case tVsT1 = "T vs T-1"
    case d5 = "5日"
    case d20 = "20日"
    case custom = "自選日期"

    var id: String { rawValue }
    var requiresPro: Bool { self != .tVsT1 }
}

private enum DiffSegment: String, CaseIterable, Identifiable {
    case joined = "新加入／重啟"
    case paused = "當日暫停"
    case streakPaused = "斷纜預警"
    case continuing = "持續加減碼"

    var id: String { rawValue }
}

struct TradingDayDiffView: View {
    @EnvironmentObject private var db: ProDatabaseService
    @EnvironmentObject private var subscription: SubscriptionManager

    var onOpenProTab: () -> Void
    var onOpenCompany: (String) -> Void

    @State private var mode: DiffRangeMode = .tVsT1
    @State private var segment: DiffSegment = .joined
    @State private var customDateA: Date = Date()
    @State private var customDateB: Date = Calendar.current.date(byAdding: .day, value: -7, to: Date()) ?? Date()
    @State private var customBundle: TradingDayDiffBundle?
    @State private var customRunning: Bool = false
    @State private var customMessage: String?

    private static let isoFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = TimeZone(identifier: "Asia/Hong_Kong")
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private var activeBundle: TradingDayDiffBundle? {
        switch mode {
        case .tVsT1: return db.diffLatest?.tVsT1
        case .d5: return db.diffLatest?.fiveDVsPrev5D
        case .d20: return db.diffLatest?.twentyDVsPrev20D
        case .custom: return customBundle
        }
    }

    private func freePreviewLimit(_ count: Int) -> Int {
        subscription.isPro ? count : min(3, count)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    Picker("對比區間", selection: $mode) {
                        ForEach(DiffRangeMode.allCases) { m in
                            Text(m.rawValue).tag(m)
                        }
                    }
                    .pickerStyle(.segmented)

                    if mode == .custom {
                        customDatePanel
                    }

                    if mode.requiresPro && !subscription.isPro {
                        ProLockBannerCard(
                            title: "解鎖 \(mode.rawValue) 跨期異動與 2024–2026 自選對比",
                            subtitle: "免費版僅顯示最新 T vs T-1 前 3 隻預覽。升級 Pro 即享完整 5日／20日／歷史任意交易日對比及斷纜預警雷達。"
                        ) {
                            onOpenProTab()
                        }
                    } else if let bundle = activeBundle {
                        bundleSummaryBar(bundle: bundle)
                        segmentPicker(bundle: bundle)
                        segmentList(bundle: bundle)
                    } else if mode == .custom {
                        ProEmptyStateCard(
                            systemImage: "calendar.badge.clock",
                            title: "選擇兩個歷史交易日對比",
                            message: customMessage ?? "按下方「執行跨日對比」，即時從 2024–2026 雲端帳本運算新增、暫停、斷纜與加減碼變化。"
                        )
                    } else if db.isLoading {
                        ProgressView("載入異動數據中…")
                            .padding(.vertical, 40)
                    } else {
                        ProEmptyStateCard(
                            systemImage: "arrow.left.arrow.right.circle",
                            title: "暫無異動數據",
                            message: "請確認雲端資料庫已同步。"
                        ) {
                            Task { await db.syncFromCloud(forceRefresh: true) }
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("異動對比")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                seedDefaultCustomDates()
            }
        }
    }

    private var customDatePanel: some View {
        let minDate = Self.isoFormatter.date(from: "2024-01-02") ?? Date(timeIntervalSince1970: 1704153600)
        return VStack(spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("日期 A（目標日）").font(.caption).foregroundStyle(.secondary)
                    DatePicker("", selection: $customDateA, in: minDate...Date(), displayedComponents: .date)
                        .labelsHidden()
                        .environment(\.locale, Locale(identifier: "zh_Hant_HK"))
                }
                Spacer()
                Image(systemName: "arrow.left.arrow.right")
                    .foregroundStyle(.secondary)
                Spacer()
                VStack(alignment: .trailing, spacing: 4) {
                    Text("日期 B（對照日）").font(.caption).foregroundStyle(.secondary)
                    DatePicker("", selection: $customDateB, in: minDate...Date(), displayedComponents: .date)
                        .labelsHidden()
                        .environment(\.locale, Locale(identifier: "zh_Hant_HK"))
                }
            }

            Button {
                Task { await runCustomDiff() }
            } label: {
                HStack {
                    if customRunning {
                        ProgressView().tint(.white)
                    } else {
                        Image(systemName: "magnifyingglass")
                    }
                    Text(customRunning ? "下載帳本並運算中…" : "執行跨日對比（2024–2026）")
                        .fontWeight(.semibold)
                }
                .font(.subheadline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent)
            .disabled(customRunning || !subscription.isPro)

            if let msg = customMessage {
                Text(msg)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func bundleSummaryBar(bundle: TradingDayDiffBundle) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(bundle.label.isEmpty ? mode.rawValue : bundle.label)
                .font(.subheadline.weight(.bold))
            HStack(spacing: 12) {
                Text("期間 A：\(bundle.periodA.first ?? "—")\(bundle.periodA.count > 1 ? " 等\(bundle.periodA.count)日" : "")")
                Text("期間 B：\(bundle.periodB.first ?? "—")\(bundle.periodB.count > 1 ? " 等\(bundle.periodB.count)日" : "")")
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func segmentPicker(bundle: TradingDayDiffBundle) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(DiffSegment.allCases) { seg in
                    let count = countFor(seg, in: bundle)
                    let active = seg == segment
                    Button {
                        segment = seg
                    } label: {
                        HStack(spacing: 5) {
                            Text(seg.rawValue)
                            Text("\(count)")
                                .font(.caption2.weight(.bold).monospacedDigit())
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(active ? Color.white.opacity(0.25) : Color.secondary.opacity(0.15))
                                .clipShape(Capsule())
                        }
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(active ? Color("AccentColor") : Color(.secondarySystemGroupedBackground))
                        .foregroundColor(active ? .white : .primary)
                        .clipShape(Capsule())
                    }
                }
            }
        }
    }

    private func countFor(_ seg: DiffSegment, in bundle: TradingDayDiffBundle) -> Int {
        switch seg {
        case .joined: return bundle.newlyJoined.count
        case .paused: return bundle.paused.count
        case .streakPaused: return bundle.streakPaused.count
        case .continuing: return bundle.continuing.count
        }
    }

    @ViewBuilder
    private func segmentList(bundle: TradingDayDiffBundle) -> some View {
        switch segment {
        case .joined:
            let items = bundle.newlyJoined
            if items.isEmpty {
                emptySegment("此區間沒有新加入或重啟回購公司。")
            } else {
                ForEach(Array(items.prefix(freePreviewLimit(items.count)))) { item in
                    joinedCard(item)
                }
                maybeLockFooter(total: items.count)
            }

        case .paused:
            let items = bundle.paused
            if items.isEmpty {
                emptySegment("此區間沒有當日暫停回購公司。")
            } else {
                ForEach(Array(items.prefix(freePreviewLimit(items.count)))) { item in
                    pausedCard(item, isStreakAlert: false)
                }
                maybeLockFooter(total: items.count)
            }

        case .streakPaused:
            let items = bundle.streakPaused
            if items.isEmpty {
                emptySegment("目前未偵測到連續回購後突然斷纜 3 日的公司。")
            } else {
                ForEach(Array(items.prefix(freePreviewLimit(items.count)))) { item in
                    pausedCard(item, isStreakAlert: true)
                }
                maybeLockFooter(total: items.count)
            }

        case .continuing:
            let items = bundle.continuing
            if items.isEmpty {
                emptySegment("此區間沒有持續回購公司。")
            } else {
                ForEach(Array(items.prefix(freePreviewLimit(items.count)))) { item in
                    continuingCard(item)
                }
                maybeLockFooter(total: items.count)
            }
        }
    }

    @ViewBuilder
    private func maybeLockFooter(total: Int) -> some View {
        if !subscription.isPro && total > 3 {
            ProLockBannerCard(
                title: "尚有 \(total - 3) 隻異動公司已鎖定",
                subtitle: "免費版僅預覽前 3 隻。升級港股回購 Pro 解鎖全部異動訊號與斷纜雷達。"
            ) {
                onOpenProTab()
            }
        }
    }

    private func emptySegment(_ text: String) -> some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .padding(.vertical, 32)
            .frame(maxWidth: .infinity)
            .background(Color(.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func joinedCard(_ item: DiffJoinedItem) -> some View {
        Button { onOpenCompany(item.code) } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    ProPillBadge(
                        text: item.subType == "first_time" ? "首次破冰" : "強勢重啟",
                        color: item.subType == "first_time" ? .green : Color("AccentColor")
                    )
                    Text(item.code).font(.caption.weight(.bold).monospacedDigit()).foregroundColor(Color("AccentColor"))
                    Text(item.nameZh).font(.subheadline.weight(.bold)).foregroundStyle(.primary).lineLimit(1)
                    Spacer()
                    Text(ProFormatter.hkdCurrencyCompact(item.amountHkd))
                        .font(.subheadline.weight(.bold).monospacedDigit())
                        .foregroundStyle(.primary)
                }
                HStack(spacing: 12) {
                    Text("股數 \(BuybackFormatter.formatInt(item.shares))")
                    Text("均價 \(item.vwapHkd.map { "HK$" + BuybackFormatter.formatPrice($0) } ?? "—")")
                    if let d = item.daysSincePrev {
                        Text("相隔 \(d) 日")
                    }
                    if let p = item.cancelPurityPct {
                        Text("註銷 \(String(format: "%.0f%%", p))")
                            .foregroundColor(p >= 80 ? .green : .orange)
                    }
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            }
            .padding(12)
            .background(Color(.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func pausedCard(_ item: DiffPausedItem, isStreakAlert: Bool) -> some View {
        Button { onOpenCompany(item.code) } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    ProPillBadge(
                        text: isStreakAlert ? "斷纜預警" : "當日暫停",
                        color: isStreakAlert ? .red : .orange
                    )
                    Text(item.code).font(.caption.weight(.bold).monospacedDigit()).foregroundColor(Color("AccentColor"))
                    Text(item.nameZh).font(.subheadline.weight(.bold)).foregroundStyle(.primary).lineLimit(1)
                    Spacer()
                    Text("前次 \(ProFormatter.hkdCurrencyCompact(item.prevAmountHkd))")
                        .font(.caption.weight(.bold).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 12) {
                    if let last = item.lastBuybackDate {
                        Text("最後出手 \(last)")
                    }
                    if let s = item.prevStreak, s > 0 {
                        Text("過往活躍 \(s) 日")
                            .foregroundColor(isStreakAlert ? .red : .orange)
                    }
                    if let m = item.mandatePct {
                        Text("已用額度 \(ProFormatter.decimalPctFromFraction(m))")
                    }
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            }
            .padding(12)
            .background(Color(.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func continuingCard(_ item: DiffContinuingItem) -> some View {
        let deltaColor = signedColor(item.deltaAmountPct)
        return Button { onOpenCompany(item.code) } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    ProPillBadge(text: item.streakDays.map { "連買 \($0) 日" } ?? "持續回購", color: Color("AccentColor"))
                    Text(item.code).font(.caption.weight(.bold).monospacedDigit()).foregroundColor(Color("AccentColor"))
                    Text(item.nameZh).font(.subheadline.weight(.bold)).foregroundStyle(.primary).lineLimit(1)
                    Spacer()
                    Text(ProFormatter.pct(item.deltaAmountPct, decimals: 1, signed: true))
                        .font(.caption.weight(.bold).monospacedDigit())
                        .foregroundColor(deltaColor)
                }
                HStack(spacing: 10) {
                    Text("A: \(ProFormatter.hkdCurrencyCompact(item.amountAHkd))")
                    Text("B: \(ProFormatter.hkdCurrencyCompact(item.amountBHkd))")
                    if let va = item.vwapAHkd {
                        Text("均價 $\(BuybackFormatter.formatPrice(va))")
                    }
                    if let dv = item.deltaVwapPct {
                        Text("均價 \(ProFormatter.pct(dv, decimals: 1, signed: true))")
                            .foregroundColor(signedColor(dv))
                    }
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            }
            .padding(12)
            .background(Color(.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func seedDefaultCustomDates() {
        guard let dates = db.manifest?.tradingDates, dates.count >= 2 else { return }
        if let dA = Self.isoFormatter.date(from: dates[dates.count - 1]) {
            customDateA = dA
        }
        let bIdx = max(0, dates.count - 6)
        if let dB = Self.isoFormatter.date(from: dates[bIdx]) {
            customDateB = dB
        }
    }

    private func nearestTradingDate(to target: Date) -> String {
        let iso = Self.isoFormatter.string(from: target)
        guard let dates = db.manifest?.tradingDates, !dates.isEmpty else { return iso }
        if dates.contains(iso) { return iso }
        return dates.last(where: { $0 <= iso }) ?? dates.first ?? iso
    }

    private func runCustomDiff() async {
        customRunning = true
        customMessage = nil
        let dateA = nearestTradingDate(to: customDateA)
        let dateB = nearestTradingDate(to: customDateB)
        if let bundle = await db.computeCustomDiff(dateA: dateA, dateB: dateB) {
            customBundle = bundle
            customMessage = "已自動對齊港交所實際交易日：\(dateA) vs \(dateB)"
        } else {
            customMessage = "未能讀取該年度帳本，請稍後重試。"
        }
        customRunning = false
    }
}
