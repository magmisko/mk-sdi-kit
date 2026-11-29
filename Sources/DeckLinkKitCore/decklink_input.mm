// C API over one DeckLink capture input (T31, docs/briefs/T31-decklink-capture.md). Header: include/decklink_input.h.
//
// WHAT LIVES HERE: opening a device by PersistentID, the held IDeckLinkConfiguration, EnableVideoInputWithAllocatorProvider with an
// allocator over a pool of IOSurface-backed CVPixelBuffers (zero copy), EnableAudioInput, the frame callback shell, the audio queue
// and the format-change notification. It makes no decision: the input state machine is InputController (Swift), which drives this
// through RealDeckLinkInput.
//
// RULES THAT BIND THIS FILE
//  - a device is chosen by PersistentID only; COM lifetimes are balanced (every pointer a call hands back is adopted at once by Com<T>);
//  - the driver writes the picture straight into a pool buffer; the frame is identified by the address of its bytes and handed on
//    as a pool index. Nothing is copied. A buffer is free again when the driver released it and the owner released it;
//  - VideoInputFrameArrived does no allocation, no logging and no Metal: atomics, a lock nobody holds while waiting for the driver,
//    and a copy of the audio into a preallocated queue;
//  - the shells DeckLink calls are never destroyed (the SDK may call late); they are detached (target = null) and re-used;
//  - nothing is written to the Desktop Video preferences except mkdl_input_config_write.

#include "decklink_input.h"

#include "DeckLinkAPI.h"
#include "DeckLinkAPIConfiguration.h"
#include "device_snapshot.h"
#include "device_snapshot_internal.hpp"

#include <CoreFoundation/CoreFoundation.h>
#include <CoreVideo/CoreVideo.h>
#include <dispatch/dispatch.h>
#include <mach/mach_time.h>
#include <os/log.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <mutex>
#include <optional>
#include <thread>
#include <vector>

#ifndef E_OUTOFMEMORY
#define E_OUTOFMEMORY ((HRESULT)0x8007000EL)
#endif

namespace {

std::atomic<int> gLiveCOM{0};
// Check counters (mkdl_input_debug_pools_destroyed and friends): read as differences.
std::atomic<int64_t> gPoolsDestroyed{0}, gInputsDestroyed{0}, gCloseWaits{0};
// mkdl_input_close calls refused because they came from inside a callback of the same input, and closes that gave up waiting on
// their own in-flight scope (only when a check armed a bound, see mkdl_input_debug_set_close_wait_bound).
std::atomic<int64_t> gCloseRefused{0}, gCloseSelfWaits{0};
// The capture callbacks (frame, reclaim, poolChanged, formatChanged) that are running, of ANY input, in a fixed global table: each scope
// claims a free slot with a compare-exchange on the thread id and clears it on exit. No thread_local (Mach-O TLS allocates on a thread's
// first touch, which would put an allocation into the first frame callback of a new driver thread), no allocation and no lock on any call.
// A thread nests as many scopes as it has nested callbacks; close scans the table for the calling thread. A scope that finds no free
// slot in its one pass is not recorded and gCallbackSlotsFull counts it: certain above kCallbackSlots callbacks at once, and possible
// near that (about 31, when a slot frees behind the scan). Then a close from inside that callback is not refused (the old self-wait).
constexpr int kCallbackSlots = 32;
struct CallbackSlot {
    std::atomic<uintptr_t> thread{0};    // pthread_self() of the thread inside the callback; 0 = free
    std::atomic<const void *> input{nullptr};
    std::atomic<int32_t> depth{0};       // 1 = outermost callback of that thread
};
CallbackSlot gCallbackSlots[kCallbackSlots];
std::atomic<int64_t> gCallbackSlotsFull{0};
inline uintptr_t callbackThreadId() { return reinterpret_cast<uintptr_t>(pthread_self()); }
struct CallbackScope {
    int slot = -1;
    explicit CallbackScope(const void *input) {
        const uintptr_t me = callbackThreadId();
        const int start = static_cast<int>((me >> 4) % kCallbackSlots);
        for (int n = 0; n < kCallbackSlots; n++) {
            const int i = (start + n) % kCallbackSlots;
            uintptr_t expected = 0;
            if (!gCallbackSlots[i].thread.compare_exchange_strong(expected, me, std::memory_order_acq_rel)) continue;
            int32_t depth = 0;  // this thread's slots, mine included
            for (auto &other : gCallbackSlots) if (other.thread.load(std::memory_order_acquire) == me) depth++;
            gCallbackSlots[i].input.store(input, std::memory_order_relaxed);
            gCallbackSlots[i].depth.store(depth, std::memory_order_relaxed);
            slot = i;
            return;
        }
        gCallbackSlotsFull.fetch_add(1, std::memory_order_relaxed);
    }
    ~CallbackScope() {
        if (slot >= 0) gCallbackSlots[slot].thread.store(0, std::memory_order_release);
    }
    CallbackScope(const CallbackScope &) = delete;
    CallbackScope &operator=(const CallbackScope &) = delete;
};
// Whether the calling thread is inside a capture callback. `innermostOf`: only the innermost one counts, and only when it is this input's
// (MKDL_INPUT_MUTATION_CLOSE_INNERMOST_CALLBACK_ONLY: the guard of 0.2.0-pre, which missed X's callback underneath Y's).
bool insideCaptureCallback(const void *innermostOf) {
    const uintptr_t me = callbackThreadId();
    int32_t deepest = 0;
    const void *deepestInput = nullptr;
    for (auto &slot : gCallbackSlots) {
        if (slot.thread.load(std::memory_order_acquire) != me) continue;
        if (innermostOf == nullptr) return true;
        const int32_t depth = slot.depth.load(std::memory_order_relaxed);
        if (depth > deepest) { deepest = depth; deepestInput = slot.input.load(std::memory_order_relaxed); }
    }
    return innermostOf != nullptr && deepest > 0 && deepestInput == innermostOf;
}

template <class T>
class Com {
public:
    Com() = default;
    explicit Com(T *adopted) : p_(adopted) { if (p_) gLiveCOM++; }
    Com(const Com &) = delete;
    Com &operator=(const Com &) = delete;
    Com(Com &&other) noexcept : p_(other.p_) { other.p_ = nullptr; }
    Com &operator=(Com &&other) noexcept {
        if (this != &other) { reset(); p_ = other.p_; other.p_ = nullptr; }
        return *this;
    }
    ~Com() { reset(); }
    void reset() {
        if (p_) { p_->Release(); gLiveCOM--; p_ = nullptr; }
    }
    T *get() const { return p_; }
    T *operator->() const { return p_; }
    explicit operator bool() const { return p_ != nullptr; }

private:
    T *p_ = nullptr;
};

template <class T>
bool queryInterface(IUnknown *u, REFIID iid, Com<T> &dest) {
    T *raw = nullptr;
    HRESULT hr = u->QueryInterface(iid, reinterpret_cast<void **>(&raw));
    if (hr == S_OK && raw != nullptr) { dest = Com<T>(raw); return true; }
    if (raw != nullptr) raw->Release();
    return false;
}

bool sameIID(REFIID a, REFIID b) { return memcmp(&a, &b, sizeof(REFIID)) == 0; }

int64_t persistentIDOf(IDeckLink *device) {
    Com<IDeckLinkProfileAttributes> attributes;
    if (!queryInterface(device, IID_IDeckLinkProfileAttributes, attributes)) return 0;
    int64_t id = 0;
    return attributes->GetInt(BMDDeckLinkPersistentID, &id) == S_OK ? id : 0;
}

Com<IDeckLink> findDevice(int64_t persistentID, int32_t *error) {
    *error = 0;
    IDeckLinkIterator *rawIterator = DLKEngineCreateIterator();
    if (rawIterator == nullptr) { *error = MKDL_E_NO_RUNTIME; return Com<IDeckLink>(); }
    Com<IDeckLinkIterator> iterator(rawIterator);
    // v0.2.0 (K12): NO_DEVICE only after the documented end of a complete list in which every ID was read. A failed step, or a
    // device whose ID could not be read (it may be this one), is "could not enumerate": the card may well be attached.
    bool sawUnreadableID = false;
    for (;;) {
        IDeckLink *raw = nullptr;
        const DLKIteratorStep step = DLKEngineIteratorNext(iterator.get(), &raw);
        if (step == DLKIteratorStep::End) break;
        if (step == DLKIteratorStep::Failed) { *error = MKDL_E_ENUMERATION_FAILED; return Com<IDeckLink>(); }
        Com<IDeckLink> device(raw);
        Com<IDeckLinkProfileAttributes> attributes;
        int64_t id = 0;
        if (!queryInterface(device.get(), IID_IDeckLinkProfileAttributes, attributes) ||
            attributes->GetInt(BMDDeckLinkPersistentID, &id) != S_OK) {
            sawUnreadableID = true;
            continue;
        }
        if (id == persistentID) return device;
    }
    // (DLK_SNAPSHOT_MUTATION_UNREADABLE_IS_ABSENT, a check's NEGATIVE CONTROL: the old rule, an unread ID is no device.)
    *error = (sawUnreadableID && (DLKEngineSnapshotMutation() & 8) == 0) ? MKDL_E_ENUMERATION_FAILED : MKDL_E_NO_DEVICE;
    return Com<IDeckLink>();
}

// mach_absolute_time ticks <-> nanoseconds. Read once at the first open, before any callback can run.
mach_timebase_info_data_t gTimebase = {1, 1};
std::once_flag gTimebaseOnce;

void initTimebase() {
    std::call_once(gTimebaseOnce, [] { mach_timebase_info(&gTimebase); });
}

// Signed: a negative span moves a host time back.
int64_t ticksFromNanoseconds(int64_t ns) { return ns * static_cast<int64_t>(gTimebase.denom) / static_cast<int64_t>(gTimebase.numer); }

OSType cvFormatFor(uint32_t pixelFormat) {
    switch (pixelFormat) {
        case bmdFormat8BitYUV: return kCVPixelFormatType_422YpCbCr8;
        case bmdFormat10BitYUV: return kCVPixelFormatType_422YpCbCr10;
        case bmdFormat8BitBGRA: return kCVPixelFormatType_32BGRA;
        default: return 0;
    }
}

// What the driver will ask for. v210 rows are padded to 128 bytes (48 pixels in 128 bytes).
uint32_t rowBytesFor(uint32_t pixelFormat, int32_t width) {
    switch (pixelFormat) {
        case bmdFormat8BitYUV: return static_cast<uint32_t>(width) * 2;
        case bmdFormat10BitYUV: return ((static_cast<uint32_t>(width) + 47) / 48) * 128;
        case bmdFormat8BitBGRA: return static_cast<uint32_t>(width) * 4;
        default: return 0;
    }
}

// ---- the default size of the capture pool (ONE place) ---------------------------------------------------------------------------------
// count = min(kCapturePoolDefaultCount, kCapturePoolByteBudget / frameBytes), never below kCapturePoolMinimumCount.
// Measured 2026-11-22 (MK Wall, Recorder 3G, dlk-probe-pool, 300 s each): the driver holds 13 buffers at 1080p50 and 1080p60, in 2vuy
// and v210; pool 12 was refused once per frame, 16, 20 and 24 had 0 refusals. The default is the smallest size with 0 refusals (16)
// plus 4. The byte budget is a TARGET, not a cap: it only lowers the count down to the floor (16, for every frame size). At 2160p the
// floor wins (16 x 2160p BGRA is 531 MB); 2160p is not measured (no 6G/12G card here).
constexpr size_t kCapturePoolDefaultCount = 20;
constexpr size_t kCapturePoolMinimumCount = 16;
constexpr uint64_t kCapturePoolByteBudget = 160ull * 1000 * 1000;

size_t defaultPoolCount(uint64_t frameBytes) {
    size_t count = kCapturePoolDefaultCount;
    if (frameBytes > 0) {
        const uint64_t byBudget = kCapturePoolByteBudget / frameBytes;
        if (byBudget < count) count = static_cast<size_t>(byBudget);
    }
    return count < kCapturePoolMinimumCount ? kCapturePoolMinimumCount : count;
}

struct Pool;

// One pool buffer as the driver sees it: an IDeckLinkVideoBuffer (and the Mac helper that gives the CVPixelBuffer back). The object is
// permanent for the life of its pool; Release never deletes it, it only tells the pool the driver is done.
//
// ONE state word holds everything about who holds the buffer: bits 0-30 the driver's references, bit 31 the owner (it holds the
// picture). FREE is state == 0, and the allocator takes a free slot with one compare-and-swap 0 -> 1. A release (the driver's last
// Release or the owner's release) drops its share in ONE atomic operation, so exactly the release that drops the last share makes the
// slot free, and that operation is its last access to the slot: afterwards the allocator may reuse it and the pool may be erased.
// (Before, refs/owner/claimed were three words and both releasers could decide to clear `claimed`; see MKDL_INPUT_MUTATION_TWO_FLAG_RELEASE.)

struct PoolSlot final : IDeckLinkVideoBuffer, IDeckLinkMacVideoBuffer {
    static constexpr uint32_t kRefMask = 0x7FFFFFFFu;
    static constexpr uint32_t kOwnerBit = 0x80000000u;

    int index = 0;
    int32_t generation = 0;  // of the pool the slot belongs to
    CVPixelBufferRef buffer = nullptr;
    uint8_t *base = nullptr;
    uint64_t size = 0;
    std::atomic<uint32_t> state{0};
    // The pre-fix handshake, used only by the slots of a pool made while MKDL_INPUT_MUTATION_TWO_FLAG_RELEASE was set on its input
    // (`legacy`, fixed at creation: it never changes under a live slot and no other input is affected).
    bool legacy = false;
    std::atomic<int> refs{0};
    std::atomic<bool> owner{false};
    std::atomic<bool> claimed{false};
    bool stepOwnerDecided = false, stepDriverDecided = false;  // debug_release_step only

    bool twoFlag() const { return legacy; }

