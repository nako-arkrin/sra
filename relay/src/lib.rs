use std::collections::{HashMap, HashSet};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr, UdpSocket as StdUdpSocket};
use std::sync::{Arc, Mutex, Weak};
use std::time::Duration;

use anyhow::{Context, Result, ensure};
use quinn::{Connection, Endpoint, RecvStream, SendStream};
use sra_security::{DeviceId, Identity, device_id, verify};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::UdpSocket;
use tokio::sync::{Semaphore, oneshot, watch};
use tokio::task::{JoinHandle, JoinSet};
use tokio::time::Instant;

const REGISTER: u8 = 1;
const ROUTE: u8 = 2;
const PUNCH: u8 = 3;
const PUNCH_HOST: u8 = 4;
const STREAM_ROUTE: u8 = 1;
const STREAM_PUNCH: u8 = 2;
const READY: u8 = 1;
const FRAMED_REGISTER: DeviceId = [1; 32];
const HANDSHAKE: Duration = Duration::from_secs(3);
const PUNCH_TIMEOUT: Duration = Duration::from_secs(2);
const PUNCH_INTERVAL: Duration = Duration::from_millis(50);
const BRIDGE_IDLE: Duration = Duration::from_secs(90);
const PUNCH_MARKER: &[u8] = b"SRA-PUNCH";
const ACK_MARKER: &[u8] = b"SRA-PUNCH-ACK";
const MAX_PENDING: usize = 16;
const MAX_ACTIVE: usize = 128;
const MAX_PACKET: usize = 65_507;

