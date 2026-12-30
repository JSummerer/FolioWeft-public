#!/usr/bin/env python3
"""Exercise the native workspace against a disposable example or synthetic fixture."""

import argparse
import ctypes
import fcntl
import hashlib
import json
import os
import plistlib
from pathlib import Path
import re
import shutil
import signal
import sqlite3
import stat
import subprocess
import sys
import tempfile
import time
from types import SimpleNamespace

import graph_checks
import editor_checks
import toolbar_checks
import writing_checks


NODE = re.compile(r'^\s*(\d+(?:/\d+)*) .*\bidentifier="([^"]+)"')
NODE_PATH = re.compile(r"^\s*(\d+(?:/\d+)*) ")
FRAME = re.compile(r"frame=\(([-.\d]+),([-.\d]+) ([.\d]+)x([.\d]+)\)")
CAPTURE = "Inbox/The sampling window.md"
SOURCE = "Sources/Field Reading Notes.pdf"
FIELD_NOTE = "Survey observations.md"
SPEAKER_NOTE = "Speaker notes.md"
SPEAKER_TEXT = ("# Speaker notes\n\nSee [[Reading checklist]] for the talk.\n\n"
                "For the talk, compare [[Projects/Talk/Opening outline|the outline]] with [[Reading checklist]].\n")
REVIEW_STATUS = "review_status: pending  # Updated after reading"


def check(condition, message):
    if not condition:
        raise RuntimeError(message)


def find_launched_app(command, *, required=True):
    pattern = "^" + re.escape(" ".join(command)) + "$"
    deadline = time.monotonic() + 8
    while True:
        result = subprocess.run(["/usr/bin/pgrep", "-f", pattern], capture_output=True, text=True, timeout=5)
        if result.returncode == 0:
            matches = result.stdout.split()
            check(len(matches) == 1, "More than one app matched the disposable vault launch.")
            return SimpleNamespace(pid=int(matches[0]))
        if result.returncode != 1:
            result.check_returncode()
        if time.monotonic() >= deadline:
            check(not required, "LaunchServices did not start FolioWeft with the expected vault arguments.")
            return None
        time.sleep(0.1)


class Workspace:
    def __init__(self, process, driver, command, marker):
        self.process = process
        self.driver = driver
        self.command = command
        self.marker = marker
        self.last_tree = ""
        self.saw_window = False
        self.background = False
        self.tree_command = "tree"
        self.wait_timeout = 8
        self.interrupted_by = None

    def handle_interrupt(self, signum, _frame):
        if self.interrupted_by is None:
            self.interrupted_by = signum

    def check_interrupt(self):
        if self.interrupted_by is not None:
            raise KeyboardInterrupt

    def verify_vault(self):
        check(
            self.marker.resolve(strict=True) == self.marker
            and stat.S_ISREG(self.marker.lstat().st_mode),
            f"The disposable marker is missing or unsafe: {self.marker}",
        )

    def verify_process(self, allow_exit=False):
        self.verify_vault()
        pid = str(self.process.pid)
        running = subprocess.run(
            ["/bin/ps", "-ww", "-p", pid, "-o", "pid=", "-o", "command="],
            capture_output=True, text=True, timeout=5,
        )
        if allow_exit and running.returncode == 1 and not (running.stdout.strip() or running.stderr.strip()):
            return False
        running.check_returncode()
        check(
            running.stdout.strip().split(maxsplit=1) == [pid, " ".join(self.command)],
            f"FolioWeft PID {pid} has unexpected launch arguments.",
        )

        # proc_pidpath checks the running executable independently of its displayed arguments.
        proc_pidpath = ctypes.CDLL("/usr/lib/libproc.dylib").proc_pidpath
        proc_pidpath.argtypes = (ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32)
        proc_pidpath.restype = ctypes.c_int
        path = ctypes.create_string_buffer(4096)
        length = proc_pidpath(self.process.pid, path, len(path))
        if allow_exit and length <= 0 and not pid_exists(self.process.pid):
            return False
        check(length > 0 and os.fsdecode(path.value) == self.command[0],
              f"FolioWeft PID {pid} has an unexpected executable.")
        return True

    def stop(self):
        for termination in (signal.SIGTERM, signal.SIGKILL):
            if not self.verify_process(allow_exit=True):
                return
            try:
                os.kill(self.process.pid, termination)
            except ProcessLookupError:
                return

            deadline = time.monotonic() + 5
            while time.monotonic() < deadline and pid_exists(self.process.pid):
                time.sleep(0.1)
        check(not self.verify_process(allow_exit=True), f"FolioWeft PID {self.process.pid} did not exit.")

    def run(self, *args):
        self.check_interrupt()
        self.verify_process()
        pid = str(self.process.pid)
        result = subprocess.run(
            [self.driver, pid, self.command[0], *args],
            check=False, capture_output=True, text=True, timeout=15,
        )
        self.check_interrupt()
        check(result.returncode == 0, f"AX {args[0]} failed: {result.stderr.strip()}")
        return result.stdout

    def wait(self, description, matches, timeout=None, *, interval=0.1):
        if timeout is None:
            timeout = self.wait_timeout
        deadline = time.monotonic() + timeout
        while True:
            self.last_tree = self.run(self.tree_command, "20")
            if 'role="AXWindow"' in self.last_tree:
                self.saw_window = True
            elif not self.background and self.saw_window and "FolioWeft exposes no AX windows." in self.last_tree:
                self.run("activate")
            nodes = {}
            for line in self.last_tree.splitlines():
                if match := NODE.search(line):
                    path, identifier = match.groups()
                    nodes[identifier] = (path, line)
                elif 'role="AXPage"' in line:
                    nodes.setdefault("pdf-page", (line.split()[0], line))
            if matches(nodes):
                return nodes
            check(time.monotonic() < deadline, f"Timed out waiting for {description}.")
            time.sleep(interval)

    def path(self, identifier):
        return self.wait(identifier, lambda nodes: identifier in nodes)[identifier][0]

    def frame(self, identifier, *, nodes=None):
        if nodes is None:
            nodes = self.wait(identifier, lambda tree: identifier in tree)
        return element_frame(nodes[identifier])

    def editor_viewport(self):
        # A long text area's own frame starts far above the visible window.
        parent = self.path("markdown-editor").rsplit("/", 1)[0]
        for path, line in self.subtree(parent):
            if path == parent and 'role="AXScrollArea"' in line:
                return element_frame((path, line))
        raise RuntimeError("The Markdown editor exposes no scroll area.")

    def press(self, identifier):
        # A popover or hint can move a different control into the same path.
        # Retry only failures that the driver reports before dispatching AXPress.
        for attempt in range(2):
            path = self.path(identifier)
            try:
                self.run("press", path, identifier)
                return
            except RuntimeError as error:
                stale = (f"AX press failed: AX path {path} {reason}. Read the current tree."
                         for reason in ("was not found", "changed identity"))
                if attempt or str(error) not in stale:
                    raise RuntimeError(f"Couldn’t press {identifier}: {error}") from error
                print(f"Looking up {identifier} again after its AX path changed.", flush=True)

    def editor_value(self):
        return self.run("get", self.path("markdown-editor"), "value").removesuffix("\n")

    def click_citation(self, label):
        # AXFocused can remain true for the editor of an inactive application.
        # Give AppKit a foreground click after the PDF pane has closed.
        self.run("activate")
        self.run("click-text", self.path("markdown-editor"), label)

    def wait_editor(self, expected, description):
        self.wait_value("markdown-editor", expected, description)

    def wait_value(self, identifier, expected, description):
        nodes = self.wait(description, lambda nodes:
                          identifier in nodes
                          and self.run("get", nodes[identifier][0], "value").removesuffix("\n") == expected)
        return nodes[identifier][0]

    def edit_property(self, key, initial, replacement):
        identifier = f"note-property-value-{key}"
        path = self.wait_value(identifier, initial, f"the initial {key} value")
        self.run("focus", path)
        self.run("key", "a", "command")
        self.run("type", replacement)
        path = self.wait_value(identifier, replacement, f"the edited {key} value")
        check(self.run("get", path, "focused").strip() == "1", f"The {key} field lost focus while typing.")

    def add_property(self, name):
        self.add_named_value("add-note-property", "new-note-property-name", "confirm-add-note-property", name)

    def add_tag(self, tag):
        self.add_named_value("add-note-tag", "new-note-tag", "confirm-add-note-tag", tag)

    def add_named_value(self, button, field, confirm, value):
        self.press(button)
        self.run("focus", self.path(field))
        self.run("type", value)
        self.wait_value(field, value, f"the typed {value!r} in the add control")
        self.press(confirm)
        self.wait("the add control to close", lambda nodes: field not in nodes)

    def save_exact(self, note, expected, description):
        self.press("save-note")
        self.wait(description, lambda nodes: "editor-dirty" not in nodes and note.read_bytes() == expected)

    def type_before(self, anchor, text):
        path = self.path("markdown-editor")
        self.run("focus", path)
        self.run("caret-before", path, anchor)
        self.run("type", text)

    def subtree(self, path):
        for line in self.last_tree.splitlines():
            match = NODE_PATH.match(line)
            if match and (match[1] == path or match[1].startswith(f"{path}/")):
                yield match[1], line

    def library_rows(self, path):
        for child, line in self.subtree(path):
            if (match := NODE.search(line)) and match[2].startswith("open-") and 'role="AXButton"' in line:
                yield match[2], (child, line)

    def set_editor_mode(self, label, identifier):
        self.press_segment("note-editing-mode", label, identifier)

    def press_segment(self, control, label, identifier=None):
        nodes = self.wait(control, lambda nodes: control in nodes)
        if identifier in nodes:
            self.run("press", nodes[identifier][0])
            return
        for path, line in self.subtree(nodes[control][0]):
            if any(f'{attribute}="{label}"' in line for attribute in ("title", "description", "value")):
                self.run("press", path)
                return
        raise RuntimeError(f"The {control} control does not expose a {label!r} segment.")

    def wait_on(self, identifier, value):
        self.wait(identifier, lambda nodes: identifier in nodes
                and self.run("get", nodes[identifier][0], "value").strip() == str(value)
                and self.run("get", nodes[identifier][0], "enabled").strip() == "1")

    def report_missing(self, path, expected, paragraph=0):
        self.press("history-report")
        field = self.path("history-filter")
        self.run("focus", field)
        self.run("set-text", field, path)
        self.wait_value("history-filter", path, "filtering by the saved path")
        self.press(f"history-target-{path}")
        self.press(f"report-passage-{paragraph}")
        self.wait(expected, lambda nodes: "history-diagnosis" in nodes and expected in self.last_tree)

    def open_from_files(self, path):
        """Use the same file route in the sidebar and the compact drawer."""
        nodes = self.wait("the workspace", lambda tree: "show-files" in tree)
        reveal = "vault-file-tree" not in nodes
        if reveal:
            self.press("show-files")
        for folder in reversed(Path(path).parents):
            if folder == Path("."):
                continue
            identifier = f"folder-{folder}"
            nodes = self.wait(str(folder), lambda tree: identifier in tree)
            if "Collapsed" in nodes[identifier][1]:
                self.press(identifier)
        if reveal:
            # Opening the note dismisses the compact drawer, removing the
            # AX button during its own press. Click the visible row like a reader.
            editor_checks.click(self, f"open-{path}")
        else:
            self.press(f"open-{path}")
        self.active_note(path)

    def active_note(self, path):
        self.wait(path, lambda nodes: path in nodes.get("active-note-path", ("", ""))[1])


