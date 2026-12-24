// 気象庁ホームページの「今の状態」のデータ(bosai の JSON と防災情報 XML の一覧)を読む。オペレーションスペースの「日本」用。
// 言葉(警報の名前・噴火警戒レベル・津波の区分)は気象庁のままにして、ここでは段階と場所だけを取り出す。
// ame-nippon が Live にまとめて 1 行の JSON で送り、ame-shell が同じ型で受け取る。
const std = @import("std");
const hazard = @import("hazard.zig");
const V = std.json.Value;

pub const Live = struct {
    k: []const u8 = "live",
    /// 作った時刻と、取れなかった情報源があるときの、そのいちばん古い時刻(UNIX 秒。全部新しければ 0)
    t: i64 = 0,
    stale: i64 = 0,
    warn: []const Warn = &.{},
    quake: []const Quake = &.{},
    tsunami: ?Tsunami = null,
    volcano: []const Volcano = &.{},
    erupt: []const Erupt = &.{},
};
/// 府県予報区 1 つの警報。at = 地域の番号(geo.bin の地域の並び)とその段階
pub const Warn = struct { name: []const u8, text: []const u8, lv: u8, t: i64, x: f32, z: f32, at: []const [2]u16 };
/// 地震。c = 市区町村(x・z・震度の段階 1〜9)
pub const Quake = struct { id: []const u8, name: []const u8, t: i64, x: f32, z: f32, dep: f32, mag: []const u8, max: u8, c: []const [3]f32 };
/// 出ている津波予報。at = 津波予報区の番号と段階(0 = 若干の海面変動 … 3 = 大津波警報)
pub const Tsunami = struct { id: []const u8, name: []const u8, text: []const u8, lv: u8, t: i64, at: []const [2]u16 };
pub const Volcano = struct { name: []const u8, text: []const u8, lv: u8, t: i64, x: f32, z: f32 };
pub const Erupt = struct { name: []const u8, text: []const u8, t: i64, x: f32, z: f32 };

fn get(v: V, k: []const u8) ?V {
    return if (v == .object) v.object.get(k) else null;
}
fn text(v: ?V) []const u8 {
    const x = v orelse return "";
    return if (x == .string) x.string else "";
}
fn list(v: ?V) []const V {
    const x = v orelse return &.{};
    return if (x == .array) x.array.items else &.{};
}
fn has(s: []const u8, w: []const u8) bool {
    return std.mem.indexOf(u8, s, w) != null;
}

// ---------------------------------------------------------------------------
// 警報(2026 年の新しい区分。段階 2 = 注意報、3 = 警報、4 = 危険警報、5 = 特別警報)
// ---------------------------------------------------------------------------

pub const Kind = struct { lv: u8, name: []const u8 };
/// 気象庁の種類の番号 → 段階と名前。知らない番号は null
pub fn kindOf(code: u8) ?Kind {
    return switch (code) {
        2 => .{ .lv = 3, .name = "暴風雪警報" },
        3 => .{ .lv = 3, .name = "レベル３大雨警報" },
        5 => .{ .lv = 3, .name = "暴風警報" },
        6 => .{ .lv = 3, .name = "大雪警報" },
        7 => .{ .lv = 3, .name = "波浪警報" },
        8 => .{ .lv = 3, .name = "レベル３高潮警報" },
        9 => .{ .lv = 3, .name = "レベル３土砂災害警報" },
        43 => .{ .lv = 4, .name = "レベル４大雨危険警報" },
        48 => .{ .lv = 4, .name = "レベル４高潮危険警報" },
        49 => .{ .lv = 4, .name = "レベル４土砂災害危険警報" },
        32 => .{ .lv = 5, .name = "暴風雪特別警報" },
        33 => .{ .lv = 5, .name = "レベル５大雨特別警報" },
        35 => .{ .lv = 5, .name = "暴風特別警報" },
        36 => .{ .lv = 5, .name = "大雪特別警報" },
        37 => .{ .lv = 5, .name = "波浪特別警報" },
        38 => .{ .lv = 5, .name = "レベル５高潮特別警報" },
        39 => .{ .lv = 5, .name = "レベル５土砂災害特別警報" },
        10, 12...17, 19...26, 29 => .{ .lv = 2, .name = "注意報" },
        else => null,
    };
}

/// 地域 1 つに今出ているもの。kinds = 種類の番号のビット
pub const Active = struct { area: u32, lv: u8, kinds: u64, t: i64 };

