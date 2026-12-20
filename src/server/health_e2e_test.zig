//! End-to-end: the `zig-analyzer/health` request and the `zig-analyzer/healthChanged`
//! notification. Runs only with a real zig (`zig build test-all`).

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const za = @import("../zig_analyzer.zig");
const fixture = za.project.fixture;
const Harness = @import("test_harness.zig").Harness;
const project_set = @import("project_set.zig");
const Workspace = @import("Workspace.zig");

const Empty = struct {};

fn jsonValue(h: *Harness, text: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, h.arena.allocator(), text, .{});
}

/// Settings converted to JSON (characters in paths are escaped as in JSON)
fn settingsValue(h: *Harness, settings: anytype) !std.json.Value {
    return jsonValue(h, try std.json.Stringify.valueAlloc(h.arena.allocator(), settings, .{}));
}

fn initializeWith(h: *Harness, root: []const u8, options: ?std.json.Value) !void {
    const root_uri = try za.base.uri.fromPath(h.arena.allocator(), root);
    _ = try h.request("initialize", .{
        .rootUri = root_uri,
        .capabilities = Empty{},
        .initializationOptions = options,
    });
    try h.notify("initialized", Empty{});
}

fn waitIdle(h: *Harness) !void {
    _ = try h.request("zig-analyzer/waitIdle", {});
}

fn shutdown(h: *Harness) !void {
    _ = try h.request("shutdown", {});
    try h.notify("exit", {});
}

/// The result of `zig-analyzer/health`
fn health(h: *Harness) !std.json.Value {
    const response = try h.request("zig-analyzer/health", {});
    if (response.object.get("error")) |err| {
        std.debug.print("zig-analyzer/health failed: {s}\n", .{err.object.get("message").?.string});
        return error.TestUnexpectedResult;
    }
    return response.object.get("result").?;
}

fn projectFor(h: *Harness, result: std.json.Value, root: []const u8) !std.json.Value {
    for (result.object.get("projects").?.array.items) |p| {
        if (h.server.vfs.samePath(p.object.get("root").?.string, root)) return p;
    }
    return error.TestUnexpectedResult;
}

fn findProblem(result: std.json.Value, severity: []const u8, source: []const u8) ?std.json.Value {
    for (result.object.get("problems").?.array.items) |p| {
        const obj = p.object;
        if (std.mem.eql(u8, obj.get("severity").?.string, severity) and std.mem.eql(u8, obj.get("source").?.string, source)) return p;
    }
    return null;
}

fn hasWarning(result: std.json.Value, source: []const u8, needle: []const u8) bool {
    for (result.object.get("warnings").?.array.items) |w| {
        const obj = w.object;
        if (std.mem.eql(u8, obj.get("source").?.string, source) and std.mem.indexOf(u8, obj.get("message").?.string, needle) != null) return true;
    }
    return false;
}

fn projectState(p: std.json.Value) []const u8 {
    return p.object.get("state").?.string;
}

fn reportText(result: std.json.Value) []const u8 {
    return result.object.get("report").?.string;
}

test "health: a loaded project reports zig, source files, last build and level ok" {
    var project = try fixture.Project.create(&fixture.basic);
    defer project.deinit();
    var h: Harness = undefined;
    try h.start();
    defer h.finish();
    try initializeWith(&h, project.root, null);
    try waitIdle(&h);

    const result = try health(&h);
    try testing.expectEqualStrings("ok", result.object.get("level").?.string);
    const summary = result.object.get("summary").?.string;
    try testing.expect(std.mem.startsWith(u8, summary, "zig "));
    try testing.expect(std.mem.indexOf(u8, summary, "1 project loaded") != null);

    const server = result.object.get("server").?.object;
    try testing.expectEqualStrings(za.version, server.get("version").?.string);
    try testing.expectEqualStrings(builtin.zig_version_string, server.get("built_with_zig").?.string);

    const zig = result.object.get("zig").?.object;
    try testing.expectEqualStrings(project.env.version, zig.get("version").?.string);
    try testing.expectEqualStrings(project.env.zig_exe, zig.get("path").?.string);
    try testing.expectEqualStrings(project.env.lib_dir, zig.get("lib_dir").?.string);
    try testing.expectEqual(std.mem.eql(u8, project.env.version, builtin.zig_version_string), zig.get("matches_build").?.bool);
    try testing.expect(zig.get("supported").?.bool);
    try testing.expect(zig.get("error") == null);

    const p = try projectFor(&h, result, project.root);
    try testing.expectEqualStrings("loaded", projectState(p));
    try testing.expect(p.object.get("source_files").?.integer > 0);
    const build = p.object.get("last_build").?.object;
    try testing.expect(build.get("at_ms").?.integer > 0);
    try testing.expect(build.get("files").?.integer >= 0);
    try testing.expect(build.get("diagnostics").?.integer >= 0);
    try testing.expectEqual(0, result.object.get("problems").?.array.items.len);

    const text = reportText(result);
    try testing.expect(std.mem.indexOf(u8, text, "zig-analyzer " ++ za.version) != null);
    try testing.expect(std.mem.indexOf(u8, text, "Health: ok:") != null);
    try testing.expect(std.mem.indexOf(u8, text, "Projects:") != null);
    try testing.expect(std.mem.indexOf(u8, text, "Recent warnings:") != null);
    try testing.expect(std.mem.indexOf(u8, text, std.fs.path.basename(project.root)) != null);
    try shutdown(&h);
}

