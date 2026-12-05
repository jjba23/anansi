// navigisto-chrome -- the declarative chrome state and the backends that draw it.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The page surface: where an engine's frames wait for the window.
//!
//! The host and the window are two processes (ADR-043), so a frame's pixels have to
//! cross between them.  This module is that crossing: a directory of the session's own
//! (inside the runtime directory the launcher creates owner-only, or the temporary
//! directory when a host has none), one file per view, each a header naming its frame
//! followed by that frame's premultiplied BGRA rows at `width * 4` bytes each, top to
//! bottom (ADR-044, ADR-046).
//!
//! # Why a file and not a pipe
//!
//! A child process gets three standard pipes and no more without an inherited
//! descriptor, which needs `unsafe` and an OS-specific call -- and this crate has
//! neither an OS conditional nor `unsafe` (invariant 12; the portability lint's
//! allow-list does not include `chrome-*`).  A file is the same thing a shared memory
//! region is, one write and one rename away: no new dependency, no descriptor
//! protocol, and the window can read a frame from any thread.  It is *not* the finished
//! import -- ADR-034 schedules a GPU texture, and this is a copy through the page cache
//! until that exists.
//!
//! # The ordering that makes a plain file safe
//!
//! One writer and one reader, and two handshakes: a page is published by writing a
//! staging file beside it and renaming it over the page ([`PageSurface::store`]), so a
//! reader sees the frame before or the frame after, never half of one; and the host
//! writes the [`WindowState`](crate::WindowState) that names a frame's serial only after
//! that rename, so the window reads a page only when the state says it is there.  A
//! frame nobody names is never read at all.
//!
//! # A page names its frame
//!
//! The handshake has one gap: the state that names frame *n* can arrive while the file
//! already holds frame *n + 1*, because a resize published a newer frame between the
//! rename and the read.  The size alone cannot settle it -- a larger frame read at the
//! old width is another picture's rows, and a smaller one looks like a broken page.  So
//! the file carries the frame's identity ([`PageFrame`]) in a header of its own, and
//! [`read`] answers the pixels only when the file holds exactly the frame the state
//! named; a newer frame is `None`, which the window skips while keeping the picture it
//! had, and the state that names the newer frame follows within a tick (ADR-046).
//!
//! # What is never in this crate
//!
//! No engine, no engine vocabulary and no pixels of its own: a page surface holds the
//! bytes it is given and knows only their layout.  Which frame they belong to is a
//! [`PageFrame`] -- a serial and a size -- and what to draw is the window's.

use std::fs;
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::sync::atomic::{AtomicU64, Ordering};

use navigisto_view::{FrameSerial, Size};

/// The prefix of the directory one session's page surfaces live in.
const PREFIX: &str = "navigisto-page";

/// How many names an open may try before it gives up.
///
/// One name is enough in every real run (a process id and a counter): the retry exists
/// for a leftover directory from a crashed host whose process id the kernel has since
/// reused, and sixteen is far more than that needs.
const NAMES: u32 = 16;

/// The counter that keeps two sessions in one process apart, which is what the tests do.
static NEXT: AtomicU64 = AtomicU64::new(0);

/// The four bytes every page file starts with.
///
/// A name and not a version number, so a file that is not a page is refused with a
/// sentence instead of being read as the shortest possible frame (ADR-046).
const MAGIC: &[u8; 4] = b"NGST";

/// The version of the layout that follows the magic: header, then premultiplied BGRA.
const VERSION: u8 = 1;

/// The header's length: the magic, a version byte, three reserved bytes, the frame's
/// serial as a little-endian `u64`, and its width and height as little-endian `u32`s.
///
/// The reserved bytes keep the serial and the sizes on their natural boundaries and are
/// written as zero; they are not a place for a later field to grow into without a
/// version, because a reader that ignores an unknown byte is how a format stops saying
/// what it means.
const HEADER: usize = 24;

