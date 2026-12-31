const std = @import("std");
const Snapshot = @import("kuna.zig").Snapshot;
const links = @import("field_link.zig");
const a = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;

const library =
    \\struct Other { long count; };
    \\struct Packet { char tag; long count; unsigned int counts[3]; };
    \\typedef struct Packet Header;
    \\typedef Header Alias;
    \\struct Batch { Header entries[2]; };
;

// 同一行、同一指令里有两次对 Packet.count 的访问，以及同名的其他结构体字段和参数。
const code =
    \\{"functions":[{"code":"long sum(const Alias *p, Batch *b, Other *o, long count)\np->count = b->entries[1].count + o->count + count;\nreturn p->counts[0];\nunknown()->count;","tokens":[
    \\ {"kind":"type","text":"long "},{"kind":"function","text":"sum"},{"kind":"operator","text":"("},
    \\ {"kind":"type","text":"const Alias *"},{"kind":"parameter","decl":"parameter","text":"p"},{"kind":"text","text":", "},
    \\ {"kind":"type","text":"Batch *"},{"kind":"parameter","decl":"parameter","text":"b"},{"kind":"text","text":", "},
    \\ {"kind":"type","text":"Other *"},{"kind":"parameter","decl":"parameter","text":"o"},{"kind":"text","text":", "},
    \\ {"kind":"type","text":"long "},{"kind":"parameter","decl":"parameter","text":"count"},{"kind":"operator","text":")"},{"kind":"newline","text":"\n"},
    \\ {"kind":"parameter","text":"p"},{"kind":"operator","text":"->"},{"kind":"field","text":"count","address":4100},{"kind":"text","text":" = "},
    \\ {"kind":"parameter","text":"b"},{"kind":"operator","text":"->"},{"kind":"field","text":"entries"},
    \\ {"kind":"operator","text":"["},{"kind":"number","text":"1"},{"kind":"operator","text":"]"},{"kind":"operator","text":"."},{"kind":"field","text":"count","address":4100},
    \\ {"kind":"text","text":" + "},{"kind":"parameter","text":"o"},{"kind":"operator","text":"->"},{"kind":"field","text":"count","address":4100},
    \\ {"kind":"text","text":" + "},{"kind":"parameter","text":"count","address":4100},{"kind":"operator","text":";"},{"kind":"newline","text":"\n"},
    \\ {"kind":"keyword","text":"return "},{"kind":"parameter","text":"p"},{"kind":"operator","text":"->"},{"kind":"field","text":"counts","address":4104},
    \\ {"kind":"operator","text":"["},{"kind":"number","text":"0"},{"kind":"operator","text":"]"},{"kind":"operator","text":";"},{"kind":"newline","text":"\n"},
    \\ {"kind":"function","text":"unknown"},{"kind":"operator","text":"("},{"kind":"operator","text":")"},{"kind":"operator","text":"->"},
    \\ {"kind":"field","text":"count","address":4108},{"kind":"operator","text":";"}],
    \\ "line_mappings":[{"line_number":2,"addresses":[4096,4100]},{"line_number":3,"addresses":[4104]},{"line_number":4,"addresses":[4108]}]}]}
;

const path = "packet.so";
const request = @import("kuna.zig").Request{ .kind = .pseudocode, .path = path, .address = 4096 };

test "字段布局遵循目标 ABI，未知前缀、重复成员和不完整别名不会误定位" {
    const page = try Snapshot.restore(a, request, code);
    defer page.destroy();
    const idx = &page.index;
    const token = idx.members[0].token;
    const link = links.resolve(idx, token, library).?;
    const def = link.structure().?;
    try equal("Packet", def.tag);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const pe = links.Measurement.calculate(arena.allocator(), .llp64, library, def).slot.?;
    try expect(pe.offset == 4 and pe.size.bytes == 4 and pe.padding == 3);
    const array = links.resolve(idx, idx.members[4].token, library).?.structure().?;
    const slot = links.Measurement.calculate(arena.allocator(), .lp64, library, array).slot.?;
    try expect(slot.offset == 16 and slot.size.bytes == 12 and slot.size.alignment == 4);
    const partial = "struct Alias { Unknown head; long count; };";
    const known = links.resolve(idx, token, partial).?.structure().?;
    try expect(links.Measurement.calculate(arena.allocator(), .lp64, partial, known).slot == null);
    for ([_][]const u8{
        "struct Alias { long counts; };",
        "struct Alias { int count; long count; };",
        "struct Alias { long count; }; struct Alias { int count; };",
        "typedef struct Packet Alias; struct Other { long count; };",
        "union Alias { long count; int tag; };",
    }) |invalid| try expect(links.resolve(idx, token, invalid).?.structure() == null);
    try expect(links.resolve(idx, idx.members[5].token, library) == null);
    try expect(links.resolve(idx, idx.tokens.len, library) == null);
    try expect(links.resolve(idx, token - 2, library) == null);
}
