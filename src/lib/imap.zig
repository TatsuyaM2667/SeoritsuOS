// IMAP(RFC 3501)の返事を読む。画面にも通信にも依存しない。
//
// 返事の 1 つ({n} の後に続く生のバイト列も含めた全部)を渡すと、かっこの入れ子を木にする。
// 相手は信用しない: 深すぎる入れ子・閉じないかっこ・足りない生のバイト列は error にする。
const std = @import("std");
const mail = @import("mail.zig");

const A = std.mem.Allocator;
const MAX_DEPTH = 40;

pub const Value = union(enum) {
    nil,
    atom: []const u8,
    str: []const u8,
    list: []const Value,

    /// 文字(NIL とかっこは空)
    pub fn text(v: Value) []const u8 {
        return switch (v) {
            .atom, .str => |s| s,
            else => "",
        };
    }
    pub fn items(v: Value) []const Value {
        return if (v == .list) v.list else &.{};
    }
    pub fn at(v: Value, i: usize) Value {
        const l = v.items();
        return if (i < l.len) l[i] else .nil;
    }
    pub fn is(v: Value, s: []const u8) bool {
        return std.ascii.eqlIgnoreCase(v.text(), s);
    }
    pub fn num(v: Value) u32 {
        return std.fmt.parseInt(u32, v.text(), 10) catch 0;
    }
};

/// 行の終わりの {n}(この後に n バイトの生の中身が続く)
pub fn literal(line: []const u8) ?usize {
    const s = std.mem.trimRight(u8, line, "\r\n");
    if (s.len < 3 or s[s.len - 1] != '}') return null;
    const o = std.mem.lastIndexOfScalar(u8, s, '{') orelse return null;
    return std.fmt.parseInt(usize, s[o + 1 .. s.len - 1], 10) catch null;
}

const Parser = struct {
    a: A,
    s: []const u8,
    i: usize = 0,

    fn many(p: *Parser, depth: usize) error{ BadReply, OutOfMemory }![]const Value {
        if (depth > MAX_DEPTH) return error.BadReply;
        var out = std.ArrayList(Value).init(p.a);
        while (p.i < p.s.len) {
            switch (p.s[p.i]) {
                ' ', '\r', '\n' => p.i += 1,
                ')' => {
                    if (depth == 0) return error.BadReply;
                    p.i += 1;
                    return out.items;
                },
                '(' => {
                    p.i += 1;
                    try out.append(.{ .list = try p.many(depth + 1) });
                },
                '"' => try out.append(.{ .str = try p.quoted() }),
                '{' => {
                    const nl = std.mem.indexOfScalarPos(u8, p.s, p.i, '\n') orelse return error.BadReply;
                    const n = literal(p.s[p.i .. nl + 1]) orelse return error.BadReply;
                    if (n > p.s.len - nl - 1) return error.BadReply;
                    try out.append(.{ .str = p.s[nl + 1 ..][0..n] });
                    p.i = nl + 1 + n;
                },
                else => {
                    const from = p.i;
                    var br = false; // BODY[HEADER.FIELDS (X)] や [UIDNEXT 3] は 1 つの語とみなす
                    while (p.i < p.s.len) : (p.i += 1) switch (p.s[p.i]) {
                        '[' => br = true,
                        ']' => br = false,
                        '\r', '\n' => break,
                        ' ', '(', ')' => if (!br) break,
                        else => {},
                    };
                    const w = p.s[from..p.i];
                    try out.append(if (std.ascii.eqlIgnoreCase(w, "NIL")) .nil else .{ .atom = w });
                },
            }
        }
        return if (depth == 0) out.items else error.BadReply;
    }

    fn quoted(p: *Parser) ![]const u8 {
        p.i += 1;
        const from = p.i;
        var esc = false;
        while (p.i < p.s.len) : (p.i += 1) switch (p.s[p.i]) {
            '\\' => {
                esc = true;
                p.i += 1;
            },
            '"' => {
                const raw = p.s[from..p.i];
                p.i += 1;
                if (!esc) return raw;
                var o = try std.ArrayList(u8).initCapacity(p.a, raw.len);
                var k: usize = 0;
                while (k < raw.len) : (k += 1) {
                    if (raw[k] == '\\' and k + 1 < raw.len) k += 1;
                    o.appendAssumeCapacity(raw[k]);
                }
                return o.items;
            },
            else => {},
        };
        return error.BadReply;
    }
};

