// 作戦空間「水鏡の裏側」の裏返り: 作戦空間(タグ ops.TAG)に入る・出るときの時刻を持ち、
// 壁紙(地平線へたたむ)・テーマ(朱鏡の配色)・枠(角と括弧)・縦バー(札)・パネルがここを読む。時刻は src/lib/flip.zig。
// 入るときはタグが変わった瞬間から、出るときは ops.command の hide から(パネルを 0.15 秒で消してからタグを戻す)。
// 動いている間だけ透明なオーバーレイでキーとクリックを受け、最後まで飛ばす。reduce-motion なら色だけすぐ切り替える。
// 試すとき: AME_OPS_AT=0.4 で入るときのその時刻の絵のまま止める(AME_OPS_KIND=short|exit で別の段)。
const std = @import("std");
const c = @import("../c.zig");
const gfx = @import("../gfx/gfx.zig");
const appmod = @import("../core/app.zig");
const App = appmod.App;
const Output = appmod.Output;
const surface = @import("../core/surface.zig");
const Surface = surface.Surface;
const loop = @import("../platform/loop.zig");
const flip = @import("ame_lib").flip;

const TAG: u32 = 1 << 21; // ops.TAG と同じ(循環 import を避ける)
const MAX = 8;
/// これより短い間にもう一度入るときは、パネルを待たない短い入り方
const SHORT_MS: u64 = 10 * 60_000;

const State = struct {
    app: ?*App = null,
    /// どれかの画面が作戦空間にいる
    in: bool = false,
    kind: ?flip.Kind = null,
    t0: u64 = 0,
    left_ms: u64 = 0,
    /// 前に知らせた配色(変わったらテーマとカーソルを切り替える)
    pal: bool = false,
    views: [MAX]?*Surface = [_]?*Surface{null} ** MAX,
    timer: ?loop.Timer = null,
    back_tags: u32 = 1,
    freeze: ?struct { k: flip.Kind, t: f32 } = null,
    env_read: bool = false,
};
var st: State = .{};

fn readEnv() void {
    if (st.env_read) return;
    st.env_read = true;
    const v = std.posix.getenv("AME_OPS_AT") orelse return;
    const t = std.fmt.parseFloat(f32, v) catch return;
    const k = std.posix.getenv("AME_OPS_KIND") orelse "";
    st.freeze = .{ .k = if (std.mem.eql(u8, k, "short")) .enter_short else if (std.mem.eql(u8, k, "exit")) .exit else .enter, .t = t };
}

/// 今の見た目
pub fn look() flip.Look {
    readEnv();
    if (st.freeze) |f| if (st.in or f.k == .exit) return flip.at(f.k, f.t);
    if (st.kind) |k| {
        const t = @as(f32, @floatFromInt(loop.nowMs() -| st.t0)) / 1000;
        if (t < flip.duration(k)) return flip.at(k, t);
        finish();
    }
    return flip.at(if (st.in) .enter else .exit, 10);
}

/// 裏返りの最中か(壁紙・枠は、この間は毎コマ描く)
pub fn moving() bool {
    if (st.freeze != null) return false;
    _ = look();
    return st.kind != null;
}

/// 朱鏡の配色か(テーマが読む)
pub fn palette() bool {
    const p = look().ops;
    if (p != st.pal) {
        st.pal = p;
        if (st.app) |a| paletteChanged(a, p);
    }
    return p;
}

fn paletteChanged(app: *App, p: bool) void {
    if (app.wm) |w| w.opsCursor(p);
    app.redrawAll();
    if (app.wm) |w| w.themeChanged();
}

fn begin(app: *App, k: flip.Kind) void {
    st.app = app;
    if (app.cfg.reduce_motion) {
        st.kind = null;
        _ = palette();
        return;
    }
    st.kind = k;
    st.t0 = loop.nowMs();
    for (app.outputs.items) |o| addView(app, o);
    app.redrawAll();
}

fn finish() void {
    st.kind = null;
    if (st.app) |a| a.reap_pending = true;
}

