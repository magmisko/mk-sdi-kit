#ifndef DLK_DECKLINK_INPUT_H
#define DLK_DECKLINK_INPUT_H

#include <stdint.h>

#include "decklink_output.h"

#ifdef __cplusplus
extern "C" {
#endif

/* C API over ONE DeckLink capture input (T31, docs/briefs/T31-decklink-capture.md). The Swift side is Sources/MKWallDeckLink
   (RealDeckLinkInput, DeckLinkInputSource). Same conventions as decklink_output.h: results are HRESULTs (0 = S_OK) or one of the
   MKDL_E_* codes, a device is chosen by PersistentID only, COM lifetimes are balanced, and the shells that DeckLink calls are never
   destroyed (they are detached and re-used).

   THE PICTURE PATH (zero copy). EnableVideoInputWithAllocatorProvider gets an allocator whose buffers are IOSurface-backed,
   Metal-compatible CVPixelBuffers of a POOL made here (format '2vuy', 'v210' or 'BGRA'). The driver writes the picture into a pool
   buffer, `VideoInputFrameArrived` finds out which one by the address of its bytes, and hands the owner the pool INDEX, its
   GENERATION and the CVPixelBuffer itself (`buffer`). Nothing is copied. A pool buffer is free again when the driver has released it
   AND the owner has called mkdl_input_buffer_release for it. When the driver asks for a buffer and none is free, the `reclaim`
   callback gives the owner the chance to release the ones it no longer uses; if there still is none the allocation fails (the driver
   drops the frame) and it is counted.
   LIMIT (card run 2026-11-28, Recorder 3G): the driver keeps the buffers it took (about 13) and fills them again in turn without
   asking the allocator (18 allocations in 35 s at 1080p50). The owner's hold only stops the allocator from handing a buffer out
   again; it does not stop the driver from refilling a buffer it still holds. A picture is therefore stable only until the driver
   comes round to that buffer again (about its queue depth in frames): use or copy it within that, and expect the same
   generation and index to be delivered again with a new picture. Not yet measured on a card with a changing input.

   THE CALLBACK RULE. mkdl_input_callbacks.frame runs on the driver's thread inside VideoInputFrameArrived. Everything this file does
   there is a few atomic operations, one lock that is never held by anybody who waits for the driver, and the copy of the audio into
   a preallocated queue: no allocation, no Metal, no logging. The owner's `frame` function must keep to the same rule.

   THE AUDIO PATH. EnableAudioInput(48 kHz, 32-bit integer, channels). Each packet is copied into a preallocated single-producer
   single-consumer queue of blocks (mkdl_input_audio_*); the owner's writer thread drains it. Each block carries the HOST TIME of
   its first sample: the frame's hardware reference timestamp turned into host time, plus the packet's offset from the frame on the
   input's 48 kHz stream clock. */

typedef struct mkdl_input mkdl_input;

typedef struct {
    /* Which pool generation `poolIndex` belongs to (every change of the pool geometry starts a new one). */
    int32_t generation;
    /* The pool buffer that holds the picture, or -1 when the frame carries no signal or its buffer is not one of ours. */
    int32_t poolIndex;
    /* The address of the CVPixelBuffer that really carries the picture. For a frame of the CURRENT generation it equals
       mkdl_input_buffer(poolIndex) unless the bridge is built to copy (the NEGATIVE CONTROL of the zero-copy check). A frame can
       also come from a retired pool (`generation` older than mkdl_input_pool_generation, see mkdl_input_buffer_release): then
       mkdl_input_buffer(poolIndex) is ANOTHER buffer of the current pool. Use this pointer (retain it inside the callback to keep
       it) and release with this frame's generation and index. */
    const void *buffer;
    int32_t noSignal;
    /* mach_absolute_time units: when the frame was captured (hardware timestamp turned into host time). */
    uint64_t hostTime;
    /* mach_absolute_time units: when the callback ran. */
    uint64_t arrivedHostTime;
    /* The frame's time on the input's 48 kHz stream clock (the clock of the audio packets). */
    int64_t streamTime;
    int32_t width;
    int32_t height;
    /* The display mode the input is enabled with (FourCC value) and whether the frame has an audio packet that was queued. */
    uint32_t mode;
    int32_t audioQueued;
} mkdl_input_frame_info;

typedef struct {
    uint32_t mode;             /* FourCC value of the detected display mode */
    int32_t width;
    int32_t height;
    int64_t frameDuration;
    int64_t timeScale;
    uint32_t fieldDominance;   /* bmdLowerFieldFirst 'lowr', bmdUpperFieldFirst 'uppr', bmdProgressiveFrame 'prog', 'psf ', 'unkn' */
    uint32_t detectedFlags;    /* BMDDetectedVideoInputFormatFlags: YCbCr422 1, RGB444 2, 12 bit 8, 10 bit 16, 8 bit 32 */
    uint32_t events;           /* BMDVideoInputFormatChangedEvents: mode 1, field dominance 2, colour space 4 */
} mkdl_input_format;

typedef struct {
    void *context;
    /* A frame arrived. Driver thread; see THE CALLBACK RULE. */
    void (*frame)(void *context, const mkdl_input_frame_info *info);
    /* The detected format changed (format detection on). Driver thread. The owner restarts the input from another thread. */
    void (*formatChanged)(void *context, const mkdl_input_format *format);
    /* The driver wants a buffer and none is free: release the ones you no longer use (mkdl_input_buffer_release). */
    void (*reclaim)(void *context);
    /* The pool was (re)made: fetch the buffers again. Not called on the frame path. */
    void (*poolChanged)(void *context);
} mkdl_input_callbacks;

enum {
    MKDL_INPUT_MUTATION_NONE = 0,
    /* NEGATIVE CONTROL of the zero-copy check: the picture is copied into a fresh buffer and that buffer is reported. */
    MKDL_INPUT_MUTATION_COPY_INTO_FRESH_BUFFER = 1,
    /* NEGATIVE CONTROL of the callback-discipline check: one allocation per frame. */
    MKDL_INPUT_MUTATION_ALLOCATE_PER_FRAME = 2,
    /* NEGATIVE CONTROL of the recycling check: the reclaim callback is never called, so the pool runs dry. */
    MKDL_INPUT_MUTATION_NEVER_RECLAIM = 3,
    /* NEGATIVE CONTROL of the access check (finding 54 of MK Wall): the frame's bytes are read without StartAccess, as before v0.1.6. */
    MKDL_INPUT_MUTATION_NO_START_ACCESS = 4,
    /* NEGATIVE CONTROL of the re-enable check (finding 64 of MK Wall): a same-geometry enable keeps the current pool although the
       driver still holds buffers of it, as before 0.2.0. */
    MKDL_INPUT_MUTATION_REENABLE_KEEPS_POOL = 5,
    /* NEGATIVE CONTROL of the slot-release check (review finding 1 and 2): the owner and the driver release a buffer with the old two
       flags (each decides on its own whether to clear `claimed`), so both can clear it and the slot is handed out twice. It binds the
       pools made while it is set (set it before mkdl_input_enable); other inputs and older pools are not affected. */
    MKDL_INPUT_MUTATION_TWO_FLAG_RELEASE = 6,
    /* NEGATIVE CONTROL of the detached driver model (finding 11): the simulated driver does not count the buffers the enable took as
       its queue, so they are counted twice. */
    MKDL_INPUT_MUTATION_SIM_DOUBLE_COUNTS_ENABLE_QUEUE = 7,
    /* NEGATIVE CONTROL of the peak counter (finding 12): driverHeldPeak scans only the pool that is allocating from. */
    MKDL_INPUT_MUTATION_PEAK_CURRENT_POOL_ONLY = 8,
    /* NEGATIVE CONTROL of the retired-pool purge: the owner-side calls do not drop an idle retired pool. */
    MKDL_INPUT_MUTATION_NO_OWNER_SIDE_PURGE = 9,
    /* NEGATIVE CONTROL of the pool lifetime (Codex review 3): a retired pool is erased although an allocator, owner-release or frame
       call is in flight, and close does not wait for them (the behaviour of 0.1.0 to 0.2.0-pre). */
    MKDL_INPUT_MUTATION_PURGE_IGNORES_IN_FLIGHT = 10,
    /* NEGATIVE CONTROLS of the owner-side purge, one call site each: mkdl_input_enable / mkdl_input_disable / mkdl_input_counters_get
       does not drop an idle retired pool (the other two still do). */
    MKDL_INPUT_MUTATION_NO_PURGE_IN_ENABLE = 11,
    MKDL_INPUT_MUTATION_NO_PURGE_IN_DISABLE = 12,
    MKDL_INPUT_MUTATION_NO_PURGE_IN_COUNTERS = 13,
    /* NEGATIVE CONTROLS of the detached driver model: a re-enable keeps the queue of the old generation (the simulated driver then
       delivers obsolete buffers); debug_simulate_frame does not require an enabled input. */
    MKDL_INPUT_MUTATION_SIM_KEEPS_OLD_QUEUE = 14,
    MKDL_INPUT_MUTATION_SIM_FRAME_IGNORES_ENABLED = 15
};

/* More NEGATIVE CONTROLS (Codex review 4). Appended in their own enum so the lines above stay byte for byte. */
enum {
    /* mkdl_input_close called from inside a callback of the same input proceeds (and waits for its own in-flight scope). */
    MKDL_INPUT_MUTATION_CLOSE_IN_CALLBACK_PROCEEDS = 16,
    /* mkdl_input_debug_checksum, debug_simulate_frame, debug_hold_buffer and debug_simulate_driver load the pool without the in-flight guard. */
    MKDL_INPUT_MUTATION_POOL_WALKS_UNGUARDED = 17,
    /* mkdl_input_debug_release_step decides "later phases exist" from the CURRENT pool's legacy flag, before the lock. */
    MKDL_INPUT_MUTATION_RELEASE_STEP_USES_CURRENT_POOL = 18,
    /* mkdl_input_debug_slot op 3 performs all `count` releases instead of stopping at zero references. */
    MKDL_INPUT_MUTATION_SLOT_RELEASE_PAST_ZERO = 19
};

/* More NEGATIVE CONTROLS (Codex review 5). */
enum {
    /* mkdl_input_close is refused only when the INNERMOST running callback of the calling thread belongs to the same input (the guard
       of 0.2.0-pre: X's close from Y's callback, nested under X's, proceeded). */
    MKDL_INPUT_MUTATION_CLOSE_INNERMOST_CALLBACK_ONLY = 20
};

/* More NEGATIVE CONTROLS (round 7: K6, K7). */
enum {
    /* mkdl_input_enable answers MKDL_E_UNSUPPORTED for every failed display-mode read, even on a card that is gone (before round 7). */
    MKDL_INPUT_MUTATION_MODE_FAILURE_IS_UNSUPPORTED = 21,
    /* mkdl_input_counters_get reads the audio queue and audioEnabled without the audio lock that enable / disable take (before round 7). */
    MKDL_INPUT_MUTATION_COUNTERS_WITHOUT_AUDIO_LOCK = 22,
    /* Round 8 (K6): mkdl_input_enable judges the pixel format before the gone flag, so a gone handle with an unsupported format answers
       MKDL_E_UNSUPPORTED. */
    MKDL_INPUT_MUTATION_GONE_AFTER_FORMAT_CHECK = 23,
    /* Round 8 (K7): mkdl_input_enable holds the audio lock across the attribute query and EnableAudioInput (before round 8). */
    MKDL_INPUT_MUTATION_AUDIO_LOCK_ACROSS_SDK_CALLS = 24,
    /* Round 9: a channel change frees the old audio queue at once and audio_release goes to the current queue, so a peeked block is
       freed under the writer and its release consumes the new queue's block (before round 9). */
    MKDL_INPUT_MUTATION_AUDIO_FREE_AT_ONCE = 25,
    /* Round 9: mkdl_input_enable takes the audio lock right after pause point 6, so it is held across the SDK calls (point 7). */
    MKDL_INPUT_MUTATION_AUDIO_LOCK_AFTER_PAUSE = 26,
    /* Round 10: the round-9 audio rule: no reference is taken by peek, wait or the frame path; a retired queue is freed at disable
       whenever no block is held (audioHeld is empty). */
    MKDL_INPUT_MUTATION_AUDIO_ROUND9_RULE = 27,
    /* Round 11: a second audio_peek while a block is held exchanges the hold for the newest queue's block and drops the first
       queue's reference (round 10), so the first samples can be freed before audio_release. */
    MKDL_INPUT_MUTATION_AUDIO_PEEK_EXCHANGE = 28
};

/* Card run 2026-11-28: after a same-geometry re-enable the Recorder 3G's driver keeps filling the buffers of the retired pool.
   NEGATIVE CONTROLS: the frame callback looks for the buffer in the current pool only (every such frame is foreign, the 0.2.0
   behaviour before this fix); buffer_release ignores a generation other than the current one. */
enum {
    MKDL_INPUT_MUTATION_FRAME_CURRENT_POOL_ONLY = 29,
    MKDL_INPUT_MUTATION_RELEASE_CURRENT_GENERATION_ONLY = 30
};

typedef struct {
    int64_t framesDelivered;
    int64_t framesNoSignal;
    /* Frames whose buffer was not found in the pool (nothing is delivered for them). */
    int64_t foreignFrames;
    /* AllocateVideoBuffer found no free buffer even after `reclaim`. */
    int64_t allocationFailures;
    int64_t audioBlocksQueued;
    /* Audio packets dropped because the queue was full or the packet too large. */
    int64_t audioBlocksDropped;
    int32_t poolGeneration;
    int32_t poolCount;
    int32_t audioChannels;
    int32_t audioEnabled;
    /* Added in 0.2.0 (appended; the fields above are unchanged). */
    /* Every AllocateVideoBuffer call of the driver (allocationFailures of them were refused). */
    int64_t allocationRequests;
    /* mkdl_input_enable calls the driver refused (E_OUTOFMEMORY 0x80000002 when the pool was still full of the old queue). */
    int64_t reenableRefusals;
    /* Bytes of the current pool. */
    int64_t poolBytes;
    /* High-water marks, seen at each allocation. driverHeldPeak: buffers the driver holds (a reference not yet released) over the
       current pool AND the retired pools of older generations, so a re-enable that leaves 11 buffers in each of two generations
       reads 22; it is a sample (the slots are read one after another, and a sample taken while a pool is being replaced counts the
       current pool only). ownerHeldPeak: buffers of the current pool the owner holds (not yet released). */
    int32_t driverHeldPeak;
    int32_t ownerHeldPeak;
} mkdl_input_counters;

/* ---- the device ------------------------------------------------------------------------------------------------ */

/* Opens the input side of the device with this PersistentID (MKDL_E_NO_RUNTIME / MKDL_E_NO_DEVICE / MKDL_E_UNSUPPORTED otherwise). */
int32_t mkdl_input_open(int64_t persistentID, mkdl_input **out);
/* Stops what this handle started and releases every COM object. Returns only after no callback is running. Safe on NULL.
   Contract (as for any C handle): call it on the owner thread, AFTER every other owner-side user of the handle has stopped (the render
   thread that calls mkdl_input_buffer_release, any thread that calls a getter or a counter); a call racing close is a caller error.
   NEVER call it from a callback (frame, reclaim, poolChanged, formatChanged): close waits for the callback it is in, so it would
   wait for itself. Hand the close off to the owner thread instead. A call made from inside ANY capture callback (of this input
   or of another one, at any nesting depth, on the calling thread) is detected: it logs an os_log fault and returns WITHOUT closing
   (the handle stays open and the owner's later close succeeds). The detection uses a fixed table, no thread-local storage and no
   allocation: the first callback on a new driver thread allocates nothing. */
void mkdl_input_close(mkdl_input *input);
/* Capability snapshot of the device as JSON (mkwall-devices --dump shape, one device). Caller frees with free(). */
char *mkdl_input_snapshot_json(mkdl_input *input);
/* bmdDeckLinkStatusBusy bits (1 capture, 2 playback), or -1 when it cannot be read. */
int64_t mkdl_input_busy(mkdl_input *input);
/* Set before mkdl_input_enable. Copied. */
void mkdl_input_set_callbacks(mkdl_input *input, const mkdl_input_callbacks *callbacks);
/* Tells the input its device is gone (an app calls this when its device watcher reports the removal). From then on
   mkdl_input_enable answers MKDL_E_NO_DEVICE at once, so the app stops retrying a dead handle and waits for the device to come back
   (close this handle, open a new one). Idempotent, safe on NULL, never undone for this handle. The input also finds out by itself
   when a display-mode read fails AND the device then no longer answers a read of its own PersistentID; see mkdl_input_enable. */
void mkdl_input_mark_gone(mkdl_input *input);
/* Set before the first mkdl_input_enable: how many buffers the pool has (2 to 64). Without it the default is computed from a byte
   budget per input: 20 buffers, lowered to fit 160 MB, but never fewer than 16 (1080p 2vuy and v210 20, 1080p BGRA 19, 2160p in
   every format 16). The 160 MB is a target, not a cap: the floor of 16 wins over it (16 buffers of 2160p BGRA are 531 MB, of 2160p
   v210 354 MB, of 2160p 2vuy 265 MB). The default 20 is measured: on the Recorder 3G the driver keeps 13 buffers queued at 1080p50
   and 1080p60 (2vuy and v210), and 16, 20 and 24 had no refusal. 2160p is not measured (no 6G/12G card). Calling this overrides
   the computed default. */
void mkdl_input_set_pool_size(mkdl_input *input, int32_t count);
/* The pool size mkdl_input_enable makes without mkdl_input_set_pool_size, for a mode of this size (0 for an unknown format). */
int32_t mkdl_input_default_pool_count(uint32_t pixelFormat, int32_t width, int32_t height);
/* Test hook: one of the MKDL_INPUT_MUTATION_* values. */
void mkdl_input_set_mutation(mkdl_input *input, int32_t mutation);

/* ---- held IDeckLinkConfiguration (the input connector, M0: set every parameter and keep it held) ------------------- */

int32_t mkdl_input_config_open(mkdl_input *input);
int32_t mkdl_input_config_set_flag(mkdl_input *input, uint32_t id, int32_t value);
int32_t mkdl_input_config_get_flag(mkdl_input *input, uint32_t id, int32_t *value);
int32_t mkdl_input_config_set_int(mkdl_input *input, uint32_t id, int64_t value);
int32_t mkdl_input_config_get_int(mkdl_input *input, uint32_t id, int64_t *value);
int32_t mkdl_input_config_write(mkdl_input *input);
void mkdl_input_config_release(mkdl_input *input);

/* ---- capture ----------------------------------------------------------------------------------------------------- */

/* Makes the pool for the mode and EnableVideoInputWithAllocatorProvider(mode, pixelFormat, format detection if asked), then
   EnableAudioInput(48 kHz, 32 bit, channels) the first time. Calling it again while enabled is the format-change path (SDK manual
   2.4.6: pause, enable with the new mode, flush, start). `audioChannels` is rounded down to 2, 8 or 16 and capped by the device;
   an audio failure leaves the input running without audio (mkdl_input_counters.audioEnabled says 0).
   Failure answers (round 7, K6): MKDL_E_NO_DEVICE when the device is gone: mkdl_input_mark_gone was called, or the display-mode read
   failed and the device then does not answer a read of its own PersistentID either (a pulled card). MKDL_E_UNSUPPORTED when the
   mode read failed on a device that still answers (a mode the card does not have): retrying the same mode will not help, a dead
   handle is NO_DEVICE and is worth retrying only on a new handle once the device is back. Both are NOT retryable on this handle. */
int32_t mkdl_input_enable(mkdl_input *input, uint32_t mode, uint32_t pixelFormat, int32_t formatDetection, int32_t audioChannels);
int32_t mkdl_input_start(mkdl_input *input);
int32_t mkdl_input_pause(mkdl_input *input);
int32_t mkdl_input_flush(mkdl_input *input);
/* Stops the streams and disables audio and video. */
int32_t mkdl_input_disable(mkdl_input *input);
void mkdl_input_counters_get(mkdl_input *input, mkdl_input_counters *out);

/* The pool. `generation` as in mkdl_input_frame_info. The CVPixelBufferRef is NOT retained and is valid only until the pool is
   replaced: the next enable that changes the geometry or the size, and also a same-geometry enable while the driver still holds
   buffers of the pool (both start a new generation and call `poolChanged`). The owner retains the ones it keeps. A retired pool is
   freed by the next enable, disable or counters_get that is made while no call is in flight (the frame callback holds that guard
   across the application's own frame callback, so a call made during it frees nothing and the pool waits for the next one); no time
   bound is promised, and a long-lived guarded call pins every generation retired meanwhile.
   Allocator geometry: one allocator object serves every geometry of the input. An allocation that started for the old geometry and
   loads the pool only after a re-enable published a smaller pool gets a buffer of the new size. Inherited since 0.1.0 and not seen on a
   card (the SDK manual's format-change order is pause, enable, flush, start, which should leave no old allocation in flight; not
   proven); on the hardware list. The reference count of a buffer would carry into the owner bit only at 2^31 outstanding AddRefs. */
int32_t mkdl_input_pool_generation(mkdl_input *input);
/* The CURRENT pool only: for a frame of a retired generation use the frame's `buffer`, not mkdl_input_buffer(poolIndex). */
int32_t mkdl_input_buffer_count(mkdl_input *input);
void *mkdl_input_buffer(mkdl_input *input, int32_t index);
/* The owner no longer uses the picture of buffer `index` of pool `generation`: the current pool, or a retired pool that is still
   kept (a frame can come from one, see below). No effect for a generation that is already freed.
   Card run 2026-11-28: after a same-geometry re-enable that starts a new generation (the driver still held buffers), the Recorder
   3G's driver keeps filling the buffers it took from the retired pool. Such a frame is delivered with the RETIRED pool's generation
   and its own buffer (only when that pool has the current geometry; else it is foreign). An owner must not drop a frame because its
   generation is not mkdl_input_pool_generation(). At most 32 pools are kept for this lookup; a frame in a pool beyond that is foreign. */
void mkdl_input_buffer_release(mkdl_input *input, int32_t generation, int32_t index);

/* ---- audio queue (single consumer: the owner's writer thread) ------------------------------------------------------ */

typedef struct {
    uint64_t hostTime;      /* host time of the first sample frame */
    int64_t streamTime;     /* the packet's time on the 48 kHz stream clock */
    int32_t frames;         /* sample frames */
    int32_t channels;       /* interleaved 32-bit integers per frame */
    const int32_t *samples; /* valid until mkdl_input_audio_release */
} mkdl_input_audio_block;

/* The oldest block, or 0 when the queue is empty. Round 11: a peek while a block is still held (no release yet) returns that same
   block again (same samples pointer) and takes nothing else, so the first pointer stays valid until mkdl_input_audio_release. */
int32_t mkdl_input_audio_peek(mkdl_input *input, mkdl_input_audio_block *out);
/* Frees the block mkdl_input_audio_peek returned. */
void mkdl_input_audio_release(mkdl_input *input);
/* Waits up to `timeoutMs` for a block; 1 when the queue is not empty. */
int32_t mkdl_input_audio_wait(mkdl_input *input, int32_t timeoutMs);
/* Round 9: the samples of a peeked block stay valid until its release even when a channel change replaces the queue, and the release
   applies to the queue the block was peeked from. Round 10: the queue is reference-counted: peek holds it until its release, wait for
   its whole sleep and the frame path while it pushes; a replaced queue is freed when its last reference is gone and no peek, wait
   or frame is between its pointer load and its reference (reaped at release, wait's end and disable; at close at the latest). */
/* Detached only (checks): 1 while the queue of the block peeked and not yet released still exists; 0 otherwise. */
int32_t mkdl_input_debug_audio_held_alive(mkdl_input *input);
/* Detached only (checks): audio queues destroyed so far on this input. */
int32_t mkdl_input_debug_audio_destroyed(mkdl_input *input);
/* Detached only (checks): audio queues the input still owns (current and retired). */
int32_t mkdl_input_debug_audio_queue_count(mkdl_input *input);

/* ---- the audio queue's wake-up on its own (T40, m2; no device) -------------------------------------------------------- */

typedef struct mkdl_audio_queue_test mkdl_audio_queue_test;
/* `legacyNotify` 1: the old condition-variable protocol, notify without the mutex (the NEGATIVE CONTROL). */
mkdl_audio_queue_test *mkdl_audio_queue_test_create(int32_t legacyNotify);
void mkdl_audio_queue_test_destroy(mkdl_audio_queue_test *queue);
/* One small block from the "driver's thread". 1 when queued. */
int32_t mkdl_audio_queue_test_push(mkdl_audio_queue_test *queue);
/* Frees every queued block; returns how many. */
int32_t mkdl_audio_queue_test_drain(mkdl_audio_queue_test *queue);
/* The next `count` waits run `push` in the window between "the queue is empty" and "block", on the waiting thread. */
void mkdl_audio_queue_test_push_in_window(mkdl_audio_queue_test *queue, int32_t count);
/* The consumer's wait: 1 when the queue is not empty. */
int32_t mkdl_audio_queue_test_wait(mkdl_audio_queue_test *queue, int32_t timeoutMs);

/* ---- self-tests (no device is opened by any of them) --------------------------------------------------------------- */

/* COM objects adopted and not yet released by this file. Must be 0 when nothing is open. */
int32_t mkdl_input_debug_live_com(void);

/* A handle without a device: it takes frames only from mkdl_input_debug_simulate_*. The pool, the allocator, the callback shell and
   the audio queue are the real ones. */
int32_t mkdl_input_open_detached(mkdl_input **out);
/* The mode a detached input reports (before mkdl_input_enable). */
void mkdl_input_debug_set_mode(mkdl_input *input, int32_t width, int32_t height, int64_t frameDuration, int64_t timeScale,
                               uint32_t fieldDominance);
/* The hardware clock a detached input reads, in microseconds (the frame's timestamp is given to simulate_frame). */
void mkdl_input_debug_set_hardware_clock(mkdl_input *input, int64_t nowMicroseconds);
/* What the driver does for one frame: asks the allocator for a buffer, fills it with `fill` (a byte, or -1 to leave it), builds a
   frame with the given flags and timestamps and an audio packet of `audioFrames` frames (0: none; the samples are a ramp starting
   at `audioFirstSample`), calls VideoInputFrameArrived on the real callback shell and releases the buffer. Returns the pool index
   that was allocated, -1 when the allocation failed. */
int32_t mkdl_input_debug_simulate_frame(mkdl_input *input, int32_t noSignal, int64_t hardwareTimestampMicroseconds,
                                        int64_t streamTime, int32_t fill, int32_t audioFrames, int32_t audioFirstSample,
                                        int64_t audioPacketTime);
/* The driver reports a changed format on the real callback shell. */
void mkdl_input_debug_simulate_format_change(mkdl_input *input, uint32_t mode, uint32_t fieldDominance, uint32_t detectedFlags);
/* Takes the buffer the allocator would hand out and keeps hold of it as the driver's queue would (until debug_drop_held). */
int32_t mkdl_input_debug_hold_buffer(mkdl_input *input);
/* 1: the simulated driver hands the frame's bytes out only between StartAccess and EndAccess (GetBytes gives null otherwise), as
   the UltraStudio HD Mini does (SDK 14+ rule). 0 (default): the bytes are always readable, as the Recorder 3G does. */
void mkdl_input_debug_set_access_gated(mkdl_input *input, int32_t gated);
void mkdl_input_debug_drop_held(mkdl_input *input);
/* Detached only: inside every mkdl_input_enable the simulated SDK asks for `count` buffers and keeps them as its queue (the real SDK
   does this at enable; a refusal fails the enable with E_OUTOFMEMORY and counts reenableRefusals). mkdl_input_debug_simulate_driver
   takes these buffers as the head of its queue: they count towards its `lookAhead` and are the first it delivers. */
void mkdl_input_debug_set_enable_allocations(mkdl_input *input, int32_t count);
/* Detached only: a driver that keeps `lookAhead` buffers queued. Per frame it completes the oldest (delivered on the real callback
   shell, the owner then holds it), lets go of it and asks the allocator for a replacement; a refusal is asked again on the next
   frame. Returns the refusals seen, -1 when the input is not enabled (also after a failed first enable). Buffers stay queued until debug_drop_held. */
int32_t mkdl_input_debug_simulate_driver(mkdl_input *input, int32_t lookAhead, int32_t frames);
/* The bytes of a pool buffer's first `count` bytes summed (to prove the picture is in the buffer the owner holds). */
int64_t mkdl_input_debug_checksum(mkdl_input *input, int32_t index, int32_t count);

/* Detached only (0 for a real handle). Pools alive (the current one and the retired ones the driver still holds a buffer of). */
int32_t mkdl_input_debug_pool_count(mkdl_input *input);
/* Detached only. 1: the simulated driver (debug_simulate_driver) keeps the buffers it took and fills them again in turn, and keeps the
   queue of earlier enables after a re-enable, as the Recorder 3G's driver does (card run 2026-11-28). 0 (default): the earlier model. */
void mkdl_input_debug_set_driver_recycles(mkdl_input *input, int32_t on);
/* Checks: 1 when every pool in the retired-pool lookup is still owned by the input (none is freed while published). */
int32_t mkdl_input_debug_lookup_consistent(mkdl_input *input);
/* Frames delivered from a buffer of a retired pool since the input was opened. */
int64_t mkdl_input_debug_retired_deliveries(mkdl_input *input);
/* Detached only. One half of a slot release, so a check can force an interleaving of the two releasers. `side` 0: the owner's
   mkdl_input_buffer_release, 1: the driver's last Release of a buffer taken with mkdl_input_debug_hold_buffer, 2: the owner takes the
   picture (what a delivered frame does; `phase` ignored). `phase` 0: update, 1: decide, 2: clear. In the current handshake the update
   is the whole release and phases 1 and 2 do nothing; under MKDL_INPUT_MUTATION_TWO_FLAG_RELEASE (the handshake before this fix) they are
   the separate steps. Returns 0, -1 for a bad argument, -2 when the slot (pool `generation`, `index`) is gone: the two-flag
   handshake would have written to freed memory. */
int32_t mkdl_input_debug_release_step(mkdl_input *input, int32_t side, int32_t generation, int32_t index, int32_t phase);

/* ---- pool lifetime checks (detached only; inert unless armed) ------------------------------------------------------ */

/* A pause point for one thread inside the bridge, so a check can force the interleaving "thread T loaded a pointer, another thread
   replaces and purges the pool (or closes the input), T resumes". The gate belongs to the input's allocator pair, which is never
   deleted: it stays valid after mkdl_input_close. NULL for a real handle. */
typedef struct mkdl_pause_gate mkdl_pause_gate;
mkdl_pause_gate *mkdl_input_debug_pause_gate(mkdl_input *input);
/* Points: 1 mkdl_input allocate (the driver's AllocateVideoBuffer) right after the pool pointer was loaded; 2 mkdl_input_buffer_release
   right after the pool pointer was loaded; 3 AllocateVideoBuffer right after the input pointer was loaded (before it is used);
   4 mkdl_input_debug_checksum right after the pool pointer was loaded (released with abandon it returns -1);
   5 mkdl_input_enable inside its audio section (the queue is made, audio not yet marked enabled), holding the audio lock; a
   mkdl_input_counters_get must not see that half-done state (round 7, K7); 6 mkdl_input_enable at the start of its audio section,
   before the SDK calls, no lock held: mkdl_input_counters_get must finish while it waits here (round 8, K7); 7 the same
   section on a detached input at the place of the EnableAudioInput call, no lock held (round 9); 8 mkdl_input_audio_release right
   after it cleared its hold and unlocked; 9 mkdl_input_audio_peek between the load of the queue pointer and its reference; 10
   mkdl_input_audio_wait with its reference, before it sleeps (round 10; released with abandon they return at once). The
   first thread to reach the armed point pauses there; the point disarms itself. 0 disarms. */
void mkdl_pause_gate_arm(mkdl_pause_gate *gate, int32_t point);
/* Waits up to `timeoutMs` for a thread to be paused. 1 when one is. */
int32_t mkdl_pause_gate_wait_entered(mkdl_pause_gate *gate, int32_t timeoutMs);
/* Lets the paused thread go. `abandon` 1: it returns a failure at once without using the pointer it loaded (for a check that
   already saw the pointer freed). */
void mkdl_pause_gate_release(mkdl_pause_gate *gate, int32_t abandon);
/* Process-wide counters, to be read as differences: capture pools destroyed, inputs deleted by close, and spins close made waiting for
   allocator, owner-release and frame calls in flight. */
int64_t mkdl_input_debug_pools_destroyed(void);
int64_t mkdl_input_debug_inputs_destroyed(void);
int64_t mkdl_input_debug_close_waits(void);
/* Process-wide, as above: mkdl_input_close calls refused because they came from inside a capture callback (of any input). */
int64_t mkdl_input_debug_close_refused(void);
/* Process-wide: closes that gave up waiting because a bound was armed with mkdl_input_debug_set_close_wait_bound (they waited on their
   own in-flight scope). */
int64_t mkdl_input_debug_close_self_waits(void);
/* Detached only (ignored for a real handle). 0 (default): close waits without a bound. `spins` > 0: after that many spins of its wait
   for calls in flight, close returns WITHOUT deleting the input and counts a self-wait, so a check never hangs. */
void mkdl_input_debug_set_close_wait_bound(mkdl_input *input, int64_t spins);
/* Process-wide: callback scopes that found no free slot in their one pass over the fixed table of running callbacks (certain above 32
   at once, possible near 31) and were not recorded, so a close from inside them is not detected. 0 in normal use. */
int64_t mkdl_input_debug_callback_slots_full(void);
/* Detached only (ignored for a real handle). Round 7 (K6): the simulated SDK's GetDisplayMode answers this failure HRESULT inside
   mkdl_input_enable (0, the default: it works), and `identityReadable` 0 makes the simulated device stop answering a read of its own
   PersistentID, as a pulled card does. */
void mkdl_input_debug_set_mode_read_failure(mkdl_input *input, int32_t hresult, int32_t identityReadable);
/* Detached only. Works on one slot (pool `generation`, `index`) of the current or a retired pool. `op` 0: AddRef `count` times;
   1: the driver references (the answer); 2: 1 when the owner holds the picture; 3: Release up to `count` times (stops at 0 references);
   4: 1 when the driver holds nothing of that slot's pool; 5: 1 when the slot is not free (the allocator would not hand it out). Returns the answer, -1 for a bad argument, -2 when the slot is gone. */
int64_t mkdl_input_debug_slot(mkdl_input *input, int32_t generation, int32_t index, int32_t op, int64_t count);

#ifdef __cplusplus
}
#endif

#endif /* DLK_DECKLINK_INPUT_H */
