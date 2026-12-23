// 起動アニメ「映る波紋」: ログインした直後に、黒の真ん中から一滴が落ち、白い点と地平線が生まれ、
// 内と外の六角形の輪(ロゴ)が地平線で上下に分かれて現れる。輪は波紋になって広がり、通った所から星の海とデスクトップが見える。
// 枠と縦バーはこの時刻を見て入り(frame.zig・vbar.zig)、ロゴは縦バーの左上へ縮んで小さいロゴと入れ替わる。
//
// 時刻と曲線は、デザインの見本(claude.ai のキャンバス「SeoritsuOS ロゴ案」の「映る波紋 最終版」)の CSS と同じ。
// 始める前に、壁紙の最初の絵(動画なら最初のコマと配色)を黒い幕の下で済ませる(1 秒まで。途中で描くとアニメが止まる)。
// 準備(壁紙が 2 枚描けて、枠が 1 回描けた)が遅いときは、1.00 秒の手前で輪が呼吸するように明滅して待つ(4 秒まで)。
// キャラクターの準備と文字の先読みは、アニメが終わってから(character.zig・app.zig の onWarmTimer)。
// 作りは ripple.zig と同じ全面のオーバーレイ。アニメの間だけ入力を受け、キーかクリックで最後まで飛ばす。
//
// 終了のアニメ「雨を巻き戻す」: ログアウト・再起動・電源オフの前(leave)は、雨が下から昇ってロゴを描き、上へ消えて、
// 真っ黒になってから実行する(動きは lib/rain.zig)。ロックに入るときのアニメは lock/closing.zig(幕とロゴはここのもの)。
// ame-river5-init が最初の起動だけ AME_INTRO=1 を付ける(落ちて再起動したときは出さない)。
const std = @import("std");
const c = @import("../c.zig");
const gfx = @import("../gfx/gfx.zig");
const Color = @import("../gfx/anim.zig").Color;
const appmod = @import("../core/app.zig");
const App = appmod.App;
const Output = appmod.Output;
const surface = @import("../core/surface.zig");
const Surface = surface.Surface;
const loop = @import("../platform/loop.zig");
const sys = @import("../platform/sys.zig");
const lib = @import("ame_lib");
const ease = lib.ease;
const rain = lib.rain;
const B = ease.Bezier;

extern "c" fn unsetenv(name: [*:0]const u8) c_int;

const MAX = 8;
/// 準備が遅いときに待つ上限(実時間)
const WAIT_MAX: f32 = 4.0;
/// 一滴が落ちる前に、黒いまま待つ上限(ミリ秒)
const DARK_MS: u64 = 1000;
/// 何かあっても、これを過ぎたら片付ける(実時間)
const GIVE_UP: f32 = 10.0;
/// 輪が波紋になる時刻。準備が遅いときはここで待つ。short はここから始める
const HOLD: f32 = 1.00;
const END: f32 = 2.95;
const BREATH: f32 = 1.2;
/// 終了のアニメの長さ。intro short のときは短く
const OUT_DUR: f32 = 3.2;
const OUT_SHORT: f32 = 1.6;
/// 黒のまま待つ上限: 電源を切れなかったとき(ほかの利用者がいるなど)に、画面を戻す
const OUT_GIVE_UP_MS: u64 = 12_000;
/// ロゴの下の文字(見本では SEORITSU)
const WORD = "SeoritsuOS";

const out_ = B{ .x1 = 0, .y1 = 0, .x2 = 0.58, .y2 = 1 }; // ease-out
const c_drop = B{ .x1 = 0.55, .y1 = 0, .x2 = 1, .y2 = 0.45 };
const c_dot = B{ .x1 = 0.2, .y1 = 0.9, .x2 = 0.3, .y2 = 1.5 };
const c_hz = B{ .x1 = 0.2, .y1 = 0.8, .x2 = 0.3, .y2 = 1 };
const c_ring = B{ .x1 = 0.2, .y1 = 0.8, .x2 = 0.3, .y2 = 1.2 };
const c_rip = B{ .x1 = 0.2, .y1 = 0.7, .x2 = 0.3, .y2 = 1 };
const c_rev = B{ .x1 = 0.3, .y1 = 0.6, .x2 = 0.2, .y2 = 1 };
const c_frame = B{ .x1 = 0.2, .y1 = 0.8, .x2 = 0.3, .y2 = 1 };
const c_bar = B{ .x1 = 0.2, .y1 = 0.9, .x2 = 0.3, .y2 = 1.15 };
const c_move = B{ .x1 = 0.6, .y1 = 0, .x2 = 0.2, .y2 = 1 };

