// OS の中で動いている処理を、キャラクターを囲む筒で見せる: 9 枚の曲がったパネル(CPU・プロセス・メモリ・ファイル・ディスク・通信・ビルド・
// シェル・カーネル)と、筒の内側の琴の糸(1 本 = 使っているタグ)。キャラクターが指で回し・押し・めくり、糸をはじく
// (手の動きは lib/drum.zig、起きたことから次の動きを決めるのは lib/cue.zig、腕と指の骨は character.zig)。
//   * 出来事: 見えている間だけ。タグは前のコマとの差、窓は WM から、プロセスは 1 秒ごとの一覧の差、負荷は 5 秒の平均
//   * 値: 見えている間だけ、1 秒ごとに読む(プロセスの CPU 時間は、1 コマに 40 個ずつに分けて)
//   * 鍵盤: ときどき両手で、OS の値を読むコマンドを打つ(sys.probes。結果も本物で、シェルのパネルにも残る)
//   * ファイル: 端末で cd・mv・mkdir などを打つと、「ファイル」のパネルが正面に来て、指でタップ・ドラッグして操作する(filer.zig)
//   * 絵: 13 マス(9 枚 + めくった裏の詳しい 1 枚 + ひらいた窓の札 + 糸の番号 + 鍵盤)のテクスチャに、値が変わったときだけ描く。それを曲がった面に貼る
//   * 重なり: 奥の面 → 体 → 手前の面 の順に描く(半透明でも並べ替えがいらない)
const std = @import("std");
const c = @import("../c.zig");
const gfx = @import("../gfx/gfx.zig");
const theme = @import("../gfx/theme.zig");
const anim = @import("../gfx/anim.zig");
const App = @import("../core/app.zig").App;
const sys = @import("../platform/sys.zig");
const stage = @import("stage.zig");
const lib = @import("ame_lib").drum;
const cue = @import("ame_lib").cue;
const rails = @import("rails.zig");
const files = @import("ame_lib").filer;
const filer = @import("filer.zig");
const Color = anim.Color;

const CW = 320;
const CH = 240;
const GRID = 4;
const ROWS = 4;
/// 札と、糸の番号のマス
const CARD = lib.N + 1;
const NUMS = lib.N + 2;
const KEYS = lib.N + 3;
const FILES = @intFromEnum(lib.Panel.files);
/// 札が出ている秒
const CARD_T: f32 = 4.2;
/// 新しいプロセスを「重い」とみなす CPU の使用率(%)
const HEAVY: f32 = 15;
const HIST = 60;
const SEG = 48;
/// 1 コマに調べるプロセスの数
const SLICE = 40;

const Ripple = struct { panel: usize = 0, u: f32 = 0, v: f32 = 0, t: f32 = -100 };
/// 糸 1 本(タグ)。f: 手前 0 … 奥 1 の位置、on: 濃さ、amp・t: 震えの大きさと始まり、hot: 光る強さ
const String = struct { f: f32 = 0.5, on: f32 = 0, amp: f32 = 0, t: f32 = -100, hot: f32 = 0 };

const Proc = struct { pid: u32 = 0, pct: f32 = 0, name: [24]u8 = undefined, len: u8 = 0 };

/// 60 秒ぶんの値
const Hist = struct {
    v: [HIST]f32 = [_]f32{0} ** HIST,
    n: usize = 0,
    fn push(self: *Hist, x: f32) void {
        self.v[self.n % HIST] = x;
        self.n += 1;
    }
    fn last(self: *const Hist) f32 {
        return if (self.n == 0) 0 else self.v[(self.n - 1) % HIST];
    }
    fn max(self: *const Hist) f32 {
        var m: f32 = 0;
        for (self.v[0..@min(self.n, HIST)]) |x| m = @max(m, x);
        return m;
    }
};

/// ビルド・実行中のコマンド(character.zig が渡す)
pub const Task = struct { label: []const u8 = "", secs: u64 = 0, active: bool = false, ok: bool = true };

const State = struct {
    /// 出始めてからの秒(0 … lib.RISE)。しまうときは減っていく
    clock: f32 = 0,
    t: f32 = 0,
    spin: lib.Spin = .{},
    // 操作
    op: ?lib.Op = null,
    op_t: f32 = 0,
    grab: f32 = 0,
    tap: f32 = 0,
    was_contact: bool = false,
    sel: usize = 0,
    // 出来事と糸
    cues: cue.Queue = .{},
    now: cue.Cue = .{ .op = .press },
    forced: ?lib.Op = null,
    quiet: bool = false,
    building_now: bool = false,
    strings: [lib.STRINGS]String = [_]String{.{}} ** lib.STRINGS,
    focus: ?u32 = null,
    card: cue.Cue = .{ .op = .pull, .t = -100 },
    // 打っているコマンド・その結果・打った字数・次に打つもの
    cmd: []const u8 = "",
    out: [512]u8 = undefined,
    out_len: usize = 0,
    typed: usize = 0,
    probe_i: usize = 0,
    keys_dirty: bool = false,
    /// 小さなファイルマネージャー: 今の様子と、なめらかに追う指先
    fm: ?stage.Mini = null,
    fm_goal: [3]f32 = .{ 0, 0, -0.86 },
    fm_reach: f32 = 0,
    fm_was: bool = false,
    fm_frame: files.Frame = undefined,
    load5: [5]f32 = .{0} ** 5,
    load_n: usize = 0,
    /// 押し込み(パネルごと)・めくり(0 = 表 … 1 = 裏)と、めくっているパネル
    press: [lib.N]f32 = .{0} ** lib.N,
    turned: f32 = 0,
    /// パネルごとのひらき具合(着いた瞬間を見つける)
    opened: [lib.N]f32 = .{0} ** lib.N,
    /// 最初に出る(最後にしまう)パネル
    lead: usize = 0,
    turn_from: f32 = 0,
    detail: usize = 0,
    ripples: [6]Ripple = [_]Ripple{.{}} ** 6,
    rip_i: usize = 0,
    // 値
    read_t: f32 = -100,
    dirty: bool = true,
    cores: [64][2]u64 = undefined,
    ncore: usize = 0,
    core: [64]f32 = .{0} ** 64,
    disk_was: ?[2]u64 = null,
    net_was: ?[2]u64 = null,
    kern_was: ?sys.Kernel = null,
    k: sys.Kernel = .{},
    ctxt: f32 = 0,
    intr: f32 = 0,
    forks: f32 = 0,
    io_wait: ?f32 = null,
    cpu: Hist = .{},
    mem: Hist = .{},
    rd: Hist = .{},
    wr: Hist = .{},
    rx: Hist = .{},
    tx: Hist = .{},
    // プロセス: 前の一巡(番号順)と、いまの一巡
    pids: [1024]u32 = undefined,
    ticks: [1024]u64 = undefined,
    npid: usize = 0,
    cur: usize = 0,
    scan_t: f32 = 0,
    was_pids: [1024]u32 = undefined,
    was_ticks: [1024]u64 = undefined,
    was_n: usize = 0,
    was_t: f32 = 0,
    top: [10]Proc = [_]Proc{.{}} ** 10,
    ntop: usize = 0,
    building: [4]Proc = [_]Proc{.{}} ** 4,
    nbuild: usize = 0,
    // GL
    prog: c.GLuint = 0,
    str_prog: c.GLuint = 0,
    vao: c.GLuint = 0,
    vbo: c.GLuint = 0,
    atlas: gfx.Target = .{},
    cv: ?gfx.Canvas = null,
};
var s: State = .{};

pub fn visible() bool {
    return s.clock > 0.01;
}

/// ソファにくつろぐ姿勢の濃さ(筒より先に決まる)
pub fn weight() f32 {
    return lib.ease(s.clock / 1.1);
}

/// 全部のパネルがそろった後の、傾き・糸・上下の輪の濃さ
pub fn settled() f32 {
    return lib.settled(s.clock);
}

/// いまの右手(操作していなければ null)
pub fn hand() ?lib.Hand {
    if (s.fm_reach > 0.001) return fmHand();
    const op = s.op orelse return null;
    var h = lib.hand(op, s.t - s.op_t);
    if (h.goal) |*g| {
        if (lib.onString(op)) {
            const b = lib.string(s.strings[s.now.tag].f, -PLUCK);
            for (0..3) |i| g[i] += b[i];
        }
        h.th = switch (op) {
            .chord, .open, .type => 0, // 真ん中を見る
            else => std.math.atan2(g[0], -g[2]),
        };
    }
    return h;
}

/// 小さなファイルマネージャーを触っている手
fn fmHand() lib.Hand {
    const g = s.fm_goal;
    return .{
        .reach = s.fm_reach,
        .shoulder = s.fm_reach,
        .look = s.fm_reach,
        .th = std.math.atan2(g[0], -g[2]),
        .contact = s.fm != null and s.fm_frame.touch,
        .shape = if (s.fm != null and s.fm_frame.held) .pinch else .point,
        .goal = g,
        .dir = .{ 0, 0.05, -1 },
        .pitch = -0.28 + 0.3 * g[1],
    };
}