/// warning/data/r8/map.json: 発表官署と種類ごとの電文の集まり。地域ごとに、今出ているものへまとめる
pub fn parseWarnings(a: std.mem.Allocator, js: []const u8) ![]Active {
    const root = try std.json.parseFromSliceLeaky(V, a, js, .{});
    if (root != .array) return error.BadWarnings;
    // 同じ地域・同じ種類の電文は、新しいものだけを使う
    const Key = struct { area: u32, ty: u64 };
    var latest = std.AutoArrayHashMap(Key, struct { t: i64, kinds: u64 }).init(a);
    for (root.array.items) |r| {
        const t = hazard.parseIso(text(get(r, "reportDatetime")));
        const ty = std.hash.Wyhash.hash(0, text(get(r, "dataTypeCode")));
        for (list(get(get(r, "warning") orelse continue, "class10Items"))) |it| {
            const area = std.fmt.parseInt(u32, text(get(it, "areaCode")), 10) catch continue;
            var kinds: u64 = 0;
            for (list(get(it, "kinds"))) |k| {
                const code = std.fmt.parseInt(u8, text(get(k, "code")), 10) catch continue;
                if (code < 64 and kindOf(code) != null and !std.mem.eql(u8, text(get(k, "status")), "解除")) kinds |= @as(u64, 1) << @intCast(code);
            }
            const e = try latest.getOrPut(.{ .area = area, .ty = ty });
            if (!e.found_existing or t > e.value_ptr.t) {
                e.value_ptr.* = .{ .t = t, .kinds = kinds };
            } else if (t == e.value_ptr.t) e.value_ptr.kinds |= kinds;
        }
    }
    var out = std.AutoArrayHashMap(u32, Active).init(a);
    for (latest.keys(), latest.values()) |k, v| {
        if (v.kinds == 0) continue;
        const e = try out.getOrPut(k.area);
        if (!e.found_existing) e.value_ptr.* = .{ .area = k.area, .lv = 0, .kinds = 0, .t = 0 };
        e.value_ptr.kinds |= v.kinds;
        e.value_ptr.t = @max(e.value_ptr.t, v.t);
        for (0..64) |c| if (v.kinds >> @intCast(c) & 1 == 1) {
            e.value_ptr.lv = @max(e.value_ptr.lv, kindOf(@intCast(c)).?.lv);
        };
    }
    return out.values();
}

/// 警報以上の名前を、重いものから「・」でつなぐ
pub fn warnText(a: std.mem.Allocator, kinds: u64) ![]u8 {
    var s = std.ArrayList(u8).init(a);
    var lv: u8 = 5;
    while (lv >= 3) : (lv -= 1) for (0..64) |c| if (kinds >> @intCast(c) & 1 == 1) {
        const k = kindOf(@intCast(c)) orelse continue;
        if (k.lv != lv) continue;
        if (s.items.len > 0) try s.appendSlice("・");
        try s.appendSlice(k.name);
    };
    return s.items;
}

// ---------------------------------------------------------------------------
// 地震
// ---------------------------------------------------------------------------

/// 震度の段階(1〜9 = 震度 1・2・3・4・5弱・5強・6弱・6強・7)。分からないものは 0
pub fn shindo(s: []const u8) u8 {
    for ([_][]const u8{ "1", "2", "3", "4", "5-", "5+", "6-", "6+", "7" }, 1..) |x, i| if (std.mem.eql(u8, s, x)) return @intCast(i);
    return 0;
}
pub fn shindoName(i: u8) []const u8 {
    return switch (i) {
        1 => "1",
        2 => "2",
        3 => "3",
        4 => "4",
        5 => "5弱",
        6 => "5強",
        7 => "6弱",
        8 => "6強",
        9 => "7",
        else => "",
    };
}

/// "+38.2+141.6-60000/" → 緯度・経度・深さ(km。書かれていなければ負)
pub fn cod(s: []const u8) ?[3]f32 {
    var v = [3]f32{ 0, 0, -1 };
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len and (s[i] == '+' or s[i] == '-') and n < 3) : (n += 1) {
        var e = i + 1;
        while (e < s.len and (std.ascii.isDigit(s[e]) or s[e] == '.')) e += 1;
        const x = std.fmt.parseFloat(f32, s[i..e]) catch return null;
        v[n] = if (n == 2) -x / 1000 else x;
        i = e;
    }
    return if (n >= 2) v else null;
}

