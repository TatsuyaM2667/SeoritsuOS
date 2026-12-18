// ame-intel: オペレーションスペースの情報を集め、JSON の行で標準出力へ流し続ける(ame-shell が起動して読む)。
//
//   ame-intel            ずっと動く。情報源ごとの間隔で取り直し、初めて見たものだけを書く
//   ame-intel --once     1 周だけ取って終わる(試すとき)
//
// 書く行:
//   {"k":"item","id","cat","src","sev","title","url","img","clip","t","geo","lat","lon","score","new"}
//     cat: cve / cyber / world / jp / it / market。sev: 0 平常 / 1 注意 / 2 警戒 / 3 緊急。
//     img・clip はキャッシュ(~/.cache/ame-shell/intel)に落とした画像・動画のパス(無ければ "")。
//     new: 起動して最初の 1 周で見つけたもの・6 時間より前のものは false(起動のたびに速報が出ないように)
//   {"k":"quote","sym","name","price","chg","spark":[…]}
//
// 取るもの(どれも鍵は要らない): NHK・BBC・ITmedia・The Hacker News・JPCERT/CC の RSS、
// YouTube のニュースチャンネルの RSS(新しい動画は yt-dlp で 360p・先頭 45 秒だけ落とす)、
// NVD の CVE(CVSS が HIGH 以上、24 時間分)、CISA の KEV(悪用が確認された脆弱性)、Yahoo Finance の相場。
// 取るのは ame-yatagarasu。親が終わる(pipe が閉じる)と、待っている間でもすぐ終わる。
const std = @import("std");
const intel = @import("ame_lib").intel;

const UA = "Mozilla/5.0 (X11; Linux x86_64) ame-intel";

const Kind = enum { rss, youtube, nvd, kev, chart };
const Source = struct {
    kind: Kind,
    cat: []const u8,
    name: []const u8,
    url: []const u8 = "",
    /// 取り直す間隔(秒)
    every: i64,
    /// 記事ページの og:image を画像にする(RSS に画像が無い情報源)
    og: bool = false,
    due: i64 = 0,
    first: bool = true,
};

var sources = [_]Source{
    .{ .kind = .rss, .cat = "jp", .name = "NHK", .url = "https://www.nhk.or.jp/rss/news/cat0.xml", .every = 600, .og = true },
    .{ .kind = .rss, .cat = "world", .name = "NHK 国際", .url = "https://www.nhk.or.jp/rss/news/cat6.xml", .every = 900, .og = true },
    .{ .kind = .rss, .cat = "market", .name = "NHK 経済", .url = "https://www.nhk.or.jp/rss/news/cat5.xml", .every = 900, .og = true },
    .{ .kind = .rss, .cat = "world", .name = "BBC", .url = "https://feeds.bbci.co.uk/news/world/rss.xml", .every = 900 },
    .{ .kind = .rss, .cat = "it", .name = "ITmedia", .url = "https://rss.itmedia.co.jp/rss/2.0/news_bursts.xml", .every = 900, .og = true },
    .{ .kind = .rss, .cat = "cyber", .name = "The Hacker News", .url = "https://feeds.feedburner.com/TheHackersNews", .every = 900 },
    .{ .kind = .rss, .cat = "cyber", .name = "JPCERT/CC", .url = "https://www.jpcert.or.jp/rss/jpcert.rdf", .every = 900 },
    .{ .kind = .youtube, .cat = "jp", .name = "ANN", .url = "UCGCZAYq5Xxojl_tSXcVJhiQ", .every = 1200 },
    .{ .kind = .youtube, .cat = "jp", .name = "TBS", .url = "UC6AG81pAkf6Lbi_1VC5NmPA", .every = 1200 },
    .{ .kind = .youtube, .cat = "jp", .name = "日テレ", .url = "UCuTAXTexrhetbOe3zgskJBQ", .every = 1200 },
    .{ .kind = .youtube, .cat = "world", .name = "Reuters", .url = "UChqUTb7kYRX8-EiaN3XFrSQ", .every = 1200 },
    .{ .kind = .youtube, .cat = "world", .name = "Al Jazeera", .url = "UCNye-wNBqNL5ZzHSJj3l8Bg", .every = 1200 },
    .{ .kind = .youtube, .cat = "world", .name = "BBC News", .url = "UC16niRr50-MSBwiO3YDb3RA", .every = 1200 },
    .{ .kind = .youtube, .cat = "market", .name = "CNBC", .url = "UCvJJ_dzjViJCoLf5uKUTwoA", .every = 1800 },
    .{ .kind = .youtube, .cat = "market", .name = "Bloomberg", .url = "UCIALMKvObZNtJ6AmdCLP7Lg", .every = 1800 },
    .{ .kind = .nvd, .cat = "cve", .name = "NVD", .url = "CRITICAL", .every = 1200 },
    .{ .kind = .nvd, .cat = "cve", .name = "NVD", .url = "HIGH", .every = 1200 },
    .{ .kind = .kev, .cat = "cve", .name = "CISA KEV", .url = "https://www.cisa.gov/sites/default/files/feeds/known_exploited_vulnerabilities.json", .every = 3600 },
    .{ .kind = .chart, .cat = "market", .name = "Yahoo Finance", .every = 300 },
};