/// 「ファイル」のパネルの、正面からのずれ(回ってくる途中は、正面の近くで待つ)
fn fmTurn() f32 {
    return std.math.clamp(s.spin.angle(FILES), -0.25, 0.25);
}

/// 絵の座標 → 指先の行き先(筒の半径を 1、真ん中を原点に)。lift: 面からの離れ 0 … 1
fn fmPoint(at: [2]f32, lift: f32) [3]f32 {
    const th = (at[0] / files.W - 0.5) * width() + fmTurn();
    const r = 0.99 - 0.13 * lift;
    return .{ r * @sin(th), (0.5 - at[1] / files.H) * height(1), -r * @cos(th) };
}

/// 指先の、絵の座標
fn fmFinger() [2]f32 {
    const g = s.fm_goal;
    return .{ ((std.math.atan2(g[0], -g[2]) - fmTurn()) / width() + 0.5) * files.W, (0.5 - g[1] / height(1)) * files.H };
}

/// 小さなファイルマネージャーの 1 コマ
fn fmStep(dt: f32, t: f32) void {
    s.fm = stage.mini(t);
    var up = false;
    if (s.fm) |m| {
        const f = files.frame(m.plan, m.d);
        s.fm_frame = f;
        if (s.op != null) { // していた動きをやめて、手はそこから続ける
            const h = hand().?;
            s.op = null;
            s.fm_reach = h.reach;
            s.fm_goal = h.goal orelse .{ 0.98 * @sin(h.th), 0, -0.98 * @cos(h.th) };
        }
        up = f.hand and !s.quiet;
        const to = fmPoint(f.at, f.lift);
        const k = if (s.fm_reach < 0.02) 1 else 1 - @exp(-dt * 18);
        for (&s.fm_goal, to) |*g, x| g.* += (x - g.*) * k;
        // 筒を回して、「ファイル」を正面へ。めくってあれば表に戻す
        s.spin.a -= s.spin.angle(FILES) * (1 - @exp(-dt * 7 * lib.ease(m.d / 0.3 + 0.1)));
        s.spin.v = 0;
        s.turned = @max(0, s.turned - dt * 2.5);
    } else if (s.fm_was) s.dirty = true;
    s.fm_was = s.fm != null;
    s.fm_reach += (@as(f32, if (up) 1 else 0) - s.fm_reach) * (1 - @exp(-dt * @as(f32, if (up) 9 else 7)));
}

/// 糸のどこに触るか(左右 −1 … 1)
const PLUCK: f32 = 0.4;

/// 和音で一緒に鳴る、となりの糸(1 本しか無ければ同じ糸)
fn neighbor() usize {
    const a: usize = s.now.tag;
    for (1..lib.STRINGS) |d| {
        if (a + d < lib.STRINGS and s.strings[a + d].on > 0.5) return a + d;
        if (a >= d and s.strings[a - d].on > 0.5) return a - d;
    }
    return a;
}

/// 試す・ほかの道具から: 手が空いたらその操作をする
pub fn request(op: lib.Op) void {
    if (visible()) s.forced = op;
}

/// 試す: 出来事を偽って送る
pub fn event(ev: cue.Event) void {
    if (visible()) s.cues.push(ev, s.t);
}

/// WM から: 窓が増えた・消えた
pub fn window(app_id: []const u8, tags: u32, opened: bool) void {
    if (!visible()) return;
    const i = tagOf(tags) orelse return;
    // 名前は app_id の最後の部分(dev.zed.Zed → Zed)
    const name = if (std.mem.lastIndexOfScalar(u8, app_id, '.')) |d| app_id[d + 1 ..] else app_id;
    if (opened) event(.{ .window = .{ .tag = i, .name = name } }) else ring(i, 0.018, 0.2);
}

pub fn tagOf(tags: u32) ?u4 {
    const low = tags & 0x1ff;
    return if (low == 0) null else @intCast(@ctz(low));
}

/// 糸を震わせて光らせる
fn ring(i: usize, amp: f32, hot: f32) void {
    s.strings[i].amp = amp;
    s.strings[i].t = s.t;
    s.strings[i].hot = @max(s.strings[i].hot, hot);
}

/// そのパネルを正面へ回すための操作を、次に始める(ビルドが始まったときなど)
fn begin(op: lib.Op) void {
    if (op == .flip and s.turned < 0.5) {
        s.detail = s.spin.front();
        s.dirty = true;
    }
    if (op == .type) {
        s.cmd = "";
        s.typed = 0;
        for (0..sys.probes.len) |_| { // 読めないもの(カーネルの設定による)は飛ばす
            const p = sys.probes[s.probe_i % sys.probes.len];
            s.probe_i += 1;
            var buf: [2048]u8 = undefined;
            const o = sys.probe(p, &buf) orelse continue;
            s.cmd = p.cmd;
            s.out_len = @min(o.len, s.out.len);
            while (s.out_len < o.len and s.out_len > 0 and (o[s.out_len] & 0xC0) == 0x80) s.out_len -= 1;
            @memcpy(s.out[0..s.out_len], o[0..s.out_len]);
            break;
        }
        s.keys_dirty = true;
    }
    s.op = op;
    s.op_t = s.t;
    s.sel = s.spin.front();
    s.turn_from = s.turned;
    s.was_contact = false;
}

/// 糸と光の道の動きが効く瞬間(quiet のときは手を動かさず、ここだけ)
fn hit(op: lib.Op) void {
    const i = s.now.tag;
    switch (op) {
        .pluck => ring(i, 0.045, 1),
        .pull => {
            ring(i, 0.055, 1);
            s.card = s.now;
            s.card.t = s.t;
            s.dirty = true;
        },
        .chord => {
            ring(i, 0.03, 1);
            ring(neighbor(), 0.03, 1);
            rails.beat(s.now.core);
        },
        .beat => rails.beat(s.now.core),
        .calm => rails.calm(),
        .open => rails.open(3.5),
        else => {},
    }
}

/// 1 コマ分の、外から渡すもの。on: 筒を出す。lead: 出たときに正面に来るパネル。
/// focus・used: 見ているタグと、窓のあるタグ。quiet: 動きを減らす(手を動かさない)
pub const In = struct { on: bool, lead: lib.Panel, dt: f32, t: f32, focus: u32, used: u32, quiet: bool, building: bool, on_ac: bool };

/// 糸の並び(使っているタグだけ、手前から番号の順)と、タグの切り替え
fn strings(in: In) void {
    const used = (in.used | in.focus) & 0x1ff;
    const n = @popCount(used);
    var k: usize = 0;
    for (&s.strings, 0..) |*x, i| {
        const on = used & (@as(u32, 1) << @intCast(i)) != 0;
        if (on) {
            const f: f32 = if (n > 1) @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(n - 1)) else 0.5;
            k += 1;
            if (x.on < 0.01) x.f = f else x.f += (f - x.f) * (1 - @exp(-in.dt * 6));
        }
        x.on += (@as(f32, if (on) 1 else 0) - x.on) * (1 - @exp(-in.dt * 6));
        x.hot *= @exp(-in.dt * 1.8);
    }
    if (s.focus) |f| if (f != in.focus) if (tagOf(in.focus)) |g| event(.{ .tag = g });
    s.focus = in.focus;
}

