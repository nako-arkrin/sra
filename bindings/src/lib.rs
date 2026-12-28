mod client;
mod network;
mod platform;
mod playout;
#[cfg(test)]
mod trusted_client_tests;
#[cfg(unix)]
mod webdav;

use std::collections::HashMap;
use std::ffi::{CStr, c_char, c_void};
use std::net::{Ipv4Addr, SocketAddr, SocketAddrV4};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, mpsc};
use std::time::Duration;

use serde_json::{Value, json};
use sra_discovery::Discovery;
use sra_graphics::VideoDecoder;
use sra_platform_api::{HostPlatform, MockPlatform};
use sra_protocol::{ProtocolError, SessionId};
use sra_relay::{Bridges, Relay};
use sra_security::{DeviceId, Direction, Identity, PeerPolicy, SecurityError};
use sra_session::{
    Approval, ApprovalRequest, Host, HostBusy, HostSessionPhase, NotPaired, PairingFailure, Trust,
    WindowSnapshotFailed,
};
use tokio::{
    runtime::Runtime,
    sync::{oneshot, watch},
};

pub type SraEventCallback =
    Option<extern "C" fn(context: *mut c_void, json: *const u8, length: usize)>;
pub type SraSaveTrustCallback =
    Option<extern "C" fn(context: *mut c_void, peers: *const u8, length: usize) -> i32>;
pub type SraFrameCallback = Option<
    extern "C" fn(
        context: *mut c_void,
        window: u64,
        width: u32,
        height: u32,
        rgba: *const u8,
        length: usize,
    ),
>;
pub type SraAudioCallback =
    Option<extern "C" fn(context: *mut c_void, instance: u64, pcm: *const u8, length: usize)>;
pub type SraVideoCallback = Option<
    extern "C" fn(
        context: *mut c_void,
        window: u64,
        width: u32,
        height: u32,
        codec: u8,
        keyframe: bool,
        data: *const u8,
        length: usize,
    ),
>;
pub type SraReply = extern "C" fn(context: *mut c_void, bytes: *const u8, length: usize) -> i32;
/// Host operation callback with UTF-8 JSON requests.
/// `capture` receives `{"window":1,"refresh":false}` (u64 window ID, boolean refresh),
/// not a bare window ID. With refresh true, return the latest frame even if already
/// delivered, when available. Reply with no bytes for unavailable, one 0x00 byte for
/// no new frame, or big-endian u32 width and height followed by packed RGBA8.
/// `stop_capture` receives a bare u64 window ID and returns no bytes.
pub type SraPlatformCallback = Option<
    extern "C" fn(
        context: *mut c_void,
        operation: *const u8,
        operation_len: usize,
        request: *const u8,
        request_len: usize,
        reply: SraReply,
        reply_context: *mut c_void,
    ) -> i32,
>;

pub struct SraHandle {
    runtime: Runtime,
    identity: Identity,
    trust: Trust,
    callbacks: Callbacks,
    audio: Mutex<SraAudioCallback>,
    video: Mutex<VideoDelivery>,
    host: Mutex<Option<HostService>>,
    host_release: Mutex<Option<mpsc::Receiver<()>>>,
    next_host: AtomicU64,
    client: Mutex<Option<client::Commands>>,
    video_decoder: Mutex<Option<Arc<dyn VideoDecoder>>>,
    approval: Arc<Approvals>,
    relay: watch::Sender<Option<Relay>>,
}

struct HostService {
    generation: u64,
    host: Arc<Host>,
    endpoint: quinn::Endpoint,
    task: tokio::task::JoinHandle<()>,
    released: Option<mpsc::Receiver<()>>,
}

impl Drop for HostService {
    fn drop(&mut self) {
        self.endpoint.close(0u32.into(), b"sharing stopped");
        self.task.abort();
    }
}

#[derive(Clone, Copy, Default)]
struct VideoDelivery {
    callback: SraVideoCallback,
    owned: bool,
}

#[derive(Clone, Copy)]
struct Callbacks {
    context: usize,
    event: SraEventCallback,
    frame: SraFrameCallback,
    audio: SraAudioCallback,
    video: VideoDelivery,
}

thread_local! {
    static MEDIA_TIME: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
}

// Keep existing C callback signatures compatible. Only synchronous callbacks
// can observe the current sample, even when two sessions run concurrently.
fn with_media_time(time: u64, callback: impl FnOnce()) {
    MEDIA_TIME.with(|slot| {
        let previous = slot.replace(time);
        callback();
        slot.set(previous);
    });
}

/// Read inside an audio or video callback, before dispatching to another queue.
/// Returns host media microseconds, or zero outside a media callback.
#[unsafe(no_mangle)]
pub extern "C" fn sra_media_time_us() -> u64 {
    MEDIA_TIME.with(std::cell::Cell::get)
}

impl Callbacks {
    fn event(self, kind: &str, payload: Value) {
        self.emit(json!({ "event": kind, "data": payload }));
    }

    fn emit(self, envelope: Value) {
        if let Some(callback) = self.event {
            let data = envelope.to_string();
            callback(self.context as *mut c_void, data.as_ptr(), data.len());
        }
    }

    fn frame(self, window: u64, image: &sra_graphics::Image) {
        if let Some(callback) = self.frame {
            callback(
                self.context as *mut c_void,
                window,
                image.width,
                image.height,
                image.rgba.as_ptr(),
                image.rgba.len(),
            );
        }
    }

