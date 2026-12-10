import Testing
@testable import Ghostty

struct SurfaceTitleTests {
    @Test func showsTheLiveTitle() {
        var title = SurfaceTitle()
        title.live = "zsh"
        #expect(title.shown == "zsh")
        #expect(title.program == "zsh")
    }

    @Test func restoredTitleWinsOverLiveTitle() {
        var title = SurfaceTitle()
        title.restored = "fix-login-bug"
        title.live = "zsh"
        #expect(title.shown == "fix-login-bug")
        #expect(title.program == "zsh")
    }

    @Test func restoredTitleFollowsTheFolderName() {
        var title = SurfaceTitle()
        title.restored = "fix-login-bug"
        title.live = "cgross@host: ~/Code/ghostty"
        title.folder = "ghostty"
        #expect(title.shown == "ghostty | fix-login-bug")
        // Saved at quit without the folder, so it never accumulates.
        #expect(title.program == "cgross@host: ~/Code/ghostty")
        title.folder = "src"
        #expect(title.shown == "src | fix-login-bug")
        title.restored = nil
        #expect(title.shown == "cgross@host: ~/Code/ghostty")
    }

    @Test func overrideWinsOverEverything() {
        var title = SurfaceTitle()
        title.restored = "fix-login-bug"
        title.live = "zsh"
        title.override = "Server"
        #expect(title.shown == "Server")
        #expect(title.program == "zsh")
    }

    @Test func droppingTheRestoredTitleShowsTheLatestLiveTitle() {
        var title = SurfaceTitle()
        title.restored = "fix-login-bug"
        title.live = "zsh"
        title.live = "~/src"
        title.restored = nil
        #expect(title.shown == "~/src")
    }

    @Test func clearingTheOverrideShowsTheRestoredTitle() {
        var title = SurfaceTitle(override: "Server", restored: "fix-login-bug", live: "zsh")
        title.override = nil
        #expect(title.shown == "fix-login-bug")
    }

    @Test func emptyOverrideAndRestoredTitleAreIgnored() {
        let title = SurfaceTitle(override: "", restored: "", live: "zsh")
        #expect(title.shown == "zsh")
    }

    @Test func fallbackOnlyWhenNothingIsShown() {
        var restored = SurfaceTitle(restored: "fix-login-bug")
        restored.fallBackIfEmpty()
        #expect(restored.shown == "fix-login-bug")

        var empty = SurfaceTitle()
        empty.fallBackIfEmpty()
        #expect(empty.shown == SurfaceTitle.fallback)
        #expect(empty.program == nil)

        empty.live = "zsh"
        #expect(empty.shown == "zsh")
    }
}
