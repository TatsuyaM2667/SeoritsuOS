// 脆弱性の見張り(ame-vuln)の読み方: NVD の CVE API 2.0 の答えから、入っている版に当てはまるものを選ぶ。
// NVD の virtualMatchString は版の範囲を見ずに返すことがある(古い版を並べただけの CVE も来る)ので、
// configurations の cpeMatch(vendor:product、版の指定、versionStart/End の Including/Excluding)を自分で比べる。
// 配布元(apk の -r5 など)が当てた修正は見ない。版の番号だけで決める。
const std = @import("std");

/// 版を比べる: 数字の区切り(. - _ +)ごとに数として、数でなければ文字として
pub fn verCmp(a: []const u8, b: []const u8) std.math.Order {
    var ia = std.mem.tokenizeAny(u8, a, ".-_+");
    var ib = std.mem.tokenizeAny(u8, b, ".-_+");
    while (true) {
        const x = ia.next();
        const y = ib.next();
        if (x == null and y == null) return .eq;
        const xs = x orelse "0";
        const ys = y orelse "0";
        const xn = std.fmt.parseInt(u64, xs, 10) catch null;
        const yn = std.fmt.parseInt(u64, ys, 10) catch null;
        const o = if (xn != null and yn != null) std.math.order(xn.?, yn.?) else std.mem.order(u8, xs, ys);
        if (o != .eq) return o;
    }
}

fn str(v: std.json.Value, key: []const u8) ?[]const u8 {
    if (v != .object) return null;
    const x = v.object.get(key) orelse return null;
    return if (x == .string) x.string else null;
}

fn arr(v: std.json.Value, key: []const u8) []std.json.Value {
    if (v != .object) return &.{};
    const x = v.object.get(key) orelse return &.{};
    return if (x == .array) x.array.items else &.{};
}

/// cpeMatch の 1 つが、vendor:product の版 ver に当てはまるか
pub fn matchOne(m: std.json.Value, vp: []const u8, ver: []const u8) bool {
    if (m != .object) return false;
    const vul = m.object.get("vulnerable") orelse return false;
    if (vul != .bool or !vul.bool) return false;
    const crit = str(m, "criteria") orelse return false;
    // cpe:2.3:a:vendor:product:version:…
    var it = std.mem.splitScalar(u8, crit, ':');
    var f: [6][]const u8 = undefined;
    for (&f) |*p| p.* = it.next() orelse return false;
    var want = std.mem.splitScalar(u8, vp, ':');
    if (!std.mem.eql(u8, f[3], want.next() orelse "") or !std.mem.eql(u8, f[4], want.next() orelse "")) return false;
    // 版が分からない部品(nanosvg など): 製品が合えば当てはまるとみなす
    if (ver.len == 0) return true;
    const cv = f[5];
    if (!std.mem.eql(u8, cv, "*") and !std.mem.eql(u8, cv, "-")) return verCmp(ver, cv) == .eq;
    if (str(m, "versionStartIncluding")) |s| if (verCmp(ver, s) == .lt) return false;
    if (str(m, "versionStartExcluding")) |s| if (verCmp(ver, s) != .gt) return false;
    if (str(m, "versionEndIncluding")) |s| if (verCmp(ver, s) == .gt) return false;
    if (str(m, "versionEndExcluding")) |s| if (verCmp(ver, s) != .lt) return false;
    return true;
}

/// CVE の configurations のどれかが当てはまるか(null = まだ分析されていない)
pub fn affects(cve: std.json.Value, vp: []const u8, ver: []const u8) ?bool {
    const cfgs = arr(cve, "configurations");
    if (cfgs.len == 0) return null;
    for (cfgs) |cf| for (arr(cf, "nodes")) |nd| for (arr(nd, "cpeMatch")) |m| {
        if (matchOne(m, vp, ver)) return true;
    };
    return false;
}

pub const Item = struct {
    id: []const u8,
    /// CVSS の点(0 = 無い)
    score: f32 = 0,
    sev: []const u8 = "",
    desc: []const u8 = "",
    published: []const u8 = "",
    /// false = NVD がまだ分析していない(版で確かめられない。名前で見つけた新しいもの)
    analyzed: bool = true,
};

/// CVSS: 4.0 → 3.1 → 3.0 → 2 の順に、最初にあるもの
fn severity(cve: std.json.Value, it: *Item) void {
    const mt = if (cve == .object) cve.object.get("metrics") orelse return else return;
    for ([_][]const u8{ "cvssMetricV40", "cvssMetricV31", "cvssMetricV30", "cvssMetricV2" }) |k| {
        const l = arr(mt, k);
        if (l.len == 0) continue;
        const d = if (l[0] == .object) l[0].object.get("cvssData") orelse continue else continue;
        if (d != .object) continue;
        if (d.object.get("baseScore")) |s| it.score = switch (s) {
            .float => @floatCast(s.float),
            .integer => @floatFromInt(s.integer),
            else => 0,
        };
        it.sev = str(d, "baseSeverity") orelse str(l[0], "baseSeverity") orelse "";
        return;
    }
}

