//! ニュースの見出しから、全国の火災・事故・事件の「種類・市区町村・時刻」だけを取り出す(「日本」の地図用)。
//! 見出しの文・人の名前・番地は外へ出さない。性犯罪と自殺、予防の呼びかけ、裁判や昔の話は捨てる。
//! 場所が 1 つに決まらないもの(同じ名前の市など)は出さない。
const std = @import("std");
const cd = @import("citydata.zig");

/// 市区町村。code は気象庁の 7 桁の番号(頭の 2 桁が都道府県)
pub const Muni = struct { code: u32, name: []const u8, x: f32, z: f32 };
/// 1 件。n = 同じ出来事とみなした見出しの数、t = そのうち最初のものの時刻
pub const Incident = struct { kind: cd.Kind, code: u32, pref: []const u8, name: []const u8, x: f32, z: f32, t: i64, n: u16 = 1 };
/// 画面へ送る 1 行。t = 集めた時刻
pub const Incidents = struct { k: []const u8 = "inc", t: i64 = 0, c: []const Incident = &.{} };

const prefs = [47][]const u8{ "北海道", "青森県", "岩手県", "宮城県", "秋田県", "山形県", "福島県", "茨城県", "栃木県", "群馬県", "埼玉県", "千葉県", "東京都", "神奈川県", "新潟県", "富山県", "石川県", "福井県", "山梨県", "長野県", "岐阜県", "静岡県", "愛知県", "三重県", "滋賀県", "京都府", "大阪府", "兵庫県", "奈良県", "和歌山県", "鳥取県", "島根県", "岡山県", "広島県", "山口県", "徳島県", "香川県", "愛媛県", "高知県", "福岡県", "佐賀県", "長崎県", "熊本県", "大分県", "宮崎県", "鹿児島県", "沖縄県" };

pub fn prefName(code: u32) []const u8 {
    const p = code / 100000;
    return if (p >= 1 and p <= 47) prefs[p - 1] else "";
}
/// 「北海道」のほかは、県・府・都を取った形
fn short(p: usize) []const u8 {
    return if (p == 0) prefs[0] else prefs[p][0 .. prefs[p].len - 3];
}

/// 出してはいけないもの(性犯罪・自殺・虐待)
const never = [_][]const u8{ "わいせつ", "性的", "性暴力", "性加害", "性被害", "性犯罪", "性交", "強姦", "盗撮", "痴漢", "児童", "買春", "売春", "風俗", "下着", "露出", "のぞき", "体液", "淫", "裸", "セクハラ", "自殺", "自死", "自ら命", "心中", "飛び降り", "身を投げ", "首をつ", "遺書", "転落", "虐待" };
/// 今起きた出来事ではないもの
const stale = [_][]const u8{ "予防", "訓練", "警戒", "注意報", "公判", "判決", "裁判", "被告", "地裁", "高裁", "最高裁", "起訴", "控訴", "有罪", "無罪", "対策", "協定", "啓発", "保険", "年前", "年ぶり", "から1年", "から１年", "周年", "追悼", "慰霊", "復旧", "復興", "再建", "呼びかけ", "注意を", "動画", "統計", "件数", "最多", "講習", "講座", "表彰", "感謝状", "募集", "条例", "計画", "再発防止", "発令", "点検", "検証", "教訓", "振り返", "10大", "十大", "ランキング", "映画", "ドラマ", "小説", "アニメ", "ゲーム", "選手", "試合", "禁煙", "喫煙", "武力", "求刑", "訴訟", "和解", "非火災", "誤報", "報告書", "調査委", "過去記事", "防止", "多発", "まもなく", "昨年", "去年", "前年", "舞台裏", "共通点", "不審電話", "見舞", "支援", "寄付", "人気爆発", "爆発的" };

fn has(s: []const u8, words: []const []const u8) bool {
    for (words) |w| if (std.mem.indexOf(u8, s, w) != null) return true;
    return false;
}

/// 地図に出してよい出来事なら、その種類
pub fn kindOf(title: []const u8) ?cd.Kind {
    if (has(title, &never) or has(title, &stale)) return null;
    return cd.classify(title);
}

/// 気象庁の区分は大きな市を分けている(「仙台市東部」「神戸市須磨区」)ので、市区町村の名前だけにする
pub fn trimName(s: []const u8) []const u8 {
    const ends = [_][]const u8{ "市", "区", "町", "村" };
    for (ends) |e| if (std.mem.endsWith(u8, s, e) and !std.mem.eql(u8, e, "区")) return s;
    for (ends) |e| if (std.mem.indexOfPos(u8, s, @min(3, s.len), e)) |k| return s[0 .. k + 3];
    return s;
}

/// 見出しに出てくる都道府県(ビットの並び)
fn prefsIn(s: []const u8) u64 {
    var m: u64 = 0;
    for (0..47) |p| {
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, s, at, short(p))) |i| : (at = i + 3) {
            // 「東京都」の中の「京都」は京都ではない
            if (p == 25 and i >= 3 and std.mem.eql(u8, s[i - 3 .. i], "東")) continue;
            m |= @as(u64, 1) << @intCast(p);
            break;
        }
    }
    return m;
}

