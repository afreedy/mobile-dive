import CoreGraphics
import CoreML
import Foundation
import Vision

/// Something on the screen with words: read off the picture, or a control iOS
/// described. Boxes are fractions of the screen from its top left corner.
struct ScreenItem: Equatable, Sendable {
    var words: String
    var box: CGRect
    var control = false
    /// A switch and its state. Nil for anything else.
    var on: Bool?
    /// The chosen one of several, such as a tab. Only ever known when it is.
    var picked = false
    var middle: CGPoint { CGPoint(x: box.midX, y: box.midY) }
    /// A switch in a list is described as its whole row. Only the knob reacts.
    var press: CGPoint { on != nil && box.width > 0.5 ? CGPoint(x: min(box.maxX - 0.09, 0.95), y: box.midY) : middle }
}

enum ScreenText {
    private static let lock = NSLock()
    /// When iOS revokes GPU access in the background (or always for background OCR),
    /// offload Vision to Apple Neural Engine first (`.neuralEngine`), falling back
    /// to CPU only if ANE is unavailable or rejects a call.
    private static var preferANEUntil = 0.0
    private static var devicesChecked = false
    private static var cachedANEDevice: MLComputeDevice?
    private static var cachedCPUDevice: MLComputeDevice?

    private static func resolveDevices(for request: VNRecognizeTextRequest) -> (ane: MLComputeDevice?, cpu: MLComputeDevice?) {
        if lock.withLock({ devicesChecked }) {
            return lock.withLock { (cachedANEDevice, cachedCPUDevice) }
        }
        let mainDevices = (try? request.supportedComputeStageDevices)?[.main] ?? []
        let ane = mainDevices.first {
            if case .neuralEngine = $0 { true } else { false }
        }
        let cpu = mainDevices.first {
            if case .cpu = $0 { true } else { false }
        }
        lock.withLock {
            cachedANEDevice = ane
            cachedCPUDevice = cpu
            devicesChecked = true
        }
        return (ane, cpu)
    }

    private enum ComputePreference { case ane, defaultAuto, cpu }

    /// Text on the picture, on this device. Nothing is sent anywhere.
    /// `fast` uses `.fast` recognition without language detection (~4-8x faster)
    /// for quick hit checks and initial target localization.
    /// Offloads to Apple Neural Engine (`.cpuAndNeuralEngine` / `.neuralEngine`)
    /// so background OCR avoids revoked GPU paths and keeps CPU thermal load low.
    static func read(_ image: CGImage, fast: Bool = false) -> [ScreenItem] {
        func run(_ pref: ComputePreference) throws -> [ScreenItem] {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = fast ? .fast : .accurate
            // Names and codes matter more than dictionary words.
            request.usesLanguageCorrection = false
            request.automaticallyDetectsLanguage = !fast
            let devices = resolveDevices(for: request)
            switch pref {
            case .ane:
                if let ane = devices.ane {
                    request.setComputeDevice(ane, for: .main)
                } else if let cpu = devices.cpu {
                    request.setComputeDevice(cpu, for: .main)
                }
            case .cpu:
                if let cpu = devices.cpu {
                    request.setComputeDevice(cpu, for: .main)
                }
            case .defaultAuto:
                break
            }
            try VNImageRequestHandler(cgImage: image).perform([request])
            return (request.results ?? []).compactMap { found in
                guard let best = found.topCandidates(1).first, best.confidence > 0.25 else { return nil }
                let b = found.boundingBox
                return ScreenItem(words: best.string, box: CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height))
            }
        }
        // Prefer Apple Neural Engine directly: works reliably in background without
        // GPU revocation errors and dramatically reduces CPU power/thermal load.
        let now = ProcessInfo.processInfo.systemUptime
        let aneFirst = lock.withLock { cachedANEDevice != nil || !devicesChecked || now < preferANEUntil }
        if aneFirst {
            if let items = try? run(.ane) { return items }
            lock.withLock { preferANEUntil = now + 30 }
            if let items = try? run(.cpu) { return items }
            return (try? run(.defaultAuto)) ?? []
        }
        if let items = try? run(.defaultAuto) { return items }
        lock.withLock { preferANEUntil = now + 30 }
        if let items = try? run(.ane) { return items }
        return (try? run(.cpu)) ?? []
    }
}

/// Finds one thing by its words, or says that it can't. A guess between two
/// buttons is worse than asking again.
enum ScreenFinder {
    enum Found: Equatable { case one(ScreenItem), none, several(Int) }

    static func plain(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .map { $0.isLetter || $0.isNumber ? String($0) : $0 == "'" || $0 == "\u{2019}" ? "" : " " }.joined()
            .split(separator: " ").joined(separator: " ")
    }
    /// Models still know a page by the name it had before iOS 27.
    static func renamed(_ words: String) -> String? {
        ["display brightness": "Appearance"][plain(words)]
    }
    /// Reading a picture mixes these up.
    private static func alike(_ text: String) -> String {
        String(text.map { ["0": "o", "1": "l", "i": "l", "|": "l", "5": "s"][$0] ?? $0 })
    }
    /// For a tap, the whole label has to match, or nearly all of it from the start.
    /// "Play" isn't "Playlists" and isn't "Play Next".
    static func find(_ words: String, in items: [ScreenItem], near spot: CGPoint? = nil) -> Found {
        let wanted = plain(words)
        guard !wanted.isEmpty else {
            // Labels such as "+" have no letters.
            let exact = items.filter { $0.words.trimmingCharacters(in: .whitespaces) == words }
            return pick(exact, near: spot)
        }
        let body = items.filter { $0.box.midY > 0.055 }.map { ($0, plain($0.words)) }
        for test in [
            { (label: String) in label == wanted },
            { alike($0) == alike(wanted) },
            { $0.hasPrefix(wanted + " ") && Double(wanted.count) >= 0.6 * Double($0.count) },
        ] {
            let hits = body.filter { test($0.1) }.map(\.0)
            if !hits.isEmpty { return pick(hits, near: spot) }
        }
        return .none
    }
    private static func pick(_ hits: [ScreenItem], near spot: CGPoint?) -> Found {
        // The same thing read off the picture and described by iOS is one thing.
        var kept = [ScreenItem]()
        for hit in hits.sorted(by: { ($0.on != nil ? 0 : $0.control ? 1 : 2) < ($1.on != nil ? 0 : $1.control ? 1 : 2) }) {
            if !kept.contains(where: { $0.box.insetBy(dx: -0.01, dy: -0.01).contains(hit.middle) || hit.box.insetBy(dx: -0.01, dy: -0.01).contains($0.middle) }) { kept.append(hit) }
        }
        guard let first = kept.first else { return .none }
        if kept.count == 1 { return .one(first) }
        guard let spot else { return .several(kept.count) }
        let ranked = kept.map { ($0, hypot($0.middle.x - spot.x, $0.middle.y - spot.y)) }.sorted { $0.1 < $1.1 }
        return ranked[0].1 < 0.12 && ranked[1].1 > ranked[0].1 * 2 ? .one(ranked[0].0) : .several(kept.count)
    }
    /// For a check, whole words anywhere on a line are enough.
    static func shows(_ words: String, in items: [ScreenItem]) -> Bool {
        let wanted = plain(words)
        guard !wanted.isEmpty else { return items.contains { $0.words.contains(words) } }
        let body = items.filter { $0.box.midY > 0.055 }.map { " " + plain($0.words) + " " }
        return body.contains { $0.contains(" " + wanted + " ") } || body.contains { alike($0).contains(" " + alike(wanted) + " ") }
    }
}
