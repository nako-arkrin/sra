use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::future::Future;
use std::net::{Ipv4Addr, SocketAddrV4};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use anyhow::{Context, Result, ensure};
use sra_graphics::{Encoder, VideoEncoder};
use sra_input::InputState;
use sra_platform_api::{
    CaptureUpdate, ClipboardChange, FileAction, HostPlatform, ManagedWindow, PlatformReply,
};
use sra_protocol::{
    AppId, AppInstanceId, AppList, AppStateChanged, Body, Capability, ClipboardPermission,
    ClipboardSync, Compression, FilePermission, FileTransfer, FileTransferAction,
    FileTransferResult, RequestRejected, SessionId, SessionOpen, SessionReady, Stream, StreamId,
    WindowGeometry, WindowId, WindowParent, WindowRef, WindowTitle, input_event,
};
use sra_security::{DeviceId, Direction, Identity, PeerPolicy};
use sra_transport::{Channels, Sender};
use tokio::sync::{Semaphore, mpsc};

use crate::{
    Approval, HOST_BUSY_CLOSE_CODE, HostBusy, NOT_PAIRED_CLOSE_CODE, NotPaired, PAIRING_TIMEOUT,
    PRE_AUTH_TIMEOUT, PairingFailure, Trust, auth, exchange, files::FileStaging, valid_clipboard,
};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum HostSessionPhase {
    Pairing,
    Negotiation,
    Admission,
    SessionSetup,
}

impl HostSessionPhase {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Pairing => "pairing",
            Self::Negotiation => "negotiation",
            Self::Admission => "admission",
            Self::SessionSetup => "session_setup",
        }
    }
}

impl std::fmt::Display for HostSessionPhase {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.as_str())
    }
}

#[derive(Debug)]
pub struct WindowSnapshotFailed;

impl WindowSnapshotFailed {
    const CLOSE_CODE: u32 = 6;

    pub fn is_remote(error: &quinn::ConnectionError) -> bool {
        matches!(
            error,
            quinn::ConnectionError::ApplicationClosed(close)
                if close.error_code == Self::CLOSE_CODE.into()
        )
    }
}

impl std::fmt::Display for WindowSnapshotFailed {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("host window snapshot unavailable")
    }
}

impl std::error::Error for WindowSnapshotFailed {}

const MAX_SHARED_WINDOWS: usize = 8;
const MAX_OPENED_INSTANCES: usize = 32;
const MAX_PENDING_HANDSHAKES: usize = 8;
const MAX_PENDING_APPROVALS: usize = 2;
const MAX_SUSPENDED_SESSIONS: usize = 16;
const CAPTURE_INTERVAL: Duration = Duration::from_millis(16);
const IDLE_CAPTURE_INTERVAL: Duration = Duration::from_millis(250);

#[derive(Default)]
struct CaptureCadence {
    notified: bool,
    unchanged_rounds: u8,
}

impl CaptureCadence {
    fn after_round(&mut self, changed: bool) -> Duration {
        if changed || !self.notified {
            self.unchanged_rounds = 0;
        } else {
            self.unchanged_rounds = self.unchanged_rounds.saturating_add(1);
        }
        if self.unchanged_rounds >= 3 {
            IDLE_CAPTURE_INTERVAL
        } else {
            CAPTURE_INTERVAL
        }
    }
}

const MIN_CAPTURE_INTERVAL: Duration = Duration::from_millis(8);
// New pixels already exist. Only coalesce near-simultaneous window notifications,
// without applying the longer timer used for speculative input-driven polls.
const READY_COALESCE_INTERVAL: Duration = Duration::from_millis(2);
const INPUT_REPAINT_DELAY: Duration = Duration::from_millis(2);

// QUIC accepts writes before packets hit the wire. Keep roughly one congestion
// window in flight plus room for a frame and control traffic. Backpressure then
// reaches the capture slot, where we can still replace unencoded pixels safely.
fn interactive_send_window(cwnd: u64) -> u64 {
    cwnd.saturating_add(64 * 1024)
        .clamp(128 * 1024, 2 * 1024 * 1024)
}

pub struct Host {
    #[cfg(unix)]
    pub drive: crate::drive::Shares,
    identity: Identity,
    trust: Trust,
    platform: Arc<dyn HostPlatform>,
    policies: Mutex<BTreeMap<DeviceId, PeerPolicy>>,
    active: Semaphore,
    frame_ready: tokio::sync::Notify,
    audio_ready: tokio::sync::Notify,
    audio_allowed: tokio::sync::watch::Sender<bool>,
    pending: Semaphore,
    approvals: Arc<Semaphore>,
    suspended: Mutex<BTreeMap<DeviceId, Suspended>>,
    listen_port: Option<u16>,
}

/// A paired peer's last session, kept until the peer resumes it, is revoked or the Host stops.
#[derive(Clone)]
struct Suspended {
    id: SessionId,
    saved: Instant,
    launched: BTreeMap<u64, Launched>,
    paused: BTreeSet<u64>,
}

#[derive(Clone)]
struct Launched {
    quit_owned: bool,
    app: AppId,
    new_instance: bool,
    created_windows: BTreeSet<u64>,
}

impl Host {
    pub fn new(identity: Identity, trust: Trust, platform: Arc<dyn HostPlatform>) -> Self {
        Self {
            identity,
            trust,
            platform,
            #[cfg(unix)]
            drive: Default::default(),
            policies: Mutex::default(),
            active: Semaphore::new(1),
            frame_ready: tokio::sync::Notify::new(),
            audio_ready: tokio::sync::Notify::new(),
            audio_allowed: tokio::sync::watch::channel(true).0,
            pending: Semaphore::new(MAX_PENDING_HANDSHAKES),
            approvals: Arc::new(Semaphore::new(MAX_PENDING_APPROVALS)),
            suspended: Mutex::default(),
            listen_port: None,
        }
    }

    /// A single active session polls all visible windows. Coalesce wakeups while
    /// the graphics channel is full, without queuing one task per captured frame.
    pub fn notify_audio_ready(&self) {
        self.audio_ready.notify_one();
    }

    pub fn notify_frame_ready(&self) {
        self.frame_ready.notify_one();
    }

    /// Stop the audio clock when the local host disables sharing, even if the
    /// remote client still subscribes. Platform permission checks remain authoritative.
    pub fn set_audio_allowed(&self, allowed: bool) {
        self.audio_allowed.send_replace(allowed);
    }

    pub fn with_listen_port(mut self, port: u16) -> Self {
        self.listen_port = Some(port);
        self
    }

    pub fn policy(&self, peer: &DeviceId) -> PeerPolicy {
        self.policies
            .lock()
            .unwrap()
            .get(peer)
            .cloned()
            .unwrap_or_default()
    }

    pub fn set_policy(&self, peer: DeviceId, policy: PeerPolicy) {
        self.policies.lock().unwrap().insert(peer, policy);
    }

    /// Discard the peer's resumable session, e.g. when its trust is revoked.
    pub fn forget_session(&self, peer: &DeviceId) {
        #[cfg(unix)]
        self.drive.revoke(peer);
        self.suspended.lock().unwrap().remove(peer);
    }

    pub async fn serve(&self, connection: quinn::Connection, approval: Approval) -> Result<()> {
        self.serve_with_status(connection, approval, |_, _| {})
            .await
    }

    pub async fn serve_with_status(
        &self,
        connection: quinn::Connection,
        approval: Approval,
        status: impl Fn(DeviceId, bool) + Send,
    ) -> Result<()> {
        let result = self.serve_inner(&connection, approval, status).await;
        if result.as_ref().is_err_and(|error| error.is::<NotPaired>()) {
            connection.close(
                NOT_PAIRED_CLOSE_CODE.into(),
                b"connection requires existing paired trust",
            );
        } else if result.as_ref().is_err_and(|error| {
            error.is::<WindowSnapshotFailed>()
                && error.downcast_ref::<HostSessionPhase>() == Some(&HostSessionPhase::SessionSetup)
        }) {
            connection.close(
                WindowSnapshotFailed::CLOSE_CODE.into(),
                b"host window snapshot unavailable",
            );
        } else {
            connection.close(0u32.into(), b"session ended");
        }
        result
    }

    async fn serve_inner(
        &self,
        connection: &quinn::Connection,
        approval: Approval,
        status: impl Fn(DeviceId, bool) + Send,
    ) -> Result<()> {
        let approval = self.limit_approval(approval);
        let epoch = self.trust.epoch();
        let ((mut channels, (peer, both_trusted)), pending) = self
            .admit_handshake(PAIRING_TIMEOUT + 3 * PRE_AUTH_TIMEOUT, async {
                let mut channels =
                    tokio::time::timeout(PRE_AUTH_TIMEOUT, Channels::establish(connection, true))
                        .await
                        .context("channel setup timed out")??;
                let peer = auth::authenticate(
                    &mut channels.control,
                    &self.identity,
                    &self.trust,
                    connection,
                    auth::Pairing::Host(approval),
                    epoch,
                )
                .await
                .inspect_err(|error| {
                    if let Some(reason) = error.downcast_ref::<PairingFailure>() {
                        connection.close(reason.close_code().into(), b"pairing failed");
                    }
                })?;
                Ok((channels, peer))
            })
            .await
            .context(HostSessionPhase::Pairing)?;
        let (request, support) = tokio::time::timeout(PRE_AUTH_TIMEOUT, async {
            let has_video = self.platform.video_encoder().is_some();
            let platform_caps = self.platform.capabilities();
            let support = exchange(
                &mut channels,
                &platform_caps
                    .into_iter()
                    .filter(|cap| {
                        matches!(
                            cap,
                            Capability::Qoi
                                | Capability::Lz4
                                | Capability::Zstd
                                | Capability::Input
                                | Capability::Clipboard
                                | Capability::WindowContext
                                | Capability::WindowResizeSync
                                | Capability::Audio
                                | Capability::Files
                                | Capability::SharedDrive
                        ) || (matches!(cap, Capability::HardwareVideo | Capability::VideoDatagram)
                            && has_video)
                    })
                    .collect::<Vec<_>>(),
            )
            .await?;
            let request = channels.control.rx.receive().await?;
            Ok::<_, anyhow::Error>((request, support.capabilities))
        })
        .await
        .map_err(anyhow::Error::from)
        .and_then(std::convert::identity)
        .context(HostSessionPhase::Negotiation)?;
        if let Body::AppList(request) = &request {
            ensure!(!request.response, "expected catalog request");
            ensure!(both_trusted, NotPaired);
            tokio::time::timeout(PRE_AUTH_TIMEOUT, async {
                self.send_catalog(peer, &mut channels.control.tx, false)
                    .await?;
                // Closing locally could discard the response before the client reads it.
                connection.closed().await;
                Ok::<_, anyhow::Error>(())
            })
            .await??;
            return Ok(());
        }
        drop(pending);
        let _active = self
            .admit_session()
            .inspect_err(|_| connection.close(HOST_BUSY_CLOSE_CODE.into(), b"host already in use"))
            .context(HostSessionPhase::Admission)?;
        let Suspended {
            id,
            launched,
            paused,
            ..
        } = self
            .open(peer, request)
            .context(HostSessionPhase::SessionSetup)?;
        channels
            .control
            .tx
            .send(Body::SessionOpen(SessionOpen {
                session: Some(id.clone()),
            }))
            .await
            .context(HostSessionPhase::SessionSetup)?;
        let caps = |cap| support.contains(&(cap as i32));
        let compression = if caps(Capability::Lz4) {
            Compression::Lz4Block
        } else if caps(Capability::Zstd) {
            Compression::Zstandard
        } else {
            Compression::None
        };
        let (frames, mut frame_queue) = mpsc::channel::<PendingFrame>(2);
        let mut graphics_tx = channels.graphics.tx;
        let feedback = Arc::new(Mutex::new(VideoFeedback::default()));
        let sender_feedback = feedback.clone();
        let platform = &self.platform;
        let datagrams = caps(Capability::VideoDatagram)
            && caps(Capability::HardwareVideo)
            && connection
                .max_datagram_size()
                .is_some_and(|n| n >= crate::video_datagram::SIZE);
        feedback.lock().unwrap().datagrams = datagrams;
        let graphics = async move {
            while let Some(mut frame) = frame_queue.recv().await {
                if let Body::FrameUpdate(update) = &mut frame.body {
                    update.send_queue_us =
                        Some(frame.queued_at.elapsed().as_micros().min(u32::MAX as u128) as u32);
                }
                let first = match &frame.body {
                    Body::FrameUpdate(frame) if frame.number == 1 => frame.window,
                    _ => None,
                };
                let video_bytes = match &frame.body {
                    Body::FrameUpdate(frame) => frame.video.as_ref().map(|v| v.data.len()),
                    _ => None,
                };
                let window = match &frame.body {
                    Body::FrameUpdate(f) => f.window.map(|id| id.value),
                    _ => None,
                };
                if let Body::FrameUpdate(f) = &frame.body
                    && let Some(id) = window
                    && sender_feedback
                        .lock()
                        .unwrap()
                        .skip_dependent(id, f.full || f.video.as_ref().is_some_and(|v| v.keyframe))
                {
                    continue;
                }
                let started = Instant::now();
                // Keep the first picture and explicit resyncs responsive.
                let span = video_bytes
                    .filter(|_| first.is_none() && frame.refreshed.is_none())
                    .map_or(Duration::ZERO, |bytes| {
                        sender_feedback
                            .lock()
                            .unwrap()
                            .control(window.unwrap())
                            .span(bytes, started.duration_since(frame.queued_at), started)
                    });
                let mut transfer = None;
                if datagrams
                    && frame.refreshed.is_none()
                    && let Body::FrameUpdate(f) = &frame.body
                    && f.video.as_ref().is_some_and(|v| !v.keyframe)
                {
                    let (profile, audio_active) = {
                        let feedback = sender_feedback.lock().unwrap();
                        (
                            feedback.fec.profile(),
                            feedback
                                .last_audio
                                .is_some_and(|at| at.elapsed() < Duration::from_millis(120)),
                        )
                    };
                    if crate::video_datagram::eligible(f) {
                        let path = connection.stats().path;
                        let budget = delta_budget(
                            video_bytes.unwrap(),
                            path.cwnd,
                            path.rtt,
                            frame.queued_at.elapsed(),
                        );
                        let sent = if budget.is_zero() {
                            None
                        } else {
                            tokio::time::timeout(
                                budget,
                                crate::video_datagram::send(
                                    connection,
                                    f,
                                    profile,
                                    span,
                                    audio_active,
                                ),
                            )
                            .await
                            .ok()
                            .flatten()
                        };
                        let Some(sent) = sent else {
                            // A local expiry cannot be repaired by waiting for a remote timeout.
                            // Drop dependent deltas and request a fresh capture on this host.
                            sender_feedback
                                .lock()
                                .unwrap()
                                .expired(window.unwrap(), frame.queued_at.elapsed());
                            continue;
                        };
                        graphics_tx
                            .send(Body::VideoFence(sra_protocol::VideoFence {
                                window: f.window,
                                number: f.number,
                            }))
                            .await?;
                        let mut feedback = sender_feedback.lock().unwrap();
                        feedback.stats.datagram_frames += 1;
                        feedback.stats.video_shards += sent.shards;
                        feedback.stats.parity_shards += sent.parity;
                        feedback.stats.fec_percent =
                            ((profile.1 * 100 + profile.0 / 2) / profile.0) as u32;
                        transfer = Some(sent.paced);
                    } else {
                        sender_feedback.lock().unwrap().stats.video_fallbacks += 1;
                    }
                }
                let pacing = match transfer {
                    Some(t) => t,
                    None => graphics_tx.send_paced(frame.body, span).await?,
                };
                if let Some(bytes) = video_bytes {
                    let mut feedback = sender_feedback.lock().unwrap();
                    if !pacing.is_zero() {
                        feedback.stats.paced_frames += 1;
                        feedback.stats.pacing_us += pacing.as_micros() as u64;
                    }
                    let elapsed = started.elapsed().saturating_sub(pacing);
                    if let Some(id) = window {
                        feedback.active.insert(id, started);
                        feedback
                            .control(id)
                            .blocked(elapsed.max(started.duration_since(frame.queued_at)));
                    }
                    feedback.record(bytes, started.duration_since(frame.queued_at), elapsed);
                }
                if let Some(refreshed) = frame.refreshed {
                    refreshed.store(true, Ordering::Release);
                }
                if let Some(id) = first {
                    platform.window_stage("first_frame_sent", id.value);
                }
            }
            Ok::<_, anyhow::Error>(())
        };
        let mut runtime = Runtime {
            host: self,
            peer,
            launched,
            windows: BTreeMap::new(),
            encoders: BTreeMap::new(),
            capture_cursor: None,
            capture_jobs: Vec::new(),
            pending_input: None,
            window_scan: None,
            scan_live: Arc::new(Mutex::new(true)),
            capture_live: Arc::new(std::sync::RwLock::new(true)),
            retired_video: BTreeSet::new(),
            capture_refresh: BTreeSet::new(),
            stale: BTreeMap::new(),
            paused,
            input: InputState::default(),
            pointer_buttons: BTreeMap::new(),
            key_windows: BTreeMap::new(),
            interrupted_buttons: 0,
            local_input_paused: false,
            active_input_windows: BTreeSet::new(),
            suppressed_keys: BTreeSet::new(),
            last_clipboard: None,
            clipboard_cursor: None,
            clipboard_enabled: false,
            files_enabled: false,
            file_staging: FileStaging::new(&id),
            frames,
            feedback,
            qoi: caps(Capability::Qoi),
            video_encoder: caps(Capability::HardwareVideo)
                .then(|| self.platform.video_encoder())
                .flatten(),
            input_cap: caps(Capability::Input),
            clipboard_cap: caps(Capability::Clipboard),
            window_context_cap: caps(Capability::WindowContext),
            window_resize_cap: caps(Capability::WindowResizeSync),
            pending_context: None,
            last_window_context: None,
            window_context_refresh_budget: (Instant::now(), 0),
            audio_live: Arc::new(Mutex::new(true)),
            audio_cap: caps(Capability::Audio),
            media: Default::default(),
            audio_enabled: false,
            files_cap: caps(Capability::Files),
            compression,
        };
        async {
            let policy = runtime.policy()?;
            runtime
                .sync_windows(&policy, &mut channels.control.tx)
                .await?;
            runtime
                .update_clipboard_permission(policy.clipboard, &mut channels.control.tx, true)
                .await?;
            runtime
                .update_file_permission(policy.files, &mut channels.control.tx, true)
                .await?;
            channels
                .control
                .tx
                .send(Body::SessionReady(SessionReady {}))
                .await
        }
        .await
        .context(HostSessionPhase::SessionSetup)?;
        self.consume_resume(peer, &id);
        status(peer, true);
        #[cfg(unix)]
        let drive = self.drive.serve(
            connection,
            peer,
            self.trust.clone(),
            caps(Capability::SharedDrive),
        );
        #[cfg(not(unix))]
        let drive = std::future::pending::<()>();
        let result = tokio::select! {
            // Recheck ready Opus, input and control work before each video burst.
            biased;
            error = connection.closed() => Err(error.into()),
            _ = drive => unreachable!(),
            result = runtime.run(connection, &mut channels.control, &mut channels.input, &mut channels.clipboard, &mut channels.file) => result,
            result = graphics => result,
        };
        // Publish disconnect before synchronous platform teardown can stall the UI.
        status(peer, false);
        self.platform.reset(runtime.input.reset());
        if self.trust.knows_for(&peer, Direction::Inbound) {
            self.suspend(
                peer,
                Suspended {
                    id,
                    saved: Instant::now(),
                    launched: std::mem::take(&mut runtime.launched),
                    paused: std::mem::take(&mut runtime.paused),
                },
            );
        }
        result
    }

