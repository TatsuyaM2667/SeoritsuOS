// VRM(0.x・1.0)と glTF のバイナリ(.glb)を読んで、PMX と同じ形(pmx.Model)にする。画面にも OS にも依存しない。
//
// 表示と動きに要る所だけ: 頂点(位置・法線・UV・骨の重み)・面・材質(基本色とテクスチャ)・骨(ノードごとに 1 本)・表情(まばたき・あいうえお・笑い)。
// 骨の名前は VRM の人型の対応(hips・spine…)から MMD の名前(下半身・上半身…)に直し、MMD にあって VRM に無い
// センター・足ＩＫ を足す(体の動き・ダンスの VMD をそのまま当てるため)。
// 向き: MMD は左手系で -Z を向く。VRM 0.x は右手系で -Z、VRM 1.0 と普通の glTF は +Z を向くので、X か Z を反転して合わせる(面の向きも逆にする)。
// 大きさ: glTF はメートル、MMD は 1 = 8cm なので 12.5 倍。
// shortcut: 揺れ物(VRM の springBone)は読まないので髪・服は揺れない。揺らしたくなったら pmx.Rigid に直して足す。
const std = @import("std");
const pmx = @import("ame-character").pmx;

pub const Error = error{ NotGlb, BadGltf, Truncated, OutOfMemory };

pub const Result = struct {
    model: pmx.Model,
    /// model.textures と同じ並びの、埋め込まれた画像のバイト(PNG・JPEG。外のファイルなら空で、textures の道から読む)
    images: [][]const u8,
    /// 画像ごとのアルファの扱い(材質の alphaMode から): 0 = 不透明(アルファを捨てる)、正 = この値で切る(MASK)、負 = そのまま(BLEND・使われていない)
    alpha_cut: []f32,
};

const SCALE: f32 = 12.5;

/// VRM の人型の骨 → MMD の骨の名前
const human_names = [_][2][]const u8{
    .{ "hips", "下半身" },                   .{ "spine", "上半身" },                    .{ "chest", "上半身2" },
    .{ "neck", "首" },                         .{ "head", "頭" },                           .{ "leftEye", "左目" },
    .{ "rightEye", "右目" },                  .{ "leftShoulder", "左肩" },                .{ "rightShoulder", "右肩" },
    .{ "leftUpperArm", "左腕" },              .{ "rightUpperArm", "右腕" },               .{ "leftLowerArm", "左ひじ" },
    .{ "rightLowerArm", "右ひじ" },          .{ "leftHand", "左手首" },                 .{ "rightHand", "右手首" },
    .{ "leftUpperLeg", "左足" },              .{ "rightUpperLeg", "右足" },               .{ "leftLowerLeg", "左ひざ" },
    .{ "rightLowerLeg", "右ひざ" },          .{ "leftFoot", "左足首" },                 .{ "rightFoot", "右足首" },
    .{ "leftToes", "左つま先" },            .{ "rightToes", "右つま先" },             .{ "leftThumbProximal", "左親指０" },
    .{ "leftThumbMetacarpal", "左親指０" }, .{ "leftThumbIntermediate", "左親指１" }, .{ "leftThumbDistal", "左親指２" },
    .{ "rightThumbProximal", "右親指０" },  .{ "rightThumbMetacarpal", "右親指０" },  .{ "rightThumbIntermediate", "右親指１" },
    .{ "rightThumbDistal", "右親指２" },    .{ "leftIndexProximal", "左人指１" },     .{ "leftIndexIntermediate", "左人指２" },
    .{ "leftIndexDistal", "左人指３" },     .{ "rightIndexProximal", "右人指１" },    .{ "rightIndexIntermediate", "右人指２" },
    .{ "rightIndexDistal", "右人指３" },    .{ "leftMiddleProximal", "左中指１" },    .{ "leftMiddleIntermediate", "左中指２" },
    .{ "leftMiddleDistal", "左中指３" },    .{ "rightMiddleProximal", "右中指１" },   .{ "rightMiddleIntermediate", "右中指２" },
    .{ "rightMiddleDistal", "右中指３" },   .{ "leftRingProximal", "左薬指１" },      .{ "leftRingIntermediate", "左薬指２" },
    .{ "leftRingDistal", "左薬指３" },      .{ "rightRingProximal", "右薬指１" },     .{ "rightRingIntermediate", "右薬指２" },
    .{ "rightRingDistal", "右薬指３" },     .{ "leftLittleProximal", "左小指１" },    .{ "leftLittleIntermediate", "左小指２" },
    .{ "leftLittleDistal", "左小指３" },    .{ "rightLittleProximal", "右小指１" },   .{ "rightLittleIntermediate", "右小指２" },
    .{ "rightLittleDistal", "右小指３" },
};

