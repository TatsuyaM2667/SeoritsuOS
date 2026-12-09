// PMX(MikuMikuDance のモデル。2.0 / 2.1)を読む。画面にも OS にも依存しない。
//
// 表示と待機の動きに要る所だけを取り出す: 頂点(位置・法線・UV・ボーンの重み・縁の太さ)・面・テクスチャの道・
// 材質・ボーン(名前・位置・親)・頂点モーフ(まばたきなど)。剛体・ジョイントなどは読まない(モーフの後ろにあるので読み飛ばす必要も無い)。
// 壊れたファイル・悪意のあるファイルでも、件数が残りのバイト数を超えるときは error.Truncated で止める(大きな確保をしない)。
const std = @import("std");

pub const Error = error{ NotPmx, Truncated, BadIndexSize, OutOfMemory };

pub const Material = struct {
    name: []const u8,
    diffuse: [4]f32,
    specular: [3]f32,
    spec_power: f32,
    ambient: [3]f32,
    /// 0x01 両面・0x10 縁(輪郭線)を描く
    flags: u8,
    edge_color: [4]f32,
    edge_size: f32,
    /// テクスチャの番号(-1 = 無し)
    texture: i32,
    sphere: i32,
    sphere_mode: u8,
    /// このマテリアルが使う面の索引の数(先頭から順に)
    index_count: u32,
};

pub const Bone = struct {
    name: []const u8,
    pos: [3]f32,
    parent: i32,
    flags: u16,
    /// 先端: 骨の番号(-1 なら tail_off の向きと長さ)
    tail: i32 = -1,
    tail_off: [3]f32 = .{ 0, 0, 0 },
    /// 回転の付与(flags 0x0100): この骨の番号の回転を inherit_w 倍して受け継ぐ(-1 なら付与なし)
    inherit: i32 = -1,
    inherit_w: f32 = 0,
};

/// 剛体(物理)。mode: 0 = 骨に追従(当たり判定), 1 = 物理, 2 = 物理(骨の位置は合わせる)
/// shape: 0 = 球(size[0] が半径), 1 = 箱(size が半分の幅), 2 = カプセル(size[0] が半径・size[1] が高さ、ローカル Y 向き)
pub const Rigid = struct {
    bone: i32,
    group: u8,
    /// 衝突するグループ(ビットが立っているグループと当たる)
    mask: u16,
    shape: u8,
    size: [3]f32,
    pos: [3]f32,
    rot: [3]f32,
    mode: u8,
};

pub const VertexOffset = struct { index: u32, d: [3]f32 };

pub const Morph = struct {
    name: []const u8,
    /// 1 = 頂点モーフ(offsets を持つ)。それ以外は名前と種類だけ
    kind: u8,
    offsets: []VertexOffset,
};

pub const Model = struct {
    arena: std.heap.ArenaAllocator,
    name: []const u8 = "",
    pos: [][3]f32 = &.{},
    normal: [][3]f32 = &.{},
    uv: [][2]f32 = &.{},
    bones: [][4]u16 = &.{},
    weights: [][4]f32 = &.{},
    edge: []f32 = &.{},
    indices: []u32 = &.{},
    textures: [][]const u8 = &.{},
    materials: []Material = &.{},
    bone_list: []Bone = &.{},
    morphs: []Morph = &.{},
    rigids: []Rigid = &.{},

    pub fn deinit(self: *Model) void {
        self.arena.deinit();
    }

    pub fn findBone(self: *const Model, name: []const u8) ?usize {
        for (self.bone_list, 0..) |b, i| if (std.mem.eql(u8, b.name, name)) return i;
        return null;
    }

    pub fn findMorph(self: *const Model, name: []const u8) ?usize {
        for (self.morphs, 0..) |m, i| if (std.mem.eql(u8, m.name, name)) return i;
        return null;
    }
};

