import CoreGraphics
import Foundation

/// The phone as a plan sees it. The live one is `PlanCall`; tests use a drawn one.
@MainActor protocol PlanPhone: AnyObject {
    var now: Double { get }
    var alive: Bool { get }
    var frame: CGImage? { get }
    /// Goes up when another app or page comes to the front.
    var view: UInt64 { get }
    /// Monotonic fencing token incremented on barge-in, steer stop/wait, view change, or fence().
    var epoch: UInt64 { get }
    /// When the picture last looked different, and when one last arrived.
    var changedAt: Double { get }
    var seenAt: Double { get }
    /// Text on the newest picture. Kept until the picture changes.
    func text() async -> [ScreenItem]
    /// Faster two-tier OCR lookup; falls back to `text()` for test doubles.
    func text(fast: Bool) async -> [ScreenItem]
    /// Controls as iOS describes them. Nil when it doesn't answer in time.
    func controls() async -> [ScreenItem]?
    func perform(_ gesture: Gesture) async -> Bool
    /// Epoch-fenced gesture delivery; stale tokens are dropped before touching the phone.
    func perform(_ gesture: Gesture, epoch: UInt64) async -> Bool
    /// Event-driven wait until either a newer screen frame arrives or `deadline` elapses.
    func waitFrame(until deadline: Double) async
    func pause(_ seconds: Double) async
    func say(_ text: String)
}

extension PlanPhone {
    var epoch: UInt64 { 0 }
    func text(fast: Bool) async -> [ScreenItem] { await text() }
    func perform(_ gesture: Gesture, epoch: UInt64) async -> Bool {
        guard self.epoch == epoch else { return false }
        return await perform(gesture)
    }
    func waitFrame(until deadline: Double) async {
        let rem = deadline - now
        await pause(min(0.015, max(0.005, rem)))
    }
}

/// Carries out a plan as it arrives. It goes on by itself while the screen is
/// what the plan expected, and stops at the first surprise. A step that may have
/// reached the phone is never sent again.
@MainActor final class PlanExecutor {
    enum Outcome: Equatable, Sendable {
        case did(String), already(String)
        /// Nothing was sent for this step.
        case held(String)
        /// It was sent, and the screen isn't what was expected.
        case unsure(String)
        var fine: Bool { switch self { case .did, .already: true; default: false } }
        var note: String { switch self { case .did(let n), .already(let n), .held(let n), .unsure(let n): n } }
    }
    private unowned let phone: any PlanPhone
    /// The picture the model saw, and the app or page it was of.
    private var picture: (image: CGImage, view: UInt64)?
    /// Something changed the page since that picture, so its places are void.
    private var left = false
    private(set) var acted = false
    /// A remembered route. Nobody looked at the screen before it, so a step that
    /// looks done already goes back to the model instead.
    var remembered = false
    init(_ phone: any PlanPhone) { self.phone = phone }

    func saw(_ image: CGImage?) {
        picture = image.map { ($0, phone.view) }
        left = false
        acted = false
    }