    async fn admit_handshake<T>(
        &self,
        timeout: Duration,
        authenticated: impl Future<Output = Result<T>>,
    ) -> Result<(T, tokio::sync::SemaphorePermit<'_>)> {
        let pending = self
            .pending
            .try_acquire()
            .context("too many pending handshakes")?;
        let peer = tokio::time::timeout(timeout, authenticated)
            .await
            .context("client authentication timed out")??;
        Ok((peer, pending))
    }

    fn admit_session(&self) -> Result<tokio::sync::SemaphorePermit<'_>, HostBusy> {
        self.active.try_acquire().map_err(|_| HostBusy)
    }

    async fn send_catalog(
        &self,
        peer: DeviceId,
        tx: &mut Sender,
        active_session: bool,
    ) -> Result<()> {
        ensure!(self.trust.knows_for(&peer, Direction::Inbound), NotPaired);
        let apps = self.platform.apps()?;
        let tailscale_address = self.listen_port.and_then(|port| {
            self.platform.tailscale_ipv4().map(|address| {
                address
                    .parse::<Ipv4Addr>()
                    .ok()
                    .filter(|ip| matches!(ip.octets(), [100, 64..=127, _, _]))
                    .map(|ip| SocketAddrV4::new(ip, port).to_string())
                    .unwrap_or_default()
            })
        });
        ensure!(self.trust.knows_for(&peer, Direction::Inbound), NotPaired);
        let policy = self.policy(&peer);
        let apps: Vec<_> = apps
            .into_iter()
            .filter(|app| {
                app.app
                    .as_ref()
                    .is_some_and(|id| policy.apps.allows(&id.value))
            })
            .collect();
        let host_model = if active_session {
            self.platform.host_model().filter(|model| model.len() <= 48)
        } else {
            None
        };
        let mut wallpaper_rgba = Vec::new();
        if active_session && !apps.is_empty() {
            let preview = self.platform.wallpaper_preview();
            if preview.len() == 32 * 20 * 4 {
                wallpaper_rgba = preview;
            }
        }
        ensure!(self.trust.knows_for(&peer, Direction::Inbound), NotPaired);
        tx.send(Body::AppList(AppList {
            host_model,
            wallpaper_rgba,
            response: true,
            apps,
            tailscale_address,
        }))
        .await
    }

    fn limit_approval(&self, approval: Approval) -> Approval {
        let approvals = self.approvals.clone();
        Arc::new(move |request| {
            let approved = approvals.clone().try_acquire_owned();
            let approval = approval.clone();
            Box::pin(async move {
                let Ok(_permit) = approved else {
                    return false;
                };
                approval(request).await
            })
        })
    }

    /// Resume the peer's saved session, or open a new one when it has none matching the request.
    fn open(&self, peer: DeviceId, request: Body) -> Result<Suspended> {
        let fresh = || Suspended {
            id: SessionId {
                value: sra_security::random::<32>().to_vec(),
            },
            saved: Instant::now(),
            launched: BTreeMap::new(),
            paused: BTreeSet::new(),
        };
        match request {
            Body::SessionOpen(open) if open.session.is_none() => Ok(fresh()),
            Body::SessionResume(resume) => Ok(self
                .suspended
                .lock()
                .unwrap()
                .get(&peer)
                .filter(|saved| Some(&saved.id) == resume.session.as_ref())
                .cloned()
                .unwrap_or_else(fresh)),
            _ => anyhow::bail!("expected session open or resume"),
        }
    }

    fn consume_resume(&self, peer: DeviceId, id: &SessionId) {
        let mut suspended = self.suspended.lock().unwrap();
        if suspended.get(&peer).is_some_and(|saved| saved.id == *id) {
            suspended.remove(&peer);
        }
    }

    fn suspend(&self, peer: DeviceId, session: Suspended) {
        let mut suspended = self.suspended.lock().unwrap();
        suspended.insert(peer, session);
        while suspended.len() > MAX_SUSPENDED_SESSIONS {
            let oldest = suspended
                .iter()
                .min_by_key(|(_, saved)| saved.saved)
                .map(|(peer, _)| *peer)
                .unwrap();
            suspended.remove(&oldest);
        }
    }
}

type WindowScan = tokio::task::JoinHandle<Result<Vec<ManagedWindow>>>;

struct Runtime<'a> {
    host: &'a Host,
    peer: DeviceId,
    launched: BTreeMap<u64, Launched>,
    windows: BTreeMap<u64, ManagedWindow>,
    encoders: BTreeMap<u64, Encoder>,
    capture_cursor: Option<u64>,
    capture_jobs: Vec<CaptureJob>,
    pending_input: Option<(
        sra_protocol::InputEvent,
        sra_platform_api::PlatformReply<()>,
    )>,
    window_scan: Option<WindowScan>,
    scan_live: Arc<Mutex<bool>>,
    capture_live: Arc<std::sync::RwLock<bool>>,
    retired_video: BTreeSet<u64>,
    capture_refresh: BTreeSet<u64>,
    // A scan can temporarily omit a window without closing it on the host.
    paused: BTreeSet<u64>,
    input: InputState,
    pointer_buttons: BTreeMap<u64, u32>,
    key_windows: BTreeMap<u32, u64>,
    interrupted_buttons: u32,
    local_input_paused: bool,
    active_input_windows: BTreeSet<u64>,
    suppressed_keys: BTreeSet<u32>,
    last_clipboard: Option<ClipboardSync>,
    clipboard_cursor: Option<u64>,
    clipboard_enabled: bool,
    files_enabled: bool,
    file_staging: FileStaging,
    frames: mpsc::Sender<PendingFrame>,
    feedback: Arc<Mutex<VideoFeedback>>,
    stale: BTreeMap<u64, Option<Arc<AtomicBool>>>,
    qoi: bool,
    video_encoder: Option<Arc<dyn VideoEncoder>>,
    input_cap: bool,
    clipboard_cap: bool,
    window_context_cap: bool,
    window_resize_cap: bool,
    pending_context: Option<ContextRequest>,
    last_window_context: Option<Instant>,
    window_context_refresh_budget: (Instant, u8),
    audio_live: Arc<Mutex<bool>>,
    audio_cap: bool,
    media: crate::media::Sender,
    audio_enabled: bool,
    files_cap: bool,
    compression: Compression,
}

// Approximate the serialization cost using the QUIC congestion window. Include
// time already queued, and never hold the shared writer beyond four 60 Hz frames.
fn delta_budget(bytes: usize, cwnd: u64, rtt: Duration, queued: Duration) -> Duration {
    let cost = rtt.as_secs_f64() * bytes as f64 / cwnd.max(1) as f64;
    let limit = Duration::from_secs_f64((0.020 + 1.5 * cost).clamp(0.032, 0.064));
    limit.saturating_sub(queued)
}

#[derive(Default)]
struct VideoFeedback {
    active: BTreeMap<u64, Instant>,
    broken: BTreeSet<u64>,
    refresh_needed: BTreeSet<u64>,
    refresh_ready: Arc<tokio::sync::Notify>,
    fec: crate::video_datagram::AdaptiveFec,
    last_audio: Option<Instant>,
    datagrams: bool,
    controls: BTreeMap<u64, crate::video_quality::VideoControl>,
    next_due: BTreeMap<u64, Instant>,
    stats: sra_platform_api::VideoSendStats,
    peak_wait: Duration,
}

impl VideoFeedback {
    fn expired(&mut self, id: u64, elapsed: Duration) {
        self.stats.expired_frames += 1;
        self.peak_wait = self.peak_wait.max(elapsed);
        self.control(id).blocked(elapsed);
        self.control(id).refresh(Instant::now());
        self.broken.insert(id);
        self.refresh_needed.insert(id);
        self.refresh_ready.notify_one();
    }
    fn skip_dependent(&mut self, id: u64, independent: bool) -> bool {
        if independent {
            self.broken.remove(&id);
            self.refresh_needed.remove(&id);
        }
        self.broken.contains(&id)
    }
    fn control(&mut self, id: u64) -> &mut crate::video_quality::VideoControl {
        self.controls.entry(id).or_default()
    }
    fn bitrate(&self, id: u64, network: u8) -> u8 {
        let limit = self
            .controls
            .get(&id)
            .map_or(network, |c| network.min(c.bitrate_limit()));
        // Divide the shared budget among recently moving video surfaces only.
        let now = Instant::now();
        let others = self
            .active
            .iter()
            .filter(|&(&other, &at)| {
                other != id && now.duration_since(at) < Duration::from_millis(750)
            })
            .count();
        let limit = limit.min((usize::from(network) / (1 + others)).max(10) as u8);
        if !self.datagrams {
            return limit;
        }
        let (k, p) = self.fec.profile();
        (usize::from(limit) * k / (k + p)).max(10) as u8
    }
    fn schedule(&mut self, id: u64, now: Instant) {
        let interval = self.control(id).interval();
        self.next_due.insert(id, now + interval);
    }
    fn remove(&mut self, id: u64) {
        self.active.remove(&id);
        self.broken.remove(&id);
        self.refresh_needed.remove(&id);
        self.controls.remove(&id);
        self.next_due.remove(&id);
    }

    fn record(&mut self, bytes: usize, queue: Duration, write: Duration) {
        self.peak_wait = self.peak_wait.max(queue).max(write);
        self.stats.frames += 1;
        self.stats.bytes += bytes as u64;
        self.stats.largest_frame = self.stats.largest_frame.max(bytes as u64);
        self.stats.peak_queue_us = self.stats.peak_queue_us.max(queue.as_micros() as u64);
        self.stats.peak_write_us = self.stats.peak_write_us.max(write.as_micros() as u64);
    }
}

struct PendingFrame {
    queued_at: Instant,
    body: Body,
    refreshed: Option<Arc<AtomicBool>>,
}

struct CaptureWork {
    window: u64,
    encoder: Encoder,
    slot: mpsc::OwnedPermit<PendingFrame>,
    refresh: bool,
    bitrate_percent: u8,
}

impl CaptureWork {
    fn capture(
        self,
        platform: &dyn HostPlatform,
        video: Option<&dyn VideoEncoder>,
        compression: Compression,
    ) -> (Self, Result<Option<sra_protocol::FrameUpdate>>) {
        let media_us = crate::media::now_us();
        let read_start = Instant::now();
        let update = platform.capture_update_with_video(
            self.window,
            self.refresh,
            video.is_some(),
            self.bitrate_percent,
        );
        self.encode_update(update, media_us, read_start, video, compression)
    }
    fn encode_update(
        mut self,
        update: Result<CaptureUpdate>,
        media_us: u64,
        read_start: Instant,
        video: Option<&dyn VideoEncoder>,
        compression: Compression,
    ) -> Captured {
        let read_us = read_start.elapsed().as_micros().min(u32::MAX as u128) as u32;
        let result = update.and_then(|update| match update {
            CaptureUpdate::Frame(image) => {
                let encode_start = Instant::now();
                let frame = self.encoder.update_adaptive_at(
                    self.window,
                    image,
                    compression,
                    video,
                    encode_start,
                )?;
                let encode_us = encode_start.elapsed().as_micros().min(u32::MAX as u128) as u32;
                Ok(frame.map(|mut frame| {
                    frame.media_us = media_us;
                    frame.capture_us = Some(read_us);
                    frame.encode_us = Some(encode_us);
                    frame
                }))
            }
            CaptureUpdate::Encoded {
                width,
                height,
                video: encoded,
                encode_us,
                media_us,
            } => {
                let mut frame = self.encoder.next_encoded_video(width, height, encoded)?;
                frame.media_us = media_us;
                frame.capture_us = Some(read_us.saturating_sub(encode_us));
                frame.encode_us = Some(encode_us);
                Ok(Some(frame))
            }
            CaptureUpdate::Unchanged => Ok(None),
            CaptureUpdate::Unavailable => anyhow::bail!("no captured image"),
        });
        if result.is_err() {
            self.encoder.resync();
            if let Some(video) = video {
                video.reset(self.window);
            }
        }
        (self, result)
    }
}

