// Output probe core of the M0 loopback experiments (T06, docs/briefs/T06-loopback-probes.md).
//
// What it does, in order (every step is a JSON line on standard output; the first line is the PID):
//   1. refuses to start when MK Studio is running, or the device reports playback busy (unless allowBusy);
//   2. finds the device by PersistentID (never by name or index);
//   3. HOLDS the device's IDeckLinkConfiguration for the whole run, sets connector / SDI Level A-B / idle behaviour on it as
//      asked, and reads them back (stored, after set, after enable). The held object is the only place a change lives: it is
//      never stored in the Desktop Video preferences, and releasing it at the end puts the stored setting back;
//   4. queries the display mode with bmdFormatUnspecified (the mode, not the pixel format, as SPEC D2 says) and, for
//      information only, with the requested pixel format; it does NOT refuse BGRA because of that query;
//   5. EnableVideoOutput (the verdict is whatever it returns, logged with its HRESULT and duration), EnableAudioOutput
//      (silence, timestamped), prerolls MinimumPrerollFrames frames, StartScheduledPlayback;
//   6. from ScheduledFrameCompleted: logs {seq, hostTime, result} and schedules the next frame with an incrementing marker;
//   7. after `seconds`: quit (stop, disable, release), exit (_exit(0) while scheduled) or wait-for-kill.
//
// It puts a real picture on a real card: run it by hand, at the card. An automated check never calls DLKProbeOutputRun.

#include "probe_output.h"

#include "probe_common.hpp"

#include <atomic>
#include <string>
#include <thread>
#include <vector>

using namespace mkprobe;

