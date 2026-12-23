// OS がしていることを、キャラクターのまわりに浮かぶ端末で見せる(近未来の操作卓のように、3 枚まで)。
//   手元の窓: いま操作しているもの。キャラクターはペンを持ち、ペン先で触れて・書いて操作する(腕はペン先が届くように動く)
//     ファイル(cd・ls・rm・mv・cp・mkdir・git): フォルダを引き出して開き、ページをめくって中身を探す。
//       cd は行き先に触れてフォルダを閉じ、行き先のフォルダを引き出す / rm は名前に線を引いて消す /
//       mv・cp は項目を持ち上げて運ぶ / mkdir・touch は新しい名前を書き込む / git commit・push はページが光って送られる
//       (指の骨のあるモデルでは、この窓の代わりに筒のパネルの小さなファイルマネージャー: mini、filer.zig、lib/filer.zig)
//     エディタ(vim など): そのファイルを紙に開き、ペンで 1 行ずつ書き直す。閉じたら読み直し、変わった行を光らせる
//     端末: 実行するコマンドをペンで書き、出力が下に出る(AI のツール呼び出し・キャラクター自身が OS を見回るコマンド)
//   カーネル: /proc の数(文脈の切り替え・割り込み・プロセスの生成の 1 秒あたり、負荷、メモリ)と、起動したプロセス
//   シェル: 端末で打ったコマンドと、その結果・AI が実行したもの
// 中身は本物(フォルダの一覧・ファイルの行・コマンド・/proc の値)。値を読むのは character.zig(と platform/sys.zig)で、
// この部品は渡された行を描くだけ。Wayland にも GL にも触れない(Canvas に描く)
const std = @import("std");
const gfx = @import("../gfx/gfx.zig");
const theme = @import("../gfx/theme.zig");
const anim = @import("../gfx/anim.zig");
const App = @import("../core/app.zig").App;
const lib = @import("ame-character");
const filer = @import("ame_lib").filer;
const Color = anim.Color;

const MAX = 24;
const NAME = 64;
const LINES = 12;
const COLS = 96;
/// フォルダの 1 ページの行数
const ROWS = 8;

pub const Kind = enum { files, editor, terminal };
/// 端末の行の種類(色が変わる)
pub const LineKind = enum { cmd, out, ok, err, info };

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

/// 端末の 1 行。t: 見え始める時刻(コマンドは書き始め、出力は書き終えた後)
const Line = struct {
    buf: [COLS]u8 = undefined,
    len: u8 = 0,
    kind: LineKind = .out,
    t: f32 = 0,

    fn text(self: *const Line) []const u8 {
        return self.buf[0..self.len];
    }

    /// 制御文字は空白に。長ければ切る(UTF-8 の文字の途中では切らない)
    fn set(self: *Line, kind_: LineKind, txt: []const u8, t: f32) void {
        var l: usize = 0;
        for (txt) |ch| {
            if (l >= COLS) break;
            self.buf[l] = if (ch < 0x20 or ch == 0x7f) ' ' else ch;
            l += 1;
        }
        while (l > 0 and !std.unicode.utf8ValidateSlice(self.buf[0..l])) l -= 1;
        self.len = @intCast(l);
        self.kind = kind_;
        self.t = t;
    }
};

/// 新しい行ほど後ろ。古いものから押し出される
fn Ring(comptime N: usize) type {
    return struct {
        lines: [N]Line = [_]Line{.{}} ** N,
        n: usize = 0,

        const Self = @This();
        fn push(self: *Self, kind_: LineKind, txt: []const u8, t: f32) void {
            self.lines[self.n % N].set(kind_, txt, t);
            self.n += 1;
        }
        /// 新しいものから i 番目(0 = いちばん新しい)
        fn back(self: *const Self, i: usize) ?*const Line {
            if (i >= @min(self.n, N)) return null;
            return &self.lines[(self.n - 1 - i) % N];
        }
    };
}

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
    /// 筒の「ファイル」のパネルで見せる(横の窓は描かない)
    mini: bool = false,
    plan: filer.Plan = .{},
    /// エディタ: ファイルの場所・前と後の中身
    file: [512]u8 = undefined,
    file_len: usize = 0,
    before: Paper = .{},
    after: Paper = .{},
    /// 端末: 今の様子・(AI が)考えているか・書く行・書き終えて空く時刻
    note: [64]u8 = undefined,
    note_len: usize = 0,
    typing: bool = false,
    term: Ring(32) = .{},
    free_t: f32 = 0,
    /// OS を見回る(キャラクターが自分でコマンドを書く)。終える時刻
    monitor: bool = false,
    monitor_end: f32 = 0,
    /// ペン先の行き先(画面の座標)。draw で決める
    touch: ?[2]f32 = null,
};

var s: State = .{};
/// 横の 2 枚(開き直しても続きから)
var kern_lines: Ring(24) = .{};
var shell_lines: Ring(24) = .{};

/// 先に届いた終わり(zsh は始まりと終わりを裏で送るので、すぐ終わる cd などは順番が入れ替わる)
var early: struct { cwd: [512]u8 = undefined, len: usize = 0, ok: bool = true, t: f32 = -100 } = .{};

pub fn active(t: f32) bool {
    if (!s.on) return false;
    if (s.monitor and s.closing_t == 0 and t > @max(s.monitor_end, s.free_t) + 1.2) s.closing_t = t; // 見回りを終えた
    // 終わったあとも、端末で作業している間は開いたまま(閉じるのは close: 端末・エディタ以外の窓へ移ったとき)
    if (s.kind != .terminal and s.end_t > 0 and s.closing_t == 0 and t - s.end_t > after()) s.closing_t = t; // 終わって少ししたら片付ける(OS の見回りに戻る)
    if (s.closing_t > 0 and t - s.closing_t > 0.4) s.on = false;
    if (s.end_t == 0 and s.kind == .files and t - s.t0 > 8) s.on = false; // 終わりを送らない古いシェル
    if (!(s.kind != .files and s.end_t == 0) and t - @max(s.t0, s.end_t) > KEEP) s.on = false; // エディタを開いている間は別。何も打たないまま長くたった(窓の切り替えが分からない River 0.3 など)
    return s.on;
}

