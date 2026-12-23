# Fields

> 中文: [fields_cn.md](fields_cn.md)

Fields are the `- key :: value` lines right under a heading and its drawers:

```org
* Hire a driver #Task
:PROPERTIES:
:ID:       …
:END:
- when :: <2026-12-17 Thu>
- project :: [[id:…][Replace the ERP]]
- kind :: task

The text starts here.
```

The first line that is neither such an item, nor nested under one, nor blank
ends the fields. A description list further down is ordinary text.

## Fields and the property drawer

Summary panels, Stream agents, queries, automation rules and AI extraction read
fields and drawer properties as one thing: `(property "kind" "task")` finds
either. Names ignore case.

- When both places have the name, the field counts. An empty field does not; the
  drawer's value is read then.
- A field that holds a link is found by the link's text:
  `(property "project" "Replace the ERP")`.
- Keys Org or Supertag reads itself, such as `ID`, `CREATED`, `EFFORT`, `DEADLINE`
  and `…_ALL`, belong to the drawer or the planning line: an item of that name is
  not a field, and a tag cannot declare it.
- A value cannot contain ` :: `; Org would take it for the end of the name.

When a rule, an agent, AI extraction or a creation template writes a value, it
becomes a field if the note has that field or one of its tags declares it, and a
drawer property of the same name is removed. Otherwise it goes to the drawer. A
rule's `today` is written the way the declaration says.

Drawer properties no tag declares are never moved; they read and write as before.

After upgrading, run `M-x supertag-sync-full-rescan` once. Files that have not
changed are not read again, so fields already in them are found only then.

## Declaring the fields of a tag

`M-x supertag-schema-edit` opens the tag's file, `schemas/NAME.eld` in your
notes directory. Saving it tells you whether it can be used.

```elisp
(:format 1
 :tag "Task"
 :fields ((:key "when"     :type date)
          (:key "how-long" :type text)
          (:key "project"  :type node :target-tag "Project")
          (:key "kind"     :type choice :values ("task" "note") :default "task")))
```

| Type | Value |
| --- | --- |
| `text`, `number` | One line of text; a number |
| `date`, `datetime` | An active timestamp, which the agenda shows; `:inactive t` writes `[…]` |
| `choice` | One of `:values` |
| `node` | A link to a note, only those tagged `:target-tag` when given |

`:default` is written without asking. For a date it is what Org's date prompt
understands, such as `"."` or `"+1w"`.

Supertag's Git sync includes these files.

## Filling them in

**After a tag.** Typing a tag on a heading asks for the fields it declares.
Empty input skips one; `C-g` stops and keeps the answers given. After a tag you
ended with a space, the question waits until you pause
(`supertag-fields-ask-delay`). Set `supertag-fields-after-tag` to `insert` to
get empty lines instead of questions, or to nil for neither.

**From a body line or list item.** Typing a tag with declared fields at the end
of a plain line or list item turns it into a subheading (a checkbox becomes
`TODO`/`DONE`) and then asks for its fields. At the end of a section it
promotes in place; when sibling text follows, the new subheading is appended to
the enclosing subtree and an `id:` link stays in place (`C-u C-SPC` returns to
it). Set `supertag-fields-promote-on-tag` to `all` to promote on any registered
tag, or to nil to disable.

**Any time.** `M-x supertag-fields-fill` asks for what the note still lacks.

**By typing.** On a `- ` line in the field block completion offers the declared
fields, then the values: options, the coming days, or notes. A title that does
not exist yet can be created there, already tagged.

**Outside the field block.** If a declared field ends up below a paragraph or
indented under another item, Node View shows a `FIELD WARNING` band with a
`[MOVE TO FIELD BLOCK]` button (or run `M-x supertag-fields-move-stray-to-block`).
Undeclared keys never trigger a warning.

## Migrating from the property drawer

`M-x supertag-fields-migrate-preview` lists every drawer property declared by a
node's tag schemas that can move into its field block, without editing any file.
Undeclared drawer properties and program-owned keys (`ID`, `CREATED`, `EFFORT`,
and the like) are never moved; conflicting values or values containing ` :: `
are reported and left untouched.

`M-x supertag-fields-migrate-apply` shows the preview, asks for confirmation,
moves the declared properties into field blocks, removes duplicate drawer keys,
and saves and re-projects each changed node.
