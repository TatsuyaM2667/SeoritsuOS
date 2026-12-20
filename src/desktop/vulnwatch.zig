// 脆弱性の見張り: ame-vuln(起動したときと 6 時間ごとに NVD を見る)が流す {"k":"vuln",…} を通知にする。
// ame-shell と一緒にいつも動かす。落ちたら間をあけて起こし直す(5 秒から倍々に、10 分まで)。
const std = @import("std");
const c = @import("../c.zig");
const sys = @import("../platform/sys.zig");
const loop = @import("../platform/loop.zig");
const App = @import("../core/app.zig").App;

var fd: c_int = -1;
var pid: c_int = 0;
var buf: [256 * 1024]u8 = undefined;
var blen: usize = 0;
var retry: ?loop.Timer = null;
var retry_ms: u64 = 5000;

pub fn start(app: *App) void {
    if (fd >= 0) return;
    const f = sys.spawnReader(&.{"ame-vuln"}, &pid) orelse return scheduleRetry(app);
    fd = f;
    app.loop.add(fd, c.EPOLLIN | c.EPOLLHUP, app, onRead) catch {
        _ = c.close(fd);
        fd = -1;
    };
}

fn scheduleRetry(app: *App) void {
    if (retry == null) {
        retry = loop.Timer.init() catch return;
        app.loop.add(retry.?.fd, c.EPOLLIN, app, onRetry) catch return;
    }
    retry.?.arm(retry_ms, 0);
    retry_ms = @min(retry_ms * 2, 10 * 60_000);
}

fn onRetry(ctx: *anyopaque, tfd: c_int, _: u32) void {
    var x: u64 = 0;
    _ = c.read(tfd, &x, 8);
    start(@ptrCast(@alignCast(ctx)));
}

fn onRead(ctx: *anyopaque, f: c_int, _: u32) void {
    const app: *App = @ptrCast(@alignCast(ctx));
    const n = c.read(f, buf[blen..].ptr, buf.len - blen);
    if (n <= 0) {
        if (n < 0 and std.c._errno().* == @intFromEnum(std.posix.E.AGAIN)) return;
        app.loop.remove(fd);
        _ = c.close(fd);
        fd = -1;
        blen = 0;
        return scheduleRetry(app);
    }
    retry_ms = 5000;
    blen += @intCast(n);
    while (std.mem.indexOfScalar(u8, buf[0..blen], '\n')) |e| {
        handle(app, buf[0..e]);
        std.mem.copyForwards(u8, buf[0 .. blen - e - 1], buf[e + 1 .. blen]);
        blen -= e + 1;
    }
    if (blen == buf.len) blen = 0;
}

fn handle(app: *App, line: []const u8) void {
    const V = struct { k: []const u8, lv: u8 = 0, s: []const u8 = "", b: []const u8 = "" };
    const v = std.json.parseFromSlice(V, std.heap.c_allocator, line, .{ .ignore_unknown_fields = true }) catch return;
    defer v.deinit();
    if (!std.mem.eql(u8, v.value.k, "vuln")) return;
    _ = app.notifs.postUrgency("脆弱性の見張り", v.value.s, v.value.b, 0, v.value.lv);
}
