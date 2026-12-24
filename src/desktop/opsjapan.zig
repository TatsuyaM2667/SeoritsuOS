// オペレーションスペースの「日本」: 日本列島の立体の地形(黒と橙の夜景)の上を、カメラが順に巡る 3D 地図。
// 地形と境界は ame-nippon が用意したファイルを読む(この画面の間だけ動かす)。計算は lib/nippon.zig。
// 地形はタイルごとに 1 枚の標高のテクスチャで、頂点シェーダが格子を持ち上げる(遠いタイルほど粗い格子)。
// 触るとその視点のまま止まり、15 秒触らないとまた巡る。
const std = @import("std");
const c = @import("../c.zig");
const gfx = @import("../gfx/gfx.zig");
const Color = @import("../gfx/anim.zig").Color;
const sys = @import("../platform/sys.zig");
const np = @import("ame_lib").nippon;
const App = @import("../core/app.zig").App;
const surface = @import("../core/surface.zig");
const city = @import("opscity.zig");

pub var on: bool = false;

const ca = std.heap.c_allocator;
const RED = Color.hex(0xff3b28);
const INK = Color.hex(0xf7efe8);
const DIM = Color.hex(0xa08b80);
const AMBER = Color.hex(0xffb340);
const ORANGE = Color.hex(0xff6a1f);
const SKY = Color.hex(0x050304);
const SPAN: f32 = @floatCast(np.SPAN);

pub fn setOn(app: *App, v: bool) void {
    if (v == on) return;
    on = v;
    if (v) {
        city.loadCities();
        cam = overview;
        dist_target = cam.dist;
        fly = .{};
        stop_i = 0;
        user_t = -100;
        note_len = 0;
        load_i = 0;
        fd = sys.spawnReader(&.{"ame-nippon"}, &pid) orelse -1;
        if (fd < 0) return;
        app.loop.add(fd, c.EPOLLIN | c.EPOLLHUP, app, onRead) catch {
            _ = c.close(fd);
            fd = -1;
        };
    } else {
        stopReader(app);
        freeAll();
    }
}

// ---------------------------------------------------------------------------
// ame-nippon の行を受け取る
// ---------------------------------------------------------------------------

var fd: c_int = -1;
var pid: c_int = 0;
var buf: [8192]u8 = undefined;
var blen: usize = 0;
/// 地形を取っている間の進み(取り終わったら 0)
var load_i: u32 = 0;
var load_n: u32 = 1;
var note: [64]u8 = undefined;
var note_len: usize = 0;

fn stopReader(app: *App) void {
    if (fd >= 0) {
        app.loop.remove(fd);
        _ = c.close(fd);
        fd = -1;
    }
    if (pid > 0) _ = c.kill(pid, c.SIGTERM);
    pid = 0;
    blen = 0;
}

fn onRead(ctx: *anyopaque, f: c_int, _: u32) void {
    const app: *App = @ptrCast(@alignCast(ctx));
    const n = c.read(f, buf[blen..].ptr, buf.len - blen);
    if (n <= 0) {
        if (n < 0 and std.c._errno().* == @intFromEnum(std.posix.E.AGAIN)) return;
        return stopReader(app);
    }
    blen += @intCast(n);
    while (std.mem.indexOfScalar(u8, buf[0..blen], '\n')) |e| {
        handle(buf[0..e]);
        std.mem.copyForwards(u8, buf[0 .. blen - e - 1], buf[e + 1 .. blen]);
        blen -= e + 1;
    }
    if (blen == buf.len) blen = 0;
}

fn handle(line: []const u8) void {
    const Line = struct { k: []const u8, path: []const u8 = "", i: u32 = 0, n: u32 = 1, s: []const u8 = "" };
    const p = std.json.parseFromSlice(Line, ca, line, .{ .ignore_unknown_fields = true }) catch return;
    defer p.deinit();
    const v = p.value;
    if (std.mem.eql(u8, v.k, "dem")) {
        load_i = 0;
        note_len = 0;
        const path = ca.dupe(u8, v.path) catch return;
        const th = std.Thread.spawn(.{}, readDem, .{ path, gen }) catch return ca.free(path);
        th.detach();
    } else if (std.mem.eql(u8, v.k, "geo")) {
        const b = std.fs.cwd().readFileAlloc(ca, v.path, 32 << 20) catch return;
        if (np.readGeo(b)) |_| {
            if (geo) |o| ca.free(o);
            geo = b;
            geo_new = true;
        } else ca.free(b);
    } else if (std.mem.eql(u8, v.k, "load")) {
        load_i = @max(load_i, v.i);
        load_n = @max(v.n, 1);
    } else if (std.mem.eql(u8, v.k, "err")) {
        note_len = (std.fmt.bufPrint(&note, "地形を取れません({s})。1 分後にやり直します", .{v.s[0..@min(v.s.len, 20)]}) catch "").len;
    }
}

// ---------------------------------------------------------------------------
// 地形のデータ
// ---------------------------------------------------------------------------

/// 読み終えたファイル(別の糸から)。gen は、画面を閉じた後に届いたものを捨てるため
var ready = std.atomic.Value(?*Loaded).init(null);
var gen: u32 = 0;
const Loaded = struct { b: []u8, gen: u32 };

fn readDem(path: []const u8, g: u32) void {
    defer ca.free(path);
    const b = std.fs.cwd().readFileAlloc(ca, path, np.demBytes(np.NX * np.NY)) catch return;
    const l = ca.create(Loaded) catch return ca.free(b);
    l.* = .{ .b = b, .gen = g };
    if (ready.swap(l, .acq_rel)) |o| freeLoaded(o);
}
fn freeLoaded(l: *Loaded) void {
    ca.free(l.b);
    ca.destroy(l);
}

