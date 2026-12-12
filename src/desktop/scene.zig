// MMD のステージ(.pmx。地面・空・木など)を壁紙にする。
// キャラクターと同じカメラ(character.stageCamera)で 1 回だけ描いて画素(RGBA)にし、壁紙は普通の画像として扱う
// (ぼかし・配色・待機の CPU は画像の壁紙と同じ。キャラクターはその床の上を歩く)。
// 深度も同じカメラで描いて残し、キャラクターの描画がそれと比べるので、木などの後ろへ回り込むと隠れる。
// 動く部分(雲・パーティクル)だけは毎コマ重ね(drawMotion)、光る材質(AutoLuminous と同じく反射強度 100 以上)は滲ませる。
// shortcut: 読み込みと描画は壁紙を切り替えたときに同期で行う(大きなステージで 0.5 秒ほど止まる)。気になったらスレッドへ。
const std = @import("std");
const c = @import("../c.zig");
const gfx = @import("../gfx/gfx.zig");
const pmx = @import("ame-character").pmx;
const lib = @import("ame_lib");

const log = std.log.scoped(.scene);

/// 地面の高さ(ステージの上を向いた面の頂点から作る格子。木の上などは除く)。キャラクターの足をここに合わせる
const GN = 256;
const CELL: f32 = 2; // MMD の単位(16cm)
var ground: ?[]f32 = null;

pub fn clearGround() void {
    if (ground) |g| std.heap.c_allocator.free(g);
    ground = null;
}

fn buildGround(m: *const pmx.Model) void {
    clearGround();
    const g = std.heap.c_allocator.alloc(f32, GN * GN) catch return;
    @memset(g, -1e9);
    for (m.pos, 0..) |p, i| {
        if (i >= m.normal.len or m.normal[i][1] < 0.6 or p[1] > 12 or p[1] < -12) continue; // 上を向いた、低い所だけ(地面)
        const fx = (p[0] / CELL) + GN / 2;
        const fz = (p[2] / CELL) + GN / 2;
        if (fx < 0 or fz < 0 or fx >= GN or fz >= GN) continue;
        const k = @as(usize, @intFromFloat(fz)) * GN + @as(usize, @intFromFloat(fx));
        g[k] = @max(g[k], p[1]);
    }
    for (g) |*v| if (v.* < -1e8) {
        v.* = 0;
    };
    ground = g;
}

/// (x, z) の地面の高さ(格子を線形に補う)。ステージが無ければ 0
pub fn groundY(x: f32, z: f32) f32 {
    const g = ground orelse return 0;
    const fx = std.math.clamp(x / CELL + GN / 2 - 0.5, 0, GN - 1.001);
    const fz = std.math.clamp(z / CELL + GN / 2 - 0.5, 0, GN - 1.001);
    const ix: usize = @intFromFloat(fx);
    const iz: usize = @intFromFloat(fz);
    const tx = fx - @as(f32, @floatFromInt(ix));
    const tz = fz - @as(f32, @floatFromInt(iz));
    const a = g[iz * GN + ix] * (1 - tx) + g[iz * GN + ix + 1] * tx;
    const b = g[(iz + 1) * GN + ix] * (1 - tx) + g[(iz + 1) * GN + ix + 1] * tx;
    return a * (1 - tz) + b * tz;
}

/// 壁紙ピッカーのカード用の絵: 前に壁紙として描いた絵(キャッシュ)。無ければフォルダの中の画像(配布物のカタログなど。上の階層の大きいもの)
pub fn thumbSource(dir: []const u8, buf: []u8) ?[]const u8 {
    if (thumbPath(dir, buf)) |p| if ((std.fs.cwd().access(p, .{}) catch null) != null) return p;
    var d = std.fs.cwd().openDir(dir, .{ .iterate = true }) catch return null;
    defer d.close();
    var walker = d.walk(std.heap.c_allocator) catch return null;
    defer walker.deinit();
    var len: usize = 0;
    var best_depth: usize = 0;
    var best_size: u64 = 0;
    while (walker.next() catch null) |e| {
        if (e.kind != .file) continue;
        const n = e.basename;
        if (!std.ascii.endsWithIgnoreCase(n, ".jpg") and !std.ascii.endsWithIgnoreCase(n, ".jpeg") and !std.ascii.endsWithIgnoreCase(n, ".png")) continue;
        const depth = std.mem.count(u8, e.path, "/");
        const size = (d.statFile(e.path) catch continue).size;
        if (len > 0 and (depth > best_depth or (depth == best_depth and size <= best_size))) continue;
        len = (std.fmt.bufPrint(buf, "{s}/{s}", .{ dir, e.path }) catch continue).len;
        best_depth = depth;
        best_size = size;
    }
    return if (len > 0) buf[0..len] else null;
}

/// 描いた絵のキャッシュ(~/.cache/ame-shell/stages/<道のハッシュ>.png)
fn thumbPath(dir: []const u8, buf: []u8) ?[]const u8 {
    const h = std.hash.Wyhash.hash(0, std.mem.trimRight(u8, dir, "/"));
    if (std.posix.getenv("XDG_CACHE_HOME")) |x| if (x.len > 0)
        return std.fmt.bufPrint(buf, "{s}/ame-shell/stages/{x:0>16}.png", .{ x, h }) catch null;
    const home = std.posix.getenv("HOME") orelse return null;
    return std.fmt.bufPrint(buf, "{s}/.cache/ame-shell/stages/{x:0>16}.png", .{ home, h }) catch null;
}

