// ダッシュボードの「ヘッドホン」タブの 3D モデル(ヘッドホンと、ケースつきのイヤホン)。
// モデルのファイルは持たず、形を式(距離関数)で書いて、小さな四角の中だけ光線を進めて描く。
// ドラッグで回せる。触らずにしばらくすると止まり、描き直しも止まる。
const std = @import("std");
const c = @import("../c.zig");
const anim = @import("../gfx/anim.zig");
const gfx = @import("../gfx/gfx.zig");
const Spring = anim.Spring;
const Color = anim.Color;

/// 触らずにこの秒数たったら、揺れを止める
const REST: f32 = 14;

pub const Model = struct {
    /// 開いたとき、横からくるりと正面へ
    enter: Spring = Spring.init(0, 0.9, 0.8),
    yaw: f32 = 0,
    pitch: f32 = 0,
    vyaw: f32 = 0,
    grab: ?[2]f32 = null,
    /// 揺れと波の時計(止まっている間は進まない)
    t: f32 = 0,
    idle: f32 = 0,
    amp: Spring = Spring.init(1, 0.8, 1.0),
    /// ノイズキャンセリング・外音取り込み・つながっているか
    nc: Spring = Spring.init(0, 0.45, 0.9),
    tr: Spring = Spring.init(0, 0.45, 0.9),
    on: Spring = Spring.init(0, 0.5, 0.9),

    pub fn wake(self: *Model) void {
        self.idle = 0;
    }

    pub fn press(self: *Model, p: [2]f32) void {
        self.grab = p;
        self.vyaw = 0;
        self.wake();
    }

    /// 動かしたら true
    pub fn move(self: *Model, p: [2]f32) bool {
        const g = self.grab orelse return false;
        const dx = (p[0] - g[0]) * 0.011;
        self.yaw += dx;
        self.vyaw = dx * 30;
        self.pitch = std.math.clamp(self.pitch + (p[1] - g[1]) * 0.008, -0.9, 0.9);
        self.grab = p;
        self.wake();
        return true;
    }

    pub fn release(self: *Model) void {
        self.grab = null;
    }
};

pub const Look = struct {
    buds: bool,
    nc: bool,
    tr: bool,
    on: bool,
    /// 動きを減らす設定: 揺らさない・波を流さない(ドラッグでは回せる)
    still: bool,
    acc: Color,
};

var prog: c.GLuint = 0;
var failed = false;

