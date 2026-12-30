"""Verify the native depth view on a fresh marked example with the shared AX driver."""
import time
from graph_example import ATLAS, LAST_LEDGER, DEEP_TITLE
from editor_checks import size_reader
from graph_checks import EAST, MAP, PDF, WEST, check, close_options, line, point

METHODS = "Thesis/Methods/Observation protocol.md"
PASSAGE = "Inbox/The sampling window.md"
OTHER = "Inbox/A recognizable observation.md"
OUTLINE = "Projects/Talk/Opening outline.md"
NORTH = "North/Station/Station.md"
SOUTH = "South/Station/Station.md"


def add_station_route(vault):
    """Two like-named index notes and a chain of eight files at one depth."""
    if not (vault / ".folioweft/disposable").is_file():
        raise RuntimeError("The station example needs a disposable copy.")
    chain = [NORTH, *(f"North/Station/Log {n}.md" for n in range(1, 7)), SOUTH]
    for i, path in enumerate(chain):
        note = vault / path
        note.parent.mkdir(exist_ok=True, parents=True)
        link = f"[[{chain[i + 1][:-3]}]]" if i + 1 < len(chain) else ""
        with note.open("x", encoding="utf-8") as file:
            file.write(f"# {note.stem}\n\n{link}\n")


def canvas(ui):
    return ui.wait("3D graph and camera controls", lambda tree:
                   {"graph-3d-canvas", "graph-3d-fit", "graph-3d-counts"} <= tree.keys())


def selected(ui, path):
    return ui.wait("inspecting " + path, lambda tree: path in line(tree, "graph-3d-path"))


def find(ui, path):
    if ui.background:
        ui.press("graph-3d-list")
        query = path.rsplit("/", 1)[-1]
        ui.run("set-text", ui.path("graph-3d-list-query"), query)
        # A nearby result can already be in the list while its buttons
        # are disabled and the worker is still filtering the new query.
        ui.wait("filtered path ready", lambda nodes: query in line(nodes, "graph-3d-list-query")
                and "graph-3d-results" in nodes and "graph-3d-locate-" + path in nodes)
        ui.press("graph-3d-locate-" + path)
        selected(ui, path)
        return
    ui.wait("Find ready", lambda nodes: "graph-find" in nodes and
            ui.run("get", nodes["graph-find"][0], "enabled").strip() == "1")
    ui.run("key", "f", "command", "option")
    ui.wait("focused graph search", lambda nodes: "graph-find-query" in nodes and
            ui.run("get", nodes["graph-find-query"][0], "focused").strip() == "1")
    ui.run("type", path.rsplit("/", 1)[-1])
    ui.press("graph-find-result-" + path)
    ui.path("graph-clear-find")
    selected(ui, path)


def inspect_camera(ui):
    name = "graph-3d-item-/"
    before = ui.frame(name)
    x, y, w, h = ui.frame("graph-3d-canvas")
    start = x + w * 0.1, y + h * 0.2
    ui.run("drag", *(str(v) for v in (*start, start[0] + 85, start[1] - 25)))
    moved = ui.wait("orbit moved the vault", lambda tree: name in tree and
                    abs(ui.frame(name, nodes=tree)[0] - before[0]) > 8)
    x = ui.frame(name, nodes=moved)[0]
    ui.run("key", "right", "shift")
    ui.wait("Shift-arrow pan", lambda tree: name in tree and abs(ui.frame(name, nodes=tree)[0] - x - 18) < 1)
    ui.run("key", "equal")
    ui.wait("zoom by key", lambda tree: "120" in line(tree, "graph-3d-zoom"))
    ui.run("key", "0")
    ui.wait("reset camera", lambda tree: "100" in line(tree, "graph-3d-zoom") and
            name in tree and ui.frame(name, nodes=tree) == before)
    print("Physical orbit drag, keyboard pan, zoom and reset passed.", flush=True)