/// One frame a pane shows: the serial the engine minted and the size it painted.
///
/// It is the whole of what the window is told about a frame's pixels, and that is
/// deliberate: the state line stays small, and the pixels themselves are read from the
/// page surface by [`PageSurface`].  The page file's header repeats it, which is what
/// lets a read tell the frame the state named from a newer one (ADR-046).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct PageFrame {
    serial: FrameSerial,
    size: Size,
}

impl PageFrame {
    /// The frame `serial`, `size` device pixels large.
    #[must_use]
    pub const fn new(serial: FrameSerial, size: Size) -> Self {
        Self { serial, size }
    }

    /// The serial the engine minted for this frame.
    #[must_use]
    pub const fn serial(self) -> FrameSerial {
        self.serial
    }

    /// The frame's size in device pixels, which is also the page's size.
    #[must_use]
    pub const fn size(self) -> Size {
        self.size
    }
}

/// The page surfaces of one session: a directory of its own, one file per view.
///
/// The handle is cloned into both halves of the session -- the host writes through it
/// and the window is told its path -- and the directory goes away when the last clone
/// does, so a session leaves no page behind.
#[derive(Clone, Debug)]
pub struct PageSurface {
    directory: Rc<Directory>,
}

impl PageSurface {
    /// The tests' page surface: [`PageSurface::create_in`] under the system's temporary
    /// directory.
    ///
    /// A session's surface is created in its runtime directory
    /// ([`PageSurface::create_in`]).  This constructor exists so a test can make one
    /// without naming a directory, and it is compiled only for tests so that no
    /// production caller can reach for the world-readable temporary directory by
    /// accident.
    ///
    /// # Errors
    ///
    /// The directory could not be created, with the operating system's own sentence.
    #[cfg(test)]
    pub fn create() -> io::Result<Self> {
        Self::create_in(&std::env::temp_dir())
    }

    /// A page surface directory inside `root`.
    ///
    /// The host names the root, and a session's root is its runtime directory: the
    /// launcher creates it owner-only (mode 0700, ADR-043), so a page is as private as
    /// the connection that names it -- a page is the user's screen, and the tree already
    /// treats the socket that way.
    ///
    /// # Errors
    ///
    /// The directory could not be created under `root`, with the operating system's own
    /// sentence.  A session with no page directory can still show a frame's geometry, but
    /// it cannot show a page, and a host that cannot write the page it asked for should
    /// say so before it opens a window.
    pub fn create_in(root: &Path) -> io::Result<Self> {
        let process = std::process::id();
        for _ in 0..NAMES {
            let name = NEXT.fetch_add(1, Ordering::Relaxed);
            let path = root.join(format!("{PREFIX}-{process}-{name}"));
            match fs::create_dir(&path) {
                Ok(()) => {
                    return Ok(Self {
                        directory: Rc::new(Directory { path }),
                    });
                }
                Err(error) if error.kind() == io::ErrorKind::AlreadyExists => continue,
                Err(error) => return Err(error),
            }
        }
        Err(io::Error::new(
            io::ErrorKind::AlreadyExists,
            format!(
                "no page surface directory could be created under {}: every name this \
                 session tried was taken",
                root.display()
            ),
        ))
    }

    /// The directory the pages live in, which is what the window program is told.
    #[must_use]
    pub fn directory(&self) -> &Path {
        &self.directory.path
    }

