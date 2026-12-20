//! The `zig-analyzer/health` request: the zig in use, the state of each project, current problems,
//! and recent warnings, for status views and bug reports. Unlike `zig-analyzer/status`, it has no
//! performance data. It reads no query results and waits for nothing, so it answers while projects
//! load.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const za = @import("../../zig_analyzer.zig");
const Server = @import("../Server.zig");
const Workspace = @import("../Workspace.zig");
const health = @import("../health.zig");
const config_sync = @import("../config_sync.zig");
const project_set = @import("../project_set.zig");
const Vfs = za.base.Vfs;
const Style = za.base.uri.Style;
const HandlerError = Server.HandlerError;

const Level = enum { ok, loading, warning, @"error" };

const ProjectState = enum {
    /// The project is loaded; no build is running
    loaded,
    /// The project is loaded and a build is running
    building,
    /// The first load, or the reload after build.zig or the settings changed
    loading,
    /// See `reason`. When an earlier configuration succeeded, its modules stay in effect
    failed,
    /// Not started: zig cannot be run or its version is not supported (see `problems`)
    not_loaded,
    /// `build.enable` is off
    disabled,
    /// The workspace folder has no build.zig: its files are handled one by one
    no_build_zig,
};

const Project = struct {
    root: []const u8,
    /// Not a workspace folder, but a nested project loaded because of an open file
    sub_project: bool,
    state: ProjectState,
    /// Why the state is `failed`
    reason: ?[]const u8,
    /// Number of source files reachable from the compile steps (with those of the standard library
    /// and dependencies); null before the project is loaded
    source_files: ?usize,
    /// The latest build (or failed configuration): when it ended, the number of files with compiler
    /// diagnostics, and the number of diagnostics
    last_build: ?Workspace.LastBuild,
};

const Problem = struct {
    severity: health.Severity,
    source: health.Source,
    /// Root directory of the project it concerns
    project: ?[]const u8,
    message: []const u8,
};

const HealthResult = struct {
    /// Follows from the current problems and project states only: a warning that no longer applies
    /// does not raise it
    level: Level,
    /// One line for status bars and the head of status views
    summary: []const u8,
    server: struct {
        version: []const u8,
        /// The zig version the server was built with
        built_with_zig: []const u8,
        /// The `log.file` setting
        log_file: ?[]const u8,
    },
    zig: struct {
        /// The executable; the `zig.path` setting when it could not be run
        path: ?[]const u8,
        version: ?[]const u8,
        lib_dir: ?[]const u8,
        /// Same version as the one the server was built with; null while it is not known
        matches_build: ?bool,
        /// Projects with build.zig can be loaded with this version; null while it is not known
        supported: ?bool,
        /// Why `zig env` failed
        @"error": ?[]const u8,
    },
    projects: []const Project,
    problems: []const Problem,
    /// Recent warnings, oldest first, including those that no longer apply
    warnings: []const health.Warning,
    /// The above as text to paste into a bug report. The home directory is written as `~`.
    report: []const u8,
};

