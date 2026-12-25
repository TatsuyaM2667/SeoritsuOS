// カレンダーの予定(iCalendar、RFC 5545)と、CalDAV の返事(XML)の読み方。ame-cal が使う。
//
// くり返しの予定は、始まりの日から 1 日ずつ「この日に当たるか」を見て展開する(式を立てるより遅いが、
// 1 件 1 年で 400 回足らず。間違えにくい)。時差の扱いは呼ぶ側の toUnix に任せる。
const std = @import("std");

pub const Civil = struct { days: i64, sec: i64 = 0 };
/// 場所(TZID)の壁の時計 → 世界時の秒。tz: "UTC" = 世界時、null = この PC の場所
pub const ToUnix = *const fn (tz: ?[]const u8, c: Civil) i64;

/// orig = くり返しの中のこの回の、もともとの始まり(書き換えるときに回を指す)。guests = 参加者のいる予定
pub const Event = struct { start: i64, end: i64, all_day: bool, title: []const u8, place: []const u8, orig: i64 = 0, repeat: bool = false, guests: bool = false };

/// 1970-01-01 からの日数(グレゴリオ暦)
pub fn daysFromCivil(y0: i64, m: i64, d: i64) i64 {
    const y = if (m <= 2) y0 - 1 else y0;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const doy = @divFloor(153 * (m + @as(i64, if (m > 2) -3 else 9)) + 2, 5) + d - 1;
    return era * 146097 + yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy - 719468;
}

pub const Ymd = struct { y: i64, m: i64, d: i64 };
pub fn civilFromDays(z0: i64) Ymd {
    const z = z0 + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const m = if (mp < 10) mp + 3 else mp - 9;
    return .{ .y = yoe + era * 400 + @as(i64, if (m <= 2) 1 else 0), .m = m, .d = doy - @divFloor(153 * mp + 2, 5) + 1 };
}

/// 曜日(0 = 日)
fn dow(days: i64) i64 {
    return @mod(days + 4, 7);
}
fn monthLen(y: i64, m: i64) i64 {
    return daysFromCivil(if (m == 12) y + 1 else y, if (m == 12) 1 else m + 1, 1) - daysFromCivil(y, m, 1);
}

pub const Stamp = struct { c: Civil, tz: ?[]const u8, date_only: bool };

fn int(s: []const u8) ?i64 {
    return std.fmt.parseInt(i64, s, 10) catch null;
}

/// 20261224 / 20261224T093000 / 20261224T003000Z
fn stamp(v: []const u8, tzid: ?[]const u8) ?Stamp {
    if (v.len < 8) return null;
    const y = int(v[0..4]) orelse return null;
    const m = int(v[4..6]) orelse return null;
    const d = int(v[6..8]) orelse return null;
    if (y < 1 or m < 1 or m > 12 or d < 1 or d > 31) return null;
    var s = Stamp{ .c = .{ .days = daysFromCivil(y, m, d) }, .tz = tzid, .date_only = true };
    if (v.len < 15 or v[8] != 'T') return s;
    const h = int(v[9..11]) orelse return null;
    const mi = int(v[11..13]) orelse return null;
    const se = int(v[13..15]) orelse return null;
    if (h < 0 or h > 24 or mi < 0 or mi > 59 or se < 0 or se > 60) return null;
    s.c.sec = h * 3600 + mi * 60 + se;
    s.date_only = false;
    if (v.len > 15 and v[15] == 'Z') s.tz = "UTC";
    return s;
}

/// 2026-12-24 / 2026-12-24T09:30(この PC の時刻)
pub fn localStamp(s: []const u8) ?Stamp {
    var b: [15]u8 = "00000000T000000".*;
    if ((s.len != 10 and s.len != 16) or s[4] != '-' or s[7] != '-') return null;
    @memcpy(b[0..4], s[0..4]);
    @memcpy(b[4..6], s[5..7]);
    @memcpy(b[6..8], s[8..10]);
    if (s.len == 10) return stamp(b[0..8], null);
    if (s[10] != 'T' or s[13] != ':') return null;
    @memcpy(b[9..11], s[11..13]);
    @memcpy(b[11..13], s[14..16]);
    return stamp(&b, null);
}

/// PT1H30M・P1D・P2W → 秒
fn duration(v: []const u8) i64 {
    var total: i64 = 0;
    var n: i64 = 0;
    for (v) |ch| switch (ch) {
        '0'...'9' => n = @min(n * 10 + (ch - '0'), 1 << 32),
        'W', 'D', 'H', 'M', 'S' => {
            total += n * @as(i64, switch (ch) {
                'W' => 604800,
                'D' => 86400,
                'H' => 3600,
                'M' => 60,
                else => 1,
            });
            n = 0;
        },
        else => {},
    };
    return if (v.len > 0 and v[0] == '-') 0 else total;
}

const Prop = struct { name: []const u8, tzid: ?[]const u8, value: []const u8 };

fn prop(line: []const u8) ?Prop {
    var quoted = false;
    const colon = for (line, 0..) |ch, i| {
        if (ch == '"') quoted = !quoted;
        if (ch == ':' and !quoted) break i;
    } else return null;
    const head = line[0..colon];
    const semi = std.mem.indexOfScalar(u8, head, ';') orelse head.len;
    var p = Prop{ .name = head[0..semi], .tzid = null, .value = line[colon + 1 ..] };
    var it = std.mem.splitScalar(u8, head[semi..], ';');
    while (it.next()) |x| if (std.ascii.startsWithIgnoreCase(x, "TZID=")) {
        p.tzid = std.mem.trim(u8, x[5..], "\"");
    };
    return p;
}

/// \n・\,・\;・\\ を戻す(改行は空白に)
fn text(a: std.mem.Allocator, v: []const u8) ![]const u8 {
    var o = try std.ArrayList(u8).initCapacity(a, v.len);
    var i: usize = 0;
    while (i < v.len) : (i += 1) {
        var ch = v[i];
        if (ch == '\\' and i + 1 < v.len) {
            i += 1;
            ch = if (v[i] == 'n' or v[i] == 'N') ' ' else v[i];
        }
        o.appendAssumeCapacity(if (ch < 0x20) ' ' else ch);
    }
    return o.items;
}

