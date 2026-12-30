"""Exercise the native editor with the process-scoped workspace runner."""

import re
import subprocess
import time
from pathlib import Path

from editor_checks import choose_open_entry, click, require, selected, show_tools, tap


JOURNAL = "Field journal.md"
LOG = "Field log.md"
BLOCK = "[first recording](Field%20log.md#%5Efield-1)"


def example(name):
    source = Path(__file__).resolve().parents[1] / "Examples" / "Writing" / name
    require(source.is_file() and source.resolve() == source, "Expected a local writing example.")
    return source.read_bytes()


def add_journal(vault):
    for name in (JOURNAL, LOG):
        with (vault / name).open("xb") as destination:
            destination.write(example(name))


def capture(ui, snapshot, name, control="markdown-editor"):
    if snapshot:
        time.sleep(0.35)
        snapshot(ui, name + ".png", control)


def paired_windows(ui, snapshot, name):
    if snapshot:
        image = ui.marker.parents[2] / (name + ".png")
        ui.run("writing-windows", str(image))
        print(f"Captured {image}", flush=True)


def wait_selection(ui, value):
    ui.wait(f"selection of {value!r}", lambda nodes:
            "markdown-editor" in nodes and ui.run("get", nodes["markdown-editor"][0], "selected-text").removesuffix("\n") == value)


def drag_selection(ui, phrase, snapshot):
    # A click in an inactive window can be consumed by activation. The
    # gesture must reach an already focused editor, including after Find.
    ui.run("activate")
    ui.wait("focused journal before dragging", lambda nodes:
            "markdown-editor" in nodes and "note-find-query" not in nodes
            and ui.run("get", nodes["markdown-editor"][0], "focused").strip() == "1")
    path = ui.path("markdown-editor")
    ui.run("drag-text", path, phrase)
    try:
        wait_selection(ui, phrase)
    except RuntimeError:
        capture(ui, snapshot, "drag-miss")
        print("Selection after drag:", repr(ui.run("get", path, "selected-text")[:100]),
              "focused:", ui.run("get", path, "focused").strip(), flush=True)
        raise


def journal_preview(source):
    return (source.replace(BLOCK, "first recording")
            .replace("[[Field log#Sampling window|sampling window]]", "sampling window")
            .replace("[[Sources/Field Reading Notes.pdf#page=2&selection=32,0,32,14|Field notes]]", "Field notes"))


def complete_links(ui, vault, snapshot):
    show_tools(ui)
    note = vault / JOURNAL
    source = example(JOURNAL).decode("utf-8")
    preview = journal_preview(source)
    ui.wait_editor(preview, "the journal before typing a link")
    ui.run("activate")
    ui.run("focus", ui.path("markdown-editor"))
    anchor = "consistent."
    ui.run("select-text", ui.path("markdown-editor"), anchor)
    ui.run("key", "right")
    prefix = " See [[Fie"
    ui.run("type", prefix)
    partial = preview.replace(anchor, anchor + prefix)
    ui.wait_editor(partial, "unfinished link")
    log = "wiki-link-target-Field log.md"
    other = "wiki-link-target-Projects/Field log.md"
    ui.path(other)
    capture(ui, snapshot, "wiki-complete")
    ui.path(log)
    ui.run("key", "escape")
    ui.wait("dismissed suggestions", lambda nodes: log not in nodes)
    ui.wait_editor(partial, "unmodified text after dismissing the link picker")
    ui.run("key", "z", "command")
    ui.wait_editor(preview, "undo for literal typing only")
    ui.run("type", prefix)
    ui.path(log)
    ui.run("key", "tab")
    rendered = preview.replace(anchor, anchor + " See Field log")
    ui.wait_editor(rendered, "completed link to the log")
    ui.run("key", "z", "command")
    ui.wait_editor(partial, "Undo restored the exact unfinished link")
    ui.run("key", "z", "command", "shift")
    ui.wait_editor(rendered, "Redo restored the chosen link")
    ui.run("type", ".")
    updated = source.replace(anchor, anchor + " See [[./Field log.md|Field log]].")
    ui.set_editor_mode("Source", "source-mode")
    ui.wait_editor(updated, "literal link and trailing punctuation after the alias")
    print("Esc kept the typed prefix. Tab, Undo, Redo and continued typing preserved the selected file.", flush=True)
    ui.run("focus", ui.path("markdown-editor"))
    ui.run("type", " Compare [[Fie")
    ui.path(other)
    click(ui, other)
    updated = updated.replace("Field log]].", "Field log]]. Compare [[Projects/Field log.md|Field log]].")
    ui.run("type", ".")
    ui.wait_editor(updated, "clicking the same name in another folder inserts that file and preserves focus")
    print("Mouse completion chose the exact duplicate in Projects.", flush=True)
    ui.run("type", " [[Fie")
    ui.path(log)
    ui.run("key", "e", "option", "command")
    ui.path("dock-editor")
    ui.wait("no popup carried to a different window", lambda nodes: log not in nodes and other not in nodes)
    ui.wait_editor(updated.replace("Projects/Field log.md|Field log]].", "Projects/Field log.md|Field log]]. [[Fie"),
                   "the pending link moved with its text")
    ui.run("key", "z", "command")
    ui.wait_editor(updated.replace("Field log]].\n\n>", "Field log]]\n\n>"),
                   "undoing the last typed group in Quick Edit")
    ui.run("type", ".")
    ui.wait_editor(updated, "restored punctuation")
    ui.run("key", "down", "command")
    ui.run("type", "Review [[#")
    ui.path("wiki-link-heading-Next visit")
    ui.run("key", "down")
    capture(ui, snapshot, "wiki-headings", "dock-editor")
    ui.run("key", "return")
    updated += "Review [[#Listening notes]]"
    ui.wait_editor(updated, "arrow key and Return selected the second heading in Quick Edit")
    require(note.read_bytes() == source.encode(), "Accepting a suggestion wrote to the vault.")
    ui.run("key", "s", "command")
    ui.wait("exact note and heading markup", lambda _: note.read_bytes() == updated.encode())
    ui.press("dock-editor")
    ui.wait_editor(updated, "both links after docking")
    print("Source in Quick Edit completed a heading. Save and return to the tab kept both links.", flush=True)


