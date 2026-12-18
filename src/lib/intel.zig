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

pub const Quote = struct { price: f32, change_pct: f32, spark: []f32 };

/// Yahoo Finance の chart API(v8)の返事: 今の値・前日比(%)・その日の終値の並び(null は除く)
pub fn parseChart(a: std.mem.Allocator, json: []const u8) !Quote {
    const C = struct { chart: struct { result: ?[]const struct {
        meta: struct { regularMarketPrice: f32 = 0, chartPreviousClose: f32 = 0, previousClose: f32 = 0 },
        indicators: struct { quote: []const struct { close: []const ?f32 = &.{} } = &.{} } = .{},
    } = null } };
    const p = try std.json.parseFromSliceLeaky(C, a, json, .{ .ignore_unknown_fields = true });
    const r = (p.chart.result orelse return error.NoData);
    if (r.len == 0) return error.NoData;
    const m = r[0].meta;
    const prev = if (m.chartPreviousClose != 0) m.chartPreviousClose else m.previousClose;
    var sp = std.ArrayList(f32).init(a);
    if (r[0].indicators.quote.len > 0) for (r[0].indicators.quote[0].close) |v| if (v) |x| try sp.append(x);
    return .{ .price = m.regularMarketPrice, .change_pct = if (prev != 0) (m.regularMarketPrice - prev) / prev * 100 else 0, .spark = sp.items };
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
    const ch =
        \\{"chart":{"result":[{"meta":{"regularMarketPrice":110,"chartPreviousClose":100},"indicators":{"quote":[{"close":[100,null,105,110]}]}}]}}
    ;
    const q = try parseChart(a, ch);
    try std.testing.expectEqual(@as(f32, 10), q.change_pct);
    try std.testing.expectEqual(@as(usize, 3), q.spark.len);
}
