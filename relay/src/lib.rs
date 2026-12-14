use std::collections::{HashMap, HashSet};
use std::net::{Ipv4Addr, SocketAddr};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use anyhow::{Context, Result, ensure};
use quinn::{Connection, Endpoint, RecvStream, SendStream};
use sra_security::{DeviceId, Identity, device_id, verify};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::UdpSocket;
use tokio::sync::{Semaphore, watch};
use tokio::task::{JoinHandle, JoinSet};
use tokio::time::Instant;

const REGISTER: u8 = 1;
const ROUTE: u8 = 2;
const READY: u8 = 1;
const HANDSHAKE: Duration = Duration::from_secs(3);
const MAX_PENDING: usize = 16;
const MAX_ACTIVE: usize = 128;
const MAX_PACKET: usize = 65_507;

#[derive(Clone, Copy, PartialEq, Eq)]
pub struct Relay {
    pub address: SocketAddr,
    pub id: DeviceId,
}

fn proof(connection: &Connection, request: &[u8; 33]) -> Result<Vec<u8>> {
    let mut binding = [0; 32];
    connection
        .export_keying_material(&mut binding, b"EXPORTER-sra-relay-v1", b"")
        .map_err(|_| anyhow::anyhow!("could not bind relay proof to TLS"))?;
    Ok([b"sra/relay/v1".as_slice(), &binding, request].concat())
}

impl Relay {
    async fn open(
        self,
        identity: &Identity,
        request: [u8; 33],
    ) -> Result<(Endpoint, Connection, SendStream, RecvStream)> {
        tokio::time::timeout(HANDSHAKE, async {
            let bind = if self.address.is_ipv4() {
                "0.0.0.0:0"
            } else {
                "[::]:0"
            };
            let endpoint = sra_transport::client(bind.parse()?)?;
            let connection = sra_transport::connect(&endpoint, self.address, self.id).await?;
            let (mut tx, mut rx) = connection.open_bi().await?;
            let signature = identity.sign(&proof(&connection, &request)?);
            tx.write_all(&[request.as_slice(), &identity.public_key(), &signature].concat())
                .await?;
            ensure!(rx.read_u8().await? == READY, "relay rejected request");
            Ok((endpoint, connection, tx, rx))
        })
        .await
        .context("relay handshake timed out")?
    }

    /// Register a Host and bridge each route to its existing SRA endpoint.
    pub async fn register(
        self,
        identity: &Identity,
        local: SocketAddr,
        bridges: &Bridges,
    ) -> Result<()> {
        let mut request = [0; 33];
        request[0] = REGISTER;
        let (_endpoint, connection, _tx, _rx) = self.open(identity, request).await?;
        let mut routes = JoinSet::new();
        loop {
            tokio::select! {
                route = connection.accept_bi() => {
                    let (tx, rx) = route?;
                    let bridges = bridges.clone();
                    routes.spawn(async move {
                        let socket = bridge_socket(local).await?;
                        let _lifetime = bridges.track(socket.local_addr()?);
                        pump(socket, tx, rx).await
                    });
                }
                _ = routes.join_next(), if !routes.is_empty() => {}
            }
        }
    }

    /// Create a loopback route for an end-to-end QUIC client endpoint.
    pub async fn route(
        self,
        identity: &Identity,
        host: DeviceId,
        local: SocketAddr,
    ) -> Result<Route> {
        let mut request = [0; 33];
        request[0] = ROUTE;
        request[1..].copy_from_slice(&host);
        let (endpoint, connection, tx, rx) = self.open(identity, request).await?;
        let socket = bridge_socket(local).await?;
        Ok(Route {
            address: socket.local_addr()?,
            task: tokio::spawn(async move {
                let (_endpoint, _connection) = (endpoint, connection);
                let _ = pump(socket, tx, rx).await;
            }),
        })
    }
}

pub struct Route {
    pub address: SocketAddr,
    task: JoinHandle<()>,
}

impl Drop for Route {
    fn drop(&mut self) {
        self.task.abort();
    }
}

impl Route {
    pub async fn closed(&mut self) {
        let _ = (&mut self.task).await;
    }
}

#[derive(Clone, Default)]
pub struct Bridges(Arc<Mutex<HashMap<SocketAddr, watch::Receiver<()>>>>);

impl Bridges {
    pub fn watch(&self, address: SocketAddr) -> Option<watch::Receiver<()>> {
        self.0.lock().unwrap().get(&address).cloned()
    }

    fn track(&self, address: SocketAddr) -> BridgeLifetime {
        let (alive, watch) = watch::channel(());
        self.0.lock().unwrap().insert(address, watch);
        BridgeLifetime {
            address,
            bridges: self.clone(),
            _alive: alive,
        }
    }
}

struct BridgeLifetime {
    address: SocketAddr,
    bridges: Bridges,
    _alive: watch::Sender<()>,
}

impl Drop for BridgeLifetime {
    fn drop(&mut self) {
        self.bridges.0.lock().unwrap().remove(&self.address);
    }
}

async fn bridge_socket(local: SocketAddr) -> Result<UdpSocket> {
    ensure!(
        local.ip().is_loopback(),
        "relay bridge requires a loopback target"
    );
    let socket = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await?;
    socket.connect(local).await?;
    Ok(socket)
}

