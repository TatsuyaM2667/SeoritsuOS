// 音楽のビジュアライザー: 曲が鳴っている間、壁紙のキャラクターを囲んで光る。8 種類(lib.beat.Style)を切り替える。
// 壁紙の上に直接描く: 体より奥の半分を体の前に、手前の半分を体の後に(体を描く MSAA の枠を広げないため)。
// 形はすべて頂点の番号から決め、頂点の配列は使わない。音は音楽カードか島が取り込んでいればその値を、無ければ自分で取り込む。
const std = @import("std");
const lib = @import("ame_lib");
const gfx = @import("../gfx/gfx.zig");
const theme = @import("../gfx/theme.zig");
const anim = @import("../gfx/anim.zig");
const loop = @import("../platform/loop.zig");
const data = @import("../frame/data.zig");
const App = @import("../core/app.zig").App;
const c = @import("../c.zig");
const beat = lib.beat;
const Style = beat.Style;

const State = struct {
    spec: data.Spectrum,
    music: beat.Music = .{},
    /// 磁性流体の高さ。棒の値を、粘りのあるばねで追う(行き過ぎて、揺れながら戻る)
    goo: [beat.BARS]anim.Spring = .{anim.Spring.init(0, 0.34, 0.38)} ** beat.BARS,
    /// いま出ている種類(替えるときは、薄れきってから次へ)
    shown: Style = .off,
    /// 濃さ
    w: f32 = 0,
    ang: f32 = 0,
    t: f32 = 0,
    drawn_ms: u64 = 0,
};
var s: ?State = null;
var prog: c.GLuint = 0;
var prog_goo: c.GLuint = 0;
var prog_water: c.GLuint = 0;
/// ame-ctl・ランチャーで選んだもの(設定より優先して覚える)。null = まだ読んでいない
var picked: ?struct { v: ?Style } = null;

const FILE = "visualizer";
/// 描かれなくなってから(全画面の窓・別のワークスペース)、音の取り込みをやめるまで
const IDLE_MS = 2000;

/// 今の種類(選んだもの、無ければ設定)
pub fn style(app: *const App) Style {
    if (picked == null) {
        var pb: [512]u8 = undefined;
        var b: [16]u8 = undefined;
        const v = if (lib.paths.stateFile(&pb, FILE)) |p| std.fs.cwd().readFile(p, &b) catch "" else "";
        picked = .{ .v = std.meta.stringToEnum(Style, std.mem.trim(u8, v, " \t\r\n")) };
    }
    return picked.?.v orelse app.cfg.char_visualizer;
}

/// 選んで覚える。null = 設定に戻す
pub fn choose(v: ?Style) void {
    picked = .{ .v = v };
    var pb: [512]u8 = undefined;
    const p = lib.paths.stateFile(&pb, FILE) orelse return;
    if (v) |x| {
        if (std.fs.path.dirname(p)) |d| std.fs.cwd().makePath(d) catch {};
        std.fs.cwd().writeFile(.{ .sub_path = p, .data = @tagName(x) }) catch |e| std.log.warn("ビジュアライザーの種類を覚えられません: {s}", .{@errorName(e)});
    } else std.fs.cwd().deleteFile(p) catch {};
}

/// 1 コマ進める。allow: 出してよい場面か(踊っていない・ロックしていない)
pub fn step(app: *App, dt: f32, allow: bool) void {
    const want: Style = if (allow and app.media.status == .playing) style(app) else .off;
    if (s == null) {
        if (want == .off) return;
        s = .{ .spec = .{ .app = app } };
    }
    const v = &s.?;
    v.spec.ctx = v;
    v.spec.on_frame = onSound;
    v.drawn_ms = loop.nowMs();
    const on = want == v.shown and want != .off;
    v.w = std.math.clamp(v.w + dt * @as(f32, if (on) 1.2 else -2.5), 0, 1);
    if (v.w == 0) v.shown = want;
    // 動きを減らす設定では、音を聞かず、止まった形のまま
    if (app.cfg.reduce_motion) {
        v.spec.stop();
        v.music = .{ .bars = .{0.3} ** beat.BARS };
        for (&v.goo) |*g| g.snap(0.3);
        return;
    }
    const other = shared(app);
    if (want == .off or other != null) v.spec.stop() else if (!v.spec.running()) v.spec.start();
    if (v.w <= 0 and want == .off) return;
    v.t = @mod(v.t + dt, 3600);
    v.music.step(if (other) |x| &x.values else &v.spec.values, dt);
    if (v.shown == .ferro) for (&v.goo, v.music.bars) |*g, b| {
        g.set(b);
        _ = g.step(dt);
    };
    v.ang = @mod(v.ang + dt * switch (v.shown) {
        .bloom => @as(f32, 0.1),
        .curtain => 0.32 * (1 + 1.4 * v.music.k.env),
        .ferro => 0.16 * (1 + 1.4 * v.music.k.env),
        .fountain, .jets, .arches, .vortex => 0.32 * (1 + 1.4 * v.music.k.env),
        .halo => 0.35 * (1 + 1.4 * v.music.k.env),
        .off => 0,
    }, std.math.tau);
}

/// 音楽カードか画面の上の島が、もう取り込んでいる音(同じ音を二重に解析しない)
fn shared(app: *App) ?*const data.Spectrum {
    if (app.musicw) |m| if (m.spectrum.running()) return &m.spectrum;
    if (app.activeFrame()) |f| if (f.spectrum.running()) return &f.spectrum;
    return null;
}

/// 描かれていなければ、取り込みをやめる(音の行が来たときに気づく。タイマーは要らない)
fn onSound(ctx: *anyopaque) void {
    const v: *State = @ptrCast(@alignCast(ctx));
    if (loop.nowMs() -| v.drawn_ms > IDLE_MS) v.spec.stop();
}

