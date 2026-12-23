// 3D のキャラクター(MikuMikuDance の PMX モデル)。壁紙の上に常駐して、人のように歩き回る・立ち止まって辺りを見る。
// ターミナルでコマンドが長く走ると、窓の手前(画面の右下)に出てきて、光るパネルを前に作業してくれる(秘書)。
// 終わったら、こちらを向いてうなずき、通知する。モデルは ame-character(zip から入れる・切り替える)・ame-ctl character で選ぶ。
//
//   * 読み込み: 別のスレッドで PMX を読み(ame-character の pmx.zig)、テクスチャを画素に直す。GL への転送は描画の中で
//   * スキニング: GPU。ボーンの行列は RGBA32F のテクスチャ(1 本 = 4 画素)で渡す(uniform では本数が足りない)
//   * 描く先: キャラクターを囲む矩形だけの MSAA(4 倍)のフレームバッファ。描いてから壁紙の上に重ねる。
//     ワークスペースを離れたら解放する(全画面の MSAA は 70MB ほどになるため)
//   * 輪郭線: 材質の「縁」の指定(0x10)があるものは、法線の方へ膨らませた裏面を縁の色で描く(背面法)
const std = @import("std");
const c = @import("../c.zig");
const gfx = @import("../gfx/gfx.zig");
const appmod = @import("../core/app.zig");
const App = appmod.App;
const Output = appmod.Output;
const lib = @import("ame_lib");
const stage = @import("stage.zig");
const drum = @import("drum.zig");
const rails = @import("rails.zig");
const reach = @import("reach.zig");
const sway = @import("sway.zig");
const pv = @import("pv.zig");
const sys = @import("../platform/sys.zig");
const sjis = @import("../platform/sjis.zig");
const ach = @import("ame-character");
const pmx = ach.pmx;
const vmdcam = lib.vmdcam;
const vmdik = lib.vmdik;
const vrm = @import("vrm.zig");
const scene = @import("scene.zig");
const dir3 = ach.rot.dir3;
const mul = sway.mul;
const lerp3 = sway.lerp3;
const dist3 = sway.dist3;
const add3 = sway.add3;
const nearOn = sway.nearOn;
const blendRot = sway.blendRot;
const dir3T = ach.rot.dir3T;
const rotFromTo = ach.rot.rotFromTo;
const scaleRot = ach.rot.scaleRot;
const loop = @import("../platform/loop.zig");
const cfgmod = lib.config;
const surface = @import("../core/surface.zig");
const Surface = surface.Surface;
const theme = @import("../gfx/theme.zig");
const anim = @import("../gfx/anim.zig");

const log = std.log.scoped(.character);
const ca = std.heap.c_allocator;

/// テクスチャの一辺の上限。全身が画面に収まる大きさで描くので、ふつうの画面では 1024 で見分けがつかない
/// (2048 だと 1 枚 22MB で、モデルによっては GPU のメモリを 200MB 近くよけいに使う)
fn maxTex() c_int {
    const app = st.app orelse return 1024;
    for (app.outputs.items) |o| if (o.height * @as(u32, @intCast(@max(o.scale, 1))) > 1440) return 2048;
    return 1024;
}
const BONE_TEX_W = 256;

// ---------------------------------------------------------------------------
// 行列(列優先 4x4)
// ---------------------------------------------------------------------------

const Mat = [16]f32;

fn ident() Mat {
    return .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };
}
fn translate(x: f32, y: f32, z: f32) Mat {
    var m = ident();
    m[12] = x;
    m[13] = y;
    m[14] = z;
    return m;
}
fn scale3(x: f32, y: f32, z: f32) Mat {
    var m = ident();
    m[0] = x;
    m[5] = y;
    m[10] = z;
    return m;
}
/// X → Y の順に回す(上下に頷く・左右に向く)と、Z(首をかしげる・体をゆらす)
fn rot(rx: f32, ry: f32, rz: f32) Mat {
    const cx, const sx = .{ @cos(rx), @sin(rx) };
    const cy, const sy = .{ @cos(ry), @sin(ry) };
    const cz, const sz = .{ @cos(rz), @sin(rz) };
    const mx: Mat = .{ 1, 0, 0, 0, 0, cx, sx, 0, 0, -sx, cx, 0, 0, 0, 0, 1 };
    const my: Mat = .{ cy, 0, -sy, 0, 0, 1, 0, 0, sy, 0, cy, 0, 0, 0, 0, 1 };
    const mz: Mat = .{ cz, sz, 0, 0, -sz, cz, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };
    return mul(my, mul(mx, mz));
}
fn perspective(fovy: f32, aspect: f32, near: f32, far: f32) Mat {
    const f = 1 / @tan(fovy / 2);
    return .{ f / aspect, 0, 0, 0, 0, f, 0, 0, 0, 0, (far + near) / (near - far), -1, 0, 0, 2 * far * near / (near - far), 0 };
}
fn lookAt(eye: [3]f32, at: [3]f32, up: [3]f32) Mat {
    const f = norm(.{ at[0] - eye[0], at[1] - eye[1], at[2] - eye[2] });
    const s = norm(cross(f, up));
    const u = cross(s, f);
    return .{ s[0], u[0], -f[0], 0, s[1], u[1], -f[1], 0, s[2], u[2], -f[2], 0, -dot(s, eye), -dot(u, eye), dot(f, eye), 1 };
}
fn dot(a: [3]f32, b: [3]f32) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}
fn cross(a: [3]f32, b: [3]f32) [3]f32 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}
fn norm(v: [3]f32) [3]f32 {
    const l = @sqrt(dot(v, v));
    return if (l > 0) .{ v[0] / l, v[1] / l, v[2] / l } else v;
}
/// 点を変換して (x, y, z, w) を返す
fn xform(m: Mat, p: [3]f32) [4]f32 {
    var r: [4]f32 = undefined;
    for (0..4) |row| r[row] = m[row] * p[0] + m[4 + row] * p[1] + m[8 + row] * p[2] + m[12 + row];
    return r;
}

// ---------------------------------------------------------------------------
// 読み込み(別のスレッド)
// ---------------------------------------------------------------------------

const Image = struct { px: ?[*]u8 = null, w: c_int = 0, h: c_int = 0 };

const Loaded = struct {
    model: pmx.Model,
    images: []Image,
};

/// Windows 流のテクスチャの道(\ 区切り・大文字小文字を区別しない)を、このモデルのフォルダから探す
pub fn resolve(dir: []const u8, rel: []const u8, buf: []u8) ?[:0]const u8 {
    var cur = std.fmt.bufPrint(buf, "{s}", .{dir}) catch return null;
    var it = std.mem.tokenizeAny(u8, rel, "\\/");
    while (it.next()) |part| {
        const base_len = cur.len;
        const p = std.fmt.bufPrint(buf[base_len..], "/{s}", .{part}) catch return null;
        cur = buf[0 .. base_len + p.len];
        std.fs.cwd().access(cur, .{}) catch {
            // 大文字小文字だけ違う名前・名前を変換せずに展開した zip の Shift-JIS(日本)・GBK(中国)のバイトの名前を探す
            var d = std.fs.cwd().openDir(buf[0..base_len], .{ .iterate = true }) catch return null;
            defer d.close();
            var di = d.iterate();
            const found = while (di.next() catch null) |ent| {
                if (std.ascii.eqlIgnoreCase(ent.name, part)) break ent.name;
                if (std.unicode.utf8ValidateSlice(ent.name)) continue;
                var db: [512]u8 = undefined;
                if (sjis.decode("SHIFT_JIS", ent.name, &db)) |x| if (std.ascii.eqlIgnoreCase(x, part)) break ent.name;
                if (sjis.decode("GBK", ent.name, &db)) |x| if (std.ascii.eqlIgnoreCase(x, part)) break ent.name;
            } else return null;
            const q = std.fmt.bufPrint(buf[base_len..], "/{s}", .{found}) catch return null;
            cur = buf[0 .. base_len + q.len];
        };
    }
    if (cur.len >= buf.len) return null;
    buf[cur.len] = 0;
    return buf[0..cur.len :0];
}

fn loadThread(s: *State, path: []u8, max_tex: c_int) void {
    defer ca.free(path);
    const res = loadAll(path, max_tex) catch |e| {
        log.warn("{s} を読めません: {s}", .{ path, @errorName(e) });
        s.state.store(.failed, .release);
        return;
    };
    s.loaded = res;
    s.state.store(.loaded, .release);
}

/// 描く材質が使うテクスチャか(スフィア・トゥーンと、透明な材質だけのものは描かないので読まない)
fn drawn(m: *const pmx.Model, ti: usize) bool {
    for (m.materials) |mt| if (mt.texture == @as(i32, @intCast(ti)) and mt.index_count > 0 and mt.diffuse[3] > 0.001) return true;
    return false;
}

fn loadAll(path: []const u8, max_tex: c_int) !*Loaded {
    const data = try std.fs.cwd().readFileAlloc(ca, path, 512 << 20);
    defer ca.free(data);
    // VRM・glTF のバイナリ(.vrm・.glb)は、PMX と同じ形に直して読む。テクスチャはファイルの中に埋め込まれている
    const gltf = std.ascii.endsWithIgnoreCase(path, ".vrm") or std.ascii.endsWithIgnoreCase(path, ".glb");
    var embedded: []const []const u8 = &.{};
    var alpha_cut: []const f32 = &.{};
    var model = if (gltf) blk: {
        const r = try vrm.parse(ca, data);
        embedded = r.images;
        alpha_cut = r.alpha_cut;
        break :blk r.model;
    } else try pmx.parse(ca, data);
    errdefer model.deinit();
    if (model.name.len == 0) model.name = try model.arena.allocator().dupe(u8, std.fs.path.stem(path)); // path は読み終えたら手放される
    const dir = std.fs.path.dirname(path) orelse ".";
    const images = try ca.alloc(Image, model.textures.len);
    for (images, model.textures, 0..) |*img, rel, ti| {
        img.* = .{};
        if (!drawn(&model, ti)) continue;
        var w: c_int = 0;
        var h: c_int = 0;
        var n: c_int = 0;
        if (ti < embedded.len and embedded[ti].len > 0) {
            const px = c.stbi_load_from_memory(embedded[ti].ptr, @intCast(embedded[ti].len), &w, &h, &n, 4) orelse {
                log.info("テクスチャを読めません: {s}", .{rel});
                continue;
            };
            while (w > max_tex or h > max_tex) lib.pixels.halveInPlace(px, &w, &h);
            if (ti < alpha_cut.len and alpha_cut[ti] >= 0) {
                const cut: u8 = @intFromFloat(std.math.clamp(alpha_cut[ti] * 255, 0, 255));
                var k: usize = 3;
                while (k < @as(usize, @intCast(w * h)) * 4) : (k += 4) px[k] = if (cut == 0 or px[k] >= cut) 255 else 0;
            }
            img.* = .{ .px = px, .w = w, .h = h };
            continue;
        }
        var pb: [1024]u8 = undefined;
        const p = resolve(dir, rel, &pb) orelse {
            log.info("テクスチャが見つかりません: {s}", .{rel});
            continue;
        };
        const px = c.stbi_load(p.ptr, &w, &h, &n, 4) orelse {
            log.info("テクスチャを読めません: {s}", .{rel});
            continue;
        };
        while (w > max_tex or h > max_tex) lib.pixels.halveInPlace(px, &w, &h);
        img.* = .{ .px = px, .w = w, .h = h };
    }
    const l = try ca.create(Loaded);
    l.* = .{ .model = model, .images = images };
    return l;
}

// ---------------------------------------------------------------------------
// 状態
// ---------------------------------------------------------------------------

const LoadState = enum(u8) { none, loading, loaded, failed };

const Fbo = struct {
    /// 描く先(出力・秘書のサーフェス)ごとに 1 つ
    key: ?*const anyopaque = null,
    /// 描いている横の範囲(-1〜1)。体が揺れるたびに作り直さないよう、前の範囲を覚えておく
    range: [2]f32 = .{ 0, 0 },
    w: c_int = 0,
    h: c_int = 0,
    ms_fbo: c.GLuint = 0,
    ms_color: c.GLuint = 0,
    ms_depth: c.GLuint = 0,
    fbo: c.GLuint = 0,
    tex: c.GLuint = 0,
};

/// 動かすボーン(名前は MMD の標準のもの。無いボーンは null で、動かさない)
const Bones = struct {
    center: ?usize = null,
    lower: ?usize = null,
    upper: ?usize = null,
    upper2: ?usize = null,
    neck: ?usize = null,
    head: ?usize = null,
    arms: [2]?usize = .{ null, null },
    elbows: [2]?usize = .{ null, null },
    wrists: [2]?usize = .{ null, null },
    legs: [2]?usize = .{ null, null },
    knees: [2]?usize = .{ null, null },
    ankles: [2]?usize = .{ null, null },
    /// 筒を操作する手: 肩・手首のひねり・指(親・人差し・中・薬・小の、付け根から)・両目
    shoulders: [2]?usize = .{ null, null },
    twists: [2]?usize = .{ null, null },
    fingers: [2][5][3]?usize = .{.{.{ null, null, null }} ** 5} ** 2,
    eyes: ?usize = null,
};

/// 体の太さを測る高さの段の数と、1 段(中心 x, z と、横・前後の広がり。体と服を合わせて)
const PROF_N = 24;
const Ring = struct { cx: f32 = 0, cz: f32 = 0, rx: f32 = 0, rz: f32 = 0 };

/// 読み込んだとき 1 回: 服の根の骨(下半身の子で、脚の骨でないもの)と、体の太さ(高さの段ごと)を測る
fn measureBody(m: *const pmx.Model) void {
    const nb = m.bone_list.len;
    st.cloth_w = ca.alloc(f32, nb) catch return;
    st.cloth_t = ca.alloc(f32, nb) catch return;
    @memset(st.cloth_w, -1);
    @memset(st.cloth_t, 0.5);
    const lower = st.bn.lower orelse return;
    const hip = m.bone_list[lower].pos;
    const hipw = if (st.bn.legs[0]) |lg| @max(@abs(m.bone_list[lg].pos[0]), 0.01) else 1;
    var depth: f32 = 0.01;
    for (m.bone_list) |b| if (b.parent == @as(i32, @intCast(lower)) and isCloth(b.name)) {
        depth = @max(depth, @abs(b.pos[2] - hip[2]));
    };
    for (m.bone_list, 0..) |b, i| if (b.parent == @as(i32, @intCast(lower)) and isCloth(b.name)) {
        // MMD の前は −Z。前の布ほど脚を前へ出したときに、後ろの布ほど後ろへ引いたときについていく
        st.cloth_w[i] = std.math.clamp(0.5 + (hip[2] - b.pos[2]) / (2 * depth), 0, 1);
        st.cloth_t[i] = std.math.clamp(0.5 + b.pos[0] / (2 * hipw), 0, 1);
    };
    // 骨の種類: 0 = 数えない(腕・首から上・脚)、1 = 体、2 = 服
    const cls = ca.alloc(u8, nb) catch return;
    defer ca.free(cls);
    for (0..nb) |i| {
        var j: usize = i;
        var k: u8 = 0;
        var steps: usize = 0;
        while (steps < 64) : (steps += 1) {
            if (st.cloth_w[j] >= 0) {
                k = 2;
                break;
            }
            if (st.bn.neck == j or st.bn.arms[0] == j or st.bn.arms[1] == j or st.bn.legs[0] == j or st.bn.legs[1] == j or std.mem.indexOf(u8, m.bone_list[j].name, "肩") != null) break;
            if (st.bn.upper == j or st.bn.upper2 == j or st.bn.lower == j) {
                k = 1;
                break;
            }
            const p = m.bone_list[j].parent;
            if (p < 0 or @as(usize, @intCast(p)) >= nb) break;
            j = @intCast(p);
        }
        cls[i] = k;
    }
    // 段ごとの中心(体の頂点の平均)と、横・前後の広がり(体と服の頂点の、中心からの距離の 80% の所)
    const H = st.hi[1] - st.lo[1];
    var sum: [PROF_N][3]f32 = [_][3]f32{.{ 0, 0, 0 }} ** PROF_N;
    var dist: [PROF_N][2]std.ArrayListUnmanaged(f32) = undefined;
    for (&dist) |*d| d.* = .{ .{}, .{} };
    defer for (&dist) |*d| {
        d[0].deinit(ca);
        d[1].deinit(ca);
    };
    for (0..2) |pass| for (m.pos, m.bones, m.weights) |p, bs, ws| {
        var best: usize = 0;
        for (1..4) |q| if (ws[q] > ws[best]) {
            best = q;
        };
        if (bs[best] >= nb) continue;
        const k = cls[bs[best]];
        if (k == 0) continue;
        const bin: usize = @intFromFloat(std.math.clamp((p[1] - st.lo[1]) / H * PROF_N, 0, PROF_N - 1));
        if (pass == 0) {
            if (k == 1) sum[bin] = .{ sum[bin][0] + p[0], sum[bin][1] + p[2], sum[bin][2] + 1 };
        } else if (sum[bin][2] > 0) {
            dist[bin][0].append(ca, @abs(p[0] - sum[bin][0] / sum[bin][2])) catch return;
            dist[bin][1].append(ca, @abs(p[2] - sum[bin][1] / sum[bin][2])) catch return;
        }
    };
    for (&st.prof, sum, &dist) |*r, s, *d| {
        if (s[2] < 8) continue;
        r.cx = s[0] / s[2];
        r.cz = s[1] / s[2];
        for (d, 0..) |*l, k| {
            std.mem.sort(f32, l.items, {}, std.sort.asc(f32));
            const v = l.items[l.items.len * 80 / 100];
            if (k == 0) r.rx = v else r.rz = v;
        }
    }
    st.prof_ok = true;
}

/// 服の骨の名前か(脚・IK・調整の骨でない)
fn isCloth(name: []const u8) bool {
    for ([_][]const u8{ "足", "ひざ", "腰", "IK", "ＩＫ", "調整", "上半身" }) |w| if (std.mem.indexOf(u8, name, w) != null) return false;
    return true;
}

/// 秘書の仕事(ターミナルで走っているコマンドなど。ame-ctl character task begin / end)
const Task = struct {
    active: bool = false,
    label: [96]u8 = undefined,
    label_len: usize = 0,
    start_ms: u64 = 0,
    /// 終わった(パネルが光り、こちらを向いてうなずく)
    done_ms: u64 = 0,
    ok: bool = true,
    code: i32 = 0,
    secs: u64 = 0,
};

/// 手前に出るときの役目: 長いコマンド・一言(AI の作業は、裏で横の端末を打つ: aiStage)
pub const FrontMode = enum { task, talk };

const Ai = struct {
    session: bool = false,
    /// Claude Code のフックから届いたか(届いたら、考えている間だけを作業とみなす)
    hooks: bool = false,
    state: enum { idle, think, ask } = .idle,
    since_ms: u64 = 0,
    done_ms: u64 = 0,
    name: [32]u8 = undefined,
    name_len: usize = 0,
};

const Talk = struct {
    text: [192]u8 = undefined,
    len: usize = 0,
    until_ms: u64 = 0,
    /// 種類ごとの最後に言った時刻(連発しないように)
    last: [5]u64 = .{0} ** 5,
};

/// 入力が続いているか(ext-idle-notify)。続けての作業の始まり
const Activity = struct {
    active: bool = false,
    idle_since_ms: u64 = 0,
    session_ms: u64 = 0,
};

const State = struct {
    app: ?*App = null,
    path: [512]u8 = undefined,
    path_len: usize = 0,
    /// 設定とは別に、このモデルを使う(2 人で踊るときの相手)
    model_ovr: [512]u8 = undefined,
    model_ovr_len: usize = 0,
    state: std.atomic.Value(LoadState) = std.atomic.Value(LoadState).init(.none),
    thread: ?std.Thread = null,
    loaded: ?*Loaded = null,
    // GL
    ready: bool = false,
    vao: c.GLuint = 0,
    vbos: [9]c.GLuint = .{0} ** 9,
    /// 表情の VMD の頂点のずれ(updateFace。踊っている間だけ)
    face_vbo: c.GLuint = 0,
    face_buf: [][3]f32 = &.{},
    face_frame: f32 = -1,
    ebo: c.GLuint = 0,
    textures: []c.GLuint = &.{},
    bone_tex: c.GLuint = 0,
    bone_rows: c_int = 1,
    prog: c.GLuint = 0,
    comp: c.GLuint = 0,
    // 姿勢
    global: []Mat = &.{},
    skin: []f32 = &.{},
    done: []bool = &.{},
    /// 揺れ物を無しにしたときの骨の変換(揺れ物の「しぐさの形」。鎖が長くても、形からのずれが骨ごとに積もらないように)
    aglobal: []Mat = &.{},
    adone: []bool = &.{},
    bn: Bones = .{},
    has_blink: bool = false,
    lo: [3]f32 = .{ 0, 0, 0 },
    hi: [3]f32 = .{ 1, 1, 1 },
    /// 服(スカートなど)の根の骨ごとの、脚についていく割合(前 1 … 後ろ 0。服でない骨は -1)と、どちらの脚か(右 0 … 左 1)
    cloth_w: []f32 = &.{},
    cloth_t: []f32 = &.{},
    /// 体の太さ(休んだ姿勢の、高さごとの楕円)。腕が体や服に埋まらないように使う
    prof: [PROF_N]Ring = [_]Ring{.{}} ** PROF_N,
    prof_ok: bool = false,
    /// 揺れ物: 骨 → 揺らす骨の番号(-1 なら揺らさない)・揺らす骨・当たり判定・当たり判定を求めた時刻
    phys_of: []i32 = &.{},
    phys: []sway.Bone = &.{},
    colliders: []sway.Collider = &.{},
    col_src: []ColSrc = &.{},
    /// 揺らす骨 × 当たり判定ごとの、近づいてよい距離(0 = 当たらない)
    col_gap: []sway.Gap = &.{},
    col_t: f32 = -1,
    /// 腕を体から離しておく量(左・右)
    arm_fix: [2]ArmFix = .{ .{}, .{} },
    /// 流しているモーション(VMD)
    motion: ?Motion = null,
    // 時間
    time: f32 = 0,
    last_ms: u64 = 0,
    rng: std.Random.DefaultPrng = std.Random.DefaultPrng.init(0x5eed),
    blink_at: f32 = 3,
    // 歩く: 立ち止まる → 向きを変えて歩き出す(だんだん速く)→ 着く手前でゆっくりになって止まる → 正面へ向き直る
    placed: bool = false,
    walk_x: f32 = 0,
    /// 奥行き(+ が奥。遠いほど小さく写る)と、その行き先・歩き始めた所
    walk_z: f32 = 0,
    /// 足元の高さ(ステージの地面の起伏。ステージが無ければ 0)
    walk_y: f32 = 0,
    target_z: f32 = 0,
    walk_zfrom: f32 = 0,
    target_x: f32 = 0,
    walking: bool = false,
    /// 体の向き(Y 回り。0 = 正面。+ で -X を向く)と、その目標
    facing: f32 = 0,
    /// 歩きのモーション(~/.local/share/ame-shell/walk・characters/<名前>/walk の VMD。その場で足踏みするもの)。
    /// gait_f: 再生中のフレーム(進んだ距離で進める)、gait_w: 自前の歩きとの混ぜ具合、
    /// gait_step: 1 フレームに進む距離(モデルの単位。ファイル名の【-33】= 100 フレームで 33)、gait_sc: モデルの脚の長さに合わせる倍率
    gait: ?Motion = null,
    gait_f: f32 = 0,
    gait_w: f32 = 0,
    gait_step: f32 = 0.33,
    gait_sc: f32 = 1,
    /// 歩きの強さ(0 = 立っている … 1 = 歩いている)と、足の周期
    stride: f32 = 0,
    phase: f32 = 0,
    idle_until: f32 = 4,
    // 立っているときのしぐさ
    /// 体重を乗せる足(-1 … 1)と、その目標・次に変える時刻
    shift: f32 = 0,
    shift_to: f32 = 0,
    shift_at: f32 = 2,
    /// よそ見(視線の目標)と、その終わり・次のよそ見の時刻
    glance: [2]f32 = .{ 0, 0 },
    glance_until: f32 = 0,
    glance_at: f32 = 5,
    /// 首をかしげる
    tilt: f32 = 0,
    tilt_to: f32 = 0,
    tilt_at: f32 = 8,
    /// 視線(首と頭が向く角度)
    yaw: f32 = 0,
    pitch: f32 = 0,
    // しぐさ(gest_t: 始めた時刻, gest_at: 次のしぐさの時刻)と、混ぜた後の姿勢
    gest: Gesture = .none,
    gest_t: f32 = 0,
    gest_dur: f32 = 0,
    gest_at: f32 = 9,
    pose: Pose = .{},
    // 性格・サムネイルを撮ったか・太ももの長さ(体の高さに対して。座るとき腰を下ろす量)
    persona: Persona = .calm,
    thumb_done: bool = false,
    thigh: f32 = 0.24,
    /// 立っているときのひざの高さ(H に対して。椅子の座面の高さ)
    knee_h: f32 = 0.27,
    // 机と椅子
    props: Props = .{},
    prop_prog: c.GLuint = 0,
    prop_vao: c.GLuint = 0,
    prop_vbo: c.GLuint = 0,
    // 秘書
    task: Task = .{},
    /// うなずき(終わったとき)
    nod: f32 = 0,
    desk: ?*Surface = null,
    desk_out: ?*Output = null,
    timer: ?loop.Timer = null,
    // 手前に出ているときの役目・出た時刻・消え始めた時刻
    mode: ?FrontMode = null,
    front_t0: u64 = 0,
    closing_ms: u64 = 0,
    ai: Ai = .{},
    talk: Talk = .{},
    act: Activity = .{},
    // 失敗したとき少し俯く・遅れて出す通知
    slump_until_ms: u64 = 0,
    notify_at_ms: u64 = 0,
    /// 電源を切る・再起動する時刻(攻撃のしぐさを見せてから)
    power_at_ms: u64 = 0,
    /// 操作する窓が、キャラクターから見て画面の右(1)か左(-1)か
    stage_side: f32 = 1,
    /// 横の窓の場所(開いた時に 1 回決める。しぐさで体の枠が動いても窓は動かさない)
    stage_rect: [4]f32 = .{ 0, 0, 0, 0 },
    stage_t0: f32 = -1,
    /// ペン先の行き先(モデルの座標。前のコマの窓から)と、右腕に足している量(前へ・下へ・肘)
    pen_goal: ?[3]f32 = null,
    pen_off: [3]f32 = .{ 0, 0, 0 },
    /// OS を見回る: 次に始める時刻・次に書くコマンドの番号・カーネルの数を最後に読んだ時刻と、その値
    mon_at: f32 = 20,
    mon_i: usize = 0,
    kern_t: f32 = 0,
    kern_was: ?sys.Kernel = null,
    pids_was: [512]u32 = undefined,
    pids_n: usize = 0,
    power_action: @import("../platform/sys.zig").PowerAction = .poweroff,
    notify_sum: [96]u8 = undefined,
    notify_sum_len: usize = 0,
    notify_body: [256]u8 = undefined,
    notify_body_len: usize = 0,
    // 伴侶(光る小さな蝶): 位置と速さ(ワールド座標)・こちらを突く間
    buddy: [3]f32 = .{ 0, 0, 0 },
    buddy_v: [3]f32 = .{ 0, 0, 0 },
    buddy_ready: bool = false,
    poke_until_ms: u64 = 0,
    // 気分(0 = 少し活発 … 1 = 落ち着いている)
    calm: f32 = 0.5,
    mood_at: f32 = 0,
    // 浮いて滑る移動: 速さ(0 … 1)・出発点・出発の時刻・かかる時間
    glide: f32 = 0,
    walk_from: f32 = 0,
    walk_t0: f32 = 0,
    walk_dur: f32 = 1,
    // クリック・ホバー: 壁紙の上の体の矩形(論理座標)とその出力
    hit: [4]f32 = .{ 0, 0, 0, 0 },
    hit_out: ?*const Output = null,
    /// ダンス: 横に動いてよい幅(真ん中から)・止めるボタン(画面の座標)
    dance_room: f32 = 0,
    stop_btn: [4]f32 = .{ 0, 0, 0, 0 },
    hover_since_ms: u64 = 0,
    last_bow_ms: u64 = 0,
    last_hover_ms: u64 = 0,
    last_dt: f32 = 0,
    /// 向き・視線などの、今の速さ(turnTo)
    turn: struct { facing: f32 = 0, yaw: f32 = 0, pitch: f32 = 0, tilt: f32 = 0, shift: f32 = 0, gait: f32 = 0 } = .{},
    /// 前のコマの体の位置と向き(揺れ物を運ぶのに使う)
    body_was: ?Mat = null,
    // 伴侶と水紋の頂点
    fx: std.ArrayListUnmanaged(f32) = .{},
    fx_vao: c.GLuint = 0,
    fx_vbo: c.GLuint = 0,
    /// 椅子の濃さ(作業・腰かけるしぐさ・ピアノ)
    chair: f32 = 0,
    // 表情: 微笑み(0 … 1)・目を閉じる(ピアノを弾く間など)
    smile: f32 = 0,
    eyes: f32 = 0,
    // 音楽が鳴っている間、グランドピアノを弾く(強さ 0 … 1)・向く側。遠くを眺めて振り返るしぐさの向く側
    piano: f32 = 0,
    piano_dir: f32 = 1,
    gaze_dir: f32 = 1,
    /// 浮くしぐさを始めたときの体の向き
    float_from: f32 = 0,
    /// 戻ってきたユーザーを、次に止まったとき覗き込む
    peek_pending: bool = false,
    /// 浮いて滑る(足を着かず、足元に水の輪)。キャラクターのフォルダの ame-character.conf に「glide」の行があるときだけ
    own_glide: bool = false,
    // ピアノの形(~/.local/share/ame-shell/props/piano.stl があれば。無ければ箱で組む): 読んだか・頂点の数・外枠・置き方
    stl_tried: bool = false,
    stl_vao: c.GLuint = 0,
    stl_vbo: c.GLuint = 0,
    stl_n: c.GLint = 0,
    stl_lo: [3]f32 = .{ 0, 0, 0 },
    stl_hi: [3]f32 = .{ 0, 0, 0 },
    stl_place: ?Mat = null,
    fx_ranges: [2][2]c.GLint = .{ .{ 0, 0 }, .{ 0, 0 } },
    /// 足音の水紋: 置いた所(ワールド)と時刻・足が床に着いているか・最後に調べた時刻
    steps: [12][4]f32 = [_][4]f32{.{ 0, 0, 0, -100 }} ** 12,
    step_i: usize = 0,
    foot_down: [2]bool = .{ true, true },
    step_t: f32 = -1,
    fbos: [4]Fbo = [_]Fbo{.{}} ** 4,
    // 筒(drum.zig)を操作する腕と指(drumPose): 骨ごとの上書き・指の曲げ・手の起こし方・目の向き
    over: []Over = &.{},
    curl: [2][5][3]f32 = .{.{.{ 0, 0, 0 }} ** 5} ** 2,
    hand_up: [2]f32 = .{ 0, 0 },
    hand_flat: [2]f32 = .{ 0, 0 },
    eye_dir: [2]f32 = .{ 0, 0 },
};
/// いま扱っているキャラクターの状態。ふだんは本人(st_main)。2 人で踊るときは、相手(st_partner)を描く間だけ切り替える
var st_main: State = .{};
var st_partner: State = .{};
var st: *State = &st_main;

/// 使うモデルの道: 設定の character { model … } → ame-ctl character で選んだもの(状態ファイル)
fn modelPath(app: *App, buf: []u8) ?[]const u8 {
    if (st == &st_partner) return if (st.model_ovr_len > 0) st.model_ovr[0..st.model_ovr_len] else null; // 相手は選んだモデルだけ
    const cfg = app.cfg.char_model.get();
    if (cfg.len > 0) return expandHome(cfg, buf);
    var pb: [512]u8 = undefined;
    const sp = lib.paths.stateFile(&pb, "character") orelse return null;
    const f = std.fs.cwd().openFile(sp, .{}) catch return null;
    defer f.close();
    const n = f.readAll(buf) catch return null;
    const line = std.mem.trim(u8, buf[0..n], " \t\r\n");
    if (line.len == 0) return null;
    return buf[0..line.len];
}

fn expandHome(p: []const u8, buf: []u8) ?[]const u8 {
    if (std.mem.startsWith(u8, p, "~/")) return std.fmt.bufPrint(buf, "{s}/{s}", .{ std.posix.getenv("HOME") orelse "", p[2..] }) catch null;
    return std.fmt.bufPrint(buf, "{s}", .{p}) catch null;
}

/// この出力の壁紙の上にキャラクターを描くか(秘書として手前に出ている間は描かない)
pub fn visibleOn(app: *App, out: *const Output) bool {
    if (st.desk != null) return false;
    const ws = app.cfg.char_workspace;
    if (ws == 0) return false;
    if (ws == cfgmod.CHAR_ALL) {
        // どのワークスペースにもいる: フォーカスのある出力にだけ(画面が 2 つでも 1 人)
        const fo = app.focused_output orelse (if (app.outputs.items.len > 0) app.outputs.items[0] else return false);
        if (fo != out) return false;
    } else if (ws > 9 or out.focused_tags & (@as(u32, 1) << @intCast(ws - 1)) == 0) return false;
    var b: [512]u8 = undefined;
    return modelPath(app, &b) != null and st.state.load(.acquire) != .failed;
}

/// ame-ctl character <道> / off: 選んだモデルを覚えて、読み直す
pub fn choose(app: *App, path: ?[]const u8) bool {
    var pb: [512]u8 = undefined;
    const sp = lib.paths.stateFile(&pb, "character") orelse return false;
    if (path) |p| {
        var eb: [512]u8 = undefined;
        const full = expandHome(p, &eb) orelse return false;
        std.fs.cwd().access(full, .{}) catch return false;
        if (std.fs.path.dirname(sp)) |d| std.fs.cwd().makePath(d) catch {};
        const f = std.fs.cwd().createFile(sp, .{ .mode = 0o600 }) catch return false;
        defer f.close();
        f.writeAll(full) catch return false;
    } else std.fs.cwd().deleteFile(sp) catch {};
    closeFront(app);
    unload(app);
    for (app.outputs.items) |o| if (o.wall) |w| w.characterChanged();
    return true;
}

// ---------------------------------------------------------------------------
// GL
// ---------------------------------------------------------------------------

const vs_src =
    \\#version 300 es
    \\layout(location = 0) in vec3 a_pos;
    \\layout(location = 1) in vec3 a_nrm;
    \\layout(location = 2) in vec2 a_uv;
    \\layout(location = 3) in vec4 a_bones;
    \\layout(location = 4) in vec4 a_w;
    \\layout(location = 5) in vec3 a_blink;
    \\layout(location = 6) in float a_edge;
    \\layout(location = 7) in vec3 a_soft;
    \\layout(location = 8) in vec3 a_smile;
    \\layout(location = 9) in vec3 a_face;
    \\uniform highp sampler2D u_bones;
    \\uniform mat4 u_vp; uniform mat4 u_model;
    \\uniform float u_outline;
    \\uniform float u_blink; uniform float u_soft; uniform float u_smile;
    \\out vec3 v_n; out vec2 v_uv; out vec3 v_pos;
    \\mat4 bone(float f){
    \\  int i = int(f) * 4;
    \\  return mat4(texelFetch(u_bones, ivec2(i & 255, i >> 8), 0), texelFetch(u_bones, ivec2((i + 1) & 255, (i + 1) >> 8), 0),
    \\              texelFetch(u_bones, ivec2((i + 2) & 255, (i + 2) >> 8), 0), texelFetch(u_bones, ivec2((i + 3) & 255, (i + 3) >> 8), 0));
    \\}
    \\void main(){
    \\  vec3 p = a_pos + a_blink * u_blink + a_soft * u_soft + a_smile * u_smile + a_face;
    \\  mat4 m = u_model * (bone(a_bones.x) * a_w.x + bone(a_bones.y) * a_w.y + bone(a_bones.z) * a_w.z + bone(a_bones.w) * a_w.w);
    \\  vec4 wp = m * vec4(p, 1.0);
    \\  vec3 n = normalize(mat3(m) * a_nrm);
    \\  if (u_outline > 0.0) wp.xyz += n * u_outline * a_edge;
    \\  v_n = n; v_uv = a_uv; v_pos = wp.xyz;
    \\  gl_Position = u_vp * wp;
    \\}
;

const fs_src =
    \\#version 300 es
    \\precision highp float;
    \\in vec3 v_n; in vec2 v_uv; in vec3 v_pos;
    \\uniform sampler2D u_tex; uniform int u_has_tex;
    \\uniform vec4 u_diffuse; uniform vec3 u_ambient; uniform vec3 u_light; uniform vec3 u_eye;
    \\uniform float u_outline; uniform vec4 u_edge;
    \\uniform highp sampler2D u_sdepth; uniform int u_occl; uniform vec4 u_sub; uniform vec2 u_size;
    \\out vec4 o;
    \\void main(){
    \\  if (u_occl == 1) {                                 // ステージの木などより奥の所は描かない(同じカメラの深度と比べる)
    \\    vec2 ndc = mix(u_sub.xy, u_sub.zw, gl_FragCoord.xy / u_size);
    \\    if (gl_FragCoord.z > texture(u_sdepth, ndc * 0.5 + 0.5).r + 0.00002) discard;
    \\  }
    \\  if (u_outline > 0.0) { o = vec4(u_edge.rgb * u_edge.a, u_edge.a); return; }
    \\  vec4 t = u_has_tex == 1 ? texture(u_tex, v_uv) : vec4(1.0);
    \\  float a = t.a * u_diffuse.a;
    \\  if (a < 0.01) discard;
    \\  vec3 n = normalize(v_n);
    \\  vec3 V = normalize(u_eye - v_pos);
    \\  if (dot(n, V) < 0.0) n = -n;                       // 両面の材質の裏側
    \\  float l = dot(n, normalize(u_light));
    \\  float toon = mix(0.74, 1.0, smoothstep(-0.05, 0.12, l));   // 2 段のトゥーン
    \\  vec3 base = clamp(u_ambient + u_diffuse.rgb * 0.6, 0.0, 1.0) * t.rgb;
    \\  vec3 col = base * toon;
    \\  float rim = pow(1.0 - max(dot(n, V), 0.0), 3.0);   // 縁の柔らかい光
    \\  col += vec3(0.85, 0.92, 1.0) * rim * 0.16;
    \\  o = vec4(col * a, a);
    \\}
;

const comp_vs =
    \\#version 300 es
    \\uniform vec4 u_rect;
    \\out vec2 v_uv;
    \\void main(){
    \\  vec2 p = vec2(float(gl_VertexID & 1), float((gl_VertexID >> 1) & 1));
    \\  v_uv = p;
    \\  gl_Position = vec4(mix(u_rect.xy, u_rect.zw, p), 0.0, 1.0);
    \\}
;
const comp_fs =
    \\#version 300 es
    \\precision mediump float;
    \\in vec2 v_uv; uniform sampler2D u_tex; uniform float u_alpha; out vec4 o;
    \\void main(){ o = texture(u_tex, v_uv) * u_alpha; }
;

