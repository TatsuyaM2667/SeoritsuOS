// 音楽のビジュアライザー: 曲が鳴っている間、壁紙のキャラクターを囲んで光る。3 種類(lib.beat.Style)を切り替える。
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
        return;
    }
    const other = shared(app);
    if (want == .off or other != null) v.spec.stop() else if (!v.spec.running()) v.spec.start();
    if (v.w <= 0 and want == .off) return;
    v.t = @mod(v.t + dt, 3600);
    v.music.step(if (other) |x| &x.values else &v.spec.values, dt);
    v.ang = @mod(v.ang + dt * switch (v.shown) {
        .bloom => @as(f32, 0.1),
        .curtain => 0.32 * (1 + 1.4 * v.music.k.env),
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

/// at: 足元の真ん中・unit: 長さの基準(身長の 1/1.6)・head: 頭の後ろの点(ワールド座標)。back: 体より奥の半分
pub fn draw(app: *App, back: bool, vp: [16]f32, at: [3]f32, unit: f32, head: [3]f32, view: [2]f32) void {
    const v = if (s) |*x| x else return;
    if (v.w <= 0.001 or v.shown == .off) return;
    if (prog == 0) prog = gfx.program(vs, fs) catch return;
    const loc = struct {
        fn f(name: [*:0]const u8) c.GLint {
            return c.glGetUniformLocation(prog, name);
        }
    }.f;
    const m = &v.music;
    const ops = theme.opsOn();
    const ice = theme.accent(app);
    const pale = if (ops) theme.ops_gold else anim.Color.hex(0xeaf4ff);
    const e = v.w * v.w * (3 - 2 * v.w);
    // 電池の間は粒を半分に(1 粒を少し大きく)
    const half: c_int = if (app.sys.battery.on_ac) 1 else 2;
    c.glUseProgram(prog);
    c.glUniformMatrix4fv(loc("u_vp"), 1, c.GL_FALSE, &vp);
    c.glUniform4f(loc("u_at"), at[0], at[1], at[2], unit);
    c.glUniform3f(loc("u_head"), head[0], head[1], head[2]);
    c.glUniform1fv(loc("u_bars"), beat.BARS, &m.bars);
    c.glUniform2fv(loc("u_kicks"), beat.KICKS, &m.kicks[0]);
    c.glUniform4f(loc("u_m"), m.k.env, m.s.env, m.h.env, m.bass);
    c.glUniform4f(loc("u_s"), v.t, v.ang, if (back) 1 else -1, @floatFromInt(half));
    c.glUniform1f(loc("u_h"), view[1]);
    c.glUniform3f(loc("u_ice"), ice.r, ice.g, ice.b);
    c.glUniform3f(loc("u_pale"), pale.r, pale.g, pale.b);
    // 手前の半分は、パネルの字を読めるように薄く(つながった幕は、境目が見えないようにシェーダで少しずつ)
    c.glUniform1f(loc("u_alpha"), e * @as(f32, if (back or v.shown == .curtain) 1 else 0.6));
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
