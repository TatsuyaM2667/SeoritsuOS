// Anker Soundcore のイヤホン・ヘッドホンの通信(Bluetooth の RFCOMM)の組み立てと読み取り。OS にも画面にも依存しない
// (つなぐのは ame-headset コマンド)。形は OpenSCQ30(GPL-3.0、https://github.com/Oppzippy/OpenSCQ30)の解析による:
//   08 ee 00 00 00(機器からは 09 ff 00 00 01)| 命令 2 バイト | 全体の長さ u16(リトルエンディアン)| 中身 | 全部の和の下位 1 バイト
//   返事の命令は、頼んだ命令と同じ。設定への返事は中身が無いので、必ず読み直して確かめる。
// LDAC の入・切はどの機種も同じ命令。電池やノイズ制御の並びは機種で違うので、分かっている Liberty 4 NC(A3947)だけ読む。
const std = @import("std");
const nothing = @import("nothing.zig");

pub const get = struct {
    /// 状態の全部。どの機種も答える
    pub const state: u16 = 0x0101;
    pub const battery: u16 = 0x0103;
    pub const charging: u16 = 0x0104;
    pub const ldac: u16 = 0x017F;
    pub const modes: u16 = 0x0601;
};
pub const set = struct {
    pub const ldac: u16 = 0x01FF;
    pub const modes: u16 = 0x0681;
    pub const dual: u16 = 0x0B84;
    /// ゲームモード(低遅延)
    pub const gaming: u16 = 0x1085;
};

/// 操作の口の UUID の頭。後ろの 5 けたは機種で違う(Liberty 4 NC は b3947)
pub const UUID_PREFIX = "0cf12d31-fac3-4553-bd80-d6832e7";
/// 頭が合うものが無い機種は、ふつうのシリアルの口
pub const UUID_SPP = "00001101-0000-1000-8000-00805f9b34fb";

const TO = [_]u8{ 0x08, 0xee, 0, 0, 0 };
const FROM = [_]u8{ 0x09, 0xff, 0, 0, 1 };
const HEAD = 9;
const MAX = 1024;

fn sum(b: []const u8) u8 {
    var s: u8 = 0;
    for (b) |x| s +%= x;
    return s;
}

fn frame(buf: []u8, dir: [5]u8, cmd: u16, payload: []const u8) []const u8 {
    const n = HEAD + payload.len + 1;
    buf[0..5].* = dir;
    std.mem.writeInt(u16, buf[5..7], cmd, .big);
    std.mem.writeInt(u16, buf[7..9], @intCast(n), .little);
    @memcpy(buf[HEAD..][0..payload.len], payload);
    buf[n - 1] = sum(buf[0 .. n - 1]);
    return buf[0..n];
}

/// 送る 1 つ。buf は payload + 10 バイト以上
pub fn build(buf: []u8, cmd: u16, payload: []const u8) []const u8 {
    return frame(buf, TO, cmd, payload);
}

/// 機器の側の形(試験用の偽の機器が使う)
pub fn reply(buf: []u8, cmd: u16, payload: []const u8) []const u8 {
    return frame(buf, FROM, cmd, payload);
}

/// 届いたバイト列から 1 つずつ取り出す(区切れて届いても、続きを待つ)
pub const Parser = struct {
    /// 読む向き(偽の機器は TO を読む)
    dir: [5]u8 = FROM,
    buf: [MAX + 64]u8 = undefined,
    len: usize = 0,
    /// 前回返した分(次に呼ばれたときに捨てる。返した payload が buf を指すため)
    used: usize = 0,

    pub const device = Parser{ .dir = TO };

    /// 入った分だけ受け取る(残りは next を呼んでから、もう一度)
    pub fn feed(self: *Parser, data: []const u8) usize {
        self.drop(self.used);
        self.used = 0;
        const n = @min(data.len, self.buf.len - self.len);
        @memcpy(self.buf[self.len..][0..n], data[0..n]);
        self.len += n;
        return n;
    }

    fn drop(self: *Parser, n: usize) void {
        std.mem.copyForwards(u8, self.buf[0 .. self.len - n], self.buf[n..self.len]);
        self.len -= n;
    }

    pub fn next(self: *Parser) ?nothing.Frame {
        self.drop(self.used);
        self.used = 0;
        while (true) {
            const at = std.mem.indexOfScalar(u8, self.buf[0..self.len], self.dir[0]) orelse self.len;
            self.drop(at);
            if (self.len < HEAD) return null;
            const total = std.mem.readInt(u16, self.buf[7..9], .little);
            if (!std.mem.eql(u8, self.buf[0..5], &self.dir) or total < HEAD + 1 or total > MAX) {
                self.drop(1);
                continue;
            }
            if (self.len < total) return null;
            if (self.buf[total - 1] != sum(self.buf[0 .. total - 1])) {
                self.drop(1);
                continue;
            }
            self.used = total;
            return .{ .cmd = std.mem.readInt(u16, self.buf[5..7], .big), .payload = self.buf[HEAD .. total - 1] };
        }
    }
};

