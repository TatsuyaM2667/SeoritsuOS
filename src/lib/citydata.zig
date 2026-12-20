// 都市の 3D 地図(オペレーションスペースの「都市」)の横の情報: 画面にも OS にも依存しない読み方と表。
//   ・Google ニュースの RSS(都市名 + 事件・事故・火事)を読み、種類を決め、地名から場所を当てる
//   ・Yahoo!路線情報の運行情報のページ(地方ごと)から、遅れ・運休の路線を抜き出す
//   ・鉄道会社(OpenStreetMap の operator)→ 短い名前・色・サイト(ロゴの取り先)
//   ・OpenStreetMap の建物・施設のタグ → 日本語の種類
const std = @import("std");

// ---------------------------------------------------------------------------
// ニュース(事件・事故・火事)
// ---------------------------------------------------------------------------

pub const Kind = enum(u8) { fire, accident, crime, other };

pub const News = struct { title: []const u8, url: []const u8, src: []const u8, t: i64 };

/// 見出しから種類を決める。事件・事故・火事でなければ null(芸能の「事件」などはここでは区別しない)
pub fn classify(title: []const u8) ?Kind {
    const has = struct {
        fn f(s: []const u8, words: []const []const u8) bool {
            for (words) |w| if (std.mem.indexOf(u8, s, w) != null) return true;
            return false;
        }
    }.f;
    if (has(title, &.{ "火事", "火災", "全焼", "半焼", "燃え", "爆発", "煙" })) return .fire;
    if (has(title, &.{ "事故", "衝突", "はねられ", "ひかれ", "横転", "脱線", "転落", "突っ込", "けが人", "死傷" })) return .accident;
    if (has(title, &.{ "逮捕", "容疑", "殺人", "強盗", "刺され", "切りつけ", "窃盗", "詐欺", "事件", "通り魔", "暴行", "不審者", "盗" })) return .crime;
    return null;
}

pub fn kindName(k: Kind) []const u8 {
    return switch (k) {
        .fire => "火災",
        .accident => "事故",
        .crime => "事件",
        .other => "情報",
    };
}

/// Google ニュースの RSS を読む。見出しの末尾の「 - 媒体名」は src へ分ける。
/// 返す文字列は xml の中を指すか a で確保したもの
pub fn parseRss(a: std.mem.Allocator, xml: []const u8) ![]News {
    var out = std.ArrayList(News).init(a);
    var p: usize = 0;
    while (std.mem.indexOfPos(u8, xml, p, "<item>")) |i| {
        const e = std.mem.indexOfPos(u8, xml, i, "</item>") orelse break;
        const it = xml[i..e];
        p = e;
        const raw = try unescape(a, tag(it, "title") orelse continue);
        var title = raw;
        var src: []const u8 = "";
        if (std.mem.lastIndexOf(u8, raw, " - ")) |k| {
            title = raw[0..k];
            src = raw[k + 3 ..];
        }
        if (tag(it, "source")) |s| src = try unescape(a, s);
        try out.append(.{ .title = title, .url = try unescape(a, tag(it, "link") orelse ""), .src = src, .t = parseRfc822(tag(it, "pubDate") orelse "") orelse 0 });
    }
    return out.items;
}

/// <name ...>中身</name> の中身(CDATA も外す)
fn tag(s: []const u8, name: []const u8) ?[]const u8 {
    var ob: [32]u8 = undefined;
    var cb: [32]u8 = undefined;
    const open = std.fmt.bufPrint(&ob, "<{s}", .{name}) catch return null;
    const close = std.fmt.bufPrint(&cb, "</{s}>", .{name}) catch return null;
    var i = std.mem.indexOf(u8, s, open) orelse return null;
    // <name> か <name 属性…>(<sourceX> のような別の名前は飛ばす)
    while (i + open.len < s.len and s[i + open.len] != '>' and s[i + open.len] != ' ') i = std.mem.indexOfPos(u8, s, i + 1, open) orelse return null;
    const b = (std.mem.indexOfScalarPos(u8, s, i, '>') orelse return null) + 1;
    const e = std.mem.indexOfPos(u8, s, b, close) orelse return null;
    var v = s[b..e];
    if (std.mem.startsWith(u8, v, "<![CDATA[") and std.mem.endsWith(u8, v, "]]>")) v = v[9 .. v.len - 3];
    return v;
}

