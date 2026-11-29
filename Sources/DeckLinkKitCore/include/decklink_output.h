#ifndef DLK_DECKLINK_OUTPUT_H
#define DLK_DECKLINK_OUTPUT_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* C API over ONE DeckLink output device (T12, docs/briefs/T12-decklink-output-bridge.md). The Swift side is
   the Swift layer (OutputSession). Everything is plain C types so that Swift imports it as it is.

   Results are HRESULTs (0 = S_OK) or one of the MKDL_E_* codes below. Which thread may call what:
     - the OWNER thread (one serial thread, T13): everything except the callbacks;
     - the DRIVER threads: only call INTO the process through mkdl_callbacks / mkdl_discovery_callbacks. The Swift functions
       behind those pointers must be `nonisolated` top-level functions (T06c: a MainActor closure traps on a driver thread).
   mkdl_output_close() returns only after no callback is running and none will start again. The guard is recursive, so
   calling close from inside a callback on the callback's own thread does not deadlock. */

enum {
    MKDL_E_ACCESS_DENIED = (int32_t)0x80000009,   /* EnableVideoOutput: another owner has the output (M0 section 3) */
    MKDL_E_NO_DEVICE = (int32_t)0x80FF0001,       /* no device with this PersistentID (or it went away) */
    MKDL_E_NO_RUNTIME = (int32_t)0x80FF0002,      /* the DeckLink runtime (Desktop Video) is not installed */
    MKDL_E_UNSUPPORTED = (int32_t)0x80FF0003,     /* this build or device cannot do that (e.g. an unsupported pixel format) */
    MKDL_E_POOL_EXHAUSTED = (int32_t)0x80FF0004,  /* every pool buffer is still scheduled: never reuse one */
    MKDL_E_BAD_STATE = (int32_t)0x80FF0005,       /* not enabled / no pool / no held configuration / bad index */
    MKDL_E_NO_MEMORY = (int32_t)0x80FF0006
};

/* v0.2.0 (K12): the device list could not be read to the end (an iterator step failed). The device may well be attached: this is
   never "no device". MKDL_E_NO_DEVICE is answered only after a complete list without the device. */
enum {
    MKDL_E_ENUMERATION_FAILED = (int32_t)0x80FF0007
};

/* Raw BMDOutputFrameCompletionResult values, passed through unchanged (Swift maps them). */
enum {
    MKDL_RESULT_COMPLETED = 0,
    MKDL_RESULT_DISPLAYED_LATE = 1,
    MKDL_RESULT_DROPPED = 2,
    MKDL_RESULT_FLUSHED = 3
};

typedef struct mkdl_output mkdl_output;

typedef struct {
    void *context;
    /* A scheduled frame ended. `poolIndex` is free again when this is called. `tag` is what mkdl_output_schedule got. */
    void (*completion)(void *context, int32_t poolIndex, int64_t tag, int32_t result);
    void (*deviceRemoved)(void *context);
    void (*profileChanging)(void *context, int32_t streamsWillBeForcedToStop);
    /* Snapshot JSON of the device after the new profile is active (same shape as mkwall-devices --dump, one device). */
    void (*profileActivated)(void *context, const char *snapshotJSON);
} mkdl_callbacks;

/* ---- the device ------------------------------------------------------------------------------------------------ */

/* Opens the output side of the device with this PersistentID. On success *out is the handle. Opens no profile and enables
   nothing. MKDL_E_NO_RUNTIME / MKDL_E_NO_DEVICE otherwise (never crashes). */
int32_t mkdl_output_open(int64_t persistentID, mkdl_output **out);
/* Round 9: opens the output side of the device whose PersistentID AND model name AND display name match (the ID-0 fallback: several
   outputs may read 0, and mkdl_output_open takes the first of them). The whole device list is walked. Exactly one match opens.
   MKDL_E_NO_DEVICE only after a complete list in which every ID was read and nothing matched. MKDL_E_ENUMERATION_FAILED when the
   walk failed, a device's ID could not be read, a device with this ID has a model or display name that could not be read (it may be
   the card), or two devices match (ambiguous: the call opens nothing). MKDL_E_NO_RUNTIME / MKDL_E_UNSUPPORTED as mkdl_output_open. */
