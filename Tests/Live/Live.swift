import CoreGraphics
import UIKit
import XCTest

/// Whole requests with a real model, on a simulator nobody uses. They count
/// toward the plan the bridge is signed in to, so they never run by themselves.
@MainActor final class LiveChecks: XCTestCase {
    private let home = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    private var front: XCUIApplication!
    private var call: PlanCall!, capture: PhoneCapture!, line: Task<Void, Error>?, camera: Task<Void, Never>?
    /// As if the app itself was on screen, where nothing can be done.
    private var inFront = false, sentBack = 0
    private var said = [String](), moves = [String](), fault: FlightFault?
    private static let apps = ["settings": "com.apple.Preferences", "contacts": "com.apple.MobileAddressBook", "reminders": "com.apple.reminders", "calendar": "com.apple.mobilecal",
                               "safari": "com.apple.mobilesafari", "maps": "com.apple.Maps", "photos": "com.apple.mobileslideshow", "messages": "com.apple.MobileSMS", "files": "com.apple.DocumentsApp"]

    override func setUp() async throws {
        continueAfterFailure = true
        front = home
        XCUIDevice.shared.press(.home)
        let eye = PhoneCapture(), planner = PlanCall(book: ProviderBook.saved)
        eye.take()
        capture = eye
        call = planner
        planner.valid = { [weak self] in self?.inFront != true }
        planner.onInFront = { [weak self] in self?.sentBack += 1; Task { try? await Task.sleep(for: .milliseconds(400)); self?.inFront = false } }
        planner.clear = { true }
        planner.onAnswer = { [weak self] in self?.said.append($0) }
        planner.onError = { [weak self] in self?.fault = $0 }
        planner.elements = { [weak self] in self?.elements() }
        planner.perform = { [weak self] in try self?.act($0) ?? false }
        let ready = expectation(description: "connected")
        planner.onConnected = { ready.fulfill() }
        line = Task { try await planner.connect(account: GlideAccount(), capture: eye, earlier: nil) }
        camera = Task { while !Task.isCancelled { eye.take(); try? await Task.sleep(for: .milliseconds(60)) } }
        await fulfillment(of: [ready], timeout: 10)
    }
    override func tearDown() async throws { camera?.cancel(); call.close(); line?.cancel() }

