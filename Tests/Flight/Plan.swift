import CoreGraphics
import Foundation

// Offline checks of the planner: the plan format, finding, carrying out,
// remembering, every service's format, and the seal shared with the bridge.
struct GlideError: LocalizedError {
    let message: String
    static func account(_ message: String) -> Self { Self(message: message) }
}
private var checks = 0
private func check(_ value: @autoclosure () throws -> Bool, _ what: String, line: Int = #line) {
    checks += 1
    guard (try? value()) == true else { print("Failed at line \(line): \(what)"); exit(1) }
}
private func refused(_ line: String) -> String? {
    do { _ = try PlanStep.read(line); return nil } catch { return (error as? PlanStep.Refused)?.why }
}

/// A phone with pages that change when the right place is touched.
@MainActor private final class DrawnPhone: PlanPhone {
    struct Page { var items: [ScreenItem]; var goes: [String: String] = [:]; var slow = 0.0 }
    var now = 100.0, alive = true, view: UInt64 = 0, epoch: UInt64 = 0, changedAt = 99.0
    var seenAt: Double { now }
    var frame: CGImage?
    var pages = [String: Page](), at = "", sent = [Gesture](), spoken = [String](), describes = true
    /// Accepted by the phone but without any effect.
    var dead = false
    var due: (Double, String)?
    private static func paint(_ shade: Double) -> CGImage {
        let page = CGContext(data: nil, width: 100, height: 200, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        page.setFillColor(CGColor(gray: shade, alpha: 1))
        page.fill(CGRect(x: 0, y: 0, width: 100, height: 200))
        return page.makeImage()!
    }
    func go(_ page: String) {
        at = page
        changedAt = now
        frame = Self.paint(Double(abs(page.unicodeScalars.reduce(7) { $0 &* 31 &+ Int($1.value) }) % 97) / 97)
    }
    private func tick() { if let (time, page) = due, now >= time { due = nil; go(page) } }
    func text() async -> [ScreenItem] { now += 0.02; tick(); return pages[at]!.items.filter { !$0.control } }
    func controls() async -> [ScreenItem]? { now += 0.03; tick(); return describes ? pages[at]!.items.filter(\.control) : nil }
    func pause(_ seconds: Double) async { now += seconds; tick() }
    func say(_ text: String) { spoken.append(text) }
    func perform(_ gesture: Gesture) async -> Bool {
        sent.append(gesture)
        now += 0.03
        if dead { return true }
        switch gesture {
        case .open(let app): guard pages[app] != nil else { return false }; view += 1; due = (now + 0.2, app)
        case .tap(let x, let y):
            guard let index = pages[at]!.items.firstIndex(where: { $0.box.contains(CGPoint(x: x, y: y)) }) else { return true }
            if let on = pages[at]!.items[index].on { pages[at]!.items[index].on = !on; changedAt = now } else if let next = pages[at]!.goes[pages[at]!.items[index].words] { due = (now + 0.1 + pages[next]!.slow, next) }
        default: if let next = pages[at]!.goes["scroll"] { due = (now + 0.05, next) }
        }
        return true
    }
}
private func item(_ words: String, _ y: Double, x: Double = 0.1, w: Double = 0.4, on: Bool? = nil, control: Bool = false) -> ScreenItem {
    ScreenItem(words: words, box: CGRect(x: x, y: y, width: w, height: 0.04), control: control || on != nil, on: on)
}

@main struct PlanChecks {
    static func main() async throws {
        format()
        finder()
        await executor()
        try await memory()
        try services()
        try signIn()
        try seal()
        ears()
        thermalAndVoiceGate()
        print("Passed \(checks) planner checks")
    }

