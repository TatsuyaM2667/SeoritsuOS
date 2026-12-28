// ame-vuln: ame-shell が使う言語・ライブラリ・道具の脆弱性を見張り、当てはまるものを JSON の行で流す(通知のため)。
// ame-shell の起動と一緒に動き続ける。起動したときと 6 時間ごとに NVD の CVE API 2.0 に部品ごとに問い合わせ
// (鍵なしは 30 秒に 5 回までなので 7 秒あけて)、入っている版に当てはまるもの(src/lib/vuln.zig)と、
// 名前で探した直近 30 日のまだ分析されていない新しいものを見る。知らせたものは ~/.local/state/ame-shell/vuln-seen に
// 覚えておき、新しく見つかったものだけを部品ごとにまとめて知らせる。
//   {"k":"vuln","lv":0|1,"s":"見出し","b":"本文"}   (lv 1 = CVSS 7 以上がある)
//   ame-vuln --report   今当てはまるものを表にして出すだけ(覚えも通知もしない)
// 版: 入っているパッケージ(Linux は apk、FreeBSD は pkg)・同梱のもの(third_party の版)・このコマンドを作った Zig。
// 配布元が当てた修正は見ない(版の番号だけ)ので、当てはまっても直っていることがある。
const std = @import("std");
const builtin = @import("builtin");
const vuln = @import("ame_lib").vuln;

const UA = "Mozilla/5.0 (X11; Linux x86_64) ame-intel";
const NVD = "https://services.nvd.nist.gov/rest/json/cves/2.0";

const Ver = union(enum) {
    /// 入っているパッケージの名前(apk = Chimera / pacman = Arch / pkg = FreeBSD。空 = その OS には無い)
    pkg: [3][]const u8,
    fixed: []const u8,
    /// 版の分からないもの(製品が合えば当てはまるとみなす)
    unknown,
    zig,
    ytdlp,
};

const Comp = struct {
    name: []const u8,
    /// NVD の vendor:product(| で複数)。空 = 名前で探すだけ
    cpe: []const u8,
    /// 名前で探す言葉(新しい未分析のもの)。空 = 探さない
    kw: []const u8,
    ver: Ver,
};

const comps = [_]Comp{
    .{ .name = "Zig", .cpe = "ziglang:zig", .kw = "ziglang", .ver = .zig },
    .{ .name = "Odin", .cpe = "", .kw = "odin-lang", .ver = .unknown },
    .{ .name = "wasm3", .cpe = "wasm3_project:wasm3", .kw = "wasm3", .ver = .{ .fixed = "0.9.2" } },
    .{ .name = "stb_image", .cpe = "nothings:stb_image|nothings:stb_image.h", .kw = "stb_image", .ver = .{ .fixed = "2.34" } },
    .{ .name = "nanosvg", .cpe = "nanosvg_project:nanosvg", .kw = "nanosvg", .ver = .unknown },
    .{ .name = "FreeType", .cpe = "freetype:freetype", .kw = "freetype", .ver = .{ .pkg = .{ "freetype", "freetype2", "freetype2" } } },
    .{ .name = "HarfBuzz", .cpe = "harfbuzz_project:harfbuzz", .kw = "harfbuzz", .ver = .{ .pkg = .{ "harfbuzz", "harfbuzz", "harfbuzz" } } },
    .{ .name = "Fontconfig", .cpe = "fontconfig_project:fontconfig", .kw = "fontconfig", .ver = .{ .pkg = .{ "fontconfig", "fontconfig", "fontconfig" } } },
    .{ .name = "D-Bus", .cpe = "freedesktop:dbus", .kw = "", .ver = .{ .pkg = .{ "dbus-libs", "dbus", "dbus" } } },
    .{ .name = "Wayland", .cpe = "wayland:wayland", .kw = "libwayland", .ver = .{ .pkg = .{ "wayland", "wayland", "wayland" } } },
    .{ .name = "libxkbcommon", .cpe = "xkbcommon:libxkbcommon", .kw = "libxkbcommon", .ver = .{ .pkg = .{ "libxkbcommon", "libxkbcommon", "libxkbcommon" } } },
    .{ .name = "Mesa", .cpe = "mesa3d:mesa", .kw = "", .ver = .{ .pkg = .{ "mesa", "mesa", "mesa-libs" } } },
    .{ .name = "mpv", .cpe = "mpv:mpv", .kw = "", .ver = .{ .pkg = .{ "mpv-libs", "mpv", "mpv" } } },
    .{ .name = "FFmpeg", .cpe = "ffmpeg:ffmpeg", .kw = "ffmpeg", .ver = .{ .pkg = .{ "ffmpeg-avcodec-libs", "ffmpeg", "ffmpeg" } } },
    .{ .name = "OpenSSL", .cpe = "openssl:openssl", .kw = "", .ver = .{ .pkg = .{ "openssl4-libs", "openssl", "openssl" } } },
    .{ .name = "musl", .cpe = "musl-libc:musl", .kw = "musl libc", .ver = .{ .pkg = .{ "musl", "", "" } } },
    .{ .name = "glibc", .cpe = "gnu:glibc", .kw = "", .ver = .{ .pkg = .{ "", "glibc", "" } } },
    .{ .name = "Linux-PAM", .cpe = "linux-pam:linux-pam", .kw = "linux-pam", .ver = .{ .pkg = .{ "linux-pam-libs", "pam", "" } } },
    .{ .name = "wlroots", .cpe = "", .kw = "wlroots", .ver = .unknown },
    .{ .name = "yt-dlp", .cpe = "yt-dlp_project:yt-dlp", .kw = "yt-dlp", .ver = .ytdlp },
    .{ .name = "wrangler", .cpe = "", .kw = "cloudflare wrangler", .ver = .unknown },
};

