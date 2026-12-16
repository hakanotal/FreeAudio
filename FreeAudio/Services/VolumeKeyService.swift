import AppKit
import CoreGraphics
import os

private let keyLog = Logger(subsystem: "com.freeaudio.app", category: "keys")

// MARK: - C Event Tap Callback

/// Global C callback for the CGEventTap. `userInfo` carries an Unmanaged<VolumeKeyService>.
/// Runs on the tap's own dedicated thread so a busy main thread never stalls media keys system-wide.
private func volumeKeyEventCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let service = Unmanaged<VolumeKeyService>.fromOpaque(userInfo).takeUnretainedValue()
    return service.handleEventFromCallback(type: type, event: event)
}

// MARK: - VolumeKeyService

/// Intercepts the macOS volume keys on a dedicated thread. Keys are consumed only while
/// `setIntercepting(true)` is active (the default output uses software volume) and no system
/// modifier shortcut (Option without Shift, Command, Control) is held; everything else passes
/// through so macOS keeps its native behaviour.
@MainActor
final class VolumeKeyService: ObservableObject, @unchecked Sendable {
    static let shared = VolumeKeyService()
    private init() {}

    enum Key: Sendable {
        case volumeUp, volumeDown, mute
    }

    /// Runs on the main actor when a volume key-down is intercepted.
    var handler: ((Key, _ isRepeat: Bool, _ modifiers: NSEvent.ModifierFlags) -> Void)?

    /// True while the event tap runs. False before it is needed, and while macOS hasn't granted
    /// the permission it needs (Accessibility; Device Control and Data Access on macOS 27).
    @Published private(set) var isTapActive = false

    var isRunning: Bool { tapThread != nil }

    /// Accessibility permission, which the event tap needs.
    static var isTrusted: Bool { AXIsProcessTrusted() }

    /// Where the permission is in System Settings (the Accessibility list was renamed in
    /// macOS 27, FreeAudio's minimum).
    static var permissionSettingsPath: String {
        L("Gizlilik ve Güvenlik → Aygıt Denetimi ve Veri Erişimi",
          "Privacy & Security → Device Control and Data Access",
          "Конфиденциальность и безопасность → Управление устройством и доступ к данным")
    }

    /// Starts the tap if it isn't running (e.g. after Accessibility was granted).
    func startIfNeeded() {
        start()
    }

    /// Controls whether the tap thread consumes volume keys (true while software volume is active).
    func setIntercepting(_ active: Bool) {
        tapLock.withLock { shouldIntercept = active }
    }

    // MARK: - State shared with the tap thread (guarded by `tapLock`)

    private nonisolated let tapLock = NSLock()
    private nonisolated(unsafe) var shouldIntercept = false
    private nonisolated(unsafe) var tapPort: CFMachPort?
    private nonisolated(unsafe) var tapRunLoop: CFRunLoop?

    // MARK: - Main-actor state

    private var tapThread: Thread?
    private var accessibilityObserver: NSObjectProtocol?
    private var retryTimer: Timer?

    // MARK: - NX Media Key Constants

    /// CGEventType raw value for NSSystemDefined / NX_SYSDEFINED events (media keys).
    private nonisolated static let cgEventTypeSystemDefinedRaw: UInt32 = 14
    /// NX_SUBTYPE_AUX_CONTROL_BUTTONS: the subtype value for media/function keys.
    private nonisolated static let nxSubtypeAuxControlButtons: Int16 = 8
    /// NX_KEYTYPE_SOUND_UP / NX_KEYTYPE_SOUND_DOWN / NX_KEYTYPE_MUTE
    private nonisolated static let nxKeytypeSoundUp: Int = 0
    private nonisolated static let nxKeytypeSoundDown: Int = 1
    private nonisolated static let nxKeytypeMute: Int = 7

    // MARK: - Start / Stop

    /// Installs the event tap on its own thread. Requires Accessibility permission; without it,
    /// retries when the permission changes (and every 10 s as a fallback) instead of giving up.
    /// Safe to call multiple times — a running tap will not be re-created.
    func start() {
        start(promptIfNeeded: true)
    }

