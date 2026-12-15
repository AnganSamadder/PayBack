import SwiftUI

enum PurchaseStyle {
    static let ink = AppTheme.brandInk
    static let surface = Color(uiColor: .secondarySystemGroupedBackground)
    static let background = Color(uiColor: .systemGroupedBackground)
    static func money(_ minor: Int64) -> String {
        (minor < 0 ? "−$" : "$") + ReceiptMoney.formatMinor(abs(minor))
    }
}

extension DynamicTypeSize {
    /// Leave the full row width for names, money and controls at accessibility sizes.
    @MainActor func purchaseRow<Content: View>(spacing: CGFloat = 8, alignment: HorizontalAlignment = .leading,
                                              @ViewBuilder content: () -> Content) -> some View {
        let layout = isAccessibilitySize ? AnyLayout(VStackLayout(alignment: alignment, spacing: spacing))
                                         : AnyLayout(HStackLayout(spacing: spacing))
        return layout { content() }
    }
}

struct PurchaseSymbol: View {
    let name: String
    var color = PurchaseStyle.ink
    @ScaledMetric private var size = 40.0

    var body: some View {
        Image(systemName: name)
            .font(.body.weight(.semibold))
            .foregroundStyle(color)
            .frame(width: size, height: size)
            .background(color.opacity(0.1), in: Circle())
            .accessibilityHidden(true)
    }
}

struct PurchaseAction: View {
    let title: String
    let icon: String
    var busy = false
    var action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                if busy { ProgressView().tint(.primary) }
                else { Image(systemName: icon).accessibilityHidden(true) }
                Text(title).multilineTextAlignment(.center)
            }
            .font(.headline)
            .frame(maxWidth: .infinity, minHeight: 30)
            .padding(.vertical, 11)
            .padding(.horizontal, 16)
            .foregroundStyle(isEnabled ? Color.black : Color.secondary)
            .background(isEnabled ? AppTheme.brand : Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 17))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(busy)
    }
}

struct PurchaseNotice: View {
    let message: String
    var icon = "exclamationmark.circle.fill"
    var body: some View {
        Label {
            Text(message).font(.subheadline).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: icon).foregroundStyle(PurchaseStyle.ink)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

extension View {
    /// AppAppearance uses white titles over the main teal header. These sheets
    /// have a system background and need the semantic label color in both themes.
    func purchaseTitle(_ title: String) -> some View {
        self.navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text(title).font(.headline).foregroundStyle(.primary)
                        .lineLimit(1).minimumScaleFactor(0.7).accessibilityAddTraits(.isHeader)
                }
            }
            .tint(PurchaseStyle.ink)
    }

    func purchaseCard() -> some View {
        self.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(PurchaseStyle.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    func purchaseFooter() -> some View {
        self.padding(.horizontal, 18).padding(.vertical, 10)
            .background(.regularMaterial)
    }
}

struct PurchaseAmountRow: View {
    let title: String
    let cents: Int64

    var body: some View {
        LabeledContent(title) {
            Text(PurchaseStyle.money(cents)).monospacedDigit().foregroundStyle(.primary)
        }
        .accessibilityElement(children: .combine)
    }
}

struct PurchaseHero: View {
    let bill: PurchaseBill
    var body: some View {
        VStack(spacing: 6) {
            Text(bill.title).font(.headline).multilineTextAlignment(.center)
            Text(PurchaseStyle.money(bill.totalMinor))
                .font(.system(.largeTitle, design: .rounded, weight: .bold))
                .monospacedDigit().minimumScaleFactor(0.65).lineLimit(1)
            let detail = bill.isCombined ? "\(bill.sources.count) purchases" :
                bill.date.formatted(date: .abbreviated, time: .omitted)
            Text(bill.isImported ? "You paid · \(detail)" : detail)
                .font(.subheadline.weight(.medium)).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }
}
