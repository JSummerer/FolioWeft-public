"""Native editing journeys for the process-scoped workspace runner."""

import time


def start(ui, compact, initial="Reading checklist.md", anchor="Keep the page number"):
    ui.active_note(initial)
    ui.run("activate")
    size_reader(ui, compact)
    ui.run("click-text", ui.path("markdown-editor"), anchor)
    print(ui.run("workspace").strip(), flush=True)


def size_reader(ui, compact):
    width, height = ("1024", "700") if compact else ("1420", "900")
    if ui.frame("reader")[2:] != (int(width), int(height)):
        if ui.use_built_in and not compact:
            # macOS clamps AXSize at the current display edge before AXMove.
            ui.run("center-built-in", ui.path("reader"), width, height)
        ui.run("resize", ui.path("reader"), width, height)
        ui.wait("reader size", lambda nodes: f"{width}.0x{height}.0" in nodes.get("reader", ("", ""))[1])
    if ui.use_built_in:
        ui.run("center-built-in", ui.path("reader"))


def click(ui, name, *, nodes=None):
    x, y, width, height = ui.frame(name, nodes=nodes)
    ui.run("click", str(x + width / 2), str(y + height / 2))


def tap(ui, identifier):
    ui.run("activate")
    nodes = ui.wait(f"{identifier} ready", lambda nodes:
                    identifier in nodes and ui.run("get", nodes[identifier][0], "enabled").strip() == "1")
    if "quick-edit" in nodes:
        # The detached window can overlap the reader. A coordinate there
        # would not uniquely identify one PID-owned window.
        ui.press(identifier)
    else:
        click(ui, identifier, nodes=nodes)


def choose(ui, name, title):
    click(ui, name)
    choose_open_entry(ui, title)


def choose_open_entry(ui, title):
    ui.wait(f"{title} in the open menu", lambda _: f'title="{title}"' in ui.last_tree)
    entry = next(line for line in ui.last_tree.splitlines() if f'title="{title}"' in line)
    ui.run("press", entry.split()[0])


def layout(ui, vault, snapshot):
    """Run on both the original delivery and the editor under review."""
    nodes = ui.wait("editor", lambda nodes: "markdown-editor" in nodes)
    if "toggle-format-bar" in nodes and "format-bar" not in nodes:
        click(ui, "toggle-format-bar")
        ui.path("format-bar")
    for name, path, anchor in (
        ("alone", "Reading checklist.md", "Keep the page number"),
        ("split", "Inbox/The sampling window.md", "Might fit my methods"),
    ):
        if name == "split":
            ui.open_from_files(path)
            ui.wait("PDF on page 2", lambda nodes: "2 of 2" in nodes.get("page-number", ("", ""))[1])
        original = (vault / path).read_bytes()
        preview = ui.editor_value()
        for mode, text in (("live", preview), ("source", original.decode("utf-8"))):
            if mode == "source":
                ui.set_editor_mode("Source", "source-mode")
            ui.wait_editor(text, f"{name} {mode}")
            ui.type_before(anchor, "Check. ")
            ui.wait_editor(text.replace(anchor, "Check. " + anchor, 1), f"{name} {mode} typing")
            ui.run("key", "z", "command")
            ui.wait_editor(text, f"{name} {mode} undo")
            ui.wait("clean state", lambda nodes: "editor-dirty" not in nodes)
            print(f"{name} {mode} editor {ui.frame('markdown-editor')}, typing and undo passed.", flush=True)
            if snapshot:
                time.sleep(0.25)
                snapshot(ui, f"{name}-{mode}.png", "markdown-editor")
        if (vault / path).read_bytes() != original:
            raise RuntimeError(f"Editing and undo changed {path} on disk.")


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def selected(ui, value):
    actual = ui.run("get", ui.path("markdown-editor"), "selected-text").removesuffix("\n")
    require(actual == value, f"Expected selection {value!r}, found {actual!r}")


def enabled(ui, name):
    return ui.run("get", ui.path(name), "enabled").strip() == "1"