/// 名前のモーフを重みを掛けて足し合わせる(無いモーフは飛ばす)
fn bake(m: *const pmx.Model, out: [][3]f32, parts: []const struct { []const u8, f32 }) void {
    @memset(out, .{ 0, 0, 0 });
    for (parts) |pt| {
        const i = m.findMorph(pt[0]) orelse continue;
        for (m.morphs[i].offsets) |o| {
            if (o.index >= out.len) continue;
            for (0..3) |k| out[o.index][k] += o.d[k] * pt[1];
        }
    }
}

fn upload() bool {
    const l = st.loaded orelse return false;
    const m = &l.model;
    st.prog = gfx.program(vs_src, fs_src) catch return false;
    st.comp = gfx.program(comp_vs, comp_fs) catch return false;
    c.glGenVertexArrays(1, &st.vao);
    c.glBindVertexArray(st.vao);
    c.glGenBuffers(9, &st.vbos);
    const nv = m.pos.len;
    // まばたきの差分(頂点ごと)
    const blink = ca.alloc([3]f32, nv) catch return false;
    defer ca.free(blink);
    @memset(blink, .{ 0, 0, 0 });
    const bm = m.findMorph("まばたき") orelse m.findMorph("blink") orelse m.findMorph("Blink");
    if (bm) |i| {
        for (m.morphs[i].offsets) |o| blink[o.index] = o.d;
        st.has_blink = m.morphs[i].offsets.len > 0;
    }
    // 表情: ふだんの静かでやわらかい顔(少し垂れた目・わずかに下がった眉・かすかな微笑み)と、微笑み
    const soft = ca.alloc([3]f32, nv) catch return false;
    defer ca.free(soft);
    const smile = ca.alloc([3]f32, nv) catch return false;
    defer ca.free(smile);
    bake(m, soft, &.{ .{ "垂れ目", 0.35 }, .{ "困る", 0.22 }, .{ "口角上げ", 0.3 } });
    bake(m, smile, &.{ .{ "笑い", 0.5 }, .{ "にこり", 0.45 }, .{ "口角上げ", 0.55 } });
    const attrs = [_]struct { data: []const u8, size: c_int, kind: c.GLenum }{
        .{ .data = std.mem.sliceAsBytes(m.pos), .size = 3, .kind = c.GL_FLOAT },
        .{ .data = std.mem.sliceAsBytes(m.normal), .size = 3, .kind = c.GL_FLOAT },
        .{ .data = std.mem.sliceAsBytes(m.uv), .size = 2, .kind = c.GL_FLOAT },
        .{ .data = std.mem.sliceAsBytes(m.bones), .size = 4, .kind = c.GL_UNSIGNED_SHORT },
        .{ .data = std.mem.sliceAsBytes(m.weights), .size = 4, .kind = c.GL_FLOAT },
        .{ .data = std.mem.sliceAsBytes(blink), .size = 3, .kind = c.GL_FLOAT },
        .{ .data = std.mem.sliceAsBytes(m.edge), .size = 1, .kind = c.GL_FLOAT },
        .{ .data = std.mem.sliceAsBytes(soft), .size = 3, .kind = c.GL_FLOAT },
        .{ .data = std.mem.sliceAsBytes(smile), .size = 3, .kind = c.GL_FLOAT },
    };
    for (attrs, 0..) |at, i| {
        c.glBindBuffer(c.GL_ARRAY_BUFFER, st.vbos[i]);
        c.glBufferData(c.GL_ARRAY_BUFFER, @intCast(at.data.len), at.data.ptr, c.GL_STATIC_DRAW);
        c.glEnableVertexAttribArray(@intCast(i));
        c.glVertexAttribPointer(@intCast(i), at.size, at.kind, c.GL_FALSE, 0, null);
    }
    c.glGenBuffers(1, &st.ebo);
    c.glBindBuffer(c.GL_ELEMENT_ARRAY_BUFFER, st.ebo);
    c.glBufferData(c.GL_ELEMENT_ARRAY_BUFFER, @intCast(m.indices.len * 4), m.indices.ptr, c.GL_STATIC_DRAW);
    c.glBindVertexArray(0);

    // テクスチャ(UV が 0〜1 をはみ出すモデルがあるので繰り返し)
    st.textures = ca.alloc(c.GLuint, l.images.len) catch return false;
    for (l.images, st.textures) |*img, *t| {
        t.* = 0;
        const px = img.px orelse continue;
        c.glGenTextures(1, t);
        c.glBindTexture(c.GL_TEXTURE_2D, t.*);
        c.glPixelStorei(c.GL_UNPACK_ALIGNMENT, 1);
        c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA8, img.w, img.h, 0, c.GL_RGBA, c.GL_UNSIGNED_BYTE, px);
        c.glGenerateMipmap(c.GL_TEXTURE_2D);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR_MIPMAP_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_REPEAT);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_REPEAT);
        c.stbi_image_free(px);
        img.px = null;
    }

    // ボーンの行列のテクスチャ
    const nb = @max(m.bone_list.len, 1);
    st.bone_rows = @intCast((nb * 4 + BONE_TEX_W - 1) / BONE_TEX_W);
    st.global = ca.alloc(Mat, nb) catch return false;
    st.done = ca.alloc(bool, nb) catch return false;
    st.aglobal = ca.alloc(Mat, nb) catch return false;
    st.adone = ca.alloc(bool, nb) catch return false;
    st.over = ca.alloc(Over, nb) catch return false;
    @memset(st.over, .{ .r = ident(), .w = 0 });
    st.skin = ca.alloc(f32, @as(usize, @intCast(st.bone_rows)) * BONE_TEX_W * 4) catch return false;
    @memset(st.skin, 0);
    c.glGenTextures(1, &st.bone_tex);
    c.glBindTexture(c.GL_TEXTURE_2D, st.bone_tex);
    c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA32F, BONE_TEX_W, st.bone_rows, 0, c.GL_RGBA, c.GL_FLOAT, null);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_NEAREST);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_NEAREST);

    st.bn = .{
        .center = m.findBone("センター"),
        .lower = m.findBone("下半身"),
        .upper = m.findBone("上半身"),
        .upper2 = m.findBone("上半身2"),
        .neck = m.findBone("首"),
        .head = m.findBone("頭"),
        .arms = .{ m.findBone("左腕"), m.findBone("右腕") },
        .elbows = .{ m.findBone("左ひじ"), m.findBone("右ひじ") },
        .wrists = .{ m.findBone("左手首"), m.findBone("右手首") },
        // 足は「D」のボーン(足D など)があればそちら: 多くのモデルは体を D のボーンで動かし、足・ひざは IK 用で頂点を持たない
        .legs = .{ m.findBone("左足D") orelse m.findBone("左足"), m.findBone("右足D") orelse m.findBone("右足") },
        .knees = .{ m.findBone("左ひざD") orelse m.findBone("左ひざ"), m.findBone("右ひざD") orelse m.findBone("右ひざ") },
        .ankles = .{ m.findBone("左足首D") orelse m.findBone("左足首"), m.findBone("右足首D") orelse m.findBone("右足首") },
        .shoulders = .{ m.findBone("左肩"), m.findBone("右肩") },
        .twists = .{ m.findBone("左手捩"), m.findBone("右手捩") },
        .eyes = m.findBone("両目"),
    };
    inline for (.{ "左", "右" }, 0..) |lr, k| {
        inline for (.{ .{ "親指０", "親指１", "親指２" }, .{ "人指１", "人指２", "人指３" }, .{ "中指１", "中指２", "中指３" }, .{ "薬指１", "薬指２", "薬指３" }, .{ "小指１", "小指２", "小指３" } }, 0..) |f, fi| {
            inline for (f, 0..) |nm, j| st.bn.fingers[k][fi][j] = m.findBone(lr ++ nm);
        }
    }
    // 大きさ(見えない材質の頂点も含めた外枠。カメラの距離と、描く矩形を決める)
    st.lo = .{ 1e9, 1e9, 1e9 };
    st.hi = .{ -1e9, -1e9, -1e9 };
    for (m.pos) |p| for (0..3) |k| {
        st.lo[k] = @min(st.lo[k], p[k]);
        st.hi[k] = @max(st.hi[k], p[k]);
    };
    // 太ももの長さ(座るとき、これだけ腰を下ろす)
    if (st.bn.legs[0]) |lg| if (st.bn.knees[0]) |kn| {
        const H = st.hi[1] - st.lo[1];
        const d = m.bone_list[lg].pos[1] - m.bone_list[kn].pos[1];
        if (H > 0 and d > 0) st.thigh = d / H;
        if (H > 0) st.knee_h = (m.bone_list[kn].pos[1] - st.lo[1]) / H;
    };
    measureBody(m);
    setupPhys(m);
    loadGait(m);
    log.info("揺れ物: 骨 {d}・当たり判定 {d}", .{ st.phys.len, st.colliders.len });
    log.info("{s}: 頂点 {d}・材質 {d}・ボーン {d}・まばたき {s}", .{ m.name, nv, m.materials.len, m.bone_list.len, if (st.has_blink) "あり" else "なし" });
    st.ready = true;
    return true;
}

fn unload(app: *App) void {
    _ = app;
    if (st.thread) |t| {
        t.join();
        st.thread = null;
    }
    if (st.ready) {
        c.glDeleteVertexArrays(1, &st.vao);
        c.glDeleteBuffers(9, &st.vbos);
        if (st.face_vbo != 0) c.glDeleteBuffers(1, &st.face_vbo);
        ca.free(st.face_buf);
        c.glDeleteBuffers(1, &st.ebo);
        for (st.textures) |t| if (t != 0) c.glDeleteTextures(1, &t);
        c.glDeleteTextures(1, &st.bone_tex);
        c.glDeleteProgram(st.prog);
        c.glDeleteProgram(st.comp);
        ca.free(st.textures);
        ca.free(st.global);
        ca.free(st.done);
        ca.free(st.aglobal);
        ca.free(st.adone);
        ca.free(st.over);
        st.aglobal = &.{};
        st.adone = &.{};
        ca.free(st.skin);
        ca.free(st.cloth_w);
        ca.free(st.cloth_t);
        st.cloth_w = &.{};
        st.cloth_t = &.{};
        st.prof_ok = false;
        freePhys();
        stopGait();
        stopMotion();
    }
    if (st.loaded) |l| {
        for (l.images) |img| if (img.px) |px| c.stbi_image_free(px);
        ca.free(l.images);
        l.model.deinit();
        ca.destroy(l);
    }
    if (st.prop_prog != 0) {
        c.glDeleteProgram(st.prop_prog);
        c.glDeleteVertexArrays(1, &st.prop_vao);
        c.glDeleteBuffers(1, &st.prop_vbo);
    }
    if (st.stl_vao != 0) {
        c.glDeleteVertexArrays(1, &st.stl_vao);
        c.glDeleteBuffers(1, &st.stl_vbo);
    }
    st.props.verts.deinit(ca);
    if (st.fx_vao != 0) {
        c.glDeleteVertexArrays(1, &st.fx_vao);
        c.glDeleteBuffers(1, &st.fx_vbo);
    }
    st.fx.deinit(ca);
    for (&st.fbos) |*f| freeFbo(f);
    // アプリ・秘書の仕事・タイマーは残す(モデルを替えても続ける)
    const keep_app = st.app;
    const keep_task = st.task;
    const keep_timer = st.timer;
    const keep = .{ st.ai, st.talk, st.act };
    st.* = .{};
    st.app = keep_app;
    st.task = keep_task;
    st.timer = keep_timer;
    st.ai, st.talk, st.act = keep;
}

fn freeFbo(f: *Fbo) void {
    if (f.fbo != 0) {
        c.glDeleteFramebuffers(1, &f.ms_fbo);
        c.glDeleteRenderbuffers(1, &f.ms_color);
        c.glDeleteRenderbuffers(1, &f.ms_depth);
        c.glDeleteFramebuffers(1, &f.fbo);
        c.glDeleteTextures(1, &f.tex);
    }
    f.* = .{};
}

fn fboFor(key: *const anyopaque, w: c_int, h: c_int) ?*Fbo {
    var slot: ?*Fbo = null;
    for (&st.fbos) |*f| if (f.key == key) {
        slot = f;
    };
    if (slot == null) for (&st.fbos) |*f| if (f.key == null) {
        slot = f;
        break;
    };
    const f = slot orelse return null;
    if (f.key == key and f.w == w and f.h == h) return f;
    freeFbo(f);
    f.key = key;
    f.w = w;
    f.h = h;
    c.glGenFramebuffers(1, &f.ms_fbo);
    c.glGenRenderbuffers(1, &f.ms_color);
    c.glGenRenderbuffers(1, &f.ms_depth);
    c.glBindRenderbuffer(c.GL_RENDERBUFFER, f.ms_color);
    c.glRenderbufferStorageMultisample(c.GL_RENDERBUFFER, 4, c.GL_RGBA8, w, h);
    c.glBindRenderbuffer(c.GL_RENDERBUFFER, f.ms_depth);
    c.glRenderbufferStorageMultisample(c.GL_RENDERBUFFER, 4, c.GL_DEPTH_COMPONENT24, w, h);
    c.glBindFramebuffer(c.GL_FRAMEBUFFER, f.ms_fbo);
    c.glFramebufferRenderbuffer(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_RENDERBUFFER, f.ms_color);
    c.glFramebufferRenderbuffer(c.GL_FRAMEBUFFER, c.GL_DEPTH_ATTACHMENT, c.GL_RENDERBUFFER, f.ms_depth);
    c.glGenTextures(1, &f.tex);
    c.glBindTexture(c.GL_TEXTURE_2D, f.tex);
    c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA8, w, h, 0, c.GL_RGBA, c.GL_UNSIGNED_BYTE, null);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
    c.glGenFramebuffers(1, &f.fbo);
    c.glBindFramebuffer(c.GL_FRAMEBUFFER, f.fbo);
    c.glFramebufferTexture2D(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_TEXTURE_2D, f.tex, 0);
    c.glBindFramebuffer(c.GL_FRAMEBUFFER, 0);
    return f;
}

/// 壁紙の上に描かなくなった出力: フレームバッファを返す(MSAA は大きい)
pub fn release(out: *Output) void {
    for (&st.fbos) |*f| if (f.key == @as(*const anyopaque, out)) freeFbo(f);
}

pub fn outputRemoved(out: *Output) void {
    release(out);
    if (st.desk_out == out) if (st.app) |a| closeFront(a);
}

// ---------------------------------------------------------------------------
// 動き(人のように: 体の部分ごとに少しずつずれた位相・ランダムな間)
// ---------------------------------------------------------------------------

/// そのボーンが体の左右どちらにあるか(X の符号)
fn sideOf(i: usize) f32 {
    const l = st.loaded orelse return 1;
    return if (l.model.bone_list[i].pos[0] >= 0) 1 else -1;
}

fn approach(v: *f32, to: f32, rate: f32, dt: f32) void {
    v.* += (to - v.*) * (1 - @exp(-dt * rate));
}

/// approach と同じくらいの時間で着くが、動き出しもなめらか。体や頭の向きに使う(急に回り出すと、髪や服がむちのように振られる)
fn turnTo(v: *f32, speed: *f32, to: f32, rate: f32, dt: f32) void {
    sway.settle(v, speed, to, rate * 2, dt);
}

/// 姿勢(角度はラジアン。左右の組は [左, 右])。基本の姿勢としぐさの姿勢を混ぜて使う
const Pose = extern struct {
    /// 腕: 前へ, 内へ(Y), 下へ(T ポーズから)
    arm: [2][3]f32 = .{ .{ 0, 0.22, 0.85 }, .{ 0, 0.22, 0.85 } },
    /// ひじ: 前へ曲げる, 上へたたむ
    elbow: [2][2]f32 = .{ .{ 0.15, -0.1 }, .{ 0.15, -0.1 } },
    /// 手首: 前へ, 上へ
    wrist: [2][2]f32 = .{ .{ 0, 0 }, .{ 0, 0 } },
    /// 上半身・下半身: 後ろへ反る, ひねり(Y), 横へ
    upper: [3]f32 = .{ 0, 0, 0 },
    lower: [3]f32 = .{ 0, 0, 0 },
    /// 頭: 上を向く, 横を向く(+ で -X), かしげる
    head: [3]f32 = .{ 0, 0, 0 },
    /// 足: 前へ, 外へ。ひざ: 曲げる(+ で後ろへ)。足首: 前へ
    leg: [2][2]f32 = .{ .{ 0, 0 }, .{ 0, 0 } },
    knee: [2]f32 = .{ 0, 0 },
    ankle: [2]f32 = .{ 0, 0 },
    /// 腰(センター)のずれ。体の高さに対する割合
    hip: [3]f32 = .{ 0, 0, 0 },
    /// 体ごとの回転(センター): 後ろへもたれる, ひねり, 横へ
    body: [3]f32 = .{ 0, 0, 0 },
};
const POSE_N = @sizeOf(Pose) / 4;

fn mix(a: Pose, b: Pose, t: f32) Pose {
    const pa: [POSE_N]f32 = @bitCast(a);
    const pb: [POSE_N]f32 = @bitCast(b);
    var r: [POSE_N]f32 = undefined;
    for (&r, pa, pb) |*x, u, v| x.* = u + (v - u) * t;
    return @bitCast(r);
}

/// しぐさ(参考: 待機のモーション。蝶を指先にとまらせて見る・胸に手・後ろ手・手を高く上げる・椅子に腰かける)
const Gesture = enum { none, butterfly, chest, clasp, reach, sit, bow, gaze, cheek, float, peek, feel, strike, operate };

fn ease(x: f32) f32 {
    const t = std.math.clamp(x, 0, 1);
    return t * t * (3 - 2 * t);
}

/// いま混ぜているしぐさの強さ(0 … 1)
fn gestureWeight(t: f32) f32 {
    if (st.gest == .none) return 0;
    const d = t - st.gest_t;
    const fade: f32 = if (st.gest == .sit) 1.4 else 0.8;
    return ease(d / fade) * ease((st.gest_dur - d) / fade);
}

/// しぐさの姿勢。d: 始まってからの秒
fn gesturePose(g: Gesture, base: Pose, d: f32) Pose {
    var p = base;
    const R = 1; // 右
    const L = 0;
    switch (g) {
        .none => {},
        .butterfly => {
            // 参考: キャラクター画面の待機。左手を、ひじを脇に寄せたまま前腕を立てて肩の横へ上げ、上へ向けた手のひらに蝶をとめて首をかしげて見つめる。
            // 3 秒ほどで蝶が飛び立つと目で追い、その手をそっと胸に当てて、こちらを見る
            const off = ease((d - 3.0) / 0.5); // 飛び立つ
            const chest = ease((d - 3.4) / 0.8); // 手を胸へ
            const up = [_]f32{ 0.3, 0, 1.25 };
            const at = [_]f32{ 0.5, 0.1, 1.15 };
            inline for (0..3) |k| p.arm[L][k] = up[k] + (at[k] - up[k]) * chest;
            p.elbow[L] = .{ 2.0 - 0.25 * chest, 1.0 - 0.3 * chest };
            p.wrist[L] = .{ (-0.4 + @sin(d * 1.3) * 0.06) * (1 - chest) + 0.15 * chest, 0.2 * (1 - chest) };
            p.head = .{ -0.12 + 0.3 * off * (1 - chest) - 0.06 * chest, -0.25 * (1 - chest), -0.13 * (1 - chest) + 0.06 * chest };
            p.upper = .{ -0.02, -0.05 * (1 - chest), 0 };
        },
        .float => {
            // 参考: 待機のモーション。右回りに 3/4 回って横を向き(体の向きは behave が回す)、ふわりと浮いて後ろへもたれ、
            // ひざを立てて両手を胸の前で組み、目を伏せて漂う
            const turn = @sin(std.math.clamp(d / 1.9, 0, 1) * std.math.pi); // 回る間、腕が少し体から離れる
            const r = floatRecline(d);
            inline for (.{ L, R }) |k| {
                p.arm[k][0] += 0.15 * turn;
                p.arm[k][2] -= 0.3 * turn;
            }
            const lie = Pose{
                .body = .{ 0.95, 0, 0 },
                .hip = .{ 0, 0.1 + @sin(d * 1.1) * 0.008, 0 },
                .upper = .{ -0.12, 0, 0 },
                .leg = .{ .{ 1.35, 0.02 }, .{ 1.0, -0.02 } },
                .knee = .{ 2.0, 1.25 },
                .ankle = .{ -0.5, -0.4 },
                .arm = .{ .{ 0.75, 0.6, 0.9 }, .{ 0.75, 0.6, 0.9 } },
                .elbow = .{ .{ 2.25, 0.2 }, .{ 2.25, 0.2 } },
                .wrist = .{ .{ -0.2, 0 }, .{ -0.2, 0 } },
                .head = .{ -0.35, 0, 0.12 },
            };
            p = mix(p, lie, r);
        },
        .operate => {
            // 横の窓(ファイルマネージャー・エディタ)を操作する: 窓の方へ体を向け、右手を前へ伸ばして触れる。
            // エディタはペンを持って書く(手首を小さく動かす)。窓が閉じたら手を下ろす
            const on = ease(d / 0.5) * (1 - ease((d - st.gest_dur + 0.6) / 0.6));
            if (drumStage()) { // 筒: 腕は drumPose が決める。ここは少し前へ傾くだけ
                p.upper[0] -= 0.05 * on;
                return p;
            }
            // どの窓もペンで: 右手にペンを持って窓へ伸ばし(届かせるのは penReach)、書く間は手首を小さく動かす。
            // 左手は腰の前で軽く控える(胸の前へ寄せると、窓へ伸ばす右腕と交差する)
            const tp = stage.tap(st.time);
            const w: f32 = if (stage.busy(st.time)) 1.0 else 0.3;
            p.arm[R] = mixArr(p.arm[R], [3]f32{ 1.15, 0.15, 0.9 }, on);
            p.elbow[R] = mixArr(p.elbow[R], [2]f32{ 0.9 + @sin(d * 2.1) * 0.05 * w + 0.2 * tp, @sin(d * 7) * 0.06 * w }, on);
            p.wrist[R] = mixArr(p.wrist[R], [2]f32{ -0.3 + @sin(d * 11) * 0.08 * w - 0.2 * tp, @sin(d * 5) * 0.1 * w }, on);
            p.arm[L] = mixArr(p.arm[L], [3]f32{ 0.35, 0.05, 1.25 }, on);
            p.elbow[L] = mixArr(p.elbow[L], [2]f32{ 0.75, 0 }, on);
            p.head = .{ -0.13 * on, 0, -0.04 * on };
        },
        .strike => {
            // 攻撃: 振りかぶって一歩踏み込み、右手を前へ突き出す(伴侶の蝶がその先へ飛んで弾ける)。少し残心して戻る
            const wind = @sin(std.math.clamp(d / 0.7, 0, 1) * std.math.pi); // 振りかぶる
            const hit = ease((d - 0.45) / 0.25) * (1 - ease((d - 1.9) / 0.8)); // 突き出して、残して、戻す
            const recoil = @sin(std.math.clamp((d - 0.7) / 0.5, 0, 1) * std.math.pi) * hit;
            p.upper[1] += 0.3 * wind - 0.28 * hit;
            p.upper[0] -= 0.08 * hit - 0.04 * recoil;
            p.arm[R] = mixArr(p.arm[R], [3]f32{ 0.3, 0.7, 0.55 }, wind * (1 - hit));
            p.arm[R] = mixArr(p.arm[R], STRIKE_ARM, hit);
            p.elbow[R] = mixArr(p.elbow[R], [2]f32{ 0.15, 0 }, hit);
            p.wrist[R] = mixArr(p.wrist[R], [2]f32{ 0, -0.7 }, hit); // 手のひらを前へ
            p.arm[L] = mixArr(p.arm[L], [3]f32{ -0.35, 0, 0.75 }, hit); // 左手は後ろへ流す
            p.leg[R][0] += 0.3 * hit;
            p.leg[L][0] -= 0.15 * hit;
            p.knee[R] += 0.15 * hit;
            p.hip[1] -= 0.01 * hit;
            p.head = .{ -0.05 * hit, -0.1 * hit, 0 };
        },
        .feel => {
            // 参考: 星の海を前に、右手をそっと胸に当てて目を閉じ、やがて両手を前へ差し伸べて、ひらいた手で何かを感じ取る
            const heart = ease(d / 1.2) * (1 - ease((d - 3.0) / 1.3));
            const open = ease((d - 3.0) / 1.5);
            p.arm[R] = mixArr(p.arm[R], [3]f32{ 0.45, 0.55, 1.05 }, heart);
            p.elbow[R] = mixArr(p.elbow[R], [2]f32{ 2.15, 0.35 }, heart);
            p.wrist[R] = mixArr(p.wrist[R], [2]f32{ 0.15, 0 }, heart);
            inline for (.{ L, R }, .{ 0.0, 0.7 }) |k, ph| {
                p.arm[k] = mixArr(p.arm[k], FEEL_ARM, open);
                p.elbow[k] = mixArr(p.elbow[k], FEEL_ELBOW, open);
                // 指先がゆっくり揺れる(左右で少しずらす)
                p.wrist[k] = mixArr(p.wrist[k], [2]f32{ FEEL_WRIST + @sin(d * 1.1 + ph) * 0.08, 0 }, open);
            }
            p.head = .{ -0.2 * heart + 0.12 * open, 0, 0.05 * heart };
            p.upper = .{ -0.03 * heart + 0.03 * open, 0, 0 };
        },
        .peek => {
            // こちらを覗き込む: 二歩こちらへ寄って、手を後ろで組み、ひざを少し曲げて上体を前へ傾け、首をかしげて見上げるように微笑む。最後に二歩下がる
            const near = peekNear(d);
            const lean = ease((d - 0.9) / 1.0) * ease((PEEK_DUR - 1.3 - d) / 0.9);
            p.hip[2] -= 0.6 * near; // 手前(MMD の前は −Z)へ
            // 歩み: 寄るとき・下がるとき、左右の足を一歩ずつ
            inline for (.{ L, R }, .{ 0.15, 0.75 }) |k, at| {
                const fwd = @sin(std.math.clamp((d - at) / 0.65, 0, 1) * std.math.pi);
                const bwd = @sin(std.math.clamp((d - (PEEK_DUR - 1.6 + at)) / 0.65, 0, 1) * std.math.pi);
                p.leg[k][0] += 0.32 * fwd - 0.22 * bwd + 0.37 * lean;
                p.knee[k] += 0.55 * fwd + 0.35 * bwd + 0.75 * lean;
                p.ankle[k] += 0.38 * lean; // 足の裏を床と平らに(脚・ひざ・足首の角度の和を 0 に)
            }
            p.hip[1] -= 0.035 * lean; // ひざを曲げたぶん腰が下がる(足が床に沈まないように)
            // 手を後ろで組む
            inline for (.{ L, R }) |k| {
                p.arm[k] = mixArr(p.arm[k], PEEK_ARM, near);
                p.arm[k][0] -= 0.6 * lean; // 上体を傾けたぶん腕を後ろへ(そのままだと腕が鉛直に垂れ、ひじの曲げで手が前に来る)
                p.elbow[k] = mixArr(p.elbow[k], PEEK_ELBOW, near);
            }
            p.upper[0] -= 0.6 * lean; // X 回りの + は後ろへ反る
            p.upper[2] += 0.05 * @sin(d * 0.9) * lean;
            // 傾けたぶん首を起こして、こちらを見る。ゆっくり首をかしげ直す
            p.head = .{ 0.5 * lean, 0, (0.2 + 0.06 * @sin(d * 0.8)) * lean };
        },
        .chest => {
            // 右手をそっと胸に当て、少しうつむく
            p.arm[R] = .{ 0.45, 0.55, 1.05 };
            p.elbow[R] = .{ 2.15, 0.35 };
            p.wrist[R] = .{ 0.15, 0 };
            p.head = .{ -0.18, 0.05, -0.12 };
        },
        .clasp => {
            // 両手を体の前で軽く重ね、すっと立って見回す
            inline for (.{ L, R }) |k| {
                p.arm[k] = .{ 0.3, 0.75, 1.05 };
                p.elbow[k] = .{ 1.15, -0.1 };
                p.wrist[k] = .{ 0.2, 0 };
            }
            p.upper = .{ 0.04, 0, 0 };
            p.head = .{ 0.06, @sin(d * 0.7) * 0.35, 0.06 };
        },
        .reach => {
            // 右手を空へ高く上げて、見上げる
            p.arm[R] = .{ 0.35, 0.1, -1.25 };
            p.elbow[R] = .{ 0.35, 0.1 };
            p.wrist[R] = .{ -0.2, 0 };
            p.arm[L] = .{ 0.25, 0.3, 0.95 };
            p.elbow[L] = .{ 0.6, 0.15 };
            p.head = .{ 0.42, 0.15, 0.06 };
            p.upper = .{ 0.08, 0.05, 0 };
        },
        .bow => {
            // 軽く会釈する(両手を前で重ね、上体と頭を少し傾ける)
            const k = @sin(std.math.clamp(d / 1.6, 0, 1) * std.math.pi);
            inline for (.{ L, R }) |s| {
                p.arm[s] = .{ 0.3, 0.75, 1.05 };
                p.elbow[s] = .{ 1.15, -0.1 };
            }
            p.upper = .{ -0.3 * k, 0, 0 };
            p.head = .{ -0.25 * k, 0, 0 };
        },
        .sit => {
            // ひざをそろえ、すねを片側へ流して浅く腰かける(腰は少しひねり、肩は正面へ戻す)
            p.hip = .{ 0, -st.thigh * 0.9 + @sin(d * 1.1) * 0.002, 0 };
            p.lower = .{ 0, 0.22, 0 };
            p.upper = .{ 0.04, -0.17, 0 };
            p.leg[L] = .{ 1.45, -0.05 };
            p.leg[R] = .{ 1.5, -0.1 };
            p.knee = .{ 1.25, 1.55 };
            p.ankle = .{ 0.3, 0.2 };
            inline for (.{ L, R }) |k| {
                // 手はそれぞれ自分の太ももの上(内へ寄せすぎると手が交差する)
                p.arm[k] = .{ 0.45, -0.25, 1.25 };
                p.elbow[k] = .{ 0.0, 0 };
                p.wrist[k] = .{ 0.1, 0 };
            }
            p.head = .{ -0.1, 0.1, 0.12 };
        },
        .gaze => {
            // 背を向けて遠くを眺め(体の向きは behave が回す)、しばらくして肩越しにこちらを振り返って微笑む
            const back = gazeBack(d);
            p.head = .{ 0.08 - 0.06 * back, -st.gaze_dir * 1.05 * back, 0.1 * back * st.gaze_dir };
            p.upper = .{ 0.02, -st.gaze_dir * 0.38 * back, 0 };
            inline for (.{ L, R }) |k| p.arm[k] = .{ -0.08, 0.22, 0.92 }; // 腕は少し後ろへ、力を抜いて
        },
        .cheek => {
            // 右手の指先をそっと頬に添え、手の方へ首を傾けて目を伏せる
            p.arm[R] = .{ 0.5, 0.25, 0.95 };
            p.elbow[R] = .{ 2.35, 0.3 };
            p.wrist[R] = .{ -0.3, 0.3 };
            p.head = .{ -0.15, 0.08, -0.16 };
            p.upper = .{ 0, 0.04, 0 };
        },
    }
    return p;
}

/// 浮いてもたれている強さ(回り終える頃から。終わりの 2 秒で降りる)
const STRIKE_DUR: f32 = 3.0;
const STRIKE_ARM = [3]f32{ 1.45, -0.1, 0.75 };

const FEEL_DUR: f32 = 10;
const FEEL_ARM = [3]f32{ 1.35, 0, 1.0 };
const FEEL_ELBOW = [2]f32{ 0.3, 0.2 };
const FEEL_WRIST: f32 = -0.3;

const PEEK_DUR: f32 = 7.5;
const PEEK_ARM = [3]f32{ -0.6, 0.2, 1.1 };
const PEEK_ELBOW = [2]f32{ 1.0, -0.5 };

/// 覗き込むしぐさで、どれだけ手前に寄っているか(0 … 1)
fn peekNear(d: f32) f32 {
    return ease((d - 0.15) / 1.3) * ease((PEEK_DUR - 0.2 - d) / 1.4);
}

fn mixArr(a: anytype, b: @TypeOf(a), k: f32) @TypeOf(a) {
    var r = a;
    for (&r, b) |*x, y| x.* += (y - x.*) * k;
    return r;
}

fn floatRecline(d: f32) f32 {
    return ease((d - 1.5) / 1.3) * ease((st.gest_dur - d) / 2.2);
}

/// 浮くしぐさの体の向き: 右回りに 3/4 回る(-1.5π)
fn floatSpin(d: f32) f32 {
    return -1.5 * std.math.pi * ease((d - 0.1) / 1.8);
}

/// 振り返っている強さ(遠くを眺めるしぐさの後半)
fn gazeBack(d: f32) f32 {
    return ease((d - 4.5) / 1.3) * ease((st.gest_dur - 1.4 - d) / 1.0);
}

/// グランドピアノを弾く姿勢: 腰かけて、両手は鍵盤の上を左右へ流れ、指で打つ。上体は旋律に乗ってゆるやかに揺れる
fn pianoPose(base: Pose, t: f32) Pose {
    var p = base;
    p.hip = .{ 0, -st.thigh * 0.93, 0 };
    p.lower = .{ 0, 0, 0 };
    p.upper = .{ -0.05 + @sin(t * 0.9) * 0.03, @sin(t * 0.45) * 0.06, @sin(t * 0.7) * 0.03 };
    inline for (0..2) |k| {
        const ph: f32 = if (k == 0) 0 else 2.3;
        p.leg[k] = .{ 1.5, if (k == 0) 0.05 else -0.05 };
        p.knee[k] = 1.45;
        p.ankle[k] = 0;
        const sweep = @sin(t * 0.55 + ph) * 0.1 + @sin(t * 1.7 + ph * 2) * 0.04;
        p.arm[k] = .{ 0.35, 0.3 + sweep, 0.98 }; // 鍵盤は胸に近い高さ: 前腕をほぼ水平に
        p.elbow[k] = .{ 1.5, -0.1 };
        p.wrist[k] = .{ -0.12 + @abs(@sin(t * 7 + ph)) * 0.1, 0 };
    }
    p.ankle[1] = 0.12 * @max(0, @sin(t * 0.8)); // 右足でペダル
    p.head = .{ -0.28 + @sin(t * 0.9 - 0.5) * 0.05, @sin(t * 0.45) * 0.1, 0.08 + @sin(t * 0.33) * 0.05 };
    return p;
}

/// 浮かぶソファでくつろぐ姿勢(筒を操作する間): 深くもたれ、脚を組んで、ゆっくり漂う。腕は drumPose が決める(左手は頬杖・右手はひざの上)
const SOFA_LEAN: f32 = 0.32;
const SOFA_TILT: f32 = 0.2; // 筒の傾き。体と同じだけ傾けると、正面のパネルが顔にかかる
const SOFA_FACE: f32 = 0.5;
const SOFA_HIP = [2]f32{ -0.07, 0.05 };
fn sofaPose(base: Pose, t: f32) Pose {
    var p = base;
    const breath = @sin(t * std.math.tau / 5.0);
    p.body = .{ SOFA_LEAN, 0, 0 };
    p.hip = .{ 0, SOFA_HIP[0] + @sin(t * std.math.tau / 6.5) * 0.006, SOFA_HIP[1] };
    p.lower = .{ 0, 0, 0 };
    p.upper = .{ -0.06 + breath * 0.015, 0, -0.07 }; // 頬杖の側へ少し寄りかかる
    p.leg = .{ .{ 1.2, -0.12 }, .{ 1.52, -0.42 } }; // 右脚を上に、ももを重ねて組む
    p.knee = .{ 1.3, 1.15 };
    p.ankle = .{ -0.25, -0.3 + @sin(t * 0.9) * 0.08 }; // 上の足先がゆっくり揺れる
    p.head = .{ -0.06, -SOFA_FACE * 0.8, 0.16 }; // 体は斜めでも、顔は正面のパネルへ
    return p;
}

/// 座れる骨(脚とひざ)があるか。無ければ、筒の中でも立ったまま
fn sofaOk() bool {
    for (st.bn.legs ++ st.bn.knees) |b| if (b == null) return false;
    return true;
}

/// 音楽が鳴っていて、ピアノを弾いてよいか
fn pianoWanted() bool {
    const app = st.app orelse return false;
    return app.cfg.char_piano and app.media.status == .playing and !dancing(); // 踊っている間は出さない
}

/// 歩く・立つの基本の姿勢
fn basePose(t: f32) Pose {
    const w = st.stride;
    const ph = st.phase;
    const still = 1 - w;
    const breath = @sin(t * std.math.tau / 4.2);
    var p = Pose{};
    // 体: 歩くと肩と腰が逆にひねれ、少し前に傾く。立っていると体重を乗せた足の側へ腰が流れ、上体は逆へ
    const tt = tr();
    p.upper = .{ breath * 0.02 + w * 0.05 + tt.chest, -@sin(ph) * w * 0.09, -st.shift * 0.03 * still };
    p.lower = .{ 0, @sin(ph) * w * 0.1, st.shift * 0.035 * still + @cos(ph) * w * 0.03 };
    for (0..2) |k| {
        const sg: f32 = if (k == 0) 1 else -1;
        // 腕は足と逆に振る。歩くと後ろへ振った方のひじが伸びる
        p.arm[k] = .{ sg * @sin(ph) * w * 0.32 * tt.bounce, 0.22, 0.85 + breath * 0.012 };
        p.elbow[k] = .{ 0.15 + @max(0, sg * @sin(ph)) * 0.2 * w, -0.1 };
        p.leg[k] = .{ -sg * @sin(ph) * 0.42 * w, 0 };
        // ひざは振り出す途中で深く曲げ、立っているときは体重の乗っていない方を少し曲げる。足首は地面に沿うように
        const swing = std.math.pow(f32, @max(0, @sin(ph * sg + 1.9)), 1.5);
        p.knee[k] = (0.06 + swing * 0.8) * w + @max(0, -sg * st.shift) * 0.16 * still;
        p.ankle[k] = sg * @sin(ph) * 0.15 * w + @max(0, -sg * st.shift) * 0.08 * still;
    }
    p.head = .{ tt.head, @sin(ph) * w * 0.05, @sin(t * std.math.tau / 9.0) * 0.02 * still };
    p.hip = .{ st.shift * 0.012 * still + @sin(ph) * 0.006 * w, @abs(@sin(ph)) * 0.012 * w * tt.bounce, 0 };
    if (st.own_glide) {
        // 浮いている: いつも少し浮いてゆるやかに上下し、つま先は下へ。滑っている間は足が少し後ろへ流れ、腕は体から少し離れる
        const g = st.glide;
        p.hip[1] += 0.012 + @sin(t * 1.1) * 0.004 + g * 0.008;
        p.upper[0] -= 0.05 * g;
        for (0..2) |k| {
            const fwd: f32 = if (k == 0) 0.04 else -0.02; // 足を少し前後にずらして、しなやかに
            p.leg[k][0] += fwd - 0.12 * g;
            p.knee[k] += 0.06 + 0.2 * g;
            p.ankle[k] -= 0.25 + 0.2 * g;
            p.arm[k][0] -= 0.15 * g;
            p.arm[k][2] -= 0.12 * g + @sin(t * 0.9 + @as(f32, @floatFromInt(k))) * 0.02;
        }
    }
    return p;
}

