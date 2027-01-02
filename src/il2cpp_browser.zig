const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const v = @import("style.zig");
const meta = @import("il2cpp_metadata.zig");
const types = @import("il2cpp_types.zig");
const type_ui = @import("il2cpp_type_ui.zig");
const inheritance = @import("il2cpp_inheritance.zig");
const overrides = @import("il2cpp_overrides.zig");
const interfaces = @import("il2cpp_interfaces.zig");
const graph = @import("il2cpp_relation_graph.zig");
const loader = @import("il2cpp_load.zig");
const browser_filter = @import("il2cpp_browser_filter.zig");
const browser_text = @import("il2cpp_browser_text.zig");
const A = std.mem.Allocator;
const C = ui.Context;
const Section = browser_filter.Section;
pub const Format = @import("il2cpp_export.zig").Format;
pub const State = struct {
    arena: ?std.heap.ArenaAllocator = null,
    job: ?*loader.Job = null,
    metadata: ?meta.Metadata = null,
    typed: bool = false,
    prompted: bool = false,
    structures: @import("il2cpp_import.zig").State = .{},
    path: []const u8 = "",
    query: ui.TextBuffer = .{},
    section: Section = .types,
    image: ?usize = null,
    indices: []usize = &.{},
    count: usize = 0,
    selected: usize = 0,
    reveal: bool = true,
    interface_view: ?u32 = null,
    show_graph: bool = false,
    relation: graph.Index = .{},
    exporting: ?Format = null,
    error_text: []const u8 = "",
    status: []const u8 = "",
    links: @import("il2cpp_links.zig").State = .{},
    symbols: @import("il2cpp_names.zig").State = .{},
    pub fn deinit(s: *State, a: A) void {
        if (s.job) |job| job.destroy();
        s.structures.deinit();
        s.symbols.deinit(a);
        s.relation.deinit();
        if (s.arena) |*arena| arena.deinit();
        s.query.deinit();
        s.* = .{};
    }
    pub fn context(s: *const State, w: *const W) ?types.Context {
        if (!s.typed) return null;
        const page = w.cached(.object) orelse return null;
        if (s.links.generation != page.generation) return null;
        return .{ .data = s.metadata.?, .runtime = page.object.?.il2cpp_runtime.? };
    }
    pub fn open(s: *State, w: *W) void {
        if (w.inventory != null) s.prompted = true;
        s.exporting = null;
        s.error_text = "";
        s.status = "";
        s.links.message = "";
        s.symbols.visible = false;
        if (s.metadata == null and w.book.managed.methods.len > 0) return s.symbols.show(w, null);
        if (s.metadata == null) w.input.focus() else if (s.links.method == null) s.query.focus();
    }
    pub fn load(s: *State, w: *W, path: []const u8) anyerror!void {
        if (std.mem.trim(u8, path, " \t\r\n").len == 0 or std.mem.findScalar(u8, path, 0) != null) return error.InvalidPath;
        if (s.job != null or w.il2cpp_reports.job != null) return error.Busy;
        s.job = try loader.Job.start(w.engine.gpa, w.engine.io, path);
        s.error_text = "";
        s.status = "正在读取元数据…";
    }
    pub fn detected(w: *const W) bool {
        const inv = w.inventory orelse return false;
        const file = std.fs.path.basename(inv.request.path);
        if (std.ascii.eqlIgnoreCase(file, "GameAssembly.dll") or std.ascii.eqlIgnoreCase(file, "libil2cpp.so")) return true;
        const page = w.cached(.object) orelse return false;
        return (page.object.?.il2cpp orelse return false).len != 0;
    }
    pub fn sync(s: *State, w: *W) void {
        if (!s.prompted and s.metadata == null and s.job == null and w.dialog == null and w.inventory != null and
            w.database == null and !w.offline and w.database_path.text().len == 0 and !w.recovered and
            w.book.managed.methods.len == 0 and !w.busy() and w.menu == null and detected(w)) w.openDialog(.il2cpp);
        const job = s.job orelse return;
        if (job.isBusy()) return;
        s.job = null;
        const owned = job.finish() catch |err| {
            s.error_text = switch (err) {
                error.Cancelled => "已取消元数据解析。",
                error.FileNotFound => "找不到元数据文件。",
                error.StreamTooLong => "元数据文件超过 512 MiB。",
                error.BadMagic => "文件不是 IL2CPP 元数据。",
                error.UnsupportedVersion => "不支持的 IL2CPP 元数据版本。",
                error.UnsupportedLayout => "无法识别记录宽度，请检查文件版本和区段计数。",
                error.InvalidMetadata => "元数据结构无效或已损坏。",
                error.OutOfMemory => "内存不足。",
                else => "无法读取元数据文件。",
            };
            s.status = if (err == error.Cancelled) "已取消，可重新解析" else "解析失败，可重试";
            return;
        };
        s.deinit(w.engine.gpa);
        s.prompted = w.inventory != null;
        s.arena = owned.arena;
        s.metadata = owned.metadata;
        s.path = owned.path;
        s.indices = owned.indices;
        s.filter();
        s.query.focus();
        s.status = "已完成元数据索引";
    }
    fn input(s: *State, w: *W, c: *C) void {
        if (s.job) |job| {
            if (loader.viewProgress(job, c)) job.cancel();
            return;
        }
        if (detected(w)) {
            v.text(c, "已识别 IL2CPP", 15, v.mint);
            ui.text(c, "请选择同一构建的 global-metadata.dat。验证原生类型和偏移后，将自动添加结构体。", .{ .size = 13, .color = v.ink, .wrap = true });
        }
        const line = ui.div(c).row().wFull().itemsCenter().gap(6);
        const area = ui.div(c).row().w(0).grow();
        const f = ui.textField(c, &w.input, .{ .width = .fill, .mono = true, .placeholder = "global-metadata.dat 路径" });
        area.end();
        const browse = v.tool(c, "folder", "选择元数据文件", true);
        line.end();
        if (f.changed) s.error_text = "";
        if (browse) {
            const paths = @import("nanoui").dialog.open(w.engine.gpa, .{ .title = "选择 global-metadata.dat" }) catch {
                s.error_text = "无法打开文件选择器，请输入路径。";
                return;
            } orelse return;
            defer @import("nanoui").dialog.freePaths(w.engine.gpa, paths);
            if (paths.len != 0) w.input.set(paths[0]);
        }
        if (v.button(c, "doc.text", if (s.error_text.len == 0) "解析元数据" else "重新解析", "Enter", true) or f.submitted) {
            s.load(w, w.input.text()) catch |err| {
                s.error_text = switch (err) {
                    error.InvalidPath => "请输入 global-metadata.dat 路径。",
                    error.FileNotFound => "找不到元数据文件。",
                    error.StreamTooLong => "元数据文件超过 512 MiB。",
                    error.BadMagic => "文件不是 IL2CPP 元数据。",
                    error.UnsupportedVersion => "不支持的 IL2CPP 元数据版本。",
                    error.UnsupportedLayout => "无法识别记录宽度，请检查文件版本和区段计数。",
                    error.InvalidMetadata => "元数据结构无效或已损坏。",
                    error.OutOfMemory => "内存不足。",
                    else => "无法读取元数据文件。",
                };
            };
            c.changed = true;
        }
        if (s.error_text.len != 0) v.text(c, s.error_text, 12, v.red);
    }
    fn showClass(s: *State, data: meta.Metadata, target: usize) bool {
        if (target >= data.classes.len) return false;
        s.section = .types;
        s.image = null;
        s.interface_view = null;
        s.relation.slots = false;
        s.query.clear();
        s.filter();
        for (s.indices[0..s.count], 0..) |index, pos| if (index == target) {
            s.selected = pos;
            s.reveal = true;
            s.links.select(null);
            return true;
        };
        return false;
    }

    pub fn locate(s: *State, owner: usize, member: ?usize, field: bool) void {
        s.show_graph = false;
        s.symbols.visible = false;
        if (!s.showClass(s.metadata.?, owner)) return;
        if (field) s.links.field = member else s.links.select(member);
        s.links.locating = true;
    }
    fn showMethod(s: *State, data: meta.Metadata, owner: usize, method: usize) bool {
        if (!s.showClass(data, owner) or method >= data.classes[owner].methods.len) return false;
        s.links.select(method);
        return true;
    }
    fn choose(s: *State, section: Section, image: ?usize) void {
        s.section = section;
        s.image = image;
        s.relation.slots = false;
        s.query.clear();
        s.filter();
    }

    fn filter(s: *State) void {
        const data = s.metadata.?;
        const q = std.mem.trim(u8, s.query.text(), " \t");
        s.count = browser_filter.apply(data, s.section, s.image, q, s.indices);
        s.selected = 0;
        s.links.select(null);
        s.reveal = true;
        s.status = "";
    }
    fn keyboard(s: *State, c: *C, submitted: bool) void {
        if (s.count == 0 or s.exporting != null) return;
        const editing = c.focus != 0 and c.focus == s.query.last_id;
        if (s.section == .types and s.links.linked != 0) {
            const class = s.metadata.?.classes[s.indices[s.selected]];
            if (!editing and s.links.move(c, class)) return;
            if (class.methods.len > 0 and (submitted or (s.links.method == null and (c.input.key == .enter or (!editing and c.input.key == .right))))) {
                const q = std.mem.trim(u8, s.query.text(), " \t");
                var index: usize = 0;
                for (class.methods, 0..) |m, i| {
                    if (browser_filter.contains(m.name, q)) {
                        index = i;
                        break;
                    }
                }
                s.links.select(index);
                c.focusId(0);
                c.input.key = null;
                c.changed = true;
                return;
            }
        }
        const old = s.selected;
        const last = s.count - 1;
        switch (c.input.key orelse return) {
            .up => s.selected -|= 1,
            .down => s.selected = @min(s.selected + 1, last),
            .page_up => s.selected -|= 8,
            .page_down => s.selected = @min(s.selected + 8, last),
            .home, .end => |key| {
                if (c.focus != 0 and c.focus == s.query.last_id) return;
                s.selected = if (key == .home) 0 else last;
            },
            else => return,
        }
        c.input.key = null;
        if (old != s.selected) {
            s.reveal = true;
            s.links.select(null);
        }
        c.changed = true;
    }

    pub fn view(s: *State, w: *W, c: *C) void {
        if (s.symbols.visible) return s.symbols.view(w, c);
        const data = s.metadata orelse return s.input(w, c);
        const small = c.size.w < 700;
        const top = ui.div(c).row().wFull().gap(6).itemsCenter();
        v.mono(c, c.print("v{d}", .{data.version}), 13, v.mint);
        const summary = ui.div(c).row().w(0).grow().clip();
        v.text(c, if (small) c.print("{d} 类型 · {d} 方法", .{ data.classes.len, data.methods.len }) else c.print("{d} 类型 · {d} 方法 · {d} 字段 · {d} 映像 · {d} 字符串", .{ data.classes.len, data.methods.len, data.fields.len, data.images.len, data.literals.len }), 12, v.muted);
        summary.end();
        const linked = s.links.status(w, c);
        if (linked.len != 0) v.text(c, linked, 12, if (s.links.linked > 0 and s.links.message.len == 0) v.mint else v.muted);
        if (w.book.managed.methods.len > 0 and s.exporting == null and v.button(c, "", "符号", "", false)) s.symbols.show(w, null);
        const reopen = v.tool(c, "folder", "更换元数据文件", true);
        top.end();
        if (reopen) {
            w.input.set(s.path);
            w.input.want_selection = .{ 0, s.path.len };
            w.input.focus();
            s.deinit(w.engine.gpa);
            s.prompted = true;
            c.changed = true;
            return;
        }
        s.structures.view(w, c);
        const tabs = ui.div(c).row().wFull().gap(3).p(3).bg(v.elevated).rounded(7);
        if (v.segment(c, "类型", s.section == .types and !s.show_graph)) {
            s.show_graph = false;
            s.choose(.types, null);
        }
        if (v.segment(c, "关系图", s.section == .types and s.show_graph)) {
            s.show_graph = true;
            s.choose(.types, null);
        }
        if (v.segment(c, "映像", s.section == .images)) {
            s.show_graph = false;
            s.choose(.images, null);
        }
        if (v.segment(c, "字符串", s.section == .strings)) s.choose(.strings, null);
        tabs.end();
        if (s.image) |i| {
            const scope = ui.div(c).row().wFull().itemsCenter().gap(8);
            if (v.button(c, "", "全部类型", "", false)) s.choose(.types, null);
            v.text(c, data.images[i].name, 13, v.accent);
            scope.end();
        }
        const bar = ui.div(c).row().wFull().itemsCenter().gap(8);
        const field = ui.div(c).row().w(0).grow();
        const f = ui.textField(c, &s.query, .{ .width = .fill, .size = 13, .placeholder = switch (s.section) {
            .types => "搜索类型、命名空间、方法或字段",
            .images => "搜索映像名",
            .strings => "搜索字符串字面量",
        } });
        field.end();
        if (s.query.text().len != 0 and v.tool(c, "xmark", "清空搜索", true)) {
            s.query.clear();
            s.filter();
        } else if (f.changed) s.filter();
        v.text(c, c.print("{d} 项", .{s.count}), 12, v.mint);
        bar.end();
        s.keyboard(c, f.submitted);
        if (s.exporting == null and s.section == .images and s.count != 0 and (f.submitted or c.input.key == .enter)) s.choose(.types, s.indices[s.selected]);
        if (s.count == 0) {
            const empty = ui.div(c).column().wFull().grow().center().rounded(8).bg(v.bg);
            v.text(c, if (s.query.text().len != 0) "没有匹配结果" else "没有记录", 14, v.muted);
            empty.end();
        } else {
            const wrap = ui.div(c).wFull().grow().gap(10).clip();
            const panes = if (small) wrap.column() else wrap.row();
            const picked = s.list(c, data, small);
            if (s.section != .images) s.detail(w, c, data, small);
            panes.end();
            if (picked) |img| s.choose(.types, img);
        }
        if (s.exporting) |format| return s.exportForm(w, c, format);
        const bottom = ui.div(c).row().wFull().gap(6).itemsCenter();
        defer bottom.end();
        if (v.button(c, "", "诊断", "", false)) return w.openDialog(.il2cpp_diagnostics);
        if (v.button(c, "", "版本差异", "", false)) return w.openDialog(.il2cpp_diff);
        const message = ui.div(c).row().w(0).grow().clip();
        const hint = if (s.section == .images) "点击映像或按 Enter 查看类型" else if (s.section == .types and s.links.linked > 0) "← 类型    → 方法    ↑ ↓ 选择    双击跳转" else "↑ ↓ 选择    PgUp / PgDn 翻页";
        v.text(c, if (s.status.len > 0) s.status else if (small) "" else hint, 12, if (s.status.len > 0) v.mint else v.muted);
        message.end();
        if (s.structures.job == null and v.button(c, "", "导出 C 头", "", false)) s.prepare(w, .h);
        if (@import("il2cpp_links.zig").State.pending(w)) {
            v.text(c, if (small) "关联中" else "等待地址索引", 12, v.muted);
        } else if (v.button(c, "", "导出 JSON", "", false)) s.prepare(w, .json);
    }

    fn list(s: *State, c: *C, data: meta.Metadata, small: bool) ?usize {
        const panel = ui.div(c).column().rounded(8).bg(v.bg).clip();
        const pane = if (s.section == .images) panel.sizeFull() else if (small) panel.wFull().h(if (c.size.h < 575) 92 else 138) else panel.w(305).hFull();
        defer pane.end();
        const h = if (pane.interaction().rect) |r| r.h else 0;
        const y = @as(f32, @floatFromInt(s.selected)) * 46;
        ui.key(c, @tagName(s.section));
        var rows = ui.list(c, .{ .count = s.count, .row_height = 46, .scroll_to = if (s.reveal) @max(0, y - h * 0.45) else null });
        defer rows.end();
        s.reveal = false;
        var picked: ?usize = null;
        while (rows.next()) |pos| {
            const i = s.indices[pos];
            const active = pos == s.selected;
            ui.keyInt(c, i);
            const row = ui.div(c).column().wFull().h(46).px(10).py(5).gap(2).bg(if (active) v.selected else v.bg).hover(v.hover).control().clip();
            defer row.end();
            const label = switch (s.section) {
                .types => data.classes[i].name,
                .images => data.images[i].name,
                .strings => browser_text.preview(c, data.literals[i].text),
            };
            v.text(c, label, 14, if (active) v.accent else v.ink);
            const info = switch (s.section) {
                .types => c.print("#{d}   {s}", .{ i, if (data.classes[i].namespace.len == 0) "全局" else data.classes[i].namespace }),
                .images => c.print("#{d}   {d} 个类型 · 起点 {d}", .{ i, data.images[i].type_count, data.images[i].type_start }),
                .strings => c.print("#{d}   {d} B", .{ i, data.literals[i].length }),
            };
            v.text(c, info, 11, v.muted);
            if (row.clicked()) {
                c.focusId(0);
                s.selected = pos;
                s.links.select(null);
                if (s.section == .images) picked = i;
                c.changed = true;
            }
        }
        return picked;
    }
    fn detail(s: *State, w: *W, c: *C, data: meta.Metadata, small: bool) void {
        const i = s.indices[s.selected];
        ui.keyInt(c, i);
        const panel = ui.div(c).column().grow().gap(6).clip();
        const pane = if (small) panel.wFull() else panel.w(0).hFull();
        defer pane.end();
        if (s.section == .strings) {
            const lit = data.literals[i];
            const line = ui.div(c).row().wFull().itemsCenter();
            v.mono(c, c.print("#{d} · {d} B", .{ i, lit.length }), 13, v.muted);
            v.space(c);
            const quoted = browser_text.quote(c, lit.text);
            if (v.button(c, "doc.on.doc", "复制字面量", "", false)) c.clipboard.write(c.clipboard.ctx, quoted);
            line.end();
            @import("strings.zig").literalLinks(w, c, i);
            const box = ui.div(c).column().wFull().grow().scrollY().p(8).rounded(6).bg(v.bg);
            ui.text(c, quoted, .{ .size = 13, .mono = true, .wrap = true, .color = v.mint });
            box.end();
            return;
        }
        const class = data.classes[i];
        const ctx = s.context(w);
        if (s.show_graph) {
            const generation = if (w.cached(.object)) |page| page.generation else 0;
            if (@import("il2cpp_relation_graph_ui.zig").prepare(&s.relation, w.engine.gpa, data, ctx, generation, c, i)) |action| switch (action) {
                .focus => |target| _ = s.showClass(data, target),
                .members => s.show_graph = false,
                .api => |id| s.relation.api = id,
                .method => |hit| {
                    if (hit.owner) |owner| {
                        if (hit.method) |method| _ = s.showMethod(data, owner, method);
                    }
                },
                .slots => s.relation.slots = true,
                .back => s.relation.slots = false,
            };
            return;
        }
        v.text(c, if (class.namespace.len == 0) class.name else c.print("{s}.{s}", .{ class.namespace, class.name }), 15, v.ink);
        const note = if (ctx != null) " · 已核对类型表" else if (s.links.linked > 0) " · 无匹配类型表" else "";
        v.text(c, c.print("{d} 个字段 · {d} 个方法 · {d} 个接口{s}", .{ class.fields.len, class.methods.len, class.interfaces.len, note }), 12, v.muted);
        if (class.parent) |parent| if (parent < data.classes.len) {
            const base = data.classes[parent];
            const base_name = if (base.namespace.len == 0) base.name else c.print("{s}.{s}", .{ base.namespace, base.name });
            const base_button = ui.div(c).row().wFull().h(30).px(8).itemsCenter().gap(6).rounded(5).bg(v.panel).hover(v.hover).control().tooltip("打开直接基类", .{});
            v.text(c, "基类", 11, v.muted);
            ui.text(c, base_name, .{ .size = 12, .mono = true, .color = v.accent, .truncate = .ellipsis });
            if (base_button.clicked()) {
                if (std.mem.findScalar(usize, s.indices[0..s.count], parent)) |pos| {
                    s.selected = pos;
                    s.reveal = true;
                }
            }
            base_button.end();
        };
        var relation_buffer: [2048]u8 = undefined;
        const relation = inheritance.relation(data.classes, i, &relation_buffer);
        var relation_owner: ?usize = null;
        var relation_method: ?usize = null;
        if (relation.len > 0 and (class.parent != null or class.value_type)) {
            v.text(c, c.print("继承 · {s}", .{relation}), 11, v.muted);
        }
        if (ctx) |typed| if (class.interfaces.len > 0) {
            const interface_row = ui.div(c).row().wFull().itemsCenter().gap(5).clip();
            v.text(c, "接口", 11, v.muted);
            for (class.interfaces) |type_index| {
                const owner = typed.classIndex(type_index) orelse continue;
                var full: [256]u8 = undefined;
                const text = inheritance.fullName(data.classes[owner], &full);
                if (text.len == 0) continue;
                if (v.button(c, "", text, "", false)) {
                    s.interface_view = type_index;
                    c.changed = true;
                }
            }
            interface_row.end();
            if (s.interface_view) |type_index| {
                const methods = interfaces.map(typed, i, type_index);
                const mapping_panel = ui.div(c).column().wFull().gap(3).p(6).rounded(6).bg(v.panel).clip();
                defer mapping_panel.end();
                v.text(c, "接口实现映射", 12, v.muted);
                if (methods.len == 0) {
                    v.text(c, "没有可验证的接口方法", 12, v.faint);
                } else for (methods, 0..) |target, method_index| {
                    var buf: types.Buffer = undefined;
                    const signature = typed.signature(&buf, target, target.name);
                    const found = interfaces.resolve(typed, i, type_index, target);
                    const label = switch (found.status) {
                        .matched => "已实现",
                        .missing => "缺失",
                        .conflict => "冲突",
                        .generic => "泛型入口",
                        .candidate => "候选入口",
                    };
                    const row = ui.div(c).row().wFull().h(30).itemsCenter().gap(6).control().hover(v.hover);
                    defer row.end();
                    ui.text(c, if (signature.len > 0) signature else target.name, .{ .size = 12, .mono = true, .truncate = .ellipsis });
                    v.text(c, label, 11, switch (found.status) {
                        .matched => v.mint,
                        .missing => v.gold,
                        .conflict => v.red,
                        .generic, .candidate => v.blue,
                    });
                    if (found.status == .matched and row.clicked()) {
                        relation_owner = found.owner;
                        relation_method = found.method;
                    }
                    _ = method_index;
                }
            }
        };
        if (relation_owner) |owner| {
            if (relation_method) |method| _ = s.showMethod(data, owner, method);
            return;
        }
        v.rule(c);
        const q = std.mem.trim(u8, s.query.text(), " \t");
        const n = class.fields.len + class.methods.len;
        if (n == 0) return v.text(c, "此类型没有字段或方法", 13, v.faint);
        const target = if (s.links.method) |idx| class.fields.len + idx else s.links.field orelse 0;
        var items = ui.list(c, .{ .count = n, .row_height = 40, .scroll_to = if (s.links.reveal) @floatFromInt(target * 40) else null });
        s.links.reveal = s.links.locating;
        s.links.locating = false;
        var jump: ?u64 = null;
        while (items.next()) |j| {
            const is_field = j < class.fields.len;
            const name = if (is_field) class.fields[j].name else class.methods[j - class.fields.len].name;
            var buf: types.Buffer = undefined;
            const field = if (is_field and ctx != null) ctx.?.field(&buf, i, j) else types.Field{};
            const rendered = if (is_field) field.declaration else if (ctx) |lookup| lookup.signature(&buf, class.methods[j - class.fields.len], name) else "";
            const display = if (rendered.len != 0) c.alloc().dupe(u8, rendered) catch @panic("OOM") else name;
            ui.keyInt(c, j);
            const active = (s.links.method != null or s.links.field != null) and j == target;
            const bg = if (active) v.selected else if (q.len > 0 and browser_filter.contains(name, q)) v.hover else v.panel;
            const item = ui.div(c).column().wFull().h(40).px(6).py(3).gap(1).rounded(4).bg(bg).tooltip(display, .{});
            const selectable = !is_field and s.links.linked > 0 and s.exporting == null;
            const line = if (selectable) item.hover(v.hover).control() else item;
            defer line.end();
            const title = ui.div(c).row().wFull().itemsCenter().gap(4);
            const label = ui.div(c).row().w(0).grow().clip();
            v.text(c, display, 13, if (is_field) v.mint else v.accent);
            label.end();
            if (!is_field) {
                const idx = j - class.fields.len;
                const address = class.methods[idx].address;
                if (address) |va| v.mono(c, c.print("0x{x}", .{va}), 12, v.mint) else if (selectable) v.text(c, "未关联", 11, v.muted);
                if (selectable and line.clicked()) {
                    s.links.select(idx);
                    c.focusId(0);
                    c.changed = true;
                    if (c.input.click_count == 2) jump = address;
                }
            }
            title.end();
            if (is_field) {
                v.text(c, c.print("{s} · 类型索引 {d}", .{ type_ui.offsetText(c, field), class.fields[j].type_index }), 11, v.muted);
            } else {
                const m = class.methods[j - class.fields.len];
                const slot = if (m.slot == 0xffff) "" else c.print(" · 虚槽 {d}", .{m.slot});
                const override_ref = if (ctx) |typed| overrides.find(typed, i, m) else null;
                const override_note = if (override_ref) |ref| c.print(" · {s}重写 {s}", .{ if (ref.interface) "接口 " else "", data.classes[ref.owner].name }) else "";
                v.text(c, c.print("方法 · {d} 个参数 · 0x{x:0>8}{s}{s}", .{ m.parameters, m.token, slot, override_note }), 11, v.muted);
                if (override_ref) |ref| if (v.button(c, "", if (ref.interface) "接口实现" else "父类方法", "", false)) {
                    relation_owner = ref.owner;
                    relation_method = ref.method;
                };
            }
        }
        items.end();
        if (relation_owner) |owner| {
            if (relation_method) |method| _ = s.showMethod(data, owner, method);
            return;
        }
        if (jump) |va| return s.links.visit(w, c, .assembly, va);
        if (s.exporting == null) if (s.links.method) |idx| {
            if (ctx) |lookup| {
                var buf: types.Buffer = undefined;
                const method = class.methods[idx];
                const sig = lookup.signature(&buf, method, c.print("{s}::{s}", .{ class.name, method.name }));
                if (sig.len > 0) type_ui.signature(c, c.alloc().dupe(u8, sig) catch @panic("OOM"));
            }
            s.links.actions(w, c, class.methods[idx], small, c.focus == 0 or c.focus != s.query.last_id);
        };
    }
    fn prepare(s: *State, w: *W, format: Format) void {
        s.exporting = format;
        s.status = "";
        s.error_text = "";
        var buffer: [64]u8 = undefined;
        w.input.set(std.fmt.bufPrint(&buffer, "il2cpp_{d}.{s}", .{ s.metadata.?.version, @tagName(format) }) catch unreachable);
        w.input.want_selection = .{ 0, w.input.text().len };
        w.input.focus();
    }

    fn exportForm(s: *State, w: *W, c: *C, format: Format) void {
        const field = ui.textField(c, &w.input, .{ .width = .fill, .size = 13, .placeholder = "导出到新文件" });
        if (field.changed) s.error_text = "";
        if (s.error_text.len != 0) v.text(c, s.error_text, 12, v.red);
        const line = ui.div(c).row().wFull().itemsCenter().gap(6);
        defer line.end();
        v.text(c, "全部记录", 12, v.muted);
        v.space(c);
        if (v.button(c, "", "取消", "", false)) {
            s.exporting = null;
            return;
        }
        if (v.button(c, "", "确认导出", "", true) or field.submitted) {
            const layouts = if (s.typed and s.structures.message.len == 0 and s.structures.job == null) w.types.managed.text else "";
            exportFile(w.engine.io, w.input.text(), s.metadata.?, s.context(w), format, layouts) catch |err| {
                s.error_text = @import("export_source.zig").errorMessage(err);
                return;
            };
            s.status = if (format == .json) "已导出 JSON" else "已导出 C 头";
            s.exporting = null;
            c.focusId(0);
        }
    }
};

pub const exportFile = @import("il2cpp_export.zig").exportFile;