/// ノイズ制御の 7 バイト: モード(0 ノイズ除去 / 1 外音 / 2 切)・強さ・外音の種類・ノイズ除去の種類(0 手動 / 1 適応 / 2 乗り物)・
/// 風の音・まわりの検知・乗り物の種類
pub const Modes = [7]u8;

/// 画面での番号(AirPods と同じ): 1 切 / 2 ノイズ除去 / 3 外音 / 4 適応
pub fn ancOf(m: Modes) ?u8 {
    return switch (m[0]) {
        0 => if (m[3] == 1) 4 else 2,
        1 => 3,
        2 => 1,
        else => null,
    };
}

/// anc にするために順に送るもの。種類はノイズ除去のときしか変えられないので、先にモード、次に種類の 2 つになることがある
pub fn ancSteps(now: Modes, anc: u8, out: *[2]Modes) []const Modes {
    out[0] = now;
    out[0][0] = switch (anc) {
        1 => 2,
        3 => 1,
        else => 0,
    };
    if (anc != 2 and anc != 4) return out[0..1];
    const kind: u8 = if (anc == 4) 1 else if (now[3] == 1) 0 else now[3];
    if (kind == now[3]) return out[0..1];
    out[1] = out[0];
    out[1][3] = kind;
    return if (now[0] == 0) out[1..2] else out[0..2];
}

/// Liberty 4 NC の状態(get.state の中身)での場所
const A3947 = struct {
    const battery = 2; // 左・右(0〜5)、続けて充電中か(左・右)
    const firmware = 6;
    const serial = 16; // 頭の 4 文字が機種の番号
    const modes = 126;
    const case_battery = 139;
    const gaming = 143;
    const dual = 147;
};

/// 1 つ読んで st に入れる。状態に関わるものだったら true
pub fn apply(st: *nothing.State, modes: *?Modes, f: nothing.Frame) bool {
    const p = f.payload;
    switch (f.cmd) {
        get.state => {
            const L = A3947;
            if (p.len <= L.dual or !std.mem.eql(u8, p[L.serial..][0..4], "3947")) return false;
            levels(st, p[L.battery..][0..2]);
            for (p[L.battery + 2 ..][0..2], 1..) |x, i| st.battery[i].charging = x == 1;
            st.battery[3].level = percent(p[L.case_battery]);
            modes.* = p[L.modes..][0..7].*;
            st.anc = ancOf(modes.*.?);
            st.latency = p[L.gaming] == 1;
            st.dual = p[L.dual] == 1;
            const fw = p[L.firmware..][0..5];
            for (fw) |ch| if (ch < 0x20 or ch > 0x7E) return true;
            @memcpy(st.fw[0..fw.len], fw);
            st.fw_len = fw.len;
        },
        get.battery => if (p.len >= 2 and modes.* != null) levels(st, p[0..2]) else return false,
        get.charging => if (p.len >= 2 and modes.* != null) {
            for (p[0..2], 1..) |x, i| st.battery[i].charging = x == 1;
        } else return false,
        get.modes => {
            if (p.len != 7 or modes.* == null) return false;
            modes.* = p[0..7].*;
            st.anc = ancOf(modes.*.?);
        },
        get.ldac => st.ldac = if (p.len > 0) p[0] == 1 else return false,
        else => return false,
    }
    return true;
}

fn levels(st: *nothing.State, p: *const [2]u8) void {
    for (p, 1..) |x, i| st.battery[i].level = percent(x);
}

/// 電池は 5 段階
fn percent(x: u8) ?u8 {
    return if (x <= 5) x * 20 else null;
}

