"""Mixed-note native journey. Only the marked, freshly copied example is used."""

import math
import time
from editor_checks import choose_open_entry

MAP = "Reading checklist.md"
PDF = "Sources/Field Reading Notes.pdf"
EAST = "Research/Estuary/East/Calibration.md"
WEST = "Research/Estuary/West/Calibration.md"
LONG = "Research/Estuary/Temperature.md"
ISOLATED = "Sketches/Spare.md"
# Match the entire value. A substring also matches 10 or 20 neighbors.
NO_NEIGHBORS = '"0 neighbors in graph"'


def add_nodes(vault):
    if not (vault / ".folioweft/disposable").is_file():
        raise RuntimeError("The mixed graph fixture requires a disposable copy.")
    # Synthetic front matter exercises both directions without changing the owner’s real assertions.
    notes = {
        MAP: """---
reasoning:
  - contradicts: "Research/Estuary/West/Calibration.md"
---
# Estuary readings

Compare the stations before settling on a correction.
- [East bank](Research/Estuary/East/Calibration.md#Samples)
- [West bank](Research/Estuary/West/Calibration.md)
- [[Temperature|Why the thermometers drift]]
- [Field notes](Sources/Field%20Reading%20Notes.pdf#page=2)
- [Earlier run](Sources/Field%20Reading%20Notes.pdf#page=1)
""",
        EAST: """---
reasoning:
  - supports: "Reading checklist.md"
---
# Calibration

## Samples

The east bank uses a reference thermometer.
""",
        WEST: "# Calibration\n\nUse the west bank baseline.\n",
        LONG: "# How temperature, tidal mixing and instrument placement changed our interpretation of late summer estuary readings\n\nCompare [[Research/Estuary/East/Calibration]].\n",
        ISOLATED: "# Spare field sketch\n\nNo link has been chosen yet.\n",
    }
    for path, body in notes.items():
        (vault / path).parent.mkdir(exist_ok=True, parents=True)
        (vault / path).write_text(body, encoding="utf-8")


def line(nodes, identifier):
    return nodes.get(identifier, ("", ""))[1]


def zoom_value(ui, expected=None, description="graph zoom"):
    # Zoom changes which labels are visible. A second AX request at the
    # first request's path can read a different control, or no control.
    def value(nodes):
        return line(nodes, "graph-zoom").partition('value="')[2].partition('"')[0]

    nodes = ui.wait(description, lambda tree: bool(value(tree)) if expected is None else value(tree) == expected)
    return value(nodes)


def point(ui, identifier, action="click"):
    x, y, w, h = ui.frame(identifier)
    ui.run(action, str(x + w / 2), str(y + h / 2))


def settled_center(ui, identifier):
    return settled_centers(ui, [identifier])[identifier]


def settled_centers(ui, identifiers):
    """Read all markers from one Accessibility tree per sample."""
    identifiers = set(identifiers)
    deadline = time.monotonic() + 5
    previous = None
    while True:
        nodes = ui.wait("graph markers", lambda tree: identifiers <= tree.keys())
        centers = {}
        for key in identifiers:
            x, y, w, h = ui.frame(key, nodes=nodes)
            check(0 < w < 100 and 0 < h < 100, f"Expected marker bounds for {key}, got {w} × {h}")
            centers[key] = (x + w / 2, y + h / 2)
        if previous is not None and all(math.dist(previous[k], centers[k]) < 0.5 for k in identifiers):
            return centers
        check(time.monotonic() < deadline, f"Markers still moving from {previous} to {centers}")
        previous = centers
        time.sleep(0.15)


def enabled(ui, identifier):
    return ui.run("get", ui.path(identifier), "enabled").strip() == "1"


def check(ok, description):
    if not ok:
        raise RuntimeError(description)


def enter(ui, identifier, text):
    ui.run("focus", ui.path(identifier))
    ui.run("key", "a", "command")
    ui.run("type", text)
    # Filtering can replace the whole canvas between two AX requests. Inspect the
    # value and identifier in a single snapshot, without reusing an old AX path.
    ui.wait(identifier, lambda nodes: f'value="{text}"' in line(nodes, identifier))


