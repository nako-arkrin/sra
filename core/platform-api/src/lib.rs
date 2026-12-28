use std::collections::{BTreeMap, BTreeSet};
use std::sync::{Arc, Mutex};

use anyhow::{Context, Result, ensure};
pub use sra_graphics::{
    EncodedVideo, Image, VideoDecoder as HardwareDecoder, VideoEncoder as HardwareEncoder,
};
use sra_input::InputState;
use sra_protocol::{
    App, AppId, Capability, ClipboardSync, InputEvent, Rect, Window, WindowContext,
};

#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize)]
pub struct ManagedWindow {
    pub app: AppId,
    pub window: Window,
}

#[derive(Clone, Debug, serde::Serialize, serde::Deserialize)]
pub struct LaunchResult {
    pub instance: u64,
    pub new_instance: bool,
    #[serde(default)]
    pub created_windows: BTreeSet<u64>,
}

#[derive(Debug)]
pub struct ScreenRecordingDenied;

impl std::fmt::Display for ScreenRecordingDenied {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str("screen recording not authorized")
    }
}

impl std::error::Error for ScreenRecordingDenied {}

#[derive(Debug)]
pub struct ExistingWindowAccessRequired;

impl std::fmt::Display for ExistingWindowAccessRequired {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str("existing_window_access_required")
    }
}

impl std::error::Error for ExistingWindowAccessRequired {}

#[derive(Clone, Copy, Debug)]
pub enum VirtualDisplayUnavailable {
    Creation,
    Accessibility,
}

impl VirtualDisplayUnavailable {
    pub fn reason(self) -> &'static str {
        match self {
            Self::Creation => "virtual_display_unavailable",
            Self::Accessibility => "virtual_display_accessibility_denied",
        }
    }
}

impl std::fmt::Display for VirtualDisplayUnavailable {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(self.reason())
    }
}

impl std::error::Error for VirtualDisplayUnavailable {}

#[derive(Debug)]
pub struct InputTargetUnavailable(pub Option<&'static str>);

impl std::fmt::Display for InputTargetUnavailable {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str("remote input target could not be verified")
    }
}

impl std::error::Error for InputTargetUnavailable {}

#[derive(Debug)]
pub struct LocalInputActive;

impl std::fmt::Display for LocalInputActive {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str("the Host is being used locally")
    }
}

impl std::error::Error for LocalInputActive {}

pub enum CaptureUpdate {
    Frame(Image),
    Encoded {
        width: u32,
        height: u32,
        video: EncodedVideo,
        encode_us: u32,
        media_us: u64,
    },
    Unchanged,
    Unavailable,
}

/// Owned response to a platform request dispatched before the caller yields.
pub type PlatformReply<T> = std::pin::Pin<Box<dyn std::future::Future<Output = Result<T>> + Send>>;

pub trait WindowCapture: Send + Sync {
    fn begin_capture(
        &self,
        _window: u64,
        _refresh: bool,
        _video: bool,
        _rate: u8,
    ) -> Option<PlatformReply<CaptureUpdate>> {
        None
    }
    fn capture(&self, window: u64) -> Result<Option<Image>>;
    fn capture_update(&self, window: u64, _refresh: bool) -> Result<CaptureUpdate> {
        Ok(match self.capture(window)? {
            Some(image) => CaptureUpdate::Frame(image),
            None => CaptureUpdate::Unavailable,
        })
    }
    fn capture_update_with_video(
        &self,
        window: u64,
        refresh: bool,
        _allow_video: bool,
        _bitrate_percent: u8,
    ) -> Result<CaptureUpdate> {
        self.capture_update(window, refresh)
    }
    fn stop_capture(&self, _window: u64) {}
    fn video_encoder(&self) -> Option<Arc<dyn HardwareEncoder>> {
        None
    }
}

#[derive(Clone, Default, serde::Serialize)]
pub struct VideoSendStats {
    pub duration_ms: u64,
    pub frames: u64,
    pub bytes: u64,
    pub largest_frame: u64,
    pub peak_write_us: u64,
    pub peak_queue_us: u64,
    pub sent_packets: u64,
    pub lost_packets: u64,
    pub bitrate_percent: u8,
    pub target_fps: u8,
    pub quality_reports: u64,
    pub client_late: u64,
    pub client_skipped: u64,
    pub peak_client_p90_us: u32,
    pub expired_frames: u64,
    pub datagram_frames: u64,
    pub video_shards: u64,
    pub parity_shards: u64,
    pub video_fallbacks: u64,
    pub fec_percent: u32,
    pub paced_frames: u64,
    pub pacing_us: u64,
    pub interactive: bool,
}

