use super::*;
use std::ffi::CString;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::mpsc;

extern "C" fn event(context: *mut c_void, json: *const u8, length: usize) {
    let events = unsafe { &*context.cast::<mpsc::Sender<Value>>() };
    let bytes = unsafe { std::slice::from_raw_parts(json, length) };
    let _ = events.send(serde_json::from_slice(bytes).unwrap());
}

#[test]
fn trusted_client_never_pairs_after_revocation() -> anyhow::Result<()> {
    with_event_handle(check_trusted_client)
}

#[test]
fn cross_network_prefers_direct_then_relays_without_bypassing_trust() -> anyhow::Result<()> {
    with_event_handle(|handle, events| {
        let node = unsafe { &*handle };
        let localhost = SocketAddr::from((Ipv4Addr::LOCALHOST, 0));
        let host_identity = Identity::generate();
        let host_id = host_identity.id();
        let relay_identity = Identity::generate();
        let host_trust = Trust::default();
        let prompts = Arc::new(AtomicUsize::new(0));
        let (direct, relay, unavailable, _blackhole) = node.runtime.block_on(async {
            let endpoint = sra_transport::listen(localhost, &host_identity)?;
            let direct = endpoint.local_addr()?;
            let server = sra_transport::listen(localhost, &relay_identity)?;
            let relay = Relay {
                address: server.local_addr()?,
                id: relay_identity.id(),
            };
            tokio::spawn(sra_relay::serve(
                server,
                [host_id, node.identity.id()].into(),
            ));
            let host = Host::new(
                host_identity.clone(),
                host_trust.clone(),
                Arc::new(MockPlatform::default()),
            );
            let (idle_tx, mut idle_rx) = tokio::sync::mpsc::channel(1);
            let approval: Approval = {
                let prompts = prompts.clone();
                Arc::new(move |_| {
                    prompts.fetch_add(1, Ordering::Relaxed);
                    Box::pin(async { true })
                })
            };
            tokio::spawn(async move {
                while let Some(incoming) = endpoint.accept().await {
                    if let Ok(connection) = incoming.await {
                        let _ = host.serve(connection, approval.clone()).await;
                        let _ = idle_tx.send(()).await;
                    }
                }
            });
            tokio::spawn(async move {
                let _ = relay
                    .register(&host_identity, direct, &Bridges::default(), |_| false)
                    .await;
            });
            tokio::time::timeout(Duration::from_secs(5), async {
                let client = sra_transport::client(localhost)?;
                let paired = sra_session::Client::connect(
                    &client,
                    direct,
                    host_id,
                    &node.identity,
                    &node.trust,
                    Arc::new(|_, _| {}),
                    None,
                )
                .await?;
                paired.close();
                idle_rx
                    .recv()
                    .await
                    .ok_or_else(|| anyhow::anyhow!("host stopped"))?;
                let bridge = tokio::net::UdpSocket::bind(localhost).await?;
                loop {
                    if let Ok(route) = relay
                        .route(&node.identity, host_id, bridge.local_addr()?)
                        .await
                    {
                        drop(route);
                        break;
                    }
                    tokio::time::sleep(Duration::from_millis(10)).await;
                }
                anyhow::Ok(())
            })
            .await??;
            let blackhole = tokio::net::UdpSocket::bind(localhost).await?;
            anyhow::Ok((direct, relay, blackhole.local_addr()?, blackhole))
        })?;

        let relay_address = CString::new(relay.address.to_string())?;
        let relay_id = CString::new(hex::encode(relay.id))?;
        let peer = CString::new(hex::encode(host_id))?;
        assert_eq!(
            unsafe { sra_set_relay(handle, relay_address.as_ptr(), relay_id.as_ptr()) },
            0
        );
        let addresses = CString::new(json!({"lan": unavailable, "direct": [direct]}).to_string())?;
        let start = |addresses: &CString| unsafe {
            sra_start_client_network(handle, peer.as_ptr(), addresses.as_ptr(), true)
        };
        assert_eq!(start(&addresses), 0);
        let next = || events.recv_timeout(Duration::from_secs(8));
        let connected = next()?;
        assert_eq!(connected["event"], "connected");
        assert_eq!(connected["data"]["path"], "direct");
        assert!(
            node.client
                .lock()
                .unwrap()
                .as_ref()
                .unwrap()
                .submit(client::Command::Disconnect)
        );
        loop {
            if next()?["event"] == "disconnected" {
                break;
            }
        }
        node.runtime.block_on(async {
            tokio::time::timeout(Duration::from_secs(3), async {
                while node
                    .client
                    .lock()
                    .unwrap()
                    .as_ref()
                    .is_some_and(|client| !client.is_closed())
                {
                    tokio::time::sleep(Duration::from_millis(5)).await;
                }
            })
            .await
        })?;

        let addresses = CString::new(json!({"direct": [unavailable]}).to_string())?;
        assert_eq!(start(&addresses), 0);
        let connected = next()?;
        assert_eq!(connected["event"], "connected");
        assert_eq!(connected["data"]["path"], "relay");
        host_trust.revoke(&node.identity.id())?;
        loop {
            let value = next()?;
            assert_ne!(value["event"], "pairing");
            if value["event"] == "error" {
                assert_eq!(value["data"]["code"], SRA_ERR_NOT_PAIRED);
                break;
            }
        }
        assert_eq!(prompts.load(Ordering::Relaxed), 1);
        Ok(())
    })
}

