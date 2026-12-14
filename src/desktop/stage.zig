// OS がしていることを、キャラクターの横の小さな窓で見せる(擬似的なファイルマネージャーとエディタ)。
//   cd: 今のフォルダを開き、行き先のフォルダを指で触れ、中身が切り替わる(行き先は zsh がコマンドの後に送る $PWD)
//   ls: 中身を 1 つずつ並べる / rm: 触れたファイルがほどけて消える / mv・cp: ファイルを運ぶ(cp は元も残る)
//   mkdir・touch: 新しいフォルダ・ファイルが生まれる / git commit・push: 中身が光って上へ送られる
//   エディタ(vim など): そのファイルを紙に開き、ペンで 1 行ずつ書き直す。閉じたら読み直し、変わった行を光らせる
//   AI(Claude Code など): 端末を開き、考えている間は打ち続ける(terminal)
// 中身は本物(フォルダの一覧・ファイルの先頭の行)。キャラクターの指先(ペン先)から、触れている所へ光の線を引く。
// 窓の場所・指先の位置・時刻は character.zig が渡す。この部品は Wayland にも GL にも触れない(Canvas に描くだけ)
const std = @import("std");
const gfx = @import("../gfx/gfx.zig");
const theme = @import("../gfx/theme.zig");
const anim = @import("../gfx/anim.zig");
const App = @import("../core/app.zig").App;
const lib = @import("ame-character");
const Color = anim.Color;

const MAX = 24;
const NAME = 64;
const LINES = 12;
const COLS = 96;

pub const Kind = enum { files, editor, terminal };

const Listing = struct {
    dir: [512]u8 = undefined,
    dir_len: usize = 0,
    names: [MAX][NAME]u8 = undefined,
    lens: [MAX]u8 = undefined,
    is_dir: [MAX]bool = undefined,
    n: usize = 0,

    fn path(self: *const Listing) []const u8 {
        return self.dir[0..self.dir_len];
    }

    fn name(self: *const Listing, i: usize) []const u8 {
        return self.names[i][0..self.lens[i]];
    }

    fn find(self: *const Listing, want: []const u8) ?usize {
        for (0..self.n) |i| if (std.mem.eql(u8, self.name(i), want)) return i;
        return null;
    }

    /// フォルダの中身を読む(フォルダが先・名前の順。隠しファイルは出さない。多ければ先頭の MAX 個)
    fn load(self: *Listing, dir: []const u8) void {
        self.dir_len = @min(dir.len, self.dir.len);
        @memcpy(self.dir[0..self.dir_len], dir[0..self.dir_len]);
        self.n = 0;
        var d = std.fs.openDirAbsolute(dir, .{ .iterate = true }) catch return;
        defer d.close();
        var all: [256]struct { name: [NAME]u8, len: u8, is_dir: bool } = undefined;
        var na: usize = 0;
        var it = d.iterate();
        while (na < all.len) {
            const e = (it.next() catch break) orelse break;
            if (e.name.len == 0 or e.name[0] == '.') continue;
            const l = @min(e.name.len, NAME);
            @memcpy(all[na].name[0..l], e.name[0..l]);
            all[na].len = @intCast(l);
            all[na].is_dir = e.kind == .directory;
            na += 1;
        }
        const E = @TypeOf(all[0]);
        std.mem.sort(E, all[0..na], {}, struct {
            fn lt(_: void, a: E, b: E) bool {
                if (a.is_dir != b.is_dir) return a.is_dir;
                return std.mem.lessThan(u8, a.name[0..a.len], b.name[0..b.len]);
            }
        }.lt);
        for (all[0..@min(na, MAX)]) |e| self.add(e.name[0..e.len], e.is_dir);
    }

    fn add(self: *Listing, nm: []const u8, is_dir: bool) void {
        if (self.n >= MAX) return;
        const l = @min(nm.len, NAME);
        @memcpy(self.names[self.n][0..l], nm[0..l]);
        self.lens[self.n] = @intCast(l);
        self.is_dir[self.n] = is_dir;
        self.n += 1;
    }
};

