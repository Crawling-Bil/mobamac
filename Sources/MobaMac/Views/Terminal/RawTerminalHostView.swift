import SwiftUI
import SwiftTerm
import AppKit

/// Bridges a bare SwiftTerm.TerminalView to any non-SSH ConnectionSession
/// — Telnet, Serial. Deliberately no multi-exec/broadcast wiring here:
/// that's an SSH-specific feature (see SSHTerminalHostView) that doesn't
/// map cleanly onto a console port or a legacy Telnet session, so this
/// stays a plain one-to-one bridge.
struct RawTerminalHostView: NSViewRepresentable {
    let openSession: OpenSession
    let connection: ConnectionSession
    @EnvironmentObject var sessionManager: SessionManager

    func makeNSView(context: Context) -> TerminalView {
        let terminalView = MobaMacTerminalView(frame: .init(x: 0, y: 0, width: 800, height: 500))
        terminalView.terminalDelegate = context.coordinator
        terminalView.apply(theme: TerminalTheme.theme(for: openSession.themeID))
        terminalView.applyMobaMacTerminalFont()
        terminalView.observeFullScreenFontScaling()
        terminalView.changeScrollback(TerminalBehaviorSettings.scrollbackLines)
        openSession.terminalView = terminalView
        let input = OrderedInput { [weak connection] data in await connection?.send(data) }
        openSession.input = input
        openSession.pastePacer = PastePacer(input: input)

        connection.onOutput = { [weak terminalView] data in
            DispatchQueue.main.async {
                guard let terminalView else { return }
                for segment in openSession.screenFilter.segments(for: data) {
                    switch segment {
                    case .enterAlternateScreen:
                        AlternateScreenFilter.pushScreenIntoScrollback(terminalView)
                    case .bytes(let bytes):
                        terminalView.feed(byteArray: bytes[...])
                    }
                }
            }
            openSession.logger.write(data)
            openSession.startupRunner?.noteOutput(data)
            openSession.pastePacer?.noteOutput(data)
        }

        return terminalView
    }

    func updateNSView(_ nsView: TerminalView, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(connection: connection, openSession: openSession, sessionManager: sessionManager)
    }

    final class Coordinator: NSObject, TerminalViewDelegate {
        let connection: ConnectionSession
        weak var openSession: OpenSession?
        let sessionManager: SessionManager

        init(connection: ConnectionSession, openSession: OpenSession, sessionManager: SessionManager) {
            self.connection = connection
            self.openSession = openSession
            self.sessionManager = sessionManager
        }

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            let payload = Data(data)
            // UI spec §9.3: same multi-line paste confirmation as the SSH
            // host view — a Telnet or Serial console is just as exposed to
            // an accidental multi-command paste as an SSH session is.
            guard MultiLinePasteGuard.shouldSend(payload) else { return }
            if payload.contains(0x03) {
                openSession?.pastePacer?.cancel()
            }
            if let openSession, sessionManager.pasteLineByLine(payload, from: openSession.id) {
                return
            }
            if let input = openSession?.input {
                input.enqueue(payload)
            } else {
                Task { await connection.send(payload) }
            }
        }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            Task { await connection.resize(cols: newCols, rows: newRows) }
        }

        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
        func bell(source: TerminalView) {}
        func clipboardCopy(source: TerminalView, content: Data) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}
