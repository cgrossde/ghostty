import Foundation

/// The pure parts of scrollback restore: what to save for a split, how the
/// "restored" divider looks and how it is removed again. Nothing here
/// touches the app or the disk, so it can be tested on its own.
enum ScrollbackSnapshot {
    /// What is saved next to a split's output.
    struct Metadata: Codable, Equatable {
        /// When the output was dumped. Untouched relaunches keep it.
        var savedAt: Date
    }

    /// A split's saved output and its metadata.
    struct Saved: Equatable {
        var output: Data
        var metadata: Metadata
    }

    // MARK: Saving

    /// What to save for a split when the app quits, or nil to save nothing.
    ///
    /// A split restored this launch that got no user input since is saved
    /// exactly as it was restored, so relaunching without touching it is
    /// lossless and adds no new divider or prompt. Otherwise `dump` (the
    /// split's recent output) is saved with the dividers of earlier
    /// restores removed; the replayed history stays, and since the dump is
    /// capped at two screens it cannot grow without bound.
    static func toSave(
        restored: Saved?,
        interacted: Bool,
        now: Date,
        dump: () -> Data
    ) -> Saved? {
        if let restored, !interacted { return restored }
        let output = stripDividers(dump())
        guard !isBlank(output) else { return nil }
        return Saved(output: output, metadata: Metadata(savedAt: now))
    }

    static func encode(_ metadata: Metadata) -> Data? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(metadata)
    }

    static func decode(_ data: Data) -> Metadata? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Metadata.self, from: data)
    }

    // MARK: Divider

    /// The line printed below replayed output, e.g. "── restored 14:02 ──",
    /// with the date when the output was not saved today.
    static func dividerText(
        savedAt: Date?,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> String {
        guard let savedAt else { return "── restored ──" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = calendar.isDate(savedAt, inSameDayAs: now) ? "HH:mm" : "yyyy-MM-dd HH:mm"
        return "── restored \(formatter.string(from: savedAt)) ──"
    }

    /// Whether a line of plain text is a divider, in any format this
    /// feature ever printed ("── restored ──", "── restored 14:02 ──").
    static func isDivider(_ line: String) -> Bool {
        line.trimmingCharacters(in: .whitespacesAndNewlines)
            .range(of: "^── restored( [^─]+)? ──$", options: .regularExpression) != nil
    }

    /// `data` without its divider lines. A removed line's escape sequences
    /// are kept so styles it set or reset still apply to what follows.
    static func stripDividers(_ data: Data) -> Data {
        let newline = UInt8(ascii: "\n")
        let lines = data.split(separator: newline, omittingEmptySubsequences: false)
        var result = Data()
        result.reserveCapacity(data.count)
        var carried = Data()
        for (index, line) in lines.enumerated() {
            let line = Data(line)
            if isDivider(plainText(line)) {
                carried.append(escapes(in: line))
                continue
            }
            result.append(carried)
            carried.removeAll()
            result.append(line)
            if index < lines.count - 1 { result.append(newline) }
        }
        result.append(carried)
        return result
    }

    // MARK: Text

    private static let escapePattern =
        "\u{1b}(\\[[0-9;:?<>=]*[ -/]*[@-~]|\\][^\u{07}\u{1b}]*(\u{07}|\u{1b}\\\\)|[@-_])"

    /// `data` as text with escape sequences removed.
    static func plainText(_ data: Data) -> String {
        String(decoding: data, as: UTF8.self).replacingOccurrences(
            of: escapePattern,
            with: "",
            options: .regularExpression
        )
    }

    /// Whether `data` shows nothing but whitespace.
    static func isBlank(_ data: Data) -> Bool {
        plainText(data).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Only the escape sequences of `data`, in order.
    private static func escapes(in data: Data) -> Data {
        let text = String(decoding: data, as: UTF8.self)
        guard let regex = try? NSRegularExpression(pattern: escapePattern) else { return Data() }
        let range = NSRange(text.startIndex..., in: text)
        var result = Data()
        for match in regex.matches(in: text, range: range) {
            guard let matched = Range(match.range, in: text) else { continue }
            result.append(contentsOf: Array(text[matched].utf8))
        }
        return result
    }
}
