// ame-hazard: 世界の自然災害を集め、JSON の行で流す(オペレーションスペースの「災害」と、災害の通知のため)。
// ame-shell の起動と一緒に動き続ける(どこにいても通知するため)。速さが大事なので、日本の地震は
// P2P地震情報の WebSocket(気象庁の緊急地震速報・震度・津波を数秒で中継)につなぎっぱなしにして、届いたらすぐ送る。
//   {"k":"hz","ev":[…]}     今の一覧(全部。変わるたびに)
//   {"k":"alert","lv":1|2,"ev":{…}}  通知するもの(hazard.notifyLevel。同じものは 1 回だけ)
//   {"k":"here","lat":…,"lon":…}     現在地(天気と同じ決め方: 引数の場所、無ければ IP アドレスから。wttr.in)。
//                                    都市の 3D 地図と、災害の地図の中心・近くの災害の通知に使う
// ほかは取りに行く: USGS(M4.5 以上・2 分ごと)、GDACS(10 分ごと)、NASA EONET(30 分ごと)。
// 親が終わる(pipe が閉じる)と終わる。
const std = @import("std");
const hazard = @import("ame_lib").hazard;
const weather = @import("ame_lib").weather;

const UA = "Mozilla/5.0 (X11; Linux x86_64) ame-intel";
const P2P_WS = "wss://api.p2pquake.net/v2/ws";
const P2P_HIST = "https://api.p2pquake.net/v2/history?codes=551&codes=552&codes=556&limit=30";

var mu: std.Thread.Mutex = .{};
/// 情報源ごとの、取ってきたままの本文(読み直して一覧を作る)
var raw_usgs: []u8 = "";
var raw_gdacs: []u8 = "";
var raw_eonet: []u8 = "";
/// P2P地震情報の文(新しいものを前に、最大 40)
var p2p: [40][]u8 = undefined;
var n_p2p: usize = 0;
var seen: std.StringHashMap(void) = undefined;
var here: ?[2]f32 = null;
/// WebSocket を受けている子(終わるときに一緒に止める)
var ws_pid = std.atomic.Value(i32).init(0);

fn quit() noreturn {
    const p = ws_pid.load(.acquire);
    if (p > 0) std.posix.kill(p, std.posix.SIG.TERM) catch {};
    std.process.exit(0);
}

fn onTerm(_: c_int) callconv(.C) void {
    quit();
}

pub fn main() !void {
    const g = std.heap.c_allocator;
    seen = std.StringHashMap(void).init(g);
    const act = std.posix.Sigaction{ .handler = .{ .handler = onTerm }, .mask = std.posix.empty_sigset, .flags = 0 };
    std.posix.sigaction(std.posix.SIG.TERM, &act, null) catch {};
    std.posix.sigaction(std.posix.SIG.INT, &act, null) catch {};
    // 起動したときの P2P の履歴(通知は notifyLevel の 30 分の決まりで古いものを出さない)
    if (fetch(g, P2P_HIST, 4 << 20)) |h| {
        defer g.free(h);
        if (std.json.parseFromSlice(std.json.Value, g, h, .{})) |v| {
            defer v.deinit();
            if (v.value == .array) {
                var i = @min(v.value.array.items.len, p2p.len);
                // 古い順に入れる(addP2p が前に積む)
                while (i > 0) {
                    i -= 1;
                    var out = std.ArrayList(u8).init(g);
                    std.json.stringify(v.value.array.items[i], .{}, out.writer()) catch continue;
                    addP2p(out.items);
                }
            }
        } else |_| {}
    } else |_| {}
    publish();
    const th = try std.Thread.spawn(.{}, wsLoop, .{});
    th.detach();

    const loc = if (std.os.argv.len > 1) std.mem.span(std.os.argv[1]) else "";
    var due = [_]i64{ 0, 0, 0, 0 };
    while (true) {
        const now = std.time.timestamp();
        var changed = false;
        // 現在地(先に。都市の地図・災害の中心に使う): 取れるまで 5 分ごと、取れたら 6 時間ごと
        if (now >= due[3]) {
            due[3] = now + 300;
            if (where(loc)) |p| {
                due[3] = now + 6 * 3600;
                mu.lock();
                here = p;
                mu.unlock();
                out_mu.lock();
                emit(.{ .k = "here", .lat = p[0], .lon = p[1] });
                out_mu.unlock();
            }
        }
        if (now >= due[0]) {
            due[0] = now + 120;
            changed = replace(&raw_usgs, "https://earthquake.usgs.gov/earthquakes/feed/v1.0/summary/4.5_week.geojson") or changed;
        }
        if (now >= due[1]) {
            due[1] = now + 600;
            changed = replace(&raw_gdacs, "https://www.gdacs.org/gdacsapi/api/events/geteventlist/SEARCH?eventlist=TC;FL;VO;DR;WF&alertlevel=Green;Orange;Red") or changed;
        }
        if (now >= due[2]) {
            due[2] = now + 1800;
            changed = replace(&raw_eonet, "https://eonet.gsfc.nasa.gov/api/v3/events?status=open&days=30") or changed;
        }
        if (changed) publish();
        var pf = [_]std.posix.pollfd{.{ .fd = 1, .events = 0, .revents = 0 }};
        if ((std.posix.poll(&pf, 5000) catch 0) > 0) quit();
    }
}

