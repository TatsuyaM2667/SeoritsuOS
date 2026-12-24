// オペレーションスペースの「災害」: 世界の自然災害(地震・津波・台風/嵐・火山・洪水・山火事・干ばつ)を 1 つの形にそろえる。
// どれも鍵の要らない公開データ:
//   P2P地震情報(気象庁の緊急地震速報・震度・津波を数秒で中継。日本)/
//   USGS の M4.5 以上の地震 /
//   GDACS(国連と EU の世界災害警報。台風・洪水・火山・山火事・干ばつ)/ NASA EONET(火山・嵐の進路)
const std = @import("std");

pub const Ev = struct {
    /// EW 緊急地震速報・EQ 地震・TS 津波・TC 台風/嵐・VO 火山・FL 洪水・WF 山火事・DR 干ばつ
    ty: []const u8,
    /// 同じものを見分ける(通知を二重に出さない)
    id: []const u8 = "",
    lat: f32,
    lon: f32,
    /// 地震は M、台風は風速(km/h)、山火事は面積(ha)など。無ければ 0
    mag: f32 = 0,
    /// 0 = 注意(緑)・1 = 警戒(橙)・2 = 危険(赤)
    lv: u8 = 0,
    name: []const u8,
    /// 起きた時刻(UNIX 秒)
    t: i64 = 0,
    src: []const u8,
    /// 気象庁の最大震度("5+" など)・津波の区分
    note: []const u8 = "",
    /// 嵐の進路(緯度・経度。古い順)
    path: []const [2]f32 = &.{},
};

/// "2026-12-19T12:43:00+09:00" / "2026-12-19T08:30:45" / "2026-12-15T16:30:00Z" → UNIX 秒(時差の無いものは UTC)
pub fn parseIso(s: []const u8) i64 {
    if (s.len < 19) return 0;
    const n = struct {
        fn f(x: []const u8) i64 {
            return std.fmt.parseInt(i64, x, 10) catch 0;
        }
    }.f;
    const y = n(s[0..4]);
    const mo = n(s[5..7]);
    const d = n(s[8..10]);
    // 日の数(1970-01-01 から。グレゴリオ暦の式)
    const yy = if (mo <= 2) y - 1 else y;
    const era = @divFloor(yy, 400);
    const yoe = yy - era * 400;
    const mp = @mod(mo + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    const days = era * 146097 + doe - 719468;
    var t = days * 86400 + n(s[11..13]) * 3600 + n(s[14..16]) * 60 + n(s[17..19]);
    // 小数秒を飛ばして時差を探す
    var i: usize = 19;
    while (i < s.len and (s[i] == '.' or std.ascii.isDigit(s[i]))) i += 1;
    if (i + 6 <= s.len and (s[i] == '+' or s[i] == '-')) {
        const off = n(s[i + 1 .. i + 3]) * 3600 + n(s[i + 4 .. i + 6]) * 60;
        t -= if (s[i] == '+') off else -off;
    }
    return t;
}

fn num(v: ?std.json.Value) f64 {
    const x = v orelse return 0;
    return switch (x) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        .string => |s| std.fmt.parseFloat(f64, s) catch 0,
        else => 0,
    };
}
fn str(v: ?std.json.Value) []const u8 {
    const x = v orelse return "";
    return if (x == .string) x.string else "";
}
fn obj(v: std.json.Value, k: []const u8) ?std.json.Value {
    return if (v == .object) v.object.get(k) else null;
}

fn truth(v: ?std.json.Value) bool {
    const x = v orelse return false;
    return x == .bool and x.bool;
}
/// 緊急地震速報の、地震ごとの番号(続報と取り消しで同じ)
fn eventId(e: std.json.Value) []const u8 {
    return str(obj(obj(e, "issue") orelse return "", "eventId"));
}

/// 気象庁の時刻 "2026/12/19 23:13:00"(日本時間)→ UNIX 秒
pub fn parseJst(s: []const u8) i64 {
    return if (s.len >= 19) parseIso(s[0..19]) - 9 * 3600 else 0;
}

/// P2P地震情報の震度(10 = 1 … 45 = 5 弱 … 70 = 7)
pub fn scaleName(x: i64) []const u8 {
    return switch (x) {
        10 => "1",
        20 => "2",
        30 => "3",
        40 => "4",
        45 => "5弱",
        46 => "5弱以上",
        50 => "5強",
        55 => "6弱",
        60 => "6強",
        70 => "7",
        else => "",
    };
}
fn scaleLevel(x: i64) u8 {
    return if (x >= 55) 2 else if (x >= 45) 1 else 0;
}

