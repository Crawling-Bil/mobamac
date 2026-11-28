import Foundation
import SwiftUI
import SwiftTerm
import AppKit
import NIO
import NIOSSH
import Citadel

enum OpenSessionKind {
    case ssh(SSHConnectionSession)
    /// Automatic fallback used when a device only speaks SSH-1 (Citadel/
    /// swift-nio-ssh refuse the handshake with `.unsupportedVersion`) --
    /// see `SessionManager.openSSH` and `SSH1ConnectionSession`.
    case ssh1(SSH1ConnectionSession)
    case telnet(TelnetConnectionSession)
    case serial(SerialConnectionSession)
    case local // handled directly by LocalProcessTerminalView, no ConnectionSession needed
}

/// A connection failure or security warning surfaced in place of the
/// terminal for that tab — e.g. a rejected host key, a bad private key, a
/// serial port that couldn't be opened, or any other error a
/// ConnectionSession's `start()` threw. Previously these were swallowed
/// (`try? await ssh.start()`), which is exactly how a bad host or a
/// host-key mismatch turned into a tab that just sat there blank forever
/// with no explanation.
struct SSHConnectionIssue {
    let message: String
    let isHostKeyMismatch: Bool
    /// True when this tab connected successfully at some point and then
    /// dropped (network blip, device reboot, idle timeout despite
    /// keepalive) rather than never having connected at all. Drives whether
    /// the "Reconnect" button (UI spec §9.2) is offered: a session that was
    /// fine and dropped gets "Reconnect", while a failure that never
    /// connected at all gets "Try Again" instead: some of those are
    /// permanent (bad host, wrong credentials) but plenty are not (the
    /// device was out of SSH sessions, a handshake timed out), and making
    /// someone close the tab and walk back through the sidebar to retry
    /// one of those is worse than offering a button that sometimes fails
    /// again. A host-key mismatch keeps its own distinct recovery path.
    let isDisconnection: Bool
    /// The session ended normally: the user typed exit/logout, or the device
    /// closed the channel without an error. Offers a manual Reconnect and is
    /// never auto-reconnected: reconnecting straight back into a session the
    /// user just logged out of would be surprising at best.
    var isSessionEnded: Bool = false
    /// MobaMac has no usable password for this password-auth session (never
    /// saved, or the device just rejected it). The tab asks for one instead
    /// of connecting with an empty password.
    var needsPassword: Bool = false
}

/// One open tab: pairs a profile with its live connection (if any) and its logger.
final class OpenSession: ObservableObject, Identifiable {
    let id = UUID()
    let profile: SessionProfile
    /// Mutable (not `let`) so reconnect (UI spec §9.2) can swap in a brand
    /// new `ConnectionSession` for the same tab instead of opening a second
    /// one — `SessionTabView`'s `switch session.kind` re-renders the right
    /// host view automatically the moment this changes, and the terminal
    /// visuals never need touching directly.
    @Published var kind: OpenSessionKind
    /// Mutable so each reconnect attempt gets its own fresh, timestamped log
    /// file rather than appending a new connection's output to the previous
    /// attempt's log — safe to swap because host views always read
    /// `openSession.logger` dynamically per write, never a captured local.
    @Published var logger: SessionLogger
    @Published var title: String
    @Published var connectionIssue: SSHConnectionIssue?
    /// 0 while idle; set while an auto-reconnect loop (UI spec §9.2) is
    /// actively retrying, so the UI can show "Reconnecting… N/20".
    @Published var reconnectAttempt: Int = 0
    /// Per-session, default-off syntax-highlighting toggle (UI spec §6). Off
    /// by default because highlighting requires buffering a full line before
    /// anything reaches the screen — including the user's own typed-character
    /// echo — which is a real latency cost most sessions shouldn't pay.
    @Published var highlightingEnabled: Bool = false
    /// Backs `highlightingEnabled` when it's on — buffers raw bytes into
    /// complete lines before they're colorized and fed to the terminal view.
    /// Lives here (not as a local in the host view) so it survives across
    /// however many `onOutput` callbacks fire for this session's lifetime.
    let lineBuffer = LineBuffer()
    /// Set by whichever host view (SSHTerminalHostView / RawTerminalHostView /
    /// LocalTerminalHostView) actually creates the SwiftTerm.TerminalView for
    /// this tab, so snippets can reach it. `TerminalView.send(txt:)`
    /// is the same public entry point a real keystroke goes through, so
    /// firing a snippet works uniformly across every session kind. Weak
    /// because the view owns its lifecycle, not this object.
    weak var terminalView: TerminalView?
    /// Backs the toolbar's live theme picker (UI spec follow-up: pick a
    /// theme for the active tab without going through Edit Session). Separate
    /// from `profile.themeID`, which is immutable on this object and only
    /// describes what a fresh tab starts from; changing this re-colors the
    /// already-running TerminalView immediately (SessionTabView's `onChange`
    /// does the actual `apply(theme:)` call) and ContentView persists it back
    /// to the saved profile so the next tab opened from it starts the same way.
    @Published var themeID: String

    /// The secret this tab was opened with, when the caller supplied one
    /// directly (Quick Connect's password field, or a saved profile's
    /// Keychain entry read at open time). Reconnect and Try Again reuse it,
    /// so a tab can always retry with the credentials it just used, even
    /// when they were never written to the Keychain. Memory only, gone
    /// when the tab closes.
    var sessionSecret: String?
    /// Whether a password that authenticates successfully in this tab may be
    /// saved to the Keychain. Off for Quick Connect and for a password typed
    /// into the tab's prompt unless the user ticked "Save password".
    var savesSecretOnConnect = true
    /// When this tab's current connection came up. The status bar shows how
    /// long the session has been open from this. Set on every successful
    /// connect and reconnect; left as-is on failure, where the status bar
    /// shows the failure instead because `connectionIssue` is set.
    @Published var connectedAt: Date?
    /// Runs this tab's startup commands after each successful connect. Held
    /// here so the terminal host views can feed it output and so a reconnect
    /// can replace it rather than leaving two running at once.
    var startupRunner: StartupCommandRunner?
    /// This tab's input queue and paste pacer, set by the host view for the
    /// connection it is showing, so a reconnect gets fresh ones. Broadcast
    /// reaches other tabs through these too, keeping their input in order.
    var input: OrderedInput?
    var pastePacer: PastePacer?
    /// Keeps pager output in the scrollback. See AlternateScreenFilter.
    let screenFilter = AlternateScreenFilter()

    init(profile: SessionProfile, kind: OpenSessionKind, logger: SessionLogger) {
        self.profile = profile
        self.kind = kind
        self.logger = logger
        self.title = profile.name
        self.themeID = profile.themeID ?? TerminalTheme.appDefault.id
    }
}

/// Single source of truth for which tabs are open and which one is active.
/// ProfileStore holds what CAN be opened; this holds what IS currently open.
///
/// Deliberately not wiring `onOutput` here — the terminal host views
/// (SSHTerminalHostView / RawTerminalHostView / LocalTerminalHostView) own
/// that, since feeding bytes into a SwiftTerm.TerminalView has to happen on
/// the main thread right where the view lives.
final class SessionManager: ObservableObject {
    /// Per-profile connection state, shown as a status dot in the sidebar —
    /// including for profiles that aren't in an open tab at all (those just
    /// read as `.idle`, the default for anything not in this dictionary).
    enum ConnectionState {
        case idle       // saved, not connected — gray outline dot
        case connecting // yellow dot
        case connected  // green dot
        case failed     // red dot
    }