fn where(loc: []const u8) ?[2]f32 {
    var ar = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer ar.deinit();
    var ub: [256]u8 = undefined;
    const u = weather.whereUrl(loc, &ub) orelse return null;
    const b = fetch(ar.allocator(), u, 4 << 20) catch return null;
    const p = weather.parseWhere(ar.allocator(), b) orelse return null;
    return .{ @floatCast(p[0]), @floatCast(p[1]) };
}

fn fetch(a: std.mem.Allocator, url: []const u8, max: usize) ![]u8 {
    // c_allocator はそのまま渡さない: Child.run は中でアロケータの ptr を比べるが、c_allocator の ptr は未定義
    var ar = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer ar.deinit();
    const r = try @import("ame_lib").run.run(.{ .allocator = ar.allocator(), .argv = &.{ "ame-yatagarasu", "-s", "-L", "-f", "--compressed", "--max-time", "60", "-A", UA, url }, .max_output_bytes = max });
    if (r.term != .Exited or r.term.Exited != 0) return error.FetchFailed;
    return a.dupe(u8, r.stdout);
}

/// 取り直して、中身が変わったら true
fn replace(slot: *[]u8, url: []const u8) bool {
    const g = std.heap.c_allocator;
    const b = fetch(g, url, 16 << 20) catch return false;
    mu.lock();
    defer mu.unlock();
    if (std.mem.eql(u8, slot.*, b)) {
        g.free(b);
        return false;
    }
    if (slot.len > 0) g.free(slot.*);
    slot.* = b;
    return true;
}

fn addP2p(line: []const u8) void {
    const g = std.heap.c_allocator;
    const copy = g.dupe(u8, line) catch return;
    mu.lock();
    defer mu.unlock();
    if (n_p2p == p2p.len) {
        g.free(p2p[n_p2p - 1]);
        n_p2p -= 1;
    }
    std.mem.copyBackwards([]u8, p2p[1 .. n_p2p + 1], p2p[0..n_p2p]);
    p2p[0] = copy;
    n_p2p += 1;
}