    fn error(self, error: impl std::fmt::Display) {
        self.event("error", json!(error.to_string()));
    }

    fn audio(self, instance: u64, pcm: &[u8]) {
        if let Some(callback) = self.audio {
            callback(
                self.context as *mut c_void,
                instance,
                pcm.as_ptr(),
                pcm.len(),
            );
        }
    }

    fn video(self, window: u64, width: u32, height: u32, codec: u8, keyframe: bool, data: Vec<u8>) {
        if let Some(callback) = self.video.callback {
            let len = data.len();
            if self.video.owned {
                let ptr = Box::into_raw(data.into_boxed_slice()).cast::<u8>();
                callback(
                    self.context as *mut c_void,
                    window,
                    width,
                    height,
                    codec,
                    keyframe,
                    ptr,
                    len,
                );
            } else {
                callback(
                    self.context as *mut c_void,
                    window,
                    width,
                    height,
                    codec,
                    keyframe,
                    data.as_ptr(),
                    len,
                );
            }
        }
    }
}

#[derive(Default)]
struct Approvals {
    pending: Mutex<HashMap<u64, PendingApproval>>,
    next: std::sync::atomic::AtomicU64,
}

struct PendingApproval {
    request: ApprovalRequest,
    reply: oneshot::Sender<bool>,
}

struct Pending {
    approvals: Arc<Approvals>,
    token: u64,
    callbacks: Callbacks,
    generation: u64,
}

impl Drop for Pending {
    fn drop(&mut self) {
        let removed = self.approvals.pending.lock().unwrap().remove(&self.token);
        if removed.is_some() {
            self.callbacks.event(
                "pairing_closed",
                json!({
                    "token": self.token, "host_generation": self.generation,
                }),
            );
        }
    }
}

impl SraHandle {
    fn host_approval(&self, generation: u64) -> Approval {
        let approvals = self.approval.clone();
        let callbacks = self.callbacks;
        Arc::new(move |request| {
            let approvals = approvals.clone();
            Box::pin(async move {
                let token = approvals
                    .next
                    .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                let (tx, rx) = oneshot::channel();
                let peer = request.peer;
                let code = request.code;
                if !request.is_current() {
                    return false;
                }
                approvals
                    .pending
                    .lock()
                    .unwrap()
                    .insert(token, PendingApproval { request, reply: tx });
                let _pending = Pending {
                    approvals,
                    token,
                    callbacks,
                    generation,
                };
                callbacks.event("pairing", json!({
                    "token": token, "peer": hex::encode(peer), "code": format!("{:06}", code), "role": "host",
                    "host_generation": generation,
                }));
                rx.await.unwrap_or(false)
            })
        })
    }
}

fn parse_id(text: &str) -> Option<DeviceId> {
    let mut id = [0; 32];
    hex::decode_to_slice(text, &mut id).ok()?;
    Some(id)
}

unsafe fn string<'a>(value: *const c_char) -> Option<&'a str> {
    if value.is_null() {
        None
    } else {
        unsafe { CStr::from_ptr(value) }.to_str().ok()
    }
}

/// Create a node. A null seed generates a fresh identity; a nonnull seed points to 32 bytes.
/// A null trust_path uses an in-memory allowlist.
///
/// # Safety
/// Nonnull inputs must point to readable memory of the indicated size. Callback context must
/// remain valid until sra_destroy returns.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sra_create(
    seed: *const u8,
    trust_path: *const c_char,
    event: SraEventCallback,
    frame: SraFrameCallback,
    context: *mut c_void,
) -> *mut SraHandle {
    let trust = if trust_path.is_null() {
        Trust::default()
    } else {
        let Some(path) = (unsafe { string(trust_path) }) else {
            return std::ptr::null_mut();
        };
        let Ok(trust) = Trust::load(PathBuf::from(path)) else {
            return std::ptr::null_mut();
        };
        trust
    };
    unsafe { create_node(seed, trust, event, frame, context) }
}

/// Create a node whose allowlist is kept in memory and saved by the caller.
/// The callback must return zero only after saving the whole UTF-8 allowlist.
///
/// # Safety
/// Nonnull seed points to 32 readable bytes. Peers points to len readable bytes,
/// or is null with len zero. Context must remain valid until sra_destroy returns.
/// Save runs synchronously under the trust lock; it must not call back into SRA.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sra_create_with_trust(
    seed: *const u8,
    peers: *const u8,
    len: usize,
    save: SraSaveTrustCallback,
    event: SraEventCallback,
    frame: SraFrameCallback,
    context: *mut c_void,
) -> *mut SraHandle {
    let Some(save) = save else {
        return std::ptr::null_mut();
    };
    let peers = if len == 0 {
        ""
    } else {
        if peers.is_null() || len > isize::MAX as usize {
            return std::ptr::null_mut();
        }
        let Ok(peers) = (unsafe { std::str::from_utf8(std::slice::from_raw_parts(peers, len)) })
        else {
            return std::ptr::null_mut();
        };
        peers
    };
    let context_address = context as usize;
    let Ok(trust) = Trust::with_persistence(peers, move |peers| {
        if save(context_address as *mut c_void, peers.as_ptr(), peers.len()) != 0 {
            return Err(SecurityError::from(std::io::Error::other(
                "could not save pairing information",
            ))
            .into());
        }
        Ok(())
    }) else {
        return std::ptr::null_mut();
    };
    unsafe { create_node(seed, trust, event, frame, context) }
}

