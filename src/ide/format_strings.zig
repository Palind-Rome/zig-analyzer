//! Format strings: the string literals whose value becomes the format string of
//! `std.Io.Writer.print`, where the compiler parses placeholders (`{d}`) and doubled braces.
//!
//! A format parameter is the comptime parameter of `std.Io.Writer.print`, or a comptime parameter
//! that a function passes to a format parameter of the function it calls, by itself or as an
//! operand of `++`, directly or through local constants (`const line = fmt ++ "\n";`)
//! (`std.debug.print`, `std.log.info`, `std.fmt.allocPrint`, and wrappers written
//! the same way). A string literal is a format string when it is such an argument at a call:
//! the literal itself, or an operand of `++`. A string that reaches a call only through a
//! declaration (`const f = "{d}"; print(f, ...)`) is not marked.
//!
//! The result depends on the compilation: `std.options.logFn` comes from the root module, and a
//! shared file can resolve its imports differently in each compilation. A call is analyzed in the
//! compilation of the file that makes it.

const std = @import("std");
const engine = @import("../db/engine.zig");
const database = @import("../database.zig");
const resolve = @import("../names/resolve.zig");
const Resolver = resolve.Resolver;
const Body = @import("../hir/Body.zig");
const context = @import("context.zig");
const queries = @import("../sema/queries.zig");
const FileId = @import("../base/Vfs.zig").FileId;
const Index = @import("../sema/InternPool.zig").Index;

/// Bit `i`: parameter `i` of the function is a format parameter (only the first 32 parameters,
/// as with the parameter bits of function types)
pub const Params = struct {
    pub const kind: engine.Kind = .derived;
    pub const Key = struct {
        owner: database.hir.OwnerKey,
        /// The compilation the function is analyzed in, as `queries.rootInst` gives it: null for
        /// the compilation of its own file
        inst: ?Index = null,
    };
    pub const Value = u32;
    /// Within a cycle of mutually calling functions, a read of a function in the cycle only adds
    /// the parameters it forwards to
    pub const fixpoint = true;

    pub fn compute(ctx: *database.Db.Ctx, key: Key) engine.Error!Value {
        var scratch: std.heap.ArenaAllocator = .init(ctx.db.gpa);
        defer scratch.deinit();
        var r: Resolver = .{ .ctx = ctx, .arena = scratch.allocator() };
        const scope = try queries.enterContext(&r, key.owner.file, key.inst);
        defer scope.leave();
        return formatParams(&r, key.owner, key.inst);
    }

    pub fn cycleFallback(_: Key) Value {
        return 0;
    }

    pub fn depthFallback(_: Key) Value {
        return 0;
    }
};

fn bit(i: usize) u32 {
    return if (i < 32) @as(u32, 1) << @intCast(i) else 0;
}

fn formatParams(r: *Resolver, key: database.hir.OwnerKey, inst: ?Index) resolve.Error!u32 {
    const tree = try r.itemTree(key.file);
    const index = tree.itemOf(key.item) orelse return 0;
    if (tree.items[index].kind != .@"fn") return 0;
    const body = try r.ctx.get(database.hir.ItemBody, key);
    var comptime_params: u32 = 0;
    for (body.params, 0..) |p, i| if (body.binding(p).is_comptime) {
        comptime_params |= bit(i);
    };
    if (comptime_params == 0) return 0;
    if (try isWriterPrint(r, key)) return comptime_params;
    // The arguments that consist of comptime parameters. The function an argument is passed to is
    // resolved only while one of its parameters is not known to be a format parameter yet.
    const Target = struct { callee: Params.Key, param: usize };
    const Forward = struct { params: u32, callee_e: Body.ExprId, arg: usize, target: ??Target = null };
    var forwards: std.ArrayList(Forward) = .empty;
    var locals: std.AutoHashMapUnmanaged(Body.BindingId, u32) = .empty;
    for (body.exprs) |expr| {
        const call = switch (expr) {
            .call => |c| c,
            else => continue,
        };
        for (call.args, 0..) |arg, j| {
            const forwarded = try forwardedParams(r, key.file, index, body, arg, &locals) & comptime_params;
            if (forwarded != 0) try forwards.append(r.arena, .{ .params = forwarded, .callee_e = call.callee, .arg = j });
        }
    }
    if (forwards.items.len == 0) return 0;
    const at = try memberAt(r, key, index, body, inst) orelse return 0;
    // A function that calls itself can pass its parameters on in another order (`f(b, a)`), which
    // one computation does not finish: its own calls read the parameters found so far until
    // nothing changes
    const self: Params.Key = .{ .owner = key, .inst = inst };
    var found: u32 = 0;
    while (true) {
        const before = found;
        for (forwards.items) |*f| {
            if (f.params & ~found == 0) continue;
            if (f.target == null) f.target = if (try calledFunction(r, at, f.callee_e)) |t| .{
                .callee = .{ .owner = t.key, .inst = try queries.rootInst(r, t.key.file, inst) },
                .param = f.arg + @intFromBool(t.bound),
            } else @as(?Target, null);
            const target = f.target.? orelse continue;
            const params = if (std.meta.eql(target.callee, self)) found else try r.ctx.get(Params, target.callee);
            if (params & bit(target.param) != 0) found |= f.params;
        }
        if (found == before) return found;
    }
}

