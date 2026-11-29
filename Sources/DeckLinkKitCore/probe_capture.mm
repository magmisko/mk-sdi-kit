// Capture probe core of the M0 loopback experiments (T06, docs/briefs/T06-loopback-probes.md).
//
// Opens ONE input device, chosen by PersistentID (never by name or index), holds its IDeckLinkConfiguration for the input
// connector (set on the held object, read back, never stored in the Desktop Video preferences), enables video input with
// format detection and writes one JSON line per frame to a file:
//   {"event":"frame","hostTime":s,"hardwareTimeUs":n,"noInputSource":b,"detectedMode":"Hp50","width":w,"height":h,
//    "marker":n|null,"patches":[[a,b,c],...]|null}
// plus pid / config / format / ready / end events. The marker and the patches are read by a callback supplied by the Swift
// CLI (it owns the marker code of the app); a frame flagged "no input source" is not analysed (marker null, patches null).
//
// Refuses to start when MK Studio is running or the device reports capture busy; a setup that stalls is cut off by the
// watchdog with a message. Run it by hand, at the card (a loopback cable from an output helps).

#include "probe_capture.h"

#include "probe_common.hpp"
#include "probe_rearm.hpp"

#include <sys/stat.h>

#include <cerrno>

#include <atomic>
#include <condition_variable>
#include <memory>
#include <string>
#include <thread>
#include <vector>

using namespace mkprobe;

namespace {

const char *kProbe = "mkwall-probe-capture";
Sink gSink;

std::string hrString(HRESULT hr) { return hex32(static_cast<uint32_t>(hr)); }

struct Capture {
    IDeckLinkInput *input = nullptr;
    DLKProbeAnalyseFunc analyse = nullptr;
    void *context = nullptr;
    uint32_t pixelFormat = 0;
    std::atomic<uint32_t> activeMode{0};
    std::atomic<bool> stopping{false};
    std::mutex reconfigure;
    // T41: the re-arm. `rearming` makes a format change in flight return at once while the input is being cycled.
    std::atomic<bool> rearming{false};
    std::unique_ptr<Rearmer> rearmer;
    IDeckLinkConfiguration *config = nullptr;
    int64_t wantedConnection = 0;
    uint64_t frames = 0;
    // T33 audio: the burst and flash detectors. Callback thread only.
    bool audio = false;
    bool previousWasFlash = false;
    int64_t quietSamples = 1 << 30;
    bool flashKnown = false, onsetKnown = false;
    int64_t flashSample = 0, onsetSample = 0, frameSamples = 0;
    uint64_t pairs = 0;
};

Capture gCapture;

// A white flash frame: a 5 x 5 grid of luma samples, all above 200 (video-range white is 235). 2vuy and BGRA only.
bool looksWhite(const void *bytes, int32_t width, int32_t height, int32_t rowBytes, uint32_t pixelFormat) {
    const uint8_t *base = static_cast<const uint8_t *>(bytes);
    for (int gy = 1; gy <= 5; gy++) {
        for (int gx = 1; gx <= 5; gx++) {
            const int x = width * gx / 6, y = height * gy / 6;
            const uint8_t *row = base + static_cast<size_t>(y) * rowBytes;
            int luma = 0;
            if (pixelFormat == 0x32767579u) {  // '2vuy': Cb Y0 Cr Y1
                luma = row[(x / 2) * 4 + (x % 2) * 2 + 1];
            } else if (pixelFormat == 0x42475241u) {  // 'BGRA'
                luma = (row[x * 4] + row[x * 4 + 1] + row[x * 4 + 2]) / 3;
            } else {
                return false;
            }
            if (luma <= 200) return false;
        }
    }
    return true;
}

// Pairs a flash with the burst onset nearest to it (within half a second) and logs the offset.
void reportPairIfComplete() {
    if (!gCapture.flashKnown || !gCapture.onsetKnown) return;
    const int64_t offset = gCapture.onsetSample - gCapture.flashSample;
    if (offset > 24000 || offset < -24000) {
        // not the same second: drop the older of the two
        if (gCapture.flashSample < gCapture.onsetSample) gCapture.flashKnown = false; else gCapture.onsetKnown = false;
        return;
    }
    const double frames = gCapture.frameSamples > 0 ? static_cast<double>(offset) / static_cast<double>(gCapture.frameSamples) : 0.0;
    gSink.line("{\"event\":\"avOffset\",\"hostTime\":" + num(monoSeconds()) + ",\"flashSample\":" + std::to_string(gCapture.flashSample) +
               ",\"onsetSample\":" + std::to_string(gCapture.onsetSample) + ",\"offsetSamples\":" + std::to_string(offset) +
               ",\"offsetMs\":" + num(static_cast<double>(offset) / 48.0) + ",\"offsetFrames\":" + num(frames) + "}");
    gCapture.pairs++;
    gCapture.flashKnown = false;
    gCapture.onsetKnown = false;
}
// T37: raw frame dump. The DeckLink callback only retains the frame and puts the pointer into a small preallocated queue;
// a writer thread reads the bytes and writes `frame-<seq>.raw` plus a JSON sidecar. A full queue skips the dump and counts it.
struct DumpItem {
    IDeckLinkVideoInputFrame *frame = nullptr;  // retained by the callback, released by the writer
    const uint8_t *testBytes = nullptr;         // self-test only (no device)
    uint64_t seq = 0;
    int32_t width = 0, height = 0, rowBytes = 0;
    uint32_t pixelFormat = 0;
    double hostTime = 0;
    uint32_t mode = 0;
    int32_t marker = -1;
};

class DumpWriter {
public:
    static constexpr int kSlots = 4;

