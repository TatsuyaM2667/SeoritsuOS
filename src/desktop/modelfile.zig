// キャラクター・ステージのファイルを読む所。ame-pack(src/pack_main.zig)が縮めたものも、そのまま読む:
//   * 絵:     Body.png の代わりに Body.png.webp(可逆の WebP。libwebp は実行時に探す)
//   * モデル: 名前は .pmx のまま、中身が zstd(モデルの選び方や、性格・見本の絵の覚え書きが道で決まっているため)
const std = @import("std");
const sjis = @import("../platform/sjis.zig");

const log = std.log.scoped(.model);
extern "c" fn stbi_load(path: [*:0]const u8, w: *c_int, h: *c_int, n: *c_int, want: c_int) ?[*]u8;

pub const ZSTD_MAGIC = "\x28\xb5\x2f\xfd";
pub const MAX_BYTES = 512 << 20;

/// Windows 流のテクスチャの道(\ 区切り・大文字小文字を区別しない)を、このモデルのフォルダから探す。
/// 元の絵が無ければ、縮めた絵(名前の後ろに .webp)
pub fn resolve(dir: []const u8, rel: []const u8, buf: []u8) ?[:0]const u8 {
    var cur = std.fmt.bufPrint(buf, "{s}", .{dir}) catch return null;
    var it = std.mem.tokenizeAny(u8, rel, "\\/");
    while (it.next()) |part| {
        const base_len = cur.len;
        const p = std.fmt.bufPrint(buf[base_len..], "/{s}", .{part}) catch return null;
        cur = buf[0 .. base_len + p.len];
        std.fs.cwd().access(cur, .{}) catch {
            var d = std.fs.cwd().openDir(buf[0..base_len], .{ .iterate = true }) catch return null;
            defer d.close();
            var nb: [512]u8 = undefined;
            const found = findName(d, part, "", &nb) orelse findName(d, part, ".webp", &nb) orelse return null;
            const q = std.fmt.bufPrint(buf[base_len..], "/{s}", .{found}) catch return null;
            cur = buf[0 .. base_len + q.len];
        };
    }
    if (cur.len >= buf.len) return null;
    buf[cur.len] = 0;
    return buf[0..cur.len :0];
}

/// 大文字小文字だけ違う名前・名前を変換せずに展開した zip の Shift-JIS(日本)・GBK(中国)のバイトの名前を探す
fn findName(d: std.fs.Dir, part: []const u8, ext: []const u8, out: []u8) ?[]const u8 {
    var di = d.iterate();
    while (di.next() catch null) |ent| {
        if (ent.name.len > out.len or !std.ascii.endsWithIgnoreCase(ent.name, ext)) continue;
        const name = ent.name[0 .. ent.name.len - ext.len];
        var db: [512]u8 = undefined;
        const same = std.ascii.eqlIgnoreCase(name, part) or (!std.unicode.utf8ValidateSlice(name) and for ([_][*:0]const u8{ "SHIFT_JIS", "GBK" }) |cs| {
            if (sjis.decode(cs, name, &db)) |x| if (std.ascii.eqlIgnoreCase(x, part)) break true;
        } else false);
        if (!same) continue;
        @memcpy(out[0..ent.name.len], ent.name);
        return out[0..ent.name.len];
    }
    return null;
}

/// 絵を RGBA で読む。free(stbi_image_free)で手放す
pub fn loadImage(path: [:0]const u8, w: *c_int, h: *c_int) ?[*]u8 {
    if (std.ascii.endsWithIgnoreCase(path, ".webp")) return loadWebp(path, w, h);
    var n: c_int = 0;
    return stbi_load(path.ptr, w, h, &n, 4);
}

const Webp = struct {
    info: *const fn ([*]const u8, usize, *c_int, *c_int) callconv(.C) c_int,
    decode: *const fn ([*]const u8, usize, [*]u8, usize, c_int) callconv(.C) ?[*]u8,
};

/// libwebp(FFmpeg などが使うもの)。ヘッダの要る依存にはせず、縮めた絵があるときだけ開く
fn webp() ?Webp {
    const S = struct {
        var v: ?Webp = null;
        var once = std.once(open);
        fn open() void {
            for ([_][]const u8{ "libwebp.so.7", "libwebpdecoder.so.3", "libwebp.so" }) |n| {
                var lib = std.DynLib.open(n) catch continue;
                v = .{
                    .info = lib.lookup(@TypeOf(@as(Webp, undefined).info), "WebPGetInfo") orelse continue,
                    .decode = lib.lookup(@TypeOf(@as(Webp, undefined).decode), "WebPDecodeRGBAInto") orelse continue,
                };
                return;
            }
            log.warn("libwebp がありません: 縮めたモデルの絵を出せません(パッケージ libwebp を入れてください)", .{});
        }
    };
    S.once.call();
    return S.v;
}

