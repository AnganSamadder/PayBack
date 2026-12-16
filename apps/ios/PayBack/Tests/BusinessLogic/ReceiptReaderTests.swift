import XCTest
@testable import PayBack

final class ReceiptReaderTests: XCTestCase {
    func testPrintedTotalAndAdjustmentsRoundTripIntoReviewedInput() throws {
        let text = """
        Marigold Kitchen
        12/12/2026 7:25 PM
        Tacos $18.75
        Ramen $16.50
        Dumplings $9.25
        Tea $5.00
        Subtotal $49.50
        Tax $4.39
        Tip $9.00
        Discount -$3.00
        Total $59.89
        VISA ending 0123 $59.89
        """
        let result = try ReceiptReader.read(text)
        XCTAssertEqual(result.merchant, "Marigold Kitchen")
        XCTAssertEqual(result.date, "2026-12-12")
        XCTAssertEqual(result.items.map(\.name), ["Tacos", "Ramen", "Dumplings", "Tea"])
        XCTAssertEqual(result.items.map(\.amountMinor), [1875, 1650, 925, 500])
        XCTAssertEqual(result.taxMinor, 439)
        XCTAssertEqual(result.tipMinor, 900)
        XCTAssertEqual(result.discountMinor, 300)
        XCTAssertEqual(result.totalMinor, 5989)
        XCTAssertFalse(result.allowsCalculatedTotal)
        XCTAssertTrue(result.warnings.isEmpty, "\(result.warnings)")
        _ = try ReceiptPurchaseInput(merchant: XCTUnwrap(result.merchant), date: XCTUnwrap(result.date),
            amountMinor: XCTUnwrap(result.totalMinor), receiptText: text, items: result.items,
            taxMinor: XCTUnwrap(result.taxMinor), tipMinor: XCTUnwrap(result.tipMinor),
            discountMinor: XCTUnwrap(result.discountMinor))
    }

    func testOrderUsesExtendedAmountsAndExplicitUnitPricesOnce() throws {
        let result = try ReceiptReader.read("""
        Order confirmation #100
        Merchant: Corner Cafe
        Order date: 2026-12-01
        2 x Bagels @ $2.50 $5.00
        3x Tea @ $1.25
        Coffee 1,000.50
        Sales tax (8%) 80.74
        Gratuity $10
        Coupon ($2.00)
        Grand total: USD 1,097.99
        Cash 1,100.00
        Change 2.01
        """)
        XCTAssertEqual(result.merchant, "Corner Cafe")
        XCTAssertEqual(result.date, "2026-12-01")
        XCTAssertEqual(result.items.map(\.amountMinor), [500, 375, 100050])
        XCTAssertEqual(result.totalMinor, 109799)
        XCTAssertEqual(result.warnings, [])
    }

    func testAmbiguousQuantityKeepsPrintedAmountAndWarns() throws {
        let result = try ReceiptReader.read("Cafe\n2026-09-09\n2 × Tea $5.00\nTotal $5.00")
        XCTAssertEqual(result.items.map(\.amountMinor), [500])
        XCTAssertTrue(result.warnings.contains { $0.localizedCaseInsensitiveContains("quantity") })
    }

    func testOrderWithWrittenMonthRepeatedItemsAndFractionalTax() throws {
        let result = try ReceiptReader.read("""
        Your order
        Restaurant: Corner Cafe
        December 7, 2026
        Bagel $2
        Bagel $2
        Tax $.35
        Order total USD $4.35
        """)
        XCTAssertEqual(result.merchant, "Corner Cafe")
        XCTAssertEqual(result.date, "2026-12-07")
        XCTAssertEqual(result.items.map(\.name), ["Bagel", "Bagel"])
        XCTAssertEqual(Set(result.items.map(\.id)).count, 2)
        XCTAssertEqual(result.taxMinor, 35)
        XCTAssertEqual(result.totalMinor, 435)
        XCTAssertTrue(result.warnings.isEmpty)
    }