const Freq = enum { DAILY, WEEKLY, MONTHLY, YEARLY };
const Rule = struct {
    freq: Freq = .DAILY,
    interval: i64 = 1,
    count: ?i64 = null,
    until: ?Stamp = null,
    wkst: i64 = 1,
    months: u16 = 0,
    mdays: [31]i64 = undefined,
    n_mdays: usize = 0,
    /// 曜日と「何番目」(0 = 毎回、-1 = 最後)
    wdays: [32]struct { w: i64, n: i64 } = undefined,
    n_wdays: usize = 0,
    setpos: [16]i64 = undefined,
    n_setpos: usize = 0,

    fn weekday(s: []const u8) ?i64 {
        for ([_][]const u8{ "SU", "MO", "TU", "WE", "TH", "FR", "SA" }, 0..) |n, i| if (std.mem.eql(u8, s, n)) return @intCast(i);
        return null;
    }

    /// 読めない決まり(時間ごと・週の番号など)は null = 初回だけ出す
    fn parse(v: []const u8, tz: ?[]const u8) ?Rule {
        var r = Rule{};
        var has_freq = false;
        var it = std.mem.splitScalar(u8, v, ';');
        while (it.next()) |kv| {
            const e = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
            const k = kv[0..e];
            const x = kv[e + 1 ..];
            const eq = std.mem.eql;
            if (eq(u8, k, "FREQ")) {
                r.freq = std.meta.stringToEnum(Freq, x) orelse return null;
                has_freq = true;
            } else if (eq(u8, k, "INTERVAL")) {
                r.interval = @max(1, int(x) orelse 1);
            } else if (eq(u8, k, "COUNT")) {
                r.count = int(x);
            } else if (eq(u8, k, "UNTIL")) {
                r.until = stamp(x, tz);
            } else if (eq(u8, k, "WKST")) {
                r.wkst = weekday(x) orelse 1;
            } else if (eq(u8, k, "BYMONTH") or eq(u8, k, "BYMONTHDAY") or eq(u8, k, "BYSETPOS") or eq(u8, k, "BYDAY")) {
                var li = std.mem.splitScalar(u8, x, ',');
                while (li.next()) |s| {
                    if (eq(u8, k, "BYDAY")) {
                        if (s.len < 2 or r.n_wdays == r.wdays.len) return null;
                        const num = std.mem.trimLeft(u8, s[0 .. s.len - 2], "+");
                        r.wdays[r.n_wdays] = .{ .w = weekday(s[s.len - 2 ..]) orelse return null, .n = if (num.len == 0) 0 else int(num) orelse return null };
                        r.n_wdays += 1;
                        continue;
                    }
                    const n = int(s) orelse return null;
                    if (eq(u8, k, "BYMONTH")) {
                        if (n < 1 or n > 12) return null;
                        r.months |= @as(u16, 1) << @intCast(n);
                    } else if (eq(u8, k, "BYMONTHDAY")) {
                        if (r.n_mdays == r.mdays.len) return null;
                        r.mdays[r.n_mdays] = n;
                        r.n_mdays += 1;
                    } else {
                        if (r.n_setpos == r.setpos.len) return null;
                        r.setpos[r.n_setpos] = n;
                        r.n_setpos += 1;
                    }
                }
            } else return null;
        }
        return if (has_freq) r else null;
    }

    /// BYSETPOS を除いて、この日が当たるか。s0 = 始まりの日
    fn day(r: *const Rule, s0: i64, d: i64) bool {
        const a = civilFromDays(s0);
        const b = civilFromDays(d);
        const step = switch (r.freq) {
            .DAILY => d - s0,
            .WEEKLY => @divFloor(d - @mod(dow(d) - r.wkst, 7) - (s0 - @mod(dow(s0) - r.wkst, 7)), 7),
            .MONTHLY => (b.y - a.y) * 12 + b.m - a.m,
            .YEARLY => b.y - a.y,
        };
        if (@mod(step, r.interval) != 0) return false;
        if (r.months != 0) {
            if (r.months >> @intCast(b.m) & 1 == 0) return false;
        } else if (r.freq == .YEARLY and r.n_wdays == 0 and b.m != a.m) return false;
        if (r.n_mdays > 0) {
            const len = monthLen(b.y, b.m);
            for (r.mdays[0..r.n_mdays]) |n| {
                if ((if (n < 0) len + 1 + n else n) == b.d) break;
            } else return false;
        }
        if (r.n_wdays > 0) {
            // 「何番目」を数える範囲: 月の中(月の指定が無い毎年の決まりだけは、年の中)
            const yearly = r.freq == .YEARLY and r.months == 0;
            const first = if (yearly) daysFromCivil(b.y, 1, 1) else daysFromCivil(b.y, b.m, 1);
            const next = if (yearly) daysFromCivil(b.y + 1, 1, 1) else first + monthLen(b.y, b.m);
            for (r.wdays[0..r.n_wdays]) |w| {
                if (w.w != dow(d)) continue;
                if (w.n == 0 or r.freq == .DAILY or r.freq == .WEEKLY) break;
                if (w.n > 0 and @divFloor(d - first, 7) + 1 == w.n) break;
                if (w.n < 0 and @divFloor(next - 1 - d, 7) + 1 == -w.n) break;
            } else return false;
        } else if (r.freq == .WEEKLY) {
            if (dow(d) != dow(s0)) return false;
        } else if (r.n_mdays == 0 and (r.freq == .MONTHLY or r.freq == .YEARLY)) {
            if (b.d != a.d) return false;
        }
        return true;
    }

    fn matches(r: *const Rule, s0: i64, d: i64) bool {
        if (!r.day(s0, d)) return false;
        if (r.n_setpos == 0) return true;
        // shortcut: 「組の中の何番目」は月の中で数える。週・年の組が要るようになったら範囲を分ける
        const b = civilFromDays(d);
        const first = d - b.d + 1;
        var before: i64 = 0;
        var total: i64 = 0;
        var x = first;
        while (x < first + monthLen(b.y, b.m)) : (x += 1) if (r.day(s0, x)) {
            total += 1;
            if (x <= d) before += 1;
        };
        for (r.setpos[0..r.n_setpos]) |n| if ((if (n < 0) total + 1 + n else n) == before) return true;
        return false;
    }
};

const Raw = struct {
    uid: []const u8 = "",
    title: []const u8 = "",
    place: []const u8 = "",
    start: ?Stamp = null,
    end: ?Stamp = null,
    dur: ?i64 = null,
    rule: ?[]const u8 = null,
    recur_id: ?Stamp = null,
    cancelled: bool = false,
    guests: bool = false,
    /// BEGIN と END の行(unfold した中の番号)
    first: usize = 0,
    last: usize = 0,
    ex: std.ArrayListUnmanaged(Stamp) = .{},
};

