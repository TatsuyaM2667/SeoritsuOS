// Bluetooth の音の側(PipeWire / WirePlumber): `pw-dump -m` の出力から、ある機器の「選べるコーデック・今のコーデック・
// 実際のサンプリング周波数・LDAC の音質」を読む。LDAC を候補に入れる設定ファイルの中身も作る。OS にも画面にも依存しない。
const std = @import("std");

const Value = std.json.Value;

/// コーデックの名前(PipeWire の内部名)と、人に見せる名前。長い名前を先に(説明文から探すとき、aptX HD を aptX と読まない)
const CODECS = [_][2][]const u8{
    .{ "ldac", "LDAC" },
    .{ "aptx_hd", "aptX HD" },
    .{ "aptx_ll_duplex", "aptX-LL Duplex" },
    .{ "aptx_ll", "aptX-LL" },
    .{ "aptx", "aptX" },
    .{ "aac_eld", "AAC-ELD" },
    .{ "aac", "AAC" },
    .{ "sbc_xq", "SBC-XQ" },
    .{ "sbc", "SBC" },
    .{ "lc3plus_hr", "LC3plus HR" },
    .{ "faststream", "FastStream" },
};

pub fn codecLabel(name: []const u8) []const u8 {
    for (CODECS) |x| if (std.mem.eql(u8, x[0], name)) return x[1];
    return name;
}

