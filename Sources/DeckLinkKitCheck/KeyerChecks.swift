import DeckLinkKit
import DeckLinkKitCore
import DeckLinkKitTesting
import Foundation

// v0.1.5: the hardware keyer (DeckLink SDK manual 2.4.8 and 2.5.18, the SDK's KeyerOutput sample). The order is EnableVideoOutput, then
// IDeckLinkKeyer::Enable and SetLevel; a keyer set before the output is enabled is kept and written after it, and again after a
// re-open (otherwise a re-opened card plays fill without key). Fill on SDI channel A, key on channel B.

private let keyingDevice = FakeDevice.synthetic(persistentID: 0x1001, modelName: "UltraStudio HD Mini", displayName: "UltraStudio HD Mini",
                                                externalKeying: true)

private func keyerOrderOutcome() -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig(feed: false, device: keyingDevice) else { return Outcome(problems: ["rig"]) }
    defer { rig.close() }
    do {
        try rig.session.setKeyer(KeyerSetting(external: true, level: 255))   // before enableVideo: kept, written after
        outcome.expect(rig.fake.backends.first?.keyer == nil, "the keyer was switched on before the video output")
        try rig.session.enableVideo(mode: DisplayMode("Hp50"), pixelFormat: .bgra)
        let calls = rig.fake.backends.first?.calls ?? []
        if let enableAt = calls.firstIndex(of: "EnableVideoOutput"), let keyerAt = calls.firstIndex(of: "KeyerEnable") {
            outcome.expect(enableAt < keyerAt, "IDeckLinkKeyer::Enable came before EnableVideoOutput: \(calls)")
        } else {
            outcome.expect(false, "no EnableVideoOutput or KeyerEnable in \(calls)")
        }
        outcome.expect(rig.fake.backends.first?.keyer == KeyerSetting(external: true, level: 255),
                       "the keyer is \(String(describing: rig.fake.backends.first?.keyer)), not external at 255")
        rig.session.disableVideo()
        outcome.expect(rig.fake.backends.first?.keyer == nil, "the keyer stays on after the video output was disabled")
    } catch {
        outcome.expect(false, "\(error)")
    }
    return outcome
}

/// The card stalls with the keyer on; the guard's re-open must bring the keyer back on the new session.
private func keyerReopenOutcome() -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig(scenario: .neverCompletes, device: keyingDevice) else { return Outcome(problems: ["rig"]) }
    let guardian = OutputGuard(session: rig.session, watchdog: fastWatchdog(clock: rig.session.clock), wake: .ownDeadline, factory: rig.fake)
    defer { guardian.shutdown(); rig.close() }
    let done = Counter()
    guardian.onStall = { _ in
        rig.fake.setScenario(.healthy)
        DispatchQueue.global().async {
            _ = guardian.reopen {
                rig.session = guardian.session
                try rig.goOnAir()
            }
            done.add()
        }
    }
    do {
        try rig.session.setKeyer(KeyerSetting(external: true, level: 200))
        try rig.goOnAir()
    } catch { return Outcome(problems: ["go on air: \(error)"]) }
    guard wait(seconds: 6, until: { done.count > 0 }) else {
        outcome.expect(false, "no stall, so no re-open")
        return outcome
    }
    outcome.expect(rig.fake.backends.count == 2, "\(rig.fake.backends.count) backends, not 2")
    outcome.expect(rig.fake.backends.last?.keyer == KeyerSetting(external: true, level: 200),
                   "after the re-open the keyer is \(String(describing: rig.fake.backends.last?.keyer)): fill without key on air")
    return outcome
}

private func noKeyerOutcome() -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig(feed: false) else { return Outcome(problems: ["rig"]) }   // the Monitor 3G: no keyer
    defer { rig.close() }
    do {
        try rig.session.setKeyer(KeyerSetting(external: true))
        try rig.session.enableVideo(mode: DisplayMode("Hp50"), pixelFormat: .bgra)
        outcome.expect(false, "a device without a keyer accepted external keying")
    } catch {
        outcome.expect(error.isUnsupported, "a device without a keyer answered \(error), not unsupported")
        let calls = rig.fake.backends.first?.calls ?? []
        // v0.2.0: refused from the capabilities before the output is enabled; an older kit released it after the bridge refused.
        outcome.expect(rig.fake.backends.first?.isVideoEnabled == false, "the output stayed enabled after the keyer was refused: \(calls)")
        outcome.expect(rig.session.heldKeyer == nil, "the refused keyer is still held for a re-open")
    }
    return outcome
}

