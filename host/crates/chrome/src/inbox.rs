// anansi-chrome -- the window's one pending state and one ending.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The window's inbox: the one state waiting for the GTK loop, and the one ending.
//!
//! The window has two threads in this conversation: the reader thread that takes a line
//! per state from the host, and the thread that owns GTK and draws what it is handed.
//! ADR-046 made the *host's* side of that pipe one slot and a writer thread, so a stalled
//! window cannot freeze the session; this module is the other half -- the window's side
//! when its own loop is the one that stopped.
//!
//! The reader used to send into an unbounded `mpsc` channel. A GTK loop that wedges (a
//! slow frame, a debugger, a modal that never returns) leaves its reader thread taking
//! lines, and the channel grew with the frame rate. A state is last-one-wins by the same
//! argument ADR-046 makes: a person can only see the newest picture, so an older state
//! nobody has taken is one that never needed to exist.
//!
//! # One state, one ending
//!
//! [`Inbox`] holds *at most one* pending [`WindowState`] and *at most one* ending
//! ([`Message::HostGone`] or [`Message::Invalid`]). [`Inbox::offer`] replaces a pending
//! state instead of queueing it, so however long the loop is wedged, the window's memory
//! does not grow with the states the host sends. The ending does not replace the state:
//! the reader saw the state first,
//! and [`Inbox::take`] returns the state before the ending, so the window still draws the
//! last picture it was sent before it quits -- the order the channel delivered in, with
//! the queue collapsed to its end.
//!
//! The first ending wins. The reader stops at an invalid line, and the end of the input
//! is the only other ending, so there is normally one; keeping the first means a later
//! write cannot turn a parse failure into a quiet host-gone.
//!
//! # Why not a bounded channel
//!
//! A `sync_channel(1)` with `try_send` drops the *newest* state when the slot is full --
//! the one the window should draw when it resumes -- and a blocking send stalls the
//! reader behind a state nobody will take. Replacing a slot is the only shape that keeps
//! the newest and never waits. There is no wake channel either: the GTK loop already
//! polls every sixteen milliseconds, and the reader's work is one lock and one `Option`
//! assignment, not a queue operation.

use std::sync::{Mutex, PoisonError};

use crate::window::WindowState;

/// One thing the window program can be told, besides a state to draw.
///
/// The state is boxed because it is most of this enum: a window state carries the
/// whole chrome the bar draws, and the two endings are a unit variant and a
/// sentence.  The slot below stores the box, so a state that is offered and taken
/// is allocated once and not copied -- the cost of one allocation per frame on a
/// thread that has just parsed a JSON line, against an enum whose size would
/// otherwise be the size of a window.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Message {
    /// A state to draw.
    State(Box<WindowState>),
    /// The host is gone: the pipe ended.
    HostGone,
    /// A line that is not a state; the reason is the parse error.
    Invalid(String),
}

/// What is waiting for the window: at most one state and at most one ending.
#[derive(Debug, Default)]
struct Pending {
    state: Option<Box<WindowState>>,
    end: Option<Message>,
}

/// The window's one-slot inbox.
///
/// It is shared by the reader thread and the GTK loop; neither side can wait on the
/// other, and a wedged loop leaves one state rather than a backlog (ADR-047).
#[derive(Debug, Default)]
pub(crate) struct Inbox {
    pending: Mutex<Pending>,
}

impl Inbox {
    /// An inbox with nothing waiting.
    pub(crate) const fn new() -> Self {
        Self {
            pending: Mutex::new(Pending {
                state: None,
                end: None,
            }),
        }
    }

    /// Offer `message` to the window, replacing a state nobody has taken.
    ///
    /// A state is dropped once an ending has been offered: the reader stops at the end
    /// of the input or on a line it cannot read, and a state after that cannot be the
    /// one the window draws. The first ending is kept; a later one is not a second
    /// reason to quit.
    pub(crate) fn offer(&self, message: Message) {
        let mut pending = self.pending.lock().unwrap_or_else(PoisonError::into_inner);
        match message {
            Message::State(state) => {
                if pending.end.is_none() {
                    pending.state = Some(state);
                }
            }
            end => {
                if pending.end.is_none() {
                    pending.end = Some(end);
                }
            }
        }
    }

