const std = @import("std");
const ui = @import("nanoui").ui;
const kuna = @import("kuna.zig");
const State = @import("app.zig").State;
const browser = @import("vtables.zig");
const finish = @import("test_support.zig").finish;
const a = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const obj =
    \\{"format":"Elf","arch":"X86_64","imports":[],"exports":[],"sections":[],"symbols":[],"vtables":[
    \\ {"name":"ui::Canvas","address":8192,"offset":0,"abi":"Itanium","rtti":12288,"slots":[
    \\  {"address":8192,"target":4096,"name":"paint()"},
    \\  {"address":8200,"target":null,"name":"__cxa_pure_virtual"}]},
    \\ {"name":"ui::Canvas","address":8232,"offset":-8,"abi":"Itanium","rtti":12288,"slots":[
    \\  {"address":8232,"target":4128,"name":"resize()"},
    \\  {"address":8240,"target":4096,"name":"paint()"}]}]}
;
const req: kuna.Request = .{ .path = "canvas.so", .kind = .object };

fn launch(state: *State, t: *ui.Tester, width: u16) !void {
    try launchWith(state, t, width, obj);
}

fn launchWith(state: *State, t: *ui.Tester, width: u16, data: []const u8) !void {
    const w = &state.workspace;
    w.inventory = try kuna.Snapshot.restore(a, .{ .path = req.path, .kind = .functions },
        \\{"functions":[{"name":"paint","address":4096,"size":8},{"name":"resize","address":4128,"size":12}]}
    );
    try w.pages.put(a, .{ .kind = .object, .address = 0 }, try kuna.Snapshot.restore(a, req, data));
    try w.pages.put(a, .{ .kind = .references, .address = 8192 }, try kuna.Snapshot.restore(a, .{ .path = req.path, .kind = .references, .address = 8192 }, "{\"xrefs\":[]}"));
    w.offline = true;
    w.auto.paused = true;
    w.navigate(.{ .kind = .object, .address = 0 });
    try t.init(a, .init(state, State.view), .{ .width = width, .height = 680, .scale = 1 });
    errdefer t.deinit();
    t.settle(0.2);
    try expect(t.shortcut(.{ .key = ui.Shortcut.f(8), .shift = true }));
    t.settle(0.25);
    try expect(w.dialog == .vtables and t.hasText("C++ 虚函数表"));
}

test "C++ 虚表 · 序列化、共享实现、次表和旧库" {
    const snap = try kuna.Snapshot.restore(a, req, obj);
    defer snap.destroy();
    const bytes = try snap.encode(a);
    defer a.free(bytes);
    const p = try kuna.Snapshot.restore(a, req, bytes);
    defer p.destroy();
    try expect(browser.locate(p, 4096).?.table == 0 and browser.locate(p, 4096).?.count == 2);
    try expect(browser.locate(p, 8240).?.slot == 1 and browser.locate(p, 8240).?.table == 1);
    try expect(browser.locate(p, 8191) == null and browser.locate(p, 8193) == null);
    try expect(p.object.?.vtables.?[1].offset == -8 and p.object.?.vtables.?[0].slots[1].target == null);
    const legacy = try kuna.Snapshot.restore(a, req,
        \\{"format":"Elf","arch":"X86_64","imports":[],"exports":[],"sections":[],"symbols":[]}
    );
    defer legacy.destroy();
    try expect(legacy.object.?.vtables == null and browser.locate(legacy, 0) == null);
}

test "C++ 虚表 · 旧 Mach-O 空表重新分析，新索引保留空结果" {
    const header = "{\"format\":\"MachO\",\"arch\":\"Aarch64\",\"imports\":[],\"exports\":[],\"sections\":[],\"symbols\":[],\"vtables\":[]";
    const legacy = try kuna.Snapshot.restore(a, req, header ++ "}");
    defer legacy.destroy();
    const fresh = try kuna.Snapshot.restore(a, req, header ++ ",\"vtable_revision\":1}");
    defer fresh.destroy();
    try expect(legacy.object.?.vtables == null);
    try expect(fresh.object.?.vtables.?.len == 0);
}