/// 折り返し(改行 + 空白)をつなぐ。改行は \n だけにする
fn unfold(a: std.mem.Allocator, ics: []const u8) ![]const u8 {
    var flat = try std.ArrayList(u8).initCapacity(a, ics.len);
    var i: usize = 0;
    while (i < ics.len) : (i += 1) {
        if (ics[i] == '\r') continue;
        if (ics[i] == '\n' and i + 1 < ics.len and (ics[i + 1] == ' ' or ics[i + 1] == '\t')) {
            i += 1;
            continue;
        }
        flat.appendAssumeCapacity(ics[i]);
    }
    return flat.items;
}

fn parse(a: std.mem.Allocator, flat: []const u8) ![]Raw {
    var raws = std.ArrayList(Raw).init(a);
    var cur: ?Raw = null;
    var nested: usize = 0; // 予定の中の別の組(VALARM など)は読まない
    var it = std.mem.splitScalar(u8, flat, '\n');
    var no: usize = 0;
    while (it.next()) |line| : (no += 1) {
        const p = prop(line) orelse continue;
        const eq = std.ascii.eqlIgnoreCase;
        if (eq(p.name, "BEGIN")) {
            if (cur != null) nested += 1 else if (eq(p.value, "VEVENT")) cur = .{ .first = no };
            continue;
        }
        if (eq(p.name, "END")) {
            if (nested > 0) nested -= 1 else if (cur) |*r| {
                r.last = no;
                try raws.append(r.*);
                cur = null;
            }
            continue;
        }
        if (cur == null or nested > 0) continue;
        const r = &cur.?;
        if (eq(p.name, "UID")) r.uid = p.value;
        if (eq(p.name, "SUMMARY")) r.title = try text(a, p.value);
        if (eq(p.name, "LOCATION")) r.place = try text(a, p.value);
        if (eq(p.name, "DTSTART")) r.start = stamp(p.value, p.tzid);
        if (eq(p.name, "DTEND")) r.end = stamp(p.value, p.tzid);
        if (eq(p.name, "DURATION")) r.dur = duration(p.value);
        if (eq(p.name, "RRULE")) r.rule = p.value;
        if (eq(p.name, "RECURRENCE-ID")) r.recur_id = stamp(p.value, p.tzid);
        if (eq(p.name, "STATUS")) r.cancelled = eq(p.value, "CANCELLED");
        if (eq(p.name, "ATTENDEE")) r.guests = true;
        if (eq(p.name, "EXDATE")) {
            var ei = std.mem.splitScalar(u8, p.value, ',');
            while (ei.next()) |x| if (stamp(x, p.tzid)) |s| try r.ex.append(a, s);
        }
    }
    return raws.items;
}

/// ics の中の予定のうち、[from, to) にかかるものを out へ足す(文字は a に写す)
pub fn expand(a: std.mem.Allocator, ics: []const u8, from: i64, to: i64, toUnix: ToUnix, out: *std.ArrayList(Event)) !void {
    const raws = try parse(a, try unfold(a, ics));
    for (raws) |*r| {
        const s = r.start orelse continue;
        if (r.cancelled) continue;
        // 長さ: 終日は日数で数える(夏時間の切り替わる日でもずれないように)
        const span_days: i64 = if (!s.date_only) 0 else if (r.end) |e| @max(1, e.c.days - s.c.days) else if (r.dur) |d| @max(1, @divFloor(d, 86400)) else 1;
        const first = toUnix(s.tz, s.c);
        const span: i64 = if (r.end) |e| @max(0, toUnix(e.tz, e.c) - first) else r.dur orelse 0;
        const rule = if (r.recur_id == null) (if (r.rule) |v| Rule.parse(v, s.tz) else null) else null;
        const until: ?i64 = if (rule) |ru| (if (ru.until) |u| toUnix(if (u.date_only) s.tz else u.tz, if (u.date_only) .{ .days = u.c.days, .sec = 86399 } else u.c) else null) else null;
        var n: i64 = 0;
        var d = s.c.days;
        while (true) : (d += 1) {
            const hit = d == s.c.days or (rule != null and rule.?.matches(s.c.days, d));
            const t = if (hit or rule == null) toUnix(s.tz, .{ .days = d, .sec = s.c.sec }) else 0;
            if (hit) {
                if (t >= to or (until != null and t > until.?)) break;
                n += 1;
                if (rule != null and rule.?.count != null and n > rule.?.count.?) break;
                const end = if (s.date_only) toUnix(s.tz, .{ .days = d + span_days }) else t + span;
                if ((end > from or (end == t and t >= from)) and !skipped(raws, r, t, toUnix)) {
                    try out.append(.{ .start = t, .end = end, .all_day = s.date_only, .title = r.title, .place = r.place, .orig = if (r.recur_id) |x| toUnix(x.tz, x.c) else t, .repeat = r.rule != null or r.recur_id != null, .guests = r.guests });
                }
            }
            if (rule == null or (d + 1) * 86400 > to + 2 * 86400) break;
        }
    }
}

/// この回が消されている(EXDATE)・別の回に置き換えられている(RECURRENCE-ID)
fn skipped(all: []const Raw, r: *const Raw, t: i64, toUnix: ToUnix) bool {
    if (r.recur_id != null) return false;
    for (r.ex.items) |x| if (toUnix(x.tz, x.c) == t) return true;
    for (all) |*o| if (o.recur_id) |x| {
        if (std.mem.eql(u8, o.uid, r.uid) and toUnix(x.tz, x.c) == t) return true;
    };
    return false;
}

// ---------------------------------------------------------------------------
// 書き換え。知らない項目(通知・説明・参加者など)には触らず、変わった行だけを差し替える
// ---------------------------------------------------------------------------

/// ame-cal write への頼み(JSON)。a = つなぎ先、u = 足すときはカレンダー・ほかは予定の URL、g = 版(ETag)、
/// o = くり返しのこの回のもともとの始まり、all = くり返しの全部。null = 変えない。
/// from・to = この PC の時刻の「2026-12-25T10:00」、終日は「2026-12-25」(to = 最後の日)
pub const Write = struct { op: enum { add, edit, del }, a: []const u8, u: []const u8, g: []const u8 = "", o: i64 = 0, all: bool = false, t: ?[]const u8 = null, p: ?[]const u8 = null, from: ?[]const u8 = null, to: ?[]const u8 = null };

