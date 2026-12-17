//! 32-slot LRU cursor shape cache for deduplicating custom / animated cursor PNG payloads.
//!
//! When a host emits repeated custom cursors (e.g. spinning wait indicators or app-specific
//! icons), `CursorSlotSender` hashes `(png_data, hotspot_x, hotspot_y)` and assigns a slot
//! `1..=32` with a monotonic generation counter. On subsequent cache hits it strips `png_data`
//! and sets `image_omitted = true`, reducing a 10–40 KiB cursor update to ~16 bytes.
//!
//! On the receiving side, `CursorSlotReceiver` transparently stores/restores `png_data`
//! before delivering the `CursorUpdate` to the UI layer, so all clients benefit automatically.

use sha2::{Digest, Sha256};

use crate::protocol::pb;

pub const CURSOR_CACHE_SLOTS: usize = 32;

#[derive(Clone, Default)]
struct SenderSlot {
    hash: [u8; 32],
    generation: u32,
    last_used: u64,
    occupied: bool,
}

/// Host-side 32-slot LRU cursor shape deduplicator.
pub struct CursorSlotSender {
    slots: [SenderSlot; CURSOR_CACHE_SLOTS],
    tick: u64,
}

impl Default for CursorSlotSender {
    fn default() -> Self {
        Self {
            slots: std::array::from_fn(|_| SenderSlot::default()),
            tick: 0,
        }
    }
}

impl CursorSlotSender {
    fn fingerprint(update: &pb::CursorUpdate) -> [u8; 32] {
        let mut h = Sha256::new();
        h.update(&update.png_data);
        h.update(update.hotspot_x.to_bits().to_le_bytes());
        h.update(update.hotspot_y.to_bits().to_le_bytes());
        h.finalize().into()
    }

    /// Annotate an outgoing `CursorUpdate` with `(slot, generation)` and strip `png_data`
    /// on cache hits. Standard named cursors without `png_data` are left untouched.
    pub fn prepare_outgoing(&mut self, update: &mut pb::CursorUpdate) {
        if update.png_data.is_empty() {
            update.slot = 0;
            update.generation = 0;
            update.image_omitted = false;
            return;
        }
        let hash = Self::fingerprint(update);
        self.tick = self.tick.wrapping_add(1);

        // Cache hit: reuse slot and omit PNG bytes
        for (idx, slot) in self.slots.iter_mut().enumerate() {
            if slot.occupied && slot.hash == hash {
                slot.last_used = self.tick;
                update.slot = (idx + 1) as u32;
                update.generation = slot.generation;
                update.image_omitted = true;
                update.png_data.clear();
                return;
            }
        }

        // Cache miss: pick first empty slot or LRU slot
        let victim = self
            .slots
            .iter()
            .enumerate()
            .min_by_key(|(_, s)| if !s.occupied { 0 } else { s.last_used })
            .map(|(i, _)| i)
            .unwrap_or(0);

        let slot = &mut self.slots[victim];
        slot.occupied = true;
        slot.hash = hash;
        slot.generation = slot.generation.wrapping_add(1).max(1);
        slot.last_used = self.tick;

        update.slot = (victim + 1) as u32;
        update.generation = slot.generation;
        update.image_omitted = false;
    }
}

#[derive(Clone, Default)]
struct ReceiverSlot {
    generation: u32,
    png_data: Vec<u8>,
    hotspot_x: f32,
    hotspot_y: f32,
}

/// Client-side 32-slot cursor shape cache that transparently restores omitted `png_data`.
pub struct CursorSlotReceiver {
    slots: [ReceiverSlot; CURSOR_CACHE_SLOTS],
}

impl Default for CursorSlotReceiver {
    fn default() -> Self {
        Self {
            slots: std::array::from_fn(|_| ReceiverSlot::default()),
        }
    }
}

impl CursorSlotReceiver {
    /// Update cache or restore `png_data` for an incoming `CursorUpdate`.
    /// Returns `true` if the update is ready to be delivered to the UI; `false` if an
    /// `image_omitted` reference missed the cache (e.g. generation mismatch).
    pub fn resolve_incoming(&mut self, update: &mut pb::CursorUpdate) -> bool {
        let slot_num = update.slot as usize;
        if slot_num == 0 || slot_num > CURSOR_CACHE_SLOTS {
            return true;
        }
        let entry = &mut self.slots[slot_num - 1];
        if !update.image_omitted && !update.png_data.is_empty() {
            entry.generation = update.generation;
            entry.png_data = update.png_data.clone();
            entry.hotspot_x = update.hotspot_x;
            entry.hotspot_y = update.hotspot_y;
            return true;
        }
        if update.image_omitted {
            if entry.generation == update.generation && !entry.png_data.is_empty() {
                update.png_data = entry.png_data.clone();
                update.hotspot_x = entry.hotspot_x;
                update.hotspot_y = entry.hotspot_y;
                update.image_omitted = false;
                return true;
            }
            return false;
        }
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn custom_cursor(tag: u8) -> pb::CursorUpdate {
        pb::CursorUpdate {
            kind: "custom".into(),
            png_data: vec![tag; 1024],
            hotspot_x: 4.0,
            hotspot_y: 8.0,
            slot: 0,
            generation: 0,
            image_omitted: false,
        }
    }

    #[test]
    fn animated_cursor_deduplicates_and_restores() {
        let mut tx = CursorSlotSender::default();
        let mut rx = CursorSlotReceiver::default();

        // First send of frame A: full PNG sent
        let mut a1 = custom_cursor(0xAA);
        tx.prepare_outgoing(&mut a1);
        assert_eq!(a1.slot, 1);
        assert_eq!(a1.generation, 1);
        assert!(!a1.image_omitted);
        assert_eq!(a1.png_data.len(), 1024);
        assert!(rx.resolve_incoming(&mut a1));
        assert_eq!(a1.png_data.len(), 1024);

        // Second send of frame A: PNG omitted on wire, restored on receiver
        let mut a2 = custom_cursor(0xAA);
        tx.prepare_outgoing(&mut a2);
        assert_eq!(a2.slot, 1);
        assert_eq!(a2.generation, 1);
        assert!(a2.image_omitted);
        assert!(a2.png_data.is_empty());
        assert!(rx.resolve_incoming(&mut a2));
        assert!(!a2.image_omitted);
        assert_eq!(a2.png_data, vec![0xAA; 1024]);
    }

    #[test]
    fn lru_eviction_increments_generation() {
        let mut tx = CursorSlotSender::default();
        let mut rx = CursorSlotReceiver::default();

        // Fill all 32 slots
        for i in 0..CURSOR_CACHE_SLOTS as u8 {
            let mut u = custom_cursor(i);
            tx.prepare_outgoing(&mut u);
            assert!(!u.image_omitted);
            assert!(rx.resolve_incoming(&mut u));
        }

        // 33rd unique cursor evicts slot 1 and bumps generation to 2
        let mut extra = custom_cursor(0xFF);
        tx.prepare_outgoing(&mut extra);
        assert_eq!(extra.slot, 1);
        assert_eq!(extra.generation, 2);
        assert!(!extra.image_omitted);
        assert!(rx.resolve_incoming(&mut extra));

        // Stale reference to slot 1 gen 1 is safely rejected
        let mut stale = pb::CursorUpdate {
            kind: "custom".into(),
            png_data: Vec::new(),
            hotspot_x: 0.0,
            hotspot_y: 0.0,
            slot: 1,
            generation: 1,
            image_omitted: true,
        };
        assert!(!rx.resolve_incoming(&mut stale));
    }
}
