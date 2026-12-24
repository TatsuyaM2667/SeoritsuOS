// ame-cal: Google・iCloud などのカレンダーの予定を取ってくる(CalDAV。読むだけ)。
//
//   ame-cal login google|icloud           つなぐ(中で聞く。パスワードは画面に出ない)
//   ame-cal login caldav https://…        ほかの CalDAV(Nextcloud など)
//   ame-cal logout [メールアドレス]        つなぐのをやめる(省くと全部)。しまった秘密も消す
//   ame-cal accounts                      つないでいるもの
//   ame-cal sync [--json]                 取り直して ~/.cache/ame-shell/calendar.json(0600)に置く
//   ame-cal [日数] / ame-cal --json       覚えている予定(つながっていなくても見られる)
//
// 秘密(iCloud のアプリ用パスワード・Google の更新用の合言葉)は鍵束(secrets.zig)にだけ置き、
// コマンドラインにも出さない(ame-yatagarasu へは標準入力で渡す)。送り先は https の決まったサーバーだけ。
// 終了コード: 0 できた / 1 使い方・設定 / 2 つながらない(前の予定は残る) / 3 つなぎ直しが要る(許可が切れた)
const std = @import("std");
const ical = @import("ame_lib").ical;
const secrets = @import("secrets.zig");

const SERVICE = "ame-cal";
const DAY = 86400;
/// 取ってくる範囲(今日から)
const PAST = 62 * DAY;
const AHEAD = 400 * DAY;
const MAX_EVENTS = 2000;

const Kind = enum { google, icloud, caldav };
const Account = struct { kind: Kind, user: []const u8, url: []const u8, secret: []const u8 };
/// 覚えておく形。s・e = 世界時の秒、d = 終日、t = 名前、p = 場所、c = カレンダー、k = 色(0xRRGGBB)、a = つなぎ先
const Ev = struct { s: i64, e: i64, d: bool, t: []const u8, p: []const u8, c: []const u8, k: u32, a: []const u8 };
const Cache = struct { synced: i64 = 0, accounts: u32 = 0, @"error": []const u8 = "", events: []const Ev = &.{} };

fn fail(code: u8, comptime fmt: []const u8, args: anytype) noreturn {
    std.io.getStdErr().writer().print("ame-cal: " ++ fmt ++ "\n", args) catch {};
    std.process.exit(code);
}
fn say(comptime fmt: []const u8, args: anytype) void {
    std.io.getStdOut().writer().print(fmt ++ "\n", args) catch {};
}

// ---------------- 時刻(時差は libc の時刻帯のデータに任せる) ----------------

const Tm = extern struct { sec: c_int = 0, min: c_int = 0, hour: c_int = 0, mday: c_int = 0, mon: c_int = 0, year: c_int = 0, wday: c_int = 0, yday: c_int = 0, isdst: c_int = -1, gmtoff: c_long = 0, zone: ?[*:0]const u8 = null };
extern "c" fn mktime(tm: *Tm) i64;
extern "c" fn localtime_r(t: *const i64, out: *Tm) ?*Tm;
extern "c" fn tzset() void;
extern "c" fn setenv(k: [*:0]const u8, v: [*:0]const u8, over: c_int) c_int;
extern "c" fn unsetenv(k: [*:0]const u8) c_int;

var home_tz: ?[:0]const u8 = null;
var cur_tz: [96]u8 = undefined;
var cur_len: usize = 0;

/// 時刻帯を切り替える(null・知らない名前 = この PC のもの)
fn useTz(want: ?[]const u8) void {
    const name = if (want) |n| (if (knownTz(n)) n else "") else "";
    if (std.mem.eql(u8, name, cur_tz[0..cur_len])) return;
    @memcpy(cur_tz[0..name.len], name);
    cur_len = name.len;
    var b: [97]u8 = undefined;
    if (name.len > 0) {
        _ = setenv("TZ", (std.fmt.bufPrintZ(&b, "{s}", .{name}) catch return).ptr, 1);
    } else if (home_tz) |h| {
        _ = setenv("TZ", h.ptr, 1);
    } else _ = unsetenv("TZ");
    tzset();
}

fn knownTz(n: []const u8) bool {
    if (n.len == 0 or n.len > cur_tz.len or n[0] == '/' or std.mem.indexOf(u8, n, "..") != null) return false;
    for (n) |ch| if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "/_+-", ch) == null) return false;
    var b: [160]u8 = undefined;
    std.fs.accessAbsolute(std.fmt.bufPrint(&b, "/usr/share/zoneinfo/{s}", .{n}) catch return false, .{}) catch return false;
    return true;
}

