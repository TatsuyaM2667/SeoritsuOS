// https の通信(ame-yatagarasu か curl に任せる)と、Google の許可(OAuth 2.0)。ame-cal と ame-fumi が使う。
// 秘密はコマンドラインに出さず、標準入力で渡す。
const std = @import("std");

fn say(comptime fmt: []const u8, args: anytype) void {
    std.io.getStdOut().writer().print(fmt ++ "\n", args) catch {};
}

pub const Res = struct { code: u16, body: []const u8 };

/// ame-yatagarasu の設定(-K -)の値: " と \ と改行を逃がす(改行の入ったヘッダは、向こうが断る)
fn quoted(w: anytype, name: []const u8, v: []const u8) !void {
    try w.print("{s} = \"", .{name});
    for (v) |ch| switch (ch) {
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        '"', '\\' => try w.writeAll(&.{ '\\', ch }),
        else => if (ch < 0x20) return error.BadValue else try w.writeByte(ch),
    };
    try w.writeAll("\"\n");
}

pub fn http(a: std.mem.Allocator, method: []const u8, url: []const u8, headers: []const []const u8, body: []const u8) !Res {
    var conf = std.ArrayList(u8).init(a);
    const w = conf.writer();
    try quoted(w, "url", url);
    try quoted(w, "request", method);
    for (headers) |h| try quoted(w, "header", h);
    if (body.len > 0) try quoted(w, "data-binary", body);
    var ch = std.process.Child.init(&.{ @import("ame_lib").http.cmd(), "-s", "--compressed", "--max-time", "40", "--max-filesize", "33554432", "-w", "\n%{http_code}", "-K", "-" }, a);
    ch.stdin_behavior = .Pipe;
    ch.stdout_behavior = .Pipe;
    ch.stderr_behavior = .Ignore;
    ch.spawn() catch return error.NoYatagarasu;
    ch.stdin.?.writeAll(conf.items) catch {};
    ch.stdin.?.close();
    ch.stdin = null;
    @memset(conf.items, 0);
    const out = try ch.stdout.?.readToEndAlloc(a, 64 << 20);
    const term = try ch.wait();
    if (term != .Exited or term.Exited != 0) return error.Offline;
    const nl = std.mem.lastIndexOfScalar(u8, out, '\n') orelse return error.Offline;
    return .{ .code = std.fmt.parseInt(u16, out[nl + 1 ..], 10) catch return error.Offline, .body = out[0..nl] };
}

pub fn enc(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    var o = std.ArrayList(u8).init(a);
    for (s) |ch| if (std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, "-_.~", ch) != null) try o.append(ch) else try o.writer().print("%{X:0>2}", .{ch});
    return o.items;
}
pub fn b64(a: std.mem.Allocator, e: std.base64.Base64Encoder, s: []const u8) ![]const u8 {
    return e.encode(try a.alloc(u8, e.calcSize(s.len)), s);
}

// ---------------- Google の許可(OAuth 2.0。ブラウザで許可し、この PC の中だけの窓口で受け取る) ----------------

const TOKEN_URL = "https://oauth2.googleapis.com/token";
const Google = struct { id: []const u8, key: []const u8, refresh: []const u8 };

fn tokenCall(a: std.mem.Allocator, form: []const u8) !struct { access: []const u8, refresh: []const u8 } {
    const r = try http(a, "POST", TOKEN_URL, &.{"Content-Type: application/x-www-form-urlencoded"}, form);
    if (r.code == 400 or r.code == 401) return error.Denied;
    if (r.code != 200) return error.Server;
    const T = struct { access_token: []const u8, refresh_token: []const u8 = "" };
    const v = std.json.parseFromSliceLeaky(T, a, r.body, .{ .ignore_unknown_fields = true }) catch return error.Server;
    return .{ .access = v.access_token, .refresh = v.refresh_token };
}

pub fn token(a: std.mem.Allocator, secret: []const u8) ![]const u8 {
    const g = std.json.parseFromSliceLeaky(Google, a, secret, .{}) catch return error.Denied;
    return (try tokenCall(a, try std.fmt.allocPrint(a, "grant_type=refresh_token&client_id={s}&client_secret={s}&refresh_token={s}", .{ try enc(a, g.id), try enc(a, g.key), try enc(a, g.refresh) }))).access;
}

pub fn param(line: []const u8, name: []const u8) ?[]const u8 {
    const q = std.mem.indexOfScalar(u8, line, '?') orelse return null;
    var it = std.mem.tokenizeAny(u8, line[q + 1 ..], "& \r\n");
    while (it.next()) |kv| if (kv.len > name.len and std.mem.startsWith(u8, kv, name) and kv[name.len] == '=') return kv[name.len + 1 ..];
    return null;
}

