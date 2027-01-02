const std = @import("std");
const mem = std.mem;
const ui = @import("nanoui").ui;
const v = @import("style.zig");
const W = @import("workspace.zig").Workspace;
const patch = @import("arm_patch.zig");
const regions = @import("arm_region.zig");
const site = @import("arm_site.zig");
const expression = @import("arm_expression.zig");
const indent = @import("pseudo_indent.zig");
const single = @import("pseudo_line.zig");
const compiler = @import("method_compile.zig");
const Snapshot = @import("kuna.zig").Snapshot;
const C = ui.Context;
const ws = " \t\r\n";

fn arm64(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "arm64") or std.ascii.eqlIgnoreCase(name, "aarch64") or std.ascii.eqlIgnoreCase(name, "arm64e");
}

pub fn available(w: *const W) bool {
    if (w.offline or w.database != null or w.inventory == null or w.busy() or w.current.kind != .pseudocode or w.show_list) return false;
    if (w.cached(.object)) |object| {
        const meta = object.object orelse return false;
        if (!arm64(meta.arch)) return false;
        if (!std.ascii.eqlIgnoreCase(meta.format, "elf") and !std.ascii.eqlIgnoreCase(meta.format, "macho")) return false;
    }
    const p = w.cached(.pseudocode) orelse return false;
    return p.code.len != 0;
}
fn originalMethod(graph: ?*const Snapshot, assembly: ?*const Snapshot, function: @import("kuna.zig").Function, functions: []const @import("kuna.zig").Function, buf: *[regions.limit]u32) ![]const u32 {
    if (graph) |g| {
        if (site.methodSite(g, function, functions, buf)) |words| return words else |err| {
            if (err != error.UnknownEntry) return err;
        }
    }
    return site.assemblySite(assembly orelse return error.MissingAssembly, function, functions, buf);
}

fn lineStart(code: []const u8, number: usize) usize {
    var start: usize = 0;
    for (0..number) |_| start = (mem.findScalarPos(u8, code, start, '\n') orelse return code.len) + 1;
    return start;
}
fn isKeyword(word: []const u8) bool {
    return std.StaticStringMap(void).initComptime(.{
        .{ "if", {} },       .{ "else", {} },   .{ "for", {} },     .{ "while", {} },    .{ "do", {} },
        .{ "switch", {} },   .{ "case", {} },   .{ "default", {} }, .{ "return", {} },   .{ "break", {} },
        .{ "continue", {} }, .{ "static", {} }, .{ "const", {} },   .{ "volatile", {} }, .{ "struct", {} },
        .{ "union", {} },    .{ "enum", {} },   .{ "typedef", {} }, .{ "sizeof", {} },   .{ "NULL", {} },
    }).has(word);
}
fn isType(word: []const u8) bool {
    for ([_][]const u8{ "undefined", "int", "uint", "float" }) |prefix| {
        if (word.len <= prefix.len or !mem.startsWith(u8, word, prefix)) continue;
        for (word[prefix.len..]) |ch| {
            if (!std.ascii.isDigit(ch)) break;
        } else return true;
    }
    return std.StaticStringMap(void).initComptime(.{
        .{ "void", {} },     .{ "char", {} },      .{ "short", {} },    .{ "int", {} },     .{ "long", {} },
        .{ "signed", {} },   .{ "unsigned", {} },  .{ "float", {} },    .{ "double", {} },  .{ "bool", {} },
        .{ "size_t", {} },   .{ "uintptr_t", {} }, .{ "intptr_t", {} }, .{ "uint8_t", {} }, .{ "uint16_t", {} },
        .{ "uint32_t", {} }, .{ "uint64_t", {} },  .{ "int8_t", {} },   .{ "int16_t", {} }, .{ "int32_t", {} },
        .{ "int64_t", {} },  .{ "undefined", {} }, .{ "byte", {} },     .{ "ushort", {} },  .{ "uint", {} },
        .{ "ulong", {} },    .{ "ulonglong", {} }, .{ "longlong", {} },
    }).has(word);
}
fn syntaxSpans(a: std.mem.Allocator, code: []const u8) ![]ui.Span {
    var spans: std.ArrayList(ui.Span) = .empty;
    errdefer spans.deinit(a);
    var i: usize = 0;
    while (i < code.len) {
        if (compiler.skip(code, i) catch null) |end| {
            const color = if (mem.startsWith(u8, code[i..], "//") or mem.startsWith(u8, code[i..], "/*")) v.muted else v.gold;
            try spans.append(a, .{ .start = @intCast(i), .end = @intCast(end), .color = color });
            i = end;
            continue;
        }
        if (std.ascii.isAlphabetic(code[i]) or code[i] == '_') {
            const start = i;
            while (i < code.len and (std.ascii.isAlphanumeric(code[i]) or code[i] == '_')) i += 1;
            const word = code[start..i];
            const color = if (isKeyword(word)) v.accent else if (isType(word)) v.mint else if (i < code.len and code[i] == '(') v.accent else null;
            if (color) |tint| try spans.append(a, .{ .start = @intCast(start), .end = @intCast(i), .color = tint });
            continue;
        }
        if (std.ascii.isDigit(code[i])) {
            const start = i;
            while (i < code.len and (std.ascii.isAlphanumeric(code[i]) or code[i] == '_' or code[i] == '.')) i += 1;
            try spans.append(a, .{ .start = @intCast(start), .end = @intCast(i), .color = v.gold });
            continue;
        }
        i += 1;
    }
    return spans.toOwnedSlice(a);
}
pub fn lineColors(c: *C, text: []const u8) []const ui.Span {
    return syntaxSpans(c.alloc(), text) catch @panic("OOM");
}

