import Foundation

/// The memory layout of a `v210` picture (`bmdFormat10BitYUV`, `kCVPixelFormatType_422YpCbCr10`), T27.
///
/// Six pixels are packed in 16 bytes, as four little-endian 32-bit words of three 10-bit values each (bits 0-9, 10-19, 20-29;
/// bits 30-31 are zero):
///
///     word 0: Cb0  Y0  Cr0
///     word 1: Y1   Cb1 Y2
///     word 2: Cr1  Y3  Cb2
///     word 3: Y4   Cr2 Y5
///
/// Pixels 2n and 2n+1 share Cb n and Cr n (4:2:2). A row has `ceil(width / 6)` such groups and is padded to a multiple of 128
/// bytes (the DeckLink rule: `((width + 47) / 48) * 128`), so 1920 pixels are exactly 320 groups = 5120 bytes and 64 pixels are
/// 11 groups = 176 bytes padded to 256.
public enum V210Layout {
    /// `'v210'`, as the slot headers carry it (`kCVPixelFormatType_422YpCbCr10`).
    public static let fourCC: UInt32 = 0x7632_3130
    public static let pixelsPerGroup = 6
    public static let bytesPerGroup = 16
    public static let rowAlignment = 128

    /// 16-byte groups in one row of `width` pixels.
    public static func groups(width: Int) -> Int { (width + pixelsPerGroup - 1) / pixelsPerGroup }

    /// Bytes of the picture in one row, without the padding.
    public static func activeRowBytes(width: Int) -> Int { groups(width: width) * bytesPerGroup }

    /// Bytes per row including the padding to a multiple of 128.
    public static func rowBytes(width: Int) -> Int {
        (activeRowBytes(width: width) + rowAlignment - 1) / rowAlignment * rowAlignment
    }
}
