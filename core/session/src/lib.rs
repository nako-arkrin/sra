mod auth;
mod files;
mod host;
mod trust;

use std::future::Future;
use std::net::SocketAddr;
use std::pin::Pin;
use std::sync::Arc;
use std::time::Duration;

use anyhow::{Result, ensure};
use sra_protocol::{
    AppList, AudioBlock, Body, CapabilitiesExchange, Capability, SessionId, SessionOpen,
    SessionResume,
};
use sra_security::{DeviceId, Identity};
use sra_transport::Channels;

pub use files::{MAX_FILE_CHUNK, MAX_FILE_SIZE, sanitize_filename};
pub use host::{Host, HostSessionPhase};
pub use trust::Trust;

pub const RECONNECT_GRACE: Duration = Duration::from_secs(30);
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(90);
const PRE_AUTH_TIMEOUT: Duration = Duration::from_secs(5);
const PAIRING_TIMEOUT: Duration = Duration::from_secs(30);
const NOT_PAIRED_CLOSE_CODE: u32 = 1;
const HOST_BUSY_CLOSE_CODE: u32 = 2;

#[derive(Debug)]
pub struct NotPaired;

impl std::fmt::Display for NotPaired {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("connection requires existing paired trust")
    }
}

impl std::error::Error for NotPaired {}

#[derive(Debug)]
pub struct HostBusy;

impl std::fmt::Display for HostBusy {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("host already in use")
    }
}

impl std::error::Error for HostBusy {}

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

pub struct AudioReceiver(quinn::Connection);

impl AudioReceiver {
    pub async fn receive(&self) -> Result<Option<AudioBlock>> {
        Ok(sra_protocol::decode_audio(&self.0.read_datagram().await?))
    }
}