test "C++ 虚表 · 快捷键、跳过纯虚槽和离线引用" {
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try launch(&state, &t, 1200);
    defer t.deinit();
    const w = &state.workspace;
    try expect(t.hasText("次表") and t.hasText("__cxa_pure_virtual"));
    try expect(t.hasText("共享 2 槽"));
    t.key(.down);
    t.key(.enter);
    t.settle(0.15);
    try expect(w.vtables.slot == 1 and t.hasText("没有本地实现地址"));
    t.key(.right);
    t.settle(0.15);
    try expect(w.vtables.cursor == 1 and t.hasText("top -8"));
    try expect(t.shortcut(.{ .key = 'c', .ctrl = true }));
    try std.testing.expectEqualStrings("ui::Canvas\t0\t0x2028\t0x1020\tresize()\nui::Canvas\t1\t0x2030\t0x1000\tpaint()\n", t.clipboard.items);
    t.key(.enter);
    t.settle(0.15);
    try expect(t.hasText("离线 · 目标未缓存") and w.loading == null);
    t.key(.left);
    t.settle(0.12);
    try t.clickText("表引用");
    try finish(&state, &t);
    try expect(w.current.kind == .references and w.current.address == 8192 and w.dialog == null);
    try w.pages.put(a, .{ .kind = .references, .address = 4128 }, try kuna.Snapshot.restore(a, .{ .path = req.path, .kind = .references, .address = 4128 }, "{\"xrefs\":[]}"));
    w.navigate(.{ .kind = .references, .address = 4128 });
    t.settle(0.15);
    try t.clickText("虚表 #0");
    t.settle(0.2);
    try expect(w.dialog == .vtables and w.vtables.cursor == 1 and t.hasText("resize()"));
}

test "C++ 虚表 · 窄屏按槽地址筛选与全局搜索方法" {
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try launch(&state, &t, 390);
    defer t.deinit();
    const w = &state.workspace;
    try t.clickText("筛选类名、方法或地址");
    t.typeText("0x2030");
    t.settle(0.15);
    try expect(w.vtables.hits.items.len == 1 and w.vtables.slot == 1 and t.hasText("top -8"));
    t.typeText("z");
    t.settle(0.1);
    try expect(t.hasText("没有匹配的虚表"));
    t.key(.escape);
    try expect(t.shortcut(.{ .key = 'f', .ctrl = true, .shift = true }));
    t.settle(0.2);
    try t.clickText("虚表");
    t.typeText("resize()");
    t.settle(0.2);
    t.key(.enter);
    t.settle(0.2);
    try expect(w.dialog == .vtables and w.vtables.cursor == 1 and w.vtables.slot == 0 and t.hasText("resize()"));
}

const hierarchy =
    \\{"format":"Elf","arch":"X86_64","imports":[],"exports":[],"sections":[],"symbols":[],"vtable_revision":2,"vtables":[
    \\ {"name":"Surface","address":8192,"offset":0,"abi":"Itanium","rtti":256,"type_id":256,"slots":[{"address":8192,"target":4096,"name":"paint()"}]},
    \\ {"name":"Surface","address":8216,"offset":0,"abi":"Itanium","rtti":512,"type_id":512,"slots":[{"address":8216,"target":4128,"name":"paint()"}]},
    \\ {"name":"View","address":8240,"offset":-8,"abi":"Itanium","rtti":768,"type_id":768,"slots":[{"address":8240,"target":4096,"name":"paint()"}]},
    \\ {"name":"View","address":8264,"offset":0,"abi":"Itanium","rtti":768,"type_id":768,"slots":[{"address":8264,"target":4096,"name":"paint()"}],
    \\ "bases":[{"name":"Surface","rtti":256,"offset":0,"virtual":false},{"name":"External","rtti":null,"offset":null,"virtual":true}]}]}
;

test "C++ 继承图按类型区分同名类、合并次表，离线点派生类进入方法" {
    const snapshot = try kuna.Snapshot.restore(a, req, hierarchy);
    defer snapshot.destroy();
    const data = try snapshot.encode(a);
    defer a.free(data);
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try launchWith(&state, &t, 1200, data);
    defer t.deinit();
    const w = &state.workspace;
    try t.clickText("继承图");
    t.settle(0.2);
    const graph = &w.vtables.graph;
    try expect(graph.children.items.len == 1 and graph.children.items[0].table == 3);
    t.key(.right);
    t.settle(0.2);
    try expect(graph.children.items.len == 0);
    t.key(.left);
    t.settle(0.2);
    try t.clickText("偏移 0 B");
    t.settle(0.2);
    try expect(w.vtables.cursor == 3 and t.hasText("External") and t.containsText("虚继承"));
    try expect(graph.parents.items.len == 2 and graph.parents.items[0].table == 0 and graph.parents.items[1].table == null);
    try t.clickText("0x2048   ·   1 槽");
    t.settle(0.2);
    try expect(!w.vtables.show_graph and t.hasText("paint()") and w.loading == null);
}

