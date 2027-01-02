const std = @import("std");
const ui = @import("nanoui").ui;
const kuna = @import("kuna.zig");
const project = @import("project.zig");
const graph = @import("graph.zig");
const notes = @import("notes.zig");
pub const Location = struct {
    address: u64,
    kind: kuna.Kind = .assembly,
    symbol: ?usize = null,
    focus: ?u64 = null,
    byte: ?u64 = null,
    data_only: bool = false,
};
pub const Dialog = enum { open, evidence, selection_explain, jump, help, save, export_output, rename, comment, discard, variable, retype, signature, find, types, signatures, tasks, recent, existing, relink, backup, listing_search, fields, groups, layouts, export_code, review, palette, recovery, paths, usages, compare, db_diff, theme, home, colors, rename_field, bookmarks, toolbar, frame, resume_session, byte_search, overview, function_filters, fonts, memory, il2cpp, il2cpp_diagnostics, il2cpp_diff, vtables, objc, arm_edit, pseudo_patch, patches, debugger, pane_links, mcp, source_diff, enum_display, structures, arguments, edit_history, bounds, define_data, make_function, make_code, undefine, offset_view, names, pointer_guess, remove_function, reanalyze, split_local, merge_local, local_label, union_choice, expr_cast, recover_proto, global_type, switches, abi_evidence, lifetime, data_flow, indirect, xref_graph, pcode };
pub const Workspace = struct {
    debugger: @import("debug_session.zig").Session = .{},
    mcp: @import("mcp.zig").Server = .{},
    chat: @import("chat.zig").State = .{},
    evidence: @import("ai_evidence.zig").State = .{},
    selection_explain: @import("selection_explain.zig").State = .{},
    engine: kuna.Engine,
    windows: ?*@import("windows.zig").Group = null,
    host: ?*@import("project_tabs.zig").Host = null,
    toolbar: @import("toolbar.zig").State = .{},
    frame: @import("frame.zig").State = .{},
    overview: @import("overview.zig").State = .{},
    memory: @import("memory_layout.zig").State = .{},
    il2cpp: @import("il2cpp_browser.zig").State = .{},
    il2cpp_reports: @import("il2cpp_reports.zig").State = .{},
    vtables: @import("vtables.zig").State = .{},
    type_picker: @import("type_picker.zig").State = .{},
    structures: @import("structures.zig").State = .{},
    names: @import("names.zig").State = .{},
    pointer_guess: @import("pointer_guess.zig").State = .{},
    union_choice: @import("union_choice.zig").State = .{},
    expr_cast: @import("expr_cast.zig").State = .{},
    recover_proto: @import("recover_proto.zig").State = .{},
    switches: @import("switches.zig").State = .{},
    abi_evidence: @import("abi_evidence.zig").State = .{},
    lifetime: @import("lifetime.zig").State = .{},
    data_flow: @import("data_flow.zig").State = .{},
    indirect: @import("indirect.zig").State = .{},
    pcode: @import("pcode.zig").State = .{},
    xref_graph: @import("xref_graph.zig").State = .{},
    arguments: @import("argument_types.zig").State = .{},
    linear: @import("linear.zig").State = .{},
    bounds: @import("bounds.zig").State = .{},
    data_defs: @import("data_defs.zig").State = .{},
    definitions: @import("definitions.zig").State = .{},
    offset_view: @import("offset_view.zig").State = .{},
    block_history: @import("block_history.zig").State = .{},
    objc: @import("objc.zig").State = .{},
    arm_edit: @import("arm_edit.zig").State = .{},
    bytes: @import("byte_search.zig").State = .{},
    hex_selection: @import("hex.zig").Selection = .{},
    listing: @import("listing_selection.zig").State = .{},
    criteria: @import("function_filters.zig").State = .{},
    function_search: @import("functions.zig").Search = .{},
    fonts: @import("code_fonts.zig").Settings = .{},
    rename_target: ?u64 = null,
    keys: @import("keymap.zig").Map = .{},
    inventory: ?*kuna.Snapshot = null,
    pages: project.Cache = .empty,
    database: ?*project.Job = null,
    database_path: ui.TextBuffer = .{},
    saved: bool = false,
    tasks: @import("task_center.zig").State = .{},
    diagram: graph.State = .{},
    map: @import("address_bar.zig").Map = .{},
    pending_target: ?@import("assembly.zig").Target = null,
    register_name: []const u8 = "",
    operand: ?@import("assembly.zig").Operand = null,
    calls: @import("calls.zig").State = .{},
    paths: @import("call_paths.zig").State = .{},
    usages: @import("usages.zig").State = .{},
    compare: @import("compare.zig").State = .{},
    source_diff: @import("source_diff.zig").State = .{},
    edits: @import("edit_history.zig").State = .{},
    db_diff: @import("db_diff.zig").State = .{},
    theme: @import("syntax_theme.zig").Settings = .{},
    output: @import("output.zig").Log = .{},
    explorer: @import("explorer.zig").State = .{},
    order: @import("functions.zig").Order = .{},
    menu: ?@import("context_menu.zig").Menu = null,
    find: @import("find.zig").State = .{},
    listing_search: @import("listing_search.zig").State = .{},
    fields: @import("fields.zig").State = .{},
    groups: @import("groups.zig").State = .{},
    layouts: @import("layouts.zig").State = .{},
    find_attempted: std.EnumSet(kuna.Kind) = .empty,
    types: @import("types.zig").Library = .{},
    panels: @import("panels.zig").Panels = .{},
    tabs: @import("tabs.zig").Tabs = .{},
    source: @import("pseudocode.zig").Selection = .{},
    book: notes.Book = .{},
    bookmarks: @import("bookmarks.zig").State = .{},
    prototype: @import("prototype.zig").State = .{},
    xrefs: @import("xref_dock.zig").State = .{},
    variables: @import("variables.zig").State = .{},
    multi: @import("multi_select.zig").State = .{},
    show_notes: bool = false,
    pending_open: ui.TextBuffer = .{},
    recent: @import("recent.zig").List = .{},
    recovery: @import("autosave.zig").State = .{},
    exporter: @import("export_source.zig").State = .{},
    review: @import("review.zig").State = .{},
    colors: @import("colors.zig").State = .{},
    command_cursor: usize = 0,
    offline: bool = false,
    recovered: bool = false,
    search: ui.TextBuffer = .{},
    results: std.ArrayList(usize) = .empty,
    string_cursor: usize = 0,
    reveal_string: bool = false,
    selected_address: u64 = 0,
    comment_target: ?@import("inline_notes.zig").Target = null,
    reveal_instruction: bool = false,
    loading: ?kuna.Kind = null,
    auto: @import("auto_analysis.zig").Queue = .{},
    current: Location = .{ .address = 0 },
    history: [128]Location = undefined,
    cursor: usize = 0,
    length: usize = 0,
    query: ui.TextBuffer = .{},
    input: ui.TextBuffer = .{},
    matches: std.ArrayList(usize) = .empty,
    highlight: usize = 0,
    reveal: bool = false,
    selected_line: usize = 0,
    dialog: ?Dialog = null,
    dialog_error: ?[]const u8 = null,
    error_message: ui.TextBuffer = .{},
    show_list: bool = false,
    startup_path: ?[]const u8 = null,
    pub fn init(gpa: std.mem.Allocator, io: std.Io) Workspace {
        return .{ .engine = .{ .gpa = gpa, .io = io } };
    }
    pub fn deinit(w: *Workspace) void {
        w.cancel();
        if (w.database) |job| {
            job.task.?.await(w.engine.io) catch {};
            job.destroy();
        }
        w.diagram.deinit();
        w.fonts.deinit();
        w.clearPages(.close);
        w.evidence.deinit(w.engine.gpa);
        w.selection_explain.deinit(w.engine.gpa);
        w.database_path.deinit();
        w.pending_open.deinit();
        w.recent.deinit(w.engine.gpa);
        w.recovery.deinit(w);
        w.keys.deinit(w.engine.gpa);
        w.search.deinit();
        w.results.deinit(w.engine.gpa);
        if (w.inventory) |s| s.destroy();
        w.input.deinit();
        w.query.deinit();
        w.error_message.deinit();
    }
    pub fn clearPages(w: *Workspace, reason: enum { close, replace }) void {
        if (reason == .close or w.inventory != null) inline for (.{ &w.il2cpp_reports, &w.il2cpp }) |state| state.deinit(w.engine.gpa);
        w.chat.deinit(w.engine.gpa);
        w.evidence.clear(w.engine.gpa);
        w.evidence.query.clear();
        w.evidence.loading = false;
        w.evidence.offline = false;
        w.selection_explain.close(w.engine.gpa);
        w.mcp.deinit(w.engine.gpa);
        w.edits.deinit();
        w.bytes.deinit(w.engine.gpa);
        w.rename_target = null;
        w.overview = .{};
        w.hex_selection = .{};
        w.matches.clearAndFree(w.engine.gpa);
        w.criteria.deinit();
        w.criteria = .{};
        w.map.deinit(w.engine.gpa);
        w.tabs.deinit(w.engine.gpa);
        w.register_name = "";
        w.operand = null;
        w.auto.deinit(w.engine.gpa);
        w.menu = null;
        inline for (.{ &w.function_search, &w.listing, &w.find, &w.listing_search, &w.fields, &w.groups, &w.layouts, &w.review, &w.colors, &w.exporter, &w.paths, &w.output, &w.usages, &w.compare, &w.db_diff, &w.bookmarks, &w.prototype, &w.xrefs, &w.variables, &w.multi, &w.frame, &w.memory, &w.vtables, &w.objc, &w.arm_edit, &w.debugger, &w.block_history, &w.type_picker, &w.source_diff, &w.explorer, &w.structures, &w.arguments, &w.linear, &w.bounds, &w.data_defs, &w.definitions, &w.offset_view, &w.names, &w.pointer_guess, &w.union_choice, &w.expr_cast, &w.recover_proto, &w.switches, &w.abi_evidence, &w.lifetime, &w.data_flow, &w.indirect, &w.xref_graph, &w.pcode }) |state| {
            state.deinit(w.engine.gpa);
            state.* = .{};
        }
        w.types.deinit(w.engine.gpa);
        w.order = .{};
        w.source = .{};
        w.calls.reset(w.engine.gpa);
        w.pages.clear(w.engine.gpa);
        w.book.deinit(w.engine.gpa);
        w.show_notes = false;
        w.results.clearRetainingCapacity();
        w.search.clear();
        w.string_cursor = 0;
        w.database_path.clear();
        w.tasks.reset();
        w.offline = false;
        w.recovered = false;
        w.saved = false;
    }
    pub fn page(w: *const Workspace) ?*kuna.Snapshot {
        return w.cached(w.current.kind);
    }
    pub fn cached(w: *const Workspace, kind: kuna.Kind) ?*kuna.Snapshot {
        if (kind == .references) if (@import("strings.zig").indexed(w, w.current.address, .foreground)) |p| return p;
        const raw = w.originalPage(kind) orelse return null;
        return @import("patch_view.zig").page(w, raw);
    }
    pub fn originalPage(w: *const Workspace, kind: kuna.Kind) ?*kuna.Snapshot {
        return w.pages.get(.{ .kind = kind, .address = if (kind.global()) 0 else w.current.address });
    }
    pub fn stringRefs(w: *Workspace) void {
        if (w.results.items.len > 0) w.openAt(w.page().?.strings[w.results.items[w.string_cursor]].address, .references);
    }
    pub fn functions(w: *const Workspace) []const kuna.Function {
        return if (w.inventory) |s| s.functions else &.{};
    }
    pub fn symbol(w: *const Workspace) ?kuna.Function {
        return w.functions()[w.current.symbol orelse return null];
    }
    pub fn busy(w: *const Workspace) bool {
        return w.loading != null and !w.auto.running;
    }
    pub fn global(w: *const Workspace) ?kuna.Item {
        return if (w.current.kind == .object and w.explorer.group == .globals) w.explorer.selected(w) else null;
    }
    pub fn canAnnotate(w: *const Workspace) bool {
        return w.database == null and !w.busy() and w.page() != null and switch (w.current.kind) {
            .assembly, .graph, .pseudocode => true,
            .object => w.global() != null,
            else => false,
        };
    }
    pub fn note(w: *const Workspace) notes.Note {
        if (w.global()) |g| {
            var n = w.book.at(g.address.?);
            n.data = true;
            n.owner = n.address;
            return n;
        }
        const address = if (w.current.kind == .pseudocode) w.current.address else w.selected_address;
        var n = w.book.at(address);
        if (n.alias.len == 0) n.owner = w.current.address;
        return n;
    }
    pub fn bookmark(w: *Workspace) void {
        if (!w.canAnnotate()) return;
        const n = w.note();
        @import("bookmarks.zig").set(w, n, if (n.marked) null else "");
    }
    pub fn seekNote(w: *Workspace, n: notes.Note) void {
        @import("inspector.zig").seek(w, n);
    }
    pub const openDialog = @import("dialogs.zig").open;
    pub const dismiss = @import("dialogs.zig").dismiss;
    pub fn cancel(w: *Workspace) void {
        w.menu = null;
        w.engine.cancel();
        w.auto.running = false;
        w.types.abort(w.engine.gpa);
        w.bounds.abort();
        w.loading = null;
    }
    pub fn recompile(w: *Workspace, edits: []const @import("source.zig").Edit) void {
        if (w.current.kind != .pseudocode or !w.canAnnotate()) return;
        var req = w.page().?.request;
        req.edits = edits;
        w.request(req);
    }
    fn request(w: *Workspace, req: kuna.Request) void {
        var resolved = req;
        if (resolved.slice == null) resolved.slice = if (w.inventory) |inv| inv.request.slice else @import("macho_slice.zig").native();
        if (resolved.kind == .references and resolved.address == w.xrefs.target) w.xrefs.stop();
        w.auto.running = false;
        w.error_message.clear();
        w.engine.start(@import("bounds.zig").constrained(w, resolved), w.types.declarations(w)) catch |err| {
            w.output.add(w, true, "无法开始分析 · {s}", .{@errorName(err)});
            w.loading = null;
            w.error_message.set(@errorName(err));
            return;
        };
        w.loading = resolved.kind;
    }
    pub fn open(w: *Workspace, path: []const u8) void {
        if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null) {
            w.error_message.set("文件路径无效。");
            return;
        }
        if (w.database != null) return;
        if (@import("recent.zig").hasDatabase(w, path)) {
            w.pending_open.set(path);
            return w.openDialog(.existing);
        }
        w.openSelected(path);
    }
    pub fn openSelected(w: *Workspace, path: []const u8) void {
        if (w.book.dirty) {
            if (path.ptr != w.pending_open.text().ptr) w.pending_open.set(path);
            w.openDialog(.discard);
            return;
        }
        w.openConfirmed(path);
    }
    pub fn openConfirmed(w: *Workspace, path: []const u8) void {
        if (project.isDatabase(path)) {
            if (@import("windows.zig").conflict(w, path)) return;
            w.cancel();
            w.error_message.clear();
            w.database = project.Job.start(w, path, .load) catch |err| {
                w.error_message.set(@errorName(err));
                return;
            };
            return;
        }
        w.tasks.index.start(path);
        w.request(.{ .kind = .functions, .path = path, .slice = @import("macho_slice.zig").native() });
        if (w.loading == null) w.tasks.index.fail(w.error_message.text());
    }

    pub fn save(w: *Workspace, path: []const u8) void {
        project.beginSave(w, path);
    }
    pub fn sync(w: *Workspace) void {
        defer w.auto.schedule(w);
        defer @import("patch_view.zig").schedule(w);
        project.sync(w);
        w.pages.notify(w);
        w.linear.sync(w);
        @import("export_source.zig").sync(w);
        w.output.exporter.sync(w);
        if (w.startup_path) |path| {
            w.startup_path = null;
            w.open(path);
        }
        const snap = w.engine.take() orelse return;
        if (snap.patch_origin != null) {
            w.loading = null;
            @import("patch_view.zig").accept(w, snap);
            return w.load();
        }
        if (snap.request.kind != .functions or snap.problem != null) w.output.record(w, snap);
        w.loading = null;
        if (snap.request.kind != .functions) w.offline = snap.offline;
        if (w.bounds.running) return w.bounds.accept(w, snap);
        if (w.types.batch != null) return w.types.accept(w, snap);
        const background = w.auto.running;
        w.auto.record(w, snap);
        if (background and snap.problem != null) return snap.destroy();
        if (snap.problem) |message| {
            w.error_message.set(message);
            const kind = snap.request.kind;
            if (kind == .functions) w.tasks.index.fail(message);
            snap.destroy();
            if (w.dialog == .find and w.find_attempted.contains(kind)) return w.load();
            if (kind != .functions) w.panels.failed.set(kind, true);
            if (kind == .strings and w.current.kind == .references) return w.load();
            if (kind != .functions and (w.cached(kind) == null or w.dialog == .find)) w.load();
            return;
        }
        if (snap.request.kind != .functions) {
            const entry = w.pages.getOrPut(w.engine.gpa, .{ .kind = snap.request.kind, .address = snap.request.address }) catch @panic("OOM");
            if (entry.found_existing) {
                w.find.pages = null;
                if (snap.request.kind == .object) {
                    w.map.deinit(w.engine.gpa);
                    w.memory.deinit(w.engine.gpa);
                    w.memory = .{};
                    w.vtables.reset();
                } else if (snap.request.kind == .calls) {
                    @import("calls.zig").State.invalidate(w);
                } else if (snap.request.kind == .pseudocode) {
                    const old = entry.value_ptr.*;
                    @import("edit_history.zig").source(w, old, snap);
                    snap.restored_edits = old.restored_edits;
                    w.source_diff.record(w.engine.gpa, snap.request.address, old.code, snap.code);
                    w.source = .{};
                    w.panels.last_code = null;
                    w.panels.code_line = null;
                    w.book.dirty = true;
                    w.recovery.changed();
                }
                entry.value_ptr.*.destroy();
            }
            entry.value_ptr.* = snap;
            if (snap.request.kind == .strings) {
                const cursor = w.string_cursor;
                @import("strings.zig").filter(w);
                w.string_cursor = @min(cursor, w.results.items.len -| 1);
            }
            if (snap.request.kind == .object) {
                @import("globals.zig").index(w, snap.object.?);
                w.book.objc = &snap.objc_labels;
                if (w.vtables.aliases.entries.count() != 0) w.vtables.aliases.index(w, snap);
                if (snap.objc_labels.count() != 0 or w.book.cpp != null) w.filter();
                w.explorer.filter(w);
            }
            if (snap.request.kind == .assembly) {
                w.linear.dirty = true;
                if (w.linear.tail == snap.request.address and snap.instructions.len != 0) w.selected_address = @import("linear.zig").last(w, snap);
                w.linear.tail = null;
                if (w.panels.byte) |byte| {
                    if (snap.instructionAt(byte)) |i| w.selected_address = snap.instructions[i].address;
                }
                w.reveal_instruction = true;
            }
            w.saved = false;
            if (w.auto.paused and w.auto.finished(w)) w.auto.paused = false;
            w.load();
            return;
        }
        // 索引成功后再替换原工作区。
        w.recovery.discard(w);
        w.diagram.reset();
        w.clearPages(.replace);
        if (w.inventory) |old| old.destroy();
        w.inventory = snap;
        w.pages.begin(w.engine.gpa, snap);
        w.output.record(w, snap);
        w.recent.remember(w, snap.request.path);
        w.panels.byte = null;
        w.cursor = 0;
        w.length = 0;
        w.query.clear();
        w.filter();
        w.auto = .init(w, false);
        w.selected_address = snap.functions[w.auto.entry].address;
        w.select(w.auto.entry);
    }
    pub fn filter(w: *Workspace) void {
        w.calls.invalidateFilter();
        @import("functions.zig").rebuild(w);
    }
    pub fn select(w: *Workspace, index: usize) void {
        const f = w.functions()[index];
        const kind: kuna.Kind = if (w.length == 0) .assembly else switch (w.current.kind) {
            .pseudocode, .graph, .hex, .calls => w.current.kind,
            else => .assembly,
        };
        w.navigate(.{ .address = f.address, .symbol = index, .kind = kind });
    }
    pub fn jump(w: *Workspace, target: []const u8) bool {
        const text = std.mem.trim(u8, target, " \t");
        if (text.len == 0) return false;
        for (w.functions(), 0..) |f, i| {
            if (std.mem.eql(u8, f.name, text) or std.mem.eql(u8, w.book.name(f), text)) {
                w.select(i);
                return true;
            }
        }
        if (w.book.managed.resolve(text)) |va| {
            w.openAt(va, .assembly);
            return true;
        }
        if (@import("local_label.zig").jump(w, text)) return true;
        if (@import("globals.zig").locate(w, null, text)) return true;
        const digits = if (std.ascii.startsWithIgnoreCase(text, "0x")) text[2..] else text;
        const address = std.fmt.parseInt(u64, digits, 16) catch return false;
        w.jumpAddress(address);
        return true;
    }
    pub fn jumpAddress(w: *Workspace, address: u64) void {
        w.openAt(address, if (w.current.kind == .hex) .hex else .assembly);
    }
    pub fn openCalls(w: *Workspace, address: u64) void {
        w.openAt(address, .calls);
    }
    pub fn openAt(w: *Workspace, address: u64, kind: kuna.Kind) void {
        if (kind == .references) return w.navigate(.{ .kind = kind, .address = address });
        if (kind == .hex and w.current.kind == .object) return w.navigate(.{ .kind = kind, .address = address, .data_only = true });
        var owner: ?usize = null;
        for (w.functions(), 0..) |f, i| {
            if (f.address == address) {
                w.navigate(.{ .address = address, .symbol = i, .kind = kind });
                return;
            }
            if (address > f.address and address - f.address < f.size and (owner == null or f.address > w.functions()[owner.?].address)) owner = i;
        }
        if (w.book.managed.name(address) != null) owner = null;
        if (owner) |i| {
            w.navigate(.{ .address = w.functions()[i].address, .symbol = i, .kind = kind, .focus = address, .byte = address });
        } else {
            if (kind == .assembly) if (w.definitions.at(address)) |row| return w.navigate(.{ .address = row.address, .focus = address, .byte = address });
            w.navigate(.{ .address = address, .kind = kind });
        }
    }
    pub fn followBranch(w: *Workspace, taken: bool) void {
        if (w.current.kind != .graph) return;
        const p = w.page() orelse return;
        for (p.blocks) |block| {
            for (block.instructions) |ins| {
                if (ins.address == w.selected_address) break;
            } else continue;
            for (block.successors) |edge| {
                const target = edge.target orelse continue;
                if (block.successors.len > 1 and !std.mem.eql(u8, edge.kind, if (taken) "branch" else "fallthrough")) continue;
                for (p.blocks) |dest| {
                    if (dest.start != target) continue;
                    var loc = w.current;
                    loc.focus = target;
                    loc.byte = null;
                    return w.navigate(loc);
                }
                return w.jumpAddress(target);
            }
            return;
        }
    }

    pub fn switchTo(w: *Workspace, kind: kuna.Kind) void {
        if (w.inventory == null) return;
        var loc = w.current;
        loc.kind = kind;
        if (kind != .hex) loc.data_only = false;
        loc.focus = w.selected_address;
        loc.byte = w.panels.byte;
        const cursor = @import("variables.zig").Cursor.capture(w);
        w.navigate(loc);
        if (cursor.token != null or cursor.ambiguous) cursor.restore(w);
    }

    pub fn navigate(w: *Workspace, loc: Location) void {
        if (w.length != 0) {
            w.history[w.cursor].focus = w.selected_address;
            w.history[w.cursor].byte = w.panels.byte;
        }
        if (w.length != 0 and w.current.address == loc.address and w.current.kind == loc.kind and w.current.symbol == loc.symbol and (loc.focus orelse loc.address) == w.selected_address and loc.byte == w.panels.byte) {
            if (loc.symbol) |idx| @import("functions.zig").reveal(w, idx);
            if (w.page() == null and !w.busy()) {
                w.panels.failed.set(loc.kind, false);
                w.load();
            }
            w.show_list = false;
            return;
        }
        // 新分支丢弃前进记录，历史最多保留 128 项。
        if (w.length != 0) w.cursor += 1;
        if (w.cursor == w.history.len) {
            std.mem.copyForwards(Location, w.history[0 .. w.cursor - 1], w.history[1..]);
            w.cursor -= 1;
        }
        w.history[w.cursor] = loc;
        w.length = w.cursor + 1;
        w.visit(loc);
    }

    pub fn travel(w: *Workspace, forward: bool) void {
        if (w.length != 0) {
            w.history[w.cursor].focus = w.selected_address;
            w.history[w.cursor].byte = w.panels.byte;
        }
        if (forward) {
            if (w.cursor + 1 >= w.length) return;
            w.cursor += 1;
        } else {
            if (w.cursor == 0) return;
            w.cursor -= 1;
        }
        w.visit(w.history[w.cursor]);
    }

    pub fn visit(w: *Workspace, loc: Location) void {
        // 已缓存的导航不打断后台任务。
        const indexing = w.loading == .strings and (loc.kind == .strings or (loc.kind == .references and @import("strings.zig").known(w, loc.address)));
        if (!w.auto.running and !indexing) w.cancel();
        w.error_message.clear();
        if (loc.address != w.current.address) w.diagram.reset();
        w.calls.picker = null;
        w.operand = null;
        w.rename_target = null;
        w.source = .{};
        w.hex_selection.clear();
        w.listing.clear();
        w.panels.visit(loc.kind);
        w.panels.byte = loc.byte;
        w.linear.tail = null;
        w.selected_address = loc.focus orelse loc.address;
        if (loc.byte) |byte| {
            if (w.pages.get(.{ .kind = .assembly, .address = loc.address })) |p| {
                if (p.instructionAt(byte)) |i| w.selected_address = p.instructions[i].address;
            }
        }
        w.reveal_instruction = true;
        w.current = loc;
        w.selected_line = 0;
        w.show_list = false;
        if (loc.symbol) |idx| @import("functions.zig").reveal(w, idx);
        w.load();
        @import("block_history.zig").observe(w);
    }
    pub fn load(w: *Workspace) void {
        const inv = w.inventory orelse return;
        if (w.busy() or w.database != null) return;
        const kind = w.panels.next(w) orelse @import("dialogs.zig").next(w) orelse return @import("patch_view.zig").schedule(w);
        if (w.auto.running and w.loading == kind and (kind.global() or inv.functions[w.auto.entry].address == w.current.address)) {
            // 前台接管后仍由缓存判定完成，取消时可重新调度。
            w.auto.running = false;
            return;
        }
        w.request(.{
            .path = inv.request.path,
            .address = if (kind.global()) 0 else w.current.address,
            .kind = kind,
            .stamp = inv.request.stamp,
            .size = @import("definitions.zig").span(w, kind),
        });
    }
};
