;;; navigisto -- an Emacs-like browser whose engine is a choice, not a fact
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; A keymap is a tree whose nodes are keys and whose leaves are commands, and
;;; a prefix key is a node that is another keymap: `C-x' is a keymap, and
;;; `C-x C-f' is a command inside it.  That is what makes `C-x' a prefix and
;;; not a command, and what lets a person bind a whole family of keys with one
;;; call.
;;;
;;; The keymaps are the mutable edge of this browser, the way they are in
;;; Emacs: a settings file adds a binding to `global-map' while it is read.
;;; Everything a keymap returns is a new keymap, so a mode can be handed the
;;; global keymap, add its own keys to it, and leave the global one alone --
;;; which is what a major mode's own keymap is.

;;; Code:

(define-module (navigisto keymap)
  #:use-module (ice-9 format)
  #:use-module (ice-9 match)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (srfi srfi-9)
  #:export (make-keymap
            keymap?
            keymap-bindings
            keymap-parent
            keymap-name
            keymap-parent!
            keymap-set
            keymap-set!
            define-key!
            lookup-key
            key-binding
            keymap-walk
            kbd
            key-sequence
            key-description
            key-valid?
            keymap-prefixes
            global-map))

(define-record-type <keymap>
  (%make-keymap bindings parent name)
  keymap?
  (bindings keymap-bindings)
  (parent keymap-parent keymap-parent!)
  (name keymap-name))

(define* (make-keymap #:key (parent #f) (name #f))
  "Return an empty keymap.

Its bindings are a hash table, table by key, so that a keymap with a
thousand keys is a lookup and not a walk; the table is copied when the
keymap is copied and not shared, so a key added to one keymap is not a key
added to the one it was made from."
  ;; A keymap's keys are strings, and the default table compares them with
  ;; `equal?', which is the only comparison a key needs.
  (%make-keymap (make-hash-table) parent name))

;;; ---- Keys and their sequences ----------------------------------------------

