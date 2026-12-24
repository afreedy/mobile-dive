import Foundation

/// Requests that went right, as the steps that did them. Asked again in the same
/// words, they need no model. Every step is still checked on the screen, and a
/// surprise hands over to the model. Kept on this phone only.
struct RouteMemory: Codable, Equatable {
    struct Route: Codable, Equatable { var lines: [String]; var used: Date; var failures = 0 }
    private(set) var routes = [String: Route]()
    static let most = 100

    static func key(_ request: String) -> String {
        var text = ScreenFinder.plain(request)
        var changed = true
        while changed {
            changed = false
            for prefix in ["kestrel ", "hey ", "okay ", "ok ", "please ", "can you ", "could you ", "would you ", "just ", "now ", "go ahead and "]
            where text.hasPrefix(prefix) && text.count > prefix.count {
                text.removeFirst(prefix.count)
                changed = true
            }
            for suffix in [" please", " now", " for me", " thanks", " thank you"]
            where text.hasSuffix(suffix) && text.count > suffix.count {
                text.removeLast(suffix.count)
                changed = true
            }
        }
        for (synonym, canonical) in [
            ("switch on ", "turn on "), ("enable ", "turn on "), ("activate ", "turn on "),
            ("switch off ", "turn off "), ("disable ", "turn off "), ("deactivate ", "turn off "),
            ("launch ", "open "), ("switch to ", "open "),
        ] where text.hasPrefix(synonym) {
            text = canonical + text.dropFirst(synonym.count)
            break
        }
        return text
    }

    /// Only a route that works from any screen, finds everything by its words and
    /// leaves nothing to judge. Typed text is never kept.
    static func keeps(_ steps: [PlanStep], outcomes: [PlanExecutor.Outcome]) -> Bool {
        guard steps.count == outcomes.count, outcomes.allSatisfy(\.fine), steps.count > 1, steps.count <= 24,
              case .open = steps.first?.act, case .done = steps.last?.act else { return false }
        return steps.allSatisfy { step in
            switch step.act {
            case .open, .done, .all: true
            case .tap(let target): target.words != nil && step.check != nil
            case .set(let target, _): target.words != nil
            case .wait(let words, _): words != nil
            default: false
            }
        }
    }
    mutating func learn(_ request: String, _ steps: [PlanStep], outcomes: [PlanExecutor.Outcome], at date: Date = Date()) {
        let key = Self.key(request)
        guard !key.isEmpty, key.count <= 200, Self.keeps(steps, outcomes: outcomes) else { return }
        routes[key] = Route(lines: steps.map(\.line), used: date)
        while routes.count > Self.most, let old = routes.min(by: { $0.value.used < $1.value.used })?.key { routes[old] = nil }
    }
    /// Places on an old picture mean nothing now, so they are dropped.
    func recall(_ request: String) -> [PlanStep]? {
        guard let route = routes[Self.key(request)] else { return nil }
        let steps = route.lines.compactMap { line -> PlanStep? in
            guard var body = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { return nil }
            body["at"] = nil
            guard let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]) else { return nil }
            return try? PlanStep.read(String(decoding: data, as: UTF8.self))
        }
        return steps.count == route.lines.count ? steps : nil
    }
    func knows(_ request: String) -> Bool { routes[Self.key(request)] != nil }
    mutating func result(_ request: String, worked: Bool, at date: Date = Date()) {
        let key = Self.key(request)
        guard var route = routes[key] else { return }
        route.failures = worked ? 0 : route.failures + 1
        route.used = date
        routes[key] = route.failures >= 2 ? nil : route
    }

    private static var file: URL { URL.applicationSupportDirectory.appending(path: "routes.json") }
    static func load() -> Self { (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? Self() }
    func save() {
        try? FileManager.default.createDirectory(at: .applicationSupportDirectory, withIntermediateDirectories: true)
        #if os(iOS)
        let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        let options: Data.WritingOptions = [.atomic]
        #endif
        if let data = try? JSONEncoder().encode(self) { try? data.write(to: Self.file, options: options) }
    }
}
