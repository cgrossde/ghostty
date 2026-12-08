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
        let saved = ScrollbackSnapshot.toSave(restored: Self.restored(), interacted: false, now: Date()) {
            dumped = true
            return Data()
        }
        #expect(saved == Self.restored())
        #expect(!dumped)
    }

    @Test func untouchedRelaunchesAreStable() {
        var saved: ScrollbackSnapshot.Saved? = Self.restored()
        for _ in 0..<3 {
            saved = ScrollbackSnapshot.toSave(restored: saved, interacted: false, now: Date()) {
                Self.data("history\r\n── restored 14:02 ──\r\n$ ")
            }
        }
        #expect(saved == Self.restored())
    }

    @Test func touchedSplitKeepsHistoryWithoutDivider() {
        let now = Self.saveTime.addingTimeInterval(60)
        let saved = ScrollbackSnapshot.toSave(restored: Self.restored(), interacted: true, now: now) {
            Self.data("history\r\n── restored 14:02 ──\r\n$ ls\r\nfile\r\n$ ")
        }
        #expect(saved == .init(output: Self.data("history\r\n$ ls\r\nfile\r\n$ "), metadata: .init(savedAt: now)))
    }

    @Test func newSplitSavesItsDump() {
        let saved = ScrollbackSnapshot.toSave(restored: nil, interacted: false, now: Self.saveTime) {
            Self.data("$ ")
        }
        #expect(saved?.output == Self.data("$ "))
    }

    @Test func blankOutputSavesNothing() {
        let saved = ScrollbackSnapshot.toSave(restored: nil, interacted: false, now: Self.saveTime) {
            Self.data("\(Self.esc)[0m\r\n── restored ──\r\n  \r\n")
        }
        #expect(saved == nil)
    }
}
