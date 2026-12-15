import SwiftUI
import PhotosUI

struct ReceiptIntakeView: View {
    var onImported: ((ImportedPurchase) -> Void)? = nil
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var photo: PhotosPickerItem?
    @State private var scanning = false
    @State private var message: String?
    @State private var reading = ReceiptReading()
    @State private var reviewing = false
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    PhotosPicker(selection: $photo, matching: .images, preferredItemEncoding: .current) {
                        HStack(spacing: 14) {
                            PurchaseSymbol(name: "photo.on.rectangle")
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Choose a photo").font(.headline)
                                Text("Read a receipt or screenshot on this device.")
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
                        }
                        .purchaseCard()
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("receipt.photo")

                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("Order or receipt text").font(.headline)
                            Spacer()
                            PasteButton(payloadType: String.self) { values in
                                text = values.joined(separator: "\n")
                                focused = false
                                read()
                            }
                            .labelStyle(.titleOnly).buttonBorderShape(.capsule)
                        }
                        TextField("Paste here, with one price per line", text: $text, axis: .vertical)
                            .lineLimit(5...12)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .accessibilityIdentifier("receipt.sourceText")
                            .accessibilityLabel("Receipt or order text")
                            .focused($focused)
                        PurchaseAction(title: scanning ? "Reading photo…" : "Read receipt",
                                       icon: "text.viewfinder", busy: scanning) { read() }
                            .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || scanning)
                    }.purchaseCard()
                    if let message { PurchaseNotice(message: message) }
                    Button("Enter items manually", systemImage: "pencil") {
                        focused = false
                        text = ""
                        message = nil
                        reading = ReceiptReading()
                        reviewing = true
                    }.font(.headline).frame(maxWidth: .infinity, minHeight: 44)
                    Label(onImported == nil
                        ? "PayBack reads receipts on this device. It won’t save the photo or original text."
                        : "Review the items before adding them to your private inbox. Your photo stays on this device.", systemImage: "lock.fill")
                        .font(.footnote).foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                }
                .padding(18)
                .disabled(scanning)
            }
            .background(PurchaseStyle.background)
            .scrollDismissesKeyboard(.interactively)
            .purchaseTitle("Add receipt")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                if focused {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") { focused = false }.accessibilityLabel("Hide keyboard")
                    }
                }
            }
            .navigationDestination(isPresented: $reviewing) {
                ReceiptReview(reading: reading, sourceText: text, onImported: onImported) { dismiss() }
            }
        }
        .task(id: photo) {
            guard let selection = photo else { return }
            let account = store.session?.account.id
            let epoch = store.dataEpoch
            scanning = true
            message = nil
            focused = false
            defer { if photo == selection { scanning = false; photo = nil } }
            do {
                guard let data = try await selection.loadTransferable(type: Data.self) else {
                    throw PurchaseFlowError.actionable("Choose a readable receipt image, or paste its text.")
                }
                let recognized = try await ReceiptReader.recognize(data)
                guard !Task.isCancelled, selection == photo, store.session?.account.id == account,
                      store.dataEpoch == epoch, !store.isClearingAllData else { return }
                text = recognized
                read()
            } catch {
                guard !Task.isCancelled, selection == photo, store.session?.account.id == account,
                      store.dataEpoch == epoch else { return }
                message = (error as? PurchaseFlowError)?.localizedDescription ?? "Couldn’t load this photo. Try another or paste the receipt text."
            }
        }
        .onChange(of: store.session?.account.id) { _, _ in dismiss() }
        .onChange(of: store.dataEpoch) { _, _ in dismiss() }
        .onChange(of: store.purchaseDataGeneration) { _, _ in if onImported != nil { dismiss() } }
    }

    private func read() {
        focused = false
        message = nil
        do {
            reading = try ReceiptReader.read(text)
            reviewing = true
        } catch { message = PurchaseFlowError.message(for: error) }
    }
}

