use anyhow::{Context, Result, ensure};
use sra_protocol::{Compression, FrameUpdate, Tile};

const TILE: u32 = 64;
const MAX_PIXELS: usize = 4096 * 2160;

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

fn tile_pixels(image: &Image, x: u32, y: u32, width: u32, height: u32) -> Vec<u8> {
    let mut bytes = Vec::with_capacity((width * height * 4) as usize);
    for row in y..y + height {
        let start = ((row * image.width + x) * 4) as usize;
        bytes.extend_from_slice(&image.rgba[start..start + (width * 4) as usize]);
    }
    bytes
}

#[derive(Default)]
pub struct Encoder {
    previous: Option<Image>,
    number: u64,
}

impl Encoder {
    pub fn resync(&mut self) {
        self.previous = None;
    }

    pub fn update(
        &mut self,
        image: Image,
        compression: Compression,
    ) -> Result<Option<FrameUpdate>> {
        ensure!(
            image_len(image.width, image.height)? == image.rgba.len(),
            "invalid pixel buffer"
        );
        let previous = self
            .previous
            .as_ref()
            .filter(|old| old.width == image.width && old.height == image.height);
        let mut tiles = Vec::new();
        for y in (0..image.height).step_by(TILE as usize) {
            for x in (0..image.width).step_by(TILE as usize) {
                let width = TILE.min(image.width - x);
                let height = TILE.min(image.height - y);
                let pixels = tile_pixels(&image, x, y, width, height);
                if previous.is_some_and(|old| tile_pixels(old, x, y, width, height) == pixels) {
                    continue;
                }
                let qoi = qoi::encode_to_vec(&pixels, width, height)?;
                let packed = match compression {
                    Compression::None => Vec::new(),
                    Compression::Lz4Block => lz4_flex::block::compress(&qoi),
                    Compression::Zstandard => zstd::bulk::compress(&qoi, 1)?,
                };
                let qoi_size = qoi.len() as u32;
                let (qoi, compression) =
                    if compression != Compression::None && packed.len() < qoi.len() {
                        (packed, compression)
                    } else {
                        (qoi, Compression::None)
                    };
                tiles.push(Tile {
                    x,
                    y,
                    width,
                    height,
                    qoi,
                    compression: compression as i32,
                    qoi_size,
                });
            }
        }
        if tiles.is_empty() {
            return Ok(None);
        }
        self.number = self
            .number
            .checked_add(1)
            .context("frame number exhausted")?;
        let frame = FrameUpdate {
            number: self.number,
            width: image.width,
            height: image.height,
            full: previous.is_none(),
            tiles,
            ..FrameUpdate::default()
        };
        self.previous = Some(image);
        Ok(Some(frame))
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
}

impl Decoder {
    pub fn image(&self) -> Option<&Image> {
        self.image.as_ref()
    }

    pub fn apply(&mut self, frame: &FrameUpdate) -> Result<FrameStatus> {
        if frame.number <= self.number {
            return Ok(FrameStatus::Stale);
        }
        let size = image_len(frame.width, frame.height)?;
        let mut image = if frame.full {
            Image {
                width: frame.width,
                height: frame.height,
                rgba: vec![0; size],
            }
        } else if let Some(previous) = self.image.as_ref().filter(|image| {
            self.number.checked_add(1) == Some(frame.number)
                && image.width == frame.width
                && image.height == frame.height
        }) {
            previous.clone()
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
        Ok(FrameStatus::Applied)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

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
}
