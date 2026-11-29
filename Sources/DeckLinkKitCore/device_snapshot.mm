// Read-only capability snapshot of the attached DeckLink / UltraStudio devices (T05, docs/briefs/T05-device-dump.md).
//
// READ ONLY. The only calls made on a device are QueryInterface, iterator Next, GetModelName/GetDisplayName,
// the IDeckLinkProfileAttributes / IDeckLinkStatus / IDeckLinkConfiguration Get* methods, IDeckLinkProfile::IsActive,
// IDeckLinkInput/Output::GetDisplayModeIterator and DoesSupportVideoMode, and IDeckLinkDisplayMode getters.
// There is no setter, no Enable*, no Write*, no SetActive and no EDID byte read (scripts/verify.sh greps for that).
//
// COM lifetimes: every interface pointer that a call hands back (+1 reference) is adopted at once by `Com<T>`,
// whose destructor calls Release(). CFStrings are owned by `CFOwned`. A counter of live adopted objects is kept in
// debug builds and must be 0 when the snapshot is finished (reported on stderr otherwise).
//
// T38: DLKEngineDeviceSnapshotJSONWithOptions scopes a snapshot (output side only, skip devices that are busy, only some
// PersistentIDs). The calls each mode makes are listed in include/device_snapshot.h. The SDK calls that matter are counted
// (DLKSnapshotCallCounts) so that a check can prove that the daemon's refresh never reaches an input side.

#include "device_snapshot.h"

#include "DeckLinkAPI.h"
#include "DeckLinkAPIConfiguration.h"
#include "DeckLinkAPIVersion.h"
#include "device_snapshot_internal.hpp"

#include <CoreFoundation/CoreFoundation.h>
#include <sys/sysctl.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <map>
#include <string>
#include <utility>
#include <vector>

namespace {

// ---------------------------------------------------------------------------------------------------------------
// JSON value with sorted keys (std::map) and a 2-space writer.

struct J {
    enum Kind { Null, Bool, Int, Double, String, Array, Object };
    Kind kind = Null;
    bool b = false;
    int64_t i = 0;
    double d = 0;
    std::string s;
    std::vector<J> a;
    std::map<std::string, J> o;

    static J null() { return J(); }
    static J boolean(bool v) { J j; j.kind = Bool; j.b = v; return j; }
    static J integer(int64_t v) { J j; j.kind = Int; j.i = v; return j; }
    static J real(double v) { J j; j.kind = Double; j.d = v; return j; }
    static J str(std::string v) { J j; j.kind = String; j.s = std::move(v); return j; }
    static J array() { J j; j.kind = Array; return j; }
    static J object() { J j; j.kind = Object; return j; }

    J &set(const std::string &key, J value) { o[key] = std::move(value); return *this; }
    J &push(J value) { a.push_back(std::move(value)); return *this; }
};

void writeString(std::string &out, const std::string &s) {
    out.push_back('"');
    for (unsigned char c : s) {
        switch (c) {
        case '"': out += "\\\""; break;
        case '\\': out += "\\\\"; break;
        case '\n': out += "\\n"; break;
        case '\r': out += "\\r"; break;
        case '\t': out += "\\t"; break;
        default:
            if (c < 0x20) {
                char buf[8];
                snprintf(buf, sizeof buf, "\\u%04x", c);
                out += buf;
            } else {
                out.push_back(static_cast<char>(c));  // UTF-8 bytes pass through
            }
        }
    }
    out.push_back('"');
}

void writeJSON(std::string &out, const J &v, int depth) {
    auto indent = [&](int n) { out.append(static_cast<size_t>(n) * 2, ' '); };
    switch (v.kind) {
    case J::Null: out += "null"; break;
    case J::Bool: out += v.b ? "true" : "false"; break;
    case J::Int: out += std::to_string(v.i); break;
    case J::Double: {
        if (!std::isfinite(v.d)) { out += "null"; break; }
        char buf[40];
        snprintf(buf, sizeof buf, "%.17g", v.d);
        out += buf;
        break;
    }
    case J::String: writeString(out, v.s); break;
    case J::Array:
        if (v.a.empty()) { out += "[]"; break; }
        out += "[\n";
        for (size_t n = 0; n < v.a.size(); n++) {
            indent(depth + 1);
            writeJSON(out, v.a[n], depth + 1);
            out += (n + 1 < v.a.size()) ? ",\n" : "\n";
        }
        indent(depth);
        out += "]";
        break;
    case J::Object: {
        if (v.o.empty()) { out += "{}"; break; }
        out += "{\n";
        size_t n = 0;
        for (const auto &kv : v.o) {
            indent(depth + 1);
            writeString(out, kv.first);
            out += ": ";
            writeJSON(out, kv.second, depth + 1);
            out += (++n < v.o.size()) ? ",\n" : "\n";
        }
        indent(depth);
        out += "}";
        break;
    }
    }
}

char *duplicate(const std::string &s) {
    char *p = static_cast<char *>(malloc(s.size() + 1));
    if (p == nullptr) return nullptr;
    memcpy(p, s.c_str(), s.size() + 1);
    return p;
}

// ---------------------------------------------------------------------------------------------------------------
// Query results: {"ok": true, "value": ...} or {"ok": false, "hr": "0x...."}. Never a guessed value.

std::string hex32(uint32_t v) {
    char buf[16];
    snprintf(buf, sizeof buf, "0x%08X", v);
    return buf;
}

J qOK(J value) {
    J j = J::object();
    j.set("ok", J::boolean(true));
    j.set("value", std::move(value));
    return j;
}

J qFail(HRESULT hr) {
    J j = J::object();
    j.set("ok", J::boolean(false));
    j.set("hr", J::str(hex32(static_cast<uint32_t>(hr))));
    return j;
}

// Four printable ASCII characters ("Hp50"), else 0x........ . The bytes are the SDK's big-endian FourCC.
std::string fourCC(uint32_t v) {
    char c[5] = {static_cast<char>(v >> 24), static_cast<char>(v >> 16), static_cast<char>(v >> 8), static_cast<char>(v), 0};
    for (int n = 0; n < 4; n++) {
        if (static_cast<unsigned char>(c[n]) < 0x20 || static_cast<unsigned char>(c[n]) > 0x7E) return hex32(v);
    }
    return c;
}

// ---------------------------------------------------------------------------------------------------------------
// Ownership: COM references and CFStrings.

std::atomic<int> gLiveCOM{0};  // adopted and not yet released; must be 0 at the end of a snapshot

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

// ---------------------------------------------------------------------------------------------------------------
// T38: scope of a snapshot and the call log.

struct SnapshotOptions {
    bool outputOnly = false;  // no IDeckLinkInput QueryInterface, no input DoesSupportVideoMode, no input-side attribute / status / config
    bool skipBusy = false;    // a device whose bmdDeckLinkStatusBusy is non-zero is reported with identity and busy only
    std::vector<int64_t> persistentIDs;  // empty: all devices

