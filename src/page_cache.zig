const std = @import("std");
const db = @import("database.zig");
const kuna = @import("kuna.zig");
const A = std.mem.Allocator;
const Snapshot = kuna.Snapshot;
const Kind = kuna.Kind;
pub const Key = struct { kind: Kind, address: u64 };
pub const budgets = [_]u16{ 16, 64, 128, 256, 512 };
pub const default_mib = 128;

// 节点和快照同寿命，哈希表扩容不会移动链表。
const Link = struct {
    node: std.DoublyLinkedList.Node = .{},
    key: Key,
    ref: db.Ref,
    capacity: usize,
    frame: u64,
};

// 访问不改变哈希表结构，遍历中也能按地址查询其他页。
const Slot = struct {
    page: *Snapshot = undefined,
    disk: ?db.Ref = null,
    link: ?*Link = null,
    global_ref: ?db.Ref = null,
    failed: bool = false,
};
const Map = std.AutoHashMapUnmanaged(Key, Slot);
const Store = struct {
    source: ?db.Source = null,
    inventory: *const Snapshot,
    functions: ?db.Ref = null,
    symbols: ?db.Ref = null,
    spill: @import("page_spill.zig").State = .{},
    last_reused: ?usize = null,
    gpa: A,
    remaining: usize = 0,
    bytes: usize = 0,
    broken: usize = 0,
    issue: ?Key = null,
    lru: std.DoublyLinkedList = .{},
    frame: u64 = 1,
    memory: usize = 0,
    evicted: usize = 0,
    flush: bool = false,

    fn track(s: *Store, slot: *Slot, key: Key, ref: db.Ref) void {
        const p = slot.page;
        const link = p.arena.allocator().create(Link) catch @panic("OOM");
        link.* = .{ .key = key, .ref = ref, .frame = s.frame, .capacity = p.arena.queryCapacity() + @sizeOf(Snapshot) };
        s.memory += link.capacity;
        slot.link = link;
        s.lru.append(&link.node);
    }

    fn touch(s: *Store, link: *Link) void {
        link.frame = s.frame;
        if (s.lru.last == &link.node) return;
        s.lru.remove(&link.node);
        s.lru.append(&link.node);
    }

    fn unlink(s: *Store, slot: *Slot) void {
        const link = slot.link orelse return;
        s.memory -= link.capacity;
        s.lru.remove(&link.node);
        slot.link = null;
    }

    fn read(s: *Store, key: Key, ref: db.Ref) !*Snapshot {
        const src = if (ref.temporary) s.spill.source.? else s.source.?;
        const cursor = try src.cursor();
        defer cursor.close();
        const payload = try cursor.read(raw(key, ref));
        const req = s.inventory.request;
        return Snapshot.restore(s.gpa, .{ .kind = key.kind, .address = key.address, .path = req.path, .stamp = req.stamp }, payload);
    }
};

fn raw(key: Key, ref: db.Ref) db.Entry {
    return .{ .kind = @tagName(key.kind), .address = key.address, .ref = ref };
}

