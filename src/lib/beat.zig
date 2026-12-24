// 音楽のビジュアライザーの、音の読み方(desktop/visualizer.zig が使う)。ame-hamon の 48 本の棒(50Hz〜12kHz を対数で等分、0 … 1)から、
// キック・スネア・ハイハットの鳴った瞬間と、低音の強さを決める。画面にも OS にも触れない。
const std = @import("std");

pub const BARS = 48;

/// 見た目の種類。off は出さない
pub const Style = enum {
    /// 足元に広がる水の輪
    bloom,
    /// 体をぐるりと囲む、つながった光の幕
    curtain,
    /// 体をぐるりと囲む、とげの立つ透明な磁性流体の輪
    ferro,
    /// 足元から噴き上がり、外へ弧を描いて落ちる水の膜
    fountain,
    /// 音の高さごとに伸び縮みする、56 本の噴き上げ
    jets,
    /// 隣へ跳んで交差し、編み目の冠になる水
    arches,
    /// 体のまわりを、らせんに昇る水
    vortex,
    /// 腰の傾いた輪と、頭の後ろの光の輪
    halo,
    off,

    pub fn next(s: Style) Style {
        return if (s == .off) .bloom else @enumFromInt(@intFromEnum(s) + 1);
    }

    pub fn label(s: Style) []const u8 {
        return switch (s) {
            .bloom => "水の輪",
            .curtain => "光の幕",
            .ferro => "磁性流体",
            .fountain => "噴水の傘",
            .jets => "噴水の柱",
            .arches => "噴水のアーチ",
            .vortex => "噴水の渦",
            .halo => "光の環",
            .off => "オフ",
        };
    }
};

/// 急に強くなった瞬間を見つける: ふだんの強さ(slow)より rise だけ上がったら鳴ったとみなし、そこから薄れる
const Onset = struct {
    slow: f32 = 0,
    env: f32 = 0,
    since: f32 = 10,

    fn step(o: *Onset, e: f32, dt: f32, rise: f32, decay: f32) bool {
        o.since += dt;
        const up = e - o.slow;
        o.slow += up * (1 - @exp(-dt * 7));
        o.env *= @exp(-dt * decay);
        if (up < rise or o.since < 0.13) return false;
        o.since = 0;
        o.env = std.math.clamp(0.5 + (up - rise) * 1.6, 0.5, 1);
        return true;
    }
};

/// キックの波が外へ伝わる間(0.9 秒)に鳴りうる数
pub const KICKS = 6;

pub const Music = struct {
    /// なめらかにした棒(描画のコマの速さが音の行の速さと違っても、がたつかない)
    bars: [BARS]f32 = .{0} ** BARS,
    k: Onset = .{},
    s: Onset = .{},
    h: Onset = .{},
    bass: f32 = 0,
    /// 新しい順の、キックの経ってからの秒と強さ
    kicks: [KICKS][2]f32 = .{.{ 100, 0 }} ** KICKS,

    pub fn step(m: *Music, v: *const [BARS]f32, dt: f32) void {
        for (&m.bars, v) |*b, x| b.* += (x - b.*) * (1 - @exp(-dt * @as(f32, if (x > b.*) 40 else 14)));
        for (&m.kicks) |*k| k[0] += dt;
        const low = mean(v[0..4]);
        m.bass += (low - m.bass) * (1 - @exp(-dt * 12));
        if (m.k.step(low, dt, 0.14, 9)) {
            std.mem.copyBackwards([2]f32, m.kicks[1..], m.kicks[0 .. KICKS - 1]);
            m.kicks[0] = .{ 0, m.k.env };
        }
        // スネアは中音から高音までが一度に鳴る。声や楽器は片方だけなので、低い方をとる
        _ = m.s.step(@min(mean(v[22..30]), mean(v[30..40])), dt, 0.13, 7);
        _ = m.h.step(mean(v[43..48]), dt, 0.1, 18);
    }
};

fn mean(v: []const f32) f32 {
    var s: f32 = 0;
    for (v) |x| s += x;
    return s / @as(f32, @floatFromInt(v.len));
}

const t_ = std.testing;

/// 試験の音: ずっと鳴る和音に、0.5 秒ごとのキックと、その間の全体が鳴るスネアを足す
fn song(t: f32, drums: bool) [BARS]f32 {
    var v: [BARS]f32 = undefined;
    for (&v, 0..) |*x, i| {
        x.* = if (i > 14 and i < 26) 0.45 + 0.05 * @sin(t * 3) else 0.1;
        if (!drums) continue;
        if (i < 6) x.* = @max(x.*, 0.9 * @exp(-@mod(t, 0.5) * 9));
        if (i > 18) x.* = @max(x.*, 0.7 * @exp(-@mod(t + 0.75, 1) * 10));
    }
    return v;
}

fn count(fps: f32, drums: bool) [2]usize {
    var m = Music{};
    var n = [2]usize{ 0, 0 };
    var t: f32 = 0;
    while (t < 8) : (t += 1 / fps) {
        const v = song(t, drums);
        m.step(&v, 1 / fps);
        if (t < 1) continue; // 鳴り始めは数えない
        if (m.k.since == 0) n[0] += 1;
        if (m.s.since == 0) n[1] += 1;
    }
    return n;
}

test "拍: キックとスネアを 1 回ずつ数え、描く速さが変わっても同じ" {
    for ([_]f32{ 60, 30, 24 }) |fps| {
        const n = count(fps, true);
        try t_.expect(n[0] >= 13 and n[0] <= 15);
        try t_.expect(n[1] >= 6 and n[1] <= 8);
    }
}

test "拍: 伸びる和音だけでは鳴らない" {
    try t_.expectEqual([2]usize{ 0, 0 }, count(60, false));
}

test "拍: 無音に戻ると消え、値は 0 … 1 に収まる" {
    var m = Music{};
    for (0..600) |i| {
        const v: [BARS]f32 = if (i < 300) song(@as(f32, @floatFromInt(i)) / 60, true) else .{0} ** BARS;
        m.step(&v, 1.0 / 60.0);
        for ([_]f32{ m.k.env, m.s.env, m.h.env, m.bass }) |x| try t_.expect(x >= 0 and x <= 1);
    }
    for ([_]f32{ m.k.env, m.s.env, m.h.env, m.bass, m.bars[3] }) |x| try t_.expect(x < 0.01);
}

test "種類: 順に回って戻る" {
    // 次へ、次へ、で全部を回って最後にオフ
    var x = Style.bloom;
    for (1..std.enums.values(Style).len) |_| x = x.next();
    try t_.expectEqual(Style.off, x);
    try t_.expectEqual(Style.bloom, Style.off.next());
}
