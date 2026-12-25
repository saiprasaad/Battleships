/// The number a filmstrip's two cards carry, so that the strip can be found in CI's video of the
/// simulator by its own cards, wherever the recording has put them.
///
/// When a card appears in the video does not say which strip it belongs to. The recording does not
/// keep time with the clock: it has left out more than a minute at a stretch (eleven strips, once),
/// with everything after that stretch as much earlier in the video as was left out, so strips
/// lined up by the clock came out as frames of other strips. `Tools/filmstrip_sheets.py` reads the
/// number back from the row of cells described here, and needs nothing else to know a card.
///
/// The row is ten equal cells across the whole width of the card, from 36% to 42% of its height:
/// a white cell, the number's seven bits from the highest down (white for a one), a parity cell
/// that is white when that leaves an odd number of white cells among those eight, and a black cell.
/// The cells at the two ends show the reader what white and black look like in this video.
enum FilmstripCode {
    /// The numbers a card can carry.
    static let numbers = 1...127
    /// Where the row sits on the card, as fractions of its height.
    static let top = 0.36
    static let bottom = 0.42

    /// The row for `number`, left to right, `true` for a white cell; nil for a number no card can
    /// carry.
    static func cells(for number: Int) -> [Bool]? {
        guard numbers.contains(number) else { return nil }
        let bits = (0..<7).reversed().map { (number >> $0) & 1 == 1 }
        let parity = bits.filter { $0 }.count.isMultiple(of: 2)
        return [true] + bits + [parity, false]
    }
}