pub const Label = struct {
    buf: [24]u8 = undefined,
    len: usize = 0,
    pub fn set(self: *Label, s: []const u8) void {
        self.len = @min(s.len, self.buf.len);
        @memcpy(self.buf[0..self.len], s[0..self.len]);
    }
    pub fn get(self: *const Label) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const Profile = struct { index: u32, codec: Label };

pub const Audio = struct {
    mac: []const u8,
    dev: ?u32 = null,
    node: ?u32 = null,
    profiles: [12]Profile = undefined,
    n: usize = 0,
    active: ?u32 = null,
    /// 今のプロファイルの名前("a2dp-sink-aac"、"headset-head-unit" など)
    active_name: Label = .{},
    codec: Label = .{},
    /// 機器へ送っている周波数(0 = 分からない)
    rate: u32 = 0,
    running: bool = false,
    /// LDAC の音質: -1 自動 / 0 990 / 1 660 / 2 330 kbps。LDAC でないときは null
    quality: ?i64 = null,
    /// PipeWire が切り替えてよい周波数(clock.allowed-rates の文字列)
    allowed: [96]u8 = undefined,
    allowed_len: usize = 0,

    /// pw-dump が出す配列 1 つ(最初は全部、あとは変わったものだけ)。読めない配列は無視する
    pub fn apply(self: *Audio, a: std.mem.Allocator, text: []const u8) void {
        const p = std.json.parseFromSlice(Value, a, text, .{}) catch return;
        defer p.deinit();
        if (p.value != .array) return;
        for (p.value.array.items) |o| self.object(o);
    }

    fn object(self: *Audio, o: Value) void {
        const id = asU32(get(o, "id")) orelse return;
        const info = get(o, "info");
        if (get(o, "metadata")) |md| return self.settings(o, md);
        if (info == null or info.? != .object) {
            // 消えた
            if (self.dev == id) self.* = .{ .mac = self.mac, .allowed = self.allowed, .allowed_len = self.allowed_len };
            if (self.node == id) self.noNode();
            return;
        }
        const props = get(info.?, "props") orelse return;
        const addr = asStr(get(props, "api.bluez5.address")) orelse return;
        if (!std.ascii.eqlIgnoreCase(addr, self.mac)) return;
        const ty = asStr(get(o, "type")) orelse return;
        const params = get(info.?, "params");
        if (std.mem.endsWith(u8, ty, ":Device")) {
            self.dev = id;
            if (params) |x| self.device(x);
        } else if (std.mem.endsWith(u8, ty, ":Node") and std.mem.eql(u8, asStr(get(props, "media.class")) orelse "", "Audio/Sink")) {
            self.noNode();
            self.node = id;
            self.codec.set(codecLabel(asStr(get(props, "api.bluez5.codec")) orelse ""));
            self.running = std.mem.eql(u8, asStr(get(info.?, "state")) orelse "", "running");
            if (params) |x| self.nodeParams(x);
        }
    }

    /// 音楽用(A2DP)で鳴らせる状態か。false = 通話用(HFP)か、まだ現れていない
    pub fn music(self: *const Audio) bool {
        return self.node != null and std.mem.startsWith(u8, self.active_name.get(), "a2dp");
    }

    /// 音楽用のうち一番良いもの(CODECS の並びで先のもの)
    pub fn best(self: *const Audio) ?u32 {
        for (CODECS) |c| for (self.profiles[0..self.n]) |*p| if (std.mem.eql(u8, p.codec.get(), c[1])) return p.index;
        return if (self.n > 0) self.profiles[0].index else null;
    }

    fn noNode(self: *Audio) void {
        self.node = null;
        self.codec.len = 0;
        self.rate = 0;
        self.running = false;
        self.quality = null;
    }

    fn device(self: *Audio, params: Value) void {
        if (items(params, "EnumProfile")) |list| {
            self.n = 0;
            for (list) |pr| {
                const name = asStr(get(pr, "name")) orelse continue;
                if (!std.mem.startsWith(u8, name, "a2dp-sink") or self.n >= self.profiles.len) continue;
                if (std.mem.eql(u8, asStr(get(pr, "available")) orelse "", "no")) continue;
                var out = Profile{ .index = asU32(get(pr, "index")) orelse continue, .codec = .{} };
                out.codec.set(profileCodec(name, asStr(get(pr, "description")) orelse ""));
                self.profiles[self.n] = out;
                self.n += 1;
            }
        }
        if (items(params, "Profile")) |list| if (list.len > 0) {
            self.active = asU32(get(list[0], "index"));
            self.active_name.set(asStr(get(list[0], "name")) orelse "");
        };
    }

    fn nodeParams(self: *Audio, params: Value) void {
        // 鳴らしている間の Format が本当の値。止まっている間は、機器と決めた値だけが EnumFormat に載る
        for ([_][]const u8{ "Format", "EnumFormat" }) |k| {
            if (self.rate != 0) break;
            const list = items(params, k) orelse continue;
            for (list) |f| if (asU32(get(f, "rate"))) |r| {
                self.rate = r;
                break;
            };
        }
        if (items(params, "Props")) |list| for (list) |x| {
            if (asInt(get(x, "quality"))) |q| self.quality = q;
        };
    }

    fn settings(self: *Audio, o: Value, md: Value) void {
        const props = get(o, "props") orelse return;
        if (!std.mem.eql(u8, asStr(get(props, "metadata.name")) orelse "", "settings") or md != .array) return;
        for (md.array.items) |e| {
            if (!std.mem.eql(u8, asStr(get(e, "key")) orelse "", "clock.allowed-rates")) continue;
            const v = asStr(get(e, "value")) orelse continue;
            if (v.len > self.allowed.len) continue;
            @memcpy(self.allowed[0..v.len], v);
            self.allowed_len = v.len;
        }
    }
};

/// 一番良いコーデックだけは名前が "a2dp-sink"(後ろに付かない)なので、説明文から読む
fn profileCodec(name: []const u8, desc: []const u8) []const u8 {
    if (std.mem.startsWith(u8, name, "a2dp-sink-")) return codecLabel(name["a2dp-sink-".len..]);
    // 説明文の「(A2DP Sink, codec LDAC)」。訳されていてもコーデックの名前は同じ
    for (CODECS) |x| if (std.mem.lastIndexOf(u8, desc, x[1])) |at| if (at + x[1].len + 3 >= desc.len) return x[1];
    return "標準";
}

fn get(v: Value, k: []const u8) ?Value {
    return if (v == .object) v.object.get(k) else null;
}
fn items(v: Value, k: []const u8) ?[]Value {
    const x = get(v, k) orelse return null;
    return if (x == .array) x.array.items else null;
}
fn asStr(v: ?Value) ?[]const u8 {
    const x = v orelse return null;
    return if (x == .string) x.string else null;
}
fn asInt(v: ?Value) ?i64 {
    const x = v orelse return null;
    return if (x == .integer) x.integer else null; // 範囲で書かれた周波数は「決まっていない」
}
fn asU32(v: ?Value) ?u32 {
    return std.math.cast(u32, asInt(v) orelse return null);
}

// ---- 設定ファイル ----

pub const QUALITY = [_][]const u8{ "auto", "hq", "sq", "mq" };
pub const RATES = [_]u32{ 44100, 48000, 88200, 96000 };
pub const ALLOWED = "[ 44100 48000 88200 96000 ]";

/// ame-shell が書く WirePlumber の設定。codecs = LDAC などを候補に入れ直す、rate = 0 なら書かない
pub const Conf = struct {
    codecs: bool = false,
    rate: u32 = 0,
    /// -1 自動 / 0 / 1 / 2(QUALITY の 1 つ前)
    quality: i64 = -1,

    pub fn write(self: Conf, w: anytype) !void {
        try w.writeAll(
            \\# ame-shell のヘッドホンの設定が書いたファイル。画面の「元に戻す」か、このファイルを消すと元に戻る
            \\
        );
        if (self.codecs or self.rate != 0) {
            try w.writeAll("monitor.bluez.properties = {\n");
            // override. は、先に読まれるほかのファイルの並びに足さず、置き換える
            if (self.codecs) try w.writeAll("  override.bluez5.codecs = [ ldac aptx_hd aptx aac sbc_xq sbc ]\n");
            if (self.rate != 0) try w.print("  bluez5.default.rate = {d}\n", .{self.rate});
            try w.writeAll("}\n");
        }
        try w.print(
            \\monitor.bluez.rules = [
            \\  {{
            \\    matches = [ {{ device.name = "~bluez_card.*" }} ]
            \\    actions = {{ update-props = {{ bluez5.a2dp.ldac.quality = "{s}" }} }}
            \\  }}
            \\]
            \\
        , .{QUALITY[@intCast(self.quality + 1)]});
    }

    /// 自分が書いたファイルを読み戻す
    pub fn parse(text: []const u8) Conf {
        var c = Conf{ .codecs = codecsHasLdac(text) orelse false };
        if (std.mem.indexOf(u8, text, "bluez5.default.rate = ")) |i| {
            var it = std.mem.tokenizeAny(u8, text[i + "bluez5.default.rate = ".len ..], " \r\n}");
            const r = std.fmt.parseInt(u32, it.next() orelse "", 10) catch 0;
            if (std.mem.indexOfScalar(u32, &RATES, r) != null) c.rate = r;
        }
        for (QUALITY, 0..) |q, i| {
            var b: [48]u8 = undefined;
            const s = std.fmt.bufPrint(&b, "ldac.quality = \"{s}\"", .{q}) catch continue;
            if (std.mem.indexOf(u8, text, s) != null) c.quality = @as(i64, @intCast(i)) - 1;
        }
        return c;
    }
};

/// 設定の文面に bluez5.codecs の並びがあれば、その中に ldac があるか(無ければ null)。# の行は見ない
pub fn codecsHasLdac(text: []const u8) ?bool {
    var r: ?bool = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var inside = false;
    while (lines.next()) |raw| {
        var l = raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len];
        if (std.mem.indexOf(u8, l, "bluez5.codecs")) |i| {
            inside = true;
            r = false;
            l = l[i + "bluez5.codecs".len ..];
        }
        if (!inside) continue;
        const end = std.mem.indexOfScalar(u8, l, ']');
        var it = std.mem.tokenizeAny(u8, l[0 .. end orelse l.len], " \t\r=[,\"");
        while (it.next()) |t| if (std.mem.eql(u8, t, "ldac")) {
            r = true;
        };
        if (end != null) inside = false;
    }
    return r;
}

