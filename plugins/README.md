# plugins workspace

This repository is a workspace: the zode app lives at the root and each
plugin is its own package under `plugins/<name>/`.

```
plugins/
  README.md               this file
  schema/plugin.schema.json   the manifest contract, for editors
  zig-idioms/             one package per plugin
    plugin.json
    README.md
  review-checklist/
  commit-hygiene/
  test-first/
```

## Adding a plugin

1. Create `plugins/<name>/plugin.json` (the name must be lowercase letters,
   digits or `-`, and must match the folder).
2. Add the same entry to the bundled catalog in `src/lib/plugins.zig`, or the
   test `plugins: the workspace packages match the bundled catalog` fails.
3. Write `tags`: they are the keywords `zode plugin search` and the `/plugin`
   picker filter on, so a plugin is findable by concept and not only by name.
4. `zig build test` validates it: the manifest is parsed by the same code the
   app uses, and the catalog and the workspace must agree on name,
   description, version, instructions, tools and tags.

## Why the app is not under `apps/`

A Zig module cannot import files outside its root directory, and the app is
one root module (`src/`) that tools, tests and the TUI all share. Moving it
into `apps/zode/` would require re-rooting every module and rewriting
`build.zig`, `build.zig.zon`, the tools and CI in one step. The workspace
grows AROUND the app instead: plugins are separate packages because they are
separate data, not separate code.
