const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const support = @import("test_support.zig");
const db = @import("database.zig");
const project = @import("project.zig");
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const a = std.testing.allocator;
const io = std.testing.io;
const sample = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";
const cold = project.Key{ .kind = .pseudocode, .address = 0x102c };
const graph = project.Key{ .kind = .graph, .address = 0x102c };

test "KDB 按需读取 · 离线覆盖和另存为保留未访问页，跨页查询只加载对应类型" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "test.so", io, .{});
    const path = try tmp.dir.realPathFileAlloc(io, "test.so", scratch);
    const first = try std.mem.concat(scratch, u8, &.{ path, ".kdb" });
    const second = try std.mem.concat(scratch, u8, &.{ path, ".copy.kdb" });
    var state = State.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 390, .height = 680, .scale = 1 });
    defer t.deinit();
    w.open(path);
    try support.finish(&state, &t);
    w.openAt(cold.address, cold.kind);
    try support.finish(&state, &t);
    const code = try scratch.dupe(u8, w.page().?.code);
    try expect(std.mem.find(u8, code, "wide_zero") != null);
    w.switchTo(.graph);
    try support.finish(&state, &t);
    const start = w.page().?.blocks[0].start;
    w.openAt(0x1000, .assembly);
    try support.finish(&state, &t);
    w.save(first);
    try support.finish(&state, &t);
    try tmp.dir.deleteFile(io, "test.so");
    w.open(first);
    try support.finish(&state, &t);
    try expect(w.offline and w.pages.contains(cold) and w.pages.contains(graph));
    const store = w.pages.store.?;
    const pending = store.remaining;
    try expect(pending >= 2 and store.bytes > code.len);
    try expect(t.shortcut(.{ .key = 'a', .ctrl = true, .shift = true }));
    t.settle(0.12);
    try expect(t.hasText("KDB 缓存"));
    t.key(.escape);
    t.settle(0.1);
    w.bookmark();
    w.save(first);
    try support.finish(&state, &t);
    w.save(second);
    try support.finish(&state, &t);
    try expect(w.saved and store.remaining == pending);
    try expect(w.pages.resident(cold) == null and w.pages.resident(graph) == null);
    var pages = w.pages.ofKind(.pseudocode);
    var found = false;
    while (pages.next()) |slot| {
        if (slot.*.request.address == cold.address) {
            try equal(code, slot.*.code);
            found = true;
        }
    }
    try expect(found and w.pages.resident(graph) == null);
    w.open(second);
    try support.finish(&state, &t);
    try expect(w.offline and w.note().marked and w.pages.resident(cold) == null);
    w.openAt(cold.address, cold.kind);
    try support.finish(&state, &t);
    try equal(code, w.page().?.code);
    const page = w.page().?;
    w.switchTo(.graph);
    try support.finish(&state, &t);
    try expect(w.page().?.blocks[0].start == start and page == w.pages.get(cold).?);
}

test "KDB 按需读取 · 损坏页只在访问时报告，禁止无声覆盖" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", scratch);
    const path = try std.fs.path.join(scratch, &.{ root, "broken.kdb" });
    var state = State.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    w.open(sample);
    try support.finish(&state, &t);
    w.save(path);
    try support.finish(&state, &t);
    var data = try db.load(scratch, path);
    const extra = db.Entry{ .kind = "hex", .address = 0xffff_ffff_ffff_ff00, .payload = "{broken" };
    data.entries = try std.mem.concat(scratch, db.Entry, &.{ data.entries, &.{extra} });
    try db.save(scratch, path, data);
    w.open(path);
    try support.finish(&state, &t);
    const key = project.Key{ .kind = .hex, .address = extra.address };
    try expect(w.pages.contains(key) and w.pages.resident(key) == null);
    try expect(w.pages.get(key) == null and !w.pages.contains(key));
    try expect(w.pages.get(key) == null and w.pages.store.?.broken == 1);
    t.settle(0.15);
    try expect(std.mem.find(u8, w.error_message.text(), "读取失败") != null);
    w.save(path);
    try expect(w.database == null and w.page() != null);
    const unchanged = try db.load(scratch, path);
    try equal(extra.payload, unchanged.entries[unchanged.entries.len - 1].payload);
}

