// 選挙の開票速報と支持率の読み方(ame-elect が集めて、ame-shell の作戦空間の「選挙」が描く)。
//   米国: Call the Map の races.json(全レースの候補者別の票。州と郡の選挙管理の公式の数え。CC BY 4.0)
//   フランス: 内務省の「県ごとの結果」(data.gouv.fr の resultats-par-niveau-dpt-*.txt。; 区切り・Latin-1)
//   支持率: Wikipedia の世論調査の表(フランス大統領選の 1 回目の調査・トランプ大統領の支持率の集計)
// ame-elect はここの型をそのまま JSON の行にして流し、ame-shell は同じ型で読む。
const std = @import("std");

pub const Cand = struct {
    n: []const u8,
    /// 党(米国は D / R / I / L / G / O)
    p: []const u8 = "",
    v: u64 = 0,
    pct: f32 = 0,
    won: bool = false,
};

pub const UsRace = struct {
    id: []const u8,
    title: []const u8 = "",
    /// counting / called / final
    status: []const u8 = "",
    c: []Cand = &.{},
};

/// 州ごと: 上院・知事は勝った(数え中なら先行の)党と差(ポイント)、下院は党ごとの議席
pub const UsState = struct {
    s: []const u8,
    sen: []const u8 = "",
    sm: f32 = 0,
    sc: bool = false,
    gov: []const u8 = "",
    gm: f32 = 0,
    gc: bool = false,
    hd: u16 = 0,
    hr: u16 = 0,
    ho: u16 = 0,
    hu: u16 = 0,
};

pub const Us = struct {
    k: []const u8 = "us",
    t: i64 = 0,
    upd: []const u8 = "",
    /// 2026 年に決まった議席 民主・共和・その他・未確定
    sen: [4]u16 = .{ 0, 0, 0, 0 },
    house: [4]u16 = .{ 0, 0, 0, 0 },
    gov: [4]u16 = .{ 0, 0, 0, 0 },
    st: []UsState = &.{},
    /// 接戦(上院・知事で差の小さい順)
    key: []UsRace = &.{},
};

/// 上院の今回改選されない議席(2026 年の選挙の前から続く、民主系・共和)。
/// shortcut: 2026 年の数え(2025 年の 53-47 から、改選の 35 議席 = 共和 22・民主 13 を引いた残り)。次の 2028 年の選挙では作り直す
pub const SEN_HOLD = [2]u16{ 34, 31 };

pub const FrDep = struct { c: []const u8, w: u8 = 0, pct: f32 = 0 };
pub const Fr = struct {
    k: []const u8 = "fr",
    t: i64 = 0,
    /// 例 "2022 年 決選投票"
    title: []const u8 = "",
    /// 1 = 1 回目、2 = 決選
    r: u8 = 0,
    live: bool = false,
    /// 投票率(%)
    turnout: f32 = 0,
    c: []Cand = &.{},
    dep: []FrDep = &.{},
};

pub const Poll = struct {
    k: []const u8 = "poll",
    t: i64 = 0,
    /// fr = フランス大統領選の 1 回目、us = 大統領の支持率
    who: []const u8 = "",
    src: []const u8 = "",
    last: []const u8 = "",
    n: u16 = 0,
    /// fr: 候補者と平均(%)。us: [支持, 不支持] を集計ごとに(名前 = 集計元)と、先頭に平均
    c: []Cand = &.{},
    dis: []f32 = &.{},
};

// ---------------------------------------------------------------------------
// 米国(Call the Map の races.json)
// ---------------------------------------------------------------------------

const Acc = struct { id: []const u8, st: []const u8, office: []const u8, title: []const u8, status: []const u8, c: std.ArrayList(Cand) };

fn str(v: std.json.Value) []const u8 {
    return if (v == .string) v.string else "";
}
fn fnum(v: std.json.Value) f64 {
    return switch (v) {
        .float => |f| f,
        .integer => |n| @floatFromInt(n),
        else => 0,
    };
}

