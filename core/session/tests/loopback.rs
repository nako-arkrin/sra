use std::net::{Ipv4Addr, SocketAddr};
use std::sync::Arc;
use std::sync::atomic::{AtomicU32, Ordering};
use std::time::Duration;

use anyhow::{Context, Result};
use sra_discovery::Discovery;
use sra_graphics::{Decoder, FrameStatus, Image};
use sra_platform_api::{AppLauncher, ClipboardProvider, MockPlatform, WindowManager};
use sra_protocol::{
    AUDIO_PCM_BYTES, AppId, AppLaunch, AppList, AudioSubscription, Body, Capability, ClipboardSync,
    InputEvent, Key, WindowId, WindowRef, input_event,
};
use sra_security::{AppAccessPolicy, Identity, PeerPolicy};
use sra_session::{Approval, Client, Host, PairingCode, Trust};

const WAIT: Duration = Duration::from_secs(5);

fn display_code(code: Arc<AtomicU32>) -> PairingCode {
    Arc::new(move |_, value| code.store(value, Ordering::Relaxed))
}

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

struct CatalogLoopback {
    endpoint: quinn::Endpoint,
    address: SocketAddr,
    host: sra_security::DeviceId,
    interactive_key: Identity,
    interactive_trust: Trust,
    catalog_key: Identity,
    catalog_trust: Trust,
    server: Arc<Host>,
    platform: Arc<MockPlatform>,
    finished: tokio::sync::mpsc::UnboundedReceiver<Result<()>>,
}

impl CatalogLoopback {
    async fn start() -> Result<(Self, Client)> {
        let local = SocketAddr::from((Ipv4Addr::LOCALHOST, 0));
        let key = Identity::generate();
        let host_id = key.id();
        let listener = sra_transport::listen(local, &key)?;
        let address = listener.local_addr()?;
        let platform = Arc::new(MockPlatform::default());
        platform.add_app("editor", "Editor");
        platform.add_app("private", "Not shared");
        let host = Arc::new(Host::new(key, Trust::default(), platform.clone()));
        let interactive_key = Identity::generate();
        let catalog_key = Identity::generate();
        for peer in [interactive_key.id(), catalog_key.id()] {
            host.set_policy(
                peer,
                PeerPolicy {
                    apps: AppAccessPolicy::Selected(["editor".into()].into()),
                    ..Default::default()
                },
            );
        }
        let approval: Approval = Arc::new(|_| Box::pin(async { true }));
        let (completed, finished) = tokio::sync::mpsc::unbounded_channel();
        tokio::spawn({
            let approval = approval.clone();
            let host = host.clone();
            async move {
                while let Some(incoming) = listener.accept().await {
                    if let Ok(connection) = incoming.await {
                        let (host, approval, completed) =
                            (host.clone(), approval.clone(), completed.clone());
                        tokio::spawn(async move {
                            let _ = completed.send(host.serve(connection, approval).await);
                        });
                    }
                }
            }
        });
        let mut fixture = Self {
            endpoint: sra_transport::client(local)?,
            address,
            host: host_id,
            interactive_key,
            interactive_trust: Trust::default(),
            catalog_key,
            catalog_trust: Trust::default(),
            server: host,
            platform,
            finished,
        };
        let mut paired = Client::connect(
            &fixture.endpoint,
            address,
            host_id,
            &fixture.catalog_key,
            &fixture.catalog_trust,
            Arc::new(|_, _| {}),
            None,
        )
        .await?;
        until(&mut paired, |body| matches!(body, Body::SessionReady(_))).await?;
        paired.close();
        let _ = fixture
            .finished
            .recv()
            .await
            .context("pairing session did not end")?;
        let mut interactive = Client::connect(
            &fixture.endpoint,
            address,
            host_id,
            &fixture.interactive_key,
            &fixture.interactive_trust,
            Arc::new(|_, _| {}),
            None,
        )
        .await?;
        until(&mut interactive, |body| {
            matches!(body, Body::SessionReady(_))
        })
        .await?;
        Ok((fixture, interactive))
    }

    async fn fetch(&self) -> Result<Vec<String>> {
        let list = Client::catalog(
            &self.endpoint,
            self.address,
            self.host,
            &self.catalog_key,
            &self.catalog_trust,
        )
        .await?;
        assert!(list.response);
        Ok(list
            .apps
            .into_iter()
            .map(|app| app.app.unwrap().value)
            .collect())
    }
}

