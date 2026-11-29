import DeckLinkKit
import DeckLinkKitProbes
import Foundation

// dlk-probe-pool (v0.2.0): capture through the kit's own mkdl_input_* API and measure the capture pool on a real card. One JSON line per
// second with every counter of the bridge, then N re-enables of the same mode with no disable in between (MK Wall's finding 64), then a
// summary. Run it by hand, at the card. The device is chosen by PersistentID only. The engine is DeckLinkKitProbes.PoolProbe, checked
// over the bridge's detached input (no card). Read the process's physical footprint while it runs: footprint <pid> (the pid is in the
// first line).

let usage = """
    dlk-probe-pool --list                  the attached devices that can capture, their PersistentID and input modes (read-only)
    dlk-probe-pool --device <persistentID hex> [options]
      --device <hex>          PersistentID of the input device, e.g. 0x12345678 (required; no name, no index)
      --pixel 2vuy|v210       pixel format of the pool, default 2vuy
      --mode <FourCC>         display mode, Hp60 or Hp50 (1080p60 / 1080p50), default Hp50; the card must see that signal
      --pool <N>              pool buffers: 0 = the kit's computed default (default), else mkdl_input_set_pool_size(N) before the first enable
      --seconds <n>           capture time with one status line per second, default 300
      --reenable-count <N>    after the capture: N times pause, enable the SAME mode while the old buffers are still queued (no disable),
                              flush, start; each answer is logged, default 20
      --out <file>            JSON lines to this file (default: standard output); the file is created only once the card lock is held,
                              so a run that finds the card busy (exit 9) leaves an earlier log in it alone
    The card lock ~/Library/Application Support/MK Locks/decklink/<persistentID decimal>.lock is held (flock) for the whole run.
    Logs one JSON line per event: start (options, pid, pool count and bytes), status each second (every counter and its change),
    reenable (the HRESULT of each step), summary (totals, worst second, re-enables ok/failed); card-locked, device-busy, open-failed,
    enable-failed, start-failed when the run cannot begin.
    exit status: 0 done and every re-enable cycle succeeded in every step, 2 wrong usage, 4 MK Studio running, 5 device busy (another capture),
    6 device missing or refused, 7 other error (--out cannot be written), 8 a re-enable cycle failed in a step (the cycle stops at the first
    failed step; see failedStep in the reenable lines), 9 the card lock is held (its content is shown)
    """

func usageFail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("dlk-probe-pool: \(message)\n\(usage)\n".utf8))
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

var arguments = Array(CommandLine.arguments.dropFirst())

// Hidden: the engine over the bridge's detached input, as the check runner calls it (no device is opened, no lock is taken).
if arguments.contains("--self-test-simulated") {
    let options = PoolProbeOptions(persistentID: 1, seconds: 3, reenableCount: 3, simulation: PoolProbeSimulation(lookAhead: 11))
    let show = arguments.contains("--show-lines")   // prints the JSON lines the engine wrote
    let summary = PoolProbe(options: options) { if show { print($0) } }.run()
    let clean = summary.exitCode == 0 && summary.allocationFailures == 0 && summary.reenableOK == 3 && summary.framesDelivered > 0
    print(clean ? "pool-probe: OK" : "pool-probe: FAILED exit \(summary.exitCode) failures \(summary.allocationFailures)")
    exit(clean ? 0 : 1)
}

var persistentID: Int64?
var options = PoolProbeOptions(persistentID: 0, lockDirectory: PoolProbeOptions.defaultLockDirectory)
var outPath: String?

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
        let devices = RealOutputBackendFactory.shared.attachedDevices().filter(\.canInput)
        if devices.isEmpty { print("no Blackmagic device that can capture is attached (or Desktop Video is not installed)") }
        for device in devices {
            print(String(format: "0x%llX", device.ref.persistentID), "\(device.ref.modelName)",
                  "| input modes: \(device.inputModes.map(\.fourCC).joined(separator: " "))")
        }
        exit(0)
    case "--device":
        guard let id = parseHex(next(name)), id > 0 else { usageFail("--device needs a PersistentID in hex") }
        persistentID = id
    case "--pixel":
        let text = next(name)
        guard let pixel = PoolProbePixel(rawValue: text) else { usageFail("--pixel is 2vuy or v210") }
        options.pixel = pixel
    case "--mode":
        let text = next(name)
        guard text.utf8.count == 4 else { usageFail("--mode needs a four-character code, got \(text)") }
        options.mode = text
    case "--pool":
        guard let count = Int32(next(name)), count >= 0, count <= 64, count != 1 else { usageFail("--pool is 0 (the default) or 2 to 64") }
        options.pool = count
    case "--seconds":
        guard let seconds = ProbeNumber.seconds(next(name), atLeast: 1) else {
            usageFail("--seconds needs a finite number from 1 to \(Int(ProbeNumber.maximumSeconds))")
        }
        options.seconds = seconds
    case "--reenable-count":
        guard let count = ProbeNumber.count(next(name)) else {
            usageFail("--reenable-count needs a whole number from 0 to \(ProbeNumber.maximumCount)")
        }
        options.reenableCount = count
    case "--out":
        outPath = next(name)
    default:
        usageFail("unknown option \(name)")
    }
}

guard let persistentID else { usageFail("--device is required") }
options.persistentID = persistentID
if mkStudioRunning() {
    FileHandle.standardError.write(Data("dlk-probe-pool: MK Studio is running and may own the card; quit it first\n".utf8))
    exit(4)
}

// The engine creates the --out file only after it holds the card lock: a second run on a busy card must not destroy the first run's log.
options.outputPath = outPath
setvbuf(stdout, nil, _IOLBF, 0)
let summary = PoolProbe(options: options) { print($0) }.run()
exit(summary.exitCode)