def journal(ui, vault, snapshot, wait_page):
    show_tools(ui)
    note = vault / JOURNAL
    ui.active_note(JOURNAL)
    journal_text = example(JOURNAL).decode("utf-8")
    original = journal_preview(journal_text)
    ui.wait_editor(original, "journal with its relative Markdown alias")
    drag_selection(ui, "returning tide", snapshot)
    tap(ui, "format-highlight")
    highlighted = original.replace("returning tide", "==returning tide==")
    ui.wait_editor(highlighted, "a highlighted phrase")
    ui.run("click-text", ui.path("markdown-editor"), "[ ]")
    checked = highlighted.replace("[ ]", "[x]")
    ui.wait_editor(checked, "a checked task")
    ui.run("key", "return", "command")
    ui.wait_editor(highlighted, "a reopened task")
    ui.run("key", "z", "command")
    ui.wait_editor(checked, "undo for one task only")
    ui.run("select-text", ui.path("markdown-editor"), "Bring the small tripod.")
    ui.run("activate")
    ui.run("press-menu", "Format", "Note Callout")
    ui.wait_editor(checked.replace("Bring", "> [!note] Bring"), "a note callout")
    capture(ui, snapshot, "callout")
    require(ui.run("get", ui.path("markdown-editor"), "focused").strip() == "1", "Callout lost focus.")
    ui.run("key", "z", "command")
    ui.wait_editor(checked, "callout undo")
    ui.run("key", "right")
    committed = journal_text.replace("returning tide", "==returning tide==").replace("[ ]", "[x]")
    require(note.read_bytes() == journal_text.encode(), "Applying portable commands wrote to disk.")
    ui.save_exact(note, committed.encode(), "journal with exact links and task statuses")
    print("Highlight, checkbox, Cmd-Return, callout and exact save with custom status passed.", flush=True)
    capture(ui, snapshot, "journal")
    tap(ui, "find-in-note")
    ui.path("note-find-result-2")
    capture(ui, snapshot, "outline", "note-find-query")
    ui.press("note-find-result-1")
    wait_selection(ui, "Listening notes")
    ui.run("key", "f", "option", "command")
    ui.path("note-find-query")
    ui.run("type", "tide")
    ui.wait("two matches", lambda nodes: "of 2" in nodes.get("note-find-count", ("", ""))[1])
    capture(ui, snapshot, "find", "note-find-query")
    ui.run("key", "down")
    ui.wait("wrapped to the first match", lambda nodes: "1 of 2" in nodes.get("note-find-count", ("", ""))[1])
    ui.run("key", "return")
    wait_selection(ui, "tide")
    ui.run("key", "b", "command")
    ui.wait_editor(checked.replace("tide was", "**tide** was"), "editing the selected result at the correct offset")
    ui.run("key", "z", "command")
    ui.wait_editor(checked, "undo while retaining the search result")
    for query in ("nothing here", "rising tide", "waterline"):
        ui.run("key", "f", "option", "command")
        ui.path("note-find-query")
        ui.run("type", query)
        ui.wait_value("note-find-query", query, "every keystroke stayed in Find")
        ui.wait_editor(checked, "the entire draft stayed intact while finding")
        ui.run("key", "escape")
        ui.wait("Escape returns focus without moving", lambda nodes: "note-find-query" not in nodes
                and ui.run("get", nodes["markdown-editor"][0], "focused").strip() == "1")
        selected(ui, "tide")
    print("Find, heading jump, keyboard result wrap, Escape and focus return passed.", flush=True)
    for alias in ("sampling window", "first recording"):
        drag_selection(ui, alias, snapshot)
        ui.active_note(JOURNAL)
        tap(ui, "format-bold")
        ui.wait_editor(checked.replace(alias, f"**{alias}**"), "format a dragged alias without following it")
        ui.run("key", "z", "command")
        ui.wait_editor(checked, "Undo preserves the link and label")
    require(note.read_bytes() == committed.encode(), "Dragging a link wrote to disk.")
    print("Dragging both kinds of link selected the alias for Bold and Undo without navigating.", flush=True)
    linked_window(ui, vault, checked, committed, snapshot)
    for label, target in (("sampling window", "Sampling window"), ("first recording", "^field-1")):
        if label == "first recording":
            ui.run("right-click-text", ui.path("markdown-editor"), label)
            choose_open_entry(ui, "Open Link")
        else:
            ui.run("click-text", ui.path("markdown-editor"), label)
        ui.active_note(LOG)
        wait_selection(ui, target)
        ui.press(f"select-tab-{JOURNAL}")
        ui.wait_editor(checked, "unchanged journal on return")
    ui.run("click-text", ui.path("markdown-editor"), "Field notes")
    wait_page(ui)
    page_width = ui.frame("pdf-page")[2]
    print(f"Journal split, editor {ui.frame('markdown-editor')[2]:.0f} pt, PDF page {page_width:.0f} pt.", flush=True)
    require(page_width >= 414, "The page stayed at the compact size in a normal window.")
    require(note.read_bytes() == committed.encode(), "Navigation altered the original note.")
    print("Wiki heading, percent-encoded block link and PDF selection link on page two passed.", flush=True)
    capture(ui, snapshot, "journal-split")
    references(ui, note, checked, committed, snapshot)


