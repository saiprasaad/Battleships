import Foundation
import Testing

/// What a filmstrip wrote to standard error, as the timeline tells it (`LogDigest`).
@Suite("Log digest")
struct LogDigestTests {
    private static let log = """
    2026-12-25 17:20:04.123456+0000 Battleships[1234:56789] [Invalid Configuration] Invalid frame dimension (negative or non-finite).
    2026-12-25 17:20:04.163456+0000 Battleships[1234:56789] [Invalid Configuration] Invalid frame dimension (negative or non-finite).
    2026-12-25 17:20:04.200000+0000 Battleships[1234:56790] [Layout] View 0x10a3f5e00 took 12 passes

    ◇ Test run started.
    2026-12-25 17:20:04.300000+0000 Battleships[1234:56790] [Layout] View 0x10a3f6f80 took 3 passes
    2026-12-25 17:20:05.000000+0000 Battleships[1234:56789] [Invalid Configuration] Invalid frame dimension (negative or non-finite).
    """

    @Test func oneComplaintIsOneKindHoweverOftenItCame() {
        let kinds = LogDigest.kinds(of: Self.log)
        #expect(kinds.map(\.count) == [3, 2, 1])
        #expect(kinds.map(\.line) == [
            "[Invalid Configuration] Invalid frame dimension (negative or non-finite).",
            "[Layout] View # took # passes",
            "◇ Test run started.",
        ])
    }

    @Test func theTimelineGetsTheCountThenEachKind() {
        let expected = [
            "  log battle-miss lines=6 kinds=3",
            "    x3 [Invalid Configuration] Invalid frame dimension (negative or non-finite).",
            "    x2 [Layout] View # took # passes",
            "    x1 ◇ Test run started.",
            "",
        ]
        #expect(LogDigest.describe(Self.log, in: "battle-miss") == expected.joined(separator: "\n"))
        #expect(LogDigest.describe("", in: "lobby") == "  log lobby lines=0 kinds=0\n")
    }

    @Test func onlyTheMostFrequentKindsAreListed() {
        // Twelve different complaints, the later ones made more often.
        let text = (1...12).flatMap { kind in
            Array(repeating: "complaint \(String(UnicodeScalar(UInt8(96 + kind))))", count: kind)
        }.joined(separator: "\n")
        let lines = LogDigest.describe(text, in: "lobby").split(separator: "\n").map(String.init)
        #expect(lines.count == LogDigest.limit + 2)
        #expect(lines.first == "  log lobby lines=78 kinds=12")
        #expect(lines[1] == "    x12 complaint l")
        #expect(lines.last == "    … and \(12 - LogDigest.limit) more kinds")
    }

    @Test func aLineThatOnlyLooksStampedIsKeptWhole() {
        #expect(LogDigest.message(of: "3 errors] found") == "3 errors] found")
        #expect(LogDigest.message(of: "plain words") == "plain words")
        #expect(LogDigest.blanked("at 0x1f00 after 12.5s, pass 3") == "at # after #.#s, pass #")
    }
}
