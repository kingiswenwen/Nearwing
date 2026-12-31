//! An allowlist at the wire boundary. The UI cannot submit opaque RustDesk
//! messages. Each command refers to the current display and permission epoch.
use base::message_proto::{
    permission_info::Permission, CaptureDisplays, Clipboard, ClipboardFormat, ControlKey,
    CursorPosition, DisplayInfo, ImageQuality, KeyEvent, KeyboardMode, Message, Misc, MouseEvent,
    OptionMessage, PeerInfo, PermissionInfo, SwitchDisplay,
};
use hbb_common::protobuf::{Message as WireMessage, UnknownValueRef};
use serde::{Deserialize, Serialize};

// Nearwing extensions are carried inside the authenticated LoginRequest and
// PeerInfo. Stock and older peers ignore unknown protobuf fields. In particular
// permitting a manual transfer never implies consent to watch a pasteboard.
#[derive(Clone, Copy)]
pub(crate) struct OptIn(u32, &'static [u8]);
pub(crate) const AUTO_CLIPBOARD: OptIn = OptIn(49001, b"Nearwing/auto-clipboard/v1");
pub(crate) const UNATTENDED_AUDIO: OptIn = OptIn(49002, b"Nearwing/unattended-audio/v1");

impl OptIn {
    pub(crate) fn enable(self, msg: &mut impl WireMessage) {
        msg.mut_unknown_fields()
            .add_length_delimited(self.0, self.1.to_vec());
    }

    pub(crate) fn enabled(self, msg: &impl WireMessage) -> bool {
        let mut fields = msg.unknown_fields().iter().filter(|(n, _)| *n == self.0);
        matches!(
            (fields.next(), fields.next()),
            (Some((_, UnknownValueRef::LengthDelimited(value))), None) if value == self.1
        )
    }
}

pub(crate) const TEXT_LIMIT: usize = 64 * 1024;
const MAX_DISPLAYS: usize = 32;
pub const MAX_COMMAND: usize = 400 * 1024; // JSON can escape each byte as six characters.

#[derive(Deserialize, Debug, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum FileOperation {
    Reload,
    Open,
    Parent,
    Upload,
    Download,
    Cancel,
}

#[derive(Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase", deny_unknown_fields)]
pub enum Command {
    #[serde(skip)]
    Secret {
        second: bool,
        value: zeroize::Zeroizing<Vec<u8>>,
    },
    Files {
        epoch: u64,
        action: FileOperation,
        index: Option<usize>,
        path: Option<std::path::PathBuf>,
    },
    Pointer {
        epoch: u64,
        mask: i32,
        x: i32,
        y: i32,
        width: i32,
        height: i32,
        modifiers: u8,
    },
    Scroll {
        epoch: u64,
        x: i32,
        y: i32,
    },
    Key {
        epoch: u64,
        code: u16,
        down: bool,
    },
    Text {
        epoch: u64,
        text: String,
    },
    Clipboard {
        epoch: u64,
        text: String,
    },
    StopClipboard {
        epoch: u64,
    },
    Switch {
        epoch: u64,
        index: i32,
    },
    Release {
        epoch: u64,
    },
    Quality {
        epoch: u64,
        quality: String,
    },
    Mute {
        epoch: u64,
    },
    Refresh {
        epoch: u64,
    },
}

#[derive(Clone, Serialize)]
pub struct Available {
    pub epoch: u64,
    pub keyboard: bool,
    pub clipboard: bool,
    #[serde(rename = "autoClipboard")]
    pub auto_clipboard: bool,
    pub current: i32,
    pub screens: Vec<Screen>,
}

#[derive(Clone, Serialize)]
pub struct Screen {
    index: i32,
    width: i32,
    height: i32,
    #[serde(skip)]
    embedded: bool,
    #[serde(skip)]
    x: i32,
    #[serde(skip)]
    y: i32,
}

impl Screen {
    fn new(index: i32, x: i32, y: i32, width: i32, height: i32) -> Option<Self> {
        if index < 0
            || index >= MAX_DISPLAYS as i32
            || !(1..=32768).contains(&width)
            || !(1..=32768).contains(&height)
        {
            return None;
        }
        x.checked_add(width)?;
        y.checked_add(height)?;
        Some(Self {
            embedded: false,
            index,
            width,
            height,
            x,
            y,
        })
    }