pub const RawQuake = struct { id: []const u8, name: []const u8, t: i64, at: [3]f32, mag: []const u8, max: u8, c: []const struct { code: u32, v: u8 } };

/// quake/data/list.json(新しい順)。同じ地震の電文がいくつもあるので、震源と震度のそろった、いちばん新しいもの 1 つに
pub fn parseQuakes(a: std.mem.Allocator, js: []const u8, since: i64) ![]RawQuake {
    const root = try std.json.parseFromSliceLeaky(V, a, js, .{});
    if (root != .array) return error.BadQuakes;
    var done = std.StringArrayHashMap(void).init(a);
    var out = std.ArrayList(RawQuake).init(a);
    for (root.array.items) |q| {
        const id = text(get(q, "eid"));
        if (id.len == 0 or done.contains(id)) continue;
        if (has(text(get(q, "ift")), "取消")) {
            try done.put(id, {});
            continue;
        }
        const t = hazard.parseIso(text(get(q, "at")));
        const at = cod(text(get(q, "cod"))) orelse continue;
        const max = shindo(text(get(q, "maxi")));
        if (max == 0 or t < since) continue;
        try done.put(id, {});
        var c = std.ArrayList(std.meta.Elem(@TypeOf(@as(RawQuake, undefined).c))).init(a);
        for (list(get(q, "int"))) |p| for (list(get(p, "city"))) |m| {
            const v = shindo(text(get(m, "maxi")));
            if (v > 0) try c.append(.{ .code = std.fmt.parseInt(u32, text(get(m, "code")), 10) catch continue, .v = v });
        };
        try out.append(.{ .id = id, .name = text(get(q, "anm")), .t = t, .at = at, .mag = text(get(q, "mag")), .max = max, .c = c.items });
    }
    return out.items;
}

// ---------------------------------------------------------------------------
// 津波
// ---------------------------------------------------------------------------

/// tsunami/data/list.json: いちばん新しい電文で出ているもの。解除・取消・2 日より古いものは null
pub fn parseTsunami(a: std.mem.Allocator, js: []const u8, now: i64) !?Tsunami {
    const root = try std.json.parseFromSliceLeaky(V, a, js, .{});
    if (root != .array) return error.BadTsunami;
    var best: ?V = null;
    var bt: i64 = 0;
    for (root.array.items) |e| {
        // 沖合や沿岸で観測した高さの電文には、区分が付かない
        if (list(get(e, "kind")).len == 0 and !has(text(get(e, "ift")), "取消")) continue;
        const t = hazard.parseIso(text(get(e, "rdt")));
        if (t > bt) {
            bt = t;
            best = e;
        }
    }
    const e = best orelse return null;
    if (now - bt > 2 * 86400 or has(text(get(e, "ift")), "取消")) return null;
    var at = std.ArrayList([2]u16).init(a);
    var top: u8 = 0;
    var name: []const u8 = "";
    for (list(get(e, "kind"))) |k| {
        const s = text(get(k, "kind"));
        const lv: u8 = if (has(s, "解除") or has(s, "津波なし")) continue else if (has(s, "大津波警報")) 3 else if (has(s, "津波警報")) 2 else if (has(s, "津波注意報")) 1 else if (has(s, "若干")) 0 else continue;
        if (name.len == 0 or lv > top) name = s;
        top = @max(top, lv);
        try at.append(.{ std.fmt.parseInt(u16, text(get(k, "code")), 10) catch continue, lv });
    }
    // 「若干の海面変動」は 1 日で消す(解除の電文は出ない)
    if (at.items.len == 0 or (top == 0 and now - bt > 86400)) return null;
    return .{ .id = text(get(e, "eid")), .name = text(get(e, "anm")), .text = name, .lv = top, .t = bt, .at = at.items };
}

// ---------------------------------------------------------------------------
// 火山
// ---------------------------------------------------------------------------

pub const Mount = struct { code: []const u8, name: []const u8, lat: f64, lon: f64 };

