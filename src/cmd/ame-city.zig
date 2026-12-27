// ame-city: オペレーションスペースの「都市」(PLATEAU の 3D 地図)のために、建物・道と線路・今動いているものを集めて JSON の行で流す。
// ame-shell が都市の画面を出している間だけ起動し、戻したら止める。見ている場所は ame-shell が $XDG_RUNTIME_DIR/ame-city.view に「緯度 経度」で書く。
// どれも鍵の要らない公開データ:
//   {"k":"bldg","m":メッシュ,"path":…,"n":数}  PLATEAU の CityGML(地域メッシュ 1km ごと)の建物の足元と高さ。手元に .pbl で置き、2 回目からはそれを使う
//   {"k":"net","path":…,"d":{"st":[[緯度,経度,駅名,会社]],"pl":[[緯度,経度,名前,種類,ドメイン]],"rv":[[川の名前,緯度,経度]]}}
//                          OpenStreetMap(Overpass)の道路・線路・川と、駅・名前のある建物(.pnt と .json で手元に。7 日使う)
//   {"k":"logo","d":ドメイン,"path":…}  会社・施設のサイトのアイコン(PNG)
//   {"k":"news","n":[…]}   その都市の事件・事故・火事(Google ニュース。見出しの地名から場所を当てる。10 分ごと)
//   {"k":"delay","d":[…]}  その地方の鉄道の運行情報(Yahoo!路線情報。5 分ごと)
//   {"k":"cam","c":[…]}    その都市のライブカメラ(YouTube の生配信。縮小画像と 360p の映像の URL)
//   {"k":"train","tr":[…]}  都営地下鉄の今いる駅間(ODPT の公開 API。東京の辺りだけ。30 秒ごと)
//   {"k":"bus","bs":[…]}    都営バスの今いる停留所間(同じ。見ている辺りだけ)
//   {"k":"traffic","p":[…]} 国道の観測点の 5 分間の交通量(JARTIC。約 20 分遅れ。5 分ごと)
//   {"k":"air","p":[…]}     見ている辺りの航空機(adsb.lol。高さつき。10 秒ごと)
//   {"k":"wx",…}            今の天気(Open-Meteo。10 分ごと)
// 親が終わる(pipe が閉じる)と、待っている間でもすぐ終わる。
const std = @import("std");
const plateau = @import("ame_lib").plateau;
const citydata = @import("ame_lib").citydata;

const UA = "Mozilla/5.0 (X11; Linux x86_64) ame-intel";
var out_mu: std.Thread.Mutex = .{};
var view_lat: f64 = 0;
var view_lon: f64 = 0;
var view_mu: std.Thread.Mutex = .{};

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    const g = gpa.allocator();
    const args = try std.process.argsAlloc(g);
    if (args.len < 3) {
        std.debug.print("使い方: ame-city 緯度 経度\n", .{});
        return;
    }
    view_lat = try std.fmt.parseFloat(f64, args[1]);
    view_lon = try std.fmt.parseFloat(f64, args[2]);
    // 都道府県・市区町村の名前(ニュース・運行情報・ライブカメラを探すのに使う)
    if (args.len >= 5) {
        pref_name = args[3];
        city_name = args[4];
    }
    const th = try std.Thread.spawn(.{}, buildingsLoop, .{});
    th.detach();
    (try std.Thread.spawn(.{}, logosLoop, .{})).detach();
    (try std.Thread.spawn(.{}, camsLoop, .{})).detach();

    var arena = std.heap.ArenaAllocator.init(g);
    var due = [_]i64{0} ** 8;
    var net_at: [2]f64 = .{ 999, 999 };
    var odpt = Odpt{ .ar = std.heap.ArenaAllocator.init(g) };
    while (true) {
        readView();
        view_mu.lock();
        const lat = view_lat;
        const lon = view_lon;
        view_mu.unlock();
        const now = std.time.timestamp();
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        // 道路・線路: 見ている所が 1.2km 以上動いたら取り直す
        if (@abs(lat - net_at[0]) * 111_000 > 1200 or @abs(lon - net_at[1]) * 90_000 > 1200) {
            if (network(a, lat, lon)) net_at = .{ lat, lon };
        }
        const tokyo = @abs(lat - 35.69) < 0.3 and @abs(lon - 139.7) < 0.4;
        if (tokyo and now >= due[0]) {
            due[0] = now + 30;
            odpt.trains(a) catch {};
            odpt.buses(a, lat, lon) catch {};
        }
        if (now >= due[2]) {
            due[2] = now + 300;
            traffic(a, lat, lon) catch {
                due[2] = now + 60;
            };
        }
        if (now >= due[3]) {
            due[3] = now + 10;
            planes(a, lat, lon) catch {};
        }
        // ニュースは道(地名)を読んだあとに。運行情報は 5 分ごと
        if (now >= due[5] and net_at[0] != 999) {
            due[5] = now + 600;
            news(a) catch {
                due[5] = now + 120;
            };
        }
        if (now >= due[6]) {
            due[6] = now + 300;
            delays(a) catch {
                due[6] = now + 120;
            };
        }
        if (now >= due[4]) {
            due[4] = now + 600;
            weather(a, lat, lon) catch {
                due[4] = now + 120;
            };
        }
        var pf = [_]std.posix.pollfd{.{ .fd = 1, .events = 0, .revents = 0 }};
        if ((std.posix.poll(&pf, 2000) catch 0) > 0) std.process.exit(0);
    }
}

