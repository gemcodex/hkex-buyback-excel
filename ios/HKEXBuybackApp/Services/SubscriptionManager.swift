import Combine
import Foundation
import StoreKit
import UIKit

/// StoreKit 2 auto-renewable subscription manager for 港股回購 Pro (HK$18.00 / 月 or HK$168.00 / 年, 7-day free trial).
@MainActor
final class SubscriptionManager: ObservableObject {
    static let monthlyProductID = "hk.buyback.pro.monthly.18"
    static let yearlyProductID = "hk.buyback.pro.yearly.168"
    static let productID = monthlyProductID
    static let allProductIDs: [String] = [monthlyProductID, yearlyProductID]
    static let annualSavingsPercent: Int = 22

    #if DEBUG
    private static let demoModeKey = "hkex.pro.demoProEnabled"
    #endif

    @Published private(set) var products: [Product] = []
    @Published var selectedProductID: String = SubscriptionManager.yearlyProductID
    @Published private(set) var activeProductID: String?
    @Published private(set) var hasActiveEntitlement: Bool = false

    #if DEBUG
    @Published var demoProEnabled: Bool {
        didSet {
            UserDefaults.standard.set(demoProEnabled, forKey: Self.demoModeKey)
        }
    }
    #endif

    @Published private(set) var isLoadingProduct: Bool = false
    @Published private(set) var isPurchasing: Bool = false
    @Published var statusMessage: String?
    @Published var errorMessage: String?

    private var updatesTask: Task<Void, Never>?

    var isPro: Bool {
        #if DEBUG
        return hasActiveEntitlement || demoProEnabled
        #else
        return hasActiveEntitlement
        #endif
    }

    var monthlyProduct: Product? {
        products.first(where: { $0.id == Self.monthlyProductID })
    }

    var yearlyProduct: Product? {
        products.first(where: { $0.id == Self.yearlyProductID })
    }

    var selectedProduct: Product? {
        product(for: selectedProductID) ?? yearlyProduct ?? monthlyProduct
    }

    var product: Product? {
        selectedProduct
    }

    func product(for id: String) -> Product? {
        products.first(where: { $0.id == id })
    }

    func priceDisplay(for id: String) -> String {
        if let p = product(for: id) {
            return p.displayPrice
        }
        return id == Self.yearlyProductID ? "HK$168.00" : "HK$18.00"
    }

    var priceDisplay: String {
        priceDisplay(for: selectedProductID)
    }

    func periodLabel(for id: String) -> String {
        guard let sub = product(for: id)?.subscription else {
            return id == Self.yearlyProductID ? "年" : "月"
        }
        switch sub.subscriptionPeriod.unit {
        case .day: return sub.subscriptionPeriod.value == 7 ? "週" : "\(sub.subscriptionPeriod.value) 日"
        case .week: return sub.subscriptionPeriod.value == 1 ? "週" : "\(sub.subscriptionPeriod.value) 週"
        case .month: return sub.subscriptionPeriod.value == 1 ? "月" : "\(sub.subscriptionPeriod.value) 個月"
        case .year: return sub.subscriptionPeriod.value == 1 ? "年" : "\(sub.subscriptionPeriod.value) 年"
        @unknown default: return id == Self.yearlyProductID ? "年" : "月"
        }
    }

    var periodLabel: String {
        periodLabel(for: selectedProductID)
    }

    func introOfferText(for id: String) -> String {
        if let intro = product(for: id)?.subscription?.introductoryOffer, intro.paymentMode == .freeTrial {
            let v = intro.period.value
            switch intro.period.unit {
            case .day: return "首 \(v) 日免費試用"
            case .week: return "首 \(v * 7) 日免費試用"
            case .month: return "首 \(v) 個月免費試用"
            default: return "免費試用"
            }
        }
        return "首 7 日免費試用"
    }

    var introOfferText: String {
        introOfferText(for: selectedProductID)
    }

    var activePlanLabel: String? {
        guard hasActiveEntitlement, let activeProductID else { return nil }
        return activeProductID == Self.yearlyProductID ? "年費方案" : "月費方案"
    }

    init() {
        #if DEBUG
        self.demoProEnabled = UserDefaults.standard.bool(forKey: Self.demoModeKey)
        #endif
        startTransactionListener()
        Task {
            await loadProducts()
            await refreshEntitlements()
        }
    }

    deinit {
        updatesTask?.cancel()
    }

