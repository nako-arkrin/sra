//! 48 kHz stereo, 5 ms per packet. Each app owns an independent codec,
//! sequence space and 4+2 erasure group. No retransmission on the audio path.
use opus::{Application, Bitrate, Channels, Decoder, Encoder};
use sra_protocol::{AUDIO_PCM_BYTES, AppInstanceId, AudioBlock, Body, Envelope};
use std::{
    collections::{BTreeMap, BTreeSet},
    time::{Duration, Instant},
};

#[cfg(target_os = "macos")]
pub(crate) fn now_us() -> u64 {
    // Same host clock as ScreenCaptureKit and DispatchTime.
    let mut ts = libc::timespec {
        tv_sec: 0,
        tv_nsec: 0,
    };
    unsafe {
        libc::clock_gettime(libc::CLOCK_UPTIME_RAW, &mut ts);
    }
    ts.tv_sec as u64 * 1_000_000 + ts.tv_nsec as u64 / 1000
}
#[cfg(not(target_os = "macos"))]
pub(crate) fn now_us() -> u64 {
    use std::sync::OnceLock;
    static ORIGIN: OnceLock<Instant> = OnceLock::new();
    ORIGIN.get_or_init(Instant::now).elapsed().as_micros() as u64 + 1
}
const STEP: u64 = 5_000;
const SIZE: usize = 100;
type Packet = [u8; SIZE];

// Two parity equations over GF(256): sum(d[i]) and sum(2^i * d[i]).
fn mul(mut a: u8, mut b: u8) -> u8 {
    let mut v = 0;
    while b != 0 {
        if b & 1 != 0 {
            v ^= a;
        }
        a = (a << 1) ^ if a & 128 != 0 { 0x1d } else { 0 };
        b >>= 1;
    }
    v
}
fn inverse(a: u8) -> u8 {
    (1..=255)
        .find(|&x| mul(x, a) == 1)
        .expect("nonzero parity coefficient")
}
pub(super) fn add(out: &mut [u8], packet: &[u8], k: u8) {
    if k == 1 {
        for (dst, src) in out.iter_mut().zip(packet) {
            *dst ^= *src;
        }
        return;
    }
    static COEFFICIENTS: std::sync::OnceLock<[[u8; 256]; 8]> = std::sync::OnceLock::new();
    if k.is_power_of_two() {
        let table = COEFFICIENTS
            .get_or_init(|| std::array::from_fn(|i| std::array::from_fn(|b| mul(b as u8, 1 << i))));
        let row = &table[k.trailing_zeros() as usize];
        for (dst, src) in out.iter_mut().zip(packet) {
            *dst ^= row[*src as usize];
        }
        return;
    }
    for (dst, src) in out.iter_mut().zip(packet) {
        *dst ^= mul(*src, k);
    }
}
fn recover(parts: &mut [Option<Packet>; 6]) -> u64 {
    repair(parts, 4)
}

// Up to eight source shards followed by one or two parity shards.
pub(super) fn repair<const N: usize>(parts: &mut [Option<[u8; N]>], n: usize) -> u64 {
    let mut p = parts[n].unwrap_or([0; N]);
    let mut q = parts.get(n + 1).copied().flatten().unwrap_or([0; N]);
    let missing: Vec<_> = (0..n).filter(|&i| parts[i].is_none()).collect();
    if missing.is_empty() || missing.len() > parts[n..].iter().flatten().count() {
        return 0;
    }
    for (i, part) in parts[..n].iter().enumerate() {
        if let Some(d) = part {
            add(&mut p, d, 1);
            if missing.len() == 2 || parts[n].is_none() {
                add(&mut q, d, 1 << i);
            }
        }
    }
    let i = missing[0];
    let mut x = [0; N];
    if missing.len() == 2 {
        let j = missing[1];
        add(&mut q, &p, 1 << j);
        add(&mut x, &q, inverse((1 << i) ^ (1 << j)));
        add(&mut p, &x, 1);
        parts[j] = Some(p);
    } else if parts[n].is_some() {
        x = p;
    } else {
        add(&mut x, &q, inverse(1 << i));
    }
    parts[i] = Some(x);
    missing.len() as u64
}

