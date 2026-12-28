use std::ffi::c_void;
use std::sync::Arc;

use anyhow::{Result, ensure};
use serde::Serialize;
use serde::de::DeserializeOwned;
use sra_graphics::{EncodedVideo, Image, VideoDecoder, VideoEncoder};
use sra_input::InputState;
use sra_platform_api::{
    AppDiscovery, AppLauncher, AudioCapture, CaptureUpdate, ClipboardChange, ClipboardProvider,
    FileHandler, IncomingFile, InputInjector, InputTargetUnavailable, LaunchResult,
    LocalInputActive, ManagedWindow, PermissionManager, ScreenRecordingDenied,
    VirtualDisplayUnavailable, WindowCapture, WindowManager,
};
use sra_protocol::{
    AUDIO_PCM_BYTES, App, AppId, Capability, ClipboardSync, InputEvent, VideoCodec, VideoFrame,
};

use crate::SraPlatformCallback;
use sra_platform_api::PlatformReply;
use std::sync::{
    LazyLock, Mutex,
    atomic::{AtomicUsize, Ordering},
};
use tokio::sync::oneshot;

// Deferred callbacks use opaque IDs, never a borrowed Vec address. Removing a
// cancelled ticket makes a late completion harmless even after session teardown.
type Completion = Box<dyn FnOnce(Result<&[u8]>) -> bool + Send>;
type Replies = std::collections::HashMap<usize, Completion>;
static REPLIES: LazyLock<Mutex<Replies>> = LazyLock::new(Default::default);
#[unsafe(no_mangle)]
pub extern "C" fn sra_platform_request_active(token: usize) -> bool {
    REPLIES.lock().unwrap().contains_key(&token)
}
struct Ticket(usize);
impl Drop for Ticket {
    fn drop(&mut self) {
        REPLIES.lock().unwrap().remove(&self.0);
    }
}
extern "C" fn complete(ctx: *mut c_void, bytes: *const u8, len: usize) -> i32 {
    let Some(tx) = REPLIES.lock().unwrap().remove(&(ctx as usize)) else {
        return -1;
    };
    let value = if len > 4096 * 2160 * 4 + 8 || bytes.is_null() && len != 0 {
        Err(anyhow::anyhow!("invalid platform reply"))
    } else if len == 0 {
        Ok(&[][..])
    } else {
        // The platform owns this buffer for the duration of this callback.
        Ok(unsafe { std::slice::from_raw_parts(bytes, len) })
    };
    if tx(value) { 0 } else { -1 }
}

#[derive(Clone, Copy)]
pub(crate) struct NativePlatform {
    callback: SraPlatformCallback,
    context: usize,
}

impl NativePlatform {
    pub(crate) fn new(callback: SraPlatformCallback, context: usize) -> Self {
        Self { callback, context }
    }

    fn begin(&self, operation: &str, input: &impl Serialize) -> PlatformReply<Vec<u8>> {
        let data = match serde_json::to_vec(input) {
            Ok(b) => b,
            Err(e) => return Box::pin(async move { Err(e.into()) }),
        };
        self.begin_bytes(operation, &data)
    }

    fn begin_bytes(&self, operation: &str, data: &[u8]) -> PlatformReply<Vec<u8>> {
        self.begin_parsed(operation, data, |bytes| Ok(bytes.to_vec()))
    }