/// GPU へ送っている途中のファイル(送り終えたら手放す)
var dem: ?[]u8 = null;
/// 送り終えた枚数。1 コマに UPLOAD 枚ずつ(画面が止まらないように)
var n_up: usize = 0;
const UPLOAD = 4;
var tiles: [np.NX * np.NY][2]u16 = undefined;
var n_tiles: usize = 0;
var ready_t: f32 = 0;

/// カメラと印の高さを決めるための、粗い標高(タイルごとに LOW × LOW)
const LOW = 65;
var low: []f16 = &.{};
var low_at: [np.NX * np.NY]?u16 = .{null} ** (np.NX * np.NY);

/// 地図の点(km)の標高(m)
fn ground(x: f32, z: f32) f32 {
    const c0 = np.corner(np.X0, np.Y0);
    const px = (x - c0[0]) / SPAN;
    const pz = (z - c0[1]) / SPAN;
    if (!(px >= 0 and pz >= 0 and px < np.NX and pz < np.NY)) return 0;
    const t = low_at[@as(usize, @intFromFloat(pz)) * np.NX + @as(usize, @intFromFloat(px))] orelse return 0;
    const u = (px - @floor(px)) * (LOW - 1);
    const v = (pz - @floor(pz)) * (LOW - 1);
    const i: usize = @min(@as(usize, @intFromFloat(u)), LOW - 2);
    const j: usize = @min(@as(usize, @intFromFloat(v)), LOW - 2);
    const h = low[@as(usize, t) * LOW * LOW ..][0 .. LOW * LOW];
    const fu = u - @as(f32, @floatFromInt(i));
    const fv = v - @as(f32, @floatFromInt(j));
    const a = h[j * LOW + i] * (1 - fu) + h[j * LOW + i + 1] * fu;
    const b = h[(j + 1) * LOW + i] * (1 - fu) + h[(j + 1) * LOW + i + 1] * fu;
    return @max(a * (1 - fv) + b * fv, 0);
}

