// ame-headset: ヘッドホン・イヤホンの設定(ノイズ制御・音質・コーデック・電池など)を読んで変える。Linux のみ。
//
//   ame-headset watch <番地>     今の状態を 1 行 1 つの JSON で流し続け、標準入力の 1 行ずつの命令で変える(標準入力が閉じるまで)
//   ame-headset profile <番地>   PipeWire で今使っているプロファイルの名前(a2dp-sink-aac など。data/bt-connect.sh が使う)
//
// 標準入力の命令(状態の JSON に値が載っているものだけが使える):
//   anc N / eq N / spatial 0〜4 / ldac 0|1 / latency 0|1 / dual 0|1    … Nothing・CMF(値は src/lib/nothing.zig)
//   anc 1〜4 / conversation 0|1 / adaptive-volume 0|1 / one-bud 0|1     … AirPods
//   anc 1〜4 / ldac 0|1 / latency 0|1 / dual 0|1                        … Anker Soundcore(ldac のほかは Liberty 4 NC だけ)
//   codec <プロファイルの番号> / quality -1|0|1|2                          … 音の側(PipeWire)。すぐ効く
//   conf <周波数>   LDAC などを候補に入れ、送る周波数を決める(~/.config に ame-shell 用のファイルを書き、WirePlumber を再起動)
//   unconf          conf・quality が書いたファイルを消して元に戻す
//   relink          Bluetooth をつなぎ直す(通話用のつながりしか残っていないとき)
//
// 変えたあとは必ず読み直し、本当に変わったときだけ「変えた」と伝える。待つのは poll だけで、決まった間隔の見回りはしない
// (音の側は pw-dump -m、機器の側は機器からの知らせで動く)。
const std = @import("std");
const builtin = @import("builtin");
const lib = @import("ame_lib");
const nt = lib.nothing;
const sc = lib.soundcore;
const aap = lib.aap;
const btaudio = lib.btaudio;
const posix = std.posix;

const AAP_UUID = "74ec2172-0bad-4d01-8f77-997b2be0722a";
const NOTHING_UUID = "aeac4a03-dff5-498f-843a-34487cf133eb";
const AF_BLUETOOTH = 31;
const BTPROTO_L2CAP = 0;
const BTPROTO_RFCOMM = 3;
const WP_FILE = "wireplumber/wireplumber.conf.d/99-zz-ame-headset.conf";
const PW_FILE = "pipewire/pipewire.conf.d/99-ame-headset.conf";
const PREV = "# 前の値: ";

const Kind = enum { nothing, soundcore, airpods, other };
const Field = enum { anc, eq, spatial, ldac, latency, dual, conversation, adaptive_volume, one_bud };

var quit = std.atomic.Value(bool).init(false);
const gpa = std.heap.c_allocator;

fn now() i64 {
    return std.time.milliTimestamp();
}

/// 終わるまで待って標準出力を返す。Child.run には c_allocator をそのまま渡さない:
/// Zig 0.13 は中でアロケータの ptr を比べるが、c_allocator の ptr は未定義なので、最適化したビルドで壊れる
fn run(argv: []const []const u8) ?[]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const r = @import("ame_lib").run.run(.{ .allocator = arena.allocator(), .argv = argv, .max_output_bytes = 4 << 20 }) catch return null;
    if (r.term != .Exited or r.term.Exited != 0) return null;
    return gpa.dupe(u8, r.stdout) catch null;
}

fn runOk(argv: []const []const u8) bool {
    gpa.free(run(argv) orelse return false);
    return true;
}

// ---- 機器とつなぐ ----

const SockaddrL2 = extern struct { family: u16, psm: u16, bdaddr: [6]u8, cid: u16, bdaddr_type: u8 };
const SockaddrRc = extern struct { family: u16, bdaddr: [6]u8, channel: u8 };

/// "AA:BB:CC:DD:EE:FF" → 逆順の 6 バイト(BlueZ の bdaddr_t)
fn parseAddr(s: []const u8) ?[6]u8 {
    if (s.len != 17) return null;
    var b: [6]u8 = undefined;
    for (0..6) |i| {
        if (i > 0 and s[i * 3 - 1] != ':') return null;
        b[5 - i] = std.fmt.parseInt(u8, s[i * 3 ..][0..2], 16) catch return null;
    }
    return b;
}

/// つなぎ始める(終わりは POLLOUT で知る)。AME_HEADSET_SOCK があれば、機器の代わりにその Unix ソケットへ(試験用)
fn open(kind: Kind, bd: [6]u8, channel: u8) ?posix.fd_t {
    const ty: u32 = @as(u32, if (kind == .airpods) posix.SOCK.SEQPACKET else posix.SOCK.STREAM) | posix.SOCK.CLOEXEC | posix.SOCK.NONBLOCK;
    if (posix.getenv("AME_HEADSET_SOCK")) |path| {
        const fd = posix.socket(posix.AF.UNIX, ty, 0) catch return null;
        const sa = std.net.Address.initUnix(path) catch return null;
        posix.connect(fd, &sa.any, sa.getOsSockLen()) catch {
            posix.close(fd);
            return null;
        };
        return fd;
    }
    const fd = posix.socket(AF_BLUETOOTH, ty, if (kind == .airpods) BTPROTO_L2CAP else BTPROTO_RFCOMM) catch return null;
    const r = if (kind == .airpods) blk: {
        var sa = std.mem.zeroes(SockaddrL2);
        sa.family = AF_BLUETOOTH;
        sa.psm = std.mem.nativeToLittle(u16, aap.AAP_PSM);
        sa.bdaddr = bd;
        break :blk posix.connect(fd, @ptrCast(&sa), @sizeOf(SockaddrL2));
    } else blk: {
        var sa = SockaddrRc{ .family = AF_BLUETOOTH, .bdaddr = bd, .channel = channel };
        break :blk posix.connect(fd, @ptrCast(&sa), @sizeOf(SockaddrRc));
    };
    r catch |e| if (e != error.WouldBlock) {
        posix.close(fd);
        return null;
    };
    return fd;
}

