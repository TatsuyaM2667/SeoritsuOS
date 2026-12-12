// キャラクターを選ぶ画面(ランチャーの「キャラクター」・ame-ctl character pick)。
//
// 全画面のオーバーレイに、入っているキャラクター(~/.local/share/ame-shell/characters、ame-character で入れたもの)の
// カードを横一列に並べる。カードにはサムネイル(壁紙の上に立っていたときに撮ったもの)・名前・性格。
// 先頭は「出さない」、最後は「＋ 追加」(zip・rar・7z・.pmx・.vrm・.glb をファイル選択の画面から選び、ame-character add で入れる)。
// 性格(おっとり・元気・クール・上品)はカードの下の札をクリックするか P キーで切り替える(動き方が変わる)。
const std = @import("std");
const c = @import("../c.zig");
const anim = @import("../gfx/anim.zig");
const Spring = anim.Spring;
const Color = anim.Color;
const gfx = @import("../gfx/gfx.zig");
const theme = @import("../gfx/theme.zig");
const appmod = @import("../core/app.zig");
const App = appmod.App;
const Output = appmod.Output;
const surface = @import("../core/surface.zig");
const Surface = surface.Surface;
const character = @import("character.zig");
const sys = @import("../platform/sys.zig");

const ca = std.heap.c_allocator;
const MAX = 64;

const Item = struct {
    name: []u8,
    model: []u8,
    tex: c.GLuint = 0,
    aspect: f32 = 0.6,
    tried: bool = false,
};