// ---- 操作の口のチャンネルを機器に聞く(SDP) ----

/// uuid の口の「つなぎ方」だけを聞く。PSM 1 の L2CAP に送る
pub fn sdpRequest(buf: *[32]u8, uuid: []const u8) ?[]const u8 {
    if (uuid.len != 36) return null;
    var id: [16]u8 = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < uuid.len) {
        if (uuid[i] == '-') {
            i += 1;
            continue;
        }
        if (n == id.len or i + 2 > uuid.len) return null;
        id[n] = std.fmt.parseInt(u8, uuid[i..][0..2], 16) catch return null;
        n += 1;
        i += 2;
    }
    if (n != id.len) return null;
    // 6 = 探して属性を返す、番号 1、残り 27 バイト | 並び { UUID } | 返事は 1008 バイトまで | 並び { 属性 4 } | 続きなし
    buf.* = [_]u8{ 6, 0, 1, 0, 27, 0x35, 17, 0x1C } ++ id ++ [_]u8{ 0x03, 0xF0, 0x35, 3, 0x09, 0, 4, 0 };
    return buf;
}

/// 返事から RFCOMM のチャンネルを取り出す(UUID 0003 のすぐ後ろの 1 バイトの数)
pub fn sdpChannel(resp: []const u8) ?u8 {
    if (resp.len < 5 or resp[0] != 7) return null;
    const at = std.mem.indexOf(u8, resp, &.{ 0x19, 0, 3, 0x08 }) orelse return null;
    if (at + 4 >= resp.len) return null;
    const ch = resp[at + 4];
    return if (ch >= 1 and ch <= 30) ch else null;
}

const T = std.testing;

/// OpenSCQ30 の試験にある、実機の Liberty 4 NC の状態
pub const SAMPLE = [_]u8{
    1,   1,   2,   4,   0,   0,   48,  53,  46,  56,  56,  48,  53,  46,  56,  56,  51,  57,  52,  55,  66,  54,  54,
    50,  70,  68,  67,  67,  69,  69,  69,  56,  48,  48,  46,  48,  48,  254, 254, 120, 120, 120, 120, 120, 120, 120,
    120, 120, 120, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 0,   1,   112, 117, 140, 148, 150, 142, 134, 131,
    60,  60,  112, 117, 140, 148, 150, 142, 134, 131, 60,  60,  104, 100, 34,  64,  0,   112, 117, 140, 148, 150, 142,
    134, 131, 60,  60,  112, 117, 140, 148, 150, 142, 134, 131, 60,  60,  0,   0,   18,  17,  102, 17,  101, 17,  50,
    17,  51,  17,  68,  17,  68,  0,   33,  0,   32,  53,  0,   80,  1,   0,   1,   1,   3,   0,   0,   0,   0,   255,
    1,   2,   49,  1,   0,   0,   1,   0,   0,   1,   0,   1,   80,  1,   0,   0,   1,   1,   1,   1,   255,
};

test "Liberty 4 NC の状態を読む" {
    var b: [256]u8 = undefined;
    const whole = [_]u8{ 0x09, 0x00 } ++ [_]u8{0x09} ** 3; // 頭のごみ
    const f = reply(&b, get.state, &SAMPLE);
    for ([_]usize{ 1, 7, 300 }) |step| {
        var p = Parser{};
        var st = nothing.State{};
        var modes: ?Modes = null;
        _ = p.feed(&whole);
        var i: usize = 0;
        var n: usize = 0;
        while (i < f.len) {
            i += p.feed(f[i..@min(f.len, i + step)]);
            while (p.next()) |x| {
                try T.expect(apply(&st, &modes, x));
                n += 1;
            }
        }
        try T.expectEqual(@as(usize, 1), n);
        try T.expectEqual(@as(?u8, 40), st.battery[1].level);
        try T.expectEqual(@as(?u8, 80), st.battery[2].level);
        try T.expectEqual(@as(?u8, 40), st.battery[3].level);
        try T.expect(!st.battery[1].charging and st.latency.? == false and st.dual.? == true);
        try T.expectEqual(Modes{ 0, 0x50, 1, 0, 1, 1, 3 }, modes.?);
        try T.expectEqual(@as(?u8, 2), st.anc);
        try T.expectEqualStrings("05.88", st.fw[0..st.fw_len]);
        try T.expect(st.ldac == null);
        try T.expect(apply(&st, &modes, .{ .cmd = get.ldac, .payload = &.{1} }) and st.ldac.?);
    }
}