fn localRot(i: usize, t: f32) Mat {
    if (motionLive()) if (st.motion) |*mt| if (i < mt.rot.len) return if (i < st.cloth_w.len and st.cloth_w[i] >= 0) mul(mt.rot[i], clothFollow(i, t)) else mt.rot[i];
    const own = procRot(i, t);
    if (gaitUses(i)) |g| return blendRot(own, g.rot[i], st.gait_w);
    if (i < st.over.len and st.over[i].w > 0) return blendRot(own, st.over[i].r, st.over[i].w);
    return own;
}

/// 歩きのモーションをこの骨に使うなら、そのモーション
fn gaitUses(i: usize) ?*Motion {
    if (st.gait_w < 0.001) return null;
    const g = &(st.gait orelse return null);
    return if (i < g.use.len and g.use[i]) g else null;
}

/// 服の根の骨が、脚についていく回転(踊っている間は、モーションの脚の前後の角度から)
fn clothFollow(i: usize, t: f32) Mat {
    var a: [2]f32 = .{ st.pose.leg[0][0], st.pose.leg[1][0] };
    if (motionLive()) if (st.loaded) |l| for (&a, st.bn.legs) |*v, leg| {
        const d = dir3(boneRot(&l.model, leg orelse return ident(), t), .{ 0, -1, 0 });
        v.* = std.math.clamp(std.math.atan2(-d[2], @max(-d[1], 0.05)), -1.2, 1.5); // MMD の前は −Z
    };
    const f = a[1] * (1 - st.cloth_t[i]) + a[0] * st.cloth_t[i]; // [左, 右]
    return rot(if (f > 0) f * st.cloth_w[i] else f * (1 - st.cloth_w[i]), 0, 0);
}

/// 自前の姿勢(歩く・立つ・しぐさ)の骨の回転
fn procRot(i: usize, t: f32) Mat {
    const p = &st.pose;
    const b = st.bn;
    if (b.center == i) return rot(p.body[0], p.body[1], p.body[2]);
    if (b.upper == i) return rot(p.upper[0], p.upper[1], p.upper[2]);
    if (b.lower == i) return rot(p.lower[0], p.lower[1], p.lower[2]);
    // 服(スカート)の根: 前の布は脚を前へ上げたときに、後ろの布は後ろへ引いたときに、その脚と一緒に回る(脚が服を突き抜けないように)
    if (i < st.cloth_w.len and st.cloth_w[i] >= 0) return clothFollow(i, t);
    if (b.upper2 == i) return rot(@sin(t * std.math.tau / 4.2 - 0.6) * 0.012, 0, 0);
    // 首と頭で分けて回す(視線・うなずき・しぐさ)
    if (b.neck == i) return rot((p.head[0] + st.pitch - st.nod) * 0.4, (p.head[1] + st.yaw) * 0.4, 0);
    if (b.head == i) return rot((p.head[0] + st.pitch - st.nod) * 0.6, (p.head[1] + st.yaw) * 0.6, st.tilt + p.head[2]);
    // 左右の組: 腕・ひじ・手首・足は、体の外へ開く向きが左右で逆なので、X の符号 s を掛ける
    inline for (0..2) |k| {
        if (b.arms[k] == i) {
            const s = sideOf(i);
            return rot(p.arm[k][0], s * p.arm[k][1], -s * p.arm[k][2]);
        }
        if (b.elbows[k] == i) {
            const s = sideOf(i);
            return rot(0, s * p.elbow[k][0], s * p.elbow[k][1]);
        }
        if (b.wrists[k] == i) {
            const s = sideOf(i);
            return rot(0, s * p.wrist[k][0], s * p.wrist[k][1]);
        }
        if (b.legs[k] == i) {
            const s = sideOf(i);
            return rot(p.leg[k][0], 0, s * p.leg[k][1] - st.shift * 0.02 * (1 - st.stride));
        }
        if (b.knees[k] == i) return rot(-p.knee[k], 0, 0);
        if (b.ankles[k] == i) return rot(p.ankle[k], 0, 0);
    }
    return ident();
}

// ---------------------------------------------------------------------------
// モーション(MMD の VMD)の再生: ame-ctl character motion <xxx.vmd> | off。
// 流している間は、しぐさ・歩き・腕の当たり判定の代わりに VMD の骨の回転と位置を使い、足ＩＫ などは IK で解く。
// 揺れ物の物理はそのまま(揺れ物の骨に VMD のキーがあれば、それを「しぐさの形」にして揺らす)。表情は VMD の頂点モーフを全部使う(updateFace)
// ---------------------------------------------------------------------------

/// 表情(モーフ)1 つの、キーと頂点のずれ
const Face = struct { keys: []const ach.vmd.MorphKey, offsets: []const pmx.VertexOffset };

/// 体の VMD(main)と同じフォルダにある、表情・リップ・目線・動作補助の VMD を重ねる(選び方は vmdset.zig)。
/// 専用のファイルの動きを、体の VMD に入っている同じ名前のものより優先する。other: 2 人で踊るときのもう 1 人の VMD(無ければ空)
fn addParts(a: std.mem.Allocator, m: *const pmx.Model, mo: *ach.vmd.Motion, dir: []const u8, main: []const u8, other: []const u8) !void {
    var d = try std.fs.openDirAbsolute(dir, .{ .iterate = true });
    defer d.close();
    const main_bones = (vmdCounts(std.fs.cwd(), main) orelse return)[0];
    var parts = std.ArrayListUnmanaged(lib.vmdset.Part){};
    var motions = std.ArrayListUnmanaged(ach.vmd.Motion){};
    var w = try d.walk(a);
    while (w.next() catch null) |e| {
        if ((e.kind != .file and e.kind != .sym_link) or !std.ascii.endsWithIgnoreCase(e.basename, ".vmd") or std.mem.count(u8, e.path, "/") > 2) continue;
        const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, e.path });
        if (std.mem.eql(u8, path, main) or std.mem.eql(u8, path, other)) continue;
        if (other.len > 0 and !lib.vmdset.belongs(path, main, other)) continue;
        const n = vmdCounts(std.fs.cwd(), path) orelse continue;
        if (n[0] + n[1] == 0 or n[0] > main_bones / 10) continue; // カメラ・同じ踊りの別の版
        const data = std.fs.cwd().readFileAlloc(a, path, 64 << 20) catch continue;
        const pm = ach.vmd.parse(a, data, decodeSjis) catch continue;
        if (pm.last > mo.last + mo.last / 4) continue; // 別の踊りのもの
        var p = lib.vmdset.Part{ .hits = &.{}, .path = path };
        var hits = std.ArrayListUnmanaged([]const u8){};
        for (pm.morphs) |t| if (moves(t.keys)) {
            p.keys += t.keys.len;
            if (vertexMorph(m, t.name) != null) try hits.append(a, t.name) else p.missing += 1;
        };
        for (pm.bones) |t| {
            p.keys += t.keys.len;
            if (m.findBone(t.name) != null) try hits.append(a, t.name) else p.missing += 1;
        }
        p.hits = hits.items;
        try parts.append(a, p);
        try motions.append(a, pm);
    }
    var bones = std.ArrayListUnmanaged(ach.vmd.Track).fromOwnedSlice(mo.bones);
    var morphs = std.ArrayListUnmanaged(ach.vmd.MorphTrack).fromOwnedSlice(mo.morphs);
    var taken = std.StringHashMap(void).init(a);
    for (try lib.vmdset.choose(a, parts.items)) |i| {
        const pm = motions.items[i];
        for (pm.morphs) |t| {
            if (!moves(t.keys) or (try taken.getOrPut(t.name)).found_existing) continue;
            if (mo.morph(t.name)) |old| @constCast(old).keys = t.keys else try morphs.append(a, t);
        }
        for (pm.bones) |t| {
            if (t.keys.len == 0 or (try taken.getOrPut(t.name)).found_existing) continue;
            if (mo.bone(t.name)) |old| {
                if (t.keys.len > 1 or old.keys.len == 0) @constCast(old).keys = t.keys; // 1 つだけのキーは、ふつう初期の姿勢
            } else try bones.append(a, t);
        }
        // mo の配列は append で移ることがあるので、つなぎ直す
        mo.bones = bones.items;
        mo.morphs = morphs.items;
        log.info("重ねる VMD: {s}(表情 {d}・骨 {d})", .{ std.fs.path.basename(parts.items[i].path), pm.morphs.len, pm.bones.len });
    }
}

fn moves(keys: []const ach.vmd.MorphKey) bool {
    for (keys) |k| if (k.weight != 0) return true;
    return false;
}

/// 表情の頂点モーフ。モデルに無ければ別名のもの
fn vertexMorph(m: *const pmx.Model, name: []const u8) ?*const pmx.Morph {
    if (exactMorph(m, name)) |x| return x;
    for (lib.vmdset.aliases(name)) |n| if (exactMorph(m, n)) |x| return x;
    return null;
}

fn exactMorph(m: *const pmx.Model, name: []const u8) ?*const pmx.Morph {
    const i = m.findMorph(name) orelse return null;
    return if (m.morphs[i].offsets.len > 0) &m.morphs[i] else null;
}

/// 表情の VMD を頂点のずれにして GPU へ(a_face)。踊っていなければ 0 に戻す。コマが変わらなければ送り直さない
fn updateFace() bool {
    const mt = if (motionLive()) &st.motion.? else null;
    if (mt == null or mt.?.face.len == 0) {
        if (st.face_vbo != 0) {
            c.glBindVertexArray(st.vao);
            c.glDisableVertexAttribArray(9); // 既定の値(0, 0, 0)になる
            c.glBindVertexArray(0);
            c.glDeleteBuffers(1, &st.face_vbo);
            st.face_vbo = 0;
            ca.free(st.face_buf);
            st.face_buf = &.{};
        }
        return false;
    }
    const lo = mt.?.face_lo;
    const hi = mt.?.face_hi;
    if (st.face_vbo == 0) {
        st.face_buf = ca.alloc([3]f32, st.loaded.?.model.pos.len) catch return false;
        @memset(st.face_buf, .{ 0, 0, 0 });
        c.glGenBuffers(1, &st.face_vbo);
        c.glBindVertexArray(st.vao);
        c.glBindBuffer(c.GL_ARRAY_BUFFER, st.face_vbo);
        c.glBufferData(c.GL_ARRAY_BUFFER, @intCast(st.face_buf.len * 12), st.face_buf.ptr, c.GL_DYNAMIC_DRAW);
        c.glEnableVertexAttribArray(9);
        c.glVertexAttribPointer(9, 3, c.GL_FLOAT, c.GL_FALSE, 0, null);
        c.glBindVertexArray(0);
        st.face_frame = -1;
    }
    if (st.face_frame == mt.?.frame) return mt.?.lids;
    st.face_frame = mt.?.frame;
    const buf = st.face_buf[lo..hi];
    @memset(buf, .{ 0, 0, 0 });
    for (mt.?.face) |f| {
        const w = ach.vmd.sampleMorph(f.keys, mt.?.frame);
        if (w != 0) for (f.offsets) |o| {
            for (0..3) |k| st.face_buf[o.index][k] += o.d[k] * w;
        };
    }
    c.glBindBuffer(c.GL_ARRAY_BUFFER, st.face_vbo);
    c.glBufferSubData(c.GL_ARRAY_BUFFER, @intCast(lo * 12), @intCast(buf.len * 12), buf.ptr);
    return mt.?.lids;
}

const Motion = struct {
    arena: std.heap.ArenaAllocator,
    mo: ach.vmd.Motion,
    /// 骨ごとの VMD の骨の番号(-1 なら VMD に無い)
    track: []i32,
    rot: []Mat,
    pos: [][3]f32,
    /// 表情(モデルにある頂点モーフ)と、触る頂点の範囲。lids: まぶたの動きが入っている(自前のまばたき・ふだんの顔は止める)
    face: []const Face = &.{},
    face_lo: usize = 0,
    face_hi: usize = 0,
    lids: bool = false,
    t0: f32,
    /// 歩きのモーション: この骨にモーションの値を使うか(首・頭は視線のため、自前のまま)
    use: []bool = &.{},
    /// 繰り返す(ダンスは曲が終わったら止める)
    loop: bool = true,
    /// 曲を鳴らしているプレイヤー
    audio_pid: c_int = 0,
    audio_fd: c_int = -1,
    /// 時計を曲に合わせたか
    synced: bool = false,
    /// ダンス: 真ん中へ歩いている間(まだ踊らない)と、そのあと鳴らす曲
    wait: bool = false,
    audio: ?[:0]const u8 = null,
    /// 踊り始めた時刻(実時間)。ダンスはこれで進める(描かない間も曲は進むので、コマを数えるとずれる)
    start_ms: u64 = 0,
    /// IK のオン・オフの切り替え(フレームの順。骨はモデルの番号)。空ならいつもオン
    ik: []const IkKey = &.{},
    /// いま rot・pos に入っているフレーム
    frame: f32 = 0,
    /// ダンスのカメラ(無ければ空)と、それを合わせたモデルの身長(cm)
    cam: []const vmdcam.Key = &.{},
    cam_cm: f32 = MIKU_CM,
    /// PV キットの重ねる動画(pv.zig。無ければ空)
    pv: []const u8 = "",
    /// 体の VMD
    path: []const u8 = "",
};

/// ダンス: フォルダの中のモーション(VMD。カメラだけのものは除いて、いちばん大きいもの)と曲(wav・flac・ogg・mp3 など)を
/// いっしょに流す(繰り返さない。曲が無ければモーションだけ)。読めなかったらエラーの文
pub fn dance(app: *App, dir: []const u8) ?[]const u8 {
    var vb: [1024]u8 = undefined;
    var ab: [1024]u8 = undefined;
    const files = danceFiles(dir, &vb, &ab) orelse return "フォルダに VMD(モーション)がありません";
    if (play(app, files.vmd, dir)) |e| return e;
    const mt = &(st.motion orelse return null);
    mt.loop = false;
    mt.wait = true; // 真ん中へ歩いてから(behave)
    if (files.audio) |au| mt.audio = mt.arena.allocator().dupeZ(u8, au) catch null;
    var cb: [1024]u8 = undefined;
    if (cameraVmd(dir, &cb)) |cp| {
        const a = mt.arena.allocator();
        if (std.fs.cwd().readFileAlloc(a, cp, 64 << 20)) |data| mt.cam = vmdcam.parse(a, data) catch &.{} else |_| {}
        mt.cam_cm = vmdcam.heightOf(std.fs.path.basename(cp)) orelse MIKU_CM;
        log.info("ダンスのカメラ: {s}(キー {d}・背丈 {d:.0}cm / {d:.0}cm)", .{ std.fs.path.basename(cp), mt.cam.len, bodyCm(), mt.cam_cm });
    }
    var ob: [1024]u8 = undefined;
    if (std.fmt.bufPrint(&ob, "{s}/{s}", .{ dir, pv.FILE })) |p| {
        if (std.fs.cwd().access(p, .{})) |_| mt.pv = mt.arena.allocator().dupe(u8, p) catch "" else |_| {}
    } else |_| {}
    log.info("ダンス: {s}(曲: {s})", .{ std.fs.path.basename(dir), if (files.audio) |a| std.fs.path.basename(a) else "なし" });
    sync(app);
    return null;
}

/// 真ん中に着いたところで、曲を鳴らして踊り始める
fn startDance(mt: *Motion, t: f32, xmin: f32, xmax: f32, H: f32) void {
    mt.wait = false;
    mt.t0 = t;
    mt.start_ms = loop.nowMs();
    // 画面の端まで(体の幅の分は残す)しか動かさない
    st.dance_room = @max(0, @min(st.walk_x - xmin, xmax - st.walk_x) - H * 0.12);
    const au = mt.audio orelse return;
    // mpv は鳴らしている位置を書き出すので、踊りの時計を合わせられる(syncAudio)。無ければ pw-play(wav・flac・ogg)、ffplay
    const argv: []const ?[*:0]const u8 = if (sys.hasCommand("mpv"))
        // 設定は読まない(MPRIS のスクリプトで「再生中」にならないように)
        &.{ "mpv", "--no-config", "--no-video", "--msg-level=all=error,statusline=status", "--term-status-msg=${=time-pos}", au.ptr }
    else if (sys.hasCommand("pw-play") and !std.ascii.endsWithIgnoreCase(au, ".mp3") and !std.ascii.endsWithIgnoreCase(au, ".m4a"))
        &.{ "pw-play", au.ptr }
    else
        &.{ "ffplay", "-nodisp", "-autoexit", "-loglevel", "quiet", au.ptr };
    mt.audio_fd = sys.spawnReader(argv, &mt.audio_pid) orelse -1;
}

/// 踊りの時計を、曲が実際に鳴っている位置に合わせる(曲のプロセスを起こしてから音が出るまで 0.1 秒ほどかかる)。
/// mpv が書き続けるので、合わせたあとも読み捨てる(pipe がいっぱいになると曲が止まる)
fn syncAudio(mt: *Motion) void {
    if (mt.audio_fd < 0) return;
    var buf: [4096]u8 = undefined;
    const n = c.read(mt.audio_fd, &buf, buf.len);
    if (n <= 0 or mt.synced) return;
    var last: f32 = 0;
    var it = std.mem.tokenizeAny(u8, buf[0..@intCast(n)], " \r\n");
    while (it.next()) |w| last = std.fmt.parseFloat(f32, w) catch last;
    if (last <= 0) return; // まだ鳴っていない
    const at = loop.nowMs() -| @as(u64, @intFromFloat(last * 1000));
    log.info("曲に合わせて踊りの時計を {d} ms ずらしました", .{@as(i64, @intCast(at)) - @as(i64, @intCast(mt.start_ms))});
    mt.start_ms = at;
    mt.synced = true;
}

/// モーションを体に当てているか(筒をしまう間・ダンスで真ん中へ歩いている間は、まだ当てない)
fn motionLive() bool {
    return if (st.motion) |mt| !mt.wait else false;
}

pub const DanceFiles = struct { vmd: []const u8, audio: ?[]const u8 };

/// フォルダの中のダンスのモーションと曲(ランチャーの一覧もこれで探す)。
/// ame-dance.conf の「motion <名前>」があればそれ。曲があるのに踊りがサブフォルダにだけあるときは、その中のいちばん大きいもの
pub fn danceFiles(dir: []const u8, vbuf: []u8, abuf: []u8) ?DanceFiles {
    var pb: [1024]u8 = undefined;
    const partner = if (partnerVmd(dir, &pb)) |p| std.fs.path.basename(p) else "";
    var d = std.fs.openDirAbsolute(dir, .{ .iterate = true }) catch return null;
    defer d.close();
    var alen: usize = 0;
    var it = d.iterate();
    while (it.next() catch null) |e| {
        if (alen > 0 or (e.kind != .file and e.kind != .sym_link)) continue;
        for ([_][]const u8{ ".wav", ".flac", ".ogg", ".mp3", ".m4a", ".opus" }) |ext| if (std.ascii.endsWithIgnoreCase(e.name, ext)) {
            alen = (std.fmt.bufPrint(abuf, "{s}/{s}", .{ dir, e.name }) catch break).len;
            break;
        };
    }
    const audio: ?[]const u8 = if (alen > 0) abuf[0..alen] else null;
    if (danceConf(dir, "motion", vbuf)) |v| if ((vmdCounts(std.fs.cwd(), v) orelse .{ 0, 0 })[0] > 0) return .{ .vmd = v, .audio = audio };
    var best: u64 = 0;
    var vlen = biggestVmd(dir, partner, &best, vbuf);
    if (vlen == 0 and audio != null) {
        it = d.iterate();
        while (it.next() catch null) |e| if (e.kind == .directory) {
            var sb: [1024]u8 = undefined;
            const n = biggestVmd(std.fmt.bufPrint(&sb, "{s}/{s}", .{ dir, e.name }) catch continue, "", &best, vbuf);
            if (n > 0) vlen = n;
        };
    }
    return if (vlen > 0) .{ .vmd = vbuf[0..vlen], .audio = audio } else null;
}

/// フォルダの中の、骨のキーがあって best より大きい VMD(同じ大きさなら名前の短い方)を buf に。長さを返す(無ければ 0)
fn biggestVmd(dir: []const u8, skip: []const u8, best: *u64, buf: []u8) usize {
    var d = std.fs.openDirAbsolute(dir, .{ .iterate = true }) catch return 0;
    defer d.close();
    var len: usize = 0;
    var it = d.iterate();
    while (it.next() catch null) |e| {
        if (e.kind != .file and e.kind != .sym_link) continue;
        if (!std.ascii.endsWithIgnoreCase(e.name, ".vmd") or std.mem.eql(u8, e.name, skip)) continue; // skip: 2 人で踊るときの相手のモーション
        if ((vmdCounts(d, e.name) orelse continue)[0] == 0) continue;
        const size = (d.statFile(e.name) catch continue).size;
        if (size < best.* or (size == best.* and (len == 0 or dir.len + 1 + e.name.len >= len))) continue;
        len = (std.fmt.bufPrint(buf, "{s}/{s}", .{ dir, e.name }) catch continue).len;
        best.* = size;
    }
    return len;
}

/// ame-dance.conf の「<key> <ファイルの名前>」の道
fn danceConf(dir: []const u8, key: []const u8, buf: []u8) ?[]const u8 {
    var cb: [1024]u8 = undefined;
    const cp = std.fmt.bufPrint(&cb, "{s}/ame-dance.conf", .{dir}) catch return null;
    var tb: [512]u8 = undefined;
    const text = std.fs.cwd().readFile(cp, &tb) catch return null;
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |ln| {
        const l = std.mem.trim(u8, ln, " \t");
        if (l.len <= key.len or !std.mem.startsWith(u8, l, key) or l[key.len] != ' ') continue;
        const name = std.mem.trim(u8, l[key.len..], " \t");
        if (name.len == 0 or std.mem.indexOfScalar(u8, name, '/') != null) return null; // フォルダの外は見ない
        return std.fmt.bufPrint(buf, "{s}/{s}", .{ dir, name }) catch null;
    }
    return null;
}

/// 体のモーションか(表情・目線のファイルは、体のもの than より骨のキーがずっと少ない)
pub fn isBody(path: []const u8, than: []const u8) bool {
    const n = vmdCounts(std.fs.cwd(), path) orelse return false;
    return n[0] > (vmdCounts(std.fs.cwd(), than) orelse return true)[0] / 10;
}

/// VMD の骨と表情のキーの数(読めなければ null)
fn vmdCounts(d: std.fs.Dir, name: []const u8) ?[2]u32 {
    const f = d.openFile(name, .{}) catch return null;
    defer f.close();
    var head: [54]u8 = undefined;
    if ((f.readAll(&head) catch return null) < head.len or !std.mem.startsWith(u8, &head, "Vocaloid Motion Data")) return null;
    const nb = std.mem.readInt(u32, head[50..54], .little);
    var n: [4]u8 = undefined;
    const got = f.preadAll(&n, 54 + @as(u64, nb) * 111) catch return null;
    return .{ nb, if (got == 4) std.mem.readInt(u32, &n, .little) else 0 };
}

/// いまのダンスに重ねる動画と、踊り始めてからの秒(真ん中へ歩いている間は null)
pub fn pvNow() ?struct { path: []const u8, sec: ?f64 } {
    const mt = st_main.motion orelse return null;
    if (mt.loop or mt.pv.len == 0) return null;
    return .{ .path = mt.pv, .sec = if (mt.start_ms == 0) null else @as(f64, @floatFromInt(loop.nowMs() -| mt.start_ms)) / 1000 };
}

pub fn dancing() bool {
    return if (st.motion) |mt| !mt.loop else false;
}

// ---------------------------------------------------------------------------
// 2 人で踊る: ダンスのフォルダの ame-dance.conf に「partner <相手の VMD>」があれば、踊る前に相手のキャラクターを選ぶ。
// 相手は st_partner に読み、本人の右に並べて、本人と同じ時刻のフレームを流す(本人が踊り終えたら帰る)
// ---------------------------------------------------------------------------

/// 2 人で踊るとき、画面の左右の端からどれだけ内側に立つか(背丈に対する割合。重ならないように端と端へ)
const DUET_EDGE: f32 = 0.3;
var duet_vmd: [1024]u8 = undefined;
var duet_vmd_len: usize = 0;

/// 2 人で踊るダンスなら、相手のモーションの道
pub fn partnerVmd(dir: []const u8, buf: []u8) ?[]const u8 {
    return danceConf(dir, "partner", buf);
}

/// 相手(model。null なら 1 人)と踊る
pub fn duet(app: *App, model: ?[]const u8, dir: []const u8) ?[]const u8 {
    if (motion(app, dir)) |e| return e;
    const mp = model orelse return null;
    duet_vmd_len = (partnerVmd(dir, &duet_vmd) orelse return null).len;
    const n = @min(mp.len, st_partner.model_ovr.len);
    @memcpy(st_partner.model_ovr[0..n], mp[0..n]);
    st_partner.model_ovr_len = n;
    return null;
}

/// 踊る所: ふだんは真ん中、2 人なら本人は左端(相手は右端)
fn danceX(xmin: f32, xmax: f32, H: f32) f32 {
    return if (st == &st_main and st_partner.model_ovr_len > 0) @min(xmin + H * DUET_EDGE, (xmin + xmax) / 2) else (xmin + xmax) / 2;
}

fn endPartner(app: *App) void {
    if (st_partner.model_ovr_len == 0 and st_partner.state.load(.acquire) == .none) return;
    const keep = st;
    st = &st_partner;
    defer st = keep;
    unload(app);
}

/// 本人を描いたあとに、相手を同じカメラで(本人が踊っている間だけ)
fn drawPartner(app: *App, out: *Output, pw: c_int, ph: c_int, cam: Cam, xmin: f32, xmax: f32, H: f32) void {
    const mm = st_main.motion orelse return endPartner(app);
    if (mm.loop or st_partner.model_ovr_len == 0) return endPartner(app);
    st = &st_partner;
    defer st = &st_main;
    if (!ensureReady(app)) return; // 読み終わるまでは本人だけ
    const dt = tick();
    if (st.motion == null) {
        var err: []const u8 = "";
        st.motion = buildMotion(&st.loaded.?.model, duet_vmd[0..duet_vmd_len], std.fs.path.dirname(duet_vmd[0..duet_vmd_len]), mm.path, &err) orelse {
            log.warn("相手のモーションを使えません: {s}", .{err});
            st.model_ovr_len = 0; // 次のコマで帰る
            return;
        };
    }
    // 本人と同じフレーム(本人が真ん中へ歩いている間は最初の形で待つ)。繰り返しにしておけば、自分では止まらない
    st.motion.?.t0 = st.time - (if (mm.wait) 0 else @as(f32, @floatFromInt(loop.nowMs() -| mm.start_ms)) / 1000);
    st.walk_x = @max(xmax - H * DUET_EDGE, (xmin + xmax) / 2);
    st.walk_z = 0;
    st.walk_y = if (on_stage) scene.groundY(st.walk_x, st.walk_z) else 0;
    behave(dt, st.time, st.hi[1] - st.lo[1], xmin, xmax, null, false, null);
    render(app, out, pw, ph, cam, mul(translate(st.walk_x, st.walk_y, st.walk_z), rot(0, st.facing, 0)), 1);
}

fn decodeSjis(a: std.mem.Allocator, s: []const u8) anyerror![]u8 {
    return @import("../platform/sjis.zig").toUtf8(a, s);
}

/// VMD を読み、このモデルの骨に結び付ける。読めなければ null と err にエラーの文
/// dir: ダンスのフォルダ(表情などの別の VMD を重ねる)。other: 2 人で踊るときのもう 1 人の VMD
fn buildMotion(m: *const pmx.Model, p: []const u8, dir: ?[]const u8, other: []const u8, err: *[]const u8) ?Motion {
    var arena = std.heap.ArenaAllocator.init(ca);
    const a = arena.allocator();
    const fail = struct {
        fn f(ar: *std.heap.ArenaAllocator, e: *[]const u8, msg: []const u8) ?Motion {
            ar.deinit();
            e.* = msg;
            return null;
        }
    }.f;
    const data = std.fs.cwd().readFileAlloc(a, p, 64 << 20) catch return fail(&arena, err, "VMD を開けません");
    var mo = ach.vmd.parse(a, data, decodeSjis) catch {
        // パスワード付きの zip を、パスワードを聞かない道具で展開すると、中身が 0 ばかりのファイルになる
        return fail(&arena, err, if (std.mem.allEqual(u8, data, 0)) "中身が空(0 ばかり)です。パスワード付きの zip を、パスワード無しで展開していませんか" else "VMD として読めません");
    };
    if (dir) |d| addParts(a, m, &mo, d, p, other) catch |e| log.warn("表情などの VMD を重ねられません: {s}", .{@errorName(e)});
    const nb = m.bone_list.len;
    const track = a.alloc(i32, nb) catch return fail(&arena, err, "メモリが足りません");
    var hit: usize = 0;
    for (m.bone_list, track) |b, *tk| {
        tk.* = -1;
        for (mo.bones, 0..) |trk, j| if (std.mem.eql(u8, trk.name, b.name)) {
            tk.* = @intCast(j);
            hit += 1;
            break;
        };
    }
    if (hit == 0) return fail(&arena, err, "このモデルの骨に合うキーがありません(別のモデル用の VMD かもしれません)");
    var iks = std.ArrayListUnmanaged(IkKey){};
    for (vmdik.parse(a, data) catch return fail(&arena, err, "メモリが足りません")) |k| {
        const name = decodeSjis(a, k.name) catch continue;
        const bi = m.findBone(name) orelse continue;
        iks.append(a, .{ .frame = k.frame, .bone = bi, .on = k.on }) catch return fail(&arena, err, "メモリが足りません");
    }
    // 指定が無くても、足の骨にだけキーがあって IK の骨に無いなら、骨の回転で動かすモーション(つま先ＩＫ は足ＩＫ の子)
    if (iks.items.len == 0) for (m.bone_list, 0..) |b, i| {
        const ik = b.ik orelse continue;
        if (ik.links.len < 2 or track[i] >= 0 or ik.links[0].bone < 0 or ik.links[0].bone >= nb or track[@intCast(ik.links[0].bone)] < 0) continue;
        for (m.bone_list, 0..) |cb, j| if (j == i or (cb.ik != null and cb.parent == @as(i32, @intCast(i))))
            iks.append(a, .{ .frame = 0, .bone = j, .on = false }) catch return fail(&arena, err, "メモリが足りません");
    };
    var face = std.ArrayListUnmanaged(Face){};
    var lo: usize = m.pos.len;
    var hi: usize = 0;
    var lids = false;
    for (mo.morphs) |t| if (moves(t.keys)) if (vertexMorph(m, t.name)) |vm| {
        // 別名の先も VMD が動かしているなら、二重にしない
        if (!std.mem.eql(u8, vm.name, t.name)) if (mo.morph(vm.name)) |o| if (moves(o.keys)) continue;
        face.append(a, .{ .keys = t.keys, .offsets = vm.offsets }) catch return fail(&arena, err, "メモリが足りません");
        for (vm.offsets) |o| {
            lo = @min(lo, o.index);
            hi = @max(hi, o.index + 1);
        }
        for ([_][]const u8{ "まばたき", "笑い", "blink", "Blink" }) |n| lids = lids or std.mem.eql(u8, t.name, n);
    };
    const rots = a.alloc(Mat, nb) catch return fail(&arena, err, "メモリが足りません");
    const poss = a.alloc([3]f32, nb) catch return fail(&arena, err, "メモリが足りません");
    log.info("モーション: {s}(骨 {d}/{d}・表情 {d}/{d}・{d} フレーム)", .{ std.fs.path.basename(p), hit, mo.bones.len, face.items.len, mo.morphs.len, mo.last });
    return .{
        .arena = arena,
        .mo = mo,
        .track = track,
        .rot = rots,
        .pos = poss,
        .ik = iks.items,
        .face = face.items,
        .face_lo = @min(lo, hi),
        .face_hi = hi,
        .lids = lids,
        .path = a.dupe(u8, p) catch "",
        .t0 = 0,
    };
}

/// VMD を読み込んで流し始める(繰り返す)。null で止める。読めなかったらエラーの文
pub fn motion(app: *App, path: ?[]const u8) ?[]const u8 {
    st.app = app;
    stopMotion();
    endPartner(app); // 次に踊るのが 1 人のダンスでも、前の相手は帰る
    const p = path orelse {
        sync(app);
        return null;
    };
    // フォルダならダンス(モーションと曲)
    if (std.fs.openDirAbsolute(p, .{})) |dir| {
        var dd = dir;
        dd.close();
        return dance(app, p);
    } else |_| {}
    return play(app, p, null);
}

fn play(app: *App, p: []const u8, dir: ?[]const u8) ?[]const u8 {
    var pb: [1024]u8 = undefined;
    const l = st.loaded orelse return "キャラクターが読み込まれていません";
    var err: []const u8 = "";
    const other = if (dir) |d| partnerVmd(d, &pb) orelse "" else "";
    st.motion = buildMotion(&l.model, p, dir, other, &err) orelse return err;
    st.eyes = 0;
    st.motion.?.t0 = st.time;
    st.motion.?.wait = drum.visible(); // 筒とソファをしまってから(behave)
    st.walking = false;
    st.stride = 0;
    st.gest = .none;
    st.peek_pending = false;
    st.piano = 0; // 踊る間はピアノを片付ける
    sync(app);
    return null;
}

fn stopMotion() void {
    if (st.motion) |*mt| {
        if (mt.audio_pid > 0) _ = c.kill(mt.audio_pid, c.SIGTERM); // SIGCHLD は無視しているので、子は自動で片付く
        if (mt.audio_fd >= 0) _ = c.close(mt.audio_fd);
        mt.arena.deinit();
    }
    st.motion = null;
}

pub fn motionOn() bool {
    return st.motion != null;
}

/// 時刻 t の骨の回転と位置を VMD から取り、IK を解く(pose の前に)
fn sampleMotion(m: *const pmx.Model, t: f32) void {
    const mt = &(st.motion orelse return);
    const last: f32 = @floatFromInt(@max(mt.mo.last, 1));
    syncAudio(mt);
    const el: f32 = if (!mt.loop and mt.start_ms != 0) @as(f32, @floatFromInt(loop.nowMs() -| mt.start_ms)) / 1000 else t - mt.t0;
    // ダンスは最後まで踊ったら止める(曲も)
    if (!mt.loop and el * 30 > last + 15) {
        stopMotion();
        if (st.app) |a| if (ensureTimer(a)) |tm| tm.arm(1, 0); // 片付けていたパネルを戻す(描画の外で sync)
        return;
    }
    const f = if (mt.loop) @mod(el * 30, last) else @min(el * 30, last);
    sampleKeys(mt, f, 1);
    solveIk(mt, m, t);
}

/// フレーム f の骨の回転と位置(位置は sc 倍: 歩きのモーションを脚の長さに合わせる)
fn sampleKeys(mt: *Motion, f: f32, sc: f32) void {
    mt.frame = f;
    for (mt.track, mt.rot, mt.pos) |tk, *r, *p| {
        if (tk < 0) {
            r.* = ident();
            p.* = .{ 0, 0, 0 };
            continue;
        }
        const s = ach.vmd.sampleBone(mt.mo.bones[@intCast(tk)].keys, f);
        r.* = ach.vmd.quatMat(s.rot);
        p.* = .{ s.pos[0] * sc, s.pos[1] * sc, s.pos[2] * sc };
    }
}

/// 歩いている間: 歩きのモーションの今のフレームを取り、足ＩＫ を解く(自前の歩きと混ぜるのは localRot・centerOff)
fn sampleGait(m: *const pmx.Model, t: f32) void {
    if (st.gait_w < 0.001) return;
    const g = &(st.gait orelse return);
    sampleKeys(g, @mod(st.gait_f, @as(f32, @floatFromInt(@max(g.mo.last, 1)))), st.gait_sc);
    solveIk(g, m, t);
}

const IkKey = struct { frame: u32, bone: usize, on: bool };

/// このフレームで、この骨の IK を解くか(足を骨の回転で動かすモーションはオフにしてある)
fn ikOn(mt: *const Motion, bone: usize) bool {
    var on = true;
    for (mt.ik) |k| {
        if (@as(f32, @floatFromInt(k.frame)) > mt.frame) break;
        if (k.bone == bone) on = k.on;
    }
    return on;
}

/// IK(足ＩＫ → つま先ＩＫ の順。骨の番号の順)。歩きのモーションは、使う骨(use)の IK だけ
fn solveIk(mt: *Motion, m: *const pmx.Model, t: f32) void {
    const nb = m.bone_list.len;
    for (m.bone_list, 0..) |b, i| {
        const ik = b.ik orelse continue;
        if (mt.use.len > 0 and !mt.use[i]) continue;
        if (!ikOn(mt, i)) continue;
        const n = ik.links.len;
        if (n == 0 or n > 8 or ik.target < 0 or ik.target >= nb) continue;
        // 鎖がつながっているもの(先端の親が links[0]、links[k] の親が links[k+1])だけ
        var ok = m.bone_list[@intCast(ik.target)].parent == ik.links[0].bone;
        for (ik.links, 0..) |lk, k| {
            if (lk.bone < 0 or lk.bone >= nb) ok = false;
            if (ok and k + 1 < n and m.bone_list[@intCast(lk.bone)].parent != ik.links[k + 1].bone) ok = false;
        }
        if (!ok) continue;
        @memset(st.done, false);
        const root = m.bone_list[@intCast(ik.links[n - 1].bone)];
        const base = if (root.parent >= 0 and root.parent < nb) boneGlobal(m, @intCast(root.parent), t) else ident();
        const gi = boneGlobal(m, i, t);
        var offs: [8][3]f32 = undefined;
        var rots: [8]Mat = undefined;
        var lims: [8]?[2][3]f32 = undefined;
        for (ik.links, 0..) |lk, k| {
            const bi: usize = @intCast(lk.bone);
            const bp = m.bone_list[bi].pos;
            const pp = m.bone_list[@intCast(m.bone_list[bi].parent)].pos;
            offs[k] = .{ bp[0] - pp[0] + mt.pos[bi][0], bp[1] - pp[1] + mt.pos[bi][1], bp[2] - pp[2] + mt.pos[bi][2] };
            rots[k] = mt.rot[bi];
            lims[k] = lk.limit;
        }
        const tp = m.bone_list[@intCast(ik.target)].pos;
        const l0 = m.bone_list[@intCast(ik.links[0].bone)].pos;
        ach.ik.solve(base, offs[0..n], .{ tp[0] - l0[0], tp[1] - l0[1], tp[2] - l0[2] }, rots[0..n], .{ gi[12], gi[13], gi[14] }, ik.loops, ik.angle, lims[0..n]);
        for (ik.links, 0..) |lk, k| mt.rot[@intCast(lk.bone)] = rots[k];
    }
    @memset(st.done, false);
    @memset(st.adone, false);
}

// ---------------------------------------------------------------------------
// 揺れ物: モデルの剛体のうち「物理」のものが付いた骨(髪・ベール・スカート・リボン)を、ばねと重力で揺らす。
// 「骨に追従」の剛体(胴・脚・腕・頭のカプセルと球)を当たり判定にして、そこから押し出す。
// 剛体どうしの拘束(ジョイント)までは解かない(shortcut: 揺れの形はばねで近づけるだけ。布が裏返る・からまる所が出たら、ジョイントを読む)
// ---------------------------------------------------------------------------