/// 開いたままの窓を、ふわっと閉じる
pub fn close(t: f32) void {
    if (s.on and s.closing_t == 0) s.closing_t = t;
}

/// AI の端末を開く・続ける(character.zig が、AI が動いている間は毎コマ呼ぶ)。label: 道具の名前、note: 今の様子、typing: 考えているか
pub fn terminal(label: []const u8, note: []const u8, typing: bool, t: f32) void {
    if (!active(t) or s.kind != .terminal or s.monitor or s.closing_t > 0) s = .{ .on = true, .kind = .terminal, .t0 = t };
    setLabel(label);
    s.note_len = @min(note.len, s.note.len);
    @memcpy(s.note[0..s.note_len], note[0..s.note_len]);
    s.typing = typing;
}

/// OS を見回る端末を開く(キャラクターが止まっている間の、いつもの作業)。dur 秒のあいだ、wantsCommand のたびにコマンドを書く
pub fn monitor(label: []const u8, dur: f32, t: f32) void {
    s = .{ .on = true, .kind = .terminal, .t0 = t, .monitor = true, .monitor_end = t + dur, .free_t = t + 0.6 };
    setLabel(label);
}

fn setLabel(label: []const u8) void {
    s.arg_lens[0] = @intCast(@min(label.len, NAME));
    @memcpy(s.args[0][0..s.arg_lens[0]], label[0..s.arg_lens[0]]);
}

pub fn monitoring() bool {
    return s.on and s.monitor;
}

/// 見回りで、次のコマンドを書く頃か(前の出力を読む間をおく)
pub fn wantsCommand(t: f32) bool {
    return active(t) and s.monitor and s.closing_t == 0 and t < s.monitor_end and t > s.free_t + 1.4;
}

/// 端末にコマンドを書く(ペンで 1 文字ずつ)。out: その出力(行ごと。書き終えてから出る)。前のものを書いている間は、その後に続ける
pub fn run(cmd: []const u8, out: []const u8, t: f32) void {
    if (!active(t) or s.kind != .terminal) return;
    const start = @max(t, s.free_t);
    const dur = writeDur(cmd.len);
    s.term.push(.cmd, cmd, start);
    var at = start + dur + 0.15;
    var it = std.mem.splitScalar(u8, out, '\n');
    var k: usize = 0;
    while (it.next()) |l| : (k += 1) {
        if (k >= 8) break;
        if (std.mem.trim(u8, l, " \t\r").len == 0) continue; // 空の行は詰める
        s.term.push(.out, l, at);
        at += 0.06;
    }
    s.free_t = at + 0.2;
}

/// コマンドを書く長さ(秒)
fn writeDur(n: usize) f32 {
    return std.math.clamp(@as(f32, @floatFromInt(n)) * 0.055, 0.5, 2.4);
}

/// シェルの窓に 1 行(端末で打ったコマンド・その結果・AI が実行したもの)
pub fn shell(k: LineKind, txt: []const u8, t: f32) void {
    shell_lines.push(k, txt, t);
}

/// 筒のパネルに、シェル・カーネルの行を下から積む(drum.zig)
pub fn drawLines(cv: *gfx.Canvas, which: enum { shell, kern }, r: [4]f32, fs: f32, fg: Color, acc: Color, t: f32) void {
    switch (which) {
        .shell => _ = drawRing(cv, &shell_lines, r[0], r[1], r[2], r[3], fs, fs * 1.4, fg, acc, t, false),
        .kern => _ = drawRing(cv, &kern_lines, r[0], r[1], r[2], r[3], fs, fs * 1.4, fg, acc, t, false),
    }
}

/// カーネルの窓に 1 行
pub fn kern(k: LineKind, txt: []const u8, t: f32) void {
    kern_lines.push(k, txt, t);
}

/// 操作している最中か(コマンドの間と、終わってからの切り替えの間)。キャラクターがペンを動かすのはこの間だけ
pub fn busy(t: f32) bool {
    if (!active(t) or s.closing_t != 0) return false;
    if (s.kind == .terminal) return s.typing or (s.monitor and t < s.monitor_end) or t < s.free_t;
    return s.end_t == 0 or t - s.end_t < lingerAfterEnd();
}

/// ペン先を届かせる所(画面の座標)。操作していないときは null
pub fn pen(t: f32) ?[2]f32 {
    return if (busy(t)) s.touch else null;
}

/// 今の窓を開いた時刻(窓の場所を決め直すかどうかに使う)
pub fn openedAt() f32 {
    return s.t0;
}

/// コマンドが終わってから、窓を出しておく長さ(秒)
fn after() f32 {
    return if (s.mini) 2.2 else 8;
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
    return pulse(d, touchTime()) + if (s.end_t > 0) pulse(t - s.end_t, 0.15) else 0;
}

fn pulse(d: f32, at: f32) f32 {
    const x = (d - at) / 0.18;
    return if (x < -1 or x > 1) 0 else 1 - @abs(x);
}

fn lingerAfterEnd() f32 {
    return if (s.mini) after() - 0.65 else if (s.kind == .editor) 3.2 else 2.8; // 手を下ろし終えたら、筒の作業へ
}

/// フォルダを開いてから、目当ての項目のページまでめくり、ペンで触れるまで(秒)
fn touchTime() f32 {
    return FLIP_AT + @as(f32, @floatFromInt(wantPage(&s.cur))) * FLIP_EACH + 0.3;
}

/// ページをめくり始める時刻(開いてから)と、1 枚の長さ
const FLIP_AT: f32 = 0.95;
const FLIP_EACH: f32 = 0.55;

fn pages(L: *const Listing) usize {
    return @max(1, (L.n + ROWS - 1) / ROWS);
}

/// 目当ての項目(引数の名前)の番号
fn target(L: *const Listing) ?usize {
    for (0..L.n) |i| if (isArg(L.name(i))) return i;
    return null;
}

