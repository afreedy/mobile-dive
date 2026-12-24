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

/// Replies are read out loud, and the shared microphone hears them too. What it
/// hears is the reply again, word after word. An answer only shares some of them:
/// "book the later one" isn't "Should I book the earlier or the later one?"
struct Echo {
    private let reply: [String]
    private let until: Double
    init(_ text: String, at now: Double) {
        reply = Steer.words(text)
        until = now + 3 + 0.45 * Double(reply.count)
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
}
