// Receive terminal output only. Control, input and lifecycle stay on the Rex CLI.
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use std::{
    io::{self, BufRead, Read, Write},
    os::unix::{fs::{FileTypeExt, MetadataExt}, net::UnixStream},
    time::Duration,
    net::{TcpStream, ToSocketAddrs},
};
use tungstenite::{Message, WebSocket, client::IntoClientRequest, http::header::SEC_WEBSOCKET_PROTOCOL};

const PROTOCOL: &str = "rex.data.terminal.v1";
const DEADLINE: Duration = Duration::from_secs(4);
type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;

trait Transport: Read + Write {
    fn live(&self) -> io::Result<()>;
}
impl Transport for UnixStream {
    fn live(&self) -> io::Result<()> { self.set_read_timeout(None) }
}
impl Transport for TcpStream {
    fn live(&self) -> io::Result<()> { self.set_read_timeout(None) }
}
impl Transport for native_tls::TlsStream<TcpStream> {
    fn live(&self) -> io::Result<()> { self.get_ref().live() }
}

struct Channel {
    socket: WebSocket<Box<dyn Transport>>,
    token: [u8; 16],
    nonce: u64,
}

fn open(path: &str, hello: Vec<u8>) -> Result<Channel> {
    let (socket, uri): (Box<dyn Transport>, String) = if path.starts_with('/') {
        let meta = std::fs::symlink_metadata(path)?;
        if !meta.file_type().is_socket() || meta.uid() != unsafe { libc::getuid() } {
            return Err("Expected a local Rex socket owned by this user".into());
        }
        let socket = UnixStream::connect(path)?;
        socket.set_read_timeout(Some(DEADLINE))?;
        socket.set_write_timeout(Some(DEADLINE))?;
        (Box::new(socket), "ws://localhost/api/data".into())
    } else {
        // Only dial Tailscale addresses. Never redirect a single-use data ticket.
        let endpoint: tungstenite::http::Uri = path.parse()?;
        let host = endpoint.host().ok_or("Missing Rex host")?;
        let secure = match endpoint.scheme_str() {
            Some("https") => true,
            Some("http") => false,
            _ => return Err("Invalid Rex endpoint".into()),
        };
        let port = endpoint.port_u16().unwrap_or(if secure {443} else {80});
        let addr = (host, port).to_socket_addrs()?.find(|a| match a.ip() {
            std::net::IpAddr::V4(ip) => ip.octets()[0] == 100 && (64..128).contains(&ip.octets()[1]),
            _ => false,
        }).ok_or("Expected a Tailscale address")?;
        let tcp = TcpStream::connect_timeout(&addr, DEADLINE)?;
        tcp.set_read_timeout(Some(DEADLINE))?;
        tcp.set_write_timeout(Some(DEADLINE))?;
        tcp.set_nodelay(true)?;
        let stream: Box<dyn Transport> = if secure {
            Box::new(native_tls::TlsConnector::new()?.connect(host, tcp)?)
        } else { Box::new(tcp) };
        (stream, format!("{}/api/data", path.replacen("http", "ws", 1)))
    };
    let mut request = uri.into_client_request()?;
    request.headers_mut().insert(SEC_WEBSOCKET_PROTOCOL, PROTOCOL.parse()?);
    let (mut ws, response) = tungstenite::client(request, socket)
        .map_err(|_| "Rex WebSocket upgrade failed")?;
    if response.headers().get(SEC_WEBSOCKET_PROTOCOL).and_then(|v| v.to_str().ok()) != Some(PROTOCOL) {
        return Err("Unexpected Rex subprotocol".into());
    }
    ws.send(Message::Binary(hello.into()))?;
    let Message::Binary(reply) = ws.read()? else { return Err("Expected Rex WELCOME".into()) };
    if reply.len() != 32 || reply[0] != 0x81 {
        return Err("Rex rejected the stream or changed its handshake".into());
    }
    Ok(Channel { socket: ws, token: reply[1..17].try_into()?,
        nonce: u64::from_le_bytes(reply[24..32].try_into()?) })
}

// The first nonce-scoped resize APC follows GHOSTSNP. Skip that binary image:
// Portal replays its own command transcript. Strip subsequent Rex-only APCs,
// retaining partial delimiters across frames. Never treat an arbitrary ST as EOF.
struct Decoder {
    prefix: Vec<u8>,
    marker_id: String,
    pending: Vec<u8>,
    ready: bool,
    received: u64,
}

impl Decoder {
    fn new(nonce: u64, marker_id: String) -> Self {
        Self { marker_id, prefix: format!("\x1b_rex1;{nonce};").into_bytes(),
               pending: Vec::new(), ready: false, received: 0 }
    }

