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
- **A vulpea-style metadata channel** (description lists in the body of a node, read the way vulpea reads them; issue #193). Its one gain is real: a property value is raw text, so a link written there never becomes an element of Org's tree, while a list item holds one. Everything else is a loss. `ID` cannot leave the drawer, so the drawer never goes away and the vault keeps two field channels forever, each future feature having to answer whether it reads both. A second list, a two-space indent or a paragraph between items silently drops the fields below it. And metadata gives up what the drawer already has: `C-c C-x p`, property hints and completion, `org-columns` and agenda column view, `org-capture` property prompts, and every third-party reader. Data kept in prose is also a rank below data Org lifts onto the heading. A relation that needs a real link is a named Org link (`[[rel:id][desc]]`), which the query language and the backlinks already read.