// ---- v0.2.0 audit (phase 1): the card and the held setting must never disagree, and fill never goes out without its key ----------

private let keyerA = KeyerSetting(external: true, level: 255)
private let keyerB = KeyerSetting(external: true, level: 128)

/// Finding 1: a change of the keyer on a live output that the card refuses. Before v0.2.0 the session dropped the held setting
/// (`heldKeyer = nil`) while the card still keyed with the old one (Enable refused), or while the bridge had switched the keyer off
/// (SetLevel refused): fill without key on air, and a re-open without a keyer. Now the old setting is written again and stays held.
private func refusedLiveChangeOutcome(step: String) -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig(feed: false, device: keyingDevice) else { return Outcome(problems: ["rig"]) }
    defer { rig.close() }
    do {
        try rig.session.setKeyer(keyerA)
        try rig.session.enableVideo(mode: DisplayMode("Hp50"), pixelFormat: .bgra)
    } catch { return Outcome(problems: ["enable: \(error)"]) }
    guard let card = rig.fake.backends.first else { return Outcome(problems: ["no backend"]) }
    card.failNextKeyerStep(step, hr: Int32(bitPattern: 0x8000_4005))
    do {
        try rig.session.setKeyer(keyerB)
        outcome.expect(false, "the refused change (\(step)) did not throw")
    } catch {}
    outcome.expect(rig.session.heldKeyer == card.keyer,
                   "after a refused \(step) the session holds \(String(describing: rig.session.heldKeyer)) but the card keys \(String(describing: card.keyer))")
    outcome.expect(!(card.isVideoEnabled && card.keyer == nil), "after a refused \(step) the card plays BGRA fill without key")
    outcome.expect(card.keyer == keyerA, "after a refused \(step) the card keys \(String(describing: card.keyer)), not the old setting")
    return outcome
}

/// Finding 1, the consequence the plan names: after a refused live change the stall's re-open must still key.
private func refusedLiveChangeThenReopenOutcome() -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig(scenario: .neverCompletes, device: keyingDevice) else { return Outcome(problems: ["rig"]) }
    let guardian = OutputGuard(session: rig.session, watchdog: fastWatchdog(clock: rig.session.clock), wake: .ownDeadline, factory: rig.fake)
    defer { guardian.shutdown(); rig.close() }
    let done = Counter()
    guardian.onStall = { _ in
        rig.fake.setScenario(.healthy)
        DispatchQueue.global().async {
            _ = guardian.reopen {
                rig.session = guardian.session
                try rig.goOnAir()
            }
            done.add()
        }
    }
    do {
        try rig.session.setKeyer(keyerA)
        try rig.goOnAir()
    } catch { return Outcome(problems: ["go on air: \(error)"]) }
    rig.fake.backends.first?.failNextKeyerStep("KeyerEnable", hr: Int32(bitPattern: 0x8000_4005))
    do { try rig.session.setKeyer(keyerB) } catch {}
    guard wait(seconds: 6, until: { done.count > 0 }) else {
        outcome.expect(false, "no stall, so no re-open")
        return outcome
    }
    outcome.expect(rig.fake.backends.count == 2, "\(rig.fake.backends.count) backends, not 2")
    outcome.expect(rig.fake.backends.last?.keyer == keyerA,
                   "after a refused live change and a re-open the keyer is \(String(describing: rig.fake.backends.last?.keyer)): fill without key")
    return outcome
}