const BLUE = Color.hex(0x7ab8ff);
const WHITE = Color.hex(0xeaf4ff);

// ロゴの部品(viewBox 0 0 64 64。data/logo/seoritsu-logo.svg と同じ線)。別々に出し入れするので 1 枚ずつ絵にする
const svg_head = "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 64 64' width='64' height='64'>";
const stroke = "fill='none' stroke='#7ab8ff' stroke-width='3.4' stroke-linejoin='round' stroke-linecap='round'";
const part_src = [_][]const u8{
    // 0: 内側の輪(上と、映り込みの下)
    svg_head ++ "<path d='M16.41 29.8 V23 L32 14 L47.59 23 V29.8' " ++ stroke ++ "/><path d='M16.41 34.2 V41 L32 50 L47.59 41 V34.2' " ++ stroke ++ " stroke-opacity='0.4'/></svg>",
    // 1: 外側の輪
    svg_head ++ "<path d='M7.75 29.8 V18 L32 4 L56.25 18 V29.8' " ++ stroke ++ "/><path d='M7.75 34.2 V46 L32 60 L56.25 46 V34.2' " ++ stroke ++ " stroke-opacity='0.4'/></svg>",
    // 2: 真ん中の点
    svg_head ++ "<circle cx='32' cy='32' r='5' fill='#eaf4ff'/></svg>",
    // 3: 落ちる一滴(16 x 22)
    "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 16 22' width='16' height='22'><path d='M8 0 C8 0 15 10 15 14.5 A7 7 0 0 1 1 14.5 C1 10 8 0 8 0 Z' fill='#eaf4ff'/></svg>",
};
const part_px = [_][2]c_int{ .{ 512, 512 }, .{ 512, 512 }, .{ 512, 512 }, .{ 64, 88 } };

const View = struct { surf: *Surface, out: *Output };

pub const Leave = enum { logout, reboot, poweroff };

const State = struct {
    app: ?*App = null,
    armed: bool = false,
    short: bool = false,
    finished: bool = false,
    views: [MAX]?View = [_]?View{null} ** MAX,
    /// 黒い幕を最初に描いた時刻(0 = まだ)
    dark_ms: u64 = 0,
    /// アニメが動き出した時刻(0 = まだ)
    start_ms: u64 = 0,
    /// 待った秒数(準備ができて動き出した後に、その分だけ時刻を遅らせる)
    held: f32 = 0,
    released: bool = false,
    skip: bool = false,
    done: bool = false,
    /// 試すとき: AME_INTRO_AT=1.4 でその時刻の絵のまま止める(終わらない。キーかクリックで終わる)
    freeze: ?f32 = null,
    /// 終了のアニメを流して、終わったらこれを実行する(null = 起動アニメ)
    leave: ?Leave = null,
    left: bool = false,
};
var st: State = .{};
/// 絵(ロゴの部品)。終わるたびに片付け、次に使うときにまた作る
var parts: [4]c.GLuint = .{ 0, 0, 0, 0 };
/// 終了のアニメが描けなくても実行するためのタイマー
var timer: ?loop.Timer = null;

/// 設定が、起動アニメ(と、終了・ロックのアニメ)を出してよいことになっているか
pub fn allowed(app: *App) bool {
    return app.cfg.intro != .off and !app.cfg.reduce_motion and app.cfg.layout == .caelestia;
}

/// 起動時に 1 回(設定を読んだ後): AME_INTRO=1 なら出す準備をする。環境変数はすぐ消す(ここから起動するアプリに渡さない)
pub fn arm(app: *App) void {
    const want = if (std.posix.getenv("AME_INTRO")) |v| std.mem.eql(u8, v, "1") else false;
    _ = unsetenv("AME_INTRO");
    if (!want or !allowed(app)) return;
    st = .{ .app = app, .armed = true, .short = app.cfg.intro == .short };
    if (std.posix.getenv("AME_INTRO_AT")) |v| st.freeze = std.fmt.parseFloat(f32, v) catch null;
    _ = unsetenv("AME_INTRO_AT");
}

