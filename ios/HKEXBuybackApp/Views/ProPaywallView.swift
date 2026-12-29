import SwiftUI
import StoreKit

struct ProPaywallView: View {
    @EnvironmentObject private var db: ProDatabaseService
    @EnvironmentObject private var subscription: SubscriptionManager
    @EnvironmentObject private var dailyVM: BuybackViewModel
    @ObservedObject private var refreshManager = BackgroundRefreshManager.shared

    var onOpenCompany: (String) -> Void

    @State private var showingDailyReportSheet = false
    @State private var showingQA = false
    @State private var showOfferCode = false
    @State private var shareFileItem: ShareFileItem?
    @State private var exportError: String?

    private static let privacyURL = URL(string: "https://gemcodex.github.io/hkex-buyback-excel/privacy.html")!
    private static let termsURL = URL(string: "https://gemcodex.github.io/hkex-buyback-excel/terms.html")!
    private static let supportURL = URL(string: "https://gemcodex.github.io/hkex-buyback-excel/support.html")!

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    heroSubscriptionCard
                    #if DEBUG
                    demoPreviewCard
                    #endif
                    comparisonTableCard
                    watchlistSectionCard
                    syncControlCard
                    dailyExcelExportCard
                    legalDisclosureCard
                }
                .padding(.horizontal, 14)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("報表與 Pro")
            .navigationBarTitleDisplayMode(.inline)
            .offerCodeRedemption(isPresented: $showOfferCode)
            .task {
                await refreshManager.refreshAuthorizationStatus()
            }
            .sheet(isPresented: $showingDailyReportSheet) {
                DailyHKEXReportSheet()
            }
            .sheet(isPresented: $showingQA) {
                if let report = dailyVM.report {
                    QASummarySheet(report: report)
                }
            }
            .sheet(item: $shareFileItem) { item in
                ActivityShareSheet(activityItems: [item.url])
            }
            .alert("匯出失敗", isPresented: Binding(
                get: { exportError != nil },
                set: { if !$0 { exportError = nil } }
            )) {
                Button("確定", role: .cancel) {}
            } message: {
                Text(exportError ?? "")
            }
        }
    }

    private var heroSubscriptionCard: some View {
        let selectedID = subscription.selectedProductID
        let isSelectedActive = subscription.hasActiveEntitlement && subscription.activeProductID == selectedID

        return VStack(spacing: 12) {
            HStack {
                ZStack {
                    Circle()
                        .fill(Color.white.opacity(0.2))
                        .frame(width: 48, height: 48)
                    Image(systemName: "crown.fill")
                        .font(.title2)
                        .foregroundColor(.yellow)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("港股回購 Pro")
                        .font(.title3.weight(.bold))
                        .foregroundColor(.white)
                    Text("\(subscription.priceDisplay(for: selectedID))／\(subscription.periodLabel(for: selectedID)) · \(subscription.introOfferText(for: selectedID))（合資格新訂戶）")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.white.opacity(0.9))
                }
                Spacer()
                if subscription.isPro {
                    #if DEBUG
                    Text(subscription.hasActiveEntitlement ? (subscription.activePlanLabel ?? "已訂閱") : "預覽中")
                        .font(.caption2.weight(.bold))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Color.green)
                        .foregroundColor(.white)
                        .clipShape(Capsule())
                    #else
                    Text(subscription.activePlanLabel ?? "已訂閱")
                        .font(.caption2.weight(.bold))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Color.green)
                        .foregroundColor(.white)
                        .clipShape(Capsule())
                    #endif
                }
            }

            Text("以一杯奶茶一半的月費，解鎖 2024–2026 完整回購異動雷達、四大策略篩選器、全港股三年三表估值及自選股監察。")
                .font(.footnote)
                .foregroundColor(.white.opacity(0.92))
                .frame(maxWidth: .infinity, alignment: .leading)

            // Monthly vs Annual Plan Selector
            HStack(spacing: 10) {
                planOptionCard(
                    productID: SubscriptionManager.yearlyProductID,
                    title: "年費方案",
                    priceText: subscription.priceDisplay(for: SubscriptionManager.yearlyProductID),
                    periodText: "/年",
                    footnote: "折合每月 \(yearlyMonthlyEquivalent) · 省 \(SubscriptionManager.annualSavingsPercent)%",
                    badgeText: "省 \(SubscriptionManager.annualSavingsPercent)%"
                )
                planOptionCard(
                    productID: SubscriptionManager.monthlyProductID,
                    title: "月費方案",
                    priceText: subscription.priceDisplay(for: SubscriptionManager.monthlyProductID),
                    periodText: "/月",
                    footnote: "彈性按月 · 合資格 7 日試用",
                    badgeText: nil
                )
            }

            Button {
                Task { await subscription.purchase(productID: selectedID) }
            } label: {
                HStack(spacing: 6) {
                    if subscription.isPurchasing {
                        ProgressView().tint(Color("AccentColor"))
                    } else {
                        Image(systemName: isSelectedActive ? "checkmark.seal.fill" : "sparkles")
                    }
                    Text(ctaButtonTitle(selectedID: selectedID, isSelectedActive: isSelectedActive))
                        .fontWeight(.bold)
                }
                .font(.subheadline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 13)
                .background(Color.white)
                .foregroundColor(Color("AccentColor"))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .disabled(subscription.isPurchasing || isSelectedActive)

            HStack(spacing: 14) {
                Button("恢復購買") {
                    Task { await subscription.restorePurchases() }
                }
                .font(.caption.weight(.semibold))
                .foregroundColor(.white.opacity(0.92))

                Button("管理訂閱") {
                    Task { await subscription.openManageSubscriptions() }
                }
                .font(.caption.weight(.semibold))
                .foregroundColor(.white.opacity(0.92))

                Button("兌換優惠碼") {
                    showOfferCode = true
                }
                .font(.caption.weight(.semibold))
                .foregroundColor(.white.opacity(0.92))
            }

            Text("合資格新訂戶享首 7 日免費試用，其後自動續訂；實際費用以 App Store 地區商店顯示為準，可隨時於「帳戶設定」取消。")
                .font(.caption2)
                .foregroundColor(.white.opacity(0.82))
                .multilineTextAlignment(.center)

            if let msg = subscription.statusMessage {
                Text(msg)
                    .font(.caption2)
                    .foregroundColor(.white.opacity(0.95))
                    .multilineTextAlignment(.center)
            }
            if let err = subscription.errorMessage {
                Text(err)
                    .font(.caption2)
                    .foregroundColor(.yellow)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(16)
        .background(
            LinearGradient(
                colors: [Color("AccentColor"), Color(red: 0.08, green: 0.22, blue: 0.36)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        )
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func planOptionCard(
        productID: String,
        title: String,
        priceText: String,
        periodText: String,
        footnote: String,
        badgeText: String?
    ) -> some View {
        let selected = subscription.selectedProductID == productID
        let active = subscription.hasActiveEntitlement && subscription.activeProductID == productID

        return Button {
            subscription.selectedProductID = productID
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Text(title)
                        .font(.caption.weight(.bold))
                        .foregroundColor(.white)
                    Spacer(minLength: 2)
                    if active {
                        Text("使用中")
                            .font(.system(size: 9, weight: .bold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.green)
                            .foregroundColor(.white)
                            .clipShape(Capsule())
                    } else if let badgeText {
                        Text(badgeText)
                            .font(.system(size: 9, weight: .bold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color(red: 0.94, green: 0.74, blue: 0.24))
                            .foregroundColor(Color(red: 0.14, green: 0.09, blue: 0.0))
                            .clipShape(Capsule())
                    }
                }
                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    Text(priceText)
                        .font(.headline.weight(.bold).monospacedDigit())
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Text(periodText)
                        .font(.caption2)
                        .foregroundColor(.white.opacity(0.85))
                }
                Text(footnote)
                    .font(.system(size: 10))
                    .foregroundColor(.white.opacity(0.85))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? Color.white.opacity(0.22) : Color.white.opacity(0.08))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(
                        selected ? Color(red: 0.96, green: 0.80, blue: 0.34) : Color.white.opacity(0.24),
                        lineWidth: selected ? 2 : 1
                    )
            )
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var yearlyMonthlyEquivalent: String {
        if let yearly = subscription.yearlyProduct {
            let perMonth = yearly.price / Decimal(12)
            return yearly.priceFormatStyle.format(perMonth)
        }
        return "HK$14.00"
    }

    private func ctaButtonTitle(selectedID: String, isSelectedActive: Bool) -> String {
        if isSelectedActive {
            return "港股回購 Pro 已啟用"
        }
        let price = subscription.priceDisplay(for: selectedID)
        let period = subscription.periodLabel(for: selectedID)
        if subscription.hasActiveEntitlement {
            return "切換至 \(price)/\(period)"
        }
        return "合資格新訂戶免費試用 7 日，其後 \(price)/\(period)"
    }

    #if DEBUG
    private var demoPreviewCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: $subscription.demoProEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("預覽 Pro 模式（DEBUG／Simulator 測試用）")
                        .font(.subheadline.weight(.semibold))
                    Text("僅於 DEBUG 建置顯示，無需登入 App Store 即可切換免費版與 Pro 權限。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .tint(.orange)
        }
        .padding(13)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
    #endif

    private var comparisonTableCard: some View {
        let rows: [(String, String, String)] = [
            ("總覽與今日回購榜", "完整開放", "完整開放"),
            ("官方日報＋6 分頁 Excel", "完整開放", "完整開放"),
            ("異動對比 T vs T-1", "前 3 隻預覽", "完整無限制"),
            ("5日／20日／自選日期對比", "鎖定", "2024–2026 任意日"),
            ("四大策略篩選器＋12 項濾鏡", "前 15 筆搜尋", "完整策略與排序"),
            ("三年三表與 2024–2026 明細", "僅 00700 / 00005", "全市場回購股份"),
            ("自選股雷達與即時估值", "最多檢視基礎", "即時疊加無限追蹤")
        ]

        return VStack(alignment: .leading, spacing: 8) {
            ProSectionHeader(title: "免費版 vs Pro（\(subscription.priceDisplay(for: SubscriptionManager.monthlyProductID))/月起）")
            HStack {
                Text("功能").font(.caption2.weight(.bold)).frame(maxWidth: .infinity, alignment: .leading)
                Text("免費").font(.caption2.weight(.bold)).foregroundStyle(.secondary).frame(width: 82, alignment: .center)
                Text("Pro").font(.caption2.weight(.bold)).foregroundColor(.orange).frame(width: 96, alignment: .center)
            }
            Divider()
            ForEach(rows, id: \.0) { feat, freeTxt, proTxt in
                HStack {
                    Text(feat).font(.caption).frame(maxWidth: .infinity, alignment: .leading)
                    Text(freeTxt).font(.caption2).foregroundStyle(.secondary).frame(width: 82, alignment: .center)
                    Text(proTxt).font(.caption2.weight(.semibold)).foregroundColor(.green).frame(width: 96, alignment: .center)
                }
                .padding(.vertical, 2)
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var legalDisclosureCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            ProSectionHeader(title: "自動續訂條款與免責聲明", subtitle: "Auto-Renewable Subscription & Legal")

            VStack(alignment: .leading, spacing: 4) {
                Text("• 港股回購 Pro 提供月費（\(subscription.priceDisplay(for: SubscriptionManager.monthlyProductID))/月）及年費（\(subscription.priceDisplay(for: SubscriptionManager.yearlyProductID))/年，慳 \(SubscriptionManager.annualSavingsPercent)%；年費折合每月 \(yearlyMonthlyEquivalent)，實際費用以 App Store 顯示為準）自動續訂方案，合資格新訂戶享首 7 日免費試用。")
                Text("• 各國家／地區 App Store 之定價與幣別可能有所不同；付款將於確認購買時從你的 Apple ID 帳戶扣除，免費試用期結束後自動轉為付費方案並扣費。")
                Text("• 除非於目前訂閱期結束前至少 24 小時取消，否則訂閱將會自動續期。")
                Text("• 帳戶將於目前訂閱期結束前 24 小時內按所選方案價格扣除續期費用。")
                Text("• 你可隨時前往 App Store「帳戶設定」管理或取消訂閱。若你於免費試用期間購買訂閱，任何未使用的免費試用期將自動失效。")
            }
            .font(.caption2)
            .foregroundStyle(.secondary)

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                Text("非投資建議免責聲明")
                    .font(.caption.weight(.bold))
                Text("本應用程式整合港交所披露易（HKEXnews）公開回購紀錄及公開財務資料，僅供資料整理、學術研究及參考用途，不構成任何證券買賣建議、要約、招攬或投資意見。歷史數據及自動化計算或存在延遲或誤差，使用者須自行核實官方原文並承擔一切投資風險。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Divider()

            HStack(spacing: 12) {
                Link("私隱政策", destination: Self.privacyURL)
                Text("·").foregroundStyle(.secondary)
                Link("使用條款 (EULA)", destination: Self.termsURL)
                Text("·").foregroundStyle(.secondary)
                Link("技術支援", destination: Self.supportURL)
            }
            .font(.caption.weight(.semibold))
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var watchlistSectionCard: some View {
        let watched = db.watchedCompanies
        return VStack(alignment: .leading, spacing: 10) {
            ProSectionHeader(
                title: "自選觀察名單",
                subtitle: "已追蹤 \(db.watchlist.count) 隻（本機保存，自動刷新即時價）"
            )

            if watched.isEmpty {
                Text("暫未加入自選股，可在「篩選搜尋」或「三年三表」點擊星號追蹤。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 6)
            } else {
                ForEach(watched) { comp in
                    HStack {
                        Button { onOpenCompany(comp.code) } label: {
                            HStack(spacing: 8) {
                                AlphaScoreRing(score: comp.alphaScore, size: 34)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("\(comp.code) \(comp.nameZh)")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text("股東回報 \(ProFormatter.pct(comp.shareholderYieldPct, decimals: 1)) · 連買 \(comp.streakDays) 日")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        Spacer()
                        Button {
                            db.toggleWatchlist(code: comp.code)
                        } label: {
                            Image(systemName: "star.slash")
                                .foregroundColor(.orange)
                        }
                    }
                    Divider()
                }
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var syncControlCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            ProSectionHeader(title: "雲端自動同步狀態", subtitle: "每日自動檢測港交所最新報告與估值")
            infoRow("雲端數據版本時間", db.manifest?.updatedAtHkt.isEmpty == false ? (db.manifest?.updatedAtHkt ?? "—") : "尚未取得")
            infoRow("本機同步時間", db.lastSyncDisplay)
            infoRow("背景刷新最近執行", refreshManager.lastBackgroundSyncDisplay)
            infoRow("最新交易日", db.manifest?.latestTradingDate ?? "—")
            infoRow("涵蓋公司 / 交易日數", "\(db.manifest?.companyCount ?? db.companies.count) 隻 / \(db.manifest?.totalTradingDays ?? db.manifest?.tradingDates.count ?? 0) 日")

            Divider()

            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("每日新交易日與自選股通知")
                        .font(.caption.weight(.semibold))
                    Text("權限狀態：\(refreshManager.authorizationStatusLabel)（本機背景刷新推送，無追蹤）")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if refreshManager.isNotificationAuthorized {
                    Toggle("", isOn: Binding(
                        get: { refreshManager.notificationsEnabled },
                        set: { newValue in
                            Task { await refreshManager.setNotificationsEnabled(newValue) }
                        }
                    ))
                    .labelsHidden()
                } else {
                    Button("開啟通知") {
                        Task { _ = await refreshManager.requestNotificationPermission() }
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            HStack(spacing: 8) {
                Button {
                    Task { await db.syncFromCloud(forceRefresh: true) }
                } label: {
                    Label("立即同步", systemImage: "arrow.clockwise")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(db.isLoading)

                Button(role: .destructive) {
                    Task { await db.clearCacheAndReload() }
                } label: {
                    Text("清除快取")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(db.isLoading)
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var dailyExcelExportCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            ProSectionHeader(
                title: "港交所官方日報與 6 分頁 Excel",
                subtitle: "直接由 iPhone 連線港交所解析官方 SRRPT*.xls（零後端）"
            )

            if let report = dailyVM.report {
                infoRow("已載入登載日 / 交易日", "\(report.publishDate) / \(report.targetTradingDate)")
                infoRow("紀錄筆數 / QA 狀態", "\(report.targetRecords.count) 筆 · \(report.qa.hasAnyNotice ? "有提示項目" : "全部通過")")
            }

            HStack(spacing: 8) {
                Button {
                    showingDailyReportSheet = true
                } label: {
                    Label("開啟日報瀏覽", systemImage: "doc.text")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                if dailyVM.report != nil {
                    Button("QA 核對") {
                        showingQA = true
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                }
            }

            if let report = dailyVM.report {
                HStack(spacing: 8) {
                    Button {
                        do {
                            let url = try XLSXExporter.exportToTemporaryFile(report: report)
                            shareFileItem = ShareFileItem(url: url)
                        } catch {
                            exportError = error.localizedDescription
                        }
                    } label: {
                        Label("匯出中文 Excel（6 分頁）", systemImage: "square.and.arrow.up")
                            .font(.subheadline.weight(.bold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(.borderedProminent)

                    Button {
                        do {
                            let url = try XLSXExporter.exportRawXLSToTemporaryFile(report: report)
                            shareFileItem = ShareFileItem(url: url)
                        } catch {
                            exportError = error.localizedDescription
                        }
                    } label: {
                        Text("官方原檔")
                            .font(.caption.weight(.semibold))
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(.bordered)
                }
            } else {
                Button {
                    Task { await dailyVM.initialLoad() }
                } label: {
                    HStack {
                        if dailyVM.isLoading { ProgressView().tint(.white) }
                        Text(dailyVM.isLoading ? "連線港交所下載並分析中…" : "載入最新官方日報並準備匯出")
                            .font(.subheadline.weight(.semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent)
                .disabled(dailyVM.isLoading)
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func infoRow(_ key: String, _ value: String) -> some View {
        HStack {
            Text(key)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.caption.weight(.semibold).monospacedDigit())
        }
    }
}

// MARK: - Preserved Direct HKEX Daily Report Sheet

private struct DailyHKEXReportSheet: View {
    @EnvironmentObject private var vm: BuybackViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var selectedRecord: BuybackRecord?
    @State private var showingQA = false
    @State private var showingDatePicker = false
    @State private var shareFileItem: ShareFileItem?
    @State private var exportError: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    if let report = vm.report {
                        Text("登載日 \(report.publishDate) · 交易日 \(report.targetTradingDate) · \(report.targetRecords.count) 筆")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        if !vm.availableDates.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(vm.availableDates, id: \.self) { dateStr in
                                        let isSelected = dateStr == vm.selectedDateISO
                                        Button {
                                            if !isSelected {
                                                Task { await vm.loadReport(publishDate: dateStr) }
                                            }
                                        } label: {
                                            Text(String(dateStr.dropFirst(5)))
                                                .font(.caption.weight(.semibold).monospacedDigit())
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 6)
                                                .background(isSelected ? Color("AccentColor") : Color(.secondarySystemGroupedBackground))
                                                .foregroundColor(isSelected ? .white : .primary)
                                                .clipShape(RoundedRectangle(cornerRadius: 8))
                                        }
                                    }
                                }
                            }
                        }

                        Picker("排序", selection: $vm.selectedTab) {
                            ForEach(BuybackSortTab.allCases) { tab in
                                Text(tab.rawValue).tag(tab)
                            }
                        }
                        .pickerStyle(.segmented)

                        LazyVStack(spacing: 8) {
                            ForEach(vm.filteredRecords) { record in
                                BuybackRowView(
                                    record: record,
                                    quote: vm.liveQuotes[record.code],
                                    buybackMcapRatio: vm.buybackMcapRatio(for: record)
                                )
                                .onTapGesture {
                                    selectedRecord = record
                                }
                            }
                        }
                    } else if vm.isLoading {
                        ProgressView("正在下載港交所官方 Excel…")
                            .padding(.vertical, 48)
                    } else {
                        ProEmptyStateCard(
                            systemImage: "exclamationmark.triangle",
                            title: "未載入官方報告",
                            message: vm.errorMessage ?? "點擊下方按鈕載入最新報告。",
                            buttonTitle: "重新載入"
                        ) {
                            Task { await vm.initialLoad() }
                        }
                    }
                }
                .padding(14)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("官方日報明細")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("自選日") { showingDatePicker = true }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if let report = vm.report {
                    HStack(spacing: 8) {
                        Button {
                            do {
                                let url = try XLSXExporter.exportToTemporaryFile(report: report)
                                shareFileItem = ShareFileItem(url: url)
                            } catch {
                                exportError = error.localizedDescription
                            }
                        } label: {
                            Label("匯出中文 Excel（6 分頁）", systemImage: "square.and.arrow.up")
                                .font(.subheadline.weight(.bold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                        }
                        .buttonStyle(.borderedProminent)

                        Button("QA") { showingQA = true }
                            .buttonStyle(.bordered)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial)
                }
            }
            .sheet(item: $selectedRecord) { rec in
                BuybackDetailSheet(
                    record: rec,
                    quote: vm.liveQuotes[rec.code],
                    buybackMcapRatio: vm.buybackMcapRatio(for: rec)
                )
            }
            .sheet(isPresented: $showingQA) {
                if let report = vm.report { QASummarySheet(report: report) }
            }
            .sheet(item: $shareFileItem) { item in
                ActivityShareSheet(activityItems: [item.url])
            }
            .sheet(isPresented: $showingDatePicker) {
                NavigationStack {
                    DatePicker(
                        "選擇登載日",
                        selection: $vm.pickerDate,
                        in: ...Date(),
                        displayedComponents: .date
                    )
                    .datePickerStyle(.graphical)
                    .environment(\.locale, Locale(identifier: "zh_Hant_HK"))
                    .padding()
                    .navigationTitle("選擇登載日")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { showingDatePicker = false }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("查詢") {
                                showingDatePicker = false
                                Task { await vm.loadSelectedPickerDate() }
                            }
                        }
                    }
                }
            }
            .alert("匯出失敗", isPresented: Binding(
                get: { exportError != nil },
                set: { if !$0 { exportError = nil } }
            )) {
                Button("確定", role: .cancel) {}
            } message: {
                Text(exportError ?? "")
            }
            .task {
                if vm.report == nil {
                    await vm.initialLoad()
                }
            }
        }
    }
}
