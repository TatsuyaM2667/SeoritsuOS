// 小さなファイルマネージャーの段取り: 端末で打ったコマンド(cd・ls・rm・mv・cp・mkdir など)から、
// 何をどこへ動かすか(タップ・ドラッグ＆ドロップ)と、指の位置の時間割りを決める。画面にも OS にも触れない。
// 座標はパネルの絵(W × H、左上が原点)
const std = @import("std");

pub const W: f32 = 320;
pub const H: f32 = 240;
pub const COLS = 4;
/// 1 度に見える数
pub const SLOTS = 8;
pub const MAX = SLOTS * 2;
const NAME = 48;

pub const Op = enum { open, list, discard, move, copy, create };

pub const Item = struct {
    buf: [NAME]u8 = undefined,
    len: u8 = 0,
    dir: bool = false,

    pub fn init(nm: []const u8, dir: bool) Item {
        var x = Item{ .dir = dir };
        var l = @min(nm.len, NAME);
        while (l > 0 and l < nm.len and (nm[l] & 0xC0) == 0x80) l -= 1; // UTF-8 の途中で切らない
        @memcpy(x.buf[0..l], nm[0..l]);
        x.len = @intCast(l);
        return x;
    }

    pub fn name(self: *const Item) []const u8 {
        return self.buf[0..self.len];
    }
};

/// コマンドの、ファイルを指す引数
pub const Args = struct {
    first: []const u8 = "",
    /// 2 つ以上あるときの最後(mv・cp の行き先)
    last: []const u8 = "",
    n: usize = 0,
    /// 作るのはフォルダ(mkdir)
    folder: bool = false,
};

pub fn parse(line: []const u8) Args {
    var a = Args{};
    var it = std.mem.tokenizeAny(u8, line, " \t");
    var cmd = it.next() orelse return a;
    while (std.mem.indexOfScalar(u8, cmd, '=') != null or any(cmd, &.{ "sudo", "doas", "command", "builtin", "time", "nohup", "exec", "nice", "env" })) cmd = it.next() orelse return a;
    if (any(cmd, &.{"git"})) _ = it.next();
    a.folder = any(cmd, &.{"mkdir"});
    var opts = true;
    while (it.next()) |raw| {
        if (any(raw, &.{ ";", "&&", "||", "|", "&" }) or raw[0] == '>' or raw[0] == '<') break;
        const cut = raw[raw.len - 1] == ';';
        const w = std.mem.trim(u8, if (cut) raw[0 .. raw.len - 1] else raw, "'\"");
        if (opts and std.mem.eql(u8, w, "--")) opts = false else if (w.len > 0 and !(opts and w[0] == '-' and w.len > 1)) {
            if (a.n == 0) a.first = w else a.last = w;
            a.n += 1;
        }
        if (cut) break;
    }
    return a;
}

fn any(w: []const u8, names: []const []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, w, n)) return true;
    return false;
}

/// 最後の / より後の名前
pub fn base(p: []const u8) []const u8 {
    return std.fs.path.basename(p);
}

/// 今のフォルダの中の名前か(別の場所や .. ・~ ではない)
fn here(p: []const u8) bool {
    const w = std.mem.trimRight(u8, p, "/");
    return w.len > 0 and std.mem.indexOfScalar(u8, w, '/') == null and !any(w, &.{ ".", "..", "-", "~" });
}

/// 触る所: 項目・上の場所の欄・ごみ箱・「＋」
pub const Spot = union(enum) { slot: usize, path, trash, plus };

pub fn pos(p: Spot) [2]f32 {
    return switch (p) {
        .slot => |i| .{ 43 + 78 * @as(f32, @floatFromInt(i % COLS)), 74 + 76 * @as(f32, @floatFromInt(i / COLS)) },
        .path => .{ 120, 22 },
        .trash => .{ 280, 214 },
        .plus => .{ 40, 214 },
    };
}