type Captured = (CaptureWork, Result<Option<sra_protocol::FrameUpdate>>);

async fn input_allowed(platform: &dyn HostPlatform) -> bool {
    match platform.begin_input_permission() {
        Some(reply) => reply.await.unwrap_or(false),
        None => platform.remote_input_allowed(),
    }
}

// Each job owns its window encoder and one reserved sender slot. Poll both
// handles without detaching either when a different select branch wins.
async fn next_capture_done(
    jobs: &mut [CaptureJob],
) -> (usize, Result<Option<Captured>, tokio::task::JoinError>) {
    std::future::poll_fn(|cx| {
        for (index, job) in jobs.iter_mut().enumerate() {
            if let std::task::Poll::Ready(result) = std::pin::Pin::new(&mut job.task).poll(cx) {
                return std::task::Poll::Ready((index, result));
            }
        }
        std::task::Poll::Pending
    })
    .await
}

struct ContextRequest {
    window: u64,
    request_id: Option<String>,
    reply: PlatformReply<Option<sra_protocol::WindowContext>>,
}

struct CaptureJob {
    window: u64,
    disposition: CaptureDisposition,
    task: tokio::task::JoinHandle<Option<Captured>>,
}

#[derive(PartialEq, Eq)]
enum CaptureDisposition {
    Commit,
    Resync,
    Remove,
}

impl Drop for Runtime<'_> {
    fn drop(&mut self) {
        for job in &self.capture_jobs {
            job.task.abort();
        }
        *self.audio_live.lock().unwrap_or_else(|e| e.into_inner()) = false;
        if self.audio_enabled {
            let _ = self.host.platform.audio_blocks(&self.peer, &[]);
        }
        // Swift queues reset behind the submitted event even if the session
        // closes before its reply. Include a potential down in that reset.
        if let Some((event, _)) = self.pending_input.take() {
            if matches!(&event.event, Some(input_event::Event::Key(k)) if k.pressed)
                || matches!(&event.event, Some(input_event::Event::Pointer(p)) if p.buttons != 0)
            {
                self.record_input(&event);
            }
        }
        self.release_input();
        // Keep the native platform context alive through the last in-flight scan.
        *self.scan_live.lock().unwrap_or_else(|err| err.into_inner()) = false;
        // Stop queued work and let any running platform callback return before resetting codecs.
        *self
            .capture_live
            .write()
            .unwrap_or_else(|err| err.into_inner()) = false;
        for window in self
            .encoders
            .keys()
            .copied()
            .chain(self.capture_jobs.iter().map(|job| job.window))
        {
            self.host.platform.stop_capture(window);
        }
        if let Some(video) = &self.video_encoder {
            let running = self.capture_jobs.iter().map(|job| job.window);
            for window in self
                .encoders
                .keys()
                .chain(&self.retired_video)
                .copied()
                .chain(running)
            {
                video.reset(window);
            }
        }
    }
}

