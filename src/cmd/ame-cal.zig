// ame-cal: Google・iCloud などのカレンダーの予定を取ってくる・書き込む(CalDAV)。
//
//   ame-cal login google|icloud           つなぐ(中で聞く。パスワードは画面に出ない)
//   ame-cal login caldav https://…        ほかの CalDAV(Nextcloud など)
//   ame-cal login ics [google]            見るだけ: .ics の URL かファイル(Google の「秘密のアドレス」・書き出したファイルなど)
//   ame-cal logout [メールアドレス]        つなぐのをやめる(省くと全部)。しまった秘密も消す
//   ame-cal accounts                      つないでいるもの
//   ame-cal sync [--json]                 取り直して ~/.cache/ame-shell/calendar.json(0600)に置く
//   ame-cal [日数] / ame-cal --json       覚えている予定(つながっていなくても見られる)
//   ame-cal write                         予定を足す・変える・消す(標準入力に Write の JSON。ダッシュボードが使う)
//
// 書き込みは、取ってきたときの版(ETag)のままのときだけ行う。ほかの端末で変わっていたら、上書きせずにやめる。
//
// 秘密(iCloud のアプリ用パスワード・Google の更新用の合言葉)は鍵束(secrets.zig)にだけ置き、
// コマンドラインにも出さない(ame-yatagarasu へは標準入力で渡す)。送り先は https の決まったサーバーだけ。
// 終了コード: 0 できた / 1 使い方・設定 / 2 つながらない(前の予定は残る) / 3 つなぎ直しが要る(許可が切れた)
const std = @import("std");
const ical = @import("ame_lib").ical;
const secrets = @import("secrets.zig");
const google = @import("google.zig");
const http = google.http;
const enc = google.enc;
const b64 = google.b64;
const prompt = google.prompt;

const SERVICE = "ame-cal";
const DAY = 86400;
/// 取ってくる範囲(今日から)
const PAST = 62 * DAY;
const AHEAD = 400 * DAY;
const MAX_EVENTS = 2000;

/// ics は見るだけ。secret に URL かファイルの場所を入れる(URL を知っていれば誰でも読めるので、秘密として扱う)
const Kind = enum { google, icloud, caldav, ics };
const Account = struct { kind: Kind, user: []const u8, url: []const u8, secret: []const u8 };
/// 覚えておく形。s・e = 世界時の秒、d = 終日、t = 名前、p = 場所、c = カレンダー、k = 色(0xRRGGBB)、a = つなぎ先。
/// 書き換えに使うもの: u = 予定の URL、g = 版(ETag)、o = くり返しのこの回のもともとの始まり、r = くり返し、m = 参加者がいる
const Ev = struct { s: i64, e: i64, d: bool, t: []const u8, p: []const u8, c: []const u8, k: u32, a: []const u8, u: []const u8 = "", g: []const u8 = "", o: i64 = 0, r: bool = false, m: bool = false };
/// カレンダー。a = つなぎ先、u = URL、n = 名前、k = 色、w = 書き込める
const Cal = struct { a: []const u8, u: []const u8, n: []const u8, k: u32, w: bool };
const Cache = struct { synced: i64 = 0, accounts: u32 = 0, @"error": []const u8 = "", events: []const Ev = &.{}, cals: []const Cal = &.{} };
const Write = ical.Write;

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

// ---------------- CalDAV ----------------

/// .ics を読む(URL かファイル)
fn icsRead(a: std.mem.Allocator, where: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, where, "/")) return std.fs.cwd().readFileAlloc(a, where, 32 << 20) catch error.NoFile;
    if (!trusted(.ics, where, where)) return error.Untrusted;
    const r = try http(a, "GET", where, &.{}, "");
    return switch (r.code) {
        200 => if (std.mem.indexOf(u8, r.body[0..@min(r.body.len, 1000)], "BEGIN:VCALENDAR") != null) r.body else error.Server,
        401, 403, 404 => error.Denied,
        else => error.Server,
    };
}

