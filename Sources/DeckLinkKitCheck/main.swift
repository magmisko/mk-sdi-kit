import DeckLinkKit
import DeckLinkKitCore
import Foundation

// DeckLinkKitCheck: the kit's own check suite (no XCTest). Every rule has a NEGATIVE CONTROL: the same scenario with one wrong behaviour
// switched on in the kit's own code must fail, and its reason line is printed. No hardware is touched: the fake SDK stands in for the card.
//   swift run DeckLinkKitCheck

runHubLatchChildIfRequested()   // round 11: the re-run of this binary as a child process (HubChecks.swift); returns at once without its argument
setvbuf(stdout, nil, _IOLBF, 0)
print("DeckLinkKitCheck: SDK headers \(String(format: "0x%08X", DLKEngineDeckLinkHeaderVersion()))")
print("")

runJudgeChecks()
runSessionChecks()
runGuardChecks()
runDeviceChecks()
runThreadingChecks()
runKeyerChecks()
runKeyerAuditChecks()
runProbeChecks()
runHubChecks()
runInputPoolChecks()
runInputEnableChecks()
runPoolProbeChecks()
runEnumerationChecks()

print("")
exit(checks.summary())
