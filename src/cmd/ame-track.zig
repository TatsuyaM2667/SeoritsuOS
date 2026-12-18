// ame-track: オペレーションスペースの「航空」「船舶」の地図のために、航空機・船の今の位置を集めて JSON の行で流す。
// ame-shell が地図を切り替えたときだけ起動し、戻したら止める(鍵の要らない公開データ。読み方は src/lib/track.zig)。
//
//   ame-track air   世界の全機(OpenSky Network。匿名は 1 日 400 クレジットなので 15 分ごと)と、
//                   見ている辺りの機体(adsb.lol。寄っているときだけ 10 秒ごと。便名つき)
//   ame-track sea   バルト海の船(Fintraffic Digitraffic の AIS。1 分ごと。船名・種類は 1 時間ごと)
//
// 見ている場所は ame-shell が $XDG_RUNTIME_DIR/ame-track.view に「緯度 経度 倍率」で書く。
// 書く行(p は 1 機・1 隻ごとに 緯度,経度,向き(度),速さ(m/s) の 4 つ):
//   {"k":"air","src":"OpenSky","t":受け取った時刻,"p":[…]}
//   {"k":"near","src":"adsb.lol","t":…,"p":[…],"nm":[便名,…]}
//   {"k":"sea","src":"Digitraffic","t":…,"p":[…],"ty":[分類,…],"nm":[船名,…]}   分類は track.shipClass
// 親が終わる(pipe が閉じる)と、待っている間でもすぐ終わる。
const std = @import("std");
const track = @import("ame_lib").track;

const UA = "Mozilla/5.0 (X11; Linux x86_64) ame-intel";

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    const g = gpa.allocator();
    const args = try std.process.argsAlloc(g);
    const sea = args.len > 1 and std.mem.eql(u8, args[1], "sea");
    var arena = std.heap.ArenaAllocator.init(g);
    // 船名・種類の表は 1 時間使い回す(長く持つので別の arena)
    var varena = std.heap.ArenaAllocator.init(g);
    var vessels: ?std.AutoHashMap(u32, track.Vessel) = null;
    var vessels_t: i64 = 0;
    var world_due: i64 = 0;
    var near_due: i64 = 0;
    var near_key: [3]i32 = .{ 999, 999, 0 };
    while (true) {
        const now = std.time.timestamp();
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        if (sea) {
            if (now >= world_due) {
                if (vessels == null or now - vessels_t > 3600) {
                    if (fetch(varena.allocator(), "https://meri.digitraffic.fi/api/ais/v1/vessels", 16 << 20)) |vj| {
                        vessels = track.parseVessels(varena.allocator(), vj) catch vessels;
                        vessels_t = now;
                    } else |_| {}
                }
                world_due = now + 60;
                if (fetch(a, "https://meri.digitraffic.fi/api/ais/v1/locations", 32 << 20)) |j| {
                    const ships = track.parseShips(a, j, if (vessels) |*v| v else null) catch &[_]track.Craft{};
                    try emit(a, "sea", "Digitraffic", now, ships, true);
                } else |_| world_due = now + 30;
            }
        } else {
            if (now >= world_due) {
                world_due = now + 900;
                if (fetch(a, "https://opensky-network.org/api/states/all", 32 << 20)) |j| {
                    const cs = track.parseOpenSky(a, j) catch &[_]track.Craft{};
                    try emit(a, "air", "OpenSky", now, cs, false);
                } else |_| world_due = now + 180;
            }
            // 寄っているときだけ、見ている辺りを細かく(半径は倍率に合わせて 60〜250 海里)
            if (readView()) |v| if (v[2] >= 2.0) {
                const key = [3]i32{ @intFromFloat(@round(v[0] * 2)), @intFromFloat(@round(v[1] * 2)), @intFromFloat(@round(v[2])) };
                const moved = !std.mem.eql(i32, &key, &near_key);
                if (now >= near_due or moved) {
                    near_key = key;
                    near_due = now + 10;
                    const r: u32 = @intFromFloat(std.math.clamp(900 / v[2], 60, 250));
                    var ub: [160]u8 = undefined;
                    const url = try std.fmt.bufPrint(&ub, "https://api.adsb.lol/v2/point/{d:.3}/{d:.3}/{d}", .{ v[0], v[1], r });
                    if (fetch(a, url, 8 << 20)) |j| {
                        const cs = track.parseAdsb(a, j) catch &[_]track.Craft{};
                        try emit(a, "near", "adsb.lol", now, cs, false);
                    } else |_| {}
                }
            };
        }
        // 2 秒ごとに見る場所を読み直す。親が終わって pipe が閉じたら(POLLERR / POLLHUP)すぐ終わる
        var pf = [_]std.posix.pollfd{.{ .fd = 1, .events = 0, .revents = 0 }};
        if ((std.posix.poll(&pf, 2000) catch 0) > 0) return;
    }
}

/// 見ている場所(緯度、経度、倍率)。ファイルが無ければ null
fn readView() ?[3]f32 {
    const rd = std.posix.getenv("XDG_RUNTIME_DIR") orelse return null;
    var pb: [512]u8 = undefined;
    const p = std.fmt.bufPrint(&pb, "{s}/ame-track.view", .{rd}) catch return null;
    var buf: [128]u8 = undefined;
    const s = std.fs.cwd().readFile(p, &buf) catch return null;
    var it = std.mem.tokenizeAny(u8, s, " \n");
    var v: [3]f32 = undefined;
    for (&v) |*x| x.* = std.fmt.parseFloat(f32, it.next() orelse return null) catch return null;
    return v;
}

/// 1 行にまとめて書く(数は小数 3 桁まで。数千機で 200KB ほど)
fn emit(a: std.mem.Allocator, k: []const u8, src: []const u8, t: i64, cs: []const track.Craft, ships: bool) !void {
    var out = std.ArrayList(u8).init(a);
    const w = out.writer();
    try w.print("{{\"k\":\"{s}\",\"src\":\"{s}\",\"t\":{d},\"p\":[", .{ k, src, t });
    for (cs, 0..) |c, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("{d:.3},{d:.3},{d:.0},{d:.1}", .{ c.lat, c.lon, c.trk, c.spd });
    }
    try w.writeByte(']');
    if (ships) {
        try w.writeAll(",\"ty\":[");
        for (cs, 0..) |c, i| {
            if (i > 0) try w.writeByte(',');
            try w.print("{d}", .{track.shipClass(c.kind)});
        }
        try w.writeByte(']');
    }
    // 名前は近くの機体と船だけ(世界の全機は数が多いので省く)
    if (ships or std.mem.eql(u8, k, "near")) {
        try w.writeAll(",\"nm\":[");
        for (cs, 0..) |c, i| {
            if (i > 0) try w.writeByte(',');
            try std.json.stringify(c.name[0..@min(c.name.len, 24)], .{}, w);
        }
        try w.writeByte(']');
    }
    try w.writeAll("}\n");
    // 親がいなくなっていたら終わる
    std.io.getStdOut().writeAll(out.items) catch std.process.exit(0);
}

fn fetch(a: std.mem.Allocator, url: []const u8, max: usize) ![]u8 {
    const r = try std.process.Child.run(.{ .allocator = a, .argv = &.{ "ame-yatagarasu", "-s", "-L", "-f", "--compressed", "--max-time", "40", "-A", UA, "-H", "Digitraffic-User: ame-shell", url }, .max_output_bytes = max });
    if (r.term != .Exited or r.term.Exited != 0) return error.FetchFailed;
    return r.stdout;
}
