# Plan: Winc plugin

Publish the Winc plugin in `editors/winc` so that Winc users can install it from Winc's plugin
marketplace. Winc does not add built-in language servers (DEEIX-AI/Winc#2033), so a plugin is the
only integration.

## Not ready to merge

Do not merge this branch until the blockers below are resolved. The plugin works when installed
from its folder or a ZIP archive, but it cannot be published yet.

- **No Winc release supports the marketplace layout.** The marketplace (DEEIX-AI/winc-registry)
  requires the plugin in `plugins/<name>/` of a public repository, pinned to a commit. Winc 0.3.601,
  the latest release, finds a plugin only at the root of a source or one directory below it, so it
  cannot install `plugins/zig-analyzer` from a Git URL. Its manifest parser also reports
  `manifestVersion`, `type`, and `license`, which the marketplace requires, as unknown keys
  (warnings, not errors).
- **No published repository.** The registry pins a GitHub repository with `plugins/` at its root.
  `editors/winc` needs a mirror repository, as `editors/nvim`, `editors/vim`, and `editors/emacs`
  have, which requires creating the repository and its deploy key.

## Steps

- [x] Manifest, READMEs, locales, changelog, and license in `editors/winc/plugins/zig-analyzer`.
      `winc plugin check` (Winc's development branch) reports no problems.
- [x] Checked against Winc's development branch with the real plugin and server: the server
      starts, compiler diagnostics appear, `lsp.servers.zig-analyzer.settings` reaches
      `workspace/configuration`, `initializationOptions` reaches `initialize`, and a missing
      server is reported as not found.
- [x] `docs/editors.md` and the editor tables in both READMEs.
- [ ] Create the mirror repository (for example `jinzhongjia/zig-analyzer.winc`) and its deploy
      key secret, and add `editors/winc` to `.github/workflows/mirror.yml`.
- [ ] After a Winc release with the marketplace layout: raise `winc` in `plugin.json` to that
      version, check the plugin with it, and open the registration pull request
      (`plugins/jinzhongjia.zig-analyzer.toml` in DEEIX-AI/winc-registry).
- [ ] Once the release also has `requires[].install`, add install commands (Homebrew on macOS and
      Linux) so that the missing-server notice offers Install.
- [ ] Update the website with the sync-website skill.
- [ ] Delete this plan and keep the lasting conclusions in `docs/editors.md`.

## Known limits

- Plugin language servers have no root markers: Winc uses the opened folder or the repository
  root as the workspace, so a project whose `build.zig` is in a subfolder is not loaded from the
  repository root.
- Plugins cannot send custom requests, so the server's status and debug views are unavailable.
