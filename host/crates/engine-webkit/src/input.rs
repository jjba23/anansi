// anansi-engine-webkit -- WebKitGTK 6.0 behind the engine contract.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The pointer, selection, scroll and cursor scripts this adapter runs in a page.
//!
//! WebKitGTK has no in-process call that synthesises a trusted mouse event for an
//! off-screen or pane-hosted view whose input arrives through the engine contract, so
//! the adapter dispatches DOM events at the element under the point (ADR-064,
//! ADR-092).  That makes the rules ordinary DOM rules and easy to get subtly wrong:
//! a click must press and release at their own points, a drag must carry the held
//! button, a double click must select a word, a wheel must turn the scroller under
//! the pointer, and client coordinates are CSS pixels -- which shrink when the page
//! is zoomed.  The scripts are built here, outside the feature-gated adapter, so
//! their shape can be unit-tested with no display and no WebKitGTK.
//!
//! The page-side state lives on `window.__anansiInput` and is recreated if the page
//! navigates; nothing in it is trusted for policy -- it only remembers the hovered
//! element, the press in progress and the selection anchor between events.

use anansi_view::{Cursor, Modifiers, Point, PointerButton};

/// How many CSS pixels one wheel notch scrolls.
pub(crate) const NOTCH_POINTS: f64 = 100.0;

/// The helper functions every pointer and scroll script starts with.
const PRELUDE: &str = r#"(function(){var S=window.__anansiInput;if(!S){S=window.__anansiInput={hover:null,down:null,anchor:null};}var x=@@X@@,y=@@Y@@;var buttons=@@BUTTONS@@,button=@@BUTTON@@,detail=@@DETAIL@@;var shift=@@SHIFT@@,ctrl=@@CTRL@@,alt=@@ALT@@,meta=@@META@@;function at(px,py){return document.elementFromPoint(px,py)||document.documentElement;}function ev(extra,bubbles){var o={clientX:x,clientY:y,screenX:x,screenY:y,view:window,bubbles:bubbles,cancelable:true,shiftKey:shift,ctrlKey:ctrl,altKey:alt,metaKey:meta,detail:detail,button:button,buttons:buttons,pointerId:1,pointerType:'mouse',isPrimary:true};for(var k in extra){o[k]=extra[k];}return o;}function fire(el,type,Ctor,extra,bubbles){if(!el){return true;}try{return el.dispatchEvent(new Ctor(type,ev(extra||{},bubbles===undefined?true:bubbles)));}catch(e){return true;}}function cursorAt(el){try{return (el&&getComputedStyle(el).cursor)||'default';}catch(e){return 'default';}}function caret(px,py){try{if(document.caretPositionFromPoint){var p=document.caretPositionFromPoint(px,py);if(p&&p.offsetNode){return [p.offsetNode,p.offset];}}if(document.caretRangeFromPoint){var r=document.caretRangeFromPoint(px,py);if(r){return [r.startContainer,r.startOffset];}}}catch(e){}return [document.body,0];}function setSel(node,offset){try{var n=(node.nodeValue!==undefined?node.nodeValue:(node.textContent||'')).length;var o=Math.max(0,Math.min(offset,n));var s=window.getSelection();if(!s){return;}var r=document.createRange();r.setStart(node,o);r.collapse(true);s.removeAllRanges();s.addRange(r);S.anchor=[node,o];}catch(e){}}function extendSel(node,offset){try{var s=window.getSelection();if(!s||!S.anchor){return;}var r=document.createRange();try{r.setStart(S.anchor[0],S.anchor[1]);r.setEnd(node,offset);}catch(e){try{r.setStart(node,offset);r.setEnd(S.anchor[0],S.anchor[1]);}catch(e2){return;}}s.removeAllRanges();s.addRange(r);}catch(e){}}function selectRange(node,start,end){try{var a=Math.max(0,start),b=Math.max(a,end);var s=window.getSelection();if(!s){return;}var r=document.createRange();r.setStart(node,a);r.setEnd(node,b);s.removeAllRanges();s.addRange(r);S.anchor=[node,a];}catch(e){}}function selectWord(node,offset){try{var text=node.nodeValue||'';if(!text){return;}var start=offset,end=offset;while(start>0&&/\S/.test(text.charAt(start-1))){start--;}while(end<text.length&&/\S/.test(text.charAt(end))){end++;}if(start===end&&end<text.length){end++;}selectRange(node,start,end);}catch(e){}}function selectLine(node,offset){try{var text=node.nodeValue||'';var start=text.lastIndexOf('\n',Math.max(0,offset-1))+1;var end=text.indexOf('\n',offset);if(end<0){end=text.length;}selectRange(node,start,end);}catch(e){}}function editCaret(el){try{if(el&&(el.tagName==='INPUT'||el.tagName==='TEXTAREA')){var r=el.getBoundingClientRect();var ratio=r.width>0?Math.max(0,Math.min(1,(x-r.left)/r.width)):1;var n=(el.value||'').length;var i=Math.round(ratio*n);el.setSelectionRange(i,i);}}catch(e){}}function common(a,b){if(!a){return b;}if(!b){return a;}if(a.contains&&a.contains(b)){return a;}if(b.contains&&b.contains(a)){return b;}var p=a;while(p&&p!==document.documentElement){if(p.contains&&p.contains(b)){return p;}p=p.parentElement;}return document.documentElement;}"#;