unsafe fn create_node(
    seed: *const u8,
    trust: Trust,
    event: SraEventCallback,
    frame: SraFrameCallback,
    context: *mut c_void,
) -> *mut SraHandle {
    let Ok(runtime) = Runtime::new() else {
        return std::ptr::null_mut();
    };
    let identity = if seed.is_null() {
        Identity::generate()
    } else {
        Identity::from_seed(unsafe { &*seed.cast::<[u8; 32]>() })
    };
    Box::into_raw(Box::new(SraHandle {
        runtime,
        identity,
        trust,
        callbacks: Callbacks {
            event,
            frame,
            audio: None,
            video: VideoDelivery::default(),
            context: context as usize,
        },
        audio: Mutex::default(),
        video: Mutex::default(),
        host: Mutex::default(),
        host_release: Mutex::default(),
        next_host: AtomicU64::new(1),
        client: Mutex::default(),
        video_decoder: Mutex::default(),
        approval: Arc::default(),
        relay: watch::channel(None).0,
    }))
}

/// Set the audio callback for future client connections, using the existing callback context.
///
/// # Safety
/// Handle must be live. The callback may only read the supplied bytes during the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sra_set_audio_callback(handle: *const SraHandle, audio: SraAudioCallback) {
    if let Some(handle) = unsafe { handle.as_ref() } {
        *handle.audio.lock().unwrap() = audio;
    }
}

/// Set the compressed video passthrough callback for future client connections, using the existing
/// callback context. Full-window video frames bypass CPU RGBA decoding when set.
///
/// # Safety
/// Handle must be live. The callback may only read the supplied bytes during the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sra_set_video_callback(handle: *const SraHandle, video: SraVideoCallback) {
    if let Some(handle) = unsafe { handle.as_ref() } {
        *handle.video.lock().unwrap() = VideoDelivery {
            callback: video,
            owned: false,
        };
    }
}

/// Transfer each compressed frame to the callback for future connections.
/// The allocation remains valid independently of the connection and handle.
///
/// # Safety
/// Handle must be live. Release each buffer exactly once with sra_release_video.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sra_set_owned_video_callback(
    handle: *const SraHandle,
    video: SraVideoCallback,
) {
    if let Some(handle) = unsafe { handle.as_ref() } {
        *handle.video.lock().unwrap() = VideoDelivery {
            callback: video,
            owned: true,
        };
    }
}

/// # Safety
/// Pass only the original pointer and length from an owned callback, once,
/// after the last reader has finished. Never pass borrowed callback data.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sra_release_video(data: *const u8, length: usize) {
    if !data.is_null() {
        let slice = std::ptr::slice_from_raw_parts_mut(data.cast_mut(), length);
        drop(unsafe { Box::from_raw(slice) });
    }
}

/// # Safety
/// Handle must be null or a live handle owned by the caller. Do not race other calls or call
/// from an SRA callback. Destroy waits for callbacks to return.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sra_destroy(handle: *mut SraHandle) {
    if !handle.is_null() {
        drop(unsafe { Box::from_raw(handle) });
    }
}

/// # Safety
/// Handle must be live and output writable for 32 bytes. Store the seed in a secure store.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sra_identity_seed(handle: *const SraHandle, output: *mut u8) -> i32 {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return -1;
    };
    if output.is_null() {
        return -1;
    }
    unsafe { std::ptr::copy_nonoverlapping(handle.identity.seed().as_ptr(), output, 32) };
    0
}

/// # Safety
/// Handle must be live and output writable for 32 bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sra_device_id(handle: *const SraHandle, output: *mut u8) -> i32 {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return -1;
    };
    if output.is_null() {
        return -1;
    }
    unsafe { std::ptr::copy_nonoverlapping(handle.identity.id().as_ptr(), output, 32) };
    0
}