    // The buffers' driver references / whether the owner holds the picture. The same word the releases change.
    int driverRefs() const {
        return twoFlag() ? refs.load(std::memory_order_acquire) : static_cast<int>(state.load(std::memory_order_acquire) & kRefMask);
    }
    // The slot is not free (the allocator would not hand it out).
    bool isClaimed() const { return twoFlag() ? claimed.load(std::memory_order_acquire) : state.load(std::memory_order_acquire) != 0; }
    bool ownerHolds() const {
        return twoFlag() ? owner.load(std::memory_order_acquire) : (state.load(std::memory_order_acquire) & kOwnerBit) != 0;
    }

    bool tryClaim() {
        if (twoFlag()) {
            bool expected = false;
            if (!claimed.compare_exchange_strong(expected, true, std::memory_order_acq_rel)) return false;
            owner.store(false, std::memory_order_release);
            refs.store(1, std::memory_order_release);
            return true;
        }
        uint32_t expected = 0;
        return state.compare_exchange_strong(expected, 1, std::memory_order_acq_rel);
    }
    // The owner holds the picture of a delivered frame (the driver still holds its reference while the callback runs).
    void ownerTake() {
        if (twoFlag()) owner.store(true, std::memory_order_release);
        else state.fetch_or(kOwnerBit, std::memory_order_acq_rel);
    }
    // The owner's release. If it drops the last share this very operation frees the slot.
    void ownerRelease() {
        if (twoFlag()) {
            owner.store(false, std::memory_order_seq_cst);
            if (refs.load(std::memory_order_seq_cst) == 0) claimed.store(false, std::memory_order_release);
            return;
        }
        state.fetch_and(~kOwnerBit, std::memory_order_acq_rel);
    }

    HRESULT GetBytes(void **bytes) override {
        if (bytes == nullptr) return E_POINTER;
        *bytes = base;
        return base != nullptr ? S_OK : E_FAIL;
    }
    HRESULT GetSize(uint64_t *out) override {
        if (out == nullptr) return E_POINTER;
        *out = size;
        return S_OK;
    }
    // The base address stays locked for the life of the pool, so there is nothing to do per access.
    HRESULT StartAccess(BMDBufferAccessFlags) override { return S_OK; }
    HRESULT EndAccess(BMDBufferAccessFlags) override { return S_OK; }
    HRESULT CreateCVPixelBufferRef(void **out) override {
        if (out == nullptr || buffer == nullptr) return E_POINTER;
        CFRetain(buffer);
        *out = buffer;
        return S_OK;
    }
    HRESULT QueryInterface(REFIID iid, LPVOID *ppv) override {
        if (ppv == nullptr) return E_POINTER;
        if (sameIID(iid, CFUUIDGetUUIDBytes(IUnknownUUID)) || sameIID(iid, IID_IDeckLinkVideoBuffer)) {
            *ppv = static_cast<IDeckLinkVideoBuffer *>(this);
        } else if (sameIID(iid, IID_IDeckLinkMacVideoBuffer)) {
            *ppv = static_cast<IDeckLinkMacVideoBuffer *>(this);
        } else {
            *ppv = nullptr;
            return E_NOINTERFACE;
        }
        AddRef();
        return S_OK;
    }
    ULONG AddRef() override {
        if (twoFlag()) return static_cast<ULONG>(refs.fetch_add(1, std::memory_order_acq_rel) + 1);
        return static_cast<ULONG>((state.fetch_add(1, std::memory_order_acq_rel) & kRefMask) + 1);
    }
    // The compare-and-swap that drops the last share is the LAST access to this slot: when it frees the slot the allocator can claim it
    // at once and a retired pool can be erased. Nothing below it reads or writes the slot (the result comes from the local copy).
    ULONG Release() override {
        if (twoFlag()) {
            const int left = refs.fetch_sub(1, std::memory_order_seq_cst) - 1;
            if (left == 0 && !owner.load(std::memory_order_seq_cst)) claimed.store(false, std::memory_order_release);
            return static_cast<ULONG>(left < 0 ? 0 : left);
        }
        uint32_t seen = state.load(std::memory_order_relaxed);
        for (;;) {
            if ((seen & kRefMask) == 0) return 0;  // the driver holds nothing: nothing to give back
            if (state.compare_exchange_weak(seen, seen - 1, std::memory_order_acq_rel, std::memory_order_relaxed)) {
                return static_cast<ULONG>((seen - 1) & kRefMask);
            }
        }
    }
};

struct Pool {
    int32_t generation = 0;
    bool purgeCandidate = false;  // purgeLocked only, under poolMutex (no scratch allocation in a purge, Codex review 25)
    bool legacy = false;  // the slots use the two-flag handshake (mutation 6)
    int32_t width = 0, height = 0;
    uint32_t pixelFormat = 0;
    uint32_t rowBytes = 0;
    std::vector<std::unique_ptr<PoolSlot>> slots;

    ~Pool() {
        gPoolsDestroyed.fetch_add(1, std::memory_order_relaxed);
        for (auto &slot : slots) {
            if (slot->buffer != nullptr) {
                CVPixelBufferUnlockBaseAddress(slot->buffer, 0);
                CFRelease(slot->buffer);
            }
        }
    }
    // Card run 2026-11-28: a retired pool's buffers carry a picture of the current geometry only if these match.
    bool sameGeometry(const Pool &other) const {
        return width == other.width && height == other.height && rowBytes == other.rowBytes && pixelFormat == other.pixelFormat;
    }
    bool matches(int32_t w, int32_t h, uint32_t row, uint32_t format, size_t count) const {
        return width == w && height == h && rowBytes == row && pixelFormat == format && slots.size() == count;
    }
    // True when the driver holds nothing of this pool.
    bool driverIdle() const {
        for (const auto &slot : slots) if (slot->driverRefs() != 0) return false;
        return true;
    }
    PoolSlot *claimFree() {
        for (auto &slot : slots) if (slot->tryClaim()) return slot.get();
        return nullptr;
    }
    int indexOf(const void *bytes) const {
        const uint8_t *p = static_cast<const uint8_t *>(bytes);
        for (const auto &slot : slots) {
            if (p >= slot->base && p < slot->base + slot->size) return slot->index;
        }
        return -1;
    }
};

// nullptr when a buffer could not be made or its rows are not the ones the driver will write.
std::unique_ptr<Pool> makePool(int32_t generation, size_t count, int32_t width, int32_t height, uint32_t pixelFormat, uint32_t rowBytes,
                               uint64_t minimumSize, bool legacy) {
    const OSType format = cvFormatFor(pixelFormat);
    if (format == 0 || count == 0) return nullptr;
    CFDictionaryRef empty = CFDictionaryCreate(kCFAllocatorDefault, nullptr, nullptr, 0, &kCFTypeDictionaryKeyCallBacks,
                                               &kCFTypeDictionaryValueCallBacks);
    const int32_t alignmentValue = 16;
    CFNumberRef alignment = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &alignmentValue);
    const void *keys[] = {kCVPixelBufferIOSurfacePropertiesKey, kCVPixelBufferMetalCompatibilityKey, kCVPixelBufferBytesPerRowAlignmentKey};
    const void *values[] = {empty, kCFBooleanTrue, alignment};
    CFDictionaryRef attributes = CFDictionaryCreate(kCFAllocatorDefault, keys, values, 3, &kCFTypeDictionaryKeyCallBacks,
                                                    &kCFTypeDictionaryValueCallBacks);
    CFRelease(empty);
    CFRelease(alignment);

    std::unique_ptr<Pool> pool(new Pool);
    pool->generation = generation;
    pool->width = width;
    pool->height = height;
    pool->pixelFormat = pixelFormat;
    pool->rowBytes = rowBytes;
    pool->legacy = legacy;
    bool ok = true;
    for (size_t i = 0; i < count && ok; i++) {
        CVPixelBufferRef buffer = nullptr;
        if (CVPixelBufferCreate(kCFAllocatorDefault, static_cast<size_t>(width), static_cast<size_t>(height), format, attributes,
                                &buffer) != kCVReturnSuccess || buffer == nullptr) {
            ok = false;
            break;
        }
        std::unique_ptr<PoolSlot> slot(new PoolSlot);
        slot->index = static_cast<int>(i);
        slot->generation = generation;
        slot->legacy = legacy;
        slot->buffer = buffer;
        if (CVPixelBufferLockBaseAddress(buffer, 0) != kCVReturnSuccess) { ok = false; }
        slot->base = static_cast<uint8_t *>(CVPixelBufferGetBaseAddress(buffer));
        slot->size = CVPixelBufferGetDataSize(buffer);
        if (slot->base == nullptr || CVPixelBufferGetBytesPerRow(buffer) != rowBytes || slot->size < minimumSize) ok = false;
        if (!ok) {
            // The Pool destructor unlocks the buffers it owns; this one is not in the pool yet.
            CVPixelBufferUnlockBaseAddress(buffer, 0);
            CFRelease(buffer);
            slot->buffer = nullptr;
            break;
        }
        pool->slots.push_back(std::move(slot));
    }
    CFRelease(attributes);
    if (!ok) return nullptr;
    return pool;
}

// ---- the audio queue ------------------------------------------------------------------------------------------------------

// Single producer (the driver's thread), single consumer (the owner's writer thread). Preallocated: the producer copies and counts.
//
// THE WAKE-UP (T40, m2). The consumer sleeps in `wait` and the producer wakes it from the driver's callback, which must never block.
// A counting semaphore does both: `push` signals it after it published the block (a signal is lock-free and cannot be lost: a
// signal that comes before the wait makes the wait return at once). Every push signals once, so the count can run ahead of the data
// (blocks the consumer drained without waiting); `wait` therefore checks the queue again after every wake-up and goes back to
// sleep with the time that is left. (Before, `push` called `notify_one` on a condition variable without its mutex: a notify that
// landed between the consumer's predicate and its block was lost, and the consumer slept its whole timeout with data queued.
// `legacyNotify` keeps that protocol for the NEGATIVE CONTROL of the check.)
class AudioQueue {
public:
    static constexpr int kBlocks = 24;
    static constexpr int kMaxFrames = 4096;

    explicit AudioQueue(int channels)
        : id_(nextId().fetch_add(1, std::memory_order_relaxed)), channels_(channels), samples_(static_cast<size_t>(kBlocks) * kMaxFrames * static_cast<size_t>(channels)),
          signal_(dispatch_semaphore_create(0)) {}

    ~AudioQueue() {
        if (destroyedCounter != nullptr) destroyedCounter->fetch_add(1, std::memory_order_seq_cst);
    }

    // Round 10: references that keep the queue alive: one per peeked block not yet released, one per wait in progress, one per frame
    // push in progress. A retired queue is freed only at 0 (see mkdl_input::acquireAudio / reapAudio).
    std::atomic<int32_t> users{0};
    std::atomic<int32_t> *destroyedCounter = nullptr;  // checks: counts the destructions of this input's queues

    // Test hooks (the standalone queue of mkdl_audio_queue_test_*): the NEGATIVE CONTROL's old notify, and a call that runs in the
    // window between the consumer's "empty" and its block, where the producer pushes in the check.
    bool legacyNotify = false;
    void (*windowHook)(void *) = nullptr;
    void *windowHookContext = nullptr;

    int channels() const { return channels_; }
    uint64_t id() const { return id_; }

    // Driver thread. False when dropped (queue full or packet too large).
    bool push(const int32_t *data, int32_t frames, uint64_t hostTime, int64_t streamTime) {
        if (frames <= 0 || frames > kMaxFrames) return false;
        const uint64_t head = head_.load(std::memory_order_relaxed);
        if (head - tail_.load(std::memory_order_acquire) >= kBlocks) return false;
        const size_t slot = static_cast<size_t>(head % kBlocks);
        std::memcpy(samples_.data() + slot * kMaxFrames * static_cast<size_t>(channels_), data,
                    static_cast<size_t>(frames) * static_cast<size_t>(channels_) * sizeof(int32_t));
        meta_[slot] = Meta{hostTime, streamTime, frames};
        head_.store(head + 1, std::memory_order_release);
        if (legacyNotify) {
            ready_.notify_one();
        } else {
            dispatch_semaphore_signal(signal_);
        }
        return true;
    }

    bool peek(mkdl_input_audio_block *out) const {
        const uint64_t tail = tail_.load(std::memory_order_relaxed);
        if (tail == head_.load(std::memory_order_acquire)) return false;
        const size_t slot = static_cast<size_t>(tail % kBlocks);
        out->hostTime = meta_[slot].hostTime;
        out->streamTime = meta_[slot].streamTime;
        out->frames = meta_[slot].frames;
        out->channels = channels_;
        out->samples = samples_.data() + slot * kMaxFrames * static_cast<size_t>(channels_);
        return true;
    }

    void release() {
        const uint64_t tail = tail_.load(std::memory_order_relaxed);
        if (tail != head_.load(std::memory_order_acquire)) tail_.store(tail + 1, std::memory_order_release);
    }

    bool available() const { return tail_.load(std::memory_order_acquire) != head_.load(std::memory_order_acquire); }

    bool wait(int32_t timeoutMs) {
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(timeoutMs < 0 ? 0 : timeoutMs);
        for (;;) {
            if (available()) return true;
            if (windowHook != nullptr) windowHook(windowHookContext);  // checks only: the producer runs here
            const auto left = std::chrono::duration_cast<std::chrono::nanoseconds>(deadline - std::chrono::steady_clock::now()).count();
            if (left <= 0) return available();
            if (legacyNotify) {
                std::unique_lock<std::mutex> lock(waitMutex_);
                ready_.wait_for(lock, std::chrono::nanoseconds(left));
            } else {
                dispatch_semaphore_wait(signal_, dispatch_time(DISPATCH_TIME_NOW, left));
            }
        }
    }

private:
    struct Meta {
        uint64_t hostTime = 0;
        int64_t streamTime = 0;
        int32_t frames = 0;
    };
    static std::atomic<uint64_t> &nextId() {
        static std::atomic<uint64_t> next{1};
        return next;
    }
    uint64_t id_;
    int channels_;
    std::vector<int32_t> samples_;
    Meta meta_[kBlocks];
    std::atomic<uint64_t> head_{0};
    std::atomic<uint64_t> tail_{0};
    std::mutex waitMutex_;  // only the legacy protocol
    std::condition_variable ready_;
    dispatch_semaphore_t signal_;
};

}  // namespace