pub const Plan = struct {
    op: Op = .list,
    items: [MAX]Item = undefined,
    n: usize = 0,
    /// 始まりと行き先。drag でなければ a を押すだけ
    a: Spot = .path,
    b: Spot = .path,
    drag: bool = false,
    /// 運ぶもの(項目の番号。項目に無いものは held だけ)と、いっしょに運ぶほかの数
    src: ?usize = null,
    held: Item = .{},
    more: usize = 0,
    /// 名前を変えるだけの mv の、新しい名前
    rename: bool = false,
    to: Item = .{},

    fn find(self: *const Plan, nm: []const u8) ?usize {
        for (self.items[0..self.n], 0..) |*x, i| if (std.mem.eql(u8, x.name(), nm)) return i;
        return null;
    }

    fn is(self: *const Plan, i: usize, need: [2]?Item) bool {
        for (need) |q| if (q) |x| if (std.mem.eql(u8, x.name(), self.items[i].name())) return true;
        return false;
    }

    /// 手は 1 本で通す: 行き来の真ん中がある側(右手 −1・左手 +1)
    pub fn side(self: *const Plan) f32 {
        const x = pos(self.a)[0] + pos(if (self.drag) self.b else self.a)[0];
        return if (x > W) 1 else -1;
    }
};

/// list: 今のフォルダの中身(並びのまま)。src_dir・dst_dir: 最初と最後の引数が、今あるフォルダか
pub fn plan(op: Op, args: Args, list: []const Item, src_dir: bool, dst_dir: bool) Plan {
    var p = Plan{ .op = op };
    const first = Item.init(base(args.first), src_dir);
    const last = Item.init(base(args.last), true);
    const from_here = here(args.first);
    const into = dst_dir and here(args.last); // 見えているフォルダへ入れる
    const away = args.n > 1 and !into and (dst_dir or !here(args.last)); // 見えていない場所へ
    // 見えていないといけないもの・まだあってはいけないもの(コマンドが先に終わっていることがある)
    var need: [2]?Item = .{ null, null };
    var hide: ?Item = null;
    var free = false;
    switch (op) {
        .list => {},
        .open => if (from_here) {
            need[0] = Item.init(first.name(), true);
        },
        .discard => need[0] = first,
        .create => {
            hide = first;
            free = true;
        },
        .move, .copy => {
            if (from_here) need[0] = first;
            if (into) need[1] = last else if (!away or !from_here) {
                free = op == .copy or !from_here;
                hide = Item.init(base(if (here(args.last)) args.last else args.first), src_dir);
                if (!from_here and !here(args.last)) hide = first;
            }
        },
    }
    const cap: usize = if (op == .list) MAX else if (free) SLOTS - 1 else SLOTS;
    for (list) |x| {
        if (p.n >= cap) break;
        if (hide) |h| if (std.mem.eql(u8, h.name(), x.name())) continue;
        p.items[p.n] = x;
        p.n += 1;
    }
    // 見えていないものは、終わりの方と入れ替える
    var tail = cap;
    for (need) |q| if (q) |x| if (p.find(x.name()) == null) {
        if (p.n < cap) {
            p.items[p.n] = x;
            p.n += 1;
        } else {
            tail -= 1;
            while (p.is(tail, need)) tail -= 1;
            p.items[tail] = x;
        }
    };
    p.held = first;
    switch (op) {
        .list => {
            p.a = .{ .slot = 6 };
            p.b = .{ .slot = 2 };
            p.drag = true;
        },
        .open => p.a = if (need[0]) |x| .{ .slot = p.find(x.name()).? } else .path,
        .discard => {
            p.src = p.find(first.name());
            p.a = .{ .slot = p.src.? };
            p.b = .trash;
            p.drag = true;
            p.more = args.n -| 1;
        },
        .create => {
            p.held.dir = args.folder;
            p.a = .plus;
            p.b = .{ .slot = p.n };
            p.drag = true;
            p.more = args.n -| 1;
        },
        .move, .copy => {
            p.more = args.n -| 2;
            p.src = if (from_here) p.find(first.name()) else null;
            p.a = if (p.src) |i| .{ .slot = i } else .path;
            p.drag = true;
            if (into) p.b = .{ .slot = p.find(last.name()).? } else if (away and from_here) p.b = .path else if (op == .move and from_here) {
                p.drag = false;
                p.rename = true;
                p.to = Item.init(base(args.last), src_dir);
            } else {
                p.b = .{ .slot = p.n };
                p.to = hide.?;
            }
        },
    }
    return p;
}

