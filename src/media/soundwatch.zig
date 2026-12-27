// 音の見張り。常駐する ame-uzume guard(odin/ame-uzume/guard.odin)の知らせを受けて、
//   * Bluetooth のヘッドホンが切れたことを知らせる(スピーカーの消音は guard が先に済ませている)
//   * 音が途切れにくいように整える(ame-smooth): 音のスレッドを優先処理に・いくつも鳴っているときは処理の単位を長く
// おやすみタイマー(時間が来たら再生を止める)もここで持つ(ダッシュボードを閉じても動くように)。
const std = @import("std");
const c = @import("../c.zig");
const sys = @import("../platform/sys.zig");
const loop = @import("../platform/loop.zig");
const App = @import("../core/app.zig").App;

pub const APP_NAME = "ヘッドホン";

var fd: c_int = -1;
var pid: c_int = 0;
var buf: [512]u8 = undefined;
var len: usize = 0;
var retry_ms: u64 = 5000;
/// Bluetooth で聴いているか・鳴らしているアプリの数
var bt = false;
var streams: u32 = 0;
/// いま頼んでいる下限(null = 設定ファイルの値)
var quantum: ?u32 = null;
var card: u32 = 0;
/// 終わる時刻(0 = 使っていない)
var sleep_at: u64 = 0;

const Which = enum { retry, smooth, tune, lost, sleep };
var timers: [@typeInfo(Which).Enum.fields.len]?loop.Timer = .{null} ** @typeInfo(Which).Enum.fields.len;

fn arm(app: *App, w: Which, ms: u64) void {
    const t = &timers[@intFromEnum(w)];
    if (t.* == null) {
        t.* = loop.Timer.init() catch return;
        app.loop.add(t.*.?.fd, c.EPOLLIN, app, onTimer) catch return;
    }
    t.*.?.arm(ms, 0);
}

fn disarm(w: Which) void {
    if (timers[@intFromEnum(w)]) |t| t.disarm();
}

fn onTimer(ctx: *anyopaque, tfd: c_int, _: u32) void {
    const app: *App = @ptrCast(@alignCast(ctx));
    for (&timers, 0..) |*t, i| if (t.*) |x| if (x.fd == tfd) {
        x.ack();
        switch (@as(Which, @enumFromInt(i))) {
            .retry => start(app),
            .smooth => if (app.cfg.audio_tune) sys.spawnDetachedArgs("exec ame-smooth >/dev/null 2>&1", &.{}),
            .tune => apply(app),
            .lost => lost(app),
            .sleep => {
                sleep_at = 0;
                if (app.media.status == .playing) app.media.toggle();
                app.notifs.post("おやすみタイマー", "再生を止めました", "", 0);
                if (app.activeFrame()) |f| f.schedule();
            },
        }
        return;
    };
}

/// 起動したとき(ame-uzume が終わったら、間をあけて起こし直す)
pub fn start(app: *App) void {
    if (fd >= 0 or (!app.cfg.audio_mute_lost and !app.cfg.audio_tune)) return;
    const args: []const ?[*:0]const u8 = if (app.cfg.audio_mute_lost) &.{ "ame-uzume", "guard" } else &.{ "ame-uzume", "guard", "--watch" };
    fd = sys.spawnReader(args, &pid) orelse return arm(app, .retry, retry_ms);
    len = 0;
    app.loop.add(fd, c.EPOLLIN | c.EPOLLHUP, app, onRead) catch {
        _ = c.close(fd);
        fd = -1;
        return;
    };
    // PipeWire が立ち上がり、セッションが有効になってから(ログインの直後に頼むと断られる)
    arm(app, .smooth, 8000);
}

/// ame-shell が自分を起動し直す前に(残ると、次のものと 2 つになる)
pub fn stop() void {
    if (fd >= 0 and pid > 0) _ = c.kill(pid, c.SIGTERM);
}