/// 休んだ姿勢で、太さの和のこの倍までなら「体のすぐそば」
const NEAR: f32 = 1.4;
/// 遊び: 休んだ姿勢よりこれだけ近づくまでは触れていないとみなす(呼吸だけで触れたり離れたりしないように)
const SLACK: f32 = 0.92;
/// 髪・ネクタイの先が真下へ垂れる割合。1 なら頭をどう傾けても元の形のまま真下へ
const HANG: f32 = 0.9;

/// 当たり判定の元(骨と、骨から見た剛体の置き方)。このコマのワールドの位置は st.colliders の同じ番号へ
const ColSrc = struct {
    bone: usize,
    local: Mat,
    half: f32,
};

/// 読み込んだとき 1 回: 揺らす骨と当たり判定を決める
fn setupPhys(m: *const pmx.Model) void {
    const nb = m.bone_list.len;
    st.phys_of = ca.alloc(i32, nb) catch return;
    @memset(st.phys_of, -1);
    var ph = std.ArrayListUnmanaged(sway.Bone){};
    var cols = std.ArrayListUnmanaged(sway.Collider){};
    var srcs = std.ArrayListUnmanaged(ColSrc){};
    for (m.rigids) |r| {
        if (r.bone < 0 or r.bone >= nb) continue;
        const bi: usize = @intCast(r.bone);
        if (!(std.math.isFinite(r.size[0]) and std.math.isFinite(r.pos[1]))) continue;
        if (r.mode == 0) {
            if (r.shape == 1) continue; // 箱の当たり判定は使わない(体の剛体はカプセルと球)
            const bp = m.bone_list[bi].pos;
            srcs.append(ca, .{
                .bone = bi,
                .local = mul(translate(r.pos[0] - bp[0], r.pos[1] - bp[1], r.pos[2] - bp[2]), rot(r.rot[0], r.rot[1], r.rot[2])),
                .half = if (r.shape == 2) r.size[1] / 2 else 0,
            }) catch return;
            cols.append(ca, .{ .group = r.group, .radius = r.size[0] }) catch return;
            continue;
        }
        if (st.phys_of[bi] >= 0) continue;
        const b = m.bone_list[bi];
        var tail: [3]f32 = b.tail_off;
        if (b.tail >= 0 and b.tail < nb) {
            const tp = m.bone_list[@intCast(b.tail)].pos;
            tail = .{ tp[0] - b.pos[0], tp[1] - b.pos[1], tp[2] - b.pos[2] };
        }
        if (@sqrt(dot(tail, tail)) < 1e-4) {
            // 先端が無い: 最初の子へ
            for (m.bone_list) |cb| if (cb.parent == @as(i32, @intCast(bi))) {
                tail = .{ cb.pos[0] - b.pos[0], cb.pos[1] - b.pos[1], cb.pos[2] - b.pos[2] };
                break;
            };
        }
        const len = @sqrt(dot(tail, tail));
        if (len < 1e-4) continue;
        const radius = if (r.shape == 1) @min(r.size[0], @min(r.size[1], r.size[2])) else r.size[0];
        st.phys_of[bi] = @intCast(ph.items.len);
        ph.append(ca, .{ .bone = bi, .rest = .{ tail[0] / len, tail[1] / len, tail[2] / len }, .len = len, .radius = @max(radius, 0.02), .mask = r.mask }) catch return;
    }
    st.phys = ph.toOwnedSlice(ca) catch &.{};
    st.colliders = cols.toOwnedSlice(ca) catch &.{};
    st.col_src = srcs.toOwnedSlice(ca) catch &.{};
    if (st.col_src.len != st.colliders.len) st.colliders.len = 0; // 片方だけ確保できなかったときは当たり判定なし
    for (st.phys) |*p| {
        var j = m.bone_list[p.bone].parent;
        var steps: usize = 0;
        while (j >= 0 and j < nb and steps < 64) : (steps += 1) {
            if (st.phys_of[@intCast(j)] >= 0) {
                p.parent = @intCast(st.phys_of[@intCast(j)]);
                break;
            }
            j = m.bone_list[@intCast(j)].parent;
        }
    }
    // 頭・胸から下がるもの(髪・ネクタイ)は、根元から離れるほど真下へ垂れる。腕の布と、脚に合わせて回すスカートは除く
    const trunk = st.bn.upper orelse st.bn.neck orelse st.bn.head;
    for (st.phys) |*p| {
        if (!under(m, p.bone, trunk) or under(m, p.bone, st.bn.arms[0]) or under(m, p.bone, st.bn.arms[1])) continue;
        var root = p;
        while (root.parent) |q| root = &st.phys[q];
        const far = dist3(m.bone_list[p.bone].pos, m.bone_list[root.bone].pos) / (st.hi[1] - st.lo[1]);
        p.hang = HANG * @min(1, far / 0.2);
    }
    // 近づいてよい距離: 太さの和と、休んだ姿勢での距離の小さい方(モデルの形のままなら押さない)。胴は見た目より細いことが多いので、すぐそばの布は休んだ姿勢の距離を保つ
    st.col_gap = ca.alloc(sway.Gap, st.phys.len * st.colliders.len) catch return;
    for (st.phys, 0..) |p, pi| for (st.colliders, st.col_src, 0..) |col, src, ci| {
        const gap = &st.col_gap[pi * st.colliders.len + ci];
        gap.* = .{ 0, 0 };
        if ((p.mask >> @intCast(col.group & 15)) & 1 == 0) continue;
        // 胸から下がる布(ネクタイ・マフラー)に腕は当てない(腕を組むと、胴との間に挟まれて行き場が無くなり、左右に暴れる)
        if (under(m, p.bone, st.bn.upper) and !under(m, p.bone, st.bn.neck) and (under(m, src.bone, st.bn.arms[0]) or under(m, src.bone, st.bn.arms[1]))) continue;
        const torso = st.bn.upper == src.bone or st.bn.upper2 == src.bone or st.bn.lower == src.bone;
        const bp = m.bone_list[src.bone].pos;
        const s = mul(translate(bp[0], bp[1], bp[2]), src.local);
        const a = xform(s, .{ 0, -src.half, 0 });
        const b = xform(s, .{ 0, src.half, 0 });
        const h = m.bone_list[p.bone].pos;
        for (gap, sway.COL_AT) |*g, u| {
            const q = [3]f32{ h[0] + p.rest[0] * p.len * u, h[1] + p.rest[1] * p.len * u, h[2] + p.rest[2] * p.len * u };
            const own = dist3(q, nearOn(q, a[0..3].*, b[0..3].*));
            const thick = col.radius + p.radius;
            g.* = if (own < thick * @as(f32, if (torso) NEAR else 1)) own * SLACK else thick;
        }
    };
}

/// 骨 i が、骨 top かその子孫か
fn under(m: *const pmx.Model, i: usize, top: ?usize) bool {
    const want = top orelse return false;
    var j: i32 = @intCast(i);
    var steps: usize = 0;
    while (j >= 0 and j < m.bone_list.len and steps < 128) : (steps += 1) {
        if (j == want) return true;
        j = m.bone_list[@intCast(j)].parent;
    }
    return false;
}

fn freePhys() void {
    ca.free(st.phys_of);
    ca.free(st.phys);
    ca.free(st.colliders);
    ca.free(st.col_src);
    ca.free(st.col_gap);
    st.phys_of = &.{};
    st.phys = &.{};
    st.colliders = &.{};
    st.col_src = &.{};
    st.col_gap = &.{};
}

/// 揺らす骨の、このコマの回転(親から見た)。g: 親の変換に、この骨の根元への移動を掛けたもの
fn physRot(m: *const pmx.Model, i: usize, pi: usize, g: Mat, t: f32) Mat {
    const ph = &st.phys[pi];
    const W = mul(translate(st.walk_x, st.walk_y, st.walk_z), rot(0, st.facing, 0));
    const hw = xform(W, .{ g[12], g[13], g[14] });
    const head = [3]f32{ hw[0], hw[1], hw[2] };
    // 揺れ物を無しにしたときの向き(親の揺れは含めず、親が体に押されて曲がったぶんだけ足す)
    const up = if (ph.parent) |p| blendRot(ident(), st.phys[p].push, sway.PUSH_KEEP) else ident();
    if (st.col_t != t) updateColliders(m, t, W);
    const nc = st.colliders.len;
    const gaps = if (st.col_gap.len > 0) st.col_gap[pi * nc ..][0..nc] else st.col_gap;
    const ag = animGlobal(m, i, t);
    // 重力: 骨の傾き(向きの回転は除く)を、垂れる割合だけ戻す。ダンスのモーションが髪まで動かすときは、その形のまま
    const keyed = if (st.motion) |*mt| motionLive() and i < mt.track.len and mt.track[i] >= 0 else false;
    const sag = if (ph.hang > 0 and !keyed) scaleRot(rotFromTo(dir3(ag, .{ 0, 1, 0 }), .{ 0, 1, 0 }), ph.hang) else ident();
    const tip = ph.step(head, dir3(W, dir3(sag, dir3(ag, ph.rest))), up, t, st.colliders, gaps);
    // 揺れた向き → 親から見た回転(休んだ向きから、今の向きへ)
    const now_m = dir3T(W, .{ tip[0] - head[0], tip[1] - head[1], tip[2] - head[2] });
    return rotFromTo(ph.rest, norm(dir3T(g, now_m)));
}

/// このコマの当たり判定の位置(ワールド)
fn updateColliders(m: *const pmx.Model, t: f32, W: Mat) void {
    st.col_t = t;
    for (st.colliders, st.col_src) |*col, src| {
        const bp = m.bone_list[src.bone].pos;
        const s = mul(W, mul(skinMat(m, colBone(m, src.bone, t)), mul(translate(bp[0], bp[1], bp[2]), src.local)));
        const a = xform(s, .{ 0, -src.half, 0 });
        const b = xform(s, .{ 0, src.half, 0 });
        col.a = .{ a[0], a[1], a[2] };
        col.b = .{ b[0], b[1], b[2] };
    }
}

/// 当たり判定の骨の、このコマの変換を先に求めておく(返り値はその骨)
fn colBone(m: *const pmx.Model, bi: usize, t: f32) usize {
    _ = boneGlobal(m, bi, t);
    return bi;
}

/// 回転の付与(MMD の「回転付与」): 付与元の回転を重みのぶんだけ受け継ぐ。無ければ、この骨自身の回転
fn boneRot(m: *const pmx.Model, i: usize, t: f32) Mat {
    const b = m.bone_list[i];
    if (b.flags & 0x0100 != 0 and b.inherit >= 0 and b.inherit < m.bone_list.len and b.inherit != @as(i32, @intCast(i))) {
        const src = localRot(@intCast(b.inherit), t);
        return mul(scaleRot(src, b.inherit_w), localRot(i, t));
    }
    return localRot(i, t);
}

/// 揺れ物を無しにしたときの骨の変換(boneGlobal と同じ。揺らす骨も、しぐさの回転のまま)
fn animGlobal(m: *const pmx.Model, i: usize, t: f32) Mat {
    if (st.adone[i]) return st.aglobal[i];
    const b = m.bone_list[i];
    const off = centerOff(i, t);
    const parent: ?usize = if (b.parent >= 0 and @as(usize, @intCast(b.parent)) < m.bone_list.len and @as(usize, @intCast(b.parent)) != i) @intCast(b.parent) else null;
    st.adone[i] = true;
    st.aglobal[i] = ident();
    const g = if (parent) |p| blk: {
        const pb = m.bone_list[p].pos;
        break :blk mul(animGlobal(m, p, t), translate(b.pos[0] - pb[0] + off[0], b.pos[1] - pb[1] + off[1], b.pos[2] - pb[2] + off[2]));
    } else translate(b.pos[0] + off[0], b.pos[1] + off[1], b.pos[2] + off[2]);
    st.aglobal[i] = mul(g, boneRot(m, i, t));
    return st.aglobal[i];
}

/// センターの骨を動かす量: 歩くと一歩ごとに上下し、体重を乗せる足の上へ腰が動く。立っていると呼吸。しぐさで浮く
fn centerOff(i: usize, t: f32) [3]f32 {
    if (motionLive()) if (st.motion) |*mt| {
        if (i >= mt.pos.len) return .{ 0, 0, 0 };
        const p = mt.pos[i];
        if (mt.loop) return p;
        // 画面の外へ出ないように、横は真ん中から画面の端まで・前後は控えめに。カメラが追う間は元の動きのまま
        const Hm = st.hi[1] - st.lo[1];
        const x = std.math.clamp(p[0], -st.dance_room, st.dance_room);
        const z = std.math.clamp(p[2], -Hm * 0.25, Hm * 0.25);
        return .{ x + (p[0] - x) * shot.w, p[1], z + (p[2] - z) * shot.w };
    };
    const own = procOff(i, t);
    if (gaitUses(i)) |g| {
        const w = st.gait_w;
        const p = g.pos[i];
        return .{ own[0] * (1 - w) + p[0] * w, own[1] * (1 - w) + p[1] * w, own[2] * (1 - w) + p[2] * w };
    }
    return own;
}

fn procOff(i: usize, t: f32) [3]f32 {
    if (st.bn.center != i) return .{ 0, 0, 0 };
    const H = st.hi[1] - st.lo[1];
    return .{ st.pose.hip[0] * H, st.pose.hip[1] * H + @sin(t * std.math.tau / 4.2) * 0.03 * (1 - st.stride), st.pose.hip[2] * H };
}

fn boneGlobal(m: *const pmx.Model, i: usize, t: f32) Mat {
    if (st.done[i]) return st.global[i];
    const b = m.bone_list[i];
    const off = centerOff(i, t);
    const parent: ?usize = if (b.parent >= 0 and @as(usize, @intCast(b.parent)) < m.bone_list.len and @as(usize, @intCast(b.parent)) != i) @intCast(b.parent) else null;
    // 親を先に(順番が逆でも、輪になっていても止まるように、先に印を付ける)
    st.done[i] = true;
    st.global[i] = ident();
    const g = if (parent) |p| blk: {
        const pb = m.bone_list[p].pos;
        break :blk mul(boneGlobal(m, p, t), translate(b.pos[0] - pb[0] + off[0], b.pos[1] - pb[1] + off[1], b.pos[2] - pb[2] + off[2]));
    } else translate(b.pos[0] + off[0], b.pos[1] + off[1], b.pos[2] + off[2]);
    const on = if (st.app) |app| app.cfg.char_sway else false; // 揺れ物は設定でオンにしたときだけ
    st.global[i] = mul(g, if (on and i < st.phys_of.len and st.phys_of[i] >= 0) physRot(m, i, @intCast(st.phys_of[i]), g, t) else boneRot(m, i, t));
    return st.global[i];
}

/// 腕が体や服に埋まらないように出しておく量(ラジアン)。毎コマ決め直すと、埋まり具合の境目で腕が震えるので、
/// 覚えておいて少しずつ変える。戻すのは離れてしばらくしてから。戻してまた埋まったら、次に戻すまでを延ばす
/// (戻す・出すを繰り返さないように。しぐさが変わったら初めから)
const ArmFix = struct {
    v: f32 = 0,
    speed: f32 = 0,
    /// 出す向き(0 = 横, 1 = 前, -1 = 後ろ)。出している間は変えない
    dir: f32 = 0,
    gest: Gesture = .none,
    /// 埋まっていない秒数と、戻し始めるまでの秒数
    clear: f32 = 0,
    wait: f32 = ARM_WAIT,
};
const ARM_WAIT: f32 = 0.4;
const ARM_OUT: f32 = 0.05;
const ARM_IN: f32 = 0.01;

/// 腕が体や服に埋まっていたら、埋まった向きの逆へ腕を出す(前に埋まれば前へ、横なら外へ開く)。
/// 体の太さは休んだ姿勢で測った楕円なので、点を胴・腰の骨の動きで休んだ姿勢へ戻してから比べる
fn resolveArms(m: *const pmx.Model, t: f32) void {
    if (!st.prof_ok) return;
    const b = st.bn;
    const frames = [_]?usize{ b.lower, b.upper, b.upper2 };
    // 骨ごとの受け持ちの高さ: 腰 〜 上半身 〜 上半身2 〜 首
    const H = st.hi[1] - st.lo[1];
    const top = (if (b.neck) |n| m.bone_list[n].pos[1] else st.hi[1]) - H * 0.05; // 鎖骨より上(あご・胸元に手を添える所)は見ない
    var cut: [4]f32 = .{ st.lo[1], 0, 0, top };
    for (frames[1..], 1..) |fr, k| cut[k] = if (fr) |i| m.bone_list[i].pos[1] else cut[k - 1];
    for (&st.arm_fix, 0..) |*f, k| if (f.dir == 0) {
        st.pose.arm[k][2] -= f.v;
    } else {
        st.pose.arm[k][0] += f.dir * f.v;
    };
    @memset(st.done, false);
    @memset(st.adone, false);
    for (frames) |fr| if (fr) |i| {
        _ = boneGlobal(m, i, t);
    };
    for (&st.arm_fix, 0..) |*f, k| {
        const sh = b.arms[k] orelse continue;
        const el = b.elbows[k] orelse continue;
        const wr = b.wrists[k] orelse continue;
        const ps = bonePos(sh).?;
        _ = boneGlobal(m, wr, t);
        const pe = bonePos(el).?;
        const pw = bonePos(wr).?;
        var pts: [5][3]f32 = undefined;
        for (&pts, [_]f32{ 0.5, 1, 1.5, 2, 2.45 }) |*q, u| q.* = if (u <= 1) lerp3(ps, pe, u) else lerp3(pe, pw, u - 1);
        // 一番深く埋まった点(外にいれば負)と、その向き
        var worst: f32 = -1;
        var dir: f32 = 0;
        // 浮くしぐさは前腕を胸の上に置く形。楕円の近似では「触れている」と「埋まっている」を分けられないので見ない
        if (st.gest != .float) for (pts) |q| for (frames, 0..) |fr, fi| {
            const bi = fr orelse continue;
            const r = invRigid(skinMat(m, bi), q);
            if (r[1] < cut[fi] or r[1] >= cut[fi + 1]) continue;
            const ring = st.prof[@intFromFloat(std.math.clamp((r[1] - st.lo[1]) / H * PROF_N, 0, PROF_N - 1))];
            if (ring.rx <= 0 or ring.rz <= 0) continue;
            const margin = H * 0.018; // 腕の太さのぶん(点は骨の芯なので)
            const dx = (r[0] - ring.cx) / (ring.rx + margin);
            const dz = (r[2] - ring.cz) / (ring.rz + margin);
            if (dz > @abs(dx)) continue; // 背中側は見ない(後ろで手を組むと背中のリボンに触れるのは自然)。体の横に垂れた腕は肩ごと少し後ろにあるので、横は見る
            const pen = 1 - @sqrt(dx * dx + dz * dz);
            if (pen > worst) {
                worst = pen;
                // はっきり横なら外へ開き、それ以外は前へ出す(体の前で手を重ねる形を、外へ開いて崩さないように。MMD の前は −Z)
                dir = if (@abs(dx) > 1.5 * @abs(dz)) 0 else if (dz < 0) 1 else -1;
            }
        };
        // しぐさが変わって出す向きも変わったら、いったん戻してから出し直す
        const turn = f.gest != st.gest and f.dir != dir and worst > ARM_OUT and f.v >= 0.005;
        if (f.v < 0.005) f.dir = dir;
        if (!turn and f.gest != st.gest) {
            f.gest = st.gest;
            f.wait = ARM_WAIT;
        }
        if (worst > ARM_OUT) {
            if (f.clear > f.wait and f.v > 0) f.wait *= 4;
            f.clear = 0;
        } else f.clear += st.last_dt;
        const want: f32 = if (turn) -1.2 else if (worst > ARM_OUT) @min(1.5, (worst - ARM_OUT) * 8) else if (worst < ARM_IN and f.clear > f.wait) -@min(0.5, (ARM_IN - worst) * 2) else 0;
        approach(&f.speed, want, 8, st.last_dt);
        f.v = std.math.clamp(f.v + f.speed * st.last_dt, 0, 0.45); // しぐさの形を崩しすぎないように
        if (f.v == 0 or f.v == 0.45) f.speed = 0;
    }
}

/// 裏の操作卓: 窓が出ている間はカーネルの数を 1 秒ごとに読んで流し(描くコマの中で読む。窓が無ければ読まない)、
/// 止まって何もしていない間は、ときどき自分で OS を見回る(/proc を読むコマンドを書いて、その中身を出す)
fn console(t: f32, r: std.Random) void {
    if (stage.wantsCommand(t) and !drumOk()) {
        const ps = sys.probes;
        var tries: usize = 0;
        while (tries < ps.len) : (tries += 1) {
            const p = ps[st.mon_i % ps.len];
            st.mon_i += 1;
            var buf: [2048]u8 = undefined;
            if (sys.probe(p, &buf)) |out| {
                stage.run(p.cmd, out, t);
                break;
            }
        }
    }
    if (st.gest == .none and !st.walking and (t > st.mon_at or (drumOk() and st == &st_main)) and !stage.active(t) and !motionOn() and sys.probes.len > 0) {
        // 筒のあるモデルは、立っている間ずっと作業を続ける(音楽が鳴ればピアノへ)
        const always = drumOk() and st == &st_main;
        if (always and pianoWanted()) return;
        stage.monitor("kernel", if (always) 600 else 14 + r.float(f32) * 8, t);
        st.mon_i = r.uintLessThan(usize, sys.probes.len);
        st.kern_t = 0;
        startGesture(.operate, t);
        st.mon_at = t + 35 + r.float(f32) * 40;
    } else if (stage.monitoring() and drum.visible() and pianoWanted()) stage.close(t);
}

/// カーネルの数を読み、前の値との差(1 秒あたり)をカーネルの窓へ。新しく動き出したプロセス・終わったプロセスも
fn kernelTick(t: f32) void {
    const dt = if (st.kern_t > 0) t - st.kern_t else 0;
    st.kern_t = t;
    const k = sys.kernel() orelse return;
    var b: [96]u8 = undefined;
    if (st.kern_was) |w| if (dt > 0) {
        const per = struct {
            fn f(a: u64, was: u64, s: f32) f32 {
                return @as(f32, @floatFromInt(a -| was)) / s;
            }
        }.f;
        stage.kern(.out, std.fmt.bufPrint(&b, "ctxt {d:.0}/s  irq {d:.0}/s  fork {d:.0}/s  run {d}", .{ per(k.ctxt, w.ctxt, dt), per(k.intr, w.intr, dt), per(k.forks, w.forks, dt), k.running }) catch "", t);
    };
    if (st.kern_was == null or @mod(t, 5) < 1) stage.kern(.info, std.fmt.bufPrint(&b, "load {d:.2} {d:.2} {d:.2}  mem {d:.1}/{d:.1} GiB", .{ k.load[0], k.load[1], k.load[2], @as(f32, @floatFromInt(k.mem_total_kb -| k.mem_avail_kb)) / 1048576.0, @as(f32, @floatFromInt(k.mem_total_kb)) / 1048576.0 }) catch "", t);
    st.kern_was = k;
    // プロセスの出入り(番号の並びを、前の並びと突き合わせる)
    var now: [512]u32 = undefined;
    const n = sys.pids(&now);
    if (st.pids_n > 0) {
        var i: usize = 0;
        var j: usize = 0;
        var gone: usize = 0;
        var shown: usize = 0;
        while (i < n or j < st.pids_n) {
            if (j >= st.pids_n or (i < n and now[i] < st.pids_was[j])) {
                var nb: [32]u8 = undefined;
                if (shown < 3) if (sys.procName(now[i], &nb)) |nm| {
                    stage.kern(.ok, std.fmt.bufPrint(&b, "+ exec  {s} [{d}]", .{ nm, now[i] }) catch "", t);
                    shown += 1;
                };
                i += 1;
            } else if (i >= n or st.pids_was[j] < now[i]) {
                gone += 1;
                j += 1;
            } else {
                i += 1;
                j += 1;
            }
        }
        if (gone > 0) stage.kern(.err, std.fmt.bufPrint(&b, "- exit  {d} 個", .{gone}) catch "", t);
    }
    @memcpy(st.pids_was[0..n], now[0..n]);
    st.pids_n = n;
}

// ---------------------------------------------------------------------------
// 筒(drum.zig)を指で操作する: 行き先から解く腕(肩・肘・手首・ひねり)と、指の形・目の向き。
// 骨ごとに上書きする回転(over)を決め、ふだんの姿勢と強さ w で混ぜる(localRot)
// ---------------------------------------------------------------------------

const Over = struct { r: Mat, w: f32 };

/// 筒を使えるか: 両腕と人差し指の骨があるモデルだけ(無ければ今までの窓とペン)
fn drumOk() bool {
    if (!st.ready or st.over.len == 0) return false;
    for (0..2) |k| {
        if (st.bn.arms[k] == null or st.bn.elbows[k] == null or st.bn.wrists[k] == null) return false;
        for (st.bn.fingers[k][1]) |f| if (f == null) return false;
    }
    return true;
}

/// いまの操作を、横の窓ではなく筒で見せるか(端末と、小さなファイルマネージャー)
fn drumStage() bool {
    return drumOk() and (stage.kind() == .terminal or stage.isMini());
}

/// 筒を出すか: 端末の窓が出るとき(OS の見回り・AI の作業)・ファイルの操作と、長いコマンドを走らせている間
fn drumWanted() bool {
    if (st != &st_main or motionOn() or !drumOk()) return false; // モーション(ダンスも)の間は、体を譲る
    if (st.desk != null) return st.mode == .task and st.task.active;
    return stage.active(st.time) and drumStage();
}

/// 体に対する筒の置き方(体の立つ所を原点にした、画面と同じ向きの座標): 指先がゆとりをもって届く半径・胸の高さ
fn drumPlace() drum.Place {
    const m = &st.loaded.?.model;
    const H = st.hi[1] - st.lo[1];
    const sh = m.bone_list[st.bn.arms[1].?].pos;
    const el = m.bone_list[st.bn.elbows[1].?].pos;
    const wr = m.bone_list[st.bn.wrists[1].?].pos;
    const reach_len = dist3(sh, el) + dist3(el, wr) + dist3(wr, fingerTip(m, 1));
    var mid = [3]f32{ 0, sh[1] - H * 0.085, 0 };
    if (sofaOk()) if (st.bn.center) |ci| { // もたれた体の胸の前へ
        const o = m.bone_list[ci].pos;
        const d = dir3(rot(SOFA_LEAN, 0, 0), .{ 0, mid[1] - o[1], -o[2] });
        mid = .{ 0, o[1] + d[1] + H * SOFA_HIP[0], o[2] + d[2] + H * SOFA_HIP[1] };
        mid[1] -= H * 0.03;
        const w = dir3(rot(0, st.facing, 0), mid);
        mid = .{ w[0], mid[1], w[2] };
    };
    const tilt = if (sofaOk()) SOFA_TILT * drum.settled() else 0;
    return .{ .mid = mid, .r = reach_len * 0.86, .floor = st.lo[1], .lean = mul(rot(0, st.facing, 0), mul(rot(tilt, 0, 0), rot(0, -st.facing, 0))) };
}

/// 休んだ姿勢の人差し指の先(先の骨の、同じ長さだけ向こう)
fn fingerTip(m: *const pmx.Model, k: usize) [3]f32 {
    const f = st.bn.fingers[k][1];
    const a = m.bone_list[f[1].?].pos;
    const b = m.bone_list[f[2].?].pos;
    return .{ b[0] * 2 - a[0], b[1] * 2 - a[1], b[2] * 2 - a[2] };
}

/// 手のひらの向き(休んだ姿勢。手首・人差し指・小指の付け根の面の、下を向く側)
fn palm(m: *const pmx.Model, k: usize) [3]f32 {
    const w = m.bone_list[st.bn.wrists[k].?].pos;
    const a = m.bone_list[st.bn.fingers[k][1][0].?].pos;
    const b = m.bone_list[(st.bn.fingers[k][4][0] orelse return .{ 0, -1, 0 })].pos;
    const n = norm(cross(.{ a[0] - w[0], a[1] - w[1], a[2] - w[2] }, .{ b[0] - w[0], b[1] - w[1], b[2] - w[2] }));
    return if (n[1] > 0) .{ -n[0], -n[1], -n[2] } else n;
}

fn setOver(i: ?usize, r: Mat, w: f32) void {
    if (i) |b| if (w > 0.001) {
        st.over[b] = .{ .r = r, .w = w };
    };
}

/// 指の曲げ(付け根・中・先)。指: 親・人差し・中・薬・小
fn curls(shape: lib.drum.Shape) [5][3]f32 {
    return switch (shape) {
        .relax => .{ .{ 0.1, 0.15, 0.15 }, .{ 0.22, 0.3, 0.2 }, .{ 0.3, 0.36, 0.24 }, .{ 0.36, 0.42, 0.28 }, .{ 0.4, 0.46, 0.3 } },
        .point => .{ .{ 0.3, 0.4, 0.4 }, .{ 0.04, 0.06, 0.04 }, .{ 1.0, 1.25, 0.7 }, .{ 1.15, 1.3, 0.75 }, .{ 1.2, 1.3, 0.75 } },
        .keys => .{ .{ 0.2, 0.2, 0.15 }, .{ 0.25, 0.35, 0.2 }, .{ 0.25, 0.38, 0.22 }, .{ 0.3, 0.38, 0.22 }, .{ 0.35, 0.4, 0.22 } },
        .pinch => .{ .{ 0.35, 0.3, 0.25 }, .{ 0.45, 0.4, 0.2 }, .{ 0.6, 0.6, 0.35 }, .{ 0.75, 0.75, 0.45 }, .{ 0.85, 0.8, 0.5 } },
        .flat, .palm => .{ .{ 0.05, 0.08, 0.05 }, .{ 0.05, 0.08, 0.05 }, .{ 0.08, 0.1, 0.06 }, .{ 0.12, 0.14, 0.08 }, .{ 0.16, 0.18, 0.1 } },
    };
}

/// 筒の 1 コマの姿勢。pose() の中で、ふだんの姿勢が決まった後に呼ぶ
/// 筒の中での攻撃: もたれたまま、右の手のひらを筒の上へ突き出す(時刻は gesturePose の .strike と同じ)
fn strikeHand(d: f32) lib.drum.Hand {
    const hit = ease((d - 0.45) / 0.25) * (1 - ease((d - 1.9) / 0.8));
    const wind = ease(d / 0.4) * (1 - ease((d - 1.9) / 0.8));
    return .{ .look = wind, .shoulder = hit, .reach = @max(wind * 0.55, hit), .goal = .{ -0.32 + 0.12 * hit, 0.5, -0.3 - 0.75 * hit }, .dir = .{ 0, 0.5, -0.85 }, .pitch = 0, .shape = .palm };
}

fn drumPose(m: *const pmx.Model, t: f32) void {
    if (st.over.len == 0) return;
    @memset(st.over, .{ .r = ident(), .w = 0 });
    if (!drum.visible() or !drumOk() or st != &st_main) return;
    const vis = drum.weight();
    const now: ?lib.drum.Hand = if (st.gest == .strike) strikeHand(t - st.gest_t) else drum.hand();
    const sofa = sofaOk();
    const H = st.hi[1] - st.lo[1];
    const pl = drumPlace();
    // 目: 頭より先に、触る所へ
    const ey = if (now) |n| n.look else 0;
    approach(&st.eye_dir[0], if (now) |n| -std.math.clamp(n.th, -0.5, 0.5) * 0.3 * ey else 0, 12, st.last_dt);
    approach(&st.eye_dir[1], if (now != null) -0.1 * ey else -0.2, 12, st.last_dt);
    setOver(st.bn.eyes, rot(st.eye_dir[1], st.eye_dir[0], 0), vis);
    for (0..2) |k| {
        const s: f32 = if (k == 0) 1 else -1; // 左手は +X
        const h: lib.drum.Hand = if (k == 1) now orelse .{} else .{};
        // 指: 小指から順に、少しずつ遅れて形が変わる
        const want = curls(h.shape);
        const n = palm(m, k);
        for (0..5) |fi| for (0..3) |j| {
            // 打つ間は、指が 1 本ずつ交互に下りる
            const key: f32 = if (h.shape == .keys and j == 0 and h.contact and h.drag < lib.drum.TYPED) 0.45 * @max(0, @sin(t * 15 + @as(f32, @floatFromInt(fi * 5 + k * 3)))) else 0;
            // 頬杖の手は軽く握る。ひざの上の人差し指は、はじくときと、ときどき小さく上下する
            const rest: f32 = if (!sofa) 0 else if (k == 0) 0.6 * @as(f32, if (fi > 0) 1 else 0.3) else if (fi == 1 and j == 0) -0.5 * h.flick - 0.18 * (1 - h.reach) * std.math.pow(f32, @max(0, @sin(t * 2.6) * @sin(t * 0.47)), 2) else 0;
            approach(&st.curl[k][fi][j], want[fi][j] + key + rest, 13 - @as(f32, @floatFromInt(4 - fi)) * 1.2, st.last_dt);
            const b = st.bn.fingers[k][fi][j] orelse continue;
            const p = m.bone_list[b].pos;
            const q = if (j < 2) (if (st.bn.fingers[k][fi][j + 1]) |nx| m.bone_list[nx].pos else continue) else blk: {
                const pv_ = m.bone_list[st.bn.fingers[k][fi][1] orelse continue].pos;
                break :blk [3]f32{ p[0] * 2 - pv_[0], p[1] * 2 - pv_[1], p[2] * 2 - pv_[2] };
            };
            const ax = cross(norm(.{ q[0] - p[0], q[1] - p[1], q[2] - p[2] }), n);
            if (dot(ax, ax) < 1e-6) continue;
            setOver(b, ach.rot.rotAxis(norm(ax), st.curl[k][fi][j]), vis);
        };
        const up: f32 = switch (h.shape) {
            .relax => 0,
            .point => -0.12,
            .pinch => 0.12,
            .flat => 0.4,
            .palm => 0.1,
            .keys => 0.12,
        };
        approach(&st.hand_up[k], up, 8, st.last_dt);
        approach(&st.hand_flat[k], if (h.shape == .flat) 1 else 0, 8, st.last_dt);
        if (sofa and k == 0) {
            cheekHand(m, t, H);
            overArm(k, vis);
            continue;
        }
        if (h.reach <= 0.001 and !sofa) continue;
        const w = if (sofa) vis else h.reach * vis;
        setOver(st.bn.shoulders[k], rot(0, s * 0.16 * h.shoulder, s * 0.05 * h.shoulder), vis);
        // 触る点(筒の内側の面)。体が筒の中で少し向きを変えていても、画面で見た θ の所へ
        const r = pl.r - h.off * H;
        const q0 = dir3(pl.lean, if (h.goal) |q| [3]f32{ pl.r * q[0], pl.r * q[1], pl.r * q[2] } else [3]f32{ r * @sin(h.th), 0, -r * @cos(h.th) });
        var goal = dir3T(rot(0, st.facing, 0), .{ pl.mid[0] + q0[0], pl.mid[1] + q0[1], pl.mid[2] + q0[2] });
        var out = dir3T(rot(0, st.facing, 0), dir3(pl.lean, norm(if (h.goal != null) h.dir else .{ @sin(h.th), 0, -@cos(h.th) })));
        if (sofa) { // 休む手は、組んだ脚の上のひざに。操作が始まると、そこから面へ伸びる
            @memset(st.done, false);
            @memset(st.adone, false);
            const kb = st.bn.knees[1].?;
            _ = boneGlobal(m, kb, t);
            const kp = bonePos(kb).?;
            const lp = bonePos(st.bn.legs[1]).?; // ひざを解くと、その親の付け根も決まっている
            const lap = [3]f32{ kp[0] + (lp[0] - kp[0]) * 0.22, kp[1] + (lp[1] - kp[1]) * 0.22 + H * 0.04, kp[2] + (lp[2] - kp[2]) * 0.22 };
            const lap_out = norm([3]f32{ 0.25, -0.12, -1 });
            for (0..3) |a| {
                goal[a] = lap[a] + (goal[a] - lap[a]) * h.reach;
                out[a] = lap_out[a] + (out[a] - lap_out[a]) * h.reach;
            }
            out = norm(out);
        }
        // 1 回解いて、指の曲がりで出た指先のずれを足し戻して、もう一度
        var g = goal;
        for (0..3) |it| {
            solveArm(m, t, k, g, norm(.{ out[0], out[1] + st.hand_up[k], out[2] }), palmDir(out, st.hand_flat[k]), .{ s * 0.55, -1, 0.25 });
            if (it == 2) break;
            @memset(st.done, false);
            @memset(st.adone, false);
            const b = st.bn.fingers[k][1][2].?;
            _ = boneGlobal(m, b, t);
            const tip3 = fingerTip(m, k);
            const bp = m.bone_list[b].pos;
            const q = xform(st.global[b], .{ tip3[0] - bp[0], tip3[1] - bp[1], tip3[2] - bp[2] });
            for (0..3) |a| g[a] += goal[a] - q[a];
        }
        overArm(k, w);
    }
}

fn overArm(k: usize, w: f32) void {
    for ([_]?usize{ st.bn.arms[k], st.bn.elbows[k], st.bn.wrists[k], st.bn.twists[k] }) |b| if (b) |i| {
        st.over[i].w = w;
    };
}

/// 手のひらの向き: 下へ。flat なら面へ(払うとき)
fn palmDir(out: [3]f32, flat: f32) [3]f32 {
    return norm(.{ out[0] * flat, -(1 - flat) - 0.001, out[2] * flat });
}

/// 頬杖: 左手の甲の側を頬に当てる。頭の骨についていくので、首をかしげても離れない
fn cheekHand(m: *const pmx.Model, t: f32, H: f32) void {
    const hb = st.bn.head orelse return;
    @memset(st.done, false);
    @memset(st.adone, false);
    const G = boneGlobal(m, hb, t);
    const w = xform(G, .{ H * 0.045, -H * 0.05, -H * 0.03 });
    const hd = norm(dir3(G, .{ -0.12, 1, 0.05 }));
    const l = dist3(fingerTip(m, 0), m.bone_list[st.bn.wrists[0].?].pos);
    solveArm(m, t, 0, .{ w[0] + hd[0] * l, w[1] + hd[1] * l, w[2] + hd[2] * l }, hd, norm(dir3(G, .{ -0.8, 0, -0.6 })), .{ -0.2, -1, -0.8 }); // ひじは前と内側の下へ(真下は肩と頬の線に重なって定まらず、外は腕の長いモデルで袖が顔にかかる)
}

