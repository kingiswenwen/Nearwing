use crate::{upstream::ConnectionRoundState, ImageFormat, ImageRgb};
use std::sync::{Arc, Mutex, Weak};

#[repr(u8)]
#[derive(Debug, PartialEq, Eq, Copy, Clone)]
pub enum Stage {
    Closed = 0,
    Connecting = 1,
    Connected = 2,
    Disconnected = 3,
}

struct State {
    upstream: ConnectionRoundState,
    generation: u32,
    ended: bool,
    presenting: bool,
    latest: Option<Pixels>,
    spare: Vec<u8>,
}

impl State {
    fn reset(&mut self) {
        self.presenting = false;
        self.latest = None;
        self.spare = Vec::new();
    }
}

pub struct Session(Arc<Mutex<State>>);

/// A callback never keeps a window's session alive. Retries invalidate older callbacks.
#[derive(Clone)]
pub struct Attempt {
    state: Weak<Mutex<State>>,
    generation: u32,
}

impl Session {
    pub fn new() -> Self {
        let mut upstream = ConnectionRoundState::default();
        let generation = upstream.new_round();
        Self(Arc::new(Mutex::new(State {
            upstream,
            generation,
            ended: false,
            presenting: false,
            latest: None,
            spare: Vec::new(),
        })))
    }

    pub fn attempt(&self) -> Attempt {
        let generation = self.0.lock().map_or(0, |state| state.generation);
        Attempt {
            state: Arc::downgrade(&self.0),
            generation,
        }
    }

    pub fn retry(&self) -> Option<Attempt> {
        let mut state = self.0.lock().ok()?;
        state.generation.checked_add(1)?;
        state.generation = state.upstream.new_round();
        state.ended = false;
        state.reset();
        Some(Attempt {
            state: Arc::downgrade(&self.0),
            generation: state.generation,
        })
    }
}

impl Default for Session {
    fn default() -> Self {
        Self::new()
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        // A producer may have upgraded its Weak just before the owner went away.
        if let Ok(mut state) = self.0.lock() {
            state.generation = 0;
            state.reset();
        }
    }
}

impl Attempt {
    fn with_current<R>(&self, run: impl FnOnce(&mut State) -> R) -> Option<R> {
        let shared = self.state.upgrade()?;
        let mut state = shared.lock().ok()?;
        if self.generation == 0 || state.generation != self.generation {
            return None;
        }
        Some(run(&mut state))
    }

    pub fn stage(&self) -> Stage {
        self.with_current(|state| {
            if state.ended {
                Stage::Disconnected
            } else if state.upstream.is_connected() {
                Stage::Connected
            } else {
                Stage::Connecting
            }
        })
        .unwrap_or(Stage::Closed)
    }

    /// Called only by the trusted Rust adapter after the upstream authentication step.
    pub fn authenticated(&self) -> bool {
        self.with_current(|state| {
            if state.ended {
                return false;
            }
            state.upstream.set_connected();
            true
        })
        .unwrap_or(false)
    }

    pub fn disconnected(&self) -> bool {
        self.with_current(|state| {
            if state.ended || !state.upstream.set_disconnected(self.generation) {
                return false;
            }
            state.ended = true;
            state.reset();
            true
        })
        .unwrap_or(false)
    }

    /// Exchange the decoder's Vec with the mailbox. Never queue obsolete display frames.
    pub fn submit(&self, image: &mut ImageRgb) -> bool {
        let Some(stride) = checked_stride(image) else {
            return false;
        };
        self.with_current(|state| {
            if !state.upstream.is_connected() {
                return false;
            }
            let mut reusable = match state.latest.take() {
                Some(previous) => previous.data,
                None => std::mem::take(&mut state.spare),
            };
            // A downscale can leave oversized allocations on either side of
            // the swap. Keep the initialized length for steady-size frames so
            // resizing the decoder buffer won't zero a whole image each time.
            let capacity_limit = image.raw.len() * 2;
            if image.raw.capacity() > capacity_limit {
                image.raw.shrink_to_fit();
            }
            if reusable.capacity() > capacity_limit {
                reusable = Vec::new();
            }
            let data = std::mem::replace(&mut image.raw, reusable);
            state.latest = Some(Pixels {
                width: image.w,
                height: image.h,
                stride,
                data,
            });
            true
        })
        .unwrap_or(false)
    }

    pub fn take_frame(&self) -> Option<Frame> {
        let pixels = self.with_current(|state| {
            if state.presenting {
                return None;
            }
            let pixels = state.latest.take()?;
            state.presenting = true;
            Some(pixels)
        })??;
        Some(Frame {
            pixels,
            owner: self.clone(),
        })
    }
}

fn checked_stride(image: &ImageRgb) -> Option<usize> {
    // RustDesk's macOS ImageFormat::ARGB is BGRA in little-endian memory.
    if !matches!(image.fmt(), ImageFormat::ARGB)
        || !matches!(image.align(), 1 | 64)
        || image.w == 0
        || image.h == 0
    {
        return None;
    }
    let mask = image.align() - 1;
    let stride = image.w.checked_mul(4)?.checked_add(mask)? & !mask;
    let bytes = stride.checked_mul(image.h)?;
    (bytes == image.raw.len() && bytes <= 128 * 1024 * 1024).then_some(stride)
}

struct Pixels {
    width: usize,
    height: usize,
    stride: usize,
    data: Vec<u8>,
}

/// Holds the decoder's allocation for the duration of one presentation.
pub struct Frame {
    pixels: Pixels,
    owner: Attempt,
}

impl Frame {
    pub fn width(&self) -> usize {
        self.pixels.width
    }
    pub fn height(&self) -> usize {
        self.pixels.height
    }
    pub fn stride(&self) -> usize {
        self.pixels.stride
    }
    pub fn bytes(&self) -> &[u8] {
        &self.pixels.data
    }
}

impl Drop for Frame {
    fn drop(&mut self) {
        self.owner.with_current(|state| {
            state.presenting = false;
            if state.upstream.is_connected() && state.latest.is_none() && state.spare.is_empty() {
                state.spare = std::mem::take(&mut self.pixels.data);
            }
        });
    }
}