test "health: invalid settings are a warning and clear when fixed" {
    var project = try fixture.Project.create(&fixture.basic);
    defer project.deinit();
    var h: Harness = undefined;
    try h.start();
    defer h.finish();
    try initializeWith(&h, project.root, try jsonValue(&h, "\"invalid\""));
    try waitIdle(&h);

    var result = try health(&h);
    try testing.expectEqualStrings("warning", result.object.get("level").?.string);
    const setting_problem = findProblem(result, "warning", "settings") orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, setting_problem.object.get("message").?.string, "invalid zig-analyzer initializationOptions") != null);
    try testing.expect(hasWarning(result, "settings", "invalid zig-analyzer initializationOptions"));
    try testing.expectEqualStrings("loaded", projectState(try projectFor(&h, result, project.root)));
    const first_warnings = result.object.get("warnings").?.array.items.len;

    // Valid settings clear the problem; the warning stays in the history
    try h.notify("workspace/didChangeConfiguration", .{ .settings = Empty{} });
    try waitIdle(&h);
    result = try health(&h);
    try testing.expectEqualStrings("ok", result.object.get("level").?.string);
    try testing.expectEqual(0, result.object.get("problems").?.array.items.len);
    try testing.expectEqual(first_warnings, result.object.get("warnings").?.array.items.len);

    // An unknown setting is a warning problem until the settings are fixed again
    try h.notify("workspace/didChangeConfiguration", .{ .settings = try jsonValue(&h, "{\"colors\": {}}") });
    try waitIdle(&h);
    result = try health(&h);
    try testing.expectEqualStrings("warning", result.object.get("level").?.string);
    const unknown = findProblem(result, "warning", "settings") orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, unknown.object.get("message").?.string, "unknown setting `colors`") != null);
    try testing.expect(hasWarning(result, "settings", "unknown setting `colors`"));
    try h.notify("workspace/didChangeConfiguration", .{ .settings = Empty{} });
    try waitIdle(&h);
    result = try health(&h);
    try testing.expectEqualStrings("ok", result.object.get("level").?.string);
    try testing.expectEqual(0, result.object.get("problems").?.array.items.len);
    try shutdown(&h);
}

test "health: deleting zig-analyzer.zon clears its settings problem" {
    var project = try fixture.Project.create(&.{
        .{ .path = "build.zig", .text =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    const exe = b.addExecutable(.{ .name = "t", .root_module = b.createModule(.{
        \\        .root_source_file = b.path("main.zig"),
        \\        .target = b.graph.host,
        \\    }) });
        \\    b.installArtifact(exe);
        \\}
        \\
        },
        .{ .path = "main.zig", .text = "pub fn main() void {}\n" },
        .{ .path = "zig-analyzer.zon", .text = ".{ .log = .{ .level = .err } }\n" },
    });
    defer project.deinit();
    var h: Harness = undefined;
    try h.start();
    defer h.finish();
    const a = h.arena.allocator();
    try initializeWith(&h, project.root, null);
    try waitIdle(&h);
    var result = try health(&h);
    try testing.expectEqualStrings("warning", result.object.get("level").?.string);
    try testing.expect(findProblem(result, "warning", "settings") != null);
    try testing.expect(hasWarning(result, "settings", "cannot be set in zig-analyzer.zon"));

    const zon_path = try project.path(a, "zig-analyzer.zon");
    try project.tmp.dir.deleteFile(testing.io, "zig-analyzer.zon");
    try h.notify("workspace/didChangeWatchedFiles", .{ .changes = &.{.{ .uri = try za.base.uri.fromPath(a, zon_path), .type = 3 }} });
    try waitIdle(&h);
    result = try health(&h);
    try testing.expectEqualStrings("ok", result.object.get("level").?.string);
    try testing.expectEqual(0, result.object.get("problems").?.array.items.len);
    // The warning remains in the history
    try testing.expect(hasWarning(result, "settings", "cannot be set in zig-analyzer.zon"));
    try shutdown(&h);
}

