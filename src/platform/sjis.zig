// Shift-JIS(MMD のモーションの骨の名前)→ UTF-8。libc の iconv(musl・FreeBSD とも SHIFT_JIS を持つ)
const std = @import("std");
const c = @import("../c.zig");

/// a で確保して返す。15 バイトで切れて最後の 1 文字が半分のときは、その半分を落とす
pub fn toUtf8(a: std.mem.Allocator, in: []const u8) ![]u8 {
    const cd = c.iconv_open("UTF-8", "SHIFT_JIS");
    if (cd == @as(c.iconv_t, @ptrFromInt(std.math.maxInt(usize)))) return error.NoIconv;
    defer _ = c.iconv_close(cd);
    var src = in;
    while (true) {
        const out = try a.alloc(u8, src.len * 3 + 4);
        var ip: [*c]u8 = @constCast(src.ptr);
        var il: usize = src.len;
        var op: [*c]u8 = out.ptr;
        var ol: usize = out.len;
        if (c.iconv(cd, &ip, &il, &op, &ol) != std.math.maxInt(usize)) return a.realloc(out, out.len - ol);
        a.free(out);
        if (src.len == 0) return error.BadText;
        src = src[0 .. src.len - 1];
        _ = c.iconv(cd, null, null, null, null);
    }
}

test "Shift-JIS の骨の名前を UTF-8 に" {
    const t = std.testing;
    // 「センター」= 83 5A 83 93 83 5E 81 5B
    const s = try toUtf8(t.allocator, "\x83\x5a\x83\x93\x83\x5e\x81\x5b");
    defer t.allocator.free(s);
    try t.expectEqualStrings("センター", s);
    // 最後の 1 文字が半分(83 だけ)
    const h = try toUtf8(t.allocator, "\x83\x5a\x83");
    defer t.allocator.free(h);
    try t.expectEqualStrings("セ", h);
}
