import CoreText
import SwiftUI

enum FlightPalette {
    static let ink = Color(red: 0.078, green: 0.149, blue: 0.212)
    static let paper = Color(red: 0.969, green: 0.957, blue: 0.918)
    static let detail = Color(red: 0.290, green: 0.345, blue: 0.392)
    /// The logo's blue.
    static let action = Color(red: 0.043, green: 0.345, blue: 0.812)
    /// The meadow, for what is in order.
    static let good = Color(red: 0.255, green: 0.353, blue: 0.129)
}

/// The site's two faces. Big words are in the serif, and the system's own font
/// does the rest.
enum FlightFont {
    private static let registered: Void = {
        let files = ["KestrelRobotoSerif-Regular", "KestrelInter-Bold", "KestrelInter-SemiBold"].compactMap { Bundle.main.url(forResource: $0, withExtension: "ttf") }
        CTFontManagerRegisterFontURLs(files as CFArray, .process, true, nil)
    }()
    static func serif(_ size: CGFloat, _ style: Font.TextStyle = .largeTitle) -> Font { _ = registered; return .custom("KestrelRobotoSerif-Regular", size: size, relativeTo: style) }
    static func mark(_ size: CGFloat) -> Font { _ = registered; return .custom("KestrelInter-Bold", size: size, relativeTo: .title2) }
    static func button(_ size: CGFloat) -> Font { _ = registered; return .custom("KestrelInter-SemiBold", size: size, relativeTo: .headline) }
}

extension EnvironmentValues {
    /// Pages for reading are paper. Everything else is out in the sky.
    @Entry var onPaper = false
}

struct FlightButton: ButtonStyle {
    enum Tone { case primary, quiet }
    var tone = Tone.primary
    init(_ tone: Tone = .primary) { self.tone = tone }
    @Environment(\.isEnabled) private var enabled
    @Environment(\.onPaper) private var paper
    @Environment(\.accessibilityReduceMotion) private var reduced

    func makeBody(configuration: Configuration) -> some View {
        let quiet = tone == .quiet
        configuration.label
            .font(FlightFont.button(18)).tracking(-0.2).multilineTextAlignment(.center)
            .padding(.horizontal, 20).padding(.vertical, 14)
            .frame(maxWidth: .infinity, minHeight: 60)
            .foregroundStyle(paper == quiet ? FlightPalette.ink : quiet ? .white : FlightPalette.paper)
            .background(background(quiet), in: RoundedRectangle(cornerRadius: 30, style: .continuous))
            .contentShape(Capsule())
            .scaleEffect(configuration.isPressed && !reduced ? 0.975 : 1)
            .opacity(!enabled ? 0.5 : configuration.isPressed ? 0.85 : 1)
            .animation(reduced ? nil : .smooth(duration: 0.17), value: configuration.isPressed)
            .sensoryFeedback(.impact(weight: .medium), trigger: configuration.isPressed) { $1 }
            .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }
    private func background(_ quiet: Bool) -> Color {
        if paper { return quiet ? FlightPalette.ink.opacity(0.08) : FlightPalette.ink }
        return quiet ? FlightPalette.ink.opacity(0.62) : FlightPalette.paper
    }
}

/// The smaller choice beside a main button.
struct FlightTextButton: ButtonStyle {
    @Environment(\.onPaper) private var paper
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.body.weight(.medium)).foregroundStyle(paper ? FlightPalette.action : .white)
            .padding(.horizontal, 6).frame(minHeight: 44).contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.55 : 1)
    }
}

/// Words in the sky at the top, one thing to press on the meadow, and the bird
/// between them.
struct SkyScreen<Words: View, Floor: View>: View {
    var mood = BirdMood.ready
    var level = 0.0
    var steps = 0
    var paused = false
    var reading = false
    /// Words sit under the bird while it dives.
    var under = false
    @ViewBuilder let words: Words
    @ViewBuilder let floor: Floor
    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { room in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) { words }
                        .frame(maxWidth: 480, alignment: .leading).frame(maxWidth: .infinity)
                        .padding(.horizontal, 24).padding(.vertical, 12)
                        .frame(minHeight: room.size.height, alignment: .top)
                        .padding(.top, under ? room.size.height * 0.68 : 0)
                }
                .scrollBounceBehavior(.basedOnSize).scrollIndicators(.hidden)
            }
            VStack(spacing: 10) { floor }.frame(maxWidth: 400).padding(.horizontal, 24).padding(.top, 8).padding(.bottom, 14)
        }
        .multilineTextAlignment(.leading).foregroundStyle(.white)
        .background { KestrelSky(mood: mood, level: level, steps: steps, paused: paused, reading: reading) }
    }
}

/// The one big line of a screen.
struct BigWords: View {
    let words: String
    var size: CGFloat = 40
    init(_ words: String, size: CGFloat? = nil) {
        self.words = words
        // A long answer has to fit above the bird.
        self.size = size ?? (words.count > 150 ? 22 : words.count > 70 ? 28 : 40)
    }
    var body: some View {
        Text(verbatim: words).font(FlightFont.serif(size)).tracking(-0.4).lineSpacing(1)
            .fixedSize(horizontal: false, vertical: true)
    }
}