/// Start a LAN host. Port 0 selects a free port. Null platform uses an empty in-memory backend.
///
/// # Safety
/// Handle must be live and name must be a valid, NUL-terminated UTF-8 string. Platform context
/// must remain valid until sra_destroy returns.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sra_start_host(
    handle: *const SraHandle,
    port: u16,
    name: *const c_char,
    platform: SraPlatformCallback,
    context: *mut c_void,
) -> i32 {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return -1;
    };
    let Some(name) = (unsafe { string(name) }) else {
        return -1;
    };
    if name.is_empty() || name.len() > 120 {
        return -1;
    }
    let mut current = handle.host.lock().unwrap();
    if current.is_some() {
        return -1;
    }
    let (endpoint, released) = {
        let _entered = handle.runtime.enter();
        let listener = sra_transport::listen_with_release(
            (std::net::Ipv6Addr::UNSPECIFIED, port).into(),
            &handle.identity,
        )
        .or_else(|_| {
            sra_transport::listen_with_release(
                (Ipv4Addr::UNSPECIFIED, port).into(),
                &handle.identity,
            )
        });
        let Ok(listener) = listener else {
            return -1;
        };
        listener
    };
    let Ok(address) = endpoint.local_addr() else {
        return -1;
    };
    let backend: Arc<dyn HostPlatform> = if platform.is_some() {
        Arc::new(platform::NativePlatform::new(platform, context as usize))
    } else {
        Arc::new(MockPlatform::default())
    };
    let host = Arc::new(
        Host::new(handle.identity.clone(), handle.trust.clone(), backend)
            .with_listen_port(address.port()),
    );
    let Ok(discovery) = Discovery::ipv4() else {
        return -1;
    };
    if discovery
        .advertise(handle.identity.id(), name, address.port(), &[])
        .is_err()
    {
        return -1;
    }
    let generation = handle.next_host.fetch_add(1, Ordering::Relaxed);
    let approval = handle.host_approval(generation);
    let callbacks = handle.callbacks;
    let listener = endpoint.clone();
    let serving_host = host.clone();
    let relay = handle.relay.subscribe();
    let relay_identity = handle.identity.clone();
    let relay_trust = handle.trust.clone();
    let task = handle.runtime.spawn(async move {
        let _discovery = discovery;
        let handshakes = Arc::new(tokio::sync::Semaphore::new(16));
        let mut sessions = tokio::task::JoinSet::new();
        let bridges = Bridges::default();
        let local = SocketAddr::from((Ipv4Addr::LOCALHOST, address.port()));
        let register = network::register_host(relay, &relay_identity, local, &bridges, &relay_trust);
        tokio::pin!(register);
        callbacks.event("host_started", json!({ "port": address.port(), "host_generation": generation }));
        loop {
            let incoming = tokio::select! {
                incoming = listener.accept() => incoming,
                _ = sessions.join_next(), if !sessions.is_empty() => continue,
                _ = &mut register => break,
            };
            let Some(incoming) = incoming else { break };
            let Ok(pending) = handshakes.clone().try_acquire_owned() else {
                incoming.refuse();
                continue;
            };
            let host = serving_host.clone();
            let approval = approval.clone();
            let remote = incoming.remote_address();
            let bridge = bridges.watch(SocketAddr::new(remote.ip().to_canonical(), remote.port()));
            sessions.spawn(async move {
                let connection = tokio::time::timeout(Duration::from_secs(5), incoming).await;
                drop(pending);
                if let Ok(Ok(connection)) = connection {
                    let bridge_down = async {
                        if let Some(mut bridge) = bridge {
                            let _ = bridge.changed().await;
                            connection.close(0u32.into(), b"relay route closed");
                        } else {
                            std::future::pending::<()>().await;
                        }
                    };
                    let session = host.serve_with_status(connection.clone(), approval, |peer, connected| {
                            callbacks.event(
                                "host_peer",
                                json!({ "peer": hex::encode(peer), "connected": connected, "host_generation": generation }),
                            );
                        });
                    tokio::pin!(session);
                    let result = tokio::select! {
                        result = &mut session => result,
                        _ = bridge_down => session.await,
                    };
                    if let Err(error) = result
                        && let Some(phase) = error.downcast_ref::<HostSessionPhase>()
                    {
                        callbacks.event("host_connection_error", json!({
                            "host_generation": generation,
                            "phase": phase.as_str(),
                            "reason": connection_failure_reason(&error),
                        }));
                    }
                }
            });
        }
    });
    *current = Some(HostService {
        generation,
        host,
        endpoint,
        task,
        released: Some(released),
    });
    0
}

/// # Safety
/// Handle must be live. The platform must still stop existing captures on revocation.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sra_set_host_audio_allowed(handle: *const SraHandle, allowed: bool) {
    if let Some(handle) = unsafe { handle.as_ref() }
        && let Some(service) = handle.host.lock().unwrap().as_ref()
    {
        service.host.set_audio_allowed(allowed);
    }
}

/// Notify a running host that ScreenCaptureKit has supplied audio.
///
/// # Safety
/// Handle must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sra_notify_audio_ready(handle: *const SraHandle) {
    if let Some(handle) = unsafe { handle.as_ref() }
        && let Some(service) = handle.host.lock().unwrap().as_ref()
    {
        service.host.notify_audio_ready();
    }
}

/// Wake the current capture loop. No frame or window data crosses this call.
///
/// # Safety
/// Handle must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sra_notify_frame_ready(handle: *const SraHandle) {
    if let Some(handle) = unsafe { handle.as_ref() }
        && let Some(service) = handle.host.lock().unwrap().as_ref()
    {
        service.host.notify_frame_ready();
    }
}

/// Stop the listener and its incoming sessions without disconnecting the outgoing client.
///
/// # Safety
/// Handle must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sra_stop_host(handle: *const SraHandle) -> i32 {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return -1;
    };
    let mut current = handle.host.lock().unwrap();
    if let Some(mut host) = current.take() {
        *handle.host_release.lock().unwrap() = host.released.take();
        drop(host);
    }
    0
}

/// Wait for a stopped Host's UDP socket to be released after QUIC shutdown.
///
/// # Safety
/// Handle must be live. Call after stopping the Host, off the UI and callback
/// threads; do not race destruction or another Host lifecycle operation.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sra_wait_host_stopped(handle: *const SraHandle) {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return;
    };
    let released = handle.host_release.lock().unwrap().take();
    if let Some(released) = released {
        let _ = released.recv();
    }
}

/// Return the active Host generation, or zero when not hosting.
///
/// # Safety
/// Handle must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sra_host_generation(handle: *const SraHandle) -> u64 {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return 0;
    };
    handle
        .host
        .lock()
        .unwrap()
        .as_ref()
        .map_or(0, |service| service.generation)
}

