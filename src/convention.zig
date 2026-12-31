const std = @import("std");
const eq = std.mem.eql;
const trim = std.mem.trim;
const ws = " \t";

pub const invalid = "请只写一个调用约定，放在返回类型前或函数名前。";
pub const unsupported = "当前目标不支持此调用约定，请使用自动或选择目标支持的约定。";

// 名称与 Kuna 的编译器规格一致，自动时不向原型添加任何标记。
pub const Model = enum {
    automatic,
    __stdcall,
    __cdecl,
    __fastcall,
    __thiscall,
    MSABI,
    syscall,
    processEntry,
    __stdcall_softfp,
    __cdeclf,
    __regparm1,
    __regparm2,
    __regparm3,

    pub fn label(self: Model) []const u8 {
        return if (self == .automatic) "自动" else @tagName(self);
    }

    pub fn token(self: Model) []const u8 {
        return switch (self) {
            .automatic => "",
            inline else => |m| @tagName(m) ++ " ",
        };
    }
};

pub const Target = enum {
    unknown,
    sysv64,
    sysv32,
    win64,
    win32,
    arm,
    win_arm,
    arm64,
    win_arm64,

    pub fn detect(format: []const u8, arch: []const u8) Target {
        const windows = eq(u8, format, "Pe") or eq(u8, format, "Coff");
        if (!windows and !eq(u8, format, "Elf") and !eq(u8, format, "MachO")) return .unknown;
        if (eq(u8, arch, "X86_64")) return if (windows) .win64 else .sysv64;
        if (eq(u8, arch, "I386")) return if (windows) .win32 else .sysv32;
        if (eq(u8, arch, "Aarch64")) return if (windows) .win_arm64 else .arm64;
        if (eq(u8, arch, "Arm")) return if (windows) .win_arm else .arm;
        return .unknown;
    }

    pub fn current(w: anytype) Target {
        const page = w.cached(.object) orelse return .unknown;
        const obj = page.object orelse return .unknown;
        // Go 程序可能换用独立的寄存器规则，交给原生解析器。
        for (obj.sections) |s| {
            if (eq(u8, s.name, ".gopclntab") or eq(u8, s.name, "__gopclntab") or eq(u8, s.name, ".go.buildinfo")) return .unknown;
        }
        return detect(obj.format, obj.arch);
    }

    pub fn choices(self: Target) []const Model {
        return switch (self) {
            .sysv64 => &.{ .automatic, .__stdcall, .MSABI, .syscall, .processEntry },
            .sysv32 => &.{ .automatic, .__cdecl, .__cdeclf, .__thiscall, .__regparm1, .__regparm2, .__regparm3, .syscall, .processEntry },
            .win32 => &.{ .automatic, .__stdcall, .__cdecl, .__fastcall, .__thiscall },
            // Windows x64 的 __cdecl 和 __stdcall 是 __fastcall 的别名。
            .win64 => &.{ .automatic, .__fastcall, .__thiscall },
            .arm => &.{ .automatic, .__stdcall, .__stdcall_softfp, .processEntry },
            .win_arm => &.{ .automatic, .__stdcall },
            .arm64, .win_arm64 => &.{ .automatic, .__cdecl },
            .unknown => &.{.automatic},
        };
    }

    pub fn description(self: Target, model: Model) []const u8 {
        return switch (model) {
            .automatic => "由 Kuna 根据目标自动选择调用约定。",
            .__stdcall => if (self == .sysv64) "System V AMD64 · 首个整数参数使用 RDI。" else "使用目标规格中的 __stdcall。",
            .MSABI => "Windows x64 · 首个整数参数使用 RCX。",
            .syscall => "系统调用的参数寄存器布局。",
            .processEntry => "进程入口的参数布局。",
            .__stdcall_softfp => "软件浮点调用约定。",
            .__thiscall => "成员函数的调用约定。",
            else => model.label(),
        };
    }

    pub fn accepts(self: Target, model: Model) bool {
        if (self == .unknown) return true;
        if (self == .win64 and (model == .__cdecl or model == .__stdcall)) return true;
        if (self == .win_arm64 and model == .__stdcall) return true;
        return std.mem.findScalar(Model, self.choices(), model) != null;
    }
};