pub trait WindowManager: Send + Sync {
    fn windows(&self) -> Result<Vec<ManagedWindow>>;
    fn focus(&self, window: u64) -> Result<()>;
    fn resize_for_peer(
        &self,
        _window: u64,
        _width: u32,
        _height: u32,
        _peer: &[u8; 32],
    ) -> Result<Option<Rect>> {
        Ok(None)
    }
    fn video_send_stats(&self, _stats: &VideoSendStats) {}
    fn window_stage(&self, _stage: &'static str, _window: u64) {}
    fn set_client_display(&self, _width: u32, _height: u32, _scale: u32) {}
}

pub trait WindowRenderer: Send + Sync {
    fn update(&self, window: u64, image: &Image) -> Result<()>;
    fn remove(&self, window: u64) -> Result<()>;
}

pub trait AppDiscovery: Send + Sync {
    fn apps(&self) -> Result<Vec<App>>;
    fn host_model(&self) -> Option<String> {
        None
    }
    fn wallpaper_preview(&self) -> Vec<u8> {
        Vec::new()
    }
    fn tailscale_ipv4(&self) -> Option<String> {
        None
    }
}

pub trait AppLauncher: Send + Sync {
    // Must not bring an already-open, unauthorized window to the foreground.
    fn launch(&self, app: &AppId) -> Result<LaunchResult>;
    fn launch_for_peer(&self, app: &AppId, _peer: &[u8; 32]) -> Result<LaunchResult> {
        self.launch(app)
    }
    fn activate(&self, instance: u64) -> Result<()>;
    fn terminate(&self, instance: u64) -> Result<()>;
    fn quit_owned(&self, _instance: u64, _app: &AppId, _peer: &[u8; 32]) -> Result<bool> {
        Ok(false)
    }
    fn is_running(&self, _instance: u64) -> bool {
        true
    }
}

pub trait AppProxy: Send + Sync {
    fn register(&self, app: &App) -> Result<()>;
    fn unregister(&self, app: &AppId) -> Result<()>;
}

pub trait InputInjector: Send + Sync {
    fn begin_input(&self, _event: &InputEvent, _peer: &[u8; 32]) -> Option<PlatformReply<()>> {
        None
    }
    fn inject(&self, event: &InputEvent) -> Result<()>;
    fn reset(&self, pressed: InputState);
    fn inject_for_peer(&self, event: &InputEvent, _peer: &[u8; 32]) -> Result<()> {
        self.inject(event)
    }
    fn begin_window_context(
        &self,
        window: u64,
        peer: &[u8; 32],
    ) -> PlatformReply<Option<WindowContext>> {
        let result = self.window_context(window, peer);
        Box::pin(async move { result })
    }
    fn window_context(&self, _window: u64, _peer: &[u8; 32]) -> Result<Option<WindowContext>> {
        Ok(None)
    }
}

pub trait VirtualDisplay: Send + Sync {
    fn create(&self, width: u32, height: u32) -> Result<u64>;
    fn destroy(&self, display: u64) -> Result<()>;
}

pub enum ClipboardChange {
    Unchanged,
    Updated {
        cursor: Option<u64>,
        content: Option<ClipboardSync>,
    },
}

pub trait ClipboardProvider: Send + Sync {
    fn begin_clipboard_read(&self, _cursor: Option<u64>) -> PlatformReply<ClipboardChange> {
        let value = self.read();
        Box::pin(async move {
            Ok(ClipboardChange::Updated {
                cursor: None,
                content: value?,
            })
        })
    }
    fn begin_clipboard_write(&self, content: &ClipboardSync) -> PlatformReply<()> {
        let result = self.write(content);
        Box::pin(async move { result })
    }
    fn read(&self) -> Result<Option<ClipboardSync>>;
    fn write(&self, content: &ClipboardSync) -> Result<()>;
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum FileAction {
    DropOnWindow,
    OpenWithApp,
}

#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize)]
pub struct IncomingFile {
    pub transfer_id: u64,
    pub name: String,
    pub path: String,
    pub app: AppId,
    pub window: Option<u64>,
    pub drop_x: Option<f64>,
    pub drop_y: Option<f64>,
    pub action: FileAction,
}

pub trait FileHandler: Send + Sync {
    fn open_file(&self, file: &IncomingFile, peer: &[u8; 32]) -> Result<LaunchResult>;
}

pub struct CapturedAudio {
    pub instance: u64,
    pub media_us: u64,
    pub pcm: Vec<u8>,
}

pub trait AudioCapture: Send + Sync {
    fn begin_audio(
        &self,
        _peer: &[u8; 32],
        _windows: &[u64],
    ) -> Option<PlatformReply<Vec<CapturedAudio>>> {
        None
    }
    fn audio_blocks(&self, peer: &[u8; 32], windows: &[u64]) -> Result<Vec<CapturedAudio>>;
}

pub trait PermissionManager: Send + Sync {
    fn begin_input_permission(&self) -> Option<PlatformReply<bool>> {
        None
    }
    fn capabilities(&self) -> Vec<Capability>;
    fn remote_input_allowed(&self) -> bool;
    fn local_input_active(&self) -> bool {
        false
    }
}

pub trait HostPlatform:
    WindowCapture
    + WindowManager
    + AppDiscovery
    + AppLauncher
    + InputInjector
    + ClipboardProvider
    + AudioCapture
    + FileHandler
    + PermissionManager
{
}

impl<T> HostPlatform for T where
    T: WindowCapture
        + WindowManager
        + AppDiscovery
        + AppLauncher
        + InputInjector
        + ClipboardProvider
        + AudioCapture
        + FileHandler
        + PermissionManager
{
}

#[derive(Default)]
struct Memory {
    video_stats: Option<VideoSendStats>,
    wallpaper: Vec<u8>,
    apps: BTreeMap<String, String>,
    file_extensions: BTreeMap<String, Vec<String>>,
    content_types: BTreeMap<String, Vec<String>>,
    windows: BTreeMap<u64, ManagedWindow>,
    hidden_windows: BTreeSet<u64>,
    instances: BTreeMap<u64, String>,
    active_window: Option<u64>,
    images: BTreeMap<u64, Image>,
    clipboard: Option<ClipboardSync>,
    audio: Option<(u64, Vec<u8>)>,
    audio_supported: bool,
    opened_files: Vec<IncomingFile>,
    input: Vec<InputEvent>,
    resets: Vec<InputState>,
    local_input: bool,
    screen_recording_denied: bool,
    input_target_unavailable: bool,
    input_ack: Option<PlatformReply<()>>,
    video_encoder: Option<Arc<dyn HardwareEncoder>>,
    next: u64,
}

#[derive(Default)]
pub struct MockPlatform(Mutex<Memory>);

impl MockPlatform {
    pub fn defer_next_input_ack(&self, reply: PlatformReply<()>) {
        self.0.lock().unwrap().input_ack = Some(reply);
    }