/// Browse for up to timeout_ms milliseconds; events are "discovered" and "discovery_ended".
///
/// # Safety
/// Handle must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sra_discover(handle: *const SraHandle, timeout_ms: u32) -> i32 {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return -1;
    };
    let callbacks = handle.callbacks;
    let identity = handle.identity.id();
    handle.runtime.spawn(async move {
        let result = tokio::task::spawn_blocking(move || -> anyhow::Result<_> {
            let discovery = Discovery::new()?;
            let browser = discovery.browse()?;
            let mut found = Vec::new();
            let deadline = std::time::Instant::now() + Duration::from_millis(timeout_ms.clamp(1, 10_000).into());
            while let Some(wait) = deadline.checked_duration_since(std::time::Instant::now()) {
                let Ok(peers) = browser.next(wait) else { break; };
                for peer in peers {
                    if peer.id != identity && !found.contains(&peer) { found.push(peer); }
                }
            }
            Ok(found)
        }).await;
        match result {
            Ok(Ok(peers)) => for peer in peers {
                callbacks.event("discovered", json!({ "device": hex::encode(peer.id), "name": peer.name, "address": peer.address }));
            },
            Ok(Err(error)) => callbacks.event("discovery_error", json!(error.to_string())),
            Err(error) => callbacks.event("discovery_error", json!(error.to_string())),
        }
        callbacks.event("discovery_ended", Value::Null);
    });
    0
}

/// Register or clear a native hardware video decoder callback for outgoing client sessions.
///
/// # Safety
/// Handle must be live. Decoder callback context must remain valid until cleared or sra_destroy
/// returns.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sra_set_video_decoder(
    handle: *const SraHandle,
    callback: SraPlatformCallback,
    context: *mut c_void,
) -> i32 {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return -1;
    };
    let decoder = callback.map(|_| {
        Arc::new(platform::NativeVideoDecoder::new(
            callback,
            context as usize,
        )) as Arc<dyn VideoDecoder>
    });
    *handle.video_decoder.lock().unwrap() = decoder;
    0
}

/// Start a client connection to a discovered or pinned host; negotiate or prompt for pairing.
///
/// # Safety
/// Handle must be live and strings must be NUL-terminated UTF-8.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sra_start_client(
    handle: *const SraHandle,
    address: *const c_char,
    peer_hex: *const c_char,
) -> i32 {
    unsafe { start_client_address(handle, address, peer_hex, false, None) }
}

pub const SRA_ERR_NOT_PAIRED: i32 = -2;
pub const SRA_ERR_HOST_BUSY: i32 = -3;
pub const SRA_ERR_PAIRING_DECLINED: i32 = -4;
pub const SRA_ERR_PAIRING_EXPIRED: i32 = -5;
pub const SRA_ERR_PAIRING_INCOMPATIBLE: i32 = -6;

/// Request a catalog from a paired host without changing the interactive client.
/// Completion arrives as a `catalog` event carrying the peer and either apps or an error code.
///
/// # Safety
/// Handle must be live and strings must be NUL-terminated UTF-8.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sra_fetch_catalog(
    handle: *const SraHandle,
    address: *const c_char,
    peer_hex: *const c_char,
) -> i32 {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return -1;
    };
    let Some(host) = (unsafe { string(peer_hex) }).and_then(parse_id) else {
        return -1;
    };
    let Some(address) = (unsafe { string(address) }).and_then(|v| v.parse::<SocketAddr>().ok())
    else {
        return -1;
    };
    if !handle.trust.knows_for(&host, Direction::Outbound) {
        return SRA_ERR_NOT_PAIRED;
    }
    let identity = handle.identity.clone();
    let trust = handle.trust.clone();
    let callbacks = handle.callbacks;
    handle.runtime.spawn(async move {
        let request = async {
            let bind = SocketAddr::new(
                if address.is_ipv4() {
                    std::net::Ipv4Addr::UNSPECIFIED.into()
                } else {
                    std::net::Ipv6Addr::UNSPECIFIED.into()
                },
                0,
            );
            let endpoint = sra_transport::client(bind)?;
            let result =
                sra_session::Client::catalog(&endpoint, address, host, &identity, &trust).await;
            endpoint.wait_idle().await;
            result
        };
        let peer = hex::encode(host);
        let payload = match tokio::time::timeout(Duration::from_secs(5), request).await {
            Ok(Ok(list)) => json!({ "peer": peer, "list": list, "endpoint": address }),
            Ok(Err(error)) if error.is::<NotPaired>() => {
                json!({ "peer": peer, "code": SRA_ERR_NOT_PAIRED })
            }
            _ => json!({ "peer": peer, "code": -1 }),
        };
        callbacks.event("catalog", payload);
    });
    0
}

/// Start a client only if both peers already trust each other. Never prompts for pairing.
///
/// # Safety
/// Handle must be live and strings must be NUL-terminated UTF-8.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sra_start_client_trusted(
    handle: *const SraHandle,
    address: *const c_char,
    peer_hex: *const c_char,
) -> i32 {
    unsafe { start_client_address(handle, address, peer_hex, true, None) }
}

