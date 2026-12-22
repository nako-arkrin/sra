//! Audio deadlines and Opus decoding run independently of ordered graphics,
//! video reconstruction, and control-channel writes.
use crate::Callbacks;
use sra_protocol::AudioBlock;
use sra_session::media::Receiver;
use std::collections::{BTreeMap, VecDeque};
use std::sync::Mutex;
use std::time::{Duration, Instant};
use tokio::sync::Notify;

// Two 20 ms Opus groups (four packets plus two parity packets each).
const CAPACITY: usize = 12;
const MAX_AGE: Duration = Duration::from_millis(40);

#[derive(Default)]
struct Track {
    packets: VecDeque<(Instant, AudioBlock)>,
    generation: u64,
}

#[derive(Default)]
struct Inbox {
    tracks: BTreeMap<u64, Track>,
    generation: u64,
}

impl Inbox {
    fn subscribe(&mut self, instances: impl Iterator<Item = u64>) {
        let mut old = std::mem::take(&mut self.tracks);
        for id in instances {
            self.tracks.entry(id).or_insert_with(|| {
                old.remove(&id).unwrap_or_else(|| {
                    self.generation += 1;
                    Track {
                        generation: self.generation,
                        ..Default::default()
                    }
                })
            });
        }
    }

    fn push(&mut self, block: AudioBlock, now: Instant) -> bool {
        let Some(track) = block.instance.and_then(|id| self.tracks.get_mut(&id.value)) else {
            return false;
        };
        if track.packets.len() == CAPACITY {
            // Resume at the newest group, avoiding PLC for deliberately skipped audio.
            track.packets.drain(..CAPACITY / 2);
            self.generation += 1;
            track.generation = self.generation;
        }
        track.packets.push_back((now, block));
        true
    }
}

#[derive(Default)]
pub(super) struct Playout {
    inbox: Mutex<Inbox>,
    ready: Notify,
}

// interact() can be cancelled by a connection change before its final await.
// Revoke subscriptions synchronously so no old PCM crosses into a new session.
pub(super) struct Subscription(pub std::sync::Arc<Playout>);

impl Drop for Subscription {
    fn drop(&mut self) {
        self.0.subscribe(std::iter::empty());
    }
}

impl Playout {
    pub fn subscribe(&self, instances: impl Iterator<Item = u64>) {
        self.inbox.lock().unwrap().subscribe(instances);
        self.ready.notify_one();
    }

    pub fn push(&self, block: AudioBlock) {
        if self.inbox.lock().unwrap().push(block, Instant::now()) {
            self.ready.notify_one();
        }
    }

    pub async fn run(&self, callbacks: Callbacks) {
        let mut media = Receiver::default();
        let mut generations = BTreeMap::new();
        let mut batch = Vec::with_capacity(CAPACITY);
        let mut report = Instant::now();
        loop {
            if let Some(at) = media.deadline() {
                tokio::select! {
                    _ = self.ready.notified() => {}
                    _ = tokio::time::sleep_until(at.into()) => {}
                }
            } else {
                self.ready.notified().await;
            }
            {
                let mut inbox = self.inbox.lock().unwrap();
                generations.retain(|id, generation| {
                    if inbox
                        .tracks
                        .get(id)
                        .is_some_and(|t| t.generation == *generation)
                    {
                        true
                    } else {
                        media.remove(*id);
                        false
                    }
                });
                for (&id, track) in &mut inbox.tracks {
                    generations.insert(id, track.generation);
                    batch.extend(track.packets.drain(..));
                }
            }
            let now = Instant::now();
            for (at, block) in batch.drain(..) {
                if now.duration_since(at) > MAX_AGE {
                    media.remove(block.instance.unwrap().value);
                    media.stats.late += 1;
                    continue;
                }
                media.push(block, at);
            }
            media.drain(now, |id, pts, pcm| {
                // Serialize delivery with unsubscribe/stop. No decode under the lock.
                let inbox = self.inbox.lock().unwrap();
                if inbox
                    .tracks
                    .get(&id)
                    .is_some_and(|t| Some(&t.generation) == generations.get(&id))
                {
                    crate::with_media_time(pts, || callbacks.audio(id, pcm));
                }
            });
            if report.elapsed() >= Duration::from_secs(5) && media.stats.received > 0 {
                callbacks.event(
                    "audio_flow",
                    serde_json::json!(std::mem::take(&mut media.stats)),
                );
                report = now;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn packet(id: u64, sequence: u64) -> AudioBlock {
        AudioBlock {
            instance: Some(sra_protocol::AppInstanceId { value: id }),
            sequence,
            ..Default::default()
        }
    }
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn playout_deadline_fires_while_video_consumer_is_blocked() {
        use std::sync::{Arc, mpsc};
        type Sample = (u64, usize, u64);
        static FIRST: Mutex<Option<mpsc::Sender<Sample>>> = Mutex::new(None);
        extern "C" fn deliver(_: *mut std::ffi::c_void, id: u64, _: *const u8, len: usize) {
            if let Some(tx) = FIRST.lock().unwrap().take() {
                let _ = tx.send((id, len, crate::sra_media_time_us()));
            }
        }
        let (tx, rx) = mpsc::channel();
        *FIRST.lock().unwrap() = Some(tx);
        let callbacks = Callbacks {
            context: 0,
            event: None,
            frame: None,
            audio: Some(deliver),
            video: Default::default(),
        };
        let audio = Arc::new(Playout::default());
        audio.subscribe([1].into_iter());
        let worker = audio.clone();
        let task = tokio::spawn(async move { worker.run(callbacks).await });
        // A partial group needs the independent 28 ms concealment timer.
        audio.push(AudioBlock {
            media_us: 5000,
            opus: vec![0; 100],
            ..packet(1, 1)
        });
        let first = rx.recv_timeout(Duration::from_secs(2));
        task.abort();
        let _ = task.await;
        assert_eq!(first.unwrap(), (1, sra_protocol::AUDIO_PCM_BYTES, 5000));
    }

    #[test]
    fn overload_keeps_fresh_audio_without_disrupting_other_instances() {
        let mut inbox = Inbox::default();
        let now = Instant::now();
        assert!(!inbox.push(packet(1, 1), now));
        inbox.subscribe([1, 1, 2].into_iter());
        let first = inbox.tracks[&1].generation;
        let other = inbox.tracks[&2].generation;
        inbox.push(packet(2, 1), now);
        for seq in 1..=13 {
            inbox.push(packet(1, seq), now);
        }
        let t = &inbox.tracks[&1];
        assert_ne!(t.generation, first);
        assert_eq!(t.packets.front().unwrap().1.sequence, 7);
        assert_eq!(t.packets.back().unwrap().1.sequence, 13);
        assert_eq!(inbox.tracks[&2].generation, other);
        assert_eq!(inbox.tracks[&2].packets.len(), 1);
        inbox.subscribe(std::iter::empty());
        assert!(!inbox.push(packet(2, 2), now));
        inbox.subscribe([2].into_iter());
        assert_ne!(inbox.tracks[&2].generation, other);
        assert!(inbox.tracks[&2].packets.is_empty());
    }
}