def formatting(ui, vault, snapshot, save_copy):
    note = vault / "Reading checklist.md"
    original = note.read_bytes().decode("utf-8")
    ui.wait_editor(original, "original note")
    if "toggle-format-bar" not in ui.last_tree:
        raise RuntimeError("The reviewed delivery has no Format toggle.")
    if 'identifier="format-bar"' not in ui.last_tree:
        click(ui, "toggle-format-bar")
    ui.path("format-bold")
    before = ui.frame("markdown-editor")
    phrase = "page number"
    ui.run("drag-text", ui.path("markdown-editor"), phrase)
    selected(ui, phrase)
    require(before == ui.frame("markdown-editor"), "The selection moved the editor.")
    require(enabled(ui, "format-bold"), "Bold is unavailable for ordinary text.")
    click(ui, "format-bold")
    bold = original.replace(phrase, "**page number**")
    ui.wait_editor(bold, "pointer-applied bold")
    selected(ui, phrase)
    ui.path("editor-dirty")
    require(ui.run("get", ui.path("markdown-editor"), "focused").strip() == "1", "Bold lost keyboard focus.")
    if snapshot:
        snapshot(ui, "selected.png", "markdown-editor")
    ui.run("key", "right")
    ui.run("type", "s")
    ui.wait_editor(bold.replace("number**", "numbers**"), "continued bold typing")
    ui.run("key", "z", "command")
    ui.wait_editor(bold, "undo typing independently")
    ui.set_editor_mode("Source", "source-mode")
    ui.run("key", "z", "command")
    ui.wait_editor(original, "one undo across a mode change")
    ui.wait("clean after Undo", lambda nodes: "editor-dirty" not in nodes)
    selected(ui, phrase)
    ui.run("key", "z", "command", "shift")
    ui.wait_editor(bold, "redo in Source")
    ui.run("key", "z", "command")
    ui.wait_editor(original, "second undo")
    selected(ui, phrase)
    print("Mouse drag, Bold, continued typing and independent Undo/Redo through Source passed.", flush=True)

    ui.run("press-menu", "Format", "Strikethrough")
    ui.wait_editor(original.replace(phrase, "~~page number~~"), "native Format menu")
    ui.run("key", "z", "command")
    ui.wait_editor(original, "undo menu action")
    print("Bar shortcut", ui.run("shortcut", "Format", "Hide Formatting Bar").strip(), flush=True)
    ui.run("press-menu", "Format", "Hide Formatting Bar")
    ui.wait("hidden formatting row", lambda nodes: "format-bar" not in nodes)
    ui.run("key", "i", "command", "shift")
    italic = original.replace(phrase, "*page number*")
    ui.wait_editor(italic, "italic shortcut with the row hidden")
    ui.run("key", "b", "command")
    both = original.replace(phrase, "***page number***")
    ui.wait_editor(both, "combined formatting by keyboard")
    ui.run("key", "b", "command")
    ui.wait_editor(italic, "toggle nested bold")
    ui.run("key", "i", "command", "shift")
    ui.wait_editor(original, "toggle italic")
    require(original.encode() == note.read_bytes(), "Formatting caused a save.")
    ui.run("key", "t", "command", "shift")
    ui.path("format-bar")
    print("Native menu and keyboard-only nested formatting with the row hidden passed.", flush=True)

    # A true keyboard selection from the insertion point, with no AX selection setter.
    ui.run("key", "up", "command")
    ui.run("key", "right", "command", "shift")
    selected(ui, "# Reading checklist")
    ui.run("key", "2", "command", "option")
    heading = original.replace("# Reading checklist", "## Reading checklist")
    ui.wait_editor(heading, "heading shortcut")
    ui.run("key", "0", "command", "option")
    ui.wait_editor(original.removeprefix("# "), "return to paragraph")
    ui.run("key", "z", "command")
    ui.run("key", "z", "command")
    ui.wait_editor(original, "original heading")
    ui.run("key", "down", "command")
    ui.run("key", "9", "command", "shift")
    ui.wait_editor(original + "- [ ] ", "empty task")
    ui.run("type", "Check")
    ui.run("key", "return")
    ui.wait_editor(original + "- [ ] Check\n- [ ] ", "task continuation")
    ui.run("key", "return")
    tasks = original + "- [ ] Check\n"
    ui.wait_editor(tasks, "empty task ends list")
    ui.run("key", "z", "command")
    ui.wait_editor(tasks + "- [ ] ", "one undo restores empty item")
    ui.run("key", "z", "command", "shift")
    ui.wait_editor(tasks, "redo empty item exit")
    print("Keyboard selection, heading, paragraph, task continuation, exit and history passed.", flush=True)

    ui.set_editor_mode("Live Preview", "live-preview-mode")
    ui.run("select-text", ui.path("markdown-editor"), phrase)
    click(ui, "format-link")
    ui.wait_value("link-label", phrase, "the current selection in the link sheet")
    ui.run("focus", ui.path("link-destination"))
    ui.run("key", "b", "command")
    ui.run("key", "e", "option", "command")
    ui.run("key", "f", "option", "command")
    ui.run("type", "Projects/Talk/Opening%20outline.md#Intro")
    ui.wait_value("link-destination", "Projects/Talk/Opening%20outline.md#Intro", "an explicit path and heading")
    click(ui, "link-apply")
    ui.wait("closed link sheet", lambda nodes: "link-apply" not in nodes)
    ui.wait_editor(tasks, "unchanged visible link alias")
    selected(ui, "")
    ui.run("type", "s")
    ui.wait_editor(tasks.replace(phrase, phrase + "s"), "caret after the inserted alias")
    ui.run("key", "z", "command")
    ui.wait_editor(tasks, "link remains after undoing typing")
    ui.run("key", "z", "command")
    selected(ui, phrase)
    ui.run("key", "z", "command", "shift")
    ui.set_editor_mode("Source", "source-mode")
    linked = tasks.replace(phrase, "[page number](Projects/Talk/Opening%20outline.md#Intro)")
    ui.wait_editor(linked, "Source link, including the fragment, after Redo")
    ui.set_editor_mode("Live Preview", "live-preview-mode")
    ui.run("select-text", ui.path("markdown-editor"), phrase)
    ui.run("key", "k", "command", "shift")
    ui.wait_value("link-destination", "Projects/Talk/Opening%20outline.md#Intro", "editing the existing destination")
    ui.run("focus", ui.path("link-label"))
    ui.run("key", "a", "command")
    ui.run("type", "reference")
    if snapshot:
        snapshot(ui, "link.png", "link-label")
    ui.press("link-apply")
    reviewed = tasks.replace(phrase, "reference")
    ui.wait_editor(reviewed, "edited label")
    ui.wait("focus restored after editing a link", lambda nodes: "link-apply" not in nodes
            and ui.run("get", nodes["markdown-editor"][0], "focused").strip() == "1")
    require(ui.run("shortcut", "File", "Save Note").strip() == "S", "Save lost its shortcut.")
    ui.run("key", "s", "command")
    expected = linked.replace("[page number]", "[reference]").encode()
    ui.wait("saved Markdown with the exact path", lambda nodes: "editor-dirty" not in nodes
            and note.read_bytes() == expected)
    print("Link sheet, focus isolation, same-label caret, undo, redo, edit and exact Save passed.", flush=True)

    ui.run("select-text", ui.path("markdown-editor"), "anything")
    ui.run("key", "b", "command")
    dirty = reviewed.replace("anything", "**anything**")
    ui.wait_editor(dirty, "formatted unsaved draft")
    require(ui.run("shortcut", "Vault", "Search Vault").strip() == "F", "Search lost its shortcut.")
    ui.run("key", "f", "command")
    ui.run("focus", ui.path("search-field"))
    ui.run("key", "b", "command")
    ui.run("key", "e", "option", "command")
    ui.run("key", "f", "option", "command")
    ui.run("type", "query")
    ui.wait_value("search-field", "query", "Search retains the keyboard")
    ui.run("key", "escape")
    ui.wait_editor(dirty, "Search did not format the draft")
    require(ui.run("shortcut", "File", "Quick Capture…").strip() == "K", "Quick Capture lost its shortcut.")
    ui.run("key", "k", "command")
    ui.path("quick-capture-text")
    ui.run("key", "b", "command")
    ui.press("cancel-quick-capture")
    ui.wait_editor(dirty, "Quick Capture did not format the draft")
    ui.press("open-vault-graph")
    ui.path("graph-scope")
    ui.run("key", "b", "command")
    ui.press("select-tab-Reading checklist.md")
    ui.wait_editor(dirty, "graph did not format the hidden note")
    outline = "Projects/Talk/Opening outline.md"
    ui.open_from_files(outline)
    ui.set_editor_mode("Source", "source-mode")
    other = (vault / outline).read_bytes().decode("utf-8")
    ui.wait_editor(other, "second tab")
    ui.run("key", "down", "command")
    ui.run("type", "Separate")
    ui.run("select-text", ui.path("markdown-editor"), "Separate")
    ui.run("key", "i", "command", "shift")
    ui.wait_editor(other + "*Separate*", "second tab formatting")
    ui.press("select-tab-Reading checklist.md")
    ui.wait_editor(dirty, "first draft intact")
    ui.run("key", "z", "command")
    ui.wait_editor(reviewed, "first tab's independent Undo")
    ui.press(f"select-tab-{outline}")
    ui.wait_editor(other + "*Separate*", "independent second draft")
    ui.run("key", "z", "command")
    ui.wait_editor(other + "Separate", "second tab's independent Undo")
    ui.press("select-tab-Reading checklist.md")
    ui.run("key", "z", "command", "shift")
    ui.wait_editor(dirty, "first tab's independent Redo")
    require((vault / outline).read_bytes() == other.encode() and note.read_bytes() == expected,
            "Changing tabs saved a draft.")
    print("Search, Quick Capture, graph, two unsaved tabs and independent Undo and Redo passed.", flush=True)
    save_copy(ui, vault, note.name, dirty, expected.replace(b"anything", b"**anything**"))