    static func format() {
        check(try PlanStep.read(#"{"do":"tap","on":"Wi-Fi","at":[500,250],"expect":"Networks"}"#) == PlanStep(act: .tap(.init(words: "Wi-Fi", spot: CGPoint(x: 0.5, y: 0.25))), check: .shows("Networks"), line: #"{"do":"tap","on":"Wi-Fi","at":[500,250],"expect":"Networks"}"#), "tap")
        check(try PlanStep.read(#"{"do":"tap","on":"Wi-Fi","set":"off"}"#).act == .set(.init(words: "Wi-Fi"), false), "set")
        check(try PlanStep.read(#"{"do":"all","set":"off","only":"AM","skip":["7:30"]}"#).act == .all(.init(on: false, only: "AM", skip: ["7:30"])), "all")
        check(try PlanStep.read(#"{"do":"press","key":"home"}"#).act == .move([.home]), "home")
        check(try PlanStep.read(#"{"do":"press","key":"delete","times":3}"#).act == .move([.erase, .erase, .erase]), "delete")
        check(try PlanStep.read(#"{"do":"wait","seconds":900}"#).act == .wait(nil, 10), "a long wait is cut")
        check(try PlanStep.read(#"{"do":"done"}"#).ends, "done ends")
        for bad in [#"{"do":"fly"}"#, #"{"do":"tap"}"#, #"{"do":"tap","at":[1200,10]}"#, #"{"do":"tap","at":[1]}"#, #"[1]"#, "hello", #"{"do":"type","text":""}"#, #"{"do":"tap","on":"A","expect":{"near":"B"}}"#, #"{"do":"drag","from":[1,1]}"#, #"{"do":"all"}"#, #"{"do":"open","app":""}"#] {
            check(refused(bad) != nil, bad)
        }
        var reader = PlanReader(), lines = [String]()
        for piece in ["Sure:\n```json\n{\"do\":\"op", "en\",\"app\":\"Clock\"}", "\n{\"do\":\"look\"}\n``", "`"] { lines += reader.add(piece) }
        lines += reader.finish()
        check(lines == [#"{"do":"open","app":"Clock"}"#, #"{"do":"look"}"#], "fences and talk are dropped, not steps: \(lines)")
        var early = PlanReader()
        check(early.add(#"{"do":"look"}"#).count == 1 && early.finish().isEmpty, "a whole object needs no newline and counts once")
    }

    static func finder() {
        let page = [item("Play", 0.2), item("Playlists", 0.3), item("Play Next", 0.4), item("Delete", 0.5), item("Delete", 0.8), item("9:41", 0.01), item("WiFi", 0.6)]
        check(ScreenFinder.find("Play", in: page) == .one(page[0]), "whole words win")
        check(ScreenFinder.find("Delete", in: page) == .several(2), "two alike are not guessed between")
        check(ScreenFinder.find("Delete", in: page, near: CGPoint(x: 0.3, y: 0.82)) == .one(page[4]), "a place decides")
        check(ScreenFinder.find("Delete", in: page, near: CGPoint(x: 0.3, y: 0.67)) == .several(2), "a place in the middle doesn't")
        check(ScreenFinder.find("Pause", in: page) == .none, "missing")
        check(ScreenFinder.find("9:41", in: page) == .none, "the status bar is not the page")
        check(ScreenFinder.find("Dlsplay", in: [item("Display", 0.4)]) == ScreenFinder.find("Display", in: [item("Display", 0.4)]), "letters that look alike")
        let twice = [item("Wi-Fi", 0.3), ScreenItem(words: "Wi-Fi", box: CGRect(x: 0.05, y: 0.29, width: 0.9, height: 0.06), control: true, on: true)]
        if case .one(let found) = ScreenFinder.find("Wi-Fi", in: twice) { check(found.on == true && found.press.x > 0.8, "a switch is pressed at its knob") } else { check(false, "read twice is one") }
        check(ScreenFinder.shows("Appearance", in: [item("APPEARANCE", 0.2)]) && !ScreenFinder.shows("Appear", in: [item("Appearance", 0.2)]), "whole words, any case")
    }

    @MainActor static func executor() async {
        func phone() -> DrawnPhone {
            let phone = DrawnPhone()
            phone.pages = ["Home": .init(items: [item("Maps", 0.5)]),
                           "Settings": .init(items: [item("Display", 0.3), item("Sound", 0.4), item("Sound", 0.7)], goes: ["Display": "Display"]),
                           "Display": .init(items: [item("Appearance", 0.2), item("Bold Text", 0.5, w: 0.8, on: false)], slow: 0.6),
                           "Alarms": .init(items: [item("7:30 AM", 0.3, w: 0.8, on: true), item("8:00 AM", 0.4, w: 0.8, on: true), item("9:00 PM", 0.5, w: 0.8, on: true)], goes: ["scroll": "Alarms 2"]),
                           "Alarms 2": .init(items: [item("10:00 AM", 0.3, w: 0.8, on: true), item("11:00 AM", 0.4, w: 0.8, on: false)])]
            phone.go("Home")
            return phone
        }
        func run(_ hands: PlanExecutor, _ line: String) async -> PlanExecutor.Outcome { await hands.run(try! PlanStep.read(line)) }

        var p = phone(), hands = PlanExecutor(p)
        hands.saw(p.frame)
        do { let got = await run(hands, #"{"do":"open","app":"Settings","expect":"Display"}"#); check(got.fine, "open") }
        do { let got = await run(hands, #"{"do":"tap","on":"Display","expect":"Appearance"}"#); check(got.fine && p.at == "Display", "a page nobody saw, by its words") }
        do { let got = await run(hands, #"{"do":"tap","on":"Bold Text","set":"on"}"#); check(got == .did("Bold Text is on."), "switch on") }
        var before = p.sent.count
        do { let got = await run(hands, #"{"do":"tap","on":"Bold Text","set":"on"}"#); check(got == .already("Bold Text was already on.") && p.sent.count == before, "already on isn't touched") }

        p = phone(); hands = PlanExecutor(p); p.go("Settings"); hands.saw(p.frame)
        before = p.sent.count
        if case .held(let why) = await run(hands, #"{"do":"tap","on":"Sound"}"#) { check(why.contains("2") && p.sent.count == before, "ambiguous sends nothing") } else { check(false, "ambiguous") }
        do { let got = await run(hands, #"{"do":"tap","on":"Sound","at":[300,420]}"#); check(got.fine, "with a place") }
        if case .held = await run(hands, #"{"do":"tap","on":"Nowhere"}"#) {} else { check(false, "missing is held") }

        // Rows further down, and under the search bar that floats over a list.
        p = phone(); hands = PlanExecutor(p); hands.saw(p.frame)
        p.pages["Settings"] = .init(items: [item("General", 0.6), item("Display", 0.955), item("Search", 0.925)], goes: ["Display": "Nowhere", "Search": "Nowhere", "scroll": "Settings 2"])
        p.pages["Settings 2"] = .init(items: [item("Display", 0.7), item("Search", 0.925)], goes: ["Display": "Display", "scroll": "Settings 3"])
        p.pages["Settings 3"] = .init(items: [item("Privacy", 0.5), item("Search", 0.925)], goes: ["Privacy": "Display"])
        _ = await run(hands, #"{"do":"open","app":"Settings"}"#)
        do { let got = await run(hands, #"{"do":"tap","on":"Display","expect":"Appearance"}"#); check(got.fine && p.at == "Display", "a row under the search bar") }
        _ = await run(hands, #"{"do":"open","app":"Settings"}"#)
        do { let got = await run(hands, #"{"do":"tap","on":"Privacy","expect":"Appearance"}"#); check(got.fine && p.at == "Display", "a row further down") }
        _ = await run(hands, #"{"do":"open","app":"Settings"}"#); before = p.sent.count
        if case .held = await run(hands, #"{"do":"tap","on":"Nowhere"}"#) { check(p.sent.count - before <= 5, "scrolling ends with the page") } else { check(false, "missing further down") }

        // A place from an old picture is void once the page changed.
        p = phone(); hands = PlanExecutor(p); hands.saw(p.frame); p.go("Settings"); before = p.sent.count
        if case .held = await run(hands, #"{"do":"tap","at":[300,520]}"#) { check(p.sent.count == before, "nothing sent") } else { check(false, "stale place") }
        p.view += 1

        // Sent without the result: reported as unsure, and sent once.
        p = phone(); hands = PlanExecutor(p); p.go("Settings"); hands.saw(p.frame); p.dead = true; before = p.sent.count
        if case .unsure = await run(hands, #"{"do":"tap","on":"Display","at":[300,320],"expect":"Appearance"}"#) { check(p.sent.count == before + 1, "never sent again") } else { check(false, "unsure") }
        p.dead = false
        do { let got = await run(hands, #"{"do":"open","app":"Nope"}"#); check(got.fine == false, "no such app") }

        p = phone(); hands = PlanExecutor(p); p.go("Alarms"); hands.saw(p.frame)
        let swept = await run(hands, #"{"do":"all","set":"off","only":"AM","skip":["7:30"]}"#)
        check(swept.fine && swept.note.hasPrefix("2 changed"), "all: \(swept)")
        check(p.pages["Alarms"]!.items.map(\.on) == [true, false, true] && p.pages["Alarms 2"]!.items.map(\.on) == [false, false], "only the right ones")

        p = phone(); hands = PlanExecutor(p); p.go("Alarms"); hands.saw(p.frame); p.describes = false; before = p.sent.count
        if case .held = await run(hands, #"{"do":"all","set":"off"}"#) { check(p.sent.count == before, "blind sweep sends nothing") } else { check(false, "blind sweep") }
        if case .held = await run(hands, #"{"do":"tap","on":"8:00 AM","set":"off"}"#) { check(p.sent.count == before, "unknown state isn't flipped") } else { check(false, "unknown state") }

        p = phone(); hands = PlanExecutor(p)
        check((try? PlanStep.read(#"{"do":"confirm","text":"Pay?"}"#)) == nil && !PlanPrompt.rules().contains("confirm"), "nothing waits for a yes")
        p.alive = false
        if case .held = await run(hands, #"{"do":"tap","on":"Maps"}"#) {} else { check(false, "gone") }
        // Monotonic fencing token drops stale gestures when epoch advances.
        p = phone(); p.go("Settings"); p.epoch = 5; before = p.sent.count
        let staleOk = await p.perform(.tap(0.2, 0.3), epoch: 4)
        check(!staleOk && p.sent.count == before, "stale fencing token rejected")
        let freshOk = await p.perform(.tap(0.2, 0.3), epoch: 5)
        check(freshOk && p.sent.count == before + 1, "current fencing token accepted")
    }

    static func memory() async throws {
        let good = try [#"{"do":"open","app":"Settings"}"#, #"{"do":"tap","on":"Display","at":[500,300],"expect":"Appearance"}"#, #"{"do":"done","text":"Open."}"#].map { try PlanStep.read($0) }
        let fine = good.map { _ in PlanExecutor.Outcome.did("") }
        var memory = RouteMemory()
        memory.learn("Open display settings!", good, outcomes: fine)
        let route = memory.recall("open display  settings")
        check(route?.count == 3, "the same words, written another way")
        if case .tap(let target) = route?[1].act { check(target.spot == nil && target.words == "Display", "places are forgotten") } else { check(false, "tap") }
        check(memory.recall("open sound settings") == nil, "other words")
        for bad in [#"{"do":"type","text":"secret"}"#, #"{"do":"tap","at":[1,1],"expect":"A"}"#, #"{"do":"tap","on":"Buy"}"#, #"{"do":"scroll"}"#] {
            var other = RouteMemory()
            other.learn("x", [good[0], try PlanStep.read(bad), good[2]], outcomes: fine)
            check(other.routes.isEmpty, "not kept: \(bad)")
        }
        var shaky = RouteMemory()
        shaky.learn("x", good, outcomes: [.did(""), .unsure(""), .did("")])
        check(shaky.routes.isEmpty, "only what went right")
        memory.result("open display settings", worked: false)
        check(memory.recall("open display settings") != nil, "one bad day")
        memory.result("open display settings", worked: false)
        check(memory.recall("open display settings") == nil, "two and it's gone")
        for index in 0..<130 { memory.learn("request \(index)", good, outcomes: fine, at: Date(timeIntervalSince1970: Double(index))) }
        check(memory.routes.count == RouteMemory.most && memory.recall("request 129") != nil && memory.recall("request 3") == nil, "bounded")
    }

    static func services() throws {
        let turn = ModelTurn(rules: "RULES", messages: [.init(owner: true, "hi"), .init(owner: false, "{}"), .init(owner: true, "now", image: Data([1, 2, 3]))])
        func body(_ kind: ProviderKind, _ change: (inout ProviderSetup) -> Void = { _ in }) throws -> (URLRequest, [String: Any], String) {
            var setup = ProviderSetup(kind)
            if setup.model.isEmpty { setup.model = "m" }
            change(&setup)
            let request = try ProviderWire.request(kind, setup, key: "KEY", turn)
            return (request, try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any], String(decoding: request.httpBody!, as: UTF8.self))
        }
        let (plan, fields, _) = try body(.chatGPT)
        check(plan.url?.absoluteString == "https://api.openai.com/v1/responses" && plan.value(forHTTPHeaderField: "Authorization") == "Bearer KEY", "plan address")
        check(fields["store"] as? Bool == false && fields["stream"] as? Bool == true, "plan needs both")
        for banned in ["max_output_tokens", "temperature", "top_p", "user", "metadata", "previous_response_id", "truncation"] { check(fields[banned] == nil, "plan refuses " + banned) }
        check((fields["input"] as? [[String: Any]])?.allSatisfy { $0["role"] as? String != "system" } == true, "no system items")
        let (claude, _, words) = try body(.claude)
        check(claude.value(forHTTPHeaderField: "x-api-key") == "KEY" && claude.value(forHTTPHeaderField: "Authorization") == nil && words.contains("ephemeral") && words.contains("AQID"), "claude")
        let (gemini, _, asked) = try body(.gemini)
        check(gemini.url?.absoluteString.hasSuffix(":streamGenerateContent?alt=sse") == true && gemini.value(forHTTPHeaderField: "x-goog-api-key") == "KEY" && asked.contains("thinkingLevel"), "gemini")
        check(!(gemini.url?.absoluteString.contains("KEY") ?? true), "a key is never in an address")
        // Only the open one has an address of its own.
        check(try body(.claude) { $0.base = "https://evil.example" }.0.url?.host() == "api.anthropic.com", "a key goes to its own service only")
        check(try body(.compatible) { $0.base = "http://mac.local:11434/v1/" }.0.url?.absoluteString == "http://mac.local:11434/v1/chat/completions", "at home")
        for (address, fine) in [("http://192.168.1.4:1", true), ("http://10.0.0.2", true), ("http://172.20.0.1", true), ("http://localhost:1", true), ("https://a.example", true),
                                ("http://a.example", false), ("http://172.40.0.1", false), ("http://8.8.8.8", false), ("http://192.168.1.4.evil.example", false), ("ftp://10.0.0.1", false)] {
            check(ProviderWire.allowed(URL(string: address)!, key: "") == fine, address)
        }
        func read(_ kind: ProviderKind, _ line: String) -> ProviderWire.Event? { try? ProviderWire.read(kind, line) }
        check(read(.openAI, #"data: {"type":"response.output_text.delta","delta":"a"}"#) == .text("a") && read(.chatGPT, #"data: {"type":"response.completed"}"#) == .done, "responses")
        check(read(.claude, #"data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"b"}}"#) == .text("b") && read(.claude, #"data: {"type":"content_block_delta","delta":{"type":"thinking_delta","thinking":"x"}}"#) == nil && read(.claude, "event: ping") == nil, "messages")
        check(read(.gemini, #"data: {"candidates":[{"content":{"parts":[{"text":"t","thought":true},{"text":"c"}]}}]}"#) == .text("c"), "gemini without thoughts")
        check(read(.openRouter, #"data: {"choices":[{"delta":{"content":"d"}}]}"#) == .text("d") && read(.compatible, "data: [DONE]") == .done && read(.openRouter, ": OPENROUTER PROCESSING") == nil, "completions")
        func fault(_ kind: ProviderKind, _ line: String) -> ProviderFault.Kind? { do { _ = try ProviderWire.read(kind, line); return nil } catch { return (error as? ProviderFault)?.kind } }
        check(fault(.chatGPT, #"data: {"type":"response.failed","response":{"error":{"code":"subscription_sharing_usage_limit_exceeded"}}}"#) == .allowance, "allowance")
        check(fault(.claude, #"data: {"type":"error","error":{"type":"overloaded_error"}}"#) == .busy, "overloaded")
        check(ProviderWire.fault(429, body: Data(#"{"error":{"code":"subscription_sharing_usage_limit_exceeded"}}"#.utf8)).kind == .allowance && ProviderWire.fault(401, body: Data(#"{"detail":"x"}"#.utf8)).kind == .key && ProviderWire.fault(500, body: Data()).kind == .service, "statuses")
        check(!ProviderWire.fault(400, body: Data(#"{"error":{"code":"bad: my secret screen!"}}"#.utf8)).code.contains(" "), "no sentences in a report")
        check(ProviderWire.models(.chatGPT, Data(#"{"models":[{"slug":"a","display_name":"A","visibility":"list"},{"slug":"b","visibility":"hide"}]}"#.utf8)).map(\.id) == ["a"], "plan models")
        check(ProviderWire.models(.gemini, Data(#"{"models":[{"name":"models/g","displayName":"G"}]}"#.utf8)).map(\.id) == ["g"], "gemini models")
        var book = ProviderBook(); book.chosen = .claude; book.backup = .mac; book[.claude].model = "x"
        check(try JSONDecoder().decode(ProviderBook.self, from: JSONEncoder().encode(book)) == book && book.order == [.claude, .mac], "saved whole")
    }

    static func signIn() throws {
        let new = ChatGPTPlan.address(callback: "http://127.0.0.1:1455/auth/callback", state: "S", nonce: "N", verifier: "V", host: "urn:uuid:1", returning: nil)
        let fields = Dictionary(URLComponents(url: new, resolvingAgainstBaseURL: false)!.queryItems!.map { ($0.name, $0.value!) }) { a, _ in a }
        check(fields["client_id"] == "dynamic_agent_client" && fields["agent_name_hint"] == "Kestrel" && fields["redirect_uri"] == "http://127.0.0.1:1455/auth/callback" && fields["code_challenge_method"] == "S256" && fields["scope"]?.contains("chatgpt.tokens.use.direct") == true, "first time")
        let claims = Data(#"{"iss":"https://auth.openai.com","aud":["oaiapp_1"],"nonce":"N"}"#.utf8).base64URL
        let plan = try ChatGPTPlan.read(Data(#"{"access_token":"A","refresh_token":"R","id_token":"h.\#(claims).s","expires_in":3600,"scope":"openid chatgpt.tokens.use.direct"}"#.utf8), client: "oaiapp_1")
        check(plan.carries(nonce: "N") && !plan.carries(nonce: "M"), "the answer to this sign-in")
        let again = ChatGPTPlan.address(callback: "http://127.0.0.1:1455/auth/callback", state: "S", nonce: "N", verifier: "V", host: "urn:uuid:1", returning: plan).absoluteString
        check(again.contains("client_id=oaiapp_1") && again.contains("id_token_hint") && !again.contains("agent_name_hint"), "coming back")
        check((try? ChatGPTPlan.read(Data(#"{"access_token":"A","scope":"openid"}"#.utf8), client: "x")) == nil, "without the plan's permission")
        check((try? ChatGPTPlan.code(["state": "X", "code": "c", "client_id": "oaiapp_1"], state: "S")) == nil && (try? ChatGPTPlan.code(["state": "S", "code": "c", "client_id": "dynamic_agent_client"], state: "S")) == nil, "wrong state or no registration")
        check(try ChatGPTPlan.code(["state": "S", "code": "c", "client_id": "oaiapp_1"], state: "S").client == "oaiapp_1", "right one")
        check(try ChatGPTPlan.read(Data(#"{"access_token":"B"}"#.utf8), client: "oaiapp_1", before: plan).refresh == "R", "keeps what wasn't replaced")
    }

    static func seal() throws {
        let key = Data(repeating: 7, count: 32)
        let line = try MacSeal.close(Data(#"{"text":"x"}"#.utf8), key: key, about: "id:0")
        check(try MacSeal.answer(line, key: key, id: "id", index: 0) == .text("x"), "own seal")
        check((try? MacSeal.answer(line, key: key, id: "id", index: 1)) == nil && (try? MacSeal.answer(line, key: key, id: "other", index: 0)) == nil && (try? MacSeal.answer(line, key: Data(repeating: 8, count: 32), id: "id", index: 0)) == nil, "moved, borrowed or another key")
        check(try MacPair("mobiledive://mac?h=192.168.1.5&p=8765&k=\(key.base64URL)").port == 8765, "link")
        check(try MacPair("mobiledive://mac?h=a&p=1&k=\(key.base64URL)").tag == "17b2760320b0a43a", "announced name")
        for bad in ["", "https://mac?h=a&p=1&k=" + key.base64URL, "mobiledive://mac?h=a&p=99999&k=" + key.base64URL, "mobiledive://mac?h=a&p=1&k=AAAA"] { check((try? MacPair(bad)) == nil, "bad link") }
        // Away from home.
        let link = "mobiledive://mac?h=a&p=1&k=\(key.base64URL)"
        let far = try MacPair(link + "&a=kestrel.example.ts.net"), old = Data(#"{"host":"a","port":1,"key":"\#(key.base64EncodedString())"}"#.utf8)
        check(far.away == "kestrel.example.ts.net" && MacPair.place("m.ts.net")?.port == 443 && MacPair.place("m.ts.net:8443")?.port == 8443, "internet address")
        for bad in ["", "a b", "a/b", "a:0", "a:x", "a:1:2", "é.net"] { check(MacPair.place(bad) == nil, "bad internet address \(bad)") }
        check(try JSONDecoder().decode(MacPair.self, from: old).away == nil, "a pairing from before")
        ProviderVault.kept["mac"] = old
        let near = try MacPair(link)
        MacPair.learn(Data("{}".utf8), for: near); check(MacPair.saved?.away == nil, "nothing to learn")
        MacPair.learn(Data(#"{"away":"bad/one"}"#.utf8), for: near); check(MacPair.saved?.away == nil, "not an address")
        var stranger = near; stranger.key = Data(repeating: 9, count: 32)
        MacPair.learn(Data(#"{"away":"m.ts.net"}"#.utf8), for: stranger); check(MacPair.saved?.away == nil, "another Mac's hello")
        MacPair.learn(Data(#"{"away":"m.ts.net"}"#.utf8), for: near); check(MacPair.saved?.away == "m.ts.net" && MacPair.saved?.host == "a", "learned from the Mac")
        for last in [MacLink.Way.address, .name, .away] {
            let ways = MacLink.order(last: last, away: true)
            check(ways.last?.way == .away && ways.dropLast().allSatisfy { $0.wait < ways.last!.wait } && MacLink.order(last: last, away: false).count == 2, "the Wi-Fi goes first")
            check((150...250).contains(ways.last!.wait), "Wi-Fi fallback in 150-250 ms")
            let cell = MacLink.order(last: last, away: true, network: .cellular)
            check(cell.count == 1 && cell[0].way == .away && cell[0].wait == 0, "5G starts Funnel at 0 ms")
        }
        // Lines from Bridge/seal.mjs, given by the script that runs this.
        if CommandLine.arguments.count > 1 {
            let list = try MacSeal.close(Data(#"{"models":["a:b"],"choices":[{"id":"a:b","name":"B","maker":"A","efforts":["low"]}]}"#.utf8), key: key, about: "id:0")
            check(try MacSeal.answer(list, key: key, id: "id", index: 0) == .models([ModelChoice(id: "a:b", name: "B", maker: "A", efforts: ["low"])]), "models with levels")
            let people = try MacSeal.close(Data(#"{"accounts":[{"maker":"codex","service":"Codex","id":"work","name":"Work","email":"w@x.y","plan":"Team"},{"id":"nobody"}]}"#.utf8), key: key, about: "id:0")
            check(try MacSeal.answer(people, key: key, id: "id", index: 0) == .accounts([MacAccount(maker: "codex", service: "Codex", account: "work", name: "Work", email: "w@x.y", plan: "Team")]), "accounts on the Mac")
            let out = try MacSeal.close(Data(#"{"error":"account"}"#.utf8), key: key, about: "id:0")
            do { _ = try MacSeal.answer(out, key: key, id: "id", index: 0); check(false, "signed out") } catch { check(error as? ProviderFault == ProviderFault(kind: .key, code: "mac-account"), "signed out") }
            let asked = try MacSeal.question("plan", nil, model: "codex:x", effort: nil, accounts: ["codex": "work"], key: key)
            let sent = try JSONSerialization.jsonObject(with: MacSeal.open(asked.line.trimmingCharacters(in: .newlines), key: key, about: "ask")) as? [String: Any]
            check(sent?["accounts"] as? [String: String] == ["codex": "work"], "the account goes along")
            var accounts = MacAccounts(known: [MacAccount(maker: "codex", service: "Codex", account: "main", name: "Personal"), MacAccount(maker: "codex", service: "Codex", account: "work", name: "Work"), MacAccount(maker: "claude", service: "Claude Code", account: "main", name: "Main")])
            check(accounts.makers == ["codex", "claude"] && accounts.use("codex")?.one.name == "Personal" && accounts.use("claude")?.several == false, "main unless picked")
            accounts.chosen["codex"] = "work"
            check(accounts.use("codex")?.one.name == "Work", "the picked account")
            accounts.chosen["codex"] = "gone"
            check(accounts.use("codex") == nil, "never quietly another account")
            check(try MacSeal.answer(CommandLine.arguments[1], key: key, id: "node", index: 3) == .text("from node"), "the bridge's seal")
            print("ASK " + (try MacSeal.question("plan", ModelTurn(rules: "r", messages: [.init(owner: true, "héllo")]), model: "claude:sonnet", effort: nil, key: key).line), terminator: "")
            if CommandLine.arguments.count > 2 {
                let hex = CommandLine.arguments[2]
                var payload = Data()
                var idx = hex.startIndex
                while idx < hex.endIndex {
                    let next = hex.index(idx, offsetBy: 2)
                    payload.append(UInt8(hex[idx..<next], radix: 16)!)
                    idx = next
                }
                check(try MacSeal.binaryAnswer(payload, key: key, streamId: 9, seq: 0) == .text("binary node"), "v2 binary answer from node")
                let bin = try MacSeal.binaryQuestion("plan", ModelTurn(rules: "r", messages: [.init(owner: true, "héllo", image: Data([0xff, 0xd8, 0xff, 0xe0]))]), model: "claude:sonnet", effort: nil, key: key, streamId: 7)
                print("BINASK " + bin.frame.map { String(format: "%02x", $0) }.joined())
            }
        }
    }

    static func ears() {
        var end = EarsEnd()
        end.begin(at: 10)
        check(!end.ends(quiet: 5, now: 15), "nobody spoke")
        check(!end.ends(quiet: 12, now: 12.3) && end.ends(quiet: 12, now: 12.5), "a short quiet after the voice")
        end.hold()
        check(!end.ends(quiet: 12, now: 13) && end.ends(quiet: 12, now: 13.4), "an open end waits longer")
        end.begin(at: 20)
        check(!end.ends(quiet: 30, now: 30) && !end.ends(quiet: 49.9, now: 49.9) && end.ends(quiet: 50, now: 50), "music never gets quiet")
        end.begin(at: 100)
        check(!end.ends(quiet: 400, now: 400), "a first word after a long silence isn't cut off")
        var soft = EarsEnd()
        soft.begin(at: 100)
        check(!soft.ends(quiet: 90, written: 100.2, now: 105) && !soft.ends(quiet: 90, written: 103, now: 104) && soft.ends(quiet: 90, written: 103, now: 104.3), "a soft voice counts, leftovers don't")
        // Loud, but written down only after it was looked at: not a leftover.
        var late = EarsEnd()
        late.begin(at: 100); late.nothing(at: 102)
        check(!late.ends(quiet: 101.5, written: 102.3, now: 103) && late.ends(quiet: 101.5, written: 102.3, now: 103.6), "text that comes late isn't lost")
        for (words, meant) in [("Wait.", Steer.wait), ("No, hold on", .wait), ("Kestrel, stop", .stop), ("Okay, continue.", .goOn), ("never mind", .stop)] { check(Steer.read(words) == meant, "steering: \(words)") }
        for words in ["stop the timer", "wait for the download", "continue watching the show", "don't stop", "no", "cancel my booking", ""] { check(Steer.read(words) == nil, "not steering: \(words)") }
        let question = Echo("Should I book the earlier table or the later one?", at: 10), said = Echo("Dark mode is on.", at: 10)
        check(said.matches("dark mode is on") && question.matches("should i book the earlier table or the later"), "its own voice")
        check(!question.matches("book the later one") && !question.matches("the earlier table please") && !said.matches("turn dark mode off again"), "an answer in the same words")
        check(!Echo("Say stop to stop.", at: 0).matches("stop") && !said.over(at: 12) && said.over(at: 16), "an echo ends")
        // Short 1-3 word interims of Kestrel's own voice must be recognized as echo so TTS never cuts itself off.
        let longReply = Echo("I checked your calendar and you have three meetings tomorrow.", at: 10)
        check(longReply.matchesInterim("I checked") && longReply.matchesInterim("I check") && longReply.matchesInterim("checked your calendar"), "short TTS interim echo filtered")
        check(longReply.matches("I checked your colander and you have free meetings tomorrow"), "a misheard echo is still an echo")
        check(!longReply.interrupted(by: "I checked your colander and you have free meetings tomorrow"), "and doesn't cut the answer off")
        check(longReply.interrupted(by: "open Spotify and play something") && !longReply.interrupted(by: "you have three"), "its owner does")
        check(said.after("Dark mode is on. Now open Maps") == "Now open Maps" && longReply.after("I checked your colander and you have three meetings tomorrow, what's the first?") == "what's the first?", "a follow-up behind the answer is kept")
        let paris = Echo("The capital of France is Paris.", at: 10)
        check(paris.murmurs("the capital", at: 11) && paris.murmurs("Paris", at: 13) && !paris.murmurs("Paris", at: 16) && !paris.murmurs("stop", at: 11) && !paris.murmurs("the weather", at: 11), "a word or two of its own voice isn't a request")
        check(Echo("Yes, Paris is the capital of France.", at: 10).after("Paris is the capital of tell me one short fact about birds") == "tell me one short fact about birds", "also when the end of the answer was talked over")
        check(said.after("dark mode is on") == nil && said.after("turn dark mode off again") == nil && said.after("which lamp is on the table") == nil, "and nothing else is cut")
        check(longReply.stopped(by: "I checked your calendar and stop") && !longReply.stopped(by: "I checked your calendar") && !Echo("I will stop there.", at: 0).stopped(by: "I will stop"), "stop is heard over an answer")
        check(!longReply.matchesInterim("stop") && !longReply.matchesInterim("wait") && !longReply.matchesInterim("open Spotify right now please"), "steering and distinct user utterances pass")

        // Fast swipe flicks in all 4 directions and explicit from/to (duration < 0.15s so HID driver skips braking).
        for way in ["up", "down", "left", "right"] {
            let step = try! PlanStep.read(#"{"do":"swipe","way":"\#(way)","at":[500,600]}"#)
            if case .move(let gestures) = step.act, case let .drag(_, _, _, _, d) = gestures.first {
                check(d < 0.15 && gestures.first!.valid, "fast swipe \(way) valid flick")
            } else { check(false, "swipe \(way) parsed as move") }
        }
        let customSwipe = try! PlanStep.read(#"{"do":"swipe","from":[500,720],"to":[500,80]}"#)
        if case .move(let g) = customSwipe.act, case let .drag(x, y, _, v, d) = g.first {
            check(abs(x - 0.5) < 0.01 && y > 0.7 && v < 0.1 && d < 0.15, "custom from/to fast swipe")
        } else { check(false, "custom from/to swipe parsed") }
        let fastDrag = try! PlanStep.read(#"{"do":"drag","from":[500,700],"to":[500,100],"fast":true}"#)
        if case .move(let g) = fastDrag.act, case let .drag(_, _, _, _, d) = g.first {
            check(d < 0.15, "drag with fast:true uses flick duration")
        } else { check(false, "fast drag parsed") }
        if case let .drag(_, y1, _, y2, d)? = PhoneMove.instant("swipe up") {
            check(y2 < y1 && d < 0.15, "instant voice swipe up uses fast flick")
        } else { check(false, "instant swipe up") }
        check(EarsEnd.hanging("open settings and tell me") && !EarsEnd.hanging("text me"), "tell me what")
        check(EarsEnd.hanging("turn on") && !EarsEnd.hanging("turn it on") && !EarsEnd.hanging("which version of iOS am I on") && !EarsEnd.hanging("which version of iOS I am on"), "on")
        check(EarsEnd.hanging("open settings and") && !EarsEnd.hanging("open settings"), "open ends")
        var long = Headway(at: 0)
        for turn in 1...200 { long.turn(moved: turn % 6 == 0, at: Double(turn) * 3) }
        check(long.verdict(at: 600) == nil, "a long request that gets somewhere goes on")
        for turn in 1...5 { long.turn(moved: false, at: 600 + Double(turn)) }
        check(long.stalled && long.verdict(at: 606) == nil, "it's told to try another way first")
        for turn in 6...12 { long.turn(moved: false, at: 600 + Double(turn)) }
        check(long.verdict(at: 640) == nil && long.verdict(at: 661) != nil, "then a minute without any change ends it")
        long.rested(at: 700)
        check(long.verdict(at: 701) == nil, "a wait its owner asked for isn't being stuck")
        var dark = Headway(at: 0)
        for tick in 0..<200 { dark.blind(at: Double(tick) * 0.08) }
        check(dark.verdict(at: 16) == nil && dark.verdict(at: 21) != nil, "a black screen for a few seconds is fine")
        dark.sees()
        check(dark.verdict(at: 40) == nil, "the picture came back")
        var runaway = Headway(at: 0)
        for turn in 0..<Headway.most { runaway.turn(moved: true, at: Double(turn)) }
        check(runaway.verdict(at: 400) != nil, "a runaway ends")
        let goal = ModelTurn.Message(owner: true, "The owner says: do all of it")
        var talk = [goal, .init(owner: false, "plan")]
        for turn in 0..<100 { talk += [.init(owner: true, "report \(turn)"), .init(owner: false, "plan \(turn)")]; talk = ModelTurn.shortened(talk, keeping: goal) }
        check(talk.first == goal && talk.count <= 62 && talk.last?.text == "plan 99" && talk.filter { $0 == goal }.count == 1, "a long request keeps its goal")
        check(zip(talk, talk.dropFirst()).allSatisfy { $0.owner != $1.owner }, "and the turns still alternate")
        // Semantic endpointing accelerates complete commands and stays event-driven when idle.
        var sem = EarsEnd()
        sem.begin(at: 50)
        check(sem.nextWakeDelay(quiet: 40, written: 40, now: 51) == nil, "zero wakeups during silence")
        check(EarsEnd.classify("stop") == .immediateCommand && EarsEnd.classify("open maps") == .shortCommand && EarsEnd.classify("turn on dark mode") == .shortCommand, "short command classification")
        check(EarsEnd.classify("open") == .incomplete && EarsEnd.classify("search for") == .incomplete, "incomplete clause classification")
        check(!sem.ends(quiet: 52, now: 52.10, text: "stop") && sem.ends(quiet: 52, now: 52.18, text: "stop"), "stop finalizes at ~160ms")
        check(!sem.ends(quiet: 52, now: 52.4, text: "open my notes") && sem.ends(quiet: 52, now: 52.52, text: "open my notes"), "a short command may still go on")
    }

    static func thermalAndVoiceGate() {
        // 1. Thermal envelope progressively sheds optional compute before OS throttling.
        let nominal = ThermalEnvelope.Policy.resolve(state: .nominal, lowPower: false)
        let fair = ThermalEnvelope.Policy.resolve(state: .fair, lowPower: false)
        let lowPower = ThermalEnvelope.Policy.resolve(state: .nominal, lowPower: true)
        let serious = ThermalEnvelope.Policy.resolve(state: .serious, lowPower: false)
        let critical = ThermalEnvelope.Policy.resolve(state: .critical, lowPower: false)
        check(nominal.activeCaptureFPS > fair.activeCaptureFPS && fair.activeCaptureFPS > serious.activeCaptureFPS && serious.activeCaptureFPS > critical.activeCaptureFPS, "monotonic capture FPS shedding")
        check(lowPower == fair, "low power mode proactively steps down to fair tier")
        check(nominal.allowPreemptive && nominal.allowNeuralTTS && !serious.allowPreemptive && !serious.allowNeuralTTS && critical.pauseMetal, "sheds optional compute under serious/critical thermal load")

        // 2. VAD gates silence completely and flushes pre-roll on speech onset.
        let vad = VoiceActivityGate(preRollFrames: 5, hangoverFrames: 4)
        let silence = Data(repeating: 0, count: 640)
        for _ in 0..<25 {
            let (d, spoke) = vad.process(pcm16: silence)
            if case .drop = d {} else { check(false, "silence must be gated") }
            check(!spoke, "silence is not speech")
        }
        check(vad.currentStats.gatedFrames == 25 && vad.currentStats.forwardedFrames == 0, "0 ASR frames during silence")
        var speechSamples = [Int16](repeating: 0, count: 320)
        for i in 0..<320 { speechSamples[i] = Int16(sin(Double(i) * 0.25) * 6000).littleEndian }
        let speechPCM = speechSamples.withUnsafeBufferPointer { Data(buffer: $0) }
        let (onset, spoke) = vad.process(pcm16: speechPCM)
        if case .flush(let batch) = onset { check(batch.count == 6 && spoke, "flushes 5 pre-roll + onset frame") } else { check(false, "speech onset flushes pre-roll") }

        // 3. AEC suppresses pure speaker echo while letting louder near-end barge-in pass.
        let aec = EchoCanceller()
        var ref = [Float](repeating: 0, count: 3200)
        for i in 0..<ref.count { ref[i] = 0.25 * sin(Float(i) * 0.12) + 0.1 * cos(Float(i) * 0.31) }
        aec.pushReference(ref, sampleRate: 16_000, at: 100.0)
        var echoFrame = [Float](repeating: 0, count: 320)
        for i in 0..<320 { echoFrame[i] = 0.4 * ref[ref.count - 320 - 480 + i] }
        var lastRes = aec.processMic(&echoFrame, at: 100.05)
        for step in 0..<4 {
            var frame = [Float](repeating: 0, count: 320)
            for i in 0..<320 { frame[i] = 0.4 * ref[ref.count - 320 - 480 + i] }
            lastRes = aec.processMic(&frame, at: 100.07 + Double(step) * 0.02)
        }
        check(lastRes.active && !lastRes.doubleTalk, "pure TTS echo does not trigger barge-in")
        var bargeFrame = [Float](repeating: 0, count: 320)
        for i in 0..<320 { bargeFrame[i] = 0.4 * ref[ref.count - 320 - 480 + i] + 0.65 * sin(Float(i) * 0.41) }
        let bargeRes = aec.processMic(&bargeFrame, at: 100.18)
        check(bargeRes.active && bargeRes.doubleTalk, "near-end user speech triggers immediate double-talk barge-in")

        // Played in many small pieces, the end of the answer is still the end.
        let ended = EchoCanceller()
        for piece in 0..<34 { ended.pushReference(Array(ref.prefix(1600)), sampleRate: 16_000, at: 200 + Double(piece) * 0.1) }
        var follow = [Float](repeating: 0, count: 320)
        for i in 0..<320 { follow[i] = 0.02 * sin(Float(i) * 0.25) }
        check(ended.processMic(&follow, at: 203.6).active && !ended.processMic(&follow, at: 203.9).active, "its owner is heard again right after an answer")

        // 4. Deterministic sorted JSON serialization preserves byte-identical prefix caching.
        let t = ModelTurn(rules: "R", messages: [
            .init(owner: true, "u1"), .init(owner: false, "a1"),
            .init(owner: true, "u2"), .init(owner: false, "a2"),
            .init(owner: true, "u3"),
        ])
        let r1 = try! ProviderWire.request(.claude, ProviderSetup(.claude), key: "K", t).httpBody!
        let r2 = try! ProviderWire.request(.claude, ProviderSetup(.claude), key: "K", t).httpBody!
        check(r1 == r2, "byte-identical JSON request body")
        let s1 = String(decoding: r1, as: UTF8.self)
        check(s1.components(separatedBy: "ephemeral").count - 1 == 3, "system + 2 rolling prefix cache breakpoints on Claude")
    }
}
