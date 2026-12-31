const std = @import("std");
const W = @import("workspace.zig").Workspace;
const project = @import("project.zig");
const kuna = @import("kuna.zig");
const notes = @import("notes.zig");
const review = @import("review.zig");
const groups = @import("groups.zig");
const matcher = @import("function_match.zig");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const max_rows = 50000;

pub const Change = enum { added, removed, modified };
pub const Row = struct {
    address: ?u64,
    previous: ?u64 = null,
    basis: ?matcher.Basis = null,
    target: ?kuna.Kind,
    category: []const u8,
    before: []const u8,
    after: []const u8,

    pub fn change(r: Row) Change {
        return if (r.before.len == 0) .added else if (r.after.len == 0) .removed else .modified;
    }

    fn less(_: void, lhs: Row, rhs: Row) bool {
        const l = lhs.address orelse 0;
        const r = rhs.address orelse 0;
        if (l != r) return l < r;
        return std.mem.lessThan(u8, lhs.category, rhs.category);
    }
};

const Overrides = std.AutoHashMapUnmanaged(u64, []const u8);
fn overrides(a: Allocator, pages: *const project.Cache) !Overrides {
    var result: Overrides = .empty;
    var iter = pages.ofKind(.pseudocode);
    while (iter.next()) |entry| {
        const req = entry.*.request;
        if (req.edits.len == 0) continue;
        var text: std.Io.Writer.Allocating = .init(a);
        for (req.edits, 0..) |edit, i| {
            if (i != 0) try text.writer.writeByte('\n');
            switch (edit.kind) {
                .prototype => try text.writer.print("签名  {s}", .{edit.value}),
                .split => try text.writer.print("拆分 · L{d}  {s} → {s}", .{ edit.line.? +| 1, edit.target, edit.value }),
                .merge => try text.writer.print("合并 · {s} → {s}", .{ edit.target, edit.value }),
                .name, .local_name, .type => try text.writer.print("{s} · {s} {s} → {s}", .{
                    if (edit.kind == .type) "类型" else "改名",
                    if (edit.parameter) "参数" else "局部变量",
                    edit.target,
                    edit.value,
                }),
            }
        }
        try result.put(a, req.address, text.written());
    }
    return result;
}

const Side = struct {
    functions: []const kuna.Function,
    notes: []const notes.Note,
    groups: groups.Saved,
    review: review.Saved,
    colors: @import("colors.zig").Saved,
    types: []const u8,
    edits: Overrides,
    code: matcher.Code,

    fn group(s: Side, idx: ?usize) []const u8 {
        if (idx == null or s.groups.members.len == 0) return "";
        const id = s.groups.members[idx.?];
        return if (id == 0) "" else s.groups.groups[id - 1].name;
    }

    fn progress(s: Side, idx: ?usize) []const u8 {
        if (idx == null or s.review.marks.len == 0) return "";
        const mark: review.Status = @fromBackingInt(@intCast(s.review.marks[idx.?] - '0'));
        return if (mark == .unreviewed) "" else mark.label();
    }
};

