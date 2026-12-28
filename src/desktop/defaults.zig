// 既定のアプリ(~/.config/mimeapps.list)と、「ファイルを選ぶ画面」を出す実装(xdg-desktop-portal の FileChooser)。
// 選ぶ画面はランチャーの「>既定のアプリ」。xdg-open・ブラウザなど、ほかのアプリも同じファイルを見る
const std = @import("std");
const lib = @import("ame_lib");
const m = lib.mimeapps;
const sys = @import("../platform/sys.zig");

pub const Use = m.Use;
const A = std.mem.Allocator;
const MAX = 1 << 20;
const FC = "org.freedesktop.impl.portal.FileChooser";

/// $env(空なら ~/<既定>)の下の path
fn under(a: A, env: []const u8, home_sub: []const u8, path: []const u8) ![]const u8 {
    if (std.posix.getenv(env)) |x| if (x.len > 0) return std.fs.path.join(a, &.{ x, path });
    return std.fs.path.join(a, &.{ std.posix.getenv("HOME") orelse return error.NoHome, home_sub, path });
}

/// 自分の設定の場所($XDG_CONFIG_HOME)の次に $XDG_CONFIG_DIRS、データの場所も同じように
fn places(a: A, home_env: []const u8, home_sub: []const u8, dirs_env: []const u8, dirs_default: []const u8, path: []const u8) ![]const []const u8 {
    var l = std.ArrayList([]const u8).init(a);
    try l.append(try under(a, home_env, home_sub, path));
    const v = std.posix.getenv(dirs_env) orelse "";
    var it = std.mem.tokenizeScalar(u8, if (v.len > 0) v else dirs_default, ':');
    while (it.next()) |d| try l.append(try std.fs.path.join(a, &.{ d, path }));
    return l.items;
}

fn dataPlaces(a: A, path: []const u8) ![]const []const u8 {
    return places(a, "XDG_DATA_HOME", ".local/share", "XDG_DATA_DIRS", "/usr/local/share:/usr/share", path);
}

fn confPlaces(a: A, path: []const u8) ![]const []const u8 {
    return places(a, "XDG_CONFIG_HOME", ".config", "XDG_CONFIG_DIRS", "/etc/xdg", path);
}

fn joinFiles(a: A, lists: []const []const []const u8) []const u8 {
    var out = std.ArrayList(u8).init(a);
    for (lists) |l| for (l) |p| {
        const d = std.fs.cwd().readFileAlloc(a, p, MAX) catch continue;
        out.appendSlice(d) catch {};
        // 前のファイルの節が次のファイルへ続かないように
        out.appendSlice("\n[]\n") catch {};
    };
    return out.items;
}

/// 既定のアプリの設定を、優先される順につないだもの(current に渡す)
pub fn load(a: A) []const u8 {
    return joinFiles(a, &.{ confPlaces(a, "mimeapps.list") catch &.{}, dataPlaces(a, "applications/mimeapps.list") catch &.{} });
}

/// 選んである既定のアプリの .desktop の名前(選んでいなければ null)
pub fn current(data: []const u8, use: Use) ?[]const u8 {
    return m.get(data, m.SECTION, use.main());
}

/// 書き換える。base はファイルが無いときの元の中身。読めないときは何も書かない(中身を失わないように)
fn change(a: A, path_in: []const u8, base: []const u8, section: []const u8, keys: []const []const u8, value: []const u8) !void {
    // リンク(dotfiles の置き場など)なら、リンクはそのままにして先のファイルを書き換える
    const path = std.fs.cwd().realpathAlloc(a, path_in) catch |e| if (e == error.FileNotFound) path_in else return e;
    const old = std.fs.cwd().readFileAlloc(a, path, MAX) catch |e| if (e == error.FileNotFound) base else return e;
    const new = try m.set(a, old, section, keys, value);
    if (std.fs.path.dirname(path)) |d| try std.fs.cwd().makePath(d);
    var f = try std.fs.cwd().atomicFile(path, .{});
    defer f.deinit();
    try f.file.writeAll(new);
    try f.finish();
}