    func run(_ step: PlanStep, next: PlanStep? = nil) async -> Outcome {
        guard phone.alive else { return .held("The phone can't be reached right now.") }
        let before = phone.now, shown = step.check == nil ? nil : phone.frame
        if remembered, let check = step.check, step.acts {
            // An app may well open where its owner left it.
            if case .open = step.act {} else if await holds(check) { return .held("The screen already showed \(check.words).") }
        }
        /// Consecutive same-screen actions (keypad taps, multiple toggles, tap-then-type)
        /// skip full page-transition settles to maximize verified action chunking speed.
        let sameScreenBurstNext: Bool = {
            guard step.check == nil, let upcoming = next?.act else { return false }
            switch upcoming {
            case .tap(let target): return target.spot != nil
            case .type(_, _, let into): return into == nil || into?.spot != nil
            case .set(let target, _): return target.words != nil
            default: return false
            }
        }()
        let token = phone.epoch
        switch step.act {
        case .open(let app):
            guard await send([.open(app)], epoch: token) else { return .held("No app opened under the name \(app).") }
            left = true
            // When an explicit check follows, let event-driven `met(check)` detect the new page immediately.
            await settle(since: before, least: step.check == nil ? 0.18 : 0.05, most: step.check == nil ? 1.6 : 0.18, rest: step.check == nil ? 0.09 : 0.05)
        case .tap(let target):
            switch await place(target) {
            case .failure(let why): return .held(why.why)
            case .success(let spot): guard await send([.tap(spot.x, spot.y)], epoch: token) else { return .held("The tap didn't arrive.") }
            }
            if sameScreenBurstNext {
                await settle(since: before, least: 0.02, most: 0.05, rest: 0.02)
            } else if step.check != nil {
                await settle(since: before, least: 0.03, most: 0.09, rest: 0.04)
            } else {
                await settle(since: before, least: 0.07, most: 0.8, rest: 0.09)
            }
        case .hold(let target, let seconds):
            switch await place(target) {
            case .failure(let why): return .held(why.why)
            case .success(let spot): guard await send([.hold(spot.x, spot.y, seconds)], epoch: token) else { return .held("It didn't arrive.") }
            }
            await settle(since: before, least: 0.07, most: 0.85, rest: 0.09)
        case .set(let target, let on): return await flip(target, on: on, epoch: token)
        case .type(let text, let submit, let into):
            if let into {
                switch await place(into) {
                case .failure(let why): return .held(why.why)
                case .success(let spot): guard await send([.tap(spot.x, spot.y)], epoch: token) else { return .held("The field wasn't tapped.") }
                }
                await settle(since: before, least: 0.10, most: 0.40, rest: 0.07)
            }
            guard let strokes = PhoneMove.typing(text) else { return .held("The keyboard doesn't have those characters.") }
            for (index, stroke) in (strokes + (submit ? [.enter] : [])).enumerated() {
                guard await send([stroke], epoch: token) else {
                    return index == 0 && into == nil ? .held("The text didn't arrive.") : .unsure("Only part of the text may have arrived. Look before typing more.")
                }
            }
            if submit { left = true }
            await settle(since: phone.now - 0.01, least: 0.04, most: submit && step.check == nil ? 1.3 : 0.30, rest: 0.07)
        case .move(let gestures):
            for (index, gesture) in gestures.enumerated() {
                guard await send([gesture], epoch: token) else { return index == 0 ? .held("It didn't arrive.") : .unsure("Only \(index) of \(gestures.count) arrived.") }
            }
            left = true
            let burstMove: Bool = {
                guard step.check == nil, case .move = next?.act else { return false }
                return true
            }()
            if burstMove {
                await settle(since: before, least: 0.14, most: 0.35, rest: 0.08)
            } else {
                await settle(since: before, least: 0.08, most: 0.75, rest: 0.09)
            }
        case .wait(let words, let seconds):
            if let words {
                guard await met(.shows(words), within: seconds) else { return .held("\(words) didn't appear in \(Int(seconds.rounded())) seconds.") }
            } else { await phone.pause(seconds) }
            left = true
        case .all(let sweep): return await sweepAll(sweep, epoch: token)
        case .say(let text): phone.say(text)
        case .look, .ask, .answer, .done, .ignore, .hangUp: break
        }
        if let check = step.check {
            if case .on(let words) = check, case .tap(let target) = step.act, target.words == words,
               await chosen(words, since: before, shown: shown) {
                return .did("The screen changed. iOS doesn't say whether \"\(words)\" is on.")
            }
            var limit = 2.5
            if case .open = step.act { limit = 5 }
            guard await met(check, within: limit, resting: true) else {
                let why = "It was sent, but \(describe(check)) didn't come true."
                return step.acts ? .unsure(why) : .held(why)
            }
            // Wait for any in-flight navigation push/sheet animation to land before the
            // next chunked step taps, so iOS doesn't drop touches on a sliding view.
            if case .shows = check, next?.acts == true {
                await settle(since: max(before, phone.changedAt - 0.001), least: 0.06, most: 0.35, rest: 0.10)
            }
        }
        return .did("")
    }

