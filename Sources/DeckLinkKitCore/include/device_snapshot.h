#ifndef DLK_DEVICE_SNAPSHOT_H
#define DLK_DEVICE_SNAPSHOT_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Read-only capability snapshot of every attached DeckLink / UltraStudio device (docs/briefs/T05-device-dump.md),
   as UTF-8 JSON that follows docs/schemas/device-snapshot.schema.json. Returns a NUL-terminated string that the caller
   frees with free(), or NULL when the DeckLink runtime is not installed (or on an out-of-memory failure).
   Only Get*, QueryInterface and iterator calls are made: no setter, no Enable*, no profile activation, no EDID bytes. */
char *DLKEngineDeviceSnapshotJSON(void);

/* T38: a scoped snapshot, same document shape. The daemon owns outputs only, so its refresh must not touch an input side or a
   device that someone else is using.

   Modes and the SDK calls each one makes (everything is Get*, QueryInterface and iterator calls, as above):
   - FULL (DLKEngineDeviceSnapshotJSON, and options all zero): per device the identity and attribute reads, profiles, QueryInterface
     of IDeckLinkOutput AND IDeckLinkInput with GetDisplayModeIterator and DoesSupportVideoMode over every mode x pixel format on
     both sides, IDeckLinkStatus and IDeckLinkConfiguration reads. Used by mkwall-devices --dump.
   - outputOnly: as FULL but no QueryInterface(IDeckLinkInput), no input DoesSupportVideoMode, and no attribute, status or
     configuration entry whose name belongs to a capture side (names containing "Input" or "Microphone", ConfigCapture...). The
     "input" key of every device is a failed query with HRESULT 0x80004004 (not queried).
   - skipBusy: per device first QueryInterface(IDeckLinkStatus) and one GetInt(bmdDeckLinkStatusBusy). A device whose busy word is
     non-zero gets identity (model, name and the identity attributes) and status {bmdDeckLinkStatusBusy} only: profiles, output,
     input and configuration are failed queries 0x80004004 and "attributes" is empty. No other query is made on it.
   - v0.2.0 (K14): a device busy in ONE direction only keeps the other: busy word bit 0 is capture, bit 1 is playback (DeckLinkBusy).
     Capture only: the output side is queried (output attributes, output display modes) and "input" is not queried. Playback only: the
     input side is queried and "output" is not queried (never with outputOnly: then the input side stays unqueried). Both: as above.
     Profiles, configuration and the rest of the status stay unread on any busy device. Every device read with skipBusy carries
     "busy": the probe as a query ({"ok":true,"value":word}, or {"ok":false,"hr":..} when IDeckLinkStatus or the read failed); absent
     without skipBusy. v0.2.0 (K15): a FAILED probe is not "free": the device is reported with identity and the failed "busy" only
     (every other field not queried, 0x80004004), as if busy in both directions.
   - persistentIDs: only the devices with these PersistentIDs are in the document; the identity attributes of the others are read
     to find out their ID and nothing else (count 0 = all devices).
   The options struct may be NULL (= FULL). */
typedef struct {
    int32_t outputOnly;
    int32_t skipBusy;
    const int64_t *persistentIDs;
    int32_t persistentIDCount;
} DLKDeviceSnapshotOptions;

char *DLKEngineDeviceSnapshotJSONWithOptions(const DLKDeviceSnapshotOptions *options);

/* The SDK calls that the snapshot code made since the last reset (process-wide, for the checks). queryInterfaceInput counts
   QueryInterface(IID_IDeckLinkInput); doesSupportInput counts input-side DoesSupportVideoMode; busyReads counts the
   bmdDeckLinkStatusBusy reads of skipBusy; valueReads counts every attribute / status / configuration Get*. */
typedef struct {
    int64_t queryInterfaceInput;
    int64_t queryInterfaceOutput;
    int64_t queryInterfaceOther;
    int64_t doesSupportInput;
    int64_t doesSupportOutput;
    int64_t busyReads;
    int64_t valueReads;
} DLKSnapshotCallCounts;

void DLKEngineSnapshotCallCountsReset(void);
void DLKEngineSnapshotCallCountsGet(DLKSnapshotCallCounts *out);

/* Three fake devices (PersistentIDs 101, 102 busy, 103) run through the same per-device snapshot code as a real run; no runtime and
   no device is touched. Every interface except the identity attributes and IDeckLinkStatus answers E_NOINTERFACE after being counted.
   For the checks: with the call counts it proves which interfaces a scope asks for. Caller frees with free(). */
char *DLKEngineDeviceSnapshotFakeJSON(const DLKDeviceSnapshotOptions *options);

/* Round 19 (K14, K15, checks only): ONE fake device (PersistentID 101) whose busy word is `busyWord` (-1: the busy read fails, -2: no IDeckLinkStatus; else 0..3: bit 0 capture, bit 1 playback),
   through the same per-device snapshot code. With skipBusy a device busy in one direction only keeps the other direction: the
   document's device has "busy": the word, and the free side is queried (QueryInterface counted; the fake answers E_NOINTERFACE, so
   the side reads 0x80000004), the busy side stays "not queried" (0x80004004). Both busy: identity and busy word only, as before.
   Caller frees with free(). */