/// days = 終日(始まりの日と、終わりの次の日)、time = 始まりと終わり(世界時の秒)
pub const When = union(enum) { days: [2]i64, time: [2]i64 };
/// 書きたい中身。null = 変えない(元の行に触らない)
pub const Draft = struct { title: ?[]const u8 = null, place: ?[]const u8 = null, when: ?When = null };

const Out = struct {
    b: std.ArrayList(u8),

    /// 1 行。75 バイトごとに折り返す(文字の途中では切らない)
    fn line(o: *Out, s: []const u8) !void {
        var r = s;
        var room: usize = 75;
        while (r.len > room) {
            var n = room;
            while (n > 1 and r[n] & 0xC0 == 0x80) n -= 1;
            try o.b.appendSlice(r[0..n]);
            try o.b.appendSlice("\r\n ");
            r = r[n..];
            room = 74;
        }
        try o.b.appendSlice(r);
        try o.b.appendSlice("\r\n");
    }
    fn print(o: *Out, comptime fmt: []const u8, args: anytype) !void {
        try o.line(try std.fmt.allocPrint(o.b.allocator, fmt, args));
    }
    fn textLine(o: *Out, name: []const u8, v: []const u8) !void {
        var e = std.ArrayList(u8).init(o.b.allocator);
        for (v) |ch| switch (ch) {
            '\n' => try e.appendSlice("\\n"),
            '\\', ',', ';' => try e.appendSlice(&.{ '\\', ch }),
            else => if (ch >= 0x20) try e.append(ch),
        };
        if (e.items.len > 0) try o.print("{s}:{s}", .{ name, e.items });
    }
    fn times(o: *Out, w: When) !void {
        const a = o.b.allocator;
        switch (w) {
            .days => |x| {
                try o.print("DTSTART;VALUE=DATE:{s}", .{try dateText(a, x[0])});
                try o.print("DTEND;VALUE=DATE:{s}", .{try dateText(a, @max(x[1], x[0] + 1))});
            },
            .time => |x| {
                try o.print("DTSTART:{s}", .{try utcText(a, x[0])});
                try o.print("DTEND:{s}", .{try utcText(a, @max(x[1], x[0]))});
            },
        }
    }
};

fn dateText(a: std.mem.Allocator, days: i64) ![]const u8 {
    const d = civilFromDays(days);
    return std.fmt.allocPrint(a, "{d:0>4}{d:0>2}{d:0>2}", .{ @as(u32, @intCast(d.y)), @as(u32, @intCast(d.m)), @as(u32, @intCast(d.d)) });
}
fn clockText(a: std.mem.Allocator, c: Civil) ![]const u8 {
    const s: u32 = @intCast(c.sec);
    return std.fmt.allocPrint(a, "{s}T{d:0>2}{d:0>2}{d:0>2}", .{ try dateText(a, c.days), s / 3600, s / 60 % 60, s % 60 });
}
/// 世界時の秒 → 20261224T093000Z
pub fn utcText(a: std.mem.Allocator, t: i64) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}Z", .{try clockText(a, .{ .days = @divFloor(t, 86400), .sec = @mod(t, 86400) })});
}

/// 新しい予定 1 件
pub fn create(a: std.mem.Allocator, uid: []const u8, now: i64, d: Draft) ![]const u8 {
    var o = Out{ .b = std.ArrayList(u8).init(a) };
    try o.b.appendSlice("BEGIN:VCALENDAR\r\nVERSION:2.0\r\nPRODID:-//ame-shell//ame-cal//JA\r\nBEGIN:VEVENT\r\n");
    try o.print("UID:{s}", .{uid});
    try o.print("DTSTAMP:{s}", .{try utcText(a, now)});
    try o.times(d.when orelse return error.NoTime);
    try o.textLine("SUMMARY", d.title orelse "");
    try o.textLine("LOCATION", d.place orelse "");
    try o.b.appendSlice("END:VEVENT\r\nEND:VCALENDAR\r\n");
    return o.b.items;
}

/// くり返しの「この回」(もともとの始まり = orig)の、元の予定の場所での日と時刻
fn civilOf(s: Stamp, orig: i64, toUnix: ToUnix) !Civil {
    var d = @divFloor(orig, 86400) - 2;
    const end = d + 5;
    while (d < end) : (d += 1) {
        const x = Civil{ .days = d, .sec = s.c.sec };
        if (toUnix(s.tz, x) == orig) return x;
    }
    return error.NotFound;
}

/// 「この回」を、元の予定と同じ書き方で指す行
fn occurrence(a: std.mem.Allocator, name: []const u8, s: Stamp, orig: i64, toUnix: ToUnix) ![]const u8 {
    const c = try civilOf(s, orig, toUnix);
    if (s.date_only) return std.fmt.allocPrint(a, "{s};VALUE=DATE:{s}", .{ name, try dateText(a, c.days) });
    const t = try clockText(a, c);
    const tz = s.tz orelse return std.fmt.allocPrint(a, "{s}:{s}", .{ name, t });
    if (std.mem.eql(u8, tz, "UTC")) return std.fmt.allocPrint(a, "{s}:{s}Z", .{ name, t });
    const q = if (std.mem.indexOfAny(u8, tz, ":;,") != null) "\"" else "";
    return std.fmt.allocPrint(a, "{s};TZID={s}{s}{s}:{s}", .{ name, q, tz, q, t });
}

const Picked = struct { lines: []const []const u8, raws: []Raw, master: ?*Raw, moved: ?*Raw };

/// 書き換える相手を探す。moved = この回だけ前に動かしてあったもの
fn pick(a: std.mem.Allocator, ics: []const u8, orig: i64, toUnix: ToUnix) !Picked {
    const flat = try unfold(a, ics);
    var lines = std.ArrayList([]const u8).init(a);
    var it = std.mem.splitScalar(u8, flat, '\n');
    while (it.next()) |l| try lines.append(l);
    var p = Picked{ .lines = lines.items, .raws = try parse(a, flat), .master = null, .moved = null };
    for (p.raws) |*r| if (r.recur_id) |x| {
        if (toUnix(x.tz, x.c) == orig) p.moved = r;
    } else if (r.start != null) {
        p.master = r;
    };
    return p;
}