    /// Parses an unambiguous single-step on-screen command ("tap General",
    /// "turn off Wi-Fi") that can be executed locally without calling a model.
    static func directStep(_ words: String) -> PlanStep? {
        var plain = words.lowercased().filter { $0.isLetter || $0.isNumber || $0 == " " || $0 == "&" || $0 == "-" }
            .split(separator: " ").joined(separator: " ")
        var changed = true
        while changed {
            changed = false
            for extra in ["kestrel ", "hey ", "okay ", "ok ", "please ", "can you ", "could you ", "just ", "now "]
            where plain.hasPrefix(extra) && plain.count > extra.count { plain.removeFirst(extra.count); changed = true }
            for extra in [" please", " now", " for me", " button", " toggle", " switch"]
            where plain.hasSuffix(extra) && plain.count > extra.count { plain.removeLast(extra.count); changed = true }
        }
        let blocked: Set<String> = ["and", "then", "after", "before", "in", "into", "from", "with", "to", "at", "for"]
        func cleanTarget(_ raw: String) -> String? {
            var target = raw
            if target.hasPrefix("the ") { target.removeFirst(4) }
            let parts = target.split(separator: " ").map(String.init)
            guard (1...4).contains(parts.count), !parts.contains(where: { blocked.contains($0) }) else { return nil }
            return target
        }
        for verb in ["tap ", "click ", "hit ", "select ", "press "] where plain.hasPrefix(verb) {
            guard let target = cleanTarget(String(plain.dropFirst(verb.count))),
                  !["home", "back", "return", "enter", "delete", "search", "spotlight"].contains(target) else { return nil }
            return PlanStep(act: .tap(.init(words: target)))
        }
        for verb in ["turn on ", "enable ", "switch on "] where plain.hasPrefix(verb) {
            guard let target = cleanTarget(String(plain.dropFirst(verb.count))) else { return nil }
            return PlanStep(act: .set(.init(words: target), true))
        }
        for verb in ["turn off ", "disable ", "switch off "] where plain.hasPrefix(verb) {
            guard let target = cleanTarget(String(plain.dropFirst(verb.count))) else { return nil }
            return PlanStep(act: .set(.init(words: target), false))
        }
        return nil
    }

    /// Tries a direct single-step command ONLY against what is already
    /// unambiguously visible on the current screen (no scrolling, no guessing).
    /// Returns nil without touching the phone if it isn't right here, so the
    /// caller can hand it to the model seamlessly.
    func tryDirect(_ step: PlanStep) async -> Outcome? {
        guard phone.alive else { return nil }
        let token = phone.epoch
        switch step.act {
        case .tap(let target):
            guard let words = target.words else { return nil }
            var items = await phone.text(fast: true)
            var found = ScreenFinder.find(words, in: items)
            if found == .none {
                async let accurate = phone.text(fast: false)
                async let known = phone.controls()
                items = await accurate + (await known ?? [])
                found = ScreenFinder.find(words, in: items)
            }
            guard case .one(let item) = found else { return nil }
            let before = phone.now
            guard await send([.tap(item.press.x, item.press.y)], epoch: token) else { return nil }
            await settle(since: before, least: 0.08, most: 0.6, rest: 0.08)
            return .did("")
        case .set(let target, let on):
            guard let words = target.words, let found = toggle(words, in: await phone.controls()) else { return nil }
            if found.on == on { return .already("\(words) was already \(on ? "on" : "off").") }
            guard await send([.tap(found.press.x, found.press.y)], epoch: token) else { return nil }
            return await met(on ? .on(words) : .off(words), within: 2, y: found.box.midY) ? .did("\(words) is \(on ? "on" : "off").")
                : .unsure("\(words) was tapped, but it doesn't read as \(on ? "on" : "off").")
        default:
            return nil
        }
    }
    private func describe(_ check: PlanStep.Check) -> String {
        switch check {
        case .shows(let w): "\"\(w)\" on screen"
        case .gone(let w): "\"\(w)\" gone"
        case .on(let w): "\"\(w)\" on"
        case .off(let w): "\"\(w)\" off"
        }
    }

