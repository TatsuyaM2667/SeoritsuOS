// 3D のキャラクター(MikuMikuDance の PMX モデル)を常駐させるワークスペース。
//
// 設定の character { model "…/xxx.pmx" ; workspace 9 } のワークスペースを開いている出力では、壁紙の上に
// キャラクターを描く(窓はその上に並ぶ)。待機の動き: 呼吸・ゆれ・まばたき・カーソルの方を見る。
//
//   * 読み込み: 別のスレッドで PMX を読み(src/lib/pmx.zig)、テクスチャを画素に直す。GL への転送は描画の中で
//   * スキニング: GPU。ボーンの行列は RGBA32F のテクスチャ(1 本 = 4 画素)で渡す(uniform では本数が足りない)
//   * 描く先: キャラクターを囲む矩形だけの MSAA(4 倍)のフレームバッファ。描いてから壁紙の上に重ねる。
//     ワークスペースを離れたら解放する(全画面の MSAA は 70MB ほどになるため)
//   * 輪郭線: 材質の「縁」の指定(0x10)があるものは、法線の方へ膨らませた裏面を縁の色で描く(背面法)
const std = @import("std");
const c = @import("../c.zig");
const gfx = @import("../gfx/gfx.zig");
const appmod = @import("../core/app.zig");
const App = appmod.App;
const Output = appmod.Output;
const lib = @import("ame_lib");
const pmx = lib.pmx;
const loop = @import("../platform/loop.zig");
const cfgmod = lib.config;

const log = std.log.scoped(.character);
const ca = std.heap.c_allocator;

/// テクスチャの一辺の上限(大きいものは半分ずつ縮める。メモリのため)
const MAX_TEX = 2048;
const BONE_TEX_W = 256;

// ---------------------------------------------------------------------------
// 行列(列優先 4x4)
// ---------------------------------------------------------------------------

const Mat = [16]f32;

fn ident() Mat {
    return .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };
}
fn mul(a: Mat, b: Mat) Mat {
    var r: Mat = undefined;
    for (0..4) |col| for (0..4) |row| {
        var s: f32 = 0;
        for (0..4) |k| s += a[k * 4 + row] * b[col * 4 + k];
        r[col * 4 + row] = s;
    };
    return r;
}
fn translate(x: f32, y: f32, z: f32) Mat {
    var m = ident();
    m[12] = x;
    m[13] = y;
    m[14] = z;
    return m;
}
fn scale3(x: f32, y: f32, z: f32) Mat {
    var m = ident();
    m[0] = x;
    m[5] = y;
    m[10] = z;
    return m;
}
/// X → Y の順に回す(上下に頷く・左右に向く)と、Z(首をかしげる・体をゆらす)
fn rot(rx: f32, ry: f32, rz: f32) Mat {
    const cx, const sx = .{ @cos(rx), @sin(rx) };
    const cy, const sy = .{ @cos(ry), @sin(ry) };
    const cz, const sz = .{ @cos(rz), @sin(rz) };
    const mx: Mat = .{ 1, 0, 0, 0, 0, cx, sx, 0, 0, -sx, cx, 0, 0, 0, 0, 1 };
    const my: Mat = .{ cy, 0, -sy, 0, 0, 1, 0, 0, sy, 0, cy, 0, 0, 0, 0, 1 };
    const mz: Mat = .{ cz, sz, 0, 0, -sz, cz, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };
    return mul(my, mul(mx, mz));
}
fn perspective(fovy: f32, aspect: f32, near: f32, far: f32) Mat {
    const f = 1 / @tan(fovy / 2);
    return .{ f / aspect, 0, 0, 0, 0, f, 0, 0, 0, 0, (far + near) / (near - far), -1, 0, 0, 2 * far * near / (near - far), 0 };
}
fn lookAt(eye: [3]f32, at: [3]f32, up: [3]f32) Mat {
    const f = norm(.{ at[0] - eye[0], at[1] - eye[1], at[2] - eye[2] });
    const s = norm(cross(f, up));
    const u = cross(s, f);
    return .{ s[0], u[0], -f[0], 0, s[1], u[1], -f[1], 0, s[2], u[2], -f[2], 0, -dot(s, eye), -dot(u, eye), dot(f, eye), 1 };
}
fn dot(a: [3]f32, b: [3]f32) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}
fn cross(a: [3]f32, b: [3]f32) [3]f32 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}
fn norm(v: [3]f32) [3]f32 {
    const l = @sqrt(dot(v, v));
    return if (l > 0) .{ v[0] / l, v[1] / l, v[2] / l } else v;
}
/// 点を変換して (x, y, z, w) を返す
fn xform(m: Mat, p: [3]f32) [4]f32 {
    var r: [4]f32 = undefined;
    for (0..4) |row| r[row] = m[row] * p[0] + m[4 + row] * p[1] + m[8 + row] * p[2] + m[12 + row];
    return r;
}

// ---------------------------------------------------------------------------
// 読み込み(別のスレッド)
// ---------------------------------------------------------------------------

const Image = struct { px: ?[*]u8 = null, w: c_int = 0, h: c_int = 0 };

const Loaded = struct {
    model: pmx.Model,
    images: []Image,
};

/// Windows 流のテクスチャの道(\ 区切り・大文字小文字を区別しない)を、このモデルのフォルダから探す
fn resolve(dir: []const u8, rel: []const u8, buf: []u8) ?[:0]const u8 {
    var cur = std.fmt.bufPrint(buf, "{s}", .{dir}) catch return null;
    var it = std.mem.tokenizeAny(u8, rel, "\\/");
    while (it.next()) |part| {
        const base_len = cur.len;
        const p = std.fmt.bufPrint(buf[base_len..], "/{s}", .{part}) catch return null;
        cur = buf[0 .. base_len + p.len];
        std.fs.cwd().access(cur, .{}) catch {
            // 大文字小文字だけ違う名前を探す
            var d = std.fs.cwd().openDir(buf[0..base_len], .{ .iterate = true }) catch return null;
            defer d.close();
            var di = d.iterate();
            const found = while (di.next() catch null) |ent| {
                if (std.ascii.eqlIgnoreCase(ent.name, part)) break ent.name;
            } else return null;
            const q = std.fmt.bufPrint(buf[base_len..], "/{s}", .{found}) catch return null;
            cur = buf[0 .. base_len + q.len];
        };
    }
    if (cur.len >= buf.len) return null;
    buf[cur.len] = 0;
    return buf[0..cur.len :0];
}