    fn from_display(index: usize, d: &DisplayInfo) -> Option<Self> {
        let mut screen = Self::new(index as i32, d.x, d.y, d.width, d.height)?;
        screen.embedded = d.cursor_embedded;
        Some(screen)
    }

    fn position(&self, x: i32, y: i32, w: i32, h: i32) -> Option<(i32, i32)> {
        if !(1..=32768).contains(&w)
            || !(1..=32768).contains(&h)
            || !(0..w).contains(&x)
            || !(0..h).contains(&y)
        {
            return None;
        }
        // Upstream applies Retina scaling at the host. Only offset and map
        // the decoded image to the physical display rectangle here.
        Some((
            self.x + (x * self.width / w),
            self.y + (y * self.height / h),
        ))
    }
}

pub(crate) fn quality_option(value: &str) -> Option<ImageQuality> {
    match value {
        "sharp" => Some(ImageQuality::Best),
        "smooth" | "economy" => Some(ImageQuality::Low),
        "balanced" => Some(ImageQuality::Balanced),
        _ => None,
    }
}

fn mouse(mask: i32, x: i32, y: i32, flags: u8) -> Message {
    let mut event = MouseEvent {
        mask,
        x,
        y,
        ..Default::default()
    };
    for (bit, key) in [
        (1, ControlKey::Shift),
        (2, ControlKey::Control),
        (4, ControlKey::Alt),
        (8, ControlKey::Meta),
    ] {
        if flags & bit != 0 {
            event.modifiers.push(key.into());
        }
    }
    let mut msg = Message::new();
    msg.set_mouse_event(event);
    msg
}

fn physical(code: u16, down: bool) -> Message {
    let mut event = KeyEvent {
        down,
        mode: KeyboardMode::Map.into(),
        ..Default::default()
    };
    event.set_chr(u32::from(code));
    let mut msg = Message::new();
    msg.set_key_event(event);
    msg
}

fn misc(make: impl FnOnce(&mut Misc)) -> Message {
    let mut value = Misc::new();
    make(&mut value);
    let mut msg = Message::new();
    msg.set_misc(value);
    msg
}

pub struct Controls {
    want_input: bool,
    want_clipboard: bool,
    auto_clipboard: bool,
    approved: bool,
    mac: bool,
    peer_keyboard: bool,
    peer_clipboard: bool,
    epoch: u64,
    screens: Vec<Screen>,
    current: i32,
    has_frame: bool,
    keys: Vec<u16>,
    buttons: Vec<i32>,
    last_pointer: (i32, i32),
}

impl Controls {
    pub fn new(input: bool, clipboard: bool) -> Self {
        // Desktop RustDesk sends an initial PermissionInfo only for disabled
        // capabilities; peer approval is a separate, mandatory condition.
        Self {
            want_input: input,
            want_clipboard: clipboard,
            auto_clipboard: false,
            approved: false,
            mac: false,
            peer_keyboard: true,
            peer_clipboard: true,
            epoch: 0,
            screens: vec![],
            current: 0,
            has_frame: false,
            keys: vec![],
            buttons: vec![],
            last_pointer: (0, 0),
        }
    }