/// 操作の口のチャンネルを機器に聞く。つながっている機器なら、すぐ答える(長くても 2 秒ずつで諦める)
fn sdpChannel(bd: [6]u8, uuid: []const u8) ?u8 {
    var qb: [32]u8 = undefined;
    const q = sc.sdpRequest(&qb, uuid) orelse return null;
    const fd = posix.socket(AF_BLUETOOTH, posix.SOCK.SEQPACKET | posix.SOCK.CLOEXEC | posix.SOCK.NONBLOCK, BTPROTO_L2CAP) catch return null;
    defer posix.close(fd);
    var sa = std.mem.zeroes(SockaddrL2);
    sa.family = AF_BLUETOOTH;
    sa.psm = std.mem.nativeToLittle(u16, 1);
    sa.bdaddr = bd;
    posix.connect(fd, @ptrCast(&sa), @sizeOf(SockaddrL2)) catch |e| if (e != error.WouldBlock) return null;
    var pfd = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.OUT, .revents = 0 }};
    if ((posix.poll(&pfd, 2000) catch 0) == 0) return null;
    posix.getsockoptError(fd) catch return null;
    _ = posix.send(fd, q, posix.MSG.NOSIGNAL) catch return null;
    pfd[0].events = posix.POLL.IN;
    if ((posix.poll(&pfd, 2000) catch 0) == 0) return null;
    var b: [1100]u8 = undefined;
    const n = posix.recv(fd, &b, 0) catch return null;
    return sc.sdpChannel(b[0..n]);
}

const Query = struct { cmd: u16, payload: [8]u8 = undefined, len: u8 = 0 };

const Verify = struct { field: Field, want: u8, tries: u8, at: i64, asked: bool = false };

/// 音の側を変えたあと、そうなるのを待つ
const Wait = struct {
    what: enum { profile, quality, card },
    want: i64 = 0,
    until: i64,
    /// card: 次につなぎ直す時刻(0 = もうしない)と、つないだ回数
    relink_at: i64 = 0,
    relinks: u8 = 0,
};

