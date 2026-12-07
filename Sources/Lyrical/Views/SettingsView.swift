import ServiceManagement
import SwiftUI

struct SettingsView: View {
    @Environment(NowPlayingModel.self) private var model
    @Environment(WindowManager.self) private var windows

    @AppStorage(Prefs.fontScale) private var fontScale = 1.0
    @AppStorage(Prefs.syncOffset) private var syncOffset = 0.0
    @AppStorage(Prefs.panelGlass) private var panelGlass = PanelGlass.regular.rawValue
    @AppStorage(Prefs.showArtwork) private var showArtwork = true
    @AppStorage(Prefs.showNextLine) private var showNextLine = true
    @AppStorage(Prefs.karaokeSweep) private var karaokeSweep = true
    @AppStorage(Prefs.shazamEnabled) private var shazamEnabled = true
    @AppStorage(Prefs.fullscreenZoom) private var fullscreenZoom = 1.0
    @AppStorage(Prefs.visualizer) private var visualizer = true
    @AppStorage(Prefs.streamEnabled) private var streamEnabled = false

    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        Form {
            Section("Floating Lyrics") {
                Picker("Glass", selection: $panelGlass) {
                    ForEach(PanelGlass.allCases) { Text($0.title).tag($0.rawValue) }
                }
                .pickerStyle(.segmented)
                Toggle("Show album art", isOn: $showArtwork)
                Toggle("Show previous and next lines", isOn: $showNextLine)
                Toggle("Highlight lines as they're sung (floating & full screen)", isOn: $karaokeSweep)
                LabeledContent("Size") {
                    HStack {
                        Image(systemName: "textformat.size.smaller")
                        Slider(value: $fontScale, in: Prefs.floatingScaleRange)
                        Image(systemName: "textformat.size.larger")
                    }
                }
            }

            Section {
                LabeledContent("Size") {
                    HStack {
                        Image(systemName: "textformat.size.smaller")
                        Slider(value: $fullscreenZoom, in: Prefs.fullscreenZoomRange)
                        Image(systemName: "textformat.size.larger")
                    }
                }
                Toggle("Show visualizer", isOn: $visualizer)
                    .onChange(of: visualizer) { windows.syncVisualizer() }
                if let message = windows.visualizerMessage, visualizer {
                    Text(message).foregroundStyle(.orange)
                }
            } header: {
                Text("Full Screen")
            } footer: {
                Text("Pinch, or press ⌘+ and ⌘−, to resize either window (⌘0 resets). Press V in full screen to show or hide the visualizer.")
            }

            StreamSection(enabled: $streamEnabled)

            Section {
                LabeledContent("Lyrics timing") {
                    HStack {
                        Slider(value: $syncOffset, in: -3...3, step: 0.05)
                        Text(String(format: "%+.2fs", syncOffset))
                            .monospacedDigit()
                            .frame(width: 56, alignment: .trailing)
                        Button("Reset") { syncOffset = 0 }
                            .disabled(syncOffset == 0)
                    }
                }
            } header: {
                Text("Sync")
            } footer: {
                Text("Positive values show lyrics earlier, negative values later.")
            }

            Section {
                Toggle("Identify songs playing in any app", isOn: $shazamEnabled)
                    .onChange(of: shazamEnabled) { _, enabled in model.setShazamEnabled(enabled) }
                LabeledContent("Status") {
                    Text(model.shazamStatus.label).foregroundStyle(model.shazamStatus.tint)
                }
            } header: {
                Text("Recognition")
            } footer: {
                Text("Apple Music and Spotify are read directly for exact timing. Audio from any other app — browsers, video players — is identified with Shazam, which needs the Screen & System Audio Recording permission.")
            }

            Section("General") {
                Toggle("Open at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, enabled in
                        do {
                            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                        } catch {
                            launchAtLogin = SMAppService.mainApp.status == .enabled
                        }
                    }
                LabeledContent("Lyrics provider") {
                    Link("LRCLIB", destination: URL(string: "https://lrclib.net")!)
                }
            }
        }
        .formStyle(.grouped)
        .onChange(of: fontScale) { windows.floatingScaleChanged() }
        .onChange(of: showNextLine) { windows.updatePanelSizeLimits() }
        .onChange(of: showArtwork) { windows.updatePanelSizeLimits() }
        .frame(width: 500)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// "Stream to a browser": on/off, then the address and a QR code to open it.
private struct StreamSection: View {
    @Binding var enabled: Bool
    @State private var copied = false

    private var stream: LyricStream { .shared }

    var body: some View {
        Section {
            Toggle("Stream to a browser", isOn: $enabled)
                .onChange(of: enabled) { stream.sync() }
            if let error = stream.error {
                Text(error).foregroundStyle(.orange)
            } else if enabled, let url = stream.url {
                HStack(alignment: .center, spacing: 16) {
                    if let qr = stream.qrCode {
                        Image(nsImage: qr)
                            .interpolation(.none)
                            .resizable()
                            .frame(width: 112, height: 112)
                            .padding(6)
                            .background(.white, in: .rect(cornerRadius: 8))
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text(url.absoluteString)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                        Text(viewers)
                            .foregroundStyle(.secondary)
                        Button(copied ? "Copied" : "Copy Address") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(url.absoluteString, forType: .string)
                            copied = true
                            Task {
                                try? await Task.sleep(for: .seconds(1.5))
                                copied = false
                            }
                        }
                    }
                }
                .padding(.vertical, 4)
            }
        } header: {
            Text("Stream to a Browser")
        } footer: {
            Text("Shows the full-screen lyrics, with playback controls, on any phone, tablet or TV on the same Wi-Fi. Scan the code or type the address into a browser. Only devices on your network can connect. If macOS asks whether Lyrical may accept incoming connections, choose Allow.")
        }
    }

    private var viewers: String {
        switch stream.viewerCount {
        case 0: "No browsers watching"
        case 1: "1 browser watching"
        case let n: "\(n) browsers watching"
        }
    }
}