/// The operation a pointer script performs.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum PointerOp {
    /// The pointer entered the view.
    Enter,
    /// The pointer moved inside the view.
    Move,
    /// The pointer left the view.
    Leave,
    /// A button went down.
    Press,
    /// A button came up.
    Release,
}

/// The buttons bitmask a DOM event carries for a held button.
///
/// The bits are the DOM `MouseEvent.buttons` values: primary 1, secondary 2,
/// middle 4, back 8, forward 16.
#[must_use]
pub(crate) const fn button_mask(button: Option<PointerButton>) -> u8 {
    match button {
        Some(PointerButton::Primary) => 1,
        Some(PointerButton::Secondary) => 2,
        Some(PointerButton::Middle) => 4,
        Some(PointerButton::Back) => 8,
        Some(PointerButton::Forward) => 16,
        None => 0,
    }
}

/// The DOM `MouseEvent.button` number for our button.
#[must_use]
pub(crate) const fn button_number(button: Option<PointerButton>) -> i32 {
    match button {
        Some(PointerButton::Primary) => 0,
        Some(PointerButton::Middle) => 1,
        Some(PointerButton::Secondary) => 2,
        Some(PointerButton::Back) => 3,
        Some(PointerButton::Forward) => 4,
        None => 0,
    }
}

/// The CSS pixel a logical view point is at, given the page's user zoom.
///
/// WebKit's `clientX`/`clientY` are CSS pixels inside the layout viewport; a page
/// zoomed by `zoom` has a viewport `zoom` times smaller in CSS pixels, so a
/// logical point has to be divided by the user's zoom (the device scale is already
/// accounted for by the widget's own size).  A zoom that is not a positive finite
/// number is one, never a division by zero.
#[must_use]
pub(crate) fn css_point(point: Point, zoom: f64) -> (f64, f64) {
    let zoom = if zoom.is_finite() && zoom > 0.0 {
        zoom
    } else {
        1.0
    };
    #[allow(clippy::cast_precision_loss)]
    (
        (point.x as f64 / zoom).max(0.0),
        (point.y as f64 / zoom).max(0.0),
    )
}

/// The number the script spells for a CSS coordinate: finite and compact.
fn number(value: f64) -> String {
    if value.is_finite() {
        format!("{value}")
    } else {
        "0".to_owned()
    }
}

/// Fill the `@@NAME@@` placeholders of a script.
fn render(template: &str, values: &[(&str, String)]) -> String {
    let mut out = template.to_owned();
    for (key, value) in values {
        out = out.replace(key, value);
    }
    out
}