    /// Write `frame`'s pixels for `view`, at the layout this module documents.
    ///
    /// The page is published, not overwritten: the header and bytes go to a staging file
    /// beside it and a rename gives the page its name in one step, so a window reading
    /// the file sees the frame before this one or this frame, and never a prefix of
    /// either.  The rename is also why a failed write leaves the previous frame
    /// drawable.
    ///
    /// # Errors
    ///
    /// `InvalidInput` when `bytes` is shorter than a `frame` frame needs -- a page the
    /// window would read half of -- and the operating system's sentence when the frame
    /// cannot be written or published.  A staging file is not left behind by a failure.
    pub fn store(&self, view: u64, frame: PageFrame, bytes: &[u8]) -> io::Result<()> {
        let length = length_of(frame.size());
        if bytes.len() < length {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                format!(
                    "a {} by {} page needs {length} bytes of premultiplied BGRA pixels, \
                     and this frame has {}",
                    frame.size().width,
                    frame.size().height,
                    bytes.len()
                ),
            ));
        }
        let page = self.path_for(view);
        let staging = staging_path(&page);
        // The header and the pixels are written straight to the staging file: a frame is
        // four megabytes, and building it in a second buffer to make one write would copy
        // all of it per paint.  Renaming the finished file is what publishes it, so how
        // many writes it took is not something a reader can see.
        let published = fs::File::create(&staging).and_then(|mut file| {
            file.write_all(&encode_header(frame))
                .and_then(|()| file.write_all(&bytes[..length]))
        });
        if let Err(error) = published {
            let _ = fs::remove_file(&staging);
            return Err(error);
        }
        fs::rename(&staging, &page).inspect_err(|_| {
            let _ = fs::remove_file(&staging);
        })
    }

    /// Forget the page of a view that no longer exists.
    ///
    /// A file that is already gone is what was asked for, so this reports nothing: a
    /// view destroyed twice is not an error anywhere else either.  A staging file from a
    /// write that was in flight goes too.
    pub fn forget(&self, view: u64) {
        let page = self.path_for(view);
        let _ = fs::remove_file(staging_path(&page));
        let _ = fs::remove_file(page);
    }

    /// Where one view's page is written.
    fn path_for(&self, view: u64) -> PathBuf {
        page_path(self.directory(), view)
    }
}

/// The directory a [`PageSurface`] created, which removes itself when the last handle
/// goes.
///
/// This is why the handle is an `Rc` and not a plain path: a session's page files
/// belong to the session, and a directory left behind for every run would be the kind
/// of litter a browser creates when nobody is looking.
#[derive(Debug)]
struct Directory {
    path: PathBuf,
}

impl Drop for Directory {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.path);
    }
}

/// Where `view`'s page lives inside `directory`.
///
/// The name is the view's number and the extension says the layout, so a page found in
/// a runtime directory by a person says what it is and which view it belonged to.
pub(crate) fn page_path(directory: &Path, view: u64) -> PathBuf {
    directory.join(format!("v{view}.bgra"))
}

/// Where a page is written before it is published under its own name.
///
/// It is the page's name with `.tmp` appended, in the same directory: a rename within
/// one directory is the atomic step [`PageSurface::store`] is built on, and a reader
/// never looks at this name.
fn staging_path(page: &Path) -> PathBuf {
    let mut name = page.as_os_str().to_os_string();
    name.push(".tmp");
    PathBuf::from(name)
}

