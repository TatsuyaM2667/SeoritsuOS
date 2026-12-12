// PV キットの歌詞・飾りを、踊っているキャラクターの手前に重ねる。
// 動画は ame-pvkit が作ったもの(上の半分が不透明度を掛けた色、下の半分が不透明度)。踊りと同じ時計に合わせて流す
const std = @import("std");
const c = @import("../c.zig");
const gfx = @import("../gfx/gfx.zig");
const loop = @import("../platform/loop.zig");
const character = @import("character.zig");
const video = @import("video.zig");
const App = @import("../core/app.zig").App;

/// ダンスのフォルダの中での名前
pub const FILE = "ame-pv.mp4";

var player: ?*video.Player = null;
/// 開いた(開けなかったときも)動画。同じものを毎コマ開き直さない
var opened: [1024]u8 = undefined;
var opened_len: usize = 0;
var paused = false;
var prog: c.GLuint = 0;

const fs =
    \\#version 300 es
    \\precision highp float;
    \\in vec2 v_uv; out vec4 o;
    \\uniform sampler2D u_tex; uniform vec2 u_fit; uniform float u_px;
    \\vec4 at(vec2 p) {
    \\  float y = clamp(p.y, u_px, 1.0 - u_px) * 0.5;
    \\  float a = max(texture(u_tex, vec2(p.x, y + 0.5)).r - 0.02, 0.0) / 0.98;
    \\  return vec4(min(texture(u_tex, vec2(p.x, y)).rgb, vec3(a)), a);
    \\}
    \\void main() {
    \\  vec2 p = (vec2(v_uv.x, 1.0 - v_uv.y) - 0.5) * u_fit + 0.5;
    \\  vec2 q = clamp(p, 0.0, 1.0);
    \\  if (p == q) { o = at(p); return; }
    \\  // 画面と動画の縦横比が違うときの余り: 画面いっぱいの塗り(暗転など)だけを広げる。文字は角まで届かない
    \\  vec4 a = at(vec2(q.x == p.x ? 0.002 : q.x, q.y == p.y ? 0.0 : q.y));
    \\  vec4 b = at(vec2(q.x == p.x ? 0.998 : q.x, q.y == p.y ? 1.0 : q.y));
    \\  o = a.a < b.a ? a : b;
    \\}
;

/// 壁紙の描画から、キャラクターのすぐあとに毎コマ呼ぶ(踊っていなければ片付ける)
pub fn draw(app: *App, w: c_int, h: c_int) void {
    const now = character.pvNow() orelse return close(app);
    if (!std.mem.eql(u8, opened[0..opened_len], now.path)) {
        close(app);
        opened_len = @min(now.path.len, opened.len);
        @memcpy(opened[0..opened_len], now.path[0..opened_len]);
        player = video.Player.create(app.alloc, now.path, w, h * 2);
        if (player) |p| {
            paused = true; // 真ん中へ歩いている間に開いておく
            p.setPaused(true);
            app.loop.add(p.pipe_r, c.EPOLLIN, p, onVideo) catch {};
        } else std.log.warn("PV を重ねられません: {s}", .{video.last_error});
    }
    const p = player orelse return;
    if (p.failed) {
        std.log.warn("PV を重ねられません: {s}", .{video.last_error});
        return drop(app);
    }
    const sec = now.sec orelse return;
    if (paused) p.setPaused(false);
    paused = false;
    const on = p.follow(sec);
    p.render();
    if (!on or p.tex == 0) return;

    if (prog == 0) prog = gfx.program(gfx.fs_vs, fs) catch return;
    const sw: f32 = @floatFromInt(w);
    const sh: f32 = @floatFromInt(h);
    const vw: f32 = @floatFromInt(p.w);
    const vh: f32 = @as(f32, @floatFromInt(p.h)) / 2;
    const k = @min(sw / vw, sh / vh); // 歌詞が切れないように、全体が入る大きさで
    c.glBindFramebuffer(c.GL_FRAMEBUFFER, 0);
    c.glViewport(0, 0, w, h);
    c.glEnable(c.GL_BLEND);
    c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);
    c.glBindVertexArray(app.gpu.empty_vao);
    c.glUseProgram(prog);
    c.glActiveTexture(c.GL_TEXTURE0);
    c.glBindTexture(c.GL_TEXTURE_2D, p.tex);
    c.glUniform1i(c.glGetUniformLocation(prog, "u_tex"), 0);
    c.glUniform2f(c.glGetUniformLocation(prog, "u_fit"), sw / (vw * k), sh / (vh * k));
    c.glUniform1f(c.glGetUniformLocation(prog, "u_px"), 1.5 / vh);
    c.glDrawArrays(c.GL_TRIANGLES, 0, 3);
}

fn close(app: *App) void {
    drop(app);
    opened_len = 0;
}

fn drop(app: *App) void {
    const p = player orelse return;
    app.loop.remove(p.pipe_r);
    p.destroy(app.alloc);
    player = null;
}

/// 描き直しは踊り(毎コマ)に任せ、ここでは mpv の通知を受け取るだけ
fn onVideo(ctx: *anyopaque, _: c_int, _: u32) void {
    const p: *video.Player = @ptrCast(@alignCast(ctx));
    _ = p.pump();
    // 描かれないうちに踊り終えた(窓で覆われているなど): 止めておき、次に描くときに片付ける
    if (character.pvNow() == null and !paused) {
        paused = true;
        p.setPaused(true);
    }
}