    bool wants(int64_t id) const {
        return persistentIDs.empty() || std::find(persistentIDs.begin(), persistentIDs.end(), id) != persistentIDs.end();
    }
};

// The checks' NEGATIVE CONTROLS (DLK_SNAPSHOT_MUTATION_*); 0 in normal use.
std::atomic<int32_t> gMutation{0};

SnapshotOptions optionsFrom(const DLKDeviceSnapshotOptions *c) {
    SnapshotOptions o;
    if (c == nullptr) return o;
    o.outputOnly = c->outputOnly != 0;
    o.skipBusy = c->skipBusy != 0;
    if (c->persistentIDs != nullptr) o.persistentIDs.assign(c->persistentIDs, c->persistentIDs + std::max<int32_t>(0, c->persistentIDCount));
    return o;
}

// HRESULT written for a side or table that was deliberately not queried (E_ABORT). It is a failed Query like any other.
const uint32_t kNotQueriedHR = 0x80004004u;

std::atomic<int64_t> gCountQIInput{0}, gCountQIOutput{0}, gCountQIOther{0};
std::atomic<int64_t> gCountSupportInput{0}, gCountSupportOutput{0}, gCountBusyReads{0}, gCountValueReads{0};

bool sameIID(REFIID a, REFIID b) { return memcmp(&a, &b, sizeof(REFIID)) == 0; }

void countQueryInterface(REFIID iid) {
    if (sameIID(iid, IID_IDeckLinkInput)) gCountQIInput++;
    else if (sameIID(iid, IID_IDeckLinkOutput)) gCountQIOutput++;
    else gCountQIOther++;
}

// An out parameter that is adopted only when the call succeeded and returned an object.
template <class T, class Fn>
HRESULT acquire(Com<T> &dest, Fn call) {
    T *raw = nullptr;
    HRESULT hr = call(&raw);
    if (hr == S_OK && raw != nullptr) {
        dest = Com<T>(raw);
        return S_OK;
    }
    if (raw != nullptr) raw->Release();  // an object came back with a failure code: still ours to release
    return hr == S_OK ? E_POINTER : hr;
}

template <class T>
HRESULT queryInterface(IUnknown *u, REFIID iid, Com<T> &dest) {
    countQueryInterface(iid);
    return acquire(dest, [&](T **out) { return u->QueryInterface(iid, reinterpret_cast<void **>(out)); });
}

class CFOwned {
public:
    explicit CFOwned(CFStringRef s) : s_(s) {}
    CFOwned(const CFOwned &) = delete;
    CFOwned &operator=(const CFOwned &) = delete;
    ~CFOwned() { if (s_) CFRelease(s_); }
    CFStringRef get() const { return s_; }

private:
    CFStringRef s_;
};

std::string utf8(CFStringRef s) {
    if (s == nullptr) return "";
    CFIndex length = CFStringGetLength(s);
    CFIndex size = CFStringGetMaximumSizeForEncoding(length, kCFStringEncodingUTF8) + 1;
    std::string out(static_cast<size_t>(size), '\0');
    if (!CFStringGetCString(s, &out[0], size, kCFStringEncodingUTF8)) return "";
    out.resize(strlen(out.c_str()));
    return out;
}

// ---------------------------------------------------------------------------------------------------------------
// Table-driven reads. Adding an ID is one line in a table below.

enum class Kind { Flag, Int, Float, String };

struct Entry {
    const char *name;
    uint32_t id;
    Kind kind;
};

#define ENTRY(id, kind) {#id, id, Kind::kind}

// IDeckLinkProfileAttributes, IDeckLinkStatus and IDeckLinkConfiguration share the same Get* shape.
template <class Iface>
J readQuery(Iface *iface, uint32_t id, Kind kind) {
    gCountValueReads++;
    switch (kind) {
    case Kind::Flag: {
        bool v = false;
        HRESULT hr = iface->GetFlag(id, &v);
        return hr == S_OK ? qOK(J::boolean(v)) : qFail(hr);
    }
    case Kind::Int: {
        int64_t v = 0;
        HRESULT hr = iface->GetInt(id, &v);
        return hr == S_OK ? qOK(J::integer(v)) : qFail(hr);
    }
    case Kind::Float: {
        double v = 0;
        HRESULT hr = iface->GetFloat(id, &v);
        return hr == S_OK ? qOK(J::real(v)) : qFail(hr);
    }
    case Kind::String: {
        CFStringRef v = nullptr;
        HRESULT hr = iface->GetString(id, &v);
        CFOwned owner(v);  // released even when the call failed but handed something back
        return (hr == S_OK && v != nullptr) ? qOK(J::str(utf8(v))) : qFail(hr == S_OK ? E_FAIL : hr);
    }
    }
    return qFail(E_FAIL);
}

// An entry that belongs to a capture side: the daemon owns outputs only, so its refresh leaves these alone (T38).
bool isInputSideName(const char *name) {
    return strstr(name, "Input") != nullptr || strstr(name, "Microphone") != nullptr || strstr(name, "ConfigCapture") != nullptr;
}

// An entry that belongs to a playback side (K14: a device busy in playback keeps its capture side only).
bool isOutputSideName(const char *name) { return strstr(name, "Output") != nullptr || strstr(name, "Keying") != nullptr; }

template <class Iface, size_t N>
J readTable(Iface *iface, const Entry (&table)[N], bool outputOnly = false) {
    J out = J::object();
    for (const Entry &e : table) {
        if (outputOnly && isInputSideName(e.name)) continue;
        out.set(e.name, readQuery(iface, e.id, e.kind));
    }
    return out;
}

// Identity: shown in "identity" with these JSON keys.
struct IdentityEntry {
    const char *key;
    uint32_t id;
    Kind kind;
};
const IdentityEntry kIdentity[] = {
    {"persistentID", BMDDeckLinkPersistentID, Kind::Int},
    {"topologicalID", BMDDeckLinkTopologicalID, Kind::Int},
    {"deviceGroupID", BMDDeckLinkDeviceGroupID, Kind::Int},
    {"numberOfSubDevices", BMDDeckLinkNumberOfSubDevices, Kind::Int},
    {"subDeviceIndex", BMDDeckLinkSubDeviceIndex, Kind::Int},
    {"deviceInterface", BMDDeckLinkDeviceInterface, Kind::Int},
    {"duplex", BMDDeckLinkDuplex, Kind::Int},
    {"profileID", BMDDeckLinkProfileID, Kind::Int},
};

// Every other attribute of the SDK 16.0 header that matters for SPEC section 3 (all flags, ints, floats and strings
// except the parameterised Ethernet MAC address).
const Entry kAttributes[] = {
    ENTRY(BMDDeckLinkSupportsInternalKeying, Flag),
    ENTRY(BMDDeckLinkSupportsExternalKeying, Flag),
    ENTRY(BMDDeckLinkSupportsInputFormatDetection, Flag),
    ENTRY(BMDDeckLinkHasReferenceInput, Flag),
    ENTRY(BMDDeckLinkHasSerialPort, Flag),
    ENTRY(BMDDeckLinkHasAnalogVideoOutputGain, Flag),
    ENTRY(BMDDeckLinkCanOnlyAdjustOverallVideoOutputGain, Flag),
    ENTRY(BMDDeckLinkHasVideoInputAntiAliasingFilter, Flag),
    ENTRY(BMDDeckLinkHasBypass, Flag),
    ENTRY(BMDDeckLinkSupportsClockTimingAdjustment, Flag),
    ENTRY(BMDDeckLinkSupportsFullFrameReferenceInputTimingOffset, Flag),
    ENTRY(BMDDeckLinkSupportsSMPTELevelAOutput, Flag),
    ENTRY(BMDDeckLinkSupportsAutoSwitchingPPsFOnInput, Flag),
    ENTRY(BMDDeckLinkSupportsDualLinkSDI, Flag),
    ENTRY(BMDDeckLinkSupportsQuadLinkSDI, Flag),
    ENTRY(BMDDeckLinkSupportsIdleOutput, Flag),
    ENTRY(BMDDeckLinkVANCRequires10BitYUVVideoFrames, Flag),
    ENTRY(BMDDeckLinkHasLTCTimecodeInput, Flag),
    ENTRY(BMDDeckLinkSupportsHDRMetadata, Flag),
    ENTRY(BMDDeckLinkSupportsColorspaceMetadata, Flag),
    ENTRY(BMDDeckLinkSupportsHDMITimecode, Flag),
    ENTRY(BMDDeckLinkSupportsHighFrameRateTimecode, Flag),
    ENTRY(BMDDeckLinkSupportsSynchronizeToCaptureGroup, Flag),
    ENTRY(BMDDeckLinkSupportsSynchronizeToPlaybackGroup, Flag),
    ENTRY(BMDDeckLinkHasMonitorOut, Flag),
    ENTRY(BMDDeckLinkSupportsExtendedDesktop, Flag),
    ENTRY(BMDDeckLinkHANCRequiresInputFilterConfiguration, Flag),
    ENTRY(BMDDeckLinkSupportsHANCOutput, Flag),
    ENTRY(BMDDeckLinkSupportsHANCInput, Flag),

    ENTRY(BMDDeckLinkMaximumAudioChannels, Int),
    ENTRY(BMDDeckLinkMaximumHDMIAudioChannels, Int),
    ENTRY(BMDDeckLinkMaximumAnalogAudioInputChannels, Int),
    ENTRY(BMDDeckLinkMaximumAnalogAudioOutputChannels, Int),
    ENTRY(BMDDeckLinkNumberOfEthernetConnectors, Int),
    ENTRY(BMDDeckLinkVideoOutputConnections, Int),
    ENTRY(BMDDeckLinkVideoInputConnections, Int),
    ENTRY(BMDDeckLinkAudioOutputConnections, Int),
    ENTRY(BMDDeckLinkAudioInputConnections, Int),
    ENTRY(BMDDeckLinkVideoIOSupport, Int),
    ENTRY(BMDDeckLinkDeckControlConnections, Int),
    ENTRY(BMDDeckLinkAudioInputRCAChannelCount, Int),
    ENTRY(BMDDeckLinkAudioInputXLRChannelCount, Int),
    ENTRY(BMDDeckLinkAudioOutputRCAChannelCount, Int),
    ENTRY(BMDDeckLinkAudioOutputXLRChannelCount, Int),
    ENTRY(BMDDeckLinkMinimumPrerollFrames, Int),
    ENTRY(BMDDeckLinkSupportedDynamicRange, Int),
    ENTRY(BMDDeckLinkMezzanineType, Int),
    ENTRY(BMDDeckLinkXLRDelayMsMaximum, Int),
    ENTRY(BMDDeckLinkXLRDelayFramesMaximum, Int),
    ENTRY(BMDDeckLinkOutputHANCUserDataWordsLimit, Int),
    ENTRY(BMDDeckLinkInputHANCUserDataWordsLimit, Int),

    ENTRY(BMDDeckLinkVideoInputGainMinimum, Float),
    ENTRY(BMDDeckLinkVideoInputGainMaximum, Float),
    ENTRY(BMDDeckLinkVideoOutputGainMinimum, Float),
    ENTRY(BMDDeckLinkVideoOutputGainMaximum, Float),
    ENTRY(BMDDeckLinkMicrophoneInputGainMinimum, Float),
    ENTRY(BMDDeckLinkMicrophoneInputGainMaximum, Float),

    ENTRY(BMDDeckLinkSerialPortDeviceName, String),
    ENTRY(BMDDeckLinkVendorName, String),
    ENTRY(BMDDeckLinkDeviceHandle, String),
};

// IDeckLinkStatus. Values that are mode or flag codes are raw integers (FourCCs are decoded by the Swift side).
// bmdDeckLinkStatusReceivedEDID is not here: it is handled separately and only its length is recorded.
const Entry kStatus[] = {
    ENTRY(bmdDeckLinkStatusBusy, Int),
    ENTRY(bmdDeckLinkStatusVideoInputSignalLocked, Flag),
    ENTRY(bmdDeckLinkStatusReferenceSignalLocked, Flag),
    ENTRY(bmdDeckLinkStatusCurrentVideoOutputMode, Int),
    ENTRY(bmdDeckLinkStatusCurrentVideoOutputFlags, Int),
    ENTRY(bmdDeckLinkStatusLastVideoOutputPixelFormat, Int),
    ENTRY(bmdDeckLinkStatusHDMIOutputActualMode, Int),
    ENTRY(bmdDeckLinkStatusHDMIOutputActualFormatFlags, Int),
    ENTRY(bmdDeckLinkStatusHDMIOutputTMDSLineRate, Int),
    ENTRY(bmdDeckLinkStatusHDMIOutputFRLRate, Int),
    ENTRY(bmdDeckLinkStatusDetectedVideoInputMode, Int),
    ENTRY(bmdDeckLinkStatusCurrentVideoInputMode, Int),
    ENTRY(bmdDeckLinkStatusDetectedVideoInputFormatFlags, Int),
    ENTRY(bmdDeckLinkStatusDetectedVideoInputFieldDominance, Int),
    ENTRY(bmdDeckLinkStatusDetectedSDILinkConfiguration, Int),
    ENTRY(bmdDeckLinkStatusCurrentVideoInputPixelFormat, Int),
    ENTRY(bmdDeckLinkStatusCurrentVideoInputFlags, Int),
    ENTRY(bmdDeckLinkStatusReferenceSignalMode, Int),
    ENTRY(bmdDeckLinkStatusReferenceSignalFlags, Int),
    ENTRY(bmdDeckLinkStatusDetectedVideoInputColorspace, Int),
    ENTRY(bmdDeckLinkStatusAncillaryInputSignalLocked, Flag),
    ENTRY(bmdDeckLinkStatusHDMIInputFRLRate, Int),
    ENTRY(bmdDeckLinkStatusPCIExpressLinkWidth, Int),
    ENTRY(bmdDeckLinkStatusPCIExpressLinkSpeed, Int),
};

// IDeckLinkConfiguration, Get* only. The flag/int type of each key follows DeckLinkAPIConfiguration.h.
const Entry kConfiguration[] = {
    ENTRY(bmdDeckLinkConfigSMPTELevelAOutput, Flag),
    ENTRY(bmdDeckLinkConfigOutput1080pAsPsF, Flag),
    ENTRY(bmdDeckLinkConfigCapture1080pAsPsF, Flag),
    ENTRY(bmdDeckLinkConfigSDIOutputLinkConfiguration, Int),
    ENTRY(bmdDeckLinkConfigQuadLinkSDIVideoOutputSquareDivisionSplit, Flag),
    ENTRY(bmdDeckLinkConfigVideoOutputConnection, Int),
    ENTRY(bmdDeckLinkConfigVideoInputConnection, Int),
    ENTRY(bmdDeckLinkConfigVideoOutputIdleOperation, Int),
    ENTRY(bmdDeckLinkConfigDefaultVideoOutputMode, Int),
    ENTRY(bmdDeckLinkConfigDefaultVideoOutputModeFlags, Int),
    ENTRY(bmdDeckLinkConfigVideoOutputConversionMode, Int),
    ENTRY(bmdDeckLinkConfigVideoInputConversionMode, Int),
    ENTRY(bmdDeckLinkConfigVideoOutputConversionColorspaceDestination, Int),
    ENTRY(bmdDeckLinkConfigVideoOutputConversionColorspaceSource, Int),
    ENTRY(bmdDeckLinkConfigRec2020Output, Flag),
    ENTRY(bmdDeckLinkConfig444SDIVideoOutput, Flag),
    ENTRY(bmdDeckLinkConfigLowLatencyVideoOutput, Flag),
    ENTRY(bmdDeckLinkConfigBlackVideoOutputDuringCapture, Flag),
    ENTRY(bmdDeckLinkConfigExtendedDesktop, Flag),
    ENTRY(bmdDeckLinkConfigHDMITimecodePacking, Int),
    ENTRY(bmdDeckLinkConfigReferenceOutputMode, Int),
};

// ---------------------------------------------------------------------------------------------------------------
// Probing tables.

struct NamedBit {
    const char *name;
    uint32_t bit;
};
const NamedBit kConnections[] = {
    {"SDI", bmdVideoConnectionSDI},
    {"HDMI", bmdVideoConnectionHDMI},
    {"OpticalSDI", bmdVideoConnectionOpticalSDI},
    {"Component", bmdVideoConnectionComponent},
    {"Composite", bmdVideoConnectionComposite},
    {"SVideo", bmdVideoConnectionSVideo},
    {"Ethernet", bmdVideoConnectionEthernet},
    {"OpticalEthernet", bmdVideoConnectionOpticalEthernet},
    {"Internal", bmdVideoConnectionInternal},
};

const BMDPixelFormat kProbeFormats[] = {bmdFormat8BitYUV, bmdFormat10BitYUV, bmdFormat8BitBGRA, bmdFormat10BitRGB};

std::string fieldDominanceName(BMDFieldDominance f) {
    switch (f) {
    case bmdUnknownFieldDominance: return "unknown";
    default: return fourCC(f);  // 'lowr', 'uppr', 'prog', 'psf '
    }
}

// Connections to probe, taken from the attribute bit field. If the attribute could not be read, one probe without a
// connection (bmdVideoConnectionUnspecified) is made instead of guessing.
std::vector<std::pair<std::string, uint32_t>> connectionsFrom(IDeckLinkProfileAttributes *attrs, uint32_t attributeID) {
    std::vector<std::pair<std::string, uint32_t>> out;
    int64_t bits = 0;
    if (attrs != nullptr && attrs->GetInt(attributeID, &bits) == S_OK) {
        for (const NamedBit &c : kConnections) {
            if (bits & c.bit) out.emplace_back(c.name, c.bit);
        }
    }
    if (out.empty()) out.emplace_back("Unspecified", bmdVideoConnectionUnspecified);
    return out;
}

HRESULT doesSupport(IDeckLinkOutput *side, uint32_t connection, BMDDisplayMode mode, BMDPixelFormat format,
                    BMDSupportedVideoModeFlags flags, BMDDisplayMode *actual, bool *supported) {
    gCountSupportOutput++;
    return side->DoesSupportVideoMode(connection, mode, format, bmdNoVideoOutputConversion, flags, actual, supported);
}

HRESULT doesSupport(IDeckLinkInput *side, uint32_t connection, BMDDisplayMode mode, BMDPixelFormat format,
                    BMDSupportedVideoModeFlags flags, BMDDisplayMode *actual, bool *supported) {
    gCountSupportInput++;
    return side->DoesSupportVideoMode(connection, mode, format, bmdNoVideoInputConversion, flags, actual, supported);
}

template <class Side>
J supportProbe(Side *side, const std::string &connectionName, uint32_t connection, BMDDisplayMode mode,
               BMDPixelFormat format, BMDSupportedVideoModeFlags flags) {
    BMDDisplayMode actual = 0;
    bool supported = false;
    HRESULT hr = doesSupport(side, connection, mode, format, flags, &actual, &supported);
    J p = J::object();
    p.set("connection", J::str(connectionName));
    p.set("connectionBit", J::integer(connection));
    p.set("pixelFormat", J::str(fourCC(format)));
    p.set("flagsRequested", J::integer(flags));
    p.set("hr", J::str(hex32(static_cast<uint32_t>(hr))));
    if (hr == S_OK) {
        p.set("supported", J::boolean(supported));
        p.set("actualMode", J::str(fourCC(actual)));
    }
    return p;
}

// The modes of one iterator walk (v0.2.0: a failed step is a failed query, not a shorter list). `supportOf(code)` gives the
// DoesSupportVideoMode matrix of one mode. Shared by displayModes and the checks' fake iterator.
template <class SupportOf>
J modeList(IDeckLinkDisplayModeIterator *iterator, SupportOf supportOf) {
    J list = J::array();
    for (;;) {
        Com<IDeckLinkDisplayMode> mode;
        IDeckLinkDisplayMode *raw = nullptr;
        // v0.2.0: a failed step is a failed query, not a shorter list of modes.
        const DLKIteratorStep step = DLKEngineIteratorNext(iterator, &raw);
        if (step == DLKIteratorStep::End) break;
        if (step == DLKIteratorStep::Failed) return qFail(E_FAIL);
        mode =Com<IDeckLinkDisplayMode>(raw);

        J m = J::object();
        const BMDDisplayMode code = mode->GetDisplayMode();
        m.set("fourCC", J::str(fourCC(code)));
        m.set("width", J::integer(mode->GetWidth()));
        m.set("height", J::integer(mode->GetHeight()));
        m.set("fieldDominance", J::str(fieldDominanceName(mode->GetFieldDominance())));
        m.set("flags", J::integer(mode->GetFlags()));

        CFStringRef name = nullptr;
        HRESULT nameHr = mode->GetName(&name);
        CFOwned nameOwner(name);
        m.set("name", (nameHr == S_OK && name != nullptr) ? qOK(J::str(utf8(name))) : qFail(nameHr == S_OK ? E_FAIL : nameHr));

        BMDTimeValue duration = 0;
        BMDTimeScale scale = 0;
        HRESULT rateHr = mode->GetFrameRate(&duration, &scale);
        if (rateHr == S_OK) {
            J rate = J::object();
            rate.set("duration", J::integer(duration));
            rate.set("timeScale", J::integer(scale));
            m.set("frameRate", qOK(std::move(rate)));
        } else {
            m.set("frameRate", qFail(rateHr));
        }

        m.set("support", supportOf(code));
        list.push(std::move(m));
    }
    return qOK(std::move(list));
}

// All display modes of one side with the DoesSupportVideoMode matrix. Output also asks with the PsF flag.
template <class Side>
J displayModes(Side *side, bool isOutput, IDeckLinkProfileAttributes *attrs) {
    Com<IDeckLinkDisplayModeIterator> iterator;
    HRESULT hr = acquire(iterator, [&](IDeckLinkDisplayModeIterator **out) { return side->GetDisplayModeIterator(out); });
    if (hr != S_OK) return qFail(hr);

    const auto connections = connectionsFrom(attrs, isOutput ? BMDDeckLinkVideoOutputConnections : BMDDeckLinkVideoInputConnections);
    std::vector<BMDSupportedVideoModeFlags> flagSets = {bmdSupportedVideoModeDefault};
    if (isOutput) flagSets.push_back(bmdSupportedVideoModePsF);
    // v0.1.5: a device with a keyer is also asked which mode and pixel format it can key (SDK manual 2.4.8; the KeyerOutput sample
    // filters its modes the same way). Devices without a keyer are not asked: the probe count stays as it was.
    if (isOutput && attrs != nullptr) {
        bool internal = false, external = false;
        attrs->GetFlag(BMDDeckLinkSupportsInternalKeying, &internal);
        attrs->GetFlag(BMDDeckLinkSupportsExternalKeying, &external);
        if (internal || external) flagSets.push_back(bmdSupportedVideoModeKeying);
    }

    return modeList(iterator.get(), [&](BMDDisplayMode code) {
        J support = J::array();
        for (const auto &connection : connections) {
            for (BMDPixelFormat format : kProbeFormats) {
                for (BMDSupportedVideoModeFlags flags : flagSets) {
                    support.push(supportProbe(side, connection.first, connection.second, code, format, flags));
                }
            }
        }
        return support;
    });
}

template <class Side>
J sideCapabilities(IUnknown *device, REFIID iid, bool isOutput, IDeckLinkProfileAttributes *attrs) {
    Com<Side> side;
    HRESULT hr = queryInterface(device, iid, side);
    if (hr != S_OK) return qFail(hr);
    J out = J::object();
    out.set("displayModes", displayModes(side.get(), isOutput, attrs));
    return qOK(std::move(out));
}

// The profiles of one iterator walk (v0.2.0: a failed step is a failed query). Shared by profilesOf and the checks' fake iterator.
J profileList(IDeckLinkProfileIterator *iterator) {
    J list = J::array();
    for (;;) {
        IDeckLinkProfile *raw = nullptr;
        const DLKIteratorStep step = DLKEngineIteratorNext(iterator, &raw);
        if (step == DLKIteratorStep::End) break;
        if (step == DLKIteratorStep::Failed) return qFail(E_FAIL);  // v0.2.0: not a shorter list of profiles
        Com<IDeckLinkProfile> profile(raw);
        J p = J::object();
        bool active = false;
        HRESULT activeHr = profile->IsActive(&active);
        p.set("active", activeHr == S_OK ? qOK(J::boolean(active)) : qFail(activeHr));
        Com<IDeckLinkProfileAttributes> attributes;
        HRESULT attrHr = queryInterface(profile.get(), IID_IDeckLinkProfileAttributes, attributes);
        if (attrHr == S_OK) {
            p.set("profileID", readQuery(attributes.get(), BMDDeckLinkProfileID, Kind::Int));
        } else {
            p.set("profileID", qFail(attrHr));
        }
        list.push(std::move(p));
    }
    return qOK(std::move(list));
}

J profilesOf(IUnknown *device) {
    Com<IDeckLinkProfileManager> manager;
    HRESULT hr = queryInterface(device, IID_IDeckLinkProfileManager, manager);
    if (hr != S_OK) return qFail(hr);
    Com<IDeckLinkProfileIterator> iterator;
    hr = acquire(iterator, [&](IDeckLinkProfileIterator **out) { return manager->GetProfiles(out); });
    if (hr != S_OK) return qFail(hr);

    return profileList(iterator.get());
}

// The length of the received EDID, never its bytes: GetBytes is called with no buffer and size 0, so nothing can be
// copied out. A device that answers with E_OUTOFMEMORY and the size needed (the usual convention) gives the length.
J edidLength(IDeckLinkStatus *status) {
    uint32_t size = 0;
    HRESULT hr = status->GetBytes(bmdDeckLinkStatusReceivedEDID, nullptr, &size);
    if (hr == S_OK || (hr == E_OUTOFMEMORY && size > 0)) return qOK(J::integer(size));
    return qFail(hr);
}

J statusOf(IDeckLinkStatus *status, bool outputOnly) {
    J out = readTable(status, kStatus, outputOnly);
    out.set("bmdDeckLinkStatusReceivedEDID.length", edidLength(status));
    return qOK(std::move(out));
}

J configurationOf(IUnknown *device, bool outputOnly) {
    Com<IDeckLinkConfiguration> config;
    HRESULT hr = queryInterface(device, IID_IDeckLinkConfiguration, config);
    if (hr != S_OK) return qFail(hr);
    return qOK(readTable(config.get(), kConfiguration, outputOnly));
}

struct DeviceResult {
    J json;
    int64_t persistentID = 0;
    int64_t subDeviceIndex = 0;
    size_t order = 0;
    bool excluded = false;  // not in options.persistentIDs: left out of the document
    bool idReadable = false;  // the PersistentID read succeeded (persistentID is then its value)
};

DeviceResult snapshotDevice(IDeckLink *device, size_t order, const SnapshotOptions &options) {
    DeviceResult result;
    result.order = order;
    J d = J::object();

    J identity = J::object();
    CFStringRef model = nullptr;
    HRESULT hr = device->GetModelName(&model);
    {
        CFOwned owner(model);
        identity.set("modelName", (hr == S_OK && model) ? qOK(J::str(utf8(model))) : qFail(hr == S_OK ? E_FAIL : hr));
    }
    CFStringRef display = nullptr;
    hr = device->GetDisplayName(&display);
    {
        CFOwned owner(display);
        identity.set("displayName", (hr == S_OK && display) ? qOK(J::str(utf8(display))) : qFail(hr == S_OK ? E_FAIL : hr));
    }

    Com<IDeckLinkProfileAttributes> attrs;
    HRESULT attrHr = queryInterface(device, IID_IDeckLinkProfileAttributes, attrs);
    bool duplexFull = false;  // round 20: the duplex attribute was read and is bmdDuplexFull
    for (const IdentityEntry &e : kIdentity) {
        J q = attrHr == S_OK ? readQuery(attrs.get(), e.id, e.kind) : qFail(attrHr);
        if (e.id == BMDDeckLinkDuplex && q.o["ok"].b) duplexFull = static_cast<uint32_t>(q.o["value"].i) == static_cast<uint32_t>(bmdDuplexFull);
        if (e.id == BMDDeckLinkPersistentID && q.o["ok"].b) { result.persistentID = q.o["value"].i; result.idReadable = true; }
        if (e.id == BMDDeckLinkSubDeviceIndex && q.o["ok"].b) result.subDeviceIndex = q.o["value"].i;
        identity.set(e.key, std::move(q));
    }
    // v0.2.0 (K3): a device whose PersistentID could not be read is not known to be outside the filter: it stays in the document
    // (identity.persistentID is then a failed query). Only a device whose ID was read and is not wanted is left out.
    const bool dropUnreadable = (gMutation.load() & 1) != 0;  // NEGATIVE CONTROL: the old filter, which matched the unread ID as 0
    if ((result.idReadable || dropUnreadable) && !options.wants(result.persistentID)) {
        result.excluded = true;
        return result;
    }

    // T38: a device that another process is using is not queried any further than its identity and its busy word.
    // v0.2.0 (K14): ... except the direction the other owner leaves free. Busy word bit 0 is capture, bit 1 is playback
    // (DeckLinkBusy): capture only keeps the output side, playback only keeps the input side (unless outputOnly), both is as before.
    // Profiles, configuration and the rest of the status stay unread on a busy device (shared between the two directions).
    // Round 20: a direction is kept only on a card that reports FULL duplex (a half-duplex profile cannot play while capturing, nor
    // capture while playing), and only bits 0 and 1 of the word are video busyness: the serial-port bit (4) is not.
    // v0.2.0 (K15): the "busy" field of the device is the probe as a query like any other read: {"ok":true,"value":word} or
    // {"ok":false,"hr":..} (the status interface or the read failed). A failed probe is not "free": the device is treated as possibly
    // busy in both directions (identity only). Absent without skipBusy.
    Com<IDeckLinkStatus> status;
    HRESULT statusHr = E_NOINTERFACE;
    int64_t busyWord = -1;  // -1: not read
    J busyDoc = J::null();
    bool partial = false, freeOutput = true, freeInput = true;
    if (options.skipBusy) {
        statusHr = queryInterface(device, IID_IDeckLinkStatus, status);
        J busy;
        if (statusHr == S_OK) {
            gCountBusyReads++;
            busy = readQuery(status.get(), bmdDeckLinkStatusBusy, Kind::Int);
        } else {
            busy = qFail(statusHr);
        }
        busyDoc = busy;
        const bool probeOK = busy.o["ok"].b;
        if (probeOK) busyWord = busy.o["value"].i;
        const bool failedReadsAsFree = (gMutation.load() & DLK_SNAPSHOT_MUTATION_FAILED_PROBE_IS_FREE) != 0;  // NEGATIVE CONTROL
        const bool serialIsVideo = (gMutation.load() & DLK_SNAPSHOT_MUTATION_SERIAL_BIT_IS_VIDEO) != 0;  // NEGATIVE CONTROL
        const bool ignoresDuplex = (gMutation.load() & DLK_SNAPSHOT_MUTATION_IGNORES_DUPLEX) != 0;  // NEGATIVE CONTROL
        const int64_t videoWord = serialIsVideo ? busyWord : (busyWord & 3);
        if ((!probeOK && !failedReadsAsFree) || (probeOK && videoWord != 0)) {
            const bool anyBusyDropsAll = (gMutation.load() & DLK_SNAPSHOT_MUTATION_BUSY_DROPS_ALL) != 0;  // NEGATIVE CONTROL
            const bool keepsDirections = probeOK && !anyBusyDropsAll && (duplexFull || ignoresDuplex);
            freeOutput = keepsDirections && (videoWord & 2) == 0;
            freeInput = keepsDirections && (videoWord & 1) == 0 && !options.outputOnly;
            partial = freeOutput || freeInput;
            if (!partial) {
                J onlyBusy = J::object();
                onlyBusy.set("bmdDeckLinkStatusBusy", std::move(busy));
                d.set("identity", std::move(identity));
                d.set("busy", std::move(busyDoc));
                d.set("attributes", J::object());
                d.set("profiles", qFail(static_cast<HRESULT>(kNotQueriedHR)));
                d.set("output", qFail(static_cast<HRESULT>(kNotQueriedHR)));
                d.set("input", qFail(static_cast<HRESULT>(kNotQueriedHR)));
                d.set("status", probeOK ? qOK(std::move(onlyBusy)) : qFail(static_cast<HRESULT>(kNotQueriedHR)));
                d.set("configuration", qFail(static_cast<HRESULT>(kNotQueriedHR)));
                result.json = std::move(d);
                return result;
            }
        }
    }

    J attributes = J::object();
    for (const Entry &e : kAttributes) {
        if (options.outputOnly && isInputSideName(e.name)) continue;
        if (partial && ((!freeInput && isInputSideName(e.name)) || (!freeOutput && isOutputSideName(e.name)))) continue;
        attributes.set(e.name, attrHr == S_OK ? readQuery(attrs.get(), e.id, e.kind) : qFail(attrHr));
    }

    if (busyDoc.kind != J::Null) d.set("busy", std::move(busyDoc));
    if (partial) {
        J onlyBusy = J::object();
        onlyBusy.set("bmdDeckLinkStatusBusy", qOK(J::integer(busyWord)));
        d.set("identity", std::move(identity));
        d.set("attributes", std::move(attributes));
        d.set("profiles", qFail(static_cast<HRESULT>(kNotQueriedHR)));
        d.set("output", freeOutput ? sideCapabilities<IDeckLinkOutput>(device, IID_IDeckLinkOutput, true, attrs.get())
                                   : qFail(static_cast<HRESULT>(kNotQueriedHR)));
        d.set("input", freeInput ? sideCapabilities<IDeckLinkInput>(device, IID_IDeckLinkInput, false, attrs.get())
                                 : qFail(static_cast<HRESULT>(kNotQueriedHR)));
        d.set("status", qOK(std::move(onlyBusy)));
        d.set("configuration", qFail(static_cast<HRESULT>(kNotQueriedHR)));
        result.json = std::move(d);
        return result;
    }

    d.set("identity", std::move(identity));
    d.set("attributes", std::move(attributes));
    d.set("profiles", profilesOf(device));
    d.set("output", sideCapabilities<IDeckLinkOutput>(device, IID_IDeckLinkOutput, true, attrs.get()));
    if (options.outputOnly) {
        d.set("input", qFail(static_cast<HRESULT>(kNotQueriedHR)));
    } else {
        d.set("input", sideCapabilities<IDeckLinkInput>(device, IID_IDeckLinkInput, false, attrs.get()));
    }
    if (!status) statusHr = queryInterface(device, IID_IDeckLinkStatus, status);
    d.set("status", statusHr == S_OK ? statusOf(status.get(), options.outputOnly) : qFail(statusHr));
    d.set("configuration", configurationOf(device, options.outputOnly));
    result.json = std::move(d);
    return result;
}

// Sorted by PersistentID, then sub-device index, then discovery order; devices outside the scope are dropped.
J devicesJSON(std::vector<DeviceResult> &results) {
    std::stable_sort(results.begin(), results.end(), [](const DeviceResult &x, const DeviceResult &y) {
        if (x.persistentID != y.persistentID) return x.persistentID < y.persistentID;
        if (x.subDeviceIndex != y.subDeviceIndex) return x.subDeviceIndex < y.subDeviceIndex;
        return x.order < y.order;
    });
    J devices = J::array();
    for (DeviceResult &r : results) {
        if (!r.excluded) devices.push(std::move(r.json));
    }
    return devices;
}

// ---------------------------------------------------------------------------------------------------------------
// Snapshot assembly (shared by the real run and the synthetic one).

std::string sysctlString(const char *name) {
    size_t size = 0;
    if (sysctlbyname(name, nullptr, &size, nullptr, 0) != 0 || size == 0) return "";
    std::string value(size, '\0');
    if (sysctlbyname(name, &value[0], &size, nullptr, 0) != 0) return "";
    value.resize(strlen(value.c_str()));
    return value;
}

std::string isoNow() {
    time_t now = time(nullptr);
    struct tm parts;
    gmtime_r(&now, &parts);
    char buf[32];
    strftime(buf, sizeof buf, "%Y-%m-%dT%H:%M:%SZ", &parts);
    return buf;
}

J assemble(const std::string *runtime, J devices) {
    J top = J::object();
    top.set("schema", J::integer(1));
    top.set("tool", J::str("mkwall-devices"));
    top.set("sdkHeaders", J::str("16.0"));
    top.set("runtime", runtime ? J::str(*runtime) : J::null());
    top.set("capturedAt", J::str(isoNow()));
    J host = J::object();
    host.set("model", J::str(sysctlString("hw.model")));
    host.set("macOS", J::str(sysctlString("kern.osproductversion")));
    top.set("host", std::move(host));
    top.set("devices", std::move(devices));
    return top;
}

std::string render(const J &v) {
    std::string out;
    writeJSON(out, v, 0);
    out.push_back('\n');
    return out;
}

}  // namespace