test "C++ 类名 · 仅联动相同 RTTI 的主次表，基类跳转和搜索保留原名" {
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try launchWith(&state, &t, 390, hierarchy);
    defer t.deinit();
    const w = &state.workspace;
    const s = &w.vtables;
    const tables = w.cached(.object).?.object.?.vtables.?;
    try expect(t.shortcut(.{ .key = 'n', .shift = true }));
    t.settle(0.15);
    t.typeText("Layer");
    t.key(.enter);
    t.settle(0.2);
    try expect(w.book.dirty and !w.saved);
    try std.testing.expectEqualStrings("Layer", s.aliases.name(tables[0]));
    try std.testing.expectEqualStrings("Surface", s.aliases.name(tables[1]));
    t.key(.right);
    t.key(.right);
    t.settle(0.15);
    try t.runScript("click:类名;wait:0.15;type:Layer;key:enter;wait:0.1");
    try expect(s.editing and t.hasText("已有其他类使用此名称"));
    t.key(.escape);
    t.settle(0.15);
    try t.runScript("click:类名;wait:0.15;type:Panel;key:enter;wait:0.15");
    try std.testing.expectEqualStrings("Panel", s.aliases.name(tables[2]));
    try std.testing.expectEqualStrings("Panel", s.aliases.name(tables[3]));
    try t.runScript("click:筛选类名、方法或地址;type:View;wait:0.15;click:继承图;wait:0.2");
    try expect(s.hits.items.len == 2 and t.hasText("Panel") and t.hasText("Layer"));
    t.key(.escape);
    try expect(t.shortcut(.{ .key = 'f', .ctrl = true, .shift = true }));
    t.settle(0.2);
    try t.runScript("click:虚表;type:Panel;wait:0.15;key:enter;wait:0.2");
    try expect(w.dialog == .vtables and s.cursor == 2);
    try t.runScript("click:类名;wait:0.15;click:恢复原名;wait:0.15");
    try std.testing.expectEqualStrings("View", s.aliases.name(tables[3]));
}

test "C++ 类名 · 限定前缀与手动命名优先级，未知类型只改当前表" {
    const data =
        \\{"format":"Elf","arch":"X86_64","imports":[],"exports":[],"sections":[],"symbols":[],"vtables":[
        \\ {"name":"Canvas","address":8192,"offset":0,"abi":"Itanium","rtti":null,"slots":[
        \\ {"address":8192,"target":4096,"name":"Canvas::paint()"},{"address":8200,"target":4128,"name":"Parent::resize()"}]},
        \\ {"name":"Canvas","address":8240,"offset":0,"abi":"Itanium","rtti":null,"slots":[{"address":8240,"target":4128,"name":"Canvas::resize()"}]}]}
    ;
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try launchWith(&state, &t, 1200, data);
    defer t.deinit();
    const w = &state.workspace;
    try t.runScript("click:类名;wait:0.15;type:Sheet;key:enter;wait:0.15");
    try expect(t.hasText("Sheet::paint()") and t.hasText("Parent::resize()") and t.hasText("Canvas"));
    try std.testing.expectEqualStrings("Sheet::paint()", w.book.name(w.functions()[0]));
    try expect(t.shortcut(.{ .key = 'c', .ctrl = true }));
    try expect(std.mem.startsWith(u8, t.clipboard.items, "Sheet\t0\t0x2000\t0x1000\tSheet::paint()\n"));
    try t.runScript("click:改名;wait:0.15;type:paintPage;key:enter;wait:0.15;click:类名;wait:0.15;type:Board;key:enter;wait:0.2");
    try std.testing.expectEqualStrings("paintPage", w.book.name(w.functions()[0]));
    try expect(t.hasText("Board") and t.hasText("paintPage"));
    try t.runScript("click:改名;wait:0.15;click:恢复原名;wait:0.15");
    try expect(t.hasText("Board::paint()"));
    t.key(.right);
    t.settle(0.2);
    try expect(t.hasText("Canvas::resize()"));
    try std.testing.expectEqualStrings("resize", w.book.name(w.functions()[1]));
}

