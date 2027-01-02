const std = @import("std");
const metadata = @import("il2cpp_metadata.zig");

test {
    _ = @import("il2cpp_load_tests.zig");
    _ = @import("il2cpp_metadata_edge_tests.zig");
    _ = @import("il2cpp_parameter_tests.zig");
    _ = @import("il2cpp_type_tests.zig");
    _ = @import("il2cpp_inheritance_tests.zig");
    _ = @import("il2cpp_override_tests.zig");
    _ = @import("il2cpp_interface_tests.zig");
    _ = @import("il2cpp_relation_graph_tests.zig");
    _ = @import("il2cpp_generics_tests.zig");
    _ = @import("il2cpp_diagnostics_tests.zig");
    _ = @import("il2cpp_diff_tests.zig");
}

fn put32(bytes: []u8, at: usize, value: u32) void {
    std.mem.writeInt(u32, bytes[at..][0..4], value, .little);
}

fn put16(bytes: []u8, at: usize, value: u16) void {
    std.mem.writeInt(u16, bytes[at..][0..2], value, .little);
}

const a = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const sample = "\"A\x00\n中";
const link = @import("il2cpp_links.zig");
const kuna = @import("kuna.zig");

pub fn fixture() [800]u8 {
    var bytes: [800]u8 = undefined;
    @memset(&bytes, 0);
    put32(&bytes, 0, 0xFAB11BAF);
    put32(&bytes, 4, 39);
    put32(&bytes, 8, 380);
    put32(&bytes, 12, 12);
    put32(&bytes, 16, 3);
    put32(&bytes, 20, 392);
    put32(&bytes, 24, sample.len);
    put32(&bytes, 28, 2);
    put32(&bytes, 388, sample.len);
    @memcpy(bytes[392..][0..sample.len], sample);
    put32(&bytes, 8 + 2 * 12, 512);
    put32(&bytes, 8 + 2 * 12 + 4, 64);
    put32(&bytes, 8 + 5 * 12, 600);
    put32(&bytes, 8 + 5 * 12 + 4, 30);
    put32(&bytes, 8 + 5 * 12 + 8, 1);
    put32(&bytes, 8 + 11 * 12, 640);
    put32(&bytes, 8 + 11 * 12 + 4, 10);
    put32(&bytes, 8 + 11 * 12 + 8, 1);
    put32(&bytes, 8 + 19 * 12, 650);
    put32(&bytes, 8 + 19 * 12 + 4, 76);
    put32(&bytes, 8 + 19 * 12 + 8, 1);
    put32(&bytes, 8 + 20 * 12, 726);
    put32(&bytes, 8 + 20 * 12 + 4, 36);
    put32(&bytes, 8 + 20 * 12 + 8, 1);
    std.mem.copyForwards(u8, bytes[512..], "Player\x00Namespace\x00field\x00method\x00Game.dll\x00");
    put32(&bytes, 600, 23);
    put32(&bytes, 618, 0x06000001);
    put16(&bytes, 628, 1);
    put32(&bytes, 640, 17);
    put32(&bytes, 650, 0);
    put32(&bytes, 654, 7);
    put32(&bytes, 670, 0);
    put32(&bytes, 674, 0);
    put16(&bytes, 702, 1);
    put16(&bytes, 706, 1);
    put32(&bytes, 726, 30);
    put16(&bytes, 734, 0);
    put16(&bytes, 736, 1);
    return bytes;
}

