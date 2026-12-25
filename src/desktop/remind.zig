// 予定の前に、キャラクターが声をかける(通知も出す)。時間のある予定は remind 分前、終日の予定はその日の朝 8 時から。
//
// 予定は ame-cal が覚えたもの(frame/agenda.zig が読む)。次に知らせる時刻にだけ起き、間が空いても 30 分に 1 回は取り直す。
// 知らせた予定は ~/.local/state/ame-shell/reminded に印だけを残し、再起動しても 2 度は言わない。
const std = @import("std");
const c = @import("../c.zig");
const App = @import("../core/app.zig").App;
const loop = @import("../platform/loop.zig");
const lib = @import("ame_lib");
const character = @import("character.zig");

const BACK_S = 30 * 60;
const MORNING_S = 8 * 3600;
/// 始まってからこの秒数までは、遅れてでも知らせる(スリープから戻ったときなど)
const LATE_S = 5 * 60;

var timer: ?loop.Timer = null;
var told: [128]u64 = [_]u64{0} ** 128;
var n_told: usize = 0;

/// 起動したとき
pub fn start(app: *App) void {
    timer = loop.Timer.init() catch return;
    app.loop.add(timer.?.fd, c.EPOLLIN, app, onTimer) catch {
        _ = c.close(timer.?.fd);
        timer = null;
        return;
    };
    var pb: [512]u8 = undefined;
    var b: [128 * 17]u8 = undefined;
    const s = if (lib.paths.stateFile(&pb, "reminded")) |p| std.fs.cwd().readFile(p, &b) catch "" else "";
    var it = std.mem.tokenizeScalar(u8, s, '\n');
    while (it.next()) |l| note(std.fmt.parseInt(u64, l, 16) catch continue);
    timer.?.arm(5000, 0); // 起動が落ち着いてから
    // 端末の ame-cal login / logout / sync で予定が変わったら、すぐ見直す
    var cb: [600]u8 = undefined;
    const p = @import("../frame/agenda.zig").Agenda.cachePath(&cb) orelse return;
    var db: [600]u8 = undefined;
    const d = std.fmt.bufPrintZ(&db, "{s}", .{std.fs.path.dirname(p).?}) catch return;
    std.fs.cwd().makePath(d) catch {};
    app.addWatch(d, app, onFile);
}

fn onFile(ctx: *anyopaque, name: []const u8) void {
    if (std.mem.eql(u8, name, "calendar.json")) changed(@ptrCast(@alignCast(ctx)));
}

/// 予定が変わった・スリープから戻った・設定が変わった
pub fn changed(_: *App) void {
    if (timer) |t| t.arm(200, 0);
}

fn onTimer(ctx: *anyopaque, _: c_int, _: u32) void {
    const app: *App = @ptrCast(@alignCast(ctx));
    timer.?.ack();
    if (app.cfg.remind_min == 0) return; // 次は、設定か予定が変わったとき
    app.dashboard.agenda.update(BACK_S);
    check(app);
}

fn note(k: u64) void {
    told[n_told % told.len] = k;
    n_told += 1;
}

pub const When = enum { wait, now, over };
/// 知らせる時か。due = 知らせ始める時刻、until = もう言わない時刻
pub fn when(now: i64, due: i64, until: i64) When {
    return if (now < due) .wait else if (now < until) .now else .over;
}

