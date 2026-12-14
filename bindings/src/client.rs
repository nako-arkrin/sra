use std::collections::BTreeMap;
use std::net::{Ipv4Addr, Ipv6Addr, SocketAddr};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use anyhow::{Result, ensure};
use serde::Deserialize;
use serde_json::{Value, json};
use sra_graphics::{Decoder, FrameStatus, VideoDecoder};
use sra_protocol::{
    AppId, AppLaunch, AppList, Body, Capability, ClipboardSync, FrameUpdate, InputEvent, Stream,
    WindowId, WindowRef,
};
use sra_security::{DeviceId, Identity};
use sra_session::{Approval, Client, NotPaired, RECONNECT_GRACE, Trust};
use tokio::sync::{mpsc, watch};
use tokio::time::Instant;

use crate::Callbacks;

#[derive(Deserialize)]
#[serde(tag = "command", rename_all = "snake_case")]
pub(crate) enum Command {
    ListApps,
    Launch { app: String },
    Minimize { window: u64 },
    Restore { window: u64 },
    Focus { window: u64 },
    Input { event: InputEvent },
    Clipboard { text: String },
    Disconnect,
}

pub(crate) struct Commands {
    tx: mpsc::Sender<Command>,
    disconnect: watch::Sender<bool>,
    connected: Arc<Mutex<bool>>,
}

pub(crate) struct CommandReceiver {
    rx: mpsc::Receiver<Command>,
    disconnect: watch::Receiver<bool>,
    connected: Arc<Mutex<bool>>,
}

impl Commands {
    pub fn new() -> (Self, CommandReceiver) {
        let (tx, rx) = mpsc::channel(64);
        let (disconnect, stop) = watch::channel(false);
        let connected = Arc::new(Mutex::new(false));
        (
            Self {
                tx,
                disconnect,
                connected: connected.clone(),
            },
            CommandReceiver {
                rx,
                disconnect: stop,
                connected,
            },
        )
    }

    pub fn is_closed(&self) -> bool {
        self.tx.is_closed()
    }

    pub fn submit(&self, command: Command) -> bool {
        if matches!(command, Command::Disconnect) {
            self.disconnect.send(true).is_ok()
        } else {
            let connected = self.connected.lock().unwrap();
            *connected && !*self.disconnect.borrow() && self.tx.try_send(command).is_ok()
        }
    }
}

impl CommandReceiver {
    fn set_connected(&mut self, ready: bool) {
        let mut connected = self.connected.lock().unwrap();
        *connected = ready;
        if !ready {
            while self.rx.try_recv().is_ok() {}
        }
    }
}

pub(crate) struct Node {
    pub identity: Identity,
    pub trust: Trust,
    pub approval: Option<Approval>,
    pub callbacks: Callbacks,
    pub video_decoder: Option<Arc<dyn VideoDecoder>>,
    pub address: SocketAddr,
    pub host: DeviceId,
}

impl Node {
    fn capabilities(&self) -> Vec<Capability> {
        let mut caps = vec![
            Capability::Qoi,
            Capability::Lz4,
            Capability::Zstd,
            Capability::Input,
            Capability::Clipboard,
        ];
        if self.video_decoder.is_some() {
            caps.push(Capability::HardwareVideo);
        }
        caps
    }

    pub async fn run(&self, mut commands: CommandReceiver) -> Result<()> {
        let bind = if self.address.is_ipv4() {
            SocketAddr::from((Ipv4Addr::UNSPECIFIED, 0))
        } else {
            SocketAddr::from((Ipv6Addr::UNSPECIFIED, 0))
        };
        let endpoint = sra_transport::client(bind)?;
        let capabilities = self.capabilities();
        let connect = async {
            match &self.approval {
                Some(approval) => {
                    Client::connect_with_capabilities(
                        &endpoint,
                        self.address,
                        self.host,
                        &self.identity,
                        &self.trust,
                        approval.clone(),
                        None,
                        &capabilities,
                    )
                    .await
                }
                None => {
                    Client::connect_trusted_with_capabilities(
                        &endpoint,
                        self.address,
                        self.host,
                        &self.identity,
                        &self.trust,
                        None,
                        &capabilities,
                    )
                    .await
                }
            }
        };
        let mut client = tokio::select! {
            result = connect => result?,
            _ = commands.disconnect.changed() => {
                self.callbacks.event("disconnected", Value::Null);
                return Ok(());
            }
        };
        loop {
            commands.set_connected(true);
            self.callbacks
                .event("connected", json!({ "capabilities": client.negotiated }));
            let outcome = self.interact(&mut client, &mut commands).await;
            commands.set_connected(false);
            client.close();
            let Err(error) = outcome else {
                break;
            };
            let session = client.session.clone();
            self.callbacks.event(
                "reconnecting",
                json!({ "seconds": RECONNECT_GRACE.as_secs(), "reason": error.to_string() }),
            );
            let deadline = Instant::now() + RECONNECT_GRACE;
            let recover = async {
                loop {
                    tokio::time::sleep(Duration::from_millis(250)).await;
                    let wait = Duration::from_secs(2)
                        .min(deadline.saturating_duration_since(Instant::now()));
                    let attempt = Client::connect_trusted_with_capabilities(
                        &endpoint,
                        self.address,
                        self.host,
                        &self.identity,
                        &self.trust,
                        Some(session.clone()),
                        &capabilities,
                    );
                    match tokio::time::timeout(wait, attempt).await {
                        Ok(Ok(client)) => return Ok(client),
                        Ok(Err(error)) if error.is::<NotPaired>() => return Err(error),
                        _ => {}
                    }
                }
            };
            client = tokio::select! {
                result = tokio::time::timeout_at(deadline, recover) => {
                    match result {
                        Ok(Ok(client)) => client,
                        Ok(Err(error)) => {
                            self.callbacks.event("disconnected", Value::Null);
                            return Err(error);
                        }
                        Err(_) => break,
                    }
                },
                _ = commands.disconnect.changed() => break,
            };
        }
        self.callbacks.event("disconnected", Value::Null);
        Ok(())
    }