    DumpWriter(std::string dir, int every, int maxFrames, bool writeInCallbackForControl = false)
        : dir_(std::move(dir)), every_(every > 0 ? every : 50), max_(maxFrames > 0 ? maxFrames : 10),
          inline_(writeInCallbackForControl) {
        if (!inline_) thread_ = std::thread([this] { run(); });
    }
    ~DumpWriter() { finish(); }

    bool wants(uint64_t seq) const { return accepted_.load() < max_ && seq % static_cast<uint64_t>(every_) == 0; }

    // Called on the DeckLink thread. Never touches the file system (except in the deliberate control mode).
    void offer(const DumpItem &item) {
        if (inline_) {
            accepted_++;
            process(item);
            return;
        }
        if (item.frame != nullptr) item.frame->AddRef();
        bool queued = false;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (count_ < kSlots) {
                slots_[(head_ + count_) % kSlots] = item;
                count_++;
                queued = true;
            }
        }
        if (queued) {
            accepted_++;
            wake_.notify_one();
        } else {
            skipped_++;
            if (item.frame != nullptr) item.frame->Release();
        }
    }

    // Writes what is queued, then stops the thread.
    void finish() {
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (quit_) return;
            quit_ = true;
        }
        wake_.notify_all();
        if (thread_.joinable()) thread_.join();
    }

    int written() const { return written_.load(); }
    int skipped() const { return skipped_.load(); }
    int failed() const { return failed_.load(); }
    std::thread::id lastWriteThread() {
        std::lock_guard<std::mutex> lock(mutex_);
        return lastWriteThread_;
    }