private struct ReceiptReview: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dynamicTypeSize) private var textSize
    let sourceText: String
    let onImported: ((ImportedPurchase) -> Void)?
    let warnings: [String]
    let allowsCalculatedTotal: Bool
    let onFinished: () -> Void
    @State private var merchant: String
    @State private var date: Date
    @State private var items: [ReceiptEntryItem]
    @State private var adjustments: ReceiptAdjustmentFields
    @State private var total: String
    @State private var requestID = UUID().uuidString
    @State private var keepText = false
    @State private var saving = false
    @State private var saveTask: Task<Void, Never>?
    @State private var bill: PurchaseBill?
    @State private var message: String?
    @FocusState private var field: ReceiptInputField?

    init(reading: ReceiptReading, sourceText: String, onImported: ((ImportedPurchase) -> Void)?,
         onFinished: @escaping () -> Void) {
        self.onImported = onImported
        self.sourceText = sourceText
        self.warnings = reading.warnings
        self.allowsCalculatedTotal = reading.allowsCalculatedTotal
        self.onFinished = onFinished
        _merchant = State(initialValue: reading.merchant ?? "")
        _date = State(initialValue: reading.date.flatMap(Self.formatter.date(from:)) ?? Date())
        _items = State(initialValue: reading.items.isEmpty ? [ReceiptEntryItem()] :
            reading.items.map { ReceiptEntryItem(name: $0.name, amount: ReceiptMoney.formatMinor($0.amountMinor)) })
        _adjustments = State(initialValue: ReceiptAdjustmentFields(
            tax: reading.taxMinor.map(ReceiptMoney.formatMinor) ?? "",
            tip: reading.tipMinor.map(ReceiptMoney.formatMinor) ?? "",
            discount: reading.discountMinor.map(ReceiptMoney.formatMinor) ?? ""))
        _total = State(initialValue: reading.totalMinor.map(ReceiptMoney.formatMinor) ?? "")
    }

    private static var formatter: DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }

    var body: some View {
        Form {
            if !warnings.isEmpty {
                Section {
                    PurchaseNotice(message: warnings.joined(separator: " "))
                }
            }
            Section {
                TextField("Merchant or store", text: $merchant)
                    .focused($field, equals: .merchant)
                    .accessibilityIdentifier("receipt.merchant")
                DatePicker("Purchase date", selection: $date, displayedComponents: .date)
            }
            Section {
                ForEach($items) { $item in
                    textSize.purchaseRow {
                        TextField("Item name", text: $item.name, axis: .vertical)
                            .focused($field, equals: .itemName(item.id))
                            .accessibilityIdentifier("receipt.itemName")
                        HStack(spacing: 8) {
                            amountField(item.name.isEmpty ? "Item price" : item.name, $item.amount, id: item.id)
                            Button(role: .destructive) {
                                let id = item.id
                                items.removeAll { $0.id == id }
                            } label: {
                                Image(systemName: "minus.circle").frame(minWidth: 44, minHeight: 44)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Remove \(item.name.isEmpty ? "item" : item.name)")
                            .disabled(items.count == 1)
                        }
                    }
                }
                Button("Add item", systemImage: "plus.circle") {
                    let new = ReceiptEntryItem()
                    items.append(new)
                    field = .itemName(new.id)
                }.disabled(items.count >= 100)
            } header: { Text("Items • USD") }
            Section {
                LabeledContent("Tax") { amountField("Tax", $adjustments.tax) }
                LabeledContent("Tip") { amountField("Tip", $adjustments.tip) }
                LabeledContent("Discount") { amountField("Discount", $adjustments.discount) }
                LabeledContent("Receipt total") {
                    amountField("Receipt total", $total).accessibilityIdentifier("receipt.total")
                }.font(.headline)
                if let sum = suggestedTotal {
                    Button("Use calculated total of \(PurchaseStyle.money(sum))") {
                        field = nil
                        total = ReceiptMoney.formatMinor(sum)
                    }
                    .accessibilityIdentifier("receipt.useCalculatedTotal")
                }
            } footer: {
                if !total.isEmpty, let sum = calculatedTotal { Text("Calculated total  \(PurchaseStyle.money(sum))") }
            }
            if !sourceText.isEmpty {
                Section {
                    DisclosureGroup("Original text") {
                        Text(sourceText).font(.callout).textSelection(.enabled)
                    }
                    if onImported != nil { Toggle("Keep text in my private inbox", isOn: $keepText) }
                }
            }
        }
        .disabled(saving)
        .purchaseTitle("Check receipt")
        .navigationBarBackButtonHidden(saving)
        .interactiveDismissDisabled(saving)
        .fullScreenCover(item: $bill) { checked in
            PurchaseSplitComposer(bill: checked, onFinished: onFinished)
        }
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            if field != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { field = nil }.accessibilityLabel("Hide keyboard")
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 8) {
                if let issue = message ?? validation {
                    Text(issue).font(.footnote).foregroundStyle(.primary).multilineTextAlignment(.center)
                } else {
                    Label("Receipt total • \(PurchaseStyle.money(calculatedTotal ?? 0))", systemImage: "lock.fill").font(.footnote).foregroundStyle(.secondary)
                }
                PurchaseAction(title: saving ? "Adding…" : (onImported == nil ? "Choose people" : "Add to inbox & split"),
                               icon: "arrow.right", busy: saving) { save() }
                .disabled(saving || store.isClearingAllData || validation != nil)
                .accessibilityIdentifier("receipt.add")
            }.purchaseFooter()
        }
        .onChange(of: [merchant, total, adjustments.tax, adjustments.tip, adjustments.discount,
                       Self.formatter.string(from: date), String(keepText)] + items.flatMap { [$0.id, $0.name, $0.amount] }) { _, _ in
            requestID = UUID().uuidString
            message = nil
        }
        .onDisappear { saveTask?.cancel() }
    }

    private func amountField(_ name: String, _ binding: Binding<String>, id: String? = nil) -> some View {
        TextField("0.00", text: binding)
            .focused($field, equals: .amount(id ?? name))
            .keyboardType(.decimalPad)
            .monospacedDigit()
            .multilineTextAlignment(.trailing)
            .frame(minWidth: 70, maxWidth: textSize.isAccessibilitySize ? .infinity : 105)
            .accessibilityLabel("\(name) in US dollars")
    }

    private var calculatedTotal: Int64? {
        guard let amounts = try? adjustments.amounts(),
              let sum = try? items.reduce(Int64(0), { try $0 + ReceiptMoney.parseMinor($1.amount) }) else { return nil }
        return sum + amounts.tax + amounts.tip - amounts.discount
    }

    private var suggestedTotal: Int64? {
        guard allowsCalculatedTotal, total.isEmpty, let sum = calculatedTotal,
              (1...ReceiptMoney.maximumMinor).contains(sum) else { return nil }
        return sum
    }

    private var validation: String? {
        if merchant.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Enter the merchant." }
        if items.contains(where: { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || $0.amount.isEmpty }) {
            return "Enter a name and full line price for each item."
        }
        if suggestedTotal != nil { return "Enter the receipt total or confirm the calculated total." }
        guard let amount = try? ReceiptMoney.parseMinor(total) else { return "Enter the total from your receipt." }
        if let sum = calculatedTotal, sum != amount {
            return "The items and adjustments are \(PurchaseStyle.money(abs(sum - amount))) \(sum > amount ? "over" : "under") the receipt total."
        }
        do { _ = try input(); return nil } catch { return PurchaseFlowError.message(for: error) }
    }

    private func input() throws -> ReceiptPurchaseInput {
        let amounts = try adjustments.amounts()
        return try ReceiptPurchaseInput(
            requestID: requestID, merchant: merchant, date: Self.formatter.string(from: date),
            amountMinor: ReceiptMoney.parseMinor(total), receiptText: keepText ? sourceText : "",
            items: items.map { try ReceiptPurchaseItem(id: $0.id, name: $0.name, amountMinor: ReceiptMoney.parseMinor($0.amount)) },
            taxMinor: amounts.tax, tipMinor: amounts.tip, discountMinor: amounts.discount)
    }

    private func save() {
        guard !saving else { return }
        field = nil
        do {
            let receipt = try input()
            guard let onImported else {
                bill = try PurchaseBill(receipt: receipt)
                return
            }
            let account = store.session?.account.id
            let epoch = store.dataEpoch
            saving = true
            message = nil
            saveTask = Task { @MainActor in
                defer { saving = false }
                do {
                    let purchase = try await store.importReceipt(receipt)
                    guard !Task.isCancelled, store.session?.account.id == account, store.dataEpoch == epoch else { return }
                    onImported(purchase)
                    onFinished()
                } catch {
                    guard !Task.isCancelled, !(error is CancellationError),
                          store.session?.account.id == account, store.dataEpoch == epoch else { return }
                    message = PurchaseFlowError.message(for: error)
                }
            }
        } catch { message = PurchaseFlowError.message(for: error) }
    }
}

struct ReceiptAdjustmentFields {
    // A blank value means zero. Prefilling "0" can turn a leading 2 into 20.
    var tax = ""
    var tip = ""
    var discount = ""

    func amounts() throws -> (tax: Int64, tip: Int64, discount: Int64) {
        func cents(_ text: String) throws -> Int64 {
            text.isEmpty ? 0 : try ReceiptMoney.parseMinor(text)
        }
        return try (cents(tax), cents(tip), cents(discount))
    }
}

private enum ReceiptInputField: Hashable { case merchant, itemName(String), amount(String) }

private struct ReceiptEntryItem: Identifiable {
    let id = UUID().uuidString
    var name = ""
    var amount = ""
}
