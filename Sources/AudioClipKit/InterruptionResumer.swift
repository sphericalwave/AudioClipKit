//
//  InterruptionResumer.swift
//  AudioClipKit
//
//  Brings playback back by itself after another app took the audio: a call,
//  Siri, dictation. Owns the decision, not the audio: the host says how to
//  pause and resume. Comes back only if it was playing when the interruption
//  began, the user hasn't paused or stopped since, and headphones it was
//  playing on are still connected.
//
//  Not every app tells iOS to let others resume when it is done, so the
//  system's `.shouldResume` hint isn't required. Without it, playback only
//  comes back within `maxWaitWithoutHint`, so ending a podcast hours later
//  doesn't start it.
//
//  Main thread only; notifications are moved there.
//

import AVFoundation
#if os(iOS)
import UIKit
#endif

public final class InterruptionResumer {

    /// Whether the host is audibly playing (or in a gap of a running session).
    public var isPlaying: () -> Bool = { false }
    /// Pause because of the system. `isWaiting` is already true when called
    /// for an interruption, so the host can tell it from a user's pause.
    public var pause: () -> Void = {}
    /// Start again. Returns whether audio is really running.
    public var resume: () -> Bool = { false }
    /// Playback came back by itself.
    public var onResumed: () -> Void = {}
    /// Event types only, never content.
    public var log: (String) -> Void = { _ in }

    /// Paused by the system and due to come back by itself. The host must keep
    /// its audio session while this is true: releasing it can lose the
    /// interruption's end.
    public private(set) var isWaiting = false

    // Replaced by tests.
    var now: () -> Date = Date.init
    var isOnHeadphones: () -> Bool = InterruptionResumer.routeHasHeadphones
    var activateSession: () -> Bool = { AudioSessionConfigurator.configureForPlayback() }
    /// Waits before each try: the output needs a moment to switch back from
    /// the microphone's Bluetooth mode, and the other app to let go.
    var retryDelays: [TimeInterval] = [0.3, 1, 2, 4]
    static let maxWaitWithoutHint: TimeInterval = 10 * 60

    private var isInterrupted = false
    private var waitingSince = Date.distantPast
    private var playedOnHeadphones = false
    private var tries = 0
    private var isTrying = false
    private var isOutOfTries = false
    private var pendingTry: DispatchWorkItem?
    private var tokens: [NSObjectProtocol] = []
    #if os(iOS)
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    #endif

    public init() {
        observe()
    }

    deinit {
        tokens.forEach(NotificationCenter.default.removeObserver)
        pendingTry?.cancel()
        endBackgroundTask()
    }

    // MARK: - From the host

    /// Audio really started. Remembers whether it was on headphones.
    public func didStartPlaying() {
        playedOnHeadphones = isOnHeadphones()
        tries = 0
    }

    /// The user paused, stopped or resumed: nothing comes back by itself.
    public func cancel() {
        isWaiting = false
        isOutOfTries = false
        tries = 0
        pendingTry?.cancel()
        pendingTry = nil
        endBackgroundTask()
    }

    /// The audio engine wouldn't run although nothing paused it. Often the
    /// first sign of an interruption or of a route still changing.
    public func engineFailed() {
        log("auto-resume: engine wouldn't run")
        startWaiting()
        pause()
        // During a try, the try itself reports the failure.
        if !isInterrupted, !isTrying { scheduleTry() }
    }

    // MARK: - Events

    func interruptionBegan() {
        log("auto-resume: interruption began playing=\(isPlaying()) waiting=\(isWaiting)")
        isInterrupted = true
        pendingTry?.cancel()
        guard !isWaiting, isPlaying() else { return }
        startWaiting()
        pause()
    }

    func interruptionEnded(shouldResume: Bool) {
        log("auto-resume: interruption ended shouldResume=\(shouldResume) waiting=\(isWaiting)")
        isInterrupted = false
        tryAgainIfDue(hinted: shouldResume)
    }

    /// Headphones unplugged or disconnected. While waiting, what counts is
    /// whether they're there when it's time to resume.
    func headphonesLost() {
        guard !isWaiting, isPlaying() else { return }
        log("auto-resume: headphones gone, pausing")
        pause()
    }

