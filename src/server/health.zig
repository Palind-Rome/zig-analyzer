//! What the user should know about the state of the server: the problems that hold right now, and
//! the recent warnings. Both are kept here because a notification is gone once it is dismissed, and
//! the project instance that ran into a problem may be discarded (see `project_set.abandon`). The
//! `zig-analyzer/health` request reports them (see `handlers/health.zig`).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Server = @import("Server.zig");

const log = std.log.scoped(.server);
pub const Health = @This();

/// What a warning or problem is about
pub const Source = enum { settings, zig, project, dependency };

pub const Severity = enum { warning, @"error" };

/// The kinds of problems. There is at most one of each kind per project (kinds that concern a
/// project) or in total (the others): reporting it again replaces it.
pub const Kind = enum {
    /// The settings as a whole could not be used
    invalid_settings,
    /// Unknown settings, or settings with invalid values: the client's, or those in a project's
    /// `zig-analyzer.zon`
    settings,
    /// Path overrides in the settings that cannot be used
    zig_paths,
    /// The log file cannot be opened
    log_file,
    /// `zig.path` was changed after startup
    zig_path_changed,
    /// `zig env` failed
    zig_env,
    /// The build graphs of this zig version cannot be read
    zig_version,
    /// The project could not be loaded, or its build system does not run
    project_failed,
    /// Some `diagnostics.steps` do not exist in the project
    diagnostics_steps,
    /// A build step failed without reporting errors
    build_step,

    pub fn source(kind: Kind) Source {
        return switch (kind) {
            .invalid_settings, .settings, .zig_paths, .log_file, .zig_path_changed, .diagnostics_steps => .settings,
            .zig_env, .zig_version => .zig,
            .project_failed, .build_step => .project,
        };
    }

    pub fn severity(kind: Kind) Severity {
        return switch (kind) {
            .zig_env, .zig_version, .project_failed => .@"error",
            .invalid_settings, .settings, .zig_paths, .log_file, .zig_path_changed, .diagnostics_steps, .build_step => .warning,
        };
    }
};

pub const Problem = struct {
    kind: Kind,
    /// Root directory of the project it concerns; null when it concerns none
    root: ?[]const u8,
    message: []const u8,
};

pub const Warning = struct {
    /// Unix milliseconds
    at_ms: i64,
    source: Source,
    message: []const u8,
};

/// The number of warnings kept; the oldest are dropped first
pub const max_warnings = 50;

/// Protects `problems` and `warnings`; no other lock is taken while it is held
mutex: Io.Mutex = .init,
problems: std.ArrayList(Problem) = .empty,
/// Oldest first
warnings: std.ArrayList(Warning) = .empty,
/// Send `zig-analyzer/healthChanged`: the client asked for it, and `initialized` was received
notify: std.atomic.Value(bool) = .init(false),

pub fn deinit(health: *Health, gpa: Allocator) void {
    for (health.problems.items) |p| freeProblem(gpa, p);
    health.problems.deinit(gpa);
    for (health.warnings.items) |w| gpa.free(w.message);
    health.warnings.deinit(gpa);
}

fn freeProblem(gpa: Allocator, p: Problem) void {
    if (p.root) |r| gpa.free(r);
    gpa.free(p.message);
}

/// Tells the client that the health may have changed. It carries no contents: the client requests
/// `zig-analyzer/health`, which always answers with the latest state. The caller must not hold the
/// locks of projects (a client that stops reading must not block them).
pub fn changed(server: *Server) void {
    if (server.health.notify.load(.acquire)) server.sendNotification("zig-analyzer/healthChanged", struct {}{});
}

/// Adds a warning to the history
pub fn recordWarning(server: *Server, source: Source, message: []const u8) void {
    if (recordWarningQuiet(server, source, message)) changed(server);
}

/// Adds a warning to the history without sending `healthChanged`; returns whether it was added
pub fn recordWarningQuiet(server: *Server, source: Source, message: []const u8) bool {
    const at_ms: i64 = @intCast(@divFloor(Io.Clock.real.now(server.io).nanoseconds, std.time.ns_per_ms));
    server.health.addWarning(server.io, server.gpa, .{ .at_ms = at_ms, .source = source, .message = message }) catch {
        log.err("out of memory while recording a warning", .{});
        return false;
    };
    return true;
}

fn addWarning(health: *Health, io: Io, gpa: Allocator, warning: Warning) Allocator.Error!void {
    var owned = warning;
    owned.message = try gpa.dupe(u8, warning.message);
    errdefer gpa.free(owned.message);
    health.mutex.lockUncancelable(io);
    defer health.mutex.unlock(io);
    try health.warnings.ensureTotalCapacity(gpa, max_warnings);
    if (health.warnings.items.len == max_warnings) gpa.free(health.warnings.orderedRemove(0).message);
    health.warnings.appendAssumeCapacity(owned);
}

/// Records a problem that holds until `clear`, without showing it
pub fn set(server: *Server, kind: Kind, root: ?[]const u8, message: []const u8) void {
    if (setQuiet(server, kind, root, message)) changed(server);
}

/// Records a problem without sending `healthChanged`; returns whether it changed
pub fn setQuiet(server: *Server, kind: Kind, root: ?[]const u8, message: []const u8) bool {
    return server.health.put(server.io, server.gpa, .{ .kind = kind, .root = root, .message = message }) catch {
        log.err("out of memory while recording a problem", .{});
        return false;
    };
}

/// Records a problem that holds until `clear`, and shows it to the user as a warning
pub fn report(server: *Server, kind: Kind, root: ?[]const u8, message: []const u8) void {
    const problem_changed = setQuiet(server, kind, root, message);
    const warning_recorded = recordWarningQuiet(server, kind.source(), message);
    if (problem_changed or warning_recorded) changed(server);
    server.sendWarningMessage(message);
}

