#!/usr/bin/env python3
"""Run offline Swift checks in the same incremental build used for native verification."""
import argparse
import hashlib
import os
from pathlib import Path
import subprocess


ROOT = Path(__file__).resolve().parents[1]
DELIVERY = ROOT / ".build/checks"
FLAGS = ["--disable-sandbox", "--disable-automatic-resolution", "-j", "6"]
SEARCH = ("DiscoveryTests|ConceptSearch|SuggestionHistoryTests|RelationshipEvidenceTests|"
          "OntologyBoundaryTests|aLateInspectorRefreshCannotEraseLinkUndoOrRedo")


def environment():
    if DELIVERY.resolve() != DELIVERY:
        raise RuntimeError("Use a local .build/checks directory without symbolic links.")
    env = os.environ.copy()
    # Diagnostics, scale tests, and live providers have their own explicit commands.
    for key in list(env):
        if key.startswith("FOLIOWEFT_") and key != "FOLIOWEFT_WINDOW":
            del env[key]
    env.setdefault("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
    env["CLANG_MODULE_CACHE_PATH"] = str(DELIVERY / "ModuleCache")
    env["FOLIOWEFT_DELIVERY"] = DELIVERY.name
    return env


def prepare_workspace():
    """Called under the desktop lock. SwiftPM owns incremental app builds."""
    env = environment()
    subprocess.run([ROOT / "scripts/build-app.sh", *FLAGS], cwd=ROOT, env=env, check=True)
    source = ROOT / "scripts/acceptance-ui.swift"
    driver = DELIVERY / "acceptance-ui"
    receipt = DELIVERY / "acceptance-ui.sha256"
    if driver.is_symlink() or receipt.is_symlink():
        raise RuntimeError("Use a local driver and receipt.")
    # The standalone AX helper isn't a SwiftPM target. Check the binary as
    # well as the inputs so a manually replaced helper can't inherit its stamp.
    signature = hashlib.sha256(source.read_bytes())
    for args in (["--find", "swiftc"], ["swiftc", "--version"], ["--show-sdk-path"], ["--show-sdk-build-version"]):
        signature.update(subprocess.check_output(["xcrun", "--sdk", "macosx", *args], env=env))

    def stamp():
        return signature.hexdigest() + " " + hashlib.sha256(driver.read_bytes()).hexdigest() + "\n"

    if driver.is_file() and os.access(driver, os.X_OK) and receipt.is_file() and receipt.read_text() == stamp():
        print("Reusing the verified Accessibility driver.", flush=True)
    else:
        subprocess.run(["xcrun", "--sdk", "macosx", "swiftc", "-module-cache-path", env["CLANG_MODULE_CACHE_PATH"],
                        source, "-o", driver], env=env, check=True)
        receipt.write_text(stamp())
    return DELIVERY


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    subset = parser.add_mutually_exclusive_group()
    subset.add_argument("--search", action="store_true", help="discovery, concepts, access, history and link Undo")
    subset.add_argument("--filter", help="Swift Testing name or regular expression")
    args = parser.parse_args()
    command = ["swift", "test", "--scratch-path", str(DELIVERY), *FLAGS, "--skip", "LocalModelCheck"]
    if args.search or args.filter is not None:
        if not args.search and not args.filter.strip():
            parser.error("Provide a test name or regular expression.")
        command.extend(["--filter", SEARCH if args.search else args.filter])
    os.chdir(ROOT)
    os.execvpe(command[0], command, environment())


if __name__ == "__main__":
    main()