pub fn healthRequest(server: *Server, arena: Allocator, _: void) HandlerError!HealthResult {
    const config = server.config.load(.acquire);
    const starting = !server.startup_ended.load(.acquire);
    const env = project_set.zigEnv(server);
    const listed = try listProjects(server, arena, starting);
    // After the project states: a failure is recorded before the load ends
    const recorded = try server.health.snapshot(server.io, arena);
    var project_list: std.ArrayList(Project) = .empty;
    try project_list.appendSlice(arena, listed);
    for (recorded.problems) |r| {
        if (r.kind != .project_failed) continue;
        const root = r.root orelse continue;
        const present = for (project_list.items) |p| {
            if (server.vfs.samePath(p.root, root)) break true;
        } else false;
        // A sub-project that failed to start has no `Workspace` instance, only its problem.
        // Include it while it is still an active project; problems of removed projects are left out.
        if (present or !project_set.isProjectActive(server, root)) continue;
        try project_list.append(arena, .{
            .root = root,
            .sub_project = !project_set.isProjectRoot(server, root),
            .state = .failed,
            .reason = null,
            .source_files = null,
            .last_build = null,
        });
    }
    const projects = project_list.items;

    var problems: std.ArrayList(Problem) = .empty;
    for (projects) |*p| if (p.state != .loading) for (recorded.problems) |r| {
        if (r.kind != .project_failed or !sameRoot(server, r.root, p.root)) continue;
        p.state = .failed;
        p.reason = r.message;
    };
    var zig_error: ?[]const u8 = null;
    for ([_]health.Severity{ .@"error", .warning }) |severity| for (recorded.problems) |r| {
        if (r.kind.severity() != severity) continue;
        if (r.kind == .zig_env) zig_error = r.message;
        if (r.root) |root| {
            const project = for (projects) |*p| {
                if (server.vfs.samePath(p.root, root)) break p;
            } else continue;
            // The reload decides whether the failure still holds
            if (r.kind == .project_failed and project.state != .failed) continue;
        }
        try problems.append(arena, .{ .severity = severity, .source = r.kind.source(), .project = r.root, .message = r.message });
    };

    const loading = starting or for (projects) |p| {
        if (p.state == .loading) break true;
    } else false;
    const level: Level = if (problems.items.len != 0)
        switch (problems.items[0].severity) {
            .@"error" => .@"error",
            .warning => if (loading) .loading else .warning,
        }
    else if (loading) .loading else .ok;

    var result: HealthResult = .{
        .level = level,
        .summary = try summary(arena, level, problems.items, projects, if (env) |e| e.version else null),
        .server = .{ .version = za.version, .built_with_zig = builtin.zig_version_string, .log_file = config.log_file },
        .zig = .{
            .path = if (env) |e| e.zig_exe else config.zig_path,
            .version = if (env) |e| e.version else null,
            .lib_dir = if (env) |e| e.lib_dir else null,
            .matches_build = if (env) |e| e.matchesBuiltin() else null,
            .supported = if (env) |e| e.readsBuildGraph() else null,
            .@"error" = zig_error,
        },
        .projects = projects,
        .problems = problems.items,
        .warnings = recorded.warnings,
        .report = "",
    };
    const text = try report(arena, &result);
    const home = server.environ.getAlloc(arena, if (builtin.os.tag == .windows) "USERPROFILE" else "HOME") catch "";
    const dir = std.mem.trimEnd(u8, home, "/\\");
    const case: Vfs.CaseMode = if (dir.len != 0) server.vfs.caseOf(dir) else .sensitive;
    result.report = try hideHome(arena, text, home, case, server.vfs.style);
    return result;
}

fn sameRoot(server: *Server, a: ?[]const u8, b: []const u8) bool {
    return server.vfs.samePath(a orelse return false, b);
}

/// The workspace folders, with or without a running project, followed by the sub-projects. The
/// state `failed` is left to the caller: it follows from the recorded problems.
fn listProjects(server: *Server, arena: Allocator, starting: bool) Allocator.Error![]Project {
    var projects: std.ArrayList(Project) = .empty;
    const enabled = config_sync.buildFlags(server).build;
    const not_started: ProjectState = if (!enabled) .disabled else if (starting) .loading else .not_loaded;
    {
        server.roots_mutex.lockUncancelable(server.io);
        defer server.roots_mutex.unlock(server.io);
        for (server.roots.items, server.root_has_build.items) |root, has_build| try projects.append(arena, .{
            .root = try arena.dupe(u8, root),
            .sub_project = false,
            .state = if (has_build) not_started else .no_build_zig,
            .reason = null,
            .source_files = null,
            .last_build = null,
        });
    }
    const Instance = struct { visible: *Workspace, successor: ?*Workspace };
    var instances: std.ArrayList(Instance) = .empty;
    defer for (instances.items) |i| {
        i.visible.release();
        if (i.successor) |s| s.release();
    };
    {
        server.workspaces_mutex.lockUncancelable(server.io);
        defer server.workspaces_mutex.unlock(server.io);
        try instances.ensureTotalCapacity(arena, server.workspaces.items.len);
        for (server.workspaces.items) |ws| {
            ws.acquire();
            if (ws.successor) |s| s.acquire();
            instances.appendAssumeCapacity(.{ .visible = ws, .successor = ws.successor });
        }
    }
    for (instances.items) |i| {
        const project = for (projects.items) |*p| {
            if (server.vfs.samePath(p.root, i.visible.root)) break p;
        } else blk: {
            const p = try projects.addOne(arena);
            p.* = .{ .root = try arena.dupe(u8, i.visible.root), .sub_project = true, .state = undefined, .reason = null, .source_files = null, .last_build = null };
            break :blk p;
        };
        // During a restart, the new instance does the work, and the old one stays in effect
        project.state = switch ((i.successor orelse i.visible).activity()) {
            .loading => .loading,
            .building => .building,
            .idle => .loaded,
        };
        project.source_files = i.visible.sourceFileCount();
        project.last_build = i.visible.lastBuild();
    }
    return projects.items;
}