/// The script one pointer event runs, answering the cursor under the point.
///
/// `x` and `y` are already CSS pixels (see [`css_point`]).  `buttons` is the
/// DOM bitmask of the buttons held after this event, `button` its `MouseEvent`
/// number, `click_count` the consecutive click count and `modifiers` the held
/// keys.
#[must_use]
pub(crate) fn pointer_script(
    op: PointerOp,
    x: f64,
    y: f64,
    button: Option<PointerButton>,
    buttons: u8,
    click_count: u8,
    modifiers: Modifiers,
) -> String {
    let detail = click_count.max(1);
    let prelude = render(
        PRELUDE,
        &[
            ("@@X@@", number(x)),
            ("@@Y@@", number(y)),
            ("@@BUTTONS@@", buttons.to_string()),
            ("@@BUTTON@@", button_number(button).to_string()),
            ("@@DETAIL@@", detail.to_string()),
            ("@@SHIFT@@", modifiers.shift.to_string()),
            ("@@CTRL@@", modifiers.control.to_string()),
            ("@@ALT@@", modifiers.alt.to_string()),
            ("@@META@@", modifiers.logo.to_string()),
        ],
    );
    let body = match op {
        PointerOp::Enter | PointerOp::Move => {
            r#"var el=at(x,y);if(S.hover!==el){if(S.hover){fire(S.hover,'pointerout',PointerEvent,{relatedTarget:el});fire(S.hover,'mouseout',MouseEvent,{relatedTarget:el});fire(S.hover,'pointerleave',PointerEvent,{relatedTarget:el},false);fire(S.hover,'mouseleave',MouseEvent,{relatedTarget:el},false);}fire(el,'pointerover',PointerEvent,{relatedTarget:S.hover});fire(el,'mouseover',MouseEvent,{relatedTarget:S.hover});fire(el,'pointerenter',PointerEvent,{relatedTarget:S.hover},false);fire(el,'mouseenter',MouseEvent,{relatedTarget:S.hover},false);S.hover=el;}fire(el,'pointermove',PointerEvent);fire(el,'mousemove',MouseEvent);if(S.down&&S.down.button===0&&S.anchor){var c=caret(x,y);extendSel(c[0],c[1]);}"#
        }
        PointerOp::Leave => {
            r#"if(S.hover){fire(S.hover,'pointerout',PointerEvent,{});fire(S.hover,'mouseout',MouseEvent,{});fire(S.hover,'pointerleave',PointerEvent,{},false);fire(S.hover,'mouseleave',MouseEvent,{},false);}S.hover=null;S.down=null;S.anchor=null;"#
        }
        PointerOp::Press => {
            r#"var el=at(x,y);var focusable=el.closest?el.closest('input,textarea,select,button,a[href],[contenteditable=""],[contenteditable="true"],[tabindex]'):el;if(focusable&&focusable.focus){try{focusable.focus({preventScroll:true});}catch(e){try{focusable.focus();}catch(e2){}}}var editable=el.closest?el.closest('input,textarea'):null;if(editable){editCaret(editable);}if(button===0){if(!shift){S.anchor=null;var c0=caret(x,y);S.anchor=c0;if(!editable){var s=window.getSelection();if(s){s.removeAllRanges();}}}if(shift&&S.anchor){var c1=caret(x,y);extendSel(c1[0],c1[1]);}if(detail===2){var c2=caret(x,y);selectWord(c2[0],c2[1]);}if(detail>=3){var c3=caret(x,y);selectLine(c3[0],c3[1]);}}S.down={target:el,button:button};fire(el,'pointerdown',PointerEvent,{});fire(el,'mousedown',MouseEvent,{});"#
        }
        PointerOp::Release => {
            r#"var el=at(x,y);
fire(el,'pointerup',PointerEvent,{});
fire(el,'mouseup',MouseEvent,{});
if(S.down&&S.down.button===button){
  var d=S.down;S.down=null;
  var t=common(d.target,el);
  if(button===0&&t){
    var ok=fire(t,'click',MouseEvent,{detail:detail});
    if(detail>=2){fire(t,'dblclick',MouseEvent,{detail:detail});}
    if(ok&&t.closest){
      var a=t.closest('a[href],area[href]');
      var inp=t.closest('input[type=checkbox],input[type=radio]');
      var lbl=t.closest('label');
      var b=t.closest('button,input[type=submit],input[type=reset]');
      if(a&&a.href){
        try{
          if(a.target&&a.target!=='_self'){window.open(a.href,a.target);}else{location.href=a.href;}
        }catch(e){}
      }else if(inp){
        inp.checked=inp.type==='radio'?true:!inp.checked;
        inp.dispatchEvent(new Event('input',{bubbles:true}));
        inp.dispatchEvent(new Event('change',{bubbles:true}));
      }else if(lbl){
        var ctl=lbl.control||(lbl.htmlFor&&document.getElementById(lbl.htmlFor));
        if(ctl&&ctl!==t&&ctl.click){ctl.click();}
      }else if(b){
        var f=b.form||t.closest('form');
        if(f){
          if(b.type==='reset'){if(f.reset){f.reset();}}
          else if(f.requestSubmit){f.requestSubmit();}
        }
      }
    }
  }else if(button===1&&t){
    fire(t,'auxclick',MouseEvent,{detail:detail});
  }
}"#
        }
    };
    let tail = if op == PointerOp::Leave {
        "return 'default';"
    } else {
        "return cursorAt(S.hover||at(x,y));"
    };
    format!("{prelude}{body}{tail}}})();")
}