// nanoui 将可见的换行片段指向同一份帧内文本。只裁剪颜色，保留原生选区、滚动和光标。
fn colorField(c: *C, first: usize, id: u64, spans: []const ui.Span) void {
    const source = if (c.focused_text) |f| if (f.id == id) f.text else null else null;
    var next: usize = 0;
    for (c.nodes.items[first..]) |*node| {
        if (node.content != .text) continue;
        const row = &node.content.text;
        const text = source orelse {
            row.spans = lineColors(c, row.str);
            continue;
        };
        const ptr = @intFromPtr(row.str.ptr);
        const base = @intFromPtr(text.ptr);
        if (ptr < base or ptr + row.str.len > base + text.len) continue;
        const start = ptr - base;
        const end = start + row.str.len;
        var upper = spans.len;
        while (next < upper) {
            const mid = next + (upper - next) / 2;
            if (spans[mid].end <= start) next = mid + 1 else upper = mid;
        }
        var stop = next;
        while (stop < spans.len and spans[stop].start < end) stop += 1;
        if (stop == next) continue;
        const parts = c.alloc().dupe(ui.Span, spans[next..stop]) catch @panic("OOM");
        for (parts) |*part| {
            part.start = @intCast(@max(start, part.start) - start);
            part.end = @intCast(@min(end, part.end) - start);
        }
        row.spans = parts;
    }
}

fn completionWord(w: *const W, page: *const Snapshot, prefix: []const u8) []const u8 {
    const keywords = [_][]const u8{ "return", "sizeof", "static", "const", "struct", "if", "else", "for", "while", "void", "char", "short", "int", "long", "unsigned", "signed", "memchr", "memcpy", "memset", "strlen", "strcmp", "std", "__1", "basic_string", "replace" };
    for (keywords) |word| if (mem.startsWith(u8, word, prefix) and word.len > prefix.len) return word;
    for (page.index.tokens) |token| if (mem.startsWith(u8, token.text, prefix) and token.text.len > prefix.len) return token.text;
    for (w.functions()) |function| {
        const word = w.book.name(function);
        if (mem.startsWith(u8, word, prefix) and word.len > prefix.len) return word;
    }
    return "";
}
fn completion(w: *const W, page: *const Snapshot, code: []const u8, caret: usize) []const u8 {
    const at = @min(caret, code.len);
    var start = at;
    while (start > 0 and (std.ascii.isAlphanumeric(code[start - 1]) or code[start - 1] == '_')) start -= 1;
    if (start == at or std.ascii.isDigit(code[start])) return "";
    const word = completionWord(w, page, code[start..at]);
    return if (word.len > at - start) word[at - start ..] else "";
}
fn changedLine(page: *const Snapshot, code: []const u8) ?usize {
    var result: ?usize = null;
    var old = mem.splitScalar(u8, page.code, '\n');
    var new = mem.splitScalar(u8, code, '\n');
    var i: usize = 0;
    while (old.next()) |before| : (i += 1) {
        const after = new.next() orelse return null;
        if (mem.eql(u8, before, after)) continue;
        if (result != null or i >= page.lines.len) return null;
        result = i;
    }
    if (new.next() != null) return null;
    return result;
}

