// オペレーションスペース(ame-intel)の読み取り: RSS・RDF・Atom の記事、日付、記事ページの og:image、
// 見出しの地名(地球儀に置く場所)、重大度(0 平常 / 1 注意 / 2 警戒 / 3 緊急)。
// XML は全部は読まない: 記事の塊(<item>・<entry>)を切り出し、その中の決まったタグだけを拾う。
const std = @import("std");

pub const Item = struct {
    title: []const u8 = "",
    link: []const u8 = "",
    /// UNIX 秒(読めなければ 0)
    date: i64 = 0,
    /// 画像の URL(media:thumbnail・media:content・画像の enclosure)
    image: []const u8 = "",
    /// YouTube の動画 ID(Atom の yt:videoId)
    video: []const u8 = "",
    /// 記事の説明(一部)
    desc: []const u8 = "",
};

/// 記事を新しい順とは限らない並び(フィードの順)で out に入れ、入れた数を返す。文字列は xml の中を指す(エスケープはそのまま)
pub fn feedItems(xml: []const u8, out: []Item) usize {
    var n: usize = 0;
    var pos: usize = 0;
    while (n < out.len) {
        const a = nextOpen(xml, pos, "item") orelse nextOpen(xml, pos, "entry") orelse break;
        const close_name: []const u8 = if (std.mem.startsWith(u8, xml[a + 1 ..], "item")) "</item>" else "</entry>";
        const b = std.mem.indexOfPos(u8, xml, a, close_name) orelse break;
        const blk = xml[a..b];
        var it = Item{};
        it.title = text(blk, "title") orelse "";
        it.link = text(blk, "link") orelse "";
        if (it.link.len == 0) if (openTag(blk, "link")) |t| {
            it.link = attr(t, "href") orelse "";
        };
        const d = text(blk, "pubDate") orelse text(blk, "dc:date") orelse text(blk, "published") orelse text(blk, "updated") orelse "";
        it.date = parseDate(std.mem.trim(u8, d, " \t\r\n")) orelse 0;
        it.desc = text(blk, "description") orelse text(blk, "media:description") orelse "";
        it.video = text(blk, "yt:videoId") orelse "";
        it.image = imageOf(blk);
        out[n] = it;
        n += 1;
        pos = b + close_name.len;
    }
    return n;
}

/// <name> か <name 属性…> の始まり(<items> のような別名は飛ばす)
fn nextOpen(s: []const u8, from: usize, name: []const u8) ?usize {
    var p = from;
    while (std.mem.indexOfPos(u8, s, p, "<")) |i| {
        const rest = s[i + 1 ..];
        if (std.mem.startsWith(u8, rest, name) and rest.len > name.len and (rest[name.len] == '>' or rest[name.len] == ' ' or rest[name.len] == '\n' or rest[name.len] == '/'))
            return i;
        p = i + 1;
    }
    return null;
}

/// 開きタグの中身(< と > の間)
fn openTag(blk: []const u8, name: []const u8) ?[]const u8 {
    const a = nextOpen(blk, 0, name) orelse return null;
    const b = std.mem.indexOfScalarPos(u8, blk, a, '>') orelse return null;
    return blk[a + 1 .. b];
}

/// <name …>中身</name> の中身(CDATA は外す)。空タグ・閉じタグがなければ null
fn text(blk: []const u8, name: []const u8) ?[]const u8 {
    const a = nextOpen(blk, 0, name) orelse return null;
    const gt = std.mem.indexOfScalarPos(u8, blk, a, '>') orelse return null;
    if (blk[gt - 1] == '/') return null;
    var cb: [48]u8 = undefined;
    const close = std.fmt.bufPrint(&cb, "</{s}>", .{name}) catch return null;
    const b = std.mem.indexOfPos(u8, blk, gt, close) orelse return null;
    var v = std.mem.trim(u8, blk[gt + 1 .. b], " \t\r\n");
    if (std.mem.startsWith(u8, v, "<![CDATA[") and std.mem.endsWith(u8, v, "]]>")) v = std.mem.trim(u8, v[9 .. v.len - 3], " \t\r\n");
    return v;
}

/// 属性の値(name="…" か name='…')
fn attr(tag: []const u8, name: []const u8) ?[]const u8 {
    var p: usize = 0;
    while (std.mem.indexOfPos(u8, tag, p, name)) |i| {
        p = i + name.len;
        if (i > 0 and tag[i - 1] != ' ' and tag[i - 1] != '\n' and tag[i - 1] != '\t') continue;
        var j = p;
        while (j < tag.len and tag[j] == ' ') j += 1;
        if (j >= tag.len or tag[j] != '=') continue;
        j += 1;
        while (j < tag.len and tag[j] == ' ') j += 1;
        if (j >= tag.len or (tag[j] != '"' and tag[j] != '\'')) continue;
        const e = std.mem.indexOfScalarPos(u8, tag, j + 1, tag[j]) orelse return null;
        return tag[j + 1 .. e];
    }
    return null;
}

fn imageOf(blk: []const u8) []const u8 {
    if (openTag(blk, "media:thumbnail")) |t| if (attr(t, "url")) |u| return u;
    var p: usize = 0;
    // enclosure・media:content は画像のものだけ(音声・動画の enclosure もある)
    for ([_][]const u8{ "enclosure", "media:content" }) |nm| {
        p = 0;
        while (nextOpen(blk, p, nm)) |a| {
            const b = std.mem.indexOfScalarPos(u8, blk, a, '>') orelse break;
            const t = blk[a + 1 .. b];
            const ty = attr(t, "type") orelse attr(t, "medium") orelse "";
            if (std.mem.startsWith(u8, ty, "image")) if (attr(t, "url")) |u| return u;
            p = b;
        }
    }
    return "";
}

/// 記事ページの og:image(<meta property="og:image" content="…">。属性の順は問わない)
pub fn ogImage(html: []const u8) ?[]const u8 {
    var p: usize = 0;
    while (std.mem.indexOfPos(u8, html, p, "og:image")) |i| {
        p = i + 8;
        const a = std.mem.lastIndexOfScalar(u8, html[0..i], '<') orelse continue;
        const b = std.mem.indexOfScalarPos(u8, html, i, '>') orelse return null;
        const t = html[a + 1 .. b];
        if (!std.mem.startsWith(u8, t, "meta")) continue;
        const prop = attr(t, "property") orelse attr(t, "name") orelse "";
        if (!std.mem.eql(u8, prop, "og:image")) continue;
        if (attr(t, "content")) |u| if (u.len > 0) return u;
    }
    return null;
}