fn lead(c: []const Cand) ?struct { p: []const u8, m: f32, won: bool } {
    if (c.len == 0) return null;
    // 当選者(複数なら票の多い方)、決まっていなければ票の一番多い人
    var a: usize = 0;
    for (c, 0..) |x, i| {
        if (@intFromBool(x.won) > @intFromBool(c[a].won) or (x.won == c[a].won and x.v > c[a].v)) a = i;
    }
    var b: f32 = 0;
    for (c, 0..) |x, i| if (i != a) {
        b = @max(b, x.pct);
    };
    return .{ .p = c[a].p, .m = c[a].pct - b, .won = c[a].won };
}

fn partyIdx(p: []const u8) usize {
    if (std.mem.eql(u8, p, "D")) return 0;
    if (std.mem.eql(u8, p, "R")) return 1;
    return 2;
}

pub fn parseUs(a: std.mem.Allocator, json: []const u8) !Us {
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    const rows = (root.object.get("rows") orelse return error.Bad).array.items;
    var races = std.StringArrayHashMap(Acc).init(a);
    for (rows) |r| {
        const f = r.array.items;
        if (f.len < 13) continue;
        const office = str(f[2]);
        if (!(std.mem.eql(u8, office, "Senate") or std.mem.eql(u8, office, "Governor") or std.mem.eql(u8, office, "House"))) continue;
        const gop = try races.getOrPut(str(f[0]));
        if (!gop.found_existing) gop.value_ptr.* = .{ .id = str(f[0]), .st = str(f[1]), .office = office, .title = str(f[3]), .status = str(f[4]), .c = std.ArrayList(Cand).init(a) };
        try gop.value_ptr.c.append(.{ .n = str(f[7]), .p = str(f[8]), .v = @intFromFloat(@max(fnum(f[9]), 0)), .pct = @floatCast(fnum(f[10])), .won = std.mem.eql(u8, str(f[5]), "won") });
    }
    var out = Us{ .upd = str(root.object.get("last_updated_utc") orelse .null) };
    var states = std.StringArrayHashMap(UsState).init(a);
    var key = std.ArrayList(UsRace).init(a);
    for (races.values()) |*r| {
        const l = lead(r.c.items) orelse continue;
        const gop = try states.getOrPut(r.st);
        if (!gop.found_existing) gop.value_ptr.* = .{ .s = r.st };
        const s = gop.value_ptr;
        const pi = partyIdx(l.p);
        if (std.mem.eql(u8, r.office, "House")) {
            if (!l.won) {
                s.hu += 1;
                out.house[3] += 1;
            } else {
                out.house[pi] += 1;
                switch (pi) {
                    0 => s.hd += 1,
                    1 => s.hr += 1,
                    else => s.ho += 1,
                }
            }
            continue;
        }
        const sen = std.mem.eql(u8, r.office, "Senate");
        const tally = if (sen) &out.sen else &out.gov;
        tally[if (l.won) pi else 3] += 1;
        // 同じ州で 2 つある(特別選挙)ときは、差の小さい方を地図に
        if (sen) {
            if (s.sen.len == 0 or l.m < s.sm) {
                s.sen = l.p;
                s.sm = l.m;
                s.sc = !l.won;
            }
        } else {
            s.gov = l.p;
            s.gm = l.m;
            s.gc = !l.won;
        }
        std.mem.sort(Cand, r.c.items, {}, struct {
            fn lt(_: void, x: Cand, y: Cand) bool {
                return x.v > y.v;
            }
        }.lt);
        try key.append(.{ .id = r.id, .title = r.title, .status = r.status, .c = r.c.items[0..@min(r.c.items.len, 3)] });
    }
    // 接戦: 上位 2 人の差の小さい順に 10
    std.mem.sort(UsRace, key.items, {}, struct {
        fn m(x: UsRace) f32 {
            return if (x.c.len < 2) 100 else x.c[0].pct - x.c[1].pct;
        }
        fn lt(_: void, x: UsRace, y: UsRace) bool {
            return m(x) < m(y);
        }
    }.lt);
    out.key = key.items[0..@min(key.items.len, 10)];
    out.st = states.values();
    return out;
}