/// 用途 use の既定を id(.desktop の名前)に。declared はそのアプリが開けると言っているもの
pub fn choose(a: A, use: Use, id: []const u8, declared: []const u8) !void {
    try change(a, try under(a, "XDG_CONFIG_HOME", ".config", "mimeapps.list"), "", m.SECTION, try use.mimes(a, declared), id);
}

// ---------------------------------------------------------------------------
// ファイルを選ぶ画面
// ---------------------------------------------------------------------------

pub const CHOOSER_LABEL = "ファイルを選ぶ画面";

pub fn chooserName(id: []const u8) []const u8 {
    const names = [_][2][]const u8{
        .{ "amefm", "Ame-FileManager" }, .{ "gtk", "GTK の画面" },   .{ "kde", "KDE の画面" },
        .{ "gnome", "GNOME の画面" }, .{ "lxqt", "LXQt の画面" }, .{ "termfilechooser", "端末のファイラー" },
    };
    for (names) |n| if (std.mem.eql(u8, n[0], id)) return n[1];
    return id;
}

/// 入っている実装(*.portal のうち、ファイルを選ぶ画面を出せるもの)の名前
pub fn choosers(a: A) []const []const u8 {
    var out = std.ArrayList([]const u8).init(a);
    for (dataPlaces(a, "xdg-desktop-portal/portals") catch return &.{}) |p| {
        var dir = std.fs.cwd().openDir(p, .{ .iterate = true }) catch continue;
        defer dir.close();
        var it = dir.iterate();
        next: while (it.next() catch null) |e| {
            if (!std.mem.endsWith(u8, e.name, ".portal")) continue;
            const id = e.name[0 .. e.name.len - ".portal".len];
            for (out.items) |o| if (std.mem.eql(u8, o, id)) continue :next;
            const d = dir.readFileAlloc(a, e.name, MAX) catch continue;
            if (std.mem.indexOf(u8, d, FC) != null) out.append(a.dupe(u8, id) catch continue) catch {};
        }
    }
    return out.items;
}

const CONF = "xdg-desktop-portal/river-portals.conf";
const CONF_ANY = "xdg-desktop-portal/portals.conf";

/// いま使われる実装の名前。設定に並んでいるうち、installed(choosers の結果)にある最初のもの
pub fn chooser(a: A, installed: []const []const u8) ?[]const u8 {
    const all = joinFiles(a, &.{ confPlaces(a, CONF) catch &.{}, confPlaces(a, CONF_ANY) catch &.{} });
    for ([_][]const u8{ FC, "default" }) |k| {
        var it = std.mem.tokenizeAny(u8, m.values(all, "preferred", k) orelse continue, "; ");
        while (it.next()) |v| for (installed) |id| if (std.mem.eql(u8, id, v)) return id;
    }
    return null;
}

/// ファイルを選ぶ画面を id にする。share は ame-shell の share(自分の設定がまだ無いとき、そこの既定を元にする)
pub fn chooseChooser(a: A, id: []const u8, share: []const u8) !void {
    var path = try under(a, "XDG_CONFIG_HOME", ".config", CONF);
    const any = try under(a, "XDG_CONFIG_HOME", ".config", CONF_ANY);
    const exists = struct {
        fn f(p: []const u8) bool {
            std.fs.cwd().access(p, .{}) catch return false;
            return true;
        }
    }.f;
    if (!exists(path) and exists(any)) path = any;
    const base = std.fs.cwd().readFileAlloc(a, try std.fs.path.join(a, &.{ share, "xdg", CONF }), MAX) catch "";
    try change(a, path, base, "preferred", &.{FC}, id);
    // 設定は起動したときにしか読まれない。止めれば、次に使うときに D-Bus が起動し直す(-gtk・-wlr は止めない)。
    // 番号は自分の D-Bus に聞く(名前で探すと、入れ子で動かしたときに外のセッションのものまで止める)
    sys.spawnDetached("p=$(dbus-send --session --print-reply=literal --dest=org.freedesktop.DBus / org.freedesktop.DBus.GetConnectionUnixProcessID string:org.freedesktop.portal.Desktop 2>/dev/null | awk '{ print $2 }'); [ -n \"$p\" ] && kill \"$p\"");
}
