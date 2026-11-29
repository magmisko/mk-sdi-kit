// C API over one DeckLink output device (T12, docs/briefs/T12-decklink-output-bridge.md). Header: include/decklink_output.h.
//
// WHAT LIVES HERE: opening a device by PersistentID, the held IDeckLinkConfiguration, EnableVideoOutput / audio, the frame pool
// (IOSurface-backed CVPixelBuffers wrapped once each), scheduling with audio silence, playback control, the completion /
// device-removed / profile callbacks, and device discovery. It makes no decision: the output state machine is
// OutputController (Swift), which drives this through RealDeckLinkDevice.
//
// RULES THAT BIND THIS FILE
//  - a device is chosen by PersistentID only; the pool has preroll + 2 buffers and a buffer is free again only after its
//    completion callback (the card reads ahead: SPEC section 2.1); no free buffer is an error, never a reused one;
//  - COM lifetimes are balanced: every pointer a call hands back is adopted at once by Com<T> (counted in gLiveCOM);
//  - callbacks arrive on DeckLink's own threads. They go to the caller only through the C function pointers of
//    mkdl_callbacks / mkdl_discovery_callbacks. The shells that DeckLink calls are never destroyed (the SDK may deliver a
//    late flush completion after the callback was cleared); they are detached (target = null) and re-used, so nothing leaks
//    beyond the number of outputs that were ever open at once;
//  - nothing is written to the Desktop Video preferences except mkdl_config_write.

#include "decklink_output.h"

#include "DeckLinkAPI.h"
#include "DeckLinkAPIConfiguration.h"
#include "device_snapshot.h"
#include "device_snapshot_internal.hpp"

#include <CoreFoundation/CoreFoundation.h>
#include <CoreVideo/CoreVideo.h>
#include <os/log.h>

#include <algorithm>
#include <atomic>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <map>
#include <memory>
#include <mutex>
#include <new>
#include <thread>
#include <vector>

namespace {

std::atomic<int> gLiveCOM{0};          // adopted and not yet released
std::atomic<bool> gNoRuntime{false};   // self-test switch: pretend the runtime is missing

template <class T>
class Com {
public:
    Com() = default;
    explicit Com(T *adopted) : p_(adopted) { if (p_) gLiveCOM++; }  // takes over the +1 reference a call handed back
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

// The PersistentID with its success kept apart from its value: a successful read of 0 is a read, a failed one is not.
bool readPersistentID(IDeckLink *device, int64_t *id) {
    *id = 0;
    Com<IDeckLinkProfileAttributes> attributes;
    if (!queryInterface(device, IID_IDeckLinkProfileAttributes, attributes)) return false;
    int64_t value = 0;
    if (attributes->GetInt(BMDDeckLinkPersistentID, &value) != S_OK) return false;
    *id = value;
    return true;
}

// ---- the pool's bookkeeping ---------------------------------------------------------------------------------------------

// Which slots may be drawn into. free -> acquired (the caller owns it) -> scheduled (the card owns it) -> free again only
// when the completion arrives. `wrongFreeOnSchedule` is the NEGATIVE CONTROL of the check suite and nothing else.
class PoolState {
public:
    enum State : int { Free = 0, Acquired = 1, Scheduled = 2 };

    PoolState(int count, bool wrongFreeOnSchedule)
        : state_(static_cast<size_t>(count), Free), tags_(static_cast<size_t>(count), 0), wrongFree_(wrongFreeOnSchedule) {}

    int count() const { return static_cast<int>(state_.size()); }

    int acquire() {
        std::lock_guard<std::mutex> lock(m_);
        for (size_t i = 0; i < state_.size(); i++) {
            if (state_[i] == Free) { state_[i] = Acquired; return static_cast<int>(i); }
        }
        return -1;
    }
    int get(int index) {
        std::lock_guard<std::mutex> lock(m_);
        return valid(index) ? state_[static_cast<size_t>(index)] : -1;
    }
    void scheduled(int index, int64_t tag) {
        std::lock_guard<std::mutex> lock(m_);
        if (!valid(index)) return;
        tags_[static_cast<size_t>(index)] = tag;
        state_[static_cast<size_t>(index)] = wrongFree_ ? Free : Scheduled;
    }
    // The completion feed. Returns the tag, or -1 when the slot was not scheduled.
    int64_t complete(int index) {
        std::lock_guard<std::mutex> lock(m_);
        if (!valid(index) || state_[static_cast<size_t>(index)] != Scheduled) return -1;
        state_[static_cast<size_t>(index)] = Free;
        return tags_[static_cast<size_t>(index)];
    }
    void abandon(int index) {
        std::lock_guard<std::mutex> lock(m_);
        if (valid(index) && state_[static_cast<size_t>(index)] == Acquired) state_[static_cast<size_t>(index)] = Free;
    }
    // Kit step 1: takes THIS free slot again (the app re-schedules a frame whose bytes did not change). False when it is not free.
    bool reserve(int index) {
        std::lock_guard<std::mutex> lock(m_);
        if (!valid(index) || state_[static_cast<size_t>(index)] != Free) return false;
        state_[static_cast<size_t>(index)] = Acquired;
        return true;
    }
    // ScheduleVideoFrame refused the frame: the card never saw it.
    void unschedule(int index) {
        std::lock_guard<std::mutex> lock(m_);
        if (valid(index) && state_[static_cast<size_t>(index)] == Scheduled) state_[static_cast<size_t>(index)] = Free;
    }

private:
    bool valid(int index) const { return index >= 0 && index < static_cast<int>(state_.size()); }
    std::mutex m_;
    std::vector<int> state_;
    std::vector<int64_t> tags_;
    bool wrongFree_;
};

}  // namespace

// T33: the audio span of a frame, and whether a block offered with it is exactly that span.
static void audioSpan(int64_t displayTime, int64_t duration, int64_t timeScale, int64_t *from, int32_t *count) {
    if (timeScale <= 0 || duration <= 0) {
        *from = 0;
        *count = 0;
        return;
    }
    *from = displayTime * 48000 / timeScale;
    *count = static_cast<int32_t>((displayTime + duration) * 48000 / timeScale - *from);
}

static bool audioBlockUsable(bool hasBlock, int64_t blockFrom, int32_t blockFrames, int64_t from, int32_t count, bool trustsAnyBlock) {
    if (!hasBlock) return false;
    if (trustsAnyBlock) return true;
    return blockFrom == from && blockFrames == count && count > 0;
}

// What mkdl_output_schedule answers, and whether the audio failure counter goes up. The frame is on the card as soon as
// ScheduleVideoFrame succeeded, so an audio failure must not turn it into a failed frame: it is counted instead.
// `wrongReturnsAudio` is the NEGATIVE CONTROL (the old behaviour) and is reachable from the self-test only.
static int32_t scheduleOutcome(int32_t videoHR, int32_t audioHR, bool wrongReturnsAudio, int32_t *audioFailureIncrement) {
    *audioFailureIncrement = 0;
    if (videoHR != 0) return videoHR;
    if (audioHR != 0) *audioFailureIncrement = 1;
    return wrongReturnsAudio ? audioHR : 0;
}

struct mkdl_pool_state {
    explicit mkdl_pool_state(int count, bool wrong) : pool(count, wrong) {}
    PoolState pool;
};

// ---- the output ----------------------------------------------------------------------------------------------------------

struct mkdl_output;
using Output = mkdl_output;

namespace {

// Shells: the objects DeckLink calls. Process-lifetime and re-used (see the top of the file). `target` is read and written
// only under `m`; a close() that detaches therefore waits for a call in flight.
struct CompletionShell : IDeckLinkVideoOutputCallback {
    std::recursive_mutex m;
    Output *target = nullptr;
    bool inUse = false;
    HRESULT ScheduledFrameCompleted(IDeckLinkVideoFrame *frame, BMDOutputFrameCompletionResult result) override;
    HRESULT ScheduledPlaybackHasStopped() override { return S_OK; }
    HRESULT QueryInterface(REFIID iid, LPVOID *ppv) override {
        if (sameIID(iid, CFUUIDGetUUIDBytes(IUnknownUUID)) || sameIID(iid, IID_IDeckLinkVideoOutputCallback)) {
            *ppv = static_cast<IDeckLinkVideoOutputCallback *>(this);
            return S_OK;
        }
        *ppv = nullptr;
        return E_NOINTERFACE;
    }
    ULONG AddRef() override { return 1; }
    ULONG Release() override { return 1; }
};

struct ProfileShell : IDeckLinkProfileCallback {
    std::recursive_mutex m;
    Output *target = nullptr;
    bool inUse = false;
    HRESULT ProfileChanging(IDeckLinkProfile *profileToBeActivated, bool streamsWillBeForcedToStop) override;
    HRESULT ProfileActivated(IDeckLinkProfile *activatedProfile) override;
    HRESULT QueryInterface(REFIID iid, LPVOID *ppv) override {
        if (sameIID(iid, CFUUIDGetUUIDBytes(IUnknownUUID)) || sameIID(iid, IID_IDeckLinkProfileCallback)) {
            *ppv = static_cast<IDeckLinkProfileCallback *>(this);
            return S_OK;
        }
        *ppv = nullptr;
        return E_NOINTERFACE;
    }
    ULONG AddRef() override { return 1; }
    ULONG Release() override { return 1; }
};

std::mutex gShellMutex;
std::vector<CompletionShell *> gCompletionShells;
std::vector<ProfileShell *> gProfileShells;

template <class Shell>
Shell *takeShell(std::vector<Shell *> &all, Output *target) {
    std::lock_guard<std::mutex> lock(gShellMutex);
    Shell *shell = nullptr;
    for (Shell *candidate : all) {
        if (!candidate->inUse) { shell = candidate; break; }
    }
    if (shell == nullptr) {
        shell = new Shell;  // process-lifetime on purpose
        all.push_back(shell);
    }
    std::lock_guard<std::recursive_mutex> inner(shell->m);
    shell->inUse = true;
    shell->target = target;
    return shell;
}

template <class Shell>
void giveBackShell(Shell *shell) {
    if (shell == nullptr) return;
    std::lock_guard<std::mutex> lock(gShellMutex);
    std::lock_guard<std::recursive_mutex> inner(shell->m);  // waits for a call in flight
    shell->target = nullptr;
    shell->inUse = false;
}

}  // namespace

namespace {

// The keyer's two steps, on any IDeckLinkKeyer (the card's, or the self-test's fake). `enabled` is the bridge's own flag: "the card
// may be keying", which disable / release / close read to decide whether to switch it off again.
std::atomic<bool> gKeyerForgetsFailedRollback{false};  // NEGATIVE CONTROL: the flag drops even when the rollback Disable fails

HRESULT keyerEnableSteps(IDeckLinkKeyer *keyer, bool &enabled, bool external, uint8_t level) {
    HRESULT hr = keyer->Enable(external);
    if (hr != S_OK) return hr;
    enabled = true;
    hr = keyer->SetLevel(level);
    if (hr != S_OK) {
        // The rollback. When it is refused too, the card may still be keying: the flag stays on, so a later disable, release or
        // close really calls the card (the old code dropped the flag whatever the card answered).
        if (keyer->Disable() == S_OK || gKeyerForgetsFailedRollback.load()) enabled = false;
        return hr;
    }
    return S_OK;
}

HRESULT keyerDisableSteps(IDeckLinkKeyer *keyer, bool &enabled) {
    if (!enabled) return S_OK;
    keyer->SetLevel(0);
    HRESULT hr = keyer->Disable();
    // A refused Disable leaves the keyer marked on (v0.2.0), so disable/release/close try again before DisableVideoOutput.
    if (hr == S_OK) enabled = false;
    return hr;
}

}  // namespace

struct mkdl_output {
    int64_t persistentID = 0;
    Com<IDeckLink> device;
    Com<IDeckLinkOutput> output;
    Com<IDeckLinkConfiguration> config;  // held until mkdl_config_release
    Com<IDeckLinkProfileManager> profileManager;
    std::atomic<bool> gone{false};
    std::atomic<int32_t> audioFailures{0};
    std::atomic<int32_t> lastAudioHR{0};
    std::atomic<int32_t> audioWrongSpanBlocks{0};
    mkdl_callbacks callbacks{};
    CompletionShell *completionShell = nullptr;
    ProfileShell *profileShell = nullptr;

