"""A fictional field notebook for trying the whole-vault graph without private files."""
from pathlib import Path
import random
import sys


SUBJECTS = {
    "Ocean": ["Ocean currents", "Tidal clocks", "Wave energy", "Deep water", "Shorelines", "Sediment cores"],
    "Ecology": ["Kelp forests", "Reef surveys", "Salt marshes", "Seagrass", "Migration", "Fisheries"],
    "Weather": ["Polar ice", "Wind maps", "Fog signals", "Rain shadows", "Storm tracks", "Sea temperature"],
    "Navigation": ["Harbor charts", "Coastal lights", "Dead reckoning", "Night navigation", "Sailing routes"],
    "Research": ["Field methods", "Ocean acoustics", "Open archives", "Citizen science", "Research ethics"],
}

ATLAS = ("Atlas", "Ocean science", "Antarctica", "Weddell Sea", "Filchner shelf", "Moorings",
         "Season 2026", "February", "Transect C", "Station 07", "Calibration", "Recordings")
LAST_LEDGER = "/".join(ATLAS) + "/Station ledger 12.md"
DEEP_TITLE = "Comparing winter pressure readings before and after the long hydrophone deployment"


def populate(vault, total=2000):
    marker = vault / ".folioweft/disposable"
    if marker.resolve() != marker or not marker.is_file():
        raise ValueError("The graph example needs a marked, local disposable copy.")
    root = vault / "Expedition"
    root.mkdir()
    rng = random.Random(72)
    hubs = [(folder, title) for folder, titles in SUBJECTS.items() for title in titles]
    weights = [rng.randint(25, 115) for _ in hubs]
    # Six files in the reading example, plus one index for each topic.
    budget = total - 6 - len(hubs)
    sizes = [round(budget * sum(weights[:i]) / sum(weights)) for i in range(len(hubs) + 1)]
    for i, (folder, hub) in enumerate(hubs):
        area = root / folder / hub
        area.mkdir(parents=True)
        neighbors = [hubs[(i + 1) % len(hubs)][1]]
        if i % 4 == 0:
            neighbors.append(hubs[(i + 7) % len(hubs)][1])
        if hub in ("Tidal clocks", "Wind maps", "Field methods"):
            neighbors.append("Reading checklist")
        if hub == "Field methods":
            neighbors.append("Observation protocol")
        body = f"# {hub}\n\nField index of the fictional expedition.\n\n"
        body += "\n".join(f"- [[{note}]]" for note in neighbors)
        (area / f"{hub}.md").write_text(body + "\n", encoding="utf-8")
        count = sizes[i + 1] - sizes[i]
        for j in range(count):
            title = f"{hub} · {j + 1:03}"
            # A mix of indexes, short chains, cross-linked logs and isolated notes.
            series = j - j % 24
            parent = hub if j == series or (j < 125 and rng.random() < 0.52) else f"{hub} · {series + 1:03}"
            links = [parent]
            if j and rng.random() < 0.67:
                links.append(f"{hub} · {j:03}")
            if j > series + 3 and i % 3 != 0:
                links.append(f"{hub} · {rng.randrange(series + 2, j):03}")
            if j == 3 or (j < 100 and rng.random() < 0.024):
                links.append(hubs[(i + 9) % len(hubs)][1])
            if j == count - 1 and i % 2 == 0:
                links = []
            body = f"# {title}\n\nFictional field log {j + 1} for the {folder.lower()} collection.\n\n"
            body += "  ".join(f"[[{name}]]" for name in dict.fromkeys(links))
            (area / f"{title}.md").write_text(body + "\n", encoding="utf-8")


def populate_deep(vault):
    """Keep the original 2k example intact and add deep, wide and disconnected paths."""
    populate(vault, 2000)
    parent = "Observation protocol"
    folder = vault
    for level, section in enumerate(ATLAS, start=1):
        folder = folder / section
        folder.mkdir()
        name = f"Station ledger {level:02d}"
        (folder / f"{name}.md").write_text(f"# {name}\n\nPrevious record: [[{parent}]]\n", encoding="utf-8")
        parent = name
    for index in range(1, 1201):
        name = f"Hydrophone {index:04d}"
        (folder / f"{name}.md").write_text(f"# {name}\n\n[[{parent}]]\n", encoding="utf-8")
    (folder / f"{DEEP_TITLE}.md").write_text(f"# {DEEP_TITLE}\n\n[[{parent}]]\n", encoding="utf-8")
    for site in ("North", "South"):
        point = folder.parent / site
        point.mkdir()
        (point / "Drift.md").write_text(f"# Drift\n\nAn isolated record from {site}.\n", encoding="utf-8")


if __name__ == "__main__":
    if len(sys.argv) != 3 or sys.argv[2] not in ("2000", "50000", "deep"):
        raise SystemExit("Use scripts/open-example.sh --graph, --graph-large or --graph-3d deep")
    if sys.argv[2] == "deep":
        populate_deep(Path(sys.argv[1]))
    else:
        populate(Path(sys.argv[1]), int(sys.argv[2]))
