# Decided against

Proposals considered and rejected. Do not raise them again without a new
reason.

- **Recording who wrote a property** (a rule, a model, a Stream agent key)
  in the Store. Nothing would read it, it would stay on one machine, and it
  adds a collection to keep clean. Org text is the only record of a value.
- **Per-tag Stream display settings.** Stream agents already cover it.
- **Query results as first-class collections.** Tags are the collections.
- **Anything RDF-shaped.**
- **Links in property values.** A property value is raw text, so Org's element tree never holds a link there: `org-element-map 'link` does not see it, a property drawer is not exported at all, and every AST consumer — org-ql, org-roam, `org-offer-links-in-entry`, Supertag's own extractor — has to scrape the string instead. Org does follow such a link interactively, because `org-open-at-point` falls back to `org-open-at-point-global` for `node-property` and the value carries the link keymap; that is what makes it a trap rather than an obvious mistake, since it works where you try it and nowhere else. A link in Supertag text belongs in the body, as an ordinary `id:` link or a named relation link. `:property-links`, `supertag-property-link-types` and the `links-to` query condition exist only to serve the pattern and go with it.

# Reversed

- **A vulpea-style metadata channel** (description lists in the body of a
  node; issue #193). Rejected at first, adopted on 2026-12-16. What changed:
  filling in fields had to become easy, as easy as typing a line, which a
  folded drawer is not; and fields taking up room in the text, the main worry
  then, no longer is one. The costs named then are answered or accepted:
  `ID` and what Org or a program reads stay in the drawer and the user's own
  fields go to the body; the block has a fixed place, the first lines under
  the drawer (`supertag-meta.el`); and losing `C-c C-x p`, column view,
  capture's property prompts and third-party readers is accepted.
