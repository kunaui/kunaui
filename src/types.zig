const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const kuna = @import("kuna.zig");
const source = @import("source.zig");
const global_types = @import("global_types.zig");
const v = @import("style.zig");
const Allocator = std.mem.Allocator;
const Transaction = @import("mcp_history.zig").Transaction;
const Check = @import("rename_field.zig").Check;

const Action = union(enum) { types: []const u8, signatures, current };
const Batch = struct {
    action: Action,
    arena: std.heap.ArenaAllocator,
    requests: []const kuna.Request = &.{},
    pages: []*kuna.Snapshot = &.{},
    done: usize = 0,
    field: ?Check = null,
    checks: []const Check = &.{},
    transaction: ?Transaction = null,
    globals: []const source.Global = &.{},
};

pub const Change = struct { address: u64, value: []const u8 };

const Tab = enum { source, structures, enums };

pub const Library = struct {
    editor: @import("struct_editor.zig").Editor = .{},
    enums: @import("enum_editor.zig").Editor = .{},
    preview: @import("signatures.zig").Preview = .{},
    text: []const u8 = "",
    managed: @import("il2cpp_structs.zig").Catalog = .{},
    globals: []const source.Global = &.{},
    batch: ?Batch = null,
    message: ui.TextBuffer = .{},
    success: bool = false,
    sequence: u64 = 0,
    committed: u64 = 0,

    pub fn declarations(self: *const Library, w: *const W) source.Declarations {
        return .{ .text = self.text, .globals = self.globals, .managed = &self.managed, .abi = @import("field_link.zig").targetAbi(w) };
    }

    pub fn deinit(self: *Library, a: Allocator) void {
        self.abort(a);
        self.editor.deinit(a);
        self.enums.deinit(a);
        self.preview.deinit();
        a.free(self.text);
        self.managed.deinit(a);
        global_types.free(a, self.globals);
        self.message.deinit();
        self.* = .{};
    }

    pub fn abort(self: *Library, a: Allocator) void {
        const b = self.batch orelse return;
        for (b.pages[0..b.done]) |snap| snap.destroy();
        if (b.transaction) |tx| tx.abort();
        if (b.action == .types) a.free(b.action.types);
        b.arena.deinit();
        self.batch = null;
    }

    pub fn open(self: *Library, w: *W) void {
        self.editor.deinit(w.engine.gpa);
        self.enums.deinit(w.engine.gpa);
        self.preview.deinit();
        self.message.clear();
        self.success = false;
        w.input.set(self.text);
    }

    fn tab(self: *const Library) Tab {
        if (self.enums.mode != .hidden) return .enums;
        return if (self.editor.mode == .source) .source else .structures;
    }

    fn commit(self: *Library, w: *W, c: *ui.Context) bool {
        return switch (self.tab()) {
            .source => true,
            .structures => self.editor.commit(w, c),
            .enums => self.enums.commit(w, c),
        };
    }

    fn apply(self: *Library, w: *W, c: *ui.Context) void {
        self.success = false;
        if (!self.commit(w, c)) return;
        const input = std.mem.trim(u8, w.input.text(), " \t\r\n");
        if (std.mem.eql(u8, input, self.text)) return self.message.set("类型声明没有变化。");
        _ = source.declarations(c.alloc(), input) catch |err| {
            self.message.set(switch (err) {
                error.InvalidBraces => "请检查花括号是否配对。",
                error.MissingSemicolon => "请在每条声明末尾加分号。",
                error.LibraryTooLarge, error.TooManyDeclarations => "最多 128 条声明，共 32 KiB。",
                else => "仅支持 C 类型声明，请移除注释、宏和其他指令。",
            });
            return;
        };
        self.applyDeclarations(w, w.engine.gpa.dupe(u8, input) catch @panic("OOM"));
    }

    // 接管候选声明，整批验证完成前保留旧类型库。
    pub fn applyDeclarations(self: *Library, w: *W, owned: []const u8) void {
        self.validateLibrary(w, owned, null, &.{});
    }

    fn validateLibrary(self: *Library, w: *W, owned: []const u8, transaction: ?Transaction, checks: []const Check) void {
        const a = self.begin(w, .{ .types = owned });
        self.batch.?.transaction = transaction;
        self.batch.?.checks = checks;
        self.batch.?.globals = global_types.candidate(a, w, if (transaction) |tx| tx.globalChanges() else &.{}, if (transaction) |tx| tx.reverse else false, owned) catch |err| {
            self.message.set(global_types.message(err));
            if (transaction) |tx| if (tx.origin == .desktop) w.error_message.set(self.message.text());
            return self.abort(w.engine.gpa);
        };
        var requests: std.ArrayList(kuna.Request) = .empty;
        var pages = w.pages.ofKind(.pseudocode);
        while (pages.next()) |p| {
            var req = p.*.request;
            if (transaction) |tx| {
                for (tx.functions()) |item| if (item.address == req.address) {
                    req.edits = tx.edits(item);
                    break;
                };
            }
            requests.append(a, req) catch @panic("OOM");
        }
        if (w.pages.store) |s| if (s.broken != 0) {
            self.abort(w.engine.gpa);
            return self.message.set("缓存页读取失败，未应用声明。");
        };
        // 没有伪代码缓存时，用一个已知函数验证声明。
        if (requests.items.len == 0) {
            const inv = w.inventory.?;
            if (inv.functions.len == 0) {
                self.abort(w.engine.gpa);
                return self.message.set("请先创建函数以验证类型声明。");
            }
            requests.append(a, .{
                .kind = .pseudocode,
                .address = (w.symbol() orelse inv.functions[0]).address,
                .stamp = inv.request.stamp,
                .path = inv.request.path,
                .slice = inv.request.slice,
            }) catch @panic("OOM");
        }
        self.launch(w, requests.items);
    }

    fn request(w: *const W, address: u64) kuna.Request {
        const inv = w.inventory.?;
        return .{ .kind = .pseudocode, .address = address, .stamp = inv.request.stamp, .path = inv.request.path, .slice = inv.request.slice };
    }

    pub fn fetchCurrent(self: *Library, w: *W) void {
        const a = self.begin(w, .current);
        const requests = a.alloc(kuna.Request, 1) catch @panic("OOM");
        requests[0] = request(w, w.current.address);
        self.launch(w, requests);
    }

    pub fn applySignatures(self: *Library, w: *W, changes: []const Change) void {
        const a = self.begin(w, .signatures);
        const requests = a.alloc(kuna.Request, changes.len) catch @panic("OOM");
        for (changes, requests) |change, *req| {
            req.* = request(w, change.address);
            const cached = w.pages.get(.{ .kind = .pseudocode, .address = change.address });
            const old = if (cached) |page| page.request.edits else &.{};
            // 旧快照保留到整批完成，已有修改可直接借用。
            const edits = a.alloc(source.Edit, old.len + 1) catch @panic("OOM");
            @memcpy(edits[0..old.len], old);
            edits[old.len] = .{ .kind = .prototype, .value = a.dupe(u8, change.value) catch @panic("OOM") };
            req.edits = edits;
        }
        self.launch(w, requests);
    }

    pub fn applyTransaction(self: *Library, w: *W, tx: Transaction, checks: []const Check) void {
        if (tx.libraryText() != null or tx.globalChanges().len != 0) return self.validateLibrary(w, w.engine.gpa.dupe(u8, tx.libraryText() orelse self.text) catch @panic("OOM"), tx, checks);
        const a = self.begin(w, .signatures);
        self.batch.?.transaction = tx;
        const requests = a.alloc(kuna.Request, tx.functions().len) catch @panic("OOM");
        for (requests, tx.functions()) |*req, item| {
            req.* = request(w, item.address);
            req.edits = tx.edits(item);
        }
        self.launch(w, requests);
    }

    fn begin(self: *Library, w: *W, action: Action) Allocator {
        if (w.auto.running) w.cancel();
        self.sequence +%= 1;
        self.message.clear();
        self.success = false;
        self.batch = .{ .action = action, .arena = .init(w.engine.gpa) };
        return self.batch.?.arena.allocator();
    }

    fn launch(self: *Library, w: *W, requests: []const kuna.Request) void {
        const b = &self.batch.?;
        b.requests = requests;
        b.pages = b.arena.allocator().alloc(*kuna.Snapshot, requests.len) catch @panic("OOM");
        self.next(w);
    }

    fn next(self: *Library, w: *W) void {
        const b = &self.batch.?;
        var decls = self.declarations(w);
        if (b.action == .types) {
            decls.text = b.action.types;
            decls.globals = b.globals;
        }
        w.engine.start(@import("bounds.zig").constrained(w, b.requests[b.done]), decls) catch |err| {
            self.message.set(@errorName(err));
            if (b.transaction) |tx| if (tx.origin != .mcp) w.error_message.set(self.message.text());
            self.abort(w.engine.gpa);
            return;
        };
        w.loading = .pseudocode;
    }

    // 全部成功再替换缓存，失败或取消都保留旧结果。
    pub fn accept(self: *Library, w: *W, snap: *kuna.Snapshot) void {
        const b = &self.batch.?;
        b.pages[b.done] = snap;
        b.done += 1;
        const a = w.engine.gpa;
        if (snap.problem) |problem| {
            var buf: [48]u8 = undefined;
            self.message.set(std.fmt.bufPrint(&buf, "0x{x} · ", .{snap.request.address}) catch unreachable);
            _ = self.message.insert(self.message.text().len, problem);
            if (b.transaction) |tx| if (tx.origin != .mcp) w.error_message.set(self.message.text());
            return self.abort(a);
        }
        if (b.transaction) |tx| if (tx.origin == .arguments and !@import("argument_types.zig").matches(tx, snap)) {
            self.message.set("反编译后未找到所选实参类型或返回值类型，已取消整批修改。");
            w.error_message.set(self.message.text());
            return self.abort(a);
        };
        if (b.transaction) |tx| if (tx.origin == .chat and !@import("chat_review.zig").matches(tx, snap)) {
            self.message.set("反编译结果与建议不符，已保留原伪代码。");
            w.error_message.set(self.message.text());
            return self.abort(a);
        };
        // 对照原访问点，防止改名后悄悄退回无类型表达式。
        const checks = if (b.field) |*single| @as([]const Check, single[0..1]) else b.checks;
        for (checks) |check| {
            if (!check.matches(w, snap)) {
                self.message.set("反编译后未找到改名的字段，已保留原声明和伪代码。");
                return self.abort(a);
            }
        }
        if (b.done < b.requests.len) return self.next(w);
        if (b.transaction) |tx| {
            tx.check(w) catch {
                self.message.set("EditConflict · 目标已被修改，已取消整批操作。");
                if (tx.origin != .mcp) w.error_message.set(self.message.text());
                return self.abort(a);
            };
        } else switch (b.action) {
            .types => |text| @import("edit_history.zig").declarations(w, text),
            .signatures => @import("edit_history.zig").signatures(w, b.arena.allocator(), b.requests),
            .current => {},
        }
        w.find.pages = null;
        w.find.hits.clearRetainingCapacity();
        for (b.pages) |page| {
            const key: @import("project.zig").Key = .{ .kind = .pseudocode, .address = page.request.address };
            if (b.action == .types and !w.pages.contains(key)) {
                page.destroy();
                continue;
            }
            w.auto.record(w, page);
            const entry = w.pages.getOrPut(a, key) catch @panic("OOM");
            if (entry.found_existing) {
                const old = entry.value_ptr.*;
                page.restored_edits = old.restored_edits;
                if (b.transaction) |tx| {
                    if (tx.origin == .mcp) page.restored_edits = @min(page.restored_edits, page.request.edits.len);
                }
                w.source_diff.record(a, key.address, old.code, page.code);
                old.destroy();
            }
            entry.value_ptr.* = page;
            if (key.address == w.current.address) w.panels.failed.set(.pseudocode, false);
        }
        w.saved = false;
        b.done = 0;
        defer self.abort(a);
        switch (b.action) {
            .types => |text| {
                a.free(self.text);
                self.text = text;
                if (b.transaction) |tx| if (tx.globalChanges().len != 0) {
                    const next_globals = global_types.copy(a, b.globals) catch @panic("OOM");
                    global_types.free(a, self.globals);
                    self.globals = next_globals;
                    @import("globals.zig").annotationChanged(w);
                };
                w.listing.enums.refresh(w);
                b.action.types = "";
                self.message.set("已应用到工作区。保存数据库后可恢复这些类型。");
            },
            .signatures => {
                var buf: [128]u8 = undefined;
                self.message.set(std.fmt.bufPrint(&buf, "已更新 {d} 个函数。保存数据库后可离线查看。", .{b.requests.len}) catch unreachable);
            },
            .current => return @import("signatures.zig").insertCurrent(w),
        }
        const affects_current = for (b.requests) |req| {
            if (req.address == w.current.address) break true;
        } else false;
        if (affects_current and w.dialog != .rename_field) {
            w.source = .{};
            w.panels.last_code = null;
            w.panels.code_line = null;
        }
        if (b.transaction) |tx| {
            tx.commit(w);
            b.transaction = null;
        }
        w.book.dirty = true;
        w.recovery.changed();
        self.committed = self.sequence;
        self.success = true;
    }
};

