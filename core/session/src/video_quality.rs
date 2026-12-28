use sra_protocol::VideoQuality;
use std::time::{Duration, Instant};

const FPS: [u8; 5] = [60, 48, 36, 30, 24];

#[derive(Default)]
pub(crate) struct VideoControl {
    level: usize,
    bad: u8,
    healthy: u8,
    last_report: Option<Instant>,
    pressure: Option<u8>,
    input: Option<Instant>,
    last_refresh: Option<Instant>,
    blocked: Duration,
}

impl VideoControl {
    pub fn input(&mut self, now: Instant) {
        self.input = Some(now);
    }

    pub fn interactive(&self, now: Instant) -> bool {
        self.input
            .is_some_and(|last| now.duration_since(last) < Duration::from_millis(350))
    }

    pub fn blocked(&mut self, wait: Duration) {
        self.blocked = self.blocked.max(wait);
    }

    // Only repeated recovery requests indicate a sustained problem.
    pub fn refresh(&mut self, now: Instant) {
        if self
            .last_refresh
            .replace(now)
            .is_some_and(|last| now.duration_since(last) < Duration::from_secs(1))
        {
            self.pressure = Some(2);
            self.last_report = Some(now);
        }
    }

    pub fn fps(&self) -> u8 {
        FPS[self.level]
    }

    // SCStream delivers at display cadence. A small tolerance avoids missing
    // every other refresh due to sub-millisecond variation in callbacks.
    pub fn interval(&self) -> Duration {
        Duration::from_micros(1_000_000 / u64::from(self.fps()) - 1_000)
    }

    pub fn bitrate_limit(&self) -> u8 {
        [100, 90, 80, 70, 60][self.level]
    }

    /// Use one decision per sampling interval regardless of the window count.
    /// A movie at 24 fps or a static desktop is not itself a sign of overload.
    pub fn observe(&mut self, q: &VideoQuality, now: Instant) -> bool {
        let n = q.received;
        if !(350..=1500).contains(&q.duration_ms)
            || !(1..=240).contains(&n)
            || (n < 6
                && q.submitted == n
                && q.late == 0
                && q.backlogged == 0
                && q.queue_p90_us < 25_000)
            || q.submitted > n
            || q.late > n
            || q.backlogged > n
            || q.queue_p90_us > 2_000_000
        {
            return false;
        }
        let skipped = n - q.submitted;
        let score = if skipped * 4 >= n
            || q.backlogged * 3 >= n
            || q.queue_p90_us >= 65_000
            || q.late * 2 >= n
        {
            2
        } else if skipped * 10 >= n
            || q.backlogged * 8 >= n
            || q.queue_p90_us >= 25_000
            || q.late * 5 >= n
        {
            1
        } else {
            0
        };
        let score = if n < 6 { score.min(1) } else { score };
        self.pressure = Some(self.pressure.unwrap_or(0).max(score));
        self.last_report = Some(now);
        true
    }

    pub fn sample(&mut self, now: Instant, write_wait: Duration, reduced: bool) {
        let write_wait = write_wait.max(std::mem::take(&mut self.blocked));
        let report = self.pressure.take();
        let pressure = if write_wait >= Duration::from_millis(80) {
            2
        } else if reduced || write_wait >= Duration::from_millis(25) {
            report.unwrap_or(0).max(1)
        } else if let Some(score) = report {
            score
        } else {
            if self
                .last_report
                .is_none_or(|last| now.duration_since(last) > Duration::from_secs(3))
            {
                self.healthy = 0;
                self.bad = 0;
                self.level = self.level.saturating_sub(1);
            }
            return;
        };
        if pressure != 0 {
            self.last_report = Some(now);
            self.healthy = 0;
            self.bad += 1;
            if pressure == 2 || self.bad >= 2 {
                self.level = (self.level + 1).min(FPS.len() - 1);
                self.bad = 0;
            }
        } else {
            self.bad = 0;
            self.healthy += 1;
            if self.healthy >= 4 {
                self.level = self.level.saturating_sub(1);
                self.healthy = 0;
            }
        }
    }

    // Interactive and already delayed frames should not incur extra sleeps.
    // BBR still controls the actual packet rate and congestion window.
    pub fn span(&self, bytes: usize, queued: Duration, now: Instant) -> Duration {
        if self.interactive(now) || bytes < 16 * 1024 || queued >= Duration::from_millis(8) {
            return Duration::ZERO;
        }
        let us = ((bytes / 16) as u64).clamp(1_500, 6_000);
        Duration::from_micros(us).min(self.interval() / 3)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn report() -> VideoQuality {
        VideoQuality {
            duration_ms: 500,
            received: 24,
            submitted: 24,
            ..Default::default()
        }
    }
    #[test]
    fn one_decision_for_many_windows_and_gradual_recovery() {
        let mut control = VideoControl::default();
        let now = Instant::now();
        for _ in 0..8 {
            assert!(control.observe(
                &VideoQuality {
                    submitted: 20,
                    ..report()
                },
                now
            ));
        }
        control.sample(now, Duration::ZERO, false);
        assert_eq!(control.fps(), 60);
        control.observe(
            &VideoQuality {
                late: 6,
                ..report()
            },
            now,
        );
        control.sample(now, Duration::ZERO, false);
        assert_eq!(control.fps(), 48);
        for _ in 0..8 {
            control.observe(
                &VideoQuality {
                    backlogged: 12,
                    ..report()
                },
                now,
            );
            control.sample(now, Duration::ZERO, false);
        }
        assert_eq!(control.fps(), 24);
        for _ in 0..4 {
            control.observe(&report(), now);
            control.sample(now, Duration::ZERO, false);
        }
        assert_eq!(control.fps(), 30);
        assert!(!control.observe(
            &VideoQuality {
                submitted: 25,
                ..report()
            },
            now
        ));
        assert!(!control.observe(
            &VideoQuality {
                received: 2,
                submitted: 2,
                ..report()
            },
            now
        ));
        control.sample(now + Duration::from_secs(4), Duration::ZERO, false);
        assert_eq!(control.fps(), 36);
    }

    #[test]
    fn repeated_recovery_and_sparse_backpressure_throttle_only_affected_stream() {
        let mut c = VideoControl::default();
        let now = Instant::now();
        c.refresh(now);
        c.refresh(now + Duration::from_millis(250));
        c.sample(now, Duration::ZERO, false);
        assert_eq!(c.fps(), 48);
        for _ in 0..2 {
            assert!(c.observe(
                &VideoQuality {
                    received: 2,
                    submitted: 2,
                    queue_p90_us: 40_000,
                    ..report()
                },
                now
            ));
            c.sample(now, Duration::ZERO, false);
        }
        assert_eq!(c.fps(), 36);
    }

    #[test]
    fn large_frames_are_spread_unless_interacting_or_already_late() {
        let mut c = VideoControl::default();
        let now = Instant::now();
        let size = 120_000;
        assert_eq!(c.span(4000, Duration::ZERO, now), Duration::ZERO);
        assert_eq!(c.span(size, Duration::from_millis(12), now), Duration::ZERO);
        assert!(c.span(size, Duration::ZERO, now) > Duration::from_millis(3));
        c.input(now);
        assert_eq!(c.span(size, Duration::ZERO, now), Duration::ZERO);
        assert!(c.span(size, Duration::ZERO, now + Duration::from_millis(351)) > Duration::ZERO);
        c.sample(now, Duration::from_millis(100), false);
        assert!(c.interval() > Duration::from_millis(19));
    }
}
