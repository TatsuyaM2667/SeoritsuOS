// メールを作って送る(SMTP)。本文は文字だけ(UTF-8)。
//
// 宛先・件名に改行や制御文字が入っていたら送らない(ヘッダの割り込みを防ぐ)。Bcc は封筒(RCPT)にだけ書き、本体には残さない。
const std = @import("std");
const lib = @import("ame_lib");
const cl = @import("client.zig");
const tls = @import("../cmd/tls.zig");

const A = std.mem.Allocator;

pub const Draft = struct {
    /// 下の文字の置き場(裏方が使い終わったら手放す)
    mem: []const u8 = "",
    to: []const u8,
    cc: []const u8 = "",
    bcc: []const u8 = "",
    subject: []const u8,
    text: []const u8,
    /// 返信のとき: 元のメールの Message-ID と、その前のつながり
    irt: []const u8 = "",
    refs: []const u8 = "",
    /// 返信した印を付けるメール(箱と番号。0 = 新しいメール)
    box: []const u8 = "",
    answers: u32 = 0,
};

/// "山田 <a@b>, c@d" を分ける。形が変なら error
pub fn addresses(a: A, s: []const u8) ![]lib.imap.Addr {
    var out = std.ArrayList(lib.imap.Addr).init(a);
    var it = std.mem.tokenizeAny(u8, s, ",;\n、");
    while (it.next()) |raw| {
        const x = std.mem.trim(u8, raw, " \t\r　");
        if (x.len == 0) continue;
        var name: []const u8 = "";
        var ad = x;
        if (std.mem.indexOfScalar(u8, x, '<')) |l| {
            const r = std.mem.lastIndexOfScalar(u8, x, '>') orelse return error.BadRecipient;
            if (r < l) return error.BadRecipient;
            name = std.mem.trim(u8, x[0..l], " \"");
            ad = std.mem.trim(u8, x[l + 1 .. r], " ");
        }
        if (!valid(ad)) return error.BadRecipient;
        try out.append(.{ .name = name, .addr = ad });
    }
    return out.items;
}

pub fn valid(ad: []const u8) bool {
    const at = std.mem.lastIndexOfScalar(u8, ad, '@') orelse return false;
    if (at == 0 or at + 1 >= ad.len or ad.len > 254 or std.mem.indexOfScalar(u8, ad[at..], '.') == null) return false;
    for (ad) |ch| if (ch <= 0x20 or ch >= 0x7f or std.mem.indexOfScalar(u8, "<>()[],;:\\\"", ch) != null) return false;
    return true;
}

/// ヘッダ 1 つ。ASCII でない文字は =?UTF-8?B?…?= に分けて書く
fn words(w: anytype, s: []const u8) !void {
    for (s) |ch| if (ch < 0x20 or ch == 0x7f) return error.BadText;
    const plain = for (s) |ch| {
        if (ch >= 0x80) break false;
    } else std.mem.indexOf(u8, s, "=?") == null;
    if (plain and s.len <= 60) return w.writeAll(s);
    var r = s;
    var first = true;
    while (r.len > 0) {
        // 39 バイトずつ(文字の途中では切らない)= base64 で 52 字。"Subject: " が付いても 1 行 78 字に収まる
        var n = @min(r.len, 39);
        while (n > 1 and n < r.len and r[n] & 0xC0 == 0x80) n -= 1;
        var b: [64]u8 = undefined;
        try w.print("{s}=?UTF-8?B?{s}?=", .{ if (first) "" else "\r\n ", std.base64.standard.Encoder.encode(&b, r[0..n]) });
        r = r[n..];
        first = false;
    }
}

fn people(w: anytype, head: []const u8, list: []const lib.imap.Addr) !void {
    if (list.len == 0) return;
    try w.print("{s}: ", .{head});
    for (list, 0..) |x, i| {
        if (i > 0) try w.writeAll(",\r\n ");
        if (x.name.len > 0) {
            const safe = for (x.name) |ch| {
                if (!std.ascii.isAlphanumeric(ch) and ch != ' ') break false;
            } else true;
            if (safe) try w.print("{s} <{s}>", .{ x.name, x.addr }) else {
                // 記号の入った名前も、まとめて符号にする(" の閉じ忘れなどを作らない)
                var r = x.name;
                while (r.len > 0) {
                    var n = @min(r.len, 45);
                    while (n > 1 and n < r.len and r[n] & 0xC0 == 0x80) n -= 1;
                    for (r[0..n]) |ch| if (ch < 0x20) return error.BadText;
                    var b: [64]u8 = undefined;
                    try w.print("=?UTF-8?B?{s}?=\r\n ", .{std.base64.standard.Encoder.encode(&b, r[0..n])});
                    r = r[n..];
                }
                try w.print("<{s}>", .{x.addr});
            }
        } else try w.writeAll(x.addr);
    }
    try w.writeAll("\r\n");
}