pub fn login(a: std.mem.Allocator, user: []const u8, scope: []const u8) ![]const u8 {
    say("Google Cloud で作った「デスクトップ アプリ」の接続用の ID が要ります(作り方は README)。", .{});
    const id = prompt(a, "クライアント ID: ", false);
    const key = prompt(a, "クライアント シークレット(画面に出ません): ", true);
    var rnd: [32]u8 = undefined;
    std.crypto.random.bytes(&rnd);
    const verifier = try b64(a, std.base64.url_safe_no_pad.Encoder, &rnd);
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(verifier, &sum, .{});
    std.crypto.random.bytes(&rnd);
    const state = try b64(a, std.base64.url_safe_no_pad.Encoder, rnd[0..18]);
    var srv = try (try std.net.Address.parseIp("127.0.0.1", 0)).listen(.{});
    defer srv.deinit();
    const back = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{srv.listen_address.getPort()});
    const url = try std.fmt.allocPrintZ(a, "https://accounts.google.com/o/oauth2/v2/auth?response_type=code&client_id={s}&redirect_uri={s}&scope={s}&code_challenge={s}&code_challenge_method=S256&state={s}&login_hint={s}&prompt=consent", .{ try enc(a, id), try enc(a, back), try enc(a, scope), try b64(a, std.base64.url_safe_no_pad.Encoder, &sum), state, try enc(a, user) });
    say("ブラウザで許可してください。開かなければ、次の URL を開いてください。\n{s}", .{url});
    var br = std.process.Child.init(&.{ "xdg-open", url }, a);
    br.stdout_behavior = .Ignore;
    br.stderr_behavior = .Ignore;
    br.spawn() catch {};
    _ = alarm(300); // 5 分待っても許可が無ければ終わる
    const code = while (true) {
        const con = try srv.accept();
        defer con.stream.close();
        var b: [4096]u8 = undefined;
        const n = con.stream.read(&b) catch continue;
        const line = b[0 .. std.mem.indexOfScalar(u8, b[0..n], '\n') orelse n];
        // state が違うものは、ほかのページからの割り込み
        const ok = std.mem.eql(u8, param(line, "state") orelse "", state);
        const cd = if (ok) param(line, "code") else null;
        const msg = if (cd != null) "許可を受け取りました。この画面は閉じてかまいません。" else "許可を受け取れませんでした。";
        con.stream.writer().print("HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nConnection: close\r\nContent-Length: {d}\r\n\r\n{s}", .{ msg.len, msg }) catch {};
        if (cd) |x| break try a.dupe(u8, x);
        if (ok) return error.Denied;
    } else unreachable;
    _ = alarm(0);
    // code は URL の形(% で逃がしたまま)で来るので、そのまま送る
    const t = try tokenCall(a, try std.fmt.allocPrint(a, "grant_type=authorization_code&code={s}&client_id={s}&client_secret={s}&redirect_uri={s}&code_verifier={s}", .{ code, try enc(a, id), try enc(a, key), try enc(a, back), verifier }));
    if (t.refresh.len == 0) return error.Denied;
    return std.json.stringifyAlloc(a, Google{ .id = id, .key = key, .refresh = t.refresh }, .{});
}
extern "c" fn alarm(s: c_uint) c_uint;

// ---------------- 入力 ----------------

pub fn prompt(a: std.mem.Allocator, label: []const u8, hide: bool) []const u8 {
    const s = ask(a, label, hide);
    if (s.len == 0) {
        std.io.getStdErr().writeAll("入力がありません\n") catch {};
        std.process.exit(1);
    }
    return s;
}

/// 空でもよいもの
pub fn ask(a: std.mem.Allocator, label: []const u8, hide: bool) []const u8 {
    const in = std.io.getStdIn();
    std.io.getStdOut().writeAll(label) catch {};
    const old: ?std.posix.termios = if (hide) std.posix.tcgetattr(in.handle) catch null else null;
    if (old) |o| {
        var t = o;
        t.lflag.ECHO = false;
        std.posix.tcsetattr(in.handle, .FLUSH, t) catch {};
    }
    const line = in.reader().readUntilDelimiterOrEofAlloc(a, '\n', 4096) catch null;
    if (old) |o| {
        std.posix.tcsetattr(in.handle, .FLUSH, o) catch {};
        std.io.getStdOut().writeAll("\n") catch {};
    }
    return std.mem.trim(u8, line orelse "", " \t\r\n");
}
