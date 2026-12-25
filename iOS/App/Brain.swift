import Foundation

/// Who runs the phone.
enum Brain: String, CaseIterable, Sendable {
    /// `plan` listens on this phone and lets a model of the owner's choice write
    /// whole plans. Skydive is one OpenAI model that listens, watches and acts.
    /// `mix` is a speech service and a vision model that takes one step at a
    /// time, both paid from the owner's OpenRouter account.
    case plan, skydive, mix
    private static let slot = "brain"
    /// The app only offers the planner now. A phone that had picked another before goes to it.
    static var chosen: Self {
        get { .plan }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: slot) }
    }
    var routed: Bool { self == .mix }
    /// What the app calls it in a sentence or on a button.
    var name: String { self == .skydive ? "Skydive" : "Kestrel" }
    /// Where its owner signs in.
    var account: String {
        switch self {
        case .plan: ProviderBook.saved.chosen.name
        case .skydive: "ChatGPT"
        case .mix: "OpenRouter"
        }
    }
    /// Who runs the service behind it, for a sentence about a failure.
    var service: String { self == .skydive ? "Skydive" : account }
    /// Connecting takes more than a sign-in page: a key, an address or a link.
    var asksOnPage: Bool { routed || self == .plan && ProviderBook.saved.chosen != .chatGPT }
}
