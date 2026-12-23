// OS と WM で起きたことを、キャラクターの手の動きの順番に変える(筒・糸・光の道の操作卓。src/desktop/drum.zig)。
// 画面にも OS にも触れない。種類ごとに 1 つだけ待たせるので、続いた出来事は最後の 1 つにまとまる。
const std = @import("std");
const Op = @import("drum.zig").Op;

/// 動きと動きの間
pub const GAP: f32 = 0.8;
/// これより古い出来事には、もう手を出さない
pub const STALE: f32 = 6;
/// 拍と和音の間(ビルド中はプロセスが次々に起きるので)
pub const BEAT_GAP: f32 = 3;
/// 高い負荷が続く間、同じ動きを繰り返す間
const LOAD_GAP: f32 = 12;
/// 高い負荷とみなす・終わったとみなす使用率(5 秒の平均)
const HIGH: f32 = 0.85;
const LOW: f32 = 0.75;
/// 何も起きない間の仕事の順。回すのを多めに
const PLAN = [_]Op{ .spin, .tap, .spin, .type, .spin, .spin, .press, .spin, .flip, .flip, .spin, .tap, .spin, .spin, .type };

pub const Cue = struct {
    op: Op,
    /// 糸の番号(タグ 0〜8)
    tag: u4 = 0,
    core: u16 = 0,
    name: [24]u8 = undefined,
    len: u8 = 0,
    t: f32 = 0,

    pub fn text(self: *const Cue) []const u8 {
        return self.name[0..self.len];
    }
};

pub const Event = union(enum) {
    tag: u4,
    window: struct { tag: u4, name: []const u8 },
    /// 一度に起きた重いプロセスの数と、いちばん重いものの名前・動いたコア
    spawn: struct { n: usize = 1, name: []const u8 = "", core: u16 = 0, tag: u4 = 0 },
    /// 5 秒の平均の使用率と、ビルド中か
    load: struct { avg: f32, building: bool },
};

/// 待っている出来事。並びが優先の順: 窓をひらく > タグ > プロセス > 負荷(見回りは最後)
pub const Queue = struct {
    slot: [4]?Cue = .{null} ** 4,
    end_t: f32 = -100,
    beat_t: f32 = -100,
    load_t: f32 = -100,
    high: bool = false,
    seq: usize = 0,
    /// 次に筒を逆へ回すまでに、ふつうの向きへ回す回数
    ahead: u8 = 2,

    pub fn push(self: *Queue, ev: Event, t: f32) void {
        switch (ev) {
            .window => |w| self.slot[0] = named(.{ .op = .pull, .tag = w.tag, .t = t }, w.name),
            .tag => |g| self.slot[1] = .{ .op = .pluck, .tag = g, .t = t },
            .spawn => |p| {
                if (p.n == 0 or t - self.beat_t < BEAT_GAP) return;
                self.slot[2] = named(.{ .op = if (p.n > 1) .chord else .beat, .tag = p.tag, .core = p.core, .t = t }, p.name);
            },
            .load => |l| {
                const was = self.high;
                self.high = l.avg >= if (was) LOW else HIGH;
                if (!self.high) {
                    self.slot[3] = null;
                    return;
                }
                if (was and t - self.load_t < LOAD_GAP) return;
                self.load_t = t;
                self.slot[3] = .{ .op = if (l.building) .open else .calm, .t = t };
            },
        }
    }

    /// 次の動き。busy: いま手が動いている(途中では切らない)
    pub fn next(self: *Queue, busy: bool, t: f32) ?Cue {
        if (busy) {
            self.end_t = t;
            return null;
        }
        if (t - self.end_t < GAP) return null;
        for (&self.slot, 0..) |*s, i| if (s.*) |q| {
            s.* = null;
            if (t - q.t > STALE) continue;
            if (i == 2) self.beat_t = t;
            return q;
        };
        return null;
    }

    /// 何も起きない間も、手を休めずに次の仕事へ(間は 0.3 〜 0.6 秒)。出来事が待っていれば、そちらに譲る
    pub fn patrol(self: *Queue, t: f32) ?Op {
        if (t - self.end_t < 0.3 + 0.15 * @as(f32, @floatFromInt(self.seq % 3))) return null;
        for (self.slot) |q| if (q != null) return null;
        defer self.seq += 1;
        const op = PLAN[self.seq % PLAN.len];
        if (op != .spin) return op;
        if (self.ahead > 0) {
            self.ahead -= 1;
            return op;
        }
        self.ahead = 2 + @as(u8, @intFromBool(@mod(t * 100, 2) < 1)); // 3 回か 4 回に 1 回。始めた時刻しだいなので、毎回は同じ順にならない
        return .back;
    }
};