test "C++ 虚表重命名共享实现，冲突、取消、撤销和恢复原名" {
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try launchWith(&state, &t, 1200, hierarchy);
    defer t.deinit();
    const w = &state.workspace;
    t.typeText("n");
    t.settle(0.2);
    try expect(t.hasText("重命名虚函数") and t.containsText("3 个槽位"));
    t.typeText("resize");
    t.key(.enter);
    t.settle(0.2);
    try expect(w.vtables.editing and w.dialog_error != null and w.book.at(4096).alias.len == 0);
    t.key(.escape);
    t.settle(0.2);
    try expect(w.dialog == .vtables and !w.vtables.editing);
    try t.clickText("改名");
    t.settle(0.2);
    t.typeText("paintLayer");
    t.key(.enter);
    t.settle(0.2);
    const tables = w.cached(.object).?.object.?.vtables.?;
    try std.testing.expectEqualStrings("paintLayer", w.book.name(w.functions()[0]));
    try std.testing.expectEqualStrings("paintLayer", browser.label(w, tables[3].slots[0]));
    try std.testing.expectEqualStrings("paint()", browser.label(w, tables[1].slots[0]));
    try expect(t.shortcut(.{ .key = 'c', .ctrl = true }));
    try std.testing.expectEqualStrings("Surface\t0\t0x2000\t0x1000\tpaintLayer\n", t.clipboard.items);
    t.key(.escape);
    t.settle(0.2);
    try expect(t.shortcut(.{ .key = 'z', .ctrl = true }));
    t.settle(0.2);
    try expect(w.book.at(4096).alias.len == 0);
    try expect(t.shortcut(.{ .key = 'z', .ctrl = true, .shift = true }));
    try expect(t.shortcut(.{ .key = ui.Shortcut.f(8), .shift = true }));
    t.settle(0.2);
    try expect(t.hasText("paintLayer"));
    try t.clickText("改名");
    t.settle(0.2);
    try t.clickText("恢复原名");
    t.settle(0.2);
    try expect(w.book.at(4096).alias.len == 0 and t.hasText("paint()"));
}

test "C++ 虚表旧库不猜测继承，纯虚槽禁止改名" {
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try launch(&state, &t, 390);
    defer t.deinit();
    t.key(.down);
    t.typeText("n");
    t.settle(0.2);
    try expect(!state.workspace.vtables.editing and t.hasText("没有本地实现地址"));
    try t.clickText("继承图");
    t.settle(0.2);
    try expect(t.containsText("旧索引缺少继承信息") and state.workspace.loading == null);
}

test "C++ 继承图按需更新旧索引，虚函数名称和继承关系随数据库离线恢复" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const fixture = @import("config").root ++ "/decompiler/crates/kuna-analysis/tests/fixtures/itaniumrtti_x86_64.so";
    try std.Io.Dir.cwd().copyFile(fixture, dir.dir, "shapes.so", io, .{});
    const file = try dir.dir.realPathFileAlloc(io, "shapes.so", a);
    defer a.free(file);
    const path = try std.mem.concat(a, u8, &.{ file, ".kdb" });
    defer a.free(path);
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(file);
    try finish(&state, &t);
    w.cached(.object).?.object.?.vtable_revision = 1;
    w.openDialog(.vtables);
    try expect(w.loading == .object);
    try finish(&state, &t);
    try expect(w.cached(.object).?.object.?.vtable_revision == 2);
    try t.runScript("click:筛选类名、方法或地址;type:Widget;click:继承图");
    t.settle(0.2);
    try expect(t.hasText("shapes::Loggable") and t.hasText("shapes::Drawable"));
    try t.clickText("方法");
    t.settle(0.2);
    const pos = w.vtables.hits.items[w.vtables.cursor];
    const table = w.cached(.object).?.object.?.vtables.?[pos.table];
    for (table.slots, 0..) |slot, i| {
        if (slot.target != null) {
            w.vtables.slot = i;
            break;
        }
    } else return error.NoLocalImplementation;
    const target = table.slots[w.vtables.slot].target.?;
    t.settle(0.15);
    try t.runScript("click:类名;wait:0.15;type:RenderWidget;key:enter;wait:0.2;click:改名;wait:0.15;type:paintWidget;key:enter;wait:0.15;key:escape");
    try std.testing.expectEqualStrings("paintWidget", w.book.at(target).alias);
    w.save(path);
    try finish(&state, &t);
    try dir.dir.deleteFile(io, "shapes.so");
    w.open(path);
    try finish(&state, &t);
    w.openDialog(.vtables);
    t.settle(0.2);
    try t.runScript("click:筛选类名、方法或地址;type:paintWidget");
    t.settle(0.2);
    try expect(w.offline and t.hasText("paintWidget") and w.loading == null);
    try t.clickText("继承图");
    t.settle(0.2);
    try expect(t.hasText("偏移 16 B") and t.hasText("shapes::Loggable"));
    try expect(t.hasText("RenderWidget"));
    const restored = w.cached(.object).?.object.?.vtables.?;
    var renamed: usize = 0;
    for (restored) |other| {
        if (other.type_id != table.type_id) continue;
        try std.testing.expectEqualStrings("RenderWidget", w.vtables.aliases.name(other));
        renamed += 1;
    }
    try expect(renamed >= 2);
}