    pub fn set_wallpaper_preview(&self, preview: Vec<u8>) {
        self.0.lock().unwrap().wallpaper = preview;
    }

    pub fn enable_audio(&self) {
        self.0.lock().unwrap().audio_supported = true;
    }

    pub fn set_audio(&self, instance: u64, pcm: Vec<u8>) {
        self.0.lock().unwrap().audio = Some((instance, pcm));
    }

    pub fn add_app(&self, id: &str, name: &str) {
        self.0.lock().unwrap().apps.insert(id.into(), name.into());
    }

    pub fn add_app_with_types(
        &self,
        id: &str,
        name: &str,
        file_extensions: &[&str],
        content_types: &[&str],
    ) {
        let mut state = self.0.lock().unwrap();
        state.apps.insert(id.into(), name.into());
        state.file_extensions.insert(
            id.into(),
            file_extensions.iter().map(|s| (*s).to_string()).collect(),
        );
        state.content_types.insert(
            id.into(),
            content_types.iter().map(|s| (*s).to_string()).collect(),
        );
    }

    pub fn opened_files(&self) -> Vec<IncomingFile> {
        self.0.lock().unwrap().opened_files.clone()
    }

    pub fn inputs(&self) -> Vec<InputEvent> {
        self.0.lock().unwrap().input.clone()
    }

    pub fn take_resets(&self) -> Vec<InputState> {
        std::mem::take(&mut self.0.lock().unwrap().resets)
    }

    pub fn set_local_input(&self, active: bool) {
        self.0.lock().unwrap().local_input = active;
    }

    pub fn set_input_target_unavailable(&self, unavailable: bool) {
        self.0.lock().unwrap().input_target_unavailable = unavailable;
    }

    pub fn latest_video_stats(&self) -> Option<VideoSendStats> {
        self.0.lock().unwrap().video_stats.clone()
    }

    pub fn set_image(&self, window: u64, image: Image) {
        self.0.lock().unwrap().images.insert(window, image);
    }