struct mkdl_input;
using Input = mkdl_input;

// A pause point for the pool-lifetime checks (detached inputs only). It lives in the AllocatorPair, which is never deleted. Inert
// unless armed: the production paths read `point` once (relaxed).
struct mkdl_pause_gate {
    std::atomic<int32_t> point{0};
    std::mutex m;
    std::condition_variable cv;
    int32_t entered = 0;
    bool released = false, abandon = false;

    // True when the check released this thread with `abandon`: the caller returns a failure without using what it loaded.
    bool pauseAt(int32_t at) {
        if (point.load(std::memory_order_relaxed) != at) return false;
        std::unique_lock<std::mutex> lock(m);
        if (point.load() != at) return false;
        point.store(0);
        entered++;
        cv.notify_all();
        cv.wait(lock, [this] { return released; });
        return abandon;
    }
};

namespace {

// The shell DeckLink calls for frames and format changes. Process-lifetime and re-used. `target` is read and written only under `m`,
// so a close() that detaches waits for a call in flight (and no callback ever blocks on anything the owner holds).
struct InputShell : IDeckLinkInputCallback {
    std::recursive_mutex m;
    Input *target = nullptr;
    bool inUse = false;
    HRESULT VideoInputFormatChanged(BMDVideoInputFormatChangedEvents events, IDeckLinkDisplayMode *mode,
                                    BMDDetectedVideoInputFormatFlags flags) override;
    HRESULT VideoInputFrameArrived(IDeckLinkVideoInputFrame *frame, IDeckLinkAudioInputPacket *audio) override;
    HRESULT QueryInterface(REFIID iid, LPVOID *ppv) override {
        if (sameIID(iid, CFUUIDGetUUIDBytes(IUnknownUUID)) || sameIID(iid, IID_IDeckLinkInputCallback)) {
            *ppv = static_cast<IDeckLinkInputCallback *>(this);
            return S_OK;
        }
        *ppv = nullptr;
        return E_NOINTERFACE;
    }
    ULONG AddRef() override { return 1; }
    ULONG Release() override { return 1; }
};

std::mutex gShellMutex;
std::vector<InputShell *> gShells;

InputShell *takeShell(Input *target) {
    std::lock_guard<std::mutex> lock(gShellMutex);
    InputShell *shell = nullptr;
    for (InputShell *candidate : gShells) {
        if (!candidate->inUse) { shell = candidate; break; }
    }
    if (shell == nullptr) {
        shell = new InputShell;  // process-lifetime on purpose
        gShells.push_back(shell);
    }
    std::lock_guard<std::recursive_mutex> inner(shell->m);
    shell->inUse = true;
    shell->target = target;
    return shell;
}

void giveBackShell(InputShell *shell) {
    if (shell == nullptr) return;
    std::lock_guard<std::mutex> lock(gShellMutex);
    std::lock_guard<std::recursive_mutex> inner(shell->m);  // waits for a call in flight
    shell->target = nullptr;
    shell->inUse = false;
}

// The allocator and its provider. One pair per open input, never deleted (the SDK may hold them after disable); `owner` is
// cleared at close.
struct AllocatorPair final : IDeckLinkVideoBufferAllocator, IDeckLinkVideoBufferAllocatorProvider {
    std::atomic<Input *> owner{nullptr};
    mkdl_pause_gate gate;
    // Calls that reach a pool or the owner right now: the allocator entry points, the owner's buffer_release / buffer / pool getters
    // and the frame callback. Incremented BEFORE the pointer is loaded, decremented after its last use (seq_cst both ways). A retired
    // pool is erased only while this is 0, and close waits for it to reach 0 before it deletes the input.
    std::atomic<int32_t> inFlight{0};

    HRESULT AllocateVideoBuffer(IDeckLinkVideoBuffer **out) override;
    HRESULT GetVideoBufferAllocator(uint32_t bufferSize, uint32_t width, uint32_t height, uint32_t rowBytes, BMDPixelFormat pixelFormat,
                                    IDeckLinkVideoBufferAllocator **allocator) override;
    HRESULT QueryInterface(REFIID iid, LPVOID *ppv) override {
        if (ppv == nullptr) return E_POINTER;
        if (sameIID(iid, CFUUIDGetUUIDBytes(IUnknownUUID)) || sameIID(iid, IID_IDeckLinkVideoBufferAllocator)) {
            *ppv = static_cast<IDeckLinkVideoBufferAllocator *>(this);
            return S_OK;
        }
        if (sameIID(iid, IID_IDeckLinkVideoBufferAllocatorProvider)) {
            *ppv = static_cast<IDeckLinkVideoBufferAllocatorProvider *>(this);
            return S_OK;
        }
        *ppv = nullptr;
        return E_NOINTERFACE;
    }
    ULONG AddRef() override { return 1; }
    ULONG Release() override { return 1; }
};

// Scope guard over AllocatorPair::inFlight: construct it BEFORE loading the owner or pool pointer, destroy it after the last use.
struct InFlight {
    std::atomic<int32_t> &count;
    explicit InFlight(AllocatorPair *pair) : count(pair->inFlight) { count.fetch_add(1, std::memory_order_seq_cst); }
    ~InFlight() { count.fetch_sub(1, std::memory_order_seq_cst); }
    InFlight(const InFlight &) = delete;
    InFlight &operator=(const InFlight &) = delete;
};

// ---- test doubles for the detached input (what the driver would hand the shell) -------------------------------------------------

struct FakeDisplayMode final : IDeckLinkDisplayMode {
    uint32_t mode = 0;
    long width = 0, height = 0;
    BMDTimeValue frameDuration = 1;
    BMDTimeScale timeScale = 50;
    BMDFieldDominance dominance = bmdProgressiveFrame;
    HRESULT GetName(CFStringRef *name) override { if (name) *name = nullptr; return E_FAIL; }
    BMDDisplayMode GetDisplayMode() override { return mode; }
    long GetWidth() override { return width; }
    long GetHeight() override { return height; }
    HRESULT GetFrameRate(BMDTimeValue *duration, BMDTimeScale *scale) override {
        if (duration) *duration = frameDuration;
        if (scale) *scale = timeScale;
        return S_OK;
    }
    BMDFieldDominance GetFieldDominance() override { return dominance; }
    BMDDisplayModeFlags GetFlags() override { return 0; }
    HRESULT QueryInterface(REFIID, LPVOID *ppv) override { *ppv = nullptr; return E_NOINTERFACE; }
    ULONG AddRef() override { return 1; }
    ULONG Release() override { return 1; }
};

// A driver buffer that gives its bytes only between StartAccess and EndAccess (the UltraStudio HD Mini): wraps the pool slot.
struct AccessGatedBuffer final : IDeckLinkVideoBuffer {
    IDeckLinkVideoBuffer *inner = nullptr;
    int open = 0;
    HRESULT GetBytes(void **bytes) override {
        if (bytes == nullptr) return E_POINTER;
        if (open <= 0) { *bytes = nullptr; return S_OK; }
        return inner->GetBytes(bytes);
    }
    HRESULT GetSize(uint64_t *size) override { return inner->GetSize(size); }
    HRESULT StartAccess(BMDBufferAccessFlags flags) override { open++; return inner->StartAccess(flags); }
    HRESULT EndAccess(BMDBufferAccessFlags flags) override { if (open > 0) open--; return inner->EndAccess(flags); }
    HRESULT QueryInterface(REFIID iid, LPVOID *ppv) override {
        if (ppv == nullptr) return E_POINTER;
        if (sameIID(iid, CFUUIDGetUUIDBytes(IUnknownUUID)) || sameIID(iid, IID_IDeckLinkVideoBuffer)) {
            AddRef();
            *ppv = static_cast<IDeckLinkVideoBuffer *>(this);
            return S_OK;
        }
        *ppv = nullptr;
        return E_NOINTERFACE;
    }
    ULONG AddRef() override { return inner->AddRef(); }
    ULONG Release() override { return inner->Release(); }
};

struct FakeInputFrame final : IDeckLinkVideoInputFrame {
    IDeckLinkVideoBuffer *buffer = nullptr;
    long width = 0, height = 0, rowBytes = 0;
    BMDPixelFormat pixelFormat = 0;
    BMDFrameFlags flags = 0;
    BMDTimeValue hardwareTimestamp = 0;
    BMDTimeValue streamTime = 0;
    long GetWidth() override { return width; }
    long GetHeight() override { return height; }
    long GetRowBytes() override { return rowBytes; }
    BMDPixelFormat GetPixelFormat() override { return pixelFormat; }
    BMDFrameFlags GetFlags() override { return flags; }
    HRESULT GetTimecode(BMDTimecodeFormat, IDeckLinkTimecode **) override { return E_FAIL; }
    HRESULT GetAncillaryData(IDeckLinkVideoFrameAncillary **) override { return E_FAIL; }
    HRESULT GetStreamTime(BMDTimeValue *time, BMDTimeValue *duration, BMDTimeScale) override {
        if (time) *time = streamTime;
        if (duration) *duration = 960;
        return S_OK;
    }
    HRESULT GetHardwareReferenceTimestamp(BMDTimeScale, BMDTimeValue *time, BMDTimeValue *duration) override {
        if (time) *time = hardwareTimestamp;
        if (duration) *duration = 20000;
        return S_OK;
    }
    HRESULT QueryInterface(REFIID iid, LPVOID *ppv) override {
        if (ppv == nullptr) return E_POINTER;
        if (sameIID(iid, IID_IDeckLinkVideoBuffer) && buffer != nullptr) {
            buffer->AddRef();
            *ppv = buffer;
            return S_OK;
        }
        *ppv = nullptr;
        return E_NOINTERFACE;
    }
    ULONG AddRef() override { return 1; }
    ULONG Release() override { return 1; }
};

struct FakeAudioPacket final : IDeckLinkAudioInputPacket {
    std::vector<int32_t> samples;
    long frames = 0;
    BMDTimeValue packetTime = 0;
    long GetSampleFrameCount() override { return frames; }
    HRESULT GetBytes(void **buffer) override { if (buffer) *buffer = samples.data(); return S_OK; }
    HRESULT GetPacketTime(BMDTimeValue *time, BMDTimeScale) override { if (time) *time = packetTime; return S_OK; }
    HRESULT QueryInterface(REFIID, LPVOID *ppv) override { *ppv = nullptr; return E_NOINTERFACE; }
    ULONG AddRef() override { return 1; }
    ULONG Release() override { return 1; }
};

}  // namespace

struct mkdl_input {
    int64_t persistentID = 0;
    bool detached = false;
    Com<IDeckLink> device;
    Com<IDeckLinkInput> input;
    Com<IDeckLinkConfiguration> config;
    mkdl_input_callbacks callbacks{};
    InputShell *shell = nullptr;
    AllocatorPair *pair = nullptr;

    // The pool. `pool` is the current one (read by the callbacks without a lock); `pools` owns it and the retired ones, which are
    // dropped by purge() once the driver holds nothing of them. Both change only under poolMutex, never during a callback on a
    // pool that is being replaced (the replacement happens in enable, with the stream paused or disabled).
    std::mutex poolMutex;
    std::vector<std::unique_ptr<Pool>> pools;
    std::atomic<Pool *> pool{nullptr};
    int32_t nextGeneration = 1;
    std::vector<int32_t> legacyGenerations;  // generations made with the two-flag handshake (mutation 6), kept after the pool is erased
    // Card run 2026-11-28 (Recorder 3G, Desktop Video 16.5): after a same-geometry re-enable that started a new generation, the driver
    // keeps filling the buffers it took from the retired pool and asks for almost no new ones, so a lookup in the current pool alone
    // took every frame for foreign and none reached the owner (243 in 5 s; 960 in 20 s on 2026-11-22). The frame callback and
    // buffer_release also look in the pools published here. Written under poolMutex; read lock-free under InFlight. purgeLocked takes
    // a pool out BEFORE it reads the in-flight counter (both seq_cst), so a call that enters after that read cannot find it. A pool
    // made while the table is full is not published (its frames are foreign, as before).
    static constexpr size_t kPoolLookup = 32;
    std::atomic<Pool *> lookup[kPoolLookup]{};
    std::atomic<int64_t> retiredDeliveries{0};  // frames delivered from a retired pool's buffer (checks and probes)
    bool driverRecycles = false;                // detached model: the simulated driver keeps and cycles its buffers (as on the card)
    void publishLocked(Pool *p) {
        for (auto &entry : lookup) {
            if (entry.load() == nullptr) { entry.store(p); return; }
        }
    }
    void unpublishLocked(const Pool *p) {
        for (auto &entry : lookup) if (entry.load() == p) entry.store(nullptr);
    }
    bool isPublishedLocked(const Pool *p) const {
        for (const auto &entry : lookup) if (entry.load() == p) return true;
        return false;
    }
    // Codex review 24: a pool made while the table was full is published as soon as an entry is free again (it may be retired by
    // then and still be filled by the driver). Every pool here is owned by `pools`, so publishing it is always safe.
    void publishMissingLocked() {
        for (auto &p : pools) if (!isPublishedLocked(p.get())) publishLocked(p.get());
    }
    // A slot of a RETIRED published pool with the current geometry that holds `bytes`, or nullptr. Under InFlight.
    PoolSlot *retiredSlotOf(const void *bytes, const Pool *current) {
        for (auto &entry : lookup) {
            const Pool *p = entry.load();
            if (p == nullptr || p == current || !p->sameGeometry(*current)) continue;
            const int index = p->indexOf(bytes);
            if (index >= 0) return p->slots[static_cast<size_t>(index)].get();
        }
        return nullptr;
    }
    // The published pool of `generation`, or nullptr. Under InFlight.
    Pool *publishedPool(int32_t generation) {
        for (auto &entry : lookup) {
            Pool *p = entry.load();
            if (p != nullptr && p->generation == generation) return p;
        }
        return nullptr;
    }
    size_t poolSize = 12;
    bool poolSizeSet = false;  // mkdl_input_set_pool_size was called: poolSize wins over the computed default

