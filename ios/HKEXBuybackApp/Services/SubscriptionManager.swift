import Foundation
import StoreKit
import UIKit

/// StoreKit 2 auto-renewable subscription manager for 港股回購 Pro (HK$18.00 / 月, 7-day free trial).
@MainActor
final class SubscriptionManager: ObservableObject {
    static let productID = "hk.buyback.pro.monthly.18"
    private static let demoModeKey = "hkex.pro.demoProEnabled"

    @Published private(set) var product: Product?
    @Published private(set) var hasActiveEntitlement: Bool = false
    @Published var demoProEnabled: Bool {
        didSet {
            UserDefaults.standard.set(demoProEnabled, forKey: Self.demoModeKey)
        }
    }
    @Published private(set) var isLoadingProduct: Bool = false
    @Published private(set) var isPurchasing: Bool = false
    @Published var statusMessage: String?
    @Published var errorMessage: String?

    private var updatesTask: Task<Void, Never>?

    var isPro: Bool {
        hasActiveEntitlement || demoProEnabled
    }

    var priceDisplay: String {
        product?.displayPrice ?? "HK$18.00"
    }

    var periodLabel: String {
        guard let sub = product?.subscription else { return "月" }
        switch sub.subscriptionPeriod.unit {
        case .day: return sub.subscriptionPeriod.value == 7 ? "週" : "\(sub.subscriptionPeriod.value) 日"
        case .week: return sub.subscriptionPeriod.value == 1 ? "週" : "\(sub.subscriptionPeriod.value) 週"
        case .month: return sub.subscriptionPeriod.value == 1 ? "月" : "\(sub.subscriptionPeriod.value) 個月"
        case .year: return sub.subscriptionPeriod.value == 1 ? "年" : "\(sub.subscriptionPeriod.value) 年"
        @unknown default: return "月"
        }
    }

    var introOfferText: String {
        if let intro = product?.subscription?.introductoryOffer, intro.paymentMode == .freeTrial {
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

    init() {
        self.demoProEnabled = UserDefaults.standard.bool(forKey: Self.demoModeKey)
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
            for await result in Transaction.updates {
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
            let products = try await Product.products(for: [Self.productID])
            product = products.first
        } catch {
            // Silently tolerate offline / Simulator without StoreKit config bound
            errorMessage = nil
        }
    }

    func refreshEntitlements() async {
        var foundActive = false
        for await result in Transaction.currentEntitlements {
            if case .verified(let transaction) = result,
               transaction.productID == Self.productID,
               transaction.revocationDate == nil {
                foundActive = true
            }
        }
        hasActiveEntitlement = foundActive
    }

    func purchase() async {
        errorMessage = nil
        statusMessage = nil

        if product == nil {
            await loadProducts()
        }
        guard let product else {
            errorMessage = "未能連線 App Store 讀取訂閱產品（請確認 Xcode Scheme 已載入 HKEXBuybackPro.storekit，或暫用下方「預覽 Pro 模式」體驗）。"
            return
        }

        isPurchasing = true
        defer { isPurchasing = false }

        do {
            let result = try await product.purchase()
            switch result {
            case .success(let verification):
                switch verification {
                case .verified(let transaction):
                    await transaction.finish()
                    hasActiveEntitlement = true
                    statusMessage = "已成功開通港股回購 Pro（\(priceDisplay)／\(periodLabel)）。"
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

    private func handleTransactionResult(_ result: VerificationResult<Transaction>) async {
        if case .verified(let transaction) = result {
            if transaction.productID == Self.productID {
                hasActiveEntitlement = (transaction.revocationDate == nil)
            }
            await transaction.finish()
        }
    }
}