const Reader = struct {
    buf: []const u8,
    pos: usize = 0,

    fn left(self: *const Reader) usize {
        return self.buf.len - self.pos;
    }
    fn bytes(self: *Reader, n: usize) Error![]const u8 {
        if (n > self.left()) return error.Truncated;
        const s = self.buf[self.pos .. self.pos + n];
        self.pos += n;
        return s;
    }
    fn skip(self: *Reader, n: usize) Error!void {
        _ = try self.bytes(n);
    }
    fn u8_(self: *Reader) Error!u8 {
        return (try self.bytes(1))[0];
    }
    fn u16_(self: *Reader) Error!u16 {
        return std.mem.readInt(u16, (try self.bytes(2))[0..2], .little);
    }
    fn i32_(self: *Reader) Error!i32 {
        return std.mem.readInt(i32, (try self.bytes(4))[0..4], .little);
    }
    fn f32_(self: *Reader) Error!f32 {
        return @bitCast(std.mem.readInt(u32, (try self.bytes(4))[0..4], .little));
    }
    fn vec(self: *Reader, comptime n: usize) Error![n]f32 {
        var v: [n]f32 = undefined;
        for (&v) |*x| x.* = try self.f32_();
        return v;
    }
    /// 件数(負・残りに収まらないものは壊れたファイル)
    fn count(self: *Reader, min_size: usize) Error!usize {
        const n = try self.i32_();
        if (n < 0) return error.Truncated;
        const un: usize = @intCast(n);
        if (min_size > 0 and un > self.left() / min_size) return error.Truncated;
        return un;
    }
    /// 符号付きの索引(テクスチャ・材質・ボーン・モーフ。-1 = 無し)
    fn sidx(self: *Reader, size: u8) Error!i32 {
        return switch (size) {
            1 => @as(i8, @bitCast(try self.u8_())),
            2 => @as(i16, @bitCast(try self.u16_())),
            4 => try self.i32_(),
            else => error.BadIndexSize,
        };
    }
    /// 頂点の索引(1・2 バイトは符号なし)
    fn vidx(self: *Reader, size: u8) Error!u32 {
        return switch (size) {
            1 => try self.u8_(),
            2 => try self.u16_(),
            4 => @bitCast(try self.i32_()),
            else => error.BadIndexSize,
        };
    }
};

/// 文字(i32 の長さ + 中身)を UTF-8 にして返す
fn text(r: *Reader, a: std.mem.Allocator, utf16: bool) Error![]const u8 {
    const n = try r.count(1);
    const raw = try r.bytes(n);
    if (!utf16) return a.dupe(u8, raw);
    const units = try a.alloc(u16, raw.len / 2);
    for (units, 0..) |*u, i| u.* = std.mem.readInt(u16, raw[i * 2 ..][0..2], .little);
    return std.unicode.utf16LeToUtf8Alloc(a, units) catch a.dupe(u8, "");
}

/// ボーンの索引を u16 に(-1・範囲外は 0、重み側で 0 にする)
fn boneSlot(i: i32) u16 {
    return if (i < 0 or i > 65535) 0 else @intCast(i);
}