fn unescape(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '&') == null) return s;
    var o = std.ArrayList(u8).init(a);
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '&') {
            const ents = [_][2][]const u8{ .{ "&amp;", "&" }, .{ "&lt;", "<" }, .{ "&gt;", ">" }, .{ "&quot;", "\"" }, .{ "&#39;", "'" }, .{ "&apos;", "'" } };
            const hit = for (ents) |en| {
                if (std.mem.startsWith(u8, s[i..], en[0])) break en;
            } else null;
            if (hit) |en| {
                try o.appendSlice(en[1]);
                i += en[0].len;
                continue;
            }
        }
        try o.append(s[i]);
        i += 1;
    }
    return o.items;
}

/// "Sat, 20 Dec 2026 02:15:00 GMT" → UNIX 秒
pub fn parseRfc822(s: []const u8) ?i64 {
    var it = std.mem.tokenizeScalar(u8, s, ' ');
    _ = it.next() orelse return null;
    const d = std.fmt.parseInt(u8, it.next() orelse return null, 10) catch return null;
    const ms = it.next() orelse return null;
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    const mo = for (months, 1..) |m, i| {
        if (std.mem.eql(u8, m, ms)) break i;
    } else return null;
    const y = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    var hms = std.mem.splitScalar(u8, it.next() orelse return null, ':');
    const hh = std.fmt.parseInt(i64, hms.next() orelse return null, 10) catch return null;
    const mm = std.fmt.parseInt(i64, hms.next() orelse return null, 10) catch return null;
    const ss = std.fmt.parseInt(i64, hms.next() orelse "0", 10) catch 0;
    return days(y, @intCast(mo), d) * 86400 + hh * 3600 + mm * 60 + ss;
}

