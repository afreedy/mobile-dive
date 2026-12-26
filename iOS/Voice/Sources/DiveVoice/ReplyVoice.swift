import FluidAudio
import Foundation

/// The voices for spoken replies. Phonon speaks English and starts at once, while
/// it still works on the rest. Paradee has a few other languages. Both run on the
/// main processor only, so they keep speaking behind other apps and don't wait for
/// the text reader on the Neural Engine. It is no slower there, and loads sooner.
public actor ReplyVoice {
    public static let sampleRate = 24_000.0
    /// Somebody who can read the answers in English.
    public struct Speaker: Identifiable, Hashable, Sendable {
        public let id: String, name: String, about: String
    }
    public static let speakers = [
        Speaker(id: "en_us_Zoey", name: "Zoey", about: "American, upbeat"),
        Speaker(id: "en_us_Harper", name: "Harper", about: "American, confident"),
        Speaker(id: "en_us_Juniper", name: "Juniper", about: "American, cheerful"),
        Speaker(id: "en_us_Easton", name: "Easton", about: "American, crisp"),
        Speaker(id: "en_us_Miles", name: "Miles", about: "American, deep"),
        Speaker(id: "en_gb_Maeve", name: "Maeve", about: "British, quick"),
        Speaker(id: "en_gb_Imogen", name: "Imogen", about: "British, warm"),
        Speaker(id: "en_gb_Hugh", name: "Hugh", about: "British, soft"),
    ]
    private static let others: [String: ParadeeVoice] = ["fr": .ffSiwis, "es": .emAlex, "hi": .hfAlpha]
    /// What has to be there for a language, such as "en". Nil leaves it to the phone's own voice.
    public static func pack(for language: String) -> VoiceFiles.Pack? {
        language == "en" ? .english : others[language] == nil ? nil : .others
    }

    private let folder: URL
    private let phonon = PocketTtsSmallManager(model: .phonon31m, computeUnits: .cpuOnly)
    private var paradee: ParadeeManager?
    private var loading: Task<Void, Error>?
    private var warm = Set<String>()
    /// Only for a folder that `VoiceFiles` has filled.
    public init(_ folder: URL) { self.folder = folder }

    /// Loads English and says a word to nobody: the first one is the slow one.
    public func load(_ speaker: String) async throws {
        let first = loading ?? Task { [folder] in
            let path = folder.appending(path: "phonon-31m-en")
            try await self.phonon.load(from: path)
        }
        loading = first
        do { try await first.value } catch { loading = nil; throw error }
        guard warm.insert(speaker).inserted else { return }
        for try await _ in try await phonon.synthesizeStreaming(text: "Ready.", voice: speaker) {}
    }
    /// Mono sound at `sampleRate`, a piece at a time. Letting go of it stops the work.
    public func sound(for text: String, language: String, speaker: String) async throws -> AsyncThrowingStream<[Float], Error> {
        guard language != "en" else {
            try await load(speaker)
            let frames = try await phonon.synthesizeStreaming(text: SpokenText.plain(text), voice: speaker)
            return AsyncThrowingStream { feed in
                let work = Task {
                    do {
                        for try await frame in frames { feed.yield(frame.samples) }
                        feed.finish()
                    } catch { feed.finish(throwing: error) }
                }
                feed.onTermination = { _ in work.cancel() }
            }
        }
        guard let voice = Self.others[language] else { return AsyncThrowingStream { $0.finish() } }
        if paradee == nil {
            let next = ParadeeManager(directory: folder, computeUnits: .cpuOnly)
            try await next.initialize()
            paradee = next
        }
        let whole = try await paradee!.synthesize(text: text, voice: voice)
        return AsyncThrowingStream { $0.yield(whole); $0.finish() }
    }
}
