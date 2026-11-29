import DeckLinkKitCore
import Foundation

// dlk-probe-capture: one real input on a card; one JSON line per frame (format, signal) to a file. Run it by hand, at the card. It picks its
// device by PersistentID only. It reads no frame markers (MK Wall's own mkwall-probe-capture is the same engine with the marker and
// patch analysis of its M0 loopback); every frame reports "marker": -1.

let fourCCBGRA: UInt32 = 0x4247_5241
let fourCC2vuy: UInt32 = 0x3276_7579
let fourCCv210: UInt32 = 0x7632_3130

let usage = """
    dlk-probe-capture --device <persistentID hex> --out <file> [options]
      --device <hex>          PersistentID of the input device (required; no name, no index)
      --out <file>            JSON lines, one per frame (required)
      --connection sdi|hdmi   input connector, default sdi
      --pixel 2vuy|v210|BGRA  pixel format, default 2vuy
      --seconds <n>           run time, default 30
      --initial-mode <FourCC> mode to start with before format detection takes over, default Hp50
      --audio                 also capture the embedded audio (2 channels, 48 kHz, 32-bit)
      --dump-dir <dir>        write the raw captured frames with a JSON sidecar each
      --dump-every <N>        dump every Nth frame, default 50
      --dump-max <M>          dump at most M frames, default 10
      --no-rearm              do not re-arm an input that does not lock
    exit status: 0 done, 2 wrong usage, 3 setup watchdog, 4 MK Studio running, 5 device busy, 6 device missing / refused, 7 other
    """

func usageFail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("dlk-probe-capture: \(message)\n\(usage)\n".utf8))
    exit(2)
}

/// A time in seconds above 0, finite and at most seven days (the same limits as ProbeNumber in DeckLinkKitProbes, which this tool does not
/// link). `inf` and `nan` never end a run, and `1e100` traps when it is turned into a count.
let maximumSeconds = 604_800.0
func parseSeconds(_ text: String) -> Double? {
    guard let value = Double(text), value.isFinite, value > 0, value <= maximumSeconds else { return nil }
    return value
}

func parseFourCC(_ text: String, _ option: String) -> UInt32 {
    let bytes = Array(text.utf8)
    guard bytes.count == 4 else { usageFail("\(option) needs a four-character code, got \(text)") }
    return bytes.reduce(0) { ($0 << 8) | UInt32($1) }
}

/// No analysis: no marker, no patches.
let analyse: DLKProbeAnalyseFunc = { _, _, _, _, _, _, marker, _ in
    marker?.pointee = -1
    return 0
}

if CommandLine.arguments.dropFirst().contains("--self-test-callback-thread") {
    _ = DLKProbeCaptureSelfTestAnalyse(analyse, nil)
    print("callback-thread: OK")
    exit(0)
}

var persistentID: Int64 = -1
var connection: Int32 = 1
var pixelFormat = fourCC2vuy
var seconds = 30.0
var outPath: String?
var initialMode = parseFourCC("Hp50", "--initial-mode")
var captureAudio: Int32 = 0
var dumpDir: String?
var dumpEvery: Int32 = 50
var dumpMax: Int32 = 10
var noRearm: Int32 = 0
var arguments = Array(CommandLine.arguments.dropFirst())

@MainActor func next(_ name: String) -> String {
    guard !arguments.isEmpty else { usageFail("\(name) needs a value") }
    return arguments.removeFirst()
}

while !arguments.isEmpty {
    let name = arguments.removeFirst()
    switch name {
    case "--help", "-h":
        print(usage)
        exit(0)
    case "--device":
        let text = next(name).lowercased()
        let digits = text.hasPrefix("0x") ? String(text.dropFirst(2)) : text
        guard let id = Int64(digits, radix: 16), id > 0 else { usageFail("--device needs a PersistentID in hex") }
        persistentID = id
    case "--connection":
        switch next(name) {
        case "sdi": connection = 1
        case "hdmi": connection = 2
        default: usageFail("--connection is sdi or hdmi")
        }
    case "--pixel":
        switch next(name) {
        case "2vuy": pixelFormat = fourCC2vuy
        case "v210": pixelFormat = fourCCv210
        case "BGRA": pixelFormat = fourCCBGRA
        default: usageFail("--pixel is 2vuy, v210 or BGRA")
        }
    case "--seconds":
        guard let value = parseSeconds(next(name)) else {
            usageFail("--seconds needs a finite number above 0 and up to \(Int(maximumSeconds))")
        }
        seconds = value
    case "--out":
        outPath = next(name)
    case "--dump-dir":
        dumpDir = next(name)
    case "--dump-every":
        guard let value = Int32(next(name)), value > 0 else { usageFail("--dump-every needs a positive whole number") }
        dumpEvery = value
    case "--dump-max":
        guard let value = Int32(next(name)), value > 0 else { usageFail("--dump-max needs a positive whole number") }
        dumpMax = value
    case "--initial-mode":
        initialMode = parseFourCC(next(name), name)
    case "--audio":
        captureAudio = 1
    case "--no-rearm":
        noRearm = 1
    default:
        usageFail("unknown option \(name)")
    }
}
guard persistentID > 0 else { usageFail("--device is required") }
guard let outPath else { usageFail("--out is required") }

let status: Int32 = outPath.withCString { path in
    (dumpDir ?? "").withCString { dumpPath in
        var options = DLKProbeCaptureOptions(persistentID: persistentID, connection: connection, pixelFormat: pixelFormat,
                                             initialMode: initialMode, seconds: seconds, outPath: path, audio: captureAudio,
                                             dumpDir: dumpDir == nil ? nil : dumpPath, dumpEvery: dumpEvery, dumpMax: dumpMax,
                                             noRearm: noRearm)
        return DLKProbeCaptureRun(&options, analyse, nil)
    }
}
exit(status)