(define (key-string key)
  "Return KEY written as the one string a binding is stored under.

A character is written as itself, so `#\\f' is `f'; a symbol or a string is
its own spelling, which is how `<return>' and `M-x' are named."
  (cond ((char? key) (string key))
        ((symbol? key) (symbol->string key))
        ((string? key) key)
        (else (format #f "~a" key))))

(define (key-sequence keys)
  "Return KEYS as a list of key strings, one per keystroke.

KEYS is a string of keystrokes separated by spaces -- `\"C-x C-f\"' -- or a
list whose elements are keys, or one key on its own.  A string with no
space in it is one keystroke, which is what `\"\\C-c\"' is; and a string
that is only spaces is no keystroke at all, which is an error rather than
a key bound to nothing."
  (define (parts keys)
    (cond ((null? keys) '())
          ((char? keys) (list (key-string keys)))
          ((or (symbol? keys) (string? keys))
           (let ((text (key-string keys)))
             (string-tokenize text)))
          ((list? keys) (append-map parts keys))
          (else (list (key-string keys)))))
  (let ((sequence (parts keys)))
    (when (null? sequence)
      (error "navigisto: no key in" keys))
    sequence))

(define (kbd keys)
  "Return KEYS as the list of keystrokes `key-sequence' answers with.

This is Emacs's `kbd': a settings file writes `(kbd \"C-x C-f\")' and a
caller receives the list a keymap stores, so the two spellings of a key
sequence are one spelling."
  (key-sequence keys))

(define (key-description keys)
  "Return KEYS written the way a person reads them, one space between."
  (string-join (key-sequence keys) " "))

(define (key-valid? key)
  "Return #t when KEY is a keystroke a terminal can send.

The test is the spelling: a single character, a `C-' or `M-' prefix, a
named key in angle brackets, or one of the names Emacs gives a control
character.  A key that is not one of those is a binding nobody can type,
and a binding nobody can type is reported when it is written rather than
when it is pressed."
  (let ((text (key-string key)))
    (or (= (string-length text) 1)
      (and (> (string-length text) 2)
        (memv (string-ref text 1) '(#\-)))
      (string-prefix? "<" text))))

;;; ---- Setting and looking up -------------------------------------------------

(define (keymap-set keymap keys definition)
  "Return KEYMAP with KEYS bound to DEFINITION, the prefix maps made as needed.

DEFINITION is a command name, or a keymap that makes KEYS a prefix.  The
keymap handed in is not changed, so a caller can add a key to a mode's
keymap and keep the keymap it started from."
  (let ((copy (make-keymap #:parent (keymap-parent keymap)
                           #:name (keymap-name keymap))))
    (hash-for-each (lambda (key value) (hash-set! (keymap-bindings copy)
                                                  key value))
                   (keymap-bindings keymap))
    (let ((sequence (key-sequence keys)))
      (let loop ((keymap copy) (sequence sequence))
        (let ((key (car sequence))
              (rest (cdr sequence)))
          (if (null? rest)
            (begin (hash-set! (keymap-bindings keymap) key definition)
              keymap)
            (let* ((prefix (hash-ref (keymap-bindings keymap) key #f))
                   (existing (if (keymap? prefix)
                               prefix
                               (make-keymap #:name (list (keymap-name keymap)
                                                         key)))))
              (hash-set! (keymap-bindings keymap)
                         key
                         (loop existing rest))
              keymap)))))))

(define (keymap-set! keymap keys definition)
  "Bind KEYS to DEFINITION inside KEYMAP itself, and return KEYMAP.

This is the spelling a settings file uses, because a settings file is read
for its effect; a mode that has to leave the keymap it was handed alone
uses `keymap-set'."
  (let ((new (keymap-set keymap keys definition)))
    (hash-for-each (lambda (key value)
                     (hash-set! (keymap-bindings keymap) key value))
                   (keymap-bindings new))
    keymap))

(define (define-key! keymap keys definition)
  "Bind KEYS to DEFINITION in KEYMAP, and return DEFINITION.

This is Emacs's `define-key' under another name, and it is here so that a
key that has to be changed at run time -- a mode enabling its own keys --
does not have to be written twice."
  (keymap-set! keymap keys definition)
  definition)

(define (lookup-key keymap keys)
  "Return what KEYS are bound to in KEYMAP, or #f.

The answer is a command name when KEYS end at a command, a keymap when
they end at a prefix, and #f when nothing is bound.  The keymap's parent
is asked when this keymap has no binding of its own, which is what makes a
mode's keymap inherit the global one."
  (let ((sequence (key-sequence keys)))
    (let loop ((keymap keymap) (sequence sequence))
      (let ((key (car sequence))
            (rest (cdr sequence)))
        (let ((binding (hash-ref (keymap-bindings keymap) key #f)))
          (cond ((not binding)
                 (let ((parent (keymap-parent keymap)))
                   (if (and parent (not (eq? parent keymap)))
                     (loop parent sequence)
                     #f)))
                ((null? rest) binding)
                ((keymap? binding) (loop binding rest))
                (else #f)))))))

(define (key-binding keymap keys)
  "Return the command KEYS run, or #f when they do not run one.

A prefix key answers #f rather than the keymap, because a prefix is not
something a keystroke can run; `lookup-key' is what a caller that has to
tell the two apart asks."
  (let ((binding (lookup-key keymap keys)))
    (if (keymap? binding) #f binding)))

(define (keymap-walk keymap procedure)
  "Call PROCEDURE with a prefix key list and a binding, for every binding.

The walk is depth first and includes the bindings of a prefix keymap, which
is what `where-is' and a completion of every bound key are built on."
  (define (walk map prefix visited)
    (unless (memq map visited)
      (let ((seen (cons map visited)))
        (hash-for-each
         (lambda (key binding)
           (if (keymap? binding)
             (walk binding (append prefix (list key)) seen)
             (procedure (append prefix (list key)) binding)))
         (keymap-bindings map))
        (let ((parent (keymap-parent map)))
          (when (and parent (not (memq parent seen)))
            (walk parent prefix seen))))))
  (walk keymap '() '()))

(define (keymap-prefixes keymap)
  "Return every prefix key sequence of KEYMAP, longest last."
  (let ((prefixes '()))
    (define (walk map prefix visited)
      (unless (memq map visited)
        (let ((seen (cons map visited)))
          (hash-for-each
           (lambda (key binding)
             (when (keymap? binding)
               (set! prefixes
                     (append prefixes (list (append prefix (list key)))))
               (walk binding (append prefix (list key)) seen)))
           (keymap-bindings map)))))
    (walk keymap '() '())
    prefixes))

(define global-map (make-keymap #:name 'global-map))