    pub fn set_screen_recording_denied(&self, denied: bool) {
        self.0.lock().unwrap().screen_recording_denied = denied;
    }

    pub fn set_video_encoder(&self, encoder: Option<Arc<dyn HardwareEncoder>>) {
        self.0.lock().unwrap().video_encoder = encoder;
    }

    pub fn resize_window(&self, window: u64, width: u32, height: u32) {
        if let Some(bounds) = self
            .0
            .lock()
            .unwrap()
            .windows
            .get_mut(&window)
            .and_then(|entry| entry.window.bounds.as_mut())
        {
            bounds.width = width;
            bounds.height = height;
        }
    }

    pub fn set_window_hidden(&self, window: u64, hidden: bool) {
        let mut state = self.0.lock().unwrap();
        if hidden {
            state.hidden_windows.insert(window);
        } else {
            state.hidden_windows.remove(&window);
        }
    }
}

impl AppDiscovery for MockPlatform {
    fn wallpaper_preview(&self) -> Vec<u8> {
        self.0.lock().unwrap().wallpaper.clone()
    }

    fn apps(&self) -> Result<Vec<App>> {
        let state = self.0.lock().unwrap();
        Ok(state
            .apps
            .iter()
            .map(|(id, name)| App {
                app: Some(AppId { value: id.clone() }),
                name: name.clone(),
                icon_png: Vec::new(),
                file_extensions: state.file_extensions.get(id).cloned().unwrap_or_default(),
                content_types: state.content_types.get(id).cloned().unwrap_or_default(),
            })
            .collect())
    }
}

impl AppLauncher for MockPlatform {
    fn is_running(&self, instance: u64) -> bool {
        self.0.lock().unwrap().instances.contains_key(&instance)
    }

    fn launch(&self, app: &AppId) -> Result<LaunchResult> {
        use sra_protocol::{AppInstanceId, WindowId};
        let mut state = self.0.lock().unwrap();
        if state.screen_recording_denied {
            return Err(ScreenRecordingDenied.into());
        }
        let title = state.apps.get(&app.value).context("unknown app")?.clone();
        state.next += 1;
        let id = state.next;
        state.instances.insert(id, app.value.clone());
        state.windows.insert(
            id,
            ManagedWindow {
                app: app.clone(),
                window: Window {
                    window: Some(WindowId { value: id }),
                    instance: Some(AppInstanceId { value: id }),
                    parent: None,
                    title,
                    app: None,
                    can_quit: false,
                    bounds: Some(Rect {
                        x: 0,
                        y: 0,
                        width: 64,
                        height: 64,
                    }),
                },
            },
        );
        state
            .images
            .insert(id, Image::new(64, 64, vec![255; 64 * 64 * 4])?);
        Ok(LaunchResult {
            instance: id,
            new_instance: true,
            created_windows: BTreeSet::new(),
        })
    }

    fn activate(&self, instance: u64) -> Result<()> {
        let mut state = self.0.lock().unwrap();
        let window = state
            .windows
            .iter()
            .find(|(_, item)| item.window.instance.is_some_and(|id| id.value == instance))
            .map(|(&id, _)| id);
        state.active_window = window;
        Ok(())
    }

    fn terminate(&self, instance: u64) -> Result<()> {
        let mut state = self.0.lock().unwrap();
        let windows: BTreeSet<_> = state
            .windows
            .iter()
            .filter(|(_, item)| item.window.instance.is_some_and(|id| id.value == instance))
            .map(|(&id, _)| id)
            .collect();
        state.instances.remove(&instance);
        state.windows.retain(|id, _| !windows.contains(id));
        state.hidden_windows.retain(|id| !windows.contains(id));
        state.images.retain(|id, _| !windows.contains(id));
        Ok(())
    }

    fn quit_owned(&self, instance: u64, app: &AppId, _peer: &[u8; 32]) -> Result<bool> {
        if self.0.lock().unwrap().instances.get(&instance) != Some(&app.value) {
            return Ok(false);
        }
        self.terminate(instance)?;
        Ok(true)
    }
}

impl WindowManager for MockPlatform {
    fn video_send_stats(&self, stats: &VideoSendStats) {
        self.0.lock().unwrap().video_stats = Some(stats.clone());
    }

    fn windows(&self) -> Result<Vec<ManagedWindow>> {
        let state = self.0.lock().unwrap();
        Ok(state
            .windows
            .iter()
            .filter(|(id, _)| !state.hidden_windows.contains(id))
            .map(|(_, window)| window.clone())
            .collect())
    }