fn saveThumb(dir: []const u8, rgba: []const u8, w: c_int, h: c_int) void {
    var pb: [1024]u8 = undefined;
    const p = thumbPath(dir, &pb) orelse return;
    std.fs.cwd().makePath(std.fs.path.dirname(p) orelse return) catch return;
    var f = std.fs.cwd().createFile(p, .{}) catch return;
    defer f.close();
    var bw = std.io.bufferedWriter(f.writer());
    @import("../gfx/png.zig").encode(bw.writer(), rgba, @intCast(w), @intCast(h)) catch return;
    bw.flush() catch {};
}
const MAX_TEX = 4096;

/// ステージの .pmx(またはそれが入ったフォルダ)か
pub fn isStage(path: []const u8) bool {
    if (std.ascii.endsWithIgnoreCase(path, ".pmx")) return true;
    var buf: [1024]u8 = undefined;
    return findPmx(path, &buf) != null;
}

/// フォルダの中の .pmx: いちばん浅い所の、いちばん大きいもの(軽量版より本体)。.pmx ならそのまま
pub fn findPmx(path: []const u8, buf: []u8) ?[]const u8 {
    if (std.ascii.endsWithIgnoreCase(path, ".pmx")) return path;
    var dir = std.fs.cwd().openDir(path, .{ .iterate = true }) catch return null;
    defer dir.close();
    var walker = dir.walk(std.heap.c_allocator) catch return null;
    defer walker.deinit();
    var len: usize = 0;
    var best_depth: usize = 0;
    var best_size: u64 = 0;
    while (walker.next() catch null) |e| {
        if (e.kind != .file or !std.ascii.endsWithIgnoreCase(e.basename, ".pmx")) continue;
        const depth = std.mem.count(u8, e.path, "/");
        const size = (dir.statFile(e.path) catch continue).size;
        if (len > 0 and (depth > best_depth or (depth == best_depth and size <= best_size))) continue;
        len = (std.fmt.bufPrint(buf, "{s}/{s}", .{ path, e.path }) catch continue).len;
        best_depth = depth;
        best_size = size;
    }
    return if (len > 0) buf[0..len] else null;
}

const vs_src =
    \\#version 300 es
    \\layout(location = 0) in vec3 a_pos;
    \\layout(location = 1) in vec3 a_nrm;
    \\layout(location = 2) in vec2 a_uv;
    \\uniform mat4 u_vp;
    \\uniform mat4 u_model;
    \\out vec3 v_n;
    \\out vec2 v_uv;
    \\void main() {
    \\  v_n = mat3(u_model) * a_nrm;
    \\  v_uv = a_uv;
    \\  gl_Position = u_vp * u_model * vec4(a_pos, 1.0);
    \\}
;
// MMD の陰影に近いもの: 環境色 + 拡散色 × 光。テクスチャを掛ける。
// 光る材質(AutoLuminous の決まり: 反射強度 100 以上)は陰を付けず、テクスチャの色のまま明るく。
// u_black: 光の滲み(ブルーム)を作るため、光らない材質を黒で描く(光る所を隠すのには使う)。
// u_occl: 動く部分(雲など)を描くとき、止まっている部分の深度より奥は描かない(山の後ろに隠れる)。
// u_twinkle: パーティクルを、場所ごとにずらしてゆっくり瞬かせる
const fs_src =
    \\#version 300 es
    \\precision highp float;
    \\in vec3 v_n;
    \\in vec2 v_uv;
    \\uniform sampler2D u_tex;
    \\uniform highp sampler2D u_depth;
    \\uniform int u_has_tex;
    \\uniform vec4 u_dif;
    \\uniform vec3 u_amb;
    \\uniform float u_emit;
    \\uniform int u_black;
    \\uniform int u_occl;
    \\uniform vec2 u_size;
    \\uniform float u_twinkle;
    \\uniform float u_time;
    \\out vec4 o;
    \\void main() {
    \\  vec4 t = u_has_tex != 0 ? texture(u_tex, v_uv) : vec4(1.0);
    \\  float a = u_dif.a * t.a;
    \\  if (u_twinkle > 0.0) a *= 1.0 - u_twinkle * (0.5 + 0.5 * sin(u_time * 1.7 + (v_uv.x * 37.0 + v_uv.y * 53.0)));
    \\  if (a < 0.02) discard;
    \\  if (u_occl == 1 && gl_FragCoord.z > texture(u_depth, gl_FragCoord.xy / u_size).r + 0.00001) discard;
    \\  vec3 col;
    \\  if (u_emit > 0.0) {
    \\    col = min(t.rgb * u_dif.rgb * u_emit, vec3(1.0));
    \\  } else {
    \\    vec3 n = normalize(v_n);
    \\    float l = max(dot(n, normalize(vec3(-0.5, 1.0, -0.5))), 0.0);
    \\    col = clamp(u_amb + u_dif.rgb * (0.45 + 0.55 * l), 0.0, 1.0) * t.rgb;
    \\    if (u_black == 1) col = vec3(0.0);
    \\  }
    \\  o = vec4(col * a, a);
    \\}
;

/// 材質ごとの描き方
const Mat = struct {
    first: u32,
    count: u32,
    tex: c.GLuint,
    dif: [4]f32,
    amb: [3]f32,
    /// 光る強さ(0 = 光らない)。AutoLuminous と同じく反射強度 100 以上の材質: 1 + (強度 - 100) × 0.1
    emit: f32,
    /// 動く部分: Y 軸の周りに回る速さ(rad/秒。0 = 止まっている)と、回る中心(骨の位置)
    spin: f32 = 0,
    pivot: [3]f32 = .{ 0, 0, 0 },
    twinkle: f32 = 0,
};