// ---- 終了のアニメ: ログアウト・再起動・電源オフ ----

/// ログアウト・再起動・電源オフ。キャラクターがいれば攻撃のしぐさ、それから終了のアニメ、真っ黒になったら実行する。
/// 見せられないときは、すぐに実行する
pub fn leave(app: *App, how: Leave) void {
    if (active() and st.leave != null) return; // もう始まっている
    if (how != .logout and @import("character.zig").farewell(app, if (how == .reboot) .reboot else .poweroff)) return; // しぐさが終わったら close が呼ばれる
    close(app, how);
}

/// 終了のアニメを始める(攻撃のしぐさのあとは character.zig から)
pub fn close(app: *App, how: Leave) void {
    if (active() and st.leave != null) return;
    if (active() or !allowed(app) or app.lock.locked or app.outputs.items.len == 0 or !armTimer(app)) return run(app, how);
    st = .{ .app = app, .armed = true, .leave = how, .short = app.cfg.intro == .short };
    for (app.outputs.items) |o| addOutput(app, o);
    if (noViews()) {
        st = .{};
        timer.?.disarm();
        run(app, how);
    }
}

/// 終了のアニメの時刻(0 〜 rain.DUR。最後は真っ黒)
fn outNow() f32 {
    if (st.skip) return rain.DUR;
    return @min(real() / (if (st.short) OUT_SHORT else OUT_DUR), 1) * rain.DUR;
}

fn armTimer(app: *App) bool {
    const t = timer orelse blk: {
        const t = loop.Timer.init() catch return false;
        app.loop.add(t.fd, c.EPOLLIN, app, onTimer) catch {
            _ = c.close(t.fd);
            return false;
        };
        timer = t;
        break :blk t;
    };
    t.arm(@intFromFloat(OUT_DUR * 1000 + 600), 0);
    return true;
}

/// 終了のアニメが描けていなくても、時間が来たら実行する。実行して 12 秒たってもまだ動いていれば、画面を戻す
fn onTimer(ctx: *anyopaque, _: c_int, _: u32) void {
    const app: *App = @ptrCast(@alignCast(ctx));
    if (timer) |t| t.ack();
    if (st.leave == null) return;
    if (!st.left) return fire(app);
    st.leave = null;
    st.done = true;
    app.reap_pending = true;
    app.notifs.post("SeoritsuOS", "終了できませんでした", "ほかの利用者や、終了を止めているアプリがないか確かめてください", 0);
}

/// 真っ黒になった: 1 回だけ実行する
fn fire(app: *App) void {
    if (st.left) return;
    st.left = true;
    if (timer) |t| t.arm(OUT_GIVE_UP_MS, 0);
    run(app, st.leave orelse return);
}

fn run(app: *App, how: Leave) void {
    switch (how) {
        .logout => app.riverCommand(&.{"exit"}),
        .reboot => sys.power(.reboot),
        .poweroff => sys.power(.poweroff),
    }
}

/// 起動アニメ(終了のアニメも)の最中か(枠と縦バーは、この間は intro の時刻で入る)
pub fn active() bool {
    return st.armed and !st.finished;
}

/// 出力ができた(枠を作った直後): その出力にオーバーレイを出す
pub fn addOutput(app: *App, o: *Output) void {
    if (!active() or st.start_ms != 0) return; // 始まってから増えた画面には出さない
    for (st.views) |v| if (v) |vv| if (vv.out == o) return;
    const slot = for (&st.views) |*v| {
        if (v.* == null) break v;
    } else return;
    const s = Surface.createLayer(app, .{ .ctx = &st, .draw = draw, .pointer = pointer, .key = key }, .{
        .layer = c.ZWLR_LAYER_SHELL_V1_LAYER_OVERLAY,
        .anchor = c.ZWLR_LAYER_SURFACE_V1_ANCHOR_TOP | c.ZWLR_LAYER_SURFACE_V1_ANCHOR_BOTTOM | c.ZWLR_LAYER_SURFACE_V1_ANCHOR_LEFT | c.ZWLR_LAYER_SURFACE_V1_ANCHOR_RIGHT,
        .exclusive = -1,
        // キーで飛ばせるように、アニメの間だけキーボードを受け取る(最大 4 秒ほど)
        .keyboard = c.ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_EXCLUSIVE,
        .namespace = "ame-intro",
        .output = o.wl,
    }) catch {
        if (noViews()) finish(app);
        return;
    };
    s.output = o;
    s.schedule();
    slot.* = .{ .surf = s, .out = o };
}

