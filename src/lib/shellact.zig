//! 端末のコマンド行から、キャラクターが裏で演じる操作を決める(cd → フォルダを開く、rm → カードをほどく、など)
const std = @import("std");

pub const Act = enum { none, open, list, discard, move, copy, create, send, write };

/// コマンド行の最初のコマンド(環境変数の代入・sudo・doas・command・time・nohup・exec は飛ばす)から決める
pub fn classify(line: []const u8) Act {
    var it = std.mem.tokenizeAny(u8, line, " \t");
    var w = it.next() orelse return .none;
    while (std.mem.indexOfScalar(u8, w, '=') != null or isWrapper(w)) {
        w = it.next() orelse return .none;
    }
    w = std.fs.path.basename(w);
    const eq = std.mem.eql;
    for ([_]struct { []const []const u8, Act }{
        .{ &.{ "cd", "pushd", "popd", "z", "zi", "j" }, .open },
        .{ &.{ "ls", "ll", "la", "l", "eza", "exa", "lsd", "tree", "find", "fd", "du", "dir" }, .list },
        .{ &.{ "rm", "rmdir", "trash", "trash-put", "gio", "unlink", "shred" }, .discard },
        .{ &.{ "mv", "rename" }, .move },
        .{ &.{ "cp", "rsync", "scp", "install", "ln" }, .copy },
        .{ &.{ "mkdir", "touch", "mktemp" }, .create },
        .{ &.{ "vi", "vim", "nvim", "nano", "emacs", "hx", "helix", "micro", "kak", "code", "zed", "subl", "gedit", "kate", "ed" }, .write },
    }) |row| for (row[0]) |name| if (eq(u8, w, name)) return row[1];
    if (eq(u8, w, "git")) {
        const sub = it.next() orelse return .none;
        if (eq(u8, sub, "commit") or eq(u8, sub, "push")) return .send;
        if (eq(u8, sub, "mv")) return .move;
        if (eq(u8, sub, "rm")) return .discard;
        if (eq(u8, sub, "add")) return .create;
        if (eq(u8, sub, "status") or eq(u8, sub, "log") or eq(u8, sub, "diff")) return .list;
    }
    return .none;
}

fn isWrapper(w: []const u8) bool {
    for ([_][]const u8{ "sudo", "doas", "command", "builtin", "time", "nohup", "exec", "nice", "env" }) |x| if (std.mem.eql(u8, w, x)) return true;
    return false;
}

test "コマンド行から演じる操作を決める" {
    const t = std.testing;
    try t.expectEqual(Act.open, classify("cd ~/src"));
    try t.expectEqual(Act.list, classify("ls -la"));
    try t.expectEqual(Act.discard, classify("doas rm -rf build"));
    try t.expectEqual(Act.move, classify("mv a.txt b.txt"));
    try t.expectEqual(Act.copy, classify("LC_ALL=C cp -r a b"));
    try t.expectEqual(Act.create, classify("mkdir -p x/y"));
    try t.expectEqual(Act.send, classify("git commit -m x"));
    try t.expectEqual(Act.list, classify("git status"));
    try t.expectEqual(Act.write, classify("/usr/bin/nvim main.zig"));
    try t.expectEqual(Act.none, classify("zig build"));
    try t.expectEqual(Act.none, classify(""));
    try t.expectEqual(Act.none, classify("sudo"));
}