    // Consume the borrowed callback buffer synchronously. Only the owned
    // payload crosses the oneshot, so capture headers never need a second copy.
    fn begin_parsed<T: Send + 'static>(
        &self,
        operation: &str,
        data: &[u8],
        parse: impl FnOnce(&[u8]) -> Result<T> + Send + 'static,
    ) -> PlatformReply<T> {
        static NEXT: AtomicUsize = AtomicUsize::new(1);
        let ticket = Ticket(NEXT.fetch_add(1, Ordering::Relaxed));
        let (tx, rx) = oneshot::channel();
        REPLIES.lock().unwrap().insert(
            ticket.0,
            Box::new(move |bytes| tx.send(bytes.and_then(parse)).is_ok()),
        );
        let result = (self.callback.unwrap())(
            self.context as *mut c_void,
            operation.as_ptr(),
            operation.len(),
            data.as_ptr(),
            data.len(),
            complete,
            ticket.0 as *mut c_void,
        );
        if result == 0 {
            complete(ticket.0 as *mut c_void, std::ptr::null(), 0);
        }
        Box::pin(async move {
            let _guard = ticket;
            ensure!(matches!(result, 0 | 1), "platform dispatch failed");
            tokio::time::timeout(std::time::Duration::from_secs(5), rx).await??
        })
    }

    fn request_bytes(&self, operation: &str, request: &[u8]) -> Result<Vec<u8>> {
        let mut response = Vec::new();
        let result = (self.callback.unwrap())(
            self.context as *mut c_void,
            operation.as_ptr(),
            operation.len(),
            request.as_ptr(),
            request.len(),
            reply,
            (&mut response as *mut Vec<u8>).cast(),
        );
        ensure!(
            result == 0,
            "platform callback failed: {operation} ({result})"
        );
        Ok(response)
    }

    fn request(&self, operation: &str, input: &impl Serialize) -> Result<Vec<u8>> {
        let request = serde_json::to_vec(input)?;
        self.request_bytes(operation, &request)
    }

    fn json<T: DeserializeOwned>(&self, operation: &str, input: &impl Serialize) -> Result<T> {
        Ok(serde_json::from_slice(&self.request(operation, input)?)?)
    }
}

impl VideoEncoder for NativePlatform {
    fn encode(&self, window: u64, image: &Image, force_keyframe: bool) -> Result<EncodedVideo> {
        let mut request = Vec::with_capacity(17 + image.rgba.len());
        request.extend_from_slice(&window.to_be_bytes());
        request.extend_from_slice(&image.width.to_be_bytes());
        request.extend_from_slice(&image.height.to_be_bytes());
        request.push(u8::from(force_keyframe));
        request.extend_from_slice(&image.rgba);
        let bytes = self.request_bytes("video_encode", &request)?;
        ensure!(bytes.len() > 2, "invalid encoded video response");
        let codec = VideoCodec::try_from(i32::from(bytes[0]))
            .ok()
            .filter(|codec| *codec != VideoCodec::Unspecified)
            .ok_or_else(|| anyhow::anyhow!("unsupported video codec: {}", bytes[0]))?;
        let keyframe = bytes[1] != 0;
        Ok(EncodedVideo {
            codec,
            keyframe,
            data: bytes[2..].to_vec(),
        })
    }

    fn reset(&self, window: u64) {
        let _ = self.request("video_reset", &window);
    }
}

pub(crate) struct NativeVideoDecoder(NativePlatform);

impl NativeVideoDecoder {
    pub(crate) fn new(callback: SraPlatformCallback, context: usize) -> Self {
        Self(NativePlatform::new(callback, context))
    }
}

impl VideoDecoder for NativeVideoDecoder {
    fn decode(&self, window: u64, width: u32, height: u32, video: &VideoFrame) -> Result<Image> {
        let mut request = Vec::with_capacity(18 + video.data.len());
        request.extend_from_slice(&window.to_be_bytes());
        request.extend_from_slice(&width.to_be_bytes());
        request.extend_from_slice(&height.to_be_bytes());
        request.push(video.codec as u8);
        request.push(u8::from(video.keyframe));
        request.extend_from_slice(&video.data);
        let bytes = self.0.request_bytes("video_decode", &request)?;
        ensure!(bytes.len() >= 8, "invalid decoded video RGBA header");
        let out_width = u32::from_be_bytes(bytes[..4].try_into().unwrap());
        let out_height = u32::from_be_bytes(bytes[4..8].try_into().unwrap());
        Image::new(out_width, out_height, bytes[8..].to_vec())
    }