/// &amp; &lt; &gt; &quot; &apos; &#NN; &#xHH; を戻し、タグ(説明に混ざる <p> など)と改行を除く。buf に収まる分だけ
pub fn clean(src: []const u8, buf: []u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    var space = false;
    while (i < src.len and n + 4 <= buf.len) {
        const ch = src[i];
        if (ch == '<') {
            i = (std.mem.indexOfScalarPos(u8, src, i, '>') orelse src.len) + 1;
            continue;
        }
        if (ch == '\n' or ch == '\r' or ch == '\t' or ch == ' ') {
            if (n > 0 and !space) {
                buf[n] = ' ';
                n += 1;
            }
            space = true;
            i += 1;
            continue;
        }
        space = false;
        if (ch == '&') if (std.mem.indexOfScalarPos(u8, src, i, ';')) |e| if (e - i <= 9) {
            const ent = src[i + 1 .. e];
            const named = [_]struct { []const u8, u8 }{ .{ "amp", '&' }, .{ "lt", '<' }, .{ "gt", '>' }, .{ "quot", '"' }, .{ "apos", '\'' }, .{ "nbsp", ' ' } };
            var cp: ?u21 = null;
            for (named) |nm| if (std.mem.eql(u8, ent, nm[0])) {
                cp = nm[1];
            };
            if (cp == null and ent.len > 1 and ent[0] == '#') {
                cp = if (ent[1] == 'x' or ent[1] == 'X') std.fmt.parseInt(u21, ent[2..], 16) catch null else std.fmt.parseInt(u21, ent[1..], 10) catch null;
            }
            if (cp) |v| {
                n += std.unicode.utf8Encode(v, buf[n..]) catch 0;
                i = e + 1;
                continue;
            }
        };
        buf[n] = ch;
        n += 1;
        i += 1;
    }
    // 途中で切れたら、最後の文字が欠けていないか(UTF-8 の頭のバイトの長さと比べる)
    if (i < src.len) {
        var s = n;
        while (s > 0 and (buf[s - 1] & 0xC0) == 0x80) s -= 1;
        if (s > 0 and buf[s - 1] >= 0xC0) {
            const want = std.unicode.utf8ByteSequenceLength(buf[s - 1]) catch 1;
            if (n - (s - 1) < want) n = s - 1;
        }
    }
    return std.mem.trimRight(u8, buf[0..n], " ");
}

// ---------------- 日付 ----------------