const Watch = struct {
    mac: []const u8,
    bd: [6]u8,
    kind: Kind = .other,
    // 機器との通信
    phase: enum { none, idle, connecting, hello, up } = .none,
    fd: posix.fd_t = -1,
    deadline: i64 = 0,
    channels: [2]u8 = .{ 15, 28 },
    chan: usize = 0,
    backoff: i64 = 3000,
    seq: u8 = 0,
    parser: nt.Parser = .{},
    queue: [24]Query = undefined,
    qn: usize = 0,
    inflight: ?u16 = null,
    inflight_until: i64 = 0,
    verify: ?Verify = null,
    st: nt.State = .{},
    // Soundcore だけのもの: 操作の口の UUID・読み取り・ノイズ制御の今の値
    sc_uuid: [36]u8 = sc.UUID_SPP.*,
    sc_parser: sc.Parser = .{},
    modes: ?sc.Modes = null,
    conversation: ?u8 = null,
    adaptive_volume: ?u8 = null,
    one_bud: ?u8 = null,
    // 音の側
    audio: btaudio.Audio,
    wait: ?Wait = null,
    conf: ?btaudio.Conf = null,
    blocked: bool = false,
    // 画面へ伝える文
    msg: [160]u8 = undefined,
    msg_len: usize = 0,
    err: bool = false,
    dirty: bool = true,

    fn say(self: *Watch, err: bool, comptime f: []const u8, args: anytype) void {
        self.msg_len = (std.fmt.bufPrint(&self.msg, f, args) catch self.msg[0..0]).len;
        self.err = err;
        self.dirty = true;
    }

    // ---- 機器 ----

    fn cur(self: *const Watch, f: Field) ?u8 {
        return switch (f) {
            .anc => self.st.anc,
            .eq => self.st.eq,
            .spatial => self.st.spatial,
            .ldac => bit(self.st.ldac),
            .latency => bit(self.st.latency),
            .dual => bit(self.st.dual),
            .conversation => self.conversation,
            .adaptive_volume => self.adaptive_volume,
            .one_bud => self.one_bud,
        };
    }

    fn bit(b: ?bool) ?u8 {
        return if (b) |x| @intFromBool(x) else null;
    }

    fn startConnect(self: *Watch) void {
        if (self.kind == .soundcore and posix.getenv("AME_HEADSET_SOCK") == null)
            self.channels[0] = sdpChannel(self.bd, &self.sc_uuid) orelse return self.failConnect();
        self.fd = open(self.kind, self.bd, self.channels[self.chan]) orelse return self.failConnect();
        self.phase = .connecting;
        self.deadline = now() + 8000;
    }

    /// つながらない・切れた。ほかのチャンネルを試し、全部だめなら少しずつ間を空けて試し直す
    fn failConnect(self: *Watch) void {
        const was_up = self.phase == .up;
        if (was_up) if (self.verify) |v| if (v.field != .ldac) {
            // 設定したとたんに落ちたのかもしれないので、つながり直しても同じものは送らない
            self.verify = null;
            self.say(true, "設定の途中でヘッドホンとの通信が切れました", .{});
        };
        if (self.fd >= 0) posix.close(self.fd);
        self.fd = -1;
        self.parser = .{};
        self.sc_parser = .{};
        self.qn = 0;
        self.inflight = null;
        self.st.ldac = null; // 再起動のあとの値で確かめ直す
        self.phase = .idle;
        self.dirty = true;
        if (was_up) {
            self.backoff = 3000;
        } else if (self.kind == .nothing and self.chan + 1 < self.channels.len) {
            self.chan += 1;
            self.deadline = now();
            return;
        }
        if (!was_up) {
            self.chan = 0;
            self.backoff = @min(self.backoff * 2, 30_000);
        }
        self.deadline = now() + self.backoff;
    }

    fn sendRaw(self: *Watch, p: []const u8) bool {
        const n = posix.send(self.fd, p, posix.MSG.NOSIGNAL) catch return false;
        return n == p.len;
    }

    fn connected(self: *Watch) void {
        posix.getsockoptError(self.fd) catch return self.failConnect();
        if (self.kind == .airpods) {
            if (!self.sendRaw(&aap.HANDSHAKE)) return self.failConnect();
            self.phase = .hello;
            self.deadline = now() + 300;
        } else {
            self.phase = .hello;
            self.deadline = now() + 1500;
            if (!self.sendCmd(if (self.kind == .soundcore) sc.get.state else nt.get.protocol, &.{})) return self.failConnect();
        }
    }

    fn sendCmd(self: *Watch, cmd: u16, payload: []const u8) bool {
        var b: [32]u8 = undefined;
        if (self.kind == .soundcore) return self.sendRaw(sc.build(&b, cmd, payload));
        self.seq +%= 1;
        return self.sendRaw(nt.build(&b, cmd, self.seq, payload));
    }

    fn becameUp(self: *Watch) void {
        self.phase = .up;
        self.backoff = 3000;
        self.dirty = true;
        if (self.kind == .airpods) {
            if (!self.sendRaw(&aap.SET_FEATURES) or !self.sendRaw(&aap.REQUEST_NOTIFICATIONS)) self.failConnect();
            return;
        }
        if (self.kind == .soundcore) return self.ask(sc.get.ldac, &.{}); // ほかは、つながったときの返事に入っている
        const g = nt.get;
        // 機種を最初に読む(ほかの返事の読み方が機種で変わる)
        for ([_]u16{ g.model, g.battery, g.anc, g.eq, g.eq_cmf, g.spatial, g.ldac, g.latency, g.dual, g.firmware }) |q| self.ask(q, &.{});
    }

    fn ask(self: *Watch, cmd: u16, payload: []const u8) void {
        if (self.qn >= self.queue.len) return;
        var q = Query{ .cmd = cmd, .len = @intCast(payload.len) };
        @memcpy(q.payload[0..payload.len], payload);
        self.queue[self.qn] = q;
        self.qn += 1;
    }

    /// 1 つ送って返事(か時間切れ)を待ち、次を送る
    fn pump(self: *Watch) void {
        while (self.phase == .up and self.inflight == null and self.qn > 0) {
            const q = self.queue[0];
            std.mem.copyForwards(Query, self.queue[0 .. self.qn - 1], self.queue[1..self.qn]);
            self.qn -= 1;
            if (!self.sendCmd(q.cmd, q.payload[0..q.len])) return self.failConnect();
            self.inflight = q.cmd;
            self.inflight_until = now() + 700;
        }
    }

    fn readable(self: *Watch) void {
        var b: [1024]u8 = undefined;
        const n = posix.recv(self.fd, &b, 0) catch |e| return if (e != error.WouldBlock) self.failConnect();
        if (n == 0) return self.failConnect();
        if (self.kind == .airpods) return self.airpodsPacket(b[0..n]);
        if (self.kind == .soundcore) return self.soundcoreData(b[0..n]);
        var off: usize = 0;
        while (off < n) {
            off += self.parser.feed(b[off..n]);
            while (self.parser.next()) |f| {
                if (self.phase == .hello and f.cmd | 0x8000 == nt.get.protocol) self.becameUp();
                if (self.inflight != null and f.cmd | 0x8000 == self.inflight.?) self.inflight = null;
                if (self.st.apply(f)) self.dirty = true;
            }
        }
        self.checkVerify();
    }

    fn soundcoreData(self: *Watch, d: []const u8) void {
        var off: usize = 0;
        while (off < d.len) {
            off += self.sc_parser.feed(d[off..]);
            while (self.sc_parser.next()) |f| {
                if (self.phase == .hello and f.cmd == sc.get.state) self.becameUp();
                if (self.inflight == f.cmd) self.inflight = null;
                if (sc.apply(&self.st, &self.modes, f)) self.dirty = true;
            }
        }
        self.checkVerify();
    }

    fn airpodsPacket(self: *Watch, p: []const u8) void {
        var bat: aap.Batteries = undefined;
        if (aap.parseBattery(p, &bat)) {
            for (bat, 1..) |x, i| self.st.battery[i] = .{ .level = if (x.level) |l| @intCast(l) else null, .charging = x.charging };
            self.dirty = true;
        } else if (aap.parseControl(p)) |ctl| {
            const on: u8 = @intFromBool(ctl.value == 1);
            switch (ctl.id) {
                .listening_mode => self.st.anc = ctl.value,
                .conversation => self.conversation = on,
                .adaptive_volume => self.adaptive_volume = on,
                .one_bud_anc => self.one_bud = on,
                else => return,
            }
            self.dirty = true;
            self.checkVerify();
        }
    }

    fn setField(self: *Watch, f: Field, v: u8) void {
        if (self.phase != .up) return self.say(true, "ヘッドホンと話せていません", .{});
        if (self.cur(f) == null) return self.say(true, "この機器にはない設定です", .{});
        if (f == .spatial and std.mem.indexOfScalar(u8, self.st.model.spatial, v) == null) return self.say(true, "この機種にはない空間オーディオです", .{});
        const slow = f == .ldac;
        // Soundcore の LDAC は、再起動せずに変わることもあるので、25 秒まで 2.5 秒ごとに読み直す(送り直しはしない)
        const reread = slow and self.kind == .soundcore;
        self.verify = .{ .field = f, .want = v, .tries = if (reread) 10 else if (slow) 0 else if (self.kind == .airpods) 3 else 1, .at = now() + @as(i64, if (reread) 1500 else if (slow) 25_000 else 600) };
        self.sendSet(0);
        if (reread) self.say(false, "ヘッドホンの LDAC を変えています。しばらく切れることがあります…", .{}) else if (slow) self.say(false, "ヘッドホンが再起動します。10 秒ほど切れます…", .{}) else self.say(false, "", .{});
    }

    /// attempt: 何回目の送り直しか
    fn sendSet(self: *Watch, attempt: u8) void {
        const v = self.verify orelse return;
        if (self.kind == .airpods) {
            const id: aap.Control = switch (v.field) {
                .anc => .listening_mode,
                .conversation => .conversation,
                .adaptive_volume => .adaptive_volume,
                .one_bud => .one_bud_anc,
                else => return,
            };
            // 新しい AirPods は「切」を選べないようにしてあるので、断られたら選べるようにしてから送り直す
            if (v.field == .anc and v.want == 1 and attempt > 0) _ = self.sendRaw(&aap.control(.allow_off, 1));
            const val = if (v.field == .anc) v.want else if (v.want == 1) @as(u8, 1) else 2;
            if (!self.sendRaw(&aap.control(id, val))) self.failConnect();
            return;
        }
        if (self.kind == .soundcore) {
            const on: u8 = @intFromBool(v.want == 1);
            switch (v.field) {
                .ldac => self.ask(sc.set.ldac, &.{on}),
                .latency => self.ask(sc.set.gaming, &.{on}),
                .dual => self.ask(sc.set.dual, &.{on}),
                .anc => {
                    var out: [2]sc.Modes = undefined;
                    for (sc.ancSteps(self.modes orelse return, v.want, &out)) |*m| self.ask(sc.set.modes, m);
                },
                else => {},
            }
            return;
        }
        const s = nt.set;
        switch (v.field) {
            .anc => self.ask(s.anc, &.{ 1, v.want, 0 }),
            .eq => if (self.st.model.cmf_eq) self.ask(s.eq_cmf, &.{ v.want, 0 }) else self.ask(s.eq, &.{ v.want, 0 }),
            .spatial => self.ask(s.spatial, &nt.spatialPayload(v.want)),
            .ldac => self.ask(s.ldac, &.{v.want}),
            .latency => self.ask(s.latency, &.{ if (v.want == 1) 1 else 2, 0 }),
            .dual => self.ask(s.dual, &.{v.want}),
            else => {},
        }
    }

    fn checkVerify(self: *Watch) void {
        const v = self.verify orelse return;
        if (self.cur(v.field) != v.want) return;
        self.verify = null;
        if (v.field != .ldac) return self.say(false, "", .{});
        self.say(false, "ヘッドホンの LDAC を{s}にしました", .{if (v.want == 1) "入" else "切"});
        if (self.kind == .soundcore) self.ask(sc.get.state, &.{}); // LDAC を入れると、2 台同時接続が切れる
        // 再起動のあと、音楽用のつながりまで戻るのを見届ける
        if (!self.audio.music()) self.wait = .{ .what = .card, .until = now() + 15_000, .relink_at = now() + 6000 };
    }

    /// 確かめる時刻が来た: まだなら読み直し、それでも違えば送り直す
    fn verifyTick(self: *Watch) void {
        const v = &(self.verify orelse return);
        const vp = &self.verify.?;
        if (self.kind == .soundcore and v.field == .ldac and v.tries > 0) {
            if (self.phase == .up) self.ask(sc.get.ldac, &.{});
            vp.tries -= 1;
            vp.at = now() + 2500;
            return;
        }
        if (!v.asked and self.kind == .soundcore) {
            self.ask(sc.get.state, &.{});
            vp.asked = true;
            vp.at = now() + 500;
            return;
        }
        if (!v.asked and v.field != .ldac and self.kind == .nothing) {
            self.ask(switch (v.field) {
                .anc => nt.get.anc,
                .eq => if (self.st.model.cmf_eq) nt.get.eq_cmf else nt.get.eq,
                .spatial => nt.get.spatial,
                .latency => nt.get.latency,
                else => nt.get.dual,
            }, &.{});
            vp.asked = true;
            vp.at = now() + 500;
            return;
        }
        if (v.tries == 0) {
            const never = self.cur(v.field) == null;
            self.verify = null;
            return self.say(true, "{s}", .{if (never) "変わったか確かめられません(ヘッドホンが答えません)" else "ヘッドホンが受け付けませんでした"});
        }
        vp.tries -= 1;
        vp.asked = false;
        vp.at = now() + 700;
        self.sendSet(1);
    }

    // ---- 音の側 ----

    fn checkWait(self: *Watch) void {
        const w = self.wait orelse return;
        const au = &self.audio;
        switch (w.what) {
            // 前のコーデックの出力がまだ残っているうちは待つ
            .profile => if (au.active == @as(u32, @intCast(w.want)) and au.node != null and self.codecMatches(@intCast(w.want))) {
                self.wait = null;
                self.say(false, "{s} に切り替えました", .{au.codec.get()});
            },
            .quality => if (au.quality == w.want) {
                self.wait = null;
                self.say(false, "", .{});
            },
            .card => if (au.music()) {
                self.wait = null;
                self.say(false, "設定を反映しました", .{});
            } else if (au.dev != null and au.node != null) {
                // 音楽用も選べるのに通話用になっている。音楽用が 1 つも無ければ、つなぎ直すまで待つ
                if (au.best()) |i| self.setCodec(i);
            },
        }
    }

    fn codecMatches(self: *const Watch, index: u32) bool {
        for (self.audio.profiles[0..self.audio.n]) |*p| if (p.index == index)
            return std.mem.eql(u8, p.codec.get(), self.audio.codec.get()) or std.mem.eql(u8, p.codec.get(), "標準");
        return false;
    }

    fn setCodec(self: *Watch, index: u32) void {
        const dev = self.audio.dev orelse return self.say(true, "PipeWire に音の機器が現れていません", .{});
        for (self.audio.profiles[0..self.audio.n]) |*p| {
            if (p.index == index) break;
        } else return self.say(true, "そのコーデックは今は選べません", .{});
        var a: [12]u8 = undefined;
        var b: [12]u8 = undefined;
        // wpctl は選んだものを WirePlumber に覚えさせる(次につないだときも同じ)
        if (!runOk(&.{ "wpctl", "set-profile", num(&a, dev), num(&b, index) })) return self.say(true, "wpctl で切り替えられませんでした", .{});
        self.wait = .{ .what = .profile, .want = index, .until = now() + 6000 };
        self.say(false, "切り替えています…", .{});
    }

    fn setQuality(self: *Watch, q: i64) void {
        const node = self.audio.node orelse return self.say(true, "LDAC でつないでいるときに選べます", .{});
        if (self.audio.quality == null) return self.say(true, "LDAC でつないでいるときに選べます", .{});
        var a: [12]u8 = undefined;
        var b: [32]u8 = undefined;
        const props = std.fmt.bufPrint(&b, "{{ quality: {d} }}", .{q}) catch return;
        if (!runOk(&.{ "pw-cli", "set-param", num(&a, node), "Props", props })) return self.say(true, "pw-cli で変えられませんでした", .{});
        // 次につないだときのために、設定ファイルにも書く
        var cf = self.conf orelse btaudio.Conf{};
        cf.quality = q;
        if (!self.writeConf(cf)) return;
        self.wait = .{ .what = .quality, .want = q, .until = now() + 3000 };
        self.say(false, "", .{});
    }

    fn writeConf(self: *Watch, cf: btaudio.Conf) bool {
        var b: [1024]u8 = undefined;
        var s = std.io.fixedBufferStream(&b);
        cf.write(s.writer()) catch return false;
        writeConfig(WP_FILE, s.getWritten()) catch |e| {
            self.say(true, "設定を書けませんでした({s})", .{@errorName(e)});
            return false;
        };
        self.conf = cf;
        return true;
    }

    fn setConf(self: *Watch, rate: u32) void {
        if (!self.writeConf(.{ .codecs = true, .rate = rate, .quality = if (self.conf) |x| x.quality else -1 })) return;
        if (rate == 48000) self.restoreRates() else self.allowRates();
        self.restartWp();
    }

    fn unsetConf(self: *Watch) void {
        deleteConfig(WP_FILE);
        self.conf = null;
        self.restoreRates();
        self.restartWp();
    }

    /// PipeWire 全体が 96 kHz などに切り替われるようにする(48 kHz だけだと、96 kHz の曲も 48 kHz に落としてから送る)
    fn allowRates(self: *Watch) void {
        var pb: [512]u8 = undefined;
        if (readConfig(PW_FILE, &pb) == null) {
            var b: [512]u8 = undefined;
            const t = std.fmt.bufPrint(&b, "# ame-shell のヘッドホンの設定が書いたファイル(ハイレゾの周波数を使えるようにする)\n" ++ PREV ++
                "{s}\ncontext.properties = {{\n  default.clock.allowed-rates = " ++ btaudio.ALLOWED ++ "\n}}\n", .{self.audio.allowed[0..self.audio.allowed_len]}) catch return;
            writeConfig(PW_FILE, t) catch |e| return self.say(true, "設定を書けませんでした({s})", .{@errorName(e)});
        }
        _ = runOk(&.{ "pw-metadata", "-n", "settings", "0", "clock.allowed-rates", btaudio.ALLOWED });
    }

    fn restoreRates(_: *Watch) void {
        var pb: [512]u8 = undefined;
        const t = readConfig(PW_FILE, &pb) orelse return;
        const i = std.mem.indexOf(u8, t, PREV);
        const prev = if (i) |x| std.mem.sliceTo(t[x + PREV.len ..], '\n') else "";
        if (prev.len > 0) _ = runOk(&.{ "pw-metadata", "-n", "settings", "0", "clock.allowed-rates", prev });
        deleteConfig(PW_FILE);
    }

    fn restartWp(self: *Watch) void {
        self.refreshBlocked();
        // つないだまま WirePlumber を再起動すると、BlueZ は音楽用(A2DP)だけを切ってつなぎ直さず、
        // 通話用(8 kHz のモノラル)だけが残る。先に切り、再起動のあとでつなぐ
        self.waitRelink(1500, "音の仕組みを再起動しています…");
        self.unlink();
        const ok = runOk(&.{ "dinitctl", "--user", "restart", "wireplumber" }) or runOk(&.{ "systemctl", "--user", "restart", "wireplumber" });
        self.waitRelink(1500, if (ok) "音の仕組みを再起動しています…" else "設定は書きました。WirePlumber を再起動できなかったので、ログインし直すと効きます");
    }

    /// Bluetooth を切る。機器との通信も閉じ、つなぎ直しが終わるころまで始めない
    fn unlink(self: *Watch) void {
        _ = runOk(&.{ "bluetoothctl", "--timeout", "6", "disconnect", self.mac });
        if (self.kind == .other) return;
        self.failConnect();
        self.deadline = now() + 6000;
    }

    /// ms あとにつなぎ、音楽用のつながりが現れるのを待つ。切る前にも呼び、変えている途中だと先に伝える
    /// (伝える前に切れると、画面は「機器がいなくなった」と見てこのコマンドを終わらせてしまう)
    fn waitRelink(self: *Watch, ms: i64, msg: []const u8) void {
        // 今まで見えていた機器は消えたものとして待つ(新しい番号で現れ直す)
        self.audio = .{ .mac = self.mac, .allowed = self.audio.allowed, .allowed_len = self.audio.allowed_len };
        self.wait = .{ .what = .card, .until = now() + ms + 15_000, .relink_at = now() + ms };
        self.say(false, "{s}", .{msg});
        self.emit() catch {};
    }

    /// ほかの設定ファイルが LDAC を候補から外しているか。名前の順で最後のものが効く
    fn refreshBlocked(self: *Watch) void {
        self.blocked = false;
        var last: [128]u8 = undefined;
        var last_len: usize = 0;
        var home: [512]u8 = undefined;
        const user = configPath(&home, "wireplumber") orelse return;
        for ([_][]const u8{ "/usr/share/wireplumber", "/etc/wireplumber", user }) |root| {
            var pb: [600]u8 = undefined;
            const path = std.fmt.bufPrint(&pb, "{s}/wireplumber.conf.d", .{root}) catch continue;
            var d = std.fs.cwd().openDir(path, .{ .iterate = true }) catch continue;
            defer d.close();
            var it = d.iterate();
            while (it.next() catch null) |e| {
                if (!std.mem.endsWith(u8, e.name, ".conf") or e.name.len > last.len or std.mem.endsWith(u8, WP_FILE, e.name)) continue;
                if (std.mem.order(u8, e.name, last[0..last_len]) == .lt) continue;
                const text = d.readFileAlloc(gpa, e.name, 256 << 10) catch continue;
                defer gpa.free(text);
                const has = btaudio.codecsHasLdac(text) orelse continue;
                self.blocked = !has;
                last_len = e.name.len;
                @memcpy(last[0..last_len], e.name);
            }
        }
    }

    // ---- 命令と状態 ----

    fn command(self: *Watch, line: []const u8) void {
        var it = std.mem.tokenizeAny(u8, line, " \r");
        const name = it.next() orelse return;
        const eq = std.mem.eql;
        if (eq(u8, name, "unconf")) return self.unsetConf();
        if (eq(u8, name, "relink")) {
            const msg = "音楽用につなぎ直しています…";
            self.waitRelink(1000, msg);
            self.unlink();
            return self.waitRelink(1000, msg);
        }
        const v = std.fmt.parseInt(i64, it.next() orelse return, 10) catch return;
        if (eq(u8, name, "codec")) {
            if (std.math.cast(u32, v)) |i| self.setCodec(i);
        } else if (eq(u8, name, "quality")) {
            if (v >= -1 and v <= 2) self.setQuality(v);
        } else if (eq(u8, name, "conf")) {
            for (btaudio.RATES) |r| if (r == v) return self.setConf(r);
        } else {
            const Range = struct { n: []const u8, f: Field, lo: i64, hi: i64 };
            const air = self.kind == .airpods or self.kind == .soundcore;
            for ([_]Range{
                .{ .n = "anc", .f = .anc, .lo = 1, .hi = if (air) 4 else 7 },
                .{ .n = "eq", .f = .eq, .lo = 0, .hi = 7 },
                .{ .n = "spatial", .f = .spatial, .lo = 0, .hi = 4 },
                .{ .n = "ldac", .f = .ldac, .lo = 0, .hi = 1 },
                .{ .n = "latency", .f = .latency, .lo = 0, .hi = 1 },
                .{ .n = "dual", .f = .dual, .lo = 0, .hi = 1 },
                .{ .n = "conversation", .f = .conversation, .lo = 0, .hi = 1 },
                .{ .n = "adaptive-volume", .f = .adaptive_volume, .lo = 0, .hi = 1 },
                .{ .n = "one-bud", .f = .one_bud, .lo = 0, .hi = 1 },
            }) |r| if (eq(u8, name, r.n) and v >= r.lo and v <= r.hi) return self.setField(r.f, @intCast(v));
        }
    }

    fn emit(self: *Watch) !void {
        self.dirty = false;
        const au = &self.audio;
        const P = struct { index: u32, codec: []const u8 };
        var ps: [12]P = undefined;
        for (au.profiles[0..au.n], 0..) |*p, i| ps[i] = .{ .index = p.index, .codec = p.codec.get() };
        // []const u8 のままだと文字列として書かれるので、数の並びにする
        var modes: [8]u16 = undefined;
        for (self.st.model.spatial, 0..) |m, i| modes[i] = m;
        var b: [4096]u8 = undefined;
        var s = std.io.fixedBufferStream(&b);
        try std.json.stringify(.{
            .kind = @tagName(self.kind),
            .link = switch (self.phase) {
                .none => "none",
                .up => "up",
                .connecting, .hello => "connecting",
                .idle => "down",
            },
            .battery = self.st.battery,
            .anc = self.st.anc,
            .eq = self.st.eq,
            .eq_cmf = self.st.model.cmf_eq,
            .spatial = self.st.spatial,
            .spatial_modes = modes[0..self.st.model.spatial.len],
            .ldac = bit(self.st.ldac),
            .latency = bit(self.st.latency),
            .dual = bit(self.st.dual),
            .conversation = self.conversation,
            .adaptive_volume = self.adaptive_volume,
            .one_bud = self.one_bud,
            .firmware = self.st.fw[0..self.st.fw_len],
            .profiles = ps[0..au.n],
            .active = au.active,
            .call = std.mem.startsWith(u8, au.active_name.get(), "headset"),
            .codec = au.codec.get(),
            .rate = au.rate,
            .running = au.running,
            .quality = au.quality,
            .conf_rate = if (self.conf) |x| x.rate else 0,
            .conf = self.conf != null,
            .blocked = self.blocked and !(self.conf != null and self.conf.?.codecs),
            .busy = self.verify != null or self.wait != null,
            // 音の機器が替わる途中(この間はコーデックなどを押せない)
            .switching = self.wait != null and self.wait.?.what != .quality,
            .msg = self.msg[0..self.msg_len],
            .err = self.err,
        }, .{}, s.writer());
        try s.writer().writeByte('\n');
        try std.io.getStdOut().writeAll(s.getWritten());
    }

    /// 次に起きる時刻(無ければ null)
    fn nextDeadline(self: *const Watch) ?i64 {
        var t: ?i64 = null;
        const add = struct {
            fn f(p: *?i64, x: i64) void {
                p.* = if (p.*) |y| @min(y, x) else x;
            }
        }.f;
        switch (self.phase) {
            .idle, .connecting, .hello => add(&t, self.deadline),
            else => {},
        }
        if (self.inflight != null) add(&t, self.inflight_until);
        if (self.verify) |v| add(&t, v.at);
        if (self.wait) |w| add(&t, if (w.relink_at != 0) w.relink_at else w.until);
        return t;
    }

    fn tick(self: *Watch) void {
        const t = now();
        if (t >= self.deadline) switch (self.phase) {
            .idle => self.startConnect(),
            .connecting => self.failConnect(),
            .hello => if (self.kind == .airpods) self.becameUp() else self.failConnect(),
            else => {},
        };
        if (self.inflight != null and t >= self.inflight_until) self.inflight = null; // 答えない = その機能が無い
        if (self.verify) |v| if (t >= v.at) self.verifyTick();
        if (self.wait) |*w| {
            if (w.relink_at != 0 and t >= w.relink_at) {
                // 2 回目からは、いちど切ってからつなぐ
                if (w.relinks > 0) {
                    self.unlink();
                    std.time.sleep(std.time.ns_per_s);
                }
                w.relinks += 1;
                _ = runOk(&.{ "bluetoothctl", "--timeout", "8", "connect", self.mac });
                w.relink_at = if (w.relinks < 3) now() + 6000 else 0;
                w.until = now() + 10_000;
            } else if (t >= w.until) {
                const what = w.what;
                self.wait = null;
                self.say(true, "{s}", .{switch (what) {
                    .profile => "切り替わりませんでした。ヘッドホンの側でそのコーデックが切になっていないか見てください",
                    .quality => "音質が変わりませんでした",
                    .card => "音楽用につながりません。ヘッドホンの電源を入れ直してから、つなぎ直してください",
                }});
            }
        }
    }
};