def show_tools(ui):
    nodes = ui.wait("format toggle", lambda nodes: "toggle-format-bar" in nodes)
    if "format-bar" not in nodes:
        click(ui, "toggle-format-bar", nodes=nodes)
    return ui.wait("format-more", lambda tree: "format-more" in tree)


def passage(ui, vault, snapshot, restart, wait_page):
    path = "Inbox/The sampling window.md"
    citation = "Field Reading Notes, p. 2"
    note = vault / path
    original = note.read_bytes()
    protected = {file: (vault / file).read_bytes() for file in (
        ".folioweft/activity.jsonl", "Sources/Field Reading Notes.pdf", ".folioweft/sources.json")}
    show_tools(ui)
    ui.open_from_files(path)
    wait_page(ui, 2)
    ui.path("format-more")
    preview = ui.editor_value()
    ui.run("focus", ui.path("markdown-editor"))
    ui.run("select-text", ui.path("markdown-editor"), citation)
    ui.path("format-explanation")
    explanation = ui.run("get", ui.path("format-explanation"), "description")
    require("saved passage" in explanation, "The protected citation lacks an accessible explanation.")
    require(not enabled(ui, "format-bold"), "A standalone PDF page link offered Bold.")
    ui.run("key", "b", "command")
    ui.wait_editor(preview, "citation left intact")
    ui.run("key", "down", "command")
    ui.run("key", "return")
    ui.run("type", "Use this idea later")
    ui.wait_editor(preview + "\nUse this idea later", "a separate passage comment")
    show_tools(ui)
    ui.run("select-text", ui.path("markdown-editor"), "this idea")
    click(ui, "toggle-format-bar")
    ui.wait("hidden tools beside the PDF", lambda nodes: "format-bar" not in nodes)
    click(ui, "toggle-format-bar")
    ui.path("format-more")
    selected(ui, "this idea")
    if 'identifier="format-task"' not in ui.last_tree:
        choose(ui, "format-more", "Task List")
        ui.wait_editor(preview + "\n- [ ] Use this idea later", "compact overflow task")
        ui.run("key", "z", "command")
        ui.wait_editor(preview + "\nUse this idea later", "undo compact task")
    # A recreated toolbar can appear in the AX tree before the foreground
    # editor has published the selection's command states.
    ui.run("activate")
    ui.wait("comment formatting to be ready", lambda nodes:
            "format-bold" in nodes and ui.run("get", nodes["format-bold"][0], "enabled").strip() == "1")
    selected(ui, "this idea")
    click(ui, "format-bold")
    addition = "\nUse **this idea** later"
    try:
        ui.wait_editor(preview + addition, "bold comment beside PDF")
    except RuntimeError:
        if snapshot:
            snapshot(ui, "missed-bold.png", "markdown-editor")
        print("Bold click diagnostics: editor focused",
              ui.run("get", ui.path("markdown-editor"), "focused").strip(),
              "selected", repr(ui.run("get", ui.path("markdown-editor"), "selected-text").removesuffix("\n")),
              "button enabled", enabled(ui, "format-bold"), flush=True)
        raise
    selected(ui, "this idea")
    print("Editor beside PDF", ui.frame("markdown-editor"), "bar", ui.frame("format-bar"), flush=True)
    if snapshot:
        snapshot(ui, "passage.png", "markdown-editor")
    tabs_x, _, tabs_width, _ = ui.frame("note-tabs")
    close_x, _, close_width, _ = ui.frame("close-note")
    require(tabs_x <= close_x and close_x + close_width <= tabs_x + tabs_width,
            f"The dirty tab's close button ({close_x}…{close_x + close_width}) "
            f"is outside the tab strip ({tabs_x}…{tabs_x + tabs_width}).")
    ui.press("note-properties-toggle")
    ui.run("focus", ui.path("note-property-value-review_status"))
    ui.run("key", "b", "command")
    ui.run("key", "e", "option", "command")
    ui.run("key", "f", "option", "command")
    require(ui.run("get", ui.path("note-property-value-review_status"), "focused").strip() == "1",
            "The editor took the keyboard from Properties.")
    ui.wait_editor(preview + addition, "formatting refused in Properties")
    ui.edit_property("review_status", "pending", "checked")
    ui.run("key", "z", "command")
    ui.wait_value("note-property-value-review_status", "pending", "undo property")
    ui.wait_editor(preview + addition, "format and property edits separate")
    ui.press("note-properties-toggle")
    ui.set_editor_mode("Source", "source-mode")
    expected = original + addition.encode()
    ui.wait_editor(expected.decode(), "exact source with front matter and citation")
    ui.run("focus", ui.path("markdown-editor"))
    ui.run("key", "z", "command")
    ui.wait_editor(original.decode() + addition.replace("**", ""), "formatted body undo in Source")
    ui.run("key", "z", "command", "shift")
    ui.wait_editor(expected.decode(), "formatted body redo in Source")
    require(note.read_bytes() == original, "Editing the passage forced a save.")
    ui.save_exact(note, expected, "exact Markdown before index rebuild")
    print("Protected page, separate comment, Properties, undo through Source and Save passed.", flush=True)

    restart()
    require((vault / ".folioweft/index.sqlite3").is_file(), "Relaunch did not rebuild the index.")
    ui.open_from_files(path)
    ui.wait_editor(preview + addition, "the reopened formatted comment")
    wait_page(ui, 2)
    for route in ["breadcrumb", "inline"]:
        ui.press("previous-page")
        wait_page(ui, 1)
        ui.press("close-pdf")
        ui.wait("closed PDF", lambda nodes: "close-pdf" not in nodes)
        if route == "breadcrumb":
            click(ui, "open-cited-page")
        else:
            ui.click_citation(citation)
        wait_page(ui, 2)
    if snapshot:
        snapshot(ui, "after-rebuild.png", "markdown-editor")
    ui.press("open-note-details")
    ui.path("open-local-graph")
    if snapshot:
        snapshot(ui, "connections.png", "markdown-editor")
    ui.press("open-local-graph")
    ui.path("graph-scope")
    ui.press("select-tab-" + path)
    ui.wait_editor(preview + addition, "reopened formatted passage after graph navigation")
    ui.set_editor_mode("Source", "source-mode")
    ui.wait_editor(expected.decode(), "same source after rebuild and navigation")
    require(note.read_bytes() == expected, "Saved passage bytes changed during navigation.")
    for file, contents in protected.items():
        require((vault / file).read_bytes() == contents, f"Unexpected changes to {file}.")
    print("After relaunch and SQLite rebuild, breadcrumb and inline clicks returned page 2. "
          "Passage, history, source catalog and PDF bytes verified.", flush=True)


