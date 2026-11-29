#ifndef DLK_DEVICE_SNAPSHOT_INTERNAL_HPP
#define DLK_DEVICE_SNAPSHOT_INTERNAL_HPP

// Internal to DeckLinkKitCore (not in include/): the snapshot of ONE already-found device, for decklink_output.mm.

#include "DeckLinkAPI.h"

#include <atomic>
#include <cstdint>

// Same document shape as DLKEngineDeviceSnapshotJSON, with exactly one entry in "devices". Read-only (Get* calls only).
// Returns a NUL-terminated string that the caller frees with free(), or NULL on failure.
char *DLKEngineDeviceSnapshotJSONForDevice(IDeckLink *device);

// T38. The output side only, busy device NOT skipped: for the profile callback of a device the daemon itself has open.
char *DLKEngineDeviceSnapshotJSONForOwnedOutput(IDeckLink *device);

// T38. The output side only; a device that is busy (another process) is reported with identity and busy only. For arrival.
char *DLKEngineDeviceSnapshotJSONForArrivedDevice(IDeckLink *device);

// v0.2.0 (K3, K5, K11, K12): iterator walks and the identity of an arrival, shared by decklink_output.mm, decklink_input.mm and
// device_snapshot.mm.

// The device iterator of this process: the DeckLink runtime's, or (checks only, DLKEngineSnapshotFakeIteratorBegin) a fake one.
// NULL when the runtime is not installed. Caller releases like the SDK's own.
IDeckLinkIterator *DLKEngineCreateIterator(void);

// Checks only: true while the fake device iterator (DLKEngineSnapshotFakeIteratorBegin) is on.
bool DLKEngineFakeIteratorActive(void);

// The mutation bits (DLK_SNAPSHOT_MUTATION_*) the checks switched on; 0 in normal use.
int32_t DLKEngineSnapshotMutation(void);

// One step of an iterator walk. The documented end of the list is S_FALSE with no item; S_OK with an item is an item; every
// other answer (an HRESULT error, or S_OK without an item) is a FAILED step: the list is incomplete, never "ended".
enum class DLKIteratorStep { Item, End, Failed };

template <class Iterator, class Item>
inline DLKIteratorStep DLKEngineIteratorNext(Iterator *iterator, Item **out) {
    *out = nullptr;
    const HRESULT hr = iterator->Next(out);
    if (hr == S_OK && *out != nullptr) return DLKIteratorStep::Item;
    if (hr == S_FALSE) {
        // The documented end carries no item. A malformed S_FALSE that still hands one over would leak it: release it.
        // NEGATIVE CONTROL (DLK_SNAPSHOT_MUTATION_END_ITEM_LEAKED): the old walk, which dropped the pointer.
        if (*out != nullptr && (DLKEngineSnapshotMutation() & 128) == 0) (*out)->Release();
        *out = nullptr;
        return DLKIteratorStep::End;
    }
    if (*out != nullptr) { (*out)->Release(); *out = nullptr; }
    // NEGATIVE CONTROL (DLK_SNAPSHOT_MUTATION_FAILURE_IS_END): the old walk, where any failed Next ended the list.
    if ((DLKEngineSnapshotMutation() & 2) != 0) return DLKIteratorStep::End;
    return DLKIteratorStep::Failed;
}

// An arrival's one-device snapshot (output side, busy skip like DLKEngineDeviceSnapshotJSONForArrivedDevice) with ONE identity:
// the snapshot's PersistentID when its read succeeded, else `callbackID` when `callbackRead` says the arrival callback's own read
// succeeded (a successful read of 0 is a read). *resolvedID gets that ID and *resolvedKnown whether any read succeeded (false: no
// identity, ID 0). The device entry of the JSON carries "identitySource": "snapshot", "callback" or "none" and, when the source is
// "callback", identity.persistentID holds that ID as a successful read. `fakeRuntime` keeps checks away from the runtime. Caller
// frees with free(); NULL on failure (then *resolvedID is 0 and *resolvedKnown false).
char *DLKEngineDeviceSnapshotJSONForArrival(IDeckLink *device, int64_t callbackID, bool callbackRead, bool fakeRuntime,
                                            int64_t *resolvedID, bool *resolvedKnown);

// Checks only: a fake device (PersistentID `persistentID`, idle) whose i-th read of its PersistentID fails when bit i of
// `failedReadsMask` is set. The same object is returned until the next call; reads are counted from 0 again.
IDeckLink *DLKEngineFakeArrivalDevice(int64_t persistentID, uint32_t failedReadsMask);
// The same device without resetting its read counter (for its removal).
IDeckLink *DLKEngineFakeArrivalDeviceCurrent(void);
// Checks only: the fake arrival device answers `persistentID` from now on (its read counter and failed-read mask stay).
void DLKEngineFakeArrivalDeviceSetID(int64_t persistentID);

// Round 10, checks only: the fake arrival device is the SAME card as the fake iterator's device `index` (0-based): both answer one
// COM identity (QueryInterface(IUnknown)) while being two separate interface objects. -1: it has its own identity again.
void DLKEngineFakeArrivalDeviceSameCardAsIterator(int32_t index);

// Round 11 (review 10, finding 8): the process-wide hub latch. States: undecided -> check mode (a debug hook ran: no real discovery
// may be installed any more) or undecided -> real (a genuine discovery was installed, or a test marked the process real: every debug
// hook is a no-op from then on). One compare-and-swap decides, so no hook can pass a check and act after a real install, and nothing
// can undo it. A latch can also be created on its own (detached) to prove the transitions.
class DLKHubLatch {
public:
    enum : int32_t { Undecided = 0, Check = 1, Real = 2 };
    // True when the latch is (now) in check mode.
    bool enterCheck() { int32_t e = Undecided; if (state_.compare_exchange_strong(e, Check)) return true; return e == Check; }
    // True when the latch is (now) in real mode.
    bool enterReal() { int32_t e = Undecided; if (state_.compare_exchange_strong(e, Real)) return true; return e == Real; }
    int32_t state() const { return state_.load(); }
    // NEGATIVE CONTROL only (a latch without compare-and-swap): the checks' own latch instances, never the process latch.
    void force(int32_t state) { state_.store(state); }
private:
    std::atomic<int32_t> state_{Undecided};
};
DLKHubLatch &DLKEngineProcessLatch(void);

// Round 12: whether the calling thread holds the hub's lock (defined with the hub in decklink_output.mm).
bool DLKEngineHubLockHeldByThisThread(void);

#endif
