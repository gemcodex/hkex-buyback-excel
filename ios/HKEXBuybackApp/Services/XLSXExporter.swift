import Foundation

/// Pure Swift OOXML (.xlsx) generator producing the exact 6-sheet HKEX Chinese buyback workbook.
/// Zero external dependencies; opens natively in Microsoft Excel, Apple Numbers, and Google Sheets.
enum XLSXExporter {
    private static let analysisHeaders = [
        "累計回購佔授權決議日已發行股本比例",
        "五位文字股號",
        "官方核實繁體中文公司名稱",
        "回購總代價原幣",
        "回購股數",
        "最高價",
        "最低價",
        "幣種",
        "方式",
        "擬註銷",
        "庫存股",
        "授權下累計回購股數",
        "證券類別",
    ]

    private static let analysisColWidths: [Double] = [
        18, 12, 24, 16, 16, 11, 11, 9, 14, 16, 16, 16, 12
    ]

    private static let officialColWidths: [Double] = [
        46, 10, 10, 14, 18, 18, 18, 18, 18, 18, 18, 18, 18, 18
    ]

    // Cell style indices matching stylesXML() below:
    // 0: Default
    // 1: Title (Arial 14 bold #1F1F1F)
    // 2: Subtitle (Arial 10 #666666)
    // 3: Header Navy Centered Wrap (Arial 10 bold #FFFFFF, fill #1F4E78)
    // 4: Percent 0.0000% right + thin gray top/bottom
    // 5: Text @ center + thin gray top/bottom
    // 6: Text General left + thin gray top/bottom
    // 7: Integer #,##0 right + thin gray top/bottom
    // 8: Price #,##0.00 right + thin gray top/bottom
    // 9: Text General center + thin gray top/bottom
    // 10: Raw Header (Arial 9 bold #FFFFFF, fill #1F4E78, wrap)
    // 11: Raw Data (Arial 9 #1F1F1F)
    // 12: Plain Arial 10 center
    // 13: Plain Arial 10 left wrap
    // 14: Plain Arial 10 left

    static func export(report: BuybackReportResult) -> Data {
        let sheet1 = buildAnalysisSheetXML(
            title: "HKEX主板股份回購｜完整回購資料",
            report: report,
            records: report.targetRecords
        )
        let sheet2 = buildAnalysisSheetXML(
            title: "HKEX主板股份回購｜按累計回購比例排序",
            report: report,
            records: report.sortedByPct
        )
        let sheet3 = buildAnalysisSheetXML(
            title: "HKEX主板股份回購｜按原幣回購金額排序",
            report: report,
            records: report.sortedByAmount
        )
        let sheet4 = buildOfficialRawSheetXML(rows: report.officialRows)
        let sheet5 = buildFieldMappingSheetXML(report: report)
        let sheet6 = buildSourceInfoSheetXML(report: report)

        let entries: [(String, Data)] = [
            ("[Content_Types].xml", Data(contentTypesXML().utf8)),
            ("_rels/.rels", Data(rootRelsXML().utf8)),
            ("xl/workbook.xml", Data(workbookXML().utf8)),
            ("xl/_rels/workbook.xml.rels", Data(workbookRelsXML().utf8)),
            ("xl/styles.xml", Data(stylesXML().utf8)),
            ("xl/worksheets/sheet1.xml", Data(sheet1.utf8)),
            ("xl/worksheets/sheet2.xml", Data(sheet2.utf8)),
            ("xl/worksheets/sheet3.xml", Data(sheet3.utf8)),
            ("xl/worksheets/sheet4.xml", Data(sheet4.utf8)),
            ("xl/worksheets/sheet5.xml", Data(sheet5.utf8)),
            ("xl/worksheets/sheet6.xml", Data(sheet6.utf8)),
        ]
        return SimpleZipWriter.archive(entries: entries)
    }

