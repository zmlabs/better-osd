//
//  DisplayServicesBrightnessClient.swift
//  BetterOSD
//
//  Created by yu on 2026/4/11.
//

import ApplicationServices
import Darwin
import Foundation

protocol DisplayServicesBrightnessControlling: AnyObject {
    func currentBrightness() -> Float?
    func setBrightness(_ brightness: Float) -> Bool
}

/// Per-display brightness control — the ⇧+brightness path that adjusts only
/// the display under the pointer instead of the all-displays sweep.
protocol TargetedBrightnessControlling: AnyObject {
    func currentBrightness(ofDisplay displayID: CGDirectDisplayID) -> Float?
    func setBrightness(_ brightness: Float, ofDisplay displayID: CGDirectDisplayID) -> Bool
}

struct DisplayBrightnessTransition {
    let start: Float
    let target: Float
    let startedAt: TimeInterval
    let duration: TimeInterval

    func value(at time: TimeInterval) -> Float {
        guard duration > 0 else { return target }
        let progress = Float(max(0, min(1, (time - startedAt) / duration)))
        let eased = progress * progress * (3 - 2 * progress)
        return start + (target - start) * eased
    }

    func isFinished(at time: TimeInterval) -> Bool {
        time - startedAt >= duration
    }
}

final class DisplayServicesBrightnessClient: DisplayServicesBrightnessControlling, TargetedBrightnessControlling {
    struct Hardware {
        let activeDisplays: () -> [CGDirectDisplayID]
        let canChangeBrightness: (CGDirectDisplayID) -> Bool
        let getBrightness: (CGDirectDisplayID) -> Float?
        let setBrightness: (CGDirectDisplayID, Float) -> Bool
    }

    private typealias CanChangeBrightness = @convention(c) (CGDirectDisplayID) -> Bool
    private typealias GetBrightness = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetBrightness = @convention(c) (CGDirectDisplayID, Float) -> Int32

    private let frameworkPath = "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices"
    private nonisolated(unsafe) var handle: UnsafeMutableRawPointer?
    private var hardware: Hardware?
    private var transitions: [CGDirectDisplayID: DisplayBrightnessTransition] = [:]
    private var transitionTimer: Timer?
    private let preferences: UserDefaults

    init(preferences: UserDefaults = .standard, hardware: Hardware? = nil) {
        self.preferences = preferences
        self.hardware = hardware
    }

    func currentBrightness() -> Float? {
        guard let displayID = firstControllableDisplayID() else { return nil }
        return currentBrightness(ofDisplay: displayID)
    }

    func setBrightness(_ brightness: Float) -> Bool {
        guard let displayID = firstControllableDisplayID() else { return false }
        return setBrightness(brightness, ofDisplay: displayID)
    }

    /// True when DisplayServices can drive at least one display — i.e. the
    /// built-in panel is active (lid open) or macOS natively supports an
    /// external one. When false, callers should fall back to DDC.
    func hasControllableDisplay() -> Bool {
        firstControllableDisplayID() != nil
    }

    func canControl(displayID: CGDirectDisplayID) -> Bool {
        resolveHardware()?.canChangeBrightness(displayID) ?? false
    }

    func currentBrightness(ofDisplay displayID: CGDirectDisplayID) -> Float? {
        guard let hardware = resolveHardware(),
              hardware.canChangeBrightness(displayID)
        else {
            return nil
        }

        return transitions[displayID]?.target ?? readHardwareBrightness(ofDisplay: displayID, using: hardware)
    }

    func setBrightness(_ brightness: Float, ofDisplay displayID: CGDirectDisplayID) -> Bool {
        guard let hardware = resolveHardware(),
              hardware.canChangeBrightness(displayID)
        else {
            return false
        }

        let target = max(0, min(1, brightness))
        let duration = DisplayBrightnessDuration.selected(in: preferences).seconds
        // Zero turns the backlight off; do it immediately even when a transition is selected.
        guard target > 0,
              duration > 0,
              let current = readHardwareBrightness(ofDisplay: displayID, using: hardware),
              abs(target - current) > 0.0001 else {
            transitions.removeValue(forKey: displayID)
            stopTransitionTimerIfIdle()
            return hardware.setBrightness(displayID, target)
        }

        // Check that the display accepts writes before reporting the key as
        // handled. The timer then drives the selected transition.
        guard hardware.setBrightness(displayID, current) else { return false }
        transitions[displayID] = DisplayBrightnessTransition(
            start: current,
            target: target,
            startedAt: ProcessInfo.processInfo.systemUptime,
            duration: duration
        )
        startTransitionTimerIfNeeded()
        return true
    }

    private func readHardwareBrightness(ofDisplay displayID: CGDirectDisplayID, using hardware: Hardware) -> Float? {
        guard let value = hardware.getBrightness(displayID) else { return nil }
        return max(0, min(1, value))
    }

    private func startTransitionTimerIfNeeded() {
        guard transitionTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.advanceTransitions(at: ProcessInfo.processInfo.systemUptime)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        transitionTimer = timer
    }

    func advanceTransitions(at time: TimeInterval) {
        guard let hardware else { return }
        for (displayID, transition) in transitions {
            let didWrite = hardware.setBrightness(displayID, transition.value(at: time))
            if !didWrite || transition.isFinished(at: time) {
                transitions.removeValue(forKey: displayID)
            }
        }
        stopTransitionTimerIfIdle()
    }

    private func stopTransitionTimerIfIdle() {
        guard transitions.isEmpty else { return }
        transitionTimer?.invalidate()
        transitionTimer = nil
    }

    private func firstControllableDisplayID() -> CGDirectDisplayID? {
        guard let hardware = resolveHardware() else { return nil }
        return hardware.activeDisplays().first(where: hardware.canChangeBrightness)
    }

    private func resolveHardware() -> Hardware? {
        if let hardware { return hardware }
        guard handle == nil else { return nil }
        handle = dlopen(frameworkPath, RTLD_NOW)

        guard let handle,
              let canChangeBrightness: CanChangeBrightness = load(handle: handle, symbol: "DisplayServicesCanChangeBrightness"),
              let getBrightness: GetBrightness = load(handle: handle, symbol: "DisplayServicesGetBrightness"),
              let setBrightness: SetBrightness = load(handle: handle, symbol: "DisplayServicesSetBrightness")
        else {
            return nil
        }

        let hardware = Hardware(
            activeDisplays: Self.systemActiveDisplayIDs,
            canChangeBrightness: canChangeBrightness,
            getBrightness: { displayID in
                var value: Float = 0
                return getBrightness(displayID, &value) == 0 ? value : nil
            },
            setBrightness: { setBrightness($0, $1) == 0 }
        )
        self.hardware = hardware
        return hardware
    }

    static func systemActiveDisplayIDs() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var displays = Array(repeating: CGDirectDisplayID(), count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success else { return [] }
        return displays
    }

    private func load<T>(handle: UnsafeMutableRawPointer, symbol: String) -> T? {
        guard let pointer = dlsym(handle, symbol) else { return nil }
        return unsafeBitCast(pointer, to: T.self)
    }

    isolated deinit {
        transitionTimer?.invalidate()
        if let handle {
            dlclose(handle)
        }
    }
}
