import DeckLinkKit
import DeckLinkKitProbes
import Foundation

// dlk-probe-keyer (v0.2.0): fill + key on a real card through the kit's own OutputSession and OutputGuard. Run it by hand, at the card,
// with the device's key and fill into a keyer (an ATEM downstream key with Pre Multiplied Key on). Nothing is stored in the Desktop Video
// preferences; the device is chosen by PersistentID only. The engine is DeckLinkKitProbes.KeyerProbe, checked over the fake SDK.

let usage = """
    dlk-probe-keyer --list                 the attached devices, their PersistentID and whether they key (read-only)
    dlk-probe-keyer --device <persistentID hex> [options]
      --device <hex>          PersistentID of the output device, e.g. 0x12345678 (required; no name, no index)
      --mode <FourCC>         display mode, default Hp50 (1080p50); BGRA, and it must be keyable on the device
      --level <0-255>         keyer level on air, default 255
      --seconds <n>           run time, default 20 (a replug adds time so the run ends on air)
      --level-steps           change the level live to 128 at 20 % of the run and back at 35 %
      --stall-after <s>       stop scheduling after s seconds: the card runs dry, the watchdog reports a stall, one re-open follows
                              (the device stays plugged in) and the key must come back with no operator action
      --disable-on-air        disableKeyer() at 80 % of the run; its result is logged
      --no-keyer              no keyer at all, for a card that cannot key (UltraStudio Monitor 3G): proves the session, the stall
                              re-open and a replug on it; not with --level, --level-steps or --disable-on-air
      --replug-wait <s>       after a re-open that fails because the device is gone (a cable pull): how long to wait for it to go
                              and to come back, each, default 60
    The picture: the top half is white with alpha ramping from 0 (left) to 255 (right); the bottom half is transparent with an orange
    box that moves while frames are completed. Premultiplied BGRA.
    Logs one JSON line per event on standard output (start, device, on-air, status each second, keyer-level, stall-injected, stall,
    reopen, recovered, device-removed, device-gone, waiting, replugged, keyer-disabled, step-failed, summary).
    exit status: 0 every requested step worked, 2 wrong usage, 4 MK Studio running, 6 device missing or refused (output, mode or
    keyer), 7 other error, 8 a step failed (see the step-failed lines)
    """

func usageFail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("dlk-probe-keyer: \(message)\n\(usage)\n".utf8))
    exit(2)
}

func parseHex(_ text: String) -> Int64? {
    let digits = text.lowercased().hasPrefix("0x") ? String(text.dropFirst(2)) : text
    return Int64(digits, radix: 16)
}

/// The author's setup: MK Studio owns the card while it runs. Only asks; never signals anything.
func mkStudioRunning() -> Bool {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
    task.arguments = ["-x", "MK Studio"]
    task.standardOutput = FileHandle.nullDevice
    task.standardError = FileHandle.nullDevice
    do { try task.run() } catch { return false }
    task.waitUntilExit()
    return task.terminationStatus == 0
}

var persistentID: Int64?
var options = KeyerProbeOptions(device: DeviceID(persistentID: 0))
var arguments = Array(CommandLine.arguments.dropFirst())
var levelGiven = false

func next(_ name: String) -> String {
    guard !arguments.isEmpty else { usageFail("\(name) needs a value") }
    return arguments.removeFirst()
}

while !arguments.isEmpty {
    let name = arguments.removeFirst()
    switch name {
    case "--help", "-h":
        print(usage)
        exit(0)
    case "--list":
        let devices = RealOutputBackendFactory.shared.attachedDevices()
        if devices.isEmpty { print("no Blackmagic device attached (or Desktop Video is not installed)") }
        for device in devices {
            let keyable = device.outputModes.filter { ($0.keyingPixelFormats.values.contains { $0.contains("BGRA") }) }.map(\.fourCC)
            print(String(format: "0x%llX", device.ref.persistentID), "\(device.ref.modelName)",
                  "| external keying: \(device.supportsExternalKeying ? "yes" : "no")",
                  "| keyable BGRA modes: \(keyable.isEmpty ? "none" : keyable.joined(separator: " "))")
        }
        exit(0)
    case "--device":
        guard let id = parseHex(next(name)), id > 0 else { usageFail("--device needs a PersistentID in hex") }
        persistentID = id
    case "--mode":
        let text = next(name)
        guard text.utf8.count == 4 else { usageFail("--mode needs a four-character code, got \(text)") }
        options.mode = DisplayMode(text)
    case "--level":
        guard let level = UInt8(next(name)) else { usageFail("--level is 0 to 255") }
        options.level = level
        levelGiven = true
    case "--seconds":
        guard let seconds = ProbeNumber.positiveSeconds(next(name)) else {
            usageFail("--seconds needs a finite number above 0 and up to \(Int(ProbeNumber.maximumSeconds))")
        }
        options.seconds = seconds
    case "--level-steps":
        options.levelSteps = true
    case "--stall-after":
        guard let after = ProbeNumber.positiveSeconds(next(name)) else {
            usageFail("--stall-after needs a finite number of seconds above 0 and up to \(Int(ProbeNumber.maximumSeconds))")
        }
        options.stallAfter = after
    case "--disable-on-air":
        options.disableOnAir = true
    case "--no-keyer":
        options.keyer = false
    case "--replug-wait":
        guard let wait = ProbeNumber.positiveSeconds(next(name)) else {
            usageFail("--replug-wait needs a finite number of seconds above 0 and up to \(Int(ProbeNumber.maximumSeconds))")
        }
        options.replugWait = wait
    default:
        usageFail("unknown option \(name)")
    }
}

guard let persistentID else { usageFail("--device is required") }
options.device = DeviceID(persistentID: persistentID)
if let after = options.stallAfter, after >= options.seconds { usageFail("--stall-after must be shorter than --seconds") }
if !options.keyer, levelGiven || options.levelSteps || options.disableOnAir {
    usageFail("--no-keyer cannot be used with --level, --level-steps or --disable-on-air")
}
if mkStudioRunning() {
    FileHandle.standardError.write(Data("dlk-probe-keyer: MK Studio is running and may own the card; quit it first\n".utf8))
    exit(4)
}

setvbuf(stdout, nil, _IOLBF, 0)
let summary = KeyerProbe(options: options) { print($0) }.run()
exit(summary.exitCode)