/// 1 コマ進める
pub fn step(in: In) void {
    const on = in.on;
    const lead = in.lead;
    const dt = in.dt;
    const t = in.t;
    s.t = t;
    s.quiet = in.quiet;
    s.building_now = in.building;
    if (on and s.clock <= 0) {
        s.spin = .{ .a = lib.wrap(-lib.STEP * @as(f32, @floatFromInt(@intFromEnum(lead)))) };
        s.cues = .{ .seq = 1 }; // まず正面のパネルを押す
        s.focus = null;
    }
    // 動きを減らす設定では、巻き上がらずに 0.8 秒でふわっと出す(draw)
    const speed: f32 = if (in.quiet) lib.RISE / 0.8 else if (on) 1 else 1.5;
    s.clock = std.math.clamp(s.clock + (if (on) dt else -dt) * speed, 0, lib.RISE);
    if (!on and s.clock <= 0) return hide();
    if (on and (s.clock >= lib.RISE or s.clock <= dt * speed)) s.lead = s.spin.front();
    for (0..lib.N) |i| { // 着いた瞬間に、小さな波紋
        const open = lib.climb(order(i), s.clock).open;
        if (on and !in.quiet and s.opened[i] < 0.6 and open >= 0.6) splash(s.spin.angle(i), 0.5);
        s.opened[i] = open;
    }
    if (t - s.read_t >= 1 or t < s.read_t) read(t, in.on_ac);
    scan();
    strings(in);
    rails.step(s.core[0..s.ncore], dt, t, in.quiet);
    fmStep(dt, t);

    if (s.op) |op| {
        const d = t - s.op_t;
        const h = lib.hand(op, d);
        if (h.contact and !s.was_contact) {
            s.grab = s.spin.a - h.th;
            if (op != .pluck and op != .pull) if (h.goal == null) splash(h.th, 0.5) else hit(op);
        }
        switch (op) {
            .spin, .back => if (h.contact) s.spin.hold(s.grab + h.th, dt),
            .tap => if (h.contact and s.was_contact and h.drag >= 0.5 and s.tap < 0.5) tapped(),
            .type => typing(h.drag),
            .flip => if (h.contact or d > lib.touchAt(.flip)) {
                s.turned = if (s.turn_from < 0.5) h.drag else 1 - h.drag;
            },
            else => {},
        }
        s.tap = h.drag;
        if (h.contact and !s.was_contact and op == .tap) tapped();
        if (s.was_contact and !h.contact) switch (op) {
            .tap => tapped(),
            .press => splash(h.th, 0.5),
            .pluck, .pull => hit(op), // 糸は、離した瞬間に鳴る
            else => {},
        };
        s.was_contact = h.contact;
        if (d > lib.duration(op)) {
            s.op = null;
        }
    }
    if (on and s.clock >= lib.RISE) {
        const busy = s.op != null or s.fm != null or s.fm_reach > 0.02;
        if (s.cues.next(busy, t)) |q| {
            s.now = q;
            if (in.quiet) hit(q.op) else begin(q.op);
        } else if (!busy) if (s.forced) |op| {
            s.forced = null;
            switch (op) {
                .spin, .back, .press, .flip, .tap => {},
                else => s.now = .{ .op = op, .tag = tagOf(in.focus) orelse 0, .t = t },
            }
            if (in.quiet) hit(op) else begin(op);
        } else if (!in.quiet) if (s.cues.patrol(t)) |op| begin(op);
    }
    const turning = if (s.op) |op| lib.spins(op) else false;
    const holding = turning and s.was_contact;
    if (!holding and s.fm == null) s.spin.step(dt);
    if (turning and s.turned > 0) s.turned = @max(0, s.turned - dt * 2); // 裏のまま回したら、表へ戻す
    for (&s.press, 0..) |*p, i| {
        const to: f32 = if ((s.op == .press or s.op == .tap) and s.was_contact and i == s.sel and (s.op == .press or @mod(s.tap + 0.1, 0.5) < 0.2)) 1 else 0;
        p.* += (to - p.*) * (1 - @exp(-dt * 14));
    }
}

/// 続けて触る動きの、触れた瞬間
fn tapped() void {
    const h = hand() orelse return;
    splash(h.th, 0.5 - h.goal.?[1] / height(1));
}

/// 打つ動きの 1 コマ。k: 進み(0 … 1)
fn typing(k: f32) void {
    const n: usize = @intFromFloat(@as(f32, @floatFromInt(s.cmd.len)) * std.math.clamp(k / lib.TYPED, 0, 1));
    if (n == s.typed) return;
    s.typed = n;
    s.keys_dirty = true;
    if (n < s.cmd.len) return;
    // 打ち終えた: シェルのパネルにも残す
    stage.shell(.cmd, s.cmd, s.t);
    var it = std.mem.splitScalar(u8, s.out[0..s.out_len], '\n');
    while (it.next()) |l| if (std.mem.trim(u8, l, " \t").len > 0) stage.shell(.out, l, s.t);
    s.dirty = true;
}

/// 何番目に出るパネルか(正面から順に。しまう間に筒がまだ滑っていても、順は変えない)
fn order(i: usize) usize {
    return (i + lib.N - s.lead) % lib.N;
}

/// 触れた所の波紋(θ: 指の角度、v: 面の上からの割合)
fn splash(th: f32, v: f32) void {
    for (0..lib.N) |i| {
        const x = lib.wrap(th - s.spin.angle(i));
        if (@abs(x) > lib.STEP / 2) continue;
        s.ripples[s.rip_i] = .{ .panel = i, .u = x / width(), .v = v, .t = s.t };
        s.rip_i = (s.rip_i + 1) % s.ripples.len;
        return;
    }
}

/// パネル 1 枚の角度の幅
fn width() f32 {
    return lib.STEP * 0.92;
}

/// 見えなくなった: 絵のテクスチャ(5MB)を返す。値は次に出たときに読み直す
fn hide() void {
    if (s.atlas.tex != 0) {
        c.glDeleteFramebuffers(1, &s.atlas.fbo);
        c.glDeleteTextures(1, &s.atlas.tex);
        s.atlas = .{};
    }
    s.op = null;
    s.turned = 0;
    s.read_t = -100;
    s.dirty = true;
    s.disk_was = null;
    s.net_was = null;
    s.kern_was = null;
    s.ncore = 0;
    s.was_n = 0;
    s.npid = 0;
    s.cur = 0;
    s.forced = null;
    s.fm = null;
    s.fm_reach = 0;
    s.card.t = -100;
    s.load_n = 0;
    for (&s.strings) |*x| x.* = .{};
}

// ---------------------------------------------------------------------------
// 値
// ---------------------------------------------------------------------------

fn rate(now: u64, was: u64, dt: f32) f32 {
    return @as(f32, @floatFromInt(now -| was)) / dt;
}

fn read(t: f32, on_ac: bool) void {
    const dt = t - s.read_t;
    const first = dt > 10 or dt <= 0;
    s.read_t = t;
    s.dirty = true;
    var now: [64][2]u64 = undefined;
    const n = sys.coreTimes(&now);
    var sum: f32 = 0;
    for (0..n) |i| {
        const total = now[i][1] -| if (s.ncore == n) s.cores[i][1] else now[i][1];
        const idle = now[i][0] -| if (s.ncore == n) s.cores[i][0] else now[i][0];
        s.core[i] = if (total > 0) 1 - std.math.clamp(@as(f32, @floatFromInt(idle)) / @as(f32, @floatFromInt(total)), 0, 1) else 0;
        sum += s.core[i];
    }
    if (s.ncore == n and n > 0) {
        const v = sum / @as(f32, @floatFromInt(n));
        s.cpu.push(v);
        s.load5[s.load_n % s.load5.len] = v;
        s.load_n += 1;
        if (s.load_n >= s.load5.len) {
            var avg: f32 = 0;
            for (s.load5) |x| avg += x / s.load5.len;
            event(.{ .load = .{ .avg = avg, .building = s.building_now or s.nbuild > 0 } });
        }
    }
    @memcpy(s.cores[0..n], now[0..n]);
    s.ncore = n;
    if (sys.kernel()) |k| {
        if (s.kern_was) |w| if (!first) {
            s.ctxt = rate(k.ctxt, w.ctxt, dt);
            s.intr = rate(k.intr, w.intr, dt);
            s.forks = rate(k.forks, w.forks, dt);
        };
        s.k = k;
        s.kern_was = k;
        if (k.mem_total_kb > 0) s.mem.push(@as(f32, @floatFromInt(k.mem_total_kb -| k.mem_avail_kb)) / @as(f32, @floatFromInt(k.mem_total_kb)));
    }
    const disk = sys.diskBytes();
    if (disk) |x| if (s.disk_was) |w| if (!first) {
        s.rd.push(rate(x[0], w[0], dt));
        s.wr.push(rate(x[1], w[1], dt));
    };
    s.disk_was = disk;
    const net = sys.netBytes();
    if (net) |x| if (s.net_was) |w| if (!first) {
        s.rx.push(rate(x[0], w[0], dt));
        s.tx.push(rate(x[1], w[1], dt));
    };
    s.net_was = net;
    s.io_wait = sys.pressure("io");
    // プロセスの一巡を始める(前の一巡が終わっていれば)。/proc を数百回開くので、電池の間は 3 秒に 1 回
    if (s.cur >= s.npid and (on_ac or @abs(t - s.scan_t) >= 2.9)) {
        s.npid = sys.pids(&s.pids);
        s.cur = 0;
        s.scan_t = t;
    }
}

