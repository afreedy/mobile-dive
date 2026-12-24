import AVFAudio
import SwiftUI
import UIKit

/// A single owner-initiated path from local setup to live sharing. Opening a
/// sheet, closing Safari or returning from Settings never starts a session.
struct LiveView: View {
    @ObservedObject var model: FlightLive
    @ObservedObject var setup: FlightModel
    @Environment(\.scenePhase) private var scene
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var sheet: Panel?
    @State private var page: AuthorizationPage?
    @State private var afterSheet: SettingsStep?
    @State private var showTest = false
    @AppStorage("flight.completedSetup") private var completedSetup = false
    @State private var pendingCheck = false
    @State private var draft = ""
    @State private var typing = false
    /// The answer just came in, so the bird brakes for a moment.
    @State private var braking = false
    @FocusState private var writing: Bool
    @State private var micDenied = AVAudioApplication.shared.recordPermission == .denied

    private enum Panel: String, Identifiable {
        case settings = "Settings"
        case providers = "Your AI"
        case router = "OpenRouter"
        var id: String { rawValue }
    }

    private var idle: Bool {
        model.phase == .idle && !model.signingIn && !setup.busy && !setup.pairing
    }
    private var shouldCheck: Bool {
        setup.paired && !model.signedIn && !model.readyForLogin
    }
    private var guided: Bool {
        guard !live else { return false }
        if model.supportStep != .idle { return true }
        guard model.phase == .idle || model.checking else { return false }
        return !completedSetup || !setup.paired || !model.signedIn || model.needsPairing || setup.repairSuggested
    }
    private var live: Bool { model.phase == .live }
    private var interrupted: Bool { idle && model.fault != nil }
    private var level: Double {
        model.level.isFinite ? max(0, min(1, Double(model.level))) : 0
    }
    private var paused: Bool { sheet != nil || page != nil || showTest || scene != .active }
    private var answer: String? {
        guard idle, setup.paired, model.signedIn, !interrupted, !micDenied,
            let text = model.lastAnswer, !text.isEmpty
        else { return nil }
        return text
    }
    /// What Skydive said last, while the call is open.
    private var said: String? {
        guard live, model.ask == nil, let text = model.lastAnswer, !text.isEmpty else { return nil }
        return text
    }
    private func send() {
        let words = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty, model.reply(words) else { return }
        draft = ""
        writing = false
    }
    /// Set up, between calls, with nothing to fix.
    private var settled: Bool {
        idle && !interrupted && setup.paired && model.signedIn && !micDenied
    }
    private var elapsed: String {
        String(format: "%d:%02d", model.activeSeconds / 60, model.activeSeconds % 60)
    }

