import XCTest
import AVFoundation
@testable import AudioClipKit

/// Background-priority runs fire timers late, so wait for the outcome instead
/// of a fixed time.
private func spinUntil(timeout: Double = 10, _ isDone: () -> Bool) {
    let end = Date().addingTimeInterval(timeout)
    while !isDone(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
}

/// Playback comes back by itself after another app took the audio (a call,
/// dictation), and only then. Events are simulated by calling the handlers
/// the system notifications lead to.
final class InterruptionResumerTests: XCTestCase {

    private final class Host {
        let resumer = InterruptionResumer()
        var isPlaying = true
        var onHeadphones = true
        var sessionAvailable = true
        var time = Date()
        var resumedCount = 0

        init() {
            resumer.retryDelays = [0.01, 0.01, 0.01]
            resumer.now = { [unowned self] in time }
            resumer.isOnHeadphones = { [unowned self] in onHeadphones }
            resumer.activateSession = { [unowned self] in sessionAvailable }
            resumer.isPlaying = { [unowned self] in isPlaying }
            resumer.pause = { [unowned self] in isPlaying = false }
            resumer.resume = { [unowned self] in isPlaying = true; return true }
            resumer.onResumed = { [unowned self] in resumedCount += 1 }
            resumer.didStartPlaying()
        }

        func userPauses() {
            resumer.cancel()
            isPlaying = false
        }
    }

    /// Not named `run`: a bare `run()` would call XCTestCase's own.
    private func spin(_ seconds: Double = 0.2) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    func testResumesWithoutTheShouldResumeHint() {
        let host = Host()
        host.resumer.interruptionBegan()
        XCTAssertFalse(host.isPlaying)
        XCTAssertTrue(host.resumer.isWaiting)
        spin()
        XCTAssertFalse(host.isPlaying, "must stay quiet while the other app has the audio")
        host.resumer.interruptionEnded(shouldResume: false)
        spin()
        XCTAssertTrue(host.isPlaying)
        XCTAssertFalse(host.resumer.isWaiting)
        XCTAssertEqual(host.resumedCount, 1)
    }

    func testDoesNotResumeWhatWasNotPlaying() {
        let host = Host()
        host.userPauses()
        host.resumer.interruptionBegan()
        host.resumer.interruptionEnded(shouldResume: true)
        spin()
        XCTAssertFalse(host.isPlaying)
    }

    func testDoesNotResumeAfterUserPausesDuringInterruption() {
        let host = Host()
        host.resumer.interruptionBegan()
        host.userPauses()
        host.resumer.interruptionEnded(shouldResume: true)
        spin()
        XCTAssertFalse(host.isPlaying)
    }

    func testDoesNotResumeAfterUserPausesJustAfterInterruptionEnds() {
        let host = Host()
        host.resumer.interruptionBegan()
        host.resumer.interruptionEnded(shouldResume: true)
        host.userPauses()
        spin()
        XCTAssertFalse(host.isPlaying)
    }

    func testUnpluggingHeadphonesPausesForGood() {
        let host = Host()
        host.onHeadphones = false
        host.resumer.headphonesLost()
        XCTAssertFalse(host.isPlaying)
        host.resumer.interruptionEnded(shouldResume: true)
        host.resumer.conditionsChanged()
        host.resumer.willEnterForeground()
        spin()
        XCTAssertFalse(host.isPlaying)
    }

    func testHeadphonesUnpluggedDuringInterruptionStaysPaused() {
        let host = Host()
        host.resumer.interruptionBegan()
        host.onHeadphones = false
        host.resumer.headphonesLost()
        host.resumer.interruptionEnded(shouldResume: true)
        spinUntil { !host.resumer.isWaiting } // out of tries
        spin()
        XCTAssertFalse(host.isPlaying, "must not play out loud")
        XCTAssertFalse(host.resumer.isWaiting)
    }

    func testWaitsForEarbudsToSwitchBackFromTheMicrophone() {
        let host = Host()
        host.resumer.retryDelays = [0.01, 0.2]
        host.resumer.interruptionBegan()
        host.onHeadphones = false
        host.resumer.interruptionEnded(shouldResume: true)
        spin(0.1)
        XCTAssertFalse(host.isPlaying)
        host.onHeadphones = true
        spin(0.4)
        XCTAssertTrue(host.isPlaying)
    }

    func testSpeakerPlaybackResumesOnSpeaker() {
        let host = Host()
        host.onHeadphones = false
        host.resumer.didStartPlaying()
        host.resumer.interruptionBegan()
        host.resumer.interruptionEnded(shouldResume: false)
        spin()
        XCTAssertTrue(host.isPlaying)
    }

    func testLongInterruptionNeedsTheHint() {
        for hint in [false, true] {
            let host = Host()
            host.resumer.interruptionBegan()
            host.time += InterruptionResumer.maxWaitWithoutHint + 1
            host.resumer.interruptionEnded(shouldResume: hint)
            spin()
            XCTAssertEqual(host.isPlaying, hint)
        }
    }

    func testSecondInterruptionBeforeResumingStillResumesOnce() {
        let host = Host()
        host.resumer.interruptionBegan()
        host.resumer.interruptionEnded(shouldResume: false)
        host.resumer.interruptionBegan()
        spin()
        XCTAssertFalse(host.isPlaying)
        host.resumer.interruptionEnded(shouldResume: false)
        spin()
        XCTAssertTrue(host.isPlaying)
        XCTAssertEqual(host.resumedCount, 1)
    }

    func testOpeningTheAppResumesWhenTheEndNeverArrived() {
        let host = Host()
        host.resumer.interruptionBegan()
        host.resumer.willEnterForeground()
        spin()
        XCTAssertTrue(host.isPlaying)
    }

    /// Another app holds the output without iOS reporting an interruption.
    func testEngineFailureKeepsWaitingUntilTheOtherAppIsDone() {
        let host = Host()
        host.sessionAvailable = false
        host.resumer.engineFailed()
        spin()
        XCTAssertFalse(host.isPlaying)
        XCTAssertTrue(host.resumer.isWaiting)
        host.sessionAvailable = true
        host.resumer.conditionsChanged()
        spin()
        XCTAssertTrue(host.isPlaying)
    }
}

/// The same through the real queue player. Plays silence.
final class QueuedPlayerInterruptionTests: XCTestCase {

    private struct Clip: AudioClip {
        let clipID: AnyHashable
        let displayName = "clip"
        let url: URL
        func audioURL() -> URL? { url }
    }

    private var finished: [AnyHashable] = []

    /// Two 1.5 s clips, played in order.
    private func makePlayer(delay: Double = 5) throws -> QueuedClipPlayer<Clip> {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).caf")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 72_000)!
        buffer.frameLength = 72_000
        memset(buffer.floatChannelData![0], 0, 72_000 * MemoryLayout<Float>.size)
        try file.write(from: buffer)

        let player = QueuedClipPlayer(clips: [Clip(clipID: 0, url: url), Clip(clipID: 1, url: url)],
                                      delay: delay, isRepeating: false, randomMode: false)
        player.resumer.retryDelays = [0.05, 0.05]
        player.onClipFinished = { [unowned self] in finished.append($0.clipID) }
        return player
    }

    /// What iOS does: stops the engine, then reports the interruption.
    private func interrupt(_ player: QueuedClipPlayer<Clip>) throws {
        let chain = try XCTUnwrap(Mirror(reflecting: player).children
            .compactMap { $0.value as? AudioEngineChain }.first)
        chain.engine.stop()
        player.resumer.interruptionBegan()
    }

    private func run(_ seconds: Double) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    func testResumesTheSameClipAndCountsItOnce() throws {
        let player = try makePlayer()
        player.play()
        run(0.9)
        try interrupt(player)
        run(1.5)
        XCTAssertTrue(player.isPaused)
        XCTAssertTrue(player.isInterrupted)
        XCTAssertEqual(finished, [], "a cut-off clip must not count as played")

        player.resumer.interruptionEnded(shouldResume: false)
        run(0.4)
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.currentClip?.clipID, 0)
        XCTAssertEqual(finished, [], "should pick up where it stopped")
        run(1.3)
        XCTAssertEqual(finished, [0])
        player.stop()
    }

    func testInterruptionInTheGapPlaysTheNextClipOnce() throws {
        let player = try makePlayer(delay: 1)
        player.play()
        run(2.1)
        XCTAssertEqual(finished, [0])
        XCTAssertNotNil(player.nextTrackAt)
        try interrupt(player)
        run(0.3)
        player.resumer.interruptionEnded(shouldResume: false)
        spinUntil { self.finished.count > 1 }
        run(0.5)
        XCTAssertEqual(finished, [0, 1])
        player.stop()
    }

    func testUserPauseIsNotUndoneByAnInterruption() throws {
        let player = try makePlayer()
        player.play()
        run(0.5)
        player.pause()
        try interrupt(player)
        player.resumer.interruptionEnded(shouldResume: true)
        run(0.5)
        XCTAssertTrue(player.isPaused)
        XCTAssertFalse(player.isPlaying)
        player.stop()
    }

    func testStopDuringInterruptionStaysStopped() throws {
        let player = try makePlayer()
        player.play()
        run(0.5)
        try interrupt(player)
        player.stop()
        player.resumer.interruptionEnded(shouldResume: true)
        run(0.5)
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(player.isInterrupted)
    }

    func testMediaServicesResetCarriesOnWithTheSameClip() throws {
        let player = try makePlayer()
        player.play()
        run(0.9)
        player.handleMediaServicesReset()
        run(0.4)
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.currentClip?.clipID, 0)
        XCTAssertEqual(finished, [])
        run(1.3)
        XCTAssertEqual(finished, [0])
        player.stop()
    }
}