/// めくって行くページ: 目当ての項目のページ。一覧(ls)は最後まで
fn wantPage(L: *const Listing) usize {
    if (target(L)) |i| return i / ROWS;
    return if (s.op == .list) pages(L) - 1 else 0;
}

/// 小さなファイルマネージャーの今の様子。d: 開いてからの秒、e: コマンドの結果が出てからの秒(まだなら −1)
pub const Mini = struct { plan: *const filer.Plan, d: f32, e: f32, ok: bool, cwd: []const u8, next: []const u8, label: []const u8 };

/// 小さなファイルマネージャーを出していれば、その様子
pub fn mini(t: f32) ?Mini {
    if (!isMini() or !active(t) or s.closing_t > 0) return null;
    return .{
        .plan = &s.plan,
        .d = t - s.t0,
        .e = if (s.end_t > 0 and t >= s.end_t) t - s.end_t else -1,
        .ok = s.ok,
        .cwd = s.cur.path(),
        .next = s.next.path(),
        .label = if (s.op == .create) (if (s.plan.held.dir) "mkdir" else "touch") else opLabel(),
    };
}

pub fn isMini() bool {
    return s.on and s.mini;
}

/// 端末の今のフォルダ(ふだん筒の「ファイル」に映すもの)。何も打っていなければホーム
var folder: Listing = .{};

pub fn folderPath() []const u8 {
    if (folder.dir_len == 0) folder.load(std.posix.getenv("HOME") orelse "/");
    return folder.path();
}

pub fn folderItems(out: []filer.Item) []filer.Item {
    return itemsOf(&folder, out);
}

/// cd の行き先の中身
pub fn miniNext(out: []filer.Item) []filer.Item {
    return itemsOf(&s.next, out);
}

fn itemsOf(L: *const Listing, out: []filer.Item) []filer.Item {
    const n = @min(L.n, out.len);
    for (out[0..n], 0..) |*x, i| x.* = filer.Item.init(L.name(i), L.is_dir[i]);
    return out[0..n];
}

/// 引数がフォルダか(開いて中は見ない)
fn isDir(cwd: []const u8, p: []const u8) bool {
    if (p.len == 0) return false;
    var d = std.fs.openDirAbsolute(cwd, .{}) catch return false;
    defer d.close();
    const st = d.statFile(p) catch return false;
    return st.kind == .directory;
}

/// 演技を始める(コマンドの前)。cwd: 端末の今のフォルダ。small: 筒の「ファイル」のパネルで見せる(git の送信とエディタは横の窓)
pub fn begin(op: lib.shellact.Act, cwd: []const u8, line: []const u8, t: f32, small: bool) bool {
    if (op == .none or cwd.len == 0 or cwd[0] != '/') return false;
    const was_open = isMini() and s.closing_t == 0;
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
    if (small) if (std.meta.stringToEnum(filer.Op, @tagName(op))) |o| {
        const args = filer.parse(line);
        var buf: [MAX]filer.Item = undefined;
        s.plan = filer.plan(o, args, itemsOf(&s.cur, &buf), isDir(cwd, args.first), isDir(cwd, args.last));
        s.mini = true;
        if (was_open) s.t0 = t - filer.OPEN - 0.2; // 続けて打った: 開いたまま次の操作へ
    };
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
    s.end_t = @max(t, s.t0 + if (s.mini) filer.releaseAt(&s.plan) + 0.05 else touchTime() + 0.5); // 触れてから切り替える
    s.ok = ok;
    if (s.kind == .editor) {
        s.after.load(s.file[0..s.file_len]);
        return;
    }
    const d = cwd orelse s.cur.path();
    if (d.len == 0 or d[0] != '/') return;
    s.next.load(d);
    folder = s.next;
    s.has_next = true;
}

// ---- 描く ----

const GREEN = 0x5ee6a0;
const RED = 0xff6b6b;
const YELLOW = 0xffd479;

/// m: 手元の窓 (x, y, w, h)、body: キャラクターの体の矩形、scr: 画面の大きさ(論理)、
/// hand・wrist: ペンを持つ手の指先と手首(同じ座標。無ければペンは描かない)
pub fn draw(app: *App, cv: *gfx.Canvas, m: [4]f32, body: [4]f32, scr: [2]f32, hand: ?[2]f32, wrist: ?[2]f32, t: f32) void {
    if (!active(t)) return;
    const d = t - s.t0;
    // 開く・閉じる(ふわっと拡大して)
    var a = ease(d / 0.35);
    if (s.closing_t > 0) a = @min(a, 1 - ease((t - s.closing_t) / 0.4));
    if (a <= 0.01) return;
    const acc = if (!s.ok) Color.hex(RED) else theme.accent(app);
    const fg = theme.text(app);
    // 横の 2 枚: カーネル(手元の窓の上、体から離れる側へ)・シェル(体の反対側)
    const sd: f32 = if (m[0] + m[2] / 2 > body[0] + body[2] / 2) 1 else -1;
    const kw = m[2] * 0.92;
    const kh = m[3] * 0.78;
    var ky = m[1] - kh - 14;
    if (ky < 8) ky = m[1] + m[3] + 14;
    const kr = fit(.{ m[0] + sd * m[2] * 0.4, ky, kw, kh }, scr);
    const lw = m[2] * 0.86;
    const lr = fit(.{ if (sd > 0) body[0] - body[2] * 0.7 - lw else body[0] + body[2] * 1.7, m[1] + m[3] * 0.2, lw, m[3] }, scr); // 体(芯の幅)の向こう、腕の外
    var kb: [48]u8 = undefined;
    if (open(cv, kr, a * ease((d - 0.15) / 0.35))) {
        defer cv.restore();
        panel(app, cv, kr, "KERNEL", "/proc", acc, fg, t);
        _ = drawRing(cv, &kern_lines, kr[0] + 12, kr[1] + 34, kr[2] - 24, kr[3] - 40, 10.5, 14, fg, acc, t, false);
    }
    if (open(cv, lr, a * ease((d - 0.3) / 0.35))) {
        defer cv.restore();
        panel(app, cv, lr, "SHELL", std.fmt.bufPrint(&kb, "{d} 件", .{shell_lines.n}) catch "", acc, fg, t);
        _ = drawRing(cv, &shell_lines, lr[0] + 12, lr[1] + 34, lr[2] - 24, lr[3] - 40, 11, 15, fg, acc, t, false);
    }
    // 手元の窓
    s.touch = null;
    if (open(cv, m, a)) {
        defer cv.restore();
        switch (s.kind) {
            .files => {
                panel(app, cv, m, "FILES", opLabel(), acc, fg, t);
                drawFiles(cv, m[0], m[1], m[2], m[3], acc, fg, t);
            },
            .editor => {
                panel(app, cv, m, "EDIT", std.fs.path.basename(s.file[0..s.file_len]), acc, fg, t);
                drawEditor(cv, m[0], m[1], m[2], m[3], acc, fg, t);
            },
            .terminal => {
                panel(app, cv, m, arg(0), s.note[0..s.note_len], acc, fg, t);
                const keep = cv.clip;
                defer cv.clip = keep;
                cv.clipWithin(m[0] + 4, m[1] + 32, m[2] - 8, m[3] - 36);
                s.touch = drawRing(cv, &s.term, m[0] + 14, m[1] + 36, m[2] - 28, m[3] - 44, 12, 17, fg, acc, t, true);
                // 書いていない間は、最後の行の下で待つ
                if (s.touch == null) s.touch = .{ m[0] + 40 + 8 * @sin(t * 0.9), m[1] + m[3] - 14 };
            },
        }
    }
    // ペン: 手に持ち、ペン先を書く所へ向ける(腕が届いていれば、ペン先がそのまま書く所に来る)
    if (busy(t)) if (hand) |h| if (wrist) |wr| drawPen(cv, h, wr, s.touch, acc);
}