/// シェーダを先に用意する(曲が鳴った最初のコマで画面が止まらないように)。1 回に 1 つ。まだ残っていれば true
pub fn warm(app: *const App) bool {
    if (style(app) == .off) return false;
    // いま選んでいる種類のものから
    for ([_]Style{ style(app), .curtain, .ferro, .fountain }) |x| if (progOf(x).* == 0) return compile(x);
    return false;
}

fn progOf(x: Style) *c.GLuint {
    return switch (x) {
        .ferro => &prog_goo,
        .fountain, .jets, .arches, .vortex => &prog_water,
        .bloom, .curtain, .halo, .off => &prog,
    };
}

fn compile(x: Style) bool {
    const p = progOf(x);
    p.* = (if (p == &prog_goo) gfx.program(goo_vs, goo_fs) else if (p == &prog_water) gfx.program(water_vs, water_fs) else gfx.program(vs, fs)) catch return false;
    return true;
}

/// eye: カメラ・at: 足元の真ん中・unit: 長さの基準(身長の 1/1.6)・head: 頭の後ろの点(ワールド座標)。back: 体より奥の半分
pub fn draw(app: *App, back: bool, vp: [16]f32, eye: [3]f32, at: [3]f32, unit: f32, head: [3]f32, view: [2]f32) void {
    const v = if (s) |*x| x else return;
    if (v.w <= 0.001 or v.shown == .off) return;
    if (progOf(v.shown).* == 0 and !compile(v.shown)) return;
    cur = progOf(v.shown).*;
    const loc = struct {
        fn f(name: [*:0]const u8) c.GLint {
            return c.glGetUniformLocation(cur, name);
        }
    }.f;
    const m = &v.music;
    const ops = theme.opsOn();
    const ice = theme.accent(app);
    const pale = if (ops) theme.ops_gold else anim.Color.hex(0xeaf4ff);
    const e = v.w * v.w * (3 - 2 * v.w);
    // 電池の間は粒を半分に(1 粒を少し大きく)
    const half: c_int = if (app.sys.battery.on_ac) 1 else 2;
    c.glUseProgram(cur);
    c.glUniformMatrix4fv(loc("u_vp"), 1, c.GL_FALSE, &vp);
    c.glUniform4f(loc("u_at"), at[0], at[1], at[2], unit);
    c.glUniform3f(loc("u_head"), head[0], head[1], head[2]);
    var bars = m.bars;
    if (v.shown == .ferro) for (&bars, v.goo) |*b, g| {
        b.* = @max(g.x, 0);
    };
    c.glUniform1fv(loc("u_bars"), beat.BARS, &bars);
    c.glUniform2fv(loc("u_kicks"), beat.KICKS, &m.kicks[0]);
    c.glUniform4f(loc("u_m"), m.k.env, m.s.env, m.h.env, m.bass);
    c.glUniform4f(loc("u_s"), v.t, v.ang, if (back) 1 else -1, @floatFromInt(half));
    c.glUniform1f(loc("u_h"), view[1]);
    c.glUniform3f(loc("u_ice"), ice.r, ice.g, ice.b);
    c.glUniform3f(loc("u_pale"), pale.r, pale.g, pale.b);
    // 手前の半分は、パネルの字を読めるように薄く(つながった幕は、境目が見えないようにシェーダで少しずつ)
    c.glUniform1f(loc("u_alpha"), e * @as(f32, if (back or (v.shown != .bloom and v.shown != .halo)) 1 else 0.6));
    const kind = loc("u_kind");
    c.glDisable(c.GL_DEPTH_TEST);
    c.glEnable(c.GL_BLEND);
    c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);
    c.glBindVertexArray(app.gpu.empty_vao);
    switch (v.shown) {
        .bloom => {
            c.glUniform1i(kind, 0);
            c.glDrawArrays(c.GL_POINTS, 0, @divTrunc(BLOOM, half));
        },
        .curtain => {
            c.glUniform1i(kind, 1);
            c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 2 * 257);
        },
        .ferro => {
            c.glUniform3f(loc("u_eye"), eye[0], eye[1], eye[2]);
            const n: c_int = @divTrunc(320, half); // 輪の半分の刻み
            c.glUniform1i(loc("u_n"), n);
            c.glUniform1i(kind, 0);
            c.glDrawArraysInstanced(c.GL_TRIANGLE_STRIP, 0, 2 * 49, n);
            c.glUniform1i(kind, 1);
            c.glDrawArrays(c.GL_POINTS, 0, 18);
        },
        .fountain, .jets, .arches, .vortex => {
            c.glUniform1f(loc("u_w"), view[0]);
            // 傘は 40 段の膜、ほかは水の道の本数だけの帯
            const f: c_int, const n: c_int = switch (v.shown) {
                .fountain => .{ 1, 40 },
                .jets => .{ 2, 56 },
                .arches => .{ 3, 40 },
                else => .{ 4, 18 },
            };
            c.glUniform1i(loc("u_f"), f);
            c.glUniform1i(kind, if (f == 1) 0 else 1);
            c.glDrawArraysInstanced(c.GL_TRIANGLE_STRIP, 0, if (f == 1) 2 * 257 else 2 * 65, n);
            c.glUniform1i(kind, 2);
            c.glDrawArrays(c.GL_POINTS, 0, @divTrunc(2400, half));
            c.glUniform1i(kind, 3);
            c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 2 * 257);
        },
        .halo => {
            if (back) {
                c.glUniform1i(kind, 3);
                c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);
            }
            c.glUniform1i(kind, 2);
            c.glDrawArrays(c.GL_POINTS, 0, @divTrunc(1800, half));
        },
        .off => {},
    }
    c.glBindVertexArray(0);
}

/// 水の輪の粒: 28 本の輪に 24・30・36 … 個
const BLOOM = 28 * 24 + 6 * (28 * 27 / 2);