fn takeDem(t: f32) void {
    if (ready.swap(null, .acq_rel)) |l| {
        defer ca.destroy(l);
        const d = np.readDem(l.b);
        if (l.gen != gen or d == null or tex != 0) {
            ca.free(l.b);
        } else {
            dem = l.b;
            n_tiles = d.?.tiles.len;
            n_up = 0;
            low = ca.alloc(f16, n_tiles * LOW * LOW) catch &.{};
            for (d.?.tiles, 0..) |id, i| {
                tiles[i] = id;
                if (low.len == 0) continue;
                low_at[@as(usize, id[1] - np.Y0) * np.NX + (id[0] - np.X0)] = @intCast(i);
                for (0..LOW) |y| for (0..LOW) |x| {
                    low[(i * LOW + y) * LOW + x] = d.?.data[(i * np.RES + y * np.TILE / (LOW - 1)) * np.RES + x * np.TILE / (LOW - 1)];
                };
            }
            c.glGenTextures(1, &tex);
            c.glBindTexture(c.GL_TEXTURE_2D_ARRAY, tex);
            c.glTexStorage3D(c.GL_TEXTURE_2D_ARRAY, 1, c.GL_R16F, np.RES, np.RES, @intCast(n_tiles));
            c.glTexParameteri(c.GL_TEXTURE_2D_ARRAY, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
            c.glTexParameteri(c.GL_TEXTURE_2D_ARRAY, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
            c.glTexParameteri(c.GL_TEXTURE_2D_ARRAY, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
            c.glTexParameteri(c.GL_TEXTURE_2D_ARRAY, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
            makeLights();
        }
    }
    if (dem) |b| {
        const d = np.readDem(b).?;
        c.glBindTexture(c.GL_TEXTURE_2D_ARRAY, tex);
        c.glPixelStorei(c.GL_UNPACK_ALIGNMENT, 1);
        const end = @min(n_up + UPLOAD, n_tiles);
        while (n_up < end) : (n_up += 1) {
            const one = d.data[n_up * np.RES * np.RES ..][0 .. np.RES * np.RES];
            c.glTexSubImage3D(c.GL_TEXTURE_2D_ARRAY, 0, 0, 0, @intCast(n_up), np.RES, np.RES, 1, c.GL_RED, c.GL_HALF_FLOAT, @ptrCast(one.ptr));
        }
        if (n_up == n_tiles) {
            ca.free(b);
            dem = null;
            ready_t = t;
        }
    }
}

// ---------------------------------------------------------------------------
// GL
// ---------------------------------------------------------------------------

// どのシェーダも、見ている所(u_c)から離れるほど下げて、地球の丸みを付ける(半径 6371km)
const VS_LAND =
    \\#version 300 es
    \\precision highp float; precision highp sampler2DArray;
    \\layout(location=0) in vec3 a_p; // 0 … 1 の格子と、裾(1 = 下げる。粗さの違う隣との隙間をふさぐ)
    \\uniform sampler2DArray u_h; uniform mat4 u_vp; uniform vec4 u_t; uniform vec2 u_c; uniform float u_ex;
    \\out vec2 v_uv; out vec3 v_p;
    \\void main(){
    \\  v_uv = (a_p.xy * 256.0 + 0.5) / 257.0;
    \\  float h = max(textureLod(u_h, vec3(v_uv, u_t.w), 0.0).r, 0.0) * 0.001 * u_ex;
    \\  vec2 w = u_t.xy + a_p.xy * u_t.z, d = w - u_c;
    \\  v_p = vec3(w.x, h - dot(d, d) / 12742.0 - a_p.z * (0.5 + u_ex * 0.3), w.y);
    \\  gl_Position = u_vp * vec4(v_p, 1.0);
    \\}
;
const FS_LAND =
    \\#version 300 es
    \\precision highp float; precision highp sampler2DArray;
    \\in vec2 v_uv; in vec3 v_p;
    \\uniform sampler2DArray u_h; uniform vec4 u_t; uniform vec3 u_eye; uniform vec3 u_sky; uniform float u_fog; uniform float u_iso;
    \\out vec4 o;
    \\float H(vec2 d){ return max(texture(u_h, vec3(v_uv + d / 257.0, u_t.w)).r, 0.0); }
    \\void main(){
    \\  float h = texture(u_h, vec3(v_uv, u_t.w)).r;
    \\  float fw = max(fwidth(h), 0.01);
    \\  if (h < 0.0) discard;
    \\  // 傾き(m / m)。陰影は 5 倍に強める
    \\  vec2 s = vec2(H(vec2(1.0, 0.0)) - H(vec2(-1.0, 0.0)), H(vec2(0.0, 1.0)) - H(vec2(0.0, -1.0))) / (u_t.z / 256.0 * 2000.0);
    \\  vec3 n = normalize(vec3(-s.x * 5.0, 1.0, -s.y * 5.0));
    \\  float key = max(dot(n, normalize(vec3(-0.62, 0.42, -0.55))), 0.0);
    \\  float rim = max(dot(n, normalize(vec3(0.75, 0.22, 0.45))), 0.0);
    \\  float k = smoothstep(0.0, 2400.0, h);
    \\  vec3 col = mix(vec3(0.080, 0.042, 0.030), vec3(0.230, 0.105, 0.050), k) * (0.25 + 1.9 * key * key);
    \\  col += vec3(1.0, 0.36, 0.09) * pow(rim, 2.5) * (0.30 + 0.60 * k);
    \\  // 等高線
    \\  float f = h / u_iso, fl = fwidth(f);
    \\  float line = 1.0 - smoothstep(0.4, 1.4, abs(fract(f + 0.5) - 0.5) / max(fl, 1e-4));
    \\  col += vec3(1.0, 0.42, 0.12) * line * 0.16 * (1.0 - smoothstep(0.12, 0.4, fl)) * step(0.5, f);
    \\  // 海岸線。寝かせて見る遠くの低い土地まで線になるので、そこでは弱める
    \\  float face = abs(normalize(v_p - u_eye).y);
    \\  col += vec3(1.0, 0.56, 0.26) * (1.0 - smoothstep(0.6, 1.8, h / fw)) * mix(0.18, 0.85, smoothstep(0.10, 0.42, face));
    \\  o = vec4(mix(col, u_sky, clamp((length(v_p - u_eye) * u_fog - 0.35) * 1.2, 0.0, 1.0)), 1.0);
    \\}
;
const VS_SEA =
    \\#version 300 es
    \\precision highp float;
    \\layout(location=0) in vec3 a_p;
    \\uniform mat4 u_vp; uniform vec2 u_c;
    \\out vec3 v_p;
    \\void main(){
    \\  vec2 a = a_p.xy * 2.0 - 1.0, d = a * abs(a) * 4500.0; // 近くほど細かい
    \\  v_p = vec3(u_c.x + d.x, -dot(d, d) / 12742.0, u_c.y + d.y);
    \\  gl_Position = u_vp * vec4(v_p, 1.0);
    \\}
;
const FS_SEA =
    \\#version 300 es
    \\precision highp float;
    \\in vec3 v_p;
    \\uniform vec4 u_g; // 経度 = x + y * 東、緯度の元 = z + w * 南
    \\uniform vec2 u_c; uniform vec3 u_eye; uniform vec3 u_sky; uniform float u_fog; uniform float u_time; uniform float u_dist;
    \\out vec4 o;
    \\float grid(vec2 g){ vec2 f = max(fwidth(g), 1e-5), a = abs(fract(g + 0.5) - 0.5) / f; return (1.0 - smoothstep(0.3, 1.3, min(a.x, a.y))) * (1.0 - smoothstep(0.1, 0.35, max(f.x, f.y))); }
    \\void main(){
    \\  float m = u_g.z + u_g.w * v_p.z;
    \\  vec2 ll = vec2(u_g.x + u_g.y * v_p.x, degrees(atan(sinh(m))));
    \\  vec3 col = vec3(0.012, 0.010, 0.014);
    \\  col += vec3(0.42, 0.17, 0.06) * grid(ll / 5.0) * 0.55 + vec3(0.30, 0.12, 0.05) * grid(ll) * 0.35;
    \\  // 見ている所から広がる走査の輪
    \\  float r = length(v_p.xz - u_c), w = u_dist * 0.012;
    \\  col += vec3(1.0, 0.25, 0.06) * exp(-abs(r - mod(u_time * 0.16, 1.4) * u_dist) / w) * 0.16;
    \\  o = vec4(mix(col, u_sky, clamp((length(v_p - u_eye) * u_fog - 0.35) * 1.2, 0.0, 1.0)), 1.0);
    \\}
;
/// 境の線と街の灯り: 位置(km)・標高(m)・種類
const VS_MARK =
    \\#version 300 es
    \\precision highp float;
    \\layout(location=0) in vec4 a_p;
    \\uniform mat4 u_vp; uniform vec2 u_c; uniform float u_ex; uniform float u_lift; uniform float u_pull; uniform vec3 u_eye; uniform float u_fog; uniform float u_px; uniform vec4 u_a; uniform vec4 u_b;
    \\out vec4 v_c;
    \\void main(){
    \\  vec2 d = a_p.xy - u_c;
    \\  vec3 p = vec3(a_p.x, a_p.z * 0.001 * u_ex + u_lift - dot(d, d) / 12742.0, a_p.y);
    \\  p += normalize(u_eye - p) * u_pull; // 灯りの丸の下半分が地面に隠れないように手前へ
    \\  gl_Position = u_vp * vec4(p, 1.0);
    \\  vec4 k = mix(u_a, u_b, a_p.w);
    \\  v_c = vec4(k.rgb, k.a * (1.0 - clamp((length(p - u_eye) * u_fog - 0.35) * 1.2, 0.0, 1.0)));
    \\  gl_PointSize = clamp(u_px / gl_Position.w, 2.5, 22.0);
    \\}
;
const FS_LINE =
    \\#version 300 es
    \\precision mediump float;
    \\in vec4 v_c; out vec4 o;
    \\void main(){ o = vec4(v_c.rgb * v_c.a, v_c.a); }
;

var prog_land: c.GLuint = 0;
var prog_sea: c.GLuint = 0;
var prog_line: c.GLuint = 0;
var prog_light: c.GLuint = 0;
var gl_failed = false;
var tex: c.GLuint = 0;

/// 格子(細かい順)
const Grid = struct { n: u32, vao: c.GLuint = 0, vbo: c.GLuint = 0, ibo: c.GLuint = 0, count: c_int = 0 };
var grids = [_]Grid{ .{ .n = 256 }, .{ .n = 128 }, .{ .n = 64 } };
const Buf = struct { vao: c.GLuint = 0, vbo: c.GLuint = 0, n: c_int = 0 };
var lines: Buf = .{};
var lights: Buf = .{};
var geo: ?[]u8 = null;
var geo_new = false;

fn initGL() bool {
    if (prog_land != 0) return true;
    if (gl_failed) return false;
    prog_sea = gfx.program(VS_SEA, FS_SEA) catch 0;
    prog_line = gfx.program(VS_MARK, FS_LINE) catch 0;
    prog_light = gfx.program(VS_MARK, city.FS_P) catch 0;
    prog_land = gfx.program(VS_LAND, FS_LAND) catch 0;
    if (prog_sea == 0 or prog_line == 0 or prog_light == 0 or prog_land == 0) {
        gl_failed = true;
        prog_land = 0;
        return false;
    }
    for (&grids) |*g| makeGrid(g) catch {
        gl_failed = true;
        return false;
    };
    return true;
}

/// n × n の升目と、まわりの裾
fn makeGrid(g: *Grid) !void {
    const m = g.n + 1;
    var v = std.ArrayList(f32).init(ca);
    defer v.deinit();
    var ix = std.ArrayList(u32).init(ca);
    defer ix.deinit();
    const k = 1 / @as(f32, @floatFromInt(g.n));
    for (0..m) |y| for (0..m) |x| try v.appendSlice(&.{ @as(f32, @floatFromInt(x)) * k, @as(f32, @floatFromInt(y)) * k, 0 });
    for (0..g.n) |y| for (0..g.n) |x| {
        const a: u32 = @intCast(y * m + x);
        try ix.appendSlice(&.{ a, a + m, a + 1, a + 1, a + m, a + m + 1 });
    };
    for (0..4) |side| for (0..g.n) |i| {
        var q: [2]u32 = undefined;
        for (0..2) |e| {
            const j: u32 = @intCast(i + e);
            q[e] = switch (side) {
                0 => j,
                1 => g.n * m + j,
                2 => j * m,
                else => j * m + g.n,
            };
        }
        const b: u32 = @intCast(v.items.len / 3);
        for (q) |p| try v.appendSlice(&.{ v.items[p * 3], v.items[p * 3 + 1], 1 });
        try ix.appendSlice(&.{ q[0], q[1], b, b, q[1], b + 1 });
    };
    c.glGenVertexArrays(1, &g.vao);
    c.glGenBuffers(1, &g.vbo);
    c.glGenBuffers(1, &g.ibo);
    c.glBindVertexArray(g.vao);
    c.glBindBuffer(c.GL_ARRAY_BUFFER, g.vbo);
    c.glBufferData(c.GL_ARRAY_BUFFER, @intCast(v.items.len * 4), v.items.ptr, c.GL_STATIC_DRAW);
    c.glEnableVertexAttribArray(0);
    c.glVertexAttribPointer(0, 3, c.GL_FLOAT, c.GL_FALSE, 12, null);
    c.glBindBuffer(c.GL_ELEMENT_ARRAY_BUFFER, g.ibo);
    c.glBufferData(c.GL_ELEMENT_ARRAY_BUFFER, @intCast(ix.items.len * 4), ix.items.ptr, c.GL_STATIC_DRAW);
    c.glBindVertexArray(0);
    g.count = @intCast(ix.items.len);
}

/// 4 つ組の点の列を送る
fn setBuf(b: *Buf, data: []const u8) void {
    if (b.vao == 0) {
        c.glGenVertexArrays(1, &b.vao);
        c.glGenBuffers(1, &b.vbo);
        c.glBindVertexArray(b.vao);
        c.glBindBuffer(c.GL_ARRAY_BUFFER, b.vbo);
        c.glEnableVertexAttribArray(0);
        c.glVertexAttribPointer(0, 4, c.GL_FLOAT, c.GL_FALSE, 16, null);
    }
    c.glBindBuffer(c.GL_ARRAY_BUFFER, b.vbo);
    c.glBufferData(c.GL_ARRAY_BUFFER, @intCast(data.len), data.ptr, c.GL_STATIC_DRAW);
    c.glBindVertexArray(0);
    b.n = @intCast(data.len / 16);
}

/// 街の灯り(PLATEAU の 3D 地図のある都市)
fn makeLights() void {
    var v: [city.cities.len][4]f32 = undefined;
    for (city.cities[0..city.n_cities], v[0..city.n_cities]) |*ct, *o| {
        const w = np.world(ct.lat, ct.lon);
        o.* = .{ w[0], w[1], ground(w[0], w[1]), 0 };
    }
    setBuf(&lights, std.mem.sliceAsBytes(v[0..city.n_cities]));
}

fn freeAll() void {
    gen +%= 1;
    if (ready.swap(null, .acq_rel)) |l| freeLoaded(l);
    if (dem) |b| ca.free(b);
    dem = null;
    if (geo) |b| ca.free(b);
    geo = null;
    if (low.len > 0) ca.free(low);
    low = &.{};
    low_at = .{null} ** low_at.len;
    n_tiles = 0;
    n_up = 0;
    if (tex != 0) c.glDeleteTextures(1, &tex);
    tex = 0;
    for ([_]*Buf{ &lines, &lights }) |b| {
        if (b.vao != 0) {
            c.glDeleteVertexArrays(1, &b.vao);
            c.glDeleteBuffers(1, &b.vbo);
        }
        b.* = .{};
    }
    for (&grids) |*g| {
        if (g.vao != 0) {
            c.glDeleteVertexArrays(1, &g.vao);
            c.glDeleteBuffers(1, &g.vbo);
            c.glDeleteBuffers(1, &g.ibo);
        }
        g.* = .{ .n = g.n };
    }
    for ([_]*c.GLuint{ &prog_land, &prog_sea, &prog_line, &prog_light }) |p| {
        if (p.* != 0) c.glDeleteProgram(p.*);
        p.* = 0;
    }
    city.freeFb();
}

// ---------------------------------------------------------------------------
// 巡る所とカメラ
// ---------------------------------------------------------------------------

/// 出来事の無いときに巡る所(北から南へ)。標高は m
const Stop = struct { name: []const u8, lat: f64, lon: f64, h: f32 };
const stops = [_]Stop{
    .{ .name = "十勝岳", .lat = 43.418, .lon = 142.686, .h = 2077 },
    .{ .name = "有珠山", .lat = 42.544, .lon = 140.839, .h = 733 },
    .{ .name = "岩手山", .lat = 39.853, .lon = 141.001, .h = 2038 },
    .{ .name = "磐梯山", .lat = 37.601, .lon = 140.072, .h = 1816 },
    .{ .name = "浅間山", .lat = 36.406, .lon = 138.523, .h = 2568 },
    .{ .name = "富士山", .lat = 35.361, .lon = 138.727, .h = 3776 },
    .{ .name = "伊豆大島 三原山", .lat = 34.724, .lon = 139.394, .h = 758 },
    .{ .name = "御嶽山", .lat = 35.893, .lon = 137.480, .h = 3067 },
    .{ .name = "阿蘇山", .lat = 32.884, .lon = 131.104, .h = 1592 },
    .{ .name = "雲仙岳", .lat = 32.761, .lon = 130.299, .h = 1483 },
    .{ .name = "桜島", .lat = 31.593, .lon = 130.657, .h = 1117 },
    .{ .name = "諏訪之瀬島", .lat = 29.638, .lon = 129.714, .h = 796 },
};
/// stops のどこか。stops.len = 全体を見渡す
var stop_i: usize = 0;
const overview = np.View{ .p = .{ 60, 60 }, .dist = 2300, .yaw = 0.12, .pitch = 0.98 };
/// 1 か所で止まって見せる秒
const STAY = 14;
const MIN_DIST = 40;
const MAX_DIST = 3200;

var cam: np.View = overview;
var dist_target: f32 = overview.dist;
const Fly = struct { on: bool = false, el: f32 = 0, len: f32 = 0, from: np.View = overview, to: np.View = overview, staying: bool = false };
var fly: Fly = .{};
var last_t: f32 = 0;
var user_t: f32 = -100;
var drag: u8 = 0;
var drag_xy: [2]f32 = .{ 0, 0 };
var area_last: [4]f32 = .{ 0, 0, 1, 1 };
var panel: f32 = 1;
var panel_t: f32 = -100;
var panel_step: f32 = 0;

fn viewOf(i: usize) np.View {
    if (i >= stops.len) return overview;
    const s = stops[i];
    // 来た向きと少しずつ違う方から見る
    return .{ .p = np.world(s.lat, s.lon), .dist = 82, .yaw = @mod(0.5 + @as(f32, @floatFromInt(i)) * 0.7, 2.4) - 1.2, .pitch = 0.40 };
}

fn stepFly(dt: f32) void {
    if (!fly.on) {
        fly = .{ .on = true, .from = cam, .to = viewOf(stop_i) };
        fly.len = np.flightTime(fly.from, fly.to);
    }
    fly.el += dt;
    if (!fly.staying) {
        cam = np.flight(fly.from, fly.to, fly.el / fly.len);
        if (fly.el < fly.len) return;
        fly.staying = true;
        fly.el = 0;
    }
    // 着いたら、ゆっくり回り込む(着いた直後はなめらかに回り始める)
    cam.yaw += dt * 0.035 * np.smooth(fly.el / 2);
    if (fly.el > STAY) {
        stop_i = (stop_i + 1) % (stops.len + 1);
        fly.on = false;
    }
}

/// 高さの強め方: 近くでは控えめ、列島の全体では大きく(そのままだと平らに見える)
fn exag(dist: f32) f32 {
    return 3.0 + 5.0 * np.smooth((dist - 120) / 1300);
}

/// 地図の点 → 3D の点(シェーダと同じ丸み)
fn lift(x: f32, z: f32, h: f32, ex: f32) [3]f32 {
    const d = [2]f32{ x - cam.p[0], z - cam.p[1] };
    return .{ x, h * 0.001 * ex - (d[0] * d[0] + d[1] * d[1]) / 12742, z };
}

// ---------------------------------------------------------------------------
// 描く
// ---------------------------------------------------------------------------

/// 札を押した: 0 = 戻る(ops.zig が処理する)、1000 + n = 巡る所
pub fn click(app: *App, i: usize) void {
    if (i < 1000) return;
    stop_i = i - 1000;
    fly.on = false;
    user_t = -100;
    if (app.cfg.reduce_motion) {
        cam = viewOf(stop_i);
        dist_target = cam.dist;
    }
}

pub fn draw(app: *App, cv: *gfx.Canvas, area: [4]f32, u: f32, t: f32, hit: city.HitFn) void {
    // 電池の間は 30 コマ/秒: 間のコマは前の絵のまま
    const hold = !app.sys.battery.on_ac and city.fb_tex != 0 and t > last_t and t - last_t < 0.030;
    const dt = if (hold) 0 else std.math.clamp(t - last_t, 0, 0.1);
    if (!hold) last_t = t;
    area_last = area;
    const idle = drag == 0 and t - user_t > 15;
    panel += (@as(f32, if (!idle or t - panel_t < 6) 1 else 0) - panel) * @min(std.math.clamp(t - panel_step, 0, 0.1) * 8, 1);
    panel_step = t;
    // 触らなければ巡る。動きを減らす設定では、自分で動かしたときだけ動く
    if (idle and !app.cfg.reduce_motion and tex != 0 and dem == null) {
        stepFly(dt);
        dist_target = cam.dist;
    } else {
        fly.on = false;
        cam.dist += (dist_target - cam.dist) * @min(dt * 6, 1);
    }

    const rise = if (app.cfg.reduce_motion) 1 else np.smooth((t - ready_t) / 2.5);
    const ex = exag(cam.dist) * rise;
    const at = [3]f32{ cam.p[0], ground(cam.p[0], cam.p[1]) * 0.001 * ex, cam.p[1] };
    var eye = [3]f32{ at[0] + @sin(cam.yaw) * @cos(cam.pitch) * cam.dist, at[1] + @sin(cam.pitch) * cam.dist, at[2] + @cos(cam.yaw) * @cos(cam.pitch) * cam.dist };
    // 山にめり込まない
    eye[1] = @max(eye[1], lift(eye[0], eye[2], ground(eye[0], eye[2]), ex)[1] + cam.dist * 0.05);
    const vp = city.mul(city.perspective(0.8, area[2] / @max(area[3], 1), cam.dist * 0.03, cam.dist * 4 + 1500), city.lookAt(eye, at, 0));
    if (initGL()) render(cv, area, vp, eye, ex, t, hold);

    if (tex != 0 and dem == null) labels(cv, vp, area, ex, u);
    hud(cv, area, u, t, eye, at, app.cfg.reduce_motion);
    city.scope(cv, area, u);
    if (panel < 0.02) return;
    cv.save();
    defer cv.restore();
    cv.opacity(panel);
    const w = 200 * u;
    button(cv, area[0], area[1], w, 26 * u, u, "◀ 作戦空間へ戻る", false);
    hit(area[0], area[1], w, 26 * u, 0);
    var y = area[1] + 32 * u;
    for (0..stops.len + 1) |i| {
        button(cv, area[0], y, w, 22 * u, u, if (i < stops.len) stops[i].name else "列島の全体", i == stop_i);
        hit(area[0], y, w, 22 * u, 1000 + i);
        y += 25 * u;
    }
}

fn button(cv: *gfx.Canvas, x: f32, y: f32, w: f32, h: f32, u: f32, s: []const u8, sel: bool) void {
    cv.rect(x, y, w, h, 0, Color.hex(0x0a0605).alpha(0.85));
    cv.rectBorder(x, y, w, h, 0, .{ .a = 0 }, if (sel) ORANGE.alpha(0.9) else DIM.alpha(0.4), 1 * u);
    _ = cv.text(x + w / 2, y + h / 2 + 4 * u, 11 * u, if (sel) INK else DIM.lighten(0.25), s, .{ .bold = true, .alignment = .center });
}

fn render(cv: *gfx.Canvas, view: [4]f32, vp: city.Mat, eye: [3]f32, ex: f32, t: f32, hold: bool) void {
    if (hold) return cv.image(city.fb_tex, view[0], view[1], view[2], view[3], 0);
    takeDem(t);
    if (geo_new) {
        geo_new = false;
        if (geo) |b| setBuf(&lines, std.mem.sliceAsBytes(np.readGeo(b).?.verts));
    }
    const prev = city.beginFb(cv, view, SKY);
    // 霧: 見ている所までの 3 倍ほど先で空に溶ける
    const fog = 1 / (cam.dist * 2.2 + 260);

    // 海(深さは書かない。陸はいつも上に描く)
    c.glDisable(c.GL_DEPTH_TEST);
    const w0 = np.geo(.{ 0, 0 });
    var pr = use(prog_sea, &vp, eye, fog);
    const per: f32 = @floatCast(360.0 / @as(f64, 1 << np.Z) / np.SPAN);
    const m0: f32 = @floatCast(std.math.asinh(@tan(w0[0] * std.math.pi / 180)));
    c.glUniform4f(c.glGetUniformLocation(pr, "u_g"), @floatCast(w0[1]), per, m0, -per * std.math.pi / 180);
    c.glUniform1f(c.glGetUniformLocation(pr, "u_time"), @mod(t, 1000));
    c.glUniform1f(c.glGetUniformLocation(pr, "u_dist"), cam.dist);
    c.glBindVertexArray(grids[2].vao);
    c.glDrawElements(c.GL_TRIANGLES, grids[2].count, c.GL_UNSIGNED_INT, null);
    c.glEnable(c.GL_DEPTH_TEST);

    if (tex != 0 and dem == null) {
        pr = use(prog_land, &vp, eye, fog);
        c.glActiveTexture(c.GL_TEXTURE0);
        c.glBindTexture(c.GL_TEXTURE_2D_ARRAY, tex);
        c.glUniform1i(c.glGetUniformLocation(pr, "u_h"), 0);
        c.glUniform1f(c.glGetUniformLocation(pr, "u_ex"), ex);
        c.glUniform1f(c.glGetUniformLocation(pr, "u_iso"), if (cam.dist < 260) 200 else 500);
        const ut = c.glGetUniformLocation(pr, "u_t");
        for (tiles[0..n_tiles], 0..) |id, i| {
            const o = np.corner(id[0], id[1]);
            // タイルのいちばん近い所までの距離で、格子の細かさを決める
            const dx = @max(@abs(eye[0] - o[0] - SPAN / 2) - SPAN / 2, 0);
            const dz = @max(@abs(eye[2] - o[1] - SPAN / 2) - SPAN / 2, 0);
            const d = @sqrt(dx * dx + dz * dz + eye[1] * eye[1]);
            if (d * fog > 1.25) continue; // 霧の向こう
            const g = &grids[if (d < 260) 0 else if (d < 900) 1 else 2];
            c.glUniform4f(ut, o[0], o[1], SPAN, @floatFromInt(i));
            c.glBindVertexArray(g.vao);
            c.glDrawElements(c.GL_TRIANGLES, g.count, c.GL_UNSIGNED_INT, null);
        }
        c.glEnable(c.GL_BLEND);
        c.glBlendFunc(c.GL_ONE, c.GL_ONE);
        c.glDepthMask(c.GL_FALSE);
        for ([_]struct { c.GLuint, *Buf, c.GLenum, [4]f32, [4]f32 }{
            .{ prog_line, &lines, c.GL_LINES, .{ 1, 0.40, 0.14, 0.10 }, .{ 1, 0.46, 0.18, 0.42 } },
            .{ prog_light, &lights, c.GL_POINTS, .{ 1, 0.66, 0.30, 0.75 }, .{ 1, 0.66, 0.30, 0.75 } },
        }) |b| {
            if (b[1].n == 0) continue;
            pr = use(b[0], &vp, eye, fog);
            c.glUniform1f(c.glGetUniformLocation(pr, "u_ex"), ex);
            c.glUniform1f(c.glGetUniformLocation(pr, "u_lift"), cam.dist * 0.003);
            c.glUniform1f(c.glGetUniformLocation(pr, "u_pull"), if (b[2] == c.GL_POINTS) @min(cam.dist * 0.06, 12) else 0);
            // 灯りの大きさ 4km → 画素
            c.glUniform1f(c.glGetUniformLocation(pr, "u_px"), 4 * @as(f32, @floatFromInt(prev.h)) / (2 * @tan(@as(f32, 0.4))));
            c.glUniform4f(c.glGetUniformLocation(pr, "u_a"), b[3][0], b[3][1], b[3][2], b[3][3]);
            c.glUniform4f(c.glGetUniformLocation(pr, "u_b"), b[4][0], b[4][1], b[4][2], b[4][3]);
            c.glBindVertexArray(b[1].vao);
            c.glDrawArrays(b[2], 0, b[1].n);
        }
    }
    city.endFb(cv, view, prev);
}

fn use(pr: c.GLuint, vp: *const city.Mat, eye: [3]f32, fog: f32) c.GLuint {
    c.glUseProgram(pr);
    c.glUniformMatrix4fv(c.glGetUniformLocation(pr, "u_vp"), 1, c.GL_FALSE, vp);
    c.glUniform2f(c.glGetUniformLocation(pr, "u_c"), cam.p[0], cam.p[1]);
    c.glUniform3f(c.glGetUniformLocation(pr, "u_eye"), eye[0], eye[1], eye[2]);
    c.glUniform3f(c.glGetUniformLocation(pr, "u_sky"), SKY.r, SKY.g, SKY.b);
    c.glUniform1f(c.glGetUniformLocation(pr, "u_fog"), fog);
    return pr;
}

/// 地名: 遠くでは都道府県(予報区)、近くではその中の地域。巡っている所には旗を立てる
fn labels(cv: *gfx.Canvas, vp: city.Mat, view: [4]f32, ex: f32, u: f32) void {
    city.n_placed = 0;
    if (stop_i < stops.len) {
        const s = stops[stop_i];
        const w = np.world(s.lat, s.lon);
        // 近づくほどはっきり
        const a = std.math.clamp(1 - (cam.dist - 200) / 400, 0, 1) * std.math.clamp(1 - (std.math.hypot(w[0] - cam.p[0], w[1] - cam.p[1]) - 30) / 60, 0, 1);
        if (a > 0.01) if (city.project(vp, lift(w[0], w[1], ground(w[0], w[1]), ex), view)) |p| {
            const top = p[1] - 64 * u;
            cv.line(p[0], p[1], p[0], top, 1 * u, ORANGE.alpha(a));
            cv.rect(p[0] - 2 * u, p[1] - 2 * u, 4 * u, 4 * u, 2 * u, RED.alpha(a));
            var lb: [32]u8 = undefined;
            const tw = cv.text(p[0] + 7 * u, top + 12 * u, 16 * u, INK.alpha(a), s.name, .{ .bold = true });
            _ = cv.text(p[0] + 7 * u, top + 27 * u, 10 * u, AMBER.alpha(a), std.fmt.bufPrint(&lb, "標高 {d:.0} m", .{s.h}) catch "", .{ .bold = true });
            _ = city.freeSpot(p[0], top, tw + 14 * u, 34 * u);
        };
    }
    const b = geo orelse return;
    const far = std.math.clamp((cam.dist - 480) / 160, 0, 1);
    for (np.readGeo(b).?.names) |n| {
        const a = if (n.big == 1) far else 1 - far;
        if (a < 0.05) continue;
        const d = std.math.hypot(n.x - cam.p[0], n.z - cam.p[1]);
        const fade = a * std.math.clamp(2.2 - d / (cam.dist * 0.75), 0, 1);
        if (fade < 0.05) continue;
        const p = city.project(vp, lift(n.x, n.z, n.h, ex), view) orelse continue;
        const s = n.s[0..n.n];
        const size = 11 * u;
        const w = @as(f32, @floatFromInt(std.unicode.utf8CountCodepoints(s) catch 0)) * size;
        if (p[0] - w / 2 < view[0] or p[0] + w / 2 > view[0] + view[2] or p[1] < view[1] + 60 * u or p[1] > view[1] + view[3] - 30 * u) continue;
        if (!city.freeSpot(p[0] - w / 2 - 3 * u, p[1] - size, w + 6 * u, size + 5 * u)) continue;
        _ = cv.text(p[0], p[1], size, INK.alpha(0.72 * fade), s, .{ .bold = true, .alignment = .center });
    }
}

/// 計器: 左上 = 今の所、中央上 = 方位、右上 = 時刻・位置・高さ、右下 = 出典
fn hud(cv: *gfx.Canvas, v: [4]f32, u: f32, t: f32, eye: [3]f32, at: [3]f32, still: bool) void {
    const x = v[0] + 24 * u + 200 * u * panel;
    const xr = v[0] + v[2] - 24 * u;
    const mid = v[0] + v[2] / 2;
    const bot = v[1] + v[3];
    var lb: [160]u8 = undefined;
    _ = cv.text(x, v[1] + 30 * u, 10 * u, DIM, if (fly.on) "日本 · 巡回 · 触ると止まる" else "日本 · 手動", .{ .bold = true });
    // 見ている所にいちばん近い地域と、その予報区
    var near: ?np.Name = null;
    if (geo) |b| {
        const names = np.readGeo(b).?.names;
        var bd: f32 = 1e9;
        for (names) |n| {
            const d = std.math.hypot(n.x - cam.p[0], n.z - cam.p[1]);
            if (n.big == 0 and d < bd) {
                bd = d;
                near = n;
            }
        }
    }
    const whole = cam.dist > 1500;
    const title = if (whole) "日本列島" else if (fly.on and stop_i < stops.len) stops[stop_i].name else if (near) |*n| n.s[0..n.n] else "";
    _ = cv.text(x, v[1] + 74 * u, 42 * u, INK, title, .{ .bold = true });
    if (!whole) if (near) |*n| {
        _ = cv.text(x, v[1] + 96 * u, 14 * u, RED, std.fmt.bufPrint(&lb, "{s}付近", .{n.s[0..n.n]}) catch "", .{ .bold = true });
    };

    city.compass(cv, mid, v[1] + 24 * u, u, @mod(std.math.atan2(at[0] - eye[0], -(at[2] - eye[2])) * 180 / std.math.pi + 360, 360));

    const s: u32 = @intCast(@mod(std.time.timestamp() + 9 * 3600, 86400));
    const g = np.geo(cam.p);
    _ = cv.text(xr, v[1] + 48 * u, 28 * u, INK, std.fmt.bufPrint(&lb, "{d:0>2}:{d:0>2}:{d:0>2}", .{ s / 3600, s % 3600 / 60, s % 60 }) catch "", .{ .bold = true, .alignment = .right });
    _ = cv.text(xr, v[1] + 68 * u, 11 * u, INK.alpha(0.85), std.fmt.bufPrint(&lb, "{d:.3}N  {d:.3}E", .{ g[0], g[1] }) catch "", .{ .bold = true, .alignment = .right });
    _ = cv.text(xr, v[1] + 84 * u, 11 * u, ORANGE, std.fmt.bufPrint(&lb, "ALT {d:.0}km  標高 ×{d:.1}", .{ eye[1], exag(cam.dist) }) catch "", .{ .bold = true, .alignment = .right });

    if (tex == 0 or dem != null) {
        const my = v[1] + v[3] / 2;
        const msg = if (note_len > 0) note[0..note_len] else if (fd < 0) "ame-nippon を起動できません" else if (load_i > 0) std.fmt.bufPrint(&lb, "地形を受け取り中 {d} / {d}(初回だけ)", .{ load_i, load_n }) catch "" else "地形を読み込み中";
        _ = cv.text(mid, my, 14 * u, DIM.alpha(if (still) 1 else 0.75 + 0.25 * @sin(t * 4)), msg, .{ .alignment = .center });
        if (load_i > 0 and note_len == 0) {
            cv.rect(mid - 120 * u, my + 14 * u, 240 * u, 2 * u, 0, DIM.alpha(0.3));
            cv.rect(mid - 120 * u, my + 14 * u, 240 * u * @as(f32, @floatFromInt(load_i)) / @as(f32, @floatFromInt(load_n)), 2 * u, 0, ORANGE);
        }
    }
    if (panel > 0.02) _ = cv.text(mid, v[1] + 66 * u, 10 * u, DIM.alpha(panel), "ドラッグで移動 · 右ドラッグで回転 · ホイールで寄る", .{ .alignment = .center });
    _ = cv.text(xr, bot - 10 * u, 9 * u, DIM, "地形: 国土地理院 地理院タイル(標高)を加工 maps.gsi.go.jp/development/ichiran.html · 境界と地名: 気象庁ホームページを加工して作成 · 灯り: PLATEAU の都市", .{ .alignment = .right });
}

pub fn pointer(ev: surface.PointerEvent, t: f32) bool {
    if (ev.kind != .leave) panel_t = t;
    const a = area_last;
    const inside = ev.x >= a[0] and ev.y >= a[1] and ev.x < a[0] + a[2] and ev.y < a[1] + a[3];
    switch (ev.kind) {
        .press => if (inside) {
            drag = if (ev.button == city.BTN_RIGHT) 2 else 1;
            drag_xy = .{ ev.x, ev.y };
            user_t = t;
            return true;
        },
        .release, .leave => drag = 0,
        .motion, .enter => if (drag != 0) {
            const dx = ev.x - drag_xy[0];
            const dy = ev.y - drag_xy[1];
            drag_xy = .{ ev.x, ev.y };
            user_t = t;
            if (drag == 2) {
                cam.yaw -= dx * 0.006;
                cam.pitch = std.math.clamp(cam.pitch + dy * 0.004, 0.2, 1.45);
            } else {
                const k = cam.dist / @max(a[3], 1) * 0.9;
                const cy = @cos(cam.yaw);
                const sy = @sin(cam.yaw);
                const up = @max(@sin(cam.pitch), 0.3);
                cam.p[0] = std.math.clamp(cam.p[0] - (dx * cy + dy * sy / up) * k, -1500, 1300);
                cam.p[1] = std.math.clamp(cam.p[1] - (-dx * sy + dy * cy / up) * k, -1300, 1700);
            }
            return true;
        },
        .scroll => if (inside) {
            dist_target = std.math.clamp(dist_target * @exp(ev.scroll * 0.01), MIN_DIST, MAX_DIST);
            user_t = t;
            return true;
        },
    }
    return false;
}