/// Like `sra_start_client` (`allow_pairing`) or `sra_start_client_trusted`, but first asks the Host
/// to resume the session whose 64-digit hex ID an earlier `connected` event reported. The Host
/// opens a new session if it no longer has that one; the `connected` event's `resumed` field tells
/// which happened.
///
/// # Safety
/// Handle must be live and strings must be NUL-terminated UTF-8.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sra_start_client_resume(
    handle: *const SraHandle,
    address: *const c_char,
    peer_hex: *const c_char,
    session_hex: *const c_char,
    allow_pairing: bool,
) -> i32 {
    let Some(session) = (unsafe { string(session_hex) }).and_then(parse_id) else {
        return -1;
    };
    let session = SessionId {
        value: session.to_vec(),
    };
    unsafe { start_client_address(handle, address, peer_hex, !allow_pairing, Some(session)) }
}

/// Configure an optional pinned relay. A running Host updates its registration asynchronously
/// without changing its listener or direct sessions. Pass two null strings to disable the relay.
/// Outgoing clients take a configuration snapshot when started.
///
/// # Safety
/// Handle must be live and nonnull strings must be NUL-terminated UTF-8.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sra_set_relay(
    handle: *const SraHandle,
    address: *const c_char,
    relay_hex: *const c_char,
) -> i32 {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return -1;
    };
    let relay = if address.is_null() && relay_hex.is_null() {
        None
    } else {
        let Some(address) = (unsafe { string(address) }).and_then(|value| value.parse().ok())
        else {
            return -1;
        };
        let Some(id) = (unsafe { string(relay_hex) }).and_then(parse_id) else {
            return -1;
        };
        Some(Relay { address, id })
    };
    handle.relay.send_if_modified(|current| {
        if *current == relay {
            return false;
        }
        *current = relay;
        true
    });
    0
}

/// Start using optional LAN, direct and Tailscale addresses, then the configured relay.
/// Set trusted_only for saved devices or automatic reconnect.
///
/// # Safety
/// Handle must be live and strings must be NUL-terminated UTF-8.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sra_start_client_network(
    handle: *const SraHandle,
    peer_hex: *const c_char,
    addresses_json: *const c_char,
    trusted_only: bool,
) -> i32 {
    unsafe {
        sra_start_client_network_resume(
            handle,
            peer_hex,
            addresses_json,
            trusted_only,
            std::ptr::null(),
        )
    }
}

/// Start a network connection and request a saved session when the peer is trusted.
///
/// # Safety
/// Handle must be live and nonnull strings must be NUL-terminated UTF-8.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sra_start_client_network_resume(
    handle: *const SraHandle,
    peer_hex: *const c_char,
    addresses_json: *const c_char,
    trusted_only: bool,
    session_hex: *const c_char,
) -> i32 {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return -1;
    };
    let Some(peer) = (unsafe { string(peer_hex) }).and_then(parse_id) else {
        return -1;
    };
    let Some(addresses) = (unsafe { string(addresses_json) })
        .filter(|value| value.len() <= 1024)
        .and_then(|value| serde_json::from_str::<network::Addresses>(value).ok())
        .filter(|value| value.direct.len() <= network::MAX_DIRECT_ADDRESSES)
    else {
        return -1;
    };
    let resume = if session_hex.is_null() {
        None
    } else {
        let Some(session) = (unsafe { string(session_hex) }).and_then(parse_id) else {
            return -1;
        };
        Some(SessionId {
            value: session.to_vec(),
        })
    };
    start_client(handle, peer, addresses, trusted_only, resume)
}

unsafe fn start_client_address(
    handle: *const SraHandle,
    address: *const c_char,
    peer_hex: *const c_char,
    trusted_only: bool,
    resume: Option<SessionId>,
) -> i32 {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return -1;
    };
    let Some(host) = (unsafe { string(peer_hex) }).and_then(parse_id) else {
        return -1;
    };
    let Some(address) = (unsafe { string(address) }).and_then(|v| v.parse::<SocketAddr>().ok())
    else {
        return -1;
    };
    start_client(
        handle,
        host,
        network::Addresses {
            direct: vec![address],
            ..Default::default()
        },
        trusted_only,
        resume,
    )
}

fn valid_tailscale_address(address: SocketAddrV4) -> bool {
    matches!(address.ip().octets(), [100, 64..=127, _, _]) && address.port() != 0
}

/// Update the active client's unverified discovery candidate for subsequent reconnect attempts.
///
/// # Safety
/// Handle must be live and nonnull strings must be NUL-terminated UTF-8. A
/// null address clears the discovery candidate, leaving the saved route intact.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sra_update_client_tailscale(
    handle: *const SraHandle,
    peer_hex: *const c_char,
    address: *const c_char,
) -> i32 {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return -1;
    };
    let Some(peer) = (unsafe { string(peer_hex) }).and_then(parse_id) else {
        return -1;
    };
    let address = if address.is_null() {
        None
    } else {
        let Some(address) = (unsafe { string(address) })
            .and_then(|text| text.parse::<SocketAddrV4>().ok())
            .filter(|address| valid_tailscale_address(*address))
        else {
            return -1;
        };
        Some(address)
    };
    if !handle.trust.knows_for(&peer, Direction::Outbound) {
        return SRA_ERR_NOT_PAIRED;
    }
    if let Some(client) = handle.client.lock().unwrap().as_ref() {
        client.update_tailscale(peer, address);
    }
    0
}

