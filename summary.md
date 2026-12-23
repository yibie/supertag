# Supertag summary: an information panel you can act on

This file states what a summary is, who decides which part of it, and what
guarantees each rule. Form (font size, fills, label grammar, page skeleton,
cards) is defined in `design.md`; this file refers to it and does not repeat
it.

**Status: stage 1 is in the package.** `supertag-summary.el` and
`supertag-summary-runner.el` implement the fact layer, the reading layer,
the elements, the actions, components, storage and acceptance described
here. Every rule marked **[Enforced]** or
**[Accepted]** has a test in `test/summary-test.el`. The experiments that
led here are recorded in
`.scratch/design/proposals/2026-10-07_Summary探索空间.md` (experiments seven
to nine).

## 1. What it is, and what it is not

A summary is the information panel of one tag. It draws the records under
that tag in a form suited to seeing them as a whole, and lets the user run
actions on entries from the panel. Each kind of information has its own
layout. The user describes the layout in one sentence and a model writes it
as code.

- **Not a workspace.** The place where the user works on information is
  Emacs and the Org files themselves. A summary is for seeing the whole and
  handling an entry or two on the way; it does not replace opening the file.
- **Not an editor.** The panel cannot change body text. Its records carry a
  note's fields and drawer properties together (`:props`,
  `supertag-values-summary-records-show-dates-and-titles`), but it is no
  property sheet; it writes one only through an action, and only a
  field the panel declares (`actions.md` §7, agreed, not built).
- **Not a table view.** There is no "rows × columns × switchable layouts",
  and a panel needs no schema; a tag may declare fields, for filling them in.
- **What "act on" means:** running commands Supertag already has on an
  entry. Supertag supplies the list of actions; see section 6.

## 2. Who decides what

| Who | Decides | Does not decide |
|---|---|---|
| User | One sentence saying what to see; one sentence to revise after looking | Code, field declarations |
| Model | Layout: which elements, how to group and sort, where things go | Data shape, actions, colors, font size |
| Store | Data shape: which fields a record has | — |
| Supertag | Element vocabulary, actions, masthead and colophon, safety checks, acceptance | Layout |

This is where flexible data is absorbed. The model writes the layout while
looking at real data from the user's vault, and the structure is fixed in
the layout code. When the data changes, the user says one sentence and the
layout is rewritten.

## 3. Data: two layers

A panel's data has two layers with different refresh rules.

| | Fact layer | Reading layer |
|---|---|---|
| Content | Records, titles, TODO states, tags, dates, counts | Text a model wrote after reading bodies (what happened, recurring themes) |
| Source | Queried from the Store | One model run, 20 to 100 seconds |
| Refresh | Fetched again on every open and after every action | A snapshot; recomputed only when the user agrees |
| What is sent to the model | When designing a layout: the title, state and tags of the first few records; with declared links, their tags and days but no titles | The title, day and body text of the nodes under this tag |

- The reading layer is optional. A panel has one when it has a reading
  sentence: how a model should read the notes, kept in the panel file as
  `:reading`. A panel without one never sends body text to a model.
- The user does not write the sentence separately. Before each design or
  revise, a small request sends only the user's sentence (or the revise
  feedback and the current reading) and gets back the reading sentence as
  JSON, or null when the panel needs nothing a body would give. An
  unreadable reply keeps the reading as it was. The layout model is then
  told the reading, and its reply stays one expression.
  `M-x supertag-summary-read` still sets or changes the sentence by hand.
- Designing does not read. The layout puts a read button
  (`supertag-summary-read` element) where the feedback goes while
  `:readings` is nil. Its label is chosen by Supertag: `READ N NOTES`,
  `UPDATE READING` after notes changed, `READ AGAIN`, `READING…`. A click is
  the consent to send and starts the reading.
- A panel with a reading is accepted only if its layout draws both ways at
  120 and 80 columns: with the real data, and with `:readings` the other
  way (made-up topics with long three-paragraph feedback, or nil).
  **[Accepted]** When a reading finishes, the layout is checked again on the
  real feedback; if it fails, the model is asked to fix it like a revise.
- A reading runs in two steps, each cached on its own:
  1. Grouping: the records go to the model, which returns topics (name, one
     line on what it is about, members) as JSON. Unknown keys are dropped, a
     record named twice stays in the first topic, and records named nowhere
     are loose. A refused reply goes back once with its reason. **[Accepted]**
  2. Feedback: for each topic, its members' bodies go to the model, which
     writes one plain-text piece the sentence asks for. Requests run one at a
     time.
- Everything is keyed by node ID. A record's hash covers its title, day and
  body; a topic's key covers the sentence and its members' hashes. A topic
  whose key no longer matches is stale. The snapshot is written after each
  step, so a stopped run resumes where it stopped.