fn scan() void {
    if (s.cur >= s.npid) return;
    const end = @min(s.npid, s.cur + SLICE);
    for (s.cur..end) |i| s.ticks[i] = sys.procTicks(s.pids[i]) orelse 0;
    s.cur = end;
    if (end < s.npid) return;
    // 一巡した: 前の一巡との差から、多い順に
    const dt = s.scan_t - s.was_t;
    if (s.was_n > 0 and dt > 0.2) {
        s.ntop = 0;
        s.nbuild = 0;
        var born: usize = 0;
        var big: Proc = .{};
        var j: usize = 0;
        for (0..s.npid) |i| {
            while (j < s.was_n and s.was_pids[j] < s.pids[i]) j += 1;
            const old = j < s.was_n and s.was_pids[j] == s.pids[i];
            const was = if (old) s.was_ticks[j] else 0; // 前の一巡の後に始まったもの
            if (s.ticks[i] <= was) continue;
            const pct = rate(s.ticks[i], was, dt);
            insert(&s.top, &s.ntop, .{ .pid = s.pids[i], .pct = pct });
            if (old or pct < HEAVY) continue;
            born += 1;
            if (pct > big.pct) big = .{ .pid = s.pids[i], .pct = pct };
        }
        for (s.top[0..s.ntop]) |*p| {
            const nm = sys.procName(p.pid, &p.name) orelse "?";
            if (nm.ptr != &p.name) @memcpy(p.name[0..nm.len], nm);
            p.len = @intCast(nm.len);
            if (lib.builder(nm)) insert(&s.building, &s.nbuild, p.*);
        }
        if (born > 0) event(.{ .spawn = .{
            .n = born,
            .name = sys.procName(big.pid, &big.name) orelse "",
            .core = sys.procCore(big.pid) orelse 0,
            .tag = tagOf(s.focus orelse 1) orelse 0,
        } });
        s.dirty = true;
    }
    @memcpy(s.was_pids[0..s.npid], s.pids[0..s.npid]);
    @memcpy(s.was_ticks[0..s.npid], s.ticks[0..s.npid]);
    s.was_n = s.npid;
    s.was_t = s.scan_t;
}

/// 多い順の並びへ入れる(あふれた分は落とす)
fn insert(list: []Proc, n: *usize, p: Proc) void {
    var i = n.*;
    while (i > 0 and list[i - 1].pct < p.pct) i -= 1;
    if (i >= list.len) return;
    const m = @min(n.* + 1, list.len);
    var k = m - 1;
    while (k > i) : (k -= 1) list[k] = list[k - 1];
    list[i] = p;
    n.* = m;
}

// ---------------------------------------------------------------------------
// パネルの中身
// ---------------------------------------------------------------------------

/// 中身の絵を描き直す(値が変わったときだけ)。体を描く前に呼ぶ
pub fn prepare(app: *App, task: Task) void {
    if (!visible() or (!s.dirty and !s.keys_dirty and s.fm == null and s.atlas.tex != 0)) return;
    // 1 字打つごと・ファイルを運ぶ間は、そのマスだけ
    const only: ?usize = if (s.dirty or s.atlas.tex == 0 or (s.keys_dirty and s.fm != null)) null else if (s.fm != null) FILES else KEYS;
    s.dirty = false;
    s.keys_dirty = false;
    s.atlas.ensure(CW * GRID, CH * ROWS);
    if (s.cv == null) s.cv = gfx.Canvas.init(std.heap.c_allocator, &app.gpu, app.fonts);
    const cv = &s.cv.?;
    cv.size = .{ CW * GRID, CH * ROWS };
    cv.output = cv.size;
    cv.origin = .{ 0, 0 };
    cv.scale = 1;
    cv.blur_tex = app.gpu.black_tex;
    cv.clear_tex = app.gpu.black_tex;
    cv.time = s.t;
    c.glBindFramebuffer(c.GL_FRAMEBUFFER, s.atlas.fbo);
    c.glViewport(0, 0, s.atlas.w, s.atlas.h);
    c.glDisable(c.GL_DEPTH_TEST);
    c.glClearColor(0, 0, 0, 0);
    if (only) |k| {
        c.glEnable(c.GL_SCISSOR_TEST);
        c.glScissor(@intCast(k % GRID * CW), @intCast((ROWS - 1 - k / GRID) * CH), CW, CH);
    }
    c.glClear(c.GL_COLOR_BUFFER_BIT);
    c.glDisable(c.GL_SCISSOR_TEST);
    for (only orelse 0..if (only) |k| k + 1 else KEYS + 1) |i| {
        cv.save();
        cv.translate(@floatFromInt(i % GRID * CW), @floatFromInt(i / GRID * CH));
        cv.setClip(0, 0, CW, CH);
        switch (i) {
            CARD => card(app, cv),
            KEYS => keys(app, cv),
            FILES => if (s.fm) |m| filer.draw(app, cv, m, if (s.quiet) null else fmFinger()) else filer.rest(app, cv, false),
            lib.N => if (s.detail == FILES) filer.rest(app, cv, true) else cell(app, cv, @enumFromInt(s.detail), true, task),
            NUMS => for (0..lib.STRINGS) |k| {
                var b: [2]u8 = undefined;
                const n = std.fmt.bufPrint(&b, "{d}", .{k + 1}) catch "";
                _ = cv.text(@as(f32, @floatFromInt(k % 3)) * CW / 3 + CW / 6, @as(f32, @floatFromInt(k / 3)) * CH / 3 + 56, 44, theme.text(app), n, .{ .alignment = .center, .bold = true });
            },
            else => cell(app, cv, @enumFromInt(i), false, task),
        }
        cv.setClip(0, 0, 0, 0);
        cv.restore();
    }
    cv.flush();
    c.glBindFramebuffer(c.GL_FRAMEBUFFER, 0);
}

fn bytes(b: []u8, v: f32) []const u8 {
    if (v >= 1 << 30) return std.fmt.bufPrint(b, "{d:.1} GB/s", .{v / (1 << 30)}) catch "";
    if (v >= 1 << 20) return std.fmt.bufPrint(b, "{d:.1} MB/s", .{v / (1 << 20)}) catch "";
    return std.fmt.bufPrint(b, "{d:.0} KB/s", .{v / 1024}) catch "";
}

/// 鍵盤: 上に打っているコマンドと結果、下に鍵。打った鍵が光る
fn keys(app: *App, cv: *gfx.Canvas) void {
    const acc = theme.accent(app);
    const fg = theme.text(app);
    var b: [96]u8 = undefined;
    cv.rect(2, 2, CW - 4, CH - 4, if (theme.opsOn()) 0 else 15, Color.hex(0x0a1222).alpha(0.6)); // 明るい服の上でも読めるように
    _ = cv.text(14, 32, 19, fg, std.fmt.bufPrint(&b, "$ {s}{s}", .{ s.cmd[0..s.typed], if (s.typed < s.cmd.len) "_" else "" }) catch "", .{ .bold = true, .max_w = CW - 28 });
    if (s.typed == s.cmd.len) {
        var it = std.mem.splitScalar(u8, s.out[0..s.out_len], '\n');
        var y: f32 = 56;
        while (it.next()) |l| {
            if (y > 100) break;
            _ = cv.text(14, y, 15, acc, l, .{ .max_w = CW - 28 });
            y += 20;
        }
    }
    const COLS = 11;
    const top: f32 = 116;
    const w: f32 = (CW - 24.0) / @as(f32, COLS);
    const h: f32 = (CH - top - 12) / 4;
    const last: usize = if (s.typed > 0 and s.typed <= s.cmd.len) s.cmd[s.typed - 1] else 255;
    for (0..3) |row| for (0..COLS) |col| {
        const on = last != 255 and s.typed < s.cmd.len and last != ' ' and last * 7 % (COLS * 3) == row * COLS + col;
        cv.rect(12 + w * @as(f32, @floatFromInt(col)) + 2, top + h * @as(f32, @floatFromInt(row)) + 2, w - 4, h - 4, if (theme.opsOn()) 0 else 4, acc.alpha(if (on) 0.95 else 0.38));
    };
    cv.rect(12 + w * 3 + 2, top + h * 3 + 2, w * 5 - 4, h - 4, if (theme.opsOn()) 0 else 4, acc.alpha(if (last == ' ' and s.typed < s.cmd.len) 0.95 else 0.38));
}

/// ひらいた窓の札
fn card(app: *App, cv: *gfx.Canvas) void {
    if (s.card.len == 0) return;
    const acc = theme.accent(app);
    const fg = theme.text(app);
    var b: [32]u8 = undefined;
    cv.rect(16, 20, 4, 20, 2, acc);
    _ = cv.text(28, 38, 20, fg.alpha(0.7), std.fmt.bufPrint(&b, "タグ {d}", .{s.card.tag + 1}) catch "", .{ .bold = true });
    _ = cv.text(CW / 2, 140, 46, fg, s.card.text(), .{ .alignment = .center, .bold = true, .max_w = CW - 32 });
    _ = cv.text(CW / 2, 200, 22, acc, "ひらきました", .{ .alignment = .center });
}