namespace {

// The runtime version string from IDeckLinkAPIInformation, or false when it cannot be read.
bool readRuntimeVersion(std::string &out) {
    IDeckLinkAPIInformation *rawInfo = CreateDeckLinkAPIInformationInstance();
    Com<IDeckLinkAPIInformation> info(rawInfo);
    if (!info) return false;
    CFStringRef version = nullptr;
    HRESULT hr = info->GetString(BMDDeckLinkAPIVersion, &version);
    CFOwned owner(version);
    if (hr != S_OK || version == nullptr) return false;
    out = utf8(version);
    return true;
}

}  // namespace

namespace {

bool fakeIteratorActive();  // the checks' fake iterator (below)

// NULL with *status: the runtime is missing, or an iterator step failed (the list would be incomplete: never a shorter document).
char *snapshotAllDevices(const SnapshotOptions &options, int32_t *status) {
    if (status != nullptr) *status = DLK_SNAPSHOT_OK;
    // Loads DeckLinkAPI.framework; null when Desktop Video is not installed.
    IDeckLinkIterator *rawIterator = DLKEngineCreateIterator();
    if (rawIterator == nullptr) {
        if (status != nullptr) *status = DLK_SNAPSHOT_NO_RUNTIME;
        return nullptr;
    }
    Com<IDeckLinkIterator> iterator(rawIterator);

    std::string runtimeString = "fake";
    const bool haveRuntime = fakeIteratorActive() ? true : readRuntimeVersion(runtimeString);

    std::vector<DeviceResult> results;
    size_t order = 0;
    for (;;) {
        IDeckLink *raw = nullptr;
        const DLKIteratorStep step = DLKEngineIteratorNext(iterator.get(), &raw);
        if (step == DLKIteratorStep::End) break;
        if (step == DLKIteratorStep::Failed) {
            if (status != nullptr) *status = DLK_SNAPSHOT_ENUMERATION_FAILED;
            return nullptr;
        }
        Com<IDeckLink> device(raw);
        results.push_back(snapshotDevice(device.get(), order++, options));
    }

    J top = assemble(haveRuntime ? &runtimeString : nullptr, devicesJSON(results));
    iterator.reset();
#ifndef NDEBUG
    if (gLiveCOM.load() != 0) {
        fprintf(stderr, "mkwall-devices: COM reference imbalance, %d object(s) not released\n", gLiveCOM.load());
    }
#endif
    return duplicate(render(top));
}

}  // namespace

