// メールの文字を読む・作る(MIME)。画面にも通信にも依存しない。
//
// 読む: 件名(=?UTF-8?B?…?=)・添付の名前・base64 / quoted-printable・文字コード・日付・HTML から文字だけ。
// HTML は表示しない。文字とリンクの行き先だけを取り出し、画像・スクリプト・見た目の指定・隠した文字は捨てる
// (画像を読みに行くと、開いたことが送り主に伝わるため)。
const std = @import("std");

const A = std.mem.Allocator;

/// UTF-8 以外の文字コードを UTF-8 にする(OS のもの。使う側が入れる)。読めなければ null
pub var convert: ?*const fn (a: A, charset: []const u8, s: []const u8) ?[]u8 = null;

// ---------------- 文字 ----------------

/// 表示してよい文字だけにする: 壊れた並びは U+FFFD、制御文字と、並びを逆にして見た目を偽る文字は捨てる
pub fn clean(a: A, s: []const u8, lines: bool) ![]const u8 {
    var o = try std.ArrayList(u8).initCapacity(a, s.len);
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 0;
        const cp: u21 = if (n == 0 or i + n > s.len) 0xFFFD else std.unicode.utf8Decode(s[i..][0..n]) catch 0xFFFD;
        const step: usize = if (cp == 0xFFFD) 1 else n;
        defer i += step;
        switch (cp) {
            '\n' => try o.append(if (lines) '\n' else ' '),
            '\t', 0xA0 => try o.append(' '),
            0...8, 0xB...0x1F, 0x7F...0x9F, 0xAD, 0x200B...0x200F, 0x202A...0x202E, 0x2060...0x206F, 0xFEFF, 0xE0000...0xE007F => {},
            0xFFFD => try o.appendSlice("\u{FFFD}"),
            else => try o.appendSlice(s[i..][0..n]),
        }
    }
    return o.items;
}

/// 文字コードをそろえて、表示してよい文字だけにする
pub fn decode(a: A, charset: []const u8, s: []const u8, lines: bool) ![]const u8 {
    const eq = std.ascii.eqlIgnoreCase;
    if (charset.len == 0 or eq(charset, "utf-8") or eq(charset, "utf8") or eq(charset, "us-ascii")) {
        // 名乗らない・ASCII と言いながら日本語の入っているものは、UTF-8 として読めなければ JIS か Shift_JIS とみなす
        const jis = std.mem.indexOf(u8, s, "\x1b$") != null;
        if (!jis and (std.unicode.utf8ValidateSlice(s) or eq(charset, "utf-8"))) return clean(a, s, lines);
        if (convert) |f| if (f(a, if (jis) "ISO-2022-JP" else "SHIFT_JIS", s)) |u| return clean(a, u, lines);
        return clean(a, s, lines);
    }
    if (convert) |f| if (f(a, charset, s)) |u| return clean(a, u, lines);
    return clean(a, s, lines);
}

/// 改行や余計な文字が混ざっていても読む。壊れていたら、読めた所まで
pub fn base64(a: A, s: []const u8) ![]u8 {
    var o = try std.ArrayList(u8).initCapacity(a, s.len / 4 * 3 + 3);
    var acc: u32 = 0;
    var n: u5 = 0;
    for (s) |ch| {
        const v: u32 = switch (ch) {
            'A'...'Z' => ch - 'A',
            'a'...'z' => ch - 'a' + 26,
            '0'...'9' => ch - '0' + 52,
            '+' => 62,
            '/' => 63,
            '=' => break,
            else => continue,
        };
        acc = (acc << 6 | v) & 0xFFFFFF;
        n += 6;
        if (n >= 8) {
            n -= 8;
            o.appendAssumeCapacity(@truncate(acc >> n));
        }
    }
    return o.items;
}

fn hex(s: []const u8) ?u8 {
    return if (s.len < 2) null else std.fmt.parseInt(u8, s[0..2], 16) catch null;
}