def open_page(ui, page):
    prefix = f"graph-3d-page-{page}-"
    nodes = ui.wait(f"citation to page {page}", lambda tree: any(key.startswith(prefix) for key in tree))
    ui.press(next(key for key in nodes if key.startswith(prefix)))
    ui.wait(f"PDF page {page}", lambda tree:
            "graph-scope" not in tree and "pdf-page" in tree and "Field Reading Notes" in line(tree, "reader-source")
            and f"Page {page} of 2" in line(tree, "page-number"))
    ui.press("select-graph-tab")
    canvas(ui)


def compare_files(ui, snapshot):
    if ui.background:
        ui.press("graph-3d-less")
        ui.wait("second level", lambda tree: "2 / 3" in line(tree, "graph-3d-level"))
        ui.press("graph-3d-less")
    else:
        x, y, w, h = ui.frame("graph-3d-slider")
        ui.run("drag", str(x+w-7), str(y+h/2), str(x+7), str(y+h/2))
    ui.wait("fold to the first level", lambda tree: "1 / 3" in line(tree, "graph-3d-level")
            and "graph-3d-item-Inbox" in tree and "graph-3d-item-" + PASSAGE not in tree)
    ui.press("graph-3d-item-Inbox")
    ui.press("graph-3d-crossings")
    nodes = ui.wait("both files behind the grouped citation", lambda tree:
                    all(any(key.startswith("graph-3d-crossing-") and path in row and PDF in row
                            for key, (_, row) in tree.items()) for path in (PASSAGE, OTHER)))
    snapshot("endpoints")
    actual = next(key for key, (_, row) in nodes.items() if key.startswith("graph-3d-crossing-")
                  and PASSAGE in row and PDF in row)
    ui.press(actual)
    selected(ui, PASSAGE)
    ui.wait("revealed file in its own folder", lambda tree: "2 / 3" in line(tree, "graph-3d-level"))
    ui.press("graph-3d-less")
    ui.wait("folded graph", lambda tree: "1 / 3" in line(tree, "graph-3d-level") and
            "graph-3d-item-Inbox" in tree and "graph-3d-item-" + PASSAGE not in tree)
    snapshot("folded")
    find(ui, METHODS)
    ui.wait("unfolded result", lambda tree: "3 / 3" in line(tree, "graph-3d-level")
            and "graph-3d-counts" in tree)
    ui.press("graph-3d-pin")
    ui.wait("new start", lambda tree: "Observation protocol" in line(tree, "graph-3d-from"))
    ui.path("graph-3d-disconnected")
    snapshot("links")
    ui.press("graph-3d-list")
    ui.press("graph-3d-row-" + MAP)
    ui.wait("isolated file", lambda tree: "No path" in line(tree, "graph-3d-distance-links"))
    ui.press("graph-3d-row-" + PASSAGE)
    selected(ui, PASSAGE)
    ui.wait("the two distances from the study", lambda tree:
            "5 tree steps" in line(tree, "graph-3d-distance-tree")
            and "1 link" in line(tree, "graph-3d-distance-links"))
    snapshot("list")
    ui.press("graph-3d-compare")
    ui.wait("both routes", lambda tree: "graph-3d-comparing" in tree and "Back to List" in ui.last_tree
            and "Links count in either direction" in ui.last_tree)
    snapshot("comparison")
    ui.press("graph-3d-end-comparison")
    ui.wait("return to the same selection in List", lambda tree: "graph-3d-row-" + PASSAGE in tree
            and PASSAGE in line(tree, "graph-3d-path"))
    ui.press("graph-3d-orbit")
    canvas(ui)
    open_page(ui, 2)
    selected(ui, PASSAGE)
    ui.press("graph-3d-open")
    ui.active_note(PASSAGE)
    ui.press("select-graph-tab")
    canvas(ui)
    print("Search revealed the methods note. List, no path, five tree steps, one link, page 2 and note opening passed.", flush=True)