const vs =
    \\#version 300 es
    \\precision highp float; precision highp int;
    \\uniform mat4 u_vp; uniform vec4 u_at; uniform vec3 u_head; uniform float u_bars[48]; uniform vec2 u_kicks[6];
    \\uniform vec4 u_m; uniform vec4 u_s; uniform float u_h; uniform vec3 u_ice; uniform vec3 u_pale; uniform int u_kind;
    \\out vec4 v_c; out vec4 v_q; out float v_z;
    \\const float PI = 3.14159265;
    \\const vec3 SHU = vec3(0.94, 0.337, 0.227);
    \\float hash(float i){ return fract(sin(i * 12.9898 + 1.7) * 43758.5453); }
    \\// 周波数 x(0 = 低音、1 = 高音)の強さ
    \\float spec(float x){
    \\  float p = clamp(x, 0.0, 1.0) * 46.99; int i = int(p); float f = p - float(i);
    \\  return mix(u_bars[i], u_bars[i + 1], f * f * (3.0 - 2.0 * f));
    \\}
    \\// 方位 → 周波数(手前が高音、後ろが低音、左右対称)
    \\float mir(float f){ return abs(mod(f, 2.0 * PI) - PI) / PI; }
    \\// lag 秒遅れたキック
    \\float kick(float lag){
    \\  float k = 0.0;
    \\  for (int i = 0; i < 6; i++) { float a = u_kicks[i].x - lag; if (a >= 0.0) k = max(k, u_kicks[i].y * exp(-9.0 * a)); }
    \\  return k;
    \\}
    \\vec4 put(vec3 p){ v_z = p.z * u_s.z; return u_vp * vec4(u_at.xyz + p * u_at.w, 1.0); }
    \\void point(vec3 p, float size){
    \\  gl_Position = put(p);
    \\  vec4 q = u_vp * vec4(u_at.xyz + (p + vec3(0.0, size, 0.0)) * u_at.w, 1.0);
    \\  gl_PointSize = max(abs(q.y / q.w - gl_Position.y / gl_Position.w) * u_h * 0.5, 1.5);
    \\  if (v_z < 0.0) gl_Position = vec4(2.0, 2.0, 2.0, 1.0);
    \\}
    \\void main(){
    \\  int step_ = int(u_s.w + 0.5); float big = u_s.w > 1.5 ? 1.3 : 1.0, t = u_s.x;
    \\  v_q = vec4(0.0); gl_PointSize = 1.0;
    \\  if (u_kind == 0) {
    \\    int id = gl_VertexID * step_;
    \\    int k = int((sqrt(441.0 + 12.0 * float(id)) - 21.0) / 6.0 + 1e-4);
    \\    int j = id - (3 * k * k + 21 * k), n = 24 + k * 6;
    \\    float r = 0.32 + float(k) * 0.047, f = (float(j) + float(k % 2) * 0.5) / float(n) * 2.0 * PI;
    \\    float a = spec(mir(f)), reach = 0.36 + 1.45 * pow(a, 0.7), lit = clamp((reach - r) / 0.18, 0.0, 1.0), kk = kick(float(k) / 27.0 * 0.9);
    \\    float y = 0.13 * kk * (1.0 - r / 1.9) + 0.05 * lit + 0.015 * sin(r * 9.0 - t * 3.0);
    \\    float g = f + u_s.y, tw = k > 18 && fract(hash(float(id)) * 53.0 + floor(t * 16.0) * 0.41) > 0.86 ? u_m.z : 0.0;
    \\    float sr = 0.32 + (1.0 - u_m.y) * 1.3, ring = u_m.y > 0.08 && abs(r - sr) < 0.06 ? u_m.y : 0.0;
    \\    vec3 col = mix(u_ice, u_pale, clamp(lit * 0.55 + tw, 0.0, 1.0));
    \\    col = mix(col, SHU, clamp(ring * 1.2, 0.0, 1.0));
    \\    v_c = vec4(col, clamp(0.1 + 0.12 * u_m.w + 0.25 * kk + 0.75 * lit * (0.45 + 0.55 * a) + 0.7 * tw + 0.8 * ring, 0.0, 1.0));
    \\    point(vec3(sin(g) * r, y, -cos(g) * r) * 0.86, 0.042 * big);
    \\  } else if (u_kind == 1) {
    \\    // 1 周つながった幕。低音 → 高音 → 低音と折り返して 2 往復するので、どこにも切れ目ができない(角度の係数は整数にする)
    \\    int j = gl_VertexID / 2; float up = float(gl_VertexID % 2);
    \\    float th = float(j) / 256.0 * 2.0 * PI, f = th + u_s.y, u = abs(mod(th / PI * 2.0, 2.0) - 1.0);
    \\    float a = (spec(u - 0.025) + 2.0 * spec(u) + spec(abs(u + 0.025))) * 0.25; // 上の縁をなめらかに
    \\    float r = 1.05 + 0.08 * sin(f * 3.0 + t * 1.4);
    \\    float h = 0.18 + 1.05 * a * (0.85 + 0.15 * sin(th * 5.0 + t * 2.0));
    \\    float shu = min(u_m.y, 0.9) * smoothstep(0.2, 0.9, cos(th));
    \\    v_c = vec4(mix(mix(u_ice, u_pale, 0.25 * u_m.x), SHU, shu), 0.55 + 0.45 * u_m.x + 0.6 * a);
    \\    gl_Position = put(vec3(sin(f) * r, h * up, -cos(f) * r));
    \\    float sp = fract(float(j) * 0.37 + floor(t * 16.0) * 0.23) > 0.7 ? u_m.z : 0.0;
    \\    v_q = vec4(th, up, h, 0.45 + 0.55 * a + 0.8 * sp);
    \\  } else if (u_kind == 2) {
    \\    float id = float(gl_VertexID * step_), f = hash(id) * 2.0 * PI, w = hash(id + 7000.0) * 2.0 * PI, d = sqrt(hash(id + 9000.0));
    \\    float g = f + u_s.y, a = spec(mir(g)), th = (0.03 + 0.13 * a) * d, r = 0.92 * (1.0 + 0.1 * u_m.x) + cos(w) * th * 1.6;
    \\    vec3 p = vec3(sin(g) * r, sin(w) * th * 0.6, -cos(g) * r);
    \\    // 手前が下がり、少し横にも傾ける
    \\    p.yz = mat2(0.949, 0.315, -0.315, 0.949) * p.yz; p.xy = mat2(0.993, -0.12, 0.12, 0.993) * p.xy;
    \\    v_c = vec4(mix(u_ice, u_pale, clamp(a * 0.9, 0.0, 1.0)), clamp(0.3 + 0.8 * a * (1.1 - 0.4 * d), 0.0, 1.0));
    \\    point(p + vec3(0.0, 0.84, 0.0), 0.034 * big);
    \\  } else {
    \\    vec2 q = vec2(gl_VertexID % 2, gl_VertexID / 2) * 2.0 - 1.0;
    \\    v_q = vec4(q * 0.5, 0.0, 0.0); v_z = 1.0; v_c = vec4(0.0);
    \\    gl_Position = u_vp * vec4(u_head + vec3(q * 0.5 * u_at.w, 0.0), 1.0);
    \\  }
    \\}
