// カレンダーの予定(ダッシュボード)。取ってくるのも書き込むのも ame-cal(src/cmd/ame-cal.zig)で、ここは
// ~/.cache/ame-shell/calendar.json を読んで見せ、変えたいことを ame-cal write に渡す(つながっていなくても、
// 最後に取れた予定が出る)。
const std = @import("std");
const c = @import("../c.zig");
const gfx = @import("../gfx/gfx.zig");
const Color = @import("../gfx/anim.zig").Color;
const theme = @import("../gfx/theme.zig");
const sys = @import("../platform/sys.zig");
const surface = @import("../core/surface.zig");
const aipanel = @import("aipanel.zig");
const Frame = @import("frame.zig").Frame;
const dash = @import("dash.zig");
const loop = @import("../platform/loop.zig");
const bar = @import("../desktop/bar.zig");
const abi = @import("../widget/widget_abi.zig");
const ical = @import("ame_lib").ical;
const App = @import("../core/app.zig").App;

/// ダッシュボードを開いたとき、これより古ければ取り直す
const STALE_S = 15 * 60;

const Ev = struct { s: i64, e: i64, d: bool, t: []const u8, p: []const u8, k: u32, a: []const u8 = "", u: []const u8 = "", g: []const u8 = "", o: i64 = 0, r: bool = false, m: bool = false };
const Cal = struct { a: []const u8, u: []const u8, n: []const u8, k: u32, w: bool };
const File = struct { synced: i64 = 0, accounts: u32 = 0, @"error": []const u8 = "", events: []const Ev = &.{}, cals: []const Cal = &.{} };
/// かかる日(1970-01-01 からの日数、この PC の時刻で。最後の日を含む)
const Span = struct { a: i64, b: i64 };

const Act = enum { sync, google, icloud, gview, ics, pick, add, open, field, all_day, day_prev, day_next, less, more, cal, save, cancel, del, del_one, del_all };
const Hit = struct { r: [4]f32, act: Act, arg: usize = 0 };

/// 入力欄(末尾で打つ)
fn Field(comptime n: usize) type {
    return struct {
        b: [n]u8 = undefined,
        len: usize = 0,
        fn s(self: *const @This()) []const u8 {
            return self.b[0..self.len];
        }
        fn put(self: *@This(), v: []const u8) void {
            self.len = 0;
            aipanel.appendTo(&self.b, &self.len, v, false);
        }
    };
}

/// 日と時刻(変わったかを比べるので、ひとまとめに)
const Time = struct { day: i64 = 0, days: i64 = 1, all: bool = false, from: u16 = 0, to: u16 = 0 };

/// 書いている途中の予定
const Edit = struct {
    /// 書いている画面。null = 書いていない
    frame: ?*Frame = null,
    title: Field(400) = .{},
    place: Field(240) = .{},
    clock: Field(40) = .{},
    field: u8 = 0,
    t: Time = .{},
    /// 「消す」を押した(もう一度確かめる)
    confirm: bool = false,
    /// 直す相手(文字は arena に写す。予定の一覧は、書いている間にも入れ替わるため)。null = 新しい予定
    src: ?Ev = null,
    was: Time = .{},
    /// 書き込む先のカレンダー
    a: []const u8 = "",
    u: []const u8 = "",
    arena: std.heap.ArenaAllocator = std.heap.ArenaAllocator.init(std.heap.c_allocator),
    /// 書き込んでいる間の ame-cal
    fd: c_int = -1,
    pid: c_int = 0,
    msg: Field(300) = .{},
};

