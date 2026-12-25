// 画面: 左にアカウントと箱、真ん中に一覧、右に本文(または書く欄)。
//
// 描くたびに押せる所を hits に並べ、押されたらいちばん上のものの Act を行う。サーバーとのやりとりは store.zig に頼むだけで待たない。
// 棚(hub)を見る間は lock を取る。頼み(ask)は lock を放してから。
//
// 安全: 差出人は名前だけでなくアドレスも必ず見せる。リンクは行き先のサーバーを見せて、確かめてから開く。
const std = @import("std");
const builtin = @import("builtin");
const lib = @import("ame_lib");
const cl = @import("client.zig");
const store = @import("store.zig");
const send = @import("send.zig");
const canvas = @import("canvas.zig");
const ed = @import("edit.zig");
const win = switch (builtin.os.tag) {
    .linux, .freebsd => @import("../platform/fumi_wayland.zig"),
    else => @compileError("この OS の窓は、まだありません(src/platform/fumi_wayland.zig に当たるもの)"),
};
const time = @cImport(@cInclude("time.h"));

const A = std.mem.Allocator;
const Rect = canvas.Rect;
const Edit = ed.Edit;
const Msg = cl.Msg;
const mem = std.mem;

const BG = 0x0d1422;
const SIDE = 0x0a101c;
const CARD = 0x16203a;
const LINE = 0x22304d;
const TEXT = 0xe8eef9;
const SUB = 0x9aabc8;
const ACC = 0x7ab8ff;
const WARN = 0xffb35c;
const BAD = 0xff8fa3;
/// アカウントの色(まとめた一覧で見分ける)
const COLORS = [_]u32{ 0x7ab8ff, 0x5ee6a0, 0xffb35c, 0xe58cff, 0xff8fa3, 0xf2d95c };

const ROW_H = 66;
const BAR = 52; // 本文の下のボタンの帯
const LH = 22; // 本文の行の高さ
const FS = 14; // 本文の字

/// 箱。raw は names に置いた文字(ずっと消えない)
const Place = struct { acct: usize, raw: []const u8 };
const Ref = struct {
    acct: usize,
    raw: []const u8,
    uid: u32,
    fn eq(a: Ref, b: ?Ref) bool {
        return if (b) |x| a.acct == x.acct and a.uid == x.uid and mem.eql(u8, a.raw, x.raw) else false;
    }
};
const Focus = enum { list, search, body, to, cc, bcc, subject, text };
const Act = union(enum) {
    all,
    box: Place,
    msg: Ref,
    more,
    focus: Focus,
    write,
    reply: bool, // true = 全員に
    forward,
    archive,
    trash,
    unread,
    star,
    save: usize,
    link: usize,
    link_open,
    link_copy,
    link_no,
    from,
    attach,
    detach: usize,
    send,
    drop,
    drop_yes,
    drop_no,
    refresh,
    clear_search,
    clear_open,
    nothing,
};
const Hit = struct { r: Rect, act: Act };
/// 文字の欄を描いた所(押した位置からカーソルを決める)
const Geo = struct { r: Rect, x: f32, y: f32, lh: f32, size: f32, lines: []const canvas.Line, s: []const u8 };

const Compose = struct {
    acct: usize,
    to: Edit,
    cc: Edit,
    bcc: Edit,
    subject: Edit,
    text: Edit,
    irt: []const u8 = "",
    refs: []const u8 = "",
    box: []const u8 = "",
    answers: u32 = 0,
    /// 付けるもの(名前と場所は gpa)。fwd = 添付ごと転送するメール
    files: std.ArrayListUnmanaged(send.File) = .{},
    fwd: u32 = 0,
    /// 何通目か(ファイルを選んでいる間に、別のメールを書き始めていないか)
    serial: u32 = 0,
    /// 手を加えたか(加えていなければ、確かめずに閉じる)
    touched: bool = false,
    sending: bool = false,
    note: []const u8 = "",
};

var gpa: A = undefined;
var hub: *store.Hub = undefined;
var font: canvas.Font = undefined;
/// 描く間だけ使う置き場(次に描くまで残る)
var scratch: std.heap.ArenaAllocator = undefined;
var names: std.StringHashMap(void) = undefined;
var hits: std.ArrayList(Hit) = undefined;
var geos = std.EnumArray(Focus, ?Geo).initFill(null);

var place: ?Place = null; // null = すべての受信箱
var rows: []Ref = &.{};
var cur: ?Ref = null; // 一覧で選んでいる
var open: ?Ref = null;
var list_y: f32 = 0;
var side_y: f32 = 0;
var body_y: f32 = 0;
var show_cur = false; // 選んだ行が見える所まで動かす
var search: Edit = undefined;
var searching = false;
var focus: Focus = .list;
var compose: ?Compose = null;
var serial: u32 = 0;
/// ファイルを選ぶ画面。選び終わると got に入る(hub.lock で守る)
var picking = false;
var got: ?struct { ar: std.heap.ArenaAllocator, serial: u32, paths: []const []const u8 } = null;
var asking_drop = false; // 書きかけを捨てるか聞いている
var quitting = false;
var link: ?usize = null;
var body_sel: [2]usize = .{ 0, 0 }; // 選び始めた所とカーソル
var mouse: [2]f32 = .{ -1, -1 };
var dragging: ?Focus = null;
var pre: std.ArrayList(u8) = undefined;
/// 本文の折り返しの覚え
var wrapped: struct { of: ?Ref = null, len: usize = 0, w: f32 = 0, lines: []canvas.Line = &.{} } = .{};
var wrapped_arena: std.heap.ArenaAllocator = undefined;
var panes: struct { side: Rect, list: Rect, body: Rect } = undefined;
var body_max: f32 = 0;
var list_max: f32 = 0;
var side_max: f32 = 0;

pub fn run(alloc: A, h: *store.Hub) !void {
    gpa = alloc;
    hub = h;
    font = try canvas.Font.init(gpa);
    scratch = std.heap.ArenaAllocator.init(gpa);
    wrapped_arena = std.heap.ArenaAllocator.init(gpa);
    names = std.StringHashMap(void).init(gpa);
    hits = std.ArrayList(Hit).init(gpa);
    pre = std.ArrayList(u8).init(gpa);
    search = Edit.init(gpa, false);
    h.waker = win.wake;
    try h.start();
    win.run(gpa, "ame-fumi", &font, .{ .event = event, .draw = draw, .next = next }) catch |e| if (e == error.NoDisplay) {
        std.io.getStdErr().writeAll("ame-fumi: 画面(Wayland)につながりません\n") catch {};
        std.process.exit(1);
    } else return e;
    // 済ませていない頼み(読んだ印など)を少しだけ待つ。送信中は event(.close) が閉じさせない
    const until = win.nowMs() + 1500;
    while (win.nowMs() < until) {
        h.lock.lock();
        const left = for (h.accts) |s| {
            if (s.jobs.items.len > 0 or (s.busy and s.online)) break true;
        } else false;
        h.lock.unlock();
        if (!left) break;
        std.time.sleep(30 * std.time.ns_per_ms);
    }
    std.process.exit(0);
}

/// ずっと消えない所に置いた同じ文字
fn name(s: []const u8) []const u8 {
    if (names.getKey(s)) |k| return k;
    const k = gpa.dupe(u8, s) catch return "";
    names.put(k, {}) catch {};
    return k;
}

const NOTE_MS = 6000;
fn next() ?i64 {
    hub.lock.lock();
    defer hub.lock.unlock();
    return if (hub.note_len > 0) hub.note_at + NOTE_MS else null;
}

// ---------------- 棚を見る(lock を取って呼ぶ) ----------------

fn boxOf(p: Place) ?*store.Box {
    return if (p.acct < hub.accts.len) hub.accts[p.acct].box(p.raw) else null;
}
/// 一覧と、探した結果の両方にあることがある
fn each(r: Ref) [2]?*Msg {
    var out = [2]?*Msg{ null, null };
    const s = hub.accts[r.acct];
    if (s.box(r.raw)) |b| for (@constCast(b.msgs)) |*m| if (m.uid == r.uid) {
        out[0] = m;
    };
    if (s.found) |f| if (mem.eql(u8, f.box, r.raw)) for (@constCast(f.msgs)) |*m| if (m.uid == r.uid) {
        out[1] = m;
    };
    return out;
}
fn msgOf(r: Ref) ?*Msg {
    const e = each(r);
    return e[0] orelse e[1];
}
fn doc() ?lib.mail.Doc {
    const o = hub.open orelse return null;
    const r = open orelse return null;
    return if (o.acct == r.acct and o.uid == r.uid and mem.eql(u8, o.box, r.raw)) o.doc else null;
}

fn collect(a: A) []Ref {
    var out = std.ArrayList(struct { Ref, Msg }).init(a);
    for (hub.accts, 0..) |s, i| {
        if (place) |p| if (p.acct != i) continue;
        const b = (if (place) |p| s.box(p.raw) else s.byRole(.inbox)) orelse continue;
        const msgs = if (!searching) b.msgs else if (s.found) |f| (if (mem.eql(u8, f.box, b.raw) and mem.eql(u8, f.words, search.text())) f.msgs else continue) else continue;
        const raw = name(b.raw);
        for (msgs) |m| out.append(.{ .{ .acct = i, .raw = raw, .uid = m.uid }, m }) catch break;
    }
    mem.sort(@TypeOf(out.items[0]), out.items, {}, struct {
        fn lt(_: void, x: @TypeOf(out.items[0]), y: @TypeOf(out.items[0])) bool {
            return cl.newer({}, x[1], y[1]);
        }
    }.lt);
    const r = a.alloc(Ref, out.items.len) catch return &.{};
    for (out.items, r) |x, *y| y.* = x[0];
    return r;
}