fn start_client(
    handle: &SraHandle,
    host: DeviceId,
    addresses: network::Addresses,
    trusted_only: bool,
    resume: Option<SessionId>,
) -> i32 {
    let mut current = handle.client.lock().unwrap();
    if current.as_ref().is_some_and(|sender| !sender.is_closed()) {
        return -1;
    }
    if trusted_only && !handle.trust.knows_for(&host, Direction::Outbound) {
        return SRA_ERR_NOT_PAIRED;
    }
    if [addresses.tailscale, addresses.discovered_tailscale]
        .into_iter()
        .flatten()
        .any(|address| !valid_tailscale_address(address))
    {
        return -1;
    }
    let relay = if addresses.no_relay {
        None
    } else {
        *handle.relay.borrow()
    };
    if addresses.lan.is_none()
        && addresses.direct.is_empty()
        && addresses.tailscale.is_none()
        && addresses.discovered_tailscale.is_none()
        && relay.is_none()
    {
        return -1;
    }
    let (tx, rx) = client::Commands::new(host, addresses.discovered_tailscale);
    *current = Some(tx);
    let node = client::Node {
        #[cfg(unix)]
        drive_activity: Default::default(),
        identity: handle.identity.clone(),
        trust: handle.trust.clone(),
        allow_pairing: !trusted_only,
        callbacks: Callbacks {
            audio: *handle.audio.lock().unwrap(),
            video: *handle.video.lock().unwrap(),
            ..handle.callbacks
        },
        addresses,
        relay,
        video_decoder: handle.video_decoder.lock().unwrap().clone(),
        host,
        resume,
    };
    handle.runtime.spawn(async move {
        if let Err(error) = node.run(rx).await {
            let code = if error.is::<NotPaired>() {
                Some(SRA_ERR_NOT_PAIRED)
            } else if error.is::<HostBusy>() {
                Some(SRA_ERR_HOST_BUSY)
            } else {
                error
                    .downcast_ref::<PairingFailure>()
                    .map(|reason| match reason {
                        PairingFailure::Declined => SRA_ERR_PAIRING_DECLINED,
                        PairingFailure::Expired => SRA_ERR_PAIRING_EXPIRED,
                        PairingFailure::Incompatible => SRA_ERR_PAIRING_INCOMPATIBLE,
                    })
            };
            let data = match code {
                Some(code) => json!({ "code": code, "message": error.to_string() }),
                None => json!(error.to_string()),
            };
            node.callbacks.emit(json!({
                "event": "error",
                "data": data,
                "reason": connection_failure_reason(&error),
            }));
        }
    });
    0
}

fn connection_failure_reason(error: &anyhow::Error) -> &'static str {
    if error.is::<HostBusy>() {
        "busy"
    } else if error.is::<NotPaired>() {
        "unpaired"
    } else if let Some(reason) = error.downcast_ref::<PairingFailure>() {
        match reason {
            PairingFailure::Declined => "declined",
            PairingFailure::Expired => "expired",
            PairingFailure::Incompatible => "unavailable",
        }
    } else if error.is::<tokio::time::error::Elapsed>() {
        "timeout"
    } else if matches!(
        error.downcast_ref::<SecurityError>(),
        Some(SecurityError::Io(_))
    ) {
        "trust_persistence"
    } else if let Some(error) = error.downcast_ref::<ProtocolError>() {
        match error {
            ProtocolError::Version => "protocol_mismatch",
            _ => "protocol_error",
        }
    } else if error.is::<WindowSnapshotFailed>()
        || error.chain().any(|cause| {
            cause
                .downcast_ref::<quinn::ConnectionError>()
                .is_some_and(WindowSnapshotFailed::is_remote)
        })
    {
        "window_snapshot"
    } else if error.is::<quinn::ConnectionError>()
        || error.is::<quinn::ReadError>()
        || error.is::<quinn::WriteError>()
        || error.is::<quinn::ReadExactError>()
        || error.is::<std::io::Error>()
    {
        "transport"
    } else {
        "failed"
    }
}

/// Respond to a Host pairing prompt. Approve only after the user matches both six-digit codes.
///
/// # Safety
/// Handle must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sra_pair_approve(
    handle: *const SraHandle,
    token: u64,
    approved: bool,
) -> i32 {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return -1;
    };
    let pending = handle.approval.pending.lock().unwrap().remove(&token);
    if pending
        .is_some_and(|pending| pending.request.is_current() && pending.reply.send(approved).is_ok())
    {
        0
    } else {
        -1
    }
}

/// # Safety
/// Handle must be live and peer_hex a NUL-terminated UTF-8 string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sra_peer_is_trusted(
    handle: *const SraHandle,
    peer_hex: *const c_char,
) -> bool {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return false;
    };
    (unsafe { string(peer_hex) })
        .and_then(parse_id)
        .is_some_and(|peer| handle.trust.knows(&peer))
}

/// Check trust for this Mac receiving a connection (`inbound`) or initiating one.
///
/// # Safety
/// Handle must be live and peer_hex a NUL-terminated UTF-8 string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sra_peer_is_trusted_for(
    handle: *const SraHandle,
    peer_hex: *const c_char,
    inbound: bool,
) -> bool {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return false;
    };
    let direction = if inbound {
        Direction::Inbound
    } else {
        Direction::Outbound
    };
    (unsafe { string(peer_hex) })
        .and_then(parse_id)
        .is_some_and(|peer| handle.trust.knows_for(&peer, direction))
}