fn loadThread(path: []u8) void {
    defer ca.free(path);
    const res = loadAll(path) catch |e| {
        log.warn("{s} を読めません: {s}", .{ path, @errorName(e) });
        st.state.store(.failed, .release);
        return;
    };
    st.loaded = res;
    st.state.store(.loaded, .release);
}

fn loadAll(path: []const u8) !*Loaded {
    const data = try std.fs.cwd().readFileAlloc(ca, path, 512 << 20);
    defer ca.free(data);
    var model = try pmx.parse(ca, data);
    errdefer model.deinit();
    const dir = std.fs.path.dirname(path) orelse ".";
    const images = try ca.alloc(Image, model.textures.len);
    for (images, model.textures) |*img, rel| {
        img.* = .{};
        var pb: [1024]u8 = undefined;
        const p = resolve(dir, rel, &pb) orelse {
            log.info("テクスチャが見つかりません: {s}", .{rel});
            continue;
        };
        var w: c_int = 0;
        var h: c_int = 0;
        var n: c_int = 0;
        const px = c.stbi_load(p.ptr, &w, &h, &n, 4) orelse {
            log.info("テクスチャを読めません: {s}", .{rel});
            continue;
        };
        while (w > MAX_TEX or h > MAX_TEX) lib.pixels.halveInPlace(px, &w, &h);
        img.* = .{ .px = px, .w = w, .h = h };
    }
    const l = try ca.create(Loaded);
    l.* = .{ .model = model, .images = images };
    return l;
}

// ---------------------------------------------------------------------------
// 状態
// ---------------------------------------------------------------------------

const LoadState = enum(u8) { none, loading, loaded, failed };

const Fbo = struct {
    out: ?*Output = null,
    w: c_int = 0,
    h: c_int = 0,
    ms_fbo: c.GLuint = 0,
    ms_color: c.GLuint = 0,
    ms_depth: c.GLuint = 0,
    fbo: c.GLuint = 0,
    tex: c.GLuint = 0,
};

const State = struct {
    app: ?*App = null,
    path: [512]u8 = undefined,
    path_len: usize = 0,
    state: std.atomic.Value(LoadState) = std.atomic.Value(LoadState).init(.none),
    thread: ?std.Thread = null,
    loaded: ?*Loaded = null,
    // GL
    ready: bool = false,
    vao: c.GLuint = 0,
    vbos: [7]c.GLuint = .{0} ** 7,
    ebo: c.GLuint = 0,
    textures: []c.GLuint = &.{},
    bone_tex: c.GLuint = 0,
    bone_rows: c_int = 1,
    prog: c.GLuint = 0,
    comp: c.GLuint = 0,
    // 姿勢
    global: []Mat = &.{},
    skin: []f32 = &.{},
    done: []bool = &.{},
    b_center: ?usize = null,
    b_upper: ?usize = null,
    b_upper2: ?usize = null,
    b_neck: ?usize = null,
    b_head: ?usize = null,
    /// 腕・ひじ(T ポーズのモデルの腕を下ろす)
    b_arms: [2]?usize = .{ null, null },
    b_elbows: [2]?usize = .{ null, null },
    /// 足・ひざ(歩く)
    b_legs: [2]?usize = .{ null, null },
    b_knees: [2]?usize = .{ null, null },
    has_blink: bool = false,
    // 歩き回る: 立ち止まる → 画面の中の別の場所へ向きを変えて歩く → 正面を向く
    walk_x: f32 = 0,
    target_x: f32 = 0,
    walking: bool = false,
    /// 体の向き(Y 回り。0 = 正面)と、歩きの強さ(0〜1。立ち止まると 0 へ)・歩きの周期
    facing: f32 = 0,
    stride: f32 = 0,
    phase: f32 = 0,
    idle_until: f32 = 4,
    placed: bool = false,
    rng: std.Random.DefaultPrng = std.Random.DefaultPrng.init(0x5eed),
    // ワークスペースを移るとき: 粒子になってほどけ(out)、新しい場所で集まって現れる(in)
    trans: enum { none, out, in } = .in,
    dissolve: f32 = 1,
    last_tags: u32 = 0,
    lo: [3]f32 = .{ 0, 0, 0 },
    hi: [3]f32 = .{ 1, 1, 1 },
    yaw: f32 = 0,
    pitch: f32 = 0,
    blink_at: f32 = 3,
    last_ms: u64 = 0,
    time: f32 = 0,
    fbos: [4]Fbo = [_]Fbo{.{}} ** 4,
};
var st: State = .{};

/// 使うモデルの道: 設定の character { model … } → ame-ctl character で選んだもの(状態ファイル)
fn modelPath(app: *App, buf: []u8) ?[]const u8 {
    const cfg = app.cfg.char_model.get();
    if (cfg.len > 0) return expandHome(cfg, buf);
    var pb: [512]u8 = undefined;
    const sp = lib.paths.stateFile(&pb, "character") orelse return null;
    const f = std.fs.cwd().openFile(sp, .{}) catch return null;
    defer f.close();
    const n = f.readAll(buf) catch return null;
    const line = std.mem.trim(u8, buf[0..n], " \t\r\n");
    if (line.len == 0) return null;
    return buf[0..line.len];
}

fn expandHome(p: []const u8, buf: []u8) ?[]const u8 {
    if (std.mem.startsWith(u8, p, "~/")) return std.fmt.bufPrint(buf, "{s}/{s}", .{ std.posix.getenv("HOME") orelse "", p[2..] }) catch null;
    return std.fmt.bufPrint(buf, "{s}", .{p}) catch null;
}

/// この出力でキャラクターを描くか(そのワークスペースを開いている)
pub fn visibleOn(app: *App, out: *const Output) bool {
    const ws = app.cfg.char_workspace;
    if (ws == 0) return false;
    if (ws == cfgmod.CHAR_ALL) {
        // どのワークスペースにもついてくる: フォーカスのある出力にだけ(画面が 2 つでも 1 人)
        const fo = app.focused_output orelse (if (app.outputs.items.len > 0) app.outputs.items[0] else return false);
        if (fo != out) return false;
    } else if (ws > 9 or out.focused_tags & (@as(u32, 1) << @intCast(ws - 1)) == 0) return false;
    var b: [512]u8 = undefined;
    return modelPath(app, &b) != null and st.state.load(.acquire) != .failed;
}