pub const Cache = struct {
    map: Map = .empty,
    store: ?*Store = null,
    budget_mib: u16 = default_mib,
    pub const empty: Cache = .{};

    pub fn begin(self: *Cache, a: A, inv: *const Snapshot) void {
        const s = a.create(Store) catch @panic("OOM");
        s.* = .{ .gpa = a, .inventory = inv };
        self.store = s;
    }

    pub fn unbacked(self: *const Cache, key: Key) ?*Snapshot {
        const slot = self.map.getPtr(key) orelse return null;
        if (slot.disk != null or slot.link != null or key.kind.global()) return null;
        return slot.page;
    }

    pub fn attachTemporary(self: *Cache, key: Key, p: *Snapshot, ref: db.Ref) bool {
        if (self.unbacked(key) != p) return false;
        self.store.?.track(self.map.getPtr(key).?, key, ref);
        return true;
    }

    pub fn deinit(self: *Cache, a: A) void {
        self.map.deinit(a);
        if (self.store) |s| {
            s.spill.deinit(a);
            if (s.source) |src| src.close();
            a.destroy(s);
        }
        self.* = .empty;
    }

    pub fn clear(self: *Cache, a: A) void {
        var it = self.map.valueIterator();
        while (it.next()) |slot| if (slot.disk == null) slot.page.destroy();
        self.deinit(a);
    }

    pub fn count(self: *const Cache) u32 {
        return self.map.count();
    }

    pub fn contains(self: *const Cache, key: Key) bool {
        return !(self.map.getPtr(key) orelse return false).failed;
    }

    pub fn resident(self: *const Cache, key: Key) ?*Snapshot {
        const slot = self.map.getPtr(key) orelse return null;
        return if (slot.disk == null) slot.page else null;
    }

    fn resolve(self: *const Cache, key: Key, slot: *Slot) ?**Snapshot {
        if (slot.failed) return null;
        if (slot.disk) |ref| {
            const s = self.store.?;
            slot.page = s.read(key, ref) catch |err| {
                if (err == error.OutOfMemory) @panic("OOM");
                slot.failed = true;
                s.broken += 1;
                s.issue = key;
                return null;
            };
            self.detach(slot);
            s.track(slot, key, ref);
        } else if (slot.link) |link| self.store.?.touch(link);
        return &slot.page;
    }

    fn detach(self: *const Cache, slot: *Slot) void {
        const ref = slot.disk orelse return;
        const s = self.store.?;
        s.remaining -= 1;
        s.bytes -= ref.size;
        if (slot.failed) s.broken -= 1;
        slot.disk = null;
        slot.failed = false;
    }

    // 交出可替换的指针前解绑旧行，编辑后不能回读原值。
    fn writable(self: *const Cache, key: Key, slot: *Slot) ?**Snapshot {
        const ptr = self.resolve(key, slot) orelse return null;
        slot.global_ref = null;
        if (self.store) |s| s.unlink(slot);
        return ptr;
    }

    pub fn getPtr(self: *const Cache, key: Key) ?**Snapshot {
        return self.writable(key, self.map.getPtr(key) orelse return null);
    }

    pub fn get(self: *const Cache, key: Key) ?*Snapshot {
        const slot = self.map.getPtr(key) orelse return null;
        return (self.resolve(key, slot) orelse return null).*;
    }

    // 只在帧间回收。上帧绘制的行可能属于分屏、预览或连续反汇编。
    pub fn reclaim(self: *Cache, target: usize, context: anytype) usize {
        const s = self.store orelse return 0;
        defer s.frame +%= 1;
        const before = s.memory;
        var next = s.lru.first;
        while (s.memory > target) {
            const node = next orelse break;
            const link: *Link = @fieldParentPtr("node", node);
            if (link.frame == s.frame) break;
            next = node.next;
            const slot = self.map.getPtr(link.key).?;
            const page = slot.page;
            if (page.readers != 0 or context.pinned(link.key, page)) continue;
            s.unlink(slot);
            s.bytes += link.ref.size;
            s.remaining += 1;
            s.evicted += 1;
            slot.* = .{ .disk = link.ref };
            page.destroy();
        }
        return before - s.memory;
    }

    pub fn getOrPut(self: *Cache, a: A, key: Key) !struct { found_existing: bool, value_ptr: **Snapshot } {
        const entry = try self.map.getOrPut(a, key);
        const slot = entry.value_ptr;
        if (entry.found_existing) {
            if (self.writable(key, slot)) |ptr| return .{ .found_existing = true, .value_ptr = ptr };
            self.detach(slot);
        }
        slot.* = .{};
        if (self.store) |s| s.spill.enqueue(a, key) catch |err| {
            _ = self.map.remove(key);
            return err;
        };
        return .{ .found_existing = false, .value_ptr = &slot.page };
    }

    pub fn put(self: *Cache, a: A, key: Key, page: *Snapshot) !void {
        (try self.getOrPut(a, key)).value_ptr.* = page;
    }

    pub fn putNoClobber(self: *Cache, a: A, key: Key, page: *Snapshot) !void {
        std.debug.assert(!self.contains(key));
        try self.put(a, key, page);
    }

    pub fn ensureUnusedCapacity(self: *Cache, a: A, n: u32) !void {
        try self.map.ensureUnusedCapacity(a, n);
    }

    pub fn putAssumeCapacity(self: *Cache, key: Key, page: *Snapshot) void {
        self.map.putAssumeCapacityNoClobber(key, .{ .page = page });
    }

    const KV = struct { key: Key, value: *Snapshot };
    pub fn fetchPut(self: *Cache, a: A, key: Key, page: *Snapshot) !?KV {
        const result = try self.getOrPut(a, key);
        defer result.value_ptr.* = page;
        return if (result.found_existing) .{ .key = key, .value = result.value_ptr.* } else null;
    }

    pub fn fetchRemove(self: *Cache, key: Key) ?KV {
        const page = (self.getPtr(key) orelse return null).*;
        _ = self.map.remove(key);
        return .{ .key = key, .value = page };
    }

    pub fn remove(self: *Cache, key: Key) bool {
        const slot = self.map.getPtr(key) orelse return false;
        if (self.store) |s| s.unlink(slot);
        self.detach(slot);
        return self.map.remove(key);
    }

    const Iterator = struct {
        cache: *const Cache,
        iter: Map.Iterator,
        kinds: std.EnumSet(Kind),
        pub fn next(it: *Iterator) ?*const *Snapshot {
            while (it.iter.next()) |e| {
                if (!it.kinds.contains(e.key_ptr.kind)) continue;
                if (it.cache.resolve(e.key_ptr.*, e.value_ptr)) |page| return page;
            }
            return null;
        }
    };

    pub fn ofKind(self: *const Cache, kind: Kind) Iterator {
        var kinds = std.EnumSet(Kind).empty;
        kinds.insert(kind);
        return .{ .cache = self, .iter = self.map.iterator(), .kinds = kinds };
    }

    pub fn code(self: *const Cache) Iterator {
        var it = self.ofKind(.assembly);
        it.kinds.insert(.pseudocode);
        return it;
    }

    pub fn relink(self: *Cache, req: kuna.Request) void {
        var it = self.map.valueIterator();
        while (it.next()) |slot| {
            if (slot.disk != null) continue;
            slot.page.request.path = req.path;
            slot.page.request.stamp = req.stamp;
            slot.page.request.slice = req.slice;
        }
    }

    pub fn notify(self: *Cache, w: anytype) void {
        const s = self.store orelse return;
        const key = s.issue orelse return;
        s.issue = null;
        w.output.add(w, true, "KDB 读取失败 · {s} 0x{x}", .{ @tagName(key.kind), key.address });
        w.error_message.set("数据库缓存页读取失败，请检查文件或重新分析。");
    }

    // 后台保存只借用快照和连接，不遍历仍在交互的工作区。
    pub fn capture(self: *const Cache, a: A) !Write {
        if (self.store) |s| if (s.broken != 0) return error.InvalidSnapshot;
        const pages = try a.alloc(Page, self.count());
        var it = self.map.iterator();
        for (pages) |*p| {
            const e = it.next().?;
            const slot = e.value_ptr;
            const backing = if (slot.link) |link| link.ref else slot.disk orelse slot.global_ref;
            p.* = if (backing) |ref| .{ .disk = raw(e.key_ptr.*, ref) } else .{ .loaded = slot.page };
        }
        const s = self.store orelse return .{ .pages = pages };
        return .{ .pages = pages, .source = s.source, .scratch = s.spill.source, .functions = s.functions, .symbols = s.symbols };
    }

    // 提交成功才切换读源。即使保存期间打开了新视图，也只绑定本次写出的行。
    pub fn published(self: *Cache, a: A, inv: *const Snapshot, out: *@import("db_delta.zig").Publication) void {
        if (self.store == null) self.begin(a, inv);
        const s = self.store.?;
        if (s.source) |src| src.close();
        s.source = out.next.?;
        out.next = null;
        s.last_reused = if (out.base != null) out.reused else null;
        s.symbols = null;
        for (out.entries, out.refs) |e, ref| {
            if (std.mem.eql(u8, e.kind, "il2cpp_symbols")) {
                s.symbols = ref;
                continue;
            }
            const kind = std.meta.stringToEnum(Kind, e.kind) orelse continue;
            if (kind == .functions) {
                s.functions = ref;
                continue;
            }
            const key = Key{ .kind = kind, .address = e.address };
            const slot = self.map.getPtr(key) orelse continue;
            if (kind.global()) {
                slot.global_ref = ref;
            } else if (slot.disk != null) {
                slot.disk = ref;
            } else if (slot.link) |link| {
                link.ref = ref;
            } else s.track(slot, key, ref);
        }
        s.spill.deinit(a);
    }
};

