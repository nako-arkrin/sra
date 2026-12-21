use std::net::{Ipv4Addr, SocketAddr};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use anyhow::{Context, Result};
use sra_platform_api::MockPlatform;
use sra_protocol::Body;
use sra_security::Identity;
use sra_session::{Client, Host, Trust};
use tokio::net::UdpSocket;
use tokio::time::{sleep, timeout};

#[tokio::test]
async fn blackhole_releases_host_slot_and_idle_session_survives() -> Result<()> {
    let local = SocketAddr::from((Ipv4Addr::LOCALHOST, 0));
    let key = Identity::generate();
    let id = key.id();
    let (listener, _release) = sra_transport::listen_with_release(local, &key)?;
    let address = listener.local_addr()?;
    let server = Arc::new(Host::new(
        key,
        Trust::default(),
        Arc::new(MockPlatform::default()),
    ));
    let (events, mut status) = tokio::sync::mpsc::unbounded_channel();
    let accept = tokio::spawn(async move {
        while let Some(incoming) = listener.accept().await {
            let host = server.clone();
            let tx = events.clone();
            tokio::spawn(async move {
                let Ok(connection) = incoming.await else {
                    return;
                };
                let _ = host
                    .serve_with_status(
                        connection,
                        Arc::new(|_| Box::pin(async { true })),
                        move |_, up| {
                            let _ = tx.send(up);
                        },
                    )
                    .await;
            });
        }
    });

    let endpoint = sra_transport::client(local)?;
    let client_key = Identity::generate();
    let trust = Trust::default();
    let socket = UdpSocket::bind(local).await?;
    let route = socket.local_addr()?;
    let client_addr = endpoint.local_addr()?;
    let offline = Arc::new(AtomicBool::new(false));
    let drop_packets = offline.clone();
    let proxy = tokio::spawn(async move {
        let mut buf = vec![0; 65535];
        while let Ok((n, src)) = socket.recv_from(&mut buf).await {
            if drop_packets.load(Ordering::Relaxed) {
                continue;
            }
            let dst = if src == address {
                client_addr
            } else if src == client_addr {
                address
            } else {
                continue;
            };
            let _ = socket.send_to(&buf[..n], dst).await;
        }
    });
    let client = Client::connect(
        &endpoint,
        route,
        id,
        &client_key,
        &trust,
        Arc::new(|_, _| {}),
        None,
    )
    .await?;
    assert_eq!(
        timeout(Duration::from_secs(2), status.recv()).await?,
        Some(true)
    );
    sleep(Duration::from_secs(5)).await;
    offline.store(true, Ordering::Relaxed);
    sleep(Duration::from_millis(1500)).await;
    offline.store(false, Ordering::Relaxed);
    sleep(Duration::from_secs(4)).await;
    assert!(
        status.try_recv().is_err(),
        "idle peer or brief interruption caused a disconnect"
    );

    // Keep the UDP port open but silently discard all packets in both directions.
    offline.store(true, Ordering::Relaxed);
    let start = Instant::now();
    assert_eq!(
        timeout(Duration::from_millis(3900), status.recv())
            .await
            .context("host did not detect link loss")?,
        Some(false)
    );
    eprintln!("link loss to host disconnect: {:?}", start.elapsed());
    let session = client.session.clone();
    client.close();
    let mut resumed = Client::connect_trusted(
        &endpoint,
        address,
        id,
        &client_key,
        &trust,
        Some(session.clone()),
    )
    .await?;
    assert_eq!(session, resumed.session);
    assert_eq!(
        timeout(Duration::from_secs(2), status.recv()).await?,
        Some(true)
    );
    timeout(Duration::from_secs(2), async {
        while !matches!(
            resumed.channels.control.rx.receive().await?,
            Body::SessionReady(_)
        ) {}
        anyhow::Ok(())
    })
    .await??;
    let start = Instant::now();
    resumed.channels.control.tx.finish_control().await;
    assert_eq!(
        timeout(Duration::from_secs(1), status.recv()).await?,
        Some(false)
    );
    eprintln!("manual close to host disconnect: {:?}", start.elapsed());
    resumed.close();
    proxy.abort();
    accept.abort();
    Ok(())
}
