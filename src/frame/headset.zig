// ヘッドホン・イヤホンの設定(Bluetooth の一覧の歯車から開く。ネットワーク設定パネルの中に出る)。
//   電池・ノイズ制御・音質(コーデック / LDAC の音質 / 周波数)・イコライザ・空間オーディオ・そのほかの切り替え
//
// 機器や PipeWire とのやりとりは ame-headset(src/cmd/ame-headset.zig)がする。ここは開いている間だけそれを動かし、
// 1 行ずつ届く状態を描き、押されたら命令を 1 行書く。機器が答えない項目は出さない。
const std = @import("std");
const c = @import("../c.zig");
const anim = @import("../gfx/anim.zig");
const Spring = anim.Spring;
const Color = anim.Color;
const gfx = @import("../gfx/gfx.zig");
const theme = @import("../gfx/theme.zig");
const surface = @import("../core/surface.zig");
const sys = @import("../platform/sys.zig");
const loop = @import("../platform/loop.zig");
const Frame = @import("frame.zig").Frame;

const M: f32 = 18; // 左右の余白
const FOOT: f32 = 44;
const ARM_MS = 4000;
const white = Color.hex(0xffffff);

const Battery = struct { level: ?u8 = null, charging: bool = false };
const Profile = struct { index: u32, codec: []const u8 };