def close_options(ui):
    ui.press("graph-settings")
    ui.wait("closed settings", lambda nodes: "graph-filter-query" not in nodes)


def inspect_nodes(ui, snapshot):
    ui.active_note(MAP)
    if ui.use_built_in:
        ui.run("center-built-in", ui.path("reader"))
    ui.run("activate")
    workspace = ui.run("workspace").strip()
    print(workspace, flush=True)
    ui.run("key", "g", "command", "shift")
    initial = ui.wait("all synthetic nodes", lambda nodes: all(
        "graph-node-" + path in nodes for path in [MAP, EAST, WEST, LONG, PDF, ISOLATED]))
    point(ui, "graph-settings", "hover")
    ui.wait("neutral graph", lambda nodes: "graph-hover-label" not in nodes)
    settled_center(ui, "graph-node-" + EAST)
    snapshot("mixed")
    legend = line(initial, "graph-legend")
    check(all(text in legend for text in ["Note 7", "Passage 2", "PDF 1", "Link", "Citation", "Supports",
                                         "Contradicts", "Arrows show direction."]), legend)
    for path in EAST, WEST:
        check(path in line(initial, "graph-node-" + path).split('identifier=')[0], "Ambiguous graph label")
        rows = [row for key, (_, row) in initial.items() if key.startswith("connection-row-" + path)]
        check(len(rows) == 2 and all(path in row.split('identifier=')[0] for row in rows),
              "Connections did not identify both rows for " + path)
        assertion = "Supports this note" if path == EAST else "This note contradicts it"
        check(sum(assertion + " · In file · Author unknown" in row for row in rows) == 1
              and sum('value="Linked from this note"' in row for row in rows) == 1,
              "The imported assertion and ordinary link need distinct attribution.")
    for path, details, image in [
        (EAST, ["Calibration", "Linked from active note", "Supports active note · In file · Author unknown", "Samples"], "east"),
        (WEST, ["Calibration", "Active note contradicts this · In file · Author unknown"], "west"),
        (LONG, ["late summer estuary readings", "Linked from active note"], "long-heading"),
        (ISOLATED, [NO_NEIGHBORS], "isolated"),
        (PDF, ["Opens p. 2", "Cited by active note · p. 1", "Cited by active note · p. 2"], "pages"),
    ]:
        def exact_hover(nodes):
            return "graph-hover-label" in nodes and all(text in ui.last_tree for text in details)

        # The window server sometimes leaves the preceding card in place
        # after a synthetic pointer jump. Check a fresh entry, never a click.
        point(ui, "graph-node-" + path, "hover")
        try:
            ui.wait(image + " hover", exact_hover, timeout=2)
        except RuntimeError as error:
            if str(error) != f"Timed out waiting for {image} hover.":
                raise
            print(f"First hover missed {image}. Checking a fresh pointer entry.", flush=True)
            point(ui, "graph-settings", "hover")
            ui.wait("no card before a new hover", lambda nodes: "graph-hover-label" not in nodes)
            point(ui, "graph-node-" + path, "hover")
            ui.wait(image + " and its exact relationship labels", exact_hover)
        check("· Set by you" not in ui.last_tree and "· Confirmed by you" not in ui.last_tree,
              "Imported Markdown was attributed to the owner.")
        snapshot(image)
    # Open a local graph directly from a node without leaving the graph tab.
    point(ui, "graph-node-" + ISOLATED, "right-click")
    choose_open_entry(ui, "Open Local Graph")
    ui.wait("just the local anchor", lambda nodes:
            "graph-depth" in nodes and "graph-node-" + ISOLATED in nodes and "graph-node-" + MAP not in nodes)
    hover_only_note(ui, ISOLATED)
    snapshot("isolated-local")
    # Move through blank space, with more than one mouseMoved sample.
    # The single jump sometimes left the old card even on an active window.
    x, y, w, h = ui.frame("graph-node-" + ISOLATED)
    for offset in (32, 54, 80):
        ui.run("hover", str(x + w / 2 + offset), str(y + h / 2 - offset))
    ui.wait("no card on the empty local canvas", lambda nodes: "graph-hover-label" not in nodes)
    point(ui, "graph-settings", "hover")
    ui.wait("local hover cleared", lambda nodes: "graph-hover-label" not in nodes)
    ui.press_segment("graph-scope", "Global")
    ui.path("graph-node-" + MAP)
    ui.press("select-tab-" + MAP)
    ui.active_note(MAP)
    ui.press("select-graph-tab")
    ui.path("graph-node-" + MAP)
    left, top, width, _ = ui.frame("graph-canvas")
    divider = left + width + 0.5
    original = ui.frame("note-connections")[2]
    ui.run("drag", str(divider), str(top + 110), str(divider - 64), str(top + 110))
    ui.wait("wider Connections pane", lambda _: ui.frame("note-connections")[2] > original + 35)
    chosen = ui.frame("note-connections")[2]
    point(ui, "graph-toggle-inspector", "hover")
    ui.press("graph-toggle-inspector")
    ui.wait("hidden inspector", lambda nodes: "note-connections" not in nodes)
    ui.press("graph-toggle-inspector")
    ui.wait("Connections width restored", lambda nodes: "note-connections" in nodes
            and abs(ui.frame("note-connections")[2] - chosen) < 2)
    ui.press(next(key for key in initial if key.startswith("connection-row-" + EAST)))
    ui.active_note(EAST)
    ui.press("select-tab-" + MAP)
    ui.active_note(MAP)
    ui.press("select-graph-tab")
    ui.path("graph-node-" + MAP)
    print("Both identities, counts, mixed directions, fragment, long title, isolate and PDF pages passed.", flush=True)
    return "Reduce Motion on" in workspace.splitlines()