/// q = 件名の中の書き方(_ は空白)
pub fn quotedPrintable(a: A, s: []const u8, q: bool) ![]u8 {
    var o = try std.ArrayList(u8).initCapacity(a, s.len);
    var i: usize = 0;
    while (i < s.len) : (i += 1) switch (s[i]) {
        '=' => if (hex(s[i + 1 ..])) |b| {
            o.appendAssumeCapacity(b);
            i += 2;
        } else if (!q) {
            // 行の終わりの = は、続きの印
            const e = std.mem.indexOfNonePos(u8, s, i + 1, " \t\r") orelse s.len;
            if (e < s.len and s[e] == '\n') i = e else o.appendAssumeCapacity('=');
        } else o.appendAssumeCapacity('='),
        '_' => o.appendAssumeCapacity(if (q) ' ' else '_'),
        else => o.appendAssumeCapacity(s[i]),
    };
    return o.items;
}

/// 届いた形(Content-Transfer-Encoding)をほどく
pub fn unpack(a: A, enc: []const u8, s: []const u8) ![]const u8 {
    if (std.ascii.eqlIgnoreCase(enc, "base64")) return base64(a, s);
    if (std.ascii.eqlIgnoreCase(enc, "quoted-printable")) return quotedPrintable(a, s, false);
    return s;
}

const Word = struct { charset: []const u8, bytes: []const u8, end: usize };
fn word(a: A, s: []const u8, i: usize) !?Word {
    if (!std.mem.startsWith(u8, s[i..], "=?")) return null;
    const q1 = std.mem.indexOfScalarPos(u8, s, i + 2, '?') orelse return null;
    if (q1 + 2 >= s.len or s[q1 + 2] != '?') return null;
    const e = std.mem.indexOfPos(u8, s, q1 + 3, "?=") orelse return null;
    const body = s[q1 + 3 .. e];
    const bytes = switch (s[q1 + 1]) {
        'B', 'b' => try base64(a, body),
        'Q', 'q' => try quotedPrintable(a, body, true),
        else => return null,
    };
    const cs = s[i + 2 .. q1];
    return .{ .charset = cs[0 .. std.mem.indexOfScalar(u8, cs, '*') orelse cs.len], .bytes = bytes, .end = e + 2 };
}

/// 件名・名前(=?文字コード?B?…?= の並び)を読める文字に
pub fn header(a: A, s: []const u8) ![]const u8 {
    var o = std.ArrayList(u8).init(a);
    var i: usize = 0;
    var done: usize = 0;
    while (i < s.len) {
        const w0 = try word(a, s, i) orelse {
            i += 1;
            continue;
        };
        try o.appendSlice(try decode(a, "", s[done..i], false));
        // 空白だけで続く同じ文字コードのものは、つないでから読む(文字の途中で切る送り主がいる)
        var bytes = std.ArrayList(u8).init(a);
        try bytes.appendSlice(w0.bytes);
        var end = w0.end;
        while (std.mem.indexOfNonePos(u8, s, end, " \t\r\n")) |n| {
            const w = try word(a, s, n) orelse break;
            if (!std.ascii.eqlIgnoreCase(w.charset, w0.charset)) {
                end = n;
                break;
            }
            try bytes.appendSlice(w.bytes);
            end = w.end;
        }
        try o.appendSlice(try decode(a, w0.charset, bytes.items, false));
        i = end;
        done = end;
    }
    try o.appendSlice(try decode(a, "", s[done..], false));
    return std.mem.trim(u8, o.items, " ");
}

/// 名前 = 値の並びから name を取る。name*=utf-8''%E3… と、name*0*… に分かれたもの(RFC 2231)も読む
pub fn param(a: A, list: []const [2][]const u8, name: []const u8) ![]const u8 {
    for (list) |p| if (std.ascii.eqlIgnoreCase(p[0], name)) return header(a, p[1]);
    var cs: []const u8 = "";
    var bytes = std.ArrayList(u8).init(a);
    var n: usize = 0;
    while (n < 100) : (n += 1) {
        const hit = for (list) |p| {
            if (p[0].len <= name.len or p[0][name.len] != '*' or !std.ascii.eqlIgnoreCase(p[0][0..name.len], name)) continue;
            const k = std.mem.trimRight(u8, p[0][name.len + 1 ..], "*");
            if (k.len == 0 and n == 0 or (std.fmt.parseInt(usize, k, 10) catch 999) == n) break p;
        } else break;
        var v = hit[1];
        if (hit[0][hit[0].len - 1] != '*') {
            try bytes.appendSlice(v);
            continue;
        }
        if (n == 0) if (std.mem.indexOfScalar(u8, v, '\'')) |q| if (std.mem.indexOfScalarPos(u8, v, q + 1, '\'')) |q2| {
            cs = v[0..q];
            v = v[q2 + 1 ..];
        };
        var i: usize = 0;
        while (i < v.len) : (i += 1) if (v[i] == '%') if (hex(v[i + 1 ..])) |b| {
            try bytes.append(b);
            i += 2;
            continue;
        } else try bytes.append('%') else try bytes.append(v[i]);
    }
    return decode(a, cs, bytes.items, false);
}