fn num(b: []u8, v: u32) []const u8 {
    return std.fmt.bufPrint(b, "{d}", .{v}) catch unreachable;
}

fn configPath(b: []u8, rel: []const u8) ?[]const u8 {
    if (posix.getenv("XDG_CONFIG_HOME")) |x| if (x.len > 0) return std.fmt.bufPrint(b, "{s}/{s}", .{ x, rel }) catch null;
    return std.fmt.bufPrint(b, "{s}/.config/{s}", .{ posix.getenv("HOME") orelse return null, rel }) catch null;
}

fn readConfig(rel: []const u8, out: []u8) ?[]const u8 {
    var b: [512]u8 = undefined;
    return std.fs.cwd().readFile(configPath(&b, rel) orelse return null, out) catch null;
}

fn writeConfig(rel: []const u8, text: []const u8) !void {
    var b: [512]u8 = undefined;
    const path = configPath(&b, rel) orelse return error.NoHome;
    try std.fs.cwd().makePath(std.fs.path.dirname(path).?);
    var f = try std.fs.cwd().atomicFile(path, .{});
    defer f.deinit();
    try f.file.writeAll(text);
    try f.finish();
}

fn deleteConfig(rel: []const u8) void {
    var b: [512]u8 = undefined;
    std.fs.cwd().deleteFile(configPath(&b, rel) orelse return) catch {};
}

