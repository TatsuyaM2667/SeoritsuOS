// ダッシュボードの「ヘッドホン」タブ。中央に 3D のモデル(headphones3d.zig)、左右に設定を並べる。
//   電池・ノイズ制御・音質(コーデック / LDAC の音質 / 周波数)・イコライザ・空間オーディオ・そのほかの切り替え
//   「ハイレゾにする」は、LDAC で 96 kHz になるまでの手順を順に進める(hiresNext)
//   再生中は、モデルの後ろで音のスペクトラムが動く。曲の操作・音量・おやすみタイマー・切断もここから
//
// 機器や PipeWire とのやりとりは ame-headset(src/cmd/ame-headset.zig)がする。ここは開いている間だけそれを動かし、
// 1 行ずつ届く状態を描き、押されたら命令を 1 行書く。機器が答えない項目は出さない。
// つながっている機器の一覧は、Bluetooth のパネル(netpanel.zig)が BlueZ から読んだものを使う(sync)。
const std = @import("std");
const builtin = @import("builtin");
const c = @import("../c.zig");
const anim = @import("../gfx/anim.zig");
const Spring = anim.Spring;
const Color = anim.Color;
const gfx = @import("../gfx/gfx.zig");
const theme = @import("../gfx/theme.zig");
const surface = @import("../core/surface.zig");
const sys = @import("../platform/sys.zig");
const loop = @import("../platform/loop.zig");
const netpanel = @import("netpanel.zig");
const data = @import("data.zig");
const soundwatch = @import("../media/soundwatch.zig");
const model3d = @import("headphones3d.zig");
const Frame = @import("frame.zig").Frame;

const M: f32 = 14; // 札の中の左右の余白
const PAD: f32 = 14;
const GAP: f32 = 10;
const ARM_MS = 4000;
const white = Color.hex(0xffffff);
const Battery = struct { level: ?u8 = null, charging: bool = false };
const Profile = struct { index: u32, codec: []const u8 };

/// ame-headset が出す 1 行
const Info = struct {
    kind: enum { nothing, soundcore, airpods, other } = .other,
    link: enum { none, connecting, up, down } = .none,
    battery: [4]Battery = .{.{}} ** 4,
    anc: ?u8 = null,
    eq: ?u8 = null,
    eq_cmf: bool = false,
    spatial: ?u8 = null,
    /// 選べる空間オーディオ(src/lib/nothing.zig の State.spatial)
    spatial_modes: []const u16 = &.{},
    ldac: ?u8 = null,
    latency: ?u8 = null,
    dual: ?u8 = null,
    conversation: ?u8 = null,
    adaptive_volume: ?u8 = null,
    one_bud: ?u8 = null,
    firmware: []const u8 = "",
    profiles: []const Profile = &.{},
    active: ?u32 = null,
    call: bool = false,
    codec: []const u8 = "",
    rate: u32 = 0,
    running: bool = false,
    quality: ?i64 = null,
    conf_rate: u32 = 0,
    conf: bool = false,
    blocked: bool = false,
    busy: bool = false,
    switching: bool = false,
    msg: []const u8 = "",
    err: bool = false,
};

/// 押したときの命令(名前がそのまま ame-headset への命令。_ は - にして送る)。connect から後ろはここで処理する
const Cmd = enum { anc, eq, spatial, ldac, latency, dual, conversation, adaptive_volume, one_bud, codec, quality, conf, unconf, relink, connect, bluetooth, hires, prev, play, next, sleep, disconnect };
const Act = struct {
    cmd: Cmd,
    v: i64 = 0,
    /// 音や接続がしばらく切れるので、2 回押してもらう
    fn confirm(self: Act) bool {
        return switch (self.cmd) {
            .ldac, .conf, .unconf, .relink, .hires, .disconnect => true,
            else => false,
        };
    }
};