    /// iOS describes switches, but not every choice, such as a picture with a
    /// tick below it. Waiting for a state that never comes and asking the model
    /// again cost seconds. The choice was there, was tapped, and the page is
    /// another one now that it has come to rest.
    private func chosen(_ words: String, since: Double, shown: CGImage?) async -> Bool {
        guard let shown else { return false }
        await settle(since: since, least: 0.12, most: 1.0, rest: 0.12)
        guard phone.alive, !Task.isCancelled, !(await holds(.on(words))), let known = await phone.controls(), let after = phone.frame else { return false }
        let named = known.filter { ScreenFinder.plain($0.words) == ScreenFinder.plain(words) }
        guard !named.isEmpty, named.allSatisfy({ $0.on == nil }) else { return false }
        return ScreenPatch.differs(ScreenPatch.outline(shown), ScreenPatch.outline(after))
    }

    // MARK: Acting

    private func send(_ gestures: [Gesture], epoch: UInt64? = nil) async -> Bool {
        let token = epoch ?? phone.epoch
        for gesture in gestures {
            guard phone.alive, !Task.isCancelled, phone.epoch == token else { return false }
            acted = true
            guard await phone.perform(gesture, epoch: token) else { return false }
        }
        return true
    }

    private struct Lost: Error { let why: String }
    /// A place on the picture counts while that part still looks the same. After
    /// that, or on a page the model hasn't seen, only words can find it.
    private func place(_ target: PlanStep.Target) async -> Result<CGPoint, Lost> {
        if let spot = target.spot, !left, let picture, picture.view == phone.view, let frame = phone.frame,
           let change = ScreenPatch.change(picture.image, frame, x: spot.x, y: spot.y), change <= 34 {
            return .success(spot)
        }
        guard let words = target.words else { return .failure(Lost(why: "The screen changed there before the tap. Look at the new screen.")) }
        var start = phone.now, end = start + 2.5
        var several = 0, asked = false, pages = 0, lifted = false, last = "", looks = 0
        /// The edge of a page, where no wheel or slider is in the way.
        func further(_ far: Double) async -> Bool {
            let from = phone.now
            guard await send([.drag(0.94, 0.72, 0.94, 0.72 - far, 0.25)]) else { return false }
            await settle(since: from, least: 0.26, most: 1.0, rest: 0.09)
            start = phone.now; end = start + 2.5; asked = false; looks = 0
            return true
        }
        repeat {
            // Something found in the middle of an animation isn't there anymore
            // when the finger comes down. A page that never rests can't hold it up.
            if phone.now - phone.changedAt < 0.08, phone.now - start < 1.2 {
                await phone.waitFrame(until: max(phone.now + 0.005, min(phone.changedAt + 0.08, start + 1.2)))
                continue
            }
            // Tier 1: ~7x faster OCR first.
            var items = await phone.text(fast: true)
            var found = ScreenFinder.find(words, in: items, near: left ? nil : target.spot)
            var named = words
            if found == .none, let other = ScreenFinder.renamed(words) {
                let again = ScreenFinder.find(other, in: items, near: left ? nil : target.spot)
                if again != .none { found = again; named = other }
            }
            // Tier 2: If fast OCR missed or saw duplicates, run accurate OCR and
            // iOS accessibility controls in parallel instead of serially.
            if found == .none || several > 0 {
                let needControls = !asked || phone.changedAt > end - 2.5
                async let accurate = phone.text(fast: false)
                async let known: [ScreenItem]? = needControls ? phone.controls() : nil
                let accurateItems = await accurate
                let controlItems = await known
                if needControls, controlItems != nil { asked = true }
                items = accurateItems + (controlItems ?? [])
                found = ScreenFinder.find(named, in: items, near: left ? nil : target.spot)
                if found == .none, let other = ScreenFinder.renamed(words) { found = ScreenFinder.find(other, in: items, near: left ? nil : target.spot) }
                if found == .none { looks += 1 }
            }
            switch found {
            case .one(let item):
                // The search bar at the bottom of a list floats over its rows.
                if left, !lifted, item.box.midY > 0.9, ScreenFinder.plain(words) != "search",
                   items.contains(where: { $0.box.midY > 0.9 && ScreenFinder.plain($0.words) == "search" }) {
                    lifted = true
                    guard await further(0.2) else { break }
                    continue
                }
                return .success(item.press)
            case .several(let count): several = count
            case .none: several = 0
            }
            if several > 0, phone.now - phone.changedAt > 0.25 { break }
            // On a page nobody has looked at yet, it may be further down.
            if left, several == 0, pages < 5, phone.now - max(phone.changedAt, start) > 0.25 {
                let shown = items.filter { !$0.control }.map { ScreenFinder.plain($0.words) }.joined(separator: "|")
                if shown == last { break }
                last = shown
                pages += 1
                guard await further(0.42) else { break }
                continue
            }
            // Read twice with care on a page at rest, it isn't there. The model can go on sooner.
            if several == 0, looks >= 2, phone.now - max(phone.changedAt, start) > 0.7 { break }
            await phone.waitFrame(until: min(end, phone.now + 0.06))
        } while phone.now < end && phone.alive && !Task.isCancelled
        return .failure(Lost(why: several > 0 ? "There are \(several) of \"\(words)\" on the screen. Say which with a place on the new picture." : "\"\(words)\" isn't on the screen."))
    }

