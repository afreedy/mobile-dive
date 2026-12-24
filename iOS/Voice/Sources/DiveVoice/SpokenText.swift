import Foundation

/// Takes out the marks an answer has for the eye. The voice's own reader writes
/// out numbers, prices and times.
enum SpokenText {
    static func plain(_ text: String) -> String {
        text.replacing(#/\[([^\]]+)\]\([^)\s]+\)/#) { $0.output.1 }
            .replacing(#/[*_`\#“”"]+/#, with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
