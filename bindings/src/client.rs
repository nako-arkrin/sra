use std::collections::BTreeMap;
use std::fs::File;
use std::io::Read;
use std::net::SocketAddrV4;
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use anyhow::{Context, Result, ensure};
use serde::Deserialize;
use serde_json::{Value, json};
use sra_graphics::{Decoder, FrameStatus, VideoDecoder};
use sra_protocol::{
    AppId, AppLaunch, AppList, AudioSubscription, Body, Capability, ClipboardSync, FileTransfer,
    FileTransferAction, FileTransferResult, FrameUpdate, InputEvent, SessionId, Stream, StreamId,
    WindowId, WindowRef,
};
use sra_relay::Relay;
use sra_security::{DeviceId, Direction, Identity};
use sra_session::{
    Client, MAX_FILE_CHUNK, MAX_FILE_SIZE, NotPaired, PairingCode, RECONNECT_GRACE, Trust,
    sanitize_filename,
};
use tokio::sync::{mpsc, watch};
use tokio::time::Instant;

use crate::{Callbacks, network};

struct FileUpload {
    transfer_id: u64,
    path: String,
    name: Option<String>,
    app: Option<String>,
    window: Option<u64>,
    drop_x: Option<f64>,
    drop_y: Option<f64>,
    action: String,
}

#[derive(Deserialize)]
#[serde(tag = "command", rename_all = "snake_case")]
pub(crate) enum Command {
    ListApps,
    VideoQuality {
        report: sra_protocol::VideoQuality,
    },
    Launch {
        app: String,
    },
    Quit {
        instance: u64,
    },
    Minimize {
        window: u64,
    },
    Restore {
        window: u64,
    },
    Resync {
        window: u64,
    },
    Focus {
        window: u64,
    },
    ResizeWindow {
        window: u64,
        width: u32,
        height: u32,
        request_id: Option<u64>,
    },
    ClientDisplay {
        width: u32,
        height: u32,
        scale: u32,
    },
    WindowContext {
        window: u64,
        request_id: Option<String>,
    },
    Input {
        event: InputEvent,
    },
    Clipboard {
        text: String,
    },
    Audio {
        enabled: bool,
    },
    SendFile {
        transfer_id: u64,
        path: String,
        #[serde(default)]
        name: Option<String>,
        #[serde(default)]
        app: Option<String>,
        #[serde(default)]
        window: Option<u64>,
        #[serde(default)]
        drop_x: Option<f64>,
        #[serde(default)]
        drop_y: Option<f64>,
        action: String,
    },
    Disconnect,
}

// Keep ordered input and its focus barriers independent of feedback/files.
// Only adjacent absolute moves are replaceable, never a button edge or key.
#[derive(Default)]
struct InputQueue {
    queue: Mutex<std::collections::VecDeque<Command>>,
    ready: tokio::sync::Notify,
}

impl InputQueue {
    fn push(&self, command: Command) -> bool {
        let mut queue = self.queue.lock().unwrap();
        if let (Some(Command::Input { event: last }), Command::Input { event: next }) =
            (queue.back_mut(), &command)
            && last.window == next.window
            && last.modifiers == next.modifiers
            && let (
                Some(sra_protocol::input_event::Event::Pointer(a)),
                Some(sra_protocol::input_event::Event::Pointer(b)),
            ) = (&last.event, &next.event)
            && a.click_count.is_none()
            && b.click_count.is_none()
            && a.buttons == b.buttons
        {
            *last = next.clone();
            return true;
        }
        if queue.len() >= 128 {
            return false;
        }
        queue.push_back(command);
        self.ready.notify_one();
        true
    }

    async fn receive(&self, control: &mut mpsc::Receiver<Command>) -> Option<Command> {
        loop {
            tokio::select! {
                value = control.recv() => return value,
                _ = self.ready.notified() => {
                    let mut queue = self.queue.lock().unwrap();
                    if let Some(value) = queue.pop_front() {
                        if !queue.is_empty() { self.ready.notify_one(); }
                        return Some(value);
                    }
                }
            }
        }
    }
}

pub(crate) struct Commands {
    input: Arc<InputQueue>,
    tx: mpsc::Sender<Command>,
    disconnect: watch::Sender<bool>,
    connected: Arc<Mutex<bool>>,
    tailscale: watch::Sender<Option<SocketAddrV4>>,
    host: DeviceId,
}

pub(crate) struct CommandReceiver {
    input: Arc<InputQueue>,
    rx: mpsc::Receiver<Command>,
    disconnect: watch::Receiver<bool>,
    connected: Arc<Mutex<bool>>,
    tailscale: watch::Receiver<Option<SocketAddrV4>>,
}

impl Commands {
    pub fn new(host: DeviceId, tailscale: Option<SocketAddrV4>) -> (Self, CommandReceiver) {
        let (tx, rx) = mpsc::channel(64);
        let input = Arc::new(InputQueue::default());
        let (disconnect, stop) = watch::channel(false);
        let (tailscale, endpoints) = watch::channel(tailscale);
        let connected = Arc::new(Mutex::new(false));
        (
            Self {
                input: input.clone(),
                tx,
                disconnect,
                connected: connected.clone(),
                tailscale,
                host,
            },
            CommandReceiver {
                input,
                rx,
                disconnect: stop,
                connected,
                tailscale: endpoints,
            },
        )
    }

    pub fn is_closed(&self) -> bool {
        self.tx.is_closed()
    }