// ---------------- 起きたこと ----------------

fn event(ev: win.Event) void {
    switch (ev) {
        .key => |k| key(k.k, k.ch, k.ctrl, k.shift),
        .text => |s| {
            pre.clearRetainingCapacity();
            insert(s);
        },
        .preedit => |s| {
            if (pre.items.len == 0 and s.len == 0) return;
            pre.clearRetainingCapacity();
            pre.appendSlice(s) catch {};
            if (editOf(focus)) |e| e.follow = true;
        },
        .motion => |p| {
            const was = hitAt(mouse);
            mouse = p;
            if (dragging) |f| {
                dragTo(f, p);
                return win.redraw();
            }
            win.setCursor(if (hitAt(p)) |i| switch (hits.items[i].act) {
                .focus => .text,
                .nothing => .arrow,
                else => .hand,
            } else .arrow);
            // 指している所が変わったときだけ描き直す
            if (was == hitAt(p)) return;
        },
        .leave => mouse = .{ -1, -1 },
        .press => |p| {
            mouse = p;
            if (hitAt(p)) |i| act(hits.items[i].act, p);
        },
        .release => dragging = null,
        .scroll => |d| scroll(d),
        .close => tryQuit(),
        .wake => wake(),
    }
    win.redraw();
}

fn hitAt(p: [2]f32) ?usize {
    var i = hits.items.len;
    while (i > 0) {
        i -= 1;
        if (hits.items[i].r.has(p[0], p[1])) return i;
    }
    return null;
}

fn wake() void {
    hub.lock.lock();
    defer hub.lock.unlock();
    if (hub.note_len > 0 and win.nowMs() >= hub.note_at + NOTE_MS) hub.note_len = 0;
    if (got) |*g| {
        if (compose) |*x| if (x.serial == g.serial and !x.sending) for (g.paths) |p| addFile(x, p);
        g.ar.deinit();
        got = null;
        picking = false;
    }
    if (compose) |*x| if (x.sending) switch (hub.sent) {
        .none => {},
        .ok => closeCompose(),
        .failed => {
            x.sending = false;
            // 知らせは数秒で消えるので、わけは書く欄に残す
            x.note = gpa.dupe(u8, hub.note[0..hub.note_len]) catch "送れませんでした";
            hub.note_len = 0;
            hub.sent = .none;
            quitting = false;
        },
    };
}

fn tryQuit() void {
    if (compose) |*x| {
        if (x.sending) {
            x.note = "送っています。終わるまで閉じません";
            return;
        }
        if (x.touched) {
            quitting = true;
            asking_drop = true;
            return;
        }
    }
    win.quit();
}

fn scroll(d: f32) void {
    if (panes.side.has(mouse[0], mouse[1])) {
        side_y = std.math.clamp(side_y + d, 0, side_max);
    } else if (panes.list.has(mouse[0], mouse[1])) {
        list_y = std.math.clamp(list_y + d, 0, list_max);
    } else if (compose) |*x| {
        x.text.scroll = @max(0, x.text.scroll + d); // 下の端は描くときに
    } else body_y = std.math.clamp(body_y + d, 0, body_max);
}

fn editOf(f: Focus) ?*Edit {
    if (f == .search) return &search;
    const x = &(compose orelse return null);
    return switch (f) {
        .to => &x.to,
        .cc => &x.cc,
        .bcc => &x.bcc,
        .subject => &x.subject,
        .text => &x.text,
        else => null,
    };
}

fn insert(s: []const u8) void {
    const e = editOf(focus) orelse return;
    if (locked()) return;
    e.insert(s);
    changed();
}
/// 送っている間は書き換えない
fn locked() bool {
    return focus != .search and compose != null and compose.?.sending;
}
fn changed() void {
    if (focus != .search) if (compose) |*x| {
        x.touched = true;
        x.note = "";
    };
}

fn posAt(g: Geo, p: [2]f32) usize {
    if (g.lines.len == 0) return 0;
    const n: usize = @intFromFloat(std.math.clamp(@floor((p[1] - g.y) / g.lh), 0, @as(f32, @floatFromInt(g.lines.len - 1))));
    const l = g.lines[n];
    return l.from + canvas.indexAt(&font, g.s[l.from..l.to], g.size, false, p[0] - g.x, true);
}

fn dragTo(f: Focus, p: [2]f32) void {
    const g = geos.get(f) orelse return;
    const at = posAt(g, p);
    if (editOf(f)) |e| e.move(@min(at, e.buf.items.len), true) else if (f == .body) body_sel[1] = at;
}

fn key(k: win.Key, ch: u21, ctrl: bool, shift: bool) void {
    if (asking_drop) return switch (k) {
        .esc => act(.drop_no, null),
        else => {},
    };
    if (link != null) {
        if (k == .esc) link = null;
        return; // Enter では開かない(確かめずに押してしまわないように)
    }
    if (ctrl and k == .char) switch (ch) {
        'q' => return tryQuit(),
        'n' => return act(.write, null),
        'r' => return act(.refresh, null),
        'f' => return act(.{ .focus = .search }, null),
        else => {},
    };
    if (editOf(focus)) |e| return typing(e, k, ch, ctrl, shift);
    if (ctrl) {
        if (k == .char and (ch == 'c' or ch == 'a') and focus == .body or focus == .list) {
            hub.lock.lock();
            defer hub.lock.unlock();
            const d = doc() orelse return;
            if (ch == 'a') body_sel = .{ 0, d.text.len } else if (ch == 'c') {
                const r = bodyRange(d.text.len);
                if (r[1] > r[0]) win.copy(d.text[r[0]..r[1]]);
            }
        }
        return;
    }
    const page = panes.body.h * 0.8;
    switch (k) {
        .up => step(-1),
        .down => step(1),
        .enter => if (cur) |r| openMsg(r),
        .pgdn => body_y = std.math.clamp(body_y + page, 0, body_max),
        .pgup => body_y = std.math.clamp(body_y - page, 0, body_max),
        .home => body_y = 0,
        .end => body_y = body_max,
        .del => act(.trash, null),
        .esc => if (open != null) closeMsg() else if (searching) act(.clear_search, null),
        .char => switch (ch) {
            'j' => step(1),
            'k' => step(-1),
            ' ' => body_y = std.math.clamp(body_y + page, 0, body_max),
            '/' => act(.{ .focus = .search }, null),
            'c' => act(.write, null),
            'r' => act(.{ .reply = false }, null),
            'a' => act(.{ .reply = true }, null),
            'f' => act(.forward, null),
            'e' => act(.archive, null),
            'u' => act(.unread, null),
            's' => act(.star, null),
            else => {},
        },
        else => {},
    }
}

fn typing(e: *Edit, k: win.Key, ch: u21, ctrl: bool, shift: bool) void {
    // 変換している間のキーは、入力メソッドのもの
    if (pre.items.len > 0) return;
    const len = e.buf.items.len;
    if (ctrl) switch (k) {
        .enter => if (compose != null and focus != .search) return act(.send, null),
        .home => return e.move(0, shift),
        .end => return e.move(len, shift),
        .char => switch (ch) {
            'a' => return e.all(),
            'c' => if (e.at != e.anchor) win.copy(e.selected()),
            'x' => if (e.at != e.anchor and !locked()) {
                win.copy(e.selected());
                e.insert("");
                changed();
            },
            'v' => if (win.paste()) |s| {
                defer gpa.free(s);
                insert(s);
            },
            'z', 'y' => if (!locked() and e.step(ch == 'z' and !shift)) changed(),
            else => {},
        },
        else => {},
    };
    if (ctrl) return;
    switch (k) {
        .char => {
            var b: [4]u8 = undefined;
            insert(b[0 .. std.unicode.utf8Encode(ch, &b) catch return]);
        },
        .enter => if (e.multi) insert("\n") else if (focus == .search) startSearch() else act(.{ .focus = @enumFromInt(@intFromEnum(focus) + 1) }, null),
        .back, .del => if (!locked()) {
            e.erase(k == .del);
            changed();
        },
        .left => e.move(if (e.at != e.anchor and !shift) e.range()[0] else e.before(e.at), shift),
        .right => e.move(if (e.at != e.anchor and !shift) e.range()[1] else e.after(e.at), shift),
        .up, .down, .home, .end, .pgup, .pgdn => {
            const g = geos.get(focus) orelse return;
            if (g.lines.len == 0) return;
            const n = ed.lineOf(g.lines, e.at);
            const l = g.lines[n];
            if (k == .home) return e.move(@min(l.from, len), shift);
            if (k == .end) return e.move(@min(lineEnd(g, n), len), shift);
            const by: usize = if (k == .up or k == .down) 1 else 15;
            const up = k == .up or k == .pgup;
            if (up and n == 0) return e.move(0, shift);
            if (!up and n + 1 == g.lines.len) return e.move(len, shift);
            const m = g.lines[if (up) n -| by else @min(n + by, g.lines.len - 1)];
            const x = canvas.measure(&font, g.s[l.from..@min(e.at, g.s.len)], g.size, false);
            e.move(@min(len, m.from + canvas.indexAt(&font, g.s[m.from..m.to], g.size, false, x, true)), shift);
        },
        .tab => if (compose != null and focus != .search) {
            const order = [_]Focus{ .to, .cc, .bcc, .subject, .text };
            const i = mem.indexOfScalar(Focus, &order, focus) orelse 0;
            setFocus(order[(i + @as(usize, if (shift) 4 else 1)) % 5]);
        } else setFocus(.list),
        .esc => if (focus == .search) act(.clear_search, null) else act(.drop, null),
    }
}
/// 折り返した行の終わりは次の行の頭と同じ位置なので、1 字手前にする
fn lineEnd(g: Geo, n: usize) usize {
    const l = g.lines[n];
    if (n + 1 >= g.lines.len or g.lines[n + 1].from > l.to or l.to == l.from) return l.to;
    var i: usize = l.to - 1;
    while (i > l.from and g.s[i] & 0xC0 == 0x80) i -= 1;
    return i;
}