    fn reset(&self, window: u64) {
        let _ = self.0.request("video_decode_reset", &window);
    }
}

extern "C" fn reply(context: *mut c_void, bytes: *const u8, len: usize) -> i32 {
    // The callback may only use the sink synchronously with the supplied context.
    if context.is_null() || bytes.is_null() || len > 4096 * 2160 * 4 + 8 {
        return -1;
    }
    let output = unsafe { &mut *context.cast::<Vec<u8>>() };
    output.clear();
    output.extend_from_slice(unsafe { std::slice::from_raw_parts(bytes, len) });
    0
}

fn parse_capture(bytes: &[u8], allow_video: bool) -> Result<CaptureUpdate> {
    if bytes.is_empty() {
        return Ok(CaptureUpdate::Unavailable);
    }
    if bytes == [0] {
        return Ok(CaptureUpdate::Unchanged);
    }
    // Raw RGBA headers start with big-endian u32 width <= 4096 (0x00001000), so byte 0 is always 0x00.
    // Prefix 0x01 marks a hardware-encoded full-window video frame:
    // [0x01][codec: u8][keyframe: u8][width: u32 BE][height: u32 BE][encode_us: u32 BE][media_us: u64 BE][annex_b...]
    if bytes[0] == 1 {
        ensure!(
            allow_video,
            "unexpected encoded video frame without video capability"
        );
        ensure!(bytes.len() > 23, "invalid platform encoded video header");
        let codec = VideoCodec::try_from(i32::from(bytes[1]))
            .ok()
            .filter(|codec| *codec != VideoCodec::Unspecified)
            .ok_or_else(|| anyhow::anyhow!("unsupported video codec: {}", bytes[1]))?;
        let keyframe = bytes[2] != 0;
        let width = u32::from_be_bytes(bytes[3..7].try_into().unwrap());
        let height = u32::from_be_bytes(bytes[7..11].try_into().unwrap());
        let encode_us = u32::from_be_bytes(bytes[11..15].try_into().unwrap());
        let media_us = u64::from_be_bytes(bytes[15..23].try_into().unwrap());
        return Ok(CaptureUpdate::Encoded {
            width,
            height,
            video: EncodedVideo {
                codec,
                keyframe,
                data: bytes[23..].to_vec(),
            },
            encode_us,
            media_us,
        });
    }
    ensure!(bytes.len() >= 8, "invalid platform RGBA image header");
    let width = u32::from_be_bytes(bytes[..4].try_into().unwrap());
    let height = u32::from_be_bytes(bytes[4..8].try_into().unwrap());
    Ok(CaptureUpdate::Frame(Image::new(
        width,
        height,
        bytes[8..].to_vec(),
    )?))
}

impl WindowCapture for NativePlatform {
    fn capture(&self, window: u64) -> Result<Option<Image>> {
        match self.capture_update(window, true)? {
            CaptureUpdate::Frame(image) => Ok(Some(image)),
            _ => Ok(None),
        }
    }

    fn capture_update(&self, window: u64, refresh: bool) -> Result<CaptureUpdate> {
        self.capture_update_with_video(window, refresh, false, 100)
    }

    fn capture_update_with_video(
        &self,
        window: u64,
        refresh: bool,
        allow_video: bool,
        bitrate_percent: u8,
    ) -> Result<CaptureUpdate> {
        let bytes = self.request(
            "capture",
            &serde_json::json!({
                "window": window,
                "refresh": refresh,
                "allow_video": allow_video,
                "bitrate_percent": bitrate_percent,
            }),
        )?;
        parse_capture(&bytes, allow_video)
    }