fn noViews() bool {
    for (st.views) |v| if (v != null) return false;
    return true;
}

fn pointer(_: *anyopaque, _: *Surface, ev: surface.PointerEvent) void {
    if (ev.kind == .press) skipAll();
}

fn key(_: *anyopaque, _: *Surface, _: surface.KeyEvent) void {
    skipAll();
}

fn skipAll() void {
    st.skip = true;
    for (st.views) |v| if (v) |vv| vv.surf.schedule();
}

fn secs(ms: u64) f32 {
    return @as(f32, @floatFromInt(ms)) / 1000.0;
}

fn real() f32 {
    return if (st.start_ms == 0) 0 else secs(loop.nowMs() -| st.start_ms);
}

/// 壁紙が 2 枚描けて、枠が 1 回描けたか(全部の画面で)
fn ready() bool {
    const app = st.app orelse return true;
    for (app.outputs.items) |o| {
        if (o.wall) |w| if (w.first_frames < 2) return false;
        if (o.frame) |f| if (!f.drawn_once) return false;
    }
    return true;
}

/// 黒い幕のまま待つか: 壁紙の最初の絵がまだ
fn dark() bool {
    if (st.leave != null or st.skip or st.freeze != null) return false;
    if (st.dark_ms == 0) st.dark_ms = loop.nowMs();
    if (loop.nowMs() - st.dark_ms >= DARK_MS) return false;
    const app = st.app orelse return false;
    for (app.outputs.items) |o| if (o.wall) |w| if (!w.settled()) return true;
    return false;
}

/// アニメの時刻(秒)。準備が遅ければ HOLD で止まる
fn now() f32 {
    if (st.skip) return END;
    if (st.freeze) |f| return f;
    const r = real();
    const t = r + (if (st.short) HOLD else 0);
    if (st.released) return t - st.held;
    if (t < HOLD) return t;
    if (ready() or r >= WAIT_MAX) {
        st.released = true;
        st.held = t - HOLD;
    }
    return HOLD;
}

/// 待っている間の輪の濃さ(呼吸するように 1 → 0.45 → 1)
fn breath() f32 {
    if (st.released or st.skip) return 1;
    const t = real() + (if (st.short) HOLD else 0) - HOLD;
    if (t <= 0) return 1;
    return 1 - 0.55 * (0.5 - 0.5 * @cos(t / BREATH * std.math.tau));
}

fn span(t: f32, start: f32, dur: f32, b: B) f32 {
    return ease.span(t, start, dur, b);
}

// ---- 枠と縦バーが読む値(終了のアニメでは、初めの 0.35 秒で縦バーが左へ引っ込み、枠が消える)----

/// 枠: 濃さと大きさ(1.04 → 1)。1.80 秒から
pub fn frameIn() [2]f32 {
    if (!active()) return .{ 1, 1 };
    if (st.leave != null) return .{ 1 - ease.seg(outNow(), 0, 0.35), 1 };
    const e = span(now(), 1.80, 0.6, c_frame);
    return .{ std.math.clamp(e, 0, 1), 1.04 - 0.04 * e };
}

/// 縦バー: 左からのずれ(-70 → 0、少し行き過ぎて戻る)。1.92 秒から
pub fn barDx() f32 {
    if (!active()) return 0;
    if (st.leave != null) return -70 * ease.inOut(ease.seg(outNow(), 0, 0.35));
    return -70 * (1 - span(now(), 1.92, 0.65, c_bar));
}

/// 縦バーの中身(ワークスペースなど)の濃さ。2.10 秒から
pub fn barAlpha() f32 {
    if (!active() or st.leave != null) return 1;
    return span(now(), 2.10, 0.4, out_);
}

/// 縦バーの小さいロゴの濃さ。大きいロゴが縮んで来た所で 2.60 秒から現れる
pub fn miniAlpha() f32 {
    if (!active() or st.leave != null) return 1;
    return span(now(), 2.60, 0.35, out_);
}

// ---- 描画 ----