const symbols = [_][2][]const u8{
    .{ "^N225", "日経平均" }, .{ "^GSPC", "S&P 500" }, .{ "^IXIC", "NASDAQ" },
    .{ "JPY=X", "ドル円" },    .{ "BTC-USD", "BTC" },   .{ "CL=F", "原油 WTI" },
};

var seen: std.AutoHashMap(u64, void) = undefined;
var cache_dir: []const u8 = "";
var have_ytdlp = true;
/// yt-dlp の場所。pipx・pip --user で入れたものは ~/.local/bin にあり、セッションの PATH に入っていないことがある
var ytdlp: []const u8 = "yt-dlp";
var now: i64 = 0;

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    const g = gpa.allocator();
    seen = std.AutoHashMap(u64, void).init(g);
    const args = try std.process.argsAlloc(g);
    const once = args.len > 1 and std.mem.eql(u8, args[1], "--once");

    var cb: [512]u8 = undefined;
    cache_dir = if (std.posix.getenv("XDG_CACHE_HOME")) |x| try std.fmt.bufPrint(&cb, "{s}/ame-shell/intel", .{x}) else try std.fmt.bufPrint(&cb, "{s}/.cache/ame-shell/intel", .{std.posix.getenv("HOME") orelse "/tmp"});
    try std.fs.cwd().makePath(cache_dir);
    prune();
    var yb: [512]u8 = undefined;
    if (std.posix.getenv("HOME")) |h| if (std.fmt.bufPrint(&yb, "{s}/.local/bin/yt-dlp", .{h})) |p| {
        if (std.fs.cwd().access(p, .{})) |_| {
            ytdlp = p;
        } else |_| {}
    } else |_| {};

    var arena = std.heap.ArenaAllocator.init(g);
    while (true) {
        now = std.time.timestamp();
        var next: i64 = now + 3600;
        for (&sources) |*s| {
            if (s.due <= now) {
                _ = arena.reset(.retain_capacity);
                run(arena.allocator(), s) catch |e| std.log.warn("{s}: {s}", .{ s.name, @errorName(e) });
                s.first = false;
                s.due = std.time.timestamp() + s.every;
            }
            next = @min(next, s.due);
        }
        if (once) return;
        // 次の取り直しまで待つ。親が終わって pipe が閉じたら(POLLERR / POLLHUP)すぐ終わる
        const wait_ms = std.math.clamp(next - std.time.timestamp(), 1, 3600) * 1000;
        var pf = [_]std.posix.pollfd{.{ .fd = 1, .events = 0, .revents = 0 }};
        if ((std.posix.poll(&pf, @intCast(wait_ms)) catch 0) > 0) return;
    }
}