/// 窓の矩形を画面の中へ
fn fit(r: [4]f32, scr: [2]f32) [4]f32 {
    return .{ std.math.clamp(r[0], 8, @max(8, scr[0] - r[2] - 8)), std.math.clamp(r[1], 8, @max(8, scr[1] - r[3] - 8)), r[2], r[3] };
}

/// 窓を開く・閉じる動き(拡大して現れる)。描くなら true(呼んだ側が restore する)
fn open(cv: *gfx.Canvas, r: [4]f32, a: f32) bool {
    if (a <= 0.01) return false;
    cv.save();
    cv.opacity(a);
    cv.scaleAbout(r[0] + r[2] / 2, r[1] + r[3] / 2, 0.92 + 0.08 * a);
    return true;
}

/// 浮かぶ操作卓の窓: ガラス・見出し・四隅の印・ゆっくり流れる走査線
fn panel(app: *App, cv: *gfx.Canvas, r: [4]f32, title: []const u8, right: []const u8, acc: Color, fg: Color, t: f32) void {
    const x = r[0];
    const y = r[1];
    const w = r[2];
    const h = r[3];
    // ホログラムの窓: 透けて、後ろに伸ばした腕が見える(ガラスは壁紙を写すので、腕を隠してしまう)
    _ = app;
    cv.rectBorder(x, y, w, h, 14, Color.hex(0x06101e).alpha(0.42), acc.alpha(0.7), 1.2);
    cv.rect(x + 4, y + 4, w - 8, 24, 10, acc.alpha(0.1));
    cv.rect(x + 4, y + 30, w - 8, h - 34, 10, Color.hex(0x03060c).alpha(0.22));
    const c = acc.alpha(0.8);
    for ([_][2]f32{ .{ x + 3, y + 3 }, .{ x + w - 15, y + 3 }, .{ x + 3, y + h - 5 }, .{ x + w - 15, y + h - 5 } }) |p| cv.rect(p[0], p[1], 12, 2, 1, c);
    for ([_][2]f32{ .{ x + 3, y + 3 }, .{ x + w - 5, y + 3 }, .{ x + 3, y + h - 15 }, .{ x + w - 5, y + h - 15 } }) |p| cv.rect(p[0], p[1], 2, 12, 1, c);
    cv.rect(x + 12, y + 12, 7, 7, 3.5, acc.alpha(0.55 + 0.4 * @sin(t * 3)));
    _ = cv.text(x + 26, y + 21, 11.5, fg, title, .{ .bold = true, .max_w = w * 0.5 });
    _ = cv.text(x + w - 14, y + 21, 10.5, fg.alpha(0.6), right, .{ .alignment = .right, .max_w = w * 0.42 });
    cv.rect(x + 6, y + 30 + @mod(t * 0.18, 1.0) * (h - 36), w - 12, 1.5, 0, acc.alpha(0.12));
}

/// 端末の行を下から積む(見え始める前の行は出さない)。pen_on: いちばん新しいコマンドを、ペンで書いている途中なら少しずつ見せ、ペン先を返す
fn drawRing(cv: *gfx.Canvas, ring: anytype, x: f32, y: f32, w: f32, h: f32, fs: f32, lh: f32, fg: Color, acc: Color, t: f32, pen_on: bool) ?[2]f32 {
    const rows: usize = @intFromFloat(@max(1, h / lh));
    var nib: ?[2]f32 = null;
    var row: usize = 0;
    var i: usize = 0;
    while (row < rows) : (i += 1) {
        const l = ring.back(i) orelse break;
        if (l.t > t) continue;
        const yy = y + h - lh * @as(f32, @floatFromInt(row)) - lh * 0.3;
        row += 1;
        const txt = l.text();
        var tx = x;
        if (l.kind == .cmd) {
            _ = cv.text(x, yy, fs, acc, "❯", .{ .bold = true });
            tx = x + fs * 1.3;
        }
        const col = switch (l.kind) {
            .cmd => fg,
            .out => fg.alpha(0.72),
            .ok => Color.hex(GREEN),
            .err => Color.hex(RED),
            .info => acc.alpha(0.9),
        };
        const dur = writeDur(txt.len);
        if (pen_on and l.kind == .cmd and t < l.t + dur) {
            // ペンで書いている: ペン先まで見せ、ペン先にインクのにじみ
            const tw = @min(cv.measure(txt, fs, false), x + w - tx);
            const px = tx + tw * ease((t - l.t) / dur);
            const keep = cv.clip;
            cv.clipWithin(tx - 2, yy - lh, px - tx + 2, lh + 6);
            _ = cv.text(tx, yy, fs, col, txt, .{ .max_w = x + w - tx });
            cv.clip = keep;
            cv.rect(px - 4, yy - fs * 0.45 - 4, 8, 8, 4, acc.alpha(0.35));
            cv.rect(px - 1.5, yy - fs * 0.45 - 1.5, 3, 3, 1.5, acc);
            nib = .{ px, yy - fs * 0.4 };
        } else _ = cv.text(tx, yy, fs, col, txt, .{ .max_w = x + w - tx });
    }
    return nib;
}