int32_t mkdl_output_open_identity(int64_t persistentID, const char *modelName, const char *displayName, mkdl_output **out);
/* Checks only (detached, opens nothing): the selection of mkdl_output_open_identity over invented devices. A NULL modelName or
   displayName of a device is a name whose read failed; idReadFails != 0 an ID whose read failed. failAtStep: the iterator step that
   fails (-1 none). mutation 1: the old rule, the first device with the ID. *selected is the index of the device chosen, else -1.
   Returns the result code the open would return before it queries the output interface (S_OK when a device was chosen). */
typedef struct {
    int64_t persistentID;
    int32_t idReadFails;
    const char *modelName;
    const char *displayName;
} mkdl_identity_fake;
int32_t mkdl_output_select_identity_fake(const mkdl_identity_fake *devices, int32_t count, int32_t failAtStep, int64_t persistentID,
                                         const char *modelName, const char *displayName, int32_t mutation, int32_t *selected);
/* Stops everything this handle started and releases every COM object. Safe on NULL and after the device went away. */
void mkdl_output_close(mkdl_output *output);

/* Capability snapshot of this device as JSON (mkwall-devices --dump shape, one device). Caller frees with free(). NULL on failure. */
char *mkdl_output_snapshot_json(mkdl_output *output);
/* bmdDeckLinkStatusBusy bits (1 capture, 2 playback), or -1 when it cannot be read. */
int64_t mkdl_output_busy(mkdl_output *output);
/* bmdDeckLinkStatusCurrentVideoOutputMode as the FourCC value the card reports (T50), or -1 when it cannot be read. */
int64_t mkdl_output_current_mode(mkdl_output *output);

/* Set before mkdl_output_enable. Copied. Registers the device-removed and profile notifications as well. */
void mkdl_output_set_callbacks(mkdl_output *output, const mkdl_callbacks *callbacks);

/* ---- held IDeckLinkConfiguration -------------------------------------------------------------------------------- */

int32_t mkdl_config_open(mkdl_output *output);
int32_t mkdl_config_set_flag(mkdl_output *output, uint32_t id, int32_t value);
int32_t mkdl_config_get_flag(mkdl_output *output, uint32_t id, int32_t *value);
int32_t mkdl_config_set_int(mkdl_output *output, uint32_t id, int64_t value);
int32_t mkdl_config_get_int(mkdl_output *output, uint32_t id, int64_t *value);
/* WriteConfigurationToPreferences: the driver's current values become the Desktop Video preferences. */
int32_t mkdl_config_write(mkdl_output *output);
/* Releases the held object: changes that were not written go back to the stored values. Idempotent. */
void mkdl_config_release(mkdl_output *output);

/* ---- output ------------------------------------------------------------------------------------------------------ */

/* EnableVideoOutput(mode), EnableAudioOutput(48 kHz, 32-bit, channels) and BeginAudioPreroll. `audioChannels` is rounded
   down to 2, 8 or 16 and capped by the device's maximum. Mode information afterwards: mkdl_output_mode_info. */
int32_t mkdl_output_enable(mkdl_output *output, uint32_t mode, uint32_t pixelFormat, int32_t audioChannels);
int32_t mkdl_output_mode_info(mkdl_output *output, int32_t *width, int32_t *height, int64_t *frameDuration, int64_t *timeScale,
                              int32_t *audioChannels);
/* Kit step 1: the three parts of mkdl_output_enable, for an app that orders them itself. enable_video also installs the completion
   callback. enable_audio: `sampleBits` 32 or 16, `streaming` 0 timestamped or 1 continuous. mkdl_output_enable is video, audio (32 bit,
   timestamped) and the audio preroll, in that order. */
int32_t mkdl_output_enable_video(mkdl_output *output, uint32_t mode, uint32_t pixelFormat, uint32_t flags);
int32_t mkdl_output_enable_audio(mkdl_output *output, int32_t audioChannels, int32_t sampleBits, int32_t streaming);
int32_t mkdl_output_disable_audio(mkdl_output *output);
int32_t mkdl_output_audio_preroll_begin(mkdl_output *output);
int32_t mkdl_output_audio_preroll_end(mkdl_output *output);
/* Clears the callback, disables audio and video and drops the pool. (Stopping playback is mkdl_output_stop.) */
int32_t mkdl_output_disable(mkdl_output *output);