    private func toggle(_ words: String, in items: [ScreenItem]?, y: Double? = nil) -> ScreenItem? {
        let named = (items ?? []).filter { $0.on != nil && ScreenFinder.plain($0.words) == ScreenFinder.plain(words) }
        guard let y else { return named.count == 1 ? named[0] : nil }
        return named.min { abs($0.box.midY - y) < abs($1.box.midY - y) }.flatMap { abs($0.box.midY - y) < 0.05 ? $0 : nil }
    }
    private func flip(_ target: PlanStep.Target, on: Bool, epoch: UInt64) async -> Outcome {
        guard let words = target.words, let found = toggle(words, in: await phone.controls()) else {
            // Without its state, tapping could turn it the wrong way.
            guard !remembered, let spot = target.spot else { return .held("Couldn't read whether \"\(target.words ?? "it")\" is on. Look at the screen.") }
            guard case .success(let at) = await place(.init(words: nil, spot: spot)) else { return .held("The screen changed there. Look at the new screen.") }
            guard await send([.tap(at.x, at.y)], epoch: epoch) else { return .held("The tap didn't arrive.") }
            await settle(since: phone.now - 0.01, least: 0.15, most: 0.8)
            return .unsure("It was tapped, but its state can't be read. Check it on the new picture.")
        }
        if found.on == on { return .already("\(words) was already \(on ? "on" : "off").") }
        guard await send([.tap(found.press.x, found.press.y)], epoch: epoch) else { return .held("The tap didn't arrive.") }
        return await met(on ? .on(words) : .off(words), within: 2, y: found.box.midY) ? .did("\(words) is \(on ? "on" : "off").")
            : .unsure("\(words) was tapped, but it doesn't read as \(on ? "on" : "off").")
    }
    /// Every matching switch in a list, scrolling as it goes. Bounded, and honest
    /// about whether it reached the end.
    private func sweepAll(_ sweep: PlanStep.Sweep, epoch: UInt64) async -> Outcome {
        var changed = 0, right = Set<String>(), last = [ScreenItem](), any = false
        func wanted(_ item: ScreenItem) -> Bool {
            guard item.on != nil, item.box.midY > 0.08, item.box.midY < 0.93 else { return false }
            if sweep.skip.contains(where: { ScreenFinder.shows($0, in: [item]) }) { return false }
            return sweep.only.map { ScreenFinder.shows($0, in: [item]) } ?? true
        }
        for page in 0..<17 {
            guard phone.epoch == epoch else { return changed == 0 ? .held("Stopped.") : .unsure("\(changed) changed before interruption.") }
            guard var items = await phone.controls() else {
                return changed == 0 ? .held("iOS didn't describe the switches here. Do them one at a time.") : .unsure("\(changed) changed, then iOS stopped describing the switches.")
            }
            if page > 0, items == last { return any ? .did("\(changed) changed, \(right.count) already \(sweep.on ? "on" : "off"). Reached the end of the list.") : .held("There are no such switches here.") }
            last = items
            while let next = items.first(where: { wanted($0) && $0.on != sweep.on }) {
                any = true
                guard changed < 32 else { return .unsure("32 changed. There may be more.") }
                guard await send([.tap(next.press.x, next.press.y)], epoch: epoch) else { return .unsure("\(changed) changed, then a tap didn't arrive.") }
                guard await met(sweep.on ? .on(next.words) : .off(next.words), within: 2, y: next.box.midY) else {
                    return .unsure("\(changed) changed. \(next.words) was tapped, but doesn't read as \(sweep.on ? "on" : "off").")
                }
                changed += 1
                left = true
                guard let again = await phone.controls() else { return .unsure("\(changed) changed, then iOS stopped describing the switches.") }
                items = again
                last = again
            }
            for item in items where wanted(item) { any = true; right.insert(item.words + "|\(page)") }
            let start = phone.now
            guard await send([.drag(0.5, 0.72, 0.5, 0.36, 0.3)], epoch: epoch) else { return .unsure("\(changed) changed, then a scroll didn't arrive.") }
            left = true
            await settle(since: start, least: 0.3, most: 1.2)
        }
        return .unsure("\(changed) changed. The list goes on.")
    }

