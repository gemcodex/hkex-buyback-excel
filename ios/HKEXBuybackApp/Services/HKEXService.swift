import Foundation

enum HKEXServiceError: LocalizedError {
    case noRecentReport
    case reportNotFound(String)
    case httpError(Int)

    var errorDescription: String? {
        switch self {
        case .noRecentReport:
            return "最近 20 日內未能找到港交所官方主板回購報告，請檢查網絡或稍後再試。"
        case .reportNotFound(let date):
            return "登載日 \(date) 並無港交所主板回購報告（可能為週末、公眾假期或尚未公佈）。"
        case .httpError(let code):
            return "無法連線港交所官方伺服器（HTTP \(code)）。"
        }
    }
}

/// Zero-backend networking service connecting iPhone directly to official HKEXnews endpoints.
actor HKEXService {
    static let shared = HKEXService()

    private let activeStocksURL = URL(string: "https://www1.hkexnews.hk/ncms/script/eds/activestock_sehk_c.json")!
    private let session: URLSession
    private var cachedStockNames: [String: String] = [:]
    private var stockNamesFetchedAt: Date?
    private var reportCache: [String: BuybackReportResult] = [:]

    private static let hktTimeZone = TimeZone(identifier: "Asia/Hong_Kong")!

    private struct ActiveStockItem: Decodable {
        let c: String
        let n: String
    }

    init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 45
        cfg.httpAdditionalHeaders = [
            "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
        ]
        self.session = URLSession(configuration: cfg)
    }

    func reportURL(for publishDateISO: String) -> URL {
        let compact = publishDateISO.replacingOccurrences(of: "-", with: "")
        return URL(string: "https://www3.hkexnews.hk/reports/sharerepur/documents/SRRPT\(compact).xls")!
    }

    func hktDateString(offsetDays: Int = 0) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = Self.hktTimeZone
        let target = cal.date(byAdding: .day, value: offsetDays, to: Date()) ?? Date()
        let fmt = DateFormatter()
        fmt.calendar = cal
        fmt.timeZone = Self.hktTimeZone
        fmt.dateFormat = "yyyy-MM-dd"
        return fmt.string(from: target)
    }

    func findAvailablePublishDates(limit: Int = 10, maxLookbackDays: Int = 25) async -> [String] {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = Self.hktTimeZone
        let fmt = DateFormatter()
        fmt.calendar = cal
        fmt.timeZone = Self.hktTimeZone
        fmt.dateFormat = "yyyy-MM-dd"

        var candidateDates: [String] = []
        let now = Date()
        for offset in 0..<maxLookbackDays {
            guard let d = cal.date(byAdding: .day, value: -offset, to: now) else { continue }
            let wd = cal.component(.weekday, from: d)
            if wd == 1 || wd == 7 { continue } // Skip Sunday / Saturday
            candidateDates.append(fmt.string(from: d))
        }

        var available: [String] = []
        for dateStr in candidateDates {
            if await headExists(url: reportURL(for: dateStr)) {
                available.append(dateStr)
                if available.count >= limit { break }
            }
        }
        return available
    }

    func fetchStockNames(forceRefresh: Bool = false) async -> [String: String] {
        if !forceRefresh,
           !cachedStockNames.isEmpty,
           let fetched = stockNamesFetchedAt,
           Date().timeIntervalSince(fetched) < 6 * 3600 {
            return cachedStockNames
        }
        do {
            let (data, resp) = try await session.data(from: activeStocksURL)
            if let http = resp as? HTTPURLResponse, http.statusCode == 200 {
                let items = try JSONDecoder().decode([ActiveStockItem].self, from: data)
                var map: [String: String] = [:]
                map.reserveCapacity(items.count)
                for item in items {
                    let raw = item.c.trimmingCharacters(in: .whitespacesAndNewlines)
                    let name = item.n.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !raw.isEmpty && !name.isEmpty {
                        let code5 = String(repeating: "0", count: max(0, 5 - raw.count)) + raw
                        map[code5] = name
                    }
                }
                if !map.isEmpty {
                    cachedStockNames = map
                    stockNamesFetchedAt = Date()
                }
            }
        } catch {
            // Keep existing cache if offline/transient error
        }
        return cachedStockNames
    }

    func fetchReport(publishDate: String? = nil, forceRefresh: Bool = false) async throws -> BuybackReportResult {
        if let publishDate {
            return try await fetchReportForExactDate(publishDate, forceRefresh: forceRefresh)
        }

        let dates = await findAvailablePublishDates(limit: 10, maxLookbackDays: 20)
        guard !dates.isEmpty else { throw HKEXServiceError.noRecentReport }

        var lastError: Error = HKEXServiceError.noRecentReport
        for candidateDate in dates {
            do {
                return try await fetchReportForExactDate(candidateDate, forceRefresh: forceRefresh)
            } catch BuybackAnalyzerError.noValidRows,
                    BIFF8Error.emptyWorkbook,
                    HKEXServiceError.reportNotFound,
                    OLE2Error.invalidHeader {
                // Skip 0-row holiday .xls stubs (e.g., SRRPT20261225.xls) or non-OLE2 HTML error stubs and try the next older date.
                lastError = HKEXServiceError.noRecentReport
                continue
            } catch {
                lastError = error
                break
            }
        }
        throw lastError
    }

    private func fetchReportForExactDate(_ targetDate: String, forceRefresh: Bool) async throws -> BuybackReportResult {
        if !forceRefresh, let cached = reportCache[targetDate] {
            return cached
        }

        let url = reportURL(for: targetDate)
        async let namesTask = fetchStockNames(forceRefresh: forceRefresh)
        let (data, resp) = try await session.data(from: url)

        if let http = resp as? HTTPURLResponse {
            if http.statusCode == 404 {
                throw HKEXServiceError.reportNotFound(targetDate)
            }
            guard http.statusCode == 200 else {
                throw HKEXServiceError.httpError(http.statusCode)
            }
        }

        let names = await namesTask
        let result = try BuybackAnalyzer.analyze(
            rawBytes: data,
            publishDate: targetDate,
            sourceURL: url,
            stockNames: names
        )
        reportCache[targetDate] = result
        return result
    }

    func fetchLiveQuotes(codes: [String]) async -> [String: LiveStockQuote] {
        let uniqueCodes = Array(Set(codes)).sorted()
        guard !uniqueCodes.isEmpty else { return [:] }
        var result: [String: LiveStockQuote] = [:]
        let chunkSize = 40
        let gbEnc = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))

        for start in stride(from: 0, to: uniqueCodes.count, by: chunkSize) {
            let slice = uniqueCodes[start..<min(start + chunkSize, uniqueCodes.count)]
            let query = slice.map { "hk\($0)" }.joined(separator: ",")
            guard let url = URL(string: "https://qt.gtimg.cn/q=\(query)") else { continue }
            do {
                let (data, resp) = try await session.data(from: url)
                guard (resp as? HTTPURLResponse)?.statusCode == 200 else { continue }
                let text = String(data: data, encoding: String.Encoding(rawValue: gbEnc))
                    ?? String(data: data, encoding: .utf8)
                    ?? ""
                for line in text.components(separatedBy: "\n") {
                    guard let eqIdx = line.firstIndex(of: "="),
                          line.contains("v_hk") else { continue }
                    let keyPart = String(line[..<eqIdx]).trimmingCharacters(in: .whitespaces)
                    let code = String(keyPart.suffix(5))
                    let valPart = line[line.index(after: eqIdx)...]
                        .trimmingCharacters(in: CharacterSet(charactersIn: "\";\r "))
                    let parts = valPart.components(separatedBy: "~")
                    guard parts.count >= 46,
                          let price = Double(parts[3]), price > 0 else { continue }
                    let prevClose = Double(parts[4])
                    let chgPct = Double(parts[32]) ?? 0.0
                    let hkYi = Double(parts[44])
                    let totalYi = Double(parts[45]) ?? hkYi
                    let quoteCurr = parts.count >= 3 ? parts[parts.count - 3] : "HKD"
                    result[code] = LiveStockQuote(
                        code: code,
                        price: price,
                        prevClose: prevClose,
                        changePct: chgPct,
                        hkMktCapYi: hkYi,
                        totalMktCapYi: totalYi,
                        currency: quoteCurr,
                        quoteTime: parts[30]
                    )
                }
            } catch {
                continue
            }
        }
        return result
    }

    private func headExists(url: URL) async -> Bool {
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        req.timeoutInterval = 8
        do {
            let (_, resp) = try await session.data(for: req)
            return (resp as? HTTPURLResponse)?.statusCode == 200
        } catch {
            return false
        }
    }
}
