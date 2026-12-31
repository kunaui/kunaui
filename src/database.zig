const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const windows = @import("builtin").os.tag == .windows;

const delta = @import("db_delta.zig");
pub const Ref = struct { row: i64, size: usize, temporary: bool = false };
pub const Entry = struct { kind: []const u8, address: u64, payload: []const u8 = &.{}, ref: ?Ref = null };
pub const Data = struct {
    path: []const u8,
    session: []const u8,
    entries: []const Entry,
    source: ?Source = null,
    scratch: ?Source = null,
    publication: ?*delta.Publication = null,
};

const application_id = 0x4b554e41; // KUNA
const version = 1;
const workspace_sql = "CREATE TABLE workspace(id INTEGER PRIMARY KEY CHECK(id=1), path TEXT NOT NULL, session BLOB NOT NULL) STRICT";
const entries_sql = "CREATE TABLE entries(kind TEXT NOT NULL, address INTEGER NOT NULL, payload BLOB NOT NULL, PRIMARY KEY(kind,address)) STRICT";
const mib = 1024 * 1024;
const max_file = 512 * mib;
const max_data = 256 * mib;
const max_payload = 128 * mib;
const max_entries = 65536;
const max_session = 4 * mib;
const max_path = 16384;
const max_kind = 128;

fn account(remaining: *usize, value: []const u8, limit: usize) !void {
    try accountSize(remaining, value.len, limit);
}

fn accountSize(remaining: *usize, size: usize, limit: usize) !void {
    if (size == 0) return error.InvalidDatabase;
    if (size > limit or size > remaining.*) return error.DatabaseTooLarge;
    remaining.* -= size;
}

fn validate(data: Data) !void {
    if (data.entries.len > max_entries) return error.DatabaseTooLarge;
    var remaining: usize = max_data;
    try account(&remaining, data.path, max_path);
    try account(&remaining, data.session, max_session);
    for (data.entries) |entry| {
        try account(&remaining, entry.kind, max_kind);
        if (entry.ref) |ref| {
            if ((if (ref.temporary) data.scratch else data.source) == null or entry.payload.len != 0) return error.InvalidDatabase;
            try accountSize(&remaining, ref.size, max_payload);
        } else try account(&remaining, entry.payload, max_payload);
    }
}

fn stat(io: Io, path: []const u8) !?Io.File.Stat {
    return Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

fn inspect(a: Allocator, io: Io, path: []const u8) !?Io.File.Stat {
    if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null) return error.InvalidDatabasePath;
    if (path.len > max_path) return error.InvalidDatabasePath;
    const info = try stat(io, path);
    if (info) |file| {
        if (file.kind != .file or file.size < 100) return error.InvalidDatabase;
        if (file.size > max_file) return error.DatabaseTooLarge;
    }
    // 只接受独立快照，避免忽略待恢复的事务。
    for ([_][]const u8{ "-journal", "-wal", "-shm" }) |suffix| {
        const name = try std.mem.concat(a, u8, &.{ path, suffix });
        defer a.free(name);
        if (try stat(io, name) != null) return error.DatabaseBusy;
    }
    return info;
}

// 跨请求保存前，核对打开时的文件版本。空版本只允许新建。
pub const Revision = struct {
    inode: ?Io.File.INode = null,
    changed: i128 = 0,

    fn of(info: ?Io.File.Stat) Revision {
        const file = info orelse return .{};
        return .{ .inode = file.inode, .changed = file.ctime.nanoseconds };
    }

    pub fn read(io: Io, path: []const u8) !Revision {
        return of(try stat(io, path));
    }
};

pub fn save(a: Allocator, path: []const u8, data: Data) !void {
    return saveChecked(a, path, data, null, null);
}