/// 送る形(ヘッダと本文)を作る。now = 世界時の秒、id = Message-ID の < > の中
pub fn compose(a: A, acc: cl.Account, d: Draft, now: i64, id: []const u8) ![]const u8 {
    var o = std.ArrayList(u8).init(a);
    const w = o.writer();
    if (!valid(acc.user)) return error.BadRecipient;
    try people(w, "From", &.{.{ .name = acc.name, .addr = acc.user }});
    try people(w, "To", try addresses(a, d.to));
    try people(w, "Cc", try addresses(a, d.cc));
    try w.writeAll("Subject: ");
    try words(w, d.subject);
    const days = @divFloor(now, 86400);
    const c = lib.ical.civilFromDays(days);
    const s: u32 = @intCast(@mod(now, 86400));
    try w.print("\r\nDate: {s}, {d} {s} {d} {d:0>2}:{d:0>2}:{d:0>2} +0000\r\nMessage-ID: <{s}>\r\n", .{
        ([_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" })[@intCast(@mod(days + 4, 7))],                          @as(u32, @intCast(c.d)),
        ([_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" })[@intCast(c.m - 1)], @as(u32, @intCast(c.y)),
        s / 3600,                                                                                                                 s / 60 % 60,
        s % 60,                                                                                                                   id,
    });
    if (d.irt.len > 0) {
        for ([_][]const u8{ d.irt, d.refs }) |x| for (x) |ch| if (ch < 0x20 or ch >= 0x7f) return error.BadText;
        try w.print("In-Reply-To: {s}\r\nReferences: {s}{s}{s}\r\n", .{ d.irt, d.refs, if (d.refs.len > 0) "\r\n " else "", d.irt });
    }
    try w.writeAll("MIME-Version: 1.0\r\nContent-Type: text/plain; charset=UTF-8\r\nContent-Transfer-Encoding: base64\r\n\r\n");
    // 行の終わりは CRLF で送る決まり
    var crlf = std.ArrayList(u8).init(a);
    for (d.text) |ch| switch (ch) {
        '\r' => {},
        '\n' => try crlf.appendSlice("\r\n"),
        else => try crlf.append(ch),
    };
    if (!std.mem.endsWith(u8, crlf.items, "\r\n")) try crlf.appendSlice("\r\n");
    var r: []const u8 = crlf.items;
    while (r.len > 0) {
        const n = @min(57, r.len);
        var b: [80]u8 = undefined;
        try w.print("{s}\r\n", .{std.base64.standard.Encoder.encode(&b, r[0..n])});
        r = r[n..];
    }
    return o.items;
}

/// 送る。返り値 = 送ったメール(控えに残すため)
pub fn deliver(gpa: A, a: A, acc: cl.Account, d: Draft) ![]const u8 {
    var rnd: [16]u8 = undefined;
    std.crypto.random.bytes(&rnd);
    const at = std.mem.lastIndexOfScalar(u8, acc.user, '@') orelse return error.BadRecipient;
    const id = try std.fmt.allocPrint(a, "{s}@{s}", .{ std.fmt.bytesToHex(rnd, .lower), acc.user[at + 1 ..] });
    const eml = try compose(a, acc, d, std.time.timestamp(), id);
    var to = std.ArrayList(lib.imap.Addr).init(a);
    for ([_][]const u8{ d.to, d.cc, d.bcc }) |x| try to.appendSlice(try addresses(a, x));
    if (to.items.len == 0 or to.items.len > 100) return error.BadRecipient;

    var s = Smtp{ .w = try cl.Wire.open(gpa, acc.smtp), .a = a };
    defer s.w.c.close();
    _ = try s.answer(220);
    var ext = try s.cmd(250, "EHLO [127.0.0.1]", .{});
    if (s.w.c.ssl == null and !cl.Wire.local(acc.smtp)) {
        if (std.ascii.indexOfIgnoreCase(ext, "STARTTLS") == null) return error.NoStartTls;
        _ = try s.cmd(220, "STARTTLS", .{});
        try s.w.secure(acc.smtp);
        ext = try s.cmd(250, "EHLO [127.0.0.1]", .{});
    }
    if (acc.kind == .google) {
        const x = try cl.xoauth(a, acc);
        _ = s.cmd(235, "AUTH XOAUTH2 {s}", .{x}) catch |e| return if (e == error.Refused) error.Denied else e;
    } else {
        const x = try cl.b64(a, try std.fmt.allocPrint(a, "\x00{s}\x00{s}", .{ acc.user, acc.secret }));
        _ = s.cmd(235, "AUTH PLAIN {s}", .{x}) catch |e| return if (e == error.Refused) error.Denied else e;
    }
    _ = try s.cmd(250, "MAIL FROM:<{s}>", .{acc.user});
    // 1 人でも断られたら、誰にも送らずにやめる(半分だけ届くと分かりにくい)
    for (to.items) |x| _ = s.cmd(250, "RCPT TO:<{s}>", .{x.addr}) catch |e| return if (e == error.Refused) error.BadRecipient else e;
    _ = try s.cmd(354, "DATA", .{});
    // 本文は base64 なので、行の頭に . は来ない
    // ここから先で切れると、届いたかどうかが分からない
    s.w.c.write(eml) catch return error.Unsure;
    _ = s.cmd(250, ".", .{}) catch |e| return if (e == error.Refused) e else error.Unsure;
    _ = s.cmd(221, "QUIT", .{}) catch {};
    return eml;
}

const Smtp = struct {
    w: cl.Wire,
    a: A,

    fn answer(s: *Smtp, want: u16) ![]const u8 {
        var o = std.ArrayList(u8).init(s.a);
        while (true) {
            const at = o.items.len;
            try s.w.line(&o);
            const l = o.items[at..];
            if (l.len < 4) return error.BadReply;
            if (l[3] == '-') continue;
            const code = std.fmt.parseInt(u16, l[0..3], 10) catch return error.BadReply;
            // 宛先は 251(別の所へ回す)でもよい
            return if (code == want or (want == 250 and code == 251)) o.items else error.Refused;
        }
    }
    fn cmd(s: *Smtp, want: u16, comptime fmt: []const u8, args: anytype) ![]const u8 {
        const l = try std.fmt.allocPrint(s.a, fmt ++ "\r\n", args);
        defer std.crypto.utils.secureZero(u8, l);
        try s.w.c.write(l);
        return s.answer(want);
    }
};

// ---------------------------------------------------------------------------

const t = std.testing;

test "宛先" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const l = try addresses(a, "山田 太郎 <y@example.org>, b@example.org、 \"C, D\" <c@example.org>"[0..45]);
    try t.expectEqual(@as(usize, 2), l.len);
    try t.expectEqualStrings("山田 太郎", l[0].name);
    try t.expectEqualStrings("b@example.org", l[1].addr);
    for ([_][]const u8{ "x", "a@b", "<a@b.c", "a b@c.d", "a@b.c> RCPT TO:<x@y.z", "あ@b.c" }) |bad| try t.expectError(error.BadRecipient, addresses(a, bad));
}

test "送る形" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const acc = cl.Account{ .user = "me@example.org", .name = "私", .imap = "", .smtp = "", .secret = "" };
    const s = try compose(a, acc, .{ .to = "b@example.org", .bcc = "secret@example.org", .subject = "予定の相談 " ** 6, .text = "こんにちは\n.\nend", .irt = "<1@x>" }, 1798158605, "id@example.org");
    try t.expect(std.mem.indexOf(u8, s, "Date: Fri, 25 Dec 2026 00:30:05 +0000\r\n") != null);
    try t.expect(std.mem.indexOf(u8, s, "secret@") == null);
    try t.expect(std.mem.indexOf(u8, s, "In-Reply-To: <1@x>\r\nReferences: <1@x>\r\n") != null);
    // 読み戻して同じになる
    const h = s[std.mem.indexOf(u8, s, "Subject: ").? + 9 .. std.mem.indexOf(u8, s, "\r\nDate:").?];
    try t.expectEqualStrings(std.mem.trim(u8, "予定の相談 " ** 6, " "), try lib.mail.header(a, h));
    try t.expectEqualStrings("こんにちは\r\n.\r\nend\r\n", try lib.mail.base64(a, s[std.mem.indexOf(u8, s, "\r\n\r\n").? + 4 ..]));
    var it = std.mem.splitSequence(u8, s, "\r\n");
    while (it.next()) |l| try t.expect(l.len <= 78);
    try t.expectError(error.BadText, compose(a, acc, .{ .to = "b@example.org", .subject = "a\r\nBcc: x@y.z", .text = "" }, 0, "i"));
}