fn readView() void {
    const rd = std.posix.getenv("XDG_RUNTIME_DIR") orelse return;
    var pb: [512]u8 = undefined;
    const p = std.fmt.bufPrint(&pb, "{s}/ame-city.view", .{rd}) catch return;
    var buf: [128]u8 = undefined;
    const s = std.fs.cwd().readFile(p, &buf) catch return;
    var it = std.mem.tokenizeAny(u8, s, " \n");
    const la = std.fmt.parseFloat(f64, it.next() orelse return) catch return;
    const lo = std.fmt.parseFloat(f64, it.next() orelse return) catch return;
    view_mu.lock();
    view_lat = la;
    view_lon = lo;
    view_mu.unlock();
}

fn emitRaw(line: []const u8) void {
    out_mu.lock();
    defer out_mu.unlock();
    std.io.getStdOut().writeAll(line) catch std.process.exit(0);
}

fn emit(v: anytype) void {
    var out = std.ArrayList(u8).init(std.heap.page_allocator);
    defer out.deinit();
    std.json.stringify(v, .{}, out.writer()) catch return;
    out.append('\n') catch return;
    emitRaw(out.items);
}

fn fetch(a: std.mem.Allocator, url: []const u8, max: usize) ![]u8 {
    const r = try @import("ame_lib").run.run(.{ .allocator = a, .argv = &.{ "ame-yatagarasu", "-s", "-L", "-f", "--compressed", "--max-time", "60", "-A", UA, url }, .max_output_bytes = max });
    if (r.term != .Exited or r.term.Exited != 0) return error.FetchFailed;
    return r.stdout;
}

fn cacheDir(buf: []u8) ![]const u8 {
    if (std.posix.getenv("XDG_CACHE_HOME")) |x| return std.fmt.bufPrint(buf, "{s}/ame-shell/plateau", .{x});
    const home = std.posix.getenv("HOME") orelse return error.NoHome;
    return std.fmt.bufPrint(buf, "{s}/.cache/ame-shell/plateau", .{home});
}

// ---------------------------------------------------------------------------
// 建物(別の糸で。1 メッシュの GML は都心だと 20MB ほど届き、展開して 160MB を流し読み)
// ---------------------------------------------------------------------------

fn buildingsLoop() void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    var done = std.AutoHashMap(u32, void).init(gpa.allocator());
    while (true) {
        view_mu.lock();
        const lat = view_lat;
        const lon = view_lon;
        view_mu.unlock();
        // 見ている所のメッシュと周りの 8 つ(近い順)
        const c = plateau.meshOf(lat, lon);
        const sw = plateau.meshSW(c);
        var todo: ?u32 = null;
        outer: for ([_][2]i32{ .{ 0, 0 }, .{ 0, 1 }, .{ 1, 0 }, .{ 0, -1 }, .{ -1, 0 }, .{ 1, 1 }, .{ 1, -1 }, .{ -1, 1 }, .{ -1, -1 } }) |d| {
            const la = sw[0] + (@as(f64, @floatFromInt(d[0])) + 0.5) * plateau.MESH_DLAT;
            const lo = sw[1] + (@as(f64, @floatFromInt(d[1])) + 0.5) * plateau.MESH_DLON;
            const m = plateau.meshOf(la, lo);
            if (!done.contains(m)) {
                todo = m;
                break :outer;
            }
        }
        if (todo) |m| {
            done.put(m, {}) catch {};
            var ar = std.heap.ArenaAllocator.init(gpa.allocator());
            loadMesh(ar.allocator(), m) catch |e| std.log.warn("PLATEAU {d}: {s}", .{ m, @errorName(e) });
            ar.deinit();
        } else std.time.sleep(2 * std.time.ns_per_s);
    }
}

fn loadMesh(a: std.mem.Allocator, m: u32) !void {
    var db: [512]u8 = undefined;
    const dir = try cacheDir(&db);
    std.fs.cwd().makePath(dir) catch {};
    const path = try std.fmt.allocPrint(a, "{s}/{d}.pbl", .{ dir, m });
    if (std.fs.cwd().statFile(path)) |st| {
        // 建物の無いメッシュは 0 バイトの印
        if (st.size > 0) emit(.{ .k = "bldg", .m = m, .path = path, .n = 0 });
        return;
    } else |_| {}
    var ub: [128]u8 = undefined;
    const api = try std.fmt.bufPrint(&ub, "https://api.plateau.reearth.io/datacatalog/citygml/m:{d}", .{m});
    const j = try fetch(a, api, 4 << 20);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, j, .{});
    var r = plateau.GmlReader.init(a);
    var code_buf: [16]u8 = undefined;
    const code = try std.fmt.bufPrint(&code_buf, "{d}", .{m});
    var found = false;
    if (v.object.get("cities")) |cs| if (cs == .array) for (cs.array.items) |city| {
        const files = (city.object.get("files") orelse continue);
        const bl = files.object.get("bldg") orelse continue;
        if (bl != .array) continue;
        for (bl.array.items) |f| {
            const fc = f.object.get("code") orelse continue;
            const fu = f.object.get("url") orelse continue;
            if (fc != .string or fu != .string or !std.mem.eql(u8, fc.string, code)) continue;
            found = true;
            try stream(fu.string, &r);
        }
    };
    const bs = try r.finish();
    const bin = if (found and bs.len > 0) try plateau.encode(a, m, bs) else "";
    // 書きかけを読まないよう、別の名前に書いてから置き換える
    const tmp = try std.fmt.allocPrint(a, "{s}.part", .{path});
    try std.fs.cwd().writeFile(.{ .sub_path = tmp, .data = bin });
    try std.fs.cwd().rename(tmp, path);
    if (bin.len > 0) emit(.{ .k = "bldg", .m = m, .path = path, .n = bs.len });
}