impl Runtime<'_> {
    fn input_permission(&self) -> sra_platform_api::PlatformReply<bool> {
        if !self.input_cap {
            return Box::pin(async { Ok(false) });
        }
        self.host
            .platform
            .begin_input_permission()
            .unwrap_or_else(|| {
                let allowed = self.host.platform.remote_input_allowed();
                Box::pin(async move { Ok(allowed) })
            })
    }

    fn policy(&self) -> Result<PeerPolicy> {
        ensure!(
            self.host.trust.knows_for(&self.peer, Direction::Inbound),
            "peer permission revoked"
        );
        Ok(self.host.policy(&self.peer))
    }

    async fn run(
        &mut self,
        connection: &quinn::Connection,
        control: &mut sra_transport::Stream,
        input: &mut sra_transport::Stream,
        clipboard: &mut sra_transport::Stream,
        file: &mut sra_transport::Stream,
    ) -> Result<()> {
        let clipboard_out = crate::ClipboardOutbox::default();
        let clipboard_writer = clipboard_out.forward(&mut clipboard.tx);
        tokio::pin!(clipboard_writer);
        let mut clipboard_read: Option<PlatformReply<ClipboardChange>> = None;
        let mut clipboard_write: Option<(ClipboardSync, PlatformReply<()>)> = None;
        let mut maintenance = Instant::now();
        let mut active_until = maintenance + Duration::from_secs(1);
        let mut audio_setting = self.host.audio_allowed.subscribe();
        let mut audio_allowed = *audio_setting.borrow_and_update();
        let mut audio_job: Option<tokio::task::JoinHandle<_>> = None;
        let mut capturing_audio = false;
        let mut next_audio = Instant::now();
        let mut app_ticks = tokio::time::interval(Duration::from_secs(1));
        app_ticks.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        let mut next_capture = Instant::now();
        let mut earliest_capture = next_capture;
        let mut frame_limit = next_capture;
        let frame_interval = if self.video_encoder.is_some() {
            crate::video_quality::VideoControl::default().interval()
        } else {
            Duration::ZERO
        };
        let mut round_started = next_capture;
        let mut cadence = CaptureCadence::default();
        let mut round_changed = false;
        let path = connection.stats().path;
        if self.video_encoder.is_some() {
            connection.set_send_window(interactive_send_window(path.cwnd));
        }
        let mut rate = crate::adaptive_bitrate::AdaptiveBitrate::new(path);
        let mut last_sample = next_capture;
        let mut report_start = next_capture;
        let mut report_path = path;
        let mut blocked = Duration::ZERO;
        let mut waiting_for_slot: Option<Instant> = None;
        let mut capture_order = VecDeque::new();
        let mut input_during_capture = false;
        let frames = self.frames.clone();
        let mut last_input_rejection = None;
        // One input at a time preserves press/release and context barriers.
        // Maintenance can request the same permission check without a payload.
        let mut checking: Option<(
            Option<sra_protocol::InputEvent>,
            sra_platform_api::PlatformReply<bool>,
        )> = None;
        let refresh_ready = self.feedback.lock().unwrap().refresh_ready.clone();
        loop {
            tokio::select! {
                _ = refresh_ready.notified() => {
                    let pending = std::mem::take(&mut self.feedback.lock().unwrap().refresh_needed);
                    for id in pending {
                        if self.windows.contains_key(&id) {
                            self.resync_capture(id);
                            next_capture = Instant::now();
                        }
                    }
                }
                request = control.rx.receive() => {
                    self.handle_control(request?, &mut control.tx).await?;
                    if !self.audio_enabled {
                        audio_job = None;
                        capturing_audio = false;
                    }
                }
                message = input.rx.receive(), if checking.is_none() && self.pending_input.is_none() => {
                    self.policy()?;
                    let event = match message? {
                        Body::InputEvent(event) => event,
                        Body::WindowContextRefresh(refresh) => {
                            if refresh.request_id.len() == 36 {
                                self.request_window_context(refresh.window, Some(refresh.request_id))?;
                            }
                            continue;
                        }
                        _ => anyhow::bail!("not an input event"),
                    };
                    sra_input::validate(&event)?;
                    #[cfg(unix)]
                    self.host.drive.activity.input();
                    if event.requires_window_context()
                        && (!self.window_context_cap || !event.window.is_some_and(|id| self.active_input_windows.contains(&id.value)))
                    {
                        continue;
                    }
                    checking = Some((Some(event),self.input_permission()));
                }
                result = async { checking.as_mut().unwrap().1.as_mut().await }, if checking.is_some() => {
                    let (event,_) = checking.take().unwrap();
                    let policy = self.policy()?;
                    let allowed = self.input_cap && result.unwrap_or(false);
                    let local = allowed && self.host.platform.local_input_active();
                    let Some(event) = event else {
                        if local { self.interrupt_for_local_input(); }
                        else if !allowed { self.release_input(); }
                        self.set_local_input_pause(local, &policy, &mut control.tx).await?;
                        continue;
                    };
                    if event.requires_window_context() && !event.window.is_some_and(|id| self.active_input_windows.contains(&id.value)) {
                        continue;
                    }
                    self.set_local_input_pause(local, &policy, &mut control.tx).await?;
                    if local {
                        self.drop_paused_input(&event);
                        continue;
                    }
                    if let Some(input_event::Event::Key(key)) = &event.event
                        && self.suppressed_keys.contains(&key.usage)
                    {
                        if !key.pressed {
                            self.suppressed_keys.remove(&key.usage);
                        }
                        continue;
                    }
                    if self.ignore_interrupted_drag(&event) {
                        continue;
                    }
                    if self.handle_blocked_pointer(&event) {
                        continue;
                    }
                    if allowed
                        && event.window.is_some_and(|id| self.windows.get(&id.value).is_some_and(|window| self.visible(window, &policy)) && !self.paused.contains(&id.value))
                    {
                        let reply = self.host.platform.begin_input(&event,&self.peer).unwrap_or_else(|| {
                            let result = self.host.platform.inject_for_peer(&event,&self.peer);
                            Box::pin(async move {result})
                        });
                        self.pending_input=Some((event,reply));
                    } else if allowed && let Some(window) = event.window {
                        // A final event for an already dismissed popup can arrive
                        // after the next window's mouse-down.
                        self.release_window_input(window.value);
                    } else {
                        self.release_input();
                    }
                }
                injection = async { self.pending_input.as_mut().unwrap().1.as_mut().await }, if self.pending_input.is_some() => {
                    let policy = self.policy()?;
                    let (event,_) = self.pending_input.take().unwrap();
                    match injection {
                        Ok(()) => {
                            self.record_input(&event);
                            if self.local_input_paused || !event.window.is_some_and(|id| self.windows.get(&id.value).is_some_and(|w| self.visible(w,&policy)) && !self.paused.contains(&id.value)) {
                                self.release_input();
                                continue;
                            }
                            active_until=Instant::now()+Duration::from_secs(1);
                            if !matches!(&event.event, Some(input_event::Event::Pointer(p)) if p.buttons == 0) {
                                self.feedback.lock().unwrap().control(event.window.unwrap().value).input(Instant::now());
                            }
                            next_capture = next_capture.min((Instant::now() + INPUT_REPAINT_DELAY).max(earliest_capture));
                            input_during_capture |= !self.capture_jobs.is_empty();
                        }
                        Err(error) if error.is::<sra_platform_api::LocalInputActive>() => {
                            self.set_local_input_pause(true, &policy, &mut control.tx).await?;
                            self.drop_paused_input(&event);
                        }
                        Err(error) if error.is::<sra_platform_api::InputTargetUnavailable>() => {
                            self.release_input();
                            if let Some(input_event::Event::Pointer(pointer)) = &event.event {
                                self.interrupted_buttons = pointer.buttons;
                            }
                            let now = Instant::now();
                            if last_input_rejection.is_none_or(|last| now.duration_since(last) >= Duration::from_secs(2)) {
                                let reason = error.downcast_ref::<sra_platform_api::InputTargetUnavailable>().and_then(|error| error.0);
                                let message = reason.map(|reason| format!("input_target_unavailable:{reason}"));
                                reject(&mut control.tx, message.as_deref().unwrap_or("input_target_unavailable")).await?;
                                last_input_rejection = Some(now);
                            }
                        }
                        Err(error) => return Err(error),
                    }
                }
                result = async { self.pending_context.as_mut().unwrap().reply.as_mut().await }, if self.pending_context.is_some() => {
                    let ContextRequest {window,request_id,..} = self.pending_context.take().unwrap();
                    let policy = self.policy()?;
                    if let Ok(Some(mut context)) = result
                        && self.active_input_windows.contains(&window)
                        && self.windows.get(&window).is_some_and(|entry| self.visible(entry, &policy))
                    {
                        context.window = Some(WindowId { value: window });
                        context.request_id = request_id;
                        control.tx.send(Body::WindowContext(context)).await?;
                    }
                }
                result = &mut clipboard_writer => return result,
                message = clipboard.rx.receive(), if clipboard_write.is_none() => {
                    let policy = self.policy()?;
                    let Body::ClipboardSync(value) = message? else { anyhow::bail!("not a clipboard message"); };
                    if self.clipboard_cap && policy.clipboard && valid_clipboard(&value).is_ok() {
                        clipboard_read = None;
                        clipboard_out.replace(None);
                        let reply = self.host.platform.begin_clipboard_write(&value);
                        clipboard_write = Some((value,reply));
                    }
                }
                result = async {clipboard_write.as_mut().unwrap().1.as_mut().await}, if clipboard_write.is_some() => {
                    let (value,_) = clipboard_write.take().unwrap();
                    if result.is_ok() {
                        self.last_clipboard = Some(value);
                    } else {
                        reject(&mut control.tx, "clipboard_unavailable").await?;
                    }
                }
                result = async {clipboard_read.as_mut().unwrap().as_mut().await}, if clipboard_read.is_some() => {
                    clipboard_read = None;
                    if let Ok(ClipboardChange::Updated {cursor,content}) = result
                        && self.clipboard_enabled && self.policy()?.clipboard {
                        self.clipboard_cursor = cursor;
                        if content != self.last_clipboard {
                            if let Some(value) = &content && valid_clipboard(value).is_ok() {
                                clipboard_out.replace(Some(value.clone()));
                            }
                            self.last_clipboard = content;
                        }
                    }
                }
                _ = audio_setting.changed() => {
                    audio_allowed = *audio_setting.borrow_and_update();
                    if audio_allowed{next_audio=Instant::now();}
                    if !audio_allowed {
                        self.pause_audio();
                        audio_job = None;
                        capturing_audio = false;
                    }
                }
                _ = async{tokio::select!{ _ = self.host.audio_ready.notified()=>{},_ = tokio::time::sleep_until(next_audio.into())=>{} }}, if self.audio_enabled && audio_allowed && audio_job.is_none() => {
                    next_audio=Instant::now()+Duration::from_millis(250);
                    let targets = self.audio_targets()?;
                    if targets.is_empty() && !capturing_audio { continue; }
                    capturing_audio = !targets.is_empty();
                    let platform = self.host.platform.clone();
                    let live = self.audio_live.clone();
                    let peer = self.peer;
                    // A native permission/stream refresh may need the main thread.
                    // Keep at most one pull outstanding, independent of graphics.
                    let windows: Vec<_> = targets.iter().map(|&(id, _)| id).collect();
                    audio_job=Some(if let Some(reply)=platform.begin_audio(&peer,&windows){
                        tokio::spawn(async move{reply.await.ok().map(|blocks|(targets,blocks))})
                    }else{tokio::task::spawn_blocking(move || {
                        let active = live.lock().unwrap();
                        if !*active { return None; }
                        platform.audio_blocks(&peer, &windows).ok().map(|blocks| (targets, blocks))
                    })});
                }
                pulled = async { audio_job.as_mut().unwrap().await }, if audio_job.is_some() => {
                    audio_job = None;
                    if let Some((targets, blocks)) = pulled?
                        && *audio_setting.borrow() && self.audio_enabled && self.audio_targets()? == targets {
                        let allowed = targets.into_iter().map(|(_, instance)| instance).collect();
                        if !blocks.is_empty() {
                            self.feedback.lock().unwrap().last_audio = Some(Instant::now());
                        }
                        self.media.send(connection, &allowed, blocks);
                    }
                }
                message = file.rx.receive() => {
                    let policy = self.policy()?;
                    let Body::FileTransfer(chunk) = message? else { anyhow::bail!("not a file transfer message"); };
                    self.handle_file_chunk(chunk, &policy, &mut control.tx).await?;
                }
                _ = self.host.frame_ready.notified(),
                    if self.capture_jobs.is_empty() && capture_order.is_empty() && self.has_capturable_window() =>
                {
                    cadence.notified = true;
                    next_capture = next_capture.min(round_started + READY_COALESCE_INTERVAL).max(frame_limit);
                }
                _ = tokio::time::sleep_until(next_capture.into()),
                    if self.capture_jobs.is_empty() && capture_order.is_empty() && self.has_capturable_window() =>
                {
                    round_started = Instant::now();
                    capture_order = self.capture_order().into();
                    if self.video_encoder.is_some(){
                        let feedback=self.feedback.lock().unwrap();
                        capture_order.retain(|id|self.capture_refresh.contains(id)||feedback.next_due.get(id).is_none_or(|due|*due<=round_started));
                        if capture_order.is_empty(){
                            frame_limit=self.encoders.keys().filter(|id|!self.paused.contains(id)).filter_map(|id|feedback.next_due.get(id)).copied().min().unwrap_or(round_started+frame_interval);
                            next_capture=frame_limit;
                            continue;
                        }
                    }
                    waiting_for_slot = (frames.capacity() == 0).then(Instant::now);
                }
                slot = frames.clone().reserve_owned(), if self.capture_jobs.len() < 2 && !capture_order.is_empty() => {
                    let slot = slot.context("graphics sender closed")?;
                    while let Some(window) = capture_order.pop_front() {
                        if self.can_capture(window) {
                            if let Some(start) = waiting_for_slot.take() {
                                blocked = blocked.max(start.elapsed());
                            }
                            let mut work = self.capture_work(window, slot);
                            work.bitrate_percent = self.feedback.lock().unwrap().bitrate(window,rate.percent());
                            self.start_capture(work);
                            break;
                        }
                    }
                }
                (index, captured) = next_capture_done(&mut self.capture_jobs), if !self.capture_jobs.is_empty() => {
                    let job = self.capture_jobs.swap_remove(index);
                    let captured = captured?.context("graphics worker stopped")?;
                    if self.video_encoder.is_some() && matches!(&captured.1,Ok(Some(_))){
                        self.feedback.lock().unwrap().schedule(job.window,round_started);
                    }
                    round_changed |= !matches!(&captured.1, Ok(None));
                    if round_changed{active_until=Instant::now()+Duration::from_secs(1);}
                    self.finish_capture(captured, job.disposition);
                    self.reset_retired_video();
                    let now = Instant::now();
                    waiting_for_slot = (frames.capacity() == 0).then_some(now);
                    if capture_order.is_empty() && self.capture_jobs.is_empty() {
                        // Limit the next encoding round, including early wakes from
                        // ScreenCaptureKit. Unchanged pulls should never delay fresh pixels.
                        frame_limit = if round_changed { round_started + frame_interval } else { now };
                        earliest_capture = (now + MIN_CAPTURE_INTERVAL).max(frame_limit);
                        let interval = cadence.after_round(round_changed || input_during_capture);
                        round_changed = false;
                        next_capture = if input_during_capture { earliest_capture } else { (now + interval).max(frame_limit) };
                        input_during_capture = false;
                    }
                }
                snapshot = async { self.window_scan.as_mut().unwrap().await }, if self.window_scan.is_some() => {
                    self.window_scan = None;
                    let windows = snapshot.context("window worker stopped")?.context(WindowSnapshotFailed)?;
                    self.apply_windows(windows, &self.policy()?, &mut control.tx).await?;
                }
                _ = tokio::time::sleep_until(maintenance.into()) => {
                    let period=if Instant::now()<active_until || !self.pointer_buttons.is_empty() || self.local_input_paused {200}else{500};
                    maintenance=Instant::now()+Duration::from_millis(period);
                    if self.video_encoder.is_some() && last_sample.elapsed() >= Duration::from_millis(500) {
                        let path = connection.stats().path;
                        connection.set_send_window(interactive_send_window(path.cwnd));
                        // A queued frame may wait on QUIC even if there is no
                        // subsequent capture trying to reserve the next slot.
                        let mut feedback = self.feedback.lock().unwrap();
                        let wait = std::mem::take(&mut feedback.peak_wait);
                        let pressure = wait.max(std::mem::take(&mut blocked));
                        #[cfg(unix)]
                        self.host.drive.activity.video(pressure, feedback.stats.frames);
                        let previous_rate = rate.percent();
                        rate.sample(path, pressure);
                        last_sample = Instant::now();
                        feedback.fec.sample(path.sent_packets,path.lost_packets);
                        for control in feedback.controls.values_mut(){
                            control.sample(last_sample,Duration::ZERO,rate.percent()<previous_rate);
                        }
                        if report_start.elapsed() >= Duration::from_secs(5) {
                            let mut stats = std::mem::take(&mut feedback.stats);
                            stats.target_fps = feedback.controls.values().map(|c|c.fps()).min().unwrap_or(60);
                            stats.interactive = feedback.controls.values().any(|c|c.interactive(last_sample));
                            stats.bitrate_percent=feedback.controls.keys().map(|&id|feedback.bitrate(id,rate.percent())).min().unwrap_or(rate.percent());
                            drop(feedback);
                            stats.duration_ms = report_start.elapsed().as_millis() as u64;
                            stats.sent_packets = path.sent_packets.saturating_sub(report_path.sent_packets);
                            stats.lost_packets = path.lost_packets.saturating_sub(report_path.lost_packets);

                            report_path = path;
                            report_start = last_sample;
                            if stats.frames != 0 || stats.expired_frames!=0 { self.host.platform.video_send_stats(&stats); }
                        }
                    }
                    let policy = self.policy()?;
                    if checking.is_none() && self.pending_input.is_none() {
                        checking = Some((None,self.input_permission()));
                    }
                    self.schedule_window_scan();
                    self.update_clipboard_permission(policy.clipboard, &mut control.tx, false).await?;
                    self.update_file_permission(policy.files, &mut control.tx, false).await?;
                    if !self.clipboard_enabled {
                        clipboard_write = None;
                        clipboard_read = None;
                        clipboard_out.replace(None);
                    } else if clipboard_read.is_none() && clipboard_write.is_none() {
                        clipboard_read = Some(self.host.platform.begin_clipboard_read(self.clipboard_cursor));
                    }
                }
                _ = app_ticks.tick() => {
                    self.policy()?;
                    self.report_stopped_apps(&mut control.tx).await?;
                }
            }
        }
    }

    fn pause_audio(&mut self) {
        *self.audio_live.lock().unwrap_or_else(|e| e.into_inner()) = false;
        self.audio_live = Arc::new(Mutex::new(true));
        self.media.pause();
        let _ = self.host.platform.audio_blocks(&self.peer, &[]);
    }

    fn audio_targets(&self) -> Result<Vec<(u64, u64)>> {
        let policy = self.policy()?;
        let mut instances = BTreeSet::new();
        Ok(self
            .windows
            .iter()
            .filter_map(|(&id, window)| {
                let instance = window.window.instance?.value;
                (self.audio_visible(window, &policy) && instances.insert(instance))
                    .then_some((id, instance))
            })
            .collect())
    }

    fn audio_visible(&self, window: &ManagedWindow, policy: &PeerPolicy) -> bool {
        // Process-wide audio cannot be isolated to a session-created window.
        self.visible(window, policy)
            && (policy.allow_existing_windows
                || window.window.instance.is_some_and(|instance| {
                    self.launched
                        .get(&instance.value)
                        .is_some_and(|app| app.app == window.app && app.new_instance)
                }))
    }

    fn interrupt_for_local_input(&mut self) {
        self.suppressed_keys.extend(&self.input.keys);
        self.release_input();
    }

    async fn set_local_input_pause(
        &mut self,
        paused: bool,
        policy: &PeerPolicy,
        tx: &mut Sender,
    ) -> Result<()> {
        if paused {
            self.interrupt_for_local_input();
        }
        let may_notify = self.active_input_windows.iter().any(|id| {
            self.windows
                .get(id)
                .is_some_and(|window| self.visible(window, policy))
        });
        if !may_notify {
            self.local_input_paused = false;
        } else if self.local_input_paused != paused {
            self.local_input_paused = paused;
            reject(
                tx,
                if paused {
                    "local_input_active"
                } else {
                    "local_input_resumed"
                },
            )
            .await?;
        }
        Ok(())
    }

    fn drop_paused_input(&mut self, event: &sra_protocol::InputEvent) {
        match &event.event {
            Some(input_event::Event::Key(key)) if key.pressed => {
                self.suppressed_keys.insert(key.usage);
            }
            Some(input_event::Event::Key(key)) => {
                self.suppressed_keys.remove(&key.usage);
            }
            Some(input_event::Event::Pointer(pointer)) => {
                self.interrupted_buttons = pointer.buttons
            }
            _ => {}
        }
    }

    fn record_input(&mut self, event: &sra_protocol::InputEvent) {
        if let (Some(window), Some(input_event::Event::Key(key))) = (event.window, &event.event) {
            if key.pressed {
                self.key_windows.entry(key.usage).or_insert(window.value);
            } else {
                self.key_windows.remove(&key.usage);
            }
        }
        if let (Some(window), Some(input_event::Event::Pointer(pointer))) =
            (event.window, &event.event)
        {
            self.pointer_buttons.retain(|_, buttons| {
                *buttons &= pointer.buttons;
                *buttons != 0
            });
            let pressed = pointer.buttons & !self.input.buttons;
            if pressed != 0 {
                *self.pointer_buttons.entry(window.value).or_default() |= pressed;
            }
        }
        self.input.record(event);
    }

    fn release_input(&mut self) {
        self.pointer_buttons.clear();
        self.key_windows.clear();
        if self.input != InputState::default() {
            self.interrupted_buttons |= self.input.buttons;
            self.host.platform.reset(self.input.reset());
        }
    }

    fn release_window_input(&mut self, id: u64) {
        // A click can dismiss a different window between down and up. Only
        // cancel the gesture if the target holding input actually went away.
        if self.key_windows.values().any(|&window| window == id) {
            self.release_input();
        } else {
            self.release_pointer_buttons(id);
        }
    }

    fn ignore_interrupted_drag(&mut self, event: &sra_protocol::InputEvent) -> bool {
        if self.interrupted_buttons == 0 {
            return false;
        }
        let Some(input_event::Event::Pointer(pointer)) = &event.event else {
            return false;
        };
        self.reset_pointer_buttons(self.input.buttons & !pointer.buttons);
        self.interrupted_buttons = pointer.buttons;
        true
    }

    fn release_pointer_buttons(&mut self, window: u64) {
        if let Some(buttons) = self.pointer_buttons.remove(&window) {
            self.reset_pointer_buttons(buttons);
        }
    }

    fn reset_pointer_buttons(&mut self, buttons: u32) {
        if buttons != 0 {
            self.interrupted_buttons |= buttons;
            self.input.buttons &= !buttons;
            self.pointer_buttons.retain(|_, held| {
                *held &= !buttons;
                *held != 0
            });
            self.host.platform.reset(InputState {
                buttons,
                ..InputState::default()
            });
        }
    }

    async fn handle_control(&mut self, body: Body, tx: &mut Sender) -> Result<()> {
        let policy = self.policy()?;
        match body {
            Body::VideoQuality(q) => {
                if self.video_encoder.is_some()
                    && q.window.is_some_and(|id| {
                        !self.paused.contains(&id.value)
                            && self
                                .windows
                                .get(&id.value)
                                .is_some_and(|w| self.visible(w, &policy))
                    })
                {
                    let mut feedback = self.feedback.lock().unwrap();
                    if feedback
                        .control(q.window.unwrap().value)
                        .observe(&q, Instant::now())
                    {
                        let stats = &mut feedback.stats;
                        stats.quality_reports += 1;
                        stats.client_late += u64::from(q.late);
                        stats.client_skipped += u64::from(q.received - q.submitted);
                        stats.peak_client_p90_us = stats.peak_client_p90_us.max(q.queue_p90_us);
                    }
                }
            }
            Body::AudioSubscription(request) if self.audio_cap => {
                if self.audio_enabled && !request.enabled {
                    self.pause_audio();
                }
                self.audio_enabled = request.enabled;
                if request.enabled {
                    self.host.notify_audio_ready();
                }
            }
            Body::AppList(request) if !request.response => {
                self.host.send_catalog(self.peer, tx, true).await?;
            }
            Body::AppLaunch(request) => {
                let app = request.app.context("missing AppID")?;
                if !policy.apps.allows(&app.value)
                    || !self
                        .host
                        .platform
                        .apps()?
                        .iter()
                        .any(|candidate| candidate.app.as_ref() == Some(&app))
                {
                    return reject(tx, "application is not shared").await;
                }
                if !self.make_launch_room(tx).await? {
                    return reject(tx, "too many app instances in this session").await;
                }
                let policy = self.policy()?;
                if !policy.apps.allows(&app.value) {
                    return reject(tx, "application is not shared").await;
                }
                let launch = match self.host.platform.launch_for_peer(&app, &self.peer) {
                    Ok(launch) => launch,
                    Err(error) if error.is::<sra_platform_api::ScreenRecordingDenied>() => {
                        return reject(tx, "screen_recording_denied").await;
                    }
                    Err(error) if error.is::<sra_platform_api::ExistingWindowAccessRequired>() => {
                        return reject(tx, "existing_window_access_required").await;
                    }
                    Err(error) => {
                        let reason = error
                            .downcast_ref::<sra_platform_api::VirtualDisplayUnavailable>()
                            .map_or("platform could not launch application", |error| {
                                error.reason()
                            });
                        return reject(tx, reason).await;
                    }
                };
                let id = launch.instance;
                let managed = self.launched.entry(id).or_insert_with(|| Launched {
                    quit_owned: launch.new_instance,
                    app: app.clone(),
                    new_instance: launch.new_instance,
                    created_windows: BTreeSet::new(),
                });
                ensure!(
                    managed.app == app,
                    "platform reused an application instance ID"
                );
                managed.created_windows.extend(launch.created_windows);
                tx.send(Body::AppStateChanged(AppStateChanged {
                    app: Some(app),
                    instance: Some(AppInstanceId { value: id }),
                    running: true,
                    can_quit: managed.quit_owned,
                }))
                .await?;
                self.sync_windows(&policy, tx).await?;
            }
            Body::AppQuitRequest(sra_protocol::AppQuitRequest { instance })
            | Body::AppTerminate(sra_protocol::AppInstance { instance }) => {
                let requested = instance.is_some_and(|id| {
                    if !self.can_quit_instance(id.value, &policy) {
                        return false;
                    }
                    let app = self
                        .launched
                        .get(&id.value)
                        .map(|launched| launched.app.clone())
                        .or_else(|| {
                            self.windows.values().find_map(|entry| {
                                (entry.window.instance == Some(id) && self.visible(entry, &policy))
                                    .then(|| entry.app.clone())
                            })
                        });
                    app.is_some_and(|app| {
                        policy.apps.allows(&app.value)
                            && self.host.trust.knows_for(&self.peer, Direction::Inbound)
                            && self
                                .host
                                .platform
                                .quit_owned(id.value, &app, &self.peer)
                                .unwrap_or(false)
                    })
                });
                if let Some(id) = instance {
                    self.host.platform.window_stage(
                        if requested {
                            "app_quit_requested"
                        } else {
                            "app_quit_rejected"
                        },
                        id.value,
                    );
                }
                tx.send(Body::AppQuitResult(sra_protocol::AppQuitResult {
                    instance,
                    requested,
                }))
                .await?;
            }
            Body::AppActivate(value) => {
                let id = value.instance.context("missing AppInstanceID")?;
                let Some(launched) = self.launched.get(&id.value) else {
                    return reject(tx, "application instance is not managed by this session").await;
                };
                if !policy.apps.allows(&launched.app.value)
                    || (!policy.allow_existing_windows && !launched.new_instance)
                    || !input_allowed(self.host.platform.as_ref()).await
                {
                    return reject(
                        tx,
                        "application instance is not available for remote control",
                    )
                    .await;
                }
                self.host.platform.activate(id.value)?;
            }
            Body::WindowFocus(reference) => {
                if let Some(window) = reference.window
                    && !self.paused.contains(&window.value)
                    && self.input.buttons == 0
                    && self.input.keys.is_empty()
                    && self
                        .windows
                        .get(&window.value)
                        .is_some_and(|window| self.visible(window, &policy))
                    && input_allowed(self.host.platform.as_ref()).await
                {
                    self.host.platform.focus(window.value)?;
                }
            }
            Body::WindowContextRequest(reference) => {
                self.request_window_context(reference.window, None)?;
            }
            Body::WindowResizeRequest(request) if self.window_resize_cap => {
                self.discard_previous_scan().await;
                self.resize_window(request, &policy, tx).await?;
            }
            Body::ClientDisplayMetrics(metrics) => {
                if metrics.width > 0 && metrics.height > 0 {
                    self.host.platform.set_client_display(
                        metrics.width,
                        metrics.height,
                        metrics.scale.clamp(1, 3),
                    );
                }
            }
            Body::WindowMinimize(reference) => {
                if let Some(window) = reference.window
                    && self.windows.contains_key(&window.value)
                {
                    self.paused.insert(window.value);
                    self.host.platform.stop_capture(window.value);
                    self.deactivate_input_window(window.value);
                }
            }
            Body::WindowRestore(reference) => {
                if let Some(window) = reference.window
                    && self
                        .windows
                        .get(&window.value)
                        .is_some_and(|entry| self.visible(entry, &policy))
                {
                    self.active_input_windows.insert(window.value);
                    if self.paused.remove(&window.value) {
                        self.resync_capture(window.value);
                    }
                }
            }
            Body::StreamResync(stream) => {
                if let (Some(window), Some(stream)) = (stream.window, stream.stream)
                    && window.value == stream.value
                    && self
                        .windows
                        .get(&window.value)
                        .is_some_and(|entry| self.visible(entry, &policy))
                {
                    self.host
                        .platform
                        .window_stage("stream_resync_requested", window.value);
                    self.feedback
                        .lock()
                        .unwrap()
                        .control(window.value)
                        .refresh(Instant::now());
                    if !self.capture_refresh.contains(&window.value) {
                        self.resync_capture(window.value);
                    }
                }
            }
            _ => return reject(tx, "message is not supported on the control channel").await,
        }
        Ok(())
    }

    async fn resize_window(
        &mut self,
        request: sra_protocol::WindowResizeRequest,
        policy: &PeerPolicy,
        tx: &mut Sender,
    ) -> Result<()> {
        let Some(window) = request.window else {
            return Ok(());
        };
        let id = window.value;
        let Some(entry) = self
            .windows
            .get(&id)
            .filter(|entry| self.visible(entry, policy))
        else {
            return Ok(());
        };
        let mut bounds = entry.window.bounds;
        let allowed = self.input_cap && input_allowed(self.host.platform.as_ref()).await;
        let local = allowed && self.host.platform.local_input_active();
        self.set_local_input_pause(local, policy, tx).await?;
        if allowed
            && !local
            && !self.paused.contains(&id)
            && (1..=16_384).contains(&request.width)
            && (1..=16_384).contains(&request.height)
            && let Ok(Some(actual)) =
                self.host
                    .platform
                    .resize_for_peer(id, request.width, request.height, &self.peer)
        {
            bounds = Some(actual);
            if let Some(previous) = self
                .windows
                .get_mut(&id)
                .and_then(|entry| entry.window.bounds.as_mut())
            {
                previous.width = actual.width;
                previous.height = actual.height;
            }
        }
        tx.send(Body::WindowResize(WindowGeometry {
            window: Some(window),
            bounds,
            request_id: request.request_id.filter(|id| *id != 0),
        }))
        .await
    }

    fn request_window_context(
        &mut self,
        window: Option<WindowId>,
        request_id: Option<String>,
    ) -> Result<()> {
        let Some(id) = window.map(|id| id.value) else {
            return Ok(());
        };
        let policy = self.policy()?;
        if !self.window_context_cap
            || !self.input_cap
            || !self.active_input_windows.contains(&id)
            || !self
                .windows
                .get(&id)
                .is_some_and(|entry| self.visible(entry, &policy))
        {
            return Ok(());
        }
        if request_id.is_none() && self.input.buttons != 0 {
            return Ok(());
        }
        if request_id.is_some() {
            let (start, count) = &mut self.window_context_refresh_budget;
            if start.elapsed() >= Duration::from_millis(200) {
                *start = Instant::now();
                *count = 0;
            }
            if *count >= 4 {
                return Ok(());
            }
            *count += 1;
        } else {
            if self
                .last_window_context
                .is_some_and(|last| last.elapsed() < Duration::from_millis(200))
            {
                return Ok(());
            }
            self.last_window_context = Some(Instant::now());
        }
        // An explicit caret refresh supersedes an older query. Background
        // menu refreshes must not displace a pending text request.
        if request_id.is_some() || self.pending_context.is_none() {
            self.pending_context = Some(ContextRequest {
                window: id,
                request_id,
                reply: self.host.platform.begin_window_context(id, &self.peer),
            });
        }
        Ok(())
    }

    // A window created by a launch handoff grants no authority over
    // unrelated windows in the browser process, including via Quit.
    fn can_quit_instance(&self, instance: u64, policy: &PeerPolicy) -> bool {
        policy.allow_existing_windows
            || self
                .launched
                .get(&instance)
                .is_some_and(|launch| launch.new_instance)
    }

    fn visible(&self, entry: &ManagedWindow, policy: &PeerPolicy) -> bool {
        let (Some(window), Some(instance)) = (entry.window.window, entry.window.instance) else {
            return false;
        };
        policy.apps.allows(&entry.app.value)
            && (policy.allow_existing_windows
                || self.launched.get(&instance.value).is_some_and(|item| {
                    item.app == entry.app
                        && (item.new_instance || item.created_windows.contains(&window.value))
                }))
    }

    fn deactivate_input_window(&mut self, id: u64) {
        self.release_window_input(id);
        self.active_input_windows.remove(&id);
        if self.active_input_windows.is_empty() {
            self.local_input_paused = false;
        }
    }

    // A native window enumeration can wait for WindowServer. Keep at most
    // one in flight so the session can still serve input, audio and frames.
    fn schedule_window_scan(&mut self) {
        if self.window_scan.is_some() {
            return;
        }
        let platform = self.host.platform.clone();
        let live = self.scan_live.clone();
        self.window_scan = Some(tokio::task::spawn_blocking(move || {
            let active = live.lock().unwrap();
            ensure!(*active, "window scan cancelled");
            platform.windows()
        }));
    }

    // An explicit launch or resize supersedes an earlier geometry snapshot.
    async fn discard_previous_scan(&mut self) {
        if let Some(scan) = self.window_scan.take() {
            let _ = scan.await;
        }
    }

    async fn sync_windows(&mut self, policy: &PeerPolicy, tx: &mut Sender) -> Result<()> {
        self.discard_previous_scan().await;
        let windows = self.host.platform.windows().context(WindowSnapshotFailed)?;
        self.apply_windows(windows, policy, tx).await
    }

    async fn apply_windows(
        &mut self,
        windows: Vec<ManagedWindow>,
        policy: &PeerPolicy,
        tx: &mut Sender,
    ) -> Result<()> {
        let mut updated: BTreeMap<_, _> = windows
            .into_iter()
            .filter(|entry| {
                let visible = self.visible(entry, policy);
                if !visible && let Some(window) = entry.window.window {
                    self.host
                        .platform
                        .window_stage("window_session_policy_rejected", window.value);
                }
                visible
            })
            .take(MAX_SHARED_WINDOWS)
            .map(|entry| (entry.window.window.unwrap().value, entry))
            .collect();
        let known: BTreeSet<_> = updated.keys().copied().collect();
        for entry in updated.values_mut() {
            entry.window.app = Some(entry.app.clone());
            entry.window.can_quit = entry
                .window
                .instance
                .is_some_and(|id| self.can_quit_instance(id.value, policy));
            if entry
                .window
                .parent
                .is_some_and(|parent| !known.contains(&parent.value))
            {
                entry.window.parent = None;
            }
        }
        let removed: Vec<_> = self
            .windows
            .keys()
            .filter(|id| !updated.contains_key(id))
            .copied()
            .collect();
        for id in removed {
            if let Some(instance) = self.windows[&id].window.instance
                && let Some(launch) = self.launched.get_mut(&instance.value)
            {
                launch.created_windows.remove(&id);
            }
            self.remove_capture(id);
            self.stale.remove(&id);
            self.deactivate_input_window(id);
            let window = Some(WindowId { value: id });
            if self.qoi {
                tx.send(Body::StreamDetach(stream_for(id))).await?;
            }
            tx.send(Body::WindowDestroy(WindowRef { window })).await?;
        }
        for (&id, entry) in &updated {
            let new = &entry.window;
            if let Some(previous) = self.windows.get(&id) {
                let previous = &previous.window;
                if previous.title != new.title {
                    tx.send(Body::WindowTitleChanged(WindowTitle {
                        window: new.window,
                        title: new.title.clone(),
                    }))
                    .await?;
                }
                if previous.parent != new.parent {
                    tx.send(Body::WindowParentChanged(WindowParent {
                        window: new.window,
                        parent: new.parent,
                    }))
                    .await?;
                }
                if previous.bounds != new.bounds {
                    if previous.bounds.map(|r| (r.x, r.y)) != new.bounds.map(|r| (r.x, r.y)) {
                        tx.send(Body::WindowMove(WindowGeometry {
                            window: new.window,
                            bounds: new.bounds,
                            request_id: None,
                        }))
                        .await?;
                    }
                    if previous.bounds.map(|r| (r.width, r.height))
                        != new.bounds.map(|r| (r.width, r.height))
                    {
                        tx.send(Body::WindowResize(WindowGeometry {
                            window: new.window,
                            bounds: new.bounds,
                            request_id: None,
                        }))
                        .await?;
                    }
                }
            } else {
                tx.send(Body::WindowCreate(new.clone())).await?;
                self.host.platform.window_stage("window_create_sent", id);
                if self.qoi {
                    self.encoders.insert(id, Encoder::default());
                    tx.send(Body::StreamAttach(stream_for(id))).await?;
                }
                if self.paused.contains(&id) {
                    tx.send(Body::WindowMinimize(WindowRef { window: new.window }))
                        .await?;
                }
            }
        }
        self.windows = updated;
        Ok(())
    }

    async fn report_stopped_apps(&mut self, tx: &mut Sender) -> Result<()> {
        let stopped: Vec<_> = self
            .launched
            .iter()
            .filter(|(id, launch)| launch.quit_owned && !self.host.platform.is_running(**id))
            .map(|(&id, _)| id)
            .collect();
        for id in stopped {
            let launch = self.launched.remove(&id).unwrap();
            tx.send(Body::AppStateChanged(AppStateChanged {
                app: Some(launch.app),
                instance: Some(AppInstanceId { value: id }),
                running: false,
                can_quit: false,
            }))
            .await?;
        }
        Ok(())
    }

    async fn make_launch_room(&mut self, tx: &mut Sender) -> Result<bool> {
        if self.launched.len() >= MAX_OPENED_INSTANCES {
            self.report_stopped_apps(tx).await?;
        }
        Ok(make_launch_room(
            &mut self.launched,
            self.host.platform.as_ref(),
        ))
    }

    fn handle_blocked_pointer(&mut self, event: &sra_protocol::InputEvent) -> bool {
        if !self.pointer_blocked(event) {
            return false;
        }
        if let Some(input_event::Event::Pointer(pointer)) = &event.event {
            self.reset_pointer_buttons(self.input.buttons & !pointer.buttons);
        }
        true
    }

    fn pointer_blocked(&self, event: &sra_protocol::InputEvent) -> bool {
        matches!(
            event.event,
            Some(input_event::Event::Pointer(_) | input_event::Event::Scroll(_))
        ) && event.window.is_some_and(|id| self.stream_stale(id.value))
    }

    fn stream_stale(&self, window: u64) -> bool {
        self.stale.get(&window).is_some_and(|frame| {
            frame
                .as_ref()
                .is_none_or(|sent| !sent.load(Ordering::Acquire))
        })
    }

    fn capture_order(&self) -> Vec<u64> {
        let mut order: Vec<_> = self
            .encoders
            .keys()
            .copied()
            .filter(|id| !self.paused.contains(id))
            .collect();
        if let Some(last) = self.capture_cursor {
            let next = order.partition_point(|window| *window <= last);
            order.rotate_left(next);
        }
        // Sample the dragged window first, without skipping any other window.
        if !self.pointer_buttons.is_empty() {
            order.sort_by_key(|id| !self.pointer_buttons.contains_key(id));
        }
        order
    }

    fn has_capturable_window(&self) -> bool {
        self.encoders.keys().any(|id| !self.paused.contains(id))
    }

    fn can_capture(&self, window: u64) -> bool {
        !self.paused.contains(&window) && self.encoders.contains_key(&window)
    }

    fn capture_work(&mut self, window: u64, slot: mpsc::OwnedPermit<PendingFrame>) -> CaptureWork {
        self.capture_cursor = Some(window);
        let encoder = self.encoders.remove(&window).unwrap();
        CaptureWork {
            window,
            bitrate_percent: 100,
            refresh: self.capture_refresh.contains(&window) || encoder.needs_lossless_recovery(),
            encoder,
            slot,
        }
    }

    fn video_for_window(&self, window: u64) -> Option<Arc<dyn VideoEncoder>> {
        // A popup's alpha mask is part of its shape. Keep it in the lossless
        // path even if animated content would normally trigger video encoding.
        if self.windows.get(&window)?.window.parent.is_some() {
            return None;
        }
        self.video_encoder.clone()
    }

    fn start_capture(&mut self, work: CaptureWork) {
        let window = work.window;
        let live = self.capture_live.clone();
        let platform = self.host.platform.clone();
        let video = self.video_for_window(window);
        let compression = self.compression;
        let read_start = Instant::now();
        let media_us = crate::media::now_us();
        let task = if let Some(reply) =
            platform.begin_capture(window, work.refresh, video.is_some(), work.bitrate_percent)
        {
            tokio::spawn(async move {
                let update = reply.await;
                tokio::task::spawn_blocking(move || {
                    let active = live.read().unwrap();
                    active.then(|| {
                        work.encode_update(
                            update,
                            media_us,
                            read_start,
                            video.as_deref(),
                            compression,
                        )
                    })
                })
                .await
                .ok()
                .flatten()
            })
        } else {
            tokio::task::spawn_blocking(move || {
                let live = live.read().unwrap();
                live.then(|| work.capture(platform.as_ref(), video.as_deref(), compression))
            })
        };
        self.capture_jobs.push(CaptureJob {
            window,
            disposition: CaptureDisposition::Commit,
            task,
        });
    }

    fn finish_capture(&mut self, (work, frame): Captured, disposition: CaptureDisposition) {
        let CaptureWork {
            window,
            mut encoder,
            slot,
            ..
        } = work;
        if disposition == CaptureDisposition::Remove {
            self.host.platform.stop_capture(window);
            return;
        }
        let visible = !self.paused.contains(&window)
            && self.host.trust.knows_for(&self.peer, Direction::Inbound)
            && self
                .windows
                .get(&window)
                .is_some_and(|entry| self.visible(entry, &self.host.policy(&self.peer)));
        if disposition == CaptureDisposition::Resync || !visible {
            if !visible {
                self.host.platform.stop_capture(window);
            }
            encoder.resync();
            self.capture_refresh.insert(window);
            self.encoders.insert(window, encoder);
            return;
        }
        self.encoders.insert(window, encoder);
        match frame {
            Ok(Some(mut frame)) => {
                self.capture_refresh.remove(&window);
                frame.window = Some(WindowId { value: window });
                frame.stream = Some(StreamId { value: window });
                let refreshed = self.stale.get_mut(&window).and_then(|pending| {
                    if pending.is_some() {
                        return None;
                    }
                    let sent = Arc::new(AtomicBool::new(false));
                    *pending = Some(sent.clone());
                    Some(sent)
                });
                slot.send(PendingFrame {
                    queued_at: Instant::now(),
                    body: Body::FrameUpdate(frame),
                    refreshed,
                });
            }
            Ok(None) => {}
            Err(_) => {
                self.capture_refresh.insert(window);
                if !matches!(self.stale.insert(window, None), Some(None)) {
                    slot.send(PendingFrame {
                        queued_at: Instant::now(),
                        body: Body::StreamResync(stream_for(window)),
                        refreshed: None,
                    });
                    self.release_pointer_buttons(window);
                }
            }
        }
    }

    fn resync_capture(&mut self, window: u64) {
        self.host.notify_frame_ready();
        if let Some(encoder) = self.encoders.get_mut(&window) {
            encoder.resync();
            self.capture_refresh.insert(window);
        }
        if let Some(job) = self
            .capture_jobs
            .iter_mut()
            .find(|job| job.window == window)
            && job.disposition != CaptureDisposition::Remove
        {
            job.disposition = CaptureDisposition::Resync;
        }
    }

    fn remove_capture(&mut self, window: u64) {
        self.feedback.lock().unwrap().remove(window);
        if self.encoders.remove(&window).is_some() {
            self.host.platform.stop_capture(window);
        }
        self.capture_refresh.remove(&window);
        if let Some(job) = self
            .capture_jobs
            .iter_mut()
            .find(|job| job.window == window)
        {
            job.disposition = CaptureDisposition::Remove;
        }
        if self.video_encoder.is_some() {
            self.retired_video.insert(window);
            self.reset_retired_video();
        }
    }

    fn reset_retired_video(&mut self) {
        if self.capture_jobs.is_empty()
            && let Some(video) = &self.video_encoder
        {
            for window in std::mem::take(&mut self.retired_video) {
                video.reset(window);
            }
        }
    }

    async fn update_clipboard_permission(
        &mut self,
        allowed: bool,
        tx: &mut Sender,
        initial: bool,
    ) -> Result<()> {
        let allowed = self.clipboard_cap && allowed;
        if initial || allowed != self.clipboard_enabled {
            self.clipboard_enabled = allowed;
            self.clipboard_cursor = None;
            self.last_clipboard = None;
            if allowed
                && let Ok(ClipboardChange::Updated { cursor, content }) =
                    self.host.platform.begin_clipboard_read(None).await
            {
                self.clipboard_cursor = cursor;
                self.last_clipboard = content;
            }
            tx.send(Body::ClipboardPermission(ClipboardPermission { allowed }))
                .await?;
        }
        Ok(())
    }

    async fn update_file_permission(
        &mut self,
        allowed: bool,
        tx: &mut Sender,
        initial: bool,
    ) -> Result<()> {
        let allowed = self.files_cap && allowed;
        if initial || allowed != self.files_enabled {
            self.files_enabled = allowed;
            tx.send(Body::FilePermission(FilePermission { allowed }))
                .await?;
        }
        Ok(())
    }

    async fn handle_file_chunk(
        &mut self,
        chunk: FileTransfer,
        policy: &PeerPolicy,
        tx: &mut Sender,
    ) -> Result<()> {
        let transfer_id = chunk.transfer_id;
        if !self.files_cap || !policy.files {
            self.file_staging.abort(transfer_id);
            return file_result(tx, transfer_id, false, "file_sharing_disabled", None).await;
        }
        let action = match FileTransferAction::try_from(chunk.action) {
            Ok(FileTransferAction::DropOnWindow) => FileAction::DropOnWindow,
            Ok(FileTransferAction::OpenWithApp) => FileAction::OpenWithApp,
            _ => {
                self.file_staging.abort(transfer_id);
                return file_result(tx, transfer_id, false, "invalid_file_action", None).await;
            }
        };
        let resolved_app = match action {
            FileAction::DropOnWindow => {
                let Some(window_id) = chunk.window.map(|w| w.value) else {
                    self.file_staging.abort(transfer_id);
                    return file_result(tx, transfer_id, false, "missing_target_window", None)
                        .await;
                };
                let Some(entry) = self
                    .windows
                    .get(&window_id)
                    .filter(|entry| self.visible(entry, policy))
                else {
                    self.file_staging.abort(transfer_id);
                    return file_result(tx, transfer_id, false, "target_window_unavailable", None)
                        .await;
                };
                entry.app.clone()
            }
            FileAction::OpenWithApp => {
                let Some(app) = chunk.app.clone() else {
                    self.file_staging.abort(transfer_id);
                    return file_result(tx, transfer_id, false, "missing_target_app", None).await;
                };
                let already_validated =
                    self.file_staging.in_progress_app(transfer_id) == Some(&app);
                if !policy.apps.allows(&app.value)
                    || (!already_validated
                        && !self
                            .host
                            .platform
                            .apps()?
                            .iter()
                            .any(|candidate| candidate.app.as_ref() == Some(&app)))
                {
                    self.file_staging.abort(transfer_id);
                    return file_result(tx, transfer_id, false, "application is not shared", None)
                        .await;
                }
                app
            }
        };

        let incoming = match self
            .file_staging
            .accept_chunk(&chunk, resolved_app.clone(), action)
        {
            Ok(Some(incoming)) => incoming,
            Ok(None) => return Ok(()),
            Err(error) => {
                return file_result(tx, transfer_id, false, &error.to_string(), None).await;
            }
        };

        let policy = self.policy()?;
        if !self.files_cap || !policy.files {
            self.file_staging.remove_completed(&incoming.path);
            return file_result(tx, transfer_id, false, "file_sharing_disabled", None).await;
        }
        if !policy.apps.allows(&incoming.app.value) {
            self.file_staging.remove_completed(&incoming.path);
            return file_result(tx, transfer_id, false, "application is not shared", None).await;
        }
        if !self.make_launch_room(tx).await? {
            self.file_staging.remove_completed(&incoming.path);
            return file_result(
                tx,
                transfer_id,
                false,
                "too many app instances in this session",
                None,
            )
            .await;
        }

        let launch = match self.host.platform.open_file(&incoming, &self.peer) {
            Ok(launch) => launch,
            Err(error) if error.is::<sra_platform_api::ScreenRecordingDenied>() => {
                self.file_staging.remove_completed(&incoming.path);
                return file_result(tx, transfer_id, false, "screen_recording_denied", None).await;
            }
            Err(error) => {
                self.file_staging.remove_completed(&incoming.path);
                let reason = error
                    .downcast_ref::<sra_platform_api::VirtualDisplayUnavailable>()
                    .map_or("platform could not open file", |error| error.reason());
                return file_result(tx, transfer_id, false, reason, None).await;
            }
        };
        let id = launch.instance;
        let managed = self.launched.entry(id).or_insert_with(|| Launched {
            quit_owned: false,
            app: incoming.app.clone(),
            new_instance: launch.new_instance,
            created_windows: BTreeSet::new(),
        });
        ensure!(
            managed.app == incoming.app,
            "platform reused an application instance ID"
        );
        managed.created_windows.extend(launch.created_windows);
        if launch.new_instance {
            tx.send(Body::AppStateChanged(AppStateChanged {
                app: Some(incoming.app),
                instance: Some(AppInstanceId { value: id }),
                running: true,
                can_quit: false,
            }))
            .await?;
        }
        self.sync_windows(&policy, tx).await?;
        file_result(tx, transfer_id, true, "", Some(AppInstanceId { value: id })).await
    }
}