def linked_window(ui, vault, preview, source, snapshot):
    log = vault / LOG
    before = log.read_bytes()
    start = float(ui.run("text-bounds", ui.path("markdown-editor"), "The tide was").split()[0])

    def area(nodes, window):
        if window in nodes:
            for path, line in ui.subtree(nodes[window][0].split("/")[0]):
                if 'identifier="markdown-editor"' in line:
                    return path

    def read(nodes, window, attribute):
        path = area(nodes, window)
        if path:
            return ui.run("get", path, attribute).removesuffix("\n")

    ui.run("right-click-text", ui.path("markdown-editor"), "sampling window")
    ui.wait("link actions for this note", lambda _: all(f'title="{name}"' in ui.last_tree
            for name in ("Copy Link as Markdown", "Open Linked Note in Quick Edit", "Edit Link…")))
    require('title="Copy Link"' not in ui.last_tree, "The raw application URL action is still present.")
    choose_open_entry(ui, "Open Linked Note in Quick Edit")
    ui.wait("two editors, with the linked heading focused", lambda nodes:
            read(nodes, "quick-edit", "selected-text") == "Sampling window"
            and read(nodes, "quick-edit", "focused") == "1"
            and read(nodes, "reader", "value") == preview)
    ui.active_note(JOURNAL)
    capture(ui, snapshot, "linked-note", "quick-edit")
    paired_windows(ui, snapshot, "linked-windows")
    quick = ui.frame("quick-edit")
    print(f"Linked Quick Edit {quick}, writing starts at x={start:.1f} pt.", flush=True)
    if ui.use_built_in and "frame (0.0, 0.0, 1728.0, 1117.0)" in ui.run("workspace") and start >= quick[2] + 30:
        require(quick[0] + quick[2] < start, "Quick Edit covered the journal's text despite room beside it.")
    ui.run("key", "down", "command")
    addition = "Record the river level."
    ui.run("type", addition)
    ui.wait("typing stayed in the linked note", lambda nodes:
            read(nodes, "quick-edit", "value") == before.decode() + addition
            and read(nodes, "reader", "value") == preview)
    require(log.read_bytes() == before, "Editing a linked note saved it implicitly.")
    ui.run("key", "s", "command")
    ui.wait("saved only the linked note", lambda _: log.read_bytes() == before + addition.encode())
    ui.run("key", "w", "command")
    ui.wait("Quick Edit closed", lambda nodes: "quick-edit" not in nodes)
    ui.active_note(JOURNAL)
    ui.wait_editor(preview, "the journal remained in front")
    require((vault / JOURNAL).read_bytes() == source.encode(), "The linked edit touched the journal.")
    print("Right-click a wiki alias, edit at the target, save only that file and resume the journal passed.",
          flush=True)


def references(ui, note, preview, source, snapshot):
    def edit_link(text):
        area = ui.path("markdown-editor")
        ui.run("focus", area)
        ui.run("select-text", area, text)
        ui.run("key", "k", "command", "shift")
        ui.wait_value("link-label", text, "the current link label")

    def check_and_undo(text):
        ui.wait("link sheet dismissed", lambda nodes: "link-apply" not in nodes and "editor-dirty" in nodes)
        ui.set_editor_mode("Source", "source-mode")
        ui.wait_editor(text, "the exact markup for the selected link")
        ui.run("focus", ui.path("markdown-editor"))
        ui.run("key", "z", "command")
        ui.wait_editor(source, "only the link change was undone")
        ui.set_editor_mode("Live Preview", "live-preview-mode")
        try:
            ui.wait_editor(preview, "original rendered aliases after undo")
            ui.wait("a clean draft after undo", lambda nodes: "editor-dirty" not in nodes)
        except RuntimeError:
            actual = ui.run("get", ui.path("markdown-editor"), "value").removesuffix("\n")
            first = next((i for i, (a, b) in enumerate(zip(preview, actual)) if a != b),
                         min(len(preview), len(actual)))
            if actual != preview:
                print(f"Journal after undo diverges at {first}: expected {preview[first:first+48]!r}, "
                      f"found {actual[first:first+48]!r}.", flush=True)
            capture(ui, snapshot, "journal-undo")
            raise

    ui.run("right-click-text", ui.path("markdown-editor"), "sampling window")
    choose_open_entry(ui, "Edit Link…")
    ui.wait_value("link-label", "sampling window", "current wiki alias from the context menu")
    ui.wait_value("link-destination", "Field log#Sampling window", "existing wiki target and fragment")
    ui.run("focus", ui.path("link-label"))
    ui.run("key", "a", "command")
    ui.run("type", "recording window")
    ui.press("link-apply")
    ui.wait_editor(preview.replace("sampling window", "recording window"), "updated wiki alias")
    check_and_undo(source.replace("|sampling window]]", "|recording window]]"))
    print("Edit Wikilink retained the heading and changed only its alias.", flush=True)

    edit_link("small tripod")
    ui.run("focus", ui.path("link-vault-search"))
    ui.run("type", "next visit")
    ui.path("link-heading-Next visit")
    ui.run("key", "return")
    ui.wait_value("link-destination", "#Next%20visit", "portable local heading")
    ui.run("key", "return")
    check_and_undo(source.replace("small tripod", "[small tripod](#Next%20visit)"))
    print("Keyboard picker, local heading, Return and undo across modes passed.", flush=True)

    edit_link("small tripod")
    ui.press_segment("link-format", "Wikilink", "link-wiki")
    ui.press("link-current-page")
    page = "Sources/Field Reading Notes.pdf#page=2"
    ui.wait_value("link-destination", page, "open page in wikilink notation")
    ui.press_segment("link-format", "Markdown", "link-markdown")
    ui.wait_value("link-destination", page.replace(" ", "%20"), "page as relative Markdown")
    ui.press_segment("link-format", "Wikilink", "link-wiki")
    ui.wait_value("link-destination", page, "the same page after switching back")
    capture(ui, snapshot, "cite", "link-label")
    ui.press("link-apply")
    ui.wait("inserted wikilink", lambda nodes: "link-apply" not in nodes and "editor-dirty" in nodes)
    ui.wait_editor(preview, "unchanged visible label")
    ui.save_exact(note, source.replace("small tripod", f"[[{page}|small tripod]]").encode(),
                  "only the new wiki page link on disk")
    print("Switching link notation preserved the page and label through exact Save.", flush=True)


