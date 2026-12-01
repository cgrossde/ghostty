import Combine
import SwiftUI

class QuickTerminalTab: ObservableObject, Identifiable {
    /// A status shown in the sidebar row: `text` on a second line and `color`
    /// for both that text and the dot after the title.
    struct SidebarStatus: Equatable {
        let text: String
        let color: Color
    }

    /// User-defined title override. When set, this takes precedence over the surface title.
    @Published var titleOverride: String?

    /// The latest title from the focused surface (without any override applied).
    @Published private(set) var surfaceTitle: String

    /// Whether the focused surface currently has its bell flag set. The view layer
    /// decides whether to prefix the title with a bell glyph based on the user's
    /// `bell-features` config — this property just reflects raw surface state.
    @Published private(set) var surfaceBell: Bool = false

    /// The latest `OSC 7501` program status and `OSC 9;4` progress report of
    /// one surface in the tab, plus how its last program run ended.
    private struct SurfaceActivity {
        /// The richer signal of the two: it can also say that the program is
        /// blocked on the user, so a tab can tell "still working" apart from
        /// "needs me".
        var programStatus: Ghostty.Action.ProgramStatus?
        /// Programs use it to say "I'm still working", which is what lets a
        /// tab keep showing a spinner while you look at a different tab.
        var progress: Ghostty.Action.ProgressReport?
        /// A `done` or `error` the program reported (or, for `OSC 9;4`, that
        /// we inferred) while nobody was watching the tab. It outlives the
        /// report (the shell's command-finished mark clears that) so you can
        /// see which tab finished, and is cleared once you look at the tab.
        var finished: Activity?
        /// Whether a run started (working/blocked) since the last `done` or
        /// `error`. Only an armed surface gets a new mark, so a program that
        /// keeps reporting `done` until its next turn (e.g. omp) doesn't bring
        /// back a mark you already saw.
        var armed = false

        /// Whether a command is still running per `OSC 9;4`. A report of
        /// `error` is not busy: the program failed and stopped. `pause` is:
        /// the operation is done but hasn't been dismissed yet.
        var isBusy: Bool {
            switch progress?.state {
            case .set, .indeterminate, .pause: return true
            case .remove, .error, .none: return false
            }
        }

        /// `OSC 7501` wins over `OSC 9;4` because it knows about blocked
        /// programs; a program that only speaks `OSC 9;4` (cargo, ninja, ...)
        /// still gets a spinner out of its progress report.
        var activity: Activity? {
            if let status = programStatus {
                switch status.state {
                case .working:
                    return Activity(kind: .working, blockReason: nil, percent: status.progress, message: status.message)
                case .blocked:
                    return Activity(kind: .blocked, blockReason: status.kind, percent: status.progress, message: status.message)
                case .idle, .done, .error, .clear:
                    return finished
                }
            }

            guard isBusy else { return finished }
            return Activity(kind: .working, blockReason: nil, percent: progress?.progress, message: "")
        }
    }

    /// Activity per surface of the tab, so a split that is still working
    /// shows even while another split has focus.
    @Published private var surfaceActivities: [UUID: SurfaceActivity] = [:]

    /// The tab's surfaces in tree order, so ties between splits resolve the
    /// same way on every render.
    private var activitySurfaceIDs: [UUID] = []

    /// Pending `done` marks inferred from `OSC 9;4`, per surface. See
    /// `progressDidChange`.
    private var pendingDone: [UUID: DispatchWorkItem] = [:]

    /// How long `OSC 9;4` must stay removed before the run counts as done.
    /// Claude Code removes its report briefly while dispatching tool calls
    /// mid-turn and then resumes.
    private static let doneDebounce: TimeInterval = 3

    /// Whether the user is looking at this tab right now (it is selected and
    /// the quick terminal is on screen). A run that ends while watched gets no
    /// `done`/`error` mark. Set by the tab manager.
    var isWatched: () -> Bool = { false }

    /// Clears the tab's `done` and `error` marks: you have now seen how it ended.
    func markSeen() {
        for id in surfaceActivities.keys where surfaceActivities[id]?.finished != nil {
            surfaceActivities[id]?.finished = nil
        }
    }

