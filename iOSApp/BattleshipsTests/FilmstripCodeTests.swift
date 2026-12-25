import Testing

/// The row of cells on a filmstrip's cards, which `Tools/filmstrip_sheets.py` reads back out of
/// CI's video: the two have to agree on it cell for cell.
@Suite("Filmstrip card numbers")
struct FilmstripCodeTests {
    @Test func aRowSpellsItsNumberBetweenAWhiteCellAndABlackOne() {
        // 77 is 1001101: four ones, so the parity cell is white to make them five.
        #expect(FilmstripCode.cells(for: 77) == [true, true, false, false, true, true, false, true, true, false])
        // 1 is 0000001: one white cell already, so the parity cell stays black.
        #expect(FilmstripCode.cells(for: 1) == [true, false, false, false, false, false, false, true, false, false])
        // 127 is all ones: seven of them, odd as it is.
        #expect(FilmstripCode.cells(for: 127) == [true, true, true, true, true, true, true, true, false, false])
    }

    @Test func everyRowHasAnOddNumberOfWhiteCellsBetweenItsEnds() throws {
        for number in FilmstripCode.numbers {
            let cells = try #require(FilmstripCode.cells(for: number))
            #expect(cells.count == 10)
            #expect(cells.first == true)
            #expect(cells.last == false)
            #expect(!cells[1...8].filter { $0 }.count.isMultiple(of: 2), "\(number)")
        }
    }

    /// One cell misread is never another number's row: the parity cell sees to it.
    @Test func noTwoRowsDifferInOneCellOnly() throws {
        let rows = try FilmstripCode.numbers.map { try #require(FilmstripCode.cells(for: $0)) }
        var fewest = Int.max
        for (index, row) in rows.enumerated() {
            for other in rows[(index + 1)...] {
                fewest = min(fewest, zip(row, other).filter { $0 != $1 }.count)
            }
        }
        #expect(fewest == 2)
    }

    @Test func aNumberNoCardCanCarryHasNoRow() {
        #expect(FilmstripCode.cells(for: 0) == nil)
        #expect(FilmstripCode.cells(for: 128) == nil)
        #expect(FilmstripCode.cells(for: -3) == nil)
    }
}