test "IL2CPP 浏览器内诊断、复制、重试、筛选、窄屏定位及返回" {
    const ui = @import("nanoui").ui;
    const App = @import("app.zig").State;
    const click = @import("test_support.zig").clickTop;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var bytes = fixture();
    try tmp.dir.writeFile(io, .{ .sub_path = "left.dat", .data = &bytes });
    put16(&bytes, 644, 77);
    put16(&bytes, 626, 8);
    try tmp.dir.writeFile(io, .{ .sub_path = "right.dat", .data = &bytes });
    const left = try tmp.dir.realPathFileAlloc(io, "left.dat", a);
    defer a.free(left);
    const right = try tmp.dir.realPathFileAlloc(io, "right.dat", a);
    defer a.free(right);
    var state = App.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    t.settle(0.15);
    try expect(t.shortcut(.{ .key = '6', .ctrl = true, .alt = true }));
    t.settle(0.15);
    t.typeText(left);
    t.key(.enter);
    try finishReport(&state, &t);
    t.typeText("play");
    t.settle(0.15);
    try expect(t.shortcut(.{ .key = '6', .ctrl = true, .alt = true, .shift = true }));
    t.settle(0.15);
    try expect(t.hasText("IL2CPP 一致性诊断") and t.hasText("仅核对元数据"));
    try click(&t, "复制报告");
    try expect(t.hasText("已复制"));
    t.key(.escape);
    t.settle(0.15);
    try expect(w.dialog == .il2cpp);
    try equal("play", w.il2cpp.query.text());
    t.resize(390, 680);
    t.settle(0.15);
    try click(&t, "诊断");
    try click(&t, "返回");
    try click(&t, "版本差异");
    t.typeText("__kunaui_missing__.dat");
    t.key(.enter);
    try finishReport(&state, &t);
    try expect(t.hasText("找不到对比文件。"));
    w.il2cpp_reports.path.set(right);
    try click(&t, "开始比较");
    try finishReport(&state, &t);
    try expect(t.hasText("修改 2") and t.hasText("字段") and t.hasText("方法"));
    try click(&t, "新增 0");
    try expect(t.hasText("没有匹配的变化"));
    try click(&t, "修改 2");
    try click(&t, "筛选映像、成员或值");
    t.typeText("METHOD");
    t.settle(0.15);
    try expect(w.il2cpp_reports.hits.items.len == 1 and t.containsText("槽 8"));
    const selected = w.il2cpp_reports.diff_report.?.rows[w.il2cpp_reports.hits.items[w.il2cpp_reports.selected]];
    w.il2cpp.locate(selected.owner.?, selected.member, selected.category == .field);
    w.dismiss(&t.ctx);
    try @import("test_support.zig").waitForJobs(&state, &t);
    try expect(w.dialog == .il2cpp and w.il2cpp.links.method == 0);
    try expect(t.shortcut(.{ .key = '7', .ctrl = true, .alt = true, .shift = true }));
    t.settle(0.15);
    t.typeText(left);
    t.key(.enter);
    try finishReport(&state, &t);
    try expect(t.hasText("未发现元数据差异"));
    try click(&t, "重新比较");
    try expect(t.hasText("开始比较"));
    try click(&t, "联合比较");
    try click(&t, "开始比较");
    try expect(t.hasText("请补全两份原生文件路径。"));
    w.il2cpp_reports.current_native.set("__kunaui_no_native__.dll");
    w.il2cpp_reports.other_native.set("__kunaui_comparison__.dll");
    try click(&t, "开始比较");
    try finishReport(&state, &t);
    try expect(t.containsText("无法读取当前原生文件"));
    try click(&t, "仅元数据");
    try click(&t, "开始比较");
    try finishReport(&state, &t);
    try expect(t.hasText("未发现元数据差异"));
}