fn setFocus(f: Focus) void {
    pre.clearRetainingCapacity();
    focus = f;
    if (editOf(f)) |e| e.follow = true;
}

fn step(d: i32) void {
    if (rows.len == 0) return;
    const i = for (rows, 0..) |r, i| {
        if (r.eq(cur)) break i;
    } else {
        cur = rows[0];
        show_cur = true;
        return openMsg(rows[0]);
    };
    const n = std.math.clamp(@as(i64, @intCast(i)) + d, 0, @as(i64, @intCast(rows.len - 1)));
    show_cur = true;
    // 書いている間は、一覧だけを動かす
    if (compose == null) openMsg(rows[@intCast(n)]) else cur = rows[@intCast(n)];
}

// ---------------- する ----------------

fn openMsg(r: Ref) void {
    if (compose != null) {
        compose.?.note = "書きかけがあります。先に送るか、やめるを押してください";
        return;
    }
    cur = r;
    if (r.eq(open)) return;
    open = r;
    body_y = 0;
    body_sel = .{ 0, 0 };
    link = null;
    setFocus(.list);
    hub.lock.lock();
    hub.setOpen(r.acct, r.raw, r.uid);
    const fresh = mark(r, true);
    hub.lock.unlock();
    hub.ask(r.acct, .{ .open = .{ .box = r.raw, .uid = r.uid } });
    if (fresh) hub.ask(r.acct, .{ .seen = .{ .box = r.raw, .uid = r.uid, .on = true } });
}
fn closeMsg() void {
    open = null;
    link = null;
    hub.lock.lock();
    defer hub.lock.unlock();
    hub.open = null;
}
/// 読んだ・読んでいないの印を画面の側で先に付ける(lock を取って呼ぶ)。変わったら true
fn mark(r: Ref, on: bool) bool {
    var did = false;
    for (each(r)) |x| if (x) |m| if (m.seen != on) {
        m.seen = on;
        did = true;
    };
    if (did) if (boxOf(.{ .acct = r.acct, .raw = r.raw })) |b| {
        b.unseen = if (on) b.unseen -| 1 else b.unseen + 1;
    };
    return did;
}

/// 動かす。次に選ぶ行だけ決め、開きはしない(開くと読んだことになるので)
fn moveTo(role: lib.imap.Role) void {
    const r = open orelse cur orelse return;
    if (compose != null) return;
    hub.lock.lock();
    const s = hub.accts[r.acct];
    const to = s.byRole(role);
    const b = s.box(r.raw);
    if (to == null or b == null or b.?.role == role) {
        hub.lock.unlock();
        return;
    }
    if (msgOf(r)) |m| if (!m.seen) {
        b.?.unseen -|= 1;
    };
    b.?.msgs = without(b.?.msgs, r.uid);
    if (s.found) |*f| if (mem.eql(u8, f.box, r.raw)) {
        f.msgs = without(f.msgs, r.uid);
    };
    hub.lock.unlock();
    for (rows, 0..) |x, i| if (x.eq(r)) {
        cur = if (i + 1 < rows.len) rows[i + 1] else if (i > 0) rows[i - 1] else null;
    };
    closeMsg();
    hub.ask(r.acct, .{ .move = .{ .box = r.raw, .uid = r.uid, .to = role } });
}
/// 並びから 1 つ外す(同じ場所の中で詰める)
fn without(ms: []const Msg, uid: u32) []const Msg {
    const m = @constCast(ms);
    for (m, 0..) |x, i| if (x.uid == uid) {
        mem.copyForwards(Msg, m[i .. m.len - 1], m[i + 1 ..]);
        return m[0 .. m.len - 1];
    };
    return ms;
}

fn go(p: ?Place) void {
    place = p;
    cur = null;
    list_y = 0;
    searching = false;
    search.set("");
    if (compose == null) closeMsg();
    setFocus(.list);
    if (p) |x| hub.ask(x.acct, .{ .sync = .{ .box = x.raw } });
}

fn startSearch() void {
    if (mem.trim(u8, search.text(), " ").len == 0) return act(.clear_search, null);
    searching = true;
    list_y = 0;
    setFocus(.list);
    for (targets(scratch.allocator())) |t| hub.ask(t.acct, .{ .search = .{ .box = t.raw, .words = gpa.dupe(u8, search.text()) catch return } });
}
/// 今見ている箱(まとめた一覧なら、全部の受信箱)
fn targets(a: A) []Place {
    if (place) |p| return a.dupe(Place, &.{p}) catch &.{};
    var out = std.ArrayList(Place).init(a);
    hub.lock.lock();
    defer hub.lock.unlock();
    for (hub.accts, 0..) |s, i| if (s.byRole(.inbox)) |b| out.append(.{ .acct = i, .raw = name(b.raw) }) catch {};
    return out.items;
}

fn act(x: Act, p: ?[2]f32) void {
    switch (x) {
        .nothing => {},
        .clear_open => closeMsg(),
        .all => go(null),
        .box => |b| go(b),
        .msg => |r| openMsg(r),
        .more => for (targets(scratch.allocator())) |t| hub.ask(t.acct, .{ .sync = .{ .box = t.raw, .more = true } }),
        .refresh => for (targets(scratch.allocator())) |t| hub.ask(t.acct, .{ .sync = .{ .box = t.raw } }),
        .focus => |f| {
            if (f != focus) setFocus(f);
            const at = if (p) |q| posAt(geos.get(f) orelse return, q) else return;
            if (editOf(f)) |e| e.move(@min(at, e.buf.items.len), false) else if (f == .body) body_sel = .{ at, at };
            dragging = f;
        },
        .clear_search => {
            searching = false;
            search.set("");
            list_y = 0;
            setFocus(.list);
        },
        .write => if (compose == null) {
            startCompose(if (place) |b| b.acct else if (open) |r| r.acct else 0);
            setFocus(.to);
        },
        .reply => |to_all| answer(if (to_all) .all else .one),
        .forward => answer(.forward),
        .archive => moveTo(.archive),
        .trash => moveTo(.trash),
        .unread => if (open orelse cur) |r| {
            hub.lock.lock();
            const did = mark(r, false);
            hub.lock.unlock();
            closeMsg();
            if (did) hub.ask(r.acct, .{ .seen = .{ .box = r.raw, .uid = r.uid, .on = false } });
        },
        .star => if (open orelse cur) |r| {
            hub.lock.lock();
            const on = if (msgOf(r)) |m| !m.star else true;
            for (each(r)) |m| if (m) |y| {
                y.star = on;
            };
            hub.lock.unlock();
            hub.ask(r.acct, .{ .star = .{ .box = r.raw, .uid = r.uid, .on = on } });
        },
        .save => |i| if (open) |r| {
            hub.say(.quit, "添付を取っています…");
            hub.ask(r.acct, .{ .save = .{ .box = r.raw, .uid = r.uid, .part = i } });
        },
        .link => |i| {
            setFocus(.body);
            link = i;
        },
        .link_no => link = null,
        .link_open, .link_copy => {
            defer link = null;
            const a = scratch.allocator();
            const url = blk: {
                hub.lock.lock();
                defer hub.lock.unlock();
                const d = doc() orelse return;
                break :blk a.dupe(u8, d.links[link orelse return].url) catch return;
            };
            if (x == .link_copy) return win.copy(url);
            if (!lib.mail.openable(url)) return;
            if (std.ascii.startsWithIgnoreCase(url, "mailto:")) {
                if (compose != null) return;
                startCompose(open.?.acct);
                compose.?.to.insert(lib.mail.host(url));
                return setFocus(.subject);
            }
            openUrl(url);
        },
        .from => if (compose) |*y| if (canSwitch(y)) {
            y.acct = (y.acct + 1) % hub.accts.len;
        },
        .attach => pickFiles(),
        .detach => |i| if (compose) |*y| if (!y.sending and i < y.files.items.len) {
            freeFile(y.files.orderedRemove(i));
            y.touched = true;
            y.note = "";
        },
        .send => sendNow(),
        .drop => if (compose) |*y| {
            if (y.sending) return;
            if (y.touched) asking_drop = true else closeCompose();
        },
        .drop_yes => {
            closeCompose();
            if (quitting) win.quit();
        },
        .drop_no => {
            asking_drop = false;
            quitting = false;
        },
    }
}

fn openUrl(url: []const u8) void {
    const u = gpa.dupe(u8, url) catch return;
    const t = std.Thread.spawn(.{ .stack_size = 256 << 10 }, struct {
        fn f(s: []const u8) void {
            defer gpa.free(s);
            // シェルを通さない。url は openable で確かめてある
            var ch = std.process.Child.init(&.{ "xdg-open", s }, gpa);
            ch.stdin_behavior = .Ignore;
            ch.stdout_behavior = .Ignore;
            ch.stderr_behavior = .Ignore;
            _ = ch.spawnAndWait() catch hub.say(.quit, "xdg-open がありません");
        }
    }.f, .{u}) catch return;
    t.detach();
}