def scale(ui, vault, snapshot):
    show_tools(ui)
    name = "Inbox/The sampling window.md"
    original = (vault / name).read_bytes()
    ui.open_from_files(name)
    ui.wait("source", lambda nodes: "pdf-page" in nodes and "page-number" in nodes)
    anchor = "Might fit my methods"
    area = "markdown-editor"
    ui.run("select-text", ui.path(area), anchor)

    def anchor_width():
        return float(ui.run("text-bounds", ui.path(area), anchor).split()[2])

    def resize(width, height):
        ui.run("resize", ui.path("reader"), str(width), str(height))
        ui.wait("reader size", lambda nodes: f"{width}.0x{height}.0" in nodes["reader"][1])
        ui.wait("sidebar layout", lambda nodes: ("folder-Inbox" in nodes) == (width >= 1180))
        time.sleep(0.25)
        x, y, w, h = ui.frame(area)
        page = ui.frame("pdf-page")
        print(f"Window {width}×{height}, editor {(x, y, w, h)}, page {page}", flush=True)
        require(w >= 455 and x + w <= page[0] and h > 235, "The note was squeezed or overlapped.")
        require(ui.frame("format-bar")[3] == 69, "Expected both rows of the Advanced toolbar.")
        for item in ("format-more", "format-bold", "format-painter", "format-wiki-link",
                     "toggle-format-bar", "source-mode", "find-in-note", "pop-out-editor"):
            left, _, size, _ = ui.frame(item)
            require(left >= x - 1 and left + size <= x + w + 1, f"{item} escaped the note's bounds.")
        selected(ui, anchor)

    ui.run("key", "0", "command")
    standard = anchor_width()
    resize(1420, 900)
    capture(ui, snapshot, "normal")
    left = ui.frame("vault-file-tree")[2]
    x, y, _, _ = ui.frame(area)
    ui.run("drag", str(x - 0.5), str(y + 150), str(x + 64), str(y + 150))
    ui.wait("wider Files pane", lambda _: ui.frame("vault-file-tree")[2] > left + 35)
    files = ui.frame("vault-file-tree")[2]
    selected(ui, anchor)
    print(f"Files widened from {left} to {files} pt.", flush=True)
    x, y, width, height = ui.frame(area)
    divider = x + width + 0.5
    ui.run("drag", str(divider), str(y + 150), str(divider - 64), str(y + 150))
    ui.wait("reader divider moved to the left", lambda _: ui.frame(area)[2] < width - 35)
    preferred = ui.frame(area)
    preferred_page = ui.frame("pdf-page")[2]
    print(f"After dragging the divider, editor {preferred}, page {preferred_page:.1f} pt.", flush=True)
    selected(ui, anchor)
    capture(ui, snapshot, "chosen-split")
    resize(1024, 700)
    require(abs(standard - anchor_width()) < 2, "Shrinking the window shrank the text.")
    capture(ui, snapshot, "compact")
    before = ui.frame(area)
    click(ui, "show-files")
    ui.path("folder-Inbox")
    require(before == ui.frame(area), "Opening Files resized the note.")
    require(0 <= ui.frame("folder-Inbox")[0] - before[0] < 28, "Files did not open beside the ribbon.")
    capture(ui, snapshot, "files")
    click(ui, "show-files")
    ui.wait("Files closed", lambda nodes: "folder-Inbox" not in nodes)
    resize(920, 620)
    capture(ui, snapshot, "minimum")
    ui.run("focus", ui.path(area))
    ui.run("activate")
    ui.run("key", "equal", "command")
    ui.wait("Cmd-= zooms the note", lambda _: anchor_width() > standard + 2)
    ui.run("press-menu", "Format", "Larger Text")
    enlarged = anchor_width()
    print(f"Text width changed from {standard} to {enlarged} pt.", flush=True)
    capture(ui, snapshot, "larger")
    ui.run("key", "minus", "command")
    ui.wait("smaller text", lambda _: standard < anchor_width() < enlarged)
    page_width = ui.frame("pdf-page")[2]
    for key, presses, label, comparison in (
            ("equal", 10, "largest", lambda width: width > standard * 1.4),
            ("minus", 15, "smallest", lambda width: width < standard * 0.85)):
        for _ in range(presses):
            ui.run("key", key, "command")
        ui.wait(label + " text", lambda _: comparison(anchor_width()))
        selected(ui, anchor)
        require(abs(page_width - ui.frame("pdf-page")[2]) < 2, "Text zoom changed the PDF size.")
        print(f"At {label} text, phrase {anchor_width():.1f} pt, PDF page {page_width:.1f} pt.", flush=True)
        capture(ui, snapshot, label)
    ui.run("key", "0", "command")
    ui.wait("original size", lambda _: abs(standard - anchor_width()) < 2)
    resize(1420, 900)
    capture(ui, snapshot, "restored")
    if ui.use_built_in:
        desk = ui.frame(area)[2:]
        page_width = ui.frame("pdf-page")[2]
        differences = []
        for operation, view in (("center-other-scale", "external"), ("center-built-in", "returned")):
            target = ui.run(operation, ui.path("reader")).strip()
            if target.startswith("Display unavailable"):
                print(target, flush=True)
                break
            x, y, factor = map(float, target.split())
            ui.wait("window reached its display", lambda _:
                    all(abs(a - b) <= 1 for a, b in zip(ui.frame("reader"), (x, y, 1420, 900))))
            time.sleep(0.35)
            box, page = ui.frame(area), ui.frame("pdf-page")
            print(f"Display {factor}×, window {ui.frame('reader')}, editor {box}, "
                  f"page {page}, phrase {anchor_width():.1f} pt.", flush=True)
            capture(ui, snapshot, view)
            if not all(abs(a - b) < 2 for a, b in zip(box[2:], desk)):
                differences.append(f"Moving to {factor}× resized the editor.")
            if abs(page[2] - page_width) >= 2 or abs(anchor_width() - standard) >= 2:
                differences.append(f"Moving to {factor}× changed the note or page scale in points.")
            selected(ui, anchor)
        require(not differences, " ".join(differences))
    current = ui.frame(area)
    require(abs(ui.frame("vault-file-tree")[2] - files) < 2, "Returning to the wide layout lost the Files width.")
    require(abs(current[2] - preferred[2]) < 2 and abs(ui.frame("pdf-page")[2] - preferred_page) < 2,
            f"Going narrow and back lost the chosen split. Editor was {preferred}, now {current}.")
    ui.wait("no new draft", lambda nodes: "editor-dirty" not in nodes)
    require((vault / name).read_bytes() == original, "Zoom or resize changed the source file.")
    print("Text size, layout, Files overlay, selection and source bytes survived the round trip.", flush=True)

