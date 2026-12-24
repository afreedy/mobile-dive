import CoreGraphics
import Foundation

/// iOS shows its sharing panel at the start of every call, and no app can skip it.
/// Kestrel can already press what is on the screen, so when its owner started a
/// call it presses the panel for them. The panel and iOS's own sharing sign stay.
/// Anything it doesn't recognize, such as another language, is left to the owner.
enum SharePanel: Equatable {
    /// Turn the microphone on, start sharing, or close the panel once it shares.
    case microphone(CGPoint), share(CGPoint), close, gone

    static let key = "flight.sharesItself"
    static var on: Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
    /// Beside the panel, away from every button on it.
    static let beside = CGPoint(x: 0.07, y: 0.6)

    static func read(_ items: [ScreenItem], app: String) -> SharePanel {
        func named(_ words: String) -> ScreenItem? { items.first { $0.words.caseInsensitiveCompare(words) == .orderedSame } }
        // Both have to be there: iOS's title and this app's own row under it.
        guard let title = named("Screen Sharing"), let row = named(app), row.box.midY > title.box.midY else { return .gone }
        if named("Stop Sharing") != nil { return .close }
        guard let share = named("Share Entire Screen"), share.box.midY > row.box.midY else { return .gone }
        if let sound = items.first(where: { $0.words.localizedCaseInsensitiveContains("microphone") && $0.box.width < 0.6 && $0.box.midY > title.box.midY }),
           sound.on == false || sound.words.localizedCaseInsensitiveContains("off") { return .microphone(sound.press) }
        return .share(share.middle)
    }
}

/// What to press next, and never too often. No phone here, so it can be tested.
struct SharePresses {
    private enum Part { case sound, share, close }
    private var counts = [Part: Int](), last = -10.0
    /// The owner sees to it from here.
    private(set) var over = false

    mutating func next(_ panel: SharePanel, at now: Double) -> CGPoint? {
        switch panel {
        case .gone:
            // Pressed and no longer there: done.
            if counts[.close] != nil, now - last > 0.4 { over = true }
            return nil
        case .microphone(let spot): return press(.sound, most: 1, every: 0.6, now) ? spot : nil
        // A second press only when the first visibly did nothing.
        case .share(let spot): return press(.share, most: 2, every: 2, now) ? spot : nil
        case .close: return press(.close, most: 3, every: 1, now) ? SharePanel.beside : nil
        }
    }
    /// The first press of each kind waits for nothing.
    private mutating func press(_ part: Part, most: Int, every pause: Double, _ now: Double) -> Bool {
        let count = counts[part] ?? 0
        guard count == 0 || now - last >= pause else { return false }
        guard count < most else { over = true; return false }
        counts[part] = count + 1
        last = now
        return true
    }
}
