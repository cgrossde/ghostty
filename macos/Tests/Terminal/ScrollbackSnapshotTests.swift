import Foundation
import Testing
@testable import Ghostty

struct ScrollbackSnapshotTests {
    private static let esc = "\u{1b}"

    private static func data(_ string: String) -> Data { Data(string.utf8) }

    private static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private static let saveTime = Date(timeIntervalSince1970: 1_796_738_520) // 2026-12-08 14:02 UTC

    // MARK: Divider

    @Test func dividerShowsTimeToday() {
        let now = Self.saveTime.addingTimeInterval(3600)
        #expect(ScrollbackSnapshot.dividerText(savedAt: Self.saveTime, now: now, calendar: Self.utc)
            == "── restored 14:02 ──")
    }

    @Test func dividerShowsDateOnOtherDays() {
        let now = Self.saveTime.addingTimeInterval(24 * 3600)
        #expect(ScrollbackSnapshot.dividerText(savedAt: Self.saveTime, now: now, calendar: Self.utc)
            == "── restored 2026-12-08 14:02 ──")
    }

    @Test func dividerWithoutTime() {
        #expect(ScrollbackSnapshot.dividerText(savedAt: nil) == "── restored ──")
    }

    @Test(arguments: [
        ("── restored ──", true),
        ("── restored 14:02 ──", true),
        ("── restored 2026-12-08 14:02 ──", true),
        ("  ── restored 14:02 ──  \r", true),
        ("$ echo ── restored ──", false),
        ("── restored ── and more", false),
        ("restored", false),
        ("", false),
    ])
    func recognisesDividers(line: String, expected: Bool) {
        #expect(ScrollbackSnapshot.isDivider(line) == expected)
    }

    @Test func stripsOldAndNewDividersKeepingEscapes() {
        let esc = Self.esc
        let input = "one\r\n\(esc)[2m── restored ──\(esc)[0m\r\ntwo\r\n── restored 2026-12-08 14:02 ──\r\nthree"
        let expected = "one\r\n\(esc)[2m\(esc)[0mtwo\r\nthree"
        #expect(ScrollbackSnapshot.stripDividers(Self.data(input)) == Self.data(expected))
    }

    @Test func stripsTrailingDivider() {
        let input = "one\n── restored 14:02 ──"
        #expect(ScrollbackSnapshot.stripDividers(Self.data(input)) == Self.data("one\n"))
    }

    @Test func leavesOutputWithoutDividersAlone() {
        let input = Self.data("a\r\n\(Self.esc)[31mb\(Self.esc)[0m\r\n\r\nc\n")
        #expect(ScrollbackSnapshot.stripDividers(input) == input)
    }

    // MARK: Metadata

    @Test func metadataRoundTrips() throws {
        let metadata = ScrollbackSnapshot.Metadata(savedAt: Self.saveTime)
        let encoded = try #require(ScrollbackSnapshot.encode(metadata))
        #expect(ScrollbackSnapshot.decode(encoded) == metadata)
    }

    @Test func metadataRejectsGarbage() {
        #expect(ScrollbackSnapshot.decode(Self.data("{}")) == nil)
        #expect(ScrollbackSnapshot.decode(Self.data("not json")) == nil)
    }

    // MARK: Saving

    private static func restored() -> ScrollbackSnapshot.Saved {
        .init(output: data("history"), metadata: .init(savedAt: saveTime))
    }

    @Test func untouchedSplitIsSavedAsRestored() {
        var dumped = false
        let saved = ScrollbackSnapshot.toSave(restored: Self.restored(), interacted: false, signaled: false, now: Date()) {
            dumped = true
            return Data()
        }
        #expect(saved == Self.restored())
        #expect(!dumped)
    }

    @Test func untouchedRelaunchesAreStable() {
        var saved: ScrollbackSnapshot.Saved? = Self.restored()
        for _ in 0..<3 {
            saved = ScrollbackSnapshot.toSave(restored: saved, interacted: false, signaled: false, now: Date()) {
                Self.data("history\r\n── restored 14:02 ──\r\n$ ")
            }
        }
        #expect(saved == Self.restored())
    }

    @Test func touchedSplitKeepsHistoryWithoutDivider() {
        let now = Self.saveTime.addingTimeInterval(60)
        let saved = ScrollbackSnapshot.toSave(restored: Self.restored(), interacted: true, signaled: false, now: now) {
            Self.data("history\r\n── restored 14:02 ──\r\n$ ls\r\nfile\r\n$ ")
        }
        #expect(saved == .init(output: Self.data("history\r\n$ ls\r\nfile\r\n$ "), metadata: .init(savedAt: now)))
    }

    @Test func newSplitSavesItsDump() {
        let saved = ScrollbackSnapshot.toSave(restored: nil, interacted: false, signaled: false, now: Self.saveTime) {
            Self.data("$ ")
        }
        #expect(saved?.output == Self.data("$ "))
    }

    // MARK: Resume offer

    private static let session = "0f8fad5b-d9cb-469f-a165-70867728950e"

    @Test func signaledAgentWithHintIsOffered() throws {
        let saved = ScrollbackSnapshot.toSave(restored: nil, interacted: false, signaled: true, now: Self.saveTime) {
            Self.data("> hi\r\n\r\n\(Self.esc)[2mclaude --resume \(Self.session)\(Self.esc)[0m\r\n")
        }
        let offer = try #require(saved?.metadata.resume)
        #expect(offer.tool == "claude")
        #expect(offer.command == "claude --resume \(Self.session)")
        #expect(offer.displayName == "Claude")
    }

    @Test func hintWithoutSignalIsNotOffered() {
        // e.g. the user /exit-ed Claude and left the split idle, or ran it over ssh.
        let saved = ScrollbackSnapshot.toSave(restored: nil, interacted: false, signaled: false, now: Self.saveTime) {
            Self.data("claude --resume \(Self.session)\r\n")
        }
        #expect(saved != nil)
        #expect(saved?.metadata.resume == nil)
    }

    @Test func offerIsCarriedOverWhenUntouched() {
        var restored = Self.restored()
        restored.metadata.resume = .init(tool: "omp", session: Self.session)
        let saved = ScrollbackSnapshot.toSave(restored: restored, interacted: false, signaled: false, now: Date()) {
            Data()
        }
        #expect(saved?.metadata.resume?.tool == "omp")
    }

    @Test func offerIsDroppedOnceTouched() {
        var restored = Self.restored()
        restored.metadata.resume = .init(tool: "claude", session: Self.session)
        let saved = ScrollbackSnapshot.toSave(restored: restored, interacted: true, signaled: false, now: Date()) {
            Self.data("history\r\n$ ls\r\n")
        }
        #expect(saved?.metadata.resume == nil)
    }

    @Test(arguments: [
        "claude --resume 0f8fad5b-d9cb-469f-a165-70867728950e",
        "omp --resume 0f8fad5b-d9cb-469f-a165-70867728950e",
    ])
    func parsesHints(line: String) {
        #expect(ScrollbackSnapshot.resumeOffer(in: Self.data("out\n\(line)\n\n"))?.command == line)
    }

    @Test(arguments: [
        "claude --worktree \"plugins\" --resume 0f8fad5b-d9cb-469f-a165-70867728950e",
        "claude --worktree 'plugins' --resume 0f8fad5b-d9cb-469f-a165-70867728950e",
        "claude --worktree plugins --resume 0f8fad5b-d9cb-469f-a165-70867728950e",
    ])
    func parsesWorktreeHints(line: String) {
        let offer = ScrollbackSnapshot.resumeOffer(in: Self.data("Resume this session with:\n\(line)\n"))
        #expect(offer?.worktree == "plugins")
        #expect(offer?.command == "claude --worktree plugins --resume 0f8fad5b-d9cb-469f-a165-70867728950e")
    }

    @Test(arguments: [
        "rm --resume 0f8fad5b-d9cb-469f-a165-70867728950e",
        "claude --resume not-a-uuid",
        "claude --resume 0f8fad5b-d9cb-469f-a165-70867728950e; rm -rf ~",
        "claude --continue 0f8fad5b-d9cb-469f-a165-70867728950e",
        "claude --resume {0f8fad5b-d9cb-469f-a165-70867728950e}",
        "claude --worktree \"a;rm\" --resume 0f8fad5b-d9cb-469f-a165-70867728950e",
        "claude --worktree $(id) --resume 0f8fad5b-d9cb-469f-a165-70867728950e",
        "claude --worktree -x --resume 0f8fad5b-d9cb-469f-a165-70867728950e",
        "claude --model x --resume 0f8fad5b-d9cb-469f-a165-70867728950e",
    ])
    func rejectsOtherLines(line: String) {
        #expect(ScrollbackSnapshot.resumeOffer(in: Self.data(line)) == nil)
    }

    @Test func parsesHintAfterKeptJobScreen() {
        // A dump with a job's last screen: history, screen and exit output
        // joined by style and link resets (core: termio/scrollback.zig).
        let reset = "\u{1b}[0m\u{1b}]8;;\u{1b}\\\r\n"
        let text = "% claude" + reset
            + "\u{1b}[1m╭─ Claude\u{1b}[0m\r\n│ \u{1b}]8;;https://x\u{1b}\\link\u{1b}]8;;\u{1b}\\" + reset
            + "Resume this session with:\r\nclaude --resume \(Self.session)"
        #expect(ScrollbackSnapshot.resumeOffer(in: Self.data(text))?.session == Self.session)
    }

    @Test func hintFollowedByOutputIsIgnored() {
        let text = "claude --resume \(Self.session)\n$ echo hi\nhi\n"
        #expect(ScrollbackSnapshot.resumeOffer(in: Self.data(text)) == nil)
    }

    @Test func metadataWithOfferRoundTrips() throws {
        let metadata = ScrollbackSnapshot.Metadata(
            savedAt: Self.saveTime,
            resume: .init(tool: "claude", session: Self.session)
        )
        let encoded = try #require(ScrollbackSnapshot.encode(metadata))
        #expect(ScrollbackSnapshot.decode(encoded) == metadata)
        #expect(String(decoding: encoded, as: UTF8.self) ==
            #"{"resume":{"session":"\#(Self.session)","tool":"claude"},"savedAt":"2026-12-08T14:02:00Z"}"#)
    }

    @Test func decodingRejectsUnsafeOffers() {
        let json = #"{"resume":{"session":"x; rm -rf ~","tool":"claude"},"savedAt":"2026-12-08T14:02:00Z"}"#
        #expect(ScrollbackSnapshot.decode(Self.data(json)) == nil)
        let tool = #"{"resume":{"session":"0f8fad5b-d9cb-469f-a165-70867728950e","tool":"sh"},"savedAt":"2026-12-08T14:02:00Z"}"#
        #expect(ScrollbackSnapshot.decode(Self.data(tool)) == nil)
    }

    @Test func metadataWithoutOfferDecodes() {
        let json = #"{"savedAt":"2026-12-08T14:02:00Z"}"#
        #expect(ScrollbackSnapshot.decode(Self.data(json)) == .init(savedAt: Self.saveTime))
    }

    // MARK: Title

    @Test func titleIsCarriedOverWhenUntouched() {
        var restored = Self.restored()
        restored.metadata.title = "fix-login-bug"
        let saved = ScrollbackSnapshot.toSave(
            restored: restored, interacted: false, signaled: false, title: "zsh", now: Date()
        ) { Data() }
        #expect(saved?.metadata.title == "fix-login-bug")
    }

    @Test func touchedSplitSavesTheProgramTitle() {
        var restored = Self.restored()
        restored.metadata.title = "fix-login-bug"
        let saved = ScrollbackSnapshot.toSave(
            restored: restored, interacted: true, signaled: false, title: "~/src", now: Date()
        ) { Self.data("history\r\n$ ") }
        #expect(saved?.metadata.title == "~/src")
    }

    @Test(arguments: [nil, ""] as [String?])
    func missingTitleIsNotSaved(title: String?) {
        let saved = ScrollbackSnapshot.toSave(
            restored: nil, interacted: false, signaled: false, title: title, now: Self.saveTime
        ) { Self.data("$ ") }
        #expect(saved != nil)
        #expect(saved?.metadata.title == nil)
    }

    @Test func metadataWithTitleRoundTrips() throws {
        let metadata = ScrollbackSnapshot.Metadata(savedAt: Self.saveTime, title: "✳ fix-login-bug")
        let encoded = try #require(ScrollbackSnapshot.encode(metadata))
        #expect(ScrollbackSnapshot.decode(encoded) == metadata)
    }

    @Test func blankOutputSavesNothing() {
        let saved = ScrollbackSnapshot.toSave(restored: nil, interacted: false, signaled: false, now: Self.saveTime) {
            Self.data("\(Self.esc)[0m\r\n── restored ──\r\n  \r\n")
        }
        #expect(saved == nil)
    }
}
