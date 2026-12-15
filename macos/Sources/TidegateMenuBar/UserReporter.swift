// UserReporter — tells the daemon what only your login session can see:
// whether the screen is locked or asleep, whether a microphone or camera is
// in use (a call), and which app is in front. The daemon decides from it
// when you are away (docs/08 §6.3, docs/09 M4 and M5).
//
// Sent on every change and every 10 s: the daemon ignores a report older
// than 30 s, so if this app is quit, the gate falls back to idle time
// instead of trusting a stale "locked" or "on a call".

import AppKit
import CoreAudio
import CoreMediaIO
import TidegateCore

@MainActor
final class UserReporter {
    /// UserState.staleAfterSeconds is three of these.
    static let heartbeatSeconds = 10.0

    private let client: ControlClient
    private var screenLocked = false
    private var displayAsleep = false
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []

    init(client: ControlClient) {
        self.client = client
    }

    func start() {
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        func on(_ center: NotificationCenter, _ name: Notification.Name, _ change: @escaping @MainActor () -> Void) {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { change(); self.send() }
            })
        }
        on(workspace, NSWorkspace.screensDidSleepNotification) { self.displayAsleep = true }
        on(workspace, NSWorkspace.screensDidWakeNotification) { self.displayAsleep = false }
        on(workspace, NSWorkspace.didActivateApplicationNotification) {}
        // Not public API names, but long-stable ones that the lock screen
        // posts; without them a locked Mac looks present for 5 minutes.
        on(distributed, Notification.Name("com.apple.screenIsLocked")) { self.screenLocked = true }
        on(distributed, Notification.Name("com.apple.screenIsUnlocked")) { self.screenLocked = false }

        timer = Timer.scheduledTimer(withTimeInterval: Self.heartbeatSeconds, repeats: true) { _ in
            MainActor.assumeIsolated { self.send() }
        }
        send()
    }

    private func send() {
        let locked = screenLocked
        let asleep = displayAsleep
        let media = MediaDevices.microphoneInUse() || MediaDevices.cameraInUse()
        let frontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        client.send({ control, reply in
            control.report(screenLocked: locked, displayAsleep: asleep, microphoneOrCamera: media,
                           frontmostPID: frontmost, reply: reply)
        }, reply: { _ in })
    }
}

/// Whether any microphone or camera is running for any app: a call.
/// Reading "is running" needs no microphone or camera permission; it reveals
/// only that some app is using one, never what it hears or sees.
enum MediaDevices {
    static func microphoneInUse() -> Bool {
        // Per process where macOS can say (14.2+): "is some app recording?"
        // A headset is one device for both directions, so the device-wide
        // "running" also means music playing, which is not a call (review,
        // 2026-12-15). The device check is the fallback.
        if #available(macOS 14.2, *), let recording = anyProcessRecording() { return recording }
        return audioDevices().contains { hasInput($0) && isRunning($0) }
    }

    /// nil if the process list cannot be read.
    @available(macOS 14.2, *)
    private static func anyProcessRecording() -> Bool? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == 0 else { return nil }
        var processes = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &processes) == 0 else { return nil }
        return processes.contains { process in
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyIsRunningInput,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var running: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            return AudioObjectGetPropertyData(process, &address, 0, nil, &size, &running) == 0 && running != 0
        }
    }

    static func cameraInUse() -> Bool {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(CMIOObjectID(kCMIOObjectSystemObject), &address, 0, nil, &size) == 0,
              size > 0 else { return false }
        var devices = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &address, 0, nil,
                                        size, &used, &devices) == 0 else { return false }
        return devices.contains { device in
            var address = CMIOObjectPropertyAddress(
                mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunningSomewhere),
                mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
            )
            var running: UInt32 = 0
            var used: UInt32 = 0
            let size = UInt32(MemoryLayout<UInt32>.size)
            return CMIOObjectGetPropertyData(device, &address, 0, nil, size, &used, &running) == 0
                && running != 0
        }
    }

    private static func audioDevices() -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == 0
        else { return [] }
        var devices = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &devices) == 0
        else { return [] }
        return devices
    }

    /// Output devices also "run" while music plays; only inputs mean a call.
    private static func hasInput(_ device: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == 0 && size > 0
    }

    private static func isRunning(_ device: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &running) == 0 && running != 0
    }
}