    static func exportToTemporaryFile(report: BuybackReportResult) throws -> URL {
        let data = export(report: report)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("HKEXBuybackExports", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(report.xlsxFilename)
        try data.write(to: url, options: .atomic)
        return url
    }

    static func exportRawXLSToTemporaryFile(report: BuybackReportResult) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("HKEXBuybackExports", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(report.xlsFilename)
        try report.rawBytes.write(to: url, options: .atomic)
        return url
    }

    // MARK: - Worksheet XML Builders

    private static func buildAnalysisSheetXML(
        title: String,
        report: BuybackReportResult,
        records: [BuybackRecord]
    ) -> String {
        var xml = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
        <sheetViews>
          <sheetView showGridLines="0" workbookViewId="0">
            <pane xSplit="3" ySplit="5" topLeftCell="D6" activePane="bottomRight" state="frozen"/>
          </sheetView>
        </sheetViews>
        <cols>
        """
        for (i, w) in analysisColWidths.enumerated() {
            xml += "<col min=\"\(i + 1)\" max=\"\(i + 1)\" width=\"\(w)\" customWidth=\"1\"/>"
        }
        xml += "</cols><sheetData>"

        // Row 2: Title
        xml += "<row r=\"2\">\(strCell("A2", title, style: 1))</row>"
        // Row 3: Subtitle
        let subtitle = "登載日：\(report.publishDate)\u{3000}目標交易日：\(report.targetTradingDate)\u{3000}紀錄：\(records.count)筆"
        xml += "<row r=\"3\">\(strCell("A3", subtitle, style: 2))</row>"

        // Row 5: Header
        xml += "<row r=\"5\" ht=\"44\" customHeight=\"1\">"
        for (i, h) in analysisHeaders.enumerated() {
            xml += strCell("\(colLetter(i + 1))5", h, style: 3)
        }
        xml += "</row>"

        // Row 6+: Data rows
        for (offset, rec) in records.enumerated() {
            let r = 6 + offset
            xml += "<row r=\"\(r)\">"
            if let pct = rec.cumulativePct {
                xml += numCell("A\(r)", pct, style: 4)
            } else {
                xml += emptyCell("A\(r)", style: 4)
            }
            xml += strCell("B\(r)", rec.code, style: 5)
            xml += strCell("C\(r)", rec.nameZh, style: 6)
            if let agg = rec.aggregatePrice {
                xml += numCell("D\(r)", agg, style: 7)
            } else {
                xml += emptyCell("D\(r)", style: 7)
            }
            if let sh = rec.shares {
                xml += numCell("E\(r)", Double(sh), style: 7)
            } else {
                xml += emptyCell("E\(r)", style: 7)
            }
            if let hi = rec.highPrice {
                xml += numCell("F\(r)", hi, style: 8)
            } else {
                xml += emptyCell("F\(r)", style: 8)
            }
            if let lo = rec.lowPrice {
                xml += numCell("G\(r)", lo, style: 8)
            } else {
                xml += emptyCell("G\(r)", style: 8)
            }
            xml += strCell("H\(r)", rec.currency, style: 9)
            xml += strCell("I\(r)", rec.method, style: 9)
            if let c = rec.forCancellation {
                xml += numCell("J\(r)", Double(c), style: 7)
            } else {
                xml += emptyCell("J\(r)", style: 7)
            }
            if let t = rec.forTreasury {
                xml += numCell("K\(r)", Double(t), style: 7)
            } else {
                xml += emptyCell("K\(r)", style: 7)
            }
            if let cumInt = rec.cumulativeSharesInt {
                xml += numCell("L\(r)", Double(cumInt), style: 7)
            } else if let cumTxt = rec.cumulativeSharesText {
                xml += strCell("L\(r)", cumTxt, style: 9)
            } else {
                xml += emptyCell("L\(r)", style: 7)
            }
            xml += strCell("M\(r)", rec.secType, style: 9)
            xml += "</row>"
        }

        xml += "</sheetData></worksheet>"
        return xml
    }

    private static func buildOfficialRawSheetXML(rows: [[String?]]) -> String {
        var xml = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
        <sheetViews>
          <sheetView showGridLines="0" workbookViewId="0">
            <pane ySplit="5" topLeftCell="A6" activePane="bottomLeft" state="frozen"/>
          </sheetView>
        </sheetViews>
        <cols>
        """
        for (i, w) in officialColWidths.enumerated() {
            xml += "<col min=\"\(i + 1)\" max=\"\(i + 1)\" width=\"\(w)\" customWidth=\"1\"/>"
        }
        xml += "</cols><sheetData>"

        for (rIdx, row) in rows.enumerated() {
            let r = rIdx + 1
            let isHeader = (r == 5)
            let hasContent = row.contains { $0 != nil && !($0?.isEmpty ?? true) }
            if !hasContent && !isHeader { continue }
            xml += isHeader ? "<row r=\"\(r)\" ht=\"95\" customHeight=\"1\">" : "<row r=\"\(r)\">"
            for (cIdx, val) in row.enumerated() {
                guard let val, !val.isEmpty else {
                    if isHeader {
                        xml += emptyCell("\(colLetter(cIdx + 1))\(r)", style: 10)
                    }
                    continue
                }
                xml += strCell("\(colLetter(cIdx + 1))\(r)", val, style: isHeader ? 10 : 11)
            }
            xml += "</row>"
        }
        xml += "</sheetData></worksheet>"
        return xml
    }

    private static func buildFieldMappingSheetXML(report: BuybackReportResult) -> String {
        let gapNote = report.qa.missingZhNames == 0
            ? "未匹配時保留英文；本輪未有缺口"
            : "未匹配時保留英文；本輪缺口\(report.qa.missingZhNames)筆"
        let rows: [(String, String, String, String)] = [
            ("A", "累計回購佔授權決議日已發行股本比例", "N欄", "官方百分比除以100後以百分比格式顯示"),
            ("B", "五位文字股號", "B欄", "固定五位文字股號"),
            ("C", "官方核實繁體中文公司名稱", "官方繁中證券名單", gapNote),
            ("D", "回購總代價原幣", "H欄", "按原幣保存精度；畫面以整數千位分隔顯示"),
            ("E", "回購股數", "E欄", "當筆回購股數，不按股號去重"),
            ("F", "最高價", "F欄", "原幣每股最高價（畫面固定顯示兩位小數，保留底層精度）"),
            ("G", "最低價", "G欄", "原幣每股最低價（畫面固定顯示兩位小數，保留底層精度）"),
            ("H", "幣種", "F／G／H欄貨幣前綴", "HKD、RMB或其他原幣"),
            ("I", "方式", "I欄", "官方回購方式"),
            ("J", "擬註銷", "K欄", "多筆同公司同幣種時，官方只在最後一筆顯示彙總"),
            ("K", "庫存股", "L欄", "多筆同公司同幣種時，官方只在最後一筆顯示彙總"),
            ("L", "授權下累計回購股數", "M欄", "授權下累計回購股數"),
            ("M", "證券類別", "C欄", "證券類別"),
        ]

        var xml = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
        <sheetViews>
          <sheetView showGridLines="0" workbookViewId="0">
            <pane ySplit="5" topLeftCell="A6" activePane="bottomLeft" state="frozen"/>
          </sheetView>
        </sheetViews>
        <cols>
          <col min="1" max="1" width="12" customWidth="1"/>
          <col min="2" max="2" width="30" customWidth="1"/>
          <col min="3" max="3" width="27" customWidth="1"/>
          <col min="4" max="4" width="58" customWidth="1"/>
        </cols>
        <sheetData>
          <row r="2">\(strCell("A2", "欄位翻譯對照", style: 1))</row>
          <row r="5">
            \(strCell("A5", "分析欄", style: 3))
            \(strCell("B5", "中文欄名", style: 3))
            \(strCell("C5", "官方原始欄／口徑", style: 3))
            \(strCell("D5", "說明", style: 3))
          </row>
        """
        for (i, item) in rows.enumerated() {
            let r = 6 + i
            xml += "<row r=\"\(r)\">"
            xml += strCell("A\(r)", item.0, style: 12)
            xml += strCell("B\(r)", item.1, style: 14)
            xml += strCell("C\(r)", item.2, style: 14)
            xml += strCell("D\(r)", item.3, style: 13)
            xml += "</row>"
        }
        xml += "</sheetData></worksheet>"
        return xml
    }

    private static func buildSourceInfoSheetXML(report: BuybackReportResult) -> String {
        let distJSON = "{" + report.dateDistribution.map { "\"\($0.date)\":\($0.count)" }.joined(separator: ",") + "}"
        var items: [(String, Any)] = [
            ("官方來源", report.sourceURL.absoluteString),
            ("登載日", report.publishDate),
            ("目標交易日", report.targetTradingDate),
            ("官方原始檔大小（bytes）", report.rawBytes.count),
            ("官方原始檔SHA256", report.sha256),
            ("官方全部資料列", report.allRecords.count),
            ("目標交易日紀錄", report.targetRecords.count),
            ("目標交易日唯一股號", report.targetUniqueCodes),
            ("補報紀錄", report.lateRecords.count),
            ("日期分布", distJSON),
        ]
        for s in report.currencyTotals {
            items.append(("\(s.currency)回購總代價", s.totalAmount))
            items.append(("\(s.currency)回購股數", s.totalShares))
        }
        let extraItems: [(String, Any)] = [
            ("繁中名稱缺口", report.qa.missingZhNames),
            ("最高價≥最低價異常", report.qa.highLtLowErrors),
            ("VWAP範圍例外", report.qa.vwapExceptionCount),
            ("VWAP例外說明", report.qa.vwapExceptionNotes),
            ("註銷＋庫存核對失敗", report.qa.cancelTreasuryFailed),
            ("註銷＋庫存可核對紀錄", report.qa.cancelTreasuryCheckable),
            ("註銷／庫存空白紀錄", report.qa.cancelTreasuryBlank),
            ("百分比格式異常", report.qa.pctFormatAnomaly),
            ("分析表欄數", "A:M共13欄；N/O永久取消"),
            ("補報處理", "官方原始資料完整保留；前三張分析表只納入目標交易日。"),
        ]
        items.append(contentsOf: extraItems)

        var xml = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
        <sheetViews>
          <sheetView showGridLines="0" workbookViewId="0">
            <pane ySplit="5" topLeftCell="A6" activePane="bottomLeft" state="frozen"/>
          </sheetView>
        </sheetViews>
        <cols>
          <col min="1" max="1" width="28" customWidth="1"/>
          <col min="2" max="2" width="92" customWidth="1"/>
        </cols>
        <sheetData>
          <row r="2">\(strCell("A2", "來源與說明", style: 1))</row>
          <row r="5">
            \(strCell("A5", "項目", style: 3))
            \(strCell("B5", "內容", style: 3))
          </row>
        """
        for (i, item) in items.enumerated() {
            let r = 6 + i
            xml += "<row r=\"\(r)\">"
            xml += strCell("A\(r)", item.0, style: 14)
            if let num = item.1 as? Int {
                xml += numCell("B\(r)", Double(num), style: 13)
            } else if let dbl = item.1 as? Double {
                xml += numCell("B\(r)", dbl, style: 13)
            } else {
                xml += strCell("B\(r)", String(describing: item.1), style: 13)
            }
            xml += "</row>"
        }
        xml += "</sheetData></worksheet>"
        return xml
    }

    // MARK: - OOXML Boilerplate

    private static func contentTypesXML() -> String {
        """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
          <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
          <Default Extension="xml" ContentType="application/xml"/>
          <Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>
          <Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>
          <Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>
          <Override PartName="/xl/worksheets/sheet2.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>
          <Override PartName="/xl/worksheets/sheet3.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>
          <Override PartName="/xl/worksheets/sheet4.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>
          <Override PartName="/xl/worksheets/sheet5.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>
          <Override PartName="/xl/worksheets/sheet6.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>
        </Types>
        """
    }

    private static func rootRelsXML() -> String {
        """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>
        </Relationships>
        """
    }

    private static func workbookXML() -> String {
        """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
          <sheets>
            <sheet name="完整回購資料" sheetId="1" r:id="rId1"/>
            <sheet name="按累計比例排序" sheetId="2" r:id="rId2"/>
            <sheet name="按原幣回購金額排序" sheetId="3" r:id="rId3"/>
            <sheet name="官方原始欄位" sheetId="4" r:id="rId4"/>
            <sheet name="欄位翻譯對照" sheetId="5" r:id="rId5"/>
            <sheet name="來源與說明" sheetId="6" r:id="rId6"/>
          </sheets>
        </workbook>
        """
    }

    private static func workbookRelsXML() -> String {
        """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>
          <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet2.xml"/>
          <Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet3.xml"/>
          <Relationship Id="rId4" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet4.xml"/>
          <Relationship Id="rId5" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet5.xml"/>
          <Relationship Id="rId6" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet6.xml"/>
          <Relationship Id="rId7" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>
        </Relationships>
        """
    }

    private static func stylesXML() -> String {
        """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
          <numFmts count="3">
            <numFmt numFmtId="164" formatCode="0.0000%"/>
            <numFmt numFmtId="165" formatCode="#,##0"/>
            <numFmt numFmtId="166" formatCode="#,##0.00"/>
          </numFmts>
          <fonts count="6">
            <font><sz val="10"/><color rgb="FF1F1F1F"/><name val="Arial"/></font>
            <font><b/><sz val="14"/><color rgb="FF1F1F1F"/><name val="Arial"/></font>
            <font><sz val="10"/><color rgb="FF666666"/><name val="Arial"/></font>
            <font><b/><sz val="10"/><color rgb="FFFFFFFF"/><name val="Arial"/></font>
            <font><b/><sz val="9"/><color rgb="FFFFFFFF"/><name val="Arial"/></font>
            <font><sz val="9"/><color rgb="FF1F1F1F"/><name val="Arial"/></font>
          </fonts>
          <fills count="3">
            <fill><patternFill patternType="none"/></fill>
            <fill><patternFill patternType="gray125"/></fill>
            <fill><patternFill patternType="solid"><fgColor rgb="FF1F4E78"/><bgColor rgb="FF1F4E78"/></patternFill></fill>
          </fills>
          <borders count="3">
            <border><left/><right/><top/><bottom/><diagonal/></border>
            <border>
              <left/><right/>
              <top style="thin"><color rgb="FFD9D9D9"/></top>
              <bottom style="thin"><color rgb="FFD9D9D9"/></bottom>
              <diagonal/>
            </border>
            <border>
              <left/><right/>
              <top style="thin"><color rgb="FF1F4E78"/></top>
              <bottom style="thin"><color rgb="FF1F4E78"/></bottom>
              <diagonal/>
            </border>
          </borders>
          <cellStyleXfs count="1">
            <xf numFmtId="0" fontId="0" fillId="0" borderId="0"/>
          </cellStyleXfs>
          <cellXfs count="15">
            <xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>
            <xf numFmtId="0" fontId="1" fillId="0" borderId="0" xfId="0" applyFont="1"/>
            <xf numFmtId="0" fontId="2" fillId="0" borderId="0" xfId="0" applyFont="1"/>
            <xf numFmtId="0" fontId="3" fillId="2" borderId="2" xfId="0" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1"><alignment horizontal="center" vertical="center" wrapText="1"/></xf>
            <xf numFmtId="164" fontId="0" fillId="0" borderId="1" xfId="0" applyNumberFormat="1" applyFont="1" applyBorder="1" applyAlignment="1"><alignment horizontal="right" vertical="center"/></xf>
            <xf numFmtId="49" fontId="0" fillId="0" borderId="1" xfId="0" applyNumberFormat="1" applyFont="1" applyBorder="1" applyAlignment="1"><alignment horizontal="center" vertical="center"/></xf>
            <xf numFmtId="0" fontId="0" fillId="0" borderId="1" xfId="0" applyFont="1" applyBorder="1" applyAlignment="1"><alignment vertical="center"/></xf>
            <xf numFmtId="165" fontId="0" fillId="0" borderId="1" xfId="0" applyNumberFormat="1" applyFont="1" applyBorder="1" applyAlignment="1"><alignment horizontal="right" vertical="center"/></xf>
            <xf numFmtId="166" fontId="0" fillId="0" borderId="1" xfId="0" applyNumberFormat="1" applyFont="1" applyBorder="1" applyAlignment="1"><alignment horizontal="right" vertical="center"/></xf>
            <xf numFmtId="0" fontId="0" fillId="0" borderId="1" xfId="0" applyFont="1" applyBorder="1" applyAlignment="1"><alignment horizontal="center" vertical="center"/></xf>
            <xf numFmtId="0" fontId="4" fillId="2" borderId="0" xfId="0" applyFont="1" applyFill="1" applyAlignment="1"><alignment horizontal="center" vertical="center" wrapText="1"/></xf>
            <xf numFmtId="0" fontId="5" fillId="0" borderId="0" xfId="0" applyFont="1"/>
            <xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0" applyFont="1" applyAlignment="1"><alignment horizontal="center"/></xf>
            <xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0" applyFont="1" applyAlignment="1"><alignment wrapText="1"/></xf>
            <xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0" applyFont="1"/>
          </cellXfs>
        </styleSheet>
        """
    }

    // MARK: - Cell Helpers

    private static func colLetter(_ index: Int) -> String {
        var n = index
        var out = ""
        while n > 0 {
            let rem = (n - 1) % 26
            out = String(UnicodeScalar(65 + rem)!) + out
            n = (n - 1) / 26
        }
        return out
    }

    private static func strCell(_ ref: String, _ text: String, style: Int) -> String {
        "<c r=\"\(ref)\" s=\"\(style)\" t=\"inlineStr\"><is><t xml:space=\"preserve\">\(escapeXML(text))</t></is></c>"
    }

    private static func numCell(_ ref: String, _ value: Double, style: Int) -> String {
        let formatted: String
        if value.rounded() == value && abs(value) < 1e15 {
            formatted = String(Int64(value.rounded()))
        } else {
            formatted = String(value)
        }
        return "<c r=\"\(ref)\" s=\"\(style)\"><v>\(formatted)</v></c>"
    }

    private static func emptyCell(_ ref: String, style: Int) -> String {
        "<c r=\"\(ref)\" s=\"\(style)\"/>"
    }

    private static func escapeXML(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for ch in text.unicodeScalars {
            switch ch.value {
            case 0x26: out += "&amp;"
            case 0x3C: out += "&lt;"
            case 0x3E: out += "&gt;"
            case 0x22: out += "&quot;"
            case 0x27: out += "&apos;"
            case 0x09, 0x0A, 0x0D: out.unicodeScalars.append(ch)
            case 0x00...0x1F: continue // Strip invalid XML 1.0 control chars
            default: out.unicodeScalars.append(ch)
            }
        }
        return out
    }
}

/// Minimal standards-compliant PKZIP Store writer (method 0 + IEEE CRC32 + UTF-8 flag).
private enum SimpleZipWriter {
    private static let crcTable: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data {
            let idx = Int((crc ^ UInt32(byte)) & 0xFF)
            crc = crcTable[idx] ^ (crc >> 8)
        }
        return crc ^ 0xFFFFFFFF
    }

