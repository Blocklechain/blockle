//! A minimal WebSocket client, for talking to a kaspad on loopback.
//!
//! WHY THIS EXISTS RATHER THAN A DEPENDENCY.
//!
//! kaspad's wRPC is WebSocket-only. Its three transports are gRPC (protobuf),
//! borsh-over-WebSocket, and JSON-over-WebSocket; the first two need a schema
//! and a codec, the third needs only a socket. This crate hand-rolls its HTTP
//! and its stratum already, and adding tokio plus a TLS stack to send one JSON
//! object down a loopback socket would be the larger change by far.
//!
//! SCOPE, STATED HONESTLY. This is NOT a general WebSocket implementation and
//! must not be pointed at the internet:
//!
//!   * No TLS. `ws://` only.
//!   * The server's `Sec-WebSocket-Accept` is NOT verified. That header proves
//!     the peer understood the handshake; against our own node on 127.0.0.1
//!     there is no man in the middle to detect, and checking it would pull in
//!     SHA-1 for nothing. A remote peer is a different question, which is why
//!     `connect` refuses a non-loopback host.
//!   * Fragmented messages are reassembled, but a message is capped.
//!   * No extensions, no compression.
//!
//! It is blocking, one request-response at a time, which is all the caller
//! needs: a template fetch is a synchronous step in a mining loop.

use std::io::{Read, Write};
use std::net::TcpStream;
use std::time::Duration;

/// Largest message we will reassemble. A Kaspa block template with 56 parent
/// levels is tens of kilobytes; a megabyte is generous and bounds a hostile or
/// confused peer.
const MAX_MESSAGE: usize = 1 << 20;

pub struct WsClient {
    stream: TcpStream,
    /// Masking keys must not be predictable across frames in general. For a
    /// loopback peer it does not matter, but deriving them from a counter and
    /// the connection's own nanos costs nothing and avoids a constant.
    mask_seed: u64,
}

/// base64, standard alphabet with padding. Needed only for the 16-byte
/// handshake key, so it is written out rather than pulled in.
fn b64(data: &[u8]) -> String {
    const A: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::new();
    for chunk in data.chunks(3) {
        let b = [chunk[0], *chunk.get(1).unwrap_or(&0), *chunk.get(2).unwrap_or(&0)];
        let n = ((b[0] as u32) << 16) | ((b[1] as u32) << 8) | b[2] as u32;
        out.push(A[(n >> 18) as usize & 63] as char);
        out.push(A[(n >> 12) as usize & 63] as char);
        out.push(if chunk.len() > 1 { A[(n >> 6) as usize & 63] as char } else { '=' });
        out.push(if chunk.len() > 2 { A[n as usize & 63] as char } else { '=' });
    }
    out
}

fn nanos() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.subsec_nanos() as u64 ^ d.as_secs())
        .unwrap_or(0)
}

impl WsClient {
    /// Connect and perform the upgrade handshake.
    ///
    /// `addr` is `host:port`. Refuses anything but a loopback host, because
    /// every simplification above is justified only on loopback and a config
    /// typo should fail loudly rather than downgrade the trust model silently.
    pub fn connect(addr: &str, timeout: Duration) -> Result<Self, String> {
        let host = addr.rsplit_once(':').map(|(h, _)| h).unwrap_or(addr);
        if !matches!(host, "127.0.0.1" | "localhost" | "::1" | "[::1]") {
            return Err(format!(
                "wsc is loopback-only (no TLS, handshake accept unverified); refusing {host}"
            ));
        }

        let stream = TcpStream::connect(addr).map_err(|e| format!("connect {addr}: {e}"))?;
        stream.set_read_timeout(Some(timeout)).map_err(|e| e.to_string())?;
        stream.set_write_timeout(Some(timeout)).map_err(|e| e.to_string())?;
        stream.set_nodelay(true).ok();

        let mut me = WsClient { stream, mask_seed: nanos() | 1 };

        let mut key = [0u8; 16];
        let n = nanos();
        for (i, b) in key.iter_mut().enumerate() {
            *b = (n >> ((i % 8) * 8)) as u8 ^ (i as u8).wrapping_mul(31);
        }
        let req = format!(
            "GET / HTTP/1.1\r\n\
             Host: {addr}\r\n\
             Upgrade: websocket\r\n\
             Connection: Upgrade\r\n\
             Sec-WebSocket-Key: {}\r\n\
             Sec-WebSocket-Version: 13\r\n\r\n",
            b64(&key)
        );
        me.stream
            .write_all(req.as_bytes())
            .map_err(|e| format!("handshake write: {e}"))?;

        // Read headers up to the blank line. Read byte-at-a-time: the response
        // is tiny, and anything buffered beyond the header belongs to the first
        // frame, which must not be swallowed.
        let mut head = Vec::new();
        let mut byte = [0u8; 1];
        while !head.ends_with(b"\r\n\r\n") {
            let got = me
                .stream
                .read(&mut byte)
                .map_err(|e| format!("handshake read: {e}"))?;
            if got == 0 {
                return Err("peer closed during handshake".into());
            }
            head.push(byte[0]);
            if head.len() > 8192 {
                return Err("handshake response header too large".into());
            }
        }
        let head = String::from_utf8_lossy(&head);
        let status = head.lines().next().unwrap_or("");
        if !status.contains(" 101") {
            return Err(format!("upgrade refused: {status}"));
        }
        Ok(me)
    }

