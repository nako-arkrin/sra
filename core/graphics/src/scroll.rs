use std::collections::HashMap;

use anyhow::{Result, ensure};
use sra_protocol::ScrollRect;

use crate::{Image, TILE};

const MAX_HASH_POSITIONS: usize = 8;

pub(crate) fn apply_copy(previous: &Image, target: &mut Image, copy: &ScrollRect) -> Result<()> {
    ensure!(
        copy.width > 0 && copy.height > 0 && (copy.dx != 0 || copy.dy != 0),
        "invalid scroll rectangle"
    );
    let dst_x = copy.x;
    let dst_y = copy.y;
    ensure!(
        dst_x
            .checked_add(copy.width)
            .is_some_and(|end| end <= target.width)
            && dst_y
                .checked_add(copy.height)
                .is_some_and(|end| end <= target.height),
        "scroll destination out of bounds"
    );
    let src_x = i64::from(dst_x) - i64::from(copy.dx);
    let src_y = i64::from(dst_y) - i64::from(copy.dy);
    ensure!(
        src_x >= 0
            && src_y >= 0
            && (src_x as u64) + u64::from(copy.width) <= u64::from(previous.width)
            && (src_y as u64) + u64::from(copy.height) <= u64::from(previous.height),
        "scroll source out of bounds"
    );

    let src_x = src_x as usize;
    let src_y = src_y as usize;
    let dst_x = dst_x as usize;
    let dst_y = dst_y as usize;
    let row_bytes = copy.width as usize * 4;
    let stride = target.width as usize * 4;
    for row in 0..copy.height as usize {
        let src_start = (src_y + row) * stride + src_x * 4;
        let dst_start = (dst_y + row) * stride + dst_x * 4;
        target.rgba[dst_start..dst_start + row_bytes]
            .copy_from_slice(&previous.rgba[src_start..src_start + row_bytes]);
    }
    Ok(())
}

pub(crate) fn detect_scroll(
    previous: &Image,
    current: &Image,
    plain_dirty_tiles: usize,
) -> Option<ScrollRect> {
    if previous.width != current.width
        || previous.height != current.height
        || previous.width < 32
        || previous.height < 32
        || plain_dirty_tiles < 3
    {
        return None;
    }

    let mut best: Option<(ScrollRect, usize)> = None;
    for candidate in [
        detect_vertical_shift(previous, current).map(|dy| (0, dy)),
        detect_horizontal_shift(previous, current).map(|dx| (dx, 0)),
    ]
    .into_iter()
    .flatten()
    {
        if let Some(rect) = refine_rect(previous, current, candidate.0, candidate.1) {
            let dirty_after = count_dirty_tiles_with_copy(previous, current, &rect);
            if dirty_after + 2 <= plain_dirty_tiles
                && dirty_after * 4 <= plain_dirty_tiles * 3
                && best
                    .as_ref()
                    .is_none_or(|(_, best_dirty)| dirty_after < *best_dirty)
            {
                best = Some((rect, dirty_after));
            }
        }
    }
    best.map(|(rect, _)| rect)
}

fn pixel_at(image: &Image, x: u32, y: u32) -> [u8; 4] {
    let idx = ((y * image.width + x) * 4) as usize;
    [
        image.rgba[idx],
        image.rgba[idx + 1],
        image.rgba[idx + 2],
        image.rgba[idx + 3],
    ]
}

fn hash_row(image: &Image, y: u32, x0: u32, x1: u32, step: u32) -> (u64, bool) {
    let first = pixel_at(image, x0, y);
    let mut uniform = true;
    let mut hash: u64 = 0xcbf29ce484222325;
    let mut x = x0;
    while x < x1 {
        let px = pixel_at(image, x, y);
        if px != first {
            uniform = false;
        }
        hash ^= u64::from(u32::from_le_bytes(px));
        hash = hash.wrapping_mul(0x100000001b3);
        x += step;
    }
    (hash, uniform)
}

fn hash_col(image: &Image, x: u32, y0: u32, y1: u32, step: u32) -> (u64, bool) {
    let first = pixel_at(image, x, y0);
    let mut uniform = true;
    let mut hash: u64 = 0xcbf29ce484222325;
    let mut y = y0;
    while y < y1 {
        let px = pixel_at(image, x, y);
        if px != first {
            uniform = false;
        }
        hash ^= u64::from(u32::from_le_bytes(px));
        hash = hash.wrapping_mul(0x100000001b3);
        y += step;
    }
    (hash, uniform)
}

