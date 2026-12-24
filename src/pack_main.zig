// ame-pack: 入れたキャラクター・ステージを、見た目を変えずに小さくする。
//
//   ame-pack                     characters と stages の全部
//   ame-pack <フォルダ>…         その中の 1 つ(characters/<名前>・stages/<名前>)だけ
//   ame-pack -n …                調べるだけ(何も書き換えない)
//   ame-pack restore             元に戻す(originals から)
//
//   * 描くのに使う絵 → 画面に出す最大の大きさ(キャラクター 2048・ステージ 4096)に、ame-shell と同じ計算で縮めて、可逆の WebP に
//   * モデルの形(.pmx)→ zstd(名前はそのまま)
//   * どのモデルも読まない絵 → どける
// 書いたものはその場で読み戻し、ame-shell が受け取る中身と 1 バイトでも違えば元のまま残す。
// 元のファイルは消さずに ~/.local/share/ame-shell/originals へ動かす(空きが増えるのは、それを消したとき)。
// リンクで入れたキャラクター(よそのフォルダ)には触らない。
const std = @import("std");
const lib = @import("ame_lib");
const pmx = @import("ame-character").pmx;
const mf = @import("desktop/modelfile.zig");

const Paths = std.StringArrayHashMapUnmanaged(void);
var gpa: std.mem.Allocator = undefined;
var dry = false;

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.io.getStdErr().writer().print("ame-pack: " ++ fmt ++ "\n", args) catch {};
    std.process.exit(1);
}
fn say(comptime fmt: []const u8, args: anytype) void {
    std.io.getStdOut().writer().print(fmt ++ "\n", args) catch {};
}

// ---------------- libwebp・libzstd(実行時に開く) ----------------

/// webp/encode.h の WebPConfig(ABI 0x02xx)
const Config = extern struct { lossless: c_int, quality: f32, method: c_int, rest: [21]c_int, exact: c_int, tail: [4]c_int };
/// webp/encode.h の WebPPicture(同じく)
const Picture = extern struct {
    use_argb: c_int,
    colorspace: c_int,
    width: c_int,
    height: c_int,
    yuv: [3]?[*]u8,
    y_stride: c_int,
    uv_stride: c_int,
    a: ?[*]u8,
    a_stride: c_int,
    pad1: [2]u32,
    argb: ?[*]u32,
    argb_stride: c_int,
    pad2: [3]u32,
    writer: ?*const fn ([*]const u8, usize, *const Picture) callconv(.C) c_int,
    custom: ?*anyopaque,
    extra_info_type: c_int,
    extra_info: ?[*]u8,
    stats: ?*anyopaque,
    error_code: c_int,
    progress: ?*anyopaque,
    user_data: ?*anyopaque,
    pad3: [3]u32,
    pad45: [2]?[*]u8,
    pad6: [8]u32,
    memory: ?*anyopaque,
    memory_argb: ?*anyopaque,
    pad7: [2]?*anyopaque,
};
const ABI = 0x0210;
comptime {
    // libwebp 1.6.0 の webp/encode.h を C で測った値
    if (@sizeOf(usize) == 8) for ([_][2]usize{ .{ @sizeOf(Config), 116 }, .{ @offsetOf(Config, "exact"), 96 }, .{ @sizeOf(Picture), 256 }, .{ @offsetOf(Picture, "argb"), 72 }, .{ @offsetOf(Picture, "writer"), 96 }, .{ @offsetOf(Picture, "custom"), 104 }, .{ @offsetOf(Picture, "memory_argb"), 232 } }) |x| std.debug.assert(x[0] == x[1]);
}
const Lib = struct {
    configInit: *const fn (*Config, c_int, f32, c_int) callconv(.C) c_int,
    pictureInit: *const fn (*Picture, c_int) callconv(.C) c_int,
    import: *const fn (*Picture, [*]const u8, c_int) callconv(.C) c_int,
    encode: *const fn (*const Config, *Picture) callconv(.C) c_int,
    pictureFree: *const fn (*Picture) callconv(.C) void,
    zBound: *const fn (usize) callconv(.C) usize,
    zCompress: *const fn ([*]u8, usize, [*]const u8, usize, c_int) callconv(.C) usize,
    zIsError: *const fn (usize) callconv(.C) c_uint,
};
var L: Lib = undefined;