/* Pool of `count` IOSurface-backed, Metal-compatible CVPixelBuffers in the enabled pixel format ('BGRA', '2vuy' or 'v210'), each wrapped
   once with CreateVideoFrameFromCVPixelBufferRef. Replaces an earlier pool. */
int32_t mkdl_output_create_pool(mkdl_output *output, int32_t count);
int32_t mkdl_output_pool_count(mkdl_output *output);
/* The CVPixelBufferRef of pool slot `index` (NOT retained; valid until the pool is dropped), or NULL. */
void *mkdl_output_pool_buffer(mkdl_output *output, int32_t index);
/* A free slot, now reserved for the caller; -1 when every slot is scheduled (the caller must not draw into a scheduled one). */
int32_t mkdl_output_pool_acquire(mkdl_output *output);
/* Kit step 1: takes THIS slot again when it is free (1), 0 when it is not: an app that re-schedules a frame whose bytes did not change. */
int32_t mkdl_output_pool_reserve(mkdl_output *output, int32_t index);
/* Gives an acquired slot back without scheduling it. */
void mkdl_output_pool_abandon(mkdl_output *output, int32_t index);
/* ScheduleVideoFrame(slot) plus the audio for the same span (48 kHz sample positions from displayTime, no drift: the span is
   floor(displayTime * 48000 / timeScale) up to floor((displayTime + duration) * 48000 / timeScale), exactly AudioTickFrames samples).
   T33: `audio` is the frame's block, prepared by the daemon's audio thread: `audioFrames` interleaved frames of the enabled channel
   count, 32-bit integers, starting at sample position `audioFrom`. The bridge uses it only when `audioFrom` and `audioFrames` are
   exactly the frame's span; anything else (NULL, a different span) schedules silence for the span and counts a late block. The
   samples are copied by the driver during the call, so the pointer need only be valid until this returns.
   The slot is free again only after its completion callback. On failure the slot is free again at once. */
int32_t mkdl_output_schedule(mkdl_output *output, int32_t poolIndex, int64_t displayTime, int64_t duration, int64_t timeScale,
                             int64_t tag, const int32_t *audio, int64_t audioFrom, int32_t audioFrames);
/* How many frames had silence scheduled although a block was offered (a block of the wrong span). */
int32_t mkdl_output_audio_wrong_span_blocks(mkdl_output *output);
/* The audio span of a frame: first sample position and sample count (the rule above), without a device. */
void mkdl_audio_span(int64_t displayTime, int64_t duration, int64_t timeScale, int64_t *from, int32_t *count);
/* Whether a block is exactly the frame's span. `wrongTrustsAnyBlock` != 0 is the NEGATIVE CONTROL: any block is believed. */
int32_t mkdl_debug_audio_block_usable(int32_t hasBlock, int64_t blockFrom, int32_t blockFrames, int64_t from, int32_t count,
                                      int32_t wrongTrustsAnyBlock);
/* Number of times the audio silence of a scheduled frame was refused, and the last such HRESULT (0 if none). The video
   schedule itself still answered S_OK: the frame is on the card. */
int32_t mkdl_output_audio_failures(mkdl_output *output, int32_t *lastHR);
/* Kit step 1: the video frame alone, and audio samples alone (stream times are the app's). Both may be called from any thread. */
int32_t mkdl_output_schedule_video(mkdl_output *output, int32_t poolIndex, int64_t displayTime, int64_t duration, int64_t timeScale,
                                   int64_t tag);
int32_t mkdl_output_schedule_audio(mkdl_output *output, const void *samples, uint32_t frames, int64_t streamTime, int64_t timeScale,
                                   uint32_t *written);
/* StartScheduledPlayback alone (mkdl_output_start ends the audio preroll first), with a speed. */
int32_t mkdl_output_start_playback(mkdl_output *output, int64_t at, int64_t timeScale, double speed);
/* Stops at a chosen stream time; *actual is the time the SDK stopped at. */
int32_t mkdl_output_stop_at(mkdl_output *output, int64_t at, int64_t timeScale, int64_t *actual);
int32_t mkdl_output_stream_time_speed(mkdl_output *output, int64_t timeScale, int64_t *time, double *speed);
int32_t mkdl_output_hardware_clock(mkdl_output *output, int64_t timeScale, int64_t *hardware, int64_t *timeInFrame, int64_t *ticksPerFrame);
/* Stops, ends any audio preroll, clears the completion callback (returns after one that runs), disables audio and video, drops the
   pool. Keeps the device and the held configuration. */