    private func startTransactionListener() {
        updatesTask = Task { [weak self] in
            for await result in StoreKit.Transaction.updates {
                guard let self else { return }
                await self.handleTransactionResult(result)
            }
        }
    }

    func loadProducts() async {
        guard !isLoadingProduct else { return }
        isLoadingProduct = true
        defer { isLoadingProduct = false }
        do {
            let loaded = try await Product.products(for: Self.allProductIDs)
            products = loaded.sorted { lhs, rhs in
                let lhsRank = lhs.id == Self.yearlyProductID ? 0 : 1
                let rhsRank = rhs.id == Self.yearlyProductID ? 0 : 1
                return lhsRank < rhsRank
            }
        } catch {
            // Silently tolerate offline / Simulator without StoreKit config bound
            errorMessage = nil
        }
    }

    func refreshEntitlements() async {
        var activeIDs: Set<String> = []
        for await result in StoreKit.Transaction.currentEntitlements {
            if case .verified(let transaction) = result,
               Self.allProductIDs.contains(transaction.productID),
               transaction.revocationDate == nil {
                activeIDs.insert(transaction.productID)
            }
        }
        if activeIDs.contains(Self.yearlyProductID) {
            activeProductID = Self.yearlyProductID
            hasActiveEntitlement = true
        } else if activeIDs.contains(Self.monthlyProductID) {
            activeProductID = Self.monthlyProductID
            hasActiveEntitlement = true
        } else {
            activeProductID = nil
            hasActiveEntitlement = false
        }
    }

    func purchase() async {
        await purchase(productID: selectedProductID)
    }

    func purchase(productID: String) async {
        errorMessage = nil
        statusMessage = nil

        if product(for: productID) == nil {
            await loadProducts()
        }
        guard let target = product(for: productID) else {
            #if DEBUG
            errorMessage = "未能連線 App Store 讀取訂閱產品（請確認 Xcode Scheme 已載入 HKEXBuybackPro.storekit，或暫用下方「預覽 Pro 模式」體驗）。"
            #else
            errorMessage = "暫未能連線 App Store 讀取訂閱方案，請檢查網絡連線後再試。"
            #endif
            return
        }

        await purchase(product: target)
    }

    func purchase(product targetProduct: Product) async {
        errorMessage = nil
        statusMessage = nil
        isPurchasing = true
        defer { isPurchasing = false }

        do {
            let result = try await targetProduct.purchase()
            switch result {
            case .success(let verification):
                switch verification {
                case .verified(let transaction):
                    await transaction.finish()
                    await refreshEntitlements()
                    statusMessage = "已成功開通港股回購 Pro（\(priceDisplay(for: targetProduct.id))／\(periodLabel(for: targetProduct.id))）。"
                case .unverified(_, let verifyError):
                    errorMessage = "交易驗證未能通過：\(verifyError.localizedDescription)"
                }
            case .userCancelled:
                statusMessage = "已取消訂閱。"
            case .pending:
                statusMessage = "交易正在等待 App Store 確認（如「購買前詢問」）。"
            @unknown default:
                break
            }
        } catch {
            errorMessage = "訂閱失敗：\(error.localizedDescription)"
        }
    }

    func restorePurchases() async {
        errorMessage = nil
        statusMessage = nil
        isPurchasing = true
        defer { isPurchasing = false }
        do {
            try await AppStore.sync()
            await refreshEntitlements()
            if hasActiveEntitlement {
                statusMessage = "已恢復你的港股回購 Pro 訂閱。"
            } else {
                statusMessage = "此 Apple ID 暫未找到有效的港股回購 Pro 訂閱紀錄。"
            }
        } catch {
            errorMessage = "恢復購買失敗：\(error.localizedDescription)"
        }
    }

    func openManageSubscriptions() async {
        if let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) {
            do {
                try await AppStore.showManageSubscriptions(in: scene)
                return
            } catch {
                // Fall back to standard App Store subscriptions URL
            }
        }
        if let url = URL(string: "https://apps.apple.com/account/subscriptions") {
            await UIApplication.shared.open(url)
        }
    }

    private func handleTransactionResult(_ result: VerificationResult<StoreKit.Transaction>) async {
        if case .verified(let transaction) = result {
            if Self.allProductIDs.contains(transaction.productID) {
                await transaction.finish()
                await refreshEntitlements()
            } else {
                await transaction.finish()
            }
        }
    }
}
