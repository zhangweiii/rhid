//! Protocol objects owned by a single native surface. GTK/SDL pump the shared
//! display, while our private queue observes actual grants and revocations.
use raw_window_handle::{HasDisplayHandle, HasWindowHandle, RawDisplayHandle, RawWindowHandle};
use std::{collections::VecDeque, error::Error};
use wayland_backend::client::{Backend, ObjectId};
use wayland_client::{
    Connection, Dispatch, EventQueue, Proxy, QueueHandle, WEnum, delegate_noop,
    globals::{GlobalList, GlobalListContents, registry_queue_init},
    protocol::{
        wl_keyboard::{self, WlKeyboard},
        wl_pointer::{self, WlPointer},
        wl_registry,
        wl_seat::{self, WlSeat},
        wl_surface::WlSurface,
    },
};
use wayland_protocols::wp::{
    keyboard_shortcuts_inhibit::zv1::client::{
        zwp_keyboard_shortcuts_inhibit_manager_v1::ZwpKeyboardShortcutsInhibitManagerV1 as KeyboardManager,
        zwp_keyboard_shortcuts_inhibitor_v1::{
            Event as KeyboardEvent, ZwpKeyboardShortcutsInhibitorV1 as Inhibitor,
        },
    },
    pointer_constraints::zv1::client::{
        zwp_locked_pointer_v1::{Event as LockEvent, ZwpLockedPointerV1 as Lock},
        zwp_pointer_constraints_v1::{Lifetime, ZwpPointerConstraintsV1 as Constraints},
    },
    relative_pointer::zv1::client::{
        zwp_relative_pointer_manager_v1::ZwpRelativePointerManagerV1 as RelativeManager,
        zwp_relative_pointer_v1::{Event as MotionEvent, ZwpRelativePointerV1 as Relative},
    },
};

#[derive(Debug, Default, PartialEq, Eq, Clone, Copy)]
pub enum Grant {
    #[default]
    Pending,
    Active,
    Revoked,
}

#[derive(Clone, Copy, Default)]
pub struct Grants {
    pub focus: Grant,
    pub keyboard: Grant,
    pub pointer: Grant,
}

pub(crate) enum InputEvent {
    Motion(f32, f32),
    Wheel(f32),
    Button(u8, bool),
    Enter(u8),
    Key { usage: i32, down: bool, mods: u8 },
}

// Pointer and keyboard events must share the *same* event queue. Reading
// deltas separately from the buttons would move the start/end of a drag.
#[derive(Default)]
struct State {
    grants: Grants,
    pointer_focus: bool,
    events: VecDeque<InputEvent>,
    mods: u8,
    discrete: bool,
}

impl State {
    fn grants(&self) -> Grants {
        // A compositor can grant the lock before routing buttons to this
        // surface. Wait for both notifications, whichever arrives first.
        let mut grants = self.grants;
        if grants.pointer == Grant::Active && !self.pointer_focus {
            grants.pointer = Grant::Pending;
        }
        grants
    }

    fn key(&mut self, code: u32, down: bool) {
        let Some(usage) = rhid_core::evdev_usage(code) else {
            return;
        };
        if (224..=231).contains(&usage) {
            let bit = 1 << (usage - 224);
            if down {
                self.mods |= bit;
            } else {
                self.mods &= !bit;
            }
        }
        self.events.push_back(InputEvent::Key {
            usage,
            down,
            mods: self.mods,
        });
    }
}

impl Dispatch<WlKeyboard, ()> for State {
    fn event(
        state: &mut Self,
        _: &WlKeyboard,
        event: wl_keyboard::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        use wl_keyboard::{Event, KeyState};
        match event {
            Event::Enter { keys, .. } if state.grants.focus != Grant::Revoked => {
                state.grants.focus = Grant::Active;
                state.mods = keys
                    .as_chunks::<4>()
                    .0
                    .iter()
                    .filter_map(|code| rhid_core::evdev_usage(u32::from_ne_bytes(*code)))
                    .filter(|usage| (224..=231).contains(usage))
                    .fold(0, |mods, usage| mods | (1 << (usage - 224)));
                state.events.push_back(InputEvent::Enter(state.mods));
            }
            Event::Key {
                key,
                state: WEnum::Value(value),
                ..
            } => state.key(key, value == KeyState::Pressed),
            Event::Leave { .. } => {
                state.events.clear();
                state.mods = 0;
                state.grants.focus = Grant::Revoked;
            }
            _ => {}
        }
    }
}