    fn feed(&mut self, bytes: &[u8], out: &mut impl Write) -> Result<()> {
        let before = self.received;
        self.received += bytes.len() as u64;
        if !self.ready {
            if self.received > 128 * 1024 * 1024 { return Err("Snapshot too large".into()); }
            if before < 8 {
                let n = bytes.len().min(8 - before as usize);
                if bytes[..n] != b"GHOSTSNP"[before as usize..][..n] {
                    return Err("Unknown terminal snapshot".into());
                }
            }
        }
        self.pending.extend_from_slice(bytes);
        let mut rest = self.pending.as_slice();
        loop {
            let Some(start) = rest.windows(self.prefix.len()).position(|w| w == self.prefix) else {
                let keep = (1..self.prefix.len().min(rest.len()+1)).rev()
                    .find(|&n| rest.ends_with(&self.prefix[..n])).unwrap_or(0);
                if self.ready { out.write_all(&rest[..rest.len()-keep])?; }
                rest = &rest[rest.len()-keep..];
                break;
            };
            if self.ready { out.write_all(&rest[..start])?; }
            rest = &rest[start..];
            let payload = &rest[self.prefix.len()..];
            let Some(end) = payload.windows(2).position(|w| w == b"\x1b\\") else {
                if payload.len() > 65536 { return Err("Oversized Rex control".into()); }
                break;
            };
            let control: serde_json::Value = serde_json::from_slice(&payload[..end])?;
            if control["type"] == "resize" {
                let rows = control["rows"].as_u64().ok_or("Missing Rex rows")?;
                let cols = control["cols"].as_u64().ok_or("Missing Rex columns")?;
                if !(1..=4096).contains(&rows) || !(1..=4096).contains(&cols) || rows * cols > 1_000_000 {
                    return Err("Invalid Rex grid".into());
                }
                if !self.ready {
                    self.ready = true;
                    out.write_all(&[1])?;
                }
                // Local journal record only. Keep the resize ordered with the VT
                // bytes that use it, including during byte resume and replay.
                write!(out, "\x1b]133;{};G;{rows};{cols}\x07", self.marker_id)?;
            } else if !self.ready {
                return Err("No initial Rex resize".into());
            }
            rest = &payload[end+2..];
        }
        self.pending.drain(..self.pending.len()-rest.len());
        out.flush()?;
        Ok(())
    }
}

fn run() -> Result<()> {
    let path = std::env::args().nth(1).ok_or("Missing socket path")?;
    // The one-use ticket is passed through a private pipe, never argv or logs.
    let mut ticket = String::new();
    io::stdin().lock().read_line(&mut ticket)?;
    let mut hello = vec![1];
    URL_SAFE_NO_PAD.decode_vec(ticket.trim().trim_end_matches('='), &mut hello)?;
    if hello.len() != 17 { return Err("Invalid Rex ticket".into()); }
    // Don't remain attached if the parent exits while the shell is idle.
    std::thread::spawn(|| {
        let _ = io::stdin().read(&mut [0]);
        std::process::exit(0);
    });
    let mut channel = open(&path, hello)?;
    let marker_id = std::env::args().nth(2).ok_or("Missing session ID")?;
    let mut decoder = Decoder::new(channel.nonce, marker_id);
    let mut out = io::stdout().lock();
    let mut resumed = false;
    loop {
        match channel.socket.read() {
            Ok(Message::Binary(data)) => {
                let was_ready = decoder.ready;
                decoder.feed(&data, &mut out)?;
                if !was_ready && decoder.ready { channel.socket.get_ref().live()?; }
                resumed = false;
            }
            Ok(Message::Ping(_)) => channel.socket.flush()?,
            Ok(Message::Pong(_)) => (),
            Ok(Message::Close(_)) => return Ok(()),
            Err(_) if decoder.ready && !resumed => {
                let mut resume = vec![2];
                resume.extend(channel.token);
                resume.extend(decoder.received.to_le_bytes());
                let replacement = open(&path, resume)?;
                if replacement.nonce != channel.nonce { return Err("Rex channel changed".into()); }
                replacement.socket.get_ref().live()?;
                channel = replacement;
                resumed = true;
            }
            _ => return Err("Rex stream disconnected".into()),
        }
    }
}

fn main() {
    if let Err(error) = run() {
        eprintln!("Rex stream: {error}");
        std::process::exit(1);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fragmented_snapshot_controls_and_live_output() {
        let data = b"GHOSTSNP\x1b\\\x1b_rex1;42;{\"type\":\"resize\",\"rows\":59,\"cols\":189}\x1b\\\x1b]133;C;YWJj\x07hi\x1b_rex1;42;{\"type\":\"resize\",\"rows\":44,\"cols\":137}\x1b\\\x1b]133;D;0\x07";
        for size in 1..=data.len() {
            let mut decoder = Decoder::new(42, "test".into());
            let mut out = vec![];
            for chunk in data.chunks(size) { decoder.feed(chunk, &mut out).unwrap(); }
            assert_eq!(out, b"\x01\x1b]133;test;G;59;189\x07\x1b]133;C;YWJj\x07hi\x1b]133;test;G;44;137\x07\x1b]133;D;0\x07");
            assert_eq!(decoder.received, data.len() as u64);
        }
    }

    #[test]
    fn incompatible_snapshot_never_reports_ready() {
        let mut out = vec![];
        assert!(Decoder::new(1, "test".into()).feed(b"unknown", &mut out).is_err());
        assert!(out.is_empty());
    }
}