/// 1970-01-01 からの日数(グレゴリオ暦)
fn days(y0: i32, m: u8, d: u8) i64 {
    const y: i64 = if (m <= 2) y0 - 1 else y0;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp: i64 = @mod(@as(i64, m) + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

/// 見出しに出てくる地名(駅・建物・川の名前)の中で、いちばん長く当たったものの番号。無ければ null。
/// 「駅」が付いた名前は付けない形でも探す(「目黒駅」と「目黒」)。2 文字以下は誤りが多いので使わない
pub fn locate(title: []const u8, names: []const []const u8) ?usize {
    var best: ?usize = null;
    var best_len: usize = 0;
    for (names, 0..) |n0, i| {
        const n = if (std.mem.endsWith(u8, n0, "駅")) n0[0 .. n0.len - "駅".len] else n0;
        if (n.len <= 6 or n.len <= best_len) continue; // 日本語 2 文字 = 6 バイト
        if (std.mem.indexOf(u8, title, n) != null) {
            best = i;
            best_len = n.len;
        }
    }
    return best;
}

// ---------------------------------------------------------------------------
// 運行情報(Yahoo!路線情報の地方ごとのページ)
// ---------------------------------------------------------------------------

pub const Delay = struct { line: []const u8, status: []const u8, text: []const u8 };

/// 都道府県 → Yahoo!路線情報の地方の番号(2 北海道・3 東北・4 関東・5 中部・6 近畿・7 九州・8 中国・9 四国)
pub fn yahooArea(pref: []const u8) u8 {
    const T = [_]struct { u8, []const []const u8 }{
        .{ 2, &.{"北海道"} },
        .{ 3, &.{ "青森", "岩手", "宮城", "秋田", "山形", "福島" } },
        .{ 4, &.{ "茨城", "栃木", "群馬", "埼玉", "千葉", "東京", "神奈川", "山梨" } },
        .{ 5, &.{ "新潟", "富山", "石川", "福井", "長野", "岐阜", "静岡", "愛知" } },
        .{ 6, &.{ "三重", "滋賀", "京都", "大阪", "兵庫", "奈良", "和歌山" } },
        .{ 8, &.{ "鳥取", "島根", "岡山", "広島", "山口" } },
        .{ 9, &.{ "徳島", "香川", "愛媛", "高知" } },
        .{ 7, &.{ "福岡", "佐賀", "長崎", "熊本", "大分", "宮崎", "鹿児島", "沖縄" } },
    };
    for (T) |e| for (e[1]) |p| if (std.mem.startsWith(u8, pref, p)) return e[0];
    return 4;
}

/// 「現在運行情報のある路線」の表の行: <tr><td><a …>路線</a></td><td>…<span class="colTrouble">状況</span></td><td>説明</td></tr>
pub fn parseYahoo(a: std.mem.Allocator, html: []const u8) ![]Delay {
    var out = std.ArrayList(Delay).init(a);
    var p: usize = 0;
    while (std.mem.indexOfPos(u8, html, p, "class=\"colTrouble\">")) |i| {
        p = i + 1;
        const row = std.mem.lastIndexOf(u8, html[0..i], "<tr>") orelse continue;
        const end = std.mem.indexOfPos(u8, html, i, "</tr>") orelse continue;
        const r = html[row..end];
        const a0 = std.mem.indexOf(u8, r, "<a ") orelse continue;
        const a1 = (std.mem.indexOfScalarPos(u8, r, a0, '>') orelse continue) + 1;
        const a2 = std.mem.indexOfPos(u8, r, a1, "</a>") orelse continue;
        const s0 = (std.mem.indexOf(u8, r, "class=\"colTrouble\">") orelse continue) + "class=\"colTrouble\">".len;
        const s1 = std.mem.indexOfPos(u8, r, s0, "</span>") orelse continue;
        const t0 = (std.mem.lastIndexOf(u8, r, "<td>") orelse continue) + 4;
        const t1 = std.mem.indexOfPos(u8, r, t0, "</td>") orelse r.len;
        const line = r[a1..a2];
        // 同じ路線は 1 回だけ(ページの上と下の表に同じ行が出る)
        const dup = for (out.items) |d| {
            if (std.mem.eql(u8, d.line, line)) break true;
        } else false;
        if (dup) continue;
        try out.append(.{ .line = line, .status = r[s0..s1], .text = if (t0 < t1 and t0 > s1) r[t0..t1] else "" });
    }
    return out.items;
}

// ---------------------------------------------------------------------------
// 鉄道会社(OpenStreetMap の operator。「;」で複数のことがある)
// ---------------------------------------------------------------------------

pub const Op = struct { key: []const u8, short: []const u8, color: u32, site: []const u8 };

pub const ops = [_]Op{
    .{ .key = "東日本旅客鉄道", .short = "JR東日本", .color = 0x2ea043, .site = "jreast.co.jp" },
    .{ .key = "東海旅客鉄道", .short = "JR東海", .color = 0xf08200, .site = "jr-central.co.jp" },
    .{ .key = "西日本旅客鉄道", .short = "JR西日本", .color = 0x0072bc, .site = "westjr.co.jp" },
    .{ .key = "北海道旅客鉄道", .short = "JR北海道", .color = 0x03c13d, .site = "jrhokkaido.co.jp" },
    .{ .key = "四国旅客鉄道", .short = "JR四国", .color = 0x00acd1, .site = "jr-shikoku.co.jp" },
    .{ .key = "九州旅客鉄道", .short = "JR九州", .color = 0xe60012, .site = "jrkyushu.co.jp" },
    .{ .key = "東京地下鉄", .short = "東京メトロ", .color = 0x00a7db, .site = "tokyometro.jp" },
    .{ .key = "東京都交通局", .short = "都営", .color = 0x199a4a, .site = "kotsu.metro.tokyo.jp" },
    .{ .key = "東急", .short = "東急", .color = 0xda0442, .site = "tokyu.co.jp" },
    .{ .key = "東京急行", .short = "東急", .color = 0xda0442, .site = "tokyu.co.jp" },
    .{ .key = "京王", .short = "京王", .color = 0xdd0077, .site = "keio.co.jp" },
    .{ .key = "小田急", .short = "小田急", .color = 0x2288cc, .site = "odakyu.jp" },
    .{ .key = "西武", .short = "西武", .color = 0x36c, .site = "seiburailway.jp" },
    .{ .key = "東武", .short = "東武", .color = 0x0f6cc3, .site = "tobu.co.jp" },
    .{ .key = "京急", .short = "京急", .color = 0xe5171f, .site = "keikyu.co.jp" },
    .{ .key = "京浜急行", .short = "京急", .color = 0xe5171f, .site = "keikyu.co.jp" },
    .{ .key = "京成", .short = "京成", .color = 0x1b3f8b, .site = "keisei.co.jp" },
    .{ .key = "相模鉄道", .short = "相鉄", .color = 0x1f3d8f, .site = "sotetsu.co.jp" },
    .{ .key = "横浜市交通局", .short = "横浜市営", .color = 0x0070c0, .site = "city.yokohama.lg.jp" },
    .{ .key = "東京臨海高速鉄道", .short = "りんかい線", .color = 0x00418e, .site = "twr.co.jp" },
    .{ .key = "ゆりかもめ", .short = "ゆりかもめ", .color = 0x1661a9, .site = "yurikamome.co.jp" },
    .{ .key = "首都圏新都市鉄道", .short = "TX", .color = 0x000084, .site = "mir.co.jp" },
    .{ .key = "東京モノレール", .short = "モノレール", .color = 0x0068b7, .site = "tokyo-monorail.co.jp" },
    .{ .key = "名古屋鉄道", .short = "名鉄", .color = 0xd2232a, .site = "meitetsu.co.jp" },
    .{ .key = "名古屋市交通局", .short = "名古屋市営", .color = 0xffa500, .site = "kotsu.city.nagoya.jp" },
    .{ .key = "大阪市高速電気軌道", .short = "大阪メトロ", .color = 0x0070c0, .site = "osakametro.co.jp" },
    .{ .key = "阪急", .short = "阪急", .color = 0x8a2232, .site = "hankyu.co.jp" },
    .{ .key = "阪神", .short = "阪神", .color = 0x0068b7, .site = "hanshin.co.jp" },
    .{ .key = "近畿日本鉄道", .short = "近鉄", .color = 0xe60012, .site = "kintetsu.co.jp" },
    .{ .key = "南海", .short = "南海", .color = 0xf08300, .site = "nankai.co.jp" },
    .{ .key = "京阪", .short = "京阪", .color = 0x00744a, .site = "keihan.co.jp" },
    .{ .key = "神戸市交通局", .short = "神戸市営", .color = 0x009944, .site = "kobe-np.co.jp" },
    .{ .key = "京都市交通局", .short = "京都市営", .color = 0x009944, .site = "city.kyoto.lg.jp" },
    .{ .key = "福岡市交通局", .short = "福岡市営", .color = 0xf08300, .site = "subway.city.fukuoka.lg.jp" },
    .{ .key = "西日本鉄道", .short = "西鉄", .color = 0xe60012, .site = "nishitetsu.co.jp" },
    .{ .key = "札幌市交通局", .short = "札幌市営", .color = 0x009944, .site = "city.sapporo.jp" },
    .{ .key = "仙台市交通局", .short = "仙台市営", .color = 0x009944, .site = "kotsu.city.sendai.jp" },
    .{ .key = "埼玉高速鉄道", .short = "埼玉高速", .color = 0x00a0de, .site = "s-rail.co.jp" },
    .{ .key = "北総鉄道", .short = "北総", .color = 0x00a0de, .site = "hokuso-railway.co.jp" },
    .{ .key = "江ノ島電鉄", .short = "江ノ電", .color = 0x009944, .site = "enoden.co.jp" },
};

/// operator の 1 つ(「;」で分けたあとの 1 つ)に合う会社
pub fn opOf(name: []const u8) ?*const Op {
    for (&ops) |*o| if (std.mem.indexOf(u8, name, o.key) != null) return o;
    return null;
}

/// URL や「www.」付きのホスト名から、ロゴを取るためのドメイン(「https://www.tokyu.co.jp/x」→「tokyu.co.jp」)
pub fn domainOf(url: []const u8) []const u8 {
    var s = url;
    if (std.mem.indexOf(u8, s, "://")) |i| s = s[i + 3 ..];
    if (std.mem.indexOfAny(u8, s, "/?#:")) |i| s = s[0..i];
    if (std.mem.startsWith(u8, s, "www.")) s = s[4..];
    // ドメインに使える文字だけ(キャッシュのファイル名にも使う)
    for (s) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '-')) return "";
    return if (std.mem.indexOfScalar(u8, s, '.') != null) s else "";
}

