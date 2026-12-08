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
/// `<uuid>.vt` holds the output, `<uuid>.json` its metadata (see
/// `ScrollbackSnapshot.Metadata`). Restoring leaves both in place, so a
/// crash or force quit loses nothing; the next save overwrites them, and
/// files of surfaces that no longer exist are deleted then.
///
/// A split counts as touched once the user sends it input (a key press,
/// paste or drop) after it was restored. An untouched split is saved
/// exactly as it was restored, so relaunching repeatedly gives the same
/// output with a single divider. A touched one saves a fresh dump with the
/// earlier dividers removed. See `ScrollbackSnapshot.toSave`.
@MainActor
enum ScrollbackRestore {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.mitchellh.ghostty",
        category: "scrollback"
    )

    /// How long to wait for signaled jobs to exit before saving anyway.
    private static let jobExitTimeout: Duration = .seconds(2)

    /// Files not saved again for this long are deleted, as a backstop to
    /// deleting those of surfaces that no longer exist.
    private static let maxAge: TimeInterval = 30 * 24 * 60 * 60

    /// What each surface restored this launch replayed.
    private static var restored: [UUID: ScrollbackSnapshot.Saved] = [:]

    /// Restored surfaces that received user input since.
    private static var touched: Set<UUID> = []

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

    // MARK: Input

    /// Record that the user sent input to `view`. Call for every key press,
    /// paste and drop; it only matters for restored surfaces.
    static func noteInput(_ view: Ghostty.SurfaceView) {
        guard restored[view.id] != nil else { return }
        touched.insert(view.id)
    }

    // MARK: Saving

    /// Hang up running jobs, wait briefly for them to exit, then save the
    /// recent output of every given surface and delete the files of all
    /// other surfaces.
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
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            logger.warning("cannot create scrollback directory: \(error)")
            return
        }

        let now = Date()
        for view in views {
            guard let surface = view.surface else { continue }
            let saved = ScrollbackSnapshot.toSave(
                restored: restored[view.id],
                interacted: touched.contains(view.id),
                now: now
            ) {
                let output = ghostty_surface_dump_recent_output(surface)
                defer { ghostty_string_free(output) }
                return output.ptr.map { Data(bytes: $0, count: Int(output.len)) } ?? Data()
            }
            write(saved?.output, to: file(for: view.id, "vt"))
            write(saved.flatMap { ScrollbackSnapshot.encode($0.metadata) }, to: file(for: view.id, "json"))
        }

        prune(directory, keeping: Set(views.map(\.id)))
    }

    /// Agents whose exit hint "<tool> --resume <uuid>" the restored split runs.
    private static let resumableTools = ["claude", "omp"]

    /// The resume command when the last non-empty line of `data` is exactly
    /// an agent's exit hint, i.e. the agent exited and printed nothing after.
    /// Anything else, including a hint followed by more output, is ignored.
    private static func resumeCommand(in data: Data) -> String? {
        guard let line = ScrollbackSnapshot.plainText(data)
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
    /// that ends its saved output, if any. Call before creating the surface.
    static func resumeCommand(for id: UUID) -> String? {
        guard let url = file(for: id, "vt"),
              let data = try? Data(contentsOf: url) else { return nil }
        return resumeCommand(in: data)
    }

    /// Replay saved output into a freshly restored surface, above a divider
    /// showing when it was saved. The files stay until the next save.
    /// Called right after the surface is created, before its shell prints.
    static func restore(into view: Ghostty.SurfaceView) {
        guard let surface = view.surface,
              let url = file(for: view.id, "vt"),
              let output = try? Data(contentsOf: url) else { return }

        // Files from before the metadata existed: use the output's date.
        let metadata = file(for: view.id, "json")
            .flatMap { try? Data(contentsOf: $0) }
            .flatMap(ScrollbackSnapshot.decode)
            ?? (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                .map { ScrollbackSnapshot.Metadata(savedAt: $0) }
        if let metadata {
            restored[view.id] = .init(output: output, metadata: metadata)
        }

        // Running the resume hint is input of its own: the output changes.
        if resumeCommand(in: output) != nil {
            touched.insert(view.id)
        }

        // Reset colours, styles and links the output may have left set. The
        // divider goes on a line of its own, without an empty line above it.
        let divider = ScrollbackSnapshot.dividerText(savedAt: metadata?.savedAt)
        let newline = ScrollbackSnapshot.plainText(output).hasSuffix("\n") ? "\r" : "\r\n"
        var data = output
        data.append(contentsOf: Array("\u{1b}[0m\u{1b}]110\u{1b}\\\u{1b}]111\u{1b}\\\u{1b}]104\u{1b}\\\u{1b}]8;;\u{1b}\\\(newline)\u{1b}[2m\(divider)\u{1b}[0m\r\n".utf8))
        data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress?.assumingMemoryBound(to: CChar.self) else { return }
            ghostty_surface_feed_output(surface, base, UInt(buffer.count))
        }
    }

    /// Delete the files of surfaces not in `ids`, and any file not saved
    /// within `maxAge`.
    private static func prune(_ directory: URL, keeping ids: Set<UUID>) {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-maxAge)
        guard let files = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }

        for url in files {
            let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent)
            let gone = id.map { !ids.contains($0) } ?? false
            let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            if gone || (modified.map { $0 < cutoff } ?? false) {
                try? fm.removeItem(at: url)
            }
        }
    }
}