test "health: zig missing is an error, reports the failure and loads no project" {
    var project = try fixture.Project.create(&fixture.basic);
    defer project.deinit();
    var h: Harness = undefined;
    try h.start();
    defer h.finish();
    const a = h.arena.allocator();
    const missing = try project.path(a, "no-such-zig");
    try initializeWith(&h, project.root, try settingsValue(&h, .{ .zig = .{ .path = missing } }));
    try waitIdle(&h);

    const result = try health(&h);
    try testing.expectEqualStrings("error", result.object.get("level").?.string);
    const zig = result.object.get("zig").?.object;
    try testing.expectEqualStrings(missing, zig.get("path").?.string);
    try testing.expect(zig.get("version") == null);
    try testing.expect(zig.get("error") != null);
    try testing.expect(std.mem.indexOf(u8, zig.get("error").?.string, "cannot run") != null);
    const problem = findProblem(result, "error", "zig") orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, problem.object.get("message").?.string, "cannot run") != null);
    try testing.expect(hasWarning(result, "zig", "cannot run"));
    const p = try projectFor(&h, result, project.root);
    try testing.expectEqualStrings("not_loaded", projectState(p));
    try testing.expect(p.object.get("source_files") == null);
    try testing.expect(p.object.get("last_build") == null);
    const text = reportText(result);
    try testing.expect(std.mem.indexOf(u8, text, "Zig error:") != null);
    try shutdown(&h);
}

test "health: an unsupported zig version is an error and projects are not loaded" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var project = try fixture.Project.create(&fixture.basic);
    defer project.deinit();
    var h: Harness = undefined;
    try h.start();
    defer h.finish();
    const a = h.arena.allocator();
    const zig = project.env.zig_exe;
    const script = try std.fmt.allocPrint(a,
        \\#!/bin/sh
        \\if [ "$1" = env ]; then "{s}" env | sed 's/\.version = "[^"]*"/.version = "0.0.0-mismatch"/'; else exec "{s}" "$@"; fi
        \\
    , .{ zig, zig });
    try project.tmp.dir.writeFile(testing.io, .{ .sub_path = "zigw", .data = script, .flags = .{ .permissions = .executable_file } });
    const zigw = try project.path(a, "zigw");
    try initializeWith(&h, project.root, try settingsValue(&h, .{ .zig = .{ .path = zigw } }));
    try waitIdle(&h);

    const result = try health(&h);
    try testing.expectEqualStrings("error", result.object.get("level").?.string);
    const zig_info = result.object.get("zig").?.object;
    try testing.expectEqualStrings("0.0.0-mismatch", zig_info.get("version").?.string);
    try testing.expect(!zig_info.get("matches_build").?.bool);
    try testing.expect(!zig_info.get("supported").?.bool);
    const problem = findProblem(result, "error", "zig") orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, problem.object.get("message").?.string, "differs from zig") != null);
    try testing.expect(hasWarning(result, "zig", "differs from zig"));
    try testing.expectEqualStrings("not_loaded", projectState(try projectFor(&h, result, project.root)));
    try shutdown(&h);
}