    pub fn update_tailscale(&self, host: DeviceId, endpoint: Option<SocketAddrV4>) {
        if self.host == host {
            self.tailscale.send_if_modified(|current| {
                let changed = *current != endpoint;
                *current = endpoint;
                changed
            });
        }
    }

    pub fn submit(&self, command: Command) -> bool {
        if matches!(command, Command::Disconnect) {
            self.disconnect.send(true).is_ok()
        } else {
            let connected = self.connected.lock().unwrap();
            *connected
                && !*self.disconnect.borrow()
                && match command {
                    Command::Input { .. }
                    | Command::Focus { .. }
                    | Command::WindowContext { .. } => self.input.push(command),
                    _ => self.tx.try_send(command).is_ok(),
                }
        }
    }
}

impl CommandReceiver {
    fn set_connected(&mut self, ready: bool) {
        let mut connected = self.connected.lock().unwrap();
        *connected = ready;
        if !ready {
            self.input.queue.lock().unwrap().clear();
            while self.rx.try_recv().is_ok() {}
        }
    }
}

pub(crate) struct Node {
    #[cfg(unix)]
    pub drive_activity: sra_session::drive::Activity,
    pub identity: Identity,
    pub trust: Trust,
    pub allow_pairing: bool,
    pub callbacks: Callbacks,
    pub video_decoder: Option<Arc<dyn VideoDecoder>>,
    pub addresses: network::Addresses,
    pub relay: Option<Relay>,
    pub host: DeviceId,
    /// A session from an earlier connection to this Host, resumed with trust only.
    pub resume: Option<SessionId>,
}

async fn reconnect_route(
    addresses: &network::Addresses,
    relay: Option<Relay>,
    identity: &Identity,
    host: DeviceId,
    can_punch: bool,
    updates: &mut watch::Receiver<Option<SocketAddrV4>>,
) -> Result<(quinn::Connection, network::Path)> {
    let original = network::connect(addresses, relay, identity, host, can_punch);
    tokio::pin!(original);
    let mut original_error = None;
    let mut additional = None;
    let mut watch_updates = true;
    loop {
        tokio::select! {
            result = &mut original, if original_error.is_none() => match result {
                Ok(path) => return Ok(path),
                Err(error) if additional.is_none() => return Err(error),
                Err(error) => original_error = Some(error),
            },
            changed = updates.changed(), if watch_updates => {
                if changed.is_err() {
                    watch_updates = false;
                    continue;
                }
                if let Some(endpoint) = *updates.borrow_and_update()
                    && Some(endpoint) != addresses.tailscale
                    && Some(endpoint) != addresses.discovered_tailscale
                {
                    additional = Some(Box::pin(async move {
                        let candidate = network::Addresses {
                            discovered_tailscale: Some(endpoint),
                            ..Default::default()
                        };
                        network::connect(&candidate, None, identity, host, false).await
                    }));
                }
            },
            result = async { additional.as_mut().unwrap().await }, if additional.is_some() => {
                if let Ok(path) = result {
                    return Ok(path);
                }
                if let Some(error) = original_error {
                    return Err(error);
                }
                additional = None;
            },
        }
    }
}

impl Node {
    fn capabilities(&self) -> Vec<Capability> {
        let mut caps = vec![
            Capability::Qoi,
            Capability::Lz4,
            Capability::Zstd,
            Capability::Input,
            Capability::Clipboard,
            Capability::WindowContext,
            Capability::WindowResizeSync,
            Capability::Audio,
            Capability::Files,
        ];
        #[cfg(unix)]
        caps.push(Capability::SharedDrive);
        if self.video_decoder.is_some() {
            caps.push(Capability::HardwareVideo);
            caps.push(Capability::VideoDatagram);
        }
        caps
    }