fn daysFromCivil(y_in: i64, m: i64, d: i64) i64 {
    const y = if (m <= 2) y_in - 1 else y_in;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp = @mod(m + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

fn num(s: []const u8) ?i64 {
    return std.fmt.parseInt(i64, s, 10) catch null;
}

/// RFC 822(「Fri, 18 Dec 2026 13:20:08 +0900」「… GMT」)と ISO 8601(「2026-12-17T15:50+09:00」
/// 「2026-12-17T00:18:33.877」(時差なしは UTC)「…Z」)を UNIX 秒に
pub fn parseDate(s: []const u8) ?i64 {
    if (s.len >= 10 and s[4] == '-' and s[7] == '-') {
        const y = num(s[0..4]) orelse return null;
        const mo = num(s[5..7]) orelse return null;
        const d = num(s[8..10]) orelse return null;
        var t = daysFromCivil(y, mo, d) * 86400;
        if (s.len >= 16 and (s[10] == 'T' or s[10] == ' ')) {
            t += (num(s[11..13]) orelse 0) * 3600 + (num(s[14..16]) orelse 0) * 60;
            var i: usize = 16;
            if (s.len >= 19 and s[16] == ':') {
                t += num(s[17..19]) orelse 0;
                i = 19;
            }
            while (i < s.len and (s[i] == '.' or std.ascii.isDigit(s[i]))) i += 1;
            t -= zone(s[i..]);
        }
        return t;
    }
    // RFC 822: 曜日は省ける
    var it = std.mem.tokenizeAny(u8, s, " ,");
    var tok = it.next() orelse return null;
    if (!std.ascii.isDigit(tok[0])) tok = it.next() orelse return null;
    const d = num(tok) orelse return null;
    const mon = it.next() orelse return null;
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    var mo: i64 = 0;
    for (months, 1..) |m, k| if (std.ascii.startsWithIgnoreCase(mon, m)) {
        mo = @intCast(k);
    };
    if (mo == 0) return null;
    var y = num(it.next() orelse return null) orelse return null;
    if (y < 100) y += 2000;
    const hms = it.next() orelse "00:00:00";
    var hp = std.mem.splitScalar(u8, hms, ':');
    const hh = num(hp.next() orelse "0") orelse 0;
    const mm = num(hp.next() orelse "0") orelse 0;
    const ss = num(hp.next() orelse "0") orelse 0;
    return daysFromCivil(y, mo, d) * 86400 + hh * 3600 + mm * 60 + ss - zone(it.next() orelse "");
}

/// 時差(秒)。「+0900」「+09:00」「Z」「GMT」「UTC」。分からなければ 0
fn zone(z_in: []const u8) i64 {
    const z = std.mem.trim(u8, z_in, " ");
    if (z.len < 3 or (z[0] != '+' and z[0] != '-')) return 0;
    const sign: i64 = if (z[0] == '-') -1 else 1;
    const h = num(z[1..3]) orelse return 0;
    const m_s = if (z.len >= 6 and z[3] == ':') z[4..6] else if (z.len >= 5) z[3..5] else "00";
    return sign * (h * 3600 + (num(m_s) orelse 0) * 60);
}

// ---------------- 重大度 ----------------

/// CVSS の点数 → 重大度(9 以上は緊急、7 以上は警戒)
pub fn cvssLevel(score: f32) u8 {
    return if (score >= 9) 3 else if (score >= 7) 2 else 1;
}

/// 見出しの言葉から重大度を決める。
/// shortcut: 言葉の一覧で決めるだけ(「地震」があれば小さな地震でも緊急)。外れが多ければ情報源ごとの重みを足す
pub fn textLevel(title: []const u8) u8 {
    const urgent = [_][]const u8{ "速報", "緊急", "地震", "津波", "戦争", "侵攻", "ミサイル", "核実験", "テロ", "噴火", "Breaking", "BREAKING", "war ", "missile", "earthquake", "tsunami", "invasion", "nuclear", "zero-day", "Zero-Day", "ゼロデイ", "actively exploited", "Actively Exploited" };
    const warn = [_][]const u8{ "攻撃", "爆発", "死亡", "衝突", "制裁", "暴落", "急落", "急騰", "ランサム", "漏えい", "漏洩", "不正アクセス", "脆弱性", "注意喚起", "attack", "Attack", "explosion", "killed", "sanction", "ransomware", "Ransomware", "breach", "Breach", "crash", "Critical", "critical", "RCE", "Remote Code Execution", "hack", "Hack" };
    for (urgent) |w| if (std.mem.indexOf(u8, title, w) != null) return 3;
    for (warn) |w| if (std.mem.indexOf(u8, title, w) != null) return 2;
    return 0;
}

/// 相場の上げ下げ(%)→ 重大度(3% 以上動けば緊急)
pub fn moveLevel(pct: f32) u8 {
    const a = @abs(pct);
    return if (a >= 3) 3 else if (a >= 1.5) 2 else if (a >= 0.7) 1 else 0;
}

// ---------------- 地名 ----------------

pub const Geo = struct { lat: f32, lon: f32 };
const Place = struct { names: []const []const u8, lat: f32, lon: f32 };

/// 見出しに出る国・都市(日本語と英語)。英語は語の頭が合うときだけ(「US」が「BUS」に合わないように)。
/// 「タイ」「米」のように別の語の中に出る短い日本語は入れない
const places = [_]Place{
    .{ .names = &.{ "ウクライナ", "キーウ", "Ukrain", "Kyiv" }, .lat = 50.45, .lon = 30.52 },
    .{ .names = &.{ "ロシア", "モスクワ", "プーチン", "Russia", "Moscow", "Kremlin", "Putin" }, .lat = 55.75, .lon = 37.62 },
    .{ .names = &.{ "ガザ", "Gaza", "Hamas", "ハマス" }, .lat = 31.5, .lon = 34.47 },
    .{ .names = &.{ "イスラエル", "Israel" }, .lat = 31.77, .lon = 35.21 },
    .{ .names = &.{ "イラン", "Iran", "Tehran" }, .lat = 35.69, .lon = 51.39 },
    .{ .names = &.{ "北朝鮮", "North Korea", "Pyongyang", "キム・ジョンウン" }, .lat = 39.03, .lon = 125.75 },
    .{ .names = &.{ "韓国", "ソウル", "South Korea", "Seoul" }, .lat = 37.57, .lon = 126.98 },
    .{ .names = &.{ "台湾", "Taiwan", "Taipei" }, .lat = 25.03, .lon = 121.57 },
    .{ .names = &.{ "中国", "北京", "習近平", "China", "Chinese", "Beijing" }, .lat = 39.9, .lon = 116.4 },
    .{ .names = &.{ "香港", "Hong Kong" }, .lat = 22.32, .lon = 114.17 },
    .{ .names = &.{ "アメリカ", "米国", "米政府", "米大統領", "トランプ", "ワシントン", "ホワイトハウス", "United States", "US ", "U.S.", "Trump", "Washington", "White House", "Congress" }, .lat = 38.9, .lon = -77.04 },
    .{ .names = &.{ "ニューヨーク", "ウォール街", "New York", "Wall Street" }, .lat = 40.71, .lon = -74.0 },
    .{ .names = &.{ "シリコンバレー", "Silicon Valley", "California", "カリフォルニア" }, .lat = 37.39, .lon = -122.08 },
    .{ .names = &.{ "カナダ", "Canada" }, .lat = 45.42, .lon = -75.7 },
    .{ .names = &.{ "メキシコ", "Mexico" }, .lat = 19.43, .lon = -99.13 },
    .{ .names = &.{ "ブラジル", "Brazil" }, .lat = -15.79, .lon = -47.88 },
    .{ .names = &.{ "アルゼンチン", "Argentina" }, .lat = -34.6, .lon = -58.38 },
    .{ .names = &.{ "ベネズエラ", "Venezuela" }, .lat = 10.49, .lon = -66.88 },
    .{ .names = &.{ "イギリス", "英国", "ロンドン", "Britain", "British", "UK ", "London" }, .lat = 51.51, .lon = -0.13 },
    .{ .names = &.{ "フランス", "パリ", "France", "French", "Paris" }, .lat = 48.86, .lon = 2.35 },
    .{ .names = &.{ "ドイツ", "ベルリン", "Germany", "German", "Berlin" }, .lat = 52.52, .lon = 13.4 },
    .{ .names = &.{ "欧州", "ＥＵ", "EU ", "Europe", "Brussels" }, .lat = 50.85, .lon = 4.35 },
    .{ .names = &.{ "イタリア", "Italy" }, .lat = 41.9, .lon = 12.5 },
    .{ .names = &.{ "スペイン", "Spain" }, .lat = 40.42, .lon = -3.7 },
    .{ .names = &.{ "ポーランド", "Poland" }, .lat = 52.23, .lon = 21.01 },
    .{ .names = &.{ "トルコ", "Turkey", "Türkiye" }, .lat = 39.93, .lon = 32.86 },
    .{ .names = &.{ "シリア", "Syria" }, .lat = 33.51, .lon = 36.29 },
    .{ .names = &.{ "レバノン", "Lebanon" }, .lat = 33.89, .lon = 35.5 },
    .{ .names = &.{ "サウジ", "Saudi" }, .lat = 24.71, .lon = 46.68 },
    .{ .names = &.{ "イエメン", "Yemen", "フーシ", "Houthi" }, .lat = 15.37, .lon = 44.19 },
    .{ .names = &.{ "エジプト", "Egypt" }, .lat = 30.04, .lon = 31.24 },
    .{ .names = &.{ "スーダン", "Sudan" }, .lat = 15.5, .lon = 32.56 },
    .{ .names = &.{ "ナイジェリア", "Nigeria" }, .lat = 9.08, .lon = 7.4 },
    .{ .names = &.{ "南アフリカ", "South Africa" }, .lat = -25.75, .lon = 28.19 },
    .{ .names = &.{ "インド", "India", "New Delhi" }, .lat = 28.61, .lon = 77.21 },
    .{ .names = &.{ "パキスタン", "Pakistan" }, .lat = 33.68, .lon = 73.05 },
    .{ .names = &.{ "アフガニスタン", "Afghan" }, .lat = 34.53, .lon = 69.17 },
    .{ .names = &.{ "インドネシア", "Indonesia" }, .lat = -6.2, .lon = 106.85 },
    .{ .names = &.{ "フィリピン", "Philippines" }, .lat = 14.6, .lon = 120.98 },
    .{ .names = &.{ "ベトナム", "Vietnam" }, .lat = 21.03, .lon = 105.85 },
    .{ .names = &.{ "バンコク", "Thailand", "Bangkok" }, .lat = 13.76, .lon = 100.5 },
    .{ .names = &.{ "シンガポール", "Singapore" }, .lat = 1.35, .lon = 103.82 },
    .{ .names = &.{ "オーストラリア", "Australia" }, .lat = -35.28, .lon = 149.13 },
    .{ .names = &.{ "沖縄", "Okinawa" }, .lat = 26.21, .lon = 127.68 },
    .{ .names = &.{ "北海道", "札幌", "Hokkaido", "Sapporo" }, .lat = 43.06, .lon = 141.35 },
    .{ .names = &.{ "大阪", "Osaka" }, .lat = 34.69, .lon = 135.5 },
    .{ .names = &.{ "日本", "東京", "政府", "首相", "日銀", "国会", "Japan", "Tokyo" }, .lat = 35.68, .lon = 139.76 },
};

/// 見出しで最初に見つかった場所(表の上にあるものが優先: 「ウクライナとロシア」はウクライナ)
pub fn locate(title: []const u8) ?Geo {
    for (places) |p| for (p.names) |n| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, title, from, n)) |i| {
            from = i + 1;
            // 英語の名前は語の頭だけ(前が英字なら別の語)
            if (n[0] < 0x80 and i > 0 and std.ascii.isAlphabetic(title[i - 1])) continue;
            return .{ .lat = p.lat, .lon = p.lon };
        }
    };
    return null;
}

