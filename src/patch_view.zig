const std = @import("std");
const mem = std.mem;
const kuna = @import("kuna.zig");
const Snapshot = kuna.Snapshot;
const W = @import("workspace.zig").Workspace;
const decompile = @import("patch_decompile.zig");
const regions = @import("arm_region.zig");
const Entry = @import("arm_patch.zig").Entry;

// The cache owns the original analysis. Rebuild a display page only when the
// committed patch set changes, never serialize that page over the original.
pub fn page(w: *const W, raw: *Snapshot) *Snapshot {
    if (raw.request.kind != .assembly and raw.request.kind != .pseudocode) return raw;
    const store = &w.arm_edit.patches;
    if (raw.patch_revision != store.revision) {
        if (raw.patch_view) |old| old.destroy();
        raw.patch_view = null;
        raw.patch_pending = false;
        raw.patch_revision = store.revision;
        if (store.rows.items.len == 0) return raw;
        if (raw.request.kind == .assembly) {
            raw.patch_view = assembly(store.rows.items, raw) catch |err| switch (err) {
                error.OutOfMemory => @panic("OOM"),
                else => null,
            };
        } else if (decompile.affected(w, raw)) {
            raw.patch_pending = true;
            raw.patch_view = status(raw, "// 正在反编译补丁后的指令…");
        }
    }
    return raw.patch_view orelse raw;
}

fn status(raw: *Snapshot, message: []const u8) *Snapshot {
    const a = raw.arena.child_allocator;
    const payload = std.json.Stringify.valueAlloc(a, .{ .functions = .{.{ .code = message }}, .edits = raw.request.edits }, .{}) catch @panic("OOM");
    defer a.free(payload);
    const view = Snapshot.restore(a, raw.request, payload) catch @panic("OOM");
    view.managed_stamp = raw.managed_stamp;
    return view;
}

fn failed(w: *W, raw: *Snapshot, reason: []const u8) void {
    w.output.add(w, true, "补丁反编译失败 · 0x{x} · {s}", .{ raw.request.address, reason });
    raw.patch_pending = false;
    raw.patch_view.?.destroy();
    raw.patch_view = status(raw, if (w.offline) "// 原文件不可用，请重新关联原文件后查看补丁伪代码。" else "// 补丁已保存，重新反编译失败。请在输出窗口查看原因。");
}

fn request(w: *W, address: u64) void {
    const raw = w.pages.get(.{ .kind = .pseudocode, .address = address }) orelse return;
    _ = page(w, raw);
    if (!raw.patch_pending) return;
    if (w.offline) return failed(w, raw, "原文件不可用");
    w.engine.startPatched(w, raw) catch |err| return failed(w, raw, @errorName(err));
    w.loading = .pseudocode;
}

pub fn schedule(w: *W) void {
    if (w.loading != null or w.database != null or w.arm_edit.patches.rows.items.len == 0) return;
    if (w.current.kind == .pseudocode or w.panels.split(w.current) or w.panels.variables_shown) request(w, w.current.address);
    if (w.loading != null or w.tabs.tree.count <= 1) return;
    for (w.tabs.tree.nodes[0..w.tabs.tree.count]) |node| {
        if (node.mask == 0 or node.front == w.tabs.active) continue;
        const loc = w.tabs.location(w, node.front);
        if (loc.kind == .pseudocode) request(w, loc.address);
        if (w.loading != null) return;
    }
}

pub fn accept(w: *W, snap: *Snapshot) void {
    const origin = snap.patch_origin.?;
    if (origin.revision != w.arm_edit.patches.revision) return snap.destroy();
    const raw = w.pages.get(.{ .kind = .pseudocode, .address = snap.request.address }) orelse return snap.destroy();
    if (raw.generation != origin.generation or !raw.patch_pending) return snap.destroy();
    if (snap.problem) |problem| {
        failed(w, raw, problem);
        return snap.destroy();
    }
    raw.patch_pending = false;
    raw.patch_view.?.destroy();
    raw.patch_view = snap;
    if (w.current.address == snap.request.address) {
        w.source = .{};
        w.panels.last_code = null;
        w.panels.code_line = null;
        w.listing.clear();
        w.find.pages = null;
    }
    for (w.tabs.tree.nodes[0..w.tabs.tree.count]) |node| {
        if (node.mask == 0 or node.front == w.tabs.active) continue;
        const loc = w.tabs.location(w, node.front);
        if (loc.address != snap.request.address) continue;
        const preview = &w.tabs.previews[node.front];
        preview.cursor = @import("variables.zig").Cursor.resolve(snap, loc.focus orelse loc.address);
        preview.viewport = null;
        preview.reveal = true;
    }
}

