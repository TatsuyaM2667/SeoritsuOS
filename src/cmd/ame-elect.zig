// ame-elect: オペレーションスペースの「選挙」のために、開票の数えと支持率を集めて JSON の行で流す。
// ame-shell が選挙の画面を出している間だけ起動し、戻したら止める(鍵の要らない公開データ。読み方は src/lib/elect.zig)。
//
//   {"k":"us",…}    米国の中間選挙(Call the Map の races.json。数え中のレースがあれば 5 分ごと、無ければ 1 時間ごと)
//   {"k":"fr",…}    フランス大統領選の県ごとの結果(1 回目と決選の 2 行。data.gouv.fr の内務省の公表。30 分ごと)。
//                   2027 年の結果が data.gouv.fr に出たらそれを、まだ無ければ前回 2022 年を
//   {"k":"poll",…}  支持率(Wikipedia。who = fr: 2027 年の 1 回目の調査の平均、us: 大統領の支持率の集計。3 時間ごと)
// 親が終わる(pipe が閉じる)と、待っている間でもすぐ終わる。
const std = @import("std");
const elect = @import("ame_lib").elect;

const UA = "Mozilla/5.0 (X11; Linux x86_64) ame-intel";
const FR2022 = [2][]const u8{
    "https://static.data.gouv.fr/resources/election-presidentielle-des-10-avril-et-24-avril-2022-resultats-du-1er-tour/20220411-110508/resultats-par-niveau-dpt-t1-france-entiere.txt",
    "https://static.data.gouv.fr/resources/election-presidentielle-des-10-et-24-avril-2022-resultats-definitifs-du-2nd-tour/20220428-142127/resultats-par-niveau-dpt-t2-france-entiere.txt",
};

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    var arena = std.heap.ArenaAllocator.init(gpa.allocator());
    var us_due: i64 = 0;
    var fr_due: i64 = 0;
    var poll_due: i64 = 0;
    while (true) {
        const now = std.time.timestamp();
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        if (now >= us_due) {
            us_due = now + 300;
            if (fetch(a, "https://www.callthemap.com/results/data/2026/races.json", 32 << 20)) |j| {
                if (elect.parseUs(a, j)) |u| {
                    var v = u;
                    v.t = now;
                    var counting = false;
                    for (v.st) |s| counting = counting or s.sc or s.gc or s.hu > 0;
                    if (!counting) us_due = now + 3600;
                    try emit(v);
                } else |_| {}
            } else |_| {}
        }
        if (now >= fr_due) {
            fr_due = now + 1800;
            var urls = FR2022;
            var year: []const u8 = "2022";
            if (find2027(a)) |u| {
                urls = u;
                year = "2027";
            }
            for (urls, 0..) |url, i| {
                const txt = fetch(a, url, 16 << 20) catch continue;
                const title = try std.fmt.allocPrint(a, "{s} 年 {s}", .{ year, if (i == 0) "1 回目" else "決選投票" });
                var f = elect.parseFr(a, txt, title) catch continue;
                f.t = now;
                f.r = @intCast(i + 1);
                f.live = std.mem.eql(u8, year, "2027");
                try emit(f);
            }
        }
        if (now >= poll_due) {
            poll_due = now + 3 * 3600;
            if (wiki(a, "Opinion_polling_for_the_2027_French_presidential_election")) |w| {
                if (elect.parseFrPolls(a, w, 6)) |p| {
                    var v = p;
                    v.t = now;
                    try emit(v);
                } else |_| {}
            } else |_| {}
            if (wiki(a, "Opinion_polling_on_the_second_Trump_presidency")) |w| {
                if (elect.parseApproval(a, w)) |p| {
                    var v = p;
                    v.t = now;
                    try emit(v);
                } else |_| {}
            } else |_| {}
        }
        // 1 分ごとに期限を見る。親が終わって pipe が閉じたら(POLLERR / POLLHUP)すぐ終わる
        var pf = [_]std.posix.pollfd{.{ .fd = 1, .events = 0, .revents = 0 }};
        if ((std.posix.poll(&pf, 60_000) catch 0) > 0) return;
    }
}

/// data.gouv.fr に 2027 年の県ごとの結果(内務省の resultats-par-niveau-dpt-t1/t2)が出ていれば、その 2 つの URL。
/// 決選がまだなら 1 回目を 2 つとも(画面は同じものを 2 回読むだけ)
fn find2027(a: std.mem.Allocator) ?[2][]const u8 {
    const j = fetch(a, "https://www.data.gouv.fr/api/1/datasets/?q=election+presidentielle+2027+resultats&page_size=10", 8 << 20) catch return null;
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, j, .{}) catch return null;
    var t: [2]?[]const u8 = .{ null, null };
    const data = (v.object.get("data") orelse return null);
    if (data != .array) return null;
    for (data.array.items) |d| {
        const res = d.object.get("resources") orelse continue;
        if (res != .array) continue;
        for (res.array.items) |r| {
            const u = r.object.get("url") orelse continue;
            if (u != .string or std.mem.indexOf(u8, u.string, "2027") == null or !std.mem.endsWith(u8, u.string, ".txt")) continue;
            if (std.mem.indexOf(u8, u.string, "dpt-t1") != null) t[0] = u.string;
            if (std.mem.indexOf(u8, u.string, "dpt-t2") != null) t[1] = u.string;
        }
    }
    const t1 = t[0] orelse return null;
    return .{ t1, t[1] orelse t1 };
}

fn wiki(a: std.mem.Allocator, page: []const u8) ![]const u8 {
    var ub: [256]u8 = undefined;
    const url = try std.fmt.bufPrint(&ub, "https://en.wikipedia.org/w/api.php?action=parse&page={s}&prop=wikitext&format=json&formatversion=2", .{page});
    const j = try fetch(a, url, 8 << 20);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, j, .{});
    const p = v.object.get("parse") orelse return error.Bad;
    const w = p.object.get("wikitext") orelse return error.Bad;
    return if (w == .string) w.string else error.Bad;
}

fn emit(v: anytype) !void {
    var out = std.ArrayList(u8).init(std.heap.page_allocator);
    defer out.deinit();
    try std.json.stringify(v, .{}, out.writer());
    try out.append('\n');
    // 親がいなくなっていたら終わる
    std.io.getStdOut().writeAll(out.items) catch std.process.exit(0);
}

fn fetch(a: std.mem.Allocator, url: []const u8, max: usize) ![]u8 {
    const r = try @import("ame_lib").run.run(.{ .allocator = a, .argv = &.{ "ame-yatagarasu", "-s", "-L", "-f", "--compressed", "--max-time", "60", "-A", UA, url }, .max_output_bytes = max });
    if (r.term != .Exited or r.term.Exited != 0) return error.FetchFailed;
    return r.stdout;
}