// 取消和发布只能有一方成功。
pub const Progress = struct {
    pub const Phase = enum(u8) { working, cancelled, committing };
    pub const Stage = enum(u8) { validating, staging, scanning, encoding, committing, reading };
    phase: std.atomic.Value(Phase) = .init(.working),
    stage: std.atomic.Value(Stage) = .init(.validating),
    total: std.atomic.Value(usize) = .init(0),
    completed: std.atomic.Value(usize) = .init(0),

    pub fn setStage(p: *Progress, stage: Stage) void {
        p.stage.store(stage, .release);
    }

    pub fn cancel(p: *Progress) bool {
        return p.phase.cmpxchgStrong(.working, .cancelled, .acq_rel, .acquire) == null;
    }
    pub fn check(p: *const Progress) !void {
        if (p.phase.load(.acquire) == .cancelled) return error.Cancelled;
    }
    pub fn commit(p: *Progress) !void {
        if (p.phase.cmpxchgStrong(.working, .committing, .acq_rel, .acquire) != null) return error.Cancelled;
    }
};

pub fn saveChecked(a: Allocator, path: []const u8, data: Data, revision: ?*Revision, progress: ?*Progress) !void {
    if (progress) |p| p.setStage(.validating);
    try validate(data);
    var threaded: Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    const before = try inspect(a, io, path);
    if (revision) |expected| {
        if (!std.meta.eql(expected.*, Revision.of(before))) return error.DatabaseChanged;
    }
    const base = if (data.publication) |publi| publi.base else null;
    if (base) |expected| {
        if (before == null or !std.meta.eql(expected, Revision.of(before))) return error.DatabaseChanged;
    }
    if (before != null) {
        const old = try openSnapshot(a, path);
        defer old.close();
        if (try old.scalar("SELECT id FROM workspace") != 1) return error.InvalidDatabase;
    }

    // 同目录写完再发布，失败时保留原文件。
    const cwd = Io.Dir.cwd();
    const parent = std.fs.path.dirname(path) orelse ".";
    var dir = try cwd.openDir(io, parent, .{ .iterate = true });
    defer dir.close(io);
    var nonce: u64 = undefined;
    io.random(std.mem.asBytes(&nonce));
    const name = ".kunaui-".* ++ std.fmt.hex(nonce);
    const prefix: []const u8 = if (windows or std.fs.path.isAbsolute(parent)) "" else ".";
    const temp = try std.fs.path.joinZ(a, &.{ prefix, parent, &name });
    defer a.free(temp);
    const file = try dir.createFile(io, &name, .{
        .exclusive = true,
        .permissions = if (windows) .default_file else .fromMode(0o600),
    });
    errdefer dir.deleteFile(io, &name) catch {};
    {
        defer file.close(io);
        if (progress) |p| {
            p.setStage(if (base != null) .staging else .encoding);
            try p.check();
        }
        if (base != null) try delta.stage(io, path, file, before.?.size, progress);
    }
    if (base != null) {
        const staged = try openSnapshot(a, temp);
        staged.close();
        if (!std.meta.eql(base.?, try Revision.read(io, path))) return error.DatabaseChanged;
    }
    if (data.publication) |out| {
        if (progress) |p| p.setStage(.encoding);
        out.entries = data.entries;
        out.refs = try a.alloc(Ref, data.entries.len);
    }
    try writeSnapshot(a, temp, data, progress);
    const published = (try stat(io, temp) orelse return error.DatabaseChanged).inode;
    const next = if (data.publication != null) try pinned(a, temp, progress) else null;
    errdefer if (next) |handle| handle.close();

    if (progress) |p| {
        p.setStage(.committing);
        try p.commit();
    }
    if (before) |original| {
        const now = try inspect(a, io, path) orelse return error.DatabaseChanged;
        if (original.inode != now.inode or original.ctime.nanoseconds != now.ctime.nanoseconds)
            return error.DatabaseChanged;
        try cwd.rename(temp, cwd, path, io);
    } else {
        try cwd.renamePreserve(temp, cwd, path, io);
    }
    // Windows 不支持对目录句柄执行 fsync。文件由 SQLite 的 FULL 事务刷盘。
    if (!windows and std.c.fsync(dir.handle) != 0) return error.DatabaseSyncFailed;
    if (revision != null or next != null) {
        const current = try Revision.read(io, path);
        if (current.inode != published) return error.DatabaseChanged;
        if (revision) |expected| expected.* = current;
        if (data.publication) |out| out.next = .{ .db = next.?, .revision = current };
    }
}