async fn pump(socket: UdpSocket, mut tx: SendStream, mut rx: RecvStream) -> Result<()> {
    tokio::select! {
        result = async {
            let mut packet = vec![0; MAX_PACKET];
            loop {
                let count = socket.recv(&mut packet).await?;
                if count > 0 {
                    tx.write_u16(count as u16).await?;
                    tx.write_all(&packet[..count]).await?;
                }
            }
        } => result,
        result = async {
            let mut packet = vec![0; MAX_PACKET];
            loop {
                let count = usize::from(rx.read_u16().await?);
                ensure!((1..=MAX_PACKET).contains(&count), "invalid relayed packet length");
                AsyncReadExt::read_exact(&mut rx, &mut packet[..count]).await?;
                socket.send(&packet[..count]).await?;
            }
        } => result,
    }
}

type Hosts = Arc<Mutex<HashMap<DeviceId, Connection>>>;

struct Registration {
    hosts: Hosts,
    id: DeviceId,
}

impl Drop for Registration {
    fn drop(&mut self) {
        self.hosts.lock().unwrap().remove(&self.id);
    }
}

/// Serve opaque routes for operator-authorized device IDs, independent of SRA pairing.
pub async fn serve(endpoint: Endpoint, allowed: HashSet<DeviceId>) {
    serve_with_limits(endpoint, allowed, MAX_PENDING, MAX_ACTIVE).await;
}

async fn serve_with_limits(
    endpoint: Endpoint,
    allowed: HashSet<DeviceId>,
    max_pending: usize,
    max_active: usize,
) {
    let allowed = Arc::new(allowed);
    let hosts = Hosts::default();
    let pending = Arc::new(Semaphore::new(max_pending));
    let active = Arc::new(Semaphore::new(max_active));
    let mut connections = JoinSet::new();
    loop {
        tokio::select! {
            incoming = endpoint.accept() => {
                let Some(incoming) = incoming else { break; };
                let Ok(permit) = pending.clone().try_acquire_owned() else {
                    incoming.refuse();
                    continue;
                };
                let hosts = hosts.clone();
                let allowed = allowed.clone();
                let active = active.clone();
                let deadline = Instant::now() + HANDSHAKE;
                connections.spawn(async move {
                    let connection = tokio::time::timeout_at(deadline, incoming).await??;
                    let result = async {
                        let (id, request, tx, rx) =
                            tokio::time::timeout_at(deadline, authenticate(&connection, &allowed))
                                .await??;
                        let _active = active.try_acquire()?;
                        drop(permit);
                        serve_connection(&connection, hosts, id, request, tx, rx).await
                    }.await;
                    connection.close(0u32.into(), b"relay request ended");
                    result
                });
            }
            _ = connections.join_next(), if !connections.is_empty() => {}
        }
    }
}

async fn authenticate(
    connection: &Connection,
    allowed: &HashSet<DeviceId>,
) -> Result<(DeviceId, [u8; 33], SendStream, RecvStream)> {
    let (tx, mut rx) = connection.accept_bi().await?;
    let mut request = [0; 33];
    let mut key = [0; 32];
    let mut signature = [0; 64];
    rx.read_exact(&mut request).await?;
    rx.read_exact(&mut key).await?;
    rx.read_exact(&mut signature).await?;
    let id = device_id(&key);
    ensure!(
        allowed.contains(&id),
        "device is not authorized by the relay operator"
    );
    verify(&key, &proof(connection, &request)?, &signature)?;
    Ok((id, request, tx, rx))
}

async fn serve_connection(
    connection: &Connection,
    hosts: Hosts,
    id: DeviceId,
    request: [u8; 33],
    mut tx: SendStream,
    mut rx: RecvStream,
) -> Result<()> {
    let target: DeviceId = request[1..].try_into()?;
    match request[0] {
        REGISTER if target == [0; 32] => {
            let registration = {
                let mut registered = hosts.lock().unwrap();
                ensure!(!registered.contains_key(&id), "host is already registered");
                registered.insert(id, connection.clone());
                Registration {
                    hosts: hosts.clone(),
                    id,
                }
            };
            tx.write_u8(READY).await?;
            connection.closed().await;
            drop(registration);
        }
        ROUTE if target != id => {
            let host = hosts
                .lock()
                .unwrap()
                .get(&target)
                .cloned()
                .context("host is not registered")?;
            let (mut host_tx, mut host_rx) =
                tokio::time::timeout(HANDSHAKE, host.open_bi()).await??;
            tx.write_u8(READY).await?;
            tokio::select! {
                result = tokio::io::copy(&mut rx, &mut host_tx) => { result?; }
                result = tokio::io::copy(&mut host_rx, &mut tx) => { result?; }
            }
        }
        _ => anyhow::bail!("invalid relay request"),
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn pending_handshakes_do_not_use_authenticated_slots() -> Result<()> {
        let local = (Ipv4Addr::LOCALHOST, 0).into();
        let relay_key = Identity::generate();
        let host = Identity::generate();
        let other = Identity::generate();
        let server = sra_transport::listen(local, &relay_key)?;
        let relay = Relay {
            address: server.local_addr()?,
            id: relay_key.id(),
        };
        let server = tokio::spawn(serve_with_limits(
            server,
            [host.id(), other.id()].into(),
            2,
            1,
        ));
        let endpoint = sra_transport::client(local)?;
        let connect = || sra_transport::connect(&endpoint, relay.address, relay.id);
        let mut request = [0; 33];
        request[0] = REGISTER;

        let pending = connect().await?;
        let (_registered_endpoint, registered, _tx, _rx) = relay.open(&host, request).await?;
        assert!(relay.open(&other, request).await.is_err());

        let second_pending = connect().await?;
        assert!(tokio::time::timeout(HANDSHAKE, connect()).await?.is_err());
        tokio::time::timeout(HANDSHAKE * 2, async {
            pending.closed().await;
            second_pending.closed().await;
        })
        .await?;
        assert!(registered.close_reason().is_none());
        server.abort();
        Ok(())
    }
}