/// ame-headset が出す 1 行
const Info = struct {
    kind: enum { nothing, airpods, other } = .other,
    link: enum { none, connecting, up, down } = .none,
    battery: [4]Battery = .{.{}} ** 4,
    anc: ?u8 = null,
    eq: ?u8 = null,
    spatial: ?u8 = null,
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

/// 押したときの命令(名前がそのまま ame-headset への命令。_ は - にして送る)。back だけはここで処理する
const Cmd = enum { back, anc, eq, spatial, ldac, latency, dual, conversation, adaptive_volume, one_bud, codec, quality, conf, unconf };
const Act = struct {
    cmd: Cmd,
    v: i64 = 0,
    /// 音や接続がしばらく切れるので、2 回押してもらう
    fn confirm(self: Act) bool {
        return switch (self.cmd) {
            .ldac, .conf, .unconf => true,
            else => false,
        };
    }
};

pub const State = struct {
    open: bool = false,
    frame: ?*Frame = null,
    name_buf: [64]u8 = undefined,
    name_len: usize = 0,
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
    scroll: f32 = 0,
    content_h: f32 = 240,
    /// ノイズキャンセリングを入れ直すときの強さ
    nc_level: u8 = 1,
    in_s: Spring = Spring.init(0, 0.32, 0.86),
    fill: Spring = Spring.init(0, 0.6, 0.9),
    /// ボタンごとの色の移り変わり(番号は springFor)
    on_s: [N_SPRINGS]Spring = [_]Spring{Spring.init(0, 0.24, 0.8)} ** N_SPRINGS,
};

const N_SPRINGS = @typeInfo(Cmd).Enum.fields.len * 11;

/// 並びが増減しても同じボタンに同じバネを使う(11 で割ると、周波数の 4 つも重ならない)
fn springFor(st: *State, cmd: Cmd, v: i64) *Spring {
    return &st.on_s[@as(usize, @intFromEnum(cmd)) * 11 + @as(usize, @intCast(@mod(v + 1, 11)))];
}

pub fn start(f: *Frame, st: *State, mac: []const u8, name: []const u8) void {
    stop(st);
    if (mac.len != 17) return;
    st.* = .{ .open = true, .frame = f };
    st.in_s.set(1);
    st.fill.set(1);
    st.name_len = @min(name.len, st.name_buf.len);
    @memcpy(st.name_buf[0..st.name_len], name[0..st.name_len]);
    var mz: [18]u8 = undefined;
    const m = std.fmt.bufPrintZ(&mz, "{s}", .{mac}) catch return;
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

/// 閉じる(ame-headset も終わらせる)
pub fn stop(st: *State) void {
    st.open = false;
    closeWorker(st);
    if (st.parsed) |p| p.deinit();
    st.parsed = null;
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
        f.schedule();
        return;
    }
    st.len += @intCast(n);
    while (std.mem.indexOfScalar(u8, st.buf[0..st.len], '\n')) |e| {
        if (std.json.parseFromSlice(Info, std.heap.c_allocator, st.buf[0..e], .{ .ignore_unknown_fields = true, .allocate = .alloc_always })) |p| {
            if (st.parsed) |old| old.deinit();
            st.parsed = p;
            if (p.value.kind == .nothing) if (p.value.anc) |a| if (a >= 1 and a <= 4) {
                st.nc_level = a;
            };
        } else |_| {}
        std.mem.copyForwards(u8, st.buf[0 .. st.len - e - 1], st.buf[e + 1 .. st.len]);
        st.len -= e + 1;
    }
    if (st.len == st.buf.len) st.len = 0;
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
// 並べ方(描くときも、押した場所を調べるときも、高さを測るときも同じものを通す)
// ---------------------------------------------------------------------------

const Ui = struct {
    cv: ?*gfx.Canvas,
    f: *Frame,
    st: *State,
    w: f32,
    y: f32,
    dt: f32 = 0,
    /// 調べる場所(cv が null のとき)
    at: [2]f32 = .{ -1, -1 },
    /// 見えている範囲(はみ出したところは押せない)
    top: f32 = 0,
    bottom: f32 = 1e9,
    hit: ?Act = null,
    moving: bool = false,

    fn inside(self: *const Ui, p: [2]f32, x: f32, y: f32, w: f32, h: f32) bool {
        return p[1] >= self.top and p[1] < self.bottom and p[0] >= x and p[0] < x + w and p[1] >= y and p[1] < y + h;
    }

    fn txt(self: *Ui, x: f32, y: f32, size_: f32, col: Color, s: []const u8, o: gfx.TextOpts) void {
        if (self.cv) |cv| _ = cv.text(x, y, size_, col, s, o);
    }

    fn sub(self: *Ui) Color {
        return theme.subtext(self.f.app);
    }

    fn section(self: *Ui, s: []const u8, note: []const u8) void {
        self.y += 14;
        self.txt(M + 4, self.y + 14, 13, theme.text(self.f.app), s, .{ .bold = true });
        if (note.len > 0) self.txt(self.w - M - 4, self.y + 14, 11.5, self.sub(), note, .{ .alignment = .right, .max_w = self.w - 170 });
        self.y += 24;
    }

    fn wrapped(self: *Ui, s: []const u8, lines: usize) void {
        if (self.cv) |cv| cv.textWrap(M + 4, self.y + 13, 12, self.sub(), s, self.w - M * 2 - 8, lines, 17);
        self.y += @as(f32, @floatFromInt(lines)) * 17 + 6;
    }

    /// 選ぶボタン 1 つ。on は今の値、live = false は押せない(薄く)
    fn button(self: *Ui, x: f32, y: f32, w: f32, h: f32, icon: []const u8, label: []const u8, on: bool, live: bool, act: Act) void {
        if (live and self.inside(self.at, x, y, w, h)) self.hit = act;
        const cv = self.cv orelse return;
        const s = springFor(self.st, act.cmd, act.v);
        s.set(if (on) 1 else 0);
        if (s.step(self.dt)) self.moving = true;
        const app = self.f.app;
        const acc = theme.accent(app);
        const arm = armed(self.st, act);
        const hv: f32 = if (live and self.inside(self.st.mouse, x, y, w, h)) 1 else 0;
        const k = std.math.clamp(s.x, 0, 1);
        cv.save();
        defer cv.restore();
        if (!live) cv.opacity(0.45);
        const r: f32 = if (h > 40) 14 else h / 2;
        cv.rect(x, y, w, h, r, white.alpha(0.06 + 0.06 * hv));
        if (arm) cv.rect(x, y, w, h, r, theme.danger(app).alpha(0.75)) else if (k > 0.01) cv.rectGrad(x, y, w, h, r, acc.lighten(0.3).alpha(k), acc.alpha(k));
        const col = if (arm) white else Color.mix(theme.text(app), Color.hex(0x08101e), k);
        const l = if (arm) "もう一度押す" else label;
        if (icon.len > 0) {
            _ = cv.text(x + w / 2, y + 26, 19, col, icon, .{ .alignment = .center });
            _ = cv.text(x + w / 2, y + h - 11, 11.5, col, l, .{ .bold = on, .alignment = .center, .max_w = w - 8 });
        } else _ = cv.text(x + w / 2, y + h / 2 + 4.5, 12.5, col, l, .{ .bold = on, .alignment = .center, .max_w = w - 8 });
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
            self.button(x, y, bw, h, o.icon, o.label, o.on, live, o.act);
        }
        self.y += @as(f32, @floatFromInt((opts.len + per - 1) / per)) * (h + gap);
    }

    /// 入・切のスイッチの行
    fn toggle(self: *Ui, label: []const u8, note: []const u8, v: ?u8, live: bool, cmd: Cmd) void {
        const on = (v orelse return) == 1;
        const act = Act{ .cmd = cmd, .v = if (on) 0 else 1 };
        const h: f32 = 46;
        const y = self.y;
        self.y += h + 6;
        if (live and self.inside(self.at, M, y, self.w - M * 2, h)) self.hit = act;
        const cv = self.cv orelse return;
        const s = springFor(self.st, cmd, 0);
        s.set(if (on) 1 else 0);
        if (s.step(self.dt)) self.moving = true;
        const app = self.f.app;
        const arm = armed(self.st, act);
        const hv: f32 = if (live and self.inside(self.st.mouse, M, y, self.w - M * 2, h)) 1 else 0;
        cv.save();
        defer cv.restore();
        if (!live) cv.opacity(0.45);
        cv.rect(M, y, self.w - M * 2, h, 14, if (arm) theme.danger(app).alpha(0.35) else white.alpha(0.05 + 0.05 * hv));
        _ = cv.text(M + 14, y + 20, 13, theme.text(app), label, .{ .bold = true, .max_w = self.w - 120 });
        _ = cv.text(M + 14, y + 37, 11, if (arm) white else self.sub(), if (arm) "もう一度押すと再起動します(10 秒ほど切れます)" else note, .{ .max_w = self.w - 116 });
        const sx = self.w - M - 60;
        const k = std.math.clamp(s.x, 0, 1);
        cv.rect(sx, y + 11, 46, 24, 12, Color.mix(white.alpha(0.15), theme.accent(app), k));
        cv.rect(sx + 3 + s.x * 22, y + 14, 18, 18, 9, white);
    }
};

const EMPTY = Info{};

fn build(u: *Ui) void {
    const st = u.st;
    const in: *const Info = if (st.parsed) |*p| &p.value else &EMPTY;
    header(u, in);
    if (st.dead) {
        u.y += 8;
        return u.wrapped("ame-headset が動いていません。ame-shell を入れ直すと使えるようになります。", 2);
    }
    if (st.parsed == null) {
        u.y += 8;
        return u.wrapped("ヘッドホンに問い合わせています…", 1);
    }
    const up = in.link == .up;
    noise(u, in, up);
    sound(u, in, up);
    if (in.eq) |eq| {
        u.section("イコライザ", "ヘッドホンの中の設定");
        // 値の順ではなく、よく使う順(番号は src/lib/nothing.zig)
        const L = struct { u8, []const u8 };
        var o: [8]Ui.Opt = undefined;
        for ([_]L{ .{ 0, "バランス" }, .{ 3, "低音" }, .{ 2, "高音" }, .{ 1, "声" }, .{ 4, "Dirac" }, .{ 5, "カスタム" }, .{ 6, "声(新)" }, .{ 7, "楽器(新)" } }, 0..) |l, i|
            o[i] = .{ .label = l[1], .on = eq == l[0], .act = .{ .cmd = .eq, .v = l[0] } };
        u.grid(&o, 4, 32, up);
    }
    if (in.spatial) |sp| {
        u.section("空間オーディオ", "");
        u.grid(&.{
            .{ .label = "切", .on = sp == 0, .act = .{ .cmd = .spatial, .v = 0 } },
            .{ .label = "固定", .on = sp == 1, .act = .{ .cmd = .spatial, .v = 1 } },
            .{ .label = "頭の動きに合わせる", .on = sp == 2, .act = .{ .cmd = .spatial, .v = 2 } },
        }, 3, 32, up);
    }
    if (in.dual != null or in.latency != null or in.conversation != null or in.adaptive_volume != null or in.one_bud != null) {
        u.section("そのほか", "");
        u.toggle("2 台同時につなぐ", "PC とスマホの両方につないだままにする", in.dual, up, .dual);
        u.toggle("低遅延", "ゲームや動画で、音の遅れを減らす", in.latency, up, .latency);
        u.toggle("会話を検知", "話し始めると音を下げ、外の声を通す", in.conversation, up, .conversation);
        u.toggle("音量を自動で調整", "まわりの音に合わせる", in.adaptive_volume, up, .adaptive_volume);
        u.toggle("片耳でもノイズキャンセリング", "片方だけ付けているときも使う", in.one_bud, up, .one_bud);
    }
    if (in.kind == .other) {
        u.y += 8;
        u.wrapped("この機種のノイズ制御などの操作には対応していません(対応: Nothing / CMF、AirPods)。音質は変えられます。", 2);
    }
    u.y += 10;
}

fn header(u: *Ui, in: *const Info) void {
    const st = u.st;
    const app = u.f.app;
    u.button(M, u.y + 14, 76, 28, "", "\u{F0141} 戻る", false, true, .{ .cmd = .back });
    const y = u.y + 54;
    var n: usize = 0;
    for (in.battery) |b| n += @intFromBool(b.level != null);
    var x = u.w - M - 24;
    if (u.cv) |cv| {
        // 電池(右から: ケース・右・左、または本体)
        const names = [_][]const u8{ "", "左", "右", "ケース" };
        var i: usize = in.battery.len;
        while (i > 0) {
            i -= 1;
            const lv = in.battery[i].level orelse continue;
            const col = if (lv <= 20 and !in.battery[i].charging) Color.hex(0xff9f0a) else Color.hex(0x34c759);
            cv.arc(x, y + 22, 19, 4, 1, white.alpha(0.12), .{ .a = 0 });
            cv.arc(x, y + 22, 19, 4, @as(f32, @floatFromInt(lv)) / 100 * st.fill.x, col, .{ .a = 0 });
            var b: [8]u8 = undefined;
            u.txt(x, y + 26.5, 12, theme.text(app), std.fmt.bufPrint(&b, "{d}", .{lv}) catch "", .{ .bold = true, .alignment = .center });
            var lb: [24]u8 = undefined;
            const mark: []const u8 = if (in.battery[i].charging) "\u{F140B}" else "";
            u.txt(x, y + 58, 10.5, u.sub(), std.fmt.bufPrint(&lb, "{s}{s}", .{ mark, names[i] }) catch "", .{ .alignment = .center });
            x -= 50;
        }
        cv.rect(M, y, 46, 46, 23, theme.accent(app).alpha(0.18));
        u.txt(M + 23, y + 32, 25, theme.accent(app).lighten(0.3), "\u{F02CB}", .{ .alignment = .center });
    }
    const max_w = u.w - M * 2 - 58 - @as(f32, @floatFromInt(n)) * 50;
    u.txt(M + 58, y + 20, 15.5, theme.text(app), st.name_buf[0..st.name_len], .{ .bold = true, .max_w = max_w });
    var sb: [96]u8 = undefined;
    const link = switch (in.link) {
        .up => "操作できます",
        .connecting => "話しかけています…",
        .down => "話せません。試し直しています…",
        .none => "接続中",
    };
    const s = if (in.firmware.len > 0) std.fmt.bufPrint(&sb, "{s} ・ ファーム {s}", .{ link, in.firmware }) catch link else link;
    u.txt(M + 58, y + 39, 11.5, if (in.link == .up) theme.accent(app).lighten(0.2) else u.sub(), s, .{ .max_w = max_w });
    u.y = y + 60;
}

fn noise(u: *Ui, in: *const Info, up: bool) void {
    const a = in.anc orelse return;
    const nc = "\u{F0A45}";
    const thru = "\u{F07C5}";
    const off = "\u{F0425}";
    u.section("ノイズ制御", "");
    if (in.kind == .airpods) {
        u.grid(&.{
            .{ .icon = off, .label = "切", .on = a == 1, .act = .{ .cmd = .anc, .v = 1 } },
            .{ .icon = thru, .label = "外音取り込み", .on = a == 3, .act = .{ .cmd = .anc, .v = 3 } },
            .{ .icon = "\u{F0068}", .label = "適応型", .on = a == 4, .act = .{ .cmd = .anc, .v = 4 } },
            .{ .icon = nc, .label = "ノイズ除去", .on = a == 2, .act = .{ .cmd = .anc, .v = 2 } },
        }, 4, 56, up);
        return;
    }
    const on = a >= 1 and a <= 4;
    u.grid(&.{
        .{ .icon = nc, .label = "ノイズキャンセル", .on = on, .act = .{ .cmd = .anc, .v = u.st.nc_level } },
        .{ .icon = thru, .label = "外音取り込み", .on = a == 7, .act = .{ .cmd = .anc, .v = 7 } },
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

const KBPS = [_][]const u8{ "自動", "990 kbps", "660 kbps", "330 kbps" };

fn sound(u: *Ui, in: *const Info, up: bool) void {
    var nb: [96]u8 = undefined;
    // 選んだ値ではなく、いま本当に使っている値を出す
    const actual = if (in.call) "いまは通話用の音質です" else if (in.codec.len == 0) "音の機器がまだ現れていません" else std.fmt.bufPrint(&nb, "いま {s} ・ {d:.1} kHz{s}{s}", .{
        in.codec,
        @as(f32, @floatFromInt(in.rate)) / 1000,
        if (in.quality) |q| (if (q >= 0 and q <= 2) " ・ " else if (q == -1) " ・ 音質 " else "") else "",
        if (in.quality) |q| (if (q >= -1 and q <= 2) KBPS[@intCast(q + 1)] else "") else "",
    }) catch "";
    u.section("音質", actual);
    var has_ldac = false;
    if (in.profiles.len > 0) {
        var o: [12]Ui.Opt = undefined;
        const n = @min(in.profiles.len, o.len);
        for (in.profiles[0..n], 0..) |p, i| {
            if (std.mem.eql(u8, p.codec, "LDAC")) has_ldac = true;
            o[i] = .{ .label = p.codec, .on = in.active == p.index and !in.call, .act = .{ .cmd = .codec, .v = p.index } };
        }
        u.grid(o[0..n], @max(2, @min(n, 4)), 32, !in.switching);
    }
    if (in.quality) |q| {
        u.txt(M + 4, u.y + 14, 11.5, u.sub(), "LDAC の音質(高いほど途切れやすい)", .{});
        u.y += 22;
        var o: [4]Ui.Opt = undefined;
        for (&o, KBPS, 0..) |*x, l, i| {
            const v = @as(i64, @intCast(i)) - 1;
            x.* = .{ .label = l, .on = q == v, .act = .{ .cmd = .quality, .v = v } };
        }
        u.grid(&o, 4, 32, !in.switching);
    }
    if (in.kind != .airpods and has_ldac) {
        u.txt(M + 4, u.y + 14, 11.5, u.sub(), "送る周波数(変えると、音が数秒止まります)", .{});
        u.y += 22;
        // conf_rate = 0 は PipeWire の既定(48 kHz)
        const cr = if (in.conf_rate == 0) 48000 else in.conf_rate;
        u.grid(&.{
            .{ .label = "44.1 kHz", .on = cr == 44100, .act = .{ .cmd = .conf, .v = 44100 } },
            .{ .label = "48 kHz", .on = cr == 48000, .act = .{ .cmd = .conf, .v = 48000 } },
            .{ .label = "88.2 kHz", .on = cr == 88200, .act = .{ .cmd = .conf, .v = 88200 } },
            .{ .label = "96 kHz", .on = cr == 96000, .act = .{ .cmd = .conf, .v = 96000 } },
        }, 4, 32, !in.switching);
    }
    u.toggle("ヘッドホンの LDAC", "切だと、PC から LDAC を選べません(工場出荷時は切)", in.ldac, up and !in.switching, .ldac);
    if (in.kind != .airpods and !has_ldac and in.profiles.len > 0) {
        if (in.blocked) {
            u.wrapped("この PC の WirePlumber の設定が、LDAC を候補から外しています。下のボタンで候補に入れ、96 kHz で送るようにします(元の設定ファイルは変えません)。", 3);
            u.grid(&.{.{ .label = "LDAC を使えるようにする", .on = true, .act = .{ .cmd = .conf, .v = 96000 } }}, 1, 34, !in.switching);
        } else u.wrapped(if (in.ldac == 1) "LDAC がまだ現れません。いちど切断して、つなぎ直してください。" else "LDAC はありません(この機種が対応していないか、ヘッドホンの側で切になっています)。", 2);
    }
    if (in.conf) u.grid(&.{.{ .label = "PC の音の設定を元に戻す", .act = .{ .cmd = .unconf } }}, 1, 30, !in.switching);
}

// ---------------------------------------------------------------------------
// パネル(netpanel.zig から)
// ---------------------------------------------------------------------------

pub fn size(f: *Frame, st: *State, w: f32) [2]f32 {
    var u = Ui{ .cv = null, .f = f, .st = st, .w = w, .y = 0 };
    build(&u);
    st.content_h = u.y;
    return .{ w, @min(u.y + FOOT, f.H - f.T() * 2 - 24) };
}

pub fn draw(f: *Frame, st: *State, cv: *gfx.Canvas, w: f32, h: f32, dt: f32) bool {
    var sp = [_]*Spring{ &st.in_s, &st.fill };
    var animating = anim.stepAll(&sp, dt);
    // 2 回押しを構えている間は描き直し続け、時間が来たら解く
    if (st.armed != null) {
        if (loop.nowMs() -| st.armed_ms < ARM_MS) animating = true else st.armed = null;
    }
    st.scroll = std.math.clamp(st.scroll, 0, @max(0, st.content_h - (h - FOOT)));
    cv.save();
    cv.translate((1 - st.in_s.x) * 28, 0);
    cv.opacity(std.math.clamp(st.in_s.x, 0, 1));
    cv.setClip(0, 0, w, h - FOOT + 4);
    var u = Ui{ .cv = cv, .f = f, .st = st, .w = w, .y = -st.scroll, .dt = dt, .bottom = h - FOOT + 4 };
    build(&u);
    cv.setClip(0, 0, 0, 0);
    if (st.parsed) |*p| {
        const app = f.app;
        const in = &p.value;
        const s = if (in.msg.len > 0) in.msg else if (in.busy) "変えています…" else "";
        _ = cv.text(22, h - 18, 12, if (in.err) theme.danger(app).lighten(0.18) else theme.accent(app).lighten(0.2), s, .{ .max_w = w - 44 });
    }
    cv.restore();
    return animating or u.moving;
}

/// 戻るが押されたら .back
pub fn pointer(f: *Frame, st: *State, ev: surface.PointerEvent, lx: f32, ly: f32) enum { none, redraw, back } {
    const h = f.net.h.x;
    st.mouse = if (ev.kind == .leave) .{ -1, -1 } else .{ lx, ly };
    if (ev.kind == .scroll) {
        st.scroll = std.math.clamp(st.scroll + ev.scroll * 3, 0, @max(0, st.content_h - (h - FOOT)));
        return .redraw;
    }
    var u = Ui{ .cv = null, .f = f, .st = st, .w = f.net.w.x, .y = -st.scroll, .at = st.mouse, .bottom = h - FOOT + 4 };
    build(&u);
    const changed = !std.meta.eql(u.hit, st.hover);
    st.hover = u.hit;
    if (ev.kind != .press) return if (changed) .redraw else .none;
    const a = u.hit orelse {
        st.armed = null;
        return .redraw;
    };
    if (a.cmd == .back) return .back;
    if (a.confirm() and !armed(st, a)) {
        st.armed = a;
        st.armed_ms = loop.nowMs();
        return .redraw;
    }
    st.armed = null;
    send(st, a);
    return .redraw;
}
