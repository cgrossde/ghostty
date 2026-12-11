import Testing
@testable import Ghostty

struct QuickTerminalAutoHideTests {
    private typealias Policy = QuickTerminalAutoHidePolicy

    // MARK: Dock focus

    @Test func dockIsFrontmost() {
        #expect(Policy.dockHasFocus(frontmostBundleID: "com.apple.dock", appIsActive: false, hasOtherKeyWindow: false))
    }

    @Test func activeWithoutKeyWindowMeansDock() {
        #expect(Policy.dockHasFocus(frontmostBundleID: "com.mitchellh.ghostty", appIsActive: true, hasOtherKeyWindow: false))
    }

    @Test func anotherOfOurWindowsIsNotDock() {
        #expect(!Policy.dockHasFocus(frontmostBundleID: "com.mitchellh.ghostty", appIsActive: true, hasOtherKeyWindow: true))
    }

    @Test func anotherAppIsNotDock() {
        #expect(!Policy.dockHasFocus(frontmostBundleID: "com.apple.finder", appIsActive: false, hasOtherKeyWindow: false))
    }

    // MARK: Resign key

    @Test func resignWithButtonHeldWaitsForRelease() {
        #expect(Policy.onResignKey(buttonsPressed: true, dockHasFocus: false) == .wait(.mouseRelease))
        #expect(Policy.onResignKey(buttonsPressed: true, dockHasFocus: true) == .wait(.mouseRelease))
    }

    @Test func resignToDockWaitsForDismissal() {
        #expect(Policy.onResignKey(buttonsPressed: false, dockHasFocus: true) == .wait(.dockDismissal))
    }

    @Test func resignOtherwiseHides() {
        #expect(Policy.onResignKey(buttonsPressed: false, dockHasFocus: false) == .hide)
    }

    // MARK: Mouse release

    @Test func dropKeeps() {
        #expect(Policy.onMouseRelease(dropped: true, insideWindow: false, dockHasFocus: false) == .keep)
    }

    @Test func releaseOverUsKeeps() {
        #expect(Policy.onMouseRelease(dropped: false, insideWindow: true, dockHasFocus: false) == .keep)
    }

    @Test func releaseElsewhereHides() {
        #expect(Policy.onMouseRelease(dropped: false, insideWindow: false, dockHasFocus: false) == .hide)
    }

    @Test func releaseOnDockWaitsForDismissal() {
        #expect(Policy.onMouseRelease(dropped: false, insideWindow: false, dockHasFocus: true) == .wait(.dockDismissal))
    }

    // MARK: While the Dock has focus

    @Test func clickOutsideDecidesOnRelease() {
        #expect(Policy.onMouseDown(insideWindow: false) == .wait(.mouseRelease))
    }

    @Test func clickInsideKeepsWaiting() {
        #expect(Policy.onMouseDown(insideWindow: true) == nil)
    }

    @Test(arguments: ["com.apple.dock", "com.mitchellh.ghostty"])
    func dockOrOurActivationKeepsWaiting(bundleID: String) {
        #expect(Policy.onAppActivated(bundleID: bundleID, ourBundleID: "com.mitchellh.ghostty", buttonsPressed: false) == nil)
    }

    @Test func otherAppActivationHides() {
        #expect(Policy.onAppActivated(bundleID: "com.apple.Safari", ourBundleID: "com.mitchellh.ghostty", buttonsPressed: false) == .hide)
        #expect(Policy.onAppActivated(bundleID: nil, ourBundleID: "com.mitchellh.ghostty", buttonsPressed: false) == .hide)
    }

    @Test func activationDuringPressWaitsForRelease() {
        #expect(Policy.onAppActivated(bundleID: "com.apple.finder", ourBundleID: "com.mitchellh.ghostty", buttonsPressed: true) == .wait(.mouseRelease))
    }
}