/// volcano/const/volcano_list.json
pub fn parseMounts(a: std.mem.Allocator, js: []const u8) ![]Mount {
    const root = try std.json.parseFromSliceLeaky(V, a, js, .{});
    if (root != .array) return error.BadMounts;
    var out = std.ArrayList(Mount).init(a);
    for (root.array.items) |m| {
        const ll = list(get(m, "latlon"));
        if (ll.len < 2) continue;
        try out.append(.{
            .code = text(get(m, "code")),
            .name = text(get(m, "name_jp")),
            .lat = std.fmt.parseFloat(f64, text(ll[0])) catch continue,
            .lon = std.fmt.parseFloat(f64, text(ll[1])) catch continue,
        });
    }
    return out.items;
}

/// 噴火警報の段階の番号(12〜15 = レベル 2〜5、22・23・24 = レベルの無い火山、35・36 = 海底火山)→ 2〜5。平常は 0
fn volcanoLevel(code: []const u8) u8 {
    const n = std.fmt.parseInt(u8, code, 10) catch return 0;
    return switch (n) {
        12...15 => n - 10,
        22 => 2,
        23, 24 => 3,
        25 => 5,
        36 => 2,
        else => 0,
    };
}

// ---------------------------------------------------------------------------
// 火山の監視カメラ(www.data.jma.go.jp/vois/data/obs/volcam)
// ---------------------------------------------------------------------------

/// カメラ 1 台。v = 番号(100 で割ると火山の番号)、name = 置いてある所、m = 火山
pub const Cam = struct { v: u32, name: []const u8, m: []const u8, x: f32 = 0, z: f32 = 0 };
/// 画面へ送る 1 行
pub const Cams = struct { k: []const u8 = "cams", c: []const Cam = &.{} };
/// 画像の前に送る 1 行。t = 撮った時刻。続けて w * h * 4 バイトの RGBA(休止中のカメラは w = 0)
pub const Shot = struct { k: []const u8 = "shot", v: u32 = 0, w: u32 = 0, h: u32 = 0, t: i64 = 0 };

/// カメラの一覧のページ: <a href='./volcam.php?VC=50601'>桜島 牛根</a>
pub fn parseCams(a: std.mem.Allocator, html: []const u8) ![]Cam {
    var out = std.ArrayList(Cam).init(a);
    var it = std.mem.splitSequence(u8, html, "volcam.php?VC=");
    _ = it.next();
    while (it.next()) |s| {
        const n = std.mem.indexOfNone(u8, s, "0123456789") orelse continue;
        const v = std.fmt.parseInt(u32, s[0..n], 10) catch continue;
        const b = (std.mem.indexOfScalar(u8, s, '>') orelse continue) + 1;
        const e = std.mem.indexOfScalarPos(u8, s, b, '<') orelse continue;
        const label = std.mem.trim(u8, s[b..e], " \r\n\t");
        const sp = std.mem.indexOfScalar(u8, label, ' ') orelse continue;
        for (out.items) |o| {
            if (o.v == v) break;
        } else try out.append(.{ .v = v, .m = label[0..sp], .name = label[sp + 1 ..] });
    }
    return out.items;
}

/// カメラ 1 台のページから、いちばん新しい画像: "506_8200C990/20261225011200.jpg"
pub fn newestShot(html: []const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    var it = std.mem.splitSequence(u8, html, "\"../camera/");
    _ = it.next();
    while (it.next()) |s| {
        const p = s[0 .. std.mem.indexOfScalar(u8, s, '"') orelse continue];
        const sl = std.mem.indexOfScalar(u8, p, '/') orelse continue;
        // 名前の形が違うものは使わない(この文字列から URL を作る)
        if (shotTime(p) == 0 or p.len != sl + 19 or !std.mem.endsWith(u8, p, ".jpg")) continue;
        for (p[0..sl]) |ch| {
            if (!std.ascii.isAlphanumeric(ch) and ch != '_') break;
        } else if (best == null or std.mem.order(u8, p[sl..], best.?[std.mem.indexOfScalar(u8, best.?, '/').?..]) == .gt) best = p;
    }
    return best;
}

/// 画像の名前の、撮った時刻(日本時間)。読めなければ 0
pub fn shotTime(path: []const u8) i64 {
    const n = path[(std.mem.lastIndexOfScalar(u8, path, '/') orelse return 0) + 1 ..];
    if (n.len < 14) return 0;
    for (n[0..14]) |ch| if (!std.ascii.isDigit(ch)) return 0;
    var b: [25]u8 = undefined;
    return hazard.parseIso(std.fmt.bufPrint(&b, "{s}-{s}-{s}T{s}:{s}:{s}+09:00", .{ n[0..4], n[4..6], n[6..8], n[8..10], n[10..12], n[12..14] }) catch return 0);
}

