//
//  SequentialClipPlayer.swift
//  AudioClipKit
//
//  Plays a list of `AudioClip`s in order, one after the next. Deliberately
//  simpler than MindHeist's queue engine (no shuffle / pan / gaps) —
//  sequential walk-through playback is all this needs.
//
//  Built on AVAudioEngine (not AVAudioPlayer) so playback can be *boosted*
//  above the source level: `AVAudioPlayer.volume` and `mainMixerNode.volume`
//  are both capped at 1.0 by iOS, whereas the EQ node's `globalGain` (dB)
//  supports −96…+24 dB — the same gain stage MindHeist uses. Each clip's
//  finish advances to the next; finishing the last fires `onFinishedAll`
//  (hosts use this to log a "review").
//

import SwiftUI
import AVFoundation
#if os(iOS)
import UIKit
#endif

public final class SequentialClipPlayer: NSObject, ObservableObject {

    /// Index of the clip currently playing (or last played). Drives the host's
    /// synced image/name display.
    @Published public private(set) var currentIndex = 0
    @Published public private(set) var isPlaying = false
    /// Progress (0...1) within the current clip.
    @Published public private(set) var progress: Double = 0
    /// When the current clip is estimated to finish — nil while paused/stopped.
    /// Drives a host's "time remaining" countdown display.
    @Published public private(set) var estimatedEndDate: Date?

    /// Fired once when the whole sequence plays to the end.
    public var onFinishedAll: (() -> Void)?
    /// Fired as each clip begins, with its index.
    public var onAdvance: ((Int) -> Void)?
    /// Fired as a silent gap begins — between clips, or a `play(_:leadingGap:)`
    /// lead-in — with the index of the clip it precedes and the gap's length.
    /// Not re-fired when a paused gap resumes. A host can fill the silence
    /// (a short spoken cue, say) knowing nothing else is playing.
    public var onGapBegan: ((_ beforeIndex: Int, _ seconds: Double) -> Void)?
    /// Diagnostic sink. Assign to route logs into a host's logger.
    public var log: (String) -> Void = { _ in }

    /// Player + engine state, for a host's diagnostic log. Mirrors
    /// `QueuedClipPlayer.diagnosticDescription` so background-playback issues
    /// read the same across both engines.
    public var diagnosticDescription: String {
        "isPlaying=\(isPlaying) isPaused=\(isPaused) engine.running=\(engine.isRunning) "
            + "node.playing=\(playerNode.isPlaying) index=\(currentIndex)/\(clips.count) "
            + "currentDuration=\(currentDuration)"
    }

    /// Linear playback gain. 1.0 = unity (source level); values >1 boost louder
    /// than the recording (routed through the EQ node's `globalGain`). Applied
    /// live — changing it mid-playback takes effect immediately.
    public var gain: Float = 1.0 {
        didSet { boostEQ.globalGain = linearToDB(gain) }
    }

    /// Silence inserted between clips. 0 = no gap (default). Takes effect on
    /// the next advance to a new clip.
    public var gapSeconds: Double = 0

    /// Optional stage between the gain EQ and the main mixer — a spatial
    /// placement stage, say. Called with the player's engine every time the
    /// chain is wired (on assignment, and after each configuration change):
    /// attach and wire whatever it needs, and return the node the gain stage
    /// should feed. Nil (the default) feeds the main mixer directly. Assign
    /// while stopped.
    public var outputStage: ((AVAudioEngine) -> AVAudioNode)? {
        didSet { connectChain() }
    }

    // AVAudioEngine pipeline: playerNode → boostEQ (gain stage) → mainMixer.
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let boostEQ = AVAudioUnitEQ(numberOfBands: 0)

    private var clips: [any AudioClip] = []
    private var currentFile: AVAudioFile?
    private var currentDuration: Double = 0
    private var progressTimer: Timer?
    private var isPaused = false
    /// Set when an output hardware change stopped the engine while paused,
    /// which drops the scheduled audio: resuming has to schedule it again.
    private var scheduleLost = false

    // Silent-gap state between clips. `pendingIndex` is non-nil only while
    // waiting out a gap before `startClip(at:)` for that index.
    private var gapTimer: Timer?
    private var pendingIndex: Int?
    private var gapStartDate: Date?
    private var gapAccumulated: Double = 0
    /// Full length of the gap being waited out — `gapSeconds` between clips,
    /// or `play(_:leadingGap:)`'s lead-in — so a resume mid-gap waits out the
    /// rest of *that* gap.
    private var gapLength: Double = 0

