const std = @import("std");
const kuna = @import("kuna.zig");
const db = @import("database.zig");
const Allocator = std.mem.Allocator;
const Location = @import("workspace.zig").Location;
const notes = @import("notes.zig");
const panels = @import("panels.zig");
const queue = @import("chat_queue.zig");
const evidence = @import("ai_evidence.zig");

const page_cache = @import("page_cache.zig");
pub const Key = page_cache.Key;
pub const Cache = page_cache.Cache;

// 数据库通过重命名替换，比较实际父目录和文件名，兼容尚未创建的库。
pub fn sameTarget(io: std.Io, lhs: []const u8, rhs: []const u8) bool {
    if (lhs.len == 0 or rhs.len == 0) return false;
    if (std.mem.eql(u8, lhs, rhs)) return true;
    const os = @import("builtin").os.tag;
    const equal = if (os == .windows) std.os.windows.eqlIgnoreCaseWtf8 else std.ascii.eqlIgnoreCase;
    const a = std.fs.path.basename(lhs);
    const b = std.fs.path.basename(rhs);
    if (os == .windows or os == .macos) {
        // 已存在的别名也可能指向同一文件，例如 Windows 短文件名。
        if (!equal(a, b)) {
            const left = std.Io.Dir.cwd().statFile(io, lhs, .{}) catch return false;
            const right = std.Io.Dir.cwd().statFile(io, rhs, .{}) catch return false;
            return left.inode == right.inode and left.kind == right.kind and left.ctime.nanoseconds == right.ctime.nanoseconds;
        }
    } else if (!std.mem.eql(u8, a, b)) return false;
    const Dir = std.Io.Dir;
    var left: [Dir.max_path_bytes]u8 = undefined;
    var right: [Dir.max_path_bytes]u8 = undefined;
    const n = Dir.cwd().realPathFile(io, std.fs.path.dirname(lhs) orelse ".", &left) catch return false;
    const m = Dir.cwd().realPathFile(io, std.fs.path.dirname(rhs) orelse ".", &right) catch return false;
    if (os == .windows) return equal(left[0..n], right[0..m]);
    return std.mem.eql(u8, left[0..n], right[0..m]);
}

pub fn isBackup(path: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(path, ".kdb.bak");
}

pub fn isDatabase(path: []const u8) bool {
    return isBackup(path) or std.ascii.endsWithIgnoreCase(path, ".kdb");
}

pub fn existingBackup(w: *const @import("workspace.zig").Workspace, buf: *[std.Io.Dir.max_path_bytes]u8) ?[]const u8 {
    const current = w.database_path.text();
    if (current.len == 0) return null;
    const name = std.fmt.bufPrint(buf, "{s}.bak", .{current}) catch return null;
    const file = std.Io.Dir.cwd().statFile(w.engine.io, name, .{ .follow_symlinks = false }) catch return null;
    return if (file.kind == .file) name else null;
}

pub fn beginSave(w: *@import("workspace.zig").Workspace, path: []const u8) void {
    if (w.database != null or w.inventory == null) return;
    if (w.busy()) {
        w.error_message.set("请等待当前分析完成后再保存。");
        return;
    }
    if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null) {
        w.error_message.set("请输入有效的数据库路径。");
        return;
    }
    const name = if (std.ascii.endsWithIgnoreCase(path, ".kdb")) path else std.fmt.allocPrint(w.engine.gpa, "{s}.kdb", .{path}) catch @panic("OOM");
    defer if (name.len != path.len) w.engine.gpa.free(name);
    if (@import("windows.zig").conflict(w, name)) return;
    if (w.recovery.contains(w, name)) {
        w.error_message.set("请选择自动恢复目录以外的位置。");
        return;
    }
    if (w.dialog == .discard) {
        const pending = w.pending_open.text();
        const collision = if (isBackup(pending)) sameTarget(w.engine.io, name, pending[0 .. pending.len - 4]) else sameTarget(w.engine.io, name, pending) and !sameTarget(w.engine.io, name, w.database_path.text());
        if (collision) {
            w.dialog_error = "请另选保存位置，避免覆盖即将打开的库。";
            w.error_message.set("保存位置与即将打开的数据库相同，请更换保存位置。");
            return;
        }
    }
    w.error_message.clear();
    w.database = Job.start(w, name, .save) catch |err| {
        if (w.edits.agent.dirty) w.edits.agent.failed = true;
        w.error_message.set(if (err == error.InvalidSnapshot) "缓存页读取失败，未覆盖数据库。" else @errorName(err));
        return;
    };
}

