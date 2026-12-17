//! Port of src/starling/act/mapping.py (Starling @ e369e3e, MIT, Copyright (c) 2026 Starling contributors).
//!
//! Screenshot pixels <-> global display points. Pure math, unit tested.
//!
//! The model sees a downscaled screenshot of one display (W x H pixels). CGEvent
//! wants Quartz global points: origin at the main display's top-left, Y down,
//! secondary displays offset by their bounds origin (which can be negative).
//! Retina is handled by mapping to points, never backing pixels. No Y flip is
//! needed because Quartz global space is already top-left based (AppKit's
//! NSScreen space is the bottom-left one).

use crate::clock::round_to;
use crate::types::{DisplayGeometry, Frame};

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Mapping {
    pub shot_w: i64,
    pub shot_h: i64,
    pub origin_x: f64,
    pub origin_y: f64,
    pub width_pt: f64,
    pub height_pt: f64,
    pub display_id: i64,
}

impl Mapping {
    /// `Mapping(shot_w, shot_h, origin_x, origin_y, width_pt, height_pt)` (display 0).
    pub fn new(shot_w: i64, shot_h: i64, origin_x: f64, origin_y: f64, width_pt: f64, height_pt: f64) -> Mapping {
        Mapping {
            shot_w,
            shot_h,
            origin_x,
            origin_y,
            width_pt,
            height_pt,
            display_id: 0,
        }
    }

    pub fn for_frame(frame: &Frame) -> Mapping {
        let d = frame.display.unwrap_or(DisplayGeometry {
            display_id: 0,
            x: 0.0,
            y: 0.0,
            width_pt: frame.width as f64,
            height_pt: frame.height as f64,
            scale: 1.0,
            is_main: true,
        });
        Mapping {
            shot_w: frame.width,
            shot_h: frame.height,
            origin_x: d.x,
            origin_y: d.y,
            width_pt: d.width_pt,
            height_pt: d.height_pt,
            display_id: d.display_id,
        }
    }

    /// Screenshot pixel -> global point, rounded to 0.1, the pixel clamped into the screenshot.
    pub fn to_global(&self, x: f64, y: f64) -> (f64, f64) {
        self.try_to_global(x, y).unwrap_or((f64::NAN, f64::NAN))
    }

    /// [`Mapping::to_global`], with Python's ZeroDivisionError for an empty screenshot.
    pub fn try_to_global(&self, x: f64, y: f64) -> Result<(f64, f64), String> {
        let x = x.max(0.0).min((self.shot_w - 1) as f64);
        let y = y.max(0.0).min((self.shot_h - 1) as f64);
        if self.shot_w == 0 || self.shot_h == 0 {
            return Err("float division by zero".into());
        }
        let gx = self.origin_x + (x + 0.5) * self.width_pt / self.shot_w as f64;
        let gy = self.origin_y + (y + 0.5) * self.height_pt / self.shot_h as f64;
        Ok((round_to(gx, 1), round_to(gy, 1)))
    }

    /// Global point -> screenshot pixel, or None if not on this display.
    pub fn to_shot(&self, gx: f64, gy: f64) -> Option<(i64, i64)> {
        let (lx, ly) = (gx - self.origin_x, gy - self.origin_y);
        if !(0.0 <= lx && lx < self.width_pt && 0.0 <= ly && ly < self.height_pt) {
            return None;
        }
        Some((
            (lx * self.shot_w as f64 / self.width_pt) as i64,
            (ly * self.shot_h as f64 / self.height_pt) as i64,
        ))
    }

    pub fn scale_delta(&self, dx: f64, dy: f64) -> (f64, f64) {
        (
            dx * self.width_pt / self.shot_w as f64,
            dy * self.height_pt / self.shot_h as f64,
        )
    }
}
