// フリー Wi-Fi のログイン画面(キャプティブポータル)に気づいて知らせる。
//
// 回線がつながった・変わったときに ame-portal(src/cmd)を 1 回動かし、ログインが要るなら通知を出す。押すとブラウザで開く。
// 勝手には開かない(どこの機器が割り込んでいるか分からない画面なので、相手の名前を見せて、人が選ぶ)。
// ログインできたことを知らせる仕組みは OS に無いので、ログイン待ちの間だけ、間をあけながら確かめ直す(最後は諦める)。
const std = @import("std");
const c = @import("../c.zig");
const sys = @import("../platform/sys.zig");
const loop = @import("../platform/loop.zig");
const App = @import("../core/app.zig").App;
const lib = @import("ame_lib");

/// 通知の差出人(押されたことを notify.zig が見分ける)
pub const APP_NAME = "Wi-Fi のログイン";

/// つながった直後は、番地をもらう前で失敗することがある
const JOIN_MS = [_]u64{ 1500, 3000, 6000, 12_000 };
/// ログインを待つ間(合わせて約 20 分)
const LOGIN_MS = [_]u64{ 10_000, 10_000, 10_000, 15_000, 15_000, 30_000, 30_000 } ++ [_]u64{60_000} ** 18;

const State = enum { idle, joining, login };
var state: State = .idle;
var tries: usize = 0;
var timer: ?loop.Timer = null;
var fd: c_int = -1;
var pid: c_int = 0;
var buf: [1200]u8 = undefined;
var len: usize = 0;
/// 確かめている間に回線が変わった(出てきた答えは前の回線のもの)
var stale = false;
/// 答えが出たら開く(ame-ctl wifi-login)
var want_open = false;
/// いまの回線(種類と名前)
var net: [72]u8 = undefined;
var net_len: usize = 0;
var url: [1024:0]u8 = undefined;
var url_len: usize = 0;
var card: u32 = 0;

/// 回線の状態を読み直した後に呼ぶ(syswatch・SSID が分かったとき)。同じ回線のままなら何もしない
pub fn changed(app: *App) void {
    if (!app.cfg.notify_wifi_login) return reset(app);
    const n = &app.sys.net;
    if (n.kind == .none) {
        net_len = 0;
        return reset(app);
    }
    var b: [72]u8 = undefined;
    const now = std.fmt.bufPrint(&b, "{s} {s}", .{ @tagName(n.kind), n.name_buf[0..n.name_len] }) catch return;
    if (std.mem.eql(u8, now, net[0..net_len])) return;
    @memcpy(net[0..now.len], now);
    net_len = now.len;
    reset(app);
    state = .joining;
    arm(app, JOIN_MS[0]);
}

/// ame-ctl wifi-login: 分かっていれば開く。まだなら、いま確かめて、要るなら開く
pub fn open(app: *App) []const u8 {
    if (url_len > 0) {
        launch(app);
        return "ok";
    }
    want_open = true;
    state = .joining;
    tries = JOIN_MS.len - 1; // 1 回だけ
    ask(app);
    return "確かめています(ログインが要るなら、ブラウザで開きます)";
}

fn reset(app: *App) void {
    if (timer) |*t| t.disarm();
    if (fd >= 0) stale = true;
    state = .idle;
    tries = 0;
    want_open = false;
    url_len = 0;
    if (card != 0) app.notifs.dismiss(card, 3);
    card = 0;
}

fn arm(app: *App, ms: u64) void {
    if (timer == null) {
        timer = loop.Timer.init() catch return;
        app.loop.add(timer.?.fd, c.EPOLLIN, app, onTimer) catch return;
    }
    timer.?.arm(ms, 0);
}

fn onTimer(ctx: *anyopaque, _: c_int, _: u32) void {
    timer.?.ack();
    ask(@ptrCast(@alignCast(ctx)));
}

fn ask(app: *App) void {
    if (fd >= 0) return; // 答えが出たら onRead が続ける
    len = 0;
    stale = false;
    fd = sys.spawnReader(&.{"ame-portal"}, &pid) orelse return;
    app.loop.add(fd, c.EPOLLIN | c.EPOLLHUP, app, onRead) catch {
        _ = c.close(fd);
        fd = -1;
    };
}

fn onRead(ctx: *anyopaque, f: c_int, _: u32) void {
    const app: *App = @ptrCast(@alignCast(ctx));
    const n = c.read(f, buf[len..].ptr, buf.len - len);
    if (n > 0) {
        len += @intCast(n);
        if (len < buf.len) return;
    } else if (n < 0 and std.posix.errno(n) == .AGAIN) return;
    app.loop.remove(f);
    _ = c.close(f);
    fd = -1;
    if (stale) { // 新しい回線で確かめ直す
        if (state == .joining) arm(app, JOIN_MS[0]);
        return;
    }
    const s = std.mem.trimRight(u8, buf[0..len], "\n");
    if (std.mem.eql(u8, s, "online")) return done(app);
    if (std.mem.startsWith(u8, s, "portal\t") and lib.portal.web(s[7..]) and s.len - 7 < url.len) return login(app, s[7..]);
    // つながらない・分からない
    tries += 1;
    const waits: []const u64 = if (state == .login) &LOGIN_MS else &JOIN_MS;
    if (tries < waits.len) return arm(app, waits[tries]);
    if (want_open) app.notifs.post(APP_NAME, "インターネットにつながりません", "ログインの画面も見つかりませんでした", 0);
    want_open = false;
}

fn done(app: *App) void {
    const was = state == .login;
    const asked = want_open;
    reset(app);
    if (was) app.notifs.post("ネットワーク", "インターネットにつながりました", "", 0) else if (asked) app.notifs.post("ネットワーク", "ログインは要りません", "もうインターネットにつながっています", 0);
}

fn login(app: *App, u: []const u8) void {
    @memcpy(url[0..u.len], u);
    url[u.len] = 0;
    url_len = u.len;
    if (state != .login) {
        state = .login;
        tries = 0;
        var sb: [160]u8 = undefined;
        var bb: [400]u8 = undefined;
        const nm = app.sys.net.name_buf[0..app.sys.net.name_len];
        const host = lib.portal.hostOf(u);
        card = app.notifs.postSticky(
            APP_NAME,
            if (app.sys.net.kind == .wifi) std.fmt.bufPrint(&sb, "「{s}」はログインが必要です", .{nm}) catch "ログインが必要です" else "この回線はログインが必要です",
            std.fmt.bufPrint(&bb, "押すと、ブラウザでログインの画面を開きます({s})", .{host[0..@min(host.len, 200)]}) catch "押すと、ブラウザで開きます",
        );
    } else tries += 1;
    if (want_open) launch(app) else if (tries < LOGIN_MS.len) arm(app, LOGIN_MS[tries]);
}

/// 通知が押された・ame-ctl wifi-login
pub fn launch(app: *App) void {
    if (url_len == 0) return;
    want_open = false;
    sys.spawnDetachedArgs("exec xdg-open \"$1\"", &.{&url});
    // ここから入力するはずなので、確かめ直しを初めの間隔から
    state = .login;
    tries = 0;
    arm(app, LOGIN_MS[0]);
}