    // MARK: Checking

    private func holds(_ check: PlanStep.Check, y: Double? = nil) async -> Bool {
        switch check {
        case .shows(let words):
            if ScreenFinder.shows(words, in: await phone.text(fast: true)) { return true }
            return ScreenFinder.shows(words, in: await phone.text(fast: false))
        case .gone(let words):
            let fastItems = await phone.text(fast: true)
            if ScreenFinder.shows(words, in: fastItems) { return false }
            let items = await phone.text(fast: false)
            // An empty reading proves nothing.
            return !items.isEmpty && !ScreenFinder.shows(words, in: items)
        case .on(let words):
            let known = await phone.controls()
            if known?.contains(where: { $0.picked && ScreenFinder.plain($0.words) == ScreenFinder.plain(words) }) == true { return true }
            return toggle(words, in: known, y: y)?.on == true
        case .off(let words): return toggle(words, in: await phone.controls(), y: y)?.on == false
        }
    }
    func met(_ check: PlanStep.Check, within limit: Double, y: Double? = nil, resting: Bool = false) async -> Bool {
        let start = phone.now, end = phone.now + limit
        while phone.alive, !Task.isCancelled {
            if await holds(check, y: y) {
                if case .gone = check {
                    // Words can vanish for a moment in the middle of an animation.
                    await phone.pause(0.10)
                    guard await holds(check) else { continue }
                }
                return true
            }
            if phone.now >= end { return false }
            // A page that has long come to rest won't turn into another one.
            if resting, phone.now - max(phone.changedAt, start) > 0.95, phone.seenAt > start { return false }
            await phone.waitFrame(until: min(end, phone.now + 0.08))
        }
        return false
    }
    /// Event-driven settle: sleeps directly to the exact rest/most deadline and wakes
    /// immediately on frame arrival instead of 12 ms polling.
    func settle(since: Double, least: Double, most: Double, rest: Double = 0.12) async {
        while phone.alive, !Task.isCancelled {
            let now = phone.now
            let spent = now - since
            if spent >= most { return }
            let still = now - phone.changedAt >= rest && phone.seenAt > since
            if spent >= least, still, phone.changedAt >= since || spent >= least + 0.25 { return }
            let needLeast = since + least
            let needRest = phone.changedAt + rest
            let needNoMove = phone.changedAt < since ? since + least + 0.25 : 0
            let nextTarget = min(since + most, max(now + 0.005, max(needLeast, max(needRest, needNoMove))))
            await phone.waitFrame(until: nextTarget)
        }
    }
}