/// ペン: 指先 hand で握り、ペン先を書く所 to へ向ける(届かなければ、その向きへ 26 だけ)。軸は手首の側へ
fn drawPen(cv: *gfx.Canvas, hand: [2]f32, wrist: [2]f32, to: ?[2]f32, acc: Color) void {
    var nib = hand;
    var dx = wrist[0] - hand[0];
    var dy = wrist[1] - hand[1] - 30;
    if (to) |p| {
        const tx = p[0] - hand[0];
        const ty = p[1] - hand[1];
        const tl = @sqrt(tx * tx + ty * ty);
        if (tl > 1) {
            const k = @min(tl, 26) / tl;
            nib = .{ hand[0] + tx * k, hand[1] + ty * k };
            dx = -tx / tl;
            dy = -ty / tl - 0.6; // 上へ寝かせて持つ
        }
    }
    const l = @sqrt(dx * dx + dy * dy);
    if (l < 1e-3) return;
    dx /= l;
    dy /= l;
    const len: f32 = 48;
    const p0 = [2]f32{ nib[0] + dx * 7, nib[1] + dy * 7 };
    const p1 = [2]f32{ nib[0] + dx * len, nib[1] + dy * len };
    cv.line(p0[0], p0[1], p1[0], p1[1], 6, Color.hex(0x141a28).alpha(0.92));
    cv.line(p0[0], p0[1], p1[0], p1[1], 2.5, Color.hex(0xe8eef8).alpha(0.85));
    cv.line(nib[0] + dx * 30, nib[1] + dy * 30, nib[0] + dx * 34, nib[1] + dy * 34, 7, acc);
    cv.line(nib[0], nib[1], p0[0], p0[1], 2.5, acc);
    cv.rect(nib[0] - 4, nib[1] - 4, 8, 8, 4, acc.alpha(0.4));
}

