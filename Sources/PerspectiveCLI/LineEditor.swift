// LineEditor.swift
// PerspectiveCLI
//
// Pure Swift interactive line editor using termios raw mode.
// Gives full control over prompt rendering so ANSI-colored prompts
// and default-color user input work correctly without fighting libedit's
// prompt machinery (which suppresses both output and width-counting for
// invisible sequences, making colored prompts impossible via its API).

import Darwin
import Foundation

final class LineEditor {
    private let historyPath: String
    private let maxHistory: Int
    private var history: [String] = []

    init(historyPath: String, maxHistory: Int = 500) {
        self.historyPath = historyPath
        self.maxHistory = maxHistory
        loadHistory()
    }

    // MARK: - Public API

    /// Read a line with full interactive editing. Returns nil on EOF (Ctrl-D on empty line).
    func getLine(prompt: String) -> String? {
        // Non-interactive fallback (e.g. piped input or redirected stdin)
        guard isatty(STDIN_FILENO) != 0 else {
            Swift.print(prompt, terminator: "")
            fflush(stdout)
            return readLine(strippingNewline: true)
        }

        let (ansiPrefix, visiblePrompt) = Self.splitPrompt(prompt)
        // Colored label + reset: user input that follows is in the terminal's default color.
        let renderedPrompt = ansiPrefix + visiblePrompt + "\u{001B}[0m"
        let promptLen = visiblePrompt.count

        // Enter raw mode: per-char reads, no echo, no signal processing.
        var original = termios()
        tcgetattr(STDIN_FILENO, &original)
        var raw = original
        cfmakeraw(&raw)
        tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw)
        defer { tcsetattr(STDIN_FILENO, TCSAFLUSH, &original) }

        emit(renderedPrompt)

        var chars: [Unicode.Scalar] = []
        var cursor = 0
        var histIdx = history.count      // index past end == "current" (unsaved) line
        var savedLine: [Unicode.Scalar] = []

        loop: while true {
            switch readKey() {

            // ── Submit ─────────────────────────────────────────────
            case .char("\u{0D}"), .char("\u{0A}"):   // CR / LF
                emit("\r\n")
                break loop

            // ── EOF / Ctrl-D ────────────────────────────────────────
            case .eof, nil, .char("\u{04}"):
                if chars.isEmpty { emit("\r\n"); return nil }
                // Ctrl-D with content: delete the character under the cursor.
                if cursor < chars.count {
                    chars.remove(at: cursor)
                    redraw(renderedPrompt, chars, cursor, promptLen)
                }

            // ── Abort / Ctrl-C ──────────────────────────────────────
            case .char("\u{03}"):
                emit("^C\r\n")
                return nil

            // ── Backspace ───────────────────────────────────────────
            case .char("\u{7F}"), .char("\u{08}"):
                if cursor > 0 {
                    cursor -= 1
                    chars.remove(at: cursor)
                    redraw(renderedPrompt, chars, cursor, promptLen)
                }

            // ── Ctrl-A: beginning of line ───────────────────────────
            case .char("\u{01}"):
                cursor = 0
                moveCursor(to: promptLen + cursor)

            // ── Ctrl-E: end of line ─────────────────────────────────
            case .char("\u{05}"):
                cursor = chars.count
                moveCursor(to: promptLen + cursor)

            // ── Ctrl-K: kill to end ─────────────────────────────────
            case .char("\u{0B}"):
                chars.removeSubrange(cursor...)
                redraw(renderedPrompt, chars, cursor, promptLen)

            // ── Ctrl-U: kill to start ───────────────────────────────
            case .char("\u{15}"):
                chars.removeSubrange(0..<cursor)
                cursor = 0
                redraw(renderedPrompt, chars, cursor, promptLen)

            // ── Ctrl-W: kill word backwards ─────────────────────────
            case .char("\u{17}"):
                var i = cursor
                while i > 0, chars[i - 1] == " " { i -= 1 }
                while i > 0, chars[i - 1] != " " { i -= 1 }
                chars.removeSubrange(i..<cursor)
                cursor = i
                redraw(renderedPrompt, chars, cursor, promptLen)

            // ── Ctrl-L: clear screen ────────────────────────────────
            case .char("\u{0C}"):
                emit("\u{001B}[2J\u{001B}[H")
                redraw(renderedPrompt, chars, cursor, promptLen)

            // ── Arrow keys ──────────────────────────────────────────
            case .arrowLeft:
                if cursor > 0 { cursor -= 1; moveCursor(to: promptLen + cursor) }

            case .arrowRight:
                if cursor < chars.count { cursor += 1; moveCursor(to: promptLen + cursor) }

            case .arrowUp:
                if histIdx > 0 {
                    if histIdx == history.count { savedLine = chars }
                    histIdx -= 1
                    chars = Array(history[histIdx].unicodeScalars)
                    cursor = chars.count
                    redraw(renderedPrompt, chars, cursor, promptLen)
                }

            case .arrowDown:
                if histIdx < history.count {
                    histIdx += 1
                    chars = histIdx == history.count ? savedLine : Array(history[histIdx].unicodeScalars)
                    cursor = chars.count
                    redraw(renderedPrompt, chars, cursor, promptLen)
                }

            // ── Home / End ──────────────────────────────────────────
            case .home:
                cursor = 0
                moveCursor(to: promptLen + cursor)

            case .end:
                cursor = chars.count
                moveCursor(to: promptLen + cursor)

            // ── Printable input ─────────────────────────────────────
            case .char(let s) where s.value >= 32:
                chars.insert(s, at: cursor)
                cursor += 1
                redraw(renderedPrompt, chars, cursor, promptLen)

            default:
                break
            }
        }