def settings(ui, snapshot, restart):
    def open_settings():
        ui.run("press-menu", "Format", "Customize Formatting Bar…")
        ui.path("settings-restore")

    def close_settings():
        ui.run("key", "w", "command")
        ui.wait("Settings closed", lambda nodes: "settings-restore" not in nodes and "markdown-editor" in nodes)

    show_tools(ui)
    open_settings()
    ui.press("settings-restore")
    ui.press("settings-hide-all")
    close_settings()
    ui.wait("all tools hidden with a usable overflow", lambda nodes:
            "format-more" in nodes and "format-style" not in nodes and "format-bold" not in nodes)
    ui.run("focus", ui.path("markdown-editor"))
    ui.run("select-text", ui.path("markdown-editor"), "page number")
    original = ui.editor_value()
    ui.run("press-menu", "Format", "Bold")
    ui.wait_editor(original.replace("page number", "**page number**"), "format when all tools hidden")
    ui.run("key", "z", "command")
    ui.wait_editor(original, "original after menu Undo")
    choose(ui, "format-more", "Italic")
    ui.wait_editor(original.replace("page number", "*page number*"), "all-hidden overflow formatting")
    ui.run("key", "z", "command")
    ui.wait_editor(original, "original after overflow Undo")
    open_settings()
    ui.press("settings-format-bold")
    if snapshot:
        snapshot(ui, "settings.png", "settings-restore")
    close_settings()
    ui.wait("just Bold", lambda nodes: "format-bold" in nodes and "format-italic" not in nodes)
    ui.run("focus", ui.path("markdown-editor"))
    ui.run("key", "t", "command", "shift")
    ui.wait("row hidden", lambda nodes: "format-bar" not in nodes)
    restart()
    ui.wait("hidden preference after relaunch", lambda nodes:
            "toggle-format-bar" in nodes and "format-bar" not in nodes)
    click(ui, "toggle-format-bar")
    ui.wait("custom selection after relaunch", lambda nodes:
            "format-bold" in nodes and "format-more" in nodes and "format-italic" not in nodes)
    if snapshot:
        snapshot(ui, "custom.png", "markdown-editor")
    open_settings()
    ui.press("settings-restore")
    close_settings()
    ui.wait("default tools restored", lambda nodes: "format-italic" in nodes and "format-link" in nodes)
    print("All hidden, Format menu, custom buttons and hidden row after relaunch, Restore Defaults passed.", flush=True)


