// ame-shell の置き場所(設定と状態)。ame-shell・小さな道具・部品が同じものを使う(場所の決め方を 1 か所に)。
//   設定: $XDG_CONFIG_HOME/ame-shell(無い・空なら ~/.config/ame-shell)
//   状態: $XDG_STATE_HOME/ame-shell(無い・空なら ~/.local/state/ame-shell)。壁紙・明るさ・音量など、覚えておく値
const std = @import("std");

pub fn configDir(buf: []u8) ?[]const u8 {
    if (std.posix.getenv("XDG_CONFIG_HOME")) |x| if (x.len > 0) return std.fmt.bufPrint(buf, "{s}/ame-shell", .{x}) catch null;
    const h = std.posix.getenv("HOME") orelse return null;
    return std.fmt.bufPrint(buf, "{s}/.config/ame-shell", .{h}) catch null;
}

pub fn stateDir(buf: []u8) ?[]const u8 {
    if (std.posix.getenv("XDG_STATE_HOME")) |x| if (x.len > 0) return std.fmt.bufPrint(buf, "{s}/ame-shell", .{x}) catch null;
    const h = std.posix.getenv("HOME") orelse return null;
    return std.fmt.bufPrint(buf, "{s}/.local/state/ame-shell", .{h}) catch null;
}

/// 状態のフォルダの中のファイル(例: stateFile(&buf, "wallpaper"))
pub fn stateFile(buf: []u8, name: []const u8) ?[]const u8 {
    var d: [400]u8 = undefined;
    const dir = stateDir(&d) orelse return null;
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ dir, name }) catch null;
}

test "状態のファイル" {
    var b: [512]u8 = undefined;
    const p = stateFile(&b, "light") orelse return;
    try std.testing.expect(std.mem.endsWith(u8, p, "/ame-shell/light"));
}

/// データのフォルダ($XDG_DATA_HOME/ame-shell。無い・空なら ~/.local/share/ame-shell)の中のファイル(例: dataFile(&buf, "motions"))
pub fn dataFile(buf: []u8, name: []const u8) ?[]const u8 {
    if (std.posix.getenv("XDG_DATA_HOME")) |x| if (x.len > 0) return std.fmt.bufPrint(buf, "{s}/ame-shell/{s}", .{ x, name }) catch null;
    const h = std.posix.getenv("HOME") orelse return null;
    return std.fmt.bufPrint(buf, "{s}/.local/share/ame-shell/{s}", .{ h, name }) catch null;
}

/// "file:///a/b%20c.png" → "/a/b c.png"(file: 以外は null)
pub fn uriToPath(uri: []const u8, out: []u8) ?[]const u8 {
    const prefix = "file://";
    if (!std.mem.startsWith(u8, uri, prefix)) return null;
    var rest = uri[prefix.len..];
    // file://localhost/… の形
    if (std.mem.startsWith(u8, rest, "localhost/")) rest = rest["localhost".len..];
    if (rest.len == 0 or rest[0] != '/') return null;
    var n: usize = 0;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (n >= out.len) return null;
        if (rest[i] == '%' and i + 2 < rest.len) {
            const v = std.fmt.parseInt(u8, rest[i + 1 .. i + 3], 16) catch {
                out[n] = rest[i];
                n += 1;
                continue;
            };
            out[n] = v;
            n += 1;
            i += 2;
        } else {
            out[n] = rest[i];
            n += 1;
        }
    }
    return out[0..n];
}

test "uriToPath" {
    var b: [128]u8 = undefined;
    try std.testing.expectEqualStrings("/home/a/b c.png", uriToPath("file:///home/a/b%20c.png", &b).?);
    try std.testing.expectEqualStrings("/x/写真.jpg", uriToPath("file:///x/%E5%86%99%E7%9C%9F.jpg", &b).?);
    try std.testing.expectEqualStrings("/x.png", uriToPath("file://localhost/x.png", &b).?);
    try std.testing.expect(uriToPath("https://example.com/a.png", &b) == null);
}