    bool videoEnabled = false;
    bool audioEnabled = false;
    std::mutex audioMutex;  // audio and audioEnabled: written by enable / disable, read by mkdl_input_counters_get (not by the frame path)
    std::atomic<bool> gone{false};  // mkdl_input_mark_gone, or a failed mode read on a device that no longer answers
    std::atomic<uint32_t> activeMode{0};
    std::atomic<int32_t> audioDestroyed{0};  // checks: queues destroyed so far (declared before the queues: it outlives them)
    std::unique_ptr<AudioQueue> audio;
    // Round 9 (finding 3), round 10. The frame path and the writer reach the queue only through acquireAudio, which takes a reference
    // (AudioQueue::users) for the whole use: a peeked block until audio_release, a wait for its whole sleep, a frame push. A queue that
    // a channel change replaces is retired, not freed, and reapAudio frees it once its last reference is gone and no acquireAudio sits
    // between its pointer load and its reference. audio, audioRetired and the held pointer change under audioMutex.
    // Cost on the frame path: an increment of audioInFlight, one load, an increment of users and the two decrements: no lock.
    std::atomic<AudioQueue *> audioCur{nullptr};
    std::atomic<AudioQueue *> audioHeld{nullptr};
    std::atomic<uint64_t> audioHeldId{0};
    std::atomic<int32_t> audioInFlight{0};  // acquireAudio calls between "inFlight++" and "users++"; seq_cst
    std::vector<std::unique_ptr<AudioQueue>> audioRetired;
    bool audioRound9Rule() const { return mutation.load(std::memory_order_relaxed) == MKDL_INPUT_MUTATION_AUDIO_ROUND9_RULE; }
    // The current queue with a reference taken, or nullptr. `point` (checks only, 0 = none): a pause point between the pointer load and
    // the reference. Under the round-9 mutation nothing is registered.
    AudioQueue *acquireAudio(int32_t point) {
        const bool old = audioRound9Rule();
        if (!old) audioInFlight.fetch_add(1, std::memory_order_seq_cst);
        AudioQueue *q = audioCur.load(std::memory_order_seq_cst);
        if (point != 0 && pair->gate.pauseAt(point)) {  // checks only: abandoned, the pointer is not used
            if (!old) audioInFlight.fetch_sub(1, std::memory_order_seq_cst);
            return nullptr;
        }
        if (!old) {
            if (q != nullptr) q->users.fetch_add(1, std::memory_order_seq_cst);
            audioInFlight.fetch_sub(1, std::memory_order_seq_cst);
        }
        return q;
    }
    void dropAudio(AudioQueue *q) {
        if (q != nullptr && !audioRound9Rule()) q->users.fetch_sub(1, std::memory_order_seq_cst);
    }
    // Frees the retired queues nobody references. Order: audioInFlight first, then users (a caller that loaded the pointer before the
    // replacement is counted in one of them). Round-9 mutation: frees all of them when no block is held.
    void reapAudio() {
        std::lock_guard<std::mutex> lock(audioMutex);
        if (audioRound9Rule()) {
            if (audioHeld.load() == nullptr) audioRetired.clear();
            return;
        }
        if (audioInFlight.load(std::memory_order_seq_cst) != 0) return;
        audioRetired.erase(std::remove_if(audioRetired.begin(), audioRetired.end(),
                                          [](const std::unique_ptr<AudioQueue> &q) { return q->users.load(std::memory_order_seq_cst) == 0; }),
                           audioRetired.end());
    }
    std::atomic<int> mutation{MKDL_INPUT_MUTATION_NONE};
    std::atomic<int64_t> closeWaitBound{0};  // detached checks only: close stops waiting for its in-flight scope after this many spins

    std::atomic<int64_t> framesDelivered{0}, framesNoSignal{0}, foreignFrames{0}, allocationFailures{0};
    std::atomic<int64_t> audioQueued{0}, audioDropped{0};
    std::atomic<int64_t> allocationRequests{0}, enableRefusals{0};
    std::atomic<int32_t> driverHeldPeak{0}, ownerHeldPeak{0};

    // Detached input only.
    bool detachedConfigOpen = false;  // a held configuration that accepts every setting and remembers none
    int32_t detachedWidth = 1920, detachedHeight = 1080;
    int64_t detachedFrameDuration = 1, detachedTimeScale = 50;
    uint32_t detachedDominance = bmdProgressiveFrame;
    int32_t detachedModeReadFailure = 0;       // the simulated GetDisplayMode answers this HRESULT (0: it works)
    bool detachedIdentityReadable = true;      // the simulated device answers a read of its own PersistentID
    std::atomic<int64_t> simulatedHardwareNow{0};
    IDeckLinkVideoBufferAllocator *sdkAllocator = nullptr;
    FakeInputFrame fakeFrame;
    AccessGatedBuffer gatedBuffer;
    bool accessGated = false;
    FakeAudioPacket fakePacket;
    FakeDisplayMode fakeMode;
    std::vector<IDeckLinkVideoBuffer *> held;
    std::vector<IDeckLinkVideoBuffer *> enableQueue;  // the buffers the simulated SDK took inside enable: the head of its queue
    std::vector<IDeckLinkVideoBuffer *> driverQueue;  // the rest of the simulated driver's look-ahead (debug_simulate_driver)
    int32_t detachedEnableAllocations = 0;            // buffers the simulated SDK asks for inside every enable

    // Erases the retired pools the driver holds nothing of, unless a call that may have loaded a pool pointer is in flight (then they
    // stay and the next owner-side call erases them). The counter is read AFTER the replacement was published, both seq_cst: a call
    // that increments after this read can only load the new pool. (MKDL_INPUT_MUTATION_PURGE_IGNORES_IN_FLIGHT: the old purge.)
    // Codex review 23: only the pools taken out of the lookup BEFORE the in-flight read are erased (a pool that became idle between
    // two scans would stay published and be read after it is freed), and a pool an allocation made busy again is published again.
    // Codex review 24: nothing is unpublished while a call is in flight (an allocation that loaded a retired pool could otherwise
    // deliver its buffer while the pool is out of the lookup); a pool that could not be published earlier is published once an entry
    // is free. Codex review 25: no allocation (the candidates are marked in the pools themselves), so nothing here can throw.
    void purgeLocked() {
        const bool ignoresInFlight = mutation.load(std::memory_order_relaxed) == MKDL_INPUT_MUTATION_PURGE_IGNORES_IN_FLIGHT;
        if (!ignoresInFlight && pair->inFlight.load() != 0) return;
        Pool *current = pool.load();
        bool any = false;
        for (auto &p : pools) {
            p->purgeCandidate = p.get() != current && p->driverIdle();
            any |= p->purgeCandidate;
        }
        if (!any) {
            publishMissingLocked();
            return;
        }
        // A retired pool the driver holds nothing of gets no more frames: out of the lookup first, then the in-flight read.
        for (auto &p : pools) if (p->purgeCandidate) unpublishLocked(p.get());
        if (!ignoresInFlight && pair->inFlight.load() != 0) {
            // A call entered meanwhile; it may be an allocation that loaded one of these pools before it was replaced.
            for (auto &p : pools) {
                if (p->purgeCandidate) publishLocked(p.get());
                p->purgeCandidate = false;
            }
            return;
        }
        // No call is in flight, and one that enters now loads only the current pool, so the candidates' state is final. An
        // allocation that had loaded one of them and claimed a slot before this read left it busy: that pool is published again.
        for (auto it = pools.begin(); it != pools.end();) {
            Pool *p = it->get();
            if (p->purgeCandidate && p->driverIdle()) {
                it = pools.erase(it);  // erase from a vector never allocates
                continue;
            }
            if (p->purgeCandidate) publishLocked(p);
            p->purgeCandidate = false;
            ++it;
        }
        publishMissingLocked();
    }

    // Owner-side calls (enable, disable, counters): drops a retired pool the driver no longer holds a buffer of. Never from the driver's
    // Release. (MKDL_INPUT_MUTATION_NO_OWNER_SIDE_PURGE: not at all.)
    // `skipMutation`: the mutation that removes this call site's purge only.
    void purgeRetired(int32_t skipMutation) {
        const int32_t mode = mutation.load(std::memory_order_relaxed);
        if (mode == MKDL_INPUT_MUTATION_NO_OWNER_SIDE_PURGE || mode == skipMutation) return;
        std::lock_guard<std::mutex> lock(poolMutex);
        purgeLocked();
    }

    // Detached model: when an enable has taken its buffers the simulated SDK lets go of the queue of the earlier enables (their
    // generation is retired; the driver would not deliver them). MKDL_INPUT_MUTATION_SIM_KEEPS_OLD_QUEUE: it keeps them.
    void dropObsoleteQueues() {
        Pool *current = pool.load();
        if (current == nullptr || driverRecycles || mutation.load(std::memory_order_relaxed) == MKDL_INPUT_MUTATION_SIM_KEEPS_OLD_QUEUE) return;
        for (auto *queue : {&enableQueue, &driverQueue}) {
            for (auto it = queue->begin(); it != queue->end();) {
                IDeckLinkVideoBuffer *buffer = *it;
                if (static_cast<PoolSlot *>(buffer)->generation != current->generation) {
                    it = queue->erase(it);
                    buffer->Release();
                } else {
                    ++it;
                }
            }
        }
    }

    // How many buffers a pool for this geometry has: the owner's set_pool_size, else the byte budget (defaultPoolCount).
    size_t poolCountFor(int32_t height, uint32_t rowBytes) const {
        return poolSizeSet ? poolSize : defaultPoolCount(static_cast<uint64_t>(rowBytes) * static_cast<uint64_t>(height));
    }

    // Replaces the pool unless the current one already has this geometry. Returns false when no pool could be made.
    // `freshIfBusy` (mkdl_input_enable): a same-geometry enable while the driver still holds buffers of the current pool starts a new
    // generation, so the enable's first allocations do not meet the old queue (MK Wall finding 64: E_OUTOFMEMORY 0x80000002).
    bool ensurePool(int32_t width, int32_t height, uint32_t pixelFormat, uint32_t rowBytes, uint64_t minimumSize, bool freshIfBusy = false) {
        bool changed = false;
        {
            std::lock_guard<std::mutex> lock(poolMutex);
            Pool *current = pool.load();
            const size_t count = poolCountFor(height, rowBytes);
            if (current != nullptr && current->matches(width, height, rowBytes, pixelFormat, count)) {
                bool bigEnough = true;
                for (const auto &slot : current->slots) if (slot->size < minimumSize) bigEnough = false;
                const bool replaceBusy = freshIfBusy && mutation.load(std::memory_order_relaxed) != MKDL_INPUT_MUTATION_REENABLE_KEEPS_POOL &&
                                         !current->driverIdle();
                if (bigEnough && !replaceBusy) return true;
            }
            std::unique_ptr<Pool> made = makePool(nextGeneration, count, width, height, pixelFormat, rowBytes, minimumSize,
                                                  mutation.load(std::memory_order_relaxed) == MKDL_INPUT_MUTATION_TWO_FLAG_RELEASE);
            if (!made) return false;
            nextGeneration++;
            if (made->legacy) legacyGenerations.push_back(made->generation);
            // Owned first (push_back may throw), then published (Codex review 24).
            Pool *const madePointer = made.get();
            pools.push_back(std::move(made));
            pool.store(madePointer);
            publishLocked(madePointer);
            purgeLocked();
            changed = true;
        }
        if (changed && callbacks.poolChanged != nullptr) { CallbackScope scope(this); callbacks.poolChanged(callbacks.context); }
        return true;
    }

    static void raisePeak(std::atomic<int32_t> &peak, int32_t value) {
        int32_t seen = peak.load(std::memory_order_relaxed);
        while (value > seen && !peak.compare_exchange_weak(seen, value, std::memory_order_relaxed)) {}
    }

    // High-water marks of the buffers the driver holds (driver refs > 0) and the owner holds. Read at each allocation only, never at rest.
    // The driver's count is over the current AND the retired pools (buffers of older generations it still holds); the pools are walked
    // under poolMutex, taken with try_lock so the driver never waits for a pool replacement: if the lock is busy this sample counts the
    // current pool only. The slots are read one after the other, so under concurrency it is a sample, not one instant.
    void notePeaks(const Pool *current) {
        int32_t driver = 0, held = 0;
        for (const auto &slot : current->slots) if (slot->ownerHolds()) held++;
        std::unique_lock<std::mutex> lock(poolMutex, std::try_to_lock);
        if (lock.owns_lock() && mutation.load(std::memory_order_relaxed) != MKDL_INPUT_MUTATION_PEAK_CURRENT_POOL_ONLY) {
            for (const auto &pool : pools) for (const auto &slot : pool->slots) if (slot->driverRefs() > 0) driver++;
        } else {
            for (const auto &slot : current->slots) if (slot->driverRefs() > 0) driver++;
        }
        raisePeak(driverHeldPeak, driver);
        raisePeak(ownerHeldPeak, held);
    }

    HRESULT allocate(IDeckLinkVideoBuffer **out) {
        Pool *current = pool.load();
        if (pair->gate.pauseAt(1)) return E_FAIL;  // checks only
        if (current == nullptr || out == nullptr) return E_FAIL;
        allocationRequests.fetch_add(1, std::memory_order_relaxed);
        PoolSlot *slot = current->claimFree();
        if (slot == nullptr && callbacks.reclaim != nullptr && mutation.load(std::memory_order_relaxed) != MKDL_INPUT_MUTATION_NEVER_RECLAIM) {
            { CallbackScope scope(this); callbacks.reclaim(callbacks.context); }
            slot = current->claimFree();
        }
        notePeaks(current);
        if (slot == nullptr) {
            allocationFailures.fetch_add(1, std::memory_order_relaxed);
            return E_OUTOFMEMORY;
        }
        *out = static_cast<IDeckLinkVideoBuffer *>(slot);
        return S_OK;
    }

