//! Simulated input→frame latency harness (loopback QUIC, MockPlatform).
//! Run: SRA_LATENCY_SAMPLES=200 cargo test --locked -p sra-session --test input_latency -- --nocapture
use std::net::{Ipv4Addr, SocketAddr};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use anyhow::Result;
use sra_graphics::{Decoder, Image};
use sra_platform_api::MockPlatform;
use sra_protocol::{AppId, AppLaunch, Body, InputEvent, Key, input_event};
use sra_security::{AppAccessPolicy, Identity, PeerPolicy};
use sra_session::{Approval, Client, Host, Trust};

const WAIT: Duration = Duration::from_secs(5);
const SIDE: u32 = 64;

fn color(i: usize) -> u8 {
    (i % 200) as u8 + 20
}

async fn until(client: &mut Client, predicate: impl Fn(&Body) -> bool) -> Result<Body> {
    tokio::time::timeout(WAIT, async {
        loop {
            let body = client.channels.control.rx.receive().await?;
            if predicate(&body) {
                return Ok(body);
            }
        }
    })
    .await?
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn input_to_frame_latency() -> Result<()> {
    let samples: usize = std::env::var("SRA_LATENCY_SAMPLES")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(200);
    let warmup = 10;
    let local = SocketAddr::from((Ipv4Addr::LOCALHOST, 0));
    let host_key = Identity::generate();
    let host_id = host_key.id();
    let listener = sra_transport::listen(local, &host_key)?;
    let address = listener.local_addr()?;
    let platform = Arc::new(MockPlatform::default());
    platform.add_app("editor", "Editor");
    let host = Arc::new(Host::new(host_key, Trust::default(), platform.clone()));
    let client_key = Identity::generate();
    host.set_policy(
        client_key.id(),
        PeerPolicy {
            apps: AppAccessPolicy::Selected(["editor".into()].into()),
            ..Default::default()
        },
    );
    let approval: Approval = Arc::new(|_| Box::pin(async { true }));
    tokio::spawn({
        let (host, approval) = (host.clone(), approval.clone());
        async move {
            while let Some(incoming) = listener.accept().await {
                if let Ok(connection) = incoming.await {
                    let (host, approval) = (host.clone(), approval.clone());
                    tokio::spawn(async move {
                        let _ = host.serve(connection, approval).await;
                    });
                }
            }
        }
    });
    let endpoint = sra_transport::client(local)?;
    let trust = Trust::default();
    let mut client = Client::connect(
        &endpoint,
        address,
        host_id,
        &client_key,
        &trust,
        approval,
        None,
    )
    .await?;
    until(&mut client, |b| matches!(b, Body::SessionReady(_))).await?;
    client
        .channels
        .control
        .tx
        .send(Body::AppLaunch(AppLaunch {
            app: Some(AppId {
                value: "editor".into(),
            }),
        }))
        .await?;
    let Body::WindowCreate(created) =
        until(&mut client, |b| matches!(b, Body::WindowCreate(_))).await?
    else {
        unreachable!()
    };
    let window = created.window.unwrap();

    // Simulated app: repaints the window with a colour derived from the input count.
    let stop = Arc::new(AtomicBool::new(false));
    let app = std::thread::spawn({
        let (platform, stop, id) = (platform.clone(), stop.clone(), window.value);
        move || {
            let mut seen = 0;
            while !stop.load(Ordering::Relaxed) {
                let n = platform.inputs().len();
                if n != seen {
                    seen = n;
                    let rgba = vec![color(n); (SIDE * SIDE * 4) as usize];
                    platform.set_image(
                        id,
                        Image {
                            width: SIDE,
                            height: SIDE,
                            rgba,
                        },
                    );
                }
                std::thread::sleep(Duration::from_micros(50));
            }
        }
    });

    let mut decoder = Decoder::default();
    let mut latencies = Vec::with_capacity(samples);
    for i in 1..=samples + warmup {
        let event = InputEvent {
            window: Some(window),
            event: Some(input_event::Event::Key(Key {
                usage: 4,
                pressed: i % 2 == 1,
            })),
            ..Default::default()
        };
        let start = Instant::now();
        client
            .channels
            .input
            .tx
            .send(Body::InputEvent(event))
            .await?;
        loop {
            let body = tokio::time::timeout(WAIT, client.channels.graphics.rx.receive()).await??;
            if let Body::FrameUpdate(frame) = body {
                decoder.apply(&frame)?;
                if decoder.image().is_some_and(|img| img.rgba[0] == color(i)) {
                    break;
                }
            }
        }
        if i > warmup {
            latencies.push(start.elapsed().as_secs_f64() * 1000.0);
        }
    }
    stop.store(true, Ordering::Relaxed);
    app.join().unwrap();
    let mut sorted = latencies.clone();
    sorted.sort_by(f64::total_cmp);
    let pct =
        |p: f64| sorted[((p * sorted.len() as f64).ceil() as usize).clamp(1, sorted.len()) - 1];
    println!(
        "SRA_LATENCY n={} p50={:.2}ms p95={:.2}ms p99={:.2}ms max={:.2}ms mean={:.2}ms",
        sorted.len(),
        pct(0.50),
        pct(0.95),
        pct(0.99),
        sorted[sorted.len() - 1],
        latencies.iter().sum::<f64>() / latencies.len() as f64
    );
    Ok(())
}