    bool videoEnabled = false;
    bool audioEnabled = false;
    Com<IDeckLinkKeyer> keyer;  // queried on the first keyer call
    bool keyerEnabled = false;
    bool audioPrerolling = false;
    uint32_t pixelFormat = 0;
    int32_t width = 0, height = 0, audioChannels = 2;
    int64_t frameDuration = 0, timeScale = 0;
    std::vector<int32_t> silence;

    // The pool: slots, frames and buffers are fixed after creation; poolMutex guards replacing and dropping them.
    std::mutex poolMutex;
    std::unique_ptr<PoolState> pool;
    std::vector<Com<IDeckLinkMutableVideoFrame>> frames;
    std::vector<CVPixelBufferRef> buffers;

    void dropPool() {
        std::lock_guard<std::mutex> lock(poolMutex);
        frames.clear();
        for (CVPixelBufferRef buffer : buffers) CFRelease(buffer);
        buffers.clear();
        pool.reset();
    }

    // Called by the completion shell, on a driver thread.
    void onCompleted(IDeckLinkVideoFrame *frame, BMDOutputFrameCompletionResult result) {
        int index = -1;
        int64_t tag = -1;
        {
            std::lock_guard<std::mutex> lock(poolMutex);
            if (!pool) return;
            for (size_t i = 0; i < frames.size(); i++) {
                if (static_cast<IDeckLinkVideoFrame *>(frames[i].get()) == frame) { index = static_cast<int>(i); break; }
            }
            if (index < 0) return;
            tag = pool->complete(index);  // free again BEFORE the owner hears about it
        }
        if (tag < 0) return;
        if (callbacks.completion != nullptr) callbacks.completion(callbacks.context, index, tag, static_cast<int32_t>(result));
    }

    void onRemoved() {
        gone = true;
        if (callbacks.deviceRemoved != nullptr) callbacks.deviceRemoved(callbacks.context);
    }

    void disableInternal() {
        if (output) output->SetScheduledFrameCompletionCallback(nullptr);
        if (audioEnabled && output) output->DisableAudioOutput();
        if (keyerEnabled && keyer) keyerDisableSteps(keyer.get(), keyerEnabled);  // the keyer goes off before the output it keys (LiveSub's bridge order)
        keyerEnabled = false;
        if (videoEnabled && output) output->DisableVideoOutput();
        audioEnabled = false;
        audioPrerolling = false;
        videoEnabled = false;
        giveBackShell(completionShell);  // waits for a completion in flight
        completionShell = nullptr;
        dropPool();
    }
};

namespace {

HRESULT CompletionShell::ScheduledFrameCompleted(IDeckLinkVideoFrame *frame, BMDOutputFrameCompletionResult result) {
    std::lock_guard<std::recursive_mutex> lock(m);
    if (target != nullptr) target->onCompleted(frame, result);
    return S_OK;
}

// One-device snapshot of the output's device, for the profile callback. Caller frees.
// T38: the profile callback describes a device the daemon itself has open, so its snapshot is output-only WITHOUT the busy skip.
char *snapshotOf(Output *o) { return DLKEngineDeviceSnapshotJSONForOwnedOutput(o->device.get()); }

HRESULT ProfileShell::ProfileChanging(IDeckLinkProfile *, bool forced) {
    std::lock_guard<std::recursive_mutex> lock(m);
    if (target != nullptr && target->callbacks.profileChanging != nullptr) {
        target->callbacks.profileChanging(target->callbacks.context, forced ? 1 : 0);
    }
    return S_OK;
}

HRESULT ProfileShell::ProfileActivated(IDeckLinkProfile *) {
    std::lock_guard<std::recursive_mutex> lock(m);
    if (target != nullptr && target->callbacks.profileActivated != nullptr) {
        char *json = snapshotOf(target);
        target->callbacks.profileActivated(target->callbacks.context, json);
        free(json);
    }
    return S_OK;
}

// ---- device notifications (hot-plug) ------------------------------------------------------------------------------------

// The discovery is installed once, at first use (an output with a removal callback, or a host), and kept until the process ends
// (v0.2.0). Before, it was installed and uninstalled as outputs opened and closed, also inside a stall's re-open. MK Studio's lesson
// (its device_enum.cpp): DeckLink notification machinery set up and torn down again and again next to a live output raced libdispatch
// into _dispatch_bug_kevent_vanished (SIGSEGV); it holds one discovery for the process. An installed discovery costs nothing at rest:
// it calls only on a hot-plug.
// Self-test switches (mkdl_debug_hub_*): a fake discovery that counts installs instead of calling the SDK, and the NEGATIVE CONTROLS
// of the old behaviour.
std::atomic<int32_t> gHubInstalls{0};
std::atomic<bool> gHubFake{false};
std::atomic<bool> gHubUninstallWhenIdle{false};
std::atomic<bool> gHubNoReplay{false};
std::atomic<bool> gHubKeepInstalledOnFailure{false};  // NEGATIVE CONTROL: a failed install stays marked as installed
std::atomic<bool> gHubReplayNoRecheck{false};  // NEGATIVE CONTROL: the replay keeps calling the callbacks it copied at its start
std::atomic<bool> gHubFailNextInstall{false};  // self-test: the fake InstallDeviceNotifications answers E_FAIL once
std::atomic<int32_t> gHubFakeHookMutation{0};  // NEGATIVE CONTROLS (bit 1: the removal walks the stand-in output; bit 2: the fake hooks run outside fake mode)
std::atomic<int32_t> gHubOutputsWalked{0};     // self-test: subscribers a removal looked at
std::atomic<int32_t> gHubStandInReads{0};      // self-test: times a removal read the stand-in output as an Output

Output *hubStandIn();
// The hook mutation bits: 1 count a removal's read of the stand-in, 2 the fake hooks run outside fake mode (never while a live
// discovery is installed), 4 the replay records a device before it checks that the host still listens, 8 a removal forgets an
// entry by address only, 16 the fake hooks check the mode before taking the hub's lock, 32 bit 2 also lifts the guard while a live
// discovery is installed. Round 10: 64 the live stand-in is no longer guarded like a real discovery (the old rule: the hooks look
// only at the simulated flag), 128 `known` is keyed by the raw IDeckLink address (not the COM identity), 256 a failed read
// replaces a successful announcement of the same card, 512 a fresh arrival leaves older entries of the same ID in place.
// Round 11: 1024 the hub holds no reference on the object it keys a device by (the round-10 behaviour), 2048 it never releases one
// it holds (NEGATIVE CONTROL of the cleanup). 64 is unused: there is no stand-in for a real discovery any more.
// Round 12: 16384 the hub keeps a record for an unread announcement (see `remember`), 32768 a displaced object is released
// under the hub's lock (see HubLock).
// Round 13 (review 12, findings 3 and 4; 512 is retired): 65536 an announcement of an ID erases the other records of it (round 12),
// 131072 a record of a read 0 owns no object (round 12), 262144 no cap on the records (kHubMaxRecords).
// Round 14 (MK's decision): the hub keeps NO record of what it announced, so these bits are retired no-ops (still accepted): 8, 256,
// 1024, 2048, 16384, 32768, 65536, 131072, 262144, 64 (replay record), and 4/16/32 as far as they acted in a removal (4 still lifts
// the replay's host re-check, 32 still acts in readArrivalID). 128 still keys the identity a removal matches outputs by.
int32_t hubMutation() { return gHubFakeHookMutation.load(); }

// Round 11 (review 10, finding 8): every debug hook that can alter the hub asks the ONE process latch first (decided by a compare-and-
// swap, see DLKHubLatch): check mode lets it act, real mode makes it a no-op. A real discovery is installed only if the latch is not in
// check mode, so no hook can act on a real discovery, whatever the order of threads or calls.
bool debugHookAllowed() { return DLKEngineProcessLatch().enterCheck(); }
// A REAL discovery may be installed only while the process latch is not in check mode (it then becomes real). Mutation 8192 (NEGATIVE
// CONTROL, read by the gate probe only): the install does not consult the latch. gHubNoSDKDiscovery (set by the test marker
// mkdl_debug_latch_mark_process_real, which only restricts): the install never calls the SDK, so a check that proves hooks are no-ops
// in a real process cannot create a real discovery even if one of them regressed.
std::atomic<bool> gHubNoSDKDiscovery{false};
bool hubRealInstallAllowed() {
    if ((hubMutation() & 8192) != 0) return true;
    return DLKEngineProcessLatch().enterReal();
}

// Round 12 (review 11, "Hub lock order"): the hub's recursive mutex is taken through HubLock, which counts this thread's nesting
// depth. DLKEngineHubLockHeldByThisThread tells a check (and the counted fake's Release) whether the calling thread holds it.
thread_local int tHubLockDepth = 0;
struct HubLock {
    enum Mode { Acquire, Deferred, Try };
    std::recursive_mutex &mutex;
    bool owns = false;
    explicit HubLock(std::recursive_mutex &m, Mode mode = Acquire) : mutex(m) {
        if (mode == Acquire) lock();
        else if (mode == Try && mutex.try_lock()) { owns = true; tHubLockDepth++; }
    }
    HubLock(const HubLock &) = delete;
    HubLock &operator=(const HubLock &) = delete;
    void lock() { mutex.lock(); owns = true; tHubLockDepth++; }
    bool owns_lock() const { return owns; }
    ~HubLock() {
        if (!owns) return;
        tHubLockDepth--;
        mutex.unlock();
    }
};
bool hubLockHeldByThisThread() { return tHubLockDepth > 0; }

void (*volatile gHubFakeOpPause)(void) = nullptr;  // self-test: called inside a fake hook right after its mode check

class Hub : public IDeckLinkDeviceNotificationCallback {
public:
    std::vector<int64_t> fakeAttached;  // self-test only: the devices the fake discovery reports
    std::recursive_mutex m;  // held while a callback runs; unsubscribe therefore waits for it
    std::vector<Output *> outputs;
    mkdl_discovery_callbacks host{};
    bool hostSet = false;
    bool installed = false;
    Com<IDeckLinkDiscovery> discovery;
    // What the host was told about a device: its ID and whether some read gave it (false: the reads failed, `id` is 0).
    struct Announced {
        int64_t id = 0;
        bool known = false;
    };
    bool fakeDevicePresent = false;  // self-test only: the fake arrival device is attached (replayed to a late host)
    bool simulated = false;   // self-test only: simulate_live(1) marked the hub as live