impl Dispatch<WlSeat, bool> for State {
    fn event(
        state: &mut Self,
        _: &WlSeat,
        event: wl_seat::Event,
        mouse: &bool,
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        if let wl_seat::Event::Capabilities {
            capabilities: WEnum::Value(caps),
        } = event
            && (!caps.contains(wl_seat::Capability::Keyboard)
                || (*mouse && !caps.contains(wl_seat::Capability::Pointer)))
        {
            state.grants.focus = Grant::Revoked;
            state.grants.keyboard = Grant::Revoked;
        }
    }
}
delegate_noop!(State: ignore KeyboardManager);
delegate_noop!(State: ignore Constraints);
delegate_noop!(State: ignore RelativeManager);

impl Dispatch<wl_registry::WlRegistry, GlobalListContents> for State {
    fn event(
        _: &mut Self,
        _: &wl_registry::WlRegistry,
        _: wl_registry::Event,
        _: &GlobalListContents,
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
    }
}

impl Dispatch<WlPointer, ()> for State {
    fn event(
        state: &mut Self,
        pointer: &WlPointer,
        event: wl_pointer::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        use wl_pointer::{Axis, ButtonState, Event};
        match event {
            Event::Enter { serial, .. } => {
                state.pointer_focus = true;
                pointer.set_cursor(serial, None, 0, 0);
            }
            Event::Leave { .. } => state.pointer_focus = false,
            Event::Button {
                button,
                state: WEnum::Value(value),
                ..
            } if (0x110..=0x114).contains(&button) => {
                state.events.push_back(InputEvent::Button(
                    1 << (button - 0x110),
                    value == ButtonState::Pressed,
                ));
            }
            Event::AxisDiscrete {
                axis: WEnum::Value(Axis::VerticalScroll),
                discrete,
            } => {
                state.discrete = true;
                state
                    .events
                    .push_back(InputEvent::Wheel(-(discrete as f32)));
            }
            Event::Axis {
                axis: WEnum::Value(Axis::VerticalScroll),
                value,
                ..
            } if !state.discrete => {
                state
                    .events
                    .push_back(InputEvent::Wheel(-value as f32 / 10.));
            }
            Event::Frame => state.discrete = false,
            _ => {}
        }
    }
}

impl Dispatch<Lock, ()> for State {
    fn event(
        state: &mut Self,
        _: &Lock,
        event: LockEvent,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        state.grants.pointer =
            if state.grants.pointer != Grant::Revoked && matches!(event, LockEvent::Locked) {
                Grant::Active
            } else {
                Grant::Revoked
            };
    }
}

impl Dispatch<Relative, ()> for State {
    fn event(
        state: &mut Self,
        _: &Relative,
        event: MotionEvent,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        if state.grants().pointer == Grant::Active
            && let MotionEvent::RelativeMotion { dx, dy, .. } = event
        {
            state
                .events
                .push_back(InputEvent::Motion(dx as f32, dy as f32));
        }
    }
}

impl Dispatch<Inhibitor, ()> for State {
    fn event(
        state: &mut Self,
        _: &Inhibitor,
        event: KeyboardEvent,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        if state.grants.keyboard != Grant::Revoked {
            state.grants.keyboard = if matches!(event, KeyboardEvent::Active) {
                Grant::Active
            } else {
                Grant::Revoked
            };
        }
    }
}