fn writeSnapshot(a: Allocator, path: [:0]const u8, data: Data, progress: ?*Progress) !void {
    const db = try Db.open(path, open_readwrite);
    defer db.close();
    try db.run("PRAGMA synchronous=FULL");
    try db.run("BEGIN IMMEDIATE");
    // 关闭连接时 SQLite 自动回滚未提交的事务。
    const incremental = data.publication != null and data.publication.?.base != null;
    if (incremental) {
        if (progress) |p| p.setStage(.scanning);
        try delta.prune(a, db, data.publication.?, progress);
    } else {
        if (progress) |p| p.setStage(.encoding);
        try db.run(std.fmt.comptimePrint("PRAGMA application_id={d}", .{application_id}));
        try db.run(std.fmt.comptimePrint("PRAGMA user_version={d}", .{version}));
        try db.run(workspace_sql);
        try db.run(entries_sql);
    }
    {
        const workspace = try db.prepare("INSERT OR REPLACE INTO workspace VALUES(1,?,?)");
        defer workspace.close();
        try workspace.text(1, data.path);
        try workspace.blob(2, data.session);
        try workspace.done();
    }
    const cursor = if (data.source) |src| try src.cursor() else null;
    defer if (cursor) |reader| reader.close();
    const scratch = if (data.scratch) |src| try src.cursor() else null;
    defer if (scratch) |reader| reader.close();
    const insert = try db.prepare("INSERT INTO entries VALUES(?,?,?)");
    defer insert.close();
    for (data.entries, 0..) |entry, i| {
        if (progress) |p| try p.check();
        const bytes = if (entry.ref) |ref| blk: {
            if (progress) |p| _ = p.completed.fetchAdd(1, .release);
            if (incremental and !ref.temporary) continue;
            break :blk try (if (ref.temporary) scratch.? else cursor.?).read(entry);
        } else entry.payload;
        const row = try insert.write(db, entry, bytes);
        if (data.publication) |out| out.refs[i] = row;
    }
    try db.run("COMMIT");
}

// 文件原子替换后，已打开的只读连接仍指向原快照。
pub const Source = struct {
    db: *Db,
    revision: Revision = .{},

    // 空路径创建 SQLite 私有临时文件，关闭连接时自动删除。
    pub fn temporary() !Source {
        const db = try Db.open("", open_readwrite | 0x04);
        errdefer db.close();
        try db.run("PRAGMA synchronous=OFF");
        try db.run("PRAGMA cache_size=-512");
        try db.run(entries_sql);
        return .{ .db = db };
    }

    pub fn spill(s: Source, entry: Entry) !Ref {
        if (entry.payload.len > max_payload) return error.DatabaseTooLarge;
        const stmt = try s.db.prepare("INSERT OR REPLACE INTO entries VALUES(?,?,?)");
        defer stmt.close();
        var ref = try stmt.write(s.db, entry, entry.payload);
        ref.temporary = true;
        return ref;
    }

    pub fn close(s: Source) void {
        s.db.close();
    }

    pub fn cursor(s: Source) !Cursor {
        return .{ .stmt = try s.db.prepare("SELECT kind,address,payload FROM entries WHERE rowid=?") };
    }
};

pub const Cursor = struct {
    stmt: *Statement,

    pub fn close(c: Cursor) void {
        c.stmt.close();
    }

    // 返回值有效期至下一次读取或关闭。
    pub fn read(c: Cursor, entry: Entry) ![]const u8 {
        const ref = entry.ref orelse return error.InvalidDatabase;
        const s = c.stmt;
        try check(sqlite3_reset(s));
        try check(sqlite3_bind_int64(s, 1, ref.row));
        if (!try s.next() or !std.mem.eql(u8, try s.bytes(0, sql_text), entry.kind) or
            @as(u64, @bitCast(try s.integer(1))) != entry.address) return error.DatabaseChanged;
        const bytes = try s.bytes(2, sql_blob);
        if (bytes.len != ref.size) return error.DatabaseChanged;
        return bytes;
    }
};