fn icsEvents(a: std.mem.Allocator, acc: Account, now: i64, key: []const u8, evs: *std.ArrayList(Ev), cals: *std.ArrayList(Cal)) !void {
    const ics = try icsRead(a, acc.secret);
    const colors = [_]u32{ 0x7ab8ff, 0x5ee6a0, 0xffb35c, 0xe58cff, 0xff8fa3, 0xf2d95c };
    const k = colors[std.hash.Wyhash.hash(0, acc.user) % colors.len];
    try cals.append(.{ .a = key, .u = "", .n = clip(acc.user, 60), .k = k, .w = false });
    var out = std.ArrayList(ical.Event).init(a);
    try ical.expand(a, ics, now - PAST, now + AHEAD, toUnix, &out);
    for (out.items) |e| try evs.append(.{ .s = e.start, .e = e.end, .d = e.all_day, .t = clip(if (e.title.len > 0) e.title else "(名前なし)", 160), .p = clip(e.place, 120), .c = clip(acc.user, 60), .k = k, .a = key });
}

/// 打ち込まれた URL・場所を整える(webcal:// は https://、~/ はホーム)
fn icsWhere(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    if (std.ascii.startsWithIgnoreCase(s, "webcal://")) return std.fmt.allocPrint(a, "https://{s}", .{s[9..]});
    if (std.mem.startsWith(u8, s, "~/")) return std.fmt.allocPrint(a, "{s}{s}", .{ std.posix.getenv("HOME") orelse "", s[1..] });
    return s;
}

/// カレンダーの名前(X-WR-CALNAME)。無ければサーバーかファイルの名前
fn icsName(a: std.mem.Allocator, ics: []const u8, where: []const u8) ![]const u8 {
    if (std.mem.indexOf(u8, ics, "\nX-WR-CALNAME:")) |p| {
        const v = ics[p + 14 ..];
        const n = clip(std.mem.trim(u8, v[0 .. std.mem.indexOfAny(u8, v, "\r\n") orelse v.len], " "), 60);
        if (n.len > 0) return std.mem.replaceOwned(u8, a, n, "\\,", ",");
    }
    return if (parts(where)) |u| u.host else std.fs.path.basename(where);
}