const Page = union(enum) { loaded: *const Snapshot, disk: db.Entry };
pub const Write = struct {
    pages: []const Page,
    source: ?db.Source = null,
    scratch: ?db.Source = null,
    functions: ?db.Ref = null,
    symbols: ?db.Ref = null,
};

// 全局索引供启动和会话校验使用。函数页只登记行号和长度。
pub fn restore(job: anytype, data: db.Data, history: bool) !void {
    const r = &job.result;
    const a = job.arena.allocator();
    const gpa = job.arena.child_allocator;
    const s = try gpa.create(Store);
    s.* = .{ .gpa = gpa, .source = data.source.?, .inventory = undefined };
    r.cache.store = s;
    const cursor = try s.source.?.cursor();
    defer cursor.close();
    var symbols: ?db.Entry = null;
    var edits: ?db.Entry = null;
    job.progress.total.store(data.entries.len, .release);
    for (data.entries, 0..) |e, i| {
        job.progress.completed.store(i, .release);
        try job.progress.check();
        if (std.mem.eql(u8, e.kind, "il2cpp_symbols")) {
            if (e.address != 0 or symbols != null) return error.InvalidDatabase;
            symbols = e;
            continue;
        }
        if (std.mem.eql(u8, e.kind, "il2cpp_structures")) {
            if (e.address != 0 or r.structures.text.len != 0) return error.InvalidDatabase;
            r.structures = try @import("il2cpp_structs.zig").Catalog.restore(gpa, try cursor.read(e));
            continue;
        }
        if (std.mem.eql(u8, e.kind, "edit_history")) {
            if (e.address != 0 or edits != null) return error.InvalidDatabase;
            edits = e;
            continue;
        }
        const kind = std.meta.stringToEnum(Kind, e.kind) orelse return error.InvalidDatabase;
        const key: Key = .{ .kind = kind, .address = e.address };
        if ((kind == .functions and r.inventory != null) or r.cache.contains(key)) return error.InvalidDatabase;
        if (!kind.global()) {
            try r.cache.map.putNoClobber(gpa, key, .{ .disk = e.ref });
            s.remaining += 1;
            s.bytes += e.ref.?.size;
            continue;
        }
        if (e.address != 0) return error.InvalidDatabase;
        const snap = try Snapshot.restore(gpa, .{ .kind = kind, .path = data.path, .stamp = r.session.stamp }, try cursor.read(e));
        errdefer snap.destroy();
        if (kind == .functions) {
            r.inventory = snap;
            s.functions = e.ref;
        } else try r.cache.map.putNoClobber(gpa, key, .{ .page = snap, .global_ref = e.ref });
    }
    s.inventory = r.inventory orelse return error.InvalidDatabase;
    if (symbols) |entry| {
        s.symbols = entry.ref;
        const managed = @import("il2cpp_symbols.zig");
        const page = r.cache.get(.{ .kind = .object, .address = 0 }) orelse return error.InvalidDatabase;
        const images = try std.json.parseFromSliceLeaky([]const managed.Image, a, try cursor.read(entry), .{});
        r.book.managed = try managed.Index.restore(gpa, images, page.object.?.il2cpp orelse return error.InvalidDatabase, page.generation);
    }
    if (r.structures.text.len != 0) {
        if (r.cache.get(.{ .kind = .object, .address = 0 })) |page| try r.structures.migrate(gpa, page.object.?, r.book.managed.images);
    }
    if (history) if (edits) |entry| try r.edits.restore(gpa, a, &r.cache, try cursor.read(entry));
}
