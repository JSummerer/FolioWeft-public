"""Advanced formatting in the process-verified workspace runner."""

from editor_checks import choose_open_entry, enabled, require, selected, show_tools, tap
from writing_checks import JOURNAL, capture, drag_selection, example, journal_preview, wait_selection


def select(ui, phrase, caret=False):
    ui.run("activate")
    area = ui.path("markdown-editor")
    ui.run("focus", area)
    ui.run("caret-before" if caret else "select-text", area, phrase)
    if not caret:
        wait_selection(ui, phrase)


def exercise(ui, vault, snapshot, restart, compact):
    note = vault / JOURNAL
    source = example(JOURNAL).decode("utf-8")
    initial = journal_preview(source)
    paint(ui, snapshot, initial)
    callouts(ui, snapshot, initial)
    tables(ui, snapshot, initial)
    headings_and_links(ui, snapshot, source, initial)
    require(note.read_bytes() == source.encode(), "Advanced controls wrote to disk.")
    saved = preferences_and_save(ui, snapshot, restart, note, source)
    quick_edit(ui, snapshot, compact, journal_preview(saved))
    protected_split(ui, snapshot)
    switch_toolbar(ui, False)
    require(note.read_bytes() == saved.encode(), "Unexpected journal change after the explicit save.")


def is_advanced(nodes):
    return 'description="Advanced Formatting"' in nodes.get("format-bar", ("", ""))[1]


def switch_toolbar(ui, advanced):
    tap(ui, "format-more")
    choose_open_entry(ui, "Advanced Toolbar")
    ui.wait("toolbar mode", lambda nodes: "format-more" in nodes and is_advanced(nodes) == advanced)


def expand(ui, snapshot, initial, advanced):
    ui.wait_editor(initial, "journal as originally written")
    if advanced:
        switch_toolbar(ui, False)
    select(ui, "first ten minutes")
    ui.wait_value("format-bold", "On", "Bold sample on the Standard bar")
    capture(ui, snapshot, "standard")
    original_frame = ui.editor_viewport()
    switch_toolbar(ui, True)
    selected(ui, "first ten minutes")
    ui.wait_editor(initial, "Advanced mode leaves the note untouched")
    require("editor-dirty" not in ui.last_tree, "Opening Advanced changed the draft.")
    frame = ui.editor_viewport()
    require(frame[1] == original_frame[1] + 35, "Expected exactly one more row.")
    print("Standard viewport", original_frame, "Advanced viewport", frame,
          "toolbar", ui.frame("format-bar"), flush=True)
    capture(ui, snapshot, "advanced")
    return frame


def toolbar(ui, vault, snapshot):
    """One process at normal window sizes. Leave the starting mode intact."""
    source = example(JOURNAL)
    initial = journal_preview(source.decode("utf-8"))
    nodes = ui.wait("format toggle", lambda nodes: "toggle-format-bar" in nodes)
    hidden = "format-bar" not in nodes
    original = is_advanced(show_tools(ui))
    try:
        expand(ui, snapshot, initial, original)
        styles_and_windows(ui, snapshot, initial)
        require((vault / JOURNAL).read_bytes() == source, "Changing the toolbar wrote to the journal.")
    finally:
        # A named delivery can already have preferences. CFFIXED_USER_HOME
        # alone doesn't isolate them on all versions of macOS.
        if not ui.interrupted_by:
            nodes = ui.wait("format bar", lambda nodes: "format-bar" in nodes)
            if is_advanced(nodes) != original:
                switch_toolbar(ui, original)
            if hidden:
                tap(ui, "toggle-format-bar")
                ui.wait("hidden once more", lambda nodes: "format-bar" not in nodes)
    print("More, style picker, stable selection, Quick Edit and protected PDF passed.", flush=True)


