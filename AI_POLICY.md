# AI policy

This project is written by a person, with AI assistance, and the policy is
short because the important part is short.

## The authorship is human

The design of this browser -- its seam, its engines, its Emacs-likeness,
its tests -- is a person's.  AI is used as a tool: to type, to search, to
suggest, and to review.  A change is merged when a person understands it
and can explain it, and a commit that a person cannot explain is a commit
that should not be merged.

## The runtime is not AI

The browser makes no network request to a model, sends no page to a model,
and works with no model installed.  A browser that asked a model what a
page said would be a browser that sent the page to somebody else, which is
not what a browser is for.

## The engines are not AI

Chrome, Gecko, Ladybird and WebKit are used as they are installed, with
their own settings, and this browser does not add a model to any of them.

## The tests are not AI

The specs assert what a page reads as, and they pass or fail.  A test that
asked a model whether it passed would not be a test.