    var body: some View {
        NavigationStack {
            Group {
                if guided {
                    FlightGuide(
                        model: model, device: setup,
                        finish: {
                            pendingCheck = false
                            model.dismissError()
                            completedSetup = true
                        }, test: { showTest = true }, router: { sheet = .router }, providers: { sheet = .providers })
                } else {
                    home
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) { header.padding(.horizontal, 24).padding(.top, 6).foregroundStyle(.white) }
            .animation(reduced ? nil : .smooth(duration: 0.32), value: model.phase)
            .toolbar(.hidden, for: .navigationBar)
            // White words on the sky, dark ones on the paper of the tap test.
            .preferredColorScheme(showTest ? .light : .dark)
            // The touch probe requires its window's root controller to be free
            // of presented controllers. Push it only after the sheet is gone.
            .navigationDestination(isPresented: $showTest) {
                FlightView(model: setup)
                    .navigationTitle("Test one tap")
                    .navigationBarTitleDisplayMode(.inline)
                    .navigationBarBackButtonHidden(setup.busy || setup.pairing)
                    .toolbar(.visible, for: .navigationBar)
            }
        }
        .tint(FlightPalette.action)
        .sheet(item: $sheet, onDismiss: finishSheet) { panel in
            Group {
                switch panel {
                case .settings:
                    SettingsPage(
                        paired: setup.paired, signedIn: model.signedIn, canSignIn: setup.paired && (model.readyForLogin || model.brain.asksOnPage),
                        brain: model.brain, use: model.use, changed: model.refresh,
                        go: { step in
                            afterSheet = step
                            sheet = nil
                        }, signOut: model.signOut, close: { sheet = nil })
                case .providers:
                    ProviderPage(signIn: {
                        afterSheet = .plan
                        sheet = nil
                    }, changed: model.refresh, close: { sheet = nil })
                case .router:
                    RouterPage(connect: {
                        afterSheet = .router
                        sheet = nil
                    }, paste: { key in
                        let trouble = await model.connect(key: key)
                        if trouble == nil { sheet = nil }
                        return trouble
                    }, close: { sheet = nil })
                }
            }
            .preferredColorScheme(.light)
        }
        .onChange(of: setup.paired) { _, paired in
            model.pairingChanged()
            pendingCheck = paired
            completedSetup = false
        }
        .onAppear {
            // Setup often ends in a restart. Pick it up where it stopped.
            if setup.paired && !completedSetup { pendingCheck = true }
        }
        .onChange(of: setup.pairingRevision) { _, _ in
            // A successful replacement keeps paired == true. It must still
            // invalidate the previous session and verify the new trust.
            model.pairingChanged()
            completedSetup = false
            pendingCheck = true
        }
        .onChange(of: model.needsPairing) { _, needed in
            if needed { completedSetup = false }
        }
        .task(id: pendingCheck && scene == .active && idle && sheet == nil && !showTest) {
            guard pendingCheck, setup.paired, scene == .active, idle, sheet == nil, !showTest else { return }
            // Returning from Settings can produce more than one activation.
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            guard pendingCheck, setup.paired, scene == .active, idle, sheet == nil, !showTest,
                UIApplication.shared.isProtectedDataAvailable
            else { return }
            pendingCheck = false
            model.checkConnection()
        }
        .onChange(of: CallRequest.shared.asked != nil && scene == .active, initial: true) { _, waiting in
            if waiting, let action = CallRequest.shared.take() { Task { await pressed(action) } }
        }
        .onChange(of: model.supportStep) { _, step in
            if step == .offer { completedSetup = false }
        }
        .onChange(of: scene) { _, phase in
            if phase == .active { micDenied = AVAudioApplication.shared.recordPermission == .denied }
        }
        .onChange(of: model.account.browserURL) { _, url in
            page = url.map { AuthorizationPage(url: $0) }
        }
        .sheet(
            item: $page,
            onDismiss: {
                if model.account.browserURL != nil { model.cancelSignIn() }
            }
        ) { login in
            LoginSheet(url: login.url).ignoresSafeArea()
        }
    }

    private var header: some View {
        HStack {
            Text("Kestrel").font(FlightFont.mark(24)).tracking(-1.2).lineLimit(1).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 12)
            if guided && setup.paired && model.signedIn && model.supportStep != .offer && !model.needsPairing
                && !setup.repairSuggested
            {
                Button {
                    pendingCheck = false
                    model.dismissError()
                    completedSetup = true
                } label: { symbol("xmark") }.buttonStyle(.plain)
                    .disabled(!idle).opacity(idle ? 1 : 0).accessibilityHidden(!idle)
                    .accessibilityLabel("Close setup").accessibilityIdentifier("flight.skip")
            } else if live {
                Text(elapsed).font(.headline.monospacedDigit()).frame(minHeight: 46)
                    .accessibilityLabel("Call time").accessibilityValue(elapsed)
            }
            if !live {
                Button { sheet = .settings } label: { symbol("slider.horizontal.3") }.buttonStyle(.plain)
                    .disabled(!idle).opacity(idle ? 1 : 0).accessibilityHidden(!idle)
                    .accessibilityLabel(Panel.settings.rawValue).accessibilityIdentifier("flight.settings")
            }
        }.dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }
    private func symbol(_ name: String) -> some View {
        Image(systemName: name).font(.system(size: 20, weight: .medium)).frame(width: 46, height: 46, alignment: .trailing).contentShape(Rectangle())
    }

