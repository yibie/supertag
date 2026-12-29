# Supertag

> 中文: [README_CN.md](README_CN.md)

Lightweight knowledge management and tagging for Emacs Org-mode: **capture without friction, organize on demand, search and connect via a local database**.

> **Version line:** Supertag V2 starts at `v0.1.1` (earlier `v5.x` / `v6.x` releases belong to the previous product line). Database format versions evolve independently; existing Org files and properties stay untouched.

---

## Design Trade-offs

- **Write first, organize later**: Keep using native `org-capture`—no upfront forms or forced filing.
- **Plain text first**: `#tag`, links, and Org properties remain ordinary text in your source files—zero lock-in.
- **Database-backed speed**: Search, link discovery, and views read from a local store instead of rescanning files.
- **Less surface area**: V2 drops high-maintenance `fields`, dedicated capture, and `table` view in favor of Stream and native Org properties (see [Migration Guide](doc/migration.md)).

---

## Core Experience

### 1. Capture: Stay in Flow

- **Native workflow**: Keep your existing `org-capture` templates; only headings with an `:ID:` property become nodes, leaving plain prose untouched.
- **Inline completion**: Type `#` to complete or create tags; type `[[` to complete or create note links—everything stays plain Org text.
- **Hierarchical tags**: Type `#emacs/package/elpa` to build `emacs › package › elpa`; only `#elpa` is written to the file, while parent queries automatically include descendants.

### 2. Organize: Structure on Demand

- **Tag anytime**: `M-x supertag-add-tag` appends `#tag` to any heading.
- **Promote text to nodes**: Select text or place point on a heading and run `M-x supertag-promote` to create or reuse a node from a template, replacing the selection with a link.
- **Surface hidden connections**:
  - `M-x supertag-view-node` (Node View): Lists **unlinked mentions** for concept nodes (link once, link all, or ignore) and optional **semantically similar notes**.
  - `M-x supertag-mention-mode`: Highlights known concept titles and aliases inline—hints only, never edits files.
- **Move freely**: `M-x supertag-move-node` relocates a node across files (`-and-link` leaves a link behind).

### 3. Review: Pull When Needed

No forced review schedule—jump in whenever you want:

- **Stream**: `M-x supertag-view-stream` browses all nodes newest-first. Press `f` to drill into a substream (keywords, `tag:prj`, `STATUS:todo`, or S-exp queries), `u` to step back, and `A` to toggle archived nodes. `M-x supertag-view-stream-today` (or `.` in a Stream) is the day's log: what you created today and what you last touched today, with no link to write; `[` and `]` step a day, `,` picks one.
- **Discovery**: `M-x supertag-discovery` surfaces random notes with full bodies; press `s` to search the entire vault and insert quotes back into your starting note.

---

## Installation & Configuration

Requires **Emacs 29.1+**. No API key, no external database server—works directly on your existing Org files.

### 1. Install

`TextUI` is hosted only on GitHub and must be installed before Supertag; `ht` (MELPA) and `corfu` (GNU ELPA) are installed automatically by your package manager.

**Option A: straight.el**

```emacs-lisp
(straight-use-package '(textui :host github :repo "yibie/textui"))
(straight-use-package '(supertag :host github :repo "yibie/supertag"))
```

**Option B: Emacs 29+ built-in `package-vc`**

```emacs-lisp
;; Ensure MELPA is in package-archives, then run:
(package-vc-install "https://github.com/yibie/textui")
(package-vc-install "https://github.com/yibie/supertag")
```

### 2. Basic Configuration (Ready to Use)

Point Supertag to your Org directory and load it. `supertag-sync-directories` **must be set before `(require 'supertag)`**.

```emacs-lisp
(setq supertag-sync-directories '("~/Documents/notes/")) ; directory holding your Org files
(require 'supertag)
(global-corfu-mode 1)                                    ; #tag completion (skip if already enabled)
```

After first launch:

1. Run `M-x supertag-sync-full-rescan` once to build the local index.
2. Run `M-x supertag-menu` anytime for a task-grouped command menu.

