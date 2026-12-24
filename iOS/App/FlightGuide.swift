import SwiftUI
import UIKit

/// Each screen follows a real setup milestone. Only the owner can approve
/// pairing, the local VPN, installation or account access.
struct FlightGuide: View {
    @ObservedObject var model: FlightLive
    @ObservedObject var device: FlightModel
    let finish: () -> Void
    let test: () -> Void
    /// Opens the page about OpenRouter, the other account that works.
    let router: () -> Void
    let providers: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.scenePhase) private var scene
    @State private var showingDetails = false
    @State private var recheck = false
    private var busy: Bool { device.pairing || device.busy || model.phase != .idle || model.signingIn }
    private var repair: Bool { model.needsPairing || device.repairSuggested }
    /// The latest failure from pairing, the tap test or the connection check.
    private var fault: FlightFault? { busy ? nil : device.fault ?? model.fault }
    private var report: String { device.fault != nil ? device.report : model.report }
    private var error: Bool { fault != nil }
    private var offer: Bool { model.supportStep == .offer && !busy && !error }
    private var verified: Bool { !repair && model.readyForLogin && !busy && !error }
    private var complete: Bool { verified && model.signedIn }
    private var step: Int { !device.paired || device.pairing || repair ? 1 : (verified ? 3 : 2) }
    private var title: String {
        if device.pairing || device.busy { return device.title }
        if let fault { return fault.title }
        if repair && !busy { return "Pair this iPhone again" }
        if model.signingIn { return "Finish signing in" }
        if let t = model.supportStep.title { return t }
        if model.phase == .stopping { return model.status.isEmpty ? "Finishing up" : "Checking controls" }
        if model.phase != .idle { return "Checking controls" }
        if !device.paired { return device.title.isEmpty ? "Your iPhone, by voice" : device.title }
        if verified { return "Controls verified" }
        return "Check this iPhone"
    }
    private var subtitle: String {
        if device.pairing || device.busy { return device.info }
        if let fault { return fault.message }
        if repair && !busy {
            return
                "iOS didn’t accept the saved pairing. Your AI stays connected."
        }
        if model.signingIn { return "Return here after approving in Safari." }
        if offer { return "One small download lets \(helper) tap, type and switch apps." }
        if busy { return model.status.isEmpty ? "Keep Kestrel open." : model.status }
        if !device.paired {
            return device.info.isEmpty
                ? "Pair on Wi-Fi to start."
                : device.info
        }
        if complete {
            return ""
        }
        if verified {
            return model.brain == .plan ? "Connect an AI you already pay for." : model.brain.routed ? "Connect OpenRouter to use your own models." : "Connect ChatGPT to use Skydive."
        }
        return "See if \(helper) can control it."
    }
    private var helper: String { model.brain == .skydive ? "Skydive" : "Kestrel" }
    private var note: String {
        if busy { return "" }
        if fault != nil { return "" }
        if repair { return "Approve Kestrel in Settings → Privacy & Security → Developer Mode." }
        let files = "Setup may download 20.5\u{00A0}MB and send device details to Apple."
        if !device.paired { return "Pairing stays on your iPhone. " + files }
        if offer { return "20.5 MB from GitHub or jsDelivr. Apple receives device details to approve setup." }
        if verified && !model.signedIn {
            return model.brain == .skydive ? "Independent app. Sign-in may say Codex." : "Independent app."
        }
        if complete { return "iOS asks to share your screen each time you start. Turn on Microphone and choose Share Entire Screen." }
        return "Uses a local VPN, which may disconnect yours. " + files
    }
    private var mood: BirdMood { busy ? .working : complete ? .done : .low }
    var body: some View {
        SkyScreen(mood: mood, steps: step, paused: showingDetails || scene != .active, reading: true, under: false) {
            if !complete, !error {
                Text("Step \(step) of 3").font(.subheadline.weight(.medium)).opacity(0.85).accessibilityLabel("Setup, step \(step) of 3")
            }
            BigWords(title, size: 36).accessibilityAddTraits(.isHeader)
            if model.supportStep.progress == nil, !subtitle.isEmpty {
                Text(subtitle).font(.body).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
            }
            if let progress = model.supportStep.progress {
                let value = model.checked ? 1 : progress
                ProgressView(value: value).tint(FlightPalette.paper)
                    .accessibilityLabel("Setup progress")
                    .accessibilityIdentifier("flight.preparation.progress")
                    .frame(maxWidth: 230)
                    .animation(reduced ? nil : .easeOut(duration: 0.23), value: value)
            } else if let fault {
                FaultSteps(fault: fault)
            } else if device.pairing {
                Text("If iOS needs a restart, confirm Developer Mode after unlocking, then pair again.").font(.subheadline)
            }
            if !note.isEmpty {
                Text(note).font(.footnote).opacity(0.85).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
            }
        } floor: {
            Group {
                if let fault {
                    HStack(spacing: 28) {
                        FaultDetailsButton(fault: fault, report: report)
                        if fault.fix == .appSettings {
                            Button("Try again") { device.paired ? check() : device.pair() }
                                .accessibilityIdentifier("flight.recheck")
                        } else if device.paired && fault.fix != .retry && fault.fix != .prepare {
                            Button("Check again", action: check)
                                .accessibilityIdentifier("flight.recheck")
                        }
                    }
                } else if repair && !busy {
                    Button("Check again", action: check)
                        .accessibilityIdentifier("flight.recheck")
                } else if complete {
                    Button("Test one tap", action: test).accessibilityIdentifier("flight.guide.tap")
                } else if offer {
                    Button("Setup details") { showingDetails = true }
                        .accessibilityIdentifier("flight.details")
                }
            }.buttonStyle(FlightTextButton())
            mainButton
        }
        .animation(reduced ? nil : .easeInOut(duration: 0.36), value: step)
        .sheet(
            isPresented: $showingDetails,
            onDismiss: {
                defer { recheck = false }
                if recheck && offer && scene == .active { model.checkConnection() }
            }
        ) {
            FlightPage(title: "Setup details", id: "flight.details.done", close: { showingDetails = false }) {
                FlightSection {
                    info("What it is",
                        "Apple’s Developer Disk Image adds the controls Kestrel needs. Use it only if you’re authorized to use Apple’s developer tools.")
                    info("Where it comes from",
                        "Kestrel downloads 20.5 MB over Wi-Fi from doronz88’s DeveloperDiskImage mirror on GitHub, or its copy on jsDelivr, and checks every file against Xcode 27C47. It downloads before starting the local VPN, so your own VPN stays on until then.")
                    info("What Apple receives",
                        "For signing, Kestrel sends device identifiers directly to Apple. Your screen and microphone stay private during setup.")
                }
                Button("Check again") {
                    recheck = true
                    showingDetails = false
                }
                .buttonStyle(FlightButton(.quiet)).accessibilityIdentifier("flight.recheck")
            }
            .presentationDetents(type.isAccessibilitySize ? [.large] : [.fraction(0.62), .large])
        }
    }

    private func info(_ title: LocalizedStringKey, _ copy: LocalizedStringKey) -> some View { FlightRow(title: title, note: copy) }
    @ViewBuilder private var mainButton: some View {
        if busy {
            if model.supportStep == .installing || model.phase == .stopping {
                Color.clear.frame(height: 60).accessibilityHidden(true)
            } else {
                button("Cancel", "stop", secondary: true) {
                    if device.pairing || device.busy {
                        device.stop()
                    } else if model.signingIn {
                        model.cancelSignIn()
                    } else {
                        model.stop()
                    }
                }
            }
        } else if let fault, fault.fix != .none {
            switch fault.fix {
            case .pair: button("Pair again", "repair", action: device.pair)
            case .appSettings: button("Open Settings", "settings.open", action: AppSettings.open)
            case .signIn: accounts
            case .prepare where model.supportStep == .offer:
                button("Try again", "prepare", action: model.prepareControls)
            default:
                if device.paired { button("Try again", "verify", action: check) }
                else { button("Pair this iPhone", "pair", action: device.pair) }
            }
        } else if repair {
            button("Pair again", "repair", action: device.pair)
        } else if !device.paired {
            button("Pair this iPhone", "pair", action: device.pair)
        } else if offer {
            button("Download and install", "prepare", action: model.prepareControls)
        } else if !verified {
            button("Check connection", "verify", action: check)
        } else if !model.signedIn {
            accounts
        } else {
            button("Finish setup", "finish", action: finish)
        }
    }
    /// Either account is enough.
    @ViewBuilder private var accounts: some View {
        if model.brain == .plan {
            button("Connect \(model.brain.account)", "connect") { if model.brain.asksOnPage { providers() } else { model.signIn() } }
            other("Use another AI", action: providers)
        } else if model.brain.routed {
            button("Connect OpenRouter", "connect", action: router)
            other("Use ChatGPT instead") { model.signIn(.skydive) }
        } else {
            button("Connect ChatGPT", "connect") { model.signIn() }
            other("Use OpenRouter instead", action: router)
        }
    }
    private func other(_ label: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(label, action: action).font(.subheadline.weight(.medium)).foregroundStyle(.white)
            .buttonStyle(.plain).frame(minHeight: 44).contentShape(Rectangle())
            .accessibilityIdentifier("flight.connect.other")
    }
    private func check() {
        device.repairSuggested = false
        device.dismissFault()
        model.checkConnection()
    }
    private func button(_ label: String, _ id: String, secondary: Bool = false, action: @escaping () -> Void)
        -> some View
    {
        Button(action: action) {
            Text(label)
        }.buttonStyle(FlightButton(secondary ? .quiet : .primary))
            .accessibilityIdentifier("flight." + id)
    }
}