/// 動く部分(雲・パーティクル)を毎コマ描くための GPU の資源。止まっている部分は絵にしたら手放す
var live: struct {
    prog: c.GLuint = 0,
    vao: c.GLuint = 0,
    bufs: [2]c.GLuint = .{ 0, 0 },
    mats: []Mat = &.{},
    texs: []c.GLuint = &.{},
    vp: [16]f32 = undefined,
} = .{};

/// 動く部分があるか(あれば壁紙は毎コマ描き直す。止まっている所の絵とぼかしは使い回す)
pub fn hasMotion() bool {
    return live.mats.len > 0;
}

pub fn release() void {
    if (live.prog != 0) c.glDeleteProgram(live.prog);
    if (live.vao != 0) c.glDeleteVertexArrays(1, &live.vao);
    if (live.bufs[0] != 0) c.glDeleteBuffers(2, &live.bufs);
    for (live.texs) |t| if (t != 0) c.glDeleteTextures(1, &t);
    std.heap.c_allocator.free(live.mats);
    std.heap.c_allocator.free(live.texs);
    live = .{};
}

/// 動くものの骨か(MMD のステージでよく使う名前)
fn isMovingBone(name: []const u8) bool {
    for ([_][]const u8{ "雲", "cloud", "Cloud", "パーティクル", "ﾊﾟｰﾃｨｸﾙ", "particle", "Particle" }) |k| if (std.mem.indexOf(u8, name, k) != null) return true;
    return false;
}

fn isParticle(name: []const u8) bool {
    for ([_][]const u8{ "パーティクル", "ﾊﾟｰﾃｨｸﾙ", "particle", "Particle" }) |k| if (std.mem.indexOf(u8, name, k) != null) return true;
    return false;
}

fn spinMat(spin: f32, p: [3]f32, t: f32) [16]f32 {
    const a = spin * t;
    const cs = @cos(a);
    const sn = @sin(a);
    // T(p) · Ry(a) · T(-p)(列優先)
    return .{
        cs,                             0, -sn,                             0,
        0,                              1, 0,                               0,
        sn,                             0, cs,                              0,
        p[0] - (cs * p[0] + sn * p[2]), 0, p[2] - (-sn * p[0] + cs * p[2]), 1,
    };
}

const ident = [16]f32{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };

fn setMat(prog: c.GLuint, mt: Mat, model: [16]f32) void {
    c.glBindTexture(c.GL_TEXTURE_2D, mt.tex);
    c.glUniformMatrix4fv(c.glGetUniformLocation(prog, "u_model"), 1, c.GL_FALSE, &model);
    c.glUniform1i(c.glGetUniformLocation(prog, "u_has_tex"), @intFromBool(mt.tex != 0));
    c.glUniform4f(c.glGetUniformLocation(prog, "u_dif"), mt.dif[0], mt.dif[1], mt.dif[2], mt.dif[3]);
    c.glUniform3f(c.glGetUniformLocation(prog, "u_amb"), mt.amb[0], mt.amb[1], mt.amb[2]);
    c.glUniform1f(c.glGetUniformLocation(prog, "u_emit"), mt.emit);
    c.glUniform1f(c.glGetUniformLocation(prog, "u_twinkle"), mt.twinkle);
}

/// 動く部分を、いまの描き先(壁紙のサーフェス)に重ねる。depth: 止まっている部分の深度(山などの後ろに隠すため)
/// vp: カメラが動く間のカメラ(null なら絵を描いたときのカメラ)
pub fn drawMotion(t: f32, w: c_int, h: c_int, depth: c.GLuint, vp: ?[16]f32) void {
    if (live.mats.len == 0) return;
    const p = live.prog;
    c.glUseProgram(p);
    c.glBindVertexArray(live.vao);
    c.glViewport(0, 0, w, h);
    c.glDisable(c.GL_DEPTH_TEST);
    c.glDisable(c.GL_CULL_FACE);
    c.glEnable(c.GL_BLEND);
    c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);
    const cam = vp orelse live.vp;
    c.glUniformMatrix4fv(c.glGetUniformLocation(p, "u_vp"), 1, c.GL_FALSE, &cam);
    c.glUniform1i(c.glGetUniformLocation(p, "u_tex"), 0);
    c.glUniform1i(c.glGetUniformLocation(p, "u_depth"), 1);
    c.glUniform1i(c.glGetUniformLocation(p, "u_black"), 0);
    c.glUniform1i(c.glGetUniformLocation(p, "u_occl"), @intFromBool(depth != 0));
    c.glUniform2f(c.glGetUniformLocation(p, "u_size"), @floatFromInt(w), @floatFromInt(h));
    c.glUniform1f(c.glGetUniformLocation(p, "u_time"), t);
    c.glActiveTexture(c.GL_TEXTURE1);
    c.glBindTexture(c.GL_TEXTURE_2D, depth);
    c.glActiveTexture(c.GL_TEXTURE0);
    for (live.mats) |mt| {
        setMat(p, mt, spinMat(mt.spin, mt.pivot, t));
        c.glDrawElements(c.GL_TRIANGLES, @intCast(mt.count), c.GL_UNSIGNED_INT, @ptrFromInt(@as(usize, mt.first) * 4));
    }
    c.glBindVertexArray(0);
}

