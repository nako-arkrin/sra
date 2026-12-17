mod scroll;

use std::time::{Duration, Instant};

use anyhow::{Context, Result, ensure};
use sra_protocol::{Compression, FrameUpdate, ScrollRect, Tile, VideoCodec, VideoFrame};

pub(crate) const TILE: u32 = 64;
const MAX_PIXELS: usize = 4096 * 2160;
const MAX_SCROLL_COPIES: usize = 8;
const VIDEO_ENTER_RATIO: f32 = 0.25;
const VIDEO_STAY_RATIO: f32 = 0.15;
const VIDEO_MIN_TILES: usize = 4;
const VIDEO_ENTER_STREAK: u32 = 3;
const ADAPTIVE_SAMPLE_INTERVAL: Duration = Duration::from_millis(100);
const VIDEO_ENTER_DURATION: Duration = Duration::from_millis(200);
const RECOVERY_QUIET_DURATION: Duration = Duration::from_millis(200);

type VideoRect = (u32, u32, u32, u32);

#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct Image {
    pub width: u32,
    pub height: u32,
    pub rgba: Vec<u8>,
}

fn image_len(width: u32, height: u32) -> Result<usize> {
    let pixels = u64::from(width) * u64::from(height);
    ensure!(
        pixels > 0 && pixels <= MAX_PIXELS as u64,
        "invalid image dimensions"
    );
    Ok(pixels as usize * 4)
}

