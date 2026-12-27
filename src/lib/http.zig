// 通信に使うコマンド。ame-yatagarasu があればそれを、無ければ curl を使う(読むオプションは同じ)。
// 道具を 1 つだけ、ほかの OS に入れても動くように。
const std = @import("std");

pub fn cmd() []const u8 {
    return pick(std.posix.getenv("PATH") orelse "");
}

/// 外から来た URL(配信・記事・曲の情報など)を、通信のコマンドに渡してよいか。
/// http / https だけ。空白・制御文字や、- で始まってオプションと読まれるものを通さない
pub fn ok(url: []const u8) bool {
    if (!std.ascii.startsWithIgnoreCase(url, "https://") and !std.ascii.startsWithIgnoreCase(url, "http://")) return false;
    for (url) |ch| if (ch <= ' ' or ch == 0x7f) return false;
    return true;
}

test ok {
    const T = std.testing;
    try T.expect(ok("https://a.example/x?q=1") and ok("HTTP://a/"));
    for ([_][]const u8{ "", "-K/tmp/x", "file:///etc/passwd", "ftp://a/", "https://a/ -o x", "https://a/\nX: y", "//a/x" }) |u| try T.expect(!ok(u));
}

fn pick(path: []const u8) []const u8 {
    var it = std.mem.tokenizeScalar(u8, path, ':');
    while (it.next()) |dir| {
        var b: [std.fs.max_path_bytes]u8 = undefined;
        const p = std.fmt.bufPrint(&b, "{s}/ame-yatagarasu", .{dir}) catch continue;
        std.posix.access(p, std.posix.X_OK) catch continue;
        return "ame-yatagarasu";
    }
    return "curl";
}

test "ame-yatagarasu が無ければ curl" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &b);
    try std.testing.expectEqualStrings("curl", pick(dir));
    try std.testing.expectEqualStrings("curl", pick(""));
    const f = try tmp.dir.createFile("ame-yatagarasu", .{ .mode = 0o755 });
    f.close();
    var lb: [std.fs.max_path_bytes + 16]u8 = undefined;
    try std.testing.expectEqualStrings("ame-yatagarasu", pick(try std.fmt.bufPrint(&lb, "/nonexistent:{s}", .{dir})));
}