    @Published var openSessions: [OpenSession] = []
    @Published var activeSessionID: OpenSession.ID?
    @Published private var connectionStates: [UUID: ConnectionState] = [:]

    /// Set once from MobaMacApp/ContentView so `openSSH` (and friends) can
    /// update `lastConnectedAt` on the underlying saved profile when a
    /// connection succeeds. Weak since ProfileStore, not this, owns that
    /// object's lifetime.
    weak var profileStore: ProfileStore?

    /// Set once from ContentView, same as `profileStore` — lets `openSSH`
    /// and reconnect resolve a profile's `credentialSetID` (UI spec §9.4)
    /// into an actual username/secret at connect time. Weak for the same
    /// reason: CredentialSetStore, not this, owns that object's lifetime.
    weak var credentialSetStore: CredentialSetStore?

    /// The set of open SSH tabs that currently share keystrokes with each
    /// other, sometimes called multi-exec. Replaces
    /// the old all-or-nothing `broadcastEnabled: Bool` — see the UI spec's
    /// broadcast-scoping section. Empty means broadcast is effectively off;
    /// a tab not in this set behaves normally even while other tabs are
    /// broadcasting to each other.
    @Published var broadcastTargetIDs: Set<OpenSession.ID> = []

    /// Commands sent from the broadcast bar, oldest first, for its Up and
    /// Down keys. Memory only, on purpose: it is a convenience for repeating
    /// the last few commands, not a record, and the session logs are the
    /// record.
    private(set) var broadcastInputHistory: [String] = []
    static let broadcastInputHistoryLimit = 50

    /// A short message for the status bar that clears itself, for things
    /// worth saying but not worth a dialog.
    @Published private(set) var statusNotice: String?
    private var statusNoticeClear: DispatchWorkItem?

    /// Toggled by the ⌘, menu-bar shortcut wired in MobaMacApp (same
    /// "menu key equivalents beat the first responder" trick already used
    /// for snippet shortcuts), lives here rather than as local ContentView
    /// state so a global keystroke can reach it without a screen tap first.
    @Published var showingCommandPalette: Bool = false

    /// One in-flight reconnect (manual retry or auto-reconnect loop) per
    /// tab, keyed by `OpenSession.id`. Tracked here rather than on
    /// `OpenSession` itself so closing a tab can cancel its loop with no
    /// extra bookkeeping on the session object. A manual reconnect cancels
    /// whatever's already running for that tab before starting its own, so
    /// there's never more than one attempt racing another for the same tab.
    private var reconnectTasks: [OpenSession.ID: Task<Void, Never>] = [:]

    /// Read by ContentView's "Reconnecting… x/y" label too, so the
    /// number a user sees always matches the number actually used.
    static let maxAutoReconnectAttempts = 20
    private static let autoReconnectDelaySeconds: UInt64 = 15

    var activeSession: OpenSession? {
        openSessions.first { $0.id == activeSessionID }
    }

    private static func isSSHKind(_ kind: OpenSessionKind) -> Bool {
        switch kind {
        case .ssh, .ssh1:
            return true
        case .telnet, .serial, .local:
            return false
        }
    }

    var openSSHSessionCount: Int {
        openSessions.filter { Self.isSSHKind($0.kind) }.count
    }

    var openSSHSessions: [OpenSession] {
        openSessions.filter { Self.isSSHKind($0.kind) }
    }

    func connectionState(for profileID: UUID) -> ConnectionState {
        connectionStates[profileID] ?? .idle
    }

    /// Sends the same bytes to every open SSH session that's currently opted
    /// into broadcast. Includes the session that originated the keystroke —
    /// it already rendered locally in that session's own TerminalView, this
    /// just replicates the same input to the others that are in scope.
    ///
    /// `only` narrows the targets further, which is how the broadcast bar
    /// leaves out targets that have disconnected. It can only narrow: a
    /// session outside `broadcastTargetIDs` is never sent to.
    func broadcast(_ data: Data, from senderID: OpenSession.ID?, only: Set<OpenSession.ID>? = nil) {
        for session in openSessions {
            guard broadcastTargetIDs.contains(session.id) else { continue }
            if let only, !only.contains(session.id) { continue }
            if let input = session.input, Self.isSSHKind(session.kind) {
                input.enqueue(data)
                continue
            }
            switch session.kind {
            case .ssh(let ssh):
                Task { await ssh.send(data) }
            case .ssh1(let ssh1):
                Task { await ssh1.send(data) }
            default:
                continue
            }
        }
    }

    // MARK: - Broadcast bar

    /// Whether a broadcast target can take a command right now. Both checks,
    /// because the dot state is kept per saved session and two tabs opened
    /// from the same one share it; the tab's own issue is what says this
    /// particular channel is gone.
    func isReadyForBroadcast(_ session: OpenSession) -> Bool {
        guard session.connectionIssue == nil,
              connectionState(for: session.profile.id) == .connected else { return false }
        switch session.kind {
        case .ssh, .ssh1: return true
        case .telnet, .serial, .local: return false
        }
    }

    /// Sends one command from the broadcast bar to every connected target.
    /// Returns whether it was sent, so the bar keeps the text when it was not.
    ///
    /// The order of the checks matters. Disconnected targets are dropped
    /// first so both confirmations can name the number of sessions the
    /// command will actually reach. The dangerous-command check comes before
    /// the multi-line one because it is the one that names the command.
    ///
    /// The bytes go through `broadcast`, the same call a keystroke in a
    /// broadcast tab uses, as "\r", which is what Return sends when typed.
    /// Each device therefore echoes the command exactly as if it had been
    /// typed there, and that echo is what lands in each session's log, so a
    /// command from the bar leaves the same trace as a typed one. Nothing is
    /// written into the logs by MobaMac itself, which would make them record
    /// the app rather than the devices.
    @discardableResult
    func sendFromBroadcastInput(_ command: String) -> Bool {
        let targets = openSessions.filter { broadcastTargetIDs.contains($0.id) }
        let ready = targets.filter { isReadyForBroadcast($0) }
        let skipped = targets.count - ready.count

        guard !ready.isEmpty else {
            showStatusNotice(
                targets.count == 1
                    ? "Not sent. The broadcast target is disconnected."
                    : "Not sent. All \(targets.count) broadcast targets are disconnected."
            )
            return false
        }

        let count = ready.count
        let sessionsText = count == 1 ? "1 session" : "\(count) sessions"

        if BroadcastSettings.matchingPattern(in: command) != nil {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Send to \(sessionsText)?"
            alert.informativeText = "\"\(command)\" will run on \(sessionsText)."
            // Cancel first, so it is the default and Return does not send.
            alert.addButton(withTitle: "Cancel")
            let send = alert.addButton(withTitle: "Send")
            send.hasDestructiveAction = true
            send.keyEquivalent = ""
            guard alert.runModal() == .alertSecondButtonReturn else { return false }
        }

        let normalized = command
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\n", with: "\r")
        let payload = Data((normalized + "\r").utf8)
        guard MultiLinePasteGuard.shouldSend(payload, sessionCount: count) else { return false }

        if TerminalBehaviorSettings.pasteLineByLine, let paste = PastePacer.lines(from: payload) {
            startPacedPaste(paste, on: ready)
        } else {
            broadcast(payload, from: nil, only: Set(ready.map(\.id)))
        }

        if !command.isEmpty, broadcastInputHistory.last != command {
            broadcastInputHistory.append(command)
            if broadcastInputHistory.count > Self.broadcastInputHistoryLimit {
                broadcastInputHistory.removeFirst(broadcastInputHistory.count - Self.broadcastInputHistoryLimit)
            }
        }

        if skipped > 0 {
            showStatusNotice(
                skipped == 1
                    ? "Skipped 1 disconnected session."
                    : "Skipped \(skipped) disconnected sessions."
            )
        }
        return true
    }

