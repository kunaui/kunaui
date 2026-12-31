const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const Page = @import("kuna.zig").Snapshot;
const selection = @import("listing_selection.zig");
const tools = @import("mcp_tools.zig");
const v = @import("style.zig");
const A = std.mem.Allocator;
const Mapping = struct { line: usize, addresses: []const tools.Hex };
const too_large = "选区过大，请缩小范围后再分享（最多 512 行、16 KiB、1024 个地址）。";

// 只持有用户确认时的快照，不保留页面或帧内存的引用。
pub const State = struct {
    encoded: ?[]const u8 = null,
    lines: usize = 0,

    pub fn deinit(s: *State, a: A) void {
        s.clear(a);
    }

    pub fn clear(s: *State, a: A) void {
        if (s.encoded) |data| a.free(data);
        s.* = .{};
    }

    pub fn available(s: *const State) bool {
        return s.encoded != null;
    }

    pub fn json(s: *const State) []const u8 {
        return s.encoded orelse "{\"available\":false}";
    }
};

pub fn connected(w: *const W) bool {
    return w.mcp.listener >= 0 and w.mcp.client >= 0;
}

pub fn selectedPage(w: *const W) ?*const Page {
    if (w.listing.selection == null or (w.current.kind != .assembly and w.current.kind != .pseudocode)) return null;
    const page = w.page() orelse return null;
    return if (selection.range(w, page) != null) page else null;
}

pub fn visible(w: *W) bool {
    return connected(w) and (w.mcp.shared.available() or selectedPage(w) != null);
}

// 按显示行遍历，折叠正文和其中的地址都不进入快照。
const Capture = struct { bytes: []const u8, lines: usize };

pub fn capture(w: *W, c: *ui.Context, page: *const Page, comptime target: enum { mcp, chat }, whole: bool) !Capture {
    const range: selection.Range = if (whole) .{ .first = 0, .end = page.count() } else selection.range(w, page) orelse return error.NoSelection;
    if (range.end <= range.first) return error.NoSelection;
    const part = if (whole) null else selection.partial(w, page);
    const pairs = @import("adrl.zig").index(w, page);
    var buffer: [16 * 1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    var addresses: [1024]tools.Hex = undefined;
    var mappings: [512]Mapping = undefined;
    var count: usize = 0;
    var used: usize = 0;
    var i = range.first;
    while (i < range.end) {
        if (count == mappings.len) return error.TooLarge;
        if (count != 0) try out.writeByte('\n');
        const line = i + 1;
        const start = used;
        if (page.request.kind == .pseudocode) {
            const mapped = if (target == .mcp) page.sourceAddresses(i) else &.{};
            if (mapped.len > addresses.len - used) return error.TooLarge;
            for (mapped) |addr| {
                addresses[used] = tools.hex(addr);
                used += 1;
            }
            try out.writeAll(@import("pseudocode.zig").visibleText(w, c, page, i));
            const hidden = page.folds.hidden(i);
            if (hidden != 0) try out.writeAll(" …");
            i += 1 + hidden;
        } else {
            const n: usize = if (pairs.pair(i) != null) 2 else 1;
            const ins = @import("data_listing.zig").row(w, c, pairs.instruction(page, i)).ins;
            if (target == .mcp) {
                for (page.instructions[i..][0..n]) |item| {
                    addresses[used] = tools.hex(item.address);
                    used += 1;
                }
            }
            if (part) |slice| {
                try out.writeAll(slice.text(c, ins));
            } else {
                try out.print("0x{x}\t{s}", .{ ins.address, ins.mnemonic });
                if (ins.operands.len != 0) try out.print(" {s}", .{ins.operands});
            }
            i += n;
        }
        if (target == .mcp) mappings[count] = .{ .line = line, .addresses = addresses[start..used] };
        count += 1;
    }
    if (target == .chat) return .{ .bytes = try w.engine.gpa.dupe(u8, buffer[0..out.end]), .lines = count };
    const data = try std.json.Stringify.valueAlloc(w.engine.gpa, .{
        .available = true,
        .view = @tagName(page.request.kind),
        .address = tools.hex(page.request.address),
        .first_line = range.first + 1,
        .last_line = mappings[count - 1].line,
        .partial = part != null,
        .columns = part,
        .text = buffer[0..out.end],
        .mappings = mappings[0..count],
    }, .{});
    return .{ .bytes = data, .lines = count };
}

pub fn share(w: *W, c: *ui.Context) void {
    if (!connected(w)) return;
    const page = selectedPage(w) orelse return;
    c.changed = true;
    const next = capture(w, c, page, .mcp, false) catch |err| return w.error_message.set(switch (err) {
        error.NoSelection => "请先选择代码。",
        error.WriteFailed, error.TooLarge => too_large,
        error.OutOfMemory => "内存不足，无法分享选区。",
    });
    if (std.mem.eql(u8, w.error_message.text(), too_large)) w.error_message.clear();
    w.mcp.shared.clear(w.engine.gpa);
    w.mcp.shared = .{ .encoded = next.bytes, .lines = next.lines };
}

pub fn controls(w: *W, c: *ui.Context, small: bool) void {
    if (!connected(w)) return;
    const shared = &w.mcp.shared;
    if (small and shared.available()) {
        v.text(c, c.print("已分享 {d} 行", .{shared.lines}), 12, v.mint);
        v.space(c);
    }
    if (selectedPage(w) != null and v.button(c, "", if (shared.available()) "更新分享" else "分享选区", "", false)) share(w, c);
    if (shared.available() and v.discardButton(c, "清除分享")) {
        shared.clear(w.engine.gpa);
        c.changed = true;
    }
}