fn lookup(word: []const u8) !?Model {
    if (std.meta.stringToEnum(Model, word)) |model| return if (model == .automatic) null else model;
    if (std.mem.startsWith(u8, word, "__") and (std.mem.endsWith(u8, word, "call") or std.mem.endsWith(u8, word, "_abi") or std.mem.startsWith(u8, word, "__regparm"))) return error.InvalidConvention;
    return null;
}

pub fn contains(text: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, text, " *\t[]");
    while (it.next()) |word| if ((lookup(word) catch return true) != null) return true;
    return false;
}

pub const Head = struct {
    model: Model = .automatic,
    result: []const u8,
    pointers: []const u8 = "",
};

// 兼容前置标记、指针后的标记和 int __stdcall *f 形式。
pub fn parse(kind: []const u8) !Head {
    var head: Head = .{ .result = trim(u8, kind, ws) };
    var it = std.mem.tokenizeAny(u8, kind, " *\t");
    while (it.next()) |word| {
        const model = try lookup(word) orelse continue;
        if (head.model != .automatic) return error.InvalidConvention;
        const left = trim(u8, kind[0 .. it.index - word.len], ws);
        const right = trim(u8, kind[it.index..], ws);
        if (left.len != 0 and trim(u8, right, " *\t").len != 0) return error.InvalidConvention;
        head.model = model;
        head.result = if (left.len == 0) right else left;
        if (left.len != 0) head.pointers = right;
        if (trim(u8, head.result, " *\t").len == 0) return error.InvalidConvention;
    }
    return head;
}

// 普通参数里的约定会被 Kuna 忽略；回调声明内的约定属于回调。
pub fn misplaced(args: []const u8) bool {
    var depth: usize = 0;
    var start: usize = 0;
    for (args, 0..) |ch, i| {
        if (ch == '(') depth += 1;
        if (ch == ')') depth -|= 1;
        if (ch != ',' or depth != 0) continue;
        if (plainParam(args[start..i])) return true;
        start = i + 1;
    }
    return plainParam(args[start..]);
}

fn plainParam(arg: []const u8) bool {
    return std.mem.findScalar(u8, arg, '(') == null and contains(arg);
}

// 仅描述普通函数的标量约定。系统调用、进程入口和隐藏参数需要单独的规格。
pub const Abi = enum {
    unknown,
    sysv,
    win64,
    aarch64,
    win_arm64,

    pub fn resolve(target: Target, model: Model) Abi {
        if (!target.accepts(model)) return .unknown;
        return switch (target) {
            .sysv64 => switch (model) {
                .automatic, .__stdcall => .sysv,
                .MSABI => .win64,
                else => .unknown,
            },
            .win64 => if (model == .__thiscall) .unknown else .win64,
            .arm64 => .aarch64,
            .win_arm64 => .win_arm64,
            else => .unknown,
        };
    }

    pub fn label(self: Abi) []const u8 {
        return switch (self) {
            .unknown => "未识别或暂不支持",
            .sysv => "System V AMD64",
            .win64 => "Windows x64",
            .aarch64 => "AArch64 · AAPCS64",
            .win_arm64 => "Windows ARM64",
        };
    }

    pub fn arm(self: Abi) bool {
        return self == .aarch64 or self == .win_arm64;
    }

    pub fn rule(self: Abi) []const u8 {
        return switch (self) {
            .unknown => "缺少可靠的标量规则，保留原始证据。",
            .sysv => "整数 RDI、RSI、RDX、RCX、R8、R9 · 浮点 XMM0–7 · 栈参数始于入口 RSP+8",
            .win64 => "前四位共用 RCX、RDX、R8、R9 或 XMM0–3 · 32 字节影子空间 · 栈参数始于入口 RSP+40",
            .aarch64, .win_arm64 => "整数 X0–7 · 浮点 V0–7 · 栈参数始于入口 SP",
        };
    }
};

