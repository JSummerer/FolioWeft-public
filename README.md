# FolioWeft

**Non-commercial use only.** Read the [license](LICENSE) before downloading or building.

FolioWeft is a native Mac app for taking Markdown notes and connecting them. Save a thought, a link or a passage from a PDF. Find related notes later, see why they match, and add a link that leads back to the exact page.

Your notes stay ordinary Markdown files in a normal folder.

![A saved passage beside the PDF page it came from](docs/images/reading.jpg)

| Search notes and PDFs | Walk through 50,000 files in 3D |
| --- | --- |
| ![Search results with the matching paragraph and page](docs/images/search.jpg) | ![The 3D graph centered on one note](docs/images/graph-3d.jpg) |

The screenshots show the fictional example notes that come with this repository.

## Before you start

**This is a prototype.** This snapshot includes the 30 December 2026 Cloud update. It has automated tests, but expect rough edges.

- **Use it on copies of your notes.** The app moves, renames and edits files in the folder you open.
- **It only opens folders you have marked.** You add a small marker file to say "this folder may be changed". See [Use your own notes](#use-your-own-notes).
- **Keep everything outside Documents, Desktop and iCloud.** The app refuses to open vaults there, and the example launcher refuses to run from there.
- **There is no download.** You build the app yourself with the two commands below.

## Install

You need:

- A Mac with [Xcode](https://apps.apple.com/app/xcode/id497799835) installed in `/Applications`. Open Xcode once so it can finish its setup.
- An internet connection for the first build. It downloads one library, [GRDB](https://github.com/groue/GRDB.swift).

Building needs Swift 6.1 or newer, which comes with Xcode 16.3 and later. This version was built and tested on an Apple silicon Mac with macOS 27.2.1 and Xcode 27.3. Older versions have not been tried.

```sh
git clone https://github.com/JSummerer/FolioWeft-public.git ~/Developer/FolioWeft
cd ~/Developer/FolioWeft
./scripts/build-app.sh -c release
./scripts/open-example.sh
```

The first build takes a few minutes. The app is then at `.build/FolioWeft.app`. The last command makes a copy of the example notes in `.build/Reading Demo` and opens it, so you can change anything you like.

If something goes wrong, see [Troubleshooting](docs/maintaining.md#troubleshooting).

## Try it in five minutes

1. Press **⌘F** and type `talk`. Press Return to open the first result with its PDF page beside it.
2. Press **⌘K**, type a thought and choose **Save to Inbox**.
3. Select a sentence in the PDF and press **⇧⌘S** to save it as a passage.
4. Open **Connections** at the top of a note to see what links to it, and to file it in a folder.
5. Press **⇧⌘G** for the graph. Zoom in and click a page badge such as **p. 2** to open that page of the PDF.

For a larger map, run one of these. Each creates its own fictional example.

```sh
./scripts/open-example.sh --graph-3d deep
```

```sh
./scripts/open-example.sh --graph-3d cloud
```

The first is a folder tree with 13 levels. The second has 50,000 files and takes longer to open. In **Cloud**, click a note, hold **W** to fly forward and right-drag to look around. Its links stay highlighted as you move. Press **Esc** to return. See the [3D controls](docs/guide.md#3d) for other ways to explore.

## Use your own notes

Work on a **copy**, and keep a backup of the original. Copy your notes to a folder outside Documents, Desktop and iCloud, then add the marker:

```sh
mkdir -p ~/FolioWeft
cp -R "/path/to/your/notes" ~/FolioWeft/Notes
mkdir -p ~/FolioWeft/Notes/.folioweft
touch ~/FolioWeft/Notes/.folioweft/disposable
```

If `~/FolioWeft/Notes` already exists, use a different folder name, or the copy ends up inside it. To start empty, leave out the `cp` line. In the app choose **File → Open Vault** (⌘O) and pick `~/FolioWeft/Notes`.

The folder `.folioweft` also holds the history that Undo and recovery need. Keep it with your notes when you copy or back them up. [What each file in it does](docs/architecture.md#what-is-in-a-vault)

## Update or remove

To update, quit the app, then:

```sh
cd ~/Developer/FolioWeft
git pull
./scripts/build-app.sh -c release
```

Open the new build with `./scripts/open-example.sh`, or double-click `.build/FolioWeft.app`.

To remove FolioWeft, delete the folder you cloned and `~/Library/Application Support/FolioWeft`. Anything you wrote in the example notes is inside the cloned folder and goes with it. Your own vaults stay where they are. Run `defaults delete local.folioweft.reader` to clear the settings. If you saved API keys, remove the entries starting with "FolioWeft" in Keychain Access.

## AI models are optional

Capture, search, links, filing by hand and the graph all work without a model.

- **LM Studio on your Mac** is the default. When you save or open a PDF passage in the Inbox, FolioWeft automatically sends the text of that note and your folder names to `127.0.0.1:1234`, the address of LM Studio's local server, to get a folder suggestion. The text includes your reason and comments. You decide where the note goes. To stop this, set **Folder suggestions** to **Off** under **Settings → Models**.
- **Other providers**, such as Ollama, OpenAI, Anthropic or Google Gemini, are only used if you add them. FolioWeft shows you each request and sends it when you press **Send Once**. API keys are stored in your Mac's Keychain.

The app has no account, no analytics and no sync.

## Documentation

- [User guide](docs/guide.md): what the app can do and all keyboard shortcuts
- [Architecture](docs/architecture.md): how the code is organized and which rules protect your files
- [Maintaining](docs/maintaining.md): build, test, change, update and troubleshoot
- [File conventions](Examples/CONVENTIONS.md): the exact format of notes and vault files
- [AGENTS.md](AGENTS.md): instructions for AI coding agents such as Claude Code and Codex

**Working with an AI agent?** Open this folder in the agent. It reads `AGENTS.md` (or `CLAUDE.md`) by itself. You can ask, for example, "Build FolioWeft and open the example" or "Explain how search works".

## Questions and problems

Open an [issue](https://github.com/JSummerer/FolioWeft-public/issues). Say what you did, what you expected and what happened, and include your macOS and Xcode versions. Please don't paste private notes. The example vault is a good way to show a problem.

## License

The [FolioWeft Non-Commercial License 1.0](LICENSE) permits private use and modification for non-commercial personal use, education and academic research. Commercial use, including internal business use, paid work and commercially sponsored research, requires prior written permission. Redistribution and hosting also require permission. Your notes remain yours.

[GRDB](https://github.com/groue/GRDB.swift/blob/v7.12.1/LICENSE) has its own MIT license, which applies to GRDB alone.