    fn begin_capture(
        &self,
        window: u64,
        refresh: bool,
        allow_video: bool,
        bitrate_percent: u8,
    ) -> Option<PlatformReply<CaptureUpdate>> {
        let request = serde_json::json!({"window":window,"refresh":refresh,"allow_video":allow_video,"bitrate_percent":bitrate_percent});
        Some(self.begin_parsed(
            "async_capture",
            request.to_string().as_bytes(),
            move |bytes| parse_capture(bytes, allow_video),
        ))
    }

    fn stop_capture(&self, window: u64) {
        let _ = self.request("stop_capture", &window);
    }

    fn video_encoder(&self) -> Option<Arc<dyn VideoEncoder>> {
        self.capabilities()
            .contains(&Capability::HardwareVideo)
            .then(|| Arc::new(*self) as Arc<dyn VideoEncoder>)
    }
}

impl WindowManager for NativePlatform {
    fn windows(&self) -> Result<Vec<ManagedWindow>> {
        self.json("windows", &())
    }

    fn focus(&self, window: u64) -> Result<()> {
        self.request("focus", &window).map(|_| ())
    }

    fn resize_for_peer(
        &self,
        window: u64,
        width: u32,
        height: u32,
        peer: &[u8; 32],
    ) -> Result<Option<sra_protocol::Rect>> {
        self.json(
            "resize_window",
            &serde_json::json!({
                "window": window, "width": width, "height": height, "peer": hex::encode(peer),
            }),
        )
    }

    fn video_send_stats(&self, stats: &sra_platform_api::VideoSendStats) {
        let _ = self.request("video_send_stats", stats);
    }

    fn window_stage(&self, stage: &'static str, window: u64) {
        let _ = self.request("window_stage", &(stage, window));
    }

    fn set_client_display(&self, width: u32, height: u32, scale: u32) {
        let _ = self.request(
            "client_display",
            &serde_json::json!({ "width": width, "height": height, "scale": scale }),
        );
    }
}

impl AppDiscovery for NativePlatform {
    fn apps(&self) -> Result<Vec<App>> {
        self.json("apps", &())
    }

    fn host_model(&self) -> Option<String> {
        self.json("host_model", &()).ok()
    }

    fn wallpaper_preview(&self) -> Vec<u8> {
        self.request("wallpaper_preview", &()).unwrap_or_default()
    }

    fn tailscale_ipv4(&self) -> Option<String> {
        self.json("tailscale_ipv4", &()).ok()
    }
}

impl AppLauncher for NativePlatform {
    fn is_running(&self, instance: u64) -> bool {
        self.json("is_running", &instance).unwrap_or(true)
    }

    fn launch(&self, app: &AppId) -> Result<LaunchResult> {
        let _ = app;
        anyhow::bail!("native launch requires an authenticated peer")
    }

    fn launch_for_peer(&self, app: &AppId, peer: &[u8; 32]) -> Result<LaunchResult> {
        let bytes = self.request(
            "launch",
            &serde_json::json!({
                "value": app.value,
                "peer": hex::encode(peer),
            }),
        )?;
        translate_launch_response(&bytes)
    }

    fn activate(&self, instance: u64) -> Result<()> {
        self.request("activate", &instance).map(|_| ())
    }

    fn terminate(&self, instance: u64) -> Result<()> {
        self.request("terminate", &instance).map(|_| ())
    }

    fn quit_owned(&self, instance: u64, app: &AppId, peer: &[u8; 32]) -> Result<bool> {
        self.json(
            "quit_owned",
            &serde_json::json!({
                "instance": instance, "app": app.value, "peer": hex::encode(peer),
            }),
        )
    }
}

impl InputInjector for NativePlatform {
    fn begin_input(&self, event: &InputEvent, peer: &[u8; 32]) -> Option<PlatformReply<()>> {
        let reply = if event.requires_window_context() {
            self.begin(
                "async_window_context_input",
                &serde_json::json!({"input":event,"peer":hex::encode(peer)}),
            )
        } else {
            self.begin("async_input", event)
        };
        Some(Box::pin(
            async move { translate_input_response(reply.await?) },
        ))
    }
    fn begin_window_context(
        &self,
        window: u64,
        peer: &[u8; 32],
    ) -> PlatformReply<Option<sra_protocol::WindowContext>> {
        let reply = self.begin(
            "async_window_context",
            &serde_json::json!({"window":window,"peer":hex::encode(peer)}),
        );
        Box::pin(async move { Ok(serde_json::from_slice(&reply.await?)?) })
    }

