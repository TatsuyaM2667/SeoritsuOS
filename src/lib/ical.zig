// カレンダーの予定(iCalendar、RFC 5545)と、CalDAV の返事(XML)の読み方。ame-cal が使う。
//
// くり返しの予定は、始まりの日から 1 日ずつ「この日に当たるか」を見て展開する(式を立てるより遅いが、
// 1 件 1 年で 400 回足らず。間違えにくい)。時差の扱いは呼ぶ側の toUnix に任せる。
const std = @import("std");

pub const Civil = struct { days: i64, sec: i64 = 0 };
/// 場所(TZID)の壁の時計 → 世界時の秒。tz: "UTC" = 世界時、null = この PC の場所
pub const ToUnix = *const fn (tz: ?[]const u8, c: Civil) i64;

pub const Event = struct { start: i64, end: i64, all_day: bool, title: []const u8, place: []const u8 };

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

const Stamp = struct { c: Civil, tz: ?[]const u8, date_only: bool };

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
    ex: std.ArrayListUnmanaged(Stamp) = .{},
};

/// ics の中の予定のうち、[from, to) にかかるものを out へ足す(文字は a に写す)
pub fn expand(a: std.mem.Allocator, ics: []const u8, from: i64, to: i64, toUnix: ToUnix, out: *std.ArrayList(Event)) !void {
    // 折り返し(改行 + 空白)をつなぐ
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
    var raws = std.ArrayList(Raw).init(a);
    var cur: ?Raw = null;
    var nested: usize = 0; // 予定の中の別の組(VALARM など)は読まない
    var it = std.mem.splitScalar(u8, flat.items, '\n');
    while (it.next()) |line| {
        const p = prop(line) orelse continue;
        const eq = std.ascii.eqlIgnoreCase;
        if (eq(p.name, "BEGIN")) {
            if (cur != null) nested += 1 else if (eq(p.value, "VEVENT")) cur = .{};
            continue;
        }
        if (eq(p.name, "END")) {
            if (nested > 0) nested -= 1 else if (cur) |r| {
                try raws.append(r);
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
        if (eq(p.name, "EXDATE")) {
            var ei = std.mem.splitScalar(u8, p.value, ',');
            while (ei.next()) |x| if (stamp(x, p.tzid)) |s| try r.ex.append(a, s);
        }
    }
    for (raws.items) |*r| {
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
                if ((end > from or (end == t and t >= from)) and !skipped(raws.items, r, t, toUnix)) {
                    try out.append(.{ .start = t, .end = end, .all_day = s.date_only, .title = r.title, .place = r.place });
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
