import SwiftUI
import UIKit

/// Which service plans the steps.
struct ProviderSections: View {
    /// Leaves this page to sign in with ChatGPT.
    let signIn: () -> Void
    let changed: () -> Void
    @State private var book = ProviderBook.saved
    @State private var accounts = MacAccounts.saved

    var body: some View {
        if ProviderDesk.ready(book.chosen) {
            FlightSection(title: "Model", footer: "Less thinking means quicker steps.") {
                ModelRows(kind: book.chosen, setup: $book[book.chosen]).padding(.vertical, 6)
            }
            .id("\(book.chosen) \(accounts.chosen)")
        }
        if book.chosen == .mac, ProviderDesk.ready(.mac) { MacAccountRows(accounts: $accounts, model: book[.mac].model) }
        FlightSection(title: "Who plans", footer: "\(book.chosen.maker) gets a picture of your screen and your words as text. Your voice stays on this iPhone.") {
            ForEach(ProviderKind.allCases, id: \.self) { kind in
                NavigationLink { ProviderDetail(kind: kind, book: $book, signIn: signIn, changed: changed) } label: {
                    FlightRow(title: LocalizedStringKey(kind.name), note: LocalizedStringKey(kind.note)) {
                        Text(book.chosen == kind ? "In use" : ProviderDesk.ready(kind) ? "Connected" : "").font(.subheadline.weight(.medium)).foregroundStyle(FlightPalette.good)
                        RowArrow()
                    }
                }
                .buttonStyle(RowButton()).accessibilityIdentifier("provider." + kind.rawValue)
            }
        }
        FlightSection(footer: "Takes over when the first is out of allowance or can’t be reached. It then gets your screen too.") {
            LabeledContent("Backup") {
                Picker("Backup", selection: $book.backup) {
                    Text("None").tag(ProviderKind?.none)
                    ForEach(ProviderKind.allCases.filter { $0 != book.chosen && ProviderDesk.ready($0) }, id: \.self) { Text($0.name).tag(ProviderKind?.some($0)) }
                }
                .labelsHidden().accessibilityIdentifier("provider.backup")
            }
            .padding(.vertical, 6)
        }
        .onChange(of: book) { _, next in ProviderBook.saved = next; changed() }
    }
}

/// Which sign-in on the Mac answers, for each service there.
private struct MacAccountRows: View {
    @Binding var accounts: MacAccounts
    /// Such as "codex:gpt-6.3-astra".
    let model: String
    var body: some View {
        FlightSection(title: "Accounts on your Mac", footer: "To add one, run “node Bridge/accounts.mjs add codex work” on your Mac. It also takes claude and antigravity, and any name.") {
            if accounts.known.isEmpty { Text("Looking on your Mac…").font(.subheadline).foregroundStyle(FlightPalette.detail).padding(.vertical, 14) }
            ForEach(accounts.makers, id: \.self) { maker in row(maker) }
        }
        .task { accounts = await ProviderDesk.accounts() }
    }
    private func row(_ maker: String) -> some View {
        let all = accounts.of(maker), use = accounts.use(maker)
        return FlightRow(title: LocalizedStringKey(all[0].service), note: "\(use.map { [$0.one.note, model.hasPrefix(maker + ":") ? "In use" : ""].filter { !$0.isEmpty }.joined(separator: " · ") } ?? "Signed out on your Mac. Pick another.")") {
            if all.count < 2, let use { Text(use.one.name).font(.subheadline).foregroundStyle(FlightPalette.detail) } else { Menu {
                Picker(all[0].service, selection: Binding(get: { use?.one.account ?? "" }, set: { accounts.chosen[maker] = $0; MacAccounts.saved = accounts })) {
                    ForEach(all) { one in Text([one.name, one.note].filter { !$0.isEmpty }.joined(separator: " · ")).tag(one.account) }
                }
            } label: {
                HStack(spacing: 5) {
                    Text(use?.one.name ?? "Pick").lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down").font(.caption2).accessibilityHidden(true)
                }
                .foregroundStyle(FlightPalette.ink)
            }
            .accessibilityIdentifier("account." + maker) }
        }
    }
}

/// Which model, and how hard it thinks. Only levels that model has.
private struct ModelRows: View {
    let kind: ProviderKind
    @Binding var setup: ProviderSetup
    @State private var list = [ModelChoice]()
    @State private var asking = false
    private var chosen: ModelChoice? { list.first { $0.id == setup.model } }
    private var makers: [String] { list.reduce(into: []) { if !$0.contains($1.maker) { $0.append($1.maker) } } }
    private var efforts: [String] { chosen?.efforts ?? ["low", "medium", "high"] }