    async fn connect(
        &self,
        resume: Option<SessionId>,
        addresses: &network::Addresses,
        updates: Option<&mut watch::Receiver<Option<SocketAddrV4>>>,
    ) -> Result<(Client, network::Path)> {
        let callbacks = self.callbacks;
        let show_code: Option<PairingCode> =
            self.allow_pairing.then(|| {
                Arc::new(move |peer: DeviceId, code: u32| {
                    callbacks.event("pairing", json!({
                    "peer": hex::encode(peer), "code": format!("{code:06}"), "role": "client",
                }));
                }) as PairingCode
            });
        Client::connect_via(
            self.host,
            &self.identity,
            &self.trust,
            show_code,
            resume,
            &self.capabilities(),
            async {
                let can_punch = self.trust.knows_for(&self.host, Direction::Outbound);
                if let Some(updates) = updates {
                    reconnect_route(
                        addresses,
                        self.relay,
                        &self.identity,
                        self.host,
                        can_punch,
                        updates,
                    )
                    .await
                } else {
                    network::connect(addresses, self.relay, &self.identity, self.host, can_punch)
                        .await
                }
            },
        )
        .await
    }
    pub async fn run(&self, mut commands: CommandReceiver) -> Result<()> {
        #[cfg(unix)]
        let mut drive = crate::webdav::Drive::default();
        let mut addresses = self.addresses.clone();
        let mut requested = self.resume.clone().filter(|_| !self.allow_pairing);
        let start = Instant::now();
        let mut elapsed = None;
        let mut attempts = 0;
        let (mut client, mut path) = tokio::select! {
            result = self.connect(requested.clone(), &self.addresses, None) => result?,
            _ = commands.disconnect.changed() => {
                self.callbacks.event("disconnected", Value::Null);
                return Ok(());
            }
        };
        loop {
            if path.kind == "tailscale"
                && let Some(std::net::SocketAddr::V4(endpoint)) = path.peer_endpoint
            {
                addresses.tailscale = Some(endpoint);
            }
            commands.set_connected(true);
            self.callbacks.event(
                "connected",
                json!({ "capabilities": client.negotiated, "path": path.kind,
                    "peer": hex::encode(self.host), "endpoint": path.peer_endpoint,
                    "session": hex::encode(&client.session.value),
                    "resumed": requested.as_ref() == Some(&client.session),
                    "reconnect_attempts": attempts,
                    "elapsed_ms": elapsed.unwrap_or_else(|| start.elapsed().as_millis()), }),
            );
            // Interrupt even an in-flight write when the user disconnects.
            let mut stop = commands.disconnect.clone();
            #[cfg(unix)]
            let drive_link = drive.follow(
                client.drive_connection(),
                self.callbacks,
                self.drive_activity.clone(),
            );
            #[cfg(not(unix))]
            let drive_link = std::future::pending::<()>();
            let reason = tokio::select! {
                biased;
                _ = stop.changed() => None,
                _ = drive_link => unreachable!(),
                result = self.interact(&mut client, &mut commands) => result.as_ref().err().map(crate::connection_failure_reason),
                _ = path.closed() => Some("relay"),
            };
            #[cfg(unix)]
            drive.pause();
            commands.set_connected(false);
            if reason.is_none() {
                client.channels.control.tx.finish_control().await;
            }
            client.close();
            path.drain_close().await;
            let Some(reason) = reason else {
                break;
            };
            let session = client.session.clone();
            requested = Some(session.clone());
            self.callbacks.event(
                "reconnecting",
                json!({ "seconds": RECONNECT_GRACE.as_secs(), "reason": reason }),
            );
            let started = Instant::now();
            let deadline = started + RECONNECT_GRACE;
            attempts = 0;
            let recover = async {
                loop {
                    tokio::time::sleep(Duration::from_millis(250)).await;
                    attempts += 1;
                    self.callbacks
                        .event("reconnect_attempt", json!({ "count": attempts }));
                    let wait = Duration::from_secs(12)
                        .min(deadline.saturating_duration_since(Instant::now()));
                    addresses.discovered_tailscale = *commands.tailscale.borrow_and_update();
                    let result = tokio::time::timeout(
                        wait,
                        self.connect(
                            Some(session.clone()),
                            &addresses,
                            Some(&mut commands.tailscale),
                        ),
                    )
                    .await;
                    match result {
                        Ok(Ok(client)) => return Ok(client),
                        Ok(Err(error))
                            if error.is::<NotPaired>()
                                || crate::connection_failure_reason(&error)
                                    == "protocol_mismatch" =>
                        {
                            return Err(error);
                        }
                        _ => {}
                    }
                }
            };
            let result = tokio::select! {
                result = tokio::time::timeout_at(deadline, recover) => {
                    match result {
                        Ok(result) => result.map(Some),
                        Err(_) => Ok(None),
                    }
                },
                _ = commands.disconnect.changed() => Ok(None),
            };
            let duration = started.elapsed().as_millis();
            match result {
                Ok(Some(connection)) => {
                    (client, path) = connection;
                    elapsed = Some(duration);
                }
                result => {
                    let reason = if let Err(error) = &result {
                        crate::connection_failure_reason(error)
                    } else if Instant::now() >= deadline {
                        "timeout"
                    } else {
                        "stopped"
                    };
                    self.callbacks.event(
                        "disconnected",
                        json!({
                            "reason": reason, "count": attempts, "elapsed_ms": duration,
                        }),
                    );
                    return result.map(|_| ());
                }
            }
        }
        self.callbacks.event("disconnected", Value::Null);
        Ok(())
    }

