# Supertag fields: structured values in the body of a note

`supertag-meta.el`, `supertag-schema.el` and `supertag-fields.el` implement
this contract, with consumers wired through `supertag-service-org.el` and
Node View warnings in `supertag-view-node.el`. A rule marked **Enforced**
is checked by code and has a test in `test/meta-test.el`,
`test/fields-test.el`, `test/values-test.el` or `test/node-view-test.el`;
keep it that way.

See `decisions.md` for why fields moved out of the property drawer.

## 1. What it is

A note's fields are the `- key :: value` description list that opens its
body, right under the planning line and drawers:

```org
* Create proposal for [[id:…][Rita Norway]] #Task
SCHEDULED: <2026-12-17 Thu>
:PROPERTIES:
:ID:       …
:CREATED:  [2026-12-16 Wed 10:02]
:END:
- when :: <2026-12-17 Thu 14:00>
- how-long :: 30min
- project :: [[id:…][Replace the ERP]]
- kind :: task

Body text starts here.
```

Fields sit in body text so typing and reading them is ordinary editing, and
so Org's element tree sees `id:` links and timestamps inside field values
without scraping raw drawer strings.

## 2. Format and boundaries

- **Enforced.** The field block starts at the first element of a heading's
  own section after planning lines, `:PROPERTIES:`, other drawers (such as
  `:LOGBOOK:`) and clock lines, and runs over consecutive descriptive plain
  lists. Blank lines do not end it, even two blank lines that split one Org
  list into two. (`supertag-meta-block-starts-under-the-drawer`,
  `supertag-meta-skips-planning-and-every-drawer`,
  `supertag-meta-blank-lines-do-not-end-the-block`)
- **Enforced.** The first non-descriptive element (paragraph, ordinary
  list, table, block) ends the field block; any description list after it is
  body text, and text first means no fields.
  (`supertag-meta-first-other-element-ends-the-block`,
  `supertag-meta-text-first-means-no-fields`)
- **Enforced.** Only top-level items in the block are fields. Nested list
  items belong neither to the parent item's value nor to the field list.
  (`supertag-meta-nested-items-are-not-fields`,
  `supertag-meta-set-keeps-a-nested-list`)
- **Enforced.** Keys are case-insensitive; writing a key keeps its
  declared or existing spelling. A key written twice keeps both entries in
  `:meta` in written order, and merged readers take the first.
  (`supertag-meta-a-key-written-twice-gives-two-entries`,
  `supertag-values-the-first-of-a-field-written-twice-counts`)
- **Enforced.** A field value is one line of text with no ` :: `
  separator (`supertag-meta-value-p`). Writers validate the whole batch
  before the first edit, so one bad value leaves the note untouched; link
  helpers turn ` :: ` in a node title into `: `.
  (`supertag-meta-set-refuses-what-is-not-one-line`,
  `supertag-values-a-separator-cannot-enter-a-value`)
- **Enforced.** Creating a field block directly above an ordinary plain
  list inserts two blank lines so Org does not merge the lists.
  (`supertag-meta-new-block-does-not-join-a-list-below`)
- **Enforced.** `:meta` is a Document Fact extracted into the Store and
  included in node hashes; the field block is excluded from `:content` so
  summaries, embeddings, mentions and Stream bodies never duplicate fields
  or bypass property masking, while links inside field values still project
  into `:ref-to`.
  (`supertag-meta-extractor-projects-fields-and-keeps-them-out-of-content`,
  `supertag-meta-is-a-document-fact`,
  `supertag-values-ai-context-tells-fields-from-the-body`)
- **Enforced.** File nodes (level 0) have no field block; field writers
  refuse them and migration skips them explicitly.
  (`supertag-fields-migrate-skips-file-nodes-and-missing-files`)

## 3. Two channels: fields and the property drawer

The Store keeps both channels separately: `:properties` holds the Org
property drawer and `:meta` holds the field block. Reading merges them on
demand; neither channel is copied into the other on read.

