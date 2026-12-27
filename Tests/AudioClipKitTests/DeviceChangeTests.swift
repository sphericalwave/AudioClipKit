import XCTest
import AVFoundation
@testable import AudioClipKit

/// An output device change stops the engine, which drops scheduled audio and
/// reports the cut-off clip as finished. Simulated here by stopping the
/// player's engine directly. Plays silence.
final class DeviceChangeTests: XCTestCase {

    private struct Clip: AudioClip {
        let clipID: AnyHashable
        let displayName = "clip"
        let url: URL
        func audioURL() -> URL? { url }
    }

    private func makeClips() throws -> [Clip] {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).caf")
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 72_000)!
        buffer.frameLength = 72_000
        memset(buffer.floatChannelData![0], 0, 72_000 * MemoryLayout<Float>.size)
        try file.write(from: buffer)
        return [Clip(clipID: 0, url: url), Clip(clipID: 1, url: url)]
    }

    private func engine(of object: Any) throws -> AVAudioEngine {
        for child in Mirror(reflecting: object).children {
            if let engine = child.value as? AVAudioEngine { return engine }
            if let chain = child.value as? AudioEngineChain { return chain.engine }
        }
        throw XCTSkip("no engine")
    }

    private func run(_ seconds: Double) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    func testQueuedPlayerPausedThroughDeviceChangeFinishesSameClipOnResume() throws {
        let player = QueuedClipPlayer(clips: try makeClips(), delay: 5, isRepeating: false, randomMode: false)
        var finished: [AnyHashable] = []
        player.onClipFinished = { finished.append($0.clipID) }
        player.play()
        run(0.8)
        player.pause()
        try engine(of: player).stop()
        run(0.6)
        XCTAssertTrue(player.isPaused)
        XCTAssertEqual(finished, [], "a cut-off clip must not count as played")

        player.resume()
        run(0.5)
        XCTAssertEqual(finished, [], "should pick up where it paused")
        run(1.2)
        XCTAssertEqual(finished, [0])
        player.stop()
    }

    func testQueuedPlayerRestartsClipWhenNotPaused() throws {
        let player = QueuedClipPlayer(clips: try makeClips(), delay: 5, isRepeating: false, randomMode: false)
        var finished: [AnyHashable] = []
        player.onClipFinished = { finished.append($0.clipID) }
        player.play()
        run(0.8)
        try engine(of: player).stop()
        run(0.6)
        XCTAssertEqual(finished, [])
        run(1.5)
        XCTAssertEqual(finished, [0])
        player.stop()
    }

    /// A file with a header but no audio, like a half-downloaded recording.
    private func makeBrokenClip(_ id: Int) throws -> Clip {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).m4a")
        try Data([0, 0, 0, 8, 0x66, 0x74, 0x79, 0x70]).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return Clip(clipID: id, url: url)
    }

    /// Used to retry forever and overflow the stack.
    func testRepeatingQueueWithNothingPlayableStops() throws {
        let player = QueuedClipPlayer(clips: [try makeBrokenClip(8), try makeBrokenClip(9)], delay: 0.1, isRepeating: true)
        player.play()
        XCTAssertFalse(player.isPlaying)
        XCTAssertNil(player.currentClip)
    }

    func testRepeatingQueueSkipsAnUnplayableClip() throws {
        let clips = [try makeBrokenClip(9), try makeClips()[0]]
        let player = QueuedClipPlayer(clips: clips, delay: 0.1, isRepeating: true, randomMode: false)
        var finished: [AnyHashable] = []
        player.onClipFinished = { finished.append($0.clipID) }
        player.play()
        run(4.5)
        XCTAssertEqual(finished, [0, 0])
        XCTAssertTrue(player.isPlaying)
        player.stop()
    }

    func testSequentialPlayerPausedThroughDeviceChangeStaysOnClip() throws {
        let player = SequentialClipPlayer()
        player.play(try makeClips())
        run(0.5)
        player.pause()
        let engine = try engine(of: player)
        engine.stop()
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
        run(0.6)
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.currentIndex, 0)

        player.resume()
        run(0.5)
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.currentIndex, 0)
        run(1.0)
        XCTAssertEqual(player.currentIndex, 1)
        player.stop()
    }
}
