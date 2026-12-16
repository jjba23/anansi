;; anansi -- the character and emoji pickers' data and insertion script
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; Emacs's `C-x 8' is how a person types a character the keyboard has no key for:
;; `C-x 8 RET' is `insert-char', and `emoji.el' puts a picker on the same prefix.
;; This module is the data and the pure half of that pair for anansi: curated
;; tables of characters and emoji, a search that also understands a code point
;; typed by hand, and the one JavaScript expression that inserts a string at the
;; caret of the focused field in the page.
;;
;; *Why a curated table and not a Unicode database.*  Guile has no Unicode name
;; index, and a browser should not fail at start-up because a `NamesList.txt'
;; was not fetched.  The tables below hold the characters a person actually
;; reaches for -- accents, dashes, quotes, currency, mathematics, arrows, Greek,
;; box drawing, fractions, invisible spaces and the common symbols -- and the
;; code-point reader covers everything else: `U+1F9E0' or `#x4E2D' inserts any
;; scalar value without it being in a table.  A name outside the table is found
;; by its code point, which is what a person who knows the code point types.
;;
;; *The script inserts where a browser has a caret.*  In Emacs `insert-char'
;; inserts at point; in a browser the point is the caret of the page's
;; `document.activeElement'.  `insert-text-script' therefore writes one
;; expression that inserts into an input or textarea through `setRangeText',
;; into a `contenteditable' element through a Selection range, dispatches the
;; `input' (and, for a field, `change') events so a page's own framework sees
;; the edit, and answers `inserted' or `no-editable' to the core.  The text
;; travels as a JSON string literal, so a quote or a control character in an
;; alias can never end the script early.
;;
;; Nothing here reads a file, names an OS or opens a socket (invariant 12): the
;; tables are values and the script is a string.

(define-module (anansi characters)
  #:declarative? #t
  #:use-module (srfi srfi-9)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (ice-9 format)
  #:use-module (json)
  #:use-module (anansi orderless)
  #:export (character-entry?
            character-entry-glyph
            character-entry-name
            character-entry-group
            character-entry-aliases
            character-entry-code-points
            character-entry-label
            character-entry-title
            character-entry-detail
            character-entry-annotation
            character-entry-preview
            character-entry-id
            character-entries
            emoji-entries
            character-entries-for-query
            emoji-entries-for-query
            character-entry-for-code-point
            parse-code-point
            code-point->string
            code-point->label
            insert-text-script))

;; ====== Refusing, not guessing ======