fn check(app: *App) void {
    const now = std.time.timestamp();
    const lead: i64 = @as(i64, app.cfg.remind_min) * 60;
    var next: i64 = now + BACK_S;
    var first: ?usize = null;
    var more: usize = 0;
    // 終日の予定は、まとめて 1 枚に
    var db: [400]u8 = undefined;
    var days = std.io.fixedBufferStream(&db);
    const evs = app.dashboard.agenda.file.events;
    for (evs, 0..) |e, i| {
        const due = if (e.d) e.s + MORNING_S else e.s - lead;
        switch (when(now, due, if (e.d) @min(e.e, e.s + 86400) else e.s + LATE_S)) {
            .over => {},
            .wait => next = @min(next, due),
            .now => {
                var h = std.hash.Wyhash.init(@bitCast(e.s));
                h.update(e.a);
                h.update(e.u);
                h.update(e.t);
                const k = h.final() | 1;
                if (std.mem.indexOfScalar(u64, &told, k) != null) continue;
                note(k);
                // 時間のある予定を先に言う
                if (first == null) first = i else {
                    more += 1;
                    if (evs[first.?].d and !e.d) first = i;
                }
                if (e.d) {
                    days.writer().print("{s}{s}", .{ if (days.pos > 0) "・" else "", clip(e.t, 90) }) catch {};
                    continue;
                }
                var sb: [240]u8 = undefined;
                var bb: [320]u8 = undefined;
                character.remindCard(app, std.fmt.bufPrint(&sb, "もうすぐ「{s}」", .{clip(e.t, 180)}) catch e.t, line(&bb, now, e.s, false, e.p));
            },
        }
    }
    if (days.pos > 0) character.remindCard(app, "今日の予定", clip(days.getWritten(), 300));
    if (first) |i| {
        const e = evs[i];
        var bb: [200]u8 = undefined;
        var b: [190]u8 = undefined;
        const l = line(&bb, now, e.s, e.d, "");
        character.remind(app, if (more > 0)
            std.fmt.bufPrint(&b, "{s}\n{s}(ほか {d} 件)", .{ clip(e.t, 100), l, more }) catch e.t
        else
            std.fmt.bufPrint(&b, "{s}\n{s}", .{ clip(e.t, 100), l }) catch e.t);
        save();
    }
    timer.?.arm(@intCast(std.math.clamp(next - now, 1, BACK_S) * 1000), 0);
}

/// "あと 10 分です。会議室 A"
pub fn line(b: []u8, now: i64, s: i64, all_day: bool, place: []const u8) []const u8 {
    const mins = @divFloor(s - now + 59, 60);
    var f = std.io.fixedBufferStream(b);
    const w = f.writer();
    (if (all_day) w.writeAll("今日の予定です。") else if (mins > 0) w.print("あと {d} 分で始まります。", .{@as(u32, @intCast(mins))}) else w.writeAll("始まる時間です。")) catch {};
    if (place.len > 0) w.print(" 場所: {s}", .{clip(place, 160)}) catch {};
    return f.getWritten();
}

fn clip(s: []const u8, n: usize) []const u8 {
    var e = @min(s.len, n);
    while (e > 0 and e < s.len and s[e] & 0xC0 == 0x80) e -= 1;
    return s[0..e];
}

fn save() void {
    var pb: [512]u8 = undefined;
    var b: [128 * 17]u8 = undefined;
    var f = std.io.fixedBufferStream(&b);
    // 古い順に書く(読み戻したとき、同じ順で上書きされるように)
    for (0..told.len) |i| {
        const k = told[(n_told + i) % told.len];
        if (k != 0) f.writer().print("{x}\n", .{k}) catch break;
    }
    const p = lib.paths.stateFile(&pb, "reminded") orelse return;
    if (std.fs.path.dirname(p)) |d| std.fs.cwd().makePath(d) catch {};
    std.fs.cwd().writeFile(.{ .sub_path = p, .data = f.getWritten(), .flags = .{ .mode = 0o600 } }) catch {};
}

test "知らせる時" {
    const e = std.testing.expectEqual;
    try e(When.wait, when(99, 100, 200));
    try e(When.now, when(100, 100, 200));
    try e(When.over, when(200, 100, 200));
    var b: [200]u8 = undefined;
    try std.testing.expectEqualStrings("あと 10 分で始まります。 場所: 会議室 A", line(&b, 0, 600, false, "会議室 A"));
    try std.testing.expectEqualStrings("あと 1 分で始まります。", line(&b, 0, 1, false, ""));
    try std.testing.expectEqualStrings("始まる時間です。", line(&b, 60, 0, false, ""));
}
