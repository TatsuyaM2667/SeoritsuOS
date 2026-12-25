// ame-fumi の字(Linux / FreeBSD): fontconfig で選び、FreeType で 1 字ずつ描いて覚える。
//
// 画面を CPU で描くので、ame-shell の字(gfx/text.zig。GPU 用の SDF)とは別に、描く大きさのままの濃さを持つ。
// shortcut: 1 字ずつ左から並べる(アラビア語などのつながる字・右から左の並びはしない)。要るようになったら HarfBuzz を足す
const std = @import("std");
const c = @cImport({
    @cInclude("ft2build.h");
    @cInclude("freetype/freetype.h");
    @cInclude("fontconfig/fontconfig.h");
});

pub const Glyph = struct {
    w: u32 = 0,
    h: u32 = 0,
    left: i32 = 0,
    top: i32 = 0,
    /// 濃さ(1 画素 1 バイト)
    cov: []const u8 = &.{},
    /// 色つきの絵文字(透明度を掛けてある ARGB)
    argb: []const u32 = &.{},
};

const Face = struct { ft: c.FT_Face, hash: u64 };

pub const Font = struct {
    gpa: std.mem.Allocator,
    ft: c.FT_Library,
    faces: std.ArrayList(Face),
    chain: [2][3]?u16 = .{.{null} ** 3} ** 2,
    which: std.AutoHashMap(u32, u16),
    adv: std.AutoHashMap(u32, f32),
    glyphs: std.AutoHashMap(u64, Glyph),
    arena: std.heap.ArenaAllocator,

    pub fn init(gpa: std.mem.Allocator) !Font {
        var ft: c.FT_Library = null;
        if (c.FT_Init_FreeType(&ft) != 0 or c.FcInit() == 0) return error.NoFonts;
        var f = Font{
            .gpa = gpa,
            .ft = ft,
            .faces = std.ArrayList(Face).init(gpa),
            .which = std.AutoHashMap(u32, u16).init(gpa),
            .adv = std.AutoHashMap(u32, f32).init(gpa),
            .glyphs = std.AutoHashMap(u64, Glyph).init(gpa),
            .arena = std.heap.ArenaAllocator.init(gpa),
        };
        // lang=ja だけだと、CJK の別の地域の字形が選ばれることがあるので、日本語のものを名指しする
        for ([2][2][:0]const u8{ .{ "Noto Sans CJK JP", "sans-serif:lang=ja" }, .{ "Noto Sans CJK JP:weight=bold", "sans-serif:lang=ja:weight=bold" } }, 0..) |names, b| {
            for (names, 0..) |n, i| {
                const pat = c.FcNameParse(n.ptr) orelse continue;
                defer c.FcPatternDestroy(pat);
                f.chain[b][i] = f.match(pat);
            }
        }
        if (f.chain[0][0] == null and f.chain[0][1] == null) return error.NoFonts;
        return f;
    }

    fn match(f: *Font, pat: *c.FcPattern) ?u16 {
        _ = c.FcConfigSubstitute(null, pat, c.FcMatchPattern);
        c.FcDefaultSubstitute(pat);
        var res: c.FcResult = undefined;
        const m = c.FcFontMatch(null, pat, &res) orelse return null;
        defer c.FcPatternDestroy(m);
        var file: [*c]c.FcChar8 = null;
        var index: c_int = 0;
        if (c.FcPatternGetString(m, c.FC_FILE, 0, &file) != c.FcResultMatch) return null;
        _ = c.FcPatternGetInteger(m, c.FC_INDEX, 0, &index);
        const h = std.hash.Wyhash.hash(@intCast(index), std.mem.sliceTo(file, 0));
        for (f.faces.items, 0..) |x, i| if (x.hash == h) return @intCast(i);
        var face: c.FT_Face = null;
        if (c.FT_New_Face(f.ft, file, index, &face) != 0) return null;
        // 決まった大きさの絵しか持たない字体(絵文字)は、いちばん大きいものを縮めて使う
        if (face.*.face_flags & c.FT_FACE_FLAG_SCALABLE == 0) {
            if (face.*.num_fixed_sizes < 1 or c.FT_Select_Size(face, face.*.num_fixed_sizes - 1) != 0) {
                _ = c.FT_Done_Face(face);
                return null;
            }
        }
        f.faces.append(.{ .ft = face, .hash = h }) catch return null;
        return @intCast(f.faces.items.len - 1);
    }

    fn faceOf(f: *Font, cp: u21, bold: bool) u16 {
        const key = @as(u32, cp) << 1 | @intFromBool(bold);
        if (f.which.get(key)) |x| return x;
        const first = f.chain[@intFromBool(bold)][0] orelse f.chain[@intFromBool(bold)][1] orelse f.chain[0][0] orelse f.chain[0][1].?;
        const got = blk: {
            for (f.chain[@intFromBool(bold)]) |x| if (x) |i| {
                if (c.FT_Get_Char_Index(f.faces.items[i].ft, cp) != 0) break :blk i;
            };
            const pat = c.FcPatternCreate() orelse break :blk first;
            defer c.FcPatternDestroy(pat);
            const cs = c.FcCharSetCreate();
            defer c.FcCharSetDestroy(cs);
            _ = c.FcCharSetAddChar(cs, cp);
            _ = c.FcPatternAddCharSet(pat, c.FC_CHARSET, cs);
            const i = f.match(pat) orelse break :blk first;
            break :blk if (c.FT_Get_Char_Index(f.faces.items[i].ft, cp) != 0) i else first;
        };
        f.which.put(key, got) catch {};
        return got;
    }

    /// 字の送り(字の大きさを 1 としたとき)
    pub fn advance(f: *Font, cp: u21, bold: bool) f32 {
        const key = @as(u32, cp) << 1 | @intFromBool(bold);
        if (f.adv.get(key)) |x| return x;
        const v: f32 = blk: {
            if (invisible(cp)) break :blk 0;
            const face = f.faceOf(cp, bold); // 字体が増えて並びが動くことがあるので、先に
            const ft = f.faces.items[face].ft;
            if (ft.*.face_flags & c.FT_FACE_FLAG_SCALABLE == 0) break :blk 1.25;
            if (c.FT_Load_Char(ft, cp, c.FT_LOAD_NO_SCALE) != 0) break :blk 0.5;
            break :blk @as(f32, @floatFromInt(ft.*.glyph.*.metrics.horiAdvance)) / @as(f32, @floatFromInt(@max(1, ft.*.units_per_EM)));
        };
        f.adv.put(key, v) catch {};
        return v;
    }

    pub fn glyph(f: *Font, cp: u21, bold: bool, px: f32) Glyph {
        const size: u16 = @intFromFloat(std.math.clamp(px * 4, 8, 4000));
        const key = @as(u64, size) << 32 | @as(u32, cp) << 1 | @intFromBool(bold);
        if (f.glyphs.get(key)) |g| return g;
        const g = f.render(cp, bold, @as(f32, @floatFromInt(size)) / 4) catch Glyph{};
        f.glyphs.put(key, g) catch {};
        return g;
    }

    /// 覚えた字が増えすぎたら捨てる(描き終わったあとに呼ぶ)
    pub fn trim(f: *Font) void {
        if (f.glyphs.count() < 6000) return;
        f.glyphs.clearRetainingCapacity();
        _ = f.arena.reset(.free_all);
    }

    fn render(f: *Font, cp: u21, bold: bool, px: f32) !Glyph {
        if (invisible(cp)) return .{};
        const face = f.faceOf(cp, bold);
        const ft = f.faces.items[face].ft;
        const fixed = ft.*.face_flags & c.FT_FACE_FLAG_SCALABLE == 0;
        if (!fixed) _ = c.FT_Set_Char_Size(ft, 0, @intFromFloat(px * 64), 72, 72);
        if (c.FT_Load_Char(ft, cp, c.FT_LOAD_RENDER | c.FT_LOAD_COLOR | c.FT_LOAD_TARGET_LIGHT) != 0) return .{};
        const s = ft.*.glyph;
        const b = s.*.bitmap;
        if (b.width == 0 or b.rows == 0 or b.pitch <= 0) return .{};
        const a = f.arena.allocator();
        if (b.pixel_mode == c.FT_PIXEL_MODE_GRAY) {
            const o = try a.alloc(u8, b.width * b.rows);
            for (0..b.rows) |y| @memcpy(o[y * b.width ..][0..b.width], b.buffer[y * @as(usize, @intCast(b.pitch)) ..][0..b.width]);
            return .{ .w = b.width, .h = b.rows, .left = s.*.bitmap_left, .top = s.*.bitmap_top, .cov = o };
        }
        if (b.pixel_mode != c.FT_PIXEL_MODE_BGRA) return .{};
        // 絵文字: 字の高さの 1.15 倍に収まるよう、面積の平均で縮める
        const k = @min(1, px * 1.15 / @as(f32, @floatFromInt(b.rows)));
        const w: u32 = @max(1, @as(u32, @intFromFloat(@as(f32, @floatFromInt(b.width)) * k)));
        const h: u32 = @max(1, @as(u32, @intFromFloat(@as(f32, @floatFromInt(b.rows)) * k)));
        const o = try a.alloc(u32, w * h);
        for (0..h) |y| for (0..w) |x| {
            const x0 = x * b.width / w;
            const x1 = @max(x0 + 1, (x + 1) * b.width / w);
            const y0 = y * b.rows / h;
            const y1 = @max(y0 + 1, (y + 1) * b.rows / h);
            var sum = [4]u32{ 0, 0, 0, 0 };
            for (y0..y1) |yy| for (x0..x1) |xx| for (0..4) |i| {
                sum[i] += b.buffer[yy * @as(usize, @intCast(b.pitch)) + xx * 4 + i];
            };
            const n: u32 = @intCast((x1 - x0) * (y1 - y0));
            o[y * w + x] = (sum[3] / n) << 24 | (sum[2] / n) << 16 | (sum[1] / n) << 8 | sum[0] / n;
        };
        return .{ .w = w, .h = h, .left = @intFromFloat(px * 0.05), .top = @intFromFloat(px * 0.95), .argb = o };
    }
};

/// 幅も形も無い字(つなぎ・字形の選び・向きの指定)。向きの指定は従わない: 名前の見せかけに使われる
fn invisible(cp: u21) bool {
    return cp < 0x20 or cp == 0x7f or (cp >= 0x200b and cp <= 0x200f) or (cp >= 0x202a and cp <= 0x202e) or
        (cp >= 0x2060 and cp <= 0x206f) or (cp >= 0xfe00 and cp <= 0xfe0f) or cp == 0xfeff or cp == 0xad;
}
