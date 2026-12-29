import Combine
import Foundation

/// Cloud database, live Tencent quote overlay, disk cache, and watchlist manager for 港股回購 Pro.
@MainActor
final class ProDatabaseService: ObservableObject {
    nonisolated static let baseURL = URL(string: "https://gemcodex.github.io/hkex-buyback-excel/data/db/")!

    private static let watchlistKey = "hkex.pro.watchlist"
    private static let lastSyncDateKey = "hkex.pro.lastSyncDate"
    private static let cachedUpdatedAtKey = "hkex.pro.cachedUpdatedAtHkt"
    private static let autoRefreshInterval: TimeInterval = 6 * 3600
    private static let hktTimeZone = TimeZone(identifier: "Asia/Hong_Kong")!

    @Published var manifest: ProManifest?
    @Published var companies: [ProCompanySummary] = []
    @Published var companiesByCode: [String: ProCompanySummary] = [:]
    @Published var diffLatest: TradingDayDiffResponse?
    @Published var liveQuotes: [String: LiveStockQuote] = [:]
    @Published var financialsCache: [String: CompanyFinancialDetail] = [:]
    @Published var loadedLedgerYears: [Int: LedgerShard] = [:]

    @Published var isLoading: Bool = false
    @Published var isLoadingFinancials: Bool = false
    @Published var isLoadingLedger: Bool = false
    @Published var isRefreshingQuotes: Bool = false
    @Published var lastSyncDate: Date?
    @Published var lastError: String?

    @Published var watchlist: Set<String> = []

    private var loadedFinancialShards: Set<String> = []
    private var diffStatusLookup: [String: String] = [:]
    private var isUsingBundledSeed: Bool = false
    private let session: URLSession
    private let cacheDir: URL

    private struct CompaniesWrapper: Decodable {
        let companies: [ProCompanySummary]
    }

    init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 60
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpAdditionalHeaders = [
            "User-Agent": "HKEXBuybackPro/2.1.0 (iPhone; iOS)"
        ]
        self.session = URLSession(configuration: cfg)

        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        self.cacheDir = caches.appendingPathComponent("HKEXBuybackProDB", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        if let saved = UserDefaults.standard.array(forKey: Self.watchlistKey) as? [String] {
            self.watchlist = Set(saved)
        }
        if let ts = UserDefaults.standard.object(forKey: Self.lastSyncDateKey) as? Date {
            self.lastSyncDate = ts
        }

        loadDiskCacheImmediately()
    }

    // MARK: - Initial Load & Auto-Refresh

    func loadInitial() async {
        if companies.isEmpty {
            loadDiskCacheImmediately()
        }
        let needsRefresh = shouldAutoRefresh()
        if needsRefresh || manifest == nil || companies.isEmpty {
            await syncFromCloud(forceRefresh: false)
        } else {
            await refreshLiveQuotes()
        }
    }

    func checkAutoRefreshIfNeeded() async {
        guard shouldAutoRefresh() else { return }
        await syncFromCloud(forceRefresh: false)
    }

    private func shouldAutoRefresh() -> Bool {
        if isUsingBundledSeed {
            return true
        }
        if let expected = manifest?.companyCount, expected > 0, companies.count < expected {
            return true
        }
        guard let last = lastSyncDate else { return true }
        if Date().timeIntervalSince(last) >= Self.autoRefreshInterval {
            return true
        }
        return hktDayKey(for: last) != hktDayKey(for: Date())
    }

