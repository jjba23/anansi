// anansi-chrome -- the declarative chrome state and the backends that draw it.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The host's writer to the window's state pipe, which must never wait on the window.
//!
//! A pipe holds a few tens of kilobytes, and a window that has stopped reading -- a
//! suspended process, a toolkit stuck behind a debugger, a compositor that stopped
//! answering -- fills it.  A `writeln!` at that point is the host's whole loop stopped:
//! the frame tick and the answers to the core share one thread, so a window nobody is
//! reading would freeze the session (ADR-046).
//!
//! The state is last-one-wins by construction (the window's `Chrome` dedupes draws and a
//! person can only look at the newest), so this keeps *one* pending line and hands it to
//! a thread that may take as long as it likes.  [`StatePipe::send`] locks a slot and
//! wakes the writer; the write, the flush and the wait for a full pipe happen off the
//! session's thread.  The wake channel holds one token, so a stalled window accumulates
//! one line and one wake, not a queue.

use std::sync::mpsc::{self, SyncSender};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;

/// The host's writer to the window's state pipe.
///
/// The module documentation is the rationale; the fields are the slot, its wake, and the
/// thread that owns the write end.
#[derive(Debug)]
pub(crate) struct StatePipe {
    /// The newest state waiting to be written, if the writer has not taken it yet.
    pending: Arc<Mutex<Option<String>>>,
    /// The writer's wake token, or `None` once this pipe is closed.
    wake: Option<SyncSender<()>>,
    /// The thread that writes; joined on drop, after the window is killed.
    writer: Option<JoinHandle<()>>,
}

impl StatePipe {
    /// A pipe writing whole lines through `write_line` on its own thread.
    ///
    /// The sink is a function and not a [`std::io::Write`] because the window's stdin is
    /// shared with the engine-control wire (ADR-080): a line has to be written and
    /// flushed under one lock, or a state and a call would eventually put one line's
    /// bytes inside another's.
    ///
    /// # Errors
    ///
    /// The operating system's sentence when the thread cannot be started.
    pub(crate) fn spawn(
        mut write_line: impl FnMut(&str) -> std::io::Result<()> + Send + 'static,
    ) -> std::io::Result<Self> {
        let pending: Arc<Mutex<Option<String>>> = Arc::new(Mutex::new(None));
        let slot = Arc::clone(&pending);
        let (wake, woken) = mpsc::sync_channel::<()>(1);
        let writer = std::thread::Builder::new()
            .name("anansi-window-writer".to_owned())
            .spawn(move || {
                while woken.recv().is_ok() {
                    let line = slot.lock().ok().and_then(|mut pending| pending.take());
                    let Some(line) = line else {
                        continue;
                    };
                    // A failed write is a window that is gone; the reader thread has
                    // already said `closed`, and there is nothing to retry on a pipe
                    // nobody holds the other end of.
                    if write_line(line.as_str()).is_err() {
                        return;
                    }
                }
            })?;
        Ok(Self {
            pending,
            wake: Some(wake),
            writer: Some(writer),
        })
    }

    /// Offer `line`: the newest state replaces any the writer has not taken.
    ///
    /// It never waits on the window.  The lock is held only long enough to replace a
    /// `String`, and the wake is a `try_send` on a one-slot channel whose receiver being
    /// full means the writer is already awake.
    pub(crate) fn send(&self, line: String) {
        let Ok(mut pending) = self.pending.lock() else {
            return;
        };
        *pending = Some(line);
        drop(pending);
        let Some(wake) = self.wake.as_ref() else {
            return;
        };
        let _ = wake.try_send(());
    }
}

impl Drop for StatePipe {
    /// Stop the writer: the channel closes it if it is waiting, and the window this pipe
    /// belongs to has already been killed, so a write it is blocked in fails instead of
    /// waiting for a reader that is gone.
    fn drop(&mut self) {
        drop(self.wake.take());
        if let Some(writer) = self.writer.take() {
            let _ = writer.join();
        }
    }
}

#[cfg(test)]
mod tests {
    //! The pipe's contract, with a sink standing in for the window: offering a state
    //! never waits, a window that stopped reading gets the newest state when it comes
    //! back, and dropping a pipe whose window is gone does not wait for it.

    use std::sync::{Arc, Mutex};
    use std::time::Duration;

    use super::StatePipe;

    /// A sink that stops on its first write until the test lets it go, then records the
    /// lines a [`StatePipe`] writes: a window that stopped reading, and then started.
    struct BlockedSink {
        allowed: std::sync::mpsc::Receiver<()>,
        blocked: bool,
        written: Arc<Mutex<Vec<String>>>,
    }