    var body: some View {
        LabeledContent("Model") {
            Menu {
                if setup.model.isEmpty { Text("Quickest") }
                if makers.count > 1 {
                    // One list of everything would bury the last service.
                    ForEach(makers, id: \.self) { maker in Menu(maker.isEmpty ? "Others" : maker) { picker(list.filter { $0.maker == maker }) } }
                } else { picker(list) }
            } label: { value(chosen.map { $0.maker.isEmpty ? $0.name : "\($0.name) · \($0.maker)" } ?? (setup.model.isEmpty ? "Quickest" : setup.model)) }
                .disabled(list.isEmpty).accessibilityIdentifier("model.pick")
        }
        .frame(minHeight: 44)
        LabeledContent("Thinking") {
            Menu {
                Picker("Thinking", selection: $setup.effort) {
                    Text(ModelChoice.level(nil)).tag(String?.none)
                    ForEach(efforts, id: \.self) { Text(ModelChoice.level($0)).tag(String?.some($0)) }
                }
            } label: { value(ModelChoice.level(setup.effort)) }
                .disabled(efforts.isEmpty).accessibilityIdentifier("model.effort")
        }
        .frame(minHeight: 44)
        .onChange(of: setup.model) {
            // A level the new model doesn't have would be refused.
            if let efforts = chosen?.efforts, let effort = setup.effort, !efforts.contains(effort) { setup.effort = efforts.first }
        }
        .task {
            list = ModelChoice.known(kind)
            asking = true
            list = await ProviderDesk.models(kind)
            asking = false
        }
        if asking, list.isEmpty { ProgressView().frame(maxWidth: .infinity) }
    }
    private func picker(_ models: [ModelChoice]) -> some View {
        Picker("Model", selection: $setup.model) { ForEach(models) { Text($0.name).tag($0.id) } }.pickerStyle(.inline).labelsHidden()
    }
    private func value(_ words: String) -> some View {
        HStack(spacing: 5) {
            Text(words).lineLimit(1).truncationMode(.middle)
            Image(systemName: "chevron.up.chevron.down").font(.caption2).accessibilityHidden(true)
        }
        .foregroundStyle(FlightPalette.ink)
    }
}

private struct ProviderDetail: View {
    let kind: ProviderKind
    @Binding var book: ProviderBook
    let signIn: () -> Void
    let changed: () -> Void
    @State private var secret = ""
    @State private var note: String?
    @State private var working = false
    @State private var ready = false
    @State private var leaving = false

    var body: some View {
        Form {
            Section {
                if ready {
                    Button(book.chosen == kind ? "In use" : "Use this") { book.chosen = kind; if book.backup == kind { book.backup = nil } }
                        .disabled(book.chosen == kind).accessibilityIdentifier("provider.use")
                    Button(working ? "Working…" : "Test") { run { await ProviderDesk.test(kind) } }.disabled(working).accessibilityIdentifier("provider.test")
                }
                if let note { Text(note).accessibilityIdentifier("provider.note") }
            }
            if kind == .chatGPT {
                if !ready { Button("Continue with ChatGPT") { book.chosen = .chatGPT; ProviderBook.saved = book; signIn() }.accessibilityIdentifier("provider.signin") }
            } else {
                Section {
                    if kind.needsAddress {
                        TextField("http://my-mac.local:11434/v1", text: $book[kind].base).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                            .accessibilityIdentifier("provider.address")
                    }
                    SecureField(kind == .mac ? "Link from your Mac" : kind.needsAddress ? "Key, if it needs one" : "API key", text: $secret).accessibilityIdentifier("provider.key")
                    Button("Paste") { secret = UIPasteboard.general.string ?? "" }
                    Button("Save") { run { let trouble = await ProviderDesk.save(secret, for: kind); if trouble == nil { secret = "" }; return trouble ?? "Saved." } }
                        .disabled(secret.isEmpty || working).accessibilityIdentifier("provider.save")
                } footer: {
                    if kind == .mac { Text("On your Mac, sign in to Claude Code, Codex or Antigravity as usual. Then run “node Bridge/mac.mjs --copy” from this app’s source and paste the link here.") }
                }
            }
            Section("Model") {
                TextField(kind == .chatGPT ? "Quickest one on your plan" : "Model", text: $book[kind].model).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityIdentifier("provider.model")
                if ready { ModelRows(kind: kind, setup: $book[kind]) }
            }
            if ready, kind != .compatible {
                Button("Disconnect", role: .destructive) { leaving = true }.accessibilityIdentifier("provider.remove")
                    .confirmationDialog("Disconnect \(kind.name)?", isPresented: $leaving, titleVisibility: .visible) {
                        Button("Disconnect", role: .destructive) { note = ProviderDesk.remove(kind); refresh() }.accessibilityIdentifier("provider.remove.sure")
                    } message: {
                        Text(kind == .mac ? "You’ll need a new link from your Mac to connect again." : "You’ll need to connect it again to use it.")
                    }
            }
        }
        .scrollContentBackground(.hidden).background { FlightPalette.paper.ignoresSafeArea() }
        .navigationTitle(kind.name).navigationBarTitleDisplayMode(.inline)
        .onChange(of: book) { refresh() }
        .task { refresh() }
    }
    private func refresh() { ProviderBook.saved = book; ready = ProviderDesk.ready(kind); changed() }
    private func run(_ work: @escaping () async -> String) {
        working = true
        note = nil
        Task { note = await work(); working = false; refresh() }
    }
}

/// The same choices from setup, before anything else is connected.
struct ProviderPage: View {
    let signIn: () -> Void
    let changed: () -> Void
    let close: () -> Void
    var body: some View {
        FlightPage(title: "Your AI", id: "providers.done", close: close) { ProviderSections(signIn: signIn, changed: changed) }
    }
}