/// VRM の表情(0.x の presetName・1.0 の expressions の名前)→ MMD のモーフの名前
const expr_names = [_][2][]const u8{
    .{ "blink", "まばたき" },         .{ "blink_l", "ウィンク" }, .{ "blinkLeft", "ウィンク" }, .{ "blink_r", "ウィンク右" },
    .{ "blinkRight", "ウィンク右" }, .{ "a", "あ" },                .{ "aa", "あ" },                 .{ "i", "い" },
    .{ "ih", "い" },                     .{ "u", "う" },                .{ "ou", "う" },                 .{ "e", "え" },
    .{ "ee", "え" },                     .{ "o", "お" },                .{ "oh", "お" },                 .{ "joy", "笑い" },
    .{ "happy", "笑い" },
};

fn mapName(table: []const [2][]const u8, key: []const u8) ?[]const u8 {
    for (table) |e| if (std.mem.eql(u8, e[0], key)) return e[1];
    return null;
}

const V = std.json.Value;

fn get(v: V, key: []const u8) ?V {
    return switch (v) {
        .object => |o| o.get(key),
        else => null,
    };
}
fn arr(v: ?V) []V {
    const x = v orelse return &.{};
    return switch (x) {
        .array => |a| a.items,
        else => &.{},
    };
}
fn int(v: ?V) ?usize {
    const x = v orelse return null;
    return switch (x) {
        .integer => |i| if (i >= 0) @intCast(i) else null,
        else => null,
    };
}
fn num(v: ?V, d: f32) f32 {
    const x = v orelse return d;
    return switch (x) {
        .integer => |i| @floatFromInt(i),
        .float => |f| @floatCast(f),
        else => d,
    };
}
fn isTrue(v: ?V) bool {
    const x = v orelse return false;
    return x == .bool and x.bool;
}
fn str(v: ?V) ?[]const u8 {
    const x = v orelse return null;
    return switch (x) {
        .string => |s| s,
        else => null,
    };
}

/// アクセサ(型付きの配列)を 1 要素ずつ読む
const Acc = struct {
    bytes: []const u8,
    count: usize,
    comp: u32,
    n: usize,
    stride: usize,
    normalized: bool,

    fn csize(comp: u32) usize {
        return switch (comp) {
            5120, 5121 => 1,
            5122, 5123 => 2,
            else => 4,
        };
    }
    fn get(self: Acc, i: usize, k: usize) f32 {
        const o = i * self.stride + k * csize(self.comp);
        const b = self.bytes[o..];
        return switch (self.comp) {
            5126 => @bitCast(std.mem.readInt(u32, b[0..4], .little)),
            5121 => if (self.normalized) @as(f32, @floatFromInt(b[0])) / 255 else @floatFromInt(b[0]),
            5123 => if (self.normalized) @as(f32, @floatFromInt(std.mem.readInt(u16, b[0..2], .little))) / 65535 else @floatFromInt(std.mem.readInt(u16, b[0..2], .little)),
            5125 => @floatFromInt(std.mem.readInt(u32, b[0..4], .little)),
            5120 => @max(@as(f32, @floatFromInt(@as(i8, @bitCast(b[0])))) / 127, -1),
            5122 => @max(@as(f32, @floatFromInt(std.mem.readInt(i16, b[0..2], .little))) / 32767, -1),
            else => 0,
        };
    }
    fn uint(self: Acc, i: usize, k: usize) u32 {
        const o = i * self.stride + k * csize(self.comp);
        const b = self.bytes[o..];
        return switch (self.comp) {
            5121 => b[0],
            5123 => std.mem.readInt(u16, b[0..2], .little),
            5125 => std.mem.readInt(u32, b[0..4], .little),
            else => 0,
        };
    }
};

