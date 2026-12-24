import SwiftUI

/// The shared pieces of every page for reading: paper, a serif heading, and rows
/// of words with a line between them.

/// A sheet with a title and a way out.
struct FlightPage<Content: View, Bottom: View>: View {
    let title: LocalizedStringKey
    var id = "flight.done"
    let close: () -> Void
    @ViewBuilder let content: Content
    @ViewBuilder let bottom: Bottom

    var body: some View {
        NavigationStack {
            PaperScroll { content }
                .modifier(PageBottom(bar: bottom))
                .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done", systemImage: "xmark", action: close).accessibilityIdentifier(id)
                    }
                }
        }
        .foregroundStyle(FlightPalette.ink).tint(FlightPalette.ink)
        .multilineTextAlignment(.leading)
        .presentationDragIndicator(.visible).presentationBackground(FlightPalette.paper)
        .environment(\.onPaper, true).preferredColorScheme(.light)
    }
}
/// What every page is on, also the ones a page leads to.
struct PaperScroll<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 34) { content }
                .frame(maxWidth: 560, alignment: .leading).frame(maxWidth: .infinity)
                .padding(.horizontal, 24).padding(.top, 14).padding(.bottom, 32)
        }
        .scrollBounceBehavior(.basedOnSize)
        .background { FlightPalette.paper.ignoresSafeArea() }
    }
}
/// An empty inset still counts as a tall one, and the page then
/// scrolls away past its own end. So a page without buttons gets no inset.
private struct PageBottom<Bar: View>: ViewModifier {
    let bar: Bar
    func body(content: Content) -> some View {
        if Bar.self == EmptyView.self { content } else { content.safeAreaInset(edge: .bottom) { bar.background(FlightPalette.paper) } }
    }
}
extension FlightPage where Bottom == EmptyView {
    init(title: LocalizedStringKey, id: String = "flight.done", close: @escaping () -> Void, @ViewBuilder content: () -> Content) {
        self.init(title: title, id: id, close: close, content: content) { EmptyView() }
    }
}

/// Related rows, with what they're for above and what to know below.
struct FlightSection<Content: View>: View {
    var title: LocalizedStringKey?
    var footer: LocalizedStringKey?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let title {
                Text(title).font(FlightFont.serif(24, .title2)).tracking(-0.3).padding(.bottom, 6).accessibilityAddTraits(.isHeader)
            }
            Group(subviews: content) { rows in
                ForEach(rows) { row in
                    if row.id != rows.first?.id { Rectangle().fill(FlightPalette.ink.opacity(0.13)).frame(height: 1) }
                    row
                }
            }
            if let footer {
                Text(footer).font(.footnote).foregroundStyle(FlightPalette.detail).lineSpacing(2)
                    .padding(.top, 8).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct FlightRow<Trailing: View>: View {
    let title: LocalizedStringKey
    var note: LocalizedStringKey?
    @ViewBuilder let trailing: Trailing
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        // Large text needs the width, so the status moves under the title.
        let layout = type.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout(spacing: 12))
        layout {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.medium))
                if let note { Text(note).font(.subheadline).foregroundStyle(FlightPalette.detail) }
            }
            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            trailing
        }
        .padding(.vertical, 13).frame(minHeight: 54).contentShape(Rectangle())
    }
}
extension FlightRow where Trailing == EmptyView {
    init(title: LocalizedStringKey, note: LocalizedStringKey? = nil) { self.init(title: title, note: note) { EmptyView() } }
}

/// Where a row leads: on inside the app, or out to Settings or the web.
struct RowArrow: View {
    var leaves = false
    var body: some View {
        Image(systemName: leaves ? "arrow.up.right" : "chevron.right").font(.footnote.weight(.semibold))
            .foregroundStyle(FlightPalette.detail.opacity(0.7)).accessibilityHidden(true)
    }
}

struct RowButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label.opacity(configuration.isPressed ? 0.5 : 1) }
}

/// A question that opens to its answer.
struct FlightDisclosure: DisclosureGroupStyle {
    @Environment(\.accessibilityReduceMotion) private var reduced
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(reduced ? nil : .smooth(duration: 0.25)) { configuration.isExpanded.toggle() }
            } label: {
                configuration.label.overlay(alignment: .trailing) {
                    Image(systemName: "plus").font(.footnote.weight(.semibold))
                        .foregroundStyle(FlightPalette.detail.opacity(0.7))
                        .rotationEffect(.degrees(configuration.isExpanded ? 45 : 0))
                        .accessibilityHidden(true)
                }
            }
            .buttonStyle(RowButton())
            .accessibilityValue(configuration.isExpanded ? "Expanded" : "Collapsed")
            if configuration.isExpanded {
                configuration.content.font(.callout).foregroundStyle(FlightPalette.detail).lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.trailing, 24).padding(.bottom, 16)
            }
        }
    }
}