/* The hardware keyer (IDeckLinkKeyer), kit v0.1.5. Only while the video output is enabled: Enable(external) then SetLevel(level).
   External keying puts the fill on one SDI output and the key on the other; the frames must be 8-bit BGRA with alpha. Disabled again by
   mkdl_output_keyer_disable, and always BEFORE the video output by disable/release/close (an enabled keyer is turned off first).
   mkdl_output_keyer_disable returns the HRESULT of IDeckLinkKeyer::Disable; when it fails the keyer stays marked on (v0.2.0), so
   disable/release/close try again. A refused SetLevel in mkdl_output_keyer_enable disables the keyer before it returns. */
int32_t mkdl_output_keyer_enable(mkdl_output *output, int32_t external, uint8_t level);
int32_t mkdl_output_keyer_disable(mkdl_output *output);
int32_t mkdl_output_release(mkdl_output *output);
int32_t mkdl_output_start(mkdl_output *output, int64_t at, int64_t timeScale);
int32_t mkdl_output_stop(mkdl_output *output, int64_t timeScale);
/* GetScheduledStreamTime in `timeScale`; 0 when it cannot be read. */
int64_t mkdl_output_stream_time(mkdl_output *output, int64_t timeScale);

/* ---- discovery (hot-plug) ---------------------------------------------------------------------------------------- */

typedef struct {
    void *context;
    /* Also called once per device that is already attached when discovery starts. The JSON is a one-device snapshot (may be NULL). */
    void (*arrived)(void *context, int64_t persistentID, const char *snapshotJSON);
    void (*removed)(void *context, int64_t persistentID);
} mkdl_discovery_callbacks;

/* One IDeckLinkDiscovery serves the whole process (v0.2.0): installed at first use (this call, or an output with a removal
   callback) and kept until the process ends. stop removes the host's callbacks and leaves the discovery installed; a later start
   hears every attached device again. An installed discovery calls only on a hot-plug: no timer, no cost at rest.
   THREADS: the arrival of a device that is ALREADY attached when the host starts is delivered synchronously, on the CALLING thread,
   inside this call (while the hub's recursive lock is held), not on a driver thread; later arrivals and all removals come on a driver
   thread. So a handler must only hand the event to its owner's queue (as DeviceWatcher does), never block, and may call
   mkdl_discovery_stop() (the rest of the replay is then dropped). A device that arrives while the host is being registered can be
   delivered twice (once by the replay, once by the notification): treat a repeated arrival of the same PersistentID as an update
   (DeviceWatcher upserts). The replay reads a snapshot of every attached device, which a slow card makes longer, and holds the hub's
   lock, which also delays a removal for an open output: call this from the owner thread, never from the thread that schedules
   frames. */
int32_t mkdl_discovery_start(const mkdl_discovery_callbacks *callbacks);
void mkdl_discovery_stop(void);

/* ---- self-tests and counters (no device is opened by any of them) ------------------------------------------------ */

/* COM objects adopted and not yet released, across this file. Must be 0 when nothing is open, apart from the one discovery that
   is kept for the process once it was installed (v0.2.0). */
int32_t mkdl_debug_live_com(void);
/* 1: pretend the DeckLink runtime is missing (the iterator is never even created). 0: normal. */
void mkdl_debug_set_no_runtime(int32_t noRuntime);
/* Adopts and releases a fake COM object through the same wrapper the bridge uses and returns mkdl_debug_live_com() after.
   leak != 0 forgets one release (NEGATIVE CONTROL: the counter must then be 1; call mkdl_debug_com_selftest_cleanup after). */
int32_t mkdl_debug_com_selftest(int32_t leak);
void mkdl_debug_com_selftest_cleanup(void);
/* Calls every callback of `callbacks` from a std::thread (completion with results 0..3 and tags 100..103, removed,
   changing(1), activated with a synthetic snapshot). Joins before returning. */
void mkdl_debug_fire_callbacks_from_thread(const mkdl_callbacks *callbacks);