/// "Fri, 25 Dec 2026 09:30:05 +0900" → 世界時の秒
pub fn date(s: []const u8) ?i64 {
    var it = std.mem.tokenizeAny(u8, s, " ,\t\r\n");
    var tok = it.next() orelse return null;
    if (tok.len > 0 and std.ascii.isAlphabetic(tok[0])) tok = it.next() orelse return null;
    const d = std.fmt.parseInt(i64, tok, 10) catch return null;
    const mo = it.next() orelse return null;
    if (mo.len < 3) return null;
    const m = 1 + @divFloor(std.ascii.indexOfIgnoreCase("janfebmaraprmayjunjulaugsepoctnovdec", mo[0..3]) orelse return null, 3);
    var y = std.fmt.parseInt(i64, it.next() orelse return null, 10) catch return null;
    if (y < 100) y += if (y < 70) 2000 else 1900;
    if (d < 1 or d > 31 or y < 1900 or y > 9999) return null;
    var hm = std.mem.splitScalar(u8, it.next() orelse "0:0", ':');
    var sec: i64 = 0;
    for ([_]i64{ 3600, 60, 1 }) |k| sec += k * std.math.clamp(std.fmt.parseInt(i64, hm.next() orelse "0", 10) catch return null, 0, 60);
    const z = it.next() orelse "+0000";
    if (z.len == 5 and (z[0] == '+' or z[0] == '-')) {
        const v = std.fmt.parseInt(i64, z[1..], 10) catch 0;
        const off = @divFloor(v, 100) * 3600 + @mod(v, 100) * 60;
        sec -= if (z[0] == '-') -off else off;
    }
    return @import("ical.zig").daysFromCivil(y, @intCast(m), @intCast(d)) * 86400 + sec;
}

// ---------------- 本文 ----------------

/// 読める形にした本文。links は text の中の範囲(バイト)と行き先
pub const Link = struct { from: u32, to: u32, url: []const u8 };
pub const Doc = struct { text: []const u8, links: []const Link };

/// 開いてよい行き先か(web とメールだけ。空白や制御文字は不可)
pub fn openable(url: []const u8) bool {
    const p = for ([_][]const u8{ "https://", "http://", "mailto:" }) |x| {
        if (std.ascii.startsWithIgnoreCase(url, x)) break x.len;
    } else return false;
    if (url.len == p or url.len > 4000) return false;
    for (url) |ch| if (ch <= 0x20 or ch == 0x7f or ch == '"' or ch == '<' or ch == '>' or ch == '\\' or ch == '`') return false;
    return true;
}

/// 行き先のサーバーの名前(https://name:pw@host:port/… の host)
pub fn host(url: []const u8) []const u8 {
    if (std.ascii.startsWithIgnoreCase(url, "mailto:")) return url[7 .. std.mem.indexOfScalar(u8, url, '?') orelse url.len];
    const s = (std.mem.indexOf(u8, url, "://") orelse return "") + 3;
    const e = std.mem.indexOfAnyPos(u8, url, s, "/?#") orelse url.len;
    const h = url[(if (std.mem.lastIndexOfScalar(u8, url[s..e], '@')) |x| s + x + 1 else s)..e];
    return h[0 .. std.mem.lastIndexOfScalar(u8, h, ':') orelse h.len];
}