pub const Agenda = struct {
    app: *App,
    fd: c_int = -1,
    pid: c_int = 0,
    tried_ms: u64 = 0,
    mtime: i128 = 0,
    arena: std.heap.ArenaAllocator = std.heap.ArenaAllocator.init(std.heap.c_allocator),
    file: File = .{},
    spans: []const Span = &.{},
    /// 選んだ日(null = 今日)
    sel: ?i64 = null,
    /// 選んだ日の予定が枠に入りきらないとき、ホイールで送った件数
    off: usize = 0,
    marks: abi.DayMarks = .{},
    ed: Edit = .{},
    /// 変換中の文字(日本語入力)と、入力位置(札の中の座標)
    pre: Field(512) = .{},
    caret: [2]f32 = .{ 0, 0 },
    hits: [32]Hit = undefined,
    n_hits: usize = 0,
    hov: ?Hit = null,
    /// つなぐ先を選んでいる
    picking: bool = false,

    /// 開いたとき: 覚えている予定を出し、古ければ裏で取り直す
    pub fn refresh(self: *Agenda) void {
        if (self.ed.frame != null) return;
        self.sel = null;
        self.off = 0;
        self.picking = false;
        self.update(STALE_S);
    }

    /// 覚えている予定を読み、stale 秒より古ければ裏で取り直す
    pub fn update(self: *Agenda, stale: i64) void {
        self.load();
        // cals が無い = 書き込みのできない前の版が覚えたもの
        if (self.file.accounts > 0 and (std.time.timestamp() - self.file.synced > stale or self.file.cals.len == 0) and
            (self.tried_ms == 0 or loop.nowMs() - self.tried_ms > @as(u64, @intCast(stale)) * 1000)) self.sync();
    }

    pub fn sync(self: *Agenda) void {
        if (self.fd >= 0) return;
        self.tried_ms = loop.nowMs();
        const fd = sys.spawnReader(&.{ "ame-cal", "sync" }, &self.pid) orelse return;
        self.app.loop.add(fd, c.EPOLLIN | c.EPOLLHUP, self, onRead) catch {
            _ = c.close(fd);
            return;
        };
        self.fd = fd;
    }

    fn onRead(ctx: *anyopaque, fd: c_int, _: u32) void {
        const self: *Agenda = @ptrCast(@alignCast(ctx));
        var b: [512]u8 = undefined;
        if (c.read(fd, &b, b.len) > 0) return; // 中身は要らない。終わったこと(閉じたこと)だけを待つ
        self.app.loop.remove(fd);
        _ = c.close(fd);
        self.fd = -1;
        self.load();
        self.app.dashboard.dataChanged();
    }

    /// ame-cal が予定を覚えておくファイル
    pub fn cachePath(b: []u8) ?[]const u8 {
        const cache = std.posix.getenv("XDG_CACHE_HOME") orelse "";
        return (if (cache.len > 0)
            std.fmt.bufPrint(b, "{s}/ame-shell/calendar.json", .{cache})
        else
            std.fmt.bufPrint(b, "{s}/.cache/ame-shell/calendar.json", .{std.posix.getenv("HOME") orelse ""})) catch null;
    }

    fn load(self: *Agenda) void {
        var pb: [600]u8 = undefined;
        const path = cachePath(&pb) orelse return;
        const st = std.fs.cwd().statFile(path) catch return;
        if (st.mtime == self.mtime) return;
        self.mtime = st.mtime;
        self.file = .{};
        self.spans = &.{};
        _ = self.arena.reset(.free_all);
        const a = self.arena.allocator();
        const s = std.fs.cwd().readFileAlloc(a, path, 16 << 20) catch return;
        self.file = std.json.parseFromSliceLeaky(File, a, s, .{ .ignore_unknown_fields = true }) catch |e| {
            std.log.warn("calendar: 覚えている予定を読めません: {s}", .{@errorName(e)});
            return;
        };
        const spans = a.alloc(Span, self.file.events.len) catch {
            self.file.events = &.{};
            return;
        };
        for (self.file.events, spans) |e, *x| {
            const first = dayOf(e.s);
            x.* = .{ .a = first, .b = @max(first, dayOf(@max(e.s, e.e - 1))) };
        }
        self.spans = spans;
        self.mark();
        @import("../desktop/remind.zig").changed(self.app);
    }

    /// カレンダーの札へ渡す、日ごとの点(3 色まで)
    fn mark(self: *Agenda) void {
        const now = ical.civilFromDays(today());
        self.marks = .{ .first = @intCast(now.y * 12 + now.m - 1 - 2) };
        for (self.file.events, self.spans) |e, x| {
            var d = x.a;
            // 何か月も続く予定でも、表の広さより先は見ない
            while (d <= x.b and d < x.a + abi.DayMarks.MONTHS * 31) : (d += 1) {
                const slots = self.marks.at(key(d)) orelse continue;
                const col = @max(e.k & 0xffffff, 1); // 0 は「点なし」
                for (slots) |*sl| {
                    if (sl.* == col) break;
                    if (sl.* == 0) {
                        sl.* = col;
                        break;
                    }
                }
            }
        }
    }

    /// 札の表に書く(予定の表を持たない前の版の札なら何もしない)
    pub fn feed(self: *Agenda, w: *@import("../widget/wasm.zig").Widget) void {
        const mem = w.exportSlice("ame_days", @sizeOf(abi.DayMarks)) orelse return;
        self.marks.sel = if (self.sel) |d| key(d) else -1;
        @memcpy(mem, std.mem.asBytes(&self.marks));
    }

    /// 札で日を押した(同じ日をもう一度・今日 = 今日に戻る)
    pub fn select(self: *Agenda, v: f32) void {
        if (!(v >= 0 and v < 4_000_000)) return; // NaN も
        const k: i64 = @intFromFloat(v);
        const d = ical.daysFromCivil(@divFloor(k, 372), @mod(@divFloor(k, 31), 12) + 1, @mod(k, 31) + 1);
        self.off = 0;
        // 書いている間は、押した日へ予定を動かす
        if (self.ed.frame != null) return self.moveTo(d);
        self.sel = if (d == today() or d == self.sel) null else d;
    }

    pub fn editing(self: *const Agenda) bool {
        return self.ed.frame != null;
    }

    fn moveTo(self: *Agenda, d: i64) void {
        self.ed.t.day = d;
        self.sel = if (d == today()) null else d;
    }

    fn calOf(self: *const Agenda, e: *const Ev) ?*const Cal {
        for (self.file.cals) |*k| if (std.mem.eql(u8, k.a, e.a) and std.mem.startsWith(u8, e.u, k.u)) return k;
        return null;
    }

    /// 書き始める(e が null なら新しい予定)
    fn begin(self: *Agenda, f: *Frame, e: ?*const Ev) void {
        const ed = &self.ed;
        if (ed.fd >= 0) return;
        const k = if (e) |x| self.calOf(x) else for (self.file.cals) |*x| {
            // 前に使ったカレンダー、無ければ書き込める最初のもの
            if (x.w and std.mem.eql(u8, x.u, ed.u)) break x;
        } else for (self.file.cals) |*x| {
            if (x.w) break x;
        } else null;
        if (k == null or !k.?.w or (e != null and e.?.g.len == 0)) return self.app.osd.info("このカレンダーには書き込めません");
        // k.u は一覧の中の文字で、ed.arena の外にある
        _ = ed.arena.reset(.free_all);
        const a = ed.arena.allocator();
        ed.a = a.dupe(u8, k.?.a) catch return;
        ed.u = a.dupe(u8, k.?.u) catch return;
        ed.src = null;
        ed.confirm = false;
        ed.field = 0;
        ed.msg.len = 0;
        self.pre.len = 0;
        if (e) |x| {
            var c1 = x.*;
            inline for (.{ "t", "p", "a", "u", "g" }) |n| @field(c1, n) = a.dupe(u8, @field(x, n)) catch return;
            ed.src = c1;
            ed.title.put(x.t);
            ed.place.put(x.p);
            const day = dayOf(x.s);
            const from = minutes(x.s);
            const to = minutes(x.e);
            var n = @max(0, dayOf(if (x.d) x.e - 1 else x.e) - day) + 1;
            if (!x.d and to < from) n = @max(1, n - 1); // 日をまたぐだけの短い予定は「1 日間」
            ed.t = .{ .day = day, .days = n, .all = x.d, .from = if (x.d) 600 else from, .to = if (x.d) 660 else to };
        } else {
            ed.title.len = 0;
            ed.place.len = 0;
            // 今日なら次の正時、ほかの日は 10 時から
            const day = self.sel orelse today();
            const h: u16 = if (self.sel == null) @min(23, minutes(std.time.timestamp()) / 60 + 1) else 10;
            ed.t = .{ .day = day, .from = h * 60, .to = (h + 1) * 60 % 1440 };
        }
        ed.was = ed.t;
        self.showClock();
        ed.frame = f;
        the_app = self.app;
        @import("../desktop/clipboard.zig").prepare(self.app);
        f.updateKeyboardPub();
        @import("../desktop/ime.zig").update(self.app);
    }

    /// 書くのをやめる(ダッシュボードが閉じたときも)
    pub fn end(self: *Agenda) void {
        const f = self.ed.frame orelse return;
        self.ed.frame = null;
        self.pre.len = 0;
        // キーで開いたのと同じ扱いにして、ポインタが外にあっても消えないように(結果を見せる)
        f.dash.by_key = f.dash.open;
        f.updateKeyboardPub();
        @import("../desktop/ime.zig").update(self.app);
        f.surf.schedule();
    }

    fn showClock(self: *Agenda) void {
        const t = &self.ed.t;
        var b: [16]u8 = undefined;
        self.ed.clock.put(std.fmt.bufPrint(&b, "{d:0>2}:{d:0>2}-{d:0>2}:{d:0>2}", .{ t.from / 60, t.from % 60, t.to / 60 % 24, t.to % 60 }) catch "");
    }

    /// 打った時刻を読む。読めなければ false
    fn readClock(self: *Agenda) bool {
        if (self.ed.t.all) return true;
        const r = ical.clockRange(self.ed.clock.s()) orelse return false;
        self.ed.t.from = r[0];
        self.ed.t.to = r[1] % 1440;
        return true;
    }

    /// ホイール: 長さはそのままで 15 分ずつ
    fn shiftClock(self: *Agenda, up: bool) void {
        if (!self.readClock()) return;
        const t = &self.ed.t;
        const by: u16 = if (up) 15 else 1440 - 15;
        t.from = (t.from + by) % 1440;
        t.to = (t.to + by) % 1440;
        self.showClock();
    }

    fn save(self: *Agenda) void {
        const ed = &self.ed;
        if (!self.readClock()) return ed.msg.put("時刻は 10:00-11:30 のように書いてください");
        const title = std.mem.trim(u8, ed.title.s(), " ");
        if (title.len == 0) return ed.msg.put("予定の名前を書いてください");
        const place = std.mem.trim(u8, ed.place.s(), " ");
        var w = ical.Write{ .op = .add, .a = ed.a, .u = ed.u, .t = title, .p = place };
        var b1: [24]u8 = undefined;
        var b2: [24]u8 = undefined;
        const t = ed.t;
        const last = t.day + t.days - 1 + @as(i64, if (!t.all and t.to < t.from) 1 else 0);
        w.from = stampText(&b1, t.day, if (t.all) null else t.from);
        w.to = stampText(&b2, last, if (t.all) null else t.to);
        if (ed.src) |s| {
            // 変えたところだけを頼む
            w = .{ .op = .edit, .a = s.a, .u = s.u, .g = s.g, .o = s.o, .t = if (std.mem.eql(u8, title, s.t)) null else title, .p = if (std.mem.eql(u8, place, s.p)) null else place, .from = w.from, .to = w.to };
            if (std.meta.eql(t, ed.was)) {
                w.from = null;
                w.to = null;
                if (w.t == null and w.p == null) return self.end();
            }
        }
        self.send(w);
    }

    fn erase(self: *Agenda, all: bool) void {
        const s = self.ed.src orelse return;
        self.send(.{ .op = .del, .a = s.a, .u = s.u, .g = s.g, .o = s.o, .all = all });
    }

    fn send(self: *Agenda, w: ical.Write) void {
        const ed = &self.ed;
        if (ed.fd >= 0) return;
        ed.msg.len = 0;
        const js = std.json.stringifyAlloc(ed.arena.allocator(), w, .{ .emit_null_optional_fields = false }) catch return;
        // 予定の中身をコマンドラインに出さない(ほかの利用者にも見えるため)
        const fd = sys.spawnPiped(&.{ "ame-cal", "write" }, js, &ed.pid) orelse return ed.msg.put("ame-cal を動かせません");
        self.app.loop.add(fd, c.EPOLLIN | c.EPOLLHUP, self, onWritten) catch {
            _ = c.close(fd);
            return ed.msg.put("ame-cal を動かせません");
        };
        ed.fd = fd;
    }

    fn onWritten(ctx: *anyopaque, fd: c_int, _: u32) void {
        const self: *Agenda = @ptrCast(@alignCast(ctx));
        const ed = &self.ed;
        var b: [512]u8 = undefined;
        const n = c.read(fd, &b, b.len);
        if (n > 0) return aipanel.appendTo(&ed.msg.b, &ed.msg.len, b[0..@intCast(n)], false);
        self.app.loop.remove(fd);
        _ = c.close(fd);
        ed.fd = -1;
        self.load();
        // うまくいけば ame-cal は何も言わない。閉じた後の失敗は、画面の端で知らせる
        if (ed.msg.len == 0) self.end() else if (ed.frame == null) self.app.osd.info(ed.msg.s());
        self.app.dashboard.dataChanged();
        if (ed.frame) |f| f.surf.schedule();
    }

    fn cur(self: *Agenda) struct { []u8, *usize } {
        const ed = &self.ed;
        return switch (ed.field) {
            0 => .{ &ed.title.b, &ed.title.len },
            1 => .{ &ed.place.b, &ed.place.len },
            else => .{ &ed.clock.b, &ed.clock.len },
        };
    }

    /// 文字を入れる(キー・日本語入力の確定・貼り付け)
    pub fn insert(self: *Agenda, s: []const u8) void {
        const f = self.ed.frame orelse return;
        const x = self.cur();
        aipanel.appendTo(x[0], x[1], s, false);
        self.ed.msg.len = 0;
        f.surf.schedule();
    }
    pub fn setPreedit(self: *Agenda, s: []const u8) void {
        self.pre.put(s);
        if (self.ed.frame) |f| f.surf.schedule();
    }

    pub fn onKey(self: *Agenda, ev: surface.KeyEvent) void {
        const ed = &self.ed;
        switch (ev.sym) {
            c.XKB_KEY_Escape => if (ed.confirm) {
                ed.confirm = false;
            } else self.end(),
            c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => if (!ed.confirm) self.save(),
            c.XKB_KEY_Tab, c.XKB_KEY_ISO_Left_Tab => {
                const n: u8 = if (ed.t.all) 2 else 3;
                ed.field = (ed.field + if (ev.sym == c.XKB_KEY_Tab) 1 else n - 1) % n;
            },
            c.XKB_KEY_BackSpace => {
                const x = self.cur();
                aipanel.backspace(x[0], x[1], ev.ctrl);
            },
            c.XKB_KEY_v, c.XKB_KEY_V => if (ev.ctrl) {
                _ = @import("../desktop/clipboard.zig").paste(self.app, onPasted);
            } else self.insert(ev.utf8),
            else => if (!ev.ctrl and ev.utf8.len > 0 and ev.utf8[0] >= 0x20 and ev.utf8[0] != 0x7f) self.insert(ev.utf8),
        }
    }

    pub fn pointer(self: *Agenda, f: *Frame, ev: surface.PointerEvent, x: f32, y: f32) bool {
        const was = self.hov;
        self.hov = null;
        if (ev.kind != .leave) for (self.hits[0..self.n_hits]) |h| {
            if (x >= h.r[0] and x < h.r[0] + h.r[2] and y >= h.r[1] and y < h.r[1] + h.r[3]) self.hov = h;
        };
        const ed = &self.ed;
        if (ev.kind == .press and ev.button == 0x110) if (self.hov) |h| {
            if (ed.fd >= 0 and h.act != .cancel) return true; // 書き込んでいる間は触らせない
            switch (h.act) {
                .sync => self.sync(),
                .google, .icloud, .gview, .ics => {
                    f.closeAll();
                    sys.spawnDetachedArgs("ame-terminal --title ame-cal -e sh -c 'ame-cal login \"$@\"; echo; printf \"Enter で閉じます \"; read x' sh \"$@\"", switch (h.act) {
                        .gview => &.{ "ics", "google" },
                        else => &.{@tagName(h.act)},
                    });
                },
                .pick => self.picking = !self.picking,
                .add => self.begin(f, null),
                .open => if (h.arg < self.file.events.len) self.begin(f, &self.file.events[h.arg]),
                .field => ed.field = @intCast(h.arg),
                .all_day => {
                    _ = self.readClock();
                    ed.t.all = !ed.t.all;
                    if (ed.t.all and ed.field == 2) ed.field = 0;
                },
                .day_prev => self.moveTo(ed.t.day - 1),
                .day_next => self.moveTo(ed.t.day + 1),
                .less => ed.t.days = @max(1, ed.t.days - 1),
                .more => ed.t.days = @min(366, ed.t.days + 1),
                .cal => self.nextCal(),
                .save => self.save(),
                .cancel => if (ed.confirm) {
                    ed.confirm = false;
                } else self.end(),
                .del => ed.confirm = true,
                .del_one => self.erase(false),
                .del_all => self.erase(true),
            }
            return true;
        };
        if (ev.kind == .scroll and y >= 0) {
            if (ed.frame == null) {
                self.off = if (ev.scroll < 0) self.off -| 1 else self.off + 1;
                return true;
            }
            if (self.hov) |h| if (h.act == .field and h.arg == 2) {
                self.shiftClock(ev.scroll < 0);
                return true;
            };
        }
        return !std.meta.eql(was, self.hov);
    }

    /// 書き込める次のカレンダーへ(新しい予定だけ)
    fn nextCal(self: *Agenda) void {
        const ed = &self.ed;
        const cals = self.file.cals;
        const now = for (cals, 0..) |k, i| {
            if (std.mem.eql(u8, k.u, ed.u) and std.mem.eql(u8, k.a, ed.a)) break i;
        } else cals.len;
        for (1..cals.len + 1) |i| {
            const k = &cals[(now + i) % cals.len];
            if (!k.w) continue;
            const a = ed.arena.allocator();
            ed.a = a.dupe(u8, k.a) catch return;
            ed.u = a.dupe(u8, k.u) catch return;
            return;
        }
    }

    fn hit(self: *Agenda, act: Act, arg: usize, r: [4]f32) bool {
        if (self.n_hits < self.hits.len) {
            self.hits[self.n_hits] = .{ .r = r, .act = act, .arg = arg };
            self.n_hits += 1;
        }
        const h = self.hov orelse return false;
        return h.act == act and h.arg == arg;
    }

    /// 入力位置(サーフェスの物理 px)。変換候補の窓をここに出してもらう
    pub fn caretRect(self: *const Agenda, f: *const Frame) [4]i32 {
        const x = (f.dash.ox + self.caret[0]) * f.S;
        const y = (f.dash.oy + dash.TAB_H + self.caret[1] - 15) * f.S;
        return .{ @intFromFloat(@max(0, x)), @intFromFloat(@max(0, y)), 2, @intFromFloat(20 * f.S) };
    }

    pub fn height(self: *const Agenda) f32 {
        return if (self.ed.frame != null) 212 else H;
    }
};