    func syncFromCloud(forceRefresh: Bool = false) async {
        guard !isLoading else { return }
        isLoading = true
        lastError = nil
        defer { isLoading = false }

        let prevUpdatedAt = UserDefaults.standard.string(forKey: Self.cachedUpdatedAtKey)

        do {
            let manifestData = try await fetchData(relativePath: "manifest.json")
            let decodedManifest = try JSONDecoder().decode(ProManifest.self, from: manifestData)

            let expectedCount = decodedManifest.companyCount ?? 0
            let manifestChanged = forceRefresh
                || prevUpdatedAt != decodedManifest.updatedAtHkt
                || companies.isEmpty
                || isUsingBundledSeed
                || (expectedCount > 0 && companies.count < expectedCount)
                || diffLatest == nil

            let persistedAll: Bool
            if manifestChanged {
                // Invalidate lazy shards when DB version changes
                if prevUpdatedAt != decodedManifest.updatedAtHkt || forceRefresh {
                    financialsCache.removeAll()
                    loadedFinancialShards.removeAll()
                    loadedLedgerYears.removeAll()
                    clearShardFiles()
                }

                async let companiesDataTask = fetchData(relativePath: "companies.json")
                async let diffDataTask = fetchData(relativePath: "diff_latest.json")

                let (compData, diffData) = try await (companiesDataTask, diffDataTask)
                let decodedCompanies = try decodeCompanies(from: compData)
                let decodedDiff = try JSONDecoder().decode(TradingDayDiffResponse.self, from: diffData)

                self.manifest = decodedManifest
                self.companies = decodedCompanies
                self.companiesByCode = Dictionary(uniqueKeysWithValues: decodedCompanies.map { ($0.code, $0) })
                self.isUsingBundledSeed = false
                self.diffLatest = decodedDiff
                rebuildDiffStatusLookup()

                let compSaved = saveToDisk(compData, filename: "companies.json")
                let diffSaved = saveToDisk(diffData, filename: "diff_latest.json")
                let manifestSaved = saveToDisk(manifestData, filename: "manifest.json")
                persistedAll = compSaved && diffSaved && manifestSaved
                if persistedAll {
                    UserDefaults.standard.set(decodedManifest.updatedAtHkt, forKey: Self.cachedUpdatedAtKey)
                }
            } else {
                self.manifest = decodedManifest
                persistedAll = saveToDisk(manifestData, filename: "manifest.json")
            }

            if persistedAll {
                let now = Date()
                self.lastSyncDate = now
                UserDefaults.standard.set(now, forKey: Self.lastSyncDateKey)
            }

            Task { await self.refreshLiveQuotes() }
        } catch {
            if companies.isEmpty {
                lastError = "暫未能載入雲端資料庫（\(error.localizedDescription)）。你可以先在「報表與Pro」直接使用港交所官方即時報告與 6 分頁 Excel 匯出。"
            } else {
                lastError = "雲端同步失敗，目前顯示本機快取（\(error.localizedDescription)）。"
            }
        }
    }

    func clearCacheAndReload() async {
        try? FileManager.default.removeItem(at: cacheDir)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        UserDefaults.standard.removeObject(forKey: Self.cachedUpdatedAtKey)
        UserDefaults.standard.removeObject(forKey: Self.lastSyncDateKey)
        manifest = nil
        companies = []
        companiesByCode = [:]
        isUsingBundledSeed = false
        diffLatest = nil
        diffStatusLookup = [:]
        financialsCache = [:]
        loadedFinancialShards = []
        loadedLedgerYears = [:]
        lastSyncDate = nil
        await syncFromCloud(forceRefresh: true)
    }

    // MARK: - Live Quotes Overlay

    func refreshLiveQuotes(extraCodes: [String] = []) async {
        guard !isRefreshingQuotes else { return }
        isRefreshingQuotes = true
        defer { isRefreshingQuotes = false }

        var targetSet = watchlist
        targetSet.formUnion(extraCodes)
        let topActive = companies
            .sorted {
                if ($0.buybackLatestHkd > 0) != ($1.buybackLatestHkd > 0) {
                    return $0.buybackLatestHkd > 0
                }
                return $0.buybackTtmHkd > $1.buybackTtmHkd
            }
            .prefix(40)
            .map(\.code)
        targetSet.formUnion(topActive)

        let codes = Array(targetSet).sorted()
        guard !codes.isEmpty else { return }

        let fetched = await HKEXService.shared.fetchLiveQuotes(codes: codes)
        if !fetched.isEmpty {
            liveQuotes.merge(fetched) { _, new in new }
        }
    }

    func effectivePrice(for company: ProCompanySummary) -> Double? {
        liveQuotes[company.code]?.price ?? company.price
    }

    func effectiveChangePct(for company: ProCompanySummary) -> Double? {
        liveQuotes[company.code]?.changePct ?? company.changePct
    }

    func effectiveMarketCapHkd(for company: ProCompanySummary) -> Double? {
        if let q = liveQuotes[company.code], let yi = q.totalMktCapYi, yi > 0 {
            let fx = manifest?.fxToHkd?[q.currency.uppercased()] ?? defaultFx(q.currency)
            return yi * 100_000_000.0 * fx
        }
        return company.marketCapHkd
    }

