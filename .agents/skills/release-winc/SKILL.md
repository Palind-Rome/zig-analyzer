---
name: release-winc
description: Release a new version of the zig-analyzer Winc plugin (editors/winc version bump and changelog, mirrored to jinzhongjia/zig-analyzer.winc, published to Winc's plugin marketplace by a pull request to DEEIX-AI/winc-registry). Use when asked to release, publish, or bump the Winc plugin; for the server use the release skill, for the VS Code extension the release-vscode skill.
---

# Release the Winc plugin

The plugin `jinzhongjia.zig-analyzer` is versioned independently of the server by the `version` in
`editors/winc/plugins/zig-analyzer/plugin.json`. It has no tags. A release has three parts:

1. The version bump is merged to `main` of this repository.
2. `.github/workflows/mirror.yml` pushes `editors/winc` to `jinzhongjia/zig-analyzer.winc`.
   Installing by Git URL uses this repository, so the new version is available there at once.
3. A pull request to [DEEIX-AI/winc-registry](https://github.com/DEEIX-AI/winc-registry) sets
   `version` and `commit` in `plugins/jinzhongjia.zig-analyzer.toml`. After a Winc maintainer merges
   it, the registry's CI updates `index.json`, which Winc reads for the marketplace and for updates.

The registry's update bot handles only official plugins (`winc.*`), so each version of this plugin
needs its own pull request. Do not use the registry's `wp release`: it commits and tags in the
plugin's repository, and the mirror is written only by `mirror.yml`.

Ask the user before each step that is visible to others: pushing, opening or merging the version
pull request, and opening the registry pull request.

## 1. Preconditions

```sh
git switch main && git pull --ff-only
git status --short          # clean, apart from untracked local files
gh auth status
winc --version              # the `winc` command checks the plugin
gh api repos/DEEIX-AI/winc-registry/contents/plugins/jinzhongjia.zig-analyzer.toml \
  -H 'Accept: application/vnd.github.raw'          # the published version and commit
gh pr list -R DEEIX-AI/winc-registry --search 'jinzhongjia.zig-analyzer in:title'
```

If a registry pull request for the plugin is still open, tell the user before going on.

## 2. Choose the version

List the changes since the published version. `<commit>` is the registered mirror commit:

```sh
gh api repos/jinzhongjia/zig-analyzer.winc/compare/<commit>...main \
  --jq '(.commits[] | .sha[:7] + " " + (.commit.message | split("\n")[0])), (.files[]? | .filename)'
```

Only changes in `plugins/zig-analyzer` need a release: the registry publishes that directory alone,
and the server is installed separately. Semantic versioning: while the major version is 0, a minor
bump for changes users must act on (a newer Winc or server required, a command removed) or for
notable new features, a patch bump otherwise. The registry rejects changed files without a higher
version. Propose the version with the reason and let the user decide.

## 3. Bump the version

In `editors/winc/plugins/zig-analyzer`:

- `plugin.json`: set `version`. Raise `winc` only when the manifest uses something an older Winc
  does not support; then also update the minimum version in both plugin READMEs, `docs/editors.md`,
  the editor tables in `README.md` and `README.zh-CN.md`, and the website (the sync-website skill).
- Do not declare `brew` in `requires`: the plugin page lists requirements on every platform, so it
  would show as missing on Windows.
- `CHANGELOG.md`: add a `## X.Y.Z` section at the top with what changed for users.

```sh
winc plugin check editors/winc          # no errors, no warnings
```

Commit both files on a branch as `editors/winc: release vX.Y.Z` and open a pull request with the
`internal` label. Merge it when CI passes, then `git switch main && git pull --ff-only`. CI does not
check the plugin (only Winc can), so the local check is the only one before the registry's.

## 4. Check the mirror

```sh
gh run list --workflow mirror.yml --limit 1
gh run watch <run id> --exit-status
git rev-parse main:editors/winc
gh api repos/jinzhongjia/zig-analyzer.winc/commits/main --jq '.sha, .commit.tree.sha'
```

The mirror's tree (the second line of the last command) must equal the first hash. The first line is
the commit to register.

## 5. Prepare the registration

Work in a fresh clone outside this repository (the checks need Python 3.11.4 or later):

```sh
dir=$(mktemp -d) && git clone https://github.com/DEEIX-AI/winc-registry "$dir/winc-registry"
cd "$dir/winc-registry"
git switch -c zig-analyzer-X.Y.Z
```

Change only `version` and `commit` (the full SHA from step 4) in
`plugins/jinzhongjia.zig-analyzer.toml`. Leave the IDs, the path, and `index.json` as they are. Then
run the checks of the registry's CI:

```sh
python3 -m venv .venv && .venv/bin/python -m pip install -r registry/requirements.txt
.venv/bin/python -m registry check
git worktree add --detach ../base origin/main
(cd ../base && GH_TOKEN="$WINC_REGISTRY_READONLY_TOKEN" \
  "$dir/winc-registry/.venv/bin/python" -m registry review \
  --incremental --candidate "$dir/winc-registry/plugins")
```

Set `WINC_REGISTRY_READONLY_TOKEN` to a fine-grained GitHub token limited to read-only access to
public repositories. Do not use `gh auth token` here: the CLI token commonly has write permissions,
while the registry tooling is freshly cloned third-party code.

`review` downloads the pinned commit, checks its manifest and files, and compares the registration
with the unchanged one in `../base`; its table must list only this plugin, with the old and the new
version. `check --upstream` is not a substitute: it also needs a
cache of the official plugins.

## 6. Open the registry pull request

Commit as `Update jinzhongjia.zig-analyzer to X.Y.Z` and push to the fork:

```sh
git -c credential.helper='!gh auth git-credential' \
  push https://github.com/jinzhongjia/winc-registry.git zig-analyzer-X.Y.Z
gh pr create -R DEEIX-AI/winc-registry --base main --head jinzhongjia:zig-analyzer-X.Y.Z \
  --title 'Update jinzhongjia.zig-analyzer to X.Y.Z' --body-file <file>
```

The body follows the registry's `.github/pull_request_template.md`:

- **Summary:** what changed, and the table with the plugin, the old and new version, and a link to
  the mirror commit.
- **Review:** changes to commands, permissions, and external tools, or that there are none.
- **Checks:** the checks that were run and their results, and what was not tested.

The registry's CI may wait for a maintainer to approve the run, and a maintainer reviews every
community update. Follow it with `gh pr checks <number> -R DEEIX-AI/winc-registry`.

## 7. After the merge

```sh
curl -s https://raw.githubusercontent.com/DEEIX-AI/winc-registry/main/index.json |
  jq '.plugins[] | select(.id == "jinzhongjia.zig-analyzer") | {version, status, commit: .source.commit}'
```

The version and the commit must be the new ones; the registry's **Publish index** job writes them
after the merge. Then delete the branch in the fork (with the user's consent) and the temporary
clone.

## 8. When something fails

- The mirror push is rejected: the mirror was changed by hand. Do not force it; find the extra
  commit and ask the user.
- `Version already used`: the commit changed but `version` in the registration did not.
- `Invalid package manifest`: check that `version` in the registration is the one in `plugin.json`
  at the pinned commit.
- The review asks for a change to the plugin: make it in `editors/winc` through a pull request
  here, wait for the mirror, and update `commit` in the open registry pull request. The version can
  stay the same while the registry has not published it.
- A published version is broken: release a higher version. To stop installed copies of the broken
  one, add its commit to `blocked_commits` in the registration (with the user's consent; see the
  registry's `.github/CONTRIBUTING.md`).