/// 見えている文字が別のサーバーの URL になっている(偽のリンクによくある形)
pub fn disguised(shown: []const u8, url: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, shown, " \n");
    while (it.next()) |w0| {
        const w = std.mem.trim(u8, w0, "<>()[]「」『』、。,;");
        const h = if (std.mem.indexOf(u8, w, "://") != null) host(w) else if (std.ascii.startsWithIgnoreCase(w, "www.")) w[0 .. std.mem.indexOfAny(u8, w, "/?#:") orelse w.len] else continue;
        if (h.len == 0) continue;
        const bare = if (std.ascii.startsWithIgnoreCase(h, "www.")) h[4..] else h;
        const to = host(url);
        const real = if (std.ascii.startsWithIgnoreCase(to, "www.")) to[4..] else to;
        if (!std.ascii.eqlIgnoreCase(bare, real)) return true;
    }
    return false;
}

/// 文字だけの本文: 行の終わりをそろえ、URL をリンクにする
pub fn plain(a: A, s: []const u8) !Doc {
    var o = Out{ .text = std.ArrayList(u8).init(a), .links = std.ArrayList(Link).init(a) };
    try o.text.appendSlice(std.mem.trimRight(u8, s, " \n"));
    try o.autolink(0);
    return .{ .text = o.text.items, .links = o.links.items };
}

const Out = struct {
    text: std.ArrayList(u8),
    links: std.ArrayList(Link),

    fn autolink(o: *Out, from: usize) !void {
        var i = from;
        while (std.mem.indexOfPos(u8, o.text.items, i, "http")) |p| {
            const s = o.text.items;
            var e = p;
            while (e < s.len and s[e] > 0x20 and s[e] < 0x7f and std.mem.indexOfScalar(u8, "\"<>\\`", s[e]) == null) e += 1;
            while (e > p and std.mem.indexOfScalar(u8, ".,;:!?)]'", s[e - 1]) != null) e -= 1;
            i = @max(e, p + 4);
            if (std.mem.startsWith(u8, s[p..e], "http") and openable(s[p..e])) try o.links.append(.{ .from = @intCast(p), .to = @intCast(e), .url = s[p..e] });
        }
    }

    /// 行を変える(n = 空ける行も含めた数)。すでに変わっていれば足さない
    fn br(o: *Out, n: usize) !void {
        while (o.text.items.len > 0 and o.text.items[o.text.items.len - 1] == ' ') _ = o.text.pop();
        if (o.text.items.len == 0) return;
        var have: usize = 0;
        while (have < o.text.items.len and o.text.items[o.text.items.len - 1 - have] == '\n') have += 1;
        while (have < n) : (have += 1) try o.text.append('\n');
    }

    fn put(o: *Out, s: []const u8, pre: bool) !void {
        if (pre) return o.text.appendSlice(s);
        for (s) |ch| if (std.ascii.isWhitespace(ch)) {
            const l = o.text.items;
            if (l.len > 0 and l[l.len - 1] != ' ' and l[l.len - 1] != '\n') try o.text.append(' ');
        } else try o.text.append(ch);
    }
};

fn attr(tag: []const u8, name: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (std.ascii.indexOfIgnoreCasePos(tag, i, name)) |p| {
        i = p + name.len;
        if (p == 0 or !(std.ascii.isWhitespace(tag[p - 1]) or tag[p - 1] == '"' or tag[p - 1] == '\'')) continue;
        const e = std.mem.indexOfNonePos(u8, tag, i, " \t\r\n") orelse return null;
        if (tag[e] != '=') continue;
        const v = std.mem.indexOfNonePos(u8, tag, e + 1, " \t\r\n") orelse return null;
        if (tag[v] == '"' or tag[v] == '\'') return tag[v + 1 .. std.mem.indexOfScalarPos(u8, tag, v + 1, tag[v]) orelse tag.len];
        return tag[v .. std.mem.indexOfAnyPos(u8, tag, v, " \t\r\n>") orelse tag.len];
    }
    return null;
}