    func testDoesNotInventDateTotalOrDropMismatch() throws {
        let missing = try ReceiptReader.read("Cafe\n02/29/2025\nMilk $2.00\nSubtotal $2.00")
        XCTAssertNil(missing.date)
        XCTAssertNil(missing.totalMinor)
        XCTAssertFalse(missing.warnings.isEmpty)
        let mismatch = try ReceiptReader.read("Cafe\n2026-10-05\nMilk $2.00\nTotal $3.00")
        XCTAssertEqual(mismatch.totalMinor, 300)
        XCTAssertFalse(mismatch.warnings.isEmpty)
        let conflict = try ReceiptReader.read("Cafe\nMilk $2.00\nTotal $2.00\nTotal $3.00")
        XCTAssertNil(conflict.totalMinor)
    }

    func testDistinguishesMissingTotalFromConflictingOrUnreadablePrices() throws {
        let order = "Cafe\n2026-12-12\nTacos $18.75\nTea $5.00\nSubtotal $23.75\nTax $2.00"
        let missing = try ReceiptReader.read(order)
        XCTAssertNil(missing.totalMinor)
        XCTAssertTrue(missing.allowsCalculatedTotal)
        XCTAssertTrue(missing.warnings.isEmpty, "Leave the missing total to the editable total field.")
        let conflicting = try ReceiptReader.read(order + "\nTotal $25.75\nTotal $30.75")
        XCTAssertNil(conflicting.totalMinor)
        XCTAssertFalse(conflicting.allowsCalculatedTotal)
        XCTAssertTrue(conflicting.warnings.contains { $0.contains("different totals") })
        let unreadable = try ReceiptReader.read(order + "\nMuffin $2.999")
        XCTAssertNil(unreadable.totalMinor)
        XCTAssertFalse(unreadable.allowsCalculatedTotal)
        XCTAssertTrue(unreadable.warnings.contains { $0.contains("missing items") })
        let wrongSubtotal = try ReceiptReader.read(order.replacingOccurrences(of: "23.75", with: "25.75"))
        XCTAssertFalse(wrongSubtotal.allowsCalculatedTotal)
    }

    func testMalformedAndNegativePricesAreNeverReinterpretedAsItems() throws {
        let result = try ReceiptReader.read("""
        Store
        2026-09-09
        Return -$2.01
        Apples $2.999
        Eggs 1,50
        Milk $4.00
        Total $4.00
        """)
        XCTAssertEqual(result.items.map(\.name), ["Milk"])
        XCTAssertFalse(result.warnings.isEmpty)
    }

    func testUnsupportedCurrencyUnreadableAndOversizedInput() {
        for text in ["", "No prices", "Tea €3.00", "Total CAD 4.00", "Tea £5.00", "Tea SEK 30.00",
                     "Tea BDT 60.00", "Tea $1.00\nTotal 1.00 EUR", "Tea CA$1.00", String(repeating: "x", count: 20_001)] {
            XCTAssertThrowsError(try ReceiptReader.read(text), String(text.prefix(30)))
        }
        XCTAssertThrowsError(try ReceiptReader.read(String(repeating: "Tea $1.00\n", count: 101)))
    }

    func testDeclaredCurrencyDoesNotNeedToBeNextToThePrice() throws {
        for line in ["Currency: SEK", "currency = bdt", "Currency NZD", "Montant en €", "SEK", "CAD $30.00",
                     "Amounts in CAD", "All prices in EUR including tax", "Paid in GBP", "All amounts in SEK"] {
            XCTAssertThrowsError(try ReceiptReader.read("Cafe\n\(line)\nTea 30.00\nTotal 30.00"), line)
        }
        let receipt = try ReceiptReader.read("Corner Cafe\nCurrency: USD\nTea US$3.00\nTotal USD 3.00")
        XCTAssertEqual(receipt.totalMinor, 300)
        XCTAssertEqual(receipt.merchant, "Corner Cafe")
    }

