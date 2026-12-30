# FolioWeft vault conventions

[Reading Vault](<Reading Vault>) is a read-only example with a two-page synthetic PDF, two captures, and three existing notes. Use a disposable copy for a write check. From the repository root, copy the example to a fresh temporary directory and mark that copy.

```sh
vault="$(mktemp -d /tmp/folioweft-vault.XXXXXX)"
cp -R 'Examples/Reading Vault/.' "$vault/"
touch "$vault/.folioweft/disposable"
printf '%s\n' "$vault"
```

**Notes and links.** Use UTF-8 Markdown and readable filenames. A capture has a UUID in `id`, a UTC ISO 8601 timestamp in `captured_at`, and the optional vault-relative path `captured_with`. The latter records which note was open at capture, as historical provenance. If that note had an ID, `captured_with_id` holds it and tells which note was meant after a rename. A capture also has an original Markdown receipt in the private activity log.

**Identity and protected copies.** A note ID can help trace a file's history while it stays unique. It says nothing about the identity or meaning of a paragraph. A move may use `folioweft_id` when `id` already has another use. FolioWeft checks edits against recorded identities, including in Source mode. An ordinary draft copy can remain plain Markdown. A copy that needs a separate record to preserve a blind check or an unresolved origin receives a fresh UUID and `capture_kind: draft_copy`. Its activity record holds the origin evidence separately. If the record is lost, the marker keeps the copy out of suggestions and model evidence. The marker contains no answer. An external program can remove this evidence. An old unmarked copy that has lost its identifying record and path may be impossible to recognize.

**Text captures.** Quick Capture adds `capture_kind: text` to the generated header. After the closing delimiter and its newline, the body holds the submitted Markdown byte for byte. A pasted YAML block remains body text. URLs are stored without fetching them. A relative path is interpreted from the saved note in `Inbox/`, just as if typed there. Search lists these alongside recent passages. PDF filing suggestions, the reason field and quote interpretation exclude text captures. Older builds do not know this distinction.

**Web addresses.** A bare address on its own line, an address on its own line inside angle brackets and the destination of a supported inline Markdown link can all match. Exact matches require the same UTF-8 bytes from the HTTP or HTTPS scheme through any query and fragment. Addresses with a username or password are excluded from exact matching. The app does not fetch a page, canonicalize an address or convert a match into a graph edge. Put secret links only in material you intend to retain. The full text and capture history can contain the address.

**Passages.** An existing capture with `captured_at` and no kind retains the original PDF convention. The body starts with an optional one-line reason, then a blockquote of the selected text or current page, then a citation such as `[Field Reading Notes, p. 1](../Sources/Field%20Reading%20Notes.pdf#page=1)`. A textless page can have a citation alone. Write standard Markdown inline links with relative, percent-encoded paths. Page fragments start at 1. Subtract one at the PDFKit boundary. FolioWeft reads single-line inline links, including angled destinations and titles. It preserves reference definitions without resolving or repairing them.

**Existing wikilinks.** A bare `[[Opening outline]]` must identify exactly one Markdown note in the vault. Match spelling and case. A path with folders starts at the vault root, as in `[[Projects/Talk/Opening outline#Intro|opening]]`. Use `./` or `../` to start at the current note's folder. The Markdown extension is optional. A fragment alone refers to the current note. An explicit `.pdf` suffix selects a PDF, as in `[[Sources/Field Reading Notes.pdf#page=2|Inlet]]`. An unambiguous basename also works. A supported `&selection=` address keeps its coordinates and ordinary edge type while the reader uses its page. A move can be blocked if a reference at risk has no safe rewrite. Embeds, leading-slash paths and escaped examples are outside the supported subset.