/// Finding 1, the last resort: the old setting cannot be written again either. The keyer goes off and the output is released, as in
/// `enableVideo`: nothing is held, and no fill goes out without its key.
private func refusedLiveChangeNoRestoreOutcome() -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig(feed: false, device: keyingDevice) else { return Outcome(problems: ["rig"]) }
    defer { rig.close() }
    do {
        try rig.session.setKeyer(keyerA)
        try rig.session.enableVideo(mode: DisplayMode("Hp50"), pixelFormat: .bgra)
    } catch { return Outcome(problems: ["enable: \(error)"]) }
    guard let card = rig.fake.backends.first else { return Outcome(problems: ["no backend"]) }
    rig.fake.setScenario(.failsCall("KeyerEnable", Int32(bitPattern: 0x8000_4005)))
    do {
        try rig.session.setKeyer(keyerB)
        outcome.expect(false, "the refused change did not throw")
    } catch {}
    rig.fake.setScenario(.healthy)
    outcome.expect(rig.session.heldKeyer == nil, "the session still holds \(String(describing: rig.session.heldKeyer)) after the output was released")
    outcome.expect(!card.isVideoEnabled, "the card's video output is still enabled (keyer \(String(describing: card.keyer)))")
    outcome.expect(card.keyer == nil, "the card still keys \(String(describing: card.keyer)) after the output was released")
    return outcome
}

/// Finding 3: the keyer keys from the alpha of BGRA frames, and only where the device says it can key. Before v0.2.0 the kit wrote the
/// keyer whatever the pixel format and mode, so a 2vuy output (no alpha) or a mode the device cannot key went on air "keyed".
private func formatCheckOutcome() -> Outcome {
    var outcome = Outcome()
    // a) 2vuy has no alpha: refused before the card is touched.
    if let rig = Rig(feed: false, device: keyingDevice) {
        do {
            try rig.session.setKeyer(keyerA)
            try rig.session.enableVideo(mode: DisplayMode("Hp50"), pixelFormat: .yuv2vuy)
            outcome.expect(false, "external keying of 2vuy frames was accepted")
        } catch {
            outcome.expect(error.isUnsupported, "keying 2vuy answered \(error), not unsupported")
        }
        let card = rig.fake.backends.first
        outcome.expect(card?.isVideoEnabled == false && card?.keyer == nil, "a 2vuy output was left enabled after the keyer was refused")
        outcome.expect(rig.session.heldKeyer == nil, "the refused keyer is still held")
        rig.close()
    } else { outcome.expect(false, "rig a") }
    // b) a device whose keying probe says no for every format (BGRA fill without a keyable mode).
    let noKeyableMode = FakeDevice.synthetic(persistentID: 0x1001, modelName: "UltraStudio HD Mini", displayName: "UltraStudio HD Mini",
                                             externalKeying: true, keyablePixelFormats: [])
    if let rig = Rig(feed: false, device: noKeyableMode) {
        do {
            try rig.session.setKeyer(keyerA)
            try rig.session.enableVideo(mode: DisplayMode("Hp50"), pixelFormat: .bgra)
            outcome.expect(false, "keying in a mode the device does not report as keyable was accepted")
        } catch {
            outcome.expect(error.isUnsupported, "keying a mode that cannot key answered \(error), not unsupported")
        }
        outcome.expect(rig.fake.backends.first?.isVideoEnabled == false, "the output was left enabled after the keyer was refused")
        rig.close()
    } else { outcome.expect(false, "rig b") }
    // c) a live output in 2vuy without a keyer: setKeyer refuses and changes nothing.
    if let rig = Rig(feed: false, device: keyingDevice) {
        do {
            try rig.session.enableVideo(mode: DisplayMode("Hp50"), pixelFormat: .yuv2vuy)
            try rig.session.setKeyer(keyerA)
            outcome.expect(false, "a live 2vuy output accepted the keyer")
        } catch {
            outcome.expect(error.isUnsupported, "a live 2vuy output answered \(error), not unsupported")
        }
        let card = rig.fake.backends.first
        outcome.expect(card?.keyer == nil && rig.session.heldKeyer == nil, "the keyer is on or held for a 2vuy output")
        outcome.expect(card?.isVideoEnabled == true, "a refused keyer on a live unkeyed output took that output off air")
        rig.close()
    } else { outcome.expect(false, "rig c") }
    return outcome
}