    func effectivePriceVsVwap90dPct(for company: ProCompanySummary) -> Double? {
        if let px = effectivePrice(for: company),
           let vwap = company.vwap90dHkd,
           vwap > 0,
           (company.hasHkdTranche ?? true) {
            return (px - vwap) / vwap * 100.0
        }
        return company.priceVsVwap90dPct
    }

    func effectiveDiffStatus(for company: ProCompanySummary) -> String? {
        if let s = company.diffStatus, !s.isEmpty {
            return s
        }
        return diffStatusLookup[company.code]
    }

    // MARK: - Lazy Shards: Financials & Ledger

    func fetchFinancialDetail(for code: String, forceRefresh: Bool = false) async -> CompanyFinancialDetail? {
        let code5 = normalizeCode(code)
        guard let lastChar = code5.last else { return nil }
        let shardKey = String(lastChar)

        if !forceRefresh, let cached = financialsCache[code5] {
            return cached
        }

        if !forceRefresh && loadedFinancialShards.contains(shardKey) {
            return financialsCache[code5]
        }

        let localFilename = "fin_\(shardKey).json"
        if !forceRefresh, let diskData = loadFromDisk(filename: localFilename) {
            if let shardMap = try? JSONDecoder().decode([String: CompanyFinancialDetail].self, from: diskData) {
                financialsCache.merge(shardMap) { _, new in new }
                loadedFinancialShards.insert(shardKey)
                return financialsCache[code5]
            }
        }

        isLoadingFinancials = true
        defer { isLoadingFinancials = false }

        do {
            let data = try await fetchData(relativePath: "financials/\(localFilename)")
            let shardMap = try JSONDecoder().decode([String: CompanyFinancialDetail].self, from: data)
            financialsCache.merge(shardMap) { _, new in new }
            loadedFinancialShards.insert(shardKey)
            saveToDisk(data, filename: localFilename)
            return financialsCache[code5]
        } catch {
            return nil
        }
    }

    func fetchLedger(year: Int, forceRefresh: Bool = false) async -> LedgerShard? {
        if !forceRefresh, let cached = loadedLedgerYears[year] {
            return cached
        }

        let filename = manifest?.ledgerShards?[String(year)] ?? "ledger_\(year).json"
        if !forceRefresh, let diskData = loadFromDisk(filename: filename) {
            if let shard = try? JSONDecoder().decode(LedgerShard.self, from: diskData) {
                loadedLedgerYears[year] = shard
                return shard
            }
        }

        isLoadingLedger = true
        defer { isLoadingLedger = false }

        do {
            let data = try await fetchData(relativePath: filename)
            let shard = try JSONDecoder().decode(LedgerShard.self, from: data)
            loadedLedgerYears[year] = shard
            saveToDisk(data, filename: filename)
            return shard
        } catch {
            return nil
        }
    }

    func fetchCompanyTimeline(code: String) async -> [LedgerRow] {
        let code5 = normalizeCode(code)
        let years = (manifest?.years ?? [2024, 2025, 2026]).sorted(by: >)
        var allRows: [LedgerRow] = []
        for yr in years {
            if let shard = await fetchLedger(year: yr) {
                allRows.append(contentsOf: shard.rows.filter { $0.code == code5 })
            }
        }
        return allRows.sorted { a, b in
            if a.td != b.td { return a.td > b.td }
            return a.pd > b.pd
        }
    }