pub const Session = struct {
    history: []const Location,
    cursor: usize,
    selected: u64,
    query: []const u8,
    search: []const u8,
    string_cursor: usize = 0,
    explorer: @import("explorer.zig").Saved = .{},
    order: @import("functions.zig").Order = .{},
    criteria: @import("function_filters.zig").Saved = .{},
    declarations: []const u8 = "",
    annotations: []const notes.Note = &.{},
    layout: ?panels.Saved = null,
    layouts: @import("layouts.zig").Saved = .{},
    pinned_reference: ?u64 = null,
    groups: @import("groups.zig").Saved = .{},
    review: @import("review.zig").Saved = .{},
    colors: @import("colors.zig").Saved = .{},
    literals: @import("literal_format.zig").Saved = .{},
    class_aliases: []const @import("class_aliases.zig").Entry = &.{},
    tabs: ?@import("tabs.zig").Saved = null,
    output_query: []const u8 = "",
    output_errors_only: bool = false,
    output_follow_latest: bool = true,
    output_rows: []const @import("output.zig").SavedRow = &.{},
    frame_query: []const u8 = "",
    cache_mib: u16 = page_cache.default_mib,
    continuous: bool = false,
    data_lines: bool = true,
    data_defs: []const @import("data_defs.zig").Saved = &.{},
    code_defs: []const @import("definitions.zig").Code = &.{},
    offsets: []const @import("offset_view.zig").Saved = &.{},
    union_choices: @import("union_choice.zig").Saved = .{},
    expr_casts: @import("expr_cast.zig").Saved = .{},
    global_types: []const @import("source.zig").Global = &.{},
    patches: []const @import("arm_patch.zig").Entry = &.{},
    stamp: kuna.Stamp,
    digest: ?kuna.Digest = null,
    analysis_queue: queue.SavedQueue = .{},
    ai_evidence: evidence.Saved = .{},
    debug_watches: []const []const u8 = &.{},
};

pub const Result = struct {
    inventory: ?*kuna.Snapshot = null,
    cache: Cache = .empty,
    book: notes.Book = .{},
    edits: @import("edit_history.zig").State = .{},
    layout: panels.Panels = .{},
    layouts: @import("layouts.zig").State = .{},
    groups: @import("groups.zig").State = .{},
    review: @import("review.zig").State = .{},
    colors: @import("colors.zig").State = .{},
    literals: @import("literal_format.zig").State = .{},
    data_defs: @import("data_defs.zig").State = .{},
    definitions: @import("definitions.zig").State = .{},
    offset_view: @import("offset_view.zig").State = .{},
    union_choice: @import("union_choice.zig").State = .{},
    expr_cast: @import("expr_cast.zig").State = .{},
    class_aliases: @import("class_aliases.zig").State = .{},
    patches: @import("arm_changes.zig").Store = .{},
    session: Session = undefined,

    fn deinit(r: *Result, gpa: Allocator) void {
        if (r.inventory) |inv| inv.destroy();
        r.cache.clear(gpa);
        r.book.deinit(gpa);
        r.edits.deinit();
        r.groups.deinit(gpa);
        r.review.deinit(gpa);
        r.colors.deinit(gpa);
        r.literals.deinit(gpa);
        r.data_defs.deinit(gpa);
        r.definitions.deinit(gpa);
        r.offset_view.deinit(gpa);
        r.union_choice.deinit(gpa);
        r.expr_cast.deinit(gpa);
        r.class_aliases.deinit(gpa);
        r.patches.deinit(gpa);
        r.layouts.deinit(gpa);
    }
};