// ---------------- 書く ----------------

fn startCompose(acct: usize) void {
    if (hub.accts.len == 0) return;
    serial += 1;
    compose = .{ .serial = serial, .acct = acct, .to = Edit.init(gpa, false), .cc = Edit.init(gpa, false), .bcc = Edit.init(gpa, false), .subject = Edit.init(gpa, false), .text = Edit.init(gpa, true) };
    asking_drop = false;
    link = null;
}
fn closeCompose() void {
    if (compose) |*x| {
        for ([_]*Edit{ &x.to, &x.cc, &x.bcc, &x.subject, &x.text }) |e| e.deinit();
        for (x.files.items) |f| freeFile(f);
        x.files.deinit(gpa);
        gpa.free(x.irt);
        gpa.free(x.refs);
    }
    compose = null;
    asking_drop = false;
    for ([_]Focus{ .to, .cc, .bcc, .subject, .text }) |f| geos.set(f, null);
    setFocus(.list);
}

fn answer(how: enum { one, all, forward }) void {
    const r = open orelse return;
    if (compose != null) return;
    const a = scratch.allocator();
    hub.lock.lock();
    defer hub.lock.unlock();
    const d = doc() orelse return; // 本文が来てから
    const m = msgOf(r) orelse return;
    startCompose(r.acct);
    const x = &compose.?;
    const me = hub.accts[r.acct].acc.user;
    const who = person(m.*);
    if (how == .forward) {
        x.subject.insert(prefixed(a, "Fwd: ", m.subject));
        x.text.set(std.fmt.allocPrint(a, "\n\n---------- 転送 ----------\n差出人: {s} <{s}>\n日時: {s}\n件名: {s}\n\n{s}", .{ who.name, who.addr, when(a, m.date, true), m.subject, d.text }) catch return);
        for (m.parts, 0..) |p, i| if (!p.body) {
            const nm = gpa.dupe(u8, if (p.name.len > 0) store.clip(p.name, 120) else "file") catch continue;
            x.files.append(gpa, .{ .name = nm, .part = i, .size = realSize(p) }) catch {
                gpa.free(nm);
                continue;
            };
            x.fwd = r.uid;
            x.box = r.raw;
        };
        return setFocus(.to);
    }
    const to = if (m.reply.len > 0) m.reply else m.from;
    x.to.insert(people(a, to, "", &.{}));
    if (how == .all) x.cc.insert(people(a, mem.concat(a, lib.imap.Addr, &.{ m.to, m.cc }) catch &.{}, me, to));
    x.subject.insert(prefixed(a, "Re: ", m.subject));
    var q = std.ArrayList(u8).init(a);
    q.writer().print("\n\n{s} {s}:\n", .{ when(a, m.date, true), if (who.name.len > 0) who.name else who.addr }) catch return;
    var it = mem.splitScalar(u8, d.text, '\n');
    while (it.next()) |l| q.writer().print("> {s}\n", .{l}) catch return;
    x.text.set(q.items);
    x.irt = gpa.dupe(u8, clean(m.id)) catch "";
    x.refs = gpa.dupe(u8, clean(m.irt)) catch "";
    x.box = r.raw;
    x.answers = r.uid;
    setFocus(.text);
}
/// 受け取った・転送するアカウントのまま送るとき、差出人は変えられない
fn canSwitch(x: *const Compose) bool {
    return hub.accts.len > 1 and x.answers == 0 and x.fwd == 0 and !x.sending;
}

fn pickFiles() void {
    const x = &(compose orelse return);
    if (x.sending or picking) return;
    const t = std.Thread.spawn(.{ .stack_size = 512 << 10 }, struct {
        fn f(n: u32) void {
            var ar = std.heap.ArenaAllocator.init(gpa);
            const l: []const []const u8 = win.pickFiles(ar.allocator()) catch blk: {
                hub.say(.quit, "ファイルを選ぶ画面を出せません(xdg-desktop-portal と -gtk を入れてください)");
                break :blk &.{};
            };
            hub.lock.lock();
            defer hub.lock.unlock();
            got = .{ .ar = ar, .serial = n, .paths = l };
            hub.wake();
        }
    }.f, .{x.serial}) catch return;
    t.detach();
    picking = true;
}
fn addFile(x: *Compose, path: []const u8) void {
    for (x.files.items) |f| if (mem.eql(u8, f.path, path)) return;
    const base = store.clip(std.fs.path.basename(path), 200);
    const st = std.fs.cwd().statFile(path) catch {
        x.note = std.fmt.allocPrint(gpa, "{s} を読めません", .{base}) catch "読めません";
        return;
    };
    if (st.kind != .file) {
        x.note = "付けられるのはファイルだけです(フォルダは zip などにまとめてください)";
        return;
    }
    var all = st.size;
    for (x.files.items) |f| all += f.size;
    if (all > send.MAX_FILES or x.files.items.len >= 20) {
        x.note = std.fmt.allocPrint(gpa, "{s} は付けられません(合わせて 18MB・20 個まで)", .{base}) catch "大きすぎます";
        return;
    }
    const p = gpa.dupe(u8, path) catch return;
    const n = gpa.dupe(u8, base) catch return gpa.free(p);
    const f = send.File{ .name = n, .path = p, .size = st.size };
    x.files.append(gpa, f) catch return freeFile(f);
    x.touched = true;
    x.note = "";
}
fn freeFile(f: send.File) void {
    gpa.free(f.name);
    gpa.free(f.path);
}

/// つながりの印に変な字があれば、付けずに送る
fn clean(s: []const u8) []const u8 {
    for (s) |ch| if (ch < 0x20 or ch >= 0x7f) return "";
    return s;
}
fn prefixed(a: A, head: []const u8, s: []const u8) []const u8 {
    return if (std.ascii.startsWithIgnoreCase(s, head[0 .. head.len - 1])) s else std.fmt.allocPrint(a, "{s}{s}", .{ head, s }) catch s;
}
fn people(a: A, list: []const lib.imap.Addr, me: []const u8, skip: []const lib.imap.Addr) []const u8 {
    var o = std.ArrayList(u8).init(a);
    next_one: for (list, 0..) |x, i| {
        if (!send.valid(x.addr) or std.ascii.eqlIgnoreCase(x.addr, me)) continue;
        for (skip) |y| if (std.ascii.eqlIgnoreCase(x.addr, y.addr)) continue :next_one;
        for (list[0..i]) |y| if (std.ascii.eqlIgnoreCase(x.addr, y.addr)) continue :next_one;
        if (o.items.len > 0) o.appendSlice(", ") catch {};
        // 宛先の区切りに見える字の入った名前は、付けない
        if (x.name.len > 0 and mem.indexOfAny(u8, x.name, ",;<>\"\n") == null and mem.indexOf(u8, x.name, "、") == null) o.writer().print("{s} <{s}>", .{ x.name, x.addr }) catch {} else o.appendSlice(x.addr) catch {};
    }
    return o.items;
}

fn sendNow() void {
    const x = &(compose orelse return);
    if (x.sending or pre.items.len > 0) return;
    const a = scratch.allocator();
    var n: usize = 0;
    for ([_]struct { *Edit, Focus, []const u8 }{ .{ &x.to, .to, "宛先" }, .{ &x.cc, .cc, "Cc" }, .{ &x.bcc, .bcc, "Bcc" } }) |f| {
        const l = send.addresses(a, f[0].text()) catch {
            x.note = std.fmt.allocPrint(gpa, "{s}の形が変です(名前 <a@example.org>、複数は , で区切ります)", .{f[2]}) catch "宛先の形が変です";
            return setFocus(f[1]);
        };
        n += l.len;
    }
    if (n == 0) {
        x.note = "宛先を入れてください";
        return setFocus(.to);
    }
    if (mem.trim(u8, x.subject.text(), " ").len == 0 and !mem.eql(u8, x.note, NO_SUBJECT)) {
        x.note = NO_SUBJECT;
        return;
    }
    var d = send.Draft{ .to = x.to.text(), .cc = x.cc.text(), .bcc = x.bcc.text(), .subject = x.subject.text(), .text = x.text.text(), .irt = x.irt, .refs = x.refs, .box = x.box, .answers = x.answers, .fwd = if (forwards(x)) x.fwd else 0 };
    keep(&d, x.files.items) catch {
        x.note = "メモリが足りません";
        return;
    };
    hub.lock.lock();
    hub.sent = .none;
    hub.lock.unlock();
    x.sending = true;
    x.note = "";
    hub.ask(x.acct, .{ .send = d });
}
/// 頼みが済むまで消えないよう、1 つの置き場に写す(裏方が手放す)
fn keep(d: *send.Draft, files: []const send.File) !void {
    const ar = try gpa.create(std.heap.ArenaAllocator);
    errdefer gpa.destroy(ar);
    ar.* = std.heap.ArenaAllocator.init(gpa);
    errdefer ar.deinit();
    const a = ar.allocator();
    inline for (.{ "to", "cc", "bcc", "subject", "text", "irt", "refs" }) |n| @field(d, n) = try a.dupe(u8, @field(d, n));
    const l = try a.dupe(send.File, files);
    for (l) |*f| {
        f.name = try a.dupe(u8, f.name);
        f.path = try a.dupe(u8, f.path);
    }
    d.files = l;
    d.mem = ar;
}
fn forwards(x: *const Compose) bool {
    for (x.files.items) |f| if (f.path.len == 0) return true;
    return false;
}
const NO_SUBJECT = "件名がありません。このまま送るなら、もう一度「送る」を押してください";