    // Bumped whenever the schedule changes (advance / stop). A file-finished
    // completion callback only advances if its captured token still matches —
    // this discards the stray callback that `playerNode.stop()` fires when we
    // tear down or skip to the next clip.
    private var generation = 0

    // Wall-clock progress tracking across pause/resume (an AVAudioPlayerNode has
    // no simple currentTime; MindHeist tracks the same way).
    private var trackStartDate: Date?
    private var accumulatedSeconds: Double = 0

    public var clipCount: Int { clips.count }

    public override init() {
        super.init()
        setupEngine()
        registerInterruptionObserver()
        registerConfigurationChangeObserver()
        registerLifecycleObservers()
    }

    private func linearToDB(_ linear: Float) -> Float {
        linear > 0 ? 20 * log10(linear) : -96
    }

    private func setupEngine() {
        engine.attach(playerNode)
        engine.attach(boostEQ)
        connectChain()
        boostEQ.globalGain = linearToDB(gain)
    }

    /// Wires playerNode → boostEQ → (outputStage →) mainMixer at the engine's
    /// current format.
    /// Re-run after a configuration change, when the old connections are
    /// stale (the hardware format they were made against is gone).
    ///
    /// Returns false when the hardware isn't describable yet — a
    /// configuration change fires while the old route is still coming apart,
    /// and until it settles the output format reads back as 0 Hz. Connecting
    /// against a format like that raises an Objective-C exception, which
    /// Swift cannot catch and which takes the process with it.
    @discardableResult
    private func connectChain() -> Bool {
        let format = engine.outputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            log("connectChain skipped — no usable output format "
                + "(sr=\(format.sampleRate) ch=\(format.channelCount))")
            return false
        }
        engine.connect(playerNode, to: boostEQ, format: nil)
        engine.connect(boostEQ, to: outputStage?(engine) ?? engine.mainMixerNode, format: nil)
        return true
    }

    /// Starts the engine if it isn't already running. Returns whether the
    /// engine is running afterwards — callers must check, because
    /// `AVAudioPlayerNode.play()` on a stopped engine raises an Objective-C
    /// exception, which Swift cannot catch and which kills the app.
    ///
    /// A first failure is usually the session having been taken away (an
    /// interruption that ended without `.shouldResume`, a route change that
    /// deactivated us), so re-arm it and try once more before giving up.
    @discardableResult
    private func startEngine() -> Bool {
        if engine.isRunning { return true }
        engine.prepare()
        do {
            try engine.start()
            return true
        } catch {
            log("engine start failed: \(error.localizedDescription) — re-arming session")
        }
        AudioSessionConfigurator.configureForPlayback()
        do {
            try engine.start()
            return true
        } catch {
            log("engine start failed after re-arming session: \(error.localizedDescription)")
            return false
        }
    }

    /// Start playing `clips` from the top. An empty list is a no-op (it does
    /// NOT count as a completed run).
    ///
    /// `leadingGap` waits out that much silence before the first clip, exactly
    /// like the `gapSeconds` gap between clips: the player reports
    /// `isPlaying`, pauses and resumes mid-gap, and keeps the engine running so
    /// a backgrounded app isn't suspended during the silence. Hosts that chain
    /// sequences back-to-back from `onFinishedAll` pass their gap here so the
    /// pause between the last clip of one sequence and the first of the next
    /// isn't dropped.
    public func play(_ clips: [any AudioClip], leadingGap: Double = 0) {
        stop()
        self.clips = clips
        guard !clips.isEmpty else { return }
        AudioSessionConfigurator.configureForPlayback()
        // Wired once more now the session is armed, in case the stage was
        // assigned before the hardware could be described.
        if outputStage != nil { connectChain() }
        startEngine()
        currentIndex = 0
        if leadingGap > 0 {
            isPlaying = true
            isPaused = false
            beginGap(before: 0, length: leadingGap)
        } else {
            startClip(at: 0)
        }
    }

    public func pause() {
        guard isPlaying else { return }
        if pendingIndex != nil {
            gapTimer?.invalidate()
            gapTimer = nil
            if let start = gapStartDate {
                gapAccumulated += Date().timeIntervalSince(start)
                gapStartDate = nil
            }
        } else if let start = trackStartDate {
            accumulatedSeconds += Date().timeIntervalSince(start)
            trackStartDate = nil
        }
        playerNode.pause()
        isPlaying = false
        isPaused = true
        estimatedEndDate = nil
        stopProgressTimer()
    }

    public func resume() {
        guard isPaused else { return }
        if let index = pendingIndex {
            isPlaying = true
            isPaused = false
            let remaining = max(gapLength - gapAccumulated, 0)
            gapStartDate = Date()
            estimatedEndDate = gapStartDate!.addingTimeInterval(remaining)
            scheduleGapTimer(remaining: remaining, index: index)
            return
        }
        guard currentFile != nil else { return }
        AudioSessionConfigurator.configureForPlayback()
        if scheduleLost { connectChain() }
        guard startEngine() else {
            log("resume aborted — engine would not start \(diagnosticDescription)")
            return
        }
        if scheduleLost {
            startClip(at: currentIndex,
                      offset: min(accumulatedSeconds, max(currentDuration - 0.1, 0)),
                      resuming: true)
            return
        }
        playerNode.play()
        isPlaying = true
        isPaused = false
        trackStartDate = Date()
        estimatedEndDate = trackStartDate!.addingTimeInterval(currentDuration - accumulatedSeconds)
        startProgressTimer()
    }

    public func stop() {
        generation += 1
        playerNode.stop()
        if engine.isRunning { engine.stop() }
        stopProgressTimer()
        gapTimer?.invalidate()
        gapTimer = nil
        pendingIndex = nil
        gapStartDate = nil
        gapAccumulated = 0
        isPlaying = false
        isPaused = false
        progress = 0
        currentFile = nil
        scheduleLost = false
        trackStartDate = nil
        accumulatedSeconds = 0
        estimatedEndDate = nil
    }

    /// Plays `clips[index]`, optionally starting `offset` seconds in — which
    /// is how a clip picks itself back up after the engine was torn down
    /// mid-playback by a configuration change. A resumed clip doesn't re-fire
    /// `onAdvance`: it never stopped being the clip that's playing.
    private func startClip(at index: Int, offset: Double = 0, resuming: Bool = false) {
        guard index < clips.count else { finish(); return }
        progress = 0
        accumulatedSeconds = resuming ? offset : 0
        trackStartDate = nil

        // A clip with no audio (or an unreadable/zero-length file) is skipped
        // rather than stalling the walk.
        guard let url = clips[index].audioURL(),
              let file = try? AVAudioFile(forReading: url),
              file.length > 0 else {
            advance()
            return
        }

        generation += 1
        let token = generation
        currentFile = file
        scheduleLost = false
        currentDuration = Double(file.length) / file.processingFormat.sampleRate

        guard startEngine() else {
            log("startClip(\(index)) aborted — engine would not start \(diagnosticDescription)")
            isPlaying = false
            isPaused = false
            estimatedEndDate = nil
            stopProgressTimer()
            return
        }
        playerNode.stop()

        let advanceWhenFinished: (AVAudioPlayerNodeCompletionCallbackType) -> Void = { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, token == self.generation else { return }
                // A stopped engine also reports its clip as finished. That
                // clip was cut off, not played, so don't move on.
                guard self.engine.isRunning else {
                    self.scheduleLost = true
                    return
                }
                self.advance()
            }
        }

        let sampleRate = file.processingFormat.sampleRate
        let startFrame = AVAudioFramePosition((offset * sampleRate).rounded())
        let remainingFrames = file.length - startFrame
        if startFrame > 0, remainingFrames > 0 {
            playerNode.scheduleSegment(file, startingFrame: startFrame,
                                       frameCount: AVAudioFrameCount(remainingFrames),
                                       at: nil, completionCallbackType: .dataPlayedBack,
                                       completionHandler: advanceWhenFinished)
        } else {
            playerNode.scheduleFile(file, at: nil, completionCallbackType: .dataPlayedBack,
                                    completionHandler: advanceWhenFinished)
        }
        playerNode.play()
        isPlaying = true
        isPaused = false
        trackStartDate = Date()
        estimatedEndDate = trackStartDate!.addingTimeInterval(currentDuration - accumulatedSeconds)
        if !resuming { onAdvance?(index) }
        startProgressTimer()
    }

    private func advance() {
        let next = currentIndex + 1
        if next < clips.count {
            currentIndex = next
            beginGap(before: next)
        } else {
            finish()
        }
    }

    private func beginGap(before index: Int, length: Double? = nil) {
        let length = length ?? gapSeconds
        guard length > 0 else { startClip(at: index); return }
        progress = 0
        stopProgressTimer()
        pendingIndex = index
        gapLength = length
        gapAccumulated = 0
        gapStartDate = Date()
        estimatedEndDate = gapStartDate!.addingTimeInterval(length)
        scheduleGapTimer(remaining: length, index: index)
        onGapBegan?(index, length)
    }

    private func scheduleGapTimer(remaining: Double, index: Int) {
        let token = generation
        gapTimer?.invalidate()
        gapTimer = Timer.scheduledTimer(withTimeInterval: remaining, repeats: false) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, token == self.generation, self.pendingIndex == index else { return }
                self.pendingIndex = nil
                self.startClip(at: index)
            }
        }
    }

    private func finish() {
        stop()
        onFinishedAll?()
    }

    private func startProgressTimer() {
        progressTimer?.invalidate()
        progressTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self, self.currentDuration > 0, let start = self.trackStartDate else { return }
            let elapsed = self.accumulatedSeconds + Date().timeIntervalSince(start)
            let p = min(elapsed / self.currentDuration, 1.0)
            DispatchQueue.main.async { self.progress = p }
        }
    }

    private func stopProgressTimer() {
        progressTimer?.invalidate()
        progressTimer = nil
    }

    // MARK: - Interruptions (calls, Siri, etc.)

    private func registerInterruptionObserver() {
        #if os(iOS)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: nil
        )
        #endif
    }

    #if os(iOS)
    // `AVAudioSession.interruptionNotification` is not guaranteed to post on
    // the main thread — this observer has no `queue:`, so the callback runs
    // on whatever thread the audio session posts from. `pause()`/`resume()`
    // mutate `@Published` state and touch the engine/player node directly,
    // so this must hop to the main actor before doing anything, or an
    // interruption arriving mid-playback (a call, Siri, a route change) can
    // race the main thread and silently crash.
    @objc private func handleInterruption(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            switch type {
            case .began:
                self.log("interruption began \(self.diagnosticDescription)")
                self.pause()
            case .ended:
                let optsRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                let opts = AVAudioSession.InterruptionOptions(rawValue: optsRaw)
                self.log("interruption ended shouldResume=\(opts.contains(.shouldResume)) \(self.diagnosticDescription)")
                if opts.contains(.shouldResume) {
                    self.resume()
                }
            @unknown default:
                break
            }
        }
    }
    #endif

    // MARK: - Configuration changes (route changes, sample-rate changes)

    /// iOS stops the engine and invalidates its connections whenever the
    /// audio hardware configuration changes underneath it — unplugging
    /// headphones, a Bluetooth device switching between A2DP and HFP, a
    /// sample-rate change. Nothing restarts it on its own, so without this
    /// the script simply goes quiet mid-scene and the app looks asleep.
    private func registerConfigurationChangeObserver() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleConfigurationChange),
            name: .AVAudioEngineConfigurationChange,
            object: engine
        )
    }

    @objc private func handleConfigurationChange(_ note: Notification) {
        // Posted on whatever thread the audio system is on; everything below
        // touches @Published state and the engine graph. On the Mac, wait a
        // beat first (see `restartDelay`).
        #if os(macOS)
        let delay = AudioEngineChain.restartDelay
        #else
        let delay: TimeInterval = 0
        #endif
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            let wasPlaying = self.isPlaying
            let elapsed = self.accumulatedSeconds
                + (self.trackStartDate.map { Date().timeIntervalSince($0) } ?? 0)
            self.log("configuration change wasPlaying=\(wasPlaying) elapsed=\(elapsed) \(self.diagnosticDescription)")

            // Arm the session first: until it's active the engine can't
            // describe its own output, and the rewire below would be asking
            // about hardware that isn't there yet.
            AudioSessionConfigurator.configureForPlayback()

            // The old connections were made against hardware that's gone.
            guard self.connectChain() else {
                self.pause()
                self.scheduleLost = true
                return
            }
            guard wasPlaying else {
                self.scheduleLost = self.isPaused
                return
            }
            guard self.pendingIndex == nil else { return }
            self.startClip(at: self.currentIndex,
                           offset: min(max(elapsed, 0), self.currentDuration),
                           resuming: true)
        }
    }

    // MARK: - App lifecycle (background/foreground diagnostics)

    private func registerLifecycleObservers() {
        #if os(iOS)
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(handleDidEnterBackground),
                       name: UIApplication.didEnterBackgroundNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleWillEnterForeground),
                       name: UIApplication.willEnterForegroundNotification, object: nil)
        #endif
    }

    #if os(iOS)
    // Snapshot player + engine state at each transition. If audio dies on
    // backgrounding, compare these two lines: engine.running/node.playing
    // flipping false across the window means the stream was torn down while
    // suspended; a preceding "interruption began" line instead means the
    // interruption handler paused it.
    @objc private func handleDidEnterBackground() {
        log("didEnterBackground \(diagnosticDescription)")
    }

    @objc private func handleWillEnterForeground() {
        log("willEnterForeground \(diagnosticDescription)")
    }
    #endif
}