/// 届くそばから GmlReader に渡す(全部をメモリに溜めない)
fn stream(url: []const u8, r: *plateau.GmlReader) !void {
    var ch = std.process.Child.init(&.{ "ame-yatagarasu", "-s", "-L", "-f", "--compressed", "--max-time", "900", "-A", UA, url }, std.heap.page_allocator);
    ch.stdout_behavior = .Pipe;
    ch.stderr_behavior = .Ignore;
    try ch.spawn();
    var buf: [256 * 1024]u8 = undefined;
    while (true) {
        const n = ch.stdout.?.read(&buf) catch break;
        if (n == 0) break;
        try r.feed(buf[0..n]);
    }
    _ = ch.wait() catch {};
}

// ---------------------------------------------------------------------------
// 道路・線路(OpenStreetMap の Overpass)。.pnt: "PNT1" 中心の緯度・経度(f64)、線の数(u32)、
// 線ごとに 種類(u8: 0 高速 1 国道など 2 県道など 3 生活道路 10 鉄道 11 地下鉄 12 路面・モノレール)・点の数(u16)・点(中心からの東・北、i16 の 0.5m)
// ---------------------------------------------------------------------------

fn roadKind(h: []const u8) ?u8 {
    const T = struct { []const u8, u8 };
    for ([_]T{ .{ "motorway", 0 }, .{ "trunk", 1 }, .{ "primary", 1 }, .{ "secondary", 2 }, .{ "tertiary", 2 }, .{ "residential", 3 }, .{ "unclassified", 3 } }) |e| if (std.mem.eql(u8, h, e[0])) return e[1];
    return null;
}
fn railKind(h: []const u8) ?u8 {
    if (std.mem.eql(u8, h, "rail")) return 10;
    if (std.mem.eql(u8, h, "subway")) return 11;
    if (std.mem.eql(u8, h, "light_rail") or std.mem.eql(u8, h, "monorail") or std.mem.eql(u8, h, "tram")) return 12;
    return null;
}

/// 地名(駅・建物・川)と座標。ニュースの場所当てに使う(network が書き、本の糸が読む)
const Name = struct { lat: f64, lon: f64, name: []const u8 };
var names_ar = std.heap.ArenaAllocator.init(std.heap.page_allocator);
var names: std.ArrayList(Name) = std.ArrayList(Name).init(std.heap.page_allocator);
var names_mu: std.Thread.Mutex = .{};