    fn window_context(
        &self,
        window: u64,
        peer: &[u8; 32],
    ) -> Result<Option<sra_protocol::WindowContext>> {
        self.json(
            "window_context",
            &serde_json::json!({ "window": window, "peer": hex::encode(peer) }),
        )
    }

    fn inject_for_peer(&self, event: &InputEvent, peer: &[u8; 32]) -> Result<()> {
        if !event.requires_window_context() {
            return self.inject(event);
        }
        translate_input_response(self.request(
            "window_context_input",
            &serde_json::json!({ "input": event, "peer": hex::encode(peer) }),
        )?)
    }

    fn inject(&self, event: &InputEvent) -> Result<()> {
        translate_input_response(self.request("input", event)?)
    }

    fn reset(&self, pressed: InputState) {
        let _ = self.request("reset_input", &pressed);
    }
}

fn translate_input_response(response: Vec<u8>) -> Result<()> {
    if response == br#""input_target_unavailable""# {
        return Err(InputTargetUnavailable(None).into());
    }
    for (encoded, reason) in [
        (b"no_ax_window".as_slice(), "no_ax_window"),
        (b"held_input", "held_input"),
        (b"not_focused", "not_focused"),
        (b"focus_not_confirmed", "focus_not_confirmed"),
        (b"menu_recheck", "menu_recheck"),
        (b"text_recheck", "text_recheck"),
    ] {
        if response
            .strip_prefix(b"\"input_target_unavailable:")
            .and_then(|rest| rest.strip_suffix(b"\""))
            == Some(encoded)
        {
            return Err(InputTargetUnavailable(Some(reason)).into());
        }
    }
    if response == br#""local_input_active""# {
        return Err(LocalInputActive.into());
    }
    Ok(())
}

fn parse_clipboard(mut bytes: Vec<u8>) -> Result<ClipboardChange> {
    if bytes.is_empty() {
        return Ok(ClipboardChange::Unchanged);
    }
    ensure!(
        (8..=1_048_584).contains(&bytes.len()),
        "invalid clipboard response"
    );
    let cursor = Some(u64::from_be_bytes(bytes[..8].try_into().unwrap()));
    bytes.drain(..8);
    let content = (!bytes.is_empty()).then(|| ClipboardSync {
        mime: "text/plain".into(),
        data: bytes,
    });
    Ok(ClipboardChange::Updated { cursor, content })
}

impl ClipboardProvider for NativePlatform {
    fn read(&self) -> Result<Option<ClipboardSync>> {
        match parse_clipboard(self.request_bytes("read_clipboard_utf8", &u64::MAX.to_be_bytes())?)?
        {
            ClipboardChange::Unchanged => Ok(None),
            ClipboardChange::Updated { content, .. } => Ok(content),
        }
    }

    fn begin_clipboard_read(&self, cursor: Option<u64>) -> PlatformReply<ClipboardChange> {
        let reply = self.begin_bytes(
            "async_read_clipboard_utf8",
            &cursor.unwrap_or(u64::MAX).to_be_bytes(),
        );
        Box::pin(async move { parse_clipboard(reply.await?) })
    }

    fn begin_clipboard_write(&self, content: &ClipboardSync) -> PlatformReply<()> {
        if content.mime != "text/plain" || content.data.len() > 1_048_576 {
            return Box::pin(async { anyhow::bail!("invalid clipboard") });
        }
        let reply = self.begin_bytes("async_write_clipboard_utf8", &content.data);
        Box::pin(async move { reply.await.map(|_| ()) })
    }