    /// The route changed or another app's audio ended. Some apps take the
    /// output without an interruption, so this may be the only sign that
    /// they're done.
    func conditionsChanged() {
        guard isWaiting, !isInterrupted, isOutOfTries else { return }
        tryAgainIfDue(hinted: false)
    }

    /// iOS doesn't promise an end for every interruption; opening the app is
    /// the fallback.
    func willEnterForeground() {
        guard isWaiting else { return }
        log("auto-resume: app opened while waiting")
        isInterrupted = false
        tryAgainIfDue(hinted: false)
    }

    // MARK: - Resuming

    private func startWaiting() {
        guard !isWaiting else { return }
        isWaiting = true
        waitingSince = now()
        beginBackgroundTask()
    }

    private func tryAgainIfDue(hinted: Bool) {
        guard isWaiting else { return }
        guard hinted || now().timeIntervalSince(waitingSince) <= Self.maxWaitWithoutHint else {
            log("auto-resume: too long ago, staying paused")
            cancel()
            return
        }
        tries = 0
        isOutOfTries = false
        scheduleTry()
    }

    private func scheduleTry() {
        pendingTry?.cancel()
        guard tries < retryDelays.count else {
            log("auto-resume: gave up for now")
            if playedOnHeadphones, !isOnHeadphones() {
                cancel()
            } else {
                isOutOfTries = true // still waiting for a sign to try again
                endBackgroundTask()
            }
            return
        }
        let work = DispatchWorkItem { [weak self] in self?.tryResuming() }
        pendingTry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + retryDelays[tries], execute: work)
        tries += 1
    }

    private func tryResuming() {
        guard isWaiting, !isInterrupted else { return }
        isTrying = true
        let resumed = (!playedOnHeadphones || isOnHeadphones()) && activateSession() && resume()
        isTrying = false
        guard resumed else {
            log("auto-resume: try \(tries) failed")
            scheduleTry()
            return
        }
        log("auto-resume: resumed on try \(tries)")
        isWaiting = false
        endBackgroundTask()
        onResumed()
    }

    // MARK: - System

    static func routeHasHeadphones() -> Bool {
        #if os(iOS)
        // Anything but the phone itself: wired, Bluetooth (either mode), car.
        return AVAudioSession.sharedInstance().currentRoute.outputs.contains {
            $0.portType != .builtInSpeaker && $0.portType != .builtInReceiver
        }
        #else
        return false
        #endif
    }

    private func observe() {
        #if os(iOS)
        on(AVAudioSession.interruptionNotification) { resumer, note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            switch type {
            case .began:
                let reason = (note.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt)
                    .flatMap(AVAudioSession.InterruptionReason.init(rawValue:))
                if reason == .routeDisconnected {
                    resumer.headphonesLost()
                } else {
                    resumer.interruptionBegan()
                }
            case .ended:
                let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                resumer.interruptionEnded(
                    shouldResume: AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume))
            @unknown default:
                break
            }
        }
        on(AVAudioSession.routeChangeNotification) { resumer, note in
            guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: raw),
                  reason != .categoryChange else { return } // often our own doing
            // Earbuds switching to their microphone mode are still there.
            if reason == .oldDeviceUnavailable, !resumer.isOnHeadphones() {
                resumer.headphonesLost()
            } else {
                resumer.conditionsChanged()
            }
        }
        on(AVAudioSession.silenceSecondaryAudioHintNotification) { resumer, note in
            guard let raw = note.userInfo?[AVAudioSessionSilenceSecondaryAudioHintTypeKey] as? UInt,
                  AVAudioSession.SilenceSecondaryAudioHintType(rawValue: raw) == .end else { return }
            resumer.conditionsChanged()
        }
        on(UIApplication.willEnterForegroundNotification) { resumer, _ in resumer.willEnterForeground() }
        #endif
    }

    private func on(_ name: Notification.Name, _ handle: @escaping (InterruptionResumer, Notification) -> Void) {
        tokens.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] in
            if let self { handle(self, $0) }
        })
    }

    /// iOS suspends an app soon after its audio is interrupted. This buys
    /// about 30 seconds, enough to hear a short dictation end.
    private func beginBackgroundTask() {
        #if os(iOS)
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "resume-audio") { [weak self] in
            self?.endBackgroundTask()
        }
        #endif
    }

    private func endBackgroundTask() {
        #if os(iOS)
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
        #endif
    }
}