    fn focus(&self, window: u64) -> Result<()> {
        let mut state = self.0.lock().unwrap();
        ensure!(state.windows.contains_key(&window), "unknown window");
        state.active_window = Some(window);
        Ok(())
    }

    fn resize_for_peer(
        &self,
        window: u64,
        width: u32,
        height: u32,
        _peer: &[u8; 32],
    ) -> Result<Option<Rect>> {
        let mut state = self.0.lock().unwrap();
        let Some(bounds) = state
            .windows
            .get_mut(&window)
            .and_then(|entry| entry.window.bounds.as_mut())
        else {
            return Ok(None);
        };
        bounds.width = width;
        bounds.height = height;
        Ok(Some(*bounds))
    }
}

impl WindowCapture for MockPlatform {
    fn capture(&self, window: u64) -> Result<Option<Image>> {
        Ok(self.0.lock().unwrap().images.get(&window).cloned())
    }

    fn video_encoder(&self) -> Option<Arc<dyn HardwareEncoder>> {
        self.0.lock().unwrap().video_encoder.clone()
    }
}

impl InputInjector for MockPlatform {
    fn begin_input(&self, event: &InputEvent, _: &[u8; 32]) -> Option<PlatformReply<()>> {
        let ack = self.0.lock().unwrap().input_ack.take()?;
        let result = self.inject(event);
        Some(Box::pin(async move {
            result?;
            ack.await
        }))
    }

    fn inject(&self, event: &InputEvent) -> Result<()> {
        let mut state = self.0.lock().unwrap();
        if state.input_target_unavailable {
            return Err(InputTargetUnavailable(None).into());
        }
        if state.local_input {
            return Err(LocalInputActive.into());
        }
        state.input.push(event.clone());
        Ok(())
    }

    fn reset(&self, pressed: InputState) {
        self.0.lock().unwrap().resets.push(pressed);
    }
}

impl ClipboardProvider for MockPlatform {
    fn read(&self) -> Result<Option<ClipboardSync>> {
        Ok(self.0.lock().unwrap().clipboard.clone())
    }

    fn write(&self, content: &ClipboardSync) -> Result<()> {
        self.0.lock().unwrap().clipboard = Some(content.clone());
        Ok(())
    }
}

impl AudioCapture for MockPlatform {
    fn audio_blocks(&self, _peer: &[u8; 32], windows: &[u64]) -> Result<Vec<CapturedAudio>> {
        let mut state = self.0.lock().unwrap();
        Ok(state
            .audio
            .take()
            .filter(|(instance, _)| {
                windows.iter().any(|id| {
                    state
                        .windows
                        .get(id)
                        .and_then(|window| window.window.instance)
                        .is_some_and(|id| id.value == *instance)
                })
            })
            .map(|(instance, pcm)| CapturedAudio {
                instance,
                media_us: 1,
                pcm,
            })
            .into_iter()
            .collect())
    }
}

impl FileHandler for MockPlatform {
    fn open_file(&self, file: &IncomingFile, _peer: &[u8; 32]) -> Result<LaunchResult> {
        {
            let mut state = self.0.lock().unwrap();
            if state.screen_recording_denied {
                return Err(ScreenRecordingDenied.into());
            }
            ensure!(state.apps.contains_key(&file.app.value), "unknown app");
            state.opened_files.push(file.clone());
            if file.action == FileAction::DropOnWindow
                && let Some(window_id) = file.window
                && let Some(managed) = state.windows.get(&window_id)
                && let Some(instance) = managed.window.instance
            {
                return Ok(LaunchResult {
                    instance: instance.value,
                    new_instance: false,
                    created_windows: BTreeSet::new(),
                });
            }
        }
        self.launch(&file.app)
    }
}
impl PermissionManager for MockPlatform {
    fn capabilities(&self) -> Vec<Capability> {
        let mut capabilities = vec![
            Capability::Qoi,
            Capability::Lz4,
            Capability::Zstd,
            Capability::Input,
            Capability::Clipboard,
            Capability::Files,
            #[cfg(unix)]
            Capability::SharedDrive,
        ];
        if self.0.lock().unwrap().audio_supported {
            capabilities.push(Capability::Audio);
        }
        if self.0.lock().unwrap().video_encoder.is_some() {
            capabilities.push(Capability::HardwareVideo);
            capabilities.push(Capability::VideoDatagram);
        }
        capabilities
    }

    fn remote_input_allowed(&self) -> bool {
        true
    }

    fn local_input_active(&self) -> bool {
        self.0.lock().unwrap().local_input
    }
}
