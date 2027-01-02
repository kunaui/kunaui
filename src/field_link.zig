const std = @import("std");
const source = @import("source.zig");
const fields = @import("fields.zig");
const Record = @import("struct_editor.zig").Record;
const layout = @import("type_layout.zig");
const W = @import("workspace.zig").Workspace;
const Page = @import("kuna.zig").Snapshot;
const eql = std.mem.eql;

pub fn targetAbi(w: *const W) ?layout.Abi {
    const page = w.cached(.object) orelse return null;
    const obj = page.object orelse return null;
    return layout.Abi.detect(obj.format, obj.arch);
}

pub const Definition = struct {
    tag: []const u8,
    member: layout.Member,
    is_union: bool,

    fn find(library: []const u8, owner: fields.Receiver, name: []const u8) ?Definition {
        const record = owner.record(library) orelse return null;
        const member = record.member(name) orelse return null;
        return .{ .tag = record.name, .member = member, .is_union = record.is_union };
    }
};

// 保留源码里的类型名供显示，匹配和跳转用声明的名称。
pub const Link = struct {
    owner: []const u8,
    name: []const u8,
    definition: ?Definition,

    pub fn structure(link: Link) ?Definition {
        const def = link.definition orelse return null;
        return if (def.is_union) null else def;
    }

    pub fn matches(link: Link, index: *const source.Index, token: usize, library: []const u8, name: []const u8) bool {
        if (!index.tokens[token].is("field") or !eql(u8, name, link.name)) return false;
        const owner = fields.memberType(index.*, token, library) orelse return false;
        if (eql(u8, owner, link.owner)) return true;
        const def = link.definition orelse return false;
        const other = Record.find(library, owner) orelse return false;
        return other.is_union == def.is_union and eql(u8, def.tag, other.name);
    }
};

pub fn resolve(index: *const source.Index, token: usize, library: []const u8) ?Link {
    if (token >= index.tokens.len or !index.tokens[token].is("field")) return null;
    const name = index.tokens[token].text;
    const owner = fields.receiver(index.*, token, library) orelse return null;
    return .{ .owner = owner.name, .name = name, .definition = Definition.find(library, owner, name) };
}

pub fn displayName(w: *const W, page: *const Page, token: usize) []const u8 {
    const item = w.union_choice.member(page, token, w.types.text) orelse return page.index.tokens[token].text;
    return layout.fieldName(item.name);
}

pub fn displayed(w: *const W, page: *const Page, token: usize) ?Link {
    var link = resolve(&page.index, token, w.types.text) orelse return null;
    if (link.definition == null) {
        if (w.types.managed.definitions.get(link.owner)) |decl| return resolve(&page.index, token, decl);
    }
    if (w.union_choice.member(page, token, w.types.text)) |item| {
        link.name = layout.fieldName(item.name);
        link.definition.?.member = item;
    }
    return link;
}

// 仅缓存数字，临时布局随本帧释放。未知的前置成员会截断可计算的范围。
pub const Measurement = struct {
    abi: ?layout.Abi = null,
    slot: ?layout.Slot = null,

    pub fn calculate(arena: std.mem.Allocator, abi: ?layout.Abi, library: []const u8, def: Definition) Measurement {
        const target = abi orelse return .{};
        var result = Measurement{ .abi = target };
        if (def.is_union) return result;
        const records = layout.index(arena, target, library) catch |err| switch (err) {
            error.OutOfMemory => @panic("OOM"),
            else => return result,
        };
        const record = records.getPtr(def.tag) orelse return result;
        result.slot = record.slots.get(layout.fieldName(def.member.name));
        return result;
    }
};