// ---------------------------------------------------------------------------
// 建物・施設の種類(OpenStreetMap のタグ)
// ---------------------------------------------------------------------------

/// key=value のタグの種類を日本語で。知らないものは null
pub fn placeKind(key: []const u8, val: []const u8) ?[]const u8 {
    const T = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "amenity", "hospital", "病院" },              .{ "amenity", "clinic", "診療所" },
        .{ "amenity", "school", "学校" },                .{ "amenity", "university", "大学" },
        .{ "amenity", "college", "専門学校" },         .{ "amenity", "police", "警察" },
        .{ "amenity", "fire_station", "消防署" },       .{ "amenity", "townhall", "役所" },
        .{ "amenity", "library", "図書館" },            .{ "amenity", "place_of_worship", "寺社・教会" },
        .{ "amenity", "theatre", "劇場" },               .{ "amenity", "cinema", "映画館" },
        .{ "amenity", "post_office", "郵便局" },        .{ "amenity", "bank", "銀行" },
        .{ "amenity", "embassy", "大使館" },            .{ "amenity", "courthouse", "裁判所" },
        .{ "tourism", "museum", "博物館・美術館" }, .{ "tourism", "hotel", "ホテル" },
        .{ "tourism", "attraction", "名所" },            .{ "tourism", "gallery", "ギャラリー" },
        .{ "shop", "mall", "商業施設" },               .{ "shop", "department_store", "百貨店" },
        .{ "shop", "supermarket", "スーパー" },        .{ "office", "company", "会社" },
        .{ "office", "government", "官公庁" },          .{ "office", "yes", "オフィス" },
        .{ "office", "diplomatic", "大使館" },          .{ "office", "travel_agent", "旅行会社" },
        .{ "office", "it", "IT企業" },                   .{ "office", "telecommunication", "通信会社" },
        .{ "office", "newspaper", "新聞社" },           .{ "office", "insurance", "保険会社" },
        .{ "office", "financial", "金融" },              .{ "office", "lawyer", "法律事務所" },
        .{ "building", "office", "オフィスビル" },   .{ "building", "commercial", "商業ビル" },
        .{ "building", "retail", "商業ビル" },         .{ "building", "hotel", "ホテル" },
        .{ "building", "hospital", "病院" },             .{ "building", "school", "学校" },
        .{ "building", "university", "大学" },           .{ "building", "train_station", "駅ビル" },
        .{ "building", "government", "官公庁" },        .{ "building", "public", "公共施設" },
        .{ "building", "civic", "公共施設" },          .{ "building", "stadium", "競技場" },
        .{ "building", "temple", "寺" },                  .{ "building", "shrine", "神社" },
        .{ "building", "church", "教会" },               .{ "building", "apartments", "マンション" },
        .{ "leisure", "stadium", "競技場" },            .{ "leisure", "park", "公園" },
    };
    for (T) |e| if (std.mem.eql(u8, e[0], key) and std.mem.eql(u8, e[1], val)) return e[2];
    return null;
}

