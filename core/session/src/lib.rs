mod auth;
mod host;
mod trust;

use std::future::Future;
use std::net::SocketAddr;
use std::pin::Pin;
use std::sync::Arc;
use std::time::Duration;

use anyhow::{Result, ensure};
use sra_protocol::{Body, CapabilitiesExchange, Capability, SessionId, SessionOpen, SessionResume};
use sra_security::{DeviceId, Identity};
use sra_transport::Channels;

pub use host::Host;
pub use trust::Trust;

pub const RECONNECT_GRACE: Duration = Duration::from_secs(30);
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(90);
const PRE_AUTH_TIMEOUT: Duration = Duration::from_secs(5);
const PAIRING_TIMEOUT: Duration = Duration::from_secs(30);
const NOT_PAIRED_CLOSE_CODE: u32 = 1;

#[derive(Debug)]
pub struct NotPaired;

impl std::fmt::Display for NotPaired {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("connection requires existing paired trust")
    }
}

impl std::error::Error for NotPaired {}

pub struct ApprovalRequest {
    pub peer: DeviceId,
    pub code: u32,
    attempt: trust::PairingAttempt,
}

impl ApprovalRequest {
    pub fn is_current(&self) -> bool {
        self.attempt.is_current()
    }
}

pub type Approval =
    Arc<dyn Fn(ApprovalRequest) -> Pin<Box<dyn Future<Output = bool> + Send>> + Send + Sync>;

pub struct Client {
    connection: quinn::Connection,
    pub channels: Channels,
    pub session: SessionId,
    pub negotiated: CapabilitiesExchange,
}

enum ConnectionMode {
    Pair(Approval),
    Trusted(Option<SessionId>),
    Catalog,
}

impl Client {
    /// Fetch a policy-filtered app list without pairing or negotiating streaming, input, or clipboard.
    pub async fn catalog(
        endpoint: &quinn::Endpoint,
        address: SocketAddr,
        host: DeviceId,
        identity: &Identity,
        trust: &Trust,
    ) -> Result<sra_protocol::AppList> {
        if !trust.knows(&host) {
            return Err(NotPaired.into());
        }
        let mut client = Self::connect_inner(
            endpoint,
            address,
            host,
            identity,
            trust,
            ConnectionMode::Catalog,
        )
        .await?;
        let result = async {
            let control = &mut client.channels.control;
            control
                .tx
                .send(Body::AppList(sra_protocol::AppList::default()))
                .await?;
            loop {
                if let Body::AppList(list) = control.rx.receive().await?
                    && list.response
                {
                    return Ok(list);
                }
            }
        }
        .await;
        client.close();
        result
    }

    pub async fn connect(
        endpoint: &quinn::Endpoint,
        address: SocketAddr,
        host: DeviceId,
        identity: &Identity,
        trust: &Trust,
        approval: Approval,
        resume: Option<SessionId>,
    ) -> Result<Self> {
        if resume.is_some() {
            Self::connect_trusted(endpoint, address, host, identity, trust, resume).await
        } else {
            Self::connect_inner(
                endpoint,
                address,
                host,
                identity,
                trust,
                ConnectionMode::Pair(approval),
            )
            .await
        }
    }

    /// Open or resume a session without prompting for pairing on either side.
    pub async fn connect_trusted(
        endpoint: &quinn::Endpoint,
        address: SocketAddr,
        host: DeviceId,
        identity: &Identity,
        trust: &Trust,
        resume: Option<SessionId>,
    ) -> Result<Self> {
        if !trust.knows(&host) {
            return Err(NotPaired.into());
        }
        Self::connect_inner(
            endpoint,
            address,
            host,
            identity,
            trust,
            ConnectionMode::Trusted(resume),
        )
        .await
    }

    async fn connect_inner(
        endpoint: &quinn::Endpoint,
        address: SocketAddr,
        host: DeviceId,
        identity: &Identity,
        trust: &Trust,
        mode: ConnectionMode,
    ) -> Result<Self> {
        let epoch = trust.epoch();
        tokio::time::timeout(HANDSHAKE_TIMEOUT, async {
            let connection = sra_transport::connect(endpoint, address, host).await?;
            let mut channels = Channels::establish(&connection, false).await?;
            let catalog_only = matches!(mode, ConnectionMode::Catalog);
            let (approval, known_only, resume) = match mode {
                ConnectionMode::Pair(approval) => (Some(approval), false, None),
                ConnectionMode::Trusted(resume) => (None, true, resume),
                ConnectionMode::Catalog => (None, true, None),
            };
            let auth = auth::authenticate(
                &mut channels.control,
                identity,
                trust,
                Some(host),
                &connection,
                approval,
                epoch,
            )
            .await;
            if known_only
                && auth.is_err()
                && matches!(
                    connection.close_reason(),
                    Some(quinn::ConnectionError::ApplicationClosed(close))
                        if close.error_code == NOT_PAIRED_CLOSE_CODE.into()
                )
            {
                return Err(NotPaired.into());
            }
            auth?;
            let support: &[Capability] = if catalog_only {
                &[]
            } else {
                &[
                    Capability::Qoi,
                    Capability::Lz4,
                    Capability::Zstd,
                    Capability::Input,
                    Capability::Clipboard,
                ]
            };
            let negotiated = exchange(&mut channels, support).await?;
            let request = if let Some(session) = resume {
                Body::SessionResume(SessionResume {
                    session: Some(session),
                })
            } else {
                Body::SessionOpen(SessionOpen::default())
            };
            channels.control.tx.send(request).await?;
            let Body::SessionOpen(open) = channels.control.rx.receive().await? else {
                anyhow::bail!("session open or resume rejected")
            };
            let session = open
                .session
                .filter(|id| id.value.len() == 32)
                .ok_or_else(|| anyhow::anyhow!("missing session ID"))?;
            Ok(Self {
                connection,
                channels,
                session,
                negotiated,
            })
        })
        .await?
    }

    pub fn close(&self) {
        self.connection.close(0u32.into(), b"client closed");
    }
}

async fn exchange(channels: &mut Channels, support: &[Capability]) -> Result<CapabilitiesExchange> {
    let local = sra_protocol::capabilities(support);
    channels
        .control
        .tx
        .send(Body::CapabilitiesExchange(local.clone()))
        .await?;
    let Body::CapabilitiesExchange(peer) = channels.control.rx.receive().await? else {
        anyhow::bail!("expected capabilities")
    };
    Ok(sra_protocol::negotiate(&local, &peer)?)
}

fn valid_clipboard(value: &sra_protocol::ClipboardSync) -> Result<()> {
    ensure!(
        value.mime == "text/plain" && value.data.len() <= 1024 * 1024,
        "only bounded plain-text clipboard data is supported"
    );
    std::str::from_utf8(&value.data)?;
    Ok(())
}