test "KDB 按需读取 · 复制前核对行身份并保留原库" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", scratch);
    const path = try std.fs.path.join(scratch, &.{ root, "rows.kdb" });
    try db.save(scratch, path, .{ .path = sample, .session = "{}", .entries = &.{
        .{ .kind = "hex", .address = 1, .payload = "aaa" },
        .{ .kind = "hex", .address = 2, .payload = "bbb" },
    } });
    var data = try db.directory(scratch, path, null);
    defer data.source.?.close();
    var wrong = data.entries[0];
    wrong.ref = data.entries[1].ref;
    data.entries = &.{wrong};
    try std.testing.expectError(error.DatabaseChanged, db.save(scratch, path, data));
    const saved = try db.load(scratch, path);
    try equal("aaa", saved.entries[0].payload);
    try equal("bbb", saved.entries[1].payload);
}

const views = @import("view_cache.zig");
const spill_mod = @import("page_spill.zig");

test "临时缓存失败保留页并可重新排队" {
    var state: spill_mod.State = .{ .failure = error.DatabaseIo, .failed_key = .{ .kind = .pseudocode, .address = 0x1000 } };
    defer state.deinit(a);
    state.retry(a);
    try expect(state.failure == null and state.failed_key == null and state.queue.items.len == 1);
}

const source_key = project.Key{ .kind = .pseudocode, .address = 0x1000 };

fn byteKey(i: usize) project.Key {
    return .{ .kind = .hex, .address = 0x800000 + i * 0x100000 };
}

test "KDB 按需读取 · 超出预算先回收最久未读页，保留借用和活动页，离线重读与预算往返" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "pressure.so", io, .{});
    const bin = try tmp.dir.realPathFileAlloc(io, "pressure.so", scratch);
    const path = try std.mem.concat(scratch, u8, &.{ bin, ".kdb" });
    var app = State.init(a, io);
    defer app.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, app.content(), .{ .width = 390, .height = 680, .scale = 1 });
    defer t.deinit();
    const w = &app.workspace;
    w.open(bin);
    try support.finish(&app, &t);
    w.openAt(source_key.address, source_key.kind);
    try support.finish(&app, &t);
    w.save(path);
    try support.finish(&app, &t);
    var data = try db.load(scratch, path);
    const hex = try scratch.alloc(u8, 1024 * 1024);
    @memset(hex, 'a');
    const payload = try std.json.Stringify.valueAlloc(scratch, .{ .start = byteKey(0).address, .hex = hex }, .{});
    var extra: [17]db.Entry = undefined;
    for (&extra, 0..) |*e, i| e.* = .{ .kind = "hex", .address = byteKey(i).address, .payload = payload };
    data.entries = try std.mem.concat(scratch, db.Entry, &.{ data.entries, &extra });
    try db.save(scratch, path, data);
    try tmp.dir.deleteFile(io, "pressure.so");
    w.open(path);
    try support.finish(&app, &t);
    try expect(w.offline and w.pages.budget_mib == 128);
    const source = w.page().?;
    const store = w.pages.store.?;
    const before = store.bytes;
    for (0..extra.len) |i| _ = w.pages.get(byteKey(i)).?;
    const kept = w.pages.get(byteKey(1)).?;
    const gen = w.pages.get(byteKey(0)).?.generation;
    const loan = w.pages.get(byteKey(2)).?;
    loan.retain();
    defer loan.destroy();
    const recent = w.pages.get(byteKey(3)).?;
    const newest = w.pages.get(byteKey(0)).?;
    try expect(t.shortcut(.{ .key = 'a', .ctrl = true, .shift = true }));
    t.settle(0.1);
    try support.clickTop(&t, "16");
    try expect(w.pages.budget_mib == 16 and store.memory <= 16 * 1024 * 1024);
    try expect(w.pages.resident(byteKey(4)) == null and w.pages.resident(byteKey(0)) == newest);
    try expect(w.pages.resident(byteKey(3)) == recent and w.pages.resident(byteKey(1)) == kept);
    try support.clickTop(&t, "回收闲置页");
    try expect(w.pages.resident(byteKey(0)) == null and w.pages.resident(byteKey(2)) == loan);
    try expect(w.page() == source and store.bytes == before - payload.len);
    const restored = w.pages.get(byteKey(0)).?;
    try expect(restored.generation != gen);
    try equal(hex, restored.hex);
    t.key(.escape);
    t.settle(0.12);
    w.save(path);
    store.flush = true;
    views.trim(w);
    try expect(store.flush and w.pages.resident(byteKey(0)) == restored);
    try support.finish(&app, &t);
    try expect(!store.flush and w.pages.resident(byteKey(0)) == null);
    w.open(path);
    try support.finish(&app, &t);
    try expect(w.offline and w.pages.budget_mib == 16);
    try equal(hex, w.pages.get(byteKey(4)).?.hex);
}

