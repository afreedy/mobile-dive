import SwiftUI

struct HelpPage: View {
    let close: () -> Void
    var body: some View {
        FlightPage(title: "How it works", id: "help.done", close: close) {
            FlightSection(title: "In three steps") {
                HelpStep(title: "Start", words: "Tap Talk, turn on the microphone and share your entire screen.")
                HelpStep(title: "Talk", words: "Use any app and say what you want. The bird in the Dynamic Island hovers while it listens and dives while it works.")
                HelpStep(title: "Steer", words: "Say “wait” and it holds still, “continue” and it goes on, “stop” and it drops the task. Say anything else and it changes course.")
            }
            FlightSection(title: "Try saying") {
                ForEach(["Play a cooking video on YouTube", "Text Sam that I’m ten minutes late", "Find a coffee shop open near me", "Multiply 47 by 29 in Calculator"], id: \.self) { FlightRow(title: "“\($0)”") }
            }
            FlightSection(title: "Good to know") {
                HelpTopic(title: "Action button", words: "\(ActionButton.steps)")
                HelpTopic(title: "Control Center", words: "\(ControlButton.steps)")
                HelpTopic(title: "What your AI receives",
                    words: "Pictures of your entire screen during a call, including notifications, and your words. With Skydive or OpenRouter your voice is sent too. It can also control this iPhone until the call ends. Keep sensitive information offscreen.")
                HelpTopic(title: "Pairing",
                    words: "On trusted Wi-Fi, tap Pair this iPhone and allow Local Network. In Settings → Privacy & Security → Developer Mode, select Kestrel. If Developer Mode isn’t listed, wait 10 seconds while Kestrel is pairing and reopen Settings. If you need to turn it on, restart, confirm after unlocking and pair again.")
                HelpTopic(title: "The one-time download",
                    words: "If iOS needs Apple’s control files, Kestrel downloads 20.5 MB and installs them. Keep the app open until it finishes. Speak replies also gets its voice once, 28 MB.")
                HelpTopic(title: "Your AI",
                    words: "Use the ChatGPT plan you have, Claude Code on your own Mac, or an API key from OpenAI, Claude, Gemini or OpenRouter. Change it any time in Settings.")
                HelpTopic(title: "Your own VPN",
                    words: "iOS runs one VPN at a time, so Kestrel Local replaces yours during a call. Reconnect yours afterward if needed. If your VPN app can return 10.7.0.1 to this iPhone, Kestrel uses it instead and leaves it connected. Clash, sing-box and Surge support this. Fix a problem has the setting.")
                HelpTopic(title: "Cellular data",
                    words: "iOS opens controls on Wi-Fi or in Airplane Mode, not on cellular alone. When asked, turn on Airplane Mode for a moment, then turn it off again. The call keeps working on cellular.")
            }
            FlightSection(footer: "Every problem shows a code such as MD-31. Tap Details for steps and a report you can share.") {
                Link(destination: FlightFault.guide) {
                    FlightRow(title: "Fix a problem", note: "Open the troubleshooting guide") {
                        RowArrow(leaves: true)
                    }
                }
                .buttonStyle(RowButton())
            }
        }
    }
}

private struct HelpStep: View {
    let title: LocalizedStringKey
    let words: LocalizedStringKey
    var body: some View { FlightRow(title: title, note: words).accessibilityElement(children: .combine) }
}

private struct HelpTopic: View {
    let title: LocalizedStringKey
    let words: LocalizedStringKey
    var body: some View {
        DisclosureGroup { Text(words) } label: { FlightRow(title: title) }
            .disclosureGroupStyle(FlightDisclosure())
    }
}