/// 開く(筒が回って正面に来たところで、真ん中を押す)・つかむ(押す)・運び始める・着く・離す(始めてからの秒)
pub const OPEN: f32 = 0.75;
pub const GRAB: f32 = 1.4;
const GO: f32 = 1.54;
const ARRIVE: f32 = 2.3;

pub fn releaseAt(p: *const Plan) f32 {
    return if (p.drag) ARRIVE + 0.1 else GRAB + 0.18;
}

pub const Frame = struct {
    /// 指の位置と、面からの離れ(0 = 触れている)
    at: [2]f32,
    lift: f32,
    touch: bool,
    /// 手を出しておくか
    hand: bool,
    /// 運んでいる進み(0 … 1)
    k: f32,
    /// 項目をつかんでいる
    held: bool,
};

pub fn frame(p: *const Plan, d: f32) Frame {
    const mid = [2]f32{ W / 2, H / 2 };
    const a = pos(p.a);
    const b = pos(if (p.drag) p.b else p.a);
    const rel = releaseAt(p);
    const go = ease((d - OPEN - 0.2) / (GRAB - OPEN - 0.25));
    const k = if (p.drag) ease((d - GO) / (ARRIVE - GO)) else 0;
    const from = mix(mid, a, go);
    const opened = d >= OPEN and d < OPEN + 0.14;
    const on = d >= GRAB and d < rel;
    return .{
        .at = if (d < GRAB) from else mix(a, b, k),
        .lift = if (opened or on) 0 else if (d < OPEN) 1 - ease((d - 0.2) / (OPEN - 0.2)) else if (d < GRAB) @sin(std.math.pi * std.math.clamp((d - OPEN - 0.14) / (GRAB - OPEN - 0.14), 0, 1)) * 0.7 else ease((d - rel) / 0.3),
        .touch = opened or on,
        .hand = d < rel + 0.35,
        .k = k,
        .held = on and p.drag and p.op != .list,
    };
}

/// 触れた所の波紋(位置と、触れてからの秒)。まだのものは null
pub fn touches(p: *const Plan, d: f32) [3]?struct { at: [2]f32, age: f32 } {
    const rel = releaseAt(p);
    return .{
        if (d >= OPEN) .{ .at = .{ W / 2, H / 2 }, .age = d - OPEN } else null,
        if (d >= GRAB) .{ .at = pos(p.a), .age = d - GRAB } else null,
        if (p.drag and d >= rel) .{ .at = pos(p.b), .age = d - rel } else null,
    };
}

fn mix(a: [2]f32, b: [2]f32, k: f32) [2]f32 {
    return .{ a[0] + (b[0] - a[0]) * k, a[1] + (b[1] - a[1]) * k };
}

fn ease(x: f32) f32 {
    const t = std.math.clamp(x, 0, 1);
    return t * t * (3 - 2 * t);
}

const t_ = std.testing;

// shortcut: 空白入りの名前は最初の語だけになる。困ったら引用符の中をまとめて読む
test "引数: 道具の前置き・オプション・引用符・続きのコマンドを飛ばす" {
    const a = parse("doas mv -v -- 'a' x y/ && ls z");
    try t_.expectEqualStrings("a", a.first);
    try t_.expectEqualStrings("y/", a.last);
    try t_.expect(parse("mkdir -p src/new").folder);
    try t_.expectEqualStrings("src/new", parse("mkdir -p src/new").first);
    try t_.expectEqualStrings("x", parse("git rm x; ls").first);
    try t_.expectEqual(@as(usize, 0), parse("cd").n);
    try t_.expectEqualStrings("-", parse("cd -").first);
}

