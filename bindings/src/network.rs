use std::collections::HashSet;
use std::net::{Ipv4Addr, Ipv6Addr, SocketAddr, SocketAddrV4};
use std::sync::Mutex;
use std::time::{Duration, Instant};

use anyhow::{Context, Result};
use serde::Deserialize;
use sra_relay::{Bridges, Relay, Route};
use sra_security::{DeviceId, Direction, Identity};
use sra_session::Trust;
use tokio::sync::watch;
use tokio::task::JoinSet;

const PROBE: Duration = Duration::from_millis(750);
// Bound only the transport handshake. User approval and established sessions
// have separate deadlines; never wait the full QUIC idle timeout on a dead address.
const DIRECT_TIMEOUT: Duration = Duration::from_secs(6);
const CLOSE_DRAIN: Duration = Duration::from_millis(750);
pub(crate) const MAX_DIRECT_ADDRESSES: usize = 4;

#[derive(Clone, Deserialize, Default)]
#[serde(default, deny_unknown_fields)]
pub(crate) struct Addresses {
    pub lan: Option<SocketAddr>,
    pub direct: Vec<SocketAddr>,
    pub tailscale: Option<SocketAddrV4>,
    pub discovered_tailscale: Option<SocketAddrV4>,
    pub no_relay: bool,
}

pub(crate) struct Path {
    pub kind: &'static str,
    pub peer_endpoint: Option<SocketAddr>,
    pub relay: Option<Route>,
    _endpoint: quinn::Endpoint,
}

impl Path {
    pub async fn drain_close(&self) {
        if self.relay.is_some() {
            let _ = tokio::time::timeout(CLOSE_DRAIN, self._endpoint.wait_idle()).await;
        }
    }

    pub async fn closed(&mut self) {
        match &mut self.relay {
            Some(route) => route.closed().await,
            None => std::future::pending().await,
        }
    }
}

pub(crate) async fn register_host(
    mut config: watch::Receiver<Option<Relay>>,
    identity: &Identity,
    local: SocketAddr,
    bridges: &Bridges,
    trust: &Trust,
) {
    loop {
        let relay = *config.borrow_and_update();
        let register = async {
            if let Some(relay) = relay {
                loop {
                    let trust = trust.clone();
                    let _ = relay
                        .register(identity, local, bridges, move |peer| {
                            trust.knows_for(&peer, Direction::Inbound)
                        })
                        .await;
                    tokio::time::sleep(Duration::from_secs(1)).await;
                }
            }
            std::future::pending::<()>().await;
        };
        tokio::select! {
            biased;
            changed = config.changed() => {
                if changed.is_err() {
                    return;
                }
            }
            _ = register => {}
        }
    }
}

// Only retain recent transport timings in memory. A LAN success should not
// shorten the first WAN attempt after leaving home.
#[derive(Clone, Copy, PartialEq)]
enum ProbeKind {
    Lan,
    Remote,
    Punch,
}

#[derive(Clone, Copy, Default)]
struct ProbeStats {
    handshake: Option<Duration>,
    failures: u8,
}

impl ProbeStats {
    fn budget(self, kind: ProbeKind, fallback: bool, punch: Duration) -> Duration {
        if !fallback {
            // The only route must get time for QUIC retries, even on a fast LAN.
            return self.handshake.map_or(DIRECT_TIMEOUT, |sample| {
                (sample * 4 + Duration::from_secs(2)).clamp(Duration::from_secs(3), DIRECT_TIMEOUT)
            });
        }
        let ms = Duration::from_millis;
        let initial = match kind {
            ProbeKind::Lan => ms(450),
            ProbeKind::Remote => PROBE,
            ProbeKind::Punch => (punch * 2).clamp(ms(500), ms(1800)),
        };
        let expected = self
            .handshake
            .map_or(initial, |sample| sample * 3 + ms(200));
        let estimate = if kind == ProbeKind::Punch {
            expected.max(initial)
        } else {
            expected
        };
        (estimate.min(ms(1800)) / (1 + u32::from(self.failures))).max(ms(350))
    }