// ---------------- 描く ----------------

fn draw(cv: *canvas.Canvas) void {
    _ = scratch.reset(.{ .retain_with_limit = 1 << 20 });
    hits.clearRetainingCapacity();
    geos = std.EnumArray(Focus, ?Geo).initFill(null);
    const W = @as(f32, @floatFromInt(cv.w)) / cv.scale;
    const H = @as(f32, @floatFromInt(cv.h)) / cv.scale;
    hub.lock.lock();
    defer hub.lock.unlock();

    // 狭い窓では、一覧と本文を同じ所に入れ替えて出す
    const narrow = W < 820;
    const sw: f32 = if (W < 1000) 168 else 212;
    const lw: f32 = if (narrow) W - sw else std.math.clamp(W * 0.32, 300, 420);
    const reading = open != null or compose != null;
    panes = .{ .side = .{ .x = 0, .y = 0, .w = sw, .h = H }, .list = .{ .x = sw, .y = 0, .w = if (narrow and reading) 0 else lw, .h = H }, .body = if (narrow) .{ .x = sw, .y = 0, .w = if (reading) lw else 0, .h = H } else .{ .x = sw + lw, .y = 0, .w = W - sw - lw, .h = H } };
    cv.fill(.{ .x = 0, .y = 0, .w = W, .h = H }, 0, BG, 1);
    win.setCaret(null);
    if (hub.accts.len == 0) return welcome(cv, W, H);
    drawSide(cv);
    rows = collect(scratch.allocator());
    if (panes.list.w > 0) drawList(cv);
    if (panes.body.w > 0) {
        cv.fill(.{ .x = panes.body.x, .y = 0, .w = 1, .h = H }, 0, LINE, 1);
        const old = cv.within(panes.body);
        defer cv.clip = old;
        if (compose != null) drawCompose(cv) else drawBody(cv);
    }
    if (hub.note_len > 0) {
        const s = hub.note[0..hub.note_len];
        const w = @min(W - 40, cv.width(s, 13, false) + 36);
        const r = Rect{ .x = (W - w) / 2, .y = H - BAR - 48, .w = w, .h = 38 };
        cv.fill(r, 12, 0x24345a, 1);
        _ = cv.textFit(r.x + 18, r.y, r.h, w - 34, s, 13, false, TEXT);
    }
}

fn welcome(cv: *canvas.Canvas, W: f32, H: f32) void {
    const lines = [_]struct { []const u8, f32, u32 }{
        .{ "メールをつなぐ", 22, TEXT },
        .{ "端末で次のどれかを実行し、そのあとこの窓を開き直してください", 14, SUB },
        .{ "ame-fumi login icloud", 15, ACC },
        .{ "ame-fumi login gmail", 15, ACC },
        .{ "ame-fumi login imap imap.example.org:993 smtp.example.org:465", 15, ACC },
        .{ "パスワードは鍵束(ame-keyring)に入れ、つないだサーバーにだけ送ります", 13, SUB },
    };
    var y = H / 2 - 110;
    for (lines) |l| {
        _ = cv.text(@max(16, (W - cv.width(l[0], l[1], false)) / 2), y, 34, l[0], l[1], false, l[2]);
        y += 36;
    }
}

fn hot(r: Rect) bool {
    return r.has(mouse[0], mouse[1]) and dragging == null;
}
fn hit(r: Rect, x: Act) void {
    hits.append(.{ .r = r, .act = x }) catch {};
}

/// ボタン。返り値は右の端
fn button(cv: *canvas.Canvas, x: f32, y: f32, s: []const u8, kind: enum { plain, main, bad }, x_act: Act) f32 {
    const r = Rect{ .x = x, .y = y, .w = cv.width(s, 13, false) + 24, .h = 32 };
    const h = hot(r);
    const col: u32 = switch (kind) {
        .plain => CARD,
        .main => ACC,
        .bad => 0x5a2a3a,
    };
    cv.fill(r, 9, if (h and kind == .plain) 0x22315a else col, if (h and kind != .plain) 0.85 else 1);
    _ = cv.text(x + 12, y, 32, s, 13, false, if (kind == .main) 0x0b1424 else TEXT);
    hit(r, x_act);
    return r.x + r.w;
}

fn roleName(b: *const store.Box) []const u8 {
    return switch (b.role) {
        .inbox => "受信箱",
        .sent => "送信済み",
        .drafts => "下書き",
        .archive => "アーカイブ",
        .junk => "迷惑メール",
        .trash => "ゴミ箱",
        .other => b.name,
    };
}

fn drawSide(cv: *canvas.Canvas) void {
    const P = panes.side;
    cv.fill(P, 0, SIDE, 1);
    const wr = Rect{ .x = 12, .y = 12, .w = P.w - 24, .h = 38 };
    cv.fill(wr, 10, ACC, if (hot(wr)) 0.85 else 1);
    _ = cv.text(wr.x + (wr.w - cv.width("新しいメール", 14, true)) / 2, wr.y, 38, "新しいメール", 14, true, 0x0b1424);
    const area = Rect{ .x = 0, .y = 60, .w = P.w, .h = P.h - 60 };
    const old = cv.within(area);
    defer cv.clip = old;
    side_y = @min(side_y, side_max);
    var y = area.y - side_y;
    var sum: u32 = 0;
    for (hub.accts) |s| if (s.byRole(.inbox)) |b| {
        sum += b.unseen;
    };
    if (hub.accts.len > 1) {
        sideRow(cv, y, "すべての受信箱", sum, place == null, ACC, .all);
        y += 40;
    }
    for (hub.accts, 0..) |s, i| {
        const col = COLORS[i % COLORS.len];
        cv.fill(.{ .x = 14, .y = y + 12, .w = 7, .h = 7 }, 3.5, if (s.online) col else 0x55627d, 1);
        _ = cv.textFit(28, y, 30, P.w - 40, s.acc.user, 12, false, SUB);
        y += 28;
        const joining = s.busy and !s.online;
        if (s.err.len > 0 or joining) {
            // 直し方まで読めるように折り返す
            const t = if (joining) "つないでいます…" else s.err;
            const ls = canvas.wrap(scratch.allocator(), cv.font, t, 11.5, false, P.w - 42) catch &.{};
            for (ls) |l| {
                _ = cv.text(28, y, 17, t[l.from..l.to], 11.5, false, if (joining) SUB else BAD);
                y += 17;
            }
            y += 5;
        }
        for (s.boxes) |*b| {
            const on = if (place) |p| p.acct == i and mem.eql(u8, p.raw, b.raw) else hub.accts.len == 1 and b.role == .inbox;
            sideRow(cv, y, roleName(b), if (b.role == .trash or b.role == .junk) 0 else b.unseen, on, col, .{ .box = .{ .acct = i, .raw = name(b.raw) } });
            y += 32;
        }
        y += 14;
    }
    side_max = @max(0, y + side_y - area.y - area.h);
    hits.insert(0, .{ .r = area, .act = .nothing }) catch {};
    hit(.{ .x = 0, .y = 0, .w = P.w, .h = 60 }, .nothing); // 流れて隠れた行を押さない
    hit(wr, .write);
}
fn sideRow(cv: *canvas.Canvas, y: f32, s: []const u8, n: u32, on: bool, col: u32, x: Act) void {
    const r = Rect{ .x = 8, .y = y, .w = panes.side.w - 16, .h = 30 };
    if (on) cv.fill(r, 8, 0x1c2a4c, 1) else if (hot(r)) cv.fill(r, 8, 0x131d35, 1);
    var room = r.w - 30;
    if (n > 0) {
        var b: [16]u8 = undefined;
        const t = std.fmt.bufPrint(&b, "{d}", .{n}) catch "";
        const w = cv.width(t, 12, true);
        _ = cv.text(r.x + r.w - 10 - w, y, 30, t, 12, true, col);
        room -= w + 6;
    }
    _ = cv.textFit(r.x + 20, y, 30, room, s, 13.5, n > 0 or on, if (on or n > 0) TEXT else SUB);
    hit(r, x);
}