/// 腕 1 本を解く(すべてモデルの座標): 指先を goal へ、手を hd の向きへ、手のひらを pd の向きへ、肘を pole の側へ
fn solveArm(m: *const pmx.Model, t: f32, k: usize, goal: [3]f32, hd: [3]f32, pd: [3]f32, pole: [3]f32) void {
    const ai = st.bn.arms[k].?;
    const ap = m.bone_list[ai].pos;
    const ep = m.bone_list[st.bn.elbows[k].?].pos;
    const wp = m.bone_list[st.bn.wrists[k].?].pos;
    const tp = fingerTip(m, k);
    const v1 = [3]f32{ ep[0] - ap[0], ep[1] - ap[1], ep[2] - ap[2] };
    const v2 = [3]f32{ wp[0] - ep[0], wp[1] - ep[1], wp[2] - ep[2] };
    const v3 = [3]f32{ tp[0] - wp[0], tp[1] - wp[1], tp[2] - wp[2] };
    @memset(st.done, false);
    @memset(st.adone, false);
    _ = boneGlobal(m, ai, t);
    const S = bonePos(ai).?;
    const par = m.bone_list[ai].parent;
    const Gp = if (par >= 0) st.global[@intCast(par)] else ident();
    const l3 = dist3(tp, wp);
    const W = [3]f32{ goal[0] - hd[0] * l3, goal[1] - hd[1] * l3, goal[2] - hd[2] * l3 };
    const E = lib.drum.elbow(S, W, dist3(ep, ap), dist3(wp, ep), pole);
    const Ra = ach.rot.rotFromTo(norm(v1), norm(dir3T(Gp, .{ E[0] - S[0], E[1] - S[1], E[2] - S[2] })));
    const Ga = mul(Gp, Ra);
    const Re = ach.rot.rotFromTo(norm(v2), norm(dir3T(Ga, .{ W[0] - E[0], W[1] - E[1], W[2] - E[2] })));
    const Ge = mul(Ga, Re);
    const hl = norm(dir3T(Ge, hd));
    const Rh = ach.rot.rotFromTo(norm(v3), hl);
    // 手のひらの向きを合わせる回転(手の向きを軸に)。その分は「手捩」に受け持たせる
    const pn = dir3(Rh, palm(m, k));
    const wn = dir3T(Ge, pd);
    const side = cross(hl, wn);
    const roll = std.math.atan2(dot(pn, side), dot(pn, wn) - dot(pn, hl) * dot(wn, hl));
    const Rw = mul(ach.rot.rotAxis(hl, -roll), Rh);
    setOver(ai, Ra, 1);
    setOver(st.bn.elbows[k], Re, 1);
    if (st.bn.twists[k]) |tw| {
        const Rt = ach.rot.rotAxis(norm(v2), -roll * 0.7);
        setOver(tw, Rt, 1);
        setOver(st.bn.wrists[k], mul(ach.rot.rotAxis(norm(v2), roll * 0.7), Rw), 1);
    } else setOver(st.bn.wrists[k], Rw, 1);
}

/// 今の姿勢の右手の指先(モデルの座標)
fn tipNow(m: *const pmx.Model, t: f32) ?[3]f32 {
    const wr = st.bn.wrists[1] orelse return null;
    @memset(st.done, false);
    @memset(st.adone, false);
    _ = boneGlobal(m, wr, t);
    return handTip();
}

/// ペン先を窓の書く所へ届かせる: 右腕(前へ・下へ)と肘の曲げを足す量を、毎コマ 1 歩だけ近づける
/// (前のコマで決めた行き先 st.pen_goal へ。急に跳ばず、手を伸ばしていくように見える)。行き先が無ければ元へ戻す
fn penReach(m: *const pmx.Model, t: f32) void {
    const o = &st.pen_off;
    const goal = if (st.gest == .operate) st.pen_goal else null;
    if (goal) |g| {
        const base = st.pose;
        const apply = struct {
            fn f(v: [3]f32) void {
                st.pose.arm[1][0] += v[0];
                st.pose.arm[1][2] += v[1];
                st.pose.elbow[1][0] += v[2];
            }
        }.f;
        apply(o.*);
        const p0 = tipNow(m, t) orelse return;
        // 足す量ごとの、指先の動き(少しずつ動かして測る)
        var J: [3][3]f32 = undefined;
        const h: f32 = 0.02;
        for (0..3) |k| {
            st.pose = base;
            var v = o.*;
            v[k] += h;
            apply(v);
            const p = tipNow(m, t) orelse return;
            for (0..3) |r| J[r][k] = (p[r] - p0[r]) / h;
        }
        const e = [3]f32{ g[0] - p0[0], g[1] - p0[1], g[2] - p0[2] };
        const d = reach.dls(J, e, 0.05 * (st.hi[1] - st.lo[1]));
        const rate = @min(1, st.last_dt * 9);
        for (0..3) |k| o[k] = std.math.clamp(o[k] + std.math.clamp(d[k], -0.5, 0.5) * rate, -1.0, 1.0);
        o[2] = @max(o[2], -0.6); // 肘は逆へ曲げない(元の曲げが 0.9 ほど)
        st.pose = base;
    } else for (o) |*v| approach(v, 0, 3, st.last_dt);
    st.pose.arm[1][0] += o[0];
    st.pose.arm[1][2] += o[1];
    st.pose.elbow[1][0] += o[2];
}

/// 今の姿勢の、休んだ姿勢からの変換(回転と移動だけ)
fn skinMat(m: *const pmx.Model, i: usize) Mat {
    const p = m.bone_list[i].pos;
    return mul(st.global[i], translate(-p[0], -p[1], -p[2]));
}

/// 回転と移動だけの変換の逆を点にかける
fn invRigid(s: Mat, p: [3]f32) [3]f32 {
    const q = [3]f32{ p[0] - s[12], p[1] - s[13], p[2] - s[14] };
    var r: [3]f32 = undefined;
    for (0..3) |col| r[col] = s[col * 4] * q[0] + s[col * 4 + 1] * q[1] + s[col * 4 + 2] * q[2];
    return r;
}

fn pose(m: *const pmx.Model, t: f32) void {
    if (motionLive()) sampleMotion(m, t) else {
        resolveArms(m, t);
        penReach(m, t);
        sampleGait(m, t);
        drumPose(m, t);
    }
    // 体が歩く・回るぶんは、揺れ物もおおかた一緒に運ぶ(全部を慣性にすると、向きを変えるたびに大きく振られる)
    const body = mul(translate(st.walk_x, st.walk_y, st.walk_z), rot(0, st.facing, 0));
    if (st.body_was) |was| for (st.phys) |*p| {
        const q = xform(body, invRigid(was, p.tip));
        p.tip = lerp3(p.tip, q[0..3].*, 0.85);
    };
    st.body_was = body;
    @memset(st.done, false);
    @memset(st.adone, false);
    for (m.bone_list, 0..) |b, i| {
        const sk = mul(boneGlobal(m, i, t), translate(-b.pos[0], -b.pos[1], -b.pos[2]));
        @memcpy(st.skin[i * 16 ..][0..16], &sk);
    }
    if (m.bone_list.len == 0) @memcpy(st.skin[0..16], &ident());
    c.glBindTexture(c.GL_TEXTURE_2D, st.bone_tex);
    c.glTexSubImage2D(c.GL_TEXTURE_2D, 0, 0, 0, BONE_TEX_W, st.bone_rows, c.GL_RGBA, c.GL_FLOAT, st.skin.ptr);
}

fn blinkWeight(t: f32) f32 {
    if (!st.has_blink) return 0;
    if (t < st.blink_at) return 0;
    const d = t - st.blink_at;
    if (d < 0.07) return d / 0.07;
    if (d < 0.19) return 1 - (d - 0.07) / 0.12;
    // 次のまばたき(2.5〜6 秒後。ときどき 2 回続ける)
    const r = st.rng.random();
    st.blink_at = t + if (r.float(f32) < 0.15) 0.25 else 2.5 + r.float(f32) * 3.5;
    return 0;
}

/// 気分: 夜や静かな時間は落ち着き(1 に近い)、昼は少し活発。入力が続いているときは少しだけ活発に
fn calmNow() f32 {
    var tt: c.time_t = c.time(null);
    var tm: c.struct_tm = undefined;
    const hour: i32 = if (c.localtime_r(&tt, &tm) != null) tm.tm_hour else 12;
    var v: f32 = if (hour >= 22 or hour < 6) 0.9 else if (hour >= 18) 0.65 else if (hour < 10) 0.55 else 0.3;
    if (st.act.active) v -= 0.1;
    return std.math.clamp(v, 0, 1);
}

/// AI(Claude Code など)が動いている間: 壁紙の上に立ったまま、横に端末を開いて打つ。ファイルの操作が来たら、そちらを終えてから戻る
fn aiStage(t: f32, now: u64) void {
    const ai = &st.ai;
    if (ai.done_ms != 0 and now -| ai.done_ms >= STAY_AFTER_MS) ai.done_ms = 0;
    if (ai.state == .idle and ai.done_ms == 0) {
        if (stage.kind() == .terminal and stage.active(t) and !stage.monitoring()) stage.close(t);
        return;
    }
    if (stage.busy(t) and stage.kind() != .terminal) return;
    var b: [64]u8 = undefined;
    const secs = (now -| ai.since_ms) / 1000;
    const note = switch (ai.state) {
        .idle => "返事が届きました",
        .ask => "確認を待っています",
        .think => std.fmt.bufPrint(&b, "作業中 {d}:{d:0>2}", .{ secs / 60, secs % 60 }) catch "",
    };
    stage.terminal(ai.name[0..ai.name_len], note, ai.state == .think, t);
    if (ai.state == .think and st.gest != .operate and st.gest != .strike and st.gest != .peek) {
        st.walking = false;
        startGesture(.operate, t);
    }
}

/// 1 コマ分の振る舞い。look: カーソルの方の角度(yaw, pitch)。xmin…xmax: 歩ける範囲。front: 手前に出ているときの役目
fn behave(dt: f32, t: f32, H: f32, xmin: f32, xmax: f32, look: ?[2]f32, can_walk: bool, front: ?FrontMode) void {
    if (motionLive()) { // モーションを流している間は、歩かず・しぐさもせず、こちらを向いて
        st.last_dt = dt;
        st.walking = false;
        turnTo(&st.facing, &st.turn.facing, 0, 1.4, dt);
        return;
    }
    const r = st.rng.random();
    st.last_dt = dt;
    const now = loop.nowMs();
    const desk = front != null;
    if (t > st.mood_at) {
        st.mood_at = t + 30;
        st.calm = calmNow();
    }
    // 気分で間と速さを変える(落ち着いているほど、ゆっくり・長く)
    const slow = 0.8 + 0.6 * st.calm;
    const speed_k = 1.15 - 0.4 * st.calm;
    if (!st.placed) {
        st.placed = true;
        st.idle_until = t + tr().idle[0] * 0.5 + r.float(f32) * 4;
    }
    if (st == &st_main) {
        const o = if (st.app) |a| focusedOut(a) else null;
        drum.step(.{
            .on = drumWanted(),
            .lead = if (desk) .build else if (st.ai.state != .idle) .shell else .cpu,
            .dt = dt,
            .t = t,
            .focus = if (o) |x| x.focused_tags else 1,
            .used = if (o) |x| x.view_tags else 0,
            .quiet = if (st.app) |a| a.cfg.reduce_motion else false,
            .building = st.task.active,
        });
    }
    if ((drum.visible() or stage.active(t)) and t - st.kern_t >= 1) kernelTick(t);
    if (!desk and st.motion == null) aiStage(t, now); // 踊る前の待ちに、操作のしぐさを割り込ませない
    if (!desk) console(t, r);
    // 終わったら静かにうなずく(失敗したときは少し俯く)
    st.nod = 0;
    const done_ms = @max(st.task.done_ms, st.ai.done_ms);
    if (done_ms != 0) {
        const d = @as(f32, @floatFromInt(now -| done_ms)) / 1000.0;
        if (d > 0.3 and d < 1.4 and now >= st.slump_until_ms) st.nod = @sin((d - 0.3) / 1.1 * std.math.pi) * 0.28;
    }

    // 音楽が鳴っていれば、歩き終え・しぐさを終えたところでピアノを出して弾く(向きは画面の中ほどへ)
    const want_piano = !desk and pianoWanted();
    if (want_piano) st.walking = false; // 浮いて滑る移動は数十秒かかるので、その場で止まる
    const lounge = st == &st_main and drum.visible() and sofaOk();
    const piano_on = want_piano and st.gest == .none and !lounge; // 筒をしまって、ソファから立ってから弾く
    // 本体は近い方の画面の端へ伸ばす(全体は映らなくてよい)
    if (piano_on and st.piano < 0.01) st.piano_dir = if (st.walk_x < (xmin + xmax) / 2) 1 else -1;
    approach(&st.piano, if (piano_on) 1 else 0, 1.6, dt);
    const playing = st.piano > 0.05;
    // 弾いている間はほとんど目を閉じ(ときどき開けて手元を見る)、浮いてもたれている間は目を伏せる
    // 目を伏せる: 浮いてもたれる間・胸に手を当てて感じ取る間
    const float_eyes = if (st.gest == .float) floatRecline(t - st.gest_t) * 0.7 else if (st.gest == .feel) 0.9 * gestureWeight(t) else 0;
    // ソファでは半分まどろみ、手を動かす間だけ目をあける
    const doze: f32 = if (lounge) (0.55 - 0.4 * (if (drum.hand()) |n| n.look else 0)) * drum.weight() else 0;
    approach(&st.eyes, @max(float_eyes, doze, if (piano_on and @sin(t * 0.21) < 0.55) 0.85 * st.piano else 0), 3, dt);

    // ---- 移動 ----
    if (desk) st.walking = false;
    if (!st.walking and can_walk and !desk and !want_piano and !playing and st.gest == .none and t > st.idle_until and !stage.active(t)) { // 横の窓を開いている間は、その場にいる
        // 画面の横幅の 2 割以上離れた所へ
        var tx = xmin + r.float(f32) * (xmax - xmin);
        if (@abs(tx - st.walk_x) < (xmax - xmin) * 0.2) tx = if (st.walk_x > (xmin + xmax) / 2) xmin + (xmax - xmin) * 0.15 else xmax - (xmax - xmin) * 0.15;
        st.target_x = tx;
        // 奥行き: 半分は手前へ戻り、半分は奥へ(遠くでは小さく写る。身長の 2 倍まで = 半分ほどの大きさ)
        st.target_z = if (r.boolean()) 0 else r.float(f32) * H * @as(f32, if (on_stage) 5 else 2); // ステージの上では、ずっと奥まで
        st.walk_zfrom = st.walk_z;
        st.walking = true;
        st.walk_from = st.walk_x;
        st.walk_t0 = t;
        // 浮いて滑るときの所要時間(平均の速さは最高の 2/π)
        st.walk_dur = std.math.hypot(tx - st.walk_x, st.target_z - st.walk_z) / (H * 0.13 * tr().walk * speed_k) * 1.57;
    }
    if (st.walking and st.own_glide) {
        // 浮いて滑る: 体ごとゆっくり向きを変え(足踏みしない)、一呼吸おいてから、潮の満ち引きのような加減速で
        turnTo(&st.facing, &st.turn.facing, walkFacing(st.target_x - st.walk_from, st.target_z - st.walk_zfrom) * (0.95 / (std.math.pi / 2.0)), 1.4, dt);
        const p = std.math.clamp((t - st.walk_t0 - 0.8) / @max(st.walk_dur, 0.5), 0, 1);
        st.walk_x = st.walk_from + (st.target_x - st.walk_from) * (1 - @cos(p * std.math.pi)) / 2;
        st.walk_z = st.walk_zfrom + (st.target_z - st.walk_zfrom) * (1 - @cos(p * std.math.pi)) / 2;
        st.glide = @sin(p * std.math.pi);
        if (p >= 1) {
            st.walking = false;
            st.idle_until = t + (tr().idle[0] + r.float(f32) * tr().idle[1]) * slow;
        }
    } else if (st.walking) {
        const dx = st.target_x - st.walk_x;
        const dz = st.target_z - st.walk_z;
        const dist = std.math.hypot(dx, dz);
        // 向きを変える間は、その場で小さく足踏みする(奥へ歩くときは背中を見せる)
        // 着く間際は向きを変えない(残りの距離が 0 になると、向きが急に正面へ飛ぶ)
        const want = if (dist > H * 0.005) walkFacing(dx, dz) * (1.35 / (std.math.pi / 2.0)) else st.facing;
        const before = st.facing;
        turnTo(&st.facing, &st.turn.facing, want, 2.5, dt);
        const turning = @abs(want - st.facing) > 0.3;
        // 歩き出しはだんだん速く、着く手前でゆっくりに
        const target_stride: f32 = if (turning) 0.25 else std.math.clamp(dist / (H * 0.3), 0.35, 1);
        approach(&st.stride, target_stride, 3, dt);
        // 歩きのモーションがあれば、その一歩の長さで進む(足が滑らないように、進んだ距離だけフレームを進める)
        const step = st.gait_step * st.gait_sc;
        const gait = st.gait != null;
        const speed: f32 = if (turning) 0 else if (gait) step * 30 * speed_k * st.stride else H * 0.13 * tr().walk * speed_k * st.stride;
        if (gait) st.gait_f += if (turning) dt * 15 else speed * dt / step; // 向きを変える間は、その場で足踏み
        const k = @min(speed * dt, dist) / @max(dist, 1e-6);
        st.walk_x += dx * k;
        st.walk_z += dz * k;
        // 歩いた距離で足を動かす(足が滑って見えないように)。向きを変える間は回った分だけ
        st.phase += speed * dt / (H * tr().step) * std.math.pi + @abs(st.facing - before) * 2.0;
        if (dist < 0.002) {
            st.walking = false;
            st.idle_until = t + (tr().idle[0] + r.float(f32) * tr().idle[1]) * slow;
        }
    } else {
        approach(&st.stride, 0, 5, dt);
        approach(&st.glide, 0, 3, dt);
        // 止まったら正面へ。カーソルが横の遠くにあるときは体ごと少しそちらへ
        var face: f32 = 0;
        if (!desk) if (look) |l| if (@abs(l[0]) > 0.4) {
            face = std.math.clamp(l[0] * 0.7, -0.5, 0.5);
        };
        // 遠くを眺める間は背を向ける。ピアノは横顔で(本体が奥へ伸びる。参考: 鍵盤に向かう横顔)
        if (st.gest == .gaze and t - st.gest_t < st.gest_dur - 1.2) face = st.gaze_dir * 2.3;
        if (piano_on or playing) face = st.piano_dir * 1.75;
        if (st.gest == .peek) face = 0; // 覗き込むときは、まっすぐこちらへ
        // 攻撃は画面の真ん中(通知・エラーの出る側)へ体を向けて、そちらへ打つ(こちらへ向けて打たないように)
        if (st.gest == .strike) face = if (st.walk_x < (xmin + xmax) / 2 - H * 0.03) -1.2 else 1.2;
        // 横の窓(ファイルマネージャー・エディタ)を操作する間は、窓の方へ体を向ける(顔は見えるくらいに)
        if (st.gest == .operate) face = if (drumStage()) 0 else -0.85 * st.stage_side;
        if (lounge) face = if (st.motion == null) SOFA_FACE else 0; // ソファごと少し斜めに。踊る前は、しまいながら正面へ
        const before = st.facing;
        turnTo(&st.facing, &st.turn.facing, face, if (st.own_glide) 1.4 else 2, dt);
        if (!st.own_glide) st.phase += @abs(st.facing - before) * 2.0;
    }
    // 浮くしぐさ: 体ごと右回りに回る
    if (st.gest == .float and !lounge) st.facing = st.float_from + floatSpin(t - st.gest_t);

    // ---- 立っているときのしぐさ(ランダムな間で)----
    if (t > st.shift_at) {
        st.shift_to = if (r.boolean()) 0.4 + r.float(f32) * 0.6 else -(0.4 + r.float(f32) * 0.6);
        st.shift_at = t + (4 + r.float(f32) * 6) * slow;
    }
    turnTo(&st.shift, &st.turn.shift, if (st.stride > 0.2 or st.glide > 0.2) 0 else st.shift_to, 1.2, dt);
    turnTo(&st.gait_w, &st.turn.gait, if (st.gait != null and st.walking and st.stride > 0.02) 1 else 0, 3, dt); // 歩きのモーションへ、なめらかに切り替える
    if (t > st.glance_at) {
        st.glance = .{ (r.float(f32) - 0.5) * 1.0, (r.float(f32) - 0.4) * 0.25 };
        st.glance_until = t + 0.8 + r.float(f32) * 1.4;
        st.glance_at = t + (4 + r.float(f32) * 7) * tr().glance * slow;
    }
    if (t > st.tilt_at) {
        st.tilt_to = if (r.float(f32) < tr().tilt) (r.float(f32) - 0.5) * 0.24 else 0;
        st.tilt_at = t + (5 + r.float(f32) * 8) * slow;
    }
    turnTo(&st.tilt, &st.turn.tilt, st.tilt_to, 2, dt);

    // 窓が閉じたら、操作の手を下ろして終える
    if (st.gest == .operate and !stage.busy(t)) st.gest_dur = @min(st.gest_dur, t - st.gest_t + 0.6);
    // 待機のしぐさ: 止まっている間に、ランダムな間で 1 つ(終わってから少しして、また動き出す)
    if (st.gest != .none and t - st.gest_t > st.gest_dur) {
        // 回ったぶんを -π … π に戻す(正面へ向き直るとき、何回転も巻き戻さないように)
        st.facing = std.math.atan2(@sin(st.facing), @cos(st.facing));
        st.gest = .none;
        st.gest_at = t + (tr().gest_gap[0] + r.float(f32) * tr().gest_gap[1]) * slow;
    }
    // ダンス: 画面の真ん中へ歩いて、正面を向いてから踊り始める(しぐさは始めない)
    if (st.motion) |*mt| if (mt.wait) {
        const mid = danceX(xmin, xmax, H);
        st.gest_at = t + 5;
        if (drum.visible()) {
            // 筒とソファをしまい終えて、立つまで待つ
        } else if (mt.loop) {
            mt.wait = false;
            mt.t0 = t;
        } else if (desk or (@abs(st.walk_x - mid) <= H * 0.03 and @abs(st.walk_z) <= H * 0.03)) {
            if (desk or (st.stride < 0.05 and st.glide < 0.05 and st.gest == .none)) {
                st.walking = false;
                startDance(mt, t, xmin, xmax, H);
            }
        } else if (!st.walking or st.target_x != mid or st.target_z != 0) {
            st.target_x = mid;
            st.walking = true;
            st.walk_from = st.walk_x;
            st.walk_t0 = t;
            st.target_z = 0; // 手前へ戻ってから
            st.walk_zfrom = st.walk_z;
            st.walk_dur = std.math.hypot(mid - st.walk_x, st.walk_z) / (H * 0.13 * tr().walk * speed_k) * 1.57;
        }
    };
    // 覗き込む(しぐさで選ばれた・戻ってきたユーザーを迎える・ame-ctl から): 画面の真ん中へ歩いてから
    if (st.peek_pending and !desk and !want_piano and !playing and (st.gest == .none or st.gest == .peek)) {
        const mid = (xmin + xmax) / 2;
        if (st.gest == .peek) {
            st.peek_pending = false;
        } else if (@abs(st.walk_x - mid) > H * 0.03 or @abs(st.walk_z) > H * 0.03) {
            if (!st.walking or st.target_x != mid or st.target_z != 0) {
                st.target_x = mid;
                st.walking = true;
                st.walk_from = st.walk_x;
                st.walk_t0 = t;
                st.target_z = 0; // 手前へ戻ってから
                st.walk_zfrom = st.walk_z;
                st.walk_dur = std.math.hypot(mid - st.walk_x, st.walk_z) / (H * 0.13 * tr().walk * speed_k) * 1.57;
            }
        } else if (st.stride < 0.05 and st.glide < 0.05) {
            st.walking = false;
            st.peek_pending = false;
            startGesture(.peek, t);
        }
    }
    if (st.gest == .none and !desk and !want_piano and !playing and !st.walking and st.stride < 0.05 and st.glide < 0.05 and t > st.gest_at and !drum.visible()) {
        const g = pickGesture(r.float(f32));
        if (g == .peek) st.peek_pending = true else startGesture(g, t); // 覗き込むのは、真ん中へ歩いてから
    }
    if (st.gest != .none) st.idle_until = @max(st.idle_until, st.gest_t + st.gest_dur + 1.5);

    // ---- 視線 ----
    const working = st == &st_main and drum.visible() and now >= st.poke_until_ms and front != .talk and st.ai.state != .ask and !(desk and done_ms != 0);
    var ty: f32 = @sin(t * 0.21) * 0.1;
    var tp: f32 = @sin(t * 0.13) * 0.03;
    if (now < st.slump_until_ms) {
        // うまくいかなかった: 少し俯く
        ty = 0;
        tp = -0.38;
    } else if (working) {
        // 作業中: こちらもカーソルも見ず、手の合間は正面と隣のパネルを読む
        ty = 0.4 * @sin(t * 0.9) * @sin(t * 0.37 + 1);
        tp = -0.35 + 0.04 * @sin(t * 1.3);
    } else if (done_ms != 0 or now < st.poke_until_ms or front == .talk or st.ai.state == .ask) {
        ty = 0; // こちらを向く
        tp = 0;
    } else if (playing) {
        ty = 0; // 視線は弾く姿勢にまかせる
        tp = 0;
    } else if (st.stride > 0.3) {
        ty = 0;
        tp = -0.06;
    } else if (st.glide > 0.3) {
        ty = st.facing * 0.3; // 滑っていく先より、少しこちら寄りを見る
        tp = -0.04;
    } else if (t < st.glance_until) {
        ty = st.glance[0];
        tp = st.glance[1];
    } else if (look) |l| {
        ty = l[0] - st.facing * 0.5; // 体が回った分は首が回らなくてよい
        tp = l[1];
    }
    // しぐさの間は、しぐさの視線にまかせる(筒での作業は、上で決めた手元と画面を見る)
    const gw = gestureWeight(t);
    if (!working or st.gest != .operate) {
        ty *= 1 - gw;
        tp *= 1 - gw;
    }
    if (st == &st_main) if (drum.hand()) |n| { // 触る面を見る(目が先に動き、頭が追う)
        ty += (-n.th * 0.9 - ty) * n.look;
        tp += (n.pitch - tp) * n.look;
    };
    turnTo(&st.yaw, &st.turn.yaw, std.math.clamp(ty, -0.65, 0.65), 3.5, dt);
    turnTo(&st.pitch, &st.turn.pitch, std.math.clamp(tp, -0.4, 0.4), 3.5, dt);

    // ---- 姿勢: 基本(歩く・立つ・浮く)→ しぐさ → ピアノ・筒 の順に混ぜる ----
    var p = basePose(t);
    if (st.gest != .none) p = mix(p, gesturePose(st.gest, p, t - st.gest_t), gw);
    if (st.piano > 0.001) p = mix(p, pianoPose(p, t), ease(st.piano));
    if (st == &st_main and drum.visible()) if (sofaOk()) {
        p = mix(p, sofaPose(p, t), drum.weight());
    } else { // 座れないモデル: 立ったまま、操作の合間も両手を腰の前に控えておく
        var q = p;
        for (0..2) |k| {
            const sway_ = @sin(t * 1.1 + @as(f32, @floatFromInt(k)) * 1.7) * 0.03;
            q.arm[k] = .{ 0.42 + sway_, 0.05, 1.2 };
            q.elbow[k] = .{ 0.95 + sway_, 0 };
            q.wrist[k] = .{ -0.1, 0 };
        }
        p = mix(p, q, drum.weight());
    };
    st.pose = p;

    // 微笑む: 振り返ったとき・会釈・つつかれたとき・作業がうまく終わったとき
    var smile: f32 = 0;
    if (st.gest == .gaze) smile = gazeBack(t - st.gest_t);
    if (st.gest == .butterfly) smile = 0.4 * ease((t - st.gest_t - 3.4) / 0.8); // 手を胸に当ててこちらを見るとき
    if (st.gest == .peek) smile = 0.6 * ease((t - st.gest_t - 1.3) / 0.8) * ease((st.gest_t + PEEK_DUR - 1.2 - t) / 0.8);
    if (st.gest == .bow or now < st.poke_until_ms) smile = 0.6;
    if (done_ms != 0 and now -| done_ms < 3000 and now >= st.slump_until_ms) smile = 0.5;
    approach(&st.smile, smile, 4, dt);
}

// ---------------------------------------------------------------------------
// 描く
// ---------------------------------------------------------------------------

/// 読み込み(別のスレッド)と GL への転送。描ける状態なら true
fn ensureReady(app: *App) bool {
    st.app = app;
    var pb: [512]u8 = undefined;
    const path = modelPath(app, &pb) orelse return false;
    switch (st.state.load(.acquire)) {
        .none => {
            st.path_len = @min(path.len, st.path.len);
            @memcpy(st.path[0..st.path_len], path[0..st.path_len]);
            st.persona = personaFor(path);
            st.own_glide = ownGlide(path);
            var tb: [512]u8 = undefined;
            st.thumb_done = if (thumbPath(path, &tb)) |tp| (std.fs.cwd().access(tp, .{}) catch null) != null else true;
            const owned = ca.dupe(u8, path) catch return false;
            st.state.store(.loading, .release);
            st.thread = std.Thread.spawn(.{}, loadThread, .{ st, owned, maxTex() }) catch {
                ca.free(owned);
                st.state.store(.failed, .release);
                return false;
            };
            return false;
        },
        .loading, .failed => return false,
        .loaded => {},
    }
    if (!st.ready) {
        if (st.thread) |t| {
            t.join();
            st.thread = null;
        }
        if (!upload()) {
            st.state.store(.failed, .release);
            return false;
        }
    }
    return true;
}

fn tick() f32 {
    const now = loop.nowMs();
    const dt: f32 = if (st.last_ms == 0) 0 else @min(@as(f32, @floatFromInt(now - st.last_ms)) / 1000.0, 0.1);
    st.last_ms = now;
    st.time += dt;
    return dt;
}

const REST_FOV: f32 = 28;
/// lift: 足元を置く高さに合わせて上下にずらした量。full: カメラのモーション(体が画面のどこに写るか決まらないので、全面に描く)
const Cam = struct { vp: Mat, eye: [3]f32, hw: f32, side: f32, lift: f32 = 0, full: bool = false };

/// カメラ: scale 1 で全身が高さの 9 割。足はいつも下の方。side: 横の位置(-1 … 1)
/// foot: 足元を置く高さ(NDC。-1 が画面の下端)
fn camera(pw: c_int, ph: c_int, scale: f32, side: f32, foot_y: f32) Cam {
    return cameraFar(pw, ph, scale, side, foot_y, if (on_stage) STAGE_FAR else 4); // ステージの深度と同じ範囲に
}

/// far_k: 遠くの面(カメラからの距離の何倍まで写すか)。ステージの空は遠いので大きく
fn cameraFar(pw: c_int, ph: c_int, scale: f32, side: f32, foot_y: f32, far_k: f32) Cam {
    const H = @max(st.hi[1] - st.lo[1], 0.1);
    const cy = st.lo[1] + H * 0.5;
    const fov: f32 = std.math.degreesToRadians(REST_FOV);
    const dist = H * 0.55 / @tan(fov / 2) / @max(scale, 0.1);
    const eye = [3]f32{ 0, cy, st.lo[2] - dist };
    const aspect = @as(f32, @floatFromInt(pw)) / @as(f32, @floatFromInt(@max(ph, 1)));
    // MMD は左手系。右手系のカメラで写すと左右が逆になるので、X を反転して見た目を合わせる
    const view = mul(scale3(-1, 1, 1), lookAt(eye, .{ 0, cy, 0 }, .{ 0, 1, 0 }));
    const persp = perspective(fov, aspect, dist * 0.1, dist * far_k);
    const foot = xform(mul(persp, view), .{ 0, st.lo[1], 0 });
    const lift = foot_y - foot[1] / foot[3];
    return .{ .vp = mul(mul(translate(side, lift, 0), persp), view), .eye = eye, .hw = dist * @tan(fov / 2) * aspect, .side = side, .lift = lift };
}

// ---------------------------------------------------------------------------
// ダンスのカメラ: カメラの VMD があれば、踊っている間は視点をそれに任せる(無ければいつものカメラ)。
// 壁紙(wallpaper.zig)が背景を描く前に cameraView を呼び、背景も 3D のステージも同じカメラで描く
// ---------------------------------------------------------------------------

/// カメラのモーションの多くが合わせているモデル(初音ミク)の身長と、その頭の骨の高さ(MMD の単位)
const MIKU_CM: f32 = 158;
const MIKU_HEAD: f32 = 17;
/// いつものカメラとの行き来にかける秒数
const CAM_EASE: f32 = 0.9;

var shot: struct {
    /// このコマはカメラのモーションで描く
    on: bool = false,
    cam: Cam = undefined,
    /// 0 = いつものカメラ、1 = カメラのモーション
    w: f32 = 0,
    last_ms: u64 = 0,
    /// 最後のコマの視点(踊り終えたら、ここからいつものカメラへ戻る)
    pose: vmdcam.Pose = .{},
} = .{};

/// いまのモデルのおよその身長(頭の骨の高さから)
fn bodyCm() f32 {
    const l = st.loaded orelse return MIKU_CM;
    const y = if (st.bn.head) |h| l.model.bone_list[h].pos[1] else (st.hi[1] - st.lo[1]) * 0.85;
    return std.math.clamp(y / MIKU_HEAD, 0.3, 3) * MIKU_CM;
}

/// フォルダの中のカメラの VMD。身長別にいくつかあれば、いまのモデルに近いもの
pub fn cameraVmd(dir: []const u8, buf: []u8) ?[]const u8 {
    var d = std.fs.openDirAbsolute(dir, .{ .iterate = true }) catch return null;
    defer d.close();
    var best: f32 = 1e9;
    var len: usize = 0;
    var it = d.iterate();
    while (it.next() catch null) |e| {
        if (e.kind != .file and e.kind != .sym_link) continue;
        if (!std.ascii.endsWithIgnoreCase(e.name, ".vmd")) continue;
        const f = d.openFile(e.name, .{}) catch continue;
        defer f.close();
        var head: [58]u8 = undefined;
        if ((f.readAll(&head) catch continue) < head.len) continue;
        var n: [4]u8 = undefined;
        if ((f.preadAll(&n, vmdcam.countPos(&head) orelse continue) catch continue) < 4 or std.mem.readInt(u32, &n, .little) == 0) continue;
        const diff = @abs((vmdcam.heightOf(e.name) orelse MIKU_CM) - bodyCm());
        if (diff >= best) continue;
        len = (std.fmt.bufPrint(buf, "{s}/{s}", .{ dir, e.name }) catch continue).len;
        best = diff;
    }
    return if (len > 0) buf[0..len] else null;
}

/// ダンスのカメラを使うか(状態ファイル dance-camera。まだ選んでいなければ使う)
var camera_on: ?bool = null;

pub fn cameraOn() bool {
    if (camera_on == null) {
        var pb: [512]u8 = undefined;
        var b: [8]u8 = undefined;
        const s = if (lib.paths.stateFile(&pb, "dance-camera")) |p| std.fs.cwd().readFile(p, &b) catch "" else "";
        camera_on = !std.mem.eql(u8, std.mem.trim(u8, s, " \t\r\n"), "off");
    }
    return camera_on.?;
}

/// ダンスのカメラを使う・使わないを選んで覚える。踊っている途中なら、その場でなめらかに移る
pub fn setCamera(on: bool) void {
    camera_on = on;
    var pb: [512]u8 = undefined;
    const p = lib.paths.stateFile(&pb, "dance-camera") orelse return;
    if (std.fs.path.dirname(p)) |d| std.fs.cwd().makePath(d) catch {};
    std.fs.cwd().writeFile(.{ .sub_path = p, .data = if (on) "on\n" else "off\n" }) catch |e| log.warn("ダンスのカメラの設定を覚えられません: {s}", .{@errorName(e)});
}

/// いまのダンスをカメラのモーションで写すか
fn cameraUsed() bool {
    const mt = st.motion orelse return false;
    return mt.cam.len > 0 and cameraOn();
}

/// カメラのモーションを使う(これから使う・まだ戻りきっていない)か。壁紙はこの間だけステージを GPU に載せる
pub fn cameraWanted() bool {
    return shot.w > 0 or cameraUsed();
}

/// このコマのカメラを決める。カメラのモーションが無い・戻りきったなら null(いつもの壁紙とカメラ)
pub fn cameraView(app: *App, out: *Output, pw: c_int, ph: c_int) ?gfx.View {
    shot.on = false;
    const now = loop.nowMs();
    const dt: f32 = if (shot.last_ms == 0) 0 else @min(@as(f32, @floatFromInt(now - shot.last_ms)) / 1000, 0.1);
    shot.last_ms = now;
    if (!st.ready) {
        shot.w = 0;
        return null;
    }
    const side = screenSide(app);
    const rest = camera(pw, ph, camScale(app), side, footY(app, out, ph));
    const live = cameraUsed() and !st.motion.?.wait;
    shot.w = std.math.clamp(shot.w + (if (live) dt else -dt) / CAM_EASE, 0, 1);
    if (live) {
        const mt = &st.motion.?;
        const p = vmdcam.sample(mt.cam, @as(f32, @floatFromInt(now -| mt.start_ms)) * 0.03);
        // モーションは原点で踊るモデル用なので、踊っている所へ移し、背丈に合わせて伸び縮みさせる
        const k = bodyCm() / mt.cam_cm;
        const x = if (st_partner.model_ovr_len > 0) -side * rest.hw else st.walk_x;
        shot.pose = .{
            .target = .{ x + p.target[0] * k, st.walk_y + p.target[1] * k, st.walk_z + p.target[2] * k },
            .rot = p.rot,
            .dist = p.dist * k,
            .fov = p.fov,
        };
    }
    if (shot.w <= 0) return null;

    const e = shot.w * shot.w * (3 - 2 * shot.w);
    const at = [3]f32{ 0, rest.eye[1], st.lo[2] };
    var tgt: [3]f32 = undefined;
    var ang: [3]f32 = undefined;
    for (0..3) |i| {
        tgt[i] = at[i] + (shot.pose.target[i] - at[i]) * e;
        const r = shot.pose.rot[i];
        ang[i] = -std.math.atan2(@sin(r), @cos(r)) * e; // 何回転もしていたら、近い方から戻る
    }
    const rest_dist = at[2] - rest.eye[2];
    const dist = rest_dist + (shot.pose.dist - rest_dist) * e;
    const fov = std.math.degreesToRadians(REST_FOV + (shot.pose.fov - REST_FOV) * e);
    const r = rot(ang[0], ang[1], ang[2]);
    const fwd = [3]f32{ r[8], r[9], r[10] };
    var eye = add3(tgt, fwd, -dist);
    // ステージの地面にもぐらない(低い所から見上げる視点は、平らな床の MMD では床の下から写すことがある)
    if (on_stage) eye[1] = @max(eye[1], scene.groundY(eye[0], eye[2]) + 1);
    const seen = mul(scale3(-1, 1, 1), lookAt(eye, add3(eye, fwd, 1), .{ r[4], r[5], r[6] }));
    const aspect = @as(f32, @floatFromInt(pw)) / @as(f32, @floatFromInt(@max(ph, 1)));
    const persp = perspective(fov, aspect, 0.5, rest_dist * STAGE_FAR);
    const vp = mul(mul(translate(side * (1 - e), rest.lift * (1 - e), 0), persp), seen);
    shot.cam = .{ .vp = vp, .eye = eye, .hw = rest.hw, .side = side, .lift = rest.lift, .full = true };
    shot.on = true;
    return .{
        .vp = vp,
        .rot = .{ r[0], r[1], r[2], r[4], r[5], r[6], r[8], r[9], r[10] },
        // 平面の壁紙は、ふだんのカメラの 8 倍の遠さにある景色とみなす(寄る・回り込むと少し動いて見える)
        .off = .{ (eye[0] - rest.eye[0]) / (rest_dist * 8), (eye[1] - rest.eye[1]) / (rest_dist * 8), (eye[2] - rest.eye[2]) / (rest_dist * 8) },
        .tan = @tan(fov / 2),
        .rest_tan = @tan(std.math.degreesToRadians(REST_FOV) / 2),
        .mix = e,
    };
}