fn rasterSvg(src: []const u8, w: c_int, h: c_int) c.GLuint {
    var buf: [1024:0]u8 = undefined;
    if (src.len >= buf.len) return 0;
    @memcpy(buf[0..src.len], src);
    buf[src.len] = 0;
    const img = c.nsvgParse(buf[0..].ptr, "px", 96) orelse return 0;
    defer c.nsvgDelete(img);
    const rast = c.nsvgCreateRasterizer() orelse return 0;
    defer c.nsvgDeleteRasterizer(rast);
    const n: usize = @intCast(w * h * 4);
    const px: [*]u8 = @ptrCast(std.c.malloc(n) orelse return 0);
    defer std.c.free(px);
    @memset(px[0..n], 0);
    c.nsvgRasterize(rast, img, 0, 0, @as(f32, @floatFromInt(w)) / img.*.width, px, w, h, w * 4);
    return gfx.uploadImage(px, w, h);
}

fn ensureParts() void {
    for (&parts, part_src, part_px) |*t, src, sz| if (t.* == 0) {
        t.* = rasterSvg(src, sz[0], sz[1]);
    };
}

fn draw(_: *anyopaque, s: *Surface, cv: *gfx.Canvas, _: f32) bool {
    const app = st.app orelse return false;
    var out: ?*Output = null;
    for (st.views) |v| if (v) |vv| if (vv.surf == s) {
        out = vv.out;
    };
    const o = out orelse return false;
    if (st.start_ms == 0 and dark()) {
        ensureParts();
        veil(app, cv, @floatFromInt(s.width), @floatFromInt(s.height), @floatFromInt(s.scale), .{ .c = .{ 0, 0 }, .hole = 0, .r1 = .{ 0, 0 }, .r2 = .{ 0, 0 } });
        return true;
    }
    if (st.start_ms == 0) {
        st.start_ms = loop.nowMs();
        // 枠と縦バーは intro の時刻で入るので、描き直してもらう
        app.redrawBars();
    }
    const W: f32 = @floatFromInt(s.width);
    const H: f32 = @floatFromInt(s.height);
    if (st.leave != null) {
        const t = outNow();
        drawRain(cv, W, H, t);
        if (t < rain.DUR) return true;
        fire(app);
        return false; // 黒のまま
    }
    if (real() > GIVE_UP and st.freeze == null) st.skip = true;
    const t = now();
    if (t >= END) {
        st.done = true;
        app.reap_pending = true;
        return false;
    }
    ensureParts();

    const sc: f32 = @floatFromInt(s.scale);
    const k = H / 720; // 見本は 1280 x 720
    const cx = W / 2;
    const cy = H / 2;
    const L = 176 * k; // ロゴの大きさ

    // ---- 幕・六角形の穴・光の縁・輪の波紋(シェーダ)----
    {
        const rmax = @sqrt(W * W + H * H) / 2 / 0.866 * 1.04;
        const rev = span(t, HOLD, 0.95, c_rev);
        const hole: f32 = if (t < HOLD) 0 else @max(rev * rmax, 0.001);
        const fp = (t - HOLD) / 0.95;
        const front_a: f32 = if (fp < 0 or fp >= 1) 0 else if (fp < 0.8) 0.95 + (0.5 - 0.95) * fp / 0.8 else 0.5 * (1 - (fp - 0.8) / 0.2);
        const rings = [_][2]f32{ .{ 18, HOLD }, .{ 28, HOLD + 0.15 } };
        var rv: [2][2]f32 = undefined;
        for (rings, 0..) |rg, i| {
            const p = (t - rg[1]) / 1.3;
            const e = c_rip.at(p);
            rv[i] = if (p < 0 or p >= 1) .{ 0, 0 } else .{ rg[0] / 64 * L * (1 + 9 * e), 0.9 * (1 - e) };
        }
        veil(app, cv, W, H, sc, .{ .c = .{ cx, cy }, .hole = hole, .front = .{ rev * rmax, front_a }, .r1 = rv[0], .r2 = rv[1] });
    }

    // ---- ロゴの移動(2.15 秒から縦バーの左上へ縮みながら消える)----
    const m = span(t, 2.15, 0.55, c_move);
    var tgt: [3]f32 = .{ 40 * k, 40 * k, 30 * k };
    if (o.frame) |f| if (f.logo_at[2] > 0) {
        tgt = f.logo_at;
    };
    const gx = cx + (tgt[0] - cx) * m;
    const gy = cy + (tgt[1] - cy) * m;
    const gs = 1 + (tgt[2] / L - 1) * m;
    const ga = std.math.clamp(1 - m, 0, 1);

    // 地平線(真ん中から左右へ)。ロゴが縮むのと一緒に消える
    const hz = span(t, 0.45, 0.7, c_hz);
    if (hz > 0) cv.rect(cx - W / 2 * hz, cy - 0.5, W * hz, 1, 0, BLUE.alpha(0.5 * ga));

    // 一滴
    if (t < 0.45 and !st.short) {
        const p = t / 0.45;
        const e = c_drop.at(p);
        const a: f32 = if (p < 0.9) 1 else 1 - (p - 0.9) / 0.1;
        const dy = -330 * k * (1 - e);
        cv.imageEx(parts[3], cx - 8 * k, cy - 26 * k + dy, 16 * k, 22 * k, 0, .{ 0, 0, 1, 1 }, 0, 0, 1, a);
    }

    if (ga > 0) {
        const br = breath();
        const items = [_]struct { tex: c.GLuint, e: f32, a: f32 }{
            .{ .tex = parts[0], .e = span(t, 0.55, 0.5, c_ring), .a = br },
            .{ .tex = parts[1], .e = span(t, 0.72, 0.5, c_ring), .a = br },
            .{ .tex = parts[2], .e = span(t, 0.45, 0.35, c_dot), .a = 1 },
        };
        for (items) |it| {
            if (it.e <= 0) continue;
            const sz = L * gs * it.e;
            cv.imageEx(it.tex, gx - sz / 2, gy - sz / 2, sz, sz, 0, .{ 0, 0, 1, 1 }, 0, 0, 1, std.math.clamp(it.e, 0, 1) * it.a * ga);
        }
        // 文字: 字間が 1.2em から 0.5em へ詰まりながら現れる
        const ew = span(t, 0.80, 0.7, out_);
        if (ew > 0) {
            const size = 18 * k * gs;
            const gap = (1.2 + (0.5 - 1.2) * ew) * size;
            var total: f32 = 0;
            for (WORD) |ch| total += cv.measure(&[_]u8{ch}, size, false) + gap;
            total -= gap;
            var x = gx - total / 2;
            const y = gy - L / 2 * gs + 196 * k * gs + size * 0.85;
            for (WORD) |ch| {
                const w = cv.text(x, y, size, WHITE.alpha(std.math.clamp(ew, 0, 1) * ga), &[_]u8{ch}, .{});
                x += w + gap;
            }
        }
    }
    return true;
}