fn drawList(cv: *canvas.Canvas) void {
    const P = panes.list;
    const old = cv.within(P);
    defer cv.clip = old;
    const area = Rect{ .x = P.x, .y = 60, .w = P.w, .h = P.h - 60 };
    const ow = boxOf(place orelse .{ .acct = 0, .raw = "" });
    var more = false;
    if (!searching) {
        if (ow) |b| more = b.msgs.len < b.exists else if (place == null) for (hub.accts) |s| if (s.byRole(.inbox)) |b| {
            more = more or b.msgs.len < b.exists;
        };
    }
    const total = @as(f32, @floatFromInt(rows.len)) * ROW_H + @as(f32, if (more) 52 else 0);
    list_max = @max(0, total - area.h);
    if (show_cur) if (cur) |c| for (rows, 0..) |r, i| if (r.eq(c)) {
        const t = @as(f32, @floatFromInt(i)) * ROW_H;
        list_y = std.math.clamp(list_y, t + ROW_H - area.h, @max(t, t + ROW_H - area.h));
    };
    show_cur = false;
    list_y = std.math.clamp(list_y, 0, list_max);
    hit(area, .nothing);
    if (rows.len == 0) {
        var busy = false;
        var asked = false;
        for (hub.accts, 0..) |s, i| if (place == null or place.?.acct == i) {
            busy = busy or s.busy or s.jobs.items.len > 0;
            asked = asked or s.found != null;
        };
        const s = if (busy) "取っています…" else if (searching) "見つかりません" else "メールはありません";
        _ = cv.text(P.x + (P.w - cv.width(s, 14, false)) / 2, area.y + 60, 30, s, 14, false, SUB);
    }
    const first: usize = @intFromFloat(@max(0, list_y / ROW_H));
    for (rows[@min(first, rows.len)..], 0..) |r, k| {
        const y = area.y + @as(f32, @floatFromInt(first + k)) * ROW_H - list_y;
        if (y > P.h) break;
        drawRow(cv, r, .{ .x = P.x, .y = y, .w = P.w, .h = ROW_H });
    }
    if (more) {
        const y = area.y + @as(f32, @floatFromInt(rows.len)) * ROW_H - list_y;
        if (y < P.h) _ = button(cv, P.x + P.w / 2 - 50, y + 10, "もっと前のもの", .plain, .more);
    }
    // 上の帯(流れてきた行を隠す)
    const top = Rect{ .x = P.x, .y = 0, .w = P.w, .h = 60 };
    cv.fill(top, 0, BG, 1);
    cv.fill(.{ .x = P.x, .y = 59, .w = P.w, .h = 1 }, 0, LINE, 1);
    hit(top, .nothing);
    const right = button(cv, P.x + P.w - 12 - cv.width("更新", 13, false) - 24, 14, "更新", .plain, .refresh);
    const sr = Rect{ .x = P.x + 12, .y = 12, .w = right - P.x - 12 - cv.width("更新", 13, false) - 24 - 8, .h = 36 };
    drawEdit(cv, .search, sr, "この箱から探す(Enter)", true);
    if (searching or search.text().len > 0) {
        const xr = Rect{ .x = sr.x + sr.w - 30, .y = sr.y + 4, .w = 26, .h = 28 };
        _ = cv.text(xr.x + 7, xr.y, 28, "×", 15, false, if (hot(xr)) TEXT else SUB);
        hit(xr, .clear_search);
    }
}

fn drawRow(cv: *canvas.Canvas, r: Ref, q: Rect) void {
    const m = msgOf(r) orelse return;
    const on = r.eq(open) or (open == null and r.eq(cur));
    if (on) cv.fill(q, 0, 0x1a274a, 1) else if (hot(q) and q.y + q.h > 60) cv.fill(q, 0, 0x121b31, 1);
    cv.fill(.{ .x = q.x + 14, .y = q.y + q.h - 1, .w = q.w - 14, .h = 1 }, 0, LINE, 0.6);
    const col = COLORS[r.acct % COLORS.len];
    if (hub.accts.len > 1 and place == null) cv.fill(.{ .x = q.x, .y = q.y + 10, .w = 3, .h = q.h - 20 }, 1.5, col, 0.9);
    if (!m.seen) cv.fill(.{ .x = q.x + 9, .y = q.y + 18, .w = 8, .h = 8 }, 4, col, 1);
    const x = q.x + 24;
    const d = when(scratch.allocator(), m.date, false);
    const dw = cv.width(d, 12, false);
    _ = cv.text(q.x + q.w - 12 - dw, q.y + 10, 22, d, 12, false, SUB);
    const sent = if (boxOf(.{ .acct = r.acct, .raw = r.raw })) |b| b.role == .sent or b.role == .drafts else false;
    const who = if (sent and m.to.len > 0) m.to[0] else person(m.*);
    const nm = if (who.name.len > 0) who.name else if (who.addr.len > 0) who.addr else "(差出人なし)";
    _ = cv.textFit(x, q.y + 10, 22, q.w - 24 - 12 - dw - 10, nm, 14, !m.seen, TEXT);
    var right = q.x + q.w - 12;
    if (m.star) {
        right -= 18;
        _ = cv.text(right, q.y + 34, 22, "★", 13, false, 0xf2d95c);
    }
    if (attachments(m.*) > 0) {
        right -= 34;
        _ = cv.text(right, q.y + 34, 22, "添付", 12, false, SUB);
    }
    _ = cv.textFit(x, q.y + 34, 22, right - x - 8, if (m.subject.len > 0) m.subject else "(件名なし)", 13, false, if (m.seen) SUB else TEXT);
    hit(q, .{ .msg = r });
}

fn attachments(m: Msg) usize {
    var n: usize = 0;
    for (m.parts) |p| n += @intFromBool(!p.body);
    return n;
}
/// base64 は元の 4/3 の大きさ
fn realSize(p: lib.imap.Part) u32 {
    return if (std.ascii.eqlIgnoreCase(p.enc, "base64")) p.size / 4 * 3 else p.size;
}
fn person(m: Msg) lib.imap.Addr {
    return if (m.from.len > 0) m.from[0] else .{ .name = "", .addr = "" };
}

fn bodyRange(len: usize) [2]usize {
    return .{ @min(len, @min(body_sel[0], body_sel[1])), @min(len, @max(body_sel[0], body_sel[1])) };
}

fn drawBody(cv: *canvas.Canvas) void {
    const P = panes.body;
    const r = open orelse {
        const s = "メールを選んでください";
        _ = cv.text(P.x + (P.w - cv.width(s, 14, false)) / 2, P.h / 2 - 20, 30, s, 14, false, 0x5d6d8c);
        return;
    };
    const m = msgOf(r) orelse {
        _ = cv.text(P.x + 24, 70, 30, "このメールは、動かされたか消されています", 14, false, SUB);
        return;
    };
    const a = scratch.allocator();
    const x = P.x + 24;
    const w = P.w - 48;
    // 件名・差出人は長さで高さが変わるので、先に数える
    const subj = if (m.subject.len > 0) m.subject else "(件名なし)";
    const sl = canvas.wrap(a, cv.font, subj, 19, true, w) catch return;
    var y: f32 = 44; // 上の端は、ame-shell の島が重なることがある
    for (sl[0..@min(3, sl.len)]) |l| {
        _ = cv.text(x, y, 28, subj[l.from..l.to], 19, true, TEXT);
        y += 28;
    }
    y += 4;
    const f = person(m.*);
    const d = when(a, m.date, true);
    const dw = cv.width(d, 12.5, false);
    // 名前は送った人が好きに書けるので、アドレスを必ず並べる
    const nx = cv.textFit(x, y, 24, (w - dw - 16) * 0.5, f.name, 14, true, TEXT);
    _ = cv.textFit(nx + @as(f32, if (f.name.len > 0) 10 else 0), y, 24, x + w - dw - 16 - nx - 10, f.addr, 13, false, ACC);
    _ = cv.text(x + w - dw, y, 24, d, 12.5, false, SUB);
    y += 24;
    const to = people(a, mem.concat(a, lib.imap.Addr, &.{ m.to, m.cc }) catch &.{}, "", &.{});
    if (to.len > 0) {
        _ = cv.textFit(x, y, 22, w, std.fmt.allocPrint(a, "宛先: {s}", .{to}) catch "", 12.5, false, SUB);
        y += 24;
    }
    // なりすましの手がかり: 名前にほかのアドレスが書いてある
    if (mem.indexOfScalar(u8, f.name, '@') != null and std.ascii.indexOfIgnoreCase(f.name, f.addr) == null) {
        _ = cv.textFit(x, y, 24, w, "注意: 差出人の名前に、本当のアドレスとは違うアドレスが書いてあります", 13, true, WARN);
        y += 26;
    }
    if (m.reply.len > 0 and f.addr.len > 0 and !std.ascii.eqlIgnoreCase(m.reply[0].addr, f.addr)) {
        _ = cv.textFit(x, y, 22, w, std.fmt.allocPrint(a, "返信の宛先: {s}", .{m.reply[0].addr}) catch "", 12.5, false, SUB);
        y += 24;
    }
    if (attachments(m.*) > 0) {
        y += 4;
        var ax = x;
        for (m.parts, 0..) |p, i| if (!p.body) {
            const nm = if (p.name.len > 0) store.clip(p.name, 60) else "名前のない添付";
            const s = std.fmt.allocPrint(a, "{s} {s}", .{ nm, bytes(a, realSize(p)) }) catch nm;
            const bw = cv.width(s, 13, false) + 24;
            if (ax > x and ax + bw > x + w) {
                ax = x;
                y += 38;
            }
            ax = button(cv, ax, y, s, .plain, .{ .save = i }) + 8;
        };
        y += 38;
    }
    y += 8;
    cv.fill(.{ .x = x, .y = y, .w = w, .h = 1 }, 0, LINE, 1);
    const area = Rect{ .x = P.x, .y = y + 1, .w = P.w, .h = P.h - y - 1 - BAR };
    toolbar(cv, r, m.*);

    const dc = doc() orelse {
        const s = if (hub.open != null and hub.open.?.err.len > 0) hub.open.?.err else "本文を取っています…";
        const ls = canvas.wrap(a, cv.font, s, 14, false, w) catch return;
        for (ls, 0..) |l, i| _ = cv.text(x, area.y + 20 + @as(f32, @floatFromInt(i)) * 24, 24, s[l.from..l.to], 14, false, SUB);
        return;
    };
    if (!r.eq(wrapped.of) or wrapped.len != dc.text.len or wrapped.w != w) {
        _ = wrapped_arena.reset(.{ .retain_with_limit = 1 << 20 });
        wrapped = .{ .of = r, .len = dc.text.len, .w = w, .lines = canvas.wrap(wrapped_arena.allocator(), cv.font, dc.text, FS, false, w) catch return };
    }
    const lines = wrapped.lines;
    body_max = @max(0, @as(f32, @floatFromInt(lines.len)) * LH + 40 - area.h);
    body_y = std.math.clamp(body_y, 0, body_max);
    const y0 = area.y + 16 - body_y;
    const old = cv.within(area);
    defer cv.clip = old;
    geos.set(.body, .{ .r = area, .x = x, .y = y0, .lh = LH, .size = FS, .lines = lines, .s = dc.text });
    hit(area, .{ .focus = .body });
    const first: usize = @min(lines.len, @as(usize, @intFromFloat(@max(0, (area.y - y0) / LH))));
    const sel = bodyRange(dc.text.len);
    var li: usize = 0;
    for (lines[first..], first..) |l, n| {
        const ly = y0 + @as(f32, @floatFromInt(n)) * LH;
        if (ly > area.y + area.h) break;
        select(cv, dc.text, l, sel, x, ly, LH, FS);
        const quote = l.to > l.from and dc.text[l.from] == '>';
        var at: usize = l.from;
        var px = x;
        // リンクの所だけ色と下線を付ける
        while (li < dc.links.len and dc.links[li].to <= l.from) li += 1;
        for (dc.links[li..], li..) |k, i| {
            if (k.from >= l.to) break;
            const s = @max(k.from, l.from);
            const e = @min(k.to, l.to);
            if (s < at or e <= s) continue;
            px = cv.text(px, ly, LH, dc.text[at..s], FS, false, if (quote) SUB else TEXT);
            const ex = cv.text(px, ly, LH, dc.text[s..e], FS, false, ACC);
            cv.fill(.{ .x = px, .y = ly + LH - 4, .w = ex - px, .h = 1 }, 0, ACC, 0.7);
            const top = @max(ly, area.y);
            const low = @min(ly + LH, area.y + area.h);
            if (low > top) hit(.{ .x = px, .y = top, .w = ex - px, .h = low - top }, .{ .link = i });
            px = ex;
            at = e;
        }
        _ = cv.text(px, ly, LH, dc.text[at..l.to], FS, false, if (quote) SUB else TEXT);
    }
    // 流れて隠れたリンクが、上の帯で押せないように
    hits.insert(0, .{ .r = P, .act = .nothing }) catch {};
    cv.clip = old;
    if (body_max > 0) {
        const th = @max(30, area.h * area.h / (area.h + body_max));
        cv.fill(.{ .x = P.x + P.w - 7, .y = area.y + (area.h - th) * body_y / body_max, .w = 4, .h = th }, 2, 0x3a4a6e, 1);
    }
    if (link) |i| if (i < dc.links.len) askLink(cv, dc, dc.links[i]);
}