test "classify" {
    try std.testing.expectEqual(Kind.fire, classify("目黒区で住宅火災 2人けが").?);
    try std.testing.expectEqual(Kind.accident, classify("トラックが高架に衝突 車体が傾く").?);
    try std.testing.expectEqual(Kind.crime, classify("強盗の疑いで男を逮捕").?);
    try std.testing.expect(classify("目黒川の桜が見頃") == null);
}

test "rss" {
    const xml =
        \\<rss><channel><title>x</title><item><title>トラックが高架に衝突 東京・田園調布 - テレビ朝日</title><link>https://news.google.com/a?x=1&amp;y=2</link><pubDate>Sat, 20 Dec 2026 02:15:00 GMT</pubDate><source url="https://news.tv-asahi.co.jp">テレビ朝日系（ANN）</source></item>
        \\<item><title>A &amp; B</title><link>u</link><pubDate>bad</pubDate></item></channel></rss>
    ;
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const n = try parseRss(ar.allocator(), xml);
    try std.testing.expectEqual(@as(usize, 2), n.len);
    try std.testing.expectEqualStrings("トラックが高架に衝突 東京・田園調布", n[0].title);
    try std.testing.expectEqualStrings("テレビ朝日系（ANN）", n[0].src);
    try std.testing.expectEqualStrings("https://news.google.com/a?x=1&y=2", n[0].url);
    // 2026-12-20 02:15:00 UTC
    try std.testing.expectEqual(@as(i64, 1797732900), n[0].t);
    try std.testing.expectEqualStrings("A & B", n[1].title);
}