#[test]
fn fetch_catalogs_from_two_paired_hosts_without_repairing() -> anyhow::Result<()> {
    with_event_handle(|handle, events| {
        let client = unsafe { &*handle };
        let local = SocketAddr::from((Ipv4Addr::LOCALHOST, 0));
        let prompts = Arc::new(AtomicUsize::new(0));
        let hosts = client.runtime.block_on(async {
            let mut hosts = Vec::new();
            for label in ["Desk", "Studio"] {
                let identity = Identity::generate();
                let peer = identity.id();
                let trust = Trust::default();
                let platform = Arc::new(MockPlatform::default());
                platform.set_wallpaper_preview(vec![125; 32 * 20 * 4]);
                platform.add_app("editor", label);
                platform.add_app("private", "Not shared");
                let host = Host::new(identity.clone(), trust.clone(), platform);
                host.set_policy(
                    client.identity.id(),
                    serde_json::from_str(r#"{"apps":{"selected":["editor"]}}"#)?,
                );
                let listener = sra_transport::listen(local, &identity)?;
                let address = listener.local_addr()?;
                let (done, first_done) = oneshot::channel();
                let prompts = prompts.clone();
                tokio::spawn(async move {
                    let approval: Approval = Arc::new(move |_| {
                        prompts.fetch_add(1, Ordering::Relaxed);
                        Box::pin(async { true })
                    });
                    let mut done = Some(done);
                    while let Some(incoming) = listener.accept().await {
                        if let Ok(connection) = incoming.await {
                            let _ = host.serve(connection, approval.clone()).await;
                            if let Some(done) = done.take() {
                                let _ = done.send(());
                            }
                        }
                    }
                });
                let endpoint = sra_transport::client(local)?;
                let paired = sra_session::Client::connect(
                    &endpoint,
                    address,
                    peer,
                    &client.identity,
                    &client.trust,
                    Arc::new(|_, _| {}),
                    None,
                )
                .await?;
                paired.close();
                tokio::time::timeout(Duration::from_secs(5), first_done).await??;
                hosts.push((
                    CString::new(address.to_string())?,
                    CString::new(hex::encode(peer))?,
                    label,
                    trust,
                ));
            }
            anyhow::Ok(hosts)
        })?;
        for (address, peer, _, _) in &hosts {
            assert_eq!(
                unsafe { sra_fetch_catalog(handle, address.as_ptr(), peer.as_ptr()) },
                0
            );
        }
        let mut received = HashMap::new();
        for _ in 0..2 {
            let event = events.recv_timeout(Duration::from_secs(6))?;
            assert_eq!(event["event"], "catalog");
            assert_eq!(event["data"]["list"]["response"], true);
            assert!(event["data"]["list"].get("wallpaper_rgba").is_none());
            let apps = event["data"]["list"]["apps"].as_array().unwrap();
            assert_eq!(apps.len(), 1);
            assert_eq!(apps[0]["app"]["value"], "editor");
            received.insert(
                event["data"]["peer"].as_str().unwrap().to_owned(),
                apps[0]["name"].as_str().unwrap().to_owned(),
            );
        }
        for (_, peer, label, _) in &hosts {
            assert_eq!(received[peer.to_str()?], *label);
        }
        let (address, peer, _, trust) = &hosts[0];
        trust.revoke(&client.identity.id())?;
        assert_eq!(
            unsafe { sra_fetch_catalog(handle, address.as_ptr(), peer.as_ptr()) },
            0
        );
        let event = events.recv_timeout(Duration::from_secs(6))?;
        assert_eq!(event["event"], "catalog");
        assert_eq!(event["data"]["peer"], peer.to_str()?);
        assert_eq!(event["data"]["code"], SRA_ERR_NOT_PAIRED);
        assert_eq!(prompts.load(Ordering::Relaxed), 2);
        Ok(())
    })
}
fn with_event_handle(
    check: impl FnOnce(*mut SraHandle, mpsc::Receiver<Value>) -> anyhow::Result<()>,
) -> anyhow::Result<()> {
    let (events, rx) = mpsc::channel::<Value>();
    let handle = unsafe {
        sra_create(
            std::ptr::null(),
            std::ptr::null(),
            Some(event),
            None,
            std::ptr::from_ref(&events).cast_mut().cast(),
        )
    };
    assert!(!handle.is_null());
    let result = check(handle, rx);
    unsafe { sra_destroy(handle) };
    result
}

#[test]
fn sealed_trust_save_failure_is_reported_at_pairing() -> anyhow::Result<()> {
    extern "C" fn fail_save(_: *mut c_void, _: *const u8, _: usize) -> i32 {
        -1
    }

    let (events, rx) = mpsc::channel::<Value>();
    let host = unsafe {
        sra_create_with_trust(
            std::ptr::null(),
            std::ptr::null(),
            0,
            Some(fail_save),
            Some(event),
            None,
            std::ptr::from_ref(&events).cast_mut().cast(),
        )
    };
    assert!(!host.is_null());
    let result = with_event_handle(|client, client_events| {
        assert_eq!(
            unsafe { sra_start_host(host, 0, c"Host".as_ptr(), None, std::ptr::null_mut()) },
            0
        );
        let started = until(&rx, "host_started")?;
        let address = CString::new(format!("127.0.0.1:{}", started["data"]["port"]))?;
        let peer = CString::new(hex::encode(unsafe { (*host).identity.id() }))?;
        assert_eq!(
            unsafe { sra_start_client(client, address.as_ptr(), peer.as_ptr()) },
            0
        );
        let on_host = until(&rx, "pairing")?;
        let on_client = until(&client_events, "pairing")?;
        assert!(on_client["data"].get("token").is_none());
        let token = on_host["data"]["token"].as_u64().unwrap();
        assert_eq!(unsafe { sra_pair_approve(host, token, true) }, 0);
        let failure = until(&rx, "host_connection_error")?;
        assert_eq!(failure["data"]["phase"], "pairing");
        assert_eq!(failure["data"]["reason"], "trust_persistence");
        until(&client_events, "error")?;
        assert!(!unsafe { sra_peer_is_trusted(client, peer.as_ptr()) });
        Ok(())
    });
    unsafe { sra_destroy(host) };
    result
}

fn until(events: &mpsc::Receiver<Value>, kind: &str) -> anyhow::Result<Value> {
    for _ in 0..20 {
        let event = events.recv_timeout(Duration::from_secs(5))?;
        if event["event"] == kind {
            return Ok(event);
        }
    }
    anyhow::bail!("missing {kind}");
}

extern "C" fn mac_window_snapshot(
    context: *mut c_void,
    operation: *const u8,
    operation_len: usize,
    _: *const u8,
    _: usize,
    reply: SraReply,
    reply_context: *mut c_void,
) -> i32 {
    let operation = unsafe { std::slice::from_raw_parts(operation, operation_len) };
    let response: &[u8] = match operation {
        b"capabilities" => {
            br#"["Qoi","Lz4","Input","WindowContext","WindowResizeSync","Files","SharedDrive"]"#
        }
        b"windows" => unsafe { *context.cast::<&[u8]>() },
        b"remote_input_allowed" => b"false",
        _ => return 0,
    };
    reply(reply_context, response.as_ptr(), response.len())
}

#[test]
fn mac_window_snapshot_allows_pairing_then_trusted_session() -> anyhow::Result<()> {
    static SNAPSHOTS: [(&[u8], &str); 3] = [
        (b"[]", "ready"),
        (
            br#"[{"app":{"value":"example"},"window":{"window":{"value":1},"instance":{"value":2},"parent":null,"title":"Example","bounds":{"x":0,"y":0,"width":640,"height":480}}}]"#,
            "ready",
        ),
        (br#"{"private-fixture":"invalid snapshot"}"#, "session_setup:window_snapshot"),
    ];
    for (snapshot, expected) in &SNAPSHOTS {
        with_event_handle(|host, host_events| {
            with_event_handle(|client, client_events| {
                let context = std::ptr::from_ref(snapshot).cast_mut().cast();
                assert_eq!(
                    unsafe {
                        sra_start_host(
                            host,
                            0,
                            c"Native setup".as_ptr(),
                            Some(mac_window_snapshot),
                            context,
                        )
                    },
                    0
                );
                let started = until(&host_events, "host_started")?;
                let routes = CString::new(format!(
                    r#"{{"lan":"127.0.0.1:{}"}}"#,
                    started["data"]["port"]
                ))?;
                let peer = CString::new(hex::encode(unsafe { (*host).identity.id() }))?;
                let mut outcomes = Vec::new();
                for trusted_only in [false, true] {
                    assert_eq!(
                        unsafe {
                            sra_start_client_network_resume(
                                client,
                                peer.as_ptr(),
                                routes.as_ptr(),
                                trusted_only,
                                std::ptr::null(),
                            )
                        },
                        0
                    );
                    if !trusted_only {
                        let host_prompt = until(&host_events, "pairing")?;
                        let client_prompt = until(&client_events, "pairing")?;
                        assert_eq!(host_prompt["data"]["code"], client_prompt["data"]["code"]);
                        assert!(client_prompt["data"].get("token").is_none());
                        let token = host_prompt["data"]["token"].as_u64().unwrap();
                        assert_eq!(unsafe { sra_pair_approve(host, token, true) }, 0);
                    }
                    let host_outcome = host_events.recv_timeout(Duration::from_secs(5))?;
                    let ready = host_outcome["event"] == "host_peer"
                        && host_outcome["data"]["connected"] == true;
                    outcomes.push(if ready {
                        "ready".to_string()
                    } else {
                        format!(
                            "{}:{}",
                            host_outcome["data"]["phase"].as_str().unwrap_or_default(),
                            host_outcome["data"]["reason"].as_str().unwrap_or_default()
                        )
                    });
                    assert!(unsafe { sra_peer_is_trusted(client, peer.as_ptr()) });
                    if ready {
                        let mut session_ready = false;
                        for _ in 0..10 {
                            let protocol = client_events.recv_timeout(Duration::from_secs(5))?;
                            assert_ne!(protocol["event"], "pairing");
                            assert!(
                                protocol["data"].get("WindowCreate").is_none(),
                                "window sharing is not authorized"
                            );
                            if protocol["data"]["SessionReady"].is_object() {
                                session_ready = true;
                                break;
                            }
                        }
                        assert!(session_ready, "client did not receive SessionReady");
                    } else if *expected != "ready" {
                        loop {
                            let event = client_events.recv_timeout(Duration::from_secs(5))?;
                            assert_ne!(event["event"], "pairing");
                            let reason = match event["event"].as_str() {
                                Some("error") => &event["reason"],
                                Some("reconnecting") => &event["data"]["reason"],
                                _ => continue,
                            };
                            assert_eq!(reason, "window_snapshot");
                            assert!(!event.to_string().contains("private-fixture"));
                            break;
                        }
                    }
                    unsafe { sra_client_send(client, c"{\"command\":\"disconnect\"}".as_ptr()) };
                    if ready {
                        let disconnected = until(&host_events, "host_peer")?;
                        assert_eq!(disconnected["data"]["connected"], false);
                    }
                    let node = unsafe { &*client };
                    node.runtime.block_on(async {
                        tokio::time::timeout(Duration::from_secs(5), async {
                            while node
                                .client
                                .lock()
                                .unwrap()
                                .as_ref()
                                .is_some_and(|current| !current.is_closed())
                            {
                                tokio::time::sleep(Duration::from_millis(5)).await;
                            }
                        })
                        .await
                    })?;
                }
                assert_eq!(outcomes, [*expected, *expected]);
                Ok(())
            })
        })?;
    }
    Ok(())
}

#[test]
fn host_decline_and_timeout_leave_pairing_untrusted() -> anyhow::Result<()> {
    for expected in [SRA_ERR_PAIRING_DECLINED, SRA_ERR_PAIRING_EXPIRED] {
        with_event_handle(|host, host_events| {
            with_event_handle(|client, client_events| {
                assert_eq!(
                    unsafe {
                        sra_start_host(host, 0, c"Pairing".as_ptr(), None, std::ptr::null_mut())
                    },
                    0
                );
                let started = until(&host_events, "host_started")?;
                let address = CString::new(format!("127.0.0.1:{}", started["data"]["port"]))?;
                let peer = CString::new(hex::encode(unsafe { (*host).identity.id() }))?;
                let client_peer = CString::new(hex::encode(unsafe { (*client).identity.id() }))?;
                assert_eq!(
                    unsafe { sra_start_client(client, address.as_ptr(), peer.as_ptr()) },
                    0
                );
                let host_prompt = until(&host_events, "pairing")?;
                let client_prompt = until(&client_events, "pairing")?;
                assert_eq!(host_prompt["data"]["code"], client_prompt["data"]["code"]);
                let token = host_prompt["data"]["token"].as_u64().unwrap();
                assert!(client_prompt["data"].get("token").is_none());
                if expected == SRA_ERR_PAIRING_DECLINED {
                    assert_eq!(unsafe { sra_pair_approve(host, token, false) }, 0);
                }
                let failure = client_events.recv_timeout(Duration::from_secs(35))?;
                assert_eq!(failure["event"], "error", "{failure}");
                assert_eq!(failure["data"]["code"], expected, "{failure}");
                let host_failure = until(&host_events, "host_connection_error")?;
                assert_eq!(host_failure["data"]["phase"], "pairing");
                assert_eq!(
                    host_failure["data"]["reason"],
                    if expected == SRA_ERR_PAIRING_DECLINED {
                        "declined"
                    } else {
                        "expired"
                    }
                );
                assert_eq!(unsafe { sra_pair_approve(host, token, true) }, -1);
                assert!(!unsafe { sra_peer_is_trusted(host, client_peer.as_ptr()) });
                assert!(!unsafe { sra_peer_is_trusted(client, peer.as_ptr()) });
                Ok(())
            })
        })?;
    }
    Ok(())
}

#[test]
fn outbound_pairing_does_not_approve_inbound_pairing() -> anyhow::Result<()> {
    with_event_handle(|a, a_events| {
        with_event_handle(|b, b_events| {
            let start_host = |handle, events: &mpsc::Receiver<Value>| -> anyhow::Result<_> {
                assert_eq!(
                    unsafe {
                        sra_start_host(handle, 0, c"Pairing".as_ptr(), None, std::ptr::null_mut())
                    },
                    0
                );
                let started = until(events, "host_started")?;
                let address = CString::new(format!("127.0.0.1:{}", started["data"]["port"]))?;
                let peer = CString::new(hex::encode(unsafe { (*handle).identity.id() }))?;
                Ok((address, peer))
            };
            let (a_address, a_peer) = start_host(a, &a_events)?;
            let (b_address, b_peer) = start_host(b, &b_events)?;
            assert_eq!(
                unsafe { sra_start_client(a, b_address.as_ptr(), b_peer.as_ptr()) },
                0
            );
            let b_prompt = until(&b_events, "pairing")?;
            let a_code = until(&a_events, "pairing")?;
            assert_eq!(b_prompt["data"]["code"], a_code["data"]["code"]);
            let b_token = b_prompt["data"]["token"].as_u64().unwrap();
            assert_eq!(unsafe { sra_pair_approve(b, b_token, true) }, 0);
            until(&a_events, "connected")?;

            assert!(unsafe { sra_peer_is_trusted_for(a, b_peer.as_ptr(), false) });
            assert!(!unsafe { sra_peer_is_trusted_for(a, b_peer.as_ptr(), true) });
            assert!(unsafe { sra_peer_is_trusted_for(b, a_peer.as_ptr(), true) });
            assert!(!unsafe { sra_peer_is_trusted_for(b, a_peer.as_ptr(), false) });
            assert_eq!(
                unsafe { sra_start_client_trusted(b, a_address.as_ptr(), a_peer.as_ptr()) },
                SRA_ERR_NOT_PAIRED
            );

            let host = unsafe { &*a };
            let client = unsafe { &*b };
            let legacy_trust =
                Trust::with_persistence(&hex::encode(host.identity.public_key()), |_| Ok(()))?;
            let refused = client.runtime.block_on(async {
                let endpoint = sra_transport::client((Ipv4Addr::LOCALHOST, 0).into())?;
                let result = sra_session::Client::connect_trusted(
                    &endpoint,
                    a_address.to_str()?.parse()?,
                    host.identity.id(),
                    &client.identity,
                    &legacy_trust,
                    None,
                )
                .await;
                anyhow::Ok(result.err().is_some_and(|err| err.is::<NotPaired>()))
            })?;
            assert!(
                refused,
                "A must require local approval even if B already trusts A"
            );

            let routes = CString::new(
                json!({"direct": [a_address.to_str()?], "tailscale": "100.64.0.42:4242"})
                    .to_string(),
            )?;
            assert_eq!(
                unsafe { sra_start_client_network(b, a_peer.as_ptr(), routes.as_ptr(), false) },
                0
            );
            let a_prompt = until(&a_events, "pairing")?;
            let b_code = until(&b_events, "pairing")?;
            assert_eq!(a_prompt["data"]["role"], "host");
            assert_eq!(a_prompt["data"]["code"], b_code["data"]["code"]);
            let a_token = a_prompt["data"]["token"].as_u64().unwrap();
            assert_eq!(unsafe { sra_pair_approve(a, a_token, false) }, 0);
            assert_eq!(
                until(&b_events, "error")?["data"]["code"],
                SRA_ERR_PAIRING_DECLINED
            );
            assert!(unsafe { sra_peer_is_trusted_for(a, b_peer.as_ptr(), false) });
            assert!(!unsafe { sra_peer_is_trusted_for(a, b_peer.as_ptr(), true) });
            Ok(())
        })
    })
}

#[test]
fn stopping_host_releases_its_udp_port_with_a_live_connection() -> anyhow::Result<()> {
    with_event_handle(|handle, events| {
        let name = c"Port reuse test";
        let start = |port| unsafe {
            sra_start_host(handle, port, name.as_ptr(), None, std::ptr::null_mut())
        };
        assert_eq!(start(0), 0);
        let started = until(&events, "host_started")?;
        let port = started["data"]["port"].as_u64().unwrap() as u16;
        let node = unsafe { &*handle };
        let (client, connection, channels) = node.runtime.block_on(async {
            let client = sra_transport::client((Ipv4Addr::LOCALHOST, 0).into())?;
            let connection = sra_transport::connect(
                &client,
                (Ipv4Addr::LOCALHOST, port).into(),
                node.identity.id(),
            )
            .await?;
            let channels = tokio::time::timeout(Duration::from_secs(5), async {
                let mut channels = sra_transport::Channels::establish(&connection, false).await?;
                anyhow::ensure!(matches!(
                    channels.control.rx.receive().await?,
                    sra_protocol::Body::DevicePair(_)
                ));
                anyhow::Ok(channels)
            })
            .await??;
            anyhow::Ok((client, connection, channels))
        })?;
        assert!(connection.close_reason().is_none());
        assert_eq!(unsafe { sra_stop_host(handle) }, 0);
        unsafe { sra_wait_host_stopped(handle) };
        drop(std::net::UdpSocket::bind((Ipv4Addr::UNSPECIFIED, port))?);
        assert_eq!(start(port), 0);
        let close = node.runtime.block_on(async {
            tokio::time::timeout(Duration::from_secs(5), connection.closed()).await
        })?;
        anyhow::ensure!(
            matches!(close, quinn::ConnectionError::ApplicationClosed(_)),
            "unexpected peer close after stopping host: {close:?}"
        );
        drop((client, connection, channels));
        Ok(())
    })
}

#[test]
fn accepted_pairing_when_host_is_busy() -> anyhow::Result<()> {
    with_event_handle(|host, host_events| {
        assert_eq!(
            unsafe {
                sra_start_host(
                    host,
                    0,
                    c"Pairing test".as_ptr(),
                    None,
                    std::ptr::null_mut(),
                )
            },
            0
        );
        let started = until(&host_events, "host_started")?;
        let port = started["data"]["port"].as_u64().unwrap();
        let address = CString::new(format!("127.0.0.1:{port}"))?;
        let host_id = unsafe { (*host).identity.id() };
        let peer = CString::new(hex::encode(host_id))?;
        let accept = |client, events: &mpsc::Receiver<Value>| -> anyhow::Result<()> {
            assert_eq!(
                unsafe { sra_start_client(client, address.as_ptr(), peer.as_ptr()) },
                0
            );
            let on_host = until(&host_events, "pairing")?;
            let on_client = until(events, "pairing")?;
            assert_eq!(on_host["data"]["code"], on_client["data"]["code"]);
            assert!(on_client["data"].get("token").is_none());
            let token = on_host["data"]["token"].as_u64().unwrap();
            assert_eq!(unsafe { sra_pair_approve(host, token, true) }, 0);
            Ok(())
        };
        with_event_handle(|first, first_events| {
            accept(first, &first_events)?;
            until(&first_events, "connected")?;
            let active = until(&host_events, "host_peer")?;
            assert_eq!(active["data"]["connected"], true);
            with_event_handle(|second, second_events| {
                accept(second, &second_events)?;
                let error = until(&second_events, "error")?;
                assert_eq!(error["data"]["code"], SRA_ERR_HOST_BUSY);
                let failure = until(&host_events, "host_connection_error")?;
                assert_eq!(failure["data"]["phase"], "admission");
                assert_eq!(failure["data"]["reason"], "busy");
                assert_eq!(
                    failure["data"]["host_generation"],
                    started["data"]["host_generation"]
                );
                let client = CString::new(hex::encode(unsafe { (*second).identity.id() }))?;
                assert!(unsafe { sra_peer_is_trusted(host, client.as_ptr()) });
                assert!(unsafe { sra_peer_is_trusted(second, peer.as_ptr()) });
                assert_eq!(
                    unsafe { sra_client_send(first, c"{\"command\":\"list_apps\"}".as_ptr()) },
                    0
                );
                for _ in 0..10 {
                    let protocol = until(&first_events, "protocol")?;
                    if protocol["data"]["AppList"].is_object() {
                        return Ok(());
                    }
                }
                anyhow::bail!("active client did not receive its catalog");
            })
        })
    })
}

#[test]
fn host_relay_edits_keep_saved_direct_address_and_session() -> anyhow::Result<()> {
    with_event_handle(|host, host_events| {
        with_event_handle(|client, client_events| {
            let host_node = unsafe { &*host };
            let client_node = unsafe { &*client };
            let host_id = host_node.identity.id();
            let local = SocketAddr::from((Ipv4Addr::LOCALHOST, 0));
            let within = Duration::from_secs(5);
            let start_relay = || {
                host_node.runtime.block_on(async {
                    let identity = Identity::generate();
                    let server = sra_transport::listen(local, &identity)?;
                    let relay = Relay {
                        address: server.local_addr()?,
                        id: identity.id(),
                    };
                    tokio::spawn(sra_relay::serve(
                        server,
                        [host_id, client_node.identity.id()].into(),
                    ));
                    anyhow::Ok(relay)
                })
            };
            let set_relay = |relay: Relay| -> anyhow::Result<()> {
                let address = CString::new(relay.address.to_string())?;
                let id = CString::new(hex::encode(relay.id))?;
                assert_eq!(
                    unsafe { sra_set_relay(host, address.as_ptr(), id.as_ptr()) },
                    0
                );
                Ok(())
            };
            let wait = |events: &mpsc::Receiver<Value>,
                        matches: fn(&Value) -> bool|
             -> anyhow::Result<Value> {
                let deadline = std::time::Instant::now() + within;
                loop {
                    let event = events.recv_timeout(
                        deadline.saturating_duration_since(std::time::Instant::now()),
                    )?;
                    anyhow::ensure!(
                        event["event"] != "error" && event["event"] != "reconnecting",
                        "{event}"
                    );
                    if matches(&event) {
                        return Ok(event);
                    }
                }
            };
            let list_apps = || -> anyhow::Result<()> {
                assert_eq!(
                    unsafe { sra_client_send(client, c"{\"command\":\"list_apps\"}".as_ptr()) },
                    0
                );
                wait(&client_events, |event| {
                    event["event"] == "protocol" && event["data"]["AppList"].is_object()
                })?;
                Ok(())
            };

            assert_eq!(
                unsafe {
                    sra_start_host(
                        host,
                        0,
                        c"Live relay test".as_ptr(),
                        None,
                        std::ptr::null_mut(),
                    )
                },
                0
            );
            let started = wait(&host_events, |event| event["event"] == "host_started")?;
            let generation = started["data"]["host_generation"].as_u64().unwrap();
            let port = u16::try_from(started["data"]["port"].as_u64().unwrap())?;
            let saved_address = SocketAddr::from((Ipv4Addr::LOCALHOST, port));
            let address = CString::new(saved_address.to_string())?;
            let peer = CString::new(hex::encode(host_id))?;
            assert_eq!(
                unsafe { sra_start_client(client, address.as_ptr(), peer.as_ptr()) },
                0
            );
            let prompt = wait(&host_events, |event| event["event"] == "pairing")?;
            let client_prompt = wait(&client_events, |event| event["event"] == "pairing")?;
            assert_eq!(prompt["data"]["code"], client_prompt["data"]["code"]);
            let token = prompt["data"]["token"].as_u64().unwrap();
            assert_eq!(unsafe { sra_pair_approve(host, token, true) }, 0);
            let connected = wait(&client_events, |event| event["event"] == "connected")?;
            assert_eq!(connected["data"]["path"], "direct");
            list_apps()?;

            let first = start_relay()?;
            let second = start_relay()?;
            let probe_relay = |relay: Relay| {
                client_node.runtime.block_on(async {
                    tokio::time::timeout(within, async {
                        let addresses = network::Addresses::default();
                        loop {
                            if let Ok(route) = network::connect(
                                &addresses,
                                Some(relay),
                                &client_node.identity,
                                host_id,
                                false,
                            )
                            .await
                            {
                                return route;
                            }
                            tokio::time::sleep(Duration::from_millis(10)).await;
                        }
                    })
                    .await
                })
            };
            set_relay(first)?;
            let (_first_connection, mut first_path) = probe_relay(first)?;
            list_apps()?;
            set_relay(second)?;
            client_node
                .runtime
                .block_on(async { tokio::time::timeout(within, first_path.closed()).await })?;
            let (_second_connection, mut second_path) = probe_relay(second)?;
            list_apps()?;
            assert_eq!(
                unsafe { sra_set_relay(host, std::ptr::null(), std::ptr::null()) },
                0
            );
            client_node.runtime.block_on(async {
                tokio::time::timeout(within, second_path.closed()).await?;
                let probe = tokio::net::UdpSocket::bind(local).await?;
                tokio::time::timeout(within, async {
                    while second
                        .route(&client_node.identity, host_id, probe.local_addr()?)
                        .await
                        .is_ok()
                    {
                        tokio::time::sleep(Duration::from_millis(10)).await;
                    }
                    anyhow::Ok(())
                })
                .await??;
                anyhow::Ok(())
            })?;
            list_apps()?;
            assert_eq!(unsafe { sra_host_generation(host) }, generation);

            assert_eq!(
                unsafe { sra_client_send(client, c"{\"command\":\"disconnect\"}".as_ptr()) },
                0
            );
            wait(&host_events, |event| {
                event["event"] == "host_peer" && event["data"]["connected"] == false
            })?;
            client_node.runtime.block_on(async {
                let endpoint = sra_transport::client(local)?;
                let client = tokio::time::timeout(
                    within,
                    sra_session::Client::connect_trusted(
                        &endpoint,
                        saved_address,
                        host_id,
                        &client_node.identity,
                        &client_node.trust,
                        None,
                    ),
                )
                .await??;
                client.close();
                endpoint.wait_idle().await;
                anyhow::Ok(())
            })?;

            set_relay(first)?;
            let (_connection, mut forwarding) = probe_relay(first)?;
            client_node.relay.send_replace(Some(first));
            wait(&client_events, |event| event["event"] == "disconnected")?;
            client_node.runtime.block_on(async {
                tokio::time::timeout(within, async {
                    while client_node
                        .client
                        .lock()
                        .unwrap()
                        .as_ref()
                        .is_some_and(|client| !client.is_closed())
                    {
                        tokio::task::yield_now().await;
                    }
                })
                .await
            })?;
            assert_eq!(
                unsafe { sra_start_client_network(client, peer.as_ptr(), c"{}".as_ptr(), true) },
                0
            );
            let connected = wait(&client_events, |event| event["event"] == "connected")?;
            assert_eq!(connected["data"]["path"], "hole_punch");
            list_apps()?;

            set_relay(second)?;
            client_node
                .runtime
                .block_on(async { tokio::time::timeout(within, forwarding.closed()).await })?;
            let (_connection, mut forwarding) = probe_relay(second)?;
            list_apps()?;
            assert_eq!(
                unsafe { sra_set_relay(host, std::ptr::null(), std::ptr::null()) },
                0
            );
            client_node
                .runtime
                .block_on(async { tokio::time::timeout(within, forwarding.closed()).await })?;
            list_apps()?;

            assert_eq!(
                unsafe { sra_client_send(client, c"{\"command\":\"disconnect\"}".as_ptr()) },
                0
            );
            wait(&client_events, |event| event["event"] == "disconnected")?;
            client_node.runtime.block_on(async {
                let endpoint = sra_transport::client(local)?;
                let replacement = tokio::time::timeout(
                    within,
                    sra_session::Client::connect_trusted(
                        &endpoint,
                        saved_address,
                        host_id,
                        &client_node.identity,
                        &client_node.trust,
                        None,
                    ),
                )
                .await??;
                replacement.close();
                anyhow::Ok(())
            })
        })
    })
}

#[test]
fn revoke_invalidates_native_pairing_tokens_until_explicit_repair() -> anyhow::Result<()> {
    with_event_handle(|host, host_events| {
        with_event_handle(|client, client_events| {
            let host_node = unsafe { &*host };
            let client_node = unsafe { &*client };
            let host_id = host_node.identity.id();
            let client_id = client_node.identity.id();
            let host_peer = CString::new(hex::encode(host_id))?;
            let client_peer = CString::new(hex::encode(client_id))?;
            let address = host_node.runtime.block_on(async {
                let endpoint = sra_transport::listen(
                    SocketAddr::from((Ipv4Addr::LOCALHOST, 0)),
                    &host_node.identity,
                )?;
                let address = endpoint.local_addr()?;
                let server = Host::new(
                    host_node.identity.clone(),
                    host_node.trust.clone(),
                    Arc::new(MockPlatform::default()),
                );
                let approval = host_node.host_approval(0);
                tokio::spawn(async move {
                    while let Some(incoming) = endpoint.accept().await {
                        if let Ok(connection) = incoming.await {
                            let _ = server.serve(connection, approval.clone()).await;
                        }
                    }
                });
                anyhow::Ok(address)
            })?;
            let address = CString::new(address.to_string())?;
            let start =
                || unsafe { sra_start_client(client, address.as_ptr(), host_peer.as_ptr()) };
            let receive = |events: &mpsc::Receiver<Value>, event| -> anyhow::Result<Value> {
                let value = events
                    .recv_timeout(Duration::from_secs(5))
                    .map_err(|error| anyhow::anyhow!("waiting for {event}: {error}"))?;
                anyhow::ensure!(value["event"] == event, "expected {event}, got {value}");
                Ok(value)
            };
            let pair = || -> anyhow::Result<u64> {
                anyhow::ensure!(start() == 0, "could not start explicit pairing");
                let a = until(&host_events, "pairing")?;
                let b = receive(&client_events, "pairing")?;
                assert_eq!(a["data"]["code"], b["data"]["code"]);
                assert!(b["data"].get("token").is_none());
                Ok(a["data"]["token"].as_u64().unwrap())
            };

            let host_token = pair()?;
            assert_eq!(unsafe { sra_revoke_peer(host, client_peer.as_ptr()) }, 0);
            assert_eq!(unsafe { sra_pair_approve(host, host_token, true) }, -1);
            receive(&client_events, "error")?;
            assert!(!host_node.trust.knows(&client_id));
            assert!(!client_node.trust.knows(&host_id));

            let invalidated_host_token = pair()?;
            assert_eq!(unsafe { sra_revoke_peer(client, host_peer.as_ptr()) }, 0);
            receive(&client_events, "error")?;
            let closed = until(&host_events, "pairing_closed")?;
            assert_eq!(closed["data"]["token"], invalidated_host_token);
            assert_eq!(
                unsafe { sra_pair_approve(host, invalidated_host_token, true) },
                -1
            );
            assert!(!host_node.trust.knows(&client_id));
            assert!(!client_node.trust.knows(&host_id));

            let fresh_host = pair()?;
            assert_ne!(fresh_host, host_token);
            assert_ne!(fresh_host, invalidated_host_token);
            assert_eq!(unsafe { sra_pair_approve(host, fresh_host, true) }, 0);
            receive(&client_events, "connected")?;
            assert!(host_node.trust.knows(&client_id));
            assert!(client_node.trust.knows(&host_id));
            Ok(())
        })
    })
}

fn check_trusted_client(
    handle: *mut SraHandle,
    events: mpsc::Receiver<Value>,
) -> anyhow::Result<()> {
    let client = unsafe { &*handle };
    let local = SocketAddr::from((Ipv4Addr::LOCALHOST, 0));
    let identity = Identity::generate();
    let host_id = identity.id();
    let host_trust = Trust::default();
    let host = Arc::new(Host::new(
        identity.clone(),
        host_trust.clone(),
        Arc::new(MockPlatform::default()),
    ));
    let prompts = Arc::new(AtomicUsize::new(0));
    let (address, first_done) = client.runtime.block_on(async {
        let endpoint = sra_transport::listen(local, &identity)?;
        let address = endpoint.local_addr()?;
        let (done, first_done) = oneshot::channel();
        let prompts = prompts.clone();
        tokio::spawn(async move {
            let approval: Approval = Arc::new(move |_| {
                prompts.fetch_add(1, Ordering::Relaxed);
                Box::pin(async { true })
            });
            let mut done = Some(done);
            while let Some(incoming) = endpoint.accept().await {
                if let Ok(connection) = incoming.await {
                    let _ = host.serve(connection, approval.clone()).await;
                    if let Some(done) = done.take() {
                        let _ = done.send(());
                    }
                }
            }
        });
        anyhow::Ok((address, first_done))
    })?;
    let address_string = CString::new(address.to_string())?;
    let peer = CString::new(hex::encode(host_id))?;
    let start =
        || unsafe { sra_start_client_trusted(handle, address_string.as_ptr(), peer.as_ptr()) };
    assert_eq!(start(), SRA_ERR_NOT_PAIRED);
    client.runtime.block_on(async {
        tokio::time::timeout(Duration::from_secs(5), async {
            let endpoint = sra_transport::client(local)?;
            let paired = sra_session::Client::connect(
                &endpoint,
                address,
                host_id,
                &client.identity,
                &client.trust,
                Arc::new(|_, _| {}),
                None,
            )
            .await?;
            paired.close();
            first_done.await?;
            anyhow::Ok(())
        })
        .await
    })??;
    assert_eq!(start(), 0);
    let next = || events.recv_timeout(Duration::from_secs(5));
    assert_eq!(next()?["event"], "connected");
    let next_matching = |matches: fn(&Value) -> bool| -> anyhow::Result<Value> {
        for _ in 0..10 {
            let value = next()?;
            assert_ne!(value["event"], "disconnected");
            if matches(&value) {
                return Ok(value);
            }
        }
        anyhow::bail!("missing expected event")
    };
    let name = c"Local sharing test";
    for _ in 0..2 {
        assert_eq!(
            unsafe { sra_start_host(handle, 0, name.as_ptr(), None, std::ptr::null_mut()) },
            0
        );
        let started = next_matching(|value| value["event"] == "host_started")?;
        assert_eq!(
            started["data"]["host_generation"].as_u64(),
            Some(unsafe { sra_host_generation(handle) })
        );
        assert_eq!(unsafe { sra_stop_host(handle) }, 0);
        assert_eq!(unsafe { sra_host_generation(handle) }, 0);
    }
    assert_eq!(
        unsafe { sra_client_send(handle, c"{\"command\":\"list_apps\"}".as_ptr()) },
        0
    );
    next_matching(|value| value["event"] == "protocol" && value["data"]["AppList"].is_object())?;
    host_trust.revoke(&client.identity.id())?;
    let mut disconnected = false;
    for _ in 0..10 {
        let value = next()?;
        match value["event"].as_str() {
            Some("error") => {
                assert_eq!(value["data"]["code"], SRA_ERR_NOT_PAIRED);
                assert!(disconnected);
                assert_eq!(prompts.load(Ordering::Relaxed), 1);
                assert!(client.trust.knows(&host_id));
                assert_eq!(unsafe { sra_host_generation(handle) }, 0);
                assert_eq!(unsafe { sra_revoke_peer(handle, peer.as_ptr()) }, 0);
                assert!(!client.trust.knows(&host_id));
                assert_eq!(start(), SRA_ERR_NOT_PAIRED);
                return Ok(());
            }
            Some("pairing" | "connected") => panic!("unexpected event: {value}"),
            Some("disconnected") => disconnected = true,
            _ => {}
        }
    }
    anyhow::bail!("missing not-paired error")
}

#[test]
fn saved_session_resumes_on_a_later_connection() -> anyhow::Result<()> {
    check_saved_session(false)
}

#[test]
fn auto_reconnect_resumes_after_forced_quic_close() -> anyhow::Result<()> {
    check_saved_session(true)
}

fn check_saved_session(force_close: bool) -> anyhow::Result<()> {
    with_event_handle(|handle, events| {
        let client = unsafe { &*handle };
        let local = SocketAddr::from((Ipv4Addr::LOCALHOST, 0));
        let identity = Identity::generate();
        let host_id = identity.id();
        let (connections, active_connection) = tokio::sync::watch::channel(None);
        let address = client.runtime.block_on(async {
            let endpoint = sra_transport::listen(local, &identity)?;
            let address = endpoint.local_addr()?;
            let platform = Arc::new(MockPlatform::default());
            platform.add_app("editor", "Editor");
            let host = Arc::new(Host::new(identity.clone(), Trust::default(), platform));
            host.set_policy(
                client.identity.id(),
                PeerPolicy {
                    apps: sra_security::AppAccessPolicy::Selected(["editor".into()].into()),
                    ..Default::default()
                },
            );
            tokio::spawn(async move {
                let approval: Approval = Arc::new(|_| Box::pin(async { true }));
                while let Some(incoming) = endpoint.accept().await {
                    if let Ok(connection) = incoming.await {
                        connections.send_replace(Some(connection.clone()));
                        let _ = host.serve(connection, approval.clone()).await;
                    }
                }
            });
            tokio::time::timeout(Duration::from_secs(5), async {
                let endpoint = sra_transport::client(local)?;
                let paired = sra_session::Client::connect(
                    &endpoint,
                    address,
                    host_id,
                    &client.identity,
                    &client.trust,
                    Arc::new(|_, _| {}),
                    None,
                )
                .await?;
                paired.close();
                anyhow::Ok(())
            })
            .await??;
            anyhow::Ok(address)
        })?;
        let address = CString::new(address.to_string())?;
        let peer = CString::new(hex::encode(host_id))?;
        let until = |event: &str| -> anyhow::Result<Value> {
            for _ in 0..20 {
                let value = events.recv_timeout(Duration::from_secs(5))?;
                if value["event"] == event {
                    return Ok(value);
                }
            }
            anyhow::bail!("missing {event}")
        };
        let disconnect = || {
            assert_eq!(
                unsafe { sra_client_send(handle, c"{\"command\":\"disconnect\"}".as_ptr()) },
                0
            );
            until("disconnected")
        };
        let resume = |session: &str| {
            let session = CString::new(session).unwrap();
            let start = || unsafe {
                sra_start_client_resume(
                    handle,
                    address.as_ptr(),
                    peer.as_ptr(),
                    session.as_ptr(),
                    false,
                )
            };
            // The previous client task may still be winding down after `disconnected`.
            for _ in 0..100 {
                let result = start();
                if result != -1 || hex::decode(session.to_bytes()).is_err() {
                    return result;
                }
                std::thread::sleep(Duration::from_millis(20));
            }
            start()
        };

        assert_eq!(resume("not a session"), -1);
        assert_eq!(
            unsafe { sra_start_client_trusted(handle, address.as_ptr(), peer.as_ptr()) },
            0
        );
        let first = until("connected")?;
        assert_eq!(first["data"]["resumed"], false);
        let session = first["data"]["session"].as_str().unwrap().to_owned();
        assert_eq!(session.len(), 64);
        assert_eq!(
            unsafe {
                sra_client_send(
                    handle,
                    c"{\"command\":\"launch\",\"app\":\"editor\"}".as_ptr(),
                )
            },
            0
        );
        let mut window = None;
        for _ in 0..20 {
            let message = events.recv_timeout(Duration::from_secs(5))?;
            assert!(
                message["data"]["RequestRejected"].is_null(),
                "mock launch rejected: {message}"
            );
            window = message["data"]["WindowCreate"]["window"]["value"].as_u64();
            if window.is_some() {
                break;
            }
        }
        let window = window.expect("expected WindowCreate");
        let latency = until("latency")?;
        assert_eq!(latency["data"]["window"], window);
        for key in ["capture_us", "encode_us", "rtt_us", "decode_us"] {
            assert!(
                latency["data"][key].as_u64().is_some(),
                "missing {key}: {latency}"
            );
        }
        if force_close {
            active_connection
                .borrow()
                .as_ref()
                .expect("active host connection")
                .close(0u32.into(), b"forced test close");
            let reconnecting = until("reconnecting")?;
            assert_eq!(reconnecting["data"]["seconds"], 30);
            assert!(!reconnecting["data"]["reason"].as_str().unwrap().is_empty());
            assert_eq!(reconnecting["data"]["reason"], "transport");
            let mut resumed = false;
            let mut replayed_window = false;
            for _ in 0..20 {
                let message = events.recv_timeout(Duration::from_secs(5))?;
                assert_ne!(message["event"], "disconnected");
                if message["event"] == "connected" {
                    assert_eq!(message["data"]["resumed"], true);
                    assert!(message["data"]["reconnect_attempts"].as_u64().unwrap() >= 1);
                    assert!(message["data"]["elapsed_ms"].as_u64().is_some());
                    assert_eq!(message["data"]["session"], session.as_str());
                    resumed = true;
                } else if message["data"]["WindowCreate"]["window"]["value"] == window {
                    replayed_window = true;
                } else if message["data"]["SessionReady"].is_object() {
                    assert!(resumed && replayed_window);
                    disconnect()?;
                    return Ok(());
                }
            }
            anyhow::bail!("missing automatic resume snapshot");
        }
        disconnect()?;

        assert_eq!(resume(&session), 0);
        let resumed = until("connected")?;
        assert_eq!(resumed["data"]["resumed"], true);
        assert_eq!(resumed["data"]["session"], session.as_str());
        disconnect()?;

        assert_eq!(resume(&"ab".repeat(32)), 0);
        let fresh = until("connected")?;
        assert_eq!(fresh["data"]["resumed"], false);
        assert_ne!(fresh["data"]["session"], session.as_str());
        disconnect()?;
        Ok(())
    })
}

#[cfg(unix)]
#[test]
fn shared_drive_over_paired_quic() -> anyhow::Result<()> {
    use std::{
        fs,
        io::{Read, Write},
        net::TcpStream,
    };
    let dir = tempfile::tempdir()?;
    let root = dir.path().canonicalize()?;
    fs::write(root.join("sample.txt"), b"example")?;
    std::os::unix::fs::symlink("/", &root.join("outside"))?;
    with_event_handle(|host, he| {
        with_event_handle(|client, ce| {
            static SNAPSHOT: &[u8] = b"[]";
            assert_eq!(
                unsafe {
                    sra_start_host(
                        host,
                        0,
                        c"Disk".as_ptr(),
                        Some(mac_window_snapshot),
                        std::ptr::from_ref(&SNAPSHOT).cast_mut().cast(),
                    )
                },
                0
            );
            let addr = CString::new(format!(
                "127.0.0.1:{}",
                until(&he, "host_started")?["data"]["port"]
            ))?;
            let peer = CString::new(hex::encode(unsafe { (*host).identity.id() }))?;
            let id = CString::new(hex::encode(unsafe { (*client).identity.id() }))?;
            assert_eq!(
                unsafe { sra_start_client(client, addr.as_ptr(), peer.as_ptr()) },
                0
            );
            let token = until(&he, "pairing")?["data"]["token"].as_u64().unwrap();
            until(&ce, "pairing")?;
            assert_eq!(unsafe { sra_pair_approve(host, token, true) }, 0);
            until(&ce, "connected")?;
            until(&he, "host_peer")?;
            let grant = |writable| -> anyhow::Result<String> {
                let cfg = CString::new(
                    json!([{"name":"Docs","path":root,"writable":writable}]).to_string(),
                )?;
                assert_eq!(
                    unsafe { sra_set_shared_folders(host, id.as_ptr(), cfg.as_ptr()) },
                    0
                );
                loop {
                    let v = until(&ce, "shared_drive")?;
                    if let Some(url) = v["data"]["url"].as_str() {
                        return Ok(url.to_string());
                    }
                }
            };
            let dav = |url: &str,
                       method: &str,
                       path: &str,
                       extra: &str,
                       body: &[u8],
                       expected: u16|
             -> anyhow::Result<Vec<u8>> {
                let (addr, prefix) = url
                    .strip_prefix("http://")
                    .unwrap()
                    .split_once('/')
                    .unwrap();
                let mut tcp = TcpStream::connect(addr)?;
                tcp.set_read_timeout(Some(Duration::from_secs(10)))?;
                write!(
                    tcp,
                    "{method} /{prefix}{path} HTTP/1.1\r\nHost: {addr}\r\n{extra}Content-Length: {}\r\n\r\n",
                    body.len()
                )?;
                tcp.write_all(body)?;
                let mut response = vec![];
                tcp.read_to_end(&mut response)?;
                let header = String::from_utf8_lossy(&response[..response.len().min(200)]);
                anyhow::ensure!(
                    header.starts_with(&format!("HTTP/1.1 {expected} ")),
                    "{method} {path}: {header}"
                );
                Ok(response)
            };
            let ro = grant(false)?;
            let listing = dav(&ro, "PROPFIND", "Docs/", "Depth: 1\r\n", b"", 207)?;
            assert!(String::from_utf8_lossy(&listing).contains("sample.txt"));
            assert!(!String::from_utf8_lossy(&listing).contains("outside"));
            assert!(
                dav(
                    &ro,
                    "GET",
                    "Docs/sample.txt",
                    "Range: bytes=1-3\r\n",
                    b"",
                    206
                )?
                .ends_with(b"xam")
            );
            dav(&ro, "GET", "Docs/%2e%2e/outside", "", b"", 404)?;
            dav(&ro, "GET", "Docs/outside/etc/hosts", "", b"", 403)?;
            dav(&ro, "PUT", "Docs/no", "", b"x", 403)?;
            let rw = grant(true)?;
            let bytes = vec![42; 320_000];
            dav(&rw, "MKCOL", "Docs/sub", "", b"", 201)?;
            dav(&rw, "PUT", "Docs/sub/a", "", &bytes, 201)?;
            assert!(dav(&rw, "GET", "Docs/sub/a", "", b"", 200)?.ends_with(&bytes));
            dav(
                &rw,
                "MOVE",
                "Docs/sub/a",
                &format!("Destination: {rw}Docs/b\r\n"),
                b"",
                201,
            )?;
            dav(&rw, "DELETE", "Docs/b", "", b"", 204)?;
            dav(&rw, "DELETE", "Docs/sub", "", b"", 204)?;
            #[cfg(target_os = "macos")]
            if std::env::var_os("SRA_TEST_MOUNT").is_some() {
                use std::process::Command;
                let m = tempfile::tempdir()?;
                let status = Command::new("/sbin/mount_webdav")
                    .args(["-S", "-o", "nosuid,nodev,noexec", "-v", "SRA Test", &rw])
                    .arg(m.path())
                    .status()?;
                anyhow::ensure!(status.success(), "mount failed: {status}");
                let (done, timeout) = std::sync::mpsc::channel::<()>();
                let location = m.path().to_owned();
                std::thread::spawn(move || {
                    if timeout.recv_timeout(Duration::from_secs(18)).is_err() {
                        let _ = Command::new("/sbin/umount")
                            .arg("-f")
                            .arg(location)
                            .status();
                    }
                });
                let test = (|| -> anyhow::Result<()> {
                    let folder = m.path().join("Docs");
                    anyhow::ensure!(fs::read(folder.join("sample.txt"))? == b"example");
                    fs::create_dir(folder.join("Network"))?;
                    let payload = vec![7u8; 376_832];
                    fs::write(folder.join("Network/demo.bin"), &payload)?;
                    anyhow::ensure!(fs::read(root.join("Network/demo.bin"))? == payload);
                    fs::remove_file(folder.join("Network/demo.bin"))?;
                    fs::remove_dir(folder.join("Network"))?;
                    fs::write(folder.join("write.txt"), b"file contents")?;
                    fs::rename(folder.join("write.txt"), folder.join("renamed.txt"))?;
                    anyhow::ensure!(fs::read(root.join("renamed.txt"))? == b"file contents");
                    fs::remove_file(folder.join("renamed.txt"))?;
                    Ok(())
                })();
                let _ = done.send(());
                let status = Command::new("/sbin/umount")
                    .arg("-f")
                    .arg(m.path())
                    .status()?;
                if !status.success() {
                    let _ = m.keep();
                    anyhow::bail!("unmount failed")
                }
                test?;
            }
            assert_eq!(
                unsafe { sra_set_shared_folders(host, id.as_ptr(), c"[]".as_ptr()) },
                0
            );
            assert!(until(&ce, "shared_drive")?["data"].get("url").is_none());
            assert_eq!(fs::read(root.join("sample.txt"))?, b"example");
            Ok(())
        })
    })
}

#[cfg(unix)]
#[test]
fn shared_drive_resumes_upload_and_download_after_transport_loss() -> anyhow::Result<()> {
    use sra_session::drive::BLOCK;
    use std::{
        fs,
        io::{Read, Write},
        net::TcpStream,
    };
    static SNAPSHOT: &[u8] = b"[]";
    let dir = tempfile::tempdir()?;
    let root = dir.path().canonicalize()?;
    let file = root.join("resume.bin");
    fs::write(&file, b"old")?;
    with_event_handle(|handle, events| {
        let client = unsafe { &*handle };
        let key = Identity::generate();
        let peer = CString::new(hex::encode(key.id()))?;
        let (connections, active) = tokio::sync::watch::channel(None);
        let platform = Arc::new(crate::platform::NativePlatform::new(
            Some(mac_window_snapshot),
            std::ptr::from_ref(&SNAPSHOT) as usize,
        ));
        let host = Arc::new(Host::new(key.clone(), Trust::default(), platform));
        let addr = client.runtime.block_on(async {
            let ep = sra_transport::listen(SocketAddr::from((Ipv4Addr::LOCALHOST, 0)), &key)?;
            let addr = ep.local_addr()?;
            let server = host.clone();
            tokio::spawn(async move {
                let approve: Approval = Arc::new(|_| Box::pin(async { true }));
                while let Some(incoming) = ep.accept().await {
                    if let Ok(c) = incoming.await {
                        connections.send_replace(Some(c.clone()));
                        let _ = server.serve(c, approve.clone()).await;
                    }
                }
            });
            anyhow::Ok(addr)
        })?;
        let addr = CString::new(addr.to_string())?;
        assert_eq!(
            unsafe { sra_start_client(handle, addr.as_ptr(), peer.as_ptr()) },
            0
        );
        until(&events, "connected")?;
        host.drive.replace(
            client.identity.id(),
            &json!([{"name":"Folder","path":root,"writable":true}]).to_string(),
        )?;
        let mounted = until(&events, "shared_drive")?;
        let (server, path) = mounted["data"]["url"]
            .as_str()
            .unwrap()
            .strip_prefix("http://")
            .unwrap()
            .split_once('/')
            .unwrap();
        let close = || -> anyhow::Result<()> {
            active
                .borrow()
                .as_ref()
                .unwrap()
                .close(0u32.into(), b"interrupt a file transfer");
            until(&events, "reconnecting")?;
            Ok(())
        };
        let data: Vec<u8> = (0..(4 * BLOCK + 9)).map(|v| (v % 251) as u8).collect();
        let mut put = TcpStream::connect(server)?;
        put.set_read_timeout(Some(Duration::from_secs(12)))?;
        write!(
            put,
            "PUT /{path}Folder/resume.bin HTTP/1.1\r\nHost: {server}\r\nContent-Length: {}\r\n\r\n",
            data.len()
        )?;
        put.write_all(&data[..BLOCK])?;
        let staged = || {
            fs::read_dir(&root).unwrap().flatten().any(|e| {
                e.file_name().to_string_lossy().ends_with(".part")
                    && e.metadata().is_ok_and(|m| m.len() >= BLOCK as u64)
            })
        };
        for _ in 0..200 {
            if staged() {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        anyhow::ensure!(staged() && fs::read(&file)? == b"old");
        close()?;
        put.write_all(&data[BLOCK..])?;
        let mut response = String::new();
        put.read_to_string(&mut response)?;
        anyhow::ensure!(
            response.starts_with("HTTP/1.1 204") && fs::read(&file)? == data && !staged(),
            "upload did not resume: {response}"
        );
        let mut get = TcpStream::connect(server)?;
        get.set_read_timeout(Some(Duration::from_secs(12)))?;
        write!(
            get,
            "GET /{path}Folder/resume.bin HTTP/1.1\r\nHost: {server}\r\n\r\n"
        )?;
        let mut received = vec![0; BLOCK];
        get.read_exact(&mut received)?;
        close()?;
        get.read_to_end(&mut received)?;
        anyhow::ensure!(
            received.ends_with(&data),
            "download length {}",
            received.len()
        );
        Ok(())
    })
}