    func computeCustomDiff(dateA: String, dateB: String) async -> TradingDayDiffBundle? {
        guard !dateA.isEmpty, !dateB.isEmpty else { return nil }
        let yrA = Int(dateA.prefix(4)) ?? 2026
        let yrB = Int(dateB.prefix(4)) ?? 2026
        var yearsToLoad = Set([yrA, yrB])
        if yrA > 2024 { yearsToLoad.insert(yrA - 1) } // Needed for 60-day first-time / 25-day streak check

        var allRows: [LedgerRow] = []
        for yr in yearsToLoad.sorted() {
            if let shard = await fetchLedger(year: yr) {
                allRows.append(contentsOf: shard.rows)
            }
        }
        guard !allRows.isEmpty else { return nil }

        struct Agg {
            var amountHkd: Double = 0
            var shares: Int = 0
            var hkdAmt: Double = 0
            var hkdShares: Int = 0
            var cancelShares: Int = 0
            var treasuryShares: Int = 0
            var latestCumPct: Double? = nil
        }

        func aggregate(rows: [LedgerRow]) -> [String: Agg] {
            var map: [String: Agg] = [:]
            for r in rows {
                var a = map[r.code, default: Agg()]
                a.amountHkd += r.amtHkd ?? 0
                a.shares += r.shares ?? 0
                if r.curr.uppercased() == "HKD" {
                    a.hkdAmt += r.agg ?? r.amtHkd ?? 0
                    a.hkdShares += r.shares ?? 0
                }
                a.cancelShares += r.cancel ?? 0
                a.treasuryShares += r.treasury ?? 0
                if let p = r.cumPct { a.latestCumPct = p }
                map[r.code] = a
            }
            return map
        }

        let allTradingDates = Array(Set(allRows.map(\.td))).sorted()
        let rowsA = allRows.filter { $0.td == dateA }
        let rowsB = allRows.filter { $0.td == dateB }
        let aggA = aggregate(rows: rowsA)
        let aggB = aggregate(rows: rowsB)

        let idxA = allTradingDates.lastIndex(where: { $0 <= dateA }) ?? (allTradingDates.count - 1)
        let prior60Dates = idxA > 0 ? Set(allTradingDates[max(0, idxA - 60)..<idxA]) : Set<String>()
        var lastDateBeforeA: [String: String] = [:]
        var datesByCode: [String: Set<String>] = [:]
        for r in allRows where r.td < dateA {
            datesByCode[r.code, default: []].insert(r.td)
            if let prev = lastDateBeforeA[r.code] {
                if r.td > prev { lastDateBeforeA[r.code] = r.td }
            } else {
                lastDateBeforeA[r.code] = r.td
            }
        }

        func nameFor(_ code: String) -> String {
            companiesByCode[code]?.nameZh ?? code
        }

        var newlyJoined: [DiffJoinedItem] = []
        for (code, a) in aggA where aggB[code] == nil {
            let hadRecent60 = !(datesByCode[code]?.intersection(prior60Dates).isEmpty ?? true)
            let daysSince: Int? = lastDateBeforeA[code].flatMap { lastD in
                guard let lIdx = allTradingDates.firstIndex(of: lastD) else { return nil }
                return max(0, idxA - lIdx)
            }
            let totalCT = a.cancelShares + a.treasuryShares
            let purity: Double? = totalCT > 0 ? Double(a.cancelShares) / Double(totalCT) * 100.0 : companiesByCode[code]?.cancelPurityPct
            let vwapHkd: Double? = a.hkdShares > 0 ? (a.hkdAmt / Double(a.hkdShares)) : (a.shares > 0 ? a.amountHkd / Double(a.shares) : nil)
            newlyJoined.append(
                DiffJoinedItem(
                    code: code,
                    nameZh: nameFor(code),
                    amountHkd: a.amountHkd,
                    shares: a.shares,
                    vwapHkd: vwapHkd,
                    subType: hadRecent60 ? "resumed" : "first_time",
                    daysSincePrev: daysSince,
                    cancelPurityPct: purity,
                    mandatePct: a.latestCumPct ?? companiesByCode[code]?.mandatePct
                )
            )
        }
        newlyJoined.sort { $0.amountHkd > $1.amountHkd }

        var paused: [DiffPausedItem] = []
        for (code, b) in aggB where aggA[code] == nil {
            paused.append(
                DiffPausedItem(
                    code: code,
                    nameZh: nameFor(code),
                    prevAmountHkd: b.amountHkd,
                    prevShares: b.shares,
                    prevStreak: companiesByCode[code]?.streakDays,
                    lastBuybackDate: dateB,
                    mandatePct: b.latestCumPct ?? companiesByCode[code]?.mandatePct
                )
            )
        }
        paused.sort { $0.prevAmountHkd > $1.prevAmountHkd }

        // Streak-paused around dateA
        var streakPaused: [DiffPausedItem] = []
        if idxA >= 3 {
            let latest3 = Set(allTradingDates[max(0, idxA - 2)...idxA])
            let prev25Start = max(0, idxA - 27)
            let prev25End = max(0, idxA - 2)
            if prev25Start < prev25End {
                let prev25 = Set(allTradingDates[prev25Start..<prev25End])
                let allCodes = Set(allRows.map(\.code))
                for code in allCodes {
                    let activeDates = (datesByCode[code] ?? []).union(aggA[code] != nil ? [dateA] : [])
                    let hitLatest3 = !activeDates.intersection(latest3).isEmpty
                    let hitPrev25Count = activeDates.intersection(prev25).count
                    if !hitLatest3 && hitPrev25Count >= 3 {
                        let lastD = activeDates.filter { $0 <= dateA }.max()
                        let lastAmt = allRows
                            .filter { $0.code == code && $0.td == lastD }
                            .reduce(0.0) { $0 + ($1.amtHkd ?? 0) }
                        streakPaused.append(
                            DiffPausedItem(
                                code: code,
                                nameZh: nameFor(code),
                                prevAmountHkd: lastAmt,
                                prevShares: nil,
                                prevStreak: hitPrev25Count,
                                lastBuybackDate: lastD,
                                mandatePct: companiesByCode[code]?.mandatePct
                            )
                        )
                    }
                }
            }
        }
        streakPaused.sort { ($0.prevStreak ?? 0) > ($1.prevStreak ?? 0) }

        var continuing: [DiffContinuingItem] = []
        for (code, a) in aggA {
            guard let b = aggB[code] else { continue }
            let deltaAmt: Double? = b.amountHkd > 0 ? (a.amountHkd - b.amountHkd) / b.amountHkd * 100.0 : nil
            let vwapA: Double? = a.hkdShares > 0 ? a.hkdAmt / Double(a.hkdShares) : nil
            let vwapB: Double? = b.hkdShares > 0 ? b.hkdAmt / Double(b.hkdShares) : nil
            let deltaVwap: Double? = {
                guard let va = vwapA, let vb = vwapB, vb > 0 else { return nil }
                return (va - vb) / vb * 100.0
            }()
            continuing.append(
                DiffContinuingItem(
                    code: code,
                    nameZh: nameFor(code),
                    amountAHkd: a.amountHkd,
                    amountBHkd: b.amountHkd,
                    deltaAmountPct: deltaAmt,
                    vwapAHkd: vwapA,
                    vwapBHkd: vwapB,
                    deltaVwapPct: deltaVwap,
                    streakDays: companiesByCode[code]?.streakDays,
                    mandatePct: a.latestCumPct ?? companiesByCode[code]?.mandatePct
                )
            )
        }
        continuing.sort { $0.amountAHkd > $1.amountAHkd }

        return TradingDayDiffBundle(
            label: "自選 \(dateA) 對比 \(dateB)",
            periodA: [dateA],
            periodB: [dateB],
            newlyJoined: newlyJoined,
            paused: paused,
            streakPaused: streakPaused,
            continuing: continuing
        )
    }

