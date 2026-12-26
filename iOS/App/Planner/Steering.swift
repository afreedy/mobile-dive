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
    private let until: Double, silent: Double
    init(_ text: String, at now: Double) {
        reply = Steer.words(text)
        // A voice needs about 0.4 s for a word. What it heard is written down a moment later.
        silent = now + 1.2 + 0.45 * Double(reply.count)
        until = now + 3.5 + 0.5 * Double(reply.count)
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
        if Double(best) >= Double(heard.count) * 0.8 { return true }
        // A longer stretch is still the reply with a word or two misheard in the middle.
        return heard.count >= 6 && Double(inOrder(heard)) >= Double(heard.count) * 0.75
    }
    /// How many of these words the reply has too, in the same order.
    private func inOrder(_ heard: [String]) -> Int {
        var row = [Int](repeating: 0, count: reply.count + 1)
        for word in heard {
            var next = row
            for (n, other) in reply.enumerated() { next[n + 1] = word == other ? row[n] + 1 : max(row[n + 1], next[n]) }
            row = next
        }
        return row[reply.count]
    }
    /// A word or two of the reply, while it is still being read out. After that the
    /// same words can be an answer to it.
    func murmurs(_ heard: String, at now: Double) -> Bool {
        let heard = Steer.words(heard)
        guard now < silent, !heard.isEmpty, heard.count < 3, heard.count <= reply.count, Steer.read(heard.joined(separator: " ")) == nil else { return false }
        return (0...(reply.count - heard.count)).contains { Array(reply[$0..<($0 + heard.count)]) == heard }
    }
    /// What its owner said right behind the reply, when both were written down as
    /// one sentence. Nil when there is no reply in front of it, or nothing behind.
    func after(_ heard: String) -> String? {
        guard reply.count >= 2 else { return nil }
        // Like `Steer.words`, with where each word ends.
        var words = [String](), ends = [String.Index](), word = ""
        for index in heard.indices + [heard.endIndex] {
            let letter = index < heard.endIndex ? heard[index] : " "
            if letter.isLetter || letter.isNumber { word += letter.lowercased(); continue }
            if letter == "'" || letter == "’" { continue }
            if !word.isEmpty { words.append(word); ends.append(index); word = "" }
        }
        guard words.count > 2 else { return nil }
        for cut in 2..<words.count where words[cut - 2] == reply[reply.count - 2] && words[cut - 1] == reply[reply.count - 1] {
            let front = Array(words[..<cut])
            guard Double(inOrder(front)) >= Double(front.count) * 0.7 else { continue }
            return String(heard[ends[cut - 1]...].drop { !$0.isLetter && !$0.isNumber })
        }
        // Its owner spoke over the last words, so those are missing.
        for start in reply.indices {
            let run = zip(reply[start...], words).prefix { $0 == $1 }.count
            if run >= 3, run >= 5 || run * 3 >= reply.count * 2, words.count - run >= 3 {
                return String(heard[ends[run - 1]...].drop { !$0.isLetter && !$0.isNumber })
            }
        }
        return nil
    }
    /// Whether its owner talks over the reply. What was heard grows with a long
    /// reply, and so do the misheard words in it. Only the newest ones count.
    func interrupted(by heard: String) -> Bool {
        let known = Set(reply), newest = Steer.words(heard).suffix(8)
        let strange = newest.filter { !known.contains($0) }.count
        return strange >= max(3, (newest.count + 1) / 2)
    }
    /// "Stop" said over the reply is written down behind it, as if it were part of it.
    func stopped(by heard: String) -> Bool {
        Steer.words(heard).last == "stop" && !reply.contains("stop")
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
