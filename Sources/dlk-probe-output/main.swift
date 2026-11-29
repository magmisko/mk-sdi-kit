import DeckLinkKitCore
import Foundation

// dlk-probe-output: one real output on a card, with a simple pattern whose brightness steps with the frame number. Run it by hand,
// at the card. It never stores anything in the Desktop Video preferences and picks its device by PersistentID only.
// (MK Wall's own mkwall-probe-output is the same engine with the frame-marker strip and colour patches of its M0 loopback.)

let fourCCBGRA: UInt32 = 0x4247_5241
let fourCC2vuy: UInt32 = 0x3276_7579

let usage = """
    dlk-probe-output --device <persistentID hex> [options]
      --device <hex>          PersistentID of the output device, e.g. 0x12345678 (required; no name, no index)
      --mode <FourCC>         display mode, default Hp50 (1080p50)
      --pixel BGRA|2vuy       pixel format of the scheduled frames, default BGRA
      --connection sdi|hdmi   output connector, default sdi
      --level a|b|keep        SDI Level A or B on the HELD configuration, default keep
      --idle-held black|lastframe|keep   idle behaviour on the HELD configuration (never stored), default keep
      --seconds <n>           run time before the --end action, default 20
      --end quit|exit|wait-for-kill      default quit
      --seq-start <n>         first frame number, default 1
      --allow-busy            go on although the device reports playback busy (two-processes experiment only)
    Logs JSON lines on standard output; the first line carries the PID.
    exit status: 0 done, 2 wrong usage, 3 setup watchdog, 4 MK Studio running, 5 device busy, 6 device missing / refused, 7 other
    """

func usageFail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("dlk-probe-output: \(message)\n\(usage)\n".utf8))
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

func parseHex(_ text: String) -> Int64? {
    let digits = text.lowercased().hasPrefix("0x") ? String(text.dropFirst(2)) : text
    return Int64(digits, radix: 16)
}

/// Fills the frame with a grey that steps with the frame number (8 steps), so a monitor or a capture sees the frames change.
let fill: DLKProbeFillFunc = { _, seq, _, bytes, width, height, rowBytes, pixelFormat in
    guard let bytes else { return }
    let level = UInt8(32 + (seq % 8) * 24)
    let base = bytes.assumingMemoryBound(to: UInt8.self)
    for y in 0..<Int(height) {
        let row = base + y * Int(rowBytes)
        if pixelFormat == 0x3276_7579 {  // 2vuy: Cb Y Cr Y
            for x in stride(from: 0, to: Int(width) * 2, by: 4) {
                row[x] = 128; row[x + 1] = level; row[x + 2] = 128; row[x + 3] = level
            }
        } else {  // BGRA
            for x in stride(from: 0, to: Int(width) * 4, by: 4) {
                row[x] = level; row[x + 1] = level; row[x + 2] = level; row[x + 3] = 255
            }
        }
    }
}

if CommandLine.arguments.dropFirst().contains("--self-test-callback-thread") {
    _ = DLKProbeOutputSelfTestFill(fill, nil)
    print("callback-thread: OK")
    exit(0)
}

var options = DLKProbeOutputOptions(persistentID: -1, mode: parseFourCC("Hp50", "--mode"), pixelFormat: fourCCBGRA,
                                    connection: 1, level: -1, idle: -1, seconds: 20,
                                    end: Int32(DLK_PROBE_END_QUIT), allowBusy: 0, seqStart: 1)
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
        guard let id = parseHex(next(name)), id > 0 else { usageFail("--device needs a PersistentID in hex") }
        options.persistentID = id
    case "--mode":
        options.mode = parseFourCC(next(name), name)
    case "--pixel":
        switch next(name) {
        case "BGRA": options.pixelFormat = fourCCBGRA
        case "2vuy": options.pixelFormat = fourCC2vuy
        default: usageFail("--pixel is BGRA or 2vuy")
        }
    case "--connection":
        switch next(name) {
        case "sdi": options.connection = 1
        case "hdmi": options.connection = 2
        default: usageFail("--connection is sdi or hdmi")
        }
    case "--level":
        switch next(name) {
        case "a": options.level = 1
        case "b": options.level = 0
        case "keep": options.level = -1
        default: usageFail("--level is a, b or keep")
        }
    case "--idle-held":
        switch next(name) {
        case "black": options.idle = 0
        case "lastframe": options.idle = 1
        case "keep": options.idle = -1
        default: usageFail("--idle-held is black, lastframe or keep")
        }
    case "--seconds":
        guard let seconds = parseSeconds(next(name)) else {
            usageFail("--seconds needs a finite number above 0 and up to \(Int(maximumSeconds))")
        }
        options.seconds = seconds
    case "--end":
        switch next(name) {
        case "quit": options.end = Int32(DLK_PROBE_END_QUIT)
        case "exit": options.end = Int32(DLK_PROBE_END_EXIT)
        case "wait-for-kill": options.end = Int32(DLK_PROBE_END_WAIT_FOR_KILL)
        default: usageFail("--end is quit, exit or wait-for-kill")
        }
    case "--seq-start":
        guard let start = UInt32(next(name)) else { usageFail("--seq-start needs a number") }
        options.seqStart = start
    case "--allow-busy":
        options.allowBusy = 1
    default:
        usageFail("unknown option \(name)")
    }
}
guard options.persistentID > 0 else { usageFail("--device is required") }

let status = DLKProbeOutputRun(&options, fill, nil)
exit(status)