/// 1 件の予定を写す。d があれば中身を差し替え、once があればくり返しの行を外して「この回」にする
fn copyEvent(o: *Out, lines: []const []const u8, r: *const Raw, d: Draft, once: ?[]const u8, extra: ?[]const u8, now: i64) !void {
    const a = o.b.allocator;
    const eq = std.ascii.eqlIgnoreCase;
    var rest = Out{ .b = std.ArrayList(u8).init(a) };
    var seq: i64 = 0;
    var nested: usize = 0;
    for (lines[r.first + 1 .. r.last]) |l| {
        const p = prop(l) orelse continue;
        if (eq(p.name, "END")) nested -|= 1 else if (eq(p.name, "BEGIN")) nested += 1 else if (nested == 0) {
            if (eq(p.name, "SEQUENCE")) {
                seq = int(p.value) orelse 0;
                continue;
            }
            if (eq(p.name, "DTSTAMP") or eq(p.name, "LAST-MODIFIED")) continue;
            if (d.when != null and (eq(p.name, "DTSTART") or eq(p.name, "DTEND") or eq(p.name, "DURATION"))) continue;
            if (d.title != null and eq(p.name, "SUMMARY")) continue;
            if (d.place != null and eq(p.name, "LOCATION")) continue;
            if (once != null) {
                if (eq(p.name, "RRULE") or eq(p.name, "RDATE") or eq(p.name, "EXRULE") or eq(p.name, "EXDATE")) continue;
            }
        }
        try rest.line(l);
    }
    // 項目は中の組(VALARM など)より前に書く決まりなので、変えた分は先頭に置く
    try o.line(lines[r.first]);
    if (once) |x| try o.line(x);
    if (extra) |x| try o.line(x);
    try o.print("DTSTAMP:{s}", .{try utcText(a, now)});
    try o.print("LAST-MODIFIED:{s}", .{try utcText(a, now)});
    try o.print("SEQUENCE:{d}", .{@as(u64, @intCast(@max(0, @min(seq, 1 << 30)))) + 1});
    if (d.when) |x| try o.times(x);
    if (d.title) |x| try o.textLine("SUMMARY", x);
    if (d.place) |x| try o.textLine("LOCATION", x);
    try o.b.appendSlice(rest.b.items);
    try o.line(lines[r.last]);
}

/// 予定を変える。くり返しの予定は「この回」だけを、別の予定として書き足す
pub fn edit(a: std.mem.Allocator, ics: []const u8, orig: i64, d: Draft, now: i64, toUnix: ToUnix) ![]const u8 {
    const p = try pick(a, ics, orig, toUnix);
    const hit = p.moved orelse p.master orelse return error.NotFound;
    const split = p.moved == null and hit.rule != null;
    var o = Out{ .b = std.ArrayList(u8).init(a) };
    for (p.lines, 0..) |l, i| {
        if (split and i == hit.last) {
            try o.line(l);
            var x = d;
            const s = hit.start.?;
            // 時刻を変えないときも、この回の時刻を書く(元の行は初回の時刻なので)
            if (x.when == null) x.when = if (s.date_only) blk: {
                const c = try civilOf(s, orig, toUnix);
                break :blk .{ .days = .{ c.days, c.days + if (hit.end) |e| e.c.days - s.c.days else @divFloor(hit.dur orelse 0, 86400) } };
            } else .{ .time = .{ orig, orig + if (hit.end) |e| toUnix(e.tz, e.c) - toUnix(s.tz, s.c) else hit.dur orelse 0 } };
            try copyEvent(&o, p.lines, hit, x, try occurrence(a, "RECURRENCE-ID", s, orig, toUnix), null, now);
        } else if (!split and i == hit.first) {
            try copyEvent(&o, p.lines, hit, d, null, null, now);
        } else if ((split or i < hit.first or i > hit.last) and l.len > 0) try o.line(l);
    }
    return o.b.items;
}

/// 予定を消す。null = 残るものが無いので、ファイルごと消してよい。all = くり返しの全部
pub fn remove(a: std.mem.Allocator, ics: []const u8, orig: i64, all: bool, now: i64, toUnix: ToUnix) !?[]const u8 {
    if (all) return null;
    const p = try pick(a, ics, orig, toUnix);
    const m: ?*Raw = if (p.master) |x| (if (x.rule != null) x else null) else null;
    if (m == null and (p.moved == null or p.raws.len == 1)) return null;
    var o = Out{ .b = std.ArrayList(u8).init(a) };
    for (p.lines, 0..) |l, i| {
        if (p.moved) |x| if (i >= x.first and i <= x.last) continue;
        if (m) |x| if (i >= x.first and i <= x.last) {
            if (i == x.first) try copyEvent(&o, p.lines, x, .{}, null, try occurrence(a, "EXDATE", x.start.?, orig, toUnix), now);
            continue;
        };
        if (l.len > 0) try o.line(l);
    }
    return o.b.items;
}

/// 「10:00-11:30」「9時半〜10時」「1030」などの時刻 → 始まりと終わり(分)。終わりが無ければ 1 時間後
pub fn clockRange(s: []const u8) ?[2]u16 {
    var nums: [2]?u16 = .{ null, null };
    var k: usize = 0;
    var h: ?u16 = null; // 今読んでいる側の時
    var n: ?u16 = null;
    var digits: usize = 0;
    var u = (std.unicode.Utf8View.init(s) catch return null).iterator();
    while (true) {
        const cp = u.nextCodepoint();
        const ch: u21 = cp orelse '-';
        const v: ?u16 = switch (ch) {
            '0'...'9' => @intCast(ch - '0'),
            '０'...'９' => @intCast(ch - '０'),
            else => null,
        };
        if (v) |x| {
            if (digits == 4) return null;
            n = (n orelse 0) * 10 + x;
            digits += 1;
            continue;
        }
        switch (ch) {
            ' ', '　' => continue,
            ':', '：', '時' => {
                if (h != null or n == null or digits > 2) return null;
                h = n;
            },
            '半' => {
                if (h == null or n != null) return null;
                n = 30;
                digits = 2;
                continue;
            },
            '分' => continue,
            '-', '~', '〜', '～', '－', 'ー', '–' => {
                const last = cp == null;
                if (n == null and h == null) {
                    if (last and k == 1) break;
                    return null;
                }
                var hh = h orelse n.?;
                var mm: u16 = if (h != null) n orelse 0 else 0;
                if (h == null and digits > 2) {
                    hh = n.? / 100;
                    mm = n.? % 100;
                }
                if (hh > 24 or mm > 59 or hh * 60 + mm > 1440 or k == 2) return null;
                nums[k] = hh * 60 + mm;
                k += 1;
                h = null;
                if (last) break;
            },
            else => return null,
        }
        n = null;
        digits = 0;
    }
    const a = nums[0] orelse return null;
    if (a == 1440) return null;
    return .{ a, nums[1] orelse @min(a + 60, 1440) };
}
// ---------------------------------------------------------------------------
// CalDAV の返事(XML)
// ---------------------------------------------------------------------------

