const builtin = @import("builtin");

pub const Arch = enum { x86_64, arm64 };

/// The native slice is the only safe default for a Universal Mach-O. Other
/// platforms leave the field empty so the decompiler retains its normal policy.
pub fn native() ?Arch {
    if (builtin.os.tag != .macos) return null;
    return switch (builtin.cpu.arch) {
        .aarch64 => .arm64,
        .x86_64 => .x86_64,
        else => null,
    };
}