// When more than one seat exists, ask which keyboard actually focuses this
// surface. These temporary listeners never process key presses.
#[derive(Default)]
struct Seats {
    members: Vec<(WlSeat, Option<WlKeyboard>)>,
    focused: std::collections::HashSet<u32>,
    surface: u32,
    mouse: bool,
}

impl Dispatch<WlSeat, u32> for Seats {
    fn event(
        state: &mut Self,
        seat: &WlSeat,
        event: wl_seat::Event,
        name: &u32,
        _: &Connection,
        handle: &QueueHandle<Self>,
    ) {
        if let wl_seat::Event::Capabilities {
            capabilities: WEnum::Value(caps),
        } = event
        {
            let Some((_, keyboard)) = state.members.iter_mut().find(|(s, _)| s == seat) else {
                return;
            };
            let usable = caps.contains(wl_seat::Capability::Keyboard)
                && (!state.mouse || caps.contains(wl_seat::Capability::Pointer));
            if usable && keyboard.is_none() {
                *keyboard = Some(seat.get_keyboard(handle, *name));
            } else if !usable && let Some(old) = keyboard.take() {
                old.release();
                state.focused.remove(name);
            }
        }
    }
}

impl Dispatch<WlKeyboard, u32> for Seats {
    fn event(
        state: &mut Self,
        _: &WlKeyboard,
        event: wl_keyboard::Event,
        name: &u32,
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        match event {
            wl_keyboard::Event::Enter { surface, .. }
                if surface.id().protocol_id() == state.surface =>
            {
                state.focused.insert(*name);
            }
            wl_keyboard::Event::Leave { .. } => {
                state.focused.remove(name);
            }
            _ => {}
        }
    }
}

impl Drop for Seats {
    fn drop(&mut self) {
        for (seat, keyboard) in self.members.drain(..) {
            if let Some(keyboard) = keyboard {
                keyboard.release();
            }
            seat.release();
        }
    }
}

fn focused_seat(
    conn: &Connection,
    globals: &GlobalList,
    surface: &WlSurface,
    mouse: bool,
) -> Result<u32, Box<dyn Error>> {
    let names = globals.contents().with_list(|list| {
        list.iter()
            .filter(|g| g.interface == "wl_seat" && g.version >= 5)
            .map(|g| g.name)
            .collect::<Vec<_>>()
    });
    let mut queue = conn.new_event_queue::<Seats>();
    let handle = queue.handle();
    let mut seats = Seats {
        surface: surface.id().protocol_id(),
        mouse,
        members: names
            .into_iter()
            .map(|name| (globals.registry().bind(name, 5, &handle, name), None))
            .collect(),
        focused: Default::default(),
    };
    queue.roundtrip(&mut seats)?; // seat capabilities
    queue.roundtrip(&mut seats)?; // keyboard focus
    if seats.focused.len() == 1 {
        return Ok(*seats.focused.iter().next().unwrap());
    }
    Err("无法确定唯一聚焦 RHID 的 Wayland 输入席位".into())
}

pub enum Purpose {
    Editor,
    Control { mouse: bool, inhibit: bool },
}

pub struct Guard {
    conn: Connection,
    queue: EventQueue<State>,
    state: State,
    seat: WlSeat,
    pointer: Option<(WlPointer, Lock, Relative)>,
    keyboard: Option<WlKeyboard>,
    inhibitor: Option<Inhibitor>,
}

// The registry belongs to the display, while locks and inhibitors belong to a
// single surface. Older compositors cannot release a registry until disconnect.
pub struct Registry {
    conn: Connection,
    globals: GlobalList,
    queue: EventQueue<State>,
}

impl Registry {
    /// # Safety
    /// Keep the native display alive until this registry and its guards are dropped.
    /// Use and release both on the display's owner thread.
    pub unsafe fn new(window: &impl HasDisplayHandle) -> Result<Self, Box<dyn Error>> {
        let RawDisplayHandle::Wayland(display) = window.display_handle()?.as_raw() else {
            return Err("Expected Wayland display".into());
        };
        let backend = unsafe { Backend::from_foreign_display(display.display.as_ptr().cast()) };
        let conn = Connection::from_backend(backend);
        let (globals, queue) = registry_queue_init::<State>(&conn)?;
        Ok(Self {
            conn,
            globals,
            queue,
        })
    }