/// P2P地震情報の WebSocket: 届いた文のうち、地震・津波・緊急地震速報だけを積んで、すぐ送る。切れたらつなぎ直す
fn wsLoop() void {
    var wait_s: u64 = 2;
    while (true) {
        var ch = std.process.Child.init(&.{ "ame-yatagarasu", "-s", "--ws", "--connect-timeout", "15", "-A", UA, P2P_WS }, std.heap.c_allocator);
        ch.stdout_behavior = .Pipe;
        ch.stderr_behavior = .Ignore;
        if (ch.spawn()) {
            ws_pid.store(ch.id, .release);
            const rd = ch.stdout.?.reader();
            var buf: [256 * 1024]u8 = undefined;
            while (rd.readUntilDelimiterOrEof(&buf, '\n') catch null) |line| {
                wait_s = 2;
                // 555(各地のつながっている数)などは捨てる
                const ok = std.mem.indexOf(u8, line, "\"code\":551") != null or std.mem.indexOf(u8, line, "\"code\":552") != null or std.mem.indexOf(u8, line, "\"code\":556") != null;
                if (!ok) continue;
                addP2p(line);
                publish();
            }
            _ = ch.wait() catch {};
        } else |_| {}
        std.time.sleep(wait_s * std.time.ns_per_s);
        wait_s = @min(wait_s * 2, 120);
    }
}

var out_mu: std.Thread.Mutex = .{};

/// 全部を読み直して一覧を送り、新しく通知するものがあれば alert を送る
fn publish() void {
    var ar = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var all = std.ArrayList(hazard.Ev).init(a);
    var h: ?[2]f32 = null;
    {
        mu.lock();
        defer mu.unlock();
        // P2P は文をつないで 1 つの配列として読む(新しい順)
        var j = std.ArrayList(u8).init(a);
        j.append('[') catch return;
        for (p2p[0..n_p2p], 0..) |l, i| {
            if (i > 0) j.append(',') catch return;
            j.appendSlice(l) catch return;
        }
        j.append(']') catch return;
        var empty: [0]hazard.Ev = .{};
        const pe: []hazard.Ev = hazard.parseP2p(a, j.items) catch &empty;
        // 緊急地震速報は続報ごとに届くので、同じ地震(起きた時刻)は新しいもの 1 つ。津波の位置は直前の地震の震源
        var last_eq: ?[2]f32 = null;
        var k = pe.len;
        while (k > 0) {
            k -= 1;
            var e = pe[k];
            if (std.mem.eql(u8, e.ty, "EQ") or std.mem.eql(u8, e.ty, "EW")) last_eq = .{ e.lat, e.lon };
            if (std.mem.eql(u8, e.ty, "TS")) {
                const p = last_eq orelse continue;
                e.lat = p[0];
                e.lon = p[1];
            }
            pe[k] = e;
        }
        for (pe, 0..) |e, i| {
            if (std.mem.eql(u8, e.ty, "EW")) {
                var dup = false;
                for (pe[0..i]) |f| dup = dup or (std.mem.eql(u8, f.ty, "EW") and f.t == e.t);
                if (dup) continue;
            }
            if (std.mem.eql(u8, e.ty, "TS") and e.lat == 0 and e.lon == 0) continue;
            all.append(e) catch {};
        }
        all.appendSlice(hazard.parseUsgs(a, raw_usgs) catch &.{}) catch {};
        all.appendSlice(hazard.parseGdacs(a, raw_gdacs) catch &.{}) catch {};
        all.appendSlice(hazard.parseEonet(a, raw_eonet) catch &.{}) catch {};
        h = here;
    }
    out_mu.lock();
    defer out_mu.unlock();
    const now = std.time.timestamp();
    for (all.items) |e| {
        // 緊急地震速報の続報は文ごとに id が違うので、起きた時刻で 1 回だけ
        const key = if (std.mem.eql(u8, e.ty, "EW")) std.fmt.allocPrint(a, "ew-{d}", .{e.t}) catch continue else e.id;
        if (key.len == 0 or seen.contains(key)) continue;
        seen.put(std.heap.c_allocator.dupe(u8, key) catch continue, {}) catch {};
        const lv = hazard.notifyLevel(e, now, h);
        if (lv > 0) emit(.{ .k = "alert", .lv = lv, .ev = e });
    }
    emit(.{ .k = "hz", .ev = all.items });
}

fn emit(v: anytype) void {
    var out = std.ArrayList(u8).init(std.heap.c_allocator);
    defer out.deinit();
    std.json.stringify(v, .{}, out.writer()) catch return;
    out.append('\n') catch return;
    std.io.getStdOut().writeAll(out.items) catch quit();
}
