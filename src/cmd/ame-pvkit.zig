// ame-pvkit: AviUtl の PV キット(.aup と、歌詞・飾りの動画や画像の入ったフォルダ)を、踊りに重ねる 1 本の動画にまとめる。
//
//   ame-pvkit <キットのフォルダか .aup> <保存先.mp4>
//
// 出来る動画は、上の半分が色(不透明度を掛けたもの)、下の半分が不透明度。透明な所のある動画を、GPU の復号(H.264)で流すため。
// 時刻表の読み方は src/lib/aup.zig。スクリプトの演出・文字のオブジェクト・音は入らない。
// 終了コード: 0 保存した / 1 読めない・ffmpeg が無い / 2 使い方の誤り
const std = @import("std");
const aup = @import("ame_lib").aup;
const c = @cImport(@cInclude("iconv.h"));

fn die(comptime msg: []const u8, args: anytype) noreturn {
    std.io.getStdErr().writer().print("ame-pvkit: " ++ msg ++ "\n", args) catch {};
    std.process.exit(1);
}

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    const a = arena.allocator();
    const args = try std.process.argsAlloc(a);
    if (args.len != 3) {
        std.io.getStdErr().writeAll("使い方: ame-pvkit <キットのフォルダか .aup> <保存先.mp4>\n") catch {};
        std.process.exit(2);
    }
    const one = std.ascii.endsWithIgnoreCase(args[1], ".aup"); // フォルダなら、中のいちばん大きい .aup
    const root = if (one) std.fs.path.dirname(args[1]) orelse "." else args[1];
    var dir = std.fs.cwd().openDir(root, .{ .iterate = true }) catch die("フォルダを開けません: {s}", .{root});
    defer dir.close();
    var nb: [1024]u8 = undefined;
    const name = if (one) std.fs.path.basename(args[1]) else aup.find(dir, &nb) orelse die("AviUtl のプロジェクト(.aup)がありません: {s}", .{root});
    const data = dir.readFileAlloc(a, name, 256 << 20) catch die("プロジェクトを読めません", .{});
    const pr = aup.parse(a, data) catch |e| die("プロジェクトの中身を読めません({s})", .{@errorName(e)});

    // キットに入っていないもの(自分で書き出す MMD の動画など)は飛ばす
    var items = std.ArrayList(aup.Item).init(a);
    var files = std.ArrayList([]const u8).init(a);
    for (pr.items) |it| {
        const path = if (it.kind == .fill) "" else try std.fs.path.join(a, &.{ root, findFile(a, dir, it.name) orelse continue });
        try items.append(it);
        try files.append(path);
    }
    const media = for (items.items) |it| {
        if (it.kind != .fill) break true;
    } else false;
    if (!media) die("プロジェクトの中の動画・画像が、フォルダにありません", .{});

    if (std.fs.path.dirname(args[2])) |d| std.fs.cwd().makePath(d) catch {};
    const part = try std.fmt.allocPrint(a, "{s}.part", .{args[2]});
    const argv = try ffmpegArgs(a, pr, items.items, files.items, part);
    var ch = std.process.Child.init(argv, a);
    ch.stdin_behavior = .Ignore;
    const term = ch.spawnAndWait() catch die("ffmpeg を起動できません(ffmpeg を入れてください)", .{});
    if (term != .Exited or term.Exited != 0) {
        std.fs.cwd().deleteFile(part) catch {};
        die("ffmpeg が失敗しました", .{});
    }
    try std.fs.cwd().rename(part, args[2]);
}

/// プロジェクトに書いてある名前(Shift-JIS)のファイル。zip の展開の仕方で、ディスクの名前は Shift-JIS のままのことも UTF-8 のこともある
fn findFile(a: std.mem.Allocator, dir: std.fs.Dir, name: []const u8) ?[]const u8 {
    if (dir.access(name, .{})) |_| return name else |_| {}
    const u = utf8(a, name) orelse return null;
    return if (dir.access(u, .{})) |_| u else |_| null;
}

fn utf8(a: std.mem.Allocator, s: []const u8) ?[]const u8 {
    const cd = c.iconv_open("UTF-8", "SHIFT_JIS");
    if (cd == @as(c.iconv_t, @ptrFromInt(std.math.maxInt(usize)))) return null;
    defer _ = c.iconv_close(cd);
    const out = a.alloc(u8, s.len * 3 + 4) catch return null;
    var ip: [*c]u8 = @constCast(s.ptr);
    var il: usize = s.len;
    var op: [*c]u8 = out.ptr;
    var ol: usize = out.len;
    if (c.iconv(cd, &ip, &il, &op, &ol) == std.math.maxInt(usize) or il != 0) return null;
    return out[0 .. out.len - ol];
}