var seen: std.StringHashMap(void) = undefined;
var report = false;

pub fn main() !void {
    const a = std.heap.c_allocator;
    const args = try std.process.argsAlloc(a);
    report = args.len > 1 and std.mem.eql(u8, args[1], "--report");
    seen = std.StringHashMap(void).init(a);
    if (!report) loadSeen();
    while (true) {
        scan();
        if (report) return;
        pause(6 * std.time.s_per_hour);
    }
}

/// 待つ。その間に読み手(ame-shell)が終わったら、ここで終わる
fn pause(s: i32) void {
    var pf = [_]std.posix.pollfd{.{ .fd = 1, .events = 0, .revents = 0 }};
    if ((std.posix.poll(&pf, s * std.time.ms_per_s) catch 0) > 0) std.process.exit(0);
}

fn statePath(b: []u8) ?[]const u8 {
    if (std.posix.getenv("XDG_STATE_HOME")) |s| if (s.len > 0) return std.fmt.bufPrint(b, "{s}/ame-shell/vuln-seen", .{s}) catch null;
    const h = std.posix.getenv("HOME") orelse return null;
    return std.fmt.bufPrint(b, "{s}/.local/state/ame-shell/vuln-seen", .{h}) catch null;
}

fn loadSeen() void {
    var pb: [512]u8 = undefined;
    const p = statePath(&pb) orelse return;
    const d = std.fs.cwd().readFileAlloc(std.heap.c_allocator, p, 4 << 20) catch return;
    var it = std.mem.tokenizeScalar(u8, d, '\n');
    while (it.next()) |l| seen.put(l, {}) catch {};
}

fn saveSeen() void {
    var pb: [512]u8 = undefined;
    const p = statePath(&pb) orelse return;
    if (std.fs.path.dirname(p)) |dir| std.fs.cwd().makePath(dir) catch {};
    var out = std.ArrayList(u8).init(std.heap.c_allocator);
    defer out.deinit();
    var it = seen.keyIterator();
    while (it.next()) |k| {
        out.appendSlice(k.*) catch return;
        out.append('\n') catch return;
    }
    std.fs.cwd().writeFile(.{ .sub_path = p, .data = out.items }) catch {};
}

/// どのパッケージの仕組みで調べたか(Ver.pkg の添字: 0 apk・1 pacman・2 FreeBSD の pkg)
var mgr: usize = 0;

/// 入っているパッケージの版(名前 → 版)
fn installed(a: std.mem.Allocator) std.StringHashMap([]const u8) {
    var m = std.StringHashMap([]const u8).init(a);
    if (builtin.os.tag == .freebsd) {
        mgr = 2;
        const r = @import("ame_lib").run.run(.{ .allocator = a, .argv = &.{ "pkg", "query", "%n %v" }, .max_output_bytes = 8 << 20 }) catch return m;
        var it = std.mem.tokenizeScalar(u8, r.stdout, '\n');
        while (it.next()) |l| {
            const sp = std.mem.indexOfScalar(u8, l, ' ') orelse continue;
            // 2.13.3_1 の _1 は ports の改訂
            const v = l[sp + 1 ..];
            m.put(l[0..sp], v[0 .. std.mem.indexOfAny(u8, v, "_,") orelse v.len]) catch {};
        }
        return m;
    }
    // apk: 「freetype-2.15.0-r0 x86_64 {freetype} …」。無ければ pacman(Arch)
    mgr = 0;
    const r = @import("ame_lib").run.run(.{ .allocator = a, .argv = &.{ "apk", "list", "--installed" }, .max_output_bytes = 16 << 20 }) catch return pacman(a, &m);
    if (r.term != .Exited or r.term.Exited != 0) return pacman(a, &m);
    var it = std.mem.tokenizeScalar(u8, r.stdout, '\n');
    while (it.next()) |l| {
        const nv = l[0 .. std.mem.indexOfScalar(u8, l, ' ') orelse l.len];
        const rr = std.mem.lastIndexOf(u8, nv, "-r") orelse continue;
        const dash = std.mem.lastIndexOfScalar(u8, nv[0..rr], '-') orelse continue;
        m.put(nv[0..dash], nv[dash + 1 .. rr]) catch {};
    }
    return m;
}