// Windows 文件句柄会阻止覆盖，使用 SQLite 自动清理的私有临时库。
fn detached(original: *Db, progress: ?*Progress) !*Db {
    const copy = try Db.open("", open_readwrite | 0x04);
    errdefer copy.close();
    const backup = sqlite3_backup_init(copy, "main", original, "main") orelse return error.DatabaseOpenFailed;
    {
        errdefer _ = sqlite3_backup_finish(backup);
        while (true) {
            if (progress) |p| try p.check();
            const rc = sqlite3_backup_step(backup, 256);
            if (rc == 101) break;
            try check(rc);
        }
    }
    try check(sqlite3_backup_finish(backup));
    try copy.run("PRAGMA query_only=ON");
    try copy.run("PRAGMA trusted_schema=OFF");
    return copy;
}

fn pinned(a: Allocator, path: []const u8, progress: ?*Progress) !*Db {
    const original = try openSnapshot(a, path);
    if (!windows) return original;
    defer original.close();
    return detached(original, progress);
}

pub fn directory(a: Allocator, path: []const u8, progress: ?*Progress) !Data {
    if (progress) |p| p.setStage(.reading);
    var threaded: Io.Threaded = .init_single_threaded;
    const before = try inspect(a, threaded.io(), path) orelse return error.FileNotFound;
    const db = try pinned(a, path, progress);
    errdefer db.close();
    var remaining: usize = max_data;
    const workspace = try db.prepare("SELECT id,path,session FROM workspace");
    defer workspace.close();
    if (!try workspace.next() or try workspace.integer(0) != 1) return error.InvalidDatabase;
    const input = try workspace.copy(a, 1, sql_text, max_path, &remaining);
    const session = try workspace.copy(a, 2, sql_blob, max_session, &remaining);
    try workspace.done();

    const count = try db.scalar("SELECT count(*) FROM entries");
    if (count < 0 or count > max_entries) return error.DatabaseTooLarge;
    const entries = try a.alloc(Entry, @intCast(count));
    const rows = try db.prepare("SELECT kind,address,length(payload),rowid FROM entries ORDER BY rowid");
    defer rows.close();
    for (entries) |*entry| {
        if (progress) |p| try p.check();
        if (!try rows.next()) return error.InvalidDatabase;
        const size = std.math.cast(usize, try rows.integer(2)) orelse return error.InvalidDatabase;
        try accountSize(&remaining, size, max_payload);
        entry.* = .{
            .kind = try rows.copy(a, 0, sql_text, max_kind, &remaining),
            .address = @bitCast(try rows.integer(1)),
            .ref = .{ .size = size, .row = try rows.integer(3) },
        };
    }
    try rows.done();
    const revision = try Revision.read(threaded.io(), path);
    if (!std.meta.eql(revision, Revision.of(before))) return error.DatabaseChanged;
    return .{ .path = input, .session = session, .entries = entries, .source = .{ .db = db, .revision = revision } };
}

pub fn load(a: Allocator, path: []const u8) !Data {
    const data = try directory(a, path, null);
    defer data.source.?.close();
    const cursor = try data.source.?.cursor();
    defer cursor.close();
    for (@constCast(data.entries)) |*e| {
        e.payload = try a.dupe(u8, try cursor.read(e.*));
        e.ref = null;
    }
    return .{ .path = data.path, .session = data.session, .entries = data.entries };
}