    async fn interact(&self, client: &mut Client, commands: &mut CommandReceiver) -> Result<()> {
        let window_context = client
            .negotiated
            .capabilities
            .contains(&(sra_protocol::Capability::WindowContext as i32));
        let window_resize = client
            .negotiated
            .capabilities
            .contains(&(Capability::WindowResizeSync as i32));
        let mut windows = WindowDecoders::new(self.video_decoder.as_deref());
        let mut pending = EarlyFrames::default();
        let mut early_fences = BTreeMap::new();
        let mut clipboard_allowed = false;
        let audio = client.audio_receiver();
        let dg = client
            .negotiated
            .capabilities
            .contains(&(Capability::VideoDatagram as i32));
        let mut video_rx = sra_session::video_datagram::Receiver::default();
        let mut video_report = Instant::now();
        let audio_cap = self.callbacks.audio.is_some()
            && client
                .negotiated
                .capabilities
                .contains(&(Capability::Audio as i32));
        let playout = Arc::new(crate::playout::Playout::default());
        let mut workers = tokio::task::JoinSet::new();
        let subscription = crate::playout::Subscription(playout.clone());
        if audio_cap {
            let audio = playout.clone();
            let callbacks = self.callbacks;
            workers.spawn(async move { audio.run(callbacks).await });
        }
        let (video_tx, mut video_packets) = mpsc::channel(1024);
        if audio_cap || dg {
            let queue = playout.clone();
            workers.spawn(async move {
                while let Ok(packet) = audio.receive_media().await {
                    let data = packet.as_ref();
                    if dg && sra_session::video_datagram::Receiver::is_video(data) {
                        let _ = video_tx.try_send(packet);
                    } else if audio_cap && let Some(block) = sra_protocol::decode_audio(data) {
                        queue.push(block);
                    }
                }
            });
        }
        let mut audio_enabled = false;
        let mut window_instances = BTreeMap::new();
        let mut files_allowed = false;
        let rtt = client.rtt_sampler();
        let rtt_us = || rtt().as_micros().min(u32::MAX as u128) as u32;
        let sra_transport::Channels {
            control,
            input,
            graphics,
            clipboard,
            file,
        } = &mut client.channels;
        let (upload_tx, mut upload_rx) = mpsc::channel::<FileUpload>(64);

        let upload_loop = async {
            while let Some(upload) = upload_rx.recv().await {
                let transfer_id = upload.transfer_id;
                if let Err(error) = self.send_file(&mut file.tx, upload).await {
                    self.file_error(transfer_id, &error.to_string());
                }
            }
        };

        let clipboard_out = sra_session::ClipboardOutbox::default();
        let main_loop = async {
            loop {
                if commands.disconnect.has_changed().unwrap_or(true) {
                    return Ok(());
                }
                if dg && let Some(frame) = video_rx.pop_ready() {
                    if let Some(decoder) = windows.windows.get_mut(&frame.window.unwrap().value) {
                        self.frame(frame, decoder, &mut control.tx, rtt_us(), &mut video_rx)
                            .await?;
                    }
                    continue;
                }
                if dg && video_report.elapsed() >= Duration::from_secs(5) {
                    if video_rx.delivered + video_rx.resyncs > 0 {
                        self.callbacks.event("video_recovery",json!({"frames":video_rx.delivered,"recovered":video_rx.recovered,"resyncs":video_rx.resyncs,
                            "delayed":std::mem::take(&mut video_rx.delayed),
                            "partial_timeouts":std::mem::take(&mut video_rx.partial_timeouts),
                            "retries":std::mem::take(&mut video_rx.retries)}));
                        video_rx.delivered = 0;
                        video_rx.recovered = 0;
                        video_rx.resyncs = 0;
                    }
                    video_report = Instant::now();
                }
                let deadline = video_rx.deadline();
                tokio::select! {
                    _ = async {tokio::time::sleep_until(deadline.unwrap().into()).await}, if deadline.is_some()=>{
                        // A timer and the last shard can already be ready together.
                        // Check the bounded snapshot before declaring a gap.
                        for _ in 0..video_packets.len() {
                            let Ok(packet) = video_packets.try_recv() else { break };
                            video_rx.push(packet.as_ref());
                        }
                        if let Some(frame) = video_rx.pop_ready() {
                            if let Some(decoder) = windows.windows.get_mut(&frame.window.unwrap().value) {
                                self.frame(frame, decoder, &mut control.tx, rtt_us(), &mut video_rx).await?;
                            }
                            continue;
                        }
                        if let Some(id)=video_rx.expire(std::time::Instant::now()){
                            control.tx.send(Body::StreamResync(Stream{window:Some(WindowId{value:id}),stream:Some(StreamId{value:id})})).await?;
                        }
                    }
                    _ = commands.disconnect.changed() => return Ok(()),
                    event = control.rx.receive() => {
                        let event = event?;
                        self.callbacks.event("protocol", serde_json::to_value(&event)?);
                        match event {
                            Body::WindowCreate(window) => {
                                if let Some(id) = window.window {
                                    ensure!(windows.windows.contains_key(&id.value) || windows.windows.len() < 8, "too many incoming windows");
                                    let decoder = windows.windows.entry(id.value).or_default();
                                    video_rx.open(id.value);
                                    if let Some(instance) = window.instance {
                                        window_instances.insert(id.value, instance.value);
                                        if audio_enabled {
                                            playout.subscribe(window_instances.values().copied());
                                        }
                                    }
                                    if let Some(frame) = pending.take(id.value) {
                                        video_rx.reliable(&frame);
                                        if let Some(number) = early_fences.remove(&id.value) {
                                            video_rx.fence(id.value, number, std::time::Instant::now(), rtt());
                                        }
                                        self.frame(frame, decoder, &mut control.tx, rtt_us(), &mut video_rx).await?;
                                    }
                                }
                            }
                            Body::WindowDestroy(window) => {
                                if let Some(id) = window.window {
                                    windows.remove(id.value);
                                    video_rx.remove(id.value);
                                    pending.take(id.value);
                                    early_fences.remove(&id.value);
                                    if let Some(instance) = window_instances.remove(&id.value)
                                        && !window_instances.values().any(|value| *value == instance)
                                    {
                                        if audio_enabled {
                                            playout.subscribe(window_instances.values().copied());
                                        }
                                        self.callbacks.audio(instance, &[]);
                                    }
                                }
                            }
                            Body::ClipboardPermission(permission) => {
                                clipboard_allowed = permission.allowed;
                                if !clipboard_allowed { clipboard_out.replace(None); }
                            }
                            Body::FilePermission(permission) => files_allowed = permission.allowed,
                            _ => {}
                        }
                    }
                    event = graphics.rx.receive() => {
                        let frame = match event? {
                            Body::FrameUpdate(frame) | Body::RegionUpdate(frame) => frame,
                            Body::VideoFence(hint) if dg=>{
                                if let Some(id)=hint.window{
                                    if pending.0.contains_key(&id.value) {
                                        early_fences.insert(id.value, hint.number);
                                    } else {
                                        video_rx.fence(id.value, hint.number, std::time::Instant::now(), rtt());
                                    }
                                }
                                continue;
                            }
                            Body::StreamResync(stream) => {
                                if let Some(id) = stream.window {
                                    pending.take(id.value);
                                    early_fences.remove(&id.value);
                                    video_rx.remove(id.value);
                                    if windows.windows.contains_key(&id.value){video_rx.open(id.value);video_rx.requested(id.value,std::time::Instant::now());}
                                    if let Some(video) = &self.video_decoder {
                                        video.reset(id.value);
                                    }
                                }
                                self.callbacks.event("protocol", serde_json::to_value(Body::StreamResync(stream))?);
                                continue;
                            }
                            _ => anyhow::bail!("unexpected graphics message"),
                        };
                        let id = frame.window.ok_or_else(|| anyhow::anyhow!("missing frame window"))?.value;
                        if let Some(decoder) = windows.windows.get_mut(&id) {
                            if let Some(frame)=video_rx.ordered(frame,std::time::Instant::now(),rtt()){
                                self.frame(frame, decoder, &mut control.tx, rtt_us(), &mut video_rx).await?;
                            }
                        } else {
                            pending.insert(id, frame);
                        }
                    }
                    event = clipboard.rx.receive() => {
                        let Body::ClipboardSync(content) = event? else { anyhow::bail!("unexpected clipboard message"); };
                        if clipboard_allowed && content.mime == "text/plain" && content.data.len() <= 1024 * 1024
                            && let Ok(text) = String::from_utf8(content.data) {
                            self.callbacks.event("clipboard", Value::String(text));
                        }
                    }
                    command = commands.input.receive(&mut commands.rx) => {
                        let Some(command) = command else { return Ok(()); };
                        let control = &mut control.tx;
                        match command {
                            Command::VideoQuality { report } => {
                                if report.window.is_some_and(|id| windows.windows.contains_key(&id.value)) {
                                    control.send(Body::VideoQuality(report)).await?;
                                }
                            }
                            Command::ListApps => control.send(Body::AppList(AppList::default())).await?,
                            Command::Launch { app } => control.send(Body::AppLaunch(AppLaunch { app: Some(AppId { value: app }) })).await?,
                            Command::Quit { instance } => control.send(Body::AppQuitRequest(sra_protocol::AppQuitRequest {
                                instance: Some(sra_protocol::AppInstanceId { value: instance }),
                            })).await?,
                            Command::Minimize { window } => control.send(Body::WindowMinimize(window_ref(window))).await?,
                            Command::Restore { window } => control.send(Body::WindowRestore(window_ref(window))).await?,
                            Command::Resync { window } => {
                                if windows.windows.contains_key(&window) && video_rx.requested(window,std::time::Instant::now()) {
                                    if let Some(video) = &self.video_decoder {
                                        video.reset(window);
                                    }
                                    control
                                        .send(Body::StreamResync(Stream {
                                            window: Some(WindowId { value: window }),
                                            stream: Some(StreamId { value: window }),
                                        }))
                                        .await?;
                                }
                            }
                            Command::Focus { window } => control.send(Body::WindowFocus(window_ref(window))).await?,
                            Command::ResizeWindow { window, width, height, request_id } => {
                                if window_resize {
                                    control.send(Body::WindowResizeRequest(sra_protocol::WindowResizeRequest {
                                        window: Some(WindowId { value: window }), width, height, request_id,
                                    })).await?;
                                }
                            }
                            Command::ClientDisplay {
                                width,
                                height,
                                scale,
                            } => {
                                control
                                    .send(Body::ClientDisplayMetrics(
                                        sra_protocol::ClientDisplayMetrics {
                                            width,
                                            height,
                                            scale,
                                        },
                                    ))
                                    .await?;
                            }
                            Command::WindowContext { window, request_id } => {
                                if window_context {
                                    if let Some(request_id) = request_id {
                                        input.tx.send(Body::WindowContextRefresh(sra_protocol::WindowContextRefresh {
                                            window: Some(WindowId { value: window }), request_id,
                                        })).await?;
                                    } else {
                                        control.send(Body::WindowContextRequest(window_ref(window))).await?;
                                    }
                                }
                            }
                            Command::Input { event } if !window_context && event.requires_window_context() => {}
                            Command::Input { event } => match sra_input::validate(&event) {
                                Ok(()) => {
                                    #[cfg(unix)]
                                    self.drive_activity.input();
                                    input.tx.send(Body::InputEvent(event)).await?
                                },
                                Err(error) => self.callbacks.error(error),
                            },
                            Command::Clipboard { text } => {
                                if !clipboard_allowed {
                                    self.callbacks.error("clipboard sharing is off");
                                } else if text.len() <= 1024 * 1024 {
                                    clipboard_out.replace(Some(ClipboardSync { mime: "text/plain".into(), data: text.into_bytes() }));
                                } else {
                                    self.callbacks.error("clipboard text exceeds limit");
                                }
                            }
                            Command::Audio { enabled } => {
                                if audio_cap {
                                    audio_enabled = enabled;
                                    playout.subscribe(window_instances.values().copied().filter(|_| enabled));
                                    control.send(Body::AudioSubscription(AudioSubscription { enabled })).await?;
                                }
                            }
                            Command::SendFile {
                                transfer_id,
                                path,
                                name,
                                app,
                                window,
                                drop_x,
                                drop_y,
                                action,
                            } => {
                                if !files_allowed {
                                    self.file_error(transfer_id, "file_sharing_disabled");
                                } else if upload_tx
                                    .try_send(FileUpload {
                                        transfer_id,
                                        path,
                                        name,
                                        app,
                                        window,
                                        drop_x,
                                        drop_y,
                                        action,
                                    })
                                    .is_err()
                                {
                                    self.file_error(transfer_id, "transfer_queue_full");
                                }
                            }
                            Command::Disconnect => return Ok(()),
                        }
                    }
                    packet=video_packets.recv(), if dg=>{
                        let packet=packet.context("media receiver closed")?;
                        video_rx.push(packet.as_ref());
                    }
                }
            }
        };
        let result = tokio::select! {
            result = main_loop => result,
            result = clipboard_out.forward(&mut clipboard.tx) => result,
            _ = upload_loop => Ok(()),
            _ = workers.join_next(), if !workers.is_empty() => Err(anyhow::anyhow!("media receiver closed")),
        };
        drop(subscription);
        workers.shutdown().await;
        result
    }