fn assembly(patches: []const Entry, raw: *Snapshot) !?*Snapshot {
    if (raw.instructions.len == 0) return null;
    const gpa = raw.arena.child_allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const first = raw.instructions[0].address;
    const last = raw.instructions[raw.instructions.len - 1].address;
    var rows: ?[]kuna.Instruction = null;
    for (patches) |patch| {
        if (patch.address > last) break;
        if (patch.address +| patch.size() <= first) continue;
        const start = raw.instructionAt(@max(first, patch.address)) orelse continue;
        if (rows == null) rows = try a.dupe(kuna.Instruction, raw.instructions);
        try overlay(a, rows.?[start..], patch);
    }
    const payload = try std.json.Stringify.valueAlloc(a, .{ .instructions = rows orelse return null, .truncated = raw.truncated }, .{});
    const view = try Snapshot.restore(gpa, raw.request, payload);
    view.offline = raw.offline;
    return view;
}

fn overlay(a: mem.Allocator, rows: []kuna.Instruction, patch: Entry) !void {
    const after = mem.readInt(u32, &patch.after, .little);
    var placement: regions.Placement = .{ .body = &.{} };
    placement.site[0] = after;
    if (patch.region) |r| {
        if (!r.moved()) {
            placement = try r.placed(a, patch.address, 0, 0);
        } else if (r.whole() and regions.landing(r.original) != null and r.original.len >= 2) {
            placement.site[1] = patch.landing_branch orelse 0;
        }
    }
    var decoded = mem.tokenizeScalar(u8, patch.listing, '\n');
    var cursor: usize = 0;
    for (rows) |*ins| {
        const delta = ins.address -| patch.address;
        if (delta >= patch.size()) break;
        if (ins.address < patch.address or delta % 4 != 0) continue;
        const word = placement.site[delta / 4];
        while (cursor < delta / 4) : (cursor += 1) _ = decoded.next();
        cursor += 1;
        if (delta == 4 and patch.landing_branch == null and patch.region != null and patch.region.?.moved() and patch.region.?.whole() and regions.landing(patch.region.?.original) != null) {
            ins.* = .{ .address = ins.address, .bytes = "????????", .mnemonic = "b", .operands = patch.region.?.name };
            continue;
        }
        const line = if (patch.region == null) patch.text else try describe(a, ins.address, word, decoded.next());
        const split = mem.findAny(u8, line, " \t") orelse line.len;
        ins.* = .{ .address = ins.address, .bytes = try std.fmt.allocPrint(a, "{x}", .{&regions.bytes(word)}), .mnemonic = line[0..split], .operands = mem.trimStart(u8, line[split..], " \t") };
    }
}

fn describe(a: mem.Allocator, address: u64, word: u32, decoded: ?[]const u8) ![]const u8 {
    if (word == regions.nop) return "nop";
    if (word == 0xd65f03c0) return "ret";
    if (word & 0x7c000000 == 0x14000000) {
        const displacement: i26 = @bitCast(@as(u26, @truncate(word)));
        const target: u64 = @truncate(@as(u128, @bitCast(@as(i128, address) + @as(i128, displacement) * 4)));
        return std.fmt.allocPrint(a, "{s} 0x{x}", .{ if (word >> 31 == 0) "b" else "bl", target });
    }
    if (decoded) |text| return text;
    if (word & 0xffffff1f == 0xd503241f) return switch ((word >> 5) & 3) {
        1 => "bti c",
        2 => "bti j",
        3 => "bti jc",
        else => "bti",
    };
    var buf: [128]u8 = undefined;
    const text = @import("arm_expression.zig").describe(&buf, word);
    if (mem.startsWith(u8, text, "0x")) return std.fmt.allocPrint(a, ".inst {s}", .{text});
    return a.dupe(u8, text);
}