char *DLKEngineDeviceSnapshotFakeBusyJSON(const DLKDeviceSnapshotOptions *options, int32_t busyWord);

/* Round 20 (checks only): as DLKEngineDeviceSnapshotFakeBusyJSON, with `sideInterfaces` (bit 0: QueryInterface(IDeckLinkOutput)
   succeeds, bit 1: IDeckLinkInput; 0: both are refused, as before) and the fake's duplex attribute `duplex` (0 or any other value:
   full, 1 half, 2 simplex, 3 inactive, -1 the read fails). A side that answers is read as present, with its display-mode walk failed.
   Busy word bits: 0 capture, 1 playback, 2 serial port (BMDDeviceBusyState); only bits 0 and 1 are video busyness. */
char *DLKEngineDeviceSnapshotFakeBusyJSON2(const DLKDeviceSnapshotOptions *options, int32_t busyWord, int32_t sideInterfaces, int32_t duplex);

/* The arrival path (hot-plug arrival and the initial burst) on fake device index 0 (101 idle), 1 (102 busy) or 2 (103 idle): the same
   function DeckLinkDeviceArrived uses, output side only with the busy skip. busySkipOn == 0 turns the skip off (NEGATIVE CONTROL). */
char *DLKEngineDeviceSnapshotFakeArrivalJSON(int32_t index, int32_t busySkipOn);

/* A snapshot assembled from invented values through the same JSON writer and query helpers, without touching the
   runtime or any device. For the checks: it proves that the writer's output decodes. Caller frees with free(). */
char *DLKEngineDeviceSnapshotSyntheticJSON(void);

/* v0.2.0 (K3, K12): the snapshot with its status. Same documents as DLKEngineDeviceSnapshotJSONWithOptions (options may be NULL).
   *status (may be NULL) is DLK_SNAPSHOT_OK, DLK_SNAPSHOT_NO_RUNTIME (the DeckLink runtime is not installed) or
   DLK_SNAPSHOT_ENUMERATION_FAILED: an iterator step failed, so the list would have been incomplete. The returned string is NULL
   for both failures; it is never a document with a shortened list. The older entry points above return NULL on an iterator failure
   too, but cannot say why: an app that must tell "no runtime" from "could not enumerate" calls this one. The values equal
   MKDL_E_NO_RUNTIME and MKDL_E_ENUMERATION_FAILED of decklink_output.h.
   A device whose PersistentID could not be read is NEVER dropped by a PersistentID filter: it is in the document with
   identity.persistentID a failed query ("ok": false), so the app sees that a device it cannot identify exists. */
enum {
    DLK_SNAPSHOT_OK = 0,
    DLK_SNAPSHOT_NO_RUNTIME = (int32_t)0x80FF0002,
    DLK_SNAPSHOT_ENUMERATION_FAILED = (int32_t)0x80FF0007
};
char *DLKEngineDeviceSnapshotJSONWithStatus(const DLKDeviceSnapshotOptions *options, int32_t *status);

/* v0.2.0 (K9, checks only): the device iterator of the snapshot code, decklink_output.mm and decklink_input.mm is replaced by a
   fake one over `deviceCount` (0..8) fake devices with PersistentIDs 101, 102, ... that answer like the fake devices above. Bit n of
   `unreadableIDMask` makes device n answer an error to the PersistentID read. `failAtStep` (-1: never) makes the Next call with that
   0-based index fail with E_FAIL instead of delivering device n (the list is then not complete). After the last device Next answers
   S_FALSE, the SDK's end of the list. Inert unless called; no runtime and no card is touched while it is on. */
void DLKEngineSnapshotFakeIteratorBegin(int32_t deviceCount, uint32_t unreadableIDMask, int32_t failAtStep);
void DLKEngineSnapshotFakeIteratorEnd(void);