fn cell(app: *App, cv: *gfx.Canvas, p: lib.Panel, detail: bool, task: Task) void {
    const acc = theme.accent(app);
    const fg = theme.text(app);
    const dim = fg.alpha(0.62);
    const second = if (theme.opsOn()) theme.ops_gold else Color.hex(0x7fe3ff);
    var b: [96]u8 = undefined;
    var b2: [48]u8 = undefined;
    const title: []const u8 = switch (p) {
        .cpu => "CPU",
        .proc => "プロセス",
        .mem => "メモリ",
        .disk => "ディスク",
        .net => "通信",
        .build => "ビルド",
        .shell => "シェル",
        .kernel => "カーネル",
        .files => unreachable, // filer.zig
    };
    cv.rect(16, 20, 4, 20, 2, acc);
    _ = cv.text(28, 38, 20, fg, title, .{ .bold = true });
    const big: []const u8 = switch (p) {
        .cpu => std.fmt.bufPrint(&b, "{d:.0}%", .{s.cpu.last() * 100}) catch "",
        .mem => std.fmt.bufPrint(&b, "{d:.0}%", .{s.mem.last() * 100}) catch "",
        .proc => std.fmt.bufPrint(&b, "{d}", .{s.npid}) catch "",
        .disk => if (s.disk_was == null) "—" else bytes(&b, s.rd.last() + s.wr.last()),
        .net => if (s.net_was == null) "—" else bytes(&b, s.rx.last() + s.tx.last()),
        .build => if (task.active) std.fmt.bufPrint(&b, "{d}:{d:0>2}", .{ task.secs / 60, task.secs % 60 }) catch "" else "",
        .shell, .files => "",
        .kernel => std.fmt.bufPrint(&b, "{d:.2}", .{s.k.load[0]}) catch "",
    };
    _ = cv.text(CW - 16, 40, 26, acc, big, .{ .alignment = .right, .bold = true });
    cv.rect(16, 52, CW - 32, 1, 0, acc.alpha(0.35));
    const body = [4]f32{ 16, 62, CW - 32, CH - 78 };
    if (detail) switch (p) {
        .cpu, .mem => {
            const h = if (p == .cpu) &s.cpu else &s.mem;
            graph(cv, h, body[0], body[1], body[2], body[3] - 22, 1, acc);
            _ = cv.text(16, CH - 16, 14, dim, std.fmt.bufPrint(&b, "60 秒の最大 {d:.0}%   負荷 {d:.2} {d:.2} {d:.2}", .{ h.max() * 100, s.k.load[0], s.k.load[1], s.k.load[2] }) catch "", .{});
            return;
        },
        .disk, .net => {
            const a = if (p == .disk) &s.rd else &s.rx;
            const z = if (p == .disk) &s.wr else &s.tx;
            const top = @max(@max(a.max(), z.max()), 64 * 1024);
            graph(cv, a, body[0], body[1], body[2], body[3] - 22, top, acc);
            graph(cv, z, body[0], body[1], body[2], body[3] - 22, top, second);
            _ = cv.text(16, CH - 16, 14, dim, std.fmt.bufPrint(&b, "60 秒の最大 {s}", .{bytes(&b2, top)}) catch "", .{});
            return;
        },
        .proc => return procs(cv, s.top[0..s.ntop], 62, 17, 13, fg, acc),
        .files => {},
        .shell, .kernel => return stage.drawLines(cv, if (p == .shell) .shell else .kern, body, 11.5, fg, acc, s.t),
        .build => {},
    };
    switch (p) {
        .cpu => {
            const n: f32 = @floatFromInt(@max(s.ncore, 1));
            const w = body[2] / n;
            for (0..s.ncore) |i| {
                const h = @max(2, s.core[i] * (body[3] - 22));
                const x = body[0] + w * @as(f32, @floatFromInt(i));
                cv.rect(x + 1, body[1], w - 2, body[3] - 22, 2, acc.alpha(0.1));
                cv.rectGrad(x + 1, body[1] + body[3] - 22 - h, w - 2, h, 2, Color.mix(acc, second, s.core[i]), acc.alpha(0.6));
            }
            _ = cv.text(16, CH - 16, 14, dim, std.fmt.bufPrint(&b, "{d} コア   実行中 {d}", .{ s.ncore, s.k.running }) catch "", .{});
        },
        .proc => procs(cv, s.top[0..@min(s.ntop, 6)], 64, 27, 16, fg, acc),
        .mem => {
            const gb = 1048576.0;
            const used = @as(f32, @floatFromInt(s.k.mem_total_kb -| s.k.mem_avail_kb)) / gb;
            _ = cv.text(16, 86, 17, fg, std.fmt.bufPrint(&b, "{d:.1} / {d:.1} GiB", .{ used, @as(f32, @floatFromInt(s.k.mem_total_kb)) / gb }) catch "", .{});
            cv.rect(16, 98, CW - 32, 10, 5, acc.alpha(0.15));
            cv.rect(16, 98, (CW - 32) * s.mem.last(), 10, 5, acc);
            graph(cv, &s.mem, 16, 124, CW - 32, CH - 140, 1, second);
        },
        .disk, .net => {
            const a = if (p == .disk) &s.rd else &s.rx;
            const z = if (p == .disk) &s.wr else &s.tx;
            if ((if (p == .disk) s.disk_was else s.net_was) == null) {
                _ = cv.text(16, 90, 16, dim, "この OS では読めません", .{});
                return;
            }
            const names: [2][]const u8 = if (p == .disk) .{ "読む", "書く" } else .{ "受信", "送信" };
            for ([_]*const Hist{ a, z }, names, [_]Color{ acc, second }, 0..) |h, nm, col, i| {
                const y = 62 + 72 * @as(f32, @floatFromInt(i));
                _ = cv.text(16, y + 18, 15, dim, nm, .{});
                _ = cv.text(CW - 16, y + 18, 15, fg, bytes(&b, h.last()), .{ .alignment = .right });
                graph(cv, h, 16, y + 26, CW - 32, 36, @max(h.max(), 64 * 1024), col);
            }
            if (p == .disk) if (s.io_wait) |w| {
                _ = cv.text(16, CH - 12, 13, dim, std.fmt.bufPrint(&b, "待ち {d:.1}%", .{w}) catch "", .{});
            };
        },
        .build => {
            const has = task.label.len > 0;
            _ = cv.text(16, 84, 16, if (has) fg else dim, if (has) task.label else "動いているコマンドはありません", .{ .max_w = CW - 32 });
            if (has and !task.active) _ = cv.text(16, 108, 14, if (task.ok) Color.hex(0x5ee6a0) else Color.hex(0xff6b6b), if (task.ok) "終わりました" else "失敗しました", .{});
            if (task.active) {
                cv.rect(16, 98, CW - 32, 4, 2, acc.alpha(0.18));
                cv.rect(16 + (CW - 32) * 0.7 * @mod(s.t * 0.37, 1), 98, (CW - 32) * 0.3, 4, 2, acc);
            }
            procs(cv, s.building[0..s.nbuild], 122, 25, 15, fg, second);
        },
        .files => {}, // filer.zig が描く
        .shell => stage.drawLines(cv, .shell, body, 14, fg, acc, s.t),
        .kernel => {
            const rows = [_]struct { []const u8, f32 }{ .{ "切り替え", s.ctxt }, .{ "割り込み", s.intr }, .{ "プロセス生成", s.forks } };
            for (rows, 0..) |r, i| {
                const y = 84 + 26 * @as(f32, @floatFromInt(i));
                _ = cv.text(16, y, 15, dim, r[0], .{});
                _ = cv.text(CW - 16, y, 16, fg, std.fmt.bufPrint(&b, "{d:.0} /秒", .{r[1]}) catch "", .{ .alignment = .right });
            }
            stage.drawLines(cv, .kern, .{ 16, 150, CW - 32, CH - 162 }, 11.5, fg, acc, s.t);
        },
    }
}

fn procs(cv: *gfx.Canvas, list: []const Proc, y0: f32, lh: f32, size: f32, fg: Color, acc: Color) void {
    var b: [16]u8 = undefined;
    for (list, 0..) |*p, i| {
        const y = y0 + lh * @as(f32, @floatFromInt(i));
        cv.rect(16, y + lh - 5, CW - 32, 2, 1, acc.alpha(0.12));
        cv.rect(16, y + lh - 5, (CW - 32) * std.math.clamp(p.pct / 100, 0, 1), 2, 1, acc.alpha(0.9));
        _ = cv.text(16, y + lh - 9, size, fg, p.name[0..p.len], .{ .max_w = CW - 110 });
        _ = cv.text(CW - 16, y + lh - 9, size, acc, std.fmt.bufPrint(&b, "{d:.1}%", .{p.pct}) catch "", .{ .alignment = .right });
    }
}

fn graph(cv: *gfx.Canvas, h: *const Hist, x: f32, y: f32, w: f32, ht: f32, top: f32, col: Color) void {
    const cols = std.math.clamp(h.n, 15, HIST); // 出たばかりのうちは、少ない値を横いっぱいに
    const n = @min(h.n, HIST);
    const bw = w / @as(f32, @floatFromInt(cols));
    cv.rect(x, y + ht, w, 1, 0, col.alpha(0.4));
    for (0..n) |i| {
        const v = std.math.clamp(h.v[(h.n - 1 - i) % HIST] / @max(top, 1e-6), 0, 1);
        const px = x + w - bw * @as(f32, @floatFromInt(i + 1));
        const bh = @max(1, v * ht);
        cv.rect(px, y + ht - bh, bw - 1, bh, 0, col.alpha(0.28));
        cv.rect(px, y + ht - bh, bw - 1, 2, 0, col);
    }
}

