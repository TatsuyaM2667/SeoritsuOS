// プロセス全体の memcpy / memmove / memset / memcmp / bcmp を差し替える(x86_64 だけ)。
//
// なぜ: Zig 0.13 が実行ファイルに付けるこれらは、1 バイトずつの素朴なループ。しかも弱いシンボルとして外へ見えるので、
// libc の速いものを使うはずの Mesa・mpv・FFmpeg まで、こちらを呼んでいた(動画の壁紙で、mpv の復号のスレッドの
// ユーザー側の時間の 3 割が memset)。main.zig から読むだけで効く(強いシンボルなので Zig のものより優先される)。
//
// 作り: 128 バイトまでは、前からと後ろからの読み書きを重ねて分岐だけで済ませる。長いものは 128 バイトずつ、
// 2KB 以上は rep movsb / stosb(ERMS のある CPU。書く前にキャッシュ行を読み込まないので、大きいほど速い)。
// ループには asm volatile を 1 つ挟む(コンパイラがループを memcpy の呼び出しに置き換えて、自分を呼び続けないように)
const std = @import("std");
const builtin = @import("builtin");

const V16 = @Vector(16, u8);
const V32 = @Vector(32, u8);
const V128 = @Vector(128, u8);
const REP_MIN = 2048;
const erms = builtin.cpu.arch == .x86_64 and std.Target.x86.featureSetHasAny(builtin.cpu.features, .{ .ermsb, .fsrm }); // Zen 3 以降は fsrm だけが付く

comptime {
    if (builtin.cpu.arch == .x86_64 and !builtin.is_test) {
        @export(copy, .{ .name = "memcpy" });
        @export(move, .{ .name = "memmove" });
        @export(fill, .{ .name = "memset" });
        @export(compare, .{ .name = "memcmp" });
        @export(compare, .{ .name = "bcmp" });
    }
}

inline fn ld(comptime T: type, p: [*]const u8) T {
    return @as(*align(1) const T, @ptrCast(p)).*;
}
inline fn sd(comptime T: type, p: [*]u8, v: T) void {
    @as(*align(1) T, @ptrCast(p)).* = v;
}
inline fn barrier() void {
    asm volatile ("" ::: "memory");
}

/// 128 バイトまで。全部読んでから書くので、重なっていてもよい
inline fn small(d: [*]u8, s: [*]const u8, n: usize) void {
    @setRuntimeSafety(false);
    inline for (.{ u64, V16, V32 }) |T| {
        const w = @sizeOf(T);
        if (n >= w and n <= w * 2) {
            const a = ld(T, s);
            const b = ld(T, s + n - w);
            sd(T, d, a);
            sd(T, d + n - w, b);
            return;
        }
    }
    if (n > 64) {
        const a = ld(V32, s);
        const b = ld(V32, s + 32);
        const e = ld(V32, s + n - 64);
        const f = ld(V32, s + n - 32);
        sd(V32, d, a);
        sd(V32, d + 32, b);
        sd(V32, d + n - 64, e);
        sd(V32, d + n - 32, f);
    } else if (n >= 4) {
        const a = ld(u32, s);
        const b = ld(u32, s + n - 4);
        sd(u32, d, a);
        sd(u32, d + n - 4, b);
    } else if (n >= 2) {
        const a = ld(u16, s);
        const b = ld(u16, s + n - 2);
        sd(u16, d, a);
        sd(u16, d + n - 2, b);
    } else if (n == 1) d[0] = s[0];
}

fn copy(d: [*]u8, s: [*]const u8, n: usize) callconv(.C) [*]u8 {
    @setRuntimeSafety(false);
    if (n <= 128) small(d, s, n) else if (erms and n >= REP_MIN) {
        // 3 つのレジスタは命令が書き換える。出力としても書かないと、d がそのまま残っていると思われる
        var d2 = d;
        var s2 = s;
        var n2 = n;
        asm volatile ("rep movsb"
            : [d2] "={rdi}" (d2),
              [s2] "={rsi}" (s2),
              [n2] "={rcx}" (n2),
            : [d] "{rdi}" (d),
              [s] "{rsi}" (s),
              [n] "{rcx}" (n),
            : "memory"
        );
    } else forward(d, s, n);
    return d;
}

/// 前から。d が s より前なら、重なっていてもよい(終わりの 128 バイトは先に読んでおく)
inline fn forward(d: [*]u8, s: [*]const u8, n: usize) void {
    @setRuntimeSafety(false);
    const tail = ld(V128, s + n - 128);
    var i: usize = 0;
    while (i + 128 < n) : (i += 128) {
        const v = ld(V128, s + i);
        sd(V128, d + i, v);
        barrier();
    }
    sd(V128, d + n - 128, tail);
}