def find_node(ui, snapshot):
    ui.run("activate")
    # The previous canvas stays visible while the tab refreshes its active
    # note. Wait for the new picture to accept commands before the shortcut.
    ui.wait("Find available after changing notes", lambda tree: "graph-find" in tree
            and ui.run("get", tree["graph-find"][0], "enabled").strip() == "1")
    ui.run("key", "f", "command", "option")
    ui.wait("focused graph search", lambda nodes: "graph-find-query" in nodes
            and ui.run("get", nodes["graph-find-query"][0], "focused").strip() == "1")
    check(ui.run("shortcut", "Vault", "Find in Graph…").strip() == "F", "Missing graph Find shortcut")
    ui.run("type", "calibration")
    ui.wait("two paths", lambda nodes: all("graph-find-result-" + path in nodes for path in [EAST, WEST]))
    ui.run("key", "down")
    snapshot("find", "graph-find-query")
    ui.run("key", "return")
    ui.wait("highlighted west with east still visible", lambda nodes:
            "graph-clear-find" in nodes and "graph-found-action" in nodes and "graph-node-" + EAST in nodes
            and "graph-clear-filter" not in nodes and "Active note contradicts this" in ui.last_tree)
    snapshot("found")
    ui.run("key", "escape")
    ui.wait("cleared highlight", lambda nodes: "graph-clear-find" not in nodes)
    ui.press("graph-fit")
    print("Find highlighted the correct note and preserved the graph.", flush=True)