const Paper = struct {
    lines: [LINES][COLS]u8 = undefined,
    lens: [LINES]u8 = .{0} ** LINES,
    n: usize = 0,

    fn line(self: *const Paper, i: usize) []const u8 {
        return self.lines[i][0..self.lens[i]];
    }

    /// ファイルの先頭の行(タブは空白に。長い行は切る)。無ければ白紙
    fn load(self: *Paper, path: []const u8) void {
        self.n = 0;
        var buf: [4096]u8 = undefined;
        const f = std.fs.openFileAbsolute(path, .{}) catch return;
        defer f.close();
        const got = f.readAll(&buf) catch return;
        var it = std.mem.splitScalar(u8, buf[0..got], '\n');
        while (it.next()) |raw| {
            if (self.n >= LINES) break;
            var l: usize = 0;
            for (raw) |ch| {
                if (l >= COLS) break;
                if (ch == '\r') continue;
                self.lines[self.n][l] = if (ch == '\t') ' ' else ch;
                l += 1;
            }
            // 切ったところが UTF-8 の文字の途中なら、その文字を落とす
            while (l > 0 and !std.unicode.utf8ValidateSlice(self.lines[self.n][0..l])) l -= 1;
            self.lens[self.n] = @intCast(l);
            self.n += 1;
        }
    }
};

/// 今の演技
const State = struct {
    on: bool = false,
    kind: Kind = .files,
    op: lib.shellact.Act = .none,
    t0: f32 = 0,
    /// コマンドが終わった時刻(zsh の precmd)。0 = まだ
    end_t: f32 = 0,
    /// 閉じ始めた時刻(close)。0 = 開いている
    closing_t: f32 = 0,
    ok: bool = true,
    cur: Listing = .{},
    next: Listing = .{},
    has_next: bool = false,
    /// コマンドの引数(ファイルの名前。最後の / より後)
    args: [4][NAME]u8 = undefined,
    arg_lens: [4]u8 = undefined,
    nargs: usize = 0,
    /// エディタ: ファイルの場所・前と後の中身
    file: [512]u8 = undefined,
    file_len: usize = 0,
    before: Paper = .{},
    after: Paper = .{},
    /// 端末: 今の様子・打っているか・打ち始めた時刻
    note: [64]u8 = undefined,
    note_len: usize = 0,
    typing: bool = false,
    type_t: f32 = 0,
    /// 触れている所(窓の中の座標)。draw で決める
    touch: ?[2]f32 = null,
};

var s: State = .{};

/// 先に届いた終わり(zsh は始まりと終わりを裏で送るので、すぐ終わる cd などは順番が入れ替わる)
var early: struct { cwd: [512]u8 = undefined, len: usize = 0, ok: bool = true, t: f32 = -100 } = .{};

pub fn active(t: f32) bool {
    if (!s.on) return false;
    // 終わったあとも、端末で作業している間は開いたまま(閉じるのは close: 端末・エディタ以外の窓へ移ったとき)
    if (s.closing_t > 0 and t - s.closing_t > 0.4) s.on = false;
    if (s.end_t == 0 and s.kind == .files and t - s.t0 > 8) s.on = false; // 終わりを送らない古いシェル
    if (!(s.kind != .files and s.end_t == 0) and t - @max(s.t0, s.end_t) > KEEP) s.on = false; // エディタを開いている間は別。何も打たないまま長くたった(窓の切り替えが分からない River 0.3 など)
    return s.on;
}

/// 開いたままの窓を、ふわっと閉じる
pub fn close(t: f32) void {
    if (s.on and s.closing_t == 0) s.closing_t = t;
}

/// AI の端末を開く・続ける(character.zig が、AI が動いている間は毎コマ呼ぶ)。label: 道具の名前、note: 今の様子、typing: 打っているか
pub fn terminal(label: []const u8, note: []const u8, typing: bool, t: f32) void {
    if (!active(t) or s.kind != .terminal or s.closing_t > 0) s = .{ .on = true, .kind = .terminal, .t0 = t };
    s.arg_lens[0] = @intCast(@min(label.len, NAME));
    @memcpy(s.args[0][0..s.arg_lens[0]], label[0..s.arg_lens[0]]);
    s.note_len = @min(note.len, s.note.len);
    @memcpy(s.note[0..s.note_len], note[0..s.note_len]);
    if (typing and !s.typing) s.type_t = t;
    s.typing = typing;
}