private:
    void run() {
        for (;;) {
            DumpItem item;
            {
                std::unique_lock<std::mutex> lock(mutex_);
                wake_.wait(lock, [this] { return count_ > 0 || quit_; });
                if (count_ == 0) return;
                item = slots_[head_];
                head_ = (head_ + 1) % kSlots;
                count_--;
            }
            process(item);
            if (item.frame != nullptr) item.frame->Release();
        }
    }

    void process(const DumpItem &item) {
        {
            std::lock_guard<std::mutex> lock(mutex_);
            lastWriteThread_ = std::this_thread::get_id();
        }
        char name[48];
        snprintf(name, sizeof name, "frame-%06llu", static_cast<unsigned long long>(item.seq));
        const std::string rawPath = dir_ + "/" + name + ".raw";
        const size_t size = static_cast<size_t>(item.rowBytes) * static_cast<size_t>(item.height);
        bool ok = false;
        const uint8_t *bytes = item.testBytes;
        IDeckLinkVideoBuffer *buffer = nullptr;
        bool accessing = false;
        if (bytes == nullptr && item.frame != nullptr &&
            item.frame->QueryInterface(IID_IDeckLinkVideoBuffer, reinterpret_cast<void **>(&buffer)) == S_OK && buffer != nullptr) {
            void *raw = nullptr;
            if (buffer->StartAccess(bmdBufferAccessRead) == S_OK) {
                accessing = true;
                if (buffer->GetBytes(&raw) == S_OK) bytes = static_cast<const uint8_t *>(raw);
            }
        }
        if (bytes != nullptr) {
            FILE *f = fopen(rawPath.c_str(), "wb");
            if (f != nullptr) {
                ok = fwrite(bytes, 1, size, f) == size;
                ok = (fclose(f) == 0) && ok;
            }
        }
        if (accessing) buffer->EndAccess(bmdBufferAccessRead);
        if (buffer != nullptr) buffer->Release();
        if (ok) {
            const std::string side = "{\"seq\":" + std::to_string(item.seq) + ",\"file\":" + jsonString(std::string(name) + ".raw") +
                                     ",\"width\":" + std::to_string(item.width) + ",\"height\":" + std::to_string(item.height) +
                                     ",\"rowBytes\":" + std::to_string(item.rowBytes) +
                                     ",\"pixelFormat\":" + jsonString(fourCC(item.pixelFormat)) +
                                     ",\"detectedMode\":" + jsonString(fourCC(item.mode)) +
                                     ",\"marker\":" + (item.marker >= 0 ? std::to_string(item.marker) : std::string("null")) +
                                     ",\"hostTime\":" + num(item.hostTime) + "}\n";
            FILE *f = fopen((dir_ + "/" + name + ".json").c_str(), "wb");
            if (f != nullptr) {
                ok = fwrite(side.data(), 1, side.size(), f) == side.size();
                ok = (fclose(f) == 0) && ok;
            } else {
                ok = false;
            }
        }
        if (ok) written_++; else failed_++;
    }

    const std::string dir_;
    const int every_, max_;
    const bool inline_;
    std::mutex mutex_;
    std::condition_variable wake_;
    DumpItem slots_[kSlots];
    int head_ = 0, count_ = 0;
    bool quit_ = false;
    std::thread::id lastWriteThread_;
    std::atomic<int> accepted_{0}, written_{0}, skipped_{0}, failed_{0};
    std::thread thread_;
};

DumpWriter *gDump = nullptr;

class InputCallback : public IDeckLinkInputCallback {
public:
    HRESULT VideoInputFormatChanged(BMDVideoInputFormatChangedEvents events, IDeckLinkDisplayMode *mode,
                                    BMDDetectedVideoInputFormatFlags detected) override {
        if (gCapture.stopping.load() || gCapture.rearming.load() || mode == nullptr || gCapture.input == nullptr) return S_OK;
        if ((events & (bmdVideoInputDisplayModeChanged | bmdVideoInputColorspaceChanged)) == 0) return S_OK;
        std::lock_guard<std::mutex> lock(gCapture.reconfigure);
        const uint32_t next = mode->GetDisplayMode();
        // The pixel format stays what was asked for. A restart with an unchanged mode costs a frame (MK Studio measured
        // half the frames lost to such restarts), so an identical mode is not restarted.
        if (next == gCapture.activeMode.load()) return S_OK;
        const double at = monoSeconds();
        HRESULT hr = gCapture.input->PauseStreams();
        if (hr == S_OK) hr = gCapture.input->EnableVideoInput(next, gCapture.pixelFormat, bmdVideoInputEnableFormatDetection);
        if (hr == S_OK) {
            gCapture.input->FlushStreams();
            hr = gCapture.input->StartStreams();
        }
        if (hr == S_OK) gCapture.activeMode = next;
        gSink.line("{\"event\":\"format\",\"hostTime\":" + num(at) + ",\"mode\":" + jsonString(fourCC(next)) +
                   ",\"detectedFlags\":" + std::to_string(detected) + ",\"restartHr\":" + jsonString(hrString(hr)) + "}");
        return S_OK;
    }