/// 見えないようにしてある部分(迷惑メールの判定や要約の機械をだます文字によく使われる)
fn hidden(a: A, tag: []const u8) !bool {
    const st = attr(tag, "style") orelse return false;
    var b = try std.ArrayList(u8).initCapacity(a, st.len);
    for (st) |ch| if (!std.ascii.isWhitespace(ch)) b.appendAssumeCapacity(std.ascii.toLower(ch));
    for ([_][]const u8{ "display:none", "visibility:hidden", "font-size:0", "max-height:0", "opacity:0;" }) |x| {
        const p = std.mem.indexOf(u8, b.items, x) orelse continue;
        // font-size:0.9em のような、0 で始まる小さな数は隠していない
        const e = p + x.len;
        if (e >= b.items.len or b.items[e] != '.') return true;
    }
    return false;
}

/// 終わりの印の無いもの
const VOID = [_][]const u8{ "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "source", "track", "wbr" };
const SKIP = [_][]const u8{ "script", "style", "head", "title", "template", "noscript", "svg", "select", "textarea", "object", "iframe" };
const BLOCK = [_][]const u8{ "div", "section", "article", "header", "footer", "table", "tr", "ul", "ol", "li", "dl", "dt", "dd", "address", "form", "center" };
const PARA = [_][]const u8{ "p", "h1", "h2", "h3", "h4", "h5", "h6", "blockquote", "pre" };

fn among(list: []const []const u8, s: []const u8) bool {
    return for (list) |x| {
        if (std.ascii.eqlIgnoreCase(x, s)) break true;
    } else false;
}

pub fn html(a: A, s: []const u8) !Doc {
    var o = Out{ .text = std.ArrayList(u8).init(a), .links = std.ArrayList(Link).init(a) };
    var i: usize = 0;
    var pre = false;
    var skip: []const u8 = ""; // 捨てている要素。同じ名前の入れ子を数える
    var deep: usize = 0;
    var a_from: usize = 0;
    var a_url: []const u8 = "";
    var cells: usize = 0;
    while (i < s.len) {
        const lt = std.mem.indexOfScalarPos(u8, s, i, '<') orelse s.len;
        if (lt > i and skip.len == 0) try o.put(try clean(a, try entities(a, s[i..lt]), true), pre);
        if (lt == s.len) break;
        i = lt + 1;
        if (std.mem.startsWith(u8, s[i..], "!--")) {
            i = if (std.mem.indexOfPos(u8, s, i, "-->")) |e| e + 3 else s.len;
            continue;
        }
        const close = i < s.len and s[i] == '/';
        const ns = if (close) i + 1 else i;
        var ne = ns;
        while (ne < s.len and std.ascii.isAlphanumeric(s[ne])) ne += 1;
        const name = s[ns..ne];
        if (name.len == 0 and (i >= s.len or (s[i] != '!' and s[i] != '?' and s[i] != '/'))) {
            if (skip.len == 0) try o.text.append('<'); // ただの「<」
            continue;
        }
        // 引用符の中の > を飛ばして、印の終わりを探す
        var q: u8 = 0;
        var e = ne;
        while (e < s.len) : (e += 1) {
            if (q != 0) {
                if (s[e] == q) q = 0;
            } else if (s[e] == '"' or s[e] == '\'') q = s[e] else if (s[e] == '>') break;
        }
        const tag = s[ns..@min(e, s.len)];
        i = @min(e + 1, s.len);
        const eq = std.ascii.eqlIgnoreCase;
        if (skip.len > 0) {
            if (eq(name, skip)) {
                if (close) deep -= 1 else deep += 1;
                if (deep == 0) skip = "";
            }
            continue;
        }
        if (!close and !among(&VOID, name) and (among(&SKIP, name) or try hidden(a, tag))) {
            // <br/> のように自分で閉じているものは、中身が無い
            if (tag.len > 0 and tag[tag.len - 1] == '/') continue;
            skip = name;
            deep = 1;
            // script と style は中に < があってもよいので、終わりの印まで飛ばす
            if (eq(name, "script") or eq(name, "style")) {
                const end = if (eq(name, "script")) "</script" else "</style";
                i = std.ascii.indexOfIgnoreCasePos(s, i, end) orelse s.len;
            }
            continue;
        }
        if (eq(name, "br")) {
            try o.text.append('\n');
        } else if (eq(name, "hr")) {
            try o.br(1);
            try o.text.appendSlice("────────\n");
        } else if (eq(name, "td") or eq(name, "th")) {
            if (!close and cells > 0) try o.put("  ", false);
            if (close) cells += 1;
        } else if (among(&PARA, name)) {
            try o.br(2);
            if (eq(name, "pre")) pre = !close;
        } else if (among(&BLOCK, name)) {
            try o.br(1);
            if (eq(name, "tr")) cells = 0;
            if (eq(name, "li") and !close) try o.text.appendSlice("・");
        } else if (eq(name, "a")) {
            if (a_url.len > 0) {
                const n = std.mem.trimRight(u8, o.text.items, " \n").len;
                if (n > a_from) try o.links.append(.{ .from = @intCast(a_from), .to = @intCast(n), .url = a_url });
                a_url = "";
            }
            if (!close) if (attr(tag, "href")) |h| {
                const u = std.mem.trim(u8, try entities(a, h), " \t\r\n");
                if (openable(u)) {
                    a_url = u;
                    a_from = o.text.items.len;
                }
            };
        } else if (eq(name, "img") and !close) {
            // 絵は読まない。説明の文字があれば、それを見せる
            if (attr(tag, "alt")) |x| if (!try hidden(a, tag)) try o.put(try clean(a, try entities(a, x), false), false);
        }
    }
    // 3 行より多く空けない(後ろへ詰めるので、リンクの範囲も合わせる)
    const t0 = o.text.items;
    var w: usize = 0;
    var nl: usize = 0;
    var li: usize = 0;
    var lj: usize = 0;
    const ls = o.links.items;
    for (0..t0.len + 1) |r| {
        while (li < ls.len and ls[li].from == r) : (li += 1) ls[li].from = @intCast(w);
        while (lj < ls.len and ls[lj].to == r) : (lj += 1) ls[lj].to = @intCast(w);
        if (r == t0.len) break;
        if (t0[r] == '\n') nl += 1 else if (t0[r] != ' ') nl = 0;
        if (t0[r] == '\n' and nl > 2) continue;
        if (w == 0 and (t0[r] == ' ' or t0[r] == '\n')) continue;
        t0[w] = t0[r];
        w += 1;
    }
    return .{ .text = std.mem.trimRight(u8, t0[0..w], " \n"), .links = ls };
}

/// &amp; など。知らないものはそのまま
pub fn entities(a: A, s: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '&') == null) return s;
    var o = try std.ArrayList(u8).initCapacity(a, s.len);
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '&') if (std.mem.indexOfScalarPos(u8, s, i, ';')) |e| if (e - i <= 10) {
            const n = s[i + 1 .. e];
            const cp: ?u21 = if (n.len > 1 and n[0] == '#')
                (if (n[1] == 'x' or n[1] == 'X') std.fmt.parseInt(u21, n[2..], 16) catch null else std.fmt.parseInt(u21, n[1..], 10) catch null)
            else for (ENT) |x| {
                if (std.mem.eql(u8, x[0], n)) break x[1];
            } else null;
            if (cp) |c| {
                var b: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(c, &b) catch 0;
                try o.appendSlice(b[0..len]);
                i = e + 1;
                continue;
            }
        };
        try o.append(s[i]);
        i += 1;
    }
    return o.items;
}
const ENT = [_]struct { []const u8, u21 }{
    .{ "amp", '&' },      .{ "lt", '<' },       .{ "gt", '>' },        .{ "quot", '"' },     .{ "apos", '\'' },    .{ "nbsp", ' ' },
    .{ "copy", 0xA9 },    .{ "reg", 0xAE },     .{ "yen", 0xA5 },      .{ "pound", 0xA3 },   .{ "euro", 0x20AC },  .{ "times", 0xD7 },
    .{ "middot", 0xB7 },  .{ "bull", 0x2022 },  .{ "hellip", 0x2026 }, .{ "ndash", 0x2013 }, .{ "mdash", 0x2014 }, .{ "lsquo", 0x2018 },
    .{ "rsquo", 0x2019 }, .{ "ldquo", 0x201C }, .{ "rdquo", 0x201D },  .{ "laquo", 0xAB },   .{ "raquo", 0xBB },   .{ "rarr", 0x2192 },
    .{ "larr", 0x2190 },  .{ "trade", 0x2122 }, .{ "deg", 0xB0 },      .{ "zwnj", 0x200C },  .{ "shy", 0xAD },     .{ "eacute", 0xE9 },
};