pub fn parse(gpa: std.mem.Allocator, data: []const u8) Error!Model {
    var m = Model{ .arena = std.heap.ArenaAllocator.init(gpa) };
    errdefer m.deinit();
    const a = m.arena.allocator();
    var r = Reader{ .buf = data };

    if (data.len < 9 or !std.mem.eql(u8, data[0..4], "PMX ")) return error.NotPmx;
    r.pos = 4;
    _ = try r.f32_(); // 版(2.0 / 2.1)
    const ng = try r.u8_();
    const g = try r.bytes(ng);
    if (ng < 8) return error.NotPmx;
    const utf16 = g[0] == 0;
    const add_uv = g[1];
    const vsz = g[2];
    const tsz = g[3];
    const msz = g[4];
    const bsz = g[5];
    const mpsz = g[6];
    const rsz = g[7];
    if (add_uv > 4) return error.NotPmx;

    m.name = try text(&r, a, utf16);
    _ = try text(&r, a, utf16); // 英語名
    _ = try text(&r, a, utf16); // コメント
    _ = try text(&r, a, utf16);

    // ---- 頂点 ----
    const nv = try r.count(8 * 4 + 1 + 4);
    m.pos = try a.alloc([3]f32, nv);
    m.normal = try a.alloc([3]f32, nv);
    m.uv = try a.alloc([2]f32, nv);
    m.bones = try a.alloc([4]u16, nv);
    m.weights = try a.alloc([4]f32, nv);
    m.edge = try a.alloc(f32, nv);
    for (0..nv) |i| {
        m.pos[i] = try r.vec(3);
        m.normal[i] = try r.vec(3);
        m.uv[i] = try r.vec(2);
        try r.skip(@as(usize, add_uv) * 16);
        var b = [4]u16{ 0, 0, 0, 0 };
        var w = [4]f32{ 0, 0, 0, 0 };
        switch (try r.u8_()) {
            0 => { // BDEF1
                b[0] = boneSlot(try r.sidx(bsz));
                w[0] = 1;
            },
            1, 3 => |kind| { // BDEF2・SDEF(SDEF は BDEF2 として扱う)
                b[0] = boneSlot(try r.sidx(bsz));
                b[1] = boneSlot(try r.sidx(bsz));
                w[0] = try r.f32_();
                w[1] = 1 - w[0];
                if (kind == 3) try r.skip(4 * 9);
            },
            2, 4 => { // BDEF4・QDEF
                for (&b) |*x| x.* = boneSlot(try r.sidx(bsz));
                w = try r.vec(4);
                const s = w[0] + w[1] + w[2] + w[3];
                if (s > 0.0001) {
                    for (&w) |*x| x.* /= s;
                } else w = .{ 1, 0, 0, 0 };
            },
            else => return error.Truncated,
        }
        m.bones[i] = b;
        m.weights[i] = w;
        m.edge[i] = try r.f32_();
    }

    // ---- 面 ----
    const ni = try r.count(vsz);
    m.indices = try a.alloc(u32, ni);
    for (m.indices) |*x| {
        x.* = try r.vidx(vsz);
        if (x.* >= nv) x.* = 0;
    }

    // ---- テクスチャ ----
    const nt = try r.count(4);
    m.textures = try a.alloc([]const u8, nt);
    for (m.textures) |*t| t.* = try text(&r, a, utf16);

    // ---- 材質 ----
    const nm = try r.count(4 * 2 + 16 + 12 + 4 + 12 + 1 + 16 + 4 + 2 + 2 + 4 + 4);
    m.materials = try a.alloc(Material, nm);
    for (m.materials) |*mt| {
        mt.name = try text(&r, a, utf16);
        _ = try text(&r, a, utf16);
        mt.diffuse = try r.vec(4);
        mt.specular = try r.vec(3);
        mt.spec_power = try r.f32_();
        mt.ambient = try r.vec(3);
        mt.flags = try r.u8_();
        mt.edge_color = try r.vec(4);
        mt.edge_size = try r.f32_();
        mt.texture = try r.sidx(tsz);
        mt.sphere = try r.sidx(tsz);
        mt.sphere_mode = try r.u8_();
        const shared_toon = try r.u8_();
        if (shared_toon == 0) _ = try r.sidx(tsz) else _ = try r.u8_();
        _ = try text(&r, a, utf16); // メモ
        const fc = try r.i32_();
        mt.index_count = if (fc < 0) 0 else @intCast(fc);
    }

    // ---- ボーン ----
    const nb = try r.count(4 * 2 + 12 + 1 + 4 + 2);
    m.bone_list = try a.alloc(Bone, nb);
    for (m.bone_list) |*bn| {
        bn.name = try text(&r, a, utf16);
        _ = try text(&r, a, utf16);
        bn.pos = try r.vec(3);
        bn.parent = try r.sidx(bsz);
        _ = try r.i32_(); // 変形の階層
        bn.flags = try r.u16_();
        if (bn.flags & 0x0001 != 0) bn.tail = try r.sidx(bsz) else bn.tail_off = try r.vec(3); // 先端
        if (bn.flags & 0x0300 != 0) { // 回転・移動の付与
            bn.inherit = try r.sidx(bsz);
            bn.inherit_w = try r.f32_();
        }
        if (bn.flags & 0x0400 != 0) try r.skip(12); // 軸の固定
        if (bn.flags & 0x0800 != 0) try r.skip(24); // ローカルの軸
        if (bn.flags & 0x2000 != 0) _ = try r.i32_(); // 外部親
        if (bn.flags & 0x0020 != 0) { // IK
            _ = try r.sidx(bsz);
            _ = try r.i32_();
            _ = try r.f32_();
            const nl = try r.count(@as(usize, bsz) + 1);
            for (0..nl) |_| {
                _ = try r.sidx(bsz);
                if (try r.u8_() != 0) try r.skip(24);
            }
        }
    }

    // ---- モーフ(頂点モーフだけ中身を持つ)----
    const nmo = r.count(4 * 2 + 2 + 4) catch 0;
    var morphs = std.ArrayList(Morph).init(a);
    var morphs_ok = true; // 最後まで読めたら、続く剛体も読める
    for (0..nmo) |_| {
        morphs_ok = false;
        const name = text(&r, a, utf16) catch break;
        _ = text(&r, a, utf16) catch break;
        _ = r.u8_() catch break; // 操作パネル
        const kind = r.u8_() catch break;
        const size: usize = switch (kind) {
            0, 9 => @as(usize, mpsz) + 4,
            1 => @as(usize, vsz) + 12,
            2 => @as(usize, bsz) + 28,
            3, 4, 5, 6, 7 => @as(usize, vsz) + 16,
            8 => @as(usize, msz) + 1 + 28 * 4,
            10 => @as(usize, rsz) + 1 + 24,
            else => break,
        };
        const n = r.count(size) catch break;
        var offs: []VertexOffset = &.{};
        if (kind == 1) {
            offs = try a.alloc(VertexOffset, n);
            for (offs) |*o| {
                o.index = r.vidx(vsz) catch break;
                o.d = r.vec(3) catch break;
                if (o.index >= nv) o.* = .{ .index = 0, .d = .{ 0, 0, 0 } };
            }
        } else r.skip(n * size) catch break;
        try morphs.append(.{ .name = name, .kind = kind, .offsets = offs });
        morphs_ok = true;
    }
    m.morphs = try morphs.toOwnedSlice();
    if (morphs_ok) m.rigids = rigids(&r, a, utf16, bsz, mpsz) catch &.{}; // 無い・壊れていても、ほかは使う
    return m;
}

