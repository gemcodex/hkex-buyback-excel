import BackgroundTasks
import Combine
import Foundation
import UserNotifications

/// Manages iOS Background App Refresh (`BGAppRefreshTask`) and opt-in local notifications
/// for new HKEX trading day buyback reports and watchlist stock activity.
///
/// NOTE: Do NOT call `BGTaskScheduler.shared.register(...)` manually —
/// SwiftUI's `.backgroundTask(.appRefresh(Self.taskIdentifier))` handles registration automatically.
@MainActor
final class BackgroundRefreshManager: ObservableObject {
    static let shared = BackgroundRefreshManager()

    nonisolated static let taskIdentifier = "hk.investor.HKEXBuybackMonitor.dailyRefresh"
    nonisolated static let notificationsEnabledKey = "hkex.pro.notificationsEnabled"
    nonisolated static let lastNotifiedTradingDateKey = "hkex.pro.lastNotifiedTradingDate"
    nonisolated static let lastBackgroundSyncKey = "hkex.pro.lastBackgroundSyncDate"
    nonisolated private static let watchlistKey = "hkex.pro.watchlist"
    nonisolated private static let lastSyncDateKey = "hkex.pro.lastSyncDate"
    nonisolated private static let cachedUpdatedAtKey = "hkex.pro.cachedUpdatedAtHkt"
    nonisolated private static let hktTimeZone = TimeZone(identifier: "Asia/Hong_Kong")!

    @Published private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined
    @Published var notificationsEnabled: Bool {
        didSet {
            UserDefaults.standard.set(notificationsEnabled, forKey: Self.notificationsEnabledKey)
        }
    }
    @Published private(set) var lastBackgroundSyncDate: Date?

    var isNotificationAuthorized: Bool {
        authorizationStatus == .authorized || authorizationStatus == .provisional
    }

    var authorizationStatusLabel: String {
        switch authorizationStatus {
        case .authorized: return "已允許"
        case .provisional: return "暫時允許"
        case .denied: return "已於系統設定關閉"
        case .notDetermined: return "尚未開啟"
        case .ephemeral: return "臨時允許"
        @unknown default: return "未知"
        }
    }

    var lastBackgroundSyncDisplay: String {
        guard let d = lastBackgroundSyncDate else { return "尚未執行" }
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.timeZone = Self.hktTimeZone
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd HH:mm"
        return "\(fmt.string(from: d)) HKT"
    }

    private init() {
        self.notificationsEnabled = UserDefaults.standard.bool(forKey: Self.notificationsEnabledKey)
        self.lastBackgroundSyncDate = UserDefaults.standard.object(forKey: Self.lastBackgroundSyncKey) as? Date
    }

