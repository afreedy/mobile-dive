import AppIntents
import ActivityKit
import SwiftUI
import WidgetKit

@main struct DiveControls: WidgetBundle {
    var body: some Widget {
        CallButton()
        CallActivityWidget()
    }
}

/// The logo's blue, and the site's paper.
private let sky = Color(red: 0.165, green: 0.576, blue: 0.953)
private let paper = Color(red: 0.969, green: 0.957, blue: 0.918)
private let ink = Color(red: 0.078, green: 0.149, blue: 0.212)

private typealias Call = DiveCallAttributes.ContentState

private extension DiveCallAttributes.ContentState {
    /// It hovers while it listens, dives while it works and rests when it waits. The same as the bird in the app.
    /// Listening and hearing share one beat, so the bird doesn't start over at every word.
    enum Pose { case hover, dive, rest }
    var pose: Pose {
        switch mode {
        case .connecting, .listening, .hearing: .hover
        case .working: .dive
        case .held, .asking, .done: .rest
        }
    }
    /// Says what goes on without saying what about.
    var status: LocalizedStringKey {
        switch mode {
        case .connecting: "Connecting"
        case .listening: "Listening"
        case .hearing: "Hearing you"
        case .working: step > 0 ? "Step \(step)" : "On it"
        case .held: "Waiting"
        case .asking: "Needs your OK"
        case .done: "Done"
        }
    }
}

private struct CallActivityWidget: Widget {
    private func bird(_ call: Call, _ width: CGFloat) -> some View {
        Group {
            switch call.pose {
            case .hover: Flapping(every: 1.4, width: width)
            // Nearly as wide, and taller: the Island has room above and below.
            case .dive: Flapping(way: .dive, every: 1.3, width: min(width * 0.92, 48)).frame(width: width)
            case .rest: Image(.birdFold).resizable().scaledToFit().frame(width: width, height: width / 1.819)
            }
        }
        .id(call.pose).transition(.opacity).accessibilityHidden(true)
    }
    private func button(_ target: CallDestination, _ name: LocalizedStringKey, main: Bool) -> some View {
        Button(intent: DiveControlIntent(target)) { Text(name).font(.body.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 28) }
            .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).tint(main ? paper : .white.opacity(0.16)).foregroundStyle(main ? ink : .white)
    }
    @ViewBuilder private func short(_ call: Call) -> some View {
        switch call.mode {
        case .listening:
            if let start = call.connectedAt { Text(start, style: .timer).monospacedDigit().multilineTextAlignment(.trailing).frame(width: 46) }
        case .hearing: Image(systemName: "waveform").foregroundStyle(sky).accessibilityLabel("Hearing you")
        case .connecting: Image(systemName: "ellipsis").accessibilityLabel("Connecting")
        case .held: Image(systemName: "pause.fill").accessibilityLabel("Waiting")
        case .done: Image(systemName: "checkmark").foregroundStyle(paper).accessibilityLabel("Done")
        case .asking: Image(systemName: "questionmark").accessibilityLabel("Needs your OK")
        case .working: Text(call.status).contentTransition(.numericText())
        }
    }

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: DiveCallAttributes.self) { context in
            // The Lock Screen: never any words from the call.
            HStack(spacing: 14) {
                bird(context.state, 60)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Kestrel").font(.headline)
                    Text(context.state.status).font(.subheadline).opacity(0.8)
                }
                Spacer()
                button(.stop, "Stop", main: true).frame(width: 96)
            }
            .padding(16).foregroundStyle(.white).activityBackgroundTint(ink).activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { bird(context.state, 52).frame(minHeight: 44).padding(.leading, 6) }
                DynamicIslandExpandedRegion(.trailing) { short(context.state).font(.body.weight(.semibold)).frame(minHeight: 44).padding(.trailing, 8) }
                DynamicIslandExpandedRegion(.center) {
                    Text(context.state.words.isEmpty ? context.state.status : "\(context.state.words)")
                        .font(.body.weight(.medium)).lineLimit(3).minimumScaleFactor(0.85).multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack(spacing: 10) {
                        if context.state.mode == .working || context.state.mode == .held {
                            button(.hold, context.state.mode == .held ? "Continue" : "Wait", main: false)
                        }
                        button(.stop, "Stop", main: true)
                    }.padding(.top, 6)
                }
            } compactLeading: { bird(context.state, 38) } compactTrailing: {
                short(context.state).font(.subheadline.weight(.semibold))
            } minimal: { bird(context.state, 26) }
            .keylineTint(sky)
        }
    }
}

struct CallButton: ControlWidget {
    struct Provider: ControlValueProvider {
        var previewValue: CallControl { .idle }
        func currentValue() async throws -> CallControl { .read() }
    }

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: CallControl.kind, provider: Provider()) { phase in
            ControlWidgetButton(action: DiveControlIntent(phase.action)) {
                switch phase {
                case .idle: Label("Talk", image: .kestrel)
                case .starting: Label("Cancel Start", systemImage: "xmark.circle.fill")
                case .live: Label("Stop", systemImage: "stop.circle.fill")
                case .stopping: Label("Ending…", systemImage: "hourglass")
                }
            }
            .tint(phase == .stopping ? .orange : phase == .live ? .red : sky)
        }
        .displayName("Kestrel")
        .description("Start or stop talking to Kestrel.")
    }
}