test "KDB 按需读取 · 回收跳过编辑替换页和非活动标签，撤销后重开仍可重做" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const path = try std.fs.path.join(a, &.{ dir, "undo.kdb" });
    defer a.free(path);
    var app = State.init(a, io);
    defer app.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, app.content(), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &app.workspace;
    w.open(sample);
    try support.finish(&app, &t);
    w.openAt(0x1000, .pseudocode);
    try support.finish(&app, &t);
    w.save(path);
    try support.finish(&app, &t);
    w.open(path);
    try support.finish(&app, &t);
    const original = try a.dupe(u8, w.page().?.code);
    defer a.free(original);
    w.recompile(&.{.{ .kind = .name, .target = "status", .value = "exit_status" }});
    try support.finish(&app, &t);
    const changed = w.page().?;
    try expect(std.mem.find(u8, changed.code, "exit_status") != null);
    w.switchTo(.assembly);
    try support.finish(&app, &t);
    const other = w.page().?;
    w.tabs.add(w);
    w.openAt(0x102c, .assembly);
    try support.finish(&app, &t);
    const key = project.Key{ .kind = .assembly, .address = 0x1000 };
    w.pages.store.?.flush = true;
    views.trim(w);
    try expect(w.pages.resident(key) == other);
    w.tabs.activate(w, 0);
    w.openAt(0x102c, .assembly);
    try support.finish(&app, &t);
    w.pages.store.?.flush = true;
    views.trim(w);
    try expect(w.pages.resident(key) == null and w.pages.resident(source_key) == changed);
    try expect(t.shortcut(.{ .key = 'z', .ctrl = true }));
    try support.finish(&app, &t);
    try equal(original, w.pages.get(source_key).?.code);
    w.save(path);
    try support.finish(&app, &t);
    w.open(path);
    try support.finish(&app, &t);
    w.pages.store.?.flush = true;
    views.trim(w);
    try expect(t.shortcut(.{ .key = 'z', .ctrl = true, .shift = true }));
    try support.finish(&app, &t);
    try expect(std.mem.find(u8, w.pages.get(source_key).?.code, "exit_status") != null);
}

fn finishSpill(app: *State, t: *ui.Tester) !void {
    const spill = &app.workspace.pages.store.?.spill;
    for (0..500) |_| {
        if (spill.failure) |err| return err;
        if (spill.job == null and spill.queue.items.len == 0) return;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        t.frame();
    }
    return error.SpillTimeout;
}

