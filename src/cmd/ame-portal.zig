// ame-portal: 今の回線が、ブラウザでのログインを求めているか(フリー Wi-Fi など)を 1 回確かめる。
//
//   ame-portal            online / portal<TAB>ログインの画面の URL / offline のどれかを 1 行で出す
//   ame-portal --open     ログインが要るなら、その画面をブラウザで開く(xdg-open)
//
// 終了コード: 0 = つながっている / 1 = ログインが要る / 2 = つながらない(10 秒で諦める)
//
// 確かめ方: 必ず「204 中身なし」を返す所(cp.cloudflare.com。だめなら connectivitycheck.gstatic.com)へ
// 平文の HTTP で聞く。HTTPS だけを使うブラウザは、割り込まれると接続エラーになるだけで、ログインの画面に気づけない。
// 送るのは決まった要求だけで、クッキーや識別子は送らない。AME_PORTAL_HOST=<名前>[:<番号>] で確かめる先を変えられる。
const std = @import("std");
const portal = @import("ame_lib").portal;

const HOSTS = [_][]const u8{ "cp.cloudflare.com", "connectivitycheck.gstatic.com" };
/// 1 つの相手を待つ秒
const WAIT_S = 5;

pub fn main() u8 {
    var args = std.process.args();
    _ = args.next();
    var open = false;
    while (args.next()) |a| {
        if (std.mem.eql(u8, a, "--open")) open = true else {
            std.io.getStdErr().writeAll("使い方: ame-portal [--open]\n") catch {};
            return if (std.mem.eql(u8, a, "--help")) 0 else 64;
        }
    }
    const out = std.io.getStdOut().writer();
    // 名前を引く所・つなぐ所には待つ時間の決まりが無いので、全体を時計で止める
    const act = std.posix.Sigaction{ .handler = .{ .handler = onAlarm }, .mask = std.posix.empty_sigset, .flags = 0 };
    std.posix.sigaction(std.posix.SIG.ALRM, &act, null) catch {};
    _ = alarm(WAIT_S * HOSTS.len);
    var ub: [1024]u8 = undefined;
    const own = [_][]const u8{std.posix.getenv("AME_PORTAL_HOST") orelse ""};
    for (if (own[0].len > 0) &own else @as([]const []const u8, &HOSTS)) |h| {
        var rb: [4096]u8 = undefined;
        switch (portal.read(ask(h, &rb) catch continue, h, &ub)) {
            .online => {
                out.writeAll("online\n") catch {};
                return 0;
            },
            .login => |u| {
                _ = alarm(0);
                out.print("portal\t{s}\n", .{u}) catch {};
                if (open) {
                    var ch = std.process.Child.init(&.{ "xdg-open", u }, std.heap.page_allocator);
                    if (ch.spawnAndWait()) |_| {} else |_| std.io.getStdErr().writeAll("ame-portal: xdg-open を起動できません\n") catch {};
                }
                return 1;
            },
            .offline => {},
        }
    }
    out.writeAll("offline\n") catch {};
    return 2;
}

extern "c" fn alarm(s: c_uint) c_uint;

fn onAlarm(_: c_int) callconv(.C) void {
    _ = std.posix.write(1, "offline\n") catch {};
    std.c._exit(2);
}

/// ヘッダの終わりまで読む
fn ask(host: []const u8, buf: []u8) ![]const u8 {
    var ar = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer ar.deinit();
    const i = std.mem.lastIndexOfScalar(u8, host, ':') orelse host.len;
    const port = if (i < host.len) try std.fmt.parseInt(u16, host[i + 1 ..], 10) else 80;
    const s = try std.net.tcpConnectToHost(ar.allocator(), host[0..i], port);
    defer s.close();
    const tv = std.posix.timeval{ .tv_sec = WAIT_S, .tv_usec = 0 };
    try std.posix.setsockopt(s.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&tv));
    try s.writer().print("GET /generate_204 HTTP/1.1\r\nHost: {s}\r\nUser-Agent: Mozilla/5.0 (X11; Linux x86_64)\r\nAccept: */*\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n", .{host});
    var n: usize = 0;
    while (n < buf.len) {
        const got = s.read(buf[n..]) catch break;
        if (got == 0) break;
        n += got;
        if (std.mem.indexOf(u8, buf[0..n], "\r\n\r\n") != null) break;
    }
    return buf[0..n];
}