fn loadWebp(path: [:0]const u8, w: *c_int, h: *c_int) ?[*]u8 {
    const lib = webp() orelse return null;
    const data = std.fs.cwd().readFileAlloc(std.heap.c_allocator, path, MAX_BYTES) catch return null;
    defer std.heap.c_allocator.free(data);
    return decodeWebp(lib, data, w, h);
}

fn decodeWebp(lib: Webp, data: []const u8, w: *c_int, h: *c_int) ?[*]u8 {
    if (lib.info(data.ptr, data.len, w, h) == 0 or w.* <= 0 or h.* <= 0) return null;
    const row: usize = @as(usize, @intCast(w.*)) * 4;
    const size = row * @as(usize, @intCast(h.*));
    const px: [*]u8 = @ptrCast(std.c.malloc(size) orelse return null);
    if (lib.decode(data.ptr, data.len, px, size, @intCast(row)) == null) {
        std.c.free(px);
        return null;
    }
    return px;
}

/// モデルのファイルを読む(zstd なら戻す)。a で確保
pub fn read(a: std.mem.Allocator, path: []const u8) ![]u8 {
    const data = try std.fs.cwd().readFileAlloc(a, path, MAX_BYTES);
    if (!std.mem.startsWith(u8, data, ZSTD_MAGIC)) return data;
    defer a.free(data);
    if (unzstd(a, data)) |x| return x;
    return std.compress.zstd.decompress.decodeAlloc(a, data, true, 128 << 20);
}

/// libzstd で戻す(std の約 10 倍速い)。無い・大きさが書かれていない・壊れているときは null(std で読み直す)
fn unzstd(a: std.mem.Allocator, data: []const u8) ?[]u8 {
    var lib = std.DynLib.open("libzstd.so.1") catch return null;
    defer lib.close();
    const sizeOf = lib.lookup(*const fn ([*]const u8, usize) callconv(.C) c_ulonglong, "ZSTD_getFrameContentSize") orelse return null;
    const decompress = lib.lookup(*const fn ([*]u8, usize, [*]const u8, usize) callconv(.C) usize, "ZSTD_decompress") orelse return null;
    const n = sizeOf(data.ptr, data.len);
    if (n == 0 or n > MAX_BYTES) return null;
    const out = a.alloc(u8, @intCast(n)) catch return null;
    if (decompress(out.ptr, out.len, data.ptr, data.len) == out.len) return out;
    a.free(out);
    return null;
}

test "絵の探し方: 大文字小文字・Shift-JIS の名前・縮めた絵" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var rb: [512]u8 = undefined;
    const root = try tmp.dir.realpath(".", &rb);
    try tmp.dir.makePath("Tex");
    // 「顔」= 8A E7(Shift-JIS)
    for ([_][]const u8{ "Tex/body.PNG", "Tex/hair.png.webp", "Tex/\x8a\xe7.png", "Tex/Both.png", "Tex/Both.png.webp", "Tex/\x8a\xe72.png.webp" }) |n| (try tmp.dir.createFile(n, .{})).close();
    const cases = [_][2][]const u8{
        .{ "tex\\Body.png", "/Tex/body.PNG" },
        .{ "tex/Hair.png", "/Tex/hair.png.webp" },
        .{ "Tex\\顔.png", "/Tex/\x8a\xe7.png" },
        .{ "Tex\\顔2.png", "/Tex/\x8a\xe72.png.webp" },
        .{ "Tex\\Both.png", "/Tex/Both.png" }, // 元の絵があれば、そちら
    };
    for (cases) |cs| {
        var b: [1024]u8 = undefined;
        const p = resolve(root, cs[0], &b) orelse return error.NotFound;
        try std.testing.expectEqualStrings(cs[1], p[root.len..]);
    }
    var b: [1024]u8 = undefined;
    try std.testing.expect(resolve(root, "tex/none.png", &b) == null);
}

test "zstd のモデル: libzstd でも std でも同じに戻る。大きさが嘘なら使わない" {
    const a = std.testing.allocator;
    // 1 段だけの枠: 大きさ 3、圧縮しない塊「ame」
    var z = (ZSTD_MAGIC ++ "\x20\x03\x19\x00\x00ame").*;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "m.pmx", .data = &z });
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const got = try read(a, try tmp.dir.realpath("m.pmx", &pb));
    defer a.free(got);
    try std.testing.expectEqualStrings("ame", got);
    const plain = try std.compress.zstd.decompress.decodeAlloc(a, &z, true, 128 << 20);
    defer a.free(plain);
    try std.testing.expectEqualStrings("ame", plain);
    z[5] = 9;
    try std.testing.expectEqual(null, unzstd(a, &z));
}
