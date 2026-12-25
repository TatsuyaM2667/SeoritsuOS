// ame-fumi: メールを読む・送る(IMAP / SMTP)。名前は「文(ふみ)」から。
//
//   ame-fumi                              窓を開く
//   ame-fumi login icloud|google|gmail    つなぐ(中で聞く。パスワードは画面に出ない)
//   ame-fumi login imap IMAP SMTP         ほかのサーバー(例: imap.example.org:993 smtp.example.org:465)
//   ame-fumi logout [メールアドレス]       やめる(省くと全部)。しまった秘密と、覚えたメールも消す
//   ame-fumi accounts                     つないでいるもの
//   ame-fumi sync                         受信箱を取り直す(ダッシュボードが使う。結果は ~/.cache/ame-shell/mail.json)
//   ame-fumi list [件数]                   覚えている受信箱
//
// 安全: 証明書を確かめられないサーバーとは話さない。HTML は文字だけにし、外の画像やスクリプトは読まない。
// 秘密は鍵束(cmd/secrets.zig)にだけ置く。OS ごとに違うもの(窓・字・クリップボード)は src/platform/fumi_*.zig にあり、
// ビルドする OS のものだけが入る。
// 終了コード: 0 できた / 1 使い方・設定 / 2 つながらない / 3 つなぎ直しが要る
const std = @import("std");
const lib = @import("ame_lib");
const secrets = @import("cmd/secrets.zig");
const google = @import("cmd/google.zig");
const cl = @import("fumi/client.zig");
const store = @import("fumi/store.zig");
const prompt = google.prompt;

const SERVICE = "ame-fumi";
const A = std.mem.Allocator;

fn fail(code: u8, comptime fmt: []const u8, args: anytype) noreturn {
    std.io.getStdErr().writer().print("ame-fumi: " ++ fmt ++ "\n", args) catch {};
    std.process.exit(code);
}
fn say(comptime fmt: []const u8, args: anytype) void {
    std.io.getStdOut().writer().print(fmt ++ "\n", args) catch {};
}
fn usage() noreturn {
    std.io.getStdErr().writeAll("使い方: ame-fumi | login icloud|google|gmail | login imap 名前:番号 名前:番号 | logout [メールアドレス] | accounts | sync | list [件数]\n") catch {};
    std.process.exit(1);
}

// ---------------- 文字コード(libc の iconv) ----------------

extern "c" fn iconv_open(to: [*:0]const u8, from: [*:0]const u8) usize;
extern "c" fn iconv(cd: usize, in: ?*[*]const u8, in_left: ?*usize, out: ?*[*]u8, out_left: ?*usize) usize;
extern "c" fn iconv_close(cd: usize) c_int;

/// 読めない所は U+FFFD にして続ける。知らない文字コードは null
fn convert(a: A, charset: []const u8, s: []const u8) ?[]u8 {
    if (charset.len > 40) return null;
    for (charset) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_' and ch != '.') return null;
    var b: [48]u8 = undefined;
    // 日本語の Windows の ISO-2022-JP・Shift_JIS は、同じ名前で少し広い字を使う
    const eq = std.ascii.eqlIgnoreCase;
    const name = if (std.ascii.startsWithIgnoreCase(charset, "iso-2022-jp") or std.ascii.startsWithIgnoreCase(charset, "cp5022")) "ISO-2022-JP" else if (eq(charset, "shift_jis") or eq(charset, "x-sjis") or eq(charset, "sjis") or eq(charset, "windows-31j")) "CP932" else if (eq(charset, "ks_c_5601-1987")) "EUC-KR" else if (eq(charset, "gb2312") or eq(charset, "gbk")) "GB18030" else charset;
    const cd = iconv_open("UTF-8", std.fmt.bufPrintZ(&b, "{s}", .{name}) catch return null);
    if (cd == std.math.maxInt(usize)) return null;
    defer _ = iconv_close(cd);
    const out = a.alloc(u8, s.len * 4 + 16) catch return null;
    var ip = s.ptr;
    var il = s.len;
    var op = out.ptr;
    var ol = out.len;
    while (il > 0) {
        if (iconv(cd, &ip, &il, &op, &ol) != std.math.maxInt(usize)) break;
        if (il == 0 or ol < 8) break;
        @memcpy(op[0..3], "\u{FFFD}");
        op += 3;
        ol -= 3;
        ip += 1;
        il -= 1;
    }
    return out[0 .. out.len - ol];
}

// ---------------- つなぎ先 ----------------