pub const RawVolcano = struct { m: Mount, text: []const u8, lv: u8, t: i64 };

/// volcano/data/warning.json: 噴火警報の出ている火山
pub fn parseVolcanoes(a: std.mem.Allocator, js: []const u8, mounts: []const Mount) ![]RawVolcano {
    const root = try std.json.parseFromSliceLeaky(V, a, js, .{});
    if (root != .array) return error.BadVolcanoes;
    var out = std.ArrayList(RawVolcano).init(a);
    for (root.array.items) |r| for (list(get(r, "volcanoInfos"))) |i| {
        if (!has(text(get(i, "type")), "対象火山")) continue;
        for (list(get(i, "items"))) |it| {
            const lv = volcanoLevel(text(get(it, "code")));
            if (lv == 0) continue;
            for (list(get(it, "areas"))) |ar| for (mounts) |m| if (std.mem.eql(u8, m.code, text(get(ar, "code")))) {
                try out.append(.{ .m = .{ .code = m.code, .name = text(get(ar, "name")), .lat = m.lat, .lon = m.lon }, .text = text(get(it, "name")), .lv = lv, .t = hazard.parseIso(text(get(r, "reportDatetime"))) });
            };
        }
    };
    return out.items;
}

pub const RawErupt = struct { m: Mount, text: []const u8, t: i64 };

/// 防災情報 XML の一覧(eqvol.xml): 噴火速報と、噴火の観測報。since より新しいもの。火山ごとに新しいもの 1 つ
pub fn parseErupts(a: std.mem.Allocator, xml: []const u8, mounts: []const Mount, since: i64) ![]RawErupt {
    var out = std.ArrayList(RawErupt).init(a);
    var it = std.mem.splitSequence(u8, xml, "<entry>");
    _ = it.next();
    while (it.next()) |e| {
        const title = tag(e, "title");
        if (!std.mem.eql(u8, title, "噴火速報") and !std.mem.eql(u8, title, "噴火に関する火山観測報")) continue;
        const t = hazard.parseIso(tag(e, "updated"));
        const body = tag(e, "content");
        if (t < since or has(body, "取り消")) continue;
        // いちばん長く合う名前(「霧島山(新燃岳)」と「霧島山」)
        var m: ?Mount = null;
        for (mounts) |x| if (x.name.len > (if (m) |y| y.name.len else 0) and has(body, x.name)) {
            m = x;
        };
        const at = m orelse continue;
        for (out.items) |*o| {
            if (!std.mem.eql(u8, o.m.code, at.code)) continue;
            // 速報はその後の観測報より目立たせる
            if (std.mem.eql(u8, title, "噴火速報")) o.text = title;
            break;
        } else try out.append(.{ .m = at, .text = title, .t = t });
    }
    return out.items;
}

/// <name …>中身</name>
fn tag(s: []const u8, comptime name: []const u8) []const u8 {
    const p = std.mem.indexOf(u8, s, "<" ++ name) orelse return "";
    const b = (std.mem.indexOfScalarPos(u8, s, p, '>') orelse return "") + 1;
    const e = std.mem.indexOfPos(u8, s, b, "</" ++ name ++ ">") orelse return "";
    return s[b..e];
}

// ---------------------------------------------------------------------------
// 試験
// ---------------------------------------------------------------------------

const T = std.testing;