/// The script one scroll event runs: scroll the scroller under the point, or the
/// page, by `(delta_x, delta_y)` logical points.
///
/// Positive deltas move the content right and down, the contract's direction.  An
/// inner scrollable ancestor under the pointer is scrolled first, falling back to
/// the document, which is what a wheel over an inner panel does in a browser.
#[must_use]
pub(crate) fn scroll_script(
    x: f64,
    y: f64,
    delta_x: f64,
    delta_y: f64,
    modifiers: Modifiers,
) -> String {
    let prelude = render(
        PRELUDE,
        &[
            ("@@X@@", number(x)),
            ("@@Y@@", number(y)),
            ("@@BUTTONS@@", "0".to_owned()),
            ("@@BUTTON@@", "0".to_owned()),
            ("@@DETAIL@@", "1".to_owned()),
            ("@@SHIFT@@", modifiers.shift.to_string()),
            ("@@CTRL@@", modifiers.control.to_string()),
            ("@@ALT@@", modifiers.alt.to_string()),
            ("@@META@@", modifiers.logo.to_string()),
        ],
    );
    let body = format!(
        "var dx={},dy={};var el=at(x,y);var target=null;var p=el;while(p&&p!==document.documentElement&&p!==document.body){{var cs=getComputedStyle(p);var sy=/(auto|scroll|overlay)/.test(cs.overflowY)&&p.scrollHeight>p.clientHeight+1;var sx=/(auto|scroll|overlay)/.test(cs.overflowX)&&p.scrollWidth>p.clientWidth+1;if(sy||sx){{target=p;if((sy&&dy!==0)||(sx&&dx!==0)){{break;}}}}p=p.parentElement;}}if(target){{if(dx!==0){{target.scrollLeft+=dx;}}if(dy!==0){{target.scrollTop+=dy;}}}}else{{window.scrollBy(dx,dy);}}",
        number(delta_x),
        number(delta_y)
    );
    format!("{prelude}{body}return cursorAt(el);}})();")
}

/// Our cursor for a computed CSS `cursor` keyword.
///
/// A vendor-prefixed keyword (`-webkit-grab`) and a comma-separated fallback list
/// both resolve to the first keyword this contract knows.
#[must_use]
pub(crate) fn cursor_from_keyword(keyword: &str) -> Cursor {
    let first = keyword.split(',').next().unwrap_or(keyword).trim();
    let bare = first
        .strip_prefix("-webkit-")
        .or_else(|| first.strip_prefix("-moz-"))
        .unwrap_or(first);
    let bare = if bare == "hand" { "pointer" } else { bare };
    Cursor::from_name(bare)
}

#[cfg(test)]
mod tests {
    use anansi_view::{Cursor, Modifiers, Point, PointerButton};

    use super::{
        PointerOp, button_mask, button_number, css_point, cursor_from_keyword, pointer_script,
        scroll_script,
    };