def settings(ui, snapshot):
    ui.press_segment("graph-scope", "Local")
    passage = "graph-node-Inbox/The sampling window.md"
    # The scope control can switch before the worker replaces the Global
    # picture. This passage is present in both, at different coordinates.
    ui.wait("local depth two after Fit", lambda nodes: "Depth 2" in line(nodes, "graph-depth")
            and passage in nodes and "graph-node-" + ISOLATED not in nodes
            and "Note 4, Passage 2, PDF 1" in line(nodes, "graph-legend"))
    x, y = settled_center(ui, passage)
    print(f"Hovering the local passage at ({x}, {y}).", flush=True)
    ui.run("hover", str(x), str(y))
    ui.wait("two visible links through the shared PDF", lambda nodes:
            "2 links from Estuary readings" in ui.last_tree and "Via " + PDF in ui.last_tree)
    snapshot("two-links")
    point(ui, "graph-settings", "hover")
    ui.press("graph-zoom-in")
    ui.press("graph-depth-decrease")
    ui.wait("one hop", lambda nodes: "Depth 1" in line(nodes, "graph-depth") and "graph-node-" + EAST in nodes
            and "Passage" not in line(nodes, "graph-legend") and "graph-node-" + ISOLATED not in nodes)
    check(not enabled(ui, "graph-depth-decrease"), "Negative depth available")
    check("100" in zoom_value(ui), "Changing depth did not refit")
    snapshot("local")
    ui.press("graph-settings")
    ui.path("graph-show-arrows")
    snapshot("options", "graph-show-arrows")
    ui.press("graph-show-pdfs")
    close_options(ui)
    ui.wait("PDF, chips and keys hidden", lambda nodes:
            "graph-node-" + PDF not in nodes and "graph-legend" in nodes
            and not any(key.startswith("graph-citation-") for key in nodes)
            and not any(t in line(nodes, "graph-legend") for t in ["PDF", "Citation"]))
    snapshot("without-pdf")
    ui.press("graph-find")
    enter(ui, "graph-find-query", "Field Reading Notes")
    ui.wait("no hidden PDFs in Find", lambda nodes: "No match in the current graph." in line(nodes, "graph-find-message")
            and "graph-find-result-" + PDF not in nodes)
    ui.press("graph-find")
    ui.wait("closed Find", lambda nodes: "graph-find-query" not in nodes)
    ui.press("graph-settings")
    ui.press("graph-show-arrows")
    size = "graph-node-size"
    original_size = ui.run("get", ui.path(size), "value").strip()
    ui.run("increment", ui.path(size))
    for identifier in ("graph-label-threshold", "graph-line-width", "graph-force-distance"):
        before = ui.run("get", ui.path(identifier), "value")
        ui.run("increment", ui.path(identifier))
        check(ui.run("get", ui.path(identifier), "value") != before, "Slider did not increment")
        ui.run("decrement", ui.path(identifier))
        ui.wait_value(identifier, before.strip(), "slider restored")
    if enabled(ui, "graph-motion"):
        ui.press("graph-motion")
        check(not enabled(ui, "graph-animate"), "Replay still enabled without motion")
        ui.press("graph-motion")
        check(enabled(ui, "graph-animate"), "Cannot replay with motion enabled")
        ui.press("graph-animate")
    else:
        check(not enabled(ui, "graph-animate"), "Replay ignored Reduce Motion")
    ui.press("graph-add-group")
    enter(ui, "graph-group-query", "Estuary")
    ui.press("graph-add-group")
    enter(ui, "graph-group-query-2", "West")
    for identifier in ("graph-group-query", "graph-group-query-2"):
        _, _, w, h = ui.frame(identifier)
        check(w > 70 and h > 10, "Group editor has no usable bounds")
    ui.press("graph-group-up-2")
    ui.wait_value("graph-group-query", "West", "West first")
    ui.wait_value("graph-group-query-2", "Estuary", "broader group last")
    snapshot("groups", "graph-group-query-2")
    close_options(ui)
    ui.wait("no arrows and groups active", lambda nodes:
            "Group colors" in line(nodes, "graph-legend") and "Arrows" not in line(nodes, "graph-legend"))
    snapshot("grouped")
    ui.press("graph-settings")
    ui.press("graph-group-down")
    ui.wait_value("graph-group-query", "Estuary", "restored priority")
    ui.press("graph-group-remove-2")
    ui.wait("one remaining rule", lambda nodes: "graph-group-query" in nodes and "graph-group-query-2" not in nodes)
    check(ui.run("get", ui.path(size), "value").strip() != original_size, "Node size unchanged before Reset")
    ui.press("graph-reset")
    ui.wait_value(size, original_size, "Reset to restore node size")
    close_options(ui)
    ui.wait("reset to local graph", lambda nodes: "graph-clear-filter" not in nodes
            and "graph-node-" + PDF in nodes and "Group colors" not in line(nodes, "graph-legend"))
    ui.press_segment("graph-scope", "Global")
    ui.path("graph-node-" + ISOLATED)
    ui.press("graph-settings")
    enter(ui, "graph-filter-query", "no-match-here")
    close_options(ui)
    ui.wait("empty global filter", lambda nodes: "graph-clear-filter" in nodes and "graph-legend" not in nodes
            and "No matches for these graph filters" in ui.last_tree)
    check(not enabled(ui, "graph-explain-connection") and not enabled(ui, "graph-find"), "Empty view actionable")
    ui.press("graph-clear-filter")
    ui.path("graph-node-" + ISOLATED)
    print("Local scope, filter-aware legend, sliders, group rules and node size reset passed.", flush=True)


