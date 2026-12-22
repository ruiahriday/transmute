import AppKit
import SwiftUI

/// The Smart names section of Settings.
struct SmartNamesSection: View {
    @AppStorage(Prefs.smartNames) private var enabled = true
    @AppStorage(Prefs.smartNamesEngine) private var engine = SmartNameEngine.onDevice.rawValue
    @AppStorage(Prefs.smartNamesKeepDate) private var keepDate = true
    @AppStorage(Prefs.smartNamesSystemShots) private var systemShots = false
    @AppStorage(Prefs.smartNamesClaudeModel) private var claudeModel = ClaudeNamer.defaultModel
    @State private var keyDraft = ""
    @State private var keyLoaded = false
    @State private var keyStatus: KeyStatus = .unknown
    @ObservedObject private var names = SmartNames.shared
    /// For the window pictures: how Apple Intelligence shows up, without asking this Mac.
    var statusOverride: AppleIntelligence.Status?

    enum KeyStatus: Equatable {
        case unknown, checking, good, bad(String)
    }

    var body: some View {
        Section("Smart names") {
            Toggle("Name screenshots by what's in them", isOn: $enabled)
                .onChange(of: enabled) { _ in SystemScreenshotWatcher.shared.update() }
            Text(example)
                .font(Theme.Fonts.caption.monospaced())
                .foregroundStyle(Theme.textSecondary)
                .textSelection(.enabled)
            if let report = names.lastReport {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Last capture: \(report.fileName)")
                        .font(Theme.Fonts.caption.monospaced())
                        .textSelection(.enabled)
                    Text(detail(of: report))
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(Theme.textSecondary)
                }
            }
            Group {
                Picker("Names come from", selection: $engine) {
                    ForEach(SmartNameEngine.allCases) { Text($0.label).tag($0.rawValue) }
                }
                if engine == SmartNameEngine.claude.rawValue {
                    claudeSettings
                } else {
                    Label(statusText, systemImage: statusSymbol)
                        .font(Theme.Fonts.caption)
                        .foregroundStyle(status == .ready ? Theme.success : Theme.textSecondary)
                }
                Toggle("Keep the date and time in the name", isOn: $keepDate)
                Toggle("Also name screenshots taken with ⌘⇧3 and ⌘⇧4", isOn: $systemShots)
                    .onChange(of: systemShots) { _ in SystemScreenshotWatcher.shared.update() }
                    .help("Spinform watches the folder macOS saves screenshots to and renames each new one.")
                LabeledContent("Screenshots you already have") {
                    Button("Name Pictures…") { ScreenshotRenamer.chooseAndRename() }
                }
            }
            .disabled(!enabled)
            Text("Spotlight and Finder can find each capture by its name and by the text in it, and so can the search in Capture History.")
                .font(Theme.Fonts.caption)
                .foregroundStyle(Theme.textSecondary)
        }
    }

    private var status: AppleIntelligence.Status { statusOverride ?? AppleIntelligence.status }

    /// "Named by Apple Intelligence in 1.4 s." and, when something didn't work, why.
    private func detail(of report: SmartNames.Report) -> String {
        let time = String(format: "%.1f", report.seconds)
        var text: String
        switch report.engine {
        case "Apple Intelligence": text = "Named by Apple Intelligence in \(time) s."
        case "Claude": text = "Named by Claude in \(time) s."
        case .some: text = "Named from the screen's text and the window's title in \(time) s."
        case nil: text = "Not renamed."
        }
        if let note = report.note { text += " " + note }
        return text
    }

    private var statusText: String {
        switch status {
        case .ready: "Apple Intelligence writes the names, on this Mac."
        case .turnedOff: "Names come from the screen's text and the window's title. For smarter names, turn on Apple Intelligence in System Settings."
        case .downloading: "Apple Intelligence is still getting ready; until then names come from the screen's text and the window's title."
        case .notEligible: "Names come from the screen's text and the window's title (this Mac can't run Apple Intelligence)."
        case .needsNewerMacOS: "Names come from the screen's text and the window's title. On macOS 26 with Apple Intelligence, it writes them."
        case .unavailable: "Names come from the screen's text and the window's title."
        }
    }

    private var statusSymbol: String { status == .ready ? "sparkles" : "text.viewfinder" }

    private var example: String {
        let name = SmartName(title: "Quarterly plan", app: "Notes", keywords: [], text: "", engine: "")
        return "For example: " + SmartNamer.fileBase(name, date: Date(), keepDate: keepDate) + ".png"
    }

    @ViewBuilder private var claudeSettings: some View {
        Picker("Model", selection: $claudeModel) {
            ForEach(ClaudeNamer.models, id: \.id) { Text($0.label).tag($0.id) }
        }
        HStack {
            SecureField("Anthropic API key", text: $keyDraft)
                .textFieldStyle(.roundedBorder)
                .onSubmit(saveKey)
            Button("Save", action: saveKey)
                .disabled(keyDraft.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .onAppear {
            guard !keyLoaded else { return }
            keyLoaded = true
            keyDraft = ClaudeKey.value ?? ""
        }
        switch keyStatus {
        case .unknown:
            EmptyView()
        case .checking:
            Label("Checking the key…", systemImage: "hourglass").font(Theme.Fonts.caption).foregroundStyle(Theme.textSecondary)
        case .good:
            Label("Key works", systemImage: "checkmark.circle.fill").font(Theme.Fonts.caption).foregroundStyle(Theme.success)
        case .bad(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill").font(Theme.Fonts.caption).foregroundStyle(Theme.warning)
        }
        Text("Each screenshot is sent to Anthropic's API to be named, and your Anthropic account pays for it: \(costNote). Don't use this for screens with private information. If Claude can't be reached, the name is made on this Mac. Get a key at platform.claude.com.")
            .font(Theme.Fonts.caption)
            .foregroundStyle(Theme.textSecondary)
    }

    /// A rough price per screenshot (a picture of about 2,000 tokens and a short answer).
    private var costNote: String {
        if claudeModel.contains("haiku") { return "roughly $0.0003 a screenshot with Haiku" }
        if claudeModel.contains("sonnet") { return "roughly half a cent a screenshot with Sonnet" }
        return "roughly 1 to 1.5 cents a screenshot with Opus"
    }

    private func saveKey() {
        let key = keyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        ClaudeKey.save(key)
        guard !key.isEmpty else {
            keyStatus = .unknown
            return
        }
        keyStatus = .checking
        Task { @MainActor in
            if let problem = await ClaudeNamer.check(key: key) {
                keyStatus = .bad(problem)
            } else {
                keyStatus = .good
            }
        }
    }
}