def add_long_note(vault):
    text = "".join(f"Check {i} against [this entry](Reading%20checklist.md#item-{i}) before citing it.\n"
                   for i in range(1, 601))
    (vault / "Writing.md").write_text(text + "Final observation", encoding="utf-8")


def long_note(ui, vault, snapshot):
    show_tools(ui)
    note = vault / "Writing.md"
    original = note.read_bytes()
    ui.open_from_files("Writing.md")
    body = ui.editor_value()
    require(body.count("this entry") == 600 and "#item-" not in body, "Expected 600 projected aliases.")
    ui.run("focus", ui.path("markdown-editor"))
    ui.run("key", "down", "command")
    ui.run("key", "left", "command", "shift")
    anchor = "Final observation"

    def anchor_y(label):
        bounds = ui.run("text-bounds", ui.path("markdown-editor"), anchor)
        _, y, _, height = map(float, bounds.split())
        _, top, _, bar_height = ui.frame("format-bar")
        require(y > top + bar_height, "The end of the note disappeared under the toolbar.")
        print(f"{label} visible at y={y:.1f}…{y + height:.1f} pt.", flush=True)
        return y

    selected(ui, anchor)
    anchor_y("Selection")
    click(ui, "format-bold")
    draft = body.replace(anchor, "**Final observation**")
    ui.wait_editor(draft, "a formatted final line after 600 links")
    selected(ui, anchor)
    ui.run("key", "right")
    ui.run("type", "s")
    ui.wait_editor(draft.replace("observation**", "observations**"), "continued typing after 600 links")
    ui.run("key", "z", "command")
    ui.wait_editor(draft, "independent typing undo near end")
    before_graph = anchor_y("Undo")
    if snapshot:
        snapshot(ui, "long.png", "markdown-editor")
    ui.press("open-vault-graph")
    ui.path("graph-scope")
    ui.press("select-tab-Writing.md")
    ui.wait_editor(draft, "formatted long note on return")
    require(abs(before_graph - anchor_y("Graph return")) < 2, "Graph navigation moved the scroll position.")
    ui.set_editor_mode("Source", "source-mode")
    ui.wait_editor(original.decode().replace(anchor, "**Final observation**"), "raw long note")
    anchor_y("Source")
    ui.set_editor_mode("Live Preview", "live-preview-mode")
    ui.wait_editor(draft, "return to long preview")
    anchor_y("Live Preview")
    ui.run("key", "z", "command")
    ui.wait_editor(body, "long-note Undo")
    selected(ui, anchor)
    ui.run("key", "z", "command", "shift")
    ui.wait_editor(draft, "long-note Redo")
    ui.save_exact(note, original.replace(anchor.encode(), b"**Final observation**"), "exact long note")
    print(f"Long note with 600 links, {len(original)} bytes. End edit, graph, mode switches, Undo/Redo and Save passed.",
          flush=True)


