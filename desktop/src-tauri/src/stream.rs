//! Shows the full-screen lyrics in any browser on the local network.
//!
//! A tiny HTTP server, running only while "Stream to a browser" is on, serves
//! the full-screen page from the app's own bundled files plus:
//!
//! - `GET /api/state`: everything the page needs to start
//! - `GET /api/events`: the same events the app's windows get, as Server-Sent Events
//! - `POST /api/command`: play/pause, next, previous and seek
//!
//! Each connection gets its own thread; a handful of viewers is the expected load.

use serde::{Deserialize, Serialize};
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{IpAddr, Ipv4Addr, Shutdown, SocketAddr, TcpListener, TcpStream, UdpSocket};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{sync_channel, RecvTimeoutError, SyncSender, TrySendError};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tauri::{AppHandle, Emitter, Manager};

/// The first free one is used.
const PORTS: std::ops::RangeInclusive<u16> = 8790..=8799;
/// Events a viewer may fall behind by before it's dropped (it reconnects).
const BACKLOG: usize = 512;
const CSP: &str = "default-src 'self'; img-src 'self' data: blob:; style-src 'self' 'unsafe-inline'; connect-src 'self'";

#[derive(Default)]
pub struct Stream {
    server: Mutex<Option<Server>>,
    viewers: Mutex<Vec<Viewer>>,
}

struct Viewer {
    sender: SyncSender<Arc<str>>,
    /// Only browsers showing the visualizer get its ~60 updates a second.
    spectrum: bool,
}

struct Server {
    port: u16,
    stop: Arc<AtomicBool>,
}

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct StreamInfo {
    running: bool,
    url: Option<String>,
    /// SVG QR code for `url`.
    qr: Option<String>,
    viewers: usize,
    error: Option<String>,
}

impl Stream {
    /// Sends an event to every connected browser.
    pub fn publish<S: Serialize>(&self, app: &AppHandle, event: &str, payload: &S) {
        let mut viewers = self.viewers.lock().unwrap();
        if viewers.is_empty() {
            return;
        }
        let Ok(data) = serde_json::to_string(payload) else { return };
        // Playback positions are stamped with this computer's clock; sending the
        // clock alongside lets each browser correct for its own being off.
        let clock = if event == "now-playing" { format!("event: clock\ndata: {}\n\n", now_ms()) } else { String::new() };
        let message: Arc<str> = format!("{clock}event: {event}\ndata: {data}\n\n").into();
        let spectrum = event.starts_with("spectrum");
        let before = viewers.len();
        viewers.retain(|viewer| {
            if spectrum && !viewer.spectrum {
                return true;
            }
            match viewer.sender.try_send(message.clone()) {
                Ok(()) => true,
                Err(TrySendError::Full(_) | TrySendError::Disconnected(_)) => false,
            }
        });
        let changed = viewers.len() != before;
        drop(viewers);
        if changed {
            viewers_changed(app);
        }
    }

    pub fn viewer_count(&self) -> usize {
        self.viewers.lock().unwrap().len()
    }

    /// Browsers that want the visualizer's levels (audio is captured for them).
    pub fn spectrum_viewers(&self) -> usize {
        self.viewers.lock().unwrap().iter().filter(|v| v.spectrum).count()
    }

    pub fn info(&self) -> StreamInfo {
        let port = self.server.lock().unwrap().as_ref().map(|s| s.port);
        let url = port.map(|port| format!("http://{}:{port}", lan_ip().unwrap_or(IpAddr::V4(Ipv4Addr::LOCALHOST))));
        StreamInfo {
            running: port.is_some(),
            qr: url.as_deref().and_then(qr_svg),
            url,
            viewers: self.viewer_count(),
            error: None,
        }
    }
}