/// 覗き込むしぐさの間、カメラを胸元へ寄せる(上半身が大きく写るように。胸が画面の少し下に来るまで)
fn peekZoom(cam: *Cam) void {
    // 筒を操作する間も寄る(パネルの字が読めるように)。横は今いる所のまま
    const cyl = drum.visible() and st == &st_main;
    if (st.gest != .peek and !cyl) return;
    const near = if (cyl) drum.weight() else peekNear(st.time - st.gest_t);
    if (near < 0.001) return;
    const H = st.hi[1] - st.lo[1];
    const front = st.desk != null; // 手前のパネルでは、いつも真ん中に立つ
    const q = xform(cam.vp, .{ if (front) 0 else st.walk_x, st.lo[1] + H * 0.72, if (front) 0 else st.walk_z });
    if (q[3] <= 0.001) return;
    const fx = q[0] / q[3];
    const fy = q[1] / q[3];
    // ソファでは、足元の円環から出る間は全身を、そろったら少し寄る
    const sofa = cyl and sofaOk();
    const z = 1 + (if (sofa) 0.12 + 0.34 * drum.settled() else 0.75) * near;
    const ty = fy + ((if (sofa) 0.42 - 0.02 * drum.settled() else -0.1) - fy) * near;
    // 切り取り座標で拡大する: x を z 倍して (fx, fy) を (fx, ty) へ(w を掛けた移動)
    var m = ident();
    m[0] = z;
    m[5] = z;
    m[12] = if (cyl) fx - z * fx else -fx * near - z * fx + fx; // 横は画面の真ん中へ(手前へ寄ると、遠近で真ん中から外へずれるので)
    m[13] = ty - z * fy;
    cam.vp = mul(m, cam.vp);
}

/// カーソル(サーフェスの中の画素)の方への首の角度
fn lookAngles(vp: Mat, model: Mat, pw: c_int, ph: c_int, p: [2]f32) [2]f32 {
    const H = st.hi[1] - st.lo[1];
    const head = if (st.bn.head) |hb| st.loaded.?.model.bone_list[hb].pos else [3]f32{ 0, st.lo[1] + H * 0.9, 0 };
    const hp = xform(mul(vp, model), head);
    const hx = (hp[0] / hp[3] * 0.5 + 0.5) * @as(f32, @floatFromInt(pw));
    const hy = (0.5 - hp[1] / hp[3] * 0.5) * @as(f32, @floatFromInt(ph));
    const dx = (p[0] - hx) / @as(f32, @floatFromInt(pw));
    const dy = (p[1] - hy) / @as(f32, @floatFromInt(ph));
    // 頭の X 回りは + で上を向く(カーソルが下なら -)
    return .{ std.math.clamp(-dx * 1.4, -0.7, 0.7), std.math.clamp(-dy * 0.9, -0.3, 0.35) };
}

/// モデルを (今の) フレームバッファ 0 に重ねて描く。キャラクターを囲む矩形だけの MSAA に描いてから重ねる
fn render(app: *App, key: *const anyopaque, pw: c_int, ph: c_int, cam: Cam, model: Mat, alpha: f32) void {
    const l = st.loaded orelse return;
    const m = &l.model;
    // 姿勢を先に決める(座っているときは、その骨の位置から椅子を置く)
    pose(m, st.time);
    const t_start = std.time.nanoTimestamp();
    defer fx_cost = fx_cost * 0.95 + @as(f32, @floatFromInt(std.time.nanoTimestamp() - t_start)) / 1e6 * 0.05;
    // 椅子は座っている間だけ(腰かけるしぐさ・ピアノ)
    const sofa = if (st == &st_main and drum.visible() and sofaOk()) std.math.pow(f32, drum.weight(), 3) else 0;
    st.chair = @max(std.math.pow(f32, st.piano, 3), sofa, if (st.gest == .sit) std.math.pow(f32, gestureWeight(st.time), 3) else 0); // 腰が下りきる頃に濃くなる
    const desk_props = st.chair > 0.01 and buildProps();
    const fxb = buildFx(app, key, model, cam.eye);
    var blo = st.lo;
    var bhi = st.hi;
    if (desk_props) for (0..3) |k| {
        blo[k] = @min(blo[k], st.props.lo[k]);
        bhi[k] = @max(bhi[k], st.props.hi[k]);
    };
    const cyl: ?drum.Place = if (st == &st_main and drum.visible() and drumOk()) blk: {
        const pl = drumPlace();
        const hh = drum.halfHeight(pl.r);
        for (0..3) |k| {
            const e = if (k == 1) hh else pl.r * 1.1;
            blo[k] = @min(blo[k], pl.mid[k] - e);
            bhi[k] = @max(bhi[k], pl.mid[k] + e);
        }
        drum.prepare(app, .{ .label = st.task.label[0..st.task.label_len], .active = st.task.active, .ok = st.task.ok, .secs = if (st.task.active) (loop.nowMs() -| st.task.start_ms) / 1000 else st.task.secs });
        const tip: [4]f32 = if (drum.hand() != null) tp: {
            const k = 1;
            const b = st.bn.fingers[k][1][2].?;
            const a = fingerTip(m, k);
            const bp = m.bone_list[b].pos;
            const q = xform(st.global[b], .{ a[0] - bp[0], a[1] - bp[1], a[2] - bp[2] });
            break :tp xform(model, q[0..3].*);
        } else .{ 0, 0, 0, 1 };
        break :blk .{ .mid = .{ model[12] + pl.mid[0], model[13] + pl.mid[1], model[14] + pl.mid[2] }, .r = pl.r, .lean = pl.lean, .floor = model[13] + pl.floor, .tip = tip[0..3].* };
    } else null;
    const mvp = mul(cam.vp, model);
    if (cyl) |pl| { // CPU の光の道: 体の後ろ、壁紙の上に直接
        c.glViewport(0, 0, pw, ph); // 筒の絵を描き直したコマは、その大きさのまま残っている
        const back = [3]f32{ pl.mid[0], pl.mid[1] + pl.r * 0.3, pl.mid[2] + pl.r * 0.25 };
        c.glBindVertexArray(app.gpu.empty_vao);
        rails.draw(xform(cam.vp, back), xform(cam.vp, .{ back[0] + pl.r, back[1], back[2] }), .{ @floatFromInt(pw), @floatFromInt(ph) }, theme.accent(app), drum.weight() * alpha);
        c.glBindVertexArray(0);
    }
    // 描く矩形(外枠の 8 隅を写した範囲 + 余白)
    var x0: f32 = 1;
    var y0: f32 = 1;
    var x1: f32 = -1;
    var y1: f32 = -1;
    for (0..8) |ci| {
        const cpt = [3]f32{ if (ci & 1 != 0) bhi[0] else blo[0], if (ci & 2 != 0) bhi[1] else blo[1], if (ci & 4 != 0) bhi[2] else blo[2] };
        const q = xform(mvp, cpt);
        if (q[3] <= 0.001) continue;
        x0 = @min(x0, q[0] / q[3]);
        x1 = @max(x1, q[0] / q[3]);
        y0 = @min(y0, q[1] / q[3]);
        y1 = @max(y1, q[1] / q[3]);
    }
    // 今の姿勢の骨も入れる(歩く・浮く・しぐさで、休んだ姿勢の外枠からはみ出す分)
    for (st.global) |g| {
        const q = xform(mvp, .{ g[12], g[13], g[14] });
        if (q[3] <= 0.001) continue;
        x0 = @min(x0, q[0] / q[3]);
        x1 = @max(x1, q[0] / q[3]);
    }
    if (fxb) |b| for (0..8) |ci| {
        const q = xform(cam.vp, .{ b[ci & 1][0], b[(ci >> 1) & 1][1], b[(ci >> 2) & 1][2] });
        if (q[3] <= 0.001) continue;
        x0 = @min(x0, q[0] / q[3]);
        x1 = @max(x1, q[0] / q[3]);
        y0 = @min(y0, q[1] / q[3]);
        y1 = @max(y1, q[1] / q[3]);
    };
    // 縦は画面の上から下まで使う(足先・頭・揺れる髪が切れないように)。横は外枠 + 余白
    const mx = (x1 - x0) * 0.15;
    x0 = std.math.clamp(x0 - mx, -1, 1);
    x1 = std.math.clamp(x1 + mx, -1, 1);
    if (cam.full) {
        x0 = -1;
        x1 = 1;
    } else if (x1 > x0) {
        // 幅が変わると描画先(4 倍のサンプルで大きい)を作り直すので、揺れるだけなら前の範囲のまま描く
        const was: [2]f32 = for (&st.fbos) |*f| {
            if (f.key == key) break f.range;
        } else .{ 0, 0 };
        x0, x1 = lib.pixels.steadyRange(was, x0, x1);
    }
    y0 = -1;
    y1 = 1;
    if (x1 - x0 < 0.01 or y1 - y0 < 0.01) return;
    const fw: c_int = @intFromFloat(@ceil((x1 - x0) / 2 * @as(f32, @floatFromInt(pw))));
    const fh: c_int = @intFromFloat(@ceil((y1 - y0) / 2 * @as(f32, @floatFromInt(ph))));
    const sub = mul(scale3(2 / (x1 - x0), 2 / (y1 - y0), 1), translate(-(x0 + x1) / 2, -(y0 + y1) / 2, 0));
    const vp = mul(sub, cam.vp);
    const f = fboFor(key, fw, fh) orelse return;
    f.range = .{ x0, x1 };

    const lids = updateFace(); // 表情の VMD がまぶたを動かす間は、自前のまばたき・ふだんの顔・微笑みを重ねない
    const bw = if (lids) 0 else blinkWeight(st.time);
    const smile = if (lids) 0 else st.smile;

    c.glBindFramebuffer(c.GL_FRAMEBUFFER, f.ms_fbo);
    c.glViewport(0, 0, fw, fh);
    c.glClearColor(0, 0, 0, 0);
    c.glClearDepthf(1);
    c.glClear(c.GL_COLOR_BUFFER_BIT | c.GL_DEPTH_BUFFER_BIT);
    c.glEnable(c.GL_DEPTH_TEST);
    c.glDepthFunc(c.GL_LEQUAL);
    c.glEnable(c.GL_BLEND);
    c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);
    if (desk_props) { // 薄れている間は奥行きを書かない(消えかけのピアノが、体に穴をあけて見えるので)
        if (st.chair < 0.9) c.glDepthMask(c.GL_FALSE);
        drawProps(0, vp, model, cam.eye);
        c.glDepthMask(c.GL_TRUE);
    }
    drawFx(0, vp, cam.eye);
    if (cyl) |pl| drum.draw(true, vp, cam.eye, pl, theme.accent(app), .{ @floatFromInt(fw), @floatFromInt(fh) });
    c.glUseProgram(st.prog);
    const P = st.prog;
    c.glUniformMatrix4fv(c.glGetUniformLocation(P, "u_vp"), 1, c.GL_FALSE, &vp);
    c.glUniformMatrix4fv(c.glGetUniformLocation(P, "u_model"), 1, c.GL_FALSE, &model);
    c.glUniform1f(c.glGetUniformLocation(P, "u_blink"), if (lids) 0 else @max(bw * (1 - smile), st.eyes));
    c.glUniform1f(c.glGetUniformLocation(P, "u_soft"), if (lids) 0 else 1 - smile);
    c.glUniform1f(c.glGetUniformLocation(P, "u_smile"), smile);
    c.glUniform3f(c.glGetUniformLocation(P, "u_light"), -0.35, 0.75, -0.6);
    c.glUniform3f(c.glGetUniformLocation(P, "u_eye"), cam.eye[0], cam.eye[1], cam.eye[2]);
    c.glUniform1i(c.glGetUniformLocation(P, "u_bones"), 1);
    c.glUniform1i(c.glGetUniformLocation(P, "u_tex"), 0);
    // ステージの上(壁紙に描くときだけ): ステージの深度で隠す
    const occl = occl_now and stage_depth != 0;
    c.glUniform1i(c.glGetUniformLocation(P, "u_occl"), @intFromBool(occl));
    if (occl) {
        c.glUniform4f(c.glGetUniformLocation(P, "u_sub"), x0, y0, x1, y1);
        c.glUniform2f(c.glGetUniformLocation(P, "u_size"), @floatFromInt(fw), @floatFromInt(fh));
        c.glUniform1i(c.glGetUniformLocation(P, "u_sdepth"), 3);
        c.glActiveTexture(c.GL_TEXTURE3);
        c.glBindTexture(c.GL_TEXTURE_2D, stage_depth);
    }
    c.glActiveTexture(c.GL_TEXTURE1);
    c.glBindTexture(c.GL_TEXTURE_2D, st.bone_tex);
    c.glActiveTexture(c.GL_TEXTURE0);
    c.glBindVertexArray(st.vao);
    const u_outline = c.glGetUniformLocation(P, "u_outline");
    const u_has_tex = c.glGetUniformLocation(P, "u_has_tex");
    const u_diffuse = c.glGetUniformLocation(P, "u_diffuse");
    const u_ambient = c.glGetUniformLocation(P, "u_ambient");
    const u_edge = c.glGetUniformLocation(P, "u_edge");
    for (0..2) |pass| {
        // 1 回目: 本体(両面)。2 回目: 輪郭線(膨らませた裏面だけ。X を反転しているので表裏の向きも逆)
        if (pass == 1) {
            c.glEnable(c.GL_CULL_FACE);
            c.glFrontFace(c.GL_CCW);
            c.glCullFace(c.GL_BACK);
        }
        var off: usize = 0;
        for (m.materials) |mt| {
            const cnt = mt.index_count;
            defer off += cnt;
            if (cnt == 0 or mt.diffuse[3] <= 0.001 or off + cnt > m.indices.len) continue;
            if (pass == 1 and (mt.flags & 0x10 == 0 or mt.edge_size <= 0 or mt.edge_color[3] <= 0)) continue;
            c.glUniform1f(u_outline, if (pass == 1) mt.edge_size * 0.012 else 0);
            c.glUniform4f(u_edge, mt.edge_color[0], mt.edge_color[1], mt.edge_color[2], mt.edge_color[3]);
            c.glUniform4f(u_diffuse, mt.diffuse[0], mt.diffuse[1], mt.diffuse[2], mt.diffuse[3]);
            c.glUniform3f(u_ambient, mt.ambient[0], mt.ambient[1], mt.ambient[2]);
            const tex: c.GLuint = if (mt.texture >= 0 and @as(usize, @intCast(mt.texture)) < st.textures.len) st.textures[@intCast(mt.texture)] else 0;
            c.glUniform1i(u_has_tex, if (tex != 0) 1 else 0);
            c.glBindTexture(c.GL_TEXTURE_2D, tex);
            c.glDrawElements(c.GL_TRIANGLES, @intCast(cnt), c.GL_UNSIGNED_INT, @ptrFromInt(off * 4));
        }
    }
    c.glDisable(c.GL_CULL_FACE);
    if (desk_props) drawProps(1, vp, model, cam.eye);
    drawFx(1, vp, cam.eye);
    if (cyl) |pl| drum.draw(false, vp, cam.eye, pl, theme.accent(app), .{ @floatFromInt(fw), @floatFromInt(fh) });
    c.glDisable(c.GL_DEPTH_TEST);
    c.glBindVertexArray(0);

    // MSAA を解いて重ねる
    c.glBindFramebuffer(c.GL_READ_FRAMEBUFFER, f.ms_fbo);
    c.glBindFramebuffer(c.GL_DRAW_FRAMEBUFFER, f.fbo);
    c.glBlitFramebuffer(0, 0, fw, fh, 0, 0, fw, fh, c.GL_COLOR_BUFFER_BIT, c.GL_NEAREST);
    c.glBindFramebuffer(c.GL_FRAMEBUFFER, 0);
    c.glViewport(0, 0, pw, ph);
    c.glUseProgram(st.comp);
    c.glUniform4f(c.glGetUniformLocation(st.comp, "u_rect"), x0, y0, x1, y1);
    c.glUniform1i(c.glGetUniformLocation(st.comp, "u_tex"), 0);
    c.glUniform1f(c.glGetUniformLocation(st.comp, "u_alpha"), alpha);
    c.glBindTexture(c.GL_TEXTURE_2D, f.tex);
    c.glBindVertexArray(app.gpu.empty_vao);
    c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);
    c.glBindVertexArray(0);
}

/// 壁紙のサーフェスの描画の中から(壁紙はもう描いてある)。pw, ph: 画素の大きさ。ptr: カーソル(出力の中の論理座標)
fn screenSide(app: *App) f32 {
    return switch (app.cfg.char_side) {
        .left => -0.55,
        .center => 0,
        .right => 0.55,
    };
}

/// 足元は画面の下の枠より少し上に(枠に隠れないように)
fn footY(app: *App, out: *Output, ph: c_int) f32 {
    const sc_px: f32 = @floatFromInt(@max(out.scale, 1));
    return -1 + 2 * (app.cfg.frame_thickness + 30) * sc_px / @as(f32, @floatFromInt(@max(ph, 1)));
}

/// ステージ(scene.zig)を壁紙にするときのカメラ: キャラクターと同じ写し方なので、床が足元にそろう。
/// キャラクターをまだ読んでいなければ、MMD の標準の背丈(20)とみなす
pub fn stageCamera(app: *App, out: *Output, pw: c_int, ph: c_int) [16]f32 {
    const keep = .{ st.lo, st.hi };
    defer {
        st.lo = keep[0];
        st.hi = keep[1];
    }
    if (!st.ready) {
        st.lo = .{ -4, 0, -2 };
        st.hi = .{ 4, 20, 2 };
    }
    return cameraFar(pw, ph, camScale(app), screenSide(app), footY(app, out, ph), STAGE_FAR).vp;
}

/// カメラが変わったか(キャラクター・大きさ・寄せる側が変わったら、ステージを描き直す)
pub fn cameraKey(app: *App) u64 {
    const v = [_]f32{ if (st.ready) st.lo[1] else 0, if (st.ready) st.hi[1] else 20, if (st.ready) st.lo[2] else -2, app.cfg.char_scale, screenSide(app), app.cfg.frame_thickness };
    return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(&v));
}

/// ステージの上にいる(壁紙がステージ): 奥行きを広く歩き回る
pub var on_stage: bool = false;
/// ステージの深度(scene.zig が同じカメラで描いたもの。0 = 無し)
pub var stage_depth: c.GLuint = 0;
/// いま壁紙の上に描いている(手前のパネルではステージで隠さない)
var occl_now = false;
/// ステージの空は遠いので、写す奥行きを広く(カメラの距離の倍)
const STAGE_FAR: f32 = 400;

/// ステージの上では、カメラを引いてキャラクターを小さめに(背景の中の一人に見えるように。奥へ歩くと遠近でさらに小さく)
fn camScale(app: *App) f32 {
    return app.cfg.char_scale * @as(f32, if (on_stage) 0.6 else 1);
}

pub fn draw(app: *App, out: *Output, pw: c_int, ph: c_int, ptr: ?[2]f32, cv: ?*gfx.Canvas) bool {
    if (!ensureReady(app)) return st.state.load(.acquire) != .failed; // 読み終わるまで描き続けて待つ
    const dt = tick();
    const side = screenSide(app);
    var cam = camera(pw, ph, camScale(app), side, footY(app, out, ph));
    // 歩ける範囲は、いつものカメラの画面の端から少し内側まで(画面の x = x / hw + side)
    if (shot.on) cam = shot.cam else if (!on_stage) peekZoom(&cam); // ステージの上では寄らない(背景は寄らないので合わなくなる)
    const xmin = (-0.75 - side) * cam.hw;
    const xmax = (0.75 - side) * cam.hw;
    const model = mul(translate(st.walk_x, st.walk_y, st.walk_z), rot(0, st.facing, 0));
    const sc: f32 = @floatFromInt(@max(out.scale, 1));
    const look: ?[2]f32 = if (ptr) |p| (if (app.cfg.char_look) lookAngles(cam.vp, model, pw, ph, .{ p[0] * sc, p[1] * sc }) else null) else null;
    behave(dt, st.time, st.hi[1] - st.lo[1], xmin, xmax, look, app.cfg.char_walk, null);
    st.walk_y = if (on_stage) scene.groundY(st.walk_x, st.walk_z) else 0; // 地面の起伏に足を合わせる
    occl_now = on_stage;
    // 2 人は別々に重ねるので、視点が回り込むときは遠い方から
    const partner_first = cam.full and dist3(cam.eye, .{ st_partner.walk_x, st_partner.walk_y, st_partner.walk_z }) > dist3(cam.eye, .{ st.walk_x, st.walk_y, st.walk_z });
    const height = st.hi[1] - st.lo[1];
    if (partner_first) drawPartner(app, out, pw, ph, cam, xmin, xmax, height);
    render(app, out, pw, ph, cam, mul(translate(st.walk_x, st.walk_y, st.walk_z), rot(0, st.facing, 0)), 1);
    if (!partner_first) drawPartner(app, out, pw, ph, cam, xmin, xmax, height);
    occl_now = false;
    // クリック・ホバーの当たり判定: 体の外枠を画面に写した矩形(論理座標)
    {
        var r = [4]f32{ 1e9, 1e9, -1e9, -1e9 };
        for (0..8) |ci| {
            const q = xform(mul(cam.vp, model), .{ if (ci & 1 != 0) st.hi[0] else st.lo[0], if (ci & 2 != 0) st.hi[1] else st.lo[1], if (ci & 4 != 0) st.hi[2] else st.lo[2] });
            if (q[3] <= 0.001) continue;
            const sx = (q[0] / q[3] * 0.5 + 0.5) * @as(f32, @floatFromInt(pw)) / sc;
            const sy = (0.5 - q[1] / q[3] * 0.5) * @as(f32, @floatFromInt(ph)) / sc;
            r = .{ @min(r[0], sx), @min(r[1], sy), @max(r[2], sx), @max(r[3], sy) };
        }
        // 横は体の芯の辺りだけ(腕を広げた外枠では広すぎる)
        const wd = (r[2] - r[0]) * 0.5;
        st.hit = if (cam.full) .{ 0, 0, 0, 0 } else .{ r[0] + wd * 0.5, r[1], wd, r[3] - r[1] }; // 視点が動く間は体を押せない
        st.hit_out = out;
    }
    // 横の窓(擬似的なファイルマネージャー・エディタ): 体の横、画面の真ん中の側に。右手の指先から光の線を引く
    if (cv) |canvas| if (stage.active(st.time) and !dancing() and !drumStage()) {
        const W = @as(f32, @floatFromInt(pw)) / sc;
        const Hs = @as(f32, @floatFromInt(ph)) / sc;
        const cx = st.hit[0] + st.hit[2] / 2;
        const bh = st.hit[3];
        st.stage_side = if (cx < W / 2) 1 else -1;
        if (st.stage_t0 != stage.openedAt()) {
            st.stage_t0 = stage.openedAt();
            const ww = std.math.clamp(W * 0.28, 300, 520);
            const wh = std.math.clamp(bh * 0.5, 220, ww * 0.75);
            st.stage_rect = .{ std.math.clamp(if (st.stage_side > 0) cx + bh * 0.16 else cx - bh * 0.16 - ww, 8, W - ww - 8), std.math.clamp(st.hit[1] + bh * 0.12, 8, Hs - wh - 8), ww, wh };
        }
        const rc = st.stage_rect;
        const scr = struct {
            fn f(vp: Mat, p: [3]f32, w: f32, h: f32) ?[2]f32 {
                const q = xform(vp, p);
                return if (q[3] > 0.001) .{ (q[0] / q[3] * 0.5 + 0.5) * w, (0.5 - q[1] / q[3] * 0.5) * h } else null;
            }
        }.f;
        const tm = handTip();
        const mvp = mul(cam.vp, model);
        const hand = if (tm) |p| scr(mvp, p, W, Hs) else null;
        const wrist = if (bonePos(st.bn.wrists[1])) |p| scr(mvp, p, W, Hs) else null;
        stage.draw(app, canvas, rc, .{ st.hit[0], st.hit[1], st.hit[2], st.hit[3] }, .{ W, Hs }, hand, wrist, st.time);
        // 次のコマで腕を伸ばす先: 書く所を、指先と同じ奥行きの面へ戻す(モデルの x・y の向きが画面でどう動くかを測って解く)
        st.pen_goal = null;
        if (stage.pen(st.time)) |pt| if (tm) |p| if (hand) |h0| {
            const e: f32 = (st.hi[1] - st.lo[1]) * 0.05;
            const hx = scr(mvp, .{ p[0] + e, p[1], p[2] }, W, Hs) orelse h0;
            const hy = scr(mvp, .{ p[0], p[1] + e, p[2] }, W, Hs) orelse h0;
            const a = [2]f32{ (hx[0] - h0[0]) / e, (hx[1] - h0[1]) / e };
            const b = [2]f32{ (hy[0] - h0[0]) / e, (hy[1] - h0[1]) / e };
            const det = a[0] * b[1] - a[1] * b[0];
            if (@abs(det) > 1e-6) {
                const dx = pt[0] - h0[0];
                const dy = pt[1] - h0[1];
                st.pen_goal = .{ p[0] + (dx * b[1] - dy * b[0]) / det, p[1] + (a[0] * dy - a[1] * dx) / det, p[2] };
            }
        };
    };
    // 踊っている間は、足元に「止める」ボタン(押すと曲ごと止まる。pointerEvent)
    st.stop_btn = .{ 0, 0, 0, 0 };
    if (cv) |canvas| if (dancing()) {
        const W = @as(f32, @floatFromInt(pw)) / sc;
        const Hs = @as(f32, @floatFromInt(ph)) / sc;
        const bw: f32 = 168;
        const bh: f32 = 40;
        const corner = pvNow() != null; // PV の歌詞は下の真ん中に出るので、右下の隅へ
        const bx = if (corner) W - bw - app.cfg.frame_thickness - 16 else if (cam.full) (W - bw) / 2 else std.math.clamp(st.hit[0] + st.hit[2] / 2 - bw / 2, 8, W - bw - 8);
        const low = Hs - bh - app.cfg.frame_thickness - 8; // 画面の枠に隠れない所
        const by = if (cam.full or corner) low else std.math.clamp(st.hit[1] + st.hit[3] + 14, 8, low);
        st.stop_btn = .{ bx, by, bw, bh };
        canvas.rect(bx, by, bw, bh, bh / 2, anim.Color.hex(0x10131c).alpha(0.82));
        canvas.rectBorder(bx, by, bw, bh, bh / 2, .{ .a = 0 }, theme.accent(app).alpha(0.7), 1.5);
        _ = canvas.text(bx + bw / 2, by + 26, 15, theme.text(app), "\u{F04DB}  踊るのをやめる", .{ .alignment = .center, .bold = true });
    };
    // キャラクターを選ぶ画面のサムネイル: 正面を向いて静かに立っているときに 1 回だけ
    if (!st.thumb_done and !cam.full and st.motion == null and st.time > 3 and st.stride < 0.01 and st.gest == .none and @abs(st.facing) < 0.5 and st.piano < 0.01) captureThumb(out);
    return true;
}

// ---------------------------------------------------------------------------
// 手前に出る: 長いコマンド・一言
// ---------------------------------------------------------------------------
// 出る・消えるは「次に変わる時刻」にだけ起きるタイマーで決める(ポーリングしない)。手前のサーフェスはクリックを下の窓へ通す。

/// 走り始めてから手前に出てくるまで(短いコマンドでは出てこない)
const SHOW_AFTER_MS = 1500;
/// 終わってから戻るまで
const STAY_AFTER_MS = 2800;
/// 続けての作業がこれだけ続いたら休憩をすすめる・これだけ離れていたら数え直す
const SESSION_REST_MS = 50 * 60_000;
const SESSION_RESET_MS = 10 * 60_000;
const FADE_MS = 420;

/// 一言の種類と、次に同じ種類を言うまでの間
const Say = enum(u3) { praise, fail, rest, night, ai };
const say_cool_ms = [_]u64{ 10 * 60_000, 10 * 60_000, 40 * 60_000, 3 * 3600_000, 5 * 60_000 };

fn ensureTimer(app: *App) ?loop.Timer {
    if (st.timer) |t| return t;
    const t = loop.Timer.init() catch return null;
    app.loop.add(t.fd, c.EPOLLIN, app, onTimer) catch return null;
    st.timer = t;
    return t;
}

fn hasModel(app: *App) bool {
    var b: [512]u8 = undefined;
    return modelPath(app, &b) != null and st.state.load(.acquire) != .failed;
}

fn isBig(m: FrontMode) bool {
    return m == .task;
}

/// 端末・エディタの窓か(横の窓は、ほかの窓へ移ったら閉じる)
fn isCodingApp(app_id: []const u8) bool {
    var lb: [96]u8 = undefined;
    const id = std.ascii.lowerString(lb[0..@min(app_id.len, lb.len)], app_id[0..@min(app_id.len, lb.len)]);
    for ([_][]const u8{ "term", "kuraokami", "kitty", "foot", "alacritty", "ghostty", "wezterm", "zed", "code", "codium", "emacs", "neovide", "jetbrains", "sublime", "kate", "lapce", "helix" }) |k| {
        if (std.mem.indexOf(u8, id, k) != null) return true;
    }
    return false;
}

fn focusedOut(app: *App) ?*Output {
    return app.focused_output orelse (if (app.outputs.items.len > 0) app.outputs.items[0] else null);
}

/// AI のエージェントを使っているか。合図(ai begin / end)は 1 つぶんしか覚えず、ame-shell の再起動でも消えるので、
/// 動いているプロセスも見る(手前に出るか決めるときだけ。2 秒は前の答えを使う)
fn aiInUse() bool {
    if (st.ai.session or st.ai.state != .idle or st.ai.done_ms != 0) return true;
    const S = struct {
        var at_ms: u64 = 0;
        var on: bool = false;
    };
    const now = loop.nowMs();
    if (S.at_ms != 0 and now -| S.at_ms < 2000) return S.on;
    S.at_ms = now;
    S.on = false;
    var ids: [4096]u32 = undefined;
    var b: [32]u8 = undefined;
    // shortcut: node で動く CLI(gemini など)は名前が node なので、合図だけが頼り。困ったら cmdline も見る
    for (ids[0..sys.pids(&ids)]) |pid| {
        const nm = sys.procName(pid, &b) orelse continue;
        for ([_][]const u8{ "claude", "codex", "gemini", "aider", "opencode", "goose", "crush", "amp", "cursor-agent" }) |k| if (std.mem.eql(u8, nm, k)) {
            S.on = true;
            return true;
        };
    }
    return false;
}

/// いま手前に出ているべき役目(強い順)
fn wantFront(app: *App) ?FrontMode {
    if (!hasModel(app)) return null;
    if (dancing()) return null; // 踊っている間は手前のパネルを片付ける(踊り終えたら onTimer の sync で戻す)
    const now = loop.nowMs();
    const running = st.task.active and now -| st.task.start_ms >= SHOW_AFTER_MS and (stage.kind() == .terminal or !stage.busy(st.time)); // 横の窓で操作している間は、手前に出ない
    const done = st.task.done_ms != 0 and now -| st.task.done_ms < STAY_AFTER_MS;
    const m: FrontMode = if (running or done) .task else if (st.talk.until_ms > now) .talk else return null;
    return if (aiInUse()) null else m; // AI を使っている間は邪魔になるので、窓の後ろ(壁紙の上)で作業する
}

/// 出す・消す・役目を替える。最後に、次に何かが変わる時刻にタイマーを合わせる
fn sync(app: *App) void {
    const now = loop.nowMs();
    const want = wantFront(app);
    if (want) |m| {
        st.closing_ms = 0;
        if (st.mode) |cur| if (st.desk != null and isBig(cur) != isBig(m)) closeFront(app);
        if (st.desk == null) openFront(app, m) else st.mode = m;
    } else if (st.desk != null and st.closing_ms == 0) {
        st.closing_ms = now;
        if (st.desk) |s| s.schedule();
    }
    if (st.closing_ms != 0 and now -| st.closing_ms >= FADE_MS) {
        closeFront(app);
        st.closing_ms = 0;
        if (st.task.done_ms != 0 and now -| st.task.done_ms >= STAY_AFTER_MS) st.task.done_ms = 0;
    }
    reschedule(app);
}

fn reschedule(app: *App) void {
    const now = loop.nowMs();
    var next: u64 = std.math.maxInt(u64);
    const Add = struct {
        fn at(n: *u64, t: u64, cur: u64) void {
            if (t > cur and t < n.*) n.* = t;
        }
    };
    if (st.task.active) Add.at(&next, st.task.start_ms + SHOW_AFTER_MS, now);
    if (st.task.done_ms != 0) Add.at(&next, st.task.done_ms + STAY_AFTER_MS, now);
    if (st.ai.done_ms != 0) Add.at(&next, st.ai.done_ms + STAY_AFTER_MS, now);
    Add.at(&next, st.talk.until_ms, now);
    if (app.cfg.char_chatter and st.act.active and st.act.session_ms != 0) Add.at(&next, st.act.session_ms + SESSION_REST_MS, now);
    if (st.closing_ms != 0) Add.at(&next, st.closing_ms + FADE_MS, now);
    Add.at(&next, st.notify_at_ms, now);
    Add.at(&next, st.power_at_ms, now);
    const t = ensureTimer(app) orelse return;
    if (next == std.math.maxInt(u64)) t.disarm() else t.arm(@max(1, next - now), 0);
}

fn onTimer(ctx: *anyopaque, _: c_int, _: u32) void {
    const app: *App = @ptrCast(@alignCast(ctx));
    if (st.timer) |t| t.ack();
    const now = loop.nowMs();
    if (st.power_at_ms != 0 and now >= st.power_at_ms) {
        st.power_at_ms = 0;
        @import("intro.zig").close(app, if (st.power_action == .reboot) .reboot else .poweroff);
    }
    // 遅れて出す通知(失敗のとき: 攻撃して打ち払ってから)
    if (st.notify_at_ms != 0 and now >= st.notify_at_ms) {
        st.notify_at_ms = 0;
        app.notifs.post(who(), st.notify_sum[0..st.notify_sum_len], st.notify_body[0..st.notify_body_len], 0);
    }
    // 長く続けて作業している: 休憩をすすめる
    if (app.cfg.char_chatter and st.act.active and st.act.session_ms != 0 and now -| st.act.session_ms >= SESSION_REST_MS) {
        st.act.session_ms = now;
        say(app, .rest, "ずいぶん続けていますね。少し、目を休めませんか。");
    }
    sync(app);
}

fn who() []const u8 {
    return if (st.loaded) |l| l.model.name else "SeoritsuOS";
}

/// 短い一言をパネルに出す(種類ごとに間をあけ、連発しない)
fn say(app: *App, kind: Say, text: []const u8) void {
    if (!app.cfg.char_chatter or !hasModel(app)) return;
    const now = loop.nowMs();
    const k = @intFromEnum(kind);
    if (st.talk.last[k] != 0 and now -| st.talk.last[k] < say_cool_ms[k]) return;
    st.talk.last[k] = now;
    st.talk.len = @min(text.len, st.talk.text.len);
    @memcpy(st.talk.text[0..st.talk.len], text[0..st.talk.len]);
    st.talk.until_ms = now + 7000;
}

fn copyLabel(dst: []u8, src: []const u8) usize {
    var n = @min(src.len, dst.len);
    // UTF-8 の途中で切らない
    while (n > 0 and n < src.len and (src[n] & 0xC0) == 0x80) n -= 1;
    @memcpy(dst[0..n], src[0..n]);
    return n;
}

/// ame-ctl character task begin <何をしているか>
/// 端末・エディタの操作を、裏(壁紙の上)で見せる: キャラクターの横に擬似的なファイルマネージャー・エディタを開き、
/// 指(ペン)で操作する(stage.zig)。cwd: 端末の今のフォルダ(分からなければ null。そのときは何もしない)
pub fn act(app: *App, cwd: ?[]const u8, line: []const u8) void {
    st.app = app;
    if (!hasModel(app) or st.loaded == null or st.desk != null) return;
    if (st.gest == .strike or st.gest == .peek or motionOn()) return; // 打ち払う・覗き込む・踊る途中は邪魔しない(ピアノは片付けて窓へ)
    if (!stage.begin(ach.shellact.classify(line), cwd orelse return, line, st.time, drumOk() and st == &st_main)) return;
    st.walking = false;
    st.stride = 0;
    startGesture(.operate, st.time);
    sync(app); // 手前のパネルを出し直す・閉じる
    for (app.outputs.items) |o| if (o.wall) |w| w.characterChanged();
}

/// コマンドが終わった(cwd: 終わった後の端末のフォルダ。cd の行き先)。窓に結果を出してから閉じる
pub fn actEnd(app: *App, cwd: ?[]const u8, ok: bool) void {
    stage.end(cwd, ok, st.time);
    for (app.outputs.items) |o| if (o.wall) |w| w.characterChanged();
}

pub fn taskBegin(app: *App, cwd: ?[]const u8, label: []const u8) void {
    st.app = app;
    stage.shell(.cmd, label, st.time);
    act(app, cwd, label);
    if (!hasModel(app)) return; // キャラクターがいない
    st.task = .{ .active = true, .start_ms = loop.nowMs() };
    st.task.label_len = copyLabel(&st.task.label, label);
    sync(app);
}

fn hasWord(s: []const u8, words: []const []const u8) bool {
    for (words) |w| if (std.mem.indexOf(u8, s, w) != null) return true;
    return false;
}

/// ame-ctl character task end <終了コード>
/// エラー・アクシデント(コマンドの失敗・緊急の通知): 攻撃して打ち払う
pub fn accident(app: *App) void {
    if (!hasModel(app) or st.loaded == null) return;
    if (st.gest == .strike and st.time - st.gest_t < STRIKE_DUR - 0.5) return; // 続けて来たら、今の一撃で
    st.walking = false;
    startGesture(.strike, st.time);
    for (app.outputs.items) |o| if (o.wall) |w| w.characterChanged();
    if (st.desk) |s| s.schedule();
}

/// 電源を切る・再起動する前に、攻撃のしぐさを見せる。見せられないときは false(呼んだ側がすぐ実行する)
pub fn farewell(app: *App, a: @import("../platform/sys.zig").PowerAction) bool {
    if (!hasModel(app) or st.loaded == null or st.power_at_ms != 0) return false;
    st.walking = false;
    startGesture(.strike, st.time);
    for (app.outputs.items) |o| if (o.wall) |w| w.characterChanged();
    if (st.desk) |s| s.schedule();
    st.power_action = a;
    st.power_at_ms = loop.nowMs() + @as(u64, @intFromFloat(STRIKE_DUR * 1000 - 600));
    reschedule(app);
    return true;
}