    async fn interact(&self, client: &mut Client, commands: &mut CommandReceiver) -> Result<()> {
        let mut windows = WindowDecoders::new(self.video_decoder.as_deref());
        let mut pending = BTreeMap::<u64, FrameUpdate>::new();
        let mut clipboard_allowed = false;
        let channels = &mut client.channels;
        loop {
            tokio::select! {
                biased;
                _ = commands.disconnect.changed() => return Ok(()),
                event = channels.control.rx.receive() => {
                    let event = event?;
                    self.callbacks.event("protocol", serde_json::to_value(&event)?);
                    match event {
                        Body::WindowCreate(window) => {
                            if let Some(id) = window.window {
                                ensure!(windows.windows.contains_key(&id.value) || windows.windows.len() < 8, "too many incoming windows");
                                let decoder = windows.windows.entry(id.value).or_default();
                                if let Some(frame) = pending.remove(&id.value) {
                                    self.frame(frame, decoder, &mut channels.control.tx).await?;
                                }
                            }
                        }
                        Body::WindowDestroy(window) => {
                            if let Some(id) = window.window {
                                windows.remove(id.value);
                                pending.remove(&id.value);
                            }
                        }
                        Body::ClipboardPermission(permission) => clipboard_allowed = permission.allowed,
                        _ => {}
                    }
                }
                event = channels.graphics.rx.receive() => {
                    let frame = match event? {
                        Body::FrameUpdate(frame) | Body::RegionUpdate(frame) => frame,
                        Body::StreamResync(stream) => {
                            if let Some(id) = stream.window {
                                pending.remove(&id.value);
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
                        self.frame(frame, decoder, &mut channels.control.tx).await?;
                    } else if pending.len() < 2 {
                        pending.entry(id).or_insert(frame);
                    }
                }
                event = channels.clipboard.rx.receive() => {
                    let Body::ClipboardSync(content) = event? else { anyhow::bail!("unexpected clipboard message"); };
                    if clipboard_allowed && content.mime == "text/plain" && content.data.len() <= 1024 * 1024 {
                        self.callbacks.event("clipboard", json!(String::from_utf8(content.data)?));
                    }
                }
                command = commands.rx.recv() => {
                    let Some(command) = command else { return Ok(()); };
                    let control = &mut channels.control.tx;
                    match command {
                        Command::ListApps => control.send(Body::AppList(AppList::default())).await?,
                        Command::Launch { app } => control.send(Body::AppLaunch(AppLaunch { app: Some(AppId { value: app }) })).await?,
                        Command::Minimize { window } => control.send(Body::WindowMinimize(window_ref(window))).await?,
                        Command::Restore { window } => control.send(Body::WindowRestore(window_ref(window))).await?,
                        Command::Focus { window } => control.send(Body::WindowFocus(window_ref(window))).await?,
                        Command::Input { event } => match sra_input::validate(&event) {
                            Ok(()) => channels.input.tx.send(Body::InputEvent(event)).await?,
                            Err(error) => self.callbacks.error(error),
                        },
                        Command::Clipboard { text } => {
                            if !clipboard_allowed {
                                self.callbacks.error("clipboard sharing is off");
                            } else if text.len() <= 1024 * 1024 {
                                channels.clipboard.tx.send(Body::ClipboardSync(ClipboardSync { mime: "text/plain".into(), data: text.into_bytes() })).await?;
                            } else {
                                self.callbacks.error("clipboard text exceeds limit");
                            }
                        }
                        Command::Disconnect => return Ok(()),
                    }
                }
            }
        }
    }

    async fn frame(
        &self,
        frame: FrameUpdate,
        decoder: &mut Decoder,
        control: &mut sra_transport::Sender,
    ) -> Result<()> {
        let window_id = frame.window.unwrap().value;
        match decoder.apply_with_video(window_id, &frame, self.video_decoder.as_deref())? {
            FrameStatus::Applied => self.callbacks.frame(window_id, decoder.image().unwrap()),
            FrameStatus::Stale => {}
            FrameStatus::Resync => {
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
    fn setup_rejects_application_commands_but_accepts_disconnect() {
        let (commands, mut worker) = Commands::new();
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
}