    private func start(promptIfNeeded: Bool) {
        guard tapThread == nil else { return }

        let retained = Unmanaged.passRetained(self)
        let systemDefinedMask = CGEventMask(1 << Self.cgEventTypeSystemDefinedRaw)

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: systemDefinedMask,
            callback: volumeKeyEventCallback,
            userInfo: retained.toOpaque()
        ), let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            retained.release()
            if accessibilityObserver == nil {
                keyLog.notice("Event tap creation failed: no Accessibility / Device Control permission")
            }
            waitForAccessibility()
            if promptIfNeeded {
                requestPermissionsOncePerBuild()
            }
            return
        }

        stopWaitingForAccessibility()
        tapLock.withLock { tapPort = tap }

        // The tap thread owns `retained` and releases it only after `CFRunLoopRun()` exits
        // and the mach port is invalidated, preventing any use-after-free in the C callback.
        let box = TapThreadContext(tap: tap, source: source, retained: retained)
        let thread = Thread { [weak self] in
            defer {
                CFMachPortInvalidate(box.tap)
                box.retained.release()
            }
            guard let self, let runLoop = CFRunLoopGetCurrent() else { return }
            let shouldRun = self.tapLock.withLock { () -> Bool in
                guard self.tapPort === box.tap else { return false }
                self.tapRunLoop = runLoop
                return true
            }
            guard shouldRun else { return }
            CFRunLoopAddSource(runLoop, box.source, .commonModes)
            CGEvent.tapEnable(tap: box.tap, enable: true)
            CFRunLoopRun()
            CFRunLoopRemoveSource(runLoop, box.source, .commonModes)
            self.tapLock.withLock {
                if self.tapRunLoop === runLoop { self.tapRunLoop = nil }
            }
        }
        thread.name = "com.freeaudio.volume-keys"
        thread.qualityOfService = .userInteractive
        thread.start()
        tapThread = thread
        isTapActive = true

        keyLog.notice("Event tap installed")
    }

    /// Removes the event tap; the tap thread releases its retained reference once it exits.
    func stop() {
        stopWaitingForAccessibility()
        let (tap, runLoop) = tapLock.withLock { () -> (CFMachPort?, CFRunLoop?) in
            defer { tapPort = nil; tapRunLoop = nil }
            return (tapPort, tapRunLoop)
        }
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let runLoop { CFRunLoopStop(runLoop) }
        tapThread = nil
        isTapActive = false
    }

    // MARK: - Accessibility

    /// The "Open" button next to the permission hint: asks macOS for the permission and opens
    /// the System Settings page. Only resets stale TCC records when `AXIsProcessTrusted()` is
    /// already true while `CGEvent.tapCreate` still fails (stale signature mismatch).
    func openPermissionSettings() {
        start(promptIfNeeded: false)
        guard tapThread == nil else { return }
        requestPermissions(resetStaleRecords: AXIsProcessTrusted())
        if let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    private static let permissionRequestBuildKey = "fa.volumeKeys.permissionRequestBuild"

    /// The first time a build can't start the tap, ask right away instead of waiting for the
    /// Settings button. Only resets TCC records when `AXIsProcessTrusted()` is already true yet
    /// the tap failed (stale code requirement), so transient failures after wake or login never
    /// wipe a valid Accessibility grant.
    private func requestPermissionsOncePerBuild() {
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        guard UserDefaults.standard.string(forKey: Self.permissionRequestBuildKey) != build else { return }
        UserDefaults.standard.set(build, forKey: Self.permissionRequestBuildKey)
        requestPermissions(resetStaleRecords: AXIsProcessTrusted())
    }

    private func requestPermissions(resetStaleRecords: Bool) {
        if resetStaleRecords {
            Task.detached(priority: .userInitiated) {
                for service in ["Accessibility", "PostEvent", "ListenEvent"] {
                    PermissionService.resetOwnRecord(service)
                }
                keyLog.notice("Cleared stale FreeAudio key permission records; asking for Accessibility")
                await MainActor.run {
                    _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
                    _ = CGRequestListenEventAccess()
                }
            }
        } else {
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            _ = CGRequestListenEventAccess()
        }
    }

    private func waitForAccessibility() {
        if accessibilityObserver == nil {
            // Posted when any app's Accessibility permission changes. TCC updates its database
            // a moment later, so try again after a short delay.
            accessibilityObserver = DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name("com.apple.accessibility.api"), object: nil, queue: .main
            ) { _ in
                Task { @MainActor in
                    for delay in [0.5, 2.0] {
                        try? await Task.sleep(for: .seconds(delay))
                        // stop() ended the wait meanwhile: don't start a tap nobody wants.
                        guard VolumeKeyService.shared.accessibilityObserver != nil else { return }
                        VolumeKeyService.shared.start()
                        if VolumeKeyService.shared.isRunning { return }
                    }
                }
            }
        }
        if retryTimer == nil {
            let timer = Timer(timeInterval: 10, repeats: true) { _ in
                MainActor.assumeIsolated { VolumeKeyService.shared.start() }
            }
            timer.tolerance = 2
            RunLoop.main.add(timer, forMode: .common)
            retryTimer = timer
        }
    }

    private func stopWaitingForAccessibility() {
        if let accessibilityObserver {
            DistributedNotificationCenter.default().removeObserver(accessibilityObserver)
        }
        accessibilityObserver = nil
        retryTimer?.invalidate()
        retryTimer = nil
    }

    // MARK: - Event Handling (tap thread)

    /// Returns the event to pass it through, nil to consume it.
    nonisolated func handleEventFromCallback(
        type: CGEventType,
        event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        let passThrough = Unmanaged.passUnretained(event)

        // Re-enable the tap if macOS disabled it due to a timeout; leave explicit user/Secure Input
        // disables alone.
        if type == .tapDisabledByTimeout {
            if let tap = tapLock.withLock({ tapPort }) {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return passThrough
        }
        if type == .tapDisabledByUserInput {
            return passThrough
        }

        guard type.rawValue == Self.cgEventTypeSystemDefinedRaw,
              let nsEvent = NSEvent(cgEvent: event),
              nsEvent.subtype.rawValue == Self.nxSubtypeAuxControlButtons
        else {
            return passThrough
        }

        let data1 = nsEvent.data1
        let keyCode = (data1 >> 16) & 0xFF
        let isKeyDown = ((data1 >> 8) & 0xFF) == 0x0A
        let isRepeat = (data1 & 0x1) != 0

        let key: Key
        switch keyCode {
        case Self.nxKeytypeSoundUp: key = .volumeUp
        case Self.nxKeytypeSoundDown: key = .volumeDown
        case Self.nxKeytypeMute: key = .mute
        default: return passThrough
        }

        // Key-ups always pass through.
        guard isKeyDown else { return passThrough }

        guard tapLock.withLock({ shouldIntercept }) else { return passThrough }

        // Pass through system shortcuts: Command/Control, or Option without Shift (Option+Volume
        // opens System Settings → Sound; Option+Shift+Volume is quarter-step volume).
        let modifiers = nsEvent.modifierFlags.intersection([.option, .shift, .command, .control])
        if modifiers.contains(.command) || modifiers.contains(.control)
            || (modifiers.contains(.option) && !modifiers.contains(.shift)) {
            return passThrough
        }

        Task { @MainActor in
            VolumeKeyService.shared.handler?(key, isRepeat, modifiers)
        }
        return nil
    }
}

/// Hands the tap, its run-loop source, and the callback's retained self reference to the tap thread.
private final class TapThreadContext: @unchecked Sendable {
    let tap: CFMachPort
    let source: CFRunLoopSource
    let retained: Unmanaged<VolumeKeyService>

    init(tap: CFMachPort, source: CFRunLoopSource, retained: Unmanaged<VolumeKeyService>) {
        self.tap = tap
        self.source = source
        self.retained = retained
    }
}