pub fn taskEnd(app: *App, code: i32, cwd: ?[]const u8) void {
    actEnd(app, cwd, code == 0);
    if (st.task.active) {
        var b: [64]u8 = undefined;
        const ms = loop.nowMs() -| st.task.start_ms;
        stage.shell(if (code == 0) .ok else .err, std.fmt.bufPrint(&b, "{s} exit {d} · {d}.{d}s", .{ if (code == 0) "✓" else "✗", code, ms / 1000, ms % 1000 / 100 }) catch "", st.time);
    }
    if (!st.task.active) return;
    const now = loop.nowMs();
    st.task.active = false;
    st.task.secs = (now -| st.task.start_ms) / 1000;
    st.task.ok = code == 0;
    st.task.code = code;
    const behind = st.desk == null and now -| st.task.start_ms >= SHOW_AFTER_MS and aiInUse(); // 後ろで作業していた: 通知だけ
    if (!behind and (st.mode != .task or st.desk == null)) {
        // 短いコマンド(まだ出てきていない): 何もしない
        sync(app);
        return;
    }
    if (!behind) st.task.done_ms = now;
    const label = st.task.label[0..st.task.label_len];
    // ビルド・テストの成否には一言(パネルに出す。連発しない)
    const is_build = hasWord(label, &.{ "build", "make", "cargo", "ninja", "cmake", "gradle", "meson", "compile" });
    const is_test = hasWord(label, &.{ "test", "pytest", "jest", "vitest", "check" });
    if (st.task.ok and is_test) say(app, .praise, "テスト、全部通りました。") else if (st.task.ok and is_build) say(app, .praise, "ビルド、通りましたね。おつかれさまです。") else if (!st.task.ok and (is_build or is_test)) say(app, .fail, "……少し、つまずいたみたいです。");
    if (st.talk.until_ms > now) st.talk.until_ms = now + STAY_AFTER_MS - 200; // 終わりのパネルと一緒に消す
    const summary = if (st.task.ok) "終わりました" else "うまくいかなかったみたいです";
    var bb: [256]u8 = undefined;
    const body = if (st.task.ok)
        std.fmt.bufPrint(&bb, "{s}({d} 秒)", .{ label, st.task.secs }) catch label
    else
        std.fmt.bufPrint(&bb, "{s}(終了コード {d}・{d} 秒)", .{ label, code, st.task.secs }) catch label;
    if (st.task.ok) {
        app.notifs.post(who(), summary, body, 0);
    } else {
        // 失敗: 攻撃して打ち払ってから知らせる
        accident(app);
        st.notify_sum_len = copyLabel(&st.notify_sum, summary);
        st.notify_body_len = copyLabel(&st.notify_body, body);
        st.notify_at_ms = now + 1500;
    }
    sync(app);
}

/// ame-ctl character ai begin [名前] | think | ask | done | end(Claude Code のフック・zsh から)
pub fn aiEvent(app: *App, ev_in: []const u8, name_in: []const u8) bool {
    st.app = app;
    const now = loop.nowMs();
    const eq = std.mem.eql;
    // tool: Claude Code の PreToolUse(標準入力の JSON を ame-ctl が付ける)。実行するもの(コマンド・ファイル)を
    // AI の端末へペンで書き、シェルの窓にも残す。あとは think と同じ
    const is_tool = eq(u8, ev_in, "tool");
    const ev = if (is_tool) "think" else ev_in;
    const name = if (is_tool) "" else name_in;
    var tb: [160]u8 = undefined;
    const tool_line = if (is_tool) stage.toolLine(name_in, &tb) else null;
    defer if (tool_line) |line| {
        stage.shell(.info, line, st.time);
        if (stage.kind() == .terminal and stage.active(st.time) and !stage.monitoring()) stage.run(line, "", st.time);
    };
    if (eq(u8, ev, "begin")) {
        st.ai.session = true;
        st.ai.name_len = copyLabel(&st.ai.name, if (name.len > 0) name else "Claude Code");
        // フックが無いときは、開いている間ずっと作業とみなす
        if (!st.ai.hooks) {
            st.ai.state = .think;
            st.ai.since_ms = now;
        }
    } else if (eq(u8, ev, "think")) {
        st.ai.hooks = true;
        if (st.ai.name_len == 0) st.ai.name_len = copyLabel(&st.ai.name, if (name.len > 0) name else "Claude Code");
        if (st.ai.state != .think) {
            st.ai.state = .think;
            st.ai.since_ms = now;
        }
        st.ai.done_ms = 0;
    } else if (eq(u8, ev, "ask")) {
        st.ai.hooks = true;
        // 裏にいると気づけないので、通知でも知らせる
        if (st.ai.state != .ask) app.notifs.post(who(), "確認を待っています", st.ai.name[0..st.ai.name_len], 0);
        st.ai.state = .ask;
        st.ai.since_ms = now;
        st.poke_until_ms = now + 3500; // 伴侶がこちらを突いて知らせる
    } else if (eq(u8, ev, "done") or eq(u8, ev, "end")) {
        if (st.ai.state != .idle) st.ai.done_ms = now;
        st.ai.state = .idle;
        if (eq(u8, ev, "end")) {
            st.ai.session = false;
            st.ai.hooks = false;
        }
    } else return false;
    if (st.ai.name_len == 0) st.ai.name_len = copyLabel(&st.ai.name, "Claude Code");
    sync(app);
    for (app.outputs.items) |o| if (o.wall) |w| w.characterChanged();
    return true;
}

// ---- 入力が続いているか(ext-idle-notify-v1): 5 秒入力が無いと idled、また入力があると resumed ----

const idle_listener = c.struct_ext_idle_notification_v1_listener{ .idled = onIdled, .resumed = onResumed };

pub fn watchActivity(app: *App) void {
    const n = app.idle_notifier orelse return;
    const seat = app.seat orelse return;
    const notif = c.ext_idle_notifier_v1_get_idle_notification(n, 5000, seat) orelse return;
    _ = c.ext_idle_notification_v1_add_listener(notif, &idle_listener, app);
    st.app = app;
    // 起動した時点では入力が続いているとみなす
    st.act = .{ .active = true, .session_ms = loop.nowMs() };
}

fn onIdled(data: ?*anyopaque, _: ?*c.struct_ext_idle_notification_v1) callconv(.C) void {
    const app: *App = @ptrCast(@alignCast(data orelse return));
    st.act.active = false;
    st.act.idle_since_ms = loop.nowMs() -| 5000;
    sync(app);
}

fn onResumed(data: ?*anyopaque, _: ?*c.struct_ext_idle_notification_v1) callconv(.C) void {
    const app: *App = @ptrCast(@alignCast(data orelse return));
    const now = loop.nowMs();
    // 1 分より長く離れていたら、戻ってきたところを覗き込む
    if (st.act.idle_since_ms != 0 and !st.act.active and now -| st.act.idle_since_ms > 60_000) st.peek_pending = true;
    if (st.act.session_ms == 0 or now -| st.act.idle_since_ms > SESSION_RESET_MS) st.act.session_ms = now;
    st.act.active = true;
    focusChanged(app);
    // 夜更け(0〜4 時)に戻ってきた
    var tt: c.time_t = c.time(null);
    var tm: c.struct_tm = undefined;
    if (c.localtime_r(&tt, &tm) != null and tm.tm_hour < 4) say(app, .night, "夜も更けてきました。無理はしないでくださいね。");
    sync(app);
}

/// 前面の窓が変わった(WM から)・入力が戻った
pub fn focusChanged(app: *App) void {
    // 横の窓は、端末・エディタ以外の窓へ移ったら閉じる(他の作業を始めた)
    if (stage.active(st.time) and stage.kind() != .terminal) if (app.wm) |w| if (focusedOut(app)) |o| if (w.focusedRectOn(o)) |fr| if (!isCodingApp(fr.app_id)) {
        stage.close(st.time);
        for (app.outputs.items) |op| if (op.wall) |wl| wl.characterChanged();
    };
}

// ---- 手前のサーフェス ----

fn openFront(app: *App, m: FrontMode) void {
    if (st.desk != null) return;
    const out = focusedOut(app) orelse return;
    const sz = out.logicalSize();
    var w: u32 = undefined;
    var h: u32 = undefined;
    const anchor: u32 = c.ZWLR_LAYER_SURFACE_V1_ANCHOR_BOTTOM | c.ZWLR_LAYER_SURFACE_V1_ANCHOR_RIGHT;
    var margin: [4]i32 = .{ 0, 18, 18, 0 };
    if (isBig(m)) {
        w = @max(420, sz[0] * 32 / 100);
        h = @max(420, sz[1] * 62 / 100);
    } else {
        w = 250;
        h = @min(480, @max(300, sz[1] * 50 / 100));
        margin = .{ 0, 24, 24, 0 };
    }
    const s = Surface.createLayer(app, .{ .ctx = st, .draw = frontDraw }, .{
        .layer = c.ZWLR_LAYER_SHELL_V1_LAYER_TOP,
        .anchor = anchor,
        .width = w,
        .height = h,
        .margin = margin,
        .namespace = "ame-character",
        .output = out.wl,
    }) catch return;
    s.output = out;
    s.setInputRect(0, 0, 0, 0); // クリックは下の窓へ
    s.schedule();
    st.desk = s;
    st.desk_out = out;
    st.mode = m;
    st.front_t0 = loop.nowMs();
    st.walking = false;
    st.gest = .none;
    // 壁紙の上のキャラクターは描かない(同じ人が 2 人にならないように)
    if (out.wall) |wl| wl.characterChanged();
}

fn closeFront(app: *App) void {
    _ = app;
    const s = st.desk orelse return;
    for (&st.fbos) |*f| if (f.key == @as(*const anyopaque, s)) freeFbo(f);
    s.destroy();
    st.desk = null;
    st.mode = null;
    if (st.desk_out) |o| if (o.wall) |wl| wl.characterChanged();
    st.desk_out = null;
}

fn frontDraw(_: *anyopaque, s: *Surface, cv: *gfx.Canvas, _: f32) bool {
    const app = st.app orelse return false;
    if (!ensureReady(app)) return st.state.load(.acquire) != .failed;
    const m = st.mode orelse return false;
    const dt = tick();
    const now = loop.nowMs();
    const sc: i32 = @max(s.scale, 1);
    const pw: c_int = @intCast(@as(i32, @intCast(s.width)) * sc);
    const ph: c_int = @intCast(@as(i32, @intCast(s.height)) * sc);
    var cam = if (isBig(m)) camera(pw, ph, 0.95, if (m == .task and drumOk()) 0 else 0.1, -0.93) else camera(pw, ph, 0.92, 0, -0.93);
    if (m == .task) peekZoom(&cam);
    behave(dt, st.time, st.hi[1] - st.lo[1], 0, 0, null, false, m);
    // 出てくる・戻るときは、ふわっと
    var alpha = std.math.clamp(@as(f32, @floatFromInt(now -| st.front_t0)) / 350, 0, 1);
    if (st.closing_ms != 0) alpha = @min(alpha, 1 - std.math.clamp(@as(f32, @floatFromInt(now -| st.closing_ms)) / FADE_MS, 0, 1));
    render(app, s, pw, ph, cam, rot(0, st.facing, 0), alpha);
    panel(app, s, cv, cam, alpha, m);
    return true;
}

/// パネル: 頭の上に浮かぶ光るガラス。役目ごとに中身を変える
fn panel(app: *App, s: *Surface, cv: *gfx.Canvas, cam: Cam, alpha: f32, m: FrontMode) void {
    const now = loop.nowMs();
    const talking = st.talk.until_ms > now and st.talk.len > 0;
    const talk = st.talk.text[0..st.talk.len];
    var title: []const u8 = "";
    var status: []const u8 = "";
    var tb: [96]u8 = undefined;
    var acc = theme.accent(app);
    var full = false;
    switch (m) {
        .task => {
            const done = st.task.done_ms != 0;
            const label = st.task.label[0..st.task.label_len];
            title = if (label.len > 0) label else "作業中";
            const secs = if (done) st.task.secs else (now -| st.task.start_ms) / 1000;
            if (done) acc = if (st.task.ok) anim.Color.hex(0x5ee6a0) else anim.Color.hex(0xff6b6b);
            full = done;
            status = if (talking) talk else if (!done)
                std.fmt.bufPrint(&tb, "作業中… {d}:{d:0>2}", .{ secs / 60, secs % 60 }) catch ""
            else if (st.task.ok)
                std.fmt.bufPrint(&tb, "完了 {d}:{d:0>2}", .{ secs / 60, secs % 60 }) catch ""
            else
                std.fmt.bufPrint(&tb, "失敗(終了コード {d})", .{st.task.code}) catch "";
        },
        .talk => {
            if (!talking) return;
            title = talk;
            full = true;
        },
    }
    const W: f32 = @floatFromInt(s.width);
    const Hs: f32 = @floatFromInt(s.height);
    // 頭の上(今の姿勢の頭の骨)に浮かべる
    const H = st.hi[1] - st.lo[1];
    const head = bonePos(st.bn.head) orelse [3]f32{ 0, st.lo[1] + H * 0.85, 0 };
    const q = xform(mul(cam.vp, rot(0, st.facing, 0)), .{ head[0], head[1] + H * 0.1, head[2] });
    const cx = (q[0] / q[3] * 0.5 + 0.5) * W;
    const cy = (0.5 - q[1] / q[3] * 0.5) * Hs;
    const big = isBig(m);
    const pw2 = if (big) W * 0.7 else W * 0.94;
    const ph2: f32 = if (status.len > 0) 62 else 44;
    const x = std.math.clamp(cx - pw2 * 0.5, 6, W - pw2 - 6);
    const y = std.math.clamp(cy - ph2, 8, Hs - ph2 - 8);
    cv.save();
    cv.opacity(alpha);
    var g = theme.glassStrong(app);
    g.rim = acc.alpha(0.9);
    cv.shadow(x, y + 6, pw2, ph2, 14, 18, anim.Color.hex(0x000000).alpha(0.35));
    cv.glass(x, y, pw2, ph2, 14, g);
    cv.rect(x, y, pw2, ph2, 14, acc.alpha(0.10));
    const fs: f32 = if (big) 14 else 13;
    _ = cv.text(x + 14, y + 24, fs, theme.text(app), title, .{ .bold = true, .max_w = pw2 - 28 });
    if (status.len > 0) _ = cv.text(x + 14, y + 46, 12, acc, status, .{ .max_w = pw2 - 28 });
    // 動く光(作業中)・満ちた線(終わった)
    const bar_y = y + ph2 - 6;
    cv.rect(x + 12, bar_y, pw2 - 24, 2, 1, acc.alpha(0.18));
    if (full) {
        cv.rect(x + 12, bar_y, pw2 - 24, 2, 1, acc.alpha(0.9));
    } else {
        const p = @mod(st.time * 0.6, 1.0);
        cv.rect(x + 12 + (pw2 - 24) * p * 0.75, bar_y, (pw2 - 24) * 0.25, 2, 1, acc.alpha(0.9));
    }
    cv.restore();
}

// ---- 壁紙の上の彼女へのクリック・ホバー(頻度は低めに) ----

pub fn pointerEvent(app: *App, out: *const Output, kind: surface.PointerKind, x: f32, y: f32) void {
    if (kind == .press and st.hit_out == out) {
        const b = st.stop_btn;
        if (b[2] > 0 and x >= b[0] and x <= b[0] + b[2] and y >= b[1] and y <= b[1] + b[3]) {
            stopMotion();
            for (app.outputs.items) |o| if (o.wall) |w| w.characterChanged();
            sync(app); // 片付けていたパネルを戻す
            return;
        }
    }
    if (!app.cfg.char_interact or st.hit_out != out or st.desk != null) return;
    const h = st.hit;
    const inside = kind != .leave and x >= h[0] and x <= h[0] + h[2] and y >= h[1] and y <= h[1] + h[3];
    const now = loop.nowMs();
    switch (kind) {
        .press => if (inside and now -| st.last_bow_ms > 12_000 and st.gest != .bow) {
            // 軽く会釈する(歩いていたら止まって)
            st.last_bow_ms = now;
            st.walking = false;
            startGesture(.bow, st.time);
            st.idle_until = st.time + 5;
        },
        .motion => if (inside) {
            if (st.hover_since_ms == 0) st.hover_since_ms = now;
            if (now -| st.hover_since_ms > 1200 and now -| st.last_hover_ms > 25_000) {
                // 見つめられていることに気づいて、首をかしげる
                st.last_hover_ms = now;
                st.tilt_to = if (st.rng.random().boolean()) 0.16 else -0.16;
                st.tilt_at = st.time + 2.5;
            }
        } else {
            st.hover_since_ms = 0;
        },
        else => {},
    }
}

/// 歩く向き (dx, dz) へ体を向ける角度(0 = こちら向き・-π/2 = 右・±π = 背中)
fn walkFacing(dx: f32, dz: f32) f32 {
    return -std.math.atan2(dx, -dz); // - z がこちら(カメラ)の方
}

fn startGesture(g: Gesture, t: f32) void {
    st.gest = g;
    st.gest_t = t;
    if (g == .gaze) st.gaze_dir = if (st.rng.random().boolean()) 1 else -1;
    if (g == .float) st.float_from = st.facing;
    st.gest_dur = switch (g) {
        .none => 0,
        .butterfly => 7,
        .chest => 4.5,
        .clasp => 7,
        .reach => 4,
        .sit => 11,
        .bow => 2.2,
        .gaze => 10,
        .cheek => 5.5,
        .float => 14,
        .peek => PEEK_DUR,
        .feel => FEEL_DUR,
        .strike => STRIKE_DUR,
        .operate => 600, // 窓が閉じたら終える(behave)
    };
}

/// ame-ctl character drum [spin|press|flip]: 筒を 1 分出す・すぐにその操作をする(モーションの間は出さない)
pub fn showDrum(op: []const u8) bool {
    if (!drumOk() or motionOn()) return false;
    if (std.meta.stringToEnum(lib.drum.Op, op)) |o| {
        drum.request(o);
        return drum.visible();
    }
    st.walking = false;
    stage.monitor("kernel", 60, st.time);
    startGesture(.operate, st.time);
    for (if (st.app) |a| a.outputs.items else &.{}) |o| if (o.wall) |w| w.characterChanged();
    return true;
}

/// ame-ctl character event …: 出来事を偽って送る(試す)。tag 3 | window Zed [タグ] | close [タグ] | spawn zig [数] | load high | load build
pub fn drumEvent(args: []const u8) bool {
    if (!drum.visible()) return false;
    var it = std.mem.tokenizeScalar(u8, args, ' ');
    const kind = std.meta.stringToEnum(enum { tag, window, close, spawn, load }, it.next() orelse return false) orelse return false;
    const word = it.next() orelse "";
    const here: u32 = if (st.app) |a| (if (focusedOut(a)) |o| o.focused_tags else 1) else 1;
    const num = std.fmt.parseInt(u32, if (kind == .tag or kind == .close) word else it.next() orelse "", 10) catch 0;
    const mask = if (num >= 1 and num <= 9) @as(u32, 1) << @intCast(num - 1) else here;
    switch (kind) {
        .tag => drum.event(.{ .tag = drum.tagOf(mask) orelse 0 }),
        .window, .close => drum.window(word, mask, kind == .window),
        .spawn => drum.event(.{ .spawn = .{ .n = @max(num, 1), .name = word, .tag = drum.tagOf(here) orelse 0 } }),
        .load => drum.request(if (std.mem.eql(u8, word, "build")) .open else .calm), // 負荷は毎秒本物の値が届くので、動きを直に頼む
    }
    return true;
}

/// ame-ctl character gesture <butterfly|chest|clasp|reach|sit>: すぐにそのしぐさをする(試す・ほかの道具から使う)
pub fn gesture(name: []const u8) bool {
    const g = std.meta.stringToEnum(Gesture, name) orelse return false;
    if (g == .peek) {
        st.peek_pending = true; // 真ん中へ歩いてから
        for (if (st.app) |a| a.outputs.items else &.{}) |o| if (o.wall) |w| w.characterChanged();
        return true;
    }
    st.walking = false;
    st.stride = 0;
    startGesture(g, st.time);
    for (if (st.app) |a| a.outputs.items else &.{}) |o| if (o.wall) |w| w.characterChanged();
    return true;
}

// ---------------------------------------------------------------------------
// 性格: キャラクターごとに動きを変える(歩く速さ・歩幅・立ち止まる長さ・しぐさの好みと間・姿勢・首の動き)
// ---------------------------------------------------------------------------

pub const Persona = enum(u8) { calm, lively, cool, elegant, quiet };
pub const persona_label = [_][]const u8{ "おっとり", "元気", "クール", "上品", "静か" };

const Traits = struct {
    /// 歩く速さ(倍率)と一歩の長さ(体の高さに対して)
    walk: f32,
    step: f32,
    /// 立ち止まる長さ(最短, ばらつき。秒)
    idle: [2]f32,
    /// しぐさの間(最短, ばらつき。秒)と、しぐさの好み(butterfly, chest, clasp, reach, sit, gaze, cheek, float)
    gest_gap: [2]f32,
    weights: [10]f32,
    /// 胸を張る(+)・猫背(-)、ふだんの顔の向き(+ で上)
    chest: f32,
    head: f32,
    /// 首をかしげる割合、見回す間の倍率、歩くときの弾み
    tilt: f32,
    glance: f32,
    bounce: f32,
};

const traits = [_]Traits{
    // おっとり: ゆっくり歩き、長く立ち止まる。指先を見つめる・椅子に腰かけるのが好き。よく首をかしげる
    .{ .walk = 0.72, .step = 0.27, .idle = .{ 7, 10 }, .gest_gap = .{ 6, 9 }, .weights = .{ 3, 2, 1, 0.4, 2.6, 1, 1.2, 1, 1.4, 1.2 }, .chest = -0.025, .head = -0.05, .tilt = 0.6, .glance = 1.4, .bounce = 0.8 },
    // 元気: 速く大きな歩幅で、すぐ次へ。手を高く上げるのが好き。よく見回し、弾んで歩く
    .{ .walk = 1.45, .step = 0.34, .idle = .{ 2, 4 }, .gest_gap = .{ 5, 7 }, .weights = .{ 1, 0.5, 0.6, 3, 1.4, 0.6, 0.4, 0.8, 1.8, 0.6 }, .chest = 0.03, .head = 0.04, .tilt = 0.35, .glance = 0.55, .bounce = 1.6 },
    // クール: 胸を張ってまっすぐ。しぐさは少なく、両手を前で重ねるくらい。首はかしげない
    .{ .walk = 1.0, .step = 0.32, .idle = .{ 5, 9 }, .gest_gap = .{ 15, 15 }, .weights = .{ 0.4, 1, 3, 0.4, 0.2, 1.5, 0.2, 0.3, 0.5, 0.8 }, .chest = 0.05, .head = 0, .tilt = 0.08, .glance = 1.7, .bounce = 0.55 },
    // 上品: 小さな歩幅でしとやかに。両手を重ねる・指先を見つめる・胸に手
    .{ .walk = 0.85, .step = 0.25, .idle = .{ 4, 8 }, .gest_gap = .{ 8, 11 }, .weights = .{ 2.5, 2, 2.5, 0.8, 0.8, 1, 1.4, 0.6, 1.6, 1.4 }, .chest = 0.035, .head = -0.03, .tilt = 0.4, .glance = 1.0, .bounce = 0.7 },
    // 静か: 騒がない観察者。浮いて滑るように、潮の満ち引きのような加減速で動く。指先を見つめる・両手を重ねる。よくこちらを見ている
    .{ .walk = 0.62, .step = 0.3, .idle = .{ 7, 9 }, .gest_gap = .{ 9, 10 }, .weights = .{ 3, 1.5, 2, 0.3, 1.2, 2.6, 1.8, 2.4, 1.6, 2.2 }, .chest = 0.02, .head = -0.02, .tilt = 0.45, .glance = 1.3, .bounce = 0.5 },
};

fn tr() *const Traits {
    return &traits[@intFromEnum(st.persona)];
}

fn pickGesture(x: f32) Gesture {
    const w = tr().weights;
    var sum: f32 = 0;
    for (w) |v| sum += v;
    var acc: f32 = 0;
    const all = [_]Gesture{ .butterfly, .chest, .clasp, .reach, .sit, .gaze, .cheek, .float, .peek, .feel };
    for (all, w) |g, v| {
        acc += v / sum;
        if (x < acc) return g;
    }
    return .clasp;
}

/// 性格の覚え書き: ~/.local/state/ame-shell/character-persona に「性格<TAB>モデルの道」の行で
fn personaFile(buf: []u8) ?[]const u8 {
    return lib.paths.stateFile(buf, "character-persona");
}

/// そのモデルの性格。決めていなければ、名前から決まった 1 つ(キャラクターごとに違う動きになるように)
/// キャラクターの根のフォルダ(characters/<名前>。.pmx が中の入れ子にあっても)。その外なら .pmx のあるフォルダ
pub fn charRoot(model: []const u8, buf: []u8) []const u8 {
    const dir = std.fs.path.dirname(model) orelse return model;
    const base = lib.paths.dataFile(buf, "characters") orelse return dir;
    if (!std.mem.startsWith(u8, dir, base) or dir.len <= base.len + 1 or dir[base.len] != (std.fs.path.sep)) return dir;
    const rest = dir[base.len + 1 ..];
    return dir[0 .. base.len + 1 + (std.mem.indexOfScalar(u8, rest, std.fs.path.sep) orelse rest.len)];
}

/// いま出しているキャラクターだけのモーションのフォルダ(characters/<名前>/motions)
pub fn ownMotions(buf: []u8) ?[]const u8 {
    if (st.path_len == 0) return null;
    var rb: [512]u8 = undefined;
    const root = charRoot(st.path[0..st.path_len], &rb);
    return std.fmt.bufPrint(buf, "{s}/motions", .{root}) catch null;
}

/// 歩きのモーション: そのキャラクターの walk フォルダ → みんなの walk(~/.local/share/ame-shell/walk)の、名前の順で最初の VMD。
/// 「全ての親」を動かさない、その場で足踏みする歩き(ファイル名の【-33】が 100 フレームで進む距離)を前提にする
fn loadGait(m: *const pmx.Model) void {
    stopGait();
    if (st.own_glide) return; // 浮いて滑るキャラクターは歩かない
    var rb: [512]u8 = undefined;
    var ob: [600]u8 = undefined;
    var sb: [512]u8 = undefined;
    var nb: [256]u8 = undefined;
    const own = std.fmt.bufPrint(&ob, "{s}/walk", .{charRoot(st.path[0..st.path_len], &rb)}) catch "";
    for ([_][]const u8{ own, lib.paths.dataFile(&sb, "walk") orelse "" }) |dir| {
        if (dir.len == 0) continue;
        const name = firstVmd(dir, &nb) orelse continue;
        var pb: [1024]u8 = undefined;
        const p = std.fmt.bufPrint(&pb, "{s}/{s}", .{ dir, name }) catch continue;
        var err: []const u8 = "";
        var g = buildMotion(m, p, null, "", &err) orelse {
            log.warn("歩きのモーション {s}: {s}", .{ p, err });
            continue;
        };
        const use = g.arena.allocator().alloc(bool, m.bone_list.len) catch {
            g.arena.deinit();
            return;
        };
        // 首・頭・目は視線のために自前のまま。足ＩＫ の下のつま先ＩＫ と、IK の鎖の骨も使う
        for (m.bone_list, use, g.track) |b, *u, tk| {
            const keep = std.mem.eql(u8, b.name, "首") or std.mem.eql(u8, b.name, "頭") or std.mem.indexOf(u8, b.name, "目") != null;
            u.* = tk >= 0 and !keep;
        }
        for (m.bone_list, 0..) |b, i| {
            const ik = b.ik orelse continue;
            if (!use[i] and b.parent >= 0 and b.parent < use.len and use[@intCast(b.parent)]) use[i] = true;
            if (use[i]) for (ik.links) |lk| if (lk.bone >= 0 and lk.bone < use.len) {
                use[@intCast(lk.bone)] = true;
            };
        }
        g.use = use;
        st.gait = g;
        st.gait_step = stepOf(name) / 100;
        // 脚の長さ(足の付け根の高さ)を、MMD の標準のモデル(およそ 10)に合わせる
        st.gait_sc = if (st.bn.legs[0]) |lg| std.math.clamp((m.bone_list[lg].pos[1] - st.lo[1]) / 10.0, 0.3, 3) else 1;
        log.info("歩きのモーション: {s}(100 フレームで {d:.0}・脚の倍率 {d:.2})", .{ name, st.gait_step * 100, st.gait_sc });
        return;
    }
}

fn stopGait() void {
    if (st.gait) |*g| g.arena.deinit();
    st.gait = null;
    st.gait_w = 0;
}

/// フォルダの中の VMD のうち、名前の順で最初のもの
fn firstVmd(dir: []const u8, buf: []u8) ?[]const u8 {
    var d = std.fs.openDirAbsolute(dir, .{ .iterate = true }) catch return null;
    defer d.close();
    var len: usize = 0;
    var it = d.iterate();
    while (it.next() catch null) |e| {
        if (e.kind == .directory or !std.ascii.endsWithIgnoreCase(e.name, ".vmd") or e.name.len > buf.len) continue;
        if (len > 0 and std.mem.order(u8, e.name, buf[0..len]) != .lt) continue;
        @memcpy(buf[0..e.name.len], e.name);
        len = e.name.len;
    }
    return if (len > 0) buf[0..len] else null;
}

/// ファイル名の【-33】(Shift_JIS のまま・UTF-8 のどちらでも)から、100 フレームで進む距離。無ければ普通の歩きの 33
fn stepOf(name: []const u8) f32 {
    const at = std.mem.indexOf(u8, name, "\x81\x79") orelse std.mem.indexOf(u8, name, "【") orelse return 33;
    var i = at + (if (name[at] == 0x81) @as(usize, 2) else "【".len);
    if (i < name.len and name[i] == '-') i += 1;
    var v: f32 = 0;
    var n: usize = 0;
    while (i < name.len and std.ascii.isDigit(name[i])) : (i += 1) {
        v = v * 10 + @as(f32, @floatFromInt(name[i] - '0'));
        n += 1;
    }
    return if (n > 0 and v > 0) v else 33;
}

test "歩きのモーションの一歩の長さをファイル名から読む" {
    try std.testing.expectEqual(@as(f32, 33), stepOf("01_\x95\x81\x92\xca\x95\xe0\x82\xab\x81\x79-33\x81\x7a.vmd"));
    try std.testing.expectEqual(@as(f32, 130), stepOf("01_普通走り【-130】.vmd"));
    try std.testing.expectEqual(@as(f32, 33), stepOf("walk.vmd"));
}

/// キャラクター固有の挙動: 根のフォルダの ame-character.conf の行(いまは「glide」= 浮いて滑る)
fn ownGlide(model: []const u8) bool {
    var rb: [512]u8 = undefined;
    var pb: [600]u8 = undefined;
    const p = std.fmt.bufPrint(&pb, "{s}/ame-character.conf", .{charRoot(model, &rb)}) catch return false;
    const data = std.fs.cwd().readFileAlloc(ca, p, 1 << 16) catch return false;
    defer ca.free(data);
    var it = std.mem.tokenizeAny(u8, data, "\r\n");
    while (it.next()) |line| if (std.mem.eql(u8, std.mem.trim(u8, line, " \t"), "glide")) return true;
    return false;
}

pub fn personaFor(model: []const u8) Persona {
    var pb: [512]u8 = undefined;
    if (personaFile(&pb)) |p| if (std.fs.cwd().readFileAlloc(ca, p, 1 << 20)) |data| {
        defer ca.free(data);
        var it = std.mem.splitScalar(u8, data, '\n');
        while (it.next()) |line| {
            const tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
            if (!std.mem.eql(u8, line[tab + 1 ..], model)) continue;
            if (std.meta.stringToEnum(Persona, line[0..tab])) |v| return v;
        }
    } else |_| {};
    // 決めていないときは名前から(「静か」より前の 4 つから。足したときに既定が変わらないように)
    return @enumFromInt(std.hash.Wyhash.hash(7, std.fs.path.basename(model)) % 4);
}

pub fn setPersona(model: []const u8, v: Persona) void {
    var pb: [512]u8 = undefined;
    const p = personaFile(&pb) orelse return;
    var out = std.ArrayList(u8).init(ca);
    defer out.deinit();
    if (std.fs.cwd().readFileAlloc(ca, p, 1 << 20)) |data| {
        defer ca.free(data);
        var it = std.mem.splitScalar(u8, data, '\n');
        while (it.next()) |line| {
            const tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
            if (std.mem.eql(u8, line[tab + 1 ..], model)) continue;
            out.appendSlice(line) catch return;
            out.append('\n') catch return;
        }
    } else |_| {}
    out.writer().print("{s}\t{s}\n", .{ @tagName(v), model }) catch return;
    if (std.fs.path.dirname(p)) |d| std.fs.cwd().makePath(d) catch {};
    const f = std.fs.cwd().createFile(p, .{ .mode = 0o600 }) catch return;
    defer f.close();
    f.writeAll(out.items) catch {};
    if (std.mem.eql(u8, st.path[0..st.path_len], model)) st.persona = v;
}

/// いま出ているモデルの道(無ければ空)
pub fn currentModel() []const u8 {
    if (st.state.load(.acquire) == .none) return "";
    return st.path[0..st.path_len];
}

// ---------------------------------------------------------------------------
// サムネイル(キャラクターを選ぶ画面に並べる): 壁紙の上で正面を向いて立っているときに 1 回だけ撮る
// ---------------------------------------------------------------------------

pub fn thumbPath(model: []const u8, buf: []u8) ?[:0]const u8 {
    const home = std.posix.getenv("HOME") orelse return null;
    const h = std.hash.Wyhash.hash(0, model);
    if (std.posix.getenv("XDG_CACHE_HOME")) |x| if (x.len > 0)
        return std.fmt.bufPrintZ(buf, "{s}/ame-shell/characters/{x:0>16}.png", .{ x, h }) catch null;
    return std.fmt.bufPrintZ(buf, "{s}/.cache/ame-shell/characters/{x:0>16}.png", .{ home, h }) catch null;
}

fn captureThumb(key: *const anyopaque) void {
    st.thumb_done = true;
    var f: ?*Fbo = null;
    for (&st.fbos) |*x| if (x.key == key) {
        f = x;
    };
    const fb = f orelse return;
    var tb: [512]u8 = undefined;
    const path = thumbPath(st.path[0..st.path_len], &tb) orelse return;
    const w: usize = @intCast(fb.w);
    const h: usize = @intCast(fb.h);
    const px = ca.alloc(u8, w * h * 4) catch return;
    defer ca.free(px);
    c.glBindFramebuffer(c.GL_READ_FRAMEBUFFER, fb.fbo);
    c.glReadPixels(0, 0, fb.w, fb.h, c.GL_RGBA, c.GL_UNSIGNED_BYTE, px.ptr);
    c.glBindFramebuffer(c.GL_FRAMEBUFFER, 0);
    // 上下を返し、乗算済みのアルファを戻す
    const img = ca.alloc(u8, w * h * 4) catch return;
    defer ca.free(img);
    for (0..h) |y| {
        const src = px[(h - 1 - y) * w * 4 ..][0 .. w * 4];
        const dst = img[y * w * 4 ..][0 .. w * 4];
        var i: usize = 0;
        while (i < w * 4) : (i += 4) {
            const a = src[i + 3];
            for (0..3) |k| dst[i + k] = if (a == 0) 0 else @intCast(@min(255, @as(u32, src[i + k]) * 255 / a));
            dst[i + 3] = a;
        }
    }
    var out = std.ArrayList(u8).init(ca);
    defer out.deinit();
    @import("../gfx/png.zig").encodeAlpha(out.writer(), img, @intCast(w), @intCast(h)) catch return;
    if (std.fs.path.dirname(path)) |d| std.fs.cwd().makePath(d) catch {};
    const file = std.fs.cwd().createFile(path, .{}) catch return;
    defer file.close();
    file.writeAll(out.items) catch {};
    log.info("サムネイルを作りました: {s}", .{path});
}

// ---------------------------------------------------------------------------
// 椅子とピアノ。体の大きさ・座った姿勢の骨の位置から置く場所を決める
// ---------------------------------------------------------------------------

const prop_vs =
    \\#version 300 es
    \\layout(location = 0) in vec3 a_pos;
    \\layout(location = 1) in vec3 a_nrm;
    \\uniform mat4 u_vp; uniform mat4 u_model;
    \\out vec3 v_n; out vec3 v_p;
    \\void main(){ vec4 wp = u_model * vec4(a_pos, 1.0); v_n = mat3(u_model) * a_nrm; v_p = wp.xyz; gl_Position = u_vp * wp; }
;
const prop_fs =
    \\#version 300 es
    \\precision highp float;
    \\in vec3 v_n; in vec3 v_p;
    \\uniform vec4 u_col; uniform float u_emit; uniform vec3 u_light; uniform vec3 u_eye;
    \\out vec4 o;
    \\void main(){
    \\  vec3 n = normalize(v_n);
    \\  vec3 V = normalize(u_eye - v_p);
    \\  float l = max(dot(n, normalize(u_light)), 0.0);
    \\  float rim = pow(1.0 - abs(dot(n, V)), 2.0);
    \\  vec3 col = u_col.rgb * (0.55 + 0.45 * l) + u_col.rgb * rim * 0.35 + u_col.rgb * u_emit;
    \\  float a = clamp(u_col.a + rim * 0.3 * (1.0 - u_col.a), 0.0, 1.0);
    \\  o = vec4(col * a, a);
    \\}
;

/// 箱の 3 つの組(椅子やピアノの本体・光る縁・白鍵)。頂点は (位置, 法線)
const Props = struct {
    verts: std.ArrayListUnmanaged(f32) = .{},
    ranges: [3][2]c.GLint = .{ .{ 0, 0 }, .{ 0, 0 }, .{ 0, 0 } },
    lo: [3]f32 = .{ 0, 0, 0 },
    hi: [3]f32 = .{ 0, 0, 0 },
};

fn addBox(p: *Props, a: [3]f32, b: [3]f32) void {
    const faces = [_]struct { n: [3]f32, q: [4][3]f32 }{
        .{ .n = .{ 1, 0, 0 }, .q = .{ .{ b[0], a[1], a[2] }, .{ b[0], b[1], a[2] }, .{ b[0], b[1], b[2] }, .{ b[0], a[1], b[2] } } },
        .{ .n = .{ -1, 0, 0 }, .q = .{ .{ a[0], a[1], a[2] }, .{ a[0], a[1], b[2] }, .{ a[0], b[1], b[2] }, .{ a[0], b[1], a[2] } } },
        .{ .n = .{ 0, 1, 0 }, .q = .{ .{ a[0], b[1], a[2] }, .{ a[0], b[1], b[2] }, .{ b[0], b[1], b[2] }, .{ b[0], b[1], a[2] } } },
        .{ .n = .{ 0, -1, 0 }, .q = .{ .{ a[0], a[1], a[2] }, .{ b[0], a[1], a[2] }, .{ b[0], a[1], b[2] }, .{ a[0], a[1], b[2] } } },
        .{ .n = .{ 0, 0, 1 }, .q = .{ .{ a[0], a[1], b[2] }, .{ b[0], a[1], b[2] }, .{ b[0], b[1], b[2] }, .{ a[0], b[1], b[2] } } },
        .{ .n = .{ 0, 0, -1 }, .q = .{ .{ a[0], a[1], a[2] }, .{ a[0], b[1], a[2] }, .{ b[0], b[1], a[2] }, .{ b[0], a[1], a[2] } } },
    };
    for (faces) |fc| for ([_]usize{ 0, 1, 2, 0, 2, 3 }) |k| {
        p.verts.appendSlice(ca, &fc.q[k]) catch return;
        p.verts.appendSlice(ca, &fc.n) catch return;
    };
    for (0..3) |k| {
        p.lo[k] = @min(p.lo[k], a[k]);
        p.hi[k] = @max(p.hi[k], b[k]);
    }
}