#[tokio::test]
async fn paired_catalog_does_not_take_busy_hosts_interactive_slot() -> Result<()> {
    tokio::time::timeout(WAIT, async {
        let (mut fixture, mut interactive) = CatalogLoopback::start().await?;
        assert_eq!(fixture.fetch().await?, ["editor"]);
        fixture
            .finished
            .recv()
            .await
            .context("catalog did not end")??;
        assert_eq!(apps(&mut interactive).await?, ["editor"]);
        interactive.close();
        Ok(())
    })
    .await?
}

#[tokio::test]
async fn paired_catalog_does_not_replace_another_clients_suspended_session() -> Result<()> {
    tokio::time::timeout(WAIT, async {
        let (mut fixture, mut interactive) = CatalogLoopback::start().await?;
        interactive
            .channels
            .control
            .tx
            .send(launch("editor"))
            .await?;
        let Body::WindowCreate(original) = until(&mut interactive, |body| {
            matches!(body, Body::WindowCreate(_))
        })
        .await?
        else {
            unreachable!()
        };
        let session = interactive.session.clone();
        interactive.close();
        let _ = fixture
            .finished
            .recv()
            .await
            .context("interactive session did not end")?;
        assert_eq!(fixture.fetch().await?, ["editor"]);
        fixture
            .finished
            .recv()
            .await
            .context("catalog did not end")??;
        let mut resumed = Client::connect_trusted(
            &fixture.endpoint,
            fixture.address,
            fixture.host,
            &fixture.interactive_key,
            &fixture.interactive_trust,
            Some(session.clone()),
        )
        .await?;
        assert_eq!(resumed.session, session);
        let Body::WindowCreate(restored) =
            until(&mut resumed, |body| matches!(body, Body::WindowCreate(_))).await?
        else {
            unreachable!()
        };
        assert_eq!(restored.window, original.window);
        resumed.close();
        Ok(())
    })
    .await?
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn closing_another_window_does_not_cancel_a_click() -> Result<()> {
    tokio::time::timeout(WAIT, async {
        let (fixture, mut client) = CatalogLoopback::start().await?;
        let mut windows = Vec::new();
        for _ in 0..2 {
            client.channels.control.tx.send(launch("editor")).await?;
            let Body::WindowCreate(created) =
                until(&mut client, |b| matches!(b, Body::WindowCreate(_))).await?
            else {
                unreachable!()
            };
            windows.push(created.window.context("missing window ID")?);
        }
        let pointer = |buttons| InputEvent {
            window: Some(windows[0]),
            event: Some(input_event::Event::Pointer(sra_protocol::Pointer {
                x: 0.5,
                y: 0.5,
                buttons,
                click_count: Some(1),
            })),
            ..Default::default()
        };
        let platform = &fixture.platform;
        platform.take_resets(); // Discard teardown of the fixture's pairing session.
        let send = |buttons| Body::InputEvent(pointer(buttons));
        client.channels.input.tx.send(send(1)).await?;
        while platform.inputs().is_empty() {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        // A browser can dismiss a separate popup on mouse-down, before mouse-up.
        platform.set_window_hidden(windows[1].value, true);
        let removed = until(&mut client, |b| matches!(b, Body::WindowDestroy(_))).await?;
        assert_eq!(
            removed,
            Body::WindowDestroy(WindowRef {
                window: Some(windows[1])
            })
        );
        assert_eq!(platform.take_resets(), []);
        client
            .channels
            .input
            .tx
            .send(Body::InputEvent(InputEvent {
                window: Some(windows[1]),
                event: Some(input_event::Event::Pointer(Default::default())),
                ..Default::default()
            }))
            .await?;
        client.channels.input.tx.send(send(0)).await?;
        while platform.inputs().len() < 2 {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        assert_eq!(platform.inputs(), [pointer(1), pointer(0)]);
        assert!(platform.take_resets().is_empty());

        // Losing the pressed window itself still cancels a held button.
        client.channels.input.tx.send(send(1)).await?;
        while platform.inputs().len() < 3 {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        platform.set_window_hidden(windows[0].value, true);
        until(&mut client, |b| matches!(b, Body::WindowDestroy(_))).await?;
        assert_eq!(platform.take_resets()[0].buttons, 1);
        client.close();
        Ok(())
    })
    .await?
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn background_window_stays_paused_through_rescans_and_reconnect() -> Result<()> {
    tokio::time::timeout(WAIT, async {
        let (mut fixture, mut client) = CatalogLoopback::start().await?;
        client.channels.control.tx.send(launch("editor")).await?;
        let Body::WindowCreate(created) =
            until(&mut client, |body| matches!(body, Body::WindowCreate(_))).await?
        else {
            unreachable!()
        };
        let window = created.window.context("missing window ID")?;
        let reference = WindowRef {
            window: Some(window),
        };
        client
            .channels
            .control
            .tx
            .send(Body::WindowMinimize(reference))
            .await?;
        apps(&mut client).await?;

        fixture.platform.set_window_hidden(window.value, true);
        assert_eq!(
            until(&mut client, |body| matches!(body, Body::WindowDestroy(_))).await?,
            Body::WindowDestroy(reference)
        );
        fixture.platform.set_window_hidden(window.value, false);
        assert_eq!(
            until(&mut client, |body| matches!(body, Body::WindowMinimize(_))).await?,
            Body::WindowMinimize(reference)
        );

        let session = client.session.clone();
        client.close();
        let _ = fixture
            .finished
            .recv()
            .await
            .context("session did not end")?;
        fixture.platform.set_window_hidden(window.value, true);
        let mut resumed = Client::connect_trusted(
            &fixture.endpoint,
            fixture.address,
            fixture.host,
            &fixture.interactive_key,
            &fixture.interactive_trust,
            Some(session.clone()),
        )
        .await?;
        assert_eq!(resumed.session, session);
        assert!(matches!(
            until(&mut resumed, |body| matches!(
                body,
                Body::WindowCreate(_) | Body::SessionReady(_)
            ))
            .await?,
            Body::SessionReady(_)
        ));
        fixture.platform.set_window_hidden(window.value, false);
        assert_eq!(
            until(&mut resumed, |body| matches!(body, Body::WindowMinimize(_))).await?,
            Body::WindowMinimize(reference)
        );
        assert!(
            tokio::time::timeout(
                Duration::from_millis(200),
                resumed.channels.graphics.rx.receive()
            )
            .await
            .is_err()
        );
        resumed
            .channels
            .control
            .tx
            .send(Body::WindowRestore(reference))
            .await?;
        let Body::FrameUpdate(frame) =
            tokio::time::timeout(WAIT, resumed.channels.graphics.rx.receive()).await??
        else {
            unreachable!()
        };
        assert_eq!(frame.window, Some(window));
        resumed.close();
        Ok(())
    })
    .await?
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn second_peer_needs_explicit_access_to_an_existing_remote_window() -> Result<()> {
    tokio::time::timeout(WAIT, async {
        let (mut fixture, mut owner) = CatalogLoopback::start().await?;
        owner.channels.control.tx.send(launch("editor")).await?;
        let Body::WindowCreate(original) =
            until(&mut owner, |body| matches!(body, Body::WindowCreate(_))).await?
        else {
            unreachable!()
        };
        owner
            .channels
            .control
            .tx
            .send(Body::WindowMinimize(WindowRef {
                window: original.window,
            }))
            .await?;
        apps(&mut owner).await?;
        owner.close();
        let _ = fixture
            .finished
            .recv()
            .await
            .context("session did not end")?;

        let mut other = Client::connect_trusted(
            &fixture.endpoint,
            fixture.address,
            fixture.host,
            &fixture.catalog_key,
            &fixture.catalog_trust,
            None,
        )
        .await?;
        assert!(matches!(
            until(&mut other, |body| matches!(
                body,
                Body::SessionReady(_) | Body::WindowCreate(_)
            ))
            .await?,
            Body::SessionReady(_)
        ));
        let peer = fixture.catalog_key.id();
        let mut policy = fixture.server.policy(&peer);
        policy.allow_existing_windows = true;
        fixture.server.set_policy(peer, policy);
        let Body::WindowCreate(shared) =
            until(&mut other, |body| matches!(body, Body::WindowCreate(_))).await?
        else {
            unreachable!()
        };
        assert_eq!(shared.window, original.window);
        assert!(shared.can_quit);
        other.close();
        Ok(())
    })
    .await?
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
    let show_code = display_code(client_code.clone());
    let mut client = Client::connect(
        &endpoint,
        peer.address,
        peer.id,
        &client_key,
        &trust,
        show_code.clone(),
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
    assert!(window.can_quit);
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
    assert_eq!(block.opus.len(), 100);
    assert!(block.media_us > 0);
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
    assert!(frame.capture_us.is_some());
    assert!(frame.encode_us.is_some());
    assert!(!client.rtt().is_zero());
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
    assert_eq!(geometry.request_id, None);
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
    // The permission notification can precede the asynchronous window scan.
    // Observe both events without discarding either while waiting for the other.
    tokio::time::timeout(WAIT, async {
        let (mut created, mut allowed) = (false, false);
        while !created || !allowed {
            match client.channels.control.rx.receive().await? {
                Body::WindowCreate(w) => {
                    assert_eq!(w.window.unwrap().value, existing);
                    created = true;
                }
                Body::ClipboardPermission(p) => allowed = p.allowed,
                _ => {}
            }
        }
        Ok::<_, anyhow::Error>(())
    })
    .await??;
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
        show_code,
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
    assert!(window.can_quit);
    for (id, requested) in [(existing, true), (instance, true)] {
        let instance_id = Some(sra_protocol::AppInstanceId { value: id });
        restored
            .channels
            .control
            .tx
            .send(Body::AppQuitRequest(sra_protocol::AppQuitRequest {
                instance: instance_id,
            }))
            .await?;
        assert_eq!(
            until(&mut restored, |body| matches!(body, Body::AppQuitResult(_))).await?,
            Body::AppQuitResult(sra_protocol::AppQuitResult {
                instance: instance_id,
                requested
            }),
        );
    }
    // Both visible apps accepted quit. The other instance was never targeted.
    assert!(!platform.is_running(existing));
    assert!(platform.is_running(hidden));
    assert!(!platform.is_running(instance));
    assert_eq!(
        until(&mut restored, |body| matches!(
            body,
            Body::AppStateChanged(_)
        ))
        .await?,
        Body::AppStateChanged(sra_protocol::AppStateChanged {
            app: Some(AppId {
                value: "editor".into(),
            }),
            instance: Some(sra_protocol::AppInstanceId { value: instance }),
            running: false,
            can_quit: false,
        }),
    );
    restored.close();
    accept.abort();
    Ok(())
}

struct LoopbackVideoCodec;

impl sra_graphics::VideoEncoder for LoopbackVideoCodec {
    fn encode(
        &self,
        _window: u64,
        image: &Image,
        force_keyframe: bool,
    ) -> Result<sra_graphics::EncodedVideo> {
        Ok(sra_graphics::EncodedVideo {
            codec: sra_protocol::VideoCodec::H264,
            keyframe: force_keyframe,
            data: image.rgba.clone(),
        })
    }
}

impl sra_graphics::VideoDecoder for LoopbackVideoCodec {
    fn decode(
        &self,
        _window: u64,
        width: u32,
        height: u32,
        video: &sra_protocol::VideoFrame,
    ) -> Result<Image> {
        Image::new(width, height, video.data.clone())
    }
}

#[tokio::test]
async fn adaptive_graphics_negotiates_scroll_and_hardware_video() -> Result<()> {
    graphics_session(false).await
}

#[tokio::test]
async fn negotiated_datagram_delta_survives_loss_after_reliable_keyframe() -> Result<()> {
    graphics_session(true).await
}

async fn graphics_session(datagrams: bool) -> Result<()> {
    let host_key = Identity::generate();
    let client_key = Identity::generate();
    let host_trust = Trust::default();
    let client_trust = Trust::default();
    let approve: sra_session::Approval = Arc::new(|_| Box::pin(async { true }));

    let platform = Arc::new(MockPlatform::default());
    platform.add_app("player", "Player");
    let codec = Arc::new(LoopbackVideoCodec);
    platform.set_video_encoder(Some(codec.clone()));

    let host = Arc::new(Host::new(host_key.clone(), host_trust, platform.clone()));
    host.set_policy(
        client_key.id(),
        PeerPolicy {
            apps: AppAccessPolicy::Open,
            clipboard: false,
            allow_existing_windows: true,
            files: false,
        },
    );

    let listener = sra_transport::listen((Ipv4Addr::LOCALHOST, 0).into(), &host_key)?;
    let address = listener.local_addr()?;
    let serving = host.clone();
    let host_approve = approve.clone();
    let accept = tokio::spawn(async move {
        if let Some(incoming) = listener.accept().await
            && let Ok(connection) = incoming.await
        {
            let _ = serving.serve(connection, host_approve).await;
        }
    });

    let endpoint = sra_transport::client((Ipv4Addr::LOCALHOST, 0).into())?;
    let mut caps = vec![Capability::Qoi, Capability::Lz4, Capability::HardwareVideo];
    if datagrams {
        caps.push(Capability::VideoDatagram);
    }
    let mut client = Client::connect_with_capabilities(
        &endpoint,
        address,
        host_key.id(),
        &client_key,
        &client_trust,
        Arc::new(|_, _| {}),
        None,
        &caps,
    )
    .await?;
    assert!(
        client
            .negotiated
            .capabilities
            .contains(&(sra_protocol::Capability::HardwareVideo as i32))
    );

    until(&mut client, |b| matches!(b, Body::SessionReady(_))).await?;
    client.channels.control.tx.send(launch("player")).await?;
    let Body::WindowCreate(window) =
        until(&mut client, |b| matches!(b, Body::WindowCreate(_))).await?
    else {
        unreachable!()
    };
    let window = window.window.unwrap().value;

    let mut decoder = Decoder::default();
    // Consume initial 64x64 baseline frame.
    let Body::FrameUpdate(first) =
        tokio::time::timeout(WAIT, client.channels.graphics.rx.receive()).await??
    else {
        panic!("expected baseline frame");
    };
    assert_eq!(
        decoder.apply_with_video(window, &first, Some(codec.as_ref()))?,
        FrameStatus::Applied
    );

    // 1. Scroll reuse over QUIC session.
    let make_doc = |offset: u32| -> Result<Image> {
        let (w, h) = (256u32, 320u32);
        let mut rgba = vec![255u8; (w * h * 4) as usize];
        for y in 0..h {
            for x in 0..w {
                let wy = y + offset;
                let line = wy / 16;
                let seed = line
                    .wrapping_mul(2654435761)
                    .wrapping_add(x.wrapping_mul(2246822519));
                if (wy % 16) < 8 && ((seed >> 16) & 7) < 3 {
                    let idx = ((y * w + x) * 4) as usize;
                    rgba[idx..idx + 4].copy_from_slice(&[20, 30, 40, 255]);
                }
            }
        }
        Image::new(w, h, rgba)
    };
    let doc0 = make_doc(0)?;
    platform.set_image(window, doc0.clone());
    let Body::FrameUpdate(base) =
        tokio::time::timeout(WAIT, client.channels.graphics.rx.receive()).await??
    else {
        panic!("expected resized baseline");
    };
    assert!(base.full);
    assert_eq!(
        decoder.apply_with_video(window, &base, Some(codec.as_ref()))?,
        FrameStatus::Applied
    );

    let doc1 = make_doc(40)?;
    platform.set_image(window, doc1.clone());
    let Body::FrameUpdate(scrolled) =
        tokio::time::timeout(WAIT, client.channels.graphics.rx.receive()).await??
    else {
        panic!("expected scrolled frame");
    };
    assert!(!scrolled.copies.is_empty());
    assert!(scrolled.video.is_none());
    assert_eq!(
        decoder.apply_with_video(window, &scrolled, Some(codec.as_ref()))?,
        FrameStatus::Applied
    );
    assert_eq!(decoder.image().unwrap(), &doc1);

    // 2. Sustained dynamic video -> hardware video frame -> lossless recovery after quiet ticks.
    let make_video = |phase: u32| -> Result<Image> {
        let (w, h) = (256u32, 256u32);
        let mut rgba = vec![0u8; (w * h * 4) as usize];
        for y in 0..h {
            for x in 0..w {
                let idx = ((y * w + x) * 4) as usize;
                let r = ((x.wrapping_mul(3) + y.wrapping_mul(5) + phase * 37) & 0xff) as u8;
                let g = ((x.wrapping_mul(7) ^ y.wrapping_mul(11)).wrapping_add(phase * 53) & 0xff)
                    as u8;
                let b = ((x.wrapping_mul(13) + y.wrapping_mul(17) + phase * 71) & 0xff) as u8;
                rgba[idx..idx + 4].copy_from_slice(&[r, g, b, 255]);
            }
        }
        Image::new(w, h, rgba)
    };
    let mut receiver = sra_session::video_datagram::Receiver::default();
    receiver.open(window);
    let mut saw_video = false;
    let mut last_video_image = None;
    // Use a producer cadence independent of the preceding frame's round trip.
    // Notify the host just as ScreenCaptureKit does when new pixels are ready.
    let mut ticks = tokio::time::interval(Duration::from_millis(35));
    ticks.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    for phase in 1..=12 {
        let img = make_video(phase)?;
        ticks.tick().await;
        platform.set_image(window, img.clone());
        host.notify_frame_ready();
        let Body::FrameUpdate(frame) =
            tokio::time::timeout(WAIT, client.channels.graphics.rx.receive()).await??
        else {
            panic!("expected video/delta frame");
        };
        if frame.video.is_some() {
            receiver.reliable(&frame);
            saw_video = true;
        }
        assert_eq!(
            decoder.apply_with_video(window, &frame, Some(codec.as_ref()))?,
            FrameStatus::Applied
        );
        assert_eq!(decoder.image().unwrap(), &img);
        last_video_image = Some(img);
        if saw_video {
            break;
        }
    }
    assert!(
        saw_video,
        "expected hardware video mode during sustained animation"
    );

    if datagrams {
        assert!(
            client
                .negotiated
                .capabilities
                .contains(&(Capability::VideoDatagram as i32))
        );
        let media = client.audio_receiver();
        let image = make_video(32)?;
        platform.set_image(window, image.clone());
        host.notify_frame_ready();
        let Body::VideoFence(fence) =
            tokio::time::timeout(WAIT, client.channels.graphics.rx.receive()).await??
        else {
            anyhow::bail!("expected datagram fence")
        };
        assert_eq!(fence.window.unwrap().value, window);
        receiver.fence(
            window,
            fence.number,
            std::time::Instant::now(),
            Duration::ZERO,
        );
        let delta = tokio::time::timeout(WAIT, async {
            let mut dropped = false;
            loop {
                let packet = media.receive_media().await?;
                if !dropped {
                    dropped = true;
                    continue;
                }
                receiver.push(packet.as_ref());
                if let Some(frame) = receiver.pop_ready() {
                    break Ok::<_, anyhow::Error>(frame);
                }
            }
        })
        .await??;
        assert_eq!(delta.number, fence.number);
        assert!(receiver.recovered > 0);
        assert_eq!(
            decoder.apply_with_video(window, &delta, Some(codec.as_ref()))?,
            FrameStatus::Applied
        );
        assert_eq!(decoder.image().unwrap(), &image);
        client.close();
        accept.abort();
        return Ok(());
    }
    // Leave the window static: host should emit a full lossless recovery frame.
    let Body::FrameUpdate(recovery) =
        tokio::time::timeout(WAIT, client.channels.graphics.rx.receive()).await??
    else {
        panic!("expected lossless recovery frame");
    };
    assert!(recovery.full);
    assert!(recovery.video.is_none());
    assert_eq!(
        decoder.apply_with_video(window, &recovery, Some(codec.as_ref()))?,
        FrameStatus::Applied
    );
    assert_eq!(decoder.image().unwrap(), last_video_image.as_ref().unwrap());

    // Feed real control messages while the graphics writer sends large frames.
    // Keep checking reference continuity even while the host lowers its rate.
    let report = sra_protocol::VideoQuality {
        window: Some(WindowId { value: window }),
        duration_ms: 500,
        received: 24,
        submitted: 10,
        late: 12,
        backlogged: 9,
        queue_p90_us: 70000,
    };
    let mut phase = 0;
    let mut last_report = None;
    let stats = tokio::time::timeout(Duration::from_secs(9), async {
        loop {
            if let Some(stats) = platform.latest_video_stats() {
                break Ok::<_, anyhow::Error>(stats);
            }
            if last_report
                .is_none_or(|t: std::time::Instant| t.elapsed() >= Duration::from_millis(480))
            {
                client
                    .channels
                    .control
                    .tx
                    .send(Body::VideoQuality(report))
                    .await?;
                last_report = Some(std::time::Instant::now());
            }
            phase += 1;
            let image = make_video(phase)?;
            platform.set_image(window, image);
            host.notify_frame_ready();
            let Body::FrameUpdate(v) = client.channels.graphics.rx.receive().await? else {
                panic!("expected frame")
            };
            assert_eq!(
                decoder.apply_with_video(window, &v, Some(codec.as_ref()))?,
                FrameStatus::Applied
            );
        }
    })
    .await??;
    eprintln!(
        "SRA_QOS fps={} reports={} paced={} frames={}",
        stats.target_fps, stats.quality_reports, stats.paced_frames, stats.frames
    );
    assert!(stats.quality_reports >= 4);
    assert_eq!(stats.target_fps, 24);
    assert!(stats.bitrate_percent <= 60);
    assert!(stats.paced_frames > 0 && stats.pacing_us > 0);
    assert_eq!(stats.client_skipped, stats.quality_reports * 14);

    client.close();
    accept.abort();
    Ok(())
}

#[tokio::test]
async fn stream_resync_resends_full_frame_for_visible_window_only() -> Result<()> {
    let local = SocketAddr::from((Ipv4Addr::LOCALHOST, 0));
    let host_key = Identity::generate();
    let host_id = host_key.id();
    let client_key = Identity::generate();
    let listener = sra_transport::listen(local, &host_key)?;
    let address = listener.local_addr()?;

    let platform = Arc::new(MockPlatform::default());
    platform.add_app("editor", "Editor");
    platform.add_app("private", "Private");
    let _ = platform.launch(&AppId {
        value: "private".into(),
    })?;
    let private_window = platform
        .windows()?
        .into_iter()
        .find(|w| w.app.value == "private")
        .and_then(|w| w.window.window)
        .context("private window")?
        .value;

    let host = Arc::new(Host::new(host_key, Trust::default(), platform));
    host.set_policy(
        client_key.id(),
        PeerPolicy {
            apps: AppAccessPolicy::Selected(["editor".into()].into()),
            ..PeerPolicy::default()
        },
    );
    let host_code = Arc::new(AtomicU32::new(0));
    let client_code = Arc::new(AtomicU32::new(0));
    let host_task = {
        let host = host.clone();
        let host_code = host_code.clone();
        tokio::spawn(async move {
            let incoming = listener.accept().await.context("accept")?;
            let connection = incoming.await?;
            host.serve(connection, approve(host_code)).await
        })
    };

    let endpoint = sra_transport::client(local)?;
    let mut client = Client::connect(
        &endpoint,
        address,
        host_id,
        &client_key,
        &Trust::default(),
        display_code(client_code),
        None,
    )
    .await?;

    client.channels.control.tx.send(launch("editor")).await?;
    let Body::WindowCreate(surface) =
        until(&mut client, |b| matches!(b, Body::WindowCreate(_))).await?
    else {
        unreachable!()
    };
    let window = surface.window.unwrap().value;

    let Body::FrameUpdate(first) =
        tokio::time::timeout(WAIT, client.channels.graphics.rx.receive()).await??
    else {
        panic!("expected initial frame");
    };
    assert_eq!(first.window.unwrap().value, window);
    assert!(first.full);

    // Resync for an unshared window must be ignored.
    client
        .channels
        .control
        .tx
        .send(Body::StreamResync(sra_protocol::Stream {
            window: Some(WindowId {
                value: private_window,
            }),
            stream: Some(sra_protocol::StreamId {
                value: private_window,
            }),
        }))
        .await?;
    let unexpected = tokio::time::timeout(
        Duration::from_millis(200),
        client.channels.graphics.rx.receive(),
    )
    .await;
    assert!(
        unexpected.is_err(),
        "unshared window resync must not produce frames"
    );

    // Resync for the visible window must resend a full frame even while static.
    client
        .channels
        .control
        .tx
        .send(Body::StreamResync(sra_protocol::Stream {
            window: Some(WindowId { value: window }),
            stream: Some(sra_protocol::StreamId { value: window }),
        }))
        .await?;
    let Body::FrameUpdate(resent) =
        tokio::time::timeout(WAIT, client.channels.graphics.rx.receive()).await??
    else {
        panic!("expected resent frame after StreamResync");
    };
    assert_eq!(resent.window.unwrap().value, window);
    assert!(resent.full);

    client.close();
    host_task.abort();
    Ok(())
}
