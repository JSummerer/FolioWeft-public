# Maintaining FolioWeft

Run all commands from the top folder of the repository.

- [Build](#build)
- [Test](#test)
- [Make a change](#make-a-change)
- [Routine upkeep](#routine-upkeep)
- [Troubleshooting](#troubleshooting)

## Build

```sh
./scripts/build-app.sh -c release
```

This builds the app, packs it as `.build/FolioWeft.app` and signs it for this Mac. Leave out `-c release` for a debug build. It compiles faster after small changes, but the app runs slower. Both use the same place, so the last build wins.

**A second build beside the first.** Set a name to get a separate app with its own settings and saved keys. This is useful for trying a change while you keep using the normal build. Recent vaults and search history are shared between builds. Don't open the same vault in two of them.

```sh
FOLIOWEFT_DELIVERY=trial ./scripts/build-app.sh
FOLIOWEFT_DELIVERY=trial ./scripts/open-example.sh
```

The app is then at `.build/trial/FolioWeft.app`.

**Open a vault directly** by passing its full path:

```sh
open -n .build/FolioWeft.app --args --vault "$HOME/FolioWeft/Notes"
```

## Test

```sh
./scripts/check.py
```

This runs all offline tests, about 930, in its own build under `.build/checks`. It needs no model, no network after the first download, and it never touches your notes. The tests work on temporary copies of the example vault.

While you work, run only what fits your change:

```sh
# Search panel and results
./scripts/check.py --filter 'LibrarySearchTests|SearchAndTabsTests|PassageSearchTests'

# Related notes, search history, search terms
./scripts/check.py --search

# Saving, moving, Undo, recovery
./scripts/check.py --filter 'MoveTests|MoveParityTests|WriterTests|TransactionTests'

# Editor
./scripts/check.py --filter 'Markdown|Editor|Toolbar'

# PDFs and citations
./scripts/check.py --filter 'PDF|SourceUsesTests|QuoteEvidenceTests'

# Graph
./scripts/check.py --filter Graph

# Models and requests
./scripts/check.py --filter 'Model|FilingTests|ExplanationTests'
```

### Checks in the running app

`scripts/check-workspace.py` opens the app on a temporary vault, clicks through it and closes it again. For example:

```sh
./scripts/check-workspace.py --build --vault-search
```

- Your terminal needs permission under **System Settings → Privacy & Security → Accessibility**. Add Screen Recording if you use `--images`.
- Most of these checks use the real pointer and keyboard. Don't use the Mac while one runs, and run one at a time.
- `--help` lists all of them. `--built-in` centers the window on a MacBook's own display.

These checks were not run for this public snapshot. The offline tests were.

### Check with a real local model

This is optional. Load a model in LM Studio as described in the [guide](guide.md#models), then:

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
FOLIOWEFT_CHECK_LOCAL_MODEL=1 swift test --filter LocalModelCheck
```

It uses fictional notes. It checks that requests and replies work, not whether the answers are good.

## Make a change

1. Create a branch.
2. Read the [rules that protect the notes](architecture.md#rules-that-protect-the-notes) if your change reads or writes files.
3. Make the change and add a test for it. Core tests are in `Tests/FolioWeftCoreTests`, app tests in `Tests/FolioWeftTests`. They use Swift Testing (`@Test`, `#expect`).
4. Run the matching tests, then `./scripts/check.py` once at the end.
5. Try it in the app with one of the example vaults.
6. Update the [user guide](guide.md) if something looks or works differently, and [CONVENTIONS.md](../Examples/CONVENTIONS.md) if a file format changed.
7. Open a pull request that says what changed and which checks passed. For a larger change, open an issue first.

**Changing a file format.** Existing vaults must keep working. In `activity.jsonl`, only add optional fields: older versions skip unknown fields, but refuse a log with an unknown event type.

## Routine upkeep

**Update GRDB.** The version is pinned exactly.

1. Read the [GRDB release notes](https://github.com/groue/GRDB.swift/releases).
2. Change the number after `exact:` in `Package.swift`.
3. Run `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift package update`, which updates `Package.resolved`.
4. Run `./scripts/check.py` and commit both files.

**After a new Xcode or macOS.** Rebuild and run `./scripts/check.py`. If the build reports stale modules, [start from a clean build](#troubleshooting).

**App version.** Change `CFBundleShortVersionString` and `CFBundleVersion` in `scripts/build-app.sh`.

**App icon.** Edit `scripts/draw-app-icon.swift`, then:

```sh
swift scripts/draw-app-icon.swift .build/FolioWeft.iconset
iconutil -c icns .build/FolioWeft.iconset -o Resources/FolioWeft.icns
```

**Giving the app to someone else.** Ask them to build it. The build is signed only for local use, so macOS will warn about or block a copy that was downloaded. Offering a download would need an Apple Developer account, signing and notarization. None of that is set up.

There is no automatic check on GitHub. Run the tests on your Mac before you merge.

## Troubleshooting

| What you see | What to do |
| --- | --- |
| `xcrun: error` or a missing SDK or module right at the start | Install Xcode in `/Applications` and open it once. If it is somewhere else, run `export DEVELOPER_DIR=/path/to/Xcode.app/Contents/Developer` first. |
| "Use a checkout outside Documents, Desktop and iCloud" | Move the cloned folder, for example to `~/Developer`, then start from a clean build. |
| "Build FolioWeft with scripts/build-app.sh first." | Run `./scripts/build-app.sh -c release`. |
| The app says the folder must contain `.folioweft/disposable` | Add the marker as in [Use your own notes](../README.md#use-your-own-notes). |
| "Choose a disposable vault outside Documents, Desktop and iCloud" | Move the copy of your notes, for example to `~/FolioWeft/Notes`. |
| Changes are missing after a rebuild | Quit the app with ⌘Q and open it again. A running app keeps the old version. |
| "The demo vault does not have a safe disposable marker" or "The graph example is incomplete" | Creating the example was interrupted. Move the folder named in the message to the Trash and run the command again. |
| macOS asks for Keychain access after a rebuild | A new build has a new signature. Allow it, or enter the key again in Settings. |
| "The vault is busy" | Another FolioWeft window or process is writing to the same folder. Close it. |
| A move or save stops with a file name | Something about that file is unclear, such as an outside edit or an ambiguous link. Fix the named file, press ⌘R and try again. |
| No folder suggestion | The Filing panel gives the reason. Check that the LM Studio server is running on port 1234. |

**Start from a clean build.** Do this after moving the repository or when the compiler reports stale files. Quit the app, delete the folder `.build` in the repository and build again. This also deletes the example copies in it, including anything you wrote there.
