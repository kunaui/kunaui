const std = @import("std");
const curl = @import("curl");
const response = @import("chat_response.zig");
const responses = @import("responses.zig");
const mem = std.mem;
const net = std.Io.net;

pub const limit = response.limit;
pub const Call = response.Call;
pub const Status = struct { len: usize, done: bool, problem: ?[]const u8 };

/// 明文请求只允许无歧义的回环地址，禁止凭据、查询参数和片段。
pub fn validEndpoint(url: []const u8) bool {
    for (url) |ch| if (ch <= ' ' or ch == 127 or ch == '\\' or ch == '?' or ch == '#') return false;
    const scheme, const rest = mem.cut(u8, url, "://") orelse return false;
    const secure = std.ascii.eqlIgnoreCase(scheme, "https");
    if (!secure and !std.ascii.eqlIgnoreCase(scheme, "http")) return false;
    var host = mem.sliceTo(rest, '/');
    if (mem.findAny(u8, host, "@%") != null) return false;
    if (!mem.endsWith(u8, host, "]")) {
        if (mem.cutScalarLast(u8, host, ':')) |parts| {
            for (parts[1]) |ch| if (!std.ascii.isDigit(ch)) return false;
            const port = std.fmt.parseInt(u16, parts[1], 10) catch return false;
            if (port == 0) return false;
            host = parts[0];
        }
    }
    if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') {
        const ip = net.Ip6Address.parse(host[1 .. host.len - 1], 0) catch return false;
        return secure or ip.eql(.loopback(0));
    }
    if (secure) {
        net.HostName.validate(host) catch return false;
        return true;
    }
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return true;
    const ip = net.Ip4Address.parse(host, 0) catch return false;
    return ip.bytes[0] == 127;
}

pub fn isResponses(url: []const u8) bool {
    const path = if (mem.cut(u8, url, "://")) |parts| parts[1] else url;
    return mem.endsWith(u8, mem.trimEnd(u8, path, "/"), "/responses");
}

/// 请求和地址在返回前复制，调用方可立即释放本帧的输入。
pub fn start(a: mem.Allocator, io: std.Io, url: []const u8, body: []const u8, gateway_key: ?[]const u8) !*Job {
    if (!validEndpoint(url)) return error.InvalidEndpoint;
    const job = try a.create(Job);
    errdefer a.destroy(job);
    const endpoint = try a.dupeSentinel(u8, url, 0);
    errdefer a.free(endpoint);
    const use_responses = isResponses(url);
    job.* = .{ .allocator = a, .io = io, .url = endpoint, .body = if (use_responses) try responses.request(a, body) else try a.dupe(u8, body) };
    job.reply = .{ .allocator = std.heap.c_allocator, .answer = &job.answer, .responses = if (use_responses) .{} else null };
    errdefer a.free(job.body);
    if (gateway_key) |key| job.gateway_key = try a.dupe(u8, key);
    errdefer if (job.gateway_key) |key| a.free(key);
    job.task = try io.concurrent(Job.run, .{job});
    return job;
}

pub const Job = struct {
    allocator: mem.Allocator,
    io: std.Io,
    url: [:0]const u8,
    body: []const u8,
    gateway_key: ?[]const u8 = null,
    task: std.Io.Future(void) = undefined,
    stopping: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    published: std.atomic.Value(usize) = .init(0),
    problem: ?[]const u8 = null,
    answer: [limit]u8 = undefined,
    reply: response.Response = undefined,

    pub fn cancel(job: *Job) void {
        job.stopping.store(true, .release);
    }

    pub fn destroy(job: *Job) void {
        job.cancel();
        job.task.await(job.io);
        job.reply.deinit();
        const a = job.allocator;
        a.free(job.url);
        a.free(job.body);
        if (job.gateway_key) |key| a.free(key);
        a.destroy(job);
    }

    /// 先取完成标志，再取只增不减的长度，保证最后一帧包含全部答案。
    pub fn read(job: *const Job, dest: []u8) Status {
        const done = job.done.load(.acquire);
        const size = job.published.load(.acquire);
        var len = @min(dest.len, size);
        while (len > 0 and len < size and job.answer[len] & 0xc0 == 0x80) len -= 1;
        @memcpy(dest[0..len], job.answer[0..len]);
        return .{ .len = len, .done = done, .problem = if (done) job.problem else null };
    }

    /// 成功完成后可读，返回的切片在销毁任务前有效。
    pub fn calls(job: *const Job) []const Call {
        if (!job.done.load(.acquire) or job.problem != null) return &.{};
        return job.reply.calls;
    }

    fn run(job: *Job) void {
        defer job.done.store(true, .release);
        if (!job.stopping.load(.acquire)) {
            perform(job) catch |err| {
                job.problem = if (job.gateway_key != null and err == error.Unauthorized) "Magpie 网关认证失败，请在 Magpie 中重新连接 Kunaui。" else describe(err);
            };
        }
        if (job.stopping.load(.acquire)) job.problem = "已停止生成";
    }
};