;
const fs =
    \\#version 300 es
    \\precision highp float; precision highp int;
    \\in vec4 v_c; in vec4 v_q; in float v_z;
    \\uniform float u_bars[48]; uniform vec4 u_m; uniform vec4 u_s; uniform vec3 u_ice; uniform vec3 u_pale; uniform int u_kind; uniform float u_alpha;
    \\out vec4 o;
    \\const float PI = 3.14159265;
    \\const vec3 SHU = vec3(0.94, 0.337, 0.227);
    \\void main(){
    \\  if (v_z < 0.0) discard;
    \\  vec3 col = v_c.rgb; float al;
    \\  if (u_kind == 1) {
    \\    // 裾から上へ薄れ、縦のすじが揺れる。上の縁は細い光の線
    \\    float ray = 0.75 + 0.25 * sin(v_q.x * 60.0 + sin(v_q.x * 16.0 + u_s.x) * 2.0 + u_s.x * 1.3);
    \\    float body = v_c.a * (0.3 + 0.7 * pow(1.0 - v_q.y, 1.4)) * ray * 0.8;
    \\    float px = max(fwidth(v_q.y), 1e-5), d = (1.0 - v_q.y) / px;
    \\    float edge = (exp(-d * d * 0.25) + 0.55 * exp(-d * 0.09)) * v_q.w * smoothstep(0.0, 0.05, v_q.z);
    \\    col = mix(col, mix(u_pale, col, 0.6), edge / max(edge + body, 1e-4));
    \\    al = min(body + edge, 1.0) * mix(0.6, 1.0, smoothstep(-0.5, 0.5, v_z * u_s.z));
    \\  } else if (u_kind == 3) {
    \\    float r = length(v_q.xy), f = atan(v_q.x, v_q.y) - u_s.x * 0.4, px = fwidth(r);
    \\    float ring = 1.0 - smoothstep(0.004, 0.004 + 1.5 * px, abs(r - 0.2));
    \\    float hi = max(u_m.z, u_m.y), glow = exp(-abs(r - 0.2) * 30.0) * (0.12 + 0.3 * hi);
    \\    // 48 本の針: 高い方の半分の周波数を左右対称に
    \\    float n = f / (2.0 * PI) * 48.0, i = floor(n + 0.5), x = abs(mod(i * 2.0 / 48.0, 2.0) - 1.0);
    \\    float a = u_bars[int(clamp(20.0 + 27.0 * x, 0.0, 47.0))], w = abs(n - i) / 48.0 * 2.0 * PI * r;
    \\    float needle = (1.0 - smoothstep(0.004, 0.004 + 1.5 * px, w)) * step(0.222, r) * (1.0 - smoothstep(0.0, 1.5 * px, r - 0.235 - 0.13 * a));
    \\    vec3 rc = mix(u_pale, SHU, clamp(u_m.y * 1.2, 0.0, 1.0));
    \\    float ra = ring * (0.4 + 0.6 * hi) + glow, na = needle * (0.35 + 0.65 * a);
    \\    al = ra + na; col = (rc * ra + mix(u_ice, u_pale, a) * na) / max(al, 1e-4);
    \\  } else {
    \\    vec2 q = gl_PointCoord * 2.0 - 1.0; float d = dot(q, q);
    \\    al = v_c.a * (exp(-d * 9.0) + 0.35 * exp(-d * 2.5) * (1.0 - min(d, 1.0)));
    \\  }
    \\  al = clamp(al, 0.0, 1.0) * u_alpha;
    \\  o = vec4(col * al, al * 0.5); // 半分は足し合わせ: 重なるほど明るく、明るい壁紙でも見える
    \\}
;

/// いま使っているプログラム(loc が読む)
var cur: c.GLuint = 0;