fn onPasted(s: []const u8) void {
    if (the_app) |a| a.dashboard.agenda.insert(s);
}
/// 貼り付けの返事は誰宛てかを持たないので、書き始めたときのものを覚えておく
var the_app: ?*App = null;

/// 2026-12-25 / 2026-12-25T10:00
fn stampText(buf: []u8, day: i64, min: ?u16) []const u8 {
    const x = ical.civilFromDays(day);
    const d = std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{ @as(u32, @intCast(x.y)), @as(u32, @intCast(x.m)), @as(u32, @intCast(x.d)) }) catch return "";
    const m = min orelse return d;
    const t = std.fmt.bufPrint(buf[d.len..], "T{d:0>2}:{d:0>2}", .{ m / 60, m % 60 }) catch return "";
    return buf[0 .. d.len + t.len];
}

/// この PC の時刻での、その日の 0 時からの分
fn minutes(t: i64) u16 {
    const tm = local(t);
    return @intCast(tm.tm_hour * 60 + tm.tm_min);
}

/// 年月日を 1 つの数に(abi.DayMarks と同じ決まり)
fn key(d: i64) i32 {
    const x = ical.civilFromDays(d);
    return @intCast((x.y * 12 + x.m - 1) * 31 + x.d - 1);
}

fn local(t: i64) c.struct_tm {
    var tt: c.time_t = @intCast(t);
    var tm: c.struct_tm = std.mem.zeroes(c.struct_tm);
    _ = c.localtime_r(&tt, &tm);
    return tm;
}
fn dayOf(t: i64) i64 {
    const tm = local(t);
    return ical.daysFromCivil(@as(i64, tm.tm_year) + 1900, tm.tm_mon + 1, tm.tm_mday);
}
fn today() i64 {
    return dayOf(std.time.timestamp());
}