const Dav = struct {
    a: std.mem.Allocator,
    acc: Account,
    auth: []const u8,

    fn init(a: std.mem.Allocator, acc: Account) !Dav {
        return .{ .a = a, .acc = acc, .auth = if (acc.kind == .google)
            try std.fmt.allocPrint(a, "Authorization: Bearer {s}", .{try google.token(a, acc.secret)})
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

    const Calendar = struct { url: []const u8, name: []const u8, color: u32, write: bool };

    fn calendars(d: *Dav) ![]Calendar {
        // Google のつなぎ先は、それ自体が利用者を表す(principal)。ほかはサーバーに聞く
        const me = if (d.acc.kind == .google) d.acc.url else try d.find(d.acc.url, "current-user-principal", "<d:current-user-principal/>");
        const home = try d.find(me, "calendar-home-set", "<c:calendar-home-set/>");
        const x = try d.ask("PROPFIND", home, "Depth: 1", "<?xml version=\"1.0\"?><d:propfind xmlns:d=\"DAV:\" xmlns:c=\"urn:ietf:params:xml:ns:caldav\" xmlns:i=\"http://apple.com/ns/ical/\"><d:prop><d:displayname/><d:resourcetype/><c:supported-calendar-component-set/><i:calendar-color/><d:current-user-privilege-set/></d:prop></d:propfind>");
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
                // 答えないサーバー(Google は ACL に対応していない)では、書けるものとして扱う
                .write = if (ical.elem(r.inner, 0, "current-user-privilege-set")) |p| p.inner.len == 0 or for ([_][]const u8{ "all", "write", "write-content", "bind" }) |n| {
                    if (ical.elem(p.inner, 0, n) != null) break true;
                } else false else true,
            });
        }
        return out.items;
    }

    fn events(d: *Dav, now: i64, key: []const u8, out: *std.ArrayList(Ev), cals: *std.ArrayList(Cal)) !void {
        for (try d.calendars()) |cal| {
            try cals.append(.{ .a = key, .u = cal.url, .n = clip(cal.name, 60), .k = cal.color, .w = cal.write });
            const x = try d.ask("REPORT", cal.url, "Depth: 1", try std.fmt.allocPrint(d.a, "<?xml version=\"1.0\"?><c:calendar-query xmlns:d=\"DAV:\" xmlns:c=\"urn:ietf:params:xml:ns:caldav\"><d:prop><d:getetag/><c:calendar-data/></d:prop><c:filter><c:comp-filter name=\"VCALENDAR\"><c:comp-filter name=\"VEVENT\"><c:time-range start=\"{s}\" end=\"{s}\"/></c:comp-filter></c:comp-filter></c:filter></c:calendar-query>", .{ try utc(d.a, now - PAST), try utc(d.a, now + AHEAD) }));
            var at: usize = 0;
            while (ical.elem(x, at, "response")) |r| {
                at = r.next;
                const it = try d.item(cal.url, r.inner) orelse continue;
                var evs = std.ArrayList(ical.Event).init(d.a);
                try ical.expand(d.a, it.ics, now - PAST, now + AHEAD, toUnix, &evs);
                for (evs.items) |e| try out.append(.{ .s = e.start, .e = e.end, .d = e.all_day, .t = clip(if (e.title.len > 0) e.title else "(名前なし)", 160), .p = clip(e.place, 120), .c = clip(cal.name, 60), .k = cal.color, .a = key, .u = it.url, .g = it.tag, .o = e.orig, .r = e.repeat, .m = e.guests });
            }
        }
    }

    const Item = struct { url: []const u8, tag: []const u8, ics: []const u8 };
    fn item(d: *Dav, base: []const u8, response: []const u8) !?Item {
        const data = ical.elem(response, 0, "calendar-data") orelse return null;
        const h = ical.elem(response, 0, "href") orelse return null;
        const g = ical.elem(response, 0, "getetag");
        return .{
            .url = try resolve(d.a, base, try ical.unescape(d.a, std.mem.trim(u8, h.inner, " \t\r\n"))),
            .tag = if (g) |x| try ical.unescape(d.a, std.mem.trim(u8, x.inner, " \t\r\n")) else "",
            .ics = try ical.unescape(d.a, data.inner),
        };
    }

    /// 書き込む(ics が null なら消す)。tag があれば、その版のままのときだけ
    fn put(d: *Dav, url: []const u8, tag: ?[]const u8, ics: ?[]const u8) !void {
        if (!trusted(d.acc.kind, d.acc.url, url)) return error.Untrusted;
        var hs: [3][]const u8 = .{ d.auth, "Content-Type: text/calendar; charset=utf-8", "" };
        if (tag) |t| hs[2] = try std.fmt.allocPrint(d.a, "If-Match: {s}", .{t});
        const r = try http(d.a, if (ics != null) "PUT" else "DELETE", url, hs[0..if (tag != null) 3 else 2], ics orelse "");
        switch (r.code) {
            200, 201, 204 => {},
            401 => return error.Denied,
            403, 405 => return error.ReadOnly,
            404, 409, 410, 412 => return error.Changed,
            else => return error.Server,
        }
    }

    fn write(d: *Dav, w: Write, now: i64) !void {
        const draft = ical.Draft{ .title = w.t, .place = w.p, .when = try whenOf(w) };
        if (w.op == .add) {
            var rnd: [16]u8 = undefined;
            std.crypto.random.bytes(&rnd);
            const uid = try std.fmt.allocPrint(d.a, "{s}-ame", .{std.fmt.bytesToHex(rnd, .lower)});
            return d.put(try std.fmt.allocPrint(d.a, "{s}{s}{s}.ics", .{ w.u, if (std.mem.endsWith(u8, w.u, "/")) "" else "/", uid }), null, try ical.create(d.a, uid, now, draft));
        }
        if (w.g.len == 0) return error.ReadOnly;
        const u = parts(w.u) orelse return error.BadUrl;
        const dir = w.u[0 .. (std.mem.lastIndexOfScalar(u8, w.u, '/') orelse return error.BadUrl) + 1];
        const x = try d.ask("REPORT", dir, "Depth: 1", try std.fmt.allocPrint(d.a, "<?xml version=\"1.0\"?><c:calendar-multiget xmlns:d=\"DAV:\" xmlns:c=\"urn:ietf:params:xml:ns:caldav\"><d:prop><d:getetag/><c:calendar-data/></d:prop><d:href>{s}</d:href></c:calendar-multiget>", .{try xmlText(d.a, u.path)}));
        const r = ical.elem(x, 0, "response") orelse return error.Changed;
        const it = try d.item(dir, r.inner) orelse return error.Changed;
        if (!std.mem.eql(u8, it.tag, w.g)) return error.Changed;
        const ics = if (w.op == .edit) try ical.edit(d.a, it.ics, w.o, draft, now, toUnix) else try ical.remove(d.a, it.ics, w.o, w.all, now, toUnix);
        try d.put(w.u, w.g, ics);
    }
};