fn bonePos(b: ?usize) ?[3]f32 {
    const i = b orelse return null;
    const g = st.global[i];
    return .{ g[12], g[13], g[14] };
}

fn avg2(a: [2]?usize) ?[3]f32 {
    const p0 = bonePos(a[0]) orelse return null;
    const p1 = bonePos(a[1]) orelse return null;
    return .{ (p0[0] + p1[0]) / 2, (p0[1] + p1[1]) / 2, (p0[2] + p1[2]) / 2 };
}

/// 座った姿勢(pose の後)の骨の位置から、椅子かピアノを組み立てる
fn buildProps() bool {
    const H = st.hi[1] - st.lo[1];
    const hip = avg2(st.bn.legs) orelse return false;
    const knee = avg2(st.bn.knees) orelse return false;
    const wrist = avg2(st.bn.wrists) orelse return false;
    const floor = st.lo[1];
    var p = &st.props;
    p.verts.clearRetainingCapacity();
    p.lo = .{ 1e9, 1e9, 1e9 };
    p.hi = .{ -1e9, -1e9, -1e9 };
    // 座り終えたときの高さより上には上げない(腰を下ろしている途中で、座面が太ももを横切らないように)
    const seat = @min(hip[1] - H * 0.035, floor + H * st.knee_h);
    st.stl_place = null;
    if (st.piano > 0) {
        if (pianoMesh()) placePiano(p, H, hip, knee, wrist, floor, seat) else buildPiano(p, H, hip, knee, wrist, floor, seat);
        return true;
    }
    if (st == &st_main and drum.visible()) {
        buildSofa(p, H, hip, knee);
        return true;
    }
    // 椅子: 腰の下の座面・背もたれ・脚・台座
    const zb = hip[2] + H * 0.09;
    const zf = knee[2] + H * 0.05;
    const zc = (zb + zf) / 2;
    addBox(p, .{ -H * 0.12, seat - H * 0.025, zf }, .{ H * 0.12, seat, zb });
    addBox(p, .{ -H * 0.11, seat, zb }, .{ H * 0.11, seat + H * 0.27, zb + H * 0.022 });
    addBox(p, .{ -H * 0.012, floor + H * 0.015, zc - H * 0.012 }, .{ H * 0.012, seat - H * 0.025, zc + H * 0.012 });
    addBox(p, .{ -H * 0.12, floor, zc - H * 0.12 }, .{ H * 0.12, floor + H * 0.015, zc + H * 0.12 });
    const n0: c.GLint = @intCast(p.verts.items.len / 6);
    p.ranges = .{ .{ 0, n0 }, .{ n0, 0 }, .{ n0, 0 } };
    return true;
}

/// from から後の箱を、y が y0 より高いほど後ろへずらして寝かせる
fn slant(p: *Props, from: usize, y0: f32, k: f32) void {
    var i = from;
    while (i < p.verts.items.len) : (i += 6) {
        p.verts.items[i + 2] += (p.verts.items[i + 1] - y0) * k;
        p.hi[2] = @max(p.hi[2], p.verts.items[i + 2]);
    }
}

/// 浮かぶガラスのソファ: 座面・背もたれ・両脇のひじ掛け(頬杖のひじの高さ)。組: 1 = 光る縁
fn buildSofa(p: *Props, H: f32, hip: [3]f32, knee: [3]f32) void {
    const W = H * 0.155;
    const seat = hip[1] - H * 0.062;
    const zb = hip[2] + H * 0.075;
    const zf = zb + (knee[2] - zb) * 0.72;
    const arm = if (bonePos(st.bn.elbows[0])) |e| std.math.clamp(e[1] - H * 0.035, seat + H * 0.05, seat + H * 0.2) else seat + H * 0.1;
    const back = seat + H * 0.3;
    const t = H * 0.035;
    const th = H * 0.03;
    const lean = @tan(SOFA_LEAN);
    const e = H * 0.002;
    // 組 0 = ガラスの板、1 = 光る縁。座面・ひじ掛け(脚は無く、宙に浮く)・体と同じだけ寝た背もたれ
    addBox(p, .{ -W, seat - th, zf }, .{ W, seat, zb });
    addBox(p, .{ -W, seat, zf + H * 0.02 }, .{ W, seat + H * 0.032, zb }); // ももの下を埋めるクッション
    for ([_]f32{ -W - t, W }) |x| addBox(p, .{ x, arm - th, zf + H * 0.05 }, .{ x + t, arm, zb + (arm - seat) * lean });
    for ([_]f32{ -W - t * 0.6, W + t * 0.4 }) |x| addBox(p, .{ x, seat - th, zf + H * 0.05 }, .{ x + t * 0.2, arm - th, zb + (arm - seat) * lean }); // 側板
    const n0 = p.verts.items.len;
    addBox(p, .{ -W, seat, zb }, .{ W, back, zb + th * 0.6 });
    slant(p, n0, seat, lean);
    const a: c.GLint = @intCast(p.verts.items.len / 6);
    addBox(p, .{ -W, seat - e, zf - e }, .{ W, seat, zf });
    for ([_]f32{ -W, W - e }) |x| addBox(p, .{ x, seat - e, zf }, .{ x + e, seat, zb });
    for ([_]f32{ -W - t, W }) |x| {
        addBox(p, .{ x, arm, zf + H * 0.05 - e }, .{ x + t, arm + e, zf + H * 0.05 });
        for ([_]f32{ x, x + t - e }) |q| addBox(p, .{ q, arm, zf + H * 0.05 }, .{ q + e, arm + e, zb + (arm - seat) * lean });
        addBox(p, .{ x + t / 2 - e, seat - th, zf + H * 0.05 }, .{ x + t / 2 + e, arm - th, zf + H * 0.05 + e }); // 側板の前の縁
    }
    const n1 = p.verts.items.len;
    addBox(p, .{ -W, back, zb }, .{ W, back + e, zb + th * 0.6 });
    for ([_]f32{ -W, W - e }) |x| addBox(p, .{ x, seat, zb - e }, .{ x + e, back, zb });
    slant(p, n1, seat, lean);
    const b: c.GLint = @intCast(p.verts.items.len / 6);
    p.ranges = .{ .{ 0, a }, .{ a, b - a }, .{ b, 0 } };
}

/// 4 隅を持つ薄い板(両面から見える。ピアノの開いた屋根)
fn addQuad(p: *Props, q: [4][3]f32) void {
    const u = [3]f32{ q[1][0] - q[0][0], q[1][1] - q[0][1], q[1][2] - q[0][2] };
    const v = [3]f32{ q[3][0] - q[0][0], q[3][1] - q[0][1], q[3][2] - q[0][2] };
    const n = norm(cross(u, v));
    for ([_]usize{ 0, 1, 2, 0, 2, 3 }) |k| {
        p.verts.appendSlice(ca, &q[k]) catch return;
        p.verts.appendSlice(ca, &n) catch return;
    }
    for (q) |pt| for (0..3) |k| {
        p.lo[k] = @min(p.lo[k], pt[k]);
        p.hi[k] = @max(p.hi[k], pt[k]);
    };
}

/// ピアノの形を一度だけ読んで GPU へ送る(無い・読めなければ false で、箱のピアノにする)
/// shortcut: 初めて弾くときにメインのスレッドで読む(1 MB ほどで数 ms)。大きな形を使うなら読み込みのスレッドへ
fn pianoMesh() bool {
    if (st.stl_tried) return st.stl_n > 0;
    st.stl_tried = true;
    var pb: [512]u8 = undefined;
    const path = lib.paths.dataFile(&pb, "props/piano.stl") orelse return false;
    const data = std.fs.cwd().readFileAlloc(ca, path, 64 << 20) catch return false;
    defer ca.free(data);
    var m = lib.stl.parse(ca, data) catch |e| {
        log.warn("{s}: {s}", .{ path, @errorName(e) });
        return false;
    };
    defer m.deinit(ca);
    c.glGenVertexArrays(1, &st.stl_vao);
    c.glGenBuffers(1, &st.stl_vbo);
    c.glBindVertexArray(st.stl_vao);
    c.glBindBuffer(c.GL_ARRAY_BUFFER, st.stl_vbo);
    c.glBufferData(c.GL_ARRAY_BUFFER, @intCast(m.verts.len * 4), m.verts.ptr, c.GL_STATIC_DRAW);
    c.glEnableVertexAttribArray(0);
    c.glVertexAttribPointer(0, 3, c.GL_FLOAT, c.GL_FALSE, 24, null);
    c.glEnableVertexAttribArray(1);
    c.glVertexAttribPointer(1, 3, c.GL_FLOAT, c.GL_FALSE, 24, @ptrFromInt(12));
    c.glBindVertexArray(0);
    st.stl_n = @intCast(m.verts.len / 6);
    st.stl_lo = m.lo;
    st.stl_hi = m.hi;
    return true;
}

/// 腰かけを組み、ピアノの形(STL)を鍵盤が手首の下に来るように置く。
/// STL は Z が上・+X の端に鍵盤(KEY: 鍵盤の手前の縁の X, 鍵盤の中心の Y, 白鍵の上面の Z)。STL の +X → 弾く人の方(+Z)、Y → X、Z → Y
fn placePiano(p: *Props, H: f32, hip: [3]f32, knee: [3]f32, wrist: [3]f32, floor: f32, seat: f32) void {
    const zb = hip[2] + H * 0.08;
    const zf = knee[2] + H * 0.02;
    addBox(p, .{ -H * 0.17, seat - H * 0.03, zf }, .{ H * 0.17, seat, zb });
    for ([_]f32{ -H * 0.16, H * 0.14 }) |x| for ([_]f32{ zf + H * 0.005, zb - H * 0.025 }) |z|
        addBox(p, .{ x, floor, z }, .{ x + H * 0.02, seat - H * 0.03, z + H * 0.02 });
    const n0: c.GLint = @intCast(p.verts.items.len / 6);
    p.ranges = .{ .{ 0, n0 }, .{ n0, 0 }, .{ n0, 0 } };
    const KEY = [3]f32{ 491, 212, 105 };
    const ky = wrist[1] - H * 0.015;
    const kn = wrist[2] + H * 0.015;
    const s = (ky - floor) / (KEY[2] - st.stl_lo[2]);
    const pl = Mat{ 0, 0, s, 0, s, 0, 0, 0, 0, s, 0, 0, -KEY[1] * s, floor - st.stl_lo[2] * s, kn - KEY[0] * s, 1 };
    st.stl_place = pl;
    for (0..8) |ci| {
        const q = xform(pl, .{ if (ci & 1 != 0) st.stl_hi[0] else st.stl_lo[0], if (ci & 2 != 0) st.stl_hi[1] else st.stl_lo[1], if (ci & 4 != 0) st.stl_hi[2] else st.stl_lo[2] });
        for (0..3) |k| {
            p.lo[k] = @min(p.lo[k], q[k]);
            p.hi[k] = @max(p.hi[k], q[k]);
        }
    }
}

/// 腰かけとグランドピアノ。鍵盤は手首の下、本体は弾く人の前(−Z)へ伸び、高音側(−X)が丸く細る。
/// 屋根は低音側(+X)の縁を蝶番にして開く。組: 0 = 黒い本体・黒鍵、1 = 光る縁、2 = 白鍵
fn buildPiano(p: *Props, H: f32, hip: [3]f32, knee: [3]f32, wrist: [3]f32, floor: f32, seat: f32) void {
    // 腰かけ(背もたれ無し)と 4 本の脚
    const zb = hip[2] + H * 0.08;
    const zf = knee[2] + H * 0.02;
    addBox(p, .{ -H * 0.17, seat - H * 0.03, zf }, .{ H * 0.17, seat, zb });
    for ([_]f32{ -H * 0.16, H * 0.14 }) |x| for ([_]f32{ zf + H * 0.005, zb - H * 0.025 }) |z|
        addBox(p, .{ x, floor, z }, .{ x + H * 0.02, seat - H * 0.03, z + H * 0.02 });
    const kw = H * 0.4; // 鍵盤の幅の半分(88 鍵)
    const ky = wrist[1] - H * 0.035; // 白鍵の上面
    const kn = wrist[2] + H * 0.015; // 鍵盤の手前の縁
    const kf = kn - H * 0.09; // 奥の縁
    const xr = kw + H * 0.03; // 低音側のまっすぐな側板
    const wide = 2 * xr;
    const top = ky + H * 0.035; // 側板の上
    const bot = ky - H * 0.11; // 本体の底
    // 鍵盤の下の台と両脇の腕木、鍵盤の奥の蓋
    addBox(p, .{ -xr, ky - H * 0.07, kf }, .{ xr, ky - H * 0.012, kn + H * 0.01 });
    addBox(p, .{ -xr, ky - H * 0.012, kf }, .{ -kw, ky + H * 0.02, kn + H * 0.01 });
    addBox(p, .{ kw, ky - H * 0.012, kf }, .{ xr, ky + H * 0.02, kn + H * 0.01 });
    addBox(p, .{ -kw, ky - H * 0.012, kf - H * 0.05 }, .{ kw, ky + H * 0.022, kf });
    // 本体: 前から後ろへ薄切りにして、高音側を細らせる(曲がった側板の代わり)
    const L = H * 1.0;
    const z0 = kf - H * 0.05;
    const N = 12;
    const W = struct {
        fn at(s: f32) f32 {
            return if (s < 0.25) 1 else 1 - 0.62 * std.math.pow(f32, (s - 0.25) / 0.75, 1.4);
        }
    }.at;
    for (0..N) |i| {
        const s0 = @as(f32, @floatFromInt(i)) / N;
        const s1 = @as(f32, @floatFromInt(i + 1)) / N;
        addBox(p, .{ xr - wide * W((s0 + s1) / 2), bot, z0 - s1 * L }, .{ xr, top, z0 - s0 * L });
    }
    // 屋根の突っかい棒と、開いた屋根(低音側の縁から高音側へ持ち上げる)
    const ang: f32 = 0.55;
    const r_stick = wide * W(0.55) * 0.85;
    const zs = z0 - 0.55 * L;
    addBox(p, .{ xr - r_stick * @cos(ang) - H * 0.006, top, zs - H * 0.006 }, .{ xr - r_stick * @cos(ang) + H * 0.006, top + r_stick * @sin(ang), zs + H * 0.006 });
    for (0..N) |i| {
        const s0 = @as(f32, @floatFromInt(i)) / N;
        const s1 = @as(f32, @floatFromInt(i + 1)) / N;
        const r0 = wide * W(s0);
        const r1 = wide * W(s1);
        const za = z0 - s0 * L;
        const zb2 = z0 - s1 * L;
        addQuad(p, .{
            .{ xr, top + H * 0.004, za },
            .{ xr - r0 * @cos(ang), top + H * 0.004 + r0 * @sin(ang), za },
            .{ xr - r1 * @cos(ang), top + H * 0.004 + r1 * @sin(ang), zb2 },
            .{ xr, top + H * 0.004, zb2 },
        });
    }
    // 譜面台・3 本の脚・ペダルの柱とペダル
    addBox(p, .{ -H * 0.2, ky + H * 0.025, kf - H * 0.045 }, .{ H * 0.2, ky + H * 0.14, kf - H * 0.035 });
    const legs = [_][2]f32{ .{ xr - H * 0.05, z0 - H * 0.05 }, .{ -xr + H * 0.02, z0 - H * 0.05 }, .{ xr - wide * W(0.9) * 0.5, z0 - 0.88 * L } };
    for (legs) |lg| addBox(p, .{ lg[0] - H * 0.016, floor, lg[1] - H * 0.016 }, .{ lg[0] + H * 0.016, bot, lg[1] + H * 0.016 });
    addBox(p, .{ -H * 0.018, floor + H * 0.02, kf - H * 0.025 }, .{ H * 0.018, ky - H * 0.07, kf - H * 0.01 });
    addBox(p, .{ -H * 0.05, floor + H * 0.012, kf - H * 0.025 }, .{ H * 0.05, floor + H * 0.022, kf + H * 0.03 });
    // 黒鍵(A0 から。白鍵 52 本のうち A・C・D・F・G の後ろに 1 本)と、白鍵の継ぎ目
    const ww = 2 * kw / 52;
    for (0..52) |i| {
        const xb = kw - @as(f32, @floatFromInt(i + 1)) * ww;
        if (i < 51) addBox(p, .{ xb - ww * 0.04, ky, kf }, .{ xb + ww * 0.04, ky + H * 0.0008, kn });
        const has_black = switch (i % 7) {
            0, 2, 3, 5, 6 => true,
            else => false,
        };
        if (has_black and i < 51) addBox(p, .{ xb - ww * 0.3, ky, kf }, .{ xb + ww * 0.3, ky + H * 0.012, kf + H * 0.055 });
    }
    const n0: c.GLint = @intCast(p.verts.items.len / 6);
    // 光る縁(鍵盤の手前の台の縁)
    addBox(p, .{ -xr, ky - H * 0.02, kn + H * 0.01 }, .{ xr, ky - H * 0.014, kn + H * 0.013 });
    const n1: c.GLint = @intCast(p.verts.items.len / 6);
    addBox(p, .{ -kw, ky - H * 0.012, kf }, .{ kw, ky, kn });
    const n2: c.GLint = @intCast(p.verts.items.len / 6);
    p.ranges = .{ .{ 0, n0 }, .{ n0, n1 - n0 }, .{ n1, n2 - n1 } };
}

/// 0: 椅子・ピアノ(体より先に)、1: ピアノの光る縁(体の後に。奥行きは書かない)
fn drawProps(which: u2, vp: Mat, model: Mat, eye: [3]f32) void {
    const sofa = st.piano <= 0 and st == &st_main and drum.visible();
    const a = std.math.clamp(if (which == 0) st.chair * @as(f32, if (sofa) 0.42 else 1) else if (sofa) st.chair else st.piano, 0, 1);
    if (a < 0.01 or st.props.verts.items.len == 0) return;
    if (st.prop_prog == 0 and !gfxInit()) return;
    const P = st.prop_prog;
    c.glUseProgram(P);
    c.glBindVertexArray(st.prop_vao);
    if (which == 0) {
        c.glBindBuffer(c.GL_ARRAY_BUFFER, st.prop_vbo);
        c.glBufferData(c.GL_ARRAY_BUFFER, @intCast(st.props.verts.items.len * 4), st.props.verts.items.ptr, c.GL_STREAM_DRAW);
    }
    c.glUniformMatrix4fv(c.glGetUniformLocation(P, "u_vp"), 1, c.GL_FALSE, &vp);
    c.glUniformMatrix4fv(c.glGetUniformLocation(P, "u_model"), 1, c.GL_FALSE, &model);
    c.glUniform3f(c.glGetUniformLocation(P, "u_light"), -0.35, 0.75, -0.6);
    c.glUniform3f(c.glGetUniformLocation(P, "u_eye"), eye[0], eye[1], eye[2]);
    const u_col = c.glGetUniformLocation(P, "u_col");
    const u_emit = c.glGetUniformLocation(P, "u_emit");
    const acc = if (st.app) |app| theme.accent(app) else anim.Color.hex(0x8ab4ff);
    const r = st.props.ranges;
    if (which == 0) {
        c.glUniform4f(u_col, 0.17, 0.19, 0.26, a);
        c.glUniform1f(u_emit, 0);
        c.glDrawArrays(c.GL_TRIANGLES, r[0][0], r[0][1]);
        c.glUniform4f(u_col, 0.93, 0.93, 0.9, a);
        c.glDrawArrays(c.GL_TRIANGLES, r[2][0], r[2][1]);
        if (st.stl_place) |pl| {
            // ピアノの形: 銀を帯びた白に、ほのかな青い光
            const pm = mul(model, pl);
            c.glUniformMatrix4fv(c.glGetUniformLocation(P, "u_model"), 1, c.GL_FALSE, &pm);
            c.glUniform4f(u_col, 0.8 + acc.r * 0.05, 0.85 + acc.g * 0.05, 0.95, a);
            c.glUniform1f(u_emit, 0.06);
            c.glBindVertexArray(st.stl_vao);
            c.glDrawArrays(c.GL_TRIANGLES, 0, st.stl_n);
        }
    } else {
        c.glDepthMask(c.GL_FALSE);
        c.glUniform4f(u_col, acc.r, acc.g, acc.b, 0.75 * a);
        c.glUniform1f(u_emit, 1.2);
        c.glDrawArrays(c.GL_TRIANGLES, r[1][0], r[1][1]);
        c.glDepthMask(c.GL_TRUE);
    }
    c.glBindVertexArray(0);
    c.glUseProgram(st.prog);
}

// ---------------------------------------------------------------------------
// 伴侶(光る小さな蝶)と足元の水紋。体と同じ影絵のプログラムで、ワールド座標の三角形として描く
// ---------------------------------------------------------------------------

/// 1 コマの描画がこれより重くなったら、伴侶と水紋を省く(CPU の負荷の低い代わり)
const FX_HEAVY_MS = 7.0;
var fx_cost: f32 = 0;
var fx_key: ?*const anyopaque = null;

fn fxOn(app: *App) [2]bool {
    const lite = fx_cost > FX_HEAVY_MS;
    return .{ app.cfg.char_companion and !lite and st == &st_main and !dancing(), app.cfg.char_ripple and !lite }; // 伴侶は本人にだけ。踊っている間は視点の邪魔になるので出さない
}

/// 伴侶の行き先(ワールド座標)。いつもは肩のそば、知らせるときはこちらへ
fn companionTarget(model: Mat, H: f32, t: f32) [3]f32 {
    const now = loop.nowMs();
    const head = bonePos(st.bn.head) orelse [3]f32{ 0, st.lo[1] + H * 0.85, 0 };
    const hw = xform(model, head);
    const h = [3]f32{ hw[0], hw[1], hw[2] };
    // 攻撃: 突き出した右手の先から、手前へまっすぐ飛んで弾ける
    if (st.gest == .strike and t - st.gest_t > 0.45 and t - st.gest_t < 1.9) {
        if (bonePos(st.bn.wrists[1])) |w| if (bonePos(st.bn.elbows[1])) |e| {
            const far = ease((t - st.gest_t - 0.45) / 0.5);
            const tip = xform(model, .{ w[0] + (w[0] - e[0]) * (0.6 + 3 * far), w[1] + (w[1] - e[1]) * (0.6 + 3 * far), w[2] + (w[2] - e[2]) * (0.6 + 3 * far) });
            return .{ tip[0], tip[1], tip[2] };
        };
    }
    if (now < st.poke_until_ms) {
        // こちらへ飛んできて、つつく
        return .{ h[0] - H * 0.14, h[1] - H * 0.02, h[2] - H * (0.3 + 0.06 * @abs(@sin(t * 7))) };
    }
    // 蝶を見つめるしぐさでは、飛び立つ(3 秒)まで
    if ((st.gest == .butterfly or st.gest == .reach) and gestureWeight(t) > 0.7 and !(st.gest == .butterfly and t - st.gest_t > 3.0)) {
        // 蝶を見つめる(左手)・空へ手を伸ばす(右手): その手の指先にとまる(前腕の向きに手の長さだけ伸ばした所)
        const hand: usize = if (st.gest == .butterfly) 0 else 1;
        if (bonePos(st.bn.wrists[hand])) |w| if (bonePos(st.bn.elbows[hand])) |e| {
            const tip = xform(model, .{ w[0] + (w[0] - e[0]) * 0.55, w[1] + (w[1] - e[1]) * 0.55 + H * 0.012, w[2] + (w[2] - e[2]) * 0.55 });
            return .{ tip[0], tip[1], tip[2] };
        };
    }
    // 肩のそば(顔の右。体の向きに合わせて回る)
    const off = xform(model, .{ head[0] - H * 0.13, head[1] - H * 0.06 + @sin(t * 0.8) * H * 0.015, head[2] - H * 0.06 });
    return .{ off[0] + @sin(t * 0.37) * H * 0.02, off[1], off[2] };
}

/// 手の指先の位置(ワールド。前腕の向きに手の長さだけ伸ばした所)
/// 右手の指先(モデルの座標。手首から、前腕の向きへ少し先)。今の st.global から
fn handTip() ?[3]f32 {
    const wp = bonePos(st.bn.wrists[1]) orelse return null;
    const ep = bonePos(st.bn.elbows[1]) orelse return null;
    return .{ wp[0] + (wp[0] - ep[0]) * 0.55, wp[1] + (wp[1] - ep[1]) * 0.55, wp[2] + (wp[2] - ep[2]) * 0.55 };
}

/// 伴侶を動かし、伴侶と水紋の三角形を作る。戻り値: 描くものの外枠(ワールド座標)
/// 足が床に着いた瞬間を見つけて、そこに水紋を置く(1 コマに 1 回。足首の高さが床の近くへ下りたとき)
fn footfalls(model: Mat, H: f32, t: f32) void {
    if (t == st.step_t) return; // 画面が 2 つあっても 1 回だけ
    st.step_t = t;
    const l = st.loaded orelse return;
    for (0..2) |k| {
        const ai = st.bn.ankles[k] orelse continue;
        const p = bonePos(ai) orelse continue;
        const rest = l.model.bone_list[ai].pos[1] - st.lo[1]; // 立っているときの足首の高さ
        const h = p[1] - st.lo[1] - rest;
        // 上げた・下ろしたは間を空けて決める(床すれすれで何度も出ないように)
        if (st.foot_down[k] and h > H * 0.03) st.foot_down[k] = false;
        if (!st.foot_down[k] and h < H * 0.012) {
            st.foot_down[k] = true;
            const w = xform(model, .{ p[0], st.lo[1], p[2] });
            st.steps[st.step_i] = .{ w[0], w[1], w[2], t };
            st.step_i = (st.step_i + 1) % st.steps.len;
        }
    }
}

fn buildFx(app: *App, key: *const anyopaque, model: Mat, eye: [3]f32) ?[2][3]f32 {
    const on = fxOn(app);
    st.fx.clearRetainingCapacity();
    if (!on[0] and !on[1]) return null;
    const H = st.hi[1] - st.lo[1];
    const t = st.time;
    const dt = std.math.clamp(st.last_dt, 0, 0.1);
    var lo = [3]f32{ 1e9, 1e9, 1e9 };
    var hi = [3]f32{ -1e9, -1e9, -1e9 };
    const Grow = struct {
        fn by(l: *[3]f32, u: *[3]f32, p: [3]f32, r: f32) void {
            for (0..3) |k| {
                l[k] = @min(l[k], p[k] - r);
                u[k] = @max(u[k], p[k] + r);
            }
        }
    };
    const vert = struct {
        fn put(list: *std.ArrayListUnmanaged(f32), p: [3]f32, n: [3]f32) void {
            list.appendSliceAssumeCapacity(&.{ p[0], p[1], p[2], n[0], n[1], n[2] });
        }
    }.put;
    if (on[1]) {
        // 足音の水紋: 足が床に着いた所から、細い輪が 2 つ広がって消える(歩く・踊るとき)
        const RLIFE: f32 = 2.2;
        const SEG = 32;
        footfalls(model, H, t);
        var live: usize = 0;
        for (st.steps) |sp| {
            if (t - sp[3] < RLIFE) live += 1;
        }
        st.fx.ensureUnusedCapacity(ca, live * 2 * SEG * 6 * 6) catch return null;
        for (st.steps) |sp| {
            const age = t - sp[3];
            if (age < 0 or age >= RLIFE) continue;
            const cpos = [3]f32{ sp[0], sp[1], sp[2] };
            var nn = [3]f32{ eye[0] - cpos[0], eye[1] - cpos[1], eye[2] - cpos[2] };
            const nl = @sqrt(nn[0] * nn[0] + nn[1] * nn[1] + nn[2] * nn[2]);
            for (&nn) |*v| v.* /= @max(nl, 1e-4);
            for (0..2) |ri| {
                const ph = std.math.clamp(age / RLIFE - @as(f32, @floatFromInt(ri)) * 0.18, 0, 1);
                if (ph <= 0) continue;
                const r0 = H * (0.02 + 0.24 * (1 - (1 - ph) * (1 - ph))); // 初めは速く、だんだんゆっくり広がる
                const r1 = r0 + H * (0.003 + 0.012 * (1 - ph)); // 広がるほど細く(消えていく)
                for (0..SEG) |s| {
                    const a0 = @as(f32, @floatFromInt(s)) / SEG * std.math.tau;
                    const a1 = @as(f32, @floatFromInt(s + 1)) / SEG * std.math.tau;
                    const p00 = [3]f32{ cpos[0] + @cos(a0) * r0, cpos[1], cpos[2] + @sin(a0) * r0 };
                    const p01 = [3]f32{ cpos[0] + @cos(a0) * r1, cpos[1], cpos[2] + @sin(a0) * r1 };
                    const p10 = [3]f32{ cpos[0] + @cos(a1) * r0, cpos[1], cpos[2] + @sin(a1) * r0 };
                    const p11 = [3]f32{ cpos[0] + @cos(a1) * r1, cpos[1], cpos[2] + @sin(a1) * r1 };
                    for ([_][3]f32{ p00, p01, p11, p00, p11, p10 }) |p| vert(&st.fx, p, nn);
                }
            }
            Grow.by(&lo, &hi, cpos, H * 0.28);
        }
    }
    if (on[1] and st.own_glide) {
        // 浮いて滑る(足を着かない)性格: 足元の水面にいつも広がって消える 3 つの輪
        const ctr = xform(model, .{ 0, st.lo[1], 0 });
        const cpos = [3]f32{ ctr[0], ctr[1], ctr[2] };
        var nn = [3]f32{ eye[0] - cpos[0], eye[1] - cpos[1], eye[2] - cpos[2] };
        const nl = @sqrt(nn[0] * nn[0] + nn[1] * nn[1] + nn[2] * nn[2]);
        for (&nn) |*v| v.* /= @max(nl, 1e-4);
        const SEG = 40;
        st.fx.ensureUnusedCapacity(ca, 3 * SEG * 6 * 6) catch return null;
        for (0..3) |ri| {
            const ph = @mod(t * 0.16 + @as(f32, @floatFromInt(ri)) / 3.0, 1.0);
            const r0 = H * (0.05 + 0.26 * ph);
            const r1 = r0 + H * 0.004;
            for (0..SEG) |s| {
                const a0 = @as(f32, @floatFromInt(s)) / SEG * std.math.tau;
                const a1 = @as(f32, @floatFromInt(s + 1)) / SEG * std.math.tau;
                const p00 = [3]f32{ cpos[0] + @cos(a0) * r0, cpos[1], cpos[2] + @sin(a0) * r0 };
                const p01 = [3]f32{ cpos[0] + @cos(a0) * r1, cpos[1], cpos[2] + @sin(a0) * r1 };
                const p10 = [3]f32{ cpos[0] + @cos(a1) * r0, cpos[1], cpos[2] + @sin(a1) * r0 };
                const p11 = [3]f32{ cpos[0] + @cos(a1) * r1, cpos[1], cpos[2] + @sin(a1) * r1 };
                for ([_][3]f32{ p00, p01, p11, p00, p11, p10 }) |p| vert(&st.fx, p, nn);
            }
        }
        Grow.by(&lo, &hi, cpos, H * 0.33);
    }
    st.fx_ranges[0] = .{ 0, @intCast(st.fx.items.len / 6) };
    if (on[0]) {
        // 伴侶: 行き先へばねで追う(動いている間は少し遅れてついてくる)
        const target = companionTarget(model, H, t);
        if (!st.buddy_ready or fx_key != key) {
            st.buddy = target;
            st.buddy_v = .{ 0, 0, 0 };
            st.buddy_ready = true;
            fx_key = key;
        }
        const k: f32 = if (loop.nowMs() < st.poke_until_ms or st.gest == .strike) 30 else 7;
        const damp: f32 = 2 * @sqrt(k) * 0.8;
        for (0..3) |i| {
            st.buddy_v[i] += ((target[i] - st.buddy[i]) * k - st.buddy_v[i] * damp) * dt;
            st.buddy[i] += st.buddy_v[i] * dt;
        }
        const p = st.buddy;
        // こちらに翅を広げて見せる(カメラの右と上の面)。羽ばたきは翅を奥へ倒して見せる
        var dv = [3]f32{ p[0] - eye[0], p[1] - eye[1], p[2] - eye[2] };
        const dl = @sqrt(dv[0] * dv[0] + dv[1] * dv[1] + dv[2] * dv[2]);
        for (&dv) |*v| v.* /= @max(dl, 1e-4);
        var side = [3]f32{ dv[2], 0, -dv[0] };
        const sl = @sqrt(side[0] * side[0] + side[2] * side[2]);
        side = .{ side[0] / @max(sl, 1e-4), 0, side[2] / @max(sl, 1e-4) };
        const up = [3]f32{ 0, 1, 0 };
        // 体の軸は少し傾ける(漂っている感じ)
        const fwd = add3(up, side, @sin(t * 0.6) * 0.3);
        const speed = @sqrt(st.buddy_v[0] * st.buddy_v[0] + st.buddy_v[1] * st.buddy_v[1] + st.buddy_v[2] * st.buddy_v[2]) / H;
        const flap = @sin(t * (7 + speed * 10)) * 0.75;
        const w = H * 0.05;
        var nn = [3]f32{ eye[0] - p[0], eye[1] - p[1], eye[2] - p[2] };
        const nl = @sqrt(nn[0] * nn[0] + nn[1] * nn[1] + nn[2] * nn[2]);
        for (&nn) |*v| v.* /= @max(nl, 1e-4);
        st.fx.ensureUnusedCapacity(ca, 4 * 3 * 6) catch return null;
        const start: c.GLint = @intCast(st.fx.items.len / 6);
        inline for (.{ 1.0, -1.0 }) |sg| {
            const wing = add3(add3(.{ 0, 0, 0 }, side, sg * @cos(flap)), dv, @abs(@sin(flap)));
            // 上の翅・下の翅
            vert(&st.fx, add3(p, fwd, w * 0.35), nn);
            vert(&st.fx, add3(p, fwd, -w * 0.05), nn);
            vert(&st.fx, add3(add3(p, wing, w), fwd, w * 0.45), nn);
            vert(&st.fx, add3(p, fwd, -w * 0.05), nn);
            vert(&st.fx, add3(p, fwd, -w * 0.4), nn);
            vert(&st.fx, add3(add3(p, wing, w * 0.7), fwd, -w * 0.55), nn);
        }
        st.fx_ranges[1] = .{ start, @intCast(st.fx.items.len / 6 - @as(usize, @intCast(start))) };
        Grow.by(&lo, &hi, p, w * 1.6);
    } else st.fx_ranges[1] = .{ 0, 0 };
    return .{ lo, hi };
}

/// which 0: 水紋(体の前に、奥行きを書かずに)・1: 伴侶(体の後に)
fn drawFx(which: u1, vp: Mat, eye: [3]f32) void {
    const r = st.fx_ranges[which];
    if (r[1] == 0) return;
    if (st.prop_prog == 0 and !gfxInit()) return;
    const P = st.prop_prog;
    c.glUseProgram(P);
    if (st.fx_vao == 0) {
        c.glGenVertexArrays(1, &st.fx_vao);
        c.glGenBuffers(1, &st.fx_vbo);
        c.glBindVertexArray(st.fx_vao);
        c.glBindBuffer(c.GL_ARRAY_BUFFER, st.fx_vbo);
        c.glEnableVertexAttribArray(0);
        c.glVertexAttribPointer(0, 3, c.GL_FLOAT, c.GL_FALSE, 24, null);
        c.glEnableVertexAttribArray(1);
        c.glVertexAttribPointer(1, 3, c.GL_FLOAT, c.GL_FALSE, 24, @ptrFromInt(12));
    }
    c.glBindVertexArray(st.fx_vao);
    if (which == 0 or st.fx_ranges[0][1] == 0) {
        c.glBindBuffer(c.GL_ARRAY_BUFFER, st.fx_vbo);
        c.glBufferData(c.GL_ARRAY_BUFFER, @intCast(st.fx.items.len * 4), st.fx.items.ptr, c.GL_STREAM_DRAW);
    }
    const im = ident();
    c.glUniformMatrix4fv(c.glGetUniformLocation(P, "u_vp"), 1, c.GL_FALSE, &vp);
    c.glUniformMatrix4fv(c.glGetUniformLocation(P, "u_model"), 1, c.GL_FALSE, &im);
    c.glUniform3f(c.glGetUniformLocation(P, "u_light"), -0.35, 0.75, -0.6);
    c.glUniform3f(c.glGetUniformLocation(P, "u_eye"), eye[0], eye[1], eye[2]);
    const acc = if (st.app) |app| theme.accent(app) else anim.Color.hex(0x8ab4ff);
    c.glDepthMask(c.GL_FALSE);
    if (which == 0) {
        c.glUniform4f(c.glGetUniformLocation(P, "u_col"), 0.55 + acc.r * 0.3, 0.75 + acc.g * 0.2, 0.95, 0.25);
        c.glUniform1f(c.glGetUniformLocation(P, "u_emit"), 0.6);
    } else {
        // 明滅: 作業中は経過につれて少しずつ速く
        const now = loop.nowMs();
        var rate: f32 = 1.2;
        if (st.desk != null and st.task.active) rate += @min(@as(f32, @floatFromInt(now -| st.task.start_ms)) / 60_000.0, 3);
        const glow = 0.65 + 0.35 * @sin(st.time * rate * std.math.tau * 0.5);
        c.glUniform4f(c.glGetUniformLocation(P, "u_col"), 0.6 + acc.r * 0.4, 0.75 + acc.g * 0.25, 1.0, 0.7 * glow);
        c.glUniform1f(c.glGetUniformLocation(P, "u_emit"), 1.4 * glow);
    }
    c.glDrawArrays(c.GL_TRIANGLES, r[0], r[1]);
    c.glDepthMask(c.GL_TRUE);
    c.glBindVertexArray(0);
    c.glUseProgram(st.prog);
}

fn gfxInit() bool {
    st.prop_prog = gfx.program(prop_vs, prop_fs) catch return false;
    c.glGenVertexArrays(1, &st.prop_vao);
    c.glGenBuffers(1, &st.prop_vbo);
    c.glBindVertexArray(st.prop_vao);
    c.glBindBuffer(c.GL_ARRAY_BUFFER, st.prop_vbo);
    c.glEnableVertexAttribArray(0);
    c.glVertexAttribPointer(0, 3, c.GL_FLOAT, c.GL_FALSE, 24, null);
    c.glEnableVertexAttribArray(1);
    c.glVertexAttribPointer(1, 3, c.GL_FLOAT, c.GL_FALSE, 24, @ptrFromInt(12));
    c.glBindVertexArray(0);
    return true;
}