fn summary(arena: Allocator, level: Level, problems: []const Problem, projects: []const Project, zig_version: ?[]const u8) Allocator.Error![]const u8 {
    switch (level) {
        .loading => return "loading projects",
        .warning, .@"error" => {
            const first = problems[0].message;
            return if (problems.len == 1) first else std.fmt.allocPrint(arena, "{s} (and {d} more)", .{ first, problems.len - 1 });
        },
        .ok => {
            var loaded: usize = 0;
            for (projects) |p| switch (p.state) {
                .loaded, .building => loaded += 1,
                else => {},
            };
            return std.fmt.allocPrint(arena, "zig {s}, {d} project{s} loaded", .{ zig_version orelse "unknown", loaded, if (loaded == 1) "" else "s" });
        },
    }
}

fn report(arena: Allocator, r: *const HealthResult) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    writeReport(&out.writer, r) catch return error.OutOfMemory;
    return out.written();
}

fn writeReport(w: *std.Io.Writer, r: *const HealthResult) std.Io.Writer.Error!void {
    try w.print("zig-analyzer {s} (built with zig {s}, {t}-{t})\n", .{ r.server.version, r.server.built_with_zig, builtin.cpu.arch, builtin.os.tag });
    try w.print("Health: {t}: {s}\n", .{ r.level, r.summary });
    try w.print("Zig: {s}", .{r.zig.version orelse "unknown"});
    if (r.zig.matches_build) |matches| if (!matches) try w.writeAll(" (differs from the version built with)");
    if (r.zig.supported) |supported| if (!supported) try w.writeAll(" (not supported)");
    if (r.zig.path) |path| try w.print(", {s}", .{path});
    if (r.zig.lib_dir) |dir| try w.print(", lib {s}", .{dir});
    if (r.zig.@"error") |err| try w.print("\nZig error: {s}", .{err});
    try w.print("\nLog file: {s}\n", .{r.server.log_file orelse "none (stderr only)"});

    try w.writeAll("\nProjects:\n");
    if (r.projects.len == 0) try w.writeAll("  none\n");
    for (r.projects) |p| {
        try w.print("  {s}: {s}{s}", .{ p.root, stateText(p.state), if (p.sub_project) " (sub-project)" else "" });
        if (p.reason) |reason| try w.print(": {s}", .{reason});
        if (p.source_files) |n| try w.print(", {d} source files", .{n});
        if (p.last_build) |b| {
            try w.writeAll(", last build ");
            try writeTime(w, b.at_ms);
            try w.print(" with {d} diagnostics in {d} files", .{ b.diagnostics, b.files });
        }
        try w.writeByte('\n');
    }

    try w.writeAll("\nProblems:\n");
    if (r.problems.len == 0) try w.writeAll("  none\n");
    for (r.problems) |p| {
        try w.print("  {t} ({t}", .{ p.severity, p.source });
        if (p.project) |root| try w.print(" {s}", .{root});
        try w.print("): {s}\n", .{p.message});
    }

    try w.writeAll("\nRecent warnings:\n");
    if (r.warnings.len == 0) try w.writeAll("  none\n");
    for (r.warnings) |warning| {
        try w.writeAll("  ");
        try writeTime(w, warning.at_ms);
        try w.print(" ({t}): {s}\n", .{ warning.source, warning.message });
    }
}

fn stateText(state: ProjectState) []const u8 {
    return switch (state) {
        .loaded => "loaded",
        .building => "loaded, building",
        .loading => "loading",
        .failed => "failed",
        .not_loaded => "not loaded",
        .disabled => "not loaded (build.enable is off)",
        .no_build_zig => "no build.zig",
    };
}

/// `at_ms` (Unix milliseconds) in UTC
fn writeTime(w: *std.Io.Writer, at_ms: i64) std.Io.Writer.Error!void {
    const seconds: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(0, @divFloor(at_ms, std.time.ms_per_s))) };
    const year_day = seconds.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const time = seconds.getDaySeconds();
    try w.print("{d}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2} UTC", .{
        year_day.year,          month_day.month.numeric(), month_day.day_index + 1,
        time.getHoursIntoDay(), time.getMinutesIntoHour(), time.getSecondsIntoMinute(),
    });
}