def styles_and_windows(ui, snapshot, initial):
    # One accessibility snapshot checks real centers, including a stored preset.
    pairs = [("undo", "bullet"), ("redo", "number"), ("painter", "task"),
             ("bold", "link"), ("italic", "wiki-link"), ("code", "fence")]
    nodes = ui.wait("matching columns", lambda nodes: "format-fence" in nodes)

    def center(name):
        x, _, width, _ = ui.frame("format-" + name, nodes=nodes)
        return x + width / 2

    for upper, lower in pairs:
        require(abs(center(upper) - center(lower)) <= 1, f"{upper} and {lower} did not align.")
    print("Column centers", [center(upper) for upper, _ in pairs], flush=True)
    select(ui, "Bring the small tripod.")
    ui.wait_value("format-style", "Body Text", "the current body style")
    before = ui.frame("format-bold", nodes=nodes)
    tap(ui, "format-h2")
    ui.wait_editor(initial.replace("Bring", "## Bring"), "one-click heading")
    ui.wait_value("format-style", "Heading 2", "the current heading level")
    require(before == ui.frame("format-bold"), "Changing style moved the next group.")
    tap(ui, "format-style")
    choose_open_entry(ui, "Body Text")
    ui.wait_editor(initial, "back to body text through the style menu")
    ui.wait("clean after returning to body text", lambda nodes: "editor-dirty" not in nodes)
    tap(ui, "pop-out-editor")
    ui.path("dock-editor")
    ui.path("format-painter")
    capture(ui, snapshot, "quick", "dock-editor")
    print("Quick Edit", ui.frame("quick-edit"), "toolbar", ui.frame("format-bar"), flush=True)
    tap(ui, "dock-editor")
    ui.wait("back in the tab", lambda nodes: "dock-editor" not in nodes and "format-painter" in nodes)
    protected_split(ui, snapshot)


def paint(ui, snapshot, initial):
    frame = expand(ui, snapshot, initial, is_advanced(show_tools(ui)))
    tap(ui, "format-painter")
    ui.path("paint-prompt")
    capture(ui, snapshot, "paint")
    require(ui.editor_viewport() == frame, "Paint prompt moved the document.")
    drag_selection(ui, "returning tide", snapshot)
    bold = initial.replace("returning tide", "**returning tide**")
    ui.wait_editor(bold, "one-shot Bold on the destination")
    ui.wait("painter finished", lambda nodes: "paint-prompt" not in nodes)
    tap(ui, "format-undo")
    ui.wait_editor(initial, "single undo for the painted style")
    tap(ui, "format-redo")
    ui.wait_editor(bold, "toolbar redo")
    tap(ui, "format-undo")
    ui.wait_editor(initial, "original after undo")
    select(ui, "first ten minutes")
    ui.run("press-menu", "Format", "Format Painter")
    ui.path("paint-prompt")
    select(ui, "returning tide")
    ui.wait_editor(initial, "moving selection alone never paints text")
    ui.wait("paint ready", lambda nodes: "paint-apply" in nodes and
            ui.run("get", nodes["paint-apply"][0], "enabled").strip() == "1")
    ui.run("press-menu", "Format", "Apply Copied Formatting")
    ui.wait_editor(bold, "explicitly painting a keyboard selection")
    tap(ui, "format-undo")
    ui.wait_editor(initial, "undo for keyboard painting")
    print("Paint by drag, selection, menu, single Undo and Redo passed.", flush=True)


def callouts(ui, snapshot, initial):
    select(ui, "Bring the small tripod.")
    tap(ui, "format-callout")
    choose_open_entry(ui, "Tip")
    tip = initial.replace("Bring", "> [!tip] Bring")
    ui.wait_editor(tip, "new tip")
    capture(ui, snapshot, "tip")
    tap(ui, "format-callout")
    choose_open_entry(ui, "Warning")
    ui.wait_editor(tip.replace("[!tip]", "[!warning]"), "changed callout type")
    tap(ui, "format-undo")
    ui.wait_editor(tip, "return from Warning to Tip")
    tap(ui, "format-undo")
    ui.wait_editor(initial, "return to paragraph")
    print("Callout type selection and undo passed.", flush=True)