LARGE = "River archive.md"
FINAL = "Final observation"
MIDDLE = "East bank at dawn"


def archive(rendered=False):
    lines = ["# River archive\n", "Opening observation\n\n"]
    for i in range(1, 15001):
        if i == 7501:
            lines.append(f"\n## {MIDDLE}\n\n")
        link = "the log" if rendered else f"[the log](Reading%20checklist.md#entry-{i})"
        lines.append(f"Compare sample {i} with {link} before recording the result.\n")
    lines.append(f"\n## Closing summary\n\n{FINAL}")
    return "".join(lines)


def add_large_note(vault):
    (vault / LARGE).write_bytes(archive().encode())


def large_note(ui, vault, snapshot):
    show_tools(ui)
    note = vault / LARGE
    raw = archive()
    preview = archive(rendered=True)
    require(note.read_bytes() == raw.encode(), "The archive does not match the test fixture.")
    print(f"Large archive, {len(raw.encode()):,} bytes and 15,000 links.", flush=True)

    def resident_memory(stage):
        ui.verify_process()
        rss = subprocess.check_output(["/bin/ps", "-p", str(ui.process.pid), "-o", "rss="], timeout=5)
        print(f"App RSS {stage}: {int(rss):,} KiB.", flush=True)

    def check_connections(other):
        start = time.monotonic()
        ui.press("open-note-details")
        ui.path(f"connection-row-{other}-0")
        ui.press("open-note-details")
        ui.wait("closed Connections", lambda nodes: "note-connections" not in nodes)
        print(f"Inspected the first of 15,000 connections to {other} in {time.monotonic() - start:.2f} s.", flush=True)

    def visible_match(index):
        result = f"note-find-result-{index}"
        ui.path(result)
        _, y, _, height = ui.frame(result)
        _, top, _, label = ui.frame("close-note-find")
        require(y >= top + label and y + height <= top + label + 235,
                f"Match {index + 1} at y={y} is outside the results below y={top + label}.")

    resident_memory("after fresh launch")
    check_connections(LARGE)
    start = time.monotonic()
    ui.open_from_files(LARGE)
    ui.wait_editor(preview, "all 15,000 rendered links")
    print(f"Open through full AX text check {time.monotonic() - start:.2f} s.", flush=True)
    ui.path("format-painter")
    print("Advanced toolbar", ui.frame("format-bar"), flush=True)
    resident_memory("after opening the archive")
    ui.run("focus", ui.path("markdown-editor"))
    ui.run("key", "a", "command")
    resident_memory("during Select All")
    ui.run("key", "left")
    resident_memory("after cancelling Select All")
    ui.run("key", "f", "option", "command")
    ui.path("note-find-query")
    resident_memory("with the outline open")
    search = time.monotonic()
    ui.run("type", "the log")
    ui.wait("a match for every rendered alias", lambda nodes:
            re.search(r'of 15[^0-9]?000"', nodes.get("note-find-count", ("", ""))[1]))
    print(f"Find 15,000 matches through AX: {time.monotonic() - search:.2f} s.", flush=True)
    resident_memory("at the first match")
    jump = time.monotonic()
    ui.run("key", "up")
    visible_match(14999)
    print(f"Find wrap to last match through AX: {time.monotonic() - jump:.2f} s.", flush=True)
    resident_memory("at the last match")
    capture(ui, snapshot, "archive-matches", "note-find-query")
    ui.run("activate")
    ui.run("key", "return")
    wait_selection(ui, "the log")
    ui.run("key", "left")
    ui.run("key", "left", "command", "shift")
    selected(ui, "Compare sample 15000 with ")
    print("Select All, cancel selection and wrap Find across 15,000 aliases passed.", flush=True)
    resident_memory("after navigating the results")
    ui.run("key", "up", "command")
    ui.run("key", "right", "command")
    ui.run("type", " notes")
    ui.wait_editor(preview.replace("River archive", "River archive notes"), "changing the first line")
    ui.run("key", "z", "command")
    ui.wait_editor(preview, "undo near the start")
    print("Edit before 15,000 links and undo passed.", flush=True)

    ui.run("type", " [[Read")
    ui.path("wiki-link-target-Reading checklist.md")
    ui.run("key", "tab")
    ui.wait_editor(preview.replace("River archive", "River archive Reading checklist"),
                   "complete a link before 15,000 aliases")
    ui.run("key", "z", "command")
    ui.wait_editor(preview.replace("River archive", "River archive [[Read"), "undo completion before the aliases")
    ui.run("key", "z", "command")
    ui.wait_editor(preview, "undo the typed prefix before the aliases")
    print("Completed and separately undid a typed link before all 15,000 existing aliases.", flush=True)

    def verify_visible(phrase):
        bounds = ui.run("text-bounds", ui.path("markdown-editor"), phrase)
        _, y, _, height = map(float, bounds.split())
        _, top, _, bar_height = ui.frame("format-bar")
        _, start, _, extent = ui.editor_viewport()
        require(start - top - bar_height >= 6, "The scrolled text touches the formatting row.")
        require(y >= start and y + height <= start + extent, "The selected text is outside the visible editor.")
        nodes = ui.wait("editor controls", lambda nodes: "markdown-editor" in nodes)
        footer = next((name for name in ("quick-edit-state", "editor-dirty") if name in nodes), None)
        if footer:
            require(y + height <= ui.frame(footer)[1], "The status bar covers the selected text.")
        print(f"{phrase} visible at y={y:.1f}…{y + height:.1f} pt, "
              f"toolbar gap {start - top - bar_height:.1f} pt.", flush=True)

    ui.run("key", "f", "option", "command")
    ui.path("note-find-result-2")
    ui.press("note-find-result-1")
    wait_selection(ui, MIDDLE)
    verify_visible(MIDDLE)
    ui.run("key", "f", "option", "command")
    ui.path("note-find-query")
    ui.run("type", "the log")
    visible_match(7500)
    resident_memory("at the first match after the middle heading")
    ui.run("key", "escape")
    wait_selection(ui, MIDDLE)
    print("Find opened at match 7,501 and cancelling kept the original heading selected.", flush=True)
    ui.run("key", "right")
    ui.run("type", " revisited")
    start = time.monotonic()
    ui.run("key", "s", "command")
    raw = raw.replace(MIDDLE, MIDDLE + " revisited")
    preview = preview.replace(MIDDLE, MIDDLE + " revisited")
    ui.wait_editor(preview, "middle edit in preview")
    ui.wait("all bytes of the just-typed draft", lambda _: note.read_bytes() == raw.encode(), timeout=12)
    print(f"Jump to middle, type and immediately save with exact original addresses passed. "
          f"Shortcut through AX and disk verification {time.monotonic() - start:.2f} s.", flush=True)

    def first_sample(text):
        # All characters in this archive are ASCII, so the AX UTF-16 offsets
        # and Python indices agree even when addresses wrap in Source.
        start, end = map(int, ui.run("visible-range", ui.path("markdown-editor")).split())
        match = re.search(r"Compare sample (\d+) ", text[start:end])
        require(match, f"No sample visible in range {start}…{end}.")
        return int(match.group(1))

    for _ in range(2):
        ui.run("key", "page-down")
    time.sleep(0.35)
    sample = first_sample(preview)
    require(sample > 7501, f"Page Down did not scroll away from the caret, first sample {sample}.")
    for label, button, text in (("Source", "source-mode", raw), ("Live Preview", "live-preview-mode", preview)):
        ui.set_editor_mode(label, button)
        ui.wait_editor(text, f"scroll position after switching to {label}")
        observed = first_sample(text)
        require(abs(observed - sample) <= 1, f"Switching to {label} moved sample {sample} to {observed}.")
        print(f"First sample {sample} before switching views, {observed} in {label}.", flush=True)
    require(note.read_bytes() == raw.encode(), "Switching views changed archive bytes.")
    ui.run("focus", ui.path("markdown-editor"))
    ui.run("key", "down", "command")
    ui.run("key", "left", "command", "shift")
    selected(ui, FINAL)
    print("End selection focused:", ui.run("get", ui.path("markdown-editor"), "focused").strip(),
          "Bold enabled:", ui.run("get", ui.path("format-bold"), "enabled").strip(), flush=True)
    ui.run("key", "b", "command")
    bold = preview.replace(FINAL, f"**{FINAL}**")
    ui.wait_editor(bold, "end edit in preview")
    selected(ui, FINAL)
    verify_visible(FINAL)
    capture(ui, snapshot, "archive-end")
    ui.run("activate")
    ui.press("format-painter")
    ui.path("paint-prompt")
    ui.run("key", "escape")
    ui.wait("cancelled the brush at the end of the archive", lambda nodes: "paint-prompt" not in nodes)
    ui.wait_editor(bold, "brush left the long document unchanged")
    selected(ui, FINAL)
    ui.wait("focused editor for Move Note to Quick Edit", lambda nodes:
            'value="On"' in nodes.get("format-bold", ("", ""))[1] and
            ui.run("get", nodes["markdown-editor"][0], "focused").strip() == "1")
    ui.run("key", "e", "option", "command")
    ui.path("dock-editor")
    selected(ui, FINAL)
    capture(ui, snapshot, "archive-quick", "dock-editor")
    verify_visible(FINAL)
    print("Quick Edit focused after capture:", ui.run("get", ui.path("markdown-editor"), "focused").strip(),
          "Bold enabled:", ui.run("get", ui.path("format-bold"), "enabled").strip(), flush=True)
    ui.run("key", "z", "command")
    ui.wait_editor(preview, "end undo in Quick Edit")
    verify_visible(FINAL)
    ui.run("key", "z", "command", "shift")
    ui.wait_editor(bold, "end redo in Quick Edit")
    verify_visible(FINAL)
    ui.press("dock-editor")
    ui.active_note(LARGE)
    ui.wait_editor(bold, "quick edit back in the workspace")
    selected(ui, FINAL)
    capture(ui, snapshot, "archive-docked")
    verify_visible(FINAL)
    ui.set_editor_mode("Source", "source-mode")
    changed = raw.replace(FINAL, f"**{FINAL}**")
    ui.wait_editor(changed, "raw aliases in the archive")
    selected(ui, FINAL)
    verify_visible(FINAL)
    ui.run("key", "z", "command")
    ui.wait_editor(raw, "end undo in Source")
    ui.run("key", "z", "command", "shift")
    ui.wait_editor(changed, "end redo in Source")
    start = time.monotonic()
    ui.save_exact(note, changed.encode(), "exact archive on disk")
    print(f"Save button through AX and disk verification {time.monotonic() - start:.2f} s.", flush=True)
    ui.set_editor_mode("Live Preview", "live-preview-mode")
    ui.wait_editor(bold, "full preview after save")
    verify_visible(FINAL)
    print("End selection, formatting, Quick Edit, docking, Source, Undo/Redo and exact save passed.", flush=True)
    check_connections("Reading checklist.md")
    ui.wait_editor(bold, "archive remained intact after checking links")
    resident_memory("after both saves and switching modes")


