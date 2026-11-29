import Foundation

/// Records the named checks of DeckLinkKitCheck. Each failure is printed where it happens and counted; `summary()` prints the totals and
/// returns the process exit code (0 when every check passed, 1 otherwise). A single-threaded command-line program.
final class CheckRecorder: @unchecked Sendable {
    private(set) var total = 0
    private(set) var failures = 0
    private(set) var negativeControls = 0
    private var current = ""

    func section(_ title: String) {
        current = title
        print("== \(title)")
    }

    func check(_ name: String, _ condition: Bool, detail: String = "") {
        total += 1
        if condition {
            print("  ok    \(name)")
            return
        }
        failures += 1
        print("  FAIL  [\(current)] \(name)\(detail.isEmpty ? "" : " (\(detail))")")
    }

    func summary() -> Int32 {
        print("\(total) checks run, \(negativeControls) of them negative controls")
        if failures == 0 {
            print("all checks passed")
            return 0
        }
        print("\(failures) checks FAILED")
        return 1
    }

    func countNegativeControl() { negativeControls += 1 }
}

let checks = CheckRecorder()

func section(_ title: String) { checks.section(title) }
func check(_ name: String, _ condition: Bool, detail: String = "") { checks.check(name, condition, detail: detail) }

/// A NEGATIVE CONTROL: the same scenario run with one wrong behaviour switched on in the kit's own code must FAIL, and the reason line
/// of its failure is printed as the evidence.
func negativeControl(_ name: String, caught: Bool, reason: String) {
    checks.countNegativeControl()
    check("NEGATIVE CONTROL: \(name)", caught, detail: "the wrong behaviour was NOT caught")
    if caught { print("        negative control fails as it should: \(reason)") }
}

/// The result of one scenario run: the problems found, empty when the scenario behaved.
struct Outcome {
    var problems: [String] = []
    var ok: Bool { problems.isEmpty }
    var reason: String { problems.prefix(3).joined(separator: "; ") }
    mutating func expect(_ condition: Bool, _ problem: @autoclosure () -> String) {
        if !condition { problems.append(problem()) }
    }
}

/// A thread-safe counter for the checks.
final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func add(_ n: Int = 1) { lock.lock(); value += n; lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
}

/// Waits until `condition` holds or `seconds` pass.
@discardableResult
func wait(seconds: TimeInterval, until condition: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if condition() { return true }
        usleep(2_000)
    }
    return condition()
}
