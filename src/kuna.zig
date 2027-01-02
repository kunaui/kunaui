const std = @import("std");
const patched = @import("patch_decompile.zig");
const source = @import("source.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

// 样例随程序分发，后端按普通文件读取。
pub fn examplePath(a: Allocator, io: Io) ![]const u8 {
    const bytes = @embedFile("example");
    const path = try @import("desktop_paths.zig").file(a, .cache, "fields_x86_64.so");
    errdefer a.free(path);
    const cwd = Io.Dir.cwd();
    if (cwd.readFileAlloc(io, path, a, .limited(bytes.len + 1))) |existing| {
        defer a.free(existing);
        if (std.mem.eql(u8, bytes, existing)) return path;
    } else |err| switch (err) {
        error.FileNotFound, error.StreamTooLong => {},
        else => return err,
    }
    var file = try cwd.createFileAtomic(io, path, .{ .make_path = true, .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.replace(io);
    return path;
}
pub const Kind = enum {
    functions,
    assembly,
    pseudocode,
    references,
    graph,
    strings,
    hex,
    object,
    calls,

    pub fn global(kind: Kind) bool {
        return switch (kind) {
            .functions, .strings, .object, .calls => true,
            else => false,
        };
    }
};

pub const Call = struct { from: u64, to: u64, site: u64 };
pub const Item = struct {
    name: []const u8,
    address: ?u64,
    size: u64,
    detail: []const u8,
    code: bool,
};
pub const VSlot = struct { address: u64, target: ?u64, name: []const u8 };
pub const VBase = struct { name: []const u8, rtti: ?u64, offset: ?i64, virtual: bool };
pub const VTable = struct {
    name: []const u8,
    abi: []const u8,
    address: u64,
    offset: ?i64,
    rtti: ?u64,
    slots: []const VSlot,
    type_id: ?u64 = null,
    bases: []const VBase = &.{},
};
pub const VPosition = struct { table: u32, slot: u32, count: u32 = 1 };

pub const ObjcClass = struct { name: []const u8, address: u64, methods: []const ObjcMethod };
pub const ObjcMethod = struct { selector: []const u8, class_method: bool, imp: u64, selector_va: u64 };
pub const CodeModule = struct { name: []const u8, methods: []const u64 };
pub const Object = struct {
    format: []const u8,
    arch: []const u8,
    image_base: ?u64 = null,
    imports: []const Item,
    exports: []const Item,
    sections: []const Item,
    symbols: []const Item,
    // 旧库未建立虚表索引，空数组表示已分析。
    vtables: ?[]const VTable = null,
    vtable_revision: u8 = 0,
    objc: ?[]const ObjcClass = null,
    il2cpp: ?[]const CodeModule = null,
    il2cpp_runtime: ?@import("il2cpp_types.zig").Runtime = null,
    il2cpp_revision: u8 = 0,
};

pub const Mapping = struct { line_number: usize, addresses: []const u64 };

// 行内保留引擎顺序，反向索引按地址、行号排列。
const Link = struct {
    address: u64,
    line: u32,
    slot: u32,

    fn before(_: void, a: Link, b: Link) bool {
        return if (a.address == b.address) a.line < b.line else a.address < b.address;
    }

    fn byAddress(address: u64, item: Link) std.math.Order {
        return std.math.order(address, item.address);
    }

    fn byLine(line: usize, item: Link) std.math.Order {
        return std.math.order(line, @as(usize, item.line));
    }
};

pub const Edge = struct { kind: []const u8, target: ?u64 = null };
pub const Block = struct { start: u64, successors: []const Edge, instructions: []const Instruction };
pub const StringEntry = struct {
    address: u64,
    text: []const u8,
    encoding: []const u8,
    section: ?[]const u8 = null,
    functions: []const Function = &.{},
    xrefs_count: usize = 0,
    // 旧数据库只保存计数，空数组则表示已确定没有引用。
    xrefs: ?[]const Reference = null,
};

pub const Digest = [32]u8;

// 分块读取，避免把整个二进制保留在内存中。
pub fn fingerprint(io: Io, path: []const u8, expected: Stamp) !Digest {
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var hasher = std.crypto.hash.Blake3.init(.{});
    var buf: [64 * 1024]u8 = undefined;
    var offset: u64 = 0;
    while (offset < expected.size) {
        const len = try file.readPositional(io, &.{&buf}, offset);
        if (len == 0) return error.SourceChanged;
        hasher.update(buf[0..len]);
        offset += len;
    }
    if (offset != expected.size or !std.meta.eql(expected, try Stamp.read(io, path))) return error.SourceChanged;
    var digest: Digest = undefined;
    hasher.final(&digest);
    return digest;
}

pub const Stamp = struct {
    size: u64,
    mtime: i96,

    pub fn read(io: Io, path: []const u8) !Stamp {
        const stat = try Io.Dir.cwd().statFile(io, path, .{});
        if (stat.kind != .file) return error.NotRegularFile;
        return .{ .size = stat.size, .mtime = stat.mtime.nanoseconds };
    }
};

pub const Function = struct {
    name: []const u8,
    address: u64,
    size: u64 = 0,
    original_size: ?u64 = null,
    manual: bool = false,
};

pub const Instruction = struct {
    address: u64,
    bytes: []const u8,
    mnemonic: []const u8,
    operands: []const u8,
    ops: ?[]const @import("pcode.zig").Op = null,
};

pub const Reference = struct {
    address: u64,
    kind: []const u8,
    instruction: []const u8,
    from_function: ?Function = null,
};

pub const Request = struct {
    path: []const u8,
    kind: Kind,
    address: u64 = 0,
    size: u64 = 0,
    stamp: ?Stamp = null,
    edits: []const source.Edit = &.{},
    extent: ?u64 = null,
    slice: ?@import("macho_slice.zig").Arch = null,
};

// 重编译后内存地址可复用，游标只认原来那一版。
var next_generation: std.atomic.Value(usize) = .init(1);

// 字符串和解析结果随快照一起释放。
pub const Snapshot = struct {
    patch_view: ?*Snapshot = null,
    patch_revision: ?u64 = null,
    patch_pending: bool = false,
    patch_origin: ?patched.Origin = null,
    patch_shift: u64 = 0,
    arena: std.heap.ArenaAllocator,
    readers: usize = 0,
    digest: ?Digest = null,
    offline: bool = false,
    request: Request,
    problem: ?[]const u8 = null,
    functions: []const Function = &.{},
    instructions: []const Instruction = &.{},
    arrows: @import("jump_arrows.zig").Arrows = .{},
    code: []const u8 = "",
    restored_edits: usize = 0,
    managed_stamp: ?u64 = null,
    generation: usize = 0,
    lines: []const []const u8 = &.{},
    mappings: []const Mapping = &.{},
    links: []const Link = &.{},
    index: source.Index = .{},
    stack: ?[]const source.StackSlot = null,
    folds: @import("source_folds.zig").State = .{},
    hex: []const u8 = "",
    start: u64 = 0,
    references: []const Reference = &.{},
    blocks: []const Block = &.{},
    strings: []const StringEntry = &.{},
    native_strings: ?[]const StringEntry = null,
    string_views: [3]?*Snapshot = @splat(null),
    object: ?Object = null,
    virtual_methods: std.AutoHashMapUnmanaged(u64, VPosition) = .empty,
    objc_labels: std.AutoHashMapUnmanaged(u64, []const u8) = .empty,
    adrl: @import("adrl.zig").Index = .{},
    calls: []const Call = &.{},
    switches: ?[]const @import("switches.zig").Table = null,
    truncated: bool = false,
    columns: usize = 0,

    // 仅在主线程借还，后台读取期间保留旧页。
    pub fn retain(self: *Snapshot) void {
        self.readers += 1;
    }
    pub fn destroy(self: *Snapshot) void {
        if (self.readers != 0) {
            self.readers -= 1;
            return;
        }
        if (self.patch_view) |view| view.destroy();
        const gpa = self.arena.child_allocator;
        self.arena.deinit();
        gpa.destroy(self);
    }

    pub fn instructionAt(self: *const Snapshot, address: u64) ?usize {
        var lo: usize = 0;
        var hi = self.instructions.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const ins = self.instructions[mid];
            if (address < ins.address) {
                hi = mid;
            } else if (address - ins.address < ins.bytes.len / 2) {
                return mid;
            } else lo = mid + 1;
        }
        return null;
    }

    fn rowOrder(number: usize, item: Mapping) std.math.Order {
        return std.math.order(number, item.line_number);
    }

    fn rowBefore(_: void, a: Mapping, b: Mapping) bool {
        return a.line_number < b.line_number;
    }

    fn indexMappings(self: *Snapshot, rows: []Mapping) !void {
        const a = self.arena.allocator();
        std.mem.sort(Mapping, rows, {}, rowBefore);
        var count_rows: usize = 0;
        var total: usize = 0;
        var start: usize = 0;
        while (start < rows.len) {
            const number = rows[start].line_number;
            var end = start + 1;
            while (end < rows.len and rows[end].line_number == number) end += 1;
            defer start = end;
            if (number == 0 or number > self.lines.len) continue;
            var addresses = rows[start].addresses;
            // 常规映射直接借用解析结果，重复行和乱序地址才需要去重。
            if (end != start + 1 or !strictlyIncreasing(addresses)) {
                var seen: std.array_hash_map.Auto(u64, void) = .empty;
                defer seen.deinit(self.arena.child_allocator);
                for (rows[start..end]) |row| {
                    for (row.addresses) |addr| try seen.put(self.arena.child_allocator, addr, {});
                }
                if (!std.mem.eql(u64, addresses, seen.keys())) addresses = try a.dupe(u64, seen.keys());
            }
            if (addresses.len == 0) continue;
            rows[count_rows] = .{ .line_number = number, .addresses = addresses };
            count_rows += 1;
            total += addresses.len;
        }
        self.mappings = rows[0..count_rows];
        const links = try a.alloc(Link, total);
        var n: usize = 0;
        for (self.mappings) |row| {
            for (row.addresses, 0..) |addr, j| {
                links[n] = .{ .address = addr, .line = @intCast(row.line_number - 1), .slot = @intCast(j) };
                n += 1;
            }
        }
        std.mem.sortUnstable(Link, links, {}, Link.before);
        self.links = links;
    }
    fn strictlyIncreasing(addresses: []const u64) bool {
        for (addresses, 0..) |addr, i| if (i > 0 and addr <= addresses[i - 1]) return false;
        return true;
    }
    pub fn sourceLinks(self: *const Snapshot, address: u64) []const Link {
        const lo, const hi = std.sort.equalRange(Link, self.links, address, Link.byAddress);
        return self.links[lo..hi];
    }

    pub fn sourceSlot(self: *const Snapshot, line: usize, address: u64) ?usize {
        const links = self.sourceLinks(address);
        const i = std.sort.binarySearch(Link, links, line, Link.byLine) orelse return null;
        return links[i].slot;
    }

    pub fn sourceRelated(self: *const Snapshot, line: usize, address: u64) bool {
        const links = self.sourceLinks(address);
        const i = std.sort.lowerBound(Link, links, line, Link.byLine);
        return i < links.len and links[i].line <= line + self.folds.hidden(line);
    }

    pub fn sourceLine(self: *const Snapshot, address: u64) ?usize {
        const links = self.sourceLinks(address);
        return if (links.len == 0) null else links[0].line;
    }

    pub fn sourceAddresses(self: *const Snapshot, line: usize) []const u64 {
        if (line >= self.lines.len) return &.{};
        const i = std.sort.binarySearch(Mapping, self.mappings, line + 1, rowOrder) orelse return &.{};
        return self.mappings[i].addresses;
    }

    // 折叠行代表整个区间，跳过中间没有映射的源码行。
    pub fn mappingsIn(self: *const Snapshot, first: usize, last: usize) []const Mapping {
        const lo = std.sort.lowerBound(Mapping, self.mappings, first + 1, rowOrder);
        const hi = std.sort.upperBound(Mapping, self.mappings, last + 1, rowOrder);
        return self.mappings[lo..hi];
    }

    pub fn count(self: *const Snapshot) usize {
        return switch (self.request.kind) {
            .functions => self.functions.len,
            .assembly => self.instructions.len,
            .pseudocode => self.lines.len,
            .references => self.references.len,
            .graph => self.blocks.len,
            .strings => self.strings.len,
            .calls => self.calls.len,
            .object => if (self.object) |o| o.imports.len + o.exports.len + o.sections.len + o.symbols.len else 0,
            .hex => self.hex.len / 2,
        };
    }

    pub fn encode(self: *const Snapshot, a: Allocator) ![]const u8 {
        const json = std.json.Stringify.valueAlloc;
        return switch (self.request.kind) {
            .functions => json(a, .{ .functions = self.functions, .cleared = self.functions.len == 0 }, .{ .emit_null_optional_fields = false }),
            .assembly => json(a, .{ .instructions = self.instructions, .truncated = self.truncated }, .{ .emit_null_optional_fields = false }),
            .pseudocode => json(a, .{ .functions = .{.{ .code = self.code, .line_mappings = self.mappings, .tokens = self.index.tokens, .stack = self.stack }}, .edits = self.request.edits, .legacy_edits = self.restored_edits, .managed_stamp = self.managed_stamp }, .{ .emit_null_optional_fields = false }),
            .hex => json(a, .{ .hex = self.hex, .start = self.start, .truncated = self.truncated }, .{}),
            .references => json(a, .{ .xrefs = self.references }, .{}),
            .graph => json(a, .{ .blocks = self.blocks, .complete = !self.truncated }, .{}),
            .strings => json(a, .{ .strings = self.native_strings orelse self.strings }, .{ .emit_null_optional_fields = false }),
            .object => json(a, self.object.?, .{}),
            .calls => json(a, .{ .calls = self.calls, .switches = self.switches }, .{}),
        };
    }

    pub fn restore(gpa: Allocator, req: Request, payload: []const u8) !*Snapshot {
        const snap = try gpa.create(Snapshot);
        snap.* = .{ .arena = .init(gpa), .request = req };
        errdefer snap.destroy();
        const a = snap.arena.allocator();
        snap.request.path = try a.dupe(u8, req.path);
        try snap.decode(payload);
        if (snap.problem != null) return error.InvalidSnapshot;
        return snap;
    }

    fn parse(self: *Snapshot, comptime T: type, bytes: []const u8) !T {
        return std.json.parseFromSliceLeaky(T, self.arena.allocator(), bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    }

    pub fn setReferences(self: *Snapshot, refs: []const Reference) void {
        self.references = refs;
        self.columns = 0;
        for (refs) |ref| {
            const name_len = if (ref.from_function) |f| f.name.len else 0;
            self.columns = @max(self.columns, name_len + ref.instruction.len + 5);
        }
    }

    fn rejectLocal(self: *Snapshot, err: anyerror) void {
        self.problem = @import("local_rewrite.zig").message(err);
    }
    fn decode(self: *Snapshot, bytes: []const u8) !void {
        self.generation = next_generation.fetchAdd(1, .monotonic);
        switch (self.request.kind) {
            .functions => {
                const doc = try self.parse(struct { functions: []Function, cleared: bool = false }, bytes);
                self.functions = doc.functions;
                if (doc.functions.len == 0 and !doc.cleared) self.problem = "没有发现函数，请检查文件格式和架构。";
            },
            .assembly => {
                const doc = try self.parse(struct { instructions: []Instruction, truncated: bool = false }, bytes);
                self.instructions = doc.instructions;
                self.arrows = try .build(self);
                self.adrl = try .build(self);
                for (self.instructions) |ins| self.columns = @max(self.columns, ins.operands.len + 6);
                self.truncated = doc.truncated;
            },
            .pseudocode => {
                const Record = struct {
                    code: ?[]const u8 = null,
                    @"error": ?[]const u8 = null,
                    line_mappings: ?[]Mapping = null,
                    tokens: ?[]source.Token = null,
                    variables: ?[]source.StackSlot = null,
                    stack_objects: ?[]source.StackSlot = null,
                    stack: ?[]source.StackSlot = null,
                };
                const doc = try self.parse(struct { functions: []Record, edits: ?[]const source.Edit = null, legacy_edits: ?usize = null, managed_stamp: ?u64 = null }, bytes);
                if (doc.managed_stamp) |stamp| self.managed_stamp = stamp;
                if (doc.edits) |edits| {
                    try source.validate(edits);
                    self.request.edits = edits;
                    self.restored_edits = doc.legacy_edits orelse edits.len;
                    if (self.restored_edits > source.limit) return error.InvalidSnapshot;
                }
                if (doc.functions.len == 0) return error.MissingFunction;
                const record = doc.functions[0];
                self.code = record.code orelse {
                    self.problem = record.@"error" orelse "Kuna 未返回伪代码。";
                    return;
                };
                var lines: std.ArrayList([]const u8) = .empty;
                var iter = std.mem.splitScalar(u8, std.mem.trim(u8, self.code, "\r\n"), '\n');
                while (iter.next()) |line| try lines.append(self.arena.allocator(), std.mem.trimEnd(u8, line, "\r"));
                self.lines = lines.items;
                // Mach-O header growth moves addresses in the analysis copy only.
                if (self.patch_shift != 0) {
                    if (record.line_mappings) |rows| for (rows) |*row| {
                        const addresses = try self.arena.allocator().dupe(u64, row.addresses);
                        for (addresses) |*address| address.* -|= self.patch_shift;
                        row.addresses = addresses;
                    };
                    if (record.tokens) |tokens| for (tokens) |*t| {
                        if (t.address) |*addr| addr.* -|= self.patch_shift;
                        if (t.function) |*addr| addr.* -|= self.patch_shift;
                        if (t.global) |*addr| addr.* -|= self.patch_shift;
                    };
                }
                if (record.line_mappings) |rows| try self.indexMappings(rows);
                self.index = try source.Index.build(self.arena.allocator(), self, record.tokens orelse &.{});
                if (doc.edits == null) @import("local_rewrite.zig").replay(self) catch |err| return self.rejectLocal(err);
                self.stack = record.stack orelse try source.StackSlot.collect(self.arena.allocator(), record.variables, record.stack_objects);
                self.folds = try .build(self.arena.allocator(), self.lines);
                for (self.lines) |line| self.columns = @max(self.columns, line.len + 2);
            },
            .hex => {
                const doc = try self.parse(struct { start: u64, hex: []const u8, truncated: bool = false }, bytes);
                if (doc.hex.len % 2 != 0 or doc.start > std.math.maxInt(u64) -| (doc.hex.len / 2 -| 1)) return error.InvalidByteRange;
                for (doc.hex) |ch| if (!std.ascii.isHex(ch)) return error.InvalidByteRange;
                self.hex = doc.hex;
                self.start = doc.start;
                self.truncated = doc.truncated;
            },
            .graph => {
                const doc = try self.parse(struct { blocks: []Block, complete: bool }, bytes);
                if (doc.blocks.len == 0) return error.NoBasicBlocks;
                for (doc.blocks) |block| {
                    if (block.instructions.len == 0 or block.instructions[0].address != block.start) return error.InvalidBlock;
                }
                self.blocks = doc.blocks;
                self.truncated = !doc.complete;
            },
            .object => {
                var obj = try self.parse(Object, bytes);
                // 旧引擎对 Mach-O 一律返回空表，允许重新建立索引。
                if (obj.vtable_revision == 0 and std.mem.eql(u8, obj.format, "MachO") and obj.vtables != null and obj.vtables.?.len == 0) obj.vtables = null;
                const a = self.arena.allocator();
                // 多个类可共享实现，反查默认定位首个槽位。
                for (obj.vtables orelse &.{}, 0..) |table, i| {
                    for (table.slots, 0..) |slot, j| {
                        const target = slot.target orelse continue;
                        const pos = try self.virtual_methods.getOrPut(a, target);
                        if (pos.found_existing) {
                            pos.value_ptr.count += 1;
                        } else pos.value_ptr.* = .{ .table = @intCast(i), .slot = @intCast(j) };
                    }
                }
                try @import("objc.zig").index(a, &self.objc_labels, obj.objc orelse &.{});
                self.object = obj;
            },
            .calls => try @import("switches.zig").decode(self, bytes),
            .strings => {
                const doc = try self.parse(struct { strings: []StringEntry }, bytes);
                for (doc.strings) |*item| {
                    if (item.xrefs) |refs| item.xrefs_count = refs.len;
                }
                self.strings = doc.strings;
            },
            .references => {
                const doc = try self.parse(struct { xrefs: []Reference }, bytes);
                self.setReferences(doc.xrefs);
            },
        }
    }

    pub fn readObject(gpa: Allocator, io: Io, path: []const u8) !*Snapshot {
        const stamp = try Stamp.read(io, path);
        const snap = try gpa.create(Snapshot);
        snap.* = .{ .arena = .init(gpa), .request = .{ .kind = .object, .path = path } };
        errdefer snap.destroy();
        try snap.execute(io, .{}, null);
        if (snap.problem != null) return error.InvalidNative;
        if (!std.meta.eql(stamp, try Stamp.read(io, path))) return error.SourceChanged;
        return snap;
    }
    fn execute(self: *Snapshot, io: Io, library: source.Declarations, input: ?patched.Input) !void {
        const a = self.arena.allocator();
        if (self.request.kind == .functions) {
            self.request.path = try Io.Dir.cwd().realPathFileAlloc(io, self.request.path, a);
            self.request.stamp = try Stamp.read(io, self.request.path);
            self.digest = try fingerprint(io, self.request.path, self.request.stamp.?);
        } else if (self.request.stamp) |expected| {
            const actual = Stamp.read(io, self.request.path) catch return error.SourceUnavailable;
            if (!std.meta.eql(actual, expected)) return error.SourceChanged;
        }
        const req = self.request;
        const scratch = self.arena.child_allocator;
        const decls = if (req.kind == .pseudocode) library.prepared(req.address, req.edits, &self.managed_stamp) else library;
        const result = if (input) |patches| try patches.analyze(scratch, io, self, decls) else try @import("worker_process.zig").analyze(scratch, io, req, decls);
        defer scratch.free(result.stdout);
        defer scratch.free(result.stderr);
        if (!result.term.success()) {
            if (req.kind == .pseudocode and (req.edits.len != 0 or library.text.len != 0 or library.globals.len != 0)) {
                const Outcome = struct { status: []const u8, detail: ?[]const u8 = null };
                const rejected = self.parse(struct { assertions: []const Outcome }, result.stdout) catch null;
                if (rejected) |doc| for (doc.assertions) |item| {
                    if (!std.mem.eql(u8, item.status, "rejected")) continue;
                    self.problem = try std.fmt.allocPrint(a, "修改未应用 · {s}", .{item.detail orelse "Kuna 拒绝了该声明。"});
                    return;
                };
            }
            if (req.kind == .graph) {
                const partial = self.parse(struct { instruction_count: usize = 0 }, result.stdout) catch null;
                if (partial != null and partial.?.instruction_count > 0) return self.decode(result.stdout);
            }
            const doc = self.parse(struct { @"error": ?[]const u8 = null }, result.stdout) catch null;
            const err = std.mem.trim(u8, result.stderr, " \r\n\t");
            self.problem = (if (doc) |d| d.@"error" else null) orelse if (err.len > 0 and std.unicode.utf8ValidateSlice(err)) try a.dupe(u8, err) else "Kuna 进程异常退出。";
            return;
        }
        if (req.kind == .functions and !std.meta.eql(req.stamp.?, try Stamp.read(io, req.path))) return error.SourceChanged;
        try self.decode(result.stdout);
        if (input == null and self.managed_stamp != null and decls.automatic == null and self.problem == null) try @import("structure_inference.zig").refine(self, io, decls);
    }
};

pub const Engine = struct {
    gpa: Allocator,
    io: Io,
    task: ?Io.Future(*Snapshot) = null,
    ready: std.atomic.Value(bool) = .init(false),

    // 类型库在任务完成或取消前保持不变。
    pub fn start(self: *Engine, req: Request, library: source.Declarations) !void {
        return self.launch(req, library, null, null);
    }

    pub fn startPatched(self: *Engine, w: *const @import("workspace.zig").Workspace, raw: *const Snapshot) !void {
        const input = try patched.Input.capture(self.gpa, w, raw);
        errdefer input.storage.deinit();
        var req = raw.request;
        req.path = input.source.path;
        req.stamp = input.source.stamp;
        req.slice = input.source.slice;
        // Old local-variable assertions identify values that may no longer exist.
        req.edits = &.{};
        for (raw.request.edits, 0..) |e, i| if (e.kind == .prototype) {
            req.edits = raw.request.edits[i..][0..1];
        };
        try self.launch(req, w.types.declarations(w), input, .{ .generation = raw.generation, .revision = w.arm_edit.patches.revision });
    }

    fn launch(self: *Engine, req: Request, library: source.Declarations, input: ?patched.Input, origin: ?patched.Origin) !void {
        self.cancel();
        const snap = try self.gpa.create(Snapshot);
        snap.* = .{ .arena = .init(self.gpa), .request = req, .patch_origin = origin };
        errdefer snap.destroy();
        snap.request.path = try snap.arena.allocator().dupe(u8, req.path);
        if (req.edits.len > 0) snap.request.edits = try source.Edit.clone(snap.arena.allocator(), req.edits);
        self.ready.store(false, .release);
        self.task = try self.io.concurrent(run, .{ self, snap, library, input });
    }

    fn run(self: *Engine, snap: *Snapshot, library: source.Declarations, input: ?patched.Input) *Snapshot {
        defer if (input) |p| p.storage.deinit();
        snap.execute(self.io, library, input) catch |err| {
            snap.offline = err == error.SourceUnavailable or err == error.SourceChanged;
            snap.problem = switch (err) {
                error.FileNotFound => "找不到文件，请检查输入路径。",
                error.SourceUnavailable => "原文件不可用，只能浏览已保存的分析结果。",
                error.SourceChanged => "原文件已更改，请重新打开原文件进行分析。",
                error.NoBasicBlocks => "此地址没有可显示的基本块。",
                error.Timeout => "分析超时，请尝试较小的文件。",
                else => @errorName(err),
            };
        };
        self.ready.store(true, .release);
        return snap;
    }

    // 只在完成后取结果，切换文件时回收旧任务。
    pub fn take(self: *Engine) ?*Snapshot {
        if (self.task) |*task| {
            if (!self.ready.load(.acquire)) return null;
            const snap = task.await(self.io);
            self.task = null;
            return snap;
        }
        return null;
    }

    pub fn cancel(self: *Engine) void {
        if (self.task) |*task| {
            task.cancel(self.io).destroy();
            self.task = null;
        }
    }
};