/// 答え(vulnerabilities[].cve)から、当てはまるもの。unanalyzed = まだ分析されていないものも入れる(名前で探した新しいもの)
pub fn pick(a: std.mem.Allocator, root: std.json.Value, vp: []const u8, ver: []const u8, unanalyzed: bool) ![]Item {
    var out = std.ArrayList(Item).init(a);
    for (arr(root, "vulnerabilities")) |w| {
        const cve = if (w == .object) w.object.get("cve") orelse continue else continue;
        const id = str(cve, "id") orelse continue;
        if (std.mem.eql(u8, str(cve, "vulnStatus") orelse "", "Rejected")) continue;
        const af = affects(cve, vp, ver);
        if (af) |yes| {
            if (!yes) continue;
        } else if (!unanalyzed) continue;
        var it = Item{ .id = id, .analyzed = af != null, .published = str(cve, "published") orelse "" };
        for (arr(cve, "descriptions")) |d| if (std.mem.eql(u8, str(d, "lang") orelse "", "en")) {
            it.desc = str(d, "value") orelse "";
            break;
        };
        severity(cve, &it);
        // 同じ CVE が 2 度来ることがある
        for (out.items) |o| {
            if (std.mem.eql(u8, o.id, id)) break;
        } else try out.append(it);
    }
    return out.toOwnedSlice();
}

/// 名前で探した未分析のものが、本当にその製品のことか: 説明がその名前で始まるか「in 名前」と書いている
/// (yt-dlp-web-ui・Pango が HarfBuzz を使う、のような別の製品の話を外す)。大文字小文字は見ない
pub fn aboutProduct(desc: []const u8, name: []const u8) bool {
    const d = std.mem.trimLeft(u8, desc, " \"");
    var i: usize = 0;
    while (i + name.len <= d.len) : (i += 1) {
        if (!std.ascii.eqlIgnoreCase(d[i .. i + name.len], name)) continue;
        const after = if (i + name.len < d.len) d[i + name.len] else 0x20;
        if (std.ascii.isAlphanumeric(after) or after == 0x2d or after == 0x5f) continue;
        if (i == 0) return true;
        if (i >= 3 and std.ascii.eqlIgnoreCase(d[i - 3 .. i], "in ")) return true;
    }
    return false;
}

test "製品のことか" {
    const t = std.testing;
    try t.expect(aboutProduct("FFmpeg 4.4 before 9.1 contains a heap overflow", "FFmpeg"));
    try t.expect(aboutProduct("A flaw was found in yt-dlp when parsing", "yt-dlp"));
    try t.expect(!aboutProduct("yt-dlp-web-ui through 4.0.0 contains", "yt-dlp"));
    try t.expect(!aboutProduct("Pango 1.49.3 collects HarfBuzz features", "HarfBuzz"));
    try t.expect(!aboutProduct("In the Linux kernel, microblaze", "musl"));
}

test "版を比べる" {
    const t = std.testing;
    try t.expectEqual(std.math.Order.lt, verCmp("2.13.3", "2.15.0"));
    try t.expectEqual(std.math.Order.gt, verCmp("2.15.0", "2.9"));
    try t.expectEqual(std.math.Order.eq, verCmp("1.2", "1.2.0"));
    try t.expectEqual(std.math.Order.lt, verCmp("0.41.0", "0.41.1"));
    try t.expectEqual(std.math.Order.gt, verCmp("2026.12.06", "2023.07.06"));
}

test "当てはまる版を選ぶ" {
    const t = std.testing;
    const js =
        \\{"vulnerabilities":[
        \\ {"cve":{"id":"CVE-A","published":"2006-01-01","configurations":[{"nodes":[{"cpeMatch":[
        \\   {"vulnerable":true,"criteria":"cpe:2.3:a:freetype:freetype:2.0.9:*:*:*:*:*:*:*"}]}]}]}},
        \\ {"cve":{"id":"CVE-B","configurations":[{"nodes":[{"cpeMatch":[
        \\   {"vulnerable":true,"criteria":"cpe:2.3:a:freetype:freetype:*:*:*:*:*:*:*:*","versionStartIncluding":"2.13.0","versionEndExcluding":"2.15.1"}]}]}],
        \\   "metrics":{"cvssMetricV31":[{"cvssData":{"baseScore":8.1,"baseSeverity":"HIGH"}}]},
        \\   "descriptions":[{"lang":"es","value":"x"},{"lang":"en","value":"heap overflow"}]}},
        \\ {"cve":{"id":"CVE-C","configurations":[{"nodes":[{"cpeMatch":[
        \\   {"vulnerable":true,"criteria":"cpe:2.3:a:freetype:freetype:*:*:*:*:*:*:*:*","versionEndIncluding":"2.15.0"}]}]}]}},
        \\ {"cve":{"id":"CVE-D","configurations":[{"nodes":[{"cpeMatch":[
        \\   {"vulnerable":false,"criteria":"cpe:2.3:a:freetype:freetype:*:*:*:*:*:*:*:*"}]}]}]}},
        \\ {"cve":{"id":"CVE-E","vulnStatus":"Awaiting Analysis"}},
        \\ {"cve":{"id":"CVE-F","vulnStatus":"Rejected"}}
        \\]}
    ;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const root = try std.json.parseFromSliceLeaky(std.json.Value, ar.allocator(), js, .{});
    const got = try pick(ar.allocator(), root, "freetype:freetype", "2.15.0", false);
    try t.expectEqual(@as(usize, 2), got.len);
    try t.expectEqualStrings("CVE-B", got[0].id);
    try t.expectEqual(@as(f32, 8.1), got[0].score);
    try t.expectEqualStrings("HIGH", got[0].sev);
    try t.expectEqualStrings("heap overflow", got[0].desc);
    try t.expectEqualStrings("CVE-C", got[1].id);
    // 2.15.1 なら B も C も外れる
    try t.expectEqual(@as(usize, 0), (try pick(ar.allocator(), root, "freetype:freetype", "2.15.1", false)).len);
    // 名前で探した新しいもの: 未分析の E も入る
    const all = try pick(ar.allocator(), root, "freetype:freetype", "2.15.1", true);
    try t.expectEqual(@as(usize, 1), all.len);
    try t.expectEqualStrings("CVE-E", all[0].id);
    try t.expect(!all[0].analyzed);
}