/// P2P地震情報の /v2/history(codes=551 地震・552 津波・556 緊急地震速報)。新しい順
pub fn parseP2p(a: std.mem.Allocator, text: []const u8) ![]Ev {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
    var out = std.ArrayList(Ev).init(a);
    if (v != .array) return out.items;
    // 取り消された緊急地震速報(取り消しの文と、同じ eventId の前の文)
    var gone = std.ArrayList([]const u8).init(a);
    for (v.array.items) |e| if (truth(obj(e, "cancelled")) and num(obj(e, "code")) == 556) {
        try gone.append(eventId(e));
    };
    next: for (v.array.items) |e| {
        // 訓練・試験の文
        if (truth(obj(e, "test"))) continue;
        const code: i64 = @intFromFloat(num(obj(e, "code")));
        // WebSocket で届くものは _id
        const id = if (str(obj(e, "id")).len > 0) str(obj(e, "id")) else str(obj(e, "_id"));
        const cancelled = truth(obj(e, "cancelled"));
        switch (code) {
            551, 556 => {
                const q = obj(e, "earthquake") orelse continue;
                const h = obj(q, "hypocenter") orelse continue;
                const la: f32 = @floatCast(num(obj(h, "latitude")));
                const lo: f32 = @floatCast(num(obj(h, "longitude")));
                // 震源の決まっていない震度速報は -200 が入る
                if (la < -90 or lo < -180) continue;
                const m: f32 = @floatCast(num(obj(h, "magnitude")));
                if (code == 551) {
                    const sc: i64 = @intFromFloat(num(obj(q, "maxScale")));
                    try out.append(.{ .ty = "EQ", .id = id, .lat = la, .lon = lo, .mag = m, .lv = @max(scaleLevel(sc), eqLevel(m)), .name = str(obj(h, "name")), .t = parseJst(str(obj(q, "time"))), .src = "気象庁", .note = scaleName(sc) });
                } else {
                    if (cancelled) continue;
                    for (gone.items) |g| if (g.len > 0 and std.mem.eql(u8, g, eventId(e))) continue :next;
                    // 強い揺れの来る地域(最大の予想震度)
                    var top: i64 = 0;
                    if (obj(e, "areas")) |ar| if (ar == .array) for (ar.array.items) |x| {
                        top = @max(top, @as(i64, @intFromFloat(num(obj(x, "scaleTo")))));
                    };
                    try out.append(.{ .ty = "EW", .id = id, .lat = la, .lon = lo, .mag = m, .lv = 2, .name = str(obj(h, "name")), .t = parseJst(str(obj(q, "originTime"))), .src = "気象庁 緊急地震速報", .note = scaleName(if (top == 99) 70 else top) });
                }
            },
            552 => {
                if (cancelled) continue;
                var lv: u8 = 0;
                var note: []const u8 = "津波予報";
                if (obj(e, "areas")) |ar| if (ar == .array) for (ar.array.items) |x| {
                    const g = str(obj(x, "grade"));
                    const l: u8 = if (std.mem.eql(u8, g, "MajorWarning") or std.mem.eql(u8, g, "Warning")) 2 else if (std.mem.eql(u8, g, "Watch")) 1 else 0;
                    if (l >= lv) {
                        lv = l;
                        note = if (std.mem.eql(u8, g, "MajorWarning")) "大津波警報" else if (l == 2) "津波警報" else if (l == 1) "津波注意報" else "津波予報";
                    }
                };
                const iss = obj(e, "issue") orelse continue;
                // 位置は書かれていない(呼ぶ側が直前の地震の震源を使う)
                try out.append(.{ .ty = "TS", .id = id, .lat = 0, .lon = 0, .lv = lv, .name = note, .t = parseJst(str(obj(iss, "time"))), .src = "気象庁", .note = note });
            },
            else => {},
        }
    }
    return out.items;
}

/// 2 点の間の地表の距離(km)
pub fn distKm(lat1: f32, lon1: f32, lat2: f32, lon2: f32) f32 {
    const r = std.math.pi / 180.0;
    const a = std.math.pow(f32, @sin((lat2 - lat1) * r / 2), 2) + @cos(lat1 * r) * @cos(lat2 * r) * std.math.pow(f32, @sin((lon2 - lon1) * r / 2), 2);
    return 2 * 6371 * std.math.asin(@min(@sqrt(a), 1));
}