fn openSnapshot(a: Allocator, path: []const u8) !*Db {
    // 转义文件名，禁止 URI 参数注入。immutable 禁止创建日志和共享内存。
    const prefix: []const u8 = if (windows) "file:" else if (path[0] == '/') "file:/." else "file:./";
    const suffix = "?immutable=1";
    const uri = try a.alloc(u8, prefix.len + 3 * path.len + suffix.len + 1);
    defer a.free(uri);
    @memcpy(uri[0..prefix.len], prefix);
    var pos = prefix.len;
    for (path) |byte| {
        switch (byte) {
            '%', '?', '#' => {
                const hex = "0123456789ABCDEF";
                uri[pos..][0..3].* = .{ '%', hex[byte >> 4], hex[byte & 15] };
                pos += 3;
            },
            else => {
                // UNC 的双斜杠不能被 URI 解析成主机名。
                uri[pos] = if (windows and byte == '/') '\\' else byte;
                pos += 1;
            },
        }
    }
    @memcpy(uri[pos..][0..suffix.len], suffix);
    pos += suffix.len;
    uri[pos] = 0;
    const db = try Db.open(uri[0..pos :0], open_readonly | open_uri);
    errdefer db.close();
    try db.run("PRAGMA query_only=ON");
    try db.run("PRAGMA trusted_schema=OFF");
    try db.run("PRAGMA cell_size_check=ON");
    try db.run("PRAGMA temp_store=MEMORY");
    if (try db.scalar("PRAGMA application_id") != application_id) return error.InvalidDatabase;
    if (try db.scalar("PRAGMA user_version") != version) return error.UnsupportedDatabaseVersion;

    // 校验所有对象，拒绝额外表、视图和触发器。
    const schema = try db.prepare("SELECT type,name,sql FROM sqlite_schema");
    defer schema.close();
    var seen: u8 = 0;
    while (try schema.next()) {
        const object = try schema.bytes(0, sql_text);
        const name = try schema.bytes(1, sql_text);
        const bit: u8 = if (std.mem.eql(u8, object, "table")) blk: {
            const sql = try schema.bytes(2, sql_text);
            if (std.mem.eql(u8, name, "workspace") and std.mem.eql(u8, sql, workspace_sql)) break :blk 1;
            if (std.mem.eql(u8, name, "entries") and std.mem.eql(u8, sql, entries_sql)) break :blk 2;
            return error.InvalidDatabase;
        } else if (std.mem.eql(u8, object, "index") and std.mem.eql(u8, name, "sqlite_autoindex_entries_1") and
            sqlite3_column_type(schema, 2) == sql_null) 4 else return error.InvalidDatabase;
        if (seen & bit != 0) return error.InvalidDatabase;
        seen |= bit;
    }
    if (seen != 7) return error.InvalidDatabase;
    return db;
}

const Db = opaque {
    fn open(path: [:0]const u8, flags: c_int) !*Db {
        var handle: ?*Db = null;
        const fullmutex = 0x00010000; // 保存和浏览使用独立游标。
        const rc = sqlite3_open_v2(path.ptr, &handle, flags | open_nofollow | fullmutex, null);
        errdefer if (handle) |db| db.close();
        try check(rc);
        const db = handle.?;
        _ = sqlite3_limit(db, 0, max_payload + 4096); // SQLITE_LIMIT_LENGTH
        _ = sqlite3_limit(db, 1, 4096); // SQLITE_LIMIT_SQL_LENGTH
        _ = sqlite3_limit(db, 7, 0); // SQLITE_LIMIT_ATTACHED
        return db;
    }

    fn close(db: *Db) void {
        _ = sqlite3_close(db);
    }

    pub fn prepare(db: *Db, sql: [:0]const u8) !*Statement {
        var stmt: ?*Statement = null;
        try check(sqlite3_prepare_v2(db, sql.ptr, -1, &stmt, null));
        return stmt orelse error.InvalidDatabase;
    }

    fn run(db: *Db, sql: [:0]const u8) !void {
        const stmt = try db.prepare(sql);
        defer stmt.close();
        try stmt.done();
    }

    fn scalar(db: *Db, sql: [:0]const u8) !i64 {
        const stmt = try db.prepare(sql);
        defer stmt.close();
        if (!try stmt.next()) return error.InvalidDatabase;
        const value = try stmt.integer(0);
        try stmt.done();
        return value;
    }
};