/// フォルダの本: 引き出して開き、ページをめくって目当ての項目に触れる
fn drawFiles(cv: *gfx.Canvas, x: f32, y: f32, w: f32, h: f32, acc: Color, fg: Color, t: f32) void {
    const d = t - s.t0;
    const e: f32 = if (s.end_t > 0 and t >= s.end_t) t - s.end_t else -1;
    const bx = x + 12;
    const by = y + 42;
    const bw = w - 24;
    const bh = h - 52;
    const pw = bw / 2;
    const spine = bx + pw;
    var L: *const Listing = &s.cur;
    var dd = d; // このフォルダを出してから
    var open_k = ease((d - 0.45) / 0.4);
    var drop = 1 - ease(d / 0.45); // 0 = 置いた所、1 = 下にしまってある
    var lift: f32 = 0; // 上へ送る(git)
    var fresh = false; // 終わった後の中身(行き先のフォルダ・作った・消した後)
    if (e >= 0 and s.has_next) {
        if (s.op == .open) {
            if (e < 0.6) {
                open_k = 1 - ease(e / 0.35);
                drop = ease((e - 0.3) / 0.3);
            } else {
                L = &s.next;
                dd = e - 0.6;
                open_k = ease((dd - 0.45) / 0.4);
                drop = 1 - ease(dd / 0.45);
                fresh = true;
            }
        } else if (s.op == .send) {
            open_k = 1 - ease((e - 0.2) / 0.4);
            lift = ease((e - 0.55) / 0.6);
        } else if (e > 0.5 or s.op == .create) {
            L = &s.next;
            fresh = true;
        }
    }
    if (lift >= 0.99) return;
    const oy = drop * bh * 0.8 - lift * bh * 0.9;
    cv.save();
    defer cv.restore();
    const keep = cv.clip;
    defer cv.clip = keep;
    cv.clipWithin(x + 2, y + 32, w - 4, h - 34);
    cv.opacity((1 - lift) * (1 - drop * 0.7));
    cv.translate(0, oy);
    // ページ: 行き先のフォルダは最初のページ。ほかは目当ての項目のページまでめくる
    const wp: usize = if (fresh) (if (s.op == .open) 0 else if (target(L)) |i| i / ROWS else 0) else wantPage(L);
    const pf = std.math.clamp((dd - FLIP_AT) / FLIP_EACH, 0, @as(f32, @floatFromInt(wp)));
    const page: usize = @intFromFloat(@floor(pf));
    const flip = pf - @floor(pf);
    const paper = Color.hex(0xdfe8f5);
    var touch: ?[2]f32 = null;
    // 左のページ(表紙の裏): フォルダの名前・場所・中身の数
    if (open_k > 0.5) {
        const k = (open_k - 0.5) * 2;
        cv.rectBorder(bx, by, pw - 2, bh, 6, paper.alpha(0.08 * k), acc.alpha(0.3 * k), 1);
        const p = L.path();
        _ = cv.text(bx + 12, by + 24, 13, fg.alpha(k), if (p.len > 1) std.fs.path.basename(p) else p, .{ .bold = true, .max_w = pw - 24 });
        _ = cv.text(bx + 12, by + 42, 10, fg.alpha(0.55 * k), p, .{ .max_w = pw - 24 });
        var nb: [48]u8 = undefined;
        _ = cv.text(bx + 12, by + bh - 14, 10.5, acc.alpha(k), std.fmt.bufPrint(&nb, "{d} 項目 · {d}/{d}", .{ L.n, page + 1, pages(L) }) catch "", .{});
    }
    // 右のページ: 今のページ(めくっている間は、その下の次のページ)
    cv.rectBorder(spine + 2, by, pw - 2, bh, 6, paper.alpha(0.08), acc.alpha(0.3), 1);
    rowsOf(cv, L, if (flip > 0) page + 1 else page, spine + 2, by, pw - 2, bh, acc, fg, dd, e, fresh, true, &touch);
    // めくっているページ: 右で細くなり、背を越えて左で広がる
    if (flip > 0) {
        if (flip < 0.5) {
            const sw = (pw - 2) * (1 - flip * 2);
            const k2 = cv.clip;
            cv.clipWithin(spine + 2, by, sw, bh);
            cv.rect(spine + 2, by, pw - 2, bh, 6, Color.hex(0x0b1220).alpha(0.9));
            cv.rectBorder(spine + 2, by, pw - 2, bh, 6, paper.alpha(0.12), acc.alpha(0.3), 1);
            rowsOf(cv, L, page, spine + 2, by, pw - 2, bh, acc, fg, dd, e, fresh, false, &touch);
            cv.clip = k2;
            cv.rect(spine + 2 + sw - 12, by, 12, bh, 0, Color.hex(0x000000).alpha(0.25 * flip * 2));
        } else {
            const sw = (pw - 2) * (flip * 2 - 1);
            cv.rect(spine - sw, by, sw, bh, 6, Color.hex(0x0b1220).alpha(0.9));
            cv.rectBorder(spine - sw, by, sw, bh, 6, paper.alpha(0.16), acc.alpha(0.3), 1);
        }
        touch = .{ spine + (pw - 2) * (1 - flip * 2) + 4, by + bh * 0.85 }; // ページの端をつまんでめくる
    }
    // 表紙: 右に閉じた表紙が、背を軸に左へ開く
    if (open_k < 1) {
        const cover = acc.mix(Color.hex(0x1a2234), 0.35);
        if (open_k < 0.5) {
            const cw = pw * (1 - open_k * 2);
            cv.rect(spine + 10, by - 10, @min(cw, pw * 0.4), 14, 4, cover);
            cv.rect(spine, by, cw, bh, 6, cover.alpha(0.95));
            cv.rect(spine, by, cw, bh * 0.4, 6, Color.hex(0xffffff).alpha(0.06));
            if (cw > pw * 0.6) {
                const p = L.path();
                _ = cv.text(spine + cw / 2, by + bh / 2, 13, Color.hex(0xffffff), if (p.len > 1) std.fs.path.basename(p) else p, .{ .bold = true, .alignment = .center, .max_w = cw - 16 });
            }
            touch = .{ spine + cw - 6, by + bh * 0.5 };
        } else {
            const cw = pw * (open_k * 2 - 1);
            cv.rect(spine - cw, by, cw, bh, 6, cover.alpha(0.6));
        }
    }
    if (touch == null) touch = .{ spine + pw * (0.3 + 0.4 * (0.5 + 0.5 * @sin(d * 1.6))), by + bh * 0.55 };
    // 送ったフォルダが上へ飛んでいく間は、手を追わせない(見送る)
    if (lift == 0) s.touch = .{ touch.?[0], touch.?[1] + oy };
}

