/// 恢复副本只读状态。此模块不删除文件，也不改变输入切片。
pub const LockState = enum {
    available,
    held,
};

pub const Limits = struct {
    max_entries: usize = 128,
    max_bytes: u64 = 256 * 1024 * 1024,
    max_age_seconds: i64 = 30 * 24 * 60 * 60,
};

pub const Item = struct {
    modified: i64,
    size: u64,
    lock: LockState = .available,
};

pub const Status = enum {
    empty,
    ready,
    active,
    stale,
    limited,
};

pub const Report = struct {
    scanned: usize = 0,
    active: usize = 0,
    stale: usize = 0,
    limited: usize = 0,
    retained: usize = 0,
    retained_bytes: u64 = 0,
    status: Status = .empty,
};

fn isStale(modified: i64, now: i64, max_age_seconds: i64) bool {
    if (max_age_seconds < 0 or now <= modified) return false;
    const delta = now -% modified;
    if (delta < 0) return true;
    return @as(u64, @intCast(delta)) > @as(u64, @intCast(max_age_seconds));
}

/// 输入按新到旧排列时，按数量和字节上限计算可保留副本。
/// 返回值只描述状态，过期或超限文件仍留在磁盘上。
pub fn inspect(items: anytype, now: i64, limits: Limits) Report {
    var report: Report = .{ .scanned = items.len };
    for (items) |item| {
        const held = if (@hasField(@TypeOf(item), "lock")) item.lock == .held else false;
        if (held) {
            report.active += 1;
            continue;
        }
        if (isStale(item.modified, now, limits.max_age_seconds)) {
            report.stale += 1;
            continue;
        }
        if (report.retained >= limits.max_entries or item.size > limits.max_bytes or
            report.retained_bytes > limits.max_bytes - item.size)
        {
            report.limited += 1;
            continue;
        }
        report.retained += 1;
        report.retained_bytes += item.size;
    }
    if (report.scanned == 0) {
        report.status = .empty;
    } else if (report.limited != 0) {
        report.status = .limited;
    } else if (report.retained != 0) {
        report.status = .ready;
    } else if (report.active != 0) {
        report.status = .active;
    } else {
        report.status = .stale;
    }
    return report;
}