pub fn parse(a: A, reply: []const u8) ![]const Value {
    var p = Parser{ .a = a, .s = reply };
    return p.many(0);
}

/// FETCH の (名前 値 名前 値 …) から値を取る
pub fn get(v: Value, name: []const u8) Value {
    const l = v.items();
    var i: usize = 0;
    while (i + 1 < l.len) : (i += 2) if (l[i].is(name)) return l[i + 1];
    return .nil;
}

/// 送る文字列を " で囲む。改行や制御文字(命令の割り込み)と ASCII でない文字は断る
pub fn quote(w: anytype, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |ch| {
        if (ch < 0x20 or ch >= 0x7f) return error.BadText;
        if (ch == '"' or ch == '\\') try w.writeByte('\\');
        try w.writeByte(ch);
    }
    try w.writeByte('"');
}

// ---------------- メールの形(BODYSTRUCTURE) ----------------

pub const Part = struct {
    /// 取るときの番号("1"・"2.1" など)
    id: []const u8,
    /// 小文字の "text/plain" など
    mime: []const u8,
    charset: []const u8 = "",
    enc: []const u8 = "",
    size: u32 = 0,
    name: []const u8 = "",
    /// 本文として見せる(false = 添付)
    body: bool = false,
};

pub fn parts(a: A, v: Value) ![]Part {
    var out = std.ArrayList(Part).init(a);
    if (v.items().len > 0) try collect(a, v, "", &out, 0);
    return out.items;
}

fn collect(a: A, v: Value, id: []const u8, out: *std.ArrayList(Part), depth: usize) !void {
    if (depth > MAX_DEPTH or out.items.len > 200) return;
    if (v.at(0) == .list) {
        var n: usize = 0;
        while (v.at(n) == .list) n += 1;
        const from = out.items.len;
        for (0..n) |k| try collect(a, v.at(k), try std.fmt.allocPrint(a, "{s}{s}{d}", .{ id, if (id.len > 0) "." else "", k + 1 }), out, depth + 1);
        // 同じ中身の別の形: 文字だけのものを選ぶ。無ければ HTML
        if (v.at(n).is("alternative")) {
            const plain = for (out.items[from..]) |p| {
                if (p.body and std.mem.eql(u8, p.mime, "text/plain")) break true;
            } else false;
            var i = from;
            while (i < out.items.len) {
                const p = out.items[i];
                if (p.body and plain and !std.mem.eql(u8, p.mime, "text/plain")) _ = out.orderedRemove(i) else i += 1;
            }
        }
        return;
    }
    const mime = try std.ascii.allocLowerString(a, try std.fmt.allocPrint(a, "{s}/{s}", .{ v.at(0).text(), v.at(1).text() }));
    const text = std.mem.startsWith(u8, mime, "text/");
    const disp = v.at(if (text) 9 else if (std.mem.eql(u8, mime, "message/rfc822")) 11 else 8);
    var name = try mail.param(a, try pairs(a, disp.at(1)), "filename");
    if (name.len == 0) name = try mail.param(a, try pairs(a, v.at(2)), "name");
    if (name.len == 0 and std.mem.eql(u8, mime, "message/rfc822")) name = "message.eml";
    try out.append(.{
        .id = if (id.len > 0) id else "1",
        .mime = mime,
        .charset = try mail.param(a, try pairs(a, v.at(2)), "charset"),
        .enc = try std.ascii.allocLowerString(a, v.at(5).text()),
        .size = v.at(6).num(),
        .name = name,
        .body = (std.mem.eql(u8, mime, "text/plain") or std.mem.eql(u8, mime, "text/html")) and !disp.at(0).is("attachment"),
    });
}

fn pairs(a: A, v: Value) ![]const [2][]const u8 {
    const l = v.items();
    const o = try a.alloc([2][]const u8, l.len / 2);
    for (o, 0..) |*p, i| p.* = .{ l[i * 2].text(), l[i * 2 + 1].text() };
    return o;
}

// ---------------- 差出人など(ENVELOPE) ----------------

pub const Addr = struct { name: []const u8, addr: []const u8 };
pub const Envelope = struct { date: i64, subject: []const u8, from: []const Addr, reply: []const Addr, to: []const Addr, cc: []const Addr, irt: []const u8, id: []const u8 };

pub fn envelope(a: A, v: Value) !Envelope {
    return .{
        .date = mail.date(v.at(0).text()) orelse 0,
        .subject = try mail.header(a, v.at(1).text()),
        .from = try addrs(a, v.at(2)),
        .reply = try addrs(a, v.at(4)),
        .to = try addrs(a, v.at(5)),
        .cc = try addrs(a, v.at(6)),
        .irt = try mail.clean(a, v.at(8).text(), false),
        .id = try mail.clean(a, v.at(9).text(), false),
    };
}