    void subscribe(Output *o) {
        {
            HubLock lock(m);
            if (std::find(outputs.begin(), outputs.end(), o) != outputs.end()) return;
            outputs.push_back(o);
        }
        install();
    }
    void unsubscribe(Output *o) {
        {
            HubLock lock(m);
            outputs.erase(std::remove(outputs.begin(), outputs.end(), o), outputs.end());
        }
        uninstallIfIdle();
    }
    // False: the host was refused (round 11: check mode never installs a real discovery); no host is kept then.
    bool setHost(const mkdl_discovery_callbacks *callbacks) {
        bool alreadyInstalled = false;
        {
            HubLock lock(m);
            if (callbacks != nullptr) { host = *callbacks; hostSet = true; } else { host = mkdl_discovery_callbacks{}; hostSet = false; }
            alreadyInstalled = installed;
        }
        if (callbacks == nullptr) { uninstallIfIdle(); return true; }
        if (alreadyInstalled && !gHubNoReplay.load()) { replayArrivals(); return true; }
        if (install()) return true;
        HubLock lock(m);
        host = mkdl_discovery_callbacks{};
        hostSet = false;
        return false;
    }

    HRESULT DeckLinkDeviceArrived(IDeckLink *device) override {
        HubLock lock(m);
        // v0.2.0 (K5, K11): ONE identity per arrival. With a host the snapshot is read anyway: its ID when readable, else the
        // callback's; the same ID goes to the host and into the JSON. Round 14: nothing is stored. Without a host nothing is read.
        if (hostSet && host.arrived != nullptr) {
            char *json = nullptr;
            const Announced announced = announce(device, gHubFake.load(), &json);
            host.arrived(host.context, announced.id, json);
            free(json);
        }
        return S_OK;
    }
    HRESULT DeckLinkDeviceRemoved(IDeckLink *device) override {
        HubLock lock(m);
        int64_t ownID = 0;
        const bool ownRead = readPersistentID(device, &ownID);
        // Round 14: a removal reports its own read (0 included), else 0. The hub remembers no earlier announcement.
        const int64_t pid = ownRead ? ownID : 0;
        void *const key = identityOf(device);
        const std::vector<Output *> copy = outputs;
        for (Output *o : copy) {
            gHubOutputsWalked.fetch_add(1);
            if (o == hubStandIn()) {
                // The stand-in that mkdl_debug_hub_hold_output subscribes is a constructed, inert Output (no device, ID 0): it is
                // skipped. NEGATIVE CONTROL (bit 1): walk it like a real one and count the read that really happened.
                if ((gHubFakeHookMutation.load() & 1) == 0) continue;
                const IDeckLink *held = o->device.get();
                const int64_t heldID = o->persistentID;
                if (held == nullptr && heldID == 0) gHubStandInReads.fetch_add(1);
                continue;
            }
            // The notification may hand over another interface object of the card the output holds: compare COM identities.
            if (identityOf(o->device.get()) == key || (pid != 0 && o->persistentID == pid)) o->onRemoved();
        }
        if (hostSet && host.removed != nullptr) host.removed(host.context, pid);
        return S_OK;
    }
    HRESULT QueryInterface(REFIID iid, LPVOID *ppv) override {
        if (sameIID(iid, CFUUIDGetUUIDBytes(IUnknownUUID)) || sameIID(iid, IID_IDeckLinkDeviceNotificationCallback)) {
            *ppv = static_cast<IDeckLinkDeviceNotificationCallback *>(this);
            return S_OK;
        }
        *ppv = nullptr;
        return E_NOINTERFACE;
    }
    ULONG AddRef() override { return 1; }
    ULONG Release() override { return 1; }

    // Self-test: the fake discovery reports one more attached device (to the host, as a real arrival would).
    void fakeAttach(int64_t persistentID) {
        HubLock lock(m);
        if (!debugHookAllowed()) return;  // round 11: a no-op once the process is real
        fakeAttached.push_back(persistentID);
        if (installed && hostSet && host.arrived != nullptr) host.arrived(host.context, persistentID, nullptr);
    }
    // Round 14: the hub retains no device object; kept for the debug API (always 0).
    int32_t knownCount() { return 0; }
    // Self-test counters (round 10): 3 subscribers, 4 installed, 5 fake devices attached, 6 fake mode, 7 the old-behaviour switches
    // (bit 0 uninstall-when-idle, 1 no replay, 2 keep installed on failure, 3 no recheck, 4 fail next install), 8 the hook mutation mask,
    // 9 the runtime switch.
    int32_t selfTestCount(int32_t which) {
        HubLock lock(m);
        switch (which) {
            case 3: return static_cast<int32_t>(outputs.size());
            case 4: return installed ? 1 : 0;
            case 5: return static_cast<int32_t>(fakeAttached.size());
            case 6: return gHubFake.load() ? 1 : 0;
            case 7: return (gHubUninstallWhenIdle.load() ? 1 : 0) | (gHubNoReplay.load() ? 2 : 0) | (gHubKeepInstalledOnFailure.load() ? 4 : 0) |
                           (gHubReplayNoRecheck.load() ? 8 : 0) | (gHubFailNextInstall.load() ? 16 : 0);
            case 8: return gHubFakeHookMutation.load();
            case 10: return 0;  // round 14: no record
            default: return gNoRuntime.load() ? 1 : 0;
        }
    }
    // Self-test: back to an empty hub. Refused while a real discovery is installed.
    bool resetForSelfTest(bool fake) {
        HubLock lock(m);
        if (!debugHookAllowed()) return false;
        if (installed && !gHubFake.load()) return false;
        gHubFake = fake;
        installed = false;
        simulated = false;
        DLKEngineFakeArrivalDeviceSameCardAsIterator(-1);
        outputs.clear();
        host = mkdl_discovery_callbacks{};
        hostSet = false;
        fakeAttached.clear();
        fakeDevicePresent = false;
        gHubInstalls = 0;
        gHubOutputsWalked = 0;
        gHubStandInReads = 0;
        gHubFakeHookMutation = 0;
        return true;
    }

private:
    // The COM identity (the pointer QueryInterface(IUnknown) answers) of a device: a removal matches outputs by it, so a notification
    // through another interface object of the card still finds the output. No reference is kept. NEGATIVE CONTROL (hook mutation bit
    // 128): the raw address. Where two objects of one card do not share an identity, the removal's own PersistentID read still matches.
    static void *identityOf(IDeckLink *device) {
        if (device == nullptr) return nullptr;
        if ((hubMutation() & 128) != 0) return device;
        void *unknown = nullptr;
        if (device->QueryInterface(CFUUIDGetUUIDBytes(IUnknownUUID), &unknown) != S_OK || unknown == nullptr) return device;
        static_cast<IUnknown *>(unknown)->Release();
        return unknown;
    }

    // The arrival callback's own PersistentID read. Mutation 32 (NEGATIVE CONTROL) takes a successful read of 0 for a failed one.
    static bool readArrivalID(IDeckLink *device, int64_t *id) {
        bool read = readPersistentID(device, id);
        if (read && *id == 0 && (DLKEngineSnapshotMutation() & 32) != 0) read = false;
        return read;
    }

    // The identity of one arrival for the host and its one-device snapshot (the lock is held). T38: busy devices are not queried
    // further. *json is the document (caller frees) or NULL.
    static Announced announce(IDeckLink *device, bool fakeRuntime, char **json) {
        int64_t callbackID = 0;
        const bool callbackRead = readArrivalID(device, &callbackID);
        Announced announced{callbackID, callbackRead};
        int64_t id = 0;
        bool idKnown = false;
        *json = DLKEngineDeviceSnapshotJSONForArrival(device, callbackID, callbackRead, fakeRuntime, &id, &idKnown);
        if (*json != nullptr) announced = Announced{id, idKnown};
        return announced;
    }

    // A host set while the discovery is already installed: the devices that are attached arrive for it once each, as the
    // contract of mkdl_discovery_start says (InstallDeviceNotifications does this only when it installs). One iterator, at start.
    void replayArrivals() {
        HubLock lock(m);
        if (!hostSet || host.arrived == nullptr) return;
        replayAttached(host);
    }

    // The one replay (the lock is held), for a real discovery and for the fake one: fake mode adds its pid-only devices and the
    // fake arrival device, then walks the checks' fake iterator through the SAME loop (never the runtime's).
    void replayAttached(const mkdl_discovery_callbacks copied) {
        if (gHubFake.load()) {
            for (int64_t pid : fakeAttached) { if (!deliverArrival(copied, pid, nullptr)) return; }
            replayFakeDevice(copied);
            if (!DLKEngineFakeIteratorActive()) return;
        }
        IDeckLinkIterator *rawIterator = DLKEngineCreateIterator();
        if (rawIterator == nullptr) return;
        Com<IDeckLinkIterator> iterator(rawIterator);
        for (;;) {
            // Round 9: a handler may have stopped the host inside the previous arrival. The next device is then neither read nor
            // announced. NEGATIVE CONTROLS: hook mutation bit 4 (no host re-check) and the
            // replay mutation (no re-check at all).
            if (!gHubReplayNoRecheck.load() && (hubMutation() & 4) == 0 && !(hostSet && host.arrived != nullptr)) return;
            IDeckLink *raw = nullptr;
            const DLKIteratorStep step = DLKEngineIteratorNext(iterator.get(), &raw);
            if (step == DLKIteratorStep::End) return;
            if (step == DLKIteratorStep::Failed) {
                // v0.2.0: the list is incomplete; the devices after this step are not announced by this replay. Their own arrival
                // notification (or the next host start) still tells the host.
                os_log_error(OS_LOG_DEFAULT, "mk-sdi-kit: the arrival replay stopped: the device list could not be read to the end");
                return;
            }
            Com<IDeckLink> device(raw);
            if (!replayDevice(copied, device.get(), gHubFake.load())) return;
        }
    }

    // One attached device for the host: its identity is announced (the lock is held). False: the host is gone.
    bool replayDevice(const mkdl_discovery_callbacks &copied, IDeckLink *device, bool fakeRuntime) {
        char *json = nullptr;
        const Announced announced = announce(device, fakeRuntime, &json);
        const bool delivered = deliverArrival(copied, announced.id, json);
        free(json);
        return delivered;
    }

    // Self-test: the fake arrival device, when attached, arrives for a late host through the same reads as a real replay.
    void replayFakeDevice(const mkdl_discovery_callbacks &copied) {
        if (!fakeDevicePresent) return;
        replayDevice(copied, DLKEngineFakeArrivalDeviceCurrent(), true);
    }

    // One arrival for the host, with the host re-checked first (the lock is held): a handler may call mkdl_discovery_stop() from inside
    // an arrival (the recursive mutex allows it), which clears `host`; the next arrival of the loop must then not be delivered.
    // The self-test mutation keeps calling the callbacks that were copied at the start (the old behaviour, without the null call).
    bool deliverArrival(const mkdl_discovery_callbacks &copied, int64_t pid, const char *json) {
        if (gHubReplayNoRecheck.load()) {
            if (copied.arrived == nullptr) return false;
            copied.arrived(copied.context, pid, json);
            return true;
        }
        if (!hostSet || host.arrived == nullptr) return false;
        host.arrived(host.context, pid, json);
        return true;
    }