// ---------------------------------------------------------------------------

const t = std.testing;

test "件名と、届いた形をほどく" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const e = t.expectEqualStrings;
    // 「予定」の文字の途中で切れている 2 つ
    try e("Re: 予定 end", try header(a, "Re: =?UTF-8?B?5LqI5Q==?=\r\n =?UTF-8?B?rpo=?= end"));
    try e("a b", try header(a, "=?utf-8?Q?a_b?="));
    try e("=?utf-8?X?a?= plain", try header(a, "=?utf-8?X?a?= plain"));
    try e("ab=c", try quotedPrintable(a, "a=\r\nb=3Dc", false));
    try e("hello", try base64(a, "aGVs\r\nbG8="));
    try e("evil.gpj", try clean(a, "evil\u{202E}.gpj\x07", false));
    try e("a\u{FFFD}b", try clean(a, "a\xffb", false));
    try e("請求 書.pdf", try param(a, &.{.{ "NAME*", "UTF-8'ja'%E8%AB%8B%E6%B1%82%20%E6%9B%B8.pdf" }}, "name"));
}

test "日付" {
    try t.expectEqual(@as(?i64, 1798158605), date("Fri, 25 Dec 2026 09:30:05 +0900"));
    try t.expectEqual(@as(?i64, 1798158605), date("25 Dec 2026 00:30:05 GMT"));
    try t.expectEqual(@as(?i64, 1798158605), date("Thu, 24 Dec 2026 19:30:05 -0500 (EST)"));
    try t.expect(date("") == null and date("x") == null and date("99 Foo 2026") == null);
}

