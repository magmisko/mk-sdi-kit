#ifndef DLK_PROBE_OUTPUT_H
#define DLK_PROBE_OUTPUT_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Output probe core for the M0 loopback experiments (T06, docs/briefs/T06-loopback-probes.md). It opens ONE output device,
   chosen by PersistentID, holds its IDeckLinkConfiguration (connector, SDI Level A/B, idle behaviour: set on the held object,
   read back, never stored in the Desktop Video preferences), schedules frames that each carry an incrementing marker, and
   logs JSON lines on standard output. Run it by hand, at the card; never from an automated check. */

enum {
    DLK_PROBE_END_QUIT = 0,          /* stop playback, disable, release, return */
    DLK_PROBE_END_EXIT = 1,          /* _exit(0) while frames are scheduled */
    DLK_PROBE_END_WAIT_FOR_KILL = 2  /* keep running until killed */
};

typedef struct {
    int64_t persistentID;
    uint32_t mode;         /* BMDDisplayMode FourCC, e.g. 'Hp50' */
    uint32_t pixelFormat;  /* 'BGRA' or '2vuy' */
    int connection;        /* 1 SDI, 2 HDMI */
    int level;             /* -1 keep, 0 Level B, 1 Level A (held, read back) */
    int idle;              /* -1 keep, 0 black, 1 last frame (held, never stored) */
    double seconds;        /* run time before the --end action */
    int end;               /* DLK_PROBE_END_* */
    int allowBusy;         /* 1: go on although the device reports playback busy (the two-processes experiment only) */
    uint32_t seqStart;     /* first marker number */
} DLKProbeOutputOptions;

/* Draws into one frame buffer: marker `seq` always; `initial` != 0 once per frame, first, so the caller can lay the static
   background / patches. `pixelFormat` is the FourCC of the buffer. */
typedef void (*DLKProbeFillFunc)(void *context, uint32_t seq, int initial, void *bytes, int32_t width, int32_t height,
                                    int32_t rowBytes, uint32_t pixelFormat);

/* Exit status: 0 done, 3 setup watchdog, 4 MK Studio is running, 5 device busy, 6 device not found / not an output /
   EnableVideoOutput refused, 7 other setup failure. */
int DLKProbeOutputRun(const DLKProbeOutputOptions *options, DLKProbeFillFunc fill, void *context);

/* Self-test without any device (hidden flag --self-test-callback-thread of the probe): starts a std::thread, which is not
   the DeckLink thread but is just as foreign to the main thread, and calls `fill` on it twice (initial = 1, then 0) on a
   1920x1080 BGRA buffer owned by the helper. Joins and returns 0. It opens no device. */
int DLKProbeOutputSelfTestFill(DLKProbeFillFunc fill, void *context);

/* The schedule rules of the probe (2026-11-29, card runs), pure, for the checks. Depth: frames kept scheduled ahead, at least 3
   even when the device's minimum preroll is 1 (it was 2, and one hiccup longer than 40 ms at 50p left every later frame late).
   Retime: the display time of the next frame after a completion; for a late or dropped one (`late` != 0) it moves the schedule to
   the first frame boundary `depth` frames after the card's playback time (`streamTime`, when it could be read), or one frame on
   when it could not; never back. Mutation (checks only): 1 the old depth of 2, 2 no re-timing, 0 none. */
uint32_t DLKProbeOutputDepth(int64_t minimumPrerollFrames);
int64_t DLKProbeOutputRetime(int64_t next, int64_t frameDuration, int32_t depth, int32_t late, int32_t streamTimeRead, int64_t streamTime);
void DLKProbeOutputSetMutation(int32_t mutation);

#ifdef __cplusplus
}
#endif

#endif /* DLK_PROBE_OUTPUT_H */