fn loadTex(dir: []const u8, rel: []const u8, max: c_int) c.GLuint {
    const character = @import("character.zig");
    var rb: [1024]u8 = undefined;
    const p = character.resolve(dir, rel, &rb) orelse {
        log.info("テクスチャが見つかりません: {s}", .{rel});
        return 0;
    };
    var tw: c_int = 0;
    var th: c_int = 0;
    var tn: c_int = 0;
    const px = c.stbi_load(p.ptr, &tw, &th, &tn, 4) orelse return 0;
    defer c.stbi_image_free(px);
    while (tw > max or th > max) lib.pixels.halveInPlace(px, &tw, &th);
    const t = gfx.uploadImage(px, tw, th);
    c.glBindTexture(c.GL_TEXTURE_2D, t);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_REPEAT);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_REPEAT);
    return t;
}

fn interleave(a: std.mem.Allocator, m: *const pmx.Model) ?[]f32 {
    const verts = a.alloc(f32, m.pos.len * 8) catch return null;
    for (m.pos, 0..) |p, i| {
        const n = if (i < m.normal.len) m.normal[i] else [3]f32{ 0, 1, 0 };
        const uv = if (i < m.uv.len) m.uv[i] else [2]f32{ 0, 0 };
        @memcpy(verts[i * 8 ..][0..8], &[8]f32{ p[0], p[1], p[2], n[0], n[1], n[2], uv[0], uv[1] });
    }
    return verts;
}

fn bindAttribs() void {
    for ([_]c.GLuint{ 0, 1, 2 }, [_]c_int{ 3, 3, 2 }, [_]usize{ 0, 12, 24 }) |loc, n, off| {
        c.glEnableVertexAttribArray(loc);
        c.glVertexAttribPointer(loc, n, c.GL_FLOAT, c.GL_FALSE, 32, @ptrFromInt(off));
    }
}

/// 光の滲み(ブルーム): 光る所だけの絵を 1/4 に縮めてぼかし、元の絵に足す(止まっている部分に 1 回だけ)
fn addBloom(a: std.mem.Allocator, out: [*]u8, glow: []const u8, w: usize, h: usize) void {
    const sw = w / 4;
    const sh = h / 4;
    if (sw < 4 or sh < 4) return;
    const small = a.alloc(f32, sw * sh * 3) catch return;
    defer a.free(small);
    const tmp = a.alloc(f32, sw * sh * 3) catch return;
    defer a.free(tmp);
    @memset(small, 0);
    for (0..sh * 4) |y| for (0..sw * 4) |x| for (0..3) |k| {
        small[((y / 4) * sw + x / 4) * 3 + k] += @as(f32, @floatFromInt(glow[(y * w + x) * 4 + k])) / 16;
    };
    // 箱のぼかしを横・縦に 3 回(ガウスに近い)
    const R: usize = 6;
    for (0..3) |_| {
        for ([_]bool{ true, false }) |horiz| {
            const src = small;
            for (0..sh) |y| for (0..sw) |x| for (0..3) |k| {
                var s: f32 = 0;
                var n: f32 = 0;
                var d: usize = 0;
                while (d <= 2 * R) : (d += 1) {
                    const xi = if (horiz) @as(isize, @intCast(x)) + @as(isize, @intCast(d)) - @as(isize, @intCast(R)) else @as(isize, @intCast(x));
                    const yi = if (horiz) @as(isize, @intCast(y)) else @as(isize, @intCast(y)) + @as(isize, @intCast(d)) - @as(isize, @intCast(R));
                    if (xi < 0 or yi < 0 or xi >= sw or yi >= sh) continue;
                    s += src[(@as(usize, @intCast(yi)) * sw + @as(usize, @intCast(xi))) * 3 + k];
                    n += 1;
                }
                tmp[(y * sw + x) * 3 + k] = s / n;
            };
            @memcpy(small, tmp);
        }
    }
    // 足す(1/4 の絵を線形に引き伸ばして)
    for (0..h) |y| for (0..w) |x| {
        const fx = std.math.clamp(@as(f32, @floatFromInt(x)) / 4 - 0.5, 0, @as(f32, @floatFromInt(sw - 1)));
        const fy = std.math.clamp(@as(f32, @floatFromInt(y)) / 4 - 0.5, 0, @as(f32, @floatFromInt(sh - 1)));
        const x0: usize = @intFromFloat(fx);
        const y0: usize = @intFromFloat(fy);
        const x1 = @min(x0 + 1, sw - 1);
        const y1 = @min(y0 + 1, sh - 1);
        const tx = fx - @as(f32, @floatFromInt(x0));
        const ty = fy - @as(f32, @floatFromInt(y0));
        for (0..3) |k| {
            const v = (small[(y0 * sw + x0) * 3 + k] * (1 - tx) + small[(y0 * sw + x1) * 3 + k] * tx) * (1 - ty) +
                (small[(y1 * sw + x0) * 3 + k] * (1 - tx) + small[(y1 * sw + x1) * 3 + k] * tx) * ty;
            const i = (y * w + x) * 4 + k;
            out[i] = @intFromFloat(@min(255, @as(f32, @floatFromInt(out[i])) + v * 1.2));
        }
    };
}