fn run(a: std.mem.Allocator, s: *Source) !void {
    switch (s.kind) {
        .rss, .youtube => {
            var ub: [160]u8 = undefined;
            const url = if (s.kind == .youtube) try std.fmt.bufPrint(&ub, "https://www.youtube.com/feeds/videos.xml?channel_id={s}", .{s.url}) else s.url;
            const xml = try fetch(a, url, 4 << 20);
            var items: [60]intel.Item = undefined;
            const n = intel.feedItems(xml, &items);
            // 新しい順に、1 回に 12 件まで
            std.mem.sort(intel.Item, items[0..n], {}, struct {
                fn f(_: void, x: intel.Item, y: intel.Item) bool {
                    return x.date > y.date;
                }
            }.f);
            var clips: usize = 0;
            var ogs: usize = 0;
            for (items[0..@min(n, 12)]) |it| {
                var lb: [1024]u8 = undefined;
                const link = intel.clean(it.link, &lb);
                const id = if (it.video.len > 0) it.video else link;
                if (!fresh(id)) continue;
                var tb: [600]u8 = undefined;
                const title = intel.clean(it.title, &tb);
                if (title.len == 0) continue;
                var sev = intel.textLevel(title);
                // JPCERT の注意喚起は、それだけで警戒
                if (std.mem.eql(u8, s.name, "JPCERT/CC") and std.mem.indexOf(u8, title, "注意喚起") != null) sev = @max(sev, 2);
                // 画像: RSS のもの → 無ければ記事ページの og:image(新しい 4 件と、警戒以上だけ。ページは重い)
                var ib: [1024]u8 = undefined;
                var img_url = intel.clean(it.image, &ib);
                var thn: [1024]u8 = undefined;
                // The Hacker News の画像は 1600px: 小さいものを頼む
                if (std.mem.indexOf(u8, img_url, "/s1600/")) |k| img_url = std.fmt.bufPrint(&thn, "{s}/s640/{s}", .{ img_url[0..k], img_url[k + 7 ..] }) catch img_url;
                if (img_url.len == 0 and s.og and (ogs < 4 or sev >= 2)) {
                    ogs += 1;
                    if (fetch(a, link, 2 << 20)) |html| {
                        if (intel.ogImage(html)) |u| img_url = intel.clean(u, &ib);
                    } else |_| {}
                }
                var pb: [600]u8 = undefined;
                const img = if (img_url.len > 0) download(img_url, ".jpg", &pb) else "";
                // 動画: 各チャンネルの新しいものだけ(最初の 1 周は 1 本、その後は 2 本まで。24 時間より前のものは落とさない)
                var vb: [600]u8 = undefined;
                const clip = if (it.video.len > 0 and clips < @as(usize, if (s.first) 1 else 2) and it.date > now - 86400) blk: {
                    clips += 1;
                    break :blk ytClip(it.video, &vb);
                } else "";
                try emitItem(a, s, id, sev, title, link, img, clip, if (it.date != 0) it.date else now, intel.locate(title), 0);
            }
        },
        .nvd => {
            var ub: [256]u8 = undefined;
            var d0: [32]u8 = undefined;
            var d1: [32]u8 = undefined;
            const url = try std.fmt.bufPrint(&ub, "https://services.nvd.nist.gov/rest/json/cves/2.0/?pubStartDate={s}&pubEndDate={s}&cvssV3Severity={s}", .{ iso(now - 86400, &d0), iso(now, &d1), s.url });
            const json = try fetch(a, url, 16 << 20);
            const cves = try intel.parseNvd(a, json);
            std.mem.sort(intel.Cve, cves, {}, struct {
                fn f(_: void, x: intel.Cve, y: intel.Cve) bool {
                    return x.published > y.published;
                }
            }.f);
            for (cves[0..@min(cves.len, 30)]) |cv| {
                if (!fresh(cv.id)) continue;
                var tb: [400]u8 = undefined;
                var ub2: [96]u8 = undefined;
                const link = try std.fmt.bufPrint(&ub2, "https://nvd.nist.gov/vuln/detail/{s}", .{cv.id});
                try emitItem(a, s, cv.id, intel.cvssLevel(cv.score), intel.clean(cv.desc, &tb), link, "", "", cv.published, null, cv.score);
            }
        },
        .kev => {
            const json = try fetch(a, s.url, 16 << 20);
            const ks = try intel.parseKev(a, json, now - 7 * 86400);
            for (ks) |k| {
                var ib: [64]u8 = undefined;
                const id = try std.fmt.bufPrint(&ib, "kev:{s}", .{k.id});
                if (!fresh(id)) continue;
                var tb: [400]u8 = undefined;
                const title = try std.fmt.bufPrint(&tb, "悪用を確認: {s}", .{k.name});
                var ub2: [96]u8 = undefined;
                const link = try std.fmt.bufPrint(&ub2, "https://nvd.nist.gov/vuln/detail/{s}", .{k.id});
                // KEV に入るのは「もう攻撃に使われている」もの: いつも緊急。足された日は 0 時なので、2 日以内の分は今とする
                try emitItem(a, s, id, 3, title, link, "", "", if (k.added >= now - 2 * 86400) now else k.added, null, 0);
            }
        },
        .chart => for (symbols) |sym| {
            var eb: [32]u8 = undefined;
            var ub: [160]u8 = undefined;
            const url = try std.fmt.bufPrint(&ub, "https://query1.finance.yahoo.com/v8/finance/chart/{s}?range=1d&interval=15m", .{urlEnc(sym[0], &eb)});
            const json = fetch(a, url, 1 << 20) catch continue;
            const q = intel.parseChart(a, json) catch continue;
            // 点は 48 個まで(間引く)
            var sp: [48]f32 = undefined;
            const m = @min(q.spark.len, sp.len);
            for (0..m) |i| sp[i] = q.spark[i * q.spark.len / @max(m, 1)];
            try line(a, .{ .k = "quote", .sym = sym[0], .name = sym[1], .price = q.price, .chg = q.change_pct, .spark = sp[0..m] });
            // 大きく動いたら知らせる(その日・その段階で 1 回)
            const lv = intel.moveLevel(q.change_pct);
            if (lv >= 2) {
                var ib: [64]u8 = undefined;
                const id = try std.fmt.bufPrint(&ib, "mv:{s}:{d}:{d}", .{ sym[0], @divFloor(now, 86400), lv });
                if (!fresh(id)) continue;
                var tb: [160]u8 = undefined;
                const title = try std.fmt.bufPrint(&tb, "{s} {d:.2}% {s}({d:.2})", .{ sym[1], @abs(q.change_pct), if (q.change_pct < 0) "下落" else "上昇", q.price });
                var lb: [128]u8 = undefined;
                const link = try std.fmt.bufPrint(&lb, "https://finance.yahoo.com/quote/{s}", .{urlEnc(sym[0], &eb)});
                try emitItem(a, s, id, lv, title, link, "", "", now, null, 0);
            }
        },
    }
}