// ---------------------------------------------------------------------------
// 3D
// ---------------------------------------------------------------------------

/// 筒の置き方(ワールド座標)。mid: 真ん中の高さの中心・r: 半径・tip: 操作している指先・lean: 傾き(mid のまわりの回転)・floor: 床の高さ
pub const Place = struct { mid: [3]f32, r: f32, lean: [16]f32, floor: f32, tip: [3]f32 = .{ 0, 0, 0 } };

/// パネルの高さ(絵の縦横の比のまま)
fn height(r: f32) f32 {
    return r * width() * CH / CW;
}

/// 筒の外枠(描く範囲を決めるのに使う)
pub fn halfHeight(r: f32) f32 {
    return height(r) * 0.75;
}

/// back: 体より奥の面(体の前に描く)。そうでなければ手前の面(体の後に描く)
pub fn draw(back: bool, vp: [16]f32, eye: [3]f32, pl: Place, acc: Color, view: [2]f32) void {
    if (!visible() or s.atlas.tex == 0) return;
    if (s.prog == 0 and !init()) return;
    if (!back) drawStrings(vp, pl, acc, view); // 糸は体と手前の面の間
    const P = s.prog;
    const loc = struct {
        fn f(p: c.GLuint, n: [*:0]const u8) c.GLint {
            return c.glGetUniformLocation(p, n);
        }
    }.f;
    const e = settled();
    const h = height(pl.r);
    c.glUseProgram(P);
    c.glUniformMatrix4fv(loc(P, "u_lean"), 1, c.GL_FALSE, &pl.lean);
    c.glUniform1f(loc(P, "u_floor"), pl.floor);
    c.glUniformMatrix4fv(loc(P, "u_vp"), 1, c.GL_FALSE, &vp);
    c.glUniform3f(loc(P, "u_eye"), eye[0], eye[1], eye[2]);
    c.glUniform3f(loc(P, "u_mid"), pl.mid[0], pl.mid[1], pl.mid[2]);
    c.glUniform3f(loc(P, "u_acc"), acc.r, acc.g, acc.b);
    c.glUniform1f(loc(P, "u_ops"), if (theme.opsOn()) 1 else 0);
    c.glUniform1f(loc(P, "u_time"), s.t);
    c.glUniform1i(loc(P, "u_tex"), 0);
    // 指先の近くだけガラスを透かして、奥の手を見せる
    const h_now = hand() orelse lib.Hand{};
    c.glUniform4f(loc(P, "u_tip"), pl.tip[0], pl.tip[1], pl.tip[2], pl.r);
    c.glUniform2f(loc(P, "u_touch"), h_now.reach, if (h_now.contact) 1 else 0);
    c.glActiveTexture(c.GL_TEXTURE0);
    c.glBindTexture(c.GL_TEXTURE_2D, s.atlas.tex);
    c.glBindVertexArray(s.vao);
    c.glDepthMask(c.GL_FALSE);
    // 上下の細い輪(半周ずつ)
    c.glUniform1i(loc(P, "u_ring"), 1);
    c.glUniform1f(loc(P, "u_turn"), 0);
    c.glUniform1f(loc(P, "u_w"), std.math.pi);
    c.glUniform1f(loc(P, "u_h"), h * 0.02);
    c.glUniform1f(loc(P, "u_th"), if (back) std.math.pi else 0);
    c.glUniform1f(loc(P, "u_spin"), s.spin.a);
    c.glUniform1f(loc(P, "u_r"), pl.r);
    c.glUniform1f(loc(P, "u_alpha"), e * @as(f32, if (back) 0.4 else 0.8));
    for ([_]f32{ -0.62, 0.62 }) |k| {
        c.glUniform1f(loc(P, "u_y"), h * k * e);
        c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, (SEG + 1) * 2);
    }
    portal(P, back, pl);
    c.glUniform1i(loc(P, "u_ring"), 0);
    const front = s.spin.front();
    for (0..lib.N) |i| {
        const fade = if (s.quiet) lib.ease(s.clock / lib.RISE) else 1;
        const cl: lib.Climb = if (s.quiet) .{ .up = 1, .turn = 0, .open = 1 } else lib.climb(order(i), s.clock);
        const th = s.spin.angle(i) + cl.turn;
        if ((@cos(th) < 0) != back or cl.up <= 0) continue;
        const o = 0.5 + 0.5 * cl.open; // 上がる間は、光る細い帯
        const turn = if (i == s.detail) s.turned else 0;
        const cellno: usize = if (turn > 0.5) lib.N else i;
        c.glUniform1f(loc(P, "u_th"), th);
        c.glUniform1f(loc(P, "u_turn"), std.math.pi * if (turn > 0.5) turn - 1 else turn);
        c.glUniform1f(loc(P, "u_h"), h * o);
        c.glUniform1f(loc(P, "u_w"), width() * (0.25 + 0.75 * cl.open));
        c.glUniform1f(loc(P, "u_y"), (pl.floor - h - pl.mid[1]) * (1 - cl.up));
        c.glUniform1f(loc(P, "u_r"), pl.r * (0.24 + 0.76 * cl.up) * (1 + 0.07 * s.press[i]));
        c.glUniform2f(loc(P, "u_cell"), @floatFromInt(cellno % GRID), @floatFromInt(cellno / GRID));
        c.glUniform1f(loc(P, "u_sel"), if (i == front or cl.open < 1) 1 else 0);
        c.glUniform1f(loc(P, "u_press"), s.press[i] + 2.5 * (1 - cl.open));
        c.glUniform1f(loc(P, "u_alpha"), fade * @as(f32, if (back) 0.5 else 1));
        var rip: [6 * 3]f32 = .{ 0, 0, 100 } ** 6;
        for (s.ripples, 0..) |rp, k| if (rp.panel == i) {
            rip[k * 3 ..][0..3].* = .{ rp.u, rp.v, s.t - rp.t };
        };
        // ファイルを運ぶ間は、手が近くても字とアイコンをあまり薄くしない
        c.glUniform2f(loc(P, "u_touch"), h_now.reach * @as(f32, if (i == FILES and s.fm != null) 0.45 else 1), if (h_now.contact) 1 else 0);
        if (i == FILES) if (s.fm) |m| for (files.touches(m.plan, m.d), 0..) |q, k| if (q) |x| {
            rip[k * 3 ..][0..3].* = .{ x.at[0] / files.W - 0.5, x.at[1] / files.H, x.age * 1.6 };
        };
        c.glUniform3fv(loc(P, "u_rip"), 6, &rip);
        c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, (SEG + 1) * 2);
    }
    if (!back) drawCard(P, h, pl);
    if (!back) drawKeys(P, h, pl);
    c.glDepthMask(c.GL_TRUE);
    c.glBindVertexArray(0);
}

/// 足元の円環と、そこから立つ光(パネルが出入りする間だけ強い)。床の上なので傾けない
fn portal(P: c.GLuint, back: bool, pl: Place) void {
    const loc = struct {
        fn f(p: c.GLuint, n: [*:0]const u8) c.GLint {
            return c.glGetUniformLocation(p, n);
        }
    }.f;
    const id = [16]f32{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };
    c.glUniformMatrix4fv(loc(P, "u_lean"), 1, c.GL_FALSE, &id);
    const on = if (s.quiet) 0 else lib.portal(s.clock);
    const y = pl.floor - pl.mid[1];
    for ([_]f32{ 1, 0.9 }) |k| {
        c.glUniform1f(loc(P, "u_r"), pl.r * k);
        c.glUniform1f(loc(P, "u_h"), pl.r * 0.012);
        c.glUniform1f(loc(P, "u_y"), y + pl.r * 0.006);
        c.glUniform1f(loc(P, "u_alpha"), weight() * (0.35 + 0.9 * on) * @as(f32, if (back) 0.7 else 1));
        c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, (SEG + 1) * 2);
    }
    if (on > 0.01) {
        c.glUniform1i(loc(P, "u_ring"), 2);
        c.glUniform1f(loc(P, "u_r"), pl.r);
        c.glUniform1f(loc(P, "u_h"), pl.r * 1.3);
        c.glUniform1f(loc(P, "u_y"), y + pl.r * 0.65);
        c.glUniform1f(loc(P, "u_alpha"), on);
        c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, (SEG + 1) * 2);
    }
    c.glUniformMatrix4fv(loc(P, "u_lean"), 1, c.GL_FALSE, &pl.lean);
}