fn openLibs() void {
    var w = std.DynLib.open("libwebp.so.7") catch fail("libwebp がありません", .{});
    var z = std.DynLib.open("libzstd.so.1") catch fail("libzstd がありません", .{});
    inline for (.{ .{ "configInit", "WebPConfigInitInternal" }, .{ "pictureInit", "WebPPictureInitInternal" }, .{ "import", "WebPPictureImportRGBA" }, .{ "encode", "WebPEncode" }, .{ "pictureFree", "WebPPictureFree" }, .{ "zBound", "ZSTD_compressBound" }, .{ "zCompress", "ZSTD_compress" }, .{ "zIsError", "ZSTD_isError" } }) |x| {
        var l = if (x[0][0] == 'z') &z else &w;
        @field(L, x[0]) = l.lookup(@TypeOf(@field(L, x[0])), x[1]) orelse fail("{s} が見つかりません", .{x[1]});
    }
}

const Out = std.ArrayList(u8);
fn webpWrite(data: [*]const u8, n: usize, pic: *const Picture) callconv(.C) c_int {
    const o: *Out = @ptrCast(@alignCast(pic.custom.?));
    o.appendSlice(data[0..n]) catch return 0;
    return 1;
}

/// 可逆(透明な所の色も残す)
fn webp(px: [*]const u8, w: c_int, h: c_int, out: *Out) !void {
    var cfg: Config = undefined;
    var pic: Picture = undefined;
    if (L.configInit(&cfg, 0, 75, ABI) == 0 or L.pictureInit(&pic, ABI) == 0) return error.WebpVersion;
    defer L.pictureFree(&pic);
    cfg.lossless = 1;
    cfg.method = 4;
    cfg.exact = 1;
    pic.use_argb = 1;
    pic.width = w;
    pic.height = h;
    pic.writer = webpWrite;
    pic.custom = out;
    if (L.import(&pic, px, w * 4) == 0 or L.encode(&cfg, &pic) == 0) return error.Webp;
}

// ---------------- 1 つのフォルダ ----------------

const Tally = struct {
    lock: std.Thread.Mutex = .{},
    before: u64 = 0,
    after: u64 = 0,
    images: usize = 0,
    models: usize = 0,
    unused: usize = 0,
    unused_bytes: u64 = 0,
    kept: usize = 0,
    fn add(self: *Tally, before: u64, after: u64, comptime what: []const u8) void {
        self.lock.lock();
        defer self.lock.unlock();
        self.before += before;
        self.after += after;
        @field(self, what) += 1;
    }
};

const Job = struct { base: []const u8, rel: []const u8, limit: c_int, t: *Tally };

fn full(buf: []u8, base: []const u8, rel: []const u8) ![:0]const u8 {
    return std.fmt.bufPrintZ(buf, "{s}/{s}", .{ base, rel });
}

/// base/characters/x → base/originals/characters/x へ動かす。もうあるものは上書きしない
fn stash(base: []const u8, rel: []const u8) !void {
    var fb: [2048]u8 = undefined;
    var tb: [2048]u8 = undefined;
    const from = try full(&fb, base, rel);
    const to = try std.fmt.bufPrintZ(&tb, "{s}/originals/{s}", .{ base, rel });
    if (std.fs.cwd().access(to, .{})) |_| return error.AlreadyStashed else |_| {}
    try std.fs.cwd().makePath(std.fs.path.dirname(to).?);
    try std.fs.cwd().rename(from, to);
}

/// data を一時ファイルに書き、ディスクに届いてから名前を付ける。日付は元のまま
fn writeAs(path: [:0]const u8, data: []const u8, st: std.fs.File.Stat) !void {
    var af = try std.fs.cwd().atomicFile(path, .{});
    defer af.deinit();
    try af.file.writeAll(data);
    try af.file.updateTimes(st.atime, st.mtime);
    try af.file.sync();
    try af.finish();
}

fn image(j: Job) void {
    imageE(j) catch |e| {
        say("  そのまま: {s}({s})", .{ j.rel, @errorName(e) });
        j.t.add(0, 0, "kept");
    };
}