/// (x, y, w, h) の中に描く。動いている間は true
pub fn draw(m: *Model, cv: *gfx.Canvas, x: f32, y: f32, w: f32, h: f32, dt: f32, look: Look) bool {
    m.enter.set(1);
    m.nc.set(if (look.nc) 1 else 0);
    m.tr.set(if (look.tr) 1 else 0);
    m.on.set(if (look.on) 1 else 0);
    if (look.still) m.enter.snap(1);
    m.idle += dt;
    const lively = !look.still and m.idle < REST;
    m.amp.set(if (lively) 1 else 0);
    var sp = [_]*Spring{ &m.enter, &m.nc, &m.tr, &m.on, &m.amp };
    var animating = anim.stepAll(&sp, dt) or lively or m.grab != null;
    m.t += dt * std.math.clamp(m.amp.x, 0, 1);
    if (m.grab == null and @abs(m.vyaw) > 0.02) {
        m.yaw += m.vyaw * dt;
        m.vyaw *= @exp(-dt * 2.6);
        animating = true;
    }

    const a = cv.xf.a;
    if (a <= 0.001 or failed) return animating;
    if (prog == 0) prog = gfx.program(vs, fs) catch {
        failed = true;
        return false;
    };
    cv.flush();
    const k = cv.scale;
    const s = cv.xf.s * k;
    const fbw = cv.size[0] * k;
    const fbh = cv.size[1] * k;
    // 既定のフレームバッファは下が y=0
    const x0 = (cv.xf.tx + x * cv.xf.s) * k;
    const y1 = fbh - (cv.xf.ty + y * cv.xf.s) * k;
    const x1 = x0 + w * s;
    const y0 = y1 - h * s;
    // ドロワーが開く途中は、見えている分だけ
    var r = [4]f32{ x0, y0, x1, y1 };
    if (cv.clip[2] > 0) r = .{
        @max(x0, cv.clip[0] * k),
        @max(y0, fbh - (cv.clip[1] + cv.clip[3]) * k),
        @min(x1, (cv.clip[0] + cv.clip[2]) * k),
        @min(y1, fbh - cv.clip[1] * k),
    };
    if (r[2] <= r[0] or r[3] <= r[1]) return animating;

    const yaw = m.yaw + 0.5 * @sin(m.t * 0.55 + 0.6) + (m.enter.x - 1) * 2.4;
    const pitch = m.pitch + 0.16 + 0.05 * @sin(m.t * 0.8);
    const loc = struct {
        fn f(name: [*:0]const u8) c.GLint {
            return c.glGetUniformLocation(prog, name);
        }
    }.f;
    c.glEnable(c.GL_BLEND);
    c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);
    c.glUseProgram(prog);
    c.glUniform4f(loc("u_rect"), r[0] / fbw * 2 - 1, r[1] / fbh * 2 - 1, r[2] / fbw * 2 - 1, r[3] / fbh * 2 - 1);
    c.glUniform4f(loc("u_view"), (x0 + x1) / 2, (y0 + y1) / 2, h * s, w / h);
    c.glUniform4f(loc("u_rot"), @cos(yaw), @sin(yaw), @cos(pitch), @sin(pitch));
    c.glUniform4f(loc("u_k"), m.nc.x, m.tr.x, std.math.clamp(m.on.x, 0, 1), if (look.buds) 1 else 0);
    c.glUniform3f(loc("u_acc"), look.acc.r, look.acc.g, look.acc.b);
    c.glUniform1f(loc("u_t"), m.t);
    c.glUniform1f(loc("u_a"), a * std.math.clamp(m.enter.x * 1.6, 0, 1));
    c.glBindVertexArray(cv.gpu.empty_vao);
    c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);
    c.glBindVertexArray(0);
    return animating;
}

const vs =
    \\#version 300 es
    \\uniform vec4 u_rect;
    \\void main(){
    \\  vec2 p = vec2(float(gl_VertexID & 1), float(gl_VertexID >> 1));
    \\  gl_Position = vec4(mix(u_rect.xy, u_rect.zw, p), 0.0, 1.0);
    \\}
;