/// 幕。長さは画面の座標で、輪は .{ 半径, 濃さ }
pub const Veil = struct {
    c: [2]f32,
    /// 六角形の穴の半径(0 = 穴なし)
    hole: f32,
    front: [2]f32 = .{ 0, 0 },
    r1: [2]f32,
    r2: [2]f32,
    /// 幕の絵と、その明るさ(0 = 黒い幕)
    tex: c.GLuint = 0,
    bright: f32 = 0,
    /// 幕の絵が、下の行から始まるか(GL で写し取った絵)
    up: bool = false,
    /// 輪を、この太さで光らせる(0 = 細い線)
    line: f32 = 0,
};

pub fn veil(app: *App, cv: *gfx.Canvas, W: f32, H: f32, sc: f32, v: Veil) void {
    cv.flush();
    const g = &app.gpu;
    const P = g.intro;
    c.glEnable(c.GL_BLEND);
    c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);
    c.glUseProgram(P);
    c.glActiveTexture(c.GL_TEXTURE0);
    c.glBindTexture(c.GL_TEXTURE_2D, v.tex);
    c.glUniform1i(c.glGetUniformLocation(P, "u_tex"), 0);
    c.glUniform2f(c.glGetUniformLocation(P, "u_res"), W * sc, H * sc);
    c.glUniform2f(c.glGetUniformLocation(P, "u_c"), v.c[0] * sc, v.c[1] * sc);
    c.glUniform1f(c.glGetUniformLocation(P, "u_hole"), v.hole * sc);
    c.glUniform1f(c.glGetUniformLocation(P, "u_bright"), v.bright);
    c.glUniform1f(c.glGetUniformLocation(P, "u_up"), if (v.up) 1 else 0);
    c.glUniform1f(c.glGetUniformLocation(P, "u_line"), v.line * sc);
    c.glUniform2f(c.glGetUniformLocation(P, "u_front"), v.front[0] * sc, v.front[1]);
    c.glUniform2f(c.glGetUniformLocation(P, "u_r1"), v.r1[0] * sc, v.r1[1]);
    c.glUniform2f(c.glGetUniformLocation(P, "u_r2"), v.r2[0] * sc, v.r2[1]);
    c.glUniform1f(c.glGetUniformLocation(P, "u_px"), sc);
    c.glBindVertexArray(g.empty_vao);
    c.glDrawArrays(c.GL_TRIANGLES, 0, 3);
    c.glBindVertexArray(0);
}

