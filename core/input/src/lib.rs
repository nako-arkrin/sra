use std::collections::BTreeSet;

use anyhow::{Result, ensure};
use sra_protocol::{InputEvent, input_event::Event};

pub const SHIFT: u32 = 1;
pub const CTRL: u32 = 2;
pub const ALT: u32 = 4;
pub const SUPER: u32 = 8;

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Platform {
    Mac,
    Windows,
}

pub fn map_modifiers(bits: u32, source: Platform, target: Platform) -> u32 {
    if source == target {
        return bits;
    }
    (bits & !(CTRL | SUPER)) | ((bits & CTRL) << 2) | ((bits & SUPER) >> 2)
}

pub fn map_shortcut(event: &InputEvent, source: Platform, target: Platform) -> Option<InputEvent> {
    if let Some(Event::Key(key)) = &event.event
        && key.usage == 0x2b
        && ((source == Platform::Mac && event.modifiers & SUPER != 0)
            || (source == Platform::Windows && event.modifiers & ALT != 0))
    {
        return None;
    }
    let mut mapped = event.clone();
    mapped.modifiers = map_modifiers(mapped.modifiers, source, target);
    if source != target
        && let Some(Event::Key(key)) = &mut mapped.event
    {
        key.usage = match key.usage {
            0xe0 | 0xe4 => key.usage + 3,
            0xe3 | 0xe7 => key.usage - 3,
            usage => usage,
        };
    }
    Some(mapped)
}

#[derive(Clone, Copy)]
pub struct Surface {
    pub origin: (f64, f64),
    pub logical_size: (f64, f64),
    pub scale: f64,
}

pub fn map_point(point: (f64, f64), source: Surface, target: Surface) -> Result<(f64, f64)> {
    let (x, y) = point;
    let (sw, sh) = source.logical_size;
    let (tw, th) = target.logical_size;
    ensure!(
        [
            x,
            y,
            source.origin.0,
            source.origin.1,
            target.origin.0,
            target.origin.1
        ]
        .iter()
        .all(|v| v.is_finite()),
        "invalid coordinates"
    );
    ensure!(
        [sw, sh, tw, th, source.scale, target.scale]
            .iter()
            .all(|v| v.is_finite() && *v > 0.0),
        "invalid surface"
    );
    let mx = (((x / source.scale - source.origin.0) / sw).clamp(0.0, 1.0) * tw + target.origin.0)
        * target.scale;
    let my = (((y / source.scale - source.origin.1) / sh).clamp(0.0, 1.0) * th + target.origin.1)
        * target.scale;
    ensure!(
        mx.is_finite() && my.is_finite(),
        "mapped coordinates overflow"
    );
    Ok((mx, my))
}

pub fn validate(event: &InputEvent) -> Result<()> {
    ensure!(
        event.modifiers & !(SHIFT | CTRL | ALT | SUPER) == 0,
        "unknown modifiers"
    );
    match event.event.as_ref() {
        Some(Event::Key(key)) => ensure!(key.usage <= 0xff, "invalid HID usage"),
        Some(Event::Pointer(p)) => ensure!(
            p.x.is_finite() && p.y.is_finite() && p.buttons <= 31,
            "invalid pointer event"
        ),
        Some(Event::Scroll(s)) => ensure!(s.dx.is_finite() && s.dy.is_finite(), "invalid scroll"),
        Some(Event::Text(text)) => ensure!(text.len() <= 4096, "input text too long"),
        Some(Event::TextInsert(insert)) => ensure!(
            insert.text.len() <= 4096 && insert.mac_key_code.is_none_or(|code| code <= 0x7f),
            "invalid text insert event"
        ),
        Some(Event::MenuAction(id)) => ensure!(
            id.len() == 64 && id.bytes().all(|b| b.is_ascii_hexdigit()),
            "invalid menu item id"
        ),
        None => anyhow::bail!("missing input event"),
    }
    Ok(())
}

#[derive(Default, Debug, PartialEq, Eq, serde::Serialize)]
pub struct InputState {
    pub keys: BTreeSet<u32>,
    pub modifiers: u32,
    pub buttons: u32,
}

impl InputState {
    pub fn record(&mut self, event: &InputEvent) {
        self.modifiers = event.modifiers;
        match &event.event {
            Some(Event::Key(k)) if k.pressed => {
                self.keys.insert(k.usage);
            }
            Some(Event::Key(k)) => {
                self.keys.remove(&k.usage);
            }
            Some(Event::Pointer(p)) => self.buttons = p.buttons,
            _ => {}
        }
    }

    pub fn reset(&mut self) -> Self {
        std::mem::take(self)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use sra_protocol::Key;

    #[test]
    fn shortcut_and_input_reset() {
        let event = InputEvent {
            modifiers: SUPER | ALT,
            event: Some(Event::Key(Key {
                usage: 6,
                pressed: true,
            })),
            ..Default::default()
        };
        let mapped = map_shortcut(&event, Platform::Mac, Platform::Windows).unwrap();
        assert_eq!(mapped.modifiers, CTRL | ALT);
        let mut state = InputState::default();
        state.record(&mapped);
        assert!(state.reset().keys.contains(&6));
        assert_eq!(state, InputState::default());
        let switch = InputEvent {
            event: Some(Event::Key(Key {
                usage: 0x2b,
                pressed: true,
            })),
            ..event
        };
        assert!(map_shortcut(&switch, Platform::Mac, Platform::Windows).is_none());
    }

    #[test]
    fn dpi_mapping() {
        let source = Surface {
            origin: (10., 10.),
            logical_size: (100., 50.),
            scale: 2.,
        };
        let target = Surface {
            origin: (-10., 0.),
            logical_size: (80., 60.),
            scale: 1.5,
        };
        assert_eq!(map_point((120., 70.), source, target).unwrap(), (45., 45.));
    }
}