pub const Job = struct {
    db: *project.Job,
    current: Side,
    digest: ?kuna.Digest,
    same: ?bool = null,
    symbols: usize = 0,
    bytes: usize = 0,
    moved: usize = 0,
    rows: std.ArrayList(Row) = .empty,
    counts: std.EnumArray(Change, usize) = .initFill(0),
    total: usize = 0,
    task: ?std.Io.Future(anyerror!void) = null,
    done: std.atomic.Value(bool) = .init(false),

    pub fn start(w: *W, path: []const u8) !*Job {
        const gpa = w.engine.gpa;
        const db = try gpa.create(project.Job);
        db.* = .{ .arena = .init(gpa), .path = path, .io = w.engine.io, .mode = .load };
        errdefer db.destroy();
        const a = db.arena.allocator();
        db.path = try a.dupe(u8, path);
        const job = try a.create(Job);
        // 函数索引在工作区关闭前保持有效，其余可编辑项取快照。
        job.* = .{
            .db = db,
            .digest = w.inventory.?.digest,
            .current = .{
                .functions = w.functions(),
                .notes = try w.book.snapshot(a),
                .groups = try w.groups.save(a),
                .review = try w.review.save(a),
                .colors = try (try w.colors.save(a)).describe(a),
                .types = try a.dupe(u8, w.types.text),
                .edits = try overrides(a, &w.pages),
                .code = try matcher.snapshot(a, &w.pages),
            },
        };
        job.task = try db.io.concurrent(run, .{job});
        return job;
    }

    pub fn finish(job: *Job) !void {
        if (job.task) |*task| {
            defer job.task = null;
            try task.await(job.db.io);
        }
    }

    pub fn destroy(job: *Job) void {
        job.finish() catch {};
        job.db.destroy();
    }

    const Location = struct { previous: ?u64 = null, current: ?u64 = null, basis: ?matcher.Basis = null };

    fn add(job: *Job, loc: Location, kind: ?kuna.Kind, category: []const u8, old: []const u8, new: []const u8) !void {
        if (eql(u8, old, new)) return;
        const row: Row = .{ .address = loc.current orelse loc.previous, .previous = loc.previous, .basis = loc.basis, .target = if (loc.current != null) kind else null, .category = category, .before = old, .after = new };
        if (job.record(row.change())) try job.rows.append(job.db.arena.allocator(), row);
    }

    fn record(job: *Job, change: Change) bool {
        job.counts.getPtr(change).* += 1;
        job.total += 1;
        return job.total <= max_rows;
    }

    fn describe(a: Allocator, f: ?kuna.Function) ![]const u8 {
        const func = f orelse return "";
        return std.fmt.allocPrint(a, "{s} · {d} B", .{ func.name, func.size });
    }

    fn run(job: *Job) anyerror!void {
        defer job.done.store(true, .release);
        try job.db.readDatabase(false);
        const a = job.db.arena.allocator();
        const result = &job.db.result;
        const session = result.session;
        const old: Side = .{
            .functions = result.inventory.?.functions,
            .notes = session.annotations,
            .groups = session.groups,
            .review = session.review,
            .colors = try session.colors.describe(a),
            .types = session.declarations,
            .edits = try overrides(a, &result.cache),
            .code = try matcher.snapshot(a, &result.cache),
        };
        const new = job.current;
        if (session.digest != null and job.digest != null) job.same = eql(u8, &session.digest.?, &job.digest.?);
        var scratch = std.heap.ArenaAllocator.init(job.db.arena.child_allocator);
        defer scratch.deinit();
        const temp = scratch.allocator();
        const matches = try matcher.compare(temp, old.functions, new.functions, old.code, new.code, job.same == true);
        result.cache.clear(job.db.arena.child_allocator);
        job.symbols = matches.symbols;
        job.bytes = matches.bytes;
        job.moved = matches.moved;
        try job.add(.{}, null, "本地类型", old.types, new.types);
        try job.compareNotes(temp, matches, old, new);
        var it = old.edits.iterator();
        while (it.next()) |item| {
            const addr = item.key_ptr.*;
            const loc = job.translate(matches, addr, addr, false);
            const updated = if (loc.current) |dest| new.edits.get(dest) else null;
            try job.add(loc, .pseudocode, "伪代码修改", item.value_ptr.*, updated orelse "");
            if (updated != null) _ = job.current.edits.remove(loc.current.?);
        }
        it = job.current.edits.iterator();
        while (it.next()) |item| try job.add(.{ .current = item.key_ptr.* }, .pseudocode, "伪代码修改", "", item.value_ptr.*);
        for (matches.pairs, 0..) |pair, i| try job.compareFunction(old, i, if (pair) |p| p.index else null, if (pair) |p| p.basis else null);
        for (matches.used, 0..) |used, j| if (!used) try job.compareFunction(old, null, j, null);
        std.mem.sort(Row, job.rows.items, {}, Row.less);
    }

    // 入口可按符号对齐，函数内部还需验证全部指令字节。
    fn translate(job: *const Job, matches: matcher.Alignment, owner: u64, addr: u64, data: bool) Location {
        if (job.same == true) return .{ .previous = addr, .current = addr, .basis = .address };
        const unknown: Location = .{ .previous = addr };
        if (data or addr < owner) return unknown;
        const pair = matches.match(owner) orelse return unknown;
        const f = job.current.functions[pair.index];
        const offset = addr - owner;
        if (offset != 0 and (!pair.identical or offset >= f.size)) return unknown;
        const current = std.math.add(u64, f.address, offset) catch return unknown;
        return .{ .previous = addr, .current = current, .basis = if (offset == 0) pair.basis else .bytes };
    }

    fn compareNotes(job: *Job, a: Allocator, matches: matcher.Alignment, old: Side, new: Side) !void {
        var pending: std.AutoHashMapUnmanaged(u64, usize) = .empty;
        for (new.notes, 0..) |note, i| try pending.put(a, note.address, i);
        for (old.notes) |note| {
            var loc = job.translate(matches, note.owner, note.address, note.data);
            var other: ?notes.Note = null;
            if (loc.current) |addr| {
                if (pending.get(addr)) |idx| {
                    const candidate = new.notes[idx];
                    if (job.same == true or (!candidate.data and candidate.owner == addr - (note.address - note.owner))) {
                        other = candidate;
                        _ = pending.remove(addr);
                    } else loc = .{ .previous = note.address };
                }
            }
            try job.annotation(loc, note, other);
        }
        for (new.notes) |note| if (pending.contains(note.address)) try job.annotation(.{ .current = note.address }, null, note);
    }

    fn annotation(job: *Job, loc: Location, before: ?notes.Note, after: ?notes.Note) !void {
        const empty: notes.Note = .{ .owner = 0, .address = 0 };
        const lhs = before orelse empty;
        const rhs = after orelse empty;
        const target: kuna.Kind = if ((after orelse lhs).data) .hex else .assembly;
        try job.add(loc, target, "别名", lhs.alias, rhs.alias);
        try job.add(loc, target, "注释", lhs.comment, rhs.comment);
        try job.add(loc, target, "书签", if (lhs.marked) "已标记" else "", if (rhs.marked) "已标记" else "");
        try job.add(loc, target, "书签标签", lhs.label, rhs.label);
    }

    fn compareFunction(job: *Job, old: Side, i: ?usize, j: ?usize, basis: ?matcher.Basis) !void {
        const new = job.current;
        const x = if (i) |idx| old.functions[idx] else null;
        const y = if (j) |idx| new.functions[idx] else null;
        const loc: Location = .{ .previous = if (x) |f| f.address else null, .current = if (y) |f| f.address else null, .basis = basis };
        const moved = x != null and y != null and loc.previous != loc.current;
        if (moved or x == null or y == null or x.?.size != y.?.size or !eql(u8, x.?.name, y.?.name)) {
            if (job.record(if (x == null) .added else if (y == null) .removed else .modified)) {
                const a = job.db.arena.allocator();
                try job.rows.append(a, .{ .address = loc.current orelse loc.previous, .previous = loc.previous, .basis = basis, .target = if (y != null) .assembly else null, .category = if (moved) "函数移位" else "函数", .before = try describe(a, x), .after = try describe(a, y) });
            }
        }
        try job.add(loc, .assembly, "分组", old.group(i), new.group(j));
        try job.add(loc, .assembly, "进度", old.progress(i), new.progress(j));
        try job.add(loc, .assembly, "颜色标签", old.colors.forFunction(i), new.colors.forFunction(j));
    }
};
