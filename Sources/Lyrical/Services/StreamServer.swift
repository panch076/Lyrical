import Foundation
import Network

/// A tiny HTTP server for "Stream to a browser", speaking the same protocol as
/// the Windows & Linux version so both serve the same full-screen page:
///
/// - `GET /` and `/assets/*`: the page, from the app bundle's `web` folder
/// - `GET /api/state`: everything the page needs to start
/// - `GET /api/events`: live updates as Server-Sent Events
/// - `POST /api/command`: play/pause, next, previous and seek
///
/// Everything here runs on `queue`; callbacks to the app hop to the main queue.
final class StreamServer: @unchecked Sendable {
    struct Handlers {
        /// Produces `/api/state` (called on the main queue).
        var state: @MainActor () -> Data
        var command: @MainActor (_ action: String, _ position: Double?) -> Void
        var viewersChanged: @MainActor (_ total: Int, _ spectrum: Int) -> Void
    }

    /// Events a viewer may fall behind by before it's dropped (it reconnects).
    private static let backlog = 512
    private static let csp = "default-src 'self'; img-src 'self' data: blob:; style-src 'self' 'unsafe-inline'; connect-src 'self'"

    private let queue = DispatchQueue(label: "app.lyrical.stream", qos: .userInitiated)
    private let handlers: Handlers
    private let webRoot: URL?
    private var listener: NWListener?
    private var viewers: [ObjectIdentifier: Viewer] = [:]
    private var pingTimer: DispatchSourceTimer?
    private var files: [String: Data] = [:]

    private final class Flag {
        var value = false
    }

    private final class Viewer {
        let connection: NWConnection
        let spectrum: Bool
        var pending = 0
        init(connection: NWConnection, spectrum: Bool) {
            self.connection = connection
            self.spectrum = spectrum
        }
    }

    init(handlers: Handlers) {
        self.handlers = handlers
        let web = Bundle.main.resourceURL?.appendingPathComponent("web")
        webRoot = web.flatMap { FileManager.default.fileExists(atPath: $0.appendingPathComponent("fullscreen.html").path) ? $0 : nil }
    }

    // MARK: - Lifecycle

    /// Listens on the first free port; `completion` gets it, or nil if all are taken.
    func start(ports: ClosedRange<UInt16>, completion: @escaping @MainActor (UInt16?) -> Void) {
        queue.async { self.listen(on: Array(ports), completion: completion) }
    }