def reader(ui, vault, snapshot, wait_page):
    """Keep reading while composing in a pinned window, then change the file elsewhere."""
    show_tools(ui)
    name = "Inbox/The sampling window.md"
    note = vault / name
    original = note.read_bytes()
    ui.open_from_files(name)
    wait_page(ui)
    preview = ui.editor_value()
    ui.run("select-text", ui.path("markdown-editor"), "sampling window before")
    width = ui.frame("pdf-page")[2]
    ui.press("pop-out-editor")
    ui.path("dock-editor")
    ui.wait("more room for the PDF", lambda nodes: "show-quick-editor" in nodes and "pdf-page" in nodes
            and ui.frame("pdf-page")[2] >= width)
    ui.wait("the original PDF page", lambda nodes: "2 of 2" in nodes.get("page-number", ("", ""))[1])
    capture(ui, snapshot, "reading", "reader")
    window = "quick-edit"
    x, y, w, h = ui.frame(window)
    left, top, page, height = ui.frame("pdf-page")
    print(f"Quick Edit {(x, y, w, h)}, PDF {(left, top, page, height)}", flush=True)
    require(x + w <= left or x >= left + page, "Initial Quick Edit window covered the page.")
    ui.run("resize", ui.path(window), "620", "480")
    ui.wait("normal Quick Edit size", lambda nodes: "620.0x480.0" in nodes[window][1])

    def level():
        return int(ui.run("window-layer", ui.path(window)))

    # The window is deliberately never floating above other applications.
    ui.run("activate")
    ui.run("press-menu", "Window", "Quick Edit")
    normal = level()
    ui.press("pin-editor")
    ui.wait("raised native Quick Edit window", lambda _: level() > normal)
    print(f"PDF page width {width:.0f} → {ui.frame('pdf-page')[2]:.0f} pt. Quick Edit level {normal} → {level()}.", flush=True)
    ui.press("add-passage-comment")
    ui.wait_editor(preview + "\n", "a separate blank comment paragraph")
    ui.run("key", "z", "command")
    ui.wait_editor(preview, "undo for just the new comment space")
    selected(ui, "sampling window before")
    ui.press("add-passage-comment")
    ui.run("type", "Check the field log.")
    ui.run("select-text", ui.path("markdown-editor"), "field log")
    ui.press("format-highlight")
    addition = "\nCheck the ==field log==."
    ui.wait_editor(preview + addition, "highlighted separate comment")
    capture(ui, snapshot, "comment", "dock-editor")
    paired_windows(ui, snapshot, "reading-windows")
    ui.run("resize", ui.path(window), "430", "340")
    ui.wait("minimum width", lambda nodes: "430.0x" in nodes[window][1])
    left, _, size, _ = ui.frame(window)
    for name in ("pin-editor", "dock-editor", "find-in-note", "toggle-format-bar", "source-mode", "format-more"):
        x, _, w, _ = ui.frame(name)
        require(left <= x and x + w <= left + size + 1 and w > 0, f"{name} was clipped at 430pt.")
    capture(ui, snapshot, "small-quick", "dock-editor")
    selected(ui, "field log")
    ui.run("key", "f", "option", "command")
    ui.path("note-find-query")
    ui.run("type", "sampling window")
    ui.wait_value("note-find-query", "sampling window", "search inside small Quick Edit")
    ui.path("note-find-result-0")
    capture(ui, snapshot, "small-find", "note-find-query")
    ui.run("key", "escape")
    ui.wait("close Quick Edit Find", lambda nodes: "note-find-query" not in nodes)
    selected(ui, "field log")
    ui.wait_editor(preview + addition, "Quick Edit Find didn't touch the draft")
    ui.run("key", "k", "shift", "command")
    ui.wait_value("link-label", "field log", "comment selection in small Quick Edit")
    ui.press("link-current-page")
    page = "../Sources/Field%20Reading%20Notes.pdf#page=2"
    ui.wait_value("link-destination", page, "page relative to the detached file")
    capture(ui, snapshot, "small-link", "link-label")
    ui.press("link-apply")
    ui.wait("Quick Edit link sheet dismissed", lambda nodes: "link-apply" not in nodes)
    ui.set_editor_mode("Source", "source-mode")
    linked = addition.replace("field log", f"[field log]({page})")
    ui.wait_editor(original.decode() + linked, "highlighted page link with a relative path")
    ui.run("key", "z", "command")
    ui.wait_editor(original.decode() + addition, "undo for the link alone")
    ui.set_editor_mode("Live Preview", "live-preview-mode")
    ui.wait_editor(preview + addition, "comment after link undo in small Quick Edit")
    selected(ui, "field log")
    print("At 430 pt, the link sheet used the detached file's directory. Source and Undo preserved the comment.",
          flush=True)
    ui.run("resize", ui.path(window), "620", "480")
    ui.press("pin-editor")
    ui.wait("restored native level", lambda _: level() == normal)
    ui.run("close-window", ui.path(window))
    ui.wait("return on red close", lambda nodes: "dock-editor" not in nodes and "markdown-editor" in nodes)
    ui.wait_editor(preview + addition, "comment after red close")
    selected(ui, "field log")
    wait_page(ui)
    require(note.read_bytes() == original, "Moving or closing the pop-out wrote to disk.")
    ui.save_exact(note, original + addition.encode(), "comment below unmodified capture")
    print("Pinned writing, 430pt controls, Undo, red close, original PDF page and exact comment bytes passed.", flush=True)

    other = "Reading checklist.md"
    file = vault / other
    body = file.read_bytes()
    ui.press(f"select-tab-{other}")
    ui.active_note(other)
    ui.press("pop-out-editor")
    ui.path("dock-editor")
    ui.run("focus", ui.path("markdown-editor"))
    ui.run("key", "down", "command")
    ui.run("type", "Keep both drafts.")
    draft = body + b"Keep both drafts."
    ui.wait_editor(draft.decode(), "an independent draft for the conflict test")
    ui.run("press-menu", "Window", "FolioWeft")
    ui.press("open-vault-graph")
    ui.path("graph-scope")
    ui.run("press-menu", "Window", "Quick Edit")
    ui.verify_vault()
    external = b"# Edited outside FolioWeft\n"
    require(file.is_file() and not file.is_symlink() and file.read_bytes() == body, "Unexpected test file.")
    file.write_bytes(external)
    ui.press("quick-edit-save")
    ui.wait("the rejected-save alert", lambda _: "changed on disk. Reload the file or save the draft as a copy." in ui.last_tree)
    ui.press("action-button-1")
    ui.wait("the conflict in the reader", lambda nodes:
            "editor-conflict" in nodes and "graph-scope" not in nodes and "dock-editor" not in nodes)
    ui.wait_editor(draft.decode(), "the detached draft on return")
    capture(ui, snapshot, "conflict")
    ui.press("save-editor-copy")
    ui.active_note("Reading checklist (copy).md")
    require((vault / "Reading checklist (copy).md").read_bytes() == draft, "The copy lost text.")
    require(file.read_bytes() == external, "The conflicting write replaced the other file.")
    print("A detached conflict returned from the graph to the right tab. Both files preserved.", flush=True)