test "KDB 增量保存 · 新分析临时回收、原文件离线、首次完整发布及同库复用" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    try std.Io.Dir.cwd().copyFile(sample, tmp.dir, "fresh.so", io, .{});
    const bin = try tmp.dir.realPathFileAlloc(io, "fresh.so", alloc);
    const path = try std.mem.concat(alloc, u8, &.{ bin, ".kdb" });
    const copy = try std.mem.concat(alloc, u8, &.{ bin, ".copy.kdb" });
    var app = State.init(a, io);
    defer app.deinit();
    const w = &app.workspace;
    var t: ui.Tester = undefined;
    try t.init(a, app.content(), .{ .width = 390, .height = 680, .scale = 1 });
    defer t.deinit();
    w.open(bin);
    try support.finish(&app, &t);
    w.openAt(cold.address, .pseudocode);
    try support.finish(&app, &t);
    const original = try alloc.dupe(u8, w.page().?.code);
    const old = w.page().?.generation;
    w.openAt(0x1000, .assembly);
    try support.finish(&app, &t);
    try finishSpill(&app, &t);
    const store = w.pages.store.?;
    try expect(store.source == null and store.spill.count > 0);
    try tmp.dir.deleteFile(io, "fresh.so");
    w.offline = true;
    w.openDialog(.tasks);
    t.settle(0.15);
    try expect(t.containsText("临时 "));
    try support.clickTop(&t, "回收闲置页");
    try expect(w.pages.resident(cold) == null);
    t.key(.escape);
    t.settle(0.1);
    const restored = w.pages.get(cold).?;
    try expect(restored.generation != old);
    try equal(original, restored.code);
    t.settle(0.15);
    store.flush = true;
    views.trim(w);
    try expect(w.pages.resident(cold) == null);
    w.save(path);
    try support.finish(&app, &t);
    try expect(store.source != null and store.spill.source == null and store.last_reused == null);
    const count = w.pages.count();
    w.bookmark();
    w.save(path);
    try support.finish(&app, &t);
    try expect(store.last_reused.? == count + 1 and w.pages.resident(cold) == null);
    try equal(original, w.pages.get(cold).?.code);
    w.save(copy);
    try support.finish(&app, &t);
    try expect(store.last_reused == null);
    try tmp.dir.deleteFile(io, "fresh.so.kdb");
    w.open(copy);
    try support.finish(&app, &t);
    try expect(w.offline and w.note().marked);
    try equal(original, w.pages.get(cold).?.code);
}

test "KDB 增量保存 · 删除旧行、拒绝外部替换、另存保留工作区" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", scratch);
    const path = try std.fs.path.join(scratch, &.{ dir, "active.kdb" });
    const copy = try std.fs.path.join(scratch, &.{ dir, "copy.kdb" });
    var app = State.init(a, io);
    defer app.deinit();
    const w = &app.workspace;
    var t: ui.Tester = undefined;
    try t.init(a, app.content(), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    w.open(sample);
    try support.finish(&app, &t);
    w.openAt(0x102c, .graph);
    try support.finish(&app, &t);
    w.openAt(0x1000, .assembly);
    try support.finish(&app, &t);
    w.save(path);
    try support.finish(&app, &t);
    w.pages.fetchRemove(graph).?.value.destroy();
    w.save(path);
    try support.finish(&app, &t);
    const current = try db.load(scratch, path);
    for (current.entries) |entry| try expect(entry.address != graph.address or !std.mem.eql(u8, entry.kind, "graph"));
    try db.save(scratch, path, .{ .path = sample, .session = "external", .entries = &.{} });
    w.bookmark();
    w.save(path);
    try support.waitForJobs(&app, &t);
    try expect(w.book.dirty and t.containsText("DatabaseChanged"));
    try equal("external", (try db.load(scratch, path)).session);
    w.save(copy);
    try support.finish(&app, &t);
    w.open(copy);
    try support.finish(&app, &t);
    try expect(w.note().marked and !w.pages.contains(graph));
}

test "KDB 增量保存 · 迟到的临时写入不能替换新页" {
    const kuna = @import("kuna.zig");
    var app = State.init(a, io);
    defer app.deinit();
    const w = &app.workspace;
    var t: ui.Tester = undefined;
    try t.init(a, app.content(), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    w.open(sample);
    try support.finish(&app, &t);
    try finishSpill(&app, &t);
    const key = byteKey(1);
    const req = kuna.Request{ .kind = key.kind, .address = key.address, .path = sample };
    const before = try kuna.Snapshot.restore(a, req,
        \\{"start":9437184,"hex":"aabb"}
    );
    try w.pages.put(a, key, before);
    const store = w.pages.store.?;
    store.spill.tick(w, &t.ctx);
    try expect(store.spill.job != null);
    const after = try kuna.Snapshot.restore(a, req,
        \\{"start":9437184,"hex":"ccdd"}
    );
    w.pages.getPtr(key).?.* = after;
    before.destroy();
    try finishSpill(&app, &t);
    store.flush = true;
    views.trim(w);
    try equal("ccdd", w.pages.get(key).?.hex);
}