    HRESULT VideoInputFrameArrived(IDeckLinkVideoInputFrame *frame, IDeckLinkAudioInputPacket *audioPacket) override {
        if (frame == nullptr || gCapture.stopping.load()) return S_OK;
        const double now = monoSeconds();
        const bool noInput = (frame->GetFlags() & bmdFrameHasNoInputSource) != 0;
        if (gCapture.rearmer) gCapture.rearmer->policy().frame(!noInput, now);
        BMDTimeValue hardwareTime = 0, hardwareDuration = 0;
        frame->GetHardwareReferenceTimestamp(1000000, &hardwareTime, &hardwareDuration);
        const int32_t width = static_cast<int32_t>(frame->GetWidth());
        const int32_t height = static_cast<int32_t>(frame->GetHeight());
        const int32_t rowBytes = static_cast<int32_t>(frame->GetRowBytes());

        int32_t marker = -1;
        int32_t patches[DLK_PROBE_MAX_PATCHES * 3] = {0};
        int patchCount = 0;
        bool analysed = false;
        bool flash = false;
        if (!noInput) {
            IDeckLinkVideoBuffer *buffer = nullptr;
            void *bytes = nullptr;
            if (frame->QueryInterface(IID_IDeckLinkVideoBuffer, reinterpret_cast<void **>(&buffer)) == S_OK && buffer != nullptr) {
                if (buffer->StartAccess(bmdBufferAccessRead) == S_OK) {
                    if (buffer->GetBytes(&bytes) == S_OK && bytes != nullptr) {
                        patchCount = gCapture.analyse(gCapture.context, bytes, width, height, rowBytes, frame->GetPixelFormat(), &marker, patches);
                        analysed = true;
                        if (gCapture.audio) flash = looksWhite(bytes, width, height, rowBytes, frame->GetPixelFormat());
                    }
                    buffer->EndAccess(bmdBufferAccessRead);
                }
                buffer->Release();
            }
        }

        std::string s = "{\"event\":\"frame\",\"hostTime\":" + num(now) + ",\"hardwareTimeUs\":" + std::to_string(hardwareTime) +
                        ",\"noInputSource\":" + (noInput ? "true" : "false") +
                        ",\"detectedMode\":" + jsonString(fourCC(gCapture.activeMode.load())) +
                        ",\"width\":" + std::to_string(width) + ",\"height\":" + std::to_string(height) +
                        ",\"marker\":" + (analysed && marker >= 0 ? std::to_string(marker) : std::string("null")) + ",\"patches\":";
        if (analysed && patchCount > 0) {
            s += "[";
            for (int p = 0; p < patchCount && p < DLK_PROBE_MAX_PATCHES; p++) {
                if (p) s += ",";
                s += "[" + std::to_string(patches[p * 3]) + "," + std::to_string(patches[p * 3 + 1]) + "," + std::to_string(patches[p * 3 + 2]) + "]";
            }
            s += "]";
        } else {
            s += "null";
        }
        s += "}";
        gSink.line(s);
        if (gDump != nullptr && !noInput && analysed && gDump->wants(gCapture.frames)) {
            DumpItem item;
            item.frame = frame;
            item.seq = gCapture.frames;
            item.width = width;
            item.height = height;
            item.rowBytes = rowBytes;
            item.pixelFormat = frame->GetPixelFormat();
            item.hostTime = now;
            item.mode = gCapture.activeMode.load();
            item.marker = marker;
            gDump->offer(item);
        }
        gCapture.frames++;

        if (gCapture.audio) {
            // T33: the flash frame and the burst onset, both on the input's stream clock in 48 kHz samples.
            BMDTimeValue streamTime = 0, streamDuration = 0;
            frame->GetStreamTime(&streamTime, &streamDuration, 48000);
            gCapture.frameSamples = streamDuration;
            if (flash && !gCapture.previousWasFlash) {
                gCapture.flashSample = streamTime;
                gCapture.flashKnown = true;
                reportPairIfComplete();
            }
            gCapture.previousWasFlash = flash;
            if (audioPacket != nullptr) {
                void *data = nullptr;
                BMDTimeValue packetTime = 0;
                const long count = audioPacket->GetSampleFrameCount();
                if (audioPacket->GetBytes(&data) == S_OK && data != nullptr && audioPacket->GetPacketTime(&packetTime, 48000) == S_OK) {
                    const int32_t *samples = static_cast<const int32_t *>(data);
                    for (long i = 0; i < count; i++) {
                        const int64_t value = samples[i * 2];  // channel 0 of 2
                        const int64_t magnitude = value < 0 ? -value : value;
                        if (magnitude > 1073741824LL) {  // 0.5 of full scale
                            if (gCapture.quietSamples >= 4800) {  // 100 ms of the quiet tone before it: an onset
                                gCapture.onsetSample = packetTime + i;
                                gCapture.onsetKnown = true;
                                reportPairIfComplete();
                            }
                            gCapture.quietSamples = 0;
                        } else {
                            gCapture.quietSamples++;
                        }
                    }
                }
            }
        }
        return S_OK;
    }

