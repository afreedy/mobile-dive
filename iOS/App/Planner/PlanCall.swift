import CoreGraphics
import Foundation

/// A call where the phone listens and checks for itself, and a model of its
/// owner's choice writes whole plans. One answer can carry a request over many
/// pages, so most of the waiting between steps is gone.
@MainActor final class PlanCall: PhoneCall, PlanPhone {
    private let microphone = LiveVoice(rate: 16_000)
    var voice: any VoiceInput { microphone }
    private(set) var counters = [String: Int]()
    private(set) var errors = 0
    private(set) var mayRejoin = true
    private let line: ModelLine
    init(book: ProviderBook = .saved) { line = ModelLine(book) }

    var valid: (() -> Bool)?
    var clear: (() -> Bool)?
    var perform: ((Gesture) async throws -> Bool)?
    var onConnected: (() async throws -> Void)?
    var onAnswer: ((String) -> Void)?
    var onAsk: ((OwnerAsk) async -> Bool)?
    var onAsked: ((OwnerAsk) -> Void)?
    var onStep: ((SessionStep) -> Void)?
    var onFrame: (() -> Void)?
    var onError: ((FlightFault?) -> Void)?
    var onHangup: (() -> Void)?
    var onTrouble: ((String) -> Void)?
    /// Controls as iOS describes them, beside the picture.
    var elements: (() async -> [ScreenItem]?)?

    /// What the apps are called, so their names are heard right.
    var names: (() async -> [String])?
    private func learnNames(_ ears: LocalEars) {
        Task { [weak self] in
            for _ in 0..<20 {
                guard let self, active else { return }
                let known = await names?() ?? []
                if !known.isEmpty { ears.expect(known + ["Kestrel", "wait", "stop", "continue", "Wi-Fi", "Bluetooth", "AirDrop", "Do Not Disturb", "dark mode", "MRT"]); return }
                await pause(1)
            }
        }
    }

    /// The request and its steps, for the owner to watch.
    var onDive: ((DiveLog) -> Void)?
    private var dive = DiveLog() { didSet { if dive != oldValue { onDive?(dive) } } }
    /// What is being said right now, as it is written down.
    var onHeard: ((String) -> Void)?
    /// The app itself is in the way. Nothing else can be seen or touched then.
    var onInFront: (() -> Void)?
    private func run(_ step: PlanStep, _ hands: PlanExecutor, next: PlanStep? = nil) async -> PlanExecutor.Outcome {
        let told = step.told
        if let told { dive.start(told) }
        let outcome = await hands.run(step, next: next)
        if told != nil { dive.end(fine: outcome.fine) }
        return outcome
    }

    private var capture: PhoneCapture?
    private var ears: LocalEars?
    private var active = false
    var now: Double { LinkBox.clock }
    var alive: Bool { active && valid?() == true }
    private(set) var view: UInt64 = 0
    private(set) var changedAt = 0.0, seenAt = 0.0
    private var seen = [UInt8]()
    private var pump: Task<Void, Never>?
    private var ends = CallLine()

    /// Said, planned and done, in words. Only the newest picture is ever sent.
    private(set) var history = [ModelTurn.Message]()
    private var memory = RouteMemory.load()
    private var work: Task<Void, Never>?
    private var workedAt = 0.0, ignored = false
    /// A task that was told to wait can be forgotten like any other call.
    var busyAt: Double { work == nil || dive.paused ? workedAt : now }
    private var ahead: (app: String, done: Task<Bool, Never>)?
    private var quietAt = 0.0
    private(set) var timings = [String]()

    // MARK: Line

    /// Pre-warms on-device speech recognition and (when allowed) the chosen
    /// model/Mac bridge while the owner is dismissing the sharing panel.
    func prewarm(folds: Bool = false, network: Bool = true) {
        Task { await LocalEars.prewarm() }
        if network { line.prewarm(rules: PlanPrompt.rules(folds: folds)) }
    }