/// 右のページの行(ROWS 行)。live: 目当ての項目の演技(触れる・線を引く・運ぶ・書く)をする
fn rowsOf(cv: *gfx.Canvas, L: *const Listing, pg: usize, rx: f32, ry: f32, rw: f32, rh: f32, acc: Color, fg: Color, dd: f32, e: f32, fresh: bool, live: bool, touch: *?[2]f32) void {
    const rowh = (rh - 16) / ROWS;
    const tt = touchTime();
    if (L.n == 0) _ = cv.text(rx + rw / 2, ry + rh / 2, 11, fg.alpha(0.5), "(空のフォルダ)", .{ .alignment = .center });
    var i = pg * ROWS;
    while (i < @min(L.n, (pg + 1) * ROWS)) : (i += 1) {
        const r: f32 = @floatFromInt(i - pg * ROWS);
        const yy = ry + 12 + rowh * (r + 0.72);
        const nm = L.name(i);
        const hit = live and isArg(nm);
        var col = if (L.is_dir[i]) acc else fg.alpha(0.85);
        var alpha: f32 = 1;
        var reveal: f32 = 1;
        const ix = rx + 14;
        const tx = rx + 28;
        const tw = @min(cv.measure(nm, 11, false), rw - 40);
        if (hit and !fresh) switch (s.op) {
            .open => {
                cv.rect(rx + 5, yy - rowh * 0.72, rw - 10, rowh, 4, acc.alpha(0.12 + 0.4 * pulse(dd, tt)));
                touch.* = .{ tx + tw * 0.5, yy - 4 };
            },
            .discard => {
                // 名前に線を引いて、消す
                const k = ease((dd - tt) / 0.6);
                col = Color.hex(RED);
                cv.line(tx, yy - 4, tx + tw * k, yy - 4, 1.8, col);
                if (k < 1) touch.* = .{ tx + tw * k, yy - 4 };
                alpha = 1 - ease((dd - tt - 0.9) / 0.6);
            },
            .move, .copy => {
                // 持ち上げて、行き先へ運ぶ(行き先が同じページに無ければ、ページの外へ)
                col = Color.hex(YELLOW);
                const k = ease((dd - tt) / 0.9);
                var to = [2]f32{ rx + rw + 24, ry + rh * 0.15 };
                if (s.nargs >= 2) if (L.find(arg(1))) |di| if (di / ROWS == pg) {
                    to = .{ rx + 28, ry + 12 + rowh * (@as(f32, @floatFromInt(di - pg * ROWS)) + 0.72) };
                };
                if (k > 0) {
                    const px = tx + (to[0] - tx) * k;
                    const py = yy + (to[1] - yy) * k - @sin(k * std.math.pi) * 26;
                    cv.rect(px - 6, py - 14, tw + 14, 18, 5, Color.hex(YELLOW).alpha(0.22));
                    _ = cv.text(px, py, 11, Color.hex(YELLOW), nm, .{ .max_w = rw - 40 });
                    touch.* = .{ px + tw * 0.3, py - 5 };
                    if (s.op == .move) alpha = 1 - k * 0.75;
                } else touch.* = .{ tx + tw * 0.5, yy - 4 };
            },
            else => {},
        };
        if (live and !fresh and s.op == .send) col = col.mix(Color.hex(GREEN), ease((dd - tt - r * 0.06) / 0.5));
        if (live and !fresh and s.op == .list and touch.* == null and dd > FLIP_AT) {
            // 上から順に指でなぞって読む
            if (@as(usize, @intFromFloat(@mod((dd - FLIP_AT) / 0.2, @as(f32, ROWS)))) == i - pg * ROWS) {
                cv.rect(rx + 5, yy - rowh * 0.72, rw - 10, rowh, 4, acc.alpha(0.12));
                touch.* = .{ tx + tw, yy - 4 };
            }
        }
        if (live and fresh and s.op == .create and isArg(nm)) {
            // 新しい名前を書き込む
            reveal = ease((e - 0.2) / 0.8);
            col = Color.hex(GREEN);
            if (reveal < 1) touch.* = .{ tx + tw * reveal, yy - 4 };
        }
        if (alpha <= 0.02) continue;
        cv.save();
        defer cv.restore();
        cv.opacity(alpha);
        if (L.is_dir[i]) {
            cv.rect(ix - 7, yy - 12, 6, 3, 1, col);
            cv.rect(ix - 7, yy - 10, 14, 10, 2, col.alpha(0.85));
        } else cv.rect(ix - 5, yy - 12, 10, 13, 1.5, col.alpha(0.7));
        const keep = cv.clip;
        defer cv.clip = keep;
        if (reveal < 1) cv.clipWithin(tx - 2, yy - 16, tw * reveal + 2, 22);
        _ = cv.text(tx, yy, 11, if (L.is_dir[i] and col.r == acc.r) fg else col, nm, .{ .max_w = rw - 40 });
    }
}

fn isArg(nm: []const u8) bool {
    for (0..s.nargs) |i| if (std.mem.eql(u8, arg(i), nm)) return true;
    return false;
}

fn opLabel() []const u8 {
    return switch (s.op) {
        .open => "cd",
        .list => "ls",
        .discard => "rm",
        .move => "mv",
        .copy => "cp",
        .create => "作る",
        .send => "git",
        .write, .none => "",
    };
}

/// エディタ: ペンで 1 行ずつ書き直す(書いている行はペン先まで見せ、まだの行は薄く)
fn drawEditor(cv: *gfx.Canvas, x: f32, y: f32, w: f32, h: f32, acc: Color, fg: Color, t: f32) void {
    const d = t - s.t0;
    const lh: f32 = 19;
    const fs: f32 = 12;
    const lx = x + 18;
    const ly = y + 56;
    const rows: usize = @intFromFloat(@max(1, (h - 66) / lh));
    const done = s.end_t > 0 and t >= s.end_t;
    const P = if (done) &s.after else &s.before;
    const n = @min(@max(P.n, 1), rows);
    // 書いている行: 書き終えるまで、上から順に 1 行ずつ(繰り返し)
    const per: f32 = 1.6;
    const cur_line: usize = if (done) n else @as(usize, @intFromFloat(@mod(@max(d - 0.6, 0) / per, @as(f32, @floatFromInt(n)))));
    const frac = if (done) 1 else @mod(@max(d - 0.6, 0) / per, 1.0);
    const keep = cv.clip;
    defer cv.clip = keep;
    cv.clipWithin(x + 4, y + 32, w - 8, h - 36);
    for (0..n) |i| {
        const yy = ly + lh * @as(f32, @floatFromInt(i));
        const txt = if (i < P.n) P.line(i) else "";
        const changed = done and lineChanged(i);
        if (changed) {
            const k = 1 - ease((t - s.end_t - 0.2) / 1.8);
            cv.rect(x + 10, yy - 14, w - 20, lh, 4, acc.alpha(0.12 + 0.3 * k));
        }
        const col = if (changed) acc else if (!done and i > cur_line) fg.alpha(0.3) else fg.alpha(0.85);
        if (!done and i == cur_line) {
            const tw = @max(@min(cv.measure(txt, fs, false), w - 36), 40);
            const px = lx + tw * frac;
            _ = cv.text(lx, yy, fs, fg.alpha(0.3), txt, .{ .max_w = w - 36 });
            const k2 = cv.clip;
            cv.clipWithin(lx - 2, yy - lh, px - lx + 2, lh + 6);
            _ = cv.text(lx, yy, fs, fg, txt, .{ .max_w = w - 36 });
            cv.clip = k2;
            cv.rect(px - 4, yy - fs * 0.45 - 4, 8, 8, 4, acc.alpha(0.35));
            s.touch = .{ px, yy - fs * 0.4 };
        } else _ = cv.text(lx, yy, fs, col, txt, .{ .max_w = w - 36 });
    }
    if (done) {
        var nb: [64]u8 = undefined;
        const nch = changedCount();
        const msg = if (nch > 0) std.fmt.bufPrint(&nb, "書き直した行 {d}", .{nch}) catch "" else "変わっていません";
        _ = cv.text(x + w - 16, y + h - 12, 11, acc, msg, .{ .alignment = .right });
        if (s.touch == null) s.touch = .{ x + w - 60, y + h - 16 };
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
    try tt.expect(begin(.open, root, "cd src", 0, false));
    try tt.expectEqual(@as(usize, 2), s.cur.n); // 隠しファイルは出さない
    try tt.expectEqualStrings("src", s.cur.name(0)); // フォルダが先
    try tt.expect(isArg("src"));
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    const sub = try tmp.dir.realpath("src", &sb);
    end(sub, true, 1);
    try tt.expect(s.has_next and s.next.n == 0);
    // エディタ: 2 行目を書き直す
    try tt.expect(begin(.write, root, "nvim b.txt", 0, false));
    try tt.expectEqual(@as(usize, 3), s.before.n);
    try tmp.dir.writeFile(.{ .sub_path = "b.txt", .data = "one\nTWO\n" });
    end(null, true, 5);
    try tt.expectEqual(@as(usize, 1), changedCount());
    try tt.expect(!begin(.write, "relative", "vim x", 0, false)); // 端末の場所が分からないときはしない
}

/// Claude Code の PreToolUse の JSON から、端末に書く 1 行(Bash はコマンド、ほかは「道具 対象」)。
/// 長い JSON は途中で切れて届くので、JSON として読まずに、キーの後ろの文字列を拾う
pub fn toolLine(json: []const u8, buf: []u8) ?[]const u8 {
    var nb: [48]u8 = undefined;
    const tool = jsonStr(json, "tool_name", &nb) orelse return null;
    var w = std.io.fixedBufferStream(buf);
    if (!std.mem.eql(u8, tool, "Bash")) w.writer().print("{s} ", .{tool}) catch {};
    const at = w.pos;
    for ([_][]const u8{ "command", "file_path", "pattern", "url", "description" }) |k| {
        if (jsonStr(json, k, buf[at..])) |v| return buf[0 .. at + v.len];
    }
    return std.mem.trimRight(u8, buf[0..at], " ");
}

/// "key": "…" の中身(\n などは空白に、\" \\ はそのまま 1 文字に。\u は ? に)。終わりの " が無ければそこまで
fn jsonStr(json: []const u8, key: []const u8, out: []u8) ?[]const u8 {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, json, from, key)) |i| {
        from = i + key.len;
        if (i == 0 or json[i - 1] != '"' or from >= json.len or json[from] != '"') continue;
        var j = from + 1;
        while (j < json.len and (json[j] == ' ' or json[j] == ':')) j += 1;
        if (j >= json.len or json[j] != '"') continue;
        j += 1;
        var n: usize = 0;
        while (j < json.len and json[j] != '"' and n < out.len) : (j += 1) {
            var ch = json[j];
            if (ch == '\\' and j + 1 < json.len) {
                j += 1;
                ch = switch (json[j]) {
                    'n', 't', 'r' => ' ',
                    'u' => blk: {
                        j += @min(4, json.len - 1 - j);
                        break :blk '?';
                    },
                    else => json[j],
                };
            }
            out[n] = ch;
            n += 1;
        }
        while (n > 0 and !std.unicode.utf8ValidateSlice(out[0..n])) n -= 1;
        return out[0..n];
    }
    return null;
}