/// Read `frame`'s pixels for `view`, when the page holds that frame.
///
/// The window is the caller: it asks for exactly the frame its state named.  `Ok(None)`
/// is the page holding another frame -- a resize can publish a newer one between the
/// state line and this read -- and there is nothing to draw at the requested size: the
/// frame that was actually published is not the picture the state promised, and the
/// state that names it follows within a tick (ADR-046).
///
/// # Errors
///
/// The file could not be read, it is not a page of this format, or it is cut short of
/// the frame its own header names -- a broken page and not a newer one.
pub(crate) fn read(directory: &Path, view: u64, frame: PageFrame) -> io::Result<Option<Vec<u8>>> {
    let path = page_path(directory, view);
    let mut file = fs::File::open(&path)?;
    // The header first, and only the header: the frame path is the hot one, and a page
    // holding a newer frame is skipped by reading twenty-four bytes, not four megabytes.
    let mut header = [0_u8; HEADER];
    if let Err(error) = file.read_exact(&mut header) {
        return Err(short(
            error,
            format!(
                "{} is shorter than a page's {HEADER}-byte header",
                path.display()
            ),
        ));
    }
    if decode_header(&header, &path)? != frame {
        return Ok(None);
    }
    let length = length_of(frame.size());
    // The pixels' own buffer, and no larger than the page itself: a state that named an
    // enormous frame must not make this allocate it before the file is known to be long
    // enough.  The bytes are read straight into it, so a frame costs one read and one
    // copy from the kernel, the same count ADR-044 had before the header existed.
    let capacity = file
        .metadata()
        .map(|meta| meta.len().saturating_sub(HEADER as u64).min(length as u64))
        .ok()
        .and_then(|bytes| usize::try_from(bytes).ok())
        .unwrap_or(0);
    let mut pixels = Vec::with_capacity(capacity);
    (&mut file).take(length as u64).read_to_end(&mut pixels)?;
    if pixels.len() < length {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!(
                "{} is shorter than the {length} pixel bytes {} needs",
                path.display(),
                describe(frame)
            ),
        ));
    }
    // A page longer than the frame its header names is a write that went wrong, not a
    // newer frame: a newer frame would have a header of its own.
    let mut trailing = [0_u8; 1];
    if file.read(&mut trailing)? != 0 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!(
                "{} holds more than the {length} pixel bytes {} needs",
                path.display(),
                describe(frame)
            ),
        ));
    }
    Ok(Some(pixels))
}

/// The frame in the words a refusal uses: `frame 7 at 320 by 200`.
fn describe(frame: PageFrame) -> String {
    format!(
        "frame {} at {} by {}",
        frame.serial().get(),
        frame.size().width,
        frame.size().height
    )
}

/// `error`, or its end-of-file turned into the sentence about what the page is short of.
fn short(error: io::Error, sentence: String) -> io::Error {
    if error.kind() == io::ErrorKind::UnexpectedEof {
        io::Error::new(io::ErrorKind::InvalidData, sentence)
    } else {
        error
    }
}

/// The header that names `frame`, at the layout [`HEADER`] documents.
fn encode_header(frame: PageFrame) -> [u8; HEADER] {
    let mut header = [0_u8; HEADER];
    header[..MAGIC.len()].copy_from_slice(MAGIC);
    header[4] = VERSION;
    header[8..16].copy_from_slice(&frame.serial().get().to_le_bytes());
    header[16..20].copy_from_slice(&frame.size().width.to_le_bytes());
    header[20..24].copy_from_slice(&frame.size().height.to_le_bytes());
    header
}

/// The frame whose header is `header`, or the sentence that says why it is not one.
fn decode_header(header: &[u8; HEADER], path: &Path) -> io::Result<PageFrame> {
    let damaged = |reason: String| {
        io::Error::new(
            io::ErrorKind::InvalidData,
            format!(
                "{} is not a page this format reads: {reason} (the host and the window \
                 that wrote it may be different builds; rebuild both)",
                path.display()
            ),
        )
    };
    if &header[..MAGIC.len()] != MAGIC {
        return Err(damaged("it does not start with the page magic".to_owned()));
    }
    if header[4] != VERSION {
        return Err(damaged(format!(
            "its header is version {} and this build reads {VERSION}",
            header[4]
        )));
    }
    let mut serial = [0_u8; 8];
    serial.copy_from_slice(&header[8..16]);
    let mut width = [0_u8; 4];
    width.copy_from_slice(&header[16..20]);
    let mut height = [0_u8; 4];
    height.copy_from_slice(&header[20..24]);
    Ok(PageFrame::new(
        FrameSerial::new(u64::from_le_bytes(serial)),
        Size::new(u32::from_le_bytes(width), u32::from_le_bytes(height)),
    ))
}