/// 見出しの中の最初の CVE 番号(「CVE-2026-131524」)
pub fn cveId(s: []const u8) ?[]const u8 {
    const i = std.mem.indexOf(u8, s, "CVE-") orelse return null;
    var e = i + 4;
    while (e < s.len and (std.ascii.isDigit(s[e]) or s[e] == '-')) e += 1;
    return if (e - i >= 13) s[i..e] else null;
}

// ---------------- NVD・KEV・相場(JSON) ----------------

pub const Cve = struct { id: []const u8, score: f32, desc: []const u8, published: i64 };

const NvdMetric = struct { cvssData: struct { baseScore: f32 = 0 } = .{} };
const Nvd = struct {
    vulnerabilities: []const struct {
        cve: struct {
            id: []const u8,
            published: []const u8 = "",
            descriptions: []const struct { lang: []const u8 = "", value: []const u8 = "" } = &.{},
            metrics: struct {
                cvssMetricV40: []const NvdMetric = &.{},
                cvssMetricV31: []const NvdMetric = &.{},
                cvssMetricV30: []const NvdMetric = &.{},
            } = .{},
        },
    } = &.{},
};

/// NVD の CVE API 2.0 の返事から CVE を読む(英語の説明、一番高い点数)。a で確保した配列を返す
pub fn parseNvd(a: std.mem.Allocator, json: []const u8) ![]Cve {
    const p = try std.json.parseFromSliceLeaky(Nvd, a, json, .{ .ignore_unknown_fields = true });
    var out = try a.alloc(Cve, p.vulnerabilities.len);
    for (p.vulnerabilities, 0..) |v, i| {
        var score: f32 = 0;
        for ([_][]const NvdMetric{ v.cve.metrics.cvssMetricV40, v.cve.metrics.cvssMetricV31, v.cve.metrics.cvssMetricV30 }) |ms| for (ms) |m| {
            score = @max(score, m.cvssData.baseScore);
        };
        var desc: []const u8 = "";
        for (v.cve.descriptions) |d| if (std.mem.eql(u8, d.lang, "en")) {
            desc = d.value;
        };
        out[i] = .{ .id = v.cve.id, .score = score, .desc = desc, .published = parseDate(v.cve.published) orelse 0 };
    }
    return out;
}

pub const Kev = struct { id: []const u8, name: []const u8, vendor: []const u8, product: []const u8, added: i64 };

/// CISA の KEV(実際に悪用されている脆弱性の一覧)から、since(UNIX 秒)以後に足されたものを読む
pub fn parseKev(a: std.mem.Allocator, json: []const u8, since: i64) ![]Kev {
    const K = struct { vulnerabilities: []const struct { cveID: []const u8, vendorProject: []const u8 = "", product: []const u8 = "", vulnerabilityName: []const u8 = "", dateAdded: []const u8 = "" } = &.{} };
    const p = try std.json.parseFromSliceLeaky(K, a, json, .{ .ignore_unknown_fields = true });
    var out = std.ArrayList(Kev).init(a);
    for (p.vulnerabilities) |v| {
        const t = parseDate(v.dateAdded) orelse continue;
        if (t < since) continue;
        try out.append(.{ .id = v.cveID, .name = v.vulnerabilityName, .vendor = v.vendorProject, .product = v.product, .added = t });
    }
    return out.items;
}

pub const Quote = struct { sym: []const u8, price: f32, change_pct: f32, spark: []f32 };

fn fnum(v: std.json.Value) ?f32 {
    return switch (v) {
        .float => |f| @floatCast(f),
        .integer => |n| @floatFromInt(n),
        else => null,
    };
}

/// Yahoo Finance の spark API(1 回 20 銘柄まで)の返事: 銘柄ごとの今の値・前日比(%)・その日の終値の並び
pub fn parseSpark(a: std.mem.Allocator, json: []const u8) ![]Quote {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    if (v != .object) return error.NoData;
    var out = std.ArrayList(Quote).init(a);
    var it = v.object.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.* != .object) continue;
        const o = e.value_ptr.object;
        var sp = std.ArrayList(f32).init(a);
        if (o.get("close")) |cl| if (cl == .array) for (cl.array.items) |x| if (fnum(x)) |f| try sp.append(f);
        if (sp.items.len == 0) continue;
        const price = sp.items[sp.items.len - 1];
        const prev = (if (o.get("chartPreviousClose")) |p| fnum(p) else null) orelse (if (o.get("previousClose")) |p| fnum(p) else null) orelse 0;
        try out.append(.{ .sym = e.key_ptr.*, .price = price, .change_pct = if (prev != 0) (price - prev) / prev * 100 else 0, .spark = sp.items });
    }
    return out.items;
}