/// bluetoothctl info から種類と(BlueZ が知っていれば)電池
fn identify(w: *Watch) void {
    const info = run(&.{ "bluetoothctl", "info", w.mac }) orelse return;
    defer gpa.free(info);
    w.kind = classify(info);
    if (soundcoreUuid(info)) |u| w.sc_uuid = u;
    if (std.mem.indexOf(u8, info, "eadphone") != null) w.channels = .{ 28, 15 };
    w.st.battery[0].level = batteryPercent(info);
}

fn classify(info: []const u8) Kind {
    if (std.ascii.indexOfIgnoreCase(info, AAP_UUID) != null) return .airpods;
    if (std.ascii.indexOfIgnoreCase(info, NOTHING_UUID) != null) return .nothing;
    if (soundcoreUuid(info) != null) return .soundcore;
    var it = std.mem.splitScalar(u8, info, '\n');
    while (it.next()) |raw| {
        const l = std.mem.trim(u8, raw, " \t\r");
        if (!std.mem.startsWith(u8, l, "Name: ")) continue;
        for ([_][]const u8{ "CMF ", "Nothing ", "Ear (" }) |p| if (std.mem.startsWith(u8, l["Name: ".len..], p)) return .nothing;
        if (std.ascii.startsWithIgnoreCase(l["Name: ".len..], "soundcore ")) return .soundcore;
    }
    return .other;
}