fn toUnix(tz: ?[]const u8, civ: ical.Civil) i64 {
    if (tz) |z| if (std.mem.eql(u8, z, "UTC")) return civ.days * DAY + civ.sec;
    useTz(tz);
    const d = ical.civilFromDays(civ.days);
    var tm = Tm{ .year = @intCast(std.math.clamp(d.y - 1900, -1900, 8000)), .mon = @intCast(d.m - 1), .mday = @intCast(d.d), .hour = @intCast(@divFloor(civ.sec, 3600)), .min = @intCast(@divFloor(@mod(civ.sec, 3600), 60)), .sec = @intCast(@mod(civ.sec, 60)) };
    return mktime(&tm);
}

fn local(t: i64) Tm {
    useTz(null);
    var tm = Tm{};
    _ = localtime_r(&t, &tm);
    return tm;
}

// ---------------- 通信 ----------------

const Res = struct { code: u16, body: []const u8 };

/// ame-yatagarasu の設定(-K -)の値: " と \ を逃がす。改行は入れられない
fn quoted(w: anytype, name: []const u8, v: []const u8) !void {
    try w.print("{s} = \"", .{name});
    for (v) |ch| {
        if (ch < 0x20) return error.BadValue;
        if (ch == '"' or ch == '\\') try w.writeByte('\\');
        try w.writeByte(ch);
    }
    try w.writeAll("\"\n");
}

fn http(a: std.mem.Allocator, method: []const u8, url: []const u8, headers: []const []const u8, body: []const u8) !Res {
    var conf = std.ArrayList(u8).init(a);
    const w = conf.writer();
    try quoted(w, "url", url);
    try quoted(w, "request", method);
    for (headers) |h| try quoted(w, "header", h);
    if (body.len > 0) try quoted(w, "data-binary", body);
    var ch = std.process.Child.init(&.{ "ame-yatagarasu", "-s", "--compressed", "--max-time", "40", "--max-filesize", "33554432", "-w", "\n%{http_code}", "-K", "-" }, a);
    ch.stdin_behavior = .Pipe;
    ch.stdout_behavior = .Pipe;
    ch.stderr_behavior = .Ignore;
    ch.spawn() catch return error.NoYatagarasu;
    ch.stdin.?.writeAll(conf.items) catch {};
    ch.stdin.?.close();
    ch.stdin = null;
    @memset(conf.items, 0);
    const out = try ch.stdout.?.readToEndAlloc(a, 64 << 20);
    const term = try ch.wait();
    if (term != .Exited or term.Exited != 0) return error.Offline;
    const nl = std.mem.lastIndexOfScalar(u8, out, '\n') orelse return error.Offline;
    return .{ .code = std.fmt.parseInt(u16, out[nl + 1 ..], 10) catch return error.Offline, .body = out[0..nl] };
}

const Parts = struct { scheme: []const u8, host: []const u8, path: []const u8 };
fn parts(url: []const u8) ?Parts {
    const s = std.mem.indexOf(u8, url, "://") orelse return null;
    const rest = url[s + 3 ..];
    const sl = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    return .{ .scheme = url[0..s], .host = rest[0..sl], .path = rest[sl..] };
}
fn hostName(h: []const u8) []const u8 {
    return h[0 .. std.mem.indexOfScalar(u8, h, ':') orelse h.len];
}

/// 秘密を送ってよい先か: https(試験用にこの PC の中だけ http も)で、つなぎ先と同じサーバー(iCloud は *.icloud.com)
fn trusted(kind: Kind, base: []const u8, url: []const u8) bool {
    const b = parts(base) orelse return false;
    const u = parts(url) orelse return false;
    if (std.mem.indexOfScalar(u8, u.host, '@') != null) return false;
    if (!std.mem.eql(u8, u.scheme, "https") and !(std.mem.eql(u8, u.scheme, "http") and std.mem.eql(u8, hostName(u.host), "127.0.0.1"))) return false;
    if (std.ascii.eqlIgnoreCase(b.host, u.host) and std.mem.eql(u8, b.scheme, u.scheme)) return true;
    const h = hostName(u.host);
    return kind == .icloud and h.len > 11 and std.ascii.eqlIgnoreCase(h[h.len - 11 ..], ".icloud.com");
}