/// CNN の文字だけの版(lite.cnn.com)の見出し: <li class="card--lite"> の <a href="/2026/12/18/…">見出し</a>。
/// 日付は URL から(その日の 0 時 UTC)。リンクは edition.cnn.com の絶対 URL にして link_buf に書く
pub fn cnnLite(html: []const u8, out: []Item, link_buf: []u8) usize {
    var n: usize = 0;
    var used: usize = 0;
    var p: usize = 0;
    while (n < out.len) {
        const li = std.mem.indexOfPos(u8, html, p, "class=\"card--lite\"") orelse break;
        const a = std.mem.indexOfPos(u8, html, li, "<a href=\"") orelse break;
        const q = std.mem.indexOfScalarPos(u8, html, a + 9, '"') orelse break;
        const gt = std.mem.indexOfScalarPos(u8, html, q, '>') orelse break;
        const e = std.mem.indexOfPos(u8, html, gt, "</a>") orelse break;
        p = e;
        const path = html[a + 9 .. q];
        const title = std.mem.trim(u8, html[gt + 1 .. e], " \t\r\n");
        if (path.len < 12 or path[0] != '/' or title.len == 0) continue;
        const link = std.fmt.bufPrint(link_buf[used..], "https://edition.cnn.com{s}", .{path}) catch break;
        used += link.len;
        // /2026/12/18/…
        var date: i64 = 0;
        if (path.len > 11 and path[5] == '/' and path[8] == '/') {
            var db: [10]u8 = undefined;
            @memcpy(db[0..4], path[1..5]);
            db[4] = '-';
            @memcpy(db[5..7], path[6..8]);
            db[7] = '-';
            @memcpy(db[8..10], path[9..11]);
            date = parseDate(&db) orelse 0;
        }
        out[n] = .{ .title = title, .link = link, .date = date };
        n += 1;
    }
    return n;
}

/// CNN の URL の分野(/europe/・/business/ など)→ cat。国際・経済・IT 以外(スポーツ・芸能・旅・健康・米国の地域の話など)は null
/// 記事の URL の道筋がスポーツ・芸能・暮らしのもの(全部入りの配信から除く)
pub fn offTopic(link: []const u8) bool {
    const paths = [_][]const u8{ "/sport", "/football", "/soccer", "/entertainment", "/culture/", "/lifestyle", "/travel/", "/food/", "/style/", "/arts/", "/fashion", "/well/", "/gaming/" };
    for (paths) |p| if (std.mem.indexOf(u8, link, p) != null) return true;
    return false;
}

test "off topic" {
    try std.testing.expect(offTopic("https://www.aljazeera.com/sports/2026/12/18/x"));
    try std.testing.expect(offTopic("https://www.bbc.com/sport/football/123"));
    try std.testing.expect(!offTopic("https://www.aljazeera.com/news/2026/12/18/x"));
    try std.testing.expect(!offTopic("https://www.wsj.com/tech/ai/x"));
}

pub fn cnnCat(link: []const u8) ?[]const u8 {
    const map = [_][2][]const u8{
        .{ "/business/", "market" }, .{ "/economy/", "market" },   .{ "/investing/", "market" }, .{ "/markets/", "market" },
        .{ "/tech/", "it" },         .{ "/world/", "world" },      .{ "/europe/", "world" },     .{ "/asia/", "world" },
        .{ "/china/", "world" },     .{ "/middleeast/", "world" }, .{ "/africa/", "world" },     .{ "/americas/", "world" },
        .{ "/uk/", "world" },        .{ "/india/", "world" },      .{ "/australia/", "world" },  .{ "/politics/", "world" },
    };
    for (map) |m| if (std.mem.indexOf(u8, link, m[0]) != null) return m[1];
    return null;
}

/// 見出し・本文に出てくる言語・フレームワーク・サービス・会社 → Simple Icons(CC0)の名前。
/// 先に書いたものが勝つ(「Google Chrome」は chrome より前の googlechrome)
const logos = [_][2][]const u8{
    .{ "Google Chrome", "googlechrome" }, .{ "Chrome", "googlechrome" },     .{ "Chromium", "googlechrome" },
    .{ "Azure", "microsoftazure" },       .{ "Windows", "windows" },         .{ "Microsoft", "microsoft" },
    .{ "Exchange", "microsoft" },         .{ "Office", "microsoft" },        .{ "Oracle", "oracle" },
    .{ "Java", "java" },                  .{ "OpenJDK", "java" },            .{ "Cisco", "cisco" },
    .{ "Fortinet", "fortinet" },          .{ "FortiOS", "fortinet" },        .{ "FortiGate", "fortinet" },
    .{ "Palo Alto", "paloaltonetworks" }, .{ "PAN-OS", "paloaltonetworks" }, .{ "VMware", "vmware" },
    .{ "Citrix", "citrix" },              .{ "NetScaler", "citrix" },        .{ "SAP", "sap" },
    .{ "Linux", "linux" },                .{ "Ubuntu", "ubuntu" },           .{ "Red Hat", "redhat" },
    .{ "Debian", "debian" },              .{ "Apple", "apple" },             .{ "iOS", "ios" },
    .{ "iPhone", "apple" },               .{ "macOS", "apple" },             .{ "Safari", "apple" },
    .{ "Android", "android" },            .{ "Google", "google" },           .{ "Firefox", "firefox" },
    .{ "Python", "python" },              .{ "PyPI", "python" },             .{ "Rust", "rust" },
    .{ "Golang", "go" },                  .{ "TypeScript", "typescript" },   .{ "JavaScript", "javascript" },
    .{ "npm", "npm" },                    .{ "Node.js", "nodedotjs" },       .{ "React", "react" },
    .{ "Next.js", "nextdotjs" },          .{ "PHP", "php" },                 .{ "WordPress", "wordpress" },
    .{ "Kubernetes", "kubernetes" },      .{ "Docker", "docker" },           .{ "OpenSSL", "openssl" },
    .{ "nginx", "nginx" },                .{ "Apache", "apache" },           .{ "Jenkins", "jenkins" },
    .{ "Jira", "jira" },                  .{ "Confluence", "confluence" },   .{ "Atlassian", "atlassian" },
    .{ "GitHub", "github" },              .{ "GitLab", "gitlab" },           .{ "AWS", "amazonaws" },
    .{ "Amazon", "amazonaws" },           .{ "OpenAI", "openai" },           .{ "ChatGPT", "openai" },
    .{ "NVIDIA", "nvidia" },              .{ "Nvidia", "nvidia" },           .{ "Intel", "intel" },
    .{ "AMD", "amd" },                    .{ "Samsung", "samsung" },         .{ "Meta", "meta" },
    .{ "Tesla", "tesla" },                .{ "Zig", "zig" },
};