    func testOrdinaryWordsAndUSLabelsDoNotBlockAnExpense() throws {
        let input = "Cafe\nUSD\nPen $3.00\nGel $2.00\nTotal $5.00"
        let receipt = try ReceiptReader.read(input)
        XCTAssertEqual(receipt.items.map(\.name), ["Pen", "Gel"])
        XCTAssertEqual(receipt.totalMinor, 500)
        XCTAssertFalse(ReceiptMoney.hasForeignCurrency("BOB owes $20, I take the rest"))
        XCTAssertFalse(ReceiptMoney.hasForeignCurrency("Split ALL 3 dishes equally"))
        XCTAssertFalse(ReceiptMoney.hasForeignCurrency("The groceries include 2 pounds of lemons"))
    }

    func testSharedTitleSkipsCustomerDeliveryAndPaymentDetails() throws {
        let details = [
            "Delivery address: 123 Main St", "Customer: Example Person", "Ship to: Sample Recipient",
            "123 Main Street", "Card ending 1234", "Visa •••• 1234", "Account 0000000", "Pickup for: Example",
            "Billing address: 12 Park Ave", "Customer email: person@example.test", "Phone: 555-0100"
        ]
        for detail in details {
            let receipt = try ReceiptReader.read("\(detail)\nCorner Cafe\nTea $3.00\nTotal $3.00")
            XCTAssertEqual(receipt.merchant, "Corner Cafe", detail)
            let draft = try PurchaseBill(receipt: ReceiptPurchaseInput(merchant: XCTUnwrap(receipt.merchant),
                date: "2026-12-15", amountMinor: 300, items: receipt.items))
            XCTAssertEqual(draft.title, "Corner Cafe", detail)
        }
        let withoutMerchant = try ReceiptReader.read("Customer: Example Person\nTea $3.00\nTotal $3.00")
        XCTAssertNil(withoutMerchant.merchant, "Ask for the merchant instead of sharing the customer name")
    }

    func testPhoneNumbersWithinHeadersNeverBecomeTheSharedTitle() throws {
        let food = "Tea $3.00\nTotal $3.00"
        for header in ["Mobile: (212) 555-0100", "Text 555‑0100 for pickup",
                       "Merchant: Corner Cafe +1 (212) 555 0100 ext 4", "Call 212 555 0100 today"] {
            let reading = try ReceiptReader.read("\(header)\nCorner Cafe\n\(food)")
            let bill = try PurchaseBill(receipt: ReceiptPurchaseInput(merchant: XCTUnwrap(reading.merchant),
                date: "2026-12-15", amountMinor: 300, items: reading.items))
            XCTAssertEqual(bill.title, "Corner Cafe", header)
            XCTAssertNil(try ReceiptReader.read("\(header)\n\(food)").merchant, header)
        }
        XCTAssertEqual(try ReceiptReader.read("7-Eleven #1234\n\(food)").merchant, "7-Eleven #1234")
    }

    func testMultilineAddressesRequireAnExplicitMerchant() throws {
        let lines = "Example Person\n123 Main Street\nCorner Cafe"
        let food = "Tea $3.00\nTotal $3.00"
        for header in ["Ship to:", "Billing address", "Pickup for:", "Delivery details", "Customer name:"] {
            let text = "\(header)\n\(lines)"
            let ambiguous = try ReceiptReader.read("\(text)\n\(food)")
            XCTAssertNil(ambiguous.merchant, header)
            XCTAssertEqual(ambiguous.totalMinor, 300)
            let identified = try ReceiptReader.read("\(text)\nMerchant: Corner Cafe\n\(food)")
            XCTAssertEqual(identified.merchant, "Corner Cafe", header)
        }
        let labeled = try ReceiptReader.read("Merchant: Customer: Example Person\n\(food)")
        XCTAssertNil(labeled.merchant)
        let first = try ReceiptReader.read("Corner Cafe\nShip to:\n\(lines)\n\(food)")
        XCTAssertEqual(first.merchant, "Corner Cafe")
    }

    func testInvalidImageProducesActionableError() async {
        do {
            _ = try await ReceiptReader.recognize(Data([1, 2, 3]))
            XCTFail("Invalid photo succeeded")
        } catch {
            XCTAssertTrue(error is PurchaseFlowError)
        }
    }
}