    /// Cancels pending `done` marks, e.g. because the tab was closed.
    func cancelPendingActivity() {
        pendingDone.values.forEach { $0.cancel() }
        pendingDone.removeAll()
    }

    /// What the tab should show for the program behind it.
    struct Activity {
        enum Kind: Int, Comparable {
            /// Finished, reported while the tab was in the background.
            case done
            /// Failed, reported while the tab was in the background.
            case error
            /// Running.
            case working
            /// Can't continue until the user does something.
            case blocked

            static func < (lhs: Kind, rhs: Kind) -> Bool { lhs.rawValue < rhs.rawValue }
        }

        let kind: Kind
        /// What a blocked program needs, when the program said.
        let blockReason: Ghostty.Action.ProgramStatus.Kind?
        /// Percent complete, when the program reported one.
        let percent: UInt8?
        /// One line from the program describing what it is doing, if any.
        let message: String
    }

    /// The activity indicator for the tab, or nil when there is nothing to show.
    /// With splits the most urgent surface wins: blocked, working, error, done.
    var activity: Activity? {
        activitySurfaceIDs
            .compactMap { surfaceActivities[$0]?.activity }
            .reduce(nil) { best, next in
                guard let best else { return next }
                return next.kind > best.kind ? next : best
            }
    }

    /// The tab color for visual identification
    @Published var tabColor: TerminalTabColor = .none

    /// A short status line shown under the title in the sidebar (`.left`),
    /// driven by the tab's activity. Nil shows a single-line row.
    var sidebarStatus: SidebarStatus? {
        guard let activity else { return nil }
        switch activity.kind {
        case .working:
            // The program's own message is untrusted text: only ever a label,
            // and only when it fits the line.
            let message = activity.message
            let fits = !message.isEmpty
                && message.count <= Self.sidebarMessageLimit
                && !message.contains(where: \.isNewline)
            return SidebarStatus(text: fits ? message : "working", color: .accentColor)
        case .blocked:
            let text: String
            switch activity.blockReason {
            case .permission: text = "needs permission"
            case .question: text = "waiting for answer"
            case .auth: text = "needs auth"
            case .none: text = "waiting for you"
            }
            return SidebarStatus(text: text, color: .orange)
        case .done:
            return SidebarStatus(text: "done", color: .green)
        case .error:
            return SidebarStatus(text: "error", color: .red)
        }
    }

    /// The longest program message shown as the sidebar status line.
    private static let sidebarMessageLimit = 24

    /// The current background color of the focused surface (dynamic if set,
    /// otherwise the configured background color).
    @Published private(set) var backgroundColor: Color?

    /// The configured background opacity of the focused surface. Used to keep
    /// the active tab visually continuous with the translucent terminal below it.
    @Published private(set) var backgroundOpacity: Double = 1

    let id = UUID()
    var surfaceTree: SplitTree<Ghostty.SurfaceView>

    /// The displayed title for the tab. Override wins, otherwise the surface title.
    /// Bell prefix is applied at the view layer where the config is available.
    var title: String { titleOverride ?? surfaceTitle }

    private var cancellables: Set<AnyCancellable> = []
    private var activityCancellables: Set<AnyCancellable> = []

    init(surfaceTree: SplitTree<Ghostty.SurfaceView>, title: String = "Terminal") {
        self.surfaceTree = surfaceTree
        self.surfaceTitle = surfaceTree.first { $0.focused }?.title ?? title

        subscribeToSurface(surfaceTree.first { $0.focused })
        trackActivity(in: surfaceTree)
    }

    /// Updates the activity subscriptions to cover every surface in `tree`.
    /// Called when the selected tab's splits change.
    func trackActivity(in tree: SplitTree<Ghostty.SurfaceView>) {
        activityCancellables.removeAll()
        activitySurfaceIDs = tree.map { $0.id }
        surfaceActivities = surfaceActivities.filter { activitySurfaceIDs.contains($0.key) }
        for (id, item) in pendingDone where !activitySurfaceIDs.contains(id) {
            item.cancel()
            pendingDone[id] = nil
        }

        for surface in tree {
            let id = surface.id

            // Program status (OSC 7501) arrives as one value per report and is
            // cleared by the program (or by the shell's command-finished mark).
            surface.$programStatus
                .receive(on: DispatchQueue.main)
                .sink { [weak self] status in
                    self?.programStatusDidChange(status, surface: id)
                }
                .store(in: &activityCancellables)

            // Progress reports (OSC 9;4) are the same shape: whatever the
            // surface last reported is the current state.
            surface.$progressReport
                .receive(on: DispatchQueue.main)
                .sink { [weak self] report in
                    self?.progressDidChange(report, surface: id)
                }
                .store(in: &activityCancellables)
        }
    }