def scope_and_filter(ui, snapshot):
    ui.press_segment("graph-scope", "Local")
    ui.wait("local depth two", lambda tree: "Within 2 links" in line(tree, "graph-depth") and
            "4 files" in line(tree, "graph-3d-counts"))
    ui.press("graph-depth-decrease")
    ui.wait("one hop", lambda tree: "Within 1 link" in line(tree, "graph-depth") and
            "3 files" in line(tree, "graph-3d-counts"))
    snapshot("local")
    ui.press_segment("graph-scope", "Global")
    ui.wait("whole vault", lambda tree: "6 files" in line(tree, "graph-3d-counts"))
    ui.press("graph-settings")
    ui.press("graph-show-pdfs")
    filtered = ui.wait("PDF hidden", lambda tree: "5 files" in line(tree, "graph-3d-counts") and
                       "graph-3d-item-" + PDF not in tree and "graph-clear-filter" in tree)
    check("graph-motion" not in filtered and "graph-force-repel" not in filtered, "2D layout controls in 3D")
    snapshot("filter")
    if "graph-3d-inspect" in filtered and not ui.background:
        ui.press("graph-3d-inspect")
        selected(ui, PASSAGE)
        ui.run("key", "escape")
        ui.wait("closed compact inspector", lambda tree: "graph-3d-path" not in tree)
    close_options(ui)
    ui.press("graph-clear-filter")
    ui.wait("PDF restored", lambda tree: "6 files" in line(tree, "graph-3d-counts") and
            "graph-3d-item-" + PDF in tree and "graph-clear-filter" not in tree)
    print("The 3D Local range and Global filters used the expected files and links.", flush=True)


def inspect_mixed(ui, snapshot):
    nodes = selected(ui, MAP)
    for path in (EAST, WEST):
        rows = [row for key, (_, row) in nodes.items() if key.startswith("graph-3d-neighbor-") and path in row]
        check(len(rows) == 2, "Missing ordinary link or assertion for " + path)
        check(sum("In file" in row and "Author unknown" in row for row in rows) == 1, str(rows))
    snapshot("directions")
    open_page(ui, 1)
    open_page(ui, 2)
    nodes = ui.wait("heading action", lambda tree: any(key.startswith("graph-3d-heading-") for key in tree))
    ui.press(next(key for key in nodes if key.startswith("graph-3d-heading-")))
    ui.active_note(EAST)
    ui.press("select-graph-tab")
    canvas(ui)
    # The unfiltered list starts near its end at Reading checklist. A
    # shorter search once retained that offset and hid both matching rows.
    ui.press("graph-3d-list")
    ui.path("graph-3d-row-" + MAP)
    ui.run("set-text", ui.path("graph-3d-list-query"), "Calibration.md")
    paths = ["graph-3d-locate-" + path for path in (EAST, WEST)]
    nodes = ui.wait("both Calibration paths visible", lambda tree:
                    "2 results" in line(tree, "graph-3d-results") and all(key in tree for key in paths))
    top = ui.frame("graph-3d-list-query", nodes=nodes)[1]
    bottom = ui.frame("graph-3d-counts", nodes=nodes)[1]
    for key in paths:
        _, y, _, h = ui.frame(key, nodes=nodes)
        check(top < y < y + h < bottom, f"Search result outside the viewport: {key}")
    snapshot("filtered-duplicates")
    ui.press("graph-3d-locate-" + WEST)
    selected(ui, WEST)
    ui.press("graph-3d-back")
    ui.wait("filtered list restored", lambda tree:
            "Calibration.md" in line(tree, "graph-3d-list-query") and all(key in tree for key in paths))
    ui.press("graph-3d-back")
    canvas(ui)
    find(ui, WEST)
    ui.press("graph-3d-open")
    ui.active_note(WEST)
    ui.press("select-graph-tab")
    canvas(ui)
    print("Duplicate filenames, provenance, both PDF pages, heading target and exact note passed.", flush=True)
    find(ui, NORTH)
    ui.press("graph-3d-pin")
    ui.path("graph-3d-from")
    find(ui, SOUTH)
    ui.wait("station chain", lambda tree: "7 links" in line(tree, "graph-3d-distance-links"))
    ui.press("graph-3d-compare")
    ui.path("graph-3d-comparing")
    if ui.frame("reader")[2] >= 1420:
        ui.wait("all station links on one level", lambda tree:
                all("graph-3d-item-" + path in tree for path in (NORTH, SOUTH, "North/Station/Log 6.md")))
        snapshot("stations")
        size_reader(ui, True)
    ui.wait("eight files on a narrow level", lambda tree: "graph-3d-route-reader" in tree and
            "Station.md · North" in line(tree, "graph-3d-route-link-0") and
            "Station.md · South" in line(tree, "graph-3d-route-link-7"))
    snapshot("stations-compact")
    ui.press("graph-3d-end-comparison")
    selected(ui, SOUTH)
    print("Both Station.md files retained their paths in a seven-link comparison.", flush=True)