test "警報: 解除は数えず、同じ種類は新しい電文だけ。違う種類は重ねる" {
    var ar = std.heap.ArenaAllocator.init(T.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const w = try parseWarnings(a,
        \\[{"reportDatetime":"2026-12-25T09:00:00+09:00","dataTypeCode":"VPWW58","warning":{"class10Items":[
        \\  {"areaCode":"130010","kinds":[{"code":"05","status":"発表"},{"code":"13","status":"解除"}]},
        \\  {"areaCode":"130020","kinds":[{"status":"発表警報・注意報はなし"}]}]}},
        \\ {"reportDatetime":"2026-12-25T08:00:00+09:00","dataTypeCode":"VPWW58","warning":{"class10Items":[{"areaCode":"130010","kinds":[{"code":"35","status":"発表"}]}]}},
        \\ {"reportDatetime":"2026-12-25T07:00:00+09:00","dataTypeCode":"VPWW55","warning":{"class10Items":[{"areaCode":"130010","kinds":[{"code":"43","status":"継続"},{"code":"99","status":"発表"}]}]}},
        \\ {"reportDatetime":"2026-12-25T07:00:00+09:00","dataTypeCode":"VPWW61","warning":{"class10Items":[{"areaCode":"011000","kinds":[{"code":"14","status":"発表"}]}]}}]
    );
    try T.expectEqual(@as(usize, 2), w.len);
    try T.expectEqual(@as(u32, 130010), w[0].area);
    try T.expectEqual(@as(u8, 4), w[0].lv);
    try T.expectEqual(hazard.parseIso("2026-12-25T09:00:00+09:00"), w[0].t);
    try T.expectEqualStrings("レベル４大雨危険警報・暴風警報", try warnText(a, w[0].kinds));
    try T.expectEqual(@as(u8, 2), w[1].lv);
    try T.expectEqualStrings("", try warnText(a, w[1].kinds));
}

test "地震: 同じ地震は震源と震度のそろった新しいもの。取り消しは出さない" {
    var ar = std.heap.ArenaAllocator.init(T.allocator);
    defer ar.deinit();
    const q = try parseQuakes(ar.allocator(),
        \\[{"eid":"3","ift":"取消","at":"2026-12-24T20:00:00+09:00","cod":"","maxi":""},
        \\ {"eid":"3","ift":"発表","at":"2026-12-24T20:00:00+09:00","cod":"+35.0+139.0-10000/","maxi":"4","mag":"5.0"},
        \\ {"eid":"2","ift":"発表","ttl":"震源・震度情報","at":"2026-12-24T19:45:00+09:00","anm":"宮城県沖","cod":"+38.2+141.6-60000/","mag":"3.5","maxi":"5+","int":[{"code":"04","city":[{"code":"0420200","maxi":"5+"},{"code":"0420300","maxi":"?"}]}]},
        \\ {"eid":"2","ift":"発表","ttl":"震度速報","at":"2026-12-24T19:45:00+09:00","cod":"","maxi":"5-"},
        \\ {"eid":"1","ift":"発表","at":"2026-12-20T00:00:00+09:00","cod":"+38.2+141.6-60000/","maxi":"3"}]
    , hazard.parseIso("2026-12-24T00:00:00+09:00"));
    try T.expectEqual(@as(usize, 1), q.len);
    try T.expectEqualStrings("宮城県沖", q[0].name);
    try T.expectEqual(@as(u8, 6), q[0].max);
    try T.expectApproxEqAbs(@as(f32, 60), q[0].at[2], 1e-3);
    try T.expectEqual(@as(usize, 1), q[0].c.len);
    try T.expectEqual(@as(u32, 420200), q[0].c[0].code);
    // 深さの書かれていないもの・ごく浅いもの
    try T.expect(cod("+51.6+177.0/").?[2] < 0);
    try T.expectEqual(@as(f32, 0), cod("+35.2+140.5+0/").?[2]);
    try T.expect(cod("") == null);
}

test "津波: 新しい電文の、出ているものだけ" {
    var ar = std.heap.ArenaAllocator.init(T.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const now = hazard.parseIso("2026-12-25T01:00:00+09:00");
    const js =
        \\[{"eid":"9","rdt":"2026-12-25T00:30:00+09:00","ift":"発表","anm":"三陸沖","kind":[{"code":"201","kind":"津波警報"},{"code":"210","kind":"大津波警報：発表"},{"code":"220","kind":"津波注意報"},{"code":"100","kind":"警報解除"},{"code":"101","kind":"津波予報（若干の海面変動）"}]},
        \\ {"eid":"9","rdt":"2026-12-25T00:40:00+09:00","ift":"発表","anm":"三陸沖","ttl":"津波観測に関する情報"},
        \\ {"eid":"8","rdt":"2026-12-25T00:10:00+09:00","ift":"発表","kind":[{"code":"999","kind":"津波警報"}]}]
    ;
    const s = (try parseTsunami(a, js, now)).?;
    try T.expectEqual(@as(u8, 3), s.lv);
    try T.expectEqual(@as(usize, 4), s.at.len);
    try T.expectEqual([2]u16{ 201, 2 }, s.at[0]);
    try T.expectEqualStrings("大津波警報：発表", s.text);
    try T.expect(try parseTsunami(a, js, now + 3 * 86400) == null);
    try T.expect(try parseTsunami(a,
        \\[{"eid":"9","rdt":"2026-12-25T00:50:00+09:00","ift":"発表","kind":[{"code":"210","kind":"津波注意報解除"}]},{"eid":"9","rdt":"2026-12-25T00:30:00+09:00","ift":"発表","kind":[{"code":"210","kind":"津波注意報"}]}]
    , now) == null);
}

test "火山: 噴火警報と、噴火速報" {
    var ar = std.heap.ArenaAllocator.init(T.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const m = try parseMounts(a,
        \\[{"code":"550","latlon":["31.93","130.86"],"name_jp":"霧島山"},{"code":"551","latlon":["31.909","130.886"],"name_jp":"霧島山（新燃岳）"},{"code":"506","latlon":["31.593","130.657"],"name_jp":"桜島"}]
    );
    const v = try parseVolcanoes(a,
        \\[{"reportDatetime":"2022-07-27T20:00:00+09:00","volcanoInfos":[{"type":"噴火警報・予報（対象火山）","items":[{"name":"レベル３（入山規制）","code":"13","areas":[{"name":"桜島","code":"506"}]}]},
        \\ {"type":"噴火警報・予報（対象市町村等）","items":[{"name":"火口周辺警報","code":"02","areas":[{"name":"鹿児島市","code":"4620100"}]}]}]},
        \\ {"reportDatetime":"2022-07-27T20:00:00+09:00","volcanoInfos":[{"type":"噴火警報・予報（対象火山）","items":[{"name":"レベル１（活火山であることに留意）","code":"11","areas":[{"name":"霧島山","code":"550"}]}]}]}]
    , m);
    try T.expectEqual(@as(usize, 1), v.len);
    try T.expectEqual(@as(u8, 3), v[0].lv);
    try T.expectEqualStrings("レベル３（入山規制）", v[0].text);
    const e = try parseErupts(a,
        \\<feed><title>高頻度</title><entry><title>噴火に関する火山観測報</title><updated>2026-12-24T14:10:00Z</updated><content type="text">【霧島山（新燃岳）で噴火】</content></entry>
        \\<entry><title>噴火速報</title><updated>2026-12-24T14:05:00Z</updated><content type="text">霧島山（新燃岳）で噴火が発生しました。</content></entry>
        \\<entry><title>降灰予報（定時）</title><updated>2026-12-24T14:00:00Z</updated><content type="text">桜島</content></entry>
        \\<entry><title>噴火速報</title><updated>2026-12-20T14:05:00Z</updated><content type="text">桜島</content></entry></feed>
    , m, hazard.parseIso("2026-12-24T00:00:00Z"));
    try T.expectEqual(@as(usize, 1), e.len);
    try T.expectEqualStrings("551", e[0].m.code);
    try T.expectEqualStrings("噴火速報", e[0].text);
}

test "火山の監視カメラ: 一覧と、いちばん新しい画像" {
    var ar = std.heap.ArenaAllocator.init(T.allocator);
    defer ar.deinit();
    const c = try parseCams(ar.allocator(),
        \\<li><a href='./volcam.php?VC=50501'>霧島山 猪子石（新燃岳）</a></li>
        \\<li><a href='./volcam.php?VC=50601'>桜島 牛根</a></li><a href='./volcam.php?VC=50601'>桜島 牛根</a>
        \\<a href='./volcam.php?VC='>x y</a><a href='./volcam.php?VC=9'>名前だけ</a>
    );
    try T.expectEqual(@as(usize, 2), c.len);
    try T.expectEqual(@as(u32, 50601), c[1].v);
    try T.expectEqualStrings("桜島", c[1].m);
    try T.expectEqualStrings("猪子石（新燃岳）", c[0].name);
    const p = newestShot(
        \\file_array[0]="../camera/506_8200C990/20261225011000.jpg";
        \\file_array[1]="../camera/506_8200C990/20261225011200.jpg";
        \\file_array[2]="../camera/../../x/20271225011200.jpg";file_array[3]="../camera/a?b/20271225011200.jpg";
        \\file_array[4]="../camera/506_8200C990/2027.jpg";
    ).?;
    try T.expectEqualStrings("506_8200C990/20261225011200.jpg", p);
    try T.expectEqual(hazard.parseIso("2026-12-25T01:12:00+09:00"), shotTime(p));
    try T.expect(newestShot("<html>休止中</html>") == null);
}