namespace {

const char *kProbe = "mkwall-probe-output";
Sink gSink;

std::string hrString(HRESULT hr) { return hex32(static_cast<uint32_t>(hr)); }

const char *resultName(BMDOutputFrameCompletionResult r) {
    switch (r) {
    case bmdOutputFrameCompleted: return "completed";
    case bmdOutputFrameDisplayedLate: return "late";
    case bmdOutputFrameDropped: return "dropped";
    case bmdOutputFrameFlushed: return "flushed";
    default: return "unknown";
    }
}

// ---- held configuration -----------------------------------------------------------------------------------------

std::string idleName(int64_t v) {
    if (v == bmdIdleVideoOutputBlack) return "blac";
    if (v == bmdIdleVideoOutputLastFrame) return "lafa";
    return fourCC(static_cast<uint32_t>(v));
}

std::string connectionName(int64_t v) {
    if (v == bmdVideoConnectionSDI) return "sdi";
    if (v == bmdVideoConnectionHDMI) return "hdmi";
    return "0x" + hex32(static_cast<uint32_t>(v)).substr(2);
}

// What the card reports on the held configuration now. A value that cannot be read is null, never a guess.
std::string readConfig(IDeckLinkConfiguration *config, const char *phase) {
    int64_t connection = 0, idle = 0;
    bool levelA = false;
    HRESULT hrC = config->GetInt(bmdDeckLinkConfigVideoOutputConnection, &connection);
    HRESULT hrL = config->GetFlag(bmdDeckLinkConfigSMPTELevelAOutput, &levelA);
    HRESULT hrI = config->GetInt(bmdDeckLinkConfigVideoOutputIdleOperation, &idle);
    std::string s = "{\"event\":\"config\",\"phase\":" + jsonString(phase) + ",\"hostTime\":" + num(monoSeconds());
    s += ",\"connection\":" + (hrC == S_OK ? jsonString(connectionName(connection)) : std::string("null"));
    s += ",\"levelA\":" + (hrL == S_OK ? std::string(levelA ? "true" : "false") : std::string("null"));
    s += ",\"idle\":" + (hrI == S_OK ? jsonString(idleName(idle)) : std::string("null"));
    s += ",\"hr\":{\"connection\":" + jsonString(hrString(hrC)) + ",\"levelA\":" + jsonString(hrString(hrL)) +
         ",\"idle\":" + jsonString(hrString(hrI)) + "}}";
    return s;
}

// ---- the completion callback ------------------------------------------------------------------------------------

struct Slot {
    IDeckLinkMutableVideoFrame *frame = nullptr;
    uint32_t seq = 0;
};

struct Run {
    IDeckLinkOutput *output = nullptr;
    std::vector<Slot> slots;
    DLKProbeFillFunc fill = nullptr;
    void *fillContext = nullptr;
    uint32_t pixelFormat = 0;
    int32_t width = 0, height = 0, rowBytes = 0;
    BMDTimeValue frameDuration = 1000;
    BMDTimeScale timeScale = 50000;
    BMDTimeValue nextDisplayTime = 0;
    uint64_t frameIndex = 0;  // frames scheduled so far (for the audio sample positions)
    uint32_t nextSeq = 0;
    std::vector<int32_t> silence = std::vector<int32_t>(2 * 4096, 0);
    std::atomic<bool> stopping{false};
    std::mutex mutex;
};

Run gRun;

// 2026-11-29 (card runs, Monitor 3G): with the device's minimum preroll of 1 the probe kept only 2 frames ahead (40 ms at 50p) and
// never re-timed, so one hiccup longer than that left every later frame late to the end of the run (4 of 5 runs, from about 27 s),
// while the kit's OutputSession under the same load stayed on time. NEGATIVE CONTROLS (checks only): 1 the old depth, 2 no re-timing.
std::atomic<int32_t> gScheduleMutation{0};

// Draws the next marker into `slot` and schedules it, with its span of silent audio. Caller holds gRun.mutex.
HRESULT scheduleSlot(Slot &slot, bool initial) {
    IDeckLinkVideoBuffer *buffer = nullptr;
    void *bytes = nullptr;
    if (slot.frame->QueryInterface(IID_IDeckLinkVideoBuffer, reinterpret_cast<void **>(&buffer)) != S_OK || buffer == nullptr) {
        return E_NOINTERFACE;
    }
    HRESULT hr = buffer->StartAccess(bmdBufferAccessWrite);
    if (hr == S_OK && buffer->GetBytes(&bytes) == S_OK && bytes != nullptr) {
        slot.seq = gRun.nextSeq++;
        gRun.fill(gRun.fillContext, slot.seq, initial ? 1 : 0, bytes, gRun.width, gRun.height, gRun.rowBytes, gRun.pixelFormat);
        buffer->EndAccess(bmdBufferAccessWrite);
    } else {
        if (hr == S_OK) buffer->EndAccess(bmdBufferAccessWrite);
        buffer->Release();
        return hr == S_OK ? E_POINTER : hr;
    }
    buffer->Release();

    const BMDTimeValue shown = gRun.nextDisplayTime;
    hr = gRun.output->ScheduleVideoFrame(slot.frame, shown, gRun.frameDuration, gRun.timeScale);
    gRun.nextDisplayTime += gRun.frameDuration;

    // Silence for the same span, on the 48 kHz sample clock: sample positions from the frame's display time (the same as from the
    // frame index until a re-time moves the schedule on), so no rounding drift and audio follows a re-timed picture.
    const int64_t from = static_cast<int64_t>(shown) * 48000 / gRun.timeScale;
    const int64_t to = static_cast<int64_t>(shown + gRun.frameDuration) * 48000 / gRun.timeScale;
    gRun.frameIndex++;
    uint32_t count = static_cast<uint32_t>(to - from);
    if (count > 4096) count = 4096;
    uint32_t written = 0;
    gRun.output->ScheduleAudioSamples(gRun.silence.data(), count, from, 48000, &written);
    return hr;
}

class OutputCallback : public IDeckLinkVideoOutputCallback {
public:
    HRESULT ScheduledFrameCompleted(IDeckLinkVideoFrame *completedFrame, BMDOutputFrameCompletionResult result) override {
        const double now = monoSeconds();
        std::lock_guard<std::mutex> lock(gRun.mutex);
        Slot *slot = nullptr;
        for (Slot &candidate : gRun.slots) {
            if (static_cast<IDeckLinkVideoFrame *>(candidate.frame) == completedFrame) { slot = &candidate; break; }
        }
        if (slot == nullptr) return S_OK;
        gSink.line("{\"event\":\"frame\",\"seq\":" + std::to_string(slot->seq) + ",\"hostTime\":" + num(now) +
                   ",\"result\":" + jsonString(resultName(result)) + "}");
        if (gRun.stopping.load()) return S_OK;
        if (result == bmdOutputFrameDisplayedLate || result == bmdOutputFrameDropped) {
            // Behind the display clock: schedule the next frame `depth` frames after the card's playback time again.
            BMDTimeValue streamTime = 0;
            double speed = 0;
            const bool read = gRun.output->GetScheduledStreamTime(gRun.timeScale, &streamTime, &speed) == S_OK;
            const BMDTimeValue before = gRun.nextDisplayTime;
            gRun.nextDisplayTime = DLKProbeOutputRetime(before, gRun.frameDuration, static_cast<int32_t>(gRun.slots.size()), 1,
                                                        read ? 1 : 0, streamTime);
            if (gRun.nextDisplayTime != before) {
                gSink.line("{\"event\":\"retime\",\"hostTime\":" + num(now) + ",\"from\":" + std::to_string(before) +
                           ",\"to\":" + std::to_string(gRun.nextDisplayTime) + ",\"streamTime\":" + std::to_string(read ? streamTime : -1) + "}");
            }
        }
        HRESULT hr = scheduleSlot(*slot, false);
        if (hr != S_OK) {
            gSink.line("{\"event\":\"scheduleFailed\",\"hostTime\":" + num(monoSeconds()) + ",\"hr\":" + jsonString(hrString(hr)) + "}");
        }
        return S_OK;
    }
    HRESULT ScheduledPlaybackHasStopped() override {
        gSink.line("{\"event\":\"playbackStopped\",\"hostTime\":" + num(monoSeconds()) + "}");
        return S_OK;
    }
    HRESULT QueryInterface(REFIID, LPVOID *ppv) override { *ppv = nullptr; return E_NOINTERFACE; }
    ULONG AddRef() override { return 1; }
    ULONG Release() override { return 1; }
};

// Process-lifetime: the SDK may deliver a flush completion after the callback is cleared, so it is never destroyed.
OutputCallback &callback() {
    static OutputCallback *instance = new OutputCallback;
    return *instance;
}

void sleepSeconds(double seconds) {
    struct timespec ts;
    ts.tv_sec = static_cast<time_t>(seconds);
    ts.tv_nsec = static_cast<long>((seconds - static_cast<double>(ts.tv_sec)) * 1e9);
    nanosleep(&ts, nullptr);
}

}  // namespace

