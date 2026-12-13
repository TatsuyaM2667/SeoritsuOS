//! ダンスのフォルダの中の、体とは別のファイルになっている VMD(表情・リップ・目線・動作補助)から、重ねて使うものを選ぶ。
//! 同じ中身のモデル違い(ウィンクの名前だけ違う、「え」が無いモデル用など)がいっしょに配られていることが多いので、
//! いまのモデルにいちばん合う版だけを使い、補い合うもの(表情とリップ)は両方使う
const std = @import("std");

pub const Part = struct {
    /// 動きのあるモーフ・骨の名前のうち、モデルにあるもの
    hits: []const []const u8,
    /// モデルに無いものの数
    missing: usize = 0,
    keys: usize = 0,
    path: []const u8 = "",
};

/// 使うものの番号を、優先する順に(前のものが持つ名前は、後のものからは取らない)
pub fn choose(a: std.mem.Allocator, parts: []const Part) ![]usize {
    const order = try a.alloc(usize, parts.len);
    for (order, 0..) |*o, i| o.* = i;
    std.mem.sort(usize, order, parts, better);
    var out = std.ArrayListUnmanaged(usize){};
    var have = std.StringHashMap(void).init(a);
    for (order) |i| {
        const p = parts[i];
        var shared: usize = 0;
        for (p.hits) |n| shared += @intFromBool(have.contains(n));
        if (p.hits.len == 0 or shared * 2 >= p.hits.len) continue; // 半分以上が同じ名前なら、同じ中身の別の版
        for (p.hits) |n| try have.put(n, {});
        try out.append(a, i);
    }
    return out.items;
}

fn better(parts: []const Part, x: usize, y: usize) bool {
    const p = parts[x];
    const q = parts[y];
    if (p.hits.len != q.hits.len) return p.hits.len > q.hits.len;
    if (p.missing != q.missing) return p.missing < q.missing;
    const dp = std.mem.count(u8, p.path, "/");
    const dq = std.mem.count(u8, q.path, "/");
    if (dp != dq) return dp < dq; // サブフォルダには前の版・おまけが入っていることが多い
    if (p.keys != q.keys) return p.keys > q.keys;
    if (p.path.len != q.path.len) return p.path.len < q.path.len;
    return std.mem.lessThan(u8, p.path, q.path);
}

/// モデルによって名前の違う、同じ表情(前のものほど近い)
const ALIASES = [_][]const []const u8{
    &.{ "ウィンク2", "ウィンク２", "ｳｨﾝｸ2", "ｳｨﾝｸ２" },
    &.{ "ウィンク2右", "ウィンク２右", "ｳｨﾝｸ2右", "ｳｨﾝｸ２右" },
    &.{ "ウィンク右", "ｳｨﾝｸ右" },
    &.{ "ワ", "わ", "▲", "△", "ω□" },
    &.{ "△", "▲" },
    &.{ "∧", "^", "Λ" },
    &.{ "星目", "キラキラ目" },
    &.{ "頬染め", "照れ" },
    &.{ "口角広げ", "口幅広げる", "口横広げ" },
    &.{ "口角狭め", "口幅狭める" },
};

/// name の別名(無ければ空)。同じ名前もまじる
pub fn aliases(name: []const u8) []const []const u8 {
    for (ALIASES) |g| for (g) |n| if (std.mem.eql(u8, n, name)) return g;
    return &.{};
}

/// 2 人で踊るとき、その部品が a 役のものか(道の頭が長く一致する方。同じなら 2 人とも)
pub fn belongs(part: []const u8, a: []const u8, b: []const u8) bool {
    return (std.mem.indexOfDiff(u8, part, a) orelse part.len) >= (std.mem.indexOfDiff(u8, part, b) orelse part.len);
}

test "表情・リップの VMD を選ぶ" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 表情が 2 版(ウィンクの名前違い)・リップが 2 版(「え」の有る無し)。モデルには「ウィンク」と「え」がある
    const got = try choose(a, &.{
        .{ .hits = &.{ "まばたき", "笑い", "困る" }, .missing = 1, .keys = 900, .path = "d/b.vmd" },
        .{ .hits = &.{ "まばたき", "笑い", "困る", "ウィンク" }, .keys = 900, .path = "d/a.vmd" },
        .{ .hits = &.{ "あ", "い", "お" }, .keys = 3400, .path = "d/lip_no_e.vmd" },
        .{ .hits = &.{ "あ", "い", "え", "お" }, .keys = 3000, .path = "d/lip.vmd" },
        .{ .hits = &.{}, .missing = 5, .keys = 50, .path = "d/other.vmd" },
    });
    try t.expectEqual(@as(usize, 2), got.len);
    try t.expect((got[0] == 3 and got[1] == 1) or (got[0] == 1 and got[1] == 3));
    // 「え」が無いモデルなら、無いモデル用の方
    const no_e = try choose(a, &.{
        .{ .hits = &.{ "あ", "い", "お" }, .missing = 1, .keys = 3400, .path = "d/lip.vmd" },
        .{ .hits = &.{ "あ", "い", "お" }, .keys = 3000, .path = "d/lip_no_e.vmd" },
    });
    try t.expectEqualSlices(usize, &.{1}, no_e);
    try t.expectEqualStrings("ｳｨﾝｸ２右", aliases("ウィンク2右")[3]);
    try t.expectEqual(@as(usize, 0), aliases("まばたき").len);
    // 2 人: 役の名前・フォルダで分ける。どちらでもないものは 2 人とも
    try t.expect(belongs("/d/ミク_表情.vmd", "/d/ミク.vmd", "/d/テト.vmd"));
    try t.expect(!belongs("/d/ミク_表情.vmd", "/d/テト.vmd", "/d/ミク.vmd"));
    try t.expect(belongs("/d/lip.vmd", "/d/テト.vmd", "/d/ミク.vmd") and belongs("/d/lip.vmd", "/d/ミク.vmd", "/d/テト.vmd"));
}