fn network(a: std.mem.Allocator, lat: f64, lon: f64) bool {
    const R = 2500.0;
    const dla = R / plateau.M_PER_DEG_LAT;
    const dlo = R / plateau.mPerDegLon(lat);
    var db: [512]u8 = undefined;
    const dir = cacheDir(&db) catch return false;
    std.fs.cwd().makePath(dir) catch {};
    const key = plateau.meshOf(lat, lon);
    // net3: 駅の会社・建物の名前と種類・川も入れた形(前の net- は使わない)
    const path = std.fmt.allocPrint(a, "{s}/net3-{d}.pnt", .{ dir, key }) catch return false;
    const spath = std.fmt.allocPrint(a, "{s}/net3-{d}.json", .{ dir, key }) catch return false;
    const fresh = if (std.fs.cwd().statFile(path)) |st| std.time.nanoTimestamp() - st.mtime < 7 * 24 * 3600 * std.time.ns_per_s else |_| false;
    if (!fresh) {
        var bb: [96]u8 = undefined;
        const b = std.fmt.bufPrint(&bb, "({d:.5},{d:.5},{d:.5},{d:.5})", .{ lat - dla, lon - dlo, lat + dla, lon + dlo }) catch return false;
        // 道・線路・川・駅は形ごと、名前のある建物・施設は真ん中の点とタグだけ
        const q = std.mem.concat(a, u8, &.{
            "[out:json][timeout:120];(",
            "way[\"highway\"~\"^(motorway|trunk|primary|secondary|tertiary|residential|unclassified)$\"]",
            b,
            ";",
            "way[\"railway\"~\"^(rail|subway|light_rail|monorail|tram)$\"]",
            b,
            ";",
            "way[\"waterway\"~\"^(river|canal)$\"]",
            b,
            ";",
            "node[\"railway\"=\"station\"]",
            b,
            ";",
            ");out geom;(",
            "nwr[\"name\"][\"amenity\"~\"^(hospital|school|university|college|police|fire_station|townhall|library|theatre|cinema|embassy|courthouse)$\"]",
            b,
            ";",
            "nwr[\"name\"][\"tourism\"~\"^(museum|hotel|attraction|gallery)$\"]",
            b,
            ";",
            "nwr[\"name\"][\"shop\"~\"^(mall|department_store)$\"]",
            b,
            ";",
            "nwr[\"name\"][\"office\"]",
            b,
            ";",
            "way[\"name\"][\"building\"~\"^(office|commercial|retail|hotel|hospital|university|train_station|government|public|civic|stadium)$\"]",
            b,
            ";",
            ");out center tags;",
        }) catch return false;
        // 公開の Overpass は混むと断るので、順に試す(問い合わせは POST の本文で)
        const j = for ([_][]const u8{ "https://overpass.private.coffee/api/interpreter", "https://overpass-api.de/api/interpreter", "https://overpass.kumi.systems/api/interpreter" }) |srv| {
            const r = @import("ame_lib").run.run(.{ .allocator = a, .argv = &.{ "ame-yatagarasu", "-s", "-L", "-f", "--compressed", "--max-time", "60", "-A", UA, "-d", q, srv }, .max_output_bytes = 96 << 20 }) catch continue;
            if (r.term == .Exited and r.term.Exited == 0 and r.stdout.len > 0 and r.stdout[0] == 0x7b) break r.stdout;
        } else return false;
        const v = std.json.parseFromSliceLeaky(std.json.Value, a, j, .{}) catch return false;
        const els = (v.object.get("elements") orelse return false);
        if (els != .array) return false;
        var bin = std.ArrayList(u8).init(a);
        // 駅 [緯度,経度,名前,会社] · 建物 [緯度,経度,名前,種類,ドメイン] · 川 [名前,緯度,経度]
        const St = struct { f64, f64, []const u8, []const u8 };
        const Pl = struct { f64, f64, []const u8, []const u8, []const u8 };
        const Rv = struct { []const u8, f64, f64 };
        var sts = std.ArrayList(St).init(a);
        var pls = std.ArrayList(Pl).init(a);
        var rvs = std.ArrayList(Rv).init(a);
        const w = bin.writer();
        w.writeAll("PNT1") catch return false;
        w.writeAll(std.mem.asBytes(&lat)) catch return false;
        w.writeAll(std.mem.asBytes(&lon)) catch return false;
        w.writeInt(u32, 0, .little) catch return false;
        var n: u32 = 0;
        const kx = plateau.mPerDegLon(lat);
        for (els.array.items) |e| {
            const tags = e.object.get("tags") orelse continue;
            if (tags != .object) continue;
            const name = sv(tags, "name");
            // 名前のある建物・施設(out center)
            if (e.object.get("center") != null or (e.object.get("geometry") == null and tags.object.get("railway") == null)) {
                if (name.len == 0 or pls.items.len >= 800) continue;
                const cpos = e.object.get("center") orelse e;
                const la = num(cpos.object.get("lat") orelse .null);
                const lo = num(cpos.object.get("lon") orelse .null);
                if (la == 0) continue;
                var kind: []const u8 = "";
                for ([_][]const u8{ "amenity", "tourism", "shop", "office", "building", "leisure" }) |k| if (citydata.placeKind(k, sv(tags, k))) |kn| {
                    kind = kn;
                    break;
                };
                if (kind.len == 0 and sv(tags, "office").len > 0) kind = "オフィス";
                var site: []const u8 = "";
                for ([_][]const u8{ "website", "contact:website", "brand:website", "url" }) |k| {
                    site = citydata.domainOf(sv(tags, k));
                    if (site.len > 0) break;
                }
                pls.append(.{ la, lo, name, kind, site }) catch {};
                continue;
            }
            if (e.object.get("type")) |t| if (t == .string and std.mem.eql(u8, t.string, "node")) {
                const la = e.object.get("lat") orelse continue;
                const lo = e.object.get("lon") orelse continue;
                // 会社: operator が無い駅は network(「東急」など)で
                const opn = if (sv(tags, "operator").len > 0) sv(tags, "operator") else sv(tags, "network");
                if (name.len > 0 and la == .float and lo == .float) sts.append(.{ la.float, lo.float, name, opn }) catch {};
                continue;
            };
            const kind = blk: {
                if (tags.object.get("highway")) |h| if (h == .string) if (roadKind(h.string)) |k| break :blk k;
                if (tags.object.get("railway")) |h| if (h == .string) if (railKind(h.string)) |k| break :blk k;
                if (tags.object.get("waterway") != null) break :blk @as(u8, 20);
                continue;
            };
            const geom = e.object.get("geometry") orelse continue;
            if (geom != .array or geom.array.items.len < 2 or geom.array.items.len > 65535) continue;
            if (kind == 20 and name.len > 0) {
                const mid = geom.array.items[geom.array.items.len / 2];
                rvs.append(.{ name, num(mid.object.get("lat") orelse .null), num(mid.object.get("lon") orelse .null) }) catch {};
            }
            w.writeByte(kind) catch return false;
            w.writeInt(u16, @intCast(geom.array.items.len), .little) catch return false;
            for (geom.array.items) |p| {
                const la = num(p.object.get("lat") orelse .null);
                const lo = num(p.object.get("lon") orelse .null);
                w.writeInt(i16, @intFromFloat(std.math.clamp((lo - lon) * kx * 2, -32767, 32767)), .little) catch return false;
                w.writeInt(i16, @intFromFloat(std.math.clamp((la - lat) * plateau.M_PER_DEG_LAT * 2, -32767, 32767)), .little) catch return false;
            }
            n += 1;
        }
        std.mem.writeInt(u32, bin.items[20..24], n, .little);
        var sj = std.ArrayList(u8).init(a);
        std.json.stringify(.{ .st = sts.items, .pl = pls.items, .rv = rvs.items }, .{}, sj.writer()) catch return false;
        std.fs.cwd().writeFile(.{ .sub_path = spath, .data = sj.items }) catch return false;
        std.fs.cwd().writeFile(.{ .sub_path = path, .data = bin.items }) catch return false;
    }
    const sj = std.fs.cwd().readFileAlloc(a, spath, 16 << 20) catch "{}";
    // ニュースの場所当て用の地名と、ロゴを取るドメイン
    if (std.json.parseFromSliceLeaky(struct { st: []const std.json.Value = &.{}, pl: []const std.json.Value = &.{}, rv: []const std.json.Value = &.{} }, a, sj, .{ .ignore_unknown_fields = true })) |d| {
        names_mu.lock();
        _ = names_ar.reset(.retain_capacity);
        names.clearRetainingCapacity();
        const na = names_ar.allocator();
        for (d.st) |s| if (s == .array and s.array.items.len >= 4 and s.array.items[2] == .string) {
            names.append(.{ .lat = num(s.array.items[0]), .lon = num(s.array.items[1]), .name = na.dupe(u8, s.array.items[2].string) catch "" }) catch {};
            if (s.array.items[3] == .string) {
                var it = std.mem.splitScalar(u8, s.array.items[3].string, ';');
                while (it.next()) |o| if (citydata.opOf(o)) |op| wantLogo(op.site);
            }
        };
        for (d.pl) |s| if (s == .array and s.array.items.len >= 5 and s.array.items[2] == .string) {
            names.append(.{ .lat = num(s.array.items[0]), .lon = num(s.array.items[1]), .name = na.dupe(u8, s.array.items[2].string) catch "" }) catch {};
            if (s.array.items[4] == .string) wantLogo(s.array.items[4].string);
        };
        for (d.rv) |s| if (s == .array and s.array.items.len >= 3 and s.array.items[0] == .string) {
            names.append(.{ .lat = num(s.array.items[1]), .lon = num(s.array.items[2]), .name = na.dupe(u8, s.array.items[0].string) catch "" }) catch {};
        };
        names_mu.unlock();
    } else |_| {}
    var out = std.ArrayList(u8).init(a);
    out.writer().print("{{\"k\":\"net\",\"path\":\"{s}\",\"d\":{s}}}\n", .{ path, sj }) catch return false;
    emitRaw(out.items);
    return true;
}