/// The bytes a `size` frame occupies: four per pixel, `width` pixels per row.
///
/// Saturating, like `Bitmap`'s own length: a size whose area overflows a `usize` is not
/// a frame any machine has, and every real buffer is shorter than `usize::MAX`.  The
/// adapter's `bitmap::length_of` is the same multiplication on the other side of the
/// path, written twice on purpose: this crate does not depend on the engine adapters
/// and must not learn CEF's layout to share four lines.
fn length_of(size: Size) -> usize {
    (size.width as usize)
        .checked_mul(4)
        .and_then(|row| row.checked_mul(size.height as usize))
        .unwrap_or(usize::MAX)
}

#[cfg(test)]
mod tests {
    //! The page surface's own rules, against the real filesystem: a frame crosses and
    //! comes back, a short buffer is refused by name, two views do not share a file, a
    //! newer frame is not read as the one before it, and a session's directory goes away
    //! with it.

    use navigisto_view::{FrameSerial, Size};

    use super::{HEADER, PageFrame, PageSurface, encode_header, page_path, read, staging_path};

    /// The frame `serial`, `width` by `height`.
    fn frame(serial: u64, width: u32, height: u32) -> PageFrame {
        PageFrame::new(FrameSerial::new(serial), Size::new(width, height))
    }

    #[test]
    fn a_frame_crosses_the_directory_and_comes_back() {
        let pages = PageSurface::create().expect("a temporary directory is creatable");
        let pixels = [1_u8, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16];
        let painted = frame(7, 2, 2);
        pages
            .store(1, painted, &pixels)
            .expect("a complete frame is writable");

        let read_back = read(pages.directory(), 1, painted)
            .expect("what this module wrote, this module reads")
            .expect("the page holds the frame that was written");
        assert_eq!(
            read_back, pixels,
            "the window draws the bytes the host wrote"
        );
    }

    #[test]
    fn a_store_publishes_the_page_and_leaves_no_staging_file() {
        let pages = PageSurface::create().expect("a temporary directory is creatable");
        pages
            .store(1, frame(1, 2, 2), &[3_u8; 16])
            .expect("a page is writable");
        let names: Vec<String> = std::fs::read_dir(pages.directory())
            .expect("the directory is readable")
            .map(|entry| {
                entry
                    .expect("an entry is readable")
                    .file_name()
                    .to_string_lossy()
                    .into_owned()
            })
            .collect();
        assert_eq!(
            names,
            vec!["v1.bgra".to_owned()],
            "a store publishes one page and nothing else"
        );

        // A newer frame replaces the old one under the same name, and the page read
        // afterwards is exactly the newer frame.
        let newer = frame(2, 3, 1);
        pages
            .store(1, newer, &[7_u8; 12])
            .expect("a second page is writable");
        assert_eq!(
            read(pages.directory(), 1, newer)
                .expect("the newer page is read")
                .expect("the page holds the newer frame"),
            [7_u8; 12]
        );
        assert!(
            !staging_path(&page_path(pages.directory(), 1)).exists(),
            "a published page has no staging file beside it"
        );
    }

    #[test]
    fn a_surface_can_live_in_a_directory_the_session_names() {
        let root =
            std::env::temp_dir().join(format!("navigisto-pages-root-{}", std::process::id()));
        std::fs::create_dir_all(&root).expect("the test can make the root it names");
        let pages = PageSurface::create_in(&root).expect("a root that exists is usable");
        assert!(
            pages.directory().starts_with(&root),
            "the surface is inside the root the session named"
        );
        let directory = pages.directory().to_path_buf();
        drop(pages);
        assert!(
            !directory.exists(),
            "the surface still goes with its session"
        );
        std::fs::remove_dir_all(&root).expect("the test can remove what it made");
    }

