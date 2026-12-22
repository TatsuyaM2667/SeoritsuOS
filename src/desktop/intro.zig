// 起動アニメ「映る波紋」: ログインした直後に、黒の真ん中から一滴が落ち、白い点と地平線が生まれ、
// 内と外の六角形の輪(ロゴ)が地平線で上下に分かれて現れる。輪は波紋になって広がり、通った所から星の海とデスクトップが見える。
// 枠と縦バーはこの時刻を見て入り(frame.zig・vbar.zig)、ロゴは縦バーの左上へ縮んで小さいロゴと入れ替わる。
//
// 時刻と曲線は、デザインの見本(claude.ai のキャンバス「SeoritsuOS ロゴ案」の「映る波紋 最終版」)の CSS と同じ。
// 準備(壁紙が 2 枚描けて、枠が 1 回描けた)が遅いときは、1.00 秒の手前で輪が呼吸するように明滅して待つ(4 秒まで)。
// 作りは ripple.zig と同じ全面のオーバーレイ。アニメの間だけ入力を受け、キーかクリックで最後まで飛ばす。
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
const ease = @import("ame_lib").ease;
const B = ease.Bezier;

extern "c" fn unsetenv(name: [*:0]const u8) c_int;

const MAX = 8;
/// 準備が遅いときに待つ上限(実時間)
const WAIT_MAX: f32 = 4.0;
/// 何かあっても、これを過ぎたら片付ける(実時間)
const GIVE_UP: f32 = 10.0;
/// 輪が波紋になる時刻。準備が遅いときはここで待つ。short はここから始める
const HOLD: f32 = 1.00;
const END: f32 = 2.95;
const BREATH: f32 = 1.2;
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

const State = struct {
    app: ?*App = null,
    armed: bool = false,
    short: bool = false,
    finished: bool = false,
    views: [MAX]?View = [_]?View{null} ** MAX,
    /// 最初の 1 枚を描いた時刻(0 = まだ)
    start_ms: u64 = 0,
    /// 待った秒数(準備ができて動き出した後に、その分だけ時刻を遅らせる)
    held: f32 = 0,
    released: bool = false,
    skip: bool = false,
    done: bool = false,
    /// 試すとき: AME_INTRO_AT=1.4 でその時刻の絵のまま止める(終わらない。キーかクリックで終わる)
    freeze: ?f32 = null,
    parts: [4]c.GLuint = .{ 0, 0, 0, 0 },
};
var st: State = .{};

/// 起動時に 1 回(設定を読んだ後): AME_INTRO=1 なら出す準備をする。環境変数はすぐ消す(ここから起動するアプリに渡さない)
pub fn arm(app: *App) void {
    const want = if (std.posix.getenv("AME_INTRO")) |v| std.mem.eql(u8, v, "1") else false;
    _ = unsetenv("AME_INTRO");
    if (!want or app.cfg.intro == .off or app.cfg.reduce_motion or app.cfg.layout != .caelestia) return;
    st = .{ .app = app, .armed = true, .short = app.cfg.intro == .short };
    if (std.posix.getenv("AME_INTRO_AT")) |v| st.freeze = std.fmt.parseFloat(f32, v) catch null;
    _ = unsetenv("AME_INTRO_AT");
}

/// 起動アニメの最中か(枠と縦バーは、この間は intro の時刻で入る)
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
        if (noViews()) st.finished = true;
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

// ---- 枠と縦バーが読む値 ----

/// 枠: 濃さと大きさ(1.04 → 1)。1.80 秒から
pub fn frameIn() [2]f32 {
    if (!active()) return .{ 1, 1 };
    const e = span(now(), 1.80, 0.6, c_frame);
    return .{ std.math.clamp(e, 0, 1), 1.04 - 0.04 * e };
}

/// 縦バー: 左からのずれ(-70 → 0、少し行き過ぎて戻る)。1.92 秒から
pub fn barDx() f32 {
    if (!active()) return 0;
    return -70 * (1 - span(now(), 1.92, 0.65, c_bar));
}