fn versionOf(a: std.mem.Allocator, cp: Comp, pk: *std.StringHashMap([]const u8)) ?[]const u8 {
    return switch (cp.ver) {
        .fixed => |v| v,
        .unknown => "",
        .zig => builtin.zig_version_string,
        .pkg => |n| if (n[mgr].len == 0) null else pk.get(n[mgr]),
        .ytdlp => blk: {
            var yb: [512]u8 = undefined;
            const home = std.posix.getenv("HOME") orelse "";
            const local = std.fmt.bufPrint(&yb, "{s}/.local/bin/yt-dlp", .{home}) catch "yt-dlp";
            const exe = if (std.fs.cwd().access(local, .{})) |_| local else |_| "yt-dlp";
            const r = @import("ame_lib").run.run(.{ .allocator = a, .argv = &.{ exe, "--version" } }) catch break :blk null;
            break :blk std.mem.trim(u8, r.stdout, " \n");
        },
    };
}

var last_req: i64 = 0;

/// NVD に問い合わせる(30 秒に 5 回までなので 7 秒あける。断られたら 30 秒おいてもう一度)
fn nvd(a: std.mem.Allocator, query: []const u8) ?std.json.Value {
    var tries: u8 = 0;
    while (tries < 2) : (tries += 1) {
        const wait = last_req + 7 - std.time.timestamp();
        if (wait > 0) pause(@intCast(wait));
        last_req = std.time.timestamp();
        const url = std.fmt.allocPrint(a, "{s}?{s}", .{ NVD, query }) catch return null;
        const r = @import("ame_lib").run.run(.{ .allocator = a, .argv = &.{ "ame-yatagarasu", "-s", "-f", "--compressed", "--max-time", "120", "-A", UA, url }, .max_output_bytes = 128 << 20 }) catch return null;
        if (r.term == .Exited and r.term.Exited == 0) return std.json.parseFromSliceLeaky(std.json.Value, a, r.stdout, .{}) catch null;
        pause(30);
    }
    return null;
}

fn isoDay(b: []u8, ts: i64) []const u8 {
    const es = std.time.epoch.EpochSeconds{ .secs = @intCast(ts) };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    return std.fmt.bufPrint(b, "{d}-{d:0>2}-{d:0>2}T00:00:00.000Z", .{ yd.year, md.month.numeric(), md.day_index + 1 }) catch "";
}

fn scan() void {
    // 次に調べるまで 6 時間待つだけなので、使い終えたメモリは OS に返す(Chimera の libc は free しても返さず、
    // 応答の JSON の約 100MB を抱えたままだった)。応答は部品ごとに捨てて、山も低くする
    var ar = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer ar.deinit();
    var pk = installed(ar.allocator());
    const now = std.time.timestamp();
    var b0: [40]u8 = undefined;
    var b1: [40]u8 = undefined;
    const from = isoDay(&b0, now - 30 * 86400);
    const to = isoDay(&b1, now + 86400);
    var changed = false;
    for (comps) |cp| {
        var one = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer one.deinit();
        const a = one.allocator();
        const ver = versionOf(a, cp, &pk) orelse continue; // 入っていない
        var found = std.ArrayList(vuln.Item).init(a);
        // 版に当てはまるもの
        var vps = std.mem.tokenizeScalar(u8, cp.cpe, '|');
        while (vps.next()) |vp| {
            const q = std.fmt.allocPrint(a, "virtualMatchString=cpe:2.3:a:{s}", .{vp}) catch continue;
            const root = nvd(a, q) orelse continue;
            const items = vuln.pick(a, root, vp, ver, false) catch continue;
            found.appendSlice(items) catch {};
        }
        // 名前で探した直近 30 日の、まだ分析されていないもの
        if (cp.kw.len > 0) kw: {
            const q = std.fmt.allocPrint(a, "keywordSearch={%}&pubStartDate={s}&pubEndDate={s}", .{ std.Uri.Component{ .raw = cp.kw }, from, to }) catch break :kw;
            const root = nvd(a, q) orelse break :kw;
            const items = vuln.pick(a, root, "-:-", "", true) catch break :kw;
            for (items) |it| if (!it.analyzed and vuln.aboutProduct(it.desc, cp.name)) found.append(it) catch {};
        }
        if (report) {
            printReport(cp, ver, found.items);
            continue;
        }
        // まだ知らせていないもの
        var fresh = std.ArrayList(vuln.Item).init(a);
        for (found.items) |it| {
            const key = std.fmt.allocPrint(std.heap.c_allocator, "{s} {s}", .{ it.id, cp.name }) catch continue;
            if (seen.contains(key)) continue;
            seen.put(key, {}) catch {};
            fresh.append(it) catch {};
            changed = true;
        }
        if (fresh.items.len > 0) notify(a, cp, ver, fresh.items);
    }
    if (changed) saveSeen();
}

