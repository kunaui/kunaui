const workspace = @import("workspace.zig");

pub fn canPropagate(w: *workspace.Workspace) bool {
    return w.inventory != null and !w.busy() and w.database == null and !w.current.data_only and !w.current.kind.global() and w.cached(.pseudocode) != null;
}

pub fn dismiss(w: *workspace.Workspace, c: *@import("nanoui").ui.Context) void {
    if (w.dialog == .tasks) {
        w.tasks.restore(w);
        c.focusId(0);
        c.changed = true;
        return;
    }
    if (w.dialog == .compare) {
        w.compare.deinit(w.engine.gpa);
        w.compare = .{};
    }
    if (w.dialog == .selection_explain) w.selection_explain.close(w.engine.gpa);
    if (w.dialog == .xref_graph) w.xref_graph.close();
    if (w.dialog == .db_diff) w.db_diff.close();
    if (w.dialog == .byte_search) w.bytes.cancel();
    if (w.dialog == .il2cpp) {
        if (w.il2cpp.job) |job| job.cancel();
        if (w.loading == .object and w.find_attempted.contains(.object)) w.cancel();
    }
    if (w.dialog == .il2cpp_diagnostics or w.dialog == .il2cpp_diff) {
        const back = w.il2cpp_reports.from_browser;
        w.il2cpp_reports.deinit(w.engine.gpa);
        w.dialog = if (back) .il2cpp else null;
        c.focusId(0);
        c.changed = true;
        return;
    }
    if (w.dialog == .pseudo_patch) w.arm_edit.expression.cancel();
    if (w.dialog == .arm_edit or w.dialog == .patches) w.arm_edit.cancel();
    w.rename_target = null;
    if (w.dialog == .export_output) w.output.exporter.close(w.engine.gpa);
    if (w.bounds.running or (w.types.batch != null and w.dialog != .mcp) or ((w.dialog == .find or w.dialog == .paths or w.dialog == .switches or w.dialog == .abi_evidence or w.dialog == .lifetime or w.dialog == .pcode or w.dialog == .indirect or w.dialog == .memory or w.dialog == .structures or w.dialog == .names or w.dialog == .pointer_guess or w.dialog == .offset_view or w.dialog == .make_function or w.dialog == .make_code or w.dialog == .define_data or w.dialog == .vtables or w.dialog == .objc) and w.loading != null and w.find_attempted.contains(w.loading.?))) w.cancel();
    if (w.dialog == .help) w.keys.cancelRecording();
    w.dialog = null;
    c.focusId(0);
    c.changed = true;
}