/// 見出し・本文から 1 つ選ぶ(語の頭から一致するものだけ。Javascript の中の Java や Metal の Meta は取らない)
pub fn logo(s: []const u8) ?[]const u8 {
    for (logos) |l| {
        var p: usize = 0;
        while (std.mem.indexOfPos(u8, s, p, l[0])) |i| {
            p = i + 1;
            const before_ok = i == 0 or !std.ascii.isAlphanumeric(s[i - 1]);
            const e = i + l[0].len;
            const after_ok = e >= s.len or !std.ascii.isAlphanumeric(s[e]);
            if (before_ok and after_ok) return l[1];
        }
    }
    return null;
}

/// 戦線(DeepStateMap の GeoJSON から): 占領地域の輪郭・中を埋める点・部隊・攻撃の方向
pub const Front = struct {
    /// 輪郭: 緯度・経度の組の並び。輪ごとの点の数は ring_len
    rings: []f32,
    ring_len: []u32,
    /// 占領地域の中の点(0.2° ごと。緯度・経度の組)
    fill: []f32,
    /// 部隊: 緯度・経度・大きさ(1 大隊 … 5 軍)
    units: []f32,
    /// 攻撃の矢印: 始まり(占領側)の緯度・経度、先の緯度・経度
    arrows: []f32,
};

fn insideRing(ring: []const [2]f32, lat: f32, lon: f32) bool {
    var in = false;
    var j = ring.len - 1;
    for (ring, 0..) |p, i| {
        const q = ring[j];
        if ((p[0] > lat) != (q[0] > lat) and lon < (q[1] - p[1]) * (lat - p[0]) / (q[0] - p[0]) + p[1]) in = !in;
        j = i;
    }
    return in;
}

pub fn parseFront(a: std.mem.Allocator, json: []const u8) !Front {
    const V = std.json.Value;
    const v = try std.json.parseFromSliceLeaky(V, a, json, .{});
    const map = (if (v == .object) v.object.get("map") else null) orelse v;
    const feats = (if (map == .object) map.object.get("features") else null) orelse return error.NoData;
    var rings = std.ArrayList(f32).init(a);
    var ring_len = std.ArrayList(u32).init(a);
    var polys = std.ArrayList([]const [2]f32).init(a);
    var units = std.ArrayList(f32).init(a);
    var targets = std.ArrayList([2]f32).init(a);
    for (feats.array.items) |f| {
        if (f != .object) continue;
        const props = f.object.get("properties") orelse continue;
        const name = if (props == .object) (if (props.object.get("name")) |nv| (if (nv == .string) nv.string else "") else "") else "";
        const g = f.object.get("geometry") orelse continue;
        if (g != .object) continue;
        const ty = (g.object.get("type") orelse continue).string;
        const co = g.object.get("coordinates") orelse continue;
        if (std.mem.eql(u8, ty, "Polygon") and std.mem.indexOf(u8, name, "geoJSON.status.occupied") != null) {
            for (co.array.items, 0..) |ring, ri| {
                var pts = std.ArrayList([2]f32).init(a);
                for (ring.array.items) |pt| {
                    const lon = fnum(pt.array.items[0]) orelse continue;
                    const lat = fnum(pt.array.items[1]) orelse continue;
                    // 0.02° より近い点は飛ばす(輪郭を軽く)
                    if (pts.items.len > 0) {
                        const l = pts.items[pts.items.len - 1];
                        if (@abs(l[0] - lat) + @abs(l[1] - lon) < 0.02) continue;
                    }
                    try pts.append(.{ lat, lon });
                }
                if (pts.items.len < 4) continue;
                // 外側の輪だけ描く・埋める(穴は小さいので省く)
                if (ri == 0) try polys.append(pts.items);
                if (ri > 0) continue;
                for (pts.items) |p| try rings.appendSlice(&p);
                try ring_len.append(@intCast(pts.items.len));
            }
        } else if (std.mem.eql(u8, ty, "Point")) {
            const lon = fnum(co.array.items[0]) orelse continue;
            const lat = fnum(co.array.items[1]) orelse continue;
            const sizes = [_]struct { []const u8, f32 }{ .{ "units.army", 5 }, .{ "units.division", 4 }, .{ "units.brigade", 3 }, .{ "units.regiment", 2 }, .{ "units.battalion", 1 }, .{ "units.", 1 } };
            for (sizes) |s| if (std.mem.indexOf(u8, name, s[0]) != null) {
                try units.appendSlice(&.{ lat, lon, s[1] });
                break;
            };
            if (std.mem.indexOf(u8, name, "attack_direction") != null) try targets.append(.{ lat, lon });
        }
    }
    // 中を埋める点(地球儀に赤い点で塗る)
    var fill = std.ArrayList(f32).init(a);
    for (polys.items) |poly| {
        var lo = [2]f32{ 90, 180 };
        var hi = [2]f32{ -90, -180 };
        for (poly) |p| {
            lo = .{ @min(lo[0], p[0]), @min(lo[1], p[1]) };
            hi = .{ @max(hi[0], p[0]), @max(hi[1], p[1]) };
        }
        var lat = @ceil(lo[0] / 0.2) * 0.2;
        while (lat < hi[0]) : (lat += 0.2) {
            var lon = @ceil(lo[1] / 0.2) * 0.2;
            while (lon < hi[1]) : (lon += 0.2) if (insideRing(poly, lat, lon)) try fill.appendSlice(&.{ lat, lon });
        }
    }
    // 攻撃の方向: 一番近い占領地域の点から、その点を越えて少し先まで
    var arrows = std.ArrayList(f32).init(a);
    for (targets.items) |t| {
        var best: ?[2]f32 = null;
        var bd: f32 = 1e9;
        var k: usize = 0;
        while (k + 1 < fill.items.len) : (k += 2) {
            const d = @abs(fill.items[k] - t[0]) + @abs(fill.items[k + 1] - t[1]);
            if (d < bd) {
                bd = d;
                best = .{ fill.items[k], fill.items[k + 1] };
            }
        }
        const s = best orelse continue;
        if (bd > 3) continue;
        try arrows.appendSlice(&.{ s[0], s[1], t[0] + (t[0] - s[0]) * 0.4, t[1] + (t[1] - s[1]) * 0.4 });
    }
    return .{ .rings = rings.items, .ring_len = ring_len.items, .fill = fill.items, .units = units.items, .arrows = arrows.items };
}

