use std::collections::BTreeMap;
use std::fs::File;
use std::io::Read;
use std::net::{Ipv4Addr, Ipv6Addr, SocketAddr};
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use anyhow::{Result, ensure};
use serde::Deserialize;
use serde_json::{Value, json};
use sra_graphics::{Decoder, FrameStatus};
use sra_protocol::{
    AppId, AppLaunch, AppList, Body, ClipboardSync, FileTransfer, FileTransferAction,
    FileTransferResult, FrameUpdate, InputEvent, Stream, WindowId, WindowRef,
};
use sra_security::{DeviceId, Identity};
use sra_session::{
    Approval, Client, MAX_FILE_CHUNK, MAX_FILE_SIZE, NotPaired, RECONNECT_GRACE, Trust,
    sanitize_filename,
};
use tokio::sync::{mpsc, watch};
use tokio::time::Instant;

use crate::Callbacks;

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
    Launch {
        app: String,
    },
    Minimize {
        window: u64,
    },
    Restore {
        window: u64,
    },
    Focus {
        window: u64,
    },
    Input {
        event: InputEvent,
    },
    Clipboard {
        text: String,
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
    pub address: SocketAddr,
    pub host: DeviceId,
}

impl Node {
    pub async fn run(&self, mut commands: CommandReceiver) -> Result<()> {
        let bind = if self.address.is_ipv4() {
            SocketAddr::from((Ipv4Addr::UNSPECIFIED, 0))
        } else {
            SocketAddr::from((Ipv6Addr::UNSPECIFIED, 0))
        };
        let endpoint = sra_transport::client(bind)?;
        let connect = async {
            match &self.approval {
                Some(approval) => {
                    Client::connect(
                        &endpoint,
                        self.address,
                        self.host,
                        &self.identity,
                        &self.trust,
                        approval.clone(),
                        None,
                    )
                    .await
                }
                None => {
                    Client::connect_trusted(
                        &endpoint,
                        self.address,
                        self.host,
                        &self.identity,
                        &self.trust,
                        None,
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
                    let attempt = Client::connect_trusted(
                        &endpoint,
                        self.address,
                        self.host,
                        &self.identity,
                        &self.trust,
                        Some(session.clone()),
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
        let mut windows = BTreeMap::<u64, Decoder>::new();
        let mut pending = BTreeMap::<u64, FrameUpdate>::new();
        let mut clipboard_allowed = false;
        let mut files_allowed = false;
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

        let main_loop = async {
            loop {
                tokio::select! {
                    biased;
                    _ = commands.disconnect.changed() => return Ok(()),
                    event = control.rx.receive() => {
                        let event = event?;
                        self.callbacks.event("protocol", serde_json::to_value(&event)?);
                        match event {
                            Body::WindowCreate(window) => {
                                if let Some(id) = window.window {
                                    ensure!(windows.contains_key(&id.value) || windows.len() < 8, "too many incoming windows");
                                    let decoder = windows.entry(id.value).or_default();
                                    if let Some(frame) = pending.remove(&id.value) {
                                        self.frame(frame, decoder, &mut control.tx).await?;
                                    }
                                }
                            }
                            Body::WindowDestroy(window) => {
                                if let Some(id) = window.window {
                                    windows.remove(&id.value);
                                    pending.remove(&id.value);
                                }
                            }
                            Body::ClipboardPermission(permission) => clipboard_allowed = permission.allowed,
                            Body::FilePermission(permission) => files_allowed = permission.allowed,
                            _ => {}
                        }
                    }
                    event = graphics.rx.receive() => {
                        let frame = match event? {
                            Body::FrameUpdate(frame) | Body::RegionUpdate(frame) => frame,
                            Body::StreamResync(stream) => {
                                if let Some(id) = stream.window {
                                    pending.remove(&id.value);
                                }
                                self.callbacks.event("protocol", serde_json::to_value(Body::StreamResync(stream))?);
                                continue;
                            }
                            _ => anyhow::bail!("unexpected graphics message"),
                        };
                        let id = frame.window.ok_or_else(|| anyhow::anyhow!("missing frame window"))?.value;
                        if let Some(decoder) = windows.get_mut(&id) {
                            self.frame(frame, decoder, &mut control.tx).await?;
                        } else if pending.len() < 2 {
                            pending.entry(id).or_insert(frame);
                        }
                    }
                    event = clipboard.rx.receive() => {
                        let Body::ClipboardSync(content) = event? else { anyhow::bail!("unexpected clipboard message"); };
                        if clipboard_allowed && content.mime == "text/plain" && content.data.len() <= 1024 * 1024 {
                            self.callbacks.event("clipboard", json!(String::from_utf8(content.data)?));
                        }
                    }
                    command = commands.rx.recv() => {
                        let Some(command) = command else { return Ok(()); };
                        match command {
                            Command::ListApps => control.tx.send(Body::AppList(AppList::default())).await?,
                            Command::Launch { app } => control.tx.send(Body::AppLaunch(AppLaunch { app: Some(AppId { value: app }) })).await?,
                            Command::Minimize { window } => control.tx.send(Body::WindowMinimize(window_ref(window))).await?,
                            Command::Restore { window } => control.tx.send(Body::WindowRestore(window_ref(window))).await?,
                            Command::Focus { window } => control.tx.send(Body::WindowFocus(window_ref(window))).await?,
                            Command::Input { event } => match sra_input::validate(&event) {
                                Ok(()) => input.tx.send(Body::InputEvent(event)).await?,
                                Err(error) => self.callbacks.error(error),
                            },
                            Command::Clipboard { text } => {
                                if !clipboard_allowed {
                                    self.callbacks.error("clipboard sharing is off");
                                } else if text.len() <= 1024 * 1024 {
                                    clipboard.tx.send(Body::ClipboardSync(ClipboardSync { mime: "text/plain".into(), data: text.into_bytes() })).await?;
                                } else {
                                    self.callbacks.error("clipboard text exceeds limit");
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
                }
            }
        };

        tokio::select! {
            result = main_loop => result,
            _ = upload_loop => Ok(()),
        }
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
    ) -> Result<()> {
        match decoder.apply(&frame)? {
            FrameStatus::Applied => self
                .callbacks
                .frame(frame.window.unwrap().value, decoder.image().unwrap()),
            FrameStatus::Stale => {}
            FrameStatus::Resync => {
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
}