def enter_folder(ui, path, *, pointer=False):
    key = "graph-3d-item-" + path
    if pointer and not ui.background:
        point(ui, key, "double-click")
    else:
        ui.press(key)
        selected(ui, path)
        ui.press("graph-3d-unfold")
    ui.path("graph-3d-crumb-" + path)


def follow_link(ui, path):
    def edge(tree):
        return next((key for key, (_, row) in tree.items() if key.startswith("graph-3d-neighbor-")
                     and path in row and "Link ·" in row), None)

    nodes = ui.wait("written link to " + path, edge)
    ui.press(edge(nodes))
    selected(ui, path)


def page_branch(ui, path, snapshot):
    first = ui.wait("a paged folder", lambda tree: "graph-3d-range" in tree and
                    "1–" in line(tree, "graph-3d-range"))
    def items(nodes):
        return {key for key in nodes if key.startswith("graph-3d-item-" + path + "/")}
    names = items(first)
    check(len(names) >= 3, "The folder's first page has no usable file names")
    snapshot("siblings")
    ui.press("graph-3d-next")
    second = ui.wait("second page of the folder", lambda tree: items(tree) and
                     not items(tree).intersection(names))
    check("graph-3d-crumb-" + path in second, "Paging lost the folder")
    snapshot("second")
    ui.press("graph-3d-previous")
    ui.wait("same first page", lambda tree: items(tree) == names)


def jump(ui, control, number):
    ui.press(control)
    ui.path("graph-3d-jump")
    if ui.background:
        ui.run("set-text", ui.path("graph-3d-jump"), str(number))
        ui.press("graph-3d-jump-go")
    else:
        ui.wait("number field focused", lambda nodes: "graph-3d-jump" in nodes and
                ui.run("get", nodes["graph-3d-jump"][0], "focused").strip() == "1")
        ui.run("type", str(number))
        ui.run("key", "return")
    ui.wait("jump completed", lambda nodes: "graph-3d-jump" not in nodes)


