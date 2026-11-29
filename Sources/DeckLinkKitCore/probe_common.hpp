// Shared helpers of the two M0 loopback probes (T06): COM ownership, the JSON-lines sink, the clock, finding a device by
// PersistentID, the busy / MK Studio refusals and the setup watchdog. Internal to DeckLinkKitCore (not in include/).
//
// RULES THAT THIS FILE HELPS KEEP (see docs/briefs/T06-loopback-probes.md):
//  - a device is chosen by PersistentID only, never by name or index;
//  - a configuration change lives only on a held IDeckLinkConfiguration and is read back; nothing is written to the
//    Desktop Video preferences, and no profile is touched;
//  - setup that does not finish is cut off by the watchdog with a clear message, never a hang.

#ifndef DLK_PROBE_COMMON_HPP
#define DLK_PROBE_COMMON_HPP

#include "DeckLinkAPI.h"
#include "DeckLinkAPIConfiguration.h"

#include <CoreFoundation/CoreFoundation.h>

#include <signal.h>
#include <time.h>
#include <unistd.h>

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>

namespace mkprobe {

template <class T>
class Com {
public:
    Com() = default;
    explicit Com(T *adopted) : p_(adopted) {}  // takes over the +1 reference a call handed back
    Com(const Com &) = delete;
    Com &operator=(const Com &) = delete;
    Com(Com &&other) noexcept : p_(other.p_) { other.p_ = nullptr; }
    Com &operator=(Com &&other) noexcept {
        if (this != &other) { reset(); p_ = other.p_; other.p_ = nullptr; }
        return *this;
    }
    ~Com() { reset(); }
    void reset() { if (p_) { p_->Release(); p_ = nullptr; } }
    T *get() const { return p_; }
    T *operator->() const { return p_; }
    explicit operator bool() const { return p_ != nullptr; }

private:
    T *p_ = nullptr;
};

template <class T>
inline bool queryInterface(IUnknown *u, REFIID iid, Com<T> &dest) {
    T *raw = nullptr;
    HRESULT hr = u->QueryInterface(iid, reinterpret_cast<void **>(&raw));
    if (hr == S_OK && raw != nullptr) { dest = Com<T>(raw); return true; }
    if (raw != nullptr) raw->Release();
    return false;
}

// ---- clock ------------------------------------------------------------------------------------------------------

// Seconds on CLOCK_MONOTONIC_RAW: one clock for every process on this Mac, so a log line of the output probe and one of
// the capture probe (and python's time.clock_gettime(CLOCK_MONOTONIC_RAW) in the experiment script) can be compared.
inline double monoSeconds() {
    return static_cast<double>(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9;
}

// ---- strings ----------------------------------------------------------------------------------------------------

inline std::string hex32(uint32_t v) {
    char buf[16];
    snprintf(buf, sizeof buf, "0x%08X", v);
    return buf;
}

// Four printable ASCII characters ("Hp50", "2vuy"), else 0x........ .
inline std::string fourCC(uint32_t v) {
    char c[5] = {static_cast<char>(v >> 24), static_cast<char>(v >> 16), static_cast<char>(v >> 8), static_cast<char>(v), 0};
    for (int n = 0; n < 4; n++) {
        if (static_cast<unsigned char>(c[n]) < 0x20 || static_cast<unsigned char>(c[n]) > 0x7E) return hex32(v);
    }
    return c;
}

inline std::string jsonString(const std::string &s) {
    std::string out = "\"";
    for (unsigned char c : s) {
        switch (c) {
        case '"': out += "\\\""; break;
        case '\\': out += "\\\\"; break;
        case '\n': out += "\\n"; break;
        case '\r': out += "\\r"; break;
        case '\t': out += "\\t"; break;
        default:
            if (c < 0x20) { char b[8]; snprintf(b, sizeof b, "\\u%04x", c); out += b; }
            else out.push_back(static_cast<char>(c));
        }
    }
    out.push_back('"');
    return out;
}

inline std::string num(double v) {
    char buf[40];
    snprintf(buf, sizeof buf, "%.6f", v);
    return buf;
}

// ---- JSON-lines sink --------------------------------------------------------------------------------------------

// One line per event, flushed at once (a kill -9 must not lose the lines before it). Thread safe.
class Sink {
public:
    void open(FILE *file, bool owned) { file_ = file; owned_ = owned; }
    void line(const std::string &json) {
        std::lock_guard<std::mutex> lock(mutex_);
        if (!file_) return;
        fputs(json.c_str(), file_);
        fputc('\n', file_);
        fflush(file_);
    }
    void close() {
        std::lock_guard<std::mutex> lock(mutex_);
        if (file_ && owned_) fclose(file_);
        file_ = nullptr;
    }

private:
    std::mutex mutex_;
    FILE *file_ = nullptr;
    bool owned_ = false;
};

inline void errorLine(const char *probe, const std::string &message) {
    fprintf(stderr, "%s: %s\n", probe, message.c_str());
    fflush(stderr);
}

// ---- refusals ---------------------------------------------------------------------------------------------------

// MK Studio is running when `pgrep -x "MK Studio"` finds it. Only asks; never signals anything.
inline bool mkStudioRunning() {
    FILE *pipe = popen("/usr/bin/pgrep -x 'MK Studio' 2>/dev/null", "r");
    if (!pipe) return false;
    char buf[64];
    bool found = fgets(buf, sizeof buf, pipe) != nullptr;
    pclose(pipe);
    return found;
}

// ---- watchdog ---------------------------------------------------------------------------------------------------

inline const char *&watchdogMessage() {
    static const char *message = "setup did not finish in time";
    return message;
}

inline void watchdogHandler(int) {
    const char *message = watchdogMessage();
    (void)!write(2, message, strlen(message));
    (void)!write(2, "\n", 1);
    _exit(3);
}

// SIGALRM after `seconds` ends the process with exit status 3 and a message. alarm(0) disarms it.
inline void armWatchdog(unsigned seconds, const char *message) {
    watchdogMessage() = message;
    signal(SIGALRM, watchdogHandler);
    alarm(seconds);
}

inline void disarmWatchdog() { alarm(0); }

// ---- device lookup ----------------------------------------------------------------------------------------------

// The device whose PersistentID is `persistentID`, or an empty Com. The ONLY way a probe picks a device: the iterator
// is walked and every device is asked for its PersistentID; no name, no index, no "first device" is ever used.
inline Com<IDeckLink> findDeviceByPersistentID(int64_t persistentID) {
    IDeckLinkIterator *rawIterator = CreateDeckLinkIteratorInstance();
    Com<IDeckLinkIterator> iterator(rawIterator);
    if (!iterator) return Com<IDeckLink>();
    IDeckLink *raw = nullptr;
    while (iterator->Next(&raw) == S_OK && raw != nullptr) {
        Com<IDeckLink> device(raw);
        raw = nullptr;
        Com<IDeckLinkProfileAttributes> attributes;
        if (!queryInterface(device.get(), IID_IDeckLinkProfileAttributes, attributes)) continue;
        int64_t id = 0;
        if (attributes->GetInt(BMDDeckLinkPersistentID, &id) == S_OK && id == persistentID) return device;
    }
    return Com<IDeckLink>();
}

// Busy bits of the device (bmdDeviceCaptureBusy | bmdDevicePlaybackBusy | ...), or -1 when the status cannot be read.
inline int64_t busyState(IDeckLink *device) {
    Com<IDeckLinkStatus> status;
    if (!queryInterface(device, IID_IDeckLinkStatus, status)) return -1;
    int64_t value = 0;
    if (status->GetInt(bmdDeckLinkStatusBusy, &value) != S_OK) return -1;
    return value;
}

// ---- COM callback boilerplate -----------------------------------------------------------------------------------

inline bool sameIID(REFIID a, REFIID b) { return memcmp(&a, &b, sizeof(REFIID)) == 0; }

}  // namespace mkprobe

#endif /* DLK_PROBE_COMMON_HPP */
