// 未読メールの札(ダッシュボード)。取ってくるのは ame-fumi(src/fumi/)で、ここは
// ~/.cache/ame-shell/mail.json を読んで見せるだけ。押すとメールアプリを開く。
const std = @import("std");
const c = @import("../c.zig");
const gfx = @import("../gfx/gfx.zig");
const Color = @import("../gfx/anim.zig").Color;
const theme = @import("../gfx/theme.zig");
const sys = @import("../platform/sys.zig");
const loop = @import("../platform/loop.zig");
const App = @import("../core/app.zig").App;
const agenda = @import("agenda.zig");

pub const H: f32 = 48;
/// ダッシュボードを開いたとき、これより古ければ取り直す
const STALE_S = 5 * 60;

const New = struct { a: []const u8 = "", f: []const u8 = "", s: []const u8 = "", d: i64 = 0 };
const File = struct { synced: i64 = 0, accounts: u32 = 0, @"error": []const u8 = "", unread: u32 = 0, new: []const New = &.{} };

pub const Mail = struct {
    app: *App,
    fd: c_int = -1,
    pid: c_int = 0,
    tried_ms: u64 = 0,
    mtime: i128 = 0,
    arena: std.heap.ArenaAllocator = std.heap.ArenaAllocator.init(std.heap.c_allocator),
    file: File = .{},

    /// 開いたとき: 覚えている数を出し、古ければ裏で取り直す
    pub fn refresh(self: *Mail) void {
        self.load();
        if (self.fd >= 0 or self.file.accounts == 0 or std.time.timestamp() - self.file.synced <= STALE_S) return;
        // つながらない間、開くたびに試さない
        if (self.tried_ms != 0 and loop.nowMs() - self.tried_ms < 60 * 1000) return;
        self.tried_ms = loop.nowMs();
        const fd = sys.spawnReader(&.{ "ame-fumi", "sync" }, &self.pid) orelse return;
        self.app.loop.add(fd, c.EPOLLIN | c.EPOLLHUP, self, onRead) catch {
            _ = c.close(fd);
            return;
        };
        self.fd = fd;
    }

    fn onRead(ctx: *anyopaque, fd: c_int, _: u32) void {
        const self: *Mail = @ptrCast(@alignCast(ctx));
        var b: [512]u8 = undefined;
        if (c.read(fd, &b, b.len) > 0) return; // 終わったこと(閉じたこと)だけを待つ
        self.app.loop.remove(fd);
        _ = c.close(fd);
        self.fd = -1;
        self.load();
        self.app.dashboard.dataChanged();
    }

    fn load(self: *Mail) void {
        var cb: [600]u8 = undefined;
        var pb: [600]u8 = undefined;
        const cal = agenda.Agenda.cachePath(&cb) orelse return;
        const path = std.fmt.bufPrint(&pb, "{s}/mail.json", .{std.fs.path.dirname(cal).?}) catch return;
        const st = std.fs.cwd().statFile(path) catch {
            self.file = .{};
            self.mtime = 0;
            return;
        };
        if (st.mtime == self.mtime) return;
        self.mtime = st.mtime;
        self.file = .{};
        _ = self.arena.reset(.free_all);
        const a = self.arena.allocator();
        const s = std.fs.cwd().readFileAlloc(a, path, 1 << 20) catch return;
        self.file = std.json.parseFromSliceLeaky(File, a, s, .{ .ignore_unknown_fields = true }) catch |e| {
            std.log.warn("mail: 覚えている未読を読めません: {s}", .{@errorName(e)});
            return;
        };
    }

    /// hv = 指しているか(0〜1)
    pub fn draw(self: *Mail, cv: *gfx.Canvas, x: f32, y: f32, w: f32, hv: f32) void {
        const app = self.app;
        const acc = theme.accent(app);
        const txt = theme.text(app);
        const sub = theme.subtext(app);
        const m = &self.file;
        if (hv > 0) cv.rect(x, y, w, H, 16, Color.hex(0xffffff).alpha(0.05 * hv));
        const cy = y + H / 2 + 5;
        _ = cv.text(x + 28, cy + 1, 17, if (m.unread > 0) acc else sub, "\u{F01EE}", .{ .alignment = .center });
        if (m.accounts == 0) {
            _ = cv.text(x + 48, cy, 13, sub, "メールをつなぐと、ここに未読が出ます", .{ .max_w = w - 64 });
            return;
        }
        var b1: [48]u8 = undefined;
        const head = if (m.unread == 0) "未読はありません" else std.fmt.bufPrint(&b1, "未読 {d} 通", .{m.unread}) catch "";
        const hw = cv.text(x + 48, cy, 13.5, txt, head, .{ .bold = true });
        // 右: いつの数か
        var b2: [48]u8 = undefined;
        const mins: u32 = @intCast(std.math.clamp(@divFloor(std.time.timestamp() - m.synced, 60), 0, 99999 * 60));
        const bad = m.@"error".len > 0 and self.fd < 0;
        const status = if (self.fd >= 0) "取り直しています…" else if (bad) m.@"error" else if (mins < 1) "たった今" else if (mins < 60)
            std.fmt.bufPrint(&b2, "{d} 分前", .{mins}) catch ""
        else
            std.fmt.bufPrint(&b2, "{d} 時間前", .{mins / 60}) catch "";
        _ = cv.text(x + w - 16, cy, 10.5, if (bad) theme.danger(app) else sub.alpha(0.8), status, .{ .alignment = .right, .max_w = 220 });
        // 中: 新しい 2 通(差出人と件名)
        var px = x + 48 + hw + 22;
        const n = @min(m.new.len, 2);
        const each = (x + w - 16 - (if (bad) @as(f32, 230) else 110) - px) / @as(f32, @floatFromInt(@max(n, 1)));
        for (m.new[0..n]) |e| {
            const fw = cv.text(px, cy, 12, txt.alpha(0.9), e.f, .{ .max_w = each * 0.4 });
            _ = cv.text(px + fw + 8, cy, 12, sub, if (e.s.len > 0) e.s else "(件名なし)", .{ .max_w = each - fw - 24 });
            px += each;
        }
    }
};
