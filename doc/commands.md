# Command Reference

> 中文: [commands_cn.md](commands_cn.md)

Every entry below can be invoked directly via `M-x` (`org-capture` is built into Org).

> View-local commands (refresh, navigation, marking, editing, quit) only apply inside an active view buffer. With standard Emacs command completion filtering enabled, they appear only in valid contexts.

| Group | Command | Effect |
| --- | --- | --- |
| Capture & Organize | `org-capture` | Native Org capture; auto-adds `:ID:` when `:supertag t` is enabled ([Setup](setup.md)) |
| Capture & Organize | `supertag-menu` | Task-grouped menu for discovering commands |
| Capture & Organize | `supertag-add-tag` / `supertag-remove-tag-from-node` | Add or remove `#tag` on a heading |
| Capture & Organize | `supertag-schema-edit` / `supertag-fields-fill` | Declare the fields of a tag / fill in the ones this note lacks ([Fields](fields.md)) |
| Maintenance & Repair | `supertag-fields-migrate-preview` / `supertag-fields-migrate-apply` | Preview and move schema-declared drawer properties into field blocks ([Fields](fields.md)) |
| Capture & Organize | `supertag-promote` | Promote selection or heading into a node via template and leave a link |
| Capture & Organize | `supertag-move-node` / `supertag-move-node-and-link` | Move a node to another file (`-and-link` leaves a link in place) |
| Capture & Organize | `supertag-add-link` / `supertag-find-node` | Insert a node link / jump to a node by title |
| Capture & Organize | `supertag-tag-rename` / `supertag-delete-tag-everywhere` | Rename or delete a tag across the vault |
| View & Review | `supertag-view-node` | Open Node View (unlinked mentions, similar notes, etc.) |
| View & Review | `supertag-view-stream` / `supertag-view-stream-find` | Open full stream / query stream (`f` to narrow, `u` to go back) |
| View & Review | `supertag-view-stream-today` / `supertag-view-stream-day` | Open the stream of today / of one day: the nodes created that day, then older nodes last touched that day (in a Stream, `.` today, `,` pick a day, `[` `]` step a day) |
| View & Review | `supertag-stream-agent-open` | Open a Stream agent view from any Org file |
| View & Review | `supertag-discovery` | Browse random full-body notes; `s` searches vault and inserts quotes back |
| View & Review | `supertag-mention-mode` | Highlight known concept titles and aliases inline (read-only hints) |
| Query & Automation | `supertag-add-query-block` / `supertag-view-query` / `supertag-query-describe-syntax` | Insert query block / build query interactively / view syntax reference ([Query](query.md)) |
| Query & Automation | `supertag-automation-insert-template` / `supertag-automation-list-templates` | Create rule from template / list built-in templates ([Automation](automation.md)) |
| Maintenance | `supertag-sync-full-rescan` | Full rescan to build or rebuild the local index |
| Maintenance | `supertag-semantic-rebuild` / `status` / `stop` / `resume` | Rebuild, inspect, pause, or resume similar-notes indexing ([Similar Notes](semantic.md)) |
| Maintenance | `supertag-migrate-status` / `supertag-migrate-preview` | Check migration status / preview legacy fields write-back ([Migration](migration.md)) |
| Maintenance | `supertag-git-setup` / `clone` / `sync-mode` / `sync-now` | Initialize, clone, toggle auto-sync, or run Git sync now ([Sync](sync.md)) |