    // MARK: - Watchlist

    func isWatched(_ code: String) -> Bool {
        watchlist.contains(normalizeCode(code))
    }

    func toggleWatchlist(code: String) {
        let code5 = normalizeCode(code)
        if watchlist.contains(code5) {
            watchlist.remove(code5)
        } else {
            watchlist.insert(code5)
            Task { await refreshLiveQuotes(extraCodes: [code5]) }
        }
        UserDefaults.standard.set(Array(watchlist).sorted(), forKey: Self.watchlistKey)
    }

    var watchedCompanies: [ProCompanySummary] {
        watchlist.sorted().compactMap { companiesByCode[$0] }
    }

    var lastSyncDisplay: String {
        guard let d = lastSyncDate else { return "尚未同步" }
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.timeZone = Self.hktTimeZone
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd HH:mm"
        return "\(fmt.string(from: d)) HKT"
    }

    func company(for code: String) -> ProCompanySummary? {
        companiesByCode[normalizeCode(code)]
    }

    // MARK: - Private Helpers

    private struct SeedOverviewBundle: Decodable {
        let manifest: ProManifest?
        let companies: [ProCompanySummary]?
        let diffLatest: TradingDayDiffResponse?

        enum CodingKeys: String, CodingKey {
            case manifest
            case companies
            case diffLatest = "diff_latest"
        }
    }

    func reloadFromDiskIfNewer() {
        let diskUpdatedAt = UserDefaults.standard.string(forKey: Self.cachedUpdatedAtKey)
        let hasDiskTimestamp = (diskUpdatedAt?.isEmpty == false)
        let expectedCount = manifest?.companyCount ?? 0
        let needsUpgradeFromSeed = isUsingBundledSeed
            || (expectedCount > 0 && companies.count < expectedCount)
        if hasDiskTimestamp && (diskUpdatedAt != manifest?.updatedAtHkt || needsUpgradeFromSeed) {
            let prevUpdatedAt = manifest?.updatedAtHkt
            loadDiskCacheImmediately()
            if let ts = UserDefaults.standard.object(forKey: Self.lastSyncDateKey) as? Date {
                self.lastSyncDate = ts
            }
            if diskUpdatedAt != prevUpdatedAt {
                financialsCache.removeAll()
                loadedFinancialShards.removeAll()
                loadedLedgerYears.removeAll()
            }
        }
    }

