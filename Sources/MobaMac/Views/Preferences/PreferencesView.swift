import SwiftUI
import AppKit

/// The Settings window (⌘,). A `Settings` scene rather than a sheet, so
/// macOS puts "Settings…" in the app menu and manages the window itself.
struct PreferencesView: View {
    var body: some View {
        TabView {
            GeneralPreferencesView()
                .tabItem { Label("General", systemImage: "gearshape") }
            TerminalPreferencesView()
                .tabItem { Label("Terminal", systemImage: "terminal") }
            LoggingPreferencesView()
                .tabItem { Label("Logging", systemImage: "doc.text") }
            BroadcastPreferencesView()
                .tabItem { Label("Broadcast", systemImage: "dot.radiowaves.left.and.right") }
            AdvancedPreferencesView()
                .tabItem { Label("Advanced", systemImage: "slider.horizontal.3") }
        }
        .frame(width: 540, height: 280)
    }
}

private struct GeneralPreferencesView: View {
    @EnvironmentObject var appearanceSettings: AppearanceSettings
    @EnvironmentObject var updater: UpdaterController
    /// Read once into local state because the dialog's suppression checkbox
    /// can change it behind this view's back; reopening Settings re-reads it.
    @State private var confirmClose = CloseConfirmationSettings.isEnabled

    private var lastCheckedText: String {
        guard let date = updater.lastCheckDate else { return "Not checked yet." }
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return "Last checked \(formatter.string(from: date))."
    }