/// Starts or stops the server to match the setting.
pub fn sync(app: &AppHandle, enabled: bool) {
    let stream = app.state::<Stream>();
    let mut server = stream.server.lock().unwrap();
    if enabled == server.is_some() {
        return;
    }
    let mut error = None;
    if let Some(running) = server.take() {
        running.stop.store(true, Ordering::SeqCst);
        // Wake the accept loop so it sees the flag.
        let _ = TcpStream::connect_timeout(&SocketAddr::from((Ipv4Addr::LOCALHOST, running.port)), Duration::from_millis(300));
        stream.viewers.lock().unwrap().clear();
    } else {
        match PORTS.into_iter().find_map(|port| TcpListener::bind((Ipv4Addr::UNSPECIFIED, port)).ok().map(|l| (port, l))) {
            Some((port, listener)) => {
                let stop = Arc::new(AtomicBool::new(false));
                spawn_server(app.clone(), listener, stop.clone());
                *server = Some(Server { port, stop });
            }
            None => error = Some(format!("Ports {}–{} are all in use.", PORTS.start(), PORTS.end())),
        }
    }
    drop(server);
    let mut info = stream.info();
    info.error = error;
    let _ = app.emit("stream-changed", &info);
    crate::viewers_changed(app);
}

fn viewers_changed(app: &AppHandle) {
    let _ = app.emit("stream-changed", app.state::<Stream>().info());
    crate::viewers_changed(app);
}

fn spawn_server(app: AppHandle, listener: TcpListener, stop: Arc<AtomicBool>) {
    std::thread::spawn(move || {
        for connection in listener.incoming() {
            if stop.load(Ordering::SeqCst) {
                break;
            }
            let Ok(connection) = connection else { continue };
            let (app, stop) = (app.clone(), stop.clone());
            std::thread::spawn(move || {
                let _ = handle(&app, connection, &stop);
            });
        }
    });
}

struct Request {
    method: String,
    path: String,
    query: String,
    json: bool,
    body: Vec<u8>,
}

fn read_request(connection: &TcpStream) -> std::io::Result<Request> {
    let mut reader = BufReader::new(connection.try_clone()?.take(64 * 1024));
    let mut line = String::new();
    reader.read_line(&mut line)?;
    let mut parts = line.split_whitespace();
    let method = parts.next().unwrap_or_default().to_string();
    let target = parts.next().unwrap_or("/");
    let target = target.split('#').next().unwrap_or("/");
    let (path, query) = target.split_once('?').unwrap_or((target, ""));
    let (path, query) = (path.to_string(), query.to_string());
    let (mut length, mut json) = (0usize, false);
    loop {
        let mut header = String::new();
        if reader.read_line(&mut header)? == 0 {
            break;
        }
        let header = header.trim_end();
        if header.is_empty() {
            break;
        }
        if let Some((name, value)) = header.split_once(':') {
            let value = value.trim();
            if name.eq_ignore_ascii_case("content-length") {
                length = value.parse().unwrap_or(0);
            } else if name.eq_ignore_ascii_case("content-type") {
                json = value.starts_with("application/json");
            }
        }
    }
    let mut body = vec![0; length.min(4096)];
    reader.read_exact(&mut body)?;
    Ok(Request { method, path, query, json, body })
}