def inspect_large(ui, snapshot):
    expedition = "Expedition"
    research = expedition + "/Research"
    methods = research + "/Field methods"
    index = methods + "/Field methods.md"
    ui.press("graph-3d-zoom-in")
    ui.wait("zoomed root", lambda nodes: "120" in line(nodes, "graph-3d-zoom"))
    enter_folder(ui, expedition, pointer=True)
    ui.wait("one branch only", lambda nodes: "graph-3d-item-" + research in nodes and
            "graph-3d-item-Inbox" not in nodes)
    snapshot("branch")
    ui.press("graph-3d-back")
    ui.wait("root with original zoom", lambda nodes: "graph-3d-item-Inbox" in nodes and
            "120" in line(nodes, "graph-3d-zoom"))
    ui.press("graph-3d-forward")
    ui.path("graph-3d-crumb-Expedition")
    if ui.background:
        enter_folder(ui, research)
    else:
        point(ui, "graph-3d-item-" + research)
        selected(ui, research)
        ui.run("key", "return")
        ui.path("graph-3d-crumb-" + research)
        ui.run("key", "delete")
        ui.wait("up by keyboard", lambda tree: "graph-3d-crumb-" + research not in tree and
                "graph-3d-crumb-Expedition" in tree)
        ui.run("key", "[")
        ui.path("graph-3d-crumb-" + research)
        ui.run("key", "]")
        ui.wait("forward by keyboard", lambda tree: "graph-3d-crumb-" + research not in tree and
                "graph-3d-crumb-Expedition" in tree)
        x, y, w, h = ui.frame("graph-3d-item-" + research)
        ui.run("click", str(x + w - 12), str(y + h / 2))
        ui.path("graph-3d-crumb-" + research)
        print("Folder double-click and chevron, Return, Delete and keyboard history passed.", flush=True)
    enter_folder(ui, methods)
    ui.path("graph-3d-item-" + index)
    page_branch(ui, methods, snapshot)
    ui.press("graph-3d-up")
    ui.path("graph-3d-crumb-" + research)
    ui.press("graph-3d-crumb-/")
    ui.wait("back at root", lambda tree: "graph-3d-item-Inbox" in tree)
    root = ui.wait("level control", lambda tree: "graph-3d-level" in tree)
    if "2 / 4" in line(root, "graph-3d-level"):
        ui.press("graph-3d-less")
    ui.wait("folded at the first level", lambda tree: "1 / 4" in line(tree, "graph-3d-level")
            and "graph-3d-item-" + research not in tree)
    snapshot("folded")
    find(ui, index)
    ui.wait("field index and siblings", lambda tree: "graph-3d-crumb-" + methods in tree and
            "graph-3d-item-" + index in tree)
    ui.press("graph-3d-pin")
    ui.wait("outgoing files appear on the first page", lambda tree: "graph-3d-from" in tree and
            "graph-3d-range" in tree and "graph-3d-outgoing" in tree and "graph-3d-item-" + METHODS in tree)
    snapshot("links")
    follow_link(ui, METHODS)
    follow_link(ui, PASSAGE)
    ui.wait("a two-link walk", lambda tree: "2 links" in line(tree, "graph-3d-distance-links"))
    ui.press("graph-3d-show-parent")
    ui.wait("jump from links to the passage's branch", lambda tree: "graph-3d-crumb-Inbox" in tree and
            "graph-3d-item-" + PASSAGE in tree)
    ui.press("graph-3d-back")
    ui.wait("link step retained on return", lambda tree: "graph-3d-from" in tree and
            "2 links" in line(tree, "graph-3d-distance-links"))
    ui.press("graph-3d-back")
    selected(ui, METHODS)
    find(ui, PASSAGE)
    ui.wait("two linked files", lambda tree: "2 links" in line(tree, "graph-3d-distance-links")
            and "graph-3d-item-" + PASSAGE in tree)
    ui.press("graph-3d-compare")
    ui.wait("isolated routes", lambda tree: "graph-3d-comparing" in tree and
            all("graph-3d-item-" + path in tree for path in (index, METHODS, PASSAGE))
            and "graph-3d-item-Sources" not in tree)
    snapshot("comparison")
    ui.press("graph-3d-end-comparison")
    ui.wait("link step restored", lambda tree: "graph-3d-from" in tree and
            PASSAGE in line(tree, "graph-3d-path"))
    ui.press("graph-3d-disconnected")
    ui.wait("an unreachable file", lambda tree: "No path" in line(tree, "graph-3d-distance-links")
            and "No path" in line(tree, "graph-3d-level"))
    ui.press("graph-3d-from")
    ui.wait("first step around the start", lambda tree: "Step 1" in line(tree, "graph-3d-level")
            and "graph-3d-item-" + METHODS in tree and index in line(tree, "graph-3d-path"))
    ui.press("graph-3d-back")
    ui.wait("unreachable group again", lambda tree: "No path" in line(tree, "graph-3d-level"))
    ui.press("graph-3d-back")
    selected(ui, PASSAGE)
    ui.press("graph-3d-cloud")
    # The level strip scrolls to the selected step on a compact Cloud.
    ui.path("graph-3d-layer-2")
    snapshot("step-cloud")
    ui.press("graph-3d-disconnected")
    ui.wait("no path in the overview", lambda tree: "No path" in line(tree, "graph-3d-distance-links"))
    ui.press("graph-3d-from")
    selected(ui, index)
    ui.path("graph-3d-item-" + index)
    ui.press("graph-3d-orbit")
    ui.wait("orbit at the first connected step", lambda tree: "Step 1" in line(tree, "graph-3d-level")
            and "graph-3d-item-" + METHODS in tree)
    ui.press("graph-3d-list")
    ui.path("graph-3d-row-" + index)
    ui.run("set-text", ui.path("graph-3d-list-query"), PASSAGE)
    ui.wait("one matching path", lambda tree: "1 result" in line(tree, "graph-3d-results")
            and "graph-3d-row-" + PASSAGE in tree)
    ui.press("graph-3d-locate-" + PASSAGE)
    selected(ui, PASSAGE)
    ui.wait("revealed in the graph", lambda tree: "graph-3d-item-" + PASSAGE in tree
            and "2 links" in line(tree, "graph-3d-distance-links"))
    print("Branch, camera history, page round trip, folder up, root, whole-graph search and two links passed.", flush=True)