fn detect_vertical_shift(previous: &Image, current: &Image) -> Option<i32> {
    let w = previous.width;
    let h = previous.height;
    let margin = if w >= 96 { w / 8 } else { 0 };
    let x0 = margin;
    let x1 = w - margin;
    let step = ((x1 - x0) / 128).max(1);
    let max_shift = ((h * 3) / 4).max(1);

    let mut prev_rows: HashMap<u64, Vec<u32>> = HashMap::with_capacity(h as usize);
    for y in 0..h {
        let (hash, uniform) = hash_row(previous, y, x0, x1, step);
        if !uniform {
            let entry = prev_rows.entry(hash).or_default();
            if entry.len() < MAX_HASH_POSITIONS {
                entry.push(y);
            }
        }
    }

    let mut votes: HashMap<i32, u32> = HashMap::new();
    for y in 0..h {
        let (hash, uniform) = hash_row(current, y, x0, x1, step);
        if uniform {
            continue;
        }
        if let Some(positions) = prev_rows.get(&hash) {
            for &prev_y in positions {
                let dy = y as i32 - prev_y as i32;
                if dy != 0 && dy.unsigned_abs() <= max_shift {
                    *votes.entry(dy).or_default() += 1;
                }
            }
        }
    }

    let min_votes = (h / 16).clamp(4, 32);
    votes
        .into_iter()
        .filter(|&(_, count)| count >= min_votes)
        .max_by_key(|&(_, count)| count)
        .map(|(dy, _)| dy)
}

fn detect_horizontal_shift(previous: &Image, current: &Image) -> Option<i32> {
    let w = previous.width;
    let h = previous.height;
    let margin = if h >= 96 { h / 8 } else { 0 };
    let y0 = margin;
    let y1 = h - margin;
    let step = ((y1 - y0) / 128).max(1);
    let max_shift = ((w * 3) / 4).max(1);

    let mut prev_cols: HashMap<u64, Vec<u32>> = HashMap::with_capacity(w as usize);
    for x in 0..w {
        let (hash, uniform) = hash_col(previous, x, y0, y1, step);
        if !uniform {
            let entry = prev_cols.entry(hash).or_default();
            if entry.len() < MAX_HASH_POSITIONS {
                entry.push(x);
            }
        }
    }

    let mut votes: HashMap<i32, u32> = HashMap::new();
    for x in 0..w {
        let (hash, uniform) = hash_col(current, x, y0, y1, step);
        if uniform {
            continue;
        }
        if let Some(positions) = prev_cols.get(&hash) {
            for &prev_x in positions {
                let dx = x as i32 - prev_x as i32;
                if dx != 0 && dx.unsigned_abs() <= max_shift {
                    *votes.entry(dx).or_default() += 1;
                }
            }
        }
    }

    let min_votes = (w / 16).clamp(4, 32);
    votes
        .into_iter()
        .filter(|&(_, count)| count >= min_votes)
        .max_by_key(|&(_, count)| count)
        .map(|(dx, _)| dx)
}

fn refine_rect(previous: &Image, current: &Image, dx: i32, dy: i32) -> Option<ScrollRect> {
    let w = current.width;
    let h = current.height;
    let min_x = dx.max(0) as u32;
    let max_x = (w as i32 + dx.min(0)) as u32;
    let min_y = dy.max(0) as u32;
    let max_y = (h as i32 + dy.min(0)) as u32;
    if min_x >= max_x || min_y >= max_y {
        return None;
    }

    if dy != 0 {
        let margin = if w >= 96 { w / 8 } else { 0 };
        let sample_x0 = min_x.max(margin);
        let sample_x1 = max_x.min(w - margin);
        let sample_step = ((sample_x1.saturating_sub(sample_x0)) / 64).max(1);

        let mut ry0 = None;
        let mut ry1 = 0;
        for y in min_y..max_y {
            let src_y = (y as i32 - dy) as u32;
            let mut shifted_eq = 0u32;
            let mut unshifted_eq = 0u32;
            let mut samples = 0u32;
            let mut x = sample_x0;
            while x < sample_x1 {
                let curr_px = pixel_at(current, x, y);
                if curr_px == pixel_at(previous, x, src_y) {
                    shifted_eq += 1;
                }
                if curr_px == pixel_at(previous, x, y) {
                    unshifted_eq += 1;
                }
                samples += 1;
                x += sample_step;
            }
            if samples > 0 && shifted_eq * 2 >= samples && shifted_eq > unshifted_eq {
                if ry0.is_none() {
                    ry0 = Some(y);
                }
                ry1 = y + 1;
            }
        }
        let ry0 = ry0?;
        if ry1 <= ry0 {
            return None;
        }
        let row_step = ((ry1 - ry0) / 32).max(1);
        let mut rx0 = None;
        let mut rx1 = 0;
        for x in min_x..max_x {
            let mut shifted_eq = 0u32;
            let mut unshifted_eq = 0u32;
            let mut samples = 0u32;
            let mut y = ry0;
            while y < ry1 {
                let src_y = (y as i32 - dy) as u32;
                let curr_px = pixel_at(current, x, y);
                if curr_px == pixel_at(previous, x, src_y) {
                    shifted_eq += 1;
                }
                if curr_px == pixel_at(previous, x, y) {
                    unshifted_eq += 1;
                }
                samples += 1;
                y += row_step;
            }
            if samples > 0 && shifted_eq * 2 >= samples && shifted_eq >= unshifted_eq {
                if rx0.is_none() {
                    rx0 = Some(x);
                }
                rx1 = x + 1;
            }
        }
        let rx0 = rx0?;
        if rx1 <= rx0 {
            return None;
        }
        Some(ScrollRect {
            x: rx0,
            y: ry0,
            width: rx1 - rx0,
            height: ry1 - ry0,
            dx,
            dy,
        })
    } else {
        let margin = if h >= 96 { h / 8 } else { 0 };
        let sample_y0 = min_y.max(margin);
        let sample_y1 = max_y.min(h - margin);
        let sample_step = ((sample_y1.saturating_sub(sample_y0)) / 64).max(1);

        let mut rx0 = None;
        let mut rx1 = 0;
        for x in min_x..max_x {
            let src_x = (x as i32 - dx) as u32;
            let mut shifted_eq = 0u32;
            let mut unshifted_eq = 0u32;
            let mut samples = 0u32;
            let mut y = sample_y0;
            while y < sample_y1 {
                let curr_px = pixel_at(current, x, y);
                if curr_px == pixel_at(previous, src_x, y) {
                    shifted_eq += 1;
                }
                if curr_px == pixel_at(previous, x, y) {
                    unshifted_eq += 1;
                }
                samples += 1;
                y += sample_step;
            }
            if samples > 0 && shifted_eq * 2 >= samples && shifted_eq > unshifted_eq {
                if rx0.is_none() {
                    rx0 = Some(x);
                }
                rx1 = x + 1;
            }
        }
        let rx0 = rx0?;
        if rx1 <= rx0 {
            return None;
        }
        let col_step = ((rx1 - rx0) / 32).max(1);
        let mut ry0 = None;
        let mut ry1 = 0;
        for y in min_y..max_y {
            let mut shifted_eq = 0u32;
            let mut unshifted_eq = 0u32;
            let mut samples = 0u32;
            let mut x = rx0;
            while x < rx1 {
                let src_x = (x as i32 - dx) as u32;
                let curr_px = pixel_at(current, x, y);
                if curr_px == pixel_at(previous, src_x, y) {
                    shifted_eq += 1;
                }
                if curr_px == pixel_at(previous, x, y) {
                    unshifted_eq += 1;
                }
                samples += 1;
                x += col_step;
            }
            if samples > 0 && shifted_eq * 2 >= samples && shifted_eq >= unshifted_eq {
                if ry0.is_none() {
                    ry0 = Some(y);
                }
                ry1 = y + 1;
            }
        }
        let ry0 = ry0?;
        if ry1 <= ry0 {
            return None;
        }
        Some(ScrollRect {
            x: rx0,
            y: ry0,
            width: rx1 - rx0,
            height: ry1 - ry0,
            dx,
            dy,
        })
    }
}

