import Cocoa
import GhosttyKit
import OSLog

/// Saves each split's recent output when the app quits and replays it when
/// the split is restored on the next launch, so a restored terminal shows
/// where it left off. Before saving, jobs still running in a split get
/// SIGHUP so they can print their exit output, such as Claude Code's
/// "claude --resume <id>" hint. The shell itself is left alone. The screen
/// such a job showed is kept in place of its earlier output, between the
/// history up to its command line and its exit output (core:
/// `termio/scrollback.zig`). When a signaled Claude Code or omp printed
/// such a hint, the restored split shows a Resume button
/// (`ScrollbackResumePill`) that runs it.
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
///
/// The title the split's program had set is saved too. A restored split
/// shows it in place of the new shell's title until it is touched (see
/// `SurfaceTitle`); a user-set title still wins.
///
/// The resume offer goes away when the user clicks Resume or ×, or submits
/// input in the split (Return, Enter, paste or drop).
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
    /// paste and drop; it only matters for restored surfaces. `submitted`
    /// input (Return, Enter, paste or drop) also drops the resume offer.
    static func noteInput(_ view: Ghostty.SurfaceView, submitted: Bool) {
        guard restored[view.id] != nil else { return }
        touched.insert(view.id)
        view.restoredTitle = nil
        if submitted { dropOffer(view) }
    }

    /// Run the offered resume command in `view`'s shell and hide the offer.
    static func resume(_ view: Ghostty.SurfaceView) {
        guard let offer = view.resumeOffer, let surfaceModel = view.surfaceModel else { return }
        noteInput(view, submitted: true)
        // Written to the pty as typed, followed by Return.
        _ = surfaceModel.perform(action: "text:\(offer.command)\\r")
        view.window?.makeFirstResponder(view)
    }

    /// Hide the resume offer in `view` and forget it, also on disk.
    static func dropOffer(_ view: Ghostty.SurfaceView) {
        view.resumeOffer = nil
        guard var saved = restored[view.id], saved.metadata.resume != nil else { return }
        saved.metadata.resume = nil
        restored[view.id] = saved
        write(ScrollbackSnapshot.encode(saved.metadata), to: file(for: view.id, "json"))
    }

    // MARK: Saving

    /// Hang up running jobs, wait briefly for them to exit, then save the
    /// recent output of every given surface and delete the files of all
    /// other surfaces.
    static func save(_ views: [Ghostty.SurfaceView]) async {
        // Taken before hanging up: once a job exits, the shell sets its own
        // title again.
        let titles = Dictionary(views.map { ($0.id, $0.programTitle) }, uniquingKeysWith: { first, _ in first })

        // Keep each job's screen first: full-screen programs such as
        // Claude Code draw on a screen that is gone once they exit. The
        // dump then shows the history up to the job's command line, that
        // screen, and what the job printed on exit. This also drops a
        // screen kept by an earlier save.
        let signaled = views.filter { view in
            guard let surface = view.surface,
                  ghostty_surface_snapshot_foreground_job(surface) else { return false }
            return ghostty_surface_hangup_foreground_job(surface)
        }
        let signaledIDs = Set(signaled.map(\.id))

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
                signaled: signaledIDs.contains(view.id),
                title: titles[view.id] ?? nil,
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

        view.resumeOffer = metadata?.resume
        view.restoredTitle = metadata?.title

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