fn select(cv: *canvas.Canvas, s: []const u8, l: canvas.Line, sel: [2]usize, x: f32, y: f32, h: f32, size: f32) void {
    if (sel[0] >= sel[1] or sel[1] <= l.from or sel[0] > l.to) return;
    const p = @max(sel[0], l.from);
    const q = @min(sel[1], l.to);
    const xa = x + cv.width(s[l.from..p], size, false);
    // 改行も選んでいる行は、少しはみ出して見せる
    const xb = xa + cv.width(s[p..@max(p, q)], size, false) + @as(f32, if (sel[1] > l.to) 6 else 0);
    if (xb > xa) cv.fill(.{ .x = xa, .y = y, .w = xb - xa, .h = h }, 2, 0x2c4a80, 1);
}

fn toolbar(cv: *canvas.Canvas, r: Ref, m: Msg) void {
    const P = panes.body;
    const s = hub.accts[r.acct];
    const role: lib.imap.Role = if (s.box(r.raw)) |b| b.role else .other;
    var x = P.x + 20;
    const top = P.h - BAR;
    cv.fill(.{ .x = P.x, .y = top, .w = P.w, .h = 1 }, 0, LINE, 1);
    const ready = doc() != null;
    const list = [_]struct { []const u8, Act, bool }{
        .{ "返信", .{ .reply = false }, ready },
        .{ "全員に返信", .{ .reply = true }, ready and m.to.len + m.cc.len > 1 },
        .{ "転送", .forward, ready },
        .{ "アーカイブ", .archive, role != .archive and s.byRole(.archive) != null },
        .{ "ゴミ箱へ", .trash, role != .trash and s.byRole(.trash) != null },
        .{ "未読に戻す", .unread, true },
        .{ if (m.star) "★ 外す" else "★ 付ける", .star, true },
    };
    if (P.x == panes.side.w) x = button(cv, x, top + 10, "‹ 一覧", .plain, .clear_open) + 8;
    for (list) |b| if (b[2]) {
        const w = cv.width(b[0], 13, false) + 24;
        if (x + w > P.x + P.w - 8) break; // 入りきらないものは、キー(r a f e Del u s)で
        x = button(cv, x, top + 10, b[0], .plain, b[1]) + 8;
    };
}

/// 行き先を確かめる札
fn askLink(cv: *canvas.Canvas, d: lib.mail.Doc, k: lib.mail.Link) void {
    const P = panes.body;
    const a = scratch.allocator();
    const w = P.w - 64;
    const ls = canvas.wrap(a, cv.font, k.url, 13, false, w) catch return;
    const n = @min(4, ls.len);
    const host = lib.mail.host(k.url);
    const web = !std.ascii.startsWithIgnoreCase(k.url, "mailto:");
    var warns: [3][]const u8 = undefined;
    var wn: usize = 0;
    if (lib.mail.disguised(d.text[k.from..k.to], k.url)) {
        warns[wn] = "注意: 見えている文字と、本当の行き先が違います";
        wn += 1;
    }
    if (web and std.ascii.indexOfIgnoreCase(host, "xn--") != null) {
        warns[wn] = "注意: 英数字に似せた別の文字を使った名前かもしれません";
        wn += 1;
    }
    if (std.ascii.startsWithIgnoreCase(k.url, "http://")) {
        warns[wn] = "暗号化されていない行き先です(http)";
        wn += 1;
    }
    const h = 128 + @as(f32, @floatFromInt(n)) * 19 + @as(f32, @floatFromInt(wn)) * 24;
    const r = Rect{ .x = P.x + 12, .y = P.h - h - 12, .w = P.w - 24, .h = h };
    hit(P, .link_no); // 札の外を押したらやめる
    cv.fill(r, 14, 0x33486f, 1);
    cv.fill(r.inset(1, 1), 13, 0x16213c, 1);
    hit(r, .nothing);
    var y = r.y + 12;
    _ = cv.text(r.x + 20, y, 22, if (web) "このサーバーを開きます" else "このアドレスに書きます", 12.5, false, SUB);
    y += 22;
    _ = cv.textFit(r.x + 20, y, 28, w, host, 18, true, TEXT);
    y += 32;
    for (ls[0..n], 0..) |l, i| {
        _ = cv.text(r.x + 20, y, 19, k.url[l.from..l.to], 13, false, SUB);
        if (i == 3 and ls.len > 4) _ = cv.text(r.x + r.w - 24, y, 19, "…", 13, false, SUB);
        y += 19;
    }
    for (warns[0..wn]) |s| {
        _ = cv.textFit(r.x + 20, y + 2, 22, w, s, 13, true, WARN);
        y += 24;
    }
    var x = button(cv, r.x + 20, r.y + h - 46, if (web) "開く" else "書く", if (wn > 0) .plain else .main, .link_open) + 8;
    x = button(cv, x, r.y + h - 46, "写す", .plain, .link_copy) + 8;
    _ = button(cv, x, r.y + h - 46, "やめる", .plain, .link_no);
}

