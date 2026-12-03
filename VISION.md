# navigisto: an Emacs-like browser whose engine is a choice, not a fact

A browser is usually a program with a rendering engine inside it: the
engine draws the page and the browser is its chrome.  This one is the
other way around.  The browser draws the page -- it reads the HTML, lays
out the words, numbers the links, and shows them in a buffer -- and an
engine is a driver it asks for the HTML.

That is the whole idea, and it has three consequences that are worth
writing down.

## A page looks the same in every engine

The page is read once, by the browser, from HTML that any engine can hand
back.  So a page in Chrome, in Firefox, in WebKit and in Ladybird is one
page in one reader: the same faces, the same wrapping, the same link
numbers, the same mode line.  What changes is where the HTML came from,
and that is what a person wants to change when they change engines.

## An engine is a file, not a fork

A new engine is a new driver -- a translation from that engine's protocol
into the one page the browser reads -- and not a new browser.  The four
drivers here are each a few dozen to a few hundred lines, and the mock
one is a page written in Scheme, because a driver is meant to be testable
without the engine it drives.

## The browser works with no engine at all

The file engine draws what is on this computer, and the mock engine draws
what a test asks for, so a checkout of this tree is a browser before
Chrome or Firefox is installed.  A browser that could only be run after
the thing it browses the web with was installed would be a browser whose
first page is a download page.

## The mechanism is Rust, the policy is Scheme

Guile on this computer has HTTP and pipes but no sockets.  So the sockets
are a Rust host's -- spawn, connect, read a line, write a line -- and the
protocols are Scheme's: DevTools, Marionette and WebDriver are
translations in this tree, and the host knows nothing about any of them.
Nothing in the host knows what a page is, which is what keeps the engines
in the language the browser is written in.

The same host owns the window, and the same rule holds there.  A window
is a toolkit's job and the toolkit is GTK 4: shaping a page's text into
glyphs, scaling it on a HiDPI screen, reading a keystroke through an
input method and putting a URL on the clipboard are each a problem a
browser should not spend a decade on.  What the host receives is not a
page but a display list -- runs of text in cells, rectangles, a caret, a
scrollbar -- and what it sends back is what a person did: a key, a click,
a wheel, a resize.  The browser still decides where a line wraps, which
words are a link and what the mode line says, which is why a page reads
the same whichever engine fetched it.  A toolkit that drew the page would
be an engine by another name.

That is the one dependency this tree accepts, and it is accepted at the
seam rather than through it: the browser has no GTK in it, the host has no
page in it, and the JSON lines between them are the same lines the engines
are spoken to with.