pub fn open(w: *workspace.Workspace, dialog: workspace.Dialog) void {
    if (w.types.batch != null and w.mcp.editing() and dialog != .mcp) return;
    if (dialog == .tasks) return w.tasks.open(w);
    if ((dialog == .rename or dialog == .comment) and !w.canAnnotate()) return;
    if (dialog == .rename and !@import("alias.zig").prepare(w)) return;
    if ((dialog == .il2cpp or dialog == .il2cpp_diagnostics or dialog == .il2cpp_diff) and w.inventory != null and (w.loading == .functions or w.database != null)) return;
    const from_browser = w.dialog == .il2cpp;
    if ((dialog == .il2cpp_diagnostics or dialog == .il2cpp_diff) and (w.il2cpp.metadata == null or (from_browser and w.il2cpp.exporting != null))) return;
    if (switch (dialog) {
        .names, .structures, .objc, .arm_edit, .patches, .vtables, .memory, .function_filters, .byte_search, .overview, .types, .rename_field, .bookmarks, .colors, .signatures, .find, .paths, .switches, .abi_evidence, .lifetime, .data_flow, .indirect, .xref_graph, .fields, .usages, .compare, .db_diff, .listing_search, .groups, .layouts, .export_code, .review => w.database != null or w.loading == .functions or w.inventory == null,
        else => false,
    }) return;
    if (dialog == .source_diff and (w.busy() or w.database != null or !w.source_diff.available(w.current.address))) return;
    if (dialog == .edit_history and (w.inventory == null or w.database != null or w.busy())) return;
    if (dialog == .arguments and !canPropagate(w)) return;
    if (dialog == .abi_evidence and !@import("abi_evidence.zig").available(w)) return;
    if (dialog == .indirect and !@import("indirect.zig").available(w)) return;
    if (dialog == .pcode and !@import("pcode.zig").available(w)) return;
    if (dialog == .xref_graph and @import("xref_graph.zig").selection(w) == null) return;
    if (dialog == .lifetime and !@import("lifetime.zig").available(w)) return;
    if (dialog == .data_flow and !@import("data_flow.zig").available(w)) return;
    if (dialog == .recover_proto and !@import("recover_proto.zig").available(w)) return;
    if (dialog == .global_type and (w.busy() or w.database != null or @import("globals.zig").selected(w) == null)) return;
    if (dialog == .local_label and @import("local_label.zig").target(w) == null) return;
    if ((dialog == .bounds or dialog == .reanalyze) and !@import("bounds.zig").available(w)) return;
    if (dialog == .remove_function and !@import("function_remove.zig").available(w)) return;
    if (dialog == .pointer_guess and !@import("pointer_guess.zig").available(w)) return;
    if ((dialog == .merge_local or dialog == .split_local) and !@import("local_edit.zig").available(w)) return;
    if (dialog == .define_data and !@import("data_defs.zig").canOpen(w)) return;
    if ((dialog == .make_code or dialog == .make_function) and !@import("definitions.zig").available(w)) return;
    if (dialog == .undefine and !@import("definitions.zig").canClear(w)) return;
    if (dialog == .offset_view and !@import("offset_view.zig").available(w)) return;
    if (dialog == .export_output and !w.output.canExport(w)) return;
    if ((dialog == .mcp or dialog == .pane_links) and (w.inventory == null or w.database != null or w.loading == .functions)) return;
    if (dialog == .selection_explain and @import("mcp_selection.zig").selectedPage(w) == null) return;
    if (dialog == .pseudo_patch and !@import("pseudo_patch.zig").available(w)) return;
    if (dialog == .arm_edit and !@import("arm_edit.zig").eligible(w)) return;
    if (dialog == .debugger and !@import("debug_ui.zig").available(w, .debugger)) return;
    if (dialog == .frame and (w.database != null or w.loading == .functions or !@import("variables.zig").eligible(w))) return;
    w.menu = null;
    w.dialog = dialog;
    w.dialog_error = null;
    w.input.clear();
    switch (dialog) {
        .objc, .arm_edit, .pseudo_patch, .patches, .vtables, .memory, .il2cpp, .il2cpp_diagnostics, .il2cpp_diff, .overview, .toolbar, .help, .discard, .recent, .resume_session, .existing, .recovery, .colors, .home, .evidence => {},
        .tasks => unreachable,
        .pane_links, .enum_display, .union_choice, .make_function, .make_code, .undefine => {},
        .names, .pointer_guess, .remove_function => {},
        .reanalyze => w.bounds.problem.clear(),
        .split_local, .merge_local => @import("local_edit.zig").open(w),
        .edit_history => w.edits.browser = .{ .redo = w.edits.past.len == 0 and w.edits.future.len > 0 },
        .source_diff => w.source_diff.open(w.current.address),
        .mcp => if (w.mcp.listener < 0) {
            w.mcp.allow_edits = false;
            w.mcp.allow_source = false;
            w.mcp.require_review = false;
            w.input.set("main");
            w.input.focus();
        },
        .theme => w.theme.preview = w.theme.active,
        .debugger => w.debugger.open(),
        .fonts => w.fonts.open(),
        .function_filters => @import("function_filters.zig").open(w),
        else => w.input.focus(),
    }
    switch (dialog) {
        .save, .discard => if (w.inventory != null) {
            var buf: [@import("std").Io.Dir.max_path_bytes]u8 = undefined;
            w.input.set(@import("recent.zig").suggest(w, &buf));
            w.input.want_selection = .{ 0, w.input.text().len };
        },
        .rename, .relink => {
            w.input.set(if (dialog == .relink) w.inventory.?.request.path else @import("alias.zig").name(w));
            w.input.want_selection = .{ 0, w.input.text().len };
        },
        .comment => {
            const notes = @import("inline_notes.zig");
            w.comment_target = notes.target(w);
            w.input.set(notes.current(w).comment);
        },
        .types => w.types.open(w),
        .retype => w.type_picker.open(w),
        .overview => @import("overview.zig").open(w),
        .byte_search => @import("byte_search.zig").open(w),
        .frame => @import("frame.zig").open(w),
        .arm_edit => @import("arm_edit.zig").open(w),
        .patches => @import("arm_edit.zig").openList(w),
        .toolbar => @import("toolbar.zig").open(w),
        .help => w.keys.custom_only = false,
        .rename_field => @import("rename_field.zig").open(w),
        .colors => w.colors.open(w, w.current.symbol),
        .home => @import("home.zig").open(w),
        .recent => w.recent.refresh(w.engine.io),
        .resume_session => @import("resume.zig").open(w),
        .signatures => @import("signatures.zig").open(w),
        .arguments => @import("argument_types.zig").open(w),
        .xref_graph => @import("xref_graph.zig").open(w),
        .data_flow => @import("data_flow.zig").open(w),
        .recover_proto => @import("recover_proto.zig").open(w),
        .global_type => @import("global_types.zig").open(w),
        .local_label => @import("local_label.zig").open(w),
        .bounds => @import("bounds.zig").open(w),
        .undefine => @import("definitions.zig").open(w),
        .listing_search => @import("listing_search.zig").open(w),
        .fields => @import("fields.zig").open(w),
        .usages => @import("usages.zig").open(w),
        .compare => @import("compare.zig").open(w),
        .db_diff => @import("db_diff.zig").open(w),
        .groups => w.groups.open(w.current.symbol),
        .bookmarks => @import("bookmarks.zig").open(w),
        .layouts => w.layouts.confirm = null,
        .export_code => @import("export_source.zig").open(w),
        .review => @import("review.zig").open(w),
        .palette => w.command_cursor = 0,
        .recovery => w.recovery.scan(w),
        .backup => {
            var buf: [@import("std").Io.Dir.max_path_bytes]u8 = undefined;
            if (@import("project.zig").existingBackup(w, &buf)) |name| {
                w.input.set(name);
                w.input.want_selection = .{ 0, name.len };
            }
        },
        .export_output => w.output.exporter.open(w),
        .selection_explain => {},
        .il2cpp => {
            w.il2cpp.open(w);
            w.find_attempted = .empty;
            w.load();
        },
        .il2cpp_diagnostics, .il2cpp_diff => {
            w.il2cpp_reports.open(w, from_browser);
            if (dialog == .il2cpp_diagnostics) w.load();
        },
        .pseudo_patch, .lifetime, .pcode, .indirect, .switches, .abi_evidence, .paths, .find, .memory, .vtables, .objc, .structures, .names, .pointer_guess, .offset_view, .make_function, .make_code, .define_data => {
            w.find_attempted = .empty;
            switch (dialog) {
                .memory => @import("memory_layout.zig").open(w),
                .names => @import("names.zig").open(w),
                .pointer_guess => @import("pointer_guess.zig").open(w),
                .structures => @import("structures.zig").open(w),
                .offset_view => @import("offset_view.zig").open(w),
                .make_function, .make_code => @import("definitions.zig").open(w),
                .define_data => @import("data_defs.zig").open(w),
                .vtables => @import("vtables.zig").open(w),
                .objc => @import("objc.zig").open(w),
                .paths => @import("call_paths.zig").open(w),
                .lifetime => @import("lifetime.zig").open(w),
                .indirect => @import("indirect.zig").open(w),
                .pseudo_patch => w.arm_edit.expression.open(w),
                .pcode => w.pcode.open(w),
                .switches => @import("switches.zig").open(w),
                .abi_evidence => @import("abi_evidence.zig").open(w),
                else => @import("find.zig").start(w),
            }
            w.load();
        },
        else => {},
    }
}