const Write = struct {
    managed: []const @import("il2cpp_symbols.zig").Image,
    inventory: *const kuna.Snapshot,
    cache: page_cache.Write,
    session: Session,
    edits: ?[]const u8,
};

// 保存只借用不可变快照，读库成功后才交给界面。
pub const Job = struct {
    arena: std.heap.ArenaAllocator,
    path: []const u8,
    write: ?Write = null,
    result: Result = .{},
    io: std.Io,
    mode: enum { load, save, relink, autosave },
    draft: ?@import("autosave.zig").Draft = null,
    expected: ?kuna.Digest = null,
    stamp: ?kuna.Stamp = null,
    offline: bool = false,
    task: ?std.Io.Future(anyerror!void) = null,
    done: std.atomic.Value(bool) = .init(false),
    progress: db.Progress = .{},
    resolved: ?[]const u8 = null,
    revision: ?*db.Revision = null,
    publication: @import("db_delta.zig").Publication = .{},

    pub fn start(w: anytype, path: []const u8, mode: @FieldType(Job, "mode")) !*Job {
        return startChecked(w, path, mode, null);
    }

    pub fn startChecked(w: anytype, path: []const u8, mode: @FieldType(Job, "mode"), revision: ?*db.Revision) !*Job {
        const gpa = w.engine.gpa;
        const job = try gpa.create(Job);
        job.* = .{ .arena = .init(gpa), .path = path, .io = w.engine.io, .mode = mode, .revision = revision };
        errdefer job.destroy();
        const a = job.arena.allocator();
        job.path = try a.dupe(u8, path);
        if (mode == .relink) {
            const inv = w.inventory orelse return error.NoWorkspace;
            job.expected = inv.digest orelse return error.NoFingerprint;
            job.stamp = inv.request.stamp;
        }
        if (mode == .load and w.recovery.contains(w, path)) job.draft = try @import("autosave.zig").Draft.acquire(w, path);
        if (mode == .save or mode == .autosave) {
            const inv = w.inventory orelse return error.NoWorkspace;
            if (mode == .save and sameTarget(w.engine.io, path, w.database_path.text())) {
                if (w.pages.store) |store| if (store.source) |source| {
                    job.publication.base = source.revision;
                };
            }
            job.write = .{
                .managed = w.book.managed.images,
                .inventory = inv,
                .cache = try w.pages.capture(a),
                .edits = try w.edits.encode(a),
                .session = .{
                    .history = try a.dupe(Location, w.history[0..w.length]),
                    .cursor = w.cursor,
                    .selected = w.selected_address,
                    .query = try a.dupe(u8, w.query.text()),
                    .search = try a.dupe(u8, w.search.text()),
                    .string_cursor = w.string_cursor,
                    .explorer = try w.explorer.save(a),
                    .order = w.order,
                    .criteria = try w.criteria.active.save(a),
                    .declarations = try a.dupe(u8, w.types.text),
                    .annotations = try w.book.snapshot(a),
                    .layout = try w.panels.save(a),
                    .layouts = try w.layouts.save(a, w.show_notes),
                    .pinned_reference = w.xrefs.pinned,
                    .groups = try w.groups.save(a),
                    .review = try w.review.save(a),
                    .colors = try w.colors.save(a),
                    .literals = try w.listing.literals.save(a),
                    .class_aliases = try w.vtables.aliases.save(a),
                    .tabs = try w.tabs.save(a, w),
                    .output_query = try a.dupe(u8, w.output.query.text()),
                    .output_errors_only = w.output.errors_only,
                    .output_follow_latest = w.output.follow_latest,
                    .output_rows = try w.output.snapshot(a),
                    .frame_query = try a.dupe(u8, w.frame.query.text()),
                    .cache_mib = w.pages.budget_mib,
                    .continuous = w.linear.enabled,
                    .data_lines = w.listing.data_lines,
                    .data_defs = try w.data_defs.snapshot(a),
                    .code_defs = try a.dupe(@import("definitions.zig").Code, w.definitions.rows.items),
                    .offsets = try w.offset_view.snapshot(a),
                    .union_choices = try w.union_choice.save(a),
                    .expr_casts = try w.expr_cast.save(a),
                    .global_types = try @import("global_types.zig").copy(a, w.types.globals),
                    .patches = try w.arm_edit.patches.snapshot(a),
                    .analysis_queue = try w.chat.queue.snapshot(a),
                    .ai_evidence = try w.evidence.snapshot(a),
                    .debug_watches = try w.debugger.watches.snapshot(a),
                    .stamp = inv.request.stamp.?,
                    .digest = inv.digest,
                },
            };
        }
        job.task = try w.engine.io.concurrent(run, .{job});
        return job;
    }

    pub fn destroy(job: *Job) void {
        const gpa = job.arena.child_allocator;
        if (job.draft) |draft| draft.release(job.io, gpa, false) catch unreachable;
        if (job.publication.next) |src| src.close();
        job.result.deinit(gpa);
        job.arena.deinit();
        gpa.destroy(job);
    }

    fn entry(a: Allocator, snap: *const kuna.Snapshot) !db.Entry {
        return .{ .kind = @tagName(snap.request.kind), .address = snap.request.address, .payload = try snap.encode(a) };
    }

    fn run(job: *Job) anyerror!void {
        defer job.done.store(true, .release);
        const a = job.arena.allocator();
        if (job.mode == .relink) {
            const path = try std.Io.Dir.cwd().realPathFileAlloc(job.io, job.path, a);
            job.resolved = path;
            const stamp = try kuna.Stamp.read(job.io, path);
            if (stamp.size != job.stamp.?.size) return error.WrongBinary;
            try job.progress.check();
            const digest = try kuna.fingerprint(job.io, path, stamp);
            if (!std.mem.eql(u8, &digest, &job.expected.?)) return error.WrongBinary;
            job.stamp = stamp;
            return job.progress.commit();
        }
        if (job.write) |data| {
            const count = data.cache.pages.len + 1;
            const entries = try a.alloc(db.Entry, count + @intFromBool(data.edits != null) + @intFromBool(data.managed.len != 0));
            job.progress.total.store(entries.len, .release);
            if (data.cache.functions) |ref| {
                entries[0] = .{ .kind = "functions", .address = 0, .ref = ref };
            } else {
                entries[0] = try entry(a, data.inventory);
                job.progress.completed.store(1, .release);
            }
            for (data.cache.pages, entries[1..count]) |page, *e| {
                try job.progress.check();
                switch (page) {
                    .disk => |raw| e.* = raw,
                    .loaded => |snap| {
                        e.* = try entry(a, snap);
                        _ = job.progress.completed.fetchAdd(1, .release);
                    },
                }
            }
            if (data.edits) |bytes| {
                entries[count] = .{ .kind = "edit_history", .address = 0, .payload = bytes };
                _ = job.progress.completed.fetchAdd(1, .release);
            }
            if (data.managed.len != 0) {
                const symbols = &entries[entries.len - 1];
                symbols.* = .{ .kind = "il2cpp_symbols", .address = 0, .ref = data.cache.symbols };
                if (symbols.ref == null) {
                    symbols.payload = try std.json.Stringify.valueAlloc(a, data.managed, .{});
                    _ = job.progress.completed.fetchAdd(1, .release);
                }
            }
            return db.saveChecked(a, job.path, .{
                .path = data.inventory.request.path,
                .session = try std.json.Stringify.valueAlloc(a, data.session, .{}),
                .entries = entries,
                .source = data.cache.source,
                .scratch = data.cache.scratch,
                .publication = if (job.mode == .save) &job.publication else null,
            }, job.revision, &job.progress);
        }
        try job.readDatabase(true);
        try job.progress.commit();
    }

    // 对比时只读库内容，不访问其中记录的原文件路径。
    pub fn readDatabase(job: *Job, check_source: bool) !void {
        const a = job.arena.allocator();
        const data = try db.directory(a, job.path, &job.progress);
        defer if (job.result.cache.store == null) data.source.?.close();
        const gpa = job.arena.child_allocator;
        // 跨系统打开的库可离线查看，不能把异平台路径当成本机路径读取。
        const win_path = switch (std.fs.path.getWin32PathType(u8, data.path)) {
            .drive_absolute, .unc_absolute, .local_device => true,
            else => false,
        };
        const posix_path = std.fs.path.isAbsolutePosix(data.path);
        if ((!posix_path and !win_path) or std.mem.findScalar(u8, data.path, 0) != null) return error.InvalidDatabase;
        const session = try std.json.parseFromSliceLeaky(Session, a, data.session, .{});
        try session.criteria.validate();
        _ = try @import("source.zig").declarations(a, session.declarations);
        if (session.history.len > 128 or session.cursor >= session.history.len or session.output_query.len > 4096 or session.frame_query.len > 4096 or session.output_rows.len > 256) return error.InvalidDatabase;
        try session.analysis_queue.validate();
        try @import("debug_workflow.zig").validate(session.debug_watches);
        if (session.ai_evidence.records.len > @import("ai_evidence.zig").max_records or session.ai_evidence.query.len > 4096) return error.InvalidDatabase;
        for (session.ai_evidence.records) |record| {
            if (record.title.len > 4096 or record.detail.len > 16 * 1024) return error.InvalidDatabase;
        }
        for (session.output_rows) |row| {
            if (row.text.len > 16 * 1024 or row.number == 0) return error.InvalidDatabase;
            if (row.target) |target| if (target.kind.global()) return error.InvalidDatabase;
        }
        const r = &job.result;
        r.session = session;
        if (std.mem.findScalar(u16, &page_cache.budgets, session.cache_mib) == null) return error.InvalidDatabase;
        r.cache.budget_mib = session.cache_mib;
        try page_cache.restore(job, data, check_source);
        const inv = r.inventory.?;
        inv.digest = session.digest;
        if (check_source) {
            const native = if (@import("builtin").os.tag == .windows) win_path else posix_path;
            const current = if (native) kuna.Stamp.read(job.io, data.path) catch null else null;
            job.offline = current == null or !std.meta.eql(current.?, session.stamp);
        }
        for (session.history) |loc| {
            if (loc.kind == .functions) return error.InvalidDatabase;
            if (loc.symbol) |idx| {
                if (idx >= inv.functions.len or inv.functions[idx].address != loc.address) return error.InvalidDatabase;
            }
        }
        if (session.tabs) |tabs| try tabs.validate(inv.functions);
        try r.book.restore(gpa, session.annotations);
        if (session.patches.len != 0 and session.digest == null) return error.InvalidDatabase;
        try r.patches.restore(gpa, session.patches, session.stamp.size);
        if (session.layout) |layout| r.layout = try layout.restore();
        try r.groups.restore(gpa, session.groups, inv.functions.len);
        try r.review.restore(gpa, session.review, inv.functions.len);
        try r.colors.restore(gpa, session.colors, inv.functions.len);
        try r.literals.restore(gpa, session.literals);
        try r.data_defs.restore(gpa, session.data_defs, &r.cache);
        try r.definitions.restore(gpa, session.code_defs, r);
        try r.offset_view.restore(gpa, session.offsets);
        try r.union_choice.restore(gpa, session.union_choices);
        try r.expr_cast.restore(gpa, session.expr_casts);
        try @import("global_types.zig").validate(session.global_types);
        try r.class_aliases.restore(gpa, session.class_aliases);
        try r.layouts.restore(gpa, session.layouts);
    }
};

