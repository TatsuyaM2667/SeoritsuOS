// 名前を引いてつなぎ、暗号(TLS 1.2 / 1.3)で包む。暗号とサーバーの証明書の確認は OpenSSL(libssl)に任せる。
// 証明書を確かめられない相手とは、必ず話さない(確かめない設定は無い)。ame-yatagarasu と ame-fumi が使う。
const std = @import("std");
const posix = std.posix;

// OpenSSL(使う関数だけ。ヘッダのマクロに頼らない)
const SSL = opaque {};
const SSL_CTX = opaque {};
const SSL_METHOD = opaque {};
extern fn TLS_client_method() ?*const SSL_METHOD;
extern fn SSL_CTX_new(m: ?*const SSL_METHOD) ?*SSL_CTX;
extern fn SSL_CTX_set_default_verify_paths(ctx: *SSL_CTX) c_int;
extern fn SSL_CTX_set_verify(ctx: *SSL_CTX, mode: c_int, cb: ?*anyopaque) void;
extern fn SSL_CTX_ctrl(ctx: *SSL_CTX, cmd: c_int, larg: c_long, parg: ?*anyopaque) c_long;
extern fn SSL_new(ctx: *SSL_CTX) ?*SSL;
extern fn SSL_ctrl(s: *SSL, cmd: c_int, larg: c_long, parg: ?*anyopaque) c_long;
extern fn SSL_set1_host(s: *SSL, host: [*:0]const u8) c_int;
extern fn SSL_set_fd(s: *SSL, fd: c_int) c_int;
extern fn SSL_connect(s: *SSL) c_int;
extern fn SSL_read(s: *SSL, buf: [*]u8, n: c_int) c_int;
extern fn SSL_write(s: *SSL, buf: [*]const u8, n: c_int) c_int;
extern fn SSL_pending(s: *SSL) c_int;
extern fn SSL_get_error(s: *SSL, ret: c_int) c_int;
extern fn SSL_get_verify_result(s: *SSL) c_long;
extern fn SSL_free(s: *SSL) void;
extern fn ERR_clear_error() void;
const SSL_VERIFY_PEER = 1;
const SSL_CTRL_SET_TLSEXT_HOSTNAME = 55;
const SSL_CTRL_SET_MIN_PROTO_VERSION = 123;
const TLS1_2_VERSION = 0x0303;
const SSL_ERROR_ZERO_RETURN = 6;
const SSL_ERROR_SYSCALL = 5;

var ctx_lock = std.Thread.Mutex{};
var ssl_ctx: ?*SSL_CTX = null;
/// 証明書を確かめられなかったわけ(X509 の番号)
pub threadlocal var verify_code: c_long = 0;

fn context() !*SSL_CTX {
    ctx_lock.lock();
    defer ctx_lock.unlock();
    if (ssl_ctx) |c| return c;
    const ctx = SSL_CTX_new(TLS_client_method()) orelse return error.NoSsl;
    if (SSL_CTX_set_default_verify_paths(ctx) != 1) return error.NoCaFiles;
    SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER, null);
    _ = SSL_CTX_ctrl(ctx, SSL_CTRL_SET_MIN_PROTO_VERSION, TLS1_2_VERSION, null);
    ssl_ctx = ctx;
    return ctx;
}

pub const Conn = struct {
    fd: posix.socket_t,
    ssl: ?*SSL = null,

    /// 暗号なしでつなぐ(この後 secure で包む)。timeout = 諦めるまでの秒(0 = OS に任せる)
    pub fn open(a: std.mem.Allocator, host: []const u8, port: u16, timeout: u32) !Conn {
        const list = std.net.getAddressList(a, host, port) catch return error.NoName;
        defer list.deinit();
        if (list.addrs.len == 0) return error.NoName;
        for (list.addrs) |addr| {
            const s = posix.socket(addr.any.family, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, posix.IPPROTO.TCP) catch continue;
            var c = Conn{ .fd = s };
            // Linux の connect は SO_SNDTIMEO の時間で諦める
            if (timeout > 0) c.limit(posix.SO.SNDTIMEO, timeout);
            posix.connect(s, &addr.any, addr.getOsSockLen()) catch {
                posix.close(s);
                continue;
            };
            if (timeout > 0) c.limit(posix.SO.SNDTIMEO, 0);
            return c;
        }
        return error.NoRoute;
    }

    fn limit(c: *Conn, opt: u32, secs: u32) void {
        const tv = posix.timeval{ .tv_sec = @intCast(secs), .tv_usec = 0 };
        posix.setsockopt(c.fd, posix.SOL.SOCKET, opt, std.mem.asBytes(&tv)) catch {};
    }

    /// 送る・受け取るを、この秒数で諦める
    pub fn patience(c: *Conn, secs: u32) void {
        c.limit(posix.SO.SNDTIMEO, secs);
        c.limit(posix.SO.RCVTIMEO, secs);
    }

    /// 暗号で包む。証明書が host のものと確かめられなければ error.BadCert
    pub fn secure(c: *Conn, a: std.mem.Allocator, host: []const u8) !void {
        const s = SSL_new(try context()) orelse return error.NoSsl;
        errdefer SSL_free(s);
        const hz = try a.dupeZ(u8, host);
        defer a.free(hz);
        // SNI(どのサイトか)と、証明書の名前の確認
        _ = SSL_ctrl(s, SSL_CTRL_SET_TLSEXT_HOSTNAME, 0, @constCast(@ptrCast(hz.ptr)));
        if (SSL_set1_host(s, hz.ptr) != 1) return error.NoSsl;
        _ = SSL_set_fd(s, c.fd);
        ERR_clear_error();
        if (SSL_connect(s) != 1) {
            verify_code = SSL_get_verify_result(s);
            return if (verify_code != 0) error.BadCert else error.Handshake;
        }
        c.ssl = s;
    }

    pub fn close(c: *Conn) void {
        if (c.ssl) |s| SSL_free(s);
        c.ssl = null;
        posix.close(c.fd);
    }

    pub fn write(c: *Conn, data: []const u8) !void {
        var off: usize = 0;
        while (off < data.len) {
            if (c.ssl) |s| {
                ERR_clear_error();
                const n = SSL_write(s, data[off..].ptr, @intCast(@min(data.len - off, 1 << 30)));
                if (n <= 0) return error.SendFailed;
                off += @intCast(n);
            } else {
                off += posix.write(c.fd, data[off..]) catch return error.SendFailed;
            }
        }
    }

    /// 0 = 相手が閉じた
    pub fn read(c: *Conn, buf: []u8) !usize {
        if (c.ssl) |s| {
            ERR_clear_error();
            const n = SSL_read(s, buf.ptr, @intCast(buf.len));
            if (n > 0) return @intCast(n);
            const e = SSL_get_error(s, n);
            // 閉じる合図なしに切るサーバも多い(Connection: close)ので、それも終わりとみなす
            if (e == SSL_ERROR_ZERO_RETURN or e == SSL_ERROR_SYSCALL) return 0;
            return error.ReceiveFailed;
        }
        return posix.read(c.fd, buf) catch error.ReceiveFailed;
    }

    /// 受け取って、まだ渡していないものがある(poll では分からない)
    pub fn pending(c: *Conn) bool {
        return if (c.ssl) |s| SSL_pending(s) > 0 else false;
    }
};
