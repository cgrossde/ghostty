import Foundation

/// The titles a surface can show and which one wins. `SurfaceView.title`,
/// which every tab, window and Quick Terminal UI reads, is always `shown`.
struct SurfaceTitle: Equatable {
    /// Shown when nothing set a title shortly after the surface started.
    static let fallback = "👻"

    /// Set by the user or via AppleScript. Wins over everything.
    var override: String?

    /// The title the surface had when the app last quit, shown after a
    /// scrollback restore until the user uses the split. Owned by
    /// `ScrollbackRestore`.
    var restored: String?

    /// The name of the surface's current folder, shown before a restored
    /// title as "<folder> | <restored title>".
    var folder: String?

    /// The title the program last set (OSC 0/2, or the `title` config).
    var live: String = "" {
        didSet { usesFallback = false }
    }

    /// Whether to show `fallback` because no title arrived in time. The
    /// next live title replaces it.
    var usesFallback = false

    /// The title to show: override, then restored title (after the current
    /// folder's name, when known), then live title.
    var shown: String {
        if let override, !override.isEmpty { return override }
        if let restored, !restored.isEmpty {
            if let folder, !folder.isEmpty { return "\(folder) | \(restored)" }
            return restored
        }
        return usesFallback ? Self.fallback : live
    }

    /// The title the program set, if any: what scrollback restore saves.
    var program: String? {
        usesFallback || live.isEmpty ? nil : live
    }

    /// Show the fallback if nothing is shown yet.
    mutating func fallBackIfEmpty() {
        if shown.isEmpty { usesFallback = true }
    }
}
