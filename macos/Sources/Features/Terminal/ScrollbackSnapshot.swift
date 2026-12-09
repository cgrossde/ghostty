import Foundation

/// The pure parts of scrollback restore: what to save for a split, how the
/// "restored" divider looks and how it is removed again. Nothing here
/// touches the app or the disk, so it can be tested on its own.
enum ScrollbackSnapshot {
    /// What is saved next to a split's output.
    struct Metadata: Codable, Equatable {
        /// When the output was dumped. Untouched relaunches keep it.
        var savedAt: Date

        /// The agent session the restored split offers to resume, if any.
        var resume: ResumeOffer?

        /// The title the program in the split had set (not the user's
        /// override), shown again after a restore until the split is used.
        var title: String?
    }

    /// An agent session that quitting the app stopped in a split. Only an
    /// allow-listed tool, a UUID and an optional plain worktree name are
    /// kept, also when decoding, and the command is rebuilt from them, so
    /// nothing else reaches the shell.
    struct ResumeOffer: Codable, Equatable {
        let tool: String
        let session: String
        /// Claude Code's `--worktree <name>`, when the session ran in one.
        let worktree: String?

        /// Agents whose "<tool> [--worktree <name>] --resume <uuid>" exit
        /// hint is offered.
        static let tools = ["claude", "omp"]

        init?(tool: String, session: String, worktree: String? = nil) {
            guard Self.tools.contains(tool),
                  session.count == 36,
                  session.allSatisfy({ $0 == "-" || $0.isHexDigit }),
                  UUID(uuidString: session) != nil else { return nil }
            if let worktree, !Self.isPlainName(worktree) { return nil }
            self.tool = tool
            self.session = session
            self.worktree = worktree
        }

        /// Letters, digits, '.', '_' and '-', not starting with '-' or '.':
        /// safe to pass to the shell unquoted.
        static func isPlainName(_ name: String) -> Bool {
            guard (1...64).contains(name.count),
                  let first = name.first, first != "-", first != "." else { return false }
            return name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let tool = try container.decode(String.self, forKey: .tool)
            let session = try container.decode(String.self, forKey: .session)
            let worktree = try container.decodeIfPresent(String.self, forKey: .worktree)
            guard let offer = Self(tool: tool, session: session, worktree: worktree) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .session, in: container, debugDescription: "not a resumable session")
            }
            self = offer
        }

        /// The command that resumes the session, without a newline.
        var command: String {
            if let worktree { return "\(tool) --worktree \(worktree) --resume \(session)" }
            return "\(tool) --resume \(session)"
        }

        /// The agent's name as shown to the user.
        var displayName: String { tool == "claude" ? "Claude" : tool }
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
    /// exactly as it was restored (its resume offer included, unless the
    /// user dismissed it), so relaunching without touching it is lossless
    /// and adds no new divider or prompt. Otherwise `dump` (the split's
    /// recent output) is saved with the dividers of earlier restores
    /// removed; the replayed history stays, and since the dump is capped at
    /// two screens it cannot grow without bound. A resume offer is saved
    /// only when quitting `signaled` the split's job and the output then
    /// ends with the job's resume hint. `title` is the title the program
    /// set; an untouched split keeps its restored title instead.
    static func toSave(
        restored: Saved?,
        interacted: Bool,
        signaled: Bool,
        title: String? = nil,
        now: Date,
        dump: () -> Data
    ) -> Saved? {
        if let restored, !interacted { return restored }
        let output = stripDividers(dump())
        guard !isBlank(output) else { return nil }
        let resume = signaled ? resumeOffer(in: output) : nil
        let title = title?.isEmpty == false ? title : nil
        return Saved(output: output, metadata: Metadata(savedAt: now, resume: resume, title: title))
    }

    /// The session to offer when the last non-empty line of `data` is
    /// exactly an agent's exit hint, i.e. the agent exited and printed
    /// nothing after: "<tool> --resume <uuid>", or Claude Code's
    /// "claude --worktree <name> --resume <uuid>" (name optionally quoted).
    /// Anything else is ignored.
    static func resumeOffer(in data: Data) -> ResumeOffer? {
        guard let line = plainText(data)
            .split(whereSeparator: \.isNewline)
            .map({ $0.trimmingCharacters(in: .whitespaces) })
            .last(where: { !$0.isEmpty }) else { return nil }
        let parts = line.split(separator: " ").map(String.init)
        switch parts.count {
        case 3 where parts[1] == "--resume":
            return ResumeOffer(tool: parts[0], session: parts[2])
        case 5 where parts[1] == "--worktree" && parts[3] == "--resume":
            return ResumeOffer(tool: parts[0], session: parts[4], worktree: unquoted(parts[2]))
        default:
            return nil
        }
    }

    /// `name` without one pair of surrounding double or single quotes.
    private static func unquoted(_ name: String) -> String {
        for q in ["\"", "'"] where name.count >= 2 && name.hasPrefix(q) && name.hasSuffix(q) {
            return String(name.dropFirst().dropLast())
        }
        return name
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