/// ひらいた窓の札: 糸から上へ浮かび、パネルの列の上で止まって消える
fn drawCard(P: c.GLuint, h: f32, pl: Place) void {
    const age = s.t - s.card.t;
    if (age < 0 or age > CARD_T or s.card.len == 0) return;
    const loc = struct {
        fn f(p: c.GLuint, n: [*:0]const u8) c.GLint {
            return c.glGetUniformLocation(p, n);
        }
    }.f;
    const k = lib.ease(age / 0.7);
    const from = lib.string(s.strings[s.card.tag].f, PLUCK);
    const size = 0.2 + 0.5 * k;
    c.glUniform1f(loc(P, "u_th"), 0.42 + 0.3 * k);
    c.glUniform1f(loc(P, "u_turn"), 0);
    c.glUniform1f(loc(P, "u_w"), width() * size);
    c.glUniform1f(loc(P, "u_h"), h * size);
    c.glUniform1f(loc(P, "u_y"), pl.r * from[1] * (1 - k) + h * 0.98 * k);
    c.glUniform1f(loc(P, "u_r"), pl.r * (0.7 + 0.3 * k));
    c.glUniform2f(loc(P, "u_cell"), @floatFromInt(CARD % GRID), @floatFromInt(CARD / GRID));
    c.glUniform1f(loc(P, "u_sel"), 1);
    c.glUniform1f(loc(P, "u_press"), 1 - k);
    c.glUniform1f(loc(P, "u_alpha"), settled() * lib.ease(age / 0.2) * lib.ease((CARD_T - age) / 0.6));
    const rip = [_]f32{ 0, 0, 100 } ** 6;
    c.glUniform3fv(loc(P, "u_rip"), 6, &rip);
    c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, (SEG + 1) * 2);
}

/// 鍵盤の濃さ: 打っている間だけ出る
fn keysOn() f32 {
    if (s.op != .type) return 0;
    const d = s.t - s.op_t;
    return lib.ease((d - 0.3) / 0.5) * lib.ease((lib.duration(.type) - d) / 0.5);
}

fn drawKeys(P: c.GLuint, h: f32, pl: Place) void {
    const on = keysOn();
    if (on < 0.01) return;
    const loc = struct {
        fn f(p: c.GLuint, n: [*:0]const u8) c.GLint {
            return c.glGetUniformLocation(p, n);
        }
    }.f;
    c.glUniform1f(loc(P, "u_th"), lib.KEYS_TH);
    c.glUniform1f(loc(P, "u_turn"), 0);
    c.glUniform1f(loc(P, "u_w"), width());
    c.glUniform1f(loc(P, "u_h"), h * 0.72);
    c.glUniform1f(loc(P, "u_y"), pl.r * lib.KEYS_Y);
    c.glUniform1f(loc(P, "u_r"), pl.r * 0.74);
    c.glUniform2f(loc(P, "u_cell"), @floatFromInt(KEYS % GRID), @floatFromInt(KEYS / GRID));
    c.glUniform1f(loc(P, "u_sel"), 1);
    c.glUniform1f(loc(P, "u_press"), 0);
    c.glUniform1f(loc(P, "u_alpha"), settled() * on);
    const rip = [_]f32{ 0, 0, 100 } ** 6;
    c.glUniform3fv(loc(P, "u_rip"), 6, &rip);
    c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, (SEG + 1) * 2);
}

/// 琴の糸と、その端の番号。糸はまとめて 1 回で描く
fn drawStrings(vp: [16]f32, pl: Place, acc: Color, view: [2]f32) void {
    if (s.str_prog == 0) s.str_prog = gfx.program(str_vs, str_fs) catch return;
    const P = s.str_prog;
    const loc = struct {
        fn f(p: c.GLuint, n: [*:0]const u8) c.GLint {
            return c.glGetUniformLocation(p, n);
        }
    }.f;
    var a: [lib.STRINGS * 4]f32 = undefined;
    var b: [lib.STRINGS * 2]f32 = undefined;
    for (s.strings, 0..) |x, i| {
        const e = lib.string(x.f, 1);
        a[i * 4 ..][0..4].* = .{ e[0], e[1], e[2], x.on * settled() * (1 - 0.8 * keysOn()) }; // 鍵盤が出ている間は薄く
        b[i * 2 ..][0..2].* = .{ x.amp * @exp(-(s.t - x.t) * 2.6), @min(x.hot, 1) };
    }
    // 引いている糸は、指先まで折れる
    var pull = [4]f32{ 0, 0, 0, -1 };
    if (s.op) |op| if (lib.onString(op)) if (hand()) |hd| if (hd.contact) {
        const g = hd.goal.?;
        pull = .{ g[0], g[1], g[2], @floatFromInt(s.now.tag) };
    };
    c.glUseProgram(P);
    c.glUniformMatrix4fv(loc(P, "u_vp"), 1, c.GL_FALSE, &vp);
    c.glUniform4f(loc(P, "u_mid"), pl.mid[0], pl.mid[1], pl.mid[2], pl.r);
    c.glUniformMatrix4fv(loc(P, "u_lean"), 1, c.GL_FALSE, &pl.lean);
    c.glUniform4fv(loc(P, "u_a"), lib.STRINGS, &a);
    c.glUniform2fv(loc(P, "u_b"), lib.STRINGS, &b);
    c.glUniform4f(loc(P, "u_pull"), pull[0], pull[1], pull[2], pull[3]);
    c.glUniform2f(loc(P, "u_view"), view[0], view[1]);
    c.glUniform3f(loc(P, "u_acc"), acc.r, acc.g, acc.b);
    c.glUniform1f(loc(P, "u_ops"), if (theme.opsOn()) 1 else 0);
    c.glUniform1f(loc(P, "u_time"), s.t);
    c.glUniform1i(loc(P, "u_tex"), 0);
    c.glActiveTexture(c.GL_TEXTURE0);
    c.glBindTexture(c.GL_TEXTURE_2D, s.atlas.tex);
    c.glBindVertexArray(s.vao);
    c.glDepthMask(c.GL_FALSE);
    c.glUniform1i(loc(P, "u_num"), 0);
    c.glDrawArraysInstanced(c.GL_TRIANGLE_STRIP, 0, (SEG + 1) * 2, lib.STRINGS);
    c.glUniform1i(loc(P, "u_num"), 1);
    c.glDrawArraysInstanced(c.GL_TRIANGLE_STRIP, 0, (SEG + 1) * 2, lib.STRINGS);
    c.glDepthMask(c.GL_TRUE);
    c.glBindVertexArray(0);
}

fn init() bool {
    s.prog = gfx.program(vs, fs) catch return false;
    var v: [(SEG + 1) * 4]f32 = undefined;
    for (0..SEG + 1) |i| {
        const x = @as(f32, @floatFromInt(i)) / SEG - 0.5;
        v[i * 4 ..][0..4].* = .{ x, -0.5, x, 0.5 };
    }
    c.glGenVertexArrays(1, &s.vao);
    c.glGenBuffers(1, &s.vbo);
    c.glBindVertexArray(s.vao);
    c.glBindBuffer(c.GL_ARRAY_BUFFER, s.vbo);
    c.glBufferData(c.GL_ARRAY_BUFFER, @sizeOf(@TypeOf(v)), &v, c.GL_STATIC_DRAW);
    c.glEnableVertexAttribArray(0);
    c.glVertexAttribPointer(0, 2, c.GL_FLOAT, c.GL_FALSE, 0, null);
    c.glBindVertexArray(0);
    return true;
}

const str_vs =
    \\#version 300 es
    \\layout(location = 0) in vec2 a;
    \\uniform mat4 u_vp; uniform mat4 u_lean; uniform vec4 u_mid; uniform vec4 u_a[9]; uniform vec2 u_b[9]; uniform vec4 u_pull; uniform vec2 u_view;
    \\uniform float u_time; uniform int u_num;
    \\out vec2 v_q; out float v_al; out float v_hot;
    \\vec4 at(int i, float u){
    \\  vec4 s = u_a[i];
    \\  vec3 p = vec3(s.x * u, s.y, s.z);
    \\  p.y += u_b[i].x * sin(1.5707963 * (u + 1.0)) * sin(u_time * 50.0 + float(i));
    \\  if (int(u_pull.w) == i) {
    \\    float w = 1.0 - abs(p.x - u_pull.x) / (p.x < u_pull.x ? u_pull.x + s.x : s.x - u_pull.x);
    \\    p.yz += (u_pull.yz - s.yz) * clamp(w, 0.0, 1.0);
    \\  }
    \\  return u_vp * vec4(u_mid.xyz + mat3(u_lean) * p * u_mid.w, 1.0);
    \\}
    \\void main(){
    \\  int i = gl_InstanceID;
    \\  v_al = u_a[i].w; v_hot = u_b[i].y;
    \\  if (u_num == 1) {
    \\    // 左の端の番号
    \\    gl_Position = at(i, -1.0);
    \\    float h = 0.075 * u_mid.w * u_vp[1][1];
    \\    gl_Position.xy += vec2((a.x * 1.33 - 0.6) * h * u_view.y / u_view.x, a.y * h);
    \\    vec2 c = vec2(float(i % 3), float(i / 3));
    \\    v_q = vec2((3.0 + (c.x + a.x + 0.5) / 3.0) / 4.0, 1.0 - (2.0 + (c.y + 0.5 - a.y) / 3.0) / 4.0);
    \\    return;
    \\  }
    \\  float u = a.x * 2.0;
    \\  vec4 p = at(i, u), q = at(i, u + 0.02);
    \\  vec2 d = normalize((q.xy / q.w - p.xy / p.w) * u_view + vec2(1e-5, 0.0));
    \\  float W = max(u_view.y / 90.0, 8.0);
    \\  p.xy += vec2(-d.y, d.x) * a.y * W * 2.0 / u_view * p.w;
    \\  gl_Position = p; v_q = vec2(u, a.y * W);
    \\}