def tables(ui, snapshot, initial):
    select(ui, "Bring the small tripod.", caret=True)
    tap(ui, "format-table")
    ui.path("table-size-3-2")
    capture(ui, snapshot, "picker", "table-apply")
    ui.run("key", "escape")
    ui.wait("table picker cancelled", lambda nodes: "table-size-3-2" not in nodes)
    ui.wait_editor(initial, "Escape did not touch the text")
    tap(ui, "format-table")
    ui.path("table-apply")
    ui.press("table-size-3-2")
    table = "\n\n| Column 1 | Column 2 | Column 3 |\n| --- | --- | --- |" + 2 * "\n|   |   |   |"
    ui.wait_editor(initial.replace("tripod.", "tripod." + table), "3 by 2 table")
    wait_selection(ui, "Column 1")
    capture(ui, snapshot, "table")
    ui.run("key", "tab")
    wait_selection(ui, "Column 2")
    ui.run("key", "tab", "shift")
    try:
        wait_selection(ui, "Column 1")
    except RuntimeError:
        print("After Shift-Tab", repr(ui.run("get", ui.path("markdown-editor"), "selected-text")[:100]), flush=True)
        capture(ui, snapshot, "backtab-miss")
        raise
    ui.run("type", "Location")
    ui.run("key", "tab")
    wait_selection(ui, "Column 2")
    ui.run("type", "Time")
    ui.run("key", "tab")
    wait_selection(ui, "Column 3")
    ui.run("type", "Water level")
    ui.run("key", "tab")
    ui.run("type", "East bank")
    filled = (table.replace("Column 1", "Location").replace("Column 2", "Time")
              .replace("Column 3", "Water level").replace("|   |", "| East bank  |", 1))
    ui.wait_editor(initial.replace("tripod.", "tripod." + filled), "Tab reached the first empty cell")
    ui.wait_value("format-table-cell", "A2", "first body cell")
    capture(ui, snapshot, "filled")
    tap(ui, "format-table-cell")
    choose_open_entry(ui, "C   Water level")
    ui.wait_value("format-table-cell", "C2", "same row, new column")
    tap(ui, "format-table-cell")
    choose_open_entry(ui, "Go to Column Header")
    ui.wait_value("format-table-cell", "C1", "header of the edited column")
    ui.wait_editor(initial.replace("tripod.", "tripod." + filled), "navigation never edits the table")
    for old, new in (("East bank", ""), ("Water level", "Column 3"), ("Time", "Column 2"), ("Location", "Column 1")):
        tap(ui, "format-undo")
        filled = filled.replace(old, new)
        ui.wait_editor(initial.replace("tripod.", "tripod." + filled), f"Undo the full replacement of {old}")
    require(filled == table, "Undo failed to restore the inserted table.")
    tap(ui, "format-undo")
    ui.wait_editor(initial, "Undo for the whole table")
    tap(ui, "format-table")
    ui.path("table-apply")
    ui.run("key", "left")
    ui.run("key", "down")
    ui.wait("keyboard table dimensions", lambda nodes: "2 columns, 3 rows plus a header" in nodes.get("table-dimensions", ("", ""))[1])
    ui.run("key", "return")
    table = "\n\n| Column 1 | Column 2 |\n| --- | --- |" + 3 * "\n|   |   |"
    ui.wait_editor(initial.replace("tripod.", "tripod." + table), "two columns and three rows from keyboard")
    tap(ui, "format-undo")
    ui.wait_editor(initial, "keyboard table undo")
    print("Table insertion, Tab and Shift-Tab, editing cells, selection and undo passed.", flush=True)