fn move(d: [*]u8, s: [*]const u8, n: usize) callconv(.C) [*]u8 {
    @setRuntimeSafety(false);
    if (n <= 128) {
        small(d, s, n);
    } else if (@intFromPtr(d) -% @intFromPtr(s) >= n) {
        // 重なっていない(離れている)か、d が前。d のすぐ後ろに s があるときの rep movsb は遅いので使わない
        if (@intFromPtr(s) -% @intFromPtr(d) >= n) return copy(d, s, n);
        forward(d, s, n);
    } else {
        const front = ld(V128, s);
        var i = n;
        while (i > 128) : (i -= 128) {
            const v = ld(V128, s + i - 128);
            sd(V128, d + i - 128, v);
            barrier();
        }
        sd(V128, d, front);
    }
    return d;
}

fn fill(d: [*]u8, c: c_int, n: usize) callconv(.C) [*]u8 {
    @setRuntimeSafety(false);
    const b: u8 = @truncate(@as(c_uint, @bitCast(c)));
    if (n < 16) {
        const w = @as(u64, b) *% 0x0101010101010101;
        if (n >= 8) {
            sd(u64, d, w);
            sd(u64, d + n - 8, w);
        } else if (n >= 4) {
            sd(u32, d, @truncate(w));
            sd(u32, d + n - 4, @truncate(w));
        } else if (n > 0) {
            d[0] = b;
            d[n / 2] = b;
            d[n - 1] = b;
        }
    } else if (n <= 32) {
        const v: V16 = @splat(b);
        sd(V16, d, v);
        sd(V16, d + n - 16, v);
    } else if (erms and n >= REP_MIN) {
        var d2 = d;
        var n2 = n;
        asm volatile ("rep stosb"
            : [d2] "={rdi}" (d2),
              [n2] "={rcx}" (n2),
            : [d] "{rdi}" (d),
              [b] "{al}" (b),
              [n] "{rcx}" (n),
            : "memory"
        );
    } else {
        const v: V32 = @splat(b);
        var i: usize = 0;
        while (i + 32 < n) : (i += 32) {
            sd(V32, d + i, v);
            barrier();
        }
        sd(V32, d + n - 32, v);
    }
    return d;
}

fn compare(a: [*]const u8, b: [*]const u8, n: usize) callconv(.C) c_int {
    @setRuntimeSafety(false);
    var i: usize = 0;
    while (i + 32 <= n) : (i += 32) {
        const ne: u32 = @bitCast(ld(V32, a + i) != ld(V32, b + i));
        if (ne != 0) return at(a, b, i + @ctz(ne));
    }
    while (i + 8 <= n) : (i += 8) {
        const x = ld(u64, a + i) ^ ld(u64, b + i);
        if (x != 0) return at(a, b, i + @ctz(x) / 8);
    }
    while (i < n) : (i += 1) {
        if (a[i] != b[i]) return at(a, b, i);
        barrier();
    }
    return 0;
}

inline fn at(a: [*]const u8, b: [*]const u8, i: usize) c_int {
    @setRuntimeSafety(false);
    return @as(c_int, a[i]) - b[i];
}

test "どの長さ・ずれ・重なり方でも、1 バイトずつ書いたのと同じで、外へはみ出さない" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    const t = std.testing;
    const N = 6000;
    const a = t.allocator;
    const src = try a.alloc(u8, N);
    defer a.free(src);
    const got = try a.alloc(u8, N);
    defer a.free(got);
    const want = try a.alloc(u8, N);
    defer a.free(want);
    var rng = std.Random.DefaultPrng.init(5);
    const r = rng.random();
    r.bytes(src);
    const eql = std.mem.eql;
    for (0..700) |k| {
        const n = if (k < 400) k else 1900 + r.uintLessThan(usize, 2600);
        for (0..12) |_| {
            const x = r.uintLessThan(usize, 100);
            const y = r.uintLessThan(usize, 100);
            // 写す
            for (got, want, 0..) |*g, *w, i| {
                g.* = @truncate(i *% 7);
                w.* = g.*;
            }
            for (0..n) |i| want[y + i] = src[x + i];
            try t.expect(copy(got.ptr + y, src.ptr + x, n) == got.ptr + y);
            try t.expect(eql(u8, got, want));
            // 重なったまま動かす(前へも後ろへも、近くへも遠くへも)
            const far = r.uintLessThan(usize, if (r.boolean()) 40 else 1200);
            const p = 200 + (if (r.boolean()) far else 0);
            const q = 200 + (if (p == 200) far else 0);
            for (0..n) |i| want[q + i] = got[p + i];
            _ = move(got.ptr + q, got.ptr + p, n);
            try t.expect(eql(u8, got, want));
            // 埋める
            const v = r.int(u8);
            for (0..n) |i| want[x + i] = v;
            _ = fill(got.ptr + x, v, n);
            try t.expect(eql(u8, got, want));
            // 比べる
            try t.expectEqual(@as(c_int, 0), compare(got.ptr, want.ptr, n));
            if (n > 0) {
                const i = r.uintLessThan(usize, n);
                want[i] +%= 1 + r.uintLessThan(u8, 255);
                const j = i + r.uintLessThan(usize, n - i); // 最初に違う所だけで決まる
                if (j != i) want[j] +%= 1;
                try t.expectEqual(got[i] < want[i], compare(got.ptr, want.ptr, n) < 0);
                try t.expect(compare(got.ptr, want.ptr, n) != 0);
            }
        }
    }
}