    HRESULT QueryInterface(REFIID, LPVOID *ppv) override { *ppv = nullptr; return E_NOINTERFACE; }
    ULONG AddRef() override { return 1; }
    ULONG Release() override { return 1; }
};

// Process-lifetime: the SDK may still call a callback after it is cleared.
InputCallback &callback() {
    static InputCallback *instance = new InputCallback;
    return *instance;
}

// The re-arm on the real input (T41): the four steps of probe_rearm.hpp, in order. Main thread only.
class LiveRearmOps : public RearmOps {
public:
    int32_t disable() override {
        gCapture.input->StopStreams();
        if (gCapture.audio) gCapture.input->DisableAudioInput();
        return static_cast<int32_t>(gCapture.input->DisableVideoInput());
    }
    int32_t setConnector() override {
        if (gCapture.config == nullptr) return static_cast<int32_t>(E_FAIL);
        return static_cast<int32_t>(gCapture.config->SetInt(bmdDeckLinkConfigVideoInputConnection, gCapture.wantedConnection));
    }
    int32_t enable() override {
        HRESULT hr = gCapture.input->EnableVideoInput(gCapture.activeMode.load(), gCapture.pixelFormat, bmdVideoInputEnableFormatDetection);
        if (hr == S_OK && gCapture.audio) hr = gCapture.input->EnableAudioInput(bmdAudioSampleRate48kHz, bmdAudioSampleType32bitInteger, 2);
        return static_cast<int32_t>(hr);
    }
    int32_t start() override {
        gCapture.input->SetCallback(&callback());
        return static_cast<int32_t>(gCapture.input->StartStreams());
    }
};

std::string rearmLine(const RearmReport &r, double at) {
    return "{\"event\":\"rearm\",\"hostTime\":" + num(at) + ",\"count\":" + std::to_string(r.count) +
           ",\"waitedSeconds\":" + num(r.waitedSeconds) + ",\"nextWaitSeconds\":" + num(r.nextWaitSeconds) +
           ",\"disableHr\":" + jsonString(hrString(r.disableHr)) + ",\"setHr\":" + jsonString(hrString(r.setHr)) +
           ",\"enableHr\":" + jsonString(hrString(r.enableHr)) + ",\"startHr\":" + jsonString(hrString(r.startHr)) + "}";
}

void sleepSeconds(double seconds) {
    struct timespec ts;
    ts.tv_sec = static_cast<time_t>(seconds);
    ts.tv_nsec = static_cast<long>((seconds - static_cast<double>(ts.tv_sec)) * 1e9);
    nanosleep(&ts, nullptr);
}

std::string connectionName(int64_t v) {
    if (v == bmdVideoConnectionSDI) return "sdi";
    if (v == bmdVideoConnectionHDMI) return "hdmi";
    return "0x" + hex32(static_cast<uint32_t>(v)).substr(2);
}

}  // namespace