fn resolve(a: std.mem.Allocator, base: []const u8, href: []const u8) ![]const u8 {
    if (std.mem.indexOf(u8, href, "://") != null) return href;
    const b = parts(base) orelse return error.BadUrl;
    if (href.len == 0 or href[0] != '/' or std.mem.startsWith(u8, href, "//")) return error.BadUrl;
    return std.fmt.allocPrint(a, "{s}://{s}{s}", .{ b.scheme, b.host, href });
}

fn enc(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    var o = std.ArrayList(u8).init(a);
    for (s) |ch| if (std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, "-_.~", ch) != null) try o.append(ch) else try o.writer().print("%{X:0>2}", .{ch});
    return o.items;
}
fn b64(a: std.mem.Allocator, e: std.base64.Base64Encoder, s: []const u8) ![]const u8 {
    return e.encode(try a.alloc(u8, e.calcSize(s.len)), s);
}

// ---------------- CalDAV ----------------

const Dav = struct {
    a: std.mem.Allocator,
    acc: Account,
    auth: []const u8,

    fn init(a: std.mem.Allocator, acc: Account) !Dav {
        return .{ .a = a, .acc = acc, .auth = if (acc.kind == .google)
            try std.fmt.allocPrint(a, "Authorization: Bearer {s}", .{try googleToken(a, acc.secret)})
        else
            try std.fmt.allocPrint(a, "Authorization: Basic {s}", .{try b64(a, std.base64.standard.Encoder, try std.fmt.allocPrint(a, "{s}:{s}", .{ acc.user, acc.secret }))}) };
    }

    fn ask(d: *Dav, method: []const u8, url: []const u8, depth: []const u8, body: []const u8) ![]const u8 {
        if (!trusted(d.acc.kind, d.acc.url, url)) return error.Untrusted;
        const r = try http(d.a, method, url, &.{ d.auth, depth, "Content-Type: application/xml; charset=utf-8" }, body);
        return switch (r.code) {
            200, 207 => r.body,
            401, 403 => error.Denied,
            else => error.Server,
        };
    }

    /// name の中の href(絶対の URL)
    fn find(d: *Dav, url: []const u8, name: []const u8, comptime prop: []const u8) ![]const u8 {
        const x = try d.ask("PROPFIND", url, "Depth: 0", "<?xml version=\"1.0\"?><d:propfind xmlns:d=\"DAV:\" xmlns:c=\"urn:ietf:params:xml:ns:caldav\"><d:prop>" ++ prop ++ "</d:prop></d:propfind>");
        const e = ical.elem(x, 0, name) orelse return error.Server;
        const h = ical.elem(e.inner, 0, "href") orelse return error.Server;
        return resolve(d.a, url, try ical.unescape(d.a, std.mem.trim(u8, h.inner, " \t\r\n")));
    }

    const Calendar = struct { url: []const u8, name: []const u8, color: u32 };

    fn calendars(d: *Dav) ![]Calendar {
        // Google のつなぎ先は、それ自体が利用者を表す(principal)。ほかはサーバーに聞く
        const me = if (d.acc.kind == .google) d.acc.url else try d.find(d.acc.url, "current-user-principal", "<d:current-user-principal/>");
        const home = try d.find(me, "calendar-home-set", "<c:calendar-home-set/>");
        const x = try d.ask("PROPFIND", home, "Depth: 1", "<?xml version=\"1.0\"?><d:propfind xmlns:d=\"DAV:\" xmlns:c=\"urn:ietf:params:xml:ns:caldav\" xmlns:i=\"http://apple.com/ns/ical/\"><d:prop><d:displayname/><d:resourcetype/><c:supported-calendar-component-set/><i:calendar-color/></d:prop></d:propfind>");
        var out = std.ArrayList(Calendar).init(d.a);
        var at: usize = 0;
        while (ical.elem(x, at, "response")) |r| {
            at = r.next;
            const ty = ical.elem(r.inner, 0, "resourcetype") orelse continue;
            if (ical.elem(ty.inner, 0, "calendar") == null) continue;
            // リマインダーだけの入れ物は飛ばす
            if (ical.elem(r.inner, 0, "supported-calendar-component-set")) |s| if (s.inner.len > 0 and std.mem.indexOf(u8, s.inner, "VEVENT") == null) continue;
            const h = ical.elem(r.inner, 0, "href") orelse continue;
            try out.append(.{
                .url = try resolve(d.a, home, try ical.unescape(d.a, std.mem.trim(u8, h.inner, " \t\r\n"))),
                .name = if (ical.elem(r.inner, 0, "displayname")) |n| try ical.unescape(d.a, n.inner) else "",
                .color = color(if (ical.elem(r.inner, 0, "calendar-color")) |k| k.inner else ""),
            });
        }
        return out.items;
    }

    fn events(d: *Dav, now: i64, key: []const u8, out: *std.ArrayList(Ev)) !void {
        for (try d.calendars()) |cal| {
            const x = try d.ask("REPORT", cal.url, "Depth: 1", try std.fmt.allocPrint(d.a, "<?xml version=\"1.0\"?><c:calendar-query xmlns:d=\"DAV:\" xmlns:c=\"urn:ietf:params:xml:ns:caldav\"><d:prop><c:calendar-data/></d:prop><c:filter><c:comp-filter name=\"VCALENDAR\"><c:comp-filter name=\"VEVENT\"><c:time-range start=\"{s}\" end=\"{s}\"/></c:comp-filter></c:comp-filter></c:filter></c:calendar-query>", .{ try utc(d.a, now - PAST), try utc(d.a, now + AHEAD) }));
            var at: usize = 0;
            while (ical.elem(x, at, "calendar-data")) |r| {
                at = r.next;
                var evs = std.ArrayList(ical.Event).init(d.a);
                try ical.expand(d.a, try ical.unescape(d.a, r.inner), now - PAST, now + AHEAD, toUnix, &evs);
                for (evs.items) |e| try out.append(.{ .s = e.start, .e = e.end, .d = e.all_day, .t = clip(if (e.title.len > 0) e.title else "(名前なし)", 160), .p = clip(e.place, 120), .c = clip(cal.name, 60), .k = cal.color, .a = key });
            }
        }
    }
};

