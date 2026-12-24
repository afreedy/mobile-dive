import Foundation

/// Only the monitor initiates reconnection. A valid foreground read resets
/// the retry schedule. Input goes on while only the lookup is slow, as it is on
/// a heavy web page, and pauses once the connection itself has to be replaced.
/// Losing input does not terminate media sharing.
struct ControlRecovery {
    enum Action: Equatable { case poll, reopenContext, replaceDriver }
    private(set) var attempt = 0
    private var next = 0.0
    var paused: Bool { attempt >= 3 }
    static let expiry = 2.4
    mutating func step(at now: Double, lastValid: Double) -> Action {
        guard now - lastValid >= Self.expiry, now >= next else { return .poll }
        attempt += 1
        next = now + min(15, Double(attempt) * 2)
        return attempt % 3 == 0 ? .replaceDriver : .reopenContext
    }
    mutating func restored() {
        self = Self()
    }
}

/// How long a call goes on with nothing to do, so a forgotten one doesn't share the
/// screen for good. iOS asks its owner again for every new call, so that shouldn't
/// be soon. With the planner nothing leaves the phone in between. Skydive and the
/// mix stream the microphone all along, so theirs is short until its owner says so.
enum QuietLimit {
    static let key = "flight.stayMinutes"
    /// What was chosen, in minutes. Below zero nothing was, and zero is no limit.
    static func minutes(_ saved: Int, _ brain: Brain) -> Int { saved >= 0 ? saved : brain == .plan ? 30 : 2 }
    static func seconds(_ brain: Brain, in store: UserDefaults = .standard) -> Double {
        let minutes = minutes(store.object(forKey: key) as? Int ?? -1, brain)
        return minutes == 0 ? .infinity : Double(minutes) * 60
    }
    /// Sound at the microphone may be the next request, so it gets a little
    /// longer. A television can't hold the call open.
    static func over(_ quiet: Double, sound: Bool, limit: Double) -> Bool { quiet >= limit + (sound ? 10 : 0) }
}

/// Another app can take the microphone for a moment: a video starting, Siri, an
/// alarm. Ask for it back before giving up on the call.
struct MicWatch {
    enum Step: Equatable { case fine, reclaim, lost }
    static let limit = 20.0
    private var next = 0.0
    mutating func step(at now: Double, lastAudio: Double) -> Step {
        let quiet = now - lastAudio
        guard quiet > 1.2 else { next = 0; return .fine }
        guard quiet < Self.limit else { return .lost }
        guard now >= next else { return .fine }
        next = now + 1.5
        return .reclaim
    }
}