const Gltf = struct {
    root: V,
    bin: []const u8,

    fn acc(self: Gltf, idx: ?usize) Error!Acc {
        const a = arr(get(self.root, "accessors"));
        const i = idx orelse return error.BadGltf;
        if (i >= a.len) return error.BadGltf;
        const ac = a[i];
        if (get(ac, "sparse") != null) return error.BadGltf; // shortcut: 疎なアクセサは読まない(UniVRM・Blender の書き出しでは使わない)
        const n: usize = blk: {
            const t = str(get(ac, "type")) orelse return error.BadGltf;
            for ([_][]const u8{ "SCALAR", "VEC2", "VEC3", "VEC4", "MAT4" }, [_]usize{ 1, 2, 3, 4, 16 }) |name, k| if (std.mem.eql(u8, t, name)) break :blk k;
            return error.BadGltf;
        };
        const comp: u32 = @intCast(int(get(ac, "componentType")) orelse return error.BadGltf);
        const count = int(get(ac, "count")) orelse return error.BadGltf;
        const views = arr(get(self.root, "bufferViews"));
        const vi = int(get(ac, "bufferView")) orelse return error.BadGltf;
        if (vi >= views.len) return error.BadGltf;
        const bv = views[vi];
        const vo = int(get(bv, "byteOffset")) orelse 0;
        const vl = int(get(bv, "byteLength")) orelse return error.BadGltf;
        const ao = int(get(ac, "byteOffset")) orelse 0;
        const esize = n * Acc.csize(comp);
        const stride = int(get(bv, "byteStride")) orelse esize;
        if (vo + vl > self.bin.len or ao > vl or stride < esize) return error.Truncated;
        // 最後の要素まで view の中に収まっているか(壊れたファイルで外を読まないように)
        if (count > 0 and ao + (count - 1) * stride + esize > vl) return error.Truncated;
        return .{ .bytes = self.bin[vo + ao .. vo + vl], .count = count, .comp = comp, .n = n, .stride = stride, .normalized = isTrue(get(ac, "normalized")) };
    }

    fn view(self: Gltf, vi: usize) ?[]const u8 {
        const views = arr(get(self.root, "bufferViews"));
        if (vi >= views.len) return null;
        const o = int(get(views[vi], "byteOffset")) orelse 0;
        const l = int(get(views[vi], "byteLength")) orelse return null;
        if (o + l > self.bin.len) return null;
        return self.bin[o .. o + l];
    }
};

const Mat = [16]f32; // 列優先(glTF と同じ)

fn mul(a: Mat, b: Mat) Mat {
    var r: Mat = undefined;
    for (0..4) |col| for (0..4) |row| {
        var s: f32 = 0;
        for (0..4) |k| s += a[k * 4 + row] * b[col * 4 + k];
        r[col * 4 + row] = s;
    };
    return r;
}

fn localMat(node: V) Mat {
    const m = arr(get(node, "matrix"));
    if (m.len == 16) {
        var r: Mat = undefined;
        for (&r, m) |*d, s| d.* = num(s, 0);
        return r;
    }
    const t = arr(get(node, "translation"));
    const q = arr(get(node, "rotation"));
    const s = arr(get(node, "scale"));
    const tx = if (t.len == 3) [3]f32{ num(t[0], 0), num(t[1], 0), num(t[2], 0) } else [3]f32{ 0, 0, 0 };
    const qv = if (q.len == 4) [4]f32{ num(q[0], 0), num(q[1], 0), num(q[2], 0), num(q[3], 1) } else [4]f32{ 0, 0, 0, 1 };
    const sc = if (s.len == 3) [3]f32{ num(s[0], 1), num(s[1], 1), num(s[2], 1) } else [3]f32{ 1, 1, 1 };
    const x = qv[0];
    const y = qv[1];
    const z = qv[2];
    const w = qv[3];
    return .{
        (1 - 2 * (y * y + z * z)) * sc[0], (2 * (x * y + z * w)) * sc[0],     (2 * (x * z - y * w)) * sc[0],     0,
        (2 * (x * y - z * w)) * sc[1],     (1 - 2 * (x * x + z * z)) * sc[1], (2 * (y * z + x * w)) * sc[1],     0,
        (2 * (x * z + y * w)) * sc[2],     (2 * (y * z - x * w)) * sc[2],     (1 - 2 * (x * x + y * y)) * sc[2], 0,
        tx[0],                             tx[1],                             tx[2],                             1,
    };
}

/// 逆バインド行列 [A t] から、骨の根元の位置(-A⁻¹ t)
fn jointPos(m: Mat) [3]f32 {
    const a = [9]f32{ m[0], m[1], m[2], m[4], m[5], m[6], m[8], m[9], m[10] }; // 列優先の 3x3
    const det = a[0] * (a[4] * a[8] - a[7] * a[5]) - a[3] * (a[1] * a[8] - a[7] * a[2]) + a[6] * (a[1] * a[5] - a[4] * a[2]);
    if (@abs(det) < 1e-12) return .{ -m[12], -m[13], -m[14] };
    // 逆行列(余因子)。列優先で inv[col*3+row]
    const inv = [9]f32{
        (a[4] * a[8] - a[7] * a[5]) / det,  -(a[1] * a[8] - a[7] * a[2]) / det, (a[1] * a[5] - a[4] * a[2]) / det,
        -(a[3] * a[8] - a[6] * a[5]) / det, (a[0] * a[8] - a[6] * a[2]) / det,  -(a[0] * a[5] - a[3] * a[2]) / det,
        (a[3] * a[7] - a[6] * a[4]) / det,  -(a[0] * a[7] - a[6] * a[1]) / det, (a[0] * a[4] - a[3] * a[1]) / det,
    };
    const t = [3]f32{ m[12], m[13], m[14] };
    var r: [3]f32 = undefined;
    for (0..3) |row| r[row] = -(inv[row] * t[0] + inv[3 + row] * t[1] + inv[6 + row] * t[2]);
    return r;
}