fn addrs(a: A, v: Value) ![]const Addr {
    var o = std.ArrayList(Addr).init(a);
    for (v.items()) |x| {
        if (x.at(3) == .nil or o.items.len >= 100) continue; // 組の名前だけの印
        try o.append(.{ .name = try mail.header(a, x.at(0).text()), .addr = try mail.clean(a, try std.fmt.allocPrint(a, "{s}@{s}", .{ x.at(2).text(), x.at(3).text() }), false) });
    }
    return o.items;
}

// ---------------- 箱(フォルダ) ----------------

pub const Role = enum { inbox, sent, drafts, archive, junk, trash, other };

/// LIST の返事 1 つ((印…) 区切り 名前)から。開けない箱は null
pub fn role(flags: Value, raw: []const u8) ?Role {
    if (std.ascii.eqlIgnoreCase(raw, "INBOX")) return .inbox;
    for (flags.items()) |f| {
        if (f.is("\\Noselect") or f.is("\\NonExistent")) return null;
        inline for (.{ .{ "\\Sent", Role.sent }, .{ "\\Drafts", Role.drafts }, .{ "\\Archive", Role.archive }, .{ "\\All", Role.archive }, .{ "\\Junk", Role.junk }, .{ "\\Trash", Role.trash } }) |k| if (f.is(k[0])) return k[1];
    }
    // 印を返さないサーバー: よくある名前で
    inline for (.{ .{ "Sent Messages", Role.sent }, .{ "Sent", Role.sent }, .{ "Drafts", Role.drafts }, .{ "Archive", Role.archive }, .{ "Junk", Role.junk }, .{ "Spam", Role.junk }, .{ "Deleted Messages", Role.trash }, .{ "Trash", Role.trash } }) |k| if (std.ascii.eqlIgnoreCase(raw, k[0])) return k[1];
    return .other;
}

/// 箱の名前(UTF-7 の変形)を読める文字に
pub fn boxName(a: A, raw: []const u8) ![]const u8 {
    var o = std.ArrayList(u8).init(a);
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] != '&') {
            try o.append(raw[i]);
            i += 1;
            continue;
        }
        const e = std.mem.indexOfScalarPos(u8, raw, i, '-') orelse return mail.clean(a, raw, false);
        const s = raw[i + 1 .. e];
        i = e + 1;
        if (s.len == 0) {
            try o.append('&');
            continue;
        }
        const b = try a.dupe(u8, s);
        std.mem.replaceScalar(u8, b, ',', '/');
        const bytes = try mail.base64(a, b);
        var k: usize = 0;
        while (k + 1 < bytes.len) : (k += 2) {
            var cp: u21 = std.mem.readInt(u16, bytes[k..][0..2], .big);
            if (cp >= 0xD800 and cp < 0xDC00 and k + 3 < bytes.len) {
                const lo: u21 = std.mem.readInt(u16, bytes[k + 2 ..][0..2], .big);
                if (lo >= 0xDC00 and lo < 0xE000) {
                    cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                    k += 2;
                }
            }
            var u: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &u) catch continue;
            try o.appendSlice(u[0..n]);
        }
    }
    return mail.clean(a, o.items, false);
}

// ---------------------------------------------------------------------------

const t = std.testing;

test "返事を木にする" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const v = try parse(a, "* 12 FETCH (UID 7 FLAGS (\\Seen NIL) BODY[1.MIME] {5}\r\na)\"\r\n X \"q\\\"b\\\\\" BODY[HEADER.FIELDS (A B)] \"\")\r\n");
    try t.expectEqualStrings("FETCH", v[2].text());
    try t.expectEqual(@as(u32, 7), get(v[3], "uid").num());
    try t.expect(get(v[3], "FLAGS").at(0).is("\\seen"));
    try t.expectEqualStrings("a)\"\r\n", get(v[3], "BODY[1.MIME]").text());
    try t.expectEqualStrings("q\"b\\", get(v[3], "X").text());
    try t.expect(get(v[3], "BODY[HEADER.FIELDS (A B)]") == .str);
    try t.expectEqualStrings("[UIDVALIDITY 3]", (try parse(a, "* OK [UIDVALIDITY 3] ok"))[2].text());
    for ([_][]const u8{ "* (a", "* a)", "* \"a", "* {9}\r\nab", "* {99999999999999999999}\r\n" }) |bad| try t.expectError(error.BadReply, parse(a, bad));
    try t.expectError(error.BadReply, parse(a, "(" ** 100 ++ ")" ** 100));
    try t.expectEqual(@as(?usize, 12), literal("* 1 FETCH (BODY[] {12}\r\n"));
    try t.expect(literal("* OK {x}\r\n") == null);
}