    static func archive(entries: [(String, Data)]) -> Data {
        var body = Data()
        var centralDir = Data()
        var offsets: [UInt32] = []

        for (name, content) in entries {
            let nameData = Data(name.utf8)
            let crc = crc32(content)
            let size = UInt32(content.count)
            offsets.append(UInt32(body.count))

            // Local File Header
            body.appendLE(UInt32(0x04034B50))
            body.appendLE(UInt16(20))       // version needed
            body.appendLE(UInt16(0x0800))   // UTF-8 filename flag
            body.appendLE(UInt16(0))        // method: Store
            body.appendLE(UInt16(0))        // mod time
            body.appendLE(UInt16(0x5421))   // mod date
            body.appendLE(crc)
            body.appendLE(size)
            body.appendLE(size)
            body.appendLE(UInt16(nameData.count))
            body.appendLE(UInt16(0))
            body.append(nameData)
            body.append(content)
        }

        let cdOffset = UInt32(body.count)
        for (i, (name, content)) in entries.enumerated() {
            let nameData = Data(name.utf8)
            let crc = crc32(content)
            let size = UInt32(content.count)

            // Central Directory Header
            centralDir.appendLE(UInt32(0x02014B50))
            centralDir.appendLE(UInt16(20))
            centralDir.appendLE(UInt16(20))
            centralDir.appendLE(UInt16(0x0800))
            centralDir.appendLE(UInt16(0))
            centralDir.appendLE(UInt16(0))
            centralDir.appendLE(UInt16(0x5421))
            centralDir.appendLE(crc)
            centralDir.appendLE(size)
            centralDir.appendLE(size)
            centralDir.appendLE(UInt16(nameData.count))
            centralDir.appendLE(UInt16(0))
            centralDir.appendLE(UInt16(0))
            centralDir.appendLE(UInt16(0))
            centralDir.appendLE(UInt16(0))
            centralDir.appendLE(UInt32(0))
            centralDir.appendLE(offsets[i])
            centralDir.append(nameData)
        }

        var result = Data()
        result.append(body)
        result.append(centralDir)

        // End of Central Directory Record
        result.appendLE(UInt32(0x06054B50))
        result.appendLE(UInt16(0))
        result.appendLE(UInt16(0))
        result.appendLE(UInt16(entries.count))
        result.appendLE(UInt16(entries.count))
        result.appendLE(UInt32(centralDir.count))
        result.appendLE(cdOffset)
        result.appendLE(UInt16(0))
        return result
    }
}

private extension Data {
    mutating func appendLE(_ value: UInt16) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ value: UInt32) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }
}
