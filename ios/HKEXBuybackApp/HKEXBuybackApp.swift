import SwiftUI

@main
struct HKEXBuybackApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var db = ProDatabaseService()
    @StateObject private var subscription = SubscriptionManager()
    @StateObject private var dailyReportVM = BuybackViewModel()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(db)
                .environmentObject(subscription)
                .environmentObject(dailyReportVM)
                .task {
                    await db.loadInitial()
                }
                .onChange(of: scenePhase) { newPhase in
                    if newPhase == .active {
                        Task {
                            await db.checkAutoRefreshIfNeeded()
                            await subscription.refreshEntitlements()
                        }
                    }
                }
        }
    }
}