    fn next_mask(&mut self) -> [u8; 4] {
        // xorshift64*, enough to vary the key per frame.
        let mut x = self.mask_seed;
        x ^= x >> 12;
        x ^= x << 25;
        x ^= x >> 27;
        self.mask_seed = x;
        let v = x.wrapping_mul(0x2545_F491_4F6C_DD1D);
        [(v >> 24) as u8, (v >> 16) as u8, (v >> 8) as u8, v as u8]
    }

    /// Send one text message. Client frames are always masked.
    pub fn send_text(&mut self, text: &str) -> Result<(), String> {
        let payload = text.as_bytes();
        let mut frame = Vec::with_capacity(payload.len() + 14);
        frame.push(0x81); // FIN | text
        let n = payload.len();
        if n < 126 {
            frame.push(0x80 | n as u8);
        } else if n <= u16::MAX as usize {
            frame.push(0x80 | 126);
            frame.extend_from_slice(&(n as u16).to_be_bytes());
        } else {
            frame.push(0x80 | 127);
            frame.extend_from_slice(&(n as u64).to_be_bytes());
        }
        let mask = self.next_mask();
        frame.extend_from_slice(&mask);
        frame.extend(payload.iter().enumerate().map(|(i, b)| b ^ mask[i % 4]));
        self.stream.write_all(&frame).map_err(|e| format!("send: {e}"))
    }

    fn read_exact(&mut self, n: usize) -> Result<Vec<u8>, String> {
        let mut buf = vec![0u8; n];
        self.stream
            .read_exact(&mut buf)
            .map_err(|e| format!("read {n}: {e}"))?;
        Ok(buf)
    }

    /// Receive the next text message, answering pings and skipping other
    /// control frames. Returns `Err` on close.
    pub fn recv_text(&mut self) -> Result<String, String> {
        let mut message: Vec<u8> = Vec::new();
        loop {
            let h = self.read_exact(2)?;
            let fin = h[0] & 0x80 != 0;
            let opcode = h[0] & 0x0f;
            // A server frame must not be masked. Refusing rather than
            // unmasking keeps a confused peer from being silently tolerated.
            if h[1] & 0x80 != 0 {
                return Err("server sent a masked frame".into());
            }
            let len = match h[1] & 0x7f {
                126 => {
                    let b = self.read_exact(2)?;
                    u16::from_be_bytes([b[0], b[1]]) as usize
                }
                127 => {
                    let b = self.read_exact(8)?;
                    u64::from_be_bytes(b.try_into().unwrap()) as usize
                }
                n => n as usize,
            };
            if len > MAX_MESSAGE || message.len().saturating_add(len) > MAX_MESSAGE {
                return Err(format!("message exceeds {MAX_MESSAGE} bytes"));
            }
            let payload = self.read_exact(len)?;

            match opcode {
                0x0 | 0x1 | 0x2 => {
                    message.extend_from_slice(&payload);
                    if fin {
                        return String::from_utf8(message)
                            .map_err(|_| "message is not valid UTF-8".to_string());
                    }
                }
                0x8 => return Err("peer closed the connection".into()),
                0x9 => {
                    // Pong with the same payload, masked as any client frame.
                    let mut frame = vec![0x8au8, 0x80 | payload.len() as u8];
                    let mask = self.next_mask();
                    frame.extend_from_slice(&mask);
                    frame.extend(payload.iter().enumerate().map(|(i, b)| b ^ mask[i % 4]));
                    self.stream.write_all(&frame).map_err(|e| format!("pong: {e}"))?;
                }
                0xa => {}
                other => return Err(format!("unexpected opcode {other}")),
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn base64_matches_the_rfc_vectors() {
        // RFC 4648 section 10, plus the 16-byte length the handshake uses.
        assert_eq!(b64(b""), "");
        assert_eq!(b64(b"f"), "Zg==");
        assert_eq!(b64(b"fo"), "Zm8=");
        assert_eq!(b64(b"foo"), "Zm9v");
        assert_eq!(b64(b"foob"), "Zm9vYg==");
        assert_eq!(b64(b"fooba"), "Zm9vYmE=");
        assert_eq!(b64(b"foobar"), "Zm9vYmFy");
        assert_eq!(b64(&[0u8; 16]), "AAAAAAAAAAAAAAAAAAAAAA==");
        // 16 bytes -> 24 base64 characters, which is what the header requires.
        assert_eq!(b64(&[0xffu8; 16]).len(), 24);
    }

    /// The loopback guard is a trust-model boundary, not a convenience.
    #[test]
    fn a_non_loopback_host_is_refused_before_any_socket_is_opened() {
        // `WsClient` is not Debug (it holds a socket), so match rather than
        // expect_err.
        for addr in ["example.com:18110", "10.0.0.5:18110", "0.0.0.0:18110"] {
            match WsClient::connect(addr, Duration::from_millis(1)) {
                Err(e) => assert!(
                    e.contains("loopback-only"),
                    "expected the loopback refusal for {addr}, got: {e}"
                ),
                Ok(_) => panic!("{addr} must be refused before any socket is opened"),
            }
        }
    }

    #[test]
    fn loopback_spellings_are_accepted_by_the_guard() {
        // These get past the guard and fail at connect instead, on a port
        // nothing listens on. The distinction is the point: a different error
        // means the guard let it through.
        for addr in ["127.0.0.1:1", "localhost:1", "[::1]:1"] {
            match WsClient::connect(addr, Duration::from_millis(50)) {
                Err(e) => assert!(
                    !e.contains("loopback-only"),
                    "{addr} must pass the guard, got: {e}"
                ),
                Ok(_) => panic!("nothing should be listening on {addr}"),
            }
        }
    }
}
