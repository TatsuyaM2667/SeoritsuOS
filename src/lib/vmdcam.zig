//! VMD のカメラのモーション(視点の位置・向き・画角)を読み、時刻の視点を取り出す。
//! 座標は MMD のまま(左手系。キャラクターは -Z を向いて原点に立つ。背丈 160cm が 20)
const std = @import("std");

pub const Pose = struct {
    /// 見ている所
    target: [3]f32 = .{ 0, 10, 0 },
    /// 向き(ラジアン。X 見下ろし・Y 横へ回る・Z 傾き)
    rot: [3]f32 = .{ 0, 0, 0 },
    /// 見ている所からの距離(ファイルの中の距離は負で手前なので、符号を変えて持つ)
    dist: f32 = 45,
    /// 縦の画角(度)
    fov: f32 = 30,
};

pub const Key = struct {
    frame: u32,
    pose: Pose,
    /// 補間の曲線: X・Y・Z・回転・距離・画角ごとに x1 x2 y1 y2(0 … 127)
    curve: [6][4]u8,
};

const REC = 61;

/// カメラだけの VMD か(踊りの VMD に camera という名前が付いていることも、その逆もあるので、中身で見る)。
/// head: ファイルの先頭。骨のキーが無く、カメラのキーがあれば、カメラの数が書いてある位置を返す
pub fn countPos(head: []const u8) ?u64 {
    if (head.len < 58 or !std.mem.startsWith(u8, head, "Vocaloid Motion Data")) return null;
    if (rd(head, 50) != 0) return null;
    return 58 + @as(u64, rd(head, 54)) * 23;
}

pub fn parse(a: std.mem.Allocator, data: []const u8) ![]Key {
    const at: usize = @intCast(countPos(data) orelse return error.NotCamera);
    if (at + 4 > data.len) return error.NotCamera;
    const n: usize = rd(data, at);
    if (n == 0 or n > (data.len - at - 4) / REC) return error.NotCamera;
    const keys = try a.alloc(Key, n);
    for (keys, 0..) |*k, i| {
        const r = data[at + 4 + i * REC ..][0..REC];
        k.* = .{
            .frame = rd(r, 0),
            .pose = .{
                .dist = -rf(r, 4),
                .target = .{ rf(r, 8), rf(r, 12), rf(r, 16) },
                .rot = .{ rf(r, 20), rf(r, 24), rf(r, 28) },
                .fov = @floatFromInt(std.math.clamp(rd(r, 56), 1, 125)),
            },
            .curve = @bitCast(r[32..56].*),
        };
        for (k.pose.target ++ k.pose.rot ++ [1]f32{k.pose.dist}) |v| if (!std.math.isFinite(v)) return error.NotCamera;
    }
    std.mem.sort(Key, keys, {}, struct {
        fn lt(_: void, x: Key, y: Key) bool {
            return x.frame < y.frame;
        }
    }.lt);
    return keys;
}

/// フレーム f の視点。隣のフレームへの移動は場面の切り替え(カット)なので、間を補わずに跳ぶ
pub fn sample(keys: []const Key, f: f32) Pose {
    if (keys.len == 0) return .{};
    var lo: usize = 0;
    var hi: usize = keys.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (@as(f32, @floatFromInt(keys[mid].frame)) <= f) lo = mid + 1 else hi = mid;
    }
    if (lo == 0) return keys[0].pose;
    const k0 = keys[lo - 1];
    if (lo == keys.len or keys[lo].frame - k0.frame <= 1) return k0.pose;
    const k1 = keys[lo];
    const x = (f - @as(f32, @floatFromInt(k0.frame))) / @as(f32, @floatFromInt(k1.frame - k0.frame));
    var p: Pose = undefined;
    for (0..3) |i| p.target[i] = mix(k0.pose.target[i], k1.pose.target[i], bezier(k1.curve[i], x));
    const r = bezier(k1.curve[3], x);
    for (0..3) |i| p.rot[i] = mix(k0.pose.rot[i], k1.pose.rot[i], r);
    p.dist = mix(k0.pose.dist, k1.pose.dist, bezier(k1.curve[4], x));
    p.fov = mix(k0.pose.fov, k1.pose.fov, bezier(k1.curve[5], x));
    return p;
}

