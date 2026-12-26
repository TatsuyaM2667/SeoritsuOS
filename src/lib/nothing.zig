// Nothing / CMF のヘッドホン・イヤホンの通信(Bluetooth の RFCOMM)の組み立てと読み取り。OS にも画面にも依存しない
// (つなぐのは ame-headset コマンド)。形は公開されている解析の結果(cmfctl の FINDINGS、CMF Headphone Pro B175)による:
//   55 | flags | 01 | 命令 u16 | 長さ u16 | 番号 | 中身 | CRC-16/MODBUS(flags & 0x60 のときだけ)   数はすべてリトルエンディアン
//   返事の命令は、頼んだ命令の最上位ビットを落としたもの。0xE0xx は機器からの知らせ(CRC なし)
// 「受け取った」の返事は効いた証拠にならない(効かない命令にも返る)ので、必ず読み直して確かめる。
const std = @import("std");

pub const MAX_PAYLOAD = 512;

pub const get = struct {
    /// 最初に送る。これに答えるチャンネルが操作の口(B175 は 28、イヤホンは 15)
    pub const protocol: u16 = 0xC001;
    pub const battery: u16 = 0xC007;
    pub const anc: u16 = 0xC01E;
    pub const eq: u16 = 0xC01F;
    pub const dual: u16 = 0xC027;
    pub const ldac: u16 = 0xC029;
    pub const latency: u16 = 0xC041;
    pub const firmware: u16 = 0xC042;
    pub const spatial: u16 = 0xC04F;
};
pub const set = struct {
    pub const anc: u16 = 0xF00F;
    pub const eq: u16 = 0xF010;
    pub const dual: u16 = 0xF01A;
    /// 書くとヘッドホンが再起動する(6〜9 秒切れる)
    pub const ldac: u16 = 0xF01C;
    /// eq が効かない版のための別の命令
    pub const eq_dirac: u16 = 0xF01D;
    pub const latency: u16 = 0xF040;
    pub const spatial: u16 = 0xF052;
};
const EV_BATTERY: u16 = 0xE001;
const EV_ANC: u16 = 0xE003;

pub fn crc16(data: []const u8) u16 {
    var crc: u16 = 0xFFFF;
    for (data) |b| {
        crc ^= b;
        for (0..8) |_| crc = if (crc & 1 != 0) (crc >> 1) ^ 0xA001 else crc >> 1;
    }
    return crc;
}

/// 送る 1 つ。buf は payload + 10 バイト以上
pub fn build(buf: []u8, cmd: u16, seq: u8, payload: []const u8) []const u8 {
    buf[0..3].* = .{ 0x55, 0x60, 0x01 };
    std.mem.writeInt(u16, buf[3..5], cmd, .little);
    std.mem.writeInt(u16, buf[5..7], @intCast(payload.len), .little);
    buf[7] = seq;
    @memcpy(buf[8..][0..payload.len], payload);
    const n = 8 + payload.len;
    std.mem.writeInt(u16, buf[n..][0..2], crc16(buf[0..n]), .little);
    return buf[0 .. n + 2];
}

pub const Frame = struct { cmd: u16, payload: []const u8 };

/// 届いたバイト列から 1 つずつ取り出す(区切れて届いても、続きを待つ)
pub const Parser = struct {
    buf: [MAX_PAYLOAD + 16]u8 = undefined,
    len: usize = 0,
    /// 前回返した分(次に呼ばれたときに捨てる。返した payload が buf を指すため)
    used: usize = 0,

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

    pub fn next(self: *Parser) ?Frame {
        self.drop(self.used);
        self.used = 0;
        while (true) {
            const at = std.mem.indexOfScalar(u8, self.buf[0..self.len], 0x55) orelse self.len;
            self.drop(at);
            if (self.len < 8) return null;
            const plen = std.mem.readInt(u16, self.buf[5..7], .little);
            if (plen > MAX_PAYLOAD) {
                self.drop(1);
                continue;
            }
            const crc = self.buf[1] & 0x60 != 0;
            const total = 8 + @as(usize, plen) + @as(usize, if (crc) 2 else 0);
            if (self.len < total) return null;
            if (crc and std.mem.readInt(u16, self.buf[total - 2 ..][0..2], .little) != crc16(self.buf[0 .. total - 2])) {
                self.drop(1);
                continue;
            }
            self.used = total;
            return .{ .cmd = std.mem.readInt(u16, self.buf[3..5], .little), .payload = self.buf[8..][0..plen] };
        }
    }
};

pub const Battery = struct { level: ?u8 = null, charging: bool = false };