/// 初めて見る ID か(覚える)
fn fresh(id: []const u8) bool {
    const r = seen.getOrPut(std.hash.Wyhash.hash(0, id)) catch return false;
    return !r.found_existing;
}

fn emitItem(a: std.mem.Allocator, s: *const Source, id: []const u8, sev: u8, title: []const u8, url: []const u8, img: []const u8, clip: []const u8, t: i64, geo: ?intel.Geo, score: f32) !void {
    const is_new = !s.first and t > now - 6 * 3600;
    try line(a, .{ .k = "item", .id = id, .cat = s.cat, .src = s.name, .sev = sev, .title = title, .url = url, .img = img, .clip = clip, .t = t, .geo = geo != null, .lat = if (geo) |p| p.lat else 0, .lon = if (geo) |p| p.lon else 0, .score = score, .new = is_new });
}

fn line(a: std.mem.Allocator, v: anytype) !void {
    var out = std.ArrayList(u8).init(a);
    try std.json.stringify(v, .{}, out.writer());
    try out.append('\n');
    // 親がいなくなっていたら終わる
    std.io.getStdOut().writeAll(out.items) catch std.process.exit(0);
}

fn fetch(a: std.mem.Allocator, url: []const u8, max: usize) ![]u8 {
    const r = try std.process.Child.run(.{ .allocator = a, .argv = &.{ "ame-yatagarasu", "-s", "-L", "-f", "--compressed", "--max-time", "40", "-A", UA, url }, .max_output_bytes = max });
    if (r.term != .Exited or r.term.Exited != 0) return error.FetchFailed;
    return r.stdout;
}