    fn write(&self, content: &ClipboardSync) -> Result<()> {
        ensure!(
            content.mime == "text/plain" && content.data.len() <= 1_048_576,
            "invalid clipboard"
        );
        self.request_bytes("write_clipboard_utf8", &content.data)
            .map(|_| ())
    }
}

impl AudioCapture for NativePlatform {
    fn audio_blocks(
        &self,
        peer: &[u8; 32],
        windows: &[u64],
    ) -> Result<Vec<sra_platform_api::CapturedAudio>> {
        let bytes = self.request(
            "audio",
            &serde_json::json!({
                "peer": hex::encode(peer),
                "windows": windows,
            }),
        )?;
        parse_audio(bytes)
    }
    fn begin_audio(
        &self,
        peer: &[u8; 32],
        windows: &[u64],
    ) -> Option<PlatformReply<Vec<sra_platform_api::CapturedAudio>>> {
        let reply = self.begin(
            "async_audio",
            &serde_json::json!({"peer":hex::encode(peer),"windows":windows}),
        );
        Some(Box::pin(async move { parse_audio(reply.await?) }))
    }
}
fn parse_audio(bytes: Vec<u8>) -> Result<Vec<sra_platform_api::CapturedAudio>> {
    let size = 16 + AUDIO_PCM_BYTES;
    ensure!(
        bytes.len().is_multiple_of(size) && bytes.len() <= size * 24,
        "invalid audio blocks"
    );
    Ok(bytes
        .chunks_exact(size)
        .map(|block| sra_platform_api::CapturedAudio {
            instance: u64::from_le_bytes(block[..8].try_into().unwrap()),
            media_us: u64::from_le_bytes(block[8..16].try_into().unwrap()),
            pcm: block[16..].to_vec(),
        })
        .collect())
}

impl FileHandler for NativePlatform {
    fn open_file(&self, file: &IncomingFile, peer: &[u8; 32]) -> Result<LaunchResult> {
        let bytes = self.request(
            "open_file",
            &serde_json::json!({
                "transfer_id": file.transfer_id,
                "name": file.name,
                "path": file.path,
                "app": file.app.value,
                "window": file.window,
                "drop_x": file.drop_x,
                "drop_y": file.drop_y,
                "action": file.action,
                "peer": hex::encode(peer),
            }),
        )?;
        translate_launch_response(&bytes)
    }
}

fn translate_launch_response(bytes: &[u8]) -> Result<LaunchResult> {
    match bytes {
        br#""screen_recording_denied""# => Err(ScreenRecordingDenied.into()),
        br#""existing_window_access_required""# => {
            Err(sra_platform_api::ExistingWindowAccessRequired.into())
        }
        br#""virtual_display_unavailable""# => Err(VirtualDisplayUnavailable::Creation.into()),
        br#""virtual_display_accessibility_denied""# => {
            Err(VirtualDisplayUnavailable::Accessibility.into())
        }
        _ => Ok(serde_json::from_slice(bytes)?),
    }
}

impl PermissionManager for NativePlatform {
    fn begin_input_permission(&self) -> Option<PlatformReply<bool>> {
        let reply = self.begin("async_remote_input_allowed", &());
        Some(Box::pin(async move { Ok(reply.await? == b"true") }))
    }
    fn capabilities(&self) -> Vec<Capability> {
        self.json("capabilities", &()).unwrap_or_default()
    }

    fn remote_input_allowed(&self) -> bool {
        self.json("remote_input_allowed", &()).unwrap_or(false)
    }