/// ロゴ。濃さは、上の輪・下の映り込み・真ん中の点で別々に決める
pub const Look = struct { ring: f32 = 1, mirror: f32 = 1, dot: f32 = 1, glow: f32 = 0 };

pub fn logo(cv: *gfx.Canvas, x: f32, y: f32, size: f32, look: Look) void {
    ensureParts();
    const h = size / 2;
    const l = x - h;
    for (parts[0..2]) |tex| {
        // ぼかした絵(小さいミップ)を重ねて、線のまわりを光らせる
        if (look.glow > 0) cv.imageEx(tex, l, y - h, size, size, 0, .{ 0, 0, 1, 1 }, 4.5, 0, 1.6, look.glow * look.ring);
        cv.imageEx(tex, l, y - h, size, h, 0, .{ 0, 0, 1, 0.5 }, 0, 0, 1, look.ring);
        cv.imageEx(tex, l, y, size, h, 0, .{ 0, 0.5, 1, 1 }, 0, 0, 1, look.ring * look.mirror);
    }
    cv.imageEx(parts[2], l, y - h, size, size, 0, .{ 0, 0, 1, 1 }, 0, 0, 1, look.dot);
}

/// 落ちる一滴。y は丸い所の真ん中、r はその半径
pub fn waterdrop(cv: *gfx.Canvas, x: f32, y: f32, r: f32) void {
    ensureParts();
    const k = r / 7; // 絵は 16 x 22 で、丸い所の真ん中が (8, 14.5)、半径 7
    cv.shadow(x - r, y - r, r * 2, r * 2, r, r * 2, BLUE.alpha(0.7));
    cv.imageEx(parts[3], x - 8 * k, y - 14.5 * k, 16 * k, 22 * k, 0, .{ 0, 0, 1, 1 }, 0, 0, 1, 1);
}

/// ロックを外したときのアニメの長さ(秒)
pub const OPEN_DUR: f32 = 1.4;

/// ロックを外したときのアニメの 1 枚(gfx/ripple.zig から): 起動アニメの短い版。ロック画面の写し tex の真ん中にロゴが開き、
/// 輪が波紋になって広がった内側からデスクトップが見え、ロゴは縦バーの小さいロゴへ縮む。t = 0 はロック画面と同じ絵
pub fn open(app: *App, s: *Surface, o: *Output, cv: *gfx.Canvas, tex: c.GLuint, t: f32) void {
    const W: f32 = @floatFromInt(s.width);
    const H: f32 = @floatFromInt(s.height);
    const k = H / 720;
    const L = 150 * k;
    const cx = W / 2;
    const cy = H / 2;
    const rmax = @sqrt(W * W + H * H) / 2 / 0.866 * 1.04;
    const hole = @max(span(t, 0.4, 0.75, c_rev), 0) * rmax;
    const p = ease.seg(t, 0.4, 1.15);
    var rv: [2][2]f32 = undefined;
    for ([_]f32{ 18, 28 }, [_]f32{ 0.4, 0.5 }, &rv) |r, at, *v| {
        const e = c_rip.at(ease.seg(t, at, at + 0.9));
        v.* = if (t < at) .{ 0, 0 } else .{ r / 64 * L * (1 + 9 * e), 0.9 * (1 - e) };
    }
    veil(app, cv, W, H, @floatFromInt(s.scale), .{
        .c = .{ cx, cy },
        .hole = hole,
        .front = .{ hole, if (hole > 0) 0.95 * (1 - p) else 0 },
        .r1 = rv[0],
        .r2 = rv[1],
        .tex = tex,
        .bright = 1 - 0.55 * ease.inOut(ease.seg(t, 0, 0.3)), // 時計や文字の上でもロゴが見えるように、少し暗く
        .up = true,
    });
    const m = span(t, 0.85, 0.5, c_move);
    const a = std.math.clamp(1 - m, 0, 1);
    const to = if (o.frame) |f| (if (f.logo_at[2] > 0) f.logo_at else .{ 40 * k, 40 * k, 30 * k }) else [3]f32{ 40 * k, 40 * k, 30 * k };
    const hz = span(t, 0, 0.4, c_hz);
    if (hz > 0) cv.rect(cx - W / 2 * hz, cy - 0.5, W * hz, 1, 0, BLUE.alpha(0.5 * a));
    ensureParts();
    for (parts[0..3], [_]f32{ span(t, 0.06, 0.34, c_ring), span(t, 0.14, 0.34, c_ring), span(t, 0, 0.25, c_dot) }) |part, e| {
        if (e <= 0) continue;
        const sz = (L + (to[2] - L) * m) * e;
        cv.imageEx(part, cx + (to[0] - cx) * m - sz / 2, cy + (to[1] - cy) * m - sz / 2, sz, sz, 0, .{ 0, 0, 1, 1 }, 0, 0, 1, std.math.clamp(e, 0, 1) * a);
    }
}