def headings_and_links(ui, snapshot, source, initial):
    select(ui, "Bring the small tripod.")
    tap(ui, "format-h2")
    ui.wait_editor(initial.replace("Bring", "## Bring"), "Heading 2 shortcut")
    ui.set_editor_mode("Source", "source-mode")
    ui.wait_editor(source.replace("Bring", "## Bring"), "Heading 2 in source")
    tap(ui, "format-undo")
    ui.wait_editor(source, "Undo after switching mode")
    select(ui, "returning tide")
    tap(ui, "format-wiki-link")
    ui.wait_value("link-label", "returning tide", "selected label in the wikilink sheet")
    ui.run("focus", ui.path("link-vault-search"))
    ui.run("type", "Field log")
    ui.press("link-target-Field log.md")
    ui.wait_value("link-destination", "./Field log.md", "root-relative wiki path")
    capture(ui, snapshot, "wiki", "link-label")
    ui.press("link-apply")
    ui.wait_editor(source.replace("returning tide", "[[./Field log.md|returning tide]]"), "Source wikilink")
    ui.set_editor_mode("Live Preview", "live-preview-mode")
    ui.wait_editor(initial, "wikilink renders only the original label")
    select(ui, "returning tide")
    ui.wait_value("format-wiki-link", "On", "Edit Wikilink for an existing alias")
    tap(ui, "format-wiki-link")
    ui.wait_value("link-destination", "./Field log.md", "reopen the existing wikilink without nesting another")
    ui.run("key", "escape")
    ui.wait("no wikilink sheet", lambda nodes: "link-apply" not in nodes)
    tap(ui, "format-undo")
    ui.wait_editor(initial, "Undo from Preview")
    require("editor-dirty" not in ui.last_tree, "Undo failed to restore the saved draft.")
    print("Heading shortcuts and a vault wikilink survived both mode changes and Undo.", flush=True)


def preferences_and_save(ui, snapshot, restart, note, source):
    ui.run("press-menu", "Format", "Customize Formatting Bar…")
    ui.path("settings-restore")
    capture(ui, snapshot, "settings", "settings-restore")
    ui.run("activate")
    ui.run("move-tool", ui.path("settings-advanced-italic"), ui.path("settings-advanced-undo"))
    ui.wait("Italic before Undo in the Text row", lambda nodes: "settings-advanced-italic" in nodes and
            ui.frame("settings-advanced-italic")[1] < ui.frame("settings-advanced-undo")[1])
    capture(ui, snapshot, "reordered", "settings-restore")
    ui.press("settings-advanced-bold")
    ui.run("key", "w", "command")
    ui.wait("just Bold hidden", lambda nodes: "settings-restore" not in nodes and "format-painter" in nodes
            and "format-bold" not in nodes and "format-italic" in nodes)
    switch_toolbar(ui, False)
    ui.wait("Standard retains Bold", lambda nodes: "format-undo" not in nodes and "format-bold" in nodes)
    tap(ui, "toggle-format-bar")
    ui.wait("formatting bar hidden", lambda nodes: "format-bar" not in nodes)
    ui.run("press-menu", "Format", "Advanced Toolbar")
    ui.wait("advanced preference", lambda nodes: "format-undo" in nodes and "format-bold" not in nodes)
    select(ui, "returning tide")
    tap(ui, "format-italic")
    source = source.replace("returning tide", "*returning tide*")
    initial = journal_preview(source)
    ui.wait_editor(initial, "formatting using the reordered Italic control")
    ui.save_exact(note, source.encode(), "explicit save of exact Markdown with all hidden destinations")
    restart()
    ui.wait_editor(initial, "reopen the saved, formatted journal")
    ui.wait("Advanced restored on relaunch", lambda nodes: "format-undo" in nodes and "format-bold" not in nodes)
    require(ui.frame("format-italic")[0] < ui.frame("format-undo")[0],
            "Reordering was not restored after relaunch.")
    ui.run("press-menu", "Format", "Customize Formatting Bar…")
    ui.press("settings-hide-all")
    ui.run("key", "w", "command")
    ui.wait("all advanced tools in More", lambda nodes: "settings-restore" not in nodes and
            "format-undo" not in nodes and "format-more" in nodes and "format-bold" not in nodes)
    select(ui, "Bring the small tripod.", caret=True)
    tap(ui, "format-more")
    choose_open_entry(ui, "Insert Table…")
    ui.path("table-apply")
    ui.run("key", "escape")
    ui.wait("closed popover from More", lambda nodes: "table-apply" not in nodes)
    ui.wait_editor(initial, "no changes from the hidden Table control")
    ui.run("press-menu", "Format", "Customize Formatting Bar…")
    ui.press("settings-restore")
    ui.run("key", "w", "command")
    ui.wait("advanced defaults back", lambda nodes: "settings-restore" not in nodes and "format-bold" in nodes)
    print("Separate layouts and Advanced after relaunch passed.", flush=True)
    return source