test "health: project configure failure reports the reason and recovers when fixed" {
    var project = try fixture.Project.create(&.{
        .{ .path = "build.zig", .text =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    const x: u32 = "oops";
        \\    _ = x;
        \\    _ = b;
        \\}
        \\
        },
        .{ .path = "main.zig", .text = "pub fn main() void {}\n" },
    });
    defer project.deinit();
    var h: Harness = undefined;
    try h.start();
    defer h.finish();
    const a = h.arena.allocator();
    try initializeWith(&h, project.root, null);
    try waitIdle(&h);

    var result = try health(&h);
    try testing.expectEqualStrings("error", result.object.get("level").?.string);
    const p = try projectFor(&h, result, project.root);
    try testing.expectEqualStrings("failed", projectState(p));
    try testing.expect(std.mem.indexOf(u8, p.object.get("reason").?.string, "build.zig has errors") != null);
    const problem = findProblem(result, "error", "project") orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, problem.object.get("message").?.string, "zig build cannot configure") != null);
    try testing.expect(hasWarning(result, "project", "zig build cannot configure"));
    try testing.expect(std.mem.indexOf(u8, reportText(result), "build.zig has errors") != null);

    // Fix build.zig and save it: the project restarts and configures
    const fixed =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    const exe = b.addExecutable(.{ .name = "t", .root_module = b.createModule(.{
        \\        .root_source_file = b.path("main.zig"),
        \\        .target = b.graph.host,
        \\    }) });
        \\    b.installArtifact(exe);
        \\}
        \\
    ;
    const build_path = try project.path(a, "build.zig");
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = build_path, .data = fixed });
    try h.notify("textDocument/didSave", .{ .textDocument = .{ .uri = try za.base.uri.fromPath(a, build_path) } });
    try waitIdle(&h);
    result = try health(&h);
    try testing.expectEqualStrings("ok", result.object.get("level").?.string);
    const loaded = try projectFor(&h, result, project.root);
    try testing.expectEqualStrings("loaded", projectState(loaded));
    try testing.expect(loaded.object.get("reason") == null);
    try testing.expect(loaded.object.get("last_build") != null);
    try testing.expectEqual(0, result.object.get("problems").?.array.items.len);
    try testing.expect(hasWarning(result, "project", "zig build cannot configure"));
    try shutdown(&h);
}

test "health: a failed restart that keeps the old instance still reports why" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var project = try fixture.Project.create(&fixture.basic);
    defer project.deinit();
    var h: Harness = undefined;
    try h.start();
    defer h.finish();
    const a = h.arena.allocator();
    const zig = project.env.zig_exe;
    const zigw = try project.path(a, "zigw");
    const script = try std.fmt.allocPrint(a,
        \\#!/bin/sh
        \\case "$1" in
        \\env) "{s}" env | sed 's|\.zig_exe = "[^"]*"|.zig_exe = "{s}"|' ;;
        \\build) if [ -e "{s}/fail" ]; then echo "error: simulated configure failure" >&2; exit 1; fi; exec "{s}" "$@" ;;
        \\*) exec "{s}" "$@" ;;
        \\esac
        \\
    , .{ zig, zigw, project.root, zig, zig });
    try project.tmp.dir.writeFile(testing.io, .{ .sub_path = "zigw", .data = script, .flags = .{ .permissions = .executable_file } });
    try initializeWith(&h, project.root, try settingsValue(&h, .{ .zig = .{ .path = zigw } }));
    try waitIdle(&h);
    try testing.expectEqualStrings("ok", (try health(&h)).object.get("level").?.string);

    // A restart whose configure phase fails: the new instance is abandoned, the old one stays
    try project.tmp.dir.writeFile(testing.io, .{ .sub_path = "fail", .data = "" });
    const build_uri = try za.base.uri.fromPath(a, try project.path(a, "build.zig"));
    try h.notify("textDocument/didSave", .{ .textDocument = .{ .uri = build_uri } });
    try waitIdle(&h);
    var result = try health(&h);
    try testing.expectEqualStrings("error", result.object.get("level").?.string);
    const failed = try projectFor(&h, result, project.root);
    try testing.expectEqualStrings("failed", projectState(failed));
    try testing.expect(std.mem.indexOf(u8, failed.object.get("reason").?.string, "zig build cannot configure") != null);
    try testing.expect(findProblem(result, "error", "project") != null);

    // Remove the cause and save build.zig: the project restarts and recovers
    try project.tmp.dir.deleteFile(testing.io, "fail");
    try h.notify("textDocument/didSave", .{ .textDocument = .{ .uri = build_uri } });
    try waitIdle(&h);
    result = try health(&h);
    try testing.expectEqualStrings("ok", result.object.get("level").?.string);
    try testing.expectEqualStrings("loaded", projectState(try projectFor(&h, result, project.root)));
    try testing.expectEqual(0, result.object.get("problems").?.array.items.len);
    try shutdown(&h);
}

