const std = @import("std");
const meta = @import("il2cpp_metadata.zig");
const kuna = @import("kuna.zig");
const A = std.mem.Allocator;

pub const MaxFindings = 64;
pub const Severity = enum { info, warning, @"error" };
pub const Finding = struct { severity: Severity, title: []const u8, details: []const u8 };
pub const Native = struct { object: *const kuna.Object, linked: usize };
pub const Report = struct {
    findings: []Finding,
    errors: usize = 0,
    warnings: usize = 0,
    omitted: usize = 0,
    matched: usize = 0,
    linked: usize = 0,
    holes: usize = 0,
    checked: bool = false,

    pub fn deinit(self: *Report, a: A) void {
        for (self.findings) |finding| a.free(finding.details);
        a.free(self.findings);
        self.* = .{ .findings = &.{} };
    }

    pub fn summaryText(self: Report) []const u8 {
        if (self.errors != 0) return "发现不一致";
        if (self.warnings != 0) return "有待核对项";
        return if (self.checked) "已核对模块" else "仅核对元数据";
    }

    pub fn text(self: Report, a: A, data: meta.Metadata) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        const writer = &out.writer;
        try writer.print("IL2CPP v{d} · {s}\n{d} 个映像 · {d} 个类型 · {d} 个方法\n错误 {d} · 警告 {d}\n", .{ data.version, self.summaryText(), data.images.len, data.classes.len, data.methods.len, self.errors, self.warnings });
        if (self.checked) try writer.print("匹配映像 {d} · 已关联 {d} · 空槽 {d}\n", .{ self.matched, self.linked, self.holes });
        for (self.findings) |f| try writer.print("[{s}] {s}  {s}\n", .{ switch (f.severity) {
            .info => "信息",
            .warning => "警告",
            .@"error" => "错误",
        }, f.title, f.details });
        if (self.omitted > 0) try writer.print("另有 {d} 条未展开\n", .{self.omitted});
        return out.toOwnedSlice();
    }
};

const Builder = struct {
    a: A,
    list: std.ArrayList(Finding) = .empty,
    result: Report = .{ .findings = &.{} },

    fn add(b: *Builder, severity: Severity, title: []const u8, comptime fmt: []const u8, args: anytype) !void {
        switch (severity) {
            .@"error" => b.result.errors += 1,
            .warning => b.result.warnings += 1,
            .info => {},
        }
        if (b.list.items.len >= MaxFindings) {
            b.result.omitted += 1;
            return;
        }
        const details = try std.fmt.allocPrint(b.a, fmt, args);
        errdefer b.a.free(details);
        try b.list.append(b.a, .{ .severity = severity, .title = title, .details = details });
    }
};

const Module = struct { slots: ?[]const u64 = null, ambiguous: bool = false, images: usize = 0 };
const Span = struct {
    start: u64,
    last: u64,
    fn less(_: void, l: Span, r: Span) bool {
        return l.start < r.start;
    }
};

// 合并可执行区间，多段重叠时仍可二分查找。
fn codeRanges(a: A, sections: []const kuna.Item) !std.ArrayList(Span) {
    var ranges: std.ArrayList(Span) = .empty;
    errdefer ranges.deinit(a);
    for (sections) |section| {
        const start = section.address orelse continue;
        if (section.size == 0 or !(section.code or (section.detail.len >= 3 and section.detail[2] == 'x'))) continue;
        try ranges.append(a, .{ .start = start, .last = start +| (section.size - 1) });
    }
    std.mem.sortUnstable(Span, ranges.items, {}, Span.less);
    var n: usize = 0;
    for (ranges.items) |r| {
        if (n > 0 and ranges.items[n - 1].last >= r.start) {
            ranges.items[n - 1].last = @max(ranges.items[n - 1].last, r.last);
        } else {
            ranges.items[n] = r;
            n += 1;
        }
    }
    ranges.items.len = n;
    return ranges;
}

fn outside(ranges: []const Span, address: u64) bool {
    if (ranges.len == 0) return false;
    var lo: usize = 0;
    var hi = ranges.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (ranges[mid].last < address) lo = mid + 1 else hi = mid;
    }
    return lo == ranges.len or ranges[lo].start > address;
}

fn runtimeChecks(b: *Builder, data: meta.Metadata, obj: *const kuna.Object) !void {
    const runtime = obj.il2cpp_runtime orelse return b.add(.info, "没有类型注册表", "无法核对字段布局和泛型注册。", .{});
    if (runtime.offsets.len != data.classes.len) return b.add(.@"error", "类型数量不一致", "原生偏移表 {d} 项，元数据 {d} 个类型。", .{ runtime.offsets.len, data.classes.len });
    if (!runtime.matches(data)) return b.add(.warning, "类型表未通过核对", "无法从运行时索引确认类型归属。", .{});
    var gaps: usize = 0;
    for (runtime.types) |t| {
        if ((t.bits >> 16) & 0xff != 0x15) continue;
        if (t.definition == null or t.definition.? >= data.classes.len or t.generic_args.len == 0) {
            gaps += 1;
            continue;
        }
        for (t.generic_args) |arg| if (arg >= runtime.types.len) {
            gaps += 1;
            break;
        };
    }
    if (gaps > 0) try b.add(.warning, "泛型注册不完整", "{d} 个实例缺少有效定义或实参。", .{gaps});
}

