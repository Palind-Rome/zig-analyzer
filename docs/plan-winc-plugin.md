# Plan: Winc plugin

Publish the Winc plugin in `editors/winc` so that Winc users can install it from Winc's plugin
marketplace. Winc does not add built-in language servers (DEEIX-AI/Winc#2033), so a plugin is the
only integration.

## Not ready to merge

Do not merge this branch until the plugin can be published. It works when installed from its
folder or a ZIP archive, and Winc 0.3.798 supports everything it uses (the `manifestVersion`,
`type`, and `license` fields, the `plugins/<name>/` layout, the registry index, and
`requires[].install`), but one blocker remains:

- **No published repository.** The marketplace (DEEIX-AI/winc-registry) pins a public GitHub
  repository with `plugins/` at its root to a commit. `editors/winc` needs a mirror repository, as
  `editors/nvim`, `editors/vim`, and `editors/emacs` have, which requires creating the repository
  and its deploy key.

## Steps

- [x] Manifest, READMEs, locales, changelog, and license in `editors/winc/plugins/zig-analyzer`.
      `winc plugin check` (Winc 0.3.798) reports no problems for the plugin and for `editors/winc`.
- [x] Checked against Winc 0.3.798 with the real plugin and server: the server starts, compiler
      diagnostics appear, `lsp.servers.zig-analyzer.settings` reaches `workspace/configuration`,
      `initializationOptions` reaches `initialize`, a missing server is reported as not found, and
      the plugin page links the missing server to the install command.
- [x] `docs/editors.md` and the editor tables in both READMEs.
- [x] `winc` raised to `>=0.3.798`, and a Homebrew install command on macOS and Linux that the
      missing-server requirement offers as Install.
- [ ] Create the mirror repository (for example `jinzhongjia/zig-analyzer.winc`) and its deploy
      key secret, and add `editors/winc` to `.github/workflows/mirror.yml`.
- [ ] Open the registration pull request (`plugins/jinzhongjia.zig-analyzer.toml` in
      DEEIX-AI/winc-registry), pinned to a commit of the mirror.
- [ ] Update the website with the sync-website skill.
- [ ] Delete this plan and keep the lasting conclusions in `docs/editors.md`.

## Known limits

- Plugin language servers have no root markers: Winc uses the opened folder or the repository
  root as the workspace, so a project whose `build.zig` is in a subfolder is not loaded from the
  repository root.
- Plugins cannot send custom requests, so the server's status and debug views are unavailable.
- The plugin page lists the requirements of every command regardless of platform, so the install
  command does not declare `brew` as a requirement: it would show as missing on Windows, where the
  command does not exist. Without Homebrew, Install fails.