    private func listen(on ports: [UInt16], completion: @escaping @MainActor (UInt16?) -> Void) {
        guard let port = ports.first, let endpointPort = NWEndpoint.Port(rawValue: port) else {
            Task { @MainActor in completion(nil) }
            return
        }
        let parameters = NWParameters.tcp
        guard let listener = try? NWListener(using: parameters, on: endpointPort) else {
            listen(on: Array(ports.dropFirst()), completion: completion)
            return
        }
        let settled = Flag()
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, !settled.value else { return }
            switch state {
            case .ready:
                settled.value = true
                self.listener = listener
                self.startPings()
                Task { @MainActor in completion(port) }
            case .failed, .cancelled:
                settled.value = true
                listener?.cancel()
                self.listen(on: Array(ports.dropFirst()), completion: completion)
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.start(queue: queue)
    }

    func stop() {
        queue.async {
            self.listener?.stateUpdateHandler = nil
            self.listener?.cancel()
            self.listener = nil
            self.pingTimer?.cancel()
            self.pingTimer = nil
            for viewer in self.viewers.values { viewer.connection.cancel() }
            self.viewers.removeAll()
            self.viewersChanged()
        }
    }

    // MARK: - Publishing

    /// Sends an event to every connected browser. `json` is the payload, already encoded.
    func publish(event: String, json: String) {
        queue.async {
            guard !self.viewers.isEmpty else { return }
            // Playback positions are stamped with this Mac's clock; sending the
            // clock alongside lets each browser correct for its own being off.
            let clock = event == "now-playing" ? "event: clock\ndata: \(Self.nowMs())\n\n" : ""
            let message = Data("\(clock)event: \(event)\ndata: \(json)\n\n".utf8)
            // Only browsers showing the visualizer get its ~60 updates a second.
            let spectrumOnly = event.hasPrefix("spectrum")
            for viewer in self.viewers.values where viewer.spectrum || !spectrumOnly {
                self.send(message, to: viewer)
            }
        }
    }

    private func send(_ data: Data, to viewer: Viewer) {
        guard viewer.pending < Self.backlog else {
            drop(viewer)
            return
        }
        viewer.pending += 1
        viewer.connection.send(content: data, completion: .contentProcessed { [weak self] error in
            viewer.pending -= 1
            if error != nil { self?.drop(viewer) }
        })
    }

    private func drop(_ viewer: Viewer) {
        viewer.connection.cancel()
        if viewers.removeValue(forKey: ObjectIdentifier(viewer.connection)) != nil { viewersChanged() }
    }

    private func viewersChanged() {
        let total = viewers.count
        let spectrum = viewers.values.filter(\.spectrum).count
        let callback = handlers.viewersChanged
        Task { @MainActor in callback(total, spectrum) }
    }

    /// Keeps idle connections (and anything between) from timing out.
    private func startPings() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 15, repeating: 15)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let ping = Data(": ping\n\n".utf8)
            for viewer in self.viewers.values { self.send(ping, to: viewer) }
        }
        timer.resume()
        pingTimer = timer
    }

    // MARK: - Requests

    private struct Request {
        var method: String
        var path: String
        var query: String
        var json: Bool
        var body: Data
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        read(connection, buffer: Data())
        // Nothing legitimate takes this long to send a request.
        queue.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self, self.viewers[ObjectIdentifier(connection)] == nil else { return }
            if case .ready = connection.state, !self.responded.contains(ObjectIdentifier(connection)) {
                connection.cancel()
            }
        }
    }

    private var responded = Set<ObjectIdentifier>()

    private func read(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, complete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let request = Self.parse(buffer) {
                self.responded.insert(ObjectIdentifier(connection))
                self.handle(request, on: connection)
            } else if complete || error != nil || buffer.count > 64 * 1024 {
                connection.cancel()
            } else {
                self.read(connection, buffer: buffer)
            }
        }
    }

    /// The request, once its headers and body have all arrived.
    private static func parse(_ buffer: Data) -> Request? {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)),
              let head = String(data: buffer[buffer.startIndex..<end.lowerBound], encoding: .utf8) else { return nil }
        var lines = head.components(separatedBy: "\r\n")
        let start = lines.removeFirst().split(separator: " ")
        guard start.count >= 2 else { return Request(method: "", path: "", query: "", json: false, body: Data()) }
        var length = 0
        var json = false
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            // Clamped both ways: a negative length would otherwise make the body
            // range below invalid and crash the app.
            if name == "content-length" { length = max(0, min(Int(value) ?? 0, 4096)) }
            if name == "content-type" { json = value.lowercased().hasPrefix("application/json") }
        }
        let bodyStart = end.upperBound
        guard buffer.endIndex - bodyStart >= length else { return nil }
        let target = String(start[1]).split(separator: "#", maxSplits: 1).first.map(String.init) ?? "/"
        let parts = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        return Request(
            method: String(start[0]),
            path: parts.first.map(String.init) ?? "/",
            query: parts.count > 1 ? String(parts[1]) : "",
            json: json,
            body: buffer[bodyStart..<(bodyStart + length)])
    }

    private func handle(_ request: Request, on connection: NWConnection) {
        switch (request.method, request.path) {
        case ("GET", "/api/state"):
            let state = handlers.state
            Task { @MainActor in
                let body = state()
                self.queue.async { self.respond(connection, "200 OK", "application/json", body) }
            }
        case ("GET", "/api/events"):
            let spectrum = request.query.split(separator: "&").contains("spectrum=1")
            openEvents(connection, spectrum: spectrum)
        case ("POST", "/api/command"):
            struct Body: Decodable {
                var action: String
                var position: Double?
            }
            // Requiring JSON means another website can't send one from a
            // visitor's browser without a CORS preflight, which is never answered.
            guard request.json, let body = try? JSONDecoder().decode(Body.self, from: request.body) else {
                respond(connection, "400 Bad Request", "text/plain", Data("Bad request".utf8))
                return
            }
            let command = handlers.command
            Task { @MainActor in command(body.action, body.position) }
            respond(connection, "204 No Content", "text/plain", Data())
        case ("GET", let path), ("HEAD", let path):
            serveFile(path, head: request.method == "HEAD", on: connection)
        default:
            respond(connection, "405 Method Not Allowed", "text/plain", Data("Method not allowed".utf8))
        }
    }

    private func serveFile(_ path: String, head: Bool, on connection: NWConnection) {
        guard let webRoot else {
            let note = "<!doctype html><meta name=viewport content='width=device-width'><body style='font:17px -apple-system,sans-serif;padding:2em'>This copy of Lyrical was built without the browser page. Install Node.js and run <code>./build.sh</code> again."
            respond(connection, "503 Service Unavailable", "text/html; charset=utf-8", Data(note.utf8))
            return
        }
        // Only the full-screen page and the files it loads.
        let file: String?
        switch path {
        case "/", "/index.html": file = "fullscreen.html"
        case let p where p.hasPrefix("/assets/") && !p.contains("..") && !p.contains("%"): file = String(p.dropFirst())
        default: file = nil
        }
        guard let file, let data = files[file] ?? (try? Data(contentsOf: webRoot.appendingPathComponent(file))) else {
            respond(connection, "404 Not Found", "text/plain", Data("Not found".utf8))
            return
        }
        files[file] = data
        respond(connection, "200 OK", Self.mimeType(of: file), head ? Data() : data, length: data.count)
    }

    private func respond(_ connection: NWConnection, _ status: String, _ type: String, _ body: Data, length: Int? = nil) {
        let cache = type.hasPrefix("text/html") || type == "application/json"
            ? "no-store"
            // Bundled files have content hashes in their names.
            : "public, max-age=31536000, immutable"
        let header = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(length ?? body.count)\r\n"
            + "Cache-Control: \(cache)\r\nContent-Security-Policy: \(Self.csp)\r\nX-Content-Type-Options: nosniff\r\n"
            + "Connection: close\r\n\r\n"
        var data = Data(header.utf8)
        data.append(body)
        connection.send(content: data, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
        closeWhenDone(connection)
    }

    /// Closes once the browser hangs up, or after a while regardless.
    private func closeWhenDone(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        func wait() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] _, _, complete, error in
                if complete || error != nil {
                    connection.cancel()
                    self?.responded.remove(id)
                } else {
                    wait()
                }
            }
        }
        wait()
        queue.asyncAfter(deadline: .now() + 30) { [weak self] in
            connection.cancel()
            self?.responded.remove(id)
        }
    }

    /// Holds the connection open and forwards events until the browser leaves.
    private func openEvents(_ connection: NWConnection, spectrum: Bool) {
        let header = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-store\r\n"
            + "Connection: keep-alive\r\n\r\nretry: 2000\n\nevent: clock\ndata: \(Self.nowMs())\n\n"
        let viewer = Viewer(connection: connection, spectrum: spectrum)
        let id = ObjectIdentifier(connection)
        responded.remove(id)
        viewers[id] = viewer
        viewersChanged()
        send(Data(header.utf8), to: viewer)
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.drop(viewer)
            default: break
            }
        }
        // A browser that leaves closes its end.
        func wait() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] _, _, complete, error in
                if complete || error != nil { self?.drop(viewer) } else { wait() }
            }
        }
        wait()
    }

    // MARK: - Helpers

    private static func nowMs() -> String {
        String(format: "%.0f", Date().timeIntervalSince1970 * 1000)
    }

    private static func mimeType(of file: String) -> String {
        switch (file as NSString).pathExtension.lowercased() {
        case "html": "text/html; charset=utf-8"
        case "js": "text/javascript; charset=utf-8"
        case "css": "text/css; charset=utf-8"
        case "woff2": "font/woff2"
        case "woff": "font/woff"
        case "svg": "image/svg+xml"
        case "png": "image/png"
        case "json": "application/json"
        default: "application/octet-stream"
        }
    }
}