/// GPU に載せたステージ(絵にするときは描いたら手放し、カメラが動く間は載せたままにする)
const Stage = struct {
    m: pmx.Model,
    mats: []Mat,
    /// 動く材質(雲・パーティクル)。drawMotion で毎コマ重ねるので、ここでは描かない
    moving: []bool,
    n_moving: usize = 0,
    texs: []c.GLuint,
    prog: c.GLuint = 0,
    vao: c.GLuint = 0,
    bufs: [2]c.GLuint = .{ 0, 0 },

    const a = std.heap.c_allocator;

    /// max: テクスチャの大きさの上限
    fn load(path_in: []const u8, max: c_int) ?Stage {
        var pb: [1024]u8 = undefined;
        const path = findPmx(path_in, &pb) orelse return null;
        const data = std.fs.cwd().readFileAlloc(a, path, 512 << 20) catch |e| {
            log.warn("{s} を読めません: {s}", .{ path, @errorName(e) });
            return null;
        };
        defer a.free(data);
        var s: Stage = .{ .m = pmx.parse(a, data) catch |e| {
            log.warn("{s} を読めません: {s}", .{ path, @errorName(e) });
            return null;
        }, .mats = &.{}, .moving = &.{}, .texs = &.{} };
        return if (s.upload(std.fs.path.dirname(path) orelse ".", max)) s else {
            s.free(false);
            return null;
        };
    }

    fn upload(s: *Stage, dir: []const u8, max: c_int) bool {
        const m = &s.m;
        s.mats = a.alloc(Mat, m.materials.len) catch return false;
        s.moving = a.alloc(bool, m.materials.len) catch return false;
        // 材質: 光る強さと、動くか(材質の最初の頂点の骨の名前で決める)
        var first: u32 = 0;
        for (m.materials, s.mats, s.moving) |mt, *d, *mv| {
            d.* = .{ .first = first, .count = mt.index_count, .tex = 0, .dif = mt.diffuse, .amb = mt.ambient, .emit = if (mt.spec_power >= 100) 1 + (mt.spec_power - 100) * 0.1 else 0 };
            mv.* = false;
            if (mt.index_count > 0 and first < m.indices.len) {
                const v = m.indices[first];
                const bi = if (v < m.bones.len) m.bones[v][0] else 0;
                if (bi < m.bone_list.len and isMovingBone(m.bone_list[bi].name)) {
                    const b = m.bone_list[bi];
                    mv.* = true;
                    s.n_moving += 1;
                    // 雲はゆっくり(26 分で 1 周)、パーティクルは逆向きに少し速く、ゆっくり瞬く
                    const part = isParticle(b.name);
                    d.spin = if (part) -0.006 else 0.004;
                    d.twinkle = if (part) 0.6 else 0;
                    d.pivot = b.pos;
                }
            }
            first += mt.index_count;
        }
        const verts = interleave(a, m) orelse return false;
        defer a.free(verts);
        s.prog = gfx.program(vs_src, fs_src) catch return false;
        c.glGenVertexArrays(1, &s.vao);
        c.glGenBuffers(2, &s.bufs);
        c.glBindVertexArray(s.vao);
        c.glBindBuffer(c.GL_ARRAY_BUFFER, s.bufs[0]);
        c.glBufferData(c.GL_ARRAY_BUFFER, @intCast(verts.len * 4), verts.ptr, c.GL_STATIC_DRAW);
        c.glBindBuffer(c.GL_ELEMENT_ARRAY_BUFFER, s.bufs[1]);
        c.glBufferData(c.GL_ELEMENT_ARRAY_BUFFER, @intCast(m.indices.len * 4), m.indices.ptr, c.GL_STATIC_DRAW);
        bindAttribs();
        s.texs = a.alloc(c.GLuint, m.textures.len) catch return false;
        @memset(s.texs, 0);
        // 動く部分のテクスチャは小さめに(keepMoving で残すので)
        for (m.textures, s.texs, 0..) |rel, *t, ti| t.* = loadTex(dir, rel, if (s.movingTex(ti)) @min(max, 2048) else max);
        for (m.materials, s.mats) |mt, *d| d.tex = if (mt.texture >= 0 and @as(usize, @intCast(mt.texture)) < s.texs.len) s.texs[@intCast(mt.texture)] else 0;
        return true;
    }

    fn movingTex(s: *const Stage, ti: usize) bool {
        for (s.m.materials, s.moving) |mt, mv| if (mv and mt.texture == @as(i32, @intCast(ti))) return true;
        return false;
    }

    /// keep: 動く部分のもの(シェーダーとテクスチャ)は keepMoving に渡したので残す
    fn free(s: *Stage, keep: bool) void {
        for (s.texs, 0..) |t, ti| if (t != 0 and !(keep and s.movingTex(ti))) c.glDeleteTextures(1, &t);
        if (s.prog != 0 and !(keep and s.n_moving > 0)) c.glDeleteProgram(s.prog);
        if (s.vao != 0) c.glDeleteVertexArrays(1, &s.vao);
        if (s.bufs[0] != 0) c.glDeleteBuffers(2, &s.bufs);
        a.free(s.mats);
        a.free(s.moving);
        a.free(s.texs);
        s.m.deinit();
        s.* = undefined;
    }

    /// 描く前の GL の状態(カメラ・深度・重ね方)
    fn begin(s: *const Stage, w: c_int, h: c_int, vp: *const [16]f32) void {
        c.glBindVertexArray(s.vao);
        c.glViewport(0, 0, w, h);
        c.glEnable(c.GL_DEPTH_TEST);
        c.glDepthFunc(c.GL_LEQUAL);
        c.glDepthMask(c.GL_TRUE);
        c.glDisable(c.GL_CULL_FACE); // カメラが X を反転しているので面の向きは当てにせず、両面とも描く
        c.glEnable(c.GL_BLEND);
        c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);
        c.glUseProgram(s.prog);
        c.glUniformMatrix4fv(c.glGetUniformLocation(s.prog, "u_vp"), 1, c.GL_FALSE, vp);
        c.glUniform1i(c.glGetUniformLocation(s.prog, "u_tex"), 0);
        c.glUniform1i(c.glGetUniformLocation(s.prog, "u_occl"), 0);
        c.glActiveTexture(c.GL_TEXTURE0);
    }

    /// 止まっている部分を MMD と同じく材質の順に(black = 光る所だけの絵)
    fn pass(s: *const Stage, black: bool) void {
        c.glClearColor(0, 0, 0, 1);
        c.glClearDepthf(1);
        c.glClear(c.GL_COLOR_BUFFER_BIT | c.GL_DEPTH_BUFFER_BIT);
        c.glUniform1i(c.glGetUniformLocation(s.prog, "u_black"), @intFromBool(black));
        for (s.mats, s.moving) |mt, mv| {
            if (mv or mt.dif[3] <= 0.001) continue;
            setMat(s.prog, mt, ident);
            c.glDrawElements(c.GL_TRIANGLES, @intCast(mt.count), c.GL_UNSIGNED_INT, @ptrFromInt(@as(usize, mt.first) * 4));
        }
    }
};

