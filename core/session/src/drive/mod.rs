//! Session-scoped, low-priority folder RPCs. No filesystem paths cross the
//! connection except relative names beneath host-selected aliases.
mod storage;
use crate::Trust;
use anyhow::{Result, ensure};
use quinn::{Connection, RecvStream, SendStream};
use serde::{Deserialize, Serialize};
use sra_security::{DeviceId, Direction};
use std::{
    collections::BTreeMap,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use storage::Grant;
use tokio::{sync::watch, task::JoinSet};

pub const BLOCK: usize = 128 * 1024;
const MAX_LIST: usize = 4 * 1024 * 1024;
pub fn nonce() -> String {
    hex::encode(rand::random::<[u8; 16]>())
}

#[derive(Serialize, Deserialize, Debug)]
pub enum Op {
    Info(bool),
    Read {
        offset: u64,
        length: usize,
        version: String,
    },
    Write {
        id: String,
        offset: u64,
        finish: bool,
    },
    Abort(String),
    Mkdir,
    Remove,
    Move {
        to: Vec<String>,
        overwrite: bool,
    },
}
#[derive(Serialize, Deserialize, Debug)]
pub struct Request {
    pub grant: String,
    pub path: Vec<String>,
    pub op: Op,
}
#[derive(Serialize, Deserialize, Debug)]
pub struct Entry {
    pub name: String,
    pub dir: bool,
    pub size: u64,
    pub modified: i64,
    pub version: String,
    pub writable: bool,
}
#[derive(Clone, Default)]
pub struct Activity(Arc<Mutex<Load>>, Arc<tokio::sync::Mutex<()>>);
#[derive(Default)]
struct Load {
    input: Option<Instant>,
    video: Option<Instant>,
    pause: Option<Instant>,
    last_frames: u64,
    previous: Option<(Instant, u64)>,
    recovery: Option<Instant>,
}
impl Activity {
    pub fn input(&self) {
        self.0.lock().unwrap().input = Some(Instant::now())
    }
    pub fn video(&self, wait: Duration, frames: u64) {
        let mut l = self.0.lock().unwrap();
        if frames > l.last_frames || wait > Duration::ZERO {
            l.video = Some(Instant::now());
        }
        l.last_frames = frames;
        if wait >= Duration::from_millis(16) {
            l.pause = Some(Instant::now());
        }
    }
    fn budget(&self, path: quinn::PathStats) -> (u64, bool) {
        let mut l = self.0.lock().unwrap();
        let recent =
            |t: Option<Instant>, ms| t.is_some_and(|t| t.elapsed() < Duration::from_millis(ms));
        if !recent(l.previous.map(|p| p.0), 300) {
            if l.previous.is_some_and(|(_, lost)| path.lost_packets > lost) {
                l.pause = Some(Instant::now());
            }
            l.previous = Some((Instant::now(), path.lost_packets));
        }
        let delay = path.rtt.saturating_sub(path.min_rtt).as_millis();
        let congested = recent(l.pause, 500) || delay >= 20;
        if congested {
            l.recovery = Some(Instant::now());
        }
        let capacity = path.cwnd.saturating_mul(1000) / path.rtt.as_millis().max(1) as u64;
        let mut bytes = (capacity / 2).clamp(128 * 1024, 16 * 1024 * 1024);
        if recent(l.video, 800) {
            bytes = bytes.min(640 * 1024);
        }
        if delay >= 10 {
            bytes /= 2;
        }
        if recent(l.recovery, 2000) {
            bytes = bytes.min(256 * 1024);
        }
        if recent(l.input, 500) {
            bytes = bytes.min(128 * 1024);
        }
        (bytes, congested)
    }
    async fn send(&self, conn: &Connection, tx: &mut SendStream, data: &[u8]) -> Result<()> {
        for part in data.chunks(16 * 1024) {
            let _turn = self.1.lock().await;
            let (mut speed, pause) = self.budget(conn.stats().path);
            if pause {
                tokio::time::sleep(Duration::from_millis(200)).await;
                speed = speed.min(64 * 1024);
            }
            tx.write_all(part).await?;
            tokio::time::sleep(Duration::from_secs_f64(part.len() as f64 / speed as f64)).await;
        }
        Ok(())
    }
}

pub async fn call(
    conn: &Connection,
    activity: &Activity,
    request: &Request,
    data: &[u8],
) -> Result<(u16, Vec<u8>)> {
    let header = serde_json::to_vec(request)?;
    ensure!(header.len() <= 16384 && data.len() <= BLOCK);
    let (mut tx, mut rx) = conn.open_bi().await?;
    tx.set_priority(if data.is_empty() { -5 } else { -20 })?;
    tx.write_all(&(header.len() as u32).to_be_bytes()).await?;
    tx.write_all(&header).await?;
    activity.send(conn, &mut tx, data).await?;
    tx.finish()?;
    let mut status = [0; 2];
    rx.read_exact(&mut status).await?;
    let body = rx
        .read_to_end(if matches!(request.op, Op::Info(_)) {
            MAX_LIST
        } else {
            BLOCK
        })
        .await?;
    Ok((u16::from_be_bytes(status), body))
}

pub struct Shares {
    grants: Mutex<BTreeMap<DeviceId, Arc<Grant>>>,
    updates: watch::Sender<u64>,
    pub(crate) activity: Activity,
}
impl Default for Shares {
    fn default() -> Self {
        Self {
            grants: Mutex::default(),
            updates: watch::channel(0).0,
            activity: Activity::default(),
        }
    }
}
impl Drop for Shares {
    fn drop(&mut self) {
        for g in self.grants.lock().unwrap().values() {
            g.revoke();
        }
    }
}
impl Shares {
    pub fn revoke(&self, peer: &DeviceId) {
        if let Some(g) = self.grants.lock().unwrap().remove(peer) {
            g.revoke();
            self.updates.send_modify(|v| *v = v.wrapping_add(1));
        }
    }
    pub fn replace(&self, peer: DeviceId, json: &str) -> Result<()> {
        self.revoke(&peer);
        if let Some(g) = Grant::open(json)? {
            self.grants.lock().unwrap().insert(peer, Arc::new(g));
            self.updates.send_modify(|v| *v = v.wrapping_add(1));
        }
        Ok(())
    }
    pub(crate) async fn serve(&self, c: &Connection, peer: DeviceId, trust: Trust, enabled: bool) {
        if enabled {
            // Additional streams are only available after SRA admission and negotiation.
            c.set_max_concurrent_bi_streams(9u32.into());
            let _ = self.session(c, peer, trust).await;
        }
        std::future::pending::<()>().await
    }
    async fn session(&self, c: &Connection, peer: DeviceId, trust: Trust) -> Result<()> {
        let mut updates = self.updates.subscribe();
        let mut control = c.open_uni().await?;
        control.set_priority(15)?;
        let mut tasks = JoinSet::new();
        let mut cleanup = tokio::time::interval(Duration::from_secs(15));
        loop {
            updates.borrow_and_update();
            ensure!(trust.knows_for(&peer, Direction::Inbound));
            let grant = self.grants.lock().unwrap().get(&peer).cloned();
            let tag = grant.as_ref().map_or([0; 16], |g| g.tag);
            control.write_all(&tag).await?;
            loop {
                tokio::select! {
                    _=updates.changed()=>break,
                    _=cleanup.tick()=>if let Some(g)=&grant {g.cleanup();},
                    _=tasks.join_next(),if !tasks.is_empty()=>{},
                    streams=c.accept_bi(),if tasks.len()<4=>{
                        let (tx,rx)=streams?;
                        ensure!(trust.knows_for(&peer,Direction::Inbound));
                        if let Some(g)=&grant{
                            let future=serve_one(c.clone(),self.activity.clone(),g.clone(),tx,rx);
                            tasks.spawn(tokio::time::timeout(Duration::from_secs(60),future));
                        }
                    }
                }
            }
            if grant.as_ref().is_some_and(|g| !g.active()) {
                tasks.abort_all();
            }
        }
    }
}
async fn serve_one(
    c: Connection,
    activity: Activity,
    g: Arc<Grant>,
    mut tx: SendStream,
    mut rx: RecvStream,
) -> Result<()> {
    let mut word = [0; 4];
    rx.read_exact(&mut word).await?;
    let n = u32::from_be_bytes(word) as usize;
    ensure!((1..=16384).contains(&n));
    let mut header = vec![0; n];
    rx.read_exact(&mut header).await?;
    let request: Request = serde_json::from_slice(&header)?;
    ensure!(request.grant == hex::encode(g.tag) && g.active());
    let data = rx
        .read_to_end(if matches!(request.op, Op::Write { .. }) {
            BLOCK
        } else {
            0
        })
        .await?;
    let grant = g.clone();
    let (status, bytes) = tokio::task::spawn_blocking(move || grant.handle(request, data)).await?;
    ensure!(g.active() && bytes.len() <= MAX_LIST);
    tx.set_priority(if bytes.len() > 4096 { -20 } else { -5 })?;
    tx.write_all(&status.to_be_bytes()).await?;
    if bytes.len() > 4096 {
        activity.send(&c, &mut tx, &bytes).await?;
    } else {
        tx.write_all(&bytes).await?;
    }
    tx.finish()?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn file_budget_yields_to_video_input_and_network_pressure() {
        let a = Activity::default();
        let mut path = quinn::PathStats::default();
        path.rtt = Duration::from_millis(45);
        path.min_rtt = path.rtt;
        path.cwnd = 300_000;
        let idle = a.budget(path).0;
        a.video(Duration::ZERO, 30);
        let video = a.budget(path).0;
        a.input();
        let input = a.budget(path).0;
        assert!(idle > video && video > input);
        a.video(Duration::from_millis(17), 31);
        assert!(a.budget(path).1);
        path.rtt += Duration::from_millis(21);
        assert!(Activity::default().budget(path).1);
    }
    #[test]
    fn folder_grants_reject_escape_and_discard_uncommitted_files() -> Result<()> {
        use std::{fs, os::unix::fs::symlink};
        let dir = tempfile::tempdir()?;
        let root = dir.path().canonicalize()?;
        let file = root.join("old");
        fs::write(&file, b"original")?;
        symlink("/", root.join("linked"))?;
        let g = Grant::open(
            &serde_json::json!([{"name":"Root","path":root,"writable":true}]).to_string(),
        )?
        .unwrap();
        let call = |path: &str, op, data: &[u8]| {
            g.handle(
                Request {
                    grant: hex::encode(g.tag),
                    path: path.split('/').map(str::to_string).collect(),
                    op,
                },
                data.to_vec(),
            )
        };
        for path in [
            "Root/../escape",
            "Root/.hidden",
            "Root/linked/etc",
            "Root/x\\\\other",
            "Root/a%/..",
            "Other/old",
        ] {
            assert_ne!(call(path, Op::Info(false), &[]).0, 200);
        }
        fs::hard_link(&file, root.join("other"))?;
        assert_eq!(call("Root/other", Op::Info(false), &[]).0, 403);
        fs::remove_file(root.join("other"))?;
        assert_eq!(call("Root", Op::Remove, &[]).0, 403);
        let id = nonce();
        let chunk = |offset, finish| Op::Write {
            id: id.clone(),
            offset,
            finish,
        };
        assert_eq!(call("Root/old", chunk(0, false), b"new").0, 200);
        assert_eq!(call("Root/old", chunk(0, false), b"new").0, 200);
        assert_eq!(call("Root/old", chunk(0, false), b"bad").0, 409);
        assert_eq!(fs::read(&file)?, b"original");
        g.revoke();
        assert_eq!(call("Root/old", chunk(3, true), b"data").0, 403);
        drop(g);
        assert_eq!(fs::read(&file)?, b"original");
        assert_eq!(fs::read_dir(root)?.count(), 2);
        Ok(())
    }
}
