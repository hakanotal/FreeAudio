import SwiftUI

/// Audio rows of the Settings section: permission status, saved app settings, engine restart.
struct AudioSettingsRows: View {
    @ObservedObject private var settings = SettingsService.shared
    @ObservedObject private var permission = PermissionService.shared
    @ObservedObject private var devices = DeviceService.shared
    @ObservedObject private var deviceVolume = DeviceVolumeService.shared
    @ObservedObject private var keys = VolumeKeyService.shared
    @State private var showSaved = false
    @State private var keysTrusted = VolumeKeyService.isTrusted

    /// When a software-volume output is currently active, the event tap itself must be running
    /// (don't let a stale `AXIsProcessTrusted() == true` hide the Open/repair button).
    private var keysReady: Bool {
        if deviceVolume.tier == .software { return keys.isTapActive }
        return keys.isTapActive || keysTrusted
    }

    private var permissionText: (String, Color) {
        switch permission.status {
        case .authorized: return (L("İzin verildi", "Granted", "Разрешено"), .green)
        case .denied: return (L("Reddedildi", "Denied", "Запрещено"), .red)
        case .notDetermined: return (L("Henüz sorulmadı", "Not asked yet", "Не запрашивалось"), .secondary)
        case .unavailable: return (L("Bilinmiyor", "Unknown", "Неизвестно"), .secondary)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // System Audio Recording permission
            HStack(spacing: 6) {
                MenuItemIcon(systemName: "waveform.badge.mic", color: .orange)
                    .accessibilityHidden(true)
                Text(L("Sistem sesi kaydı", "System audio recording", "Системный звук"))
                    .font(.body)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(permissionText.0)
                    .font(.caption)
                    .foregroundColor(permissionText.1)
                    .lineLimit(1)
                if permission.status == .denied || permission.status == .notDetermined {
                    Button(L("Aç", "Open", "Открыть")) { PermissionService.shared.openSystemSettings() }
                        .buttonStyle(.borderless)
                        .font(.caption)
                }
            }
            .padding(.horizontal, 12)
            .help(L("Uygulama ses düzeyleri için gerekir. Gizlilik ve Güvenlik → Ekran ve Sistem Sesi Kaydı altında yönetilir.",
                    "Needed for per-app volume. Managed under Privacy & Security → Screen & System Audio Recording.",
                    "Нужно для управления громкостью приложений. Настраивается в разделе «Конфиденциальность и безопасность» → «Запись экрана и системного звука»."))

            // Volume keys (only relevant with a software-volume output)
            if devices.outputDevices.contains(where: { !$0.hasHardwareVolume || settings.deviceSetting(for: $0.uid).forceSoftware }) {
                HStack(spacing: 6) {
                    MenuItemIcon(systemName: "keyboard", color: .blue)
                        .accessibilityHidden(true)
                    Text(L("Ses tuşları", "Volume keys", "Клавиши громкости"))
                        .font(.body)
                    Spacer(minLength: 8)
                    Text(keysReady ? L("Hazır", "Ready", "Готово") : L("İzin gerekli", "Needs permission", "Нужно разрешение"))
                        .font(.caption)
                        .foregroundColor(keysReady ? .green : .orange)
                    if !keysReady {
                        Button(L("Aç", "Open", "Открыть")) {
                            keys.openPermissionSettings()
                            keysTrusted = VolumeKeyService.isTrusted
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    }
                }
                .padding(.horizontal, 12)
                .help(L("Yazılım ses düzeyli bir çıkışta (ör. HDMI monitör) ses tuşlarını FreeAudio yönetir. Bunun için \(VolumeKeyService.permissionSettingsPath) altında izin gerekir.",
                        "On an output with software volume (e.g. an HDMI monitor) FreeAudio handles the volume keys. This needs permission under \(VolumeKeyService.permissionSettingsPath).",
                        "На выходе с программной громкостью (например, HDMI-монитор) клавишами громкости управляет FreeAudio. Для этого нужно разрешение в разделе \(VolumeKeyService.permissionSettingsPath)."))
                .onAppear { keysTrusted = VolumeKeyService.isTrusted }
                .onChange(of: keys.isTapActive) { keysTrusted = VolumeKeyService.isTrusted }
            }

            // Saved per-app settings
            HStack(spacing: 6) {
                MenuItemIcon(systemName: "slider.horizontal.3", color: .purple)
                    .accessibilityHidden(true)
                Text(L("Kayıtlı uygulama ayarları", "Saved app settings", "Сохранённые настройки приложений"))
                    .font(.body)
                Spacer(minLength: 8)
                Text("\(settings.appSettings.count)")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .monospacedDigit()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .rotationEffect(.degrees(showSaved ? 90 : 0))
                    .animation(Disclosure.chevron, value: showSaved)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 12)
            .contentShape(Rectangle())
            .onTapGesture {
                showSaved.toggle()
            }
            .help(L("Varsayılandan farklı ayarı olan uygulamalar",
                    "Apps whose settings differ from default",
                    "Приложения с настройками, отличными от значений по умолчанию"))
            .accessibilityAddTraits(.isButton)

            if showSaved {
                SavedAppSettingsList()
                    .padding(.leading, 32)
                    .transition(Disclosure.content)
            }

            // Restart the audio engine
            HStack(spacing: 6) {
                MenuItemIcon(systemName: "arrow.triangle.2.circlepath", color: .gray)
                    .accessibilityHidden(true)
                Text(L("Ses motoru", "Audio engine", "Звуковой движок"))
                    .font(.body)
                Spacer(minLength: 8)
                Button(L("Yeniden başlat", "Restart", "Перезапустить")) { TapService.shared.restartAll() }
                    .buttonStyle(.borderless)
                    .font(.caption)
            }
            .padding(.horizontal, 12)
            .help(L("Tüm uygulama dokunuşlarını kaldırıp yeniden kurar. Bir uygulamanın sesi takılırsa kullanın.",
                    "Removes and rebuilds every app tap. Use it if an app's audio gets stuck.",
                    "Удаляет и заново создаёт все захваты звука приложений. Используйте, если звук приложения завис."))
        }
    }
}

struct SavedAppSettingsList: View {
    @ObservedObject private var settings = SettingsService.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if settings.appSettings.isEmpty {
                Text(L("Tüm uygulamalar varsayılan ayarda", "All apps are at default settings", "Все приложения с настройками по умолчанию"))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 12)
            } else {
                ForEach(settings.appSettings.keys.sorted(), id: \.self) { key in
                    if let setting = settings.appSettings[key] {
                        SavedAppSettingRow(key: key, setting: setting)
                    }
                }
                HStack {
                    Spacer()
                    Button(L("Tümünü sıfırla", "Reset all", "Сбросить все")) { settings.resetAllAppSettings() }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .foregroundColor(.red)
                }
                .padding(.horizontal, 12)
            }
        }
        .padding(.vertical, 2)
    }
}

struct SavedAppSettingRow: View {
    let key: String
    let setting: AppSetting
    @State private var isHovered = false

    private var summary: String {
        var parts = ["\(Int(setting.level.rounded()))%"]
        if setting.muted { parts.append(L("sessiz", "muted", "без звука")) }
        if setting.outputDeviceUID != nil { parts.append("→ " + (setting.outputDeviceName ?? L("aygıt", "device", "устройство"))) }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 6) {
            Text(setting.name ?? key)
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Text(summary)
                .font(.caption2)
                .foregroundColor(.secondary)
            Button {
                SettingsService.shared.resetAppSetting(key)
            } label: {
                Image(systemName: "arrow.counterclockwise")
                    .font(.caption2)
            }
            .buttonStyle(.plain)
            .foregroundColor(isHovered ? .primary : .secondary)
            .help(L("Varsayılana döndür", "Reset to default", "Сбросить к значению по умолчанию"))
            .accessibilityLabel(L("\(setting.name ?? key) ayarını sıfırla",
                                  "Reset \(setting.name ?? key)",
                                  "Сбросить настройки \(setting.name ?? key)"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 2)
        .onHover { isHovered = $0 }
    }
}