// The full snapshot: both sides of every device (mkwall-devices --dump).
char *DLKEngineDeviceSnapshotJSON(void) { return snapshotAllDevices(SnapshotOptions(), nullptr); }

char *DLKEngineDeviceSnapshotJSONWithOptions(const DLKDeviceSnapshotOptions *options) {
    return snapshotAllDevices(optionsFrom(options), nullptr);
}

char *DLKEngineDeviceSnapshotJSONWithStatus(const DLKDeviceSnapshotOptions *options, int32_t *status) {
    return snapshotAllDevices(optionsFrom(options), status);
}

namespace {

// One device, same document shape as the full snapshot, with exactly one entry in "devices". `fakeRuntime` keeps the fake-device
// checks away from the DeckLink runtime.
char *oneDeviceJSON(IDeckLink *device, const SnapshotOptions &options, bool fakeRuntime) {
    if (device == nullptr) return nullptr;
    std::string runtimeString = "fake";
    const bool haveRuntime = fakeRuntime ? true : readRuntimeVersion(runtimeString);
    DeviceResult result = snapshotDevice(device, 0, options);
    J devices = J::array();
    devices.push(std::move(result.json));
    J top = assemble(haveRuntime ? &runtimeString : nullptr, std::move(devices));
    return duplicate(render(top));
}

// T38: the arrival decision. A device that appears (hot-plug, or the initial burst when discovery starts) may be used by another
// process: its busy word is read first and a busy device is reported with identity and busy only. `skipBusy` is true in production;
// false only reproduces the old behaviour for the checks' NEGATIVE CONTROL.
SnapshotOptions arrivalOptions(bool skipBusy) {
    SnapshotOptions options;
    options.outputOnly = true;
    options.skipBusy = skipBusy;
    return options;
}

}  // namespace