/// 機器の今の状態。null = 答えない(その機能が無い)か、まだ読んでいない
pub const State = struct {
    /// 本体・左・右・ケース
    battery: [4]Battery = .{.{}} ** 4,
    anc: ?u8 = null,
    eq: ?u8 = null,
    /// 0 切 / 1 入 / 2 入 + 頭の動きに合わせる
    spatial: ?u8 = null,
    ldac: ?bool = null,
    latency: ?bool = null,
    dual: ?bool = null,
    fw: [24]u8 = undefined,
    fw_len: usize = 0,

    /// 1 つ読む。状態に関わるものだったら true
    pub fn apply(self: *State, f: Frame) bool {
        const p = f.payload;
        // 返事は最上位ビットが落ちているので、頼んだ命令に戻して比べる(知らせ 0xE0xx はそのまま)
        switch (f.cmd | 0x8000) {
            get.battery, EV_BATTERY => {
                if (p.len < 3) return false;
                var i: usize = 1;
                while (i + 1 < p.len and i < 1 + @as(usize, p[0]) * 2) : (i += 2) {
                    const lv = p[i + 1] & 0x7F;
                    if (lv > 100) continue;
                    const slot: usize = switch (p[i]) {
                        2 => 1,
                        3 => 2,
                        4 => 3,
                        else => 0,
                    };
                    self.battery[slot] = .{ .level = lv, .charging = p[i + 1] & 0x80 != 0 };
                }
            },
            get.anc, EV_ANC => {
                // 3 バイトずつの記録。種類 1 が今のモード(種類 2 は前の強さ)
                var i: usize = 0;
                while (i + 2 < p.len) : (i += 3) if (p[i] == 1) {
                    self.anc = p[i + 1];
                    return true;
                };
                return false;
            },
            get.eq => self.eq = if (p.len > 0) p[0] else return false,
            get.spatial => self.spatial = if (p.len == 0) return false else if (p[0] == 0) 0 else if (p.len > 1 and p[1] != 0) 2 else 1,
            get.ldac => self.ldac = if (p.len > 0) p[p.len - 1] == 1 else return false,
            get.latency => self.latency = if (p.len > 0) p[0] == 1 else return false,
            get.dual => self.dual = if (p.len > 0) p[0] == 1 else return false,
            get.firmware => {
                const s = std.mem.trim(u8, p, "\x00 \r\n");
                for (s) |ch| if (ch < 0x20 or ch > 0x7E) return false;
                self.fw_len = @min(s.len, self.fw.len);
                @memcpy(self.fw[0..self.fw_len], s[0..self.fw_len]);
            },
            else => return false,
        }
        return true;
    }
};

const testing = std.testing;

test "送る形が実機の記録と同じ" {
    var b: [32]u8 = undefined;
    // 外音取り込みにする
    try testing.expectEqualSlices(u8, &.{ 0x55, 0x60, 0x01, 0x0f, 0xf0, 0x03, 0x00, 0x01, 0x01, 0x07, 0x00, 0xfa, 0x77 }, build(&b, set.anc, 1, &.{ 1, 7, 0 }));
}

test "区切れて届いても、ごみが混ざっても読む" {
    const stream = [_]u8{ 0x00, 0x55, 0x12 } ++ // ごみ(0x55 で始まるが形が合わない)
        [_]u8{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff } ++
        [_]u8{ 0x55, 0x60, 0x01, 0x41, 0x40, 0x01, 0x00, 0xff, 0x00, 0x91, 0x99 } ++
        [_]u8{ 0x55, 0x60, 0x01, 0x41, 0x40, 0x01, 0x00, 0xff, 0x01, 0x91, 0x99 } ++ // CRC が違う
        [_]u8{ 0x55, 0x00, 0x03, 0x01, 0xe0, 0x03, 0x00, 0x00, 0x01, 0x06, 0x37 } ++
        [_]u8{ 0x55, 0x00, 0x03, 0x03, 0xe0, 0x06, 0x00, 0x00, 0x01, 0x07, 0x00, 0x02, 0x01, 0x00 };
    for ([_]usize{ 1, 3, 7, stream.len }) |step| {
        var p = Parser{};
        var st = State{};
        var n: usize = 0;
        var i: usize = 0;
        while (i < stream.len) {
            i += p.feed(stream[i..@min(stream.len, i + step)]);
            while (p.next()) |f| {
                n += 1;
                try testing.expect(st.apply(f));
            }
        }
        try testing.expectEqual(@as(usize, 3), n);
        try testing.expectEqual(@as(?u8, 55), st.battery[0].level);
        try testing.expectEqual(@as(?u8, 7), st.anc);
        try testing.expectEqual(@as(?bool, false), st.latency);
        try testing.expectEqual(@as(?bool, null), st.ldac);
    }
}

test "左右とケースの電池・空間オーディオ" {
    var st = State{};
    try testing.expect(st.apply(.{ .cmd = 0x4007, .payload = &.{ 3, 2, 80, 3, 0x80 | 75, 4, 127 } }));
    try testing.expectEqual(@as(?u8, 80), st.battery[1].level);
    try testing.expect(st.battery[2].charging and st.battery[2].level.? == 75);
    try testing.expectEqual(@as(?u8, null), st.battery[3].level);
    _ = st.apply(.{ .cmd = 0x404F, .payload = &.{ 1, 1 } });
    try testing.expectEqual(@as(?u8, 2), st.spatial);
    try testing.expect(!st.apply(.{ .cmd = 0x404F, .payload = &.{} }));
    try testing.expect(!st.apply(.{ .cmd = 0x700F, .payload = &.{0} }));
}