pub fn parse(gpa: std.mem.Allocator, data: []const u8) Error!Result {
    if (data.len < 20 or !std.mem.eql(u8, data[0..4], "glTF")) return error.NotGlb;
    const total = @min(std.mem.readInt(u32, data[8..12], .little), data.len);
    var json: []const u8 = "";
    var bin: []const u8 = "";
    var o: usize = 12;
    while (o + 8 <= total) {
        const len = std.mem.readInt(u32, data[o..][0..4], .little);
        const kind = std.mem.readInt(u32, data[o + 4 ..][0..4], .little);
        if (o + 8 + len > total) return error.Truncated;
        const body = data[o + 8 .. o + 8 + len];
        if (kind == 0x4E4F534A) json = body else if (kind == 0x004E4942) bin = body;
        o += 8 + len;
    }
    if (json.len == 0) return error.NotGlb;

    var tmp = std.heap.ArenaAllocator.init(gpa);
    defer tmp.deinit();
    const ta = tmp.allocator();
    const root = std.json.parseFromSliceLeaky(V, ta, json, .{}) catch return error.BadGltf;
    const g = Gltf{ .root = root, .bin = bin };

    var model = pmx.Model{ .arena = std.heap.ArenaAllocator.init(gpa) };
    errdefer model.deinit();
    const a = model.arena.allocator();

    const exts = get(root, "extensions");
    const vrm0 = if (exts) |e| get(e, "VRM") else null;
    const vrm1 = if (exts) |e| get(e, "VRMC_vrm") else null;
    const conv = struct {
        fn f(p: [3]f32, fl: usize, s: f32) [3]f32 {
            var r = [3]f32{ p[0] * s, p[1] * s, p[2] * s };
            r[fl] = -r[fl];
            return r;
        }
    }.f;

    // 名前
    const meta = if (vrm0) |v| get(v, "meta") else if (vrm1) |v| get(v, "meta") else null;
    const title = if (meta) |m| (str(get(m, "title")) orelse str(get(m, "name"))) else null;
    if (title) |t| if (std.mem.trim(u8, t, " ").len > 0) {
        model.name = try a.dupe(u8, t);
    };

    // ---- 骨: ノードごとに 1 本(番号もノードと同じ)。後ろにセンター・足ＩＫを足す ----
    const nodes = arr(get(root, "nodes"));
    const nn = nodes.len;
    const parent = try ta.alloc(i32, nn);
    @memset(parent, -1);
    for (nodes, 0..) |nd, i| for (arr(get(nd, "children"))) |ch| if (int(ch)) |c| if (c < nn) {
        parent[c] = @intCast(i);
    };
    const global = try ta.alloc(Mat, nn);
    const done = try ta.alloc(bool, nn);
    @memset(done, false);
    const Glob = struct {
        fn of(i: usize, ns: []V, par: []i32, gl: []Mat, dn: []bool, depth: u32) Mat {
            if (dn[i]) return gl[i];
            const l = localMat(ns[i]);
            gl[i] = if (par[i] >= 0 and depth < 256) mul(of(@intCast(par[i]), ns, par, gl, dn, depth + 1), l) else l;
            dn[i] = true;
            return gl[i];
        }
    };
    const bpos = try ta.alloc([3]f32, nn);
    for (0..nn) |i| {
        const m = Glob.of(i, nodes, parent, global, done, 0);
        bpos[i] = .{ m[12], m[13], m[14] };
    }
    // 皮膚の骨は逆バインド行列から(頂点と同じ空間の位置になる)
    for (arr(get(root, "skins"))) |sk| {
        const ibm = g.acc(int(get(sk, "inverseBindMatrices"))) catch continue;
        for (arr(get(sk, "joints")), 0..) |j, k| if (int(j)) |ji| if (ji < nn and k < ibm.count) {
            var m: Mat = undefined;
            for (0..16) |e| m[e] = ibm.get(k, e);
            bpos[ji] = jointPos(m);
        };
    }

    // 人型の対応
    const names = try ta.alloc(?[]const u8, nn);
    @memset(names, null);
    if (vrm0) |v| for (arr(if (get(v, "humanoid")) |h| get(h, "humanBones") else null)) |hb| {
        if (int(get(hb, "node"))) |ni| if (ni < nn) if (str(get(hb, "bone"))) |b| {
            names[ni] = mapName(&human_names, b);
        };
    };
    if (vrm1) |v| if (get(v, "humanoid")) |h| if (get(h, "humanBones")) |hbs| if (hbs == .object) {
        var it = hbs.object.iterator();
        while (it.next()) |e| if (int(get(e.value_ptr.*, "node"))) |ni| if (ni < nn) {
            names[ni] = mapName(&human_names, e.key_ptr.*);
        };
    };
    const find = struct {
        fn f(ns: []?[]const u8, want: []const u8) ?usize {
            for (ns, 0..) |n, i| if (n) |s| if (std.mem.eql(u8, s, want)) return i;
            return null;
        }
    }.f;
    const hips = find(names, "下半身");
    const spine = find(names, "上半身");
    const ankles = [2]?usize{ find(names, "左足首"), find(names, "右足首") };
    const knees = [2]?usize{ find(names, "左ひざ"), find(names, "右ひざ") };
    const legs = [2]?usize{ find(names, "左足"), find(names, "右足") };
    // 向き: つま先が足首より +Z にあれば +Z 向き(VRM 1.0・普通の glTF。UniVRM の 0.x にもある)。Z を反転して -Z 向きにすると左右も MMD と合う。
    // -Z 向きなら X を反転する(右手系 → 左手系)。つま先が無ければ VRM 0.x は -Z 向きとみなす
    const toe = find(names, "左つま先");
    const plus_z = if (toe != null and ankles[0] != null) bpos[toe.?][2] > bpos[ankles[0].?][2] else vrm0 == null;
    const flip: usize = if (plus_z) 2 else 0;

    var extra: usize = 0;
    if (hips != null) extra += 1;
    for (ankles, knees, legs) |an, kn, lg| if (an != null and kn != null and lg != null) {
        extra += 1;
    };
    const bones = try a.alloc(pmx.Bone, nn + extra);
    for (0..nn) |i| {
        const nm = names[i] orelse (str(get(nodes[i], "name")) orelse "");
        bones[i] = .{ .name = try a.dupe(u8, nm), .pos = conv(bpos[i], flip, SCALE), .parent = parent[i], .flags = 0x001A };
        // 先端は最初の子(骨の向き。揺れ物・腕の向きに使う)
        for (arr(get(nodes[i], "children"))) |ch| if (int(ch)) |c| if (c < nn) {
            bones[i].tail = @intCast(c);
            bones[i].flags |= 0x0001;
            break;
        };
    }
    var nb = nn;
    // センター: 腰の位置。MMD では 下半身 と 上半身 は兄弟(上半身が 下半身 の回転を受けないように付け替える)
    if (hips) |hp| {
        bones[nb] = .{ .name = "センター", .pos = bones[hp].pos, .parent = bones[hp].parent, .flags = 0x001E };
        bones[hp].parent = @intCast(nb);
        if (spine) |sp| bones[sp].parent = @intCast(nb);
        nb += 1;
    }
    // 足ＩＫ: 足首を届かせる先。ひざは X だけ(後ろへ曲がらないように)
    for (ankles, knees, legs, [_][]const u8{ "左足ＩＫ", "右足ＩＫ" }) |an, kn, lg, nm| if (an != null and kn != null and lg != null) {
        const links = try a.alloc(pmx.IkLink, 2);
        links[0] = .{ .bone = @intCast(kn.?), .limit = .{ .{ -std.math.pi, 0, 0 }, .{ -0.008, 0, 0 } } };
        links[1] = .{ .bone = @intCast(lg.?) };
        bones[nb] = .{ .name = nm, .pos = bones[an.?].pos, .parent = -1, .flags = 0x003E, .ik = .{ .target = @intCast(an.?), .loops = 40, .angle = 2.0, .links = links } };
        nb += 1;
    };
    model.bone_list = bones;

    // ---- 画像・テクスチャ ----
    const images = arr(get(root, "images"));
    const tex_names = try a.alloc([]const u8, images.len);
    const img_bytes = try a.alloc([]const u8, images.len);
    for (images, 0..) |im, i| {
        tex_names[i] = try a.dupe(u8, str(get(im, "uri")) orelse str(get(im, "name")) orelse "");
        img_bytes[i] = if (int(get(im, "bufferView"))) |bv| (if (g.view(bv)) |b| try a.dupe(u8, b) else "") else "";
    }
    model.textures = tex_names;
    const alpha_cut = try a.alloc(f32, images.len);
    @memset(alpha_cut, -1);
    const used = try ta.alloc(bool, images.len);
    @memset(used, false);
    const textures = arr(get(root, "textures"));

    // ---- 頂点・面・材質(プリミティブごとに 1 つの材質) ----
    var pos = std.ArrayList([3]f32).init(ta);
    var nrm = std.ArrayList([3]f32).init(ta);
    var uv = std.ArrayList([2]f32).init(ta);
    var bw = std.ArrayList([4]u16).init(ta);
    var ww = std.ArrayList([4]f32).init(ta);
    var idx = std.ArrayList(u32).init(ta);
    var mats = std.ArrayList(pmx.Material).init(ta);
    // 同じ頂点の配列を使うプリミティブは、頂点を 1 回だけ足す(位置のアクセサ・骨のアクセサ → 先頭の番号)
    var base_of = std.AutoHashMap([2]usize, u32).init(ta);
    // 表情のため: メッシュ → そのプリミティブの(頂点の先頭, 形の差分の一覧)
    const PrimRef = struct { base: u32, targets: []V, fresh: bool };
    var prims_of = std.AutoHashMap(usize, std.ArrayList(PrimRef)).init(ta);
    const meshes = arr(get(root, "meshes"));
    const skins = arr(get(root, "skins"));
    const materials = arr(get(root, "materials"));

    for (nodes, 0..) |nd, ni| {
        const mi = int(get(nd, "mesh")) orelse continue;
        if (mi >= meshes.len) continue;
        const skin_joints: []V = if (int(get(nd, "skin"))) |si| (if (si < skins.len) arr(get(skins[si], "joints")) else &.{}) else &.{};
        var refs = std.ArrayList(PrimRef).init(ta);
        for (arr(get(meshes[mi], "primitives"))) |pr| {
            if ((int(get(pr, "mode")) orelse 4) != 4) continue; // 三角形だけ
            const at = get(pr, "attributes") orelse continue;
            const pa = g.acc(int(get(at, "POSITION"))) catch continue;
            const key = [2]usize{ int(get(at, "POSITION")).?, int(get(at, "JOINTS_0")) orelse (std.math.maxInt(usize) - ni) };
            const gop = try base_of.getOrPut(key);
            const fresh = !gop.found_existing;
            if (fresh) {
                gop.value_ptr.* = @intCast(pos.items.len);
                const na = g.acc(int(get(at, "NORMAL"))) catch null;
                const ta_ = g.acc(int(get(at, "TEXCOORD_0"))) catch null;
                const ja = g.acc(int(get(at, "JOINTS_0"))) catch null;
                const wa = g.acc(int(get(at, "WEIGHTS_0"))) catch null;
                const xf = global[ni];
                for (0..pa.count) |i| {
                    var p = [3]f32{ pa.get(i, 0), pa.get(i, 1), pa.get(i, 2) };
                    var n = if (na) |x| (if (i < x.count) [3]f32{ x.get(i, 0), x.get(i, 1), x.get(i, 2) } else [3]f32{ 0, 1, 0 }) else [3]f32{ 0, 1, 0 };
                    if (skin_joints.len == 0) {
                        // 皮膚の無いメッシュはノードの位置に置き、そのノードの骨に付ける
                        p = .{ xf[0] * p[0] + xf[4] * p[1] + xf[8] * p[2] + xf[12], xf[1] * p[0] + xf[5] * p[1] + xf[9] * p[2] + xf[13], xf[2] * p[0] + xf[6] * p[1] + xf[10] * p[2] + xf[14] };
                        n = .{ xf[0] * n[0] + xf[4] * n[1] + xf[8] * n[2], xf[1] * n[0] + xf[5] * n[1] + xf[9] * n[2], xf[2] * n[0] + xf[6] * n[1] + xf[10] * n[2] };
                    }
                    try pos.append(conv(p, flip, SCALE));
                    try nrm.append(conv(n, flip, 1));
                    try uv.append(if (ta_) |x| (if (i < x.count) [2]f32{ x.get(i, 0), x.get(i, 1) } else .{ 0, 0 }) else .{ 0, 0 });
                    var b4 = [4]u16{ @intCast(ni), 0, 0, 0 };
                    var w4 = [4]f32{ 1, 0, 0, 0 };
                    if (skin_joints.len > 0) if (ja) |j| if (wa) |w| if (i < j.count and i < w.count) {
                        var sum: f32 = 0;
                        for (0..4) |k| {
                            const ji = j.uint(i, k);
                            const node = if (ji < skin_joints.len) int(skin_joints[ji]) orelse 0 else 0;
                            b4[k] = @intCast(@min(node, nn - 1));
                            w4[k] = @max(w.get(i, k), 0);
                            sum += w4[k];
                        }
                        if (sum > 0) {
                            for (&w4) |*x| x.* /= sum;
                        } else w4 = .{ 1, 0, 0, 0 };
                    };
                    try bw.append(b4);
                    try ww.append(w4);
                }
            }
            const base = gop.value_ptr.*;
            try refs.append(.{ .base = base, .targets = arr(get(pr, "targets")), .fresh = fresh });
            // 面(反転したので、三角形の向きを逆に)
            const start = idx.items.len;
            if (int(get(pr, "indices"))) |ii| {
                const ia = try g.acc(ii);
                var t: usize = 0;
                while (t + 2 < ia.count) : (t += 3) {
                    const v0 = ia.uint(t, 0);
                    const v1 = ia.uint(t + 1, 0);
                    const v2 = ia.uint(t + 2, 0);
                    if (v0 >= pa.count or v1 >= pa.count or v2 >= pa.count) continue;
                    try idx.appendSlice(&.{ base + v0, base + v2, base + v1 });
                }
            } else {
                var t: u32 = 0;
                while (t + 2 < pa.count) : (t += 3) try idx.appendSlice(&.{ base + t, base + t + 2, base + t + 1 });
            }
            // 材質
            var mat = pmx.Material{ .name = "", .diffuse = .{ 1, 1, 1, 1 }, .specular = .{ 0, 0, 0 }, .spec_power = 1, .ambient = .{ 0.5, 0.5, 0.5 }, .flags = 0, .edge_color = .{ 0, 0, 0, 1 }, .edge_size = 0, .texture = -1, .sphere = -1, .sphere_mode = 0, .index_count = @intCast(idx.items.len - start) };
            if (int(get(pr, "material"))) |mi2| if (mi2 < materials.len) {
                const m = materials[mi2];
                mat.name = try a.dupe(u8, str(get(m, "name")) orelse "");
                if (isTrue(get(m, "doubleSided"))) mat.flags |= 0x01;
                if (get(m, "pbrMetallicRoughness")) |pb| {
                    const f = arr(get(pb, "baseColorFactor"));
                    if (f.len == 4) mat.diffuse = .{ num(f[0], 1), num(f[1], 1), num(f[2], 1), num(f[3], 1) };
                    if (get(pb, "baseColorTexture")) |bt| if (int(get(bt, "index"))) |ti| if (ti < textures.len) if (int(get(textures[ti], "source"))) |src| if (src < images.len) {
                        mat.texture = @intCast(src);
                        // 不透明の材質のテクスチャのアルファは透明さではない(別の用途の値)ので捨てる。一つでも BLEND なら残す
                        const mode = str(get(m, "alphaMode")) orelse "OPAQUE";
                        const cut: f32 = if (std.mem.eql(u8, mode, "BLEND")) -1 else if (std.mem.eql(u8, mode, "MASK")) num(get(m, "alphaCutoff"), 0.5) else 0;
                        alpha_cut[src] = if (!used[src]) cut else if (alpha_cut[src] < 0 or cut < 0) -1 else @max(alpha_cut[src], cut);
                        used[src] = true;
                    };
                }
                mat.ambient = .{ mat.diffuse[0] * 0.5, mat.diffuse[1] * 0.5, mat.diffuse[2] * 0.5 };
            };
            try mats.append(mat);
        }
        try prims_of.put(mi, refs);
    }
    if (pos.items.len == 0) return error.BadGltf;
    model.pos = try a.dupe([3]f32, pos.items);
    model.normal = try a.dupe([3]f32, nrm.items);
    model.uv = try a.dupe([2]f32, uv.items);
    model.bones = try a.dupe([4]u16, bw.items);
    model.weights = try a.dupe([4]f32, ww.items);
    model.edge = try a.alloc(f32, pos.items.len);
    @memset(model.edge, 1);
    model.indices = try a.dupe(u32, idx.items);
    model.materials = try a.dupe(pmx.Material, mats.items);

    // ---- 表情: 形の差分(位置だけ)を重みを掛けて足し、MMD のモーフの名前にする ----
    var morphs = std.ArrayList(pmx.Morph).init(ta);
    const Bind = struct { mesh: usize, index: usize, weight: f32 };
    var groups = std.ArrayList(struct { name: []const u8, binds: []Bind }).init(ta);
    if (vrm0) |v| if (get(v, "blendShapeMaster")) |bm| for (arr(get(bm, "blendShapeGroups"))) |gr| {
        const pre = str(get(gr, "presetName")) orelse continue;
        const nm = mapName(&expr_names, pre) orelse continue;
        var bs = std.ArrayList(Bind).init(ta);
        for (arr(get(gr, "binds"))) |b| if (int(get(b, "mesh"))) |m| if (int(get(b, "index"))) |ix| {
            try bs.append(.{ .mesh = m, .index = ix, .weight = num(get(b, "weight"), 100) / 100 });
        };
        try groups.append(.{ .name = nm, .binds = bs.items });
    };
    if (vrm1) |v| if (get(v, "expressions")) |ex| if (get(ex, "preset")) |pre| if (pre == .object) {
        var it = pre.object.iterator();
        while (it.next()) |e| {
            const nm = mapName(&expr_names, e.key_ptr.*) orelse continue;
            var bs = std.ArrayList(Bind).init(ta);
            for (arr(get(e.value_ptr.*, "morphTargetBinds"))) |b| if (int(get(b, "node"))) |nd| if (int(get(b, "index"))) |ix| if (nd < nn) if (int(get(nodes[nd], "mesh"))) |m| {
                try bs.append(.{ .mesh = m, .index = ix, .weight = num(get(b, "weight"), 1) });
            };
            try groups.append(.{ .name = nm, .binds = bs.items });
        }
    };
    for (groups.items) |gr| {
        var offs = std.ArrayList(pmx.VertexOffset).init(a);
        for (gr.binds) |b| {
            const refs = prims_of.get(b.mesh) orelse continue;
            for (refs.items) |r| {
                if (!r.fresh or b.index >= r.targets.len) continue; // 頂点を共有するプリミティブは 1 回だけ
                const da = g.acc(int(get(r.targets[b.index], "POSITION"))) catch continue;
                for (0..da.count) |i| {
                    const d = conv(.{ da.get(i, 0), da.get(i, 1), da.get(i, 2) }, flip, SCALE * b.weight);
                    if (d[0] == 0 and d[1] == 0 and d[2] == 0) continue;
                    try offs.append(.{ .index = r.base + @as(u32, @intCast(i)), .d = d });
                }
            }
        }
        if (offs.items.len == 0) continue;
        try morphs.append(.{ .name = gr.name, .kind = 1, .offsets = offs.items });
    }
    model.morphs = try a.dupe(pmx.Morph, morphs.items);
    return .{ .model = model, .images = img_bytes, .alpha_cut = alpha_cut };
}

