import DeckLinkKit
import DeckLinkKitTesting
import Foundation
import Synchronization

// A rig for the output checks: the real OutputSession (gate, counters, held configuration) over the fake SDK with its own thread, and an
// "app" that schedules the next frame from inside onCompletion, as MK Studio does (the card's completion is the clock).

let framePeriod: Duration = .milliseconds(5)
let testDevice = FakeDevice.synthetic(persistentID: 0x1001)
let testID = DeviceID(persistentID: 0x1001)

/// The production judge for 5 ms frames: 25 periods are 125 ms, so the bound is the 300 ms floor. The checks run at background priority,
/// where a sleep of 5 ms can last 100 ms: only the guide's own margin (3x over the benign gaps) keeps them honest.
func fastWatchdog(mutation: WatchdogMutation = .none, clock: KitClock = .mach) -> CompletionWatchdog {
    CompletionWatchdog(framePeriod: framePeriod, prerollFrames: 2, clock: clock, mutation: mutation)
}

final class Rig: @unchecked Sendable {
    /// Rigs are never freed: a negative control that returns from close() under a running callback must not free what it still touches.
    nonisolated(unsafe) static var keepAlive: [Rig] = []
    let fake: FakeDeckLink
    var session: OutputSession
    var pool: FramePool?
    let completions = Counter()
    let flushed = Counter()
    private let streamTime = Atomic<Int64>(0)
    private let tagCounter = Atomic<UInt64>(1)
    private let feeding = Atomic<Bool>(true)
    var lastTags: [UInt64] = []
    private let tagLock = NSLock()
    var onEachCompletion: ((Completion) -> Void)?
    /// False: a flushed frame is not scheduled again (the check then isolates what the flush itself reports).
    var feedsOnFlush = true

    init?(scenario: FakeDeckLink.Scenario = .healthy, feed: Bool = true, device: FakeDevice = testDevice, id: DeviceID = testID,
          clock: KitClock = .mach) {
        fake = FakeDeckLink(devices: [device], framePeriod: framePeriod)
        fake.setScenario(scenario)
        guard let session = try? OutputSession.open(id, factory: fake, clock: clock) else { return nil }
        self.session = session
        feeding.store(feed, ordering: .relaxed)
        install(on: session)
        Rig.keepAlive.append(self)
    }

    func install(on session: OutputSession) {
        session.onCompletion = { [unowned self] completion in
            self.completions.add()
            if completion.result == .flushed { self.flushed.add() }
            tagLock.lock()
            if lastTags.count < 64 { lastTags.append(completion.tag) }
            tagLock.unlock()
            onEachCompletion?(completion)
            // The app's clock: the next frame is scheduled right here, on the SDK thread, with no hop.
            if self.feeding.load(ordering: .relaxed), self.feedsOnFlush || completion.result != .flushed, let frame = completion.frame,
               self.pool?.reserve(frame) == true {
                self.scheduleNext(self.session, frame: frame)
            }
        }
    }

    /// Enables the output, makes the pool, schedules the preroll and starts playback, as an app does. Throws the kit's error.
    func goOnAir(session target: OutputSession? = nil, prerollFrames: Int = 2, audio: Bool = false) throws(DeckLinkError) {
        let session = target ?? self.session
        try session.enableVideo(mode: DisplayMode("Hp50"), pixelFormat: .bgra)
        if audio {
            try session.enableAudio(channels: 2)
            try session.beginAudioPreroll()
        }
        let created = try session.makeFramePool(count: prerollFrames + 4)
        pool = created
        for _ in 0..<prerollFrames {
            if let frame = created.acquire() { scheduleNext(session, frame: frame) }
        }
        if audio { try session.endAudioPreroll() }
        try session.startPlayback(at: 0, timeScale: 50_000)
    }

    func scheduleNext(_ session: OutputSession, frame: FramePool.Frame) {
        let time = streamTime.add(1000, ordering: .relaxed).newValue - 1000
        frame.tag = tagCounter.add(1, ordering: .relaxed).oldValue
        do { try session.schedule(frame, at: time, duration: 1000, timeScale: 50_000) } catch { pool?.recycle(frame) }
    }

    func stopFeeding() { feeding.store(false, ordering: .relaxed) }
    func resumeFeeding() { feeding.store(true, ordering: .relaxed) }

    func close() {
        stopFeeding()
        session.close()
    }
}