pub fn analyze(a: A, data: meta.Metadata, native: ?Native) !Report {
    var b: Builder = .{ .a = a };
    errdefer {
        for (b.list.items) |finding| a.free(finding.details);
        b.list.deinit(a);
    }
    if (data.version != 39 and (data.version < 16 or data.version > 31)) try b.add(.@"error", "元数据版本无效", "v{d}", .{data.version});
    if (data.classes.len == 0) try b.add(.warning, "没有类型定义", "类型表为空。", .{});
    if (data.methods.len == 0) try b.add(.warning, "没有方法定义", "方法表为空。", .{});
    if (data.images.len == 0) try b.add(.warning, "没有映像定义", "{d} 个类型无法核对所属映像。", .{data.classes.len});
    const modules = if (native) |n| n.object.il2cpp orelse &.{} else &.{};
    b.result.checked = modules.len > 0 and data.version >= 24;
    var table: std.StringHashMapUnmanaged(Module) = .empty;
    defer table.deinit(a);
    if (b.result.checked) {
        for (modules) |module| {
            const e = try table.getOrPut(a, module.name);
            e.value_ptr.* = .{ .slots = module.methods, .ambiguous = e.found_existing };
        }
        try runtimeChecks(&b, data, native.?.object);
    }
    for (data.images) |image| {
        const e = try table.getOrPut(a, image.name);
        if (!e.found_existing) e.value_ptr.* = .{};
        e.value_ptr.images += 1;
    }
    var ranges = try codeRanges(a, if (b.result.checked) native.?.object.sections else &.{});
    defer ranges.deinit(a);
    var seen: std.AutoHashMapUnmanaged(u32, usize) = .empty;
    defer seen.deinit(a);
    var cursor: usize = 0;
    var covered: usize = 0;
    var out_count: usize = 0;
    var example: u64 = 0;
    for (data.images) |img| {
        if (img.type_start != covered or img.type_count > data.classes.len - covered) {
            try b.add(.@"error", "类型范围异常", "{s} · 起点 {d}，数量 {d}", .{ img.name, img.type_start, img.type_count });
            break;
        }
        const classes = data.classes[covered..][0..img.type_count];
        covered += img.type_count;
        const module = table.get(img.name).?;
        var count: usize = 0;
        for (classes) |cl| count += cl.methods.len;
        const slots = module.slots orelse &.{};
        const ambiguous = module.images > 1 or module.ambiguous;
        if (ambiguous) {
            try b.add(.@"error", "映像名称重复", "{s} · 无法唯一对应模块。", .{img.name});
        } else if (b.result.checked and count != 0) {
            if (module.slots == null) {
                try b.add(.warning, "未找到原生模块", "{s} · {d} 个方法未关联。", .{ img.name, count });
            } else if (slots.len != count) {
                try b.add(.@"error", "方法槽数不一致", "{s} · 元数据 {d} 个方法，原生模块 {d} 个槽位。", .{ img.name, count, slots.len });
            }
        }
        // MethodDef 只在映像内唯一，空槽和共享入口均合法。
        seen.clearRetainingCapacity();
        var valid = !ambiguous and count != 0 and slots.len == count;
        var holes: usize = 0;
        for (classes) |cl| for (cl.methods) |m| {
            defer cursor += 1;
            const rid = m.token & 0xffffff;
            if (data.version >= 24 and (m.token >> 24 != 6 or rid == 0 or rid > count)) {
                valid = false;
                try b.add(.@"error", "方法令牌越界", "{s} · {s}::{s} · 0x{x:0>8}", .{ img.name, cl.name, m.name, m.token });
                continue;
            }
            if (m.token == 0) continue;
            const e = try seen.getOrPut(a, m.token);
            if (e.found_existing) {
                valid = false;
                try b.add(.@"error", "方法令牌重复", "{s} · 0x{x} · methods[{d}] 与 methods[{d}] · {s}::{s}", .{ img.name, m.token, e.value_ptr.*, cursor, cl.name, m.name });
            } else e.value_ptr.* = cursor;
            if (valid) {
                const addr = slots[rid - 1];
                if (addr == 0) holes += 1;
            }
        };
        if (valid) {
            b.result.matched += 1;
            b.result.holes += holes;
        }
    }
    if (data.images.len != 0 and covered != data.classes.len) try b.add(.@"error", "类型覆盖不完整", "映像覆盖 {d} / {d} 个类型。", .{ covered, data.classes.len });
    if (b.result.checked) {
        for (data.methods) |m| if (m.address) |va| {
            b.result.linked += 1;
            if (outside(ranges.items, va)) {
                if (out_count == 0) example = va;
                out_count += 1;
            }
        };
        if (b.result.linked != native.?.linked) try b.add(.warning, "已关联方法数量不一致", "索引 {d}，已分配地址 {d}。", .{ native.?.linked, b.result.linked });
        if (ranges.items.len == 0) try b.add(.info, "缺少可执行区段信息", "未核对方法地址范围。", .{});
        if (out_count != 0) try b.add(.warning, "地址在可执行区段外", "共 {d} 个方法，首个地址 0x{x}。", .{ out_count, example });
        if (b.result.holes != 0) try b.add(.info, "空槽", "{d} 个槽位没有独立实现地址，可能包含抽象或泛型方法。", .{b.result.holes});
    } else try b.add(.info, "未核对原生地址", "{s}", .{if (data.version < 24) "此版本使用旧式指针表。" else "需要对应二进制的代码生成模块索引。"});
    const cmp = struct {
        fn first(_: void, l: Finding, r: Finding) bool {
            return @backingInt(l.severity) > @backingInt(r.severity);
        }
    };
    std.mem.sort(Finding, b.list.items, {}, cmp.first);
    b.result.findings = try b.list.toOwnedSlice(a);
    return b.result;
}
