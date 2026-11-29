import DeckLinkKit
import Foundation

// dlk-health: the guide's driver health check. The number of BlackmagicIO.DExt processes must equal the number of attached Blackmagic
// devices; one more is an orphaned driver instance and a Mac restart is due. Read-only: it lists devices and processes, nothing else.
// Exit status: 0 healthy, 1 an orphan is suspected, 2 the DeckLink runtime is not installed.

let host = RealDeckLinkHost()
guard host.runtimeAvailable else {
    print("dlk-health: the DeckLink runtime (Desktop Video) is not installed")
    exit(2)
}
let attached = host.outputRefresh(persistentIDs: [], skipBusy: true).devices.count
let dext = Health.dextInstances()
let orphan = Health.orphanSuspected(dextInstances: dext, attached: attached)
print("dlk-health: \(attached) attached device(s), \(dext) \(Health.dextName) process(es): \(orphan ? "ORPHAN SUSPECTED - restart the Mac" : "OK")")
exit(orphan ? 1 : 0)