    fn file_error(&self, transfer_id: u64, error: &str) {
        let body = Body::FileTransferResult(FileTransferResult {
            transfer_id,
            ok: false,
            error: error.into(),
            instance: None,
        });
        if let Ok(value) = serde_json::to_value(&body) {
            self.callbacks.event("protocol", value);
        }
    }

    async fn send_file(&self, tx: &mut sra_transport::Sender, upload: FileUpload) -> Result<()> {
        let FileUpload {
            transfer_id,
            path,
            name,
            app,
            window,
            drop_x,
            drop_y,
            action,
        } = upload;
        ensure!(transfer_id != 0, "missing transfer_id");
        let action = match action.as_str() {
            "drop_on_window" => FileTransferAction::DropOnWindow,
            "open_with_app" => FileTransferAction::OpenWithApp,
            _ => anyhow::bail!("invalid_file_action"),
        };
        let (mut file, total_size, filename) = tokio::task::spawn_blocking(move || -> Result<_> {
            let path_ref = Path::new(&path);
            let metadata =
                std::fs::metadata(path_ref).map_err(|_| anyhow::anyhow!("file_not_readable"))?;
            ensure!(metadata.is_file(), "not_a_regular_file");
            let total_size = metadata.len();
            ensure!(total_size <= MAX_FILE_SIZE, "file_too_large");

            let raw_name = match name {
                Some(value) if !value.is_empty() => value,
                _ => path_ref
                    .file_name()
                    .and_then(|value| value.to_str())
                    .ok_or_else(|| anyhow::anyhow!("invalid_filename"))?
                    .to_string(),
            };
            let filename = sanitize_filename(&raw_name)?;
            let file = File::open(path_ref).map_err(|_| anyhow::anyhow!("file_not_readable"))?;
            Ok((file, total_size, filename))
        })
        .await??;

        let app_id = app.map(|value| AppId { value });
        let window_id = window.map(|value| WindowId { value });

        if total_size == 0 {
            tx.send(Body::FileTransfer(FileTransfer {
                name: filename,
                offset: 0,
                data: Vec::new(),
                complete: true,
                transfer_id,
                total_size: 0,
                app: app_id,
                window: window_id,
                drop_x,
                drop_y,
                action: action as i32,
            }))
            .await?;
            return Ok(());
        }

        let mut offset = 0u64;
        while offset < total_size {
            let remaining = (total_size - offset) as usize;
            let to_read = remaining.min(MAX_FILE_CHUNK);
            let (next_file, chunk) = tokio::task::spawn_blocking(move || -> Result<_> {
                let mut buffer = vec![0u8; to_read];
                let read = file.read(&mut buffer)?;
                ensure!(read > 0, "file_changed_during_read");
                buffer.truncate(read);
                Ok((file, buffer))
            })
            .await??;
            file = next_file;
            let next_offset = offset + chunk.len() as u64;
            let complete = next_offset >= total_size;
            tx.send(Body::FileTransfer(FileTransfer {
                name: filename.clone(),
                offset,
                data: chunk,
                complete,
                transfer_id,
                total_size,
                app: app_id.clone(),
                window: window_id,
                drop_x,
                drop_y,
                action: action as i32,
            }))
            .await?;
            offset = next_offset;
        }
        Ok(())
    }