def pid_exists(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


def element_frame(node):
    frame = FRAME.search(node[1])
    check(frame is not None, f"No frame available for {node[1].strip()}")
    return tuple(map(float, frame.groups()))


def horizontal_span(node):
    x, _, width, _ = element_frame(node)
    return x, x + width


def exercise(ui, vault):
    checklist = "Reading checklist.md"
    outline = "Projects/Talk/Opening outline.md"
    original = (vault / checklist).read_text(encoding="utf-8")
    outline_bytes = (vault / outline).read_bytes()
    anchor = "Keep the page number"
    draft = "Verify the saved Markdown draft. "
    edited = original.replace(anchor, draft + anchor, 1)

    ui.wait("the file tree, tabs and default Live Preview editor", lambda nodes: {
        "vault-file-tree", "note-tabs", "markdown-editor", "note-editing-mode",
    }.issubset(nodes))
    print(ui.run("workspace").strip(), flush=True)
    ui.run("activate")
    ui.active_note(checklist)
    preview = ui.editor_value()
    check("Reading checklist" in preview and anchor in preview, "Live Preview did not show the root note.")
    edited_preview = preview.replace(anchor, draft + anchor, 1)
    ui.type_before(anchor, draft)
    ui.wait_editor(edited_preview, "the full draft at the chosen insertion point in Live Preview")
    ui.path("editor-dirty")

    ui.press("folder-Projects")
    ui.press("folder-Projects/Talk")
    ui.press(f"open-{outline}")
    ui.active_note(outline)
    outline_preview = ui.editor_value()
    check("Opening outline" in outline_preview and "recognizable observation" in outline_preview,
          "The ordinary note and its link label did not open in Live Preview.")
    check("../../Inbox/" not in outline_preview, "Live Preview exposed the ordinary link destination.")
    nodes = ui.wait("Add property on a plain note", lambda nodes: "add-note-property" in nodes)
    check('role="AXButton"' in nodes["add-note-property"][1], "Add property was not exposed as a button.")
    check("editor-dirty" not in nodes, "Opening an ordinary note added a property draft.")
    check((vault / outline).read_bytes() == outline_bytes, "Opening the ordinary note changed its Markdown.")
    ui.press(f"select-tab-{checklist}")
    ui.active_note(checklist)
    ui.path("editor-dirty")
    check(ui.editor_value() == edited_preview, "Switching tabs lost or changed the draft.")
    check((vault / checklist).read_bytes() == original.encode("utf-8"),
          "Switching tabs saved the draft before the Save command.")
    ui.run("activate")
    ui.run("focus", ui.path("markdown-editor"))
    ui.run("key", "z", "command")
    ui.wait_editor(preview, "Undo to remove this tab's typing after switching away and back")
    ui.run("key", "z", "command", "shift")
    ui.wait_editor(edited_preview, "Redo to restore the complete draft in this tab")
    ui.run("key", "s", "command")
    ui.wait("Command-S to clear the dirty indicator and write the exact draft to disk", lambda nodes:
            "editor-dirty" not in nodes
            and (vault / checklist).read_bytes() == edited.encode("utf-8"))
    check(ui.run("shortcut", "File", "Save Note").strip() == "S", "Save Note has no S key equivalent.")
    print("Default Live Preview, nested tree, tab draft, Undo, Redo and Command-S passed.", flush=True)

    exercise_property_controls(ui, vault, outline, outline_bytes, outline_preview)
    exercise_capture_preview(ui, vault)
    exercise_property_values(ui, vault, checklist)
    exercise_capture_property_controls(ui, vault)

    ui.press("new-note-tab")
    ui.run("focus", ui.path("new-note-name"))
    title = "Workspace check note"
    ui.run("type", title)
    ui.wait("the note name in the creation sheet", lambda nodes:
            title in nodes.get("new-note-name", ("", ""))[1])
    ui.press("create-note")
    created = f"{title}.md"
    ui.active_note(created)
    ui.path(f"open-{created}")
    ui.path(f"select-tab-{created}")
    check((vault / created).read_bytes() == b"", "A new ordinary note should be empty.")
    print("New ordinary note, tab, and vault file passed.", flush=True)
    exercise_external_edit(ui, vault, created)


def create_custom_template(ui, vault, snapshot):
    library = vault / ".folioweft/templates.json"
    with library.open("xb") as file:
        file.write(b'{"version":2,"templates":[]}')
    ui.press("new-note-tab")
    ui.run("focus", ui.path("new-note-name"))
    ui.run("type", "Station log")
    editor_checks.choose(ui, "new-note-folder", "Thesis/Methods")
    ui.path("reload-templates")
    library.rename(library.with_suffix(".unsupported"))
    ui.press("reload-templates")
    ui.press("new-template")
    ui.run("focus", ui.path("template-name"))
    ui.run("type", "Field log")
    ui.run("set-text", ui.path("template-markdown"), "---\ncapture_kind: text\n---\nDo not copy")
    ui.press("template-save")
    ui.path("template-error")
    check(not library.exists(), "A rejected template was persisted.")
    body = ("---\ntags: [shore]\n---\n[Checklist](Reading%20checklist.md)\n\n"
            "## Observation\n\n{{cursor}}\n\n## Follow up\n")
    ui.run("set-text", ui.path("template-markdown"), body)
    ui.wait("corrected template", lambda nodes: "template-error" not in nodes)
    ui.press("template-cancel")
    ui.press("template-keep")
    ui.wait_value("template-markdown", body, "template text retained after Keep Editing")
    if snapshot:
        snapshot(ui, "custom-editor.png", "template-markdown")
    ui.press("template-save")
    ui.wait_value("new-note-name", "Station log", "filename retained after template creation")
    ui.path("template-preview")
    if snapshot:
        snapshot(ui, "custom-preview.png", "new-note-name")
    path = "Thesis/Methods/Station log.md"
    # A change made after preview must be reviewed before it reaches a note.
    body = body.replace("## Observation", "## Field observation")
    external = library.read_bytes().replace(b"## Observation", b"## Field observation")
    library.write_bytes(external)
    ui.press("create-note")
    ui.path("reload-templates")
    check(not (vault / path).exists() and library.read_bytes() == external, "Stale template changed vault files.")
    check(ui.run("get", ui.path("create-note"), "enabled").strip() == "0", "Stale template stayed active.")
    ui.press("reload-templates")
    ui.path("new-template")
    ui.wait_value("new-note-name", "Station log", "filename retained after reloading")
    editor_checks.choose(ui, "new-note-template", "Field log")
    ui.wait("updated template preview", lambda nodes: "template-preview" in nodes and "Field observation" in ui.last_tree)
    ui.press("create-note")
    ui.active_note(path)
    ui.wait("new note ready for typing", lambda nodes: "new-note-name" not in nodes and "markdown-editor" in nodes
            and ui.run("get", nodes["markdown-editor"][0], "focused").strip() == "1")
    ui.run("type", "Low tide")
    ui.path("editor-dirty")
    ui.run("key", "s", "command")
    expected = body.replace("(Reading", "(../../Reading").replace("{{cursor}}", "Low tide").encode()
    ui.wait("typed at template cursor with rebased link", lambda _: (vault / path).read_bytes() == expected)
    return vault / path, expected


def manage_reopened_template(ui, created):
    ui.press("new-note-tab")
    ui.path("new-template")
    editor_checks.choose(ui, "new-note-template", "Field log")
    ui.press("edit-template")
    ui.run("focus", ui.path("template-name"))
    ui.run("key", "a", "command")
    ui.run("type", "Station report")
    ui.wait_value("template-name", "Station report", "changed template name")
    ui.run("set-text", ui.path("template-markdown"), "## Next visit")
    ui.press("template-save")
    ui.wait("renamed and edited template", lambda nodes:
            "Station report" in nodes.get("new-note-template", ("", ""))[1] and "Next visit" in ui.last_tree)
    ui.press("edit-template")
    ui.press("template-delete")
    ui.press("template-confirm")
    ui.wait("blank after deletion", lambda nodes:
            "Blank" in nodes.get("new-note-template", ("", ""))[1] and "edit-template" not in nodes)
    ui.run("key", "escape")
    check(created[0].read_bytes() == created[1], "Changing the template affected an existing note.")
    print("Custom template validation, links, cursor, persistence, editing and deletion passed.", flush=True)


def exercise_optional_tools(ui, vault, snapshot, restart):
    def set_tools(enabled):
        # A previous run may have left either switch off in this test delivery.
        ui.run("press-menu", "Format", "Customize Formatting Bar…")
        ui.press_segment("settings-section", "Optional Tools")
        if snapshot and not enabled:
            snapshot(ui, "tools.png", "settings-search-filters")
        for switch in ("settings-search-filters", "settings-note-templates"):
            if ui.run("get", ui.path(switch), "value").strip() != str(int(enabled)):
                ui.press(switch)
                ui.wait_on(switch, int(enabled))
        # A keyboard shortcut can reach the reader's tab. Close this Settings window directly.
        ui.run("close-window", ui.path("settings-section").split("/", 1)[0])
        ui.wait("Settings closed", lambda nodes: "settings-section" not in nodes)

    set_tools(True)
    created = create_custom_template(ui, vault, snapshot)
    ui.open_from_files(CAPTURE)
    ui.wait("source on page two", lambda nodes: "2 of 2" in nodes.get("page-number", ("", ""))[1])
    ui.press("open-source-passages")
    first, second = (f"pdf-reference-{page}-{FIELD_NOTE}" for page in [1, 2])
    ui.wait("both links in This PDF", lambda nodes: first in nodes and second in nodes)
    ui.press("pdf-scope-page")
    ui.wait("only the second page and its passage", lambda nodes:
            first not in nodes and second in nodes and "Saved passages" in ui.last_tree)
    if snapshot:
        snapshot(ui, "references.png", "source-passages")
    ui.press(second)
    ui.active_note(FIELD_NOTE)
    wait_for_cited_page(ui, 2)
    ui.wait("references closed", lambda nodes: "source-passages" not in nodes)
    ui.press("new-note-tab")
    title = "Tidal survey"
    ui.run("focus", ui.path("new-note-name"))
    ui.run("type", title)
    editor_checks.choose(ui, "new-note-template", "Reading note")
    ui.wait("explicit reference", lambda nodes: "page 2" in nodes.get("new-note-template-detail", ("", ""))[1])
    _, top, _, height = ui.frame("reader")
    _, y, _, button_height = ui.frame("create-note")
    check(top <= y and y + button_height <= top + height, "Create Note fell outside the reader window.")
    if snapshot:
        snapshot(ui, "template.png", "new-note-name")
    ui.press("create-note")
    note = title + ".md"
    ui.active_note(note)
    saved = (vault / note).read_bytes()
    check(saved == b"[Field Reading Notes, p. 2](Sources/Field%20Reading%20Notes.pdf#page=2)\n\n## Notes\n\n",
          "Unexpected Markdown for the reading note.")
    ui.wait("editor ready to type", lambda nodes: "new-note-name" not in nodes and "markdown-editor" in nodes
            and ui.run("get", nodes["markdown-editor"][0], "focused").strip() == "1")
    thought = "Record the interval before comparing samples."
    ui.run("type", thought)
    ui.path("editor-dirty")
    ui.run("key", "s", "command")
    saved += thought.encode()
    ui.wait("typing below Notes with the citation intact", lambda _: (vault / note).read_bytes() == saved)
    ui.press("show-search")
    editor_checks.choose(ui, "search-filter", "Cites a PDF page")
    ui.path("open-" + note)
    ui.press("add-property-filter")
    ui.press("property-name-tags")
    ui.press("property-value-fieldwork")
    ui.wait("tag and citation together", lambda nodes:
            "open-" + FIELD_NOTE in nodes and "open-" + note not in nodes and "open-" + CAPTURE not in nodes)
    ui.press("add-property-filter")
    ui.press("property-name-review_status")
    ui.wait("value picker ready for typing", lambda nodes: "property-value-pending" in nodes
            and ui.run("get", nodes["find-property"][0], "focused").strip() == "1")
    ui.run("type", "rev")
    ui.wait("narrowed property choices", lambda nodes:
            "property-value-reviewed" in nodes and "property-value-pending" not in nodes)
    if snapshot:
        snapshot(ui, "property-picker.png", "find-property")
    ui.run("key", "return")
    ui.wait("two property filters", lambda nodes:
            "remove-filter-review_status-reviewed" in nodes and "open-" + FIELD_NOTE in nodes)
    if snapshot:
        snapshot(ui, "properties.png", "reader")
    ui.run("key", "escape")
    ui.active_note(note)
    ui.run("key", "f", "command")
    ui.wait("all filters retained on reopen", lambda nodes:
            "Cites a PDF page" in nodes.get("search-filter", ("", ""))[1]
            and "remove-filter-review_status-reviewed" in nodes and "remove-filter-tags-fieldwork" in nodes
            and "open-" + FIELD_NOTE in nodes and ui.run("get", nodes["search-field"][0], "focused").strip() == "1")
    ui.run("type", "Tidal")
    ui.wait("property filters and words together", lambda nodes: "No notes match all filters" in ui.last_tree)
    ui.press("remove-filter-review_status-reviewed")
    ui.press("remove-filter-tags-fieldwork")
    ui.wait("filtered result", lambda nodes: "open-" + note in nodes and "open-" + CAPTURE not in nodes)
    if snapshot:
        snapshot(ui, "citations.png", "reader")
    editor_checks.choose(ui, "search-filter", "Saved passages")
    ui.wait("ordinary notes excluded", lambda nodes: "No matches in this filter" in ui.last_tree)
    ui.press("add-property-filter")
    ui.press("property-name-tags")
    ui.press("property-present")
    ui.wait("presence filter and closed picker", lambda nodes:
            "remove-filter-tags-" in nodes and "find-property" not in nodes)
    ui.press("clear-search-filters")
    ui.wait("all filters cleared without losing the text", lambda nodes:
            "clear-search-filters" not in nodes and "open-" + note in nodes
            and "Tidal" in nodes["search-field"][1])
    editor_checks.choose(ui, "search-filter", "Saved passages")
    ui.wait("active filter before disabling the tool", lambda _: "No matches in this filter" in ui.last_tree)
    set_tools(False)
    ui.wait("query retained and filter removed", lambda nodes:
            "search-filter" not in nodes and "add-property-filter" not in nodes
            and "open-" + note in nodes and "Tidal" in nodes["search-field"][1])
    ui.press("close-search")
    ui.active_note(note)
    restart()
    ui.press("show-search")
    ui.path("search-field")
    check("search-filter" not in ui.last_tree, "Disabled filter returned at relaunch.")
    ui.press("close-search")
    ui.press("new-note-tab")
    ui.path("new-note-name")
    check("new-note-template" not in ui.last_tree and "new-template" not in ui.last_tree,
          "Disabled template controls returned at relaunch.")
    ui.run("key", "escape")
    ui.press("show-search")
    ui.run("focus", ui.path("search-field"))
    ui.run("type", "Tidal")
    ui.press("open-" + note)
    ui.active_note(note)
    ui.wait("the saved citation still opens", lambda nodes: "2 of 2" in nodes.get("page-number", ("", ""))[1])
    check((vault / note).read_bytes() == saved, "A setting or relaunch changed the Markdown.")
    set_tools(True)
    ui.press("show-search")
    ui.path("search-filter")
    ui.press("close-search")
    manage_reopened_template(ui, created)
    print("PDF references, reading template, combined filters, live deactivation and relaunch passed.", flush=True)


def exercise_property_controls(ui, vault, path, original, preview):
    note = vault / path
    ui.press(f"select-tab-{path}")
    ui.active_note(path)
    ui.wait_editor(preview, "the plain note before any property edits")
    check(note.read_bytes() == original, "Opening the plain note changed its Markdown.")

    topic = "note-property-value-topic"
    first_tag = "note-property-value-tags-0"
    second_tag = "note-property-value-tags-1"
    ui.add_property("topic")
    ui.wait_value(topic, "", "the first property on the formerly plain note")
    ui.wait("keyboard focus in the new property value", lambda nodes:
            topic in nodes and ui.run("get", nodes[topic][0], "focused").strip() == "1")
    ui.path("editor-dirty")
    ui.run("focus", ui.path("markdown-editor"))
    ui.run("key", "z", "command")
    ui.wait("Undo to remove the first property and its unsaved draft", lambda nodes:
            topic not in nodes and "editor-dirty" not in nodes)
    ui.run("key", "z", "command", "shift")
    ui.wait_value(topic, "", "Redo to restore the first property")
    ui.edit_property("topic", "", "planning")

    ui.press("add-note-property")
    ui.press("add-tags-property")
    ui.add_tag("read")
    ui.wait_value(first_tag, "read", "the first tag")
    ui.add_tag("review")
    ui.wait_value(second_tag, "review", "the second tag")
    ui.wait_editor(preview, "the same Live Preview body after adding properties and tags")
    check(note.read_bytes() == original, "Adding properties and tags wrote before Save.")
    saved = b"---\ntopic: planning\ntags: [read, review]\n---\n" + original
    ui.save_exact(note, saved, "both properties, both tags and the original body saved exactly")

    ui.press("remove-note-tag-0")
    ui.wait_value(first_tag, "review", "the remaining tag after removing read")
    ui.wait("only one tag removal button", lambda nodes: "remove-note-tag-1" not in nodes)
    ui.press("remove-note-tag-0")
    ui.wait("the empty tags list to retain its Add tag control", lambda nodes:
            "add-note-tag" in nodes and "remove-note-tag-0" not in nodes)
    ui.run("focus", ui.path("markdown-editor"))
    ui.run("key", "z", "command")
    ui.wait_value(first_tag, "review", "Undo to restore the last tag")
    ui.run("key", "z", "command")
    ui.wait_value(first_tag, "read", "a second Undo to restore the first tag")
    ui.wait_value(second_tag, "review", "both tags after two Undo commands")
    ui.run("key", "z", "command", "shift")
    ui.wait_value(first_tag, "review", "Redo to remove the first tag independently")
    ui.run("key", "z", "command", "shift")
    ui.wait("Redo to remove the last tag independently", lambda nodes:
            "add-note-tag" in nodes and "remove-note-tag-0" not in nodes)
    check(note.read_bytes() == saved, "Removing tags wrote before Save.")
    without_tags = b"---\ntopic: planning\ntags: []\n---\n" + original
    ui.save_exact(note, without_tags, "the last tag removed from the saved list")

    ui.press("remove-note-property-topic")
    ui.wait("the topic property removed and tags still editable", lambda nodes:
            topic not in nodes and "add-note-tag" in nodes)
    ui.press("remove-note-property-tags")
    ui.wait("both properties removed with Add property still available", lambda nodes:
            topic not in nodes and "add-note-tag" not in nodes and "add-note-property" in nodes)
    ui.wait_editor(preview, "the same Live Preview body after removing properties")
    check(note.read_bytes() == without_tags, "Removing properties wrote before Save.")
    ui.save_exact(note, original, "removing the last property to restore the original plain Markdown file exactly")
    print("First property on a plain note, editable value, tag additions and removals, "
          "independent Undo and Redo, and exact Markdown saves passed.", flush=True)


def wait_for_cited_page(ui, page=2):
    nodes = ui.wait(f"the cited PDF and its page {page}", lambda nodes: {
        "markdown-editor", "pdf-page", "reader-source", "page-number", "close-pdf",
    }.issubset(nodes)
        and "Field Reading Notes" in nodes["reader-source"][1]
        and f"Page {page} of 2" in nodes["page-number"][1])
    editor_x, editor_right = horizontal_span(nodes["markdown-editor"])
    pdf_x, pdf_right = horizontal_span(nodes["pdf-page"])
    check(editor_x < editor_right <= pdf_x < pdf_right, "The editor and PDF were not side by side.")


def exercise_review_safety(ui, vault, launch):
    """Exercise retained Search and filing controls without global keyboard input."""
    path = "Inbox/A recognizable observation.md"
    note = vault / path
    log = vault / ".folioweft/activity.jsonl"
    original, before = note.read_bytes(), log.read_bytes()
    check(original.count(b"#page=1") == 1, "The example needs one page 1 citation.")
    ui.active_note("Reading checklist.md")
    print(ui.run("workspace").strip(), flush=True)
    ui.press("show-search")
    row = f"open-{path}"
    ui.wait("the page 1 result", lambda nodes: "Opens page 1" in nodes.get(row, ("", ""))[1])

    ui.verify_vault()
    edited = original.replace(b"#page=1", b"#page=2")
    note.write_bytes(edited)
    ui.press(row)
    ui.wait("the stale result warning", lambda _: "The notes changed." in ui.last_tree)
    ui.path("search-field")
    check(note.read_bytes() == edited, "Opening a stale result overwrote the external edit.")
    # A background alert may require foreground input to dismiss. Keep the
    # second check independent and reopen the same marked vault instead.
    ui.stop()
    note.write_bytes(original)
    launch()
    ui.active_note("Reading checklist.md")
    if ui.use_built_in:
        ui.run("center-built-in", ui.path("reader"))
    print(ui.run("workspace").strip(), flush=True)
    ui.press("show-search")
    ui.press(row)
    ui.active_note(path)
    wait_for_cited_page(ui, 1)
    print("Search rejected the edited citation and opened the restored result at page 1.", flush=True)

    ui.press("open-note-details")
    ui.path("leave-in-inbox")
    ui.verify_vault()
    duplicate = note.with_name("Copy.md")
    with duplicate.open("xb") as copy:
        copy.write(original)
    ui.press("leave-in-inbox")
    ui.wait("the expired review", lambda _: "filing choices changed" in ui.last_tree
            or "Another note has the same ID" in ui.last_tree)
    check(note.read_bytes() == duplicate.read_bytes() == original and log.read_bytes() == before,
          "An ambiguous filing choice changed the notes or activity log.")
    print("Leave in Inbox rejected a new duplicate before refresh. Both notes and the log stayed intact.", flush=True)


def exercise_local_filing(ui, vault, *, offline, capture):
    path = "Inbox/A recognizable observation.md"
    note = vault / path
    original = note.read_bytes()
    activity = vault / ".folioweft/activity.jsonl"
    before = activity.read_bytes()
    ui.active_note("Reading checklist.md")
    print(ui.run("workspace").strip(), flush=True)
    ui.run("activate")
    ui.press("folder-Inbox")
    ui.press(f"open-{path}")
    ui.active_note(path)
    outcome = "filing-suggestion-issue" if offline else "filing-suggestion"

    # A model reply can arrive in the background. An AX node there does
    # not establish foreground exposure. Reopen a dismissed panel once
    # without selecting the note again or submitting a second request.
    for attempt in range(2):
        ui.run("activate")
        ui.press("open-note-details")
        ui.path("leave-in-inbox")
        nodes = ui.wait("a filing response or dismissal", lambda nodes:
                        "inspect-filing-request" in nodes or "leave-in-inbox" not in nodes, timeout=65)
        if "leave-in-inbox" in nodes:
            ui.run("activate")
            nodes = ui.wait("checking the panel in the foreground", lambda nodes: "open-note-details" in nodes)
        if "leave-in-inbox" in nodes:
            break
        check(attempt == 0, "Connections closed twice before the filing decision.")
        print("Connections closed during filing. Reopening the same review.", flush=True)
    check({outcome, "inspect-filing-request"}.issubset(nodes), "Missing the expected filing outcome or request.")
    check(("filing-suggestion" in nodes) != ("filing-suggestion-issue" in nodes),
          "A failure and advice must never be shown together.")
    if offline:
        check("can’t be reached" in nodes[outcome][1], "Expected the offline notice.")
    shown = nodes[outcome][1].strip()
    print(shown, flush=True)
    if capture:
        window_image(ui, "filing-offline.png" if offline else "filing-advice.png")
    check(note.read_bytes() == original and activity.read_bytes() == before,
          "The suggestion changed the note or recorded a premature decision.")
    ui.press("leave-in-inbox")
    ui.path("left-in-inbox")
    after = activity.read_bytes()
    check(after.startswith(before) and len(after.splitlines()) == len(before.splitlines()) + 1,
          "Expected a single new filing decision.")
    choice = json.loads(after.splitlines()[-1])["event"]["filingChoice"]
    check(choice["suggestionWasShown"] is (not offline)
          and "leftInInbox" in choice["choice"] and note.read_bytes() == original,
          "The synthetic Leave in Inbox choice or suggestion exposure was lost.")
    folder = re.search(r'value="Suggested folder: (.+?)"', shown)
    expected = None if offline else {
        "destination": {"folder": {"_0": folder[1]}} if folder else {"leaveInInbox": {}},
        "modelID": os.environ.get("FOLIOWEFT_LOCAL_MODEL_ID", "").strip() or "folioweft-local"}
    check(choice.get("suggestion") == expected,
          f"The log must keep the suggestion that was shown, {expected}, and has {choice.get('suggestion')}.")
    label = "Offline notice without advice" if offline else "Visible local suggestion"
    print(f"{label}, explicit Leave in Inbox, log and unchanged capture passed.", flush=True)


def exercise_quick_capture(ui, vault):
    checklist = "Reading checklist.md"
    original = (vault / checklist).read_bytes()
    log = vault / ".folioweft/activity.jsonl"
    before = log.read_bytes()
    ui.active_note(checklist)
    print(ui.run("workspace").strip(), flush=True)
    ui.run("activate")
    ui.type_before("Keep the page number", "Unfinished checklist. ")
    ui.path("editor-dirty")
    pending = ui.editor_value()
    ui.run("key", "k", "command")
    ui.path("quick-capture-text")
    print("Invoked Quick Capture with Command-K.", flush=True)
    ui.run("type", "Temporary draft")
    ui.press("cancel-quick-capture")
    ui.press("keep-quick-capture")
    ui.wait("closing discard confirmation", lambda nodes: "keep-quick-capture" not in nodes)
    ui.wait_value("quick-capture-text", "Temporary draft", "retaining a cancelled capture draft")
    ui.press("cancel-quick-capture")
    ui.press("discard-quick-capture")
    ui.wait("closing Quick Capture", lambda nodes: "quick-capture-text" not in nodes)
    check(ui.run("shortcut", "File", "Quick Capture…").strip() == "K", "Quick Capture lacks its K shortcut.")
    check(log.read_bytes() == before, "Discarding a draft wrote activity.")
    ui.press("show-search")
    ui.wait("focus on Search after sheet dismissal", lambda nodes: "search-field" in nodes
            and ui.run("get", nodes["search-field"][0], "focused").strip() == "1")
    ui.run("type", "sampling")
    ui.wait_value("search-field", "sampling", "typing in Search")
    ui.press("clear-search")
    ui.wait_value("search-field", "", "cleared search text")
    ui.press("close-search")
    ui.wait_editor(pending, "the draft untouched by Search")

    ui.press("quick-capture")
    print("Invoked Quick Capture from the ribbon.", flush=True)
    ui.path("quick-capture-text")
    idea = "How should we record the sampling window?"
    url = "https://example.invalid/reading"
    body = idea + "\n" + url
    ui.run("set-text", ui.path("quick-capture-text"), body)
    ui.wait_value("quick-capture-text", body, "multiline text before saving")
    ui.press("save-quick-capture")
    ui.wait("Quick Capture committed", lambda nodes:
            "quick-capture-text" not in nodes and log.read_bytes() != before)
    after = log.read_bytes()
    check(after.startswith(before), "Quick Capture replaced earlier history.")
    events = [json.loads(row)["event"] for row in after[len(before):].splitlines()]
    check(len(events) == 1 and set(events[0]) == {"capture"}, "Text capture enrolled in another workflow.")
    capture = events[0]["capture"]
    path = capture["path"]
    check(path.startswith("Inbox/Capture ") and path.endswith(".md"), "Unexpected capture path.")
    ui.active_note(path)
    saved = (vault / path).read_bytes()
    check(saved == capture["originalMarkdown"].encode("utf-8") and saved.endswith(("\n---\n" + body).encode("utf-8")),
          "Original Markdown or the submitted text changed during capture.")
    check(b"capture_kind: text\n" in saved and b'captured_with: "Reading checklist.md"' in saved,
          "The capture kind or context is missing.")
    check("add-reason" not in ui.last_tree, "A text capture showed passage controls.")
    ui.press("open-note-details")
    ui.press("find-related-notes")
    ui.path(f"open-match-{CAPTURE}")
    ui.press(f"add-link-{CAPTURE}")
    ui.path("editor-dirty")
    ui.save_exact(vault / path, saved + b"\n\n[The sampling window](The%20sampling%20window.md)\n",
                  "the owner-approved link from Quick Capture")
    check(log.read_bytes() == after, "Editing the note altered the capture receipt.")
    ui.press(f"select-tab-{checklist}")
    ui.wait_editor(pending, "the previously unsaved checklist")
    ui.path("editor-dirty")
    check((vault / checklist).read_bytes() == original, "Quick Capture silently saved a different tab.")

    ui.run("key", "k", "command")
    ui.path("quick-capture-text")
    second = url
    ui.run("type", second)
    ui.wait_value("quick-capture-text", second, "typing the keyboard capture")
    ui.run("key", "return", "command")
    ui.wait("saving via Command-Return", lambda nodes:
            "quick-capture-text" not in nodes and log.read_bytes() != after)
    latest = log.read_bytes()
    check(latest.startswith(after), "Keyboard capture replaced earlier history.")
    events = [json.loads(row)["event"] for row in latest[len(after):].splitlines()]
    check(len(events) == 1 and set(events[0]) == {"capture"}, "Keyboard capture wrote unexpected activity.")
    receipt = events[0]["capture"]
    check(receipt["path"] != path and receipt["originalMarkdown"].endswith("\n---\n" + second),
          "Command-Return changed the submitted text or reused the first note.")
    ui.active_note(receipt["path"])
    check((vault / receipt["path"]).read_bytes() == receipt["originalMarkdown"].encode("utf-8"),
          "Keyboard capture differs from the original receipt.")
    if "find-related-notes" not in ui.last_tree:
        ui.press("open-note-details")
    ui.press("find-related-notes")
    ui.path("same-web-address")
    ui.path(f"open-match-{path}")
    check(log.read_bytes() == latest and (vault / receipt["path"]).read_bytes() == receipt["originalMarkdown"].encode("utf-8"),
          "Looking up the same web address wrote a change.")
    print("Quick Capture, cancellation, Command-K and Command-Return, receipts, URL and word discovery and Add Link passed.",
          flush=True)


def exercise_connections(ui, vault):
    path = "Idea.md"
    idea = vault / path
    prior = idea.read_bytes()
    target = (vault / CAPTURE).read_bytes()
    ui.active_note(path)
    ui.run("activate")
    print(ui.run("workspace").strip(), flush=True)
    ui.path("skipped-notes")
    ui.press("open-note-details")
    ui.press("find-related-notes")
    ui.path(f"open-match-{CAPTURE}")
    ui.path("copy-relationship-evidence")
    ui.press(f"add-link-{CAPTURE}")
    ui.path("editor-dirty")
    check(idea.read_bytes() == prior, "Adding a link wrote to disk before Save.")
    ui.run("focus", ui.path("markdown-editor"))
    ui.run("key", "z", "command")
    ui.wait("undoing the proposed link", lambda nodes: "editor-dirty" not in nodes)
    ui.run("key", "z", "command", "shift")
    ui.path("editor-dirty")
    expected = prior + b"\n[The sampling window](Inbox/The%20sampling%20window.md)\n"
    ui.save_exact(idea, expected, "saving the exact ordinary Markdown link")
    ui.press("open-note-details")
    ui.path(f"explain-connection-{CAPTURE}-0")
    ui.press("open-note-details")
    ui.wait("dismissal of Connections", lambda nodes: "find-related-notes" not in nodes)
    ui.run("click-text", ui.path("markdown-editor"), "The sampling window")
    ui.active_note(CAPTURE)
    wait_for_cited_page(ui)
    check((vault / CAPTURE).read_bytes() == target, "The target passage was modified.")
    check((vault / "Unreadable.md").read_bytes() == b"\xff", "The skipped note was modified.")
    print("Ordinary idea, lexical match, Add Link, undo, redo, save and opening the page-2 evidence passed.", flush=True)


def exercise_history(ui, vault, launch, capture, history_editor=None):
    """Run on a marked synthetic vault. The search must survive a cold index rebuild."""
    idea = "Idea.md"
    original = {p: p.read_bytes() for p in vault.rglob("*.md")}

    def review():
        ui.active_note(idea)
        if ui.use_built_in:
            ui.run("center-built-in", ui.path("reader"))
        ui.run("activate")
        ui.press("open-note-details")
        ui.press("suggestion-history")

    def retract_newest(label):
        # Reports are newest first. A generic identifier lookup finds the
        # last button when there are several, which would retract the cutoff.
        ui.wait(label, lambda nodes: "history-retract" in nodes and label in ui.last_tree)
        newest = next(line for line in ui.last_tree.splitlines() if 'identifier="history-retract"' in line)
        ui.run("press", newest.split()[0])
        ui.wait(f"only {label} removed", lambda nodes: "history-diagnosis" in nodes and
                label not in ui.last_tree and "Retrieval miss." in ui.last_tree and "Retrieved at rank 6" in ui.last_tree)

    review()
    print(ui.run("workspace").strip(), flush=True)
    ui.wait_on("history-enabled", 0)
    check("fingerprints for matching notes and excerpts" in ui.last_tree
          and "phrase and context fingerprints" in ui.last_tree,
          "The history options must explain what the different levels remember.")
    history_dir = vault.parent / "Library/Application Support/FolioWeft/SuggestionHistory"
    check(not history_dir.exists(), "A disabled vault created a history directory.")
    for name in ("history-enabled", "history-candidates", "history-passages"):
        ui.press(name)
        ui.wait_on(name, 1)
    if capture:
        window_image(ui, "history-options.png")
    ui.press("history-done")
    ui.press("open-note-details")
    ui.press("find-related-notes")
    ui.wait("recorded search", lambda nodes: "review-this-search" in nodes and
            ui.run("get", nodes["review-this-search"][0], "enabled").strip() == "1")
    if capture:
        window_image(ui, "history-search.png", "review-this-search")
    check('identifier="discovery-notice"' not in ui.last_tree, "Unexpected discovery notice.")
    ui.press("review-this-search")
    ui.wait("visible titles only", lambda nodes: "history-correct-1" in nodes and "history-correct-5" not in nodes)
    editor_checks.choose(ui, "history-correct-1", "Wrong match")
    ui.wait("correction for the visible lead", lambda nodes:
            "Wrong match" in nodes.get("history-correct-1", ("", ""))[1])
    if capture:
        window_image(ui, "history-visible.png")
    ui.report_missing("Fieldwork/Match 05.md", "No title exposure was recorded")
    ui.press("history-retract")
    ui.wait("retracted report", lambda nodes: "history-diagnosis" not in nodes)
    ui.report_missing("Fieldwork/Match 06.md", "Retrieved at rank 6")
    ui.press("history-done")
    ui.stop()
    ui.verify_vault()
    path = vault / "Fieldwork/Marsh.md"
    moved = vault / "Fieldwork/Renamed.md"
    plain = vault / "Fieldwork/Plain.md"
    bird = vault / "Fieldwork/Wren.md"
    archived = vault / "Archive/Wren.md"
    revised = original[path].decode("utf-8").replace("does last", "does not last")
    plain_edit = original[plain].replace(b"does last", b"does not last")
    check(revised.encode("utf-8") != original[path], "Expected the external edit to change the passage.")
    if history_editor is None:
        path.rename(moved)
        moved.write_text(revised, encoding="utf-8")
        plain.write_bytes(plain_edit)
        bird.rename(archived)
    else:
        history_editor(path, moved, revised)
        ui.check_interrupt()
        ui.verify_vault()
    del original[path]
    original[moved] = revised.encode("utf-8")
    original[plain] = plain_edit
    original[archived] = original.pop(bird)
    check({p: p.read_bytes() for p in vault.rglob("*.md")} == original,
          "The external editor did not save exactly the intended changes.")
    # Contrast a second copy and a one-byte change with the real move.
    for name, suffix in (("Duplicate", b""), ("Extra newline", b"\n")):
        control = vault / "Archive" / (name + ".md")
        original[control] = original[archived] + suffix
        with control.open("xb") as file:
            file.write(original[control])
    comparison = vault / "Fieldwork/Observations.md"
    text = original[comparison].decode("utf-8")
    copied = text.replace("returned", "did not return") + "\n\nArchive\n\n" + text.split("\n\n")[-1]
    comparison.write_text(copied, encoding="utf-8")
    original[comparison] = copied.encode("utf-8")
    merged = vault / "Fieldwork/Field report.md"
    text = original[merged].decode("utf-8")
    combined = text.replace("Early report", "Later report").replace("A crane and\n\n", "A crane and ")
    check(combined.count("\n\n") == text.count("\n\n") - 1, "The fixture must lose one paragraph boundary.")
    merged.write_text(combined, encoding="utf-8")
    original[merged] = combined.encode("utf-8")
    launch()
    review()
    ui.wait("the retained diagnostic after relaunch", lambda nodes:
            "history-report" in nodes and "Retrieved at rank 6" in ui.last_tree
            and "Wrong match" in nodes.get("history-correct-1", ("", ""))[1])
    ui.report_missing("Fieldwork/Renamed.md", "Retrieval miss.")
    if capture:
        window_image(ui, "history-review.png")
    ui.report_missing("Fieldwork/Renamed.md", "Likely revision.", paragraph=1)
    check("Earlier note" in ui.last_tree, "The uncertain passage lost its separate note-level evidence.")
    if capture:
        window_image(ui, "history-revision.png")
    ui.press("history-patterns")
    ui.wait("three reports with one unresolved", lambda nodes:
            "history-totals" in nodes and "3 reports" in ui.last_tree and "1 unresolved" in ui.last_tree)
    if capture:
        window_image(ui, "history-patterns.png")
    ui.press("history-latest")
    retract_newest("Likely revision.")
    ui.report_missing("Fieldwork/Plain.md", "Likely revision.", paragraph=1)
    check("Earlier note" not in ui.last_tree, "An edit at a plain path acquired a definite note identity.")
    if capture:
        window_image(ui, "history-plain.png")
    retract_newest("Likely revision.")
    for filename in ["Wren.md", "Duplicate.md"]:
        ui.report_missing("Archive/" + filename, "A file with identical contents was indexed")
        check("a move or a copy" in ui.last_tree and "Earlier note" not in ui.last_tree,
              "Identical bytes do not establish which note was retrieved.")
        if capture:
            window_image(ui, "history-moved.png" if filename == "Wren.md" else "history-duplicate.png")
        retract_newest("A file with identical contents was indexed")
    ui.report_missing("Archive/Extra newline.md", "No eligible record for this note")
    if capture:
        window_image(ui, "history-byte-change.png")
    retract_newest("No eligible record for this note")
    print("An unmarked edit suggested a revision. Move and copy shared content only. One byte removed that evidence.",
          flush=True)
    ui.report_missing("Fieldwork/Observations.md", "Uncertain match.", paragraph=1)
    check("Earlier note" in ui.last_tree, "An edited copy should not lose the note-level result.")
    if capture:
        window_image(ui, "history-copy.png")
    retract_newest("Uncertain match.")
    ui.report_missing("Fieldwork/Field report.md", "Uncertain match.", paragraph=2)
    check("Earlier note" in ui.last_tree, "The joined paragraphs lost their note-level result.")
    if capture:
        window_image(ui, "history-merge.png")
    retract_newest("Uncertain match.")
    ui.press("history-patterns")
    ui.wait("two remaining reports", lambda nodes: "history-totals" in nodes and "2 reports" in ui.last_tree)
    ui.press("history-done")
    ui.press("open-note-details")
    field = ui.path("discovery-focus")
    ui.run("focus", field)
    ui.run("set-text", field, "AI")
    ui.wait_value("discovery-focus", "AI", "the short focus")
    ui.press("find-related-notes")
    ui.wait("a search with no usable words", lambda nodes:
            "discovery-no-words" in nodes and "review-this-search" in nodes and
            ui.run("get", nodes["review-this-search"][0], "enabled").strip() == "1")
    ui.press("review-this-search")
    ui.report_missing("Fieldwork/Renamed.md", "No searchable words survived")
    if capture:
        window_image(ui, "history-no-words.png")
    ui.press("history-patterns")
    ui.wait("short input stays unresolved", lambda nodes: "history-totals" in nodes and
            "2 searches" in ui.last_tree and "3 reports" in ui.last_tree and "1 unresolved" in ui.last_tree)
    ui.press("history-settings")
    ui.press("history-clear")
    ui.wait("the local clear confirmation", lambda _: '="Clear History"' in ui.last_tree)
    button = next(line for line in ui.last_tree.splitlines() if '="Clear History"' in line and 'role="AXButton"' in line)
    ui.run("press", button.split()[0])
    ui.wait_on("history-enabled", 0)
    ui.press("history-done")
    check({p: p.read_bytes() for p in vault.rglob("*.md")} == original, "Reviewing suggestions altered Markdown.")
    check(not (vault / ".folioweft/activity.jsonl").exists(), "Suggestion history wrote to owner activity.")
    files = list(history_dir.glob("*.sqlite3"))
    check(len(files) == 1 and files[0].resolve() == files[0], "Expected a single isolated history database.")
    db = sqlite3.connect(files[0].as_uri() + "?mode=ro", uri=True)
    try:
        for table in ("settings", "presentation", "period", "revision"):
            check(db.execute(f"SELECT count(*) FROM {table}").fetchone()[0] == 0, f"Clear left data in {table}.")
    finally:
        db.close()
    print("Local opt-in, correction, viewport, cutoff, cold rename and edit, retrieval miss, likely revision, ambiguous copy and merge, retraction, short input and clear passed.", flush=True)


def start_comparison_history(ui, folder):
    ui.press("open-note-details")
    ui.press("suggestion-history")
    ui.wait_on("history-enabled", 0)
    check(not folder.exists(), "A search created history before opt-in.")
    for switch in ("history-enabled", "history-candidates"):
        ui.press(switch)
        ui.wait_on(switch, 1)
    ui.press("history-done")


def verify_comparison_history(ui, folder, polarity, capture):
    ui.press("open-note-details")
    ui.press("suggestion-history")
    ui.wait("the combined search with a term source", lambda nodes:
            "history-parent" in nodes and "history-correct-2" in nodes
            and "Wording from Fieldwork/Terms.md" in ui.last_tree)
    ui.press("history-parent")
    ui.wait("the corresponding original search", lambda nodes:
            "history-report" in nodes and "history-parent" not in nodes and "history-correct-2" not in nodes)
    ui.report_missing(polarity, "Retrieval miss.")
    if capture:
        window_image(ui, "comparison-miss.png", "history-diagnosis")
    ui.press("history-done")
    files = list(folder.glob("*.sqlite3"))
    check(len(files) == 1 and files[0].resolve() == files[0], "Expected one test history database.")
    db = sqlite3.connect(files[0].as_uri() + "?mode=ro", uri=True)
    try:
        rows = list(db.execute("SELECT id, receipt FROM presentation ORDER BY seq"))
    finally:
        db.close()
    check(len(rows) == 6, "Expected exactly three paired searches before adding a draft link.")
    for n, count in enumerate([1, 0, 2]):
        parent, left = rows[2*n]
        _, right = rows[2*n+1]
        for token in [b"connector", b"mistypedword", b"Fieldwork", b"hydrophone", b"Instrument maintenance"]:
            check(token.lower() not in (left + right).lower(), "A search receipt contains private text.")
        original, alternative = json.loads(left), json.loads(right)
        check(original["method"] == "wordsAndAddresses" and alternative["parent"] == parent,
              "Comparison sides were detached or reversed.")
        check(alternative["method"] == ("combinedWords" if n == 2 else "alternativeWords"),
              "The comparison method was lost.")
        check(("bridge" in alternative) == (n != 1), "Incorrect term provenance.")
        for receipt, visible in [(original, 1), (alternative, count)]:
            ranks = [item["rank"] for item in receipt["items"] if "cut" not in item]
            check(ranks == list(range(1, visible + 1)), "Unexpected visible ranks.")
    print("Three receipt pairs, source references, visible ranks, empty preview and original miss passed.", flush=True)


def compare_searches(ui, capture, bridge, polarity):
    """Same saved question, paired previews and an intentional bad wording."""
    ui.press("open-note-details")
    ui.press("compare-searches")
    ui.press("comparison-term-0")
    ui.wait_value("comparison-other-phrase", "connector", "the chosen term")
    source = ui.path("comparison-term-source")
    check("Fieldwork/Terms.md" in ui.run("get", source, "value"), "Missing declaration path.")

    left = f"comparison-original-open-{bridge}"
    new = f"comparison-alternative-open-{polarity}"
    original = f"comparison-alternative-open-{bridge}"
    ui.press("run-comparison")
    nodes = ui.wait("both search previews", lambda tree: left in tree and new in tree)
    check(original not in nodes and f"comparison-original-open-{polarity}" not in nodes,
          "Other words changed the ordinary preview or included its unrelated hit.")
    check("New to preview" in ui.last_tree, "The preview difference is missing.")
    for line in ui.last_tree.splitlines():
        if 'role="AXSheet"' in line:
            print("Comparison sheet " + line, flush=True)
    if capture:
        window_image(ui, "other-words.png", "close-comparison")

    field = ui.path("comparison-other-phrase")
    ui.run("focus", field)
    ui.run("set-text", field, "mistypedword")
    ui.wait_value("comparison-other-phrase", "mistypedword", "a different temporary phrase")
    ui.wait("dropping the old provenance", lambda tree: new not in tree and "comparison-term-source" not in tree)
    ui.press("run-comparison")
    ui.wait("an empty right preview only", lambda tree: left in tree and "comparison-alternative-empty" in tree)
    ui.press("comparison-term-0")
    ui.press_segment("comparison-mode", "Combine both")
    ui.press("run-comparison")
    nodes = ui.wait("the combined preview", lambda tree: left in tree and new in tree and original in tree)
    check("Other #1" in nodes[f"comparison-ranks-{polarity}"][1]
          and "Original #1" in nodes[f"comparison-ranks-{bridge}"][1],
          "The combined list lost its input ranks.")
    if capture:
        window_image(ui, "combined.png", "close-comparison")
    ui.press(new)
    ui.active_note(polarity)
    print("Alternative wording, empty manual control, both input ranks and opening the new lead passed.", flush=True)


def exercise_discovery(ui, vault, capture):
    idea = "Idea.md"
    bridge = "Fieldwork/Bridge.md"
    polarity = "Fieldwork/Polarity.md"
    drift = "Fieldwork/Drift.md"
    original = {note: (note.read_bytes(), note.stat().st_mtime_ns) for note in vault.rglob("*.md")}

    def check_link():
        ui.path("editor-dirty")
        ui.wait_editor(saved + "\n[Polarity](Fieldwork/Polarity.md)\n", "the ordinary link in the idea draft")
        check((vault / idea).read_bytes() == original[vault / idea][0], "Add Link wrote the draft to disk.")
        if not ui.background:
            ui.run("focus", ui.path("markdown-editor"))
            ui.run("key", "z", "command")
            ui.wait("undoing the draft link", lambda nodes: "editor-dirty" not in nodes)
            ui.wait_editor(saved, "the original idea after Undo")

    def verify_files():
        current = {note: (note.read_bytes(), note.stat().st_mtime_ns) for note in vault.rglob("*.md")}
        check(current == original, "Discovery changed the synthetic Markdown files.")
        check(not (vault / ".folioweft/activity.jsonl").exists(), "Discovery unexpectedly recorded vault activity.")

    def find_related():
        ui.press("open-note-details")
        ui.press("find-related-notes")
        nodes = ui.wait("the lexical bridge", lambda nodes:
                        f"open-match-{bridge}" in nodes and f"follow-match-{bridge}" in nodes)
        check("No saved connections" in ui.last_tree,
              "The proposed match was not distinguished from saved connections.")
        check(f"open-match-{polarity}" not in nodes and f"open-match-{drift}" not in nodes,
              "A note without shared words appeared in the lexical results.")

    ui.active_note(idea)
    if ui.use_built_in:
        ui.run("center-built-in", ui.path("reader"))
    if not ui.background:
        ui.run("activate")
    print(ui.run("workspace").strip(), flush=True)
    ui.set_editor_mode("Source", "source-mode")
    saved = original[vault / idea][0].decode("utf-8")
    ui.wait_editor(saved, "the original idea")
    find_related()
    ui.press(f"open-match-{bridge}")
    ui.active_note(bridge)
    ui.press(f"select-tab-{idea}")
    ui.active_note(idea)
    find_related()
    ui.press(f"follow-match-{bridge}")
    ui.active_note(idea)
    if capture:
        window_image(ui, "bridge.png", f"open-match-{polarity}")
    ui.press(f"open-match-{polarity}")
    ui.active_note(polarity)
    ui.press(f"select-tab-{idea}")
    ui.active_note(idea)
    if not ui.background:
        find_related()
        ui.press(f"follow-match-{bridge}")
        ui.press(f"add-link-{polarity}")
        check_link()

    history_dir = vault.parent / "Library/Application Support/FolioWeft/SuggestionHistory"
    if ui.background:
        start_comparison_history(ui, history_dir)
    compare_searches(ui, capture, bridge, polarity)
    if ui.background:
        verify_comparison_history(ui, history_dir, polarity, capture)
    ui.press(f"select-tab-{idea}")
    ui.active_note(idea)
    ui.press("open-note-details")
    ui.press("compare-searches")
    ui.press("comparison-term-0")
    ui.press("run-comparison")
    ui.press(f"comparison-alternative-link-{polarity}")
    check_link()
    if ui.background:
        verify_files()
        print("Comparison draft and unchanged files passed. Keyboard Undo and meaning belong to --discovery.", flush=True)
        return
    print("The alternative link entered the draft and Undo restored the original bytes.", flush=True)

    ui.press("open-note-details")
    focus = "Old observations could carry smaller weights when the world changes fast."
    # Address this exact field. Dismissing a transient panel partway through
    # a stream of key events could otherwise put the suffix in the editor.
    field = ui.path("discovery-focus")
    ui.run("focus", field)
    ui.run("set-text", field, focus)
    ui.wait_value("discovery-focus", focus, "the meaning comparison phrase")
    ui.wait_editor(saved, "the unmodified draft while entering the search phrase")
    ui.press("compare-meaning")
    nodes = ui.wait("meaning comparison or the unavailable-model message", lambda nodes:
                    (f"open-match-{drift}" in nodes and "discovery-semantic" in nodes)
                    or ("discovery-notice" in nodes and "No usable on-device sentence model" in ui.last_tree),
                    timeout=30)
    if "discovery-semantic" in nodes and f"open-match-{drift}" in nodes:
        if capture:
            window_image(ui, "meaning.png", "discovery-semantic")
        ui.press(f"open-match-{drift}")
        ui.active_note(drift)
        print("The local meaning comparison returned and opened the paraphrased note.", flush=True)
    else:
        print("The meaning comparison reported that the on-device sentence model was unavailable.", flush=True)

    verify_files()
    print("Lexical discovery, following the bridge, opening its neighbor, Add Link and Undo passed.", flush=True)


def exercise_welcome(ui, vault, launch, capture):
    home = "Reading checklist.md"
    other = vault.parent / "Fieldwork" / vault.name
    shutil.copytree(vault, other)
    history = vault.parent / "Library/Application Support/FolioWeft/Workspaces/recent-vaults.json"
    welcome_args = ui.command[1:3]

    def relaunch(folder=None):
        ui.stop()
        if folder:
            marker = folder / ".folioweft/disposable"
            check(marker.is_file() and marker.resolve() == marker, "Expected a disposable vault.")
        ui.command[1:3] = ["--vault", str(folder)] if folder else welcome_args
        launch()
        if ui.use_built_in:
            ui.run("center-built-in", ui.path("reader"))
        ui.run("activate")
        if folder:
            ui.active_note(home)

    def recent(*folders):
        def matches(nodes):
            if "open-vault" not in nodes or "folioweft-wordmark" not in nodes or "action-button-1" in nodes:
                return False
            rows = [line for key, (_, line) in nodes.items() if key.startswith("recent-vault-")]
            if len(rows) != len(folders):
                return False
            stored = json.loads(history.read_bytes()) if history.is_file() else []
            return ([entry["path"] for entry in stored] == list(map(str, folders))
                    and all(f'value="{Path("~") / folder.parent.relative_to(vault.parent)}"' in row
                            for row, folder in zip(rows, folders)))

        return ui.wait("the visible recent folders in last-opened order", matches)

    recent()
    print(ui.run("workspace").strip(), flush=True)
    if capture:
        window_image(ui, "welcome.png", "reader")
    relaunch(vault)
    ui.run("press-menu", "File", "Close Vault")
    recent(vault)
    relaunch(other)
    relaunch()
    recent(other, vault)
    if capture:
        window_image(ui, "recent-vaults.png", "reader")
    latest = json.loads(history.read_bytes())[0]["id"]
    # The first choice is now missing, as happens with disconnected drives.
    # Keep both the displayed order and the actual vault files intact.
    moved = other.with_name("Moved")
    other.rename(moved)
    try:
        ui.press("recent-vault-" + latest)
        ui.wait("an unavailable vault", lambda nodes: "is unavailable" in ui.last_tree and "action-button-1" in nodes)
        ui.run("key", "return")
        recent(other, vault)
    finally:
        moved.rename(other)
    ui.run("key", "down")
    ui.run("key", "return")
    ui.active_note(home)
    ui.wait("the current vault's parent", lambda nodes:
            'value="Reading Vault — ~"' in nodes.get("vault-name", ("", ""))[1])
    check(json.loads(history.read_bytes())[0]["path"] == str(vault), "Return opened the wrong folder.")

    destination = ("press-menu", "File", "Open Recent", f"{other.name} — ~/Fieldwork")
    ui.set_editor_mode("Source", "source-mode")
    ui.type_before("Keep the page number", "Unfinished. ")
    ui.run(*destination)
    ui.wait("the pending draft prompt", lambda _: 'title="Cancel"' in ui.last_tree)
    ui.run("key", "escape")
    ui.wait_editor((vault / home).read_text().replace("Keep the page number", "Unfinished. Keep the page number", 1),
                   "the pending draft after cancelling the switch")
    ui.run("key", "s", "command")
    ui.wait("the saved draft", lambda _: "Unfinished. Keep the page number" in (vault / home).read_text())
    ui.run(*destination)
    ui.wait("the second vault", lambda _: json.loads(history.read_bytes())[0]["path"] == str(other))
    ui.active_note(home)
    editor_checks.choose(ui, "vault-name", "Close Vault")
    recent(other, vault)
    editor_checks.choose(ui, "recent-options-" + latest, "Remove from Recents")
    recent(vault)
    ui.press("undo-recent-vaults")
    recent(other, vault)
    ui.press("clear-recent-vaults")
    recent()
    ui.press("undo-recent-vaults")
    recent(other, vault)
    check("Unfinished." not in (other / home).read_text(), "Changes leaked into the other vault.")
    print("Welcome, relaunch, missing folder, keyboard, same-name switches, cancel, sidebar, remove, clear and undo passed.")


def exercise_resume(ui, vault, launch, capture):
    home = "Reading checklist.md"
    note = vault / home
    original = note.read_bytes()
    local = vault.parent / "Library/Application Support/FolioWeft/Workspaces"

    def visible_start():
        return int(ui.run("visible-range", ui.path("markdown-editor")).split()[0])

    ui.active_note(home)
    ui.run("activate")
    print(ui.run("workspace").strip(), flush=True)
    ui.set_editor_mode("Source", "source-mode")
    ui.wait_editor(original.decode(), "the saved source")
    ui.run("focus", ui.path("markdown-editor"))
    ui.run("key", "page-down")
    ui.run("key", "page-down")
    ui.wait("scrolling below the first paragraph", lambda _: visible_start() > 0)
    top = visible_start()
    ui.open_from_files(CAPTURE)
    wait_for_cited_page(ui, 2)
    ui.press("previous-page")
    wait_for_cited_page(ui, 1)
    ui.run("press-menu", "Format", "Customize Formatting Bar…")
    ui.press_segment("settings-section", "Workspace")
    ui.wait_on("settings-restore-tabs", 1)
    ui.wait_on("settings-recover-drafts", 0)
    ui.press("settings-recover-drafts")
    ui.wait_on("settings-recover-drafts", 1)
    if capture:
        window_image(ui, "workspace-settings.png", "settings-section")
    ui.run("close-window", ui.path("settings-section").split("/", 1)[0])
    ui.wait("Settings closed", lambda nodes: "settings-section" not in nodes)
    ui.run("press-menu", "FolioWeft", "Quit FolioWeft")
    deadline = time.monotonic() + 8
    while pid_exists(ui.process.pid) and time.monotonic() < deadline:
        time.sleep(0.05)
    check(not pid_exists(ui.process.pid), "The clean quit did not finish.")
    layouts = list(local.glob("*/workspace.json"))
    check(len(layouts) == 1, "Expected one local workspace in the isolated user home.")
    drafts = layouts[0].with_name("drafts.json")
    check(not drafts.exists(), "A clean quit retained private draft text.")

    launch()
    ui.active_note(CAPTURE)
    wait_for_cited_page(ui, 1)
    ui.press("select-tab-" + home)
    ui.active_note(home)
    ui.wait_editor(original.decode(), "the restored Source mode")
    returned = visible_start()
    print(f"Restored PDF page 1 and editor offset {top} → {returned}.", flush=True)
    check(abs(returned - top) < 160, "The restored editor lost its reading position.")
    ui.run("activate")
    ui.type_before("Keep the page number", "Unfinished. ")
    draft = original.replace(b"Keep the page number", b"Unfinished. Keep the page number", 1)
    ui.wait_editor(draft.decode(), "the unsaved draft")
    ui.run("key", "k", "command")
    ui.path("quick-capture-text")
    ui.run("type", "A private idea")
    ui.wait("both local recovery copies", lambda _: drafts.is_file() and b"Unfinished." in drafts.read_bytes()
            and b"A private idea" in drafts.read_bytes())
    check(note.read_bytes() == original, "Recovery saved a live draft to the vault.")
    # Simulate interruption in this process only. Change the original while closed.
    ui.stop()
    ui.verify_vault()
    external = b"An external edit.\n"
    note.write_bytes(external)
    launch()
    ui.wait("the recovery choice", lambda _: 'title="Recover"' in ui.last_tree)
    recover = next(line.split()[0] for line in ui.last_tree.splitlines()
                   if 'role="AXButton"' in line and 'title="Recover"' in line)
    ui.run("press", recover)
    ui.wait_value("quick-capture-text", "A private idea", "the recovered Quick Capture")
    ui.run("activate")
    ui.wait("focus in the recovered capture", lambda nodes: "quick-capture-text" in nodes
            and ui.run("get", nodes["quick-capture-text"][0], "focused").strip() == "1")
    ui.run("key", "escape")
    ui.press("discard-quick-capture")
    ui.wait("discarding only the Quick Capture", lambda nodes: "quick-capture-text" not in nodes
            and drafts.is_file() and b"A private idea" not in drafts.read_bytes())
    ui.wait("the conflict on the recovered draft", lambda nodes: "editor-conflict" in nodes)
    if capture:
        window_image(ui, "recovered-draft.png", "reader")
    ui.press("save-editor-copy")
    copy = vault / "Reading checklist (copy).md"
    ui.wait("saving a separate copy", lambda _: copy.is_file() and not drafts.exists())
    check(copy.read_bytes() == draft and note.read_bytes() == external, "A recovered edit lost bytes or replaced the original.")
    print("Clean quit, interruption, Quick Capture, note recovery, conflict handling and draft cleanup passed.", flush=True)


def exercise_files_search(ui, compact, snapshot):
    """Keep the reader in the background. Every action targets its own AX element."""
    ui.active_note("Reading checklist.md")
    editor_checks.size_reader(ui, compact)
    print(ui.run("workspace").strip(), flush=True)
    outline = "Projects/Talk/Opening outline.md"
    capture = "Inbox/A recognizable observation.md"
    nodes = ui.wait("Files tool", lambda tree: "show-files" in tree)
    if "vault-file-tree" not in nodes:
        ui.press("show-files")
    ui.path("files-new-note")
    for folder in ("Inbox", "Projects", "Projects/Talk", "Sources", "Thesis", "Thesis/Methods"):
        key = "folder-" + folder
        if "Collapsed" in ui.wait(folder, lambda tree: key in tree)[key][1]:
            ui.press(key)
    ui.path("open-" + outline)
    ui.path("open-" + SOURCE)
    if not compact:
        ui.press("open-" + outline)
        ui.active_note(outline)
    if snapshot:
        snapshot(ui, "files.png", "vault-file-tree")
    ui.press("show-search")
    nodes = ui.wait("Search over Files", lambda tree: "vault-search-results" in tree and "search-field" in tree)
    check("vault-file-tree" not in nodes, "The covered file tree still accepts accessibility actions.")
    if snapshot:
        snapshot(ui, "recent.png", "search-field")
    ui.run("set-text", ui.path("search-field"), "zx")
    ui.wait("short query guidance", lambda tree: "search-status" in tree and "Keep typing" in ui.last_tree)
    if snapshot:
        snapshot(ui, "short.png", "search-field")
    ui.run("set-text", ui.path("search-field"), "Where was that passage for my talk?")
    quote = "A talk can begin with the observation"
    ui.wait("the passage and outline", lambda tree: "open-" + outline in tree
            and quote in tree.get("open-" + capture, ("", ""))[1]
            and "Open note and PDF" in tree.get("search-open-hint", ("", ""))[1]
            and "Opens page 1" in tree.get("open-" + capture, ("", ""))[1])
    if snapshot:
        snapshot(ui, "search.png", "search-field")
    ui.press("search-filter")
    editor_checks.choose_open_entry(ui, "Cites a PDF page")
    ui.wait("only the cited note", lambda tree: "Cites a PDF page" in tree.get("search-filter", ("", ""))[1]
            and "open-" + capture in tree and "open-" + outline not in tree)
    if snapshot:
        snapshot(ui, "filtered.png", "search-field")
    ui.press("clear-search-filters")
    ui.path("open-" + outline)
    ui.press("more-passages-" + capture)
    alternate = "open-passage-1-" + capture
    ui.wait("the reason and quote in separate paragraphs", lambda tree:
            "Paragraph 1" in tree.get("open-" + capture, ("", ""))[1]
            and quote not in tree["open-" + capture][1]
            and "Paragraph 2" in tree.get(alternate, ("", ""))[1] and quote in tree[alternate][1])
    if snapshot:
        snapshot(ui, "matches.png", "search-field")
    ui.press(alternate)
    ui.active_note(capture)
    wait_for_cited_page(ui, 1)
    if not compact:
        ui.path("vault-file-tree")
        ui.path("open-" + outline)
    if snapshot:
        snapshot(ui, "opened.png", "reader")
    print("Expanded Files, short query, PDF filter, alternate passage and cited page passed.", flush=True)

    ui.press("show-search")
    ui.run("set-text", ui.path("search-field"), "talk")
    row, second = "open-" + SPEAKER_NOTE, "open-passage-1-" + SPEAKER_NOTE
    ui.wait("a bare link in the search preview", lambda tree:
            "See Reading checklist for the talk." in tree.get(row, ("", ""))[1])
    ui.press("more-passages-" + SPEAKER_NOTE)
    ui.wait("an alias and a bare link in the second match", lambda tree:
            "For the talk, compare the outline with Reading checklist." in tree.get(second, ("", ""))[1])
    if snapshot:
        snapshot(ui, "link-previews.png", "search-field")
    ui.press(second)
    ui.active_note(SPEAKER_NOTE)
    check((ui.marker.parent.parent / SPEAKER_NOTE).read_bytes() == SPEAKER_TEXT.encode("utf-8"),
          "Opening the preview rewrote the Markdown links.")
    print("Bare links and aliases appeared in both previews. The original note opened unchanged.", flush=True)


def exercise_vault_search(ui, vault, snapshot):
    """Search from the reader without visiting a file until a result is opened."""
    note = "Reading checklist.md"
    saved = (vault / note).read_bytes()
    route = "Survey/Field log.md"
    first = "open-" + route
    alternate = "open-passage-1-" + route
    prior = ui.frame("select-tab-" + note)
    with_files = "vault-file-tree" in ui.last_tree

    def focused(identifier):
        return ui.wait(f"focus on {identifier}", lambda nodes: identifier in nodes
                       and ui.run("get", nodes[identifier][0], "focused").strip() == "1")

    def reopen(query):
        ui.run("key", "f", "command")
        focused("search-field")
        ui.wait_value("search-field", query, "the previous query")

    def replace_query(words):
        ui.run("key", "a", "command")
        ui.run("type", words)
        ui.wait_value("search-field", words, "the new search text")

    ui.run("select-text", ui.path("markdown-editor"), "page number")
    draft = ui.editor_value()
    if snapshot:
        snapshot(ui, "reader.png", "reader")
    editor_checks.click(ui, "show-search")
    nodes = focused("search-field")
    check("vault-file-tree" not in nodes and "active-note-path" not in nodes,
          "Search exposes the workspace underneath it.")
    ui.path("open-" + CAPTURE)
    if snapshot:
        snapshot(ui, "recent.png", "search-field")
    ui.press("skipped-notes")
    ui.wait("skipped file visible in Search", lambda _: "Survey/Legacy.md" in ui.last_tree)
    ui.run("key", "escape")
    ui.wait("skipped files closed", lambda nodes: "Survey/Legacy.md" not in ui.last_tree and "search-field" in nodes)
    focused("search-field")
    ui.run("type", "transect")
    ui.path(first)
    ui.run("key", "escape")
    nodes = focused("markdown-editor")
    check(ui.run("get", nodes["markdown-editor"][0], "selected-text").strip() == "page number",
          "Cancelling Search lost the original selection.")
    check(ui.editor_value() == draft, "Typing in Search changed the original editor text.")
    check(ui.frame("select-tab-" + note, nodes=nodes) == prior and ("vault-file-tree" in nodes) == with_files,
          "Cancelling Search changed the layout of the reader.")
    if snapshot:
        snapshot(ui, "cancelled.png", "reader")
    reopen("transect")
    ui.run("key", "w", "command")
    ui.active_note(note)
    check("search-field" not in ui.last_tree, "Command-W did not close Search.")
    if not with_files:
        ui.press("show-files")
        ui.path("vault-file-tree")
        reopen("transect")
        ui.run("key", "escape")
        ui.wait("the original drawer after cancellation", lambda nodes:
                "vault-file-tree" in nodes and "search-field" not in nodes)
        ui.press("show-files")
        ui.wait("closed file drawer", lambda nodes: "vault-file-tree" not in nodes)
    ui.press("close-note")
    editor_checks.click(ui, "open-existing-note")
    focused("search-field")
    ui.wait_value("search-field", "transect", "the query from the empty reader")
    editor_checks.click(ui, "more-passages-" + route)
    nodes = ui.wait("two distinct destinations for one note", lambda nodes:
                    "Opens page 1" in nodes.get(first, ("", ""))[1]
                    and "Opens page 2" in nodes.get(alternate, ("", ""))[1])
    print("Search field and alternate hit in points:", ui.frame("search-field", nodes=nodes),
          ui.frame(alternate, nodes=nodes), flush=True)
    if snapshot:
        snapshot(ui, "passages.png", "search-field")
    editor_checks.click(ui, alternate)
    ui.active_note(route)
    wait_for_cited_page(ui, 2)
    ui.press("previous-page")
    wait_for_cited_page(ui, 1)
    reopen("transect")
    replace_query("Recording")
    ui.wait("direct PDF hit", lambda nodes: "Opens page 2" in nodes.get("open-" + SOURCE, ("", ""))[1])
    ui.run("key", "return")
    wait_for_cited_page(ui, 2)
    reopen("Recording")
    replace_query("missingxyz")
    ui.path("search-status")
    if snapshot:
        snapshot(ui, "empty.png", "search-field")
    ui.press("clear-search")
    ui.path("open-" + CAPTURE)
    print("Escape restored the selection. Command-W spared the tab. Alternate and PDF hits opened page 2.", flush=True)

    # Wrap to a row that was never visible in the first viewport.
    ui.run("type", "mooring")
    ui.wait("a paged result list", lambda _: "100+ results" in ui.last_tree)
    check("# Mooring log" not in ui.last_tree, "The preview repeated the title as a Markdown heading.")
    if snapshot:
        snapshot(ui, "many.png", "search-field")
    ui.run("key", "up")
    last = "Survey/Station 100.md"

    def last_visible(nodes):
        if "open-" + last not in nodes or "vault-search-results" not in nodes:
            return False
        _, y, _, h = ui.frame("open-" + last, nodes=nodes)
        _, top, _, height = ui.frame("vault-search-results", nodes=nodes)
        return top <= y and y + h <= top + height + 1

    ui.wait("the selected last row in view", last_visible)
    x, y, _, height = ui.frame("reader")
    ui.run("click", str(x + 14), str(y + height / 2))
    ui.wait("outside click to dismiss Search", lambda nodes: "search-field" not in nodes and "show-search" in nodes)
    reopen("mooring")
    ui.wait("the retained selection back in view", last_visible)
    ui.press("more-search-results")
    ui.wait("five more results", lambda nodes:
            "105 results" in ui.last_tree and "more-search-results" not in nodes)
    focused("search-field")
    ui.run("key", "down")
    ui.run("key", "return")
    ui.active_note("Survey/Station 101.md")
    ui.press("open-vault-graph")
    ui.press("graph-expand")
    ui.wait("expanded graph", lambda nodes: "Restore sidebars" in nodes.get("graph-expand", ("", ""))[1])
    reopen("mooring")
    ui.run("key", "escape")
    ui.wait("expanded graph after cancellation", lambda nodes:
            "Restore sidebars" in nodes.get("graph-expand", ("", ""))[1] and "vault-file-tree" not in nodes)
    check((vault / note).read_bytes() == saved, "A search action changed the original note.")
    print("Paged keyboard selection, outside click, reopen and expanded graph cancellation passed.", flush=True)


def exercise_navigation(ui, vault, capture=False):
    checklist = "Reading checklist.md"
    outline = "Projects/Talk/Opening outline.md"
    talk = "Inbox/A recognizable observation.md"
    talk_result = f"open-{talk}"
    original = (vault / talk).read_bytes()
    query = "Where was that passage for my talk?"

    ui.active_note(checklist)
    ui.run("activate")
    # This journey starts with a visible file tree. A prior compact check
    # can leave the same bundle at drawer width across launches.
    editor_checks.size_reader(ui, compact=False)
    print(ui.run("workspace").strip(), flush=True)
    files_width = ui.frame("vault-file-tree")[2]
    ui.press("folder-Projects")
    ui.press("folder-Projects/Talk")
    ui.path(f"open-{outline}")
    ui.press("show-files")
    ui.wait("the hidden sidebar", lambda nodes: "vault-file-tree" not in nodes)
    # Inspect menu metadata only after the first real shortcut. Reading the
    # Accessibility menu tree can itself trigger menu validation.
    ui.run("key", "f", "command")
    ui.wait("Command-F to reveal and focus Search", lambda nodes: "search-field" in nodes
            and ui.run("get", nodes["search-field"][0], "focused").strip() == "1")
    check(ui.run("shortcut", "Vault", "Search Vault").strip() == "F", "Search Vault has no F key equivalent.")
    ui.run("type", query)
    ui.wait_value("search-field", query, "the typed talk question")
    nodes = ui.wait("the talk and outline results", lambda nodes:
                    "vault-search-results" in nodes and f"open-{outline}" in nodes
                    and "Opens page 1" in nodes.get(talk_result, ("", ""))[1])
    search_rows = sorted(ui.library_rows(nodes["vault-search-results"][0]), key=lambda row: element_frame(row[1])[1])
    check([identifier for identifier, _ in search_rows[:2]] == [talk_result, f"open-{outline}"],
          "Search did not rank the talk passage above the opening outline.")
    check("new-note-tab" not in nodes, "Controls underneath Search are still reachable.")
    field, row = ui.frame("search-field", nodes=nodes), ui.frame(talk_result, nodes=nodes)
    check(min(field[2], row[2]) > files_width, "Search is still constrained to the width of Files.")
    print("Files width, search field and first result in points:", files_width, field, row, flush=True)
    if capture:
        ui.path(f"open-{SOURCE}")
        window_image(ui, "search.png", "reader")
    ui.run("key", "down")
    ui.run("key", "up")
    ui.run("key", "return")
    ui.active_note(talk)
    check("search-field" not in ui.last_tree and "vault-file-tree" not in ui.last_tree,
          "Opening a result left Search open or revealed the hidden Files pane.")
    wait_for_cited_page(ui, 1)
    check(ui.run("shortcut", "Vault", "Show Files").strip().upper() == "S", "Missing Files shortcut.")
    ui.run("key", "s", "control", "command")
    ui.path("vault-file-tree")
    ui.run("key", "s", "control", "command")
    ui.wait("the sidebar hidden again", lambda nodes: "vault-file-tree" not in nodes)

    def tab_frames():
        tabs = [f"select-tab-{path}" for path in (checklist, talk)]
        nodes = ui.wait("both open note tabs", lambda nodes: all(tab in nodes for tab in tabs))
        return [ui.frame(tab, nodes=nodes) for tab in tabs]

    original_frames = tab_frames()
    anchor = "For my talk"
    if capture:
        window_image(ui, "cited-search-result.png", "reader")
    addition = "Draft reminder. "
    preview = ui.editor_value()
    check(preview.count(anchor) == 1, "The talk reason is missing or ambiguous in Live Preview.")
    draft = preview.replace(anchor, addition + anchor, 1)
    ui.type_before(anchor, addition)
    ui.wait_editor(draft, "the unsaved passage draft")
    ui.path("editor-dirty")

    ui.press("next-page")
    wait_for_cited_page(ui, 2)
    ui.press(f"select-tab-{checklist}")
    ui.active_note(checklist)
    check(tab_frames() == original_frames, "Tab targets moved on a first edit or when hiding the PDF.")
    ui.press(f"select-tab-{talk}")
    ui.active_note(talk)
    wait_for_cited_page(ui, 2)
    check(tab_frames() == original_frames, "Tab targets moved on restoring the PDF.")
    ui.wait_editor(draft, "the draft after resuming page 2 from the note tab")

    ui.run("key", "f", "command")
    ui.wait("the existing query focused", lambda nodes: "search-field" in nodes
            and ui.run("get", nodes["search-field"][0], "focused").strip() == "1")
    ui.run("key", "return")
    wait_for_cited_page(ui, 1)
    ui.wait_editor(draft, "the draft after Search reopened its cited page")
    ui.wait("focus back in the same note", lambda nodes: "markdown-editor" in nodes
            and ui.run("get", nodes["markdown-editor"][0], "focused").strip() == "1")
    ui.run("key", "left", "control", "command")
    wait_for_cited_page(ui, 2)
    ui.run("key", "right", "control", "command")
    wait_for_cited_page(ui, 1)
    ui.wait_editor(draft, "the draft after Back and Forward through Search")
    ui.press("close-pdf")
    ui.wait("a closed PDF pane", lambda nodes: "page-number" not in nodes and "close-pdf" not in nodes)
    ui.press(f"select-tab-{checklist}")
    ui.active_note(checklist)
    ui.press("show-search")
    ui.wait_value("search-field", query, "the query preserved after opening a result")
    ui.press(talk_result)
    ui.active_note(talk)
    wait_for_cited_page(ui, 1)
    ui.wait_editor(draft, "the draft after Search restored the closed reader")
    print("Search reopened page 1, the tab resumed page 2, and keyboard Back and Forward preserved "
          "the draft, editor focus and tab positions.", flush=True)

    ui.press("open-vault-graph")
    isolated_node = f"graph-node-{checklist}"
    methods_capture_node = f"graph-node-{CAPTURE}"
    methods_note_node = "graph-node-Thesis/Methods/Observation protocol.md"
    ui.wait("the global graph and the isolated checklist", lambda nodes: {
        "graph-scope", "graph-fit", "select-graph-tab", isolated_node, methods_capture_node,
    }.issubset(nodes) and "markdown-editor" not in nodes and "page-number" not in nodes)
    ui.press_segment("graph-scope", "Local")
    ui.wait("the two-hop local graph around the talk passage", lambda nodes:
            "Depth 2" in nodes.get("graph-depth", ("", ""))[1]
            and methods_capture_node in nodes and isolated_node not in nodes and methods_note_node not in nodes)
    ui.press("graph-depth-increase")
    ui.wait("the methods note at depth three", lambda nodes:
            "Depth 3" in nodes.get("graph-depth", ("", ""))[1] and methods_note_node in nodes)

    chip_prefix = f"graph-citation-{CAPTURE}-{SOURCE}-page-2-"

    def page_chip(nodes):
        return next((node for identifier, node in nodes.items() if identifier.startswith(chip_prefix)), None)

    def zoom_value(nodes):
        return ui.run("get", nodes["graph-zoom"][0], "value").strip() if "graph-zoom" in nodes else None

    nodes = ui.wait("the fitted graph and page-2 citation", lambda nodes:
                    "graph-zoom" in nodes and page_chip(nodes) is not None)
    graph_checks.settled_center(ui, methods_capture_node)
    nodes = ui.wait("settled page-2 citation", lambda nodes: page_chip(nodes) is not None)
    fitted_zoom = zoom_value(nodes)
    fitted_chip_frame = element_frame(page_chip(nodes))
    ui.press("graph-zoom-in")
    nodes = ui.wait("zoom to change the citation frame", lambda nodes:
                    page_chip(nodes) is not None and element_frame(page_chip(nodes)) != fitted_chip_frame
                    and zoom_value(nodes) not in (None, fitted_zoom))
    zoomed = zoom_value(nodes)
    ui.press("graph-fit")
    ui.wait("Fit to reset zoom and place the citation in its fitted position", lambda nodes:
            page_chip(nodes) is not None and element_frame(page_chip(nodes)) == fitted_chip_frame
            and zoom_value(nodes) == fitted_zoom)

    ui.press("graph-zoom-in")
    ui.wait_value("graph-zoom", zoomed, "the zoomed graph before leaving its tab")
    ui.press(f"select-tab-{checklist}")
    ui.active_note(checklist)
    ui.press("navigate-back")
    ui.wait("the same local graph after visiting a different note", lambda nodes:
            zoom_value(nodes) == zoomed and methods_note_node in nodes and isolated_node not in nodes)
    ui.press(f"select-tab-{talk}")
    ui.active_note(talk)
    wait_for_cited_page(ui, 1)
    ui.wait_editor(draft, "the draft intact when returning to the note tab")
    ui.press("select-graph-tab")
    ui.wait("the restored graph scope, depth, and zoom", lambda nodes:
            "Depth 3" in nodes.get("graph-depth", ("", ""))[1] and methods_note_node in nodes
            and isolated_node not in nodes and zoom_value(nodes) == zoomed)
    ui.press("graph-fit")
    nodes = ui.wait("the visible, fitted page-2 citation", lambda nodes:
                    page_chip(nodes) is not None and zoom_value(nodes) == fitted_zoom)
    chip = page_chip(nodes)
    check('role="AXButton"' in chip[1], "The graph citation is not exposed as a button.")
    x, y, width, height = element_frame(chip)
    check(width > 0 and height > 0, "The page-2 citation has an empty hit area.")
    ui.run("click", str(x + width / 2), str(y + height / 2))
    ui.active_note(talk)
    wait_for_cited_page(ui, 2)
    ui.wait("the reader after clicking the rendered citation", lambda nodes: "graph-scope" not in nodes)
    ui.wait_editor(draft, "the draft beside page 2 after clicking the graph citation")
    ui.press("navigate-back")
    ui.wait("Back to the fitted local graph", lambda nodes:
            "Depth 3" in nodes.get("graph-depth", ("", ""))[1] and methods_note_node in nodes
            and isolated_node not in nodes and zoom_value(nodes) == fitted_zoom)
    ui.press("navigate-forward")
    wait_for_cited_page(ui, 2)
    ui.wait_editor(draft, "the draft after Forward to the graph citation")
    print("Global and local graph scopes, depth, Fit, camera persistence, and a pointer click on page 2 passed.",
          flush=True)

    def talk_passage_in_pdf(nodes):
        if "source-passages" not in nodes:
            return None
        return next((row for identifier, row in ui.library_rows(nodes["source-passages"][0])
                     if identifier == talk_result and "Opens page 1" in row[1]), None)

    ui.press("open-source-passages")
    nodes = ui.wait("the talk passage under the PDF's saved-passage list",
                    lambda nodes: talk_passage_in_pdf(nodes) is not None)
    ui.run("press", talk_passage_in_pdf(nodes)[0])
    wait_for_cited_page(ui, 1)
    ui.wait("the saved-passage list to close", lambda nodes: "source-passages" not in nodes)
    ui.wait_editor(draft, "the draft after reopening page 1 from the PDF's saved passages")
    print("The PDF's saved-passage list reopened page 1 and preserved the draft.", flush=True)

    ui.press("select-graph-tab")
    ui.path("graph-scope")
    ui.press("show-files")
    ui.path("vault-file-tree")
    ui.press(f"open-{outline}")
    ui.active_note(outline)
    ui.wait("the note after opening a file from the graph", lambda nodes: "graph-scope" not in nodes)
    ui.press("select-graph-tab")
    ui.path("graph-scope")
    ui.press("show-search")
    ui.wait_value("search-field", query, "the search query retained while navigating")
    ui.press(talk_result)
    ui.active_note(talk)
    wait_for_cited_page(ui, 1)
    ui.wait("the draft in the reader with the graph tab still open", lambda nodes:
            "graph-scope" not in nodes and "editor-dirty" in nodes and "select-graph-tab" in nodes)
    ui.wait_editor(draft, "the same unsaved draft after returning from the graph through Search")
    ui.press("close-graph-tab")
    ui.wait("the background graph tab to close", lambda nodes: "select-graph-tab" not in nodes)
    ui.press("open-note-details")
    ui.press("open-local-graph")
    ui.wait("Connections to open a fresh two-hop local graph", lambda nodes:
            "Depth 2" in nodes.get("graph-depth", ("", ""))[1]
            and methods_capture_node in nodes and isolated_node not in nodes)
    ui.run("key", "w", "command")
    ui.active_note(talk)
    ui.wait_editor(draft, "the draft restored after closing its local graph")
    marker = "Caret check. "
    ui.run("focus", ui.path("markdown-editor"))
    ui.run("type", marker)
    ui.wait_editor(draft.replace(anchor, marker + anchor, 1), "typing at the preserved insertion point")
    ui.run("key", "z", "command")
    ui.wait_editor(draft, "undoing only the post-graph edit")
    ui.run("key", "z", "command")
    ui.wait_editor(preview, "undoing the original pre-graph edit")
    check((vault / talk).read_bytes() == original, "Navigation wrote the unsaved passage to disk.")
    print("Files and Search returned from the graph, preserved folder expansion and query, and left the draft unsaved.",
          flush=True)

    ui.press("open-note-details")
    ui.press("open-local-graph")
    ui.wait("the talk passage's local graph ready for explanation", lambda nodes:
            "graph-explain-connection" in nodes and methods_capture_node in nodes)
    ui.press("graph-explain-connection")
    ui.path("graph-cancel-explanation")
    ui.press(f"select-tab-{checklist}")
    ui.active_note(checklist)
    ui.press("open-note-details")
    ui.press("open-local-graph")
    ui.wait("the isolated checklist's local graph with explanation selection cleared", lambda nodes:
            "Depth 2" in nodes.get("graph-depth", ("", ""))[1]
            and {isolated_node, "graph-explain-connection"}.issubset(nodes)
            and methods_capture_node not in nodes and "graph-cancel-explanation" not in nodes)
    ui.press(isolated_node)
    ui.active_note(checklist)
    ui.wait("opening the checklist from its graph with the graph tab in the background", lambda nodes:
            "graph-scope" not in nodes and "select-graph-tab" in nodes)
    ui.press(f"select-tab-{talk}")
    ui.active_note(talk)
    ui.press("select-graph-tab")
    ui.wait("the talk passage's local graph without the old explanation selection", lambda nodes:
            {methods_capture_node, "graph-explain-connection"}.issubset(nodes)
            and "graph-cancel-explanation" not in nodes)
    print("Switching note tabs cleared the graph explanation selection and opened the checklist's local graph.",
          flush=True)


def exercise_capture_preview(ui, vault):
    capture = CAPTURE
    source = vault / SOURCE
    source_bytes = source.read_bytes()
    stored_bytes = (vault / capture).read_bytes()
    stored_text = stored_bytes.decode("utf-8")
    reason = "Might fit my methods chapter"
    quote = "record the sampling window"
    citation = "Field Reading Notes, p. 2"

    ui.press("folder-Inbox")
    ui.press(f"open-{capture}")
    ui.active_note(capture)
    wait_for_cited_page(ui)
    preview = ui.editor_value()
    check(all(part in preview for part in (reason, quote, citation)),
          "Live Preview omitted the reason, quote or citation label.")
    hidden = ("\n---\n", "id:", "captured_at:", "captured_with:", "../Sources/", "Field%20Reading%20Notes.pdf", "#page=2")
    check(not any(part in preview for part in hidden), "Live Preview exposed front matter or the link destination.")

    nodes = ui.wait("the collapsed Properties control", lambda nodes: "note-properties-toggle" in nodes)
    check("note-properties" not in nodes, "The capture initially showed expanded Properties.")
    ui.press("note-properties-toggle")
    nodes = ui.wait("the expanded note Properties", lambda nodes: "note-properties" in nodes)
    check(any("Observation protocol" in line for _, line in ui.subtree(nodes["note-properties"][0])),
          "Properties omitted the capture context.")
    ui.press("note-properties-toggle")
    ui.wait("the Properties to collapse", lambda nodes:
            "note-properties-toggle" in nodes and "note-properties" not in nodes)
    ui.wait_editor(preview, "the same Live Preview after toggling Properties")

    ui.press("close-pdf")
    ui.wait("the editor without the PDF pane", lambda nodes:
            "markdown-editor" in nodes and "close-pdf" not in nodes and "page-number" not in nodes)
    ui.active_note(capture)
    ui.wait_editor(preview, "the same note after closing the PDF")
    ui.click_citation(citation)
    wait_for_cited_page(ui)
    ui.active_note(capture)
    ui.wait_editor(preview, "the same note after clicking its citation")
    check((vault / capture).read_bytes() == stored_bytes, "Opening the citation changed the note on disk.")
    check(source.read_bytes() == source_bytes, "Opening the citation changed the original PDF.")
    print("Collapsed and expanded Properties, adjacent PDF at page 2, reader close and inline citation click passed.",
          flush=True)

    addition = "For the methods chapter. "
    edited_text = stored_text.replace(reason, addition + reason, 1)
    edited_preview = preview.replace(reason, addition + reason, 1)
    ui.type_before(reason, addition)
    ui.wait_editor(edited_preview, "the edited capture in Live Preview")
    ui.path("editor-dirty")
    ui.set_editor_mode("Source", "source-mode")
    ui.wait_editor(edited_text, "the full Markdown draft including the front matter and citation destination")
    ui.path("editor-dirty")
    check((vault / capture).read_bytes() == stored_bytes, "Switching editor modes saved the draft prematurely.")
    ui.set_editor_mode("Live Preview", "live-preview-mode")
    ui.wait_editor(edited_preview, "the draft after returning to Live Preview")
    ui.press("save-note")
    ui.wait("the preview edit saved without altering the original front matter or citation", lambda nodes:
            "editor-dirty" not in nodes and (vault / capture).read_bytes() == edited_text.encode("utf-8"))
    check(source.read_bytes() == source_bytes, "Saving the edited capture changed the original PDF.")
    print("Live Preview edit, lossless Source mode round trip and exact capture save passed.", flush=True)


def exercise_property_values(ui, vault, other_tab):
    note = vault / CAPTURE
    inbox = note.parent
    citation = "Field Reading Notes, p. 2"
    source = vault / SOURCE
    source_bytes = source.read_bytes()
    initial_bytes = note.read_bytes()
    preview = ui.editor_value()
    original_context = "Thesis/Methods/Observation protocol.md"
    new_context = "Projects/Talk/Opening outline.md"
    after_shortcut = initial_bytes.decode("utf-8").replace(
        f'captured_with: "{original_context}"', f'captured_with: "{new_context}"', 1,
    )

    ui.press("note-properties-toggle")
    ui.edit_property("captured_with", original_context, new_context)
    ui.path("editor-dirty")
    check(note.read_bytes() == initial_bytes, "Typing in Properties wrote before Save.")
    inbox_before = set(inbox.glob("*.md"))
    ui.run("key", "s", "command")
    ui.wait("Command-S with the property field active to write the exact Markdown", lambda nodes:
            "editor-dirty" not in nodes and note.read_bytes() == after_shortcut.encode("utf-8"))
    check(set(inbox.glob("*.md")) == inbox_before, "Command-S captured a new passage.")
    ui.wait_editor(preview, "the same body after saving a property")
    wait_for_cited_page(ui)

    body_anchor = "Might fit my methods chapter"
    body_addition = "Draft insertion. "
    edited_preview = preview.replace(body_anchor, body_addition + body_anchor, 1)
    ui.type_before(body_anchor, body_addition)
    ui.wait_editor(edited_preview, "the body draft before a property edit")
    ui.edit_property("review_status", "pending", "reviewed")
    ui.run("key", "z", "command")
    field = ui.wait_value("note-property-value-review_status", "pending", "Undo in the focused property")
    check(ui.run("get", field, "focused").strip() == "1", "Undo moved focus away from the property.")
    ui.run("key", "z", "command", "shift")
    field = ui.wait_value("note-property-value-review_status", "reviewed", "Redo in the focused property")
    check(ui.run("get", field, "focused").strip() == "1", "Redo moved focus away from the property.")
    ui.press(f"select-tab-{other_tab}")
    ui.active_note(other_tab)
    ui.press(f"select-tab-{CAPTURE}")
    ui.active_note(CAPTURE)
    ui.wait_value("note-property-value-review_status", "reviewed", "the unsaved property after switching tabs")
    check(note.read_bytes() == after_shortcut.encode("utf-8"), "Switching tabs wrote the property draft before Save.")
    wait_for_cited_page(ui)

    ui.run("focus", ui.path("markdown-editor"))
    ui.run("key", "z", "command")
    ui.wait_value("note-property-value-review_status", "pending", "Undo to revert the most recent property edit")
    ui.wait_editor(edited_preview, "the body draft after Undo reverted the property")
    ui.run("key", "z", "command")
    ui.wait_editor(preview, "a second Undo to remove the preceding body insertion")
    ui.run("key", "z", "command", "shift")
    ui.wait_editor(edited_preview, "Redo to restore the body insertion")
    ui.run("key", "z", "command", "shift")
    ui.wait_value("note-property-value-review_status", "reviewed", "a second Redo to restore the property")

    ui.edit_property("captured_with", new_context, other_tab)
    ui.set_editor_mode("Source", "source-mode")
    expected = after_shortcut.replace(
        f'captured_with: "{new_context}"', f'captured_with: "{other_tab}"', 1,
    ).replace(REVIEW_STATUS, REVIEW_STATUS.replace("pending", "reviewed", 1), 1).replace(
        body_anchor, body_addition + body_anchor, 1,
    )
    ui.wait_editor(expected, "Source mode with both property edits, the body draft and the original citation")
    check(note.read_bytes() == after_shortcut.encode("utf-8"), "Switching modes wrote the property draft before Save.")
    ui.set_editor_mode("Live Preview", "live-preview-mode")
    ui.wait_editor(edited_preview, "the body draft after returning from Source mode")
    ui.press("save-note")
    ui.wait("the exact Markdown after the Properties round trip", lambda nodes:
            "editor-dirty" not in nodes and note.read_bytes() == expected.encode("utf-8"))
    ui.press("close-pdf")
    ui.wait("the closed reader", lambda nodes: "close-pdf" not in nodes)
    ui.click_citation(citation)
    wait_for_cited_page(ui)
    ui.active_note(CAPTURE)

    ui.edit_property("review_status", "reviewed", "queued")
    ui.path("editor-dirty")
    ui.run("key", "s", "command", "shift")
    ui.wait("Shift-Command-S with a property field active to capture a passage", lambda _:
            set(inbox.glob("*.md")) > inbox_before)
    new_passages = set(inbox.glob("*.md")) - inbox_before
    check(len(new_passages) == 1, "Shift-Command-S captured more than one passage.")
    passage = new_passages.pop()
    ui.active_note(passage.relative_to(vault).as_posix())
    check("#page=2" in passage.read_text(encoding="utf-8"), "The captured passage lost its page citation.")
    check(note.read_bytes() == expected.encode("utf-8"), "Shift-Command-S saved the original note draft.")
    ui.press(f"select-tab-{CAPTURE}")
    ui.active_note(CAPTURE)
    ui.path("editor-dirty")
    ui.edit_property("review_status", "queued", "reviewed")
    ui.wait("the original note returned to its saved property values", lambda nodes: "editor-dirty" not in nodes)
    check(source.read_bytes() == source_bytes, "Editing Properties changed the original PDF.")
    print("Editable capture and custom properties, distinct focused save shortcuts, tab and mode drafts, "
          "shared Undo and Redo, exact Markdown and page 2 passed.",
          flush=True)


def exercise_capture_property_controls(ui, vault):
    note = vault / CAPTURE
    original = note.read_bytes()
    preview = ui.editor_value()
    source = vault / SOURCE
    source_bytes = source.read_bytes()
    nodes = ui.wait("the locked history identity on the capture", lambda nodes: "note-history-id" in nodes)
    check("remove-note-property-id" not in nodes, "The capture's history ID could be removed.")

    ui.add_property("topic")
    ui.wait_value("note-property-value-topic", "", "the new empty capture property")
    ui.wait_editor(preview, "the same capture body and citation while adding a property")
    wait_for_cited_page(ui)
    check(note.read_bytes() == original, "Adding a capture property wrote before Save.")
    updated = original.replace(b"\n---\n\n", b"\ntopic:\n---\n\n", 1)
    ui.save_exact(note, updated, "the new property and original capture saved exactly")
    ui.press("remove-note-property-topic")
    ui.wait_editor(preview, "the same capture body and citation while removing a property")
    wait_for_cited_page(ui)
    ui.save_exact(note, original, "the removal to restore the original capture Markdown exactly")
    check(source.read_bytes() == source_bytes, "The structural property edits changed the original PDF.")
    ui.press("remove-note-property-captured_at")
    without_date = b"".join(line for line in original.splitlines(keepends=True)
                            if not line.startswith(b"captured_at:"))
    ui.save_exact(note, without_date, "the capture date removed while keeping the original note ID")
    ui.press("close-note")
    ui.wait("the capture tab to close", lambda nodes: f"select-tab-{CAPTURE}" not in nodes)
    ui.press(f"open-{CAPTURE}")
    ui.active_note(CAPTURE)
    ui.press("note-properties-toggle")
    nodes = ui.wait("the stored history ID on the reopened note", lambda nodes: "note-history-id" in nodes)
    check("remove-note-property-id" not in nodes, "Removing a capture date unlocked its recorded history ID.")
    print("Adding and removing a capture property kept the history ID, citation and adjacent page 2.", flush=True)


def exercise_external_edit(ui, vault, name):
    draft = "Open draft from the FolioWeft editor."
    ui.run("focus", ui.path("markdown-editor"))
    ui.run("type", draft)
    ui.wait_editor(draft, "the second draft in the editor")
    ui.path("editor-dirty")
    check_save_copy(ui, vault, name, draft, draft.encode("utf-8"))


def check_save_copy(ui, vault, name, draft, source):
    note = vault / name
    disk = b"# Edited outside FolioWeft\n"
    ui.run("activate")
    ui.verify_vault()
    with os.fdopen(os.open(note, os.O_WRONLY | os.O_TRUNC | os.O_NOFOLLOW), "wb") as file:
        file.write(disk)
    ui.press("save-note")
    alert = "changed on disk. Reload the file or save the draft as a copy."
    ui.wait("the rejected-save alert", lambda _: alert in ui.last_tree)
    check(note.read_bytes() == disk, "The conflicting save overwrote the external edit.")
    ui.press("action-button-1")
    ui.wait("the editor conflict after dismissing the alert", lambda nodes:
            "editor-conflict" in nodes and alert not in ui.last_tree)
    ui.wait_editor(draft, "the draft after the conflicting save")

    ui.press("save-editor-copy")
    copy = f"{Path(name).stem} (copy).md"
    ui.active_note(copy)
    ui.wait_editor(draft, "the draft in the copy")
    check((vault / copy).read_bytes() == source, "The copy did not preserve the draft.")
    check(note.read_bytes() == disk, "Saving a copy changed the externally edited original.")
    ui.press(f"select-tab-{name}")
    ui.active_note(name)
    ui.wait_editor(disk.decode("utf-8"), "the external edit in the original tab")
    print("Conflicting save protected the disk edit, and Save a Copy preserved the draft.", flush=True)


def add_graph_fixture(vault):
    folder = vault / "Fieldwork"
    folder.mkdir()
    for group in range(12):
        hub = f"Station {group:02}"
        links = [f"[[Station {(group + 1) % 12:02}]]"]
        if group % 3 == 0:
            links.append("[[Station 05]]")
        (folder / f"{hub}.md").write_text("\n".join(links))
        for item in range(30):
            body = f"[[{hub}]]"
            if item % 3 == 0:
                body += f"\n[[Sample {group:02}-{item+1:02}]]"
            (folder / f"Sample {group:02}-{item:02}.md").write_text(body)


def window_image(ui, name, identifier=None):
    root = [ui.path(identifier).split("/", 1)[0]] if identifier else []
    window = ui.run("window-id", *root).strip()
    check(window.isdigit() and int(window) > 0, "Invalid native window.")
    image = ui.marker.parents[2] / name
    subprocess.run(["/usr/sbin/screencapture", "-x", "-o", "-l", window, str(image)], check=True, timeout=10)
    print(f"Captured {image}", flush=True)


def exercise_map(ui, capture, hover):
    ui.active_note("Reading checklist.md")
    ui.run("activate")
    print(ui.run("workspace").strip(), flush=True)
    ui.press("open-vault-graph")
    ui.path("graph-fit")
    ui.wait("active note and PDF citation controls on the overview", lambda nodes:
            "graph-node-Reading checklist.md" in nodes and "graph-overview-hint" in nodes
            and all(any(key.startswith("graph-citation-") and f"-page-{page}-" in key for key in nodes)
                    for page in [1, 2]))
    if hover or capture:
        graph_checks.settled_center(ui, "graph-node-Reading checklist.md")
    if hover:
        # Clear any highlight left by a previous run before measuring a new one.
        x, y, w, h = element_frame(ui.wait("graph settings", lambda nodes:
                                         "graph-settings" in nodes)["graph-settings"])
        ui.run("hover", str(x + w / 2), str(y + h / 2))
        ui.wait("neutral overview", lambda nodes: "graph-hover-label" not in nodes)
    if capture:
        window_image(ui, "map.png", "reader")
    if hover:
        ui.run("hover", *hover)
        hovered = ui.run("get", ui.path("graph-hover-label"), "value").strip()
        check(re.fullmatch(r"Station \d\d", hovered), f"Expected a station, hovered {hovered}")
        if capture:
            window_image(ui, "hover.png", "reader")
        graph_checks.point(ui, "graph-settings", "hover")
    ui.press("graph-settings")
    ui.press("graph-add-group")
    ui.run("focus", ui.path("graph-group-query"))
    ui.run("type", "Station")
    ui.wait_value("graph-group-query", "Station", "the color group")
    ui.press("graph-show-orphans")
    ui.press("graph-show-pdfs")
    ui.press("graph-show-arrows")
    ui.run("focus", ui.path("graph-filter-query"))
    ui.run("type", "Station")
    ui.wait("the twelve linked stations", lambda nodes:
            len([key for key in nodes if key.startswith("graph-node-") and key.endswith(".md")]) == 12
            and "graph-node-Fieldwork/Station 05.md" in nodes and "graph-clear-filter" in nodes)
    ui.press("graph-settings")
    ui.wait("closed graph settings", lambda nodes: "graph-filter-query" not in nodes)
    if capture:
        window_image(ui, "stations.png", "reader")
    ui.press("graph-settings")
    ui.press("graph-reset")
    ui.press("graph-settings")
    ui.wait("unfiltered overview", lambda nodes:
            "graph-clear-filter" not in nodes and "graph-filter-query" not in nodes
            and "graph-overview-hint" in nodes)
    print("Graph grouping, display controls, label filtering and reset passed.", flush=True)
    if hover:
        # Re-enter from the toolbar once the closing popover has yielded the window.
        if capture:
            window_image(ui, "refit.png", "reader")
        graph_checks.point(ui, "graph-settings", "hover")
        ui.run("hover", *hover)
        ui.wait_value("graph-hover-label", hovered, "the same station after resetting the graph")
        ui.run("click", *hover)
        ui.wait("the station under the pointer", lambda nodes:
                f"select-tab-Fieldwork/{hovered}.md" in nodes
                and "graph-scope" not in nodes)
        ui.active_note(f"Fieldwork/{hovered}.md")
        print(f"Hovering and opening the same overview hub ({hovered}) passed.", flush=True)


def main(*, history_editor=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--keep-vault", action="store_true", help="keep the vault and logs after a successful check")
    journey = parser.add_mutually_exclusive_group()
    binaries = parser.add_mutually_exclusive_group()
    binaries.add_argument("--build", action="store_true", help="incrementally build the app and driver in .build/checks")
    binaries.add_argument("--delivery", type=Path, help="directory inside .build containing FolioWeft.app and acceptance-ui")
    parser.add_argument("--appearance", choices=("Dark", "Light"), help="override appearance for this process")
    journey.add_argument("--editor-layout", action="store_true", help="edit in both modes alone and beside a PDF")
    journey.add_argument("--formatting", action="store_true", help="exercise the editor formatting controls")
    journey.add_argument("--editor-reopen", action="store_true", help="check a formatted capture after an index rebuild")
    journey.add_argument("--editor-advanced", dest="editor_advanced", action="store_const", const="toolbar",
                         help="check the toolbar in one launch at normal window sizes")
    journey.add_argument("--editor-advanced-full", dest="editor_advanced", action="store_const", const="full",
                         help="also check painting, tables, links, customization and relaunch")
    journey.add_argument("--editor-settings", action="store_true", help="customize and relaunch an isolated delivery")
    journey.add_argument("--optional-tools", action="store_true", help="manage templates, check PDF references, filter and disable both tools")
    journey.add_argument("--vault-search", action="store_true", help="exercise the search panel, dismissal and passage jumps")
    journey.add_argument("--files-search", action="store_true", help="search over the expanded file tree in the background")
    journey.add_argument("--editor-long", action="store_true", help="edit a long note with 600 links")
    journey.add_argument("--editor-tools", action="store_true", help="use the paragraph, overflow and vault link controls")
    journey.add_argument("--editor-window", action="store_true", help="move a live editor between windows and verify independent saves")
    journey.add_argument("--editor-reader", action="store_true", help="pin a capture beside the reader, add a comment and recover a conflict")
    journey.add_argument("--editor-writing", action="store_true", help="edit a field journal and follow headings, blocks and PDF links")
    journey.add_argument("--editor-links", action="store_true", help="complete a typed wikilink in both editing windows")
    journey.add_argument("--editor-scale", action="store_true", help="resize both documents and change the note's type size")
    journey.add_argument("--editor-stress", action="store_true", help="exercise Advanced on a megabyte of linked Markdown")
    parser.add_argument("--compact", action="store_true", help="resize the editor check to 1024 × 700 points")
    parser.add_argument("--built-in", action="store_true", help="center the editor, discovery, history or graph window on the built-in display")
    journey.add_argument("--map", action="store_true", help="open a synthetic multi-cluster graph")
    journey.add_argument("--nodes", action="store_true", help="inspect and navigate a mixed graph with duplicate headings")
    journey.add_argument("--graph-3d", nargs="?", const="reading", choices=("reading", "launch", "mixed", "deep", "2000", "50000"),
                         help="check the 3D graph using the toolbar, a direct launch or a generated example")
    parser.add_argument("--background-graph", action="store_true",
                        help="use only the verified 3D window's AX controls, without focus, shortcuts or pointer checks")
    parser.add_argument("--images", action="store_true", help="capture test windows for journeys with visual checks")
    parser.add_argument("--hover-at", nargs=2, metavar=("X", "Y"), help="known station center in screen points for --map")
    journey.add_argument("--local-filing", action="store_true", help="test a visible suggestion from local LM Studio")
    journey.add_argument("--offline-filing", action="store_true", help="test manual filing with the local server off")
    journey.add_argument("--review-safety", action="store_true", help="test stale citations and duplicate IDs in the background")
    journey.add_argument("--navigation", action="store_true",
                        help="run the Search, reader, and graph journey instead of the editing walkthrough")
    journey.add_argument("--resume", action="store_true", help="quit, reopen, interrupt and recover an unsaved draft")
    journey.add_argument("--welcome", action="store_true", help="open, switch and forget recent vaults")
    journey.add_argument("--quick-capture", action="store_true", help="capture text, find a passage and link it")
    journey.add_argument("--connections", action="store_true", help="connect a new idea to an existing passage")
    journey.add_argument("--discovery", action="store_true", help="find, follow and compare notes in a synthetic vault")
    journey.add_argument("--comparison", action="store_true", help="check the two previews and draft in the background, without keyboard or model checks")
    journey.add_argument("--history", action="store_true", help="review a missing passage after a rename and relaunch")
    options = parser.parse_args()
    if options.background_graph and (not options.graph_3d or options.graph_3d == "launch"):
        parser.error("--background-graph requires --graph-3d and cannot check a foreground quit and relaunch")
    discovery = options.discovery or options.comparison
    editor_check = (options.editor_layout or options.formatting or options.editor_reopen or options.optional_tools
                    or options.vault_search or options.files_search
                    or options.editor_settings or options.editor_advanced or options.editor_long or options.editor_tools or options.editor_window
                    or options.editor_writing or options.editor_links or options.editor_scale or options.editor_stress or options.editor_reader)
    if options.compact and not (editor_check or options.graph_3d):
        parser.error("--compact requires an editor or 3D graph journey")
    center_reader = (options.resume or options.welcome or options.quick_capture
                     or options.map or options.review_safety or options.graph_3d)
    if options.built_in and not (editor_check or discovery or options.history or options.nodes or options.navigation or center_reader):
        parser.error("--built-in requires an editor, comparison, discovery, history, navigation, capture or graph journey")
    if options.images and not (options.navigation or options.resume or options.welcome or options.map or options.nodes or discovery
                               or options.history or options.local_filing or options.offline_filing or options.graph_3d or editor_check):
        parser.error("--images requires a journey with window captures")
    if options.hover_at and not options.map:
        parser.error("--hover-at requires --map")
    root = Path(__file__).resolve().parents[1]
    build = root / ".build"
    check(not build.is_symlink(), "Use a real .build directory inside the checkout.")
    # Serialize packaging too. Never replace a running check's binary or driver.
    build.mkdir(exist_ok=True)
    desktop = (build / "workspace-check.lock").open("a")
    fcntl.flock(desktop, fcntl.LOCK_EX)
    if options.build:
        from check import prepare_workspace
        delivery = prepare_workspace()
    else:
        delivery = options.delivery.resolve(strict=True) if options.delivery else build
    check(delivery.is_relative_to(build), "Use a delivery under this checkout's .build.")
    bundle = delivery / "FolioWeft.app"
    executable = bundle / "Contents/MacOS/FolioWeft"
    driver = delivery / "acceptance-ui"
    if options.editor_settings or options.editor_advanced or options.editor_scale or options.history or options.optional_tools:
        identifier = plistlib.loads((bundle / "Contents/Info.plist").read_bytes())["CFBundleIdentifier"]
        check(delivery != build and identifier == "local.folioweft.reader." + delivery.name,
              "Use an isolated build with separate preferences for this check.")
    for binary in (executable, driver):
        check(binary.is_file() and binary.resolve() == binary and os.access(binary, os.X_OK),
              f"Build the executable first: {binary}")

    run_directory = Path(tempfile.mkdtemp(prefix="workspace-check-", dir=build))
    run_directory_identity = run_directory.lstat()
    # An external editor must be able to identify this particular test
    # window using the new vault's name before sending any input.
    vault_name = "FW-Edition-" + run_directory.name[-8:] if options.history and history_editor else "Reading Vault"
    vault = run_directory / vault_name
    if not options.history:
        example = root / ("Examples/Concepts" if discovery else "Examples/Reading Vault")
        check(example.is_dir() and example.resolve() == example and not any(p.is_symlink() for p in example.rglob("*")),
              "The test fixture must contain only local files and folders.")
    marker = vault / ".folioweft/disposable"
    if options.history:
        marker.parent.mkdir(parents=True)
        marker.touch(exist_ok=False)
        (vault / "Fieldwork").mkdir()
        (vault / "Idea.md").write_text("Hydrophone battery\n", encoding="utf-8")
        for i in range(1, 8):
            (vault / f"Fieldwork/Match {i:02d}.md").write_text("Hydrophone battery assembly\n", encoding="utf-8")
        sentence = ("The field recorder can run for three days.\n\n"
                    "A single charge does last through the longest night at the reed bed.")
        (vault / "Fieldwork/Marsh.md").write_text(
            "---\nid: 54860c39-e952-4812-9582-ffb90a930580\n---\n" + sentence, encoding="utf-8")
        (vault / "Fieldwork/Plain.md").write_text(sentence, encoding="utf-8")
        (vault / "Archive").mkdir()
        (vault / "Fieldwork/Wren.md").write_text(
            "The wren sang in the hedge just before the morning survey.", encoding="utf-8")
        (vault / "Fieldwork/Observations.md").write_text(
            "---\nid: a355a58e-dc49-4309-960c-761562338487\n---\n"
            "Field trip\n\nThe blue heron returned to the marsh in the late afternoon.", encoding="utf-8")
        (vault / "Fieldwork/Field report.md").write_text(
            "---\nid: 4bb161db-eda2-4126-ad54-f5ace130b6a5\n---\n"
            "Field trip\n\nEarly report\n\nA crane and\n\n"
            "the blue heron returned to the marsh in the late afternoon\n\nEnd", encoding="utf-8")
    elif discovery:
        shutil.copytree(example, vault)
        marker.parent.mkdir()
        marker.touch(exist_ok=False)
    else:
        shutil.copytree(example, vault)
        marker.touch(exist_ok=False)
        if options.files_search:
            with (vault / SPEAKER_NOTE).open("x", encoding="utf-8") as note:
                note.write(SPEAKER_TEXT)
        if options.resume:
            with (vault / "Reading checklist.md").open("a", encoding="utf-8") as note:
                for i in range(150):
                    note.write(f"\nReading entry {i}. Note the details of the sampling window.\n")
        if options.vault_search:
            survey = vault / "Survey"
            survey.mkdir()
            (survey / "Legacy.md").write_bytes(b"\xff")
            (survey / "Field log.md").write_text(
                "# Station observations\n\nThe first transect follows the [coast](../Sources/Field%20Reading%20Notes.pdf#page=1).\n\n"
                "The second transect crosses the [inlet](../Sources/Field%20Reading%20Notes.pdf#page=2).\n",
                encoding="utf-8")
            (survey / "Appendix.md").write_text(
                "# What we learned about instrument placement and visibility after a week in the estuary with shifting tides\n\n"
                "Repeat the transect at low tide.\n", encoding="utf-8")
            for i in range(1, 106):
                (survey / f"Station {i:03}.md").write_text(
                    f"# Mooring log\n\nReadings from station {i:03} before the tide turned.\n", encoding="utf-8")
        if options.optional_tools:
            (vault / FIELD_NOTE).write_text(
                "---\ntags: [fieldwork, sampling]\nreview_status: reviewed\n---\n"
                "Compare [the setup](Sources/Field%20Reading%20Notes.pdf#page=1) "
                "with [the sampling window](Sources/Field%20Reading%20Notes.pdf#page=2).\n", encoding="utf-8")
        if options.map:
            add_graph_fixture(vault)
        if options.nodes or options.graph_3d == "mixed":
            graph_checks.add_nodes(vault)
        if options.graph_3d == "mixed":
            from graph_depth_checks import add_station_route
            add_station_route(vault)
        if options.graph_3d in ("2000", "50000"):
            from graph_example import populate
            populate(vault, int(options.graph_3d))
        if options.graph_3d == "deep":
            from graph_example import populate_deep
            populate_deep(vault)
        if options.connections:
            (vault / "Idea.md").write_bytes(b"How should we record the sampling window?\n")
            (vault / "Unreadable.md").write_bytes(b"\xff")
        if options.editor_long:
            editor_checks.add_long_note(vault)
        if options.editor_writing or options.editor_links or options.editor_advanced:
            writing_checks.add_journal(vault)
        if options.editor_links:
            with (vault / "Projects" / writing_checks.LOG).open("xb") as duplicate:
                duplicate.write(b"# Other field log\n")
        if options.editor_stress:
            writing_checks.add_large_note(vault)
        capture = vault / CAPTURE
        markdown = capture.read_bytes()
        front_matter_end = b"\n---\n\n"
        check(markdown.startswith(b"---\n") and markdown.count(front_matter_end) == 1,
              "The example capture is missing its expected front matter.")
        capture.write_bytes(markdown.replace(front_matter_end, f"\n{REVIEW_STATUS}\n---\n\n".encode("utf-8"), 1))
    command = [str(executable.resolve(strict=True)), "--vault", str(vault), "-ApplePersistenceIgnoreState", "YES"]
    if options.graph_3d in ("launch", "deep", "2000", "50000"):
        command.append("--graph-3d")
    if options.welcome:
        # Identify this check's exact process even when launching without a vault.
        command[1:3] = ["-FolioWeftCheckID", run_directory.name]
    if options.appearance:
        command.extend(["-workspaceAppearance", options.appearance])
    if options.editor_stress or options.editor_scale:
        # Exercise both rows without changing the saved toolbar preferences.
        command.extend(["-advancedFormatBar", "YES", "-formatBarVisible", "YES"])
    log = run_directory / "app.log"
    stdout = run_directory / "app-stdout.log"
    log.touch(exist_ok=False)
    stdout.touch(exist_ok=False)
    ui = Workspace(None, str(driver), command, marker)
    ui.use_built_in = options.built_in
    ui.background = options.comparison or options.review_safety or options.files_search or options.background_graph
    if options.editor_stress or options.graph_3d == "50000":
        ui.wait_timeout = 45
    # Check for interruption between bounded operations so a signal cannot unwind cleanup itself.
    signal.signal(signal.SIGINT, ui.handle_interrupt)
    signal.signal(signal.SIGTERM, ui.handle_interrupt)
    print(f"Executable: {command[0]}\nDisposable vault: {vault}", flush=True)
    signature = hashlib.sha256(executable.read_bytes()).hexdigest()
    print(f"SHA-256: {signature}", flush=True)

    def launch():
        ui.check_interrupt()
        ui.verify_vault()
        check(hashlib.sha256(executable.read_bytes()).hexdigest() == signature, "Delivery changed between launches.")
        ui.process = None
        ui.saw_window = False
        # Every vault now has local workspace storage. Keep it with the
        # disposable example, including across relaunches in one check.
        environment = ["--env", f"CFFIXED_USER_HOME={run_directory}"]
        if ui.background:
            environment.append("-g")
        subprocess.run(
            ["/usr/bin/open", "-n", *environment, "--stderr", str(log), "--stdout", str(stdout), str(bundle), "--args", *command[1:]],
            check=True, timeout=10,
        )
        ui.check_interrupt()
        ui.process = find_launched_app(command)
        ui.check_interrupt()
        ui.verify_process()
        print(f"FolioWeft PID: {ui.process.pid}", flush=True)

    try:
        ui.check_interrupt()
        try:
            start = time.monotonic()
            launch()
            if center_reader and ui.use_built_in:
                ui.run("center-built-in", ui.path("reader"))
            if options.files_search:
                exercise_files_search(ui, options.compact, window_image if options.images else None)
            elif editor_check:
                def start_editor():
                    if options.editor_writing or options.editor_links or options.editor_advanced:
                        editor_checks.start(ui, options.compact, writing_checks.JOURNAL, "The tide was")
                    else:
                        editor_checks.start(ui, options.compact)

                start_editor()
                if options.editor_stress:
                    print(f"Native startup including fresh vault index: {time.monotonic() - start:.2f} s.", flush=True)
                capture_window = window_image if options.images else None
                if options.vault_search:
                    exercise_vault_search(ui, vault, capture_window)
                elif options.editor_advanced == "toolbar":
                    ui.tree_command = "controls"
                    toolbar_checks.toolbar(ui, vault, capture_window)
                elif options.editor_settings or options.editor_reopen or options.editor_advanced or options.optional_tools:
                    def restart():
                        ui.stop()
                        if options.editor_reopen:
                            ui.verify_vault()
                            index = marker.with_name("index.sqlite3")
                            check(index.is_file() and not index.is_symlink(), "Missing derived SQLite index.")
                            for path in index.parent.glob("index.sqlite3*"):
                                path.rename(run_directory / path.name)
                        launch()
                        start_editor()
                    if options.optional_tools:
                        exercise_optional_tools(ui, vault, capture_window, restart)
                    elif options.editor_advanced:
                        toolbar_checks.exercise(ui, vault, capture_window, restart, options.compact)
                    elif options.editor_reopen:
                        editor_checks.passage(ui, vault, capture_window, restart, wait_for_cited_page)
                    else:
                        editor_checks.settings(ui, capture_window, restart)
                elif options.editor_long:
                    ui.tree_command = "controls"
                    editor_checks.long_note(ui, vault, capture_window)
                elif options.editor_layout:
                    editor_checks.layout(ui, vault, capture_window)
                elif options.editor_tools:
                    editor_checks.tools(ui, vault, capture_window)
                elif options.editor_window:
                    editor_checks.window(ui, vault, capture_window)
                elif options.editor_reader:
                    writing_checks.reader(ui, vault, capture_window, wait_for_cited_page)
                elif options.editor_writing:
                    writing_checks.journal(ui, vault, capture_window, wait_for_cited_page)
                elif options.editor_links:
                    writing_checks.complete_links(ui, vault, capture_window)
                elif options.editor_scale:
                    writing_checks.scale(ui, vault, capture_window)
                elif options.editor_stress:
                    ui.tree_command = "controls"
                    writing_checks.large_note(ui, vault, capture_window)
                else:
                    editor_checks.formatting(ui, vault, capture_window, check_save_copy)
            elif options.map:
                exercise_map(ui, options.images, options.hover_at)
            elif options.graph_3d:
                from graph_depth_checks import exercise_depth
                exercise_depth(ui, options.graph_3d, options.compact, window_image if options.images else None)
                if options.graph_3d == "launch":
                    ui.run("press-menu", "FolioWeft", "Quit FolioWeft")
                    deadline = time.monotonic() + 8
                    while pid_exists(ui.process.pid) and time.monotonic() < deadline:
                        time.sleep(0.05)
                    check(not pid_exists(ui.process.pid), "The reader did not quit cleanly.")
                    command.remove("--graph-3d")
                    launch()
                    ui.wait("restored 3D tab without launch flag", lambda tree:
                            "graph-3d-canvas" in tree and "graph-3d-level" in tree and "graph-fit" not in tree)
                    print("Clean relaunch without --graph-3d restored the 3D tab.", flush=True)
            elif options.nodes:
                def snapshot(name, identifier="reader"):
                    if options.images:
                        window_image(ui, name + ".png", identifier)
                graph_checks.exercise(ui, vault, snapshot)
            elif options.review_safety:
                exercise_review_safety(ui, vault, launch)
            elif options.local_filing or options.offline_filing:
                exercise_local_filing(ui, vault, offline=options.offline_filing, capture=options.images)
            elif options.quick_capture:
                exercise_quick_capture(ui, vault)
            elif options.connections:
                exercise_connections(ui, vault)
            elif options.history:
                exercise_history(ui, vault, launch, options.images, history_editor)
            elif discovery:
                exercise_discovery(ui, vault, options.images)
            elif options.navigation:
                exercise_navigation(ui, vault, options.images)
            elif options.resume:
                exercise_resume(ui, vault, launch, options.images)
            elif options.welcome:
                exercise_welcome(ui, vault, launch, options.images)
            else:
                exercise(ui, vault)
        finally:
            if ui.process is None:
                # LaunchServices can finish launching after open was interrupted.
                ui.process = find_launched_app(command, required=False)
            if ui.process is not None:
                ui.stop()

        ui.check_interrupt()
        if options.keep_vault or options.images:
            print(f"Kept workspace check files: {run_directory}", flush=True)
        else:
            ui.verify_vault()
            check(os.path.samestat(run_directory_identity, run_directory.lstat()),
                  f"The workspace check directory changed: {run_directory}")
            ui.check_interrupt()
            shutil.rmtree(run_directory)
            print(f"Removed workspace check files: {run_directory}", flush=True)
    except (OSError, RuntimeError, subprocess.SubprocessError, KeyboardInterrupt):
        if ui.last_tree:
            evidence = run_directory / "last-ax-tree.txt"
            evidence.write_text(ui.last_tree, encoding="utf-8")
            print(f"Last AX tree: {evidence}", file=sys.stderr)
        print(f"App logs: {log}, {stdout}", file=sys.stderr)
        if ui.interrupted_by is not None:
            print(f"Workspace check interrupted by {signal.Signals(ui.interrupted_by).name}.", file=sys.stderr)
            raise SystemExit(128 + ui.interrupted_by)
        raise


if __name__ == "__main__":
    try:
        main()
    except (OSError, RuntimeError, subprocess.SubprocessError) as error:
        sys.exit(f"Workspace check failed: {error}")