def check_resize(ui, deepest, path):
    # Keep the query on the first item of a wide page and select its last
    # file. The same choice now falls on a different page after shrinking.
    jump(ui, "graph-3d-range", 1189)
    selected(ui, deepest + "/Hydrophone 1188.md")
    ui.press("graph-3d-item-" + path)
    selected(ui, path)
    ui.press("graph-3d-compare")
    ui.path("graph-3d-route-reader")
    size_reader(ui, True)
    ui.press("graph-3d-end-comparison")
    ui.wait("same file on the narrower page", lambda tree: "graph-3d-item-" + path in tree
            and path in line(tree, "graph-3d-path"))
    ui.press("graph-2d")
    ui.path("graph-fit")
    size_reader(ui, False)
    ui.press("graph-3d")
    ui.wait("same place when switching back from 2D", lambda tree: "graph-3d-item-" + path in tree
            and path in line(tree, "graph-3d-path") and "graph-3d-crumb-" + deepest in tree)
    print("Resize during comparison and 2D round trip retained the same file and folder.", flush=True)


def inspect_deep(ui, snapshot):
    deepest = "/".join(ATLAS)
    first = ATLAS[0]
    ui.path("graph-3d-overview")
    ui.press("graph-3d-unfold")
    ui.path("graph-3d-item-" + first)
    jump(ui, "graph-3d-level", 13)
    ui.wait("jump to the deepest records", lambda tree: "13 / 13" in line(tree, "graph-3d-level")
            and "graph-3d-item-" + deepest in tree)
    snapshot("level-jump")
    ui.press("graph-3d-back")
    ui.path("graph-3d-item-" + first)
    enter_folder(ui, first, pointer=True)
    snapshot("branch")
    for end in (3, 5, 7, 9):
        branch = "/".join(ATLAS[:end])
        enter_folder(ui, branch)
    snapshot("deep")
    ui.path("graph-3d-ancestors")
    ui.press("graph-3d-up")
    ui.path("graph-3d-crumb-" + "/".join(ATLAS[:8]))
    ui.press("graph-3d-back")
    ui.path("graph-3d-crumb-" + "/".join(ATLAS[:9]))
    find(ui, deepest + "/" + DEEP_TITLE + ".md")
    ui.wait("long title in the last folder", lambda tree: "13 / 13" in line(tree, "graph-3d-level")
            and "graph-3d-crumb-" + deepest in tree)
    snapshot("long")
    page_branch(ui, deepest, snapshot)
    jump(ui, "graph-3d-range", 1200)
    path = deepest + "/Hydrophone 1199.md"
    selected(ui, path)
    ui.path("graph-3d-item-" + path)
    ui.press("graph-3d-range")
    ui.press("graph-3d-jump-last")
    selected(ui, LAST_LEDGER)
    ui.press("graph-3d-back")
    selected(ui, path)
    ui.press("graph-3d-crumb-" + deepest)
    ui.press("graph-3d-find-here")
    ui.run("set-text", ui.path("graph-3d-list-query"), "Hydrophone 1199")
    ui.path("graph-3d-locate-" + path)
    snapshot("filtered-list")
    if ui.background:
        ui.press("graph-3d-locate-" + path)
    else:
        ui.run("key", "return")
    selected(ui, path)
    ui.wait("last page with named target", lambda tree: "graph-3d-item-" + path in tree)
    snapshot("located")
    ui.press("graph-3d-back")
    ui.wait("same branch search", lambda tree: "Hydrophone 1199" in line(tree, "graph-3d-list-query")
            and "graph-3d-row-" + path in tree)
    ui.press("graph-3d-locate-" + path)
    selected(ui, path)
    if ui.frame("reader")[2] >= 1420:
        check_resize(ui, deepest, path)
    find(ui, LAST_LEDGER)
    ui.press("graph-3d-pin")
    ui.wait("wide first step", lambda tree: "graph-3d-range" in tree and "Station ledger" in line(tree, "graph-3d-from"))
    snapshot("links")
    find(ui, METHODS)
    ui.wait("12 real links", lambda tree: "12 links" in line(tree, "graph-3d-distance-links"))
    ui.press("graph-3d-compare")
    ui.wait("both walks in full", lambda tree: "graph-3d-route-reader" in tree and
            "graph-3d-route-link-0" in tree and "graph-3d-route-tree-0" in tree and
            any(key.startswith("graph-3d-step-") and "Link · Wikilink" in row for key, (_, row) in tree.items()))
    snapshot("paths")
    ui.press("graph-3d-end-comparison")
    ui.path("graph-3d-from")
    ui.press("graph-3d-tree")
    ui.path("graph-3d-level")
    print("Thirteen levels, direct level and item jumps, ancestor history, 1,202 siblings, scoped search and twelve links passed.", flush=True)