/* Checks only: the old behaviour back (NEGATIVE CONTROLS). OR of DLK_SNAPSHOT_MUTATION_*; 0 is the kit's. */
enum {
    DLK_SNAPSHOT_MUTATION_DROP_UNREADABLE_ID = 1,  /* a PersistentID filter drops a device whose ID read failed (ID 0) */
    DLK_SNAPSHOT_MUTATION_FAILURE_IS_END = 2,      /* a failed iterator step ends the list (every walk) */
    DLK_SNAPSHOT_MUTATION_SEPARATE_ID_READS = 4,   /* an arrival reports the callback's ID, not the snapshot's; a removal prefers its own read */
    DLK_SNAPSHOT_MUTATION_UNREADABLE_IS_ABSENT = 8, /* an open treats a device whose ID cannot be read as not attached (NO_DEVICE) */
    /* Round 8 (appended): */
    DLK_SNAPSHOT_MUTATION_REMOVAL_PREFERS_OWN_READ = 16, /* retired no-op since round 14 (a removal always reports its own read) */
    DLK_SNAPSHOT_MUTATION_ZERO_READ_IS_FAILED = 32,      /* an arrival's successful PersistentID read of 0 counts as a failed read */
    DLK_SNAPSHOT_MUTATION_REPLAY_KEEPS_OLD_IDENTITY = 64, /* retired no-op since round 14 (the hub keeps no record) */
    DLK_SNAPSHOT_MUTATION_END_ITEM_LEAKED = 128,         /* an iterator step that answers S_FALSE with an item drops it without Release() */
    /* Round 12 (appended): */
    DLK_SNAPSHOT_MUTATION_FAKE_REUSES_OWNED_SLOT = 256,  /* a counted fake arrival with every slot owned takes the last slot and resets its count */
    /* Round 19 (appended): */
    DLK_SNAPSHOT_MUTATION_BUSY_DROPS_ALL = 512,          /* a skipBusy snapshot drops both sides of a device for ANY non-zero busy word (before round 19) */
    DLK_SNAPSHOT_MUTATION_FAILED_PROBE_IS_FREE = 1024,   /* a skipBusy snapshot whose busy probe failed reads the device as free: full row (before round 19, K15) */
    /* Round 20 (appended): */
    DLK_SNAPSHOT_MUTATION_IGNORES_DUPLEX = 2048,         /* a busy card keeps the free direction whatever its duplex attribute says (round 19) */
    DLK_SNAPSHOT_MUTATION_SERIAL_BIT_IS_VIDEO = 4096     /* any non-zero busy word is video busyness: the serial-port bit (4) too (round 19) */
};
void DLKEngineSnapshotSetMutation(int32_t mutation);

/* Round 8 (checks only, no runtime, no card): the query a display-mode walk (kind 0) or a profile walk (kind 1) makes over `count`
   fake items (0..8), where the Next call with 0-based index `failAtStep` (-1: never) fails with E_FAIL. Returns the query as the
   snapshot document writes it: {"ok": true, "value": [...]} for a complete walk, {"ok": false, "hr": "0x........"} when a step
   failed (never a shorter list). Caller frees with free(). */
char *DLKEngineSnapshotFakeQueryJSON(int32_t kind, int32_t count, int32_t failAtStep);
/* Round 8 (checks only): one iterator step whose answer is S_FALSE (the end) together with an owned item. Returns how many times
   the walk released that item (1 is right), or -1 when the step was not read as the end of the list. */
int32_t DLKEngineSnapshotFakeEndItemReleases(void);

/* Round 11 (checks only, detached: the fake hub's arrival device, never a card). COUNTED MODE gives the fake arrival device
   reference-counted storage: three slots; mkdl_debug_hub_fake_device_arrive takes the first slot whose count is 0, so the address of a
   freed object is handed out again, and takes the card's own reference on it (count 1). The fake's QueryInterface(IUnknown), AddRef
   and Release change the count like a COM object's. on = 1 starts (all counts 0), 0 ends. Refs(slot): that slot's count, -1 for a bad
   slot. CurrentSlot: the slot of the current arrival device (-1: none). ReleaseOwn(slot): the card's own reference goes away (the
   object is freed when nobody else holds one). DebugState(which): 0 the mutation bits, 1 the fake iterator is on, 2 the fake arrival
   device's PersistentID (low 32 bits), 3 it has a foreign COM identity; -1 otherwise. A no-op (CountedMode) once the hub latch says
   the process is real (decklink_output.h, mkdl_debug_latch_*). */
void DLKEngineFakeArrivalCountedMode(int32_t on);
int32_t DLKEngineFakeArrivalRefs(int32_t slot);
int32_t DLKEngineFakeArrivalCurrentSlot(void);
void DLKEngineFakeArrivalReleaseOwn(int32_t slot);
int32_t DLKEngineSnapshotDebugState(int32_t which);
/* Round 12: a counted fake arrival with every slot owned (count above 0) takes none: mkdl_debug_hub_fake_device_arrive announces
   nothing and no count changes (mutation DLK_SNAPSHOT_MUTATION_FAKE_REUSES_OWNED_SLOT: the old reuse of the last slot).
   FinalReleases(0): how many times a slot's count reached 0 through Release() (the hub or a caller let go; ReleaseOwn is not
   counted); FinalReleases(1): how many of those happened while the calling thread held the hub's lock. Reset by CountedMode(1). */
int32_t DLKEngineFakeArrivalFinalReleases(int32_t underHubLock);
/* Round 13 (checks only, detached): counted mode has 40 slots (was 3). Select(slot): the current arrival device is that slot again,
   so mkdl_debug_hub_fake_device_remove and fake_device_set_id act on it; 1 when it did, 0 outside counted mode, for a bad slot, or
   once the hub latch says the process is real. */
int32_t DLKEngineFakeArrivalSelect(int32_t slot);

#ifdef __cplusplus
}
#endif

#endif /* DLK_DEVICE_SNAPSHOT_H */
