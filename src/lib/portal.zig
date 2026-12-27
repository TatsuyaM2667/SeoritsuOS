// フリー Wi-Fi などの「ブラウザでログインしないと使えない」回線(キャプティブポータル)の見分け方。
// 必ず 204(中身なし)を返す所へ平文の HTTP で聞き、違う返事が来たら、途中の機器が割り込んでいる。
const std = @import("std");

pub const State = union(enum) {
    online,
    /// ログインの画面の URL
    login: []const u8,
    /// つながらない・分からない
    offline,
};

/// HTTP の返事(先頭からヘッダの終わりまであればよい)を読む。host = 聞いた相手。URL は buf に作る
pub fn read(reply: []const u8, host: []const u8, buf: []u8) State {
    if (reply.len < 12 or !std.mem.startsWith(u8, reply, "HTTP/1.")) return .offline;
    const code = std.fmt.parseInt(u16, reply[9..12], 10) catch return .offline;
    if (code == 204) return .online;
    if (code >= 300 and code < 400) if (header(reply, "location")) |l| {
        if (web(l)) return .{ .login = keep(buf, "{s}{s}{s}", .{ l, "", "" }) orelse return .offline };
        // 相手の中の場所(/login など)
        if (l.len > 0 and l[0] == '/' and !std.mem.startsWith(u8, l, "//") and plain(l))
            return .{ .login = keep(buf, "http://{s}{s}{s}", .{ host, l, "" }) orelse return .offline };
    };
    // 500〜510 は相手の不調。それ以外(200 でログインの画面・511 など)は、同じ所を開けば割り込んだ画面が出る
    if (code >= 500 and code != 511) return .offline;
    return .{ .login = keep(buf, "http://{s}/{s}{s}", .{ host, "", "" }) orelse return .offline };
}

fn keep(buf: []u8, comptime f: []const u8, a: anytype) ?[]const u8 {
    return std.fmt.bufPrint(buf, f, a) catch null;
}

/// ブラウザに渡してよい URL か(http / https だけ。相手が決める文字なので、空白や制御文字があるものは使わない)
pub fn web(u: []const u8) bool {
    return (std.ascii.startsWithIgnoreCase(u, "http://") or std.ascii.startsWithIgnoreCase(u, "https://")) and plain(u);
}

fn plain(u: []const u8) bool {
    for (u) |ch| if (ch <= ' ' or ch >= 0x7f or ch == '"' or ch == '\'' or ch == '\\' or ch == '<' or ch == '>' or ch == '`') return false;
    return true;
}

fn header(reply: []const u8, name: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, reply, '\n');
    _ = it.next();
    while (it.next()) |raw| {
        const l = std.mem.trimRight(u8, raw, "\r");
        if (l.len == 0) return null;
        const i = std.mem.indexOfScalar(u8, l, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(l[0..i], name)) return std.mem.trim(u8, l[i + 1 ..], " \t");
    }
    return null;
}

/// URL の相手の名前(知らせに出す)
pub fn hostOf(u: []const u8) []const u8 {
    const s = (std.mem.indexOf(u8, u, "://") orelse return u) + 3;
    var h = u[s .. std.mem.indexOfAnyPos(u8, u, s, "/?#") orelse u.len];
    if (std.mem.lastIndexOfScalar(u8, h, '@')) |i| h = h[i + 1 ..]; // http://google.com@evil.example/ に騙されない
    return h;
}

test "返事の見分け方" {
    const T = std.testing;
    var b: [256]u8 = undefined;
    try T.expect(read("HTTP/1.1 204 No Content\r\n\r\n", "h", &b) == .online);
    try T.expectEqualStrings("https://login.example/x?a=1", read("HTTP/1.1 302 Found\r\nServer: a\r\nLOCATION: https://login.example/x?a=1\r\n\r\n", "h", &b).login);
    try T.expectEqualStrings("http://h.example/login", read("HTTP/1.0 307 T\r\nLocation: /login\r\n\r\n", "h.example", &b).login);
    try T.expectEqualStrings("http://h.example/", read("HTTP/1.1 200 OK\r\n\r\n<html>login</html>", "h.example", &b).login);
    try T.expectEqualStrings("http://h.example/", read("HTTP/1.1 511 Network Authentication Required\r\n\r\n", "h.example", &b).login);
    try T.expect(read("HTTP/1.1 503 x\r\n\r\n", "h", &b) == .offline);
    try T.expect(read("", "h", &b) == .offline);
    try T.expect(read("SSH-2.0-OpenSSH_9.9\r\n", "h", &b) == .offline);
    // 開いてはいけないものは使わず、聞いた所を開く
    for ([_][]const u8{ "javascript:alert(1)", "file:///etc/passwd", "https://a/\x1b[31m", "https://a/ b", "//evil/x" }) |l| {
        var rb: [128]u8 = undefined;
        const r = try std.fmt.bufPrint(&rb, "HTTP/1.1 302 F\r\nLocation: {s}\r\n\r\n", .{l});
        try T.expectEqualStrings("http://h/", read(r, "h", &b).login);
    }
    // 長すぎる URL
    var small: [8]u8 = undefined;
    try T.expect(read("HTTP/1.1 302 F\r\nLocation: https://login.example/\r\n\r\n", "h", &small) == .offline);
}

test hostOf {
    try std.testing.expectEqualStrings("login.example:8080", hostOf("http://login.example:8080/a?b"));
    try std.testing.expectEqualStrings("evil.example", hostOf("http://google.com@evil.example/"));
}