#[derive(Default)]
pub(crate) struct Sender(BTreeMap<u64, Source>);
struct Source {
    codec: Encoder,
    seq: u64,
    pts: u64,
    parity: [Packet; 2],
}
impl Source {
    fn new() -> opus::Result<Self> {
        let mut codec = Encoder::new(48000, Channels::Stereo, Application::Audio)?;
        codec.set_bitrate(Bitrate::Bits(160000))?;
        codec.set_vbr(false)?;
        codec.set_complexity(5)?;
        Ok(Self {
            codec,
            seq: 0,
            pts: 0,
            parity: [[0; SIZE]; 2],
        })
    }
    fn encode(&mut self, id: u64, pcm: &[u8], time: u64, mut send: impl FnMut(AudioBlock)) {
        if pcm.len() != AUDIO_PCM_BYTES {
            return;
        }
        let mut samples = [0i16; 480];
        for (x, b) in samples.iter_mut().zip(pcm.chunks_exact(2)) {
            *x = i16::from_le_bytes([b[0], b[1]]);
        }
        let mut packet = [0; SIZE];
        if !matches!(self.codec.encode(&samples, &mut packet), Ok(SIZE)) {
            return;
        }
        let index = (self.seq % 4) as usize;
        if index == 0 {
            self.parity = [[0; SIZE]; 2];
            if self.pts == 0 || self.pts.abs_diff(time) > 30_000 {
                self.pts = time.max(1);
            } else {
                self.pts = self
                    .pts
                    .saturating_add_signed(((time as i64 - self.pts as i64) / 64).clamp(-50, 50));
            }
        }
        self.seq += 1;
        let mut emit = |parity, bytes: Packet, offset| {
            send(AudioBlock {
                sequence: self.seq - offset,
                instance: Some(AppInstanceId { value: id }),
                media_us: self.pts - offset * STEP,
                parity,
                opus: bytes.to_vec(),
            })
        };
        emit(0, packet, 0);
        add(&mut self.parity[0], &packet, 1);
        add(&mut self.parity[1], &packet, 1 << index);
        if index == 3 {
            emit(1, self.parity[0], 3);
            emit(2, self.parity[1], 3);
        }
        self.pts += STEP;
    }
}
impl Sender {
    // Finish the current group without retaining pre-pause audio or reusing
    // sequence numbers when local sharing is switched back on.
    pub(crate) fn pause(&mut self) {
        for source in self.0.values_mut() {
            source.seq = source.seq.next_multiple_of(4);
            source.pts = 0;
            source.parity = [[0; SIZE]; 2];
            let _ = source.codec.reset_state();
        }
    }
    pub(crate) fn send(
        &mut self,
        c: &quinn::Connection,
        allowed: &BTreeSet<u64>,
        blocks: Vec<sra_platform_api::CapturedAudio>,
    ) {
        self.0.retain(|id, _| allowed.contains(id));
        for b in blocks.into_iter().take(24) {
            let id = b.instance;
            if !allowed.contains(&id) {
                continue;
            }
            if let std::collections::btree_map::Entry::Vacant(e) = self.0.entry(id) {
                let Ok(source) = Source::new() else { continue };
                e.insert(source);
            }
            let source = self.0.get_mut(&id).unwrap();
            source.encode(id, &b.pcm, b.media_us, |block| {
                if let Ok(frame) = sra_protocol::encode(&Envelope {
                    sequence: 0,
                    body: Some(Body::AudioBlock(block)),
                }) {
                    let _ = c.send_datagram(frame[4..].to_vec().into());
                }
            });
        }
    }
}