    fn observe(&mut self, elapsed: Duration, success: bool) {
        if success {
            self.handshake = Some(
                self.handshake
                    .map_or(elapsed, |old| (old * 3 + elapsed) / 4),
            );
            self.failures = 0;
        } else {
            // Periodically try a full budget after a route change. Otherwise
            // short timeouts can permanently lock a slower but healthy peer out.
            self.failures += 1;
            if self.failures == 3 {
                *self = Self::default();
            }
        }
    }
}

struct ProbeRecord {
    host: DeviceId,
    kind: ProbeKind,
    stats: ProbeStats,
    updated: Instant,
}
static PROBES: Mutex<Vec<ProbeRecord>> = Mutex::new(Vec::new());

async fn probe<T>(
    host: DeviceId,
    kind: ProbeKind,
    fallback: bool,
    punch: Duration,
    attempt: impl Future<Output = Result<T>>,
) -> Result<T> {
    let stats = {
        let mut history = PROBES.lock().unwrap();
        history.retain(|r| r.updated.elapsed() < Duration::from_secs(600));
        history
            .iter()
            .find(|r| r.host == host && r.kind == kind)
            .map(|r| r.stats)
            .unwrap_or_default()
    };
    let start = Instant::now();
    let result = tokio::time::timeout(stats.budget(kind, fallback, punch), attempt)
        .await
        .context("direct connection timed out")
        .and_then(std::convert::identity);
    let mut history = PROBES.lock().unwrap();
    if let Some(i) = history
        .iter()
        .position(|r| r.host == host && r.kind == kind)
    {
        history[i].stats.observe(start.elapsed(), result.is_ok());
        history[i].updated = Instant::now();
    } else {
        if history.len() >= 128 {
            let i = history
                .iter()
                .enumerate()
                .min_by_key(|(_, r)| r.updated)
                .unwrap()
                .0;
            history.swap_remove(i);
        }
        let mut stats = ProbeStats::default();
        stats.observe(start.elapsed(), result.is_ok());
        history.push(ProbeRecord {
            host,
            kind,
            stats,
            updated: Instant::now(),
        });
    }
    result
}

pub(crate) async fn connect(
    addresses: &Addresses,
    relay: Option<Relay>,
    identity: &Identity,
    host: DeviceId,
    can_punch: bool,
) -> Result<(quinn::Connection, Path)> {
    let relay = relay.filter(|_| !addresses.no_relay);
    let remote = !addresses.direct.is_empty()
        || addresses.tailscale.is_some()
        || addresses.discovered_tailscale.is_some();
    let direct_result = if remote || addresses.lan.is_some() {
        let kind = if remote {
            ProbeKind::Remote
        } else {
            ProbeKind::Lan
        };
        probe(
            host,
            kind,
            relay.is_some(),
            Duration::ZERO,
            race_direct(addresses, host),
        )
        .await
    } else {
        Err(anyhow::anyhow!("no connection path configured"))
    };
    let direct_error = match direct_result {
        Ok(path) => return Ok(path),
        Err(error) => error,
    };
    if let Some(relay) = relay {
        let endpoint = sra_transport::client((Ipv4Addr::LOCALHOST, 0).into())?;
        let local = endpoint.local_addr()?;
        let started = Instant::now();
        if can_punch
            && let Ok(route) = relay.punch(identity, host, local).await
            && let Ok(connection) = probe(
                host,
                ProbeKind::Punch,
                true,
                started.elapsed(),
                sra_transport::connect_session(&endpoint, route.address, host),
            )
            .await
        {
            return Ok((
                connection,
                Path {
                    kind: "hole_punch",
                    peer_endpoint: route.peer_endpoint,
                    relay: Some(route),
                    _endpoint: endpoint,
                },
            ));
        }
        let route = relay.route(identity, host, local).await?;
        let connection = sra_transport::connect_session(&endpoint, route.address, host).await?;
        return Ok((
            connection,
            Path {
                kind: "relay",
                peer_endpoint: None,
                relay: Some(route),
                _endpoint: endpoint,
            },
        ));
    }
    Err(direct_error)
}