test "ほかの機種・短いもの・壊れたものは読まない" {
    var st = nothing.State{};
    var modes: ?Modes = null;
    var other = SAMPLE;
    other[19] = '8';
    try T.expect(!apply(&st, &modes, .{ .cmd = get.state, .payload = &other }));
    try T.expect(!apply(&st, &modes, .{ .cmd = get.state, .payload = SAMPLE[0..100] }));
    try T.expect(!apply(&st, &modes, .{ .cmd = get.battery, .payload = &.{ 5, 5 } })); // 並びの分からない機種
    try T.expect(!apply(&st, &modes, .{ .cmd = set.ldac, .payload = &.{} }));
    try T.expect(st.anc == null and st.battery[1].level == null);
    var b: [32]u8 = undefined;
    var p = Parser{};
    const f = reply(&b, get.ldac, &.{1});
    b[9] = 0; // 和が合わない
    _ = p.feed(b[0..f.len]);
    try T.expect(p.next() == null);
}

test "送る形とノイズ制御の順番" {
    var b: [32]u8 = undefined;
    try T.expectEqualSlices(u8, &.{ 0x08, 0xee, 0, 0, 0, 1, 1, 0x0a, 0, 0x02 }, build(&b, get.state, &.{}));
    try T.expectEqualSlices(u8, &.{ 0x08, 0xee, 0, 0, 0, 1, 0xff, 0x0b, 0, 1, 0x02 }, build(&b, set.ldac, &.{1}));
    const now = Modes{ 0, 0x50, 1, 0, 1, 1, 3 };
    var out: [2]Modes = undefined;
    // OpenSCQ30 が「切」にするときと同じ
    try T.expectEqualSlices(Modes, &.{.{ 2, 0x50, 1, 0, 1, 1, 3 }}, ancSteps(now, 1, &out));
    try T.expectEqualSlices(Modes, &.{.{ 0, 0x50, 1, 1, 1, 1, 3 }}, ancSteps(now, 4, &out));
    // 外音から適応へは、先にノイズ除去にする
    const thru = Modes{ 1, 0x50, 1, 0, 1, 1, 3 };
    try T.expectEqualSlices(Modes, &.{ .{ 0, 0x50, 1, 0, 1, 1, 3 }, .{ 0, 0x50, 1, 1, 1, 1, 3 } }, ancSteps(thru, 4, &out));
    for ([_]u8{ 1, 2, 3, 4 }) |v| {
        const s = ancSteps(thru, v, &out);
        try T.expectEqual(@as(?u8, v), ancOf(s[s.len - 1]));
    }
}

test "操作の口のチャンネルを聞く" {
    var b: [32]u8 = undefined;
    const q = sdpRequest(&b, UUID_PREFIX ++ "b3947").?;
    try T.expectEqual(@as(usize, 5 + 27), q.len);
    try T.expectEqual(q.len - 5, q[4]);
    try T.expectEqualSlices(u8, &.{ 0x35, 0x11, 0x1c, 0x0c, 0xf1, 0x2d, 0x31 }, q[5..12]);
    try T.expectEqualSlices(u8, &.{ 0x7b, 0x39, 0x47, 0x03, 0xf0, 0x35, 0x03, 0x09, 0, 4, 0 }, q[21..32]);
    try T.expect(sdpRequest(&b, "0cf12d31") == null and sdpRequest(&b, "zz" ++ UUID_SPP[2..]) == null);
    // 返事: 属性 4 = { { L2CAP } { RFCOMM, 12 } }
    const r = [_]u8{ 7, 0, 1, 0, 24, 0, 21, 0x35, 19, 0x35, 17, 0x09, 0, 4, 0x35, 12, 0x35, 3, 0x19, 1, 0, 0x35, 5, 0x19, 0, 3, 0x08, 12, 0 };
    try T.expectEqual(@as(?u8, 12), sdpChannel(&r));
    try T.expect(sdpChannel(&.{ 7, 0, 1, 0, 3, 0, 2, 0x35, 0, 0 }) == null); // その口が無い
    try T.expect(sdpChannel(r[0..27]) == null and sdpChannel(&.{ 1, 0, 1, 0, 2, 0, 3 }) == null);
}