/// 画面のタグが変わった(Output.tagsChanged): 作戦空間に入った・出た
pub fn tagsChanged(o: *Output) void {
    const app = o.app;
    st.app = app;
    var vis = false;
    for (app.outputs.items) |x| if (x.focused_tags == TAG) {
        vis = true;
    };
    if (vis == st.in) return;
    st.in = vis;
    if (vis) {
        const short = st.left_ms != 0 and loop.nowMs() -| st.left_ms < SHORT_MS;
        begin(app, if (short) .enter_short else .enter);
    } else {
        st.left_ms = loop.nowMs();
        // ops.command から出るときは、もう出る段が始まっている
        if (st.kind != .exit) begin(app, .exit);
    }
}

/// ops.command の hide: パネルを 0.15 秒で消してからタグを戻す。すぐ戻すべきなら false
pub fn leaveLater(app: *App, back: u32) bool {
    if (app.cfg.reduce_motion or st.kind == .exit or !st.in) return false;
    if (st.timer == null) {
        st.timer = loop.Timer.init() catch return false;
        app.loop.add(st.timer.?.fd, c.EPOLLIN, app, onTimer) catch {
            st.timer = null;
            return false;
        };
    }
    st.back_tags = back;
    begin(app, .exit);
    st.timer.?.arm(150, 0);
    return true;
}

fn onTimer(ctx: *anyopaque, tfd: c_int, _: u32) void {
    var x: u64 = 0;
    _ = c.read(tfd, &x, 8);
    const app: *App = @ptrCast(@alignCast(ctx));
    app.focusTags(st.back_tags);
}

// ---- 飛ばすための透明なオーバーレイ ----

fn addView(app: *App, o: *Output) void {
    for (st.views) |v| if (v) |s| if (s.output == @as(?*anyopaque, o)) return;
    const slot = for (&st.views) |*v| {
        if (v.* == null) break v;
    } else return;
    const s = Surface.createLayer(app, .{ .ctx = &st, .draw = draw, .pointer = pointer, .key = key }, .{
        .layer = c.ZWLR_LAYER_SHELL_V1_LAYER_OVERLAY,
        .anchor = c.ZWLR_LAYER_SURFACE_V1_ANCHOR_TOP | c.ZWLR_LAYER_SURFACE_V1_ANCHOR_BOTTOM | c.ZWLR_LAYER_SURFACE_V1_ANCHOR_LEFT | c.ZWLR_LAYER_SURFACE_V1_ANCHOR_RIGHT,
        .exclusive = -1,
        .keyboard = c.ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_EXCLUSIVE,
        .namespace = "ame-opsflip",
        .output = o.wl,
    }) catch return;
    s.output = o;
    s.schedule();
    slot.* = s;
}

fn draw(_: *anyopaque, _: *Surface, _: *gfx.Canvas, _: f32) bool {
    // 何も描かない(透明)。終わったら片付ける
    return moving();
}

fn skip() void {
    if (st.kind == .exit) {
        // 出る段を飛ばす: まだタグを戻していなければすぐ戻す
        if (st.timer) |*t| t.arm(0, 0);
        if (st.app) |a| if (st.in) a.focusTags(st.back_tags);
    }
    st.kind = null;
    _ = palette();
    if (st.app) |a| {
        a.reap_pending = true;
        a.redrawAll();
    }
}

fn pointer(_: *anyopaque, _: *Surface, ev: surface.PointerEvent) void {
    if (ev.kind == .press) skip();
}

fn key(_: *anyopaque, _: *Surface, _: surface.KeyEvent) void {
    skip();
}

/// メインループから: 終わったらオーバーレイを外し、最後の配色を知らせる
pub fn reap(app: *App) void {
    if (moving()) return;
    _ = app;
    for (&st.views) |*v| if (v.*) |s| {
        s.destroy();
        v.* = null;
    };
    _ = palette();
}

pub fn outputRemoved(o: *Output) void {
    for (&st.views) |*v| if (v.*) |s| if (s.output == @as(?*anyopaque, o)) {
        s.destroy();
        v.* = null;
    };
}