/// UTF-8 の途中で切らずに n バイトまで。壊れた文字列は捨てる
fn clip(s: []const u8, n: usize) []const u8 {
    if (!std.unicode.utf8ValidateSlice(s)) return "?";
    var e = @min(s.len, n);
    while (e > 0 and e < s.len and s[e] & 0xC0 == 0x80) e -= 1;
    return s[0..e];
}

/// #RRGGBB / #RRGGBBAA。無ければ水色
fn color(s0: []const u8) u32 {
    const s = std.mem.trim(u8, s0, " \t\r\n");
    if (s.len < 7 or s[0] != '#') return 0x7ab8ff;
    return std.fmt.parseInt(u32, s[1..7], 16) catch 0x7ab8ff;
}

fn utc(a: std.mem.Allocator, t: i64) ![]const u8 {
    const d = ical.civilFromDays(@divFloor(t, DAY));
    const s: u32 = @intCast(@mod(t, DAY));
    return std.fmt.allocPrint(a, "{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}Z", .{ @as(u32, @intCast(d.y)), @as(u32, @intCast(d.m)), @as(u32, @intCast(d.d)), s / 3600, s / 60 % 60, s % 60 });
}

// ---------------- Google の許可(OAuth 2.0。ブラウザで許可し、この PC の中だけの窓口で受け取る) ----------------

const TOKEN_URL = "https://oauth2.googleapis.com/token";
const SCOPE = "https://www.googleapis.com/auth/calendar.readonly";
const Google = struct { id: []const u8, key: []const u8, refresh: []const u8 };

fn tokenCall(a: std.mem.Allocator, form: []const u8) !struct { access: []const u8, refresh: []const u8 } {
    const r = try http(a, "POST", TOKEN_URL, &.{"Content-Type: application/x-www-form-urlencoded"}, form);
    if (r.code == 400 or r.code == 401) return error.Denied;
    if (r.code != 200) return error.Server;
    const T = struct { access_token: []const u8, refresh_token: []const u8 = "" };
    const v = std.json.parseFromSliceLeaky(T, a, r.body, .{ .ignore_unknown_fields = true }) catch return error.Server;
    return .{ .access = v.access_token, .refresh = v.refresh_token };
}