    func refreshAuthorizationStatus() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        authorizationStatus = settings.authorizationStatus
        lastBackgroundSyncDate = UserDefaults.standard.object(forKey: Self.lastBackgroundSyncKey) as? Date
        if settings.authorizationStatus == .denied && notificationsEnabled {
            notificationsEnabled = false
        }
    }

    func requestNotificationPermission() async -> Bool {
        do {
            let granted = try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .badge, .sound])
            await refreshAuthorizationStatus()
            notificationsEnabled = granted
            if granted {
                Self.scheduleNextRefresh()
            }
            return granted
        } catch {
            await refreshAuthorizationStatus()
            notificationsEnabled = false
            return false
        }
    }

    func setNotificationsEnabled(_ enabled: Bool) async {
        if !enabled {
            notificationsEnabled = false
            return
        }
        await refreshAuthorizationStatus()
        if isNotificationAuthorized {
            notificationsEnabled = true
            Self.scheduleNextRefresh()
        } else if authorizationStatus == .notDetermined {
            _ = await requestNotificationPermission()
        } else {
            notificationsEnabled = false
        }
    }

    func scheduleNextRefresh() {
        Self.scheduleNextRefresh()
    }

    nonisolated static func scheduleNextRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: taskIdentifier)
        request.earliestBeginDate = nextRefreshDate(from: Date())
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            // Expected on iOS Simulator or when Background App Refresh is disabled by user
        }
    }

    nonisolated static func handleAppRefresh() async {
        // Always schedule the next window first so the chain continues even if this task expires.
        scheduleNextRefresh()
        guard !Task.isCancelled else { return }
        _ = await performBackgroundSync()
    }

    nonisolated static func performBackgroundSync() async -> Bool {
        guard !Task.isCancelled else { return false }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 45
        cfg.httpAdditionalHeaders = [
            "User-Agent": "HKEXBuybackPro/2.1.0 (iPhone; iOS; BackgroundRefresh)"
        ]
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }

        let baseURL = ProDatabaseService.baseURL
        guard let cachesDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return false
        }
        let cacheDir = cachesDir.appendingPathComponent("HKEXBuybackProDB", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        do {
            let manifestURL = baseURL.appendingPathComponent("manifest.json")
            let (manifestData, manifestResp) = try await session.data(from: manifestURL)
            guard (manifestResp as? HTTPURLResponse)?.statusCode == 200 else { return false }
            let manifest = try JSONDecoder().decode(ProManifest.self, from: manifestData)

            guard !Task.isCancelled else { return false }

            let prevUpdatedAt = UserDefaults.standard.string(forKey: cachedUpdatedAtKey)
            let prevTradingDate = readCachedTradingDate(cacheDir: cacheDir)
            let companiesCacheURL = cacheDir.appendingPathComponent("companies.json")
            let diffCacheURL = cacheDir.appendingPathComponent("diff_latest.json")
            let cacheComplete = FileManager.default.fileExists(atPath: companiesCacheURL.path)
                && FileManager.default.fileExists(atPath: diffCacheURL.path)

            var decodedCompanies: [ProCompanySummary] = []
            var decodedDiff: TradingDayDiffResponse?

            if prevUpdatedAt != manifest.updatedAtHkt || !cacheComplete {
                async let compPair = session.data(from: baseURL.appendingPathComponent("companies.json"))
                async let diffPair = session.data(from: baseURL.appendingPathComponent("diff_latest.json"))
                let ((compData, compResp), (diffData, diffResp)) = try await (compPair, diffPair)

                guard !Task.isCancelled else { return false }
                guard (compResp as? HTTPURLResponse)?.statusCode == 200,
                      (diffResp as? HTTPURLResponse)?.statusCode == 200 else {
                    return false
                }

                decodedCompanies = try decodeCompanies(from: compData)
                decodedDiff = try JSONDecoder().decode(TradingDayDiffResponse.self, from: diffData)

                try compData.write(to: companiesCacheURL, options: .atomic)
                try diffData.write(to: diffCacheURL, options: .atomic)
                try manifestData.write(to: cacheDir.appendingPathComponent("manifest.json"), options: .atomic)
                UserDefaults.standard.set(manifest.updatedAtHkt, forKey: cachedUpdatedAtKey)
                clearLazyShardFiles(cacheDir: cacheDir)
            } else {
                try? manifestData.write(to: cacheDir.appendingPathComponent("manifest.json"), options: .atomic)
                if let cData = try? Data(contentsOf: companiesCacheURL) {
                    decodedCompanies = (try? decodeCompanies(from: cData)) ?? []
                }
                if let dData = try? Data(contentsOf: diffCacheURL) {
                    decodedDiff = try? JSONDecoder().decode(TradingDayDiffResponse.self, from: dData)
                }
            }

            let now = Date()
            UserDefaults.standard.set(now, forKey: lastSyncDateKey)
            UserDefaults.standard.set(now, forKey: lastBackgroundSyncKey)

            await maybePostLocalNotifications(
                manifest: manifest,
                previousTradingDate: prevTradingDate,
                diff: decodedDiff,
                companies: decodedCompanies
            )
            return true
        } catch {
            return false
        }
    }

    nonisolated private static func maybePostLocalNotifications(
        manifest: ProManifest,
        previousTradingDate: String?,
        diff: TradingDayDiffResponse?,
        companies: [ProCompanySummary]
    ) async {
        let tradingDate = manifest.latestTradingDate
        guard !tradingDate.isEmpty else { return }

        guard UserDefaults.standard.bool(forKey: notificationsEnabledKey) else { return }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else {
            return
        }

        let lastNotified = UserDefaults.standard.string(forKey: lastNotifiedTradingDateKey)
        if lastNotified == tradingDate {
            return
        }

        // Seed the marker on the very first run when there was no prior trading date recorded,
        // so enabling notifications doesn't fire a stale historical alert.
        if lastNotified == nil && (previousTradingDate == nil || previousTradingDate == tradingDate) {
            UserDefaults.standard.set(tradingDate, forKey: lastNotifiedTradingDateKey)
            return
        }

        let watchlist = Set(UserDefaults.standard.array(forKey: watchlistKey) as? [String] ?? [])
        let activeCount = companies.filter { $0.buybackLatestHkd > 0 }.count

        var watchedHits: [String] = []
        if !watchlist.isEmpty {
            var hitCodes: [String] = []
            if let bundle = diff?.tVsT1 {
                for item in bundle.newlyJoined where watchlist.contains(item.code) {
                    hitCodes.append("\(item.code) \(item.nameZh)（新加入）")
                }
                for item in bundle.continuing where watchlist.contains(item.code) {
                    hitCodes.append("\(item.code) \(item.nameZh)")
                }
            }
            if hitCodes.isEmpty {
                for c in companies where watchlist.contains(c.code) && c.buybackLatestHkd > 0 {
                    hitCodes.append("\(c.code) \(c.nameZh)")
                }
            }
            watchedHits = hitCodes
        }

        let content = UNMutableNotificationContent()
        if !watchedHits.isEmpty {
            content.title = "自選股回購更新（\(tradingDate)）"
            let preview = watchedHits.prefix(3).joined(separator: "、")
            let suffix = watchedHits.count > 3 ? " 等 \(watchedHits.count) 隻" : ""
            content.body = "\(preview)\(suffix) 有最新港交所回購紀錄；全市場共 \(activeCount) 隻出手。"
        } else {
            content.title = "港股回購日報已更新（\(tradingDate)）"
            content.body = "已同步最新官方回購數據，共 \(activeCount) 隻上市公司披露回購。點擊查看異動對比。"
        }
        content.sound = .default

        let req = UNNotificationRequest(
            identifier: "hkex.buyback.daily.\(tradingDate)",
            content: content,
            trigger: nil
        )
        do {
            try await UNUserNotificationCenter.current().add(req)
            UserDefaults.standard.set(tradingDate, forKey: lastNotifiedTradingDateKey)
        } catch {
            // Silently ignore local scheduling failures
        }
    }

    /// Computes the next weekday HKT refresh target aligned after daily-buyback-sync.yml
    /// (08:35 / 10:05 / 18:15 HKT -> 08:40 / 10:10 / 18:20 HKT), at least 60 minutes from `now`.
    nonisolated static func nextRefreshDate(from now: Date) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = hktTimeZone
        let minEarliest = now.addingTimeInterval(3600)
        let windows: [(Int, Int)] = [(8, 40), (10, 10), (18, 20)]

        for dayOffset in 0...7 {
            guard let dayDate = cal.date(byAdding: .day, value: dayOffset, to: now) else { continue }
            let weekday = cal.component(.weekday, from: dayDate)
            if weekday == 1 || weekday == 7 { continue } // Skip Sunday / Saturday
            for (hour, minute) in windows {
                var comps = cal.dateComponents([.year, .month, .day], from: dayDate)
                comps.hour = hour
                comps.minute = minute
                comps.second = 0
                if let candidate = cal.date(from: comps), candidate >= minEarliest {
                    return candidate
                }
            }
        }
        return now.addingTimeInterval(4 * 3600)
    }

    private struct CompaniesWrapper: Decodable {
        let companies: [ProCompanySummary]
    }

    nonisolated private static func decodeCompanies(from data: Data) throws -> [ProCompanySummary] {
        if let arr = try? JSONDecoder().decode([ProCompanySummary].self, from: data) {
            return arr
        }
        return try JSONDecoder().decode(CompaniesWrapper.self, from: data).companies
    }

    nonisolated private static func readCachedTradingDate(cacheDir: URL) -> String? {
        let url = cacheDir.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: url),
              let manifest = try? JSONDecoder().decode(ProManifest.self, from: data),
              !manifest.latestTradingDate.isEmpty else {
            return nil
        }
        return manifest.latestTradingDate
    }

    nonisolated private static func clearLazyShardFiles(cacheDir: URL) {
        guard let items = try? FileManager.default.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: nil) else {
            return
        }
        for url in items {
            let name = url.lastPathComponent
            if name.hasPrefix("fin_") || name.hasPrefix("ledger_") {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }
}