// ---------------------------------------------------------------------------
// フランス(内務省の県ごとの結果)
// ---------------------------------------------------------------------------

fn latin1(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    var o = std.ArrayList(u8).init(a);
    for (s) |ch| {
        if (ch < 0x80) try o.append(ch) else {
            var b: [2]u8 = undefined;
            _ = try std.unicode.utf8Encode(ch, &b);
            try o.appendSlice(&b);
        }
    }
    return o.items;
}

fn frNum(s: []const u8) f32 {
    var b: [32]u8 = undefined;
    const n = @min(s.len, b.len);
    for (s[0..n], 0..) |ch, i| b[i] = if (ch == ',') '.' else ch;
    return std.fmt.parseFloat(f32, std.mem.trim(u8, b[0..n], " ")) catch 0;
}

/// text は Latin-1 のまま(ここで UTF-8 にする)。県の行の候補者は 17 列目から 6 列ずつ(性別・姓・名・票・登録者比・有効票比)
pub fn parseFr(a: std.mem.Allocator, text: []const u8, title: []const u8) !Fr {
    var cands = std.ArrayList(Cand).init(a);
    var deps = std.ArrayList(FrDep).init(a);
    var ins: f64 = 0;
    var vot: f64 = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    _ = it.next(); // 見出し
    while (it.next()) |raw| {
        const line = std.mem.trimRight(u8, raw, "\r");
        var f: [128][]const u8 = undefined;
        var n: usize = 0;
        var cs = std.mem.splitScalar(u8, line, ';');
        while (cs.next()) |x| {
            if (n == f.len) break;
            f[n] = x;
            n += 1;
        }
        if (n < 23) continue;
        ins += frNum(f[3]);
        vot += frNum(f[6]);
        var best: usize = 0;
        var best_p: f32 = -1;
        var k: usize = 0;
        while (17 + k * 6 + 5 < n) : (k += 1) {
            const b = 17 + k * 6;
            if (k == cands.items.len) {
                const name = try std.fmt.allocPrint(a, "{s} {s}", .{ try latin1(a, f[b + 2]), try latin1(a, f[b + 1]) });
                try cands.append(.{ .n = name });
            }
            cands.items[k].v += @intFromFloat(frNum(f[b + 3]));
            const p = frNum(f[b + 5]);
            if (p > best_p) {
                best_p = p;
                best = k;
            }
        }
        try deps.append(.{ .c = try a.dupe(u8, f[0]), .w = @intCast(best), .pct = best_p });
    }
    var tot: u64 = 0;
    for (cands.items) |c| tot += c.v;
    for (cands.items) |*c| c.pct = if (tot > 0) @floatCast(@as(f64, @floatFromInt(c.v)) * 100 / @as(f64, @floatFromInt(tot))) else 0;
    return .{ .title = title, .turnout = if (ins > 0) @floatCast(vot * 100 / ins) else 0, .c = cands.items, .dep = deps.items };
}

// ---------------------------------------------------------------------------
// Wikipedia の世論調査の表(wikitext)
// ---------------------------------------------------------------------------

/// セルの中身: 行頭の | を除き、外側(テンプレート・リンクの外)の最後の | より後ろ。'''(太字)と空白を除く
fn cell(line: []const u8) []const u8 {
    const s = line[1..];
    var depth: i32 = 0;
    var last: ?usize = null;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (i + 1 < s.len and (std.mem.eql(u8, s[i .. i + 2], "{{") or std.mem.eql(u8, s[i .. i + 2], "[["))) {
            depth += 1;
            i += 1;
        } else if (i + 1 < s.len and (std.mem.eql(u8, s[i .. i + 2], "}}") or std.mem.eql(u8, s[i .. i + 2], "]]"))) {
            depth -= 1;
            i += 1;
        } else if (s[i] == '[') depth += 1 else if (s[i] == ']') depth -= 1 else if (s[i] == '|' and depth == 0) last = i;
    }
    var v = if (last) |l| s[l + 1 ..] else s;
    // 「rowspan="4" {{Opdrts…}}」のように属性と中身の間に | が無い書き方
    if (last == null) if (std.mem.indexOf(u8, v, "{{")) |b| {
        v = v[b..];
    };
    return std.mem.trim(u8, std.mem.trim(u8, v, " "), "'");
}

