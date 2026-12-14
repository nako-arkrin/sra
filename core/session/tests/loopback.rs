use std::net::{Ipv4Addr, SocketAddr};
use std::sync::Arc;
use std::sync::atomic::{AtomicU32, Ordering};
use std::time::Duration;

use anyhow::Result;
use sra_discovery::Discovery;
use sra_graphics::{Decoder, FrameStatus, Image};
use sra_platform_api::{AppLauncher, ClipboardProvider, MockPlatform, WindowManager};
use sra_protocol::{
    AUDIO_PCM_BYTES, AppId, AppLaunch, AppList, AudioSubscription, Body, Capability, ClipboardSync,
    InputEvent, Key, WindowId, WindowRef, input_event,
};
use sra_security::{AppAccessPolicy, Identity, PeerPolicy};
use sra_session::{Approval, Client, Host, Trust};

const WAIT: Duration = Duration::from_secs(5);

fn approve(code: Arc<AtomicU32>) -> Approval {
    Arc::new(move |request| {
        let code = code.clone();
        Box::pin(async move {
            code.store(request.code, Ordering::Relaxed);
            true
        })
    })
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

async fn apps(client: &mut Client) -> Result<Vec<String>> {
    client
        .channels
        .control
        .tx
        .send(Body::AppList(AppList::default()))
        .await?;
    let Body::AppList(response) = until(client, |b| matches!(b, Body::AppList(_))).await? else {
        unreachable!()
    };
    assert!(response.response);
    Ok(response
        .apps
        .into_iter()
        .map(|app| app.app.unwrap().value)
        .collect())
}

fn launch(id: &str) -> Body {
    Body::AppLaunch(AppLaunch {
        app: Some(AppId { value: id.into() }),
    })
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn discover_pair_launch_render_input_and_resume() -> Result<()> {
    tokio::time::timeout(Duration::from_secs(45), scenario()).await?
}

async fn scenario() -> Result<()> {
    let host_key = Identity::generate();
    let client_key = Identity::generate();
    let local = SocketAddr::from((Ipv4Addr::LOCALHOST, 0));
    let endpoint = sra_transport::listen(local, &host_key)?;
    let addresses = [Ipv4Addr::LOCALHOST.into()];
    let advertise = Discovery::ipv4()?;
    let browse = Discovery::new()?;
    let host_id = host_key.id();
    advertise.advertise(
        host_id,
        "SRA Loopback",
        endpoint.local_addr()?.port(),
        &addresses,
    )?;
    let peer = tokio::task::spawn_blocking(move || -> Result<_> {
        let browser = browse.browse()?;
        let deadline = std::time::Instant::now() + WAIT;
        loop {
            let peers =
                browser.next(deadline.saturating_duration_since(std::time::Instant::now()))?;
            if let Some(peer) = peers
                .into_iter()
                .find(|peer| peer.id == host_id && peer.address.ip().is_loopback())
            {
                return Ok(peer);
            }
        }
    })
    .await??;
    assert_eq!(peer.address, endpoint.local_addr()?);

    let platform = Arc::new(MockPlatform::default());
    platform.enable_audio();
    platform.add_app("editor", "Editor");
    platform.add_app("notes", "Notes");
    let existing = platform
        .launch(&AppId {
            value: "editor".into(),
        })?
        .instance;
    let hidden = platform
        .launch(&AppId {
            value: "notes".into(),
        })?
        .instance;
    let host = Arc::new(Host::new(host_key, Trust::default(), platform.clone()));
    assert_eq!(host.policy(&client_key.id()), PeerPolicy::default());
    let host_code = Arc::new(AtomicU32::new(u32::MAX));
    let accept = tokio::spawn({
        let host = host.clone();
        let approval = approve(host_code.clone());
        async move {
            while let Some(incoming) = endpoint.accept().await {
                if let Ok(connection) = incoming.await {
                    let host = host.clone();
                    let approval = approval.clone();
                    tokio::spawn(async move {
                        let _ = host.serve(connection, approval).await;
                    });
                }
            }
        }
    });

    let endpoint = sra_transport::client(local)?;
    assert!(
        sra_transport::connect(&endpoint, peer.address, client_key.id())
            .await
            .is_err()
    );
    let client_code = Arc::new(AtomicU32::new(u32::MAX));
    let trust = Trust::default();
    let approval = approve(client_code.clone());
    let mut client = Client::connect(
        &endpoint,
        peer.address,
        peer.id,
        &client_key,
        &trust,
        approval.clone(),
        None,
    )
    .await?;
    assert_eq!(
        host_code.load(Ordering::Relaxed),
        client_code.load(Ordering::Relaxed)
    );
    assert!(host_code.load(Ordering::Relaxed) < 1_000_000);
    assert!(
        client
            .negotiated
            .capabilities
            .contains(&(Capability::Qoi as i32))
    );
    until(&mut client, |b| matches!(b, Body::SessionReady(_))).await?;
    assert!(apps(&mut client).await?.is_empty());
    platform.set_local_input(true);
    assert!(
        tokio::time::timeout(
            Duration::from_millis(250),
            client.channels.control.rx.receive()
        )
        .await
        .is_err()
    );
    platform.set_local_input(false);

    let mut policy = PeerPolicy {
        apps: AppAccessPolicy::Selected(["editor".into()].into()),
        ..Default::default()
    };
    host.set_policy(client_key.id(), policy.clone());
    assert_eq!(apps(&mut client).await?, ["editor"]);
    client.channels.control.tx.send(launch("notes")).await?;
    until(&mut client, |b| matches!(b, Body::RequestRejected(_))).await?;
    assert_eq!(platform.windows()?.len(), 2);
    platform.set_screen_recording_denied(true);
    client.channels.control.tx.send(launch("editor")).await?;
    let Body::RequestRejected(rejection) =
        tokio::time::timeout(WAIT, client.channels.control.rx.receive()).await??
    else {
        panic!("expected rejection before any proxy or application event");
    };
    assert_eq!(rejection.reason, "screen_recording_denied");
    assert_eq!(platform.windows()?.len(), 2);
    assert!(
        tokio::time::timeout(
            Duration::from_millis(200),
            client.channels.graphics.rx.receive()
        )
        .await
        .is_err()
    );
    platform.set_screen_recording_denied(false);
    client.channels.control.tx.send(launch("editor")).await?;
    let Body::WindowCreate(window) =
        until(&mut client, |b| matches!(b, Body::WindowCreate(_))).await?
    else {
        unreachable!()
    };
    let instance = window.instance.unwrap().value;
    let window = window.window.unwrap();
    assert_ne!(window.value, existing);
    assert!(
        client
            .negotiated
            .capabilities
            .contains(&(Capability::Audio as i32))
    );
    let audio = client.audio_receiver();
    let pcm = vec![23; AUDIO_PCM_BYTES];
    platform.set_audio(instance, pcm.clone());
    assert!(
        tokio::time::timeout(Duration::from_millis(100), audio.receive())
            .await
            .is_err()
    );
    client
        .channels
        .control
        .tx
        .send(Body::AudioSubscription(AudioSubscription { enabled: true }))
        .await?;
    let block = tokio::time::timeout(WAIT, audio.receive())
        .await??
        .expect("audio datagram");
    assert_eq!(block.instance.unwrap().value, instance);
    assert_eq!(block.pcm, pcm);
    client
        .channels
        .control
        .tx
        .send(Body::AudioSubscription(AudioSubscription {
            enabled: false,
        }))
        .await?;
    assert_eq!(apps(&mut client).await?, ["editor"]);
    platform.set_audio(instance, pcm);
    assert!(
        tokio::time::timeout(Duration::from_millis(100), audio.receive())
            .await
            .is_err()
    );
    let Body::FrameUpdate(frame) =
        tokio::time::timeout(WAIT, client.channels.graphics.rx.receive()).await??
    else {
        panic!("expected QOI frame");
    };
    assert_eq!(frame.window, Some(window));
    let mut decoder = Decoder::default();
    assert_eq!(decoder.apply(&frame)?, FrameStatus::Applied);
    assert_eq!(decoder.image().unwrap().rgba, vec![255; 64 * 64 * 4]);

    let reference = WindowRef {
        window: Some(window),
    };
    client
        .channels
        .control
        .tx
        .send(Body::WindowMinimize(reference))
        .await?;
    assert_eq!(apps(&mut client).await?, ["editor"]);
    platform.set_image(window.value, Image::new(64, 64, vec![10; 64 * 64 * 4])?);
    assert!(
        tokio::time::timeout(
            Duration::from_millis(200),
            client.channels.graphics.rx.receive()
        )
        .await
        .is_err()
    );
    assert!(
        platform
            .windows()?
            .iter()
            .any(|entry| entry.window.window == Some(window))
    );
    platform.set_local_input(true);
    assert!(
        tokio::time::timeout(
            Duration::from_millis(250),
            client.channels.control.rx.receive()
        )
        .await
        .is_err()
    );
    platform.set_local_input(false);
    client
        .channels
        .control
        .tx
        .send(Body::WindowRestore(reference))
        .await?;
    let Body::FrameUpdate(frame) =
        tokio::time::timeout(WAIT, client.channels.graphics.rx.receive()).await??
    else {
        panic!("expected full frame after restore");
    };
    assert!(frame.full);
    assert_eq!(decoder.apply(&frame)?, FrameStatus::Applied);
    assert_eq!(decoder.image().unwrap().rgba, vec![10; 64 * 64 * 4]);

    platform.resize_window(window.value, 100, 80);
    let Body::WindowResize(geometry) =
        until(&mut client, |b| matches!(b, Body::WindowResize(_))).await?
    else {
        unreachable!()
    };
    assert_eq!(geometry.window, Some(window));
    assert_eq!(
        geometry.bounds.map(|bounds| (bounds.width, bounds.height)),
        Some((100, 80))
    );

    let event = InputEvent {
        window: Some(window),
        event: Some(input_event::Event::Key(Key {
            usage: 4,
            pressed: true,
        })),
        ..Default::default()
    };
    let forbidden = InputEvent {
        window: Some(WindowId { value: existing }),
        ..event.clone()
    };
    platform.set_input_target_unavailable(true);
    client
        .channels
        .input
        .tx
        .send(Body::InputEvent(event.clone()))
        .await?;
    let Body::RequestRejected(rejected) =
        until(&mut client, |body| matches!(body, Body::RequestRejected(_))).await?
    else {
        unreachable!()
    };
    assert_eq!(rejected.reason, "input_target_unavailable");
    assert!(platform.inputs().is_empty());
    platform.set_input_target_unavailable(false);
    let held = InputEvent {
        event: Some(input_event::Event::Key(Key {
            usage: 5,
            pressed: true,
        })),
        ..event.clone()
    };
    client
        .channels
        .input
        .tx
        .send(Body::InputEvent(held.clone()))
        .await?;
    tokio::time::timeout(WAIT, async {
        while platform.inputs().is_empty() {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await?;
    platform.take_resets();
    platform.set_local_input(true);
    let Body::RequestRejected(paused) =
        until(&mut client, |body| matches!(body, Body::RequestRejected(_))).await?
    else {
        unreachable!()
    };
    assert_eq!(paused.reason, "local_input_active");
    assert!(
        platform
            .take_resets()
            .iter()
            .any(|reset| reset.keys.contains(&5))
    );
    client
        .channels
        .input
        .tx
        .send(Body::InputEvent(held.clone()))
        .await?;
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert_eq!(platform.inputs(), std::slice::from_ref(&held));
    platform.set_local_input(false);
    let Body::RequestRejected(resumed) =
        until(&mut client, |body| matches!(body, Body::RequestRejected(_))).await?
    else {
        unreachable!()
    };
    assert_eq!(resumed.reason, "local_input_resumed");
    client
        .channels
        .input
        .tx
        .send(Body::InputEvent(held.clone()))
        .await?;
    client
        .channels
        .input
        .tx
        .send(Body::InputEvent(InputEvent {
            event: Some(input_event::Event::Key(Key {
                usage: 5,
                pressed: false,
            })),
            ..held.clone()
        }))
        .await?;
    client
        .channels
        .input
        .tx
        .send(Body::InputEvent(forbidden))
        .await?;
    client
        .channels
        .input
        .tx
        .send(Body::InputEvent(event.clone()))
        .await?;
    tokio::time::timeout(WAIT, async {
        while platform.inputs().len() < 2 {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await?;
    assert_eq!(platform.inputs(), [held, event]);

    let clip = ClipboardSync {
        mime: "text/plain".into(),
        data: b"client to host".to_vec(),
    };
    client
        .channels
        .clipboard
        .tx
        .send(Body::ClipboardSync(clip.clone()))
        .await?;
    assert!(
        tokio::time::timeout(
            Duration::from_millis(200),
            client.channels.clipboard.rx.receive()
        )
        .await
        .is_err()
    );
    assert_eq!(platform.read()?, None);
    policy.allow_existing_windows = true;
    policy.clipboard = true;
    host.set_policy(client_key.id(), policy.clone());
    let Body::WindowCreate(window) =
        until(&mut client, |b| matches!(b, Body::WindowCreate(_))).await?
    else {
        unreachable!()
    };
    assert_eq!(window.window.unwrap().value, existing);
    until(
        &mut client,
        |body| matches!(body, Body::ClipboardPermission(value) if value.allowed),
    )
    .await?;
    client
        .channels
        .clipboard
        .tx
        .send(Body::ClipboardSync(clip.clone()))
        .await?;
    tokio::time::timeout(WAIT, async {
        while platform.read()?.as_ref() != Some(&clip) {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        Ok::<_, anyhow::Error>(())
    })
    .await??;
    let reply = ClipboardSync {
        mime: "text/plain".into(),
        data: b"host to client".to_vec(),
    };
    platform.write(&reply)?;
    assert_eq!(
        tokio::time::timeout(WAIT, client.channels.clipboard.rx.receive()).await??,
        Body::ClipboardSync(reply)
    );

    policy.apps = AppAccessPolicy::Open;
    host.set_policy(client_key.id(), policy);
    assert_eq!(apps(&mut client).await?, ["editor", "notes"]);
    client.channels.control.tx.send(launch("notes")).await?;
    until(&mut client, |b| matches!(b, Body::AppStateChanged(_))).await?;
    assert_eq!(platform.windows()?.len(), 4);

    let session = client.session.clone();
    client.close();
    drop(client);
    let mut resets = Vec::new();
    tokio::time::timeout(WAIT, async {
        while resets.is_empty() {
            resets = platform.take_resets();
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await?;
    assert!(resets.iter().any(|state| state.keys.contains(&4)));
    assert_eq!(platform.windows()?.len(), 4);

    host_code.store(u32::MAX, Ordering::Relaxed);
    client_code.store(u32::MAX, Ordering::Relaxed);
    let mut restored = Client::connect(
        &endpoint,
        peer.address,
        peer.id,
        &client_key,
        &trust,
        approval,
        Some(session.clone()),
    )
    .await?;
    assert_eq!(restored.session, session);
    assert_eq!(host_code.load(Ordering::Relaxed), u32::MAX);
    assert_eq!(client_code.load(Ordering::Relaxed), u32::MAX);
    let Body::WindowCreate(window) =
        until(&mut restored, |b| matches!(b, Body::WindowCreate(_))).await?
    else {
        unreachable!()
    };
    assert_eq!(window.window.unwrap().value, existing);
    assert_ne!(existing, hidden);
    restored.close();
    accept.abort();
    Ok(())
}