pub const State = struct {
    generation: usize = 0,
    name: ui.TextBuffer = .{},
    search: ui.TextBuffer = .{},
    search_open: bool = false,
    shared: bool = false,
    force_rebuild: bool = false,
    macho: bool = false,
    delta: u64 = 0,
    data_delta: u64 = 0,
    job: ?*patch.Job = null,
    ready: bool = false,
    unchanged: bool = false,
    line_number: ?usize = null,
    pending_line: bool = false,
    offer_whole: bool = false,
    diagnostic: compiler.Diagnostic = .{},
    show_original: bool = false,
    changed_signature: bool = false,
    confirmed: bool = false,
    caret: usize = 0,
    visible_lines: u16 = 0,
    highlight_code: []u8 = &.{},
    highlight_spans: []ui.Span = &.{},
    highlight_allocator: ?std.mem.Allocator = null,
    completion_hash: u64 = 0,
    completion_caret: usize = std.math.maxInt(usize),
    completion_generation: usize = 0,
    completion_text: []const u8 = "",

    fn clearHighlight(s: *State, a: std.mem.Allocator) void {
        a.free(s.highlight_code);
        a.free(s.highlight_spans);
        s.highlight_code = &.{};
        s.highlight_spans = &.{};
        s.highlight_allocator = null;
    }

    fn cachedCompletion(s: *State, w: *const W, page: *const Snapshot, code: []const u8, caret: usize) []const u8 {
        const hash = std.hash.Wyhash.hash(0, code);
        if (s.completion_hash == hash and s.completion_caret == caret and s.completion_generation == page.generation) return s.completion_text;
        s.completion_hash = hash;
        s.completion_caret = caret;
        s.completion_generation = page.generation;
        s.completion_text = completion(w, page, code, caret);
        return s.completion_text;
    }

    fn highlights(s: *State, w: *W, code: []const u8) ![]ui.Span {
        if (mem.eql(u8, s.highlight_code, code)) return s.highlight_spans;
        const a = w.engine.gpa;
        const next_code = try a.dupe(u8, code);
        errdefer a.free(next_code);
        const next_spans = try syntaxSpans(a, code);
        s.clearHighlight(a);
        s.highlight_code = next_code;
        s.highlight_spans = next_spans;
        s.highlight_allocator = a;
        return next_spans;
    }

    pub fn cancel(s: *State) void {
        if (s.job) |j| j.destroy();
        s.job = null;
        s.ready = false;
        s.unchanged = false;
        s.pending_line = false;
        s.offer_whole = false;
        s.diagnostic = .{};
        s.confirmed = false;
        s.changed_signature = false;
    }

    pub fn deinit(s: *State) void {
        s.cancel();
        s.name.deinit();
        s.search.deinit();
        if (s.highlight_allocator) |a| s.clearHighlight(a);
    }

    pub fn open(s: *State, w: *W) void {
        s.cancel();
        const page = w.originalPage(.pseudocode).?;
        s.generation = page.generation;
        s.line_number = null;
        s.visible_lines = 0;
        s.show_original = false;
        s.delta = 0;
        s.data_delta = 0;
        s.shared = false;
        s.force_rebuild = false;
        s.macho = if (w.cached(.object)) |o| if (o.object) |obj| std.ascii.eqlIgnoreCase(obj.format, "macho") else false else false;
        if (s.highlight_allocator) |a| s.clearHighlight(a);
        s.name.clear();
        s.search.clear();
        s.search_open = false;
        var code = page.code;
        for (w.arm_edit.patches.rows.items) |entry| {
            const r = entry.region orelse continue;
            if (r.method) |m| if (m.owner == page.request.address) {
                code = m.code;
                s.force_rebuild = r.force_rebuild;
                if (r.moved()) s.name.set(r.name);
                continue;
            };
            if (r.moved()) {
                s.shared = true;
                s.name.set(r.name);
                s.delta = @max(s.delta, r.end());
                s.data_delta = @max(s.data_delta, mem.alignForward(u64, r.dataEnd(), 16));
            }
        }
        w.input.set(code);
        w.input.focus();
        const offset = lineStart(code, w.panels.code_line orelse 0);
        const line = mem.sliceTo(code[offset..], '\n');
        const text = mem.trim(u8, line, ws);
        s.caret = offset + line.len - mem.trimStart(u8, line, ws).len;
        if (mem.eql(u8, code, page.code) and (site.Statement.parse(text) catch null) != null) {
            w.input.want_selection = .{ s.caret, s.caret + text.len };
        } else w.input.want_caret = s.caret;
    }

    fn local(s: *State, w: *W, src: patch.Source, page: *const Snapshot, graph: *const Snapshot, code: []const u8) !bool {
        const line = s.line_number orelse changedLine(page, code) orelse return false;
        const text = mem.trim(u8, mem.sliceTo(code[lineStart(code, line)..], '\n'), ws);
        const strict = s.line_number != null;
        if (text.len > @import("arm_assemble.zig").max_input) return if (strict) error.InstructionTooLong else false;
        for (text) |ch| if (!std.ascii.isPrint(ch) and ch != '\t') return if (strict) error.UnsupportedStatement else false;
        const indexed = @import("arm_subscript.zig").resolve(page, graph, line, text) catch |err| return if (strict) err else false;
        if (indexed) |edit| return s.prepareLocal(w, src, page, line, code, text, edit.address, &.{edit.before}, &.{edit.after});
        if (!mem.endsWith(u8, text, ";")) return if (strict) error.UnsupportedStatement else false;
        const target = site.resolve(page, graph, line) catch |err| {
            // 返回值可能在分支汇合前产生。没有独占指令时，只为常量返回生成整函数预览。
            if (strict and (err == error.UnprovenMapping or err == error.SharedInstruction or err == error.UnsupportedStatement) and
                w.arm_edit.patches.method(page.request.address) == null and single.constantReturn(page, line, text))
            {
                try s.expandLine(w, page);
                return true;
            }
            return if (strict) err else false;
        };
        const program = target.compile(text) catch |err| return if (strict) err else false;
        return s.prepareLocal(w, src, page, line, code, text, target.address, target.original[0..target.len], program.words());
    }

    fn prepareLocal(s: *State, w: *W, src: patch.Source, page: *const Snapshot, line: usize, code: []const u8, text: []const u8, address: u64, original: []const u32, words: []const u32) !bool {
        if (s.line_number != null) if (w.arm_edit.patches.method(page.request.address)) |old| {
            if (old.region.?.whole() or old.address != address or changedLine(page, old.region.?.method.?.code) != line) return error.OtherLinePatched;
        };
        var region: regions.Region = .{
            .original = original,
            .words = words,
            .force_rebuild = s.force_rebuild,
            .method = .{ .owner = page.request.address, .code = code, .whole = false },
        };
        if (region.moved()) {
            region.name = mem.trim(u8, s.name.text(), ws);
            region.delta = s.delta;
        }
        s.job = try patch.Job.prepare(w.engine.gpa, w.engine.io, src, address, text, region);
        return true;
    }

    fn expandLine(s: *State, w: *W, page: *const Snapshot) anyerror!void {
        const line = s.line_number.?;
        const draft = w.input.text();
        const text = mem.trim(u8, draft, " \t");
        const updated = try single.replace(w.engine.gpa, page, line, text);
        defer w.engine.gpa.free(updated);
        const raw = page.lines[line];
        const statement_start = lineStart(updated, line) + raw.len - mem.trimStart(u8, raw, ws).len;
        s.caret = statement_start + @min(text.len, s.caret -| (draft.len - mem.trimStart(u8, draft, " \t").len));
        s.line_number = null;
        s.visible_lines = 0;
        w.input.set(updated);
        w.input.want_selection = null;
        w.input.want_caret = s.caret;
        w.input.focus();
        w.dialog_error = null;
        try s.start(w, true);
    }

    fn start(s: *State, w: *W, whole: bool) !void {
        s.cancel();
        const page = w.originalPage(.pseudocode) orelse return error.SourceChanged;
        if (page.generation != s.generation) return error.SourceChanged;
        const code = w.input.text();
        const unmodified = if (s.line_number) |line| mem.eql(u8, mem.trim(u8, code, " \t"), single.original(page, line)) else mem.eql(u8, code, page.code);
        if (unmodified and !s.force_rebuild) {
            s.unchanged = true;
            return;
        }
        const graph = w.cached(.graph);
        const obj = (w.cached(.object) orelse return error.UnsupportedFormat).object orelse return error.UnsupportedFormat;
        const ios = std.ascii.eqlIgnoreCase(obj.format, "macho");
        if (!ios and !std.ascii.eqlIgnoreCase(obj.format, "elf")) return error.UnsupportedFormat;
        if (!arm64(obj.arch)) return error.UnsupportedArchitecture;
        const src = patch.Source.from(w.inventory.?) orelse return error.SourceChanged;
        if (code.len > compiler.max_code) return error.MethodTooLong;
        if (s.line_number) |line| {
            const updated = try single.replace(w.engine.gpa, page, line, mem.trim(u8, code, " \t"));
            defer w.engine.gpa.free(updated);
            if (!try s.local(w, src, page, graph orelse return error.UnprovenMapping, updated)) return error.UnprovenMapping;
            return;
        }
        const signature = try compiler.headerDiagnostic(code, &s.diagnostic);
        const override = try @import("method_source.zig").abi(code);
        const previous = override orelse (compiler.header(page.code) catch return error.UnsupportedSignature);
        s.changed_signature = override != null or !mem.eql(u8, previous, signature);
        if (!whole and !s.changed_signature and mem.findScalar(u8, signature, '*') == null and graph != null and try s.local(w, src, page, graph.?, code)) return;
        const function = w.symbol() orelse for (w.functions()) |f| {
            if (f.address == page.request.address) break f;
        } else return error.MissingFunction;
        if (function.address != page.request.address) return error.EntryMismatch;
        var buf: [regions.limit]u32 = undefined;
        const original = try originalMethod(graph, w.originalPage(.assembly), function, w.functions(), &buf);
        var arena = std.heap.ArenaAllocator.init(w.engine.gpa);
        defer arena.deinit();
        const context = try @import("method_context.zig").collect(arena.allocator(), w, page, code, ios);
        s.job = try patch.Job.compileMethod(w.engine.gpa, w.engine.io, src, .{
            .ios = ios,
            .force_rebuild = s.force_rebuild,
            .symbols = context.symbols,
            .preamble = context.preamble,
            .address = function.address,
            .owner = function.address,
            .original = original,
            .code = code,
            .name = mem.trim(u8, s.name.text(), ws),
            .delta = s.delta,
            .data_delta = s.data_delta,
            .previous = previous,
        });
    }

    fn sync(s: *State, w: *W, c: *C) void {
        const j = s.job orelse return;
        if (s.ready) return;
        if (!j.ready.load(.acquire)) return c.frameIn(0.03);
        c.changed = true;
        j.finish() catch |err| {
            const diag = j.compiler_error;
            s.cancel();
            s.diagnostic = diag;
            w.dialog_error = message(err);
            if (diag.line > 0) {
                const code = w.input.text();
                const start_pos = lineStart(code, diag.line - 1);
                const line = mem.sliceTo(code[start_pos..], '\n');
                var column = @min(diag.column -| 1, line.len);
                while (column > 0 and column < line.len and line[column] & 0xc0 == 0x80) column -= 1;
                w.input.focus();
                w.input.want_caret = start_pos + column;
            }
            return;
        };
        for (w.arm_edit.patches.rows.items) |entry| {
            if (@import("arm_changes.zig").Store.sameMethod(entry, j.draft.?)) continue;
            if (regions.overlaps(entry, j.draft.?)) {
                s.cancel();
                w.dialog_error = "与其他补丁重叠，请先在 Ctrl+P 中移除冲突项。";
                return;
            }
        }
        s.ready = true;
    }
};
fn message(err: anyerror) []const u8 {
    return switch (err) {
        error.UnsupportedArchitecture, error.UnsupportedFormat => "仅支持 ARM64 ELF64 与未加密的 ARM64 Mach-O 64。",
        error.UnsupportedSignature => "请提供一个完整的 C 函数定义。可在函数前声明类型、全局变量和函数原型。",
        error.UnterminatedLiteral => "请检查字符或字符串的结束引号及转义。",
        error.AmbiguousCall => "同名函数有多个入口，请为目标函数设置唯一名称再编译。",
        error.UnsupportedDeclaration, error.LibraryTooLarge => "请检查方法引用的本地类型，声明必须是有效 C 类型且合计不超过 32 KiB。",
        error.MissingBody => "请保留完整函数并检查花括号和注释是否闭合。",
        error.UnsupportedSource => "源码只能包含 C 方法、辅助函数和相关声明。文件包含、内联汇编及危险编译扩展不受支持。",
        error.UnprovenMapping => "无法将修改定位到单独的指令。可保留此行修改并预览整函数。",
        error.SharedInstruction => "多处代码共用这条指令，无法单独修改。",
        error.IndexOutOfRange => "新下标超出原指令的偏移范围或向量分量范围。",
        error.OtherLinePatched => "该函数已有其他行或整函数补丁。请先在 Ctrl+P 中处理，避免覆盖已有修改。",
        error.ChangedDestination => "行内编辑必须保留原赋值目标或 return。",
        error.UnsupportedStatement, error.UnsupportedExpression, error.ExpectedInteger, error.UnsupportedMultiplier, error.ExpressionTooLong, error.IntegerOutOfRange => "这项修改需要重新编译整函数。可保留当前修改，先查看汇编差异。",
        error.InvalidSegmentName => "扩容段名为必填项，长度不超过 8 个 ASCII 字符，只能使用字母、数字、下划线和点。",
        error.MissingFunction => "当前位置没有已定义的函数入口，请先在反汇编中定义函数。",
        error.MissingAssembly => "控制流图缺少入口，反汇编未加载。请查看该函数的反汇编后重试。",
        error.EntryMismatch, error.AmbiguousEntry => "函数入口地址不一致或存在重复入口，请核对函数边界。",
        error.UnknownEntry, error.InvalidInstruction => "函数起始位置缺少有效的 ARM64 指令，请在反汇编中核对入口和边界。",
        error.ProtectedEntry => "受保护入口需要两条连续且无其他函数共用的指令。",
        error.MethodTooLong => "方法超出限制（512 KiB 源码、65536 条 ARM64 指令、常量和可写数据各 1 MiB）。",
        error.InvalidArguments => "请在源码顶部写 // @args 原参数名, 额外参数值，指定旧入口怎样调用新函数。",
        error.MissingReturnValue => "原调用者需要返回值，请保留可转换为原类型的返回值。",
        error.InvalidBinding, error.TooManyBindings => "请按 // @import 库名 符号名 声明依赖，每行一个不同的符号。",
        error.UnsupportedLinker => "此文件的动态链接信息不支持追加绑定。",
        error.UnknownPointerAuth => "无法确认指针认证约定，请使用已知函数入口或显式导入。",
        error.NoCompiler => "整方法编译需要 Clang。请安装 Clang 或设置 KUNA_CLANG 绝对路径。",
        error.ExternalReference => "无法绑定此引用。请检查当前映像中的函数、变量和导入槽。",
        error.UnsupportedData => "请检查数据节、指针对齐和初始化器的重定位类型。",
        error.InvalidCallTarget => "调用目标是数据或无效的导入槽。请检查函数原型和符号。",
        error.MethodCompileFailed, error.InvalidObject => "Clang 未生成可写回的 ARM64 方法。",
        error.NoReturn => "无法确认方法的返回指令。",
        error.NoChange => "与原方法相同。要恢复原始版本，请在 Ctrl+P 中移除补丁。",
        else => @import("arm_edit.zig").message(err),
    };
}
fn preview(job: *const patch.Job, c: *C) void {
    const e = job.draft.?;
    const r = e.region.?;
    const placed = job.placement.?;
    const method = if (job.text_padding) "__TEXT · RX" else if (r.moved()) c.print("{s} · RX", .{r.name}) else if (r.original.len == r.words.len) "原地替换" else "原地替换 + NOP";
    v.text(c, c.print("{s} · {s}    {d} B → {d} B", .{ if (r.whole()) "整方法" else "局部", method, e.size(), r.words.len * 4 }), 13, v.mint);
    const body = ui.div(c).column().wFull().h(60).grow().bg(v.bg).rounded(6).p(10).gap(5).scrollY();
    defer body.end();
    const code_address = if (r.moved()) job.segment_address + r.delta else e.address + job.shift;
    if (job.shift != 0) v.text(c, c.print("Mach-O 重建 · 地址 +0x{x} · 移除旧签名", .{job.shift}), 13, v.gold);
    if (r.arm64e) v.mono(c, "arm64e · PAC", 13, v.mint);
    if (job.text_padding) v.text(c, "Mach-O 头部空间不足，使用 __TEXT 节尾填充，不新建段", 13, v.gold);
    if (job.opaque_types != 0) v.text(c, c.print("{d} 个未知类型仅用作不透明指针，请核对原型", .{job.opaque_types}), 13, v.gold);
    if (r.pointers.len != 0) v.text(c, c.print("加载器重定位 {d} 个静态指针", .{r.pointers.len}), 13, v.mint);
    if (r.tls != .none) v.text(c, "线程局部存储 · pthread", 13, v.mint);
    if (job.adapted) v.text(c, "旧调用者通过原签名入口调用新方法", 13, v.gold);
    if (r.data.len != 0) v.mono(c, c.print("{s} · RW  0x{x}  {d} B", .{ if (job.text_padding) "__DATA" else ".kdata", job.data_address + r.data_delta, r.data.len * 4 }), 13, v.mint);
    if (r.imports != 0) for (@import("method_tls.zig").bindings(c.alloc(), r.method.?.code, r.data_delta, r.tls) catch unreachable) |b| {
        v.mono(c, c.print("{s}  {s}  0x{x}", .{ b.library, b.symbol, job.data_address + b.offset }), 13, v.gold);
    };
    if (r.words.len > 512) {
        const target = job.segment_address + r.delta;
        v.mono(c, c.print("入口 0x{x} → 0x{x}    {d} 条指令", .{ e.address + job.shift, target, r.words.len }), 13, v.accent);
        var rows = ui.list(c, .{ .count = r.bodyLen(), .row_height = 22, .height = .{ .px = 120 } });
        defer rows.end();
        while (rows.next()) |i| {
            ui.keyInt(c, i);
            v.mono(c, c.print("0x{x}    {X:0>8}", .{ target + 4 * i, placed.body[i] }), 13, v.mint);
        }
        return;
    }
    for (r.calls) |call| {
        const label = for (job.request.?.symbols) |sym| {
            if (sym.address == call.target) break sym.name;
        } else "";
        if (call.stub) |stub| {
            v.mono(c, c.print("0x{x}  bl 0x{x}  {s} · 导入槽 0x{x}", .{ code_address + call.index * 4, code_address + stub * 4, label, if (call.imported) job.data_address + r.data_delta + call.target else call.target + job.shift }), 13, v.accent);
        } else v.mono(c, c.print("0x{x}  bl 0x{x}  {s}", .{ code_address + call.index * 4, call.target + job.shift, label }), 13, v.accent);
    }
    if (r.pool.len != 0) v.mono(c, c.print("只读常量  0x{x}  {d} B", .{ job.segment_address + r.poolOffset(), r.pool.len * 4 }), 13, v.mint);
    for (r.refs) |ref| {
        if (ref.kind != .page or ref.target.location != .image) continue;
        const name = for (job.request.?.symbols) |sym| {
            if (sym.address == ref.target.value) break sym.name;
        } else "";
        v.mono(c, c.print("符号  0x{x}  {s}", .{ ref.target.value + job.shift, name }), 13, v.accent);
    }
    for (r.words, 0..) |word, i| {
        if (word & 0xfffffc1f == 0xd63f0000) v.mono(c, c.print("0x{x}  blr x{d} · 运行时确定目标", .{ code_address + i * 4, (word >> 5) & 31 }), 13, v.gold);
    }
    if (job.assembly) |assembly| {
        var lines = mem.splitScalar(u8, assembly, '\n');
        while (lines.next()) |line| {
            const text = mem.trim(u8, line, ws);
            if (text.len == 0 or text[0] == '.' and !mem.endsWith(u8, text, ":") or mem.startsWith(u8, text, "//") or text[0] == ';') continue;
            v.mono(c, text, 13, v.ink);
        }
        v.rule(c);
    }
    var buf: [96]u8 = undefined;
    for (r.original, 0..) |old, i| {
        const address = e.address + job.shift + i * 4;
        const word = placed.site[i];
        const asm_text = if (word == regions.nop) "nop" else if (r.moved() and word & 0xfc000000 == 0x14000000) c.print("b 0x{x}", .{job.segment_address + r.delta}) else if (r.whole()) "" else expression.describe(&buf, word);
        if (!r.whole()) {
            var original_buf: [96]u8 = undefined;
            v.mono(c, c.print("0x{x}  {s}  →  {s}", .{ address, expression.describe(&original_buf, old), asm_text }), 13, v.ink);
        } else v.mono(c, c.print("0x{x}  {s}", .{ address, asm_text }), 13, v.ink);
        v.mono(c, c.print("{X:0>8} → {X:0>8}", .{ old, word }), 12, v.muted);
    }
    if (r.moved()) {
        const target = job.segment_address + r.delta;
        v.text(c, c.print("{s} · 文件偏移 0x{x}", .{ if (job.text_padding) "__TEXT" else r.name, job.segment_offset + r.delta }), 12, v.accent);
        for (placed.body[0..r.bodyLen()], 0..) |word, i| {
            const asm_text = if (i == r.words.len) c.print("b 0x{x}", .{e.address + job.shift + e.size()}) else if (r.whole()) "" else expression.describe(&buf, word);
            v.mono(c, c.print("0x{x}  {X:0>8}  {s}", .{ target + i * 4, word, asm_text }), 13, v.mint);
        }
    }
}
fn searchNext(s: *State, w: *W, code: []const u8, reverse: bool) void {
    const query = s.search.text();
    if (query.len == 0) return;
    const start = @min(s.caret, code.len);
    const at = if (reverse) blk: {
        var pos: usize = 0;
        var found: ?usize = null;
        while (std.mem.indexOfPos(u8, code, pos, query)) |hit| {
            if (hit >= start) break;
            found = hit;
            pos = hit + 1;
        }
        break :blk found orelse std.mem.lastIndexOf(u8, code, query);
    } else std.mem.indexOfPos(u8, code, if (start < code.len) start + 1 else 0, query) orelse std.mem.indexOf(u8, code, query);
    if (at) |hit| {
        s.caret = hit;
        w.input.want_selection = .{ hit, hit + query.len };
        w.input.focus();
    }
}
fn tryHighlight(s: *State, w: *W, code: []const u8) []const ui.Span {
    return s.highlights(w, code) catch @panic("OOM");
}