def exercise_depth(ui, case, compact, capture):
    def snapshot(name):
        if capture:
            time.sleep(0.25)
            capture(ui, name + ".png", "reader")

    def contents():
        return {p: p.read_bytes() for p in ui.marker.parents[1].rglob("*")
                if p.suffix.lower() in (".pdf", ".md")}

    original = contents() if case in ("reading", "mixed", "launch") else None
    if not ui.background:
        ui.run("activate")
    size_reader(ui, compact)
    print(ui.run("workspace").strip(), flush=True)
    if case in ("reading", "mixed"):
        ui.active_note(MAP)
        if ui.background:
            ui.press("open-vault-graph")
        else:
            ui.run("key", "g", "command", "shift")
        ui.path("graph-fit")
        snapshot("toolbar")
        if ui.background:
            ui.press("graph-3d")
        else:
            point(ui, "graph-3d")
        canvas(ui)
        snapshot("workspace")
        ui.press("graph-expand")
    nodes = canvas(ui)
    print("Graph canvas:", ui.frame("graph-3d-canvas", nodes=nodes), flush=True)
    if capture and not ui.background:
        # A previous window can leave the pointer over a different card.
        # Compare the same resting state across builds and window sizes.
        point(ui, "graph-settings", "hover")
        ui.wait("no card under the pointer", lambda tree: "graph-3d-hover" not in tree)
    snapshot("depth")
    if case == "mixed":
        inspect_mixed(ui, snapshot)
    elif case == "deep":
        inspect_deep(ui, snapshot)
    else:
        if case in ("reading", "launch"):
            labels = {"graph-3d-item-" + path for path in [METHODS, PASSAGE, OTHER, MAP, PDF, OUTLINE]}
            ui.wait("all six file labels", lambda tree: labels <= tree.keys())
        if case in ("reading", "launch") and not ui.background:
            ui.press("graph-3d-help")
            ui.wait("3D reading guide", lambda tree: "A dash means no path" in ui.last_tree)
            ui.run("key", "escape")
            ui.wait("guide dismissed", lambda tree: "A dash means no path" not in ui.last_tree)
            name = "graph-3d-item-" + PASSAGE
            before = ui.frame(name)
            ui.run("activate")
            point(ui, "graph-settings", "hover")
            point(ui, "graph-3d-item-" + OTHER, "hover")
            ui.wait("source of the upper citation", lambda tree: OTHER in line(tree, "graph-3d-hover"))
            snapshot("citation")
            point(ui, name, "hover")
            ui.wait("full path on hover", lambda tree: PASSAGE in line(tree, "graph-3d-hover"))
            check(ui.frame(name) == before, "Hover displaced its target")
            point(ui, name)
            selected(ui, PASSAGE)
            inspect_camera(ui)
        ui.press("graph-3d-side")
        snapshot("side")
        if case in ("reading", "launch"):
            ui.press("graph-3d-list")
            ui.press("graph-3d-row-Inbox")
            selected(ui, "Inbox")
        ui.press("graph-3d-cloud")
        ui.path("graph-3d-overview")
        snapshot("cloud")
        if case in ("2000", "50000"):
            ui.press("graph-3d-layer-4")
            ui.wait("enter file level from the full cloud", lambda tree:
                    "4 / 4" in line(tree, "graph-3d-level") and "graph-3d-range" in tree)
            snapshot("layer")
            ui.press("graph-3d-back")
            ui.path("graph-3d-overview")
        ui.press("graph-3d-map")
        if case in ("reading", "launch"):
            ui.wait("Map retains the selected folder and its visible files", lambda tree:
                    "graph-3d-item-Inbox" in tree and "graph-3d-item-/" not in tree
                    and "graph-3d-item-" + PASSAGE in tree)
        snapshot("map")
        ui.press("graph-3d-orbit")
        if case in ("reading", "launch"):
            compare_files(ui, snapshot)
            scope_and_filter(ui, snapshot)
        else:
            ui.path("graph-3d-level")
            inspect_large(ui, snapshot)
    ui.press("graph-2d")
    ui.path("graph-fit")
    if ui.background:
        ui.press("graph-3d")
        canvas(ui)
        if original is not None:
            check(original == contents(), "3D graph navigation changed a note or PDF")
        print("Background 3D and 2D round trip passed. No foreground, keyboard, menu or pointer checks.", flush=True)
        return
    if original is not None:
        ui.run("key", "w", "command")
        ui.wait("returned to reader", lambda tree: "graph-scope" not in tree and "active-note-path" in tree)
    ui.run("key", "g", "command", "option")
    canvas(ui)
    ui.press("graph-2d")
    ui.path("graph-fit")
    # Menu commands are routed by the key window. AXPress alone can target
    # a background reader whose application menu is intentionally disabled.
    ui.run("activate")
    ui.run("press-menu", "Vault", "3D Graph")
    canvas(ui)
    if original is not None:
        check(original == contents(), "3D graph navigation changed a note or PDF")
    print("3D view, 2D return, direct shortcut and Vault menu passed.", flush=True)