    func connect(account: GlideAccount, capture: PhoneCapture, earlier: String?) async throws {
        guard line.book.order.contains(where: { ProviderVault.ready($0, line.book) }) else { throw GlideError.account("Connect \(line.book.chosen.name) first.") }
        self.capture = capture
        line.prewarm(rules: PlanPrompt.rules(folds: capture.pose?.folds == true))
        var greeted = false, failures = 0
        while true {
            let ears = LocalEars(microphone)
            self.ears = ears
            do {
                let words = try await ears.open()
                if !greeted {
                    greeted = true
                    active = true
                    // A still screen sends no pictures, and then nothing runs.
                    let (pictures, came) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
                    capture.watch { came.yield(()) }
                    came.yield(())
                    pump = Task { [weak self] in
                        for await _ in pictures {
                            guard let self, active else { return }
                            await follow()
                            // Between requests a few looks a second are plenty.
                            if work == nil { await pause(0.15) }
                        }
                    }
                    try await onConnected?()
                }
                learnNames(ears)
                for try await heard in words {
                    guard active else { return }
                    failures = 0
                    listen(heard)
                }
                if !active { return }
                throw URLError(.networkConnectionLost)
            } catch {
                ears.close()
                if !active, greeted { return }
                if error is CancellationError || error is GlideError { throw error }
                failures += 1
                errors += 1
                if !greeted || failures > 4 { throw error is FlightFault ? error : FlightFault.service("Speech on this iPhone stopped working.", by: "Apple") }
                onTrouble?("ears \(failures)")
                try await Task.sleep(for: .milliseconds(200 * failures * failures))
            }
        }
    }
    func close() {
        active = false
        microphone.stop()
        pump?.cancel(); pump = nil
        work?.cancel(); work = nil
        ears?.close(); ears = nil
        early?.asked.cancel(); early = nil
        capture = nil
        reading = nil
        fastReading = nil
        cachedControls = nil
        line.close()
    }
    func resume(after previous: any PhoneCall) { history = (previous as? PlanCall)?.history ?? [] }

    // MARK: From FlightLive

    func arm() { if alive { microphone.enabled = true } }
    func changeView(_ revision: UInt64, after time: Double) { view = revision }
    func fence() {}
    func say(_ text: String) -> Bool {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard active, !words.isEmpty, words.utf8.count <= 4000 else { return false }
        if let word = Steer.read(words), steer(word) { return true }
        quietAt = now
        ends.moved()
        begin(words)
        return true
    }
    /// The planner never waits for a yes. Only Skydive's own calls do.
    func answer(_ id: UUID, _ yes: Bool) {}

    // MARK: Listening

    private func listen(_ heard: LocalEars.Words) {
        let words = heard.text
        guard words.contains(where: { $0.isLetter || $0.isNumber }) else { return }
        if echoes(words) { counters["echo", default: 0] += heard.final ? 1 : 0; return }
        onHeard?(words)
        guard heard.final else {
            // Whatever it turns out to be, the next tap can wait until then.
            if work != nil, heard.pause || [.stop, .wait].contains(Steer.read(words)) { heldUntil = now + 1.5 }
            if heard.pause { plan(early: words); return }
            // Opening an app changes nothing, so it needn't wait for the rest.
            if ahead == nil, work == nil, alive, let app = PhoneMove.opening(words) { open(ahead: app) }
            return
        }
        quietAt = microphone.lastLoud
        counters["heard", default: 0] += 1
        if let word = Steer.read(words), steer(word) { return }
        defer { ahead = nil }
        ends.moved()
        begin(words)
    }
    private var spoken = [Echo]()
    private func echoes(_ heard: String) -> Bool {
        spoken.removeAll { $0.over(at: now) }
        return spoken.contains { $0.matches(heard) }
    }

    // MARK: Steering

