const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const W = @import("workspace.zig").Workspace;
const v = @import("style.zig");
const loader = @import("il2cpp_load.zig");
const diag = @import("il2cpp_diagnostics.zig");
const diff = @import("il2cpp_diff.zig");
const native = @import("il2cpp_pair.zig");
const method_view = @import("il2cpp_method_view.zig");
const A = std.mem.Allocator;
const C = ui.Context;

pub const State = struct {
    from_browser: bool = false,
    report: ?diag.Report = null,
    generation: ?usize = null,
    diff_report: ?diff.Report = null,
    job: ?*loader.Job = null,
    path: ui.TextBuffer = .{},
    paired: bool = false,
    current_native: ui.TextBuffer = .{},
    other_native: ui.TextBuffer = .{},
    query: ui.TextBuffer = .{},
    hits: std.ArrayList(usize) = .empty,
    filter: ?diff.Kind = null,
    rva_only: bool = false,
    problem: []const u8 = "",
    copied: bool = false,
    selected: usize = 0,
    reveal: bool = false,
    locating: bool = false,
    method_picker: bool = false,
    method_selected: usize = 0,
    method_reveal: bool = false,
    method: method_view.State = .{},

    pub fn deinit(s: *State, a: A) void {
        s.method.deinit(a);
        if (s.job) |job| job.destroy();
        if (s.report) |*report| report.deinit(a);
        if (s.diff_report) |*report| report.deinit();
        s.hits.deinit(a);
        s.query.deinit();
        s.path.deinit();
        s.current_native.deinit();
        s.other_native.deinit();
        s.* = .{};
    }

    pub fn open(s: *State, w: *W, from_browser: bool) void {
        s.deinit(w.engine.gpa);
        s.from_browser = from_browser;
        if (w.dialog == .il2cpp_diff) {
            if (w.inventory) |inv| s.current_native.set(inv.request.path);
            s.path.focus();
        }
    }

    pub fn view(s: *State, w: *W, c: *C) void {
        if (w.il2cpp.metadata == null) return w.dismiss(c);
        if (s.method.pair != null) return s.method.view(w, c);
        if (s.method_picker) return s.methodPicker(w, c);
        if (s.locating) {
            const item = s.diff_report.?.rows[s.hits.items[s.selected]];
            w.il2cpp.locate(item.owner.?, item.member, item.category == .field);
            s.from_browser = true;
            return w.dismiss(c);
        }
        if (w.dialog == .il2cpp_diagnostics) return s.diagnostics(w, c);
        if (s.job) |job| {
            if (loader.viewProgress(job, c)) job.cancel();
            return;
        }
        if (s.diff_report == null) return s.input(w, c);
        s.results(w, c);
    }

    pub fn sync(s: *State, w: *W, c: *C) void {
        if (s.method.pair != null) s.method.sync(w, c);
        if (s.job) |job| {
            if (job.isBusy()) return;
            s.job = null;
            c.changed = true;
            s.diff_report = job.finishComparison() catch |err| {
                s.problem = switch (err) {
                    error.Cancelled => "已取消，可重新比较。",
                    error.FileNotFound => "找不到对比文件。",
                    error.CurrentNative => "无法读取当前原生文件，请检查路径和格式。",
                    error.OtherNative => "无法读取对比原生文件，请检查路径和格式。",
                    error.CurrentModulesMismatch => "当前原生文件没有可关联的方法，请核对版本。",
                    error.OtherModulesMismatch => "对比原生文件没有可关联的方法，请核对版本。",
                    error.CurrentRuntimeMismatch => "当前类型注册表与元数据不匹配。",
                    error.OtherRuntimeMismatch => "对比类型注册表与元数据不匹配。",
                    error.BadMagic => "文件头不符合 IL2CPP 元数据格式。",
                    error.UnsupportedVersion => "不支持此元数据版本。",
                    error.UnsupportedLayout, error.InvalidMetadata => "元数据表结构无效或不受支持。",
                    error.StreamTooLong => "文件超过 512 MiB。",
                    error.OutOfMemory => "内存不足，无法生成差异。",
                    else => "无法读取对比文件。",
                };
                s.path.focus();
                return;
            };
            s.search(w.engine.gpa);
            s.query.focus();
        }
    }

    fn back(s: *State, w: *W, c: *C) bool {
        if (!s.from_browser or !v.button(c, "chevron.left", "返回", "", false)) return false;
        w.dismiss(c);
        return true;
    }

    fn diagnostics(s: *State, w: *W, c: *C) void {
        const a = w.engine.gpa;
        const data = w.il2cpp.metadata.?;
        const page = w.cached(.object);
        const generation = if (page) |p| p.generation else 0;
        if (s.generation != generation) {
            if (s.report) |*report| report.deinit(a);
            s.generation = generation;
            s.copied = false;
            const evidence: ?diag.Native = if (page) |p| .{ .object = &p.object.?, .linked = w.il2cpp.links.linked } else null;
            s.report = diag.analyze(a, data, evidence) catch null;
        }
        const report = s.report orelse return v.text(c, "内存不足，无法生成诊断。", 13, v.red);
        const compact = c.size.w < 620;
        {
            const head = ui.div(c).row().wFull().itemsCenter().gap(8);
            defer head.end();
            if (s.back(w, c)) return;
            const tint = if (report.errors > 0) v.red else if (report.warnings > 0) v.gold else if (report.checked) v.mint else v.muted;
            v.text(c, report.summaryText(), 14, tint);
            v.space(c);
            if (!compact) v.text(c, c.print("v{d}   ·   {d} 个类型   ·   {d} 个方法", .{ data.version, data.classes.len, data.methods.len }), 12, v.muted);
            if (v.button(c, "doc.on.doc", if (s.copied) "已复制" else "复制报告", "", false)) {
                const text = report.text(a, data) catch return;
                defer a.free(text);
                c.clipboard.write(c.clipboard.ctx, text);
                s.copied = true;
                c.changed = true;
            }
        }
        const stats = ui.div(c).row().wFull().gap(6);
        metric(c, "错误", report.errors, if (report.errors != 0) v.red else v.muted);
        metric(c, "警告", report.warnings, if (report.warnings != 0) v.gold else v.muted);
        if (report.checked) {
            metric(c, "匹配映像", report.matched, v.ink);
            metric(c, "已关联", report.linked, v.mint);
            if (!compact) metric(c, "空槽", report.holes, v.muted);
        } else {
            metric(c, "映像", data.images.len, v.ink);
            metric(c, "方法", data.methods.len, v.ink);
        }
        stats.end();
        const body = ui.div(c).column().gap(7).wFull().grow().scrollY();
        defer body.end();
        if (report.checked) paragraph(c, "按映像名、槽数和 MethodDef 编号核对。结构一致仍需确认文件来自同一构建。", v.muted);
        if (@import("il2cpp_links.zig").State.pending(w)) paragraph(c, "正在读取原生索引，完成后自动更新。", v.accent);
        for (report.findings, 0..) |item, i| {
            ui.keyInt(c, i);
            const row = ui.div(c).column().wFull().gap(5).p(10).rounded(8).bg(v.elevated);
            defer row.end();
            const top = ui.div(c).row().wFull().itemsCenter().gap(9);
            switch (item.severity) {
                .@"error" => v.text(c, "错误", 12, v.red),
                .warning => v.text(c, "警告", 12, v.gold),
                .info => v.text(c, "信息", 12, v.accent),
            }
            v.text(c, item.title, 13, v.ink);
            top.end();
            paragraph(c, item.details, v.muted);
        }
        if (report.omitted > 0) paragraph(c, c.print("另有 {d} 条未展开，统计包含全部结果。", .{report.omitted}), v.gold);
    }

    fn input(s: *State, w: *W, c: *C) void {
        const a = w.engine.gpa;
        const head = ui.div(c).row().wFull().itemsCenter().gap(8);
        const go_back = s.back(w, c);
        head.end();
        if (go_back) return;
        const modes = ui.div(c).row().wFull().p(3).gap(3).rounded(8).bg(v.elevated);
        if (v.segment(c, "仅元数据", !s.paired)) {
            s.paired = false;
            s.problem = "";
            s.path.focus();
        }
        if (v.segment(c, "联合比较", s.paired)) {
            s.paired = true;
            s.problem = "";
            if (s.current_native.text().len == 0) s.current_native.focus() else if (s.path.text().len == 0) s.path.focus() else s.other_native.focus();
        }
        modes.end();
        const body = ui.div(c).column().wFull().grow().gap(8).scrollY();
        file(c, "当前元数据", w.il2cpp.path);
        const cached = s.cachedNative(w);
        var submit = false;
        if (s.paired) {
            if (s.entry(c, a, &s.current_native, if (cached != null) "当前原生文件 · 已关联索引" else "当前原生文件", "GameAssembly.dll 或 libil2cpp.so")) s.path.focus();
        }
        if (s.entry(c, a, &s.path, "对比元数据", "另一份 global-metadata.dat")) {
            if (s.paired and clean(&s.other_native).len == 0) s.other_native.focus() else submit = true;
        }
        if (s.paired) {
            if (s.entry(c, a, &s.other_native, "对比原生文件", "对比版本的 DLL、SO 或 Mach-O")) submit = true;
            paragraph(c, "每份元数据需配套同一构建的原生文件。核对托管类型、字段偏移和方法虚拟地址。", v.muted);
        } else paragraph(c, "按元数据索引比较映像、类型和成员。选择联合比较可核对原生地址和字段偏移。", v.muted);
        body.end();
        if (s.problem.len != 0) paragraph(c, s.problem, v.red);
        if (v.button(c, "doc.text", "开始比较", "Enter", true) or submit) s.start(w, c);
    }

    fn cachedNative(s: *State, w: *W) ?*@import("kuna.zig").Snapshot {
        const page = w.cached(.object) orelse return null;
        if (page.generation == w.il2cpp.links.generation and w.il2cpp.links.linked > 0 and std.mem.eql(u8, clean(&s.current_native), page.request.path)) return page;
        return null;
    }

    pub fn start(s: *State, w: *W, c: *C) void {
        if (s.job != null or s.diff_report != null or w.il2cpp.metadata == null) return;
        const path = clean(&s.path);
        if (!validPath(path)) {
            s.problem = "请输入对比文件路径。";
            s.path.focus();
            return;
        }
        var sources: ?native.Input = null;
        if (s.paired) {
            const current = clean(&s.current_native);
            const other = clean(&s.other_native);
            if (!validPath(current) or !validPath(other)) {
                s.problem = "请补全两份原生文件路径。";
                if (!validPath(current)) s.current_native.focus() else s.other_native.focus();
                return;
            }
            sources = .{ .current = current, .other = other, .cached = s.cachedNative(w) };
        }
        s.job = loader.Job.launch(w.engine.gpa, w.engine.io, path, w.il2cpp.metadata.?, sources) catch {
            s.problem = "无法启动比较任务。";
            return;
        };
        s.problem = "";
        c.focusId(0);
        c.changed = true;
    }

    fn entry(s: *State, c: *C, a: A, buffer: *ui.TextBuffer, label: []const u8, placeholder: []const u8) bool {
        v.text(c, label, 12, v.ink);
        ui.key(c, placeholder);
        const row = ui.div(c).row().wFull().itemsCenter().gap(6);
        const field = ui.div(c).row().w(0).grow();
        const f = ui.textField(c, buffer, .{ .width = .fill, .mono = true, .placeholder = placeholder });
        field.end();
        const browse = v.tool(c, "folder", label, true);
        row.end();
        if (f.changed) s.problem = "";
        if (browse) {
            const paths = nanoui.dialog.open(a, .{ .title = label }) catch {
                s.problem = "无法打开文件选择器，请输入路径。";
                return false;
            } orelse return false;
            defer nanoui.dialog.freePaths(a, paths);
            if (paths.len > 0) {
                buffer.set(paths[0]);
                s.problem = "";
                buffer.focus();
            }
        }
        return f.submitted;
    }

    fn search(s: *State, a: A) void {
        s.hits.clearRetainingCapacity();
        const q = std.mem.trim(u8, s.query.text(), " \t");
        for (s.diff_report.?.rows, 0..) |item, i| {
            if (s.filter != null and item.kind != s.filter) continue;
            if (s.rva_only and !item.rva_changed) continue;
            if (q.len != 0 and std.ascii.findIgnoreCase(item.title, q) == null and std.ascii.findIgnoreCase(item.before, q) == null and std.ascii.findIgnoreCase(item.after, q) == null and std.mem.indexOf(u8, category(item.category), q) == null) continue;
            s.hits.append(a, i) catch @panic("OOM");
        }
        s.selected = 0;
        s.reveal = true;
        s.copied = false;
    }

    fn methodPicker(s: *State, w: *W, c: *C) void {
        const report = s.diff_report orelse return;
        const head = ui.div(c).row().wFull().itemsCenter().gap(8);
        defer head.end();
        if (v.button(c, "chevron.left", "返回变化", "", false)) {
            s.method_picker = false;
            c.changed = true;
            return;
        }
        v.text(c, c.print("方法代码 · {d}", .{report.method_pairs.len}), 14, v.ink);
        const compact = c.size.w < 640;
        const body = ui.div(c).column().wFull().h(80).grow().rounded(8).bg(v.bg).clip();
        defer body.end();
        const row_height: f32 = if (compact) 48 else 38;
        var rows = ui.list(c, .{ .count = report.method_pairs.len, .row_height = row_height, .scroll_to = if (s.method_reveal) @as(f32, @floatFromInt(s.method_selected)) * row_height else null });
        defer rows.end();
        s.method_reveal = false;
        while (rows.next()) |i| {
            const pair = report.method_pairs[i];
            ui.keyInt(c, i);
            const row = ui.div(c).row().wFull().h(row_height).itemsCenter().px(8).gap(8).bg(if (i == s.method_selected) v.selected else v.bg).hover(v.hover).control();
            defer row.end();
            v.mono(c, c.print("{x} → {x}", .{ pair.left_address orelse 0, pair.right_address orelse 0 }), 11, v.accent);
            v.text(c, pair.title, 13, v.ink);
            if (row.clicked()) {
                s.method_selected = i;
                s.method.open(w, pair, clean(&s.current_native), clean(&s.other_native));
                c.changed = true;
            }
        }
    }

    fn results(s: *State, w: *W, c: *C) void {
        const report = s.diff_report.?;
        const compact = c.size.w < 640;
        {
            const head = ui.div(c).row().wFull().gap(6).itemsCenter();
            defer head.end();
            if (s.back(w, c)) return;
            const paths = ui.div(c).row().w(0).grow().clip().tooltip(c.print("{s}\n→ {s}", .{ w.il2cpp.path, s.path.text() }), .{});
            v.text(c, if (compact) c.print("共 {d} 项变化", .{report.total}) else c.print("{s}   →   {s}", .{ std.fs.path.basename(w.il2cpp.path), std.fs.path.basename(s.path.text()) }), 13, v.ink);
            paths.end();
            if (v.button(c, "arrow.clockwise", "重新比较", "", false)) {
                s.diff_report.?.deinit();
                s.diff_report = null;
                s.query.clear();
                s.filter = null;
                s.rva_only = false;
                s.path.focus();
                s.path.want_selection = .{ 0, s.path.text().len };
                c.changed = true;
                return;
            }
        }
        if (report.coverage) |cov| {
            const strip = ui.div(c).column().wFull().gap(4).p(8).rounded(7).bg(v.elevated);
            const counts = ui.div(c).row().wFull().itemsCenter().gap(10);
            v.text(c, c.print("VA {d} / {d}", .{ cov.address_changes, cov.addresses }), 12, v.ink);
            if (cov.relative > 0) v.text(c, c.print("RVA {d} / {d}", .{ cov.rva_changes, cov.relative }), 12, v.accent);
            if (cov.typed and !compact) v.text(c, c.print("字段偏移 {d} / {d}", .{ cov.offset_changes, cov.offsets }), 12, v.ink);
            counts.end();
            if (cov.typed and compact) v.text(c, c.print("字段偏移 {d} / {d}", .{ cov.offset_changes, cov.offsets }), 12, v.ink);
            if (cov.rebased != 0) v.text(c, c.print("{d} 个方法随基址平移，RVA 不变", .{cov.rebased}), 12, v.muted);
            if (cov.relative < cov.addresses) v.text(c, c.print("{d} 个方法缺少有效基址，仅比较 VA", .{cov.addresses - cov.relative}), 12, v.gold);
            if (!cov.typed) {
                paragraph(c, "缺少类型注册表，按索引比较类型，未核对字段偏移。", v.gold);
            } else if (cov.unresolved > 0) {
                v.text(c, c.print("{d} 处类型引用未解析，按索引比较", .{cov.unresolved}), 12, v.gold);
            }
            strip.end();
        }
        if (report.total == 0) {
            const empty = ui.div(c).column().wFull().grow().center().gap(8);
            ui.icon(c, "checkmark", .{ .size = 26, .color = v.mint });
            v.text(c, if (report.coverage != null) "已核对项未发现差异" else "未发现元数据差异", 15, v.ink);
            v.text(c, if (report.coverage != null) "只统计双方均有记录的地址和偏移" else "已比较映像、类型、字段和方法", 12, v.muted);
            empty.end();
            return;
        }
        const bar = ui.div(c).row().wFull().gap(3).p(3).bg(v.elevated).rounded(7);
        for ([_]?diff.Kind{ null, .added, .removed, .modified }) |k| {
            const n = if (k) |kind| report.counts.get(kind) else report.total;
            const label = if (k) |kind| caption(kind) else "全部";
            if (v.segment(c, if (compact and n > 999) label else c.print("{s} {d}", .{ label, n }), !s.rva_only and s.filter == k)) {
                s.rva_only = false;
                s.filter = k;
                s.search(w.engine.gpa);
            }
        }
        if (report.coverage) |cov| {
            if (cov.rva_changes != 0 and v.segment(c, if (compact) "RVA" else "RVA 变化", s.rva_only)) {
                s.rva_only = true;
                s.filter = null;
                s.search(w.engine.gpa);
            }
        }
        bar.end();
        const searchbar = ui.div(c).row().wFull().gap(7).itemsCenter();
        const field = ui.div(c).row().w(0).grow();
        const f = ui.textField(c, &s.query, .{ .width = .fill, .size = 13, .placeholder = "筛选映像、成员或值" });
        field.end();
        if (s.query.text().len != 0 and v.tool(c, "xmark", "清空筛选", true)) {
            s.query.clear();
            s.search(w.engine.gpa);
        } else if (f.changed) s.search(w.engine.gpa);
        v.text(c, c.print("{d} 项", .{s.hits.items.len}), 12, v.muted);
        searchbar.end();
        if (report.truncated) paragraph(c, c.print("只展示并筛选前 {d} 项，统计包含全部变化。", .{report.rows.len}), v.gold);
        if (s.hits.items.len == 0) {
            const empty = ui.div(c).column().wFull().grow().center();
            v.text(c, "没有匹配的变化", 14, v.muted);
            empty.end();
            return;
        }
        if (c.input.key == .up or c.input.key == .down) {
            s.selected = if (c.input.key == .up) s.selected -| 1 else @min(s.selected + 1, s.hits.items.len - 1);
            s.reveal = true;
            s.copied = false;
            c.input.key = null;
            c.changed = true;
        }
        {
            const area = ui.div(c).column().wFull().grow().rounded(8).clip().bg(v.bg);
            defer area.end();
            const h = if (area.interaction().rect) |r| r.h else 0;
            const scroll = @max(0, @as(f32, @floatFromInt(s.selected)) * 36 - h * 0.45);
            var rows = ui.list(c, .{ .count = s.hits.items.len, .row_height = 36, .scroll_to = if (s.reveal) scroll else null });
            defer rows.end();
            s.reveal = false;
            while (rows.next()) |pos| {
                const idx = s.hits.items[pos];
                const item = report.rows[idx];
                ui.keyInt(c, idx);
                const row = ui.div(c).row().wFull().h(36).itemsCenter().px(8).gap(8).bg(if (pos == s.selected) v.selected else v.bg).hover(v.hover).control().tooltip(item.title, .{});
                defer row.end();
                v.text(c, caption(item.kind), 12, switch (item.kind) {
                    .added => v.mint,
                    .removed => v.red,
                    .modified => v.gold,
                });
                v.text(c, if (item.rva_changed) "RVA" else category(item.category), 12, if (item.rva_changed) v.accent else v.muted);
                const label = ui.div(c).row().w(0).grow().clip();
                const title = if (compact and item.member != null) if (std.mem.findScalarLast(u8, item.title, ':')) |at| item.title[at + 1 ..] else item.title else item.title;
                v.text(c, title, 13, if (pos == s.selected) v.accent else v.ink);
                label.end();
                if (row.clicked()) {
                    s.selected = pos;
                    s.copied = false;
                    c.focusId(0);
                    c.changed = true;
                }
            }
        }
        const item = report.rows[s.hits.items[s.selected]];
        const pane = ui.div(c).column().wFull().h(if (compact) 120 else 104).gap(6).p(9).rounded(8).bg(v.elevated).scrollY();
        paragraph(c, item.title, v.ink);
        if (item.before.len > 0) paragraph(c, c.print("当前   {s}", .{item.before}), v.red);
        if (item.after.len > 0) paragraph(c, c.print("对比   {s}", .{item.after}), v.mint);
        pane.end();
        const actions = ui.div(c).row().wFull().gap(6).itemsCenter();
        defer actions.end();
        const note = ui.div(c).row().w(0).grow().clip();
        v.text(c, if (report.coverage != null) (if (compact) "联合比较" else "统计为变化数 / 核对数，RVA 为虚拟地址减去映像基址") else if (compact) "按表索引比较" else "type# 为元数据索引，索引重排也可能产生差异", 12, v.muted);
        note.end();
        if (!compact and report.method_pairs.len != 0 and v.button(c, "doc.text", "方法代码列表", "", false)) {
            s.method_picker = true;
            s.method_selected = 0;
            s.method_reveal = true;
            c.changed = true;
            return;
        }
        if (v.button(c, "", if (s.copied) "已复制" else "复制此项", "", false)) {
            c.clipboard.write(c.clipboard.ctx, c.print("{s} · {s} · {s}\n当前\t{s}\n对比\t{s}", .{ caption(item.kind), if (item.rva_changed) "方法 RVA 变化" else category(item.category), item.title, item.before, item.after }));
            s.copied = true;
            c.changed = true;
        }
        if (item.category == .method) {
            for (report.method_pairs) |pair| {
                if (item.owner == pair.owner and item.member == pair.left_member) {
                    if (v.button(c, "doc.text", "方法代码", "", false)) {
                        s.method.open(w, pair, clean(&s.current_native), clean(&s.other_native));
                        c.changed = true;
                        return;
                    }
                    break;
                }
            }
        }
        if (item.owner != null and (v.button(c, "", "定位当前", "", false) or f.submitted or c.input.key == .enter)) {
            c.input.key = null;
            s.locating = true;
            c.changed = true;
        }
    }
};

