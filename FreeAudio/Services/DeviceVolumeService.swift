import Combine
import CoreAudio
import Foundation

/// Volume and mute of the default output device. Hardware devices are read and written through
/// `VirtualMainVolume` and `Mute`. Devices without a working volume control (HDMI/DisplayPort
/// monitors, or a forced override) get software volume: the setting is stored per device UID and
/// `TapService` applies it with a rest tap.
@MainActor
final class DeviceVolumeService: ObservableObject, @unchecked Sendable {
    static let shared = DeviceVolumeService()
    private init() {}

    enum Tier: Sendable {
        case hardware, software
    }

    /// Slider position 0–1. For hardware devices this is the driver's volume scalar, which is
    /// already tapered (no extra curve).
    @Published private(set) var volume: Double = 1
    @Published private(set) var isMuted = false
    @Published private(set) var canMute = false
    @Published private(set) var tier: Tier = .hardware
    @Published private(set) var deviceUID: String?
    @Published private(set) var deviceName: String = ""

    private var device: AudioHardwareDevice?
    private var hasHardwareVolume = true
    private var cancellables: Set<AnyCancellable> = []
    private var listeners: [PropertyListener] = []
    private var rereadTask: Task<Void, Never>?

    /// Follows `device` (the default output). Safe to call repeatedly with the same device;
    /// `force` re-registers the listeners anyway.
    func bind(to audioDevice: AudioDevice?, force: Bool = false) {
        if cancellables.isEmpty {
            // Software volume and the override live in settings.
            SettingsService.shared.$deviceSettings
                .sink { [weak self] _ in Task { @MainActor in self?.applyTier(); self?.read() } }
                .store(in: &cancellables)
        }
        let sameDevice = audioDevice?.uid == deviceUID && audioDevice?.objectID == device?.id
        if sameDevice, let audioDevice, audioDevice.name != deviceName { deviceName = audioDevice.name }
        // A changed capability on the same device (a volume control that only became settable
        // after a Bluetooth handshake) re-binds too: the tier and the listened-to address depend on it.
        let capabilityChanged = audioDevice.map { $0.hasHardwareVolume != hasHardwareVolume } ?? false
        guard force || !sameDevice || capabilityChanged else { return }
        listeners.forEach { $0.cancel() }
        listeners = []
        rereadTask?.cancel()
        deviceUID = audioDevice?.uid
        guard let audioDevice else {
            device = nil
            return
        }
        let hardwareDevice = AudioHardwareDevice(id: audioDevice.objectID)
        device = hardwareDevice
        deviceName = audioDevice.name
        hasHardwareVolume = audioDevice.hasHardwareVolume
        applyTier()

        // Some USB DACs accept a VirtualMainVolume listener without firing it, notifying only on
        // per-channel addresses; listen to every address the device supports (`read()` deduplicates).
        for address in [CoreAudioAddress.virtualMainVolume, CoreAudioAddress.volumeScalarMain, CoreAudioAddress.volumeScalarLeft] {
            if let listener = PropertyListener(object: audioDevice.objectID, address: address, handler: { [weak self] in self?.read() }) {
                listeners.append(listener)
            }
        }
        if let listener = PropertyListener(object: audioDevice.objectID, address: CoreAudioAddress.mute, handler: { [weak self] in self?.read() }) {
            listeners.append(listener)
        }
        read()
        // Bluetooth devices report 1.0 until their handshake finishes; read again shortly.
        if audioDevice.transport == .bluetooth {
            rereadTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled else { return }
                self?.read()
            }
        }
    }

    /// coreaudiod restarted: its listeners are gone even when the device kept its object ID.
    func rebind() {
        bind(to: DeviceService.shared.defaultOutput, force: true)
    }

    /// Software when the device has no settable volume control or the user forced it.
    private func applyTier() {
        guard let deviceUID else { return }
        let software = SettingsService.shared.deviceSetting(for: deviceUID).usesSoftwareVolume(hasHardwareVolume: hasHardwareVolume)
        let newTier: Tier = software ? .software : .hardware
        if newTier != tier { tier = newTier }
    }

    private func read() {
        guard let device, let deviceUID else { return }
        if tier == .software {
            let setting = SettingsService.shared.deviceSetting(for: deviceUID)
            if abs(setting.softwareVolume - volume) > 0.0001 { volume = setting.softwareVolume }
            if setting.softwareMuted != isMuted { isMuted = setting.softwareMuted }
            if !canMute { canMute = true }
            return
        }
        if let scalar = device.float32(CoreAudioAddress.virtualMainVolume) {
            // The left/right notifications arrive separately with the same value; skip repeats.
            let value = Double(scalar)
            if abs(value - volume) > 0.0001 { volume = value }
        }
        let mutable = device.isSettable(CoreAudioAddress.mute)
        if mutable != canMute { canMute = mutable }
        let muted = (device.uint32(CoreAudioAddress.mute) ?? 0) != 0
        if muted != isMuted { isMuted = muted }
    }

    func setVolume(_ value: Double, unmute: Bool = true) {
        guard let device, let deviceUID else { return }
        let clamped = min(max(value, 0), 1)
        volume = clamped
        if tier == .software {
            SettingsService.shared.updateDeviceSetting(deviceUID, name: deviceName) { setting in
                setting.softwareVolume = clamped
                // Moving the slider or pressing Volume Up unmutes, as macOS does; Volume Down keeps mute.
                if unmute, clamped > 0 { setting.softwareMuted = false }
            }
            if unmute, clamped > 0 { isMuted = false }
            return
        }
        do {
            try device.setFloat32(Float32(clamped), CoreAudioAddress.virtualMainVolume)
        } catch {
            engineLog.error("Setting the output volume failed: \(error.localizedDescription, privacy: .public)")
            read()
            return
        }
        if unmute, isMuted, clamped > 0 { setMuted(false) }
    }

    func setMuted(_ muted: Bool) {
        guard canMute, let device, let deviceUID else { return }
        if tier == .software {
            isMuted = muted
            SettingsService.shared.updateDeviceSetting(deviceUID, name: deviceName) { $0.softwareMuted = muted }
            return
        }
        // Show what the device reports afterwards, not the request, in case the write fails.
        do {
            try device.setUInt32(muted ? 1 : 0, CoreAudioAddress.mute)
        } catch {
            engineLog.error("Muting the output failed: \(error.localizedDescription, privacy: .public)")
        }
        read()
    }

    /// Volume-key step on the software tier: `step` is a slider fraction (±1/16, or ±1/64 with
    /// Option+Shift). Volume up unmutes; reaching 0 is left unmuted, like macOS.
    func step(by step: Double) {
        if isMuted, step > 0 { setMuted(false) }
        setVolume(volume + step, unmute: step > 0)
    }

    /// Use software volume for a device that has a hardware control (when that control doesn't
    /// actually change the level).
    func setForceSoftware(_ forced: Bool, for device: AudioDevice) {
        SettingsService.shared.updateDeviceSetting(device.uid, name: device.name) { $0.forceSoftware = forced }
    }

    func isForcedSoftware(_ device: AudioDevice) -> Bool {
        SettingsService.shared.deviceSetting(for: device.uid).forceSoftware
    }
}