// 老库仅在打开对应浏览器时补建索引。
pub fn next(w: *workspace.Workspace) ?@import("kuna.zig").Kind {
    const mode = w.dialog orelse return null;
    const kinds: []const @import("kuna.zig").Kind = switch (mode) {
        .pseudo_patch => if (w.cached(.graph)) |g| blk: {
            for (g.blocks) |block| {
                if (block.start == w.current.address and block.instructions.len > 0 and block.instructions[0].address == block.start) break :blk &.{.object};
            }
            break :blk &.{ .object, .assembly };
        } else &.{ .object, .graph, .assembly },
        .lifetime, .pcode => &.{.graph},
        .indirect => &.{ .object, .assembly },
        .paths, .switches => &.{.calls},
        .abi_evidence => &.{ .object, .assembly, .pseudocode },
        .find => &.{ .object, .strings },
        .names, .objc, .memory, .il2cpp, .il2cpp_diagnostics, .vtables, .structures, .offset_view, .make_function, .make_code => &.{.object},
        .pointer_guess => if (w.offset_view.entries.items.len != 0) &.{ .object, .assembly } else &.{.object},
        .define_data => &.{.hex},
        else => return null,
    };
    if (w.offline and mode != .paths) return null;
    for (kinds) |kind| {
        if (w.find_attempted.contains(kind)) continue;
        if (w.cached(kind)) |p| {
            if ((mode == .switches and p.switches == null) or (mode == .pcode and !@import("pcode.zig").recorded(p))) {
                w.find_attempted.insert(kind);
                return kind;
            }
            if (kind != .object) continue;
            const obj = p.object.?;
            if (switch (mode) {
                .objc => obj.objc != null,
                .il2cpp, .il2cpp_diagnostics => obj.il2cpp != null and (obj.il2cpp.?.len == 0 or obj.il2cpp_revision >= 4 or w.offline),
                .vtables, .indirect => obj.vtables != null and obj.vtable_revision >= 2,
                .find => obj.vtables != null,
                else => true,
            }) continue;
        }
        w.find_attempted.insert(kind);
        return kind;
    }
    return null;
}
