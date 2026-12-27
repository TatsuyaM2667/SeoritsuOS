// ame-smooth: 音が途切れにくいように、動いている PipeWire を整える(再起動はしない)。
//
//   ame-smooth [プロセス番号...]   音を流すスレッドを優先処理(リアルタイム)にする。省くと pipewire・pipewire-pulse・wireplumber
//   ame-smooth buffer <数>|off     1 回に処理する音の長さの下限(clock.min-quantum)を変える / 元に戻す
//
// 優先処理: PipeWire は起動のときに rtkit へ頼むが、ログインの直後は「まだ使っている席ではない」と断られ、そのままになる
// ことがある。すると CPU が混んだだけで音が途切れる。あとから同じことを頼み直す(root は要らない)。
// 下限: 全体の細かさは、いちばん短い遅れを頼んだアプリに合わせられる。Bluetooth や、いくつものアプリが鳴っているときには細かすぎる。
//
// 終了コード: 0 できた(もともと良いときも)/ 1 できないものがあった / 2 使い方の誤り。Linux だけ
const std = @import("std");
const sysbus = @import("sysbus.zig");
const c = sysbus.c;

const RT = "org.freedesktop.RealtimeKit1";
const PRIO = 20; // rtkit が許す上限
const NICE = -11; // PipeWire が自分で頼む値

fn usage() noreturn {
    std.io.getStdErr().writeAll("使い方: ame-smooth [プロセス番号...] | buffer <32〜8192>|off\n") catch {};
    std.process.exit(2);
}

pub fn main() u8 {
    var args = std.process.args();
    _ = args.next();
    var pids: [16]u32 = undefined;
    var n: usize = 0;
    if (args.next()) |a| {
        if (std.mem.eql(u8, a, "buffer")) return buffer(args.next() orelse usage());
        var x: ?[]const u8 = a;
        while (x) |s| : (x = args.next()) {
            if (n == pids.len) usage();
            pids[n] = std.fmt.parseInt(u32, s, 10) catch usage();
            n += 1;
        }
    } else n = find(&pids);
    if (n == 0) return 1;
    var bus = sysbus.Bus.open() orelse {
        std.io.getStdErr().writeAll("ame-smooth: システムの D-Bus につながりません\n") catch {};
        return 1;
    };
    defer bus.close();
    var bad = false;
    for (pids[0..n]) |p| bad = !raise(&bus, p) or bad;
    return @intFromBool(bad);
}

fn buffer(v: []const u8) u8 {
    var b: [16]u8 = undefined;
    const q: u32 = if (std.mem.eql(u8, v, "off")) original() else std.fmt.parseInt(u32, v, 10) catch usage();
    if (q < 16 or q > 8192) usage();
    var ch = std.process.Child.init(&.{ "pw-metadata", "-n", "settings", "0", "clock.min-quantum", std.fmt.bufPrint(&b, "{d}", .{q}) catch unreachable }, std.heap.page_allocator);
    ch.stdout_behavior = .Ignore;
    const t = ch.spawnAndWait() catch return 1;
    return @intFromBool(t != .Exited or t.Exited != 0);
}

/// 設定ファイルに書いてある下限(PipeWire 本体の性質に残っている。読めなければ PipeWire の既定)
fn original() u32 {
    var ar = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer ar.deinit();
    const r = @import("ame_lib").run.run(.{ .allocator = ar.allocator(), .argv = &.{ "pw-cli", "info", "0" }, .max_output_bytes = 1 << 20 }) catch return 32;
    const key = "default.clock.min-quantum = \"";
    const i = (std.mem.indexOf(u8, r.stdout, key) orelse return 32) + key.len;
    const e = std.mem.indexOfScalarPos(u8, r.stdout, i, '"') orelse return 32;
    return std.math.clamp(std.fmt.parseInt(u32, r.stdout[i..e], 10) catch 32, 16, 8192);
}

/// 自分の音の仕組みのプロセス(ほかの人のものは rtkit が断る)
fn find(out: []u32) usize {
    var d = std.fs.openDirAbsolute("/proc", .{ .iterate = true }) catch return 0;
    defer d.close();
    var n: usize = 0;
    var it = d.iterate();
    while (it.next() catch null) |e| {
        const pid = std.fmt.parseInt(u32, e.name, 10) catch continue;
        var pb: [64]u8 = undefined;
        var b: [32]u8 = undefined;
        const nm = std.mem.trimRight(u8, d.readFile(std.fmt.bufPrint(&pb, "{d}/comm", .{pid}) catch continue, &b) catch continue, "\n");
        const ours = for ([_][]const u8{ "pipewire", "pipewire-pulse", "wireplumber" }) |k| {
            if (std.mem.eql(u8, nm, k)) break true;
        } else false;
        if (!ours or n == out.len) continue;
        out[n] = pid;
        n += 1;
    }
    return n;
}