        return String(String.UnicodeScalarView(chars))
    }

    func addHistory(_ line: String) {
        guard !line.isEmpty else { return }
        if history.last != line {
            history.append(line)
            while history.count > maxHistory { history.removeFirst() }
        }
        saveHistory()
    }

    // MARK: - Key input

    private enum Key: Equatable {
        case char(Unicode.Scalar)
        case arrowUp, arrowDown, arrowLeft, arrowRight
        case home, end
        case eof
    }

    private func readKey() -> Key? {
        var b: UInt8 = 0
        guard Darwin.read(STDIN_FILENO, &b, 1) == 1 else { return .eof }

        // Escape sequence
        if b == 27 {
            var b2: UInt8 = 0
            guard Darwin.read(STDIN_FILENO, &b2, 1) == 1 else { return nil }

            if b2 == 91 {   // ESC [ — CSI
                var b3: UInt8 = 0
                guard Darwin.read(STDIN_FILENO, &b3, 1) == 1 else { return nil }
                switch b3 {
                case 65: return .arrowUp
                case 66: return .arrowDown
                case 67: return .arrowRight
                case 68: return .arrowLeft
                case 72: return .home       // ESC[H
                case 70: return .end        // ESC[F
                case 49, 52, 55, 56:        // ESC[1~, ESC[4~, ESC[7~, ESC[8~
                    var tilde: UInt8 = 0
                    Darwin.read(STDIN_FILENO, &tilde, 1)
                    return (b3 == 49 || b3 == 55) ? .home : .end
                default: return nil
                }
            } else if b2 == 79 {   // ESC O — SS3
                var b3: UInt8 = 0
                guard Darwin.read(STDIN_FILENO, &b3, 1) == 1 else { return nil }
                if b3 == 72 { return .home }
                if b3 == 70 { return .end }
                return nil
            }
            return nil
        }

        // Multi-byte UTF-8
        if b >= 0xC0 {
            var bytes = [b]
            let extra = b >= 0xF0 ? 3 : b >= 0xE0 ? 2 : 1
            for _ in 0..<extra {
                var cb: UInt8 = 0
                guard Darwin.read(STDIN_FILENO, &cb, 1) == 1 else { return nil }
                bytes.append(cb)
            }
            if let str = String(bytes: bytes, encoding: .utf8),
               let scalar = str.unicodeScalars.first {
                return .char(scalar)
            }
            return nil
        }

        return .char(Unicode.Scalar(b))
    }

    // MARK: - Rendering

    /// Reprint the prompt and buffer, then place the cursor at the right column.
    private func redraw(_ prompt: String, _ chars: [Unicode.Scalar], _ cursor: Int, _ promptLen: Int) {
        let text = String(String.UnicodeScalarView(chars))
        emit("\r" + prompt + text + "\u{001B}[K")
        moveCursor(to: promptLen + cursor)
    }

    /// Move terminal cursor to column `col` (0-indexed from line start).
    private func moveCursor(to col: Int) {
        if col == 0 {
            emit("\r")
        } else {
            emit("\r\u{001B}[\(col)C")
        }
    }

    /// Write bytes directly to the terminal fd, bypassing stdio buffering.
    private func emit(_ s: String) {
        s.withCString { ptr in
            var remaining = s.utf8.count
            var offset = 0
            while remaining > 0 {
                let n = Darwin.write(STDOUT_FILENO, ptr + offset, remaining)
                guard n > 0 else { break }
                offset += n
                remaining -= n
            }
        }
    }

    // MARK: - History persistence

    private func loadHistory() {
        guard let raw = try? String(contentsOfFile: historyPath, encoding: .utf8) else { return }
        history = raw.components(separatedBy: "\n").filter { !$0.isEmpty }.suffix(maxHistory).map { $0 }
    }

    private func saveHistory() {
        try? history.joined(separator: "\n").appending("\n")
            .write(toFile: historyPath, atomically: true, encoding: .utf8)
    }

    // MARK: - ANSI prompt splitting

    /// Separates leading ANSI escape sequences from the visible prompt text.
    /// The leading sequences (e.g. `\e[94m`) become `ansiPrefix`; everything
    /// else including trailing reset sequences is stripped. `visibleText`
    /// contains only printable characters for accurate column arithmetic.
    static func splitPrompt(_ s: String) -> (ansiPrefix: String, visibleText: String) {
        var ansiPrefix = "", visibleText = ""
        var i = s.startIndex, seenVisible = false
        while i < s.endIndex {
            if s[i] == "\u{001B}" {
                var seq = "\u{001B}"
                i = s.index(after: i)
                while i < s.endIndex {
                    let c = s[i]; seq += String(c); i = s.index(after: i)
                    if c.isLetter { break }
                }
                if !seenVisible { ansiPrefix += seq }
            } else {
                seenVisible = true
                visibleText += String(s[i])
                i = s.index(after: i)
            }
        }
        return (ansiPrefix, visibleText)
    }
}