fn ffmpegArgs(a: std.mem.Allocator, pr: aup.Project, items: []const aup.Item, files: []const []const u8, out: []const u8) ![]const []const u8 {
    const fps = @as(f64, @floatFromInt(pr.rate)) / @as(f64, @floatFromInt(pr.scale));
    var total: u32 = 0;
    for (items) |it| total = @max(total, it.end + 1);
    var v = std.ArrayList([]const u8).init(a);
    try v.appendSlice(&.{ "ffmpeg", "-hide_banner", "-loglevel", "error", "-nostdin", "-y" });
    var g = std.ArrayList(u8).init(a);
    const w = g.writer();
    try w.print("color=c=black@0:s={d}x{d}:r={d}/{d}:d={d:.4},format=gbrap[b0];", .{ pr.w, pr.h, pr.rate, pr.scale, @as(f64, @floatFromInt(total)) / fps });
    var n_in: usize = 0;
    for (items, files, 0..) |it, file, k| {
        const st = @as(f64, @floatFromInt(it.begin)) / fps;
        const len = @as(f64, @floatFromInt(it.end + 1 - it.begin)) / fps;
        switch (it.kind) {
            .fill => try w.print("color=c=0x{x:0>6}:s={d}x{d}:r={d}/{d}:d={d:.4},format=gbrap", .{ it.color, pr.w, pr.h, pr.rate, pr.scale, len }),
            .image, .video => {
                if (it.kind == .image) try v.appendSlice(&.{ "-loop", "1", "-framerate", try std.fmt.allocPrint(a, "{d}/{d}", .{ pr.rate, pr.scale }) });
                if (it.from > 0) try v.appendSlice(&.{ "-ss", try std.fmt.allocPrint(a, "{d:.4}", .{@as(f64, @floatFromInt(it.from)) / fps}) });
                try v.appendSlice(&.{ "-t", try std.fmt.allocPrint(a, "{d:.4}", .{len}), "-i", try std.fmt.allocPrint(a, "file:{s}", .{file}) });
                try w.print("[{d}:v]format=gbrap", .{n_in});
                n_in += 1;
            },
        }
        if (it.zoom != 1) try w.print(",scale=iw*{d:.4}:ih*{d:.4}", .{ it.zoom, it.zoom });
        // 透明度: 消える・現れるは fade(まっすぐ)。途中までの変化は平均の濃さ
        if (it.alpha[0] > it.alpha[1] and it.alpha[1] == 0) {
            try w.print(",fade=t=out:st=0:d={d:.4}:alpha=1", .{len});
        } else if (it.alpha[1] > it.alpha[0] and it.alpha[0] == 0) {
            try w.print(",fade=t=in:st=0:d={d:.4}:alpha=1", .{len});
        }
        const top = if (it.alpha[0] != it.alpha[1] and @min(it.alpha[0], it.alpha[1]) == 0) @max(it.alpha[0], it.alpha[1]) else (it.alpha[0] + it.alpha[1]) / 2;
        if (top < 1) try w.print(",colorchannelmixer=aa={d:.4}", .{top});
        try w.print(",setpts=PTS-STARTPTS+{d:.4}/TB[i{d}];", .{ st, k });
        const e = [2]f64{ st, len };
        try w.print("[b{d}][i{d}]overlay=format=gbrp:eof_action=pass:x='(W-w)/2+{s}':y='(H-h)/2+{s}'[b{d}];", .{ k, k, try move(a, it.x, e), try move(a, it.y, e), k + 1 });
    }
    try w.print("[b{d}]split[c][d];[c]premultiply=inplace=1,format=gbrp[c1];[d]alphaextract,format=gray,format=gbrp[d1];[c1][d1]vstack,scale=out_color_matrix=bt709:out_range=tv,format=yuv420p[o]", .{items.len});
    try v.appendSlice(&.{ "-filter_complex", g.items, "-map", "[o]", "-an", "-c:v", "libx264", "-preset", "veryfast", "-crf", "18", "-g", "48", "-bf", "0", "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709", "-color_range", "tv", "-movflags", "+faststart", "-f", "mp4", try std.fmt.allocPrint(a, "file:{s}", .{out}) });
    return v.items;
}

fn move(a: std.mem.Allocator, r: [2]f32, e: [2]f64) ![]const u8 {
    if (r[0] == r[1]) return std.fmt.allocPrint(a, "({d:.1})", .{r[0]});
    return std.fmt.allocPrint(a, "({d:.1}+({d:.1})*(t-{d:.4})/{d:.4})", .{ r[0], r[1] - r[0], e[0], e[1] });
}