def keep_arrangement(ui, vault):
    """Changes to the files must not rearrange a graph the owner has arranged."""
    markers = {"graph-node-" + file.relative_to(vault).as_posix() for file in vault.rglob("*")
               if file.suffix.lower() in {".md", ".pdf"} and file.is_file()}

    def unmoved(before, change):
        moved = {name: round(math.dist(before[name], point), 1) for name, point in settled_centers(ui, markers).items()}
        check(max(moved.values()) < 1, f"{change} moved files on screen by these points: {moved}")

    # At fit the view may widen for a new file. Zoomed in, it has to stay put.
    ui.press("graph-zoom-in")
    before = settled_centers(ui, markers)
    spare, added = vault / ISOLATED, vault / "Sketches/Gauge.md"
    text = spare.read_bytes()
    try:
        spare.write_bytes(text.replace(b"# Spare field sketch", b"# Spare tide sketch"))
        ui.run("press-menu", "Vault", "Refresh Vault")
        ui.wait("the changed heading", lambda nodes: "Spare tide sketch" in line(nodes, "graph-node-" + ISOLATED))
        unmoved(before, "A changed heading")
        added.write_text("# Tide gauge\n\nSee [[Research/Estuary/East/Calibration]].\n", encoding="utf-8")
        ui.run("press-menu", "Vault", "Refresh Vault")
        ui.wait("the added note", lambda nodes: "graph-node-Sketches/Gauge.md" in nodes)
        unmoved(before, "An added note")
    finally:
        spare.write_bytes(text)
        added.unlink(missing_ok=True)
    ui.run("press-menu", "Vault", "Refresh Vault")
    ui.wait("the original files", lambda nodes: "graph-node-Sketches/Gauge.md" not in nodes
            and "Spare field sketch" in line(nodes, "graph-node-" + ISOLATED))
    unmoved(before, "Removing the note again")
    ui.press("graph-fit")
    print(f"All {len(markers)} original markers stayed in place across heading change, addition and removal.", flush=True)


def exercise(ui, vault, snapshot):
    original = {file: file.read_bytes() for file in vault.rglob("*.md")}
    reduce_motion = inspect_nodes(ui, snapshot)
    camera(ui)
    drag_node(ui, EAST, MAP, reduce_motion)
    keep_arrangement(ui, vault)
    x, y = settled_center(ui, "graph-node-" + EAST)
    # A click with a little involuntary pointer travel must still open the dragged node.
    ui.run("drag", str(x), str(y), str(x + 1), str(y + 1))
    ui.active_note(EAST)
    ui.wait("reader after slight pointer movement", lambda nodes: "graph-scope" not in nodes)
    ui.press("select-tab-" + MAP)
    ui.active_note(MAP)
    ui.press("select-graph-tab")
    ui.path("graph-node-" + MAP)
    print("A one-point motion on each axis still opened the dragged note.", flush=True)
    find_node(ui, snapshot)
    settings(ui, snapshot)
    navigate(ui, snapshot)
    check(original == {file: file.read_bytes() for file in vault.rglob("*.md")}, "Graph rewrote notes")