    // The hardware clock in microseconds, or false when it cannot be read.
    bool hardwareNow(int64_t *microseconds) {
        if (detached) {
            *microseconds = simulatedHardwareNow.load(std::memory_order_relaxed);
            return true;
        }
        if (!input) return false;
        BMDTimeValue now = 0, inFrame = 0, perFrame = 0;
        if (input->GetHardwareReferenceClock(1000000, &now, &inFrame, &perFrame) != S_OK) return false;
        *microseconds = now;
        return true;
    }

    HRESULT onFrame(IDeckLinkVideoInputFrame *frame, IDeckLinkAudioInputPacket *audioPacket) {
        if (frame == nullptr) return S_OK;
        InFlight inFlight(pair);  // the pool pointer below is read while a replacement may purge (see purgeLocked)
        const uint64_t arrived = mach_absolute_time();
        mkdl_input_frame_info info;
        std::memset(&info, 0, sizeof(info));
        info.arrivedHostTime = arrived;
        info.hostTime = arrived;
        info.poolIndex = -1;
        info.mode = activeMode.load(std::memory_order_relaxed);
        info.width = static_cast<int32_t>(frame->GetWidth());
        info.height = static_cast<int32_t>(frame->GetHeight());
        info.noSignal = (frame->GetFlags() & bmdFrameHasNoInputSource) != 0 ? 1 : 0;

        // When the picture was captured: the arrival time minus how long ago the hardware stamped it.
        BMDTimeValue hardwareFrame = 0, hardwareDuration = 0;
        int64_t hardwareNowUs = 0;
        if (frame->GetHardwareReferenceTimestamp(1000000, &hardwareFrame, &hardwareDuration) == S_OK && hardwareNow(&hardwareNowUs) &&
            hardwareNowUs >= hardwareFrame) {
            const int64_t age = ticksFromNanoseconds((hardwareNowUs - hardwareFrame) * 1000);
            info.hostTime = arrived > static_cast<uint64_t>(age) ? arrived - static_cast<uint64_t>(age) : arrived;
        }
        BMDTimeValue streamTime = 0, streamDuration = 0;
        frame->GetStreamTime(&streamTime, &streamDuration, 48000);
        info.streamTime = streamTime;

        Pool *current = pool.load();
        info.generation = current != nullptr ? current->generation : 0;
        PoolSlot *slot = nullptr;
        if (info.noSignal == 0 && current != nullptr) {
            IDeckLinkVideoBuffer *buffer = nullptr;
            void *bytes = nullptr;
            if (frame->QueryInterface(IID_IDeckLinkVideoBuffer, reinterpret_cast<void **>(&buffer)) == S_OK && buffer != nullptr) {
                // The bytes are readable only between StartAccess and EndAccess (SDK 14+). The Recorder 3G hands them out without it;
                // the UltraStudio HD Mini gives null, so every frame looked foreign and none reached the owner (MK Wall finding 54).
                const bool access = mutation.load(std::memory_order_relaxed) != MKDL_INPUT_MUTATION_NO_START_ACCESS;
                const bool accessed = access && buffer->StartAccess(bmdBufferAccessRead) == S_OK;
                if ((accessed || !access) && buffer->GetBytes(&bytes) == S_OK && bytes != nullptr) {
                    const int index = current->indexOf(bytes);
                    if (index >= 0) {
                        slot = current->slots[static_cast<size_t>(index)].get();
                    } else if (mutation.load(std::memory_order_relaxed) != MKDL_INPUT_MUTATION_FRAME_CURRENT_POOL_ONLY) {
                        // A buffer of a retired pool with this geometry (card run 2026-11-28): deliver it with its own generation.
                        slot = retiredSlotOf(bytes, current);
                        if (slot != nullptr) {
                            info.generation = slot->generation;
                            retiredDeliveries.fetch_add(1, std::memory_order_relaxed);
                        }
                    }
                }
                if (accessed) buffer->EndAccess(bmdBufferAccessRead);
                buffer->Release();
            }
            if (slot == nullptr) foreignFrames.fetch_add(1, std::memory_order_relaxed);
        }
        if (slot != nullptr) {
            slot->ownerTake();  // the owner holds the picture from here on
            info.poolIndex = slot->index;
            info.buffer = slot->buffer;
        }

        // Audio: the packet's place on the stream clock relative to the frame, moved onto the host clock.
        // Once, with a reference for the push: a replacement does not free the queue under us (no lock).
        AudioQueue *const audioQueue = audioPacket != nullptr ? acquireAudio(0) : nullptr;
        if (audioQueue != nullptr) {
            void *data = nullptr;
            BMDTimeValue packetTime = 0;
            const long frames = audioPacket->GetSampleFrameCount();
            if (frames > 0 && audioPacket->GetBytes(&data) == S_OK && data != nullptr &&
                audioPacket->GetPacketTime(&packetTime, 48000) == S_OK) {
                const int64_t offsetNs = (static_cast<int64_t>(packetTime) - static_cast<int64_t>(streamTime)) * 1000000000LL / 48000;
                const int64_t host = static_cast<int64_t>(info.hostTime) + ticksFromNanoseconds(offsetNs);
                if (audioQueue->push(static_cast<const int32_t *>(data), static_cast<int32_t>(frames), host > 0 ? static_cast<uint64_t>(host) : 0,
                                packetTime)) {
                    info.audioQueued = 1;
                    audioQueued.fetch_add(1, std::memory_order_relaxed);
                } else {
                    audioDropped.fetch_add(1, std::memory_order_relaxed);
                }
            }
            dropAudio(audioQueue);
        }

        const int mode = mutation.load(std::memory_order_relaxed);
        CVPixelBufferRef copy = nullptr;
        if (mode == MKDL_INPUT_MUTATION_COPY_INTO_FRESH_BUFFER && slot != nullptr) {
            // NEGATIVE CONTROL: the picture is copied into a fresh buffer and that buffer is reported instead of the pool's.
            CVPixelBufferCreate(kCFAllocatorDefault, static_cast<size_t>(current->width), static_cast<size_t>(current->height),
                                CVPixelBufferGetPixelFormatType(slot->buffer), nullptr, &copy);
            if (copy != nullptr) {
                CVPixelBufferLockBaseAddress(copy, 0);
                if (void *to = CVPixelBufferGetBaseAddress(copy)) {
                    std::memcpy(to, slot->base, std::min<uint64_t>(slot->size, CVPixelBufferGetDataSize(copy)));
                }
                info.buffer = copy;
            }
        } else if (mode == MKDL_INPUT_MUTATION_ALLOCATE_PER_FRAME) {
            // NEGATIVE CONTROL: one allocation per frame in the callback.
            void *volatile scratch = std::malloc(64);
            if (scratch != nullptr) { *static_cast<volatile uint8_t *>(scratch) = 1; std::free(scratch); }
        }

        if (info.noSignal != 0) framesNoSignal.fetch_add(1, std::memory_order_relaxed);
        else framesDelivered.fetch_add(1, std::memory_order_relaxed);
        if (callbacks.frame != nullptr) { CallbackScope scope(this); callbacks.frame(callbacks.context, &info); }
        if (copy != nullptr) {
            CVPixelBufferUnlockBaseAddress(copy, 0);
            CFRelease(copy);
        }
        return S_OK;
    }

    HRESULT onFormatChanged(BMDVideoInputFormatChangedEvents events, IDeckLinkDisplayMode *mode, BMDDetectedVideoInputFormatFlags flags) {
        if (mode == nullptr || callbacks.formatChanged == nullptr) return S_OK;
        mkdl_input_format format;
        std::memset(&format, 0, sizeof(format));
        format.mode = mode->GetDisplayMode();
        format.width = static_cast<int32_t>(mode->GetWidth());
        format.height = static_cast<int32_t>(mode->GetHeight());
        BMDTimeValue duration = 0;
        BMDTimeScale scale = 0;
        mode->GetFrameRate(&duration, &scale);
        format.frameDuration = duration;
        format.timeScale = scale;
        format.fieldDominance = mode->GetFieldDominance();
        format.detectedFlags = flags;
        format.events = events;
        CallbackScope scope(this);
        callbacks.formatChanged(callbacks.context, &format);
        return S_OK;
    }

    void stopAndRelease() {
        if (videoEnabled && input) {
            input->StopStreams();
            if (audioEnabled) input->DisableAudioInput();
            input->DisableVideoInput();
            input->SetCallback(nullptr);
        }
        videoEnabled = false;
        {
            std::lock_guard<std::mutex> audioLock(audioMutex);
            audioEnabled = false;
        }
        giveBackShell(shell);  // waits for a callback in flight
        shell = nullptr;
        reapAudio();
    }
};

namespace {

HRESULT InputShell::VideoInputFormatChanged(BMDVideoInputFormatChangedEvents events, IDeckLinkDisplayMode *mode,
                                            BMDDetectedVideoInputFormatFlags flags) {
    std::lock_guard<std::recursive_mutex> lock(m);
    return target != nullptr ? target->onFormatChanged(events, mode, flags) : S_OK;
}

HRESULT InputShell::VideoInputFrameArrived(IDeckLinkVideoInputFrame *frame, IDeckLinkAudioInputPacket *audio) {
    std::lock_guard<std::recursive_mutex> lock(m);
    return target != nullptr ? target->onFrame(frame, audio) : S_OK;
}

HRESULT AllocatorPair::AllocateVideoBuffer(IDeckLinkVideoBuffer **out) {
    InFlight inFlight(this);
    Input *o = owner.load();
    if (gate.pauseAt(3)) return E_FAIL;  // checks only
    return o != nullptr ? o->allocate(out) : E_FAIL;
}

HRESULT AllocatorPair::GetVideoBufferAllocator(uint32_t bufferSize, uint32_t width, uint32_t height, uint32_t rowBytes,
                                               BMDPixelFormat pixelFormat, IDeckLinkVideoBufferAllocator **allocator) {
    InFlight inFlight(this);
    Input *o = owner.load();
    if (o == nullptr || allocator == nullptr) return E_FAIL;
    if (!o->ensurePool(static_cast<int32_t>(width), static_cast<int32_t>(height), pixelFormat, rowBytes, bufferSize)) return E_OUTOFMEMORY;
    *allocator = static_cast<IDeckLinkVideoBufferAllocator *>(this);
    return S_OK;
}

bool validInput(Input *o) { return o != nullptr && (o->detached || o->input); }

}  // namespace

// ---- C API: the device -------------------------------------------------------------------------------------------------

extern "C" int32_t mkdl_input_open(int64_t persistentID, mkdl_input **out) {
    if (out == nullptr) return E_POINTER;
    *out = nullptr;
    initTimebase();
    int32_t error = 0;
    Com<IDeckLink> device = findDevice(persistentID, &error);
    if (!device) return error;
    Com<IDeckLinkInput> input;
    if (!queryInterface(device.get(), IID_IDeckLinkInput, input)) return MKDL_E_UNSUPPORTED;
    std::unique_ptr<Input> o(new Input);
    o->persistentID = persistentID;
    o->device = std::move(device);
    o->input = std::move(input);
    o->pair = new AllocatorPair;  // never deleted, see AllocatorPair
    o->pair->owner.store(o.get());
    *out = o.release();
    return S_OK;
}

extern "C" int32_t mkdl_input_open_detached(mkdl_input **out) {
    if (out == nullptr) return E_POINTER;
    initTimebase();
    std::unique_ptr<Input> o(new Input);
    o->detached = true;
    o->pair = new AllocatorPair;
    o->pair->owner.store(o.get());
    *out = o.release();
    return S_OK;
}

extern "C" void mkdl_input_close(mkdl_input *o) {
    if (o == nullptr) return;
    // Called from inside one of this input's callbacks it would wait for the very call it stands in (and StopStreams may wait for it
    // in the driver): refuse, log, leave the input open for the owner's close. (MKDL_INPUT_MUTATION_CLOSE_IN_CALLBACK_PROCEEDS: proceeds.)
    const int32_t closeMode = o->mutation.load(std::memory_order_relaxed);
    if (closeMode != MKDL_INPUT_MUTATION_CLOSE_IN_CALLBACK_PROCEEDS &&
        insideCaptureCallback(closeMode == MKDL_INPUT_MUTATION_CLOSE_INNERMOST_CALLBACK_ONLY ? static_cast<const void *>(o) : nullptr)) {
        os_log_fault(OS_LOG_DEFAULT, "mkdl_input_close called from inside a capture callback: ignored, close from the owner thread");
        gCloseRefused.fetch_add(1, std::memory_order_relaxed);
        return;
    }
    o->pair->owner.store(nullptr);
    o->stopAndRelease();
    // An allocator call that loaded the owner before the store above, or an owner-side call, may still be using the input: wait for
    // them (each is short; the counter is on the never-deleted pair). MKDL_INPUT_MUTATION_PURGE_IGNORES_IN_FLIGHT: the old close.
    if (o->mutation.load() != MKDL_INPUT_MUTATION_PURGE_IGNORES_IN_FLIGHT) {
        int64_t spins = 0;
        while (o->pair->inFlight.load() != 0) {
            gCloseWaits.fetch_add(1, std::memory_order_relaxed);
            std::this_thread::yield();
            const int64_t bound = o->closeWaitBound.load(std::memory_order_relaxed);
            if (bound > 0 && ++spins > bound) {  // a check armed a bound: record the self-wait and leave the input alive
                gCloseSelfWaits.fetch_add(1, std::memory_order_relaxed);
                return;
            }
        }
    }
    for (IDeckLinkVideoBuffer *buffer : o->held) buffer->Release();
    o->held.clear();
    for (IDeckLinkVideoBuffer *buffer : o->enableQueue) buffer->Release();
    o->enableQueue.clear();
    for (IDeckLinkVideoBuffer *buffer : o->driverQueue) buffer->Release();
    o->driverQueue.clear();
    o->config.reset();
    {
        std::lock_guard<std::mutex> lock(o->poolMutex);
        o->pool.store(nullptr);
        for (auto &entry : o->lookup) entry.store(nullptr);
        // A pool the driver still holds a buffer of is left to leak rather than freed under it.
        for (auto &pool : o->pools) if (!pool->driverIdle()) (void)pool.release();
        o->pools.clear();
    }
    delete o;
    gInputsDestroyed.fetch_add(1, std::memory_order_relaxed);
}