/// 操作している最中か(コマンドの間と、終わってからの切り替えの間)。キャラクターが手を伸ばすのはこの間だけ
pub fn busy(t: f32) bool {
    if (s.kind == .terminal) return active(t) and s.closing_t == 0 and s.typing;
    return active(t) and s.closing_t == 0 and (s.end_t == 0 or t - s.end_t < lingerAfterEnd());
}

/// 今の窓を開いた時刻(窓の場所を決め直すかどうかに使う)
pub fn openedAt() f32 {
    return s.t0;
}

/// 何も打たないまま開いておく長さ(秒)
const KEEP = 30 * 60;

pub fn kind() Kind {
    return s.kind;
}

/// 指で触れる動き(0 … 1)。触れた瞬間に 1
pub fn tap(t: f32) f32 {
    if (!s.on or s.kind != .files) return 0;
    const d = t - s.t0;
    return pulse(d, 1.35) + if (s.end_t > 0) pulse(t - s.end_t, 0.15) else 0;
}

fn pulse(d: f32, at: f32) f32 {
    const x = (d - at) / 0.18;
    return if (x < -1 or x > 1) 0 else 1 - @abs(x);
}

fn lingerAfterEnd() f32 {
    return if (s.kind == .editor) 3.2 else 2.6;
}

/// 演技を始める(コマンドの前)。cwd: 端末の今のフォルダ
pub fn begin(op: lib.shellact.Act, cwd: []const u8, line: []const u8, t: f32) bool {
    if (op == .none or cwd.len == 0 or cwd[0] != '/') return false;
    s = .{ .on = true, .op = op, .t0 = t, .kind = if (op == .write) .editor else .files };
    // 引数: 2 語目から(- で始まるもの・git の副コマンドは飛ばす)
    var it = std.mem.tokenizeAny(u8, line, " \t");
    _ = it.next();
    var first = true;
    while (it.next()) |w| {
        if (w.len == 0 or w[0] == '-' or std.mem.indexOfScalar(u8, w, '=') != null) continue;
        if (first and op == .send) {
            first = false;
            continue; // git の commit / push
        }
        first = false;
        if (s.nargs >= s.args.len) break;
        const base = std.fs.path.basename(trimSlash(w));
        const l = @min(base.len, NAME);
        @memcpy(s.args[s.nargs][0..l], base[0..l]);
        s.arg_lens[s.nargs] = @intCast(l);
        // エディタ: 最初の引数のファイル
        if (op == .write and s.nargs == 0) {
            const p = std.fs.path.resolve(std.heap.page_allocator, &.{ cwd, w }) catch null;
            if (p) |pp| {
                defer std.heap.page_allocator.free(pp);
                s.file_len = @min(pp.len, s.file.len);
                @memcpy(s.file[0..s.file_len], pp[0..s.file_len]);
            }
        }
        s.nargs += 1;
    }
    if (op == .write) {
        if (s.file_len == 0) {
            s.on = false;
            return false;
        }
        s.before.load(s.file[0..s.file_len]);
        s.after = s.before;
    } else s.cur.load(cwd);
    // 終わりが先に届いていた(0.7 秒以内)
    if (t - early.t < 0.7) {
        early.t = -100;
        end(if (early.len > 0) early.cwd[0..early.len] else null, early.ok, t);
    }
    return true;
}

fn trimSlash(w: []const u8) []const u8 {
    var x = w;
    while (x.len > 1 and x[x.len - 1] == '/') x = x[0 .. x.len - 1];
    return x;
}

fn arg(i: usize) []const u8 {
    return s.args[i][0..s.arg_lens[i]];
}

/// コマンドが終わった(zsh の precmd)。cwd: 終わった後の $PWD(cd の行き先)
pub fn end(cwd: ?[]const u8, ok: bool, t: f32) void {
    if (!s.on or s.end_t > 0) {
        const d = cwd orelse "";
        early.len = @min(d.len, early.cwd.len);
        @memcpy(early.cwd[0..early.len], d[0..early.len]);
        early.ok = ok;
        early.t = t;
        return;
    }
    s.end_t = @max(t, s.t0 + 1.6); // 触れてから切り替える
    s.ok = ok;
    if (s.kind == .editor) {
        s.after.load(s.file[0..s.file_len]);
        return;
    }
    const d = cwd orelse s.cur.path();
    if (d.len == 0 or d[0] != '/') return;
    s.next.load(d);
    s.has_next = true;
}

// ---- 描く ----

