import CryptoKit
import Foundation

enum BuybackAnalyzerError: LocalizedError {
    case noValidRows

    var errorDescription: String? {
        switch self {
        case .noValidRows: return "官方回購 Excel 內未找到有效的回購交易紀錄。"
        }
    }
}

/// Analyzes parsed HKEX official XLS rows into the exact 6-sheet Chinese monitoring structure.
enum BuybackAnalyzer {
    private static let dateRegex = try! NSRegularExpression(pattern: #"^\d{4}/\d{2}/\d{2}$"#)
    private static let currNumRegex = try! NSRegularExpression(pattern: #"^\s*([A-Za-z]+)\s*([0-9,]+(?:\.[0-9]+)?)\s*$"#)
    private static let numRegex = try! NSRegularExpression(pattern: #"^\s*([0-9,]+(?:\.[0-9]+)?)\s*$"#)

    static func analyze(
        rawBytes: Data,
        publishDate: String,
        sourceURL: URL,
        stockNames: [String: String]
    ) throws -> BuybackReportResult {
        let officialRows = try BIFF8XLSParser.parseFirstSheet(xlsData: rawBytes)
        let sha256 = SHA256.hash(data: rawBytes).map { String(format: "%02x", $0) }.joined()

        // Dynamic "Company" header row detection (row index 2, 4, or any header row)
        let headerRowIndex = officialRows.firstIndex { row in
            guard let first = row.first ?? nil else { return false }
            return first.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("company")
        }

        let isLegacyHeader: Bool? = headerRowIndex.map { hIdx in
            let headerRow = officialRows[hIdx]
            let lastNonEmpty = headerRow.lastIndex { cell in
                !(cell ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            let headerWidth = lastNonEmpty.map { $0 + 1 } ?? 0
            let joinedHeader = headerRow
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .joined(separator: " ")
            return headerWidth > 0 && headerWidth <= 12 && !joinedHeader.contains("treasury") && !joinedHeader.contains("cancellation")
        }

        let startIndex = headerRowIndex.map { $0 + 1 } ?? 0
        var allRecords: [BuybackRecord] = []
        for idx in startIndex..<officialRows.count {
            let row = officialRows[idx]
            guard row.count >= 9 else { continue }
            let codeRaw = (row[1] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let tdateRaw = (row[3] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !codeRaw.isEmpty, codeRaw.allSatisfy(\.isNumber), matches(dateRegex, tdateRaw) else {
                continue
            }

            func col(_ i: Int) -> String {
                guard i < row.count else { return "" }
                return (row[i] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            }

            let companyEn = col(0)
            let code5 = String(repeating: "0", count: max(0, 5 - codeRaw.count)) + codeRaw
            let secType = col(2)
            let shares = parseInt(col(4))

            let (currF, highP) = parseCurrencyNumber(col(5))
            let (currG, rawLowP) = parseCurrencyNumber(col(6))
            let (currH, aggP) = parseCurrencyNumber(col(7))
            let lowP = rawLowP ?? highP
            let currency = !currH.isEmpty ? currH : (!currF.isEmpty ? currF : (!currG.isEmpty ? currG : "HKD"))

            let method = col(8)

            let nonEmptyWidth = row.lastIndex { cell in
                !(cell ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }.map { $0 + 1 } ?? 0
            let isLegacySchema = isLegacyHeader ?? (nonEmptyWidth >= 10 && nonEmptyWidth <= 12)

            let totalRep: Int?
            let forCancel: Int?
            let forTreasury: Int?
            let cumRaw: String
            let pctRaw: Double?

            if isLegacySchema {
                // Pre-2024-06-11 11-column schema (before Treasury Shares reform)
                totalRep = shares
                forCancel = shares
                forTreasury = 0
                cumRaw = col(9)
                pctRaw = parseDouble(col(10))
            } else {
                // Post-2024-06-11 14-column schema
                totalRep = parseInt(col(9))
                forCancel = parseInt(col(10))
                forTreasury = parseInt(col(11))
                cumRaw = col(12)
                pctRaw = parseDouble(col(13))
            }

            let cumInt = parseInt(cumRaw)
            let cumText: String? = cumInt == nil ? (cumRaw.isEmpty ? nil : cumRaw) : nil
            let cumPct: Double? = pctRaw.map { (($0 / 100.0) * 1e10).rounded() / 1e10 }

            let zh = stockNames[code5]
            let matched = (zh != nil && !(zh?.isEmpty ?? true))

            allRecords.append(
                BuybackRecord(
                    rowIndex: idx + 1,
                    companyEn: companyEn,
                    code: code5,
                    nameZh: matched ? zh! : companyEn,
                    nameMatched: matched,
                    secType: secType,
                    tradingDate: tdateRaw,
                    shares: shares,
                    highPrice: highP,
                    lowPrice: lowP,
                    aggregatePrice: aggP,
                    currency: currency,
                    method: method,
                    totalRepurchased: totalRep,
                    forCancellation: forCancel,
                    forTreasury: forTreasury,
                    cumulativeSharesInt: cumInt,
                    cumulativeSharesText: cumText,
                    cumulativePct: cumPct
                )
            )
        }

        guard !allRecords.isEmpty else { throw BuybackAnalyzerError.noValidRows }

        // Date distribution & Target trading date
        var distDict: [String: Int] = [:]
        for r in allRecords {
            distDict[r.tradingDate, default: 0] += 1
        }
        let dateDistribution = distDict.keys.sorted().map { ($0, distDict[$0]!) }
        let targetDateSlash = dateDistribution.last!.0
        let targetDateISO = targetDateSlash.replacingOccurrences(of: "/", with: "-")

        let targetRecords = allRecords.filter { $0.tradingDate == targetDateSlash }
        let lateRecords = allRecords.filter { $0.tradingDate != targetDateSlash }

        let sortedByPct = targetRecords.sorted { a, b in
            let aNil = a.cumulativePct == nil
            let bNil = b.cumulativePct == nil
            if aNil != bNil { return !aNil }
            let ap = a.cumulativePct ?? 0
            let bp = b.cumulativePct ?? 0
            if ap != bp { return ap > bp }
            return a.code < b.code
        }

        let sortedByAmount = targetRecords.sorted { a, b in
            let ra = BuybackFormatter.currencyRank(a.currency)
            let rb = BuybackFormatter.currencyRank(b.currency)
            if ra != rb { return ra < rb }
            let aa = a.aggregatePrice ?? 0
            let ba = b.aggregatePrice ?? 0
            if aa != ba { return aa > ba }
            return a.code < b.code
        }

        let currencies = Set(targetRecords.map(\.currency)).sorted {
            BuybackFormatter.currencyRank($0) < BuybackFormatter.currencyRank($1)
        }
        let currencyTotals: [CurrencySummary] = currencies.map { curr in
            let subset = targetRecords.filter { $0.currency == curr }
            let amt = subset.reduce(0.0) { $0 + ($1.aggregatePrice ?? 0) }
            let sh = subset.reduce(0) { $0 + ($1.shares ?? 0) }
            return CurrencySummary(
                currency: curr,
                count: subset.count,
                uniqueCodes: Set(subset.map(\.code)).count,
                totalAmount: (amt * 100.0).rounded() / 100.0,
                totalShares: sh
            )
        }

        // QA Checks
        let missingZh = targetRecords.filter { !$0.nameMatched }.count
        let highLtLow = targetRecords.filter {
            guard let hi = $0.highPrice, let lo = $0.lowPrice else { return false }
            return hi < lo
        }.count

        var vwapNotes: [String] = []
        for r in targetRecords {
            if let vwap = r.vwap, let hi = r.highPrice, let lo = r.lowPrice {
                let unit = BuybackFormatter.currencyUnitZh(r.currency)
                if vwap > hi + 1e-9 {
                    let diff = vwap - hi
                    vwapNotes.append(
                        "\(r.code)\(r.nameZh)：官方總代價／股數為\(String(format: "%.7f", vwap))\(unit)，" +
                        "較官方最高價\(hi)\(unit)高\(String(format: "%.7f", diff))\(unit)；" +
                        "可能包含交易徵費等，保留官方數據並列為QA例外。"
                    )
                } else if vwap < lo - 1e-9 {
                    let diff = lo - vwap
                    vwapNotes.append(
                        "\(r.code)\(r.nameZh)：官方總代價／股數為\(String(format: "%.7f", vwap))\(unit)，" +
                        "較官方最低價\(lo)\(unit)低\(String(format: "%.7f", diff))\(unit)；保留官方數據並列為QA例外。"
                    )
                }
            }
        }

        var checkable = 0
        var failed = 0
        var blank = 0
        for r in targetRecords {
            if let c = r.forCancellation, let t = r.forTreasury, let tot = r.totalRepurchased {
                checkable += 1
                if c + t != tot { failed += 1 }
            } else {
                blank += 1
            }
        }

        let pctAnomaly = targetRecords.filter {
            guard let p = $0.cumulativePct else { return false }
            return p < 0 || p > 1.0
        }.count

        let qa = BuybackQAReport(
            missingZhNames: missingZh,
            highLtLowErrors: highLtLow,
            vwapExceptionCount: vwapNotes.count,
            vwapExceptionNotes: vwapNotes.isEmpty ? "無" : vwapNotes.joined(separator: "；"),
            cancelTreasuryFailed: failed,
            cancelTreasuryCheckable: checkable,
            cancelTreasuryBlank: blank,
            pctFormatAnomaly: pctAnomaly
        )

        return BuybackReportResult(
            publishDate: publishDate,
            targetTradingDate: targetDateISO,
            sourceURL: sourceURL,
            rawBytes: rawBytes,
            sha256: sha256,
            officialRows: officialRows,
            allRecords: allRecords,
            targetRecords: targetRecords,
            lateRecords: lateRecords,
            sortedByPct: sortedByPct,
            sortedByAmount: sortedByAmount,
            dateDistribution: dateDistribution,
            currencyTotals: currencyTotals,
            qa: qa
        )
    }

    private static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, range: range) != nil
    }

    private static func parseInt(_ raw: String) -> Int? {
        let s = raw.replacingOccurrences(of: ",", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, s != "-" else { return nil }
        if let i = Int(s) { return i }
        if let d = Double(s), d.rounded() == d { return Int(d) }
        return nil
    }

    private static func parseDouble(_ raw: String) -> Double? {
        let s = raw.replacingOccurrences(of: ",", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, s != "-" else { return nil }
        return Double(s)
    }

    private static func parseCurrencyNumber(_ raw: String) -> (String, Double?) {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, s != "-" else { return ("", nil) }
        let nsRange = NSRange(s.startIndex..<s.endIndex, in: s)
        if let m = currNumRegex.firstMatch(in: s, range: nsRange),
           let r1 = Range(m.range(at: 1), in: s),
           let r2 = Range(m.range(at: 2), in: s) {
            let curr = String(s[r1]).uppercased()
            let numStr = String(s[r2]).replacingOccurrences(of: ",", with: "")
            return (curr, Double(numStr))
        }
        if let m = numRegex.firstMatch(in: s, range: nsRange),
           let r1 = Range(m.range(at: 1), in: s) {
            let numStr = String(s[r1]).replacingOccurrences(of: ",", with: "")
            return ("", Double(numStr))
        }
        return ("", nil)
    }
}