    impl BlockedSink {
        /// Write one line, blocking on the first until the test lets it go.
        fn write_line(&mut self, line: &str) -> std::io::Result<()> {
            if !self.blocked {
                self.blocked = true;
                let _ = self.allowed.recv();
            }
            self.written
                .lock()
                .expect("the test's record is not poisoned")
                .push(format!("{line}\n"));
            Ok(())
        }
    }

    #[test]
    fn a_stalled_window_does_not_stall_the_host() {
        let (allowed, permit) = std::sync::mpsc::channel();
        let written = Arc::new(Mutex::new(Vec::new()));
        let pipe = Arc::new(
            {
                let mut sink = BlockedSink {
                    allowed: permit,
                    blocked: false,
                    written: Arc::clone(&written),
                };
                StatePipe::spawn(move |line| sink.write_line(line))
            }
            .expect("the writer thread starts"),
        );
        let (finished, observed) = std::sync::mpsc::channel();
        let sender = {
            let pipe = Arc::clone(&pipe);
            std::thread::spawn(move || {
                for index in 0..1_000 {
                    pipe.send(format!("state {index}"));
                }
                let _ = finished.send(());
            })
        };
        observed
            .recv_timeout(Duration::from_secs(5))
            .expect("a window that stopped reading must not stop the host from showing states");
        sender.join().expect("the offering thread ends");

        // The writer got the first line out of the slot, then waited; the window starts
        // reading, and the newest state is the one it gets -- not the thousand offered.
        allowed
            .send(())
            .expect("the writer is waiting for its first write");
        let mut waited = 0;
        while written
            .lock()
            .expect("the test's record is not poisoned")
            .is_empty()
        {
            std::thread::sleep(Duration::from_millis(10));
            waited += 1;
            assert!(waited < 200, "the writer did not write the state it took");
        }
        {
            let written = written.lock().expect("the test's record is not poisoned");
            assert!(
                written.len() <= 2,
                "a stalled window accumulates one pending state, not a queue: {written:?}"
            );
            assert_eq!(
                written.last().map(String::as_str),
                Some("state 999\n"),
                "the newest state is the one that is written"
            );
        }

        // And the pipe is still a pipe: the next state goes through.
        pipe.send("after".to_owned());
        let mut waited = 0;
        while written
            .lock()
            .expect("the test's record is not poisoned")
            .last()
            .map(String::as_str)
            != Some("after\n")
        {
            std::thread::sleep(Duration::from_millis(10));
            waited += 1;
            assert!(
                waited < 200,
                "the writer did not write the state after the stall"
            );
        }
        drop(pipe);
    }

    #[test]
    fn a_pipe_whose_window_is_killed_mid_write_stops() {
        /// A sink that says when it is inside a write, and then refuses it: a window
        /// killed while the writer is blocked, which is what the pipe closing looks like.
        struct KilledMidWrite {
            reached: std::sync::mpsc::Sender<()>,
            gone: std::sync::mpsc::Receiver<()>,
        }

        impl KilledMidWrite {
            /// Report that the writer is blocked, wait for the kill, then refuse.
            fn write_line(&mut self, _line: &str) -> std::io::Result<()> {
                let _ = self.reached.send(());
                let _ = self.gone.recv();
                Err(std::io::Error::new(
                    std::io::ErrorKind::BrokenPipe,
                    "the window is gone",
                ))
            }
        }

        let (reached, writer_blocked) = std::sync::mpsc::channel();
        let (gone, window_gone) = std::sync::mpsc::channel();
        let mut sink = KilledMidWrite {
            reached,
            gone: window_gone,
        };
        let pipe =
            StatePipe::spawn(move |line| sink.write_line(line)).expect("the writer thread starts");
        pipe.send("state".to_owned());
        writer_blocked
            .recv_timeout(Duration::from_secs(2))
            .expect("the writer reached its write");
        drop(gone); // the window is killed: the write fails instead of waiting for it
        let (finished, joined) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            drop(pipe);
            let _ = finished.send(());
        });
        joined
            .recv_timeout(Duration::from_secs(2))
            .expect("dropping a pipe whose window was killed must not wait for the window");
    }

    #[test]
    fn a_pipe_whose_window_is_gone_stops_writing() {
        /// A sink that refuses every write, as a pipe with no reader does.
        struct Gone;

        impl Gone {
            /// Refuse every line, as a pipe with no reader does.
            fn write_line(&mut self, _line: &str) -> std::io::Result<()> {
                Err(std::io::Error::new(
                    std::io::ErrorKind::BrokenPipe,
                    "the window is gone",
                ))
            }
        }

        let mut sink = Gone;
        let pipe =
            StatePipe::spawn(move |line| sink.write_line(line)).expect("the writer thread starts");
        for index in 0..10 {
            pipe.send(format!("state {index}"));
        }
        drop(pipe); // the join in drop must return: a failed write ends the writer
    }
}