pub(crate) fn tile_differs_with_copy(
    previous: &Image,
    current: &Image,
    copy: &ScrollRect,
    tx: u32,
    ty: u32,
    tw: u32,
    th: u32,
) -> bool {
    let copy_x0 = copy.x;
    let copy_x1 = copy.x + copy.width;
    let copy_y0 = copy.y;
    let copy_y1 = copy.y + copy.height;
    let stride = current.width as usize * 4;

    for y in ty..ty + th {
        let curr_row = y as usize * stride;
        if y < copy_y0 || y >= copy_y1 {
            let start = curr_row + tx as usize * 4;
            let end = start + tw as usize * 4;
            if current.rgba[start..end] != previous.rgba[start..end] {
                return true;
            }
            continue;
        }
        let src_y = (y as i32 - copy.dy) as usize;
        let src_row = src_y * stride;

        // Left of copy rect
        if tx < copy_x0 {
            let seg_end = (tx + tw).min(copy_x0);
            let start = curr_row + tx as usize * 4;
            let end = curr_row + seg_end as usize * 4;
            if current.rgba[start..end] != previous.rgba[start..end] {
                return true;
            }
        }
        // Inside copy rect
        let ov_x0 = tx.max(copy_x0);
        let ov_x1 = (tx + tw).min(copy_x1);
        if ov_x0 < ov_x1 {
            let len = (ov_x1 - ov_x0) as usize * 4;
            let curr_start = curr_row + ov_x0 as usize * 4;
            let prev_start = src_row + (ov_x0 as i32 - copy.dx) as usize * 4;
            if current.rgba[curr_start..curr_start + len]
                != previous.rgba[prev_start..prev_start + len]
            {
                return true;
            }
        }
        // Right of copy rect
        if tx + tw > copy_x1 {
            let seg_start = tx.max(copy_x1);
            let start = curr_row + seg_start as usize * 4;
            let end = curr_row + (tx + tw) as usize * 4;
            if current.rgba[start..end] != previous.rgba[start..end] {
                return true;
            }
        }
    }
    false
}

fn count_dirty_tiles_with_copy(previous: &Image, current: &Image, copy: &ScrollRect) -> usize {
    let mut dirty = 0;
    for ty in (0..current.height).step_by(TILE as usize) {
        for tx in (0..current.width).step_by(TILE as usize) {
            let tw = TILE.min(current.width - tx);
            let th = TILE.min(current.height - ty);
            if tile_differs_with_copy(previous, current, copy, tx, ty, tw, th) {
                dirty += 1;
            }
        }
    }
    dirty
}
