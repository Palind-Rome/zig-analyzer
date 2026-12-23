# Runnables: run, debug, and test lenses

The server finds what can be run in a file (its `pub fn main` and its `test` declarations) and
computes the zig commands that run them. Clients only execute the commands: the server has no
terminal and no debugger, while every editor has one. Because the commands come from the server,
every client offers the same entries with the same commands.

## Request

`zig-analyzer/runnables` takes `{ "textDocument": { "uri": ... } }` and returns the runnables of
the file in the order of their declarations:

```json
{
  "label": "zig build run",
  "kind": "run",
  "range": { "start": ..., "end": ... },
  "command": { "program": "/usr/bin/zig", "args": ["build", "run"], "cwd": "/project" },
  "debug": {
    "build": { "program": "/usr/bin/zig", "args": ["build", "install", "--prefix", "..."], "cwd": "/project" },
    "program": "/project/.zig-cache/zig-analyzer-debug/bin/app"
  }
}
```

- `kind` is `run` or `test`. `range` covers the declaration, without its doc comments.
- `command` runs it. `program` is the zig of the project (`zig.path` or the zig in `PATH`), and
  the arguments include the project's `build.args`.
  `env`, when present, lists `{ "name", "value" }` variables to set on top of the client's own
  environment: `ZIG_LIB_DIR` and `ZIG_GLOBAL_CACHE_DIR` when `zig.lib_path` / `zig.global_cache_path`
  are configured. It applies to `debug.build` too.
- `debug`, when present, builds an executable to start in a debugger: run `build`, then debug
  `program` in `build.cwd`. The client creates the directory of `program` first, since
  `-femit-bin` does not create it. `debug` is absent when no executable can be built for it.

## Which commands

**`pub fn main`** (a public `main` at the top level of the file):

- In a build.zig project, for each executable whose root module has the file as its root, each
  top-level step that runs it (`b.addRunArtifact`, depended on directly or not) gives
  `zig build <step>`. It is debugged through a top-level step that installs the executable
  (`install` when it does): `zig build <step> --prefix <local cache>/zig-analyzer-debug`, and the
  installed binary.
- Otherwise, when the file is self-contained (see below): `zig run <file>` in the project root, or
  in the file's directory outside a project, debugged with
  `zig build-exe <file> -femit-bin=<global cache>/zig-analyzer-debug/<hash of the path>/<name>`.

**Tests:**

- In a build.zig project, each top-level step that runs a test compilation whose root module
  contains the file gives `zig build <step>`, placed at the first test of the file.
- When build.zig declares the option `test-filter` (`b.option([]const u8, "test-filter", ...)`),
  each named test also gets `zig build <step> -Dtest-filter=<filter>`. Passing the option on to
  `addTest(.{ .filters = ... })` is up to build.zig; it is the usual convention.
- Otherwise, when the file is self-contained, each named test gets
  `zig test <file> --test-filter <filter>`, debugged with `--test-no-exec -femit-bin=...`.
- The filter is the test's name in the compiler's fully qualified form: `test.<name>` for
  `test "name"` (the string's value) and `decltest.<name>` for `test name`. An unnamed `test {}`
  only runs with the whole file.

`zig build` has no test filter of its own: filters are compile options of the test compilation,
so a single test runs through the build only when build.zig lets the user pass one.

A file is **self-contained** when it and the files it imports by relative path import nothing but
`std`, `builtin`, `root`, and relative paths. Only then do `zig run` and `zig test` on the file
compile the same code as the build. A file that imports a module from build.zig gets only the
build steps, or nothing outside a project.

Projects whose instances share a build graph (a project restarting) give the same runnables once.

## Code lenses

`textDocument/codeLens` shows the runnables. The server offers it (`codeLensProvider`) only to a
client that lists the commands it runs in `experimental.commands.commands` of its capabilities:

| Command | Argument | Lens |
| --- | --- | --- |
| `zig-analyzer.run` | the runnable | `▶ Run`, `▶ Run test`, `▶ Run tests` |
| `zig-analyzer.debug` | the runnable | `Debug`, for runnables with `debug` |

Several runnables on one declaration name what they run: `▶ Run (zig build run)`. The lenses are
not executed by the server (they are not in `executeCommandProvider`). When the module graph
loads, the server sends `workspace/codeLens/refresh` to a client that supports it.