/// 磁性流体: 体を 1 周する太い液体の輪。表面に円すいのとげが互い違いに並び(1 周 44 本・6 段)、光の幕と同じ音の波形で伸びる。
/// 奥の区切りから手前へ描くので、深度の描き先が無くても、透けたとげの重なりが正しく見える
const goo_vs =
    \\#version 300 es
    \\precision highp float; precision highp int;
    \\uniform mat4 u_vp; uniform vec4 u_at; uniform float u_bars[48];
    \\uniform vec4 u_m; uniform vec4 u_s; uniform float u_h; uniform int u_kind; uniform int u_n;
    \\out vec3 v_p; out vec3 v_n; out vec3 v_i; // 場所・表面の向き・(とげの高さ, 朱, 濃さ)
    \\const float PI = 3.14159265, AROUND = 44.0, ROWS = 6.0;
    \\float hash(float i){ return fract(sin(i * 12.9898 + 1.7) * 43758.5453); }
    \\float spec(float x){
    \\  float p = clamp(x, 0.0, 1.0) * 46.99; int i = int(p); float f = p - float(i);
    \\  return mix(u_bars[i], u_bars[i + 1], f * f * (3.0 - 2.0 * f));
    \\}
    \\// 輪の上の角度 → 音の強さ(低音 → 高音 → 低音と 2 往復)
    \\float loud(float th){
    \\  float u = abs(mod(th / PI * 2.0, 2.0) - 1.0);
    \\  return (spec(u - 0.025) + 2.0 * spec(u) + spec(abs(u + 0.025))) * 0.25;
    \\}
    \\// 輪の芯(kick で小さく震える)と、管の太さ
    \\vec3 core(float f){
    \\  float r = 1.02 + 0.05 * sin(f * 3.0 + u_s.x * 1.1) + 0.012 * u_m.x * sin(f * 9.0 + u_s.x * 40.0);
    \\  return vec3(sin(f) * r, 0.2 + 0.03 * sin(f * 2.0 - u_s.x * 0.9), -cos(f) * r);
    \\}
    \\float thick(float th){ return 0.085 + 0.025 * u_m.w + 0.012 * sin(th * 5.0 - u_s.x * 1.7) + 0.05 * loud(th); }
    \\// とげの高さ。row は管のまわりの段、cx は輪のまわりの番号
    \\float tall(float cx, float row){
    \\  float id = hash(mod(cx, AROUND) * 2.0 + 97.0 * mod(row, ROWS)), a = loud(cx / AROUND * 2.0 * PI);
    \\  float w = 0.2 + 0.8 * smoothstep(-0.35, 0.95, sin(row / ROWS * 2.0 * PI));
    \\  float h = (0.02 + 0.6 * pow(a, 1.3) * (1.0 + 0.3 * u_m.x)) * w * (0.7 + 0.6 * id);
    \\  return h * (1.0 + 0.1 * u_m.z * sin(u_s.x * 38.0 + id * 40.0));
    \\}
    \\// 近くの 4 本のとげを足し合わせる(根元がなめらかにつながり、先は少し丸い)
    \\float bump(float th, float v){
    \\  vec2 p = vec2(th / (2.0 * PI) * AROUND, v / (2.0 * PI) * ROWS); float h = 0.0;
    \\  for (int i = 0; i < 4; i++) {
    \\    float row = floor(p.y) + float(i / 2), off = 0.5 * mod(row, 2.0), cx = floor(p.x - off) + float(i % 2) + off;
    \\    vec2 d = vec2(p.x - cx, (p.y - row) * 0.866);
    \\    h += tall(cx, row) * 1.25 * pow(max(1.0 - sqrt(dot(d, d) + 0.012), 0.0), mix(2.6, 3.3, u_m.x));
    \\  }
    \\  return h;
    \\}
    \\vec3 surf(float f, float v, out float h){
    \\  float th = f - u_s.y; h = bump(th, v);
    \\  vec3 n = vec3(sin(f) * cos(v), sin(v), -cos(f) * cos(v));
    \\  return core(f) + n * thick(th) + normalize(n + vec3(0.0, 0.45, 0.0)) * h;
    \\}
    \\void main(){
    \\  float t = u_s.x; gl_PointSize = 1.0;
    \\  if (u_kind == 0) {
    \\    // 奥の半分は真後ろから横へ、手前の半分は横から真ん前へ。左右を交互に
    \\    int pair = gl_InstanceID / 2; bool right = gl_InstanceID % 2 == 0;
    \\    float d = PI / float(u_n), q = u_s.z > 0.0 ? float(pair) : float(u_n / 2 - 1 - pair);
    \\    float f = (u_s.z > 0.0 ? PI : 0.0) + (right ? q : -q - 1.0) * d + float(gl_VertexID % 2) * d;
    \\    float v = float(gl_VertexID / 2) / 48.0 * 2.0 * PI, h, h1;
    \\    vec3 p = surf(f, v, h), du = surf(f + 0.008, v, h1) - p, dv = surf(f, v + 0.05, h1) - p;
    \\    v_n = normalize(cross(dv, du)); v_p = u_at.xyz + p * u_at.w;
    \\    // スネアの朱は、正面から左右へ走って後ろへ抜ける
    \\    float at = (1.0 - u_m.y) * 1.3, x = acos(clamp(cos(f), -1.0, 1.0)) / PI;
    \\    v_i = vec3(h, min(u_m.y * 1.6, 1.0) * exp(-pow((x - at) * 5.0, 2.0)), mix(0.75, 1.0, smoothstep(-0.5, 0.5, p.z)));
    \\    gl_Position = u_vp * vec4(v_p, 1.0);
    \\  } else {
    \\    // とげの先から離れて、輪へ戻るしずく
    \\    float id = float(gl_VertexID), T = 1.5 + hash(id), c = t / T + hash(id + 31.0), ph = fract(c);
    \\    float cx = floor(hash(id * 7.0 + floor(c)) * AROUND), th = cx / AROUND * 2.0 * PI, f = th + u_s.y, a = loud(th);
    \\    vec3 p = core(f); float top = thick(th) + 0.8 * tall(cx, 1.0);
    \\    p.y += top * (1.0 - ph * ph) + (0.1 + 0.32 * a) * 4.0 * ph * (1.0 - ph);
    \\    float size = 0.022 * (0.6 + 0.8 * hash(id + 5.0)) * smoothstep(0.0, 0.12, ph) * (1.0 - smoothstep(0.9, 1.0, ph));
    \\    v_p = u_at.xyz + p * u_at.w; v_n = vec3(0.0); v_i = vec3(0.2, 0.0, smoothstep(0.12, 0.35, a));
    \\    gl_Position = u_vp * vec4(v_p, 1.0);
    \\    vec4 q = u_vp * vec4(v_p + vec3(0.0, size * u_at.w, 0.0), 1.0);
    \\    gl_PointSize = 2.0 * abs(q.y / q.w - gl_Position.y / gl_Position.w) * u_h * 0.5;
    \\    if (p.z * u_s.z < 0.0 || gl_PointSize < 1.0) gl_Position = vec4(2.0, 2.0, 2.0, 1.0);
    \\  }
    \\}