/// The pending replacement of the only project, once its restart has attached it
fn waitSuccessor(h: *Harness) !*Workspace {
    for (0..100) |_| {
        h.server.workspaces_mutex.lockUncancelable(testing.io);
        const successor = if (h.server.workspaces.items.len == 0) null else h.server.workspaces.items[0].successor;
        if (successor) |s| s.acquire();
        h.server.workspaces_mutex.unlock(testing.io);
        if (successor) |s| return s;
        try testing.io.sleep(.fromMilliseconds(50), .awake);
    }
    return error.Timeout;
}

test "health: a failed overlapping restart reports the start failure" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // The missing zig executable is expected
    const prev_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = prev_level;
    var project = try fixture.Project.create(&fixture.basic);
    defer project.deinit();
    var h: Harness = undefined;
    try h.start();
    defer h.finish();
    const a = h.arena.allocator();
    const zig = project.env.zig_exe;
    const zigw = try project.path(a, "zigw");
    const script = try std.fmt.allocPrint(a,
        \\#!/bin/sh
        \\case "$1" in
        \\env) "{s}" env | sed 's|\.zig_exe = "[^"]*"|.zig_exe = "{s}"|' ;;
        \\build) if [ -e "{s}/hang" ]; then exec sleep 600; fi; exec "{s}" "$@" ;;
        \\*) exec "{s}" "$@" ;;
        \\esac
        \\
    , .{ zig, zigw, project.root, zig, zig });
    try project.tmp.dir.writeFile(testing.io, .{ .sub_path = "zigw", .data = script, .flags = .{ .permissions = .executable_file } });
    try initializeWith(&h, project.root, try settingsValue(&h, .{ .zig = .{ .path = zigw } }));
    try waitIdle(&h);
    try testing.expectEqualStrings("ok", (try health(&h)).object.get("level").?.string);

    // The first restart stays pending in its configure phase
    try project.tmp.dir.writeFile(testing.io, .{ .sub_path = "hang", .data = "" });
    const build_uri = try za.base.uri.fromPath(a, try project.path(a, "build.zig"));
    try h.notify("textDocument/didSave", .{ .textDocument = .{ .uri = build_uri } });
    const pending = try waitSuccessor(&h);
    defer pending.release();

    // The second restart cannot even start the build system. Its failure belongs to the pending
    // instance it replaces, not to the visible instance passed by the save handler.
    try project.tmp.dir.deleteFile(testing.io, "zigw");
    try h.notify("textDocument/didSave", .{ .textDocument = .{ .uri = build_uri } });
    try waitIdle(&h);
    const result = try health(&h);
    try testing.expectEqualStrings("error", result.object.get("level").?.string);
    const p = try projectFor(&h, result, project.root);
    try testing.expectEqualStrings("failed", projectState(p));
    try testing.expect(std.mem.indexOf(u8, p.object.get("reason").?.string, "cannot start the build system") != null);
    try testing.expect(findProblem(result, "error", "project") != null);
    try shutdown(&h);
}

const gated_build =
    \\const std = @import("std");
    \\pub fn build(b: *std.Build) void {
    \\    _ = std.Io.Dir.cwd().readFileAlloc(b.graph.io, "gate", b.allocator, .limited(16)) catch unreachable;
    \\    const exe = b.addExecutable(.{ .name = "t", .root_module = b.createModule(.{
    \\        .root_source_file = b.path("main.zig"),
    \\        .target = b.graph.host,
    \\    }) });
    \\    b.installArtifact(exe);
    \\}
    \\
;

const gate_timeout_s = 300;

/// Waits while the gated project's build system has not opened the gate yet; fails when the
/// project is no longer loading or the timeout passes
fn awaitGate(h: *Harness, started: std.Io.Clock.Timestamp) !void {
    if (!project_set.projectsPending(&h.server)) return error.ProjectLoadEnded;
    if (started.untilNow(testing.io).raw.toSeconds() >= gate_timeout_s) return error.Timeout;
    try testing.io.sleep(.fromMilliseconds(10), .awake);
}