fn stream_for(id: u64) -> Stream {
    Stream {
        window: Some(WindowId { value: id }),
        stream: Some(StreamId { value: id }),
    }
}

fn make_launch_room(launched: &mut BTreeMap<u64, Launched>, platform: &dyn HostPlatform) -> bool {
    if launched.len() >= MAX_OPENED_INSTANCES {
        launched.retain(|id, _| platform.is_running(*id));
    }
    launched.len() < MAX_OPENED_INSTANCES
}

async fn reject(tx: &mut Sender, reason: &str) -> Result<()> {
    tx.send(Body::RequestRejected(RequestRejected {
        reason: reason.into(),
    }))
    .await
}

async fn file_result(
    tx: &mut Sender,
    transfer_id: u64,
    ok: bool,
    error: &str,
    instance: Option<AppInstanceId>,
) -> Result<()> {
    tx.send(Body::FileTransferResult(FileTransferResult {
        transfer_id,
        ok,
        error: error.into(),
        instance,
    }))
    .await
}

#[cfg(test)]
mod tests {
    use std::future::{pending, ready};
    use std::net::{Ipv4Addr, SocketAddr};

    use sra_graphics::{Decoder, EncodedVideo, FrameStatus, Image};
    use sra_platform_api::{AppLauncher, MockPlatform, WindowManager};
    use tokio::sync::oneshot;

