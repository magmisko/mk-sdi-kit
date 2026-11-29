#ifndef DLK_CORE_H
#define DLK_CORE_H

#include <stdint.h>

#include "decklink_input.h"
#include "decklink_output.h"
#include "device_snapshot.h"
#include "probe_capture.h"
#include "probe_output.h"

#ifdef __cplusplus
extern "C" {
#endif

/* BLACKMAGIC_DECKLINK_API_VERSION that the engine was built against (0x10000000 for DeckLink SDK 16.0). */
uint32_t DLKEngineDeckLinkHeaderVersion(void);

/* 1 when the DeckLink runtime (DeckLinkAPI.framework from Desktop Video) loads, 0 otherwise. Opens no device. */
uint32_t DLKEngineDeckLinkRuntimeAvailable(void);

#ifdef __cplusplus
}
#endif

#endif /* DLK_CORE_H */