fn editor(w: *W, c: *C, submit: bool, page: *const Snapshot) bool {
    const s = &w.arm_edit.expression;
    const frame = ui.div(c).column().wFull().h(56).grow().rounded(7).bg(v.bg).border(if (s.show_original) v.border else v.accent).p(10).clip();
    defer frame.end();
    if (c.shortcut(.{ .key = 'f', .ctrl = true })) {
        s.search_open = true;
        s.search.focus();
    }
    if (!s.search_open and !s.show_original and v.button(c, "magnifyingglass", "在代码中搜索", "Ctrl+F", false)) {
        s.search_open = true;
        s.search.focus();
    }
    if (s.search_open and !s.show_original) {
        const search = ui.div(c).row().wFull().h(30).itemsCenter().gap(6);
        const field = ui.textField(c, &s.search, .{ .width = .fill, .mono = true, .placeholder = "搜索伪代码 · Ctrl+F" });
        if (field.changed or field.submitted) {
            const query = s.search.text();
            if (query.len != 0) {
                s.caret = std.mem.indexOf(u8, w.input.text(), query) orelse s.caret;
                searchNext(s, w, w.input.text(), false);
            }
        }
        v.mono(c, "搜索当前源码", 11, v.muted);
        if (v.button(c, "arrow.up", "上一个", "", false)) searchNext(s, w, w.input.text(), true);
        if (v.button(c, "arrow.down", "下一个", "", false)) searchNext(s, w, w.input.text(), false);
        if (v.button(c, "xmark", "关闭", "Esc", false)) s.search_open = false;
        search.end();
    }
    if (s.show_original) {
        const original = ui.div(c).column().wFull().grow().scrollY();
        defer original.end();
        ui.richText(c, page.code, tryHighlight(s, w, page.code), .{ .mono = true, .size = 14, .color = v.ink, .line_height = 20, .wrap = true });
        return false;
    }
    const shift = c.input.shift;
    defer c.input.shift = shift;
    if (!submit and !c.input.ctrl) {
        if (c.input.key == .enter) c.input.shift = true;
        for (c.input.opsFor(w.input.last_id)) |op| if (op == .command and op.command == .insert_newline) {
            c.input.shift = true;
        };
    }
    const source = ui.div(c).wFull().h(0).grow().clip();
    const viewport = c.rects.get(source.id());
    const height = if (viewport) |r| r.h else 64;
    const lines: u16 = @intFromFloat(@max(1, @floor((height - 4) / 20)));
    // 首帧还没有实际宽度，等换行和可见行数确定后再居中一次。
    const opening = s.visible_lines == 0;
    const reveal = w.input.want_caret != null or w.input.want_selection != null or s.visible_lines != lines;
    if (viewport != null) s.visible_lines = lines;
    const before = w.input.text();
    const hint = if (s.caret == before.len) s.cachedCompletion(w, page, before, s.caret) else "";
    const first = c.nodes.items.len;
    const result = ui.textField(c, &w.input, .{ .label = "方法源码", .width = .fill, .mono = true, .multiline = true, .max_lines = lines, .line_height = 20, .size = 14, .bare = true, .caret_color = v.accent, .suggestion = hint });
    colorField(c, first, w.input.last_id, tryHighlight(s, w, w.input.text()));
    // nanoui 在记录光标旧位置之前处理 want_caret，程序定位需要单独滚动。
    if (reveal and viewport != null) {
        const id = w.input.last_id;
        const y = ui.scrollOffset(c, id, .y);
        const top = @as(f32, @floatFromInt(result.line)) * 20;
        const last = @as(f32, @floatFromInt(lines - 1)) * 20;
        const target = if (opening)
            @as(f32, @floatFromInt(@min(result.line -| lines / 2, result.lines -| lines))) * 20
        else
            std.math.clamp(y, top - last, top);
        if (target != y) {
            ui.setScrollOffset(c, id, .y, target);
            c.changed = true;
        }
    }
    source.end();
    s.caret = result.caret;
    if (result.changed and c.input.key == .enter and !c.input.ctrl) {
        s.caret = indent.afterNewline(&w.input, s.caret);
        w.input.want_caret = s.caret;
    }
    const code = w.input.text();
    const suggestion_text = if (result.focused) s.cachedCompletion(w, page, code, s.caret) else "";
    var changed = result.changed;
    var prefix_start = @min(s.caret, code.len);
    while (prefix_start > 0 and (std.ascii.isAlphanumeric(code[prefix_start - 1]) or code[prefix_start - 1] == '_')) prefix_start -= 1;
    const candidate = if (suggestion_text.len != 0) code[prefix_start..@min(s.caret, code.len)] else "";
    const candidate_bar = ui.div(c).row().wFull().h(26).itemsCenter().gap(6).px(6).bg(v.elevated).rounded(4);
    defer candidate_bar.end();
    if (suggestion_text.len != 0) {
        v.mono(c, "补全", 11, v.muted);
        if (v.button(c, "", c.print("{s}{s}", .{ candidate, suggestion_text }), "→", true)) {
            const at = @min(s.caret, w.input.text().len);
            _ = w.input.insert(at, suggestion_text);
            w.input.want_caret = at + suggestion_text.len;
            changed = true;
        }
        v.mono(c, if (s.caret == code.len) "→ 接受" else "点击插入", 11, v.muted);
    } else {
        v.mono(c, "补全", 11, v.muted);
        ui.text(c, "输入 C 标识符显示候选", .{ .size = 11, .color = v.faint });
    }
    return changed;
}

