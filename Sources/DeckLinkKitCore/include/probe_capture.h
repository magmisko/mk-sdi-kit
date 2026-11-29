#ifndef DLK_PROBE_CAPTURE_H
#define DLK_PROBE_CAPTURE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Capture probe core for the M0 loopback experiments (T06). Opens ONE input device chosen by PersistentID, enables input
   with format detection and writes one JSON line per frame to `outPath`. Run only by the lead. */

#define DLK_PROBE_MAX_PATCHES 32

typedef struct {
    int64_t persistentID;
    int connection;        /* 1 SDI, 2 HDMI */
    uint32_t pixelFormat;  /* '2vuy', 'v210' or 'BGRA' */
    uint32_t initialMode;  /* mode to start with before format detection takes over, e.g. 'Hp50' */
    double seconds;
    const char *outPath;
    /* T33: 1 = also capture the embedded audio (2 channels, 48 kHz, 32-bit) and log, per burst, the onset against the white flash
       frame: {"event":"avOffset","flashSample":F,"onsetSample":O,"offsetSamples":n,"offsetMs":x,"offsetFrames":y}. Both times are on
       the input's stream clock in 48 kHz samples. Needs 2vuy or BGRA frames. */
    int audio;
    const char *dumpDir;   /* T37: raw frame dump folder, NULL = off */
    int32_t dumpEvery;     /* every Nth frame (<= 0: 50) */
    int32_t dumpMax;       /* at most M frames (<= 0: 10) */
    /* T41: 1 = the re-arm is off (for comparing runs). By default an input with no signal for more than 1.5 s after the enable, or after
       the last signal, is stopped, disabled, given its connector again, enabled and started; the waits are 1.5, 3, then 6 s. Each
       re-arm is a JSON line {"event":"rearm",...}. Mirrors InputController's watchdog (probe_rearm.hpp). */
    int32_t noRearm;
} DLKProbeCaptureOptions;

/* Reads the marker and the patch centres out of a captured frame. Writes the marker number to *marker (-1 when none is
   readable) and 3 integers per patch to `patches` (R,G,B for BGRA; Y,Cb,Cr for 2vuy, and for v210 as 10-bit codes); returns the number of patches. */
typedef int (*DLKProbeAnalyseFunc)(void *context, const void *bytes, int32_t width, int32_t height, int32_t rowBytes,
                                      uint32_t pixelFormat, int32_t *marker, int32_t *patches);

/* Exit status: 0 done, 3 setup watchdog, 4 MK Studio is running, 5 device busy, 6 device not found / not an input /
   EnableVideoInput refused, 7 other failure. */
int DLKProbeCaptureRun(const DLKProbeCaptureOptions *options, DLKProbeAnalyseFunc analyse, void *context);

/* Self-test without any device (hidden flag --self-test-callback-thread of the probe): starts a std::thread and calls
   `analyse` on it once on a 1920x1080 BGRA buffer owned by the helper. Joins and returns 0. It opens no device. */
int DLKProbeCaptureSelfTestAnalyse(DLKProbeAnalyseFunc analyse, void *context);

/* Self-test without any device (hidden flag --self-test-dump-thread): a plain thread offers three fake frames to the dump
   writer. Returns 0 when the files were written by the writer thread, 1 when they were written on the offering ("callback")
   thread, 2 when files are missing. `writeInCallback` != 0 is the deliberate fault of the negative control. */
int DLKProbeCaptureSelfTestDump(const char *dir, int writeInCallback);

/* T41 self-test without any device (hidden flags --self-test-rearm and --self-test-rearm-off): a fake input that never locks until it
   is enabled again is driven on a fake clock through the probe's real re-arm code. `rearmOff` != 0 is the NEGATIVE CONTROL. */
typedef struct {
    int32_t rearms;
    int32_t locked;                /* 1 when the fake input delivered a signal at the end */
    double lockedAtSeconds;        /* fake clock; -1 when it never locked */
    double firstRearmAtSeconds;    /* -1 when there was none */
    int32_t stepsInOrder;          /* 1 when every re-arm was disable, set connector, enable, start in that order */
    double secondWaitSeconds;      /* the wait the policy announced after the first re-arm (3 s) */
} DLKProbeRearmSelfTest;

int DLKProbeCaptureSelfTestRearm(int rearmOff, DLKProbeRearmSelfTest *out);

#ifdef __cplusplus
}
#endif

#endif /* DLK_PROBE_CAPTURE_H */