    var body: some View {
        Form {
            Picker("Appearance", selection: $appearanceSettings.appearance) {
                ForEach(AppAppearance.allCases) { option in
                    Text(option.label).tag(option)
                }
            }
            .pickerStyle(.segmented)
            Text("Applies to the app's own windows. The terminal keeps its own color theme.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Divider()
                .padding(.vertical, 4)

            Toggle("Confirm before closing a connected session", isOn: $confirmClose)
                .onChange(of: confirmClose) { _, newValue in
                    CloseConfirmationSettings.isEnabled = newValue
                }
            Text("Selecting \"Don't ask again\" in the confirmation dialog turns this off. Turn it back on here.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Divider()
                .padding(.vertical, 4)

            Toggle("Automatically check for updates", isOn: Binding(
                get: { updater.automaticallyChecksForUpdates },
                set: { updater.automaticallyChecksForUpdates = $0 }
            ))
            .disabled(!updater.isConfigured)

            HStack {
                Button("Check Now") { updater.checkForUpdates() }
                    .disabled(!updater.canCheckForUpdates)
                if !updater.isConfigured {
                    Text("This build has no update feed configured.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    // Worth showing: a background check that quietly stopped
                    // working looks exactly like no updates being released.
                    Text(lastCheckedText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Text("MobaMac asks before installing, and will not restart while a session is still connected.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
        .padding()
    }
}

private struct TerminalPreferencesView: View {
    @State private var copyOnSelect = TerminalBehaviorSettings.copyOnSelect
    @State private var rightClickPastes = TerminalBehaviorSettings.rightClickPastes
    @State private var pasteLineByLine = TerminalBehaviorSettings.pasteLineByLine
    @State private var scrollbackLines = TerminalBehaviorSettings.scrollbackLines
    @State private var keepPagerOutput = TerminalBehaviorSettings.keepPagerOutput

    var body: some View {
        Form {
            Toggle("Copy on select", isOn: $copyOnSelect)
                .onChange(of: copyOnSelect) { _, newValue in
                    TerminalBehaviorSettings.copyOnSelect = newValue
                }
            Text("Selecting text in the terminal copies it to the clipboard immediately. Clicking without a selection leaves the clipboard unchanged.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Divider()
                .padding(.vertical, 4)

            Toggle("Right-click pastes", isOn: $rightClickPastes)
                .onChange(of: rightClickPastes) { _, newValue in
                    TerminalBehaviorSettings.rightClickPastes = newValue
                }
            Text("Right-clicking in the terminal pastes instead of opening the context menu. Control-click still opens the menu. Pasting several lines asks for confirmation either way.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Divider()
                .padding(.vertical, 4)

            Toggle("Paste several lines one at a time", isOn: $pasteLineByLine)
                .onChange(of: pasteLineByLine) { _, newValue in
                    TerminalBehaviorSettings.pasteLineByLine = newValue
                }
            Text("Each pasted line waits for the device to finish answering the one before, so every command's output stays together. A --More-- prompt stops the paste, and Control-C cancels the rest. The wait uses \"Wait for silence\" under Advanced.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Divider()
                .padding(.vertical, 4)

            LabeledContent("Scrollback") {
                HStack {
                    TextField("", value: $scrollbackLines, format: .number)
                        .frame(width: 80)
                        .onSubmit { saveScrollback() }
                        .onChange(of: scrollbackLines) { _, _ in saveScrollback() }
                    Text("lines")
                        .foregroundStyle(.secondary)
                }
            }
            Text("How much output each terminal keeps to scroll back through, from 1,000 to 200,000 lines. Applies to tabs opened or reconnected after the change. The session log always has everything.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Toggle("Keep pager output in scrollback", isOn: $keepPagerOutput)
                .onChange(of: keepPagerOutput) { _, newValue in
                    TerminalBehaviorSettings.keepPagerOutput = newValue
                }
            Text("Pages shown by less, which PAN-OS and Linux use for long output, stay above the prompt when the pager closes instead of disappearing. Turn this off if you run editors such as vi on remote hosts and want the screen restored when they exit.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
        .padding()
    }
}

/// The commands the broadcast bar asks about before sending.
private struct BroadcastPreferencesView: View {
    @State private var patternsText = BroadcastSettings.confirmPatterns.joined(separator: "\n")

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Confirm before broadcasting")
                .font(.callout)
            Text("A command from the broadcast bar asks first when it contains any of these, one per line. Case and extra spaces are ignored. Abbreviations such as \"wr er\" are not recognized, so add the ones you use.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $patternsText)
                .font(.system(size: 12, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(4)
                .background(Color(nsColor: .textBackgroundColor))
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
                )
                .onChange(of: patternsText) { _, newValue in
                    BroadcastSettings.confirmPatterns = newValue.components(separatedBy: .newlines)
                }
            HStack {
                Spacer()
                Button("Restore Defaults") {
                    patternsText = BroadcastSettings.defaultPatterns.joined(separator: "\n")
                }
            }
        }
        .padding()
    }
}

extension TerminalPreferencesView {
    fileprivate func saveScrollback() {
        TerminalBehaviorSettings.scrollbackLines = scrollbackLines
    }
}

private struct AdvancedPreferencesView: View {
    @State private var quietMilliseconds = StartupCommandSettings.quietMilliseconds
    @State private var lineDelayMilliseconds = StartupCommandSettings.lineDelayMilliseconds

    var body: some View {
        Form {
            Text("Startup command timing")
                .font(.callout)
            Text("A device accepts the connection before its shell is reading input, so startup commands wait for it to stop sending first. Pasted lines use the same wait between lines. Increase these for slow devices or consoles that print a long banner.")
                .font(.caption)
                .foregroundStyle(.secondary)

            LabeledContent("Wait for silence") {
                HStack {
                    TextField("", value: $quietMilliseconds, format: .number)
                        .frame(width: 70)
                        .onChange(of: quietMilliseconds) { _, newValue in
                            StartupCommandSettings.quietMilliseconds = newValue
                        }
                    Text("ms")
                        .foregroundStyle(.secondary)
                }
            }

            LabeledContent("Delay between commands") {
                HStack {
                    TextField("", value: $lineDelayMilliseconds, format: .number)
                        .frame(width: 70)
                        .onChange(of: lineDelayMilliseconds) { _, newValue in
                            StartupCommandSettings.lineDelayMilliseconds = newValue
                        }
                    Text("ms")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .padding()
    }
}

private struct LoggingPreferencesView: View {
    /// Mirrors what is in UserDefaults so the fields redraw after a change.
    /// The settings themselves are the source of truth; these are just the
    /// view's copy.
    @State private var directoryPath = LogSettings.activeDirectory.path
    @State private var keepRawLogs = LogSettings.keepRawLogs
    @State private var retentionDays = LogRetentionManager.retentionDays

    private static let retentionChoices = [0, 7, 30, 90, 365]

    var body: some View {
        Form {
            VStack(alignment: .leading, spacing: 6) {
                Text("Session log folder")
                    .font(.callout)
                Text(directoryPath)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                HStack {
                    Button("Choose…", action: chooseFolder)
                    Button("Reveal in Finder", action: revealFolder)
                    Button("Reset to Default", action: resetFolder)
                        .disabled(LogSettings.configuredDirectory == nil)
                }
                Text("Applies to new sessions.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Divider()
                .padding(.vertical, 4)

            Toggle("Keep raw session logs (with color codes)", isOn: $keepRawLogs)
                .onChange(of: keepRawLogs) { _, newValue in
                    LogSettings.keepRawLogs = newValue
                }
            Text("Writes a .raw file beside each .log. Useful when you need to see what the device actually sent.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Picker("Delete logs older than", selection: $retentionDays) {
                ForEach(Self.retentionChoices, id: \.self) { days in
                    Text(days == 0 ? "Never" : "\(days) days").tag(days)
                }
            }
            .onChange(of: retentionDays) { _, newValue in
                LogRetentionManager.retentionDays = newValue
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = "Choose where MobaMac writes session logs."
        panel.directoryURL = LogSettings.activeDirectory
        guard panel.runModal() == .OK, let url = panel.url else { return }
        LogSettings.setDirectory(url)
        directoryPath = url.path
    }

    private func revealFolder() {
        let url = LogSettings.activeDirectory
        // A folder that has never been written to doesn't exist yet, and
        // Finder just beeps at a path that isn't there.
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func resetFolder() {
        LogSettings.resetDirectoryToDefault()
        directoryPath = LogSettings.defaultDirectory.path
    }
}
