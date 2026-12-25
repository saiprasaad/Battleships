import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Sends the process's standard error to a file for a while, then hands back what was written.
///
/// Under `xcodebuild test` the system log is mirrored to standard error, and standard error is a
/// channel to Xcode: a line written while Xcode isn't reading holds the writing thread until it
/// does. The first stack CI's watchdog took of a hung main thread was that, seconds into the write
/// of one of SwiftUI's complaints. A file never makes the writer wait, so with this a filmstrip
/// plays as the app does outside a test, and what the frameworks said meanwhile can be read back:
/// worth knowing whether or not it held anything up (`LogDigest`).
///
/// One at a time: a second diversion begun while one is running would end by handing the first
/// one's file back as standard error.
@MainActor
final class StandardErrorDiversion {
    private static var isRunning = false
    private let file: URL
    private let offset: UInt64
    private var saved: Int32?

    /// Starts sending standard error to the end of `file`. Nil if another diversion is running or
    /// the file can't be opened, and then nothing has changed.
    init?(to file: URL) {
        guard !Self.isRunning else { return nil }
        fflush(nil)
        let descriptor = open(file.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        let end = lseek(descriptor, 0, SEEK_END)
        let saved = dup(STDERR_FILENO)
        guard saved >= 0 else { return nil }
        guard dup2(descriptor, STDERR_FILENO) >= 0 else {
            close(saved)
            return nil
        }
        self.file = file
        self.offset = UInt64(max(0, end))
        self.saved = saved
        Self.isRunning = true
    }

    /// Gives standard error back and returns what was written meanwhile. Nothing the second time.
    @discardableResult
    func end() -> String {
        guard let saved else { return "" }
        self.saved = nil
        fflush(nil)
        dup2(saved, STDERR_FILENO)
        close(saved)
        Self.isRunning = false
        guard let handle = try? FileHandle(forReadingFrom: file) else { return "" }
        defer { try? handle.close() }
        try? handle.seek(toOffset: offset)
        let written = (try? handle.readToEnd()) ?? Data()
        return String(decoding: written, as: UTF8.self)
    }
}

/// What was written to standard error during a strip, as lines for the timeline: how many lines
/// there were, then each kind of line with how often it came, the most frequent first. The system
/// log's date and process are left off and every number is blanked, so one complaint made a
/// hundred times is one kind, counted a hundred times.
enum LogDigest {
    /// The most kinds listed for one strip.
    static let limit = 8
    /// The most characters kept of one line.
    static let maxLength = 200

    /// The kinds of line in `text` with their counts, the most frequent first and, among equals,
    /// the one that came first.
    static func kinds(of text: String) -> [(line: String, count: Int)] {
        var counts: [String: Int] = [:]
        var order: [String] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let kind = String(blanked(message(of: line)).trimmingCharacters(in: .whitespaces).prefix(maxLength))
            guard !kind.isEmpty else { continue }
            if counts[kind] == nil {
                order.append(kind)
            }
            counts[kind, default: 0] += 1
        }
        return order.enumerated()
            .map { (line: $0.element, count: counts[$0.element] ?? 0, place: $0.offset) }
            .sorted { ($0.count, -$0.place) > ($1.count, -$1.place) }
            .map { (line: $0.line, count: $0.count) }
    }

    /// The timeline's lines for `text`, written during `strip`: "  log <strip> lines=… kinds=…",
    /// then "    x<count> <line>" for each of the `limit` most frequent kinds.
    static func describe(_ text: String, in strip: String) -> String {
        let kinds = kinds(of: text)
        let total = kinds.reduce(0) { $0 + $1.count }
        var lines = ["  log \(strip) lines=\(total) kinds=\(kinds.count)"]
        lines += kinds.prefix(limit).map { "    x\($0.count) \($0.line)" }
        if kinds.count > limit {
            lines.append("    … and \(kinds.count - limit) more kinds")
        }
        return lines.map { $0 + "\n" }.joined()
    }

    /// A line of the mirrored system log without its date, time and process
    /// ("2026-01-02 03:04:05.678901+0000 Battleships[123:4567] [Category] Message" is
    /// "[Category] Message"); any other line as it is.
    static func message(of line: Substring) -> Substring {
        guard line.first?.isNumber == true, let close = line.range(of: "] ") else { return line }
        let stamp = line[..<close.lowerBound].split(separator: " ")
        guard stamp.count == 3, stamp[2].contains("[") else { return line }
        return line[close.upperBound...]
    }

    /// `text` with each number, and each address in hexadecimal, replaced by "#".
    static func blanked(_ text: Substring) -> String {
        var result = ""
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            guard character.isASCII, character.isNumber else {
                result.append(character)
                index = text.index(after: index)
                continue
            }
            var end = text.index(after: index)
            if character == "0", end < text.endIndex, text[end] == "x" {
                end = text.index(after: end)
                while end < text.endIndex, text[end].isHexDigit {
                    end = text.index(after: end)
                }
            } else {
                while end < text.endIndex, text[end].isASCII, text[end].isNumber {
                    end = text.index(after: end)
                }
            }
            result.append("#")
            index = end
        }
        return result
    }
}