/// Finding 2: `disableKeyer()` dropped the card's answer. A refused Disable leaves the card keying; the app must hear it.
private func disableResultOutcome() -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig(feed: false, device: keyingDevice) else { return Outcome(problems: ["rig"]) }
    defer { rig.close() }
    do {
        try rig.session.setKeyer(keyerA)
        try rig.session.enableVideo(mode: DisplayMode("Hp50"), pixelFormat: .bgra)
    } catch { return Outcome(problems: ["enable: \(error)"]) }
    guard let card = rig.fake.backends.first else { return Outcome(problems: ["no backend"]) }
    card.failNextKeyerStep("KeyerDisable", hr: Int32(bitPattern: 0x8000_4005))
    let refused = rig.session.disableKeyer()
    outcome.expect(refused != .ok, "a refused IDeckLinkKeyer::Disable was reported as \(refused)")
    outcome.expect(rig.session.heldKeyer == nil, "the keyer is still held after disableKeyer")
    let accepted = rig.session.disableKeyer()
    outcome.expect(accepted == .ok && card.keyer == nil, "a second, accepted disable answered \(accepted), keyer \(String(describing: card.keyer))")
    return outcome
}

/// Extra finding A: the SDI Level was written before the keyer. When the level write failed, `enableVideo` threw with the BGRA output
/// enabled and the keyer never written: fill without key. The keyer now comes first (the order LiveSub verified on the card: the keyer
/// inside `enableVideo`, the level after it).
private func levelFailureOutcome() -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig(feed: false, device: keyingDevice) else { return Outcome(problems: ["rig"]) }
    defer { rig.close() }
    do {
        try rig.session.setSDILevel(.a)
        try rig.session.setKeyer(keyerA)
    } catch { return Outcome(problems: ["hold: \(error)"]) }
    rig.fake.setScenario(.failsCall("SetFlag", Int32(bitPattern: 0x8000_4005)))
    var thrown: DeckLinkError?
    do {
        try rig.session.enableVideo(mode: DisplayMode("Hp50"), pixelFormat: .bgra)
        outcome.expect(false, "the refused level write did not throw")
    } catch { thrown = error }
    rig.fake.setScenario(.healthy)
    let card = rig.fake.backends.first
    outcome.expect(!(card?.isVideoEnabled == true && card?.keyer == nil), "a refused SDI Level left BGRA fill on air without key")
    let calls = card?.calls ?? []
    if let keyerAt = calls.firstIndex(of: "KeyerEnable"), let levelAt = calls.firstIndex(of: "SetFlag") {
        outcome.expect(keyerAt < levelAt, "the SDI Level was written before the keyer: \(calls)")
    } else {
        outcome.expect(false, "KeyerEnable and SetFlag must both be called, keyer first: \(calls)")
    }
    outcome.expect(thrown?.call == "SetFlag(smpteLevelAOutput)", "the thrown error names \(String(describing: thrown?.call)), not the SDI Level write")
    return outcome
}

/// Review finding 1: a refused `enableVideo` on an output that is ALREADY enabled and keyed must change nothing that is held: the card
/// keeps keying, and the stall's re-open copies `heldKeyer`.
private func refusedEnableOnLiveOutcome() -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig(feed: false, device: keyingDevice) else { return Outcome(problems: ["rig"]) }
    defer { rig.close() }
    do {
        try rig.session.setKeyer(keyerA)
        try rig.session.enableVideo(mode: DisplayMode("Hp50"), pixelFormat: .bgra)
    } catch { return Outcome(problems: ["enable: \(error)"]) }
    guard let card = rig.fake.backends.first else { return Outcome(problems: ["no backend"]) }
    do {
        try rig.session.enableVideo(mode: DisplayMode("Hp50"), pixelFormat: .yuv2vuy)
        outcome.expect(false, "a second enableVideo (2vuy) on a keyed live output did not throw")
    } catch {}
    outcome.expect(card.keyer == keyerA, "the card keys \(String(describing: card.keyer)), not the old setting")
    outcome.expect(rig.session.heldKeyer == keyerA && rig.session.heldKeyer == card.keyer,
                   "the session holds \(String(describing: rig.session.heldKeyer)) while the card keys \(String(describing: card.keyer)): a re-open plays fill without key")
    return outcome
}

