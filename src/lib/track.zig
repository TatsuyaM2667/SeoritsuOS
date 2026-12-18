// 航空機・船の位置(ame-track が読む、鍵の要らない公開データ)を読む部分。画面にも OS にも依存しない
//   - OpenSky Network の /api/states/all(世界の全機。匿名は 1 日 400 クレジット = 15 分に 1 回ほど)
//   - adsb.lol の /v2/point/<緯度>/<経度>/<半径 nm>(近くの機体を数秒ごと。便名つき)
//   - Fintraffic Digitraffic の AIS(バルト海の船。位置 /locations と、船名・種類 /vessels)
const std = @import("std");
const V = std.json.Value;

/// 1 機・1 隻。trk は進む向き(度、北から時計回り)、spd は m/s
pub const Craft = struct {
    lat: f32,
    lon: f32,
    trk: f32 = 0,
    spd: f32 = 0,
    /// 便名・船名(無ければ "")
    name: []const u8 = "",
    /// 船の種類(AIS の shipType。0 = 不明)
    kind: u8 = 0,
    mmsi: u32 = 0,
};

fn num(v: ?V) ?f64 {
    const x = v orelse return null;
    return switch (x) {
        .float => |f| f,
        .integer => |n| @floatFromInt(n),
        else => null,
    };
}

/// OpenSky の states: [icao24, 便名, 国, 位置の時刻, 最終受信, 経度, 緯度, 気圧高度, 地上か, 速さ m/s, 向き, …]。地上の機体は除く
pub fn parseOpenSky(a: std.mem.Allocator, json: []const u8) ![]Craft {
    const p = try std.json.parseFromSliceLeaky(V, a, json, .{});
    const st = (if (p == .object) p.object.get("states") else null) orelse return &.{};
    if (st != .array) return &.{};
    var out = std.ArrayList(Craft).init(a);
    for (st.array.items) |s| {
        if (s != .array or s.array.items.len < 11) continue;
        const f = s.array.items;
        if (f[8] == .bool and f[8].bool) continue;
        const lon = num(f[5]) orelse continue;
        const lat = num(f[6]) orelse continue;
        const name = if (f[1] == .string) std.mem.trim(u8, f[1].string, " ") else "";
        try out.append(.{ .lat = @floatCast(lat), .lon = @floatCast(lon), .trk = @floatCast(num(f[10]) orelse 0), .spd = @floatCast(num(f[9]) orelse 0), .name = name });
    }
    return out.items;
}

/// adsb.lol の {"ac":[{lat, lon, track, gs(ノット), alt_baro(フィート か "ground"), flight}]}。地上の機体は除く
pub fn parseAdsb(a: std.mem.Allocator, json: []const u8) ![]Craft {
    const p = try std.json.parseFromSliceLeaky(V, a, json, .{});
    const ac = (if (p == .object) p.object.get("ac") else null) orelse return &.{};
    if (ac != .array) return &.{};
    var out = std.ArrayList(Craft).init(a);
    for (ac.array.items) |x| {
        if (x != .object) continue;
        const o = x.object;
        if (o.get("alt_baro")) |al| if (al == .string) continue;
        const lat = num(o.get("lat")) orelse continue;
        const lon = num(o.get("lon")) orelse continue;
        const name = if (o.get("flight")) |f| (if (f == .string) std.mem.trim(u8, f.string, " ") else "") else "";
        try out.append(.{ .lat = @floatCast(lat), .lon = @floatCast(lon), .trk = @floatCast(num(o.get("track")) orelse 0), .spd = @floatCast((num(o.get("gs")) orelse 0) * 0.514444), .name = name });
    }
    return out.items;
}

/// Digitraffic の /vessels: mmsi → (shipType, 船名)
pub const Vessel = struct { kind: u8, name: []const u8 };
pub fn parseVessels(a: std.mem.Allocator, json: []const u8) !std.AutoHashMap(u32, Vessel) {
    var m = std.AutoHashMap(u32, Vessel).init(a);
    const p = try std.json.parseFromSliceLeaky(V, a, json, .{});
    if (p != .array) return m;
    for (p.array.items) |x| {
        if (x != .object) continue;
        const mm = num(x.object.get("mmsi")) orelse continue;
        const ty = num(x.object.get("shipType")) orelse 0;
        const nm = if (x.object.get("name")) |n| (if (n == .string) std.mem.trim(u8, n.string, " ") else "") else "";
        try m.put(@intFromFloat(mm), .{ .kind = @intFromFloat(std.math.clamp(ty, 0, 255)), .name = nm });
    }
    return m;
}

