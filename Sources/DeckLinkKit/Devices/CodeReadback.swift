import Foundation

// The Recorder loop read-back: counts the distinct luma codes of a captured frame, so that a split ramp (877 / 220 codes through the
// loop on 2026-11-12) proves what the card really sent, not what the app asked for. Pure: a buffer in, numbers out.

public enum CodeReadback {
    public enum Mutation: Sendable { case none, readsChromaAsLuma }
    /// NEGATIVE CONTROL for the checks only.
    nonisolated(unsafe) public static var mutation: Mutation = .none

    public struct Band: Equatable, Sendable {
        public var distinct: Int
        public var minimum: Int
        public var maximum: Int
        /// Codes that are multiples of 4: 8-bit content stored in 10 bits has only these.
        public var multiplesOfFour: Int
    }

    /// The luma (Y) codes of rows `rows` of a v210 frame: every 16 bytes are four little-endian 32-bit words of three 10-bit components
    /// (Cb0 Y0 Cr0 Y1 Cb2 Y2 Cr2 Y3 Cb4 Y4 Cr4 Y5); Y is every second component.
    public static func lumaCodesV210(_ data: UnsafeRawBufferPointer, width: Int, rowBytes: Int, rows: Range<Int>) -> Set<Int> {
        var codes = Set<Int>()
        let groups = width / 6
        for y in rows {
            let rowStart = y * rowBytes
            guard rowStart + groups * 16 <= data.count else { break }
            var component = 0
            var luma = 0
            for word in 0..<(groups * 4) {
                let value = data.loadUnaligned(fromByteOffset: rowStart + word * 4, as: UInt32.self).littleEndian
                for part in 0..<3 {
                    if component % 2 == (mutation == .readsChromaAsLuma ? 0 : 1), luma < width {
                        codes.insert(Int((value >> UInt32(10 * part)) & 0x3FF))
                        luma += 1
                    }
                    component += 1
                }
            }
        }
        return codes
    }

    /// The luma (Y) codes of rows `rows` of a 2vuy frame (Cb Y Cr Y): every second byte.
    public static func lumaCodes2vuy(_ data: UnsafeRawBufferPointer, width: Int, rowBytes: Int, rows: Range<Int>) -> Set<Int> {
        var codes = Set<Int>()
        for y in rows {
            let rowStart = y * rowBytes
            guard rowStart + width * 2 <= data.count else { break }
            for x in 0..<width { codes.insert(Int(data[rowStart + x * 2 + 1])) }
        }
        return codes
    }

    public static func band(_ codes: Set<Int>) -> Band {
        Band(distinct: codes.count, minimum: codes.min() ?? 0, maximum: codes.max() ?? 0, multiplesOfFour: codes.filter { $0 % 4 == 0 }.count)
    }

    /// The top and bottom halves of a split-ramp frame, away from the label rows (1/8 to 3/8 and 5/8 to 7/8 of the height).
    public static func splitRamp(v210 data: UnsafeRawBufferPointer, width: Int, height: Int, rowBytes: Int) -> (top: Band, bottom: Band) {
        (band(lumaCodesV210(data, width: width, rowBytes: rowBytes, rows: (height / 8)..<(3 * height / 8))),
         band(lumaCodesV210(data, width: width, rowBytes: rowBytes, rows: (5 * height / 8)..<(7 * height / 8))))
    }

    public static func splitRamp2vuy(_ data: UnsafeRawBufferPointer, width: Int, height: Int, rowBytes: Int) -> (top: Band, bottom: Band) {
        (band(lumaCodes2vuy(data, width: width, rowBytes: rowBytes, rows: (height / 8)..<(3 * height / 8))),
         band(lumaCodes2vuy(data, width: width, rowBytes: rowBytes, rows: (5 * height / 8)..<(7 * height / 8))))
    }
}