def quick_edit(ui, snapshot, compact, initial):
    select(ui, "first ten minutes")
    tap(ui, "pop-out-editor")
    ui.path("dock-editor")
    width, height = (430, 340) if compact else (620, 480)
    ui.run("resize", ui.path("quick-edit"), str(width), str(height))
    ui.wait("Quick Edit size", lambda nodes: f"{width}.0x{height}.0" in nodes.get("quick-edit", ("", ""))[1])
    capture(ui, snapshot, "quick", "dock-editor")
    print("Quick Edit", ui.frame("quick-edit"), "toolbar", ui.frame("format-bar"), flush=True)
    tap(ui, "format-painter")
    ui.path("paint-prompt")
    ui.run("key", "escape")
    ui.wait("no painter in Quick Edit", lambda nodes: "paint-prompt" not in nodes)
    tap(ui, "format-bold")
    ui.wait_editor(initial.replace("**", ""), "Toggle Bold in Quick Edit")
    tap(ui, "format-undo")
    ui.wait_editor(initial, "Undo in Quick Edit")
    if compact:
        select(ui, "Bring the small tripod.", caret=True)
        tap(ui, "format-table")
        ui.path("table-apply")
        capture(ui, snapshot, "compact-picker", "table-apply")
        ui.run("key", "escape")
        ui.wait("closed popover in Quick Edit", lambda nodes: "table-apply" not in nodes)
        ui.wait_editor(initial, "Escape did not touch the text in Quick Edit")
        tap(ui, "format-table")
        ui.press("table-size-8-8")
        wide = "\n\n| " + " | ".join(f"Column {i}" for i in range(1, 9)) + " |"
        wide += "\n|" + " --- |" * 8 + ("\n|" + "   |" * 8) * 8
        ui.wait_editor(initial.replace("tripod.", "tripod." + wide), "maximum grid in the smallest window")
        wait_selection(ui, "Column 1")
        ui.wait_value("format-table-cell", "A1", "first heading of a wide table")
        ui.run("key", "tab")
        wait_selection(ui, "Column 2")
        tap(ui, "format-table-cell")
        choose_open_entry(ui, "Go to Last Row")
        ui.wait_value("format-table-cell", "B9", "last row of the second column")
        capture(ui, snapshot, "compact-table", "dock-editor")
        tap(ui, "format-table-cell")
        choose_open_entry(ui, "Go to Column Header")
        wait_selection(ui, "Column 2")
        tap(ui, "format-undo")
        ui.wait_editor(initial, "one Undo removed the full grid in Quick Edit")
        ui.run("resize", ui.path("quick-edit"), "620", "480")
    tap(ui, "dock-editor")
    ui.wait("reader owns note again", lambda nodes: "dock-editor" not in nodes and "format-more" in nodes)


def protected_split(ui, snapshot):
    ui.open_from_files("Inbox/The sampling window.md")
    ui.wait("PDF on page 2", lambda nodes: "2 of 2" in nodes.get("page-number", ("", ""))[1])
    select(ui, "Field Reading Notes, p. 2")
    ui.path("format-explanation")
    for identifier in ("format-painter", "format-bold", "format-wiki-link", "format-callout", "format-table"):
        if f'identifier="{identifier}"' in ui.last_tree:
            require(not enabled(ui, identifier), f"{identifier} allowed inside a saved passage.")
    capture(ui, snapshot, "split")
    print("Protected split", ui.editor_viewport(), "toolbar", ui.frame("format-bar"), flush=True)