fn googleToken(a: std.mem.Allocator, secret: []const u8) ![]const u8 {
    const g = std.json.parseFromSliceLeaky(Google, a, secret, .{}) catch return error.Denied;
    return (try tokenCall(a, try std.fmt.allocPrint(a, "grant_type=refresh_token&client_id={s}&client_secret={s}&refresh_token={s}", .{ try enc(a, g.id), try enc(a, g.key), try enc(a, g.refresh) }))).access;
}

fn param(line: []const u8, name: []const u8) ?[]const u8 {
    const q = std.mem.indexOfScalar(u8, line, '?') orelse return null;
    var it = std.mem.tokenizeAny(u8, line[q + 1 ..], "& \r\n");
    while (it.next()) |kv| if (kv.len > name.len and std.mem.startsWith(u8, kv, name) and kv[name.len] == '=') return kv[name.len + 1 ..];
    return null;
}

fn googleLogin(a: std.mem.Allocator, user: []const u8) ![]const u8 {
    say("Google Cloud で作った「デスクトップ アプリ」の接続用の ID が要ります(作り方は README の「カレンダー」)。", .{});
    const id = prompt(a, "クライアント ID: ", false);
    const key = prompt(a, "クライアント シークレット(画面に出ません): ", true);
    var rnd: [32]u8 = undefined;
    std.crypto.random.bytes(&rnd);
    const verifier = try b64(a, std.base64.url_safe_no_pad.Encoder, &rnd);
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(verifier, &sum, .{});
    std.crypto.random.bytes(&rnd);
    const state = try b64(a, std.base64.url_safe_no_pad.Encoder, rnd[0..18]);
    var srv = try (try std.net.Address.parseIp("127.0.0.1", 0)).listen(.{});
    defer srv.deinit();
    const back = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{srv.listen_address.getPort()});
    const url = try std.fmt.allocPrintZ(a, "https://accounts.google.com/o/oauth2/v2/auth?response_type=code&client_id={s}&redirect_uri={s}&scope={s}&code_challenge={s}&code_challenge_method=S256&state={s}&login_hint={s}&prompt=consent", .{ try enc(a, id), try enc(a, back), try enc(a, SCOPE), try b64(a, std.base64.url_safe_no_pad.Encoder, &sum), state, try enc(a, user) });
    say("ブラウザで許可してください。開かなければ、次の URL を開いてください。\n{s}", .{url});
    var br = std.process.Child.init(&.{ "xdg-open", url }, a);
    br.stdout_behavior = .Ignore;
    br.stderr_behavior = .Ignore;
    br.spawn() catch {};
    _ = alarm(300); // 5 分待っても許可が無ければ終わる
    const code = while (true) {
        const con = try srv.accept();
        defer con.stream.close();
        var b: [4096]u8 = undefined;
        const n = con.stream.read(&b) catch continue;
        const line = b[0 .. std.mem.indexOfScalar(u8, b[0..n], '\n') orelse n];
        // state が違うものは、ほかのページからの割り込み
        const ok = std.mem.eql(u8, param(line, "state") orelse "", state);
        const cd = if (ok) param(line, "code") else null;
        const msg = if (cd != null) "許可を受け取りました。この画面は閉じてかまいません。" else "許可を受け取れませんでした。";
        con.stream.writer().print("HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nConnection: close\r\nContent-Length: {d}\r\n\r\n{s}", .{ msg.len, msg }) catch {};
        if (cd) |x| break try a.dupe(u8, x);
        if (ok) fail(3, "許可されませんでした", .{});
    } else unreachable;
    _ = alarm(0);
    // code は URL の形(% で逃がしたまま)で来るので、そのまま送る
    const t = try tokenCall(a, try std.fmt.allocPrint(a, "grant_type=authorization_code&code={s}&client_id={s}&client_secret={s}&redirect_uri={s}&code_verifier={s}", .{ code, try enc(a, id), try enc(a, key), try enc(a, back), verifier }));
    if (t.refresh.len == 0) return error.Denied;
    return std.json.stringifyAlloc(a, Google{ .id = id, .key = key, .refresh = t.refresh }, .{});
}
extern "c" fn alarm(s: c_uint) c_uint;

// ---------------- 入力 ----------------

