//! VMD の IK のオン・オフ(ファイルのいちばん後ろ)を読む。モーションキャプチャなど、足を骨の回転(FK)で動かすモーションは
//! 足ＩＫ をオフにしてあり、IK を解くと足がその場に引き戻されて下半身が崩れる
const std = @import("std");

pub const Key = struct {
    frame: u32,
    /// IK の骨の名前(Shift-JIS のまま。data を指す)
    name: []const u8,
    on: bool,
};

/// 骨・表情・カメラ・照明・影の 1 件の大きさ(この順に「数 u32 + 中身」が並ぶ)
const SECTIONS = [_]usize{ 111, 23, 61, 28, 9 };

/// フレームの順に返す。古い形式で無い・途中で切れているものは、読めた所まで(無ければ空 = いつもオン)
pub fn parse(a: std.mem.Allocator, data: []const u8) ![]Key {
    var out = std.ArrayListUnmanaged(Key){};
    errdefer out.deinit(a);
    var p: usize = 50;
    for (SECTIONS) |size| {
        const n = count(data, &p) orelse return out.toOwnedSlice(a);
        if (n > (data.len - p) / size) return out.toOwnedSlice(a);
        p += n * size;
    }
    const frames = count(data, &p) orelse return out.toOwnedSlice(a);
    read: for (0..frames) |_| {
        if (data.len - p < 5) break;
        const frame = std.mem.readInt(u32, data[p..][0..4], .little);
        p += 5; // フレームと、モデルの表示・非表示(使わない)
        const n = count(data, &p) orelse break;
        for (0..n) |_| {
            if (data.len - p < 21) break :read;
            try out.append(a, .{ .frame = frame, .name = std.mem.sliceTo(data[p..][0..20], 0), .on = data[p + 20] != 0 });
            p += 21;
        }
    }
    std.mem.sort(Key, out.items, {}, struct {
        fn lt(_: void, x: Key, y: Key) bool {
            return x.frame < y.frame;
        }
    }.lt);
    return out.toOwnedSlice(a);
}

fn count(data: []const u8, p: *usize) ?usize {
    if (data.len < p.* + 4) return null;
    defer p.* += 4;
    return std.mem.readInt(u32, data[p.*..][0..4], .little);
}

test "VMD の IK のオン・オフ" {
    const t = std.testing;
    var buf = std.ArrayList(u8).init(t.allocator);
    defer buf.deinit();
    const w = buf.writer();
    try w.writeByteNTimes(0, 50);
    for (SECTIONS) |size| { // 1 件ずつ入れて、飛ばせるか
        try w.writeInt(u32, 1, .little);
        try w.writeByteNTimes(0xff, size);
    }
    const no_ik = buf.items.len;
    try w.writeInt(u32, 2, .little);
    for ([_]u32{ 90, 0 }, [_]u8{ 1, 0 }) |fr, on| { // 順番は逆に書く
        try w.writeInt(u32, fr, .little);
        try w.writeByte(1);
        try w.writeInt(u32, 1, .little);
        try w.writeAll("leg" ++ "\x00" ** 17);
        try w.writeByte(on);
    }
    const keys = try parse(t.allocator, buf.items);
    defer t.allocator.free(keys);
    try t.expectEqual(@as(usize, 2), keys.len);
    try t.expectEqualStrings("leg", keys[0].name);
    try t.expect(keys[0].frame == 0 and !keys[0].on and keys[1].frame == 90 and keys[1].on);
    // どこで切れていても落ちない。IK の所が無ければ空
    for (0..buf.items.len) |n| {
        const k = try parse(t.allocator, buf.items[0..n]);
        defer t.allocator.free(k);
        if (n <= no_ik) try t.expectEqual(@as(usize, 0), k.len);
    }
}