    private func elements() -> [ScreenItem]? {
        guard let root = try? front.snapshot(), root.frame.width > 1 else { return nil }
        var found = [ScreenItem](), size = root.frame.size
        size = CGSize(width: max(size.width, 1), height: max(size.height, 1))
        func walk(_ item: XCUIElementSnapshot) {
            if item.elementType == .keyboard { return }
            let f = item.frame, box = CGRect(x: f.minX / size.width, y: f.minY / size.height, width: f.width / size.width, height: f.height / size.height)
            if !item.label.isEmpty, box.width * box.height < 0.6, (0...1).contains(box.midX), (0...1).contains(box.midY), box.width > 0, box.height > 0 {
                let picked = item.isSelected || (item.elementType != .switch && (item.value as? String) == "1")
                found.append(ScreenItem(words: item.label, box: box, control: true, on: item.elementType == .switch ? (item.value as? String).map { $0 == "1" } : nil, picked: picked))
            }
            item.children.forEach(walk)
        }
        walk(root)
        return found
    }
    /// Search on the Home Screen is an app of its own, and it has the cursor.
    private var keyboard: XCUIApplication {
        let search = XCUIApplication(bundleIdentifier: "com.apple.Spotlight")
        return front == home && search.state == .runningForeground ? search : front
    }
    /// An app opened from the Home Screen or from Search is the one in front now.
    private func follow() {
        guard front == home else { return }
        Thread.sleep(forTimeInterval: 0.3)
        if let id = Self.apps.values.first(where: { XCUIApplication(bundleIdentifier: $0).state == .runningForeground }) { front = XCUIApplication(bundleIdentifier: id) }
    }
    private func act(_ gesture: Gesture) throws -> Bool {
        moves.append("\(gesture)")
        func at(_ x: Double, _ y: Double) -> XCUICoordinate { home.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)) }
        switch gesture {
        case .open(let name):
            guard let id = Self.apps[name.lowercased()] else { return false }
            front = XCUIApplication(bundleIdentifier: id)
            // On the phone, opening Settings starts at its top page.
            if name.lowercased() == "settings" { front.terminate() }
            front.activate()
            call.changeView(call.view + 1, after: LinkBox.clock)
        case .tap(let x, let y): at(x, y).tap(); follow()
        case .hold(let x, let y, let t): at(x, y).press(forDuration: t)
        case .drag(let x, let y, let a, let b, _): at(x, y).press(forDuration: 0.02, thenDragTo: at(a, b), withVelocity: .fast, thenHoldForDuration: 0)
        case .text(let text): keyboard.typeText(text)
        case .enter: keyboard.typeText("\n"); follow()
        case .erase: keyboard.typeText(XCUIKeyboardKey.delete.rawValue)
        case .home: XCUIDevice.shared.press(.home); front = home; call.changeView(call.view + 1, after: LinkBox.clock)
        case .switcher:
            at(0.5, 0.99).press(forDuration: 0.02, thenDragTo: at(0.5, 0.65), withVelocity: .slow, thenHoldForDuration: 0.3)
            front = home
            call.changeView(call.view + 1, after: LinkBox.clock)
        default: return false
        }
        return true
    }
    /// Says it, waits for the end and reports what it took.
    private func ask(_ words: String, within limit: Double = 60) async -> (seconds: Double, answer: String) {
        said = []; moves = []; fault = nil
        let before = call.counters["pictures"] ?? 0, start = LinkBox.clock
        XCTAssertTrue(call.say(words))
        while LinkBox.clock - start < limit, call.busyAt > LinkBox.clock - 0.05 || LinkBox.clock - start < 0.3, fault == nil { try? await Task.sleep(for: .milliseconds(20)) }
        let spent = LinkBox.clock - start
        print("LIVE | \(words) | \(String(format: "%.1f", spent)) s | \((call.counters["pictures"] ?? 0) - before) model turns | \(moves.count) inputs | \(said.joined(separator: " / ")) | \(fault?.message ?? "")")
        print("LIVE   " + call.timings.suffix(14).joined(separator: ", "))
        for message in call.history.suffix(8) { print("LIVE   " + (message.owner ? "> " : "< ") + message.text.replacingOccurrences(of: "\n", with: "\nLIVE     ")) }
        XCTAssertNil(fault)
        return (spent, said.last ?? "")
    }
    private var dark: Bool { UIScreen.main.traitCollection.userInterfaceStyle == .dark }

    func testAskedWithTheAppInFront() async {
        inFront = true
        let first = await ask("open settings and check which version of iOS I am on")
        XCTAssertEqual(sentBack, 1, "goes back by itself")
        XCTAssertTrue(first.answer.contains("27"), "and still answers")
    }
    func testComingToLookWhileItWorks() async {
        _ = await ask("turn on light mode")
        XCUIDevice.shared.press(.home); front = home
        Task { try? await Task.sleep(for: .seconds(1.5)); self.inFront = true }
        // Not about speed: Settings in a simulator can take seconds to open a page.
        _ = await ask("open settings, go to accessibility, then motion, and turn on reduce motion", within: 150)
        XCTAssertEqual(sentBack, 1, "goes on after a look")
        XCTAssertTrue(elements()?.contains { $0.words == "Reduce Motion" && $0.on == true } == true, "and finishes")
    }
    private var screenDark: Bool {
        guard let img = capture?.latestFrame else { return dark }
        let cells = ScreenPatch.outline(img)
        guard !cells.isEmpty else { return dark }
        return cells.reduce(0) { $0 + Int($1) } / cells.count < 110
    }
    func testDarkModeTwice() async {
        _ = await ask("turn on dark mode")
        let e1 = elements() ?? []
        XCTAssertTrue(e1.contains { $0.picked && $0.words == "Dark" } || screenDark, "Settings says it is dark")
        _ = await ask("turn on light mode")
        let e2 = elements() ?? []
        XCTAssertTrue(e2.contains { $0.picked && $0.words == "Light" } || !screenDark, "Settings says it is light")
        XCUIApplication(bundleIdentifier: "com.apple.Preferences").terminate()
        XCUIDevice.shared.press(.home); front = home
        _ = await ask("turn on dark mode")
        let e3 = elements() ?? []
        XCTAssertTrue(e3.contains { $0.picked && $0.words == "Dark" } || screenDark, "Settings says it is dark after relaunch")
    }
    func testReduceMotion() async {
        _ = await ask("turn on reduce motion")
        XCTAssertTrue(elements()?.contains { $0.on == true && $0.words == "Reduce Motion" } == true)
    }
    /// Up to 1.0 (32) every request ended after sixteen answers.
    func testManyAnswers() async {
        let before = call.counters["pictures"] ?? 0
        let end = await ask("In Settings, go down and up between the top and the bottom of the list ten times. After every single scroll, look at a new picture before the next one, so only one scroll in each plan. Then say finished.", within: 170)
        XCTAssertGreaterThan((call.counters["pictures"] ?? 0) - before, 16, "goes on past sixteen")
        XCTAssertTrue(end.answer.localizedCaseInsensitiveContains("finish"), end.answer)
    }
    func testVersion() async {
        let answer = await ask("which iOS version is on this phone?").answer
        XCTAssertTrue(answer.contains("27"), answer)
    }
    func testReminder() async {
        _ = await ask("add a reminder to buy oat milk")
        XCTAssertTrue(elements()?.contains { $0.words.localizedCaseInsensitiveContains("oat milk") } == true)
    }
    func testCloseAppWithSwipe() async {
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        settings.activate()
        front = settings
        call.changeView(call.view + 1, after: LinkBox.clock)
        try? await Task.sleep(for: .milliseconds(600))
        _ = await ask("force close Settings from the app switcher")
        let usedSwitcher = moves.contains { $0.contains("switcher") }
        let usedFastSwipeUp = moves.contains { move in
            // `.drag(x, y1, u, y2, d)` with d < 0.15 and upward stroke (y2 < y1)
            guard move.hasPrefix("drag(") else { return false }
            let nums = move.dropFirst(5).dropLast(1).split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            return nums.count == 5 && nums[3] < nums[1] && nums[4] < 0.15
        }
        XCTAssertTrue(usedSwitcher, "opened app switcher: \(moves)")
        XCTAssertTrue(usedFastSwipeUp, "used fast flick swipe up (<150ms): \(moves)")
    }
}