/// 出力のワークスペースが変わった(app.zig の tagsChanged): 粒子になってほどけ、新しい場所で集まって現れる。
/// 窓のあるワークスペースが変わっただけ(見ているワークスペースは同じ)では何もしない
pub fn tagsChanged(app: *App, out: *const Output) void {
    if (out.focused_tags == st.last_tags) return;
    const first = st.last_tags == 0;
    st.last_tags = out.focused_tags;
    if (first or !st.ready) return;
    if (!visibleOn(app, out)) return;
    if (app.cfg.char_workspace == cfgmod.CHAR_ALL) {
        // 見えたまま移る: いまの場所でほどける → 別の場所で集まる
        if (st.trans == .none) st.trans = .out;
    } else {
        // そのワークスペースに入った: 集まって現れる
        st.trans = .in;
        st.dissolve = 1;
    }
}

/// ame-ctl character <道> / off: 選んだモデルを覚えて、読み直す
pub fn choose(app: *App, path: ?[]const u8) bool {
    var pb: [512]u8 = undefined;
    const sp = lib.paths.stateFile(&pb, "character") orelse return false;
    if (path) |p| {
        var eb: [512]u8 = undefined;
        const full = expandHome(p, &eb) orelse return false;
        std.fs.cwd().access(full, .{}) catch return false;
        if (std.fs.path.dirname(sp)) |d| std.fs.cwd().makePath(d) catch {};
        const f = std.fs.cwd().createFile(sp, .{ .mode = 0o600 }) catch return false;
        defer f.close();
        f.writeAll(full) catch return false;
    } else std.fs.cwd().deleteFile(sp) catch {};
    unload(app);
    for (app.outputs.items) |o| if (o.wall) |w| w.characterChanged();
    return true;
}

// ---------------------------------------------------------------------------
// GL
// ---------------------------------------------------------------------------

const vs_src =
    \\#version 300 es
    \\layout(location = 0) in vec3 a_pos;
    \\layout(location = 1) in vec3 a_nrm;
    \\layout(location = 2) in vec2 a_uv;
    \\layout(location = 3) in vec4 a_bones;
    \\layout(location = 4) in vec4 a_w;
    \\layout(location = 5) in vec3 a_blink;
    \\layout(location = 6) in float a_edge;
    \\uniform highp sampler2D u_bones;
    \\uniform mat4 u_vp; uniform mat4 u_model;
    \\uniform float u_outline;
    \\uniform float u_blink;
    \\uniform float u_points;    // 1 = 粒子として描く
    \\uniform float u_dissolve;  // 0 = 体のまま … 1 = すべて粒子になって散った
    \\uniform float u_spread;    // 粒子の飛ぶ距離(モデルの単位)
    \\uniform float u_psize;     // 粒子の大きさ(画素)
    \\out vec3 v_n; out vec2 v_uv; out vec3 v_pos; out float v_fade;
    \\float h1(float n){ return fract(sin(n * 12.9898) * 43758.5453); }
    \\mat4 bone(float f){
    \\  int i = int(f) * 4;
    \\  return mat4(texelFetch(u_bones, ivec2(i & 255, i >> 8), 0), texelFetch(u_bones, ivec2((i + 1) & 255, (i + 1) >> 8), 0),
    \\              texelFetch(u_bones, ivec2((i + 2) & 255, (i + 2) >> 8), 0), texelFetch(u_bones, ivec2((i + 3) & 255, (i + 3) >> 8), 0));
    \\}
    \\void main(){
    \\  vec3 p = a_pos + a_blink * u_blink;
    \\  mat4 m = u_model * (bone(a_bones.x) * a_w.x + bone(a_bones.y) * a_w.y + bone(a_bones.z) * a_w.z + bone(a_bones.w) * a_w.w);
    \\  vec4 wp = m * vec4(p, 1.0);
    \\  vec3 n = normalize(mat3(m) * a_nrm);
    \\  if (u_outline > 0.0) wp.xyz += n * u_outline * a_edge;
    \\  v_fade = 1.0;
    \\  if (u_points > 0.5) {
    \\    // 頂点の 3 割ほどが粒子になる。いつ離れるか・どちらへ飛ぶかは頂点の番号から決める(CPU は何もしない)
    \\    float id = float(gl_VertexID);
    \\    if (h1(id * 0.37 + 1.0) > 0.3) { gl_Position = vec4(2.0, 2.0, 2.0, 1.0); gl_PointSize = 0.0; return; }
    \\    float start = h1(id + 7.0) * 0.55;
    \\    float k = clamp((u_dissolve - start) / 0.45, 0.0, 1.0);
    \\    vec3 dir = normalize(vec3(h1(id + 3.0) - 0.5, h1(id + 5.0) * 0.6 + 0.2, h1(id + 9.0) - 0.5));
    \\    wp.xyz += dir * u_spread * k * k + vec3(0.0, u_spread * 0.3 * k, 0.0);
    \\    v_fade = k > 0.0 ? (1.0 - k * k) : 0.0;
    \\    gl_PointSize = u_psize * (1.0 + k * 1.5);
    \\  }
    \\  v_n = n; v_uv = a_uv; v_pos = wp.xyz;
    \\  gl_Position = u_vp * wp;
    \\}
;