    /// # Safety
    /// The window must belong to this display and outlive its guard.
    pub unsafe fn request(
        &mut self,
        window: &impl HasWindowHandle,
        purpose: Purpose,
    ) -> Result<Guard, Box<dyn Error>> {
        let RawWindowHandle::Wayland(surface) = window.window_handle()?.as_raw() else {
            return Err("Expected Wayland surface".into());
        };
        self.queue.dispatch_pending(&mut State::default())?;
        let id =
            unsafe { ObjectId::from_ptr(WlSurface::interface(), surface.surface.as_ptr().cast()) }?;
        let surface = WlSurface::from_id(&self.conn, id)?;
        let globals = &self.globals;
        let queue = self.conn.new_event_queue();
        let handle = queue.handle();
        let (mouse, inhibit) = match purpose {
            Purpose::Control { mouse, inhibit } => (mouse, inhibit),
            Purpose::Editor => (false, true),
        };
        let name = focused_seat(&self.conn, globals, &surface, mouse)?;
        let seat = globals.registry().bind(name, 5, &handle, mouse);
        let mut guard = Guard {
            conn: self.conn.clone(),
            queue,
            seat,
            state: State::default(),
            pointer: None,
            keyboard: None,
            inhibitor: None,
        };
        if matches!(purpose, Purpose::Control { .. }) {
            guard.keyboard = Some(guard.seat.get_keyboard(&handle, ()));
        }
        if mouse {
            let constraints: Constraints = globals.bind(&handle, 1..=1, ())?;
            let relative: RelativeManager = globals.bind(&handle, 1..=1, ())?;
            let pointer = guard.seat.get_pointer(&handle, ());
            let lock =
                constraints.lock_pointer(&surface, &pointer, None, Lifetime::Oneshot, &handle, ());
            let motion = relative.get_relative_pointer(&pointer, &handle, ());
            guard.pointer = Some((pointer, lock, motion));
            relative.destroy();
            constraints.destroy();
        }
        if inhibit {
            if let Ok(manager) = globals.bind::<KeyboardManager, _, _>(&handle, 1..=1, ()) {
                guard.inhibitor =
                    Some(manager.inhibit_shortcuts(&surface, &guard.seat, &handle, ()));
                manager.destroy();
            } else {
                guard.state.grants.keyboard = Grant::Revoked;
            }
        }
        guard.conn.flush()?;
        Ok(guard)
    }
}

impl Guard {
    pub fn poll(&mut self) -> Grants {
        if self.queue.dispatch_pending(&mut self.state).is_err() {
            self.state.grants.keyboard = Grant::Revoked;
            self.state.grants.pointer = Grant::Revoked;
        }
        self.state.grants()
    }

    pub(crate) fn next_event(&mut self) -> Option<InputEvent> {
        self.state.events.pop_front()
    }
}

impl Drop for Guard {
    fn drop(&mut self) {
        if let Some(inhibitor) = &self.inhibitor {
            inhibitor.destroy();
        }
        if let Some(keyboard) = &self.keyboard {
            keyboard.release();
        }
        if let Some((pointer, lock, relative)) = &self.pointer {
            lock.destroy();
            relative.destroy();
            pointer.release();
        }
        self.seat.release();
        let _ = self.conn.flush();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lock_and_pointer_focus_are_both_required() {
        let mut state = State::default();
        state.grants.pointer = Grant::Active;
        assert_eq!(state.grants().pointer, Grant::Pending);
        state.pointer_focus = true;
        assert_eq!(state.grants().pointer, Grant::Active);
        state.grants.pointer = Grant::Revoked;
        assert_eq!(state.grants().pointer, Grant::Revoked);
        state.pointer_focus = false;
        assert_eq!(state.grants().pointer, Grant::Revoked);
    }
}