/// 終了のアニメの 1 枚(動きは lib/rain.zig)
fn drawRain(cv: *gfx.Canvas, W: f32, H: f32, t: f32) void {
    const seg = ease.seg;
    const L = H * 0.26; // ロゴの大きさ
    const s = L / 64;
    const u = W / 400;
    cv.rect(0, 0, W, H, 0, Color.hex(0x000000).alpha(ease.inOut(seg(t, 0.1, 0.9))));
    for (0..rain.DROPS) |i| rainLine(cv, rain.drop(t, i, W, H, s), 1.3 * u, u);
    const in = seg(t, 0.92, 1.12);
    if (in > 0) logo(cv, W / 2, H / 2 - rain.rise(t, H), L, .{
        .ring = in * (1 - seg(t, 1.25, 1.55)),
        .mirror = 1 - seg(t, 1.15, 1.3),
        .dot = in * (1 - seg(t, 1.4, 1.6)),
        .glow = 1 - seg(t, 1.1, 1.4),
    });
    for (0..rain.SPARKS) |i| rainLine(cv, rain.spark(t, i, W, H, s), 1.2 * u, u);
}

fn rainLine(cv: *gfx.Canvas, l: rain.Line, w: f32, u: f32) void {
    if (l.a <= 0) return;
    const x = l.x - w / 2;
    const y = l.y - w / 2;
    cv.shadow(x, y, w, l.len + w, w / 2, 4 * u, BLUE.alpha(l.a * 0.5));
    cv.rect(x, y, w, l.len + w, w / 2, BLUE.alpha(l.a));
}

/// ロゴの部品を捨てる(GL の文脈があるときに)
pub fn freeParts() void {
    for (&parts) |*t| if (t.* != 0) {
        c.glDeleteTextures(1, t);
        t.* = 0;
    };
}

/// もう出さない。後回しにしていた文字の先読みを始める
fn finish(app: *App) void {
    st.finished = true;
    app.warm_timer.arm(200, 0);
}

/// メインループから: 終わったら片付け、枠と縦バーをふつうの描き方に戻す
pub fn reap(app: *App) void {
    if (!st.done) return;
    st.done = false;
    finish(app);
    // テクスチャは、まだある面の文脈で消す(ripple.zig と同じ)
    for (st.views) |v| if (v) |vv| {
        app.gpu.makeCurrent(vv.surf.egl_surf);
        freeParts();
        break;
    };
    for (&st.views) |*v| if (v.*) |vv| {
        vv.surf.destroy();
        v.* = null;
    };
    app.redrawBars();
}

/// 出力が抜かれた(app.zig)
pub fn outputRemoved(o: *Output) void {
    for (&st.views) |*v| if (v.*) |vv| if (vv.out == o) {
        vv.surf.destroy();
        v.* = null;
    };
    if (active() and noViews() and st.start_ms != 0) {
        st.done = true;
        if (st.app) |a| a.reap_pending = true;
    }
}