    fn local_input_active(&self) -> bool {
        self.json("local_input_active", &()).unwrap_or(false)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn clipboard_changes_distinguish_empty_unchanged_and_large_text() {
        assert!(matches!(
            parse_clipboard(vec![]).unwrap(),
            ClipboardChange::Unchanged
        ));
        let mut bytes = 17_u64.to_be_bytes().to_vec();
        assert!(matches!(
            parse_clipboard(bytes.clone()).unwrap(),
            ClipboardChange::Updated {
                cursor: Some(17),
                content: None
            }
        ));
        bytes.resize(8 + 1_048_576, b'x');
        let ClipboardChange::Updated {
            content: Some(text),
            ..
        } = parse_clipboard(bytes.clone()).unwrap()
        else {
            panic!()
        };
        assert_eq!(text.data.len(), 1_048_576);
        bytes.push(1);
        assert!(parse_clipboard(bytes).is_err());
    }

    #[test]
    fn deferred_reply_cannot_write_after_cancellation() {
        extern "C" fn defer(
            ctx: *mut c_void,
            _op: *const u8,
            _n: usize,
            _data: *const u8,
            _size: usize,
            _reply: crate::SraReply,
            ticket: *mut c_void,
        ) -> i32 {
            unsafe {
                *ctx.cast::<usize>() = ticket as usize;
            }
            1
        }
        let mut id = 0usize;
        let platform = NativePlatform::new(Some(defer), std::ptr::addr_of_mut!(id) as usize);
        let pending = platform.begin("async_capture", &());
        assert!(sra_platform_request_active(id));
        drop(pending);
        assert!(!sra_platform_request_active(id));
        assert_eq!(complete(id as *mut c_void, std::ptr::null(), 0), -1);
    }
    #[tokio::test]
    async fn deferred_response_delivers_data_once() {
        extern "C" fn defer(
            _: *mut c_void,
            _op: *const u8,
            _n: usize,
            _data: *const u8,
            _size: usize,
            reply: crate::SraReply,
            ticket: *mut c_void,
        ) -> i32 {
            let token = ticket as usize;
            tokio::spawn(async move {
                tokio::task::yield_now().await;
                assert_eq!(reply(token as *mut c_void, b"true".as_ptr(), 4), 0);
                assert_eq!(reply(token as *mut c_void, b"true".as_ptr(), 4), -1);
            });
            1
        }
        let platform = NativePlatform::new(Some(defer), 0);
        assert!(platform.begin_input_permission().unwrap().await.unwrap());
    }

    #[test]
    fn preserves_virtual_display_launch_rejections() {
        for (response, reason) in [
            (
                br#""virtual_display_unavailable""#.as_slice(),
                "virtual_display_unavailable",
            ),
            (
                br#""virtual_display_accessibility_denied""#.as_slice(),
                "virtual_display_accessibility_denied",
            ),
        ] {
            let error = translate_launch_response(response).unwrap_err();
            assert_eq!(
                error
                    .downcast_ref::<VirtualDisplayUnavailable>()
                    .unwrap()
                    .reason(),
                reason
            );
        }
    }

    #[test]
    fn preserves_window_handoff_and_existing_window_denial() {
        let launch = translate_launch_response(
            br#"{"instance":12,"new_instance":false,"created_windows":[51539607557]}"#,
        )
        .unwrap();
        assert!(!launch.new_instance);
        assert_eq!(
            launch.created_windows.into_iter().collect::<Vec<_>>(),
            [51539607557]
        );
        assert!(
            translate_launch_response(br#""existing_window_access_required""#)
                .unwrap_err()
                .is::<sra_platform_api::ExistingWindowAccessRequired>()
        );
    }

    #[test]
    fn preserves_only_known_input_rejection_categories() {
        let error =
            translate_input_response(br#""input_target_unavailable:no_ax_window""#.to_vec())
                .unwrap_err();
        assert_eq!(
            error.downcast_ref::<InputTargetUnavailable>().unwrap().0,
            Some("no_ax_window")
        );
        let legacy =
            translate_input_response(br#""input_target_unavailable""#.to_vec()).unwrap_err();
        assert_eq!(
            legacy.downcast_ref::<InputTargetUnavailable>().unwrap().0,
            None
        );
    }
}
