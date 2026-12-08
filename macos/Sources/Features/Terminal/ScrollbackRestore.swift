import Cocoa
import GhosttyKit
import OSLog

/// Saves each split's recent output when the app quits and replays it when
/// the split is restored on the next launch, so a restored terminal shows
/// where it left off. Before saving, jobs still running in a split get
/// SIGHUP so they can print their exit output, such as Claude Code's
/// "claude --resume <id>" hint. The shell itself is left alone. When the
/// saved output ends with such a hint from Claude Code or omp, the restored
/// split runs it.
///
/// Files are keyed by the surface UUID, which window restoration keeps:
/// `<uuid>.vt` holds the output. Nothing else is saved, so the only command
/// a restore can run is one that matches the strict resume pattern.
@MainActor
enum ScrollbackRestore {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.mitchellh.ghostty",
        category: "scrollback"
    )

    /// How long to wait for signaled jobs to exit before saving anyway.
    private static let jobExitTimeout: Duration = .seconds(2)

    /// Saved output a launch never restored (for example a Quick Terminal
    /// that was never opened) is deleted after this long.
    private static let maxAge: TimeInterval = 30 * 24 * 60 * 60

    /// Printed below replayed output. Saving cuts everything up to it, so
    /// output restored once is not saved and restored again.
    private static let divider = "── restored ──"

    /// Output replayed into each surface this launch, without the divider.
    /// Saved again as-is when nothing new was printed below the divider.
    private static var replayed: [UUID: Data] = [:]

    private static var directory: URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
              let id = Bundle.main.bundleIdentifier else { return nil }
        return base
            .appendingPathComponent(id, isDirectory: true)
            .appendingPathComponent("scrollback", isDirectory: true)
    }

    private static func file(for id: UUID, _ ext: String) -> URL? {
        directory?.appendingPathComponent("\(id.uuidString).\(ext)")
    }

    // MARK: Saving

    /// Hang up running jobs, wait briefly for them to exit, then save the
    /// recent output of every given surface.
    static func save(_ views: [Ghostty.SurfaceView]) async {
        let signaled = views.filter { view in
            guard let surface = view.surface else { return false }
            return ghostty_surface_hangup_foreground_job(surface)
        }

        if !signaled.isEmpty {
            let deadline = ContinuousClock.now + jobExitTimeout
            while ContinuousClock.now < deadline, signaled.contains(where: { view in
                guard let surface = view.surface else { return false }
                return ghostty_surface_has_foreground_job(surface)
            }) {
                try? await Task.sleep(for: .milliseconds(50))
            }

            // The pty read thread processes the jobs' last output
            // asynchronously; give it a moment to land in the terminal.
            try? await Task.sleep(for: .milliseconds(200))
        }

        guard let directory else { return }
        let fm = FileManager.default
        do {
            try fm.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            logger.warning("cannot create scrollback directory: \(error)")
            return
        }
        prune(directory)

        for view in views {
            guard let surface = view.surface else { continue }
            let output = ghostty_surface_dump_recent_output(surface)
            defer { ghostty_string_free(output) }
            let dump = output.ptr.map { Data(bytes: $0, count: Int(output.len)) } ?? Data()

            // Only output printed since the last restore is new.
            let fresh = afterDivider(dump)
            let hasFresh = !plainText(fresh).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            write(hasFresh ? fresh : replayed[view.id], to: file(for: view.id, "vt"))
        }
    }

    /// The part of `dump` below the last divider line, or all of it.
    private static func afterDivider(_ dump: Data) -> Data {
        guard let marker = dump.range(of: Data(divider.utf8), options: .backwards) else { return dump }
        let rest = dump[marker.upperBound...]
        guard let newline = rest.firstIndex(of: UInt8(ascii: "\n")) else { return Data() }
        return Data(rest[rest.index(after: newline)...])
    }

    /// `data` as text with escape sequences removed.
    private static func plainText(_ data: Data) -> String {
        String(decoding: data, as: UTF8.self).replacingOccurrences(
            of: "\u{1b}(\\[[0-9;:?<>=]*[ -/]*[@-~]|\\][^\u{07}\u{1b}]*(\u{07}|\u{1b}\\\\)|[@-_])",
            with: "",
            options: .regularExpression
        )
    }

    /// Agents whose exit hint "<tool> --resume <uuid>" the restored split runs.
    private static let resumableTools = ["claude", "omp"]

    /// The resume command when the last non-empty line of `data` is exactly
    /// an agent's exit hint, i.e. the agent exited and printed nothing after.
    /// Anything else, including a hint followed by more output, is ignored.
    private static func resumeCommand(in data: Data) -> String? {
        guard let line = plainText(data)
            .split(whereSeparator: \.isNewline)
            .map({ $0.trimmingCharacters(in: .whitespaces) })
            .last(where: { !$0.isEmpty }) else { return nil }
        let parts = line.split(separator: " ").map(String.init)
        // Only a known tool and a real UUID reach the shell.
        guard parts.count == 3, resumableTools.contains(parts[0]),
              parts[1] == "--resume", UUID(uuidString: parts[2]) != nil else { return nil }
        return "\(parts[0]) --resume \(parts[2])\n"
    }

    /// Write `data` privately to `url`, or remove the file when nil/empty.
    private static func write(_ data: Data?, to url: URL?) {
        guard let url else { return }
        let fm = FileManager.default
        guard let data, !data.isEmpty else {
            try? fm.removeItem(at: url)
            return
        }
        // Scrollback can hold secrets, so keep the file private.
        if !fm.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600]) {
            logger.warning("cannot write \(url.lastPathComponent)")
        }
    }

    // MARK: Restoring

    /// The command a restored surface should run on start: the resume hint
    /// that ends its saved output, if any. Call before creating the surface;
    /// `restore(into:)` then consumes the output, so it runs once.
    static func resumeCommand(for id: UUID) -> String? {
        guard let url = file(for: id, "vt"),
              let data = try? Data(contentsOf: url) else { return nil }
        return resumeCommand(in: data)
    }

    /// Replay saved output into a freshly restored surface, then delete it.
    /// Called right after the surface is created, before its shell prints.
    static func restore(into view: Ghostty.SurfaceView) {
        guard let surface = view.surface,
              let url = file(for: view.id, "vt"),
              let saved = try? Data(contentsOf: url) else { return }
        try? FileManager.default.removeItem(at: url)
        replayed[view.id] = saved

        var data = saved
        data.append(contentsOf: Array("\u{1b}[0m\u{1b}]110\u{1b}\\\u{1b}]111\u{1b}\\\u{1b}]104\u{1b}\\\u{1b}]8;;\u{1b}\\\r\n\u{1b}[2m\(divider)\u{1b}[0m\r\n".utf8))
        data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress?.assumingMemoryBound(to: CChar.self) else { return }
            ghostty_surface_feed_output(surface, base, UInt(buffer.count))
        }
    }

    private static func prune(_ directory: URL) {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-maxAge)
        guard let files = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }

        for url in files {
            let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            if let modified, modified < cutoff {
                try? fm.removeItem(at: url)
            }
        }
    }
}