/// 通知の強さ: 0 = 出さない・1 = ふつう・2 = 緊急(消えずに残り、枠が赤く光る)。
/// 起きてから 30 分を過ぎたもの(起動したときに一覧にあった古いもの)は出さない。
/// here(現在地)から 300km 以内のものは、ふだんは出さない小さなもの(M4.5 以上の地震・注意の災害)も出す
pub fn notifyLevel(e: Ev, now: i64, here: ?[2]f32) u8 {
    if (now - e.t > 1800) return 0;
    const base = notifyBase(e);
    if (here) |h| if (distKm(h[0], h[1], e.lat, e.lon) < 300) {
        const small = !std.mem.eql(u8, e.ty, "EQ") or e.mag >= 4.5 or e.note.len > 0 and e.note[0] >= 3;
        if (small) return @max(base, 1);
    };
    return base;
}

fn notifyBase(e: Ev) u8 {
    const eq = std.mem.eql;
    if (eq(u8, e.ty, "EW")) return 2;
    if (eq(u8, e.ty, "TS")) return if (e.lv >= 1) 2 else 1;
    if (eq(u8, e.ty, "EQ")) {
        // 気象庁(震度): 4 でふつう、5 弱以上で緊急。世界(USGS): M6.5 でふつう、M7.5 で緊急
        if (eq(u8, e.src, "気象庁")) return if (e.lv >= 1) 2 else if (eq(u8, e.note, "4")) 1 else 0;
        return if (e.mag >= 7.5) 2 else if (e.mag >= 6.5) 1 else 0;
    }
    // GDACS の警報(橙・赤)と、台風並みの嵐
    return if (e.lv >= 2) 2 else if (e.lv >= 1) 1 else 0;
}

/// 通知の見出しの種類の名前
pub fn typeName(ty: []const u8) []const u8 {
    const T = struct { []const u8, []const u8 };
    for ([_]T{ .{ "EW", "緊急地震速報" }, .{ "EQ", "地震" }, .{ "TS", "津波" }, .{ "TC", "台風・嵐" }, .{ "VO", "火山" }, .{ "FL", "洪水" }, .{ "WF", "山火事" }, .{ "DR", "干ばつ" } }) |x| if (std.mem.eql(u8, ty, x[0])) return x[1];
    return ty;
}

fn eqLevel(m: f32) u8 {
    return if (m >= 7) 2 else if (m >= 6) 1 else 0;
}

/// USGS の GeoJSON(summary/4.5_week.geojson)
pub fn parseUsgs(a: std.mem.Allocator, text: []const u8) ![]Ev {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
    var out = std.ArrayList(Ev).init(a);
    const fs = obj(v, "features") orelse return out.items;
    if (fs != .array) return out.items;
    for (fs.array.items) |f| {
        const p = obj(f, "properties") orelse continue;
        const co = obj(obj(f, "geometry") orelse continue, "coordinates") orelse continue;
        if (co != .array or co.array.items.len < 2) continue;
        const m: f32 = @floatCast(num(obj(p, "mag")));
        try out.append(.{
            .ty = "EQ",
            .id = str(obj(f, "id")),
            .lat = @floatCast(num(co.array.items[1])),
            .lon = @floatCast(num(co.array.items[0])),
            .mag = m,
            .lv = eqLevel(m),
            .name = str(obj(p, "place")),
            .t = @intFromFloat(num(obj(p, "time")) / 1000),
            .src = "USGS",
            .note = if (num(obj(p, "tsunami")) > 0) "津波の可能性" else "",
        });
    }
    return out.items;
}

/// GDACS の events/geteventlist/SEARCH。地震は USGS で足りるので飛ばす
pub fn parseGdacs(a: std.mem.Allocator, text: []const u8) ![]Ev {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
    var out = std.ArrayList(Ev).init(a);
    const fs = obj(v, "features") orelse return out.items;
    if (fs != .array) return out.items;
    for (fs.array.items) |f| {
        const p = obj(f, "properties") orelse continue;
        const ty = str(obj(p, "eventtype"));
        if (ty.len != 2 or std.mem.eql(u8, ty, "EQ")) continue;
        const co = obj(obj(f, "geometry") orelse continue, "coordinates") orelse continue;
        if (co != .array or co.array.items.len < 2 or co.array.items[0] == .array) continue;
        const al = str(obj(p, "alertlevel"));
        const sev = obj(p, "severitydata");
        try out.append(.{
            .ty = ty,
            .id = try std.fmt.allocPrint(a, "gdacs-{d}-{d}", .{ @as(i64, @intFromFloat(num(obj(p, "eventid")))), @as(i64, @intFromFloat(num(obj(p, "episodeid")))) }),
            .lat = @floatCast(num(co.array.items[1])),
            .lon = @floatCast(num(co.array.items[0])),
            .mag = if (sev) |s| @floatCast(num(obj(s, "severity"))) else 0,
            .lv = if (std.mem.eql(u8, al, "Red")) 2 else if (std.mem.eql(u8, al, "Orange")) 1 else 0,
            .name = str(obj(p, "name")),
            .t = parseIso(str(obj(p, "fromdate"))),
            .src = "GDACS",
            .note = if (sev) |s| str(obj(s, "severitytext")) else "",
        });
    }
    return out.items;
}