fn finishReport(state: *@import("app.zig").State, t: *@import("nanoui").ui.Tester) !void {
    const w = &state.workspace;
    for (0..200) |_| {
        t.frame();
        if (w.il2cpp.job == null and w.il2cpp_reports.job == null) break;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    try expect(w.il2cpp.job == null and w.il2cpp_reports.job == null);
    t.settle(0.2);
}

test "IL2CPP v39 三元组区段解析，空字面量和内嵌零字节保持原样" {
    const bytes = fixture();
    const parsed = try metadata.parse(a, &bytes);
    defer parsed.deinit(a);
    try expect(parsed.literals.len == 2 and parsed.literals[1].length == sample.len);
    try equal("", parsed.literals[0].text);
    try equal(sample, parsed.literals[1].text);
    try equal("Game.dll", parsed.images[0].name);
    try expect(parsed.methods[0].token == 0x06000001 and parsed.methods[0].parameters == 1);
    try std.testing.expectEqual(@as(u32, 39), parsed.version);
    try std.testing.expectEqualStrings("Player", parsed.classes[0].name);
    try std.testing.expectEqualStrings("method", parsed.methods[0].name);
    try std.testing.expectEqual(@as(u32, 1), parsed.images[0].type_count);
}

test "IL2CPP 元数据解析类型字段和方法" {
    var bytes: [768]u8 = undefined;
    @memset(&bytes, 0);
    put32(&bytes, 0, 0xFAB11BAF);
    put32(&bytes, 4, 27);
    put32(&bytes, 8, 640);
    put32(&bytes, 12, 8);
    put32(&bytes, 16, 648);
    put32(&bytes, 20, 5);
    put32(&bytes, 24, 536);
    put32(&bytes, 28, 64);
    put32(&bytes, 48, 400);
    put32(&bytes, 52, 32);
    put32(&bytes, 96, 436);
    put32(&bytes, 100, 12);
    put32(&bytes, 160, 448);
    put32(&bytes, 164, 88);
    put32(&bytes, 168, 600);
    put32(&bytes, 172, 40);
    put32(&bytes, 176, 656);
    put32(&bytes, 180, 64);
    std.mem.copyForwards(u8, bytes[536..], "Player\x00Assembly-CSharp\x00health\x00Update\x00Game.dll\x00");
    std.mem.copyForwards(u8, bytes[648..], "hello");
    put32(&bytes, 448, 0);
    put32(&bytes, 452, 7);
    put32(&bytes, 480, 0);
    put32(&bytes, 484, 0);
    put16(&bytes, 448 + 64, 1);
    put16(&bytes, 448 + 68, 1);
    put32(&bytes, 600, 37);
    put32(&bytes, 608, 0);
    put32(&bytes, 612, 1);
    put32(&bytes, 640, 5);
    put32(&bytes, 644, 0);
    put32(&bytes, 436, 23);
    put32(&bytes, 440, 1);
    put32(&bytes, 400, 30);
    put32(&bytes, 404, 0);
    put32(&bytes, 420, 0x06000001);
    put16(&bytes, 430, 2);

    const parsed = try metadata.parse(std.testing.allocator, &bytes);
    defer parsed.deinit(a);
    try equal("Game.dll", parsed.images[0].name);
    try std.testing.expectEqual(@as(u32, 27), parsed.version);
    try std.testing.expectEqual(@as(usize, 1), parsed.classes.len);
    try std.testing.expectEqualStrings("Player", parsed.classes[0].name);
    try std.testing.expectEqualStrings("Assembly-CSharp", parsed.classes[0].namespace);
    try std.testing.expectEqualStrings("health", parsed.classes[0].fields[0].name);
    try std.testing.expectEqualStrings("Update", parsed.classes[0].methods[0].name);
    try std.testing.expectEqual(@as(u16, 2), parsed.classes[0].methods[0].parameters);
    try std.testing.expectEqual(@as(usize, 1), parsed.images.len);
    try std.testing.expectEqual(@as(u32, 1), parsed.images[0].type_count);
    try std.testing.expectEqualStrings("hello", parsed.literals[0].text);
}

test "IL2CPP 元数据拒绝错误魔数和版本" {
    var bytes: [16]u8 = undefined;
    @memset(&bytes, 0);
    try std.testing.expectError(error.BadMagic, metadata.parse(std.testing.allocator, &bytes));
    put32(&bytes, 0, 0xFAB11BAF);
    put32(&bytes, 4, 99);
    try std.testing.expectError(error.UnsupportedVersion, metadata.parse(std.testing.allocator, &bytes));
}

test "IL2CPP 拒绝截断头、错误区间、坏字符串和不匹配的记录数" {
    const original = fixture();
    try std.testing.expectError(error.InvalidMetadata, metadata.parse(a, original[0..379]));
    var bytes = original;
    put32(&bytes, 4, 31);
    try std.testing.expectError(error.InvalidMetadata, metadata.parse(a, bytes[0..12]));
    put32(&bytes, 4, 38);
    try std.testing.expectError(error.UnsupportedVersion, metadata.parse(a, &bytes));
    for ([_][2]u32{ .{ 28, 1 }, .{ 380, 1 }, .{ 384, 8 }, .{ 388, 4 }, .{ 392, 0xff }, .{ 20, 799 }, .{ 600, 64 }, .{ 674, 0xffffffff }, .{ 670, 0xfffffffe }, .{ 726, 200 }, .{ 734, 1 } }) |change| {
        bytes = original;
        put32(&bytes, change[0], change[1]);
        try std.testing.expectError(error.InvalidMetadata, metadata.parse(a, &bytes));
    }
    bytes = original;
    put32(&bytes, 8 + 19 * 12 + 4, 80);
    try std.testing.expectError(error.UnsupportedLayout, metadata.parse(a, &bytes));
}

test "IL2CPP 结构化导出可回读且重复保存不会覆盖" {
    const browser = @import("il2cpp_browser.zig");
    const bytes = fixture();
    const data = try metadata.parse(a, &bytes);
    defer data.deinit(a);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const path = try std.fs.path.join(a, &.{ dir, "data.json" });
    defer a.free(path);
    try browser.exportFile(io, path, data, null, .json, "");
    try std.testing.expectError(error.PathAlreadyExists, browser.exportFile(io, path, data, null, .h, ""));
    const raw = try tmp.dir.readFileAlloc(io, "data.json", a, .limited(8192));
    defer a.free(raw);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try equal(sample, obj.get("strings").?.array.items[1].object.get("text").?.string);
    try equal("field", obj.get("types").?.array.items[0].object.get("fields").?.array.items[0].object.get("name").?.string);
}

test "IL2CPP 窄屏按映像查看类型，搜索并定位第 256 条之后的字面量" {
    const ui = @import("nanoui").ui;
    const App = @import("app.zig").State;
    const click = @import("test_support.zig").clickTop;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var bytes: [2400]u8 = @splat(0);
    const base = fixture();
    @memcpy(bytes[0..base.len], &base);
    put32(&bytes, 8, 800);
    put32(&bytes, 12, 301 * 4);
    put32(&bytes, 16, 301);
    put32(&bytes, 20, 2100);
    put32(&bytes, 24, 6);
    put32(&bytes, 28, 300);
    put32(&bytes, 2000, 6);
    @memcpy(bytes[2100..2106], "Target");
    try tmp.dir.writeFile(io, .{ .sub_path = "global-metadata.dat", .data = &bytes });
    const path = try tmp.dir.realPathFileAlloc(io, "global-metadata.dat", a);
    defer a.free(path);
    var state = App.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    t.settle(0.15);
    try expect(t.shortcut(.{ .key = '6', .ctrl = true, .alt = true }));
    t.settle(0.12);
    t.typeText(path);
    t.key(.enter);
    try finishReport(&state, &t);
    try expect(t.hasText("Player") and t.hasText("method"));
    t.resize(390, 680);
    t.settle(0.2);
    try click(&t, "映像");
    try click(&t, "Game.dll");
    try expect(t.hasText("全部类型") and t.hasText("Namespace.Player"));
    try click(&t, "全部类型");
    try click(&t, "字符串");
    t.key(.end);
    t.settle(0.2);
    try expect(t.hasText("#299 · 6 B") and t.hasText("\"Target\""));
    try click(&t, "搜索字符串字面量");
    t.typeText("target");
    t.settle(0.15);
    try expect(t.hasText("1 项") and t.hasText("#299 · 6 B"));
    t.typeText("x");
    t.settle(0.12);
    try expect(t.hasText("没有匹配结果"));
}

test "IL2CPP 同名重载按映像内编号关联，空槽不移位，错误表不沿用旧地址" {
    var methods: [3]metadata.Method = undefined;
    for (&methods, 0..) |*m, i| {
        const rid: u32 = @intCast(methods.len - i);
        m.* = .{ .owner = 0, .name = "Run", .parameters = @intCast(i), .token = (6 << 24) | rid };
    }
    const data: metadata.Metadata = .{
        .version = 39,
        .fields = &.{},
        .literals = &.{},
        .methods = &methods,
        .classes = &.{.{ .name = "Type", .namespace = "", .methods = &methods, .fields = &.{} }},
        .images = &.{.{ .name = "Game.dll", .type_start = 0, .type_count = 1 }},
    };
    const game: kuna.CodeModule = .{ .name = "Game.dll", .methods = &.{ 4096, 0, 8192 } };
    const other: kuna.CodeModule = .{ .name = "Game2.dll", .methods = &.{ 8192, 4096, 0 } };
    try expect(try link.bind(a, data, &.{ other, game }) == 2);
    try expect(methods[0].address == 8192 and methods[1].address == null and methods[2].address == 4096);
    try expect(try link.bind(a, data, &.{ game, game }) == 0);
    try expect(methods[0].address == null and methods[2].address == null);
    try expect(try link.bind(a, data, &.{other}) == 0);
    try expect(try link.bind(a, data, &.{.{ .name = "Game.dll", .methods = &.{4096} }}) == 0);
    for ([_]u32{ 0x06000000, 0x06000004, 0x06000002, 0x04000003 }) |bad| {
        methods[0].token = bad;
        try expect(try link.bind(a, data, &.{game}) == 0);
    }
}

test "IL2CPP 离线索引往返，未缓存目标不关窗，快捷键打开准确入口和引用" {
    const ui = @import("nanoui").ui;
    const App = @import("app.zig").State;
    const click = @import("test_support.zig").clickTop;
    const req: kuna.Request = .{ .kind = .object, .path = "GameAssembly.dll" };
    const source = try kuna.Snapshot.restore(a, req,
        \\{"format":"Pe","arch":"X86_64","symbols":[],"imports":[],"exports":[],"sections":[],"il2cpp":[{"name":"Game.dll","methods":[4112]}]}
    );
    defer source.destroy();
    const raw = try source.encode(a);
    defer a.free(raw);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bytes = fixture();
    try tmp.dir.writeFile(io, .{ .sub_path = "global-metadata.dat", .data = &bytes });
    const path = try tmp.dir.realPathFileAlloc(io, "global-metadata.dat", a);
    defer a.free(path);
    var state = App.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    w.inventory = try kuna.Snapshot.restore(a, .{ .kind = .functions, .path = req.path },
        \\{"functions":[{"name":"previous","address":4096,"size":64}]}
    );
    try w.pages.put(a, .{ .kind = .object, .address = 0 }, try kuna.Snapshot.restore(a, req, raw));
    try w.pages.put(a, .{ .kind = .references, .address = 4112 }, try kuna.Snapshot.restore(a, .{ .kind = .references, .address = 4112, .path = req.path }, "{\"xrefs\":[]}"));
    try w.pages.put(a, .{ .kind = .pseudocode, .address = 4112 }, try kuna.Snapshot.restore(a, .{ .kind = .pseudocode, .address = 4112, .path = req.path },
        \\{"functions":[{"code":"int method(void) { return 7; }"}]}
    ));
    w.offline = true;
    w.auto.paused = true;
    w.navigate(.{ .kind = .object, .address = 0 });
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 390, .height = 680, .scale = 1 });
    defer t.deinit();
    t.settle(0.2);
    try expect(t.shortcut(.{ .key = '6', .ctrl = true, .alt = true }));
    t.settle(0.2);
    t.typeText(path);
    t.key(.enter);
    try finishReport(&state, &t);
    try expect(t.hasText("已关联 1") and t.hasText("0x1010"));
    try click(&t, "method");
    t.key(.enter);
    t.settle(0.2);
    try expect(t.hasText("离线 · 目标未缓存") and w.dialog == .il2cpp and w.loading == null);
    try expect(t.shortcut(.{ .key = ui.Shortcut.f(5) }));
    t.settle(0.2);
    try expect(w.dialog == null and w.current.kind == .pseudocode and w.current.address == 4112 and w.current.symbol == null);
    const alias = @import("alias.zig");
    try expect(alias.prepare(w));
    try expect(alias.apply(w, "RunPlayer"));
    try equal("RunPlayer", alias.name(w));
    try expect(alias.apply(w, ""));
    try equal("Namespace.Player::method", alias.name(w));
    w.openAt(4112, .pseudocode);
    try expect(w.current.address == 4112 and w.current.symbol == null);
    w.openDialog(.il2cpp);
    t.settle(0.2);
    t.typeText("x");
    t.settle(0.2);
    try expect(w.dialog == null and w.current.kind == .references and w.current.address == 4112 and w.loading == null);
}