const fs_src =
    \\#version 300 es
    \\precision highp float;
    \\in vec3 v_n; in vec2 v_uv; in vec3 v_pos; in float v_fade;
    \\uniform sampler2D u_tex; uniform int u_has_tex;
    \\uniform vec4 u_diffuse; uniform vec3 u_ambient; uniform vec3 u_light; uniform vec3 u_eye;
    \\uniform float u_outline; uniform vec4 u_edge;
    \\uniform float u_points; uniform float u_dissolve; uniform float u_cell;
    \\out vec4 o;
    \\float h3(vec3 p){ return fract(sin(dot(p, vec3(127.1, 311.7, 74.7))) * 43758.5453); }
    \\void main(){
    \\  vec4 t = u_has_tex == 1 ? texture(u_tex, v_uv) : vec4(1.0);
    \\  if (u_points > 0.5) {                            // 粒子: 丸く、テクスチャの色で光る
    \\    vec2 pc = gl_PointCoord - 0.5;
    \\    float r = dot(pc, pc);
    \\    if (r > 0.25 || v_fade <= 0.0) discard;
    \\    float a = v_fade * (1.0 - r * 4.0) * max(t.a, 0.5);
    \\    vec3 col = mix(t.rgb, vec3(0.85, 0.95, 1.0), 0.35) * 1.25;
    \\    o = vec4(col * a, a);
    \\    return;
    \\  }
    \\  // 体が粒子にほどける: 小さな立方体ごとのノイズで削っていき、削れる境目をうっすら光らせる
    \\  float nz = h3(floor(v_pos / u_cell));
    \\  if (u_dissolve > 0.0 && nz < u_dissolve) discard;
    \\  float glow = u_dissolve > 0.0 ? 1.0 - smoothstep(0.0, 0.08, nz - u_dissolve) : 0.0;
    \\  if (u_outline > 0.0) { o = vec4(u_edge.rgb * u_edge.a, u_edge.a); return; }
    \\  float a = t.a * u_diffuse.a;
    \\  if (a < 0.01) discard;
    \\  vec3 n = normalize(v_n);
    \\  vec3 V = normalize(u_eye - v_pos);
    \\  if (dot(n, V) < 0.0) n = -n;                       // 両面の材質の裏側
    \\  float l = dot(n, normalize(u_light));
    \\  float toon = mix(0.74, 1.0, smoothstep(-0.05, 0.12, l));   // 2 段のトゥーン
    \\  vec3 base = clamp(u_ambient + u_diffuse.rgb * 0.6, 0.0, 1.0) * t.rgb;
    \\  vec3 col = base * toon;
    \\  float rim = pow(1.0 - max(dot(n, V), 0.0), 3.0);   // 縁の柔らかい光
    \\  col += vec3(0.85, 0.92, 1.0) * rim * 0.16;
    \\  col += vec3(0.7, 0.9, 1.0) * glow * 0.8;
    \\  o = vec4(col * a, a);
    \\}
;

const comp_vs =
    \\#version 300 es
    \\uniform vec4 u_rect;
    \\out vec2 v_uv;
    \\void main(){
    \\  vec2 p = vec2(float(gl_VertexID & 1), float((gl_VertexID >> 1) & 1));
    \\  v_uv = p;
    \\  gl_Position = vec4(mix(u_rect.xy, u_rect.zw, p), 0.0, 1.0);
    \\}
;
const comp_fs =
    \\#version 300 es
    \\precision mediump float;
    \\in vec2 v_uv; uniform sampler2D u_tex; out vec4 o;
    \\void main(){ o = texture(u_tex, v_uv); }
;

fn upload() bool {
    const l = st.loaded orelse return false;
    const m = &l.model;
    st.prog = gfx.program(vs_src, fs_src) catch return false;
    st.comp = gfx.program(comp_vs, comp_fs) catch return false;
    c.glGenVertexArrays(1, &st.vao);
    c.glBindVertexArray(st.vao);
    c.glGenBuffers(7, &st.vbos);
    const nv = m.pos.len;
    // まばたきの差分(頂点ごと)
    const blink = ca.alloc([3]f32, nv) catch return false;
    defer ca.free(blink);
    @memset(blink, .{ 0, 0, 0 });
    const bm = m.findMorph("まばたき") orelse m.findMorph("blink") orelse m.findMorph("Blink");
    if (bm) |i| {
        for (m.morphs[i].offsets) |o| blink[o.index] = o.d;
        st.has_blink = m.morphs[i].offsets.len > 0;
    }
    const attrs = [_]struct { data: []const u8, size: c_int, kind: c.GLenum }{
        .{ .data = std.mem.sliceAsBytes(m.pos), .size = 3, .kind = c.GL_FLOAT },
        .{ .data = std.mem.sliceAsBytes(m.normal), .size = 3, .kind = c.GL_FLOAT },
        .{ .data = std.mem.sliceAsBytes(m.uv), .size = 2, .kind = c.GL_FLOAT },
        .{ .data = std.mem.sliceAsBytes(m.bones), .size = 4, .kind = c.GL_UNSIGNED_SHORT },
        .{ .data = std.mem.sliceAsBytes(m.weights), .size = 4, .kind = c.GL_FLOAT },
        .{ .data = std.mem.sliceAsBytes(blink), .size = 3, .kind = c.GL_FLOAT },
        .{ .data = std.mem.sliceAsBytes(m.edge), .size = 1, .kind = c.GL_FLOAT },
    };
    for (attrs, 0..) |at, i| {
        c.glBindBuffer(c.GL_ARRAY_BUFFER, st.vbos[i]);
        c.glBufferData(c.GL_ARRAY_BUFFER, @intCast(at.data.len), at.data.ptr, c.GL_STATIC_DRAW);
        c.glEnableVertexAttribArray(@intCast(i));
        c.glVertexAttribPointer(@intCast(i), at.size, at.kind, c.GL_FALSE, 0, null);
    }
    c.glGenBuffers(1, &st.ebo);
    c.glBindBuffer(c.GL_ELEMENT_ARRAY_BUFFER, st.ebo);
    c.glBufferData(c.GL_ELEMENT_ARRAY_BUFFER, @intCast(m.indices.len * 4), m.indices.ptr, c.GL_STATIC_DRAW);
    c.glBindVertexArray(0);

    // テクスチャ(UV が 0〜1 をはみ出すモデルがあるので繰り返し)
    st.textures = ca.alloc(c.GLuint, l.images.len) catch return false;
    for (l.images, st.textures) |*img, *t| {
        t.* = 0;
        const px = img.px orelse continue;
        c.glGenTextures(1, t);
        c.glBindTexture(c.GL_TEXTURE_2D, t.*);
        c.glPixelStorei(c.GL_UNPACK_ALIGNMENT, 1);
        c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA8, img.w, img.h, 0, c.GL_RGBA, c.GL_UNSIGNED_BYTE, px);
        c.glGenerateMipmap(c.GL_TEXTURE_2D);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR_MIPMAP_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_REPEAT);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_REPEAT);
        c.stbi_image_free(px);
        img.px = null;
    }

    // ボーンの行列のテクスチャ
    const nb = @max(m.bone_list.len, 1);
    st.bone_rows = @intCast((nb * 4 + BONE_TEX_W - 1) / BONE_TEX_W);
    st.global = ca.alloc(Mat, nb) catch return false;
    st.done = ca.alloc(bool, nb) catch return false;
    st.skin = ca.alloc(f32, @as(usize, @intCast(st.bone_rows)) * BONE_TEX_W * 4) catch return false;
    @memset(st.skin, 0);
    c.glGenTextures(1, &st.bone_tex);
    c.glBindTexture(c.GL_TEXTURE_2D, st.bone_tex);
    c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA32F, BONE_TEX_W, st.bone_rows, 0, c.GL_RGBA, c.GL_FLOAT, null);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_NEAREST);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_NEAREST);

    st.b_center = m.findBone("センター");
    st.b_upper = m.findBone("上半身");
    st.b_upper2 = m.findBone("上半身2");
    st.b_neck = m.findBone("首");
    st.b_head = m.findBone("頭");
    st.b_arms = .{ m.findBone("左腕"), m.findBone("右腕") };
    st.b_elbows = .{ m.findBone("左ひじ"), m.findBone("右ひじ") };
    st.b_legs = .{ m.findBone("左足"), m.findBone("右足") };
    st.b_knees = .{ m.findBone("左ひざ"), m.findBone("右ひざ") };
    // 大きさ(見えない材質の頂点も含めた外枠。カメラの距離と、描く矩形を決める)
    st.lo = .{ 1e9, 1e9, 1e9 };
    st.hi = .{ -1e9, -1e9, -1e9 };
    for (m.pos) |p| for (0..3) |k| {
        st.lo[k] = @min(st.lo[k], p[k]);
        st.hi[k] = @max(st.hi[k], p[k]);
    };
    log.info("{s}: 頂点 {d}・材質 {d}・ボーン {d}・まばたき {s}", .{ m.name, nv, m.materials.len, m.bone_list.len, if (st.has_blink) "あり" else "なし" });
    st.ready = true;
    return true;
}