/// Review finding 2: SetLevel refused, then the bridge's rollback Disable refused too: the card may still be keying and the bridge must
/// know it, so a later `disableKeyer()` and the release really reach the card.
private func rollbackDisableFailsOutcome() -> Outcome {
    var outcome = Outcome()
    guard let rig = Rig(feed: false, device: keyingDevice) else { return Outcome(problems: ["rig"]) }
    defer { rig.close() }
    do { try rig.session.enableVideo(mode: DisplayMode("Hp50"), pixelFormat: .bgra) } catch { return Outcome(problems: ["enable: \(error)"]) }
    guard let card = rig.fake.backends.first else { return Outcome(problems: ["no backend"]) }
    card.failNextKeyerStep("KeyerSetLevel", hr: Int32(bitPattern: 0x8000_4005))
    card.failNextKeyerStep("KeyerRollbackDisable", hr: Int32(bitPattern: 0x8000_4005))
    do {
        try rig.session.setKeyer(keyerA)
        outcome.expect(false, "the refused SetLevel did not throw")
    } catch {}
    outcome.expect(card.keyer != nil, "the model is wrong: the card should still be keying after the double failure")
    let answer = rig.session.disableKeyer()
    outcome.expect(answer == .ok && card.keyer == nil,
                   "after SetLevel and the rollback Disable failed, disableKeyer() answered \(answer) and the card keys \(String(describing: card.keyer)): the call never reached the card")
    // And the release: a second double failure, then releaseOutput must send Disable.
    guard rig.session.heldKeyer == nil else { return outcome }
    card.failNextKeyerStep("KeyerSetLevel", hr: Int32(bitPattern: 0x8000_4005))
    card.failNextKeyerStep("KeyerRollbackDisable", hr: Int32(bitPattern: 0x8000_4005))
    do { try rig.session.setKeyer(keyerA) } catch {}
    let disablesBefore = card.calls.filter { $0 == "KeyerDisable" }.count
    rig.session.releaseOutput()
    let disablesAfter = card.calls.filter { $0 == "KeyerDisable" }.count
    outcome.expect(disablesAfter > disablesBefore, "releaseOutput skipped the keyer's Disable although the card may still be keying")
    return outcome
}

/// Review finding 2, the real bridge: the same double failure over a fake IDeckLinkKeyer (no card).
private func bridgeRollbackOutcome(mutation: Int32) -> Outcome {
    var outcome = Outcome()
    let answer = mkdl_debug_keyer_rollback(mutation)
    outcome.expect(answer == 0, "the bridge's keyer steps answered \(answer) (1: a later disable never reached the card, 2: still keying)")
    return outcome
}