test "IL2CPP 首次索引保留已载入元数据和搜索，切换项目时清除" {
    const ui = @import("nanoui").ui;
    const App = @import("app.zig").State;
    const file = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bytes = fixture();
    try tmp.dir.writeFile(io, .{ .sub_path = "data.dat", .data = &bytes });
    const path = try tmp.dir.realPathFileAlloc(io, "data.dat", a);
    defer a.free(path);
    var state = App.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 390, .height = 680, .scale = 1 });
    defer t.deinit();
    w.openDialog(.il2cpp);
    t.settle(0.2);
    t.typeText(path);
    t.key(.enter);
    try finishReport(&state, &t);
    t.typeText("Play");
    t.settle(0.2);
    try equal("Play", w.il2cpp.query.text());
    try expect(t.hasText("导出 JSON") and t.hasText("Namespace.Player"));
    try @import("test_support.zig").clickTop(&t, "诊断");
    w.openConfirmed(file);
    try expect(link.State.pending(w));
    try @import("test_support.zig").finish(&state, &t);
    try expect(w.dialog == .il2cpp_diagnostics and w.il2cpp_reports.from_browser);
    try @import("test_support.zig").clickTop(&t, "返回");
    try equal("Play", w.il2cpp.query.text());
    try expect(t.hasText("Namespace.Player") and t.hasText("导出 JSON") and !link.State.pending(w));
    w.dismiss(&t.ctx);
    w.openConfirmed(file);
    try @import("test_support.zig").finish(&state, &t);
    try expect(w.il2cpp.metadata == null);
}