fn hm(buf: []u8, t: i64) []const u8 {
    const tm = local(t);
    return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}", .{ @as(u32, @intCast(tm.tm_hour)), @as(u32, @intCast(tm.tm_min)) }) catch "";
}

/// 今日 / 明日 / 12/27(土)
fn dayName(buf: []u8, d: i64) []const u8 {
    const n = d - today();
    if (n == 0) return "今日";
    if (n == 1) return "明日";
    const x = ical.civilFromDays(d);
    return std.fmt.bufPrint(buf, "{d}/{d}({s})", .{ @as(u32, @intCast(x.m)), @as(u32, @intCast(x.d)), bar.weekdays_ja[@intCast(@mod(d + 4, 7))] }) catch "";
}

const H: f32 = 142;
const ROWS = 4;
const ROW_H: f32 = 24;

/// 小さな押すところ(角の丸い札)
fn chip(self: *Agenda, cv: *gfx.Canvas, act: Act, r: [4]f32, label: []const u8, fill: Color) void {
    const hv = self.hit(act, 0, r);
    cv.rect(r[0], r[1], r[2], r[3], @min(12, r[3] / 2), fill);
    if (hv) cv.rect(r[0], r[1], r[2], r[3], @min(12, r[3] / 2), Color.hex(0xffffff).alpha(0.12));
    _ = cv.text(r[0] + r[2] / 2, r[1] + r[3] / 2 + 4.5, 12.5, theme.text(self.app), label, .{ .alignment = .center, .max_w = r[2] - 12 });
}

