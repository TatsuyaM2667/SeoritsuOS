// メールのサーバーと話す(IMAP で読む・SMTP で送る)。画面にも OS にも依存しない(つなぐ所は cmd/tls.zig)。
//
// つなぎ方: 993・465 は初めから暗号。ほかの番号は STARTTLS で暗号に切り替わらなければやめる。
// 暗号なしで話すのは、この PC の中(127.0.0.1)だけ(試験と、手元の中継用)。
const std = @import("std");
const lib = @import("ame_lib");
const imap = lib.imap;
const tls = @import("../cmd/tls.zig");
const google = @import("../cmd/google.zig");

const A = std.mem.Allocator;
const MAX_REPLY = 48 << 20;

pub const Kind = enum { google, icloud, imap };
pub const Account = struct {
    kind: Kind = .imap,
    user: []const u8,
    /// IMAP に名乗る名前(iCloud は @ より前のことがある)
    login: []const u8 = "",
    /// 差出人として見せる名前
    name: []const u8 = "",
    imap: []const u8,
    smtp: []const u8,
    secret: []const u8,
};

pub fn reason(e: anyerror) []const u8 {
    return switch (e) {
        error.Denied => "断られました(パスワードか許可が切れています。ame-fumi login でつなぎ直してください)",
        error.BadCert => "サーバーの証明書を確かめられないので、やめました",
        error.NoStartTls => "サーバーが暗号に対応していないので、やめました",
        error.NoName, error.NoRoute, error.Offline, error.SendFailed, error.ReceiveFailed, error.Handshake, error.NoYatagarasu => "つながりません",
        error.TooBig => "大きすぎます",
        error.Gone => "ほかの端末で動かされたか、消されています",
        error.NoTrash => "ゴミ箱の箱が見つかりません",
        error.BadRecipient => "宛先を断られました",
        error.BadText => "使えない文字が入っています",
        error.Refused => "サーバーに断られました",
        error.Unsure => "途中で切れたので、送れたか分かりません。送り直す前に「送信済み」か相手に確かめてください",
        else => "サーバーの返事が読めません",
    };
}

/// 行と、決まった長さのバイト列を読む(IMAP と SMTP で共通)
pub const Wire = struct {
    a: A,
    c: tls.Conn,
    buf: [16384]u8 = undefined,
    from: usize = 0,
    to: usize = 0,

    /// "名前:番号" へ。暗号が要るのにできなければ error
    pub fn open(a: A, where: []const u8) !Wire {
        const s = std.mem.lastIndexOfScalar(u8, where, ':') orelse return error.NoName;
        const port = std.fmt.parseInt(u16, where[s + 1 ..], 10) catch return error.NoName;
        var w = Wire{ .a = a, .c = try tls.Conn.open(a, where[0..s], port, 15) };
        errdefer w.c.close();
        w.c.patience(45);
        if (port == 993 or port == 465) try w.c.secure(a, where[0..s]);
        return w;
    }
    fn host(where: []const u8) []const u8 {
        return where[0 .. std.mem.lastIndexOfScalar(u8, where, ':') orelse where.len];
    }
    /// 暗号なしで秘密を送ってよい相手か
    pub fn local(where: []const u8) bool {
        return std.mem.eql(u8, host(where), "127.0.0.1");
    }
    pub fn secure(w: *Wire, where: []const u8) !void {
        // 切り替えの前に届いた余りは、途中で混ぜられたもの
        if (w.from != w.to) return error.NoStartTls;
        try w.c.secure(w.a, host(where));
    }
    fn fill(w: *Wire) !void {
        if (w.from < w.to) return;
        w.from = 0;
        w.to = 0;
        w.to = try w.c.read(&w.buf);
        if (w.to == 0) return error.Offline;
    }
    pub fn line(w: *Wire, o: *std.ArrayList(u8)) !void {
        while (true) {
            try w.fill();
            const s = w.buf[w.from..w.to];
            const e = std.mem.indexOfScalar(u8, s, '\n');
            const n = if (e) |x| x + 1 else s.len;
            if (o.items.len + n > MAX_REPLY) return error.TooBig;
            try o.appendSlice(s[0..n]);
            w.from += n;
            if (e != null) return;
        }
    }
    fn exact(w: *Wire, o: *std.ArrayList(u8), n: usize) !void {
        if (n > MAX_REPLY or o.items.len + n > MAX_REPLY) return error.TooBig;
        const end = o.items.len + n;
        while (o.items.len < end) {
            try w.fill();
            const k = @min(end - o.items.len, w.to - w.from);
            try o.appendSlice(w.buf[w.from..][0..k]);
            w.from += k;
        }
    }
};

