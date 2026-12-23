// ロックに入るときのアニメ「一滴が落ちる」: 時計の下へ一滴が落ち、広がる六角形の波紋の内側がロック画面になる。
//
// ロック中はコンポジタがデスクトップを見せないので、ロックを頼む直前に画面を 1 枚ずつ撮っておき(wincap.zig)、
// すぐにロックして、ふつうに描いたロック画面の上に、穴のあいたその絵を重ねる(幕とロゴは desktop/intro.zig)。
// 撮るのを待つのは WAIT_MS まで。間に合わなくても必ずロックする。
const std = @import("std");
const c = @import("../c.zig");
const gfx = @import("../gfx/gfx.zig");
const appmod = @import("../core/app.zig");
const App = appmod.App;
const Output = appmod.Output;
const Surface = @import("../core/surface.zig").Surface;
const loop = @import("../platform/loop.zig");
const wincap = @import("../wm/wincap.zig");
const intro = @import("../desktop/intro.zig");
const ease = @import("ame_lib").ease;

const ca = std.heap.c_allocator;

const MAX = 8;
/// 画面を撮るのを待つ上限
const WAIT_MS: u64 = 200;
/// アニメの長さ(見本の秒)と、流す速さ(0.5 = 1.8 秒かける)
const DUR: f32 = 0.9;
const SPEED: f32 = 0.5;

const Shot = struct {
    out: ?*Output = null,
    cap: wincap.Capture = .{ .ctx = undefined, .done = onShot },
    px: ?wincap.Pixels = null,
    tex: c.GLuint = 0,
};

const State = struct {
    app: ?*App = null,
    /// 撮っている間(まだロックしていない)
    waiting: bool = false,
    timer: ?loop.Timer = null,
    shots: [MAX]Shot = [_]Shot{.{}} ** MAX,
    /// アニメの最初の 1 枚を描いた時刻(0 = まだ)
    start_ms: u64 = 0,
    on: bool = false,
};
var st: State = .{};

/// 画面を撮ってからロックする。見せられないとき(設定で切っている・撮れない)は、すぐにロックする
pub fn lock(app: *App) []const u8 {
    if (st.waiting) return "ok";
    if (app.lock.locked or !app.cfg.lock_enabled or !intro.allowed(app)) return app.lock.lock();
    const tm = st.timer orelse blk: {
        const t = loop.Timer.init() catch return app.lock.lock();
        app.loop.add(t.fd, c.EPOLLIN, app, onTimer) catch {
            _ = c.close(t.fd);
            return app.lock.lock();
        };
        st.timer = t;
        break :blk t;
    };
    clear();
    st.app = app;
    var n: usize = 0;
    for (app.outputs.items) |o| {
        if (n >= MAX) break;
        const s = &st.shots[n];
        s.* = .{ .out = o };
        s.cap.ctx = s;
        if (s.cap.startOutput(app, o.wl)) n += 1 else s.out = null;
    }
    if (n == 0) return app.lock.lock();
    st.waiting = true;
    tm.arm(WAIT_MS, 0);
    return "ok";
}

fn onShot(ctx: *anyopaque, got: ?wincap.Pixels) void {
    const s: *Shot = @ptrCast(@alignCast(ctx));
    s.px = got;
    for (&st.shots) |*x| if (x.cap.active) return;
    go();
}

fn onTimer(_: *anyopaque, _: c_int, _: u32) void {
    if (st.timer) |t| t.ack();
    go();
}

/// 撮れたぶんで、ロックする
fn go() void {
    if (!st.waiting) return;
    st.waiting = false;
    if (st.timer) |t| t.disarm();
    for (&st.shots) |*s| s.cap.cancel();
    const app = st.app orelse return;
    for (st.shots) |s| if (s.px != null) {
        st.on = true;
    };
    _ = app.lock.lock();
    if (!app.lock.locked) clear();
}

/// アニメの時刻(見本の秒)
fn now() f32 {
    return if (st.start_ms == 0) 0 else @as(f32, @floatFromInt(loop.nowMs() -| st.start_ms)) / 1000 * SPEED;
}

/// ロック画面の時計などを、まだ出さずに待つか(波紋が広がってから現れる)
pub fn holding() bool {
    return st.on and now() < 0.5;
}

/// 描き終えたロック画面の上に、穴のあいたデスクトップの絵・波紋・一滴・ロゴを重ねる。まだ動いていれば true
pub fn over(app: *App, s: *Surface, out: ?*Output, cv: *gfx.Canvas) bool {
    if (!st.on) return false;
    if (st.start_ms == 0) st.start_ms = loop.nowMs();
    const t = now();
    if (t >= DUR) {
        clear(); // 描画の中なので GL の文脈がある
        return false;
    }
    const sh = for (&st.shots) |*x| {
        if (x.out != null and x.out == out) break x;
    } else return true;
    if (sh.px) |px| {
        sh.tex = gfx.uploadImage(px.px.ptr, @intCast(px.w), @intCast(px.h));
        ca.free(px.px);
        sh.px = null;
    }
    if (sh.tex == 0) return true; // この画面は撮れなかった
    const W: f32 = @floatFromInt(s.width);
    const H: f32 = @floatFromInt(s.height);
    const seg = ease.seg;
    const x = W / 2;
    const y = H * 0.45; // 一滴が落ちる所(時計と電池の下)
    const L = H * 0.15; // ロゴの大きさ
    const fall = seg(t, 0, 0.28);
    const open = seg(t, 0.28, 0.78);
    // 画面のいちばん遠い角まで届く、六角形の半径
    const R = (@max(x / 0.866, H - y + x * 0.577)) * 1.03 * ease.cubicOut(open);
    intro.veil(app, cv, W, H, @floatFromInt(s.scale), .{
        .c = .{ x, y },
        .hole = R,
        .r1 = .{ R, 1 - seg(open, 0.7, 1) },
        .r2 = .{ R * 0.82, 0.5 * (1 - seg(open, 0.5, 1)) },
        .tex = sh.tex,
        .bright = 1 - fall * 0.25,
        .line = 1.6 * W / 400,
    });
    if (fall < 1) {
        intro.waterdrop(cv, x, -0.06 * H + (y + 0.06 * H) * ease.cubicIn(fall), L * 5 / 64);
    } else {
        const q = seg(t, 0.3, 0.62);
        const gone = 1 - seg(t, 0.68, DUR); // ロック画面にロゴは無いので、時計が出そろう頃に消える
        intro.logo(cv, x, y, L * (0.3 + 0.7 * ease.back(q)), .{ .ring = q * gone, .dot = gone });
    }
    return true;
}

/// キーかクリックで、残りを飛ばす(次の 1 枚からロック画面だけ)
pub fn skip() void {
    if (st.on) st.start_ms = loop.nowMs() -| @as(u64, @intFromFloat(DUR / SPEED * 1000 + 1));
}

/// 片付ける(GL の文脈があるときに呼ぶ。撮っただけの絵はどこでも捨てられる)
pub fn clear() void {
    if (st.start_ms != 0) intro.freeParts();
    st.on = false;
    st.start_ms = 0;
    for (&st.shots) |*s| {
        s.cap.cancel();
        if (s.px) |px| ca.free(px.px);
        if (s.tex != 0) c.glDeleteTextures(1, &s.tex);
        s.* = .{};
    }
}

/// 出力が抜かれた(app.zig)。撮っている途中なら、その出力は待たない
pub fn outputRemoved(o: *Output) void {
    for (&st.shots) |*s| if (s.out == o) {
        s.cap.cancel();
        s.out = null;
    };
}
