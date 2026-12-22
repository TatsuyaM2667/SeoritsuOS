// 作戦空間「水鏡の裏側」の裏返りの時刻(画面にも OS にも依存しない部分。src/desktop/opsflip.zig が使う)。
// 見本: claude.ai のキャンバス「SeoritsuOS ロゴ案」の「作戦空間 水鏡の裏側」。
//
// 入る(1.4 秒): 0.0 窓が左へ退く → 0.1 世界が地平線へたたまれる → 0.4 一本の線が朱に光る →
//   0.55 色・壁紙・ロゴが入れ替わる → 0.6 裏側として開く → 0.9 枠の角が締まり、縦バーが上から 50ms ずつ変わる →
//   1.0〜1.4 ◈ に近い順にパネルが下から浮かぶ。
// 短い入り方(10 分以内の再入場、0.6 秒): パネルは待たずに裏返るだけ。
// 出る(0.6 秒): パネルが 0.15 秒で消える。0.0〜0.3 たたまれ、線の瞬間に色が戻る。0.3〜0.6 開く。
const std = @import("std");
const ease = @import("ease.zig");
const B = ease.Bezier;

pub const Kind = enum { enter, enter_short, exit };

const fold_in = B{ .x1 = 0.55, .y1 = 0, .x2 = 1, .y2 = 0.45 };
const open_ = B{ .x1 = 0.2, .y1 = 0.9, .x2 = 0.3, .y2 = 1.08 }; // 開くときはわずかに行き過ぎて戻る
const out_ = B{ .x1 = 0, .y1 = 0, .x2 = 0.58, .y2 = 1 };

pub fn duration(k: Kind) f32 {
    return switch (k) {
        .enter => 1.4,
        .enter_short, .exit => 0.6,
    };
}

/// ある時刻の見た目
pub const Look = struct {
    /// 世界の縦の縮み(1 = ふつう、0 = 地平線の一本の線)
    fold: f32 = 1,
    /// 地平線の線の光(0〜1)
    glow: f32 = 0,
    /// 朱鏡の配色か(線の瞬間に一度に切り替わる)
    ops: bool = false,
    /// 枠の角の締まり(0 = 丸い、1 = 直角と括弧)
    corner: f32 = 0,
    /// 縦バーの札の始まり(1 段目)。i 段目は bar0 - i * 0.05 秒分だけ遅れる(barAt で読む)
    bar_t: f32 = 0,
    /// パネルの出の時刻(パネルの順番 j で panelAt を読む)
    panel_t: f32 = 0,
    /// パネル全体の濃さ(出るときに 0.15 秒で消える)
    panels: f32 = 1,
};

/// 時刻 t(秒)の見た目。t が duration 以上なら最後の形
pub fn at(k: Kind, t: f32) Look {
    var l = Look{};
    switch (k) {
        .enter => {
            l.fold = if (t < 0.1) 1 else if (t < 0.4) 1 - fold_in.at((t - 0.1) / 0.3) else if (t < 0.6) 0 else open_.at((t - 0.6) / 0.3);
            l.glow = lineGlow(t, 0.35, 0.4, 0.6, 0.75);
            l.ops = t >= 0.55;
            l.corner = ease.span(t, 0.9, 0.35, out_);
            l.bar_t = t - 0.9;
            l.panel_t = t - 1.0;
        },
        .enter_short => {
            l.fold = if (t < 0.2) 1 - fold_in.at(t / 0.2) else if (t < 0.3) 0 else open_.at((t - 0.3) / 0.3);
            l.glow = lineGlow(t, 0.15, 0.2, 0.3, 0.4);
            l.ops = t >= 0.25;
            l.corner = ease.span(t, 0.3, 0.3, out_);
            l.bar_t = (t - 0.3) * 2.5; // 札は同じ順で、速く
            l.panel_t = 10; // パネルは待たない
        },
        .exit => {
            l.fold = if (t < 0.3) 1 - fold_in.at(t / 0.3) else open_.at((t - 0.3) / 0.3);
            l.glow = lineGlow(t, 0.25, 0.3, 0.3, 0.42);
            l.ops = t < 0.3;
            l.corner = 1 - ease.span(t, 0.3, 0.3, out_);
            l.bar_t = if (t < 0.3) 10 else -1; // 色と一緒に一度に戻す
            l.panel_t = 10;
            l.panels = 1 - std.math.clamp(t / 0.15, 0, 1);
        },
    }
    return l;
}

/// 線の光: a〜b で上がり、b〜c で灯り続け、c〜d で消える
fn lineGlow(t: f32, a: f32, b: f32, c: f32, d: f32) f32 {
    if (t <= a or t >= d) return 0;
    if (t < b) return (t - a) / (b - a);
    if (t <= c) return 1;
    return 1 - (t - c) / (d - c);
}

/// 縦バーの i 段目の札への変わり具合(0 = 液体のタグ、1 = 四角い札)。上から 50ms ずつ遅れる
pub fn barAt(l: Look, i: usize) f32 {
    const t = l.bar_t - @as(f32, @floatFromInt(i)) * 0.05;
    return ease.span(t, 0, 0.25, out_);
}

/// j 番目(◈ に近い順)のパネルの出(0〜1)。n 枚を 1.0〜1.4 秒の間に出し終える
pub fn panelAt(l: Look, j: usize, n: usize) f32 {
    const step: f32 = if (n > 1) 0.15 / @as(f32, @floatFromInt(n - 1)) else 0;
    return ease.span(l.panel_t - @as(f32, @floatFromInt(j)) * step, 0, 0.25, out_) * l.panels;
}

test "入るときの段" {
    const x = std.testing.expect;
    try x(at(.enter, 0).fold == 1 and !at(.enter, 0).ops);
    try x(at(.enter, 0.5).fold == 0 and at(.enter, 0.5).glow == 1);
    try x(!at(.enter, 0.54).ops and at(.enter, 0.56).ops);
    try x(@abs(at(.enter, 1.4).fold - 1) < 0.001 and at(.enter, 1.4).corner > 0.99);
    // 縦バーは上から順に
    const l = at(.enter, 1.0);
    try x(barAt(l, 0) > barAt(l, 1) and barAt(l, 1) > barAt(l, 2));
    // パネルは 1.4 秒で出し終える
    try x(panelAt(at(.enter, 1.4), 5, 6) > 0.99 and panelAt(at(.enter, 0.99), 0, 6) == 0);
}

test "出るときと短い入り方" {
    const x = std.testing.expect;
    try x(at(.exit, 0).ops and !at(.exit, 0.31).ops);
    try x(at(.exit, 0.2).panels == 0 and at(.exit, 0.3).fold == 0);
    try x(@abs(at(.exit, 0.6).fold - 1) < 0.001 and at(.exit, 0.6).corner < 0.01);
    try x(at(.enter_short, 0.6).ops and panelAt(at(.enter_short, 0.1), 0, 6) > 0.99);
}