// One device, both sides, same document shape as the full snapshot (T12). Read-only like the rest of this file. Used for a
// device whose input side matters (the capture bridge).
char *DLKEngineDeviceSnapshotJSONForDevice(IDeckLink *device) { return oneDeviceJSON(device, SnapshotOptions(), false); }

// T38: the output side only, no busy skip. This is the profile callback's snapshot. ONLY the device the daemon itself has open
// gets this exemption: after a profile change that device reports itself busy (the daemon is playing on it), and skipping it would
// throw away the capabilities the profile callback exists to deliver.
char *DLKEngineDeviceSnapshotJSONForOwnedOutput(IDeckLink *device) {
    SnapshotOptions options;
    options.outputOnly = true;
    return oneDeviceJSON(device, options, false);
}

// T38: a device that arrived (DeckLinkDeviceArrived, also for every device already attached when discovery starts).
char *DLKEngineDeviceSnapshotJSONForArrivedDevice(IDeckLink *device) { return oneDeviceJSON(device, arrivalOptions(true), false); }

void DLKEngineSnapshotCallCountsReset(void) {
    gCountQIInput = 0; gCountQIOutput = 0; gCountQIOther = 0;
    gCountSupportInput = 0; gCountSupportOutput = 0; gCountBusyReads = 0; gCountValueReads = 0;
}