    #[test]
    fn a_logical_point_is_divided_by_the_page_zoom() {
        assert_eq!(css_point(Point::new(100, 40), 1.0), (100.0, 40.0));
        assert_eq!(
            css_point(Point::new(100, 40), 2.0),
            (50.0, 20.0),
            "a 2x zoomed page has half the CSS viewport"
        );
        assert_eq!(
            css_point(Point::new(100, 40), 0.0),
            (100.0, 40.0),
            "a zero zoom is one, not a division by zero"
        );
    }

    #[test]
    fn the_buttons_mask_and_number_are_the_dom_ones() {
        assert_eq!(button_mask(Some(PointerButton::Primary)), 1);
        assert_eq!(button_mask(Some(PointerButton::Secondary)), 2);
        assert_eq!(button_mask(Some(PointerButton::Middle)), 4);
        assert_eq!(button_mask(Some(PointerButton::Back)), 8);
        assert_eq!(button_mask(Some(PointerButton::Forward)), 16);
        assert_eq!(button_mask(None), 0);
        assert_eq!(button_number(Some(PointerButton::Primary)), 0);
        assert_eq!(button_number(Some(PointerButton::Middle)), 1);
        assert_eq!(button_number(Some(PointerButton::Secondary)), 2);
    }

    #[test]
    fn a_press_dispatches_a_pointerdown_and_never_a_mouseup() {
        let script = pointer_script(
            PointerOp::Press,
            10.0,
            20.0,
            Some(PointerButton::Primary),
            1,
            1,
            Modifiers::NONE,
        );
        assert!(script.contains("'pointerdown'"), "{script}");
        assert!(script.contains("'mousedown'"), "{script}");
        assert!(script.contains("var buttons=1"), "{script}");
        assert!(
            !script.contains("'mouseup'"),
            "a press must not release the button it is pressing: {script}"
        );
    }

    #[test]
    fn a_release_carries_the_click_count_and_selects_words_on_a_double_click() {
        let script = pointer_script(
            PointerOp::Release,
            10.0,
            20.0,
            Some(PointerButton::Primary),
            0,
            2,
            Modifiers::new().with_shift(),
        );
        assert!(
            script.contains("'pointerup'") && script.contains("'mouseup'"),
            "{script}"
        );
        assert!(script.contains("'dblclick'"), "{script}");
        assert!(script.contains("detail=2"), "{script}");
        assert!(script.contains("shift=true"), "{script}");

        let press = pointer_script(
            PointerOp::Press,
            10.0,
            20.0,
            Some(PointerButton::Primary),
            1,
            2,
            Modifiers::NONE,
        );
        assert!(press.contains("selectWord"), "{press}");
    }

    #[test]
    fn a_move_updates_hover_and_drags_a_selection_while_the_button_is_down() {
        let script = pointer_script(PointerOp::Move, 5.0, 6.0, None, 1, 1, Modifiers::NONE);
        for wanted in [
            "'pointerout'",
            "'pointerover'",
            "'pointermove'",
            "extendSel",
        ] {
            assert!(script.contains(wanted), "{script} is missing {wanted}");
        }
    }

    #[test]
    fn a_scroll_targets_the_scroller_under_the_pointer_and_moves_down_positively() {
        let script = scroll_script(5.0, 6.0, 0.0, 12.5, Modifiers::NONE);
        assert!(script.contains("scrollHeight>p.clientHeight"), "{script}");
        assert!(script.contains("var dx=0,dy=12.5"), "{script}");
        assert!(script.contains("scrollTop+=dy"), "{script}");
        assert!(script.contains("window.scrollBy(dx,dy)"), "{script}");
    }

    #[test]
    fn cursor_keywords_become_the_contracts_names() {
        assert_eq!(cursor_from_keyword("pointer"), Cursor::Pointer);
        assert_eq!(cursor_from_keyword("text"), Cursor::Text);
        assert_eq!(cursor_from_keyword("-webkit-grab"), Cursor::Grab);
        assert_eq!(
            cursor_from_keyword("col-resize, auto"),
            Cursor::ColumnResize
        );
        assert_eq!(cursor_from_keyword("auto"), Cursor::Default);
    }
}