pub fn declarationsField(w: *W, c: *ui.Context, submit: bool, placeholder: []const u8) void {
    // nanoui 默认用 Shift+Enter 换行，仅在声明编辑器内转换。
    const shift = c.input.shift;
    defer c.input.shift = shift;
    if (!submit and !c.input.ctrl) {
        if (c.input.key == .enter) c.input.shift = true;
        for (c.input.opsFor(w.input.last_id)) |op| {
            if (op == .command and op.command == .insert_newline) c.input.shift = true;
        }
    }
    const field = ui.textField(c, &w.input, .{ .width = .fill, .mono = true, .size = 14, .bare = true, .multiline = true, .max_lines = 16, .placeholder = placeholder });
    if (field.changed) {
        w.types.message.clear();
        w.types.success = false;
    }
}

pub fn view(w: *W, c: *ui.Context) void {
    const library = &w.types;
    const compact = c.size.w < 600;
    const submit = c.shortcut(.{ .key = ui.Shortcut.enter, .ctrl = true });
    if (library.batch == null) {
        const tabs = ui.div(c).row().wFull().itemsCenter().gap(8);
        defer tabs.end();
        for ([_][]const u8{ "C 声明", "结构体", "枚举" }, [_]Tab{ .source, .structures, .enums }) |caption, target| {
            const active = target == library.tab();
            ui.key(c, caption);
            const tab = ui.div(c).row().h(32).px(14).rounded(7).itemsCenter().bg(if (active) v.selected else v.elevated).hover(v.hover).control();
            defer tab.end();
            v.text(c, caption, 13, if (active) v.mint else v.muted);
            if (!active and tab.clicked() and library.commit(w, c)) {
                library.editor.mode = if (target == .structures) .list else .source;
                library.enums.mode = if (target == .enums) .list else .hidden;
                c.focusId(0);
                library.message.clear();
                library.success = false;
                if (target == .source) w.input.focus();
            }
        }
        v.space(c);
        if (!compact) v.text(c, c.print("应用后用 {s} 修改变量或函数签名", .{w.keys.hint(.retype)}), 12, v.muted);
    }
    const active = library.tab();
    if (active == .structures and library.batch == null) {
        library.editor.view(w, c);
    } else if (active == .enums and library.batch == null) {
        library.enums.view(w, c);
    } else {
        const edit = ui.div(c).column().wFull().h(128).grow().bg(v.bg).rounded(9).border(v.border).p(12).clip();
        {
            const caption = ui.div(c).row().wFull().h(28).itemsCenter().gap(8);
            defer caption.end();
            v.mono(c, "C  /  TYPES", 12, v.mint);
            v.space(c);
            v.mono(c, c.print("{d} B", .{w.input.text().len}), 12, v.faint);
        }
        const body = ui.div(c).column().wFull().grow().scrollY();
        if (library.batch != null) {
            ui.text(c, w.input.text(), .{ .size = 14, .mono = true, .wrap = true, .color = v.muted });
        } else {
            declarationsField(w, c, submit, "struct Pair { int x; int y; };");
            if (body.clicked()) w.input.focus();
        }
        body.end();
        edit.end();
    }
    if (library.batch) |batch| {
        v.text(c, c.print("正在验证函数 {d} / {d}，按 Esc 取消", .{ batch.done + 1, batch.requests.len }), 14, v.mint);
        return;
    }
    if (library.message.text().len > 0) {
        const msg = ui.div(c).column().wFull().maxH(85).scrollY();
        ui.text(c, library.message.text(), .{ .size = 13, .wrap = true, .color = if (library.success) v.mint else v.red });
        msg.end();
    } else v.text(c, if (active == .source) "清空后应用可移除声明。验证失败将保留旧结果。" else c.print("应用类型后更新伪代码，{s} 保存数据库。", .{w.keys.hint(.save)}), 12, v.muted);
    const row = ui.div(c).row().wFull().gap(8).itemsCenter();
    defer row.end();
    if (active == .source and v.button(c, "", "插入示例", "", false)) {
        const sample = "struct Pair {\n    int x;\n    int y;\n};\ntypedef unsigned int Count;";
        const n = w.input.text().len;
        _ = w.input.insert(n, if (n == 0) sample else "\n" ++ sample);
        w.input.focus();
        library.message.clear();
    }
    if (v.button(c, "", "还原", "", false)) library.open(w);
    v.space(c);
    if (!w.busy()) {
        if (v.button(c, "", "应用类型", if (compact) "" else "Ctrl+Enter", true) or submit) library.apply(w, c);
    } else v.text(c, "分析中…", 13, v.muted);
}