def tools(ui, vault, snapshot):
    show_tools(ui)
    note = vault / "Reading checklist.md"
    initial = note.read_bytes().decode("utf-8")
    ui.run("focus", ui.path("markdown-editor"))
    for action, label, keys in [("bold", "Bold", "⌘B"), ("italic", "Italic", "⇧⌘I"),
                                ("link", "Insert Link…", "⇧⌘K")]:
        path = ui.path("format-" + action)
        require(ui.run("get", path, "description").strip() == label, f"Missing accessible label for {action}.")
        require(keys in ui.run("get", path, "help"), f"Missing shortcut hint for {action}.")
    ui.run("select-text", ui.path("markdown-editor"), "Reading checklist")
    ui.run("press-menu", "Format", "Paragraph Style", "Heading 2")
    ui.wait_editor(initial.replace("# Reading checklist", "## Reading checklist"), "Format → Paragraph Style")
    ui.run("key", "z", "command")
    ui.wait_editor(initial, "undo heading")
    ui.run("select-text", ui.path("markdown-editor"), "page number")
    click(ui, "format-link")
    ui.path("link-apply")
    ui.run("focus", ui.path("link-vault-search"))
    ui.run("type", "outline")
    ui.path("link-target-Projects/Talk/Opening outline.md")
    if snapshot:
        time.sleep(0.5)
        snapshot(ui, "picker.png", "link-vault-search")
    click(ui, "link-target-Projects/Talk/Opening outline.md")
    ui.wait_value("link-destination", "Projects/Talk/Opening%20outline.md", "percent-encoded relative vault path")
    click(ui, "link-apply")
    ui.wait("closed picker", lambda nodes: "link-apply" not in nodes)
    ui.wait_editor(initial, "same visible label")
    ui.run("key", "up", "command")
    ui.run("right-click-text", ui.path("markdown-editor"), "page number")
    choose_open_entry(ui, "Edit Link…")
    ui.wait_value("link-destination", "Projects/Talk/Opening%20outline.md", "right-clicked alias")
    ui.run("key", "escape")
    ui.wait("cancelled link sheet", lambda nodes: "link-apply" not in nodes)
    ui.set_editor_mode("Source", "source-mode")
    ui.wait_editor(initial.replace("page number", "[page number](Projects/Talk/Opening%20outline.md)"),
                   "raw picker link with its portable destination")
    ui.run("select-text", ui.path("markdown-editor"), "outline.md")
    ui.set_editor_mode("Live Preview", "live-preview-mode")
    ui.wait_editor(initial, "partial destination hidden in Preview")
    selected(ui, "")
    ui.set_editor_mode("Source", "source-mode")
    selected(ui, "outline.md")
    ui.run("key", "z", "command")
    ui.wait_editor(initial, "picker Undo")
    ui.set_editor_mode("Live Preview", "live-preview-mode")
    ui.run("focus", ui.path("markdown-editor"))
    ui.run("select-text", ui.path("markdown-editor"), "Keep the page number")
    choose(ui, "format-more", "Code Block")
    line = "Keep the page number with anything I might want to quote. Read the neighboring"
    ui.wait_editor(initial.replace(line, "```\n" + line + "\n```"), "code block from overflow")
    selected(ui, "Keep the page number")
    choose(ui, "format-more", "Code Block")
    ui.wait_editor(initial, "remove exact fences from overflow")
    choose(ui, "format-style", "Heading 3")
    ui.wait_editor(initial.replace(line, "### " + line), "heading from style menu")
    ui.run("key", "z", "command")
    ui.wait_editor(initial, "undo style command")
    ui.run("key", "l", "command", "shift")
    ui.wait_editor(initial.replace(line, "> " + line), "quote shortcut")
    click(ui, "format-quote")
    ui.wait_editor(initial, "toggle quote")
    ui.run("key", "8", "command", "shift")
    ui.wait_editor(initial.replace(line, "- " + line), "bullet shortcut")
    choose(ui, "format-more", "Indent")
    ui.wait_editor(initial.replace(line, "  - " + line), "indent list")
    choose(ui, "format-more", "Outdent")
    ui.wait_editor(initial.replace(line, "- " + line), "outdent list")
    click(ui, "format-bullet")
    ui.wait_editor(initial, "toggle bullet")
    ui.run("select-text", ui.path("markdown-editor"), "page number")
    ui.run("right-click-text", ui.path("markdown-editor"), "page number")
    choose_open_entry(ui, "Inline Code")
    ui.wait_editor(initial.replace("page number", "`page number`"), "right-click Format submenu")
    ui.run("key", "z", "command")
    ui.wait_editor(initial, "undo context menu")
    ui.run("select-text", ui.path("markdown-editor"), "page number")
    click(ui, "format-bold")
    ui.wait_value("format-bold", "On", "Bold selected")
    ui.run("select-text", ui.path("markdown-editor"), "Keep the **page number**")
    ui.wait_value("format-bold", "Mixed", "mixed Bold")
    if snapshot:
        snapshot(ui, "mixed.png", "markdown-editor")
    click(ui, "format-bold")
    ui.wait_editor(initial.replace("Keep the page number", "**Keep the page number**"), "complete mixed range")
    ui.wait_value("format-bold", "On", "uniform Bold")
    click(ui, "format-clear")
    ui.wait_editor(initial, "Clear Formatting")
    ui.run("key", "down", "command")
    choose(ui, "format-more", "Insert Divider")
    ui.wait_editor(initial + "***\n\n", "divider on its own line")
    ui.run("key", "z", "command")
    ui.wait_editor(initial, "undo divider")
    ui.run("key", "b", "command")
    ui.run("type", "One")
    ui.run("key", "return")
    ui.wait_editor(initial + "**One**\n", "Return after caret formatting")
    ui.run("key", "7", "command", "shift")
    ui.run("type", "Two")
    ui.run("key", "return")
    ui.wait_editor(initial + "**One**\n1. Two\n2. ", "numbered list continuation")
    ui.run("key", "return")
    ui.wait_editor(initial + "**One**\n1. Two\n", "end numbered list")
    require(ui.run("shortcut", "File", "Add PDF…").strip() == "I", "Add PDF lost its shortcut.")
    require(note.read_bytes() == initial.encode(), "A menu or picker operation caused a save.")
    print("File picker, partial destination, overflow, style, menus, mixed states, Clear, caret and lists passed.",
          flush=True)