void DLKEngineSnapshotCallCountsGet(DLKSnapshotCallCounts *out) {
    if (out == nullptr) return;
    out->queryInterfaceInput = gCountQIInput.load();
    out->queryInterfaceOutput = gCountQIOutput.load();
    out->queryInterfaceOther = gCountQIOther.load();
    out->doesSupportInput = gCountSupportInput.load();
    out->doesSupportOutput = gCountSupportOutput.load();
    out->busyReads = gCountBusyReads.load();
    out->valueReads = gCountValueReads.load();
}

// ---------------------------------------------------------------------------------------------------------------
// Fake devices for the checks: invented COM objects that answer the identity attributes and the busy word, run through the SAME
// snapshotDevice code as a real run. Every other interface is refused with E_NOINTERFACE, but the request is counted first, so a
// check sees exactly which interfaces a scope would have asked for.

namespace {

struct FakeAttributes : IDeckLinkProfileAttributes {
    int64_t persistentID = 0;
    // K9: the i-th read of the PersistentID (0-based, counted by this object) answers E_FAIL when bit i is set (ids 32 and later
    // read normally). 0xFFFFFFFF: an identity that is never readable.
    uint32_t failedReadsMask = 0;
    int idReads = 0;
    // Round 20: the duplex attribute: full unless a check says otherwise; a negative value answers E_FAIL.
    int64_t duplex = bmdDuplexFull;
    HRESULT GetFlag(BMDDeckLinkAttributeID, bool *) override { return E_NOTIMPL; }
    HRESULT GetInt(BMDDeckLinkAttributeID id, int64_t *value) override {
        if (id == BMDDeckLinkDuplex) {
            if (duplex < 0) return E_FAIL;
            *value = duplex;
            return S_OK;
        }
        if (id == BMDDeckLinkPersistentID) {
            const int n = idReads++;
            if (n < 32 && ((failedReadsMask >> n) & 1u) != 0) return E_FAIL;
            *value = persistentID;
            return S_OK;
        }
        return E_NOTIMPL;
    }
    HRESULT GetFloat(BMDDeckLinkAttributeID, double *) override { return E_NOTIMPL; }
    HRESULT GetString(BMDDeckLinkAttributeID, CFStringRef *) override { return E_NOTIMPL; }
    HRESULT GetStringWithParam(BMDDeckLinkAttributeID, uint64_t, CFStringRef *) override { return E_NOTIMPL; }
    HRESULT QueryInterface(REFIID, LPVOID *ppv) override { *ppv = nullptr; return E_NOINTERFACE; }
    ULONG AddRef() override { return 1; }
    ULONG Release() override { return 1; }
};

struct FakeStatus : IDeckLinkStatus {
    int64_t busy = 0;
    bool busyReadFails = false;  // K15: the busy read answers E_FAIL
    HRESULT GetFlag(BMDDeckLinkStatusID, bool *) override { return E_NOTIMPL; }
    HRESULT GetInt(BMDDeckLinkStatusID id, int64_t *value) override {
        if (id == bmdDeckLinkStatusBusy) { if (busyReadFails) return E_FAIL; *value = busy; return S_OK; }
        return E_NOTIMPL;
    }
    HRESULT GetFloat(BMDDeckLinkStatusID, double *) override { return E_NOTIMPL; }
    HRESULT GetString(BMDDeckLinkStatusID, CFStringRef *) override { return E_NOTIMPL; }
    HRESULT GetBytes(BMDDeckLinkStatusID, void *, uint32_t *) override { return E_NOTIMPL; }
    HRESULT GetInterface(BMDDeckLinkStatusID, void **) override { return E_NOTIMPL; }
    HRESULT GetFlagWithParam(BMDDeckLinkStatusID, uint64_t, bool *) override { return E_NOTIMPL; }
    HRESULT GetIntWithParam(BMDDeckLinkStatusID, uint64_t, int64_t *) override { return E_NOTIMPL; }
    HRESULT GetFloatWithParam(BMDDeckLinkStatusID, uint64_t, double *) override { return E_NOTIMPL; }
    HRESULT GetStringWithParam(BMDDeckLinkStatusID, uint64_t, CFStringRef *) override { return E_NOTIMPL; }
    HRESULT GetBytesWithParam(BMDDeckLinkStatusID, uint64_t, void *, uint32_t *) override { return E_NOTIMPL; }
    HRESULT QueryInterface(REFIID, LPVOID *ppv) override { *ppv = nullptr; return E_NOINTERFACE; }
    ULONG AddRef() override { return 1; }
    ULONG Release() override { return 1; }
};

// Round 20: a side interface that answers QueryInterface successfully. A hand-made object with a vtable of E_NOTIMPL stubs (the slots
// of IDeckLinkOutput and IDeckLinkInput are not used beyond the three IUnknown ones and the first display-mode calls): the snapshot then
// reads the side as present with a failed display-mode walk, which is all a check needs to tell "side kept" from "side not asked for".
HRESULT fakeSideNotImpl(void *) { return E_NOTIMPL; }
ULONG fakeSideRef(void *) { return 1; }
struct FakeSide {
    void **vtable;
};
void **fakeSideTable() {
    static void *table[96];
    static bool filled = false;
    if (!filled) {
        for (void *&slot : table) slot = reinterpret_cast<void *>(&fakeSideNotImpl);
        table[1] = reinterpret_cast<void *>(&fakeSideRef);  // AddRef
        table[2] = reinterpret_cast<void *>(&fakeSideRef);  // Release
        filled = true;
    }
    return table;
}
FakeSide gFakeSideObject{fakeSideTable()};

// Round 12: final releases of the counted fakes (see DLKEngineFakeArrivalFinalReleases).
std::atomic<int32_t> gFakeFinalReleases{0};
std::atomic<int32_t> gFakeFinalReleasesUnderHubLock{0};

struct FakeDevice : IDeckLink {
    FakeAttributes attributes;
    FakeStatus status;
    bool statusRefused = false;  // K15: QueryInterface(IDeckLinkStatus) answers E_NOINTERFACE
    bool outputAnswers = false, inputAnswers = false;  // round 20: QueryInterface(IDeckLinkOutput / IDeckLinkInput) succeeds
    // Round 10: the COM identity (what QueryInterface(IUnknown) answers). Own address unless a check says this object is another
    // object's card.
    IUnknown *identity = nullptr;
    // Round 11: a counted fake (the arrival slots in counted mode) is a reference-counted object: QueryInterface(IUnknown), AddRef and
    // Release change `refs`; the object is "free" (its address may be handed out again) when `refs` is 0. Other fakes are immortal.
    bool counted = false;
    std::atomic<int32_t> refs{0};
    HRESULT GetModelName(CFStringRef *name) override {
        *name = CFStringCreateWithCString(kCFAllocatorDefault, "Fake Device", kCFStringEncodingUTF8);
        return S_OK;
    }
    HRESULT GetDisplayName(CFStringRef *name) override {
        *name = CFStringCreateWithCString(kCFAllocatorDefault, "Fake Device", kCFStringEncodingUTF8);
        return S_OK;
    }
    HRESULT QueryInterface(REFIID iid, LPVOID *ppv) override {
        *ppv = nullptr;
        if (sameIID(iid, CFUUIDGetUUIDBytes(IUnknownUUID))) {
            *ppv = identity != nullptr ? identity : static_cast<IUnknown *>(this);
            if (counted) refs.fetch_add(1);  // COM: QueryInterface hands back an owned reference
            return S_OK;
        }
        if (sameIID(iid, IID_IDeckLinkProfileAttributes)) { *ppv = static_cast<IDeckLinkProfileAttributes *>(&attributes); return S_OK; }
        if (sameIID(iid, IID_IDeckLinkOutput) && outputAnswers) { *ppv = &gFakeSideObject; return S_OK; }
        if (sameIID(iid, IID_IDeckLinkInput) && inputAnswers) { *ppv = &gFakeSideObject; return S_OK; }
        if (sameIID(iid, IID_IDeckLinkStatus) && !statusRefused) { *ppv = static_cast<IDeckLinkStatus *>(&status); return S_OK; }
        return E_NOINTERFACE;
    }
    ULONG AddRef() override { return counted ? static_cast<ULONG>(refs.fetch_add(1) + 1) : 1; }
    ULONG Release() override {
        if (!counted) return 1;
        const int32_t left = refs.fetch_sub(1) - 1;
        if (left == 0) {
            gFakeFinalReleases.fetch_add(1);
            if (DLKEngineHubLockHeldByThisThread()) gFakeFinalReleasesUnderHubLock.fetch_add(1);
        }
        return static_cast<ULONG>(left);
    }
};

}  // namespace

// ---------------------------------------------------------------------------------------------------------------
// v0.2.0 (K9): a fake device iterator for the checks. The snapshot code, mkdl_output_open and mkdl_input_open get it from
// DLKEngineCreateIterator() while it is on; nothing else changes in their code. Off by default.

namespace {

struct FakeIterator : IDeckLinkIterator {
    FakeDevice *devices = nullptr;
    int count = 0;
    int failAtStep = -1;
    int calls = 0;      // Next calls of this walk
    int delivered = 0;  // devices handed out
    HRESULT Next(IDeckLink **out) override {
        *out = nullptr;
        if (calls++ == failAtStep) return E_FAIL;  // a failed step: the list is not complete, and this is not its end
        if (delivered < count) { *out = &devices[delivered++]; return S_OK; }
        return S_FALSE;  // the end of the list
    }
    HRESULT QueryInterface(REFIID, LPVOID *ppv) override { *ppv = nullptr; return E_NOINTERFACE; }
    ULONG AddRef() override { return 1; }
    ULONG Release() override { return 1; }
};

constexpr int kFakeIteratorMaxDevices = 8;
std::atomic<bool> gFakeIteratorOn{false};
FakeDevice gFakeIteratorDevices[kFakeIteratorMaxDevices];
FakeIterator gFakeIterator;
FakeDevice gFakeArrivalDevice;
// Round 11: counted mode. The arrival device is then one of kFakeArrivalSlots reference-counted objects; a new arrival takes the first
// slot whose count is 0 (a freed object's address is reused), else the next one.
constexpr int kFakeArrivalSlots = 40;  // round 13: 40 (was 3), so the checks can pass the hub's 32-record bound
FakeDevice gFakeArrivalSlots[kFakeArrivalSlots];
std::atomic<bool> gFakeArrivalCounted{false};
FakeDevice *gFakeArrival = &gFakeArrivalDevice;

bool fakeIteratorActive() { return gFakeIteratorOn.load(); }

}  // namespace