type PunchToken = [u8; 16];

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
    fn bind_address(self) -> SocketAddr {
        if self.address.ip().to_canonical().is_ipv4() {
            (Ipv4Addr::UNSPECIFIED, 0).into()
        } else {
            (Ipv6Addr::UNSPECIFIED, 0).into()
        }
    }

    async fn open(
        self,
        identity: &Identity,
        request: [u8; 33],
    ) -> Result<(Endpoint, Connection, SendStream, RecvStream)> {
        let endpoint = sra_transport::client(self.bind_address())?;
        let (connection, tx, rx) = self.request(&endpoint, identity, request).await?;
        Ok((endpoint, connection, tx, rx))
    }

    async fn request(
        self,
        endpoint: &Endpoint,
        identity: &Identity,
        request: [u8; 33],
    ) -> Result<(Connection, SendStream, RecvStream)> {
        tokio::time::timeout(HANDSHAKE, async {
            let address = match self.address {
                SocketAddr::V6(address) => {
                    address.ip().to_ipv4_mapped().map_or(self.address, |ip| {
                        SocketAddr::new(ip.into(), address.port())
                    })
                }
                _ => self.address,
            };
            let connection = sra_transport::connect(endpoint, address, self.id).await?;
            let (mut tx, mut rx) = connection.open_bi().await?;
            let signature = identity.sign(&proof(&connection, &request)?);
            tx.write_all(&[request.as_slice(), &identity.public_key(), &signature].concat())
                .await?;
            ensure!(rx.read_u8().await? == READY, "relay rejected request");
            Ok((connection, tx, rx))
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
        can_punch: impl Fn(DeviceId) -> bool + Send + Sync + 'static,
    ) -> Result<()> {
        let mut request = [0; 33];
        request[0] = REGISTER;
        request[1..].copy_from_slice(&FRAMED_REGISTER);
        let (framed, (_endpoint, connection, _tx, _rx)) = match self.open(identity, request).await {
            Ok(open) => (true, open),
            Err(_) => {
                request[1..].fill(0);
                (false, self.open(identity, request).await?)
            }
        };
        let can_punch = Arc::new(can_punch);
        let mut routes = JoinSet::new();
        loop {
            tokio::select! {
                route = connection.accept_bi() => {
                    let (tx, mut rx) = route?;
                    let bridges = bridges.clone();
                    let can_punch = can_punch.clone();
                    let identity = identity.clone();
                    routes.spawn(async move {
                        let kind = if framed {
                            tokio::time::timeout(HANDSHAKE, rx.read_u8()).await??
                        } else {
                            STREAM_ROUTE
                        };
                        match kind {
                            STREAM_ROUTE => {
                                let socket = bridge_socket(local).await?;
                                let _lifetime = bridges.track(socket.local_addr()?);
                                pump(socket, tx, rx).await
                            }
                            STREAM_PUNCH => self.accept_punch(
                                &identity, local, &bridges, &*can_punch, tx, rx,
                            ).await,
                            _ => anyhow::bail!("invalid relay stream kind"),
                        }
                    });
                }
                _ = routes.join_next(), if !routes.is_empty() => {}
            }
        }
    }

    async fn accept_punch(
        self,
        identity: &Identity,
        local: SocketAddr,
        bridges: &Bridges,
        can_punch: &(impl Fn(DeviceId) -> bool + Sync),
        mut tx: SendStream,
        mut rx: RecvStream,
    ) -> Result<()> {
        let (client, token) = tokio::time::timeout(HANDSHAKE, async {
            let mut client = [0; 32];
            let mut token = [0; 16];
            rx.read_exact(&mut client).await?;
            rx.read_exact(&mut token).await?;
            anyhow::Ok((client, token))
        })
        .await??;
        ensure!(
            can_punch(client),
            "client is not paired for incoming connections"
        );
        tx.write_u8(READY).await?;
        tx.finish()?;
        let mut request = [0; 33];
        request[0] = PUNCH_HOST;
        request[1..17].copy_from_slice(&token);
        let (socket, peer, _) = self.exchange(identity, request, Some(token)).await?;
        drop((tx, rx));
        punch_hole(&socket, peer, token).await?;
        let bridge = bridge_socket(local).await?;
        let lifetime = bridges.track(bridge.local_addr()?);
        bridges.spawn_punched(async move {
            let _lifetime = lifetime;
            let _ = pump_punched(socket, bridge, token).await;
        });
        Ok(())
    }

    async fn exchange(
        self,
        identity: &Identity,
        request: [u8; 33],
        token: Option<PunchToken>,
    ) -> Result<(UdpSocket, SocketAddr, PunchToken)> {
        let socket = StdUdpSocket::bind(self.bind_address())?;
        let punched = socket.try_clone()?;
        let runtime = quinn::default_runtime().context("no async runtime found")?;
        let endpoint = Endpoint::new(Default::default(), None, socket, runtime)?;
        let (connection, tx, mut rx) = self.request(&endpoint, identity, request).await?;
        let (peer, token) = tokio::time::timeout(HANDSHAKE, async {
            let peer = read_address(&mut rx).await?;
            ensure!(
                valid_punch_peer(self.address, peer),
                "relay returned an ineligible UDP punch address"
            );
            let token = match token {
                Some(token) => token,
                None => {
                    let mut token = [0; 16];
                    rx.read_exact(&mut token).await?;
                    token
                }
            };
            anyhow::Ok((peer, token))
        })
        .await??;
        connection.close(0u32.into(), b"rendezvous complete");
        drop((connection, tx, rx));
        tokio::time::timeout(HANDSHAKE, endpoint.wait_idle()).await?;
        drop(endpoint);
        punched.set_nonblocking(true)?;
        Ok((UdpSocket::from_std(punched)?, peer, token))
    }

    /// Create a loopback route using a direct UDP mapping negotiated through the relay.
    pub async fn punch(
        self,
        identity: &Identity,
        host: DeviceId,
        local: SocketAddr,
    ) -> Result<Route> {
        let bridge = bridge_socket(local).await?;
        let mut request = [0; 33];
        request[0] = PUNCH;
        request[1..].copy_from_slice(&host);
        let (socket, peer, token) = self.exchange(identity, request, None).await?;
        punch_hole(&socket, peer, token).await?;
        Ok(Route {
            address: bridge.local_addr()?,
            peer_endpoint: Some(peer),
            task: tokio::spawn(async move {
                let _ = pump_punched(socket, bridge, token).await;
            }),
        })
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
            peer_endpoint: None,
            task: tokio::spawn(async move {
                let (_endpoint, _connection) = (endpoint, connection);
                let _ = pump(socket, tx, rx).await;
            }),
        })
    }
}