// ---------------------------------------------------------------------------
// カメラが動く間(カメラの VMD の付いたダンス): ステージを GPU に載せたまま、毎コマ同じカメラで描く
// ---------------------------------------------------------------------------

var moving_cam: struct {
    stage: ?Stage = null,
    w: c_int = 0,
    h: c_int = 0,
    /// 0 = 4 倍の MSAA、1 = 解いた色と、キャラクターと比べる深度
    fbo: [2]c.GLuint = .{ 0, 0 },
    rbo: [3]c.GLuint = .{ 0, 0, 0 },
    depth: c.GLuint = 0,
} = .{};

/// 踊り始める前(真ん中へ歩いている間)に読んでおく。読めなければ、壁紙は止まった絵のまま流す
pub fn openLive(path: []const u8) void {
    closeLive();
    moving_cam.stage = Stage.load(path, 2048);
    c.glBindVertexArray(0);
}

pub fn closeLive() void {
    const l = &moving_cam;
    if (l.stage) |*s| s.free(false);
    freeLiveTarget();
    l.* = .{};
}

fn freeLiveTarget() void {
    const l = &moving_cam;
    if (l.fbo[0] == 0) return;
    c.glDeleteFramebuffers(2, &l.fbo);
    c.glDeleteRenderbuffers(3, &l.rbo);
    c.glDeleteTextures(1, &l.depth);
    l.fbo = .{ 0, 0 };
}

/// ステージをこのカメラで、いまのサーフェスに描く。返すのは同じカメラの深度(描けなければ null)。
/// shortcut: 光の滲み(addBloom)は CPU で重いので、カメラが動く間は付けない。要るなら GPU のぼかしへ
pub fn drawLive(vp: [16]f32, w: c_int, h: c_int) ?c.GLuint {
    const l = &moving_cam;
    const s = &(l.stage orelse return null);
    if (l.fbo[0] == 0 or l.w != w or l.h != h) {
        freeLiveTarget();
        l.w = w;
        l.h = h;
        c.glGenFramebuffers(2, &l.fbo);
        c.glGenRenderbuffers(3, &l.rbo);
        l.depth = depthTex(w, h);
        c.glBindRenderbuffer(c.GL_RENDERBUFFER, l.rbo[0]);
        c.glRenderbufferStorageMultisample(c.GL_RENDERBUFFER, 4, c.GL_RGBA8, w, h);
        c.glBindRenderbuffer(c.GL_RENDERBUFFER, l.rbo[1]);
        c.glRenderbufferStorageMultisample(c.GL_RENDERBUFFER, 4, c.GL_DEPTH_COMPONENT24, w, h);
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, l.fbo[0]);
        c.glFramebufferRenderbuffer(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_RENDERBUFFER, l.rbo[0]);
        c.glFramebufferRenderbuffer(c.GL_FRAMEBUFFER, c.GL_DEPTH_ATTACHMENT, c.GL_RENDERBUFFER, l.rbo[1]);
        c.glBindRenderbuffer(c.GL_RENDERBUFFER, l.rbo[2]);
        c.glRenderbufferStorage(c.GL_RENDERBUFFER, c.GL_RGBA8, w, h);
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, l.fbo[1]);
        c.glFramebufferRenderbuffer(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_RENDERBUFFER, l.rbo[2]);
        c.glFramebufferTexture2D(c.GL_FRAMEBUFFER, c.GL_DEPTH_ATTACHMENT, c.GL_TEXTURE_2D, l.depth, 0);
        if (c.glCheckFramebufferStatus(c.GL_FRAMEBUFFER) != c.GL_FRAMEBUFFER_COMPLETE) {
            c.glBindFramebuffer(c.GL_FRAMEBUFFER, 0);
            closeLive();
            return null;
        }
    }
    c.glBindFramebuffer(c.GL_FRAMEBUFFER, l.fbo[0]);
    s.begin(w, h, &vp);
    s.pass(false);
    c.glDisable(c.GL_DEPTH_TEST);
    c.glBindVertexArray(0);
    c.glBindFramebuffer(c.GL_READ_FRAMEBUFFER, l.fbo[0]);
    c.glBindFramebuffer(c.GL_DRAW_FRAMEBUFFER, l.fbo[1]);
    c.glBlitFramebuffer(0, 0, w, h, 0, 0, w, h, c.GL_COLOR_BUFFER_BIT | c.GL_DEPTH_BUFFER_BIT, c.GL_NEAREST);
    c.glBindFramebuffer(c.GL_READ_FRAMEBUFFER, l.fbo[1]);
    c.glBindFramebuffer(c.GL_DRAW_FRAMEBUFFER, 0);
    c.glBlitFramebuffer(0, 0, w, h, 0, 0, w, h, c.GL_COLOR_BUFFER_BIT, c.GL_NEAREST);
    c.glBindFramebuffer(c.GL_FRAMEBUFFER, 0);
    return l.depth;
}

