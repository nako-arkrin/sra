use std::net::{Ipv4Addr, Ipv6Addr, SocketAddr, SocketAddrV4};
use std::time::Duration;

use anyhow::{Context, Result};
use serde::Deserialize;
use sra_relay::{Bridges, Relay, Route};
use sra_security::{DeviceId, Identity};
use tokio::sync::watch;

const PROBE: Duration = Duration::from_millis(750);
pub(crate) const MAX_DIRECT_ADDRESSES: usize = 4;

#[derive(Deserialize, Default)]
#[serde(default, deny_unknown_fields)]
pub(crate) struct Addresses {
    pub lan: Option<SocketAddr>,
    pub direct: Vec<SocketAddr>,
    pub tailscale: Option<SocketAddrV4>,
    pub no_relay: bool,
}

pub(crate) struct Path {
    pub kind: &'static str,
    pub peer_endpoint: Option<SocketAddr>,
    pub relay: Option<Route>,
    _endpoint: quinn::Endpoint,
}

impl Path {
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
) {
    loop {
        let relay = *config.borrow_and_update();
        let register = async {
            if let Some(relay) = relay {
                loop {
                    let _ = relay.register(identity, local, bridges).await;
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

pub(crate) async fn connect(
    addresses: &Addresses,
    relay: Option<Relay>,
    identity: &Identity,
    host: DeviceId,
) -> Result<(quinn::Connection, Path)> {
    let mut last_error = None;
    let tailscale = addresses.tailscale.map(SocketAddr::V4);
    let lan = addresses
        .lan
        .filter(|address| Some(*address) != tailscale)
        .map(|address| ("lan", address));
    let direct = addresses
        .direct
        .iter()
        .copied()
        .filter(|address| Some(*address) != addresses.lan && Some(*address) != tailscale)
        .map(|address| ("direct", address));
    let candidates: Vec<_> = lan
        .into_iter()
        .chain(direct)
        .chain(tailscale.map(|address| ("tailscale", address)))
        .collect();
    let mut candidates = candidates.into_iter().peekable();
    while let Some((kind, address)) = candidates.next() {
        let has_fallback = relay.is_some() || candidates.peek().is_some();
        let result = async {
            let bind = if address.is_ipv4() {
                (Ipv4Addr::UNSPECIFIED, 0).into()
            } else {
                (Ipv6Addr::UNSPECIFIED, 0).into()
            };
            let endpoint = sra_transport::client(bind)?;
            let connect = sra_transport::connect(&endpoint, address, host);
            let connection = if has_fallback {
                tokio::time::timeout(PROBE, connect)
                    .await
                    .context("direct connection timed out")??
            } else {
                connect.await?
            };
            Ok((
                connection,
                Path {
                    kind,
                    peer_endpoint: Some(address),
                    relay: None,
                    _endpoint: endpoint,
                },
            ))
        }
        .await;
        match result {
            Ok(path) => return Ok(path),
            Err(error) => last_error = Some(error),
        }
    }
    if let Some(relay) = relay {
        let endpoint = sra_transport::client((Ipv4Addr::LOCALHOST, 0).into())?;
        let route = relay.route(identity, host, endpoint.local_addr()?).await?;
        let connection = sra_transport::connect(&endpoint, route.address, host).await?;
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
    Err(last_error.unwrap_or_else(|| anyhow::anyhow!("no connection path configured")))
}

#[cfg(test)]
mod tests {
    use super::*;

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
            tokio::try_join!(accept, connect(&addresses, None, &client, host.id()))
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
                tokio::try_join!(accept, connect(&addresses, None, &client, host.id()))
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
            tokio::try_join!(accept, connect(&addresses, None, &client, host.id()))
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
            tokio::join!(accept, connect(&addresses, None, &client, paired_host.id()))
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
            tokio::try_join!(accept, connect(&addresses, None, &client, host.id()))
        })
        .await??;
        assert_eq!(path.kind, "tailscale");
        assert!(path.relay.is_none());
        Ok(())
    }
}
