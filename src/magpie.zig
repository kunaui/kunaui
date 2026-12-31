const std = @import("std");
const ui = @import("nanoui").ui;
const transport = @import("chat_transport.zig");
const W = @import("workspace.zig").Workspace;
const A = std.mem.Allocator;

const Config = struct {
    managed: bool = false,
    endpoint: []const u8 = "",
    model: []const u8 = "",
    apiKey: []const u8 = "",
};

fn parse(a: A, bytes: []const u8) !?Config {
    const value = try std.json.parseFromSliceLeaky(Config, a, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    if (!value.managed) return null;
    const path = std.mem.trimEnd(u8, value.endpoint, "/");
    if (!transport.validEndpoint(value.endpoint) or !(std.mem.endsWith(u8, path, "/v1/chat/completions") or std.mem.endsWith(u8, path, "/v1/responses"))) return error.InvalidGateway;
    if (value.model.len == 0 or value.model.len > 256 or value.apiKey.len > 4096) return error.InvalidGateway;
    for (value.model) |ch| if (ch < 0x20 or ch == 0x7f) return error.InvalidGateway;
    for (value.apiKey) |ch| if (ch <= 0x20 or ch >= 0x7f) return error.InvalidGateway;
    return value;
}

fn load(io: std.Io, a: A, home: []const u8) !?Config {
    const path = try std.fs.path.join(a, &.{ home, ".config", "kunaui", "magpie.json" });
    var buf: [16385]u8 = undefined;
    const bytes = std.Io.Dir.cwd().readFile(io, path, &buf) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (bytes.len == buf.len) return error.InvalidGateway;
    return parse(a, bytes);
}

// 窗口只记住路由。密钥随本次配置读取，交给请求后不进会话。
pub const Route = struct {
    active: bool = false,
    model: ui.TextBuffer = .{},
    endpoint: ui.TextBuffer = .{},
    invalid: bool = false,
    blocked: bool = false,
    next_check: f64 = 0,

    pub fn deinit(r: *Route) void {
        r.model.deinit();
        r.endpoint.deinit();
    }

    pub fn refresh(r: *Route, w: *W, c: *ui.Context, sending: bool) ?[]const u8 {
        if (w.windows == null) return null;
        const home = @import("desktop_paths.zig").home(c.alloc()) catch return null;
        const s = &w.chat;
        r.next_check = c.time + 2;
        const config = load(w.engine.io, c.alloc(), home) catch {
            r.invalid = true;
            return null;
        };
        r.invalid = false;
        if (r.update(config)) {
            s.write_owner = null;
            // 切换服务或模型时，旧对话不能隐式转交新服务。
            r.blocked = s.count != 0;
            s.settings = !s.ready();
            if (!s.settings and !r.blocked and !sending and w.dialog == null and (c.focus == 0 or s.editing(c))) s.draft.focus();
            if (sending and !r.blocked) s.problem = "模型配置已变化，请确认后重新发送。";
            c.changed = true;
            return null;
        }
        return if (config) |value| value.apiKey else null;
    }

    fn update(r: *Route, config: ?Config) bool {
        if (config) |value| {
            if (r.active and std.mem.eql(u8, r.model.text(), value.model) and std.mem.eql(u8, r.endpoint.text(), value.endpoint)) return false;
            r.model.set(value.model);
            r.endpoint.set(value.endpoint);
            r.active = true;
        } else {
            if (!r.active) return false;
            r.active = false;
            r.model.clear();
            r.endpoint.clear();
        }
        return true;
    }
};

test "Magpie 接管、改模型和断开，忽略无关设置且拒绝损坏的连接" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r: Route = .{};
    defer r.deinit();
    const expect = std.testing.expect;
    const first = try parse(a,
        \\{"managed":true,"model":"local/code","endpoint":"http://127.0.0.1:3425/v1/chat/completions","apiKey":"local","other":1}
    );
    try expect(r.update(first) and !r.update(first));
    var second = first.?;
    second.model = "local/review";
    try expect(r.update(second) and r.active);
    try std.testing.expectEqualStrings("local/review", r.model.text());
    try expect(r.update(try parse(a,
        \\{"managed":true,"model":"local/review","endpoint":"http://127.0.0.1:3425/v1/responses"}
    )) and transport.isResponses(r.endpoint.text()));
    try expect(r.update(try parse(a, "{}")) and !r.active);
    try std.testing.expectError(error.InvalidGateway, parse(a,
        \\{"managed":true,"model":"x","endpoint":"http://remote.example/v1/chat/completions"}
    ));
    try std.testing.expectError(error.InvalidGateway, parse(a,
        \\{"managed":true,"model":"x","endpoint":"https://example.org/v1/chat/completions","apiKey":"key\ninvalid"}
    ));
}