fn unload(app: *App) void {
    _ = app;
    if (st.thread) |t| {
        t.join();
        st.thread = null;
    }
    if (st.ready) {
        c.glDeleteVertexArrays(1, &st.vao);
        c.glDeleteBuffers(7, &st.vbos);
        c.glDeleteBuffers(1, &st.ebo);
        for (st.textures) |t| if (t != 0) c.glDeleteTextures(1, &t);
        c.glDeleteTextures(1, &st.bone_tex);
        c.glDeleteProgram(st.prog);
        c.glDeleteProgram(st.comp);
        ca.free(st.textures);
        ca.free(st.global);
        ca.free(st.done);
        ca.free(st.skin);
    }
    if (st.loaded) |l| {
        for (l.images) |img| if (img.px) |px| c.stbi_image_free(px);
        ca.free(l.images);
        l.model.deinit();
        ca.destroy(l);
    }
    for (&st.fbos) |*f| freeFbo(f);
    // アプリと「今のワークスペース」は残す(消すと、次にワークスペースを移ったときの粒子が出ない)
    const keep_app = st.app;
    const keep_tags = st.last_tags;
    st = .{};
    st.app = keep_app;
    st.last_tags = keep_tags;
}

fn freeFbo(f: *Fbo) void {
    if (f.fbo != 0) {
        c.glDeleteFramebuffers(1, &f.ms_fbo);
        c.glDeleteRenderbuffers(1, &f.ms_color);
        c.glDeleteRenderbuffers(1, &f.ms_depth);
        c.glDeleteFramebuffers(1, &f.fbo);
        c.glDeleteTextures(1, &f.tex);
    }
    f.* = .{};
}

fn fboFor(out: *Output, w: c_int, h: c_int) ?*Fbo {
    var slot: ?*Fbo = null;
    for (&st.fbos) |*f| if (f.out == out) {
        slot = f;
    };
    if (slot == null) for (&st.fbos) |*f| if (f.out == null) {
        slot = f;
        break;
    };
    const f = slot orelse return null;
    if (f.out == out and f.w == w and f.h == h) return f;
    freeFbo(f);
    f.out = out;
    f.w = w;
    f.h = h;
    c.glGenFramebuffers(1, &f.ms_fbo);
    c.glGenRenderbuffers(1, &f.ms_color);
    c.glGenRenderbuffers(1, &f.ms_depth);
    c.glBindRenderbuffer(c.GL_RENDERBUFFER, f.ms_color);
    c.glRenderbufferStorageMultisample(c.GL_RENDERBUFFER, 4, c.GL_RGBA8, w, h);
    c.glBindRenderbuffer(c.GL_RENDERBUFFER, f.ms_depth);
    c.glRenderbufferStorageMultisample(c.GL_RENDERBUFFER, 4, c.GL_DEPTH_COMPONENT24, w, h);
    c.glBindFramebuffer(c.GL_FRAMEBUFFER, f.ms_fbo);
    c.glFramebufferRenderbuffer(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_RENDERBUFFER, f.ms_color);
    c.glFramebufferRenderbuffer(c.GL_FRAMEBUFFER, c.GL_DEPTH_ATTACHMENT, c.GL_RENDERBUFFER, f.ms_depth);
    c.glGenTextures(1, &f.tex);
    c.glBindTexture(c.GL_TEXTURE_2D, f.tex);
    c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA8, w, h, 0, c.GL_RGBA, c.GL_UNSIGNED_BYTE, null);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
    c.glGenFramebuffers(1, &f.fbo);
    c.glBindFramebuffer(c.GL_FRAMEBUFFER, f.fbo);
    c.glFramebufferTexture2D(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_TEXTURE_2D, f.tex, 0);
    c.glBindFramebuffer(c.GL_FRAMEBUFFER, 0);
    return f;
}

/// ワークスペースを離れた出力: フレームバッファを返す(MSAA は大きい)
pub fn release(out: *Output) void {
    for (&st.fbos) |*f| if (f.out == out) freeFbo(f);
}

pub fn outputRemoved(out: *Output) void {
    release(out);
}

// ---------------------------------------------------------------------------
// 姿勢(待機の動き)
// ---------------------------------------------------------------------------

fn localRot(i: usize, t: f32) Mat {
    const two_pi = std.math.tau;
    // 歩き(st.stride: 0 = 立ち止まっている … 1 = 歩いている)。左右の足は逆の位相
    const w = st.stride;
    const s = @sin(st.phase);
    if (st.b_upper == i) return rot(@sin(t * two_pi / 4.2) * 0.022 + w * 0.06, @sin(st.phase) * w * 0.06, @sin(t * two_pi / 7.5) * 0.018 * (1 - w));
    if (st.b_upper2 == i) return rot(@sin(t * two_pi / 4.2 - 0.6) * 0.014, 0, 0);
    if (st.b_neck == i) return rot(st.pitch * 0.4, st.yaw * 0.4, 0);
    if (st.b_head == i) return rot(st.pitch * 0.6, st.yaw * 0.6, @sin(t * two_pi / 9.0) * 0.03);
    // 腕を下ろす(T ポーズ・A ポーズのまま立たせない)。左右はボーンが体のどちら側にあるかで決める(Z 回りで +X 側は上がる)。
    // 歩くときは足と逆に振る
    for (st.b_arms) |b| if (b == i) return rot(armSide(i) * s * w * 0.35, armSide(i) * 0.22, -armSide(i) * (0.85 + @sin(t * two_pi / 4.2) * 0.015));
    for (st.b_elbows) |b| if (b == i) return rot(-w * 0.15, armSide(i) * 0.15, -armSide(i) * 0.1);
    // 足: X 回りで + は前へ。ひざは後ろへ曲げる(足を前へ振る途中で深く)
    for (st.b_legs) |b| if (b == i) return rot(-armSide(i) * s * w * 0.42, 0, 0);
    for (st.b_knees) |b| if (b == i) return rot(-(0.08 + @max(0, @sin(st.phase * armSide(i) + 2.0)) * 0.75) * w, 0, 0);
    return ident();
}