fn whenOf(w: Write) !?ical.When {
    const f = ical.localStamp(w.from orelse return null) orelse return error.BadTime;
    const t = ical.localStamp(w.to orelse return null) orelse return error.BadTime;
    if (f.date_only != t.date_only) return error.BadTime;
    if (f.date_only) return .{ .days = .{ f.c.days, t.c.days + 1 } };
    return .{ .time = .{ toUnix(null, f.c), toUnix(null, t.c) } };
}

fn xmlText(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    var o = std.ArrayList(u8).init(a);
    for (s) |ch| switch (ch) {
        '&' => try o.appendSlice("&amp;"),
        '<' => try o.appendSlice("&lt;"),
        else => try o.append(ch),
    };
    return o.items;
}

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

const utc = ical.utcText;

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
        error.NoYatagarasu => "ame-yatagarasu も curl もありません",
        error.Untrusted => "知らないサーバーへ案内されたので、やめました",
        error.NoFile => "ファイルが読めません",
        error.ReadOnly => "このカレンダーには書き込めません(Google は、前の版でつないだなら ame-cal login google でつなぎ直してください)",
        error.Changed, error.NotFound => "ほかの端末で変わっていたので、書き込みませんでした。いったん閉じて、開き直してください",
        error.BadTime => "日付か時刻が読めません",
        else => "サーバーの返事が読めません",
    };
}

fn byStart(_: void, x: Ev, y: Ev) bool {
    return if (x.s != y.s) x.s < y.s else x.d and !y.d;
}

/// 全部のつなぎ先(only があれば、それだけ)から取り直す。取り直さない・失敗したつなぎ先は、前の予定を残す
fn sync(a: std.mem.Allocator, kr: *secrets.Keyring, only: ?[]const u8) !struct { cache: Cache, code: u8 } {
    const old = load(a);
    const now = std.time.timestamp();
    const accs = try accounts(a, kr);
    var evs = std.ArrayList(Ev).init(a);
    var cals = std.ArrayList(Cal).init(a);
    var err: []const u8 = "";
    var code: u8 = 0;
    for (accs) |acc| {
        const key = try std.fmt.allocPrint(a, "{s}:{s}", .{ @tagName(acc.kind), acc.user });
        const mark = evs.items.len;
        const cmark = cals.items.len;
        const skip = if (only) |k| !std.mem.eql(u8, k, key) else false;
        if (if (skip) error.Skipped else one(a, acc, now, key, &evs, &cals)) |_| {} else |e| {
            evs.shrinkRetainingCapacity(mark);
            cals.shrinkRetainingCapacity(cmark);
            for (old.events) |o| if (std.mem.eql(u8, o.a, key)) try evs.append(o);
            for (old.cals) |o| if (std.mem.eql(u8, o.a, key)) try cals.append(o);
            if (skip) continue;
            err = try std.fmt.allocPrint(a, "{s}: {s}", .{ @tagName(acc.kind), reason(e) });
            code = if (e == error.Denied) 3 else @max(code, 2);
        }
    }
    std.mem.sort(Ev, evs.items, {}, byStart);
    // 多すぎるときは、先の予定から落とす
    const c = Cache{ .synced = if (code == 0 and only == null) now else old.synced, .accounts = @intCast(accs.len), .@"error" = if (only != null and err.len == 0) old.@"error" else err, .cals = cals.items, .events = evs.items[0..@min(evs.items.len, MAX_EVENTS)] };
    try save(a, c);
    return .{ .cache = c, .code = code };
}