/// DShield の「よく攻撃されたポート」(前日分): {"0":{"targetport":23,"records":342155},…} → ポートと件数
pub fn parsePorts(a: std.mem.Allocator, json: []const u8) ![][2]u32 {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    if (v != .object) return error.NoData;
    var out = std.ArrayList([2]u32).init(a);
    var it = v.object.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.* != .object) continue;
        const o = e.value_ptr.object;
        const port = fnum(o.get("targetport") orelse continue) orelse continue;
        const rec = fnum(o.get("records") orelse continue) orelse continue;
        try out.append(.{ @intFromFloat(port), @intFromFloat(rec) });
    }
    return out.items;
}

/// 無料の翻訳(translate.googleapis.com の gtx)の返事: [[["訳","元",…],…],…] の訳をつなげる(改行はそのまま残る)
pub fn gtxText(a: std.mem.Allocator, json: []const u8) ![]u8 {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    if (v != .array or v.array.items.len == 0 or v.array.items[0] != .array) return error.NoData;
    var out = std.ArrayList(u8).init(a);
    for (v.array.items[0].array.items) |seg| {
        if (seg != .array or seg.array.items.len == 0 or seg.array.items[0] != .string) continue;
        try out.appendSlice(seg.array.items[0].string);
    }
    return out.items;
}

/// URL のクエリに入れる形(UTF-8 はバイトごとに %XX)
pub fn pctEncode(a: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = std.ArrayList(u8).init(a);
    for (s) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '.' or ch == '_' or ch == '~') try out.append(ch) else try out.writer().print("%{X:0>2}", .{ch});
    }
    return out.items;
}

/// SNS の投稿の重要度(AI を使わないとき): 重大な語と、反応(いいね・再投稿)の多さ
pub fn postLevel(s: []const u8, likes: u32, reposts: u32) u8 {
    const big = [_][]const u8{ "announc", "Announc", "launch", "Launch", "release", "Release", "acquir", "Acquir", "breach", "outage", "Outage", "layoff", "IPO", "resign", "step down", "CEO", "open source", "open-source", "GPT", "Gemini", "Claude", "AI model", "vulnerab", "exploit", "zero-day", "発表", "公開", "買収", "障害", "退任" };
    var lv: u8 = textLevel(s);
    var kw = false;
    for (big) |w| if (std.mem.indexOf(u8, s, w) != null) {
        kw = true;
        break;
    };
    // 重大な語の無い投稿は、よほど広まったもの(反応 3 万以上)だけ
    const eng = likes + reposts * 3;
    if (kw) lv = @max(lv, @as(u8, if (eng >= 3000) 2 else 1));
    if (eng >= 30000) lv = @max(lv, 1);
    return lv;
}

/// 見出しがライブ・速報か(並べるときに先頭へ)
pub fn isLive(title: []const u8) bool {
    for ([_][]const u8{ "LIVE", "Live:", "live:", "ライブ", "速報", "BREAKING", "Breaking" }) |w| if (std.mem.indexOf(u8, title, w) != null) return true;
    return false;
}

test "rss items: CDATA, thumbnail, enclosure" {
    const xml =
        \\<rss><channel><title>x</title><item><title><![CDATA[New law]]></title>
        \\<link>https://e.com/a?x=1&amp;y=2</link><pubDate>Thu, 17 Dec 2026 23:57:19 GMT</pubDate>
        \\<media:thumbnail width="240" url="https://i/a.jpg"/></item>
        \\<item><title>Flaw</title><enclosure length="1" type="audio/mpeg" url="https://a.mp3"/><enclosure type="image/jpeg" url="https://i/b.jpg"/>
        \\<pubDate>Fri, 18 Dec 2026 13:20:08 +0900</pubDate></item></channel></rss>
    ;
    var out: [4]Item = undefined;
    try std.testing.expectEqual(@as(usize, 2), feedItems(xml, &out));
    try std.testing.expectEqualStrings("New law", out[0].title);
    try std.testing.expectEqualStrings("https://i/a.jpg", out[0].image);
    try std.testing.expectEqual(@as(i64, 1797551839), out[0].date);
    try std.testing.expectEqualStrings("https://i/b.jpg", out[1].image);
    try std.testing.expectEqual(@as(i64, 1797567608), out[1].date);
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("https://e.com/a?x=1&y=2", clean(out[0].link, &b));
}

test "atom (youtube) and rdf (jpcert)" {
    const atom =
        \\<feed><title>ch</title><entry><id>yt:video:abc</id><yt:videoId>abc123</yt:videoId><title>News &amp; more</title>
        \\<link rel="alternate" href="https://www.youtube.com/watch?v=abc123"/><published>2026-12-18T04:29:11+00:00</published>
        \\<media:group><media:thumbnail url="https://i2.ytimg.com/vi/abc123/hqdefault.jpg" width="480"/></media:group></entry></feed>
    ;
    var out: [2]Item = undefined;
    try std.testing.expectEqual(@as(usize, 1), feedItems(atom, &out));
    try std.testing.expectEqualStrings("abc123", out[0].video);
    try std.testing.expectEqualStrings("https://www.youtube.com/watch?v=abc123", out[0].link);
    try std.testing.expectEqual(@as(i64, 1797568151), out[0].date);
    const rdf = "<rdf:RDF><channel><items></items></channel><item rdf:about=\"u\"><title>注意喚起: X（CVE-2026-131524）</title><link>https://j/at.html</link><dc:date>2026-12-17T15:50+09:00</dc:date></item></rdf:RDF>";
    try std.testing.expectEqual(@as(usize, 1), feedItems(rdf, &out));
    try std.testing.expectEqual(@as(i64, 1797490200), out[0].date);
    try std.testing.expectEqualStrings("CVE-2026-131524", cveId(out[0].title).?);
    try std.testing.expectEqual(@as(u8, 2), textLevel(out[0].title));
}