/// 縦バーの中身(ワークスペースなど)の濃さ。2.10 秒から
pub fn barAlpha() f32 {
    if (!active()) return 1;
    return span(now(), 2.10, 0.4, out_);
}

/// 縦バーの小さいロゴの濃さ。大きいロゴが縮んで来た所で 2.60 秒から現れる
pub fn miniAlpha() f32 {
    if (!active()) return 1;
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
    for (&st.parts, part_src, part_px) |*t, src, sz| if (t.* == 0) {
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
    if (st.start_ms == 0) {
        st.start_ms = loop.nowMs();
        // 枠と縦バーは intro の時刻で入るので、描き直してもらう
        app.redrawBars();
    }
    if (real() > GIVE_UP and st.freeze == null) st.skip = true;
    const t = now();
    if (t >= END) {
        st.done = true;
        app.reap_pending = true;
        return false;
    }
    ensureParts();

    const W: f32 = @floatFromInt(s.width);
    const H: f32 = @floatFromInt(s.height);
    const sc: f32 = @floatFromInt(s.scale);
    const k = H / 720; // 見本は 1280 x 720
    const cx = W / 2;
    const cy = H / 2;
    const L = 176 * k; // ロゴの大きさ

    // ---- 幕・六角形の穴・光の縁・輪の波紋(シェーダ)----
    cv.flush();
    {
        const g = &app.gpu;
        const P = g.intro;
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
            rv[i] = if (p < 0 or p >= 1) .{ 0, 0 } else .{ rg[0] / 64 * L * (1 + 9 * e) * sc, 0.9 * (1 - e) };
        }
        c.glEnable(c.GL_BLEND);
        c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);
        c.glUseProgram(P);
        c.glUniform2f(c.glGetUniformLocation(P, "u_res"), W * sc, H * sc);
        c.glUniform2f(c.glGetUniformLocation(P, "u_c"), cx * sc, cy * sc);
        c.glUniform1f(c.glGetUniformLocation(P, "u_hole"), hole * sc);
        c.glUniform1f(c.glGetUniformLocation(P, "u_black"), 1);
        c.glUniform2f(c.glGetUniformLocation(P, "u_front"), rev * rmax * sc, front_a);
        c.glUniform2f(c.glGetUniformLocation(P, "u_r1"), rv[0][0], rv[0][1]);
        c.glUniform2f(c.glGetUniformLocation(P, "u_r2"), rv[1][0], rv[1][1]);
        c.glUniform1f(c.glGetUniformLocation(P, "u_px"), sc);
        c.glBindVertexArray(g.empty_vao);
        c.glDrawArrays(c.GL_TRIANGLES, 0, 3);
        c.glBindVertexArray(0);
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
        cv.imageEx(st.parts[3], cx - 8 * k, cy - 26 * k + dy, 16 * k, 22 * k, 0, .{ 0, 0, 1, 1 }, 0, 0, 1, a);
    }

    if (ga > 0) {
        const br = breath();
        const items = [_]struct { tex: c.GLuint, e: f32, a: f32 }{
            .{ .tex = st.parts[0], .e = span(t, 0.55, 0.5, c_ring), .a = br },
            .{ .tex = st.parts[1], .e = span(t, 0.72, 0.5, c_ring), .a = br },
            .{ .tex = st.parts[2], .e = span(t, 0.45, 0.35, c_dot), .a = 1 },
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

/// メインループから: 終わったら片付け、枠と縦バーをふつうの描き方に戻す
pub fn reap(app: *App) void {
    if (!st.done) return;
    st.done = false;
    st.finished = true;
    // テクスチャは、まだある面の文脈で消す(ripple.zig と同じ)
    for (st.views) |v| if (v) |vv| {
        app.gpu.makeCurrent(vv.surf.egl_surf);
        for (&st.parts) |*t| if (t.* != 0) {
            c.glDeleteTextures(1, t);
            t.* = 0;
        };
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
