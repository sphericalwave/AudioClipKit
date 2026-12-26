//
//  PlaybackSessionObserver.swift
//  AudioClipKit
//
//  Owns the session-event observers a continuous playback engine needs to
//  stay correct: media-services-reset (audio daemon restart), and app
//  background/foreground (to pause/resume a progress timer). Interruptions
//  and unplugged headphones are `InterruptionResumer`'s. No-op on macOS.
//

import Foundation
import AVFoundation
#if os(iOS)
import UIKit
#endif

final class PlaybackSessionObserver: NSObject {
    var onMediaServicesReset: (() -> Void)?
    var onDidEnterBackground: (() -> Void)?
    var onWillEnterForeground: (() -> Void)?

    override init() {
        super.init()
        register()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    private func register() {
        #if os(iOS)
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(handleMediaServicesReset(_:)),
                       name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleDidEnterBackground),
                       name: UIApplication.didEnterBackgroundNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleWillEnterForeground),
                       name: UIApplication.willEnterForegroundNotification, object: nil)
        #endif
    }

    #if os(iOS)
    @objc private func handleMediaServicesReset(_ note: Notification) {
        onMediaServicesReset?()
    }

    @objc private func handleDidEnterBackground() {
        onDidEnterBackground?()
    }

    @objc private func handleWillEnterForeground() {
        onWillEnterForeground?()
    }
    #endif
}
