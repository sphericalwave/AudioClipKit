//
//  AudioEngineChain.swift
//  AudioClipKit
//
//  Shared AVAudioEngine playback pipeline: player node → gain EQ → main
//  mixer. `AVAudioUnitEQ.globalGain` (dB) is the gain stage — iOS caps
//  `mainMixerNode.volume` at 1.0, but globalGain supports −96...+24 dB.
//

import AVFoundation

final class AudioEngineChain {
    /// How long to let the output hardware settle after it stopped the engine
    /// before restarting. Also gives a host that pauses on an output device
    /// change time to do so, before anything plays on the new device.
    static let restartDelay: TimeInterval = 0.3

    private(set) var engine = AVAudioEngine()
    private(set) var playerNode = AVAudioPlayerNode()
    private var boostEQ = AVAudioUnitEQ(numberOfBands: 0)

    var gain: Float = 1.0 {
        didSet { boostEQ.globalGain = linearToDB(gain) }
    }

    init() {
        setup()
    }

    private func linearToDB(_ linear: Float) -> Float {
        linear > 0 ? 20 * log10(linear) : -96
    }

    private func setup() {
        engine.attach(playerNode)
        engine.attach(boostEQ)
        engine.connect(playerNode, to: boostEQ, format: nil)
        engine.connect(boostEQ, to: engine.mainMixerNode, format: nil)
        boostEQ.globalGain = linearToDB(gain)
    }

    func start(onError: (Error) -> Void = { _ in }) {
        guard !engine.isRunning else { return }
        engine.prepare()
        do { try engine.start() }
        catch { onError(error) }
    }

    /// A media-services reset leaves every audio object dead: replace them.
    func rebuild() {
        engine = AVAudioEngine()
        playerNode = AVAudioPlayerNode()
        boostEQ = AVAudioUnitEQ(numberOfBands: 0)
        setup()
    }

    /// Stops the node and engine, resets, and reattaches — so `start()` works
    /// again afterwards.
    func fullStop() {
        playerNode.stop()
        if engine.isRunning { engine.stop() }
        engine.reset()
        setup()
    }
}