fn prompt(a: std.mem.Allocator, label: []const u8, hide: bool) []const u8 {
    const in = std.io.getStdIn();
    std.io.getStdOut().writeAll(label) catch {};
    const old: ?std.posix.termios = if (hide) std.posix.tcgetattr(in.handle) catch null else null;
    if (old) |o| {
        var t = o;
        t.lflag.ECHO = false;
        std.posix.tcsetattr(in.handle, .FLUSH, t) catch {};
    }
    const line = in.reader().readUntilDelimiterOrEofAlloc(a, '\n', 4096) catch null;
    if (old) |o| {
        std.posix.tcsetattr(in.handle, .FLUSH, o) catch {};
        std.io.getStdOut().writeAll("\n") catch {};
    }
    const s = std.mem.trim(u8, line orelse "", " \t\r\n");
    if (s.len == 0) fail(1, "入力がありません", .{});
    return s;
}

// ---------------- 覚えておく ----------------

fn cachePath(a: std.mem.Allocator) ![]const u8 {
    const dir = if (std.posix.getenv("XDG_CACHE_HOME")) |x| (if (x.len > 0) x else null) else null;
    const base = dir orelse try std.fmt.allocPrint(a, "{s}/.cache", .{std.posix.getenv("HOME") orelse return error.NoHome});
    return std.fmt.allocPrint(a, "{s}/ame-shell/calendar.json", .{base});
}

fn load(a: std.mem.Allocator) Cache {
    const p = cachePath(a) catch return .{};
    const s = std.fs.cwd().readFileAlloc(a, p, 16 << 20) catch return .{};
    return std.json.parseFromSliceLeaky(Cache, a, s, .{ .ignore_unknown_fields = true }) catch .{};
}

fn save(a: std.mem.Allocator, v: Cache) !void {
    const p = try cachePath(a);
    try std.fs.cwd().makePath(std.fs.path.dirname(p).?);
    var f = try std.fs.cwd().atomicFile(p, .{ .mode = 0o600 });
    defer f.deinit();
    var bw = std.io.bufferedWriter(f.file.writer());
    try std.json.stringify(v, .{}, bw.writer());
    try bw.flush();
    try f.finish();
}

fn accounts(a: std.mem.Allocator, kr: *secrets.Keyring) ![]Account {
    var out = std.ArrayList(Account).init(a);
    for (try kr.search(&.{.{ "service", SERVICE }})) |it| {
        var acc = Account{ .kind = .caldav, .user = "", .url = "", .secret = it.secret };
        for (it.attrs) |at| {
            if (std.mem.eql(u8, at[0], "kind")) acc.kind = std.meta.stringToEnum(Kind, at[1]) orelse .caldav;
            if (std.mem.eql(u8, at[0], "user")) acc.user = at[1];
            if (std.mem.eql(u8, at[0], "url")) acc.url = at[1];
        }
        try out.append(acc);
    }
    return out.items;
}

fn reason(e: anyerror) []const u8 {
    return switch (e) {
        error.Denied => "許可が切れています(ame-cal login でつなぎ直してください)",
        error.Offline => "つながりません",
        error.NoYatagarasu => "ame-yatagarasu がありません",
        error.Untrusted => "知らないサーバーへ案内されたので、やめました",
        else => "サーバーの返事が読めません",
    };
}

fn byStart(_: void, x: Ev, y: Ev) bool {
    return if (x.s != y.s) x.s < y.s else x.d and !y.d;
}

/// 全部のつなぎ先から取り直す。失敗したつなぎ先は、前の予定を残す
fn sync(a: std.mem.Allocator, kr: *secrets.Keyring) !struct { cache: Cache, code: u8 } {
    const old = load(a);
    const now = std.time.timestamp();
    const accs = try accounts(a, kr);
    var evs = std.ArrayList(Ev).init(a);
    var err: []const u8 = "";
    var code: u8 = 0;
    for (accs) |acc| {
        const key = try std.fmt.allocPrint(a, "{s}:{s}", .{ @tagName(acc.kind), acc.user });
        const mark = evs.items.len;
        if (one(a, acc, now, key, &evs)) |_| {} else |e| {
            evs.shrinkRetainingCapacity(mark);
            for (old.events) |o| if (std.mem.eql(u8, o.a, key)) try evs.append(o);
            err = try std.fmt.allocPrint(a, "{s}: {s}", .{ @tagName(acc.kind), reason(e) });
            code = if (e == error.Denied) 3 else @max(code, 2);
        }
    }
    std.mem.sort(Ev, evs.items, {}, byStart);
    // 多すぎるときは、先の予定から落とす
    const c = Cache{ .synced = if (code == 0) now else old.synced, .accounts = @intCast(accs.len), .@"error" = err, .events = evs.items[0..@min(evs.items.len, MAX_EVENTS)] };
    try save(a, c);
    return .{ .cache = c, .code = code };
}