/// 機器が出している操作の口の UUID(後ろの 5 けたは機種で違う)
fn soundcoreUuid(info: []const u8) ?[36]u8 {
    const i = std.ascii.indexOfIgnoreCase(info, sc.UUID_PREFIX) orelse return null;
    return if (i + 36 <= info.len) info[i..][0..36].* else null;
}

/// 「Battery Percentage: 0x37 (55)」
fn batteryPercent(info: []const u8) ?u8 {
    const key = "Battery Percentage: ";
    const l = std.mem.sliceTo(info[(std.mem.indexOf(u8, info, key) orelse return null) + key.len ..], '\n');
    const a = std.mem.indexOfScalar(u8, l, '(') orelse return null;
    const v = std.fmt.parseInt(u8, std.mem.sliceTo(l[a + 1 ..], ')'), 10) catch return null;
    return if (v <= 100) v else null;
}

/// pw-dump の出力を配列 1 つずつに切る。配列の始まりと終わりは、行の頭の [ と ]
const Docs = struct {
    buf: std.ArrayListUnmanaged(u8) = .{},

    fn feed(self: *Docs, data: []const u8, au: *btaudio.Audio) !void {
        // 終わりの行は、足した分のどこかに現れる(直前の 1 バイトの改行も見る)
        var from = self.buf.items.len -| 1;
        try self.buf.appendSlice(gpa, data);
        while (std.mem.indexOfPos(u8, self.buf.items, from, "\n]")) |e| {
            au.apply(gpa, self.buf.items[0 .. e + 2]);
            std.mem.copyForwards(u8, self.buf.items, self.buf.items[e + 2 ..]);
            self.buf.items.len -= e + 2;
            from = 0;
        }
        if (self.buf.items.len > 8 << 20) self.buf.clearAndFree(gpa); // 壊れた出力をためない
    }
};

