import SwiftUI
import UIKit

/// The numbered steps for one failure, on paper or in the sky.
struct FaultSteps: View {
    let fault: FlightFault
    var body: some View {
        if !fault.steps.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(Array(fault.steps.enumerated()), id: \.offset) { index, step in
                    HStack(alignment: .firstTextBaseline, spacing: 14) {
                        Text("\(index + 1)").font(FlightFont.serif(20, .title3)).frame(minWidth: 14, alignment: .leading).accessibilityHidden(true)
                        Text(step).font(.body).lineSpacing(2).multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Step \(index + 1). \(step)")
                }
            }
            .padding(.top, 6).frame(maxWidth: 480)
            .accessibilityIdentifier("flight.fault.steps")
        }
    }
}

/// Opens the report. The code stays visible so it can be read out or searched.
struct FaultDetailsButton: View {
    let fault: FlightFault
    let report: String
    @State private var showing = false
    var body: some View {
        Button { showing = true } label: {
            HStack(spacing: 6) {
                Text("Details")
                Text(fault.label).font(.footnote.weight(.semibold).monospaced())
                    .opacity(0.75)
            }
        }
        .buttonStyle(FlightTextButton())
        .accessibilityLabel("Details, code \(fault.label)")
        .accessibilityIdentifier("flight.fault.details")
        .sheet(isPresented: $showing) { FaultSheet(fault: fault, report: report) }
    }
}

struct FaultSheet: View {
    let fault: FlightFault
    let report: String
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false
    var body: some View {
        FlightPage(title: "\(fault.label)", id: "flight.fault.done", close: { dismiss() }) {
            VStack(alignment: .leading, spacing: 6) {
                Text(fault.title).font(FlightFont.serif(32)).tracking(-0.4).accessibilityAddTraits(.isHeader)
                Text(fault.message).font(.body).foregroundStyle(FlightPalette.detail).lineSpacing(2)
            }
            FlightSection {
                Link(destination: fault.link) {
                    FlightRow(title: "How to fix \(fault.label)", note: "Open the troubleshooting guide") {
                        RowArrow(leaves: true)
                    }
                }
                .buttonStyle(RowButton()).accessibilityIdentifier("flight.fault.guide")
            }
            FlightSection(title: "Report",
                footer: "Setup steps, simple counts, sound levels, screen sizes, iPhone model and iOS version only. No names, addresses, account details or screen contents. Nothing is sent unless you share it.") {
                ScrollView(.horizontal) {
                    Text(verbatim: report).font(.caption.monospaced()).lineSpacing(3).textSelection(.enabled).padding(.vertical, 10)
                        .accessibilityIdentifier("flight.fault.report")
                }
                .scrollIndicators(.visible)
            }
        } bottom: {
            // Always in view, also on a short screen.
            HStack(spacing: 12) {
                Button {
                    UIPasteboard.general.string = report
                    copied = true
                } label: {
                    let symbol = copied ? "checkmark" : "doc.on.doc"
                    ViewThatFits(in: .horizontal) {
                        Label(copied ? "Copied" : "Copy report", systemImage: symbol)
                        Label(copied ? "Copied" : "Copy", systemImage: symbol)
                    }
                    .lineLimit(1)
                }
                .buttonStyle(FlightButton())
                .accessibilityLabel(copied ? "Copied" : "Copy report").accessibilityIdentifier("flight.fault.copy")
                ShareLink(item: report) { Label("Share", systemImage: "square.and.arrow.up").lineLimit(1) }
                    .buttonStyle(FlightButton(.quiet)).accessibilityIdentifier("flight.fault.share")
            }
            .padding(.horizontal, 24).padding(.vertical, 10)
        }
        .presentationDetents([.large])
    }
}

@MainActor enum AppSettings {
    static func open() {
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
    }
    static func notifications() {
        if let url = URL(string: UIApplication.openNotificationSettingsURLString) { UIApplication.shared.open(url) }
    }
}