- When records change, the snapshot is marked stale, not recomputed. On an
  interactive open of a panel read before with its current sentence, the
  user is asked: update incrementally (regroup only new
  and changed records into the existing topics, rewrite only stale topics),
  rerun everything, or keep the old text. Above
  `supertag-summary-reading-full-ratio` changed records the full rerun is
  offered first, since incremental grouping lets topics drift. A changed
  sentence always reruns everything; the button shows `READ N NOTES` again.
- Drawing never calls a model, and opening sends nothing without a yes.
  **[Enforced]**
- A panel that has both layers and also carries actions has not been run
  against a real model. The diary panel of experiment eight had a reading
  layer and no actions; the `prj` panel of experiment nine had actions and
  no reading layer.
- Layout code sees the snapshot as `:readings` (sentence, time, pending
  changes, topics with refs and a stale flag, loose refs). It is nil until
  the first reading. The manual tells the model that feedback can come only
  from there. **[Prompted]**
- Layout code computes grouping, order and counts from the records on every
  call. It never hard-codes a record or a number. **[Prompted]**
- Any field may be nil. **[Prompted]**

### Links a panel declares

Layout code cannot query the Store; it draws only the data it is handed.
A panel that needs more than a record's own facts declares it, and
Supertag fetches it.

- The declaration is `:with` in the panel file, a list from a closed set:
  `backlinks` (the notes that link to a record) and `references` (the
  notes a record links to), named as Node View names them. Every Org link
  counts, named relation links included. Unknown names are dropped.
  **[Enforced]**
- A linked note follows the panel's rules: one in a skipped file, or
  archived, is left out. A whole file with a file-level ID is a note, so
  an essay kept as one file counts. **[Enforced]**
- A link is counted from the node whose text holds it. A link under a
  heading that has no ID makes no relation in the Store today, so neither
  a panel nor Node View sees it; an essay whose links sit in ID-less
  sections is undercounted.
- Only a declared field is fetched. A record of a panel without `:with`
  has no `:backlinks` or `:references` key, so its data and signature are
  as before. **[Enforced]**
- Each field lists one entry per linked note: `:title`, `:tags`, `:day`
  (by the same rule as a record's), `:file` (the path relative to the
  synced directory holding it, or the bare name outside one), and `:ref`
  only when that note is itself a record of this panel. A note outside the panel never enters
  the index, so it cannot be clicked, cannot be given a state button, and
  does not count for the reading layer. Entries are sorted by day, then
  title.
- The links are part of the data, so the signature covers them: a new
  link elsewhere marks a declared panel changed, and an undeclared one
  not. **[Enforced]**
- The user does not write the declaration. The request that decides the
  reading also returns `"with"`. On a revise a reply without `"with"`
  keeps the links, and an unreadable reply keeps both reading and links.
  **[Enforced]**
- A kind of note, such as "essays", is told apart the way the user's
  sentence says: by tag through `:tags`, or by place through `:file`. When
  the sentence does not say how, all links count together. **[Prompted]**
- What is sent when designing changes for a panel with links: the sample
  gives each record at most three linked notes, with their titles and files
  shown as `…`, and a line counts how many records have links. When a layout
  overflows on the real data, the reason sent back gives widths without
  quoting the line. **[Enforced]**
- A panel with links is drawn once more at 120 and 80 columns with
  made-up links: every other record has twelve linked notes with long
  titles. **[Accepted]**
- Not yet tried: the plan prompt that returns `"with"` has run only
  against stubbed replies, and the cost (each declared field asks the
  relation index once per record) has not been measured on a large vault.

## 4. What a layout is made of

**Elements.** A model may use 12 element types. Any other type or attribute
is refused. **[Enforced]**
- Three layout elements from textui: Flex (row or column), Grid (equal
  columns), and a paragraph that wraps.
- Nine content elements supplied by Supertag: single line, fill label, node
  link, state button, read button, ratio bar, density cells, ornament rule,
  character canvas.
- The attributes and limits of each element are those in the manual sent to
  the model (`supertag-summary--manual`), and `supertag-summary--keys` is
  the list the check uses.

**Components.** A model may save a way of drawing as a named component, and
later panels call it by name.
- A component decides only how something looks. It cannot carry an action.
  **[Enforced]**
- A component returns the same 12 elements and passes the same checks.
  **[Enforced]**
- A component is kept with the Tag and the demo layout it was shown with, so
  it can be drawn again later. Components kept before this have neither.
- `M-x supertag-summary-components` opens the gallery: one card per
  component on its own surface, with its sentence, its docstring, its demo
  drawn on the Tag's notes as they are now, and the panels and components
  that call it. A component without a kept demo shows only its text.
- From a card: CODE shows the component and its demo; DEMO opens the demo as
  a panel; REVISE (`supertag-summary-component-revise`) sends the current
  code and the user's feedback to the model, and the reply passes the same
  checks; DELETE (`supertag-summary-component-delete`) asks first and names
  every panel that calls the component, since those stop drawing.