/// 窓 (x, y, w, h) と、指先 hand(同じ座標。無ければ光の線は引かない)
pub fn draw(app: *App, cv: *gfx.Canvas, x: f32, y: f32, w: f32, h: f32, hand: ?[2]f32, t: f32) void {
    if (!active(t)) return;
    const d = t - s.t0;
    // 開く・閉じる(ふわっと拡大して)
    var a = ease(d / 0.35);
    if (s.closing_t > 0) a = @min(a, 1 - ease((t - s.closing_t) / 0.4));
    if (a <= 0.01) return;
    const acc = if (!s.ok) Color.hex(0xff6b6b) else theme.accent(app);
    cv.save();
    defer cv.restore();
    cv.opacity(a);
    cv.scaleAbout(x + w / 2, y + h / 2, 0.92 + 0.08 * a);
    var g = theme.glassStrong(app);
    g.rim = acc.alpha(0.85);
    cv.shadow(x, y + 8, w, h, 16, 24, Color.hex(0x000000).alpha(0.4));
    cv.glass(x, y, w, h, 16, g);
    cv.rect(x, y, w, h, 16, acc.alpha(0.06));
    s.touch = null;
    switch (s.kind) {
        .files => drawFiles(app, cv, x, y, w, h, acc, t),
        .editor => drawEditor(app, cv, x, y, w, h, acc, t),
        .terminal => drawTerminal(app, cv, x, y, w, h, acc, t),
    }
    // 指先(ペン先)から触れている所へ、光の線
    if (busy(t)) if (hand) |hp| if (s.touch) |tp| {
        const k = std.math.clamp((d - 0.4) / 0.5, 0, 1);
        const ex = hp[0] + (tp[0] - hp[0]) * k;
        const ey = hp[1] + (tp[1] - hp[1]) * k;
        cv.line(hp[0], hp[1], ex, ey, 6, acc.alpha(0.18));
        cv.line(hp[0], hp[1], ex, ey, 2, acc.alpha(0.85));
        if (k >= 1) {
            const r = 6 + 10 * tap(t);
            cv.rect(tp[0] - r, tp[1] - r, r * 2, r * 2, r, acc.alpha(0.25 + 0.4 * tap(t)));
        }
        if (s.kind == .editor) {
            // ペン: 手から少し伸びた光る軸
            const px = hp[0] + (tp[0] - hp[0]) * 0.12;
            const py = hp[1] + (tp[1] - hp[1]) * 0.12;
            cv.line(hp[0], hp[1], px, py, 5, Color.hex(0xffffff).alpha(0.9));
        }
    };
}

