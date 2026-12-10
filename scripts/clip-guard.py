#!/usr/bin/python3
"""clip-guard: put the clipboard back when the terminal empties it.

Xfce Terminal's Copy (Ctrl+Shift+C, which keyd sends for Cmd+C there) takes
the clipboard even with nothing selected, and leaves it empty. Text selected
in tmux on dev is not a terminal selection: tmux copies it, devclip puts it on
this clipboard, and a Cmd+C out of Mac habit then wipes it, so the next paste
pastes nothing (see notes/dev-clipboard.md).

This watches who takes the clipboard (XFixes, no polling). When a guarded
terminal takes it and leaves it empty, the text it replaced is put back with
xclip. Any other app emptying the clipboard is respected, and also forgets the
text: a password manager clearing a copied password must not see it restored
by a later empty Copy in the terminal.

The last clipboard text is held in memory only, never written or logged; the
clipboard manager (Clipman) keeps a history of it anyway.
"""
import subprocess
import sys

from Xlib import X, Xatom, display, error

# Apps whose empty Copy is undone, by process name.
GUARDED = {"xfce4-terminal"}
# Larger texts are not kept (or restored): bounded memory.
MAX_KEEP = 16 * 1024 * 1024


def log(message):
    print(f"clip-guard: {message}", file=sys.stderr, flush=True)


def owner_process(dpy, window_id):
    """The process name of the client owning window_id, via _NET_WM_PID
    (GTK sets it on the hidden window a clipboard owner uses), or ''."""
    if not window_id:
        return ""
    try:
        window = dpy.create_resource_object("window", window_id)
        prop = window.get_full_property(dpy.intern_atom("_NET_WM_PID"), Xatom.CARDINAL)
    except error.XError:
        return ""
    if not prop or not prop.value:
        return ""
    try:
        with open(f"/proc/{prop.value[0]}/comm", encoding="utf-8") as f:
            return f.read().strip()
    except OSError:
        return ""


def read_clipboard():
    """The clipboard as text (bytes), or None when it holds no text or the
    owner doesn't answer. xclip handles large transfers (INCR)."""
    try:
        result = subprocess.run(
            ["xclip", "-o", "-selection", "clipboard", "-t", "UTF8_STRING"],
            capture_output=True, timeout=3)
    except (OSError, subprocess.TimeoutExpired):
        return None
    return result.stdout if result.returncode == 0 else None


def write_clipboard(text):
    """Own the clipboard with text; xclip stays behind to serve it."""
    try:
        subprocess.run(["xclip", "-selection", "clipboard"], input=text,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                       timeout=5, check=True)
    except (OSError, subprocess.SubprocessError) as err:
        log(f"could not put the clipboard back: {err}")
        return False
    return True


def run():
    dpy = display.Display()
    if not dpy.has_extension("XFIXES"):
        log("the X server has no XFIXES extension")
        return 1
    dpy.xfixes_query_version()
    clipboard = dpy.intern_atom("CLIPBOARD")
    dpy.xfixes_select_selection_input(dpy.screen().root, clipboard,
                                      1)  # XFixesSetSelectionOwnerNotifyMask
    dpy.flush()
    log("watching the clipboard")
    last = None
    while True:
        event = dpy.next_event()
        if getattr(event, "selection", None) != clipboard:
            continue
        # Drain a burst of owner changes: only the newest owner matters.
        while dpy.pending_events():
            later = dpy.next_event()
            if getattr(later, "selection", None) == clipboard:
                event = later
        owner = event.owner if event.owner != X.NONE else 0
        if not owner:
            continue  # the owner left; whatever replaces it is a new event
        name = owner_process(dpy, owner)
        text = read_clipboard()
        if name in GUARDED and text == b"" and last:
            if write_clipboard(last):
                log(f"{name} emptied the clipboard; put the previous text back")
            continue  # the restore is an owner change too, with `last` in it
        last = text if text and len(text) <= MAX_KEEP else None


def main():
    try:
        return run()
    except (error.DisplayError, error.ConnectionClosedError) as err:
        log(f"lost the display: {err}")
        return 1


if __name__ == "__main__":
    sys.exit(main())