    #[test]
    fn a_short_buffer_is_refused_by_naming_both_lengths() {
        let pages = PageSurface::create().expect("a temporary directory is creatable");
        let refused = pages
            .store(1, frame(1, 2, 2), &[0; 15])
            .expect_err("15 bytes are not a 2 by 2 frame");
        assert_eq!(refused.kind(), std::io::ErrorKind::InvalidInput);
        let sentence = refused.to_string();
        assert!(
            sentence.contains("needs 16 bytes") && sentence.contains("has 15"),
            "the refusal must say what the frame needs and what it got: {sentence}"
        );
        assert!(
            !page_path(pages.directory(), 1).exists(),
            "a frame that was refused must not leave a half page behind"
        );
    }

    #[test]
    fn every_view_gets_its_own_file() {
        let pages = PageSurface::create().expect("a temporary directory is creatable");
        let one = [11_u8; 16];
        let other = [22_u8; 16];
        let first = frame(1, 2, 2);
        let second = frame(2, 2, 2);
        pages
            .store(1, first, &one)
            .expect("the first page is writable");
        pages
            .store(2, second, &other)
            .expect("the second page is writable");
        assert_eq!(
            read(pages.directory(), 1, first)
                .expect("the first page is there")
                .expect("the first page holds its frame"),
            one
        );
        assert_eq!(
            read(pages.directory(), 2, second)
                .expect("the second page is there")
                .expect("the second page holds its frame"),
            other,
            "a split is two views, so it is two pages"
        );
    }

    #[test]
    fn a_newer_frame_is_not_read_as_the_frame_before_it() {
        // The resize race: a state names frame 1, and by the time the window reads, a
        // resize has published frame 2 at another size.  Reading frame 2's rows at frame
        // 1's width would draw another picture; the header is what tells them apart
        // (ADR-046).
        let pages = PageSurface::create().expect("a temporary directory is creatable");
        let before = frame(1, 2, 2);
        let after = frame(2, 4, 1);
        pages
            .store(1, before, &[1_u8; 16])
            .expect("the first page is writable");
        pages
            .store(1, after, &[2_u8; 16])
            .expect("the newer page is writable");

        assert_eq!(
            read(pages.directory(), 1, before).expect("the page is readable"),
            None,
            "a page that holds a newer frame is skipped, not drawn at the old size"
        );
        assert_eq!(
            read(pages.directory(), 1, after)
                .expect("the page is readable")
                .expect("the page holds the newer frame"),
            [2_u8; 16],
            "the state that names the newer frame imports it"
        );
        // The serial is not the only identity: a state that names the same serial at a
        // different size is not this page either.
        assert_eq!(
            read(pages.directory(), 1, frame(2, 2, 2)).expect("the page is readable"),
            None,
            "a frame is its serial and its size together"
        );
    }

    #[test]
    fn a_page_without_a_header_is_refused_by_name() {
        let pages = PageSurface::create().expect("a temporary directory is creatable");
        std::fs::write(page_path(pages.directory(), 1), [0_u8; HEADER + 16])
            .expect("the test can write the file itself");
        let refused = read(pages.directory(), 1, frame(1, 2, 2))
            .expect_err("raw pixels are not a page of this format");
        assert_eq!(refused.kind(), std::io::ErrorKind::InvalidData);
        assert!(
            refused.to_string().contains("page magic"),
            "the refusal must say what the file is missing: {refused}"
        );
    }

    #[test]
    fn a_page_shorter_than_its_frame_is_refused() {
        let pages = PageSurface::create().expect("a temporary directory is creatable");
        let mut bytes = encode_header(frame(1, 2, 2)).to_vec();
        bytes.extend_from_slice(&[0_u8; 15]);
        std::fs::write(page_path(pages.directory(), 1), &bytes)
            .expect("the test can write the file itself");
        let refused = read(pages.directory(), 1, frame(1, 2, 2))
            .expect_err("a page shorter than the frame it names is broken");
        assert_eq!(refused.kind(), std::io::ErrorKind::InvalidData);
        assert!(
            refused.to_string().contains("16 pixel bytes"),
            "the refusal must name what the frame needs: {refused}"
        );
    }

