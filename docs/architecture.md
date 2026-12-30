# Architecture

FolioWeft is a Swift package with two parts:

- **`FolioWeftCore`** reads and writes the vault, keeps the search index and prepares model requests. It knows nothing about windows or SwiftUI.
- **`FolioWeft`** is the Mac app on top of it, written in SwiftUI and AppKit.

The only outside dependency is [GRDB](https://github.com/groue/GRDB.swift), which provides SQLite. PDFs use Apple's PDFKit, and the graph is drawn with Metal.

## Where to find things

| You want to change | Look in |
| --- | --- |
| How notes and links are read | `Sources/FolioWeftCore/NoteDocument.swift`, `WikiLinkSpan.swift`, `NoteRelationshipResolver.swift` |
| How files are written | `VaultWriter.swift`, `VaultMoves.swift`, `VaultTransaction.swift` in the core |
| Search and the index | `VaultIndex.swift`, `PassageSearch.swift`, `DiscoverySearch.swift` in the core |
| PDFs as sources, checking quotes | `SourceCatalog.swift`, `SourceUses.swift`, `QuoteEvidence.swift` in the core |
| Folder suggestions and comparisons | `FilingService.swift`, `ExplanationService.swift`, `ModelContextBuilder.swift` in the core |
| Model servers | `LocalModel.swift`, `ReviewedModel.swift`, `ChatCompletions.swift` in the core, `ModelKeychain.swift` in the app |
| Search history, search terms | `Sources/FolioWeftCore/History`, `Sources/FolioWeftCore/Concepts` |
| App start and opening a vault | `Sources/FolioWeft/FolioWeftApp.swift` |
| The state of the open vault | `Sources/FolioWeft/VaultSession.swift` (the largest file, it connects the views to the core) |
| Editor | `Sources/FolioWeft/MarkdownEditor.swift`, `Sources/FolioWeft/Formatting` |
| Tabs, search panel, settings, windows | `Sources/FolioWeft/Workspace` |
| Graph | `Sources/FolioWeft/Graph` (files starting with `GraphDepth` and `GraphCloud` belong to 3D) |

Most files start their main type with a short comment on what it guarantees. Read it before you change the type.

## What happens when

**A vault opens.** `VaultWriteGate` checks the marker and the location. `VaultTransaction` finishes or reports an interrupted write. `VaultIndex` reads all Markdown files. PDF text follows in the background. `VaultSession` then holds the open vault.

**A note is saved or moved.** `VaultWriter` or `VaultMoves` plans the change with the bytes it expects on disk. `VaultTransaction` checks that the file still has those bytes, writes a journal and then replaces the file. If someone else changed the file in the meantime, the write stops. A move also rewrites the links that would break. The index catches up afterwards.

**A model is asked.** `ModelContextBuilder` builds the request once, within a size limit. The bytes the app shows are the bytes it sends. `LMStudioModel` may run on its own because it only talks to an address on this Mac. You can inspect its requests afterwards. Any other server is a `ReviewedModel`, which shows each request first and needs your approval.

## Moving through the 3D graph

Each graph picture owns a `GraphDepthLoader` and a `GraphMeshCache`. The loader prepares the layout and the selected group's files and links off the main thread. The cache keeps the full mesh, one isolated group and the current highlighted connections. A camera turn reuses their membership and GPU buffers while projecting the new positions and clipping the lines again.

`GraphDepthInput` and `GraphDepthRoaming` handle gestures and held keys. `GraphCloudMotion` presents intermediate poses while navigation records destinations. `GraphDepthCanvas` keeps the last highlighted note and inspector link during motion. `GraphCloudTitles` controls when names can be drawn and clicked. Both Metal and the Canvas fallback use the same file indices and draw visible markers from back to front.

## What is in a vault

Notes and PDFs are ordinary files. FolioWeft creates `Inbox` for captures and `Sources` for added PDFs. Its own files are in `.folioweft`:

| File | Purpose | Can it be rebuilt? |
| --- | --- | --- |
| `disposable` | Marker: this folder may be changed by the app | You create it yourself |
| `activity.jsonl` | History of captures, moves and decisions, needed for Undo | **No** |
| `sources.json` | Identity and checksum of each PDF | **No** |
| `judgments.jsonl` | Your "supports" and "contradicts" decisions | **No** |
| `templates.json` | Your note templates | **No** |
| `index.sqlite3` | Search index | Yes, when the vault opens |
| `transaction*` | Journal and backups of a write in progress | **Keep it**, recovery needs it |

The exact formats are in [Examples/CONVENTIONS.md](../Examples/CONVENTIONS.md).

Outside the vault, the app stores window state, recent vaults and optional history in `~/Library/Application Support/FolioWeft`, settings in the macOS preferences, and API keys in the Keychain.

## Rules that protect the notes

Keep these when you change the code. The tests cover most of them.

1. **Write only through `VaultTransaction`.** It holds the lock, checks for outside changes and makes interrupted writes recoverable.
2. **Only marked folders.** No code path may open or write a vault without `VaultWriteGate`.
3. **Files are the truth, the index is a copy.** Deleting `index.sqlite3` must never lose anything.
4. **Keep the owner's text byte for byte.** An edit changes only the part it is about. Original captures stay in the history.
5. **Links stay portable.** Use relative Markdown paths and page links such as `Paper.pdf#page=2`.
6. **Only the user decides** what supports or contradicts a claim, and where a note is filed. A model can only suggest.
7. **Show what is sent.** The request on screen and the request on the wire are the same bytes. Keys never appear in either. They only go into the authorization header.
8. **Hidden checks stay hidden.** When the optional filing check hides a suggestion, no preview or panel may reveal it before the user has decided.