/// キャッシュの名前(URL のハッシュ + 拡張子)
fn cachePath(key: []const u8, ext: []const u8, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "{s}/{x:0>16}{s}", .{ cache_dir, std.hash.Wyhash.hash(0, key), ext }) catch "";
}

/// 画像をキャッシュへ落とす(もうあればそれ)。取れなければ ""。途中のファイルを読まれないよう、落としてから名前を変える
fn download(url: []const u8, ext: []const u8, buf: []u8) []const u8 {
    const p = cachePath(url, ext, buf);
    if (p.len == 0) return "";
    std.fs.cwd().access(p, .{}) catch {
        var tb: [620]u8 = undefined;
        const tmp = std.fmt.bufPrint(&tb, "{s}.part", .{p}) catch return "";
        const r = std.process.Child.run(.{ .allocator = std.heap.page_allocator, .argv = &.{ "ame-yatagarasu", "-s", "-L", "-f", "--max-time", "20", "--max-filesize", "4000000", "-A", UA, "-o", tmp, url } }) catch return "";
        std.heap.page_allocator.free(r.stdout);
        std.heap.page_allocator.free(r.stderr);
        if (r.term != .Exited or r.term.Exited != 0) {
            std.fs.cwd().deleteFile(tmp) catch {};
            return "";
        }
        std.fs.cwd().rename(tmp, p) catch return "";
    };
    return p;
}

/// YouTube の動画の先頭 45 秒を 360p 以下で落とす(映像だけ。生配信は飛ばす)。yt-dlp が無ければ ""
fn ytClip(vid: []const u8, buf: []u8) []const u8 {
    if (!have_ytdlp) return "";
    const p = cachePath(vid, ".mp4", buf);
    if (p.len == 0) return "";
    std.fs.cwd().access(p, .{}) catch {
        var tb: [620]u8 = undefined;
        const tmp = std.fmt.bufPrint(&tb, "{s}.dl.mp4", .{p[0 .. p.len - 4]}) catch return "";
        var ub: [96]u8 = undefined;
        const url = std.fmt.bufPrint(&ub, "https://www.youtube.com/watch?v={s}", .{vid}) catch return "";
        const r = std.process.Child.run(.{ .allocator = std.heap.page_allocator, .argv = &.{ ytdlp, "-q", "--no-warnings", "--no-playlist", "--no-part", "--socket-timeout", "15", "--match-filter", "!is_live", "-f", "bv*[height<=360][ext=mp4]/b[height<=360]/wv*", "--download-sections", "*0-45", "-o", tmp, url } }) catch |e| {
            if (e == error.FileNotFound) have_ytdlp = false;
            return "";
        };
        std.heap.page_allocator.free(r.stdout);
        std.heap.page_allocator.free(r.stderr);
        if (r.term != .Exited or r.term.Exited != 0) {
            std.fs.cwd().deleteFile(tmp) catch {};
            return "";
        }
        // 生配信で飛ばしたときは何もできない
        std.fs.cwd().rename(tmp, p) catch return "";
    };
    return p;
}

/// 2 日より前に落としたものを消す(起動のとき)
fn prune() void {
    var d = std.fs.cwd().openDir(cache_dir, .{ .iterate = true }) catch return;
    defer d.close();
    var it = d.iterate();
    const limit: i128 = (std.time.timestamp() - 2 * 86400) * std.time.ns_per_s;
    while (it.next() catch null) |e| {
        if (e.kind != .file) continue;
        const st = d.statFile(e.name) catch continue;
        if (st.mtime < limit) d.deleteFile(e.name) catch {};
    }
}

fn iso(t: i64, buf: []u8) []const u8 {
    const es = std.time.epoch.EpochSeconds{ .secs = @intCast(t) };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.000Z", .{ yd.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute() }) catch "";
}

fn urlEnc(s: []const u8, buf: []u8) []const u8 {
    var n: usize = 0;
    for (s) |ch| {
        if (n + 3 > buf.len) break;
        if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '.' or ch == '_') {
            buf[n] = ch;
            n += 1;
        } else {
            _ = std.fmt.bufPrint(buf[n..], "%{X:0>2}", .{ch}) catch break;
            n += 3;
        }
    }
    return buf[0..n];
}