fn pct(s: []const u8) ?f32 {
    const t = std.mem.trim(u8, s, " '%");
    return std.fmt.parseFloat(f32, t) catch null;
}

/// [url 名前] → 名前、{{Opdrts|14|16|Dec|2026|year}} → "14–16 Dec 2026"、[[A|B]] / [[A]] → B / A
fn plain(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, s, "{{Opdrts|")) {
        var o = std.ArrayList(u8).init(a);
        var it = std.mem.splitScalar(u8, s[9 .. std.mem.indexOf(u8, s, "}}") orelse s.len], '|');
        var prev_num = false;
        while (it.next()) |x| {
            if (std.mem.eql(u8, x, "year") or x.len == 0) continue;
            const isnum = std.ascii.isDigit(x[0]);
            if (o.items.len > 0) try o.appendSlice(if (isnum and prev_num) "–" else " ");
            try o.appendSlice(x);
            prev_num = isnum;
        }
        return o.items;
    }
    if (std.mem.indexOf(u8, s, "[[")) |b| {
        const e = std.mem.indexOfPos(u8, s, b, "]]") orelse s.len;
        const in = s[b + 2 .. e];
        return if (std.mem.lastIndexOfScalar(u8, in, '|')) |p| in[p + 1 ..] else in;
    }
    if (std.mem.indexOfScalar(u8, s, '[')) |b| {
        const e = std.mem.indexOfScalarPos(u8, s, b, ']') orelse s.len;
        const in = s[b + 1 .. e];
        return if (std.mem.indexOfScalar(u8, in, ' ')) |p| in[p + 1 ..] else in;
    }
    return s;
}

/// フランス大統領選の 1 回目: 「First round」の最初の、調査の行がある表。新しい順に max 件の調査の最初の仮定(各社の主な組み合わせ)を候補者ごとに平均
pub fn parseFrPolls(a: std.mem.Allocator, wikitext: []const u8, max: usize) !Poll {
    const start = std.mem.indexOf(u8, wikitext, "== First round ==") orelse return error.Bad;
    const end = std.mem.indexOfPos(u8, wikitext, start, "== Second round ==") orelse wikitext.len;
    var pos = start;
    while (std.mem.indexOfPos(u8, wikitext[0..end], pos, "{| class=")) |tb| {
        const te = std.mem.indexOfPos(u8, wikitext, tb, "\n|}") orelse end;
        pos = te;
        var names = std.ArrayList([]const u8).init(a);
        var sum = std.ArrayList(f32).init(a);
        var cnt = std.ArrayList(u16).init(a);
        var polls: u16 = 0;
        var last: []const u8 = "";
        var row = std.ArrayList([]const u8).init(a);
        var lines = std.mem.splitScalar(u8, wikitext[tb..te], '\n');
        var heads: usize = 0;
        while (lines.next()) |raw| {
            const l = std.mem.trim(u8, raw, " \r");
            if (std.mem.startsWith(u8, l, "!")) {
                heads += 1;
                if (heads > 4 and std.mem.indexOf(u8, l, "[[") != null) try names.append(try plain(a, l));
                continue;
            }
            const row_end = std.mem.startsWith(u8, l, "|-") or std.mem.startsWith(u8, l, "|}");
            if (!row_end and l.len > 0 and l[0] == '|') try row.append(cell(l));
            if (!row_end and lines.peek() != null) continue;
            // 行の終わり: 調査会社のある行(固定の 4 列 + 候補者)だけ使う
            defer row.clearRetainingCapacity();
            if (names.items.len == 0 or row.items.len < names.items.len + 4 or std.mem.indexOfScalar(u8, row.items[0], '[') == null) continue;
            if (polls >= max) continue;
            if (polls == 0) last = try std.fmt.allocPrint(a, "{s} {s}", .{ try plain(a, row.items[0]), try plain(a, row.items[1]) });
            polls += 1;
            if (sum.items.len == 0) {
                try sum.appendNTimes(0, names.items.len);
                try cnt.appendNTimes(0, names.items.len);
            }
            for (names.items, 0..) |_, i| if (pct(row.items[4 + i])) |v| {
                sum.items[i] += v;
                cnt.items[i] += 1;
            };
        }
        if (polls == 0) continue;
        var c = std.ArrayList(Cand).init(a);
        for (names.items, 0..) |n, i| if (cnt.items[i] > 0) try c.append(.{ .n = n, .pct = sum.items[i] / @as(f32, @floatFromInt(cnt.items[i])) });
        std.mem.sort(Cand, c.items, {}, struct {
            fn lt(_: void, x: Cand, y: Cand) bool {
                return x.pct > y.pct;
            }
        }.lt);
        return .{ .who = "fr", .src = "Wikipedia", .last = last, .n = polls, .c = c.items };
    }
    return error.Bad;
}

