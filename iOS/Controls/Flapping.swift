import SwiftUI
import WidgetKit

/// The bird beating its wings, on and on. iOS draws the Island only when
/// something changes and runs no animation there, except the turning of a clock's
/// hands. So every frame lies behind a slit of its own in one big turning disc.
/// The disc keeps turning by itself, without the app and without an update.
struct Flapping: View {
    /// Both are 24 frames that end where they begin.
    enum Way: String { case beat = "Beat", dive = "Dive" }
    var way = Way.beat
    /// Seconds for one round.
    let every: Double
    let width: CGFloat
    @Environment(\.isLuminanceReduced) private var dimmed
    private static let count = 24, radius: CGFloat = 420
    private var height: CGFloat { way == .beat ? width / 1.819 : width }
    var body: some View {
        ZStack {
            if let turn = ClockHand.turning(every: every), !dimmed {
                ForEach(0..<Self.count, id: \.self) { n in
                    frame(n).mask {
                        Slit(n: n, count: Self.count).frame(width: Self.radius * 2, height: Self.radius * 2)
                            .modifier(turn).offset(y: Self.radius * 0.9)
                    }
                }
            } else { frame(3) }
        }
        .frame(width: width, height: height)
    }
    private func frame(_ n: Int) -> some View {
        Image(String(format: "%@%02d", way.rawValue, n)).resizable().frame(width: width, height: height)
    }
}

/// One slice of the disc, a hair wider than its share so no gap ever shows.
private struct Slit: Shape {
    let n: Int, count: Int
    func path(in rect: CGRect) -> Path {
        let share = 360 / Double(count), middle = -90 - Double(n) * share
        return Path { path in
            path.move(to: CGPoint(x: rect.midX, y: rect.midY))
            path.addArc(center: CGPoint(x: rect.midX, y: rect.midY), radius: rect.width / 2, startAngle: .degrees(middle - share / 2 - 0.4), endAngle: .degrees(middle + share / 2 + 0.4), clockwise: false)
            path.closeSubpath()
        }
    }
}

/// WidgetKit's own effect for clocks isn't in the public headers. It is looked up
/// by name, and without it the bird just holds still. Not for the App Store.
struct ClockHand: ViewModifier {
    private let effect: any ViewModifier
    static func turning(every seconds: Double) -> ClockHand? {
        guard let type = _typeByName("9WidgetKit24_ClockHandRotationEffectV") as? any Decodable.Type,
              let effect = try? JSONDecoder().decode(type, from: Data(#"{"anchor":[0.5,0.5],"period":\#(seconds),"timeZone":{"identifier":"GMT"}}"#.utf8)) as? any ViewModifier else { return nil }
        return ClockHand(effect: effect)
    }
    func body(content: Content) -> some View { put(effect, on: content) }
    private func put(_ effect: some ViewModifier, on content: Content) -> AnyView { AnyView(content.modifier(effect)) }
}