fn onRead(ctx: *anyopaque, f: c_int, _: u32) void {
    const app: *App = @ptrCast(@alignCast(ctx));
    const n = c.read(f, buf[len..].ptr, buf.len - len);
    if (n <= 0) {
        if (n < 0 and std.posix.errno(n) == .AGAIN) return;
        // PipeWire が再起動した・まだ無い
        app.loop.remove(f);
        _ = c.close(f);
        fd = -1;
        bt = false;
        streams = 0;
        quantum = null;
        disarm(.tune);
        arm(app, .retry, retry_ms);
        retry_ms = @min(retry_ms * 2, 5 * 60_000);
        return;
    }
    retry_ms = 5000;
    len += @intCast(n);
    while (std.mem.indexOfScalar(u8, buf[0..len], '\n')) |e| {
        line(app, buf[0..e]);
        std.mem.copyForwards(u8, buf[0 .. len - e - 1], buf[e + 1 .. len]);
        len -= e + 1;
    }
    if (len == buf.len) len = 0;
}

fn line(app: *App, l: []const u8) void {
    if (std.mem.eql(u8, l, "bt")) {
        bt = true;
        // つなぎ直しの途中(コーデックの切り替えなど)だった
        disarm(.lost);
        if (card != 0) app.notifs.dismiss(card, 3);
        card = 0;
    } else if (std.mem.eql(u8, l, "lost")) {
        bt = false;
        if (app.cfg.audio_mute_lost) arm(app, .lost, 1500);
    } else if (std.mem.eql(u8, l, "speaker")) {
        bt = false;
    } else if (std.mem.startsWith(u8, l, "streams ")) {
        streams = std.fmt.parseInt(u32, l[8..], 10) catch return;
    } else return;
    if (!app.cfg.audio_tune) return;
    // 長くするのはすぐ、戻すのはしばらく様子を見てから(短い通知の音などで行き来しないように)
    const want = minQuantum(bt, streams);
    if (want == quantum) disarm(.tune) else arm(app, .tune, if ((want orelse 0) > (quantum orelse 0)) 300 else 30_000);
}

/// 1 回に処理する音の長さの下限(null = 設定ファイルのまま)。
/// Bluetooth はもともと 0.2 秒ほど遅れるので、長くしても困らない。スピーカーでは、1 つだけ鳴らすゲームなどの遅れを増やさない
pub fn minQuantum(on_bt: bool, n: u32) ?u32 {
    if (on_bt) return if (n >= 2) 2048 else 1024;
    return if (n >= 2) 1024 else null;
}

test minQuantum {
    try std.testing.expectEqual(@as(?u32, null), minQuantum(false, 1));
    try std.testing.expectEqual(@as(?u32, 1024), minQuantum(false, 3));
    try std.testing.expectEqual(@as(?u32, 1024), minQuantum(true, 0));
    try std.testing.expectEqual(@as(?u32, 2048), minQuantum(true, 2));
}

fn apply(_: *App) void {
    const want = minQuantum(bt, streams);
    if (want == quantum) return;
    quantum = want;
    var b: [16]u8 = undefined;
    sys.spawnDetachedArgs("exec ame-smooth buffer \"$1\" >/dev/null 2>&1", &.{if (want) |q| std.fmt.bufPrintZ(&b, "{d}", .{q}) catch return else "off"});
}

fn lost(app: *App) void {
    card = app.notifs.postUrgency(APP_NAME, "ヘッドホンが切れました", "スピーカーは消音にしてあります。押すと、スピーカーから鳴らします", 0, 1);
}

/// 通知が押された: スピーカーの消音を解く
pub fn unmute() void {
    card = 0;
    sys.spawnDetachedArgs("exec ame-uzume mute off >/dev/null 2>&1", &.{});
}

/// おやすみタイマー(分。0 で取り消す)
pub fn setSleep(app: *App, min: u32) void {
    if (min == 0) {
        sleep_at = 0;
        return disarm(.sleep);
    }
    sleep_at = loop.nowMs() + @as(u64, min) * 60_000;
    arm(app, .sleep, @as(u64, min) * 60_000);
}

/// 残りの分(切り上げ)。使っていなければ 0
pub fn sleepLeft() u32 {
    return if (sleep_at == 0) 0 else @intCast((sleep_at -| loop.nowMs() + 59_999) / 60_000);
}