pub fn b64(a: A, s: []const u8) ![]const u8 {
    return google.b64(a, std.base64.standard.Encoder, s);
}
pub fn xoauth(a: A, acc: Account) ![]const u8 {
    const token = try google.token(a, acc.secret);
    return b64(a, try std.fmt.allocPrint(a, "user={s}\x01auth=Bearer {s}\x01\x01", .{ acc.user, token }));
}

pub const Msg = struct {
    uid: u32,
    seen: bool = false,
    star: bool = false,
    replied: bool = false,
    date: i64 = 0,
    subject: []const u8 = "",
    from: []const imap.Addr = &.{},
    reply: []const imap.Addr = &.{},
    to: []const imap.Addr = &.{},
    cc: []const imap.Addr = &.{},
    id: []const u8 = "",
    irt: []const u8 = "",
    parts: []const imap.Part = &.{},
};
pub fn newer(_: void, x: Msg, y: Msg) bool {
    return if (x.date != y.date) x.date > y.date else x.uid > y.uid;
}
pub const Folder = struct { raw: []const u8, name: []const u8, role: imap.Role };

pub const Client = struct {
    w: Wire,
    n: u32 = 0,
    can_move: bool = false,
    can_idle: bool = false,
    /// 今開いている箱
    box: []const u8 = "",
    validity: u32 = 0,
    exists: u32 = 0,

    const Reply = struct { values: []const []const imap.Value, code: []const u8 };

    pub fn open(gpa: A, a: A, acc: Account) !Client {
        var c = Client{ .w = try Wire.open(gpa, acc.imap) };
        errdefer c.w.c.close();
        var hello = std.ArrayList(u8).init(a);
        try c.w.line(&hello);
        if (!std.mem.startsWith(u8, hello.items, "* OK")) return error.Refused;
        if (c.w.c.ssl == null and !Wire.local(acc.imap)) {
            _ = c.cmd(a, "STARTTLS", .{}) catch return error.NoStartTls;
            try c.w.secure(acc.imap);
        }
        if (acc.kind == .google) {
            _ = c.cmd(a, "AUTHENTICATE XOAUTH2 {s}", .{try xoauth(a, acc)}) catch |e| return if (e == error.Refused) error.Denied else e;
        } else {
            var q = std.ArrayList(u8).init(a);
            defer std.crypto.utils.secureZero(u8, q.items);
            try imap.quote(q.writer(), if (acc.login.len > 0) acc.login else acc.user);
            try q.append(' ');
            try imap.quote(q.writer(), acc.secret);
            _ = c.cmd(a, "LOGIN {s}", .{q.items}) catch |e| return if (e == error.Refused) error.Denied else e;
        }
        // できることは、名乗った後に変わる
        for ((try c.cmd(a, "CAPABILITY", .{})).values) |v| for (v) |x| {
            if (x.is("MOVE")) c.can_move = true;
            if (x.is("IDLE")) c.can_idle = true;
        };
        return c;
    }

    pub fn close(c: *Client) void {
        c.w.a.free(c.box);
        c.w.c.close();
    }

    /// 1 つの返事(中の生のバイト列も含めて)
    fn reply(c: *Client, a: A) ![]const u8 {
        var o = std.ArrayList(u8).init(a);
        while (true) {
            const at = o.items.len;
            try c.w.line(&o);
            const n = imap.literal(o.items[at..]) orelse return o.items;
            try c.w.exact(&o, n);
        }
    }

    fn cmd(c: *Client, a: A, comptime fmt: []const u8, args: anytype) !Reply {
        c.n += 1;
        const tag = try std.fmt.allocPrint(a, "A{d} ", .{c.n});
        const s = try std.fmt.allocPrint(a, "{s}" ++ fmt ++ "\r\n", .{tag} ++ args);
        defer std.crypto.utils.secureZero(u8, s);
        try c.w.c.write(s);
        return c.finish(a, tag);
    }

    fn finish(c: *Client, a: A, tag: []const u8) !Reply {
        var out = std.ArrayList([]const imap.Value).init(a);
        var code: []const u8 = "";
        while (true) {
            const r = try c.reply(a);
            if (std.mem.startsWith(u8, r, "+")) {
                // 許可を断られたときの説明。空の行を返すと、断りの返事が来る
                try c.w.c.write("\r\n");
                continue;
            }
            const mine = std.mem.startsWith(u8, r, tag);
            const rest = if (mine) r[tag.len..] else if (std.mem.startsWith(u8, r, "* ")) r[2..] else return error.BadReply;
            const word = rest[0 .. std.mem.indexOfAny(u8, rest, " \r\n") orelse rest.len];
            if (std.ascii.eqlIgnoreCase(word, "OK") or std.ascii.eqlIgnoreCase(word, "NO") or std.ascii.eqlIgnoreCase(word, "BAD") or std.ascii.eqlIgnoreCase(word, "BYE")) {
                if (std.mem.indexOf(u8, rest, "[UIDVALIDITY ")) |p| {
                    const v = rest[p + 13 ..];
                    c.validity = std.fmt.parseInt(u32, v[0 .. std.mem.indexOfScalar(u8, v, ']') orelse 0], 10) catch 0;
                }
                if (!mine) {
                    if (std.ascii.eqlIgnoreCase(word, "BYE")) return error.Offline;
                    continue;
                }
                code = rest;
                if (!std.ascii.eqlIgnoreCase(word, "OK")) return error.Refused;
                return .{ .values = out.items, .code = code };
            }
            const v = try imap.parse(a, rest);
            c.count(v);
            try out.append(v);
        }
    }

    /// 箱の中の数が変わった知らせ
    fn count(c: *Client, v: []const imap.Value) void {
        if (v.len != 2) return;
        if (v[1].is("EXISTS")) c.exists = v[0].num();
        if (v[1].is("EXPUNGE")) c.exists -|= 1;
    }

    pub fn folders(c: *Client, a: A) ![]Folder {
        var out = std.ArrayList(Folder).init(a);
        for ((try c.cmd(a, "LIST \"\" \"*\"", .{})).values) |v| {
            if (v.len < 4 or !v[0].is("LIST") or out.items.len >= 300) continue;
            const raw = v[3].text();
            const role = imap.role(v[1], raw) orelse continue;
            // 同じ役目が 2 つあれば、2 つ目からはただの箱
            const dup = role != .other and for (out.items) |o| {
                if (o.role == role) break true;
            } else false;
            try out.append(.{ .raw = raw, .name = try imap.boxName(a, raw), .role = if (dup) .other else role });
        }
        std.mem.sort(Folder, out.items, {}, struct {
            fn lt(_: void, x: Folder, y: Folder) bool {
                return if (x.role != y.role) @intFromEnum(x.role) < @intFromEnum(y.role) else std.mem.lessThan(u8, x.name, y.name);
            }
        }.lt);
        return out.items;
    }

    pub fn select(c: *Client, a: A, raw: []const u8) !void {
        if (std.mem.eql(u8, c.box, raw)) {
            _ = try c.cmd(a, "NOOP", .{});
            return;
        }
        c.w.a.free(c.box);
        c.box = "";
        c.exists = 0;
        c.validity = 0;
        var q = std.ArrayList(u8).init(a);
        try imap.quote(q.writer(), raw);
        _ = c.cmd(a, "SELECT {s}", .{q.items}) catch |e| return if (e == error.Refused) error.Gone else e;
        c.box = try c.w.a.dupe(u8, raw);
    }

    /// 新しい方から want 通ぶんの一覧。have にあるものは、印だけを取り直す
    pub fn list(c: *Client, a: A, want: u32, have: []const Msg) ![]Msg {
        var out = std.ArrayList(Msg).init(a);
        if (c.exists == 0) return out.items;
        var need = std.ArrayList(u8).init(a);
        var n: usize = 0;
        for ((try c.cmd(a, "FETCH {d}:* (UID FLAGS)", .{@max(1, c.exists -| (want - 1))})).values) |v| {
            const uid = fetched(v) orelse continue;
            for (have) |h| {
                if (h.uid != uid) continue;
                var m = h;
                marks(&m, v[2]);
                try out.append(m);
                break;
            } else {
                if (n > 0) try need.append(',');
                try need.writer().print("{d}", .{uid});
                n += 1;
            }
        }
        if (n > 0) for ((try c.cmd(a, "UID FETCH {s} " ++ HEAD, .{need.items})).values) |v| {
            if (try head(a, v)) |m| try out.append(m);
        };
        std.mem.sort(Msg, out.items, {}, newer);
        return out.items;
    }

    const HEAD = "(UID FLAGS INTERNALDATE ENVELOPE BODYSTRUCTURE)";
    fn head(a: A, v: []const imap.Value) !?Msg {
        const uid = fetched(v) orelse return null;
        const e = try imap.envelope(a, imap.get(v[2], "ENVELOPE"));
        const came = std.mem.trim(u8, try internal(a, imap.get(v[2], "INTERNALDATE").text()), " ");
        var m = Msg{ .uid = uid, .date = lib.mail.date(came) orelse e.date, .subject = e.subject, .from = e.from, .reply = e.reply, .to = e.to, .cc = e.cc, .id = e.id, .irt = e.irt, .parts = try imap.parts(a, imap.get(v[2], "BODYSTRUCTURE")) };
        marks(&m, v[2]);
        return m;
    }
    fn fetched(v: []const imap.Value) ?u32 {
        if (v.len < 3 or !v[1].is("FETCH")) return null;
        const uid = imap.get(v[2], "UID").num();
        return if (uid == 0) null else uid;
    }
    fn marks(m: *Msg, v: imap.Value) void {
        m.seen = false;
        m.star = false;
        m.replied = false;
        for (imap.get(v, "FLAGS").items()) |f| {
            if (f.is("\\Seen")) m.seen = true;
            if (f.is("\\Flagged")) m.star = true;
            if (f.is("\\Answered")) m.replied = true;
        }
    }
    /// "25-Dec-2026 09:30:05 +0900" の - を空白に(時差の - は残す)
    fn internal(a: A, s: []const u8) ![]const u8 {
        const o = try a.dupe(u8, s);
        if (o.len > 12) std.mem.replaceScalar(u8, o[0..11], '-', ' ');
        return o;
    }

    pub fn unseen(c: *Client, a: A) !u32 {
        var n: u32 = 0;
        for ((try c.cmd(a, "SEARCH UNSEEN", .{})).values) |v| if (v.len > 0 and v[0].is("SEARCH")) {
            n += @intCast(v.len - 1);
        };
        return n;
    }

    /// 文字で探す(サーバーに頼む)。見つかったものを新しい方から 100 通まで
    pub fn search(c: *Client, a: A, words: []const u8) ![]Msg {
        c.n += 1;
        const tag = try std.fmt.allocPrint(a, "A{d} ", .{c.n});
        try c.w.c.write(try std.fmt.allocPrint(a, "{s}UID SEARCH CHARSET UTF-8 TEXT {{{d}}}\r\n", .{ tag, words.len }));
        const go = try c.reply(a);
        if (!std.mem.startsWith(u8, go, "+")) return error.Refused;
        try c.w.c.write(try std.fmt.allocPrint(a, "{s}\r\n", .{words}));
        var uids = std.ArrayList(u32).init(a);
        for ((try c.finish(a, tag)).values) |v| if (v.len > 0 and v[0].is("SEARCH")) for (v[1..]) |x| if (x.num() > 0) try uids.append(x.num());
        std.mem.sort(u32, uids.items, {}, std.sort.desc(u32));
        if (uids.items.len == 0) return &.{};
        var set = std.ArrayList(u8).init(a);
        for (uids.items[0..@min(100, uids.items.len)], 0..) |u, i| try set.writer().print("{s}{d}", .{ if (i > 0) "," else "", u });
        var out = std.ArrayList(Msg).init(a);
        for ((try c.cmd(a, "UID FETCH {s} " ++ HEAD, .{set.items})).values) |v| if (try head(a, v)) |m| try out.append(m);
        std.mem.sort(Msg, out.items, {}, newer);
        return out.items;
    }

    /// 本文か添付 1 つ(ほどいたもの)。読んだ印は付けない
    pub fn part(c: *Client, a: A, uid: u32, p: imap.Part, max: usize) ![]const u8 {
        for (p.id) |ch| if (!std.ascii.isDigit(ch) and ch != '.') return error.BadReply;
        for ((try c.cmd(a, "UID FETCH {d} (UID BODY.PEEK[{s}]<0.{d}>)", .{ uid, p.id, max })).values) |v| {
            if ((fetched(v) orelse continue) != uid) continue;
            const l = v[2].items();
            var i: usize = 0;
            while (i + 1 < l.len) : (i += 2) if (std.ascii.startsWithIgnoreCase(l[i].text(), "BODY[")) return lib.mail.unpack(a, p.enc, l[i + 1].text());
        }
        return error.Gone;
    }

    /// 見せる本文
    pub fn body(c: *Client, a: A, m: Msg) !lib.mail.Doc {
        var text = std.ArrayList(u8).init(a);
        var links = std.ArrayList(lib.mail.Link).init(a);
        for (m.parts) |p| {
            if (!p.body or text.items.len > 2 << 20) continue;
            const s = try lib.mail.decode(a, p.charset, try c.part(a, m.uid, p, 4 << 20), true);
            const d = if (std.mem.eql(u8, p.mime, "text/html")) try lib.mail.html(a, s) else try lib.mail.plain(a, s);
            if (d.text.len == 0) continue;
            if (text.items.len > 0) try text.appendSlice("\n\n");
            const at: u32 = @intCast(text.items.len);
            try text.appendSlice(d.text);
            for (d.links) |l| try links.append(.{ .from = l.from + at, .to = l.to + at, .url = l.url });
        }
        return .{ .text = text.items, .links = links.items };
    }

    pub fn mark(c: *Client, a: A, uid: u32, flag: enum { Seen, Flagged, Answered }, on: bool) !void {
        _ = try c.cmd(a, "UID STORE {d} {s}FLAGS.SILENT (\\{s})", .{ uid, if (on) "+" else "-", @tagName(flag) });
    }

    pub fn move(c: *Client, a: A, uid: u32, to: []const u8) !void {
        var q = std.ArrayList(u8).init(a);
        try imap.quote(q.writer(), to);
        if (c.can_move) {
            _ = try c.cmd(a, "UID MOVE {d} {s}", .{ uid, q.items });
            return;
        }
        // 写せたときだけ、元を消す。UID EXPUNGE に対応していなければ、消す印だけが残る(ほかのメールは巻き込まない)
        _ = try c.cmd(a, "UID COPY {d} {s}", .{ uid, q.items });
        _ = try c.cmd(a, "UID STORE {d} +FLAGS.SILENT (\\Deleted)", .{uid});
        _ = c.cmd(a, "UID EXPUNGE {d}", .{uid}) catch |e| if (e != error.Refused) return e;
    }

    /// 新着の知らせを待ち始める。止めるときは idleEnd
    pub fn idleStart(c: *Client, a: A) !void {
        c.n += 1;
        try c.w.c.write(try std.fmt.allocPrint(a, "A{d} IDLE\r\n", .{c.n}));
        const r = try c.reply(a);
        if (!std.mem.startsWith(u8, r, "+")) return error.Refused;
    }
    /// 待っている間に届いたものを読む。一覧に関わる知らせなら true
    pub fn idleRead(c: *Client, a: A) !bool {
        var hit = false;
        while (true) {
            const r = try c.reply(a);
            if (std.mem.startsWith(u8, r, "* BYE")) return error.Offline;
            if (std.mem.startsWith(u8, r, "* ")) {
                const v = try imap.parse(a, r[2..]);
                c.count(v);
                if (v.len >= 2 and (v[1].is("EXISTS") or v[1].is("EXPUNGE") or v[1].is("FETCH"))) hit = true;
            }
            if (!c.waiting()) return hit;
        }
    }
    /// 読み残しがある(poll では分からない)
    pub fn waiting(c: *Client) bool {
        return c.w.from < c.w.to or c.w.c.pending();
    }
    pub fn idleEnd(c: *Client, a: A) !void {
        const tag = try std.fmt.allocPrint(a, "A{d} ", .{c.n});
        try c.w.c.write("DONE\r\n");
        _ = try c.finish(a, tag);
    }

    /// 箱に置く(送ったものの控え)
    pub fn append(c: *Client, a: A, raw: []const u8, eml: []const u8) !void {
        var q = std.ArrayList(u8).init(a);
        try imap.quote(q.writer(), raw);
        c.n += 1;
        const tag = try std.fmt.allocPrint(a, "A{d} ", .{c.n});
        try c.w.c.write(try std.fmt.allocPrint(a, "{s}APPEND {s} (\\Seen) {{{d}}}\r\n", .{ tag, q.items, eml.len }));
        const go = try c.reply(a);
        if (!std.mem.startsWith(u8, go, "+")) return error.Refused;
        try c.w.c.write(eml);
        try c.w.c.write("\r\n");
        _ = try c.finish(a, tag);
    }
};