def drag_node(ui, path, neighbor=None, reduce_motion=False, *, keep_position=False):
    """Drag one AX marker. An overview may expose only the active note."""
    marker = "graph-node-" + path
    identifiers = [marker]
    if neighbor:
        identifiers.append("graph-node-" + neighbor)
    # Aim into the pane, including when the starting node is near the edge.
    left, top, _, _ = ui.frame("graph-scope")
    right, bottom, _, _ = ui.frame("graph-fit")
    x, y = settled_center(ui, marker)
    dx = 92 if x < (left + right) / 2 else -92
    dy = 46 if y < (top + bottom) / 2 else -46
    nodes = ui.wait("drag targets", lambda nodes: all(key in nodes for key in identifiers))
    controls = [arg for key in identifiers for arg in (nodes[key][0], key)]
    trace = ui.run("observe-place" if keep_position else "observe-drag", str(dx), str(dy), *controls)
    print(f"Drag {path} by ({dx}, {dy}) pt, AX centers for {identifiers}:\n{trace.strip()}", flush=True)
    samples = {}
    for row in trace.splitlines():
        phase, *coords = row.split()
        values = list(map(float, coords))
        samples[phase] = list(zip(values[::2], values[1::2]))
    before, held = samples["before"], samples["held"]
    expected = (before[0][0] + dx, before[0][1] + dy)
    check(math.dist(held[0], expected) < 4, f"Marker missed pointer {expected} while held")
    ui.wait("graph still open after drag", lambda nodes: "graph-scope" in nodes and marker in nodes)
    settled = settled_center(ui, marker)
    print(f"Settled {path} at {settled} pt.", flush=True)
    if keep_position or reduce_motion:
        check(math.dist(held[0], settled) < 1, "The released node moved away from its drop point")
        if neighbor:
            check(all(math.dist(before[1], sample[1]) < 1 for sample in samples.values()),
                  "A neighbor moved during exact placement")
        return settled
    if neighbor:
        shift = (held[1][0] - before[1][0], held[1][1] - before[1][1])
        check(math.dist(shift, (dx, dy)) > 8, "Dragging the marker panned the graph")
        check(max(math.dist(before[1], sample[1]) for sample in samples.values()) > 1,
              f"Linked neighbor {neighbor} did not respond")
        released = samples["released"][0]
        check(max(math.dist(released, p) for p in (samples["later"][0], settled)) > 0.5,
              "No continued motion after release")
    return settled


def camera(ui):
    # Background origin in the main graph, derived from the scope picker.
    x, y, _, h = ui.frame("graph-scope")
    x, y = x + 2, y + h + 40

    def places():
        # Keys and Fit glide to their target. Measure after they arrive.
        keys = ["graph-node-" + name for name in (MAP, EAST)]
        centers = settled_centers(ui, keys)
        return [centers[key] for key in keys]

    def moved(before, dx, dy, description):
        after = places()
        check(all(math.dist((old[0] + dx, old[1] + dy), new) < 1 for old, new in zip(before, after)),
              f"{description}: {before} became {after}")
        return after

    original = places()
    ui.run("drag", str(x), str(y), str(x + 54), str(y + 27))
    panned = moved(original, 54, 27, "Pan missed")
    ui.run("click", str(x), str(y))
    ui.run("key", "right")
    shifted = moved(panned, -32, 0, "Keyboard pan missed")
    ui.run("key", "left", "shift")
    moved(shifted, 96, 0, "Fast pan missed")
    initial = zoom_value(ui)
    ui.run("key", "equal")
    ui.wait("keyboard zoom", lambda nodes: "120" in line(nodes, "graph-zoom"))
    ui.run("key", "minus")
    zoom_value(ui, initial, "keyboard zoom out")
    ui.press("graph-fit")
    moved(original, 0, 0, "Fit missed the original marker positions")
    print("Pointer drag, click to focus, arrow pan, Shift, keyboard zoom and Fit passed.", flush=True)