/// 大統領の支持率: 「==== Approval ====」の集計の表(集計元・更新日・支持・不支持)。c[0] = 平均
pub fn parseApproval(a: std.mem.Allocator, wikitext: []const u8) !Poll {
    const s = std.mem.indexOf(u8, wikitext, "==== Approval ====") orelse return error.Bad;
    const tb = std.mem.indexOfPos(u8, wikitext, s, "{|") orelse return error.Bad;
    const te = std.mem.indexOfPos(u8, wikitext, tb, "\n|}") orelse return error.Bad;
    var c = std.ArrayList(Cand).init(a);
    var dis = std.ArrayList(f32).init(a);
    try c.append(.{ .n = "平均" });
    try dis.append(0);
    var last: []const u8 = "";
    var row = std.ArrayList([]const u8).init(a);
    var lines = std.mem.splitScalar(u8, wikitext[tb..te], '\n');
    while (lines.next()) |raw| {
        const l = std.mem.trim(u8, raw, " \r");
        const row_end = std.mem.startsWith(u8, l, "|-");
        if (!row_end and l.len > 0 and l[0] == '|' and !std.mem.startsWith(u8, l, "{|")) try row.append(cell(l));
        if (!row_end and lines.peek() != null) continue;
        defer row.clearRetainingCapacity();
        if (row.items.len < 4) continue;
        const ap = pct(row.items[2]) orelse continue;
        const dp = pct(row.items[3]) orelse continue;
        if (last.len == 0) last = row.items[1];
        try c.append(.{ .n = try plain(a, row.items[0]), .pct = ap });
        try dis.append(dp);
    }
    const n = c.items.len - 1;
    if (n == 0) return error.Bad;
    for (c.items[1..], dis.items[1..]) |x, d| {
        c.items[0].pct += x.pct / @as(f32, @floatFromInt(n));
        dis.items[0] += d / @as(f32, @floatFromInt(n));
    }
    return .{ .who = "us", .src = "Wikipedia", .last = last, .n = @intCast(n), .c = c.items, .dis = dis.items };
}

test "us races" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const j =
        \\{"last_updated_utc":"2026-12-19T01:20:24Z","rows":[
        \\["SEN-OH","OH","Senate","Ohio Senate","final","won","","A","D",100,50.0,200,1],
        \\["SEN-OH","OH","Senate","Ohio Senate","final","","","B","R",99,49.5,200,1],
        \\["GOV-OH","OH","Governor","Ohio Governor","counting","not_final","","C","R",60,60,100,1],
        \\["GOV-OH","OH","Governor","Ohio Governor","counting","not_final","","D","D",40,40,100,1],
        \\["OH-01","OH","House","Ohio 1","final","won","","E","R",9,90,10,1],
        \\["AG-OH","OH","Attorney General","x","final","won","","F","R",1,100,1,1]]}
    ;
    const u = try parseUs(ar.allocator(), j);
    try std.testing.expectEqual([4]u16{ 1, 0, 0, 0 }, u.sen);
    try std.testing.expectEqual([4]u16{ 0, 0, 0, 1 }, u.gov);
    try std.testing.expectEqual([4]u16{ 0, 1, 0, 0 }, u.house);
    try std.testing.expectEqual(@as(usize, 1), u.st.len);
    try std.testing.expectEqualStrings("D", u.st[0].sen);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), u.st[0].sm, 0.01);
    try std.testing.expect(u.st[0].gc);
    try std.testing.expectEqualStrings("SEN-OH", u.key[0].id);
}