test "glb: 三角形 1 つ・骨 2 本(人型の名前を MMD の名前に、センター・向きの反転)" {
    // 頂点 3 つ(位置 VEC3 float)+ 面(u16 ×3)。VRM 0.x の hips・spine
    const json =
        \\{"asset":{"version":"2.0"},"extensions":{"VRM":{"meta":{"title":"T"},"humanoid":{"humanBones":[{"bone":"hips","node":0},{"bone":"spine","node":1}]}}},
        \\"nodes":[{"name":"J0","translation":[0,1,0],"children":[1]},{"name":"J1","translation":[0,0.5,0]},{"name":"M","mesh":0}],
        \\"meshes":[{"primitives":[{"attributes":{"POSITION":0},"indices":1}]}],
        \\"accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"},{"bufferView":1,"componentType":5123,"count":3,"type":"SCALAR"}],
        \\"bufferViews":[{"buffer":0,"byteOffset":0,"byteLength":36},{"buffer":0,"byteOffset":36,"byteLength":6}],"buffers":[{"byteLength":44}]}
    ;
    var binbuf: [44]u8 = .{0} ** 44;
    const pts = [9]f32{ 1, 0, 0, 0, 1, 0, 0, 0, 1 };
    for (pts, 0..) |p, i| std.mem.writeInt(u32, binbuf[i * 4 ..][0..4], @bitCast(p), .little);
    for ([3]u16{ 0, 1, 2 }, 0..) |v, i| std.mem.writeInt(u16, binbuf[36 + i * 2 ..][0..2], v, .little);
    const jl = (json.len + 3) / 4 * 4;
    var buf: [2048]u8 = undefined;
    const total = 12 + 8 + jl + 8 + binbuf.len;
    @memcpy(buf[0..4], "glTF");
    std.mem.writeInt(u32, buf[4..8], 2, .little);
    std.mem.writeInt(u32, buf[8..12], @intCast(total), .little);
    std.mem.writeInt(u32, buf[12..16], @intCast(jl), .little);
    std.mem.writeInt(u32, buf[16..20], 0x4E4F534A, .little);
    @memcpy(buf[20 .. 20 + json.len], json);
    @memset(buf[20 + json.len .. 20 + jl], ' ');
    std.mem.writeInt(u32, buf[20 + jl ..][0..4], binbuf.len, .little);
    std.mem.writeInt(u32, buf[24 + jl ..][0..4], 0x004E4942, .little);
    @memcpy(buf[28 + jl .. 28 + jl + binbuf.len], &binbuf);

    var r = try parse(std.testing.allocator, buf[0..total]);
    defer r.model.deinit();
    const m = &r.model;
    try std.testing.expectEqualStrings("T", m.name);
    try std.testing.expectEqual(@as(usize, 3), m.pos.len);
    try std.testing.expectEqual(@as(f32, -12.5), m.pos[0][0]); // VRM 0.x は X を反転・12.5 倍
    try std.testing.expectEqualSlices(u32, &.{ 0, 2, 1 }, m.indices); // 面の向きも逆
    const lower = m.findBone("下半身").?;
    const upper = m.findBone("上半身").?;
    const center = m.findBone("センター").?;
    try std.testing.expectEqual(@as(i32, @intCast(center)), m.bone_list[lower].parent);
    try std.testing.expectEqual(@as(i32, @intCast(center)), m.bone_list[upper].parent); // 上半身 は 下半身 の兄弟に
    try std.testing.expectApproxEqAbs(@as(f32, 18.75), m.bone_list[upper].pos[1], 1e-4);
    try std.testing.expectError(error.NotGlb, parse(std.testing.allocator, "not a glb file at all"));
}
