mod scroll;

use anyhow::{Context, Result, ensure};
use sra_protocol::{Compression, FrameUpdate, ScrollRect, Tile, VideoCodec, VideoFrame};

pub(crate) const TILE: u32 = 64;
const MAX_PIXELS: usize = 4096 * 2160;
const MAX_SCROLL_COPIES: usize = 8;
const VIDEO_ENTER_RATIO: f32 = 0.30;
const VIDEO_STAY_RATIO: f32 = 0.15;
const VIDEO_ENTER_STREAK: u32 = 3;
const RECOVERY_QUIET_TICKS: u32 = 2;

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

/// Classify whether the changed tiles look like crisp text / flat UI (which must stay lossless)
/// rather than continuous-tone video or rich animation.
fn is_text_like(image: &Image, dirty_tiles: &[(u32, u32, u32, u32)]) -> bool {
    if dirty_tiles.is_empty() {
        return true;
    }
    let tile_step = (dirty_tiles.len() / 64).max(1);
    let mut sampled_tiles = 0usize;
    let mut high_diversity_tiles = 0usize;
    let mut adjacent_pairs = 0u64;
    let mut flat_pairs = 0u64;
    let stride = image.width as usize * 4;

    for &(tx, ty, tw, th) in dirty_tiles.iter().step_by(tile_step) {
        sampled_tiles += 1;
        let mut palette = [0u32; 25];
        let mut unique = 0usize;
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
        if unique >= palette.len() {
            high_diversity_tiles += 1;
        }
    }

    let high_diversity_ratio = high_diversity_tiles as f32 / sampled_tiles.max(1) as f32;
    let flat_ratio = if adjacent_pairs == 0 {
        1.0
    } else {
        flat_pairs as f32 / adjacent_pairs as f32
    };
    high_diversity_ratio < 0.35 && flat_ratio >= 0.55
}

#[derive(Default)]
pub struct Encoder {
    previous: Option<Image>,
    number: u64,
    mode: QualityMode,
    dynamic_streak: u32,
    quiet_streak: u32,
    needs_lossless_recovery: bool,
    force_video_keyframe: bool,
}

impl Encoder {
    pub fn resync(&mut self) {
        self.previous = None;
        self.mode = QualityMode::Lossless;
        self.dynamic_streak = 0;
        self.quiet_streak = 0;
        self.needs_lossless_recovery = false;
        self.force_video_keyframe = true;
    }

    pub fn mode(&self) -> QualityMode {
        self.mode
    }

    pub fn needs_lossless_recovery(&self) -> bool {
        self.needs_lossless_recovery
    }

    pub fn update(
        &mut self,
        image: Image,
        compression: Compression,
    ) -> Result<Option<FrameUpdate>> {
        self.update_adaptive(0, image, compression, None)
    }

    pub fn update_adaptive(
        &mut self,
        window: u64,
        image: Image,
        compression: Compression,
        video: Option<&dyn VideoEncoder>,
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
            self.quiet_streak = 0;
            self.needs_lossless_recovery = false;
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

        if dirty_coords.is_empty() {
            self.dynamic_streak = 0;
            if self.needs_lossless_recovery {
                self.quiet_streak += 1;
                if self.quiet_streak >= RECOVERY_QUIET_TICKS {
                    let tiles = encode_all_tiles(&image, compression)?;
                    self.mode = QualityMode::Lossless;
                    self.needs_lossless_recovery = false;
                    self.quiet_streak = 0;
                    self.force_video_keyframe = true;
                    let frame = self.finish_frame(&image, true, tiles, Vec::new(), None)?;
                    return Ok(Some(frame));
                }
            }
            return Ok(None);
        }

        self.quiet_streak = 0;

        // 1. Try scroll acceleration when we have a lossless baseline.
        if !self.needs_lossless_recovery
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

        // 2. Check whether sustained non-text dynamic content should use hardware video encoding.
        let changed_ratio = dirty_coords.len() as f32 / total_tiles as f32;
        let text_like = is_text_like(&image, &dirty_coords);
        let should_use_video = if video.is_some() && !text_like {
            if self.mode == QualityMode::Video {
                if changed_ratio >= VIDEO_STAY_RATIO {
                    true
                } else {
                    self.dynamic_streak = 0;
                    false
                }
            } else if changed_ratio >= VIDEO_ENTER_RATIO {
                self.dynamic_streak = self.dynamic_streak.saturating_add(1);
                self.dynamic_streak >= VIDEO_ENTER_STREAK
            } else {
                self.dynamic_streak = 0;
                false
            }
        } else {
            self.dynamic_streak = 0;
            false
        };

        if should_use_video
            && let Some(video_encoder) = video
            && let Ok(encoded) = video_encoder.encode(
                window,
                &image,
                self.force_video_keyframe || self.mode != QualityMode::Video,
            )
            && !encoded.data.is_empty()
            && encoded.codec != VideoCodec::Unspecified
        {
            self.mode = QualityMode::Video;
            self.needs_lossless_recovery = true;
            self.force_video_keyframe = false;
            let video_frame = VideoFrame {
                codec: encoded.codec as i32,
                keyframe: encoded.keyframe,
                data: encoded.data,
            };
            let frame = self.finish_frame(
                &image,
                encoded.keyframe,
                Vec::new(),
                Vec::new(),
                Some(video_frame),
            )?;
            self.previous = Some(image);
            return Ok(Some(frame));
        }

        // 3. Lossless path (either full recovery after video, or incremental dirty tiles).
        let (full, tiles) = if self.needs_lossless_recovery {
            self.needs_lossless_recovery = false;
            self.force_video_keyframe = true;
            self.dynamic_streak = 0;
            (true, encode_all_tiles(&image, compression)?)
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
    in_video: bool,
}

impl Decoder {
    pub fn image(&self) -> Option<&Image> {
        self.image.as_ref()
    }

    pub fn apply(&mut self, frame: &FrameUpdate) -> Result<FrameStatus> {
        self.apply_with_video(0, frame, None)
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
                frame.tiles.is_empty() && frame.copies.is_empty(),
                "video frame must not include tiles or scroll copies"
            );
            ensure!(
                !video.data.is_empty()
                    && VideoCodec::try_from(video.codec)
                        .is_ok_and(|codec| codec != VideoCodec::Unspecified),
                "invalid video frame"
            );
            let decoder = video_decoder.context("received video frame without a video decoder")?;
            if !video.keyframe {
                let contiguous = self.in_video
                    && self.number.checked_add(1) == Some(frame.number)
                    && self
                        .image
                        .as_ref()
                        .is_some_and(|img| img.width == frame.width && img.height == frame.height);
                if !contiguous {
                    return Ok(FrameStatus::Resync);
                }
            }
            let decoded = decoder.decode(window, frame.width, frame.height, video)?;
            ensure!(
                decoded.width == frame.width
                    && decoded.height == frame.height
                    && decoded.rgba.len() == size,
                "decoded video dimensions mismatch"
            );
            self.image = Some(decoded);
            self.number = frame.number;
            self.in_video = true;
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
        } else if !self.in_video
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
        self.image = Some(image);
        self.number = frame.number;
        self.in_video = false;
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
}