    // MARK: - Pasting

    /// The tabs a paste typed into `senderID` should reach: every SSH
    /// broadcast target when that tab is one, otherwise just that tab.
    private func pasteTargets(from senderID: OpenSession.ID) -> [OpenSession] {
        if broadcastTargetIDs.contains(senderID) {
            return openSessions.filter { broadcastTargetIDs.contains($0.id) && Self.isSSHKind($0.kind) }
        }
        return openSessions.filter { $0.id == senderID }
    }

    /// Sends a multi-line paste line by line when that setting is on.
    /// Returns false when `payload` is not something to pace, so the caller
    /// sends it as it is.
    func pasteLineByLine(_ payload: Data, from senderID: OpenSession.ID) -> Bool {
        guard TerminalBehaviorSettings.pasteLineByLine, let paste = PastePacer.lines(from: payload) else {
            return false
        }
        startPacedPaste(paste, on: pasteTargets(from: senderID))
        return true
    }

    func startPacedPaste(_ paste: PastePacer.Lines, on sessions: [OpenSession]) {
        for session in sessions {
            let title = session.title
            session.pastePacer?.start(paste) { [weak self] sent, total in
                let what = sent == 0
                    ? "Paste not sent to \(title): the device is in a pager, where pasted text would be read as keystrokes. Quit it (q), then paste again."
                    : "Paste stopped after line \(sent) of \(total) in \(title): the device started paging."
                self?.showStatusNotice(
                    what + " Turn paging off to avoid this: \"terminal length 0\" on Cisco, \"set cli pager off\" on PAN-OS.",
                    seconds: 12
                )
            }
        }
    }

    /// Control-C stops a paste in progress, in the same tabs it was sent to.
    func cancelPastes(from senderID: OpenSession.ID) {
        for session in pasteTargets(from: senderID) {
            session.pastePacer?.cancel()
        }
    }