/// NASA EONET(v3/events)。火山と嵐(進路つき)だけ(山火事は GDACS のほうが世界を覆う)
pub fn parseEonet(a: std.mem.Allocator, text: []const u8) ![]Ev {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
    var out = std.ArrayList(Ev).init(a);
    const es = obj(v, "events") orelse return out.items;
    if (es != .array) return out.items;
    for (es.array.items) |e| {
        const cats = obj(e, "categories") orelse continue;
        if (cats != .array or cats.array.items.len == 0) continue;
        const cat = str(obj(cats.array.items[0], "id"));
        const ty: []const u8 = if (std.mem.eql(u8, cat, "volcanoes")) "VO" else if (std.mem.eql(u8, cat, "severeStorms")) "TC" else continue;
        const gs = obj(e, "geometry") orelse continue;
        if (gs != .array or gs.array.items.len == 0) continue;
        var path = std.ArrayList([2]f32).init(a);
        var last_mag: f32 = 0;
        var last_t: i64 = 0;
        for (gs.array.items) |g| {
            const co = obj(g, "coordinates") orelse continue;
            if (co != .array or co.array.items.len < 2 or co.array.items[0] == .array) continue;
            try path.append(.{ @floatCast(num(co.array.items[1])), @floatCast(num(co.array.items[0])) });
            last_mag = @floatCast(num(obj(g, "magnitudeValue")));
            last_t = parseIso(str(obj(g, "date")));
        }
        if (path.items.len == 0) continue;
        const p = path.items[path.items.len - 1];
        // 嵐の風(ノット)→ km/h。64 ノット以上(台風)を警戒、100 ノット以上を危険
        const kt = if (std.mem.eql(u8, ty, "TC")) last_mag else 0;
        try out.append(.{ .ty = ty, .id = str(obj(e, "id")), .lat = p[0], .lon = p[1], .mag = kt * 1.852, .lv = if (kt >= 100) 2 else if (kt >= 64) 1 else 0, .name = str(obj(e, "title")), .t = last_t, .src = "NASA EONET", .path = if (path.items.len > 1) path.items else &.{} });
    }
    return out.items;
}

test "iso time" {
    try std.testing.expectEqual(@as(i64, 0), parseIso("1970-01-01T00:00:00Z"));
    // 同じ時刻の JST と UTC
    try std.testing.expectEqual(parseIso("2026-12-19T03:43:00Z"), parseIso("2026-12-19T12:43:00+09:00"));
    try std.testing.expectEqual(@as(i64, 1797651780), parseIso("2026-12-19T03:43:00.123Z"));
}

test "p2p quake" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const p =
        \\[{"code":556,"id":"e1","cancelled":false,"areas":[{"scaleFrom":40,"scaleTo":45},{"scaleFrom":40,"scaleTo":40}],
        \\  "earthquake":{"hypocenter":{"latitude":43.7,"longitude":147.2,"magnitude":7.1,"name":"北海道東方沖"},"originTime":"2026/12/18 21:54:48"}},
        \\ {"code":551,"id":"q1","earthquake":{"hypocenter":{"latitude":26.6,"longitude":127.1,"magnitude":3.3,"name":"沖縄本島近海"},"maxScale":55,"time":"2026/12/19 23:13:00"}},
        \\ {"code":551,"id":"q2","earthquake":{"hypocenter":{"latitude":-200,"longitude":-200,"magnitude":-1,"name":""},"maxScale":30,"time":"2026/12/19 23:13:00"}},
        \\ {"code":552,"id":"t1","cancelled":false,"issue":{"time":"2026/12/18 21:58:00"},"areas":[{"grade":"Watch","name":"根室"},{"grade":"Unknown"}]}]
    ;
    const evs = try parseP2p(a, p);
    try std.testing.expectEqual(@as(usize, 3), evs.len);
    try std.testing.expectEqualStrings("EW", evs[0].ty);
    try std.testing.expectEqualStrings("5弱", evs[0].note);
    try std.testing.expectEqual(parseIso("2026-12-18T12:54:48Z"), evs[0].t);
    try std.testing.expectEqualStrings("6弱", evs[1].note);
    try std.testing.expectEqual(@as(u8, 2), evs[1].lv);
    try std.testing.expectEqualStrings("津波注意報", evs[2].note);
    try std.testing.expectEqual(@as(u8, 1), evs[2].lv);
}

