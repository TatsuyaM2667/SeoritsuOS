// カレンダーの予定(ダッシュボード)。取ってくるのは ame-cal(src/cmd/ame-cal.zig)で、ここは
// ~/.cache/ame-shell/calendar.json を読んで見せるだけ(つながっていなくても、最後に取れた予定が出る)。
const std = @import("std");
const c = @import("../c.zig");
const gfx = @import("../gfx/gfx.zig");
const Color = @import("../gfx/anim.zig").Color;
const theme = @import("../gfx/theme.zig");
const sys = @import("../platform/sys.zig");
const loop = @import("../platform/loop.zig");
const bar = @import("../desktop/bar.zig");
const abi = @import("../widget/widget_abi.zig");
const ical = @import("ame_lib").ical;
const App = @import("../core/app.zig").App;

/// ダッシュボードを開いたとき、これより古ければ取り直す
const STALE_S = 15 * 60;

const Ev = struct { s: i64, e: i64, d: bool, t: []const u8, p: []const u8, k: u32 };
const File = struct { synced: i64 = 0, accounts: u32 = 0, @"error": []const u8 = "", events: []const Ev = &.{} };
/// かかる日(1970-01-01 からの日数、この PC の時刻で。最後の日を含む)
const Span = struct { a: i64, b: i64 };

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

    /// 開いたとき: 覚えている予定を出し、古ければ裏で取り直す
    pub fn refresh(self: *Agenda) void {
        self.sel = null;
        self.off = 0;
        self.load();
        if (self.file.accounts > 0 and std.time.timestamp() - self.file.synced > STALE_S and
            (self.tried_ms == 0 or loop.nowMs() - self.tried_ms > STALE_S * 1000)) self.sync();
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

    fn load(self: *Agenda) void {
        var pb: [600]u8 = undefined;
        const cache = std.posix.getenv("XDG_CACHE_HOME") orelse "";
        const path = (if (cache.len > 0)
            std.fmt.bufPrint(&pb, "{s}/ame-shell/calendar.json", .{cache})
        else
            std.fmt.bufPrint(&pb, "{s}/.cache/ame-shell/calendar.json", .{std.posix.getenv("HOME") orelse ""})) catch return;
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
        self.sel = if (d == today() or d == self.sel) null else d;
    }
};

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

pub const H: f32 = 142;
const ROWS = 4;
const ROW_H: f32 = 24;

/// 予定の札の中身: 左に選んだ日、右にその先。戻り値 = 押せる所(幅 0 = 無い)
pub const Hits = struct { sync: [4]f32 = .{0} ** 4, google: [4]f32 = .{0} ** 4, icloud: [4]f32 = .{0} ** 4 };

pub fn draw(self: *Agenda, cv: *gfx.Canvas, x: f32, y: f32, w: f32, hover: enum { none, sync, google, icloud }) Hits {
    const app = self.app;
    const acc = theme.accent(app);
    const txt = theme.text(app);
    const sub = theme.subtext(app);
    var hits = Hits{};
    var b1: [96]u8 = undefined;
    var b2: [32]u8 = undefined;
    if (self.file.accounts == 0) {
        _ = cv.text(x + w / 2, y + 48, 14, txt, "カレンダーをつなぐと、ここに予定が並びます", .{ .alignment = .center, .bold = true });
        _ = cv.text(x + w / 2, y + 70, 11.5, sub, "予定を読むだけで、書き換えません。合言葉は鍵束に入れます", .{ .alignment = .center });
        hits.google = .{ x + w / 2 - 176, y + 88, 170, 32 };
        hits.icloud = .{ x + w / 2 + 6, y + 88, 170, 32 };
        for ([_][4]f32{ hits.google, hits.icloud }, [_][]const u8{ "Google カレンダー", "iCloud カレンダー" }, [_]bool{ hover == .google, hover == .icloud }) |r, label, hv| {
            cv.rect(r[0], r[1], r[2], r[3], 12, if (hv) acc.alpha(0.35) else Color.hex(0xffffff).alpha(0.09));
            _ = cv.text(r[0] + r[2] / 2, r[1] + 21, 12.5, txt, label, .{ .alignment = .center });
        }
        return hits;
    }
    const day = self.sel orelse today();
    const half = w / 2;
    // 見出し
    const head = std.fmt.bufPrint(&b1, "{s}の予定", .{dayName(&b2, day)}) catch "";
    _ = cv.text(x + 16, y + 26, 13.5, txt, head, .{ .bold = true });
    _ = cv.text(x + half + 8, y + 26, 13.5, txt, "この先", .{ .bold = true });
    cv.rect(x + half - 6, y + 16, 1, H - 32, 0.5, Color.hex(0xffffff).alpha(0.08));
    // 右上: いつの予定か・取り直し
    hits.sync = .{ x + w - 38, y + 9, 26, 24 };
    if (hover == .sync) cv.rect(hits.sync[0], hits.sync[1], 26, 24, 9, Color.hex(0xffffff).alpha(0.12));
    _ = cv.text(x + w - 25, y + 26, 13, if (self.fd >= 0) acc else sub, "\u{F0450}", .{ .alignment = .center });
    const err = self.file.@"error";
    const mins = @divFloor(@max(0, std.time.timestamp() - self.file.synced), 60);
    var b3: [64]u8 = undefined;
    const status = if (self.fd >= 0) "取り直しています…" else if (err.len > 0) err else if (mins < 1) "たった今" else if (mins < 60)
        std.fmt.bufPrint(&b3, "{d} 分前", .{@as(u32, @intCast(mins))}) catch ""
    else
        std.fmt.bufPrint(&b3, "{d} 時間前", .{@as(u32, @intCast(@min(@divFloor(mins, 60), 99999)))}) catch "";
    _ = cv.text(x + w - 44, y + 25, 10.5, if (err.len > 0 and self.fd < 0) theme.danger(app) else sub.alpha(0.8), status, .{ .alignment = .right, .max_w = half - 110 });

    const now = std.time.timestamp();
    var total: usize = 0;
    for (self.spans) |sp| total += @intFromBool(sp.a <= day and day <= sp.b);
    self.off = @min(self.off, total -| ROWS);
    var nl: usize = 0;
    var nr: usize = 0;
    for (self.file.events, self.spans) |*e, sp| {
        if (sp.a <= day and day <= sp.b) {
            if (nl >= self.off and nl < self.off + ROWS) row(self, cv, x + 16, y + 38 + @as(f32, @floatFromInt(nl - self.off)) * ROW_H, half - 32, e, null, now);
            nl += 1;
        } else if (sp.a > day and nr < ROWS) {
            row(self, cv, x + half + 8, y + 38 + @as(f32, @floatFromInt(nr)) * ROW_H, half - 24, e, sp.a, now);
            nr += 1;
        }
    }
    if (nl == 0) _ = cv.text(x + 16, y + 56, 12.5, sub, "予定はありません", .{});
    if (nr == 0) _ = cv.text(x + half + 8, y + 56, 12.5, sub, "予定はありません", .{});
    if (nl > ROWS) _ = cv.text(x + half - 16, y + 26, 11, acc.lighten(0.2), std.fmt.bufPrint(&b1, "{d}–{d} / {d} 件", .{ self.off + 1, self.off + ROWS, nl }) catch "", .{ .alignment = .right });
    return hits;
}

/// 1 行。day があれば日付も添える
fn row(self: *Agenda, cv: *gfx.Canvas, x: f32, y: f32, w: f32, e: *const Ev, day: ?i64, now: i64) void {
    const app = self.app;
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