fn one(a: std.mem.Allocator, acc: Account, now: i64, key: []const u8, evs: *std.ArrayList(Ev)) !void {
    var d = try Dav.init(a, acc);
    try d.events(now, key, evs);
}

fn login(a: std.mem.Allocator, args: []const []const u8) !void {
    const kind = std.meta.stringToEnum(Kind, if (args.len > 0) args[0] else "") orelse usage();
    if ((kind == .caldav) != (args.len == 2)) usage();
    var kr = openKeyring(a);
    defer kr.close();
    const user = prompt(a, if (kind == .caldav) "ユーザー名: " else "メールアドレス: ", false);
    const url = switch (kind) {
        .google => try std.fmt.allocPrint(a, "https://apidata.googleusercontent.com/caldav/v2/{s}/user", .{try enc(a, user)}),
        .icloud => "https://caldav.icloud.com/",
        .caldav => args[1],
    };
    if (!trusted(kind, url, url)) fail(1, "https:// で始まる URL にしてください", .{});
    const secret = switch (kind) {
        .google => googleLogin(a, user) catch |e| fail(if (e == error.Denied) 3 else 2, "Google: {s}", .{reason(e)}),
        .icloud => blk: {
            say("Apple Account のパスワードではなく、account.apple.com で作る「アプリ用パスワード」を入れてください。", .{});
            break :blk prompt(a, "アプリ用パスワード(画面に出ません): ", true);
        },
        .caldav => prompt(a, "パスワード(画面に出ません): ", true),
    };
    // しまう前に、本当につながるか確かめる
    var d = Dav.init(a, .{ .kind = kind, .user = user, .url = url, .secret = secret }) catch |e| fail(2, "{s}", .{reason(e)});
    const cals = d.calendars() catch |e| switch (e) {
        error.Denied => fail(3, "断られました。メールアドレスとパスワード(Google は CalDAV API が有効か)を確かめてください", .{}),
        else => fail(2, "{s}", .{reason(e)}),
    };
    try kr.put(try std.fmt.allocPrint(a, "カレンダー({s})", .{user}), &.{ .{ "service", SERVICE }, .{ "kind", @tagName(kind) }, .{ "user", user }, .{ "url", url } }, secret);
    say("つなぎました(カレンダー {d} 個)。予定を取っています…", .{cals.len});
    const r = try sync(a, &kr);
    say("予定 {d} 件", .{r.cache.events.len});
    std.process.exit(r.code);
}

fn openKeyring(a: std.mem.Allocator) secrets.Keyring {
    return secrets.Keyring.open(a) catch fail(1, "鍵束(ame-keyring)につながりません", .{});
}

fn usage() noreturn {
    std.io.getStdErr().writeAll("使い方: ame-cal [日数] | --json | sync [--json] | login google|icloud | login caldav URL | logout [メールアドレス] | accounts\n") catch {};
    std.process.exit(1);
}