;
/// 透明な液体のつや: 縁ほど明るく、窓のような映り込みと、小さく鋭い光。向こう側の面も薄く見える
const goo_fs =
    \\#version 300 es
    \\precision highp float; precision highp int;
    \\in vec3 v_p; in vec3 v_n; in vec3 v_i;
    \\uniform vec3 u_eye; uniform vec3 u_ice; uniform vec3 u_pale; uniform int u_kind; uniform float u_alpha;
    \\out vec4 o;
    \\const vec3 SHU = vec3(0.94, 0.337, 0.227);
    \\void main(){
    \\  vec3 V = normalize(u_eye - v_p), N; float soft = 1.0, inner = 1.0;
    \\  if (u_kind == 1) {
    \\    vec2 q = gl_PointCoord * 2.0 - 1.0; float d = dot(q, q);
    \\    if (d > 1.0) discard;
    \\    N = vec3(q.x, -q.y, -sqrt(1.0 - d)); soft = 1.0 - smoothstep(0.8, 1.0, d);
    \\  } else {
    \\    N = normalize(v_n);
    \\    if (dot(N, V) < 0.0) { N = -N; inner = 0.08; }
    \\  }
    \\  float nv = clamp(dot(N, V), 0.0, 1.0), rim = pow(1.0 - nv, 2.0);
    \\  if (u_kind == 0) soft = smoothstep(0.03, 0.36, nv); // 輪郭のぎざぎざを消す
    \\  vec3 R = reflect(-V, N);
    \\  float glint = pow(max(dot(R, normalize(vec3(-0.45, 0.8, -0.5))), 0.0), 60.0) + 0.6 * pow(max(dot(R, normalize(vec3(0.75, 0.45, -0.4))), 0.0), 36.0);
    \\  float sky = smoothstep(0.1, 0.45, R.y) * (1.0 - smoothstep(0.6, 0.95, R.y)), tip = clamp(v_i.x * 2.2, 0.0, 1.0);
    \\  float al = (0.13 + 0.75 * rim + 0.2 * sky + 0.12 * tip) * inner + glint * inner;
    \\  vec3 col = mix(u_ice, u_pale, clamp(0.45 * rim + 0.35 * sky + 0.3 * tip + glint, 0.0, 1.0));
    \\  al = clamp(al * (1.0 + 0.5 * v_i.y), 0.0, 1.0) * soft * v_i.z * u_alpha;
    \\  col = mix(col, SHU, v_i.y * (1.0 - 0.6 * min(glint, 1.0)));
    \\  o = vec4(col * al, min(al * 0.72 + 0.08 * soft * inner * v_i.z * u_alpha, 1.0)); // 手前の面が、奥の重なりを少し隠す
    \\}
;