extern "C" int DLKProbeOutputRun(const DLKProbeOutputOptions *options, DLKProbeFillFunc fill, void *context) {
    gSink.open(stdout, false);
    gSink.line("{\"event\":\"pid\",\"role\":\"output\",\"pid\":" + std::to_string(getpid()) + ",\"hostTime\":" + num(monoSeconds()) + "}");
    const auto fail = [&](int status, const std::string &message) {
        gSink.line("{\"event\":\"error\",\"status\":" + std::to_string(status) + ",\"message\":" + jsonString(message) +
                   ",\"hostTime\":" + num(monoSeconds()) + "}");
        errorLine(kProbe, message);
        return status;
    };

    char persistent[24];
    snprintf(persistent, sizeof persistent, "0x%llX", static_cast<unsigned long long>(options->persistentID));
    gSink.line("{\"event\":\"options\",\"device\":" + jsonString(persistent) + ",\"mode\":" + jsonString(fourCC(options->mode)) +
               ",\"pixel\":" + jsonString(fourCC(options->pixelFormat)) +
               ",\"connection\":" + jsonString(options->connection == 2 ? "hdmi" : "sdi") +
               ",\"level\":" + jsonString(options->level < 0 ? "keep" : options->level == 1 ? "a" : "b") +
               ",\"idleHeld\":" + jsonString(options->idle < 0 ? "keep" : options->idle == 1 ? "lastframe" : "black") +
               ",\"seconds\":" + num(options->seconds) +
               ",\"end\":" + jsonString(options->end == DLK_PROBE_END_QUIT ? "quit" : options->end == DLK_PROBE_END_EXIT ? "exit" : "wait-for-kill") +
               ",\"allowBusy\":" + (options->allowBusy ? "true" : "false") +
               ",\"seqStart\":" + std::to_string(options->seqStart) + "}");

    armWatchdog(30, "mkwall-probe-output: setup did not finish in 30 s (the driver did not answer); nothing is left running");

    if (mkStudioRunning()) {
        return fail(4, "MK Studio is running. It may own the card; quit it first (this probe never touches another process).");
    }
    IDeckLinkIterator *runtimeCheck = CreateDeckLinkIteratorInstance();
    if (runtimeCheck == nullptr) {
        return fail(7, "the DeckLink runtime is not installed (Desktop Video provides DeckLinkAPI.framework).");
    }
    runtimeCheck->Release();

    Com<IDeckLink> device = findDeviceByPersistentID(options->persistentID);
    if (!device) {
        return fail(6, std::string("no device with PersistentID ") + persistent + " is attached.");
    }
    Com<IDeckLinkOutput> output;
    if (!queryInterface(device.get(), IID_IDeckLinkOutput, output)) {
        return fail(6, std::string("the device ") + persistent + " has no output side.");
    }
    const int64_t busy = busyState(device.get());
    gSink.line("{\"event\":\"busy\",\"state\":" + std::to_string(busy) + ",\"hostTime\":" + num(monoSeconds()) + "}");
    if (busy > 0 && (busy & bmdDevicePlaybackBusy) != 0 && !options->allowBusy) {
        return fail(5, std::string("the device ") + persistent + " is busy (another process is playing on it). Nothing was changed.");
    }

    // The held configuration: every change below lives on this object only.
    Com<IDeckLinkConfiguration> config;
    if (!queryInterface(device.get(), IID_IDeckLinkConfiguration, config)) {
        return fail(7, "the device does not offer IDeckLinkConfiguration.");
    }
    Com<IDeckLinkProfileAttributes> attributes;
    queryInterface(device.get(), IID_IDeckLinkProfileAttributes, attributes);
    bool supportsLevelA = false;
    bool supportsIdle = false;
    int64_t minimumPreroll = 0;
    if (attributes) {
        attributes->GetFlag(BMDDeckLinkSupportsSMPTELevelAOutput, &supportsLevelA);
        attributes->GetFlag(BMDDeckLinkSupportsIdleOutput, &supportsIdle);
        attributes->GetInt(BMDDeckLinkMinimumPrerollFrames, &minimumPreroll);
    }
    gSink.line("{\"event\":\"attributes\",\"supportsLevelAOutput\":" + std::string(supportsLevelA ? "true" : "false") +
               ",\"supportsIdleOutput\":" + std::string(supportsIdle ? "true" : "false") +
               ",\"minimumPrerollFrames\":" + std::to_string(minimumPreroll) + "}");
    gSink.line(readConfig(config.get(), "stored"));

    {
        std::string set = "{\"event\":\"configSet\",\"hostTime\":" + num(monoSeconds());
        const int64_t wantedConnection = options->connection == 2 ? bmdVideoConnectionHDMI : bmdVideoConnectionSDI;
        HRESULT hr = config->SetInt(bmdDeckLinkConfigVideoOutputConnection, wantedConnection);
        set += ",\"connection\":{\"requested\":" + jsonString(connectionName(wantedConnection)) + ",\"hr\":" + jsonString(hrString(hr)) + "}";
        if (options->level >= 0) {
            hr = config->SetFlag(bmdDeckLinkConfigSMPTELevelAOutput, options->level == 1);
            set += ",\"level\":{\"requestedA\":" + std::string(options->level == 1 ? "true" : "false") + ",\"hr\":" + jsonString(hrString(hr)) + "}";
        }
        if (options->idle >= 0) {
            hr = config->SetInt(bmdDeckLinkConfigVideoOutputIdleOperation,
                                options->idle == 1 ? bmdIdleVideoOutputLastFrame : bmdIdleVideoOutputBlack);
            set += ",\"idle\":{\"requested\":" + jsonString(options->idle == 1 ? "lafa" : "blac") + ",\"hr\":" + jsonString(hrString(hr)) + "}";
        }
        set += "}";
        gSink.line(set);
    }
    gSink.line(readConfig(config.get(), "afterSet"));

    // Mode query: the MODE, with bmdFormatUnspecified (SPEC D2). The pixel-format query is information only.
    {
        BMDDisplayMode actual = 0;
        bool supported = false;
        const BMDVideoConnection connection = options->connection == 2 ? bmdVideoConnectionHDMI : bmdVideoConnectionSDI;
        HRESULT hr = output->DoesSupportVideoMode(connection, options->mode, bmdFormatUnspecified, bmdNoVideoOutputConversion,
                                                  bmdSupportedVideoModeDefault, &actual, &supported);
        gSink.line("{\"event\":\"modeSupport\",\"query\":\"unspecified\",\"mode\":" + jsonString(fourCC(options->mode)) +
                   ",\"supported\":" + (hr == S_OK ? std::string(supported ? "true" : "false") : std::string("null")) +
                   ",\"hr\":" + jsonString(hrString(hr)) + ",\"actualMode\":" + jsonString(fourCC(actual)) + "}");
        actual = 0;
        supported = false;
        hr = output->DoesSupportVideoMode(connection, options->mode, options->pixelFormat, bmdNoVideoOutputConversion,
                                          bmdSupportedVideoModeDefault, &actual, &supported);
        gSink.line("{\"event\":\"modeSupport\",\"query\":\"pixel-format\",\"informationOnly\":true,\"pixel\":" +
                   jsonString(fourCC(options->pixelFormat)) +
                   ",\"supported\":" + (hr == S_OK ? std::string(supported ? "true" : "false") : std::string("null")) +
                   ",\"hr\":" + jsonString(hrString(hr)) + "}");
    }

    const double enableStart = monoSeconds();
    const HRESULT enabled = output->EnableVideoOutput(options->mode, bmdVideoOutputFlagDefault);
    gSink.line("{\"event\":\"enableVideo\",\"hr\":" + jsonString(hrString(enabled)) + ",\"ok\":" + (enabled == S_OK ? "true" : "false") +
               ",\"ms\":" + num((monoSeconds() - enableStart) * 1000.0) + ",\"hostTime\":" + num(monoSeconds()) + "}");
    if (enabled != S_OK) {
        return fail(6, "EnableVideoOutput refused the mode " + fourCC(options->mode) + " (HRESULT " + hrString(enabled) +
                           "). Nothing is playing; the held configuration is released on exit.");
    }
    gSink.line(readConfig(config.get(), "afterEnable"));

    Com<IDeckLinkDisplayMode> displayMode;
    {
        IDeckLinkDisplayMode *raw = nullptr;
        if (output->GetDisplayMode(options->mode, &raw) != S_OK || raw == nullptr) {
            output->DisableVideoOutput();
            return fail(7, "GetDisplayMode failed for the enabled mode.");
        }
        displayMode = Com<IDeckLinkDisplayMode>(raw);
    }
    gRun.output = output.get();
    gRun.width = static_cast<int32_t>(displayMode->GetWidth());
    gRun.height = static_cast<int32_t>(displayMode->GetHeight());
    displayMode->GetFrameRate(&gRun.frameDuration, &gRun.timeScale);
    gRun.pixelFormat = options->pixelFormat;
    gRun.fill = fill;
    gRun.fillContext = context;
    gRun.nextSeq = options->seqStart;
    if (output->RowBytesForPixelFormat(options->pixelFormat, gRun.width, &gRun.rowBytes) != S_OK) {
        output->DisableVideoOutput();
        return fail(7, "RowBytesForPixelFormat failed.");
    }

    const HRESULT audio = output->EnableAudioOutput(bmdAudioSampleRate48kHz, bmdAudioSampleType32bitInteger, 2, bmdAudioOutputStreamTimestamped);
    gSink.line("{\"event\":\"enableAudio\",\"hr\":" + jsonString(hrString(audio)) + "}");
    if (audio != S_OK) {
        output->DisableVideoOutput();
        return fail(7, "EnableAudioOutput failed (HRESULT " + hrString(audio) + ").");
    }

    const uint32_t depth = DLKProbeOutputDepth(minimumPreroll);
    for (uint32_t i = 0; i < depth; i++) {
        IDeckLinkMutableVideoFrame *frame = nullptr;
        if (output->CreateVideoFrame(gRun.width, gRun.height, gRun.rowBytes, options->pixelFormat, bmdFrameFlagDefault, &frame) != S_OK || frame == nullptr) {
            output->DisableAudioOutput();
            output->DisableVideoOutput();
            return fail(7, "CreateVideoFrame failed.");
        }
        Slot slot;
        slot.frame = frame;
        gRun.slots.push_back(slot);
    }
    gSink.line("{\"event\":\"raster\",\"width\":" + std::to_string(gRun.width) + ",\"height\":" + std::to_string(gRun.height) +
               ",\"rowBytes\":" + std::to_string(gRun.rowBytes) + ",\"frameDuration\":" + std::to_string(gRun.frameDuration) +
               ",\"timeScale\":" + std::to_string(gRun.timeScale) + ",\"prerollFrames\":" + std::to_string(depth) + "}");

    output->SetScheduledFrameCompletionCallback(&callback());
    if (output->BeginAudioPreroll() != S_OK) {
        output->DisableAudioOutput();
        output->DisableVideoOutput();
        return fail(7, "BeginAudioPreroll failed.");
    }
    {
        std::lock_guard<std::mutex> lock(gRun.mutex);
        for (Slot &slot : gRun.slots) {
            const HRESULT hr = scheduleSlot(slot, true);
            if (hr != S_OK) {
                gSink.line("{\"event\":\"scheduleFailed\",\"hr\":" + jsonString(hrString(hr)) + "}");
            }
        }
    }
    output->EndAudioPreroll();
    const double startAt = monoSeconds();
    const HRESULT started = output->StartScheduledPlayback(0, gRun.timeScale, 1.0);
    gSink.line("{\"event\":\"playbackStart\",\"hr\":" + jsonString(hrString(started)) + ",\"hostTime\":" + num(startAt) + "}");
    if (started != S_OK) {
        gRun.stopping = true;
        output->SetScheduledFrameCompletionCallback(nullptr);
        output->DisableAudioOutput();
        output->DisableVideoOutput();
        return fail(7, "StartScheduledPlayback failed (HRESULT " + hrString(started) + ").");
    }
    disarmWatchdog();

    if (options->end == DLK_PROBE_END_WAIT_FOR_KILL) {
        gSink.line("{\"event\":\"waitForKill\",\"hostTime\":" + num(monoSeconds()) + "}");
        for (;;) sleepSeconds(3600);
    }

    const double runUntil = startAt + options->seconds;
    for (double now = monoSeconds(); now < runUntil; now = monoSeconds()) {
        sleepSeconds(runUntil - now > 0.05 ? 0.05 : runUntil - now);
    }

    if (options->end == DLK_PROBE_END_EXIT) {
        gSink.line("{\"event\":\"ending\",\"how\":\"exit\",\"hostTime\":" + num(monoSeconds()) + "}");
        _exit(0);  // while frames are scheduled; nothing is stopped or released
    }

    // Orderly quit.
    armWatchdog(20, "mkwall-probe-output: stopping did not finish in 20 s (the driver did not answer)");
    gSink.line("{\"event\":\"ending\",\"how\":\"quit\",\"hostTime\":" + num(monoSeconds()) + "}");
    gRun.stopping = true;
    BMDTimeValue actualStop = 0;
    const HRESULT stopped = output->StopScheduledPlayback(0, &actualStop, gRun.timeScale);
    output->SetScheduledFrameCompletionCallback(nullptr);
    output->DisableAudioOutput();
    const HRESULT disabled = output->DisableVideoOutput();
    {
        std::lock_guard<std::mutex> lock(gRun.mutex);
        for (Slot &slot : gRun.slots) { slot.frame->Release(); slot.frame = nullptr; }
        gRun.slots.clear();
    }
    displayMode.reset();
    output.reset();
    gSink.line(readConfig(config.get(), "beforeRelease"));
    config.reset();  // the held changes end here; the card's stored setting is what it was
    gSink.line("{\"event\":\"ended\",\"how\":\"quit\",\"stopHr\":" + jsonString(hrString(stopped)) + ",\"disableHr\":" +
               jsonString(hrString(disabled)) + ",\"hostTime\":" + num(monoSeconds()) + "}");
    disarmWatchdog();
    return 0;
}