/// The parameters of the function (member `item`) that the argument `e` consists of: a parameter
/// name, operands of `++`, or the initializer of a local constant. `locals` holds the result of
/// each local constant already followed, as a chain of constants can mention each other many
/// times (`const b = a ++ a;`).
fn forwardedParams(r: *Resolver, file: FileId, item: u32, body: *const Body, e: Body.ExprId, locals: *std.AutoHashMapUnmanaged(Body.BindingId, u32)) resolve.Error!u32 {
    switch (body.expr(e)) {
        .name_ref => |name| {
            const def = try r.resolveName(file, item, body, body.expr_scopes[@backingInt(e)], name) orelse return 0;
            const local = switch (def) {
                .local => |l| l,
                else => return 0,
            };
            if (local.file != file or local.item != item) return 0;
            for (body.params, 0..) |p, i| if (p == local.binding) return bit(i);
            const binding = body.binding(local.binding);
            if (binding.kind != .local_const) return 0;
            const init = binding.init orelse return 0;
            const gop = try locals.getOrPut(r.arena, local.binding);
            if (gop.found_existing) return gop.value_ptr.*;
            // A constant's initializer comes before it, so a chain of initializers ends
            gop.value_ptr.* = 0;
            const params = try forwardedParams(r, file, item, body, init, locals);
            try locals.put(r.arena, local.binding, params);
            return params;
        },
        .binary => |bin| {
            if (bin.op != .plus_plus) return 0;
            return try forwardedParams(r, file, item, body, bin.lhs, locals) | try forwardedParams(r, file, item, body, bin.rhs, locals);
        },
        else => return 0,
    }
}

fn memberAt(r: *Resolver, key: database.hir.OwnerKey, item: u32, body: *const Body, inst: ?Index) resolve.Error!?context.At {
    const node = (try r.ctx.get(database.syntax.FileAstIdMap, key.file)).get(key.item) orelse return null;
    return .{
        .file = key.file,
        .item = item,
        .node = node,
        .owner = key,
        .body = body,
        .res = try r.ctx.get(database.sema.Infer, .{ .owner = key, .mode = .full, .inst = inst }),
        .rel = 0,
        .ip = r.ctx.db.env.ip,
    };
}

/// `key` is `print` of `std.Io.Writer` in the standard library of the current compilation
fn isWriterPrint(r: *Resolver, key: database.hir.OwnerKey) resolve.Error!bool {
    const std_root = try r.ctx.get(database.ModuleGraph.StdRoot, r.context) orelse return false;
    var ns: resolve.Namespace = .{ .file = std_root, .container = 0 };
    for ([_][]const u8{ "Io", "Writer" }) |name| {
        const def = try r.memberDef(ns, ns.file, name) orelse return false;
        const t = (try queries.defType(r, def, null, null)).asType() orelse return false;
        ns = try queries.namespaceOfType(r, t) orelse return false;
    }
    if (ns.file != key.file) return false;
    const def = try r.memberDef(ns, ns.file, "print") orelse return false;
    return switch (def) {
        .item => |it| std.meta.eql(try r.ownerKey(it.file, it.item), key),
        else => false,
    };
}

/// The string literals in the argument `e`: the literal itself, or operands of `++`
pub fn literals(body: *const Body, e: Body.ExprId, out: *std.ArrayList(Body.ExprId), gpa: std.mem.Allocator) std.mem.Allocator.Error!void {
    switch (body.expr(e)) {
        .literal => |text| if (text.len > 0 and (text[0] == '"' or text[0] == '\\')) try out.append(gpa, e),
        .binary => |bin| if (bin.op == .plus_plus) {
            try literals(body, bin.lhs, out, gpa);
            try literals(body, bin.rhs, out, gpa);
        },
        else => {},
    }
}

/// The format parameters among the arguments of a call to `callee_e` in the member of `a`: bit
/// `j` is argument `j`
pub fn formatArgs(r: *Resolver, a: context.At, callee_e: Body.ExprId) resolve.Error!u32 {
    const target = try calledFunction(r, a, callee_e) orelse return 0;
    // The callee runs in the compilation of the caller's file
    const c = try queries.contextOf(r, a.file, null);
    const inst: ?Index = if (c == null or try r.fileContext(target.key.file) == c) null else try r.ctx.db.env.ip.get(.{ .context = c.? });
    const params = try r.ctx.get(Params, .{ .owner = target.key, .inst = inst });
    return if (target.bound) params >> 1 else params;
}

/// The function declaration that a call to `callee_e` (in the member of `a`) calls, and whether
/// the call binds the receiver to the first parameter. A function-typed field
/// (`std.options.logFn(...)`) calls the function of its inferred value (see `context.callee`).
fn calledFunction(r: *Resolver, a: context.At, callee_e: Body.ExprId) resolve.Error!?struct { key: database.hir.OwnerKey, bound: bool } {
    const target = try context.callee(r, a, callee_e) orelse return null;
    return switch (target.def) {
        .item => |it| if ((try r.itemTree(it.file)).items[it.item].kind == .@"fn") .{ .key = try r.ownerKey(it.file, it.item), .bound = target.bound } else null,
        else => null,
    };
}