extern "C" int DLKProbeCaptureRun(const DLKProbeCaptureOptions *options, DLKProbeAnalyseFunc analyse, void *context) {
    FILE *file = options->outPath != nullptr ? fopen(options->outPath, "w") : nullptr;
    if (file == nullptr) {
        errorLine(kProbe, std::string("cannot write the output file: ") + (options->outPath ? options->outPath : "(none)"));
        return 7;
    }
    gSink.open(file, true);
    gSink.line("{\"event\":\"pid\",\"role\":\"capture\",\"pid\":" + std::to_string(getpid()) + ",\"hostTime\":" + num(monoSeconds()) + "}");
    const auto fail = [&](int status, const std::string &message) {
        gSink.line("{\"event\":\"error\",\"status\":" + std::to_string(status) + ",\"message\":" + jsonString(message) +
                   ",\"hostTime\":" + num(monoSeconds()) + "}");
        errorLine(kProbe, message);
        gSink.close();
        return status;
    };

    char persistent[24];
    snprintf(persistent, sizeof persistent, "0x%llX", static_cast<unsigned long long>(options->persistentID));
    gSink.line("{\"event\":\"options\",\"device\":" + jsonString(persistent) + ",\"connection\":" + jsonString(options->connection == 2 ? "hdmi" : "sdi") +
               ",\"pixel\":" + jsonString(fourCC(options->pixelFormat)) + ",\"initialMode\":" + jsonString(fourCC(options->initialMode)) +
               ",\"seconds\":" + num(options->seconds) + "}");

    armWatchdog(30, "mkwall-probe-capture: setup did not finish in 30 s (the driver did not answer); nothing is left running");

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
    Com<IDeckLinkInput> input;
    if (!queryInterface(device.get(), IID_IDeckLinkInput, input)) {
        return fail(6, std::string("the device ") + persistent + " has no input side.");
    }
    const int64_t busy = busyState(device.get());
    gSink.line("{\"event\":\"busy\",\"state\":" + std::to_string(busy) + ",\"hostTime\":" + num(monoSeconds()) + "}");
    if (busy > 0 && (busy & bmdDeviceCaptureBusy) != 0) {
        return fail(5, std::string("the device ") + persistent + " is busy (another process is capturing on it). Nothing was changed.");
    }

    // The held configuration: the connector lives on this object only.
    Com<IDeckLinkConfiguration> config;
    if (!queryInterface(device.get(), IID_IDeckLinkConfiguration, config)) {
        return fail(7, "the device does not offer IDeckLinkConfiguration.");
    }
    {
        int64_t stored = 0;
        const HRESULT hrStored = config->GetInt(bmdDeckLinkConfigVideoInputConnection, &stored);
        const int64_t wanted = options->connection == 2 ? bmdVideoConnectionHDMI : bmdVideoConnectionSDI;
        const HRESULT hrSet = config->SetInt(bmdDeckLinkConfigVideoInputConnection, wanted);
        int64_t readBack = 0;
        const HRESULT hrRead = config->GetInt(bmdDeckLinkConfigVideoInputConnection, &readBack);
        gSink.line("{\"event\":\"config\",\"hostTime\":" + num(monoSeconds()) +
                   ",\"storedConnection\":" + (hrStored == S_OK ? jsonString(connectionName(stored)) : std::string("null")) +
                   ",\"requested\":" + jsonString(connectionName(wanted)) + ",\"setHr\":" + jsonString(hrString(hrSet)) +
                   ",\"connection\":" + (hrRead == S_OK ? jsonString(connectionName(readBack)) : std::string("null")) + "}");
    }

    DumpWriter *dump = nullptr;
    if (options->dumpDir != nullptr && options->dumpDir[0] != 0) {
        if (mkdir(options->dumpDir, 0755) != 0 && errno != EEXIST) {
            return fail(7, std::string("cannot create the dump folder: ") + options->dumpDir);
        }
        dump = new DumpWriter(options->dumpDir, options->dumpEvery, options->dumpMax);
        gDump = dump;
        gSink.line("{\"event\":\"dumpOptions\",\"dir\":" + jsonString(options->dumpDir) + ",\"every\":" +
                   std::to_string(options->dumpEvery > 0 ? options->dumpEvery : 50) + ",\"max\":" +
                   std::to_string(options->dumpMax > 0 ? options->dumpMax : 10) + "}");
    }

    gCapture.input = input.get();
    gCapture.config = config.get();
    gCapture.wantedConnection = options->connection == 2 ? bmdVideoConnectionHDMI : bmdVideoConnectionSDI;
    gCapture.rearmer = std::make_unique<Rearmer>(options->noRearm == 0);
    gCapture.analyse = analyse;
    gCapture.context = context;
    gCapture.pixelFormat = options->pixelFormat;
    gCapture.activeMode = options->initialMode;

    gCapture.audio = options->audio != 0 && (options->pixelFormat == 0x32767579u || options->pixelFormat == 0x42475241u);
    if (options->audio != 0 && !gCapture.audio) {
        return fail(7, "--audio needs 2vuy or BGRA frames (the flash frame is found by its luma).");
    }

    HRESULT hr = input->EnableVideoInput(options->initialMode, options->pixelFormat, bmdVideoInputEnableFormatDetection);
    gSink.line("{\"event\":\"enableVideoInput\",\"hr\":" + jsonString(hrString(hr)) + ",\"mode\":" + jsonString(fourCC(options->initialMode)) + "}");
    if (hr != S_OK) {
        return fail(6, "EnableVideoInput refused (HRESULT " + hrString(hr) + "). Nothing is capturing.");
    }
    if (gCapture.audio) {
        hr = input->EnableAudioInput(bmdAudioSampleRate48kHz, bmdAudioSampleType32bitInteger, 2);
        gSink.line("{\"event\":\"enableAudioInput\",\"hr\":" + jsonString(hrString(hr)) + "}");
        if (hr != S_OK) {
            input->DisableVideoInput();
            return fail(6, "EnableAudioInput refused (HRESULT " + hrString(hr) + "). Nothing is capturing.");
        }
    }
    input->SetCallback(&callback());
    hr = input->StartStreams();
    if (hr != S_OK) {
        input->SetCallback(nullptr);
        if (gCapture.audio) input->DisableAudioInput();
        input->DisableVideoInput();
        return fail(7, "StartStreams failed (HRESULT " + hrString(hr) + ").");
    }
    disarmWatchdog();
    const double startedAt = monoSeconds();
    gCapture.rearmer->policy().enabled(startedAt);
    gSink.line("{\"event\":\"ready\",\"hostTime\":" + num(startedAt) + "}");

    const double runUntil = startedAt + options->seconds;
    LiveRearmOps liveOps;
    for (double now = monoSeconds(); now < runUntil; now = monoSeconds()) {
        sleepSeconds(runUntil - now > 0.05 ? 0.05 : runUntil - now);
        if (options->noRearm == 0 && gCapture.rearmer->policy().due(monoSeconds())) {
            // A format change in flight finishes first; new ones return at once while the input is cycled.
            gCapture.rearming = true;
            { std::lock_guard<std::mutex> lock(gCapture.reconfigure); }
            RearmReport report;
            const double at = monoSeconds();
            if (gCapture.rearmer->step(at, liveOps, report)) gSink.line(rearmLine(report, at));
            gCapture.rearming = false;
        }
    }

    armWatchdog(20, "mkwall-probe-capture: stopping did not finish in 20 s (the driver did not answer)");
    gCapture.stopping = true;
    input->StopStreams();
    input->SetCallback(nullptr);
    std::string dumpSummary;
    if (dump != nullptr) {
        gDump = nullptr;  // the callback is cleared; the writer drains its queue and releases the frames
        dump->finish();
        dumpSummary = ",\"dumpsWritten\":" + std::to_string(dump->written()) + ",\"dumpsSkipped\":" + std::to_string(dump->skipped()) +
                      ",\"dumpsFailed\":" + std::to_string(dump->failed());
        delete dump;
    }
    if (gCapture.audio) input->DisableAudioInput();
    input->DisableVideoInput();
    gSink.line("{\"event\":\"end\",\"hostTime\":" + num(monoSeconds()) + ",\"frames\":" + std::to_string(gCapture.frames) +
               ",\"avPairs\":" + std::to_string(gCapture.pairs) + dumpSummary + "}");
    gCapture.input = nullptr;
    gCapture.config = nullptr;
    input.reset();
    config.reset();  // the held connector change ends here
    gSink.close();
    disarmWatchdog();
    return 0;
}