    private var working: Bool { live && model.dive.working && !model.dive.paused && model.ask == nil }
    private var mood: BirdMood {
        if interrupted { return .low }
        if braking { return .done }
        if working { return .working }
        return idle ? .ready : .listening
    }
    private var home: some View {
        SkyScreen(mood: mood, level: live ? level : 0, steps: model.dive.done, paused: paused,
            reading: interrupted || (typeSize >= .xxLarge && !idle), under: working) { message } floor: { action }
            .onChange(of: model.lastAnswer) { _, now in braking = now != nil }
            .task(id: braking) {
                guard braking else { return }
                try? await Task.sleep(for: .seconds(1.7))
                braking = false
            }
            .onChange(of: model.phase) { typing = false }
    }
    /// Put away the last answer, error or check and return to "Ready when you are".
    private func reset() {
        guard idle else { return }
        withAnimation(reduced ? nil : .smooth(duration: 0.32)) { model.clear() }
    }

    private var headline: String {
        if setup.pairing || setup.busy { return setup.title }
        if model.signingIn { return "Finish signing in" }
        switch model.phase {
        case .idle:
            if interrupted, let fault = model.fault { return fault.title }
            if !setup.paired { return setup.title.isEmpty ? "Your iPhone, by voice" : setup.title }
            if model.checked { return "Controls verified" }
            if shouldCheck { return "Check iPhone controls" }
            if !model.signedIn { return "Connect your account" }
            return micDenied ? "Microphone is off" : ""
        case .waking, .connecting: return model.checking ? "Checking controls" : "Warming up"
        case .sharing: return "Share your screen"
        case .live:
            if model.ask != nil { return "Allow this step?" }
            if model.dive.working { return model.dive.paused ? "Waiting" : model.dive.newest ?? model.dive.asked }
            return "I’m listening"
        case .testing: return "Checking controls"
        case .stopping: return model.status.isEmpty ? "Ending session" : "Warming up"
        }
    }
    private var detail: String {
        if setup.pairing || setup.busy { return setup.info }
        if model.signingIn { return "Return here after approving in Safari." }
        if interrupted { return model.fault?.message ?? "" }
        if !model.status.isEmpty && model.phase != .idle { return model.status }
        switch model.phase {
        case .idle:
            if !setup.paired { return setup.info }
            if shouldCheck || !model.signedIn || model.checked { return "" }
            return micDenied ? "Turn it on in Settings." : ""
        case .sharing: return "Turn on Microphone, choose Share Entire Screen, then close the panel."
        case .live: return model.dive.paused ? "Say “continue” when you’re ready." : ""
        case .waking, .connecting, .testing: return "Keep Kestrel open."
        case .stopping: return ""
        }
    }
    @ViewBuilder private var message: some View {
        if let answer {
            BigWords(answer).privacySensitive()
                .contextMenu {
                    Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = answer }
                    Button("Clear", systemImage: "xmark", action: reset)
                }
                .accessibilityAction(named: "Clear", reset).accessibilityIdentifier("flight.answer")
        } else if live, model.ask == nil, !model.dive.working, let words = model.heard {
            BigWords(words).privacySensitive().accessibilityIdentifier("flight.heard")
        } else if let said, !model.dive.working {
            BigWords(said).privacySensitive().accessibilityIdentifier("flight.said")
        } else {
            if !headline.isEmpty {
                BigWords(headline, size: working || interrupted ? 32 : nil).accessibilityAddTraits(.isHeader)
                    .contentTransition(.opacity).animation(reduced ? nil : .smooth(duration: 0.25), value: headline)
                    .accessibilityIdentifier(live && model.dive.working ? "flight.step" : "flight.headline")
            }
            if let ask = model.ask, live {
                Text(verbatim: ask.text).font(.title3).lineSpacing(3).privacySensitive()
                    .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("flight.ask")
            } else if !detail.isEmpty {
                Text(detail).font(.body).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
            }
            if interrupted, let fault = model.fault { FaultSteps(fault: fault) }
        }
    }
    private var answering: some View {
        HStack(spacing: 8) {
            TextField("Type instead", text: $draft, axis: .vertical).lineLimit(1...4)
                .focused($writing).submitLabel(.send).multilineTextAlignment(.leading)
                .onChange(of: draft) { _, text in
                    if text.hasSuffix("\n") { send() }
                }
                .padding(.leading, 20).padding(.vertical, 18)
                .accessibilityIdentifier("flight.reply")
            Button(action: send) {
                Image(systemName: "arrow.up").font(.system(size: 16, weight: .bold)).foregroundStyle(FlightPalette.paper)
                    .frame(width: 38, height: 38).background(FlightPalette.ink, in: Circle())
                    .frame(width: 46, height: 46).contentShape(Circle())
            }
            .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .opacity(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.35 : 1)
            .accessibilityLabel("Send").accessibilityIdentifier("flight.send").padding(.trailing, 7)
        }
        .foregroundStyle(FlightPalette.ink)
        .background(FlightPalette.paper, in: RoundedRectangle(cornerRadius: 30, style: .continuous))
        .tint(FlightPalette.action).environment(\.colorScheme, .light)
    }

    @ViewBuilder private var action: some View {
        if live, model.ask != nil {
            HStack(spacing: 12) {
                Button("Don’t Allow") { model.allow(false) }.buttonStyle(FlightButton(.quiet))
                    .accessibilityIdentifier("flight.deny")
                Button("Allow") { model.allow(true) }.buttonStyle(FlightButton())
                    .accessibilityIdentifier("flight.allow")
            }
        } else if live, typing || said != nil { answering }
        if interrupted, let fault = model.fault {
            HStack(spacing: 28) {
                FaultDetailsButton(fault: fault, report: model.report)
                Button("Dismiss", action: model.dismissError)
                    .buttonStyle(FlightTextButton()).accessibilityIdentifier("flight.dismiss")
            }
        }
        if !idle {
            HStack(spacing: 10) {
            if live, model.ask == nil, !typing, said == nil {
                Button { typing = true; writing = true } label: { Image(systemName: "keyboard") }
                    .buttonStyle(FlightButton(.quiet)).frame(width: 76)
                    .accessibilityLabel("Type instead").accessibilityIdentifier("flight.type")
            }
            primary(live ? "Stop" : "Cancel", id: "stop", secondary: !live) {
                if setup.pairing || setup.busy {
                    setup.stop()
                } else if model.signingIn {
                    model.cancelSignIn()
                } else {
                    model.stop()
                }
            }.disabled(model.phase == .stopping || model.supportStep == .installing)
            }
        } else if interrupted, let fault = model.fault, fault.fix == .appSettings {
            primary("Open Settings", id: "settings.open", perform: AppSettings.open)
        } else if interrupted, let fault = model.fault, fault.fix == .pair {
            primary("Pair again", id: "repair", perform: setup.pair)
        } else if !setup.paired {
            primary("Pair this iPhone", id: "pair", perform: setup.pair)
        } else if shouldCheck {
            primary("Check connection", id: "verify", perform: model.checkConnection)
        } else if !model.signedIn {
            primary("Connect \(model.brain.account)", id: "connect") { connect() }
        } else if micDenied {
            primary("Open Settings", id: "microphone", perform: AppSettings.open)
        } else if interrupted {
            primary("Try again", id: "start", perform: model.start)
        } else {
            primary("Talk", id: "start", perform: model.start)
        }
    }
    private func primary(_ name: String, id: String, secondary: Bool = false, perform: @escaping () -> Void) -> some View {
        Button(name, action: perform).buttonStyle(FlightButton(secondary ? .quiet : .primary)).accessibilityIdentifier("flight." + id)
    }

    /// Control Center, the Action button or Siri. Unfinished setup just stays on screen.
    private func pressed(_ action: CallRequest.Action) async {
        if live {
            if action == .toggle { model.stop() }
            return
        }
        guard model.phase == .idle else { return }
        afterSheet = nil
        sheet = nil
        // A page may be closing, or the last call.
        for _ in 0..<50 where !(model.phase == .idle && UIApplication.shared.applicationState == .active) {
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
        }
        guard !guided, idle, page == nil, !showTest else { return }
        model.start()
    }

    private func connect() {
        if model.brain.asksOnPage { sheet = model.brain.routed ? .router : .providers } else { model.signIn() }
    }
    private func finishSheet() {
        let action = afterSheet
        afterSheet = nil
        guard scene == .active, UIApplication.shared.isProtectedDataAvailable,
            idle, !showTest, page == nil
        else { return }
        switch action {
        case .signIn: connect()
        case .plan: model.signIn(.plan)
        case .router: model.signIn(.mix)
        case .pair: setup.pair()
        case .guide:
            model.pairingChanged()
            completedSetup = false
        case .check: model.checkConnection()
        case .test: showTest = true
        case .forget: setup.forget()
        case nil: break
        }
    }
}