impl Image {
    pub fn new(width: u32, height: u32, rgba: Vec<u8>) -> Result<Self> {
        ensure!(
            image_len(width, height)? == rgba.len(),
            "invalid pixel buffer"
        );
        Ok(Self {
            width,
            height,
            rgba,
        })
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum QualityMode {
    #[default]
    Lossless,
    Scroll,
    Video,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct EncodedVideo {
    pub codec: VideoCodec,
    pub keyframe: bool,
    pub data: Vec<u8>,
}

pub trait VideoEncoder: Send + Sync {
    fn encode(&self, window: u64, image: &Image, force_keyframe: bool) -> Result<EncodedVideo>;
    fn reset(&self, _window: u64) {}
}

pub trait VideoDecoder: Send + Sync {
    fn decode(&self, window: u64, width: u32, height: u32, video: &VideoFrame) -> Result<Image>;
    fn reset(&self, _window: u64) {}
}

fn tile_pixels(image: &Image, x: u32, y: u32, width: u32, height: u32) -> Vec<u8> {
    let mut bytes = Vec::with_capacity((width * height * 4) as usize);
    let stride = image.width as usize * 4;
    let count = width as usize * 4;
    for row in y..y + height {
        let start = row as usize * stride + x as usize * 4;
        bytes.extend_from_slice(&image.rgba[start..start + count]);
    }
    bytes
}

fn tile_differs(
    previous: &Image,
    current: &Image,
    x: u32,
    y: u32,
    width: u32,
    height: u32,
) -> bool {
    let stride = current.width as usize * 4;
    let count = width as usize * 4;
    for row in y..y + height {
        let start = row as usize * stride + x as usize * 4;
        if current.rgba[start..start + count] != previous.rgba[start..start + count] {
            return true;
        }
    }
    false
}

fn encode_tile(
    image: &Image,
    x: u32,
    y: u32,
    width: u32,
    height: u32,
    compression: Compression,
) -> Result<Tile> {
    let pixels = tile_pixels(image, x, y, width, height);
    let qoi = qoi::encode_to_vec(&pixels, width, height)?;
    let packed = match compression {
        Compression::None => Vec::new(),
        Compression::Lz4Block => lz4_flex::block::compress(&qoi),
        Compression::Zstandard => zstd::bulk::compress(&qoi, 1)?,
    };
    let qoi_size = qoi.len() as u32;
    let (qoi, compression) = if compression != Compression::None && packed.len() < qoi.len() {
        (packed, compression)
    } else {
        (qoi, Compression::None)
    };
    Ok(Tile {
        x,
        y,
        width,
        height,
        qoi,
        compression: compression as i32,
        qoi_size,
    })
}

fn encode_all_tiles(image: &Image, compression: Compression) -> Result<Vec<Tile>> {
    let mut tiles = Vec::new();
    for y in (0..image.height).step_by(TILE as usize) {
        for x in (0..image.width).step_by(TILE as usize) {
            let width = TILE.min(image.width - x);
            let height = TILE.min(image.height - y);
            tiles.push(encode_tile(image, x, y, width, height, compression)?);
        }
    }
    Ok(tiles)
}

/// Classify whether a single tile looks like crisp text or flat UI (which must stay lossless)
/// rather than continuous-tone video or rich animation.
fn tile_is_text_like(image: &Image, tx: u32, ty: u32, tw: u32, th: u32) -> bool {
    let stride = image.width as usize * 4;
    let mut palette = [0u32; 25];
    let mut unique = 0usize;
    let mut adjacent_pairs = 0u64;
    let mut flat_pairs = 0u64;
    let y_step = if th >= 16 { 2 } else { 1 };
    let x_step = if tw >= 16 { 2 } else { 1 };
    let mut y = ty;
    while y < ty + th {
        let row = y as usize * stride;
        let mut prev_color = None;
        let mut x = tx;
        while x < tx + tw {
            let idx = row + x as usize * 4;
            // Quantize to 5 bits per RGB channel so subpixel noise doesn't look like video,
            // while smooth video gradients still produce many distinct buckets.
            let r = u32::from(image.rgba[idx] >> 3);
            let g = u32::from(image.rgba[idx + 1] >> 3);
            let b = u32::from(image.rgba[idx + 2] >> 3);
            let color = (r << 10) | (g << 5) | b;
            if let Some(prev) = prev_color {
                adjacent_pairs += 1;
                if prev == color {
                    flat_pairs += 1;
                }
            }
            prev_color = Some(color);
            if unique < palette.len() && !palette[..unique].contains(&color) {
                palette[unique] = color;
                unique += 1;
            }
            x += x_step;
        }
        y += y_step;
    }

    let flat_ratio = if adjacent_pairs == 0 {
        1.0
    } else {
        flat_pairs as f32 / adjacent_pairs as f32
    };
    unique < palette.len() || flat_ratio >= 0.55
}

fn rect_contains_tile(rect: VideoRect, x: u32, y: u32) -> bool {
    x >= rect.0 && x < rect.0 + rect.2 && y >= rect.1 && y < rect.1 + rect.3
}

/// Detect a clean, tile-aligned rectangular video region inside `image`.
/// Returns `None` (preferring lossless QOI) whenever the dynamic non-text tiles cannot be
/// reliably partitioned without touching static or dynamic text/UI tiles.
fn detect_video_region(
    image: &Image,
    dirty_coords: &[(u32, u32, u32, u32)],
    total_tiles: usize,
    min_ratio: f32,
) -> Option<VideoRect> {
    let mut video_count = 0usize;
    let mut min_x = u32::MAX;
    let mut min_y = u32::MAX;
    let mut max_x = 0u32;
    let mut max_y = 0u32;

    for &(tx, ty, tw, th) in dirty_coords {
        if !tile_is_text_like(image, tx, ty, tw, th) {
            video_count += 1;
            min_x = min_x.min(tx);
            min_y = min_y.min(ty);
            max_x = max_x.max(tx + tw);
            max_y = max_y.max(ty + th);
        }
    }

    if video_count < VIDEO_MIN_TILES || (video_count as f32 / total_tiles as f32) < min_ratio {
        return None;
    }

    let width = max_x - min_x;
    let height = max_y - min_y;
    if width < TILE || height < TILE || !width.is_multiple_of(2) || !height.is_multiple_of(2) {
        return None;
    }

    let bbox_cols = width.div_ceil(TILE) as usize;
    let bbox_rows = height.div_ceil(TILE) as usize;
    let bbox_tiles = bbox_cols * bbox_rows;
    // Reject sparse or disconnected motion whose bounding box spans non-video space.
    if video_count * 5 < bbox_tiles * 4 {
        return None;
    }

    // Require every tile inside the candidate rectangle — including unchanged static tiles —
    // to be non-text-like so static captions, controls, or overlaid text never enter lossy video.
    for y in (min_y..max_y).step_by(TILE as usize) {
        for x in (min_x..max_x).step_by(TILE as usize) {
            let tw = TILE.min(max_x - x);
            let th = TILE.min(max_y - y);
            if tile_is_text_like(image, x, y, tw, th) {
                return None;
            }
        }
    }

    Some((min_x, min_y, width, height))
}

fn crop_image(image: &Image, rect: VideoRect) -> Image {
    let (x, y, width, height) = rect;
    let rgba = tile_pixels(image, x, y, width, height);
    Image {
        width,
        height,
        rgba,
    }
}

fn blit_image(target: &mut Image, source: &Image, x: u32, y: u32) {
    let target_stride = target.width as usize * 4;
    let source_stride = source.width as usize * 4;
    for row in 0..source.height {
        let dst = (y + row) as usize * target_stride + x as usize * 4;
        let src = row as usize * source_stride;
        target.rgba[dst..dst + source_stride]
            .copy_from_slice(&source.rgba[src..src + source_stride]);
    }
}

fn encode_rect_and_extra_tiles(
    image: &Image,
    rect: VideoRect,
    extra_dirty: &[(u32, u32, u32, u32)],
    compression: Compression,
) -> Result<Vec<Tile>> {
    let mut tiles = Vec::new();
    for y in (rect.1..rect.1 + rect.3).step_by(TILE as usize) {
        for x in (rect.0..rect.0 + rect.2).step_by(TILE as usize) {
            let tw = TILE.min(rect.0 + rect.2 - x);
            let th = TILE.min(rect.1 + rect.3 - y);
            tiles.push(encode_tile(image, x, y, tw, th, compression)?);
        }
    }
    for &(x, y, w, h) in extra_dirty {
        if !rect_contains_tile(rect, x, y) {
            tiles.push(encode_tile(image, x, y, w, h, compression)?);
        }
    }
    Ok(tiles)
}

#[derive(Default)]
pub struct Encoder {
    previous: Option<Image>,
    number: u64,
    mode: QualityMode,
    dynamic_streak: u32,
    dynamic_span: Duration,
    quiet_span: Duration,
    last_sample: Option<Instant>,
    lossy_region: Option<VideoRect>,
    active_video_rect: Option<VideoRect>,
    force_video_keyframe: bool,
}

impl Encoder {
    pub fn resync(&mut self) {
        self.previous = None;
        self.mode = QualityMode::Lossless;
        self.dynamic_streak = 0;
        self.dynamic_span = Duration::ZERO;
        self.quiet_span = Duration::ZERO;
        self.last_sample = None;
        self.lossy_region = None;
        self.active_video_rect = None;
        self.force_video_keyframe = true;
    }

    pub fn mode(&self) -> QualityMode {
        self.mode
    }

    pub fn needs_lossless_recovery(&self) -> bool {
        self.lossy_region.is_some()
    }

    pub fn active_video_rect(&self) -> Option<(u32, u32, u32, u32)> {
        self.active_video_rect
    }

    pub fn update(
        &mut self,
        image: Image,
        compression: Compression,
    ) -> Result<Option<FrameUpdate>> {
        self.update_adaptive(0, image, compression, None)
    }

    /// Update using the nominal 100 ms sampling interval.
    pub fn update_adaptive(
        &mut self,
        window: u64,
        image: Image,
        compression: Compression,
        video: Option<&dyn VideoEncoder>,
    ) -> Result<Option<FrameUpdate>> {
        self.update_with_elapsed(window, image, compression, video, ADAPTIVE_SAMPLE_INTERVAL)
    }

    pub fn update_adaptive_at(
        &mut self,
        window: u64,
        image: Image,
        compression: Compression,
        video: Option<&dyn VideoEncoder>,
        now: Instant,
    ) -> Result<Option<FrameUpdate>> {
        let elapsed = self
            .last_sample
            .replace(now)
            .map_or(Duration::ZERO, |last| now.saturating_duration_since(last));
        self.update_with_elapsed(window, image, compression, video, elapsed)
    }

    fn update_with_elapsed(
        &mut self,
        window: u64,
        image: Image,
        compression: Compression,
        video: Option<&dyn VideoEncoder>,
        elapsed: Duration,
    ) -> Result<Option<FrameUpdate>> {
        ensure!(
            image_len(image.width, image.height)? == image.rgba.len(),
            "invalid pixel buffer"
        );
        let same_size_previous = self
            .previous
            .as_ref()
            .filter(|old| old.width == image.width && old.height == image.height);

        let Some(previous) = same_size_previous else {
            if let Some(encoder) = video {
                encoder.reset(window);
            }
            self.mode = QualityMode::Lossless;
            self.dynamic_streak = 0;
            self.dynamic_span = Duration::ZERO;
            self.quiet_span = Duration::ZERO;
            self.lossy_region = None;
            self.active_video_rect = None;
            self.force_video_keyframe = true;
            let tiles = encode_all_tiles(&image, compression)?;
            let frame = self.finish_frame(&image, true, tiles, Vec::new(), None)?;
            self.previous = Some(image);
            return Ok(Some(frame));
        };

        let columns = image.width.div_ceil(TILE) as usize;
        let rows = image.height.div_ceil(TILE) as usize;
        let total_tiles = (columns * rows).max(1);

        let mut dirty_coords = Vec::new();
        for y in (0..image.height).step_by(TILE as usize) {
            for x in (0..image.width).step_by(TILE as usize) {
                let width = TILE.min(image.width - x);
                let height = TILE.min(image.height - y);
                if tile_differs(previous, &image, x, y, width, height) {
                    dirty_coords.push((x, y, width, height));
                }
            }
        }

        if self.dynamic_streak > 0 {
            self.dynamic_span += elapsed;
        }
        if dirty_coords.is_empty() {
            self.quiet_span += elapsed;
            if self.quiet_span >= ADAPTIVE_SAMPLE_INTERVAL {
                self.dynamic_streak = 0;
            }
            if let Some(lossy_rect) = self.lossy_region
                && self.quiet_span >= RECOVERY_QUIET_DURATION
            {
                let full_window = lossy_rect == (0, 0, image.width, image.height);
                let tiles = if full_window {
                    encode_all_tiles(&image, compression)?
                } else {
                    encode_rect_and_extra_tiles(&image, lossy_rect, &[], compression)?
                };
                self.mode = QualityMode::Lossless;
                self.lossy_region = None;
                self.active_video_rect = None;
                self.quiet_span = Duration::ZERO;
                self.force_video_keyframe = true;
                let frame = self.finish_frame(&image, full_window, tiles, Vec::new(), None)?;
                return Ok(Some(frame));
            }
            return Ok(None);
        }

        self.quiet_span = Duration::ZERO;

        // 1. Try scroll acceleration when we have a lossless baseline.
        if self.lossy_region.is_none()
            && let Some(copy) = scroll::detect_scroll(previous, &image, dirty_coords.len())
        {
            let mut tiles = Vec::new();
            for y in (0..image.height).step_by(TILE as usize) {
                for x in (0..image.width).step_by(TILE as usize) {
                    let width = TILE.min(image.width - x);
                    let height = TILE.min(image.height - y);
                    if scroll::tile_differs_with_copy(previous, &image, &copy, x, y, width, height)
                    {
                        tiles.push(encode_tile(&image, x, y, width, height, compression)?);
                    }
                }
            }
            self.dynamic_streak = 0;
            self.mode = QualityMode::Scroll;
            let frame = self.finish_frame(&image, false, tiles, vec![copy], None)?;
            self.previous = Some(image);
            return Ok(Some(frame));
        }

        // 2. Partition sustained non-text dynamic tiles into a clean video rectangle.
        // Whenever the window cannot be cleanly partitioned without touching text/UI tiles,
        // `detect_video_region` returns `None` and we stay on lossless QOI.
        let min_ratio = if self.mode == QualityMode::Video {
            VIDEO_STAY_RATIO
        } else {
            VIDEO_ENTER_RATIO
        };
        let candidate_rect =
            video.and_then(|_| detect_video_region(&image, &dirty_coords, total_tiles, min_ratio));
        let video_rect = if let Some(rect) = candidate_rect {
            if self.mode == QualityMode::Video {
                Some(rect)
            } else {
                if self.dynamic_streak == 0 {
                    self.dynamic_span = Duration::ZERO;
                }
                self.dynamic_streak = self.dynamic_streak.saturating_add(1);
                if self.dynamic_streak >= VIDEO_ENTER_STREAK
                    && self.dynamic_span >= VIDEO_ENTER_DURATION
                {
                    Some(rect)
                } else {
                    None
                }
            }
        } else {
            self.dynamic_streak = 0;
            None
        };

        if let Some(rect @ (vx, vy, vw, vh)) = video_rect
            && let Some(video_encoder) = video
        {
            let rect_changed = self.active_video_rect != Some(rect);
            if rect_changed && self.active_video_rect.is_some() {
                video_encoder.reset(window);
            }
            let force_keyframe =
                self.force_video_keyframe || self.mode != QualityMode::Video || rect_changed;
            let full_window = rect == (0, 0, image.width, image.height);
            let encoded = if full_window {
                video_encoder.encode(window, &image, force_keyframe)
            } else {
                let cropped = crop_image(&image, rect);
                video_encoder.encode(window, &cropped, force_keyframe)
            };
            if let Ok(encoded) = encoded
                && !encoded.data.is_empty()
                && encoded.codec != VideoCodec::Unspecified
            {
                let mut tiles = Vec::new();
                if let Some(old_rect) = self.lossy_region
                    && old_rect != rect
                {
                    for y in (old_rect.1..old_rect.1 + old_rect.3).step_by(TILE as usize) {
                        for x in (old_rect.0..old_rect.0 + old_rect.2).step_by(TILE as usize) {
                            if !rect_contains_tile(rect, x, y) {
                                let tw = TILE.min(old_rect.0 + old_rect.2 - x);
                                let th = TILE.min(old_rect.1 + old_rect.3 - y);
                                tiles.push(encode_tile(&image, x, y, tw, th, compression)?);
                            }
                        }
                    }
                }
                for &(x, y, w, h) in &dirty_coords {
                    let already_covered = self.lossy_region.is_some_and(|old_rect| {
                        old_rect != rect && rect_contains_tile(old_rect, x, y)
                    });
                    if !rect_contains_tile(rect, x, y) && !already_covered {
                        tiles.push(encode_tile(&image, x, y, w, h, compression)?);
                    }
                }

                self.mode = QualityMode::Video;
                self.lossy_region = Some(rect);
                self.active_video_rect = Some(rect);
                self.force_video_keyframe = false;
                let video_frame = VideoFrame {
                    codec: encoded.codec as i32,
                    keyframe: encoded.keyframe,
                    data: encoded.data,
                    x: vx,
                    y: vy,
                    width: vw,
                    height: vh,
                };
                let frame = self.finish_frame(
                    &image,
                    full_window && tiles.is_empty() && encoded.keyframe,
                    tiles,
                    Vec::new(),
                    Some(video_frame),
                )?;
                self.previous = Some(image);
                return Ok(Some(frame));
            }
        }

        // 3. Lossless path (either lossless recovery for the previously lossy region, or dirty tiles).
        let (full, tiles) = if let Some(lossy_rect) = self.lossy_region.take() {
            self.active_video_rect = None;
            self.force_video_keyframe = true;
            self.dynamic_streak = 0;
            if lossy_rect == (0, 0, image.width, image.height) {
                (true, encode_all_tiles(&image, compression)?)
            } else {
                (
                    false,
                    encode_rect_and_extra_tiles(&image, lossy_rect, &dirty_coords, compression)?,
                )
            }
        } else {
            let mut tiles = Vec::with_capacity(dirty_coords.len());
            for (x, y, width, height) in dirty_coords {
                tiles.push(encode_tile(&image, x, y, width, height, compression)?);
            }
            (false, tiles)
        };
        self.mode = QualityMode::Lossless;
        let frame = self.finish_frame(&image, full, tiles, Vec::new(), None)?;
        self.previous = Some(image);
        Ok(Some(frame))
    }

    pub fn next_encoded_video(
        &mut self,
        width: u32,
        height: u32,
        video: EncodedVideo,
    ) -> Result<FrameUpdate> {
        let _ = image_len(width, height)?;
        self.previous = None;
        self.mode = QualityMode::Video;
        self.lossy_region = None;
        self.active_video_rect = Some((0, 0, width, height));
        self.force_video_keyframe = false;
        self.number = self
            .number
            .checked_add(1)
            .context("frame number exhausted")?;
        let full = video.keyframe;
        Ok(FrameUpdate {
            number: self.number,
            width,
            height,
            full,
            tiles: Vec::new(),
            copies: Vec::new(),
            video: Some(VideoFrame {
                codec: video.codec as i32,
                keyframe: video.keyframe,
                data: video.data,
                x: 0,
                y: 0,
                width,
                height,
            }),
            ..FrameUpdate::default()
        })
    }

    fn finish_frame(
        &mut self,
        image: &Image,
        full: bool,
        tiles: Vec<Tile>,
        copies: Vec<ScrollRect>,
        video: Option<VideoFrame>,
    ) -> Result<FrameUpdate> {
        self.number = self
            .number
            .checked_add(1)
            .context("frame number exhausted")?;
        Ok(FrameUpdate {
            number: self.number,
            width: image.width,
            height: image.height,
            full,
            tiles,
            copies,
            video,
            ..FrameUpdate::default()
        })
    }
}

#[derive(Debug, PartialEq, Eq)]
pub enum FrameStatus {
    Applied,
    Stale,
    Resync,
}

#[derive(Default)]
pub struct Decoder {
    image: Option<Image>,
    number: u64,
    video_rect: Option<VideoRect>,
}

fn validate_video_rect(frame: &FrameUpdate, video: &VideoFrame) -> Result<VideoRect> {
    let rect = if video.x == 0 && video.y == 0 && video.width == 0 && video.height == 0 {
        (0, 0, frame.width, frame.height)
    } else {
        (video.x, video.y, video.width, video.height)
    };
    let (vx, vy, vw, vh) = rect;
    ensure!(
        vx < frame.width
            && vy < frame.height
            && vw > 0
            && vh > 0
            && vx % TILE == 0
            && vy % TILE == 0
            && vx.checked_add(vw).is_some_and(|end| end <= frame.width)
            && vy.checked_add(vh).is_some_and(|end| end <= frame.height)
            && (vw % TILE == 0 || vx + vw == frame.width)
            && (vh % TILE == 0 || vy + vh == frame.height),
        "invalid video region bounds"
    );
    Ok(rect)
}

fn apply_tiles(image: &mut Image, frame: &FrameUpdate) -> Result<()> {
    let columns = frame.width.div_ceil(TILE);
    let rows = frame.height.div_ceil(TILE);
    let mut seen = vec![false; (columns * rows) as usize];
    for tile in &frame.tiles {
        ensure!(
            tile.x < frame.width
                && tile.y < frame.height
                && tile.x % TILE == 0
                && tile.y % TILE == 0
                && tile.width == TILE.min(frame.width - tile.x)
                && tile.height == TILE.min(frame.height - tile.y),
            "invalid tile bounds"
        );
        let index = ((tile.y / TILE) * columns + tile.x / TILE) as usize;
        ensure!(!std::mem::replace(&mut seen[index], true), "duplicate tile");
        let qoi_size = tile.qoi_size as usize;
        ensure!(
            (22..=(tile.width * tile.height * 5 + 22) as usize).contains(&qoi_size),
            "invalid QOI size"
        );
        let data = match Compression::try_from(tile.compression)? {
            Compression::None => {
                ensure!(tile.qoi.len() == qoi_size, "incorrect QOI size");
                tile.qoi.clone()
            }
            Compression::Lz4Block => lz4_flex::block::decompress(&tile.qoi, qoi_size)?,
            Compression::Zstandard => zstd::bulk::decompress(&tile.qoi, qoi_size)?,
        };
        ensure!(data.len() == qoi_size, "incorrect expanded QOI size");
        let mut decoder = qoi::Decoder::new(&data)?.with_channels(qoi::Channels::Rgba);
        let header = decoder.header();
        ensure!(
            header.width == tile.width && header.height == tile.height,
            "QOI dimensions mismatch"
        );
        let pixels = decoder.decode_to_vec()?;
        for row in 0..tile.height {
            let target = (((tile.y + row) * frame.width + tile.x) * 4) as usize;
            let source = (row * tile.width * 4) as usize;
            let count = (tile.width * 4) as usize;
            image.rgba[target..target + count].copy_from_slice(&pixels[source..source + count]);
        }
    }
    ensure!(
        !frame.full || seen.iter().all(|tile| *tile),
        "incomplete full frame"
    );
    Ok(())
}

impl Decoder {
    pub fn image(&self) -> Option<&Image> {
        self.image.as_ref()
    }

    pub fn apply(&mut self, frame: &FrameUpdate) -> Result<FrameStatus> {
        self.apply_with_video(0, frame, None)
    }

    /// Validates sequence/contiguity for a full-window hardware-encoded video frame that will be
    /// decoded directly on the GPU without an RGBA CPU copy. Returns `Ok(None)` if the frame is
    /// not a full-window video-only update.
    pub fn accept_passthrough_video(&mut self, frame: &FrameUpdate) -> Result<Option<FrameStatus>> {
        let Some(video) = &frame.video else {
            return Ok(None);
        };
        if !frame.tiles.is_empty() {
            return Ok(None);
        }
        if frame.number <= self.number {
            return Ok(Some(FrameStatus::Stale));
        }
        let _ = image_len(frame.width, frame.height)?;
        ensure!(
            frame.copies.is_empty(),
            "video frame must not include scroll copies"
        );
        ensure!(
            !video.data.is_empty()
                && VideoCodec::try_from(video.codec)
                    .is_ok_and(|codec| codec != VideoCodec::Unspecified),
            "invalid video frame"
        );
        let rect = validate_video_rect(frame, video)?;
        if rect != (0, 0, frame.width, frame.height) {
            return Ok(None);
        }
        let contiguous =
            self.number.checked_add(1) == Some(frame.number) && self.video_rect == Some(rect);
        if !video.keyframe && !contiguous {
            return Ok(Some(FrameStatus::Resync));
        }
        self.image = None;
        self.number = frame.number;
        self.video_rect = Some(rect);
        Ok(Some(FrameStatus::Applied))
    }

    pub fn apply_with_video(
        &mut self,
        window: u64,
        frame: &FrameUpdate,
        video_decoder: Option<&dyn VideoDecoder>,
    ) -> Result<FrameStatus> {
        if frame.number <= self.number {
            return Ok(FrameStatus::Stale);
        }
        let size = image_len(frame.width, frame.height)?;

        if let Some(video) = &frame.video {
            ensure!(
                frame.copies.is_empty(),
                "video frame must not include scroll copies"
            );
            ensure!(
                !video.data.is_empty()
                    && VideoCodec::try_from(video.codec)
                        .is_ok_and(|codec| codec != VideoCodec::Unspecified),
                "invalid video frame"
            );
            let rect @ (vx, vy, vw, vh) = validate_video_rect(frame, video)?;
            let decoder = video_decoder.context("received video frame without a video decoder")?;
            let full_window_video =
                rect == (0, 0, frame.width, frame.height) && frame.tiles.is_empty();
            let contiguous_frame = self.number.checked_add(1) == Some(frame.number)
                && self
                    .image
                    .as_ref()
                    .is_some_and(|img| img.width == frame.width && img.height == frame.height);
            if !video.keyframe && !(contiguous_frame && self.video_rect == Some(rect)) {
                return Ok(FrameStatus::Resync);
            }
            if !full_window_video && !contiguous_frame {
                return Ok(FrameStatus::Resync);
            }
            let decoded = decoder.decode(window, vw, vh, video)?;
            let video_size = image_len(vw, vh)?;
            ensure!(
                decoded.width == vw && decoded.height == vh && decoded.rgba.len() == video_size,
                "decoded video dimensions mismatch"
            );
            if full_window_video {
                self.image = Some(decoded);
            } else {
                let mut next = self.image.as_ref().unwrap().clone();
                blit_image(&mut next, &decoded, vx, vy);
                if !frame.tiles.is_empty() {
                    apply_tiles(&mut next, frame)?;
                }
                self.image = Some(next);
            }
            self.number = frame.number;
            self.video_rect = Some(rect);
            return Ok(FrameStatus::Applied);
        }

        ensure!(
            frame.copies.len() <= MAX_SCROLL_COPIES,
            "too many scroll copies"
        );

        let mut image = if frame.full {
            ensure!(
                frame.copies.is_empty(),
                "full frame must not include scroll copies"
            );
            Image {
                width: frame.width,
                height: frame.height,
                rgba: vec![0; size],
            }
        } else if (self.video_rect.is_none() || frame.copies.is_empty())
            && let Some(previous) = self.image.as_ref().filter(|image| {
                self.number.checked_add(1) == Some(frame.number)
                    && image.width == frame.width
                    && image.height == frame.height
            })
        {
            let mut next = previous.clone();
            for copy in &frame.copies {
                scroll::apply_copy(previous, &mut next, copy)?;
            }
            next
        } else {
            return Ok(FrameStatus::Resync);
        };

        apply_tiles(&mut image, frame)?;
        self.image = Some(image);
        self.number = frame.number;
        self.video_rect = None;
        Ok(FrameStatus::Applied)
    }
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::{AtomicUsize, Ordering};

    use super::*;

    struct TestVideoCodec {
        encodes: AtomicUsize,
        fail: bool,
    }

    impl TestVideoCodec {
        fn new() -> Self {
            Self {
                encodes: AtomicUsize::new(0),
                fail: false,
            }
        }
    }

    impl VideoEncoder for TestVideoCodec {
        fn encode(
            &self,
            _window: u64,
            image: &Image,
            force_keyframe: bool,
        ) -> Result<EncodedVideo> {
            self.encodes.fetch_add(1, Ordering::Relaxed);
            ensure!(!self.fail, "simulated encoder failure");
            // Simulate slightly lossy codec by zeroing the LSB of R,G,B so recovery is observable.
            let lossy: Vec<u8> = image
                .rgba
                .as_chunks::<4>()
                .0
                .iter()
                .flat_map(|px| [px[0] & !1, px[1] & !1, px[2] & !1, px[3]])
                .collect();
            Ok(EncodedVideo {
                codec: VideoCodec::H264,
                keyframe: force_keyframe,
                data: lz4_flex::block::compress(&lossy),
            })
        }
    }

    impl VideoDecoder for TestVideoCodec {
        fn decode(
            &self,
            _window: u64,
            width: u32,
            height: u32,
            video: &VideoFrame,
        ) -> Result<Image> {
            let rgba = lz4_flex::block::decompress(&video.data, (width * height * 4) as usize)?;
            Image::new(width, height, rgba)
        }
    }

    fn text_document(width: u32, height: u32, scroll_offset: u32) -> Image {
        let mut rgba = vec![255u8; (width * height * 4) as usize];
        for y in 0..height {
            let doc_y = y + scroll_offset;
            // Fixed 32px header bar at the top
            if y < 32 {
                for x in 0..width {
                    let idx = ((y * width + x) * 4) as usize;
                    rgba[idx..idx + 4].copy_from_slice(&[240, 240, 244, 255]);
                }
                continue;
            }
            // Crisp text-like horizontal glyph strokes every 12 rows, unique per logical line
            let line = doc_y / 12;
            let row_in_line = doc_y % 12;
            if (2..8).contains(&row_in_line) {
                let seed = line.wrapping_mul(2654435761) ^ (row_in_line * 40503);
                let line_len = ((seed % (width - 64).max(1)) + 32).min(width - 16);
                for x in 16..line_len {
                    let glyph_bit = ((seed >> ((x / 3) % 24)) ^ (x * 7)) & 3 == 0;
                    if glyph_bit {
                        let idx = ((y * width + x) * 4) as usize;
                        rgba[idx..idx + 4].copy_from_slice(&[24, 28, 36, 255]);
                    }
                }
            }
        }
        Image::new(width, height, rgba).unwrap()
    }

    fn rich_video_frame(width: u32, height: u32, phase: u32) -> Image {
        let mut rgba = vec![0u8; (width * height * 4) as usize];
        for y in 0..height {
            for x in 0..width {
                let idx = ((y * width + x) * 4) as usize;
                let r =
                    ((x.wrapping_mul(5) + y.wrapping_mul(3) + phase.wrapping_mul(37)) % 256) as u8;
                let g = ((x.wrapping_mul(7) ^ y.wrapping_mul(11))
                    .wrapping_add(phase.wrapping_mul(53))
                    % 256) as u8;
                let b = ((x.wrapping_mul(13) + y.wrapping_mul(17) + phase.wrapping_mul(71)) % 256)
                    as u8;
                rgba[idx..idx + 4].copy_from_slice(&[r | 1, g | 1, b | 1, 255]);
            }
        }
        Image::new(width, height, rgba).unwrap()
    }

    #[test]
    fn dirty_tiles_gap_stale_and_resync() -> Result<()> {
        for compression in [
            Compression::None,
            Compression::Lz4Block,
            Compression::Zstandard,
        ] {
            let mut encoder = Encoder::default();
            let mut decoder = Decoder::default();
            let mut image = Image::new(65, 65, vec![0; 65 * 65 * 4])?;
            let full = encoder.update(image.clone(), compression)?.unwrap();
            assert_eq!(full.tiles.len(), 4);
            assert_eq!(decoder.apply(&full)?, FrameStatus::Applied);
            assert!(encoder.update(image.clone(), compression)?.is_none());
            image.rgba[0] = 1;
            let dirty = encoder.update(image.clone(), compression)?.unwrap();
            assert_eq!(dirty.tiles.len(), 1);
            image.rgba[0] = 2;
            assert_eq!(
                decoder.apply(&encoder.update(image.clone(), compression)?.unwrap())?,
                FrameStatus::Resync
            );
            assert_eq!(decoder.apply(&dirty)?, FrameStatus::Applied);
            assert_eq!(decoder.apply(&full)?, FrameStatus::Stale);
            encoder.resync();
            assert_eq!(
                decoder.apply(&encoder.update(image.clone(), compression)?.unwrap())?,
                FrameStatus::Applied
            );
            assert_eq!(decoder.image(), Some(&image));
        }
        Ok(())
    }

    #[test]
    fn vertical_scroll_with_fixed_header_reuses_pixels_losslessly() -> Result<()> {
        let mut encoder = Encoder::default();
        let mut decoder = Decoder::default();
        let first = text_document(320, 320, 0);
        let full = encoder
            .update(first.clone(), Compression::Lz4Block)?
            .unwrap();
        assert_eq!(decoder.apply(&full)?, FrameStatus::Applied);

        // Scroll down by an arbitrary non-tile-aligned offset (37px).
        let scrolled = text_document(320, 320, 37);
        let update = encoder
            .update(scrolled.clone(), Compression::Lz4Block)?
            .unwrap();
        assert_eq!(encoder.mode(), QualityMode::Scroll);
        assert_eq!(update.copies.len(), 1);
        assert_eq!(update.copies[0].dy, -37);
        assert!(update.video.is_none());
        // Total tiles is 5x5 = 25; with scroll reuse we should transmit far fewer than 20 tiles.
        assert!(
            update.tiles.len() <= 10,
            "expected scroll to reuse most tiles, got {} tiles",
            update.tiles.len()
        );
        assert_eq!(decoder.apply(&update)?, FrameStatus::Applied);
        assert_eq!(decoder.image(), Some(&scrolled));
        Ok(())
    }

    #[test]
    fn horizontal_scroll_reuses_pixels_losslessly() -> Result<()> {
        let width = 320;
        let height = 256;
        let make_wide = |offset: u32| -> Image {
            let mut rgba = vec![255u8; (width * height * 4) as usize];
            for y in 0..height {
                for x in 0..width {
                    let wx = x + offset;
                    let col = wx / 16;
                    let seed = col
                        .wrapping_mul(2654435761)
                        .wrapping_add(y.wrapping_mul(2246822519));
                    if (wx % 16) < 6 && ((seed >> 16) & 7) < 3 {
                        let idx = ((y * width + x) * 4) as usize;
                        rgba[idx..idx + 4].copy_from_slice(&[30, 40, 60, 255]);
                    }
                }
            }
            Image::new(width, height, rgba).unwrap()
        };

        let mut encoder = Encoder::default();
        let mut decoder = Decoder::default();
        let first = make_wide(0);
        let full = encoder.update(first, Compression::Lz4Block)?.unwrap();
        assert_eq!(decoder.apply(&full)?, FrameStatus::Applied);

        let shifted = make_wide(45);
        let update = encoder
            .update(shifted.clone(), Compression::Lz4Block)?
            .unwrap();
        assert_eq!(encoder.mode(), QualityMode::Scroll);
        assert_eq!(update.copies.len(), 1);
        assert_eq!(update.copies[0].dx, -45);
        assert!(update.tiles.len() <= 8);
        assert_eq!(decoder.apply(&update)?, FrameStatus::Applied);
        assert_eq!(decoder.image(), Some(&shifted));
        Ok(())
    }

    #[test]
    fn text_stays_lossless_even_under_repeated_full_changes() -> Result<()> {
        let codec = TestVideoCodec::new();
        let mut encoder = Encoder::default();
        let mut decoder = Decoder::default();
        let first = text_document(256, 256, 0);
        let full = encoder
            .update_adaptive(1, first, Compression::Lz4Block, Some(&codec))?
            .unwrap();
        assert_eq!(
            decoder.apply_with_video(1, &full, Some(&codec))?,
            FrameStatus::Applied
        );

        // Repeated completely different text pages (no scroll relation) must remain lossless.
        for page in 1..=5 {
            let doc = text_document(256, 256, page * 500);
            let frame = encoder
                .update_adaptive(1, doc.clone(), Compression::Lz4Block, Some(&codec))?
                .unwrap();
            assert!(
                frame.video.is_none(),
                "text page {page} must remain lossless"
            );
            assert_eq!(
                decoder.apply_with_video(1, &frame, Some(&codec))?,
                FrameStatus::Applied
            );
            assert_eq!(decoder.image(), Some(&doc));
        }
        assert_eq!(codec.encodes.load(Ordering::Relaxed), 0);
        Ok(())
    }

    #[test]
    fn dynamic_video_switches_to_hardware_and_recovers_losslessly() -> Result<()> {
        let codec = TestVideoCodec::new();
        let mut encoder = Encoder::default();
        let mut decoder = Decoder::default();

        let base = rich_video_frame(256, 256, 0);
        let full = encoder
            .update_adaptive(7, base, Compression::Lz4Block, Some(&codec))?
            .unwrap();
        assert!(full.video.is_none());
        assert_eq!(
            decoder.apply_with_video(7, &full, Some(&codec))?,
            FrameStatus::Applied
        );

        // First 2 dynamic frames stay lossless (single-frame burst protection).
        for phase in 1..=2 {
            let img = rich_video_frame(256, 256, phase);
            let frame = encoder
                .update_adaptive(7, img.clone(), Compression::Lz4Block, Some(&codec))?
                .unwrap();
            assert!(frame.video.is_none());
            assert_eq!(
                decoder.apply_with_video(7, &frame, Some(&codec))?,
                FrameStatus::Applied
            );
            assert_eq!(decoder.image(), Some(&img));
        }

        // 3rd consecutive dynamic frame switches to hardware video with a keyframe.
        let vid1 = rich_video_frame(256, 256, 3);
        let frame3 = encoder
            .update_adaptive(7, vid1.clone(), Compression::Lz4Block, Some(&codec))?
            .unwrap();
        assert_eq!(encoder.mode(), QualityMode::Video);
        assert!(encoder.needs_lossless_recovery());
        assert!(frame3.video.as_ref().is_some_and(|v| v.keyframe));
        assert_eq!(
            decoder.apply_with_video(7, &frame3, Some(&codec))?,
            FrameStatus::Applied
        );
        // Lossy video differs slightly from exact source.
        assert_ne!(decoder.image(), Some(&vid1));

        // 4th frame stays in video mode as a delta frame (non-keyframe).
        let vid2 = rich_video_frame(256, 256, 4);
        let frame4 = encoder
            .update_adaptive(7, vid2.clone(), Compression::Lz4Block, Some(&codec))?
            .unwrap();
        assert!(frame4.video.as_ref().is_some_and(|v| !v.keyframe));
        assert_eq!(
            decoder.apply_with_video(7, &frame4, Some(&codec))?,
            FrameStatus::Applied
        );

        // Video pauses: 1st quiet tick sends nothing, 2nd quiet tick sends lossless recovery!
        assert!(
            encoder
                .update_adaptive(7, vid2.clone(), Compression::Lz4Block, Some(&codec))?
                .is_none()
        );
        let recovery = encoder
            .update_adaptive(7, vid2.clone(), Compression::Lz4Block, Some(&codec))?
            .unwrap();
        assert!(recovery.full);
        assert!(recovery.video.is_none());
        assert_eq!(encoder.mode(), QualityMode::Lossless);
        assert!(!encoder.needs_lossless_recovery());
        assert_eq!(
            decoder.apply_with_video(7, &recovery, Some(&codec))?,
            FrameStatus::Applied
        );
        // After recovery, pixels are bit-exact lossless again!
        assert_eq!(decoder.image(), Some(&vid2));
        Ok(())
    }

    #[test]
    fn fast_captures_keep_the_video_entry_and_recovery_windows() -> Result<()> {
        let codec = TestVideoCodec::new();
        let mut encoder = Encoder::default();
        let start = Instant::now();
        let mut sample = |ms, image: &Image| {
            encoder.update_adaptive_at(
                1,
                image.clone(),
                Compression::Lz4Block,
                Some(&codec),
                start + Duration::from_millis(ms),
            )
        };
        for (phase, ms) in [0, 16, 32, 48, 96, 160].into_iter().enumerate() {
            let image = rich_video_frame(256, 256, phase as u32);
            assert!(sample(ms, &image)?.unwrap().video.is_none());
            assert!(sample(ms + 8, &image)?.is_none());
        }
        let image = rich_video_frame(256, 256, 6);
        let video = sample(216, &image)?.unwrap();
        assert!(video.video.is_some_and(|v| v.keyframe));
        assert!(sample(232, &image)?.is_none());
        assert!(sample(415, &image)?.is_none());
        let recovery = sample(416, &image)?.unwrap();
        assert!(recovery.full);
        assert!(recovery.video.is_none());
        Ok(())
    }

    #[test]
    fn video_encoder_failure_falls_back_to_lossless() -> Result<()> {
        let codec = TestVideoCodec {
            encodes: AtomicUsize::new(0),
            fail: true,
        };
        let mut encoder = Encoder::default();
        let mut decoder = Decoder::default();
        for phase in 0..=4 {
            let img = rich_video_frame(256, 256, phase);
            let frame = encoder
                .update_adaptive(1, img.clone(), Compression::Lz4Block, Some(&codec))?
                .unwrap();
            assert!(frame.video.is_none());
            assert_eq!(decoder.apply(&frame)?, FrameStatus::Applied);
            assert_eq!(decoder.image(), Some(&img));
        }
        assert!(codec.encodes.load(Ordering::Relaxed) >= 1);
        Ok(())
    }

    #[test]
    fn invalid_scroll_copy_and_video_gap_are_handled_safely() -> Result<()> {
        let mut encoder = Encoder::default();
        let mut decoder = Decoder::default();
        let img = Image::new(128, 128, vec![42; 128 * 128 * 4])?;
        let full = encoder.update(img, Compression::None)?.unwrap();
        assert_eq!(decoder.apply(&full)?, FrameStatus::Applied);

        // Out-of-bounds scroll copy must error.
        let bad = FrameUpdate {
            number: 2,
            width: 128,
            height: 128,
            copies: vec![ScrollRect {
                x: 0,
                y: 0,
                width: 128,
                height: 128,
                dx: 10,
                dy: 0,
            }],
            ..FrameUpdate::default()
        };
        assert!(decoder.apply(&bad).is_err());

        // Non-keyframe video without prior video stream requests resync.
        let codec = TestVideoCodec::new();
        let gap_video = FrameUpdate {
            number: 2,
            width: 128,
            height: 128,
            video: Some(VideoFrame {
                codec: VideoCodec::H264 as i32,
                keyframe: false,
                data: vec![1, 2, 3],
                ..VideoFrame::default()
            }),
            ..FrameUpdate::default()
        };
        assert_eq!(
            decoder.apply_with_video(1, &gap_video, Some(&codec))?,
            FrameStatus::Resync
        );
        Ok(())
    }

    #[test]
    fn video_mode_exits_when_motion_drops_below_stay_threshold() -> Result<()> {
        let codec = TestVideoCodec::new();
        let mut encoder = Encoder::default();
        let mut decoder = Decoder::default();

        // 256x256 = 16 tiles (4x4). Enter video mode with full-frame rich motion.
        let mut last = rich_video_frame(256, 256, 0);
        let baseline = encoder
            .update_adaptive(3, last.clone(), Compression::Lz4Block, Some(&codec))?
            .unwrap();
        assert_eq!(
            decoder.apply_with_video(3, &baseline, Some(&codec))?,
            FrameStatus::Applied
        );
        for phase in 1..=3 {
            last = rich_video_frame(256, 256, phase);
            let frame = encoder
                .update_adaptive(3, last.clone(), Compression::Lz4Block, Some(&codec))?
                .unwrap();
            assert_eq!(
                decoder.apply_with_video(3, &frame, Some(&codec))?,
                FrameStatus::Applied
            );
        }
        assert_eq!(encoder.mode(), QualityMode::Video);

        // Now change only 1 of 16 tiles (6.25% < 15% VIDEO_STAY_RATIO) with non-text colors.
        let mut small_motion = last.clone();
        let next_rich = rich_video_frame(256, 256, 4);
        for y in 0..64 {
            let start = (y * 256) * 4;
            small_motion.rgba[start..start + 64 * 4]
                .copy_from_slice(&next_rich.rgba[start..start + 64 * 4]);
        }
        let recovered = encoder
            .update_adaptive(3, small_motion.clone(), Compression::Lz4Block, Some(&codec))?
            .unwrap();
        assert!(recovered.video.is_none());
        assert!(recovered.full);
        assert_eq!(encoder.mode(), QualityMode::Lossless);
        assert_eq!(
            decoder.apply_with_video(3, &recovered, Some(&codec))?,
            FrameStatus::Applied
        );
        assert_eq!(decoder.image(), Some(&small_motion));
        Ok(())
    }

    #[test]
    fn mixed_window_keeps_static_and_live_text_pixel_exact_during_sustained_video() -> Result<()> {
        let codec = TestVideoCodec::new();
        let mut encoder = Encoder::default();
        let mut decoder = Decoder::default();

        let width = 512u32;
        let height = 256u32;
        let make_mixed = |video_phase: u32, sidebar_page: u32| -> Image {
            let mut img = text_document(width, height, 0);
            // Distinct crisp sidebar text on the right half (x: 256..512, y: 64..256).
            let sidebar = text_document(256, 192, sidebar_page * 96);
            blit_image(&mut img, &sidebar, 256, 64);
            // Embedded continuous-tone video on the bottom-left (x: 0..256, y: 64..256).
            let video = rich_video_frame(256, 192, video_phase);
            blit_image(&mut img, &video, 0, 64);
            img
        };

        let assert_text_regions_pixel_exact = |expected: &Image, actual: &Image, frame_idx: u32| {
            // Top toolbar/text bar: y in 0..64, full width.
            assert_eq!(
                tile_pixels(actual, 0, 0, width, 64),
                tile_pixels(expected, 0, 0, width, 64),
                "top static text/toolbar lost pixels during video frame {frame_idx}"
            );
            // Right sidebar text/UI beside the playing video: x in 256..512, y in 64..256.
            assert_eq!(
                tile_pixels(actual, 256, 64, 256, 192),
                tile_pixels(expected, 256, 64, 256, 192),
                "sidebar text/UI beside video lost pixels during video frame {frame_idx}"
            );
        };

        // Frame 0: full lossless baseline.
        let base = make_mixed(0, 0);
        let full = encoder
            .update_adaptive(11, base.clone(), Compression::Lz4Block, Some(&codec))?
            .unwrap();
        assert_eq!(
            decoder.apply_with_video(11, &full, Some(&codec))?,
            FrameStatus::Applied
        );
        assert_eq!(decoder.image(), Some(&base));

        // Frames 1..=2: burst protection stays lossless.
        for phase in 1..=2 {
            let img = make_mixed(phase, 0);
            let frame = encoder
                .update_adaptive(11, img.clone(), Compression::Lz4Block, Some(&codec))?
                .unwrap();
            assert!(frame.video.is_none());
            assert_eq!(
                decoder.apply_with_video(11, &frame, Some(&codec))?,
                FrameStatus::Applied
            );
            assert_eq!(decoder.image(), Some(&img));
        }

        // Frames 3..=6: sustained video enters sub-rect hardware video while text stays pixel-exact!
        let mut last = base;
        for phase in 3..=6 {
            // On frame 5, also update the sidebar text live while video continues playing.
            let sidebar_page = if phase >= 5 { 1 } else { 0 };
            let img = make_mixed(phase, sidebar_page);
            let frame = encoder
                .update_adaptive(11, img.clone(), Compression::Lz4Block, Some(&codec))?
                .unwrap();
            assert_eq!(encoder.mode(), QualityMode::Video);
            assert_eq!(encoder.active_video_rect(), Some((0, 64, 256, 192)));
            let v = frame.video.as_ref().expect("expected sub-rect video frame");
            assert_eq!((v.x, v.y, v.width, v.height), (0, 64, 256, 192));
            assert_eq!(v.keyframe, phase == 3);
            if phase == 5 {
                assert!(
                    !frame.tiles.is_empty(),
                    "live sidebar text change must accompany video frame as lossless tiles"
                );
            } else {
                assert!(frame.tiles.is_empty());
            }
            assert_eq!(
                decoder.apply_with_video(11, &frame, Some(&codec))?,
                FrameStatus::Applied
            );
            let rendered = decoder.image().unwrap();
            // Confirm video region actually went through the lossy video codec.
            assert_ne!(
                tile_pixels(rendered, 0, 64, 256, 192),
                tile_pixels(&img, 0, 64, 256, 192)
            );
            // Confirm BOTH static top bar and static/live sidebar text are 100% pixel-exact!
            assert_text_regions_pixel_exact(&img, rendered, phase);
            last = img;
        }

        // After 2 quiet ticks, only the video sub-rect recovers losslessly (12 tiles, not full 32).
        assert!(
            encoder
                .update_adaptive(11, last.clone(), Compression::Lz4Block, Some(&codec))?
                .is_none()
        );
        let recovery = encoder
            .update_adaptive(11, last.clone(), Compression::Lz4Block, Some(&codec))?
            .unwrap();
        assert!(!recovery.full);
        assert!(recovery.video.is_none());
        assert_eq!(recovery.tiles.len(), 12);
        assert_eq!(
            decoder.apply_with_video(11, &recovery, Some(&codec))?,
            FrameStatus::Applied
        );
        assert_eq!(decoder.image(), Some(&last));
        Ok(())
    }

    #[test]
    fn unpartitionable_mixed_window_falls_back_to_lossless() -> Result<()> {
        let codec = TestVideoCodec::new();
        let mut encoder = Encoder::default();
        let mut decoder = Decoder::default();

        // 512x256 window with two video columns (left & right) separated by a static text column
        // in the middle (x: 192..320) — single video bbox would cover the text column!
        let make_interleaved = |phase: u32| -> Image {
            let mut img = text_document(512, 256, 0);
            let left = rich_video_frame(192, 256, phase);
            let right = rich_video_frame(192, 256, phase + 10);
            blit_image(&mut img, &left, 0, 0);
            blit_image(&mut img, &right, 320, 0);
            img
        };

        for phase in 0..=5 {
            let img = make_interleaved(phase);
            let frame = encoder
                .update_adaptive(12, img.clone(), Compression::Lz4Block, Some(&codec))?
                .unwrap();
            assert!(
                frame.video.is_none(),
                "unpartitionable video+text window must stay lossless on frame {phase}"
            );
            assert_eq!(encoder.mode(), QualityMode::Lossless);
            assert_eq!(
                decoder.apply_with_video(12, &frame, Some(&codec))?,
                FrameStatus::Applied
            );
            assert_eq!(decoder.image(), Some(&img));
        }
        assert_eq!(codec.encodes.load(Ordering::Relaxed), 0);
        Ok(())
    }
}
