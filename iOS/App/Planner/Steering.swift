import Foundation

/// Words that hold, resume or drop the task under way. They need no model, so
/// they work at once. English only. Anything longer goes to the model.
enum Steer: Equatable {
    case stop, wait, goOn

    static func read(_ words: String) -> Self? {
        var plain = Self.words(words)
        while let first = plain.first, plain.count > 1, ["kestrel", "hey", "ok", "okay", "no", "please", "actually", "oh", "um", "uh", "now", "just", "yes", "yeah"].contains(first) { plain.removeFirst() }
        while let last = plain.last, plain.count > 1, ["please", "now", "kestrel", "thanks"].contains(last) { plain.removeLast() }
        switch plain.joined(separator: " ") {
        case "stop", "stop it", "stop that", "stop stop", "cancel", "cancel it", "cancel that", "never mind", "nevermind", "forget it", "forget that": return .stop
        case "wait", "wait wait", "wait a second", "wait a sec", "wait a minute", "wait a moment", "hold on", "hold on a second", "hold it", "hang on", "pause", "pause it", "one second", "one moment": return .wait
        case "continue", "go on", "carry on", "keep going", "resume", "go ahead", "unpause": return .goOn
        default: return nil
        }
    }
    static func words(_ text: String) -> [String] {
        text.lowercased().filter { $0 != "'" && $0 != "’" }.split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }
}

/// Whether a request still gets anywhere. One that does may take as many steps
/// as it needs. Only a long time without any change ends it.
struct Headway {
    /// Far beyond any real request. It only keeps a runaway from using up a plan.
    static let most = 400
    private var turns = 0, idle = 0, since: Double, blindSince: Double?
    init(at now: Double) { since = now }
    /// Answers in a row that changed nothing.
    var stalled: Bool { idle >= 5 }
    /// After each answer. `moved` when a step worked and the screen changed.
    mutating func turn(moved: Bool, at now: Double) {
        turns += 1
        blindSince = nil
        if moved { idle = 0; since = now } else { idle += 1 }
    }
    /// There was no picture to go by. Videos and loading pages can be black for a while.
    mutating func blind(at now: Double) { if blindSince == nil { blindSince = now } }
    mutating func sees() { blindSince = nil }
    /// Waiting for its owner isn't being stuck.
    mutating func rested(at now: Double) { since = now; blindSince = nil }
    /// Why to stop, for its owner. Nil while it is worth going on.
    func verdict(at now: Double) -> String? {
        if let blindSince, now - blindSince > 20 { return "I couldn’t see the screen, so I stopped." }
        if idle >= 12, now - since > 60 { return "I got stuck on this screen, so I stopped." }
        return turns >= Self.most ? "This went on for very long, so I stopped. Say continue and I’ll carry on." : nil
    }
}

/// Replies are read out loud, and the shared microphone hears them too. What it
/// hears is the reply again, word after word. An answer only shares some of them:
/// "book the later one" isn't "Should I book the earlier or the later one?"
struct Echo {
    private let reply: [String]
    private let until: Double
    init(_ text: String, at now: Double) {
        reply = Steer.words(text)
        until = now + 3.5 + 0.45 * Double(reply.count)
    }
    func over(at now: Double) -> Bool { now > until }
    func matches(_ heard: String) -> Bool {
        let heard = Steer.words(heard)
        guard heard.count >= 3 || heard.count == reply.count && heard.count > 1, Steer.read(heard.joined(separator: " ")) == nil else { return false }
        // The longest stretch that is in both, in the same order.
        var best = 0, row = [Int](repeating: 0, count: reply.count + 1)
        for word in heard {
            var next = row
            for (n, other) in reply.enumerated() { next[n + 1] = word == other ? row[n] + 1 : 0; best = max(best, next[n + 1]) }
            row = next
        }
        return Double(best) >= Double(heard.count) * 0.8
    }
    /// Matches short (1–4 word) interim ASR hypotheses that are prefixes or contiguous
    /// slices of Kestrel's active spoken reply, preventing self-triggered barge-in on
    /// the first few words of TTS while keeping explicit steering commands ("stop", "wait") instant.
    func matchesInterim(_ heard: String) -> Bool {
        let words = Steer.words(heard)
        guard !words.isEmpty, !reply.isEmpty else { return false }
        if Steer.read(words.joined(separator: " ")) != nil { return false }
        if matches(heard) { return true }
        guard words.count <= 4 else { return false }
        func alike(_ h: String, _ r: String) -> Bool {
            if h == r { return true }
            if h.count >= 3, r.count >= 3, r.hasPrefix(h) || h.hasPrefix(r) { return true }
            return false
        }
        if words.count <= reply.count {
            for start in 0...(reply.count - words.count) {
                var matched = 0
                for j in 0..<words.count where alike(words[j], reply[start + j]) { matched += 1 }
                if matched == words.count { return true }
            }
        }
        if words.count <= 3 {
            let opening = reply.prefix(6)
            let hits = words.filter { w in opening.contains { alike(w, $0) } }.count
            if hits >= 1 && hits * 2 >= words.count { return true }
        }
        return false
    }
}