fn one(a: std.mem.Allocator, acc: Account, now: i64, key: []const u8, evs: *std.ArrayList(Ev), cals: *std.ArrayList(Cal)) !void {
    if (acc.kind == .ics) return icsEvents(a, acc, now, key, evs, cals);
    var d = try Dav.init(a, acc);
    try d.events(now, key, evs, cals);
}

/// 標準入力の頼みを書き込み、そのつなぎ先を取り直す。うまくいけば何も出さない
fn write(a: std.mem.Allocator) !void {
    const s = try std.io.getStdIn().readToEndAlloc(a, 1 << 20);
    const w = std.json.parseFromSliceLeaky(Write, a, s, .{}) catch fail(1, "頼みの JSON が読めません", .{});
    for ([_]?[]const u8{ w.t, w.p }) |x| if (x) |v| if (!std.unicode.utf8ValidateSlice(v)) fail(1, "文字が壊れています", .{});
    var kr = openKeyring(a);
    defer kr.close();
    const acc = for (try accounts(a, &kr)) |x| {
        if (std.mem.eql(u8, w.a, try std.fmt.allocPrint(a, "{s}:{s}", .{ @tagName(x.kind), x.user }))) break x;
    } else fail(1, "つないでいないカレンダーです", .{});
    const done = if (if (acc.kind == .ics) error.ReadOnly else Dav.init(a, acc)) |d| blk: {
        var x = d;
        break :blk x.write(w, std.time.timestamp());
    } else |e| e;
    if (done) |_| {} else |e| {
        if (e == error.Changed or e == error.NotFound) _ = sync(a, &kr, w.a) catch {}; // 新しい方を見せる
        std.io.getStdOut().writeAll(reason(e)) catch {};
        std.process.exit(if (e == error.Denied) 3 else 2);
    }
    const r = try sync(a, &kr, w.a);
    if (r.code != 0) say("書き込みました。予定の取り直しはできませんでした: {s}", .{r.cache.@"error"});
}