    async fn frame(
        &self,
        frame: FrameUpdate,
        decoder: &mut Decoder,
        control: &mut sra_transport::Sender,
        rtt_us: u32,
        video_rx: &mut sra_session::video_datagram::Receiver,
    ) -> Result<()> {
        #[cfg(unix)]
        if frame.video.is_some() {
            self.drive_activity.video(
                Duration::from_micros(frame.send_queue_us.unwrap_or_default().into()),
                frame.number,
            );
        }
        let window_id = frame.window.unwrap().value;
        if self.callbacks.video.callback.is_some()
            && let Some(status) = decoder.accept_passthrough_video(&frame)?
        {
            match status {
                FrameStatus::Applied => {
                    if let Some(video) = frame.video {
                        crate::with_media_time(frame.media_us, || {
                            self.callbacks.video(
                                window_id,
                                frame.width,
                                frame.height,
                                video.codec as u8,
                                video.keyframe,
                                video.data,
                            )
                        });
                    }
                    self.callbacks.event(
                        "latency",
                        json!({
                            "window": window_id,
                            "capture_us": frame.capture_us,
                            "encode_us": frame.encode_us,
                            "rtt_us": rtt_us,
                            "decode_us": null,
                            "send_queue_us": frame.send_queue_us,
                        }),
                    );
                }
                FrameStatus::Stale => {}
                FrameStatus::Resync => {
                    if !video_rx.requested(window_id, std::time::Instant::now()) {
                        return Ok(());
                    }
                    if let Some(video) = &self.video_decoder {
                        video.reset(window_id);
                    }
                    control
                        .send(Body::StreamResync(Stream {
                            window: Some(WindowId { value: window_id }),
                            stream: Some(StreamId { value: window_id }),
                        }))
                        .await?;
                }
            }
            return Ok(());
        }
        let decode_start = std::time::Instant::now();
        let status = decoder.apply_with_video(window_id, &frame, self.video_decoder.as_deref())?;
        let decode_us = decode_start.elapsed().as_micros().min(u32::MAX as u128) as u32;
        match status {
            FrameStatus::Applied => {
                self.callbacks.frame(window_id, decoder.image().unwrap());
                self.callbacks.event(
                    "latency",
                    json!({
                        "window": window_id,
                        "capture_us": frame.capture_us,
                        "encode_us": frame.encode_us,
                        "rtt_us": rtt_us,
                        "decode_us": decode_us,
                        "send_queue_us": frame.send_queue_us,
                    }),
                );
            }
            FrameStatus::Stale => {}
            FrameStatus::Resync => {
                if !video_rx.requested(window_id, std::time::Instant::now()) {
                    return Ok(());
                }
                if let Some(video) = &self.video_decoder {
                    video.reset(window_id);
                }
                control
                    .send(Body::StreamResync(Stream {
                        window: frame.window,
                        stream: frame.stream,
                    }))
                    .await?
            }
        }
        Ok(())
    }
}