test "locate" {
    const names = [_][]const u8{ "目黒駅", "田園調布駅", "中目黒", "代官山駅" };
    try std.testing.expectEqual(@as(?usize, 1), locate("トラックが高架に衝突 東京・田園調布", &names));
    try std.testing.expectEqual(@as(?usize, 2), locate("中目黒で火事", &names));
    try std.testing.expect(locate("渋谷で事故", &names) == null);
}

test "yahoo" {
    const html =
        \\<table><tr><td><a href="/diainfo/43/44">青梅線[青梅～奥多摩]</a></td><td><span class="icnAlert"></span><span class="colTrouble">運転状況</span></td><td>荒天予想の影響で、18:00頃か...</td></tr>
        \\<tr><td><a href="/diainfo/133/0">東京メトロ丸ノ内線</a></td><td><span class="icnAlert"></span><span class="colTrouble">遅延</span></td><td>10:04頃、西新宿駅での...</td></tr></table>
        \\<tr><td><a href="/diainfo/43/44">青梅線[青梅～奥多摩]</a></td><td><span class="colTrouble">運転状況</span></td><td>x</td></tr>
    ;
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const d = try parseYahoo(ar.allocator(), html);
    try std.testing.expectEqual(@as(usize, 2), d.len);
    try std.testing.expectEqualStrings("東京メトロ丸ノ内線", d[1].line);
    try std.testing.expectEqualStrings("遅延", d[1].status);
    try std.testing.expectEqualStrings("10:04頃、西新宿駅での...", d[1].text);
    try std.testing.expectEqual(@as(u8, 4), yahooArea("東京都"));
    try std.testing.expectEqual(@as(u8, 6), yahooArea("大阪府"));
    try std.testing.expectEqual(@as(u8, 7), yahooArea("福岡県"));
}

test "operators and domains" {
    try std.testing.expectEqualStrings("東急", opOf("東急電鉄").?.short);
    try std.testing.expectEqualStrings("東急", opOf("東京急行電鉄").?.short);
    try std.testing.expectEqualStrings("JR東日本", opOf("東日本旅客鉄道").?.short);
    try std.testing.expect(opOf("知らない鉄道") == null);
    try std.testing.expectEqualStrings("tokyu.co.jp", domainOf("https://www.tokyu.co.jp/railway/"));
    try std.testing.expectEqualStrings("example.jp", domainOf("example.jp"));
    try std.testing.expectEqualStrings("", domainOf("https://x y.com"));
    try std.testing.expectEqualStrings("病院", placeKind("amenity", "hospital").?);
}