pub const Elem = struct { attrs: []const u8, inner: []const u8, next: usize };

/// from より後の、名前(接頭辞を除く)が name の最初の要素。同じ名前の入れ子は無い前提(CalDAV の使う要素はどれもそう)
pub fn elem(xml: []const u8, from: usize, name: []const u8) ?Elem {
    var i = from;
    while (std.mem.indexOfScalarPos(u8, xml, i, '<')) |lt| {
        if (std.mem.startsWith(u8, xml[lt..], "<![CDATA[")) {
            i = (std.mem.indexOfPos(u8, xml, lt, "]]>") orelse return null) + 3;
            continue;
        }
        const gt = std.mem.indexOfScalarPos(u8, xml, lt, '>') orelse return null;
        i = gt + 1;
        const tag = xml[lt + 1 .. gt];
        if (tag.len == 0 or tag[0] == '/' or tag[0] == '?' or tag[0] == '!') continue;
        const full = tag[0 .. std.mem.indexOfAny(u8, tag, " \t\r\n/") orelse tag.len];
        const local = if (std.mem.indexOfScalar(u8, full, ':')) |c| full[c + 1 ..] else full;
        if (!std.mem.eql(u8, local, name)) continue;
        if (tag[tag.len - 1] == '/') return .{ .attrs = tag[full.len..], .inner = "", .next = i };
        var j = i;
        while (std.mem.indexOfPos(u8, xml, j, "</")) |e| {
            const after = xml[e + 2 ..];
            if (std.mem.startsWith(u8, after, full) and after.len > full.len and (after[full.len] == '>' or after[full.len] == ' ')) return .{ .attrs = tag[full.len..], .inner = xml[i..e], .next = e };
            j = e + 2;
        }
        return null;
    }
    return null;
}

/// &amp; などと CDATA を戻す
pub fn unescape(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    var o = try std.ArrayList(u8).initCapacity(a, s.len);
    var i: usize = 0;
    next: while (i < s.len) {
        const r = s[i..];
        if (std.mem.startsWith(u8, r, "<![CDATA[")) {
            const e = std.mem.indexOf(u8, r, "]]>") orelse r.len;
            o.appendSliceAssumeCapacity(r[9..e]);
            i += @min(e + 3, r.len);
            continue;
        }
        if (r[0] == '&') {
            for ([_]struct { []const u8, u8 }{ .{ "&amp;", '&' }, .{ "&lt;", '<' }, .{ "&gt;", '>' }, .{ "&quot;", '"' }, .{ "&apos;", '\'' } }) |x| if (std.mem.startsWith(u8, r, x[0])) {
                o.appendAssumeCapacity(x[1]);
                i += x[0].len;
                continue :next;
            };
            if (r.len > 3 and r[1] == '#') if (std.mem.indexOfScalar(u8, r[0..@min(r.len, 12)], ';')) |e| {
                const hex = r[2] == 'x' or r[2] == 'X';
                const cp = std.fmt.parseInt(u21, r[if (hex) 3 else 2..e], if (hex) 16 else 10) catch 0xfffd;
                var b: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &b) catch 0;
                o.appendSliceAssumeCapacity(b[0..n]);
                i += e + 1;
                continue;
            };
        }
        o.appendAssumeCapacity(r[0]);
        i += 1;
    }
    return o.items;
}

// ---------------------------------------------------------------------------

/// 試験用: この PC = 日本、New York = −5 時間(夏時間なし)
fn testUnix(tz: ?[]const u8, c: Civil) i64 {
    const off: i64 = if (tz == null or std.mem.eql(u8, tz.?, "Asia/Tokyo")) 9 else if (std.mem.eql(u8, tz.?, "UTC")) 0 else -5;
    return c.days * 86400 + c.sec - off * 3600;
}

fn testDays(a: std.mem.Allocator, comptime body: []const u8, y: i64, months: i64) ![]const u8 {
    var ev = std.ArrayList(Event).init(a);
    try expand(a, "BEGIN:VCALENDAR\r\n" ++ body ++ "END:VCALENDAR\r\n", testUnix(null, .{ .days = daysFromCivil(y, 1, 1) }), testUnix(null, .{ .days = daysFromCivil(y, months + 1, 1) }), testUnix, &ev);
    std.mem.sort(Event, ev.items, {}, struct {
        fn f(_: void, x: Event, z: Event) bool {
            return x.start < z.start;
        }
    }.f);
    var o = std.ArrayList(u8).init(a);
    for (ev.items) |e| {
        const c = civilFromDays(@divFloor(e.start + 9 * 3600, 86400));
        try o.writer().print("{d}/{d} ", .{ @as(u8, @intCast(c.m)), @as(u8, @intCast(c.d)) });
    }
    return std.mem.trimRight(u8, o.items, " ");
}

test "日付の往復" {
    try std.testing.expectEqual(@as(i64, 0), daysFromCivil(1970, 1, 1));
    try std.testing.expectEqual(@as(i64, 4), dow(daysFromCivil(2026, 12, 24)));
    var d: i64 = -200000;
    while (d < 200000) : (d += 97) {
        const c = civilFromDays(d);
        try std.testing.expectEqual(d, daysFromCivil(c.y, c.m, c.d));
    }
}

