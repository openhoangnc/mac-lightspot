import Foundation

// MARK: - Clean Dev Mac: a clean in progress

/// What a clean needs in case the app doesn't see it through: its entry in cdm's log, written line
/// by line, and its steps, each of which a quit waits for or cuts short.
///
/// Up to 1.4.5 the entry was written once, at the end. A quit, an update or a crash half way left
/// no word of what was gone, nor the command that brings archived sessions back, and could cut one
/// of those sessions in two.
final class CleanDevMacRun: @unchecked Sendable {
    private static let rule = String(repeating: "=", count: 50)

    private let url: URL
    private let condition = NSCondition()
    /// The log's entry is open.
    private var isOpen = false
    /// Set by a quit and never cleared: the app is on its way out.
    private var isQuitting = false
    private var isCutShort = false
    private var isMovingSession = false
    /// What the log gets about the step in hand when a quit cuts it short.
    private var cutNote = ""
    /// Lines the log hasn't taken: a full disk has no room for them until the clean has made some.
    private var unwritten = Data()

    init(log url: URL) {
        self.url = url
    }

    // MARK: The clean, on its own thread

    /// Opens the log's entry, unless the app is quitting: then no step begins either.
    func start(now: Date) {
        condition.lock()
        defer { condition.unlock() }
        guard !isQuitting else { return }
        (isOpen, isCutShort, isMovingSession, cutNote) = (true, false, false, "")
        CleanDevMacEngine.rotateLog(url, now: now)
        append("\(Self.rule)\nCleanDevMac run (Lightspot): \(CleanDevMacEngine.logDate(now))\n\(Self.rule)\n")
    }

    /// Whether the next step may begin: none does once the app is quitting. A quit doesn't wait for
    /// this one, as a big cache can take minutes to delete; `ifCut` is what the log says of it then.
    func begin(ifCut note: String = "") -> Bool {
        begin(note, isSession: false)
    }

    /// The same for an archived session, which a quit does wait for: it goes whole or not at all.
    func beginSession() -> Bool {
        begin("", isSession: true)
    }

    private func begin(_ note: String, isSession: Bool) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        guard !isQuitting else {
            isCutShort = true
            return false
        }
        cutNote = note
        isMovingSession = isSession
        return true
    }

    /// Adds lines to the entry. They are the last word on the step in hand.
    func log(_ lines: String) {
        condition.lock()
        defer { condition.unlock() }
        cutNote = ""
        if isOpen { append(lines) }
    }

    func finish() {
        condition.lock()
        defer { condition.unlock() }
        if isOpen { close() }
    }

    // MARK: A quit, on any thread

    var isStopping: Bool {
        condition.lock()
        defer { condition.unlock() }
        return isQuitting
    }

    /// Lets no other step begin. When an archived session is on its way, waits until the clean has
    /// closed the entry, `limit` at the most; otherwise closes it here and now.
    func stop(within limit: TimeInterval) {
        condition.lock()
        defer { condition.unlock() }
        isQuitting = true
        guard isOpen else { return }
        guard isMovingSession else {
            isCutShort = true
            append(cutNote)
            close()
            return
        }
        let deadline = Date().addingTimeInterval(limit)
        while isOpen, condition.wait(until: deadline) {}
    }

    // MARK: The entry, with `condition` held

    private func close() {
        append("\(Self.rule)\n\(isCutShort ? "Stopped by a quit" : "Finished"): \(CleanDevMacEngine.logDate(Date()))\n\(Self.rule)\n")
        isOpen = false
        condition.broadcast()
    }

    private func append(_ lines: String) {
        unwritten.append(contentsOf: lines.utf8)
        unwritten = CleanDevMacEngine.append(unwritten, to: url)
    }
}