const Sched = struct { rt: bool, nice: i64 };

/// /proc/<pid>/task/<tid>/stat から(名前にかっこや空白が入ることがあるので、最後の ) の後ろを読む)
fn sched(stat: []const u8) ?Sched {
    const i = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return null;
    var it = std.mem.tokenizeAny(u8, stat[i + 1 ..], " \n");
    var k: usize = 3; // 3 番目(状態)から
    var nice: i64 = 0;
    while (it.next()) |v| : (k += 1) {
        if (k == 19) nice = std.fmt.parseInt(i64, v, 10) catch return null;
        if (k == 41) return .{ .rt = !std.mem.eql(u8, v, "0"), .nice = nice };
    }
    return null;
}

fn raise(bus: *sysbus.Bus, pid: u32) bool {
    var pb: [64]u8 = undefined;
    var d = std.fs.openDirAbsolute(std.fmt.bufPrint(&pb, "/proc/{d}/task", .{pid}) catch return false, .{ .iterate = true }) catch return false;
    defer d.close();
    var ok = true;
    var it = d.iterate();
    while (it.next() catch null) |e| {
        const tid = std.fmt.parseInt(u32, e.name, 10) catch continue;
        var fb: [48]u8 = undefined;
        var cb: [32]u8 = undefined;
        var sb: [1024]u8 = undefined;
        const nm = std.mem.trimRight(u8, d.readFile(std.fmt.bufPrint(&fb, "{d}/comm", .{tid}) catch continue, &cb) catch continue, "\n");
        const s = sched(d.readFile(std.fmt.bufPrint(&fb, "{d}/stat", .{tid}) catch continue, &sb) catch continue) orelse continue;
        const loop = std.mem.startsWith(u8, nm, "data-loop");
        if (s.rt or (!loop and (tid != pid or s.nice <= NICE))) continue;
        const done = if (loop) call(bus, "MakeThreadRealtimeWithPID", pid, tid, PRIO) else call(bus, "MakeThreadHighPriorityWithPID", pid, tid, NICE);
        const w = std.io.getStdOut().writer();
        if (done) {
            w.print("{d}/{d} {s}: {s}\n", .{ pid, tid, nm, if (loop) "優先処理にした" else "優先度を上げた" }) catch {};
        } else {
            ok = false;
            std.io.getStdErr().writer().print("ame-smooth: {d}/{d} {s}: {s}\n", .{ pid, tid, nm, bus.err() }) catch {};
        }
    }
    return ok;
}

fn call(bus: *sysbus.Bus, method: [*:0]const u8, pid: u32, tid: u32, v: i32) bool {
    const m = c.dbus_message_new_method_call(RT, "/org/freedesktop/RealtimeKit1", RT, method) orelse return false;
    var p: u64 = pid;
    var t: u64 = tid;
    var x = v;
    // 優先処理の強さは正の数(u)、優先度は負の数(i)
    _ = c.dbus_message_append_args(m, c.DBUS_TYPE_UINT64, &p, c.DBUS_TYPE_UINT64, &t, @as(c_int, if (v > 0) c.DBUS_TYPE_UINT32 else c.DBUS_TYPE_INT32), &x, c.DBUS_TYPE_INVALID);
    const r = bus.send(m) orelse return false;
    c.dbus_message_unref(r);
    return true;
}

test sched {
    const T = std.testing;
    const head = "12 (data) loop (0) S 1 1 1 0 -1 4194304 0 0 0 0 0 0 0 0 ";
    // 18 = 優先度、19 = nice、…、40 = リアルタイムの優先度、41 = 方針
    try T.expectEqual(Sched{ .rt = false, .nice = 0 }, sched(head ++ "20 0 3 0 100 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 17 5 0 0 0").?);
    try T.expectEqual(Sched{ .rt = true, .nice = -11 }, sched(head ++ "-21 -11 3 0 100 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 17 5 20 2 0").?);
    try T.expect(sched("x") == null);
}