/// キャラクターの描画が読む深度のテクスチャ
fn depthTex(w: c_int, h: c_int) c.GLuint {
    var t: c.GLuint = 0;
    c.glGenTextures(1, &t);
    c.glBindTexture(c.GL_TEXTURE_2D, t);
    c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_DEPTH_COMPONENT24, w, h, 0, c.GL_DEPTH_COMPONENT, c.GL_UNSIGNED_INT, null);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_NEAREST);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_NEAREST);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
    return t;
}

/// ステージを w×h に描いて、上から下の順の RGBA を返す(malloc。stbi_image_free で手放す)。GL は呼ぶ側で current にしておく
/// depth: 同じカメラの深度のテクスチャ(キャラクターを木などの後ろに隠すため。手放すのは呼ぶ側。作れなければ 0)。
/// 動く部分(雲・パーティクル)は絵にも深度にも入れず、drawMotion で毎コマ重ねる
pub fn render(path_in: []const u8, w: c_int, h: c_int, vp: [16]f32, depth: *c.GLuint) ?[*]u8 {
    depth.* = 0;
    release();
    const a = std.heap.c_allocator;
    var s = Stage.load(path_in, MAX_TEX) orelse return null;
    var kept = false;
    defer s.free(kept);
    buildGround(&s.m);

    // 描く先: 4 倍の MSAA に描いてから、普通のフレームバッファへ解いて読む
    var fbo: [2]c.GLuint = .{ 0, 0 };
    var rbo: [3]c.GLuint = .{ 0, 0, 0 };
    c.glGenFramebuffers(2, &fbo);
    defer c.glDeleteFramebuffers(2, &fbo);
    c.glGenRenderbuffers(3, &rbo);
    defer c.glDeleteRenderbuffers(3, &rbo);
    c.glBindRenderbuffer(c.GL_RENDERBUFFER, rbo[0]);
    c.glRenderbufferStorageMultisample(c.GL_RENDERBUFFER, 4, c.GL_RGBA8, w, h);
    c.glBindRenderbuffer(c.GL_RENDERBUFFER, rbo[1]);
    c.glRenderbufferStorageMultisample(c.GL_RENDERBUFFER, 4, c.GL_DEPTH_COMPONENT24, w, h);
    c.glBindFramebuffer(c.GL_FRAMEBUFFER, fbo[0]);
    c.glFramebufferRenderbuffer(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_RENDERBUFFER, rbo[0]);
    c.glFramebufferRenderbuffer(c.GL_FRAMEBUFFER, c.GL_DEPTH_ATTACHMENT, c.GL_RENDERBUFFER, rbo[1]);
    c.glBindRenderbuffer(c.GL_RENDERBUFFER, rbo[2]);
    c.glRenderbufferStorage(c.GL_RENDERBUFFER, c.GL_RGBA8, w, h);
    c.glBindFramebuffer(c.GL_FRAMEBUFFER, fbo[1]);
    c.glFramebufferRenderbuffer(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_RENDERBUFFER, rbo[2]);
    c.glBindFramebuffer(c.GL_FRAMEBUFFER, fbo[0]);
    defer {
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, 0);
        c.glBindVertexArray(0);
        c.glDisable(c.GL_DEPTH_TEST);
    }
    if (c.glCheckFramebufferStatus(c.GL_FRAMEBUFFER) != c.GL_FRAMEBUFFER_COMPLETE) return null;
    s.begin(w, h, &vp);
    const n: usize = @intCast(w * h * 4);
    const Pass = struct {
        fn read(fb: [2]c.GLuint, ww: c_int, hh: c_int, dst: [*]u8) void {
            c.glBindFramebuffer(c.GL_READ_FRAMEBUFFER, fb[0]);
            c.glBindFramebuffer(c.GL_DRAW_FRAMEBUFFER, fb[1]);
            c.glBlitFramebuffer(0, 0, ww, hh, 0, 0, ww, hh, c.GL_COLOR_BUFFER_BIT, c.GL_NEAREST);
            c.glBindFramebuffer(c.GL_FRAMEBUFFER, fb[1]);
            c.glReadPixels(0, 0, ww, hh, c.GL_RGBA, c.GL_UNSIGNED_BYTE, dst);
            c.glBindFramebuffer(c.GL_FRAMEBUFFER, fb[0]);
        }
    };
    const out: [*]u8 = @ptrCast(std.c.malloc(n) orelse return null);
    s.pass(false);
    Pass.read(fbo, w, h, out);
    // 光る所(止まっている部分の太陽など)の滲み
    var any_glow = false;
    for (s.mats, s.moving) |mt, mv| any_glow = any_glow or (!mv and mt.emit > 0);
    if (any_glow) if (a.alloc(u8, n)) |glow| {
        defer a.free(glow);
        s.pass(true);
        Pass.read(fbo, w, h, glow.ptr);
        addBloom(a, out, glow, @intCast(w), @intCast(h));
    } else |_| {};

    // 深度だけをもう 1 回(MSAA の深度は読めないので、普通のテクスチャへ)。透明な所(葉の隙間など)は深度を書かない
    {
        const dt = depthTex(w, h);
        var df: c.GLuint = 0;
        c.glGenFramebuffers(1, &df);
        defer c.glDeleteFramebuffers(1, &df);
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, df);
        c.glFramebufferTexture2D(c.GL_FRAMEBUFFER, c.GL_DEPTH_ATTACHMENT, c.GL_TEXTURE_2D, dt, 0);
        const none = [_]c.GLenum{c.GL_NONE};
        c.glDrawBuffers(1, &none);
        if (c.glCheckFramebufferStatus(c.GL_FRAMEBUFFER) == c.GL_FRAMEBUFFER_COMPLETE) {
            c.glClear(c.GL_DEPTH_BUFFER_BIT);
            c.glUniform1i(c.glGetUniformLocation(s.prog, "u_black"), 0);
            for (s.mats, s.moving) |mt, mv| {
                if (mv or mt.dif[3] <= 0.001) continue;
                var opaque_mt = mt;
                opaque_mt.dif[3] = @max(mt.dif[3], 0.5) * 25; // 半透明でも、見えている所は隠す
                setMat(s.prog, opaque_mt, ident);
                c.glDrawElements(c.GL_TRIANGLES, @intCast(mt.count), c.GL_UNSIGNED_INT, @ptrFromInt(@as(usize, mt.first) * 4));
            }
            depth.* = dt;
        } else c.glDeleteTextures(1, &dt);
    }

    // GL は下から上の順なので、上下を入れ替える
    const row: usize = @intCast(w * 4);
    if (a.alloc(u8, row)) |tmp| {
        defer a.free(tmp);
        var y: usize = 0;
        const hh: usize = @intCast(h);
        while (y < hh / 2) : (y += 1) {
            const top = out[y * row ..][0..row];
            const bot = out[(hh - 1 - y) * row ..][0..row];
            @memcpy(tmp, top);
            @memcpy(top, bot);
            @memcpy(bot, tmp);
        }
    } else |_| {}
    for (0..@as(usize, @intCast(w * h))) |i| out[i * 4 + 3] = 255; // 壁紙は不透明

    // 動く部分: その頂点だけの小さな配列にして残す(毎コマ描く)
    if (s.n_moving > 0) kept = keepMoving(a, &s, vp);
    saveThumb(path_in, out[0..n], w, h);
    log.info("ステージ: {s}(頂点 {d}・材質 {d}・動く材質 {d}・{d}×{d})", .{ std.fs.path.basename(path_in), s.m.pos.len, s.mats.len, s.n_moving, w, h });
    return out;
}

