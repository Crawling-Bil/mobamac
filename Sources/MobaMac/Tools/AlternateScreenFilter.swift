import Foundation
import SwiftTerm

/// Keeps what a pager shows in the terminal's scrollback.
///
/// PAN-OS, Linux and others page long output through `less`, and `less`
/// switches the terminal to its alternate screen (`ESC [ ? 1049 h`) while it
/// runs. The alternate screen has no scrollback by design, and leaving it
/// restores the screen from before. So a "show config running" read page by
/// page vanished the moment the pager closed: scrolling up showed the
/// command before it, never the config.
///
/// With this filter the switch never reaches SwiftTerm, so the pager draws
/// on the normal screen. Paging forward scrolls, and every page scrolls up
/// into the scrollback like any other output. Just before that, whatever is
/// on screen down to the cursor is scrolled up into the scrollback too, the
/// command that started the pager included, because a pager clears the
/// screen first and that clear would otherwise wipe it.
///
/// Network gear needs this far more than it needs the alternate screen. It
/// can be turned off in Settings for editors and other full-screen programs.
final class AlternateScreenFilter {
    enum Segment {
        case bytes([UInt8])
        /// Where a program asked for the alternate screen.
        case enterAlternateScreen
    }

    private static let alternateScreenModes: Set<String> = ["47", "1047", "1049"]
    /// A private-mode sequence split across two reads is held back until the
    /// rest arrives. Anything longer than this is not one of ours.
    private static let carryLimit = 24

    private var carry: [UInt8] = []

    /// What to feed for `data`: filtered when the setting is on, untouched
    /// otherwise. Read per call, so the setting applies at once.
    func segments(for data: Data) -> [Segment] {
        guard TerminalBehaviorSettings.keepPagerOutput else {
            if carry.isEmpty { return [.bytes([UInt8](data))] }
            let held = carry
            carry = []
            return [.bytes(held + [UInt8](data))]
        }
        return process([UInt8](data))
    }

    /// Splits `input` into the bytes to feed and the points where the
    /// alternate screen was requested, with the switches themselves removed.
    func process(_ input: [UInt8]) -> [Segment] {
        let bytes = carry + input
        carry = []
        var segments: [Segment] = []
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)

        var i = 0
        scan: while i < bytes.count {
            guard bytes[i] == 0x1B else {
                out.append(bytes[i])
                i += 1
                continue
            }
            // ESC [ ? params h|l
            var j = i + 1
            for expected: UInt8 in [0x5B, 0x3F] {
                if j >= bytes.count { carry = Array(bytes[i...]); break scan }
                guard bytes[j] == expected else {
                    out.append(bytes[i])
                    i += 1
                    continue scan
                }
                j += 1
            }
            let paramsStart = j
            while j < bytes.count, (0x30...0x39).contains(bytes[j]) || bytes[j] == 0x3B {
                j += 1
            }
            if j >= bytes.count {
                if bytes.count - i < Self.carryLimit {
                    carry = Array(bytes[i...])
                } else {
                    out.append(contentsOf: bytes[i...])
                }
                break scan
            }
            let final = bytes[j]
            guard final == 0x68 || final == 0x6C else {
                out.append(contentsOf: bytes[i...j])
                i = j + 1
                continue
            }
            let params = String(decoding: bytes[paramsStart..<j], as: UTF8.self)
                .split(separator: ";")
                .map(String.init)
            guard params.contains(where: { Self.alternateScreenModes.contains($0) }) else {
                out.append(contentsOf: bytes[i...j])
                i = j + 1
                continue
            }
            // Keep any other modes set in the same sequence.
            let others = params.filter { !Self.alternateScreenModes.contains($0) }
            if !others.isEmpty {
                out.append(contentsOf: Array("\u{1B}[?\(others.joined(separator: ";"))".utf8) + [final])
            }
            if final == 0x68 {
                if !out.isEmpty { segments.append(.bytes(out)) }
                out = []
                segments.append(.enterAlternateScreen)
            }
            i = j + 1
        }
        if !out.isEmpty { segments.append(.bytes(out)) }
        return segments
    }

    /// Scrolls the screen from the top down to the cursor into the
    /// scrollback, leaving the cursor on the bottom row. Called where a
    /// program asked for the alternate screen, before it clears the screen.
    static func pushScreenIntoScrollback(_ view: TerminalView) {
        let terminal = view.getTerminal()
        let cursorRow = terminal.getCursorLocation().y
        let sequence = "\u{1B}[\(terminal.rows);1H" + String(repeating: "\n", count: cursorRow + 1)
        view.feed(text: sequence)
    }
}