pub fn sync(w: *@import("workspace.zig").Workspace) void {
    const job = w.database orelse return;
    if (!job.done.load(.acquire)) return;
    defer job.destroy();
    w.database = null;
    if (w.dialog == .tasks and (w.tasks.origin == .discard or w.tasks.origin == .relink)) w.tasks.restore(w);
    job.task.?.await(w.engine.io) catch |err| {
        w.tasks.database.record(job, err);
        w.output.add(w, true, "{s} · {s} · {s}", .{ switch (job.mode) {
            .autosave => "自动保存",
            .save => "保存数据库",
            .load => "打开数据库",
            .relink => "关联文件",
        }, std.fs.path.basename(job.path), @errorName(err) });
        if (job.mode == .autosave) return w.recovery.failed(err);
        if (job.mode == .relink) {
            w.dialog_error = switch (err) {
                error.WrongBinary => "文件内容不匹配，原关联已保留。",
                error.SourceChanged => "校验期间文件发生变化，请重试。",
                else => "无法读取该文件，请检查路径和权限。",
            };
            return;
        }
        w.error_message.set(if (err == error.Cancelled) "已取消数据库操作 · " else if (job.write != null) switch (err) {
            error.InvalidDatabase, error.UnsupportedDatabaseVersion => "无法保存数据库，目标不是兼容的 Kunaui 数据库，请另存为其他文件 · ",
            error.DatabaseBusy, error.DatabaseChanged => "无法保存数据库，目标正在使用或已变更，请检查后重试 · ",
            else => "无法保存数据库 · ",
        } else if (isBackup(job.path)) "无法打开数据库备份 · " else "无法打开数据库 · ");
        _ = w.error_message.insert(w.error_message.text().len, @errorName(err));
        if (job.mode == .save and w.edits.agent.dirty) w.edits.agent.failed = true;
        w.arm_edit.patches.failed(w);
        if (w.dialog == .discard) w.dialog_error = "写入失败，请更换保存位置后重试。";
        return;
    };
    defer w.tasks.database.record(job, null);
    if (job.mode == .autosave) {
        w.output.add(w, false, "已写入恢复草稿", .{});
        return w.recovery.completed();
    }
    if (job.mode == .relink) {
        const inv = w.inventory.?;
        const path = inv.arena.allocator().dupe(u8, job.resolved.?) catch @panic("OOM");
        inv.request.path = path;
        inv.request.stamp = job.stamp;
        w.pages.relink(inv.request);
        w.offline = false;
        w.xrefs.stop();
        w.xrefs.failed.clear();
        w.output.add(w, false, "已关联文件 · {s}", .{path});
        w.dialog = null;
        w.error_message.clear();
        w.saved = false;
        w.book.dirty = true;
        w.recovery.changed();
        w.panels.failed = .initFill(false);
        w.auto.deinit(w.engine.gpa);
        w.auto = .init(w, false);
        w.load();
        return;
    }
    w.recovery.discard(w);
    if (job.draft == null) w.recent.remember(w, job.path);
    if (job.write != null) {
        w.pages.published(w.engine.gpa, w.inventory.?, &job.publication);
        w.database_path.set(job.path);
        if (job.publication.base != null) {
            w.output.add(w, false, "增量保存 · 复用 {d} 条 · {s}", .{ job.publication.reused, job.path });
        } else w.output.add(w, false, "保存数据库 · {s}", .{job.path});
        w.recovered = false;
        w.saved = job.write.?.cache.pages.len == w.pages.count();
        w.book.dirty = false;
        w.edits.agent.dirty = false;
        w.edits.agent.failed = false;
        w.arm_edit.patches.committed(w, job.write.?.session.patches);
        if (w.dialog == .discard) {
            w.dialog = null;
            w.openConfirmed(w.pending_open.text());
        }
        return;
    }
    const r = &job.result;
    const session = r.session;
    w.cancel();
    w.diagram.reset();
    w.clearPages(.replace);
    w.chat.queue.restore(w.engine.gpa, &session.analysis_queue) catch @panic("OOM");
    w.evidence.restore(w.engine.gpa, session.ai_evidence) catch @panic("OOM");
    w.debugger.watches.restore(session.debug_watches) catch unreachable;
    if (w.inventory) |old| old.destroy();
    w.inventory = r.inventory;
    w.offline = job.offline;
    w.output.restore(w.engine.gpa, session.output_rows) catch @panic("OOM");
    w.output.add(w, false, "打开数据库 · {s} · {d} 个缓存视图{s}", .{ std.fs.path.basename(job.path), r.cache.count(), if (job.offline) "（离线）" else "" });
    w.pages = r.cache;
    w.book = r.book;
    w.edits = r.edits;
    r.edits = .{};
    w.vtables.aliases = r.class_aliases;
    r.class_aliases = .{};
    if (w.cached(.object)) |p| {
        w.book.objc = &p.objc_labels;
        if (w.vtables.aliases.entries.count() != 0) w.vtables.aliases.index(w, p);
    }
    const wide = w.panels.wide;
    w.panels = r.layout;
    w.layouts = r.layouts;
    w.output.query.set(session.output_query);
    w.output.errors_only = session.output_errors_only;
    w.output.follow_latest = session.output_follow_latest;
    w.output.selected = null;
    w.frame.query.set(session.frame_query);
    w.frame.page = null;
    w.output.reveal = true;
    w.xrefs.pinned = session.pinned_reference;
    w.show_notes = session.layouts.notes;
    w.groups = r.groups;
    w.review = r.review;
    w.colors = r.colors;
    w.listing.literals = r.literals;
    w.linear.enabled = session.continuous;
    w.listing.data_lines = session.data_lines;
    w.data_defs = r.data_defs;
    r.data_defs = .{};
    w.definitions = r.definitions;
    r.definitions = .{};
    w.offset_view = r.offset_view;
    r.offset_view = .{};
    w.union_choice = r.union_choice;
    r.union_choice = .{};
    w.expr_cast = r.expr_cast;
    r.expr_cast = .{};
    for (w.functions()) |f| if (f.manual or f.original_size != null) {
        w.bounds.modified = true;
        break;
    };
    r.literals = .{};
    w.arm_edit.patches = r.patches;
    r.patches = .{};
    r.colors = .{};
    r.review = .{};
    r.layouts = .{};
    r.groups = .{};
    w.panels.wide = wide;
    r.book = .{};
    r.inventory = null;
    r.cache = .empty;
    w.recovered = isBackup(job.path) or job.draft != null;
    if (job.draft) |draft| {
        w.recovery.current = draft;
        job.draft = null;
        w.recovery.completed();
        w.recovery.scan(w);
    }
    if (w.recovered) w.book.dirty = true else w.database_path.set(job.path);
    if (w.recovered and w.edits.agent.len != 0) w.edits.agent.dirty = true;
    w.saved = !w.recovered;
    if (session.tabs) |tabs| w.tabs.restore(w, tabs);
    w.auto = .init(w, true);
    w.length = session.history.len;
    @memcpy(w.history[0..w.length], session.history);
    w.cursor = session.cursor;
    w.current = w.history[w.cursor];
    w.selected_address = session.selected;
    w.types.text = w.engine.gpa.dupe(u8, session.declarations) catch @panic("OOM");
    w.types.globals = @import("global_types.zig").copy(w.engine.gpa, session.global_types) catch @panic("OOM");
    w.listing.enums.refresh(w);
    w.order = session.order;
    w.criteria.restore(session.criteria);
    w.query.set(session.query);
    w.filter();
    if (w.current.symbol) |idx| w.highlight = std.mem.findScalar(usize, w.matches.items, idx) orelse 0;
    w.search.set(session.search);
    @import("strings.zig").filter(w);
    w.string_cursor = @min(session.string_cursor, w.results.items.len -| 1);
    w.explorer.restore(w, session.explorer);
    w.show_list = false;
    w.selected_line = 0;
    w.reveal_instruction = true;
    w.load();
}
