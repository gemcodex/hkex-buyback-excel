import BackgroundTasks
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
                    await BackgroundRefreshManager.shared.refreshAuthorizationStatus()
                }
                .onChange(of: scenePhase) { newPhase in
                    if newPhase == .active {
                        Task {
                            db.reloadFromDiskIfNewer()
                            await db.checkAutoRefreshIfNeeded()
                            await subscription.refreshEntitlements()
                            await BackgroundRefreshManager.shared.refreshAuthorizationStatus()
                        }
                    } else if newPhase == .background {
                        BackgroundRefreshManager.shared.scheduleNextRefresh()
                    }
                }
        }
        .backgroundTask(.appRefresh(BackgroundRefreshManager.taskIdentifier)) {
            await BackgroundRefreshManager.handleAppRefresh()
        }
    }
}