/// 表示枠を読み飛ばし、剛体を読む
fn rigids(r: *Reader, a: std.mem.Allocator, utf16: bool, bsz: u8, mpsz: u8) Error![]Rigid {
    const nf = try r.count(4 * 2 + 1 + 4);
    for (0..nf) |_| {
        _ = try text(r, a, utf16);
        _ = try text(r, a, utf16);
        _ = try r.u8_();
        const ne = try r.count(2);
        for (0..ne) |_| {
            const kind = try r.u8_();
            _ = try r.sidx(if (kind == 0) bsz else mpsz);
        }
    }
    const nr = try r.count(4 * 2 + 1 + 1 + 2 + 1 + 12 * 3 + 4 * 5 + 1);
    const out = try a.alloc(Rigid, nr);
    for (out) |*rb| {
        _ = try text(r, a, utf16);
        _ = try text(r, a, utf16);
        rb.bone = try r.sidx(bsz);
        rb.group = try r.u8_();
        rb.mask = try r.u16_();
        rb.shape = try r.u8_();
        rb.size = try r.vec(3);
        rb.pos = try r.vec(3);
        rb.rot = try r.vec(3);
        try r.skip(4 * 5); // 質量・移動減衰・回転減衰・反発・摩擦
        rb.mode = try r.u8_();
    }
    return out;
}

// ---------------------------------------------------------------------------
// 試験: 小さな PMX を組み立てて読む
// ---------------------------------------------------------------------------

const Builder = struct {
    out: std.ArrayList(u8),
    fn i32_(b: *Builder, v: i32) !void {
        try b.out.writer().writeInt(i32, v, .little);
    }
    fn f(b: *Builder, vs: []const f32) !void {
        for (vs) |v| try b.out.writer().writeInt(u32, @bitCast(v), .little);
    }
    fn t(b: *Builder, s: []const u8) !void {
        try b.i32_(@intCast(s.len));
        try b.out.appendSlice(s);
    }
};

