---
name: New card report
about: Tell us how a DeckLink or UltraStudio device behaves with the kit (working or not)
title: "Card report: <model>"
labels: hardware
---

**Device**
- Model:
- Attached by (Thunderbolt / PCIe / chassis):
- Firmware state in Desktop Video Setup:

**System**
- Desktop Video version:
- macOS version and Mac model:
- Kit version (tag or commit):

**Result**
- [ ] Output works (a monitor or a loopback input showed the picture)
- [ ] Capture works
- [ ] Keyer works (fill + key)
- [ ] Cable pull on air, then replug: output came back
- Modes and pixel formats tried:

**`swift run dlk-health`**
```
```

**`swift run dlk-probe-output --device <hex> --seconds 20`** (it puts a test pattern on the output)
```
```

**`swift run dlk-probe-capture --device <hex> --out frames.jsonl --seconds 20`** (first and last lines, if the device has an input)
```
```

**Anything unusual** (replugs, Desktop Video Setup open, sleep and wake, other apps using the device)