// Self-test helper (no device): calls the registered analyse callback from a foreign thread, as the DeckLink thread does.
extern "C" int DLKProbeCaptureSelfTestAnalyse(DLKProbeAnalyseFunc analyse, void *context) {
    const int32_t width = 1920, height = 1080, rowBytes = width * 4;
    std::vector<uint8_t> buffer(static_cast<size_t>(rowBytes) * height, 0);
    std::thread worker([&] {
        int32_t marker = 0;
        int32_t patches[DLK_PROBE_MAX_PATCHES * 3] = {0};
        analyse(context, buffer.data(), width, height, rowBytes, 0x42475241u /* 'BGRA' */, &marker, patches);
    });
    worker.join();
    return 0;
}

// Self-test helper (no device): a "callback" thread offers fake frames to a DumpWriter; the result says where the files were
// written. 0 = written on another thread (the rule), 1 = written on the callback thread, 2 = files missing or empty.
// `writeInCallback` is the deliberate fault of the NEGATIVE CONTROL.
extern "C" int DLKProbeCaptureSelfTestDump(const char *dir, int writeInCallback) {
    if (dir == nullptr || (mkdir(dir, 0755) != 0 && errno != EEXIST)) return 2;
    const int32_t width = 8, height = 4, rowBytes = width * 4;
    std::vector<uint8_t> buffer(static_cast<size_t>(rowBytes) * height, 0x5A);
    std::thread::id callbackThread;
    DumpWriter writer(dir, 1, 3, writeInCallback != 0);
    std::thread worker([&] {
        callbackThread = std::this_thread::get_id();
        for (uint64_t seq = 0; seq < 3; seq++) {
            DumpItem item;
            item.testBytes = buffer.data();
            item.seq = seq;
            item.width = width;
            item.height = height;
            item.rowBytes = rowBytes;
            item.pixelFormat = 0x42475241u;
            item.mode = 0x48703530u;
            if (writer.wants(seq)) writer.offer(item);
        }
    });
    worker.join();
    writer.finish();
    if (writer.written() != 3) return 2;
    if (writer.lastWriteThread() == callbackThread) return 1;
    return 0;
}