**Writing and following links.** The [field journal](<Writing/Field journal.md>) and [log](<Writing/Field log.md>) sit alongside the checklist in the [Writing Demo](../docs/guide.md#capture-and-write). The editor writes relative Markdown by default and offers explicit paths for new wikilinks. On navigation it looks for one matching heading or block ID. Markdown decodes `#%5Efield-1` to `^field-1`. A wikilink uses the literal fragment, as in `[[Field log#Sampling window|sampling window]]`. A PDF address ending in `#page=2&selection=32,0,32,14` opens page 2 and keeps the coordinates in the file. The editor does not reconstruct the selected passage from those numbers.

**Portable formatting.** A highlight writes `==words==`, a note callout starts with `> [!note]`, and the task control changes only standard boxes such as `- [ ]` and `- [x]`. A plugin status such as `- [?]` stays literal. These examples exercise native editing and file preservation. Plugin behavior and a round trip through stock Obsidian remain unverified.

**Reasoning.** In Source mode the owner can add a single top-level list to the note's front matter. Each space-indented item has one key and one exact vault-relative Markdown path. This example means the current note supports the outline and contradicts the checklist.

```yaml
reasoning:
  - supports: "Projects/Talk/Opening outline.md"
  - contradicts: "Reading checklist.md"
```

Use a plain path, single quotes with doubled apostrophes, or a JSON-compatible double-quoted string. Keep each item on one line. Nested mappings, flow lists, duplicates of the top-level key and multiline scalars are unsupported. FolioWeft treats the written field as an assertion. It cannot verify the author of imported Markdown. Neither a shared source, `captured_with`, nor a text match creates an assertion.

**Reviewing a relationship.** An explicit judgment in FolioWeft writes the same list in the evidence note. Each ordered pair can have one current judgment. The target can be a whole note or a passage in a particular saved revision. `.folioweft/judgments.jsonl` records the action, paths, revisions and, for a passage, its UTF-16 range and fingerprint. The claim text stays in the target note. Set, confirm, withdraw, repair and undo are separate events. Confirming imported wording leaves its author unknown. A receipt records what the app did, without authenticating a person. Keep this file when copying the vault. Without a matching receipt, the portable statement still appears and its scope and confirmation cannot be assumed.

**Sources.** `.folioweft/sources.json` holds a `sources` array with UUID `id`, vault-relative `path`, and lowercase hex `sha256` for each PDF. The recorded path takes precedence and an annotation refreshes its hash. If the path disappears, follow a unique hash match that is unclaimed by another registered source or pending rename. Otherwise open one question for the source and record the choice. A declined case stays quiet until its matches change. A PDF needs no companion note. When a registered file changes, the optional `previousSHA256ByID` map preserves earlier digests in observation order. It cannot recover old bytes, date an ordinary link or distinguish an annotation from a new edition. Byte-identical PDF paths keep individual destinations and count once where a count of distinct indexed PDFs is shown.

**File changes and history.** Read and index the current Markdown and attachments. A move resolves relative outbound and inbound link destinations against the old paths and rewrites them for the new paths, keeping anchors, labels, and surrounding text. A PDF rename uses the same repair for citations. Undo verifies that the same note is still at the move destination and that the former path is vacant. Apply the reverse move to the current bytes, keeping edits made since the original move. `.folioweft/activity.jsonl` is append-only UTF-8 JSON Lines. Each record has an event UUID, a time in milliseconds since 1970, and a typed event. A capture event records the original Markdown as text. New PDF captures also retain the catalog record observed at capture in the optional `source` field, including `id`, `path` and `sha256`. The original citation supplies the page. A changed hash alone cannot distinguish an annotation from a replacement. Text captures and earlier receipts have no recorded PDF version. Moves, undo, and owner choices append events, and current files take precedence when rebuilding the index. A blind filing mark records the note ID. The first owner choice on a marked capture also appends a separate snapshot with the note path, Markdown and candidate folders. That snapshot and any later model result refer to the choice event by its UUID (`choiceID`).

**Quote locations.** The optional `quoteLocation` on a PDF capture receipt records the one-based page, a UTF-16 range and at most 36 Unicode scalars on each side in the selectable PDFKit text. These neighboring words are local evidence and stay out of provider requests. If no unique range can be verified, the page link and version still survive. Reopening checks the original quote against the current saved note and cited page. The two example receipts predate source fingerprints and correctly report an unknown original version.

**Filing checks.** Sampling is off when a vault opens. An opt-in sampled receipt carries `blindCheckID`, the ID of the immediately following mark for that capture. A missing or mismatched partner blocks opening for recovery. Older separate marks still apply. The snapshot is frozen at the first choice, before any blind request. Never reconstruct that input from a later PDF, note, folder list or decision.

**Filing decisions.** A `filingChoice` made after the owner saw a suggestion for the same text has an optional `suggestion` with its `destination` and the `modelID` that was asked. Earlier records only have `suggestionWasShown`. A `blindFilingResult` without a suggestion has an optional `issue` with a `kind` and, for `unknownFolder`, the invented name in `folder`, cut to 60 Unicode scalars. The kinds are `noFolders`, `tooManyFolders`, `noText`, `unreadableSource`, `changed`, `modelUnavailable`, `outOfRoom`, `unreadableAnswer` and `unknownFolder`. A reader keeps a kind it doesn't know. Extend this log with optional fields only. An earlier version skips a field it doesn't know, but refuses a log with an event type it doesn't know.

A protected draft saved as a copy gets a separate `protectedDraftCopy` record in the same transaction. The new note has no inherited capture identity. Keep the log with the vault to preserve the hold through copies and moves. A missing log can leave captures ineligible for model requests. Current readable Markdown and PDF files supply ordinary search and graph data.

**Index diagnostics.** A note with invalid UTF-8 is reported and left untouched. Its name still participates in ambiguity checks. References inside it cannot be repaired during moves. Connections lists unresolved references in readable notes. Multiple occurrences of the same directed edge with the same kind, origin and anchor count once. Distinct pages or fragments stay separate. The index also retains each page link's position in the current Markdown, including repetitions and unresolved page addresses. Paragraph offsets are valid only for that revision. PDF page text is shared by file fingerprint in the derived index. A text match becomes an ordinary relative Markdown link only when the owner adds it and saves.

**Write boundary.** Opening a vault and writing through the app require a regular `.folioweft/disposable` file in a real metadata directory under the canonical vault path. The app gate excludes Documents, Desktop and iCloud locations. The checked-in example has no marker. Keep it as a source fixture and put recoverable operation state and the rebuildable SQLite index under `.folioweft/`.

Moving an existing Markdown note with no UUID assigns one so undo can recognize the edited file. An existing non-UUID `id` remains the owner's property. In that case the move adds `folioweft_id` for identification. Undo keeps this identity with the file.

**Custom Markdown templates.** The optional `.folioweft/templates.json` belongs to the vault. Keep it when copying or backing up the vault. Version 1 stores a `templates` array of `id`, `name` and `markdown` fields. The template ID never becomes a note ID. Template definitions stay outside the searchable notes and graph. The [New Note editor](../docs/guide.md#templates) writes ordinary Markdown with inline paths relative to the created file.

## Optional search terms

The [Concept Demo](<Concepts/Fieldwork/Terms.md>) has a single search definition. A temporary phrase works in [Compare searches](../docs/guide.md#compare-searches) without any definition. To reuse a term, place one `folioweft_concept` mapping at the top level of the front matter of an ordinary note. **Source** mode exposes the exact text. An illustrative definition follows.

```yaml
---
folioweft_concept:
  scheme: fieldwork
  id: water
  version: "2"
  language: en
  label: brackish
  scope: Water sampling
  aliases: ["slightly salty", "brackish water"]
  narrower: estuarine
  related: conductivity
  earlier: mesohaline
  through: 1950
---
```

This is synthetic vocabulary for testing the controls. The date and relations are invented. The nested `id` names the concept within its scheme. A separate top-level note ID, if present, still names the file. The search key consists of scheme, ID, version and language. The language is lowercased. Other key parts are case-sensitive. A release denotes an explicit choice. The app does not infer a newest or authoritative version. A move changes the evidence path. A changed declaration requires a fresh selection. Two eligible files with the same key suppress that key, including when their labels differ. Rename a file freely, and use a new version if the old distinction still matters. Removing a definition and refreshing removes its suggestions.

Use the five required fields from `scheme` through `label`, with at least one other term. `scope` is optional. Give each child exactly two leading spaces, a colon and a space. Use plain text, JSON strings or single-quoted strings. `aliases`, `narrower` and `related` each accept a single term or a JSON array of strings on one line. `earlier` requires a four-digit `through` year. Fields are limited to 4,096 UTF-8 bytes per line and 256 per value. Avoid embedded links, brackets and comments on value lines. Unknown or repeated fields, duplicate normalized terms and unsupported forms inside the block can disable it. The reader implements this small convention only. It never rewrites the file to correct a definition.

Only the preferred label and explicitly declared words participate. A match can suggest a direct alternative, or lead back to the preferred label. The historical instruction works only from the preferred label. Its year explains when the author intended the phrase to help. There is no publication-date filter or claim of equivalence across releases. Broader, narrower and related wording is guidance for a search. No hierarchy, file placement or support relation is inferred.

Matching ignores case and repeated whitespace, checks whole phrases and uses at most the first 8,192 characters of the input, backing up to whitespace at a cut. The chooser shows up to 24 suggestions, in source-path and declaration order. The selected wording then uses ordinary focused word retrieval, which may match only part of a phrase. Refresh after an external edit. Ordinary tags, note aliases, the folder name and words in the body do not declare a rule.