fn inputBox(self: *Agenda, cv: *gfx.Canvas, id: u8, r: [4]f32, s: []const u8, hint: []const u8, bad: bool) void {
    const app = self.app;
    const acc = theme.accent(app);
    const on = self.ed.field == id;
    const hv = self.hit(.field, id, r);
    const edge = if (bad) theme.danger(app) else if (on) acc.alpha(0.6) else Color.hex(0xffffff).alpha(if (hv) 0.2 else 0.08);
    cv.rect(r[0], r[1], r[2], r[3], 11, Color.hex(0x000000).alpha(0.3));
    cv.rectBorder(r[0], r[1], r[2], r[3], 11, .{ .a = 0 }, edge, 1);
    const base = r[1] + r[3] / 2 + 5;
    const pre: []const u8 = if (on) self.pre.s() else "";
    var ex = r[0] + 12;
    if (s.len == 0 and pre.len == 0) _ = cv.text(ex, base, 12.5, theme.subtext(app).alpha(0.75), hint, .{ .max_w = r[2] - 24 });
    // 長いときは末尾が見えるように
    var from: usize = 0;
    const room = r[2] - 30 - if (pre.len > 0) @min(r[2] / 2, cv.measure(pre, 13, false)) else 0;
    while (on and from < s.len and cv.measure(s[from..], 13, false) > room) {
        from += 1;
        while (from < s.len and (s[from] & 0xC0) == 0x80) from += 1;
    }
    if (from < s.len) ex += cv.text(ex, base, 13, theme.text(app), s[from..], .{ .max_w = if (on) 0 else r[2] - 24 });
    if (!on) return;
    if (pre.len > 0) {
        const pw = cv.text(ex, base, 13, acc.lighten(0.3), pre, .{ .max_w = r[0] + r[2] - ex - 8 });
        cv.rect(ex, base + 4, pw, 1.5, 0.75, acc.lighten(0.3));
        ex += pw;
    }
    self.caret = .{ ex, base };
    cv.rect(ex + 1, r[1] + 8, 1.5, r[3] - 16, 0.75, acc.lighten(0.2));
}