#[derive(Default)]
struct EarlyFrames(BTreeMap<u64, FrameUpdate>);

impl EarlyFrames {
    fn insert(&mut self, window: u64, frame: FrameUpdate) {
        if self.0.len() < 2 {
            self.0.entry(window).or_insert(frame);
        }
    }

    fn take(&mut self, window: u64) -> Option<FrameUpdate> {
        self.0.remove(&window)
    }
}

struct WindowDecoders<'a> {
    windows: BTreeMap<u64, Decoder>,
    video: Option<&'a dyn VideoDecoder>,
}

impl<'a> WindowDecoders<'a> {
    fn new(video: Option<&'a dyn VideoDecoder>) -> Self {
        Self {
            windows: BTreeMap::new(),
            video,
        }
    }

    fn remove(&mut self, window: u64) {
        self.windows.remove(&window);
        if let Some(video) = self.video {
            video.reset(window);
        }
    }
}

impl Drop for WindowDecoders<'_> {
    fn drop(&mut self) {
        if let Some(video) = self.video {
            for &window in self.windows.keys() {
                video.reset(window);
            }
        }
    }
}

fn window_ref(window: u64) -> WindowRef {
    WindowRef {
        window: Some(WindowId { value: window }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_numeric_window_quality_from_proxy_command() {
        let command = serde_json::from_str::<Command>(r#"{"command":"video_quality","report":{"window":{"value":7},"duration_ms":510,"received":30,"submitted":28,"late":2,"backlogged":0,"queue_p90_us":8031}}"#).unwrap();
        let Command::VideoQuality { report } = command else {
            panic!("wrong command")
        };
        assert_eq!(report.window.unwrap().value, 7);
        assert_eq!(report.queue_p90_us, 8031);
    }
    #[test]
    fn input_survives_full_control_queue_and_keeps_click_edges() {
        let (commands, mut worker) = Commands::new([0; 32], None);
        worker.set_connected(true);
        for _ in 0..64 {
            assert!(commands.submit(Command::ListApps));
        }
        let pointer = |x, buttons, click_count| Command::Input {
            event: InputEvent {
                event: Some(sra_protocol::input_event::Event::Pointer(
                    sra_protocol::Pointer {
                        x,
                        y: 0.5,
                        buttons,
                        click_count,
                    },
                )),
                ..Default::default()
            },
        };
        for _ in 0..300 {
            assert!(commands.submit(pointer(0.2, 0, None)));
        }
        assert!(commands.submit(pointer(0.3, 1, Some(1))));
        assert!(commands.submit(pointer(0.4, 1, None)));
        assert!(commands.submit(pointer(0.5, 0, Some(1))));
        assert_eq!(worker.input.queue.lock().unwrap().len(), 4);
        worker.set_connected(false);
        assert!(worker.input.queue.lock().unwrap().is_empty());
    }

    #[test]
    fn setup_rejects_application_commands_but_accepts_disconnect() {
        let (commands, mut worker) = Commands::new([0; 32], None);
        assert!(!commands.submit(Command::ListApps));
        assert!(worker.rx.try_recv().is_err());
        worker.set_connected(true);
        assert!(commands.submit(Command::ListApps));
        assert!(matches!(worker.rx.try_recv(), Ok(Command::ListApps)));
        assert!(commands.submit(Command::ListApps));
        worker.set_connected(false);
        assert!(worker.rx.try_recv().is_err());
        assert!(!commands.submit(Command::ListApps));
        assert!(commands.submit(Command::Disconnect));
        assert!(*worker.disconnect.borrow());
    }

    #[test]
    fn reconnect_tailscale_candidate_updates_only_for_the_active_host() {
        let host = [1; 32];
        let old = "100.64.0.1:4242".parse().unwrap();
        let new = "100.64.0.1:4243".parse().unwrap();
        let (commands, mut worker) = Commands::new(host, Some(old));
        commands.update_tailscale([2; 32], Some(new));
        assert!(!worker.tailscale.has_changed().unwrap());
        assert_eq!(*worker.tailscale.borrow_and_update(), Some(old));
        commands.update_tailscale(host, Some(new));
        assert!(worker.tailscale.has_changed().unwrap());
        assert_eq!(*worker.tailscale.borrow_and_update(), Some(new));
        commands.update_tailscale(host, Some(new));
        assert!(!worker.tailscale.has_changed().unwrap());
        commands.update_tailscale(host, None);
        assert_eq!(*worker.tailscale.borrow_and_update(), None);
    }

    #[tokio::test]
    async fn reconnect_tries_a_new_tailscale_candidate_while_the_old_port_is_stalled() -> Result<()>
    {
        use anyhow::Context;
        use std::net::{Ipv4Addr, SocketAddr};

        let local = (Ipv4Addr::LOCALHOST, 0);
        let old = tokio::net::UdpSocket::bind(local).await?;
        let host = Identity::generate();
        let identity = Identity::generate();
        let listener = sra_transport::listen(local.into(), &host)?;
        let (SocketAddr::V4(saved), SocketAddr::V4(discovered)) =
            (old.local_addr()?, listener.local_addr()?)
        else {
            anyhow::bail!("expected IPv4 loopback sockets");
        };
        let addresses = network::Addresses {
            tailscale: Some(saved),
            ..Default::default()
        };
        let (commands, mut worker) = Commands::new(host.id(), None);
        let update = async {
            old.recv_from(&mut [0]).await?;
            commands.update_tailscale(host.id(), Some(discovered));
            anyhow::Ok(
                listener
                    .accept()
                    .await
                    .context("no attempt at new port")?
                    .await?,
            )
        };
        let (_, (_, path)) = tokio::time::timeout(Duration::from_secs(2), async {
            tokio::try_join!(
                update,
                reconnect_route(
                    &addresses,
                    None,
                    &identity,
                    host.id(),
                    false,
                    &mut worker.tailscale
                )
            )
        })
        .await??;
        assert_eq!(path.kind, "tailscale");
        assert_eq!(path.peer_endpoint, Some(discovered.into()));
        assert_eq!(addresses.tailscale, Some(saved));
        Ok(())
    }

    #[tokio::test]
    async fn reconnect_keeps_the_saved_route_in_flight_when_discovery_updates() -> Result<()> {
        use anyhow::Context;
        use std::net::{Ipv4Addr, SocketAddr};

        let local = (Ipv4Addr::LOCALHOST, 0);
        let wrong = tokio::net::UdpSocket::bind(local).await?;
        let host = Identity::generate();
        let identity = Identity::generate();
        let listener = sra_transport::listen(local.into(), &host)?;
        let (SocketAddr::V4(saved), SocketAddr::V4(discovered)) =
            (listener.local_addr()?, wrong.local_addr()?)
        else {
            anyhow::bail!("expected IPv4 loopback sockets");
        };
        let addresses = network::Addresses {
            tailscale: Some(saved),
            ..Default::default()
        };
        let (commands, mut worker) = Commands::new(host.id(), None);
        let update = async {
            let saved_attempt = listener.accept().await.context("no saved port attempt")?;
            commands.update_tailscale(host.id(), Some(discovered));
            wrong.recv_from(&mut [0]).await?;
            anyhow::Ok(saved_attempt.await?)
        };
        let (_, (_, path)) = tokio::time::timeout(Duration::from_secs(2), async {
            tokio::try_join!(
                update,
                reconnect_route(
                    &addresses,
                    None,
                    &identity,
                    host.id(),
                    false,
                    &mut worker.tailscale
                )
            )
        })
        .await??;
        assert_eq!(path.peer_endpoint, Some(saved.into()));
        Ok(())
    }

    struct RecordingDecoder(std::sync::Mutex<Vec<u64>>);

    impl VideoDecoder for RecordingDecoder {
        fn decode(
            &self,
            _window: u64,
            _width: u32,
            _height: u32,
            _video: &sra_protocol::VideoFrame,
        ) -> Result<sra_graphics::Image> {
            anyhow::bail!("unused in test")
        }

        fn reset(&self, window: u64) {
            self.0.lock().unwrap().push(window);
        }
    }

    #[test]
    fn dropping_window_decoders_resets_open_video_sessions() {
        let video = RecordingDecoder(std::sync::Mutex::new(Vec::new()));
        {
            let mut decoders = WindowDecoders::new(Some(&video));
            decoders.windows.insert(10, Decoder::default());
            decoders.windows.insert(20, Decoder::default());
            decoders.remove(10);
        }
        assert_eq!(*video.0.lock().unwrap(), vec![10, 20]);
    }

    #[test]
    fn early_frames_wait_for_matching_window_and_stay_bounded() {
        let first = (10 << 32) | 7;
        let another_instance = (11 << 32) | 7;
        let mut frames = EarlyFrames::default();
        frames.insert(first, FrameUpdate::default());
        frames.insert(first, FrameUpdate::default());
        frames.insert(another_instance, FrameUpdate::default());
        frames.insert(42, FrameUpdate::default());
        assert!(frames.take(42).is_none());
        assert!(frames.take(another_instance).is_some());
        assert!(frames.take(first).is_some());
        assert!(frames.take(first).is_none());
    }

    #[test]
    fn resync_command_deserializes_with_window_id() {
        let parsed: Command =
            serde_json::from_str(r#"{"command":"resync","window":42}"#).expect("valid command");
        assert!(matches!(parsed, Command::Resync { window: 42 }));
    }
}