/* The hot-plug hub alone (v0.2.0), over a FAKE discovery that counts installs and never calls the SDK. Begin refuses
   (MKDL_E_BAD_STATE) while a real discovery is installed; end leaves the hub empty and real again. cycle_output subscribes and
   unsubscribes a stand-in output, as open and close do (hold_output keeps one open). fake_attach makes the fake discovery report an attached device.
   set_mutation(uninstallWhenIdle, noReplay): 1, 1 is the old behaviour (NEGATIVE CONTROLS); 0, 0 is the kit's. */
int32_t mkdl_debug_hub_fake_begin(void);
void mkdl_debug_hub_fake_end(void);
int32_t mkdl_debug_hub_installs(void);
void mkdl_debug_hub_cycle_output(void);
/* 1: a stand-in output stays subscribed (an open output); 0: it unsubscribes. */
void mkdl_debug_hub_hold_output(int32_t open);
void mkdl_debug_hub_fake_attach(int64_t persistentID);
void mkdl_debug_hub_set_mutation(int32_t uninstallWhenIdle, int32_t noReplay);
/* The next fake InstallDeviceNotifications fails once (E_FAIL); a failed install must not keep the discovery marked as installed.
   mutation != 0 keeps the old behaviour (NEGATIVE CONTROL). */
void mkdl_debug_hub_fail_next_install(void);
void mkdl_debug_hub_set_install_mutation(int32_t keepInstalledOnFailure);
/* The keyer's enable and disable steps over a fake keyer whose SetLevel and then rollback Disable fail once. 0: a later disable
   reaches it and it ends off. 1: the later disable never reached it. 2: still keying. mutation != 0: the old behaviour. */
int32_t mkdl_debug_keyer_rollback(int32_t mutation);
/* 1: the replay of attached devices does not re-check the host between arrivals (a host that stopped itself still hears the rest;
   NEGATIVE CONTROL). 0: the kit's. */
void mkdl_debug_hub_set_replay_mutation(int32_t noRecheck);
/* v0.2.0 (K5, K11): one fake device arrives (and is removed) through the hub's own arrival and removal code, with a host started by
   mkdl_discovery_start over the fake discovery. Bit i of `failedReadsMask` makes the i-th read of the device's PersistentID fail:
   read 0 is the arrival callback's, read 1 the arrival snapshot's, read 2 the removal's. The host gets ONE PersistentID per arrival
   (the snapshot's when readable, else the callback's), the same one in the snapshot JSON ("identitySource"). Round 14: the hub keeps
   no record; the removal reports read 2 (its own) when it succeeds, else 0, never the arrival's ID. */
void mkdl_debug_hub_fake_device_arrive(int64_t persistentID, uint32_t failedReadsMask);
void mkdl_debug_hub_fake_device_remove(void);

/* The slot bookkeeping of the pool, alone. `wrongFreeOnSchedule` != 0 builds the NEGATIVE CONTROL: a slot is freed the moment it
   is scheduled instead of when it completes. States: 0 free, 1 acquired, 2 scheduled. */
typedef struct mkdl_pool_state mkdl_pool_state;
mkdl_pool_state *mkdl_pool_state_create(int32_t count, int32_t wrongFreeOnSchedule);
void mkdl_pool_state_destroy(mkdl_pool_state *pool);
int32_t mkdl_pool_state_acquire(mkdl_pool_state *pool);
void mkdl_pool_state_scheduled(mkdl_pool_state *pool, int32_t index, int64_t tag);
/* The completion feed: returns the tag, or -1 when the slot was not scheduled. */
int64_t mkdl_pool_state_complete(mkdl_pool_state *pool, int32_t index);
void mkdl_pool_state_abandon(mkdl_pool_state *pool, int32_t index);
/* Maps (video HRESULT, audio HRESULT) to what mkdl_output_schedule answers; *audioFailureIncrement is 1 when the audio counter
   goes up. wrongReturnsAudio != 0 is the NEGATIVE CONTROL: the old behaviour, which answered the audio HRESULT. */
int32_t mkdl_debug_schedule_outcome(int32_t videoHR, int32_t audioHR, int32_t wrongReturnsAudio, int32_t *audioFailureIncrement);
int32_t mkdl_pool_state_get(mkdl_pool_state *pool, int32_t index);
int32_t mkdl_pool_state_reserve(mkdl_pool_state *pool, int32_t index);

