// 壁紙: background レイヤーの全画面サーフェス。
//
// シーン(オーロラ / 雨 / 画像)を出力解像度 × scale の FBO に描き、それを拡大表示する。
// 同時にそのシーンからブラー段を作り、各パネルのガラスが「真後ろの壁紙」をサンプルできるようにする。
//
// 省電力: ライブ壁紙はフレームコールバックを毎回は要求せず、timerfd で設定 FPS ごとに1回だけ
// 描く。AC 電源から外れたら battery-fps に落とし、解像度も 3/4 にする。画像壁紙は
// 切り替えのトランジション中しか描かないので待機時の負荷は 0。
const std = @import("std");
const c = @import("../c.zig");
const anim = @import("../gfx/anim.zig");
const Color = anim.Color;
const Spring = anim.Spring;
const gfx = @import("../gfx/gfx.zig");
const pixels = @import("ame_lib").pixels;
const theme = @import("../gfx/theme.zig");
const character = @import("character.zig");
const ops = @import("ops.zig");
const opsflip = @import("opsflip.zig");
const scene = @import("scene.zig");
const appmod = @import("../core/app.zig");
const App = appmod.App;
const Output = appmod.Output;
const cfgmod = @import("ame_lib").config;
const surface = @import("../core/surface.zig");
const Surface = surface.Surface;
const loop = @import("../platform/loop.zig");
const video = @import("video.zig");

/// 壁紙の失敗の通知を最後に出した時刻(出力ごとに重ねて出さない)
var last_fail_ms: u64 = 0;

pub const Image = struct {
    tex: c.GLuint = 0,
    w: f32 = 0,
    h: f32 = 0,
};