/// 予定を書く札
fn drawEdit(self: *Agenda, cv: *gfx.Canvas, x: f32, y: f32, w: f32) void {
    const app = self.app;
    const ed = &self.ed;
    const acc = theme.accent(app);
    const sub = theme.subtext(app);
    const dim = Color.hex(0xffffff).alpha(0.09);
    const x0 = x + 16;
    const x1 = x + w - 16;
    var b1: [64]u8 = undefined;
    var b2: [32]u8 = undefined;
    const hw = cv.text(x0, y + 26, 13.5, theme.text(app), if (ed.src == null) "予定を足す" else "予定を変える", .{ .bold = true });
    // 見出しの右: 失敗のわけ・書き込み中・知っておいてほしいこと
    const s: Ev = ed.src orelse .{ .s = 0, .e = 0, .d = false, .t = "", .p = "", .k = 0 };
    const note: []const u8 = if (ed.fd >= 0) "書き込んでいます…" else if (ed.msg.len > 0) ed.msg.s() else if (s.r and s.m)
        "くり返しの予定: この回だけ変わります。参加者に知らせが届くことがあります"
    else if (s.r) "くり返しの予定: この回だけ変わります" else if (s.m) "参加者のいる予定: 相手に知らせが届くことがあります" else "日はカレンダーを押しても選べます";
    _ = cv.text(x1, y + 26, 11.5, if (ed.fd < 0 and ed.msg.len > 0) theme.danger(app) else sub, note, .{ .alignment = .right, .max_w = w - hw - 60 });

    inputBox(self, cv, 0, .{ x0, y + 40, w - 32, 34 }, ed.title.s(), "予定の名前", false);
    // 場所と、書き込むカレンダー
    const cw: f32 = 210;
    inputBox(self, cv, 1, .{ x0, y + 82, w - 32 - cw - 8, 34 }, ed.place.s(), "場所(なくてもよい)", false);
    const k: ?*const Cal = for (self.file.cals) |*q| {
        if (std.mem.eql(u8, q.u, ed.u) and std.mem.eql(u8, q.a, ed.a)) break q;
    } else null;
    const kr = [4]f32{ x1 - cw, y + 82, cw, 34 };
    // 別のカレンダーへ動かすのは、消して足し直すことになるのでしない
    const khv = ed.src == null and self.hit(.cal, 0, kr);
    cv.rect(kr[0], kr[1], kr[2], kr[3], 11, Color.hex(0xffffff).alpha(if (khv) 0.16 else 0.07));
    cv.rect(kr[0] + 12, kr[1] + 12, 10, 10, 5, Color.hex(if (k) |q| q.k else 0x7ab8ff));
    _ = cv.text(kr[0] + 30, kr[1] + 22, 12.5, theme.text(app), if (k) |q| (if (q.n.len > 0) q.n else "カレンダー") else "カレンダー", .{ .max_w = cw - if (ed.src == null) @as(f32, 60) else 40 });
    if (ed.src == null) _ = cv.text(kr[0] + cw - 14, kr[1] + 22, 12.5, sub, "\u{F0140}", .{ .alignment = .right });

    // 日・長さ・時刻
    const y3 = y + 124;
    var px = x0;
    chip(self, cv, .day_prev, .{ px, y3, 30, 34 }, "‹", dim);
    const dx = ical.civilFromDays(ed.t.day);
    _ = cv.text(px + 88, y3 + 22, 13, theme.text(app), std.fmt.bufPrint(&b1, "{d}年{d}/{d}({s})", .{ @as(u32, @intCast(dx.y)), @as(u32, @intCast(dx.m)), @as(u32, @intCast(dx.d)), bar.weekdays_ja[@intCast(@mod(ed.t.day + 4, 7))] }) catch "", .{ .alignment = .center, .max_w = 112 });
    chip(self, cv, .day_next, .{ px + 146, y3, 30, 34 }, "›", dim);
    px += 192;
    chip(self, cv, .less, .{ px, y3, 30, 34 }, "−", dim);
    _ = cv.text(px + 65, y3 + 22, 12.5, theme.text(app), std.fmt.bufPrint(&b2, "{d} 日間", .{@as(u32, @intCast(ed.t.days))}) catch "", .{ .alignment = .center });
    chip(self, cv, .more, .{ px + 100, y3, 30, 34 }, "＋", dim);
    px += 146;
    chip(self, cv, .all_day, .{ px, y3, 64, 34 }, "終日", if (ed.t.all) acc.alpha(0.5) else dim);
    if (!ed.t.all) inputBox(self, cv, 2, .{ px + 72, y3, 150, 34 }, ed.clock.s(), "10:00-11:30", ical.clockRange(ed.clock.s()) == null);

    const y4 = y + 166;
    if (ed.confirm) {
        _ = cv.text(x0, y4 + 22, 12.5, theme.text(app), if (s.r) "くり返しの予定です。どれを消しますか?" else "この予定を消しますか? 元には戻せません", .{ .max_w = w - 400 });
        const red = theme.danger(app).alpha(0.45);
        if (s.r) {
            chip(self, cv, .del_one, .{ x1 - 330, y4, 120, 34 }, "この回だけ消す", red);
            chip(self, cv, .del_all, .{ x1 - 202, y4, 110, 34 }, "全部消す", red);
        } else chip(self, cv, .del_one, .{ x1 - 180, y4, 88, 34 }, "消す", red);
        chip(self, cv, .cancel, .{ x1 - 84, y4, 84, 34 }, "やめる", dim);
        return;
    }
    if (ed.src != null) chip(self, cv, .del, .{ x0, y4, 84, 34 }, "消す…", theme.danger(app).alpha(0.22));
    chip(self, cv, .cancel, .{ x1 - 176, y4, 84, 34 }, "やめる", dim);
    chip(self, cv, .save, .{ x1 - 84, y4, 84, 34 }, "保存", acc.alpha(0.5));
}