    #[test]
    fn a_page_larger_than_its_frame_is_refused() {
        // The header and the length must agree; a page that grew without a new header is
        // a write that went wrong, not a newer frame.
        let pages = PageSurface::create().expect("a temporary directory is creatable");
        let mut bytes = encode_header(frame(1, 2, 2)).to_vec();
        bytes.extend_from_slice(&[0_u8; 32]);
        std::fs::write(page_path(pages.directory(), 1), &bytes)
            .expect("the test can write the file itself");
        let refused = read(pages.directory(), 1, frame(1, 2, 2))
            .expect_err("a page longer than the frame it names is broken");
        assert_eq!(refused.kind(), std::io::ErrorKind::InvalidData);
        assert!(
            refused.to_string().contains("more than the 16 pixel bytes"),
            "the refusal must say what the frame needs: {refused}"
        );
    }

    #[test]
    fn a_page_shorter_than_its_header_is_refused() {
        let pages = PageSurface::create().expect("a temporary directory is creatable");
        std::fs::write(page_path(pages.directory(), 1), [0_u8; HEADER - 1])
            .expect("the test can write the file itself");
        let refused = read(pages.directory(), 1, frame(1, 2, 2))
            .expect_err("a file shorter than a header is not a page");
        assert_eq!(refused.kind(), std::io::ErrorKind::InvalidData);
        assert!(
            refused.to_string().contains("24-byte header"),
            "the refusal must name the header: {refused}"
        );
    }

    #[test]
    fn a_page_of_another_version_is_refused() {
        let pages = PageSurface::create().expect("a temporary directory is creatable");
        let mut bytes = encode_header(frame(1, 2, 2)).to_vec();
        bytes[4] = 2;
        bytes.extend_from_slice(&[0_u8; 16]);
        std::fs::write(page_path(pages.directory(), 1), &bytes)
            .expect("the test can write the file itself");
        let refused = read(pages.directory(), 1, frame(1, 2, 2))
            .expect_err("this build cannot read a later layout");
        assert_eq!(refused.kind(), std::io::ErrorKind::InvalidData);
        assert!(
            refused.to_string().contains("version 2"),
            "the refusal must name the version: {refused}"
        );
    }

    #[test]
    fn forgetting_a_view_removes_its_page_and_forgetting_it_twice_is_fine() {
        let pages = PageSurface::create().expect("a temporary directory is creatable");
        pages
            .store(1, frame(1, 2, 2), &[0_u8; 16])
            .expect("a page is writable");
        let path = page_path(pages.directory(), 1);
        assert!(path.exists());
        let staging = staging_path(&path);
        std::fs::write(&staging, [0_u8; 16]).expect("the test can leave a staging file behind");
        pages.forget(1);
        assert!(!path.exists(), "a destroyed view leaves no page behind");
        assert!(
            !staging.exists(),
            "a destroyed view leaves no staging file behind either"
        );
        pages.forget(1);
    }

    #[test]
    fn two_sessions_get_their_own_directory_and_take_it_with_them() {
        let one = PageSurface::create().expect("a temporary directory is creatable");
        let other = PageSurface::create().expect("a second one is too");
        assert_ne!(
            one.directory(),
            other.directory(),
            "two sessions cannot share a page directory"
        );
        let first = one.directory().to_path_buf();
        let second = other.directory().to_path_buf();
        drop(one);
        assert!(!first.exists(), "the first session's pages go with it");
        assert!(second.exists(), "the other session is still open");
        drop(other);
        assert!(!second.exists());
    }

    #[test]
    fn a_frame_knows_the_serial_and_size_it_was_minted_with() {
        let frame = PageFrame::new(FrameSerial::new(7), Size::new(320, 200));
        assert_eq!(frame.serial(), FrameSerial::new(7));
        assert_eq!(frame.size(), Size::new(320, 200));
    }
}