fn clean(buffer: *ui.TextBuffer) []const u8 {
    return std.mem.trim(u8, buffer.text(), " \t\r\n");
}
fn validPath(path: []const u8) bool {
    return path.len != 0 and std.mem.findScalar(u8, path, 0) == null;
}
fn file(c: *C, label: []const u8, path: []const u8) void {
    const box = ui.div(c).column().wFull().gap(6).p(12).rounded(8).bg(v.elevated);
    v.text(c, label, 12, v.muted);
    paragraph(c, path, v.ink);
    box.end();
}
fn paragraph(c: *C, value: []const u8, color: ui.Color) void {
    ui.text(c, value, .{ .size = 13, .color = color, .wrap = true });
}
fn metric(c: *C, label: []const u8, n: usize, color: ui.Color) void {
    const box = ui.div(c).column().w(0).grow().gap(5).p(8).rounded(7).bg(v.elevated);
    v.text(c, label, 12, v.muted);
    v.mono(c, c.print("{d}", .{n}), 15, color);
    box.end();
}
fn caption(k: diff.Kind) []const u8 {
    return switch (k) {
        .added => "新增",
        .removed => "删除",
        .modified => "修改",
    };
}
fn category(k: diff.Category) []const u8 {
    return switch (k) {
        .version => "版本",
        .base => "基址",
        .image => "映像",
        .class => "类型",
        .field => "字段",
        .method => "方法",
    };
}