// Self-test helper (no device, T41): the probe's real `Rearmer` driven on a fake clock with a fake input that never locks until it
// is enabled again; after a re-arm it locks 0.5 s later. `rearmOff` is the NEGATIVE CONTROL (no re-arm: it never locks).
namespace {
class FakeRearmOps : public RearmOps {
public:
    std::string order;
    double now = 0, lockAt = -1;
    int enables = 0;
    int32_t disable() override { order += 'D'; return 0; }
    int32_t setConnector() override { order += 'S'; return 0; }
    int32_t enable() override { order += 'E'; enables++; lockAt = now + 0.5; return 0; }
    int32_t start() override { order += 'T'; return 0; }
};
}  // namespace

extern "C" int DLKProbeCaptureSelfTestRearm(int rearmOff, DLKProbeRearmSelfTest *out) {
    if (out == nullptr) return 1;
    Rearmer rearmer(rearmOff == 0);
    FakeRearmOps ops;
    *out = DLKProbeRearmSelfTest{0, 0, -1, -1, 0, 0};
    rearmer.policy().enabled(0);
    bool signal = false;
    for (int i = 0; i <= 1000; i++) {  // 20 s in steps of 20 ms
        ops.now = i * 0.02;
        signal = ops.lockAt >= 0 && ops.now >= ops.lockAt;
        if (signal && out->lockedAtSeconds < 0) out->lockedAtSeconds = ops.now;
        rearmer.policy().frame(signal, ops.now);
        RearmReport report;
        if (rearmer.step(ops.now, ops, report)) {
            if (out->firstRearmAtSeconds < 0) {
                out->firstRearmAtSeconds = ops.now;
                out->secondWaitSeconds = report.nextWaitSeconds;
            }
        }
    }
    out->rearms = rearmer.count();
    out->locked = signal ? 1 : 0;
    std::string expected;
    for (int i = 0; i < rearmer.count(); i++) expected += "DSET";
    out->stepsInOrder = ops.order == expected ? 1 : 0;
    return 0;
}