const Transfer = struct {
    job: *Job,
    easy: *curl.CURL,
    status: c_long = 0,
    failure: ?anyerror = null,

    fn checkStatus(t: *Transfer) !void {
        if (t.status == 0 and curl.curl_easy_getinfo(t.easy, curl.CURLINFO_RESPONSE_CODE, &t.status) != curl.CURLE_OK) return error.Network;
        switch (t.status) {
            200...299 => {},
            300...399 => return error.Redirect,
            401, 403 => return error.Unauthorized,
            404 => return error.NotFound,
            408, 504 => return error.Timeout,
            413 => return error.RequestTooLarge,
            429 => return error.RateLimited,
            500...503, 505...599 => return error.ServerError,
            else => return error.RequestRejected,
        }
    }

    fn receive(t: *Transfer, bytes: []const u8) !void {
        if (t.status == 0) try t.checkStatus();
        // 同一次回调可能先收到有效增量，再收到错误事件。
        defer t.job.published.store(t.job.reply.len, .release);
        try t.job.reply.feed(bytes);
    }

    fn write(ptr: [*]const u8, size: usize, count: usize, userdata: ?*anyopaque) callconv(.c) usize {
        const t: *Transfer = @ptrCast(@alignCast(userdata.?));
        if (t.job.stopping.load(.acquire)) return 0;
        const n = size * count;
        t.receive(ptr[0..n]) catch |err| {
            t.failure = err;
            return 0;
        };
        // 收到 [DONE] 或 response.completed 后无需等待服务器关闭长连接。
        return if (t.job.reply.ended) 0 else n;
    }

    fn progress(userdata: ?*anyopaque, _: curl.curl_off_t, _: curl.curl_off_t, _: curl.curl_off_t, _: curl.curl_off_t) callconv(.c) c_int {
        const t: *Transfer = @ptrCast(@alignCast(userdata.?));
        return @intFromBool(t.job.stopping.load(.acquire));
    }
};

fn option(handle: *curl.CURL, name: curl.CURLoption, value: anytype) !void {
    if (curl.curl_easy_setopt(handle, name, value) != curl.CURLE_OK) return error.Setup;
}

fn useKey(url: []const u8, configured: ?[*:0]const u8) bool {
    const trusted = configured orelse return false;
    return mem.eql(u8, url, mem.span(trusted));
}

