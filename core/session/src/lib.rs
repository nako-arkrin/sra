mod auth;
mod host;

use std::future::Future;
use std::net::SocketAddr;
use std::path::PathBuf;
use std::pin::Pin;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use anyhow::{Result, ensure};
use sra_protocol::{Body, CapabilitiesExchange, Capability, SessionId, SessionOpen, SessionResume};
use sra_security::{Allowlist, DeviceId, Identity};
use sra_transport::Channels;

pub use host::Host;

pub const RECONNECT_GRACE: Duration = Duration::from_secs(30);
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(90);
const PRE_AUTH_TIMEOUT: Duration = Duration::from_secs(5);
const PAIRING_TIMEOUT: Duration = Duration::from_secs(30);

#[derive(Clone)]
pub struct Trust(Arc<TrustStore>);

struct TrustStore {
    allowlist: Mutex<Allowlist>,
    path: Option<PathBuf>,
}

impl Default for Trust {
    fn default() -> Self {
        Self(Arc::new(TrustStore {
            allowlist: Mutex::new(Allowlist::default()),
            path: None,
        }))
    }
}

impl Trust {
    pub fn load(path: PathBuf) -> Result<Self> {
        Ok(Self(Arc::new(TrustStore {
            allowlist: Mutex::new(Allowlist::load(&path)?),
            path: Some(path),
        })))
    }

    fn contains(&self, key: &[u8; 32]) -> bool {
        self.0.allowlist.lock().unwrap().contains(key)
    }

    fn approve(&self, key: [u8; 32]) -> Result<()> {
        let mut list = self.0.allowlist.lock().unwrap();
        list.approve(key);
        if let Some(path) = &self.0.path
            && let Err(error) = list.save(path)
        {
            list.revoke(&sra_security::device_id(&key));
            return Err(error.into());
        }
        Ok(())
    }

    pub fn revoke(&self, peer: &DeviceId) -> Result<()> {
        let mut list = self.0.allowlist.lock().unwrap();
        list.revoke(peer);
        if let Some(path) = &self.0.path {
            list.save(path)?;
        }
        Ok(())
    }

    fn knows(&self, peer: &DeviceId) -> bool {
        self.0.allowlist.lock().unwrap().knows(peer)
    }
}

pub struct ApprovalRequest {
    pub peer: DeviceId,
    pub code: u32,
}

pub type Approval =
    Arc<dyn Fn(ApprovalRequest) -> Pin<Box<dyn Future<Output = bool> + Send>> + Send + Sync>;

pub struct Client {
    connection: quinn::Connection,
    pub channels: Channels,
    pub session: SessionId,
    pub negotiated: CapabilitiesExchange,
}

impl Client {
    pub async fn connect(
        endpoint: &quinn::Endpoint,
        address: SocketAddr,
        host: DeviceId,
        identity: &Identity,
        trust: &Trust,
        approval: Approval,
        resume: Option<SessionId>,
    ) -> Result<Self> {
        tokio::time::timeout(HANDSHAKE_TIMEOUT, async {
            let connection = sra_transport::connect(endpoint, address, host).await?;
            let mut channels = Channels::establish(&connection, false).await?;
            auth::authenticate(
                &mut channels.control,
                identity,
                trust,
                Some(host),
                &sra_transport::binding(&connection)?,
                approval,
                resume.is_some(),
            )
            .await?;
            let negotiated = exchange(
                &mut channels,
                &[
                    Capability::Qoi,
                    Capability::Lz4,
                    Capability::Zstd,
                    Capability::Input,
                    Capability::Clipboard,
                ],
            )
            .await?;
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