struct Group {
    packets: [Option<Packet>; 6],
    first: Instant,
    pts: u64,
}
struct Track {
    codec: Decoder,
    next: u64,
    pts: u64,
    pending: BTreeMap<u64, Group>,
    last: Instant,
}
#[derive(Default, serde::Serialize)]
pub struct Stats {
    pub received: u64,
    pub recovered: u64,
    pub concealed: u64,
    pub late: u64,
    pub resets: u64,
}
#[derive(Default)]
pub struct Receiver {
    tracks: BTreeMap<u64, Track>,
    pub stats: Stats,
}
impl Receiver {
    pub fn remove(&mut self, id: u64) {
        self.tracks.remove(&id);
    }
    pub fn deadline(&self) -> Option<Instant> {
        self.tracks
            .values()
            .filter_map(|t| {
                t.pending
                    .first_key_value()
                    .map(|(_, g)| g.first + Duration::from_millis(28))
            })
            .min()
    }
    pub fn pending(&self) -> bool {
        self.tracks.values().any(|t| !t.pending.is_empty())
    }
    pub fn push(&mut self, block: AudioBlock, now: Instant) {
        let Some(instance) = block.instance else {
            return;
        };
        let id = instance.value;
        if block.sequence == 0
            || block.sequence > u64::MAX - 16
            || block.media_us == 0
            || block.media_us >= u64::MAX / 1000
            || block.parity > 2
        {
            return;
        }
        let Ok(packet) = Packet::try_from(block.opus) else {
            return;
        };
        let base = block.sequence - (block.sequence - 1) % 4;
        let delta = block.sequence - base;
        let index = if block.parity == 0 {
            delta as usize
        } else {
            3 + block.parity as usize
        };
        let pts = block.media_us.saturating_sub(delta * STEP).max(1);
        if !self.tracks.contains_key(&id) && self.tracks.len() >= 8 {
            return;
        }
        if let Some(track) = self.tracks.get(&id) {
            if base < track.next && pts < track.pts {
                if block.parity == 0 {
                    self.stats.late += 1;
                }
                return;
            }
            // A long pause or a discontinuity cannot trigger unbounded PLC.
            if base < track.next
                || base.saturating_sub(track.next) >= 24
                || now.duration_since(track.last) > Duration::from_millis(200)
            {
                self.tracks.remove(&id);
                self.stats.resets += 1;
            }
        }
        let t = match self.tracks.entry(id) {
            std::collections::btree_map::Entry::Occupied(e) => e.into_mut(),
            std::collections::btree_map::Entry::Vacant(e) => {
                let Ok(codec) = Decoder::new(48000, Channels::Stereo) else {
                    return;
                };
                e.insert(Track {
                    codec,
                    next: base,
                    pts,
                    pending: BTreeMap::new(),
                    last: now,
                })
            }
        };
        t.last = now;
        let group = t.pending.entry(base).or_insert(Group {
            packets: [None; 6],
            first: now,
            pts,
        });
        if group.packets[index].is_none() && group.pts == pts {
            group.packets[index] = Some(packet);
            if index < 4 {
                self.stats.received += 1;
            }
        }
    }
    pub fn drain(&mut self, now: Instant, mut deliver: impl FnMut(u64, u64, &[u8])) {
        for (&id, t) in &mut self.tracks {
            while let Some((&base, g)) = t.pending.first_key_value() {
                let ready = base == t.next && g.packets.iter().flatten().count() >= 4;
                if !ready && now.duration_since(g.first) < Duration::from_millis(28) {
                    break;
                }
                let mut parts = if base == t.next {
                    t.pts = g.pts;
                    t.pending.remove(&base).unwrap().packets
                } else {
                    [None; 6]
                };
                self.stats.recovered += recover(&mut parts);
                for packet in &parts[..4] {
                    let mut samples = [0i16; 480];
                    let decoded = packet
                        .as_ref()
                        .is_some_and(|b| matches!(t.codec.decode(b, &mut samples, false), Ok(240)));
                    if !decoded {
                        self.stats.concealed += 1;
                        if !matches!(t.codec.decode(&[], &mut samples, false), Ok(240)) {
                            samples.fill(0);
                        }
                    }
                    let mut pcm = [0; AUDIO_PCM_BYTES];
                    for (b, x) in pcm.chunks_exact_mut(2).zip(samples) {
                        b.copy_from_slice(&x.to_le_bytes());
                    }
                    deliver(id, t.pts, &pcm);
                    t.pts += STEP;
                }
                t.next = t.next.saturating_add(4);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn packets() -> Vec<AudioBlock> {
        let mut source = Source::new().unwrap();
        let mut packets = Vec::new();
        for i in 0..8 {
            let pcm: Vec<_> = (0..480)
                .flat_map(|v| ((((v + i * 7) as f32 * 0.07).sin() * 15000.0) as i16).to_le_bytes())
                .collect();
            source.encode(1, &pcm, 100000 + i * STEP, |b| packets.push(b));
        }
        assert_eq!(packets.len(), 12);
        packets
    }
    #[test]
    fn every_pair_of_erasures_reconstructs_the_exact_opus_packets() {
        let blocks = packets();
        for i in 0..6 {
            for j in i + 1..6 {
                let mut parts = std::array::from_fn(|k| {
                    if k == i || k == j {
                        None
                    } else {
                        Some(blocks[k].opus.clone().try_into().unwrap())
                    }
                });
                recover(&mut parts);
                for k in 0..4 {
                    assert_eq!(parts[k].unwrap().as_slice(), blocks[k].opus);
                }
            }
        }
    }
    #[test]
    fn reorder_repair_loss_concealment_and_restart() {
        let blocks = packets();
        let now = Instant::now();
        let mut receiver = Receiver::default();
        for i in [3, 0, 4, 5, 6, 10, 11] {
            receiver.push(blocks[i].clone(), now);
        }
        let mut pts = Vec::new();
        let mut collect = |_: u64, t, pcm: &[u8]| {
            assert_eq!(pcm.len(), 960);
            assert!(pcm.iter().any(|x| *x != 0));
            pts.push(t);
        };
        receiver.drain(now, &mut collect);
        assert_eq!(receiver.stats.recovered, 2);
        assert!(receiver.pending());
        receiver.drain(now + Duration::from_millis(30), &mut collect);
        assert_eq!(receiver.stats.concealed, 3);
        assert_eq!(pts, (0..8).map(|i| 100000 + i * STEP).collect::<Vec<_>>());
        receiver.push(blocks[1].clone(), now);
        assert_eq!(receiver.stats.late, 1);
        let mut after = blocks[0].clone();
        after.sequence = 10001;
        receiver.push(after, now);
        assert_eq!(receiver.stats.resets, 1);
        receiver.remove(1);
        assert!(!receiver.pending());
    }
}