test "IL2CPP 重载同名和同址保留所有入口，离线恢复拒绝伪造槽位" {
    const Index = @import("il2cpp_symbols.zig").Index;
    var methods: [4]metadata.Method = undefined;
    for (&methods, 0..) |*m, i| m.* = .{ .owner = 0, .name = if (i == 0) "Shared" else "Run", .parameters = 1, .token = (6 << 24) | @as(u32, @intCast(4 - i)) };
    const data: metadata.Metadata = .{
        .version = 39,
        .fields = &.{},
        .literals = &.{},
        .methods = &methods,
        .classes = &.{.{ .name = "Hero", .namespace = "App", .methods = &methods, .fields = &.{} }},
        .images = &.{.{ .name = "A.dll", .type_start = 0, .type_count = 1 }},
    };
    const modules = [_]kuna.CodeModule{.{ .name = "A.dll", .methods = &.{ 4096, 0, 8192, 4096 } }};
    const linked = try link.bind(a, data, &modules);
    var index = try Index.collect(a, data, linked, 1, null);
    defer index.deinit();
    var restored = try Index.restore(a, index.images, &modules, 2);
    defer restored.deinit();
    index.deinit();
    try expect(restored.at(4096).len == 2 and restored.at(8192).len == 1);
    try equal("App.Hero::Run@A.dll#06000001", restored.name(4096).?);
    try equal("App.Hero::Shared", restored.matching(4096, "SHARED").?);
    try expect(restored.resolve("App.Hero::Run@A.dll#06000003") == 8192);
    try expect(restored.resolve("App.Hero::Run") == null);
    try std.testing.expectError(error.InvalidDatabase, Index.restore(a, restored.images, &.{ modules[0], modules[0] }, 3));
    try std.testing.expectError(error.InvalidDatabase, Index.restore(a, restored.images, &.{.{ .name = "A.dll", .methods = &.{ 4096, 4112, 8192, 4096 } }}, 3));
}

