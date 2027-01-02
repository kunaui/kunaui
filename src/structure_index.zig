const std = @import("std");
const source = @import("source.zig");
const layout = @import("type_layout.zig");
const A = std.mem.Allocator;
const eql = std.mem.eql;

pub const Field = struct {
    name: []const u8,
    offset: u64,
    width: u64,
    target: []const u8,
    pointer: bool,
    array: bool,
    header: bool,
};

pub const Model = struct {
    name: []const u8,
    fields: []const Field,
    inherited: bool = false,

    pub fn at(model: Model, offset: u64) ?Field {
        var lo: usize = 0;
        var hi = model.fields.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const field = model.fields[mid];
            if (offset == field.offset) return field;
            if (offset < field.offset) hi = mid else lo = mid + 1;
        }
        return null;
    }
};

// 旧库未保存继承边。只有完整字段声明相同且符号表中能确定唯一声明者时才合并。
pub fn legacyOwners(a: A, temp: A, catalog: anytype, images: []const @import("il2cpp_symbols.zig").Image) ![]const []const u8 {
    var owners: std.StringHashMapUnmanaged(?[]const u8) = .empty;
    for (images) |image| {
        const details = image.details orelse continue;
        const seen = try temp.alloc(bool, details.layouts.len);
        @memset(seen, false);
        for (image.names, details.slots) |method, slot| {
            if (method.len == 0 or seen[slot.owner]) continue;
            seen[slot.owner] = true;
            const end = std.mem.find(u8, method, "::") orelse continue;
            if (end > 96) continue;
            var buf: [98]u8 = undefined;
            for (method[0..end], 0..) |ch, i| buf[i] = if (std.ascii.isAlphanumeric(ch)) ch else '_';
            @memcpy(buf[end..][0..2], "_o");
            const line = catalog.definitions.get(buf[0 .. end + 2]) orelse continue;
            const record = layout.Structure.parse(line) orelse continue;
            const tail = std.mem.trimEnd(u8, record.body, "; ");
            const last = layout.member(if (std.mem.findScalarLast(u8, tail, ';')) |at| tail[at + 1 ..] else tail) orelse continue;
            for (details.layouts[slot.owner].fields) |f| {
                if (f.storage != .instance) continue;
                const pos = std.mem.findScalarLast(u8, f.declaration, ' ') orelse continue;
                if (!eql(u8, f.declaration[pos + 1 ..], last.name)) continue;
                const entry = try owners.getOrPut(temp, record.body);
                entry.value_ptr.* = if (entry.found_existing) null else record.name;
                break;
            }
        }
    }
    var result: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, catalog.text, '\n');
    while (lines.next()) |line| {
        const record = layout.Structure.parse(line) orelse continue;
        const owner = (owners.get(record.body) orelse continue) orelse continue;
        if (!eql(u8, owner, record.name)) try result.append(temp, record.name);
    }
    return a.dupe([]const u8, result.items);
}

// 只记录字段起点和单个元素大小，不展开数组。切片与声明共用生命周期。
pub const Index = struct {
    records: std.array_hash_map.String(Model) = .empty,
    abi: ?layout.Abi = null,

    fn add(index: *Index, a: A, types: *const layout.Types, record: layout.Structure, managed: bool) !?layout.Size {
        var row: layout.Layout = .{};
        const fields = try a.alloc(Field, record.count);
        var n: usize = 0;
        var it = std.mem.tokenizeScalar(u8, record.body, ';');
        while (it.next()) |raw| {
            const member = layout.member(raw) orelse return null;
            const slot = row.add(types, member.kind, member.name) orelse return null;
            const name = layout.fieldName(member.name);
            if (managed and std.mem.startsWith(u8, name, "_pad")) continue;
            const pointer = std.mem.endsWith(u8, member.kind, "*");
            const array = name.len != member.name.len;
            const target = if (pointer) std.mem.trimEnd(u8, member.kind[0 .. member.kind.len - 1], " ") else "";
            fields[n] = .{
                .name = name,
                .offset = slot.offset,
                .width = if (array) (types.resolve(member.kind, "") orelse return null).bytes else slot.size.bytes,
                .target = if (std.mem.startsWith(u8, target, "struct ")) target[7..] else target,
                .pointer = pointer,
                .array = array,
                .header = managed and (eql(u8, name, "klass") or eql(u8, name, "monitor")),
            };
            n += 1;
        }
        const size = (row.finish(types.abi) orelse return null).size;
        const entry = try index.records.getOrPut(a, record.name);
        entry.value_ptr.* = .{ .name = record.name, .fields = if (entry.found_existing) &.{} else fields[0..n] };
        return size;
    }

    pub fn managedIndex(a: A, temp: A, abi: layout.Abi, text: []const u8, inherited: []const []const u8) !Index {
        var index: Index = .{ .abi = abi };
        var types: layout.Types = .{ .abi = abi };
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        try index.records.ensureTotalCapacity(a, std.mem.countScalar(u8, text, '\n') + 1);
        while (lines.next()) |line| {
            const record = layout.Structure.parse(line) orelse continue;
            const size = try index.add(a, &types, record, true);
            try types.tags.put(temp, record.name, size);
        }
        for (inherited) |name| {
            if (index.records.getPtr(name)) |model| model.inherited = true;
        }
        return index;
    }

    pub fn localIndex(a: A, types: *const layout.Types, text: []const u8) !Index {
        var index: Index = .{ .abi = types.abi };
        for (try source.declarations(a, text)) |decl| {
            if (layout.Structure.parse(decl)) |record| {
                _ = try index.add(a, types, record, false);
            } else if (std.mem.startsWith(u8, decl, "typedef struct ")) {
                const open = std.mem.findScalar(u8, decl, '{') orelse continue;
                const close = std.mem.findScalarLast(u8, decl, '}') orelse continue;
                if (close < open) continue;
                const tag = std.mem.trim(u8, decl[15..open], " ");
                const alias = std.mem.trim(u8, decl[close + 1 ..], " ;");
                const name = if (tag.len == 0) alias else tag;
                if (!source.identifier(name)) continue;
                const body = decl[open + 1 .. close];
                _ = try index.add(a, types, .{ .name = name, .body = body, .count = std.mem.countScalar(u8, body, ';') + 1 }, false);
            }
        }
        return index;
    }
};