// ---------------------------------------------------------------------------
// ロゴ(会社・施設のサイトのアイコン。Google の favicon の取り出し口から 64px の PNG。手元に置いて使い回す)
// ---------------------------------------------------------------------------

var logo_q: std.ArrayList([]const u8) = std.ArrayList([]const u8).init(std.heap.page_allocator);
var logo_seen: std.StringHashMap(void) = std.StringHashMap(void).init(std.heap.page_allocator);
var logo_mu: std.Thread.Mutex = .{};

fn wantLogo(d: []const u8) void {
    if (d.len == 0) return;
    logo_mu.lock();
    defer logo_mu.unlock();
    // shortcut: 1 回の起動で 160 個まで。街を巡ると増えるが、それ以上はロゴなしで名前だけ
    if (logo_seen.contains(d) or logo_seen.count() >= 160) return;
    const k = std.heap.page_allocator.dupe(u8, d) catch return;
    logo_seen.put(k, {}) catch return;
    logo_q.append(k) catch {};
}

fn logosLoop() void {
    while (true) {
        logo_mu.lock();
        const d = logo_q.popOrNull();
        logo_mu.unlock();
        const dom = d orelse {
            std.time.sleep(2 * std.time.ns_per_s);
            continue;
        };
        var ar = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer ar.deinit();
        const a = ar.allocator();
        var db: [512]u8 = undefined;
        const dir = cacheDir(&db) catch continue;
        const ldir = std.fmt.allocPrint(a, "{s}/logo", .{dir}) catch continue;
        std.fs.cwd().makePath(ldir) catch {};
        const p = std.fmt.allocPrint(a, "{s}/{s}.png", .{ ldir, dom }) catch continue;
        std.fs.cwd().access(p, .{}) catch {
            const url = std.fmt.allocPrint(a, "https://www.google.com/s2/favicons?domain={s}&sz=64", .{dom}) catch continue;
            const png = fetch(a, url, 1 << 20) catch continue;
            if (png.len < 8 or !std.mem.eql(u8, png[1..4], "PNG")) continue;
            std.fs.cwd().writeFile(.{ .sub_path = p, .data = png }) catch continue;
        };
        emit(.{ .k = "logo", .d = dom, .path = p });
    }
}

fn num(v: std.json.Value) f64 {
    return switch (v) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        .string => |s| std.fmt.parseFloat(f64, s) catch 0,
        else => 0,
    };
}
fn sv(o: std.json.Value, k: []const u8) []const u8 {
    if (o != .object) return "";
    const v = o.object.get(k) orelse return "";
    return if (v == .string) v.string else "";
}

// ---------------------------------------------------------------------------
// 都営の電車・バス(ODPT の公開 API。駅・停留所の位置は 1 日使い回す)
// ---------------------------------------------------------------------------