void DLKEngineSnapshotFakeIteratorBegin(int32_t deviceCount, uint32_t unreadableIDMask, int32_t failAtStep) {
    if (!DLKEngineProcessLatch().enterCheck()) return;  // round 11: a no-op once the process is real
    const int count = std::max<int32_t>(0, std::min<int32_t>(deviceCount, kFakeIteratorMaxDevices));
    for (int n = 0; n < kFakeIteratorMaxDevices; n++) {
        gFakeIteratorDevices[n].attributes.persistentID = 101 + n;
        gFakeIteratorDevices[n].attributes.failedReadsMask = ((unreadableIDMask >> n) & 1u) != 0 ? 0xFFFFFFFFu : 0;
        gFakeIteratorDevices[n].attributes.idReads = 0;
        gFakeIteratorDevices[n].status.busy = 0;
    }
    gFakeIterator.devices = gFakeIteratorDevices;
    gFakeIterator.count = count;
    gFakeIterator.failAtStep = failAtStep;
    gFakeIteratorOn = true;
}

void DLKEngineSnapshotFakeIteratorEnd(void) { gFakeIteratorOn = false; }
bool DLKEngineFakeIteratorActive(void) { return gFakeIteratorOn.load(); }

namespace {

// Round 8: fake display modes and profiles, to prove that a failed step of those walks is a failed query.
struct FakeDisplayMode : IDeckLinkDisplayMode {
    HRESULT GetName(CFStringRef *name) override {
        *name = CFStringCreateWithCString(kCFAllocatorDefault, "Fake Mode", kCFStringEncodingUTF8);
        return S_OK;
    }
    BMDDisplayMode GetDisplayMode(void) override { return bmdModeHD1080p50; }
    long GetWidth(void) override { return 1920; }
    long GetHeight(void) override { return 1080; }
    HRESULT GetFrameRate(BMDTimeValue *duration, BMDTimeScale *scale) override { *duration = 1000; *scale = 50000; return S_OK; }
    BMDFieldDominance GetFieldDominance(void) override { return bmdProgressiveFrame; }
    BMDDisplayModeFlags GetFlags(void) override { return 0; }
    HRESULT QueryInterface(REFIID, LPVOID *ppv) override { *ppv = nullptr; return E_NOINTERFACE; }
    ULONG AddRef() override { return 1; }
    ULONG Release() override { return 1; }
};

struct FakeModeIterator : IDeckLinkDisplayModeIterator {
    FakeDisplayMode mode;
    int count = 0, failAtStep = -1, calls = 0, delivered = 0;
    HRESULT Next(IDeckLinkDisplayMode **out) override {
        *out = nullptr;
        if (calls++ == failAtStep) return E_FAIL;
        if (delivered < count) { delivered++; *out = &mode; return S_OK; }
        return S_FALSE;
    }
    HRESULT QueryInterface(REFIID, LPVOID *ppv) override { *ppv = nullptr; return E_NOINTERFACE; }
    ULONG AddRef() override { return 1; }
    ULONG Release() override { return 1; }
};

struct FakeProfile : IDeckLinkProfile {
    HRESULT GetDevice(IDeckLink **) override { return E_NOTIMPL; }
    HRESULT IsActive(bool *active) override { *active = true; return S_OK; }
    HRESULT SetActive(void) override { return E_NOTIMPL; }
    HRESULT GetPeers(IDeckLinkProfileIterator **) override { return E_NOTIMPL; }
    HRESULT QueryInterface(REFIID, LPVOID *ppv) override { *ppv = nullptr; return E_NOINTERFACE; }
    ULONG AddRef() override { return 1; }
    ULONG Release() override { return 1; }
};

struct FakeProfileIterator : IDeckLinkProfileIterator {
    FakeProfile profile;
    int count = 0, failAtStep = -1, calls = 0, delivered = 0;
    HRESULT Next(IDeckLinkProfile **out) override {
        *out = nullptr;
        if (calls++ == failAtStep) return E_FAIL;
        if (delivered < count) { delivered++; *out = &profile; return S_OK; }
        return S_FALSE;
    }
    HRESULT QueryInterface(REFIID, LPVOID *ppv) override { *ppv = nullptr; return E_NOINTERFACE; }
    ULONG AddRef() override { return 1; }
    ULONG Release() override { return 1; }
};

// An iterator whose end (S_FALSE) comes together with an owned item: counts the Release() calls on it.
struct EndWithItemDevice : IDeckLink {
    int releases = 0;
    HRESULT GetModelName(CFStringRef *) override { return E_NOTIMPL; }
    HRESULT GetDisplayName(CFStringRef *) override { return E_NOTIMPL; }
    HRESULT QueryInterface(REFIID, LPVOID *ppv) override { *ppv = nullptr; return E_NOINTERFACE; }
    ULONG AddRef() override { return 1; }
    ULONG Release() override { releases++; return 1; }
};

struct EndWithItemIterator : IDeckLinkIterator {
    EndWithItemDevice item;
    HRESULT Next(IDeckLink **out) override { *out = &item; return S_FALSE; }
    HRESULT QueryInterface(REFIID, LPVOID *ppv) override { *ppv = nullptr; return E_NOINTERFACE; }
    ULONG AddRef() override { return 1; }
    ULONG Release() override { return 1; }
};

}  // namespace

char *DLKEngineSnapshotFakeQueryJSON(int32_t kind, int32_t count, int32_t failAtStep) {
    const int n = std::max<int32_t>(0, std::min<int32_t>(count, 8));
    if (kind == 0) {
        FakeModeIterator iterator;
        iterator.count = n;
        iterator.failAtStep = failAtStep;
        return duplicate(render(modeList(&iterator, [](BMDDisplayMode) { return J::array(); })));
    }
    FakeProfileIterator iterator;
    iterator.count = n;
    iterator.failAtStep = failAtStep;
    return duplicate(render(profileList(&iterator)));
}

int32_t DLKEngineSnapshotFakeEndItemReleases(void) {
    EndWithItemIterator iterator;
    IDeckLink *raw = nullptr;
    if (DLKEngineIteratorNext(&iterator, &raw) != DLKIteratorStep::End) return -1;
    return iterator.item.releases;
}


IDeckLinkIterator *DLKEngineCreateIterator(void) {
    if (gFakeIteratorOn.load()) {
        gFakeIterator.calls = 0;
        gFakeIterator.delivered = 0;
        return &gFakeIterator;
    }
    return CreateDeckLinkIteratorInstance();
}

int32_t DLKEngineSnapshotMutation(void) { return gMutation.load(); }
void DLKEngineSnapshotSetMutation(int32_t mutation) {
    if (!DLKEngineProcessLatch().enterCheck()) return;  // round 11: a no-op once the process is real
    gMutation = mutation;
}

IDeckLink *DLKEngineFakeArrivalDevice(int64_t persistentID, uint32_t failedReadsMask) {
    if (gFakeArrivalCounted.load()) {
        FakeDevice *slot = nullptr;
        for (int n = 0; n < kFakeArrivalSlots; n++) {
            if (gFakeArrivalSlots[n].refs.load() == 0) { slot = &gFakeArrivalSlots[n]; break; }
        }
        if (slot == nullptr) {
            // Round 12: every slot is owned. No arrival: nothing is reused and no count is reset (mutation: the last slot is taken).
            if ((gMutation.load() & DLK_SNAPSHOT_MUTATION_FAKE_REUSES_OWNED_SLOT) == 0) return nullptr;
            slot = &gFakeArrivalSlots[kFakeArrivalSlots - 1];
        }
        slot->refs = 1;  // the card's own reference, dropped by DLKEngineFakeArrivalReleaseOwn
        gFakeArrival = slot;
    } else {
        gFakeArrival = &gFakeArrivalDevice;
    }
    gFakeArrival->attributes.persistentID = persistentID;
    gFakeArrival->attributes.failedReadsMask = failedReadsMask;
    gFakeArrival->attributes.idReads = 0;
    gFakeArrival->status.busy = 0;
    return gFakeArrival;
}

IDeckLink *DLKEngineFakeArrivalDeviceCurrent(void) { return gFakeArrival; }
void DLKEngineFakeArrivalDeviceSetID(int64_t persistentID) { gFakeArrival->attributes.persistentID = persistentID; }
void DLKEngineFakeArrivalDeviceSameCardAsIterator(int32_t index) {
    gFakeArrival->identity = (index >= 0 && index < kFakeIteratorMaxDevices)
        ? static_cast<IUnknown *>(&gFakeIteratorDevices[index]) : nullptr;
}

