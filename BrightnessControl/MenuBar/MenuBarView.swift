import AppKit
import SwiftUI

struct MenuBarView: View {
    @EnvironmentObject private var appState: AppState
    @State private var editingShortcuts = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 28, height: 28)
                    .accessibilityHidden(true)
                Text("BrightnessControl").font(.headline)
                Spacer()
                Button {
                    appState.refresh(.manual)
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Re-detect displays")
            }

            if appState.syncEnabled {
                BrightnessSliderRow(
                    title: "All displays",
                    value: Binding(get: { appState.globalBrightness },
                                   set: { appState.setAllDisplays($0) })
                )
                Divider()
            }

            if appState.displays.isEmpty {
                Text("No displays detected")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(appState.displays) { display in
                    DisplayRow(display: display)
                        .disabled(appState.syncEnabled)
                        .opacity(appState.syncEnabled ? 0.5 : 1)
                }
            }

            Divider()

            Toggle("Sync all displays", isOn: $appState.syncEnabled)
            Toggle("Launch at login", isOn: $appState.launchAtLogin)
            Toggle("Show in menu bar", isOn: $appState.showMenuBarIcon)
                .help("Reopen BrightnessControl from Applications or Spotlight to show its controls when the icon is hidden.")
            HStack {
                Toggle("\(appState.brightnessShortcuts.decrease.label) / \(appState.brightnessShortcuts.increase.label) brightness keys",
                       isOn: $appState.fkeysEnabled)
                Spacer()
                Button("Change…") { editingShortcuts = true }
                    .accessibilityLabel("Change brightness keys")
                    .controlSize(.small)
                    .disabled(editingShortcuts)
            }
            if editingShortcuts {
                BrightnessShortcutEditor(shortcuts: appState.brightnessShortcuts) { editingShortcuts = false }
            } else if let error = appState.shortcutRegistrationError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            Toggle("Intercept system brightness keys", isOn: $appState.interceptMediaKeys)

            if appState.interceptMediaKeys && !appState.accessibilityTrusted {
                Text("Waiting for Accessibility permission — grant it in System Settings → Privacy & Security → Accessibility and this activates automatically.")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !appState.accessibilityTrusted && !appState.syncEnabled {
                HStack(alignment: .top, spacing: 8) {
                    Text("Without Accessibility the keys guess which display you're on from the frontmost window. Grant it to follow the focused window exactly.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Grant…") { appState.requestAccessibilityPermission() }
                        .controlSize(.small)
                }
            }

            Divider()

            HStack {
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
        .toggleStyle(.checkbox)
        .padding(12)
        .frame(width: 320)
        .onAppear { appState.controlsOpened() }
    }
}

private struct BrightnessShortcutEditor: View {
    @EnvironmentObject private var appState: AppState
    @State private var shortcuts: BrightnessShortcuts
    @State private var recording: WritableKeyPath<BrightnessShortcuts, BrightnessShortcut>?
    @State private var recordingWindow: NSWindow?
    @State private var keyMonitor: Any?
    @State private var error: String?
    let close: () -> Void

    init(shortcuts: BrightnessShortcuts, close: @escaping () -> Void) {
        _shortcuts = State(initialValue: shortcuts)
        self.close = close
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            shortcutRow("Decrease brightness", keyPath: \.decrease)
            shortcutRow("Increase brightness", keyPath: \.increase)

            if recording != nil {
                Text("Press a function key or a key with Control, Option, or Command. Hold Fn if the key normally sends a system action.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Button("Reset to F1 / F2") {
                    stopRecording()
                    shortcuts = .defaults
                    error = nil
                }
                Spacer()
                Button("Cancel") {
                    stopRecording()
                    close()
                }
                Button("Save") {
                    error = appState.saveBrightnessShortcuts(shortcuts)
                    if error == nil { close() }
                }
                .disabled(recording != nil)
            }
        }
        .controlSize(.small)
        .padding(8)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { notification in
            if let recordingWindow, notification.object as? NSWindow === recordingWindow { stopRecording() }
        }
        .onDisappear(perform: stopRecording)
    }

    private func shortcutRow(_ title: String, keyPath: WritableKeyPath<BrightnessShortcuts, BrightnessShortcut>) -> some View {
        HStack {
            Text(title)
            Spacer()
            Button(recording == keyPath ? "Press keys…" : shortcuts[keyPath: keyPath].label) {
                startRecording(keyPath)
            }
            .accessibilityLabel("Record \(title.lowercased()) shortcut")
            .accessibilityValue(shortcuts[keyPath: keyPath].label)
        }
    }

    private func startRecording(_ keyPath: WritableKeyPath<BrightnessShortcuts, BrightnessShortcut>) {
        stopRecording()
        error = nil
        recording = keyPath
        recordingWindow = NSApp.keyWindow
        appState.beginShortcutRecording()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if let recordingWindow, event.window !== recordingWindow { return event }
            if event.isARepeat { return nil }
            if event.charactersIgnoringModifiers == "\u{1b}",
               event.modifierFlags.intersection([.control, .option, .shift, .command]).isEmpty {
                error = nil
                stopRecording()
            } else if let shortcut = BrightnessShortcut(event: event) {
                shortcuts[keyPath: keyPath] = shortcut
                error = nil
                stopRecording()
            } else {
                error = "Use a function key or add Control, Option, or Command."
            }
            return nil
        }
    }

    private func stopRecording() {
        guard recording != nil else { return }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        recording = nil
        recordingWindow = nil
        appState.endShortcutRecording()
    }
}

private struct DisplayRow: View {
    @ObservedObject var display: Display
    @EnvironmentObject private var appState: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(display.name)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                Spacer()
                MethodBadge(method: display.method)
            }
            BrightnessSliderRow(
                title: nil,
                value: Binding(get: { display.brightness },
                               set: { appState.setBrightness($0, for: display) })
            )
            .disabled(display.method == .none)

            if display.xdr != nil {
                HStack(spacing: 6) {
                    Image(systemName: "sun.max.trianglebadge.exclamationmark")
                        .font(.system(size: 10))
                        .foregroundStyle(.yellow)
                    Slider(value: Binding(get: { display.xdrBoost },
                                          set: { appState.setXDRBoost($0, for: display) }),
                           in: 0...1)
                    Text("XDR")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.yellow)
                }
                Text("Boost past 100% using the panel's HDR headroom (up to ~1600 nits). Uses more battery.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if display.method == .none {
                Text("This display can't be controlled.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct BrightnessSliderRow: View {
    let title: String?
    @Binding var value: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let title {
                Text(title).font(.system(size: 12, weight: .medium))
            }
            HStack(spacing: 6) {
                Image(systemName: "sun.min")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Slider(value: $value, in: 0...1)
                Image(systemName: "sun.max")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct MethodBadge: View {
    let method: ControlMethod

    private var color: Color {
        switch method {
        case .native: return .green
        case .ddc: return .blue
        case .software: return .orange
        case .none: return .gray
        }
    }

    var body: some View {
        Text(method.label)
            .font(.system(size: 9, weight: .semibold))
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(color.opacity(0.16), in: Capsule())
            .foregroundStyle(color)
    }
}