    private func programStatusDidChange(_ status: Ghostty.Action.ProgramStatus?, surface id: UUID) {
        let watched = isWatched()
        updateActivity(id) { activity in
            switch status?.state {
            case .working, .blocked:
                activity.finished = nil
                activity.armed = true
            case .done, .error:
                guard let status, activity.armed else { break }
                activity.armed = false
                if !watched {
                    activity.finished = Activity(
                        kind: status.state == .done ? .done : .error,
                        blockReason: nil,
                        percent: nil,
                        message: status.message
                    )
                }
            case .idle, .clear, .none:
                break
            }
            activity.programStatus = status
        }
    }

    /// Infers `done`/`error` from `OSC 9;4` for programs that only speak that
    /// (Claude Code, cargo, ...): `error` marks right away; a busy report that
    /// is removed marks `done` only if it stays removed for `doneDebounce`.
    /// `OSC 7501`, when present, says it outright, so this stays out of its way.
    private func progressDidChange(_ report: Ghostty.Action.ProgressReport?, surface id: UUID) {
        let previous = surfaceActivities[id] ?? SurfaceActivity()
        var next = previous
        next.progress = report

        if next.isBusy {
            pendingDone.removeValue(forKey: id)?.cancel()
        }

        if previous.programStatus == nil {
            if next.isBusy, !previous.isBusy {
                next.finished = nil
                next.armed = true
            } else if report?.state == .error, previous.armed {
                next.armed = false
                if !isWatched() {
                    next.finished = Activity(kind: .error, blockReason: nil, percent: nil, message: "")
                }
            } else if report == nil, previous.isBusy {
                let item = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.pendingDone[id] = nil
                    let watched = self.isWatched()
                    self.updateActivity(id) { activity in
                        guard activity.armed, activity.programStatus == nil, activity.progress == nil else { return }
                        activity.armed = false
                        if !watched {
                            activity.finished = Activity(kind: .done, blockReason: nil, percent: nil, message: "")
                        }
                    }
                }
                pendingDone.removeValue(forKey: id)?.cancel()
                pendingDone[id] = item
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.doneDebounce, execute: item)
            }
        }

        updateActivity(id) { $0 = next }
    }

    private func updateActivity(_ id: UUID, _ update: (inout SurfaceActivity) -> Void) {
        // A late report from a surface that left the tab must not come back.
        guard activitySurfaceIDs.contains(id) else { return }
        update(&surfaceActivities[id, default: SurfaceActivity()])
    }

    /// Updates the surface subscriptions to track the given surface.
    /// Called when the focused surface changes within this tab.
    func updateFocusedSurface(_ surface: Ghostty.SurfaceView?) {
        subscribeToSurface(surface)
    }

    private func subscribeToSurface(_ surface: Ghostty.SurfaceView?) {
        cancellables.removeAll()
        guard let surface else {
            backgroundColor = nil
            backgroundOpacity = 1
            surfaceBell = false
            return
        }

        // Mirrors BaseTerminalController's focused-surface title pipeline so the
        // tab's `surfaceTitle` and `surfaceBell` stay in sync from a single sink.
        surface.$title
            .combineLatest(surface.$bell)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] title, bell in
                guard let self else { return }
                self.surfaceTitle = title
                self.surfaceBell = bell
            }
            .store(in: &cancellables)

        // Prefer the dynamic background color (OSC 11, etc.) and fall back to the
        // surface's configured background. Opacity always comes from the config.
        surface.$backgroundColor
            .combineLatest(surface.$derivedConfig)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] dynamic, config in
                guard let self else { return }
                self.backgroundColor = dynamic ?? config.backgroundColor
                self.backgroundOpacity = config.backgroundOpacity
            }
            .store(in: &cancellables)
    }
}