/// # Safety
/// Handle must be live and peer_hex a NUL-terminated UTF-8 string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sra_revoke_peer(handle: *const SraHandle, peer_hex: *const c_char) -> i32 {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return -1;
    };
    let Some(peer) = (unsafe { string(peer_hex) }).and_then(parse_id) else {
        return -1;
    };
    if handle.trust.revoke(&peer).is_err() {
        return -1;
    }
    if let Some(host) = handle.host.lock().unwrap().as_ref() {
        host.host.set_policy(peer, PeerPolicy::default());
        host.host.forget_session(&peer);
    }
    0
}

/// # Safety
/// Handle must be live. All nonnull strings must be NUL-terminated UTF-8.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sra_set_peer_policy(
    handle: *const SraHandle,
    peer_hex: *const c_char,
    policy_json: *const c_char,
) -> i32 {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return -1;
    };
    let Some(peer) = (unsafe { string(peer_hex) }).and_then(parse_id) else {
        return -1;
    };
    let Some(policy) = (unsafe { string(policy_json) })
        .and_then(|text| serde_json::from_str::<PeerPolicy>(text).ok())
    else {
        return -1;
    };
    let current = handle.host.lock().unwrap();
    let Some(host) = current.as_ref() else {
        return -1;
    };
    host.host.set_policy(peer, policy);
    0
}

/// Replace a paired incoming peer's in-memory folder grants. An empty list revokes access.
/// # Safety
/// Handle must be live and both strings must be NUL-terminated UTF-8.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sra_set_shared_folders(
    handle: *const SraHandle,
    peer_hex: *const c_char,
    folders: *const c_char,
) -> i32 {
    #[cfg(unix)]
    {
        let Some(handle) = (unsafe { handle.as_ref() }) else {
            return -1;
        };
        let Some(peer) = (unsafe { string(peer_hex) }).and_then(parse_id) else {
            return -1;
        };
        let Some(json) = (unsafe { string(folders) }) else {
            return -1;
        };
        let current = handle.host.lock().unwrap();
        let Some(service) = current.as_ref() else {
            return -1;
        };
        if !handle.trust.knows_for(&peer, Direction::Inbound) {
            return -1;
        }
        if service.host.drive.replace(peer, json).is_ok() {
            return 0;
        }
    }
    -1
}

/// Emit "peer_policy" immediately on the calling thread.
///
/// # Safety
/// Handle must be live and peer_hex a NUL-terminated UTF-8 string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sra_get_peer_policy(
    handle: *const SraHandle,
    peer_hex: *const c_char,
) -> i32 {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return -1;
    };
    let Some(peer) = (unsafe { string(peer_hex) }).and_then(parse_id) else {
        return -1;
    };
    let Some(host) = handle
        .host
        .lock()
        .unwrap()
        .as_ref()
        .map(|service| service.host.clone())
    else {
        return -1;
    };
    handle.callbacks.event(
        "peer_policy",
        json!({ "device": hex::encode(peer), "policy": host.policy(&peer) }),
    );
    0
}

/// # Safety
/// Handle must be live and bytes readable for len bytes during this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sra_client_send_clipboard(
    handle: *const SraHandle,
    bytes: *const u8,
    len: usize,
) -> i32 {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return -1;
    };
    if bytes.is_null() || len == 0 || len > 1_048_576 {
        return -1;
    }
    let Ok(text) = std::str::from_utf8(unsafe { std::slice::from_raw_parts(bytes, len) }) else {
        return -1;
    };
    let command = client::Command::Clipboard {
        text: text.to_owned(),
    };
    if handle
        .client
        .lock()
        .unwrap()
        .as_ref()
        .is_some_and(|tx| tx.submit(command))
    {
        0
    } else {
        -1
    }
}

/// # Safety
/// Handle must be live and command_json a NUL-terminated UTF-8 string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sra_client_send(
    handle: *const SraHandle,
    command_json: *const c_char,
) -> i32 {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return -1;
    };
    let Some(command) = (unsafe { string(command_json) })
        .and_then(|text| serde_json::from_str::<client::Command>(text).ok())
    else {
        return -1;
    };
    if handle
        .client
        .lock()
        .unwrap()
        .as_ref()
        .is_some_and(|tx| tx.submit(command))
    {
        0
    } else {
        -1
    }
}

#[cfg(test)]
mod video_delivery_tests {
    use super::*;

    #[test]
    fn owned_frame_outlives_callback() {
        extern "C" fn save(
            ctx: *mut c_void,
            _: u64,
            _: u32,
            _: u32,
            _: u8,
            _: bool,
            data: *const u8,
            len: usize,
        ) {
            unsafe { *ctx.cast::<(*const u8, usize)>() = (data, len) };
        }
        let mut saved: (*const u8, usize) = (std::ptr::null(), 0);
        let callbacks = Callbacks {
            context: std::ptr::from_mut(&mut saved) as usize,
            event: None,
            audio: None,
            frame: None,
            video: VideoDelivery {
                callback: Some(save),
                owned: true,
            },
        };
        let data = vec![7u8; 1024];
        let ptr = data.as_ptr();
        callbacks.video(1, 16, 16, 1, true, data);
        assert_eq!(saved, (ptr, 1024));
        unsafe {
            assert_eq!(*saved.0.add(1023), 7);
            sra_release_video(saved.0, saved.1);
        }
    }
}