const Statement = opaque {
    pub fn close(stmt: *Statement) void {
        _ = sqlite3_finalize(stmt);
    }

    pub fn next(stmt: *Statement) !bool {
        const rc = sqlite3_step(stmt);
        switch (rc) {
            100 => return true, // SQLITE_ROW
            101 => return false, // SQLITE_DONE
            else => {
                try check(rc);
                unreachable;
            },
        }
    }

    fn done(stmt: *Statement) !void {
        if (try stmt.next()) return error.InvalidDatabase;
    }

    fn text(stmt: *Statement, index: c_int, value: []const u8) !void {
        try check(sqlite3_bind_text(stmt, index, value.ptr, @intCast(value.len), null));
    }

    fn blob(stmt: *Statement, index: c_int, value: []const u8) !void {
        try check(sqlite3_bind_blob(stmt, index, value.ptr, @intCast(value.len), null));
    }

    fn write(stmt: *Statement, db: *Db, entry: Entry, payload: []const u8) !Ref {
        try stmt.text(1, entry.kind);
        try check(sqlite3_bind_int64(stmt, 2, @bitCast(entry.address)));
        try stmt.blob(3, payload);
        try stmt.done();
        try check(sqlite3_reset(stmt));
        try check(sqlite3_clear_bindings(stmt));
        return .{ .row = sqlite3_last_insert_rowid(db), .size = payload.len };
    }

    pub fn removeRow(stmt: *Statement, row: i64) !void {
        try check(sqlite3_bind_int64(stmt, 1, row));
        try stmt.done();
        try check(sqlite3_reset(stmt));
    }

    pub fn kind(stmt: *Statement, index: c_int) ![]const u8 {
        return stmt.bytes(index, sql_text);
    }

    pub fn integer(stmt: *Statement, index: c_int) !i64 {
        if (sqlite3_column_type(stmt, index) != sql_integer) return error.InvalidDatabase;
        return sqlite3_column_int64(stmt, index);
    }

    fn bytes(stmt: *Statement, index: c_int, column_type: c_int) ![]const u8 {
        if (sqlite3_column_type(stmt, index) != column_type) return error.InvalidDatabase;
        const ptr = sqlite3_column_blob(stmt, index) orelse return error.InvalidDatabase;
        return ptr[0..@intCast(sqlite3_column_bytes(stmt, index))];
    }

    fn copy(stmt: *Statement, a: Allocator, index: c_int, column_type: c_int, limit: usize, remaining: *usize) ![]const u8 {
        const value = try stmt.bytes(index, column_type);
        try account(remaining, value, limit);
        return a.dupe(u8, value);
    }
};

fn check(rc: c_int) !void {
    return switch (rc) {
        0 => {},
        1, 11, 17, 26 => error.InvalidDatabase,
        5, 6 => error.DatabaseBusy,
        7 => error.OutOfMemory,
        8 => error.DatabaseReadOnly,
        10 => error.DatabaseIo,
        13 => error.NoSpaceLeft,
        14 => error.DatabaseOpenFailed,
        18 => error.DatabaseTooLarge,
        19 => error.DuplicateEntry,
        else => error.DatabaseError,
    };
}

const open_readonly = 0x01;
const open_readwrite = 0x02;
const open_uri = 0x40;
const open_nofollow = 0x01000000;
const sql_integer = 1;
const sql_text = 3;
const sql_blob = 4;
const sql_null = 5;
const Destructor = ?*const fn (?*anyopaque) callconv(.c) void;

extern fn sqlite3_open_v2([*:0]const u8, *?*Db, c_int, ?[*:0]const u8) c_int;
extern fn sqlite3_close(*Db) c_int;
extern fn sqlite3_last_insert_rowid(*Db) i64;
extern fn sqlite3_limit(*Db, c_int, c_int) c_int;
extern fn sqlite3_prepare_v2(*Db, [*:0]const u8, c_int, *?*Statement, ?*?[*:0]const u8) c_int;
extern fn sqlite3_step(*Statement) c_int;
extern fn sqlite3_reset(*Statement) c_int;
extern fn sqlite3_clear_bindings(*Statement) c_int;
const Backup = opaque {};
extern fn sqlite3_backup_init(*Db, [*:0]const u8, *Db, [*:0]const u8) ?*Backup;
extern fn sqlite3_backup_step(*Backup, c_int) c_int;
extern fn sqlite3_backup_finish(*Backup) c_int;
extern fn sqlite3_finalize(*Statement) c_int;
extern fn sqlite3_bind_int64(*Statement, c_int, i64) c_int;
extern fn sqlite3_bind_text(*Statement, c_int, [*]const u8, c_int, Destructor) c_int;
extern fn sqlite3_bind_blob(*Statement, c_int, [*]const u8, c_int, Destructor) c_int;
extern fn sqlite3_column_type(*Statement, c_int) c_int;
extern fn sqlite3_column_int64(*Statement, c_int) i64;
extern fn sqlite3_column_blob(*Statement, c_int) ?[*]const u8;
extern fn sqlite3_column_bytes(*Statement, c_int) c_int;
