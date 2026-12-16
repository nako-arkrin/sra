use std::net::{Ipv4Addr, SocketAddr};
use std::time::Duration;

use anyhow::{Result, ensure};
use sra_relay::{Bridges, Relay, Route};
use sra_security::{DeviceId, Identity};
use tokio::net::UdpSocket;

fn local() -> SocketAddr {
    (Ipv4Addr::LOCALHOST, 0).into()
}

async fn route(
    relay: Relay,
    client: &Identity,
    host: DeviceId,
    address: SocketAddr,
) -> Result<Route> {
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            if let Ok(route) = relay.route(client, host, address).await {
                return route;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .map_err(Into::into)
}

#[tokio::test]
async fn relay_cannot_substitute_host_identity() -> Result<()> {
    let relay_key = Identity::generate();
    let host = Identity::generate();
    let client = Identity::generate();
    let server = sra_transport::listen(local(), &relay_key)?;
    let relay = Relay {
        address: server.local_addr()?,
        id: relay_key.id(),
    };
    let server = tokio::spawn(sra_relay::serve(server, [host.id(), client.id()].into()));
    let impostor = sra_transport::listen(local(), &relay_key)?;
    let impostor_address = impostor.local_addr()?;
    let impostor = tokio::spawn(async move {
        if let Some(incoming) = impostor.accept().await {
            let _ = incoming.await;
        }
    });
    let host_id = host.id();
    let registration = tokio::spawn(async move {
        relay
            .register(&host, impostor_address, &Bridges::default(), |_| false)
            .await
    });
    let endpoint = sra_transport::client(local())?;
    let route = route(relay, &client, host_id, endpoint.local_addr()?).await?;
    assert!(
        relay
            .route(&Identity::generate(), host_id, endpoint.local_addr()?)
            .await
            .is_err()
    );
    let result = tokio::time::timeout(
        Duration::from_secs(4),
        sra_transport::connect(&endpoint, route.address, host_id),
    )
    .await?;
    assert!(matches!(
        result.unwrap_err().downcast_ref::<quinn::ConnectionError>(),
        Some(quinn::ConnectionError::TransportError(_))
    ));
    impostor.abort();
    registration.abort();
    server.abort();
    Ok(())
}

#[tokio::test]
async fn application_bytes_are_not_visible_in_forwarded_packets() -> Result<()> {
    let marker = b"sra application payload visible only to paired endpoints";
    let relay_key = Identity::generate();
    let host = Identity::generate();
    let host_id = host.id();
    let client = Identity::generate();
    let server = sra_transport::listen(local(), &relay_key)?;
    let relay = Relay {
        address: server.local_addr()?,
        id: relay_key.id(),
    };
    let server = tokio::spawn(sra_relay::serve(server, [host_id, client.id()].into()));
    let destination = sra_transport::listen(local(), &host)?;
    let destination_addr = destination.local_addr()?;
    let wire = UdpSocket::bind(local()).await?;
    let wire_addr = wire.local_addr()?;
    let (observed, mut packets) = tokio::sync::mpsc::unbounded_channel();
    let tap = tokio::spawn(async move {
        let mut packet = vec![0; 65_507];
        let mut bridge = None;
        loop {
            let (size, from) = wire.recv_from(&mut packet).await?;
            if observed.send(packet[..size].to_vec()).is_err() {
                break;
            }
            if from == destination_addr {
                if let Some(bridge) = bridge {
                    wire.send_to(&packet[..size], bridge).await?;
                }
            } else {
                bridge = Some(from);
                wire.send_to(&packet[..size], destination_addr).await?;
            }
        }
        anyhow::Ok(())
    });
    let registration = tokio::spawn(async move {
        relay
            .register(&host, wire_addr, &Bridges::default(), |_| false)
            .await
    });
    let endpoint = sra_transport::client(local())?;
    let route = route(relay, &client, host_id, endpoint.local_addr()?).await?;
    tokio::time::timeout(Duration::from_secs(5), async {
        let receive = async {
            let connection = destination.accept().await.unwrap().await?;
            let (mut tx, mut rx) = connection.accept_bi().await?;
            let mut data = vec![0; marker.len()];
            rx.read_exact(&mut data).await?;
            assert_eq!(&data[..], marker);
            tx.write_all(b"received").await?;
            tx.finish()?;
            tx.stopped().await?;
            anyhow::Ok(())
        };
        let send = async {
            let connection = sra_transport::connect(&endpoint, route.address, host_id).await?;
            let (mut tx, mut rx) = connection.open_bi().await?;
            tx.write_all(marker).await?;
            tx.finish()?;
            let mut acknowledgment = [0; 8];
            rx.read_exact(&mut acknowledgment).await?;
            assert_eq!(&acknowledgment, b"received");
            anyhow::Ok(())
        };
        tokio::try_join!(receive, send)?;
        anyhow::Ok(())
    })
    .await??;
    let mut seen = 0;
    while let Ok(packet) = packets.try_recv() {
        ensure!(
            !packet.windows(marker.len()).any(|bytes| bytes == marker),
            "plaintext detected"
        );
        seen += 1;
    }
    assert!(seen > 0);
    registration.abort();
    tap.abort();
    server.abort();
    Ok(())
}