// 噴水の 4 種類(u_f: 1 傘・2 柱・3 アーチ・4 渦)。u_kind: 0 傘の膜・1 水の道に沿った帯・2 しぶき・3 足元の波紋
const water_vs =
    \\#version 300 es
    \\precision highp float; precision highp int;
    \\uniform mat4 u_vp; uniform vec4 u_at; uniform float u_bars[48]; uniform vec2 u_kicks[6];
    \\uniform vec4 u_m; uniform vec4 u_s; uniform float u_h; uniform float u_w; uniform vec3 u_ice; uniform vec3 u_pale; uniform int u_kind; uniform int u_f;
    \\out vec4 v_c; out vec4 v_q; out float v_z;
    \\const float PI = 3.14159265, TAU = 6.2831853;
    \\const vec3 SHU = vec3(0.94, 0.337, 0.227);
    \\float hash(float i){ return fract(sin(i * 12.9898 + 1.7) * 43758.5453); }
    \\float spec(float x){
    \\  float p = clamp(x, 0.0, 1.0) * 46.99; int i = int(p); float f = p - float(i);
    \\  return mix(u_bars[i], u_bars[i + 1], f * f * (3.0 - 2.0 * f));
    \\}
    \\float loud(float th){ float u = abs(mod(th / PI * 2.0, 2.0) - 1.0); return (spec(u - 0.025) + 2.0 * spec(u) + spec(abs(u + 0.025))) * 0.25; }
    \\float kick(float lag){
    \\  float k = 0.0;
    \\  for (int i = 0; i < 6; i++) { float a = u_kicks[i].x - lag; if (a >= 0.0) k = max(k, u_kicks[i].y * exp(-7.0 * a)); }
    \\  return k;
    \\}
    \\vec4 put(vec3 p){ v_z = p.z * u_s.z; return u_vp * vec4(u_at.xyz + p * u_at.w, 1.0); }
    \\vec3 ring(float f, float r, float y){ return vec3(sin(f) * r, y, -cos(f) * r); }
    \\// 1 傘: 足元から噴き上がり、外へ弧を描いて落ちる
    \\vec3 dome(float th, float s){
    \\  float a = loud(th), h = 0.22 + 1.15 * a * (0.9 + 0.1 * sin(th * 5.0 + u_s.x * 2.0)) + 0.1 * u_m.x;
    \\  float r = mix(0.62, 1.28 + 0.22 * a, s);
    \\  return ring(th + u_s.y, r, h * 4.0 * s * (1.0 - s));
    \\}
    \\// 2 柱 / 3 アーチ / 4 渦 の、水の道
    \\vec3 path(float id, float s){
    \\  float t = u_s.x;
    \\  if (u_f == 2) {
    \\    float th = id / 56.0 * TAU, a = loud(th), r = 1.05 + 0.1 * mod(id, 2.0);
    \\    float h = 0.12 + 1.45 * pow(a, 1.15) * (0.85 + 0.3 * hash(id)) + 0.08 * u_m.x;
    \\    return ring(th + u_s.y, r + 0.05 * s * s + 0.012 * s * sin(t * 5.0 + id * 2.4), h * s);
    \\  }
    \\  if (u_f == 3) {
    \\    float hop = mod(id, 2.0) < 0.5 ? 3.0 : -3.0, th0 = floor(id / 2.0) / 20.0 * TAU, th = th0 + hop * s / 20.0 * TAU;
    \\    float a = loud(th0 + hop * 0.5 / 20.0 * TAU);
    \\    return ring(th + u_s.y, 1.08 + 0.05 * (hop > 0.0 ? 1.0 : -1.0), (0.14 + 1.25 * a + 0.1 * u_m.x) * 4.0 * s * (1.0 - s));
    \\  }
    \\  float dir = id / 18.0 * TAU, turn = dir + s * 2.6 + t * 0.5, a = loud(turn - u_s.y);
    \\  float y = (0.95 + 0.35 * u_m.w) * s * (1.7 - 0.7 * s) + 0.34 * a * s;
    \\  return ring(turn, 0.78 + 0.42 * s + 0.06 * sin(t * 2.0 + id), y);
    \\}
    \\void main(){
    \\  float t = u_s.x; gl_PointSize = 1.0; v_q = vec4(0.0);
    \\  if (u_kind == 0) {
    \\    int j = gl_VertexID / 2; float th = float(j) / 256.0 * TAU, s = float(gl_InstanceID + gl_VertexID % 2) / 40.0, a = loud(th);
    \\    float shu = min(u_m.y, 0.9) * smoothstep(0.2, 0.9, cos(th));
    \\    v_c = vec4(mix(mix(u_ice, u_pale, 0.25 * u_m.x), SHU, shu), 0.4 + 0.5 * u_m.x + 0.8 * a);
    \\    v_q = vec4(th, s, a, 0.0); gl_Position = put(dome(th, s));
    \\  } else if (u_kind == 1) {
    \\    float id = float(gl_InstanceID), s = float(gl_VertexID / 2) / 64.0, side = float(gl_VertexID % 2) * 2.0 - 1.0;
    \\    vec3 p = path(id, s); vec4 a = put(p), b = u_vp * vec4(u_at.xyz + path(id, s + 0.01) * u_at.w, 1.0);
    \\    vec2 px = vec2(u_w, u_h) * 0.5, d = (b.xy / b.w - a.xy / a.w) * px; d = length(d) > 1e-4 ? normalize(d) : vec2(0.0, 1.0);
    \\    vec4 q = u_vp * vec4(u_at.xyz + (p + vec3(0.0, 1.0, 0.0)) * u_at.w, 1.0);
    \\    float unit = abs(q.y / q.w - a.y / a.w) * px.y;
    \\    float wide = u_f == 2 ? mix(0.05, 0.03, s) : u_f == 3 ? 0.042 : mix(0.055, 0.03, s);
    \\    a.xy += vec2(-d.y, d.x) * side * max(wide * unit, 1.5) / px * a.w; gl_Position = a;
    \\    float l = u_f == 2 ? loud(id / 56.0 * TAU) : u_f == 3 ? loud(floor(id / 2.0) / 20.0 * TAU) : 0.5 * u_m.w + 0.4;
    \\    float at = (1.0 - u_m.y) * 1.3, x = abs(atan(p.x, -p.z)) / PI, shu = min(u_m.y * 1.6, 1.0) * exp(-pow((x - at) * 5.0, 2.0));
    \\    v_c = vec4(mix(mix(u_ice, u_pale, 0.6 * l), SHU, shu), 0.35 + 0.75 * l + 0.3 * u_m.x);
    \\    v_q = vec4(side, s, id, 1.0);
    \\  } else if (u_kind == 2) {
    \\    // しぶき: 水の道の先から離れ、放物線で落ちる
    \\    float id = float(gl_VertexID) * floor(u_s.w + 0.5), T = 0.7 + 0.6 * hash(id + 3.0), c = t / T + hash(id), ph = fract(c), e = floor(c);
    \\    float r1 = hash(id * 1.7 + e), r2 = hash(id * 3.1 + e * 1.3), r3 = hash(id * 0.7 + e * 2.1); vec3 p; float a;
    \\    if (u_f == 1) { float th = r1 * TAU; a = loud(th); p = dome(th, min(0.35 + ph * 0.65, 1.0)) + vec3(r2 - 0.5, (r3 - 0.2) * 0.9 * ph * (1.0 - ph) * 2.0, r3 - 0.5) * 0.1 * (1.0 + ph); }
    \\    else if (u_f == 2) { float i = floor(r1 * 56.0); a = loud(i / 56.0 * TAU); vec3 q = path(i, 1.0); float out_ = 0.05 + 0.2 * r2, f = r3 * TAU;
    \\      p = q + vec3(cos(f), 0.0, sin(f)) * out_ * ph * 0.8; p.y = q.y * (1.0 - ph * ph) + 0.35 * a * ph * (1.0 - ph) * r2 * 2.0; }
    \\    else if (u_f == 3) { float i = floor(r1 * 40.0); a = loud(floor(i / 2.0) / 20.0 * TAU); p = path(i, ph) + (vec3(r2, r3, hash(id + e)) - 0.5) * 0.07; }
    \\    else { float i = floor(r1 * 18.0); a = 0.3 + 0.5 * u_m.w; vec3 q = path(i, 0.55 + 0.45 * r2); float f = atan(q.x, -q.z) + 0.5 * ph;
    \\      p = ring(f, length(q.xz) + (0.1 + 0.3 * r3) * ph, q.y * (1.0 - ph * ph) + 0.25 * ph * (1.0 - ph)); }
    \\    float tw = fract(hash(id) * 53.0 + floor(t * 16.0) * 0.41) > 0.88 ? u_m.z : 0.0;
    \\    v_c = vec4(mix(u_ice, u_pale, 0.5 + 0.5 * tw), clamp((0.1 + 0.9 * a + 0.8 * tw) * smoothstep(0.0, 0.1, ph) * (1.0 - smoothstep(0.85, 1.0, ph)), 0.0, 1.0));
    \\    gl_Position = put(p); vec4 q = u_vp * vec4(u_at.xyz + (p + vec3(0.0, 0.026 * (0.6 + 0.8 * r2), 0.0)) * u_at.w, 1.0);
    \\    gl_PointSize = max(abs(q.y / q.w - gl_Position.y / gl_Position.w) * u_h * 0.5, 1.5);
    \\    if (v_z < 0.0) gl_Position = vec4(2.0, 2.0, 2.0, 1.0);
    \\  } else {
    \\    // 足元の水面: 落ちたところから広がる波紋
    \\    float th = float(gl_VertexID / 2) / 256.0 * TAU, k = float(gl_VertexID % 2);
    \\    v_c = vec4(u_ice, 1.0); v_q = vec4(th, k, 0.0, 0.0); gl_Position = put(ring(th, mix(0.5, 1.85, k), 0.0));
    \\  }
    \\}