pub const Wallpaper = struct {
    app: *App,
    out: *Output,
    surf: *Surface,
    timer: loop.Timer,
    /// libmpv の再生開始を見張る(最初のコマが出なければ ffmpeg へ)
    watch: loop.Timer,
    mode: cfgmod.WallMode,
    prev_mode: cfgmod.WallMode,
    img: Image = .{},
    prev_img: Image = .{},
    trans: Spring = Spring.init(1, 1.6, 1.0),
    /// ピッカーなどで本人が切り替えた(失敗したら通知する。起動時の復元では通知しない)
    user_switch: bool = false,
    /// 時間は「描いた分だけ」進める(止めている間に時間が飛ばないように)
    scene_time: f32 = 0,
    last_ms: u64 = 0,
    first_frames: u8 = 0,
    /// 前に壁紙のシーンを描いた大きさ(キャラクターだけが動くときは、同じ大きさなら壁紙を描き直さない)
    last_pw: c_int = 0,
    last_ph: c_int = 0,
    /// ログイン画面(SDDM)用に、ぼかした壁紙を書き出す(起動時と壁紙を変えたとき。sddmshare.zig)
    sddm_pending: bool = true,
    /// 切り替え演出(0=波紋 1=円 2=斜めワイプ 3=短冊)と円の中心(uv、下が 0)
    fx: c_int = 0,
    /// 表示中の画像のパス(ピッカーで「いまの壁紙」を選ぶため)
    img_path: [512]u8 = undefined,
    img_path_len: usize = 0,
    /// 壁紙が MMD のステージ(scene.zig)のとき: 描いたときのカメラと大きさ(変わったら描き直す)
    stage_key: ?u64 = null,
    /// カメラのモーションのために、ステージを GPU に載せているか(scene.openLive)
    stage_live: bool = false,
    fx_origin: [2]f32 = .{ 0.5, 0.5 },
    /// タイル・全画面の窓で覆われている(WM が決める)。覆われている間は動画・オーロラを止める(GPU を窓に回す)
    covered: bool = false,
    /// 動画・GIF の壁紙(mode == .video)。切り替え中は前の動画を prev_player に残す(前のコマを表示し続けるため)
    player: ?*video.Player = null,
    prev_player: ?*video.Player = null,
    /// 動画の最初のコマから配色を作ったか
    /// 動画をタイマーの間隔で描いているか(videoSlowed。onVideo が切り替える)
    video_slow: bool = false,
    /// 動画のコマだけで描いているか(videoLeads)。タイマーは止めてある
    video_leads: bool = false,
    video_scheme_done: bool = false,

    pub fn create(app: *App, out: *Output) !*Wallpaper {
        const self = try app.alloc.create(Wallpaper);
        self.* = .{
            .app = app,
            .out = out,
            .surf = undefined,
            .timer = try loop.Timer.init(),
            .watch = try loop.Timer.init(),
            .mode = app.cfg.wall_mode,
            .prev_mode = app.cfg.wall_mode,
        };
        const all = c.ZWLR_LAYER_SURFACE_V1_ANCHOR_TOP | c.ZWLR_LAYER_SURFACE_V1_ANCHOR_BOTTOM |
            c.ZWLR_LAYER_SURFACE_V1_ANCHOR_LEFT | c.ZWLR_LAYER_SURFACE_V1_ANCHOR_RIGHT;
        self.surf = try Surface.createLayer(app, .{ .ctx = self, .draw = draw, .configured = configured, .pointer = pointer }, .{
            .layer = c.ZWLR_LAYER_SHELL_V1_LAYER_BACKGROUND,
            .anchor = all,
            .exclusive = -1, // バーの排他領域を無視して全面を覆う
            .namespace = "ame-wallpaper",
            .output = out.wl,
        });
        self.surf.output = out;
        // 壁紙もカーソルの動きを受ける(島の目がデスクトップの上のカーソルを見るため)。押しても何もしない
        try app.loop.add(self.timer.fd, c.EPOLLIN, self, onTimer);
        try app.loop.add(self.watch.fd, c.EPOLLIN, self, onWatch);
        // ピッカーで最後に選んだ壁紙があればそれを優先(再起動・再ログイン後も保つ)
        var sb: [600]u8 = undefined;
        if (loadSaved(&sb)) |saved| {
            self.mode = saved.mode;
            self.prev_mode = saved.mode;
            if (saved.mode == .image or saved.mode == .video) self.loadMedia(saved.path);
        } else if (self.mode == .image or self.mode == .video) self.loadMedia(app.cfg.wall_image.get());
        self.updateTimer();
        return self;
    }

    pub fn destroy(self: *Wallpaper) void {
        self.dropPlayers();
        self.app.loop.remove(self.timer.fd);
        _ = c.close(self.timer.fd);
        self.app.loop.remove(self.watch.fd);
        _ = c.close(self.watch.fd);
        self.surf.destroy();
        self.app.alloc.destroy(self);
    }

    fn configured(ctx: *anyopaque, s: *Surface) void {
        const self: *Wallpaper = @ptrCast(@alignCast(ctx));
        // 全面サーフェスのサイズ = 出力の論理サイズ
        self.out.width = s.width;
        self.out.height = s.height;
        if (self.out.bar) |b| b.surf.schedule();
    }

    fn wallAnimated(self: *Wallpaper) bool {
        // 動画は mpv から「新しいコマ」の通知が来たときだけ描くので、タイマーは使わない
        // 作戦空間(朱鏡)の間は、ふだんの壁紙に関係なく水鏡の裏側の世界(灯が揺れる)
        if (opsflip.palette() or opsflip.moving()) return !self.covered;
        return self.app.cfg.wall_animate and self.mode != .image and self.mode != .video and !self.covered;
    }

    fn animated(self: *Wallpaper) bool {
        // ステージの雲などが動く間も描き続ける(止まっている所の絵とぼかしは使い回す)
        return self.wallAnimated() or self.charVisible() or self.opsVisible() or self.stageMoving() or self.videoSlowed();
    }

    /// バッテリーの間は、30 コマより速い動画をタイマーの間隔(fps)で描く。間のコマは mpv が飛ばすので、動画の速さは変わらない
    fn videoSlowed(self: *Wallpaper) bool {
        const p = self.player orelse return false;
        return self.mode == .video and p.fps > 35 and !self.app.sys.battery.on_ac and !self.covered;
    }

    /// 動画のコマだけで、キャラクターも足りる速さで描けるか。タイマーも使うと、動画のコマと互い違いになって
    /// 倍近く描く(電池・30 コマの動画で毎秒 49 回、間隔も不ぞろい)
    fn videoLeads(self: *Wallpaper) bool {
        const p = self.player orelse return false;
        return self.mode == .video and !self.videoSlowed() and !self.opsVisible() and !self.stageMoving() and p.fps + 1 >= self.fps();
    }

    fn stageMoving(self: *Wallpaper) bool {
        return self.stage_key != null and scene.hasMotion() and self.app.cfg.wall_animate and !self.covered;
    }

    /// この出力でキャラクター(character.zig)を描くか。全画面の窓で覆われている間は描かない
    fn charVisible(self: *Wallpaper) bool {
        return !self.covered and !ops.visibleOn(self.out) and character.visibleOn(self.app, self.out);
    }

    /// オペレーションスペース(ops.zig)を描くか。そのワークスペースにいて、全画面の窓で覆われていないとき
    fn opsVisible(self: *Wallpaper) bool {
        return !self.covered and ops.visibleOn(self.out);
    }

    /// ワークスペースが変わった・モデルを選び直した: キャラクターを描き始める・やめる
    /// 壁紙の上のキャラクターへのクリック・ホバー(会釈する・首をかしげる)
    fn pointer(ctx: *anyopaque, _: *Surface, ev: surface.PointerEvent) void {
        const self: *Wallpaper = @ptrCast(@alignCast(ctx));
        if (self.opsVisible()) return ops.pointer(self.app, ev);
        character.pointerEvent(self.app, self.out, ev.kind, ev.x, ev.y);
    }

    pub fn characterChanged(self: *Wallpaper) void {
        if (!self.charVisible()) character.release(self.out);
        self.updateTimer();
        self.surf.schedule();
    }

    fn fps(self: *Wallpaper) f32 {
        const cfg = &self.app.cfg;
        const on_ac = self.app.sys.battery.on_ac;
        // 出力のリフレッシュレートを超えて描いても見えないので上限にする
        // refresh=0 は「不明」(ヘッドレス等)。60Hz とみなす。
        const refresh: f32 = if (self.out.refresh_mhz <= 0) 60 else @as(f32, @floatFromInt(self.out.refresh_mhz)) / 1000.0;
        const want = if (on_ac) cfg.wall_fps else cfg.wall_battery_fps;
        // キャラクターがいる間はバッテリーでも 30 を下回らない(12 では動きがカクカクして、震えて見える)
        return @min(if (self.charVisible() or self.opsVisible() or self.videoSlowed()) @max(want, 30) else want, refresh);
    }

    fn updateTimer(self: *Wallpaper) void {
        self.video_leads = self.videoLeads();
        if (self.animated() and !self.video_leads) {
            const ms: u64 = @intFromFloat(1000.0 / self.fps());
            self.timer.arm(ms, ms);
        } else {
            self.timer.disarm();
        }
    }

    /// 窓で覆われた / 見えるようになった(wm.zig)。ロック中は壁紙が見えるので止めない
    pub fn setCovered(self: *Wallpaper, covered_in: bool) void {
        const covered = covered_in and !self.app.lock.locked;
        if (covered == self.covered) return;
        self.covered = covered;
        if (self.player) |p| p.setPaused(covered);
        self.updateTimer();
        if (!covered) self.surf.schedule();
    }

    pub fn powerChanged(self: *Wallpaper) void {
        self.updateTimer();
        self.surf.schedule();
    }

    pub fn configChanged(self: *Wallpaper, old: *const cfgmod.Config) void {
        const cfg = &self.app.cfg;
        if (old.wall_mode != cfg.wall_mode or !std.mem.eql(u8, old.wall_image.get(), cfg.wall_image.get())) {
            self.switchTo(cfg.wall_mode, cfg.wall_image.get());
        }
        self.updateTimer();
        self.surf.schedule();
    }

    /// 壁紙を切り替える(波紋トランジション付き)
    pub fn switchTo(self: *Wallpaper, mode: cfgmod.WallMode, image_path: []const u8) void {
        self.switchFx(mode, image_path, 0, .{ 0.5, 0.5 });
    }

    /// 演出を指定して切り替える(fx < 0 なら円・斜めワイプ・短冊からランダム)。origin は出力上の uv。
    pub fn switchFx(self: *Wallpaper, mode: cfgmod.WallMode, image_path: []const u8, fx: c_int, origin: [2]f32) void {
        self.sddm_pending = true;
        self.fx = if (fx >= 0) fx else @intCast(1 + @mod(loop.nowMs() / 7, 3));
        self.fx_origin = .{ origin[0], 1 - origin[1] };
        // 円の演出は時間をかけた方が映えるので応答を遅めに
        self.trans.response = if (self.fx == 0) 1.6 else 1.25;
        // 前の画像テクスチャは捨てる(トランジション中なら途中のものも)
        self.dropPrev();
        self.prev_img = self.img;
        self.img = .{};
        self.prev_player = self.player;
        self.player = null;
        self.prev_mode = self.mode;
        self.mode = mode;
        self.user_switch = true;
        if (mode == .image or mode == .video) self.loadMedia(image_path) else theme.setWallScheme(self.app, null);
        if ((mode == .image or mode == .video) and self.mode == .aurora) self.reportFail(image_path);
        self.trans.snap(0);
        self.trans.set(1);
        self.last_ms = 0;
        self.updateTimer();
        self.surf.schedule();
    }

    /// 画像か動画(GIF・MP4 等)かを拡張子で見分けて読み込む
    fn loadMedia(self: *Wallpaper, path_in: []const u8) void {
        if (!video.isVideoPath(path_in)) {
            self.mode = .image;
            self.loadImage(path_in);
            return;
        }
        var buf: [600]u8 = undefined;
        const path = if (std.mem.startsWith(u8, path_in, "~/"))
            std.fmt.bufPrint(&buf, "{s}/{s}", .{ std.posix.getenv("HOME") orelse "", path_in[2..] }) catch return
        else
            path_in;
        self.img_path_len = @min(path_in.len, self.img_path.len);
        @memcpy(self.img_path[0..self.img_path_len], path_in[0..self.img_path_len]);
        const app = self.app;
        app.gpu.makeCurrent(self.surf.egl_surf);
        const sz = self.out.logicalSize();
        const sc: i32 = @max(self.out.scale, 1);
        const max_w: c_int = @intCast(@as(i32, @intCast(sz[0])) * sc);
        const max_h: c_int = @intCast(@as(i32, @intCast(sz[1])) * sc);
        // libmpv → 使えなければ ffmpeg(AME_VIDEO_BACKEND=ffmpeg で ffmpeg に固定)
        const force_ff = if (std.posix.getenv("AME_VIDEO_BACKEND")) |b| std.mem.eql(u8, b, "ffmpeg") else false;
        const player = (if (force_ff) null else video.Player.create(app.alloc, path, max_w, max_h)) orelse
            video.Player.createFfmpeg(app.alloc, path, max_w, max_h);
        if (player) |p| {
            self.player = p;
            if (self.covered) p.setPaused(true);
            self.mode = .video;
            self.video_scheme_done = false;
            app.loop.add(p.pipe_r, c.EPOLLIN, self, onVideo) catch {};
            if (p.ff == null) self.watch.arm(5000, 0);
            return;
        }
        // libmpv が無い: GIF なら 1 コマ目を静止画として使う
        if (std.ascii.endsWithIgnoreCase(path, ".gif")) {
            self.mode = .image;
            self.loadImage(path_in);
        } else {
            std.log.warn("動画の壁紙を再生できません: {s}(オーロラにフォールバック)", .{path});
            self.mode = .aurora;
        }
    }

    fn onVideo(ctx: *anyopaque, fd: c_int, _: u32) void {
        const self: *Wallpaper = @ptrCast(@alignCast(ctx));
        for ([_]?*video.Player{ self.player, self.prev_player }) |pp| if (pp) |p| if (p.pipe_r == fd) {
            const redraw = p.pump();
            if (p.failed and self.player == p and self.mode == .video) {
                self.videoFailed(p);
                return;
            }
            if (redraw) {
                // 動画の速さが分かった・電源が変わった: 描くきっかけ(タイマーか、動画のコマか)を切り替える
                if (self.videoSlowed() != self.video_slow or self.videoLeads() != self.video_leads) {
                    self.video_slow = self.videoSlowed();
                    self.updateTimer();
                }
                if (!self.video_slow) self.surf.schedule();
                // ロック中は壁紙のサーフェスが隠れて描かれないので、ロック画面に描き直してもらう(動画が止まらない)
                if (self.app.lock.locked) self.app.lock.scheduleAll();
            }
        };
    }

    /// 今の動画を再生できなかった: libmpv なら ffmpeg で読み直し、ffmpeg でもだめならオーロラに戻して知らせる
    fn videoFailed(self: *Wallpaper, p: *video.Player) void {
        const app = self.app;
        self.watch.disarm();
        const path = self.img_path[0..self.img_path_len];
        if (p.ff == null) {
            var buf: [600]u8 = undefined;
            const full = if (std.mem.startsWith(u8, path, "~/"))
                std.fmt.bufPrint(&buf, "{s}/{s}", .{ std.posix.getenv("HOME") orelse "", path[2..] }) catch path
            else
                path;
            const mw = p.max_w;
            const mh = p.max_h;
            app.loop.remove(p.pipe_r);
            app.gpu.makeCurrent(self.surf.egl_surf);
            p.destroy(app.alloc);
            self.player = null;
            if (video.Player.createFfmpeg(app.alloc, full, mw, mh)) |np| {
                std.log.info("壁紙の動画を ffmpeg で再生し直します", .{});
                self.player = np;
                self.updateTimer();
                app.loop.add(np.pipe_r, c.EPOLLIN, self, onVideo) catch {};
                self.surf.schedule();
                return;
            }
        } else {
            // 終わったパイプは読めるままなので、すぐ外して片付ける(残すとイベントループが空回りする)
            app.loop.remove(p.pipe_r);
            app.gpu.makeCurrent(self.surf.egl_surf);
            p.destroy(app.alloc);
            self.player = null;
        }
        self.mode = .aurora;
        self.updateTimer();
        theme.setWallScheme(app, null);
        self.reportFail(path);
        self.surf.schedule();
    }

    /// libmpv で始めて 5 秒たっても最初のコマが出ない(GPU の描画が使えないなど): ffmpeg に切り替える
    fn onWatch(ctx: *anyopaque, _: c_int, _: u32) void {
        const self: *Wallpaper = @ptrCast(@alignCast(ctx));
        self.watch.ack();
        const p = self.player orelse return;
        if (self.mode != .video or p.ff != null or p.tex != 0) return;
        std.log.warn("libmpv で 5 秒たっても動画が出ないため ffmpeg に切り替えます", .{});
        self.videoFailed(p);
    }

    /// 切り替え前の壁紙(画像テクスチャまたは動画)を捨てる
    fn dropPrev(self: *Wallpaper) void {
        if (self.prev_player) |p| {
            self.app.loop.remove(p.pipe_r);
            p.destroy(self.app.alloc);
            self.prev_player = null;
        } else if (self.prev_img.tex != 0 and self.prev_img.tex != self.img.tex) {
            c.glDeleteTextures(1, &self.prev_img.tex);
        }
        self.prev_img = .{};
    }

    fn dropPlayers(self: *Wallpaper) void {
        self.dropPrev();
        if (self.player) |p| {
            self.app.loop.remove(p.pipe_r);
            p.destroy(self.app.alloc);
            self.player = null;
        }
    }

    /// 動画の最初のコマから配色を作る(1 回だけ、FBO から読み戻す)
    fn videoScheme(self: *Wallpaper, p: *video.Player) void {
        const w = p.w;
        const h = p.h;
        if (w <= 0 or h <= 0) return;
        const px = self.app.alloc.alloc(u8, @intCast(w * h * 4)) catch return;
        defer self.app.alloc.free(px);
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, p.fbo);
        c.glReadPixels(0, 0, w, h, c.GL_RGBA, c.GL_UNSIGNED_BYTE, px.ptr);
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, 0);
        theme.setWallScheme(self.app, theme.schemeFromPixels(px.ptr, w, h));
        self.video_scheme_done = true;
    }

    /// 壁紙を変えられなかったことを知らせる(出力が複数あっても 1 回だけ)
    fn reportFail(self: *Wallpaper, path: []const u8) void {
        if (!self.user_switch) return;
        const now = loop.nowMs();
        if (last_fail_ms != 0 and now -| last_fail_ms < 2000) return;
        last_fail_ms = now;
        theme.flashError(self.app);
        var body: [700]u8 = undefined;
        const reason = if (video.isVideoPath(path)) video.last_error else "画像を読めません";
        const msg = std.fmt.bufPrint(&body, "{s}\n{s}", .{ reason, std.fs.path.basename(path) }) catch reason;
        self.app.notifs.post("SeoritsuOS", "壁紙を変えられませんでした", msg, 0);
    }

    fn loadImage(self: *Wallpaper, path_in: []const u8) void {
        var buf: [600]u8 = undefined;
        // "~/" を展開
        const path = if (std.mem.startsWith(u8, path_in, "~/"))
            std.fmt.bufPrintZ(&buf, "{s}/{s}", .{ std.posix.getenv("HOME") orelse "", path_in[2..] }) catch return
        else
            std.fmt.bufPrintZ(&buf, "{s}", .{path_in}) catch return;
        self.img_path_len = @min(path_in.len, self.img_path.len);
        @memcpy(self.img_path[0..self.img_path_len], path_in[0..self.img_path_len]);
        self.stage_key = null;
        if (self.stage_live) {
            self.app.gpu.makeCurrent(self.surf.egl_surf);
            scene.closeLive();
            self.stage_live = false;
        }
        if (character.stage_depth != 0 or scene.hasMotion()) {
            self.app.gpu.makeCurrent(self.surf.egl_surf);
            scene.release();
            if (character.stage_depth != 0) c.glDeleteTextures(1, &character.stage_depth);
            character.stage_depth = 0;
        }
        character.on_stage = false;
        scene.clearGround();
        if (scene.isStage(path)) return self.loadStage(path);
        var w: c_int = 0;
        var h: c_int = 0;
        var n: c_int = 0;
        const px = c.stbi_load(path.ptr, &w, &h, &n, 4) orelse {
            std.log.warn("壁紙画像を読めません: {s}(オーロラにフォールバック)", .{path});
            self.mode = .aurora;
            return;
        };
        defer c.stbi_image_free(px);
        // 画面より 2 倍以上大きい画像は半分ずつ縮めてから(見た目は同じで、テクスチャのメモリが 1/4 ずつ減る)
        const sz = self.out.logicalSize();
        const sc: c_int = @max(self.out.scale, 1);
        for (0..pixels.halvings(w, h, @as(c_int, @intCast(sz[0])) * sc, @as(c_int, @intCast(sz[1])) * sc)) |_| pixels.halveInPlace(px, &w, &h);
        self.app.gpu.makeCurrent(self.surf.egl_surf);
        self.img = .{ .tex = gfx.uploadImage(px, w, h), .w = @floatFromInt(w), .h = @floatFromInt(h) };
        // 壁紙の色から配色を作る(アクセント・ガラス・文字色が壁紙に合わせて滑らかに変わる)
        theme.setWallScheme(self.app, theme.schemeFromPixels(px, w, h));
    }

    /// MMD のステージ: キャラクターと同じカメラで描いた絵を、画像の壁紙として使う
    fn loadStage(self: *Wallpaper, path: []const u8) void {
        const sz = self.out.logicalSize();
        const sc: c_int = @max(self.out.scale, 1);
        const w: c_int = @as(c_int, @intCast(sz[0])) * sc;
        const h: c_int = @as(c_int, @intCast(sz[1])) * sc;
        self.app.gpu.makeCurrent(self.surf.egl_surf);
        if (character.stage_depth != 0) c.glDeleteTextures(1, &character.stage_depth);
        const px = scene.render(path, w, h, character.stageCamera(self.app, self.out, w, h), &character.stage_depth) orelse {
            std.log.warn("ステージを描けません: {s}(オーロラにフォールバック)", .{path});
            self.mode = .aurora;
            return;
        };
        defer c.stbi_image_free(px);
        self.img = .{ .tex = gfx.uploadImage(px, w, h), .w = @floatFromInt(w), .h = @floatFromInt(h) };
        theme.setWallScheme(self.app, theme.schemeFromPixels(px, w, h));
        self.stage_key = stageKey(self.app, w, h);
        character.on_stage = true;
    }

    fn stageKey(app: *App, w: c_int, h: c_int) u64 {
        return character.cameraKey(app) +% @as(u64, @intCast(w)) *% 65537 +% @as(u64, @intCast(h));
    }

    fn onTimer(ctx: *anyopaque, _: c_int, _: u32) void {
        const self: *Wallpaper = @ptrCast(@alignCast(ctx));
        self.timer.ack();
        self.surf.schedule();
    }

    fn draw(ctx: *anyopaque, s: *Surface, cv: *gfx.Canvas, dt: f32) bool {
        const self: *Wallpaper = @ptrCast(@alignCast(ctx));
        return self.frame(s, dt, true, cv);
    }

    /// ロック画面・ログイン画面の下では壁紙のサーフェスに frame が来ない(描かれない)ので、
    /// ロック画面の描画から壁紙のシーンを進める(オーロラが動き続け、切り替えも最後まで進む)。
    /// 動画もロック画面の描画中に新しいコマを FBO へ描く(EGL の current はロック画面のまま。描き先は FBO なので
    /// 壁紙のサーフェスに切り替えなくてよい)。ホームと同じく動き続ける
    pub fn advanceForLock(self: *Wallpaper, dt: f32) void {
        const s = self.surf;
        _ = self.frame(s, dt, false, null);
        self.out.backdrop.ensureBlur(&self.app.gpu); // ロック画面のガラスがこのコマで使う
    }

    /// 最初の絵が出そろったか(動画なら、最初のコマを描いて配色も作った)。起動アニメがこれを待ってから始まる
    pub fn settled(self: *const Wallpaper) bool {
        return self.first_frames >= 2 and (self.player == null or self.video_scheme_done);
    }

    fn frame(self: *Wallpaper, s: *Surface, dt: f32, to_screen: bool, cv: ?*gfx.Canvas) bool {
        const app = self.app;
        const cfg = &app.cfg;
        const now = loop.nowMs();
        // 時間の進め方: 実時間で進めるが、長く止まっていた分はスキップ
        if (self.last_ms != 0 and self.animated()) {
            const d = @as(f32, @floatFromInt(now - self.last_ms)) / 1000.0;
            self.scene_time += @min(d, 0.25);
        }
        self.last_ms = now;
        const transitioning = self.trans.step(dt);
        // ステージ: キャラクター・大きさ・画面の大きさが変わってカメラが変わったら、描き直す(床を足元に合わせる)
        if (to_screen and !transitioning) if (self.stage_key) |k| {
            const w: c_int = @intCast(s.width * @as(u32, @intCast(s.scale)));
            const h: c_int = @intCast(s.height * @as(u32, @intCast(s.scale)));
            if (k != stageKey(app, w, h)) {
                if (self.img.tex != 0) c.glDeleteTextures(1, &self.img.tex);
                self.img = .{};
                var pb: [600]u8 = undefined;
                const p = pb[0..self.img_path_len];
                @memcpy(p, self.img_path[0..self.img_path_len]);
                self.loadImage(p);
                self.first_frames = 0;
            }
        };

        var scale = cfg.wall_scale;
        if (!app.sys.battery.on_ac) scale *= 0.75;
        // 画像は等倍で(縮小すると細部が潰れる)
        if ((self.mode == .image or self.mode == .video) and !transitioning) scale = 1.0;
        // 動画: 新しいコマを描いてから、そのテクスチャを「画像」としてシーンに渡す
        if (to_screen and (self.player != null or self.prev_player != null)) app.gpu.makeCurrent(s.egl_surf);
        const ops_on = to_screen and self.opsVisible();
        if (ops_on) {
            app.gpu.makeCurrent(s.egl_surf);
            ops.renderVideo(app, self.out);
        }
        const new_frame = (if (self.player) |p| p.frame_ready else false) or self.prev_player != null;
        if (self.player) |p| {
            p.render();
            if (p.tex != 0) {
                self.img = .{ .tex = p.tex, .w = @floatFromInt(p.w), .h = @floatFromInt(p.h) };
                if (!self.video_scheme_done) self.videoScheme(p);
            }
        }
        if (self.prev_player) |p| {
            p.render();
            if (p.tex != 0) self.prev_img = .{ .tex = p.tex, .w = @floatFromInt(p.w), .h = @floatFromInt(p.h) };
        }
        const shader_mode = struct {
            fn f(m: cfgmod.WallMode) c_int {
                return if (m == .video) @intFromEnum(cfgmod.WallMode.image) else @intFromEnum(m);
            }
        }.f;
        const pw: c_int = @intFromFloat(@as(f32, @floatFromInt(s.width * @as(u32, @intCast(s.scale)))) * scale);
        const ph: c_int = @intFromFloat(@as(f32, @floatFromInt(s.height * @as(u32, @intCast(s.scale)))) * scale);
        const char_on = to_screen and self.charVisible();
        // キャラクターだけが動いている(壁紙は止まっている・動画の次のコマがまだ)ときは、前に描いた壁紙とブラーをそのまま使う
        const wall_still = (char_on or ops_on) and !self.wallAnimated() and !transitioning and !new_frame and
            self.first_frames >= 2 and pw == self.last_pw and ph == self.last_ph;
        self.last_pw = pw;
        self.last_ph = ph;
        // 作戦空間「朱鏡」: 地平線を軸に裏返り、映り込みの側の世界(src/desktop/opsflip.zig)
        const fl = opsflip.look();
        const pal = opsflip.palette();
        if (!wall_still) self.out.backdrop.render(&app.gpu, pw, ph, .{
            .time = self.scene_time,
            .mode = if (pal) @intFromEnum(cfgmod.WallMode.world) else shader_mode(self.mode),
            .prev_mode = shader_mode(self.prev_mode),
            .mix = if (pal) 1 else self.trans.x,
            .fold = fl.fold,
            .glow = fl.glow,
            .ops = pal,
            .trans = self.fx,
            .origin = self.fx_origin,
            .img = self.img.tex,
            .img_w = self.img.w,
            .img_h = self.img.h,
            .prev = self.prev_img.tex,
            .prev_w = self.prev_img.w,
            .prev_h = self.prev_img.h,
            .ca = Color.hex(cfg.aurora_a),
            .cb = Color.hex(cfg.aurora_b),
            .cc = Color.hex(cfg.aurora_c),
            .tod = timeOfDay(),
        }, cfg.blur);
        const fw: c_int = @intCast(s.width * @as(u32, @intCast(s.scale)));
        const fh: c_int = @intCast(s.height * @as(u32, @intCast(s.scale)));
        // カメラのモーション(ダンス): 背景もキャラクターと同じカメラで描く。ステージは 3D のまま、ほかの壁紙は遠くの景色として
        const view = if (char_on) character.cameraView(app, self.out, fw, fh) else null;
        const want_live = to_screen and char_on and self.stage_key != null and character.cameraWanted();
        if (to_screen and want_live != self.stage_live) {
            if (want_live) {
                var pb: [1024]u8 = undefined;
                const ip = self.img_path[0..self.img_path_len];
                const home = std.mem.startsWith(u8, ip, "~/");
                scene.openLive(std.fmt.bufPrint(&pb, "{s}{s}", .{ if (home) std.posix.getenv("HOME") orelse "" else "", if (home) ip[1..] else ip }) catch ip);
            } else scene.closeLive();
            self.stage_live = want_live;
        }
        const still_depth = character.stage_depth;
        defer character.stage_depth = still_depth;
        if (view) |v| {
            character.stage_depth = 0;
            if (if (self.stage_live) scene.drawLive(v.vp, fw, fh) else null) |d| {
                character.stage_depth = d;
                scene.drawMotion(self.scene_time, fw, fh, d, v.vp);
            } else self.out.backdrop.panoTo(&app.gpu, fw, fh, v);
        } else if (to_screen) {
            self.out.backdrop.blitTo(&app.gpu, fw, fh);
            if (self.stageMoving()) scene.drawMotion(self.scene_time, fw, fh, still_depth, null);
        }
        // キャラクターのワークスペース: 壁紙の上にキャラクターを描く(窓はその上に並ぶ)
        if (char_on) {
            const ptr = if (app.wm) |w| w.pointerOn(self.out) else null;
            _ = character.draw(app, self.out, fw, fh, ptr, cv);
        } else if (to_screen) character.release(self.out);
        // オペレーションスペース: 壁紙を暗くして、その上に作戦室を描く
        if (ops_on) {
            if (cv) |canvas| ops.draw(app, self.out, canvas, @floatFromInt(s.width), @floatFromInt(s.height));
        } else if (to_screen) ops.leave(app, self.out);
        if (to_screen and (char_on or !character.dancing())) @import("pv.zig").draw(app, fw, fh); // PV の歌詞・飾り(踊っていなければ片付け)

        if (!transitioning and (self.prev_img.tex != 0 or self.prev_player != null)) self.dropPrev();
        // ガラス面は壁紙が変わった直後だけ描き直す(ライブ壁紙の毎フレームでは描き直さない:
        // ブラーの微小な変化のためにバーを再描画するのは割に合わない)
        // 切り替えが終わり、画像・動画なら絵が出てから(黒い画面を書き出さないように)。最初の画面だけ
        if (self.sddm_pending and !transitioning and (self.img.tex != 0 or (self.mode != .image and self.mode != .video)) and
            app.outputs.items.len > 0 and app.outputs.items[0] == self.out)
        {
            self.sddm_pending = false;
            const bd = &self.out.backdrop;
            bd.ensureBlur(&app.gpu);
            @import("sddmshare.zig").saveFramebuffer(bd.blurred_fbo, bd.blurred_w, bd.blurred_h, theme.accent(app), false);
            @import("sddmshare.zig").saveWallpaper(bd.scene.fbo, bd.scene.w, bd.scene.h, @tagName(self.mode));
        }
        const flipping = opsflip.moving();
        if (transitioning or self.first_frames < 2 or flipping) {
            app.backdropChanged(self.out);
            if (self.first_frames < 2) self.first_frames += 1;
        }
        // 「日本」の地図はカメラが動き続けるので、電源の間は wall_fps のタイマーではなく画面の更新に合わせる
        return transitioning or flipping or (ops_on and ops.smooth(app));
    }
};

