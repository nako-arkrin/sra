use std::net::{Ipv4Addr, Ipv6Addr, SocketAddr};
use std::time::Duration;

use anyhow::{Context, Result};
use serde::Deserialize;
use sra_relay::{Relay, Route};
use sra_security::{DeviceId, Identity};

const PROBE: Duration = Duration::from_millis(750);
const RELAY_PROBE: Duration = Duration::from_secs(3);
pub(crate) const MAX_DIRECT_ADDRESSES: usize = 4;

#[derive(Deserialize, Default)]
#[serde(default, deny_unknown_fields)]
pub(crate) struct Addresses {
    pub lan: Option<SocketAddr>,
    pub direct: Vec<SocketAddr>,
}

pub(crate) struct Path {
    pub kind: &'static str,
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

pub(crate) async fn connect(
    addresses: &Addresses,
    relay: Option<Relay>,
    identity: &Identity,
    host: DeviceId,
) -> Result<(quinn::Connection, Path)> {
    let mut last_error = None;
    let lan = addresses.lan.map(|address| ("lan", address));
    let direct = addresses
        .direct
        .iter()
        .copied()
        .filter(|address| Some(*address) != addresses.lan)
        .map(|address| ("direct", address));
    for (kind, address) in lan.into_iter().chain(direct) {
        let result = async {
            let bind = if address.is_ipv4() {
                (Ipv4Addr::UNSPECIFIED, 0).into()
            } else {
                (Ipv6Addr::UNSPECIFIED, 0).into()
            };
            let endpoint = sra_transport::client(bind)?;
            let connection =
                tokio::time::timeout(PROBE, sra_transport::connect(&endpoint, address, host))
                    .await
                    .context("direct connection timed out")??;
            Ok((
                connection,
                Path {
                    kind,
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
        let connection = tokio::time::timeout(
            RELAY_PROBE,
            sra_transport::connect(&endpoint, route.address, host),
        )
        .await
        .context("end-to-end relay connection timed out")??;
        return Ok((
            connection,
            Path {
                kind: "relay",
                relay: Some(route),
                _endpoint: endpoint,
            },
        ));
    }
    Err(last_error.unwrap_or_else(|| anyhow::anyhow!("no connection path configured")))
}
