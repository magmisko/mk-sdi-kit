// The capture probe's re-arm rule (T41, docs/briefs/T41-audit-fixes-inputs.md item 6; docs/measurements/M3-card.md section 5).
//
// The Recorder 3G's SDI input did not lock for whole runs (M0 section 8: MK Studio sees the same on about 1 launch in 5). The
// application cure is `InputController`'s watchdog (Sources/MKWallCore/DeckLink/InputController.swift): no signal for more than a
// wait counted from the enable or from the last frame with a signal -> disable, set the connector again, enable, start; a re-arm
// that did not help doubles the wait.
//
// THIS FILE MIRRORS THAT RULE. The probe is Obj-C++ in DeckLinkKitCore and cannot reach the Swift controller, so the policy is written
// again here with the probe's own numbers (the brief: 1.5 s, then 3 s, then 6 s and no more). The self-test of the probe drives
// exactly this code (`Rearmer`) with a fake input; the checks runs it, with the re-arm switched off as the NEGATIVE CONTROL.
//
// No DeckLink header is needed here, so the self-test links without a device.

#ifndef DLK_PROBE_REARM_HPP
#define DLK_PROBE_REARM_HPP

#include <algorithm>
#include <cstdint>
#include <mutex>

namespace mkprobe {

// The policy: pure arithmetic on a clock the caller passes in (seconds).
class RearmPolicy {
public:
    static constexpr double kBaseSeconds = 1.5;
    static constexpr int kMaxDoublings = 2;  // 1.5, 3, 6, 6, 6 ...

    // The input was enabled (or re-enabled): the silence is counted from now.
    void enabled(double now) {
        std::lock_guard<std::mutex> lock(mutex_);
        silentSince_ = now;
    }

    // A frame arrived (DeckLink thread). A frame with a signal ends the silence and resets the backoff.
    void frame(bool hasSignal, double now) {
        std::lock_guard<std::mutex> lock(mutex_);
        if (hasSignal) {
            silentSince_ = -1;
            consecutive_ = 0;
        } else if (silentSince_ < 0) {
            silentSince_ = now;
        }
    }

    // True when the silence has lasted more than the current wait.
    bool due(double now) const {
        std::lock_guard<std::mutex> lock(mutex_);
        return silentSince_ >= 0 && now - silentSince_ > waitLocked();
    }

    // A re-arm was done: the next wait doubles (at most twice), counted from now.
    void rearmed(double now) {
        std::lock_guard<std::mutex> lock(mutex_);
        consecutive_++;
        silentSince_ = now;
    }

    double waitSeconds() const {
        std::lock_guard<std::mutex> lock(mutex_);
        return waitLocked();
    }
    int consecutive() const {
        std::lock_guard<std::mutex> lock(mutex_);
        return consecutive_;
    }

private:
    double waitLocked() const { return kBaseSeconds * static_cast<double>(1 << std::min(consecutive_, kMaxDoublings)); }

    mutable std::mutex mutex_;
    double silentSince_ = -1;  // < 0: a signal is present
    int consecutive_ = 0;
};

// What a re-arm does to the device, in this order. The probe's version talks to the DeckLink input; the self-test's to a fake.
class RearmOps {
public:
    virtual ~RearmOps() = default;
    virtual int32_t disable() = 0;       // stop the streams, disable video (and audio)
    virtual int32_t setConnector() = 0;  // the held configuration: the input connector again
    virtual int32_t enable() = 0;        // enable video (and audio) with format detection
    virtual int32_t start() = 0;         // start the streams
};

struct RearmReport {
    int32_t disableHr = 0, setHr = 0, enableHr = 0, startHr = 0;
    double waitedSeconds = 0;     // the wait that had run out
    double nextWaitSeconds = 0;   // the wait before the next re-arm
    int count = 0;                // re-arms so far, this one included
};

// Checks the policy and, when it is due, runs the four steps in order. Returns true when it re-armed. The caller logs the report.
class Rearmer {
public:
    explicit Rearmer(bool enabled = true) : enabled_(enabled) {}

    RearmPolicy &policy() { return policy_; }
    int count() const { return count_; }

    bool step(double now, RearmOps &ops, RearmReport &report) {
        if (!enabled_ || !policy_.due(now)) return false;
        report.waitedSeconds = policy_.waitSeconds();
        report.disableHr = ops.disable();
        report.setHr = ops.setConnector();
        report.enableHr = ops.enable();
        report.startHr = ops.start();
        policy_.rearmed(now);
        count_++;
        report.count = count_;
        report.nextWaitSeconds = policy_.waitSeconds();
        return true;
    }

private:
    bool enabled_;
    RearmPolicy policy_;
    int count_ = 0;
};

}  // namespace mkprobe

#endif /* DLK_PROBE_REARM_HPP */