/// 地名の始まりとして読める所か: 前が文の頭・漢字以外・都道府県名・「県」「都」「府」「郡」
fn starts(s: []const u8, i: usize) bool {
    if (i < 3) return true;
    const prev = s[i - 3 .. i];
    if ((prev[0] & 0xf0) != 0xe0) return true;
    const cp = std.unicode.utf8Decode3(prev) catch return true;
    if (cp < 0x3400 or cp > 0x9fff) return true;
    for ([_][]const u8{ "県", "都", "府", "郡" }) |e| if (std.mem.eql(u8, prev, e)) return true;
    for (0..47) |p| if (std.mem.endsWith(u8, s[0..i], short(p))) return true;
    return false;
}

/// 「大阪・港区」のように、市を略して書く大きな市
const big = [_][]const u8{ "札幌", "仙台", "さいたま", "千葉", "横浜", "川崎", "相模原", "新潟", "静岡", "浜松", "名古屋", "京都", "大阪", "堺", "神戸", "岡山", "広島", "北九州", "福岡", "熊本" };

/// 見出しの市区町村。1 つに決まらなければ null
pub fn place(title: []const u8, munis: []const Muni) ?usize {
    const in = prefsIn(title);
    for (big) |b| {
        const i = std.mem.indexOf(u8, title, b) orelse continue;
        const r = title[i + b.len ..];
        if (!std.mem.startsWith(u8, r, "・")) continue;
        const e = std.mem.indexOf(u8, r, "区") orelse continue;
        // 区の名前は 5 文字まで(さいたま・見沼区、横浜・保土ケ谷区)
        if (e > 3 + 5 * 3) continue;
        for (munis, 0..) |m, k| if (m.name.len == b.len + 3 and std.mem.startsWith(u8, m.name, b) and std.mem.endsWith(u8, m.name, "市")) return k;
    }
    // 市と区を先に、町と村は後で(「高岡市朝日町」の朝日町は、富山県朝日町ではない)
    for ([_]bool{ true, false }) |city| {
        var at: usize = title.len;
        var len: usize = 0;
        for (munis) |m| {
            if ((std.mem.endsWith(u8, m.name, "市") or std.mem.endsWith(u8, m.name, "区")) != city) continue;
            var from: usize = 0;
            while (std.mem.indexOfPos(u8, title, from, m.name)) |i| : (from = i + 3) {
                if (!starts(title, i)) continue;
                if (i < at or (i == at and m.name.len > len)) {
                    at = i;
                    len = m.name.len;
                }
                break;
            }
        }
        if (len == 0) continue;
        const name = title[at .. at + len];
        var hit: ?usize = null;
        var n: usize = 0;
        for (munis, 0..) |m, k| if (std.mem.eql(u8, m.name, name)) {
            const same = in >> @intCast(m.code / 100000 - 1) & 1 != 0;
            // 東京のこの 3 つの区は、ほかの大きな市にもある
            const shared = m.code / 100000 == 13 and has(name, &.{ "港区", "中央区", "北区" });
            if (shared and !same) continue;
            if (same) return k;
            hit = k;
            n += 1;
        };
        return if (n == 1) hit else null;
    }
    // 「市」を付けずに書いても、ほかと紛れない大きな市(県と同じ名前の市は、県のことかもしれないので使わない)
    for ([_][]const u8{ "札幌", "仙台", "横浜", "名古屋", "神戸", "北九州" }) |b| {
        const i = std.mem.indexOf(u8, title, b) orelse continue;
        if (!starts(title, i)) continue;
        for (munis, 0..) |m, k| if (m.name.len == b.len + 3 and std.mem.startsWith(u8, m.name, b) and std.mem.endsWith(u8, m.name, "市")) return k;
    }
    return null;
}

/// 新しい順。同じ市区町村・同じ種類で、1 日以内のものは 1 件にまとめる
pub fn collect(a: std.mem.Allocator, news: []const cd.News, munis: []const Muni, since: i64, max: usize) ![]Incident {
    var out = std.ArrayList(Incident).init(a);
    for (news) |w| {
        if (w.t < since) continue;
        const kind = kindOf(w.title) orelse continue;
        const m = munis[place(w.title, munis) orelse continue];
        for (out.items) |*o| {
            if (o.code != m.code or o.kind != kind or @abs(o.t - w.t) > 86400) continue;
            o.t = @min(o.t, w.t);
            o.n +|= 1;
            break;
        } else try out.append(.{ .kind = kind, .code = m.code, .pref = prefName(m.code), .name = m.name, .x = m.x, .z = m.z, .t = w.t });
    }
    std.mem.sort(Incident, out.items, {}, struct {
        fn lt(_: void, x: Incident, y: Incident) bool {
            return x.t > y.t;
        }
    }.lt);
    return out.items[0..@min(out.items.len, max)];
}