test "PMX を読む(UTF-8・BDEF1/BDEF2・頂点モーフ)" {
    const al = std.testing.allocator;
    var b = Builder{ .out = std.ArrayList(u8).init(al) };
    defer b.out.deinit();
    try b.out.appendSlice("PMX ");
    try b.f(&.{2.0});
    try b.out.appendSlice(&.{ 8, 1, 0, 2, 1, 1, 2, 2, 1 }); // UTF-8・追加 UV 0・頂点 2 バイト・ほか
    try b.t("テスト");
    try b.t("test");
    try b.t("");
    try b.t("");
    try b.i32_(3);
    for (0..3) |i| {
        const x: f32 = @floatFromInt(i);
        try b.f(&.{ x, 1, 0, 0, 0, -1, 0, 0 });
        if (i == 2) {
            try b.out.append(1); // BDEF2
            try b.out.appendSlice(&.{ 0, 0, 1, 0 });
            try b.f(&.{0.25});
        } else {
            try b.out.append(0); // BDEF1
            try b.out.appendSlice(&.{ 1, 0 });
        }
        try b.f(&.{1});
    }
    try b.i32_(3);
    try b.out.appendSlice(&.{ 0, 0, 1, 0, 2, 0 });
    try b.i32_(1);
    try b.t("tex\\Body.png");
    try b.i32_(1);
    try b.t("体");
    try b.t("");
    try b.f(&.{ 1, 1, 1, 1, 0, 0, 0, 5, 0.5, 0.5, 0.5 });
    try b.out.append(0x11);
    try b.f(&.{ 0, 0, 0, 1, 1 });
    try b.out.appendSlice(&.{ 0, 0xff, 0, 1, 0 }); // テクスチャ 0・スフィア無し・共有トゥーン 0
    try b.t("");
    try b.i32_(3);
    try b.i32_(2);
    // ボーン 2 本(センター・頭)
    for ([_][]const u8{ "センター", "頭" }, 0..) |name, i| {
        try b.t(name);
        try b.t("");
        try b.f(&.{ 0, @floatFromInt(i * 10), 0 });
        try b.out.appendSlice(if (i == 0) &[_]u8{ 0xff, 0xff } else &[_]u8{ 0, 0 });
        try b.i32_(0);
        try b.out.appendSlice(&.{ 0, 0 }); // 何も無いフラグ
        try b.f(&.{ 0, 1, 0 });
    }
    try b.i32_(1);
    try b.t("まばたき");
    try b.t("");
    try b.out.appendSlice(&.{ 1, 1 });
    try b.i32_(1);
    try b.out.appendSlice(&.{ 2, 0 });
    try b.f(&.{ 0, -0.5, 0 });
    // 表示枠 1 つ(骨 1 本)と剛体 1 つ(頭に付いた物理の球)
    try b.i32_(1);
    try b.t("Root");
    try b.t("");
    try b.out.append(1);
    try b.i32_(1);
    try b.out.appendSlice(&.{ 0, 0, 0 }); // 骨 0(種類 0・番号は 2 バイト)
    try b.i32_(1);
    try b.t("髪");
    try b.t("");
    try b.out.appendSlice(&.{ 1, 0, 3 }); // 骨 1・グループ 3
    try b.out.appendSlice(&.{ 0xfe, 0xff }); // 衝突するグループ
    try b.out.append(0); // 球
    try b.f(&.{ 0.5, 0, 0, 0, 10, 0, 0, 0, 0, 1, 0.5, 0.5, 0, 0.5 });
    try b.out.append(1); // 物理

    var m = try parse(al, b.out.items);
    defer m.deinit();
    try std.testing.expectEqualStrings("テスト", m.name);
    try std.testing.expectEqual(@as(usize, 3), m.pos.len);
    try std.testing.expectEqual(@as(f32, 2), m.pos[2][0]);
    try std.testing.expectEqual([4]u16{ 1, 0, 0, 0 }, m.bones[0]);
    try std.testing.expectEqual(@as(f32, 0.75), m.weights[2][1]);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2 }, m.indices);
    try std.testing.expectEqualStrings("tex\\Body.png", m.textures[0]);
    try std.testing.expectEqual(@as(u32, 3), m.materials[0].index_count);
    try std.testing.expectEqual(@as(i32, -1), m.materials[0].sphere);
    try std.testing.expectEqual(@as(?usize, 1), m.findBone("頭"));
    try std.testing.expectEqual(@as(i32, -1), m.bone_list[0].parent);
    const mo = m.morphs[m.findMorph("まばたき").?];
    try std.testing.expectEqual(@as(u32, 2), mo.offsets[0].index);
    try std.testing.expectEqual(@as(f32, -0.5), mo.offsets[0].d[1]);
    try std.testing.expectEqual([3]f32{ 0, 1, 0 }, m.bone_list[1].tail_off);
    try std.testing.expectEqual(@as(usize, 1), m.rigids.len);
    try std.testing.expectEqual(@as(i32, 1), m.rigids[0].bone);
    try std.testing.expectEqual(@as(u8, 3), m.rigids[0].group);
    try std.testing.expectEqual(@as(u16, 0xfffe), m.rigids[0].mask);
    try std.testing.expectEqual(@as(f32, 10), m.rigids[0].pos[1]);
    try std.testing.expectEqual(@as(u8, 1), m.rigids[0].mode);
}

test "PMX でないもの・途中で切れたもの" {
    try std.testing.expectError(error.NotPmx, parse(std.testing.allocator, "hello"));
    try std.testing.expectError(error.Truncated, parse(std.testing.allocator, "PMX \x00\x00\x00\x40\x08\x00\x00\x02\x01\x01\x02\x02\x01\xff\xff\xff\x7f"));
}
