use std::time::Duration;

/// Session-wide percentage of each encoder's normal resolution-based target.
/// BBR still owns transport pacing. Adjust only during sustained traffic.
pub(crate) struct AdaptiveBitrate {
    previous: quinn::PathStats,
    percent: u8,
    pressure_history: u8,
    healthy: u8,
}

impl AdaptiveBitrate {
    pub fn new(previous: quinn::PathStats) -> Self {
        Self {
            previous,
            percent: 100,
            pressure_history: 0,
            healthy: 0,
        }
    }

    pub fn percent(&self) -> u8 {
        self.percent
    }

    /// Sample at 500 ms intervals. A long baseline RTT alone is not congestion.
    pub fn sample(&mut self, path: quinn::PathStats, blocked: Duration) {
        let sent = path.sent_packets.saturating_sub(self.previous.sent_packets);
        let lost = path.lost_packets.saturating_sub(self.previous.lost_packets);
        self.previous = path;
        let delay = path.rtt.saturating_sub(path.min_rtt).as_millis();
        let loss = if sent >= 100 {
            lost.saturating_mul(100) / sent
        } else {
            0
        };
        let busy = sent >= 32;
        let severe = blocked >= Duration::from_millis(100) || (busy && delay >= 100) || loss >= 5;
        // A queue stall spanning three 60 Hz frames warrants a reduction
        // even if it falls wholly inside one sampling period.
        let stalled = blocked >= Duration::from_millis(50);
        // Waiting longer than a 60 Hz frame twice in a row is already
        // visible, even if BBR keeps RTT flat and there is no packet loss.
        let pressure = blocked >= Duration::from_millis(17) || (busy && delay >= 25) || loss >= 1;
        // Two busy intervals out of three include intermittent stalls when a
        // refresh temporarily drains the queue between missed frames.
        let repeated = pressure && self.pressure_history != 0;
        self.pressure_history = ((self.pressure_history << 1) | u8::from(pressure)) & 3;
        if stalled || severe || repeated {
            let retain = if severe { 60 } else { 80 };
            self.percent = ((u16::from(self.percent) * retain / 100) as u8).max(10);
            self.healthy = 0;
            self.pressure_history = 0;
        } else if !pressure && busy && delay < 15 && lost == 0 {
            self.healthy += 1;
            if self.healthy >= 4 {
                self.percent = (self.percent + 5).min(100);
                self.healthy = 2;
            }
        } else {
            self.healthy = 0;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn intermittent_deadlines_reduce_rate() {
        let mut path = quinn::PathStats::default();
        let mut rate = AdaptiveBitrate::new(path);
        for wait in [32, 2, 32] {
            path.sent_packets += 500;
            rate.sample(path, Duration::from_millis(wait));
        }
        assert_eq!(rate.percent(), 80);
    }

    #[test]
    fn isolated_long_queue_stalls_reduce_rate_with_flat_rtt() {
        let mut path = quinn::PathStats::default();
        path.min_rtt = Duration::from_millis(45);
        path.rtt = Duration::from_millis(48);
        let mut rate = AdaptiveBitrate::new(path);
        for (wait, expected) in [(36, 100), (0, 100), (84, 80), (0, 80), (148, 48)] {
            path.sent_packets += 250;
            rate.sample(path, Duration::from_millis(wait));
            assert_eq!(rate.percent(), expected);
        }
    }

    #[test]
    fn sustained_one_frame_backpressure_reduces_bitrate_before_loss() {
        let mut path = quinn::PathStats::default();
        let mut rate = AdaptiveBitrate::new(path);
        for expected in [100, 80] {
            path.sent_packets += 200;
            rate.sample(path, Duration::from_millis(20));
            assert_eq!(rate.percent(), expected);
        }
        for _ in 0..4 {
            path.sent_packets += 200;
            rate.sample(path, Duration::from_millis(3));
        }
        assert_eq!(rate.percent(), 85);
    }

    #[test]
    fn ignores_idle_and_transient_spikes_then_recovers_under_load() {
        let mut path = quinn::PathStats::default();
        path.min_rtt = Duration::from_millis(140);
        path.rtt = Duration::from_millis(178);
        let mut rate = AdaptiveBitrate::new(path);
        for _ in 0..5 {
            rate.sample(path, Duration::ZERO);
        }
        path.sent_packets += 200;
        rate.sample(path, Duration::ZERO);
        assert_eq!(rate.percent(), 100);
        path.sent_packets += 200;
        rate.sample(path, Duration::ZERO);
        assert_eq!(rate.percent(), 80);
        path.rtt = path.min_rtt;
        for _ in 0..4 {
            path.sent_packets += 200;
            rate.sample(path, Duration::ZERO);
        }
        assert_eq!(rate.percent(), 85);
        path.sent_packets += 200;
        path.lost_packets += 12;
        rate.sample(path, Duration::ZERO);
        assert_eq!(rate.percent(), 51);
        for _ in 0..10 {
            rate.sample(path, Duration::from_millis(110));
        }
        assert_eq!(rate.percent(), 10);
    }
}
