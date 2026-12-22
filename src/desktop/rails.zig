// CPU の光の道: 筒(drum.zig)が出ている間、キャラクターの背中から壁紙の水平線へ延びるレール。1 本 = CPU のコア(多いときは束ねる)。
// 光の粒の速さと明るさがそのコアの負荷。拍を振ると太い粒が走り、両腕を広げると全部が同じ拍で流れる。
// 壁紙の上に直接、体より先に描く(体を描く MSAA の枠を広げないため)。レールも粒も、まとめて 1 回で描く。
const std = @import("std");
const gfx = @import("../gfx/gfx.zig");
const theme = @import("../gfx/theme.zig");
const anim = @import("../gfx/anim.zig");
const Color = anim.Color;
const c = @import("../c.zig");

const MAX = 8;
/// 1 本に流れる粒の数
const DOTS = 12;
/// 1 本あたりの数: レール + 粒 + 太い粒
const PER = DOTS + 2;
/// 太い粒が水平線へ着くまでの秒
const RUN: f32 = 2.2;
/// 「星の海」の水平線の高さ(NDC)
/// shortcut: ほかの壁紙でも同じ高さ。水平線の高さが違う壁紙で気になったら、壁紙から渡す
const HORIZON: f32 = -0.195;

var n: usize = 0;
var group: usize = 1;
var load = [_]f32{0} ** MAX;
var phase = [_]f32{0} ** MAX;
var pulse = [_]f32{-100} ** MAX;
var now: f32 = 0;
var sync: f32 = 0;
var sync_until: f32 = -100;
var beat_phase: f32 = 0;
var calm_t: f32 = -100;
var still = false;
var prog: c.GLuint = 0;

/// cores: コアごとの使用率(0 … 1)。quiet: 動きを減らす(粒は流さず、明るさだけ)
pub fn step(cores: []const f32, dt: f32, t: f32, quiet: bool) void {
    now = t;
    still = quiet;
    group = @max((cores.len + MAX - 1) / MAX, 1);
    n = (cores.len + group - 1) / group;
    const on: f32 = if (t < sync_until) 1 else 0;
    sync += (on - sync) * (1 - @exp(-dt * 4));
    beat_phase = @mod(beat_phase + dt * 0.5, 1);
    // 抑えた後は、しばらくゆっくり流れる
    const slow = 1 - 0.6 * @exp(-@max(t - calm_t, 0) / 2.5);
    for (0..n) |i| {
        const part = cores[i * group .. @min((i + 1) * group, cores.len)];
        var sum: f32 = 0;
        for (part) |v| sum += v;
        load[i] += (sum / @as(f32, @floatFromInt(part.len)) - load[i]) * (1 - @exp(-dt * 3));
        phase[i] = @mod(phase[i] + dt * (0.05 + 0.5 * load[i]) * slow, 1);
    }
}

/// そのコアの道へ太い粒を走らせる
pub fn beat(core: usize) void {
    if (n > 0) pulse[@min(core / group, n - 1)] = now;
}

pub fn open(secs: f32) void {
    sync_until = now + secs;
}

pub fn calm() void {
    calm_t = now;
}

/// mid: 背中の点、edge: その横へ筒の半径だけ離れた点(どちらもクリップ座標)。alpha: 筒の出方
pub fn draw(mid: [4]f32, edge: [4]f32, view: [2]f32, acc: Color, alpha: f32) void {
    if (n == 0 or alpha <= 0.001 or mid[3] <= 0.001) return;
    if (prog == 0) prog = gfx.program(vs, fs) catch return;
    var q: [MAX * 3][4]f32 = undefined;
    var a: [MAX][4]f32 = undefined;
    const w = mid[3];
    const x = mid[0] / w;
    const y = mid[1] / w;
    const r = @abs(edge[0] / edge[3] - x);
    for (0..n) |i| {
        // 左右に分けて、内側から外側へ
        const u = (@as(f32, @floatFromInt(i)) + 0.5) / @as(f32, @floatFromInt(n)) * 2 - 1;
        const s = std.math.sign(u);
        const k = @abs(u);
        const p = [3][3]f32{
            .{ x + u * r * 0.3, y + 0.03 * (1 - k), w },
            .{ x + s * r * (0.7 + 1.5 * k), y + 0.16 * (1 - k * 0.6), w * 1.5 },
            .{ x + s * r * (1.2 + 4.6 * k * k), HORIZON, w * 7 },
        };
        for (p, 0..) |v, j| q[i * 3 + j] = .{ v[0] * v[2], v[1] * v[2], 0, v[2] };
        a[i] = .{ load[i], phase[i], (now - pulse[i]) / RUN, 0 };
    }
    const loc = struct {
        fn f(name: [*:0]const u8) c.GLint {
            return c.glGetUniformLocation(prog, name);
        }
    }.f;
    const ops = theme.opsOn();
    const dot = if (ops) theme.ops_gold else Color.hex(0xd8f1ff);
    c.glUseProgram(prog);
    c.glUniform4fv(loc("u_q"), @intCast(n * 3), &q[0]);
    c.glUniform4fv(loc("u_a"), @intCast(n), &a[0]);
    c.glUniform4f(loc("u_s"), sync, beat_phase, if (still) 1 else 0, if (ops) 1 else 0);
    c.glUniform2f(loc("u_view"), view[0], view[1]);
    c.glUniform3f(loc("u_acc"), acc.r, acc.g, acc.b);
    c.glUniform3f(loc("u_dot"), dot.r, dot.g, dot.b);
    c.glUniform1f(loc("u_alpha"), alpha);
    c.glDisable(c.GL_DEPTH_TEST);
    c.glEnable(c.GL_BLEND);
    c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);
    c.glDrawArraysInstanced(c.GL_TRIANGLE_STRIP, 0, SEG * 2 + 2, @intCast(n * PER));
}

