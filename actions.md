# Supertag actions: what panels and Streams may offer

This file states how a summary panel (`summary.md`) and a Stream agent
(`stream-agent.md`) get actions: who supplies them, what a model may say
about them, how the user adds their own, and what each kind of effect must
ask before it runs. Form follows `design.md`; this file does not repeat it.

**Status: agreed on 2026-12-03, nothing built.** Rules below say "to enforce" where code
will check them and "to prompt" where only the model is told. When a rule is
built, it gets a test and its siblings' tag, **[Enforced]**.

## 1. Why

A panel or an agent is code a model writes once and runs without a model.
That code runs in a sandboxed child Emacs and returns data only. It may draw
anything it can compute, and it may do nothing. This is deliberate and
stays.

So there are two kinds of gap, and only one is about richer drawing:

- **Expressiveness.** Kanban columns, a timeline across tags, a field's
  history. These are data and drawing: richer elements and richer data
  close them, and the sandbox is untouched.
- **Effects.** Writing a field, asking a model to draft, importing, sending.
  Model code must never do these. Supertag supplies them as actions; a model
  only places them and names their target.

The read button (`supertag-summary-read`) and the state button
(`supertag-summary-todo`) are the two actions built this way today. This
file generalises them.

## 2. Words

| Word | Means | Written by |
|---|---|---|
| **Element** | Something Supertag draws: line, fill, bar, link, button… | Supertag |
| **Component** | A named way of drawing, built from elements; it cannot carry an action (`summary.md` §4) | The model |
| **Action** | An effect on the notes or the world, run when the user clicks or presses a key | Supertag, or the user |
| **Binding** | Where an action shows up: a button element in a panel, a key in a Stream | The model places it; Supertag draws it |

"Component" keeps its meaning. An action is never a component.

## 3. One registry

Every action lives in one registry, shared by panels and Stream agents.
An entry declares:

- `:name`, a symbol the model refers to.
- `:label`, the button text, `NOUN / NOUN` style per `design.md`; one width
  for all its states, so a layout accepted with one fits the others.
- `:params`, what a binding may pass: a record ref, a field from the
  agent's declared fields, and a value source.
- `:level`, the kind of effect (§4).
- `:confirm`, the text of the question, when its level asks one; it names
  what is sent or changed.
- `:run`, the function. It receives the node, the params and a context.

What the model may pass is data only, from a closed list: a record ref, a
declared field, and a value source reused from Stream agents (`today`,
`created`, `choose`, `ask`, or a fixed value). The label, the question and
the function come from the registry, never from the model. **To enforce.**

The built-in entries reuse what exists rather than adding a third
vocabulary:

- Writes to a node run through the automation executor
  (`supertag-automation-execute-action`: `:update-property`,
  `:update-todo-state`, `:add-tag`, …), so a button, a key and a rule write
  the same way.
- Commands on a node at point are the ones in `supertag-embark-node-map`
  (view, add tag, move, enrich, extract properties). `summary.md` §6 names
  embark-style context actions as the intended direction; the registry is
  how a panel reaches them without one button per command.

Existing data keeps working: a Stream agent's `:actions` and a panel file of
format 1 are read as bindings to the matching built-in entries. **To
enforce.**

## 4. Levels of effect

The level decides what happens on a click. The model cannot change it.

| Level | Examples | On a click or key |
|---|---|---|
| `local` | Change state, write a field, put a note on a day | Runs at once |
| `model` | Read note bodies, draft a text | The click is the consent; the label names what is sent and to whom |
| `external` | Import, fetch mail, send mail | Asks every time, with the registry's question; the run is logged |

**To enforce.** A level is a declaration. Supertag enforces only the
question that level requires; it cannot check what a function really does.

Every effect lands as Org data or as a side-car Supertag keeps, so its result
can be queried, edited and read by the next run. Nothing lives only in a
buffer.

## 5. Actions the user registers

A user who wants an action Supertag does not have registers it:

```elisp
(supertag-action-register 'log-call
  :label "LOG / CALL"
  :level 'local
  :params '(:node)
  :run (lambda (node _params _context)
         (my-crm-log-call (plist-get node :id))))
```

- **Trust.** It is the user's own Elisp, running in the user's session.
  Supertag cannot check it, and does not try beyond the shape of the
  declaration.
- **Where.** Registration lives in the user's configuration, never in the
  vault. Panels and agents are data files that Git carries and nothing
  evaluates; a pull must never bring code. **To enforce.**
- **Telling the model.** Registered actions join the manual a model reads,
  with their label, level and params, so a sentence such as "a button to
  log a call" finds them. **To prompt.**
- **Missing on this machine.** A panel or agent naming an action not
  registered here is refused at design and revise. At open, it draws a
  disabled stand-in with the same width, and says which action is missing.
  **To enforce.**

## 6. Elements Supertag adds

A model can already write any drawing it can compute, and keep it as a
component. Supertag adds an element only when model code cannot do it:

- **Interaction**: folding, sorting, dragging.
- **Live state**: a button that shows progress, as the read button does.
- **Exact rendering**: images, SVG.
- **Data the record list does not carry**: links across tags, a field's
  history.

Each element costs manual length, which every request pays and which makes
wrong use likelier. So elements and actions are added when a real panel
needs one, not as a catalog in advance. When the registry grows, the manual
sent with a request carries the entries that request can use, not all of
them.

## 7. Decided: where this changes earlier rules

Agreed by the user on 2026-12-03. `summary.md` §1 and `stream-agent.md` §6
and §9 point here.

1. **A panel may write fields it declares.** `summary.md` §1 said a panel
   neither shows nor edits Org properties. A panel may now write a field
   through an action, but only a field the panel declares, as a Stream agent
   does. A panel still never changes body text.
2. **The one-field rule binds actions a model defines.** `stream-agent.md`
   §6 and §9 say an action writes one field, creates no note and runs on no
   timer. That stays for actions a model defines as data. Built-in and
   registered actions may do more, because their code is Supertag's or the
   user's, not the model's. Running on a timer stays automation's job.
3. **Model output stays a proposal.** A draft a model writes lands in a
   side-car beside the node, never in Org by itself. An accept action, which
   the user clicks, writes it into Org.

## 8. First candidates

Taken from the gap between Supertag and a one-person CRM, built only when a
panel needs them:

- **Write a field** (`local`): the state button generalised to any declared
  field and value source.
- **Draft** (`model`): a model drafts from the node's body into the
  side-car; **accept** (`local`) writes it.
- **Kanban columns** (element): groups side by side, cards movable between
  them by writing the field.
- **Timeline across tags** (element): a node's linked notes by date.

## 9. Still open

- Undo for `local` actions. Not verified that a write can be undone from
  the panel or the Stream.
- Whether the data a Stream view or a panel sees carries link targets, which
  the timeline element needs. Not verified.
- How a binding names an action that takes a choice of target (one node, a
  selection, the whole tag).