test "og:image, clean, places, levels" {
    try std.testing.expectEqualStrings("https://x/a.jpg", ogImage("<head><meta content=\"x\" name=\"d\"><meta content=\"https://x/a.jpg\" property=\"og:image\"/>").?);
    try std.testing.expect(ogImage("<p>og:image</p>") == null);
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("a < b é", clean("<p>a &lt;\n b</p> &#233;", &b));
    try std.testing.expectEqual(@as(f32, 50.45), locate("ウクライナとロシアが協議").?.lat);
    try std.testing.expect(locate("BUS lines reopen") == null);
    try std.testing.expectEqual(@as(f32, -77.04), locate("US Congress overrides veto").?.lon);
    try std.testing.expect(locate("タイトルとタイミング") == null);
    try std.testing.expectEqual(@as(u8, 3), cvssLevel(9.8));
    try std.testing.expectEqual(@as(u8, 3), textLevel("【速報】東北で地震"));
    try std.testing.expectEqual(@as(u8, 0), textLevel("新しいスマホが発売"));
    try std.testing.expectEqual(@as(u8, 2), moveLevel(-1.6));
}

test "nvd, kev, chart" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const nvd =
        \\{"vulnerabilities":[{"cve":{"id":"CVE-2026-1","published":"2026-12-17T00:18:33.877","descriptions":[{"lang":"es","value":"x"},{"lang":"en","value":"Heap overflow"}],
        \\"metrics":{"cvssMetricV31":[{"source":"a","cvssData":{"baseScore":7.5}},{"cvssData":{"baseScore":9.8}}]}}}]}
    ;
    const cs = try parseNvd(a, nvd);
    try std.testing.expectEqual(@as(f32, 9.8), cs[0].score);
    try std.testing.expectEqualStrings("Heap overflow", cs[0].desc);
    const kev =
        \\{"title":"t","vulnerabilities":[{"cveID":"CVE-1","vendorProject":"V","product":"P","vulnerabilityName":"N","dateAdded":"2026-12-17"},{"cveID":"CVE-0","dateAdded":"2020-01-01"}]}
    ;
    const ks = try parseKev(a, kev, 1797000000);
    try std.testing.expectEqual(@as(usize, 1), ks.len);
    try std.testing.expectEqualStrings("CVE-1", ks[0].id);
    const sp =
        \\{"AAPL":{"timestamp":[1,2,3,4],"close":[100,null,105,110],"chartPreviousClose":100},"X":{"close":[]}}
    ;
    const qs = try parseSpark(a, sp);
    try std.testing.expectEqual(@as(usize, 1), qs.len);
    try std.testing.expectEqualStrings("AAPL", qs[0].sym);
    try std.testing.expectEqual(@as(f32, 10), qs[0].change_pct);
    try std.testing.expectEqual(@as(usize, 3), qs[0].spark.len);
    const ports = try parsePorts(a, "{\"0\":{\"rank\":1,\"targetport\":23,\"records\":342155},\"1\":{\"targetport\":22,\"records\":278232}}");
    try std.testing.expectEqual(@as(usize, 2), ports.len);
    try std.testing.expectEqual(@as(u32, 23), ports[0][0]);
}

test "gtx, pct, post level" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const js =
        \\[[["一行目。\n","Line one.\n",null],["二行目。","Line two.",null]],null,"en"]
    ;
    try std.testing.expectEqualStrings("一行目。\n二行目。", try gtxText(a, js));
    try std.testing.expectEqualStrings("a%20b%E3%81%82", try pctEncode(a, "a b\xe3\x81\x82"));
    try std.testing.expectEqual(@as(u8, 0), postLevel("lunch was nice", 10, 0));
    try std.testing.expectEqual(@as(u8, 0), postLevel("this tote, modeled here by a cat", 4000, 300));
    try std.testing.expectEqual(@as(u8, 2), postLevel("We are announcing a new model today", 5000, 800));
}

test "cnn lite" {
    const html =
        \\<ul><li class="card--lite">
        \\    <a href="/2026/12/18/business/fed-rates">
        \\        Fed &amp; markets
        \\    </a>
        \\</li><li class="card--lite"><a href="/2026/12/17/europe/x">Europe story</a></li></ul>
    ;
    var out: [4]Item = undefined;
    var lb: [256]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 2), cnnLite(html, &out, &lb));
    try std.testing.expectEqualStrings("https://edition.cnn.com/2026/12/18/business/fed-rates", out[0].link);
    try std.testing.expectEqualStrings("Fed &amp; markets", out[0].title);
    try std.testing.expectEqual(@as(i64, 1797552000), out[0].date);
    try std.testing.expectEqualStrings("market", cnnCat(out[0].link).?);
    try std.testing.expectEqualStrings("world", cnnCat(out[1].link).?);
    try std.testing.expect(cnnCat("https://edition.cnn.com/2026/12/17/sport/x") == null);
    try std.testing.expectEqualStrings("googlechrome", logo("Google patches Chrome zero-day").?);
    try std.testing.expectEqualStrings("javascript", logo("Malicious JavaScript in npm").?);
    try std.testing.expect(logo("Metal prices") == null);
    try std.testing.expectEqualStrings("oracle", logo("Oracle Critical Patch Update").?);
    try std.testing.expect(isLive("LIVE: rescuers race"));
    try std.testing.expect(!isLive("A quiet day"));
}

test "deepstate front" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // 1°×1° の占領地域・その中の部隊・外の攻撃の方向
    const js =
        \\{"id":1,"map":{"type":"FeatureCollection","features":[
        \\{"type":"Feature","properties":{"name":"Окуповано /// Occupied /// geoJSON.status.occupied"},"geometry":{"type":"Polygon","coordinates":[[[37,48,0],[38,48,0],[38,49,0],[37,49,0],[37,48,0]]]}},
        \\{"type":"Feature","properties":{"name":"x /// geoJSON.units.brigade.1"},"geometry":{"type":"Point","coordinates":[37.5,48.5,0]}},
        \\{"type":"Feature","properties":{"name":"Direction of attack /// geoJSON.status.attack_direction"},"geometry":{"type":"Point","coordinates":[38.3,48.5,0]}},
        \\{"type":"Feature","properties":{"name":"Liberated /// geoJSON.status.dismissed"},"geometry":{"type":"Polygon","coordinates":[[[30,50,0],[31,50,0],[31,51,0],[30,50,0]]]}}]}}
    ;
    const f = try parseFront(arena.allocator(), js);
    try std.testing.expectEqual(@as(usize, 1), f.ring_len.len);
    try std.testing.expectEqual(@as(u32, 5), f.ring_len[0]);
    try std.testing.expect(f.fill.len >= 2 * 16);
    try std.testing.expectEqualSlices(f32, &.{ 48.5, 37.5, 3 }, f.units);
    try std.testing.expectEqual(@as(usize, 4), f.arrows.len);
    // 矢印は占領地域の中から外へ
    try std.testing.expect(f.arrows[1] < 38 and f.arrows[3] > 38.3);
}
