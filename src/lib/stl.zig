// STL(バイナリ)の形を読む。色や UV は無く、三角形だけ。キャラクターの小道具(ピアノなど)に使う。
//   80 バイトの見出し・三角形の数(u32)・三角形ごとに 法線 3 + 頂点 9 の f32 と 2 バイトの属性
const std = @import("std");

pub const Mesh = struct {
    /// 頂点ごとに 位置 3 + 法線 3 の f32(三角形の頂点の順)
    verts: []f32,
    lo: [3]f32,
    hi: [3]f32,

    pub fn deinit(self: *Mesh, gpa: std.mem.Allocator) void {
        gpa.free(self.verts);
    }
};

pub const Error = error{ BadStl, OutOfMemory };

pub fn parse(gpa: std.mem.Allocator, data: []const u8) Error!Mesh {
    if (data.len < 84) return error.BadStl;
    const n = std.mem.readInt(u32, data[80..84], .little);
    // 文字の STL("solid …")は、数が合わないのでここで弾かれる
    if (n == 0 or @as(u64, n) * 50 + 84 > data.len) return error.BadStl;
    const verts = try gpa.alloc(f32, @as(usize, n) * 18);
    var lo = [3]f32{ std.math.inf(f32), std.math.inf(f32), std.math.inf(f32) };
    var hi = [3]f32{ -std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32) };
    for (0..n) |i| {
        var p: [3][3]f32 = undefined;
        for (0..3) |v| for (0..3) |k| {
            const o = 84 + i * 50 + 12 + v * 12 + k * 4;
            p[v][k] = @bitCast(std.mem.readInt(u32, data[o..][0..4], .little));
            lo[k] = @min(lo[k], p[v][k]);
            hi[k] = @max(hi[k], p[v][k]);
        };
        // 法線はファイルの値が 0 のものがあるので、辺から求める
        const u = [3]f32{ p[1][0] - p[0][0], p[1][1] - p[0][1], p[1][2] - p[0][2] };
        const w = [3]f32{ p[2][0] - p[0][0], p[2][1] - p[0][1], p[2][2] - p[0][2] };
        var nm = [3]f32{ u[1] * w[2] - u[2] * w[1], u[2] * w[0] - u[0] * w[2], u[0] * w[1] - u[1] * w[0] };
        const l = @sqrt(nm[0] * nm[0] + nm[1] * nm[1] + nm[2] * nm[2]);
        if (l > 0) for (&nm) |*x| {
            x.* /= l;
        };
        for (0..3) |v| {
            const dst = verts[(i * 3 + v) * 6 ..][0..6];
            dst[0..3].* = p[v];
            dst[3..6].* = nm;
        }
    }
    return .{ .verts = verts, .lo = lo, .hi = hi };
}

test "STL の三角形 1 つ" {
    var buf: [84 + 50]u8 = .{0} ** (84 + 50);
    std.mem.writeInt(u32, buf[80..84], 1, .little);
    const pts = [9]f32{ 0, 0, 0, 1, 0, 0, 0, 2, 0 };
    for (pts, 0..) |v, k| std.mem.writeInt(u32, buf[96 + k * 4 ..][0..4], @bitCast(v), .little);
    var m = try parse(std.testing.allocator, &buf);
    defer m.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 18), m.verts.len);
    try std.testing.expectEqual([3]f32{ 1, 2, 0 }, m.hi);
    try std.testing.expectEqual(@as(f32, 1), m.verts[5]); // 法線は +Z
    try std.testing.expectError(error.BadStl, parse(std.testing.allocator, buf[0..100]));
}