def window(ui, vault, snapshot):
    show_tools(ui)
    note = vault / "Reading checklist.md"
    other = vault / "Projects/Talk/Opening outline.md"
    original = note.read_bytes().decode()
    other_disk = other.read_bytes()
    ui.run("select-text", ui.path("markdown-editor"), "page number")
    click(ui, "format-bold")
    bold = original.replace("page number", "**page number**")
    ui.wait_editor(bold, "a change before detaching")
    click(ui, "pop-out-editor")
    ui.path("dock-editor")
    print(ui.run("workspace").strip(), flush=True)
    if snapshot:
        time.sleep(0.35)
        snapshot(ui, "quick.png", "dock-editor")
    ui.wait_editor(bold, "the same draft outside the reader")
    selected(ui, "page number")
    ui.wait("one editor after moving", lambda _: ui.last_tree.count('identifier="markdown-editor"') == 1)
    ui.run("key", "z", "command")
    ui.wait_editor(original, "original tab undo in Quick Edit")
    ui.run("key", "z", "command", "shift")
    ui.wait_editor(bold, "original tab redo in Quick Edit")
    ui.run("key", "m", "command", "shift")
    highlighted = bold.replace("page number", "==page number==")
    ui.wait_editor(highlighted, "a shortcut in Quick Edit")
    ui.run("key", "z", "command")
    ui.wait_editor(bold, "Undo highlight")
    print("Moving the live editor preserved selection, draft, Undo, Redo and shortcut routing.", flush=True)

    def focus_window(name):
        ui.run("activate")
        ui.run("press-menu", "Window", "FolioWeft" if name == "reader" else "Quick Edit")
        top = ui.path(name).split("/")[0]
        def find():
            for path, line in ui.subtree(top):
                if 'identifier="markdown-editor"' in line:
                    return path
            return None
        ui.wait(f"visible editor in {name}", lambda _: find() is not None)
        target = find()
        ui.run("focus", target)
        ui.wait(f"first responder in {name}", lambda _: ui.run("get", find(), "focused").strip() == "1")
        return find()

    ui.run("press-menu", "Window", "FolioWeft")
    ui.open_from_files("Projects/Talk/Opening outline.md")
    path = focus_window("reader")
    ui.run("key", "down", "command")
    ui.run("type", "Main draft")
    ui.wait("two visible editors with distinct drafts", lambda _: ui.last_tree.count('identifier="markdown-editor"') == 2
            and "Main draft" in ui.run("get", path, "value"))
    path = focus_window("quick-edit")
    require(ui.run("get", path, "value").removesuffix("\n") == bold, "Main editing changed the pop-out's draft.")
    ui.run("key", "down", "command")
    ui.run("type", "Quick draft")
    saved = bold + "Quick draft"
    ui.wait("the detached draft before checking its menus",
            lambda _: ui.run("get", path, "value").removesuffix("\n") == saved
            and ui.run("get", path, "focused").strip() == "1")
    require(ui.run("shortcut", "File", "Save Note").strip() == "S", "Quick Edit lost its Save shortcut.")
    require(ui.run("shortcut", "Format", "Bold").strip() == "B", "Quick Edit lost its Bold shortcut.")
    ui.run("key", "s", "command")
    ui.wait("saving only the detached note", lambda _: note.read_bytes() == saved.encode())
    require(other.read_bytes() == other_disk, "The quick editor saved a different tab.")
    ui.run("type", " more")
    ui.run("key", "z", "command")
    ui.wait("undo stops at the last save", lambda _: ui.run("get", path, "value").removesuffix("\n") == saved)
    ui.run("key", "z", "command", "shift")
    ui.wait("redo after save", lambda _: ui.run("get", path, "value").removesuffix("\n") == saved + " more")
    ui.run("key", "w", "command")
    ui.wait("closing the quick window returns the draft", lambda nodes: "dock-editor" not in nodes)
    ui.active_note("Projects/Talk/Opening outline.md")
    require(ui.editor_value().endswith("Main draft"), "Docking changed the other draft.")
    require(other.read_bytes() == other_disk, "Docking forced a save.")
    ui.press("select-tab-Reading checklist.md")
    ui.wait_editor(saved + " more", "unsaved work after docking")
    ui.run("focus", ui.path("markdown-editor"))
    ui.run("key", "z", "command")
    ui.wait_editor(saved, "undo after docking")
    ui.wait("saved state after undo", lambda nodes: "editor-dirty" not in nodes)
    print("Saving the detached tab left the foreground draft and disk alone. Save boundary, Cmd-W and reattached Undo passed.", flush=True)