test "IL2CPP 自动符号贯穿代码、别名、共享入口和离线库" {
    const ui = @import("nanoui").ui;
    const App = @import("app.zig").State;
    const support = @import("test_support.zig");
    const alias = @import("alias.zig");
    const name = "Namespace.Player::method";
    const signature = "int Namespace.Player::method(string field)";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var bytes = fixture();
    put32(&bytes, 128, 770);
    put32(&bytes, 132, 10);
    put32(&bytes, 136, 1);
    put32(&bytes, 770, 17);
    put16(&bytes, 778, 2);
    put16(&bytes, 606, 1);
    put16(&bytes, 644, 1);
    try tmp.dir.writeFile(io, .{ .sub_path = "data.dat", .data = &bytes });
    const path = try tmp.dir.realPathFileAlloc(io, "data.dat", a);
    defer a.free(path);
    const sample_path = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";
    try std.Io.Dir.cwd().copyFile(sample_path, tmp.dir, "input.so", io, .{});
    const binary = try tmp.dir.realPathFileAlloc(io, "input.so", a);
    defer a.free(binary);
    const db = try std.mem.concat(a, u8, &.{ binary, ".kdb" });
    defer a.free(db);
    var state = App.init(a, io);
    defer state.deinit();
    const w = &state.workspace;
    w.inventory = try kuna.Snapshot.restore(a, .{ .kind = .functions, .path = binary, .stamp = try kuna.Stamp.read(io, binary) },
        \\{"functions":[{"name":"entry","address":4096,"size":64}]}
    );
    try w.pages.put(a, .{ .kind = .object, .address = 0 }, try kuna.Snapshot.restore(a, .{ .kind = .object, .path = binary },
        \\{"format":"Pe","arch":"X86_64","symbols":[],"imports":[],"exports":[],"sections":[],"il2cpp":[{"name":"Game.dll","methods":[4096]}],
        \\ "il2cpp_runtime":{"width":8,"types":[{"bits":1179648,"class_index":0},{"bits":524288},{"bits":917504}],"offsets":[[24]]},"il2cpp_revision":1}
    ));
    try w.pages.put(a, .{ .kind = .pseudocode, .address = 4096 }, try kuna.Snapshot.restore(a, .{ .kind = .pseudocode, .address = 4096, .path = binary },
        \\{"functions":[{"code":"int entry() {}","tokens":[{"kind":"type","text":"int "},{"kind":"function","function":4096,"text":"entry"},{"kind":"syntax","text":"() {}"}]}]}
    ));
    w.offline = true;
    w.auto.paused = true;
    w.filter();
    w.navigate(.{ .kind = .pseudocode, .address = 4096, .symbol = 0 });
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    t.settle(0.2);
    w.openDialog(.il2cpp);
    t.settle(0.2);
    t.typeText(path);
    t.key(.enter);
    try finishReport(&state, &t);
    try expect(w.book.dirty and w.book.rows.items.len == 0);
    try equal(name, w.book.name(w.functions()[0]));
    try support.clickTop(&t, "符号");
    try expect(t.hasText("1 方法 · 1 地址"));
    try expect(t.hasText(signature));
    w.dismiss(&t.ctx);
    t.settle(0.2);
    try expect(t.hasText(signature));
    const pseudo = @import("pseudocode.zig");
    try equal("int Namespace.Player::method() {}", pseudo.lineText(w, &t.ctx, w.page().?, 0, null));
    const target: @import("assembly.zig").Target = .{ .addr = 4096, .data = false, .start = 0 };
    try equal(name, target.symbol(w).?);
    try expect(try alias.set(w, 4096, "entry", false, "Manual"));
    try equal("int Manual() {}", pseudo.lineText(w, &t.ctx, w.page().?, 0, null));
    w.query.set("player::METHOD");
    w.filter();
    try expect(w.matches.items.len == 1);
    w.save(db);
    try support.finish(&state, &t);
    try tmp.dir.deleteFile(io, "data.dat");
    try tmp.dir.deleteFile(io, "input.so");
    w.openConfirmed(db);
    try support.finish(&state, &t);
    try expect(w.offline and w.il2cpp.metadata == null);
    try equal("Manual", w.book.name(w.functions()[0]));
    try expect(try alias.set(w, 4096, "entry", false, ""));
    try equal(name, w.book.name(w.functions()[0]));
    try expect(w.jump(name));
    t.resize(390, 680);
    w.openDialog(.il2cpp);
    t.settle(0.2);
    try expect(t.hasText("IL2CPP 符号") and t.hasText(name));
    try expect(t.hasText(signature));
    try support.clickTop(&t, "字段");
    try expect(t.hasText("int field") and t.containsText("+0x18"));
    try support.clickTop(&t, "返回方法");
    w.il2cpp.symbols.query.focus();
    t.settle(0.2);
    t.typeText("absent");
    t.settle(0.2);
    try expect(t.hasText("没有匹配的符号"));
}