test "fr departements" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const t = "Code;Lib;Etat;Inscrits;Abs;x;Votants;x;x;x;x;x;x;x;Exp;x;x;Sexe;Nom;Prenom;Voix;x;%Exp\r\n" ++
        "01;Ain;Complet;100;20;20,00;80;80,00;0;0;0;0;0;0;80;0;0;M;MACRON;Emmanuel;50;50,00;62,50;F;LE PEN;Marine;30;30,00;37,50\r\n" ++
        "02;Aisne;Complet;100;20;20,00;80;80,00;0;0;0;0;0;0;80;0;0;M;MACRON;Emmanuel;20;20,00;25,00;F;LE PEN;Marine;60;60,00;75,00\r\n";
    const f = try parseFr(ar.allocator(), t, "test");
    try std.testing.expectEqual(@as(usize, 2), f.c.len);
    try std.testing.expectEqualStrings("Emmanuel MACRON", f.c[0].n);
    try std.testing.expectEqual(@as(u64, 90), f.c[1].v);
    try std.testing.expectEqual(@as(u8, 1), f.dep[1].w);
    try std.testing.expectApproxEqAbs(@as(f32, 75), f.dep[1].pct, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 80), f.turnout, 0.01);
}

test "wikipedia polls" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const w =
        \\== First round ==
        \\{| class="wikitable"
        \\! Polling firm
        \\! Date
        \\! Sample
        \\! Abs.
        \\! {{vert header|stp=1|[[Jean-Luc Mélenchon]]}}
        \\! {{vert header|stp=1|[[Marine Le Pen]]}}
        \\|-
        \\| rowspan="2" style="background:#FFCCCC;"|[https://x.fr/a Ifop]
        \\| rowspan="2" {{Opdrts|14|16|Dec|2026|year}}
        \\| rowspan="2"|1,605
        \\| rowspan="2"|33%
        \\| style="background:#E6D8F3;" | '''19%'''
        \\|31.5%
        \\|-
        \\|20%
        \\|33%
        \\|-
        \\|[https://x.fr/b Elabe]
        \\|{{Opdrts|10|Dec|2026|year}}
        \\|1,000
        \\|30%
        \\|21%
        \\| –
        \\|}
        \\== Second round ==
        \\==== Approval ====
        \\{| class="wikitable"
        \\!Aggregator
        \\|-
        \\|[https://cnn.com CNN]
        \\|December 2, 2026
        \\| 34.0%
        \\| style="color: white" | 65.0%
        \\|-
        \\|[https://nbc.com NBC News]
        \\|December 2, 2026
        \\| 38.0%
        \\| 61.0%
        \\|}
    ;
    const p = try parseFrPolls(ar.allocator(), w, 5);
    try std.testing.expectEqual(@as(u16, 2), p.n);
    try std.testing.expectEqualStrings("Ifop 14–16 Dec 2026", p.last);
    try std.testing.expectEqualStrings("Marine Le Pen", p.c[0].n);
    try std.testing.expectApproxEqAbs(@as(f32, 31.5), p.c[0].pct, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 20), p.c[1].pct, 0.01);
    const ap = try parseApproval(ar.allocator(), w);
    try std.testing.expectEqual(@as(u16, 2), ap.n);
    try std.testing.expectApproxEqAbs(@as(f32, 36), ap.c[0].pct, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 63), ap.dis[0], 0.01);
    try std.testing.expectEqualStrings("CNN", ap.c[1].n);
}