### 3. Advanced Configuration (Opt-in Additions)

Layer on `org-capture` auto-ID integration, custom promote templates, and view preferences as needed:

```emacs-lisp
;; --- 1. Pre-load settings (must appear before require) ---
(setq supertag-sync-directories '("~/Documents/notes/" "~/Documents/projects/")
      supertag-org-capture-auto-enable t) ; auto-add :ID: for capture templates with :supertag t

(require 'supertag)
(global-corfu-mode 1)

;; --- 2. org-capture integration template (optional) ---
(with-eval-after-load 'org-capture
  (add-to-list 'org-capture-templates
               '("n" "Note" entry
                 (file+headline "~/Documents/notes/inbox.org" "Inbox")
                 "* %?\n"
                 :supertag t)
               t))

;; --- 3. Custom promote template & command (optional) ---
(setq supertag-creation-templates
      '((:key "concept" :name "Concept"
         :target-file "~/Documents/notes/concepts.org"
         :tags ("concept"))))
;; Macro must be placed after (require 'supertag); enables M-x my/supertag-promote-concept
(supertag-define-promote-command my/supertag-promote-concept "concept")

;; --- 4. View & sync preferences (optional) ---
(setq supertag-file-id-source 'auto       ; supports org-roam / denote / supertag file IDs
      supertag-view-node-side 'right      ; Node View side-window position and width
      supertag-view-node-side-size 0.33)
```

> For Git multi-machine sync, similar notes, query blocks, automation rules, and all customizable variables, see the Documentation Index below.

### Dependencies

**Required** (declared in `Package-Requires`):

| Dependency | Version | Source | Role |
| --- | --- | --- | --- |
| Emacs | 29.1+ | — | Runtime |
| Org | 9.6+ | Built-in | Note format |
| [ht](https://github.com/Wilfred/ht.el) | 2.4+ | MELPA | Database hash tables |
| [TextUI](https://github.com/yibie/textui) | 0.9.0+ | GitHub | Discovery & Summary rendering |
| [Corfu](https://github.com/minad/corfu) | 1.0+ | GNU ELPA | `#` tag completion (shows nested paths) |

> `Company` also completes tags, but does not display `a › b` hierarchy paths.

**Optional** (needed only for the corresponding feature):

| Feature | Requirement |
| --- | --- |
| Git backup & sync | `git` |
| Similar notes | `curl` + Ollama or any OpenAI-compatible embedding server (LM Studio, vLLM, llama.cpp, etc.) |
| Actions at point | [Embark](https://github.com/oantolin/embark) (actions register automatically when loaded) |
| AI commands | `superchat` (1.x or 2) |
| Your vault as tools of a chat agent | `superchat` 2, with `(supertag-superchat-enable)` in your configuration after Supertag loads: the model can query notes, read one, describe a tag and list a day's log. Read-only; what it reads (titles, note text, file paths) goes to your model provider without a question. `?` on a note in a Stream or in Node View (`M-x supertag-superchat-ask` at an Org heading) asks about that note in a new chat; the prompt names the model, and nothing is written to the note |
| Summary panels & Stream agents | `superchat` or [gptel](https://github.com/karthink/gptel) (see `supertag-summary-provider`) |

---

## Documentation

- **Getting Started & Reference**
  - [Initial Setup & org-capture Integration](doc/setup.md)
  - [Command Reference](doc/commands.md)
  - [Full Customization Reference](doc/customization.md)
  - [Migration Guide (Package Rename & V1 → V2)](doc/migration.md)
- **Advanced Features**
  - [Git Backup & Multi-Machine Sync](doc/sync.md)
  - [Similar Notes (Local / Remote Semantic Search)](doc/semantic.md)
  - [S-exp Query Syntax](doc/query.md)
  - [Automation Rules & Templates](doc/automation.md)
  - [Property Hints & Completion](doc/properties.md)
  - [Unlinked Mentions Boundaries](doc/mentions.md)
- **Project & Development**
  - [Development & Testing](test/README.md) · [Changelog](CHANGELOG.org) · [Archived Design Notes](archive/docs/README.md)