/// 登録済みのイヤホン・スピーカー
const Dev = struct {
    mac: [17]u8 = undefined,
    name_buf: [64]u8 = undefined,
    name_len: usize = 0,
    connected: bool = false,
    fn name(self: *const Dev) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

pub const State = struct {
    open: bool = false,
    frame: ?*Frame = null,
    /// BlueZ の一覧を 1 度は受け取った
    loaded: bool = false,
    devs: [4]Dev = [_]Dev{.{}} ** 4,
    n_devs: usize = 0,
    /// 設定しているもの(無ければ、つながっていない)
    cur: ?Dev = null,
    /// 先に選ぶもの(歯車・ame-ctl headset <番地>)
    prefer: ?[17]u8 = null,
    /// つなぎに行っているもの(devs の番号)
    joining: ?usize = null,
    /// 切れたが、変えている途中(ヘッドホンの再起動など)なので待っている
    gone: bool = false,
    // ame-headset
    fd: c_int = -1,
    in_fd: c_int = -1,
    pid: c_int = 0,
    buf: [8192]u8 = undefined,
    len: usize = 0,
    /// 読み終えた最後の 1 行(info の文字列はこの中を指す)
    parsed: ?std.json.Parsed(Info) = null,
    dead: bool = false,
    // 表示
    mouse: [2]f32 = .{ -1, -1 },
    hover: ?Act = null,
    armed: ?Act = null,
    armed_ms: u64 = 0,
    content_h: f32 = MIN_H,
    /// ノイズキャンセリングを入れ直すときの強さ
    nc_level: u8 = 1,
    /// 「ハイレゾにする」の途中: 最後に送った手順と、送った時刻
    hires: bool = false,
    hires_last: ?Act = null,
    hires_ms: u64 = 0,
    hires_err: []const u8 = "",
    model: model3d.Model = .{},
    /// モデルの場所(ドラッグの当たり判定)
    model_rect: [4]f32 = .{ 0, 0, 0, 0 },
    /// 音量のつまみの場所と、つかんでいるか
    vol_rect: [4]f32 = .{ 0, 0, 0, 0 },
    vol_drag: bool = false,
    fill: Spring = Spring.init(0, 0.6, 0.9),
    /// ボタンごとの色の移り変わり(番号は springFor)
    on_s: [N_SPRINGS]Spring = [_]Spring{Spring.init(0, 0.24, 0.8)} ** N_SPRINGS,
};

const MIN_H: f32 = 440;
const N_SPRINGS = @typeInfo(Cmd).Enum.fields.len * 11;

/// 並びが増減しても同じボタンに同じバネを使う(11 で割ると、周波数の 4 つも重ならない)
fn springFor(st: *State, cmd: Cmd, v: i64) *Spring {
    return &st.on_s[@as(usize, @intFromEnum(cmd)) * 11 + @as(usize, @intCast(@mod(v + 1, 11)))];
}

// ---------------------------------------------------------------------------
// 開く・閉じる・機器を選ぶ
// ---------------------------------------------------------------------------

/// タブが見えたとき
pub fn show(f: *Frame, st: *State) void {
    if (st.fd >= 0) {
        // 閉じたあとも手順を続けていた: そのまま見せる
        st.open = true;
        return netpanel.refreshBt(&f.netv);
    }
    const prefer = st.prefer;
    detach(st);
    st.* = .{ .open = true, .frame = f, .prefer = prefer };
    f.netv.frame = f;
    if (builtin.os.tag == .freebsd) st.loaded = true else netpanel.refreshBt(&f.netv);
}

/// タブを離れたとき・ダッシュボードを閉じたとき。ame-headset だけ終わらせ、表示は残す(閉じる動きの間も見えるので)。
/// ダッシュボードはマウスを外すだけで閉じるので、変えている途中なら、終わるまで続ける(onRead が終わらせる)
pub fn stop(st: *State) void {
    if (!st.open) return;
    st.open = false;
    st.prefer = null;
    if (!working(st)) closeWorker(st);
}

/// 枠を壊す前に
pub fn deinit(st: *State) void {
    st.open = false;
    detach(st);
}

/// 次に開くときに選ぶ機器(17 文字の番地でなければ、つながっている最初のもの)
pub fn select(f: *Frame, st: *State, mac: []const u8) void {
    st.prefer = if (mac.len == 17) mac[0..17].* else null;
    if (st.open) sync(f);
}

fn detach(st: *State) void {
    closeWorker(st);
    if (st.parsed) |p| p.deinit();
    st.parsed = null;
    st.cur = null;
    st.dead = false;
    st.gone = false;
    st.hires = false;
    st.armed = null;
    st.hires_err = "";
    st.fill.snap(0);
}

/// 変えている途中か(この間は、機器が切れても待つ)
fn working(st: *const State) bool {
    return st.hires or (if (st.parsed) |*p| p.value.busy else false);
}

/// BlueZ の一覧が新しくなった(netpanel.zig から): つながっているものに合わせる
pub fn sync(f: *Frame) void {
    const st = &f.dashv.hs;
    if (!st.open) return;
    st.loaded = true;
    st.joining = null;
    st.n_devs = 0;
    var pick: ?Dev = null;
    for (f.netv.devs[0..f.netv.n_devs]) |*d| {
        if (!d.audio) continue;
        var x = Dev{ .mac = d.mac, .name_len = d.name_len, .connected = d.connected };
        @memcpy(x.name_buf[0..x.name_len], d.name_buf[0..d.name_len]);
        if (st.n_devs < st.devs.len) {
            st.devs[st.n_devs] = x;
            st.n_devs += 1;
        }
        if (!d.connected) continue;
        const rank = struct {
            fn of(s: *const State, m: *const [17]u8) u8 {
                if (s.prefer) |p| if (std.ascii.eqlIgnoreCase(&p, m)) return 2;
                if (s.cur) |q| if (std.mem.eql(u8, &q.mac, m)) return 1;
                return 0;
            }
        }.of;
        if (pick == null or rank(st, &x.mac) > rank(st, &pick.?.mac)) pick = x;
    }
    f.schedule();
    st.gone = false;
    if (st.cur) |q| {
        if (pick) |p| if (std.mem.eql(u8, &p.mac, &q.mac)) return;
        // ヘッドホンの再起動などで切れただけなら、戻るのを待つ(終わったら onRead が選び直す)
        var still = false;
        for (st.devs[0..st.n_devs]) |*d| if (d.connected and std.mem.eql(u8, &d.mac, &q.mac)) {
            still = true;
        };
        if (!still and working(st)) {
            st.gone = true;
            return;
        }
    }
    detach(st);
    if (pick) |p| attach(f, st, p);
}

fn attach(f: *Frame, st: *State, d: Dev) void {
    st.cur = d;
    st.fill.set(1);
    st.model.wake();
    var mz: [18]u8 = undefined;
    const m = std.fmt.bufPrintZ(&mz, "{s}", .{d.mac}) catch return;
    const fd = sys.spawnDuplex(&.{ "ame-headset", "watch", m.ptr }, &.{}, &st.in_fd, &st.pid) orelse {
        st.dead = true;
        return;
    };
    f.app.loop.add(fd, c.EPOLLIN | c.EPOLLHUP, st, onRead) catch {
        _ = c.close(fd);
        _ = c.close(st.in_fd);
        st.in_fd = -1;
        st.dead = true;
        return;
    };
    st.fd = fd;
}
fn closeWorker(st: *State) void {
    if (st.fd < 0) return;
    if (st.frame) |f| f.app.loop.remove(st.fd);
    _ = c.close(st.fd);
    _ = c.close(st.in_fd); // 標準入力が閉じると自分で片付けて終わる
    st.fd = -1;
    st.in_fd = -1;
}

fn onRead(ctx: *anyopaque, fd: c_int, _: u32) void {
    const st: *State = @ptrCast(@alignCast(ctx));
    const n = c.read(fd, st.buf[st.len..].ptr, st.buf.len - st.len);
    const f = st.frame orelse return;
    if (n <= 0) {
        if (n < 0 and std.posix.errno(n) == .AGAIN) return;
        closeWorker(st);
        st.dead = true;
        st.hires = false;
        f.schedule();
        return;
    }
    st.len += @intCast(n);
    while (std.mem.indexOfScalar(u8, st.buf[0..st.len], '\n')) |e| {
        if (std.json.parseFromSlice(Info, std.heap.c_allocator, st.buf[0..e], .{ .ignore_unknown_fields = true, .allocate = .alloc_always })) |p| {
            // ノイズ制御が変わったら、モデルの波も見せる
            if (st.parsed) |old| {
                if (!std.meta.eql(old.value.anc, p.value.anc)) st.model.wake();
                old.deinit();
            }
            st.parsed = p;
            if (p.value.kind == .nothing) if (p.value.anc) |a| if (a >= 1 and a <= 4) {
                st.nc_level = a;
            };
        } else |_| {}
        std.mem.copyForwards(u8, st.buf[0 .. st.len - e - 1], st.buf[e + 1 .. st.len]);
        st.len -= e + 1;
    }
    if (st.len == st.buf.len) st.len = 0;
    hiresStep(st);
    if (!st.open) return if (!working(st)) closeWorker(st);
    if (st.gone and !working(st)) sync(f);
    f.schedule();
}

fn send(st: *State, a: Act) void {
    if (st.in_fd < 0) return;
    var b: [48]u8 = undefined;
    const s = std.fmt.bufPrint(&b, "{s} {d}\n", .{ @tagName(a.cmd), a.v }) catch return;
    std.mem.replaceScalar(u8, s, '_', '-');
    _ = c.write(st.in_fd, s.ptr, s.len);
}

fn armed(st: *const State, a: Act) bool {
    return st.armed != null and std.meta.eql(st.armed.?, a) and loop.nowMs() -| st.armed_ms < ARM_MS;
}

// ---------------------------------------------------------------------------
// ハイレゾ(LDAC・96 kHz)にする
// ---------------------------------------------------------------------------

const HIRES_RATE = 96000;

/// LDAC の番号(無ければ null)
fn ldacProfile(in: *const Info) ?u32 {
    for (in.profiles) |p| if (std.mem.eql(u8, p.codec, "LDAC")) return p.index;
    return null;
}

fn isHires(in: *const Info) bool {
    return !in.call and std.mem.eql(u8, in.codec, "LDAC") and in.rate > 48000;
}

/// 次にすること。null は、もうすることが無い(できあがったか、この機種ではできない)
fn hiresNext(in: *const Info) ?Act {
    if (callOnly(in)) return .{ .cmd = .relink };
    if (in.kind == .airpods) return null;
    if (in.ldac) |on| if (on == 0) return .{ .cmd = .ldac, .v = 1 };
    const idx = ldacProfile(in) orelse {
        // LDAC を入れたのに現れない: PC の設定がまだなら書き(つなぎ直しもする)、済んでいればつなぎ直す(選べる形式は、つないだときに決まる)
        if (in.blocked or (in.ldac == 1 and in.conf_rate != HIRES_RATE)) return .{ .cmd = .conf, .v = HIRES_RATE };
        return if (in.ldac == 1) .{ .cmd = .relink } else null;
    };
    if (in.conf_rate != HIRES_RATE) return .{ .cmd = .conf, .v = HIRES_RATE };
    if (in.active != idx) return .{ .cmd = .codec, .v = idx };
    return null;
}

/// 状態が届くたびに、前の手順が済んでいれば次を送る。同じ手順は 2 度送らない
fn hiresStep(st: *State) void {
    if (!st.hires) return;
    const in = if (st.parsed) |*p| &p.value else return;
    if (in.err) return hiresEnd(st, ""); // 理由は ame-headset の知らせに出ている
    const late = loop.nowMs() -| st.hires_ms > 60_000;
    // 再起動の途中(話せない・音の機器がまだ無い)は待つ
    if (in.busy or in.switching or (in.profiles.len == 0 and !callOnly(in)) or (in.kind == .nothing and in.link != .up) or (in.kind == .soundcore and in.link == .connecting))
        return if (late) hiresEnd(st, "時間がかかりすぎたので、やめました。つなぎ直してから、もう一度試してください") else {};
    const next = hiresNext(in) orelse return hiresEnd(st, if (ldacProfile(in) == null) "LDAC が現れません。いちど切断して、つなぎ直してください" else "");
    if (st.hires_last) |l| if (std.meta.eql(l, next))
        return if (late) hiresEnd(st, "先へ進めませんでした。つなぎ直してから、もう一度試してください") else {};
    st.hires_last = next;
    st.hires_ms = loop.nowMs();
    send(st, next);
}

fn hiresEnd(st: *State, why: []const u8) void {
    st.hires = false;
    st.hires_last = null;
    st.hires_err = why;
}

test "ハイレゾにする手順は、LDAC の入 → PC の設定 → 切り替え の順に進む" {
    const T = std.testing;
    const aac = [_]Profile{.{ .index = 1, .codec = "AAC" }};
    const both = [_]Profile{ .{ .index = 1, .codec = "LDAC" }, .{ .index = 2, .codec = "AAC" } };
    var in = Info{ .kind = .nothing, .ldac = 0, .blocked = true, .profiles = &aac, .active = 1, .codec = "AAC", .rate = 48000 };
    try T.expectEqual(Act{ .cmd = .ldac, .v = 1 }, hiresNext(&in).?);
    in.ldac = 1;
    try T.expectEqual(Act{ .cmd = .conf, .v = 96000 }, hiresNext(&in).?);
    in.blocked = false;
    in.conf_rate = 96000;
    in.profiles = &both;
    in.active = 2;
    try T.expectEqual(Act{ .cmd = .codec, .v = 1 }, hiresNext(&in).?);
    in.active = 1;
    in.codec = "LDAC";
    in.rate = 96000;
    try T.expect(hiresNext(&in) == null and isHires(&in));
    // LDAC を入れても選べるものに現れないうちは、PC の設定 → つなぎ直し
    in = .{ .kind = .soundcore, .ldac = 1, .profiles = &aac, .active = 1, .codec = "AAC", .rate = 48000 };
    try T.expectEqual(Act{ .cmd = .conf, .v = 96000 }, hiresNext(&in).?);
    in.conf_rate = 96000;
    try T.expectEqual(Act{ .cmd = .relink }, hiresNext(&in).?);
    // LDAC が無い機種と AirPods では、何もしない
    in = .{ .kind = .other, .profiles = &aac };
    try T.expect(hiresNext(&in) == null);
    in = .{ .kind = .airpods, .blocked = true, .profiles = &aac };
    try T.expect(hiresNext(&in) == null);
    // 通話用のままになっているときは、先に音楽用へつなぎ直す
    in = .{ .kind = .nothing, .ldac = 1, .call = true, .codec = "cvsd", .rate = 8000 };
    try T.expectEqual(Act{ .cmd = .relink }, hiresNext(&in).?);
}

// ---------------------------------------------------------------------------
// 並べ方(描くときも、押した場所を調べるときも、高さを測るときも同じものを通す)
// ---------------------------------------------------------------------------

/// 縦に並べる 1 列。座標は列の左上から
const Ui = struct {
    cv: ?*gfx.Canvas,
    f: *Frame,
    st: *State,
    w: f32,
    y: f32 = 4,
    dt: f32 = 0,
    /// マウス(押したものを調べるときも同じ)
    mouse: [2]f32 = .{ -1, -1 },
    hit: ?Act = null,
    moving: bool = false,

    fn inside(self: *const Ui, x: f32, y: f32, w: f32, h: f32) bool {
        const p = self.mouse;
        return p[0] >= x and p[0] < x + w and p[1] >= y and p[1] < y + h;
    }

    fn txt(self: *Ui, x: f32, y: f32, size_: f32, col: Color, s: []const u8, o: gfx.TextOpts) void {
        if (self.cv) |cv| _ = cv.text(x, y, size_, col, s, o);
    }

    fn sub(self: *Ui) Color {
        return theme.subtext(self.f.app);
    }

    fn section(self: *Ui, s: []const u8, note: []const u8) void {
        self.y += 12;
        self.txt(M + 2, self.y + 14, 13, theme.text(self.f.app), s, .{ .bold = true });
        if (note.len > 0) self.txt(self.w - M - 2, self.y + 14, 11, self.sub(), note, .{ .alignment = .right, .max_w = self.w - 130 });
        self.y += 24;
    }

    fn label(self: *Ui, s: []const u8) void {
        self.txt(M + 2, self.y + 13, 11, self.sub(), s, .{ .max_w = self.w - M * 2 });
        self.y += 20;
    }

    fn wrapped(self: *Ui, s: []const u8, lines: usize) void {
        if (self.cv) |cv| cv.textWrap(M + 2, self.y + 13, 11.5, self.sub(), s, self.w - M * 2 - 4, lines, 16);
        self.y += @as(f32, @floatFromInt(lines)) * 16 + 6;
    }

    /// 選ぶボタン 1 つ。on は今の値、live = false は押せない(薄く)
    fn button(self: *Ui, x: f32, y: f32, w: f32, h: f32, o: Opt, live: bool) void {
        const over = live and self.inside(x, y, w, h);
        if (over) self.hit = o.act;
        const cv = self.cv orelse return;
        const s = springFor(self.st, o.act.cmd, o.act.v);
        s.set(if (o.on) 1 else 0);
        if (s.step(self.dt)) self.moving = true;
        const app = self.f.app;
        const acc = theme.accent(app);
        const arm = armed(self.st, o.act);
        const k = std.math.clamp(s.x, 0, 1);
        cv.save();
        defer cv.restore();
        if (!live) cv.opacity(0.45);
        const r: f32 = if (h > 40) 14 else h / 2;
        cv.rect(x, y, w, h, r, white.alpha(if (over) 0.12 else 0.06));
        if (arm) cv.rect(x, y, w, h, r, theme.danger(app).alpha(0.75)) else if (k > 0.01) cv.rectGrad(x, y, w, h, r, acc.lighten(0.3).alpha(k), acc.alpha(k));
        const col = if (arm) white else Color.mix(theme.text(app), Color.hex(0x08101e), k);
        const l = if (!arm) o.label else if (o.act.cmd == .disconnect) "もう一度押すと切断します" else if (w > 200) "もう一度押すと、音が 10 秒ほど切れます" else "もう一度";
        if (o.icon.len > 0) {
            _ = cv.text(x + w / 2, y + 26, 19, col, o.icon, .{ .alignment = .center });
            _ = cv.text(x + w / 2, y + h - 11, 11, col, l, .{ .bold = o.on, .alignment = .center, .max_w = w - 6 });
        } else _ = cv.text(x + w / 2, y + h / 2 + 4.5, 12, col, l, .{ .bold = o.on, .alignment = .center, .max_w = w - 8 });
    }

    const Opt = struct { icon: []const u8 = "", label: []const u8, on: bool = false, act: Act };

    /// 同じ幅で並べる(per 個で折り返す)
    fn grid(self: *Ui, opts: []const Opt, per: usize, h: f32, live: bool) void {
        const gap: f32 = 6;
        const per_f: f32 = @floatFromInt(per);
        const bw = (self.w - M * 2 - gap * (per_f - 1)) / per_f;
        for (opts, 0..) |o, i| {
            const x = M + @as(f32, @floatFromInt(i % per)) * (bw + gap);
            const y = self.y + @as(f32, @floatFromInt(i / per)) * (h + gap);
            self.button(x, y, bw, h, o, live);
        }
        self.y += @as(f32, @floatFromInt((opts.len + per - 1) / per)) * (h + gap);
    }

    /// 入・切のスイッチの行(機器が答えない項目は出さない)
    fn toggle(self: *Ui, name: []const u8, note: []const u8, v: ?u8, live: bool, cmd: Cmd) void {
        const on = (v orelse return) == 1;
        const act = Act{ .cmd = cmd, .v = if (on) 0 else 1 };
        const h: f32 = 44;
        const y = self.y;
        const w = self.w - M * 2;
        self.y += h + 6;
        const over = live and self.inside(M, y, w, h);
        if (over) self.hit = act;
        const cv = self.cv orelse return;
        const s = springFor(self.st, cmd, 0);
        s.set(if (on) 1 else 0);
        if (s.step(self.dt)) self.moving = true;
        const app = self.f.app;
        const arm = armed(self.st, act);
        cv.save();
        defer cv.restore();
        if (!live) cv.opacity(0.45);
        cv.rect(M, y, w, h, 14, if (arm) theme.danger(app).alpha(0.35) else white.alpha(if (over) 0.10 else 0.05));
        _ = cv.text(M + 12, y + 19, 12.5, theme.text(app), name, .{ .bold = true, .max_w = w - 76 });
        _ = cv.text(M + 12, y + 35, 10.5, if (arm) white else self.sub(), if (arm) "もう一度押すと 10 秒ほど切れます" else note, .{ .max_w = w - 76 });
        const sx = self.w - M - 56;
        cv.rect(sx, y + 10, 44, 24, 12, Color.mix(white.alpha(0.15), theme.accent(app), std.math.clamp(s.x, 0, 1)));
        cv.rect(sx + 3 + s.x * 20, y + 13, 18, 18, 9, white);
    }
};

const EMPTY = Info{};

fn info(st: *const State) *const Info {
    return if (st.parsed) |*p| &p.value else &EMPTY;
}

/// 通話用のつながりだけが残っている(音楽用を選べない)
fn callOnly(in: *const Info) bool {
    return in.call and in.profiles.len == 0;
}

// ---- 左の列: 機器の中の設定 ----

fn left(u: *Ui, in: *const Info) void {
    const up = in.link == .up;
    noise(u, in, up);
    if (in.eq) |eq| {
        u.section("イコライザ", "");
        const L = struct { u8, []const u8 };
        const cmf = [_]L{ .{ 3, "ポップ" }, .{ 1, "ロック" }, .{ 2, "電子音楽" }, .{ 4, "声を強調" }, .{ 5, "クラシック" }, .{ 6, "カスタム" } };
        const nothing = [_]L{ .{ 0, "バランス" }, .{ 3, "低音" }, .{ 2, "高音" }, .{ 1, "声" }, .{ 5, "カスタム" } };
        var o: [6]Ui.Opt = undefined;
        const list: []const L = if (in.eq_cmf) &cmf else &nothing;
        for (list, 0..) |l, i| o[i] = .{ .label = l[1], .on = eq == l[0], .act = .{ .cmd = .eq, .v = l[0] } };
        u.grid(o[0..list.len], 3, 32, up);
    }
    if (in.spatial) |sp| if (in.spatial_modes.len > 0) {
        u.section("空間オーディオ", "");
        const names = [_][]const u8{ "切", "固定", "頭に追従", "コンサート", "シネマ" };
        var o: [names.len]Ui.Opt = undefined;
        var n: usize = 0;
        for (in.spatial_modes) |m| if (m < names.len and n < o.len) {
            o[n] = .{ .label = names[m], .on = sp == m, .act = .{ .cmd = .spatial, .v = m } };
            n += 1;
        };
        u.grid(o[0..n], n, 32, up);
    };
    if (in.kind == .other) {
        u.section("この機種について", "");
        u.wrapped("ノイズ制御などの操作には対応していません(対応: Nothing / CMF、Soundcore Liberty 4 NC、AirPods)。右の音質は変えられます。", 4);
    }
    var b: [48]u8 = undefined;
    const rest = soundwatch.sleepLeft();
    u.section("おやすみタイマー", if (rest > 0) std.fmt.bufPrint(&b, "あと {d} 分で再生を止めます", .{rest}) catch "" else "時間が来たら再生を止める");
    u.grid(&.{
        .{ .label = "切", .on = rest == 0, .act = .{ .cmd = .sleep, .v = 0 } },
        .{ .label = "15 分", .on = rest > 0 and rest <= 15, .act = .{ .cmd = .sleep, .v = 15 } },
        .{ .label = "30 分", .on = rest > 15 and rest <= 30, .act = .{ .cmd = .sleep, .v = 30 } },
        .{ .label = "60 分", .on = rest > 30, .act = .{ .cmd = .sleep, .v = 60 } },
    }, 4, 32, true);
    u.y += 4;
    u.grid(&.{.{ .label = "接続を切る", .act = .{ .cmd = .disconnect } }}, 1, 30, true);
}

fn noise(u: *Ui, in: *const Info, up: bool) void {
    const a = in.anc orelse return;
    const nc = "\u{F0A45}";
    const thru = "\u{F07C5}";
    const off = "\u{F0425}";
    u.section("ノイズ制御", "");
    if (in.kind != .nothing) return u.grid(&.{
        .{ .icon = off, .label = "切", .on = a == 1, .act = .{ .cmd = .anc, .v = 1 } },
        .{ .icon = thru, .label = "外音", .on = a == 3, .act = .{ .cmd = .anc, .v = 3 } },
        .{ .icon = "\u{F0068}", .label = "適応型", .on = a == 4, .act = .{ .cmd = .anc, .v = 4 } },
        .{ .icon = nc, .label = "ノイズ除去", .on = a == 2, .act = .{ .cmd = .anc, .v = 2 } },
    }, 4, 56, up);
    const on = a >= 1 and a <= 4;
    u.grid(&.{
        .{ .icon = nc, .label = "ノイズ除去", .on = on, .act = .{ .cmd = .anc, .v = u.st.nc_level } },
        .{ .icon = thru, .label = "外音", .on = a == 7, .act = .{ .cmd = .anc, .v = 7 } },
        .{ .icon = off, .label = "切", .on = a == 5, .act = .{ .cmd = .anc, .v = 5 } },
    }, 3, 56, up);
    // 切のときも出しておく(押すたびに下の並びが動かないように。押せばその強さで入る)
    u.grid(&.{
        .{ .label = "強", .on = a == 1, .act = .{ .cmd = .anc, .v = 1 } },
        .{ .label = "中", .on = a == 2, .act = .{ .cmd = .anc, .v = 2 } },
        .{ .label = "弱", .on = a == 3, .act = .{ .cmd = .anc, .v = 3 } },
        .{ .label = "適応", .on = a == 4, .act = .{ .cmd = .anc, .v = 4 } },
    }, 4, 32, up);
}

// ---- 右の列: 音の送り方と、そのほか ----

const KBPS = [_][]const u8{ "自動", "990", "660", "330" };

fn right(u: *Ui, in: *const Info) void {
    const up = in.link == .up;
    const live = !in.switching;
    if (in.profiles.len > 0) {
        u.section("コーデック", "PC から送る形式");
        var o: [12]Ui.Opt = undefined;
        const n = @min(in.profiles.len, o.len);
        for (in.profiles[0..n], 0..) |p, i| o[i] = .{ .label = p.codec, .on = in.active == p.index and !in.call, .act = .{ .cmd = .codec, .v = p.index } };
        u.grid(o[0..n], @max(2, @min(n, 4)), 32, live);
    }
    if (in.quality) |q| {
        u.label("LDAC の速さ kbps(高いほど良い音・途切れやすい)");
        var o: [4]Ui.Opt = undefined;
        for (&o, KBPS, 0..) |*x, l, i| {
            const v = @as(i64, @intCast(i)) - 1;
            x.* = .{ .label = l, .on = q == v, .act = .{ .cmd = .quality, .v = v } };
        }
        u.grid(&o, 4, 32, live);
    }
    if (in.kind != .airpods and ldacProfile(in) != null) {
        u.label("送る周波数 kHz(変えると 10 秒ほど切れます)");
        // conf_rate = 0 は PipeWire の既定(48 kHz)
        const cr = if (in.conf_rate == 0) 48000 else in.conf_rate;
        const names = [_][]const u8{ "44.1", "48", "88.2", "96" };
        var o: [4]Ui.Opt = undefined;
        for (&o, names, [_]u32{ 44100, 48000, 88200, 96000 }) |*x, l, r| x.* = .{ .label = l, .on = cr == r, .act = .{ .cmd = .conf, .v = r } };
        u.grid(&o, 4, 32, live);
    }
    if (in.ldac != null or in.dual != null or in.latency != null or in.conversation != null or in.adaptive_volume != null or in.one_bud != null) {
        u.section("そのほか", "");
        u.toggle("ヘッドホンの LDAC", "切だと LDAC を選べません(出荷時は切)", in.ldac, up and live, .ldac);
        u.toggle("2 台同時につなぐ", if (in.kind == .soundcore) "LDAC と同時には使えません" else "PC とスマホの両方につないだままにする", in.dual, up, .dual);
        u.toggle("低遅延", "ゲームや動画で、音の遅れを減らす", in.latency, up, .latency);
        u.toggle("会話を検知", "話し始めると音を下げ、外の声を通す", in.conversation, up, .conversation);
        u.toggle("音量を自動で調整", "まわりの音に合わせる", in.adaptive_volume, up, .adaptive_volume);
        u.toggle("片耳でもノイズ除去", "片方だけ付けているときも使う", in.one_bud, up, .one_bud);
    }
    if (in.conf) u.grid(&.{.{ .label = "PC の音の設定を元に戻す", .act = .{ .cmd = .unconf } }}, 1, 30, live);
}

// ---- 中央: 名前・モデル・電池・今の音 ----

const MODEL_H: f32 = 236;
const MUSIC_H: f32 = 84; // 曲と音量
const CENTER_H: f32 = 54 + MODEL_H + 66 + 48 + 40 + 24 + MUSIC_H;

/// モデルの後ろのスペクトラム。低い音を真ん中に、左右対称に並べる
fn visual(u: *Ui, y: f32, h: f32) void {
    const cv = u.cv orelse return;
    const f = u.f;
    if (!f.spectrum.running() or f.app.cfg.reduce_motion) return;
    const v = &f.spectrum.values;
    const acc = theme.accent(f.app);
    const cx = u.w / 2;
    var bass: f32 = 0;
    for (v[0..6]) |x| bass += x / 6;
    const r = @min(h, u.w) * 0.36;
    cv.shadow(cx - r, y + h / 2 - r, r * 2, r * 2, r, 60, acc.alpha(0.06 + 0.34 * bass));
    const n: f32 = data.BARS;
    const step = (u.w - 12) / (2 * n);
    const bw = @max(1.5, step * 0.62);
    const base = y + h * 0.86;
    for (v, 0..) |x, i| {
        const k = (@as(f32, @floatFromInt(i)) + 0.5) / n;
        const bh = 3 + x * h * 0.82;
        const a = (1 - k * 0.65) * (0.35 + 0.65 * @min(1, x * 1.6));
        for ([_]f32{ -1, 1 }) |side| {
            const bx = cx + side * k * n * step - bw / 2;
            cv.rectGrad(bx, base - bh, bw, bh, bw / 2, acc.lighten(0.35).alpha(0.85 * a), acc.alpha(0.18 * a));
            cv.rectGrad(bx, base + 3, bw, bh * 0.25, bw / 2, acc.alpha(0.22 * a), acc.alpha(0));
        }
    }
}

/// いまの曲と、音量
fn music(u: *Ui) void {
    const app = u.f.app;
    const m = app.media;
    const y = u.y;
    u.y += MUSIC_H;
    const x0: f32 = 10;
    const w = u.w - 2 * x0;
    const has = m.status != .none;
    if (u.cv) |cv| {
        cv.rect(x0, y, w, 46, 14, white.alpha(0.05));
        if (m.art_tex != 0) cv.image(m.art_tex, x0 + 6, y + 6, 34, 34, 9) else {
            cv.rect(x0 + 6, y + 6, 34, 34, 9, white.alpha(0.08));
            _ = cv.text(x0 + 23, y + 29, 16, u.sub(), "\u{F075A}", .{ .alignment = .center });
        }
        const tw = w - 48 - 112;
        if (has) {
            _ = cv.text(x0 + 48, y + 20, 12, theme.text(app), m.title[0..m.title_len], .{ .bold = true, .max_w = tw });
            _ = cv.text(x0 + 48, y + 36, 10.5, u.sub(), m.artist[0..m.artist_len], .{ .max_w = tw });
            if (m.length_s > 0) cv.rect(x0 + 14, y + 44, (w - 28) * std.math.clamp(m.position() / m.length_s, 0, 1), 2, 1, theme.accent(app).alpha(0.8));
        } else _ = cv.text(x0 + 48, y + 28, 12, u.sub(), "再生中の曲はありません", .{ .max_w = tw });
    }
    const bx = x0 + w - 108;
    u.button(bx, y + 7, 32, 32, .{ .label = "\u{F04AE}", .act = .{ .cmd = .prev } }, has);
    u.button(bx + 35, y + 7, 32, 32, .{ .label = if (m.status == .playing) "\u{F03E4}" else "\u{F040A}", .on = m.status == .playing, .act = .{ .cmd = .play } }, has);
    u.button(bx + 70, y + 7, 32, 32, .{ .label = "\u{F04AD}", .act = .{ .cmd = .next } }, has);
    // 音量(いまの出力先)
    const vol = app.sys.volume;
    const vy = y + 54;
    const sx = x0 + 34;
    const sw = w - 34 - 46;
    // 当たり判定はタブの座標で(center の左上 = モデルの左端・上の余白 4)
    u.st.vol_rect = .{ u.st.model_rect[0] + sx, 4 + vy, sw, 24 };
    const cv = u.cv orelse return;
    const lv = if (vol.known) std.math.clamp(vol.level, 0, 1) else 0;
    _ = cv.text(x0 + 16, vy + 18, 16, u.sub(), if (vol.muted) "\u{F075F}" else "\u{F057E}", .{ .alignment = .center });
    cv.rect(sx, vy + 9, sw, 6, 3, white.alpha(0.12));
    cv.rect(sx, vy + 9, @max(6, sw * lv), 6, 3, if (vol.muted) white.alpha(0.25) else theme.accent(app));
    cv.rect(sx + sw * lv - 7, vy + 5, 14, 14, 7, white);
    var b: [16]u8 = undefined;
    _ = cv.text(x0 + w - 4, vy + 16, 11.5, u.sub(), if (vol.muted) "消音" else std.fmt.bufPrint(&b, "{d}%", .{@as(u32, @intFromFloat(@round(lv * 100)))}) catch "", .{ .alignment = .right });
}

fn center(u: *Ui, in: *const Info, h: f32) void {
    const st = u.st;
    const app = u.f.app;
    const cx = u.w / 2;
    const cur = &(st.cur orelse return);
    const acc = theme.accent(app);
    visual(u, 54, h - (CENTER_H - MODEL_H));
    u.txt(cx, 26, 17, theme.text(app), cur.name(), .{ .bold = true, .alignment = .center, .max_w = u.w - 20 });
    const link = if (st.dead) "ame-headset が動いていません" else if (st.parsed == null) "問い合わせています…" else switch (in.link) {
        .up => "操作できます",
        .connecting => "話しかけています…",
        .down => if (working(st)) "つなぎ直しています…" else "話せません。試し直しています…",
        .none => "接続中",
    };
    var sb: [96]u8 = undefined;
    u.txt(cx, 44, 11, if (in.link == .up) acc.lighten(0.2) else u.sub(), if (in.firmware.len > 0) std.fmt.bufPrint(&sb, "{s} ・ ファーム {s}", .{ link, in.firmware }) catch link else link, .{ .alignment = .center });
    // 余った高さはモデルに使う
    u.y = 54 + h - (CENTER_H - MODEL_H);

    // 電池
    var n: f32 = 0;
    for (in.battery) |b| n += if (b.level != null) 1 else 0;
    if (u.cv) |cv| {
        const names = [_][]const u8{ "本体", "左", "右", "ケース" };
        var x = cx - (n - 1) * 32;
        for (in.battery, names) |b, name| {
            const lv = b.level orelse continue;
            const col = if (lv <= 20 and !b.charging) Color.hex(0xff9f0a) else Color.hex(0x34c759);
            cv.arc(x, u.y + 20, 18, 4, 1, white.alpha(0.12), .{ .a = 0 });
            cv.arc(x, u.y + 20, 18, 4, @as(f32, @floatFromInt(lv)) / 100 * st.fill.x, col, .{ .a = 0 });
            var b1: [8]u8 = undefined;
            u.txt(x, u.y + 24.5, 12, theme.text(app), std.fmt.bufPrint(&b1, "{d}", .{lv}) catch "", .{ .bold = true, .alignment = .center });
            var b2: [24]u8 = undefined;
            u.txt(x, u.y + 55, 10.5, u.sub(), std.fmt.bufPrint(&b2, "{s}{s}", .{ if (b.charging) "\u{F140B}" else "", name }) catch "", .{ .alignment = .center });
            x += 64;
        }
    }
    u.y += 66;

    // 選んだ値ではなく、いま本当に使っている値を出す
    var nb: [96]u8 = undefined;
    const q = in.quality orelse -9;
    const actual = if (in.call) "通話用の音質(モノラル)" else if (in.codec.len == 0) "" else std.fmt.bufPrint(&nb, "{s} ・ {d} kHz{s}{s}", .{
        in.codec,
        @as(f32, @floatFromInt(in.rate)) / 1000,
        if (q >= 0 and q <= 2) " ・ " else "",
        switch (q) {
            0 => "990 kbps",
            1 => "660 kbps",
            2 => "330 kbps",
            else => "",
        },
    }) catch "";
    const good = isHires(in);
    u.txt(cx, u.y + 16, 15, if (in.call) theme.danger(app).lighten(0.18) else theme.text(app), actual, .{ .bold = true, .alignment = .center, .max_w = u.w - 16 });
    const note = if (in.call or in.codec.len == 0) "" else if (good) "\u{F0E1E} ハイレゾで鳴らせます" else if (in.kind == .airpods) "AirPods が受け取れるのは AAC(48 kHz)までです" else if (hiresNext(in) != null) "ハイレゾではありません" else if (in.kind == .other) "この機種はハイレゾに対応していません" else "";
    u.txt(cx, u.y + 35, 11, if (good) acc.lighten(0.25) else u.sub(), note, .{ .alignment = .center, .max_w = u.w - 16 });
    u.y += 48;

    // いちばんしてほしいこと 1 つ
    if (st.parsed != null and !working(st)) {
        const next: ?Ui.Opt = if (callOnly(in))
            .{ .label = "音楽用につなぎ直す", .on = true, .act = .{ .cmd = .relink } }
        else if (!good and hiresNext(in) != null)
            .{ .label = "ハイレゾにする(LDAC 96 kHz)", .on = true, .act = .{ .cmd = .hires } }
        else
            null;
        if (next) |o| u.button(cx - @min(150, u.w / 2 - 8), u.y, @min(300, u.w - 16), 34, o, true);
    }
    u.y += 40;

    const msg = if (in.msg.len > 0) in.msg else if (st.hires_err.len > 0) st.hires_err else if (st.hires) "ハイレゾにしています…" else if (in.busy) "変えています…" else "";
    const bad = in.err or (in.msg.len == 0 and st.hires_err.len > 0);
    u.txt(cx, u.y + 13, 11.5, if (bad) theme.danger(app).lighten(0.18) else acc.lighten(0.2), msg, .{ .alignment = .center, .max_w = u.w - 8 });
    u.y += 24;
    music(u);
}

// ---- つながっていないとき ----

fn nothingYet(u: *Ui, h: f32) void {
    const st = u.st;
    const app = u.f.app;
    u.y = 24;
    u.txt(M, u.y + 18, 17, theme.text(app), if (st.loaded) "ヘッドホンがつながっていません" else "Bluetooth を調べています…", .{ .bold = true, .max_w = u.w - M });
    u.y += 34;
    if (!st.loaded) return;
    if (st.n_devs == 0) u.wrapped("ペアリング済みのイヤホン・ヘッドホンがありません。Bluetooth を開いて、つないでください。", 3) else u.label("ペアリング済み。押すとつなぎます");
    u.y += 4;
    for (st.devs[0..st.n_devs], 0..) |*d, i| {
        const y = u.y;
        u.y += 50;
        const act = Act{ .cmd = .connect, .v = @intCast(i) };
        const w = u.w - M * 2;
        const over = u.inside(M, y, w, 44);
        if (over) u.hit = act;
        const cv = u.cv orelse continue;
        cv.rect(M, y, w, 44, 14, white.alpha(if (over) 0.12 else 0.06));
        _ = cv.text(M + 26, y + 28, 18, theme.accent(app).lighten(0.2), "\u{F02CB}", .{ .alignment = .center });
        _ = cv.text(M + 48, y + 27, 13, theme.text(app), d.name(), .{ .bold = true, .max_w = w - 110 });
        _ = cv.text(M + w - 14, y + 27, 12, u.sub(), if (st.joining == @as(?usize, i)) "接続中…" else "接続", .{ .alignment = .right });
    }
    const nv = &u.f.netv;
    if (nv.status_err and nv.status_len > 0) u.wrapped(nv.status[0..nv.status_len], 2);
    u.y = @max(u.y + 6, h - 60);
    u.grid(&.{.{ .label = "Bluetooth を開く", .act = .{ .cmd = .bluetooth } }}, 1, 34, true);
}

// ---------------------------------------------------------------------------
// タブの中身(dash.zig から。座標はタブの帯の下が 0)
// ---------------------------------------------------------------------------

fn columnW(w: f32) f32 {
    return @min(364, (w - 2 * PAD - 2 * GAP) * 0.32);
}

pub fn size(f: *Frame) [2]f32 {
    const st = &f.dashv.hs;
    const max_w = f.W - f.BW() - f.T() - 2 * f.R() - 30;
    if (st.cur == null) return .{ @min(900, max_w), MIN_H + PAD };
    const w = @min(1180, max_w);
    const in = info(st);
    // 低い画面では、モデルを小さくして収める(96 = タブの帯と上下の縁)
    var h: f32 = @max(MIN_H, @min(CENTER_H, f.H - 96 - PAD - f.T()));
    for ([_]*const fn (*Ui, *const Info) void{ left, right }) |col| {
        var u = Ui{ .cv = null, .f = f, .st = st, .w = columnW(w) };
        col(&u, in);
        h = @max(h, u.y + 8);
    }
    return .{ w, h + PAD };
}

/// 描く(cv あり)か、(mx, my) に何があるかを調べる
fn layout(f: *Frame, cv: ?*gfx.Canvas, w: f32, h: f32, dt: f32, mouse: [2]f32) struct { hit: ?Act, moving: bool } {
    const st = &f.dashv.hs;
    const in = info(st);
    const y0: f32 = 4;
    const ih = h - PAD - y0;
    if (st.cur == null) {
        const mw = (w - 2 * PAD) * 0.48;
        const mh = @min(ih, mw * 0.72); // 横にはみ出さない高さ
        st.model_rect = .{ PAD, y0 + (ih - mh) / 2, mw, mh };
        var u = Ui{ .cv = cv, .f = f, .st = st, .w = w - 2 * PAD - mw, .dt = dt, .mouse = .{ mouse[0] - PAD - mw, mouse[1] - y0 } };
        if (cv) |v| {
            v.save();
            v.translate(PAD + mw, y0);
        }
        nothingYet(&u, ih);
        if (cv) |v| v.restore();
        return .{ .hit = u.hit, .moving = u.moving };
    }
    const cw = columnW(w);
    const mid = w - 2 * PAD - 2 * GAP - 2 * cw;
    const xs = [_]f32{ PAD, PAD + cw + GAP, w - PAD - cw };
    st.model_rect = .{ xs[1], y0 + 54, mid, ih - (CENTER_H - MODEL_H) };
    var hit: ?Act = null;
    var moving = false;
    for (xs, 0..) |x, i| {
        var u = Ui{ .cv = cv, .f = f, .st = st, .w = if (i == 1) mid else cw, .dt = dt, .mouse = .{ mouse[0] - x, mouse[1] - y0 } };
        if (cv) |v| {
            v.save();
            v.translate(x, y0);
            if (i != 1) {
                v.rectGrad(0, 0, cw, ih, 16, white.alpha(0.07), white.alpha(0.03));
                v.rectBorder(0, 0, cw, ih, 16, .{ .a = 0 }, white.alpha(0.07), 1);
            }
        }
        switch (i) {
            0 => left(&u, in),
            1 => center(&u, in, ih),
            else => right(&u, in),
        }
        if (i != 1 and st.parsed == null) u.txt(cw / 2, ih / 2, 12, u.sub(), if (st.dead) "ame-shell を入れ直してください" else "読んでいます…", .{ .alignment = .center });
        if (cv) |v| v.restore();
        if (u.hit) |a| hit = a;
        moving = moving or u.moving;
    }
    return .{ .hit = hit, .moving = moving };
}

pub fn draw(f: *Frame, cv: *gfx.Canvas, w: f32, h: f32, dt: f32) bool {
    const st = &f.dashv.hs;
    var sp = [_]*Spring{&st.fill};
    var animating = anim.stepAll(&sp, dt);
    // 2 回押しを構えている間は描き直し続け、時間が来たら解く
    if (st.armed != null) {
        if (loop.nowMs() -| st.armed_ms < ARM_MS) animating = true else st.armed = null;
    }
    if (layout(f, cv, w, h, dt, st.mouse).moving) animating = true;
    const in = info(st);
    const a = in.anc orelse 0;
    const air = in.kind == .airpods or in.kind == .soundcore; // ノイズ制御の番号が同じ
    const r = st.model_rect;
    const buds = if (st.cur) |*d| in.kind == .airpods or in.battery[1].level != null or in.battery[2].level != null or std.ascii.indexOfIgnoreCase(d.name(), "buds") != null or std.ascii.indexOfIgnoreCase(d.name(), "airpods") != null else false;
    if (model3d.draw(&st.model, cv, r[0], r[1], r[2], r[3], dt, .{
        .buds = buds,
        .nc = if (air) a == 2 or a == 4 else a >= 1 and a <= 4,
        .tr = if (air) a == 3 else a == 7,
        .on = st.cur != null and !st.gone,
        .still = f.app.cfg.reduce_motion,
        .acc = theme.accent(f.app),
    })) animating = true;
    return animating;
}

/// 描き直すなら true
pub fn pointer(f: *Frame, ev: surface.PointerEvent, lx: f32, ly: f32, w: f32, h: f32) bool {
    const st = &f.dashv.hs;
    st.mouse = if (ev.kind == .leave) .{ -1, -1 } else .{ lx, ly };
    if (ev.kind == .release or ev.kind == .leave) {
        const held = st.model.grab != null or st.vol_drag;
        st.model.release();
        st.vol_drag = false;
        if (held) return true;
    }
    if (ev.kind == .motion and st.model.move(st.mouse)) return true;
    const v = st.vol_rect;
    if (st.cur != null and ev.kind == .press and lx >= v[0] - 8 and lx < v[0] + v[2] + 8 and ly >= v[1] and ly < v[1] + v[3]) st.vol_drag = true;
    if (st.vol_drag and (ev.kind == .press or ev.kind == .motion)) {
        const to = std.math.clamp((lx - v[0]) / v[2], 0, 1);
        // 1% 動いたときだけ(動かすたびに ame-uzume を呼ぶので)
        if (@abs(to - f.app.sys.volume.level) >= 0.01) {
            sys.setVolume(to);
            f.app.sys.volume.level = to;
            f.app.redrawBars();
        }
        return true;
    }
    const hit = layout(f, null, w, h, 0, st.mouse).hit;
    const changed = !std.meta.eql(hit, st.hover);
    st.hover = hit;
    if (ev.kind != .press) return changed;
    const a = hit orelse {
        st.armed = null;
        const r = st.model_rect;
        if (lx >= r[0] and lx < r[0] + r[2] and ly >= r[1] and ly < r[1] + r[3]) st.model.press(st.mouse);
        return true;
    };
    if (a.confirm() and !armed(st, a)) {
        st.armed = a;
        st.armed_ms = loop.nowMs();
        return true;
    }
    st.armed = null;
    st.hires_err = "";
    switch (a.cmd) {
        .connect => {
            const i: usize = @intCast(a.v);
            if (i < st.n_devs and st.joining == null) {
                st.joining = i;
                netpanel.connectBt(&f.netv, &st.devs[i].mac, st.devs[i].name());
            }
        },
        .bluetooth => f.toggleNet(1),
        .prev => f.app.media.prev(),
        .play => f.app.media.toggle(),
        .next => f.app.media.next(),
        .sleep => soundwatch.setSleep(f.app, @intCast(a.v)),
        .disconnect => if (st.cur) |*d| netpanel.disconnectBt(&f.netv, &d.mac, d.name()),
        .hires => {
            st.hires = true;
            st.hires_last = null;
            st.hires_ms = loop.nowMs();
            hiresStep(st);
        },
        else => send(st, a),
    }
    return true;
}
