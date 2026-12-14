use std::net::{IpAddr, SocketAddr};
use std::time::{Duration, Instant};

use anyhow::{Result, anyhow};
use mdns_sd::{IfKind, Receiver, ServiceDaemon, ServiceEvent, ServiceInfo};
use sra_security::DeviceId;

pub const SERVICE: &str = "_sra._udp.local.";

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Peer {
    pub id: DeviceId,
    pub name: String,
    pub address: SocketAddr,
}

pub struct Discovery {
    daemon: ServiceDaemon,
}

impl Discovery {
    pub fn new() -> Result<Self> {
        Ok(Self {
            daemon: ServiceDaemon::new()?,
        })
    }

    pub fn ipv4() -> Result<Self> {
        let discovery = Self::new()?;
        discovery.daemon.disable_interface(IfKind::IPv6)?;
        Ok(discovery)
    }

    pub fn advertise(
        &self,
        id: DeviceId,
        name: &str,
        port: u16,
        addresses: &[IpAddr],
    ) -> Result<()> {
        let id = encode_id(id);
        let properties = [("id", id.as_str()), ("name", name)];
        let instance = format!("sra-{}", &id[..32]);
        let hostname = format!("{instance}.local.");
        let mut service = ServiceInfo::new(
            SERVICE,
            &instance,
            &hostname,
            addresses,
            port,
            &properties[..],
        )?;
        if addresses.is_empty() {
            service = service.enable_addr_auto();
        }
        self.daemon.register(service)?;
        Ok(())
    }

    pub fn browse(&self) -> Result<Browser> {
        Ok(Browser {
            daemon: self.daemon.clone(),
            events: self.daemon.browse(SERVICE)?,
        })
    }
}

impl Drop for Discovery {
    fn drop(&mut self) {
        let _ = self.daemon.shutdown();
    }
}

pub struct Browser {
    daemon: ServiceDaemon,
    events: Receiver<ServiceEvent>,
}

impl Browser {
    pub fn next(&self, timeout: Duration) -> Result<Vec<Peer>> {
        let deadline = Instant::now() + timeout;
        loop {
            let event = self
                .events
                .recv_timeout(deadline.saturating_duration_since(Instant::now()))?;
            if let ServiceEvent::ServiceResolved(info) = event
                && let Some(id) = info
                    .get_property_val_str("id")
                    .and_then(|text| decode_id(text).ok())
            {
                let name = info
                    .get_property_val_str("name")
                    .unwrap_or(info.get_fullname());
                let peers: Vec<_> = info
                    .get_addresses()
                    .iter()
                    .map(|address| Peer {
                        id,
                        name: name.to_owned(),
                        address: SocketAddr::new(address.to_ip_addr(), info.get_port()),
                    })
                    .collect();
                if !peers.is_empty() {
                    return Ok(peers);
                }
            }
        }
    }
}

impl Drop for Browser {
    fn drop(&mut self) {
        let _ = self.daemon.stop_browse(SERVICE);
    }
}

fn encode_id(id: DeviceId) -> String {
    hex::encode(id)
}

fn decode_id(text: &str) -> Result<DeviceId> {
    let mut id = [0; 32];
    hex::decode_to_slice(text, &mut id)
        .map_err(|_| anyhow!("invalid device ID in DNS-SD record"))?;
    Ok(id)
}