test "AI の道具の 1 行: Bash はコマンド、ほかは道具と対象。途中で切れた JSON も" {
    const tt = std.testing;
    var b: [128]u8 = undefined;
    try tt.expectEqualStrings("ls -la \"x\" zig build", toolLine(
        \\{"session_id":"a","tool_name":"Bash","tool_input":{"command":"ls -la \"x\"\nzig build","description":"見る"}}
    , &b).?);
    try tt.expectEqualStrings("Edit /home/u/a.zig", toolLine(
        \\{"tool_name": "Edit", "tool_input": {"file_path": "/home/u/a.zig", "old_string": "x"}}
    , &b).?);
    try tt.expectEqualStrings("Write /tmp/lo", toolLine(
        \\{"tool_name":"Write","tool_input":{"file_path":"/tmp/lo
    , &b).?);
    try tt.expect(toolLine("{}", &b) == null);
}

test "AI の端末: 考えている間だけ忙しく、ファイルの窓とは別に開いたまま" {
    const tt = std.testing;
    terminal("Claude Code", "考えています…", true, 100);
    try tt.expect(busy(100.5) and kind() == .terminal);
    try tt.expect(active(100 + 3600)); // 長く考えていても閉じない
    terminal("Claude Code", "確認を待っています", false, 3701);
    try tt.expect(active(3701) and !busy(3701) and openedAt() == 100);
    close(3702);
    try tt.expect(!active(3703));
}

test "見回り: コマンドを書き終えてから出力が出て、時間が来たら閉じる" {
    const tt = std.testing;
    monitor("kernel", 10, 0);
    try tt.expect(!wantsCommand(0.5) and wantsCommand(2.1));
    run("cat /proc/loadavg", "0.52 0.40 0.31 2/612 4410\n", 2.1);
    try tt.expectEqual(@as(usize, 2), s.term.n); // 空の最後の行は数えない
    const out = s.term.back(0).?;
    try tt.expect(out.kind == .out and out.t > 2.1 + writeDur(17));
    try tt.expect(busy(3) and !wantsCommand(3));
    try tt.expect(active(9));
    try tt.expect(active(11.5)); // 閉じ始める
    try tt.expect(!active(12));
}

test "行の輪: 古いものから押し出し、長い行は文字の途中で切らない" {
    const tt = std.testing;
    var r: Ring(4) = .{};
    for (0..6) |i| {
        var b: [8]u8 = undefined;
        r.push(.out, std.fmt.bufPrint(&b, "{d}", .{i}) catch "", 0);
    }
    try tt.expectEqualStrings("5", r.back(0).?.text());
    try tt.expectEqualStrings("2", r.back(3).?.text());
    try tt.expect(r.back(4) == null);
    var l: Line = .{};
    l.set(.out, "a\tb" ++ "あ" ** 40, 0);
    try tt.expect(l.len <= COLS and std.unicode.utf8ValidateSlice(l.text()));
    try tt.expectEqual(@as(u8, ' '), l.text()[1]);
}