fn watch(mac: []const u8, bd: [6]u8) !void {
    var w = Watch{ .mac = mac, .bd = bd, .audio = .{ .mac = mac } };
    var fb: [1024]u8 = undefined;
    if (readConfig(WP_FILE, &fb)) |t| w.conf = btaudio.Conf.parse(t);
    w.refreshBlocked();
    identify(&w);
    if (w.kind != .other) w.phase = .idle; // すぐつなぐ(deadline = 0)
    defer if (w.fd >= 0) posix.close(w.fd);
    // つなぎ直しの途中で画面が閉じられても、切ったままにはしない
    defer if (w.wait) |x| if (x.what == .card and x.relink_at != 0) {
        _ = runOk(&.{ "bluetoothctl", "--timeout", "8", "connect", mac });
    };

    var dump = std.process.Child.init(&.{ "pw-dump", "-m", "-N" }, gpa);
    dump.stdout_behavior = .Pipe;
    dump.stderr_behavior = .Ignore;
    var dump_fd: posix.fd_t = -1;
    if (dump.spawn()) |_| dump_fd = dump.stdout.?.handle else |_| w.say(true, "pw-dump がないため、コーデックは分かりません", .{});
    defer if (dump_fd >= 0) {
        _ = dump.kill() catch {};
    };
    var docs = Docs{};
    var line: [256]u8 = undefined;
    var line_len: usize = 0;

    while (!quit.load(.acquire)) {
        w.tick();
        w.pump();
        if (w.dirty) w.emit() catch return; // 読む側がいなくなった
        var pfd = [_]posix.pollfd{
            .{ .fd = 0, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = dump_fd, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = w.fd, .events = if (w.phase == .connecting) posix.POLL.OUT else posix.POLL.IN, .revents = 0 },
        };
        const timeout: i32 = if (w.nextDeadline()) |t| @intCast(std.math.clamp(t - now(), 0, 60_000)) else -1;
        _ = posix.ppoll(&pfd, if (timeout < 0) null else &.{ .tv_sec = @divTrunc(timeout, 1000), .tv_nsec = @as(isize, @rem(timeout, 1000)) * std.time.ns_per_ms }, null) catch |e| {
            if (e == error.SignalInterrupt) continue;
            return e;
        };
        if (pfd[2].revents != 0) {
            if (w.phase == .connecting) w.connected() else w.readable();
        }
        if (pfd[1].revents != 0) {
            var b: [64 << 10]u8 = undefined;
            const n = posix.read(dump_fd, &b) catch 0;
            if (n == 0) {
                // PipeWire が止まった
                _ = dump.wait() catch {};
                dump_fd = -1;
                w.audio = .{ .mac = mac };
                w.say(true, "PipeWire が止まりました。開き直してください", .{});
            } else {
                const before = w.audio;
                try docs.feed(b[0..n], &w.audio);
                if (!std.meta.eql(before, w.audio)) w.dirty = true;
                w.checkWait();
            }
        }
        if (pfd[0].revents != 0) {
            const n = posix.read(0, line[line_len..]) catch 0;
            if (n == 0) return;
            line_len += n;
            while (std.mem.indexOfScalar(u8, line[0..line_len], '\n')) |e| {
                w.command(line[0..e]);
                std.mem.copyForwards(u8, line[0 .. line_len - e - 1], line[e + 1 .. line_len]);
                line_len -= e + 1;
            }
            if (line_len == line.len) line_len = 0;
        }
    }
}