const testing = std.testing;

test "pw-dump からコーデック・周波数・音質を読む" {
    var au = Audio{ .mac = "AA:BB:CC:DD:EE:FF" };
    au.apply(testing.allocator,
        \\[ {"id":70,"type":"PipeWire:Interface:Device","info":{"props":{"api.bluez5.address":"AA:BB:CC:DD:EE:FF"},
        \\   "params":{"EnumProfile":[{"index":0,"name":"off","description":"Off"},
        \\     {"index":1,"name":"a2dp-sink","description":"High Fidelity Playback (A2DP Sink, codec LDAC)","available":"yes"},
        \\     {"index":2,"name":"a2dp-sink-aptx_hd","description":"x"},{"index":3,"name":"a2dp-sink-aac","description":"x"},
        \\     {"index":4,"name":"a2dp-sink-sbc","description":"x","available":"no"},{"index":5,"name":"headset-head-unit"}],
        \\    "Profile":[{"index":1,"name":"a2dp-sink"}]}}},
        \\  {"id":81,"type":"PipeWire:Interface:Node","info":{"state":"running","props":{"api.bluez5.address":"AA:BB:CC:DD:EE:FF","api.bluez5.codec":"ldac","media.class":"Audio/Sink"},
        \\   "params":{"EnumFormat":[{"rate":{"default":48000,"min":1,"max":9}}],"Format":[{"rate":96000}],"Props":[{"volume":1.0},{"quality":-1}]}}},
        \\  {"id":82,"type":"PipeWire:Interface:Node","info":{"props":{"api.bluez5.address":"11:22:33:44:55:66","media.class":"Audio/Sink","api.bluez5.codec":"sbc"}}},
        \\  {"id":40,"type":"PipeWire:Interface:Metadata","props":{"metadata.name":"settings"},"metadata":[{"subject":0,"key":"clock.allowed-rates","type":"","value":"[ 48000 ]"}]} ]
    );
    try testing.expectEqual(@as(usize, 3), au.n);
    try testing.expectEqualStrings("LDAC", au.profiles[0].codec.get());
    try testing.expectEqualStrings("aptX HD", au.profiles[1].codec.get());
    try testing.expectEqual(@as(?u32, 1), au.active);
    try testing.expectEqualStrings("LDAC", au.codec.get());
    try testing.expectEqual(@as(u32, 96000), au.rate);
    try testing.expectEqual(@as(?i64, -1), au.quality);
    try testing.expect(au.running);
    try testing.expectEqualStrings("[ 48000 ]", au.allowed[0..au.allowed_len]);
    try testing.expect(au.music() and au.best() == 1);
    // 通話用だけが残った(音楽用のプロファイルが 1 つもない)
    var hfp = au;
    hfp.n = 0;
    hfp.active_name.set("headset-head-unit");
    try testing.expect(!hfp.music() and hfp.best() == null);
    // 出力が消えてから、機器も消える
    au.apply(testing.allocator, "[ {\"id\":81,\"info\":null} ]");
    try testing.expect(au.node == null and au.codec.len == 0 and au.dev == 70);
    au.apply(testing.allocator, "[ {\"id\":70,\"info\":null} ]");
    try testing.expect(au.dev == null and au.n == 0 and au.allowed_len > 0);
    au.apply(testing.allocator, "[ こわれた");
}

test "設定を書いて読み戻す・ほかのファイルが LDAC を外しているか" {
    var b: [1024]u8 = undefined;
    var s = std.io.fixedBufferStream(&b);
    const c = Conf{ .codecs = true, .rate = 96000, .quality = 0 };
    try c.write(s.writer());
    try testing.expectEqual(c, Conf.parse(s.getWritten()));
    s.reset();
    try (Conf{ .quality = 2 }).write(s.writer());
    try testing.expectEqual(Conf{ .quality = 2 }, Conf.parse(s.getWritten()));
    try testing.expectEqual(@as(?bool, false), codecsHasLdac("a = {\n  bluez5.codecs = [ aac sbc ]\n}\n"));
    try testing.expectEqual(@as(?bool, true), codecsHasLdac("bluez5.codecs = [\n  sbc\n  ldac\n]\n"));
    try testing.expectEqual(@as(?bool, null), codecsHasLdac("# bluez5.codecs = [ sbc ]\n"));
}
