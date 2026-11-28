// AirBuzz Proof: one screen that makes the Fitbit Air buzz once, to find out whether an iPhone app can share the
// band with Google Health. Copyright 2026 Misek AB. GPL-3.0; see LICENSE and NOTICE.md at the repository root.
import AppIntents
import SwiftUI

@main
struct AirBuzzProofApp: App {
    init() {
        _ = AirBand.shared // creates the Bluetooth manager early, also when Shortcuts starts the app in the background
        // For tests run from the Mac: `devicectl device process launch --environment-variables '{"AB_AUTOBUZZ":"1"}'`.
        if ProcessInfo.processInfo.environment["AB_AUTOBUZZ"] != nil {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                _ = await AirBand.shared.buzz(trigger: "launched from the Mac")
            }
        }
    }

    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

struct ContentView: View {
    @ObservedObject private var band = AirBand.shared
    @ObservedObject private var log = StepLog.shared
    @State private var copied = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                Button {
                    Task { _ = await band.buzz(trigger: "Buzz button") }
                } label: {
                    Text(band.busy ? "Buzzing…" : "Buzz")
                        .font(.title2.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 56)
                }
                .buttonStyle(.borderedProminent)
                .disabled(band.busy)

                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(log.lines.enumerated()), id: \.offset) { index, line in
                                Text(line)
                                    .font(.system(.caption2, design: .monospaced))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .id(index)
                            }
                        }
                        .textSelection(.enabled)
                    }
                    .onAppear { proxy.scrollTo(log.lines.count - 1, anchor: .bottom) }
                    .onChange(of: log.lines.count) { _, count in proxy.scrollTo(count - 1, anchor: .bottom) }
                }
            }
            .padding()
            .navigationTitle("AirBuzz Proof")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Clear", role: .destructive) { log.clear() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(copied ? "Copied" : "Copy log") {
                        UIPasteboard.general.string = log.text
                        copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
                    }
                }
            }
        }
    }
}

/// \"Buzz my Air\", for a Shortcuts automation such as \"When I receive a notification from [App]\".
struct BuzzMyAirIntent: AppIntent {
    static let title: LocalizedStringResource = "Buzz my Air"
    static let description = IntentDescription("Makes your Fitbit Air pulse once.")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let result = await AirBand.shared.buzz(trigger: "Shortcut")
        let text = result.ok
            ? "Buzzed in \(result.firstBuzzMs ?? result.totalMs) ms."
            : "Couldn’t buzz: \(result.message)"
        return .result(dialog: IntentDialog(stringLiteral: text))
    }
}

struct AirBuzzShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: BuzzMyAirIntent(),
                    phrases: ["Buzz my Air with \(.applicationName)"],
                    shortTitle: "Buzz my Air",
                    systemImageName: "waveform")
    }
}