    use super::*;

    #[test]
    fn local_expiry_recovers_only_the_broken_reference_chain() {
        let mut f = VideoFeedback::default();
        let ms = Duration::from_millis;
        assert_eq!(delta_budget(4096, 100_000, ms(50), ms(2)), ms(30));
        assert_eq!(delta_budget(128_000, 100_000, ms(50), ms(10)), ms(54));
        assert_eq!(
            delta_budget(128_000, 100_000, ms(50), ms(70)),
            Duration::ZERO
        );
        f.expired(1, ms(50));
        assert!(f.refresh_needed.contains(&1));
        assert!(f.skip_dependent(1, false));
        assert!(!f.skip_dependent(2, false));
        assert!(!f.skip_dependent(1, true));
        assert!(!f.skip_dependent(1, false));
        assert!(f.refresh_needed.is_empty());
    }

    #[test]
    fn only_recently_active_streams_share_capacity() {
        let mut f = VideoFeedback::default();
        f.active.insert(1, Instant::now());
        f.active.insert(2, Instant::now());
        assert_eq!(f.bitrate(1, 90), 45);
        assert_eq!(f.bitrate(2, 90), 45);
        f.active.insert(2, Instant::now() - Duration::from_secs(2));
        assert_eq!(f.bitrate(1, 90), 90);
    }

    #[test]
    fn slow_window_does_not_lower_its_neighbors_budget() {
        let mut feedback = VideoFeedback::default();
        let now = Instant::now();
        for _ in 0..4 {
            assert!(feedback.control(11).observe(
                &sra_protocol::VideoQuality {
                    duration_ms: 500,
                    received: 30,
                    submitted: 3,
                    ..Default::default()
                },
                now
            ));
            feedback.control(11).sample(now, Duration::ZERO, false);
            feedback.control(12).sample(now, Duration::ZERO, false);
        }
        feedback.schedule(11, now);
        feedback.schedule(12, now);
        assert_eq!(feedback.control(11).fps(), 24);
        assert_eq!(feedback.control(12).fps(), 60);
        assert_eq!(feedback.bitrate(11, 100), 60);
        assert_eq!(feedback.bitrate(12, 100), 100);
        assert!(feedback.next_due[&11] > feedback.next_due[&12]);
        feedback.remove(11);
        assert_eq!(feedback.bitrate(11, 100), 100);
    }

    #[test]
    fn video_feedback_tracks_writes_even_without_a_waiting_capture() {
        let mut feedback = VideoFeedback::default();
        feedback.record(800, Duration::ZERO, Duration::from_millis(84));
        feedback.record(200, Duration::from_millis(4), Duration::from_millis(2));
        assert_eq!(feedback.stats.frames, 2);
        assert_eq!(feedback.stats.bytes, 1000);
        assert_eq!(feedback.stats.peak_queue_us, 4000);
        assert_eq!(feedback.stats.peak_write_us, 84000);
        assert_eq!(
            std::mem::take(&mut feedback.peak_wait),
            Duration::from_millis(84)
        );
        assert_eq!(feedback.peak_wait, Duration::ZERO);
    }

    #[test]
    fn interactive_window_bounds_the_backlog() {
        assert_eq!(interactive_send_window(0), 128 * 1024);
        assert_eq!(interactive_send_window(256 * 1024), 320 * 1024);
        assert_eq!(interactive_send_window(u64::MAX), 2 * 1024 * 1024);
    }

    #[test]
    fn idle_capture_slows_only_after_frame_notifications_and_quiet_rounds() {
        let mut cadence = CaptureCadence::default();
        for _ in 0..5 {
            assert_eq!(cadence.after_round(false), CAPTURE_INTERVAL);
        }
        cadence.notified = true;
        assert_eq!(cadence.after_round(false), CAPTURE_INTERVAL);
        assert_eq!(cadence.after_round(false), CAPTURE_INTERVAL);
        assert_eq!(cadence.after_round(false), IDLE_CAPTURE_INTERVAL);
        assert_eq!(cadence.after_round(true), CAPTURE_INTERVAL);
        assert_eq!(cadence.after_round(false), CAPTURE_INTERVAL);
    }

    fn host() -> Host {
        Host::new(
            Identity::generate(),
            Trust::default(),
            Arc::new(MockPlatform::default()),
        )
    }