fn drawFiles(app: *App, cv: *gfx.Canvas, x: f32, y: f32, w: f32, h: f32, acc: Color, t: f32) void {
    const d = t - s.t0;
    const fg = theme.text(app);
    // 切り替え(cd の行き先・コマンドの後の中身): 横へ滑らせる
    const sw = if (s.has_next and s.end_t > 0) ease((t - s.end_t) / 0.45) else 0;
    const show_next = sw > 0.5;
    const L = if (show_next) &s.next else &s.cur;
    // 見出し: フォルダの場所
    var hb: [600]u8 = undefined;
    const title = std.fmt.bufPrint(&hb, "{s}  {s}", .{ opLabel(), shortPath(L.path()) }) catch "";
    _ = cv.text(x + 16, y + 26, 13, fg, title, .{ .bold = true, .max_w = w - 32 });
    cv.rect(x + 12, y + 38, w - 24, 1, 0, fg.alpha(0.15));
    // 中身: アイコンの格子
    const cols: usize = 4;
    const cw = (w - 24) / @as(f32, @floatFromInt(cols));
    const chh: f32 = 64;
    const gx = x + 12;
    const gy = y + 48;
    const slide = if (sw > 0) (if (show_next) (1 - sw) * 2 else -sw * 2) * w * 0.25 else 0;
    cv.save();
    cv.setClip(x + 4, y + 40, w - 8, h - 44);
    defer cv.setClip(0, 0, 0, 0); // restore ではクリップは戻らない
    const rows_fit: usize = @intFromFloat(@max(1, (h - 56) / chh));
    const n = @min(L.n, rows_fit * cols);
    for (0..n) |i| {
        const cx = gx + cw * @as(f32, @floatFromInt(i % cols)) + cw / 2 + slide;
        const cy = gy + chh * @as(f32, @floatFromInt(i / cols)) + 22;
        var sc: f32 = 1;
        var alpha: f32 = 1;
        var tint = if (L.is_dir[i]) acc else fg.alpha(0.8);
        const nm = L.name(i);
        const hit = isArg(nm);
        if (!show_next) switch (s.op) {
            .list => {
                const k = ease((d - 0.5 - @as(f32, @floatFromInt(i)) * 0.07) / 0.25);
                sc = k;
                alpha = k;
            },
            .discard => if (hit) {
                const k = ease((d - 1.4) / 0.8); // 触れてから、ほどけて消える
                sc = 1 - k * 0.6;
                alpha = 1 - k;
                tint = Color.hex(0xff6b6b);
            },
            .move, .copy => if (hit) {
                tint = Color.hex(0xffd479);
            },
            .send => {
                const k = ease((d - 1.4 - @as(f32, @floatFromInt(i)) * 0.04) / 0.6);
                tint = tint.mix(Color.hex(0x5ee6a0), k);
            },
            else => {},
        };
        if (show_next and s.op == .create and isArg(nm)) {
            const k = ease((t - s.end_t - 0.3) / 0.5);
            sc = 0.4 + 0.6 * k;
            tint = Color.hex(0x5ee6a0);
        }
        if (alpha <= 0.02) continue;
        cv.save();
        cv.opacity(alpha);
        cv.scaleAbout(cx, cy, sc);
        icon(cv, cx, cy, L.is_dir[i], tint);
        _ = cv.text(cx, cy + 30, 11, fg.alpha(0.9), nm, .{ .alignment = .center, .max_w = cw - 6 });
        cv.restore();
        // 触れる所: 行き先のフォルダ・消す・運ぶファイル
        if (!show_next and hit and s.touch == null) s.touch = .{ cx, cy };
    }
    cv.restore();
    // 運ぶ: 選んだファイルが行き先(フォルダならその上・無ければ右下)へ飛ぶ
    if (!show_next and (s.op == .move or s.op == .copy) and s.nargs >= 2) {
        if (s.cur.find(arg(0))) |si| {
            const from = cellPos(si, gx, gy, cw, chh, cols);
            const to = if (s.cur.find(arg(1))) |di| cellPos(di, gx, gy, cw, chh, cols) else [2]f32{ x + w - 40, y + h - 40 };
            const k = ease((d - 1.4) / 0.9);
            const px = from[0] + (to[0] - from[0]) * k;
            const py = from[1] + (to[1] - from[1]) * k - @sin(k * std.math.pi) * 30;
            icon(cv, px, py, s.cur.is_dir[si], Color.hex(0xffd479));
            s.touch = .{ px, py };
        }
    }
    // 何も選ばない操作(ls・作る・送る): 窓の真ん中あたりを撫でる
    if (s.touch == null) s.touch = .{ x + w * (0.3 + 0.4 * (0.5 + 0.5 * @sin(d * 1.6))), y + h * 0.55 };
    if (L.n == 0) _ = cv.text(x + w / 2, y + h / 2, 12, fg.alpha(0.5), "(空のフォルダ)", .{ .alignment = .center });
}

fn cellPos(i: usize, gx: f32, gy: f32, cw: f32, chh: f32, cols: usize) [2]f32 {
    return .{ gx + cw * @as(f32, @floatFromInt(i % cols)) + cw / 2, gy + chh * @as(f32, @floatFromInt(i / cols)) + 22 };
}

fn isArg(nm: []const u8) bool {
    for (0..s.nargs) |i| if (std.mem.eql(u8, arg(i), nm)) return true;
    return false;
}

fn opLabel() []const u8 {
    return switch (s.op) {
        .open => "移動",
        .list => "一覧",
        .discard => "削除",
        .move => "移動・名前を変える",
        .copy => "コピー",
        .create => "作る",
        .send => "送る",
        .write, .none => "",
    };
}

/// ホームを ~ に
fn shortPath(p: []const u8) []const u8 {
    return p; // shortcut: ホームを ~ に縮めない(バッファが要る)。長いときは max_w で「…」になる
}