pub struct Route {
    pub address: SocketAddr,
    pub peer_endpoint: Option<SocketAddr>,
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

type BridgeWatches = Mutex<HashMap<SocketAddr, watch::Receiver<()>>>;

#[derive(Clone, Default)]
pub struct Bridges {
    watches: Arc<BridgeWatches>,
    punched: Arc<Mutex<JoinSet<()>>>,
}

impl Bridges {
    pub fn watch(&self, address: SocketAddr) -> Option<watch::Receiver<()>> {
        self.watches.lock().unwrap().get(&address).cloned()
    }

    fn spawn_punched(&self, task: impl Future<Output = ()> + Send + 'static) {
        let mut punched = self.punched.lock().unwrap();
        while punched.try_join_next().is_some() {}
        punched.spawn(task);
    }

    fn track(&self, address: SocketAddr) -> BridgeLifetime {
        let (alive, watch) = watch::channel(());
        self.watches.lock().unwrap().insert(address, watch);
        BridgeLifetime {
            address,
            watches: Arc::downgrade(&self.watches),
            _alive: alive,
        }
    }
}

struct BridgeLifetime {
    address: SocketAddr,
    watches: Weak<BridgeWatches>,
    _alive: watch::Sender<()>,
}

impl Drop for BridgeLifetime {
    fn drop(&mut self) {
        if let Some(watches) = self.watches.upgrade() {
            watches.lock().unwrap().remove(&self.address);
        }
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

async fn read_address(rx: &mut (impl AsyncReadExt + Unpin)) -> Result<SocketAddr> {
    let ip = match rx.read_u8().await? {
        4 => {
            let mut ip = [0; 4];
            rx.read_exact(&mut ip).await?;
            IpAddr::from(ip)
        }
        6 => {
            let mut ip = [0; 16];
            rx.read_exact(&mut ip).await?;
            IpAddr::from(ip)
        }
        _ => anyhow::bail!("invalid relay address family"),
    };
    Ok(SocketAddr::new(ip.to_canonical(), rx.read_u16().await?))
}

fn encode_address(address: SocketAddr) -> Vec<u8> {
    let mut encoded = match address.ip().to_canonical() {
        IpAddr::V4(ip) => [&[4][..], &ip.octets()].concat(),
        IpAddr::V6(ip) => [&[6][..], &ip.octets()].concat(),
    };
    encoded.extend_from_slice(&address.port().to_be_bytes());
    encoded
}

fn valid_punch_peer(relay: SocketAddr, peer: SocketAddr) -> bool {
    let relay_ip = relay.ip().to_canonical();
    let peer_ip = peer.ip().to_canonical();
    if peer.port() == 0 || relay_ip.is_ipv4() != peer_ip.is_ipv4() {
        return false;
    }
    if relay_ip.is_loopback() {
        return peer_ip.is_loopback();
    }
    match peer_ip {
        IpAddr::V4(ip) => {
            let [a, b, c, _] = ip.octets();
            !ip.is_private()
                && !ip.is_loopback()
                && !ip.is_link_local()
                && !ip.is_documentation()
                && !matches!(
                    (a, b, c),
                    (0 | 224..=255, _, _)
                        | (100, 64..=127, _)
                        | (192, 0, 0 | 2)
                        | (192, 88, 99)
                        | (198, 18 | 19, _)
                )
        }
        IpAddr::V6(ip) => {
            let [a, b, ..] = ip.segments();
            matches!(a, 0x2000..=0x3fff)
                && !matches!((a, b), (0x2001, 0..=0x01ff | 0x0db8) | (0x2002 | 0x3fff, _))
        }
    }
}

fn is_punch_packet(packet: &[u8], token: PunchToken) -> bool {
    [PUNCH_MARKER, ACK_MARKER]
        .iter()
        .any(|marker| packet.strip_prefix(*marker) == Some(token.as_slice()))
}

async fn punch_hole(socket: &UdpSocket, peer: SocketAddr, token: PunchToken) -> Result<()> {
    socket.connect(peer).await?;
    let punch = [PUNCH_MARKER, &token].concat();
    let ack = [ACK_MARKER, &token].concat();
    tokio::time::timeout(PUNCH_TIMEOUT, async {
        let mut interval = tokio::time::interval(PUNCH_INTERVAL);
        let mut packet = [0; 64];
        loop {
            tokio::select! {
                _ = interval.tick() => {
                    socket.send(&punch).await?;
                }
                received = socket.recv(&mut packet) => {
                    if is_punch_packet(&packet[..received?], token) {
                        for _ in 0..3 {
                            socket.send(&ack).await?;
                        }
                        return Ok(());
                    }
                }
            }
        }
    })
    .await
    .context("UDP hole punch timed out")?
}

async fn pump_punched(socket: UdpSocket, bridge: UdpSocket, token: PunchToken) -> Result<()> {
    let ack = [ACK_MARKER, &token].concat();
    let mut outgoing = vec![0; MAX_PACKET];
    let mut incoming = vec![0; MAX_PACKET];
    let idle = tokio::time::sleep(BRIDGE_IDLE);
    tokio::pin!(idle);
    loop {
        tokio::select! {
            size = bridge.recv(&mut outgoing) => {
                socket.send(&outgoing[..size?]).await?;
            }
            size = socket.recv(&mut incoming) => {
                let packet = &incoming[..size?];
                if is_punch_packet(packet, token) {
                    if packet.strip_prefix(PUNCH_MARKER) == Some(token.as_slice()) {
                        socket.send(&ack).await?;
                    }
                    continue;
                }
                bridge.send(packet).await?;
            }
            _ = &mut idle => return Ok(()),
        }
        idle.as_mut().reset(Instant::now() + BRIDGE_IDLE);
    }
}

type Hosts = Arc<Mutex<HashMap<DeviceId, RegisteredHost>>>;
type Punches = Arc<Mutex<HashMap<PunchToken, PendingPunch>>>;

#[derive(Clone)]
struct RegisteredHost {
    connection: Connection,
    framed: bool,
}

struct PendingPunch {
    host: DeviceId,
    client_address: SocketAddr,
    host_address: oneshot::Sender<SocketAddr>,
}

struct PunchLifetime {
    punches: Punches,
    token: PunchToken,
}

impl Drop for PunchLifetime {
    fn drop(&mut self) {
        self.punches.lock().unwrap().remove(&self.token);
    }
}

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
    let punches = Punches::default();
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
                let punches = punches.clone();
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
                        serve_connection(&connection, hosts, punches, id, request, tx, rx).await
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
    punches: Punches,
    id: DeviceId,
    request: [u8; 33],
    mut tx: SendStream,
    mut rx: RecvStream,
) -> Result<()> {
    let target: DeviceId = request[1..].try_into()?;
    match request[0] {
        REGISTER if target == [0; 32] || target == FRAMED_REGISTER => {
            let registration = {
                let mut registered = hosts.lock().unwrap();
                ensure!(!registered.contains_key(&id), "host is already registered");
                registered.insert(
                    id,
                    RegisteredHost {
                        connection: connection.clone(),
                        framed: target == FRAMED_REGISTER,
                    },
                );
                Registration {
                    hosts: hosts.clone(),
                    id,
                }
            };
            tx.write_u8(READY).await?;
            connection.closed().await;
            drop(registration);
        }
        ROUTE | PUNCH if target != id => {
            let host = hosts
                .lock()
                .unwrap()
                .get(&target)
                .cloned()
                .context("host is not registered")?;
            if request[0] == PUNCH {
                ensure!(host.framed, "host does not support punching");
                offer_punch(connection, &host.connection, punches, id, target, tx).await?;
            } else {
                let (mut host_tx, mut host_rx) =
                    tokio::time::timeout(HANDSHAKE, host.connection.open_bi()).await??;
                if host.framed {
                    host_tx.write_u8(STREAM_ROUTE).await?;
                }
                tx.write_u8(READY).await?;
                tokio::select! {
                    result = tokio::io::copy(&mut rx, &mut host_tx) => { result?; }
                    result = tokio::io::copy(&mut host_rx, &mut tx) => { result?; }
                }
            }
        }
        PUNCH_HOST if target[16..] == [0; 16] => {
            let token: PunchToken = target[..16].try_into()?;
            let punch = {
                let mut pending = punches.lock().unwrap();
                let punch = pending.get(&token).context("unknown punch token")?;
                ensure!(punch.host == id, "punch token belongs to another host");
                pending.remove(&token).unwrap()
            };
            punch
                .host_address
                .send(connection.remote_address())
                .map_err(|_| anyhow::anyhow!("punch offer expired"))?;
            send_rendezvous(tx, punch.client_address, None).await?;
        }
        _ => anyhow::bail!("invalid relay request"),
    }
    Ok(())
}

async fn offer_punch(
    connection: &Connection,
    host: &Connection,
    punches: Punches,
    client: DeviceId,
    target: DeviceId,
    tx: SendStream,
) -> Result<()> {
    let (host_address, observed) = oneshot::channel();
    let token: PunchToken = Identity::generate().seed()[..16].try_into()?;
    {
        let mut pending = punches.lock().unwrap();
        ensure!(!pending.contains_key(&token), "punch token collision");
        pending.insert(
            token,
            PendingPunch {
                host: target,
                client_address: connection.remote_address(),
                host_address,
            },
        );
    }
    let _lifetime = PunchLifetime { punches, token };
    let peer = tokio::select! {
        result = tokio::time::timeout(HANDSHAKE, async {
            let (mut offer, mut reply) = host.open_bi().await?;
            offer.write_all(&[&[STREAM_PUNCH][..], &client, &token].concat()).await?;
            ensure!(reply.read_u8().await? == READY, "host rejected punch offer");
            Ok::<_, anyhow::Error>(observed.await?)
        }) => result??,
        error = connection.closed() => return Err(error.into()),
        error = host.closed() => return Err(error.into()),
    };
    send_rendezvous(tx, peer, Some(token)).await
}

async fn send_rendezvous(
    mut tx: SendStream,
    peer: SocketAddr,
    token: Option<PunchToken>,
) -> Result<()> {
    tokio::time::timeout(HANDSHAKE, async {
        tx.write_u8(READY).await?;
        tx.write_all(&encode_address(peer)).await?;
        if let Some(token) = token {
            tx.write_all(&token).await?;
        }
        tx.finish()?;
        tx.stopped().await?;
        anyhow::Ok(())
    })
    .await?
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn relay_punch_targets_must_be_global_or_loopback_only_for_local_tests() -> Result<()> {
        let v4 = "8.8.8.8:4242".parse()?;
        let v6 = "[2600::1]:4242".parse()?;
        assert!(valid_punch_peer(v4, "1.1.1.1:4242".parse()?));
        assert!(valid_punch_peer(v6, "[2601::1]:4242".parse()?));
        assert!(valid_punch_peer(v4, "[::ffff:1.1.1.1]:4242".parse()?));
        for address in [
            "127.0.0.1:9",
            "10.0.0.1:9",
            "172.16.0.1:9",
            "192.168.1.1:9",
            "169.254.1.1:9",
            "100.64.0.1:9",
            "0.0.0.0:9",
            "224.0.0.1:9",
            "255.255.255.255:9",
            "203.0.113.1:9",
            "198.18.0.1:9",
            "8.8.4.4:0",
            "[::ffff:127.0.0.1]:9",
            "[::ffff:192.168.1.1]:9",
        ] {
            assert!(!valid_punch_peer(v4, address.parse()?), "{address}");
        }
        for address in [
            "[::1]:9",
            "[::]:9",
            "[fc00::1]:9",
            "[fe80::1]:9",
            "[ff02::1]:9",
            "[2001:db8::1]:9",
        ] {
            assert!(!valid_punch_peer(v6, address.parse()?), "{address}");
        }
        let local = "127.0.0.1:4242".parse()?;
        assert!(valid_punch_peer(local, "[::ffff:127.0.0.1]:9".parse()?));
        assert!(!valid_punch_peer(local, "192.168.1.1:9".parse()?));
        assert!(!valid_punch_peer(local, "8.8.8.8:9".parse()?));
        Ok(())
    }

    #[tokio::test]
    async fn rendezvous_normalizes_ipv4_mapped_addresses() -> Result<()> {
        let mapped = "[::ffff:203.0.113.10]:4242".parse()?;
        let expected = "203.0.113.10:4242".parse()?;
        let encoded = encode_address(mapped);
        assert_eq!(encoded[0], 4);
        assert_eq!(read_address(&mut encoded.as_slice()).await?, expected);
        let mut legacy = vec![6];
        legacy.extend_from_slice(&"::ffff:203.0.113.10".parse::<Ipv6Addr>()?.octets());
        legacy.extend_from_slice(&4242u16.to_be_bytes());
        assert_eq!(read_address(&mut legacy.as_slice()).await?, expected);
        Ok(())
    }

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
