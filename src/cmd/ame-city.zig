// ame-city: オペレーションスペースの「都市」(PLATEAU の 3D 地図)のために、建物・道と線路・今動いているものを集めて JSON の行で流す。
// ame-shell が都市の画面を出している間だけ起動し、戻したら止める。見ている場所は ame-shell が $XDG_RUNTIME_DIR/ame-city.view に「緯度 経度」で書く。
// どれも鍵の要らない公開データ:
//   {"k":"bldg","m":メッシュ,"path":…,"n":数}  PLATEAU の CityGML(地域メッシュ 1km ごと)の建物の足元と高さ。手元に .pbl で置き、2 回目からはそれを使う
//   {"k":"net","path":…,"st":[[緯度,経度,"駅名"],…]}  OpenStreetMap(Overpass)の道路・線路(.pnt で手元に。7 日使う)
//   {"k":"train","tr":[…]}  都営地下鉄の今いる駅間(ODPT の公開 API。東京の辺りだけ。30 秒ごと)
//   {"k":"bus","bs":[…]}    都営バスの今いる停留所間(同じ。見ている辺りだけ)
//   {"k":"traffic","p":[…]} 国道の観測点の 5 分間の交通量(JARTIC。約 20 分遅れ。5 分ごと)
//   {"k":"air","p":[…]}     見ている辺りの航空機(adsb.lol。高さつき。10 秒ごと)
//   {"k":"wx",…}            今の天気(Open-Meteo。10 分ごと)
// 親が終わる(pipe が閉じる)と、待っている間でもすぐ終わる。
const std = @import("std");
const plateau = @import("ame_lib").plateau;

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
    const th = try std.Thread.spawn(.{}, buildingsLoop, .{});
    th.detach();

    var arena = std.heap.ArenaAllocator.init(g);
    var due = [_]i64{0} ** 6;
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
    const r = try std.process.Child.run(.{ .allocator = a, .argv = &.{ "ame-yatagarasu", "-s", "-L", "-f", "--compressed", "--max-time", "60", "-A", UA, url }, .max_output_bytes = max });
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

fn network(a: std.mem.Allocator, lat: f64, lon: f64) bool {
    const R = 2500.0;
    const dla = R / plateau.M_PER_DEG_LAT;
    const dlo = R / plateau.mPerDegLon(lat);
    var db: [512]u8 = undefined;
    const dir = cacheDir(&db) catch return false;
    std.fs.cwd().makePath(dir) catch {};
    const key = plateau.meshOf(lat, lon);
    const path = std.fmt.allocPrint(a, "{s}/net-{d}.pnt", .{ dir, key }) catch return false;
    const spath = std.fmt.allocPrint(a, "{s}/net-{d}.json", .{ dir, key }) catch return false;
    const fresh = if (std.fs.cwd().statFile(path)) |st| std.time.nanoTimestamp() - st.mtime < 7 * 24 * 3600 * std.time.ns_per_s else |_| false;
    if (!fresh) {
        const q = std.fmt.allocPrint(a, "[out:json][timeout:90];(way[\"highway\"~\"^(motorway|trunk|primary|secondary|tertiary|residential|unclassified)$\"]({d:.5},{d:.5},{d:.5},{d:.5});way[\"railway\"~\"^(rail|subway|light_rail|monorail|tram)$\"]({d:.5},{d:.5},{d:.5},{d:.5});node[\"railway\"=\"station\"]({d:.5},{d:.5},{d:.5},{d:.5}););out geom;", .{ lat - dla, lon - dlo, lat + dla, lon + dlo, lat - dla, lon - dlo, lat + dla, lon + dlo, lat - dla, lon - dlo, lat + dla, lon + dlo }) catch return false;
        // 公開の Overpass は混むと断るので、順に試す(問い合わせは POST の本文で)
        const j = for ([_][]const u8{ "https://overpass.kumi.systems/api/interpreter", "https://overpass-api.de/api/interpreter", "https://overpass.private.coffee/api/interpreter" }) |srv| {
            const r = std.process.Child.run(.{ .allocator = a, .argv = &.{ "ame-yatagarasu", "-s", "-L", "-f", "--compressed", "--max-time", "120", "-A", UA, "-d", q, srv }, .max_output_bytes = 64 << 20 }) catch continue;
            if (r.term == .Exited and r.term.Exited == 0 and r.stdout.len > 0 and r.stdout[0] == 0x7b) break r.stdout;
        } else return false;
        const v = std.json.parseFromSliceLeaky(std.json.Value, a, j, .{}) catch return false;
        const els = (v.object.get("elements") orelse return false);
        if (els != .array) return false;
        var bin = std.ArrayList(u8).init(a);
        var sts = std.ArrayList(struct { f64, f64, []const u8 }).init(a);
        const w = bin.writer();
        w.writeAll("PNT1") catch return false;
        w.writeAll(std.mem.asBytes(&lat)) catch return false;
        w.writeAll(std.mem.asBytes(&lon)) catch return false;
        w.writeInt(u32, 0, .little) catch return false;
        var n: u32 = 0;
        const kx = plateau.mPerDegLon(lat);
        for (els.array.items) |e| {
            const tags = e.object.get("tags") orelse continue;
            if (e.object.get("type")) |t| if (t == .string and std.mem.eql(u8, t.string, "node")) {
                const nm = tags.object.get("name") orelse continue;
                const la = e.object.get("lat") orelse continue;
                const lo = e.object.get("lon") orelse continue;
                if (nm == .string and la == .float and lo == .float) sts.append(.{ la.float, lo.float, nm.string }) catch {};
                continue;
            };
            const kind = blk: {
                if (tags.object.get("highway")) |h| if (h == .string) if (roadKind(h.string)) |k| break :blk k;
                if (tags.object.get("railway")) |h| if (h == .string) if (railKind(h.string)) |k| break :blk k;
                continue;
            };
            const geom = e.object.get("geometry") orelse continue;
            if (geom != .array or geom.array.items.len < 2 or geom.array.items.len > 65535) continue;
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
        std.json.stringify(sts.items, .{}, sj.writer()) catch return false;
        std.fs.cwd().writeFile(.{ .sub_path = spath, .data = sj.items }) catch return false;
        std.fs.cwd().writeFile(.{ .sub_path = path, .data = bin.items }) catch return false;
    }
    const st = std.fs.cwd().readFileAlloc(a, spath, 4 << 20) catch "[]";
    const line = std.fmt.allocPrint(a, "{{\"k\":\"net\",\"path\":\"{s}\",\"st\":{s}}}\n", .{ path, st }) catch return false;
    emitRaw(line);
    return true;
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
        const cs = std.mem.trim(u8, sv(e, "flight"), " ");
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