test "予定の読み取り: 折り返し・逃がし・中の組・時差" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ev = std.ArrayList(Event).init(a);
    try expand(a, "BEGIN:VEVENT\r\nUID:1\r\nSUMMARY:会議\\, 第 2\r\n  回\r\nLOCATION:本社\\n3F\r\nDTSTART;TZID=\"America/New_York\":20261223T200000\r\nDURATION:PT1H30M\r\nBEGIN:VALARM\r\nSUMMARY:通知\r\nDURATION:PT5M\r\nEND:VALARM\r\nEND:VEVENT\r\n" ++
        "BEGIN:VEVENT\r\nUID:2\r\nSUMMARY:休み\r\nDTSTART;VALUE=DATE:20261224\r\nDTEND;VALUE=DATE:20261226\r\nEND:VEVENT\r\n" ++
        "BEGIN:VEVENT\r\nUID:3\r\nSUMMARY:取り消し\r\nSTATUS:CANCELLED\r\nDTSTART:20261224T000000Z\r\nEND:VEVENT\r\nBEGIN:VEVENT\r\nDTSTART:こわれた\r\nEND:VEVENT\r\n", 0, 1 << 40, testUnix, &ev);
    try std.testing.expectEqual(@as(usize, 2), ev.items.len);
    try std.testing.expectEqualStrings("会議, 第 2 回", ev.items[0].title);
    try std.testing.expectEqualStrings("本社 3F", ev.items[0].place);
    try std.testing.expectEqual(testUnix("UTC", .{ .days = daysFromCivil(2026, 12, 24), .sec = 3600 }), ev.items[0].start);
    try std.testing.expectEqual(@as(i64, 5400), ev.items[0].end - ev.items[0].start);
    try std.testing.expect(ev.items[1].all_day);
    try std.testing.expectEqual(@as(i64, 2 * 86400), ev.items[1].end - ev.items[1].start);
}

test "くり返し" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const eq = std.testing.expectEqualStrings;
    const S = "BEGIN:VEVENT\r\nUID:a\r\nDTSTART;TZID=Asia/Tokyo:";
    const E = "END:VEVENT\r\n";
    // 毎週月・水を 5 回(1/5 は月曜)
    try eq("1/5 1/7 1/12 1/14 1/19", try testDays(a, S ++ "20260105T090000\r\nRRULE:FREQ=WEEKLY;BYDAY=MO,WE;COUNT=5\r\n" ++ E, 2026, 2));
    // 隔週
    try eq("1/6 1/20 2/3 2/17", try testDays(a, S ++ "20260106T090000\r\nRRULE:FREQ=WEEKLY;INTERVAL=2\r\n" ++ E, 2026, 2));
    // 毎月 31 日(無い月は飛ばす)
    try eq("1/31 3/31 5/31", try testDays(a, S ++ "20260131T090000\r\nRRULE:FREQ=MONTHLY\r\n" ++ E, 2026, 6));
    // 第 2 火曜・最後の金曜・月末・最後の平日
    try eq("1/13 2/10 3/10", try testDays(a, S ++ "20260113T090000\r\nRRULE:FREQ=MONTHLY;BYDAY=2TU\r\n" ++ E, 2026, 3));
    try eq("1/30 2/27 3/27", try testDays(a, S ++ "20260130T090000\r\nRRULE:FREQ=MONTHLY;BYDAY=-1FR\r\n" ++ E, 2026, 3));
    try eq("1/31 2/28 3/31", try testDays(a, S ++ "20260131T090000\r\nRRULE:FREQ=MONTHLY;BYMONTHDAY=-1\r\n" ++ E, 2026, 3));
    try eq("1/30 2/27 3/31", try testDays(a, S ++ "20260130T090000\r\nRRULE:FREQ=MONTHLY;BYDAY=MO,TU,WE,TH,FR;BYSETPOS=-1\r\n" ++ E, 2026, 3));
    // 誕生日(ずっと前から)・UNTIL・除いた日・動かした回
    try eq("4/2", try testDays(a, "BEGIN:VEVENT\r\nUID:b\r\nDTSTART;VALUE=DATE:19900402\r\nRRULE:FREQ=YEARLY\r\n" ++ E, 2026, 12));
    try eq("1/1 1/2 1/3", try testDays(a, S ++ "20260101T090000\r\nRRULE:FREQ=DAILY;UNTIL=20260103T000000Z\r\n" ++ E, 2026, 1));
    try eq("1/1 1/3 1/9", try testDays(a, S ++ "20260101T090000\r\nRRULE:FREQ=DAILY;COUNT=4\r\nEXDATE;TZID=Asia/Tokyo:20260102T090000\r\n" ++ E ++ S ++ "20260109T100000\r\nRECURRENCE-ID;TZID=Asia/Tokyo:20260104T090000\r\n" ++ E, 2026, 1));
    // 読めない決まりは初回だけ
    try eq("1/1", try testDays(a, S ++ "20260101T090000\r\nRRULE:FREQ=HOURLY\r\n" ++ E, 2026, 1));
}

test "CalDAV の返事" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const x = "<?xml version=\"1.0\"?><D:multistatus xmlns:D=\"DAV:\"><D:response><D:href>/a/b%40c/</D:href><D:propstat><D:prop><D:displayname>仕事 &amp; 家 &#x3042;</D:displayname><D:resourcetype><D:collection/><C:calendar/></D:resourcetype><C:calendar-data><![CDATA[BEGIN:X</y>]]></C:calendar-data></D:prop></D:propstat></D:response><D:response><D:href>/z</D:href></D:response></D:multistatus>";
    const r = elem(x, 0, "response").?;
    try std.testing.expectEqualStrings("/a/b%40c/", elem(r.inner, 0, "href").?.inner);
    try std.testing.expectEqualStrings("仕事 & 家 あ", try unescape(a, elem(r.inner, 0, "displayname").?.inner));
    try std.testing.expect(elem(elem(r.inner, 0, "resourcetype").?.inner, 0, "calendar") != null);
    try std.testing.expectEqualStrings("BEGIN:X</y>", try unescape(a, elem(r.inner, 0, "calendar-data").?.inner));
    const r2 = elem(x, r.next, "response").?;
    try std.testing.expectEqualStrings("/z", elem(r2.inner, 0, "href").?.inner);
    try std.testing.expect(elem(x, r2.next, "response") == null);
}

