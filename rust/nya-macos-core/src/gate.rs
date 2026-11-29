//! Per-slot keyframe gate: drops inter-frames after a gap until the next keyframe.

use std::collections::HashMap;
use std::time::{Duration, Instant};

use nya_proto::frame::VideoFrameHeader;

const KEYFRAME_REQ_COOLDOWN: Duration = Duration::from_millis(500);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Admit {
    Pass,
    Drop,
    DropAndRequestKeyframe,
}

#[derive(Default)]
struct SlotGate {
    waiting_keyframe: bool,
    last_frame_id: Option<u64>,
    last_stream_id: Option<u64>,
    last_req: Option<Instant>,
}

#[derive(Default)]
pub struct MultiSlotGate {
    slots: HashMap<u32, SlotGate>,
}

impl MultiSlotGate {
    pub fn admit(&mut self, slot: u32, stream_id: u64, h: &VideoFrameHeader, now: Instant) -> Admit {
        let g = self.slots.entry(slot).or_insert_with(|| SlotGate {
            waiting_keyframe: true,
            ..Default::default()
        });
        let is_key = h.is_keyframe();
        if g.last_stream_id != Some(stream_id) {
            g.last_stream_id = Some(stream_id);
            g.last_frame_id = None;
            g.waiting_keyframe = true;
        }
        if is_key {
            g.waiting_keyframe = false;
            g.last_frame_id = Some(h.frame_id);
            return Admit::Pass;
        }
        let gap = g
            .last_frame_id
            .is_some_and(|prev| h.frame_id > prev.saturating_add(1));
        if g.waiting_keyframe || gap {
            g.waiting_keyframe = true;
            if g.last_req.is_none_or(|t| now.duration_since(t) >= KEYFRAME_REQ_COOLDOWN) {
                g.last_req = Some(now);
                return Admit::DropAndRequestKeyframe;
            }
            return Admit::Drop;
        }
        g.last_frame_id = Some(h.frame_id);
        Admit::Pass
    }

    pub fn lost(&mut self, slot: u32, now: Instant) -> bool {
        let g = self.slots.entry(slot).or_default();
        g.waiting_keyframe = true;
        if g.last_req.is_none_or(|t| now.duration_since(t) >= KEYFRAME_REQ_COOLDOWN) {
            g.last_req = Some(now);
            true
        } else {
            false
        }
    }
}