/// フォルダ(つまみの付いた板)・ファイル(角を折った紙)
fn icon(cv: *gfx.Canvas, cx: f32, cy: f32, is_dir: bool, col: Color) void {
    if (is_dir) {
        cv.rect(cx - 18, cy - 15, 15, 6, 2, col.alpha(0.9));
        cv.rect(cx - 18, cy - 11, 36, 25, 4, col.alpha(0.85));
        cv.rect(cx - 18, cy - 6, 36, 20, 4, col.alpha(0.55));
    } else {
        cv.rect(cx - 13, cy - 16, 26, 32, 3, col.alpha(0.75));
        cv.rect(cx - 8, cy - 6, 16, 2, 1, Color.hex(0x000000).alpha(0.25));
        cv.rect(cx - 8, cy, 16, 2, 1, Color.hex(0x000000).alpha(0.25));
        cv.rect(cx - 8, cy + 6, 11, 2, 1, Color.hex(0x000000).alpha(0.25));
    }
}

fn drawEditor(app: *App, cv: *gfx.Canvas, x: f32, y: f32, w: f32, h: f32, acc: Color, t: f32) void {
    const fg = theme.text(app);
    const d = t - s.t0;
    _ = cv.text(x + 16, y + 26, 13, fg, std.fs.path.basename(s.file[0..s.file_len]), .{ .bold = true, .max_w = w - 32 });
    cv.rect(x + 12, y + 38, w - 24, 1, 0, fg.alpha(0.15));
    const lh: f32 = 19;
    const fs: f32 = 12;
    const lx = x + 18;
    const ly = y + 58;
    const rows: usize = @intFromFloat(@max(1, (h - 70) / lh));
    const done = s.end_t > 0 and t >= s.end_t;
    const P = if (done) &s.after else &s.before;
    const n = @min(@max(P.n, 1), rows);
    // 書いている行: 書き終えるまで、上から順に 1 行ずつペンでなぞる(繰り返し)
    const per: f32 = 1.6;
    const cur_line: usize = if (done) n else @as(usize, @intFromFloat(@mod(@max(d - 0.6, 0) / per, @as(f32, @floatFromInt(n)))));
    const frac = if (done) 1 else @mod(@max(d - 0.6, 0) / per, 1.0);
    cv.save();
    cv.setClip(x + 4, y + 40, w - 8, h - 44);
    defer cv.setClip(0, 0, 0, 0); // restore ではクリップは戻らない
    for (0..n) |i| {
        const yy = ly + lh * @as(f32, @floatFromInt(i));
        const txt = if (i < P.n) P.line(i) else "";
        const changed = done and lineChanged(i);
        if (changed) {
            const k = 1 - ease((t - s.end_t - 0.2) / 1.8);
            cv.rect(x + 10, yy - 14, w - 20, lh, 4, acc.alpha(0.12 + 0.3 * k));
        }
        _ = cv.text(lx, yy, fs, if (changed) acc else fg.alpha(0.8), txt, .{ .max_w = w - 36 });
        if (!done and i == cur_line) {
            // ペンの通った所まで、光る下線
            const tw = @min(cv.measure(txt, fs, false), w - 36);
            const px = lx + @max(tw, 40) * frac;
            cv.rect(lx, yy + 4, px - lx, 2, 1, acc.alpha(0.8));
            s.touch = .{ px, yy };
        }
    }
    cv.restore();
    if (done) {
        var nb: [64]u8 = undefined;
        const nch = changedCount();
        const msg = if (nch > 0) std.fmt.bufPrint(&nb, "書き直した行 {d}", .{nch}) catch "" else "変わっていません";
        _ = cv.text(x + w - 16, y + 26, 11, acc, msg, .{ .alignment = .right });
        if (s.touch == null) s.touch = .{ x + w - 60, y + 22 };
    }
}