const DEFAULT_CLIENT_CAPABILITIES: &[Capability] = &[
    Capability::Qoi,
    Capability::Lz4,
    Capability::Zstd,
    Capability::Input,
    Capability::Clipboard,
    Capability::WindowContext,
    Capability::Audio,
    Capability::Files,
];
impl Client {
    /// Fetch a policy-filtered app list without pairing or negotiating streaming, input, or clipboard.
    pub async fn catalog(
        endpoint: &quinn::Endpoint,
        address: SocketAddr,
        host: DeviceId,
        identity: &Identity,
        trust: &Trust,
    ) -> Result<AppList> {
        if !trust.knows(&host) {
            return Err(NotPaired.into());
        }
        tokio::time::timeout(PRE_AUTH_TIMEOUT, async {
            let (connection, mut channels) =
                authenticated_channels(endpoint, address, host, identity, trust, None).await?;
            exchange(&mut channels, &[]).await?;
            channels
                .control
                .tx
                .send(Body::AppList(AppList::default()))
                .await?;
            let response = channels.control.rx.receive().await;
            let revoked = remote_revoked_trust(&connection);
            connection.close(0u32.into(), b"catalog complete");
            ensure!(!revoked && trust.knows(&host), NotPaired);
            let Body::AppList(list) = response? else {
                anyhow::bail!("expected catalog response");
            };
            ensure!(list.response, "expected catalog response");
            Ok(list)
        })
        .await?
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
        Self::connect_with_capabilities(
            endpoint,
            address,
            host,
            identity,
            trust,
            approval,
            resume,
            DEFAULT_CLIENT_CAPABILITIES,
        )
        .await
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn connect_with_capabilities(
        endpoint: &quinn::Endpoint,
        address: SocketAddr,
        host: DeviceId,
        identity: &Identity,
        trust: &Trust,
        approval: Approval,
        resume: Option<SessionId>,
        capabilities: &[Capability],
    ) -> Result<Self> {
        Self::connect_at(
            endpoint,
            address,
            host,
            identity,
            trust,
            Some(approval),
            resume,
            capabilities,
        )
        .await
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
        Self::connect_trusted_with_capabilities(
            endpoint,
            address,
            host,
            identity,
            trust,
            resume,
            DEFAULT_CLIENT_CAPABILITIES,
        )
        .await
    }

    pub async fn connect_trusted_with_capabilities(
        endpoint: &quinn::Endpoint,
        address: SocketAddr,
        host: DeviceId,
        identity: &Identity,
        trust: &Trust,
        resume: Option<SessionId>,
        capabilities: &[Capability],
    ) -> Result<Self> {
        Self::connect_at(
            endpoint,
            address,
            host,
            identity,
            trust,
            None,
            resume,
            capabilities,
        )
        .await
    }

    #[allow(clippy::too_many_arguments)]
    async fn connect_at(
        endpoint: &quinn::Endpoint,
        address: SocketAddr,
        host: DeviceId,
        identity: &Identity,
        trust: &Trust,
        approval: Option<Approval>,
        resume: Option<SessionId>,
        capabilities: &[Capability],
    ) -> Result<Self> {
        let open = async { Ok((sra_transport::connect(endpoint, address, host).await?, ())) };
        Ok(
            Self::connect_via(host, identity, trust, approval, resume, capabilities, open)
                .await?
                .0,
        )
    }

    /// Choose a pinned QUIC route before starting a single SRA authentication exchange.
    pub async fn connect_via<T>(
        host: DeviceId,
        identity: &Identity,
        trust: &Trust,
        approval: Option<Approval>,
        resume: Option<SessionId>,
        capabilities: &[Capability],
        route: impl Future<Output = Result<(quinn::Connection, T)>>,
    ) -> Result<(Self, T)> {
        let epoch = trust.epoch();
        let approval = if resume.is_some() { None } else { approval };
        let known_only = approval.is_none();
        if known_only && !trust.knows(&host) {
            return Err(NotPaired.into());
        }
        tokio::time::timeout(HANDSHAKE_TIMEOUT, async {
            let (connection, route) = route.await?;
            let mut channels = Channels::establish(&connection, false).await?;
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
            let negotiated = exchange(&mut channels, capabilities).await?;
            let request = if let Some(session) = resume {
                Body::SessionResume(SessionResume {
                    session: Some(session),
                })
            } else {
                Body::SessionOpen(SessionOpen::default())
            };
            channels.control.tx.send(request).await?;
            let response = channels.control.rx.receive().await;
            if response.is_err()
                && matches!(
                    connection.close_reason(),
                    Some(quinn::ConnectionError::ApplicationClosed(close))
                        if close.error_code == HOST_BUSY_CLOSE_CODE.into()
                )
            {
                return Err(HostBusy.into());
            }
            let Body::SessionOpen(open) = response? else {
                anyhow::bail!("session open or resume rejected")
            };
            let session = open
                .session
                .filter(|id| id.value.len() == 32)
                .ok_or_else(|| anyhow::anyhow!("missing session ID"))?;
            Ok((
                Self {
                    connection,
                    channels,
                    session,
                    negotiated,
                },
                route,
            ))
        })
        .await?
    }

    pub fn close(&self) {
        self.connection.close(0u32.into(), b"client closed");
    }

    pub fn rtt(&self) -> Duration {
        self.connection.rtt()
    }

    pub fn rtt_sampler(&self) -> impl Fn() -> Duration + use<> {
        let connection = self.connection.clone();
        move || connection.rtt()
    }

    pub fn audio_receiver(&self) -> AudioReceiver {
        AudioReceiver(self.connection.clone())
    }
}

async fn authenticated_channels(
    endpoint: &quinn::Endpoint,
    address: SocketAddr,
    host: DeviceId,
    identity: &Identity,
    trust: &Trust,
    approval: Option<Approval>,
) -> Result<(quinn::Connection, Channels)> {
    let epoch = trust.epoch();
    let known_only = approval.is_none();
    let connection = sra_transport::connect(endpoint, address, host).await?;
    let mut channels = Channels::establish(&connection, false).await?;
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
    if known_only && auth.is_err() && remote_revoked_trust(&connection) {
        return Err(NotPaired.into());
    }
    auth?;
    Ok((connection, channels))
}

fn remote_revoked_trust(connection: &quinn::Connection) -> bool {
    matches!(
        connection.close_reason(),
        Some(quinn::ConnectionError::ApplicationClosed(close))
            if close.error_code == NOT_PAIRED_CLOSE_CODE.into()
    )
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