    fn capture_runtime<'a>(
        host: &'a Host,
        frames: mpsc::Sender<PendingFrame>,
        windows: &[u64],
    ) -> Runtime<'a> {
        let identity = Identity::generate();
        host.trust
            .attempt(
                identity.public_key(),
                host.trust.epoch(),
                Direction::Inbound,
            )
            .unwrap()
            .0
            .finish()
            .unwrap();
        let peer = identity.id();
        host.set_policy(
            peer,
            PeerPolicy {
                apps: sra_security::AppAccessPolicy::Open,
                allow_existing_windows: true,
                ..Default::default()
            },
        );
        Runtime {
            host,
            peer,
            launched: BTreeMap::new(),
            windows: windows
                .iter()
                .map(|&value| {
                    (
                        value,
                        ManagedWindow {
                            app: AppId {
                                value: "test".into(),
                            },
                            window: sra_protocol::Window {
                                window: Some(WindowId { value }),
                                instance: Some(AppInstanceId { value }),
                                ..Default::default()
                            },
                        },
                    )
                })
                .collect(),
            encoders: windows
                .iter()
                .map(|window| (*window, Encoder::default()))
                .collect(),
            capture_cursor: None,
            capture_jobs: Vec::new(),
            pending_input: None,
            window_scan: None,
            scan_live: Arc::new(Mutex::new(true)),
            capture_live: Arc::new(std::sync::RwLock::new(true)),
            retired_video: BTreeSet::new(),
            capture_refresh: BTreeSet::new(),
            stale: BTreeMap::new(),
            paused: BTreeSet::new(),
            input: InputState::default(),
            pointer_buttons: BTreeMap::new(),
            key_windows: BTreeMap::new(),
            interrupted_buttons: 0,
            local_input_paused: false,
            active_input_windows: BTreeSet::new(),
            suppressed_keys: BTreeSet::new(),
            last_clipboard: None,
            clipboard_cursor: None,
            clipboard_enabled: false,
            files_enabled: false,
            file_staging: FileStaging::new(&SessionId { value: vec![1; 32] }),
            frames,
            feedback: Arc::default(),
            qoi: true,
            video_encoder: None,
            input_cap: false,
            clipboard_cap: false,
            window_context_cap: false,
            window_resize_cap: false,
            pending_context: None,
            last_window_context: None,
            window_context_refresh_budget: (Instant::now(), 0),
            audio_live: Arc::new(Mutex::new(true)),
            audio_cap: false,
            media: Default::default(),
            audio_enabled: false,
            files_cap: false,
            compression: Compression::None,
        }
    }

    impl Runtime<'_> {
        fn capture(&mut self) {
            for window in self.capture_order() {
                if !self.can_capture(window) {
                    continue;
                }
                let Ok(slot) = self.frames.clone().try_reserve_owned() else {
                    break;
                };
                let work = self.capture_work(window, slot);
                let captured = work.capture(
                    self.host.platform.as_ref(),
                    self.video_for_window(window).as_deref(),
                    self.compression,
                );
                self.finish_capture(captured, CaptureDisposition::Commit);
            }
        }
    }

    struct CaptureHarness {
        window: u64,
        _endpoint: quinn::Endpoint,
        client: quinn::Connection,
        channels: Channels,
        frames: mpsc::Receiver<PendingFrame>,
        task: tokio::task::JoinHandle<()>,
    }

    impl CaptureHarness {
        async fn resize(
            &mut self,
            window: u64,
            width: u32,
            height: u32,
            request_id: Option<u64>,
        ) -> Result<(u32, u32)> {
            self.channels
                .control
                .tx
                .send(Body::WindowResizeRequest(
                    sra_protocol::WindowResizeRequest {
                        window: Some(WindowId { value: window }),
                        width,
                        height,
                        request_id,
                    },
                ))
                .await?;
            tokio::time::timeout(Duration::from_secs(3), async {
                loop {
                    if let Body::WindowResize(update) = self.channels.control.rx.receive().await? {
                        assert_eq!(update.window, Some(WindowId { value: window }));
                        assert_eq!(update.request_id, request_id.filter(|id| *id != 0));
                        let bounds = update.bounds.context("missing resize bounds")?;
                        return Ok((bounds.width, bounds.height));
                    }
                }
            })
            .await?
        }

        async fn start(
            platform: Arc<MockPlatform>,
            video: Option<Arc<dyn VideoEncoder>>,
            initial: Image,
        ) -> Result<Self> {
            Self::start_with_scan(platform, video, initial, None).await
        }

        async fn start_with_scan(
            platform: Arc<MockPlatform>,
            video: Option<Arc<dyn VideoEncoder>>,
            initial: Image,
            scan: Option<WindowScan>,
        ) -> Result<Self> {
            let identity = Identity::generate();
            let local = SocketAddr::from((Ipv4Addr::LOCALHOST, 0));
            let listener = sra_transport::listen(local, &identity)?;
            let endpoint = sra_transport::client(local)?;
            let (client, server) = tokio::try_join!(
                sra_transport::connect(&endpoint, listener.local_addr()?, identity.id()),
                async { Ok(listener.accept().await.context("listener closed")?.await?) },
            )?;
            let (channels, mut server_channels) = tokio::try_join!(
                Channels::establish(&client, false),
                Channels::establish(&server, true),
            )?;
            platform.add_app("test", "Test");
            let window = platform
                .launch(&AppId {
                    value: "test".into(),
                })?
                .instance;
            platform.set_image(window, initial);
            let host = Host::new(identity, Trust::default(), platform);
            let (tx, frames) = mpsc::channel(1);
            let task = tokio::spawn(async move {
                let _listener = listener;
                let mut runtime = capture_runtime(&host, tx, &[window]);
                if let Some(entry) = host.platform.windows().unwrap().into_iter().next() {
                    runtime.windows.insert(window, entry);
                }
                runtime.window_scan = scan;
                runtime.video_encoder = video;
                runtime.input_cap = true;
                runtime.window_resize_cap = true;
                let _ = runtime
                    .run(
                        &server,
                        &mut server_channels.control,
                        &mut server_channels.input,
                        &mut server_channels.clipboard,
                        &mut server_channels.file,
                    )
                    .await;
            });
            Ok(Self {
                window,
                _endpoint: endpoint,
                client,
                channels,
                frames,
                task,
            })
        }

        async fn next_frame(&mut self) -> Result<sra_protocol::FrameUpdate> {
            let pending = tokio::time::timeout(Duration::from_secs(3), self.frames.recv())
                .await?
                .context("graphics sender closed")?;
            let Body::FrameUpdate(frame) = pending.body else {
                anyhow::bail!("expected graphics frame");
            };
            Ok(frame)
        }

        async fn stop(self) -> Result<()> {
            self.client.close(0u32.into(), b"test finished");
            tokio::time::timeout(Duration::from_secs(3), self.task).await??;
            Ok(())
        }
    }

    struct GatedVideoSetup(Mutex<Option<(oneshot::Sender<()>, oneshot::Receiver<()>)>>);

    #[test]
    fn handoff_allows_only_the_created_window_without_process_audio_or_quit() {
        let host = host();
        let (tx, _) = mpsc::channel(2);
        let mut runtime = capture_runtime(&host, tx, &[1, 2]);
        runtime.windows.get_mut(&2).unwrap().window.instance = Some(AppInstanceId { value: 1 });
        runtime.launched.insert(
            1,
            Launched {
                app: runtime.windows[&1].app.clone(),
                new_instance: false,
                quit_owned: false,
                created_windows: BTreeSet::from([2]),
            },
        );
        let mut policy = runtime.policy().unwrap();
        policy.allow_existing_windows = false;
        assert!(!runtime.visible(&runtime.windows[&1], &policy));
        assert!(runtime.visible(&runtime.windows[&2], &policy));
        assert!(!runtime.audio_visible(&runtime.windows[&2], &policy));
        assert!(!runtime.can_quit_instance(1, &policy));
        policy.allow_existing_windows = true;
        assert!(runtime.visible(&runtime.windows[&1], &policy));
        assert!(runtime.can_quit_instance(1, &policy));
    }

    #[test]
    fn popovers_keep_alpha_without_disabling_parent_video() {
        let host = host();
        let (tx, _) = mpsc::channel(2);
        let mut runtime = capture_runtime(&host, tx, &[1, 2]);
        runtime.video_encoder = Some(Arc::new(GatedVideoSetup(Mutex::new(None))));
        runtime.windows.get_mut(&2).unwrap().window.parent = Some(WindowId { value: 1 });
        assert!(runtime.video_for_window(1).is_some());
        assert!(runtime.video_for_window(2).is_none());
        runtime.windows.get_mut(&2).unwrap().window.parent = None;
        assert!(runtime.video_for_window(2).is_some());
    }

    impl VideoEncoder for GatedVideoSetup {
        fn encode(&self, _: u64, _: &Image, _: bool) -> Result<EncodedVideo> {
            anyhow::bail!("expected a lossless baseline")
        }

        fn reset(&self, _: u64) {
            if let Some((started, release)) = self.0.lock().unwrap().take() {
                let _ = started.send(());
                let _ = release.blocking_recv();
            }
        }
    }

    #[tokio::test]
    async fn resize_respects_local_priority_and_window_visibility() -> Result<()> {
        let platform = Arc::new(MockPlatform::default());
        let mut harness =
            CaptureHarness::start(platform.clone(), None, Image::new(1, 1, vec![0; 4])?).await?;
        let window = harness.window;
        platform.set_local_input(true);
        assert_eq!(harness.resize(window, 800, 600, Some(1)).await?, (64, 64));
        platform.set_local_input(false);
        assert_eq!(platform.windows()?[0].window.bounds.unwrap().width, 64);
        assert_eq!(harness.resize(window, 800, 600, Some(2)).await?, (800, 600));
        assert_eq!(
            harness.resize(window, u32::MAX, 600, Some(3)).await?,
            (800, 600)
        );
        harness
            .channels
            .control
            .tx
            .send(Body::WindowResizeRequest(
                sra_protocol::WindowResizeRequest {
                    window: Some(WindowId { value: window + 1 }),
                    width: 100,
                    height: 100,
                    request_id: Some(4),
                },
            ))
            .await?;
        assert_eq!(harness.resize(window, 640, 480, None).await?, (640, 480));
        let windows = platform.windows()?;
        assert_eq!(windows.len(), 1);
        let bounds = windows[0]
            .window
            .bounds
            .context("missing platform bounds")?;
        assert_eq!((bounds.width, bounds.height), (640, 480));
        harness.stop().await
    }

    #[tokio::test]
    async fn blocked_window_scan_does_not_stall_input_or_video() -> Result<()> {
        let platform = Arc::new(MockPlatform::default());
        let (release, waiting) = oneshot::channel();
        let source = platform.clone();
        let scan = tokio::spawn(async move {
            waiting.await?;
            source.windows()
        });
        let mut harness = CaptureHarness::start_with_scan(
            platform.clone(),
            None,
            Image::new(1, 1, vec![0; 4])?,
            Some(scan),
        )
        .await?;
        assert!(harness.next_frame().await?.full);
        let event = sra_protocol::InputEvent {
            window: Some(WindowId {
                value: harness.window,
            }),
            modifiers: 0,
            event: Some(input_event::Event::Key(sra_protocol::Key {
                usage: 4,
                pressed: true,
            })),
        };
        harness
            .channels
            .input
            .tx
            .send(Body::InputEvent(event.clone()))
            .await?;
        tokio::time::timeout(Duration::from_secs(3), async {
            while platform.inputs().is_empty() {
                tokio::time::sleep(Duration::from_millis(1)).await;
            }
        })
        .await?;
        assert_eq!(platform.inputs(), [event]);
        release.send(()).unwrap();
        harness.stop().await
    }

    #[tokio::test]
    async fn ready_window_finishes_while_first_encoder_is_blocked() -> Result<()> {
        let (release, gate) = oneshot::channel::<()>();
        let mut jobs = vec![
            CaptureJob {
                window: 1,
                disposition: CaptureDisposition::Commit,
                task: tokio::spawn(async move {
                    gate.await.ok()?;
                    None
                }),
            },
            CaptureJob {
                window: 2,
                disposition: CaptureDisposition::Commit,
                task: tokio::spawn(async { None }),
            },
        ];
        let (index, result) =
            tokio::time::timeout(Duration::from_secs(2), next_capture_done(&mut jobs)).await?;
        assert!(result?.is_none());
        assert_eq!(jobs.swap_remove(index).window, 2);
        release.send(()).unwrap();
        assert!(next_capture_done(&mut jobs).await.1?.is_none());
        Ok(())
    }

    #[tokio::test]
    async fn delayed_input_ack_allows_video_but_preserves_key_order() -> Result<()> {
        let platform = Arc::new(MockPlatform::default());
        let (release, waiting) = oneshot::channel();
        platform.defer_next_input_ack(Box::pin(async move {
            waiting.await?;
            Ok(())
        }));
        let mut harness =
            CaptureHarness::start(platform.clone(), None, Image::new(1, 1, vec![0; 4])?).await?;
        harness.next_frame().await?;
        for pressed in [true, false] {
            harness
                .channels
                .input
                .tx
                .send(Body::InputEvent(sra_protocol::InputEvent {
                    window: Some(WindowId {
                        value: harness.window,
                    }),
                    event: Some(input_event::Event::Key(sra_protocol::Key {
                        usage: 4,
                        pressed,
                    })),
                    ..Default::default()
                }))
                .await?;
        }
        let wait_count = |count| {
            let source = platform.clone();
            tokio::time::timeout(Duration::from_secs(3), async move {
                while source.inputs().len() < count {
                    tokio::time::sleep(Duration::from_millis(1)).await;
                }
            })
        };
        wait_count(1).await?;
        platform.set_image(harness.window, Image::new(1, 1, vec![255; 4])?);
        harness.next_frame().await?;
        assert_eq!(platform.inputs().len(), 1);
        release.send(()).unwrap();
        wait_count(2).await?;
        harness.stop().await
    }

    #[tokio::test]
    async fn input_is_injected_while_graphics_worker_is_blocked() -> Result<()> {
        let platform = Arc::new(MockPlatform::default());
        let (started, encoding) = oneshot::channel();
        let (release, gated) = oneshot::channel();
        let video = Arc::new(GatedVideoSetup(Mutex::new(Some((started, gated)))));
        let mut harness =
            CaptureHarness::start(platform.clone(), Some(video), Image::new(1, 1, vec![0; 4])?)
                .await?;
        tokio::time::timeout(Duration::from_secs(3), encoding).await??;
        let input = sra_protocol::InputEvent {
            window: Some(WindowId {
                value: harness.window,
            }),
            modifiers: 0,
            event: Some(input_event::Event::Key(sra_protocol::Key {
                usage: 4,
                pressed: true,
            })),
        };
        harness
            .channels
            .input
            .tx
            .send(Body::InputEvent(input.clone()))
            .await?;
        tokio::time::timeout(Duration::from_secs(3), async {
            while platform.inputs().is_empty() {
                tokio::time::sleep(Duration::from_millis(1)).await;
            }
        })
        .await?;
        assert_eq!(platform.inputs(), [input]);
        assert!(harness.frames.try_recv().is_err());
        release.send(()).unwrap();
        assert!(harness.next_frame().await?.full);
        harness.stop().await
    }

    #[tokio::test]
    async fn backpressure_skips_unencoded_images_and_keeps_deltas_contiguous() -> Result<()> {
        let image = |shade| {
            let mut rgba = vec![255; 128 * 64 * 4];
            for row in rgba.as_chunks_mut::<{ 128 * 4 }>().0 {
                row[..64 * 4].fill(shade);
            }
            Image::new(128, 64, rgba)
        };
        let platform = Arc::new(MockPlatform::default());
        let mut harness = CaptureHarness::start(platform.clone(), None, image(1)?).await?;
        let first_in_flight = harness.next_frame().await?;
        platform.set_image(harness.window, image(2)?);
        tokio::time::timeout(Duration::from_secs(3), async {
            while harness.frames.is_empty() {
                tokio::time::sleep(Duration::from_millis(1)).await;
            }
        })
        .await?;

        platform.set_image(harness.window, image(3)?);
        tokio::time::sleep(CAPTURE_INTERVAL * 3).await;
        let latest = image(4)?;
        platform.set_image(harness.window, latest.clone());
        let queued = harness.next_frame().await?;
        let fresh = harness.next_frame().await?;
        let mut decoder = Decoder::default();
        assert!(first_in_flight.full);
        assert_eq!(decoder.apply(&first_in_flight)?, FrameStatus::Applied);
        assert!(!queued.full);
        assert_eq!(decoder.apply(&queued)?, FrameStatus::Applied);
        assert_eq!(decoder.image(), Some(&image(2)?));
        assert!(!fresh.full);
        assert_eq!(fresh.tiles.len(), 1);
        assert_eq!(fresh.number, queued.number + 1);
        assert_eq!(decoder.apply(&fresh)?, FrameStatus::Applied);
        assert_eq!(decoder.image(), Some(&latest));
        assert!(harness.frames.try_recv().is_err());
        harness.stop().await
    }

    #[test]
    fn deactivation_only_interrupts_the_window_holding_input() {
        let platform = Arc::new(MockPlatform::default());
        let host = Host::new(Identity::generate(), Trust::default(), platform.clone());
        let (tx, _) = mpsc::channel(2);
        let mut runtime = capture_runtime(&host, tx, &[1, 2]);
        let key = |pressed| sra_protocol::InputEvent {
            window: Some(WindowId { value: 1 }),
            event: Some(input_event::Event::Key(sra_protocol::Key {
                usage: 4,
                pressed,
            })),
            ..Default::default()
        };
        runtime.record_input(&key(true));
        runtime.deactivate_input_window(2);
        assert!(platform.take_resets().is_empty());
        runtime.deactivate_input_window(1);
        assert_eq!(platform.take_resets()[0].keys, BTreeSet::from([4]));
        assert!(runtime.key_windows.is_empty());

        runtime.record_input(&key(true));
        runtime.record_input(&key(false));
        runtime.record_input(&sra_protocol::InputEvent {
            window: Some(WindowId { value: 2 }),
            event: Some(input_event::Event::Pointer(sra_protocol::Pointer {
                buttons: 1,
                ..Default::default()
            })),
            ..Default::default()
        });
        runtime.deactivate_input_window(1);
        assert!(platform.take_resets().is_empty());
        assert_eq!(runtime.input.buttons, 1);
        runtime.deactivate_input_window(2);
        assert_eq!(platform.take_resets()[0].buttons, 1);
        assert_eq!(runtime.input.buttons, 0);
    }

    #[test]
    fn interrupted_pointer_waits_for_release_before_accepting_another_press() {
        let platform = Arc::new(MockPlatform::default());
        let host = Host::new(Identity::generate(), Trust::default(), platform.clone());
        let (tx, _) = mpsc::channel(2);
        let mut runtime = capture_runtime(&host, tx, &[1]);
        let pointer = |buttons| sra_protocol::InputEvent {
            window: Some(WindowId { value: 1 }),
            event: Some(input_event::Event::Pointer(sra_protocol::Pointer {
                buttons,
                ..Default::default()
            })),
            ..Default::default()
        };
        runtime.record_input(&pointer(1));
        runtime.release_input();
        assert_eq!(platform.take_resets()[0].buttons, 1);
        assert!(runtime.ignore_interrupted_drag(&pointer(1)));
        assert!(runtime.ignore_interrupted_drag(&pointer(3)));
        assert!(runtime.ignore_interrupted_drag(&pointer(2)));
        assert!(runtime.ignore_interrupted_drag(&pointer(0)));
        assert!(!runtime.ignore_interrupted_drag(&pointer(1)));
    }

    #[test]
    fn drag_prioritizes_its_window_without_starving_video() {
        let host = host();
        let (tx, _) = mpsc::channel(2);
        let mut runtime = capture_runtime(&host, tx, &[1, 2, 3]);
        runtime.pointer_buttons.insert(3, 1);
        assert_eq!(runtime.capture_order(), [3, 1, 2]);
        runtime.pointer_buttons.clear();
        assert_eq!(runtime.capture_order(), [1, 2, 3]);
    }

    #[test]
    fn capture_rotates_when_first_windows_fill_the_queue() -> Result<()> {
        let platform = Arc::new(MockPlatform::default());
        let host = Host::new(Identity::generate(), Trust::default(), platform.clone());
        let (tx, mut rx) = mpsc::channel(2);
        let mut runtime = capture_runtime(&host, tx, &[1, 2, 3]);
        for (shade, expected) in [(1, vec![1, 2]), (2, vec![3, 1])] {
            for id in 1..=3 {
                platform.set_image(id, sra_graphics::Image::new(1, 1, vec![shade; 4])?);
            }
            runtime.capture();
            let mut sent = Vec::new();
            while let Ok(PendingFrame {
                body: Body::FrameUpdate(frame),
                ..
            }) = rx.try_recv()
            {
                sent.push(frame.window.unwrap().value);
            }
            assert_eq!(sent, expected);
        }
        Ok(())
    }

    #[test]
    fn oversized_capture_does_not_interrupt_other_windows() -> Result<()> {
        let platform = Arc::new(MockPlatform::default());
        let host = Host::new(Identity::generate(), Trust::default(), platform.clone());
        let (tx, mut rx) = mpsc::channel(2);
        let mut runtime = capture_runtime(&host, tx, &[1, 2]);
        platform.set_image(
            1,
            sra_graphics::Image {
                width: 5120,
                height: 2880,
                rgba: Vec::new(),
            },
        );
        platform.set_image(2, sra_graphics::Image::new(1, 1, vec![2; 4])?);
        runtime.capture();
        let Body::StreamResync(notice) = rx.try_recv()?.body else {
            panic!("expected stale notice");
        };
        assert_eq!(notice.window.unwrap().value, 1);
        let Body::FrameUpdate(frame) = rx.try_recv()?.body else {
            panic!("expected frame");
        };
        assert_eq!(frame.window.unwrap().value, 2);
        assert!(rx.try_recv().is_err());
        let pointer = sra_protocol::InputEvent {
            window: Some(WindowId { value: 1 }),
            modifiers: 0,
            event: Some(input_event::Event::Pointer(Default::default())),
        };
        assert!(runtime.pointer_blocked(&pointer));
        runtime.capture();
        assert!(rx.try_recv().is_err());
        platform.set_image(1, sra_graphics::Image::new(1, 1, vec![1; 4])?);
        runtime.capture();
        let recovery = rx.try_recv()?;
        assert!(matches!(recovery.body, Body::FrameUpdate(frame) if frame.full));
        assert!(runtime.pointer_blocked(&pointer));
        recovery.refreshed.unwrap().store(true, Ordering::Release);
        assert!(!runtime.pointer_blocked(&pointer));
        Ok(())
    }

    #[test]
    fn stale_capture_releases_only_its_windows_pointer_buttons() -> Result<()> {
        let platform = Arc::new(MockPlatform::default());
        let host = Host::new(Identity::generate(), Trust::default(), platform.clone());
        let (tx, mut rx) = mpsc::channel(2);
        let mut runtime = capture_runtime(&host, tx, &[1, 2, 3]);
        for window in [2, 3] {
            platform.set_image(window, sra_graphics::Image::new(1, 1, vec![1; 4])?);
        }
        let target = |value| Some(WindowId { value });
        runtime.record_input(&sra_protocol::InputEvent {
            window: target(2),
            modifiers: sra_input::CTRL,
            event: Some(input_event::Event::Key(sra_protocol::Key {
                usage: 4,
                pressed: true,
            })),
        });
        let pointer = |window, buttons| sra_protocol::InputEvent {
            window: target(window),
            modifiers: sra_input::CTRL,
            event: Some(input_event::Event::Pointer(sra_protocol::Pointer {
                buttons,
                ..Default::default()
            })),
        };
        runtime.record_input(&pointer(2, 1));
        runtime.record_input(&pointer(3, 3));

        runtime.capture(); // Window 1 has no image and holds no buttons.
        assert!(platform.take_resets().is_empty());
        assert_eq!(runtime.input.buttons, 3);
        while rx.try_recv().is_ok() {}

        platform.set_image(
            3,
            sra_graphics::Image {
                width: 0,
                height: 0,
                rgba: Vec::new(),
            },
        );
        runtime.capture(); // Window 3 now fails, but only owns the second button.
        assert_eq!(
            platform.take_resets(),
            [InputState {
                buttons: 2,
                ..InputState::default()
            }]
        );
        assert_eq!(
            runtime.input,
            InputState {
                buttons: 1,
                keys: BTreeSet::from([4]),
                modifiers: sra_input::CTRL,
            }
        );
        assert!(!runtime.pointer_blocked(&pointer(2, 1)));
        runtime.release_input();
        assert_eq!(
            platform.take_resets(),
            [InputState {
                buttons: 1,
                keys: BTreeSet::from([4]),
                modifiers: sra_input::CTRL,
            }]
        );
        Ok(())
    }

    #[test]
    fn stale_pointer_event_releases_held_buttons_without_moving_or_pressing() -> Result<()> {
        let platform = Arc::new(MockPlatform::default());
        let host = Host::new(Identity::generate(), Trust::default(), platform.clone());
        let (tx, _rx) = mpsc::channel(2);
        let mut runtime = capture_runtime(&host, tx, &[1, 2]);
        platform.set_image(1, sra_graphics::Image::new(1, 1, vec![1; 4])?);
        runtime.capture();
        let pointer = |value, buttons| sra_protocol::InputEvent {
            window: Some(WindowId { value }),
            modifiers: sra_input::CTRL,
            event: Some(input_event::Event::Pointer(sra_protocol::Pointer {
                x: 100.0,
                y: 100.0,
                buttons,
                click_count: None,
            })),
        };
        runtime.record_input(&pointer(1, 3));
        assert!(runtime.handle_blocked_pointer(&pointer(2, 3)));
        assert!(platform.take_resets().is_empty());
        // One button is released, one stays held, and a third attempts a new press.
        assert!(runtime.handle_blocked_pointer(&pointer(2, 6)));
        assert!(runtime.handle_blocked_pointer(&pointer(2, 0)));
        assert_eq!(runtime.input.buttons, 0);
        assert!(runtime.pointer_buttons.is_empty());
        assert_eq!(runtime.input.modifiers, sra_input::CTRL);
        assert_eq!(
            platform.take_resets(),
            [1, 2].map(|buttons| InputState {
                buttons,
                ..InputState::default()
            })
        );
        assert!(!runtime.handle_blocked_pointer(&pointer(1, 0)));
        Ok(())
    }

    fn suspended(id: u8, saved: Instant) -> Suspended {
        Suspended {
            id: SessionId {
                value: vec![id; 32],
            },
            saved,
            launched: BTreeMap::from([(
                7,
                Launched {
                    app: AppId {
                        value: "editor".into(),
                    },
                    quit_owned: false,
                    new_instance: true,
                    created_windows: BTreeSet::new(),
                },
            )]),
            paused: BTreeSet::from([3]),
        }
    }

    fn resume(id: u8) -> Body {
        Body::SessionResume(sra_protocol::SessionResume {
            session: Some(SessionId {
                value: vec![id; 32],
            }),
        })
    }

    #[test]
    fn unfinished_resume_does_not_consume_saved_session() -> Result<()> {
        let host = host();
        let peer = [1; 32];
        let saved = suspended(2, Instant::now());
        host.suspend(peer, saved.clone());
        assert_eq!(host.open(peer, resume(2))?.id, saved.id);
        // A failed setup after open has not committed the resume.
        assert_eq!(host.open(peer, resume(2))?.id, saved.id);
        host.consume_resume(peer, &saved.id);
        let fresh = host.open(peer, resume(2))?;
        assert_ne!(fresh.id, saved.id);
        assert!(fresh.launched.is_empty() && fresh.paused.is_empty());
        Ok(())
    }

    #[test]
    fn saved_session_outlives_reconnect_grace_with_its_windows() -> Result<()> {
        let host = host();
        let peer = [1; 32];
        let old = Instant::now() - crate::RECONNECT_GRACE * 100;
        host.suspend(peer, suspended(2, old));
        let restored = host.open(peer, resume(2))?;
        assert_eq!(restored.id.value, vec![2; 32]);
        assert!(restored.launched.contains_key(&7));
        assert_eq!(restored.paused, BTreeSet::from([3]));
        Ok(())
    }

    #[test]
    fn resume_is_scoped_to_the_peer_and_falls_back_to_a_new_session() -> Result<()> {
        let host = host();
        host.suspend([1; 32], suspended(2, Instant::now()));
        for (peer, request) in [([9; 32], resume(2)), ([1; 32], resume(4))] {
            let opened = host.open(peer, request)?;
            assert_ne!(opened.id.value, vec![2; 32]);
            assert!(opened.launched.is_empty());
        }
        assert_eq!(host.open([1; 32], resume(2))?.id.value, vec![2; 32]);
        host.forget_session(&[1; 32]);
        assert_ne!(host.open([1; 32], resume(2))?.id.value, vec![2; 32]);
        Ok(())
    }

    #[test]
    fn saved_sessions_are_bounded_by_evicting_the_oldest() -> Result<()> {
        let host = host();
        let start = Instant::now();
        for peer in 0..=MAX_SUSPENDED_SESSIONS as u8 {
            host.suspend(
                [peer; 32],
                suspended(peer, start + Duration::from_secs(peer.into())),
            );
        }
        assert_eq!(host.suspended.lock().unwrap().len(), MAX_SUSPENDED_SESSIONS);
        assert_ne!(host.open([0; 32], resume(0))?.id.value, vec![0; 32]);
        assert_eq!(host.open([1; 32], resume(1))?.id.value, vec![1; 32]);
        Ok(())
    }

    #[test]
    fn closed_app_releases_launch_capacity() -> Result<()> {
        let platform = MockPlatform::default();
        platform.add_app("editor", "Editor");
        let app = AppId {
            value: "editor".into(),
        };
        let mut launched = BTreeMap::new();
        for _ in 0..MAX_OPENED_INSTANCES {
            let result = platform.launch(&app)?;
            launched.insert(
                result.instance,
                Launched {
                    app: app.clone(),
                    quit_owned: false,
                    new_instance: true,
                    created_windows: BTreeSet::new(),
                },
            );
        }
        assert!(!make_launch_room(&mut launched, &platform));
        let first = *launched.first_key_value().unwrap().0;
        platform.terminate(first)?;
        assert!(make_launch_room(&mut launched, &platform));
        assert!(!launched.contains_key(&first));
        Ok(())
    }

    #[tokio::test]
    async fn pending_authentication_does_not_reserve_active_slot() -> Result<()> {
        let host = host();
        let unpaired = host.admit_handshake(PAIRING_TIMEOUT, pending::<Result<DeviceId>>());
        tokio::pin!(unpaired);
        let peer = [1; 32];
        let (authenticated, handshake) = tokio::select! {
            biased;
            _ = &mut unpaired => panic!("unapproved client was admitted"),
            result = host.admit_handshake(PAIRING_TIMEOUT, ready(Ok(peer))) => result?,
        };
        assert_eq!(authenticated, peer);
        drop(handshake);
        let active = host.admit_session()?;
        assert!(host.admit_session().is_err());
        assert!(
            host.admit_handshake(PAIRING_TIMEOUT, ready(Ok([2; 32])))
                .await
                .is_ok()
        );
        drop(active);
        assert!(host.admit_session().is_ok());
        Ok(())
    }

    #[tokio::test]
    async fn pending_authentication_times_out_without_consuming_the_slot() {
        let host = host();
        let error = host
            .admit_handshake(Duration::ZERO, pending::<Result<DeviceId>>())
            .await
            .unwrap_err();
        assert_eq!(error.to_string(), "client authentication timed out");
        assert_eq!(host.active.available_permits(), 1);
        assert_eq!(host.pending.available_permits(), MAX_PENDING_HANDSHAKES);
    }

    #[tokio::test]
    async fn handshake_overflow_is_rejected_before_authentication() -> Result<()> {
        let host = host();
        let queued = host
            .pending
            .try_acquire_many(MAX_PENDING_HANDSHAKES as u32)?;
        let denied = host
            .admit_handshake::<DeviceId>(PAIRING_TIMEOUT, async {
                panic!("overflow entered authentication");
            })
            .await
            .unwrap_err();
        assert_eq!(denied.to_string(), "too many pending handshakes");
        assert_eq!(host.active.available_permits(), 1);
        drop(queued);
        assert!(
            host.admit_handshake(PAIRING_TIMEOUT, ready(Ok([2; 32])))
                .await
                .is_ok()
        );
        Ok(())
    }
}