const Pt = struct { lat: f64, lon: f64, name: []const u8 };
const Odpt = struct {
    ar: std.heap.ArenaAllocator,
    st: ?std.StringHashMap(Pt) = null,
    poles: ?std.StringHashMap(Pt) = null,
    loaded: i64 = 0,

    fn places(self: *Odpt) void {
        const now = std.time.timestamp();
        if (self.st != null and now - self.loaded < 86400) return;
        _ = self.ar.reset(.free_all);
        const a = self.ar.allocator();
        self.st = load(a, "https://api-public.odpt.org/api/v4/odpt:Station?odpt:operator=odpt.Operator:Toei");
        self.poles = load(a, "https://api-public.odpt.org/api/v4/odpt:BusstopPole?odpt:operator=odpt.Operator:Toei");
        self.loaded = now;
    }

    fn load(a: std.mem.Allocator, url: []const u8) ?std.StringHashMap(Pt) {
        const j = fetch(a, url, 64 << 20) catch return null;
        const v = std.json.parseFromSliceLeaky(std.json.Value, a, j, .{}) catch return null;
        if (v != .array) return null;
        var m = std.StringHashMap(Pt).init(a);
        for (v.array.items) |e| {
            const id = sv(e, "owl:sameAs");
            const la = num(if (e == .object) e.object.get("geo:lat") orelse .null else .null);
            const lo = num(if (e == .object) e.object.get("geo:long") orelse .null else .null);
            if (id.len == 0 or la == 0) continue;
            m.put(id, .{ .lat = la, .lon = lo, .name = sv(e, "dc:title") }) catch {};
        }
        return m;
    }

    fn trains(self: *Odpt, a: std.mem.Allocator) !void {
        self.places();
        const st = self.st orelse return;
        const j = try fetch(a, "https://api-public.odpt.org/api/v4/odpt:Train?odpt:operator=odpt.Operator:Toei", 8 << 20);
        const v = try std.json.parseFromSliceLeaky(std.json.Value, a, j, .{});
        if (v != .array) return;
        const T = struct { id: []const u8, line: []const u8, a: [2]f64, b: [2]f64, dl: i64, to: []const u8 };
        var out = std.ArrayList(T).init(a);
        for (v.array.items) |e| {
            const from = st.get(sv(e, "odpt:fromStation")) orelse continue;
            const to = st.get(sv(e, "odpt:toStation")) orelse from;
            const rw = sv(e, "odpt:railway");
            const delay = num(e.object.get("odpt:delay") orelse .null);
            try out.append(.{ .id = sv(e, "odpt:trainNumber"), .line = rw[@min(rw.len, (std.mem.lastIndexOfScalar(u8, rw, '.') orelse 0) + 1)..], .a = .{ from.lat, from.lon }, .b = .{ to.lat, to.lon }, .dl = @intFromFloat(delay), .to = to.name });
        }
        emit(.{ .k = "train", .src = "ODPT(都営)", .tr = out.items });
    }

    fn buses(self: *Odpt, a: std.mem.Allocator, lat: f64, lon: f64) !void {
        self.places();
        const poles = self.poles orelse return;
        const j = try fetch(a, "https://api-public.odpt.org/api/v4/odpt:Bus?odpt:operator=odpt.Operator:Toei", 16 << 20);
        const v = try std.json.parseFromSliceLeaky(std.json.Value, a, j, .{});
        if (v != .array) return;
        const B = struct { id: []const u8, r: []const u8, a: [2]f64, b: [2]f64 };
        var out = std.ArrayList(B).init(a);
        for (v.array.items) |e| {
            const from = poles.get(sv(e, "odpt:fromBusstopPole")) orelse continue;
            const to = poles.get(sv(e, "odpt:toBusstopPole")) orelse from;
            // 見ている辺り(約 6km 四方)だけ
            if (@abs(from.lat - lat) > 0.03 or @abs(from.lon - lon) > 0.04) continue;
            const note = sv(e, "odpt:note");
            try out.append(.{ .id = sv(e, "odpt:busNumber"), .r = note[0..@min(note.len, (std.mem.indexOfScalar(u8, note, ' ') orelse note.len))], .a = .{ from.lat, from.lon }, .b = .{ to.lat, to.lon } });
        }
        emit(.{ .k = "bus", .src = "ODPT(都営)", .bs = out.items });
    }
};

// ---------------------------------------------------------------------------
// 交通量(JARTIC の 5 分間値。約 20 分遅れで出るので 25 分前の 5 分)
// ---------------------------------------------------------------------------