fn show(a: std.mem.Allocator, v: Cache, days: i64) !void {
    const now = std.time.timestamp();
    if (v.accounts == 0) say("つないでいるカレンダーがありません(ame-cal login google / icloud)", .{});
    var last: i64 = -1;
    for (v.events) |e| {
        if (e.e <= now or e.s >= now + days * DAY) continue;
        const tm = local(@max(e.s, if (e.d) now else e.s));
        const day = @as(i64, tm.year) * 400 + tm.yday;
        if (day != last) say("{d}/{d}({s})", .{ @as(u32, @intCast(tm.mon + 1)), @as(u32, @intCast(tm.mday)), ([_][]const u8{ "日", "月", "火", "水", "木", "金", "土" })[@intCast(tm.wday)] });
        last = day;
        const end = local(e.e);
        const when = if (e.d) "終日" else try std.fmt.allocPrint(a, "{d:0>2}:{d:0>2}–{d:0>2}:{d:0>2}", .{ @as(u32, @intCast(tm.hour)), @as(u32, @intCast(tm.min)), @as(u32, @intCast(end.hour)), @as(u32, @intCast(end.min)) });
        say("  {s}  {s}{s}{s}", .{ when, e.t, if (e.p.len > 0) " @ " else "", e.p });
    }
    if (v.@"error".len > 0) say("({s})", .{v.@"error"});
}

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const a = arena.allocator();
    if (std.posix.getenv("TZ")) |t| home_tz = try a.dupeZ(u8, t);
    const args = (try std.process.argsAlloc(a))[1..];
    const cmd = if (args.len > 0) args[0] else "7";
    const eq = std.mem.eql;
    const out = std.io.getStdOut().writer();
    if (eq(u8, cmd, "--json")) {
        try std.json.stringify(load(a), .{}, out);
    } else if (eq(u8, cmd, "sync")) {
        var kr = openKeyring(a);
        defer kr.close();
        const r = try sync(a, &kr);
        if (args.len > 1 and eq(u8, args[1], "--json")) try std.json.stringify(r.cache, .{}, out) else if (r.cache.@"error".len > 0) say("{s}", .{r.cache.@"error"}) else say("予定 {d} 件", .{r.cache.events.len});
        std.process.exit(r.code);
    } else if (eq(u8, cmd, "login")) {
        try login(a, args[1..]);
    } else if (eq(u8, cmd, "logout")) {
        var kr = openKeyring(a);
        defer kr.close();
        var n: usize = 0;
        for (try kr.search(&.{.{ "service", SERVICE }})) |it| {
            const hit = args.len < 2 or for (it.attrs) |at| {
                if (eq(u8, at[0], "user") and eq(u8, at[1], args[1])) break true;
            } else false;
            if (!hit) continue;
            try kr.delete(it.path);
            n += 1;
        }
        _ = try sync(a, &kr); // 外したつなぎ先の予定も、覚えているものから消す
        say("{d} 件外しました", .{n});
    } else if (eq(u8, cmd, "accounts")) {
        var kr = openKeyring(a);
        defer kr.close();
        for (try accounts(a, &kr)) |acc| say("{s}  {s}", .{ @tagName(acc.kind), acc.user });
    } else {
        const days = std.fmt.parseInt(u16, cmd, 10) catch usage();
        try show(a, load(a), days);
    }
}

// ---------------------------------------------------------------------------

test "秘密を送る先" {
    const t = std.testing.expect;
    const ic = "https://caldav.icloud.com/";
    try t(trusted(.icloud, ic, "https://p42-caldav.icloud.com:443/123/calendars/"));
    try t(!trusted(.icloud, ic, "http://p42-caldav.icloud.com/"));
    try t(!trusted(.icloud, ic, "https://icloud.com.example.org/"));
    try t(!trusted(.icloud, ic, "https://eviIicloud.com/"));
    try t(!trusted(.icloud, ic, "https://a.icloud.com@example.org/"));
    const g = "https://apidata.googleusercontent.com/caldav/v2/x/user";
    try t(trusted(.google, g, "https://apidata.googleusercontent.com/caldav/v2/x/"));
    try t(!trusted(.google, g, "https://p1.icloud.com/"));
    try t(!trusted(.caldav, "http://example.org/", "http://example.org/"));
}

test "時差は夏時間も含めて libc のデータで" {
    if (!knownTz("America/New_York")) return error.SkipZigTest;
    const day = ical.daysFromCivil;
    try std.testing.expectEqual(day(2026, 1, 15) * DAY + 14 * 3600, toUnix("America/New_York", .{ .days = day(2026, 1, 15), .sec = 9 * 3600 }));
    try std.testing.expectEqual(day(2026, 7, 15) * DAY + 13 * 3600, toUnix("America/New_York", .{ .days = day(2026, 7, 15), .sec = 9 * 3600 }));
    try std.testing.expectEqual(day(2026, 7, 15) * DAY, toUnix("Asia/Tokyo", .{ .days = day(2026, 7, 15), .sec = 9 * 3600 }));
    try std.testing.expect(!knownTz("../../etc/passwd") and !knownTz("/etc/passwd"));
}

test "小さな部品" {
    const e = std.testing.expectEqualStrings;
    try e("abc", param("GET /?state=x&code=abc HTTP/1.1\r", "code").?);
    try std.testing.expect(param("GET / HTTP/1.1", "code") == null);
    try e("あ", clip("あい", 5));
    try std.testing.expectEqual(@as(u32, 0xff2968), color("#FF2968FF"));
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    try e("20261224T093005Z", try utc(ar.allocator(), ical.daysFromCivil(2026, 12, 24) * DAY + 9 * 3600 + 30 * 60 + 5));
}
