import CoreGraphics
import Foundation
import XCTest

// The planner's own files run against Apple's real apps in a simulator. Only the
// phone link, the microphone and the Keychain are replaced here.
struct GlideError: LocalizedError {
    let message: String
    static func account(_ message: String) -> Self { Self(message: message) }
}
final class GlideAccount {}
enum SpeechChoice { static let aloud = false }
enum SessionStep: Equatable { case failed, success, review }
enum RouterVault { static func read() -> String? { nil }; static func write(_ key: String) throws {}; static func clear() throws {} }

/// Pictures of the simulator, taken as fast as they come.
final class PhoneCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var image: CGImage?, at = 0.0, changed: (@Sendable () -> Void)?
    func watch(_ change: @escaping @Sendable () -> Void) { lock.withLock { changed = change } }
    func setCaptureActive(_ active: Bool) {}
    func waitForFrame(after timestamp: Double, timeout: Double) async -> Bool {
        let end = LinkBox.clock + timeout
        while LinkBox.clock < end {
            if lastFrameAt > timestamp { return true }
            try? await Task.sleep(for: .milliseconds(15))
        }
        return lastFrameAt > timestamp
    }
    var pose: ScreenPose? { nil }
    var latestFrame: CGImage? { lock.withLock { image } }
    var lastFrameAt: Double { lock.withLock { at } }
    func take() {
        let started = LinkBox.clock
        guard let next = XCUIScreen.main.screenshot().image.cgImage else { return }
        let tell = lock.withLock { image = next; at = started; return changed }
        tell?()
    }
}
final class LocalEars: @unchecked Sendable {
    struct Words: Sendable, Equatable { let text: String; let final: Bool; var pause = false }
    private let line = AsyncThrowingStream<Words, Error>.makeStream()
    init(_ microphone: LiveVoice) {}
    static func prewarm() async {}
    func open() async throws -> AsyncThrowingStream<Words, Error> { line.stream }
    func expect(_ names: [String]) {}
    func close() { line.continuation.finish() }
}