    /// Take the one message the window should act on now.
    ///
    /// The pending state comes first and the ending after it, so a window that resumes
    /// with both waiting draws the last state it was sent and then ends on the next
    /// poll. `None` is an empty inbox, not a closed one.
    pub(crate) fn take(&self) -> Option<Message> {
        let mut pending = self.pending.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(state) = pending.state.take() {
            return Some(Message::State(state));
        }
        pending.end.take()
    }
}

#[cfg(test)]
mod tests {
    //! The inbox under a consumer that does not take, which is the wedged loop this
    //! module exists for.

    use std::sync::Arc;
    use std::thread;

    use anansi_view::{FrameSerial, LoadState, Rect, Size, ViewId};

    use super::{Inbox, Message};
    use crate::page::PageFrame;
    use crate::state::ChromeState;
    use crate::window::{Pane, WindowState};

    /// A state whose only pane names `serial`, so the newest offer is identifiable.
    fn state(serial: u64) -> WindowState {
        WindowState::new(
            ChromeState::mode_line("https://example.org/", "the inbox", LoadState::Finished),
            vec![
                Pane::new(ViewId::new(1), Rect::from_size(Size::new(1, 1)), true).showing(Some(
                    PageFrame::new(FrameSerial::new(serial), Size::new(1, 1)),
                )),
            ],
        )
    }

    /// The frame serial a taken state names, or a sentence saying it was not a state.
    fn serial(message: Option<Message>) -> u64 {
        match message {
            Some(Message::State(state)) => state.panes()[0]
                .frame()
                .expect("the test's pane names a frame")
                .serial()
                .get(),
            other => panic!("expected a state, got {other:?}"),
        }
    }

    #[test]
    fn a_newer_state_replaces_the_one_nobody_took() {
        let inbox = Inbox::new();
        inbox.offer(Message::State(Box::new(state(1))));
        inbox.offer(Message::State(Box::new(state(2))));
        assert_eq!(serial(inbox.take()), 2);
        assert!(inbox.take().is_none(), "the older state was not kept");
    }

    #[test]
    fn a_wedged_window_keeps_only_the_newest_state() {
        let inbox = Inbox::new();
        for serial in 1..=1_000 {
            inbox.offer(Message::State(Box::new(state(serial))));
        }
        assert_eq!(serial(inbox.take()), 1_000);
        assert!(
            inbox.take().is_none(),
            "a loop that took nothing must not leave a queue behind"
        );
    }

    #[test]
    fn a_reader_thread_never_waits_on_a_wedged_window() {
        let inbox = Arc::new(Inbox::new());
        let producer = {
            let inbox = Arc::clone(&inbox);
            thread::spawn(move || {
                for serial in 1..=1_000 {
                    inbox.offer(Message::State(Box::new(state(serial))));
                }
            })
        };
        producer
            .join()
            .expect("the reader thread finishes with no consumer at all");
        assert_eq!(serial(inbox.take()), 1_000);
    }

    #[test]
    fn the_end_follows_the_last_state() {
        let inbox = Inbox::new();
        inbox.offer(Message::State(Box::new(state(7))));
        inbox.offer(Message::HostGone);
        assert_eq!(serial(inbox.take()), 7);
        assert_eq!(inbox.take(), Some(Message::HostGone));
        assert!(inbox.take().is_none());
    }

    #[test]
    fn an_invalid_line_follows_the_last_state() {
        let inbox = Inbox::new();
        inbox.offer(Message::State(Box::new(state(7))));
        inbox.offer(Message::Invalid("not a state".to_owned()));
        assert_eq!(serial(inbox.take()), 7);
        assert_eq!(
            inbox.take(),
            Some(Message::Invalid("not a state".to_owned()))
        );
    }

    #[test]
    fn a_state_after_the_end_is_dropped() {
        let inbox = Inbox::new();
        inbox.offer(Message::HostGone);
        inbox.offer(Message::State(Box::new(state(9))));
        assert_eq!(inbox.take(), Some(Message::HostGone));
        assert!(inbox.take().is_none());
    }

    #[test]
    fn the_first_ending_is_the_one_kept() {
        let inbox = Inbox::new();
        inbox.offer(Message::Invalid("the first reason".to_owned()));
        inbox.offer(Message::HostGone);
        assert_eq!(
            inbox.take(),
            Some(Message::Invalid("the first reason".to_owned()))
        );
    }
}