test "命令の割り込みを断る" {
    var b: [64]u8 = undefined;
    var f = std.io.fixedBufferStream(&b);
    try quote(f.writer(), "a\"b\\c");
    try t.expectEqualStrings("\"a\\\"b\\\\c\"", f.getWritten());
    try t.expectError(error.BadText, quote(f.writer(), "a\r\nA1 DELETE INBOX"));
}

test "メールの形から、本文と添付を選ぶ" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const one = try parts(a, (try parse(a, "(\"TEXT\" \"PLAIN\" (\"CHARSET\" \"ISO-2022-JP\") NIL NIL \"7BIT\" 120 3 NIL NIL NIL NIL)"))[0]);
    try t.expectEqual(@as(usize, 1), one.len);
    try t.expectEqualStrings("1", one[0].id);
    try t.expectEqualStrings("ISO-2022-JP", one[0].charset);
    try t.expect(one[0].body);
    const v = (try parse(a, "(((\"text\" \"plain\" (\"charset\" \"utf-8\") NIL NIL \"base64\" 10 1 NIL NIL NIL NIL)((\"text\" \"html\" (\"charset\" \"utf-8\") NIL NIL \"quoted-printable\" 90 2 NIL NIL NIL NIL)(\"image\" \"png\" (\"name\" \"logo.png\") \"<c>\" NIL \"base64\" 50 NIL (\"inline\" NIL) NIL NIL) \"related\" NIL NIL NIL NIL) \"alternative\" (\"boundary\" \"x\") NIL NIL NIL)" ++
        "(\"application\" \"pdf\" NIL NIL NIL \"base64\" 2048 NIL (\"attachment\" (\"filename*0*\" \"utf-8''%E8%AB%8B\" \"filename*1*\" \"%E6%B1%82.pdf\")) NIL NIL)" ++
        "(\"text\" \"plain\" (\"name\" \"memo.txt\") NIL NIL \"7bit\" 5 1 NIL (\"attachment\" (\"filename\" \"memo.txt\")) NIL NIL) \"mixed\" (\"boundary\" \"y\") NIL NIL NIL)"))[0];
    const p = try parts(a, v);
    try t.expectEqual(@as(usize, 4), p.len);
    try t.expectEqualStrings("1.1", p[0].id);
    try t.expect(p[0].body and !p[1].body and !p[2].body and !p[3].body);
    try t.expectEqualStrings("logo.png", p[1].name);
    try t.expectEqualStrings("請求.pdf", p[2].name);
    try t.expectEqualStrings("3", p[3].id);
}

test "差出人・件名・箱の名前" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const e = try envelope(a, (try parse(a, "(\"Fri, 25 Dec 2026 09:30:05 +0900\" \"=?UTF-8?B?5LqI5a6a?=\" ((\"=?utf-8?q?=E5=B1=B1?=\" NIL \"yama\" \"example.org\")) NIL NIL ((NIL NIL \"team\" NIL)(NIL NIL \"a\" \"b.example\")(NIL NIL NIL NIL)) NIL NIL NIL \"<1@x>\")"))[0]);
    try t.expectEqualStrings("予定", e.subject);
    try t.expectEqualStrings("山", e.from[0].name);
    try t.expectEqualStrings("yama@example.org", e.from[0].addr);
    try t.expectEqual(@as(usize, 1), e.to.len);
    try t.expectEqual(@as(i64, 1798158605), e.date);
    try t.expectEqualStrings("<1@x>", e.id);
    try t.expectEqualStrings("[Gmail]/重要", try boxName(a, "[Gmail]/&kc2JgQ-"));
    try t.expectEqualStrings("A&B", try boxName(a, "A&-B"));
    const f = (try parse(a, "(\\HasNoChildren \\Trash) (\\Noselect)"));
    try t.expectEqual(Role.trash, role(f[0], "[Gmail]/x").?);
    try t.expect(role(f[1], "[Gmail]") == null);
    try t.expectEqual(Role.trash, role(.nil, "Deleted Messages").?);
}