| Place | Holds |
|---|---|
| Property drawer | `ID`, `CREATED`, `EFFORT`, `STYLE`, `…_ALL`, `ARCHIVE_*`, `SUPERTAG_*`, and other program-owned or undeclared keys |
| Planning line | `SCHEDULED`, `DEADLINE`, `CLOSED` |
| Field block | User fields declared by tag schemas or written at the top of the body |

- **Enforced.** `supertag-meta-node-values` is the single merged reader for
  all consumers (queries, formulas, word index, summaries, Stream agents,
  automation, AI). Every merged name is upper-case in any script. A field
  wins over a drawer property of the same name, except that an empty field
  hides nothing. (`supertag-values-a-field-wins-over-the-drawer`,
  `supertag-values-an-empty-field-hides-nothing`,
  `supertag-values-names-are-upper-case-in-any-script`,
  `supertag-values-reading-changes-neither-place`,
  `supertag-values-no-other-code-reads-the-drawer-alone`)
- **Enforced.** Keys Org or Supertag reads itself
  (`supertag-meta-drawer-key-p`: `ID`, `CREATED`, `EFFORT`, `DEADLINE`,
  `STYLE`, `…_ALL`, `ARCHIVE_*`, `SUPERTAG_*`, `org-special-properties`,
  etc.) belong to the drawer or planning line only: a body item of that
  name is ignored as a field, a tag schema cannot declare it, and writers
  never move it to the field block.
  (`supertag-values-the-drawer-keeps-what-programs-read`,
  `supertag-values-a-program-s-key-is-never-a-field`)
- **Enforced.** `supertag-service-org-set-property` is the single write
  entry for rules, Stream agents, AI and templates. A write goes to the
  field block (and deletes any drawer duplicate) when the note already has
  that field or one of its tags declares it, and otherwise stays in the
  drawer. Deleting removes both copies; an unchanged value neither saves
  nor projects. (`supertag-values-a-write-follows-the-field`,
  `supertag-values-a-declared-value-becomes-a-field`,
  `supertag-values-anything-else-stays-in-the-drawer`,
  `supertag-values-deleting-removes-both-copies`,
  `supertag-values-an-unchanged-value-is-not-written`,
  `supertag-meta-service-unchanged-value-neither-saves-nor-projects`)
- **Enforced.** Queries (`property`, `field`, bare key), formulas,
  summaries, Stream agents, automation triggers (`:on-property-change`) and
  templates all operate across fields and drawer properties seamlessly,
  including hand-typed edits arriving through the subprocess parser.
  (`supertag-values-queries-find-fields`,
  `supertag-values-summary-records-show-dates-and-titles`,
  `supertag-values-a-field-edit-runs-a-rule`,
  `supertag-values-a-field-typed-by-hand-reaches-readers-and-rules`,
  `supertag-values-today-is-written-as-the-field-is`,
  `supertag-values-a-template-fills-declared-fields`,
  `supertag-values-an-agent-writes-fields`)

## 4. Tag schemas

- **Enforced.** Each tag's declaration is pure data in
  `schemas/TAG.eld` beside the notes (`:format 1`, `:tag`, `:fields`) and
  is included in Git sync. A schema is found by tag ID or name and follows
  tag renames. (`supertag-fields-schema-is-found-by-id-or-name`,
  `supertag-fields-schema-follows-a-new-tag-id`,
  `supertag-fields-schemas-sync-with-git`)
- **Enforced.** Supported field types are `text`, `number`, `date`,
  `datetime`, `choice` (with `:values`) and `node` (with optional
  `:target-tag`). `:default` writes without asking; `:inactive t` writes
  inactive timestamps `[…]`. Invalid schemas are named clearly, reported
  once and ignored. Merging schemas across multiple tags on one note
  refuses conflicting types for the same key.
  (`supertag-fields-schema-mistakes-are-named`,
  `supertag-fields-broken-schema-is-reported-once-and-ignored`,
  `supertag-fields-tags-are-merged-and-conflicts-refused`)