fn traffic(a: std.mem.Allocator, lat: f64, lon: f64) !void {
    const t = std.time.timestamp() + 9 * 3600 - 25 * 60;
    const es = std.time.epoch.EpochSeconds{ .secs = @intCast(@divFloor(t, 300) * 300) };
    const day = es.getEpochDay().calculateYearDay();
    const md = day.calculateMonthDay();
    const ds = es.getDaySeconds();
    var tb: [16]u8 = undefined;
    const tc = try std.fmt.bufPrint(&tb, "{d:0>4}{d:0>2}{d:0>2}{d:0>2}{d:0>2}", .{ day.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour() });
    const filter = try std.fmt.allocPrint(a, "道路種別='3' AND 時間コード={s} AND BBOX(ジオメトリ,{d:.4},{d:.4},{d:.4},{d:.4},'EPSG:4326')", .{ tc, lon - 0.06, lat - 0.05, lon + 0.06, lat + 0.05 });
    const url = try std.fmt.allocPrint(a, "https://api.jartic-open-traffic.org/geoserver?service=WFS&version=2.0.0&request=GetFeature&typeNames=t_travospublic_measure_5m&srsName=EPSG:4326&outputFormat=application/json&exceptions=application/json&cql_filter={%}", .{std.Uri.Component{ .raw = filter }});
    const j = try fetch(a, url, 8 << 20);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, j, .{});
    const fs = v.object.get("features") orelse return error.Bad;
    if (fs != .array) return error.Bad;
    const P = struct { lat: f64, lon: f64, v: f64 };
    var out = std.ArrayList(P).init(a);
    for (fs.array.items) |f| {
        const g = f.object.get("geometry") orelse continue;
        const co = g.object.get("coordinates") orelse continue;
        if (co != .array or co.array.items.len == 0) continue;
        const p0 = co.array.items[0];
        if (p0 != .array or p0.array.items.len < 2) continue;
        const pr = f.object.get("properties") orelse continue;
        var vol: f64 = 0;
        for ([_][]const u8{ "上り・小型交通量", "上り・大型交通量", "上り・車種判別不能交通量", "下り・小型交通量", "下り・大型交通量", "下り・車種判別不能交通量" }) |k| vol += @max(num(pr.object.get(k) orelse .null), 0);
        try out.append(.{ .lat = num(p0.array.items[1]), .lon = num(p0.array.items[0]), .v = vol });
    }
    emit(.{ .k = "traffic", .src = "JARTIC", .at = tc, .p = out.items });
}

// ---------------------------------------------------------------------------
// 航空機(adsb.lol。半径 25 海里)・天気(Open-Meteo)
// ---------------------------------------------------------------------------

fn planes(a: std.mem.Allocator, lat: f64, lon: f64) !void {
    var ub: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&ub, "https://api.adsb.lol/v2/point/{d:.3}/{d:.3}/25", .{ lat, lon });
    const j = try fetch(a, url, 8 << 20);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, j, .{});
    const ac = v.object.get("ac") orelse return;
    if (ac != .array) return;
    const P = struct { lat: f64, lon: f64, alt: f64, trk: f64, spd: f64, cs: []const u8 };
    var out = std.ArrayList(P).init(a);
    for (ac.array.items) |e| {
        const alt = e.object.get("alt_baro") orelse continue;
        if (alt == .string) continue; // "ground"
        const cs = std.mem.trim(u8, sv(e, "flight"), " @");
        try out.append(.{ .lat = num(e.object.get("lat") orelse .null), .lon = num(e.object.get("lon") orelse .null), .alt = num(alt) * 0.3048, .trk = num(e.object.get("track") orelse .null), .spd = num(e.object.get("gs") orelse .null) * 0.514444, .cs = cs });
    }
    emit(.{ .k = "air", .src = "adsb.lol", .p = out.items });
}

fn weather(a: std.mem.Allocator, lat: f64, lon: f64) !void {
    var ub: [256]u8 = undefined;
    const url = try std.fmt.bufPrint(&ub, "https://api.open-meteo.com/v1/forecast?latitude={d:.3}&longitude={d:.3}&current=temperature_2m,precipitation,cloud_cover,is_day,weather_code,wind_speed_10m,wind_direction_10m", .{ lat, lon });
    const j = try fetch(a, url, 1 << 20);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, j, .{});
    const c = v.object.get("current") orelse return error.Bad;
    emit(.{
        .k = "wx",
        .temp = num(c.object.get("temperature_2m") orelse .null),
        .rain = num(c.object.get("precipitation") orelse .null),
        .cloud = num(c.object.get("cloud_cover") orelse .null),
        .day = num(c.object.get("is_day") orelse .null) > 0,
        .code = num(c.object.get("weather_code") orelse .null),
        .wind = num(c.object.get("wind_speed_10m") orelse .null),
        .wdir = num(c.object.get("wind_direction_10m") orelse .null),
    });
}

// ---------------------------------------------------------------------------
// その都市の事件・事故・火事(Google ニュースの RSS。10 分ごと)と、地方の運行情報(Yahoo!路線情報。5 分ごと)
// ---------------------------------------------------------------------------

var city_name: []const u8 = "";
var pref_name: []const u8 = "";

fn news(a: std.mem.Allocator) !void {
    if (city_name.len == 0) return;
    const q = try std.fmt.allocPrint(a, "\"{s}\" (事故 OR 事件 OR 火事 OR 火災 OR 逮捕 OR 衝突) when:2d", .{city_name});
    const url = try std.fmt.allocPrint(a, "https://news.google.com/rss/search?q={%}&hl=ja&gl=JP&ceid=JP:ja", .{std.Uri.Component{ .raw = q }});
    const xml = try fetch(a, url, 4 << 20);
    const items = try citydata.parseRss(a, xml);
    const N = struct { title: []const u8, src: []const u8, url: []const u8, t: i64, kind: []const u8, lat: f64, lon: f64, loc: bool, place: []const u8 };
    var out = std.ArrayList(N).init(a);
    names_mu.lock();
    defer names_mu.unlock();
    var nl = try a.alloc([]const u8, names.items.len);
    for (names.items, 0..) |n, i| nl[i] = n.name;
    for (items) |it| {
        const k = citydata.classify(it.title) orelse continue;
        var n = N{ .title = it.title, .src = it.src, .url = it.url, .t = it.t, .kind = citydata.kindName(k), .lat = 0, .lon = 0, .loc = false, .place = "" };
        if (citydata.locate(it.title, nl)) |i| {
            n.lat = names.items[i].lat;
            n.lon = names.items[i].lon;
            n.loc = true;
            n.place = names.items[i].name;
        }
        try out.append(n);
        if (out.items.len >= 20) break;
    }
    emit(.{ .k = "news", .n = out.items });
}