fn handle(app: &AppHandle, mut connection: TcpStream, stop: &AtomicBool) -> std::io::Result<()> {
    connection.set_read_timeout(Some(Duration::from_secs(10)))?;
    connection.set_write_timeout(Some(Duration::from_secs(10)))?;
    let request = read_request(&connection)?;
    match (request.method.as_str(), request.path.as_str()) {
        ("GET", "/api/state") => {
            let body = serde_json::to_vec(&crate::state_payload(app)).unwrap_or_default();
            respond(&mut connection, "200 OK", "application/json", &body)
        }
        ("GET", "/api/events") => {
            let spectrum = request.query.split('&').any(|pair| pair == "spectrum=1");
            events(app, connection, stop, spectrum)
        }
        ("POST", "/api/command") => {
            #[derive(Deserialize)]
            struct Body {
                action: String,
                position: Option<f64>,
            }
            // Requiring JSON means another website can't send one from a
            // visitor's browser without a CORS preflight, which is never answered.
            match serde_json::from_slice::<Body>(&request.body) {
                Ok(body) if request.json => {
                    crate::send_media_command(app, &body.action, body.position);
                    respond(&mut connection, "204 No Content", "text/plain", b"")
                }
                _ => respond(&mut connection, "400 Bad Request", "text/plain", b"Bad request"),
            }
        }
        ("GET" | "HEAD", path) => {
            // Only the full-screen page and the files it loads.
            let file = match path {
                "/" | "/index.html" => Some("fullscreen.html"),
                p if p.starts_with("/assets/") && !p.contains("..") => Some(&p[1..]),
                _ => None,
            };
            match file.and_then(|f| app.asset_resolver().get(f.to_string())) {
                Some(asset) => {
                    let body = if request.method == "HEAD" { &[][..] } else { asset.bytes() };
                    respond(&mut connection, "200 OK", asset.mime_type(), body)
                }
                None => respond(&mut connection, "404 Not Found", "text/plain", b"Not found"),
            }
        }
        _ => respond(&mut connection, "405 Method Not Allowed", "text/plain", b"Method not allowed"),
    }
}

fn respond(connection: &mut TcpStream, status: &str, content_type: &str, body: &[u8]) -> std::io::Result<()> {
    let cache = if content_type.starts_with("text/html") || content_type == "application/json" {
        "no-store"
    } else {
        // Bundled files have content hashes in their names.
        "public, max-age=31536000, immutable"
    };
    write!(
        connection,
        "HTTP/1.1 {status}\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nCache-Control: {cache}\r\n\
         Content-Security-Policy: {CSP}\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n",
        body.len()
    )?;
    connection.write_all(body)?;
    connection.flush()?;
    let _ = connection.shutdown(Shutdown::Write);
    Ok(())
}

/// Holds the connection open and forwards events until the browser leaves.
fn events(app: &AppHandle, mut connection: TcpStream, stop: &AtomicBool, spectrum: bool) -> std::io::Result<()> {
    connection.set_nodelay(true)?;
    write!(
        connection,
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-store\r\nConnection: keep-alive\r\n\r\n\
         retry: 2000\n\nevent: clock\ndata: {}\n\n",
        now_ms()
    )?;
    let (sender, receiver) = sync_channel::<Arc<str>>(BACKLOG);
    let stream = app.state::<Stream>();
    stream.viewers.lock().unwrap().push(Viewer { sender, spectrum });
    viewers_changed(app);
    loop {
        match receiver.recv_timeout(Duration::from_secs(15)) {
            Ok(message) => connection.write_all(message.as_bytes())?,
            // Keeps idle connections (and anything between) from timing out.
            Err(RecvTimeoutError::Timeout) => connection.write_all(b": ping\n\n")?,
            // Dropped by `publish` or because the server stopped.
            Err(RecvTimeoutError::Disconnected) => break,
        }
        if stop.load(Ordering::SeqCst) {
            break;
        }
    }
    Ok(())
}

fn now_ms() -> f64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs_f64() * 1000.0)
        .unwrap_or(0.0)
}

/// This computer's address on the local network. Connecting a UDP socket
/// sends nothing; it only picks the interface that routes outwards.
fn lan_ip() -> Option<IpAddr> {
    let socket = UdpSocket::bind((Ipv4Addr::UNSPECIFIED, 0)).ok()?;
    socket.connect((Ipv4Addr::new(192, 0, 2, 1), 9)).ok()?;
    let ip = socket.local_addr().ok()?.ip();
    (!ip.is_loopback() && !ip.is_unspecified()).then_some(ip)
}

fn qr_svg(url: &str) -> Option<String> {
    use qrcode::render::svg;
    let code = qrcode::QrCode::new(url.as_bytes()).ok()?;
    Some(
        code.render::<svg::Color>()
            .min_dimensions(168, 168)
            .dark_color(svg::Color("#000000"))
            .light_color(svg::Color("#ffffff"))
            .quiet_zone(true)
            .build(),
    )
}
