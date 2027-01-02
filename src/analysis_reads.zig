const std = @import("std");
const kuna = @import("kuna.zig");
const W = @import("workspace.zig").Workspace;
const mcp = @import("mcp_tools.zig");
const analysis = @import("mcp_analysis.zig");
const clipped = analysis.clipped;
const A = std.mem.Allocator;
const Json = std.json.Stringify;

fn cursor(j: *Json, next: usize, total: usize, truncated: bool) !void {
    try j.objectField("cursor");
    if (next < total) try j.write(.{ .next = next }) else try j.write(.{ .done = true });
    try j.objectField("truncated");
    try j.write(truncated);
    try j.endObject();
}

pub fn function(a: A, j: *Json, w: *const W, q: *const analysis.Query) !void {
    const addr = q.targets[0].address orelse return error.UnknownAddress;
    const f = mcp.containing(w, addr) orelse return error.UnknownAddress;
    const pseudo = q.tool == .decompile;
    const snap = w.pages.get(.{ .kind = if (pseudo) .pseudocode else .assembly, .address = f.address }) orelse return error.NotCached;
    try j.beginObject();
    try j.objectField("addr");
    try j.write(mcp.hex(f.address));
    var truncated = snap.truncated;
    if (pseudo) {
        var text: std.Io.Writer.Allocating = .init(a);
        defer text.deinit();
        const start = @min(q.skip, snap.lines.len);
        var next = start;
        for (snap.lines[start..]) |line| {
            if (next - start == q.take or text.writer.end >= 8192) break;
            if (next != start) try text.writer.writeByte('\n');
            const part = clipped(line, 4096);
            if (part.len != line.len) truncated = true;
            try text.writer.writeAll(part);
            if (q.include) {
                const addresses = snap.sourceAddresses(next);
                if (addresses.len != 0) try text.writer.print(" /*0x{x}*/", .{addresses[0]});
            }
            next += 1;
        }
        try j.objectField("code");
        try j.write(text.written());
        try j.objectField("line_count");
        try j.write(next - start);
        try j.objectField("total_lines");
        try j.write(snap.lines.len);
        return cursor(j, next, snap.lines.len, truncated);
    }
    try j.objectField("asm");
    try j.beginObject();
    try j.objectField("name");
    try j.write(clipped(w.book.name(f), 256));
    try j.objectField("start_ea");
    try j.write(mcp.hex(f.address));
    try j.objectField("lines");
    try j.beginArray();
    const start = @min(q.skip, snap.instructions.len);
    var next = start;
    for (snap.instructions[start..]) |ins| {
        if (next - start == q.take or j.writer.end >= 10 * 1024) break;
        const mnemonic = clipped(ins.mnemonic, 128);
        const operands = clipped(ins.operands, 768);
        if (operands.len != ins.operands.len or mnemonic.len != ins.mnemonic.len) truncated = true;
        var buf: [897]u8 = undefined;
        const text = if (operands.len == 0) mnemonic else std.fmt.bufPrint(&buf, "{s} {s}", .{ mnemonic, operands }) catch unreachable;
        try j.write(.{ .addr = mcp.hex(ins.address), .instruction = text, .bytes = clipped(ins.bytes, 128) });
        next += 1;
    }
    try j.endArray();
    try j.endObject();
    try j.objectField("instruction_count");
    try j.write(next - start);
    try j.objectField("total_instructions");
    try j.write(if (q.include) snap.instructions.len else null);
    return cursor(j, next, snap.instructions.len, truncated);
}

pub fn targetResult(a: A, j: *Json, w: *const W, q: *const analysis.Query, t: analysis.Target) !void {
    if (q.tool == .lookup_funcs) {
        const found = if (t.address) |addr| mcp.containing(w, addr) else null;
        return j.write(.{ .query = t.name, .@"fn" = if (found) |f| analysis.functionInfo(w, f) else null, .@"error" = if (found == null) @as(?[]const u8, "Not found") else null });
    }
    const addr = t.address orelse return j.write(.{ .addr = t.name, .@"error" = "UnknownAddress" });
    if (q.tool == .get_string) {
        const page = w.cached(.strings) orelse return error.NotCached;
        const entry = @import("strings.zig").lookup(page, addr) orelse return j.write(.{ .addr = t.name, .value = null, .@"error" = "No string at address" });
        const value = clipped(entry.text, 2048);
        return j.write(.{ .addr = t.name, .value = value, .truncated = value.len != entry.text.len });
    }
    const refs = q.tool == .xrefs_to;
    const incoming = if (refs) mcp.references(w, addr) else null;
    if (refs and incoming == null) {
        if (q.len == 1) return error.NotCached;
        return j.write(.{ .addr = t.name, .xrefs = null, .@"error" = "NotCached" });
    }
    const owner = if (refs) null else mcp.containing(w, addr) orelse return j.write(.{ .addr = t.name, .callees = null, .@"error" = "No function found" });
    try j.beginObject();
    try j.objectField("addr");
    try j.write(t.name);
    try j.objectField(if (refs) "xrefs" else "callees");
    try j.beginArray();
    const before = j.writer.end;
    var n: usize = 0;
    var more = false;
    if (incoming) |rows| {
        for (rows) |r| {
            if (n == q.take or j.writer.end - before >= 8192) {
                more = true;
                break;
            }
            try j.write(.{ .addr = mcp.hex(r.address), .type = clipped(r.kind, 64), .@"fn" = if (r.from_function) |f| analysis.functionInfo(w, f) else null });
            n += 1;
        }
    } else {
        const page = w.cached(.calls) orelse return error.NotCached;
        var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer seen.deinit(a);
        for (page.calls) |edge| {
            if (edge.from != owner.?.address or (try seen.getOrPut(a, edge.to)).found_existing) continue;
            if (n == q.take or j.writer.end - before >= 8192) {
                more = true;
                break;
            }
            const dest = mcp.containing(w, edge.to);
            try j.write(.{ .addr = mcp.hex(edge.to), .name = if (dest) |f| clipped(w.book.name(f), 256) else null, .type = @as([]const u8, if (dest != null) "internal" else "unknown"), .site = mcp.hex(edge.site) });
            n += 1;
        }
    }
    try j.endArray();
    if (refs) {
        try j.objectField("xref_count");
        try j.write(n);
    }
    try j.objectField("more");
    try j.write(more);
    try j.endObject();
}