/// 名前に書いてある、合わせたモデルの身長(「camera-160cm」など)。無ければ null
pub fn heightOf(name: []const u8) ?f32 {
    const at = std.ascii.indexOfIgnoreCase(name, "cm") orelse return null;
    var s = at;
    while (s > 0 and std.ascii.isDigit(name[s - 1])) s -= 1;
    const v = std.fmt.parseInt(u16, name[s..at], 10) catch return null;
    return if (v >= 80 and v <= 250) @floatFromInt(v) else null;
}

fn mix(a: f32, b: f32, t: f32) f32 {
    return a + (b - a) * t;
}

fn rd(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .little);
}

fn rf(b: []const u8, at: usize) f32 {
    return @bitCast(rd(b, at));
}

fn bezier(c: [4]u8, x: f32) f32 {
    const x1 = @as(f32, @floatFromInt(c[0])) / 127;
    const x2 = @as(f32, @floatFromInt(c[1])) / 127;
    const y1 = @as(f32, @floatFromInt(c[2])) / 127;
    const y2 = @as(f32, @floatFromInt(c[3])) / 127;
    if (c[0] == c[2] and c[1] == c[3]) return x;
    var lo: f32 = 0;
    var hi: f32 = 1;
    for (0..20) |_| {
        const s = (lo + hi) / 2;
        if (cubic(x1, x2, s) < x) lo = s else hi = s;
    }
    return cubic(y1, y2, lo);
}

fn cubic(p1: f32, p2: f32, s: f32) f32 {
    const u = 1 - s;
    return 3 * u * u * s * p1 + 3 * u * s * s * p2 + s * s * s;
}

test "カメラの VMD: 補間・カット・身長の名前" {
    const t = std.testing;
    var buf = std.ArrayList(u8).init(t.allocator);
    defer buf.deinit();
    const w = buf.writer();
    var head = [_]u8{0} ** 50;
    @memcpy(head[0..25], "Vocaloid Motion Data 0002");
    try w.writeAll(&head);
    for ([_]u32{ 0, 1 }) |v| try w.writeInt(u32, v, .little); // 骨 0・表情 1(飛ばせるか)
    try w.writeByteNTimes(0, 23);
    try w.writeInt(u32, 3, .little);
    // 0 → 10 フレームでなめらかに、10 → 11 でカット。順番は逆に書く
    for ([_]u32{ 11, 10, 0 }, [_]f32{ 100, 20, 0 }) |fr, x| {
        try w.writeInt(u32, fr, .little);
        for ([_]f32{ -45, x, 10, 0, 0, x, 0 }) |v| try w.writeInt(u32, @bitCast(v), .little);
        for (0..6) |_| try w.writeAll(&.{ 20, 107, 20, 107 });
        try w.writeInt(u32, 30, .little);
        try w.writeByte(0);
    }
    const keys = try parse(t.allocator, buf.items);
    defer t.allocator.free(keys);
    try t.expectEqual(@as(f32, 45), sample(keys, 5).dist);
    try t.expectApproxEqAbs(@as(f32, 10), sample(keys, 5).target[0], 1e-4);
    try t.expectEqual(@as(f32, 20), sample(keys, 10.7).target[0]);
    try t.expectEqual(@as(f32, 100), sample(keys, 11).rot[1]);
    try t.expectEqual(@as(f32, 100), sample(keys, 999).target[0]);
    // 途中で切れたファイル・踊りの VMD は読まない
    try t.expectError(error.NotCamera, parse(t.allocator, buf.items[0 .. buf.items.len - 1]));
    buf.items[50] = 1;
    try t.expectError(error.NotCamera, parse(t.allocator, buf.items));
    try t.expectEqual(@as(?f32, 178), heightOf("カメラ（178cmくらい）.vmd"));
    try t.expectEqual(@as(?f32, null), heightOf("camera.vmd"));
}