pub const Register = enum {
    RAX,
    RDI,
    RSI,
    RDX,
    RCX,
    R8,
    R9,
    XMM0,
    XMM1,
    XMM2,
    XMM3,
    XMM4,
    XMM5,
    XMM6,
    XMM7,
    X0,
    X1,
    X2,
    X3,
    X4,
    X5,
    X6,
    X7,
    V0,
    V1,
    V2,
    V3,
    V4,
    V5,
    V6,
    V7,
    stack,

    pub fn bit(self: Register) u32 {
        return @as(u32, 1) << @backingInt(self);
    }

    // 匹配整词和子寄存器。栈指针、帧指针仅作线索，不解释偏移。
    pub fn from(abi: Abi, word: []const u8) ?Register {
        if (abi == .unknown or word.len < 2 or word.len > 5) return null;
        const eql = std.ascii.eqlIgnoreCase;
        if (abi.arm()) {
            if (eql(word, "sp") or eql(word, "wsp") or eql(word, "fp") or eql(word, "x29")) return .stack;
            if (word.len != 2 or word[1] < '0' or word[1] > '7') return null;
            return switch (std.ascii.toLower(word[0])) {
                'x', 'w' => indexed(.X0, word[1] - '0'),
                'v', 'q', 'd', 's', 'h', 'b' => indexed(.V0, word[1] - '0'),
                else => null,
            };
        }
        if (word.len == 4 and eql(word[0..3], "xmm") and word[3] >= '0' and word[3] <= '7') return indexed(.XMM0, word[3] - '0');
        const aliases = [_]struct { Register, []const u8 }{
            .{ .RAX, "rax eax ax al ah" }, .{ .RDI, "rdi edi di dil" },    .{ .RSI, "rsi esi si sil" },
            .{ .RDX, "rdx edx dx dl dh" }, .{ .RCX, "rcx ecx cx cl ch" },  .{ .R8, "r8 r8d r8w r8b" },
            .{ .R9, "r9 r9d r9w r9b" },    .{ .stack, "rsp esp rbp ebp" },
        };
        for (aliases) |pair| {
            var it = std.mem.tokenizeScalar(u8, pair[1], ' ');
            while (it.next()) |alias| if (eql(word, alias)) return pair[0];
        }
        return null;
    }

    fn indexed(first: Register, n: usize) Register {
        return @fromBackingInt(@intCast(@backingInt(first) + n));
    }
};

pub const Location = union(enum) {
    unknown,
    none,
    reg: Register,
    stack: ?usize,
};

pub const Scalar = enum { integer, float, none, unknown };

pub const Placement = struct {
    abi: Abi,
    darwin: bool = false,
    ints: usize = 0,
    floats: usize = 0,
    spilled: usize = 0,
    stopped: bool = false,

    pub fn result(p: *Placement, scalar: Scalar) Location {
        if (scalar == .none) return .none;
        if (scalar == .unknown) p.stopped = true;
        if (p.stopped or p.abi == .unknown) return .unknown;
        if (scalar == .float) return .{ .reg = if (p.abi.arm()) .V0 else .XMM0 };
        return .{ .reg = if (p.abi.arm()) .X0 else .RAX };
    }

    // 聚合类型可能占用多组寄存器，未知返回值也可能引入隐藏指针。
    pub fn argument(p: *Placement, scalar: Scalar) Location {
        if (scalar == .unknown or scalar == .none) p.stopped = true;
        if (p.stopped or p.abi == .unknown) return .unknown;
        const fp = scalar == .float;
        const index = if (p.abi == .win64) p.ints + p.floats else if (fp) p.floats else p.ints;
        if (fp) p.floats += 1 else p.ints += 1;
        if (p.abi == .win64) {
            const gpr = [_]Register{ .RCX, .RDX, .R8, .R9 };
            if (index < 4) return .{ .reg = if (fp) Register.indexed(.XMM0, index) else gpr[index] };
        } else if (p.abi.arm()) {
            if (index < 8) return .{ .reg = Register.indexed(if (fp) .V0 else .X0, index) };
            // Darwin 紧密打包栈参数，不按固定八字节步长推断。
            if (p.darwin) return .{ .stack = null };
        } else if (fp) {
            if (index < 8) return .{ .reg = Register.indexed(.XMM0, index) };
        } else {
            const gpr = [_]Register{ .RDI, .RSI, .RDX, .RCX, .R8, .R9 };
            if (index < gpr.len) return .{ .reg = gpr[index] };
        }
        const base: usize = if (p.abi == .win64) 40 else if (p.abi == .sysv) 8 else 0;
        defer p.spilled += 1;
        return .{ .stack = base + p.spilled * 8 };
    }
};
