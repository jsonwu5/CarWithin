// SPDX-License-Identifier: AGPL-3.0-only
import Foundation

/// Turns the raw system-volume notifications produced by the 450SR-S rocker
/// into one logical gesture. Depending on restore timing, the dashboard either
/// emits a short notification burst or coalesces a double/confirm into one
/// larger volume change.
struct HandlebarTapDetector {
    enum Output: Equatable {
        case single(up: Bool)
        case double(up: Bool)
        case confirm
    }

    struct Configuration: Equatable {
        var doubleWindow: TimeInterval
        var burstGap: TimeInterval?
        var confirmCount: Int
        var burstQuiet: TimeInterval
        var confirmWindow: TimeInterval
        var recognizesConfirm: Bool
        var doubleDelta: Float?
        var confirmDelta: Float?

        static let standard = Self(
            doubleWindow: 0.28, burstGap: nil, confirmCount: 0,
            burstQuiet: 0, confirmWindow: 0, recognizesConfirm: false,
            doubleDelta: nil, confirmDelta: nil)

        static let cfmoto450SRS = Self(
            doubleWindow: 0.24, burstGap: 0.045, confirmCount: 3,
            burstQuiet: 0.16, confirmWindow: 0.06, recognizesConfirm: true,
            doubleDelta: 0.125, confirmDelta: 0.225)
    }

    private struct Candidate {
        let up: Bool
        let first: TimeInterval
        var last: TimeInterval
        var count: Int
        var burst: Bool
        let allowsDouble: Bool
    }

    let configuration: Configuration
    private var candidate: Candidate?

    init(_ configuration: Configuration = .standard) {
        self.configuration = configuration
    }

    mutating func receive(
        up: Bool, delta: Float = 0, at time: TimeInterval, allowsDouble: Bool
    ) -> [Output] {
        var outputs = tick(at: time)
        let magnitude = abs(delta)
        let magnitudeOutput: Output?
        if up, let confirmDelta = configuration.confirmDelta, magnitude >= confirmDelta {
            magnitudeOutput = .confirm
        } else if allowsDouble, let doubleDelta = configuration.doubleDelta,
                  magnitude >= doubleDelta {
            magnitudeOutput = .double(up: up)
        } else {
            magnitudeOutput = nil
        }
        if let magnitudeOutput {
            if let current = candidate, !current.burst {
                outputs.append(.single(up: current.up))
            }
            candidate = nil
            outputs.append(magnitudeOutput)
            return outputs
        }
        guard var current = candidate else {
            candidate = Candidate(
                up: up, first: time, last: time, count: 1, burst: false,
                allowsDouble: allowsDouble)
            return outputs
        }

        let gap = time - current.last
        if current.burst {
            if current.up == up, gap < configuration.burstQuiet {
                current.last = time
                candidate = current
            } else {
                candidate = Candidate(
                    up: up, first: time, last: time, count: 1, burst: false,
                    allowsDouble: allowsDouble)
            }
            return outputs
        }

        if current.up == up, let burstGap = configuration.burstGap,
           configuration.recognizesConfirm, gap <= burstGap {
            current.count += 1
            current.last = time
            if current.count >= configuration.confirmCount {
                current.burst = true
                outputs.append(.confirm)
            }
            candidate = current
            return outputs
        }

        if current.up == up, current.allowsDouble, gap <= configuration.doubleWindow {
            candidate = nil
            outputs.append(.double(up: up))
            return outputs
        }

        // A change of direction ends the previous candidate immediately. The
        // new direction still waits for its own double-tap decision.
        outputs.append(.single(up: current.up))
        candidate = Candidate(
            up: up, first: time, last: time, count: 1, burst: false,
            allowsDouble: allowsDouble)
        return outputs
    }

    mutating func tick(at time: TimeInterval) -> [Output] {
        guard var current = candidate else { return [] }
        if current.burst {
            if time - current.last >= configuration.burstQuiet {
                candidate = nil
            }
            return []
        }

        if current.count > 1, let burstGap = configuration.burstGap,
           time - current.last >= burstGap {
            // Two very close reports without the third one that identifies a
            // confirmation key are one noisy press, not a double-tap.
            current.count = 1
            current.last = current.first
            candidate = current
        }

        let window = current.allowsDouble
            ? configuration.doubleWindow
            : configuration.confirmWindow
        if window == 0 || time - current.last >= window {
            candidate = nil
            return [.single(up: current.up)]
        }
        return []
    }

    var nextDeadline: TimeInterval? {
        guard let current = candidate else { return nil }
        if current.burst { return current.last + configuration.burstQuiet }
        if current.count > 1, let burstGap = configuration.burstGap {
            return current.last + burstGap
        }
        let window = current.allowsDouble
            ? configuration.doubleWindow
            : configuration.confirmWindow
        return current.last + window
    }

    var isSuppressingBurst: Bool {
        candidate?.burst == true
    }
}

/// 450SR family AVRCP observations (OpenCFLink, BikeProfile.kt, CFDL16).
/// These are directions on the physical rocker, not track navigation on the phone.
struct CfmotoSRSHandlebar {
    enum Input: String {
        case nextTrack, previousTrack, play, pause, toggle, up, down, enter, back

        var control: CarPlayControl {
            switch self {
            case .nextTrack, .up: .knobPrevious
            case .previousTrack, .down: .knobNext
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

/// One subscription per enabled projection. No fake Now Playing item, audio
/// session takeover, or forwarding media commands back to their own source.
@MainActor
final class SRSRemoteCommands {
    typealias Input = CfmotoSRSHandlebar.Input
    private var subscriptions: [(command: MPRemoteCommand, token: Any, wasEnabled: Bool)] = []
    private var handlebar = CfmotoSRSHandlebar()
    private let action: (Input, CarPlayControl) -> Void

    init(action: @escaping (Input, CarPlayControl) -> Void) {
        self.action = action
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
