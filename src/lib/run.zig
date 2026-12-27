// 外のコマンドを動かし、出力を全部受け取る(std.process.Child.run の代わり)。
//
// Zig 0.13 の Child.run には 2 つの穴がある:
//   * 出力が上限を超えると、子を片付けずに戻る(止まった子とパイプが、呼ぶたびに 1 つずつ残る)
//   * c_allocator・page_allocator を渡すと、中で未定義の ptr を比べて落ちることがある
// ここでは、どう終わっても必ず子を片付け、中の作業には自分のアロケータを使う。
const std = @import("std");
const Child = std.process.Child;

pub const Args = struct {
    allocator: std.mem.Allocator,
    argv: []const []const u8,
    max_output_bytes: usize = 50 * 1024,
    /// 上限を超えたら、失敗にせず、そこまでを返す(頭のほうだけ見ればよいとき)
    cut: bool = false,
};

/// 返す stdout・stderr は allocator のもの
pub fn run(args: Args) !Child.RunResult {
    var ar = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer ar.deinit();
    var ch = Child.init(args.argv, ar.allocator());
    ch.stdin_behavior = .Ignore;
    ch.stdout_behavior = .Pipe;
    ch.stderr_behavior = .Pipe;
    try ch.spawn();
    const max = args.max_output_bytes;
    var poller = std.io.poll(ar.allocator(), enum { out, err }, .{ .out = ch.stdout.?, .err = ch.stderr.? });
    defer poller.deinit();
    const over = while (poller.poll() catch |e| {
        _ = ch.kill() catch {};
        return e;
    }) {
        if (poller.fifo(.out).count > max or poller.fifo(.err).count > max) break true;
    } else false;
    const term: Child.Term = if (over) blk: {
        _ = ch.kill() catch {}; // 止めて、終わるのを待つ
        if (!args.cut) return error.StdoutStreamTooLong;
        break :blk .{ .Exited = 0 };
    } else try ch.wait();
    const out = try copy(args.allocator, poller.fifo(.out), max);
    errdefer args.allocator.free(out);
    return .{ .term = term, .stdout = out, .stderr = try copy(args.allocator, poller.fifo(.err), max) };
}

fn copy(a: std.mem.Allocator, f: *std.io.PollFifo, max: usize) ![]u8 {
    const out = try a.alloc(u8, @min(f.count, max));
    var n: usize = 0;
    while (n < out.len) {
        const s = f.readableSlice(n);
        const k = @min(s.len, out.len - n);
        @memcpy(out[n..][0..k], s[0..k]);
        n += k;
    }
    return out;
}

/// 片付いていない子があるか(試験用)
fn leftover() bool {
    var st: c_int = 0;
    return std.c.waitpid(-1, &st, std.posix.W.NOHANG) != -1;
}

test "ふつうに終わる・失敗・無いコマンド" {
    const T = std.testing;
    const r = try run(.{ .allocator = T.allocator, .argv = &.{ "sh", "-c", "echo abc; echo x >&2; exit 3" } });
    defer T.allocator.free(r.stdout);
    defer T.allocator.free(r.stderr);
    try T.expectEqualStrings("abc\n", r.stdout);
    try T.expectEqualStrings("x\n", r.stderr);
    try T.expectEqual(Child.Term{ .Exited = 3 }, r.term);
    try T.expectError(error.FileNotFound, run(.{ .allocator = T.allocator, .argv = &.{"ame-no-such-command"} }));
    try T.expect(!leftover());
}

test "上限を超えても、子を残さない" {
    const T = std.testing;
    const argv = [_][]const u8{ "sh", "-c", "while :; do echo 0123456789; done" };
    try T.expectError(error.StdoutStreamTooLong, run(.{ .allocator = T.allocator, .argv = &argv, .max_output_bytes = 1000 }));
    try T.expect(!leftover());
    const r = try run(.{ .allocator = T.allocator, .argv = &argv, .max_output_bytes = 1000, .cut = true });
    defer T.allocator.free(r.stdout);
    defer T.allocator.free(r.stderr);
    try T.expectEqual(@as(usize, 1000), r.stdout.len);
    try T.expect(std.mem.startsWith(u8, r.stdout, "0123456789\n0123456789\n"));
    try T.expect(!leftover());
}