test "書き換え: 変わった行だけ、ほかは残す" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const has = struct {
        fn f(s: []const u8, x: []const u8) bool {
            return std.mem.indexOf(u8, s, x) != null;
        }
    }.f;
    const ok = std.testing.expect;
    const src = "BEGIN:VCALENDAR\r\nBEGIN:VTIMEZONE\r\nTZID:Asia/Tokyo\r\nEND:VTIMEZONE\r\nBEGIN:VEVENT\r\nUID:x\r\nSUMMARY:会議\r\nLOCATION:本社\\n3F\r\nDTSTART;TZID=Asia/Tokyo:20261224T100000\r\nDURATION:PT1H\r\nSEQUENCE:4\r\nX-APPLE:残す\r\nATTENDEE:mailto:a@example.org\r\nBEGIN:VALARM\r\nSUMMARY:通知\r\nEND:VALARM\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    const t0 = testUnix(null, .{ .days = daysFromCivil(2026, 12, 24), .sec = 36000 });
    // 題だけ: 時刻と場所の行はそのまま
    const x = try edit(a, src, t0, .{ .title = "打ち合わせ, 2" }, 0, testUnix);
    try ok(has(x, "SUMMARY:打ち合わせ\\, 2\r\n") and !has(x, "SUMMARY:会議") and has(x, "SUMMARY:通知") and has(x, "DTSTART;TZID=Asia/Tokyo:20261224T100000\r\nDURATION:PT1H") and has(x, "本社\\n3F") and has(x, "SEQUENCE:5") and has(x, "X-APPLE:残す") and has(x, "TZID:Asia/Tokyo"));
    // 時刻だけ・終日に
    const y = try edit(a, src, t0, .{ .place = "", .when = .{ .time = .{ t0 + 60, t0 + 120 } } }, 0, testUnix);
    try ok(has(y, "DTSTART:20261224T010100Z\r\nDTEND:20261224T010200Z") and !has(y, "DURATION") and !has(y, "LOCATION") and has(y, "SUMMARY:会議"));
    const d = daysFromCivil(2026, 12, 24);
    try ok(has(try edit(a, src, t0, .{ .when = .{ .days = .{ d, d + 2 } } }, 0, testUnix), "DTSTART;VALUE=DATE:20261224\r\nDTEND;VALUE=DATE:20261226"));
    try ok(try remove(a, src, t0, false, 0, testUnix) == null);
}

test "くり返しの 1 回だけを動かす・消す" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const src = "BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nUID:a\r\nSUMMARY:朝\r\nDTSTART;TZID=America/New_York:20260101T090000\r\nDURATION:PT1H\r\nRRULE:FREQ=DAILY;COUNT=4\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    const at = struct {
        fn f(day: i64) i64 {
            return testUnix("America/New_York", .{ .days = daysFromCivil(2026, 1, day), .sec = 9 * 3600 });
        }
        fn list(al: std.mem.Allocator, ics: []const u8) ![]const u8 {
            var ev = std.ArrayList(Event).init(al);
            try expand(al, ics, 0, 1 << 40, testUnix, &ev);
            var o = std.ArrayList(u8).init(al);
            for (ev.items) |e| try o.writer().print("{d}{s} ", .{ @divFloor(e.start - f(1), 3600), e.title });
            return o.items;
        }
    };
    const eq = std.testing.expectEqualStrings;
    try eq("0朝 24朝 48朝 72朝 ", try at.list(a, src));
    // 2 日目を 2 時間遅らせる → もう一度変える → 消す
    const m = try edit(a, src, at.f(2), .{ .title = "昼", .when = .{ .time = .{ at.f(2) + 7200, at.f(2) + 9000 } } }, 0, testUnix);
    try eq("0朝 48朝 72朝 26昼 ", try at.list(a, m));
    const m2 = try edit(a, m, at.f(2), .{ .title = "夕", .when = .{ .time = .{ at.f(2) + 10800, at.f(2) + 12000 } } }, 0, testUnix);
    try eq("0朝 48朝 72朝 27夕 ", try at.list(a, m2));
    try eq("0朝 48朝 72朝 ", try at.list(a, (try remove(a, m2, at.f(2), false, 0, testUnix)).?));
    try eq("0朝 24朝 72朝 ", try at.list(a, (try remove(a, src, at.f(3), false, 0, testUnix)).?));
    try std.testing.expect(try remove(a, src, at.f(3), true, 0, testUnix) == null);
    // 題だけ: 時刻はこの回のまま
    const m3 = try edit(a, src, at.f(3), .{ .title = "休" }, 0, testUnix);
    try eq("0朝 24朝 72朝 48休 ", try at.list(a, m3));
    try std.testing.expect(std.mem.indexOf(u8, m3, "DTEND:20260103T150000Z") != null);
    try std.testing.expectError(error.NotFound, edit(a, src, at.f(2) + 1, .{ .title = "x" }, 0, testUnix));
}

test "新しい予定: 読み戻せる・長い行は折り返す" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const long = "とても長い予定の名前; 折り返しの試験, " ** 4 ++ "\\おわり";
    const s = try create(a, "u1", 0, .{ .title = long, .place = "駅", .when = .{ .time = .{ 1000 * 60, 1060 * 60 } } });
    var it = std.mem.splitSequence(u8, s, "\r\n");
    while (it.next()) |l| try std.testing.expect(l.len <= 75 and std.unicode.utf8ValidateSlice(l));
    var ev = std.ArrayList(Event).init(a);
    try expand(a, s, 0, 1 << 40, testUnix, &ev);
    try std.testing.expectEqualStrings(long, ev.items[0].title);
    try std.testing.expectEqualStrings("駅", ev.items[0].place);
    try std.testing.expectEqual(@as(i64, 60000), ev.items[0].start);
    try std.testing.expectEqual(@as(i64, 63600), ev.items[0].end);
    // 改行を入れて別の項目を紛れ込ませることはできない
    try std.testing.expect(std.mem.indexOf(u8, try create(a, "u", 0, .{ .title = "a\r\nATTENDEE:mailto:x", .when = .{ .days = .{ 0, 1 } } }), "\nATTENDEE") == null);
}

test "時刻の読み取り" {
    const T = struct { []const u8, ?[2]u16 };
    for ([_]T{
        .{ "10:00-11:30", .{ 600, 690 } }, .{ "9時半〜10時", .{ 570, 600 } }, .{ "1030", .{ 630, 690 } }, .{ "９：０５", .{ 545, 605 } },
        .{ "23", .{ 1380, 1440 } },        .{ "22:00 - 1:00", .{ 1320, 60 } },    .{ "10-", .{ 600, 660 } },  .{ "9時15分～", .{ 555, 615 } },
        .{ "", null },                     .{ "25:00", null },                    .{ "10:60", null },         .{ "10-11-12", null },
        .{ "あ", null },                  .{ "-5", null },                       .{ "10::", null },          .{ "99999", null },
    }) |t| {
        errdefer std.debug.print("{s}\n", .{t[0]});
        try std.testing.expectEqual(t[1], clockRange(t[0]));
    }
}