/// `text` with paths in the directory `home` starting with `~`: the report is pasted in public, and
/// the home directory usually contains the user's name. Matches with the case and separator rules
/// of the file system, so an equivalent spelling on a case-insensitive volume is hidden too.
fn hideHome(arena: Allocator, text: []const u8, home: []const u8, case: Vfs.CaseMode, style: Style) Allocator.Error![]const u8 {
    const dir = std.mem.trimEnd(u8, home, "/\\");
    if (dir.len == 0 or text.len < dir.len) return text;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (i + dir.len <= text.len and homeAt(text[i .. i + dir.len], dir, case, style) and
            // Not a directory whose name only starts the same, or a longer path that ends the same
            (i == 0 or !isNameByte(text[i - 1])) and homeEndsAt(text[i + dir.len ..], style))
        {
            try out.append(arena, '~');
            i += dir.len;
        } else {
            try out.append(arena, text[i]);
            i += 1;
        }
    }
    return out.items;
}

fn homeAt(text: []const u8, dir: []const u8, case: Vfs.CaseMode, style: Style) bool {
    for (text, dir) |a, b| {
        if (a == b) continue;
        if (case == .insensitive and std.ascii.toLower(a) == std.ascii.toLower(b)) continue;
        if (style == .windows and isPathSep(a) and isPathSep(b)) continue;
        return false;
    }
    return true;
}

fn isPathSep(c: u8) bool {
    return c == '/' or c == '\\';
}

/// Whether the home directory ends before `rest`: the next byte separates a path component or
/// ends a path written in prose. Other bytes continue the directory's name (as in `/home/me+x`).
fn homeEndsAt(rest: []const u8, style: Style) bool {
    if (rest.len == 0) return true;
    const c = rest[0];
    if (c == '/' or (style == .windows and c == '\\')) return true;
    // A period followed by a name byte continues the directory's name (as in `/home/me.old`);
    // at the end of the path it is sentence punctuation
    if (c == '.') return rest.len == 1 or !isNameByte(rest[1]);
    return std.ascii.isWhitespace(c) or switch (c) {
        '"', '\'', '`', ')', ']', '}', '<', '>', ',', ':', ';', '!', '?' => true,
        else => false,
    };
}

fn isNameByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.' or c >= 0x80;
}

test hideHome {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("~/code: ok, ~", try hideHome(a, "/home/al/code: ok, /home/al", "/home/al/", .sensitive, .posix));
    try testing.expectEqualStrings("/home/alice and /mnt/home/al", try hideHome(a, "/home/alice and /mnt/home/al", "/home/al", .sensitive, .posix));
    try testing.expectEqualStrings("/x", try hideHome(a, "/x", "/", .sensitive, .posix));
    try testing.expectEqualStrings("/x", try hideHome(a, "/x", "", .sensitive, .posix));
    try testing.expectEqualStrings("/HOME/AL/x", try hideHome(a, "/HOME/AL/x", "/home/al", .sensitive, .posix));
    try testing.expectEqualStrings("~/x", try hideHome(a, "/HOME/AL/x", "/home/al", .insensitive, .posix));
    // Equivalent spelling on Windows: case and separator differences
    try testing.expectEqualStrings("~\\project", try hideHome(a, "c:\\Users\\Alice\\project", "C:\\Users\\Alice", .insensitive, .windows));
    try testing.expectEqualStrings("~/project", try hideHome(a, "C:/users/alice/project", "C:\\Users\\Alice", .insensitive, .windows));
    try testing.expectEqualStrings("C:\\Users\\Alice2\\x", try hideHome(a, "C:\\Users\\Alice2\\x", "C:\\Users\\Alice", .insensitive, .windows));
    // Punctuation can be part of the sibling directory's name; closing delimiters end the path
    try testing.expectEqualStrings("/home/al+old/x and /home/al+x", try hideHome(a, "/home/al+old/x and /home/al+x", "/home/al", .sensitive, .posix));
    try testing.expectEqualStrings("/home/al.old/x", try hideHome(a, "/home/al.old/x", "/home/al", .sensitive, .posix));
    try testing.expectEqualStrings("\"~\", '~', (~), [~], {~}, ~:", try hideHome(a, "\"/home/al\", '/home/al', (/home/al), [/home/al], {/home/al}, /home/al:", "/home/al", .sensitive, .posix));
    try testing.expectEqualStrings("/home/al\\x", try hideHome(a, "/home/al\\x", "/home/al", .sensitive, .posix));
    // Opening delimiters continue a sibling directory's name
    try testing.expectEqualStrings("/home/al(backup)/x, /home/al[1]/x, /home/al{2}/x", try hideHome(a, "/home/al(backup)/x, /home/al[1]/x, /home/al{2}/x", "/home/al", .sensitive, .posix));
}

test writeTime {
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeTime(&w, 1_700_000_000_123);
    try std.testing.expectEqualStrings("2023-11-14 22:13:20 UTC", w.buffered());
}