    // Installing may call DeckLinkDeviceArrived for the devices already attached, so it runs without the lock held.
    // False only when the process latch is in check mode and a REAL discovery was asked for (round 11): nothing is installed then.
    bool install() {
        IDeckLinkDiscovery *raw = nullptr;
        {
            HubLock lock(m);
            if (installed || gNoRuntime.load()) return true;
            if (!gHubFake.load() && !hubRealInstallAllowed()) return false;
            installed = true;
            gHubInstalls.fetch_add(1);
            if (gHubFake.load()) {
                if (gHubFailNextInstall.exchange(false)) {  // the fake InstallDeviceNotifications failed: retry at the next subscribe or host start
                    if (!gHubKeepInstalledOnFailure.load()) installed = false;
                    return true;
                }
                replayAttached(host);
                return true;
            }
            if (gHubNoSDKDiscovery.load()) { installed = false; return true; }
            raw = CreateDeckLinkDiscoveryInstance();
            if (raw == nullptr) { installed = false; return true; }
            discovery = Com<IDeckLinkDiscovery>(raw);
        }
        const HRESULT hr = raw->InstallDeviceNotifications(this);
        if (hr != S_OK && !gHubKeepInstalledOnFailure.load()) {
            // A failed install must not switch hot-plug off for the rest of the process: let go of the discovery, so the next
            // subscribe or host start installs it again.
            Com<IDeckLinkDiscovery> failed;
            {
                HubLock lock(m);
                if (discovery.get() == raw) {
                    failed = std::move(discovery);
                    installed = false;
                }
            }
            // `failed` releases here, outside the lock.
        }
        return true;
    }
    void uninstallIfIdle() {
        if (!gHubUninstallWhenIdle.load()) return;
        Com<IDeckLinkDiscovery> taken;
        {
            HubLock lock(m);
            if (!installed || !outputs.empty() || hostSet) return;
            installed = false;
            taken = std::move(discovery);
        }
        if (taken) taken->UninstallDeviceNotifications();
        // `taken` releases here, outside the lock.
    }
};

Hub &hub() {
    static Hub *instance = new Hub;  // process-lifetime: DeckLink may call it until the process ends
    return *instance;
}

Com<IDeckLink> findDevice(int64_t persistentID, int32_t *error) {
    *error = 0;
    if (gNoRuntime.load()) { *error = MKDL_E_NO_RUNTIME; return Com<IDeckLink>(); }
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

bool validOutput(Output *o) { return o != nullptr && o->output; }

}  // namespace

// Round 12: whether the calling thread holds the hub's lock (declared in device_snapshot_internal.hpp; the counted fake's Release asks).
bool DLKEngineHubLockHeldByThisThread(void) { return hubLockHeldByThisThread(); }


// ---- C API: the device -------------------------------------------------------------------------------------------------

extern "C" int32_t mkdl_output_open(int64_t persistentID, mkdl_output **out) {
    if (out == nullptr) return E_POINTER;
    *out = nullptr;
    int32_t error = 0;
    Com<IDeckLink> device = findDevice(persistentID, &error);
    if (!device) return error;
    Com<IDeckLinkOutput> output;
    if (!queryInterface(device.get(), IID_IDeckLinkOutput, output)) return MKDL_E_UNSUPPORTED;
    std::unique_ptr<Output> o(new Output);
    o->persistentID = persistentID;
    o->device = std::move(device);
    o->output = std::move(output);
    *out = o.release();
    return S_OK;
}

// ---- C API: open by identity (round 9, findings 1 and 6) ----------------------------------------------------------------

namespace {

// A name read that either succeeded or did not: a failed read is never "the empty name" and never "the model instead".
bool readDeviceName(IDeckLink *device, bool display, std::string &out) {
    CFStringRef name = nullptr;
    const HRESULT hr = display ? device->GetDisplayName(&name) : device->GetModelName(&name);
    if (hr != S_OK || name == nullptr) {
        if (name != nullptr) CFRelease(name);
        return false;
    }
    std::vector<char> buffer(static_cast<size_t>(CFStringGetMaximumSizeForEncoding(CFStringGetLength(name), kCFStringEncodingUTF8)) + 1);
    const bool ok = CFStringGetCString(name, buffer.data(), static_cast<CFIndex>(buffer.size()), kCFStringEncodingUTF8);
    CFRelease(name);
    if (!ok) return false;
    out = buffer.data();
    return true;
}

// Names are equal when their UTF-16 code units are (byte-literal: no kCFCompareNonliteral), the rule of the Swift side
// (`a.utf16.elementsEqual(b.utf16)`): two canonically equivalent spellings (U+1D15E, U+1D157 U+1D165) are two names, so there are no
// twins and no cross-match. `canonical` (checks only, mutation 2) is the round-10 rule.
bool sameName(const std::string &a, const std::string &b, bool canonical) {
    CFStringRef left = CFStringCreateWithCString(kCFAllocatorDefault, a.c_str(), kCFStringEncodingUTF8);
    CFStringRef right = CFStringCreateWithCString(kCFAllocatorDefault, b.c_str(), kCFStringEncodingUTF8);
    const bool equal = left != nullptr && right != nullptr &&
                       CFStringCompare(left, right, canonical ? kCFCompareNonliteral : 0) == kCFCompareEqualTo;
    if (left != nullptr) CFRelease(left);
    if (right != nullptr) CFRelease(right);
    return equal;
}

// The complete walk of `findDevice`, but a device matches only when its PersistentID AND its model and display name match. Exactly
// one match opens. A device with that ID whose model or display name could not be READ is an unresolved candidate (it may be the
// card), a device whose ID could not be read likewise, and two matches are ambiguous: all three are MKDL_E_ENUMERATION_FAILED,
// never NO_DEVICE (the app would remove a card that is attached). `mutation` 1 (checks only): the old rule, the first ID match; 2: names compared canonically.
Com<IDeckLink> findDeviceByIdentity(IDeckLinkIterator *iterator, int64_t persistentID, const std::string &model,
                                    const std::string &display, int32_t mutation, int32_t *error, int32_t *index) {
    *error = 0;
    if (index != nullptr) *index = -1;
    bool sawUnreadableID = false;
    int unresolved = 0;
    int matches = 0;
    int firstIndex = -1;
    Com<IDeckLink> first;
    for (int n = 0;; n++) {
        IDeckLink *raw = nullptr;
        const DLKIteratorStep step = DLKEngineIteratorNext(iterator, &raw);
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
        if (id != persistentID) continue;
        if (mutation == 1) {
            matches++;
            if (!first) { first = std::move(device); firstIndex = n; }
            continue;
        }
        std::string deviceModel, deviceDisplay;
        if (!readDeviceName(device.get(), false, deviceModel) || !readDeviceName(device.get(), true, deviceDisplay)) {
            unresolved++;
            continue;
        }
        // `mutation` 2 (checks only): the round-10 rule, canonical equivalence.
        const bool canonical = mutation == 2;
        const bool equal = sameName(deviceModel, model, canonical) && sameName(deviceDisplay, display, canonical);
        if (!equal) continue;
        matches++;
        if (!first) { first = std::move(device); firstIndex = n; }
    }
    if (mutation != 1 && (unresolved > 0 || sawUnreadableID || matches > 1)) {
        *error = MKDL_E_ENUMERATION_FAILED;
        return Com<IDeckLink>();
    }
    if (matches == 0) {
        *error = (sawUnreadableID && mutation != 1) ? MKDL_E_ENUMERATION_FAILED : MKDL_E_NO_DEVICE;
        return Com<IDeckLink>();
    }
    if (index != nullptr) *index = firstIndex;
    return first;
}

// Checks only: invented devices for `mkdl_output_select_identity_fake`.
struct IdentityFakeAttributes : IDeckLinkProfileAttributes {
    int64_t persistentID = 0;
    bool idReadFails = false;
    HRESULT GetFlag(BMDDeckLinkAttributeID, bool *) override { return E_NOTIMPL; }
    HRESULT GetInt(BMDDeckLinkAttributeID id, int64_t *value) override {
        if (id != BMDDeckLinkPersistentID || idReadFails) return E_FAIL;
        *value = persistentID;
        return S_OK;
    }
    HRESULT GetFloat(BMDDeckLinkAttributeID, double *) override { return E_NOTIMPL; }
    HRESULT GetString(BMDDeckLinkAttributeID, CFStringRef *) override { return E_NOTIMPL; }
    HRESULT GetStringWithParam(BMDDeckLinkAttributeID, uint64_t, CFStringRef *) override { return E_NOTIMPL; }
    HRESULT QueryInterface(REFIID, LPVOID *ppv) override { *ppv = nullptr; return E_NOINTERFACE; }
    ULONG AddRef() override { return 1; }
    ULONG Release() override { return 1; }
};

struct IdentityFakeDevice : IDeckLink {
    IdentityFakeAttributes attributes;
    std::string model, display;
    bool modelReadFails = false, displayReadFails = false;
    HRESULT GetModelName(CFStringRef *name) override {
        if (modelReadFails) { *name = nullptr; return E_FAIL; }
        *name = CFStringCreateWithCString(kCFAllocatorDefault, model.c_str(), kCFStringEncodingUTF8);
        return S_OK;
    }
    HRESULT GetDisplayName(CFStringRef *name) override {
        if (displayReadFails) { *name = nullptr; return E_FAIL; }
        *name = CFStringCreateWithCString(kCFAllocatorDefault, display.c_str(), kCFStringEncodingUTF8);
        return S_OK;
    }
    HRESULT QueryInterface(REFIID iid, LPVOID *ppv) override {
        *ppv = nullptr;
        if (sameIID(iid, IID_IDeckLinkProfileAttributes)) { *ppv = static_cast<IDeckLinkProfileAttributes *>(&attributes); return S_OK; }
        return E_NOINTERFACE;
    }
    ULONG AddRef() override { return 1; }
    ULONG Release() override { return 1; }
};

struct IdentityFakeIterator : IDeckLinkIterator {
    std::vector<IdentityFakeDevice> *devices = nullptr;
    int failAtStep = -1;
    int calls = 0;
    size_t delivered = 0;
    HRESULT Next(IDeckLink **out) override {
        *out = nullptr;
        if (calls++ == failAtStep) return E_FAIL;
        if (delivered < devices->size()) { *out = &(*devices)[delivered++]; return S_OK; }
        return S_FALSE;
    }
    HRESULT QueryInterface(REFIID, LPVOID *ppv) override { *ppv = nullptr; return E_NOINTERFACE; }
    ULONG AddRef() override { return 1; }
    ULONG Release() override { return 1; }
};

}  // namespace

extern "C" int32_t mkdl_output_open_identity(int64_t persistentID, const char *modelName, const char *displayName, mkdl_output **out) {
    if (out == nullptr) return E_POINTER;
    *out = nullptr;
    if (modelName == nullptr || displayName == nullptr) return E_POINTER;
    if (gNoRuntime.load()) return MKDL_E_NO_RUNTIME;
    IDeckLinkIterator *rawIterator = DLKEngineCreateIterator();
    if (rawIterator == nullptr) return MKDL_E_NO_RUNTIME;
    Com<IDeckLinkIterator> iterator(rawIterator);
    int32_t error = 0;
    Com<IDeckLink> device = findDeviceByIdentity(iterator.get(), persistentID, modelName, displayName, 0, &error, nullptr);
    if (!device) return error;
    Com<IDeckLinkOutput> output;
    if (!queryInterface(device.get(), IID_IDeckLinkOutput, output)) return MKDL_E_UNSUPPORTED;
    std::unique_ptr<Output> o(new Output);
    o->persistentID = persistentID;
    o->device = std::move(device);
    o->output = std::move(output);
    *out = o.release();
    return S_OK;
}

extern "C" int32_t mkdl_output_select_identity_fake(const mkdl_identity_fake *devices, int32_t count, int32_t failAtStep,
                                                    int64_t persistentID, const char *modelName, const char *displayName,
                                                    int32_t mutation, int32_t *selected) {
    if (selected != nullptr) *selected = -1;
    if (modelName == nullptr || displayName == nullptr || (devices == nullptr && count > 0)) return E_POINTER;
    std::vector<IdentityFakeDevice> fakes(static_cast<size_t>(std::max<int32_t>(0, count)));
    for (size_t n = 0; n < fakes.size(); n++) {
        fakes[n].attributes.persistentID = devices[n].persistentID;
        fakes[n].attributes.idReadFails = devices[n].idReadFails != 0;
        fakes[n].model = devices[n].modelName != nullptr ? devices[n].modelName : "";
        fakes[n].display = devices[n].displayName != nullptr ? devices[n].displayName : "";
        fakes[n].modelReadFails = devices[n].modelName == nullptr;
        fakes[n].displayReadFails = devices[n].displayName == nullptr;
    }
    IdentityFakeIterator iterator;
    iterator.devices = &fakes;
    iterator.failAtStep = failAtStep;
    int32_t error = 0;
    int32_t index = -1;
    Com<IDeckLink> found = findDeviceByIdentity(&iterator, persistentID, modelName, displayName, mutation, &error, &index);
    if (!found) return error;
    if (selected != nullptr) *selected = index;
    return S_OK;
}

extern "C" void mkdl_output_close(mkdl_output *o) {
    if (o == nullptr) return;
    hub().unsubscribe(o);  // no removal callback after this returns
    if (o->profileManager) o->profileManager->SetCallback(nullptr);
    giveBackShell(o->profileShell);
    o->profileShell = nullptr;
    if (o->videoEnabled && o->output) {
        BMDTimeValue actual = 0;
        o->output->StopScheduledPlayback(0, &actual, o->timeScale > 0 ? o->timeScale : 1000);
    }
    o->disableInternal();
    o->config.reset();
    o->profileManager.reset();
    delete o;  // the Com members release the rest
}

extern "C" char *mkdl_output_snapshot_json(mkdl_output *o) {
    if (o == nullptr || !o->device) return nullptr;
    return DLKEngineDeviceSnapshotJSONForDevice(o->device.get());
}

extern "C" int64_t mkdl_output_busy(mkdl_output *o) {
    if (o == nullptr || !o->device) return -1;
    Com<IDeckLinkStatus> status;
    if (!queryInterface(o->device.get(), IID_IDeckLinkStatus, status)) return -1;
    int64_t value = 0;
    return status->GetInt(bmdDeckLinkStatusBusy, &value) == S_OK ? value : -1;
}

extern "C" int64_t mkdl_output_current_mode(mkdl_output *o) {
    if (o == nullptr || !o->device || !o->videoEnabled) return -1;
    Com<IDeckLinkStatus> status;
    if (!queryInterface(o->device.get(), IID_IDeckLinkStatus, status)) return -1;
    int64_t value = 0;
    return status->GetInt(bmdDeckLinkStatusCurrentVideoOutputMode, &value) == S_OK ? value : -1;
}

extern "C" void mkdl_output_set_callbacks(mkdl_output *o, const mkdl_callbacks *callbacks) {
    if (o == nullptr || callbacks == nullptr) return;
    o->callbacks = *callbacks;
    if (callbacks->deviceRemoved != nullptr) hub().subscribe(o);
    if (callbacks->profileChanging != nullptr || callbacks->profileActivated != nullptr) {
        if (!o->profileManager) {
            // Only devices with several profiles offer this; for the others there is nothing to hear.
            if (queryInterface(o->device.get(), IID_IDeckLinkProfileManager, o->profileManager)) {
                o->profileShell = takeShell(gProfileShells, o);
                o->profileManager->SetCallback(o->profileShell);
            }
        }
    }
}

// ---- C API: held configuration ------------------------------------------------------------------------------------------

extern "C" int32_t mkdl_config_open(mkdl_output *o) {
    if (o == nullptr || !o->device) return MKDL_E_BAD_STATE;
    if (o->gone) return MKDL_E_NO_DEVICE;
    if (o->config) return S_OK;
    return queryInterface(o->device.get(), IID_IDeckLinkConfiguration, o->config) ? S_OK : MKDL_E_UNSUPPORTED;
}

extern "C" int32_t mkdl_config_set_flag(mkdl_output *o, uint32_t id, int32_t value) {
    if (o == nullptr || !o->config) return MKDL_E_BAD_STATE;
    return o->config->SetFlag(id, value != 0);
}

extern "C" int32_t mkdl_config_get_flag(mkdl_output *o, uint32_t id, int32_t *value) {
    if (o == nullptr || !o->config || value == nullptr) return MKDL_E_BAD_STATE;
    bool flag = false;
    const HRESULT hr = o->config->GetFlag(id, &flag);
    if (hr == S_OK) *value = flag ? 1 : 0;
    return hr;
}

extern "C" int32_t mkdl_config_set_int(mkdl_output *o, uint32_t id, int64_t value) {
    if (o == nullptr || !o->config) return MKDL_E_BAD_STATE;
    return o->config->SetInt(id, value);
}

extern "C" int32_t mkdl_config_get_int(mkdl_output *o, uint32_t id, int64_t *value) {
    if (o == nullptr || !o->config || value == nullptr) return MKDL_E_BAD_STATE;
    return o->config->GetInt(id, value);
}

extern "C" int32_t mkdl_config_write(mkdl_output *o) {
    if (o == nullptr || !o->config) return MKDL_E_BAD_STATE;
    return o->config->WriteConfigurationToPreferences();
}

extern "C" void mkdl_config_release(mkdl_output *o) {
    if (o != nullptr) o->config.reset();
}

// ---- C API: output -------------------------------------------------------------------------------------------------------

// The enable sequence is three calls (kit step 1): video (with the completion callback), audio, audio preroll. mkdl_output_enable
// below is the three in the order MK Wall always used, so its behaviour is unchanged.
extern "C" int32_t mkdl_output_enable_video(mkdl_output *o, uint32_t mode, uint32_t pixelFormat, uint32_t flags) {
    if (!validOutput(o) || o->videoEnabled) return MKDL_E_BAD_STATE;
    if (o->gone) return MKDL_E_NO_DEVICE;
    if (pixelFormat != bmdFormat8BitBGRA && pixelFormat != bmdFormat8BitYUV && pixelFormat != bmdFormat10BitYUV) return MKDL_E_UNSUPPORTED;

    HRESULT hr = o->output->EnableVideoOutput(mode, static_cast<BMDVideoOutputFlags>(flags));
    if (hr != S_OK) return hr;  // 0x80000009 = another owner (M0 section 3)

    IDeckLinkDisplayMode *rawMode = nullptr;
    if (o->output->GetDisplayMode(mode, &rawMode) != S_OK || rawMode == nullptr) {
        o->output->DisableVideoOutput();
        return E_FAIL;
    }
    {
        Com<IDeckLinkDisplayMode> displayMode(rawMode);
        o->width = static_cast<int32_t>(displayMode->GetWidth());
        o->height = static_cast<int32_t>(displayMode->GetHeight());
        BMDTimeValue duration = 0;
        BMDTimeScale scale = 0;
        displayMode->GetFrameRate(&duration, &scale);
        o->frameDuration = duration;
        o->timeScale = scale;
    }
    if (o->frameDuration <= 0 || o->timeScale <= 0) {
        o->output->DisableVideoOutput();
        return E_FAIL;
    }
    o->pixelFormat = pixelFormat;
    o->videoEnabled = true;
    o->completionShell = takeShell(gCompletionShells, o);
    o->output->SetScheduledFrameCompletionCallback(o->completionShell);
    return S_OK;
}

// Audio: 2, 8 or 16 channels, capped by the device. sampleType 32 or 16 (bits); streaming 0 timestamped, 1 continuous.
extern "C" int32_t mkdl_output_enable_audio(mkdl_output *o, int32_t audioChannels, int32_t sampleBits, int32_t streaming) {
    if (!validOutput(o) || !o->videoEnabled || o->audioEnabled) return MKDL_E_BAD_STATE;
    if (sampleBits != 32 && sampleBits != 16) return MKDL_E_UNSUPPORTED;
    int64_t maximum = 0;
    {
        Com<IDeckLinkProfileAttributes> attributes;
        if (queryInterface(o->device.get(), IID_IDeckLinkProfileAttributes, attributes)) {
            attributes->GetInt(BMDDeckLinkMaximumAudioChannels, &maximum);
        }
    }
    int64_t wanted = audioChannels < 2 ? 2 : audioChannels;
    if (maximum > 0 && wanted > maximum) wanted = maximum;
    const int32_t channels = wanted >= 16 ? 16 : wanted >= 8 ? 8 : 2;
    const HRESULT hr = o->output->EnableAudioOutput(
        bmdAudioSampleRate48kHz, sampleBits == 32 ? bmdAudioSampleType32bitInteger : bmdAudioSampleType16bitInteger,
        static_cast<uint32_t>(channels), streaming == 1 ? bmdAudioOutputStreamContinuous : bmdAudioOutputStreamTimestamped);
    if (hr != S_OK) return hr;
    o->audioChannels = channels;
    const int64_t maxSamples = (48000 * o->frameDuration + o->timeScale - 1) / o->timeScale + 2;
    o->silence.assign(static_cast<size_t>(maxSamples) * static_cast<size_t>(channels), 0);
    o->audioEnabled = true;
    return S_OK;
}

extern "C" int32_t mkdl_output_disable_audio(mkdl_output *o) {
    if (!validOutput(o)) return MKDL_E_BAD_STATE;
    if (o->audioEnabled) {
        if (o->audioPrerolling) { o->output->EndAudioPreroll(); o->audioPrerolling = false; }
        o->output->DisableAudioOutput();
        o->audioEnabled = false;
    }
    return S_OK;
}

extern "C" int32_t mkdl_output_audio_preroll_begin(mkdl_output *o) {
    if (!validOutput(o) || !o->audioEnabled) return MKDL_E_BAD_STATE;
    if (o->gone) return MKDL_E_NO_DEVICE;
    const HRESULT hr = o->output->BeginAudioPreroll();
    if (hr == S_OK) o->audioPrerolling = true;
    return hr;
}

extern "C" int32_t mkdl_output_audio_preroll_end(mkdl_output *o) {
    if (!validOutput(o) || !o->audioEnabled) return MKDL_E_BAD_STATE;
    if (o->gone) return MKDL_E_NO_DEVICE;
    const HRESULT hr = o->output->EndAudioPreroll();
    if (hr == S_OK) o->audioPrerolling = false;
    return hr;
}

extern "C" int32_t mkdl_output_enable(mkdl_output *o, uint32_t mode, uint32_t pixelFormat, int32_t audioChannels) {
    int32_t hr = mkdl_output_enable_video(o, mode, pixelFormat, bmdVideoOutputFlagDefault);
    if (hr != S_OK) return hr;
    hr = mkdl_output_enable_audio(o, audioChannels, 32, 0);
    if (hr == S_OK) hr = mkdl_output_audio_preroll_begin(o);
    if (hr != S_OK) {
        o->disableInternal();
        return hr;
    }
    return S_OK;
}

extern "C" int32_t mkdl_output_mode_info(mkdl_output *o, int32_t *width, int32_t *height, int64_t *frameDuration, int64_t *timeScale,
                                         int32_t *audioChannels) {
    if (o == nullptr || !o->videoEnabled) return MKDL_E_BAD_STATE;
    if (width) *width = o->width;
    if (height) *height = o->height;
    if (frameDuration) *frameDuration = o->frameDuration;
    if (timeScale) *timeScale = o->timeScale;
    if (audioChannels) *audioChannels = o->audioChannels;
    return S_OK;
}

extern "C" int32_t mkdl_output_disable(mkdl_output *o) {
    if (!validOutput(o)) return MKDL_E_BAD_STATE;
    o->disableInternal();
    return S_OK;
}

extern "C" int32_t mkdl_output_create_pool(mkdl_output *o, int32_t count) {
    if (!validOutput(o) || !o->videoEnabled || count < 1) return MKDL_E_BAD_STATE;
    Com<IDeckLinkMacOutput> mac;
    if (!queryInterface(o->output.get(), IID_IDeckLinkMacOutput, mac)) return MKDL_E_UNSUPPORTED;
    o->dropPool();

    // BGRA, 2vuy or v210 (T27: 10-bit 4:2:2, rows padded to 128 bytes; DeckLink wraps the buffer as bmdFormat10BitYUV).
    const OSType format = o->pixelFormat == bmdFormat8BitBGRA ? kCVPixelFormatType_32BGRA
                          : o->pixelFormat == bmdFormat10BitYUV ? kCVPixelFormatType_422YpCbCr10 : kCVPixelFormatType_422YpCbCr8;
    CFDictionaryRef empty = CFDictionaryCreate(kCFAllocatorDefault, nullptr, nullptr, 0, &kCFTypeDictionaryKeyCallBacks,
                                               &kCFTypeDictionaryValueCallBacks);
    const void *keys[] = {kCVPixelBufferIOSurfacePropertiesKey, kCVPixelBufferMetalCompatibilityKey};
    const void *values[] = {empty, kCFBooleanTrue};
    CFDictionaryRef attributes = CFDictionaryCreate(kCFAllocatorDefault, keys, values, 2, &kCFTypeDictionaryKeyCallBacks,
                                                    &kCFTypeDictionaryValueCallBacks);
    CFRelease(empty);

    std::vector<CVPixelBufferRef> buffers;
    std::vector<Com<IDeckLinkMutableVideoFrame>> frames;
    HRESULT failure = S_OK;
    for (int32_t i = 0; i < count && failure == S_OK; i++) {
        CVPixelBufferRef buffer = nullptr;
        if (CVPixelBufferCreate(kCFAllocatorDefault, static_cast<size_t>(o->width), static_cast<size_t>(o->height), format, attributes,
                                &buffer) != kCVReturnSuccess || buffer == nullptr) {
            failure = MKDL_E_NO_MEMORY;
            break;
        }
        buffers.push_back(buffer);
        IDeckLinkMutableVideoFrame *frame = nullptr;
        const HRESULT hr = mac->CreateVideoFrameFromCVPixelBufferRef(buffer, &frame);
        if (hr != S_OK || frame == nullptr) {
            if (frame != nullptr) frame->Release();
            failure = hr != S_OK ? hr : E_POINTER;
            break;
        }
        frames.push_back(Com<IDeckLinkMutableVideoFrame>(frame));
    }
    CFRelease(attributes);
    if (failure != S_OK) {
        frames.clear();
        for (CVPixelBufferRef buffer : buffers) CFRelease(buffer);
        return failure;
    }
    std::lock_guard<std::mutex> lock(o->poolMutex);
    o->buffers = std::move(buffers);
    o->frames = std::move(frames);
    o->pool.reset(new PoolState(count, false));
    return S_OK;
}

extern "C" int32_t mkdl_output_pool_count(mkdl_output *o) {
    if (o == nullptr) return 0;
    std::lock_guard<std::mutex> lock(o->poolMutex);
    return o->pool ? o->pool->count() : 0;
}

extern "C" void *mkdl_output_pool_buffer(mkdl_output *o, int32_t index) {
    if (o == nullptr) return nullptr;
    std::lock_guard<std::mutex> lock(o->poolMutex);
    if (index < 0 || index >= static_cast<int32_t>(o->buffers.size())) return nullptr;
    return o->buffers[static_cast<size_t>(index)];
}

extern "C" int32_t mkdl_output_pool_acquire(mkdl_output *o) {
    if (o == nullptr) return -1;
    std::lock_guard<std::mutex> lock(o->poolMutex);
    return o->pool ? o->pool->acquire() : -1;
}

extern "C" int32_t mkdl_output_pool_reserve(mkdl_output *o, int32_t index) {
    if (o == nullptr) return 0;
    std::lock_guard<std::mutex> lock(o->poolMutex);
    return o->pool && o->pool->reserve(index) ? 1 : 0;
}

extern "C" void mkdl_output_pool_abandon(mkdl_output *o, int32_t index) {
    if (o == nullptr) return;
    std::lock_guard<std::mutex> lock(o->poolMutex);
    if (o->pool) o->pool->abandon(index);
}

// Video half of a schedule: reserves the slot as scheduled before the call (the completion may come back at once) and gives it
// back when the card refuses the frame.
static int32_t scheduleVideoInternal(mkdl_output *o, int32_t poolIndex, int64_t displayTime, int64_t duration, int64_t timeScale,
                                     int64_t tag) {
    if (!validOutput(o) || !o->videoEnabled || duration <= 0 || timeScale <= 0) return MKDL_E_BAD_STATE;
    if (o->gone) return MKDL_E_NO_DEVICE;
    IDeckLinkMutableVideoFrame *frame = nullptr;
    {
        std::lock_guard<std::mutex> lock(o->poolMutex);
        if (!o->pool || o->pool->get(poolIndex) != PoolState::Acquired) return MKDL_E_BAD_STATE;
        frame = o->frames[static_cast<size_t>(poolIndex)].get();
        o->pool->scheduled(poolIndex, tag);  // before the call: the completion may come back at once
    }
    HRESULT hr = o->output->ScheduleVideoFrame(frame, displayTime, duration, timeScale);
    if (hr != S_OK) {
        std::lock_guard<std::mutex> lock(o->poolMutex);
        if (o->pool) o->pool->unschedule(poolIndex);
        return hr;
    }
    return S_OK;
}

// Kit step 1: the video frame alone. The app schedules audio itself (mkdl_output_schedule_audio) at stream times it computes.
extern "C" int32_t mkdl_output_schedule_video(mkdl_output *o, int32_t poolIndex, int64_t displayTime, int64_t duration,
                                              int64_t timeScale, int64_t tag) {
    return scheduleVideoInternal(o, poolIndex, displayTime, duration, timeScale, tag);
}

// ScheduleAudioSamples at `streamTime` in `timeScale` (48000 for sample positions). *written gets the sample frames accepted.
extern "C" int32_t mkdl_output_schedule_audio(mkdl_output *o, const void *samples, uint32_t frames, int64_t streamTime,
                                              int64_t timeScale, uint32_t *written) {
    if (!validOutput(o) || !o->audioEnabled || samples == nullptr) return MKDL_E_BAD_STATE;
    if (o->gone) return MKDL_E_NO_DEVICE;
    uint32_t count = 0;
    const HRESULT hr = o->output->ScheduleAudioSamples(const_cast<void *>(samples), frames, streamTime, timeScale, &count);
    if (written != nullptr) *written = count;
    return hr;
}

extern "C" int32_t mkdl_output_schedule(mkdl_output *o, int32_t poolIndex, int64_t displayTime, int64_t duration, int64_t timeScale,
                                        int64_t tag, const int32_t *audio, int64_t audioFrom, int32_t audioFrames) {
    const int32_t videoHR = scheduleVideoInternal(o, poolIndex, displayTime, duration, timeScale, tag);
    if (videoHR != S_OK) return videoHR;
    // Silence for the same span on the 48 kHz sample clock. The sample positions come from the display time itself, so a
    // re-base moves the audio with the video and nothing drifts by rounding.
    int64_t from = 0;
    int32_t span = 0;
    audioSpan(displayTime, duration, timeScale, &from, &span);
    int64_t count = span;
    const int64_t capacity = static_cast<int64_t>(o->silence.size()) / o->audioChannels;
    if (count > capacity) count = capacity;
    // T33: the daemon's block when it is exactly this frame's span, silence otherwise. The block holds audioChannels interleaved
    // 32-bit samples per frame (the daemon made it for the channel count it was told).
    const int32_t *samples = o->silence.data();
    if (audio != nullptr) {
        if (audioBlockUsable(true, audioFrom, audioFrames, from, span, false)) {
            samples = audio;
        } else {
            o->audioWrongSpanBlocks++;
        }
    }
    HRESULT audioHR = S_OK;
    if (count > 0) {
        uint32_t written = 0;
        audioHR = o->output->ScheduleAudioSamples(const_cast<int32_t *>(samples), static_cast<uint32_t>(count), from, 48000, &written);
    }
    int32_t increment = 0;
    const int32_t outcome = scheduleOutcome(0, audioHR, false, &increment);
    if (increment != 0) {
        o->audioFailures++;
        o->lastAudioHR = audioHR;
    }
    return outcome;
}

extern "C" int32_t mkdl_output_audio_wrong_span_blocks(mkdl_output *o) {
    return o == nullptr ? 0 : o->audioWrongSpanBlocks.load();
}

extern "C" void mkdl_audio_span(int64_t displayTime, int64_t duration, int64_t timeScale, int64_t *from, int32_t *count) {
    int64_t f = 0;
    int32_t c = 0;
    audioSpan(displayTime, duration, timeScale, &f, &c);
    if (from != nullptr) *from = f;
    if (count != nullptr) *count = c;
}

extern "C" int32_t mkdl_debug_audio_block_usable(int32_t hasBlock, int64_t blockFrom, int32_t blockFrames, int64_t from, int32_t count,
                                                 int32_t wrongTrustsAnyBlock) {
    return audioBlockUsable(hasBlock != 0, blockFrom, blockFrames, from, count, wrongTrustsAnyBlock != 0) ? 1 : 0;
}

extern "C" int32_t mkdl_output_audio_failures(mkdl_output *o, int32_t *lastHR) {
    if (o == nullptr) return 0;
    if (lastHR != nullptr) *lastHR = o->lastAudioHR.load();
    return o->audioFailures.load();
}

extern "C" int32_t mkdl_debug_schedule_outcome(int32_t videoHR, int32_t audioHR, int32_t wrongReturnsAudio, int32_t *audioFailureIncrement) {
    int32_t increment = 0;
    const int32_t outcome = scheduleOutcome(videoHR, audioHR, wrongReturnsAudio != 0, &increment);
    if (audioFailureIncrement != nullptr) *audioFailureIncrement = increment;
    return outcome;
}

extern "C" int32_t mkdl_output_start(mkdl_output *o, int64_t at, int64_t timeScale) {
    if (!validOutput(o) || !o->videoEnabled) return MKDL_E_BAD_STATE;
    if (o->gone) return MKDL_E_NO_DEVICE;
    HRESULT hr = o->output->EndAudioPreroll();
    if (hr != S_OK) return hr;
    o->audioPrerolling = false;
    return o->output->StartScheduledPlayback(at, timeScale, 1.0);
}

// Kit step 1: StartScheduledPlayback alone (the audio preroll is the app's call, in the app's order) with a speed.
extern "C" int32_t mkdl_output_start_playback(mkdl_output *o, int64_t at, int64_t timeScale, double speed) {
    if (!validOutput(o) || !o->videoEnabled) return MKDL_E_BAD_STATE;
    if (o->gone) return MKDL_E_NO_DEVICE;
    return o->output->StartScheduledPlayback(at, timeScale, speed);
}

extern "C" int32_t mkdl_output_stop(mkdl_output *o, int64_t timeScale) {
    if (!validOutput(o) || !o->videoEnabled) return MKDL_E_BAD_STATE;
    BMDTimeValue actual = 0;
    return o->output->StopScheduledPlayback(0, &actual, timeScale);
}

// As mkdl_output_stop, at a chosen stream time, and the actual stop time comes back.
extern "C" int32_t mkdl_output_stop_at(mkdl_output *o, int64_t at, int64_t timeScale, int64_t *actual) {
    if (!validOutput(o) || !o->videoEnabled) return MKDL_E_BAD_STATE;
    BMDTimeValue stopped = 0;
    const HRESULT hr = o->output->StopScheduledPlayback(at, &stopped, timeScale);
    if (actual != nullptr) *actual = stopped;
    return hr;
}

extern "C" int64_t mkdl_output_stream_time(mkdl_output *o, int64_t timeScale) {
    if (!validOutput(o) || !o->videoEnabled) return 0;
    BMDTimeValue time = 0;
    double speed = 0;
    return o->output->GetScheduledStreamTime(timeScale, &time, &speed) == S_OK ? time : 0;
}

extern "C" int32_t mkdl_output_stream_time_speed(mkdl_output *o, int64_t timeScale, int64_t *time, double *speed) {
    if (!validOutput(o) || !o->videoEnabled) return MKDL_E_BAD_STATE;
    BMDTimeValue t = 0;
    double s = 0;
    const HRESULT hr = o->output->GetScheduledStreamTime(timeScale, &t, &s);
    if (time != nullptr) *time = t;
    if (speed != nullptr) *speed = s;
    return hr;
}

extern "C" int32_t mkdl_output_hardware_clock(mkdl_output *o, int64_t timeScale, int64_t *hardware, int64_t *timeInFrame,
                                              int64_t *ticksPerFrame) {
    if (!validOutput(o) || !o->videoEnabled) return MKDL_E_BAD_STATE;
    BMDTimeValue h = 0, t = 0, f = 0;
    const HRESULT hr = o->output->GetHardwareReferenceClock(timeScale, &h, &t, &f);
    if (hardware != nullptr) *hardware = h;
    if (timeInFrame != nullptr) *timeInFrame = t;
    if (ticksPerFrame != nullptr) *ticksPerFrame = f;
    return hr;
}

extern "C" int32_t mkdl_output_keyer_enable(mkdl_output *o, int32_t external, uint8_t level) {
    if (!validOutput(o) || !o->videoEnabled) return MKDL_E_BAD_STATE;
    if (o->gone) return MKDL_E_NO_DEVICE;
    if (!o->keyer && !queryInterface(o->device.get(), IID_IDeckLinkKeyer, o->keyer)) return MKDL_E_UNSUPPORTED;
    return keyerEnableSteps(o->keyer.get(), o->keyerEnabled, external != 0, level);
}

extern "C" int32_t mkdl_output_keyer_disable(mkdl_output *o) {
    if (!validOutput(o)) return MKDL_E_BAD_STATE;
    if (!o->keyerEnabled || !o->keyer) return S_OK;
    return keyerDisableSteps(o->keyer.get(), o->keyerEnabled);
}

// Kit step 1 (releaseOutput): stops playback, ends any audio preroll, clears the completion callback (waiting for one that is running),
// disables audio and video and drops the pool. The device and the held configuration stay (a clock swap re-enables within a few ms).
extern "C" int32_t mkdl_output_release(mkdl_output *o) {
    if (!validOutput(o)) return MKDL_E_BAD_STATE;
    if (o->videoEnabled) {
        BMDTimeValue actual = 0;
        o->output->StopScheduledPlayback(0, &actual, o->timeScale > 0 ? o->timeScale : 1000);
        if (o->audioPrerolling) {
            o->output->EndAudioPreroll();
            o->audioPrerolling = false;
        }
    }
    o->disableInternal();
    return S_OK;
}

// ---- C API: discovery ----------------------------------------------------------------------------------------------------

extern "C" int32_t mkdl_discovery_start(const mkdl_discovery_callbacks *callbacks) {
    if (callbacks == nullptr) return E_POINTER;
    if (gNoRuntime.load()) return MKDL_E_NO_RUNTIME;
    return hub().setHost(callbacks) ? S_OK : MKDL_E_BAD_STATE;  // BAD_STATE: check mode never installs a real discovery (round 11)
}

extern "C" void mkdl_discovery_stop(void) { hub().setHost(nullptr); }

// ---- C API: self-tests -----------------------------------------------------------------------------------------------------

namespace {

struct FakeCOM {
    void Release() { delete this; }
};
Com<FakeCOM> *gLeaked = nullptr;

}  // namespace

extern "C" int32_t mkdl_debug_live_com(void) { return gLiveCOM.load(); }

// Round 11 (review 10, finding 8): no debug hook acts once the process latch is real (debugHookAllowed). Switching the runtime off
// underneath a real discovery is one of them.
extern "C" void mkdl_debug_set_no_runtime(int32_t noRuntime) {
    if (!debugHookAllowed()) return;
    gNoRuntime = noRuntime != 0;
}
extern "C" int32_t mkdl_debug_get_no_runtime(void) { return gNoRuntime.load() ? 1 : 0; }

// Self-test of the keyer's two steps over a fake IDeckLinkKeyer (no card): SetLevel fails once, then the rollback Disable fails
// once. Returns 0 when the bridge then still reaches the card on a later disable and the card ends off; 1 when the later disable never
// reached the card (the bridge forgot a keyer that may still be keying); 2 when the card is still keying after it. mutation != 0 is
// the NEGATIVE CONTROL (the old behaviour: the flag drops although the rollback failed).
namespace {
class FakeKeyer : public IDeckLinkKeyer {
public:
    bool on = false;
    int disables = 0;
    bool failSetLevel = true, failDisable = true;
    HRESULT Enable(bool) override { on = true; return S_OK; }
    HRESULT SetLevel(uint8_t) override {
        if (failSetLevel) { failSetLevel = false; return E_FAIL; }
        return S_OK;
    }
    HRESULT RampUp(uint32_t) override { return S_OK; }
    HRESULT RampDown(uint32_t) override { return S_OK; }
    HRESULT Disable() override {
        disables++;
        if (failDisable) { failDisable = false; return E_FAIL; }
        on = false;
        return S_OK;
    }
    HRESULT QueryInterface(REFIID, LPVOID *ppv) override { *ppv = nullptr; return E_NOINTERFACE; }
    ULONG AddRef() override { return 1; }
    ULONG Release() override { return 1; }
};
}  // namespace
extern "C" int32_t mkdl_debug_keyer_rollback(int32_t mutation) {
    gKeyerForgetsFailedRollback = mutation != 0;
    FakeKeyer fake;
    bool enabled = false;
    HRESULT hr = keyerEnableSteps(&fake, enabled, true, 255);
    int32_t answer = 0;
    if (hr == S_OK) answer = 3;  // the fake did not fail SetLevel
    else {
        const int before = fake.disables;
        keyerDisableSteps(&fake, enabled);
        if (fake.disables == before) answer = 1;
        else if (fake.on) answer = 2;
    }
    gKeyerForgetsFailedRollback = false;
    return answer;
}

extern "C" int32_t mkdl_debug_hub_fake_begin(void) { return hub().resetForSelfTest(true) ? S_OK : MKDL_E_BAD_STATE; }
extern "C" void mkdl_debug_hub_fake_end(void) {
    if (!debugHookAllowed()) return;
    hub().resetForSelfTest(false);
    gHubFake = false;
}
extern "C" int32_t mkdl_debug_hub_installs(void) { return gHubInstalls.load(); }
namespace {
Output *hubStandIn() {
    // A subscriber that is NOT a card's output: a constructed, inert Output (no device, ID 0) that nothing ever opens or destroys.
    // subscribe / unsubscribe only compare the pointer, a removal skips it (round 8); a read of it (the NEGATIVE CONTROL) is a real
    // read of that object (round 10).
    alignas(std::max_align_t) static unsigned char storage[sizeof(Output)];
    static Output *instance = new (storage) Output;
    return instance;
}
}  // namespace
extern "C" void mkdl_debug_hub_cycle_output(void) {
    if (!debugHookAllowed()) return;
    hub().subscribe(hubStandIn());
    hub().unsubscribe(hubStandIn());
}
extern "C" void mkdl_debug_hub_hold_output(int32_t open) {
    if (!debugHookAllowed()) return;
    if (open != 0) hub().subscribe(hubStandIn()); else hub().unsubscribe(hubStandIn());
}
// Round 14 (checks only, fake mode only): one real, inert Output the hub's removal can mark gone, subscribed under `persistentID`
// (0: remove it). `iteratorDevice` >= 0: its device is that device of the checks' fake iterator (a removal through an object of the
// same COM identity then matches it). Returns 1 when subscribed. probe_output_gone: 1 when a removal marked it gone, -1 none.
namespace {
Output *gProbeOutput = nullptr;
std::mutex gProbeOutputLock;  // the probe pointer's replacement and reads
}
extern "C" int32_t mkdl_debug_hub_probe_output(int64_t persistentID, int32_t iteratorDevice) {
    if (!debugHookAllowed() || !gHubFake.load()) return 0;
    // Only the checks' fake iterator: never the SDK's (round 15, review 14 minor).
    if (iteratorDevice >= 0 && !DLKEngineFakeIteratorActive()) return 0;
    std::lock_guard<std::mutex> guard(gProbeOutputLock);
    if (gProbeOutput != nullptr) { hub().unsubscribe(gProbeOutput); delete gProbeOutput; gProbeOutput = nullptr; }
    if (persistentID == 0) return 0;
    Output *probe = new Output;
    probe->persistentID = persistentID;
    if (iteratorDevice >= 0) {
        IDeckLinkIterator *raw = DLKEngineCreateIterator();
        Com<IDeckLinkIterator> iterator(raw);
        for (int32_t n = 0; raw != nullptr; n++) {
            IDeckLink *device = nullptr;
            if (DLKEngineIteratorNext(iterator.get(), &device) != DLKIteratorStep::Item) break;
            Com<IDeckLink> held(device);
            if (n == iteratorDevice) { probe->device = std::move(held); break; }
        }
        if (!probe->device) { delete probe; return 0; }
    }
    gProbeOutput = probe;
    hub().subscribe(probe);
    return 1;
}
extern "C" int32_t mkdl_debug_hub_probe_output_gone(void) {
    std::lock_guard<std::mutex> guard(gProbeOutputLock);
    return gProbeOutput == nullptr ? -1 : (gProbeOutput->gone.load() ? 1 : 0);
}
extern "C" void mkdl_debug_hub_fake_attach(int64_t persistentID) { hub().fakeAttach(persistentID); }
extern "C" void mkdl_debug_hub_fail_next_install(void) { if (debugHookAllowed()) gHubFailNextInstall = true; }
extern "C" void mkdl_debug_hub_set_install_mutation(int32_t keepInstalledOnFailure) { if (debugHookAllowed()) gHubKeepInstalledOnFailure = keepInstalledOnFailure != 0; }
extern "C" void mkdl_debug_hub_set_replay_mutation(int32_t noRecheck) { if (debugHookAllowed()) gHubReplayNoRecheck = noRecheck != 0; }
// v0.2.0 (K5, K11): a hot-plug arrival and removal of ONE fake device through the hub's own notification methods. The device's
// i-th read of its PersistentID fails when bit i of `failedReadsMask` is set; the reads are: 0 the callback's, 1 the snapshot's (only
// with a host), 2 the removal's. Needs mkdl_debug_hub_fake_begin and a host (mkdl_discovery_start); the host hears it like a driver's.
namespace {
// Round 9 (review 8, finding 8): a fake hook holds the hub's lock from its mode check to its last write, so a mode change cannot
// land in between and the walk cannot reach a live subscriber. Bit 2 lifts the guard only while no live discovery is installed.
// Bit 16 (NEGATIVE CONTROL) checks the mode before taking the lock, as before.
template <class Body>
void fakeHook(Body body) {
    if (!debugHookAllowed()) return;  // round 11: no fake hook, whatever its mutation bits, acts once the process is real
    Hub &h = hub();
    HubLock lock(h.m, HubLock::Deferred);
    const bool checkBeforeLock = (hubMutation() & 16) != 0;
    if (!checkBeforeLock) lock.lock();
    if (!gHubFake.load() && !((hubMutation() & 2) != 0 && (!h.installed || (hubMutation() & 32) != 0))) return;
    void (*pause)(void) = gHubFakeOpPause;
    if (pause != nullptr) pause();
    if (checkBeforeLock) lock.lock();
    body(h);
}
}  // namespace
extern "C" void mkdl_debug_hub_fake_device_arrive(int64_t persistentID, uint32_t failedReadsMask) {
    // Fake mode only (round 8): against a live hub these hooks could mark a real output gone.
    fakeHook([&](Hub &h) {
        IDeckLink *arrival = DLKEngineFakeArrivalDevice(persistentID, failedReadsMask);
        if (arrival == nullptr) return;  // round 12: a counted fake with every slot owned: no arrival
        h.fakeDevicePresent = true;
        h.DeckLinkDeviceArrived(arrival);
    });
}
extern "C" void mkdl_debug_hub_fake_device_remove(void) {
    fakeHook([&](Hub &h) {
        h.fakeDevicePresent = false;
        h.DeckLinkDeviceRemoved(DLKEngineFakeArrivalDeviceCurrent());
    });
}
// Round 9, checks only. set_fake_op_pause: `pause` is called inside the next fake arrive/remove right after its mode check (NULL: off).
extern "C" void mkdl_debug_hub_set_fake_op_pause(void (*pause)(void)) { if (debugHookAllowed()) gHubFakeOpPause = pause; }
// Called from ANOTHER thread while a fake hook is paused: ends fake mode and subscribes the stand-in, but only when the hub's lock is
// free. 1: it did (the hook was not covered by the lock); 0: the lock was held, nothing changed; -1: refused (runtime not off).
extern "C" int32_t mkdl_debug_hub_try_end_fake(void) {
    if (!debugHookAllowed()) return -1;
    if (!gNoRuntime.load()) return -1;
    Hub &h = hub();
    HubLock lock(h.m, HubLock::Try);
    if (!lock.owns_lock()) return 0;
    h.resetForSelfTest(false);
    gHubFake = false;
    h.subscribe(hubStandIn());
    return 1;
}
// Marks the hub as having a live discovery installed (no SDK call) or not. Refused (-1) in fake mode or without no_runtime.
extern "C" int32_t mkdl_debug_hub_simulate_live(int32_t on) {
    if (!debugHookAllowed()) return -1;  // round 11: nothing is marked once the process is real
    Hub &h = hub();
    HubLock lock(h.m);
    if (on == 2) return -1;  // retired: the stand-in for a real discovery is not needed (check mode never has a real one)
    if (!gNoRuntime.load() || gHubFake.load()) return -1;
    h.installed = on != 0;
    h.simulated = on != 0;
    return 0;
}
extern "C" void mkdl_debug_hub_end_stand_in_live(void) {}  // retired (round 11), see mkdl_debug_hub_simulate_live
extern "C" void mkdl_debug_hub_fake_device_same_card_as_iterator(int32_t index) {
    if (debugHookAllowed()) DLKEngineFakeArrivalDeviceSameCardAsIterator(index);
}
extern "C" void mkdl_debug_hub_fake_device_set_id(int64_t persistentID) {
    if (debugHookAllowed()) DLKEngineFakeArrivalDeviceSetID(persistentID);
}
extern "C" void mkdl_debug_hub_set_fake_hook_mutation(int32_t mask) {
    if (!debugHookAllowed()) return;  // round 11: nothing can be set once the process is real
    Hub &h = hub();
    HubLock lock(h.m);
    gHubFakeHookMutation = mask;
}
extern "C" int32_t mkdl_debug_hub_counts(int32_t which) {
    if (which == 0) return gHubOutputsWalked.load();
    if (which == 1) return gHubStandInReads.load();
    if (which >= 3) return hub().selfTestCount(which);
    return hub().knownCount();
}
extern "C" void mkdl_debug_hub_set_mutation(int32_t uninstallWhenIdle, int32_t noReplay) {
    if (!debugHookAllowed()) return;
    gHubUninstallWhenIdle = uninstallWhenIdle != 0;
    gHubNoReplay = noReplay != 0;
}

// Round 11: the hub latch for the checks (see decklink_output.h). A latch of its own proves the transitions; the process latch can only be
// moved to real here (which only restricts).
struct mkdl_hub_latch {
    DLKHubLatch latch;
};
extern "C" mkdl_hub_latch *mkdl_debug_latch_create(void) { return new mkdl_hub_latch; }
extern "C" void mkdl_debug_latch_destroy(mkdl_hub_latch *latch) { delete latch; }
extern "C" int32_t mkdl_debug_latch_enter(mkdl_hub_latch *latch, int32_t real) {
    if (latch == nullptr) return -1;
    if ((hubMutation() & 4096) != 0) {  // NEGATIVE CONTROL: no compare-and-swap, the later request wins
        latch->latch.force(real != 0 ? DLKHubLatch::Real : DLKHubLatch::Check);
        return 1;
    }
    return (real != 0 ? latch->latch.enterReal() : latch->latch.enterCheck()) ? 1 : 0;
}
extern "C" int32_t mkdl_debug_latch_state(mkdl_hub_latch *latch) { return latch != nullptr ? latch->latch.state() : -1; }
extern "C" int32_t mkdl_debug_latch_mark_process_real(void) {
    const bool real = DLKEngineProcessLatch().enterReal();
    if (real) gHubNoSDKDiscovery = true;  // restricts only: this process never calls the SDK's discovery
    return real ? 1 : 0;
}
// What an install of a real discovery would be told, without any SDK call: -1 while the latch is undecided (asking would decide it),
// 1 refused (check mode), 0 allowed (real).
extern "C" int32_t mkdl_debug_hub_real_install_gate(void) {
    if (DLKEngineProcessLatch().state() == DLKHubLatch::Undecided) return -1;
    return hubRealInstallAllowed() ? 0 : 1;
}
// Round 12: 1 when the calling thread holds the hub's lock. No latch: it only reads.
extern "C" int32_t mkdl_debug_hub_lock_held(void) { return hubLockHeldByThisThread() ? 1 : 0; }
// Round 12 (checks only): this process never calls the SDK's discovery, whatever else it does. Like latch_mark_process_real it only
// restricts (no latch decision), so a check can run the REAL install path in a check-mode process without any SDK call.
extern "C" void mkdl_debug_hub_forbid_sdk_discovery(void) { gHubNoSDKDiscovery = true; }
extern "C" int32_t mkdl_debug_latch_process_state(void) { return DLKEngineProcessLatch().state(); }

extern "C" int32_t mkdl_debug_com_selftest(int32_t leak) {
    {
        Com<FakeCOM> balanced(new FakeCOM);
    }
    if (leak != 0 && gLeaked == nullptr) {
        // NEGATIVE CONTROL: this adoption is never released, the way a forgotten Release() would be.
        gLeaked = new Com<FakeCOM>(new FakeCOM);
    }
    return gLiveCOM.load();
}

extern "C" void mkdl_debug_com_selftest_cleanup(void) {
    delete gLeaked;
    gLeaked = nullptr;
}

extern "C" void mkdl_debug_fire_callbacks_from_thread(const mkdl_callbacks *callbacks) {
    if (callbacks == nullptr) return;
    const mkdl_callbacks copy = *callbacks;
    std::thread worker([copy] {
        if (copy.completion != nullptr) {
            for (int32_t result = 0; result < 4; result++) copy.completion(copy.context, result, 100 + result, result);
        }
        if (copy.deviceRemoved != nullptr) copy.deviceRemoved(copy.context);
        if (copy.profileChanging != nullptr) copy.profileChanging(copy.context, 1);
        if (copy.profileActivated != nullptr) {
            char *json = DLKEngineDeviceSnapshotSyntheticJSON();
            copy.profileActivated(copy.context, json);
            free(json);
        }
    });
    worker.join();
}

extern "C" mkdl_pool_state *mkdl_pool_state_create(int32_t count, int32_t wrongFreeOnSchedule) {
    if (count < 1) return nullptr;
    return new mkdl_pool_state(count, wrongFreeOnSchedule != 0);
}

extern "C" void mkdl_pool_state_destroy(mkdl_pool_state *pool) { delete pool; }
extern "C" int32_t mkdl_pool_state_acquire(mkdl_pool_state *pool) { return pool ? pool->pool.acquire() : -1; }
extern "C" void mkdl_pool_state_scheduled(mkdl_pool_state *pool, int32_t index, int64_t tag) {
    if (pool) pool->pool.scheduled(index, tag);
}
extern "C" int64_t mkdl_pool_state_complete(mkdl_pool_state *pool, int32_t index) { return pool ? pool->pool.complete(index) : -1; }
extern "C" void mkdl_pool_state_abandon(mkdl_pool_state *pool, int32_t index) { if (pool) pool->pool.abandon(index); }
extern "C" int32_t mkdl_pool_state_reserve(mkdl_pool_state *pool, int32_t index) { return pool && pool->pool.reserve(index) ? 1 : 0; }
extern "C" int32_t mkdl_pool_state_get(mkdl_pool_state *pool, int32_t index) { return pool ? pool->pool.get(index) : -1; }