fn imageE(j: Job) !void {
    var pb: [2048]u8 = undefined;
    const path = try full(&pb, j.base, j.rel);
    const st = try std.fs.cwd().statFile(path);
    var w: c_int = 0;
    var h: c_int = 0;
    const px = mf.loadImage(path, &w, &h) orelse return error.CannotRead;
    defer std.c.free(px);
    while (w > j.limit or h > j.limit) lib.pixels.halveInPlace(px, &w, &h);
    var out = Out.init(gpa);
    defer out.deinit();
    try webp(px, w, h, &out);
    // 小さくならないもの(JPEG など)は触らない
    if (out.items.len >= st.size) return j.t.add(st.size, st.size, "kept");
    if (!dry) {
        var ob: [2048]u8 = undefined;
        const to = try std.fmt.bufPrintZ(&ob, "{s}.webp", .{path});
        if (std.fs.cwd().access(to, .{})) |_| return error.WebpExists else |_| {}
        try writeAs(to, out.items, st);
        errdefer std.fs.cwd().deleteFile(to) catch {};
        // 書いたものを ame-shell と同じ読み方で読み戻して比べる
        var w2: c_int = 0;
        var h2: c_int = 0;
        const back = mf.loadImage(to, &w2, &h2) orelse return error.CannotReadBack;
        defer std.c.free(back);
        const n = @as(usize, @intCast(w)) * @as(usize, @intCast(h)) * 4;
        if (w2 != w or h2 != h or !std.mem.eql(u8, px[0..n], back[0..n])) return error.NotSame;
        try stash(j.base, j.rel);
    }
    j.t.add(st.size, out.items.len, "images");
}

const Model = struct { rel: []const u8, size: u64, depth: usize, packed_: []const u8 = "", raw: []const u8 = "" };

/// ame-shell・ame-character のモデルの選び方: いちばん浅い所の、いちばん大きいもの(.vrm・.glb も)
fn pick(models: []const Model, after: bool) usize {
    var best: usize = 0;
    for (models, 0..) |m, i| {
        const b = models[best];
        const s = if (after and m.packed_.len > 0) m.packed_.len else m.size;
        const bs = if (after and b.packed_.len > 0) b.packed_.len else b.size;
        if (m.depth < b.depth or (m.depth == b.depth and s > bs)) best = i;
    }
    return best;
}

fn squeeze(m: *Model, base: []const u8) void {
    var pb: [2048]u8 = undefined;
    const p = full(&pb, base, m.rel) catch return;
    const raw = std.fs.cwd().readFileAlloc(gpa, p, mf.MAX_BYTES) catch return;
    if (std.mem.startsWith(u8, raw, mf.ZSTD_MAGIC)) return gpa.free(raw);
    const out = gpa.alloc(u8, L.zBound(raw.len)) catch return;
    const n = L.zCompress(out.ptr, out.len, raw.ptr, raw.len, 12);
    if (L.zIsError(n) != 0 or n >= raw.len) return;
    m.packed_ = out[0..n];
    m.raw = raw;
}

fn isImage(n: []const u8) bool {
    for ([_][]const u8{ ".png", ".tga", ".bmp", ".jpg", ".jpeg", ".dds", ".psd" }) |e| if (std.ascii.endsWithIgnoreCase(n, e)) return true;
    return false;
}