/// 予定の札の中身: 左に選んだ日、右にその先(書いている間は、書く欄)
pub fn draw(self: *Agenda, cv: *gfx.Canvas, x: f32, y: f32, w: f32) void {
    const app = self.app;
    self.n_hits = 0;
    if (self.ed.frame != null) return drawEdit(self, cv, x, y, w);
    const acc = theme.accent(app);
    const txt = theme.text(app);
    const sub = theme.subtext(app);
    var b1: [96]u8 = undefined;
    var b2: [32]u8 = undefined;
    if (self.file.accounts == 0 or self.picking) {
        const more = self.file.accounts > 0;
        _ = cv.text(x + w / 2, y + 34, 14, txt, if (more) "カレンダーを追加でつなぐ" else "カレンダーをつなぐと、ここに予定が並びます", .{ .alignment = .center, .bold = true });
        _ = cv.text(x + w / 2, y + 55, 11.5, sub, if (more) "今のものはそのままで、いっしょに並びます。やめるときは端末で ame-cal logout" else "いくつでもつなげます。合言葉は鍵束に入れます", .{ .alignment = .center });
        const names = [_]struct { Act, []const u8, []const u8 }{
            .{ .icloud, "iCloud", "見る・書く" },
            .{ .gview, "Google", "見るだけ・準備なし" },
            .{ .google, "Google", "見る・書く(接続用 ID が要る)" },
            .{ .ics, "ほかのカレンダー", "見るだけ・.ics の URL かファイル" },
        };
        const cw = (w - 32 - 24) / 4;
        for (names, 0..) |n, i| {
            const cx = x + 16 + @as(f32, @floatFromInt(i)) * (cw + 8);
            chip(self, cv, n[0], .{ cx, y + 72, cw, 32 }, n[1], Color.hex(0xffffff).alpha(0.09));
            _ = cv.text(cx + cw / 2, y + 122, 10.5, sub, n[2], .{ .alignment = .center, .max_w = cw });
        }
        if (more) chip(self, cv, .pick, .{ x + w - 80, y + 9, 64, 24 }, "もどる", Color.hex(0xffffff).alpha(0.09));
        return;
    }
    const day = self.sel orelse today();
    const half = w / 2;
    // 見出し
    const head = std.fmt.bufPrint(&b1, "{s}の予定", .{dayName(&b2, day)}) catch "";
    const hw = cv.text(x + 16, y + 26, 13.5, txt, head, .{ .bold = true });
    for (self.file.cals) |k| if (k.w) {
        chip(self, cv, .add, .{ x + 16 + hw + 10, y + 9, 56, 24 }, "＋ 足す", Color.hex(0xffffff).alpha(0.09));
        break;
    };
    chip(self, cv, .pick, .{ x + half + 62, y + 9, 56, 24 }, "つなぐ", Color.hex(0xffffff).alpha(0.06));
    _ = cv.text(x + half + 8, y + 26, 13.5, txt, "この先", .{ .bold = true });
    cv.rect(x + half - 6, y + 16, 1, H - 32, 0.5, Color.hex(0xffffff).alpha(0.08));
    // 右上: いつの予定か・取り直し
    if (self.hit(.sync, 0, .{ x + w - 38, y + 9, 26, 24 })) cv.rect(x + w - 38, y + 9, 26, 24, 9, Color.hex(0xffffff).alpha(0.12));
    _ = cv.text(x + w - 25, y + 26, 13, if (self.fd >= 0) acc else sub, "\u{F0450}", .{ .alignment = .center });
    const err = self.file.@"error";
    const mins = @divFloor(@max(0, std.time.timestamp() - self.file.synced), 60);
    var b3: [64]u8 = undefined;
    const status = if (self.fd >= 0) "取り直しています…" else if (err.len > 0) err else if (mins < 1) "たった今" else if (mins < 60)
        std.fmt.bufPrint(&b3, "{d} 分前", .{@as(u32, @intCast(mins))}) catch ""
    else
        std.fmt.bufPrint(&b3, "{d} 時間前", .{@as(u32, @intCast(@min(@divFloor(mins, 60), 99999)))}) catch "";
    _ = cv.text(x + w - 44, y + 25, 10.5, if (err.len > 0 and self.fd < 0) theme.danger(app) else sub.alpha(0.8), status, .{ .alignment = .right, .max_w = half - 176 });

    const now = std.time.timestamp();
    var total: usize = 0;
    for (self.spans) |sp| total += @intFromBool(sp.a <= day and day <= sp.b);
    self.off = @min(self.off, total -| ROWS);
    var nl: usize = 0;
    var nr: usize = 0;
    for (self.spans, 0..) |sp, i| {
        if (sp.a <= day and day <= sp.b) {
            if (nl >= self.off and nl < self.off + ROWS) row(self, cv, x + 16, y + 38 + @as(f32, @floatFromInt(nl - self.off)) * ROW_H, half - 32, i, null, now);
            nl += 1;
        } else if (sp.a > day and nr < ROWS) {
            row(self, cv, x + half + 8, y + 38 + @as(f32, @floatFromInt(nr)) * ROW_H, half - 24, i, sp.a, now);
            nr += 1;
        }
    }
    if (nl == 0) _ = cv.text(x + 16, y + 56, 12.5, sub, "予定はありません", .{});
    if (nr == 0) _ = cv.text(x + half + 8, y + 56, 12.5, sub, "予定はありません", .{});
    if (nl > ROWS) _ = cv.text(x + half - 16, y + 26, 11, acc.lighten(0.2), std.fmt.bufPrint(&b1, "{d}–{d} / {d} 件", .{ self.off + 1, self.off + ROWS, nl }) catch "", .{ .alignment = .right });
}