fn delays(a: std.mem.Allocator) !void {
    var ub: [96]u8 = undefined;
    const url = try std.fmt.bufPrint(&ub, "https://transit.yahoo.co.jp/diainfo/area/{d}", .{citydata.yahooArea(pref_name)});
    const html = try fetch(a, url, 4 << 20);
    const d = try citydata.parseYahoo(a, html);
    emit(.{ .k = "delay", .d = d });
}

// ---------------------------------------------------------------------------
// ライブカメラ(YouTube の「<都市> ライブカメラ」の生配信を yt-dlp で探す。30 分ごと。
// 縮小画像は 3 分ごとに取り直し、映像の URL は 360p 以下を ame-shell の動画で流す)
// ---------------------------------------------------------------------------

var ytdlp: []const u8 = "yt-dlp";
const Cam = struct { id: []const u8, title: []const u8, url: []const u8, stream: []const u8 = "", thumb: []const u8 = "" };

fn camsLoop() void {
    var yb: [512]u8 = undefined;
    if (std.posix.getenv("HOME")) |h| if (std.fmt.bufPrint(&yb, "{s}/.local/bin/yt-dlp", .{h})) |p| {
        if (std.fs.cwd().access(p, .{})) |_| ytdlp = p else |_| {}
    } else |_| {};
    var ar = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    var cams: []Cam = &.{};
    var found_t: i64 = 0;
    var ver: u32 = 0;
    while (true) {
        const now = std.time.timestamp();
        if (city_name.len > 0 and (cams.len == 0 and now - found_t > 600 or now - found_t > 1800)) {
            found_t = now;
            _ = ar.reset(.retain_capacity);
            cams = findCams(ar.allocator()) catch &.{};
        }
        if (cams.len > 0) {
            var tmp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer tmp.deinit();
            var db: [512]u8 = undefined;
            const dir = cacheDir(&db) catch "";
            if (dir.len > 0) for (cams) |*cm| {
                // 縮小画像(生配信は hqdefault_live.jpg が数分ごとに新しくなる)
                const p = std.fmt.allocPrint(ar.allocator(), "{s}/cam-{s}.jpg", .{ dir, cm.id }) catch continue;
                const url = std.fmt.allocPrint(tmp.allocator(), "https://i.ytimg.com/vi/{s}/hqdefault_live.jpg", .{cm.id}) catch continue;
                const jpg = fetch(tmp.allocator(), url, 2 << 20) catch continue;
                std.fs.cwd().writeFile(.{ .sub_path = p, .data = jpg }) catch continue;
                cm.thumb = p;
            };
            ver += 1;
            emit(.{ .k = "cam", .v = ver, .c = cams });
        }
        std.time.sleep(180 * std.time.ns_per_s);
    }
}

/// 生配信だけに絞った YouTube の検索(sp=EgJAAQ%3D%3D)から 4 つ。映像の URL も今のうちに取る(数時間使える)
fn findCams(a: std.mem.Allocator) ![]Cam {
    const q = try std.fmt.allocPrint(a, "{s} ライブカメラ", .{city_name});
    const url = try std.fmt.allocPrint(a, "https://www.youtube.com/results?search_query={%}&sp=EgJAAQ%253D%253D", .{std.Uri.Component{ .raw = q }});
    const r = try @import("ame_lib").run.run(.{ .allocator = a, .argv = &.{ ytdlp, "-q", "--no-warnings", "--flat-playlist", "--playlist-end", "8", "--print", "%(id)s\t%(live_status)s\t%(title)s", url }, .max_output_bytes = 256 << 10 });
    if (r.term != .Exited or r.term.Exited != 0) return error.Search;
    var out = std.ArrayList(Cam).init(a);
    var lines = std.mem.splitScalar(u8, r.stdout, 0x0a);
    while (lines.next()) |ln| {
        var f = std.mem.splitScalar(u8, ln, 0x09);
        const id = f.next() orelse continue;
        const st = f.next() orelse continue;
        const title = f.rest();
        if (id.len != 11 or !std.mem.eql(u8, st, "is_live")) continue;
        const page = try std.fmt.allocPrint(a, "https://www.youtube.com/watch?v={s}", .{id});
        const g = @import("ame_lib").run.run(.{ .allocator = a, .argv = &.{ ytdlp, "-q", "--no-warnings", "--socket-timeout", "15", "-f", "b[height<=360]/bv*[height<=360]/w", "--print", "urls", page }, .max_output_bytes = 64 << 10 }) catch continue;
        const s = std.mem.trim(u8, g.stdout, "\n ");
        if (g.term != .Exited or g.term.Exited != 0 or !std.mem.startsWith(u8, s, "https://")) continue;
        try out.append(.{ .id = id, .title = title, .url = page, .stream = s[0 .. std.mem.indexOfScalar(u8, s, 0x0a) orelse s.len] });
        if (out.items.len >= 4) break;
    }
    return out.items;
}