    private func loadDiskCacheImmediately() {
        if let mData = loadFromDisk(filename: "manifest.json"),
           let m = try? JSONDecoder().decode(ProManifest.self, from: mData) {
            self.manifest = m
        }
        if let cData = loadFromDisk(filename: "companies.json"),
           let list = try? decodeCompanies(from: cData) {
            self.companies = list
            self.companiesByCode = Dictionary(uniqueKeysWithValues: list.map { ($0.code, $0) })
            self.isUsingBundledSeed = false
        }
        if let dData = loadFromDisk(filename: "diff_latest.json"),
           let d = try? JSONDecoder().decode(TradingDayDiffResponse.self, from: dData) {
            self.diffLatest = d
            rebuildDiffStatusLookup()
        }

        // Fall back to bundled offline seed ONLY when disk cache is absent or incomplete.
        // Intentionally do NOT write `cachedUpdatedAtKey` or `lastSyncDateKey`, so the
        // first online `syncFromCloud()` upgrades seamlessly to the full database.
        if self.manifest == nil || self.companies.isEmpty || self.diffLatest == nil {
            loadBundledSeedIfNeeded()
        }
    }

    private func loadBundledSeedIfNeeded() {
        guard let url = Bundle.main.url(forResource: "seed_overview", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let seed = try? JSONDecoder().decode(SeedOverviewBundle.self, from: data) else {
            return
        }
        if self.manifest == nil, let m = seed.manifest {
            self.manifest = m
        }
        if self.companies.isEmpty, let list = seed.companies, !list.isEmpty {
            self.companies = list
            self.companiesByCode = Dictionary(uniqueKeysWithValues: list.map { ($0.code, $0) })
            self.isUsingBundledSeed = true
        }
        if self.diffLatest == nil, let d = seed.diffLatest {
            self.diffLatest = d
            rebuildDiffStatusLookup()
        }
    }

    private func decodeCompanies(from data: Data) throws -> [ProCompanySummary] {
        if let arr = try? JSONDecoder().decode([ProCompanySummary].self, from: data) {
            return arr
        }
        let wrapped = try JSONDecoder().decode(CompaniesWrapper.self, from: data)
        return wrapped.companies
    }

    private func rebuildDiffStatusLookup() {
        var map: [String: String] = [:]
        if let bundle = diffLatest?.tVsT1 {
            for item in bundle.continuing {
                map[item.code] = "continuing"
            }
            for item in bundle.paused {
                map[item.code] = "paused"
            }
            for item in bundle.streakPaused {
                map[item.code] = "streak_paused"
            }
            for item in bundle.newlyJoined {
                map[item.code] = item.subType == "first_time" ? "new_first_time" : "new_resumed"
            }
        }
        diffStatusLookup = map
    }

    private func fetchData(relativePath: String) async throws -> Data {
        let url = Self.baseURL.appendingPathComponent(relativePath)
        let (data, resp) = try await session.data(from: url)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode) (\(relativePath))"])
        }
        return data
    }

    @discardableResult
    private func saveToDisk(_ data: Data, filename: String) -> Bool {
        let url = cacheDir.appendingPathComponent(filename)
        do {
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    private func loadFromDisk(filename: String) -> Data? {
        let url = cacheDir.appendingPathComponent(filename)
        return try? Data(contentsOf: url)
    }

    private func clearShardFiles() {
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

    private func normalizeCode(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count < 5 else { return trimmed }
        return String(repeating: "0", count: 5 - trimmed.count) + trimmed
    }

    private func hktDayKey(for date: Date) -> String {
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.timeZone = Self.hktTimeZone
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd"
        return fmt.string(from: date)
    }

    private func defaultFx(_ currency: String) -> Double {
        switch currency.uppercased() {
        case "RMB", "CNY": return 1.08
        case "USD": return 7.78
        case "GBP": return 9.85
        case "EUR": return 8.25
        default: return 1.0
        }
    }
}
