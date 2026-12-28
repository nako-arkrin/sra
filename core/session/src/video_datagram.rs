//! Interleaved erasure groups for independent delivery of compressed video deltas.
//! Each packet repeats the metadata so loss of the first shard is harmless.
use crate::media::{add, repair};
use sra_protocol::{FrameUpdate, StreamId, VideoFrame, WindowId};
use std::{
    collections::BTreeMap,
    time::{Duration, Instant},
};

const MAGIC: [u8; 2] = [0, b'V']; // field zero is invalid in an audio protobuf
const BLOCK: usize = 1024;
const MAX: usize = 512 * BLOCK;
// magic, k,p,window,number,length,width,height,codec,pts,timings,slot
const HEADER: usize = 55;
pub(crate) const SIZE: usize = HEADER + BLOCK;
type Shard = [u8; BLOCK];

#[derive(Default)]
pub(crate) struct AdaptiveFec {
    previous: (u64, u64),
    level: u8,
    healthy: u8,
}
impl AdaptiveFec {
    pub fn sample(&mut self, sent: u64, lost: u64) {
        let count = sent.saturating_sub(self.previous.0);
        let losses = lost.saturating_sub(self.previous.1);
        self.previous = (sent, lost);
        if count < 20 {
            return;
        }
        let percent = losses.saturating_mul(100) / count;
        let target = if percent >= 4 {
            2
        } else if percent >= 1 {
            1
        } else {
            0
        };
        if target >= self.level {
            self.level = target;
            self.healthy = 0
        } else {
            self.healthy += 1;
            if self.healthy >= 4 {
                self.level -= 1;
                self.healthy = 0
            }
        }
    }
    pub fn profile(&self) -> (usize, usize) {
        match self.level {
            0 => (8, 1),
            1 => (8, 2),
            _ => (4, 2),
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
struct Layout {
    k: usize,
    p: usize,
    len: usize,
}
impl Layout {
    fn data(self) -> usize {
        self.len.div_ceil(BLOCK)
    }
    fn groups(self) -> usize {
        self.data().div_ceil(self.k)
    }
    fn total(self) -> usize {
        self.data() + self.groups() * self.p
    }
    fn count(self, g: usize) -> usize {
        1 + (self.data() - 1 - g) / self.groups()
    }
}
struct Packets<'a> {
    header: Vec<u8>,
    layout: Layout,
    data: &'a [u8],
    parity: Vec<Shard>,
}
impl<'a> Packets<'a> {
    fn new(f: &'a FrameUpdate, (k, p): (usize, usize)) -> Option<Self> {
        let v = f.video.as_ref()?;
        let id = f.window?.value;
        if !eligible(f) {
            return None;
        }
        let layout = Layout {
            k,
            p,
            len: v.data.len(),
        };
        let mut header = vec![0, b'V', k as u8, p as u8];
        for n in [id, f.number] {
            header.extend(n.to_be_bytes())
        }
        for n in [layout.len as u32, f.width, f.height] {
            header.extend(n.to_be_bytes())
        }
        header.push(v.codec as u8);
        header.extend(f.media_us.to_be_bytes());
        for t in [f.capture_us, f.encode_us, f.send_queue_us] {
            header.extend(t.unwrap_or(u32::MAX).to_be_bytes())
        }
        debug_assert_eq!(header.len(), HEADER - 2);
        Some(Self {
            header,
            layout,
            data: &v.data,
            parity: vec![[0; BLOCK]; layout.groups() * p],
        })
    }
    // Walk source shards in order, striping adjacent losses across groups.
    fn packet(&mut self, i: usize) -> Vec<u8> {
        let l = self.layout;
        let mut packet = Vec::with_capacity(SIZE);
        packet.extend(&self.header);
        packet.extend((i as u16).to_be_bytes());
        if i < l.data() {
            let src = &self.data[i * BLOCK..((i + 1) * BLOCK).min(l.len)];
            let g = i % l.groups();
            add(&mut self.parity[g], src, 1);
            if l.p == 2 {
                add(&mut self.parity[g + l.groups()], src, 1 << (i / l.groups()));
            }
            packet.extend(src);
        } else {
            packet.extend_from_slice(&self.parity[i - l.data()][..l.len.min(BLOCK)])
        }
        packet
    }
}

pub(crate) struct Sent {
    pub shards: u64,
    pub parity: u64,
    pub paced: Duration,
}
pub(crate) fn eligible(f: &FrameUpdate) -> bool {
    f.video.as_ref().is_some_and(|v| {
        !v.keyframe
            && !v.data.is_empty()
            && v.data.len() <= MAX
            && (v.x, v.y, v.width, v.height) == (0, 0, f.width, f.height)
            && matches!(v.codec, 1 | 2)
    }) && f.window.is_some()
        && f.window.map(|w| w.value) == f.stream.map(|w| w.value)
        && f.number > 1
        && !f.full
        && f.tiles.is_empty()
        && f.copies.is_empty()
}

pub(crate) async fn send(
    conn: &quinn::Connection,
    f: &FrameUpdate,
    profile: (usize, usize),
    span: Duration,
    audio_active: bool,
) -> Option<Sent> {
    let mut packets = Packets::new(f, profile)?;
    let l = packets.layout;
    let start = tokio::time::Instant::now();
    let mut paced = Duration::ZERO;
    // Shorten the FIFO ahead of Opus while sound is actually flowing.
    // Yield between half-batches without introducing another pacing timer.
    let queue_limit = if audio_active { 8 } else { 16 };
    for i in 0..l.total() {
        if audio_active && i % 4 == 2 {
            tokio::task::yield_now().await;
        }
        if i > 0 && i % 4 == 0 {
            let before = tokio::time::Instant::now();
            let at = start + span * i as u32 / l.total() as u32;
            if at > before {
                tokio::time::sleep_until(at).await;
                paced += before.elapsed();
            } else {
                tokio::task::yield_now().await;
            }
        }
        // The writer enforces one deadline across all waits.
        while conn.datagram_send_buffer_space() < 64 * 1024 - queue_limit * SIZE {
            tokio::time::sleep(Duration::from_micros(200)).await;
        }
        conn.send_datagram_wait(packets.packet(i).into())
            .await
            .ok()?;
    }
    Some(Sent {
        shards: l.total() as u64,
        parity: (l.total() - l.data()) as u64,
        paced,
    })
}

#[derive(Default)]
struct Group {
    parts: Vec<Option<Shard>>,
    received: usize,
}
struct Partial {
    header: Vec<u8>,
    groups: Vec<Group>,
    complete: usize,
    frame: Option<FrameUpdate>,
}
impl Partial {
    fn push(&mut self, packet: &[u8], l: Layout, i: usize) -> u64 {
        if self.frame.is_some() || self.header != packet[..HEADER - 2] {
            return 0;
        }
        let (g, row) = if i < l.data() {
            (i % l.groups(), i / l.groups())
        } else {
            let j = i - l.data();
            let g = j % l.groups();
            (g, l.count(g) + j / l.groups())
        };
        let n = l.count(g);
        let group = &mut self.groups[g];
        if group.received == n {
            return 0;
        }
        if group.parts.is_empty() {
            group.parts.resize(n + l.p, None)
        }
        if group.parts[row].is_some() {
            return 0;
        }
        let mut shard = [0; BLOCK];
        shard[..packet.len() - HEADER].copy_from_slice(&packet[HEADER..]);
        group.parts[row] = Some(shard);
        group.received += 1;
        if group.received < n {
            return 0;
        }
        let fixed = repair(&mut group.parts, n);
        self.complete += 1;
        if self.complete == l.groups() {
            let mut data = Vec::with_capacity(l.data() * BLOCK);
            for j in 0..l.data() {
                data.extend_from_slice(
                    self.groups[j % l.groups()].parts[j / l.groups()]
                        .as_ref()
                        .unwrap(),
                );
            }
            data.truncate(l.len);
            let id = long(packet, 4);
            let width = word(packet, 24);
            let height = word(packet, 28);
            let timing = |i| {
                let t = word(packet, i);
                (t != u32::MAX).then_some(t)
            };
            self.frame = Some(FrameUpdate {
                window: Some(WindowId { value: id }),
                stream: Some(StreamId { value: id }),
                number: long(packet, 12),
                width,
                height,
                media_us: long(packet, 33),
                capture_us: timing(41),
                encode_us: timing(45),
                send_queue_us: timing(49),
                video: Some(VideoFrame {
                    width,
                    height,
                    codec: packet[32] as i32,
                    data,
                    ..Default::default()
                }),
                ..Default::default()
            });
            self.groups.clear();
        }
        fixed
    }
}
fn word(b: &[u8], i: usize) -> u32 {
    u32::from_be_bytes(b[i..i + 4].try_into().unwrap())
}
fn long(b: &[u8], i: usize) -> u64 {
    u64::from_be_bytes(b[i..i + 8].try_into().unwrap())
}

#[derive(Default)]
struct Track {
    last: u64,
    fenced: u64,
    // A fence covers the numbers since the previous fence (including gaps).
    // Remember the first deadline covering each range, not one per window.
    fences: BTreeMap<u64, (Instant, Instant)>,
    last_rtt: Option<Duration>,
    jitter: Duration,
    tail: Duration,
    deadline: Option<Instant>,
    waiting_key: bool,
    retries: u8,
    reliable: BTreeMap<u64, FrameUpdate>,
    pending: BTreeMap<u64, Partial>,
}
impl Track {
    fn advance(&mut self, number: u64) {
        if let Some(&(start, _)) = self.fences.get(&number) {
            let observed = start.elapsed().min(Duration::from_millis(80));
            self.tail = observed.max(self.tail * 7 / 8);
        } else {
            self.tail = self.tail * 7 / 8;
        }
        self.last = number;
        self.pending.retain(|&n, _| n > number);
        self.reliable.retain(|&n, _| n > number);
        self.fences.retain(|&end, _| end > number);
        self.deadline = self.fences.first_key_value().map(|(_, &(_, at))| at);
    }
}
#[derive(Default)]
pub struct Receiver {
    tracks: BTreeMap<u64, Track>,
    pub recovered: u64,
    pub delivered: u64,
    pub resyncs: u64,
    pub delayed: u64,
    pub retries: u64,
    pub partial_timeouts: u64,
}
impl Receiver {
    pub fn open(&mut self, id: u64) {
        if self.tracks.len() < 8 {
            self.tracks.entry(id).or_default();
        }
    }
    pub fn remove(&mut self, id: u64) {
        self.tracks.remove(&id);
    }
    pub fn reliable(&mut self, f: &FrameUpdate) {
        if let Some(track) = f.window.and_then(|id| self.tracks.get_mut(&id.value)) {
            if f.full || f.video.as_ref().is_some_and(|v| v.keyframe) {
                track.waiting_key = false;
                track.retries = 0;
            }
            track.advance(f.number);
        }
    }
    // A reliable delta may overtake the datagrams referenced by its fence.
    // A full refresh can always replace the pending dependency chain.
    pub fn ordered(&mut self, f: FrameUpdate, now: Instant, rtt: Duration) -> Option<FrameUpdate> {
        let id = f.window?.value;
        let Some(t) = self.tracks.get_mut(&id) else {
            return Some(f);
        };
        if f.number <= t.last {
            return None;
        }
        if !f.full && !f.video.as_ref().is_some_and(|v| v.keyframe) {
            if t.waiting_key {
                if t.deadline.is_none() {
                    self.requested(id, now);
                }
                return None;
            }
            if t.last != 0 && f.number > t.last.saturating_add(1) {
                let number = f.number;
                if t.reliable.len() < 2 {
                    t.reliable.insert(number, f);
                }
                self.fence(id, number, now, rtt);
                return None;
            }
        }
        self.reliable(&f);
        Some(f)
    }
    // Let the independent retry timer own the request until a keyframe arrives.
    pub fn requested(&mut self, id: u64, now: Instant) -> bool {
        if let Some(t) = self.tracks.get_mut(&id) {
            if t.waiting_key && t.deadline.is_some() {
                return false;
            }
            t.waiting_key = true;
            t.fences.clear();
            t.retries = 0;
            t.deadline = Some(now + Duration::from_millis(300));
            t.reliable.clear();
            t.pending.retain(|&n, _| n > t.fenced);
        }
        true
    }
    pub fn is_video(data: &[u8]) -> bool {
        data.starts_with(&MAGIC)
    }
    pub fn push(&mut self, b: &[u8]) {
        if !(HEADER + 1..=SIZE).contains(&b.len())
            || !Self::is_video(b)
            || !matches!((b[2], b[3]), (8, 1 | 2) | (4, 2))
            || !matches!(b[32], 1 | 2)
        {
            return;
        }
        let Some(track) = self.tracks.get_mut(&long(b, 4)) else {
            return;
        };
        let number = long(b, 12);
        if number <= track.last || number <= 1 {
            return;
        }
        let l = Layout {
            k: b[2] as usize,
            p: b[3] as usize,
            len: word(b, 20) as usize,
        };
        let i = u16::from_be_bytes([b[53], b[54]]) as usize;
        if !(1..=MAX).contains(&l.len) || i >= l.total() {
            return;
        }
        let payload = if i >= l.data() {
            l.len.min(BLOCK)
        } else if i + 1 == l.data() {
            l.len - i * BLOCK
        } else {
            BLOCK
        };
        if b.len() != HEADER + payload {
            return;
        }
        // Keep a bounded reorder window even for a stalled graphics stream.
        if track.pending.len() >= 5 && !track.pending.contains_key(&number) {
            if track.waiting_key {
                track.pending.pop_first();
            } else if number < *track.pending.last_key_value().unwrap().0 {
                track.pending.pop_last();
            } else {
                return;
            }
        }
        let part = track.pending.entry(number).or_insert_with(|| Partial {
            header: b[..HEADER - 2].to_vec(),
            groups: (0..l.groups()).map(|_| Group::default()).collect(),
            complete: 0,
            frame: None,
        });
        self.recovered += part.push(b, l, i);
    }
    pub fn pop_ready(&mut self) -> Option<FrameUpdate> {
        for track in self.tracks.values_mut() {
            if track.waiting_key || track.last == 0 {
                continue;
            }
            let next = track.last.saturating_add(1);
            if let Some(frame) = track.reliable.remove(&next) {
                track.advance(next);
                return Some(frame);
            }
            if let Some(frame) = track.pending.get_mut(&next).and_then(|p| p.frame.take()) {
                if track.fences.contains_key(&next) {
                    self.delayed += 1;
                }
                track.advance(next);
                self.delivered += 1;
                return Some(frame);
            }
        }
        None
    }
    pub fn fence(&mut self, id: u64, number: u64, now: Instant, rtt: Duration) {
        if let Some(t) = self.tracks.get_mut(&id)
            && number > t.last
        {
            if t.waiting_key {
                if t.deadline.is_none() && number > t.fenced {
                    t.retries = 0;
                    t.deadline = Some(now + Duration::from_millis(300));
                }
                t.fenced = t.fenced.max(number);
                return;
            }
            if number <= t.fenced {
                return;
            }
            t.fenced = number;
            if let Some(previous) = t.last_rtt.replace(rtt) {
                t.jitter =
                    (t.jitter * 3 + previous.abs_diff(rtt).min(Duration::from_millis(50))) / 4;
            }
            // A fence rides the reliable stream and can overtake the UDP tail.
            // Allow extra slack for an in-progress frame, without moving an existing deadline.
            let partial = t.pending.contains_key(&t.last.saturating_add(1));
            let margin = if partial {
                Duration::from_millis(16)
            } else {
                // A reliable hint can also arrive before the very first shard.
                (rtt / 2)
                    .saturating_sub(Duration::from_millis(15))
                    .min(Duration::from_millis(16))
            };
            let wait = (rtt / 2 + t.jitter * 2 + margin)
                .max(t.tail + Duration::from_millis(10))
                .clamp(Duration::from_millis(20), Duration::from_millis(80));
            // Five pending datagrams and two ordered frames fit this window.
            // Merge excess hints without ever extending the oldest gap.
            let at = if t.fences.len() >= 8 {
                t.fences.pop_last().unwrap().1.1
            } else {
                now + wait
            };
            t.fences.insert(number, (now, at));
            t.deadline.get_or_insert(at);
        }
    }
    pub fn deadline(&self) -> Option<Instant> {
        self.tracks.values().filter_map(|t| t.deadline).min()
    }
    pub fn expire(&mut self, now: Instant) -> Option<u64> {
        for (&id, t) in &mut self.tracks {
            if t.deadline.is_some_and(|d| now >= d) {
                if t.waiting_key {
                    self.retries += 1;
                    t.retries += 1;
                } else {
                    if t.pending.contains_key(&t.last.saturating_add(1)) {
                        self.partial_timeouts += 1;
                    }
                    t.tail = (t.tail + Duration::from_millis(12)).min(Duration::from_millis(70));
                }
                t.deadline = (t.retries < 3).then(|| now + Duration::from_millis(300 << t.retries));
                t.reliable.clear();
                t.waiting_key = true;
                t.fences.clear();
                t.pending.retain(|&n, _| n > t.fenced);
                self.resyncs += 1;
                return Some(id);
            }
        }
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn frame(number: u64, len: usize) -> FrameUpdate {
        FrameUpdate {
            number,
            window: Some(WindowId { value: 7 }),
            stream: Some(StreamId { value: 7 }),
            width: 320,
            height: 240,
            media_us: 123456,
            capture_us: Some(43),
            send_queue_us: Some(72),
            video: Some(VideoFrame {
                codec: 2,
                width: 320,
                height: 240,
                data: (0..len).map(|i| ((i * 29 + i / 173) % 251) as u8).collect(),
                ..Default::default()
            }),
            ..Default::default()
        }
    }
    fn rx() -> Receiver {
        let mut r = Receiver::default();
        r.open(7);
        r.reliable(&frame(1, 10));
        r
    }
    fn packets(f: &FrameUpdate, profile: (usize, usize)) -> Vec<Vec<u8>> {
        let mut p = Packets::new(f, profile).unwrap();
        (0..p.layout.total()).map(|i| p.packet(i)).collect()
    }
    #[test]
    fn burst_repair_and_reordering() {
        for profile in [(8, 1), (8, 2), (4, 2)] {
            for len in [1, BLOCK, 7 * BLOCK + 5, 33 * BLOCK + 71, MAX] {
                let mut r = rx();
                let f = frame(2, len);
                let all = packets(&f, profile);
                let lost = (all.len() - len.div_ceil(BLOCK)).min(len.div_ceil(BLOCK));
                for packet in all.iter().skip(lost).rev() {
                    r.push(packet);
                    r.push(packet);
                }
                assert_eq!(r.pop_ready(), Some(f));
                assert!(r.pop_ready().is_none());
                assert!(r.recovered >= lost as u64);
            }
        }
    }
    #[test]
    fn delayed_tail_survives_without_repeated_refresh() {
        let mut r = rx();
        let now = Instant::now();
        let ms = Duration::from_millis;
        let f = frame(2, 64 * BLOCK);
        let all = packets(&f, (8, 1));
        for p in &all[..63] {
            r.push(p);
        }
        r.fence(7, 2, now, ms(53));
        assert_eq!(r.expire(now + ms(35)), None);
        for p in &all[63..] {
            r.push(p);
        }
        assert_eq!(r.pop_ready(), Some(f));
        assert_eq!(r.resyncs, 0);
        assert!(r.requested(7, now));
        assert!(!r.requested(7, now + ms(50)));
        assert_eq!(r.deadline(), Some(now + ms(300)));
    }

    #[test]
    fn complete_frames_wait_for_reference_and_ignore_stale_parity() {
        let mut r = rx();
        let now = Instant::now();
        let next = frame(3, 1234);
        for p in packets(&next, (8, 1)) {
            r.push(&p)
        }
        r.fence(7, 3, now, Duration::ZERO);
        assert!(r.pop_ready().is_none());
        let first = frame(2, 2001);
        for p in packets(&first, (8, 2)).into_iter().skip(1).rev() {
            r.push(&p)
        }
        assert_eq!(r.pop_ready(), Some(first));
        assert_eq!(r.pop_ready(), Some(next));
        assert!(r.deadline().is_none());
    }
    #[test]
    fn each_fence_gets_its_own_wait_even_when_the_last_frame_is_late() {
        let mut r = rx();
        let now = Instant::now();
        let ms = Duration::from_millis;
        r.fence(7, 2, now, ms(30));
        r.fence(7, 3, now + ms(16), ms(30));
        assert_eq!(r.deadline(), Some(now + ms(20)));
        r.push(&packets(&frame(2, 42), (8, 1))[0]);
        assert_eq!(r.pop_ready().unwrap().number, 2);
        assert_eq!(r.deadline(), Some(now + ms(36)));
        assert_eq!(r.expire(now + ms(21)), None);
        r.push(&packets(&frame(3, 42), (8, 1))[0]);
        assert_eq!(r.pop_ready().unwrap().number, 3);
        assert_eq!(r.deadline(), None);
        assert_eq!(r.resyncs, 0);
    }

    #[test]
    fn new_or_duplicate_hints_cannot_postpone_real_loss() {
        let mut r = rx();
        let now = Instant::now();
        r.fence(7, 2, now, Duration::ZERO);
        for n in 2..200 {
            r.fence(
                7,
                n,
                now + Duration::from_millis(10),
                Duration::from_millis(90),
            );
        }
        assert_eq!(r.tracks[&7].fences.len(), 8);
        assert_eq!(r.expire(now + Duration::from_millis(20)), Some(7));
        assert!(r.tracks[&7].fences.is_empty());
    }

    #[test]
    fn whole_or_unrepairable_frame_retries_until_refresh() {
        for partial in [false, true] {
            let mut r = rx();
            let now = Instant::now();
            if partial {
                for p in packets(&frame(2, 5000), (8, 2)).iter().skip(3) {
                    r.push(p)
                }
            }
            for n in 2..=4 {
                r.fence(7, n, now, Duration::from_secs(1));
            }
            assert!(r.expire(now).is_none());
            assert_eq!(r.expire(now + Duration::from_millis(81)), Some(7));
            assert!(r.expire(now + Duration::from_millis(250)).is_none());
            assert_eq!(r.expire(now + Duration::from_millis(382)), Some(7));
            let f = frame(6, 91);
            for p in packets(&f, (8, 1)) {
                r.push(&p)
            }
            assert!(r.pop_ready().is_none());
            r.reliable(&FrameUpdate {
                full: true,
                ..frame(5, 30)
            });
            assert_eq!(r.pop_ready(), Some(f));
            assert!(r.deadline().is_none());
        }
    }
    #[test]
    fn refresh_retries_back_off_and_stop() {
        let mut r = rx();
        let start = Instant::now();
        r.requested(7, start);
        for ms in [300, 900, 2100] {
            assert_eq!(r.deadline(), Some(start + Duration::from_millis(ms)));
            assert_eq!(r.expire(start + Duration::from_millis(ms)), Some(7));
        }
        assert_eq!(r.deadline(), None);
        assert_eq!(r.expire(start + Duration::from_secs(10)), None);
    }
    #[test]
    fn compact_parity_and_ordered_fallback() {
        let mut r = rx();
        let two = frame(2, 47);
        let three = frame(3, 600);
        assert!(
            r.ordered(three.clone(), Instant::now(), Duration::ZERO)
                .is_none()
        );
        let parity = packets(&two, (8, 2)).pop().unwrap();
        assert_eq!(parity.len(), HEADER + 47);
        r.push(&parity);
        assert_eq!(r.pop_ready(), Some(two));
        assert_eq!(r.pop_ready(), Some(three));
        assert!(r.deadline().is_none());
    }
    #[test]
    fn bounds_and_reliable_exceptions() {
        let mut r = rx();
        let mut f = frame(2, 23);
        let mut b = packets(&f, (8, 1)).remove(0);
        for i in 0..b.len() {
            r.push(&b[..i])
        }
        b[53] = 255;
        r.push(&b);
        b[20] = 255;
        r.push(&b);
        assert!(r.tracks[&7].pending.is_empty());
        f.video.as_mut().unwrap().keyframe = true;
        assert!(Packets::new(&f, (8, 1)).is_none());
        assert!(Packets::new(&frame(2, MAX + 1), (8, 1)).is_none());
        for i in 2..30 {
            r.push(&packets(&frame(i, 2), (8, 1))[0]);
        }
        assert_eq!(r.tracks[&7].pending.len(), 5);
        r.remove(7);
        assert!(r.pop_ready().is_none());
    }
    #[test]
    fn parity_rises_immediately_and_decays_slowly() {
        let mut a = AdaptiveFec::default();
        assert_eq!(a.profile(), (8, 1));
        a.sample(100, 1);
        assert_eq!(a.profile(), (8, 2));
        a.sample(200, 5);
        assert_eq!(a.profile(), (4, 2));
        for i in 3..6 {
            a.sample(i * 100, 5);
        }
        assert_eq!(a.profile(), (4, 2));
        a.sample(600, 5);
        assert_eq!(a.profile(), (8, 2));
    }
    #[tokio::test]
    async fn loopback_with_two_erased_shards() -> anyhow::Result<()> {
        let key = sra_security::Identity::generate();
        let addr = "127.0.0.1:0".parse()?;
        let server = sra_transport::listen(addr, &key)?;
        let client = sra_transport::client(addr)?;
        let (tx, rx_conn) = tokio::join!(
            async { server.accept().await.unwrap().await },
            sra_transport::connect_session(&client, server.local_addr()?, key.id())
        );
        let tx = tx?;
        let rx_conn = rx_conn?;
        let f = frame(2, 7700);
        let sent = send(&tx, &f, (8, 2), Duration::ZERO, true).await.unwrap();
        let mut r = rx();
        tokio::time::timeout(Duration::from_secs(3), async {
            for _ in 0..sent.shards {
                let p = rx_conn.read_datagram().await.unwrap();
                if p[54] >= 2 {
                    r.push(&p)
                }
            }
        })
        .await?;
        assert_eq!(r.pop_ready(), Some(f));
        assert_eq!(r.recovered, 2);
        Ok(())
    }
}