extern "C" char *mkdl_input_snapshot_json(mkdl_input *o) {
    if (o == nullptr || !o->device) return nullptr;
    return DLKEngineDeviceSnapshotJSONForDevice(o->device.get());
}

extern "C" int64_t mkdl_input_busy(mkdl_input *o) {
    if (o == nullptr || !o->device) return -1;
    Com<IDeckLinkStatus> status;
    if (!queryInterface(o->device.get(), IID_IDeckLinkStatus, status)) return -1;
    int64_t value = 0;
    return status->GetInt(bmdDeckLinkStatusBusy, &value) == S_OK ? value : -1;
}

extern "C" void mkdl_input_set_callbacks(mkdl_input *o, const mkdl_input_callbacks *callbacks) {
    if (o == nullptr || callbacks == nullptr) return;
    o->callbacks = *callbacks;
}

extern "C" void mkdl_input_set_pool_size(mkdl_input *o, int32_t count) {
    if (o == nullptr) return;
    o->poolSize = static_cast<size_t>(count < 2 ? 2 : count > 64 ? 64 : count);
    o->poolSizeSet = true;
}

extern "C" int32_t mkdl_input_default_pool_count(uint32_t pixelFormat, int32_t width, int32_t height) {
    const uint32_t rowBytes = rowBytesFor(pixelFormat, width);
    if (rowBytes == 0 || height <= 0) return 0;
    return static_cast<int32_t>(defaultPoolCount(static_cast<uint64_t>(rowBytes) * static_cast<uint64_t>(height)));
}

extern "C" void mkdl_input_set_mutation(mkdl_input *o, int32_t mutation) {
    if (o == nullptr) return;
    o->mutation.store(mutation);
}

// ---- C API: held configuration ------------------------------------------------------------------------------------------

extern "C" int32_t mkdl_input_config_open(mkdl_input *o) {
    if (o != nullptr && o->detached) { o->detachedConfigOpen = true; return S_OK; }
    if (o == nullptr || !o->device) return MKDL_E_BAD_STATE;
    if (o->config) return S_OK;
    return queryInterface(o->device.get(), IID_IDeckLinkConfiguration, o->config) ? S_OK : MKDL_E_UNSUPPORTED;
}

extern "C" int32_t mkdl_input_config_set_flag(mkdl_input *o, uint32_t id, int32_t value) {
    if (o != nullptr && o->detached) return o->detachedConfigOpen ? S_OK : MKDL_E_BAD_STATE;
    if (o == nullptr || !o->config) return MKDL_E_BAD_STATE;
    return o->config->SetFlag(id, value != 0);
}

extern "C" int32_t mkdl_input_config_get_flag(mkdl_input *o, uint32_t id, int32_t *value) {
    if (o == nullptr || !o->config || value == nullptr) return MKDL_E_BAD_STATE;
    bool flag = false;
    const HRESULT hr = o->config->GetFlag(id, &flag);
    if (hr == S_OK) *value = flag ? 1 : 0;
    return hr;
}

extern "C" int32_t mkdl_input_config_set_int(mkdl_input *o, uint32_t id, int64_t value) {
    if (o != nullptr && o->detached) return o->detachedConfigOpen ? S_OK : MKDL_E_BAD_STATE;
    if (o == nullptr || !o->config) return MKDL_E_BAD_STATE;
    return o->config->SetInt(id, value);
}

extern "C" int32_t mkdl_input_config_get_int(mkdl_input *o, uint32_t id, int64_t *value) {
    if (o == nullptr || !o->config || value == nullptr) return MKDL_E_BAD_STATE;
    return o->config->GetInt(id, value);
}

extern "C" int32_t mkdl_input_config_write(mkdl_input *o) {
    if (o == nullptr || !o->config) return MKDL_E_BAD_STATE;
    return o->config->WriteConfigurationToPreferences();
}

extern "C" void mkdl_input_config_release(mkdl_input *o) {
    if (o == nullptr) return;
    o->detachedConfigOpen = false;
    o->config.reset();
}

// ---- C API: capture ----------------------------------------------------------------------------------------------------

// K6: the display-mode read failed. NO_DEVICE when the device itself no longer answers a read of its own PersistentID (a pulled
// card; the handle is then marked gone), UNSUPPORTED when it still answers (a mode the card does not have). Nothing else tells the
// input the device is gone: it has no hub subscription, so an app that sees the removal first calls mkdl_input_mark_gone.
static int32_t modeReadFailureAnswer(Input *o) {
    if (o->mutation.load(std::memory_order_relaxed) == MKDL_INPUT_MUTATION_MODE_FAILURE_IS_UNSUPPORTED) return MKDL_E_UNSUPPORTED;
    bool answers = false;
    if (o->detached) {
        answers = o->detachedIdentityReadable;
    } else if (o->device) {
        Com<IDeckLinkProfileAttributes> attributes;
        int64_t id = 0;
        answers = queryInterface(o->device.get(), IID_IDeckLinkProfileAttributes, attributes) &&
                  attributes->GetInt(BMDDeckLinkPersistentID, &id) == S_OK;
    }
    if (answers) return MKDL_E_UNSUPPORTED;
    o->gone.store(true);
    return MKDL_E_NO_DEVICE;
}

extern "C" int32_t mkdl_input_enable(mkdl_input *o, uint32_t mode, uint32_t pixelFormat, int32_t formatDetection, int32_t audioChannels) {
    if (!validInput(o)) return MKDL_E_BAD_STATE;
    // K6: a device known to be gone is NO_DEVICE up front, before the pixel format is judged. (MKDL_INPUT_MUTATION_MODE_FAILURE_IS_UNSUPPORTED:
    // no such answer; MKDL_INPUT_MUTATION_GONE_AFTER_FORMAT_CHECK: the format is judged first.)
    const int32_t mutation = o->mutation.load(std::memory_order_relaxed);
    const bool noGoneAnswer = mutation == MKDL_INPUT_MUTATION_MODE_FAILURE_IS_UNSUPPORTED;
    if (mutation != MKDL_INPUT_MUTATION_GONE_AFTER_FORMAT_CHECK && !noGoneAnswer && o->gone.load()) return MKDL_E_NO_DEVICE;
    if (cvFormatFor(pixelFormat) == 0) return MKDL_E_UNSUPPORTED;
    if (mutation == MKDL_INPUT_MUTATION_GONE_AFTER_FORMAT_CHECK && o->gone.load()) return MKDL_E_NO_DEVICE;
    o->purgeRetired(MKDL_INPUT_MUTATION_NO_PURGE_IN_ENABLE);

    int32_t width = 0, height = 0;
    if (o->detached) {
        if (o->detachedModeReadFailure != 0) return modeReadFailureAnswer(o);
        width = o->detachedWidth;
        height = o->detachedHeight;
    } else {
        IDeckLinkDisplayMode *rawMode = nullptr;
        if (o->input->GetDisplayMode(mode, &rawMode) != S_OK || rawMode == nullptr) return modeReadFailureAnswer(o);
        Com<IDeckLinkDisplayMode> displayMode(rawMode);
        width = static_cast<int32_t>(displayMode->GetWidth());
        height = static_cast<int32_t>(displayMode->GetHeight());
    }
    if (width <= 0 || height <= 0) return MKDL_E_UNSUPPORTED;
    const uint32_t rowBytes = rowBytesFor(pixelFormat, width);

    // The callback shell is attached before the first enable. A second enable (the format-change path) keeps it.
    if (o->shell == nullptr) o->shell = takeShell(o);

    // The pool for this mode exists before the driver asks (GetVideoBufferAllocator then finds it; it makes a new one only if the
    // driver wants other rows or a larger buffer).
    if (!o->ensurePool(width, height, pixelFormat, rowBytes, static_cast<uint64_t>(rowBytes) * static_cast<uint64_t>(height), true)) {
        return MKDL_E_NO_MEMORY;
    }

    if (o->detached) {
        IDeckLinkVideoBufferAllocator *allocator = nullptr;
        const HRESULT hr = o->pair->GetVideoBufferAllocator(static_cast<uint32_t>(rowBytes) * static_cast<uint32_t>(height), width, height,
                                                           rowBytes, pixelFormat, &allocator);
        if (hr != S_OK) return hr;
        o->sdkAllocator = allocator;
        // The simulated SDK's own allocations inside the enable (debug_set_enable_allocations): a refusal fails the enable.
        std::vector<IDeckLinkVideoBuffer *> taken;
        for (int32_t i = 0; i < o->detachedEnableAllocations; i++) {
            IDeckLinkVideoBuffer *buffer = nullptr;
            if (allocator->AllocateVideoBuffer(&buffer) != S_OK || buffer == nullptr) {
                for (IDeckLinkVideoBuffer *b : taken) b->Release();
                o->enableRefusals.fetch_add(1, std::memory_order_relaxed);
                return static_cast<int32_t>(E_OUTOFMEMORY);
            }
            taken.push_back(buffer);
        }
        for (IDeckLinkVideoBuffer *b : taken) o->enableQueue.push_back(b);
        o->dropObsoleteQueues();
        o->videoEnabled = true;
    } else {
        o->input->SetCallback(o->shell);
        const BMDVideoInputFlags flags = formatDetection != 0 ? bmdVideoInputEnableFormatDetection : bmdVideoInputFlagDefault;
        const HRESULT hr = o->input->EnableVideoInputWithAllocatorProvider(mode, pixelFormat, flags,
                                                                          static_cast<IDeckLinkVideoBufferAllocatorProvider *>(o->pair));
        if (hr != S_OK) {
            o->input->SetCallback(nullptr);
            o->enableRefusals.fetch_add(1, std::memory_order_relaxed);
            return hr;  // 0x80000009 = another owner (M0 section 3)
        }
        o->videoEnabled = true;
    }
    o->activeMode.store(mode);

    // K7: the SDK calls (attribute query, EnableAudioInput) run outside audioMutex; the queue and audioEnabled are then published
    // together under it, as counters_get reads them. (MKDL_INPUT_MUTATION_AUDIO_LOCK_ACROSS_SDK_CALLS: held across the SDK calls.)
    std::unique_lock<std::mutex> audioLock(o->audioMutex, std::defer_lock);
    if (o->mutation.load(std::memory_order_relaxed) == MKDL_INPUT_MUTATION_AUDIO_LOCK_ACROSS_SDK_CALLS) audioLock.lock();
    if (!o->audioEnabled) {  // written only by enable / disable (the owner's calls), so this read needs no lock
        o->pair->gate.pauseAt(6);  // checks only: before the SDK calls of the audio section, no lock held
        if (o->mutation.load(std::memory_order_relaxed) == MKDL_INPUT_MUTATION_AUDIO_LOCK_AFTER_PAUSE) audioLock.lock();
        int64_t maximum = 0;
        if (o->device) {
            Com<IDeckLinkProfileAttributes> attributes;
            if (queryInterface(o->device.get(), IID_IDeckLinkProfileAttributes, attributes)) {
                attributes->GetInt(BMDDeckLinkMaximumAudioChannels, &maximum);
            }
        }
        int64_t wanted = audioChannels < 2 ? 2 : audioChannels;
        if (maximum > 0 && wanted > maximum) wanted = maximum;
        const int32_t channels = wanted >= 16 ? 16 : wanted >= 8 ? 8 : 2;
        // Pause point 7 stands in for the EnableAudioInput call on a detached input (checks only: no lock may be held inside it).
        if (o->detached ? !o->pair->gate.pauseAt(7)
                        : o->input->EnableAudioInput(bmdAudioSampleRate48kHz, bmdAudioSampleType32bitInteger, static_cast<uint32_t>(channels)) == S_OK) {
            if (!audioLock.owns_lock()) audioLock.lock();
            if (!o->audio || o->audio->channels() != channels) {
                std::unique_ptr<AudioQueue> fresh(new AudioQueue(channels));
                fresh->destroyedCounter = &o->audioDestroyed;
                // Round 9: the old queue is retired, not freed (a peeked block stays valid until its release).
                // MKDL_INPUT_MUTATION_AUDIO_FREE_AT_ONCE: freed at once, a release goes to the current queue (before round 9).
                if (o->audio && o->mutation.load(std::memory_order_relaxed) != MKDL_INPUT_MUTATION_AUDIO_FREE_AT_ONCE) {
                    o->audioRetired.push_back(std::move(o->audio));
                }
                o->audio = std::move(fresh);
                // seq_cst (round 11, review 10 finding 3): this store, acquireAudio's inFlight++, audioCur load, users++, inFlight--
                // and reapAudio's two zero checks are all seq_cst: one total order. The reaper runs after this store. A reader whose
                // inFlight++ is before the reaper's inFlight load either is still counted there (the reaper keeps Q) or has done
                // users++ before its inFlight--, so the users check sees it. A reader whose inFlight++ is after that load is also
                // after this store, so its audioCur load returns the new queue, never Q. With a release store the last step fails.
                o->audioCur.store(o->audio.get(), std::memory_order_seq_cst);
            }
            o->pair->gate.pauseAt(5);  // checks only: inside the audio section, the queue made and audio not yet marked enabled
            o->audioEnabled = true;
        }
    }
    return S_OK;
}

extern "C" int32_t mkdl_input_start(mkdl_input *o) {
    if (!validInput(o) || !o->videoEnabled) return MKDL_E_BAD_STATE;
    return o->detached ? S_OK : o->input->StartStreams();
}

extern "C" int32_t mkdl_input_pause(mkdl_input *o) {
    if (!validInput(o) || !o->videoEnabled) return MKDL_E_BAD_STATE;
    return o->detached ? S_OK : o->input->PauseStreams();
}

extern "C" int32_t mkdl_input_flush(mkdl_input *o) {
    if (!validInput(o) || !o->videoEnabled) return MKDL_E_BAD_STATE;
    return o->detached ? S_OK : o->input->FlushStreams();
}