fn sample(buf: []Item, n: usize) []Item {
    for (buf[0..n], 0..) |*x, i| {
        var b: [8]u8 = undefined;
        x.* = Item.init(std.fmt.bufPrint(&b, "f{d}", .{i}) catch unreachable, i < 3);
    }
    return buf[0..n];
}

test "段取り: 運ぶもの・行き先が、いつも見えている" {
    var buf: [24]Item = undefined;
    const L = sample(&buf, 24);
    // 奥の方のファイルを、奥の方のフォルダへ
    var p = plan(.move, parse("mv f20 f22"), L, false, true);
    try t_.expectEqualStrings("f20", p.items[p.a.slot].name());
    try t_.expectEqualStrings("f22", p.items[p.b.slot].name());
    try t_.expect(p.drag and p.a.slot != p.b.slot and p.n == SLOTS);
    // 名前を変える: 押すだけ
    p = plan(.move, parse("mv f1 g"), L, true, false);
    try t_.expect(p.rename and !p.drag);
    try t_.expectEqualStrings("g", p.to.name());
    // 上のフォルダへ・ほかの場所から
    try t_.expect(plan(.move, parse("mv f1 ../"), L, true, true).b == .path);
    p = plan(.copy, parse("cp /etc/hosts ."), L, false, true);
    try t_.expect(p.a == .path and p.b.slot == SLOTS - 1);
    try t_.expectEqualStrings("hosts", p.to.name());
    p = plan(.copy, parse("cp f1 g"), L[0..3], true, false);
    try t_.expect(p.b.slot == 3 and p.src.? == 1);
    // 先に終わっていて、もう無い・もうある
    p = plan(.discard, parse("rm gone x"), L, false, false);
    try t_.expectEqualStrings("gone", p.items[p.a.slot].name());
    try t_.expect(p.b == .trash and p.more == 1);
    p = plan(.create, parse("mkdir f2"), L, true, false);
    try t_.expect(p.find("f2") == null and p.held.dir and p.b.slot == p.n);
    // cd: 見えるフォルダは押す。それ以外は上の欄
    p = plan(.open, parse("cd f2/"), L, true, false);
    try t_.expectEqualStrings("f2", p.items[p.a.slot].name());
    for ([_][]const u8{ "cd ..", "cd", "cd ~/x", "cd -" }) |l| try t_.expect(plan(.open, parse(l), L, true, false).a == .path);
}

test "時間割り: 指は跳ばず、触れている間だけつかみ、ちょうど行き先で離す" {
    var buf: [24]Item = undefined;
    const L = sample(&buf, 24);
    for ([_]struct { Op, []const u8, bool }{ .{ .move, "mv f5 f1", true }, .{ .discard, "rm f3", false }, .{ .create, "mkdir q", false }, .{ .open, "cd f1", false }, .{ .list, "ls", false }, .{ .copy, "cp f6 ../", true } }) |x| {
        const p = plan(x[0], parse(x[1]), L, false, x[2]);
        var prev = frame(&p, 0);
        var d: f32 = 0;
        while (d < releaseAt(&p) + 1) : (d += 1.0 / 120.0) {
            const f = frame(&p, d);
            try t_.expect(std.math.hypot(f.at[0] - prev.at[0], f.at[1] - prev.at[1]) < 8 and @abs(f.lift - prev.lift) < 0.06);
            try t_.expect(!f.held or f.lift == 0);
            if (prev.held and !f.held) try t_.expectApproxEqAbs(pos(p.b)[0], f.at[0], 0.5);
            prev = f;
        }
        try t_.expect(!prev.hand);
    }
}