fn login(a: std.mem.Allocator, args: []const []const u8) !void {
    const kind = std.meta.stringToEnum(Kind, if (args.len > 0) args[0] else "") orelse usage();
    if (kind != .ics and (kind == .caldav) != (args.len == 2)) usage();
    var kr = openKeyring(a);
    defer kr.close();
    if (kind == .ics) {
        if (args.len > 1 and std.mem.eql(u8, args[1], "google")) {
            say("Google カレンダーを「見るだけ」でつなぎます(Google Cloud の準備は要りません)。", .{});
            say(" 1. PC のブラウザで calendar.google.com を開き、右上の歯車 → 設定", .{});
            say(" 2. 左の「マイカレンダーの設定」から、つなぎたいカレンダーを選ぶ", .{});
            say(" 3. 「カレンダーの統合」の「iCal 形式の非公開 URL」(秘密のアドレス)をコピーして、ここに貼り付ける", .{});
            say("この URL を知っている人は誰でも予定を読めます。ほかの人に渡さないでください。", .{});
        } else say("見るだけでつなぎます。https:// か webcal:// で始まる URL、または書き出した .ics ファイルの場所(/ か ~/ で始まる)を入れてください。", .{});
        const where = try icsWhere(a, prompt(a, "URL かファイルの場所(画面に出ません): ", true));
        const ics = icsRead(a, where) catch |e| fail(if (e == error.Denied) 3 else 2, "{s}", .{switch (e) {
            error.Denied => "断られました。URL を確かめてください",
            error.Untrusted => "https:// か webcal:// で始まる URL、または / か ~/ で始まる場所にしてください",
            error.Server => "カレンダー(.ics)ではないようです",
            else => reason(e),
        }});
        const name = try icsName(a, ics, where);
        try kr.put(try std.fmt.allocPrint(a, "カレンダー({s})", .{name}), &.{ .{ "service", SERVICE }, .{ "kind", "ics" }, .{ "user", name }, .{ "url", if (parts(where)) |u| u.host else "file" } }, where);
        return finish(a, &kr, 1);
    }
    const user = prompt(a, if (kind == .caldav) "ユーザー名: " else "メールアドレス: ", false);
    const url = switch (kind) {
        .google => try std.fmt.allocPrint(a, "https://apidata.googleusercontent.com/caldav/v2/{s}/user", .{try enc(a, user)}),
        .icloud => "https://caldav.icloud.com/",
        .caldav => args[1],
        .ics => unreachable,
    };
    if (!trusted(kind, url, url)) fail(1, "https:// で始まる URL にしてください", .{});
    const secret = switch (kind) {
        .google => google.login(a, user, "https://www.googleapis.com/auth/calendar") catch |e| fail(if (e == error.Denied) 3 else 2, "Google: {s}", .{reason(e)}),
        .icloud => blk: {
            say("Apple Account のパスワードではなく、account.apple.com で作る「アプリ用パスワード」を入れてください。", .{});
            break :blk prompt(a, "アプリ用パスワード(画面に出ません): ", true);
        },
        .caldav => prompt(a, "パスワード(画面に出ません): ", true),
        .ics => unreachable,
    };
    // しまう前に、本当につながるか確かめる
    var d = Dav.init(a, .{ .kind = kind, .user = user, .url = url, .secret = secret }) catch |e| fail(2, "{s}", .{reason(e)});
    const cals = d.calendars() catch |e| switch (e) {
        error.Denied => fail(3, "断られました。メールアドレスとパスワード(Google は CalDAV API が有効か)を確かめてください", .{}),
        else => fail(2, "{s}", .{reason(e)}),
    };
    try kr.put(try std.fmt.allocPrint(a, "カレンダー({s})", .{user}), &.{ .{ "service", SERVICE }, .{ "kind", @tagName(kind) }, .{ "user", user }, .{ "url", url } }, secret);
    return finish(a, &kr, cals.len);
}

fn finish(a: std.mem.Allocator, kr: *secrets.Keyring, n: usize) !void {
    say("つなぎました(カレンダー {d} 個)。予定を取っています…", .{n});
    const r = try sync(a, kr, null);
    say("予定 {d} 件", .{r.cache.events.len});
    std.process.exit(r.code);
}

fn openKeyring(a: std.mem.Allocator) secrets.Keyring {
    return secrets.Keyring.open(a) catch fail(1, "鍵束(ame-keyring)につながりません", .{});
}

fn usage() noreturn {
    std.io.getStdErr().writeAll("使い方: ame-cal [日数] | --json | sync [--json] | login google|icloud | login caldav URL | login ics [google] | logout [メールアドレス] | accounts\n") catch {};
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
        const r = try sync(a, &kr, null);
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
        _ = try sync(a, &kr, null); // 外したつなぎ先の予定も、覚えているものから消す
        say("{d} 件外しました", .{n});
    } else if (eq(u8, cmd, "write")) {
        try write(a);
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
    try e("abc", google.param("GET /?state=x&code=abc HTTP/1.1\r", "code").?);
    try std.testing.expect(google.param("GET / HTTP/1.1", "code") == null);
    try e("あ", clip("あい", 5));
    try std.testing.expectEqual(@as(u32, 0xff2968), color("#FF2968FF"));
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    try e("20261224T093005Z", try utc(ar.allocator(), ical.daysFromCivil(2026, 12, 24) * DAY + 9 * 3600 + 30 * 60 + 5));
}