(define (refuse procedure message . arguments)
  (apply scm-error 'character-error procedure message arguments (list #f)))

;; ====== One entry ======

;; One picker row's data: what is inserted (GLYPH), what it is called (NAME), the
;; table it belongs to (GROUP), the words a search may use for it (ALIASES, a
;; string of space-separated words) and the code points the glyph is made of.
;; An emoji is a string of several characters, so the code points are a list and
;; not a single number.
(define-record-type <character-entry>
  (%make-character-entry glyph name group aliases code-points)
  character-entry?
  (glyph %character-entry-glyph)
  (name %character-entry-name)
  (group %character-entry-group)
  (aliases %character-entry-aliases)
  (code-points %character-entry-code-points))

(define (character-entry-glyph entry)
  "Return the string @var{entry} inserts: one character or one emoji sequence."
  (unless (character-entry? entry)
    (refuse 'character-entry-glyph "a character entry is expected, not ~s" entry))
  (%character-entry-glyph entry))

(define (character-entry-name entry)
  "Return @var{entry}'s name, as the words a person searches for."
  (unless (character-entry? entry)
    (refuse 'character-entry-name "a character entry is expected, not ~s" entry))
  (%character-entry-name entry))

(define (character-entry-group entry)
  "Return @var{entry}'s group, such as punctuation, greek or smileys."
  (unless (character-entry? entry)
    (refuse 'character-entry-group "a character entry is expected, not ~s" entry))
  (%character-entry-group entry))

(define (character-entry-aliases entry)
  "Return @var{entry}'s alias words as one string, or the empty string."
  (unless (character-entry? entry)
    (refuse 'character-entry-aliases "a character entry is expected, not ~s" entry))
  (%character-entry-aliases entry))

(define (character-entry-code-points entry)
  "Return the Unicode scalar values @var{entry}'s glyph is made of."
  (unless (character-entry? entry)
    (refuse 'character-entry-code-points
            "a character entry is expected, not ~s"
            entry))
  (%character-entry-code-points entry))

;; ====== Reading and writing one code point ======

;; The Unicode range, without the surrogate block a scalar value may not name.
(define %maximum-code-point #x10FFFF)
(define %minimum-code-point #x0020)
(define %surrogate-first #xD800)
(define %surrogate-last #xDFFF)

(define (code-point? value)
  (and (integer? value)
    (>= value %minimum-code-point)
    (<= value %maximum-code-point)
    (not (and (>= value %surrogate-first) (<= value %surrogate-last)))))

(define (code-point->string code-point)
  "Return the one-character string for @var{code-point}, or refuse by name.

The code point is a Unicode scalar value; a surrogate, a control character
below U+0020 and anything above U+10FFFF is refused with a sentence a caller can
show a person rather than turning into a broken page script."
  (unless (code-point? code-point)
    (refuse 'code-point->string
            "~s is not a printable Unicode scalar value" code-point))
  (string (integer->char code-point)))

(define (code-point->label code-point)
  "Return @var{code-point} as the label a prompt shows, such as U+2014.

The label is upper case and at least four digits; a code point above the Basic
Multilingual Plane keeps all its digits (U+1F600)."
  (unless (and (integer? code-point) (>= code-point 0)
            (<= code-point %maximum-code-point))
    (refuse 'code-point->label "~s is not a code point" code-point))
  (string-upcase (format #f "U+~4,'0x" code-point)))

(define (hex-digit? character)
  (or (char-numeric? character)
    (and (char>=? character #\a) (char<=? character #\f))))

(define (hex-digits->number text base)
  "Parse TEXT in BASE as a code point, or answer #f."
  (let ((number (and (> (string-length text) 0)
                  (string-every (if (= base 16) hex-digit? char-numeric?)
                                text)
                  (string->number text base))))
    (and number (code-point? number) number)))

(define (parse-code-point text)
  "Return the Unicode scalar value @var{text} spells, or @code{#f}.

@var{text} is the query a person typed in the character picker.  It accepts
Emacs's spellings -- @code{#x2014}, @code{0x2014}, @code{U+2014} and
@code{#o}/@code{#d} -- and the plain hex a person types without a prefix.  A
bare token is read as hex only when it holds a decimal digit and is at least two
characters long, so typing a name like @code{arrow} never doubles as a code
point while @code{2014} and @code{e9} do.

@example
(parse-code-point \"2014\")
@result{} 8212
(parse-code-point \"U+1F600\")
@result{} 128512
(parse-code-point \"em dash\")
@result{} #f
@end example"
  (let ((trimmed (string-trim-both (or text ""))))
    (if (string-null? trimmed)
      #f
      (let ((lower (string-downcase trimmed)))
        (cond
          [(or (string-prefix? "#x" lower) (string-prefix? "0x" lower)
             (string-prefix? "u+" lower))
           (hex-digits->number (substring lower 2) 16)]
          [(string-prefix? "#o" lower)
           (hex-digits->number (substring lower 2) 8)]
          [(string-prefix? "#d" lower)
           (hex-digits->number (substring lower 2) 10)]
          [(and (string-every char-numeric? lower) (>= (string-length lower) 2))
           (hex-digits->number lower 16)]
          [(and (string-every hex-digit? lower)
             (>= (string-length lower) 2)
             (string-any char-numeric? lower))
           (hex-digits->number lower 16)]
          [else #f])))))

;; ====== What a row says ======

(define (character-entry-label entry)
  "Return @var{entry}'s code points as a label: U+2014, or U+1F468 U+200D U+1F469."
  (string-join (map code-point->label (character-entry-code-points entry)) " "))

(define (character-entry-id entry)
  "Return @var{entry}'s stable id: its code points joined with dashes."
  (string-join (map (lambda (code-point)
                      (string-upcase (format #f "~x" code-point)))
                    (character-entry-code-points entry))
               "-"))

(define (character-entry-title entry)
  "Return @var{entry} as a prompt row's title: the glyph and its name."
  (format #f "~a  ~a" (character-entry-glyph entry) (character-entry-name entry)))

(define (character-entry-detail entry)
  "Return @var{entry} as a prompt row's detail: its group and alias words."
  (let ((group (character-entry-group entry))
        (aliases (character-entry-aliases entry)))
    (if (string-null? aliases)
      group
      (format #f "~a - ~a" group aliases))))

(define (character-entry-annotation entry)
  "Return @var{entry} as a prompt row's annotation: its code-point label."
  (character-entry-label entry))

(define (character-entry-preview entry)
  "Return @var{entry} as the one line a prompt's preview shows."
  (format #f "~a ~a | ~a | ~a"
          (character-entry-glyph entry)
          (character-entry-name entry)
          (character-entry-label entry)
          (character-entry-detail entry)))

;; The fields the orderless matcher searches for ENTRY: the same three fields a
;; prompt row has and the same weights (title 300, detail 200, annotation 100),
;; so a source may prefilter with this without disagreeing with the prompt's own
;; ranking.
(define (entry-search-fields entry)
  (list (cons 300 (character-entry-title entry))
        (cons 200 (character-entry-detail entry))
        (cons 100 (character-entry-annotation entry))))

;; Whether ENTRY matches the parsed orderless TERMS.
(define (entry-matches? terms entry)
  (or (null? terms) (orderless-match? terms (entry-search-fields entry))))

;; ====== Building the tables ======

;; One character, by code point: the glyph is computed from the scalar value so
;; the table cannot disagree with itself about what a row inserts.
(define (chr code-point name group aliases)
  (%make-character-entry (code-point->string code-point)
                         name group aliases (list code-point)))

;; One emoji, by its literal glyph: the code points are read from the string, so
;; a ZWJ sequence or a variation selector is part of the row without a second
;; table to keep in step.
(define (emoji glyph name group aliases)
  (%make-character-entry glyph name group aliases
                         (map char->integer (string->list glyph))))

;; A fallback entry for a code point that no table holds: its name is its label,
;; its group says where it came from, and it inserts the one character.
(define (code-point-entry code-point)
  (let ((label (code-point->label code-point)))
    (%make-character-entry (code-point->string code-point)
                           label "code point" "" (list code-point))))

;; The curated characters we ship.  Groups name the family a person searches
;; ("punctuation", "dash", "quotation", "currency", "math", "arrows", "greek",
;; "box drawing", "shapes", "symbols", "spaces", "combining", "fractions",
;; "latin", "brackets"), and the aliases are the words a person types that the
;; Unicode name does not say ("em dash", "smart quotes", "degree", "times").
(define %character-table
  (list
   ;; Accented Latin letters and ligatures.
   (chr #x00C0 "LATIN CAPITAL LETTER A WITH GRAVE" "latin" "A grave")
   (chr #x00C1 "LATIN CAPITAL LETTER A WITH ACUTE" "latin" "A acute")
   (chr #x00C2 "LATIN CAPITAL LETTER A WITH CIRCUMFLEX" "latin" "A hat")
   (chr #x00C3 "LATIN CAPITAL LETTER A WITH TILDE" "latin" "A tilde")
   (chr #x00C4 "LATIN CAPITAL LETTER A WITH DIAERESIS" "latin" "A umlaut")
   (chr #x00C5 "LATIN CAPITAL LETTER A WITH RING ABOVE" "latin" "A ring")
   (chr #x00C6 "LATIN CAPITAL LETTER AE" "latin" "AE")
   (chr #x00C7 "LATIN CAPITAL LETTER C WITH CEDILLA" "latin" "C cedilla")
   (chr #x00C8 "LATIN CAPITAL LETTER E WITH GRAVE" "latin" "E grave")
   (chr #x00C9 "LATIN CAPITAL LETTER E WITH ACUTE" "latin" "E acute")
   (chr #x00CA "LATIN CAPITAL LETTER E WITH CIRCUMFLEX" "latin" "E hat")
   (chr #x00CB "LATIN CAPITAL LETTER E WITH DIAERESIS" "latin" "E umlaut")
   (chr #x00CC "LATIN CAPITAL LETTER I WITH GRAVE" "latin" "I grave")
   (chr #x00CD "LATIN CAPITAL LETTER I WITH ACUTE" "latin" "I acute")
   (chr #x00CE "LATIN CAPITAL LETTER I WITH CIRCUMFLEX" "latin" "I hat")
   (chr #x00CF "LATIN CAPITAL LETTER I WITH DIAERESIS" "latin" "I umlaut")
   (chr #x00D0 "LATIN CAPITAL LETTER ETH" "latin" "eth")
   (chr #x00D1 "LATIN CAPITAL LETTER N WITH TILDE" "latin" "N tilde")
   (chr #x00D2 "LATIN CAPITAL LETTER O WITH GRAVE" "latin" "O grave")
   (chr #x00D3 "LATIN CAPITAL LETTER O WITH ACUTE" "latin" "O acute")
   (chr #x00D4 "LATIN CAPITAL LETTER O WITH CIRCUMFLEX" "latin" "O hat")
   (chr #x00D5 "LATIN CAPITAL LETTER O WITH TILDE" "latin" "O tilde")
   (chr #x00D6 "LATIN CAPITAL LETTER O WITH DIAERESIS" "latin" "O umlaut")
   (chr #x00D8 "LATIN CAPITAL LETTER O WITH STROKE" "latin" "O slash")
   (chr #x00D9 "LATIN CAPITAL LETTER U WITH GRAVE" "latin" "U grave")
   (chr #x00DA "LATIN CAPITAL LETTER U WITH ACUTE" "latin" "U acute")
   (chr #x00DB "LATIN CAPITAL LETTER U WITH CIRCUMFLEX" "latin" "U hat")
   (chr #x00DC "LATIN CAPITAL LETTER U WITH DIAERESIS" "latin" "U umlaut")
   (chr #x00DD "LATIN CAPITAL LETTER Y WITH ACUTE" "latin" "Y acute")
   (chr #x00DE "LATIN CAPITAL LETTER THORN" "latin" "thorn")
   (chr #x00DF "LATIN SMALL LETTER SHARP S" "latin" "eszett sharp s")
   (chr #x00E0 "LATIN SMALL LETTER A WITH GRAVE" "latin" "a grave")
   (chr #x00E1 "LATIN SMALL LETTER A WITH ACUTE" "latin" "a acute")
   (chr #x00E2 "LATIN SMALL LETTER A WITH CIRCUMFLEX" "latin" "a hat")
   (chr #x00E3 "LATIN SMALL LETTER A WITH TILDE" "latin" "a tilde")
   (chr #x00E4 "LATIN SMALL LETTER A WITH DIAERESIS" "latin" "a umlaut")
   (chr #x00E5 "LATIN SMALL LETTER A WITH RING ABOVE" "latin" "a ring")
   (chr #x00E6 "LATIN SMALL LETTER AE" "latin" "ae")
   (chr #x00E7 "LATIN SMALL LETTER C WITH CEDILLA" "latin" "c cedilla")
   (chr #x00E8 "LATIN SMALL LETTER E WITH GRAVE" "latin" "e grave")
   (chr #x00E9 "LATIN SMALL LETTER E WITH ACUTE" "latin" "e acute")
   (chr #x00EA "LATIN SMALL LETTER E WITH CIRCUMFLEX" "latin" "e hat")
   (chr #x00EB "LATIN SMALL LETTER E WITH DIAERESIS" "latin" "e umlaut")
   (chr #x00EC "LATIN SMALL LETTER I WITH GRAVE" "latin" "i grave")
   (chr #x00ED "LATIN SMALL LETTER I WITH ACUTE" "latin" "i acute")
   (chr #x00EE "LATIN SMALL LETTER I WITH CIRCUMFLEX" "latin" "i hat")
   (chr #x00EF "LATIN SMALL LETTER I WITH DIAERESIS" "latin" "i umlaut")
   (chr #x00F0 "LATIN SMALL LETTER ETH" "latin" "eth")
   (chr #x00F1 "LATIN SMALL LETTER N WITH TILDE" "latin" "n tilde")
   (chr #x00F2 "LATIN SMALL LETTER O WITH GRAVE" "latin" "o grave")
   (chr #x00F3 "LATIN SMALL LETTER O WITH ACUTE" "latin" "o acute")
   (chr #x00F4 "LATIN SMALL LETTER O WITH CIRCUMFLEX" "latin" "o hat")
   (chr #x00F5 "LATIN SMALL LETTER O WITH TILDE" "latin" "o tilde")
   (chr #x00F6 "LATIN SMALL LETTER O WITH DIAERESIS" "latin" "o umlaut")
   (chr #x00F8 "LATIN SMALL LETTER O WITH STROKE" "latin" "o slash")
   (chr #x00F9 "LATIN SMALL LETTER U WITH GRAVE" "latin" "u grave")
   (chr #x00FA "LATIN SMALL LETTER U WITH ACUTE" "latin" "u acute")
   (chr #x00FB "LATIN SMALL LETTER U WITH CIRCUMFLEX" "latin" "u hat")
   (chr #x00FC "LATIN SMALL LETTER U WITH DIAERESIS" "latin" "u umlaut")
   (chr #x00FD "LATIN SMALL LETTER Y WITH ACUTE" "latin" "y acute")
   (chr #x00FE "LATIN SMALL LETTER THORN" "latin" "thorn")
   (chr #x00FF "LATIN SMALL LETTER Y WITH DIAERESIS" "latin" "y umlaut")
   (chr #x0152 "LATIN CAPITAL LIGATURE OE" "latin" "OE")
   (chr #x0153 "LATIN SMALL LIGATURE OE" "latin" "oe")
   (chr #x0141 "LATIN CAPITAL LETTER L WITH STROKE" "latin" "L slash")
   (chr #x0142 "LATIN SMALL LETTER L WITH STROKE" "latin" "l slash")
   (chr #x0160 "LATIN CAPITAL LETTER S WITH CARON" "latin" "S hacek")
   (chr #x0161 "LATIN SMALL LETTER S WITH CARON" "latin" "s hacek")
   (chr #x017D "LATIN CAPITAL LETTER Z WITH CARON" "latin" "Z hacek")
   (chr #x017E "LATIN SMALL LETTER Z WITH CARON" "latin" "z hacek")
   ;; Punctuation and typography.
   (chr #x00A1 "INVERTED EXCLAMATION MARK" "punctuation" "exclamation")
   (chr #x00A7 "SECTION SIGN" "punctuation" "section legal")
   (chr #x00B6 "PILCROW SIGN" "punctuation" "paragraph pilcrow")
   (chr #x00BF "INVERTED QUESTION MARK" "punctuation" "question")
   (chr #x2010 "HYPHEN" "dash" "dash")
   (chr #x2011 "NON-BREAKING HYPHEN" "dash" "dash nbsp")
   (chr #x2012 "FIGURE DASH" "dash" "dash")
   (chr #x2013 "EN DASH" "dash" "en dash")
   (chr #x2014 "EM DASH" "dash" "em dash long dash")
   (chr #x2015 "HORIZONTAL BAR" "dash" "bar")
   (chr #x2018 "LEFT SINGLE QUOTATION MARK" "quotation" "quote smart")
   (chr #x2019 "RIGHT SINGLE QUOTATION MARK" "quotation" "quote smart apostrophe")
   (chr #x201A "SINGLE LOW-9 QUOTATION MARK" "quotation" "quote")
   (chr #x201C "LEFT DOUBLE QUOTATION MARK" "quotation" "quote smart")
   (chr #x201D "RIGHT DOUBLE QUOTATION MARK" "quotation" "quote smart")
   (chr #x201E "DOUBLE LOW-9 QUOTATION MARK" "quotation" "quote")
   (chr #x00AB "LEFT-POINTING DOUBLE ANGLE QUOTATION MARK" "quotation" "guillemet")
   (chr #x00BB "RIGHT-POINTING DOUBLE ANGLE QUOTATION MARK" "quotation" "guillemet")
   (chr #x2039 "SINGLE LEFT-POINTING ANGLE QUOTATION MARK" "quotation" "guillemet")
   (chr #x203A "SINGLE RIGHT-POINTING ANGLE QUOTATION MARK" "quotation" "guillemet")
   (chr #x2020 "DAGGER" "punctuation" "dagger")
   (chr #x2021 "DOUBLE DAGGER" "punctuation" "double dagger")
   (chr #x2022 "BULLET" "punctuation" "bullet")
   (chr #x2026 "HORIZONTAL ELLIPSIS" "punctuation" "ellipsis dots")
   (chr #x2030 "PER MILLE SIGN" "punctuation" "per mille")
   (chr #x2032 "PRIME" "punctuation" "prime minute")
   (chr #x2033 "DOUBLE PRIME" "punctuation" "double prime second")
   (chr #x2044 "FRACTION SLASH" "fractions" "fraction slash")
   (chr #x00B7 "MIDDLE DOT" "punctuation" "middle dot interpunct")
   (chr #x2116 "NUMERO SIGN" "symbols" "numero number")
   (chr #x3001 "IDEOGRAPHIC COMMA" "punctuation" "cjk comma")
   (chr #x3002 "IDEOGRAPHIC FULL STOP" "punctuation" "cjk full stop")
   (chr #x3008 "LEFT ANGLE BRACKET" "brackets" "cjk bracket")
   (chr #x3009 "RIGHT ANGLE BRACKET" "brackets" "cjk bracket")
   (chr #x300A "LEFT DOUBLE ANGLE BRACKET" "brackets" "cjk bracket")
   (chr #x300B "RIGHT DOUBLE ANGLE BRACKET" "brackets" "cjk bracket")
   (chr #x300C "LEFT CORNER BRACKET" "brackets" "cjk corner quote")
   (chr #x300D "RIGHT CORNER BRACKET" "brackets" "cjk corner quote")
   (chr #x300E "LEFT WHITE CORNER BRACKET" "brackets" "cjk corner quote")
   (chr #x300F "RIGHT WHITE CORNER BRACKET" "brackets" "cjk corner quote")
   (chr #x3010 "LEFT BLACK LENTICULAR BRACKET" "brackets" "lenticular")
   (chr #x3011 "RIGHT BLACK LENTICULAR BRACKET" "brackets" "lenticular")
   ;; Spaces and invisible characters.
   (chr #x00A0 "NO-BREAK SPACE" "spaces" "nbsp nonbreaking")
   (chr #x2002 "EN SPACE" "spaces" "space")
   (chr #x2003 "EM SPACE" "spaces" "space")
   (chr #x2009 "THIN SPACE" "spaces" "space")
   (chr #x200A "HAIR SPACE" "spaces" "space")
   (chr #x200B "ZERO WIDTH SPACE" "spaces" "zwsp invisible")
   (chr #x202F "NARROW NO-BREAK SPACE" "spaces" "nnbsp space")
   (chr #x2060 "WORD JOINER" "spaces" "wj invisible")
   (chr #xFEFF "ZERO WIDTH NO-BREAK SPACE" "spaces" "bom byte order mark")
   (chr #x3000 "IDEOGRAPHIC SPACE" "spaces" "cjk space")
   ;; Combining marks.
   (chr #x0300 "COMBINING GRAVE ACCENT" "combining" "accent grave")
   (chr #x0301 "COMBINING ACUTE ACCENT" "combining" "accent acute")
   (chr #x0302 "COMBINING CIRCUMFLEX ACCENT" "combining" "accent hat")
   (chr #x0303 "COMBINING TILDE" "combining" "accent tilde")
   (chr #x0304 "COMBINING MACRON" "combining" "accent macron")
   (chr #x0306 "COMBINING BREVE" "combining" "accent breve")
   (chr #x0307 "COMBINING DOT ABOVE" "combining" "accent dot")
   (chr #x0308 "COMBINING DIAERESIS" "combining" "accent umlaut")
   (chr #x030A "COMBINING RING ABOVE" "combining" "accent ring")
   (chr #x0327 "COMBINING CEDILLA" "combining" "accent cedilla")
   (chr #x0338 "COMBINING LONG SOLIDUS OVERLAY" "combining" "slash overlay")
   ;; Currency.
   (chr #x00A2 "CENT SIGN" "currency" "cent")
   (chr #x00A3 "POUND SIGN" "currency" "pound sterling")
   (chr #x00A4 "CURRENCY SIGN" "currency" "currency")
   (chr #x00A5 "YEN SIGN" "currency" "yen yuan")
   (chr #x20A9 "WON SIGN" "currency" "won korea")
   (chr #x20AC "EURO SIGN" "currency" "euro")
   (chr #x20B9 "INDIAN RUPEE SIGN" "currency" "rupee")
   (chr #x20BA "TURKISH LIRA SIGN" "currency" "lira")
   (chr #x20BD "RUBLE SIGN" "currency" "ruble")
   (chr #x20BF "BITCOIN SIGN" "currency" "bitcoin btc")
   ;; Mathematical operators and signs.
   (chr #x00B0 "DEGREE SIGN" "symbols" "degree temperature")
   (chr #x00B1 "PLUS-MINUS SIGN" "math" "plus minus")
   (chr #x00B2 "SUPERSCRIPT TWO" "math" "squared power")
   (chr #x00B3 "SUPERSCRIPT THREE" "math" "cubed power")
   (chr #x00B9 "SUPERSCRIPT ONE" "math" "power")
   (chr #x00B5 "MICRO SIGN" "symbols" "micro mu")
   (chr #x00D7 "MULTIPLICATION SIGN" "math" "times multiply")
   (chr #x00F7 "DIVISION SIGN" "math" "divide obelus")
   (chr #x2102 "DOUBLE-STRUCK CAPITAL C" "math" "complex numbers")
   (chr #x210F "PLANCK CONSTANT OVER TWO PI" "math" "planck hbar")
   (chr #x2113 "SCRIPT SMALL L" "math" "laplace litre")
   (chr #x211D "DOUBLE-STRUCK CAPITAL R" "math" "real numbers")
   (chr #x2124 "DOUBLE-STRUCK CAPITAL Z" "math" "integers")
   (chr #x2200 "FOR ALL" "math" "forall universal")
   (chr #x2202 "PARTIAL DIFFERENTIAL" "math" "partial derivative")
   (chr #x2203 "THERE EXISTS" "math" "exists existential")
   (chr #x2205 "EMPTY SET" "math" "empty set")
   (chr #x2207 "NABLA" "math" "nabla del gradient")
   (chr #x2208 "ELEMENT OF" "math" "in element")
   (chr #x2209 "NOT AN ELEMENT OF" "math" "notin")
   (chr #x220F "N-ARY PRODUCT" "math" "product")
   (chr #x2211 "N-ARY SUMMATION" "math" "sum sigma")
   (chr #x2212 "MINUS SIGN" "math" "minus")
   (chr #x221A "SQUARE ROOT" "math" "sqrt radical")
   (chr #x221D "PROPORTIONAL TO" "math" "proportional")
   (chr #x221E "INFINITY" "math" "infinity")
   (chr #x2220 "ANGLE" "math" "angle")
   (chr #x2227 "LOGICAL AND" "math" "and wedge")
   (chr #x2228 "LOGICAL OR" "math" "or vee")
   (chr #x2229 "INTERSECTION" "math" "intersection cap")
   (chr #x222A "UNION" "math" "union cup")
   (chr #x222B "INTEGRAL" "math" "integral")
   (chr #x2234 "THEREFORE" "math" "therefore")
   (chr #x2235 "BECAUSE" "math" "because")
   (chr #x223C "TILDE OPERATOR" "math" "tilde")
   (chr #x2248 "ALMOST EQUAL TO" "math" "approx almost equal")
   (chr #x2260 "NOT EQUAL TO" "math" "not equal neq")
   (chr #x2261 "IDENTICAL TO" "math" "identical equiv")
   (chr #x2264 "LESS-THAN OR EQUAL TO" "math" "less equal leq")
   (chr #x2265 "GREATER-THAN OR EQUAL TO" "math" "greater equal geq")
   (chr #x2282 "SUBSET OF" "math" "subset")
   (chr #x2283 "SUPERSET OF" "math" "superset")
   (chr #x2286 "SUBSET OF OR EQUAL TO" "math" "subseteq")
   (chr #x2287 "SUPERSET OF OR EQUAL TO" "math" "superseteq")
   (chr #x2295 "CIRCLED PLUS" "math" "oplus")
   (chr #x2297 "CIRCLED TIMES" "math" "otimes")
   (chr #x22A5 "UP TACK" "math" "perpendicular bottom")
   (chr #x22C5 "DOT OPERATOR" "math" "dot product")
   (chr #x22EF "MIDLINE HORIZONTAL ELLIPSIS" "math" "cdots ellipsis")
   (chr #x27E8 "MATHEMATICAL LEFT ANGLE BRACKET" "math" "langle bra")
   (chr #x27E9 "MATHEMATICAL RIGHT ANGLE BRACKET" "math" "rangle ket")
   ;; Arrows.
   (chr #x2190 "LEFTWARDS ARROW" "arrows" "left arrow back")
   (chr #x2191 "UPWARDS ARROW" "arrows" "up arrow")
   (chr #x2192 "RIGHTWARDS ARROW" "arrows" "right arrow")
   (chr #x2193 "DOWNWARDS ARROW" "arrows" "down arrow")
   (chr #x2194 "LEFT RIGHT ARROW" "arrows" "left right arrow")
   (chr #x2195 "UP DOWN ARROW" "arrows" "up down arrow")
   (chr #x2196 "NORTH WEST ARROW" "arrows" "up left arrow")
   (chr #x2197 "NORTH EAST ARROW" "arrows" "up right arrow")
   (chr #x2198 "SOUTH EAST ARROW" "arrows" "down right arrow")
   (chr #x2199 "SOUTH WEST ARROW" "arrows" "down left arrow")
   (chr #x21A9 "LEFTWARDS ARROW WITH HOOK" "arrows" "return enter arrow")
   (chr #x21AA "RIGHTWARDS ARROW WITH HOOK" "arrows" "redo arrow")
   (chr #x21D0 "LEFTWARDS DOUBLE ARROW" "arrows" "left double arrow")
   (chr #x21D1 "UPWARDS DOUBLE ARROW" "arrows" "up double arrow")
   (chr #x21D2 "RIGHTWARDS DOUBLE ARROW" "arrows" "right double arrow implies")
   (chr #x21D3 "DOWNWARDS DOUBLE ARROW" "arrows" "down double arrow")
   (chr #x21D4 "LEFT RIGHT DOUBLE ARROW" "arrows" "iff double arrow")
   (chr #x27F5 "LONG LEFTWARDS ARROW" "arrows" "long left arrow")
   (chr #x27F6 "LONG RIGHTWARDS ARROW" "arrows" "long right arrow")
   (chr #x27F7 "LONG LEFT RIGHT ARROW" "arrows" "long arrow")
   ;; Greek alphabet.
   (chr #x0391 "GREEK CAPITAL LETTER ALPHA" "greek" "alpha A")
   (chr #x0392 "GREEK CAPITAL LETTER BETA" "greek" "beta B")
   (chr #x0393 "GREEK CAPITAL LETTER GAMMA" "greek" "gamma G")
   (chr #x0394 "GREEK CAPITAL LETTER DELTA" "greek" "delta D")
   (chr #x0395 "GREEK CAPITAL LETTER EPSILON" "greek" "epsilon E")
   (chr #x0396 "GREEK CAPITAL LETTER ZETA" "greek" "zeta Z")
   (chr #x0397 "GREEK CAPITAL LETTER ETA" "greek" "eta H")
   (chr #x0398 "GREEK CAPITAL LETTER THETA" "greek" "theta")
   (chr #x0399 "GREEK CAPITAL LETTER IOTA" "greek" "iota I")
   (chr #x039A "GREEK CAPITAL LETTER KAPPA" "greek" "kappa K")
   (chr #x039B "GREEK CAPITAL LETTER LAMDA" "greek" "lambda L")
   (chr #x039C "GREEK CAPITAL LETTER MU" "greek" "mu M")
   (chr #x039D "GREEK CAPITAL LETTER NU" "greek" "nu N")
   (chr #x039E "GREEK CAPITAL LETTER XI" "greek" "xi")
   (chr #x039F "GREEK CAPITAL LETTER OMICRON" "greek" "omicron O")
   (chr #x03A0 "GREEK CAPITAL LETTER PI" "greek" "pi P")
   (chr #x03A1 "GREEK CAPITAL LETTER RHO" "greek" "rho P")
   (chr #x03A3 "GREEK CAPITAL LETTER SIGMA" "greek" "sigma sum")
   (chr #x03A4 "GREEK CAPITAL LETTER TAU" "greek" "tau T")
   (chr #x03A5 "GREEK CAPITAL LETTER UPSILON" "greek" "upsilon Y")
   (chr #x03A6 "GREEK CAPITAL LETTER PHI" "greek" "phi F")
   (chr #x03A7 "GREEK CAPITAL LETTER CHI" "greek" "chi X")
   (chr #x03A8 "GREEK CAPITAL LETTER PSI" "greek" "psi")
   (chr #x03A9 "GREEK CAPITAL LETTER OMEGA" "greek" "omega ohm")
   (chr #x03B1 "GREEK SMALL LETTER ALPHA" "greek" "alpha")
   (chr #x03B2 "GREEK SMALL LETTER BETA" "greek" "beta")
   (chr #x03B3 "GREEK SMALL LETTER GAMMA" "greek" "gamma")
   (chr #x03B4 "GREEK SMALL LETTER DELTA" "greek" "delta")
   (chr #x03B5 "GREEK SMALL LETTER EPSILON" "greek" "epsilon")
   (chr #x03B6 "GREEK SMALL LETTER ZETA" "greek" "zeta")
   (chr #x03B7 "GREEK SMALL LETTER ETA" "greek" "eta")
   (chr #x03B8 "GREEK SMALL LETTER THETA" "greek" "theta")
   (chr #x03B9 "GREEK SMALL LETTER IOTA" "greek" "iota")
   (chr #x03BA "GREEK SMALL LETTER KAPPA" "greek" "kappa")
   (chr #x03BB "GREEK SMALL LETTER LAMDA" "greek" "lambda")
   (chr #x03BC "GREEK SMALL LETTER MU" "greek" "mu micro")
   (chr #x03BD "GREEK SMALL LETTER NU" "greek" "nu")
   (chr #x03BE "GREEK SMALL LETTER XI" "greek" "xi")
   (chr #x03BF "GREEK SMALL LETTER OMICRON" "greek" "omicron")
   (chr #x03C0 "GREEK SMALL LETTER PI" "greek" "pi")
   (chr #x03C1 "GREEK SMALL LETTER RHO" "greek" "rho")
   (chr #x03C2 "GREEK SMALL LETTER FINAL SIGMA" "greek" "final sigma")
   (chr #x03C3 "GREEK SMALL LETTER SIGMA" "greek" "sigma")
   (chr #x03C4 "GREEK SMALL LETTER TAU" "greek" "tau")
   (chr #x03C5 "GREEK SMALL LETTER UPSILON" "greek" "upsilon")
   (chr #x03C6 "GREEK SMALL LETTER PHI" "greek" "phi")
   (chr #x03C7 "GREEK SMALL LETTER CHI" "greek" "chi")
   (chr #x03C8 "GREEK SMALL LETTER PSI" "greek" "psi")
   (chr #x03C9 "GREEK SMALL LETTER OMEGA" "greek" "omega")
   ;; Fractions.
   (chr #x00BC "VULGAR FRACTION ONE QUARTER" "fractions" "quarter")
   (chr #x00BD "VULGAR FRACTION ONE HALF" "fractions" "half")
   (chr #x00BE "VULGAR FRACTION THREE QUARTERS" "fractions" "three quarters")
   (chr #x2153 "VULGAR FRACTION ONE THIRD" "fractions" "third")
   (chr #x2154 "VULGAR FRACTION TWO THIRDS" "fractions" "two thirds")
   (chr #x2155 "VULGAR FRACTION ONE FIFTH" "fractions" "fifth")
   (chr #x2159 "VULGAR FRACTION ONE SIXTH" "fractions" "sixth")
   (chr #x215B "VULGAR FRACTION ONE EIGHTH" "fractions" "eighth")
   ;; Box drawing.
   (chr #x2500 "BOX DRAWINGS LIGHT HORIZONTAL" "box drawing" "line horizontal")
   (chr #x2502 "BOX DRAWINGS LIGHT VERTICAL" "box drawing" "line vertical")
   (chr #x250C "BOX DRAWINGS LIGHT DOWN AND RIGHT" "box drawing" "corner top left")
   (chr #x2510 "BOX DRAWINGS LIGHT DOWN AND LEFT" "box drawing" "corner top right")
   (chr #x2514 "BOX DRAWINGS LIGHT UP AND RIGHT" "box drawing" "corner bottom left")
   (chr #x2518 "BOX DRAWINGS LIGHT UP AND LEFT" "box drawing" "corner bottom right")
   (chr #x251C "BOX DRAWINGS LIGHT VERTICAL AND RIGHT" "box drawing" "tee left")
   (chr #x2524 "BOX DRAWINGS LIGHT VERTICAL AND LEFT" "box drawing" "tee right")
   (chr #x252C "BOX DRAWINGS LIGHT DOWN AND HORIZONTAL" "box drawing" "tee down")
   (chr #x2534 "BOX DRAWINGS LIGHT UP AND HORIZONTAL" "box drawing" "tee up")
   (chr #x253C "BOX DRAWINGS LIGHT VERTICAL AND HORIZONTAL" "box drawing" "cross")
   (chr #x2550 "BOX DRAWINGS DOUBLE HORIZONTAL" "box drawing" "double line")
   (chr #x2551 "BOX DRAWINGS DOUBLE VERTICAL" "box drawing" "double line")
   (chr #x2554 "BOX DRAWINGS DOUBLE DOWN AND RIGHT" "box drawing" "double corner")
   (chr #x2557 "BOX DRAWINGS DOUBLE DOWN AND LEFT" "box drawing" "double corner")
   (chr #x255A "BOX DRAWINGS DOUBLE UP AND RIGHT" "box drawing" "double corner")
   (chr #x255D "BOX DRAWINGS DOUBLE UP AND LEFT" "box drawing" "double corner")
   ;; Geometric shapes and dingbats.
   (chr #x25A0 "BLACK SQUARE" "shapes" "square filled")
   (chr #x25A1 "WHITE SQUARE" "shapes" "square outline")
   (chr #x25B2 "BLACK UP-POINTING TRIANGLE" "shapes" "triangle up")
   (chr #x25B3 "WHITE UP-POINTING TRIANGLE" "shapes" "triangle up")
   (chr #x25B6 "BLACK RIGHT-POINTING TRIANGLE" "shapes" "triangle right play")
   (chr #x25B7 "WHITE RIGHT-POINTING TRIANGLE" "shapes" "triangle right")
   (chr #x25BC "BLACK DOWN-POINTING TRIANGLE" "shapes" "triangle down")
   (chr #x25BD "WHITE DOWN-POINTING TRIANGLE" "shapes" "triangle down")
   (chr #x25C0 "BLACK LEFT-POINTING TRIANGLE" "shapes" "triangle left")
   (chr #x25C1 "WHITE LEFT-POINTING TRIANGLE" "shapes" "triangle left")
   (chr #x25C6 "BLACK DIAMOND" "shapes" "diamond filled")
   (chr #x25C7 "WHITE DIAMOND" "shapes" "diamond outline")
   (chr #x25CB "WHITE CIRCLE" "shapes" "circle outline")
   (chr #x25CF "BLACK CIRCLE" "shapes" "circle filled")
   (chr #x2605 "BLACK STAR" "shapes" "star filled")
   (chr #x2606 "WHITE STAR" "shapes" "star outline")
   (chr #x2713 "CHECK MARK" "symbols" "check tick")
   (chr #x2714 "HEAVY CHECK MARK" "symbols" "check tick")
   (chr #x2715 "MULTIPLICATION X" "symbols" "cross x")
   (chr #x2716 "HEAVY MULTIPLICATION X" "symbols" "cross x")
   (chr #x2717 "BALLOT X" "symbols" "cross x wrong")
   (chr #x2718 "HEAVY BALLOT X" "symbols" "cross x wrong")
   (chr #x2726 "BLACK FOUR POINTED STAR" "shapes" "star sparkle")
   (chr #x2727 "WHITE FOUR POINTED STAR" "shapes" "star sparkle")
   (chr #x2736 "SIX POINTED BLACK STAR" "shapes" "star")
   ;; Signature and symbol characters.
   (chr #x00A8 "DIAERESIS" "symbols" "umlaut accent")
   (chr #x00A9 "COPYRIGHT SIGN" "symbols" "copyright")
   (chr #x00AC "NOT SIGN" "math" "not negate")
   (chr #x00AD "SOFT HYPHEN" "dash" "soft hyphen shy")
   (chr #x00AE "REGISTERED SIGN" "symbols" "registered")
   (chr #x00B4 "ACUTE ACCENT" "symbols" "accent acute")
   (chr #x00B8 "CEDILLA" "symbols" "accent cedilla")
   (chr #x2122 "TRADE MARK SIGN" "symbols" "trademark tm")
   (chr #x2126 "OHM SIGN" "symbols" "ohm omega")
   (chr #x2639 "WHITE FROWNING FACE" "symbols" "frowning face sad")
   (chr #x263A "WHITE SMILING FACE" "symbols" "smiling face happy")
   (chr #x2640 "FEMALE SIGN" "symbols" "female venus")
   (chr #x2642 "MALE SIGN" "symbols" "male mars")
   (chr #x26A0 "WARNING SIGN" "symbols" "warning caution")))

;; The curated emoji table.  Each row is (glyph name group keywords); the code
;; points are read from the glyph, so a variation selector or a ZWJ sequence is
;; part of the row and a search for a base code point still finds it through the
;; annotation.  Groups mirror the Unicode emoji groups a person thinks in.
(define %emoji-table
  (list
   ;; Smileys and emotion.
   (emoji "😀" "grinning face" "smileys" "grin happy smile face")
   (emoji "😃" "grinning face with big eyes" "smileys" "grin happy smile")
   (emoji "😄" "grinning face with smiling eyes" "smileys" "grin happy smile")
   (emoji "😁" "beaming face with smiling eyes" "smileys" "grin beam happy")
   (emoji "😆" "grinning squinting face" "smileys" "laugh grin happy")
   (emoji "😅" "grinning face with sweat" "smileys" "sweat relief laugh")
   (emoji "🤣" "rolling on the floor laughing" "smileys" "rofl laugh")
   (emoji "😂" "face with tears of joy" "smileys" "cry laugh lol tears")
   (emoji "🙂" "slightly smiling face" "smileys" "smile happy")
   (emoji "🙃" "upside-down face" "smileys" "silly upside down")
   (emoji "😉" "winking face" "smileys" "wink")
   (emoji "😊" "smiling face with smiling eyes" "smileys" "blush happy")
   (emoji "😇" "smiling face with halo" "smileys" "angel innocent halo")
   (emoji "🥰" "smiling face with hearts" "smileys" "love hearts adore")
   (emoji "😍" "smiling face with heart-eyes" "smileys" "love heart eyes")
   (emoji "🤩" "star-struck" "smileys" "star struck excited")
   (emoji "😘" "face blowing a kiss" "smileys" "kiss love")
   (emoji "😗" "kissing face" "smileys" "kiss")
   (emoji "😋" "face savoring food" "smileys" "yum delicious tasty")
   (emoji "😜" "winking face with tongue" "smileys" "tongue wink silly")
   (emoji "🤪" "zany face" "smileys" "crazy silly zany")
   (emoji "😝" "squinting face with tongue" "smileys" "tongue squint silly")
   (emoji "🤑" "money-mouth face" "smileys" "money rich dollar")
   (emoji "🤗" "hugging face" "smileys" "hug embrace")
   (emoji "🤭" "face with hand over mouth" "smileys" "oops giggle")
   (emoji "🤫" "shushing face" "smileys" "quiet shush silence")
   (emoji "🤔" "thinking face" "smileys" "think ponder hmm")
   (emoji "🤐" "zipper-mouth face" "smileys" "zip quiet secret")
   (emoji "🤨" "face with raised eyebrow" "smileys" "skeptical eyebrow")
   (emoji "😐" "neutral face" "smileys" "meh neutral")
   (emoji "😑" "expressionless face" "smileys" "blank expressionless")
   (emoji "😶" "face without mouth" "smileys" "silent speechless")
   (emoji "😏" "smirking face" "smileys" "smirk")
   (emoji "😒" "unamused face" "smileys" "unamused annoyed")
   (emoji "🙄" "face with rolling eyes" "smileys" "eye roll")
   (emoji "😬" "grimacing face" "smileys" "grimace awkward")
   (emoji "😮" "face with open mouth" "smileys" "surprised wow")
   (emoji "😴" "sleeping face" "smileys" "sleep zzz tired")
   (emoji "😷" "face with medical mask" "smileys" "mask sick medical")
   (emoji "🤒" "face with thermometer" "smileys" "sick fever ill")
   (emoji "🤕" "face with head-bandage" "smileys" "hurt injury bandage")
   (emoji "🤢" "nauseated face" "smileys" "sick nausea gross")
   (emoji "🤮" "vomiting face" "smileys" "vomit sick")
   (emoji "🤧" "sneezing face" "smileys" "sneeze sick")
   (emoji "🥵" "hot face" "smileys" "hot sweating")
   (emoji "🥶" "cold face" "smileys" "cold freezing")
   (emoji "🥴" "woozy face" "smileys" "drunk woozy dizzy")
   (emoji "😵" "dizzy face" "smileys" "dizzy dead knocked out")
   (emoji "🤯" "exploding head" "smileys" "mind blown explode")
   (emoji "🤠" "cowboy hat face" "smileys" "cowboy hat")
   (emoji "🥳" "partying face" "smileys" "party celebrate")
   (emoji "😎" "smiling face with sunglasses" "smileys" "cool sunglasses")
   (emoji "🤓" "nerd face" "smileys" "nerd geek glasses")
   (emoji "🧐" "face with monocle" "smileys" "monocle inspect")
   (emoji "😕" "confused face" "smileys" "confused")
   (emoji "😟" "worried face" "smileys" "worried")
   (emoji "🙁" "slightly frowning face" "smileys" "sad frown")
   (emoji "😢" "crying face" "smileys" "cry sad tear")
   (emoji "😭" "loudly crying face" "smileys" "sob cry sad")
   (emoji "😤" "face with steam from nose" "smileys" "frustrated triumph")
   (emoji "😠" "angry face" "smileys" "angry mad")
   (emoji "😡" "pouting face" "smileys" "angry rage")
   (emoji "🤬" "face with symbols on mouth" "smileys" "swear curse angry")
   (emoji "😈" "smiling face with horns" "smileys" "devil mischievous")
   (emoji "👿" "angry face with horns" "smileys" "devil angry")
   (emoji "💀" "skull" "smileys" "skull dead death")
   (emoji "💩" "pile of poo" "smileys" "poo poop")
   (emoji "🤡" "clown face" "smileys" "clown circus")
   (emoji "👻" "ghost" "smileys" "ghost boo")
   (emoji "👽" "alien" "smileys" "alien ufo")
   (emoji "🤖" "robot" "smileys" "robot bot")
   (emoji "😺" "grinning cat" "smileys" "cat grin")
   (emoji "😸" "grinning cat with smiling eyes" "smileys" "cat grin")
   (emoji "😹" "cat with tears of joy" "smileys" "cat laugh tears")
   (emoji "😻" "smiling cat with heart-eyes" "smileys" "cat love heart")
   (emoji "😼" "cat with wry smile" "smileys" "cat smirk")
   (emoji "😽" "kissing cat" "smileys" "cat kiss")
   (emoji "🙀" "weary cat" "smileys" "cat shocked")
   (emoji "😿" "crying cat" "smileys" "cat cry sad")
   (emoji "😾" "pouting cat" "smileys" "cat pout")
   (emoji "🙈" "see-no-evil monkey" "smileys" "monkey see no evil")
   (emoji "🙉" "hear-no-evil monkey" "smileys" "monkey hear no evil")
   (emoji "🙊" "speak-no-evil monkey" "smileys" "monkey speak no evil")
   (emoji "💋" "kiss mark" "smileys" "kiss lips")
   (emoji "💌" "love letter" "smileys" "love letter mail")
   (emoji "💘" "heart with arrow" "smileys" "love heart arrow")
   (emoji "💝" "heart with ribbon" "smileys" "heart gift ribbon")
   (emoji "💖" "sparkling heart" "smileys" "heart sparkle love")
   (emoji "💗" "growing heart" "smileys" "heart love")
   (emoji "💓" "beating heart" "smileys" "heart beat love")
   (emoji "💞" "revolving hearts" "smileys" "heart love")
   (emoji "💕" "two hearts" "smileys" "heart love")
   (emoji "💔" "broken heart" "smileys" "heart broken sad")
   (emoji "❤️" "red heart" "smileys" "heart love red")
   (emoji "🧡" "orange heart" "smileys" "heart love orange")
   (emoji "💛" "yellow heart" "smileys" "heart love yellow")
   (emoji "💚" "green heart" "smileys" "heart love green")
   (emoji "💙" "blue heart" "smileys" "heart love blue")
   (emoji "💜" "purple heart" "smileys" "heart love purple")
   (emoji "🖤" "black heart" "smileys" "heart love black")
   (emoji "🤍" "white heart" "smileys" "heart love white")
   (emoji "🤎" "brown heart" "smileys" "heart love brown")
   (emoji "💯" "hundred points" "symbols" "100 hundred perfect score")
   (emoji "💢" "anger symbol" "symbols" "anger")
   (emoji "💥" "collision" "symbols" "boom explosion collision")
   (emoji "💫" "dizzy" "symbols" "dizzy star")
   (emoji "💦" "sweat droplets" "symbols" "sweat water")
   (emoji "💨" "dashing away" "symbols" "dash wind fast")
   (emoji "💬" "speech balloon" "symbols" "speech bubble comment")
   ;; Gestures and people.
   (emoji "👋" "waving hand" "gestures & people" "wave hello bye")
   (emoji "🤚" "raised back of hand" "gestures & people" "hand stop")
   (emoji "✋" "raised hand" "gestures & people" "hand high five stop")
   (emoji "🖖" "vulcan salute" "gestures & people" "spock salute")
   (emoji "👌" "ok hand" "gestures & people" "ok perfect")
   (emoji "🤌" "pinched fingers" "gestures & people" "pinch italian")
   (emoji "✌️" "victory hand" "gestures & people" "peace victory")
   (emoji "🤞" "crossed fingers" "gestures & people" "luck fingers")
   (emoji "🤟" "love-you gesture" "gestures & people" "love sign")
   (emoji "🤘" "sign of the horns" "gestures & people" "rock horns")
   (emoji "🤙" "call me hand" "gestures & people" "call phone shaka")
   (emoji "👈" "backhand index pointing left" "gestures & people" "point left")
   (emoji "👉" "backhand index pointing right" "gestures & people" "point right")
   (emoji "👆" "backhand index pointing up" "gestures & people" "point up")
   (emoji "👇" "backhand index pointing down" "gestures & people" "point down")
   (emoji "☝️" "index pointing up" "gestures & people" "point up one")
   (emoji "👍" "thumbs up" "gestures & people" "like approve yes")
   (emoji "👎" "thumbs down" "gestures & people" "dislike no")
   (emoji "✊" "raised fist" "gestures & people" "fist power")
   (emoji "👊" "oncoming fist" "gestures & people" "fist punch")
   (emoji "🤛" "left-facing fist" "gestures & people" "fist bump left")
   (emoji "🤜" "right-facing fist" "gestures & people" "fist bump right")
   (emoji "👏" "clapping hands" "gestures & people" "clap applause")
   (emoji "🙌" "raising hands" "gestures & people" "hooray praise")
   (emoji "👐" "open hands" "gestures & people" "open hands")
   (emoji "🤲" "palms up together" "gestures & people" "palms pray")
   (emoji "🤝" "handshake" "gestures & people" "handshake agreement")
   (emoji "🙏" "folded hands" "gestures & people" "pray thanks please")
   (emoji "💪" "flexed biceps" "gestures & people" "strong muscle flex")
   (emoji "✍️" "writing hand" "gestures & people" "write hand pen")
   (emoji "💅" "nail polish" "gestures & people" "nails manicure")
   (emoji "🤳" "selfie" "gestures & people" "selfie camera phone")
   (emoji "💃" "woman dancing" "gestures & people" "dance woman")
   (emoji "🕺" "man dancing" "gestures & people" "dance man")
   ;; Animals and nature.
   (emoji "🐶" "dog face" "animals & nature" "dog puppy")
   (emoji "🐱" "cat face" "animals & nature" "cat kitty")
   (emoji "🐭" "mouse face" "animals & nature" "mouse")
   (emoji "🐹" "hamster" "animals & nature" "hamster")
   (emoji "🐰" "rabbit face" "animals & nature" "rabbit bunny")
   (emoji "🦊" "fox" "animals & nature" "fox")
   (emoji "🐻" "bear" "animals & nature" "bear")
   (emoji "🐼" "panda" "animals & nature" "panda")
   (emoji "🐨" "koala" "animals & nature" "koala")
   (emoji "🐯" "tiger face" "animals & nature" "tiger")
   (emoji "🦁" "lion" "animals & nature" "lion")
   (emoji "🐮" "cow face" "animals & nature" "cow")
   (emoji "🐷" "pig face" "animals & nature" "pig")
   (emoji "🐸" "frog" "animals & nature" "frog")
   (emoji "🐵" "monkey face" "animals & nature" "monkey")
   (emoji "🐔" "chicken" "animals & nature" "chicken hen")
   (emoji "🐧" "penguin" "animals & nature" "penguin")
   (emoji "🐦" "bird" "animals & nature" "bird")
   (emoji "🐤" "baby chick" "animals & nature" "chick bird")
   (emoji "🦆" "duck" "animals & nature" "duck")
   (emoji "🦉" "owl" "animals & nature" "owl")
   (emoji "🦄" "unicorn" "animals & nature" "unicorn")
   (emoji "🐝" "honeybee" "animals & nature" "bee honey")
   (emoji "🐛" "bug" "animals & nature" "bug insect")
   (emoji "🦋" "butterfly" "animals & nature" "butterfly")
   (emoji "🐌" "snail" "animals & nature" "snail")
   (emoji "🐞" "lady beetle" "animals & nature" "ladybug beetle")
   (emoji "🐢" "turtle" "animals & nature" "turtle tortoise")
   (emoji "🐍" "snake" "animals & nature" "snake")
   (emoji "🐙" "octopus" "animals & nature" "octopus")
   (emoji "🐳" "spouting whale" "animals & nature" "whale")
   (emoji "🐬" "dolphin" "animals & nature" "dolphin")
   (emoji "🐟" "fish" "animals & nature" "fish")
   (emoji "🌵" "cactus" "animals & nature" "cactus plant")
   (emoji "🌲" "evergreen tree" "animals & nature" "tree pine")
   (emoji "🌳" "deciduous tree" "animals & nature" "tree")
   (emoji "🌴" "palm tree" "animals & nature" "palm tree")
   (emoji "🌱" "seedling" "animals & nature" "seedling sprout")
   (emoji "🌿" "herb" "animals & nature" "herb plant leaf")
   (emoji "🍀" "four leaf clover" "animals & nature" "clover luck")
   (emoji "🍁" "maple leaf" "animals & nature" "maple leaf autumn")
   (emoji "🌸" "cherry blossom" "animals & nature" "blossom flower")
   (emoji "🌹" "rose" "animals & nature" "rose flower")
   (emoji "🌺" "hibiscus" "animals & nature" "hibiscus flower")
   (emoji "🌻" "sunflower" "animals & nature" "sunflower flower")
   (emoji "🌼" "blossom" "animals & nature" "blossom flower")
   (emoji "🌷" "tulip" "animals & nature" "tulip flower")
   (emoji "🔥" "fire" "animals & nature" "fire flame hot")
   (emoji "✨" "sparkles" "animals & nature" "sparkle shiny")
   (emoji "🌟" "glowing star" "animals & nature" "star glow")
   (emoji "⭐" "star" "animals & nature" "star")
   (emoji "🌈" "rainbow" "animals & nature" "rainbow colors")
   (emoji "☀️" "sun" "animals & nature" "sun sunny")
   (emoji "🌙" "crescent moon" "animals & nature" "moon night")
   ;; Food and drink.
   (emoji "🍏" "green apple" "food & drink" "apple fruit green")
   (emoji "🍎" "red apple" "food & drink" "apple fruit red")
   (emoji "🍐" "pear" "food & drink" "pear fruit")
   (emoji "🍊" "tangerine" "food & drink" "orange tangerine")
   (emoji "🍋" "lemon" "food & drink" "lemon")
   (emoji "🍌" "banana" "food & drink" "banana")
   (emoji "🍉" "watermelon" "food & drink" "watermelon")
   (emoji "🍇" "grapes" "food & drink" "grapes")
   (emoji "🍓" "strawberry" "food & drink" "strawberry")
   (emoji "🫐" "blueberries" "food & drink" "blueberry")
   (emoji "🍒" "cherries" "food & drink" "cherry")
   (emoji "🍑" "peach" "food & drink" "peach")
   (emoji "🥭" "mango" "food & drink" "mango")
   (emoji "🍍" "pineapple" "food & drink" "pineapple")
   (emoji "🥥" "coconut" "food & drink" "coconut")
   (emoji "🥑" "avocado" "food & drink" "avocado")
   (emoji "🍅" "tomato" "food & drink" "tomato")
   (emoji "🌽" "ear of corn" "food & drink" "corn maize")
   (emoji "🥕" "carrot" "food & drink" "carrot")
   (emoji "🥔" "potato" "food & drink" "potato")
   (emoji "🍞" "bread" "food & drink" "bread loaf")
   (emoji "🥐" "croissant" "food & drink" "croissant")
   (emoji "🧀" "cheese wedge" "food & drink" "cheese")
   (emoji "🥚" "egg" "food & drink" "egg")
   (emoji "🍳" "cooking" "food & drink" "egg frying")
   (emoji "🥓" "bacon" "food & drink" "bacon")
   (emoji "🍔" "hamburger" "food & drink" "burger hamburger")
   (emoji "🍟" "french fries" "food & drink" "fries chips")
   (emoji "🍕" "pizza" "food & drink" "pizza")
   (emoji "🌭" "hot dog" "food & drink" "hotdog")
   (emoji "🌮" "taco" "food & drink" "taco")
   (emoji "🍣" "sushi" "food & drink" "sushi")
   (emoji "🍜" "steaming bowl" "food & drink" "ramen noodles")
   (emoji "🍝" "spaghetti" "food & drink" "pasta spaghetti")
   (emoji "🍦" "soft ice cream" "food & drink" "icecream")
   (emoji "🍩" "doughnut" "food & drink" "donut")
   (emoji "🍪" "cookie" "food & drink" "cookie")
   (emoji "🎂" "birthday cake" "food & drink" "cake birthday")
   (emoji "🍫" "chocolate bar" "food & drink" "chocolate")
   (emoji "🍺" "beer mug" "food & drink" "beer")
   (emoji "🍷" "wine glass" "food & drink" "wine")
   (emoji "☕" "hot beverage" "food & drink" "coffee tea hot")
   (emoji "🍵" "teacup without handle" "food & drink" "tea cup")
   (emoji "🥤" "cup with straw" "food & drink" "drink soda")
   ;; Travel and places.
   (emoji "🚗" "automobile" "travel & places" "car")
   (emoji "🚕" "taxi" "travel & places" "taxi")
   (emoji "🚌" "bus" "travel & places" "bus")
   (emoji "🚲" "bicycle" "travel & places" "bike bicycle")
   (emoji "✈️" "airplane" "travel & places" "airplane plane")
   (emoji "🚀" "rocket" "travel & places" "rocket launch space")
   (emoji "🚁" "helicopter" "travel & places" "helicopter")
   (emoji "⛵" "sailboat" "travel & places" "sailboat boat")
   (emoji "🚢" "ship" "travel & places" "ship boat")
   (emoji "🚂" "locomotive" "travel & places" "train locomotive")
   (emoji "🏠" "house" "travel & places" "house home")
   (emoji "🏡" "house with garden" "travel & places" "home garden")
   (emoji "🏢" "office building" "travel & places" "office building work")
   (emoji "🏫" "school" "travel & places" "school")
   (emoji "🏥" "hospital" "travel & places" "hospital")
   (emoji "⛪" "church" "travel & places" "church")
   (emoji "🕌" "mosque" "travel & places" "mosque")
   (emoji "🗼" "tokyo tower" "travel & places" "tower tokyo")
   (emoji "🗽" "statue of liberty" "travel & places" "statue liberty")
   (emoji "🌍" "globe showing europe-africa" "travel & places" "earth globe europe africa")
   (emoji "🌎" "globe showing americas" "travel & places" "earth globe americas")
   (emoji "🌏" "globe showing asia-australia" "travel & places" "earth globe asia")
   (emoji "🗺️" "world map" "travel & places" "map world")
   (emoji "🧭" "compass" "travel & places" "compass")
   (emoji "🏔️" "snow-capped mountain" "travel & places" "mountain snow")
   (emoji "🌋" "volcano" "travel & places" "volcano")
   (emoji "🏖️" "beach with umbrella" "travel & places" "beach")
   (emoji "🏝️" "desert island" "travel & places" "island")
   (emoji "🌅" "sunrise" "travel & places" "sunrise")
   (emoji "🌇" "cityscape at dusk" "travel & places" "city sunset")
   (emoji "🌃" "night with stars" "travel & places" "night city")
   ;; Activities.
   (emoji "⚽" "soccer ball" "activities" "soccer football")
   (emoji "🏀" "basketball" "activities" "basketball")
   (emoji "🏈" "american football" "activities" "football")
   (emoji "⚾" "baseball" "activities" "baseball")
   (emoji "🎾" "tennis" "activities" "tennis")
   (emoji "🏐" "volleyball" "activities" "volleyball")
   (emoji "🏓" "ping pong" "activities" "pingpong table tennis")
   (emoji "🏸" "badminton" "activities" "badminton")
   (emoji "🥊" "boxing glove" "activities" "boxing glove")
   (emoji "⛳" "flag in hole" "activities" "golf")
   (emoji "🎣" "fishing pole" "activities" "fishing")
   (emoji "🎿" "skis" "activities" "ski snow")
   (emoji "🎯" "direct hit" "activities" "target dart bullseye")
   (emoji "🎮" "video game" "activities" "game controller")
   (emoji "🎲" "game die" "activities" "dice game")
   (emoji "🧩" "puzzle piece" "activities" "puzzle")
   (emoji "🎨" "artist palette" "activities" "art paint palette")
   (emoji "🎬" "clapper board" "activities" "movie clapper")
   (emoji "🎤" "microphone" "activities" "microphone sing")
   (emoji "🎧" "headphone" "activities" "headphones music")
   (emoji "🎸" "guitar" "activities" "guitar music")
   (emoji "🎹" "musical keyboard" "activities" "piano keyboard")
   (emoji "🎺" "trumpet" "activities" "trumpet music")
   (emoji "🎻" "violin" "activities" "violin music")
   (emoji "🥁" "drum" "activities" "drum music")
   ;; Objects.
   (emoji "📱" "mobile phone" "objects" "phone mobile")
   (emoji "💻" "laptop" "objects" "laptop computer")
   (emoji "⌨️" "keyboard" "objects" "keyboard")
   (emoji "🖥️" "desktop computer" "objects" "computer desktop")
   (emoji "🖨️" "printer" "objects" "printer")
   (emoji "🖱️" "computer mouse" "objects" "mouse")
   (emoji "💾" "floppy disk" "objects" "floppy save disk")
   (emoji "💿" "optical disk" "objects" "cd disc")
   (emoji "📀" "dvd" "objects" "dvd disc")
   (emoji "📷" "camera" "objects" "camera photo")
   (emoji "📸" "camera with flash" "objects" "camera flash photo")
   (emoji "🎥" "movie camera" "objects" "movie video camera")
   (emoji "📺" "television" "objects" "tv television")
   (emoji "📻" "radio" "objects" "radio")
   (emoji "⏰" "alarm clock" "objects" "clock alarm")
   (emoji "⌛" "hourglass done" "objects" "hourglass time")
   (emoji "⏳" "hourglass not done" "objects" "hourglass time waiting")
   (emoji "📡" "satellite antenna" "objects" "satellite antenna")
   (emoji "🔋" "battery" "objects" "battery")
   (emoji "🔌" "electric plug" "objects" "plug power")
   (emoji "💡" "light bulb" "objects" "bulb idea light")
   (emoji "🔦" "flashlight" "objects" "flashlight")
   (emoji "🕯️" "candle" "objects" "candle")
   (emoji "📚" "books" "objects" "books library")
   (emoji "📖" "open book" "objects" "book read")
   (emoji "📝" "memo" "objects" "memo note write")
   (emoji "📌" "pushpin" "objects" "pin pushpin")
   (emoji "📎" "paperclip" "objects" "paperclip attach")
   (emoji "✂️" "scissors" "objects" "scissors cut")
   (emoji "🔒" "locked" "objects" "lock locked")
   (emoji "🔓" "unlocked" "objects" "unlock unlocked")
   (emoji "🔑" "key" "objects" "key")
   (emoji "🗝️" "old key" "objects" "key old")
   (emoji "🔨" "hammer" "objects" "hammer")
   (emoji "🛠️" "hammer and wrench" "objects" "tools hammer wrench")
   (emoji "⚙️" "gear" "objects" "gear settings")
   (emoji "🔗" "link" "objects" "link chain")
   (emoji "🧪" "test tube" "objects" "test tube science")
   (emoji "🔬" "microscope" "objects" "microscope science")
   (emoji "🔭" "telescope" "objects" "telescope science")
   (emoji "🔍" "magnifying glass tilted left" "objects" "search magnify zoom")
   (emoji "🔎" "magnifying glass tilted right" "objects" "search magnify zoom")
   (emoji "📅" "calendar" "objects" "calendar date")
   (emoji "📆" "tear-off calendar" "objects" "calendar date")
   (emoji "📈" "chart increasing" "objects" "chart graph up")
   (emoji "📉" "chart decreasing" "objects" "chart graph down")
   (emoji "📊" "bar chart" "objects" "chart bar graph")
   (emoji "📋" "clipboard" "objects" "clipboard")
   (emoji "📁" "file folder" "objects" "folder file")
   (emoji "📂" "open file folder" "objects" "folder open")
   (emoji "📄" "page facing up" "objects" "page document")
   (emoji "📃" "page with curl" "objects" "page document")
   (emoji "📰" "newspaper" "objects" "news newspaper")
   (emoji "✉️" "envelope" "objects" "mail envelope email")
   (emoji "📧" "e-mail" "objects" "email mail")
   (emoji "📦" "package" "objects" "package box")
   (emoji "🏷️" "label" "objects" "label tag")
   (emoji "🔔" "bell" "objects" "bell notify")
   (emoji "🔕" "bell with slash" "objects" "bell mute silent")
   (emoji "🎉" "party popper" "objects" "party celebrate")
   (emoji "🎊" "confetti ball" "objects" "confetti party")
   (emoji "🎁" "wrapped gift" "objects" "gift present")
   (emoji "🏆" "trophy" "objects" "trophy win")
   (emoji "🥇" "1st place medal" "objects" "medal gold first")
   (emoji "🥈" "2nd place medal" "objects" "medal silver second")
   (emoji "🥉" "3rd place medal" "objects" "medal bronze third")
   ;; Symbols.
   (emoji "⚡" "high voltage" "symbols" "lightning zap power")
   (emoji "✅" "check mark button" "symbols" "check done ok")
   (emoji "☑️" "check box with check" "symbols" "check box done")
   (emoji "❌" "cross mark" "symbols" "cross x no wrong")
   (emoji "❎" "cross mark button" "symbols" "cross x no")
   (emoji "➕" "plus" "symbols" "plus add")
   (emoji "➖" "minus" "symbols" "minus subtract")
   (emoji "➗" "divide" "symbols" "divide")
   (emoji "✖️" "multiply" "symbols" "multiply times")
   (emoji "❗" "exclamation mark" "symbols" "exclamation bang")
   (emoji "❓" "question mark" "symbols" "question")
   (emoji "‼️" "double exclamation mark" "symbols" "exclamation")
   (emoji "⁉️" "exclamation question mark" "symbols" "interrobang")
   (emoji "💤" "zzz" "symbols" "zzz sleep")
   (emoji "♻️" "recycling symbol" "symbols" "recycle")
   (emoji "⚠️" "warning" "symbols" "warning caution")
   (emoji "🚫" "prohibited" "symbols" "prohibited forbidden no")
   (emoji "⭕" "hollow red circle" "symbols" "circle red")
   (emoji "🔴" "red circle" "symbols" "red circle")
   (emoji "🟠" "orange circle" "symbols" "orange circle")
   (emoji "🟡" "yellow circle" "symbols" "yellow circle")
   (emoji "🟢" "green circle" "symbols" "green circle")
   (emoji "🔵" "blue circle" "symbols" "blue circle")
   (emoji "🟣" "purple circle" "symbols" "purple circle")
   (emoji "⚫" "black circle" "symbols" "black circle")
   (emoji "⚪" "white circle" "symbols" "white circle")
   (emoji "🟥" "red square" "symbols" "red square")
   (emoji "🟧" "orange square" "symbols" "orange square")
   (emoji "🟨" "yellow square" "symbols" "yellow square")
   (emoji "🟩" "green square" "symbols" "green square")
   (emoji "🟦" "blue square" "symbols" "blue square")
   (emoji "🟪" "purple square" "symbols" "purple square")
   (emoji "⬛" "black large square" "symbols" "black square")
   (emoji "⬜" "white large square" "symbols" "white square")
   (emoji "🔺" "red triangle pointed up" "symbols" "triangle red")
   (emoji "🔻" "red triangle pointed down" "symbols" "triangle red")
   (emoji "🔶" "large orange diamond" "symbols" "diamond orange")
   (emoji "🔷" "large blue diamond" "symbols" "diamond blue")
   (emoji "🔸" "small orange diamond" "symbols" "diamond orange")
   (emoji "🔹" "small blue diamond" "symbols" "diamond blue")
   ;; Flags and celebration.
   (emoji "🏳️" "white flag" "flags & celebration" "flag white")
   (emoji "🏁" "chequered flag" "flags & celebration" "flag checkered race")
   (emoji "🚩" "triangular flag" "flags & celebration" "flag triangular")
   (emoji "🏴" "black flag" "flags & celebration" "flag black")
   (emoji "🏳️‍🌈" "rainbow flag" "flags & celebration" "pride rainbow flag")
   (emoji "🏴‍☠️" "pirate flag" "flags & celebration" "pirate flag")))

(define (character-entries)
  "Return the curated character entries, in table order.

Each entry is a value of @code{character-entry?}; the list is fresh so a caller
may sort or filter it without changing the table."
  (list-copy %character-table))

(define (emoji-entries)
  "Return the curated emoji entries, in table order."
  (list-copy %emoji-table))

;; ====== Searching and code points ======

;; The single-code-point entry for CODE-POINT, from either table, or #f.
(define (table-entry-for-code-point code-point)
  (find (lambda (entry)
          (equal? (character-entry-code-points entry) (list code-point)))
        (append %character-table %emoji-table)))

(define (character-entry-for-code-point code-point)
  "Return the entry that inserts @var{code-point}, or a generated one.

A curated character or a single-code-point emoji in the tables answers its own
record; any other printable Unicode scalar value answers an entry named by its
label, so @code{C-x 8 RET} can insert a character no table lists."
  (or (table-entry-for-code-point code-point)
    (code-point-entry code-point)))

(define (character-entries-for-query query)
  "Return the character entries matching @var{query}, code point included.

A query that parses as a code point adds that character's entry at the front,
even when no curated row matches it; the rest of the list is the curated
characters that match the query's orderless terms."
  (let* ((text (string-trim-both (or query "")))
         (terms (orderless-parse text))
         (code-point (parse-code-point text))
         (exact (and code-point (character-entry-for-code-point code-point)))
         (exact-id (and exact (character-entry-id exact)))
         (matches (filter-map
                   (lambda (entry)
                     (and (not (and exact-id
                                 (string=? exact-id (character-entry-id entry))))
                       (entry-matches? terms entry)
                       entry))
                   %character-table)))
    (if exact (cons exact matches) matches)))

(define (emoji-entries-for-query query)
  "Return the emoji entries matching @var{query}, in table order.

The query is matched orderlessly against each row's title, detail and code-point
annotation, so @code{grin}, @code{heart love} and @code{U+1F600} all find the
rows a person means."
  (let* ((text (string-trim-both (or query "")))
         (terms (orderless-parse text)))
    (filter (lambda (entry) (entry-matches? terms entry)) %emoji-table)))

;; ====== Inserting text in a page ======

(define (insert-text-script text)
  "Return the JavaScript expression that inserts @var{text} at the page's caret.

The expression looks at @code{document.activeElement}.  A text-like input or a
textarea gets the text through @code{setRangeText} at its selection, with
@code{input} and @code{change} events dispatched afterwards; a
@code{contenteditable} element gets a text node inserted into the current
Selection range (or at the end when the selection is elsewhere), with an
@code{InputEvent}.  The expression answers @code{\"inserted\"} or
@code{\"no-editable\"}; a page that throws inside the edit answers the latter
rather than failing the round trip.  The text is a JSON string literal, so a
quote or a newline cannot end the script early."
  (unless (string? text)
    (refuse 'insert-text-script "the text to insert is a string, not ~s" text))
  (string-append
   "(function(){"
   "const text=" (scm->json-string text) ";"
   "const active=document.activeElement;"
   "if(!active){return 'no-editable';}"
   "try{"
   "const tag=active.tagName;"
   "let field=false;"
   "if(tag==='TEXTAREA'){field=!active.disabled&&!active.readOnly;}"
   "else if(tag==='INPUT'){"
   "const type=(active.type||'text').toLowerCase();"
   "field=!active.disabled&&!active.readOnly&&"
   "['text','search','url','tel','email','password'].indexOf(type)!==-1;}"
   "if(field){"
   "const start=(typeof active.selectionStart==='number')?"
   "active.selectionStart:active.value.length;"
   "const end=(typeof active.selectionEnd==='number')?active.selectionEnd:start;"
   "active.setRangeText(text,start,end,'end');"
   "active.dispatchEvent(new Event('input',{bubbles:true}));"
   "active.dispatchEvent(new Event('change',{bubbles:true}));"
   "return 'inserted';}"
   "if(active.isContentEditable){"
   "let range=null;"
   "const selection=window.getSelection();"
   "if(selection&&selection.rangeCount){"
   "const current=selection.getRangeAt(0);"
   "if(active.contains(current.commonAncestorContainer)){range=current;}}"
   "if(!range){range=document.createRange();"
   "range.selectNodeContents(active);range.collapse(false);}"
   "range.deleteContents();"
   "const node=document.createTextNode(text);"
   "range.insertNode(node);"
   "range.setStartAfter(node);range.collapse(true);"
   "if(selection){selection.removeAllRanges();selection.addRange(range);}"
   "let event;"
   "try{event=new InputEvent('input',{bubbles:true,"
   "inputType:'insertText',data:text});}"
   "catch(error){event=new Event('input',{bubbles:true});}"
   "active.dispatchEvent(event);"
   "return 'inserted';}"
   "return 'no-editable';"
   "}catch(error){return 'no-editable';}"
   "})()"))