/// The problem no longer holds
pub fn clear(server: *Server, kind: Kind, root: ?[]const u8) void {
    if (clearQuiet(server, kind, root)) changed(server);
}

/// Removes a problem without sending `healthChanged`; returns whether it was present
pub fn clearQuiet(server: *Server, kind: Kind, root: ?[]const u8) bool {
    return server.health.remove(server.io, server.gpa, kind, root);
}

/// Removes the problems of all projects (for example when build system integration is turned
/// off)
pub fn clearProjects(server: *Server) void {
    if (clearProjectsQuiet(server)) changed(server);
}

/// Removes the problems of all projects without sending `healthChanged`
pub fn clearProjectsQuiet(server: *Server) bool {
    const health = &server.health;
    var removed = false;
    {
        health.mutex.lockUncancelable(server.io);
        defer health.mutex.unlock(server.io);
        var i: usize = 0;
        while (i < health.problems.items.len) {
            if (health.problems.items[i].root != null) {
                freeProblem(server.gpa, health.problems.orderedRemove(i));
                removed = true;
            } else i += 1;
        }
    }
    return removed;
}

/// The project of `root` was removed: its problems go with it
pub fn clearProject(server: *Server, root: []const u8) void {
    if (clearProjectQuiet(server, root)) changed(server);
}

/// Removes the problems of the project of `root` without sending `healthChanged`
pub fn clearProjectQuiet(server: *Server, root: []const u8) bool {
    const health = &server.health;
    var removed = false;
    {
        health.mutex.lockUncancelable(server.io);
        defer health.mutex.unlock(server.io);
        var i: usize = 0;
        while (i < health.problems.items.len) {
            const p = health.problems.items[i];
            if (p.root != null and server.vfs.samePath(p.root.?, root)) {
                freeProblem(server.gpa, health.problems.orderedRemove(i));
                removed = true;
            } else i += 1;
        }
    }
    return removed;
}

/// Returns whether anything changed
fn put(health: *Health, io: Io, gpa: Allocator, problem: Problem) Allocator.Error!bool {
    health.mutex.lockUncancelable(io);
    defer health.mutex.unlock(io);
    const message = try gpa.dupe(u8, problem.message);
    errdefer gpa.free(message);
    if (health.find(problem.kind, problem.root)) |i| {
        const old = &health.problems.items[i];
        const differs = !std.mem.eql(u8, old.message, message);
        gpa.free(old.message);
        old.message = message;
        return differs;
    }
    const root = if (problem.root) |r| try gpa.dupe(u8, r) else null;
    errdefer if (root) |r| gpa.free(r);
    try health.problems.append(gpa, .{ .kind = problem.kind, .root = root, .message = message });
    return true;
}

fn remove(health: *Health, io: Io, gpa: Allocator, kind: Kind, root: ?[]const u8) bool {
    health.mutex.lockUncancelable(io);
    defer health.mutex.unlock(io);
    const i = health.find(kind, root) orelse return false;
    freeProblem(gpa, health.problems.orderedRemove(i));
    return true;
}

/// With `mutex` held
fn find(health: *const Health, kind: Kind, root: ?[]const u8) ?usize {
    for (health.problems.items, 0..) |p, i| {
        if (p.kind != kind or (p.root == null) != (root == null)) continue;
        if (root == null or std.mem.eql(u8, p.root.?, root.?)) return i;
    }
    return null;
}

/// Copies of the current problems and the recent warnings, allocated by `arena`
pub fn snapshot(health: *Health, io: Io, arena: Allocator) Allocator.Error!struct { problems: []Problem, warnings: []Warning } {
    health.mutex.lockUncancelable(io);
    defer health.mutex.unlock(io);
    const problems = try arena.dupe(Problem, health.problems.items);
    for (problems) |*p| {
        if (p.root) |r| p.root = try arena.dupe(u8, r);
        p.message = try arena.dupe(u8, p.message);
    }
    const warnings = try arena.dupe(Warning, health.warnings.items);
    for (warnings) |*w| w.message = try arena.dupe(u8, w.message);
    return .{ .problems = problems, .warnings = warnings };
}

test "a problem is replaced by a later one of its kind and project, and ends when cleared" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var health: Health = .{};
    defer health.deinit(gpa);
    try testing.expect(try health.put(io, gpa, .{ .kind = .project_failed, .root = "/a", .message = "one" }));
    try testing.expect(!try health.put(io, gpa, .{ .kind = .project_failed, .root = "/a", .message = "one" }));
    try testing.expect(try health.put(io, gpa, .{ .kind = .project_failed, .root = "/a", .message = "two" }));
    try testing.expect(try health.put(io, gpa, .{ .kind = .project_failed, .root = "/b", .message = "three" }));
    try testing.expect(try health.put(io, gpa, .{ .kind = .settings, .root = null, .message = "four" }));
    try testing.expectEqual(3, health.problems.items.len);
    try testing.expectEqualStrings("two", health.problems.items[0].message);
    try testing.expect(!health.remove(io, gpa, .settings, "/a"));
    try testing.expect(health.remove(io, gpa, .project_failed, "/a"));
    try testing.expectEqual(2, health.problems.items.len);
}

test "the warning history keeps the latest warnings" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var health: Health = .{};
    defer health.deinit(gpa);
    for (0..max_warnings + 2) |i| try health.addWarning(testing.io, gpa, .{ .at_ms = @intCast(i), .source = .project, .message = "w" });
    try testing.expectEqual(max_warnings, health.warnings.items.len);
    try testing.expectEqual(2, health.warnings.items[0].at_ms);
    try testing.expectEqual(max_warnings + 1, health.warnings.items[max_warnings - 1].at_ms);
}
