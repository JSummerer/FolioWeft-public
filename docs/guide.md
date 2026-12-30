# User guide

This guide assumes the app is [built](../README.md#install) and an example is open. A **vault** is the folder with your notes and PDFs.

- [Open a vault](#open-a-vault)
- [Capture and write](#capture-and-write)
- [Search](#search)
- [Read PDFs and save passages](#read-pdfs-and-save-passages)
- [Connect notes](#connect-notes)
- [Compare searches](#compare-searches)
- [File notes in folders](#file-notes-in-folders)
- [Graph](#graph)
- [Models](#models)
- [Drafts, Undo and recovery](#drafts-undo-and-recovery)
- [Keyboard shortcuts](#keyboard-shortcuts)
- [Known limits](#known-limits)

## Open a vault

Choose **File → Open Vault** (⌘O) or drop a marked folder on the welcome screen. The folder needs the marker file described in [Use your own notes](../README.md#use-your-own-notes). In the folder picker, ⇧⌘. shows hidden folders.

The welcome screen lists up to five recent vaults. To switch while reading, click the vault name at the bottom of the sidebar.

When you open the same vault again, your tabs, reading positions and graph come back. You can turn this off in **Settings → Workspace**.

**Example vaults.** Each command makes its own copy under `.build/` the first time and reuses it afterwards.

| Command | What opens |
| --- | --- |
| `./scripts/open-example.sh` | A small reading vault with one PDF |
| `./scripts/open-example.sh --writing` | The same vault with a field journal for trying the editor |
| `./scripts/open-example.sh --concepts` | A tiny vault for [comparing searches](#compare-searches) |
| `./scripts/open-example.sh --graph` | 2,000 files in the 2D graph |
| `./scripts/open-example.sh --graph-large` | 50,000 files in the 2D graph |
| `./scripts/open-example.sh --graph-3d` | The reading vault in 3D |
| `./scripts/open-example.sh --graph-3d deep` | A folder tree with 13 levels in 3D |
| `./scripts/open-example.sh --graph-3d cloud` | 50,000 files in 3D |

Close FolioWeft before you start an example without `--graph-3d`. The 3D examples open in their own window. Add `--fresh` to a 3D example for a new copy.

## Capture and write

**Quick Capture** (⌘K) saves text, a web address or Markdown to `Inbox`. Nothing is fetched from the web.

**New Note** (⌘N) starts a blank note or uses a template. **⌘S** saves. A gold square on a tab marks unsaved changes.

**Two editing modes.** **Live Preview** styles the text as you type. **Source** shows the whole Markdown file. Switch above the note.

**Formatting.** Click **Format** or press ⇧⌘T for the toolbar. Its **…** menu has the advanced toolbar and lets you choose the buttons.

**Links.**

- Type `[[` and part of a note name, then press Tab to insert the suggestion. Type `[[#` for a heading in the same note.
- Select words and press **⇧⌘K** to link to a file, a heading or the open PDF page.
- Click a link in Live Preview, or ⌘-click it in Source, to follow it.

**Properties** at the top of a note shows its front matter, such as tags. Use **Add property** for a new field. Nested values can only be edited in Source.

**Quick Edit** (⌥⌘E) moves the note to a small window, so you can write beside a PDF. Press it again to bring the note back.

**Rename, move or delete** with a right-click on the note in Files. Links to a renamed or moved note are updated in the other notes. Deleted notes go to the Mac's Trash.

### Templates

In **New Note**, choose **New template…**, write the Markdown and save it. Put `{{cursor}}` where typing should start. Write local links from the top of the vault, such as `[Plan](Projects/Plan.md)`. FolioWeft adjusts them to the folder of each new note. Templates belong to the vault and never run scripts.

## Search

Press **⌘F**. Type whole words or at least their first three letters. Results show the matching paragraph or PDF page.

- **↑ and ↓** select a result, **Return** opens it at the right place.
- **⌘Return** shows more matches in the same file.
- **⇧⌘F** opens the filters, for example saved passages, unresolved links or notes without backlinks.
- **⇧⌘P** filters by a property or tag.

PDFs are searchable once they have been indexed in the background. Scanned pages without a text layer are not, because there is no text recognition.

To search inside the open note press **⌥⌘F**. For the open PDF, use the magnifier below the page.

## Read PDFs and save passages

Add a PDF with **⌘I** or drop it on the window. FolioWeft copies it into the folder `Sources`.

1. Select a passage in the PDF.
2. Type a reason if you like.
3. Press **⇧⌘S** to save it.

The passage becomes a note in `Inbox` with the quote and a link to the page. Without a selection, the button saves the whole page.

A line above the PDF tells you whether the quote still matches. If the PDF changed since you saved the passage, it says so.

**Uses** in the PDF reader lists every note that cites this PDF, page by page. Choose **Judge** beside a passage to record that it supports or contradicts a claim. Only you can set this. No model does.

## Connect notes

Open **Connections** at the top of a note. It lists the links to and from the note, and any links that lead nowhere.

- **Find related notes** looks for notes with the same words or the same web address and shows the match. **Add Link** adds an ordinary Markdown link to your draft.
- **Follow links** explores the neighbors of a match.
- **Compare meaning** finds similar passages in different words. It uses a language model built into macOS and stays on your Mac. The closest passage can still be unrelated.

**Explain Connection** asks a [model](#models) to compare two notes. With LM Studio, **Run Comparison** sends the request at once and **Inspect Submitted Request** shows it afterwards. With any other provider you see the exact request first.

**History** (off by default) records what searches showed you, so you can check later why a note was missed. It stays on this Mac and doesn't contain note text. Entries expire after 90 days.

### Compare searches

**Connections → Compare searches…** puts two searches side by side: your original and one with other wording. **Combine both** merges the two lists. Your notes don't change. To try it, open the `--concepts` example, go to the note **Idea** and choose **connector** as the other wording.

## File notes in folders

New captures wait in `Inbox`. Open **Connections** on a capture and choose a folder, or **Leave in Inbox**.

If a local model is running, FolioWeft can suggest a folder. It never files anything by itself. When there is no suggestion, the panel says why. Turn suggestions off in **Settings → Models**.

**Settings → Experiments** has an optional check that hides the suggestion for about one in five new passages until you have decided. It is off by default.

## Graph

**Vault Graph** (⇧⌘G) shows notes, PDFs and links. **3D Graph** (⌥⌘G) shows the same data in space. Switch between **Global** (the whole vault) and **Local** (around the current note), and between **2D** and **3D**.

### 2D

- Drag the background to pan. Pinch or scroll to zoom.
- Rest the pointer on a file to see its links and details. Click to open it.
- Drag a file to move it with its neighbors. Hold **⌥** while you start dragging to move only that file.
- **⌥⌘F** finds a file on the map.
- **Scan** lists the most connected files, loose ends, and files two hubs share.
- **Trace** lets you walk from file to file along real links. **Delete** goes back a step, **Esc** ends the walk.
- The settings button has filters, color groups, labels, forces and **Undo last drag**.

### 3D

- **Cloud** suits large vaults. Click a dot or a row in **Hubs** to fly to it. Double-click a file to open it.
- **Tree depth** shows folders level by level. Double-click a folder to enter it.
- **Link steps** shows how many links away each file is from a starting file.
- **Compare both paths** shows the way through folders beside the way through links.
- With the graph focused, `[` and `]` go back and forward, and `0` resets the camera.

In **Cloud**, click the canvas to give it keyboard focus. You can move and look around at the same time.

| Action | Control |
| --- | --- |
| Orbit, pan, zoom | Drag, Shift-drag, scroll or pinch |
| Look around from here | Right-drag or Control-drag |
| Go forward or back, move sideways | W / S, A / D |
| Go down or up | Q / E |
| Move three times faster | Hold Shift while moving |
| Return to where you started exploring | Esc |

Highlighted links stay lit while you move. Titles fade back in after you stop. If you turn away from the files, **Face selection** or **Face graph** turns you back without moving your position.

To see fewer files, select a note. Under **Show only**, choose **Cluster** for its group or **Direct links** for the note and its immediate neighbors. **Show all** brings back the surrounding graph from the same viewpoint.

In **Graph settings → Cloud controls** or **FolioWeft → Settings → Workspace**, set orbit sensitivity, look sensitivity and WASD speed independently. Each starts at 100% and ranges from 25% to 200%. Speed also applies to Q and E. You can invert either vertical gesture or turn on **Fade nearby nodes** to see past files as you approach them. These choices apply to all vaults on this Mac.

If camera movement bothers you, turn off **Animate camera** in the graph settings. The app also follows the macOS setting Reduce Motion.

## Models

Models are optional. Open **Settings → Models** to choose one for **Folder suggestions** and one for **Note comparisons**, or set either to **Off**.

**LM Studio** is preselected for both. Start its local server on port 1234 and load a model that answers directly. A model that "thinks" first can use up the answer length, and FolioWeft will say that it ran out of room. FolioWeft asks for the model name `folioweft-local`. With the LM Studio command line tool:

```sh
lms server start --bind 127.0.0.1 --port 1234
lms load gemma-4-e4b-it-mlx --identifier folioweft-local --context-length 4096
```

The model name in the second line is one that has worked. You can use another one you have installed, or enter its name in the settings.

**Other providers.** Choose **Add Provider**, enter the model names and, if needed, an API key. Every request then goes through a preview with the exact content. Nothing is sent until you press **Send Once**. The provider may store or charge for it.

## Drafts, Undo and recovery

- **Recent Activity** (the clock at the bottom left) lists moves and renames and can undo them.
- **Recover unsaved drafts** in **Settings → Workspace** keeps a local copy of unsaved text. It is off by default.
- If a file changed on disk while you were editing, you can reload it or save your draft as a copy.
- If a write was interrupted and can't be finished safely, a **recovery** window appears when you open the vault and lists the files involved. Copy the whole folder somewhere safe first, including `.folioweft`. Then choose **Retry Opening**. For a vault that is already open, use **File → Inspect Recovery Files…**.
- After changing files outside the app, press **⌘R** to refresh.

## Keyboard shortcuts

| Anywhere | Keys |
| --- | --- |
| Open vault, new note, Quick Capture | ⌘O, ⌘N, ⌘K |
| Search the vault | ⌘F |
| Save the note, save the passage | ⌘S, ⇧⌘S |
| Add PDF | ⌘I |
| Show or hide Files | ⌃⌘S |
| Back, forward | ⌃⌘←, ⌃⌘→ |
| Graph, 3D graph | ⇧⌘G, ⌥⌘G |
| Refresh after outside changes | ⌘R |
| Settings | ⌘, |

| In a note | Keys |
| --- | --- |
| Find in the note, jump to a heading | ⌥⌘F |
| Paragraph, heading 1–6 | ⌥⌘0, ⌥⌘1–6 |
| Bold, italic, strikethrough, highlight, code | ⌘B, ⇧⌘I, ⇧⌘X, ⇧⌘M, ⇧⌘E |
| Insert or edit a link | ⇧⌘K |
| Numbered list, bullets, tasks, quote | ⇧⌘7, ⇧⌘8, ⇧⌘9, ⇧⌘L |
| Tick or untick a task | ⌘Return |
| Indent, outdent, clear formatting | ⌘], ⌘[, ⌘\ |
| Text size | ⌘+, ⌘−, ⌘0 |
| Quick Edit | ⌥⌘E |
| Show or hide the formatting toolbar | ⇧⌘T |

## Known limits

- One vault is open at a time, on one Mac. There is no sync and no version for iPhone or iPad.
- There is no text recognition for scanned PDFs, and locked PDFs can't be searched.
- PDFs can only be deleted in Finder.
- Renaming a note so that only upper and lower case differ isn't possible yet.
- A PDF passage has to be filed or left in the Inbox before you can rename its note.
- Wikilinks must match exactly one note. Embeds such as `![[image]]` are not supported.
- Very large vaults take several seconds or longer to open.