extern "C" int32_t mkdl_input_disable(mkdl_input *o) {
    if (!validInput(o)) return MKDL_E_BAD_STATE;
    if (o->videoEnabled && o->input) {
        o->input->StopStreams();
        if (o->audioEnabled) o->input->DisableAudioInput();
        o->input->DisableVideoInput();
        o->input->SetCallback(nullptr);
    }
    o->videoEnabled = false;
    {
        std::lock_guard<std::mutex> audioLock(o->audioMutex);
        o->audioEnabled = false;
    }
    giveBackShell(o->shell);  // waits for a callback in flight
    o->shell = nullptr;
    o->reapAudio();
    o->purgeRetired(MKDL_INPUT_MUTATION_NO_PURGE_IN_DISABLE);
    return S_OK;
}

extern "C" void mkdl_input_counters_get(mkdl_input *o, mkdl_input_counters *out) {
    if (out == nullptr) return;
    std::memset(out, 0, sizeof(*out));
    if (o == nullptr) return;
    out->framesDelivered = o->framesDelivered.load();
    out->framesNoSignal = o->framesNoSignal.load();
    out->foreignFrames = o->foreignFrames.load();
    out->allocationFailures = o->allocationFailures.load();
    out->audioBlocksQueued = o->audioQueued.load();
    out->audioBlocksDropped = o->audioDropped.load();
    {
        // K7: one snapshot of the queue and the flag, under the lock enable / disable write them under. Not on the frame path.
        // (MKDL_INPUT_MUTATION_COUNTERS_WITHOUT_AUDIO_LOCK: read without it.)
        std::unique_lock<std::mutex> audioLock(o->audioMutex, std::defer_lock);
        if (o->mutation.load(std::memory_order_relaxed) != MKDL_INPUT_MUTATION_COUNTERS_WITHOUT_AUDIO_LOCK) audioLock.lock();
        out->audioChannels = o->audio ? o->audio->channels() : 0;
        out->audioEnabled = o->audioEnabled ? 1 : 0;
    }
    out->allocationRequests = o->allocationRequests.load();
    out->reenableRefusals = o->enableRefusals.load();
    out->driverHeldPeak = o->driverHeldPeak.load();
    out->ownerHeldPeak = o->ownerHeldPeak.load();
    o->purgeRetired(MKDL_INPUT_MUTATION_NO_PURGE_IN_COUNTERS);  // an owner-side call: an idle retired pool goes now
    // The pool is read under the lock that guards its replacement, so generation, count and bytes are one pool and it cannot be freed
    // under the walk.
    std::lock_guard<std::mutex> lock(o->poolMutex);
    if (Pool *p = o->pool.load()) {
        out->poolGeneration = p->generation;
        out->poolCount = static_cast<int32_t>(p->slots.size());
        for (const auto &slot : p->slots) out->poolBytes += static_cast<int64_t>(slot->size);
    }
}

extern "C" int32_t mkdl_input_pool_generation(mkdl_input *o) {
    if (o == nullptr) return 0;
    InFlight inFlight(o->pair);
    Pool *p = o->pool.load();
    return p != nullptr ? p->generation : 0;
}

extern "C" int32_t mkdl_input_buffer_count(mkdl_input *o) {
    if (o == nullptr) return 0;
    InFlight inFlight(o->pair);
    Pool *p = o->pool.load();
    return p != nullptr ? static_cast<int32_t>(p->slots.size()) : 0;
}

extern "C" void *mkdl_input_buffer(mkdl_input *o, int32_t index) {
    if (o == nullptr) return nullptr;
    InFlight inFlight(o->pair);
    Pool *p = o->pool.load();
    if (p == nullptr || index < 0 || index >= static_cast<int32_t>(p->slots.size())) return nullptr;
    return p->slots[static_cast<size_t>(index)]->buffer;
}

extern "C" void mkdl_input_buffer_release(mkdl_input *o, int32_t generation, int32_t index) {
    if (o == nullptr) return;
    InFlight inFlight(o->pair);  // before the pool pointer is loaded: a replacement does not erase the pool until this returns
    Pool *p = o->pool.load();
    if (o->pair->gate.pauseAt(2)) return;  // checks only
    if (p != nullptr && p->generation != generation &&
        o->mutation.load(std::memory_order_relaxed) != MKDL_INPUT_MUTATION_RELEASE_CURRENT_GENERATION_ONLY) {
        p = o->publishedPool(generation);  // a picture delivered from a retired pool (card run 2026-11-28)
    }
    if (p == nullptr || p->generation != generation || index < 0 || index >= static_cast<int32_t>(p->slots.size())) return;
    p->slots[static_cast<size_t>(index)]->ownerRelease();
}

// ---- C API: audio queue --------------------------------------------------------------------------------------------------

extern "C" int32_t mkdl_input_audio_peek(mkdl_input *o, mkdl_input_audio_block *out) {
    if (o == nullptr || out == nullptr) return 0;
    const bool exchange = o->mutation.load(std::memory_order_relaxed) == MKDL_INPUT_MUTATION_AUDIO_PEEK_EXCHANGE;
    if (!exchange) {
        // Round 11: a block is already held: return it again. The hold keeps its queue (release takes the hold under the same lock).
        std::lock_guard<std::mutex> lock(o->audioMutex);
        AudioQueue *held = o->audioHeld.load();
        if (held != nullptr) return held->peek(out) ? 1 : 0;
    }
    AudioQueue *q = o->acquireAudio(9);  // the reference is taken before the queue is used; checks: pause point 9 before it
    if (q == nullptr) return 0;
    if (!q->peek(out)) {
        o->dropAudio(q);
        return 0;
    }
    AudioQueue *previous = nullptr;
    {
        std::lock_guard<std::mutex> lock(o->audioMutex);
        previous = o->audioHeld.load();
        if (previous != nullptr && !exchange) {  // another peek took the hold meanwhile: it wins, ours is dropped
            const bool again = previous->peek(out);
            o->dropAudio(q);
            return again ? 1 : 0;
        }
        o->audioHeld.store(q);  // exchange mutation: a second peek replaces the hold (round 10)
        o->audioHeldId.store(q->id());
    }
    if (previous != nullptr) o->dropAudio(previous);
    return 1;
}

extern "C" void mkdl_input_audio_release(mkdl_input *o) {
    if (o == nullptr) return;
    AudioQueue *q = nullptr;
    {
        std::lock_guard<std::mutex> lock(o->audioMutex);
        q = o->audioHeld.exchange(nullptr);
        o->audioHeldId.store(0);
    }
    if (o->pair->gate.pauseAt(8)) return;  // checks only: after the unlock, the queue still referenced; abandoned = the check saw it freed
    if (o->mutation.load(std::memory_order_relaxed) == MKDL_INPUT_MUTATION_AUDIO_FREE_AT_ONCE) {
        q = o->audioCur.load(std::memory_order_acquire);  // before round 9: the current queue, the held one may be freed
    } else if (q == nullptr) {
        q = o->acquireAudio(0);  // no peek before: the current queue
    }
    if (q != nullptr) q->release();
    if (o->mutation.load(std::memory_order_relaxed) != MKDL_INPUT_MUTATION_AUDIO_FREE_AT_ONCE) o->dropAudio(q);
    o->reapAudio();  // the last reference of a retired queue goes here
}

extern "C" int32_t mkdl_input_audio_wait(mkdl_input *o, int32_t timeoutMs) {
    if (o == nullptr) return 0;
    AudioQueue *q = o->acquireAudio(0);  // a reference for the whole sleep
    if (q == nullptr) return 0;
    if (o->pair->gate.pauseAt(10)) {  // checks only: the reference taken, the wait not yet entered; abandoned = the check saw it freed
        o->dropAudio(q);
        return 0;
    }
    const bool got = q->wait(timeoutMs);
    o->dropAudio(q);
    o->reapAudio();
    return got ? 1 : 0;
}

extern "C" int32_t mkdl_input_debug_audio_held_alive(mkdl_input *o) {
    if (o == nullptr || !o->detached) return 0;
    std::lock_guard<std::mutex> lock(o->audioMutex);
    const uint64_t id = o->audioHeldId.load();
    if (id == 0) return 0;
    if (o->audio && o->audio->id() == id) return 1;
    for (const auto &queue : o->audioRetired) if (queue->id() == id) return 1;
    return 0;
}

extern "C" int32_t mkdl_input_debug_audio_destroyed(mkdl_input *o) {
    return o != nullptr && o->detached ? o->audioDestroyed.load() : 0;
}

extern "C" int32_t mkdl_input_debug_audio_queue_count(mkdl_input *o) {
    if (o == nullptr || !o->detached) return 0;
    std::lock_guard<std::mutex> lock(o->audioMutex);
    return static_cast<int32_t>(o->audioRetired.size()) + (o->audio ? 1 : 0);
}

// ---- the audio queue's wake-up, standalone (T40, m2) ---------------------------------------------------------------------

struct mkdl_audio_queue_test {
    AudioQueue queue{2};
    int32_t pushInWindow = 0;
    static void window(void *context) {
        auto *self = static_cast<mkdl_audio_queue_test *>(context);
        if (self->pushInWindow > 0) {
            self->pushInWindow -= 1;
            self->push();
        }
    }
    bool push() {
        static const int32_t zeros[2 * 4] = {0};
        return queue.push(zeros, 4, 0, 0);
    }
};

extern "C" mkdl_audio_queue_test *mkdl_audio_queue_test_create(int32_t legacyNotify) {
    auto *q = new mkdl_audio_queue_test();
    q->queue.legacyNotify = legacyNotify != 0;
    q->queue.windowHook = &mkdl_audio_queue_test::window;
    q->queue.windowHookContext = q;
    return q;
}
extern "C" void mkdl_audio_queue_test_destroy(mkdl_audio_queue_test *q) { delete q; }
extern "C" int32_t mkdl_audio_queue_test_push(mkdl_audio_queue_test *q) { return q != nullptr && q->push() ? 1 : 0; }
extern "C" int32_t mkdl_audio_queue_test_drain(mkdl_audio_queue_test *q) {
    int32_t n = 0;
    mkdl_input_audio_block block;
    while (q->queue.peek(&block)) {
        q->queue.release();
        n += 1;
    }
    return n;
}
extern "C" void mkdl_audio_queue_test_push_in_window(mkdl_audio_queue_test *q, int32_t count) { q->pushInWindow = count; }
extern "C" int32_t mkdl_audio_queue_test_wait(mkdl_audio_queue_test *q, int32_t timeoutMs) { return q->queue.wait(timeoutMs) ? 1 : 0; }

// ---- self-tests and the detached input -------------------------------------------------------------------------------------

extern "C" int32_t mkdl_input_debug_live_com(void) { return gLiveCOM.load(); }

extern "C" void mkdl_input_mark_gone(mkdl_input *o) {
    if (o != nullptr) o->gone.store(true);
}

extern "C" void mkdl_input_debug_set_mode_read_failure(mkdl_input *o, int32_t hresult, int32_t identityReadable) {
    if (o == nullptr || !o->detached) return;
    o->detachedModeReadFailure = hresult;
    o->detachedIdentityReadable = identityReadable != 0;
}

extern "C" void mkdl_input_debug_set_mode(mkdl_input *o, int32_t width, int32_t height, int64_t frameDuration, int64_t timeScale,
                                          uint32_t fieldDominance) {
    if (o == nullptr) return;
    o->detachedWidth = width;
    o->detachedHeight = height;
    o->detachedFrameDuration = frameDuration;
    o->detachedTimeScale = timeScale;
    o->detachedDominance = fieldDominance;
}

extern "C" void mkdl_input_debug_set_hardware_clock(mkdl_input *o, int64_t nowMicroseconds) {
    if (o != nullptr) o->simulatedHardwareNow.store(nowMicroseconds);
}

extern "C" int32_t mkdl_input_debug_simulate_frame(mkdl_input *o, int32_t noSignal, int64_t hardwareTimestampMicroseconds,
                                                   int64_t streamTime, int32_t fill, int32_t audioFrames, int32_t audioFirstSample,
                                                   int64_t audioPacketTime) {
    if (o == nullptr || !o->detached || o->sdkAllocator == nullptr || o->shell == nullptr) return -1;
    // Nothing is delivered before an enable succeeded (as in debug_simulate_driver). MKDL_INPUT_MUTATION_SIM_FRAME_IGNORES_ENABLED: no guard.
    if (!o->videoEnabled && o->mutation.load() != MKDL_INPUT_MUTATION_SIM_FRAME_IGNORES_ENABLED) return -1;
    IDeckLinkVideoBuffer *buffer = nullptr;
    if (o->sdkAllocator->AllocateVideoBuffer(&buffer) != S_OK || buffer == nullptr) return -1;
    void *bytes = nullptr;
    uint64_t size = 0;
    buffer->GetBytes(&bytes);
    buffer->GetSize(&size);
    if (fill >= 0 && bytes != nullptr) std::memset(bytes, fill & 255, static_cast<size_t>(size));
    std::optional<InFlight> guard;  // covers the pool loaded below until the frame is delivered
    if (o->mutation.load(std::memory_order_relaxed) != MKDL_INPUT_MUTATION_POOL_WALKS_UNGUARDED) guard.emplace(o->pair);
    Pool *current = o->pool.load();
    FakeInputFrame &frame = o->fakeFrame;
    if (o->accessGated) {
        o->gatedBuffer.inner = buffer;
        o->gatedBuffer.open = 0;
        frame.buffer = &o->gatedBuffer;
    } else {
        frame.buffer = buffer;
    }
    frame.width = current->width;
    frame.height = current->height;
    frame.rowBytes = current->rowBytes;
    frame.pixelFormat = current->pixelFormat;
    frame.flags = noSignal != 0 ? bmdFrameHasNoInputSource : 0;
    frame.hardwareTimestamp = hardwareTimestampMicroseconds;
    frame.streamTime = streamTime;
    FakeAudioPacket &packet = o->fakePacket;
    if (audioFrames > 0) {
        const AudioQueue *const simulated = o->audioCur.load(std::memory_order_acquire);
        const size_t channels = simulated != nullptr ? static_cast<size_t>(simulated->channels()) : 2;
        const size_t total = static_cast<size_t>(audioFrames) * channels;
        if (packet.samples.size() < total) packet.samples.resize(total);  // a test double: it may allocate, the shell does not
        for (size_t i = 0; i < total; i++) packet.samples[i] = audioFirstSample + static_cast<int32_t>(i / channels);
        packet.frames = audioFrames;
        packet.packetTime = audioPacketTime;
    }
    const int index = current->indexOf(bytes);
    guard.reset();  // the delivery below takes its own guard
    InputShell *shell = o->shell;
    shell->VideoInputFrameArrived(&frame, audioFrames > 0 ? &packet : nullptr);
    buffer->Release();  // the driver lets go of its frame
    return index;
}