;
const str_fs =
    \\#version 300 es
    \\precision highp float; precision highp int;
    \\in vec2 v_q; in float v_al; in float v_hot;
    \\uniform sampler2D u_tex; uniform vec3 u_acc; uniform float u_ops; uniform int u_num; uniform vec2 u_view;
    \\out vec4 o;
    \\void main(){
    \\  if (u_num == 1) { o = texture(u_tex, v_q) * v_al * (0.45 + 0.55 * v_hot); return; }
    \\  float d = abs(v_q.y), w = max(u_view.y / 900.0, 0.8);
    \\  vec3 thread = mix(mix(u_acc, vec3(0.86, 0.94, 1.0), 0.6), u_acc, u_ops);
    \\  vec3 col = mix(thread, vec3(1.0), 0.75 * v_hot);
    \\  float core = 1.0 - smoothstep(w * 0.6, w * 1.5, d);
    \\  float glow = exp(-pow(d / (w * 3.0), 2.0)) * (0.12 + 0.7 * v_hot);
    \\  float al = clamp(core * (0.75 + 0.25 * v_hot) + glow, 0.0, 1.0) * v_al * (1.0 - 0.5 * v_q.x * v_q.x);
    \\  o = vec4(col * al, al);
    \\}
;
const vs =
    \\#version 300 es
    \\layout(location = 0) in vec2 a;
    \\uniform mat4 u_vp; uniform mat4 u_lean; uniform vec3 u_mid;
    \\uniform float u_th; uniform float u_w; uniform float u_h; uniform float u_y; uniform float u_r; uniform float u_turn;
    \\out vec2 v_a; out vec3 v_n; out vec3 v_p; out float v_th;
    \\void main(){
    \\  float th = u_th + a.x * u_w;
    \\  vec3 p = vec3(u_r * sin(th), u_y + a.y * u_h, -u_r * cos(th));
    \\  vec3 pc = vec3(u_r * sin(u_th), 0.0, -u_r * cos(u_th));
    \\  float k = cos(u_turn), s = sin(u_turn);
    \\  mat3 R = mat3(k, 0.0, -s, 0.0, 1.0, 0.0, s, 0.0, k);
    \\  v_n = mat3(u_lean) * R * vec3(sin(th), 0.0, -cos(th));
    \\  v_p = u_mid + mat3(u_lean) * (pc + R * (p - pc));
    \\  v_a = a; v_th = th;
    \\  gl_Position = u_vp * vec4(v_p, 1.0);
    \\}
;
const fs =
    \\#version 300 es
    \\precision highp float;
    \\in vec2 v_a; in vec3 v_n; in vec3 v_p; in float v_th;
    \\uniform sampler2D u_tex; uniform vec3 u_eye; uniform vec3 u_acc; uniform vec2 u_cell; uniform vec3 u_rip[6];
    \\uniform float u_alpha; uniform float u_sel; uniform float u_press; uniform float u_ops; uniform float u_time; uniform float u_spin;
    \\uniform int u_ring; uniform vec4 u_tip; uniform vec2 u_touch; uniform float u_floor;
    \\out vec4 o;
    \\const vec2 SZ = vec2(320.0, 240.0);
    \\float hash(vec2 p){ return fract(sin(dot(p, vec2(127.1, 311.7))) * 43758.5453); }
    \\void main(){
    \\  vec3 V = normalize(u_eye - v_p);
    \\  float f = dot(normalize(v_n), V);
    \\  if (u_ring == 2) {
    \\    // 円環から立つ光: 上ほど淡く、縦の筋がゆっくり流れる
    \\    float up = 0.5 - v_a.y;
    \\    float a = u_alpha * 0.2 * up * up * up * (0.7 + 0.3 * sin(v_th * 40.0 + u_time * 1.5));
    \\    o = vec4(u_acc * a, a);
    \\    return;
    \\  }
    \\  if (v_p.y < u_floor && u_ring == 0) discard; // 円環の下は、まだ見えない
    \\  if (u_ring == 1) {
    \\    // 輪: 細い光と、筒と一緒に回る目盛り
    \\    float t = fract((v_th - u_spin) / 6.2831853 * 64.0);
    \\    float a = u_alpha * (0.35 + 0.5 * step(t, 0.12));
    \\    o = vec4(u_acc * a, a);
    \\    return;
    \\  }
    \\  // 外から見ても内から見ても、文字は正しい向き
    \\  vec2 a = vec2(f >= 0.0 ? v_a.x : -v_a.x, v_a.y);
    \\  vec2 px = a * SZ;
    \\  // 水面の波紋: 触れた所から輪が広がり、中の文字を少し揺らす
    \\  float wave = 0.0; vec2 push = vec2(0.0);
    \\  for (int i = 0; i < 6; i++) {
    \\    float age = u_rip[i].z;
    \\    if (age > 1.8) continue;
    \\    vec2 d = px - vec2(f >= 0.0 ? u_rip[i].x : -u_rip[i].x, 0.5 - u_rip[i].y) * SZ;
    \\    float l = length(d), r = 220.0 * (1.0 - exp(-age * 1.9));
    \\    float fade = 1.0 - age / 1.8;
    \\    float w = (exp(-pow((l - r) / 7.0, 2.0)) + 0.55 * exp(-pow((l - r * 0.62) / 5.0, 2.0))) * fade;
    \\    wave += w; push += d / max(l, 1.0) * w * 5.0;
    \\  }
    \\  vec2 q = clamp(px - push, -SZ * 0.5, SZ * 0.5);
    \\  vec2 uv = q / SZ + 0.5;
    \\  // 絵は上が 1(描く先の縦の向き)。マスは上の段から並ぶ
    \\  vec4 t = texture(u_tex, vec2((u_cell.x + uv.x) / 4.0, 1.0 - (u_cell.y + 1.0 - uv.y) / 4.0));
    \\  // 角: 星の海は丸く、朱鏡は四角く
    \\  float rad = mix(16.0, 0.0, u_ops);
    \\  vec2 k = abs(px) - (SZ * 0.5 - rad - 1.0);
    \\  float sd = length(max(k, 0.0)) + min(max(k.x, k.y), 0.0) - rad;
    \\  float aa = max(fwidth(sd), 0.5);
    \\  float inside = 1.0 - smoothstep(-aa, aa, sd);
    \\  float rim = 1.0 - smoothstep(0.0, 1.4 + aa, abs(sd + 1.5));
    \\  // 地: 夜の水(下ほど濃い)に、かすかな星。朱鏡は墨
    \\  vec3 night = mix(vec3(0.020, 0.045, 0.10), vec3(0.035, 0.10, 0.19), uv.y);
    \\  vec3 base = mix(night, vec3(0.027, 0.031, 0.045), u_ops);
    \\  vec2 g = floor(px / 9.0);
    \\  float star = step(0.985, hash(g + u_cell * 31.0)) * smoothstep(3.0, 0.5, length(px - (g + 0.5) * 9.0));
    \\  base += (1.0 - u_ops) * star * vec3(0.5, 0.7, 0.9) * (0.5 + 0.5 * sin(u_time * 1.3 + hash(g) * 40.0));
    \\  float edge = pow(1.0 - abs(f), 2.0);
    \\  base += u_acc * (0.10 * edge + 0.10 * u_press + 0.35 * wave);
    \\  float tip = length(v_p - u_tip.xyz) / u_tip.w;
    \\  float clear = u_touch.x * exp(-pow(tip / 0.42, 2.0));
    \\  base += u_acc * u_touch.y * exp(-pow(tip / 0.06, 2.0)) * 2.0;
    \\  t *= 1.0 - 0.45 * clear;
    \\  float ba = (0.52 + 0.10 * u_sel + 0.2 * edge) * (1.0 - 0.72 * clear) * inside;
    \\  vec3 col = base * ba + u_acc * wave * 0.35 * inside;
    \\  col = col * (1.0 - t.a) + t.rgb;
    \\  float al = ba + t.a * (1.0 - ba);
    \\  float ra = rim * inside * (0.45 + 0.45 * u_sel + 0.4 * u_press);
    \\  col = col * (1.0 - ra) + u_acc * ra;
    \\  al = al + ra * (1.0 - al);
    \\  col += u_acc * al * smoothstep(0.35 * u_tip.w, 0.0, v_p.y - u_floor); // 円環をくぐる所は光る
    \\  o = vec4(col, al) * u_alpha;
    \\}
;
