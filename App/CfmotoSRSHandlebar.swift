// SPDX-License-Identifier: AGPL-3.0-only
import Foundation

/// Turns the raw system-volume notifications produced by the 450SR-S rocker
/// into one logical short press. The dashboard has no double-tap gestures.
struct HandlebarTapDetector {
    enum Output: Equatable {
        case single(up: Bool)
        case double(up: Bool)
    }

    struct Configuration: Equatable {
        var doubleWindow: TimeInterval

        static let standard = Self(doubleWindow: 0.28)
        static let cfmoto450SRS = Self(doubleWindow: 0.24)
    }

    private struct Candidate {
        let up: Bool
        let time: TimeInterval
        let allowsDouble: Bool
    }

    let configuration: Configuration
    private var candidate: Candidate?

    init(_ configuration: Configuration = .standard) {
        self.configuration = configuration
    }

    mutating func receive(up: Bool, at time: TimeInterval, allowsDouble: Bool) -> [Output] {
        guard let current = candidate else {
            candidate = Candidate(up: up, time: time, allowsDouble: allowsDouble)
            return []
        }
        if current.up == up, current.allowsDouble,
           time - current.time <= configuration.doubleWindow {
            candidate = nil
            return [.double(up: up)]
        }
        candidate = Candidate(up: up, time: time, allowsDouble: allowsDouble)
        return [.single(up: current.up)]
    }

    mutating func tick(at time: TimeInterval) -> [Output] {
        guard let current = candidate else { return [] }
        if time - current.time >= configuration.doubleWindow {
            candidate = nil
            return [.single(up: current.up)]
        }
        return []
    }

    var nextDeadline: TimeInterval? {
        guard let current = candidate else { return nil }
        return current.time + configuration.doubleWindow
    }
}

/// 450SR family AVRCP observations (OpenCFLink, BikeProfile.kt, CFDL16).
/// Short presses send volume; long Up/Down send track commands and long Enter
/// sends play/pause. This dashboard family has no double-tap hardware gesture.
struct CfmotoSRSHandlebar {
    enum Input: String {
        case nextTrack, previousTrack, play, pause, toggle, up, down, enter, back

        var control: CarPlayControl {
            switch self {
            case .up: .knobPrevious
            case .down: .knobNext
            case .previousTrack: .select
            case .nextTrack: .back
            case .play, .pause, .toggle, .enter: .select
            case .back: .back
            }
        }
    }

    private var last: (control: CarPlayControl, time: TimeInterval)?

    mutating func receive(_ input: Input, at time: TimeInterval) -> CarPlayControl? {
        // Some remotes report the same press as both toggle and play/pause.
        let control = input.control
        if let last, last.control == control, time - last.time < 0.12 { return nil }
        last = (control, time)
        return control
    }
}

#if canImport(UIKit)
import MediaPlayer
import UIKit

/// One subscription per enabled projection. iOS only delivers remote commands
/// to the Now Playing app, so this option temporarily claims that role while
/// the user has explicitly enabled media-key control.
@MainActor
final class SRSRemoteCommands {
    typealias Input = CfmotoSRSHandlebar.Input
    private var subscriptions: [(command: MPRemoteCommand, token: Any, wasEnabled: Bool)] = []
    private var handlebar = CfmotoSRSHandlebar()
    private let action: (Input, CarPlayControl) -> Void
    private let nowPlaying = MPNowPlayingInfoCenter.default()
    private let nowPlayingOwner = UUID().uuidString
    private let previousNowPlayingInfo: [String: Any]?
    private let previousPlaybackState: MPNowPlayingPlaybackState

    init(action: @escaping (Input, CarPlayControl) -> Void) {
        self.action = action
        previousNowPlayingInfo = nowPlaying.nowPlayingInfo
        previousPlaybackState = nowPlaying.playbackState
        var info = nowPlaying.nowPlayingInfo ?? [:]
        info[MPMediaItemPropertyTitle] = "CarWithin"
        info[MPNowPlayingInfoPropertyExternalContentIdentifier] = nowPlayingOwner
        info[MPNowPlayingInfoPropertyPlaybackRate] = 1.0
        info[MPNowPlayingInfoPropertyIsLiveStream] = true
        nowPlaying.nowPlayingInfo = info
        nowPlaying.playbackState = .playing

        let center = MPRemoteCommandCenter.shared()
        let commands: [(MPRemoteCommand, Input)] = [
            (center.nextTrackCommand, .nextTrack), (center.previousTrackCommand, .previousTrack),
            (center.skipForwardCommand, .nextTrack), (center.skipBackwardCommand, .previousTrack),
            (center.playCommand, .play), (center.pauseCommand, .pause), (center.togglePlayPauseCommand, .toggle)
        ]
        for (command, input) in commands {
            let enabled = command.isEnabled
            let token = subscribe(command, input: input)
            subscriptions.append((command, token, enabled))
            command.isEnabled = true
        }
    }

    // MediaPlayer can call its handler off the main thread. A queued callback
    // must not reach a later projection, even if that session uses the same bike.
    private nonisolated func subscribe(_ command: MPRemoteCommand, input: Input) -> Any {
        command.addTarget { [weak self] _ in
            guard self != nil else { return .commandFailed }
            DispatchQueue.main.async { [weak self] in self?.receive(input) }
            return .success
        }
    }

    deinit {
        if nowPlaying.nowPlayingInfo?[MPNowPlayingInfoPropertyExternalContentIdentifier] as? String
            == nowPlayingOwner {
            nowPlaying.nowPlayingInfo = previousNowPlayingInfo
            nowPlaying.playbackState = previousPlaybackState
        }
        for (command, token, enabled) in subscriptions {
            command.removeTarget(token)
            command.isEnabled = enabled
        }
    }

    private func receive(_ input: Input) {
        if let control = handlebar.receive(input, at: ProcessInfo.processInfo.systemUptime) {
            action(input, control)
        }
    }

    /// Foreground HID remotes can deliver navigation keys directly to UIKit.
    /// Pass modified keys and all other presses on to the normal responder chain.
    func consume(_ press: UIPress) -> Bool {
        let input: Input
        if let key = press.key {
            guard key.modifierFlags.intersection([.command, .control, .alternate, .shift]).isEmpty else { return false }
            switch key.keyCode {
            case .keyboardUpArrow: input = .up
            case .keyboardDownArrow: input = .down
            case .keyboardReturnOrEnter, .keypadEnter: input = .enter
            case .keyboardEscape, .keyboardDeleteOrBackspace: input = .back
            default: return false
            }
        } else {
            switch press.type {
            case .upArrow: input = .up
            case .downArrow: input = .down
            case .select: input = .enter
            case .menu: input = .back
            default: return false
            }
        }
        receive(input)
        return true
    }
}
#endif