// ---- 最後に選んだ壁紙の保存(~/.local/state/ame-shell/wallpaper)----

fn statePath(buf: []u8) ?[]const u8 {
    return @import("ame_lib").paths.stateFile(buf, "wallpaper");
}

/// 1 行目: aurora|rain|world|image|video、2 行目: 画像のパス
pub fn saveChoice(mode: cfgmod.WallMode, path: []const u8) void {
    var pb: [512]u8 = undefined;
    const p = statePath(&pb) orelse return;
    if (std.fs.path.dirname(p)) |d| std.fs.cwd().makePath(d) catch {};
    const f = std.fs.cwd().createFile(p, .{}) catch return;
    defer f.close();
    f.writer().print("{s}\n{s}\n", .{ @tagName(mode), path }) catch {};
}

const Saved = struct { mode: cfgmod.WallMode, path: []const u8 };

fn loadSaved(buf: []u8) ?Saved {
    var pb: [512]u8 = undefined;
    const p = statePath(&pb) orelse return null;
    const f = std.fs.cwd().openFile(p, .{}) catch return null;
    defer f.close();
    const n = f.readAll(buf) catch return null;
    var it = std.mem.splitScalar(u8, buf[0..n], '\n');
    const m = it.next() orelse return null;
    const path = it.next() orelse "";
    const mode = std.meta.stringToEnum(cfgmod.WallMode, m) orelse return null;
    // 画像が消えていたら保存内容は使わない
    if ((mode == .image or mode == .video) and std.fs.cwd().access(path, .{}) == error.FileNotFound) return null;
    return .{ .mode = mode, .path = path };
}

/// 今の時刻(0〜24、分まで)。AME_WORLD_HOUR で固定できる(星の海の朝・昼・夕・夜を試すため)
fn timeOfDay() f32 {
    if (std.posix.getenv("AME_WORLD_HOUR")) |v| if (std.fmt.parseFloat(f32, v)) |h| return h else |_| {};
    const tm = @import("bar.zig").localTime();
    return @as(f32, @floatFromInt(tm.tm_hour)) + @as(f32, @floatFromInt(tm.tm_min)) / 60.0;
}