// 材質: 1 本体 2 布・パッド 3 金属 4 光る輪 5 シリコン 6 ケース
const fs =
    \\#version 300 es
    \\precision highp float;
    \\uniform vec4 u_view; uniform vec4 u_rot; uniform vec4 u_k; uniform vec3 u_acc; uniform float u_t; uniform float u_a;
    \\out vec4 o;
    \\const float F = 2.2; const float CAM = 4.6;
    \\vec2 near(vec2 a, vec2 b){ return a.x < b.x ? a : b; }
    \\float smin(float a, float b, float k){ float h = max(k - abs(a - b), 0.0) / k; return min(a, b) - h * h * k * 0.25; }
    \\float cap(vec3 p, vec3 a, vec3 b, float r){ vec3 pa = p - a, ba = b - a; return length(pa - ba * clamp(dot(pa, ba) / dot(ba, ba), 0.0, 1.0)) - r; }
    \\float ell(vec3 p, vec3 r){ float k0 = length(p / r), k1 = length(p / (r * r)); return k0 * (k0 - 1.0) / max(k1, 1e-4); }
    \\float rbox(vec2 p, vec2 b, float r){ vec2 q = abs(p) - b + r; return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r; }
    \\vec2 phones(vec3 p){
    \\  p.x = abs(p.x);
    \\  vec3 q = p - vec3(0.86, -0.38, 0.0);
    \\  q.xy = mat2(0.995, 0.0998, -0.0998, 0.995) * q.xy;
    \\  float rad = length(q.yz * vec2(0.9, 1.0));
    \\  vec2 d = vec2(rbox(vec2(rad, q.x - 0.09), vec2(0.5, 0.17), 0.09), 1.0);
    \\  // 外側の面の、浅いくぼみ
    \\  d.x = max(d.x, -(length(vec2(max(rad - 0.27, 0.0), q.x - 0.29)) - 0.045));
    \\  d = near(d, vec2(length(vec2(rad - 0.36, (q.x + 0.17) * 0.95)) - 0.135, 2.0));
    \\  d = near(d, vec2(rbox(vec2(rad, q.x + 0.1), vec2(0.34, 0.05), 0.02), 2.0));
    \\  d = near(d, vec2(length(vec2(rad - 0.325, q.x - 0.258)) - 0.016, 4.0));
    \\  // 音量のつまみ
    \\  vec3 n = q - vec3(0.09, -0.36, 0.4);
    \\  d = near(d, vec2(rbox(vec2(length(n.yz), n.x), vec2(0.085, 0.085), 0.02), 3.0));
    \\  float l = length(p.xy);
    \\  d = near(d, vec2(max(rbox(vec2(l - 0.985, p.z), vec2(0.036, 0.13), 0.034), 0.1 - p.y), 1.0));
    \\  d = near(d, vec2(max(rbox(vec2(l - 0.915, p.z), vec2(0.055, 0.15), 0.05), 0.52 - p.y), 2.0));
    \\  d = near(d, vec2(cap(p, vec3(0.975, 0.16, 0.0), vec3(0.945, -0.2, 0.0), 0.042), 3.0));
    \\  return d;
    \\}
    \\vec2 buds(vec3 p){
    \\  p.y -= 0.1;
    \\  vec3 q = abs(p - vec3(0.0, -0.64, -0.12)) - vec3(0.5, 0.36, 0.2) + 0.19;
    \\  vec2 d = vec2(length(max(q, 0.0)) + min(max(q.x, max(q.y, q.z)), 0.0) - 0.19, 6.0);
    \\  vec3 b = vec3(abs(p.x), p.yz) - vec3(0.5, 0.52, 0.1);
    \\  float h = ell(b, vec3(0.25, 0.24, 0.23));
    \\  h = smin(h, cap(b, vec3(0.0), vec3(-0.17, 0.03, 0.1), 0.125), 0.1);
    \\  float st = cap(b, vec3(0.09, -0.06, 0.0), vec3(0.12, -0.56, 0.02), 0.082);
    \\  d = near(d, vec2(smin(h, st, 0.12), b.y < -0.585 ? 3.0 : 1.0));
    \\  vec3 e = b - vec3(-0.25, 0.045, 0.15);
    \\  return near(d, vec2(ell(e, vec3(0.115, 0.15, 0.15)), 5.0));
    \\}
    \\vec2 map(vec3 p){ return u_k.w > 0.5 ? buds(p) : phones(p); }
    \\vec3 toModel(vec3 v){
    \\  v.yz = vec2(u_rot.z * v.y + u_rot.w * v.z, -u_rot.w * v.y + u_rot.z * v.z);
    \\  return vec3(u_rot.x * v.x - u_rot.y * v.z, v.y, u_rot.y * v.x + u_rot.x * v.z);
    \\}
    \\vec2 toScreen(vec3 v){
    \\  v = vec3(u_rot.x * v.x + u_rot.y * v.z, v.y, -u_rot.y * v.x + u_rot.x * v.z);
    \\  v.yz = vec2(u_rot.z * v.y - u_rot.w * v.z, u_rot.w * v.y + u_rot.z * v.z);
    \\  return v.xy * F / (CAM - v.z);
    \\}
    \\// まわりの音: ノイズキャンセリングでは手前の弧で止まり、外音取り込みでは耳まで届く
    \\float waves(vec2 uv){
    \\  float s = 0.0;
    \\  for (int i = 0; i < 2; i++) {
    \\    float k = i == 0 ? 1.0 : -1.0;
    \\    vec2 a = toScreen(u_k.w > 0.5 ? vec3(0.52 * k, 0.6, 0.1) : vec3(0.95 * k, -0.38, 0.0));
    \\    vec2 v = uv - a; float d = length(v);
    \\    vec2 dir = normalize(vec2(a.x + 0.02 * k, 0.0));
    \\    float side = smoothstep(0.45, 0.95, dot(v / max(d, 1e-3), dir));
    \\    float w = pow(0.5 + 0.5 * sin(d * 75.0 + u_t * 4.5), 3.0) * smoothstep(0.46, 0.3, d);
    \\    float wall = u_k.w > 0.5 ? 0.17 : 0.215;
    \\    float shield = exp(-pow((d - wall) * 130.0, 2.0)) + 0.35 * exp(-pow((d - wall) * 34.0, 2.0));
    \\    s += side * (u_k.x * (w * smoothstep(wall, wall + 0.05, d) * 0.45 + shield) + u_k.y * w * smoothstep(0.06, 0.14, d) * 0.8);
    \\  }
    \\  return s;
    \\}
    \\// 撮影用の照明を写し込む
    \\vec3 room(vec3 r){
    \\  float top = smoothstep(0.35, 0.95, r.y);
    \\  float box = smoothstep(0.55, 0.62, dot(r, normalize(vec3(-0.75, 0.35, 0.6))));
    \\  float strip = smoothstep(0.9, 0.94, dot(r, normalize(vec3(0.95, 0.12, 0.25))));
    \\  return vec3(0.05, 0.06, 0.09) + vec3(0.75, 0.85, 1.0) * top * 0.55 + vec3(1.0) * box * 0.8 + u_acc * strip * 1.4;
    \\}
    \\void main(){
    \\  vec2 uv = (gl_FragCoord.xy - u_view.xy) / u_view.z;
    \\  // 音の波は、枠の端で切れないように消す
    \\  vec2 e = abs(uv) / vec2(u_view.w * 0.5, 0.5);
    \\  float fade = smoothstep(1.0, 0.86, max(e.x, e.y));
    \\  float wv = clamp(waves(uv), 0.0, 1.0) * 0.6 * fade * u_k.z;
    \\  vec4 acc = vec4(u_acc * wv, wv);
    \\  vec3 ro = toModel(vec3(0.0, 0.0, CAM)), rd = toModel(normalize(vec3(uv, -F)));
    \\  // 形を包む球に当たらない所は進めない
    \\  float bb = dot(ro, rd), disc = bb * bb - dot(ro, ro) + 1.5 * 1.5;
    \\  vec4 col = vec4(0.0);
    \\  if (disc > 0.0) {
    \\    float sq = sqrt(disc), t = -bb - sq, end = -bb + sq, best = 1e3, bt = t;
    \\    float px = 1.0 / (u_view.z * F);
    \\    for (int i = 0; i < 72; i++) {
    \\      float d = map(ro + rd * t).x;
    \\      float q = d / (px * t);
    \\      if (q < best) { best = q; bt = t; }
    \\      if (q < 0.25 || t > end) break;
    \\      t += d * 0.88;
    \\    }
    \\    // 縁は、いちばん近づいた距離(画素)でぼかす
    \\    float cov = clamp(1.25 - best, 0.0, 1.0);
    \\    if (cov > 0.0) {
    \\      vec3 p = ro + rd * bt; vec2 m = map(p);
    \\      vec2 h = vec2(1.0, -1.0) * 0.0018;
    \\      vec3 n = normalize(h.xyy * map(p + h.xyy).x + h.yyx * map(p + h.yyx).x + h.yxy * map(p + h.yxy).x + h.xxx * map(p + h.xxx).x);
    \\      float ao = clamp(0.35 + 0.65 * (map(p + n * 0.05).x / 0.05 * 0.5 + map(p + n * 0.16).x / 0.16 * 0.5), 0.0, 1.0);
    \\      // 光は見ている側に置く(回しても、照らされる向きは変わらない)
    \\      vec3 kl = toModel(normalize(vec3(-0.55, 0.75, 0.7))), fl = toModel(normalize(vec3(0.8, 0.1, 0.5)));
    \\      float dif = max(dot(n, kl), 0.0), fil = max(dot(n, fl), 0.0), fre = pow(1.0 - max(dot(n, -rd), 0.0), 4.0);
    \\      float sh = 1.0, st = 0.06;
    \\      for (int i = 0; i < 12; i++) { float d = map(p + kl * st).x; sh = min(sh, 9.0 * d / st); st += clamp(d, 0.03, 0.16); if (sh < 0.02) break; }
    \\      dif *= clamp(sh, 0.0, 1.0);
    \\      vec3 r = reflect(rd, n);
    \\      // 写り込みも見ている側の部屋で
    \\      r = vec3(dot(r, toModel(vec3(1.0, 0.0, 0.0))), dot(r, toModel(vec3(0.0, 1.0, 0.0))), dot(r, toModel(vec3(0.0, 0.0, 1.0))));
    \\      vec3 env = room(r), alb; float gl;
    \\      if (m.y < 1.5) { alb = u_k.w > 0.5 ? vec3(0.9, 0.91, 0.93) : vec3(0.62, 0.65, 0.7); gl = u_k.w > 0.5 ? 0.16 : 0.07; }
    \\      else if (m.y < 2.5) { alb = vec3(0.05, 0.055, 0.065); gl = 0.03; }
    \\      else if (m.y < 3.5) { alb = vec3(0.2, 0.21, 0.23); gl = 0.75; }
    \\      else if (m.y < 4.5) { alb = u_acc * 0.4; gl = 0.1; }
    \\      else if (m.y < 5.5) { alb = vec3(0.62, 0.64, 0.68); gl = 0.05; }
    \\      else { alb = vec3(0.9, 0.91, 0.93); gl = 0.16; }
    \\      if (u_k.w > 0.5) {
    \\        vec3 q = p - vec3(0.0, 0.1, 0.0);
    \\        // ケースのふたの継ぎ目と、正面の小さな灯り
    \\        if (m.y > 5.5) {
    \\          alb *= 1.0 - 0.75 * smoothstep(0.011, 0.004, abs(q.y + 0.5));
    \\          float led = length(q.xy - vec2(0.0, -0.6));
    \\          if (q.z > 0.0) alb = mix(alb, vec3(0.25, 1.0, 0.45) * 1.6, smoothstep(0.022, 0.014, led) * u_k.z);
    \\        } else if (m.y < 1.5) {
    \\          // 黒い網: 頭の外側と、軸の先
    \\          vec3 b = vec3(abs(q.x), q.yz) - vec3(0.5, 0.52, 0.1);
    \\          float g = min(length((b - vec3(0.13, 0.15, 0.13)) * vec3(1.0, 1.8, 1.0)) - 0.075, 1.0);
    \\          alb = mix(alb, vec3(0.05), smoothstep(0.008, -0.008, g));
    \\        }
    \\      }
    \\      vec3 lit = alb * (vec3(1.0, 0.98, 0.95) * dif * 1.05 + vec3(0.55, 0.68, 0.9) * (0.3 + 0.2 * n.y) * ao + u_acc * fil * 0.16);
    \\      lit += env * (gl + fre * 0.45) * ao;
    \\      if (m.y > 3.5 && m.y < 4.5) lit += u_acc * (0.35 + 1.0 * max(u_k.x, u_k.y * 0.6)) * u_k.z;
    \\      lit = lit / (1.0 + 0.25 * lit);
    \\      lit = pow(max(lit, 0.0), vec3(1.0 / 1.5));
    \\      // つながっていないときは、影のように沈める
    \\      float lum = dot(lit, vec3(0.3, 0.59, 0.11));
    \\      lit = mix(vec3(lum) * vec3(0.5, 0.56, 0.66), lit, 0.25 + 0.75 * u_k.z);
    \\      float al = cov * mix(0.62, 1.0, u_k.z);
    \\      col = vec4(min(lit, 1.0) * al, al);
    \\    }
    \\  }
    \\  o = (col + acc * (1.0 - col.a)) * u_a;
    \\}
;