/* v0.2.0 (round 8, checks only, fake discovery). Detached only: they act on the fake hub (mkdl_debug_hub_fake_begin) and on nothing else.
   fake_device_set_id: the fake arrival device answers `persistentID` from now on (its read counter and failed-read mask stay).
   A fake arrival device that is attached when a host starts is replayed to it like a real one (reads continue to count from the
   arrival's). set_fake_hook_mutation: bit 1 makes the removal read the stand-in output as an Output, bit 2 lets the fake arrive/remove
   hooks run outside fake mode (NEGATIVE CONTROLS of the old behaviour); 0 is the kit's. counts(0): subscribers a removal looked at,
   counts(1): times a removal read the stand-in output as an Output (must stay 0), counts(2): always 0 since round 14 (the hub keeps no record). */
void mkdl_debug_hub_fake_device_set_id(int64_t persistentID);
void mkdl_debug_hub_set_fake_hook_mutation(int32_t mask);
int32_t mkdl_debug_hub_counts(int32_t which);

/* v0.2.0 (round 9, checks only, fake discovery; detached only: no handle is involved).
   Hook mutation bits (mkdl_debug_hub_set_fake_hook_mutation), added to 1 and 2 above: bit 2 now lifts the fake-mode guard only while
   no live discovery is installed; bit 4 makes the replay read the next device before it checks that the host still listens; bit 8 (retired
   in round 14) made a removal forget its entry by interface address only; bit 16 makes the fake hooks check the mode before they take the hub's lock; bit 32 makes bit 2 lift the guard
   also while a live discovery is installed (the old behaviour).
   set_fake_op_pause: `pause` runs inside the next fake arrive/remove right after its mode check (NULL: off).
   try_end_fake: from another thread, inside `pause`: ends fake mode and subscribes the stand-in if the hub's lock is free (1), or
   changes nothing because it is held (0); -1 unless the runtime is switched off (mkdl_debug_set_no_runtime).
   simulate_live(1): the hub looks as if a live discovery were installed (no SDK call), 0 undoes it; -1 in fake mode or with the
   runtime on. */
void mkdl_debug_hub_set_fake_op_pause(void (*pause)(void));
int32_t mkdl_debug_hub_try_end_fake(void);
int32_t mkdl_debug_hub_simulate_live(int32_t on);

/* v0.2.0 (round 10, checks only, detached only: no handle is involved).
   Round 14: the hub keeps no record of what it told the host. A removal matches outputs by COM identity (the pointer
   QueryInterface(IUnknown) answers) or by its own PersistentID read.
   fake_device_same_card_as_iterator(i): the fake arrival device is the same card (one COM identity) as the fake iterator's device i,
   though a separate object; -1 gives it its own identity again.
   No debug hook alters a hub that has a live discovery installed (a genuine one, or the stand-in below): set_no_runtime, simulate_live,
   fake_begin, fake_end, hold_output, cycle_output, fake_attach, the fake arrive/remove hooks (whatever their mutation bits),
   try_end_fake and every set_*mutation do nothing then (set_fake_hook_mutation keeps only bit 64 for the stand-in).
   simulate_live(2): builds a stand-in for a REAL discovery: installed, one live subscriber, owned apart from the simulated flag
   (simulate_live(1)); needs no runtime switch. end_stand_in_live undoes only that stand-in. Hook mutation bit 64 (NEGATIVE CONTROL)
   makes the stand-in unguarded like a simulated flag; 128 matches a removal to outputs by raw interface address instead of COM identity;
   256 and 512 acted on the hub's records and are retired (rounds 13 and 14).
   get_no_runtime: the runtime switch (1: pretending the runtime is missing). counts(3..9): subscribers, installed, fake devices
   attached, fake mode, old-behaviour switches (bit 0 uninstall when idle, 1 no replay, 2 keep installed on failure, 3 no recheck,
   4 fail next install), the hook mutation mask, the runtime switch. */
void mkdl_debug_hub_fake_device_same_card_as_iterator(int32_t index);
void mkdl_debug_hub_end_stand_in_live(void);
int32_t mkdl_debug_get_no_runtime(void);