fn drawCompose(cv: *canvas.Canvas) void {
    const P = panes.body;
    const x = &compose.?;
    const a = scratch.allocator();
    hit(P, .nothing);
    const top = P.h - BAR;
    cv.fill(.{ .x = P.x, .y = top, .w = P.w, .h = 1 }, 0, LINE, 1);
    var bx = button(cv, P.x + 20, top + 10, if (x.sending) "送っています…" else "送る", .main, if (x.sending) .nothing else .send) + 8;
    bx = button(cv, bx, top + 10, "添付", .plain, .attach) + 8;
    bx = button(cv, bx, top + 10, "やめる", .plain, .drop) + 14;
    _ = cv.textFit(bx, top + 10, 32, P.x + P.w - bx - 12, if (x.note.len > 0) x.note else "Ctrl+Enter で送る", 12.5, false, if (x.note.len > 0) WARN else 0x5d6d8c);
    var y: f32 = 44;
    const lw = 62;
    const fx = P.x + 20;
    const fw = P.w - 40;
    // 差出人: 押すたびに次のアカウントへ(返信では、受け取ったアカウントのまま)
    _ = cv.text(fx, y, 34, "差出人", 12.5, false, SUB);
    const acc = hub.accts[x.acct].acc;
    const fr = Rect{ .x = fx + lw, .y = y + 2, .w = fw - lw, .h = 30 };
    const can = canSwitch(x);
    if (can and hot(fr)) cv.fill(fr, 8, CARD, 1);
    _ = cv.textFit(fr.x + 10, y, 34, fr.w - 20, if (acc.name.len > 0) std.fmt.allocPrint(a, "{s} <{s}>{s}", .{ acc.name, acc.user, if (can) "  ⇄" else "" }) catch acc.user else acc.user, 13.5, false, TEXT);
    if (can) hit(fr, .from);
    y += 36;
    for ([_]struct { []const u8, Focus }{ .{ "宛先", .to }, .{ "Cc", .cc }, .{ "Bcc", .bcc }, .{ "件名", .subject } }) |f| {
        _ = cv.text(fx, y, 34, f[0], 12.5, false, SUB);
        drawEdit(cv, f[1], .{ .x = fx + lw, .y = y, .w = fw - lw, .h = 34 }, "", focus == f[1]);
        y += 38;
    }
    // 付けるもの(押すと外す)。窓が低くても、本文を書く所は残す
    if (x.files.items.len > 0) {
        y += 2;
        var ax = fx;
        for (x.files.items, 0..) |f, i| {
            const s = std.fmt.allocPrint(a, "{s} {s}  ×", .{ store.clip(f.name, 60), bytes(a, @intCast(f.size)) }) catch continue;
            const bw = cv.width(s, 13, false) + 24;
            if (ax > fx and ax + bw > fx + fw) {
                if (y + 38 * 2 + 90 > top) {
                    _ = cv.text(fx, y + 30, 20, std.fmt.allocPrint(a, "ほか {d} 個", .{x.files.items.len - i}) catch "", 12, false, SUB);
                    y += 16;
                    break;
                }
                ax = fx;
                y += 38;
            }
            ax = button(cv, ax, y, s, .plain, .{ .detach = i }) + 8;
        }
        y += 38;
    }
    y += 4;
    cv.fill(.{ .x = fx, .y = y, .w = fw, .h = 1 }, 0, LINE, 1);
    drawEdit(cv, .text, .{ .x = P.x + 10, .y = y + 6, .w = P.w - 20, .h = top - y - 12 }, "本文", false);
    if (asking_drop) {
        hit(P, .nothing);
        cv.fill(P, 0, 0x060a14, 0.6);
        const r = Rect{ .x = P.x + @max(12, (P.w - 340) / 2), .y = P.h / 2 - 70, .w = @min(340, P.w - 24), .h = 124 };
        cv.fill(r, 14, 0x33486f, 1);
        cv.fill(r.inset(1, 1), 13, 0x16213c, 1);
        _ = cv.text(r.x + 24, r.y + 18, 28, "書きかけのメールを捨てますか?", 15, true, TEXT);
        const nx = button(cv, r.x + 24, r.y + 70, "捨てる", .bad, .drop_yes) + 10;
        _ = button(cv, nx, r.y + 70, "続きを書く", .main, .drop_no);
    }
}

/// 文字の欄。変換中の文字はカーソルの所に下線つきで挟む
fn drawEdit(cv: *canvas.Canvas, f: Focus, r: Rect, hint: []const u8, card: bool) void {
    const e = editOf(f) orelse return;
    const a = scratch.allocator();
    const on = focus == f;
    if (card) {
        if (on) cv.fill(.{ .x = r.x - 1, .y = r.y - 1, .w = r.w + 2, .h = r.h + 2 }, 10, ACC, 0.55);
        cv.fill(r, 9, 0x131c33, 1);
    }
    const p = if (on) pre.items else "";
    const s = if (p.len == 0) e.text() else mem.concat(a, u8, &.{ e.text()[0..e.at], p, e.text()[e.at..] }) catch return;
    const at = e.at + p.len;
    const in = r.inset(10, if (e.multi) 6 else 0);
    const size: f32 = if (e.multi) FS else 13.5;
    const lh: f32 = if (e.multi) LH else r.h;
    const room = if (f == .search) in.w - 20 else in.w;
    const lines = if (e.multi) canvas.wrap(a, cv.font, s, size, false, in.w - 4) catch return else a.dupe(canvas.Line, &.{.{ .from = 0, .to = @intCast(s.len) }}) catch return;
    const n = ed.lineOf(lines, at);
    const cx = cv.width(s[lines[n].from..at], size, false);
    if (e.multi) {
        const total = @as(f32, @floatFromInt(lines.len)) * lh;
        const cy = @as(f32, @floatFromInt(n)) * lh;
        if (e.follow) e.scroll = std.math.clamp(e.scroll, cy + lh - in.h, @max(cy, cy + lh - in.h));
        e.scroll = std.math.clamp(e.scroll, 0, @max(0, total - in.h));
    } else {
        if (e.follow) e.scroll = std.math.clamp(e.scroll, cx + 2 - room, @max(cx, cx + 2 - room));
        e.scroll = std.math.clamp(e.scroll, 0, @max(0, cv.width(s, size, false) + 2 - room));
    }
    e.follow = false;
    const ox = if (e.multi) in.x else in.x - e.scroll;
    const oy = if (e.multi) in.y - e.scroll else in.y;
    const old = cv.within(.{ .x = in.x - 1, .y = in.y, .w = room + 2, .h = in.h });
    defer cv.clip = old;
    // 位置を決めるのは、変換中の文字を挟まないもの(挟んでいる間は押せない)
    geos.set(f, .{ .r = r, .x = ox, .y = oy, .lh = lh, .size = size, .lines = lines, .s = s });
    hit(r, .{ .focus = f });
    if (s.len == 0) _ = cv.textFit(in.x, in.y, lh, room, hint, size, false, 0x5d6d8c);
    const first: usize = if (e.multi) @intFromFloat(@max(0, e.scroll / lh)) else 0;
    const sel = if (p.len == 0) e.range() else [2]usize{ 0, 0 };
    for (lines[@min(first, lines.len)..], first..) |l, i| {
        const y = oy + @as(f32, @floatFromInt(i)) * lh;
        if (y > r.y + r.h) break;
        select(cv, s, l, sel, ox, if (e.multi) y else y + 7, if (e.multi) lh else lh - 14, size);
        _ = cv.text(ox, y, lh, s[l.from..l.to], size, false, if (e.multi and l.to > l.from and s[l.from] == '>') SUB else TEXT);
        if (p.len > 0 and e.at < l.to and at > l.from) {
            const uf = @max(e.at, l.from);
            const x0 = ox + cv.width(s[l.from..uf], size, false);
            cv.fill(.{ .x = x0, .y = y + lh / 2 + size * 0.62, .w = cv.width(s[uf..@min(at, l.to)], size, false), .h = 1.5 }, 0, ACC, 1);
        }
    }
    if (!on or asking_drop) return;
    const c = Rect{ .x = ox + cx, .y = oy + @as(f32, @floatFromInt(n)) * lh + (lh - size * 1.35) / 2, .w = 1.6, .h = size * 1.35 };
    if (!locked()) cv.fill(c, 0, ACC, 1);
    win.setCaret(c);
}

// ---------------- 書き方 ----------------

fn when(a: A, t: i64, long: bool) []const u8 {
    if (t <= 0) return "";
    const at = local(t);
    const now = local(std.time.timestamp());
    if (long) return std.fmt.allocPrint(a, "{d}年{d}月{d}日({s}) {d}:{d:0>2}", .{ @as(u32, @intCast(at.tm_year + 1900)), @as(u32, @intCast(at.tm_mon + 1)), @as(u32, @intCast(at.tm_mday)), ([_][]const u8{ "日", "月", "火", "水", "木", "金", "土" })[@intCast(at.tm_wday)], @as(u32, @intCast(at.tm_hour)), @as(u32, @intCast(at.tm_min)) }) catch "";
    if (at.tm_year == now.tm_year and at.tm_yday == now.tm_yday) return std.fmt.allocPrint(a, "{d}:{d:0>2}", .{ @as(u32, @intCast(at.tm_hour)), @as(u32, @intCast(at.tm_min)) }) catch "";
    if (at.tm_year == now.tm_year) return std.fmt.allocPrint(a, "{d}/{d}", .{ @as(u32, @intCast(at.tm_mon + 1)), @as(u32, @intCast(at.tm_mday)) }) catch "";
    return std.fmt.allocPrint(a, "{d}/{d}/{d}", .{ @as(u32, @intCast(at.tm_year + 1900)), @as(u32, @intCast(at.tm_mon + 1)), @as(u32, @intCast(at.tm_mday)) }) catch "";
}
fn local(t: i64) time.struct_tm {
    var x: time.time_t = @intCast(t);
    var tm = mem.zeroes(time.struct_tm);
    _ = time.localtime_r(&x, &tm);
    return tm;
}
fn bytes(a: A, n: usize) []const u8 {
    if (n < 1024) return std.fmt.allocPrint(a, "{d} B", .{n}) catch "";
    if (n < 1 << 20) return std.fmt.allocPrint(a, "{d} KB", .{n >> 10}) catch "";
    return std.fmt.allocPrint(a, "{d:.1} MB", .{@as(f64, @floatFromInt(n)) / (1 << 20)}) catch "";
}

test "返信の宛先" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const X = lib.imap.Addr;
    const l = [_]X{ .{ .name = "私", .addr = "Me@example.org" }, .{ .name = "山田", .addr = "y@example.org" }, .{ .name = "A, B", .addr = "ab@example.org" }, .{ .name = "", .addr = "y@example.org" }, .{ .name = "x", .addr = "bad" }, .{ .name = "差出人", .addr = "f@example.org" } };
    try std.testing.expectEqualStrings("山田 <y@example.org>, ab@example.org", people(a, &l, "me@example.org", &.{.{ .name = "", .addr = "F@example.org" }}));
    try std.testing.expectEqualStrings("Re: a", prefixed(a, "Re: ", "a"));
    try std.testing.expectEqualStrings("RE: a", prefixed(a, "Re: ", "RE: a"));
}