fn accounts(a: A) ![]cl.Account {
    var kr = secrets.Keyring.open(a) catch fail(1, "鍵束(ame-keyring)につながりません", .{});
    defer kr.close();
    var out = std.ArrayList(cl.Account).init(a);
    for (try kr.search(&.{.{ "service", SERVICE }})) |it| {
        var x = cl.Account{ .user = "", .imap = "", .smtp = "", .secret = it.secret };
        for (it.attrs) |at| {
            if (std.mem.eql(u8, at[0], "kind")) x.kind = std.meta.stringToEnum(cl.Kind, at[1]) orelse .imap;
            inline for (.{ "user", "login", "name", "imap", "smtp" }) |n| if (std.mem.eql(u8, at[0], n)) {
                @field(x, n) = at[1];
            };
        }
        if (x.user.len > 0 and x.imap.len > 0) try out.append(x);
    }
    std.mem.sort(cl.Account, out.items, {}, struct {
        fn lt(_: void, p: cl.Account, q: cl.Account) bool {
            return std.mem.lessThan(u8, p.user, q.user);
        }
    }.lt);
    return out.items;
}

fn login(gpa: A, a: A, args: []const []const u8) !void {
    const eq = std.mem.eql;
    const what = if (args.len > 0) args[0] else usage();
    var acc = cl.Account{ .user = "", .imap = "", .smtp = "", .secret = "" };
    if (eq(u8, what, "icloud")) {
        acc.kind = .icloud;
        acc.imap = "imap.mail.me.com:993";
        acc.smtp = "smtp.mail.me.com:587";
    } else if (eq(u8, what, "google") or eq(u8, what, "gmail")) {
        if (eq(u8, what, "google")) acc.kind = .google;
        acc.imap = "imap.gmail.com:993";
        acc.smtp = "smtp.gmail.com:465";
    } else if (eq(u8, what, "imap") and args.len == 3) {
        acc.imap = args[1];
        acc.smtp = args[2];
    } else usage();
    acc.user = prompt(a, "メールアドレス: ", false);
    if (!@import("fumi/send.zig").valid(acc.user)) fail(1, "メールアドレスの形が変です", .{});
    acc.name = google.ask(a, "差出人に出す名前(空でもよい): ", false);
    if (acc.kind == .google) {
        acc.secret = google.login(a, acc.user, "https://mail.google.com/") catch |e| fail(if (e == error.Denied) 3 else 2, "Google: {s}", .{cl.reason(e)});
    } else {
        if (acc.kind == .icloud) say("Apple Account のパスワードではなく、account.apple.com で作る「アプリ用パスワード」を入れてください。", .{});
        if (eq(u8, what, "gmail")) say("Google のパスワードではなく、myaccount.google.com/apppasswords で作る「アプリ パスワード」を入れてください(2 段階認証が要ります)。", .{});
        acc.secret = prompt(a, "パスワード(画面に出ません): ", true);
        // Google の画面は 4 文字ごとに空白を入れて見せる
        if (eq(u8, what, "gmail")) acc.secret = try std.mem.replaceOwned(u8, a, acc.secret, " ", "");
    }
    // しまう前に、本当につながるか確かめる。iCloud は @ より前だけを名乗ることがある
    acc.login = acc.user;
    var c = cl.Client.open(gpa, a, acc) catch |e| blk: {
        if (e == error.Denied and acc.kind == .icloud) {
            acc.login = acc.user[0..std.mem.lastIndexOfScalar(u8, acc.user, '@').?];
            break :blk cl.Client.open(gpa, a, acc) catch |e2| fail(if (e2 == error.Denied) 3 else 2, "{s}", .{cl.reason(e2)});
        }
        fail(if (e == error.Denied) 3 else 2, "{s}", .{if (e == error.Denied) "断られました。メールアドレスとパスワードを確かめてください" else cl.reason(e)});
    };
    c.close();
    var kr = secrets.Keyring.open(a) catch fail(1, "鍵束(ame-keyring)につながりません", .{});
    defer kr.close();
    // 名前だけ変えてつなぎ直しても、2 つにならないように
    for (try kr.search(&.{ .{ "service", SERVICE }, .{ "user", acc.user } })) |it| try kr.delete(it.path);
    try kr.put(try std.fmt.allocPrint(a, "メール({s})", .{acc.user}), &.{ .{ "service", SERVICE }, .{ "kind", @tagName(acc.kind) }, .{ "user", acc.user }, .{ "login", acc.login }, .{ "name", acc.name }, .{ "imap", acc.imap }, .{ "smtp", acc.smtp } }, acc.secret);
    say("つなぎました。受信箱を取っています…", .{});
    std.process.exit(try sync(gpa, a));
}