/// AI の端末: 打った行が光の帯で下から積もっていく(中身の文字は分からないので、文字らしいものは書かない)
fn drawTerminal(app: *App, cv: *gfx.Canvas, x: f32, y: f32, w: f32, h: f32, acc: Color, t: f32) void {
    const fg = theme.text(app);
    cv.rect(x + 6, y + 38, w - 12, h - 44, 11, Color.hex(0x05070d).alpha(0.55));
    for ([_]u32{ 0xff6b6b, 0xffd479, 0x5ee6a0 }, 0..) |col, i| cv.rect(x + 16 + 15 * @as(f32, @floatFromInt(i)), y + 16, 9, 9, 4.5, Color.hex(col).alpha(0.85));
    _ = cv.text(x + 68, y + 26, 13, fg, arg(0), .{ .bold = true, .max_w = w * 0.45 });
    _ = cv.text(x + w - 16, y + 26, 12, acc, s.note[0..s.note_len], .{ .alignment = .right });
    const lh: f32 = 18;
    const per: f32 = 1.3; // 1 行を打つ秒数
    const rows: usize = @intFromFloat(@max(2, (h - 66) / lh));
    const at = if (s.typing) @max(t - s.type_t - 0.6, 0) / per else 0;
    const cur: usize = @intFromFloat(at);
    const first = cur -| (rows - 1);
    for (first..cur + 1) |n| {
        const yy = y + 60 + lh * @as(f32, @floatFromInt(n - first));
        // 行ごとに決まった長さと字下げ(番号から作る)
        const hash = std.hash.Wyhash.hash(7, std.mem.asBytes(&n));
        const indent: f32 = @floatFromInt(hash % 3 * 14);
        const full = (w - 70 - indent) * (0.3 + 0.7 * @as(f32, @floatFromInt(hash >> 8 & 255)) / 255);
        const done = n < cur;
        const len = if (done) full else full * (at - @floor(at));
        if (n % 4 == 0) _ = cv.text(x + 16, yy + 4, 12, acc, "❯", .{});
        cv.rect(x + 32 + indent, yy - 3, len, 6, 3, if (n % 4 == 0) acc.alpha(0.75) else fg.alpha(0.38));
        if (!done) {
            // カーソル(打っていない間は点滅)と、指の触れる所
            if (s.typing or @mod(t, 1.1) < 0.6) cv.rect(x + 34 + indent + len, yy - 7, 7, 14, 1, acc.alpha(0.95));
            s.touch = .{ x + 37 + indent + len, yy };
        }
    }
}

fn lineChanged(i: usize) bool {
    if (i >= s.after.n) return false;
    if (i >= s.before.n) return true;
    return !std.mem.eql(u8, s.before.line(i), s.after.line(i));
}

fn changedCount() usize {
    var k: usize = 0;
    for (0..s.after.n) |i| {
        if (lineChanged(i)) k += 1;
    }
    return k;
}

fn ease(x: f32) f32 {
    const v = std.math.clamp(x, 0, 1);
    return v * v * (3 - 2 * v);
}

test "フォルダを読み、cd の行き先へ切り替え、エディタで変わった行を数える" {
    const tt = std.testing;
    var tmp = tt.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.makeDir("src");
    try tmp.dir.writeFile(.{ .sub_path = "b.txt", .data = "one\ntwo\n" });
    try tmp.dir.writeFile(.{ .sub_path = ".hidden", .data = "" });
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &pb);
    try tt.expect(begin(.open, root, "cd src", 0));
    try tt.expectEqual(@as(usize, 2), s.cur.n); // 隠しファイルは出さない
    try tt.expectEqualStrings("src", s.cur.name(0)); // フォルダが先
    try tt.expect(isArg("src"));
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    const sub = try tmp.dir.realpath("src", &sb);
    end(sub, true, 1);
    try tt.expect(s.has_next and s.next.n == 0);
    // エディタ: 2 行目を書き直す
    try tt.expect(begin(.write, root, "nvim b.txt", 0));
    try tt.expectEqual(@as(usize, 3), s.before.n);
    try tmp.dir.writeFile(.{ .sub_path = "b.txt", .data = "one\nTWO\n" });
    end(null, true, 5);
    try tt.expectEqual(@as(usize, 1), changedCount());
    try tt.expect(!begin(.write, "relative", "vim x", 0)); // 端末の場所が分からないときはしない
}

test "AI の端末: 打っている間だけ忙しく、ファイルの窓とは別に開いたまま" {
    const tt = std.testing;
    terminal("Claude Code", "考えています…", true, 100);
    try tt.expect(busy(100.5) and kind() == .terminal);
    try tt.expect(active(100 + 3600)); // 長く考えていても閉じない
    terminal("Claude Code", "確認を待っています", false, 3701);
    try tt.expect(active(3701) and !busy(3701) and openedAt() == 100);
    close(3702);
    try tt.expect(!active(3703));
}