test "緊急地震速報の取り消しと訓練" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const q =
        \\"earthquake":{"hypocenter":{"latitude":35,"longitude":139,"magnitude":6,"name":"甲"},"originTime":"2026/12/18 21:54:48"}}
    ;
    const evs = try parseP2p(ar.allocator(), "[{\"code\":556,\"cancelled\":true,\"issue\":{\"eventId\":\"A\"}}," ++
        "{\"code\":556,\"cancelled\":false,\"issue\":{\"eventId\":\"A\"}," ++ q ++ "," ++
        "{\"code\":556,\"test\":true,\"cancelled\":false,\"issue\":{\"eventId\":\"C\"}," ++ q ++ "," ++
        "{\"code\":556,\"test\":false,\"cancelled\":false,\"issue\":{\"eventId\":\"B\"}," ++ q ++ "]");
    try std.testing.expectEqual(@as(usize, 1), evs.len);
}

test "notify level" {
    const now = parseIso("2026-12-19T12:00:00Z");
    const base = Ev{ .ty = "EQ", .lat = 0, .lon = 0, .name = "", .src = "気象庁", .t = now - 60 };
    var e = base;
    e.note = "4";
    try std.testing.expectEqual(@as(u8, 1), notifyLevel(e, now, null));
    e.note = "3";
    try std.testing.expectEqual(@as(u8, 0), notifyLevel(e, now, null));
    // 現在地の近く(東京から 50km ほど)なら震度 3 でも出す。遠ければ出さない
    e.lat = 35.4;
    e.lon = 139.5;
    try std.testing.expectEqual(@as(u8, 1), notifyLevel(e, now, .{ 35.68, 139.77 }));
    try std.testing.expectEqual(@as(u8, 0), notifyLevel(e, now, .{ 43.06, 141.35 }));
    e.lv = 1;
    e.note = "5弱";
    try std.testing.expectEqual(@as(u8, 2), notifyLevel(e, now, null));
    // 古いものは出さない
    e.t = now - 3600;
    try std.testing.expectEqual(@as(u8, 0), notifyLevel(e, now, null));
    var w = base;
    w.src = "USGS";
    w.mag = 6.8;
    try std.testing.expectEqual(@as(u8, 1), notifyLevel(w, now, null));
    w.ty = "EW";
    try std.testing.expectEqual(@as(u8, 2), notifyLevel(w, now, null));
    try std.testing.expectApproxEqAbs(@as(f32, 831), distKm(35.68, 139.77, 43.06, 141.35), 10);
}

test "gdacs and eonet" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const g =
        \\{"features":[{"geometry":{"type":"Point","coordinates":[26.7,36.3]},"properties":{"eventtype":"EQ","alertlevel":"Green","name":"Earthquake in Greece","fromdate":"2026-12-19T08:30:45"}},
        \\ {"geometry":{"type":"Point","coordinates":[120.5,15.2]},"properties":{"eventtype":"TC","alertlevel":"Red","name":"Typhoon X","fromdate":"2026-12-18T00:00:00","severitydata":{"severity":220,"severitytext":"Super Typhoon"}}}]}
    ;
    const ge = try parseGdacs(a, g);
    try std.testing.expectEqual(@as(usize, 1), ge.len);
    try std.testing.expectEqual(@as(u8, 2), ge[0].lv);
    try std.testing.expectApproxEqAbs(@as(f32, 15.2), ge[0].lat, 0.01);

    const e =
        \\{"events":[{"title":"Storm A","categories":[{"id":"severeStorms"}],"geometry":[
        \\  {"magnitudeValue":40,"date":"2026-12-17T00:00:00Z","type":"Point","coordinates":[130.0,10.0]},
        \\  {"magnitudeValue":70,"date":"2026-12-18T00:00:00Z","type":"Point","coordinates":[128.0,12.0]}]},
        \\ {"title":"Fire","categories":[{"id":"wildfires"}],"geometry":[{"date":"2026-12-17T00:00:00Z","type":"Point","coordinates":[-93.9,29.7]}]}]}
    ;
    const ee = try parseEonet(a, e);
    try std.testing.expectEqual(@as(usize, 1), ee.len);
    try std.testing.expectEqual(@as(usize, 2), ee[0].path.len);
    try std.testing.expectApproxEqAbs(@as(f32, 12.0), ee[0].lat, 0.01);
    try std.testing.expectEqual(@as(u8, 1), ee[0].lv);
}