fn named(q: Cue, name: []const u8) Cue {
    var o = q;
    var n = @min(name.len, o.name.len);
    while (n > 0 and n < name.len and (name[n] & 0xC0) == 0x80) n -= 1; // UTF-8 の途中で切らない
    @memcpy(o.name[0..n], name[0..n]);
    o.len = @intCast(n);
    return o;
}

const t_ = std.testing;

test "出来事: 続いたタグの切り替えは、最後の 1 つにまとまる" {
    var q = Queue{};
    for ([_]u4{ 1, 4, 2 }) |g| q.push(.{ .tag = g }, 10);
    const c = q.next(false, 10).?;
    try t_.expect(c.op == .pluck and c.tag == 2);
    try t_.expect(q.next(false, 20) == null);
}

test "出来事: 動いている間は切らず、終わってから間をあける" {
    var q = Queue{};
    q.push(.{ .tag = 1 }, 10);
    try t_.expect(q.next(true, 10) == null);
    try t_.expect(q.next(true, 11) == null);
    try t_.expect(q.next(false, 11 + GAP - 0.05) == null);
    try t_.expect(q.next(false, 11 + GAP + 0.01) != null);
    // 古くなった出来事には手を出さない
    q.push(.{ .tag = 1 }, 20);
    try t_.expect(q.next(false, 20 + STALE + 1) == null);
}

test "出来事: 窓 > タグ > プロセス > 負荷 の順。拍は続けて振らない" {
    var q = Queue{};
    q.push(.{ .load = .{ .avg = 0.9, .building = true } }, 10);
    q.push(.{ .spawn = .{ .name = "zig", .core = 3 } }, 10);
    q.push(.{ .tag = 1 }, 10);
    q.push(.{ .window = .{ .tag = 2, .name = "Zed" } }, 10);
    const want = [_]Op{ .pull, .pluck, .beat, .open };
    for (want) |op| {
        const c = q.next(false, 11).?;
        try t_.expectEqual(op, c.op);
        if (op == .pull) try t_.expectEqualStrings("Zed", c.text());
        if (op == .beat) try t_.expectEqual(@as(u16, 3), c.core);
    }
    q.push(.{ .spawn = .{ .n = 2 } }, 12);
    try t_.expect(q.next(false, 12) == null);
    q.push(.{ .spawn = .{ .n = 2 } }, 15);
    try t_.expect(q.next(false, 15).?.op == .chord);
    // 負荷は続いている間、間をあけて繰り返す。下がったら待っている分もやめる
    q.push(.{ .load = .{ .avg = 0.8, .building = false } }, 16);
    try t_.expect(q.next(false, 16) == null);
    q.push(.{ .load = .{ .avg = 0.8, .building = false } }, 23);
    q.push(.{ .load = .{ .avg = 0.5, .building = false } }, 24);
    try t_.expect(q.next(false, 24) == null);
}

test "見回り: 筒を逆へ回すのは 3 回か 4 回に 1 回で、続けては逆へ回さない" {
    var q = Queue{};
    var run: usize = 0;
    var seen = [_]usize{0} ** 5;
    for (0..600) |i| {
        const t = @as(f32, @floatFromInt(i)) * 3.017;
        _ = q.next(true, t);
        switch (q.patrol(t + 0.61).?) {
            .spin => run += 1,
            .back => {
                seen[run] += 1;
                run = 0;
            },
            else => {},
        }
        try t_.expect(run <= 3);
    }
    try t_.expect(seen[0] == 0 and seen[1] == 0 and seen[2] > 10 and seen[3] > 10);
}

test "見回り: 半分は筒を回し、休まず続け、出来事には譲る" {
    var q = Queue{};
    var spins: usize = 0;
    var back: usize = 0;
    for (0..PLAN.len) |i| {
        const t = @as(f32, @floatFromInt(i)) * 3;
        _ = q.next(true, t);
        try t_.expect(q.patrol(t + 0.1) == null);
        switch (q.patrol(t + 0.61).?) {
            .spin => spins += 1,
            .back => back += 1,
            else => {},
        }
    }
    try t_.expect((spins + back) * 2 >= PLAN.len and back == 2);
    _ = q.next(true, 100);
    q.push(.{ .tag = 1 }, 100);
    try t_.expect(q.patrol(100.7) == null);
    try t_.expect(q.next(false, 100.9) != null and q.patrol(101) != null);
}