fn lessScore(_: void, x: vuln.Item, y: vuln.Item) bool {
    return x.score > y.score;
}

fn notify(a: std.mem.Allocator, cp: Comp, ver: []const u8, items: []vuln.Item) void {
    std.mem.sort(vuln.Item, items, {}, lessScore);
    var new_n: usize = 0;
    for (items) |it| new_n += @intFromBool(!it.analyzed);
    const top = items[0].score;
    const s = std.fmt.allocPrint(a, "脆弱性のおそれ: {s}{s}{s} に {d} 件{s}", .{
        cp.name,
        if (ver.len > 0) " " else "",
        ver,
        items.len,
        if (top > 0) std.fmt.allocPrint(a, "(最大 CVSS {d:.1})", .{top}) catch "" else if (new_n > 0) "(新しい・要確認)" else "",
    }) catch return;
    var body = std.ArrayList(u8).init(a);
    for (items[0..@min(items.len, 3)]) |it| {
        body.writer().print("{s}{s} {s}{s} · {s}\n", .{ it.id, if (it.analyzed) "" else "(未分析)", if (it.sev.len > 0) it.sev else "", if (it.score > 0) std.fmt.allocPrint(a, " {d:.1}", .{it.score}) catch "" else "", it.desc[0..@min(it.desc.len, 110)] }) catch {};
    }
    if (items.len > 3) body.writer().print("ほか {d} 件 · NVD(版の番号で判定。配布元の修正は見ない)", .{items.len - 3}) catch {};
    emit(.{ .k = "vuln", .lv = @as(u8, if (top >= 7) 1 else 0), .s = s, .b = body.items });
}

fn printReport(cp: Comp, ver: []const u8, items: []vuln.Item) void {
    const w = std.io.getStdOut().writer();
    std.mem.sort(vuln.Item, items, {}, lessScore);
    w.print("== {s} {s}: {d} 件\n", .{ cp.name, if (ver.len > 0) ver else "(版不明)", items.len }) catch {};
    for (items) |it| w.print("  {s} {s} {d:.1} {s} {s}\n", .{ it.id, if (it.sev.len > 0) it.sev else "-", it.score, it.published[0..@min(it.published.len, 10)], if (it.analyzed) "" else "(未分析)" }) catch {};
}

fn emit(v: anytype) void {
    var out = std.ArrayList(u8).init(std.heap.c_allocator);
    defer out.deinit();
    std.json.stringify(v, .{}, out.writer()) catch return;
    out.append('\n') catch return;
    // 親(ame-shell)が終わったら終わる
    std.io.getStdOut().writeAll(out.items) catch std.process.exit(0);
}

/// pacman -Q: 「freetype2 2.13.3-1」(1: のような epoch・-1 の改訂・glibc の +r3+g… は外す)
fn pacman(a: std.mem.Allocator, m: *std.StringHashMap([]const u8)) std.StringHashMap([]const u8) {
    mgr = 1;
    const r = @import("ame_lib").run.run(.{ .allocator = a, .argv = &.{ "pacman", "-Q" }, .max_output_bytes = 16 << 20 }) catch return m.*;
    var it = std.mem.tokenizeScalar(u8, r.stdout, '\n');
    while (it.next()) |l| {
        const sp = std.mem.indexOfScalar(u8, l, ' ') orelse continue;
        var v = l[sp + 1 ..];
        if (std.mem.indexOfScalar(u8, v, ':')) |c| v = v[c + 1 ..];
        if (std.mem.lastIndexOfScalar(u8, v, '-')) |d| v = v[0..d];
        if (std.mem.indexOfScalar(u8, v, '+')) |p| v = v[0..p];
        m.put(l[0..sp], v) catch {};
    }
    return m.*;
}