- Verified: a model wrote a component from one sentence, and a second panel
  called it unprompted.
- Open: components have no versions, so revising one overwrites it; and
  nothing keeps layouts consistent in style as components multiply.

**Page.** The page skeleton is the five bands of `design.md` section 5.
- Supertag draws the masthead, manifesto, action row and colophon. The model
  cannot change them. **[Enforced]**
- The model writes only the field.
- Those four bands have not been checked item by item against `design.md`
  section 8.

## 5. What guarantees each form rule

The rules of `design.md` fall into four levels here. Only the first two are
reliable; everything that drifted in the experiments was at the third.

| Level | Meaning | Rules at this level |
|---|---|---|
| **Enforced** | The model cannot produce a violation | One font size; no colored text; fills are not clickable; a fill pads one space on each side and uppercases English; tones are a closed set and Supertag picks the colors; buttons are traditional `[ ]` text buttons |
| **Accepted** | A violation is refused automatically and sent back to the model | The page lays out at 120 and at 80 columns; no line is wider than the page; the code uses only whitelisted functions |
| **Prompted** | Stated only in the prompt; the model may not comply | Labels read `NOUN / NOUN`; neighboring fills rotate 1, 2, 3; three-part cards; each card or group on a `:surface t` container, no borders; empty groups are not drawn as shells; overview before detail; single-line elements get enough width |
| **Judged** | Only the user can tell by looking | Whether the layout answers the sentence; whether something asked for is missing; how tight the spacing is; which records count as "tasks" |

The drift seen in the experiments was all at the last two levels:
- A fill label cut to `PRJ …` (the model left out the fill's side padding
  when computing width).
- A blank line between every line inside a section, which reads too loose.
- Links the user asked for were computed and then left out of the panel.
- Entries without a TODO state were treated as tasks.

So when adding a rule, first decide its level. A rule that can be an element
constraint or an acceptance check should not live only in the prompt.

## 6. Actions

- Supertag supplies actions; the model can only say which record. What a
  button shows and what it does cannot come from the model. **[Enforced]**
- If an element from the model contains `:action`, the whole panel is
  refused. **[Enforced]**
- After an action, the fact layer is fetched again, the panel is redrawn,
  and point returns to the same record. **(Verified; today the whole panel
  is redrawn, not one line.)**

| Action | Status |
|---|---|
| Open the node | Verified |
| Change TODO state (written to the source file and saved; chosen from that file's own keywords) | Verified |
| Others (new entry, add tag, archive, …) | Not built; which ones depends on what turns out to be missing in use |

The intended direction is that actions on an entry go through context
actions at point (embark style) instead of one kind of button per action.
**(Not built, not verified.)**

## 7. Safety

Code a model wrote never enters the user's Emacs session.
- The code is first checked against a function whitelist, by name.
  **[Enforced]**
- It then runs in a child Emacs process, which hands back only data.
  **[Enforced]**
- The main process rebuilds every element from that data: text is
  regenerated (text properties stripped), tones map to Supertag's own faces,
  and Supertag fills in the action of each link and button. **[Enforced]**

The limits, stated plainly:
- The whitelist is the real defense. The child process still has the user's
  file permissions; it only cannot reach the running session.
- The whitelist checks names, so it also refuses a variable that shares a
  name with a function. Today the error text steers the model to rename it.
- The reading layer sends node bodies to the model chosen by
  `supertag-summary-provider` (Superchat, gptel, or a function). Bodies
  are sent only on a click of the read button, which names how many notes
  it reads, or after a yes: `M-x supertag-summary-read` and the stale
  question on open both ask first, naming the tag, the count and the
  provider. Nothing is sent on no. **[Enforced]** Bodies are cut per record
  (`supertag-summary-reading-group-chars`,
  `supertag-summary-reading-topic-chars`).

## 8. Decided, and still open

- Decided and built: a panel is one data file, `NAME.org.summary`, under
  `summaries/` in the vault, bound to its tag by the tag's stable ID, and
  the Git layer syncs that file type. Components are stored the same way in
  `summaries/components/`. A reading snapshot is per machine, beside the
  records file under `supertag-data-directory`; Git does not carry it, so a
  second machine reads again on its own. Still open: whether a panel is
  inherited through `:extends`.
- A panel whose tag is merged into another tag or deleted keeps its file and
  says the tag is gone; nothing re-points it.
- How many panels a tag may have, and whether a panel is bound to a tag or
  to a query.
- Generate the prompt from this file and the element registry instead of
  copying it by hand. The "design rules" in today's prompt are a hand-made
  Chinese copy of `design.md`, which already makes two sources.
- How this relates to Stream: when an existing view is the
  right tool and when a summary is.
- Move every rule that can move from "Prompted" in section 5 down into an
  element constraint or an acceptance check.
