import DeckLinkKit
import Foundation

// dlk-readback: counts the distinct luma codes in the top and bottom halves of a captured frame (the Recorder loop read-back of a split
// ramp). Reads one raw frame file as the card delivered it.
//   dlk-readback <frame.raw> [--format v210|2vuy] [--width 1920] [--height 1080] [--row-bytes N]
// v210 defaults: row bytes 5120 for 1920 pixels. 2vuy defaults: row bytes width * 2.

var arguments = Array(CommandLine.arguments.dropFirst())
var format = "v210"
var width = 1920
var height = 1080
var rowBytes: Int?
var path: String?

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("dlk-readback: \(message)\nusage: dlk-readback <frame.raw> [--format v210|2vuy] [--width 1920] [--height 1080] [--row-bytes N]\n".utf8))
    exit(2)
}

while !arguments.isEmpty {
    let argument = arguments.removeFirst()
    func value() -> Int {
        guard !arguments.isEmpty, let number = Int(arguments.removeFirst()), number > 0 else { fail("\(argument) needs a positive number") }
        return number
    }
    switch argument {
    case "--format":
        guard !arguments.isEmpty else { fail("--format needs v210 or 2vuy") }
        format = arguments.removeFirst()
        guard format == "v210" || format == "2vuy" else { fail("--format is v210 or 2vuy") }
    case "--width": width = value()
    case "--height": height = value()
    case "--row-bytes": rowBytes = value()
    default:
        if path == nil { path = argument } else { fail("unexpected argument \(argument)") }
    }
}
guard let path else { fail("no frame file given") }
guard let data = FileManager.default.contents(atPath: path) else { fail("cannot read \(path)") }

let report: (top: CodeReadback.Band, bottom: CodeReadback.Band) = data.withUnsafeBytes { bytes in
    if format == "v210" {
        return CodeReadback.splitRamp(v210: bytes, width: width, height: height, rowBytes: rowBytes ?? V210Layout.rowBytes(width: width))
    }
    return CodeReadback.splitRamp2vuy(bytes, width: width, height: height, rowBytes: rowBytes ?? width * 2)
}
for (name, band) in [("top", report.top), ("bottom", report.bottom)] {
    print("\(name): \(band.distinct) distinct Y codes, range \(band.minimum)-\(band.maximum), multiples of 4: \(band.multiplesOfFour)")
}