/// Digitraffic の /locations(GeoJSON。sog はノット、cog は度。cog 360 は不明)。vessels があれば種類と船名をつける
pub fn parseShips(a: std.mem.Allocator, json: []const u8, vessels: ?*const std.AutoHashMap(u32, Vessel)) ![]Craft {
    const p = try std.json.parseFromSliceLeaky(V, a, json, .{});
    const fs = (if (p == .object) p.object.get("features") else null) orelse return &.{};
    if (fs != .array) return &.{};
    var out = std.ArrayList(Craft).init(a);
    for (fs.array.items) |f| {
        if (f != .object) continue;
        const g = f.object.get("geometry") orelse continue;
        const pr = f.object.get("properties") orelse continue;
        if (g != .object or pr != .object) continue;
        const co = g.object.get("coordinates") orelse continue;
        if (co != .array or co.array.items.len < 2) continue;
        const lon = num(co.array.items[0]) orelse continue;
        const lat = num(co.array.items[1]) orelse continue;
        const mm: u32 = @intFromFloat(num(pr.object.get("mmsi")) orelse 0);
        const cog = num(pr.object.get("cog")) orelse 0;
        var c = Craft{ .lat = @floatCast(lat), .lon = @floatCast(lon), .trk = @floatCast(if (cog >= 360) 0 else cog), .spd = @floatCast((num(pr.object.get("sog")) orelse 0) * 0.514444), .mmsi = mm };
        if (vessels) |vs| if (vs.get(mm)) |v| {
            c.kind = v.kind;
            c.name = v.name;
        };
        try out.append(c);
    }
    return out.items;
}

/// AIS の shipType をおおまかな分類に: 0 その他 / 1 貨物 / 2 タンカー / 3 旅客 / 4 漁船 / 5 タグ・作業船 / 6 高速船・遊覧
pub fn shipClass(t: u8) u8 {
    return switch (t) {
        70...79 => 1,
        80...89 => 2,
        60...69 => 3,
        30 => 4,
        31, 32, 33, 50...59 => 5,
        36, 37, 40...49 => 6,
        else => 0,
    };
}

/// 今の位置を推し量る: 受け取ってから dt 秒、同じ向き・速さで進んだとする(大円上を少しだけ動かす)
pub fn advance(c: Craft, dt: f32) [2]f32 {
    if (c.spd <= 0 or dt <= 0) return .{ c.lat, c.lon };
    const d = c.spd * @min(dt, 1800) / 6371000.0; // 進んだ角度(ラジアン)。30 分より先は推さない
    const la = std.math.degreesToRadians(c.lat);
    const br = std.math.degreesToRadians(c.trk);
    const la2 = std.math.asin(@sin(la) * @cos(d) + @cos(la) * @sin(d) * @cos(br));
    const lo2 = std.math.degreesToRadians(c.lon) + std.math.atan2(@sin(br) * @sin(d) * @cos(la), @cos(d) - @sin(la) * @sin(la2));
    var lon = std.math.radiansToDegrees(lo2);
    if (lon > 180) lon -= 360;
    if (lon < -180) lon += 360;
    return .{ std.math.radiansToDegrees(la2), lon };
}

test "opensky, adsb.lol" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const os = try parseOpenSky(a,
        \\{"time":1,"states":[["39de4f","TVF31NV ","France",1,1,6.8787,48.0249,11887.2,false,232.35,107.39,0,null,11734.8,"1000",false,0],
        \\["x","GND","Japan",1,1,139.7,35.5,0,true,0,0,0,null,0,null,false,0],["y",null,"US",1,1,null,null,null,false,null,null,null,null,null,null,false,0]]}
    );
    try std.testing.expectEqual(@as(usize, 1), os.len);
    try std.testing.expectEqualStrings("TVF31NV", os[0].name);
    try std.testing.expectApproxEqAbs(@as(f32, 48.0249), os[0].lat, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 107.39), os[0].trk, 1e-3);
    const ad = try parseAdsb(a,
        \\{"ac":[{"hex":"84b772","flight":"ANA904  ","alt_baro":37000,"gs":100,"track":80.98,"lat":35.1,"lon":139.2},{"hex":"z","alt_baro":"ground","lat":35,"lon":139}]}
    );
    try std.testing.expectEqual(@as(usize, 1), ad.len);
    try std.testing.expectEqualStrings("ANA904", ad[0].name);
    try std.testing.expectApproxEqAbs(@as(f32, 51.4444), ad[0].spd, 1e-3);
}

test "digitraffic ships, advance" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var vs = try parseVessels(a,
        \\[{"mmsi":209624000,"name":"DUYGU ","shipType":70},{"mmsi":1,"shipType":84}]
    );
    const sh = try parseShips(a,
        \\{"type":"FeatureCollection","features":[{"mmsi":209624000,"type":"Feature","geometry":{"type":"Point","coordinates":[23.926897,60.015455]},
        \\"properties":{"mmsi":209624000,"sog":10.0,"cog":360,"heading":318}}]}
    , &vs);
    try std.testing.expectEqual(@as(usize, 1), sh.len);
    try std.testing.expectEqualStrings("DUYGU", sh[0].name);
    try std.testing.expectEqual(@as(u8, 1), shipClass(sh[0].kind));
    try std.testing.expectEqual(@as(f32, 0), sh[0].trk);
    // 東へ 250 m/s で 1 時間 … 30 分で打ち切り: 赤道上で 450 km ≒ 4.05°
    const p = advance(.{ .lat = 0, .lon = 0, .trk = 90, .spd = 250 }, 3600);
    try std.testing.expectApproxEqAbs(@as(f32, 0), p[0], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 4.047), p[1], 0.01);
}