;
const water_fs =
    \\#version 300 es
    \\precision highp float; precision highp int;
    \\in vec4 v_c; in vec4 v_q; in float v_z;
    \\uniform vec4 u_m; uniform vec4 u_s; uniform vec2 u_kicks[6]; uniform vec3 u_ice; uniform vec3 u_pale; uniform int u_kind; uniform int u_f; uniform float u_alpha;
    \\out vec4 o;
    \\float hash(float i){ return fract(sin(i * 12.9898 + 1.7) * 43758.5453); }
    \\// 流れる水のすじ: 角度ごとに速さのちがう光が、噴き口から先へ走る
    \\float strand(float x, float s, float n){
    \\  float p = x * n, i = floor(p), f = fract(p) - 0.5, h = hash(mod(i, n));
    \\  float run = fract(s * (0.9 + 0.5 * h) - u_s.x * (0.7 + 0.5 * h) + h * 7.0);
    \\  return exp(-f * f * 22.0) * (0.25 + 0.95 * pow(run, 3.0) * (1.0 - smoothstep(0.86, 1.0, run)));
    \\}
    \\void main(){
    \\  if (v_z < 0.0) discard;
    \\  vec3 col = v_c.rgb; float al;
    \\  if (u_kind == 0) {
    \\    float x = v_q.x / 6.2831853, s = v_q.y;
    \\    float w = strand(x, s, 180.0) + 0.6 * strand(x + 0.0013, s, 97.0);
    \\    float crest = exp(-pow((s - 0.46) * 9.0, 2.0));
    \\    al = v_c.a * (0.1 + 0.62 * w + 0.22 * crest) * smoothstep(0.0, 0.06, s) * (1.0 - smoothstep(0.72, 1.0, s));
    \\    col = mix(col, u_pale, clamp(0.5 * crest + 0.35 * w, 0.0, 0.8));
    \\  } else if (u_kind == 1) {
    \\    float x = v_q.x, s = v_q.y, h = hash(v_q.z);
    \\    float coreL = exp(-x * x * 14.0), halo = exp(-x * x * 2.6) * (1.0 - x * x);
    \\    float q_ = fract(s * 1.6 - u_s.x * (1.1 + 0.5 * h) + h), run = pow(q_, 2.5) * (1.0 - smoothstep(0.86, 1.0, q_)) * 1.35;
    \\    float ends = u_f == 3 ? smoothstep(0.0, 0.05, s) * (1.0 - smoothstep(0.95, 1.0, s)) : u_f == 4 ? smoothstep(0.0, 0.1, s) * (1.0 - smoothstep(0.7, 1.0, s)) : 1.0 - smoothstep(0.75, 1.0, s) * 0.8;
    \\    al = v_c.a * ends * (coreL * (0.35 + 0.65 * run) + 0.3 * halo);
    \\    col = mix(col, u_pale, coreL * (0.3 + 0.5 * run));
    \\  } else if (u_kind == 2) {
    \\    vec2 q = gl_PointCoord * 2.0 - 1.0; float d = dot(q, q);
    \\    al = v_c.a * (exp(-d * 9.0) + 0.35 * exp(-d * 2.5) * (1.0 - min(d, 1.0)));
    \\  } else {
    \\    float r = mix(0.5, 1.85, v_q.y), w = 0.0;
    \\    for (int i = 0; i < 6; i++) { float a = u_kicks[i].x, d = r - 0.75 - a * 0.9; w += u_kicks[i].y * exp(-d * d * 900.0) * exp(-2.6 * a); }
    \\    float still = 0.05 * (0.5 + 0.5 * sin(r * 42.0 - u_s.x * 4.0));
    \\    al = (0.7 * w + still + 0.06 * u_m.w) * smoothstep(0.0, 0.2, v_q.y) * (1.0 - smoothstep(0.65, 1.0, v_q.y)); col = mix(u_ice, u_pale, min(w, 1.0));
    \\  }
    \\  al = clamp(al, 0.0, 1.0) * u_alpha * mix(0.7, 1.0, smoothstep(-0.5, 0.5, v_z * u_s.z));
    \\  o = vec4(col * al, al * 0.5);
    \\}
;