    fn keyboard(&self) -> bool {
        self.approved
            && self.want_input
            && self.mac
            && self.peer_keyboard
            && self.screens.iter().any(|s| s.index == self.current)
    }
    fn clipboard(&self) -> bool {
        self.keyboard() && self.want_clipboard && self.peer_clipboard
    }
    pub fn epoch(&self) -> u64 {
        self.epoch
    }
    pub fn available(&self) -> Available {
        Available {
            epoch: self.epoch,
            keyboard: self.keyboard(),
            clipboard: self.clipboard(),
            auto_clipboard: self.clipboard() && self.auto_clipboard,
            current: self.current,
            screens: self.screens.clone(),
        }
    }
    // Only the initial login response may negotiate automatic exchange.
    // A later PeerInfo can update displays but cannot add permissions.
    pub(crate) fn login_approved(&mut self, peer: &PeerInfo, automatic: bool) {
        self.approved(peer);
        self.auto_clipboard = automatic && self.clipboard() && AUTO_CLIPBOARD.enabled(peer);
    }
    pub fn approved(&mut self, peer: &PeerInfo) {
        self.approved = true;
        self.mac = matches!(peer.platform.as_str(), "Mac OS" | "macOS" | "MacOS");
        self.screens = peer
            .displays
            .iter()
            .take(MAX_DISPLAYS)
            .enumerate()
            .filter_map(|(index, d)| Screen::from_display(index, d))
            .collect();
        self.current = if self.screens.iter().any(|s| s.index == peer.current_display) {
            peer.current_display
        } else {
            self.screens.first().map_or(0, |s| s.index)
        };
        self.has_frame = false;
        self.epoch += 1;
    }
    // macOS RustDesk rejects even key-up events after revocation. Only a
    // disconnect resets the host's input handler when a button was held.
    pub fn must_reset(&self, value: &PermissionInfo) -> bool {
        !value.enabled
            && value.permission.enum_value() == Ok(Permission::Keyboard)
            && (!self.keys.is_empty() || !self.buttons.is_empty())
    }
    pub fn permission(&mut self, value: &PermissionInfo) -> bool {
        let target = match value.permission.enum_value() {
            Ok(Permission::Keyboard) => &mut self.peer_keyboard,
            Ok(Permission::Clipboard) => &mut self.peer_clipboard,
            _ => return false,
        };
        if *target == value.enabled {
            return false;
        }
        *target = value.enabled;
        if !value.enabled {
            self.auto_clipboard = false;
        }
        self.epoch += 1;
        if !self.keyboard() {
            self.keys.clear();
            self.buttons.clear();
        }
        true
    }
    pub fn changed_display(&mut self, change: &SwitchDisplay) -> bool {
        if change.display != self.current {
            return false;
        }
        let Some(screen) = Screen::new(
            change.display,
            change.x,
            change.y,
            change.width,
            change.height,
        ) else {
            return false;
        };
        let Some(old) = self.screens.iter_mut().find(|s| s.index == change.display) else {
            return false;
        };
        *old = screen;
        old.embedded = change.cursor_embedded;
        self.has_frame = false;
        self.epoch += 1;
        true
    }
    pub fn cursor(&self, cursor: &CursorPosition) -> Option<(i32, i32)> {
        let d = self
            .screens
            .iter()
            .find(|d| d.index == self.current && !d.embedded)?;
        let x = cursor.x.checked_sub(d.x)?;
        let y = cursor.y.checked_sub(d.y)?;
        ((0..d.width).contains(&x) && (0..d.height).contains(&y)).then_some((x, y))
    }
    pub fn video(&mut self, display: i32) -> bool {
        if !self.approved || display != self.current {
            return false;
        }
        self.has_frame = true;
        true
    }
    pub fn release(&mut self) -> Vec<Message> {
        // End a drag at the last transmitted point, even during a display switch.
        let (x, y) = self.last_pointer;
        let mut messages: Vec<_> = self
            .buttons
            .drain(..)
            .rev()
            .map(|b| mouse(b + 1, x, y, 0))
            .collect();
        messages.extend(self.keys.drain(..).rev().map(|code| physical(code, false)));
        messages
    }
    pub fn receive_clipboard(&self, cb: &Clipboard) -> Option<String> {
        (self.clipboard() && (!self.auto_clipboard || self.has_frame))
            .then(|| clipboard_text(cb))
            .flatten()
    }

