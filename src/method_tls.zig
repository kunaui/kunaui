const std = @import("std");
const mem = std.mem;
const Binding = @import("segment.zig").Binding;
const source = @import("method_source.zig");

pub const Runtime = enum { none, android, ios };

pub fn detect(code: []const u8, ios: bool) !Runtime {
    var i: usize = 0;
    while (i < code.len) {
        if (try @import("method_compile.zig").skip(code, i)) |end| {
            i = end;
            continue;
        }
        const start = i;
        while (i < code.len and (std.ascii.isAlphanumeric(code[i]) or code[i] == '_')) i += 1;
        if (i == start) {
            i += 1;
            continue;
        }
        const word = code[start..i];
        if (mem.eql(u8, word, "_Thread_local") or mem.eql(u8, word, "thread_local") or mem.eql(u8, word, "__thread")) return if (ios) .ios else .android;
    }
    return .none;
}

pub fn bindings(a: mem.Allocator, code: []const u8, base: u64, runtime: Runtime) ![]const Binding {
    const explicit = try source.bindings(a, code, base);
    if (runtime == .none) return explicit;
    const library: []const u8 = if (runtime == .ios) "/usr/lib/libSystem.B.dylib" else "libc.so";
    var list: std.ArrayList(Binding) = .empty;
    try list.appendSlice(a, explicit);
    outer: for ([_][]const u8{ "pthread_key_create", "pthread_getspecific", "pthread_setspecific", "malloc", "free", "abort" }) |symbol| {
        for (explicit) |b| if (mem.eql(u8, b.symbol, symbol)) continue :outer;
        try list.append(a, .{ .library = library, .symbol = symbol, .offset = base + list.items.len * 8 });
    }
    return list.items;
}

// Clang -femulated-tls emits a four-word descriptor per variable. Publish the
// key only after creation. The descriptor's third word is initially zero.
pub const support =
    \\
    \\#line 1 "<TLS>"
    \\#ifdef __APPLE__
    \\typedef unsigned long __k_key;
    \\#else
    \\typedef unsigned int __k_key;
    \\#endif
    \\extern int pthread_key_create(__k_key *, void (*)(void *));
    \\extern void *pthread_getspecific(__k_key);
    \\extern int pthread_setspecific(__k_key, const void *);
    \\extern void *malloc(size_t);
    \\extern void free(void *);
    \\extern void abort(void) __attribute__((noreturn));
    \\struct __k_tls { size_t size, alignment, state; const unsigned char *initial; };
    \\static void __k_release(void *block) { free(block); }
    \\__attribute__((visibility("hidden"))) void *__emutls_get_address(struct __k_tls *d) {
    \\    size_t state;
    \\    while ((state = __atomic_load_n(&d->state, __ATOMIC_ACQUIRE)) < 2) {
    \\        if (state || !__atomic_compare_exchange_n(&d->state, &state, 1, 0, __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) continue;
    \\        __k_key key;
    \\        if (pthread_key_create(&key, __k_release)) abort();
    \\        state = (size_t)key + 2;
    \\        __atomic_store_n(&d->state, state, __ATOMIC_RELEASE);
    \\        break;
    \\    }
    \\    __k_key key = state - 2;
    \\    unsigned char *raw = pthread_getspecific(key);
    \\    int first = raw == NULL;
    \\    size_t mask = d->alignment - 1;
    \\    if (first) {
    \\        if (mask > (size_t)-1 - d->size) abort();
    \\        raw = malloc(d->size + mask);
    \\        if (!raw) abort();
    \\    }
    \\    unsigned char *block = (void *)(((uintptr_t)raw + mask) & ~mask);
    \\    if (first) {
    \\        for (size_t i = 0; i < d->size; ++i) block[i] = d->initial ? d->initial[i] : 0;
    \\        if (pthread_setspecific(key, raw)) abort();
    \\    }
    \\    return block;
    \\}
    \\
;