fn hubWith(gpa: A, a: A) !*store.Hub {
    const h = try gpa.create(store.Hub);
    h.* = try store.Hub.init(gpa);
    try h.add(try accounts(a));
    return h;
}

/// 受信箱だけを、つなぎ先ごとに同時に取り直す
fn sync(gpa: A, a: A) !u8 {
    const h = try hubWith(gpa, a);
    const ths = try a.alloc(std.Thread, h.accts.len);
    for (h.accts, ths) |s, *t| t.* = try std.Thread.spawn(.{ .stack_size = 2 << 20 }, store.Acct.once, .{s});
    for (ths) |t| t.join();
    h.lock.lock();
    defer h.lock.unlock();
    try h.summary(a);
    var code: u8 = 0;
    for (h.accts) |s| {
        if (s.err.len > 0) {
            say("{s}: {s}", .{ s.acc.user, s.err });
            code = 2;
        } else if (s.byRole(.inbox)) |b| say("{s}: 未読 {d} 通", .{ s.acc.user, b.unseen });
    }
    return code;
}

fn logout(gpa: A, a: A, who: ?[]const u8) !void {
    const h = try hubWith(gpa, a);
    var kr = secrets.Keyring.open(a) catch fail(1, "鍵束(ame-keyring)につながりません", .{});
    defer kr.close();
    var n: usize = 0;
    for (h.accts) |s| {
        if (who) |w| if (!std.mem.eql(u8, w, s.acc.user)) continue;
        for (try kr.search(&.{ .{ "service", SERVICE }, .{ "user", s.acc.user } })) |it| try kr.delete(it.path);
        s.forget(a);
        n += 1;
    }
    const left = try hubWith(gpa, a);
    try left.summary(a);
    say("{d} 件外しました", .{n});
}

fn list(gpa: A, a: A, n: usize) !void {
    const h = try hubWith(gpa, a);
    for (h.accts) |s| {
        const b = s.byRole(.inbox) orelse continue;
        say("{s}(未読 {d})", .{ s.acc.user, b.unseen });
        for (b.msgs[0..@min(n, b.msgs.len)]) |m| say("  {s} {s}  {s}", .{ if (m.seen) " " else "●", if (m.from.len == 0) "" else if (m.from[0].name.len > 0) m.from[0].name else m.from[0].addr, m.subject });
    }
}

pub fn main() !void {
    const gpa = std.heap.c_allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    const a = arena.allocator();
    lib.mail.convert = convert;
    const args = (try std.process.argsAlloc(a))[1..];
    const eq = std.mem.eql;
    if (args.len == 0) {
        const h = try hubWith(gpa, a);
        return @import("fumi/view.zig").run(gpa, h);
    }
    const cmd = args[0];
    if (eq(u8, cmd, "login")) try login(gpa, a, args[1..]) else if (eq(u8, cmd, "logout")) try logout(gpa, a, if (args.len > 1) args[1] else null) else if (eq(u8, cmd, "accounts")) {
        for (try accounts(a)) |x| say("{s}  {s}", .{ @tagName(x.kind), x.user });
    } else if (eq(u8, cmd, "sync")) std.process.exit(try sync(gpa, a)) else if (eq(u8, cmd, "list")) {
        try list(gpa, a, if (args.len > 1) std.fmt.parseInt(usize, args[1], 10) catch usage() else 20);
    } else usage();
}

test {
    _ = @import("fumi/client.zig");
    _ = @import("fumi/store.zig");
    _ = @import("fumi/send.zig");
    _ = @import("fumi/canvas.zig");
    _ = @import("fumi/edit.zig");
    _ = @import("fumi/view.zig");
}

test "日本語の文字コード" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    lib.mail.convert = convert;
    try std.testing.expectEqualStrings("日本", try lib.mail.decode(a, "ISO-2022-JP", "\x1b$BF|K\\\x1b(B", false));
    try std.testing.expectEqualStrings("日本", try lib.mail.decode(a, "Shift_JIS", "\x93\xfa\x96\x7b", false));
    try std.testing.expectEqualStrings("日本", try lib.mail.decode(a, "euc-jp", "\xc6\xfc\xcb\xdc", false));
    // 名乗らない昔のメール
    try std.testing.expectEqualStrings("日本", try lib.mail.decode(a, "", "\x1b$BF|K\\\x1b(B", false));
    try std.testing.expectEqualStrings("日本", try lib.mail.header(a, "=?ISO-2022-JP?B?GyRCRnxLXBsoQg==?="));
    try std.testing.expect(convert(a, "no-such", "x") == null);
}
