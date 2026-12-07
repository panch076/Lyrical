import AppKit
import CoreImage.CIFilterBuiltins
import Observation

/// "Stream to a browser": shows the full-screen lyrics on any phone, tablet or
/// TV on the same network, with playback controls. Runs only while turned on
/// in Settings. The page and protocol are shared with the Windows & Linux
/// version; see `StreamServer`.
@MainActor
@Observable
final class LyricStream {
    static let shared = LyricStream()

    private static let ports: ClosedRange<UInt16> = 8790...8799

    private(set) var isRunning = false
    private(set) var url: URL?
    private(set) var qrCode: NSImage?
    private(set) var viewerCount = 0
    private(set) var spectrumViewers = 0
    private(set) var error: String?

    @ObservationIgnored private var server: StreamServer?
    @ObservationIgnored private var lastSettings = ""
    @ObservationIgnored private var artworkCache: (id: String, json: String)?
    @ObservationIgnored private var defaultsObserver: NSObjectProtocol?

    private var model: NowPlayingModel { .shared }

    /// Starts or stops the server to match the setting.
    func sync() {
        let enabled = UserDefaults.standard.bool(forKey: Prefs.streamEnabled)
        if enabled, server == nil { start() } else if !enabled, server != nil { stop() }
    }

    private func start() {
        error = nil
        let server = StreamServer(handlers: .init(
            state: { LyricStream.shared.stateJSON() },
            command: { action, position in LyricStream.shared.perform(action, position: position) },
            viewersChanged: { total, spectrum in LyricStream.shared.viewersChanged(total: total, spectrum: spectrum) }))
        self.server = server
        server.start(ports: Self.ports) { [weak self] port in
            guard let self, self.server === server else { return }
            guard let port else {
                self.error = "Ports \(Self.ports.lowerBound)–\(Self.ports.upperBound) are all in use."
                self.server = nil
                return
            }
            self.isRunning = true
            self.url = URL(string: "http://\(Self.lanAddress() ?? "localhost"):\(port)")
            self.qrCode = self.url.flatMap { Self.qrImage(for: $0.absoluteString) }
        }
        SpectrumAnalyzer.shared.onLevels = { [weak server] levels in
            server?.publish(event: "spectrum", json: "[" + levels.map(String.init).joined(separator: ",") + "]")
        }
        observeNowPlaying()
        observeArtwork()
        observeLyrics()
        lastSettings = settingsJSON()
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { LyricStream.shared.settingsMayHaveChanged() }
        }
    }

    private func stop() {
        server?.stop()
        server = nil
        SpectrumAnalyzer.shared.onLevels = nil
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }
        defaultsObserver = nil
        isRunning = false
        url = nil
        qrCode = nil
        viewersChanged(total: 0, spectrum: 0)
    }

    func publish(event: String, json: String) {
        server?.publish(event: event, json: json)
    }

    private func viewersChanged(total: Int, spectrum: Int) {
        viewerCount = total
        if spectrum != spectrumViewers {
            spectrumViewers = spectrum
            WindowManager.shared.syncVisualizer()
        }
    }

    private func perform(_ action: String, position: Double?) {
        switch action {
        case "playPause": model.togglePlayPause()
        case "next": model.next()
        case "previous": model.previous()
        case "seek": model.seek(to: position ?? 0)
        default: break
        }
    }

    // MARK: - Watching the app

    private func observeNowPlaying() {
        guard server != nil else { return }
        withObservationTracking {
            _ = (model.track, model.source, model.isPlaying, model.clock)
        } onChange: {
            Task { @MainActor in
                let stream = LyricStream.shared
                stream.publish(event: "now-playing", json: Self.encode(stream.nowPlaying()))
                stream.observeNowPlaying()
            }
        }
    }

    private func observeArtwork() {
        guard server != nil else { return }
        withObservationTracking {
            _ = model.artwork
        } onChange: {
            Task { @MainActor in
                let stream = LyricStream.shared
                stream.publish(event: "artwork", json: stream.artworkJSON())
                stream.observeArtwork()
            }
        }
    }

    private func observeLyrics() {
        guard server != nil else { return }
        withObservationTracking {
            _ = (model.lyrics, model.track?.id)
        } onChange: {
            Task { @MainActor in
                let stream = LyricStream.shared
                stream.publish(event: "lyrics", json: Self.encode(stream.lyrics()))
                stream.observeLyrics()
            }
        }
    }

    private func settingsMayHaveChanged() {
        let json = settingsJSON()
        guard json != lastSettings else { return }
        lastSettings = json
        publish(event: "settings-changed", json: json)
    }

    // MARK: - Payloads (the same shapes as desktop/src/types.ts)

    private func stateJSON() -> Data {
        let body = "{\"nowPlaying\":\(Self.encode(nowPlaying())),\"artwork\":\(artworkJSON()),"
            + "\"lyrics\":\(Self.encode(lyrics())),\"settings\":\(settingsJSON()),\"platform\":\"macos\"}"
        return Data(body.utf8)
    }

    private func nowPlaying() -> Any {
        guard let track = model.track, let source = model.source else { return NSNull() }
        let now = Date()
        return [
            "source": source.title,
            "trackId": track.id,
            "title": track.title,
            "artist": track.artist,
            "album": track.album,
            "duration": track.duration.map { $0 as Any } ?? NSNull(),
            "position": model.time(at: now),
            "timestampMs": (now.timeIntervalSince1970 * 1000).rounded(),
            "isPlaying": model.isPlaying,
            "canControl": model.canControl,
            "canSeek": model.canSeek,
        ] as [String: Any]
    }

    private func lyrics() -> Any {
        guard let track = model.track else { return NSNull() }
        var lines: [[String: Any]] = []
        var plain: [String] = []
        let state: String
        switch model.lyrics {
        case .idle: return NSNull()
        case .loading: state = "loading"
        case .synced(let synced):
            state = "synced"
            lines = synced.map { ["time": $0.time, "text": $0.text] }
        case .plain(let text):
            state = "plain"
            plain = text
        case .instrumental: state = "instrumental"
        case .unavailable, .serviceDown: state = "unavailable"
        }
        return ["trackId": track.id, "state": state, "lines": lines, "plain": plain] as [String: Any]
    }

    /// The artwork as a JPEG data URL, made once per song.
    private func artworkJSON() -> String {
        guard let track = model.track else { return "null" }
        if let cache = artworkCache, cache.id == track.id, model.artwork != nil { return cache.json }
        let dataURL: Any = model.artwork.flatMap(Self.jpegDataURL) ?? NSNull()
        let json = Self.encode(["trackId": track.id, "dataUrl": dataURL] as [String: Any])
        if model.artwork != nil { artworkCache = (track.id, json) }
        return json
    }

    private func settingsJSON() -> String {
        let d = UserDefaults.standard
        let glass = switch PanelGlass(rawValue: d.string(forKey: Prefs.panelGlass) ?? "") ?? .regular {
        case .clear: "clear"
        case .tinted: "tinted"
        case .regular: "frosted"
        }
        return Self.encode([
            "glass": glass,
            "showArtwork": d.bool(forKey: Prefs.showArtwork),
            "surroundingLines": d.bool(forKey: Prefs.showNextLine),
            "sweep": d.bool(forKey: Prefs.karaokeSweep),
            "fontScale": d.double(forKey: Prefs.fontScale),
            "syncOffset": d.double(forKey: Prefs.syncOffset),
            "clickThrough": d.bool(forKey: Prefs.panelLocked),
            "floatingVisible": d.bool(forKey: Prefs.floatingVisible),
            "floatingZoom": 1.0,
            "fullscreenZoom": d.double(forKey: Prefs.fullscreenZoom),
            "visualizer": d.bool(forKey: Prefs.visualizer),
            "stream": d.bool(forKey: Prefs.streamEnabled),
        ] as [String: Any])
    }

    static func jsonString(_ value: String) -> String { encode(value) }

    private static func encode(_ value: Any) -> String {
        if value is NSNull { return "null" }
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]) else { return "null" }
        return String(decoding: data, as: UTF8.self)
    }

    private static func jpegDataURL(_ image: NSImage) -> String? {
        let side: CGFloat = 600
        let scale = min(1, side / max(image.size.width, image.size.height, 1))
        let size = NSSize(width: (image.size.width * scale).rounded(), height: (image.size.height * scale).rounded())
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        guard let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85]) else { return nil }
        return "data:image/jpeg;base64," + jpeg.base64EncodedString()
    }

    // MARK: - Address

    /// This Mac's address on the local network (Wi-Fi or Ethernet).
    private static func lanAddress() -> String? {
        var addresses: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addresses) == 0, let first = addresses else { return nil }
        defer { freeifaddrs(addresses) }
        var candidates: [(name: String, address: String)] = []
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let entry = pointer.pointee
            let flags = Int32(entry.ifa_flags)
            guard let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0 else { continue }
            let name = String(cString: entry.ifa_name)
            // Skip VPNs, AirDrop and virtual bridges.
            guard name.hasPrefix("en") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            candidates.append((name, String(cString: host)))
        }
        return candidates.sorted { $0.name < $1.name }.first?.address
    }

    private static func qrImage(for text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        let rep = NSCIImageRep(ciImage: output)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}