extern "C" void mkdl_input_debug_set_access_gated(mkdl_input *o, int32_t gated) {
    if (o != nullptr && o->detached) o->accessGated = gated != 0;
}

extern "C" void mkdl_input_debug_simulate_format_change(mkdl_input *o, uint32_t mode, uint32_t fieldDominance, uint32_t detectedFlags) {
    if (o == nullptr || !o->detached || o->shell == nullptr) return;
    FakeDisplayMode &fake = o->fakeMode;
    fake.mode = mode;
    fake.width = o->detachedWidth;
    fake.height = o->detachedHeight;
    fake.frameDuration = o->detachedFrameDuration;
    fake.timeScale = o->detachedTimeScale;
    fake.dominance = fieldDominance;
    o->shell->VideoInputFormatChanged(bmdVideoInputDisplayModeChanged | bmdVideoInputFieldDominanceChanged, &fake, detectedFlags);
}

extern "C" int32_t mkdl_input_debug_hold_buffer(mkdl_input *o) {
    if (o == nullptr || !o->detached || o->sdkAllocator == nullptr) return -1;
    IDeckLinkVideoBuffer *buffer = nullptr;
    if (o->sdkAllocator->AllocateVideoBuffer(&buffer) != S_OK || buffer == nullptr) return -1;
    o->held.push_back(buffer);
    void *bytes = nullptr;
    buffer->GetBytes(&bytes);
    std::optional<InFlight> guard;
    if (o->mutation.load(std::memory_order_relaxed) != MKDL_INPUT_MUTATION_POOL_WALKS_UNGUARDED) guard.emplace(o->pair);
    Pool *current = o->pool.load();
    return current != nullptr ? current->indexOf(bytes) : -1;
}

extern "C" void mkdl_input_debug_drop_held(mkdl_input *o) {
    if (o == nullptr) return;
    for (IDeckLinkVideoBuffer *buffer : o->held) buffer->Release();
    o->held.clear();
    for (IDeckLinkVideoBuffer *buffer : o->enableQueue) buffer->Release();
    o->enableQueue.clear();
    for (IDeckLinkVideoBuffer *buffer : o->driverQueue) buffer->Release();
    o->driverQueue.clear();
}

extern "C" void mkdl_input_debug_set_enable_allocations(mkdl_input *o, int32_t count) {
    if (o != nullptr && o->detached) o->detachedEnableAllocations = count < 0 ? 0 : count;
}

extern "C" int32_t mkdl_input_debug_simulate_driver(mkdl_input *o, int32_t lookAhead, int32_t frames) {
    if (o == nullptr || !o->detached || !o->videoEnabled || o->sdkAllocator == nullptr || o->shell == nullptr || lookAhead < 1) return -1;
    int32_t failures = 0;
    // The buffers the enable took are the head of the driver's queue (MKDL_INPUT_MUTATION_SIM_DOUBLE_COUNTS_ENABLE_QUEUE: not counted).
    const bool enableCounts = o->mutation.load() != MKDL_INPUT_MUTATION_SIM_DOUBLE_COUNTS_ENABLE_QUEUE;
    auto queued = [&]() { return static_cast<int32_t>(o->driverQueue.size() + (enableCounts ? o->enableQueue.size() : 0)); };
    // The driver keeps `lookAhead` buffers queued: it tops the queue up, and when the allocator refuses it asks again on the next frame.
    auto topUp = [&]() {
        while (queued() < lookAhead) {
            IDeckLinkVideoBuffer *buffer = nullptr;
            if (o->sdkAllocator->AllocateVideoBuffer(&buffer) != S_OK || buffer == nullptr) { failures++; return; }
            o->driverQueue.push_back(buffer);
        }
    };
    topUp();
    for (int32_t i = 0; i < frames; i++) {
        if (queued() == 0) { topUp(); continue; }
        IDeckLinkVideoBuffer *buffer = nullptr;
        if (enableCounts && !o->enableQueue.empty()) {
            buffer = o->enableQueue.front();
            o->enableQueue.erase(o->enableQueue.begin());
        } else {
            buffer = o->driverQueue.front();
            o->driverQueue.erase(o->driverQueue.begin());
        }
        {
            std::optional<InFlight> guard;  // covers the pool loaded here; the delivery below takes its own guard
            if (o->mutation.load(std::memory_order_relaxed) != MKDL_INPUT_MUTATION_POOL_WALKS_UNGUARDED) guard.emplace(o->pair);
            Pool *current = o->pool.load();
            FakeInputFrame &frame = o->fakeFrame;
            frame.buffer = buffer;
            frame.width = current->width;
            frame.height = current->height;
            frame.rowBytes = current->rowBytes;
            frame.pixelFormat = current->pixelFormat;
            frame.flags = 0;
            frame.hardwareTimestamp = 0;
            frame.streamTime = i;
        }
        o->shell->VideoInputFrameArrived(&o->fakeFrame, nullptr);
        if (o->driverRecycles) {
            o->driverQueue.push_back(buffer);  // the card's driver keeps the buffer and fills it again (card run 2026-11-28)
            continue;
        }
        buffer->Release();  // the driver lets go of the delivered frame
        topUp();
    }
    return failures;
}

extern "C" int64_t mkdl_input_debug_checksum(mkdl_input *o, int32_t index, int32_t count) {
    if (o == nullptr) return -1;
    std::optional<InFlight> guard;  // before the pool pointer is loaded: a replacement does not erase the pool until this returns
    if (o->mutation.load(std::memory_order_relaxed) != MKDL_INPUT_MUTATION_POOL_WALKS_UNGUARDED) guard.emplace(o->pair);
    Pool *p = o->pool.load();
    if (o->pair->gate.pauseAt(4)) return -1;  // checks only
    if (p == nullptr || index < 0 || index >= static_cast<int32_t>(p->slots.size())) return -1;
    const PoolSlot *slot = p->slots[static_cast<size_t>(index)].get();
    int64_t sum = 0;
    for (int32_t i = 0; i < count && static_cast<uint64_t>(i) < slot->size; i++) sum += slot->base[i];
    return sum;
}

extern "C" void mkdl_input_debug_set_driver_recycles(mkdl_input *o, int32_t on) {
    if (o != nullptr && o->detached) o->driverRecycles = on != 0;
}

extern "C" int32_t mkdl_input_debug_lookup_consistent(mkdl_input *o) {
    if (o == nullptr) return 0;
    std::lock_guard<std::mutex> lock(o->poolMutex);
    for (auto &entry : o->lookup) {
        const Pool *p = entry.load();
        if (p == nullptr) continue;
        bool owned = false;
        for (auto &q : o->pools) owned |= q.get() == p;
        if (!owned) return 0;
    }
    return 1;
}

extern "C" int64_t mkdl_input_debug_retired_deliveries(mkdl_input *o) {
    return o != nullptr ? o->retiredDeliveries.load() : 0;
}

extern "C" int32_t mkdl_input_debug_pool_count(mkdl_input *o) {
    if (o == nullptr || !o->detached) return 0;
    std::lock_guard<std::mutex> lock(o->poolMutex);
    return static_cast<int32_t>(o->pools.size());
}

extern "C" int32_t mkdl_input_debug_release_step(mkdl_input *o, int32_t side, int32_t generation, int32_t index, int32_t phase) {
    if (o == nullptr || !o->detached || side < 0 || side > 2 || phase < 0 || phase > 2) return -1;
    // MKDL_INPUT_MUTATION_RELEASE_STEP_USES_CURRENT_POOL: the old decision, from the CURRENT pool's flag and before the lock.
    const bool decideOnCurrent = o->mutation.load(std::memory_order_relaxed) == MKDL_INPUT_MUTATION_RELEASE_STEP_USES_CURRENT_POOL;
    if (decideOnCurrent && side < 2 && phase > 0) {
        Pool *now = o->pool.load();
        if (now == nullptr || !now->legacy) return 0;
    }
    std::lock_guard<std::mutex> lock(o->poolMutex);
    PoolSlot *slot = nullptr;
    bool legacy = false;
    for (auto &p : o->pools) {
        if (p->generation != generation) continue;
        legacy = p->legacy;
        if (index >= 0 && index < static_cast<int32_t>(p->slots.size())) slot = p->slots[static_cast<size_t>(index)].get();
    }
    if (slot == nullptr && std::find(o->legacyGenerations.begin(), o->legacyGenerations.end(), generation) != o->legacyGenerations.end()) legacy = true;
    // The current handshake: the update is the whole release; there is no second or third half to interleave. Decided on the pool of
    // the REQUESTED generation (resolved under the lock), not on the current one.
    if (!decideOnCurrent && side < 2 && phase > 0 && !legacy) return 0;
    if (slot == nullptr) return -2;  // the pool is erased: the two-flag handshake would write to freed memory
    if (side == 2) { slot->ownerTake(); return 0; }
    if (side == 0) {
        if (!slot->legacy) { slot->ownerRelease(); return 0; }
        if (phase == 0) slot->owner.store(false);
        else if (phase == 1) slot->stepOwnerDecided = slot->refs.load() == 0;
        else if (slot->stepOwnerDecided) slot->claimed.store(false);
        return 0;
    }
    if (phase == 0) {
        IDeckLinkVideoBuffer *buffer = static_cast<IDeckLinkVideoBuffer *>(slot);
        auto it = std::find(o->held.begin(), o->held.end(), buffer);
        if (it == o->held.end()) return -1;
        o->held.erase(it);
        if (slot->legacy) slot->refs.fetch_sub(1); else slot->Release();
    } else if (phase == 1) {
        slot->stepDriverDecided = !slot->owner.load();
    } else if (slot->stepDriverDecided) {
        slot->claimed.store(false);
    }
    return 0;
}

// ---- pool lifetime checks ------------------------------------------------------------------------------------------------

extern "C" mkdl_pause_gate *mkdl_input_debug_pause_gate(mkdl_input *o) {
    return o != nullptr && o->detached ? &o->pair->gate : nullptr;
}

extern "C" void mkdl_pause_gate_arm(mkdl_pause_gate *gate, int32_t point) {
    if (gate == nullptr) return;
    std::lock_guard<std::mutex> lock(gate->m);
    gate->entered = 0;
    gate->released = false;
    gate->abandon = false;
    gate->point.store(point);
}

extern "C" int32_t mkdl_pause_gate_wait_entered(mkdl_pause_gate *gate, int32_t timeoutMs) {
    if (gate == nullptr) return 0;
    std::unique_lock<std::mutex> lock(gate->m);
    return gate->cv.wait_for(lock, std::chrono::milliseconds(timeoutMs < 0 ? 0 : timeoutMs), [gate] { return gate->entered > 0; }) ? 1 : 0;
}

extern "C" void mkdl_pause_gate_release(mkdl_pause_gate *gate, int32_t abandon) {
    if (gate == nullptr) return;
    std::lock_guard<std::mutex> lock(gate->m);
    gate->abandon = abandon != 0;
    gate->released = true;
    gate->cv.notify_all();
}

extern "C" int64_t mkdl_input_debug_pools_destroyed(void) { return gPoolsDestroyed.load(); }
extern "C" int64_t mkdl_input_debug_inputs_destroyed(void) { return gInputsDestroyed.load(); }
extern "C" int64_t mkdl_input_debug_close_waits(void) { return gCloseWaits.load(); }
extern "C" int64_t mkdl_input_debug_close_refused(void) { return gCloseRefused.load(); }
extern "C" int64_t mkdl_input_debug_close_self_waits(void) { return gCloseSelfWaits.load(); }
extern "C" int64_t mkdl_input_debug_callback_slots_full(void) { return gCallbackSlotsFull.load(); }
extern "C" void mkdl_input_debug_set_close_wait_bound(mkdl_input *o, int64_t spins) {
    if (o != nullptr && o->detached) o->closeWaitBound.store(spins < 0 ? 0 : spins);
}

extern "C" int64_t mkdl_input_debug_slot(mkdl_input *o, int32_t generation, int32_t index, int32_t op, int64_t count) {
    if (o == nullptr || !o->detached || op < 0 || op > 5 || count < 0) return -1;
    std::lock_guard<std::mutex> lock(o->poolMutex);
    Pool *found = nullptr;
    for (auto &p : o->pools) if (p->generation == generation) found = p.get();
    if (found == nullptr) return -2;
    if (index < 0 || index >= static_cast<int32_t>(found->slots.size())) return -1;
    PoolSlot *slot = found->slots[static_cast<size_t>(index)].get();
    switch (op) {
        case 0: for (int64_t i = 0; i < count; i++) slot->AddRef(); return 0;
        case 1: return slot->driverRefs();
        case 2: return slot->ownerHolds() ? 1 : 0;
        case 3: {
            const bool pastZero = o->mutation.load(std::memory_order_relaxed) == MKDL_INPUT_MUTATION_SLOT_RELEASE_PAST_ZERO;
            for (int64_t i = 0; i < count; i++) {
                if (!pastZero && slot->driverRefs() <= 0) break;  // stops at zero references
                slot->Release();
            }
            return 0;
        }
        case 4: return found->driverIdle() ? 1 : 0;
        default: return slot->isClaimed() ? 1 : 0;
    }
}
