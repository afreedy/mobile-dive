import Foundation
import os

/// Adapts capture pacing, rendering, image encoding, and optional background compute
/// to iOS thermal state and Low Power Mode before the OS hard-throttles the device.
final class ThermalEnvelope: @unchecked Sendable {
    struct Policy: Equatable, Sendable {
        /// Capture rate while actively executing a plan or waiting for UI settle.
        let activeCaptureFPS: Double
        /// Capture rate while listening between requests.
        let idleCaptureFPS: Double
        /// Maximum Metal UI frame rate when Kestrel is visible.
        let metalFPS: Int
        /// Freeze decorative Metal animation completely under severe thermal pressure.
        let pauseMetal: Bool
        /// Maximum long-edge pixels for model screenshot JPEG encoding.
        let photoMaxSide: Int
        /// JPEG compression quality for model screenshots.
        let photoQuality: Double
        /// Whether speculative preemptive model prefill is allowed.
        let allowPreemptive: Bool
        /// Whether speculative app-open-ahead is allowed.
        let allowOpenAhead: Bool
        /// Whether neural on-device TTS (FluidAudio) should run instead of system speech.
        let allowNeuralTTS: Bool
        /// Prefer fast-tier Vision OCR when thermal headroom is tight.
        let preferFastOCR: Bool
        /// Foreground supervision cadence in milliseconds.
        let superviseIntervalMs: Int

        var activeFrameInterval: Double { 1.0 / max(0.5, activeCaptureFPS) }
        var idleFrameInterval: Double { 1.0 / max(0.25, idleCaptureFPS) }

        static func resolve(state: ProcessInfo.ThermalState, lowPower: Bool) -> Policy {
            let effective: ProcessInfo.ThermalState
            if lowPower && state == .nominal {
                effective = .fair
            } else {
                effective = state
            }
            switch effective {
            case .nominal:
                return Policy(
                    activeCaptureFPS: 24,
                    idleCaptureFPS: 2,
                    metalFPS: 60,
                    pauseMetal: false,
                    photoMaxSide: 896,
                    photoQuality: 0.68,
                    allowPreemptive: true,
                    allowOpenAhead: true,
                    allowNeuralTTS: true,
                    preferFastOCR: false,
                    superviseIntervalMs: 250
                )
            case .fair:
                return Policy(
                    activeCaptureFPS: 15,
                    idleCaptureFPS: 1,
                    metalFPS: 30,
                    pauseMetal: false,
                    photoMaxSide: 832,
                    photoQuality: 0.62,
                    allowPreemptive: true,
                    allowOpenAhead: true,
                    allowNeuralTTS: true,
                    preferFastOCR: false,
                    superviseIntervalMs: 400
                )
            case .serious:
                return Policy(
                    activeCaptureFPS: 6,
                    idleCaptureFPS: 0.5,
                    metalFPS: 15,
                    pauseMetal: false,
                    photoMaxSide: 768,
                    photoQuality: 0.56,
                    allowPreemptive: false,
                    allowOpenAhead: false,
                    allowNeuralTTS: false,
                    preferFastOCR: true,
                    superviseIntervalMs: 600
                )
            case .critical:
                return Policy(
                    activeCaptureFPS: 4,
                    idleCaptureFPS: 0.5,
                    metalFPS: 1,
                    pauseMetal: true,
                    photoMaxSide: 704,
                    photoQuality: 0.50,
                    allowPreemptive: false,
                    allowOpenAhead: false,
                    allowNeuralTTS: false,
                    preferFastOCR: true,
                    superviseIntervalMs: 1000
                )
            @unknown default:
                return Policy(
                    activeCaptureFPS: 8,
                    idleCaptureFPS: 1,
                    metalFPS: 30,
                    pauseMetal: false,
                    photoMaxSide: 800,
                    photoQuality: 0.60,
                    allowPreemptive: false,
                    allowOpenAhead: false,
                    allowNeuralTTS: true,
                    preferFastOCR: false,
                    superviseIntervalMs: 500
                )
            }
        }
    }

    static let shared = ThermalEnvelope()

    private struct State {
        var thermal: ProcessInfo.ThermalState
        var lowPower: Bool
        var policy: Policy
        var listeners = [UUID: @Sendable (Policy) -> Void]()
    }

    private let state: OSAllocatedUnfairLock<State>
    private var tokens = [NSObjectProtocol]()

    init(processInfo: ProcessInfo = .processInfo) {
        let thermal = processInfo.thermalState
        let lowPower = processInfo.isLowPowerModeEnabled
        let initial = Policy.resolve(state: thermal, lowPower: lowPower)
        state = OSAllocatedUnfairLock(initialState: State(thermal: thermal, lowPower: lowPower, policy: initial))

        let center = NotificationCenter.default
        tokens.append(center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: nil) { [weak self] _ in
            self?.refresh(processInfo: processInfo)
        })
        tokens.append(center.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: nil) { [weak self] _ in
            self?.refresh(processInfo: processInfo)
        })
    }

    deinit {
        for token in tokens { NotificationCenter.default.removeObserver(token) }
    }

    var policy: Policy { state.withLock { $0.policy } }
    var thermalState: ProcessInfo.ThermalState { state.withLock { $0.thermal } }

    @discardableResult
    func observe(_ handler: @escaping @Sendable (Policy) -> Void) -> UUID {
        let id = UUID()
        let current = state.withLock { s -> Policy in
            s.listeners[id] = handler
            return s.policy
        }
        handler(current)
        return id
    }

    func removeObserver(_ id: UUID) {
        state.withLock { _ = $0.listeners.removeValue(forKey: id) }
    }

    func refresh(processInfo: ProcessInfo = .processInfo) {
        let thermal = processInfo.thermalState
        let lowPower = processInfo.isLowPowerModeEnabled
        let next = Policy.resolve(state: thermal, lowPower: lowPower)
        let callbacks: [@Sendable (Policy) -> Void] = state.withLock { s in
            let changed = s.policy != next || s.thermal != thermal || s.lowPower != lowPower
            s.thermal = thermal
            s.lowPower = lowPower
            s.policy = next
            return changed ? Array(s.listeners.values) : []
        }
        for cb in callbacks { cb(next) }
    }
}