/// 帯の分け目の数。頂点の配列は使わず、番号から決める
const SEG = 32;

const vs =
    \\#version 300 es
    \\uniform vec4 u_q[24]; uniform vec4 u_a[8]; uniform vec4 u_s; uniform vec2 u_view;
    \\out vec2 v_q; flat out vec3 v_k; out float v_x;
    \\const float DOTS = 12.0;
    \\vec4 at(int r, float u){
    \\  vec4 a = u_q[r * 3], b = u_q[r * 3 + 1], c = u_q[r * 3 + 2];
    \\  return mix(mix(a, b, u), mix(b, c, u), u);
    \\}
    \\void main(){
    \\  int r = gl_InstanceID / 14, k = gl_InstanceID % 14;
    \\  float s = float(gl_VertexID / 2) / 32.0, side = float(gl_VertexID % 2) * 2.0 - 1.0;
    \\  vec4 L = u_a[r];
    \\  float px = u_view.y / 1080.0, u, len = 0.0, wd, al;
    \\  if (k == 0) { u = s; wd = 10.0; al = 0.45 + 0.5 * L.x; if (u_s.z > 0.5 && L.z < 1.0) al += 0.5 * (1.0 - L.z); }
    \\  else if (k < 13) {
    \\    float own = fract(float(k) / DOTS + L.y + float(r) * 0.37);
    \\    // 同じ拍: 4 つの列にそろう
    \\    float beat = fract(floor(float(k) / 3.0) / 4.0 + u_s.y + float(k % 3) * 0.012);
    \\    u = own + (fract(beat - own + 0.5) - 0.5) * u_s.x; u = fract(u);
    \\    len = mix(16.0, 40.0, L.x); wd = 10.0 + 6.0 * L.x + 4.0 * u_s.x;
    \\    al = (0.3 + 0.7 * max(L.x, u_s.x)) * smoothstep(0.0, 0.08, u) * (1.0 - smoothstep(0.85, 1.0, u)) * (1.0 - u_s.z);
    \\  } else {
    \\    u = clamp(L.z, 0.0, 1.0); len = 110.0; wd = 24.0;
    \\    al = L.z >= 0.0 && L.z < 1.0 ? smoothstep(0.0, 0.05, u) * (1.0 - smoothstep(0.9, 1.0, u)) * (1.0 - u_s.z) : 0.0;
    \\  }
    \\  if (u_s.w > 0.5 && k > 0) { wd *= 0.55; len = wd; } // 朱鏡: 四角い粒
    \\  vec4 p = at(r, u), q = at(r, u + 0.01);
    \\  vec2 a = p.xy / p.w, d = normalize((q.xy / q.w - a) * u_view + vec2(1e-5, 0.0));
    \\  float near = u_q[r * 3].w / p.w;
    \\  float w = max(wd * mix(0.3, 1.0, near), 3.0) * px, l = len * near * px;
    \\  if (u_s.w > 0.5 && k > 0) l = w;
    \\  a += (vec2(-d.y, d.x) * side * w + d * (s * 2.0 - 1.0) * l) * 2.0 / u_view;
    \\  gl_Position = vec4(a, 0.0, al > 0.0 ? 1.0 : 0.0);
    \\  v_q = vec2(k == 0 ? s : s * 2.0 - 1.0, side); v_k = vec3(al, k == 0 ? w / px : 0.0, 0.0); v_x = a.x;
    \\}
;
const fs =
    \\#version 300 es
    \\precision highp float;
    \\in vec2 v_q; flat in vec3 v_k; in float v_x;
    \\uniform vec4 u_s; uniform vec3 u_acc; uniform vec3 u_dot; uniform float u_alpha;
    \\out vec4 o;
    \\void main(){
    \\  float d = abs(v_q.y), al; vec3 col;
    \\  if (v_k.y > 0.0) {
    \\    float line = 1.0 - smoothstep(1.0 / v_k.y, 2.2 / v_k.y, d);
    \\    al = (line * 0.9 + exp(-d * d * 7.0) * 0.22) * smoothstep(0.0, 0.1, v_q.x) * (1.0 - 0.6 * v_q.x);
    \\    col = mix(u_acc, u_dot, 0.35 * v_k.x);
    \\  } else if (u_s.w > 0.5) { al = 1.0; col = u_dot; }
    \\  else {
    \\    // 頭が明るく、尾を引く
    \\    float h = v_q.x < 0.6 ? smoothstep(-1.0, 0.6, v_q.x) : 1.0 - smoothstep(0.6, 1.0, v_q.x);
    \\    al = h * h * (exp(-d * d * 22.0) + 0.35 * exp(-d * d * 5.0) * (1.0 - d));
    \\    col = mix(u_acc, u_dot, 0.35 + 0.65 * h);
    \\  }
    \\  al = clamp(al * v_k.x, 0.0, 1.0) * u_alpha * (1.0 - smoothstep(0.82, 1.0, abs(v_x))); // 手前の小さな画面の端で切れないように
    \\  o = vec4(col * al, al);
    \\}
;
