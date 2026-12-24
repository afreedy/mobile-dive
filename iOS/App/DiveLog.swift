import Foundation

/// What a request turned into, as the owner sees it: one tag for every step. It
/// stays in memory and ends with the app.
struct DiveLog: Hashable, Sendable {
    enum State: Hashable, Sendable { case doing, done, held }
    struct Tag: Identifiable, Hashable, Sendable {
        let id: Int
        let words: String
        var state: State
    }
    private(set) var asked = ""
    private(set) var tags = [Tag]()
    /// Held still, because its owner said "wait".
    var paused = false
    /// Nothing more is coming.
    var over = false
    var isEmpty: Bool { asked.isEmpty }
    var working: Bool { !isEmpty && !over }
    var done: Int { tags.count { $0.state == .done } }
    /// The step under way, or the one before while the next is being planned.
    var newest: String? { tags.last?.words }

    init() {}
    init(asked: String) { self.asked = asked }
    mutating func start(_ words: String) { tags.append(Tag(id: tags.count, words: words, state: .doing)) }
    mutating func end(fine: Bool) {
        guard let last = tags.indices.last, tags[last].state == .doing else { return }
        tags[last].state = fine ? .done : .held
    }
}