/// Writes to the gate FIFO without blocking: a blocking open for writing would wait forever when
/// no reader exists, for example when the build ended before reaching the gate
fn writeGate(h: *Harness, path: []const u8) !void {
    const posix = std.posix;
    // Close-on-exec: a copy of the write end in a process the server starts meanwhile would keep
    // the build from reading the end of the file
    const flags: posix.O = .{ .ACCMODE = .WRONLY, .NONBLOCK = true, .CLOEXEC = true };
    const started = std.Io.Clock.Timestamp.now(testing.io, .awake);
    const fd = while (true) {
        break posix.openat(posix.AT.FDCWD, path, flags, 0) catch |err| switch (err) {
            error.NoDevice => {
                try awaitGate(h, started);
                continue;
            },
            else => |e| return e,
        };
    };
    const gate: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    defer gate.close(testing.io);
    try gate.writeStreamingAll(testing.io, "x");
}

test "health: the request answers while a project is loading" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var project = try fixture.Project.create(&.{
        .{ .path = "build.zig", .text = gated_build },
        .{ .path = "main.zig", .text = "pub fn main() void {}\n" },
    });
    defer project.deinit();
    const fifo = try project.path(testing.allocator, "gate");
    defer testing.allocator.free(fifo);
    {
        const run = try std.process.run(testing.allocator, testing.io, .{ .argv = &.{ "mkfifo", fifo } });
        defer testing.allocator.free(run.stdout);
        defer testing.allocator.free(run.stderr);
        try testing.expect(run.term == .exited and run.term.exited == 0);
    }
    var h: Harness = undefined;
    try h.start();
    defer h.finish();
    const a = h.arena.allocator();
    _ = try h.request("initialize", .{
        .rootUri = try za.base.uri.fromPath(a, project.root),
        .capabilities = .{ .experimental = try jsonValue(&h, "{\"zig-analyzer/healthChanged\": true}") },
    });
    try h.notify("initialized", Empty{});

    // build() is blocked reading the FIFO, so the project cannot finish loading; the health
    // request still answers at once with the snapshot
    const result = try health(&h);
    try testing.expectEqualStrings("loading", result.object.get("level").?.string);
    try testing.expectEqualStrings("loading projects", result.object.get("summary").?.string);
    const p = try projectFor(&h, result, project.root);
    try testing.expectEqualStrings("loading", projectState(p));
    try testing.expect(p.object.get("source_files") == null);
    try testing.expect(p.object.get("last_build") == null);
    try testing.expectEqual(0, result.object.get("problems").?.array.items.len);

    // Release the gate: the project finishes loading and healthChanged reports it
    const before = (try h.notifications("zig-analyzer/healthChanged")).len;
    try writeGate(&h, fifo);
    try waitIdle(&h);
    const loaded = try health(&h);
    try testing.expectEqualStrings("ok", loaded.object.get("level").?.string);
    try testing.expectEqualStrings("loaded", projectState(try projectFor(&h, loaded, project.root)));
    try testing.expect((try h.notifications("zig-analyzer/healthChanged")).len > before);
    try shutdown(&h);
}

fn checkHealthChanged(opted_in: bool) !void {
    var project = try fixture.Project.create(&.{.{ .path = "main.zig", .text = "pub fn main() void {}\n" }});
    defer project.deinit();
    var h: Harness = undefined;
    try h.start();
    defer h.finish();
    const a = h.arena.allocator();
    const root_uri = try za.base.uri.fromPath(a, project.root);
    if (opted_in) {
        _ = try h.request("initialize", .{
            .rootUri = root_uri,
            .capabilities = .{ .experimental = try jsonValue(&h, "{\"zig-analyzer/healthChanged\": true}") },
        });
    } else {
        _ = try h.request("initialize", .{ .rootUri = root_uri, .capabilities = Empty{} });
    }
    try h.notify("initialized", Empty{});
    try waitIdle(&h);
    const before = (try h.notifications("zig-analyzer/healthChanged")).len;
    if (opted_in) try testing.expect(before > 0) else try testing.expectEqual(0, before);

    // An invalid configuration raises a warning, which changes the health
    try h.notify("workspace/didChangeConfiguration", .{ .settings = try jsonValue(&h, "\"invalid\"") });
    try waitIdle(&h);
    const notifications = try h.notifications("zig-analyzer/healthChanged");
    if (opted_in) try testing.expect(notifications.len > before) else try testing.expectEqual(0, notifications.len);
    try shutdown(&h);
}

test "health: clients that opt in are told when the health changes" {
    try checkHealthChanged(false);
    try checkHealthChanged(true);
}