/* v0.2.0 (round 11, checks only, detached only: no handle is involved).
   THE HUB LATCH replaces the per-hook live-discovery guards. One process-wide state: undecided, check mode, real. The first debug hook
   that can alter the hub (every mkdl_debug_hub_* hook except the read-only counts/installs, mkdl_debug_set_no_runtime,
   DLKEngineSnapshotSetMutation, DLKEngineSnapshotFakeIteratorBegin, DLKEngineFakeArrivalCountedMode) moves undecided to check mode;
   installing a REAL discovery moves undecided to real. Real: every one of those hooks does nothing. Check mode: a real discovery is
   never installed: mkdl_discovery_start answers MKDL_E_BAD_STATE (no host is kept) and an output's removal subscription installs
   nothing. One compare-and-swap decides, so neither a concurrent nor a sequential order lets a hook act on a real discovery.
   simulate_live(2) and end_stand_in_live are retired (the stand-in for a real discovery is not needed: check mode never has one);
   simulate_live(2) answers -1, end_stand_in_live does nothing. Hook mutation bit 64 is unused. Bits 1024 (the hub holds no reference
   on the object it keys a device by: the round-10 behaviour) and 2048 (the hub never releases what it holds) are NEGATIVE CONTROLS.
   A latch can be created alone to prove its transitions: latch_enter(l, 0) asks for check mode, (l, 1) for real; the answer is 1 when
   the latch is then in the asked mode, 0 when the other mode already won. latch_state: 0 undecided, 1 check, 2 real.
   latch_mark_process_real moves the PROCESS latch undecided to real (it only restricts: every hook then does nothing); 1 when the
   process is real afterwards, 0 when check mode had already won. latch_process_state is the process latch's state. */
typedef struct mkdl_hub_latch mkdl_hub_latch;
mkdl_hub_latch *mkdl_debug_latch_create(void);
void mkdl_debug_latch_destroy(mkdl_hub_latch *latch);
int32_t mkdl_debug_latch_enter(mkdl_hub_latch *latch, int32_t real);
int32_t mkdl_debug_latch_state(mkdl_hub_latch *latch);
int32_t mkdl_debug_latch_mark_process_real(void);
int32_t mkdl_debug_latch_process_state(void);
/* The process latch's decision about installing a REAL discovery, asked without any SDK call: 1 refused (check mode), 0 allowed
   (real), -1 undecided (not asked: asking would decide). Hook mutation bits 4096 (a latch without compare-and-swap, for latch_enter)
   and 8192 (the install does not consult the latch, for this probe) are NEGATIVE CONTROLS. The test marker latch_mark_process_real
   also makes the process never call the SDK's discovery, so proving the hooks are no-ops cannot create a real one. */
int32_t mkdl_debug_hub_real_install_gate(void);

/* v0.2.0 (round 12, checks only, detached only). hub_lock_held: 1 when the calling thread holds the hub's lock, else 0 (read-only).
   hub_forbid_sdk_discovery: from now on this process never calls the SDK's discovery (it only restricts, like
   latch_mark_process_real, and decides no latch); mkdl_discovery_start in a check-mode process then runs the install's own gate
   without any SDK call: MKDL_E_BAD_STATE is the refusal. Hook mutation bits 16384 (the hub keeps an entry for an ID 0 or unread
   announcement, as before round 12) and 32768 (a displaced object is released under the hub's lock) are NEGATIVE CONTROLS.
   Round 14: the hub keeps no record; a removal reports its own read, else 0. 16384 and 32768 are retired no-ops. */
int32_t mkdl_debug_hub_lock_held(void);
void mkdl_debug_hub_forbid_sdk_discovery(void);

/* v0.2.0 (round 14, checks only, fake mode only, detached): probe_output(persistentID, iteratorDevice) subscribes one inert Output
   under that PersistentID (0 removes it; iteratorDevice >= 0 gives it that device of the fake iterator, -1 none) and returns 1 when
   subscribed. probe_output_gone: 1 when a removal marked it gone, 0 when not, -1 when there is none. */
int32_t mkdl_debug_hub_probe_output(int64_t persistentID, int32_t iteratorDevice);
int32_t mkdl_debug_hub_probe_output_gone(void);

#ifdef __cplusplus
}
#endif

#endif /* DLK_DECKLINK_OUTPUT_H */