pub const CharPick = struct {
    app: *App,
    surf: ?*Surface = null,
    out: ?*Output = null,
    is_open: bool = false,
    /// 0 = 出さない、1…n = キャラクター、n+1 = 追加
    sel: usize = 0,
    hover: ?usize = null,
    /// 2 人で踊るダンスの相手を選んでいる間: そのダンスのフォルダ
    partner_dir: ?[]u8 = null,
    /// 選んでいるカードの「削除しますか」の状態(link: 元のフォルダへのリンクだけで、元は消えない)
    confirm: enum { none, files, link } = .none,
    /// 選んでいるカードのごみ箱のボタン
    trash: [4]f32 = .{ 0, 0, 0, 0 },
    items: std.ArrayListUnmanaged(Item) = .{},
    open_s: Spring = Spring.init(0, 0.5, 0.82),
    scroll: Spring = Spring.init(0, 0.42, 0.86),
    grow: [MAX + 2]Spring = [_]Spring{Spring.init(0, 0.38, 0.78)} ** (MAX + 2),
    // 当たり判定(最後に描いた位置): カード、性格の札
    card: [MAX + 2][4]f32 = undefined,
    chip: [MAX + 2][4]f32 = undefined,

    pub fn create(app: *App) !*CharPick {
        const self = try app.alloc.create(CharPick);
        self.* = .{ .app = app };
        return self;
    }

    fn count(self: *CharPick) usize {
        return self.items.items.len + 2;
    }

    fn charsDir(buf: []u8) ?[]const u8 {
        if (std.posix.getenv("XDG_DATA_HOME")) |x| if (x.len > 0)
            return std.fmt.bufPrint(buf, "{s}/ame-shell/characters", .{x}) catch null;
        const home = std.posix.getenv("HOME") orelse return null;
        return std.fmt.bufPrint(buf, "{s}/.local/share/ame-shell/characters", .{home}) catch null;
    }

    /// そのキャラクターのモデル(.pmx・.vrm・.glb): いちばん浅い所の、いちばん大きいもの(ame-character と同じ決め方)
    fn findPmx(dir_path: []const u8) ?[]u8 {
        var dir = std.fs.cwd().openDir(dir_path, .{ .iterate = true }) catch return null;
        defer dir.close();
        var walker = dir.walk(ca) catch return null;
        defer walker.deinit();
        var best: ?[]u8 = null;
        var best_depth: usize = 0;
        var best_size: u64 = 0;
        while (walker.next() catch null) |e| {
            if (e.kind != .file and e.kind != .sym_link) continue;
            if (!std.ascii.endsWithIgnoreCase(e.basename, ".pmx") and !std.ascii.endsWithIgnoreCase(e.basename, ".vrm") and !std.ascii.endsWithIgnoreCase(e.basename, ".glb")) continue;
            const depth = std.mem.count(u8, e.path, "/");
            const size = (dir.statFile(e.path) catch continue).size;
            if (best != null and (depth > best_depth or (depth == best_depth and size <= best_size))) continue;
            if (best) |b| ca.free(b);
            best = std.fmt.allocPrint(ca, "{s}/{s}", .{ dir_path, e.path }) catch return null;
            best_depth = depth;
            best_size = size;
        }
        return best;
    }

    fn scan(self: *CharPick) void {
        self.clear();
        var db: [512]u8 = undefined;
        const base = charsDir(&db) orelse return;
        var dir = std.fs.cwd().openDir(base, .{ .iterate = true }) catch return;
        defer dir.close();
        var it = dir.iterate();
        while (it.next() catch null) |e| {
            if (self.items.items.len >= MAX) break;
            if (e.kind != .directory and e.kind != .sym_link) continue;
            var pb: [1024]u8 = undefined;
            const sub = std.fmt.bufPrint(&pb, "{s}/{s}", .{ base, e.name }) catch continue;
            const model = findPmx(sub) orelse continue;
            const name = ca.dupe(u8, e.name) catch {
                ca.free(model);
                continue;
            };
            self.items.append(ca, .{ .name = name, .model = model }) catch {
                ca.free(name);
                ca.free(model);
            };
        }
        std.mem.sort(Item, self.items.items, {}, struct {
            fn lt(_: void, a: Item, b: Item) bool {
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.lt);
    }

    fn clear(self: *CharPick) void {
        for (self.items.items) |*it| {
            if (it.tex != 0) c.glDeleteTextures(1, &it.tex);
            ca.free(it.name);
            ca.free(it.model);
        }
        self.items.clearRetainingCapacity();
    }

    fn thumb(it: *Item) c.GLuint {
        if (it.tried) return it.tex;
        it.tried = true;
        var tb: [512]u8 = undefined;
        const p = character.thumbPath(it.model, &tb) orelse return 0;
        var w: c_int = 0;
        var h: c_int = 0;
        var n: c_int = 0;
        const px = c.stbi_load(p.ptr, &w, &h, &n, 4) orelse return 0;
        defer c.stbi_image_free(px);
        it.tex = gfx.uploadImage(px, w, h);
        it.aspect = @as(f32, @floatFromInt(w)) / @as(f32, @floatFromInt(@max(h, 1)));
        return it.tex;
    }

    pub fn toggle(self: *CharPick) void {
        if (self.is_open) self.close() else self.open();
    }

    pub fn open(self: *CharPick) void {
        if (self.is_open) return;
        const app = self.app;
        self.scan();
        if (self.surf == null) {
            const out = app.activeOutput() orelse return;
            self.out = out;
            const all = c.ZWLR_LAYER_SURFACE_V1_ANCHOR_TOP | c.ZWLR_LAYER_SURFACE_V1_ANCHOR_BOTTOM |
                c.ZWLR_LAYER_SURFACE_V1_ANCHOR_LEFT | c.ZWLR_LAYER_SURFACE_V1_ANCHOR_RIGHT;
            self.surf = Surface.createLayer(app, .{ .ctx = self, .draw = draw, .pointer = pointer, .key = key, .configured = configured }, .{
                .layer = c.ZWLR_LAYER_SHELL_V1_LAYER_OVERLAY,
                .anchor = @intCast(all),
                .exclusive = -1,
                .keyboard = c.ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_EXCLUSIVE,
                .namespace = "ame-character-picker",
                .output = out.wl,
            }) catch return;
            self.surf.?.output = out;
        }
        self.is_open = true;
        // いま出ているキャラクターを最初に選ぶ
        self.sel = 0;
        const cur = character.currentModel();
        for (self.items.items, 0..) |it, i| if (std.mem.eql(u8, it.model, cur)) {
            self.sel = i + 1;
        };
        self.scroll.snap(@floatFromInt(self.sel));
        for (0..self.count()) |i| self.grow[i].snap(if (i == self.sel) 1 else 0);
        self.open_s.snap(0);
        self.open_s.set(1);
        self.surf.?.schedule();
    }

    /// 2 人で踊るダンス(dir)の相手を選ぶ
    pub fn openPartner(self: *CharPick, dir: []const u8) void {
        if (self.partner_dir) |d| ca.free(d);
        self.partner_dir = ca.dupe(u8, dir) catch null;
        self.open();
    }

    pub fn close(self: *CharPick) void {
        if (self.partner_dir) |d| ca.free(d);
        self.partner_dir = null;
        self.confirm = .none;
        if (!self.is_open) return;
        self.is_open = false;
        self.open_s.set(0);
        if (self.surf) |s| {
            if (s.layer) |l| c.zwlr_layer_surface_v1_set_keyboard_interactivity(l, c.ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_NONE);
            s.setInputRect(0, 0, 0, 0);
            s.schedule();
        }
    }

    pub fn reap(self: *CharPick) void {
        if (!self.is_open and self.open_s.x < 0.01 and self.surf != null) {
            self.surf.?.destroy();
            self.surf = null;
            self.out = null;
            self.clear();
        }
    }

    pub fn outputRemoved(self: *CharPick, o: *Output) void {
        if (self.out == o) {
            if (self.surf) |s| s.destroy();
            self.surf = null;
            self.out = null;
            self.is_open = false;
            self.clear();
        }
    }

    fn configured(_: *anyopaque, s: *Surface) void {
        s.origin = .{ 0, 0 };
    }

    fn select(self: *CharPick, i: usize) void {
        self.sel = i;
        self.confirm = .none;
        self.scroll.set(@floatFromInt(i));
        if (self.surf) |s| s.schedule();
    }

    /// 消せるカードを選んでいるか(踊る相手を選ぶ画面では消さない)
    fn removable(self: *CharPick) bool {
        return self.partner_dir == null and self.sel >= 1 and self.sel <= self.items.items.len;
    }

    /// 1 段目: 「削除しますか」と聞く。消すのは Enter か「削除する」(D の押しっぱなし・ダブルクリックでは消えないように別の操作にする)
    fn askRemove(self: *CharPick) void {
        if (!self.removable()) return;
        var db: [512]u8 = undefined;
        var pb: [1024]u8 = undefined;
        var lb: [std.fs.max_path_bytes]u8 = undefined;
        const base = charsDir(&db) orelse return;
        const p = std.fmt.bufPrint(&pb, "{s}/{s}", .{ base, self.items.items[self.sel - 1].name }) catch return;
        self.confirm = if (std.fs.cwd().readLink(p, &lb)) |_| .link else |_| .files;
    }

    /// 2 段目: ame-character remove で消し、一覧からも外す(今のキャラクターなら先に引っ込める)
    fn removeSelected(self: *CharPick) void {
        self.confirm = .none;
        if (!self.removable()) return;
        var nb: [512]u8 = undefined;
        const name = std.fmt.bufPrintZ(&nb, "{s}", .{self.items.items[self.sel - 1].name}) catch return;
        var it = self.items.orderedRemove(self.sel - 1);
        if (std.mem.eql(u8, it.model, character.currentModel())) _ = character.choose(self.app, null);
        sys.spawnDetachedArgs("msg=$(ame-character remove \"$1\" 2>&1) || ame-ctl notify \"キャラクターを削除できませんでした: $msg\"", &.{name.ptr});
        var tb: [512]u8 = undefined;
        if (character.thumbPath(it.model, &tb)) |p| std.fs.cwd().deleteFile(p) catch {};
        if (it.tex != 0) c.glDeleteTextures(1, &it.tex);
        ca.free(it.name);
        ca.free(it.model);
        self.hover = null;
        self.select(@min(self.sel, self.items.items.len));
    }

    fn apply(self: *CharPick) void {
        const n = self.items.items.len;
        if (self.partner_dir) |d| if (self.sel <= n) {
            if (character.duet(self.app, if (self.sel == 0) null else self.items.items[self.sel - 1].model, d)) |e| self.app.notifs.post("SeoritsuOS", "踊れませんでした", e, 0);
            self.close();
            return;
        };
        if (self.sel == 0) {
            _ = character.choose(self.app, null);
        } else if (self.sel <= n) {
            _ = character.choose(self.app, self.items.items[self.sel - 1].model);
        } else {
            self.close();
            addFromFile(self.app);
            return;
        }
        self.close();
    }

    /// zip・フォルダの .pmx をファイル選択の画面から選んで、ame-character add で入れる(入れたら、そのキャラクターになる)
    fn addFromFile(app: *App) void {
        @import("portal.zig").openFile(app, "キャラクターを追加(zip・rar・7z・.pmx・.vrm)", "キャラクター(zip・rar・7z・PMX・VRM・glb)", &.{ "*.zip", "*.ZIP", "*.rar", "*.RAR", "*.7z", "*.7Z", "*.pmx", "*.PMX", "*.vrm", "*.VRM", "*.glb", "*.GLB" }, "Downloads", struct {
            fn done(a: *App, path: []const u8) void {
                var pb: [1024]u8 = undefined;
                const p = std.fmt.bufPrintZ(&pb, "{s}", .{path}) catch return;
                _ = a;
                // 失敗したら理由を通知する(ame-character のエラーの 1 行)
                sys.spawnDetachedArgs("msg=$(ame-character add \"$1\" 2>&1) || ame-ctl notify \"キャラクターを追加できませんでした: $msg\"", &.{p.ptr});
            }
        }.done);
    }

    fn cyclePersona(self: *CharPick, i: usize) void {
        if (i == 0 or i > self.items.items.len) return;
        const it = self.items.items[i - 1];
        const cur = character.personaFor(it.model);
        const next: character.Persona = @enumFromInt((@intFromEnum(cur) + 1) % character.persona_label.len);
        character.setPersona(it.model, next);
        if (self.surf) |s| s.schedule();
    }

    fn key(ctx: *anyopaque, s: *Surface, ev: surface.KeyEvent) void {
        const self: *CharPick = @ptrCast(@alignCast(ctx));
        if (!self.is_open) return;
        const n = self.count();
        if (self.confirm != .none) {
            switch (ev.sym) {
                c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => self.removeSelected(),
                c.XKB_KEY_d, c.XKB_KEY_D, c.XKB_KEY_Delete => {},
                else => self.confirm = .none,
            }
            s.schedule();
            return;
        }
        switch (ev.sym) {
            c.XKB_KEY_d, c.XKB_KEY_D, c.XKB_KEY_Delete => self.askRemove(),
            c.XKB_KEY_Escape, c.XKB_KEY_q => self.close(),
            c.XKB_KEY_Return, c.XKB_KEY_KP_Enter, c.XKB_KEY_space => self.apply(),
            c.XKB_KEY_Right, c.XKB_KEY_l, c.XKB_KEY_Tab, c.XKB_KEY_Down => if (self.sel + 1 < n) self.select(self.sel + 1),
            c.XKB_KEY_Left, c.XKB_KEY_h, c.XKB_KEY_ISO_Left_Tab, c.XKB_KEY_Up => if (self.sel > 0) self.select(self.sel - 1),
            c.XKB_KEY_p, c.XKB_KEY_P => self.cyclePersona(self.sel),
            c.XKB_KEY_a => {
                self.select(n - 1);
                self.apply();
            },
            else => {},
        }
        s.schedule();
    }

    fn inRect(r: [4]f32, x: f32, y: f32) bool {
        return x >= r[0] and x <= r[0] + r[2] and y >= r[1] and y <= r[1] + r[3];
    }

    fn pointer(ctx: *anyopaque, s: *Surface, ev: surface.PointerEvent) void {
        const self: *CharPick = @ptrCast(@alignCast(ctx));
        if (!self.is_open) return;
        var hit: ?usize = null;
        var on_chip = false;
        if (ev.kind != .leave) for (0..self.count()) |i| {
            if (inRect(self.chip[i], ev.x, ev.y)) {
                hit = i;
                on_chip = true;
                break;
            }
            if (inRect(self.card[i], ev.x, ev.y)) hit = i;
        };
        if (hit != self.hover) {
            self.hover = hit;
            s.schedule();
        }
        switch (ev.kind) {
            .press => {
                if (self.confirm != .none) {
                    if (on_chip and hit == self.sel) self.removeSelected() else self.confirm = .none;
                    s.schedule();
                    return;
                }
                if (inRect(self.trash, ev.x, ev.y)) {
                    self.askRemove();
                    s.schedule();
                    return;
                }
                if (hit) |i| {
                    if (on_chip) self.cyclePersona(i) else if (i == self.sel) self.apply() else self.select(i);
                } else self.close();
            },
            .scroll => {
                if (ev.scroll > 0 and self.sel + 1 < self.count()) self.select(self.sel + 1);
                if (ev.scroll < 0 and self.sel > 0) self.select(self.sel - 1);
            },
            else => {},
        }
    }

    fn draw(ctx: *anyopaque, s: *Surface, cv: *gfx.Canvas, dt: f32) bool {
        const self: *CharPick = @ptrCast(@alignCast(ctx));
        const app = self.app;
        const n = self.count();
        var animating = false;
        if (self.open_s.step(dt)) animating = true;
        if (self.scroll.step(dt)) animating = true;
        for (0..n) |i| {
            self.grow[i].set(if (i == self.sel) 1 else if (self.hover == i) 0.35 else 0);
            if (self.grow[i].step(dt)) animating = true;
        }
        if (!self.is_open and self.open_s.x < 0.01 and !self.open_s.moving()) {
            app.reap_pending = true;
            return false;
        }

        const W: f32 = @floatFromInt(s.width);
        const H: f32 = @floatFromInt(s.height);
        const t = std.math.clamp(self.open_s.x, 0, 1);
        const acc = theme.accent(app);
        const txt = theme.text(app);
        const sub = theme.subtext(app);
        const cur = character.currentModel();

        // 背景: 壁紙をぼかして暗く
        var bg = theme.glass(app);
        bg.tint = Color.hex(0x02040a);
        bg.tint.a = 0.55;
        bg.rim.a = 0;
        bg.refraction = 0;
        cv.save();
        cv.opacity(t);
        cv.glass(0, 0, W, H, 0, bg);

        const ch = @min(H * 0.5, 470);
        const cw = ch * 0.64;
        const gap: f32 = 26;
        const cy = H / 2 - ch / 2 + (1 - t) * 60;
        const focus = self.scroll.x * (cw + gap);
        _ = cv.text(W / 2, cy - 54, 30, txt, if (self.partner_dir != null) "一緒に踊る相手" else "キャラクター", .{ .bold = true, .alignment = .center });

        self.trash = .{ 0, 0, 0, 0 };
        for (0..n) |i| {
            const g = self.grow[i].x;
            const sc = 1 + 0.1 * g;
            const w = cw * sc;
            const h = ch * sc;
            const cx = W / 2 + @as(f32, @floatFromInt(i)) * (cw + gap) - focus;
            if (cx + w < -40 or cx - w > W + 40) {
                self.card[i] = .{ 0, 0, 0, 0 };
                self.chip[i] = .{ 0, 0, 0, 0 };
                continue;
            }
            const x = cx - w / 2;
            const y = cy + ch / 2 - h / 2;
            self.card[i] = .{ x, y, w, h };
            self.chip[i] = .{ 0, 0, 0, 0 };
            const is_char = i >= 1 and i <= self.items.items.len;
            const using = (i == 0 and cur.len == 0) or (is_char and std.mem.eql(u8, self.items.items[i - 1].model, cur));

            if (g > 0.05) cv.shadow(x, y + 14, w, h, 20, 34 * g, acc.alpha(0.35 * g));
            var gs = theme.glassStrong(app);
            gs.rim = if (using) acc.alpha(0.95) else Color.hex(0xffffff).alpha(0.18 + 0.4 * g);
            cv.glass(x, y, w, h, 20, gs);
            cv.rect(x, y, w, h, 20, Color.hex(0x000000).alpha(0.25 * (1 - g)));

            const name_y = y + h - 58;
            if (is_char) {
                const it = &self.items.items[i - 1];
                // サムネイル(縦横比を保って、名前の上の枠に収める)
                const tex = thumb(it);
                const bx = x + 14;
                const by = y + 14;
                const bw = w - 28;
                const bh = name_y - by - 18;
                if (tex != 0) {
                    var iw = bw;
                    var ih = iw / it.aspect;
                    if (ih > bh) {
                        ih = bh;
                        iw = ih * it.aspect;
                    }
                    cv.image(tex, bx + (bw - iw) / 2, by + (bh - ih), iw, ih, 0);
                } else {
                    // まだサムネイルが無い(一度出すと撮る): 名前の頭文字
                    const first = it.name[0 .. std.unicode.utf8ByteSequenceLength(it.name[0]) catch 1];
                    cv.rect(bx, by, bw, bh, 14, acc.alpha(0.12));
                    _ = cv.text(bx + bw / 2, by + bh / 2 + 26, 72, acc.alpha(0.8), first, .{ .bold = true, .alignment = .center });
                }
                _ = cv.text(cx, name_y + 4, 17 * sc, txt, it.name, .{ .bold = true, .alignment = .center, .max_w = w - 24 });
                // 性格の札
                var lb: [64]u8 = undefined;
                const pl = character.persona_label[@intFromEnum(character.personaFor(it.model))];
                const asking = self.confirm != .none and i == self.sel;
                const label = if (asking) "\u{F0A7A}  削除する" else std.fmt.bufPrint(&lb, "性格: {s}  \u{F0453}", .{pl}) catch pl;
                const cwid: f32 = 150;
                const chx = cx - cwid / 2;
                const chy = name_y + 16;
                self.chip[i] = .{ chx, chy, cwid, 28 };
                const hv_chip = self.hover == i and g > 0.5;
                cv.rect(chx, chy, cwid, 28, 14, if (asking) theme.danger(app) else if (hv_chip) acc.alpha(0.4) else acc.alpha(0.16));
                _ = cv.text(cx, chy + 19, 13, if (asking) Color.hex(0xffffff) else txt, label, .{ .alignment = .center, .bold = asking });
                if (i == self.sel and self.removable()) {
                    self.trash = .{ x + w - 46, y + 10, 36, 36 };
                    cv.rect(x + w - 46, y + 10, 36, 36, 18, Color.hex(0x000000).alpha(0.35));
                    _ = cv.text(x + w - 28, y + 34, 17, if (asking) theme.danger(app) else sub, "\u{F0A7A}", .{ .alignment = .center });
                }
            } else {
                // 「出さない」・「追加」
                const icon = if (i == 0) "\u{F0209}" else "\u{F0415}";
                const label = if (i == 0) (if (self.partner_dir != null) "ひとりで踊る" else "出さない") else "追加(zip・.pmx・.vrm)";
                _ = cv.text(cx, y + h * 0.45, 64 * sc, acc.alpha(0.85), icon, .{ .alignment = .center });
                _ = cv.text(cx, name_y + 4, 16 * sc, txt, label, .{ .bold = true, .alignment = .center, .max_w = w - 24 });
            }
            if (using) _ = cv.text(cx, y + 30, 12, acc, "\u{F012C} 使用中", .{ .alignment = .center, .bold = true });
        }

        _ = cv.text(W / 2, H - 40, 13, if (self.confirm != .none) theme.danger(app) else sub, switch (self.confirm) {
            .none => if (self.partner_dir != null)
                "← → / ホイールで選択   Enter・クリックで決める   P・札のクリックで性格(動き方)を変える   A で追加   Esc で閉じる"
            else
                "← → / ホイールで選択   Enter・クリックで決める   P・札のクリックで性格(動き方)を変える   A で追加   D で削除   Esc で閉じる",
            .files => "このキャラクターのファイルを削除します(元に戻せません)。   Enter・「削除する」で削除   ほかのキーでやめる",
            .link => "一覧から外します(元のフォルダは残ります)。   Enter・「削除する」で外す   ほかのキーでやめる",
        }, .{ .alignment = .center });
        cv.restore();

        if (self.is_open) s.setInputRect(0, 0, @intFromFloat(W), @intFromFloat(H));
        return animating or theme.accentAnimating();
    }
};