def navigate(ui, snapshot):
    for expected in [1, 2]:
        settled_center(ui, "graph-node-" + PDF)
        if expected == 2:
            point(ui, "graph-node-" + PDF)
        else:
            prefix = f"graph-citation-{MAP}-{PDF}-page-{expected}-"
            nodes = ui.wait("page badge", lambda nodes: any(key.startswith(prefix) for key in nodes))
            point(ui, next(key for key in nodes if key.startswith(prefix)))
        ui.wait("page " + str(expected), lambda nodes:
                "graph-scope" not in nodes and "pdf-page" in nodes and "Field Reading Notes" in line(nodes, "reader-source")
                and f"Page {expected} of 2" in line(nodes, "page-number"))
        ui.active_note(MAP)
        ui.press("select-graph-tab")
        ui.path("graph-node-" + PDF)
    print("Separate page badge and PDF node opened pages 1 and 2, preserving the active note.", flush=True)
    ui.press("graph-explain-connection")
    ui.path("graph-cancel-explanation")
    check(not enabled(ui, "graph-node-" + MAP) and not enabled(ui, "graph-node-" + PDF)
          and enabled(ui, "graph-node-" + WEST), "Explanation targets incorrect")
    ui.press("graph-cancel-explanation")
    ui.press("graph-explain-connection")
    ui.press("graph-node-" + WEST)
    ui.wait("correct explanation pair", lambda nodes:
            "Estuary readings" in line(nodes, "explanation-first-note")
            and "Calibration" in line(nodes, "explanation-second-note") and f'value="{WEST}"' in ui.last_tree
            and "No shared PDF path in the index." in line(nodes, "explanation-shared-sources")
            and "What connects these notes, if anything? Compare how they use any shared evidence."
            in line(nodes, "explanation-question")
            and "run-explanation" in nodes and "explanation-running" not in nodes)
    snapshot("pair", "explanation-second-note")
    # The comparison is now the key window. A stale menu could trigger
    # a search or even close the graph in the workspace behind it.
    ui.run("key", "f", "command", "option")
    ui.run("key", "w", "command")
    remaining = ui.wait("comparison closed", lambda nodes:
                        "run-explanation" not in nodes and "graph-node-" + EAST in nodes)
    check("graph-find-query" not in remaining, "Find reached through the comparison to the graph.")
    for target in [WEST, EAST, LONG, "Inbox/The sampling window.md", ISOLATED]:
        point(ui, "graph-node-" + target)
        ui.active_note(target)
        ui.press("select-graph-tab")
        ui.path("graph-node-" + target)
    ui.press_segment("graph-scope", "Local")
    ui.wait("isolated local graph", lambda nodes:
            "graph-depth" in nodes and "graph-node-" + ISOLATED in nodes and "graph-node-" + EAST not in nodes)
    check(not enabled(ui, "graph-explain-connection"), "Explain allowed with no other note")
    # The comparison window has closed. A popover on an inactive window
    # can disappear before the user has selected its result.
    ui.run("activate")
    ui.press("graph-find")
    enter(ui, "graph-find-query", "Spare.md")
    ui.press("graph-find-result-" + ISOLATED)
    ui.wait("isolated local Find", lambda nodes:
            "graph-clear-find" in nodes and "Spare field sketch" in line(nodes, "graph-hover-label")
            and NO_NEIGHBORS in ui.last_tree and "graph-found-action" in nodes)
    ui.run("key", "return")
    ui.active_note(ISOLATED)
    print("Explain constraints, pair preview, duplicate destinations, local isolate hover and Find passed.", flush=True)


def hover_only_note(ui, path):
    point(ui, "graph-settings", "hover")
    ui.wait("single note without a highlight", lambda nodes:
            "Note 1." in line(nodes, "graph-legend") and "graph-hover-label" not in nodes
            and "graph-clear-find" not in nodes)
    x, y = settled_center(ui, "graph-node-" + path)
    ui.run("hover", str(x), str(y))
    ui.wait("single note hover", lambda nodes:
            "graph-hover-label" in nodes and NO_NEIGHBORS in ui.last_tree)