test "HTML から文字とリンクだけ" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const d = try html(a, "<html><head><title>x</title><style>a<b{}</style></head><body><!-- c --><div style=\"display: none\">隠し<div>x</div></div>" ++
        "<p>こんにちは&nbsp;&amp; <b>山田</b>さん</p>\n\n<p>次の<a class=x href=\"https://evil.example/?a=1&amp;b=2\">https://bank.example/</a>へ。</p>" ++
        "<script>if(a<b){alert('</p>')}</script><img src=\"http://track.example/1.png\" alt=\"ロゴ\"><ul><li>一</li><li>二</li></ul>" ++
        "<table><tr><td>品</td><td>100円</td></tr></table><a href=\"javascript:alert(1)\">押す</a><p style='font-size:0.9em'>1 < 2</p><br><br><br><br>終わり</body></html>");
    try t.expectEqualStrings("こんにちは & 山田さん\n\n次のhttps://bank.example/へ。\n\nロゴ\n・一\n・二\n品 100円\n押す\n\n1 < 2\n\n終わり", d.text);
    try t.expectEqual(@as(usize, 1), d.links.len);
    try t.expectEqualStrings("https://bank.example/", d.text[d.links[0].from..d.links[0].to]);
    try t.expectEqualStrings("https://evil.example/?a=1&b=2", d.links[0].url);
    try t.expect(disguised("https://bank.example/", d.links[0].url));
    try t.expect(!disguised("詳しくは www.bank.example へ", "https://bank.example/x"));
    // 壊れた HTML でも止まらない
    for ([_][]const u8{ "<", "<a", "<a href=", "<a href=\"", "</", "<!--", "&#x110000;&;", "<script>", "</div></div>", "<div style=\"display:none\">" }) |bad| _ = try html(a, bad);
}

test "文字だけの本文のリンクと、開いてよい行き先" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const d = try plain(ar.allocator(), "見て: https://example.org/a_(b)。\n<http://x.example> http https://\n");
    try t.expectEqual(@as(usize, 2), d.links.len);
    try t.expectEqualStrings("http://x.example", d.links[1].url);
    try t.expect(openable("mailto:a@b.example") and !openable("file:///etc/passwd") and !openable("https://a b") and !openable("https://a\"b") and !openable("https://"));
    try t.expectEqualStrings("evil.example", host("https://bank.example@evil.example:443/x"));
}
