# AGENTS.md

Instructions for AI coding agents (Claude Code, Codex, Cursor and others). People should start with [README.md](README.md).

## What this is

FolioWeft is a native Mac app for Markdown notes, PDF passages and the links between them. It is a Swift package: `FolioWeftCore` holds the logic, `FolioWeft` is the SwiftUI and AppKit app. It is a prototype, and this repository is a public snapshot of it.

Read as needed:

- [docs/architecture.md](docs/architecture.md) before changing code: file map, data flow, safety rules
- [docs/maintaining.md](docs/maintaining.md) for builds, tests, upkeep and troubleshooting
- [docs/guide.md](docs/guide.md) for what a feature should do for the user
- [Examples/CONVENTIONS.md](Examples/CONVENTIONS.md) before touching a file format

## Commands

Run from the repository root.

```sh
./scripts/build-app.sh -c release      # build .build/FolioWeft.app
./scripts/open-example.sh              # open it on a copy of the example notes
./scripts/check.py                     # all offline tests
./scripts/check.py --filter Graph      # tests whose name matches a regular expression
```

- The scripts use Xcode at `/Applications/Xcode.app`. Set `DEVELOPER_DIR` if it is somewhere else. If you call `swift` directly, set `DEVELOPER_DIR` too.
- The first build downloads GRDB and takes several minutes. Allow a long timeout.
- `FOLIOWEFT_DELIVERY=<name>` before a build or open command gives a separate app under `.build/<name>` with its own settings. Recent vaults and history are shared. Use it when the user already has FolioWeft open.

## Helping someone install it

1. Check that the Mac has Xcode and that the clone is outside Documents, Desktop and iCloud. The launcher refuses those places.
2. Build, then open the example. Both commands are above.
3. For their own notes, follow [Use your own notes](README.md#use-your-own-notes). Always work on a copy. Ask the user where their notes are and where the copy should go.

## Safety

- **Never add the marker `.folioweft/disposable` to someone's original notes**, and never remove or weaken the check for it. The marker means the app may change this folder.
- Do not read, print, commit or upload the user's notes, vault history or API keys. For tests and demos use the example vaults or a temporary copy.
- Do not delete or trim anything in a vault's `.folioweft` folder to get past an error. It holds the only copy of the history. Copy the whole vault first and use the app's recovery view.
- Ask before sending anything to a hosted model or running something that costs money. The offline tests need no model.
- `scripts/check-workspace.py` takes over the pointer and keyboard and needs Accessibility permission. Tell the user before you run it.
- Close only the app processes you started yourself.

## When you change code

- Keep vault, search and model logic in `FolioWeftCore`, without SwiftUI or AppKit.
- Write to a vault only through `VaultTransaction`. Follow the [rules that protect the notes](docs/architecture.md#rules-that-protect-the-notes).
- Match the surrounding style: small types, few comments, and comments that explain why. Text in the app is short, plain English and says what the user can do next.
- Add a test for the behavior you change. Tests use Swift Testing (`@Test`, `#expect`) and temporary vaults. See `Tests/FolioWeftTests/WorkspaceFixture.swift`.
- Run the matching `--filter` while working and the full `./scripts/check.py` once at the end. Report failures as they are.
- Update the guide, architecture or conventions when behavior, structure or a file format changes.
- GRDB is the only dependency. Ask before adding another.
- `.build/` is generated and not committed. It also contains the user's example copies, so ask before deleting it.
- Commit or push only when the user asks.