fn folder(base: []const u8, kind: []const u8, name: []const u8, pool: *std.Thread.Pool, total: *Tally) !void {
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const stage = std.mem.eql(u8, kind, "stages");
    const top = try std.fmt.allocPrint(a, "{s}/{s}", .{ kind, name });
    var dir = try std.fs.cwd().openDir(try std.fmt.allocPrint(a, "{s}/{s}", .{ base, top }), .{ .iterate = true, .no_follow = true });
    defer dir.close();
    var walker = try dir.walk(a);
    var models = std.ArrayList(Model).init(a);
    var images = std.ArrayList(Model).init(a);
    var foreign = false;
    while (try walker.next()) |e| {
        if (e.kind != .file) continue;
        const m = Model{ .rel = try std.fmt.allocPrint(a, "{s}/{s}", .{ top, e.path }), .size = (try dir.statFile(e.path)).size, .depth = std.mem.count(u8, e.path, "/") };
        const ends = std.ascii.endsWithIgnoreCase;
        if (ends(e.basename, ".pmx") or ends(e.basename, ".vrm") or ends(e.basename, ".glb")) try models.append(m);
        if (ends(e.basename, ".pmd") or ends(e.basename, ".x") or ends(e.basename, ".gltf")) foreign = true;
        if (isImage(e.basename)) try images.append(m);
    }
    if (models.items.len == 0) return say("{s}: モデルが無いので飛ばします", .{top});

    // どの絵を使うか(ame-shell と同じ探し方で)
    var used = Paths{}; // 描く材質が使う
    var seen = Paths{}; // 名前だけ出てくる(光沢・トゥーンなど)
    for (models.items) |m| {
        if (!std.ascii.endsWithIgnoreCase(m.rel, ".pmx")) continue;
        var pb: [2048]u8 = undefined;
        const path = try full(&pb, base, m.rel);
        const data = try mf.read(a, path);
        var model = pmx.parse(gpa, data) catch |e| return say("{s}: {s} を読めないので飛ばします({s})", .{ top, m.rel, @errorName(e) });
        defer model.deinit();
        a.free(data);
        for (model.textures, 0..) |rel, ti| {
            var rb: [2048]u8 = undefined;
            const p = mf.resolve(std.fs.path.dirname(path).?, rel, &rb) orelse continue;
            // "tex/../tex/a.png" のような道もそろえて、このフォルダの中のものだけ
            const real = std.fs.cwd().realpathAlloc(a, p) catch continue;
            if (!std.mem.startsWith(u8, real, base) or !std.mem.startsWith(u8, real[base.len + 1 ..], top)) continue;
            const draws = for (model.materials) |mt| {
                if (mt.texture == @as(i32, @intCast(ti)) and mt.index_count > 0) break true;
            } else false;
            try (if (draws) &used else &seen).put(a, real[base.len + 1 ..], {});
        }
    }

    var t = Tally{};
    // 壁紙の一覧の見本になる絵(いちばん浅い所の、いちばん大きい png・jpg)は残す
    var keep: ?usize = null;
    if (stage) for (images.items, 0..) |m, i| {
        if (!std.ascii.endsWithIgnoreCase(m.rel, ".png") and !std.ascii.endsWithIgnoreCase(m.rel, ".jpg") and !std.ascii.endsWithIgnoreCase(m.rel, ".jpeg")) continue;
        const b = if (keep) |k| images.items[k] else m;
        if (keep == null or m.depth < b.depth or (m.depth == b.depth and m.size > b.size)) keep = i;
    };
    var wg = std.Thread.WaitGroup{};
    for (images.items, 0..) |m, i| {
        if (keep == i) continue;
        if (used.contains(m.rel)) {
            pool.spawnWg(&wg, image, .{Job{ .base = base, .rel = m.rel, .limit = if (stage) 4096 else 2048, .t = &t }});
        } else if (!seen.contains(m.rel) and !foreign) {
            // ame-shell の読まない形式(.pmd など)のモデルもあるフォルダでは、絵をどけない
            if (!dry) try stash(base, m.rel);
            t.unused += 1;
            t.unused_bytes += m.size;
        }
    }
    for (models.items) |*m| if (std.ascii.endsWithIgnoreCase(m.rel, ".pmx")) pool.spawnWg(&wg, squeeze, .{ m, base });
    pool.waitAndWork(&wg);
    defer for (models.items) |m| if (m.raw.len > 0) gpa.free(m.raw);
    // 縮めると別のモデルが選ばれるときは、いま選ばれるものだけ元の大きさのまま残す
    const chosen = pick(models.items, false);
    if (pick(models.items, true) != chosen) models.items[chosen].packed_ = "";
    for (models.items) |m| if (m.packed_.len > 0) {
        if (!dry) {
            var pb: [2048]u8 = undefined;
            const path = try full(&pb, base, m.rel);
            const st = try std.fs.cwd().statFile(path);
            const back = try std.compress.zstd.decompress.decodeAlloc(gpa, m.packed_, true, 128 << 20);
            defer gpa.free(back);
            if (!std.mem.eql(u8, back, m.raw)) return error.NotSame;
            try stash(base, m.rel);
            errdefer unstash(base, m.rel);
            try writeAs(path, m.packed_, st);
        }
        t.add(m.size, m.packed_.len, "models");
    };
    say("{s}: 絵 {d}・モデル {d} 個 {d:.1} → {d:.1} MB、使わない絵 {d} 個 {d:.1} MB{s}", .{ top, t.images, t.models, mb(t.before), mb(t.after), t.unused, mb(t.unused_bytes), if (t.kept > 0) "(小さくならないものは、そのまま)" else "" });
    total.before += t.before;
    total.after += t.after;
    total.images += t.images;
    total.models += t.models;
    total.unused += t.unused;
    total.unused_bytes += t.unused_bytes;
}

fn unstash(base: []const u8, rel: []const u8) void {
    var fb: [2048]u8 = undefined;
    var tb: [2048]u8 = undefined;
    const to = full(&tb, base, rel) catch return;
    const from = std.fmt.bufPrint(&fb, "{s}/originals/{s}", .{ base, rel }) catch return;
    std.fs.cwd().rename(from, to) catch {};
}

fn mb(n: u64) f64 {
    return @as(f64, @floatFromInt(n)) / 1e6;
}