fn keepMoving(a: std.mem.Allocator, s: *const Stage, vp: [16]f32) bool {
    const m = &s.m;
    const verts = interleave(a, m) orelse return false;
    defer a.free(verts);
    var remap = std.AutoHashMap(u32, u32).init(a);
    defer remap.deinit();
    var vs = std.ArrayList(f32).init(a);
    defer vs.deinit();
    var ix = std.ArrayList(u32).init(a);
    defer ix.deinit();
    var kept = std.ArrayList(Mat).init(a);
    defer kept.deinit();
    var texs = std.ArrayList(c.GLuint).init(a);
    defer texs.deinit();
    for (s.mats, s.moving) |mt, mv| {
        if (!mv) continue;
        var d = mt;
        d.first = @intCast(ix.items.len);
        for (m.indices[mt.first .. mt.first + mt.count]) |v| {
            const g = remap.getOrPut(v) catch return false;
            if (!g.found_existing) {
                g.value_ptr.* = @intCast(vs.items.len / 8);
                vs.appendSlice(verts[@as(usize, v) * 8 ..][0..8]) catch return false;
            }
            ix.append(g.value_ptr.*) catch return false;
        }
        kept.append(d) catch return false;
        if (mt.tex != 0 and std.mem.indexOfScalar(c.GLuint, texs.items, mt.tex) == null) texs.append(mt.tex) catch {};
    }
    c.glGenVertexArrays(1, &live.vao);
    c.glGenBuffers(2, &live.bufs);
    c.glBindVertexArray(live.vao);
    c.glBindBuffer(c.GL_ARRAY_BUFFER, live.bufs[0]);
    c.glBufferData(c.GL_ARRAY_BUFFER, @intCast(vs.items.len * 4), vs.items.ptr, c.GL_STATIC_DRAW);
    c.glBindBuffer(c.GL_ELEMENT_ARRAY_BUFFER, live.bufs[1]);
    c.glBufferData(c.GL_ELEMENT_ARRAY_BUFFER, @intCast(ix.items.len * 4), ix.items.ptr, c.GL_STATIC_DRAW);
    bindAttribs();
    c.glBindVertexArray(0);
    live.prog = s.prog;
    live.vp = vp;
    live.mats = std.heap.c_allocator.dupe(Mat, kept.items) catch &.{};
    live.texs = std.heap.c_allocator.dupe(c.GLuint, texs.items) catch &.{};
    return true;
}
