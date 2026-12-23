// Optional local JInterface transport. Only the scheduler touches Erlang terms.
use std::collections::BTreeSet;
use std::io::{self, Read, Write};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::mpsc::{self, Receiver};
use std::time::Duration;

const LIMIT: usize = 32 * 1024 * 1024;
pub struct Dist {
    child: Child,
    input: ChildStdin,
    events: Receiver<(u8, u32, Vec<u8>)>,
    pong: Receiver<bool>,
    pub peers: BTreeSet<String>,
}

fn field(out: &mut Vec<u8>, bytes: &[u8]) {
    out.extend_from_slice(&(bytes.len() as u32).to_be_bytes());
    out.extend_from_slice(bytes);
}

fn local(name: &str) -> bool {
    matches!(name.split_once('@'), Some((s,"127.0.0.1"|"localhost")) if !s.is_empty())
}

impl Dist {
    pub fn start(name: &str, cookie: &str, cp: std::ffi::OsString) -> io::Result<Self> {
        if !local(name) || cookie == "nocookie" || cookie.is_empty() {
            return Err(io::Error::other(
                "JInterface requires a local node and -setcookie",
            ));
        }
        let mut child = Command::new("java")
            .arg("-cp")
            .arg(cp)
            .args(["com.ericsson.otp.erlang.KylixNode", name])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()?;
        let mut output = child.stdout.take().unwrap();
        let input = child.stdin.take().unwrap();
        let (tx, events) = mpsc::sync_channel(1024);
        let (ack, pong) = mpsc::channel();
        std::thread::spawn(move || {
            let mut header = [0; 9];
            while output.read_exact(&mut header).is_ok() {
                let id = u32::from_be_bytes(header[1..5].try_into().unwrap());
                let len = u32::from_be_bytes(header[5..9].try_into().unwrap()) as usize;
                if len > LIMIT {
                    break;
                }
                let mut data = vec![0; len];
                if output.read_exact(&mut data).is_err() {
                    break;
                }
                match header[0] {
                    b'R' | b'P' => {
                        if ack.send(header[0] == b'R' || id == 1).is_err() {
                            break;
                        }
                    }
                    tag => {
                        if tx.send((tag, id, data)).is_err() {
                            break;
                        }
                    }
                }
            }
        });
        let mut dist = Self {
            child,
            input,
            events,
            pong,
            peers: BTreeSet::new(),
        };
        let mut init = Vec::new();
        field(&mut init, cookie.as_bytes());
        dist.input.write_all(&init)?;
        dist.pong
            .recv_timeout(Duration::from_secs(5))
            .map_err(io::Error::other)?;
        Ok(dist)
    }

    pub fn ping(&mut self, peer: &str) -> bool {
        if !local(peer) {
            return false;
        }
        let mut packet = vec![b'P'];
        field(&mut packet, peer.as_bytes());
        if self.input.write_all(&packet).is_err() {
            return false;
        }
        match self.pong.recv_timeout(Duration::from_secs(2)) {
            Ok(result) => result,
            Err(_) => {
                let _ = self.child.kill();
                false
            }
        }
    }

    pub fn send(&mut self, peer: &str, name: &str, etf: &[u8]) -> io::Result<()> {
        if !local(peer) || etf.len() > LIMIT {
            return Err(io::Error::other("invalid peer or payload"));
        }
        let mut packet = vec![b'S'];
        field(&mut packet, peer.as_bytes());
        field(&mut packet, name.as_bytes());
        field(&mut packet, etf);
        self.input.write_all(&packet)
    }

    pub fn close_pid(&mut self, pid: u64) {
        let mut packet = [b'C'; 5];
        packet[1..].copy_from_slice(&(pid as u32).to_be_bytes());
        let _ = self.input.write_all(&packet);
    }

    pub fn poll(&mut self) -> Option<(u64, Vec<u8>)> {
        while let Ok((tag, id, data)) = self.events.try_recv() {
            if tag == b'M' {
                return Some((id as u64, data));
            }
            if let Ok(peer) = String::from_utf8(data) {
                if tag == b'U' {
                    self.peers.insert(peer);
                } else if tag == b'D' {
                    self.peers.remove(&peer);
                }
            }
        }
        None
    }
}

impl Drop for Dist {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}