    /// Until then nothing is sent, because its owner is saying something.
    private var heldUntil = 0.0
    private var held: Bool { dive.paused || now < heldUntil }
    /// Only while there is a task. Otherwise the word is a request like any other.
    @discardableResult func steer(_ word: Steer) -> Bool {
        guard let before = work else { return false }
        counters["steered", default: 0] += 1
        heldUntil = 0
        switch word {
        case .wait:
            workedAt = now
            dive.paused = true
        case .goOn: dive.paused = false
        case .stop:
            early?.asked.cancel(); early = nil
            before.cancel()
            job = []
            dive.paused = false
            dive.over = true
            // A step that is on its way still ends before anything else starts.
            work = Task { [weak self] in
                await before.value
                guard let self, !Task.isCancelled else { return }
                workedAt = now
                work = nil
            }
            tell("Stopped.")
        }
        return true
    }
    func holdOrGoOn() { steer(dive.paused ? .goOn : .wait) }
    /// True when it had to wait. The screen may be another one by then.
    private func waited() async -> Bool {
        guard held else { return false }
        while active, held, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(30)) }
        return true
    }
    private static func plain(_ text: String) -> String {
        var words = text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        while let first = words.first, words.count > 1, ["hey", "ok", "okay", "please", "now", "kestrel"].contains(first) { words.removeFirst() }
        while let last = words.last, words.count > 1, ["please", "now", "thanks"].contains(last) { words.removeLast() }
        return words.joined()
    }

    /// Asked at the first sign of a pause. It counts only if that turns out to be
    /// all that was said, and nothing touches the phone before then.
    private var early: (words: String, known: Int, asked: Task<(ModelTurn, AsyncThrowingStream<String, Error>, CGImage)?, Never>)?
    private func plan(early words: String) {
        guard alive, ahead == nil, early?.words != Self.plain(words), Steer.read(words) == nil, PhoneMove.opening(words) == nil, PhoneMove.instant(words) == nil, !memory.knows(words) else { return }
        early?.asked.cancel()
        counters["early", default: 0] += 1
        // A task under way will have been stopped by the time this counts.
        let during = work == nil ? [] : job
        var before = history
        if before.last?.owner == true { before.append(Self.dropped) }
        early = (Self.plain(words), before.count, Task { [weak self] in
            guard let self, let image = await picture(), !Task.isCancelled else { return nil }
            let turn = ModelTurn(rules: PlanPrompt.rules(folds: capture?.pose?.folds == true), messages: before + [.init(owner: true, PlanPrompt.asked(words, during: during) + "\nThe screen now:", image: image.small)])
            return (turn, line.ask(turn), image.full)
        })
    }
    private static let dropped = ModelTurn.Message(owner: false, #"{"do":"say","text":"I stopped there, because the owner said something new."}"#)
    /// The early answer to exactly these words, once, if nothing was done since.
    private func takeEarly(_ words: String) async -> (AsyncThrowingStream<String, Error>, CGImage)? {
        guard let kept = early else { return nil }
        early = nil
        guard kept.words == Self.plain(words), kept.known == history.count, let (_, answer, image) = await kept.asked.value else { kept.asked.cancel(); return nil }
        counters["earlyUsed", default: 0] += 1
        return (answer, image)
    }

    private func open(ahead app: String) {
        counters["ahead", default: 0] += 1
        ahead = (app, Task { [weak self] in await self?.perform(.open(app)) == true })
    }
    /// The request being worked on, and what was heard since it began.
    private var job = [String]()
    private func begin(_ words: String) {
        work?.cancel()
        let before = work, ahead = ahead, unfinished = work == nil ? [] : job, waiting = dive.paused
        heldUntil = 0
        job = Array((unfinished + [words]).suffix(4))
        work = Task { [weak self] in
            // A step under way ends before the next request starts.
            await before?.value
            guard !Task.isCancelled, let self else { return }
            ignored = false
            dive.paused = false
            if !alive, unfinished.isEmpty { dive = DiveLog(asked: words) }
            guard await outside(after: 0) else { return blind() }
            await follow()
            await serve(words, ahead: ahead, during: unfinished, waiting: waiting)
            guard !Task.isCancelled else { return }
            if ignored { dive = DiveLog() } else { workedAt = now; dive.over = true }
            work = nil
        }
    }

    /// True once another app is in front. Its owner may have come here to talk,
    /// to type or only to look. After `patience` seconds it goes back by itself.
    private func outside(after patience: Double) async -> Bool {
        guard !alive else { return true }
        early?.asked.cancel(); early = nil
        counters["inFront", default: 0] += 1
        let leave = now + patience, end = leave + 6
        var asked = false
        while active, !Task.isCancelled, now < end {
            if alive {
                // The next picture has to be of that app, without the way there.
                let since = now
                while active, !Task.isCancelled, now < since + 0.8, (capture?.lastFrameAt ?? 0) < since + 0.12 { try? await Task.sleep(for: .milliseconds(15)) }
                await follow()
                return alive
            }
            if !asked, now >= leave { asked = true; onInFront?() }
            try? await Task.sleep(for: .milliseconds(15))
        }
        return false
    }
    /// Never ends a request without a word.
    private func blind() {
        guard active, !Task.isCancelled else { return }
        tell("I couldn’t get back to your screen, so I stopped.")
        dive.over = true
        work = nil
    }

    // MARK: Working

    /// How long its owner can watch the app during a task before it goes on.
    private static let look = 6.0
    private typealias Trace = [(step: PlanStep, outcome: PlanExecutor.Outcome)]

    private func serve(_ words: String, ahead: (app: String, done: Task<Bool, Never>)?, during unfinished: [String], waiting: Bool) async {
        // Someone talking in the room mustn't end a request that is under way.
        var during = unfinished
        if during.isEmpty { dive = DiveLog(asked: words) }
        let hands = PlanExecutor(self), started = quietAt > 0 ? quietAt : now
        // "Open Maps" or "go home" needs no model, unless it answers a question.
        if !ends.waiting, let gesture = PhoneMove.instant(words) {
            if await perform(gesture) {
                dive = DiveLog(asked: words)
                dive.start(PlanStep(act: { if case .open(let app) = gesture { .open(app) } else { .move([gesture]) } }()).told ?? words)
                dive.end(fine: true)
                counters["instant", default: 0] += 1
                history += [.init(owner: true, PlanPrompt.asked(words)), .init(owner: false, #"{"do":"done"}"#)]
                onStep?(.success)
                return
            }
        }
        // Unambiguous single-step on-screen command ("tap General", "turn off Wi-Fi")
        // executes locally in <100ms when already visible on this screen, with zero LLM call.
        if !ends.waiting, during.isEmpty, ahead == nil, !memory.knows(words),
           let direct = PlanExecutor.directStep(words) {
            hands.saw(frame)
            if let outcome = await hands.tryDirect(direct), outcome.fine {
                dive = DiveLog(asked: words)
                if let told = direct.told { dive.start(told); dive.end(fine: true) }
                counters["direct", default: 0] += 1
                history += [.init(owner: true, PlanPrompt.asked(words)), .init(owner: false, #"{"do":"done"}"#)]
                note("direct", since: started)
                onStep?(.success)
                if !outcome.note.isEmpty { tell(outcome.note) }
                return
            }
        }
        var opened: String?
        if let ahead, await ahead.done.value { opened = ahead.app; dive.start("Open \(ahead.app)"); dive.end(fine: true) }
        var text = PlanPrompt.asked(words, opened: opened, during: during), kept = false, all: Trace = [], answered = false
        defer {
            // The owner said something else. What was sent before still counts.
            if kept, !answered { history.append(Self.dropped) }
        }
        func keep(_ message: String) { kept = true; history.append(.init(owner: true, message)) }

        if let route = memory.recall(words) {
            guard await outside(after: Self.look), !Task.isCancelled else { return blind() }
            counters["recalled", default: 0] += 1
            hands.remembered = true
            dive = DiveLog(asked: words)
            hands.saw(nil)
            for step in route {
                if case .done(let said) = step.act {
                    keep(text)
                    history.append(.init(owner: false, route.map(\.line).joined(separator: "\n")))
                    answered = true
                    memory.result(words, worked: true); memory.save()
                    note("recalled \(route.count) steps", since: started)
                    onStep?(.success)
                    if !said.isEmpty { tell(said) }
                    return
                }
                let outcome = await run(step, hands)
                guard !Task.isCancelled else { return }
                all.append((step, outcome))
                if !outcome.fine { break }
            }
            hands.remembered = false
            if alive { memory.result(words, worked: false); memory.save() }
            text += "\nKestrel started from what worked last time. " + PlanPrompt.report(all)
            all.append((PlanStep(act: .look), .held("")))
        }

        var strikes = 0, steps = 0
        var ready = opened == nil && all.isEmpty ? await takeEarly(words) : nil
        early = nil
        for _ in 0..<16 {
            _ = await waited()
            if !alive { ready = nil }
            guard await outside(after: Self.look), !Task.isCancelled else { answered = true; return blind() }
            // A picture of a moving page would be out of date before it arrives.
            let given = ready
            ready = nil
            var image: (full: CGImage, small: Data)?
            if given == nil {
                if !(now - changedAt >= 0.10 && seenAt >= changedAt) {
                    await hands.settle(since: changedAt - 0.001, least: 0, most: 0.45, rest: 0.10)
                }
                image = await picture()
                if image == nil { try? await Task.sleep(for: .milliseconds(80)); continue }
            }
            hands.saw(given?.1 ?? image?.full)
            let asking = now
            var trace: Trace = [], wrote = [String](), first = 0.0, stop = false, whole = false, stray = ""
            func act(_ raw: String, nextRaw: String?) async {
                guard !stop, !Task.isCancelled else { return }
                if first == 0 { first = now; note("first step", since: asking) }
                wrote.append(raw)
                let step: PlanStep
                do { step = try PlanStep.read(raw) } catch {
                    trace.append((PlanStep(act: .look, line: raw), .held((error as? PlanStep.Refused)?.why ?? "It couldn't be read.")))
                    stop = true
                    return
                }
                guard active, !Task.isCancelled else { stop = true; return }
                steps += 1
                if !during.isEmpty, dive.asked != words, step.act != .ignore { dive = DiveLog(asked: words) }
                counters[Self.kind(step.act), default: 0] += 1
                if case .look = step.act { stop = true; whole = true }
                if step.ends { trace.append((step, .did(""))); stop = true; whole = true; return }
                let upcoming = nextRaw.flatMap { try? PlanStep.read($0) }
                let outcome = await run(step, hands, next: upcoming)
                trace.append((step, outcome))
                if !outcome.fine || steps >= 90 { stop = true }
            }
            do {
                let answer = given?.0 ?? line.ask(ModelTurn(rules: PlanPrompt.rules(folds: capture?.pose?.folds == true), messages: history + [.init(owner: true, text + (kept ? "" : "\nThe screen now:"), image: image?.small)]))
                // Drain the model stream concurrently so later lines buffer while earlier
                // steps execute — eliminating backpressure and enabling 1-step lookahead.
                let queue = PlanLineQueue()
                let producer = Task {
                    var reader = PlanReader()
                    do {
                        for try await piece in answer {
                            for raw in reader.add(piece) { await queue.push(raw) }
                        }
                        for raw in reader.finish() { await queue.push(raw) }
                        await queue.finish(stray: reader.stray, error: nil)
                    } catch {
                        await queue.finish(stray: reader.stray, error: error)
                    }
                }
                defer {
                    // After the last step only the goodbye is missing. Hearing it keeps the
                    // connection for the next plan, and hanging up would cost a new one.
                    if whole, !Task.isCancelled { Task { try? await Task.sleep(for: .seconds(2)); producer.cancel() } } else { producer.cancel() }
                }
                while let raw = try await queue.pop() {
                    let peek = await queue.peek()
                    await act(raw, nextRaw: peek)
                    if stop || Task.isCancelled { break }
                }
                stray = await queue.strayText()
                strikes = 0
            } catch {
                guard active, !Task.isCancelled, !(error is CancellationError) else { return }
                errors += 1
                strikes += 1
                let fault = error as? ProviderFault ?? ProviderFault(kind: .service, code: "unknown")
                onTrouble?("plan \(fault.code)")
                if fault.code == "mac-slow" { answered = true; tell("Your Mac didn’t answer, so I stopped."); return }
                if trace.isEmpty {
                    if strikes > 3 || [.key, .allowance, .model, .request].contains(fault.kind) {
                        answered = true
                        if [.key, .allowance].contains(fault.kind) { mayRejoin = false }
                        onError?(Self.explain(fault, line.book.chosen))
                        return
                    }
                    continue
                }
            }
            guard active, !Task.isCancelled else { return }
            keep(text)
            if wrote.isEmpty {
                // Some models forget the format. Their words are still an answer.
                let said = stray
                history.append(.init(owner: false, said.isEmpty ? #"{"do":"look"}"# : said))
                answered = !said.isEmpty
                if answered { tell(said); return }
                text = "That wasn't a plan. Answer with one JSON object on each line. The screen now:"
                strikes += 1
                if strikes > 3 { answered = true; tell("I couldn’t work that out."); return }
                continue
            }
            history.append(.init(owner: false, wrote.joined(separator: "\n")))
            trim()
            all += trace
            if trace.contains(where: { $0.step.acts && $0.outcome.fine }) { onStep?(trace.allSatisfy(\.outcome.fine) ? .success : .failed) }
            if let last = trace.last, last.step.ends {
                switch last.step.act {
                case .done(let said):
                    // "Done" has to follow from something on the screen.
                    guard proven(trace) else {
                        text = PlanPrompt.report(Array(trace.dropLast()), still: true) + " Check on this picture that it is really done."
                        continue
                    }
                    answered = true
                    let kept = all.filter { if case .look = $0.step.act { !$0.outcome.fine } else { true } }
                    // Half a request, or two mixed together, is no route to repeat.
                    if unfinished.isEmpty { memory.learn(words, kept.map(\.step), outcomes: kept.map(\.outcome)); memory.save() }
                    note("done in \(steps) steps", since: started)
                    if !said.isEmpty { tell(said) }
                    return
                case .answer(let said):
                    guard !trace.contains(where: \.step.acts) else {
                        text = PlanPrompt.report(Array(trace.dropLast())) + " Your answer wasn't given, because you hadn't seen this picture yet. Read it now."
                        continue
                    }
                    answered = true
                    tell(said)
                    return
                case .ask(let said): answered = true; tell(said, question: true); return
                case .ignore:
                    guard during.isEmpty else {
                        counters["overheard", default: 0] += 1
                        text = PlanPrompt.carryOn(during)
                        during = []
                        // It was told to wait, and still is.
                        if waiting { dive.paused = true }
                        continue
                    }
                    answered = true; ignored = true; return
                case .hangUp(let quoted):
                    if PhoneMove.farewell(quoted, heard: words), ends.mayHangUp() { answered = true; onHangup?(); return }
                    text = "The owner didn't ask to end the call. The screen now:"
                    continue
                default: break
                }
            }
            let sent = trace.last { $0.step.acts } != nil
            text = PlanPrompt.report(trace, still: sent && changedAt < asking)
        }
        guard !Task.isCancelled else { return }
        answered = true
        tell("That took too many steps, so I stopped.")
    }
    /// The last thing it did was checked, or at least changed the screen.
    private func proven(_ trace: Trace) -> Bool {
        guard let last = trace.last(where: { $0.step.acts }) else { return true }
        if !last.outcome.fine { return false }
        if last.step.check != nil { return true }
        switch last.step.act { case .open, .set, .all: return true; default: return changedAt >= actedAt }
    }
    private var actedAt = 0.0

    static func explain(_ fault: ProviderFault, _ kind: ProviderKind) -> FlightFault {
        switch fault.kind {
        case .key where fault.code == "mac-account": .account("That account is signed out on your Mac. Pick another under Your AI.", at: kind.name)
        case .key: kind == .mac ? .account("Your Mac didn’t accept this iPhone. Pair it again.", at: kind.name) : .account("\(kind.name) needs you to connect again.", at: kind.name)
        case .allowance: .service("Your \(kind.name) allowance has run out for now.", by: kind.name)
        case .model: .service("\(kind.name) can’t use that model. Choose another one.", by: kind.name)
        case .unreachable where fault.code == "mac-denied": .service("Kestrel isn’t allowed to reach your Mac. Turn on Local Network for it in Settings, Privacy & Security.", by: kind.name)
        case .unreachable: .service(kind == .mac ? MacPair.saved?.away == nil ? "Couldn’t reach your Mac. Both need the same Wi-Fi." : "Couldn’t reach your Mac. Check that it’s awake, online and running the bridge." : "Couldn’t reach \(kind.name).", by: kind.name)
        default: FlightFault.service("\(kind.name) couldn’t plan that.", by: kind.name).traced(fault.code)
        }
    }
    private static func kind(_ act: PlanStep.Act) -> String {
        switch act {
        case .open: "open"; case .tap: "tap"; case .set: "set"; case .hold: "hold"; case .type: "type"; case .move: "move"; case .wait: "wait"
        case .all: "all"; case .look: "look"; case .say: "say"; case .ask: "ask"; case .answer: "answer"
        case .done: "done"; case .ignore: "ignore"; case .hangUp: "hangup"
        }
    }
    private func note(_ what: String, since: Double) {
        timings.append(String(format: "%@ %.2fs", what, now - since))
        if timings.count > 200 { timings.removeFirst(100) }
    }
    private func trim() {
        guard history.count > 60 else { return }
        history = Array(history.suffix(40))
        while let first = history.first, !first.owner { history.removeFirst() }
    }
    private func tell(_ words: String, question: Bool = false) {
        ends.said(words, question: question || words.hasSuffix("?"))
        if SpeechChoice.aloud {
            spoken.append(Echo(words, at: now))
        }
        onAnswer?(String(words.prefix(2048)))
    }

    // MARK: The phone

    var frame: CGImage? { capture?.latestFrame }
    private var reading: (at: Double, taken: Double, work: Task<[ScreenItem], Never>)?
    private var fastReading: (at: Double, taken: Double, work: Task<[ScreenItem], Never>)?
    private var cachedControls: (at: Double, view: UInt64, taken: Double, items: [ScreenItem]?)?

    func text() async -> [ScreenItem] { await text(fast: false) }
    func text(fast: Bool) async -> [ScreenItem] {
        guard let image = frame else { return [] }
        if fast {
            if let fastReading, fastReading.at == changedAt, now - fastReading.taken < 0.8 { return await fastReading.work.value }
            // If accurate OCR for this exact frame already finished or is running, reuse it.
            if let reading, reading.at == changedAt, now - reading.taken < 0.8 { return await reading.work.value }
            let work = Task.detached(priority: .userInitiated) { ScreenText.read(image, fast: true) }
            fastReading = (changedAt, now, work)
            return await work.value
        }
        if let reading, reading.at == changedAt, now - reading.taken < 0.8 { return await reading.work.value }
        let work = Task.detached(priority: .userInitiated) { ScreenText.read(image, fast: false) }
        reading = (changedAt, now, work)
        return await work.value
    }
    func controls() async -> [ScreenItem]? {
        if let cached = cachedControls, cached.at == changedAt, cached.view == view, now - cached.taken < 0.4 {
            return cached.items
        }
        let at = changedAt, v = view
        let items = await elements?()
        if items != nil { cachedControls = (at, v, now, items) }
        return items
    }
    func pause(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }
    func say(_ text: String) { tell(text) }
    func perform(_ gesture: Gesture) async -> Bool {
        // After a wait, a place on the old picture means nothing. An app still opens.
        if await waited(), !gesture.navigation { return false }
        if !gesture.navigation {
            // Nothing was sent yet, so waiting for a repair is safe.
            let limit = now + 6
            while alive, clear?() == false, now < limit, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(60)) }
        }
        // Its owner may have spoken up during that.
        guard !held || gesture.navigation else { return false }
        guard gesture.valid, alive, !Task.isCancelled, let perform else { return false }
        actedAt = now
        cachedControls = nil
        guard (try? await perform(gesture)) == true else { counters["undelivered", default: 0] += 1; return false }
        return true
    }
    private func follow() async {
        guard let capture, capture.lastFrameAt != seenAt, let image = capture.latestFrame else { return }
        let at = capture.lastFrameAt, before = seen
        seenAt = at
        let next = await Task.detached(priority: .userInitiated) { ScreenPatch.outline(image) }.value
        guard !next.isEmpty else { return }
        onFrame?()
        if ScreenPatch.differs(before, next) { changedAt = at; seen = next }
    }
    private func picture() async -> (full: CGImage, small: Data)? {
        guard let image = frame, ScreenFrame.hasContrast(image),
              let photo = await Task.detached(priority: .userInitiated, operation: { ScreenPatch.photo(image) }).value else { return nil }
        counters["pictures", default: 0] += 1
        return (image, photo.data)
    }
}

/// Buffers streamed plan lines concurrently so step execution never stalls the
/// network reader and `PlanExecutor` can peek at the next queued step.
private actor PlanLineQueue {
    private var items = [String]()
    private var head = 0
    private var done = false
    private var failure: Error?
    private var stray = ""
    private var waiter: CheckedContinuation<String?, Error>?

    func push(_ line: String) {
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: line)
        } else {
            items.append(line)
        }
    }

    func finish(stray: String, error: Error?) {
        self.stray = stray
        self.failure = error
        self.done = true
        if let waiter {
            self.waiter = nil
            if let error { waiter.resume(throwing: error) } else { waiter.resume(returning: nil) }
        }
    }

    func peek() -> String? {
        head < items.count ? items[head] : nil
    }

    func strayText() -> String { stray }

    func pop() async throws -> String? {
        if head < items.count {
            let line = items[head]
            head += 1
            if head > 32, head * 2 >= items.count {
                items.removeFirst(head)
                head = 0
            }
            return line
        }
        if done {
            if let failure { throw failure }
            return nil
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if head < items.count {
                    let line = items[head]
                    head += 1
                    continuation.resume(returning: line)
                } else if done {
                    if let failure { continuation.resume(throwing: failure) } else { continuation.resume(returning: nil) }
                } else {
                    waiter = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter() }
        }
    }

    private func cancelWaiter() {
        if let waiter {
            self.waiter = nil
            waiter.resume(throwing: CancellationError())
        }
    }
}