/// そのボーンが体の左右どちらにあるか(X の符号)
fn armSide(i: usize) f32 {
    const l = st.loaded orelse return 1;
    return if (l.model.bone_list[i].pos[0] >= 0) 1 else -1;
}

fn boneGlobal(m: *const pmx.Model, i: usize, t: f32) Mat {
    if (st.done[i]) return st.global[i];
    const b = m.bone_list[i];
    var bob: f32 = 0;
    if (st.b_center == i) bob = @sin(t * std.math.tau / 4.2) * 0.04 * (1 - st.stride) + @abs(@sin(st.phase)) * (st.hi[1] - st.lo[1]) * 0.012 * st.stride;
    const parent: ?usize = if (b.parent >= 0 and @as(usize, @intCast(b.parent)) < m.bone_list.len and @as(usize, @intCast(b.parent)) != i) @intCast(b.parent) else null;
    // 親を先に(順番が逆でも、輪になっていても止まるように、先に印を付ける)
    st.done[i] = true;
    st.global[i] = ident();
    const g = if (parent) |p| blk: {
        const pb = m.bone_list[p].pos;
        break :blk mul(boneGlobal(m, p, t), translate(b.pos[0] - pb[0], b.pos[1] - pb[1] + bob, b.pos[2] - pb[2]));
    } else translate(b.pos[0], b.pos[1] + bob, b.pos[2]);
    st.global[i] = mul(g, localRot(i, t));
    return st.global[i];
}

fn pose(m: *const pmx.Model, t: f32) void {
    @memset(st.done, false);
    for (m.bone_list, 0..) |b, i| {
        const sk = mul(boneGlobal(m, i, t), translate(-b.pos[0], -b.pos[1], -b.pos[2]));
        @memcpy(st.skin[i * 16 ..][0..16], &sk);
    }
    if (m.bone_list.len == 0) @memcpy(st.skin[0..16], &ident());
    c.glBindTexture(c.GL_TEXTURE_2D, st.bone_tex);
    c.glTexSubImage2D(c.GL_TEXTURE_2D, 0, 0, 0, BONE_TEX_W, st.bone_rows, c.GL_RGBA, c.GL_FLOAT, st.skin.ptr);
}

fn blinkWeight(t: f32) f32 {
    if (!st.has_blink) return 0;
    if (t < st.blink_at) return 0;
    const d = t - st.blink_at;
    if (d < 0.07) return d / 0.07;
    if (d < 0.19) return 1 - (d - 0.07) / 0.12;
    // 次のまばたき(2.5〜6 秒後。ときどき 2 回続ける)
    var rng = std.Random.DefaultPrng.init(@intFromFloat(t * 1000));
    const r = rng.random();
    st.blink_at = t + if (r.float(f32) < 0.15) 0.25 else 2.5 + r.float(f32) * 3.5;
    return 0;
}

// ---------------------------------------------------------------------------
// 描く(壁紙のサーフェスの描画の中から。壁紙はもう描いてある)
// ---------------------------------------------------------------------------