pub fn view(w: *W, c: *C) void {
    const s = &w.arm_edit.expression;
    if (w.database != null) return v.text(c, "正在保存数据库…", 14, v.muted);
    s.sync(w, c);
    const page = w.originalPage(.pseudocode) orelse return v.text(c, "请重新打开伪代码。", 14, v.gold);
    if (s.line_number) |i| if (i >= page.lines.len) return v.text(c, "此行属于已重编译的方法，请使用 Alt+Shift+E。", 14, v.gold);
    if (page.generation != s.generation) return v.text(c, "伪代码已更新，请重新选择。", 14, v.gold);
    const small = c.size.w < 560;
    const submit = !c.input.repeat and c.shortcut(.{ .key = ui.Shortcut.enter, .ctrl = true });
    const bar = ui.div(c).row().wFull().itemsCenter().gap(8);
    if (s.line_number != null) {
        v.text(c, "行内编辑 · 汇编预览", 14, v.accent);
    } else {
        const mode = ui.div(c).row().w(150).rounded(6).bg(v.elevated).p(3);
        if (v.segment(c, "编辑稿", !s.show_original) and s.show_original) {
            s.show_original = false;
            w.input.focus();
        }
        if (v.segment(c, "原文", s.show_original)) s.show_original = true;
        mode.end();
    }
    v.space(c);
    if (!small) v.mono(c, c.print("ARM64   0x{x}", .{page.request.address}), 12, v.muted);
    if (!s.show_original and s.line_number == null) {
        const prefix = w.input.text()[0..@min(s.caret, w.input.text().len)];
        const column = if (mem.findScalarLast(u8, prefix, '\n')) |i| prefix.len - i else prefix.len + 1;
        v.mono(c, c.print("Ln {d}   Col {d}", .{ mem.countScalar(u8, prefix, '\n') + 1, column }), 12, v.muted);
    }
    bar.end();
    var changed = if (s.line_number) |line| single.field(w, c, page, line) else editor(w, c, submit, page);
    const row = ui.div(c).row().wFull().itemsCenter().gap(8);
    const in_place = s.ready and !s.job.?.draft.?.region.?.moved();
    v.text(c, if (in_place) "原地写入 · 无需段名" else if (s.shared) "共用段" else "仅扩容时填写", 13, v.muted);
    if (in_place) {
        v.space(c);
    } else if (s.shared) {
        v.mono(c, s.name.text(), 14, v.accent);
    } else {
        const name = ui.textField(c, &s.name, .{ .width = .{ .px = 92 }, .mono = true, .label = "扩容段", .placeholder = "段名" });
        changed = changed or (name.changed and !s.offer_whole);
    }
    if (s.macho and v.button(c, "", if (s.force_rebuild) "强制重建" else "自动布局", "", s.force_rebuild)) {
        s.force_rebuild = !s.force_rebuild;
        changed = changed or !s.offer_whole;
    }
    v.space(c);
    if (changed) {
        s.cancel();
        w.dialog_error = null;
    }
    if (w.busy()) {
        v.text(c, "分析中…", 13, v.muted);
    } else if (s.job != null and !s.ready) {
        if (v.button(c, "", "停止", "", false)) s.cancel();
    } else if (v.button(c, "", "编译预览", if (small) "" else "Ctrl+Enter", !s.ready) or submit or s.pending_line) {
        s.show_original = false;
        w.dialog_error = null;
        s.start(w, s.pending_line and s.line_number == null) catch |err| {
            s.offer_whole = s.line_number != null and mem.findAny(u8, w.input.text(), "\r\n") == null and switch (err) {
                error.UnsupportedStatement, error.UnprovenMapping, error.SharedInstruction, error.ChangedDestination, error.InstructionTooLong, error.UnsupportedExpression, error.ExpectedInteger, error.UnsupportedMultiplier, error.ExpressionTooLong, error.IntegerOutOfRange => true,
                else => false,
            };
            w.dialog_error = message(err);
        };
        if (s.job != null) c.frameIn(0.03);
        c.changed = true;
    }
    row.end();
    if (s.unchanged or (s.line_number != null and w.dialog_error != null)) single.originalPreview(w, c, page, s.line_number);
    if (s.ready) preview(s.job.?, c);
    if (s.line_number != null and !s.ready) v.space(c);
    const d = &s.diagnostic;
    const status = if (w.dialog_error) |err| blk: {
        const detail = if (d.len > 0) d.text() else err;
        break :blk if (d.line > 0) c.print("第 {d} 行 · 第 {d} 列   {s}", .{ d.line, @max(1, d.column), detail }) else detail;
    } else if (s.unchanged) "原文未修改，显示原始汇编。未重新编译或生成补丁。" else if (s.ready and s.changed_signature) "签名已修改，保留原 ABI 入口。请核对参数映射和返回值转换。" else if (s.ready) "应用到数据库后，按 Ctrl+P 导出副本或移除补丁。" else if (s.job != null) "正在编译并校验原始文件…" else if (s.line_number != null) "只修改当前行，按回车预览对应的 ARM64 指令。" else "方法前可补充类型和原型。首行 // @abi int f(int x) 可纠正原签名。Ctrl+Enter 编译。";
    ui.text(c, status, .{ .size = 13, .color = if (w.dialog_error != null or s.changed_signature) v.gold else v.muted, .wrap = true });
    const footer = ui.div(c).row().wFull().itemsCenter().gap(8);
    defer footer.end();
    const stored = w.arm_edit.patches.method(page.request.address);
    if (stored != null) v.text(c, "已存补丁", 12, v.gold);
    if (s.offer_whole and !w.busy() and stored == null) {
        if (v.button(c, "", "整函数编译预览", "", true)) {
            s.expandLine(w, page) catch |err| {
                w.dialog_error = message(err);
            };
            c.changed = true;
        }
    }
    v.space(c);
    if (v.button(c, "", "取消", "", false)) return w.dismiss(c);
    if (s.ready and s.changed_signature and !s.confirmed) {
        if (v.button(c, "", "已核对 ABI", "", true)) s.confirmed = true;
    } else if (s.ready and v.button(c, "", "应用", "", true)) {
        const entry = s.job.?.draft.?;
        w.arm_edit.patches.save(w, entry.address, entry);
    }
}