void DLKEngineFakeArrivalCountedMode(int32_t on) {
    if (!DLKEngineProcessLatch().enterCheck()) return;
    for (FakeDevice &slot : gFakeArrivalSlots) { slot.counted = true; slot.refs = 0; slot.identity = nullptr; }
    gFakeFinalReleases = 0;
    gFakeFinalReleasesUnderHubLock = 0;
    gFakeArrivalCounted = on != 0;
    gFakeArrival = &gFakeArrivalDevice;
}
int32_t DLKEngineFakeArrivalRefs(int32_t slot) {
    return slot >= 0 && slot < kFakeArrivalSlots ? gFakeArrivalSlots[slot].refs.load() : -1;
}
int32_t DLKEngineFakeArrivalFinalReleases(int32_t underHubLock) {
    return underHubLock != 0 ? gFakeFinalReleasesUnderHubLock.load() : gFakeFinalReleases.load();
}
int32_t DLKEngineFakeArrivalCurrentSlot(void) {
    for (int n = 0; n < kFakeArrivalSlots; n++) if (gFakeArrival == &gFakeArrivalSlots[n]) return n;
    return -1;
}
// Round 13: the arrival device becomes slot `slot` again (its ID, mask and read count stay as that slot has them); 0: not counted mode or a bad slot.
int32_t DLKEngineFakeArrivalSelect(int32_t slot) {
    if (!DLKEngineProcessLatch().enterCheck()) return 0;
    if (!gFakeArrivalCounted.load() || slot < 0 || slot >= kFakeArrivalSlots) return 0;
    gFakeArrival = &gFakeArrivalSlots[slot];
    return 1;
}
void DLKEngineFakeArrivalReleaseOwn(int32_t slot) {
    if (slot >= 0 && slot < kFakeArrivalSlots && gFakeArrivalSlots[slot].refs.load() > 0) gFakeArrivalSlots[slot].refs.fetch_sub(1);
}

int32_t DLKEngineSnapshotDebugState(int32_t which) {
    switch (which) {
        case 0: return gMutation.load();
        case 1: return gFakeIteratorOn.load() ? 1 : 0;
        case 2: return static_cast<int32_t>(gFakeArrival->attributes.persistentID);
        case 3: return gFakeArrival->identity != nullptr ? 1 : 0;
        case 4: return gFakeIteratorDevices[1].attributes.idReads;  // round 14: reads of the fake iterator's second device
        default: return -1;
    }
}

DLKHubLatch &DLKEngineProcessLatch(void) {
    static DLKHubLatch latch;
    return latch;
}

// K5, K11: the arrival's identity, read once (see device_snapshot_internal.hpp).
char *DLKEngineDeviceSnapshotJSONForArrival(IDeckLink *device, int64_t callbackID, bool callbackRead, bool fakeRuntime,
                                            int64_t *resolvedID, bool *resolvedKnown) {
    if (resolvedID != nullptr) *resolvedID = 0;
    if (resolvedKnown != nullptr) *resolvedKnown = false;
    if (device == nullptr) return nullptr;
    std::string runtimeString = "fake";
    const bool haveRuntime = fakeRuntime ? true : readRuntimeVersion(runtimeString);
    DeviceResult result = snapshotDevice(device, 0, arrivalOptions(true));
    int64_t id = 0;
    bool known = false;
    const char *source = "none";
    if ((gMutation.load() & 4) != 0) {
        id = callbackID;  // NEGATIVE CONTROL: the old arrival reported the callback's own read, whatever the snapshot read
        known = callbackRead;
    } else if (result.idReadable) {
        id = result.persistentID;
        known = true;
        source = "snapshot";
    } else if (callbackRead) {
        id = callbackID;
        known = true;
        source = "callback";
        // The snapshot's read failed; the same device answered the callback's read. The document carries that ID as a read.
        result.json.o["identity"].set("persistentID", qOK(J::integer(callbackID)));
    }
    if ((gMutation.load() & 4) == 0) result.json.set("identitySource", J::str(source));
    if (resolvedID != nullptr) *resolvedID = id;
    if (resolvedKnown != nullptr) *resolvedKnown = known;
    J devices = J::array();
    devices.push(std::move(result.json));
    J top = assemble(haveRuntime ? &runtimeString : nullptr, std::move(devices));
    return duplicate(render(top));
}

// The arrival path on fake device `index` (0: 101 idle, 1: 102 busy, 2: 103 idle). `busySkipOn` 0 is the NEGATIVE CONTROL (the old
// arrival snapshot without the busy check). Same code as DeckLinkDeviceArrived (arrivalOptions + oneDeviceJSON).
char *DLKEngineDeviceSnapshotFakeArrivalJSON(int32_t index, int32_t busySkipOn) {
    if (index < 0 || index > 2) return nullptr;
    FakeDevice device;
    device.attributes.persistentID = 101 + index;
    device.status.busy = (index == 1) ? 2 : 0;
    return oneDeviceJSON(&device, arrivalOptions(busySkipOn != 0), true);
}

// Three fake devices: PersistentIDs 101 and 103 are idle, 102 is busy (another process captures from it).
char *DLKEngineDeviceSnapshotFakeJSON(const DLKDeviceSnapshotOptions *cOptions) {
    const SnapshotOptions options = optionsFrom(cOptions);
    FakeDevice devices[3];
    for (int n = 0; n < 3; n++) {
        devices[n].attributes.persistentID = 101 + n;
        devices[n].status.busy = (n == 1) ? 2 : 0;
    }
    std::vector<DeviceResult> results;
    for (int n = 0; n < 3; n++) results.push_back(snapshotDevice(&devices[n], static_cast<size_t>(n), options));
    std::string runtime = "fake";
    return duplicate(render(assemble(&runtime, devicesJSON(results))));
}

// Round 19 (K14): one fake device with the given busy word.
char *DLKEngineDeviceSnapshotFakeBusyJSON(const DLKDeviceSnapshotOptions *cOptions, int32_t busyWord) {
    return DLKEngineDeviceSnapshotFakeBusyJSON2(cOptions, busyWord, 0, 0);
}

// Round 20: as above, with side interfaces that answer and a duplex attribute.
char *DLKEngineDeviceSnapshotFakeBusyJSON2(const DLKDeviceSnapshotOptions *cOptions, int32_t busyWord, int32_t sideInterfaces, int32_t duplex) {
    const SnapshotOptions options = optionsFrom(cOptions);
    FakeDevice device;
    device.attributes.persistentID = 101;
    device.outputAnswers = (sideInterfaces & 1) != 0;
    device.inputAnswers = (sideInterfaces & 2) != 0;
    switch (duplex) {
        case 1: device.attributes.duplex = bmdDuplexHalf; break;
        case 2: device.attributes.duplex = bmdDuplexSimplex; break;
        case 3: device.attributes.duplex = bmdDuplexInactive; break;
        case -1: device.attributes.duplex = -1; break;
        default: device.attributes.duplex = bmdDuplexFull; break;
    }
    device.status.busy = busyWord;
    device.status.busyReadFails = busyWord == -1;  // K15: -1 the busy read fails, -2 the status interface is refused
    device.statusRefused = busyWord == -2;
    std::vector<DeviceResult> results;
    results.push_back(snapshotDevice(&device, 0, options));
    std::string runtime = "fake";
    return duplicate(render(assemble(&runtime, devicesJSON(results))));
}

char *DLKEngineDeviceSnapshotSyntheticJSON(void) {
    // Invented values, written through the same helpers as a real run. Touches no runtime and no device.
    J mode = J::object();
    mode.set("fourCC", J::str("Hp50"));
    mode.set("name", qOK(J::str("HD 1080p 50 \"synthetic\" \xC3\xA9\\")));
    mode.set("width", J::integer(1920));
    mode.set("height", J::integer(1080));
    J rate = J::object();
    rate.set("duration", J::integer(1000));
    rate.set("timeScale", J::integer(50000));
    mode.set("frameRate", qOK(std::move(rate)));
    mode.set("fieldDominance", J::str(fieldDominanceName(bmdProgressiveFrame)));
    mode.set("flags", J::integer(0));
    J support = J::array();
    support.push(J::object()
                     .set("connection", J::str("SDI"))
                     .set("connectionBit", J::integer(1))
                     .set("pixelFormat", J::str(fourCC(bmdFormat10BitYUV)))
                     .set("flagsRequested", J::integer(0))
                     .set("hr", J::str(hex32(0)))
                     .set("supported", J::boolean(true))
                     .set("actualMode", J::str("Hp50")));
    support.push(J::object()
                     .set("connection", J::str("HDMI"))
                     .set("connectionBit", J::integer(2))
                     .set("pixelFormat", J::str(fourCC(bmdFormat8BitYUV)))
                     .set("flagsRequested", J::integer(0))
                     .set("hr", J::str(hex32(static_cast<uint32_t>(E_FAIL)))));
    mode.set("support", std::move(support));
    J modes = J::array();
    modes.push(std::move(mode));

    J identity = J::object();
    identity.set("modelName", qOK(J::str("Synthetic Device")));
    identity.set("displayName", qOK(J::str("Synthetic Device 1")));
    identity.set("persistentID", qOK(J::integer(1)));
    identity.set("topologicalID", qFail(E_NOTIMPL));
    identity.set("deviceGroupID", qOK(J::integer(0)));
    identity.set("numberOfSubDevices", qOK(J::integer(1)));
    identity.set("subDeviceIndex", qOK(J::integer(0)));
    identity.set("deviceInterface", qOK(J::integer(0x7468756E)));
    identity.set("duplex", qOK(J::integer(0x64786875)));
    identity.set("profileID", qFail(E_NOINTERFACE));

    J attributes = J::object();
    attributes.set("BMDDeckLinkSupportsIdleOutput", qOK(J::boolean(true)));
    attributes.set("BMDDeckLinkVideoInputGainMaximum", qOK(J::real(0.5)));

    J output = J::object();
    output.set("displayModes", qOK(std::move(modes)));
    J status = J::object();
    status.set("bmdDeckLinkStatusBusy", qOK(J::integer(0)));

    J device = J::object();
    device.set("identity", std::move(identity));
    device.set("attributes", std::move(attributes));
    device.set("profiles", qFail(E_NOINTERFACE));
    device.set("output", qOK(std::move(output)));
    device.set("input", qFail(E_NOINTERFACE));
    device.set("status", qOK(std::move(status)));
    device.set("configuration", qFail(E_NOINTERFACE));

    J devices = J::array();
    devices.push(std::move(device));
    std::string runtime = "synthetic";
    return duplicate(render(assemble(&runtime, std::move(devices))));
}