/// originals のものを元の場所へ戻し、代わりに作った .webp を消す
fn restore(base: []const u8) !void {
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const od = try std.fmt.allocPrint(a, "{s}/originals", .{base});
    var dir = std.fs.cwd().openDir(od, .{ .iterate = true }) catch fail("{s} がありません", .{od});
    defer dir.close();
    var walker = try dir.walk(a);
    var list = std.ArrayList([]const u8).init(a);
    while (try walker.next()) |e| if (e.kind == .file) try list.append(try a.dupe(u8, e.path));
    for (list.items) |rel| {
        var fb: [2048]u8 = undefined;
        var tb: [2048]u8 = undefined;
        const to = try full(&tb, base, rel);
        try std.fs.cwd().makePath(std.fs.path.dirname(to).?);
        try std.fs.cwd().rename(try full(&fb, od, rel), to);
        std.fs.cwd().deleteFile(try std.fmt.bufPrint(&fb, "{s}.webp", .{to})) catch {};
    }
    say("{d} 個を元に戻しました", .{list.items.len});
}

pub fn main() !void {
    gpa = std.heap.c_allocator;
    var args = (try std.process.argsAlloc(gpa))[1..];
    var bb: [1024]u8 = undefined;
    const base = std.fs.cwd().realpathAlloc(gpa, lib.paths.dataFile(&bb, "") orelse fail("HOME がありません", .{})) catch fail("キャラクターもステージも入っていません", .{});
    if (args.len > 0 and std.mem.eql(u8, args[0], "restore")) return restore(base);
    if (args.len > 0 and std.mem.eql(u8, args[0], "-n")) {
        dry = true;
        args = args[1..];
    }
    openLibs();
    var pool: std.Thread.Pool = undefined;
    try pool.init(.{ .allocator = gpa, .n_jobs = @intCast(@max(1, (std.Thread.getCpuCount() catch 2) / 2)) });
    defer pool.deinit();
    var total = Tally{};
    if (args.len == 0) {
        for ([_][]const u8{ "characters", "stages" }) |kind| {
            var pb: [1024]u8 = undefined;
            var d = std.fs.cwd().openDir(try full(&pb, base, kind), .{ .iterate = true }) catch continue;
            defer d.close();
            var it = d.iterate();
            while (try it.next()) |e| if (e.kind == .directory) one(base, kind, e.name, &pool, &total);
        }
    } else for (args) |arg| {
        const real = std.fs.cwd().realpathAlloc(gpa, arg) catch fail("{s} がありません", .{arg});
        const name = std.fs.path.basename(real);
        const parent = std.fs.path.dirname(real) orelse "";
        const kind = std.fs.path.basename(parent);
        if (!std.mem.eql(u8, std.fs.path.dirname(parent) orelse "", base) or !(std.mem.eql(u8, kind, "characters") or std.mem.eql(u8, kind, "stages")))
            fail("{s}/characters か stages の中のフォルダを渡してください", .{base});
        one(base, kind, name, &pool, &total);
    }
    say("合計: 絵 {d}・モデル {d} 個 {d:.0} → {d:.0} MB、使わない絵 {d} 個 {d:.0} MB{s}", .{ total.images, total.models, mb(total.before), mb(total.after), total.unused, mb(total.unused_bytes), if (dry) "(調べただけ)" else "" });
    if (!dry and total.images + total.models + total.unused > 0) say("元のファイルは {s}/originals にあります。画面で確かめてから消すと、その分が空きます(戻すとき: ame-pack restore)", .{base});
}

fn one(base: []const u8, kind: []const u8, name: []const u8, pool: *std.Thread.Pool, total: *Tally) void {
    folder(base, kind, name, pool, total) catch |e| say("{s}/{s}: 途中でやめました({s})", .{ kind, name, @errorName(e) });
}

test "モデルの選び方は、縮めても変わらないことを確かめる" {
    const m = [_]Model{
        .{ .rel = "a.pmx", .size = 100, .depth = 1, .packed_ = "12345" },
        .{ .rel = "b.pmx", .size = 90, .depth = 1, .packed_ = "123456" },
        .{ .rel = "c.pmx", .size = 900, .depth = 2 },
    };
    try std.testing.expectEqual(@as(usize, 0), pick(&m, false));
    try std.testing.expectEqual(@as(usize, 1), pick(&m, true));
    // 選ばれるものを縮めなければ、変わらない
    var k = m;
    k[0].packed_ = "";
    try std.testing.expectEqual(@as(usize, 0), pick(&k, true));
}