    func showStatusNotice(_ text: String, seconds: Double = 4) {
        statusNoticeClear?.cancel()
        statusNotice = text
        let clear = DispatchWorkItem { [weak self] in self?.statusNotice = nil }
        statusNoticeClear = clear
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: clear)
    }

    func closeActive() {
        guard let active = activeSession else { return }
        close(active)
    }

    /// A Duplicate asked for from the File menu.
    ///
    /// The menu lives in the App and ContentView owns the sheet, with no
    /// route between them, so the request is parked here and ContentView
    /// picks it up. The id makes two requests for the same profile compare
    /// as different, which is what makes `onChange` fire the second time.
    struct DuplicateRequest: Equatable {
        let id = UUID()
        let profile: SessionProfile

        static func == (lhs: DuplicateRequest, rhs: DuplicateRequest) -> Bool {
            lhs.id == rhs.id
        }
    }

    @Published var duplicateRequest: DuplicateRequest?

    /// Cmd-D duplicates the session the active tab was opened from.
    ///
    /// Not "the selected session in the sidebar", because the sidebar has no
    /// selection: its rows are buttons that connect when clicked, so there
    /// is nothing highlighted to act on. The context menu covers duplicating
    /// something that isn't open.
    func requestDuplicateOfActiveSession() {
        guard let profile = activeSession?.profile else { return }
        duplicateRequest = DuplicateRequest(profile: profile)
    }

    // MARK: - Panes

    enum PaneLayout: String, CaseIterable, Identifiable {
        case single
        case splitHorizontally
        case splitVertically
        case grid

        var id: String { rawValue }

        var label: String {
            switch self {
            case .single: return "Single"
            case .splitHorizontally: return "Split Horizontally"
            case .splitVertically: return "Split Vertically"
            case .grid: return "Grid 2x2"
            }
        }

        var paneCount: Int {
            switch self {
            case .single: return 1
            case .splitHorizontally, .splitVertically: return 2
            case .grid: return 4
            }
        }
    }

    enum PaneDirection { case left, right, up, down }

    @Published var paneLayout: PaneLayout = .single {
        didSet { reconcilePanes() }
    }
    /// Which session each pane slot shows. Always four entries; only the
    /// first `paneLayout.paneCount` are used.
    @Published var paneSessionIDs: [OpenSession.ID?] = [nil, nil, nil, nil]
    @Published var focusedPaneIndex = 0
    /// Where the dividers sit, as a fraction of the area.
    @Published var splitFractionX: CGFloat = 0.5
    @Published var splitFractionY: CGFloat = 0.5

    /// The session the window's chrome describes: the status bar's host and
    /// log file, the SFTP, Highlight and Theme controls, the find bar and
    /// the button bar.
    ///
    /// In a split, that is the focused pane and not the active tab. Getting
    /// this wrong is the dangerous part of the feature: someone reading
    /// "core-sw01" in the status bar while typing into the distribution
    /// switch is how a command lands on the wrong device.
    var focusedSession: OpenSession? {
        guard paneLayout != .single else { return activeSession }
        guard paneSessionIDs.indices.contains(focusedPaneIndex),
              let id = paneSessionIDs[focusedPaneIndex],
              let session = openSessions.first(where: { $0.id == id })
        else { return activeSession }
        return session
    }

    /// Which pane shows this session, if any. In Single layout the active
    /// tab counts as pane 0 so the rest of the code needs no special case.
    func paneIndex(of id: OpenSession.ID) -> Int? {
        guard paneLayout != .single else { return id == activeSessionID ? 0 : nil }
        return paneSessionIDs.prefix(paneLayout.paneCount).firstIndex(of: id)
    }

    /// Points a pane at a session.
    ///
    /// A session shows in at most one pane, so picking one that is already
    /// on screen swaps the two rather than blanking the other pane. That
    /// limit is real rather than arbitrary: a session owns one terminal
    /// view, and two views for one output stream would leave one of them
    /// dark.
    func assignSession(_ id: OpenSession.ID?, toPane index: Int) {
        guard paneSessionIDs.indices.contains(index) else { return }
        if let id, let other = paneSessionIDs.firstIndex(of: id), other != index {
            paneSessionIDs[other] = paneSessionIDs[index]
        }
        paneSessionIDs[index] = id
        focusPane(index)
    }

    func focusPane(_ index: Int) {
        guard index >= 0, index < paneLayout.paneCount else { return }
        focusedPaneIndex = index
        guard let id = paneSessionIDs[index],
              let session = openSessions.first(where: { $0.id == id }) else { return }
        focusTerminal(of: session)
    }

    func movePaneFocus(_ direction: PaneDirection) {
        let current = focusedPaneIndex
        let target: Int
        switch (paneLayout, direction) {
        case (.splitHorizontally, .left), (.splitVertically, .up):
            target = 0
        case (.splitHorizontally, .right), (.splitVertically, .down):
            target = 1
        case (.grid, .left):
            target = current % 2 == 1 ? current - 1 : current
        case (.grid, .right):
            target = current % 2 == 0 ? current + 1 : current
        case (.grid, .up):
            target = current >= 2 ? current - 2 : current
        case (.grid, .down):
            target = current < 2 ? current + 2 : current
        default:
            return
        }
        focusPane(target)
    }

    /// Keeps the panes honest: a pane must never point at a tab that has
    /// been closed, and a fresh split should not open onto blank rectangles.
    func reconcilePanes() {
        for index in paneSessionIDs.indices {
            if let id = paneSessionIDs[index], !openSessions.contains(where: { $0.id == id }) {
                paneSessionIDs[index] = nil
            }
        }
        if focusedPaneIndex >= paneLayout.paneCount { focusedPaneIndex = 0 }
        guard paneLayout != .single else { return }

        var used = Set(paneSessionIDs.compactMap { $0 })
        for index in 0..<paneLayout.paneCount where paneSessionIDs[index] == nil {
            let preferred = index == 0 ? activeSession : nil
            let candidate = (preferred.map { used.contains($0.id) ? nil : $0 } ?? nil)
                ?? openSessions.first { !used.contains($0.id) }
            guard let candidate else { break }
            paneSessionIDs[index] = candidate.id
            used.insert(candidate.id)
        }
    }

    // MARK: - Terminal search

    /// The result of a search, as the find bar shows it: "3 of 47".
    struct FindSummary: Equatable {
        var index = 0
        var total = 0
    }

    /// Whether the find bar is open. Lives here rather than in ContentView
    /// because the Edit menu's Find command has no other way to reach it.
    @Published var showFindBar = false

    /// Wraps SwiftTerm's own search so the find bar never has to import it.
    ///
    /// That is not tidiness: SwiftTerm exports a `Color` type of its own,
    /// and importing it into a SwiftUI view makes every `Color` in that file
    /// ambiguous. This file already imports SwiftTerm, so the search types
    /// stay here and the view sees plain Bools and Ints.
    @discardableResult
    func findInTerminal(
        _ term: String,
        session: OpenSession,
        caseSensitive: Bool,
        regex: Bool,
        forward: Bool
    ) -> FindSummary {
        guard let view = session.terminalView, !term.isEmpty else { return FindSummary() }
        let options = SearchOptions(caseSensitive: caseSensitive, regex: regex, wholeWord: false)
        if forward {
            view.findNext(term, options: options)
        } else {
            view.findPrevious(term, options: options)
        }
        let summary = view.searchMatchSummary(term, options: options)
        return FindSummary(index: summary.index, total: summary.total)
    }

    func clearTerminalSearch(in session: OpenSession) {
        session.terminalView?.clearSearch()
    }

    // MARK: - Button bar

    private static let showButtonBarKey = "MobaMac.showButtonBar"

    /// Off until someone turns it on: a row of buttons nobody has configured
    /// yet would just be empty space above every terminal.
    @Published var showButtonBar: Bool = UserDefaults.standard.bool(forKey: SessionManager.showButtonBarKey) {
        didSet { UserDefaults.standard.set(showButtonBar, forKey: Self.showButtonBarKey) }
    }

    // MARK: - Tab navigation

    /// Jump straight to a tab by position, 0-based. Out of range does
    /// nothing, so Cmd-3 with two tabs open is simply ignored rather than
    /// landing somewhere arbitrary.
    func selectTab(at index: Int) {
        guard openSessions.indices.contains(index) else { return }
        activeSessionID = openSessions[index].id
    }

    /// Cmd-9 is the last tab, not the ninth. Safari and Chrome both do this,
    /// and it is far more useful: "the one I opened most recently" is a
    /// thing people want, "the ninth" almost never is.
    func selectLastTab() {
        activeSessionID = openSessions.last?.id
    }

    func selectNextTab() { stepTab(by: 1) }

    func selectPreviousTab() { stepTab(by: -1) }

    /// Wraps at both ends. The modulo is written twice because Swift's %
    /// keeps the sign of the left operand, so -1 % 3 is -1, not 2.
    private func stepTab(by offset: Int) {
        guard openSessions.count > 1 else { return }
        guard let current = openSessions.firstIndex(where: { $0.id == activeSessionID }) else {
            activeSessionID = openSessions.first?.id
            return
        }
        let count = openSessions.count
        activeSessionID = openSessions[((current + offset) % count + count) % count].id
    }

    /// The single door every close goes through: the tab bar's x, a
    /// middle-click on a tab, Cmd-W, the toolbar's Close Tab, and the Close
    /// Tab button on a failed session's screen. Putting the decision here
    /// rather than at each button is the only way five entry points stay in
    /// agreement about when to ask.
    func requestClose(_ session: OpenSession) {
        guard needsCloseConfirmation(session) else {
            close(session)
            return
        }
        guard CloseConfirmation.confirmCloseTab(
            sessionName: session.title,
            host: closeConfirmationHost(for: session)
        ) else { return }
        close(session)
    }

    func requestCloseActive() {
        guard let active = activeSession else { return }
        requestClose(active)
    }

    /// A tab worth asking about: one where closing actually costs something.
    ///
    /// A tab that already failed or ended has nothing left to disconnect, a
    /// local terminal disconnects from nothing, and a tab the user is
    /// closing deliberately shouldn't collect a dialog for free.
    private func needsCloseConfirmation(_ session: OpenSession) -> Bool {
        CloseConfirmationSettings.isEnabled && isLive(session)
    }

    /// Connected or still connecting, with no failure showing. Also what the
    /// quit prompt counts.
    private func isLive(_ session: OpenSession) -> Bool {
        if case .local = session.kind { return false }
        guard session.connectionIssue == nil else { return false }
        switch connectionState(for: session.profile.id) {
        case .connected, .connecting:
            return true
        case .idle, .failed:
            return false
        }
    }

    /// How many open tabs would lose a live connection if the app quit now.
    var liveSessionCount: Int {
        openSessions.filter { isLive($0) }.count
    }

    private func closeConfirmationHost(for session: OpenSession) -> String {
        let profile = session.profile
        if profile.kind == .serial {
            let path = profile.serialPortPath ?? ""
            return path.isEmpty ? "a serial port" : (path as NSString).lastPathComponent
        }
        return profile.host.isEmpty ? "its device" : profile.host
    }

    /// Sends a snippet to the active tab, whatever kind it is: SSH,
    /// Telnet, Serial or Local all end up feeding the same
    /// `TerminalView.send(txt:)` entry point a real keystroke would use, so
    /// there's no session-kind-specific plumbing needed here.
    func sendToActive(_ text: String) {
        guard let view = focusedSession?.terminalView else { return }
        view.send(txt: text)
    }

    /// UI spec: font-size defaults / ⌘+⌘-⌘0 zoom (MobaMacApp's "View" menu).
    /// Pushes `size` — the new persisted "normal" point size — live to
    /// every open tab's terminal at once, respecting whichever tab happens
    /// to already be in native full screen: every tab shares one window, so
    /// full screen is an all-or-nothing state for this app, not a per-tab
    /// one, and a tab currently in full screen should keep looking bumped
    /// up by `TerminalFontSettings.fullScreenBump` rather than snapping back
    /// to the windowed size mid-zoom.
    func applyTerminalFontSize(_ size: CGFloat) {
        for session in openSessions {
            guard let view = session.terminalView else { continue }
            let isFullScreen = view.window?.styleMask.contains(.fullScreen) ?? false
            view.applyMobaMacTerminalFont(size: isFullScreen ? size + TerminalFontSettings.fullScreenBump : size)
        }
    }

    /// If `profile.credentialSetID` points at a saved credential set (UI
    /// spec §9.4), returns a copy of `profile` with its username/auth
    /// method/key path overridden from that set, plus that set's own
    /// Keychain secret — so the rest of the connect path (and reconnect,
    /// which calls this too) never needs to know credential sets exist.
    /// Falls back to `profile`/`fallbackSecret` untouched when there's no
    /// credential set referenced, or it's since been deleted.
    private func resolvedSSHCredentials(for profile: SessionProfile, fallbackSecret: String?) -> (profile: SessionProfile, secret: String?) {
        guard let credentialSetID = profile.credentialSetID,
              let set = credentialSetStore?.credentialSet(id: credentialSetID) else {
            return (profile, fallbackSecret)
        }
        var resolved = profile
        resolved.username = set.username
        resolved.authMethod = set.authMethod
        resolved.privateKeyPath = set.privateKeyPath
        // The set's own secret wins. If it has none (never saved, or lost
        // from the Keychain), fall back to whatever the caller has, which
        // is how a password typed into the tab's prompt reaches the login.
        return (resolved, credentialSetStore?.secret(for: set) ?? fallbackSecret)
    }

    func openSSH(profile: SessionProfile, secret: String?, saveSecret: Bool = true) {
        let logger = SessionLogger(profileName: profile.name)
        let (resolvedProfile, resolvedSecret) = resolvedSSHCredentials(for: profile, fallbackSecret: secret)
        let ssh = SSHConnectionSession(profile: resolvedProfile, secret: resolvedSecret)
        // The tab itself still carries the ORIGINAL profile — the one with
        // `credentialSetID` set and its own (possibly blank) username/auth
        // fields — so editing this session later, or looking at it in the
        // sidebar, reflects what's actually saved rather than a resolved
        // snapshot from whichever credential set happened to apply at
        // connect time.
        let opened = OpenSession(profile: profile, kind: .ssh(ssh), logger: logger)
        opened.sessionSecret = secret
        opened.savesSecretOnConnect = saveSecret

        ssh.onClose = { [weak self, weak opened] error in
            guard let self, let opened else { return }
            Task { @MainActor in
                self.handleUnexpectedClose(opened, error: error)
            }
        }

        openSessions.append(opened)
        activeSessionID = opened.id

        // Nothing to log in with: ask, rather than send an empty password
        // the device will reject (what opening a Quick Connect entry from
        // Recent used to do when its password wasn't saved).
        if resolvedProfile.authMethod == .password, (resolvedSecret ?? "").isEmpty {
            opened.connectionIssue = Self.passwordPrompt(for: resolvedProfile, rejected: false)
            connectionStates[profile.id] = .idle
            return
        }

        connectionStates[profile.id] = .connecting

        Task { @MainActor in
            do {
                try await ssh.start()
                opened.connectedAt = Date()
                self.startStartupCommands(for: opened, profile: profile)
                self.markConnected(profile, provenSecret: opened.savesSecretOnConnect ? secret : nil)
            } catch {
                if Self.isAuthenticationRejected(error), resolvedProfile.authMethod == .password, profile.credentialSetID == nil {
                    opened.sessionSecret = nil
                    opened.connectionIssue = Self.passwordPrompt(for: resolvedProfile, rejected: true)
                    self.connectionStates[profile.id] = .failed
                } else if Self.isSSH1OnlyError(error) {
                    self.fallBackToSSH1(opened, originalProfile: profile, resolvedProfile: resolvedProfile, secret: resolvedSecret)
                } else {
                    opened.connectionIssue = Self.issue(from: error)
                    self.connectionStates[profile.id] = .failed
                }
            }
        }
    }

    /// Called from the tab's password prompt: remembers the password for
    /// this tab (and, if asked, lets a successful login save it), then
    /// connects through the normal reconnect path.
    func submitPassword(_ password: String, for session: OpenSession, save: Bool) {
        session.sessionSecret = password
        session.savesSecretOnConnect = save
        reconnect(session)
    }

    private static func passwordPrompt(for profile: SessionProfile, rejected: Bool) -> SSHConnectionIssue {
        let who = profile.username.isEmpty ? profile.host : "\(profile.username)@\(profile.host)"
        let message = rejected
            ? "The device rejected the password for \(who). Enter it again."
            : "Enter the password for \(who). MobaMac doesn't have one saved for this session."
        return SSHConnectionIssue(message: message, isHostKeyMismatch: false, isDisconnection: false, needsPassword: true)
    }

    private static func isAuthenticationRejected(_ error: Error) -> Bool {
        if case SSHClientError.allAuthenticationOptionsFailed = error { return true }
        if case SSH1ConnectionSession.SSH1Error.authenticationFailed = error { return true }
        return false
    }

    /// True when Citadel/swift-nio-ssh rejected the handshake specifically
    /// because the device only offers SSH-1, the one case where retrying
    /// with `SSH1ConnectionSession` instead of just surfacing the error is
    /// worthwhile (every other NIOSSHError is a real failure that would
    /// fail the same way again).
    private static func isSSH1OnlyError(_ error: Error) -> Bool {
        guard let sshError = error as? NIOSSHError else { return false }
        switch sshError.type {
        case .unsupportedVersion:
            // A "SSH-1.99" banner means the device speaks SSH-2 perfectly
            // well and is only advertising SSH-1 compatibility alongside
            // it. Falling back to the SSH-1 client there would quietly
            // downgrade a working modern connection to a protocol that was
            // broken by design, so those get an explanatory error instead
            // (see NIOSSHError.friendlyDescription). Only a device that
            // really offers nothing but SSH-1 routes to the fallback.
            return !String(describing: sshError).contains("SSH-1.99")
        default:
            return false
        }
    }

    /// Swaps `opened`'s tab from the SSH-2 attempt that just failed with
    /// `.unsupportedVersion` into a from-scratch SSH-1 client, transparently
    ///, same tab, same profile, no new UI or profile field needed. Only
    /// password auth is supported on this path; a profile using key-based
    /// auth surfaces a clear error instead of silently trying a blank
    /// password.
    @MainActor
    private func fallBackToSSH1(_ opened: OpenSession, originalProfile: SessionProfile, resolvedProfile: SessionProfile, secret: String?) {
        guard resolvedProfile.authMethod == .password else {
            opened.connectionIssue = SSHConnectionIssue(
                message: "This device only speaks SSH-1, and MobaMac's SSH-1 fallback only supports password authentication (not key-based auth). Switch this profile to a password to connect.",
                isHostKeyMismatch: false,
                isDisconnection: false
            )
            connectionStates[originalProfile.id] = .failed
            return
        }

        let ssh1 = SSH1ConnectionSession(host: resolvedProfile.host, port: resolvedProfile.port, username: resolvedProfile.username, password: secret)
        opened.kind = .ssh1(ssh1)

        ssh1.onClose = { [weak self, weak opened] error in
            guard let self, let opened else { return }
            Task { @MainActor in
                self.handleUnexpectedClose(opened, error: error)
            }
        }

        Task { @MainActor in
            do {
                try await ssh1.start()
                opened.connectedAt = Date()
                self.startStartupCommands(for: opened, profile: originalProfile)
                self.markConnected(originalProfile, provenSecret: opened.savesSecretOnConnect ? opened.sessionSecret : nil)
            } catch {
                opened.connectionIssue = Self.issue(from: error)
                self.connectionStates[originalProfile.id] = .failed
            }
        }
    }

    func openTelnet(profile: SessionProfile) {
        let logger = SessionLogger(profileName: profile.name)
        let telnet = TelnetConnectionSession(host: profile.host, port: profile.port)
        let opened = OpenSession(profile: profile, kind: .telnet(telnet), logger: logger)

        telnet.onClose = { [weak self, weak opened] error in
            guard let self, let opened else { return }
            Task { @MainActor in
                self.handleUnexpectedClose(opened, error: error)
            }
        }

        openSessions.append(opened)
        activeSessionID = opened.id
        connectionStates[profile.id] = .connecting

        Task { @MainActor in
            do {
                try await telnet.start()
                opened.connectedAt = Date()
                self.startStartupCommands(for: opened, profile: profile)
                self.markConnected(profile)
            } catch {
                opened.connectionIssue = Self.issue(from: error)
                self.connectionStates[profile.id] = .failed
            }
        }
    }

    func openSerial(profile: SessionProfile) {
        let logger = SessionLogger(profileName: profile.name)
        let serial = SerialConnectionSession(
            devicePath: profile.serialPortPath ?? "",
            baudRate: profile.baudRate ?? 9600
        )
        let opened = OpenSession(profile: profile, kind: .serial(serial), logger: logger)

        serial.onClose = { [weak self, weak opened] error in
            guard let self, let opened else { return }
            Task { @MainActor in
                self.handleUnexpectedClose(opened, error: error)
            }
        }

        openSessions.append(opened)
        activeSessionID = opened.id
        connectionStates[profile.id] = .connecting

        Task { @MainActor in
            do {
                try await serial.start()
                opened.connectedAt = Date()
                self.startStartupCommands(for: opened, profile: profile)
                self.markConnected(profile)
            } catch {
                opened.connectionIssue = Self.issue(from: error)
                self.connectionStates[profile.id] = .failed
            }
        }
    }

    @MainActor
    func openLocal(profile: SessionProfile) {
        let logger = SessionLogger(profileName: profile.name)
        let opened = OpenSession(profile: profile, kind: .local, logger: logger)
        openSessions.append(opened)
        activeSessionID = opened.id
        opened.connectedAt = Date()
        markConnected(profile)
    }

    /// The recovery action offered when a session's `connectionIssue` is a
    /// host-key mismatch: explicitly re-trust the new key (same as deleting
    /// the stale `known_hosts` line yourself) and reconnect.
    func retryTrustingHostKey(_ session: OpenSession) {
        if case .ssh1 = session.kind {
            reconnect(session, trustingNewHostKey: true)
            return
        }
        guard case .ssh(let ssh) = session.kind else { return }
        session.connectionIssue = nil
        connectionStates[session.profile.id] = .connecting
        Task { @MainActor in
            do {
                try await ssh.retryTrustingNewHostKey()
                session.connectedAt = Date()
                self.startStartupCommands(for: session, profile: session.profile)
                self.markConnected(session.profile)
            } catch {
                session.connectionIssue = Self.issue(from: error)
                self.connectionStates[session.profile.id] = .failed
            }
        }
    }

    /// Manual reconnect (UI spec §9.2's ⌘R): cancels any auto-reconnect loop
    /// already running for this tab so the two never race each other, then
    /// makes one immediate attempt. If that attempt also fails and the
    /// profile has auto-reconnect on, hands off into the regular auto-reconnect
    /// loop rather than just giving up after the one manual try.
    func reconnect(_ session: OpenSession, trustingNewHostKey: Bool = false) {
        reconnectTasks[session.id]?.cancel()
        reconnectTasks[session.id] = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.attemptReconnect(session, trustingNewHostKey: trustingNewHostKey)
            if session.connectionIssue != nil, session.profile.autoReconnect == true {
                self.startAutoReconnect(session)
            }
        }
    }

    /// A tab's `ConnectionSession` reported it closed — either cleanly or
    /// with an error. This fires both for genuine surprise disconnects
    /// (network drop, device reboot) and, harmlessly, as an echo of a
    /// deliberate `close(_:)` call: `close(_:)` removes the tab from
    /// `openSessions` synchronously before its own `Task { await x.close() }`
    /// finishes, so by the time that close is what triggers this callback,
    /// the guard below already sees the tab gone and does nothing.
    @MainActor
    private func handleUnexpectedClose(_ session: OpenSession, error: Error?) {
        guard openSessions.contains(where: { $0.id == session.id }) else { return }
        guard let error else {
            // No error means an orderly end: the user typed exit/logout, or
            // the device closed the channel normally. Not a failure, and
            // never auto-reconnected.
            session.connectionIssue = SSHConnectionIssue(
                message: "The session was closed normally, for example by logging out.",
                isHostKeyMismatch: false,
                isDisconnection: false,
                isSessionEnded: true
            )
            connectionStates[session.profile.id] = .idle
            return
        }
        session.connectionIssue = Self.issue(from: error, isDisconnection: true)
        connectionStates[session.profile.id] = .failed
        if session.profile.autoReconnect == true {
            startAutoReconnect(session)
        }
    }

    /// Up to 20 attempts, 15 seconds apart (UI spec §9.2's stated caps),
    /// bailing out the moment the tab is closed, a manual reconnect takes
    /// over, or an attempt actually succeeds. Awaits `attemptReconnect`
    /// directly rather than firing it and moving on, so there's never more
    /// than one connection attempt in flight for this tab at a time.
    @MainActor
    private func startAutoReconnect(_ session: OpenSession) {
        reconnectTasks[session.id]?.cancel()
        reconnectTasks[session.id] = Task { @MainActor [weak self] in
            guard let self else { return }
            for attempt in 1...Self.maxAutoReconnectAttempts {
                if Task.isCancelled { return }
                guard self.openSessions.contains(where: { $0.id == session.id }) else { return }
                guard session.connectionIssue != nil else { return } // already reconnected
                // A rejected or missing password needs the user, not a retry.
                // Resending the same rejected password up to 20 times can
                // lock the account on the device.
                guard session.connectionIssue?.needsPassword != true else {
                    session.reconnectAttempt = 0
                    return
                }
                session.reconnectAttempt = attempt
                try? await Task.sleep(nanoseconds: Self.autoReconnectDelaySeconds * 1_000_000_000)
                if Task.isCancelled { return }
                guard self.openSessions.contains(where: { $0.id == session.id }) else { return }
                guard session.connectionIssue != nil else { return }
                await self.attemptReconnect(session, trustingNewHostKey: false)
                if session.connectionIssue == nil { return } // success
            }
            session.reconnectAttempt = 0
        }
    }

    /// Builds a brand-new `ConnectionSession` matching `session.kind`'s
    /// current case, swaps it into the same tab (so the tab identity, its
    /// scrollback-adjacent chrome, and its place in the tab bar are all
    /// undisturbed), and gives it a fresh timestamped log file rather than
    /// appending to the previous attempt's log.
    @MainActor
    private func attemptReconnect(_ session: OpenSession, trustingNewHostKey: Bool) async {
        // Local terminals have no ConnectionSession to rebuild. Checked
        // before anything else so no state (or log file) is touched.
        if case .local = session.kind { return }

        // "Try Again" on a tab that never connected goes through here too.
        // Keep that labelled as a failed connection rather than flipping it
        // to "Disconnected", which would claim it had been up at some point.
        // A session that ended normally was up, so a failed reconnect there
        // counts as a disconnection.
        let wasDisconnection = session.connectionIssue.map { $0.isDisconnection || $0.isSessionEnded } ?? true
        session.connectionIssue = nil
        connectionStates[session.profile.id] = .connecting

        let profile = session.profile

        do {
            switch session.kind {
            case .ssh:
                let fallbackSecret = session.sessionSecret ?? profileStore?.secret(for: profile)
                let (resolvedProfile, resolvedSecret) = resolvedSSHCredentials(for: profile, fallbackSecret: fallbackSecret)
                if resolvedProfile.authMethod == .password, (resolvedSecret ?? "").isEmpty {
                    session.connectionIssue = Self.passwordPrompt(for: resolvedProfile, rejected: false)
                    connectionStates[profile.id] = .idle
                    return
                }
                let ssh = SSHConnectionSession(profile: resolvedProfile, secret: resolvedSecret)
                ssh.onClose = { [weak self, weak session] error in
                    guard let self, let session else { return }
                    Task { @MainActor in
                        self.handleUnexpectedClose(session, error: error)
                    }
                }
                session.kind = .ssh(ssh)
                try await ssh.start()
            case .ssh1:
                let fallbackSecret = session.sessionSecret ?? profileStore?.secret(for: profile)
                let (resolvedProfile, resolvedSecret) = resolvedSSHCredentials(for: profile, fallbackSecret: fallbackSecret)
                if (resolvedSecret ?? "").isEmpty {
                    session.connectionIssue = Self.passwordPrompt(for: resolvedProfile, rejected: false)
                    connectionStates[profile.id] = .idle
                    return
                }
                let ssh1 = SSH1ConnectionSession(host: resolvedProfile.host, port: resolvedProfile.port, username: resolvedProfile.username, password: resolvedSecret, trustNewHostKey: trustingNewHostKey)
                ssh1.onClose = { [weak self, weak session] error in
                    guard let self, let session else { return }
                    Task { @MainActor in
                        self.handleUnexpectedClose(session, error: error)
                    }
                }
                session.kind = .ssh1(ssh1)
                try await ssh1.start()
            case .telnet:
                let telnet = TelnetConnectionSession(host: profile.host, port: profile.port)
                telnet.onClose = { [weak self, weak session] error in
                    guard let self, let session else { return }
                    Task { @MainActor in
                        self.handleUnexpectedClose(session, error: error)
                    }
                }
                session.kind = .telnet(telnet)
                try await telnet.start()
            case .serial:
                let serial = SerialConnectionSession(
                    devicePath: profile.serialPortPath ?? "",
                    baudRate: profile.baudRate ?? 9600
                )
                serial.onClose = { [weak self, weak session] error in
                    guard let self, let session else { return }
                    Task { @MainActor in
                        self.handleUnexpectedClose(session, error: error)
                    }
                }
                session.kind = .serial(serial)
                try await serial.start()
            case .local:
                return // unreachable, handled at the top
            }
            // A fresh, timestamped log per successful connection, created
            // only now so failed attempts (up to 20 during auto-reconnect)
            // don't each leave an empty log file behind. The old logger is
            // closed after the swap, so output arriving in between still
            // lands in an open file rather than a closed one.
            let oldLogger = session.logger
            session.logger = SessionLogger(profileName: profile.name)
            oldLogger.close()
            session.reconnectAttempt = 0
            session.connectedAt = Date()
            startStartupCommands(for: session, profile: profile)
            markConnected(profile, provenSecret: session.savesSecretOnConnect ? session.sessionSecret : nil)
        } catch {
            if Self.isAuthenticationRejected(error), profile.kind == .ssh, profile.authMethod == .password, profile.credentialSetID == nil {
                // Wrong password: ask again rather than offer a Try Again
                // that would resend the same rejected password.
                session.sessionSecret = nil
                session.connectionIssue = Self.passwordPrompt(for: profile, rejected: true)
            } else {
                session.connectionIssue = Self.issue(from: error, isDisconnection: wasDisconnection)
            }
            connectionStates[profile.id] = .failed
        }
    }

    /// Moves keyboard focus to a tab's terminal.
    ///
    /// ContentView keeps every open tab's view in the hierarchy and only
    /// fades the inactive ones out, so that each terminal's NSView — and the
    /// scrollback it owns — survives a tab switch. Opacity does not move the
    /// first responder, though, so without this a switch leaves focus on the
    /// terminal that just became invisible and typing disappears into it.
    ///
    /// Lives here rather than in ContentView because reaching through
    /// `TerminalView` means importing SwiftTerm, and SwiftTerm exports its
    /// own `Color` type that then makes every SwiftUI `Color` in that file
    /// ambiguous.
    func focusTerminal(of session: OpenSession) {
        guard let view = session.terminalView else { return }
        // Next runloop pass: on the turn the selection changes, the newly
        // active view may not be in a window yet.
        DispatchQueue.main.async {
            view.window?.makeFirstResponder(view)
        }
    }

    /// Reorders the tab strip (SessionTabBar's drag-to-reorder). Takes the
    /// same `move(fromOffsets:toOffset:)` convention as `ForEach.onMove`:
    /// `to` is the index the tab is inserted *before*.
    func moveSession(from source: Int, to destination: Int) {
        guard openSessions.indices.contains(source) else { return }
        guard destination >= 0, destination <= openSessions.count else { return }
        guard destination != source, destination != source + 1 else { return }
        openSessions.move(fromOffsets: IndexSet(integer: source), toOffset: destination)
    }

    func close(_ session: OpenSession) {
        reconnectTasks[session.id]?.cancel()
        reconnectTasks[session.id] = nil
        switch session.kind {
        case .ssh(let ssh):
            Task { await ssh.close() }
        case .ssh1(let ssh1):
            Task { await ssh1.close() }
        case .telnet(let telnet):
            Task { await telnet.close() }
        case .serial(let serial):
            Task { await serial.close() }
        case .local:
            break
        }
        session.startupRunner?.cancel()
        session.startupRunner = nil
        session.logger.close()
        openSessions.removeAll { $0.id == session.id }
        broadcastTargetIDs.remove(session.id)
        if activeSessionID == session.id {
            activeSessionID = openSessions.last?.id
        }
        // Decision (UI spec §2): status resets to idle on tab close rather
        // than persisting a stale `.failed`/`.connected` dot for a tab that
        // isn't open anymore — a red dot from an old attempt is more
        // confusing than useful once the tab is gone.
        connectionStates[session.profile.id] = .idle
        // A pane pointing at a tab that no longer exists would render an
        // empty rectangle with a stale name in its picker.
        reconcilePanes()
    }

    /// Marks a profile connected and stamps `lastConnectedAt` on the saved
    /// profile (UI spec §1's "Recent" section reads that field). Harmless to
    /// call for a profile that was never saved (e.g. Quick Connect) — `upsert`
    /// just adds it.
    @MainActor
    /// `provenSecret` is the password that just authenticated successfully.
    /// Stamping `lastConnectedAt` saves the profile, which is what puts a
    /// Quick Connect session into the sidebar's Recent list. Saving it
    /// without its password left an entry that could only ever send an
    /// empty password: Recent, the command palette and reconnect all read
    /// the password from the Keychain, found nothing, and failed with
    /// `allAuthenticationOptionsFailed`. So a password that has just been
    /// proven to work is stored with the profile, in the Keychain like any
    /// saved session's. Never for a profile that takes its login from a
    /// credential set: that secret belongs to the set, not the profile.
    /// Starts this tab's startup commands, replacing any runner left over
    /// from a previous connection.
    ///
    /// Called on every successful connect, reconnect included: a device that
    /// just rebooted is back to its default paging, so running these only on
    /// the first connection would leave exactly the session that needs them
    /// most without them.
    private func startStartupCommands(for session: OpenSession, profile: SessionProfile) {
        session.startupRunner?.cancel()
        session.startupRunner = nil
        guard let connection = Self.connection(of: session.kind) else { return }
        let setCommands = profile.credentialSetID
            .flatMap { credentialSetStore?.credentialSet(id: $0) }?
            .startupCommands
        guard let runner = StartupCommandRunner(
            profile: profile,
            credentialSetCommands: setCommands,
            connection: connection
        ) else { return }
        session.startupRunner = runner
        runner.start()
    }

    /// The local terminal has no ConnectionSession and needs no startup
    /// commands: a local shell is already the shell.
    private static func connection(of kind: OpenSessionKind) -> ConnectionSession? {
        switch kind {
        case .ssh(let ssh): return ssh
        case .ssh1(let ssh1): return ssh1
        case .telnet(let telnet): return telnet
        case .serial(let serial): return serial
        case .local: return nil
        }
    }

    private func markConnected(_ profile: SessionProfile, provenSecret: String? = nil) {
        connectionStates[profile.id] = .connected
        guard let profileStore else { return }
        var updated = profile
        updated.lastConnectedAt = Date()
        let secretToStore: String?
        if profile.kind == .ssh, profile.authMethod == .password, profile.credentialSetID == nil,
           let provenSecret, !provenSecret.isEmpty {
            secretToStore = provenSecret
        } else {
            secretToStore = nil
        }
        profileStore.upsert(updated, secret: secretToStore)
    }

    /// Plain-language text for the NIO channel errors that actually reach
    /// a user here. `ChannelError` doesn't conform to `LocalizedError`, so
    /// without this it bridges to "(NIOCore.ChannelError error 0.)", and
    /// error 0 is `connectTimeout`, the most common one of the set, which
    /// is exactly the case someone needs a real explanation for.
    private static func describe(_ error: ChannelError) -> String {
        switch error {
        case .connectTimeout:
            return "The device accepted the TCP connection but never finished the SSH handshake in time. The port is open and something is listening, so this is usually the SSH service itself refusing to proceed: an ACL that allows the TCP connection but drops SSH, or a device that's out of available SSH sessions. Try \"ssh -vvv <user>@<host>\" from Terminal to see how far it gets."
        case .eof, .inputClosed, .outputClosed, .alreadyClosed, .ioOnClosedChannel:
            return "The device closed the connection. If that happened immediately after connecting, it usually means the device hit its session limit or rejected this source address."
        case .connectPending:
            return "A connection attempt to this device is already in progress."
        case .operationUnsupported, .inappropriateOperationForState:
            return "MobaMac encountered an internal error. This is not a problem with the device. Please report it."
        default:
            return "Network error: \(error)."
        }
    }

    private static func issue(from error: Error?, isDisconnection: Bool = false) -> SSHConnectionIssue {
        guard let error else {
            return SSHConnectionIssue(
                message: "The connection closed.",
                isHostKeyMismatch: false,
                isDisconnection: isDisconnection
            )
        }
        let message: String
        if let localizedMessage = (error as? LocalizedError)?.errorDescription {
            message = localizedMessage
        } else if let sshError = error as? NIOSSHError {
            message = sshError.friendlyDescription
        } else if String(reflecting: type(of: error)).contains("ClientHandshakeHandler")
                    || String(describing: error) == "Disconnected()" {
            // `String(describing:)` of that marker is just "Disconnected()";
            // the enclosing type only shows up in the reflected type name.
            // Citadel's ClientHandshakeHandler fails its handshake promise
            // with a bare, private `Disconnected` marker error (see its
            // `deinit`) whenever the channel tears down before the SSH
            // handshake completes AND no other error was already caught --
            // i.e. a silent close. It's a local type inside Citadel itself,
            // so it can't be pattern-matched by type the way NIOSSHError
            // is above; detecting it by its printed description is the
            // only option, but it beats showing the raw
            // "(unknown context at $...)" memory-address text this prints
            // as by default.
            message = "The device closed the connection before login finished, without giving a reason. Usually the device rejected something in the SSH handshake, only accepts SSH from certain addresses, or a firewall dropped the session. \"ssh -vv <user>@<host>\" from Terminal shows how far a standard client gets; if it gets in, send its output with a report."
        } else if let channelError = error as? ChannelError {
            message = Self.describe(channelError)
        } else if case SSHClientError.allAuthenticationOptionsFailed = error {
            message = "The device rejected the login. Check the username and password. If this session was opened from Recent and was first created through Quick Connect in MobaMac 1.8 or earlier, it was saved without its password: connect to it once more through Quick Connect, or edit the session and enter the password."
        } else {
            // NSError bridging turns a plain Swift error into "The operation
            // couldn't be completed. (SomeModule.SomeError error 3.)", that
            // number is the enum case index, which means nothing to whoever
            // is reading it and nothing in a bug report either. When that's
            // the shape we'd be showing, use Swift's own description
            // instead: it at least names the actual case.
            let bridged = error.localizedDescription
            let isUselessBridgedText = bridged.contains("operation couldn't be completed")
                || bridged.contains("operation couldn\u{2019}t be completed")
            message = isUselessBridgedText ? "Connection failed: \(String(describing: error))" : bridged
        }
        let isMismatch: Bool
        if case SSHConnectionSession.SessionError.hostKeyMismatch = error {
            isMismatch = true
        } else {
            isMismatch = false
        }
        return SSHConnectionIssue(message: message, isHostKeyMismatch: isMismatch, isDisconnection: isDisconnection)
    }
}