const T = std.testing;
const sample = [_]Muni{
    .{ .code = 1310300, .name = "港区", .x = 0, .z = 0 },       .{ .code = 1310400, .name = "新宿区", .x = 0, .z = 0 },
    .{ .code = 2710000, .name = "大阪市", .x = 0, .z = 0 },    .{ .code = 1320600, .name = "府中市", .x = 0, .z = 0 },
    .{ .code = 3420800, .name = "府中市", .x = 0, .z = 0 },    .{ .code = 920400, .name = "佐野市", .x = 0, .z = 0 },
    .{ .code = 2721300, .name = "泉佐野市", .x = 0, .z = 0 }, .{ .code = 1634300, .name = "朝日町", .x = 0, .z = 0 },
    .{ .code = 1620200, .name = "高岡市", .x = 0, .z = 0 },    .{ .code = 2420100, .name = "津市", .x = 0, .z = 0 },
    .{ .code = 2520100, .name = "大津市", .x = 0, .z = 0 },    .{ .code = 1120300, .name = "川口市", .x = 0, .z = 0 },
    .{ .code = 2010000, .name = "御代田町", .x = 0, .z = 0 },
};

fn codeOf(title: []const u8) u32 {
    return if (place(title, &sample)) |i| sample[i].code else 0;
}

test "見出しの地名: 同じ名前・含まれる名前・略した書き方" {
    try T.expectEqual(@as(u32, 2710000), codeOf("大阪・港区の共同住宅で火事"));
    try T.expectEqual(@as(u32, 1310300), codeOf("東京・港区のビルで火事"));
    try T.expectEqual(@as(u32, 0), codeOf("港区のビルで火事"));
    try T.expectEqual(@as(u32, 0), codeOf("名古屋市港区の倉庫で火事"));
    try T.expectEqual(@as(u32, 1310400), codeOf("新宿区の路上で衝突事故"));
    try T.expectEqual(@as(u32, 0), codeOf("府中市で住宅火災"));
    try T.expectEqual(@as(u32, 1320600), codeOf("東京都府中市で住宅火災"));
    try T.expectEqual(@as(u32, 3420800), codeOf("広島・府中市で住宅火災"));
    try T.expectEqual(@as(u32, 2721300), codeOf("大阪府泉佐野市で事故"));
    try T.expectEqual(@as(u32, 1620200), codeOf("高岡市朝日町で住宅火災"));
    try T.expectEqual(@as(u32, 1634300), codeOf("富山・朝日町で住宅火災"));
    try T.expectEqual(@as(u32, 2520100), codeOf("滋賀・大津市で衝突事故"));
    try T.expectEqual(@as(u32, 0), codeOf("焼津市で衝突事故"));
    try T.expectEqual(@as(u32, 1120300), codeOf("埼玉県川口市で住宅火災"));
    try T.expectEqual(@as(u32, 2010000), codeOf("「ストーブから出火か」御代田町で住宅火災"));
    try T.expectEqual(@as(u32, 0), codeOf("高速道路でトラックが炎上"));
}

test "区分の名前から市区町村の名前へ" {
    for ([_][2][]const u8{ .{ "仙台市東部", "仙台市" }, .{ "佐世保市（宇久地域を除く）", "佐世保市" }, .{ "天栄村湯本", "天栄村" }, .{ "日高川町川辺", "日高川町" }, .{ "神戸市須磨区", "神戸市" }, .{ "港区", "港区" }, .{ "四日市市", "四日市市" }, .{ "大町市", "大町市" } }) |x| try T.expectEqualStrings(x[1], trimName(x[0]));
}

test "見出しの種類: 出してはいけないもの、今の出来事でないもの" {
    try T.expectEqual(cd.Kind.fire, kindOf("川口市で住宅火災").?);
    try T.expectEqual(cd.Kind.accident, kindOf("川口市で車 3 台が衝突").?);
    try T.expectEqual(cd.Kind.crime, kindOf("川口市の強盗事件で男を逮捕").?);
    for ([_][]const u8{ "川口市で盗撮の疑い 男を逮捕", "不同意わいせつ容疑で逮捕 川口市", "川口市のビルから転落 事故か", "川口市で住宅火災 無理心中か", "川口市 年末の火災予防を", "川口市の強盗事件 初公判で被告が認める", "川口市の火災から1年", "川口市 飲食店を禁煙に" }) |s| try T.expect(kindOf(s) == null);
}

test "同じ出来事は 1 件に、古いものは捨てる" {
    var ar = std.heap.ArenaAllocator.init(T.allocator);
    defer ar.deinit();
    const n = [_]cd.News{
        .{ .title = "埼玉県川口市で住宅火災", .url = "", .src = "", .t = 200_000 },
        .{ .title = "川口市で火事 1棟全焼", .url = "", .src = "", .t = 190_000 },
        .{ .title = "川口市で車が衝突", .url = "", .src = "", .t = 210_000 },
        .{ .title = "大津市で住宅火災", .url = "", .src = "", .t = 10 },
    };
    const c = try collect(ar.allocator(), &n, &sample, 100_000, 10);
    try T.expectEqual(@as(usize, 2), c.len);
    try T.expectEqual(cd.Kind.accident, c[0].kind);
    try T.expectEqual(@as(i64, 190_000), c[1].t);
    try T.expectEqual(@as(u16, 2), c[1].n);
    try T.expectEqualStrings("埼玉県", c[1].pref);
}
