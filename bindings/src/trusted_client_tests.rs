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
    let result = check_trusted_client(handle, rx);
    unsafe { sra_destroy(handle) };
    result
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
                Arc::new(|_| Box::pin(async { true })),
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
    host_trust.revoke(&client.identity.id())?;
    let mut disconnected = false;
    for _ in 0..10 {
        let value = next()?;
        match value["event"].as_str() {
            Some("error") => {
                assert_eq!(value["data"]["code"], SRA_ERR_NOT_PAIRED);
                assert!(disconnected);
                assert_eq!(prompts.load(Ordering::Relaxed), 1);
                return Ok(());
            }
            Some("pairing" | "connected") => panic!("unexpected event: {value}"),
            Some("disconnected") => disconnected = true,
            _ => {}
        }
    }
    anyhow::bail!("missing not-paired error")
}