## 5. Filling in and line promotion

- **Enforced.** Putting a declared tag on a heading schedules field
  filling after the command ends (immediately on completion; after
  `supertag-fields-ask-delay` when ended by a space), defers while a
  completion popup or minibuffer is open, drops if point moves to another
  heading, respects `supertag-fields-after-tag` (`ask`, `insert`, `nil`),
  and writes answers in one edit while keeping earlier answers on `C-g`.
  (`supertag-fields-typed-tag-asks-when-idle`,
  `supertag-fields-chosen-tag-asks-after-the-command`,
  `supertag-fields-moving-on-drops-the-question`,
  `supertag-fields-an-open-popup-only-delays-the-question`,
  `supertag-fields-insert-writes-empty-fields`,
  `supertag-fields-quit-keeps-earlier-answers`)
- **Enforced.** Inside the field block, `supertag-fields-completion-at-point`
  completes missing declared keys on `- ` lines and typed values (`choice`,
  `date`/`datetime`, `node` with optional creation) after `:: `, while
  leaving lines outside the block and `#tag` / `[[` shorthands to their
  own completions. (`supertag-fields-key-completion-offers-what-is-left`,
  `supertag-fields-nothing-is-offered-outside-the-block`,
  `supertag-fields-values-leave-tags-and-references-alone`,
  `supertag-fields-date-completion-writes-a-timestamp`,
  `supertag-fields-node-completion-links-or-creates`)
- **Enforced.** Typing a qualifying `#tag` at the end of a plain body line
  or ordinary list item promotes it to a subheading (level 1 before the
  first heading; checkboxes `[ ]`/`[-]` → `TODO`, `[X]` → `DONE`) before
  recording the tag and filling fields. At the end of a section it promotes
  in place (dedenting child list items); when sibling text follows before
  the next heading, the new subheading is appended to the enclosing subtree
  in chronological order and an `id:` link (with nested links flattened and
  inline tags stripped without eating preceding CJK characters) stays in
  place, refreshing the parent's `:ref-to`. Controlled by
  `supertag-fields-promote-on-tag` (`schema`, `all`, `nil`). Headings,
  bare-tag lines, mid-line tags, field blocks, drawers, blocks and tables
  are never promoted.
  (`supertag-fields-promote-body-line-at-end-in-place`,
  `supertag-fields-promote-list-and-checkbox-at-end`,
  `supertag-fields-promote-middle-moves-and-leaves-link`,
  `supertag-fields-promote-cleans-nested-links-in-link-title`,
  `supertag-fields-promote-before-first-heading-makes-level-one`,
  `supertag-fields-promote-respects-guards-and-custom-option`)

## 6. Migration and stray-field recovery

- **Enforced.** `supertag-fields-migrate-preview` inspects live Org without
  modifying any file or the Store, classifying schema-declared drawer keys
  into moves, duplicate cleanups, conflicts (differing values or values
  containing ` :: `) and skipped nodes. `supertag-fields-migrate-apply`
  confirms first, moves only non-conflicting declared keys, removes
  duplicates, saves and re-projects each touched node, and never moves
  undeclared or program-owned keys.
  (`supertag-fields-migrate-preview-and-apply`,
  `supertag-fields-migrate-skips-file-nodes-and-missing-files`)
- **Enforced.** Declared fields accidentally written outside a heading's
  field block (after a paragraph, after an interrupting paragraph, or
  nested under another item — never inside quote/src blocks or child
  headings) are detected read-only without opening background buffers.
  Node View displays a `FIELD WARNING / N` band conforming to `design.md`
  with a `[MOVE TO FIELD BLOCK]` action (`supertag-fields-move-stray-to-block`),
  which moves non-conflicting stray items atomically, preserves nested body
  lines beneath them, leaves differing conflicts untouched and clears the
  warning. Undeclared keys never warn.
  (`supertag-fields-stray-detects-and-moves-safely`,
  `supertag-node-view-field-warning-moves-stray-and-respects-widths`)