/// 1 行(押すと書き換える)。day があれば日付も添える
fn row(self: *Agenda, cv: *gfx.Canvas, x: f32, y: f32, w: f32, i: usize, day: ?i64, now: i64) void {
    const app = self.app;
    const e = &self.file.events[i];
    if (self.hit(.open, i, .{ x - 6, y, w + 6, ROW_H - 2 })) cv.rect(x - 6, y, w + 6, ROW_H - 2, 7, Color.hex(0xffffff).alpha(0.08));
    const over = day == null and e.e <= now and e.e > e.s;
    const live = !e.d and e.s <= now and now < e.e;
    const o: f32 = if (over) 0.45 else 1;
    const base = Color.mix(Color.hex(e.k), Color.hex(0xffffff), 0.15);
    if (live) cv.rect(x - 6, y, w + 6, ROW_H - 2, 7, base.alpha(0.16));
    cv.rect(x, y + 4, 3, ROW_H - 10, 1.5, base.alpha(o));
    var b1: [64]u8 = undefined;
    var b2: [32]u8 = undefined;
    var b3: [8]u8 = undefined;
    var b4: [8]u8 = undefined;
    const when = if (day) |d|
        std.fmt.bufPrint(&b1, "{s} {s}", .{ dayName(&b2, d), if (e.d) "終日" else hm(&b3, e.s) }) catch ""
    else if (e.d) "終日" else std.fmt.bufPrint(&b1, "{s}–{s}", .{ hm(&b3, e.s), hm(&b4, e.e) }) catch "";
    const tw: f32 = if (day != null) 108 else 84;
    _ = cv.text(x + 11, y + 15.5, 11.5, (if (live) base else theme.subtext(app)).alpha(o), when, .{ .max_w = tw });
    const tx = x + 11 + tw + 4;
    const room = w - tw - 15;
    const used = cv.text(tx, y + 16, 12.5, theme.text(app).alpha(o), e.t, .{ .max_w = room, .bold = live });
    if (e.p.len > 0 and room - used > 50) _ = cv.text(tx + used + 8, y + 15.5, 11, theme.subtext(app).alpha(0.8 * o), e.p, .{ .max_w = room - used - 8 });
}