fn profile(mac: []const u8) !u8 {
    const text = run(&.{ "pw-dump", "-N" }) orelse return 1;
    defer gpa.free(text);
    var au = btaudio.Audio{ .mac = mac };
    au.apply(gpa, text);
    if (au.dev == null) return 1;
    try std.io.getStdOut().writer().print("{s}\n", .{au.active_name.get()});
    return 0;
}

fn onSignal(_: c_int) callconv(.C) void {
    quit.store(true, .release);
}

pub fn main() !u8 {
    if (builtin.os.tag != .linux) {
        std.io.getStdErr().writeAll("ame-headset: Linux だけで使えます\n") catch {};
        return 2;
    }
    const args = try std.process.argsAlloc(gpa);
    const bd = if (args.len == 3) parseAddr(args[2]) else null;
    if (bd != null and std.mem.eql(u8, args[1], "profile")) return profile(args[2]);
    if (bd != null and std.mem.eql(u8, args[1], "watch")) {
        const act = posix.Sigaction{ .handler = .{ .handler = onSignal }, .mask = posix.empty_sigset, .flags = 0 };
        try posix.sigaction(posix.SIG.TERM, &act, null);
        try posix.sigaction(posix.SIG.INT, &act, null);
        try watch(args[2], bd.?);
        return 0;
    }
    std.io.getStdErr().writeAll("使い方: ame-headset watch <番地>\n        ame-headset profile <番地>\n") catch {};
    return 2;
}

test "種類と電池を bluetoothctl info から読む" {
    try std.testing.expectEqual(Kind.nothing, classify("Device X\n\tName: CMF Headphone Pro\n\tAlias: x\n"));
    try std.testing.expectEqual(Kind.airpods, classify("\tName: x\n\tUUID: Vendor specific (74ec2172-0bad-4d01-8f77-997b2be0722a)\n"));
    try std.testing.expectEqual(Kind.other, classify("\tName: WH-1000XM5\n"));
    const l4 = "\tName: soundcore Liberty 4 NC\n\tUUID: Vendor specific           (0cf12d31-fac3-4553-bd80-d6832e7b3947)\n";
    try std.testing.expectEqual(Kind.soundcore, classify(l4));
    try std.testing.expectEqualStrings("0cf12d31-fac3-4553-bd80-d6832e7b3947", &soundcoreUuid(l4).?);
    try std.testing.expectEqual(Kind.soundcore, classify("\tName: soundcore Liberty 4 NC\n"));
    try std.testing.expectEqual(@as(?u8, 55), batteryPercent("\tBattery Percentage: 0x37 (55)\n"));
    try std.testing.expectEqual(@as(?u8, null), batteryPercent("\tName: x\n"));
}

test "pw-dump の出力を切れ目に関わらず読む" {
    const s = "[\n  { \"id\": 70, \"type\": \"PipeWire:Interface:Device\", \"info\": { \"props\": { \"api.bluez5.address\": \"AA:BB:CC:DD:EE:FF\" } } }\n]\n[\n  { \"id\": 70, \"info\": null }\n]\n";
    for ([_]usize{ 1, 5, 1000 }) |step| {
        var au = btaudio.Audio{ .mac = "AA:BB:CC:DD:EE:FF" };
        var d = Docs{};
        defer d.buf.deinit(gpa);
        var seen = false;
        var i: usize = 0;
        while (i < s.len) : (i += step) {
            try d.feed(s[i..@min(s.len, i + step)], &au);
            if (au.dev != null) seen = true;
        }
        try std.testing.expect(au.dev == null and (seen or step == 1000));
    }
}
