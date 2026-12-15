import Foundation
import ImageIO
import Vision

/// Local, editable suggestions only. ReceiptPurchaseInput validates the reviewed values.
enum ReceiptReader {
    static func recognize(_ imageData: Data) async throws -> String {
        try Task.checkCancellation()
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 3000
        ]
        guard imageData.count <= 25_000_000,
              let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 100_000_000 / height,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw PurchaseFlowError.actionable("Choose a smaller, readable photo under 25 MB or paste the receipt text.")
        }
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = [Locale.Language(identifier: "en-US")]
        request.usesLanguageCorrection = false
        let observations: [RecognizedTextObservation]
        do {
            observations = try await request.perform(on: image)
        } catch {
            try Task.checkCancellation()
            throw PurchaseFlowError.actionable("Couldn’t read this photo. Try a clearer one or paste the receipt text.")
        }
        try Task.checkCancellation()

        // Vision often returns price and description columns separately. Rejoin by baseline.
        var rows: [[RecognizedTextObservation]] = []
        for block in observations.sorted(by: { $0.boundingBox.cgRect.midY > $1.boundingBox.cgRect.midY }) {
            let rect = block.boundingBox.cgRect
            if let anchor = rows.last?.first?.boundingBox.cgRect,
               anchor.midY - rect.midY < min(anchor.height, rect.height) * 0.6 {
                rows[rows.count - 1].append(block)
            } else {
                rows.append([block])
            }
        }
        let text = rows.map { row in
            row.sorted { $0.boundingBox.cgRect.minX < $1.boundingBox.cgRect.minX }
                .compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
        }.joined(separator: "\n")
        guard !text.isEmpty, text.utf16.count <= 20_000 else {
            throw PurchaseFlowError.actionable("Crop the photo to a single readable receipt or paste the text.")
        }
        return text
    }

    static func read(_ text: String) throws -> ReceiptReading {
        guard text.utf16.count <= 20_000 else {
            throw PurchaseFlowError.actionable("Keep receipt text under 20,000 characters.")
        }
        guard !ReceiptMoney.hasForeignCurrency(text) else {
            throw PurchaseFlowError.actionable("Only US dollar receipts are supported. Check the currency before continuing.")
        }

        let pricePattern = #/
            (?i)(?:^|[\s:]|(?=\$))
            (\(?[-−]?\s?(?:US\$|USD\s?\$?|\$)?\s?-?)
            ((?:[0-9]{1,3}(?:,[0-9]{3})+|[0-9]+)(?:\.[0-9]{1,2})?|\.[0-9]{1,2})
            (?:\s?USD)?(\)?-?)$
            /#

        func trailingPrice(in line: String) -> (label: String, minor: Int64, negative: Bool)? {
            // Plain integers are often order numbers. Require a decimal point or a currency marker.
            guard let match = line.firstMatch(of: pricePattern),
                  match.2.contains(".") || match.0.contains("$") || match.0.uppercased().contains("USD"),
                  match.1.contains("(") == match.3.contains(")") else { return nil }
            let decimal = String(match.2).replacing(",", with: "")
            guard let amount = try? ReceiptMoney.parseMinor(decimal.hasPrefix(".") ? "0" + decimal : decimal) else { return nil }
            let label = line[..<match.range.lowerBound].trimmingCharacters(in: CharacterSet(charactersIn: " :"))
            return (label, amount, match.1.contains(#/[-−(]/#) || match.3.contains("-"))
        }

        var reading = ReceiptReading()
        var totals = Set<Int64>()
        var dates = Set<String>()
        var subtotal: Int64?
        var skipped = false
        var checkQuantity = false
        var needsLabeledMerchant = false
        let header = #/(?i)^(?:merchant|store|restaurant): *(.+)$/#
        // Treat seven digits anywhere in a proposed title as a possible phone number,
        // even when a prefix, parentheses or OCR spacing separate the digits.
        let metadata = #/
            (?i)^(?:your\ order|order|receipt|invoice|date|check|table|server|phone|tel|item|qty|thank|www|https?|
            address|delivery|deliver\ to|billing|bill\ to|shipping|ship\ to|customer|guest|recipient|contact|e-?mail|
            pickup\ for|pick\ up\ for|account|card|visa|amex|mastercard|discover|credit|debit|payment|currency|zip|postal)\b
            |@|[•*]{2,}|\d{5,}|\d(?:\D*\d){6}|^\+?[\d() -]{7,}$|^\d+\s+.*\b(?:st|street|ave|avenue|rd|road|blvd|boulevard|dr|drive|ln|lane|way|ct|court)\b
            /#
        let privateBlock = #/
            (?i)^(?:ship\ to|deliver\ to|bill\ to|pick\ ?up\ for|delivery|billing|shipping|customer|recipient|guest|address|contact)
            (?:\s+(?:address|name|details|information))?\s*:?\s*$
            /#
        let priceFragment = #/\$|[0-9][.,][0-9]/#
        for row in text.split(whereSeparator: \.isNewline) {
            let line = row.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if line.utf16.count >= 8, let date = purchaseDate(in: line) {
                dates.insert(date)
                continue
            }
            // Names under a shipping or billing header are private, even on a separate line.
            if line.contains(privateBlock) { needsLabeledMerchant = true; continue }
            guard let price = trailingPrice(in: line) else {
                if line.contains(priceFragment) {
                    skipped = true
                } else if let match = line.firstMatch(of: header), match.1.utf16.count <= 200,
                          !match.1.contains(metadata) {
                    reading.merchant = String(match.1)
                } else if !needsLabeledMerchant, reading.merchant == nil, reading.items.isEmpty, totals.isEmpty,
                          line.utf16.count <= 200, line.contains(where: \.isLetter),
                          !line.contains(header), !line.contains(metadata) {
                    reading.merchant = line
                }
                continue
            }
            let name = price.label
            let label = name.lowercased()
            let amount = price.minor
            if label.contains(#/^(?:cash|change|visa|amex|mastercard|discover|credit|debit|paid|payment|tender|card|suggested|you saved)\b/#) {
                continue
            } else if label.contains(#/^(?:total )?(?:discount|coupon|promo|savings)\b/#) {
                reading.discountMinor = (reading.discountMinor ?? 0) + amount
            } else if price.negative {
                skipped = true
            } else if label.contains(#/^(?:sub[ -]?total|items? total)$/#) {
                subtotal = amount
            } else if label.contains(#/^(?:(?:grand|order|final) )?total(?: (?:due|paid|amount|charged))?$|^(?:amount|balance) (?:due|paid|charged)$/#) {
                totals.insert(amount)
            } else if label.contains(#/^(?:(?:state|city|local|sales|estimated|total) )*tax(?:es)?\b/#) {
                reading.taxMinor = (reading.taxMinor ?? 0) + amount
            } else if label.contains(#/^(?:driver )?(?:tip|gratuity)\b/#) {
                reading.tipMinor = (reading.tipMinor ?? 0) + amount
            } else if amount > 0, name.contains(where: \.isLetter), name.utf16.count <= 200 {
                var itemName = name
                var lineTotal = amount
                if let quantity = name.firstMatch(of: #/(?i)^([0-9]{1,3})(?: ?[x×])? /#),
                   let count = Int64(quantity.1), count > 1 {
                    if name.hasSuffix("@") {
                        itemName = name.dropLast().trimmingCharacters(in: .whitespaces)
                        lineTotal = count * amount
                    } else if let unit = trailingPrice(in: name), unit.label.hasSuffix("@"), unit.minor * count == amount {
                        itemName = unit.label.dropLast().trimmingCharacters(in: .whitespaces)
                    } else {
                        checkQuantity = true
                    }
                }
                guard reading.items.count < 100, lineTotal <= ReceiptMoney.maximumMinor else {
                    throw PurchaseFlowError.actionable("Check the prices and include up to 100 items per receipt.")
                }
                reading.items.append(.init(name: itemName, amountMinor: lineTotal))
            } else {
                skipped = true
            }
        }

        guard !reading.items.isEmpty || !totals.isEmpty else {
            throw PurchaseFlowError.actionable("Couldn’t find prices. Include one item and price per line or enter the receipt manually.")
        }
        if dates.count == 1 { reading.date = dates.first }
        if totals.count == 1 { reading.totalMinor = totals.first }
        if reading.date == nil { reading.warnings.append("Check the purchase date.") }
        if skipped { reading.warnings.append("Some prices couldn’t be read. Check for missing items or discounts.") }
        if checkQuantity { reading.warnings.append("Check each quantity. Prices are treated as full line amounts.") }
        if totals.count > 1 { reading.warnings.append("Found different totals. Check the final charge on your receipt.") }
        let sum = reading.items.reduce(Int64(0)) { $0 + $1.amountMinor }
        let expected = sum + (reading.taxMinor ?? 0) + (reading.tipMinor ?? 0) - (reading.discountMinor ?? 0)
        let subtotalMismatch = subtotal.map { $0 != sum } ?? false
        // Never offer to replace a printed figure or to confirm a sum based on an uncertain price.
        reading.allowsCalculatedTotal = totals.isEmpty && !skipped && !checkQuantity && !subtotalMismatch
        if !reading.items.isEmpty, subtotalMismatch || reading.totalMinor.map({ $0 != expected }) == true {
            reading.warnings.append("The original prices didn’t match the printed amounts. Check each price.")
        }
        return reading
    }

    private static func purchaseDate(in line: String) -> String? {
        if let written = line.firstMatch(of: #/\b[A-Za-z]{3,9} [0-9]{1,2},? [0-9]{4}\b/#) {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "MMM d yyyy"
            if let date = formatter.date(from: String(written.0).replacing(",", with: "")) {
                formatter.dateFormat = "yyyy-MM-dd"
                return formatter.string(from: date)
            }
        }
        guard let match = line.firstMatch(of: #/\b([0-9]{1,2}|[0-9]{4})[\/-]([0-9]{1,2})[\/-]([0-9]{4}|[0-9]{1,2})\b/#),
              let first = Int(match.1), let middle = Int(match.2), let last = Int(match.3) else { return nil }
        let date = match.1.count == 4 ? String(format: "%04d-%02d-%02d", first, middle, last)
            : String(format: "%04d-%02d-%02d", last, first, middle)
        return date.prefix(2) != "00" && ReceiptMoney.isValidDate(date) ? date : nil
    }
}