func runKeyerAuditChecks() {
    section("Keyer audit (v0.2.0): refused changes, formats, results, order")
    var good = refusedLiveChangeOutcome(step: "KeyerEnable")
    check("a live keyer change refused by IDeckLinkKeyer::Enable keeps the old keyer on the card and held", good.ok, detail: good.reason)
    good = refusedLiveChangeOutcome(step: "KeyerSetLevel")
    check("a live keyer change refused by SetLevel (the bridge disabled the keyer) restores the old keyer", good.ok, detail: good.reason)
    OutputSession.mutation = .refusedKeyerChangeDropsHeld
    var bad = refusedLiveChangeOutcome(step: "KeyerSetLevel")
    OutputSession.mutation = .none
    negativeControl("a refused live change that drops the held keyer (the v0.1.5 behaviour)", caught: !bad.ok, reason: bad.reason)
    good = refusedLiveChangeThenReopenOutcome()
    check("after a refused live change, the stall's re-open still switches the keyer on", good.ok, detail: good.reason)
    OutputSession.mutation = .refusedKeyerChangeDropsHeld
    bad = refusedLiveChangeThenReopenOutcome()
    OutputSession.mutation = .none
    negativeControl("a refused live change that forgets the keyer for the re-open", caught: !bad.ok, reason: bad.reason)
    good = refusedLiveChangeNoRestoreOutcome()
    check("when the old keyer cannot be written again either, the output is released and nothing is held", good.ok, detail: good.reason)

    good = formatCheckOutcome()
    check("the keyer is refused (.unsupported) for 2vuy, for a mode the device cannot key, and on a live 2vuy output", good.ok,
          detail: good.reason)
    OutputSession.mutation = .keyerSkipsFormatCheck
    bad = formatCheckOutcome()
    OutputSession.mutation = .none
    negativeControl("a kit that writes the keyer whatever the pixel format and mode", caught: !bad.ok, reason: bad.reason)

    good = disableResultOutcome()
    check("disableKeyer reports a refused IDeckLinkKeyer::Disable", good.ok, detail: good.reason)
    OutputSession.mutation = .disableKeyerHidesResult
    bad = disableResultOutcome()
    OutputSession.mutation = .none
    negativeControl("a disableKeyer that drops the card's answer", caught: !bad.ok, reason: bad.reason)

    good = levelFailureOutcome()
    check("a refused SDI Level never leaves BGRA fill on air without key (the keyer is written first)", good.ok, detail: good.reason)
    OutputSession.mutation = .levelBeforeKeyer
    bad = levelFailureOutcome()
    OutputSession.mutation = .none
    negativeControl("an enableVideo that writes the SDI Level before the keyer", caught: !bad.ok, reason: bad.reason)

    // Review round (v0.2.0 audit, second pass).
    good = refusedEnableOnLiveOutcome()
    check("a refused enableVideo on an output that is already enabled and keyed leaves the held keyer as the card has it", good.ok, detail: good.reason)
    OutputSession.mutation = .enableRefusalForgetsHeldKeyer
    bad = refusedEnableOnLiveOutcome()
    OutputSession.mutation = .none
    negativeControl("an enableVideo whose refusal forgets the held keyer of a live output", caught: !bad.ok, reason: bad.reason)

    good = rollbackDisableFailsOutcome()
    check("when SetLevel and the rollback Disable both fail, a later disableKeyer() and the release still reach the card", good.ok, detail: good.reason)
    FakeOutputBackend.bridgeForgetsFailedRollback = true
    bad = rollbackDisableFailsOutcome()
    FakeOutputBackend.bridgeForgetsFailedRollback = false
    negativeControl("a bridge that forgets the keyer although the rollback Disable failed", caught: !bad.ok, reason: bad.reason)
    good = bridgeRollbackOutcome(mutation: 0)
    check("the real bridge keeps the keyer marked on when the rollback Disable fails (over a fake IDeckLinkKeyer)", good.ok, detail: good.reason)
    bad = bridgeRollbackOutcome(mutation: 1)
    negativeControl("a bridge whose keyer flag drops although the rollback Disable failed", caught: !bad.ok, reason: bad.reason)
}

func runKeyerChecks() {
    section("Keyer (v0.1.5): order, re-open, capabilities")
    var good = keyerOrderOutcome()
    check("the keyer is switched on AFTER EnableVideoOutput even when asked before, and off with the output", good.ok, detail: good.reason)
    good = noKeyerOutcome()
    check("a device without a keyer refuses keying with .unsupported, releases the output and holds nothing", good.ok, detail: good.reason)
    good = keyerReopenOutcome()
    check("a re-open after a stall switches the held keyer on again", good.ok, detail: good.reason)
    OutputSession.mutation = .enableForgetsHeldKeyer
    let bad = keyerReopenOutcome()
    OutputSession.mutation = .none
    negativeControl("an enableVideo that forgets the held keyer", caught: !bad.ok, reason: bad.reason)

    let keying = keyingDevice.capabilities
    let plain = testDevice.capabilities
    check("the snapshot's keyer attributes reach the capabilities", keying.supportsExternalKeying && keying.supportsInternalKeying
          && !plain.supportsExternalKeying && !plain.supportsInternalKeying)
    let keyable = keying.outputMode("Hp50")?.keyingPixelFormats[.sdi] ?? []
    check("modes the device can key are read from the keying probe (Hp50 keys BGRA on SDI)", keyable.contains("BGRA"),
          detail: "keyable \(keyable)")
    check("a device without a keyer has no keyable modes", plain.outputModes.allSatisfy { $0.keyingPixelFormats.isEmpty })
}