async fn race_direct(addresses: &Addresses, host: DeviceId) -> Result<(quinn::Connection, Path)> {
    let tailscale =
        [addresses.tailscale, addresses.discovered_tailscale].map(|addr| addr.map(SocketAddr::V4));
    let lan = addresses
        .lan
        .filter(|address| !tailscale.contains(&Some(*address)))
        .map(|address| ("lan", address));
    let direct = addresses
        .direct
        .iter()
        .copied()
        .filter(|address| Some(*address) != addresses.lan && !tailscale.contains(&Some(*address)))
        .map(|address| ("direct", address));
    let mut attempts = JoinSet::new();
    let mut seen = HashSet::new();
    for (kind, address) in lan.into_iter().chain(direct).chain(
        tailscale
            .into_iter()
            .flatten()
            .map(|address| ("tailscale", address)),
    ) {
        if !seen.insert(address) {
            continue;
        }
        attempts.spawn(async move {
            let bind = if address.is_ipv4() {
                (Ipv4Addr::UNSPECIFIED, 0).into()
            } else {
                (Ipv6Addr::UNSPECIFIED, 0).into()
            };
            let endpoint = sra_transport::client(bind)?;
            let connection = sra_transport::connect_session(&endpoint, address, host).await?;
            anyhow::Ok((
                connection,
                Path {
                    kind,
                    peer_endpoint: Some(address),
                    relay: None,
                    _endpoint: endpoint,
                },
            ))
        });
    }
    let mut last_error = None;
    while let Some(result) = attempts.join_next().await {
        match result? {
            Ok(path) => return Ok(path),
            Err(error) => last_error = Some(error),
        }
    }
    Err(last_error.unwrap_or_else(|| anyhow::anyhow!("no connection path configured")))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn probe_budgets_follow_route_latency_and_failure_history() {
        let ms = Duration::from_millis;
        let mut stats = ProbeStats::default();
        let remote = |s: ProbeStats| s.budget(ProbeKind::Remote, true, Duration::ZERO);
        assert!(stats.budget(ProbeKind::Lan, true, ms(0)) < remote(stats));
        assert!(stats.budget(ProbeKind::Punch, true, ms(800)) > remote(stats));
        assert_eq!(
            stats.budget(ProbeKind::Remote, false, ms(0)),
            DIRECT_TIMEOUT
        );
        stats.observe(ms(500), true);
        let slow = remote(stats);
        assert!(slow > PROBE);
        stats.observe(slow, false);
        assert!(remote(stats) < slow);
        assert!(stats.budget(ProbeKind::Remote, false, ms(0)) >= Duration::from_secs(3));
        stats.observe(ms(500), true);
        assert_eq!(remote(stats), slow);
        assert_eq!(stats.budget(ProbeKind::Punch, true, ms(3000)), ms(1800));
    }

    #[tokio::test]
    async fn direct_candidates_are_probed_in_parallel() -> Result<()> {
        let local = (Ipv4Addr::LOCALHOST, 0);
        let lan = tokio::net::UdpSocket::bind(local).await?;
        let direct = tokio::net::UdpSocket::bind(local).await?;
        let host = Identity::generate();
        let client = Identity::generate();
        let endpoint = sra_transport::listen(local.into(), &host)?;
        let SocketAddr::V4(tailscale) = endpoint.local_addr()? else {
            anyhow::bail!("expected an IPv4 loopback listener");
        };
        let addresses = Addresses {
            lan: Some(lan.local_addr()?),
            direct: vec![direct.local_addr()?],
            tailscale: Some(tailscale),
            no_relay: true,
            ..Addresses::default()
        };
        let accept = async {
            let (mut lan_probe, mut direct_probe) = ([0], [0]);
            tokio::try_join!(
                lan.recv_from(&mut lan_probe),
                direct.recv_from(&mut direct_probe)
            )?;
            let incoming = endpoint
                .accept()
                .await
                .context("missing incoming connection")?;
            anyhow::Ok(incoming.await?)
        };
        let (_, (_, path)) = tokio::time::timeout(Duration::from_millis(500), async {
            tokio::try_join!(accept, connect(&addresses, None, &client, host.id(), false))
        })
        .await??;
        assert_eq!(path.kind, "tailscale");
        Ok(())
    }

    #[tokio::test]
    async fn first_response_does_not_win_without_the_expected_identity() -> Result<()> {
        let local = (Ipv4Addr::LOCALHOST, 0).into();
        let host = Identity::generate();
        let client = Identity::generate();
        let endpoint = sra_transport::listen(local, &host)?;
        let impostor = sra_transport::listen(local, &Identity::generate())?;
        let address = endpoint.local_addr()?;
        let addresses = Addresses {
            lan: Some(impostor.local_addr()?),
            direct: vec![address],
            ..Addresses::default()
        };
        let accept = async {
            let wrong = impostor
                .accept()
                .await
                .context("missing impostor attempt")?;
            let right = endpoint
                .accept()
                .await
                .context("missing real host attempt")?;
            assert!(wrong.await.is_err());
            anyhow::Ok(right.await?)
        };
        let (_, (_, path)) = tokio::time::timeout(Duration::from_secs(5), async {
            tokio::try_join!(accept, connect(&addresses, None, &client, host.id(), false))
        })
        .await??;
        assert_eq!(path.kind, "direct");
        assert_eq!(path.peer_endpoint, Some(address));
        Ok(())
    }

    #[tokio::test]
    async fn discovered_tailscale_port_and_saved_port_race_with_pinned_identity() -> Result<()> {
        let local = (Ipv4Addr::LOCALHOST, 0).into();
        let host = Identity::generate();
        let real = sra_transport::listen(local, &host)?;
        let wrong = sra_transport::listen(local, &Identity::generate())?;
        let (SocketAddr::V4(real_addr), SocketAddr::V4(wrong_addr)) =
            (real.local_addr()?, wrong.local_addr()?)
        else {
            anyhow::bail!("expected IPv4 listeners");
        };

        for (saved, discovered) in [(real_addr, wrong_addr), (wrong_addr, real_addr)] {
            let addresses = Addresses {
                tailscale: Some(saved),
                discovered_tailscale: Some(discovered),
                ..Addresses::default()
            };
            let accept = async {
                let fake = wrong.accept().await.context("missing wrong-port attempt")?;
                let valid = real
                    .accept()
                    .await
                    .context("missing correct-port attempt")?;
                assert!(fake.await.is_err());
                anyhow::Ok(valid.await?)
            };
            let (_, (_, path)) = tokio::time::timeout(Duration::from_secs(5), async {
                tokio::try_join!(accept, race_direct(&addresses, host.id()))
            })
            .await??;
            assert_eq!(path.kind, "tailscale");
            assert_eq!(path.peer_endpoint, Some(real_addr.into()));
            assert_eq!(addresses.tailscale, Some(saved));
        }
        Ok(())
    }

    #[tokio::test]
    async fn paired_client_uses_punched_quic_and_unpaired_client_uses_relay() -> Result<()> {
        let local = (Ipv4Addr::LOCALHOST, 0).into();
        let host = Identity::generate();
        let paired = Identity::generate();
        let unpaired = Identity::generate();
        let relay_identity = Identity::generate();
        let listener = sra_transport::listen(local, &relay_identity)?;
        let relay = Relay {
            address: listener.local_addr()?,
            id: relay_identity.id(),
        };
        let server = tokio::spawn(sra_relay::serve(
            listener,
            [host.id(), paired.id(), unpaired.id()].into(),
        ));
        let endpoint = sra_transport::listen(local, &host)?;
        let host_address = endpoint.local_addr()?;
        let host_id = host.id();
        let paired_id = paired.id();
        let registration = tokio::spawn(async move {
            relay
                .register(&host, host_address, &Bridges::default(), move |peer| {
                    peer == paired_id
                })
                .await
        });
        let local_probe = sra_transport::client(local)?;
        tokio::time::timeout(Duration::from_secs(5), async {
            while relay
                .route(&paired, host_id, local_probe.local_addr()?)
                .await
                .is_err()
            {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
            anyhow::Ok(())
        })
        .await??;

        let addresses = Addresses::default();
        assert!(
            connect(&addresses, None, &paired, host_id, true)
                .await
                .is_err()
        );
        assert!(
            connect(
                &Addresses {
                    no_relay: true,
                    ..Addresses::default()
                },
                Some(relay),
                &paired,
                host_id,
                true,
            )
            .await
            .is_err()
        );
        for (client, kind) in [(&paired, "hole_punch"), (&unpaired, "relay")] {
            let accept = async {
                let incoming = endpoint
                    .accept()
                    .await
                    .context("missing incoming connection")?;
                let connection = incoming.await?;
                let (mut tx, mut rx) = connection.accept_bi().await?;
                let mut payload = [0];
                rx.read_exact(&mut payload).await?;
                tx.write_all(&payload).await?;
                tx.finish()?;
                tx.stopped().await?;
                anyhow::Ok(())
            };
            let send = async {
                let (connection, path) =
                    connect(&addresses, Some(relay), client, host_id, true).await?;
                assert_eq!(path.kind, kind);
                assert_eq!(path.peer_endpoint.is_some(), kind == "hole_punch");
                let (mut tx, mut rx) = connection.open_bi().await?;
                tx.write_all(b"x").await?;
                tx.finish()?;
                let mut payload = [0];
                rx.read_exact(&mut payload).await?;
                assert_eq!(&payload, b"x");
                anyhow::Ok((connection, path))
            };
            tokio::time::timeout(Duration::from_secs(8), async {
                tokio::try_join!(accept, send)
            })
            .await
            .with_context(|| format!("timed out exchanging data over {kind}"))??;
        }
        registration.abort();
        server.abort();
        Ok(())
    }

    #[tokio::test]
    async fn only_direct_candidate_can_handshake_after_probe_timeout() -> Result<()> {
        let host = Identity::generate();
        let client = Identity::generate();
        let endpoint = sra_transport::listen((Ipv4Addr::LOCALHOST, 0).into(), &host)?;
        let addresses = Addresses {
            direct: vec![endpoint.local_addr()?],
            ..Addresses::default()
        };
        let accept = async {
            let incoming = endpoint
                .accept()
                .await
                .context("missing incoming connection")?;
            tokio::time::sleep(PROBE + Duration::from_millis(100)).await;
            anyhow::Ok(incoming.await?)
        };
        let (_, (_, path)) = tokio::time::timeout(Duration::from_secs(5), async {
            tokio::try_join!(accept, connect(&addresses, None, &client, host.id(), false))
        })
        .await??;
        assert_eq!(path.kind, "direct");
        assert_eq!(path.peer_endpoint, Some(endpoint.local_addr()?));
        Ok(())
    }

    #[tokio::test]
    async fn sole_automatic_route_can_handshake_after_probe_timeout() -> Result<()> {
        let host = Identity::generate();
        let client = Identity::generate();
        let endpoint = sra_transport::listen((Ipv4Addr::LOCALHOST, 0).into(), &host)?;
        let address = endpoint.local_addr()?;
        let SocketAddr::V4(tailscale) = address else {
            anyhow::bail!("expected an IPv4 loopback listener");
        };
        for (lan, tailscale, kind) in [
            (None, None, "direct"),
            (Some(address), None, "lan"),
            (None, Some(tailscale), "tailscale"),
        ] {
            let addresses = Addresses {
                lan,
                direct: vec![address],
                tailscale,
                no_relay: true,
                ..Addresses::default()
            };
            let accept = async {
                let incoming = endpoint
                    .accept()
                    .await
                    .context("missing incoming connection")?;
                tokio::time::sleep(PROBE + Duration::from_millis(100)).await;
                anyhow::Ok(incoming.await?)
            };
            let (_, (_, path)) = tokio::time::timeout(Duration::from_secs(5), async {
                tokio::try_join!(accept, connect(&addresses, None, &client, host.id(), false))
            })
            .await??;
            assert_eq!(path.kind, kind);
        }
        Ok(())
    }

    #[tokio::test]
    async fn unanswered_automatic_direct_candidate_yields_to_tailscale() -> Result<()> {
        let silent = std::net::UdpSocket::bind((Ipv4Addr::LOCALHOST, 0))?;
        let host = Identity::generate();
        let client = Identity::generate();
        let endpoint = sra_transport::listen((Ipv4Addr::LOCALHOST, 0).into(), &host)?;
        let SocketAddr::V4(address) = endpoint.local_addr()? else {
            anyhow::bail!("expected an IPv4 loopback listener");
        };
        let addresses = Addresses {
            direct: vec![silent.local_addr()?],
            tailscale: Some(address),
            no_relay: true,
            ..Addresses::default()
        };
        let accept = async {
            anyhow::Ok(
                endpoint
                    .accept()
                    .await
                    .context("missing incoming connection")?
                    .await?,
            )
        };
        let (_, (_, path)) = tokio::time::timeout(Duration::from_secs(5), async {
            tokio::try_join!(accept, connect(&addresses, None, &client, host.id(), false))
        })
        .await??;
        assert_eq!(path.kind, "tailscale");
        Ok(())
    }

    #[tokio::test]
    async fn saved_endpoint_cannot_connect_to_a_different_device() -> Result<()> {
        let paired_host = Identity::generate();
        let client = Identity::generate();
        let replacement =
            sra_transport::listen((Ipv4Addr::LOCALHOST, 0).into(), &Identity::generate())?;
        let addresses = Addresses {
            direct: vec![replacement.local_addr()?],
            ..Addresses::default()
        };
        let accept = async {
            replacement
                .accept()
                .await
                .expect("connection reached wrong Host")
                .await
        };
        let (incoming, result) = tokio::time::timeout(Duration::from_secs(5), async {
            tokio::join!(
                accept,
                connect(&addresses, None, &client, paired_host.id(), false)
            )
        })
        .await?;
        assert!(incoming.is_err());
        assert!(result.is_err());
        Ok(())
    }

    #[tokio::test]
    async fn tailscale_candidate_follows_lan_without_a_relay() -> Result<()> {
        let host = Identity::generate();
        let client = Identity::generate();
        let endpoint = sra_transport::listen((Ipv4Addr::LOCALHOST, 0).into(), &host)?;
        let lan = sra_transport::listen((Ipv4Addr::LOCALHOST, 0).into(), &Identity::generate())?;
        let SocketAddr::V4(address) = endpoint.local_addr()? else {
            anyhow::bail!("expected an IPv4 loopback listener");
        };
        let addresses = Addresses {
            lan: Some(lan.local_addr()?),
            tailscale: Some(address),
            ..Addresses::default()
        };
        let accept = async {
            anyhow::Ok(
                endpoint
                    .accept()
                    .await
                    .context("missing incoming connection")?
                    .await?,
            )
        };
        let (_, (_, path)) = tokio::time::timeout(Duration::from_secs(5), async {
            tokio::try_join!(accept, connect(&addresses, None, &client, host.id(), false))
        })
        .await??;
        assert_eq!(path.kind, "tailscale");
        assert!(path.relay.is_none());
        Ok(())
    }
}