/// pw, ph: サーフェスの画素の大きさ。ptr: カーソル(出力の中の論理座標。無ければ null)。描けたら true
pub fn draw(app: *App, out: *Output, pw: c_int, ph: c_int, ptr: ?[2]f32) bool {
    st.app = app;
    var pb: [512]u8 = undefined;
    const path = modelPath(app, &pb) orelse return false;
    switch (st.state.load(.acquire)) {
        .none => {
            st.path_len = @min(path.len, st.path.len);
            @memcpy(st.path[0..st.path_len], path[0..st.path_len]);
            const owned = ca.dupe(u8, path) catch return false;
            st.state.store(.loading, .release);
            st.thread = std.Thread.spawn(.{}, loadThread, .{owned}) catch {
                ca.free(owned);
                st.state.store(.failed, .release);
                return false;
            };
            return true; // 読み終わるまで描き続けて待つ
        },
        .loading => return true,
        .failed => return false,
        .loaded => {},
    }
    if (!st.ready) {
        if (st.thread) |t| {
            t.join();
            st.thread = null;
        }
        if (!upload()) {
            st.state.store(.failed, .release);
            return false;
        }
    }
    const l = st.loaded orelse return false;
    const m = &l.model;

    // 時間とまばたき・視線
    // 今のワークスペースを覚える(起動したときのワークスペースは tagsChanged が呼ばれないので、ここで)
    if (st.last_tags == 0) st.last_tags = out.focused_tags;
    const now = loop.nowMs();
    const dt: f32 = if (st.last_ms == 0) 0 else @min(@as(f32, @floatFromInt(now - st.last_ms)) / 1000.0, 0.1);
    st.last_ms = now;
    st.time += dt;
    const t = st.time;

    // カメラ: 大きさ 1 で全身が画面の高さの 9 割。足はいつも画面の下の方に置く(小さくしても浮かない)
    const H = @max(st.hi[1] - st.lo[1], 0.1);
    const cy = st.lo[1] + H * 0.5;
    const fov: f32 = std.math.degreesToRadians(28);
    const dist = H * 0.55 / @tan(fov / 2) / @max(app.cfg.char_scale, 0.1);
    const eye = [3]f32{ 0, cy, st.lo[2] - dist };
    const aspect = @as(f32, @floatFromInt(pw)) / @as(f32, @floatFromInt(@max(ph, 1)));
    // MMD は左手系。右手系のカメラで写すと左右が逆になるので、X を反転して見た目を合わせる
    const view = mul(scale3(-1, 1, 1), lookAt(eye, .{ 0, cy, 0 }, .{ 0, 1, 0 }));
    const side: f32 = switch (app.cfg.char_side) {
        .left => -0.55,
        .center => 0,
        .right => 0.55,
    };
    const persp = perspective(fov, aspect, dist * 0.1, dist * 4);
    const foot = xform(mul(persp, view), .{ 0, st.lo[1], 0 });
    const lift = -0.93 - foot[1] / foot[3];
    const vp_full = mul(mul(translate(side, lift, 0), persp), view);
    // 画面の横幅の半分(モデルの単位)。歩ける範囲は画面の端から少し内側まで(画面の x = x / hw + side)
    const hw = dist * @tan(fov / 2) * aspect;
    const xmin = (-0.75 - side) * hw;
    const xmax = (0.75 - side) * hw;
    const r = st.rng.random();
    if (!st.placed) {
        st.placed = true;
        st.walk_x = 0;
        st.target_x = 0;
        st.idle_until = t + 3 + r.float(f32) * 4;
    }

    // ワークスペースを移る: ほどける(0.55 秒)→ 別の場所へ → 集まる(0.75 秒)
    switch (st.trans) {
        .out => {
            st.dissolve = @min(1, st.dissolve + dt / 0.55);
            if (st.dissolve >= 1) {
                st.trans = .in;
                st.walk_x = xmin + r.float(f32) * (xmax - xmin);
                st.target_x = st.walk_x;
                st.walking = false;
                st.facing = 0;
                st.stride = 0;
                st.idle_until = t + 2 + r.float(f32) * 4;
            }
        },
        .in => {
            st.dissolve = @max(0, st.dissolve - dt / 0.75);
            if (st.dissolve <= 0) st.trans = .none;
        },
        .none => {},
    }

    // 歩き回る(ほどけている間は止まる)
    if (app.cfg.char_walk and st.trans == .none) {
        if (!st.walking and t > st.idle_until) {
            // 画面の横幅の 2 割以上離れた所へ
            var tx = xmin + r.float(f32) * (xmax - xmin);
            if (@abs(tx - st.walk_x) < (xmax - xmin) * 0.2) tx = if (st.walk_x > (xmin + xmax) / 2) xmin + (xmax - xmin) * 0.15 else xmax - (xmax - xmin) * 0.15;
            st.target_x = tx;
            st.walking = true;
        }
    }
    if (st.walking) {
        const dx = st.target_x - st.walk_x;
        const dir: f32 = if (dx >= 0) 1 else -1;
        // 歩く向きへ体を回してから歩き出す(Y 回りで + は -X を向く)
        const want = -dir * 1.2;
        st.facing += (want - st.facing) * (1 - @exp(-dt * 5));
        const ready = @abs(want - st.facing) < 0.35;
        st.stride += ((if (ready) @as(f32, 1) else 0) - st.stride) * (1 - @exp(-dt * 5));
        const speed = H * 0.12 * st.stride;
        st.walk_x += dir * @min(speed * dt, @abs(dx));
        // 歩いた距離で足を動かす(足が滑って見えないように。一歩 = 体の高さの 0.32 倍)
        st.phase += speed * dt / (H * 0.32) * std.math.pi;
        if (@abs(st.target_x - st.walk_x) < 0.001) {
            st.walking = false;
            st.idle_until = t + 5 + r.float(f32) * 8;
        }
    } else {
        st.facing += (0 - st.facing) * (1 - @exp(-dt * 3));
        st.stride += (0 - st.stride) * (1 - @exp(-dt * 6));
    }
    const model = mul(translate(st.walk_x, 0, 0), rot(0, st.facing, 0));
    const mvp_full = mul(vp_full, model);

    // 視線: カーソルの方(頭の画面上の位置との差)。無ければゆっくり見回す。歩いている間は前を見る
    var tyaw: f32 = @sin(t * 0.21) * 0.12;
    var tpitch: f32 = @sin(t * 0.13) * 0.04;
    if (ptr) |p| if (app.cfg.char_look and st.stride < 0.3) {
        const head = if (st.b_head) |hb| m.bone_list[hb].pos else [3]f32{ 0, st.lo[1] + H * 0.9, 0 };
        const hp = xform(mvp_full, head);
        const hx = (hp[0] / hp[3] * 0.5 + 0.5) * @as(f32, @floatFromInt(pw));
        const hy = (0.5 - hp[1] / hp[3] * 0.5) * @as(f32, @floatFromInt(ph));
        const sc: f32 = @floatFromInt(@max(out.scale, 1));
        const ddx = (p[0] * sc - hx) / @as(f32, @floatFromInt(pw));
        const ddy = (p[1] * sc - hy) / @as(f32, @floatFromInt(ph));
        tyaw = std.math.clamp(-ddx * 1.4, -0.6, 0.6);
        tpitch = std.math.clamp(ddy * 0.9, -0.3, 0.35);
    };
    if (st.stride >= 0.3) {
        tyaw = 0;
        tpitch = 0.05;
    }
    const k = 1 - @exp(-dt * 4);
    st.yaw += (tyaw - st.yaw) * k;
    st.pitch += (tpitch - st.pitch) * k;

    // 描く矩形(外枠の 8 隅を写した範囲 + 余白。粒子が飛ぶ間は広く)。この範囲だけのフレームバッファに描く
    var x0: f32 = 1;
    var y0: f32 = 1;
    var x1: f32 = -1;
    var y1: f32 = -1;
    for (0..8) |ci| {
        const cpt = [3]f32{ if (ci & 1 != 0) st.hi[0] else st.lo[0], if (ci & 2 != 0) st.hi[1] else st.lo[1], if (ci & 4 != 0) st.hi[2] else st.lo[2] };
        const q = xform(mvp_full, cpt);
        if (q[3] <= 0.001) continue;
        x0 = @min(x0, q[0] / q[3]);
        x1 = @max(x1, q[0] / q[3]);
        y0 = @min(y0, q[1] / q[3]);
        y1 = @max(y1, q[1] / q[3]);
    }
    const spread: f32 = if (st.trans != .none) 0.45 else 0;
    const mx = (x1 - x0) * (0.08 + spread);
    const my = (y1 - y0) * (0.04 + spread * 0.5);
    x0 = std.math.clamp(x0 - mx, -1, 1);
    x1 = std.math.clamp(x1 + mx, -1, 1);
    y0 = std.math.clamp(y0 - my, -1, 1);
    y1 = std.math.clamp(y1 + my, -1, 1);
    if (x1 - x0 < 0.01 or y1 - y0 < 0.01) return true;
    const fw: c_int = @intFromFloat(@ceil((x1 - x0) / 2 * @as(f32, @floatFromInt(pw))));
    const fh: c_int = @intFromFloat(@ceil((y1 - y0) / 2 * @as(f32, @floatFromInt(ph))));
    const sub = mul(scale3(2 / (x1 - x0), 2 / (y1 - y0), 1), translate(-(x0 + x1) / 2, -(y0 + y1) / 2, 0));
    const vp = mul(sub, vp_full);
    const f = fboFor(out, fw, fh) orelse return false;

    pose(m, t);
    const bw = blinkWeight(t);

    // ---- 描く ----
    c.glBindFramebuffer(c.GL_FRAMEBUFFER, f.ms_fbo);
    c.glViewport(0, 0, fw, fh);
    c.glClearColor(0, 0, 0, 0);
    c.glClearDepthf(1);
    c.glClear(c.GL_COLOR_BUFFER_BIT | c.GL_DEPTH_BUFFER_BIT);
    c.glEnable(c.GL_DEPTH_TEST);
    c.glDepthFunc(c.GL_LEQUAL);
    c.glEnable(c.GL_BLEND);
    c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);
    c.glUseProgram(st.prog);
    const P = st.prog;
    c.glUniformMatrix4fv(c.glGetUniformLocation(P, "u_vp"), 1, c.GL_FALSE, &vp);
    c.glUniformMatrix4fv(c.glGetUniformLocation(P, "u_model"), 1, c.GL_FALSE, &model);
    c.glUniform1f(c.glGetUniformLocation(P, "u_blink"), bw);
    c.glUniform3f(c.glGetUniformLocation(P, "u_light"), -0.35, 0.75, -0.6);
    c.glUniform3f(c.glGetUniformLocation(P, "u_eye"), eye[0], eye[1], eye[2]);
    c.glUniform1i(c.glGetUniformLocation(P, "u_bones"), 1);
    c.glUniform1i(c.glGetUniformLocation(P, "u_tex"), 0);
    c.glUniform1f(c.glGetUniformLocation(P, "u_dissolve"), st.dissolve);
    c.glUniform1f(c.glGetUniformLocation(P, "u_cell"), H / 90);
    c.glUniform1f(c.glGetUniformLocation(P, "u_spread"), H * 0.45);
    c.glUniform1f(c.glGetUniformLocation(P, "u_psize"), @max(1.5, @as(f32, @floatFromInt(fh)) / 420));
    c.glActiveTexture(c.GL_TEXTURE1);
    c.glBindTexture(c.GL_TEXTURE_2D, st.bone_tex);
    c.glActiveTexture(c.GL_TEXTURE0);
    c.glBindVertexArray(st.vao);
    const u_outline = c.glGetUniformLocation(P, "u_outline");
    const u_points = c.glGetUniformLocation(P, "u_points");
    const u_has_tex = c.glGetUniformLocation(P, "u_has_tex");
    const u_diffuse = c.glGetUniformLocation(P, "u_diffuse");
    const u_ambient = c.glGetUniformLocation(P, "u_ambient");
    const u_edge = c.glGetUniformLocation(P, "u_edge");
    // 1 回目: 本体(両面)。2 回目: 輪郭線(膨らませた裏面だけ。X を反転しているので表裏の向きも逆)。
    // 3 回目: ほどけている間だけ、粒子(深さは見ずに上に重ねる)
    const passes: usize = if (st.dissolve > 0) 3 else 2;
    for (0..passes) |pass| {
        if (pass == 1) {
            c.glEnable(c.GL_CULL_FACE);
            c.glFrontFace(c.GL_CCW);
            c.glCullFace(c.GL_BACK);
        }
        if (pass == 2) {
            c.glDisable(c.GL_CULL_FACE);
            c.glDisable(c.GL_DEPTH_TEST);
        }
        c.glUniform1f(u_points, if (pass == 2) 1 else 0);
        var off: usize = 0;
        for (m.materials) |mt| {
            const cnt = mt.index_count;
            defer off += cnt;
            if (cnt == 0 or mt.diffuse[3] <= 0.001 or off + cnt > m.indices.len) continue;
            if (pass == 1 and (mt.flags & 0x10 == 0 or mt.edge_size <= 0 or mt.edge_color[3] <= 0)) continue;
            c.glUniform1f(u_outline, if (pass == 1) mt.edge_size * 0.012 else 0);
            c.glUniform4f(u_edge, mt.edge_color[0], mt.edge_color[1], mt.edge_color[2], mt.edge_color[3]);
            c.glUniform4f(u_diffuse, mt.diffuse[0], mt.diffuse[1], mt.diffuse[2], mt.diffuse[3]);
            c.glUniform3f(u_ambient, mt.ambient[0], mt.ambient[1], mt.ambient[2]);
            const tex: c.GLuint = if (mt.texture >= 0 and @as(usize, @intCast(mt.texture)) < st.textures.len) st.textures[@intCast(mt.texture)] else 0;
            c.glUniform1i(u_has_tex, if (tex != 0) 1 else 0);
            c.glBindTexture(c.GL_TEXTURE_2D, tex);
            c.glDrawElements(if (pass == 2) c.GL_POINTS else c.GL_TRIANGLES, @intCast(cnt), c.GL_UNSIGNED_INT, @ptrFromInt(off * 4));
        }
    }
    c.glDisable(c.GL_CULL_FACE);
    c.glDisable(c.GL_DEPTH_TEST);
    c.glBindVertexArray(0);

    // MSAA を解いて、壁紙の上に重ねる
    c.glBindFramebuffer(c.GL_READ_FRAMEBUFFER, f.ms_fbo);
    c.glBindFramebuffer(c.GL_DRAW_FRAMEBUFFER, f.fbo);
    c.glBlitFramebuffer(0, 0, fw, fh, 0, 0, fw, fh, c.GL_COLOR_BUFFER_BIT, c.GL_NEAREST);
    c.glBindFramebuffer(c.GL_FRAMEBUFFER, 0);
    c.glViewport(0, 0, pw, ph);
    c.glUseProgram(st.comp);
    c.glUniform4f(c.glGetUniformLocation(st.comp, "u_rect"), x0, y0, x1, y1);
    c.glUniform1i(c.glGetUniformLocation(st.comp, "u_tex"), 0);
    c.glBindTexture(c.GL_TEXTURE_2D, f.tex);
    c.glBindVertexArray(app.gpu.empty_vao);
    c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);
    c.glBindVertexArray(0);
    return true;
}