fn perform(job: *Job) !void {
    if (curl.curl_global_init(curl.CURL_GLOBAL_DEFAULT) != curl.CURLE_OK) return error.Setup;
    defer curl.curl_global_cleanup();
    var headers = curl.curl_slist_append(null, "Content-Type: application/json") orelse return error.OutOfMemory;
    defer curl.curl_slist_free_all(headers);
    headers = curl.curl_slist_append(headers, "Accept: text/event-stream, application/json") orelse return error.OutOfMemory;
    // 托管连接与手动连接的密钥互不回退。
    const a = std.heap.c_allocator;
    const key = job.gateway_key orelse blk: {
        if (useKey(job.url, std.c.getenv("KUNA_CHAT_URL"))) {
            if (std.c.getenv("KUNA_CHAT_API_KEY")) |raw| break :blk mem.span(raw);
        }
        break :blk "";
    };
    for (key) |ch| if (ch <= ' ' or ch >= 127) return error.InvalidKey;
    if (key.len != 0) {
        const auth = try std.fmt.allocPrintSentinel(a, "Authorization: Bearer {s}", .{key}, 0);
        defer a.free(auth);
        headers = curl.curl_slist_append(headers, auth.ptr) orelse return error.OutOfMemory;
    }
    const easy = curl.curl_easy_init() orelse return error.Setup;
    defer curl.curl_easy_cleanup(easy);
    var transfer: Transfer = .{ .job = job, .easy = easy };
    try option(easy, curl.CURLOPT_URL, job.url.ptr);
    try option(easy, curl.CURLOPT_USERAGENT, @as([*:0]const u8, "Kunaui/1.0"));
    try option(easy, curl.CURLOPT_PROXY, @as([*:0]const u8, ""));
    try option(easy, curl.CURLOPT_FOLLOWLOCATION, @as(c_long, 0));
    try option(easy, curl.CURLOPT_DISALLOW_USERNAME_IN_URL, @as(c_long, 1));
    try option(easy, curl.CURLOPT_NOSIGNAL, @as(c_long, 1));
    try option(easy, curl.CURLOPT_CONNECTTIMEOUT, @as(c_long, 12));
    try option(easy, curl.CURLOPT_TIMEOUT, @as(c_long, 180));
    try option(easy, curl.CURLOPT_HTTPHEADER, headers);
    try option(easy, curl.CURLOPT_POSTFIELDSIZE_LARGE, @as(curl.curl_off_t, @intCast(job.body.len)));
    try option(easy, curl.CURLOPT_POSTFIELDS, job.body.ptr);
    try option(easy, curl.CURLOPT_WRITEDATA, &transfer);
    try option(easy, curl.CURLOPT_WRITEFUNCTION, &Transfer.write);
    try option(easy, curl.CURLOPT_XFERINFODATA, &transfer);
    try option(easy, curl.CURLOPT_XFERINFOFUNCTION, &Transfer.progress);
    try option(easy, curl.CURLOPT_NOPROGRESS, @as(c_long, 0));

    const code = curl.curl_easy_perform(easy);
    if (transfer.failure) |err| return err;
    switch (code) {
        curl.CURLE_OK => {},
        curl.CURLE_WRITE_ERROR => if (!job.reply.ended) return error.Network,
        curl.CURLE_OPERATION_TIMEDOUT => return error.Timeout,
        curl.CURLE_SSL_CONNECT_ERROR, curl.CURLE_PEER_FAILED_VERIFICATION, curl.CURLE_SSL_CACERT_BADFILE => return error.Tls,
        else => return error.Network,
    }
    try transfer.checkStatus();
    defer job.published.store(job.reply.len, .release);
    try job.reply.finish();
}

fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.OutOfMemory => "内存不足，无法完成请求。",
        error.InvalidKey => "请检查 KUNA_CHAT_API_KEY，密钥中不能含空格或换行。",
        error.Setup => "无法初始化聊天连接。",
        error.Redirect => "已阻止重定向，请填写最终的接口地址。",
        error.Unauthorized => "认证失败，请检查 KUNA_CHAT_URL、KUNA_CHAT_API_KEY 和模型权限。",
        error.NotFound => "未找到接口或模型，请检查地址和模型名称。",
        error.Timeout => "请求超时，请稍后重试。",
        error.RequestTooLarge => "请求过大，请减少附加的上下文。",
        error.RateLimited => "请求过于频繁或额度不足，请检查额度后重试。",
        error.ServerError => "模型服务出错，请稍后重试。",
        error.RequestRejected => "服务拒绝了请求，请检查模型和上下文长度。",
        error.Tls => "安全连接失败，请检查服务证书和系统时间。",
        error.Network => "网络连接失败，请检查接口地址和网络。",
        error.EmptyReply => "模型未返回文本。",
        error.Interrupted => "回复中断，内容可能不完整。",
        error.InvalidReply => "无法解析回复，请检查接口是否兼容 OpenAI Chat Completions 或 Responses。",
        error.InvalidCall => "工具调用格式错误或参数不完整，未执行。",
        error.CallLimit => "工具调用超过数量或长度限制，未执行。",
        error.PacketTooLarge => "服务返回的数据包过大，已停止接收。",
        error.AnswerTooLong => "回复超过 64 KiB，已停止接收。",
        else => unreachable,
    };
}

test "按最后一个路径段选择 Responses，不匹配主机名或子路径" {
    try std.testing.expect(isResponses("https://api.openai.com/v1/responses"));
    try std.testing.expect(isResponses("http://127.0.0.1:11434/gateway/v1/responses/"));
    try std.testing.expect(!isResponses("https://responses/"));
    try std.testing.expect(!isResponses("https://gateway/v1/responses/compact"));
    try std.testing.expect(!isResponses("https://gateway/v1/chat/completions"));
}

test "环境密钥只用于完全匹配的接口" {
    const url = "https://chat.example/v1/chat/completions";
    try std.testing.expect(useKey(url, url));
    try std.testing.expect(!useKey(url, null));
    try std.testing.expect(!useKey(url ++ "/other", url));
    try std.testing.expect(!useKey("https://chat.example.net/v1/chat/completions", url));
}