    pub fn command(&mut self, command: Command) -> Vec<Message> {
        use Command::*;
        let epoch = match &command {
            Files { .. } | Secret { .. } => return vec![],
            Pointer { epoch, .. }
            | Scroll { epoch, .. }
            | Key { epoch, .. }
            | Text { epoch, .. }
            | Clipboard { epoch, .. }
            | StopClipboard { epoch }
            | Switch { epoch, .. }
            | Mute { epoch }
            | Release { epoch }
            | Quality { epoch, .. }
            | Refresh { epoch } => *epoch,
        };
        if !self.approved || epoch != self.epoch {
            return vec![];
        }
        match command {
            StopClipboard { .. } if self.want_clipboard => {
                self.want_clipboard = false;
                self.auto_clipboard = false;
                self.peer_clipboard = false;
                self.epoch += 1;
                let mut messages = self.release();
                messages.push(misc(|m| {
                    m.set_option(OptionMessage {
                        disable_clipboard: base::message_proto::option_message::BoolOption::Yes
                            .into(),
                        ..Default::default()
                    })
                }));
                messages
            }
            Mute { .. } => vec![misc(|m| {
                m.set_option(OptionMessage {
                    disable_audio: base::message_proto::option_message::BoolOption::Yes.into(),
                    ..Default::default()
                })
            })],
            Release { .. } => self.release(),
            Quality { quality, .. } => {
                let Some(image_quality) = quality_option(&quality) else {
                    return vec![];
                };
                vec![misc(|m| {
                    m.set_option(OptionMessage {
                        image_quality: image_quality.into(),
                        ..Default::default()
                    })
                })]
            }
            Refresh { .. } => vec![misc(|m| m.set_refresh_video(true))],
            Switch { index, .. }
                if index != self.current && self.screens.iter().any(|s| s.index == index) =>
            {
                let mut msgs = self.release();
                self.current = index;
                self.epoch += 1;
                self.has_frame = false;
                msgs.push(misc(|m| {
                    m.set_switch_display(SwitchDisplay {
                        display: index,
                        ..Default::default()
                    })
                }));
                msgs.push(misc(|m| {
                    m.set_capture_displays(CaptureDisplays {
                        set: vec![index],
                        ..Default::default()
                    })
                }));
                msgs
            }
            _ if !self.keyboard() || !self.has_frame => vec![],
            Pointer {
                mask,
                x,
                y,
                width,
                height,
                modifiers,
                ..
            } if matches!(mask, 0 | 9 | 10 | 17 | 18) && modifiers <= 15 => {
                let Some((x, y)) = self
                    .screens
                    .iter()
                    .find(|s| s.index == self.current)
                    .and_then(|s| s.position(x, y, width, height))
                else {
                    return vec![];
                };
                if mask & 7 == 1 {
                    if self.buttons.contains(&mask) {
                        return vec![];
                    }
                    self.buttons.push(mask);
                } else if mask != 0 {
                    let Some(i) = self.buttons.iter().position(|b| *b == mask - 1) else {
                        return vec![];
                    };
                    self.buttons.remove(i);
                }
                self.last_pointer = (x, y);
                if mask == 0 {
                    return vec![mouse(0, x, y, modifiers)];
                }
                // RustDesk uses the last move position for a button transition.
                vec![mouse(0, x, y, modifiers), mouse(mask, x, y, modifiers)]
            }
            Scroll { x, y, .. } if (-512..=512).contains(&x) && (-512..=512).contains(&y) => {
                vec![mouse(3, x, y, 0)]
            }
            Key { code, down, .. } if code < 128 => {
                if down {
                    if !self.keys.contains(&code) {
                        self.keys.push(code);
                    }
                } else {
                    let Some(i) = self.keys.iter().position(|k| *k == code) else {
                        return vec![];
                    };
                    self.keys.remove(i);
                }
                vec![physical(code, down)]
            }
            Text { text, .. } if !text.is_empty() && text.len() <= 4096 && !text.contains('\0') => {
                let mut key = KeyEvent::new();
                key.set_seq(text);
                let mut msg = Message::new();
                msg.set_key_event(key);
                vec![msg]
            }
            Clipboard { text, .. }
                if self.clipboard()
                    && !text.is_empty()
                    && text.len() <= TEXT_LIMIT
                    && !text.contains('\0') =>
            {
                let mut msg = Message::new();
                msg.set_clipboard(base::message_proto::Clipboard {
                    content: text.into_bytes().into(),
                    ..Default::default()
                });
                vec![msg]
            }
            _ => vec![],
        }
    }
}

pub(crate) fn clipboard_text(cb: &Clipboard) -> Option<String> {
    if cb.format.enum_value().ok()? != ClipboardFormat::Text || cb.content.len() > TEXT_LIMIT {
        return None;
    }
    let bytes = if cb.compress {
        zstd::bulk::decompress(&cb.content, TEXT_LIMIT).ok()?
    } else {
        cb.content.to_vec()
    };
    let text = String::from_utf8(bytes).ok()?;
    (!text.is_empty() && !text.contains('\0')).then_some(text)
}
