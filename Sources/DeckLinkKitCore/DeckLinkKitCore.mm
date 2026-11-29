#include "DeckLinkKitCore.h"

#include "DeckLinkAPI.h"
#include "DeckLinkAPIVersion.h"

uint32_t DLKEngineDeckLinkHeaderVersion(void) {
    return BLACKMAGIC_DECKLINK_API_VERSION;
}

uint32_t DLKEngineDeckLinkRuntimeAvailable(void) {
    // Loads DeckLinkAPI.framework through CFBundle and returns an iterator. No device is opened.
    IDeckLinkIterator *iterator = CreateDeckLinkIteratorInstance();
    if (iterator == nullptr) {
        return 0;
    }
    iterator->Release();
    return 1;
}
