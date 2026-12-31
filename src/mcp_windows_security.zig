const std = @import("std");
const win = std.os.windows;
const Handle = win.HANDLE;
const Bool = win.BOOL;
const Sid = *anyopaque;
const token_query = 0x0008;
const max_sid = 68; // SECURITY_MAX_SID_SIZE
const token_user = extern struct { sid: Sid, attributes: u32 };
const Descriptor = extern struct {
    revision: u8,
    reserved: u8,
    control: u16,
    owner: ?Sid,
    group: ?Sid,
    sacl: ?*anyopaque,
    dacl: ?*anyopaque,
};
const acl_size = 8 + 8 + max_sid; // ACL + ACCESS_ALLOWED_ACE 头部 + SID

extern "advapi32" fn OpenProcessToken(Handle, u32, *Handle) callconv(.winapi) Bool;
extern "advapi32" fn GetTokenInformation(Handle, u32, *anyopaque, u32, *u32) callconv(.winapi) Bool;
extern "advapi32" fn EqualSid(Sid, Sid) callconv(.winapi) Bool;
extern "advapi32" fn GetLengthSid(Sid) callconv(.winapi) u32;
extern "advapi32" fn InitializeSecurityDescriptor(*Descriptor, u32) callconv(.winapi) Bool;
extern "advapi32" fn SetSecurityDescriptorOwner(*Descriptor, Sid, Bool) callconv(.winapi) Bool;
extern "advapi32" fn InitializeAcl(*anyopaque, u32, u32) callconv(.winapi) Bool;
extern "advapi32" fn AddAccessAllowedAce(*anyopaque, u32, u32, Sid) callconv(.winapi) Bool;
extern "advapi32" fn SetSecurityDescriptorDacl(*Descriptor, Bool, *anyopaque, Bool) callconv(.winapi) Bool;
extern "advapi32" fn GetSecurityInfo(Handle, u32, u32, ?*?Sid, ?*?Sid, ?*?*anyopaque, ?*?*anyopaque, *Handle) callconv(.winapi) u32;
extern "kernel32" fn LocalFree(Handle) callconv(.winapi) ?Handle;
extern "kernel32" fn OpenProcess(u32, Bool, u32) callconv(.winapi) ?Handle;
extern "kernel32" fn GetNamedPipeClientProcessId(Handle, *u32) callconv(.winapi) Bool;
extern "kernel32" fn GetNamedPipeServerProcessId(Handle, *u32) callconv(.winapi) Bool;

pub const User = struct {
    storage: [@sizeOf(token_user) + max_sid]u8 align(@alignOf(token_user)) = undefined,

    fn load(self: *User, process: Handle) !Sid {
        var token: Handle = undefined;
        if (!OpenProcessToken(process, token_query, &token).toBool()) return error.PermissionDenied;
        defer win.CloseHandle(token);
        var bytes: u32 = undefined;
        if (!GetTokenInformation(token, 1, &self.storage, self.storage.len, &bytes).toBool()) return error.PermissionDenied;
        const info: *token_user = @ptrCast(&self.storage);
        return info.sid;
    }

    pub fn current(self: *User) !Sid {
        return self.load(win.GetCurrentProcess());
    }
};

// 管道名不区分大小写。逐字节编码保留 Linux 连接名的大小写语义。
pub fn path(buf: *[256]u16, sid: Sid, name: []const u8) ![:0]const u16 {
    const bytes: [*]const u8 = @ptrCast(sid);
    var ascii: [256]u8 = undefined;
    const encoded = try std.fmt.bufPrint(&ascii, "\\\\.\\pipe\\kunaui.{x}.{x}", .{ bytes[0..GetLengthSid(sid)], name });
    for (encoded, 0..) |ch, i| buf[i] = ch;
    buf[encoded.len] = 0;
    return buf[0..encoded.len :0];
}

pub const Security = struct {
    descriptor: Descriptor = undefined,
    acl: [acl_size]u8 align(4) = undefined,

    // 显式设置所有者，避免管理员令牌的默认所有者为 Administrators 组。
    pub fn attributes(self: *Security, sid: Sid) !win.SECURITY_ATTRIBUTES {
        const acl_revision = 2;
        const file_all_access = 0x001f01ff;
        if (!InitializeSecurityDescriptor(&self.descriptor, 1).toBool() or
            !SetSecurityDescriptorOwner(&self.descriptor, sid, .FALSE).toBool() or
            !InitializeAcl(&self.acl, self.acl.len, acl_revision).toBool() or
            !AddAccessAllowedAce(&self.acl, acl_revision, file_all_access, sid).toBool() or
            !SetSecurityDescriptorDacl(&self.descriptor, .TRUE, &self.acl, .FALSE).toBool()) return error.PermissionDenied;
        return .{ .nLength = @sizeOf(win.SECURITY_ATTRIBUTES), .lpSecurityDescriptor = &self.descriptor, .bInheritHandle = .FALSE };
    }
};

pub fn verify(pipe: Handle, peer: enum { server, client }, sid: Sid) !void {
    var pid: u32 = undefined;
    switch (peer) {
        .server => {
            // 不信任按名称抢先创建的管道。直接在已打开的句柄上核对所有者。
            var owner: ?Sid = null;
            var descriptor: Handle = undefined;
            if (GetSecurityInfo(pipe, 6, 1, &owner, null, null, null, &descriptor) != 0) return error.PermissionDenied;
            defer _ = LocalFree(descriptor);
            if (!EqualSid(sid, owner orelse return error.PermissionDenied).toBool()) return error.PermissionDenied;
            if (!GetNamedPipeServerProcessId(pipe, &pid).toBool()) return error.PermissionDenied;
        },
        .client => if (!GetNamedPipeClientProcessId(pipe, &pid).toBool()) return error.PermissionDenied,
    }
    const process_query_limited_information = 0x1000;
    const process = OpenProcess(process_query_limited_information, .FALSE, pid) orelse return error.PermissionDenied;
    defer win.CloseHandle(process);
    var user: User = .{};
    if (!EqualSid(sid, try user.load(process)).toBool()) return error.PermissionDenied;
}

extern "advapi32" fn GetAce(*anyopaque, u32, **anyopaque) callconv(.winapi) Bool;

pub fn expectUserOnly(pipe: Handle) !void {
    var descriptor: Handle = undefined;
    var dacl: ?*anyopaque = null;
    try std.testing.expect(GetSecurityInfo(pipe, 6, 4, null, null, &dacl, null, &descriptor) == 0);
    defer _ = LocalFree(descriptor);
    const acl = dacl orelse return error.MissingPermissions;
    var ace: *anyopaque = undefined;
    try std.testing.expect(GetAce(acl, 0, &ace).toBool());
    const entry: [*]u8 = @ptrCast(ace);
    var user: User = .{};
    try std.testing.expect(entry[0] == 0 and EqualSid(entry + 8, try user.current()).toBool());
    try std.testing.expect(!GetAce(acl, 1, &ace).toBool());
}