// Self-test helper (no device): calls the registered fill callback from a foreign thread, as the DeckLink thread does.
extern "C" int DLKProbeOutputSelfTestFill(DLKProbeFillFunc fill, void *context) {
    const int32_t width = 1920, height = 1080, rowBytes = width * 4;
    std::vector<uint8_t> buffer(static_cast<size_t>(rowBytes) * height, 0);
    std::thread worker([&] {
        fill(context, 1, 1, buffer.data(), width, height, rowBytes, 0x42475241u /* 'BGRA' */);
        fill(context, 2, 0, buffer.data(), width, height, rowBytes, 0x42475241u);
    });
    worker.join();
    return 0;
}

extern "C" uint32_t DLKProbeOutputDepth(int64_t minimumPrerollFrames) {
    const int64_t floor = gScheduleMutation.load() == 1 ? 2 : 3;  // the kit's rule: at least 3 frames even when the device says 1
    return static_cast<uint32_t>(minimumPrerollFrames < floor ? floor : minimumPrerollFrames);
}

extern "C" int64_t DLKProbeOutputRetime(int64_t next, int64_t frameDuration, int32_t depth, int32_t late, int32_t streamTimeRead,
                                        int64_t streamTime) {
    if (late == 0 || frameDuration <= 0 || gScheduleMutation.load() == 2) return next;
    if (streamTimeRead == 0) return next + frameDuration;  // the clock could not be read: skip one frame to catch up
    const int64_t wanted = (streamTime / frameDuration + depth) * frameDuration;
    return next < wanted ? wanted : next;
}

extern "C" void DLKProbeOutputSetMutation(int32_t mutation) { gScheduleMutation.store(mutation); }
