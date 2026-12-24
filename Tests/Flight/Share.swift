import CoreGraphics
import Foundation

/// The sharing panel as iOS described it on the phone. Nothing is pressed here.
@main struct ShareChecks {
    static func item(_ words: String, _ y: Double, x: Double = 0.2, w: Double = 0.6, on: Bool? = nil) -> ScreenItem {
        ScreenItem(words: words, box: CGRect(x: x, y: y, width: w, height: 0.05), control: true, on: on)
    }
    static func main() {
        let share = [item("Screen Sharing", 0.3), item("Kestrel", 0.4), item("Share Entire Screen", 0.6)]
        guard case .share(let spot) = SharePanel.read(share, app: "Kestrel") else { fatalError("share") }
        precondition(abs(spot.x - 0.5) < 0.001 && abs(spot.y - 0.625) < 0.001)
        // Never somebody else's panel, a page that only mentions it, or another order.
        precondition(SharePanel.read(share, app: "Other") == .gone)
        precondition(SharePanel.read([share[0], share[2]], app: "Kestrel") == .gone)
        precondition(SharePanel.read([share[2], share[1]], app: "Kestrel") == .gone)
        precondition(SharePanel.read([item("Screen Sharing", 0.8), item("Kestrel", 0.4), share[2]], app: "Kestrel") == .gone)
        precondition(SharePanel.read([], app: "Kestrel") == .gone)
        precondition(SharePanel.read([share[0], share[1], item("Stop Sharing", 0.6)], app: "Kestrel") == .close)
        guard case .microphone = SharePanel.read(share + [item("Microphone", 0.7, w: 0.2, on: false)], app: "Kestrel") else { fatalError("microphone") }
        guard case .share = SharePanel.read(share + [item("Microphone", 0.7, w: 0.2, on: true)], app: "Kestrel") else { fatalError("microphone on") }

        // Pressed once, waited for, closed once, and then left alone.
        var run = SharePresses()
        precondition(run.next(.gone, at: 100) == nil && !run.over)
        precondition(run.next(.share(spot), at: 100.1) == spot)
        precondition(run.next(.share(spot), at: 100.4) == nil && !run.over)
        precondition(run.next(.gone, at: 100.6) == nil && !run.over)
        precondition(run.next(.close, at: 101) == SharePanel.beside)
        precondition(run.next(.close, at: 101.2) == nil)
        precondition(run.next(.gone, at: 101.6) == nil && run.over)
        // A panel that doesn't react is its owner's after two tries.
        var stuck = SharePresses(), pressed = 0
        for tick in 0..<100 { if stuck.next(.share(spot), at: 200 + Double(tick) / 10) != nil { pressed += 1 } }
        precondition(pressed == 2 && stuck.over)
        print("Passed the sharing panel checks")
    }
}
