import Foundation

/// Delivers a session's input to its connection strictly in the order it
/// was typed.
///
/// Every keystroke used to be sent from its own `Task { await send }`.
/// Unstructured tasks are not guaranteed to run in the order they were
/// created, so under load two keystrokes, or two halves of a paste, could
/// reach the device swapped. Here every piece of input is queued on one
/// stream from the main thread, in order, and a single task drains it.
final class OrderedInput {
    private let continuation: AsyncStream<Data>.Continuation
    private let drain: Task<Void, Never>

    init(send: @escaping (Data) async -> Void) {
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        self.continuation = continuation
        self.drain = Task {
            for await data in stream {
                await send(data)
            }
        }
    }

    func enqueue(_ data: Data) {
        continuation.yield(data)
    }

    deinit {
        continuation.finish()
    }
}

/// Sends a multi-line paste one line at a time, waiting for the device to
/// finish answering each line before sending the next.
///
/// Pasting a block of commands used to put the whole block on the wire at
/// once. The device then echoes later commands into the middle of earlier
/// output, so the screen becomes unreadable and it is impossible to tell
/// which command an error belongs to. Worse, if paging is on, the waiting
/// "--More--" prompt swallows the next commands as keystrokes. Paced, each
/// command's echo is followed by its own output, as if typed.
///
/// "Finished answering" is the same rule the startup commands use: the
/// device has been quiet for `StartupCommandSettings.quietMilliseconds`.
/// A device that never goes quiet still gets the next line after
/// `maximumWaitPerLine`. A "--More--" prompt stops the paste instead, since
/// sending the next line there would answer the pager, not run a command.
/// Control-C cancels whatever is left.
final class PastePacer {
    struct Lines {
        let lines: [String]
        /// False when the paste did not end with a newline: the last line is
        /// typed but not entered, exactly as a plain paste would leave it.
        let endsWithNewline: Bool
    }

    private let input: OrderedInput
    private let lock = NSLock()
    private var lastOutputAt = Date()
    private var recentOutput = ""
    private var task: Task<Void, Never>?

    private static let maximumWaitPerLine: TimeInterval = 30
    private static let recentOutputLimit = 512

    init(input: OrderedInput) {
        self.input = input
    }

    /// The lines of a pasted payload, or nil when it should be sent as it
    /// is: a single line, or a bracketed paste, which the remote side asked
    /// for precisely so it can take multi-line text in one piece.
    static func lines(from data: Data) -> Lines? {
        let text = String(decoding: data, as: UTF8.self)
        guard !text.hasPrefix("\u{1B}[200~") else { return nil }
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let endsWithNewline = normalized.hasSuffix("\n")
        var lines = normalized.components(separatedBy: "\n")
        if endsWithNewline { lines.removeLast() }
        guard lines.count >= 2 else { return nil }
        return Lines(lines: lines, endsWithNewline: endsWithNewline)
    }

    /// Fed from the terminal host views, on the same callback that writes the
    /// session log.
    func noteOutput(_ data: Data) {
        lock.withLock {
            lastOutputAt = Date()
            recentOutput += String(decoding: data, as: UTF8.self)
            if recentOutput.count > Self.recentOutputLimit {
                recentOutput = String(recentOutput.suffix(Self.recentOutputLimit))
            }
        }
    }

    /// Starts sending `paste`, replacing any paste still in progress.
    /// `onPaused(sent, total)` runs on the main thread if a pager stops it.
    func start(_ paste: Lines, onPaused: @escaping (Int, Int) -> Void) {
        cancel()
        let task = Task { [weak self] in
            await self?.run(paste, onPaused: onPaused)
        }
        lock.withLock { self.task = task }
    }

    func cancel() {
        lock.withLock {
            task?.cancel()
            task = nil
        }
    }

    private func run(_ paste: Lines, onPaused: @escaping (Int, Int) -> Void) async {
        let quiet = Double(StartupCommandSettings.quietMilliseconds) / 1000
        for (index, line) in paste.lines.enumerated() {
            guard !Task.isCancelled else { return }
            let isLast = index == paste.lines.count - 1
            lock.withLock {
                lastOutputAt = Date()
                recentOutput = ""
            }
            // Carriage return, which is what Enter puts on the wire.
            let entered = isLast && !paste.endsWithNewline ? line : line + "\r"
            input.enqueue(Data(entered.utf8))
            if isLast { return }

            let sentAt = Date()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 50_000_000)
                let (idle, tail) = lock.withLock { (Date().timeIntervalSince(lastOutputAt), recentOutput) }
                if Self.isPaging(tail) {
                    let sent = index + 1
                    let total = paste.lines.count
                    await MainActor.run { onPaused(sent, total) }
                    return
                }
                if idle >= quiet { break }
                if Date().timeIntervalSince(sentAt) >= Self.maximumWaitPerLine { break }
            }
        }
    }

    /// True when output ends at a pager prompt: Cisco and most network
    /// gear print "--More--" or "-- More --", Junos "---(more)---", some
    /// others "Press any key to continue".
    static func isPaging(_ output: String) -> Bool {
        let plain = output.replacingOccurrences(
            of: "\u{1B}\\[[0-9;?]*[A-Za-z]",
            with: "",
            options: .regularExpression
        )
        return plain.range(
            of: "(--\\s*more\\s*--|---\\(more[^)]*\\)---|<--- more --->|press any key to continue[^\\n]*)\\s*$",
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }
}
