// つないだ先ごとの裏方と、覚えておくもの。
//
// 画面(view.zig)は頼み(Job)を列に入れるだけで、待たない。裏方のスレッドがサーバーと話し、結果をここの棚に置いて
// 画面を起こす。棚に触るときは必ず lock を取る。頼みが無い間は受信箱で IMAP の IDLE(新着の知らせ)を待ち、CPU は使わない。
//
// 覚えておくもの(~/.cache/ame-shell/mail/、本人だけが読める):
//   <番号>.json … 箱の一覧と、開いた箱の新しい方のメールの件名など
//   <番号>/…    … 開いた本文(文字だけにしたもの)。一覧から外れたら消す
//   ../mail.json … ダッシュボードに出す、未読の数と新しい 5 通
const std = @import("std");
const lib = @import("ame_lib");
const cl = @import("client.zig");
const send = @import("send.zig");
const Msg = cl.Msg;

const A = std.mem.Allocator;
const PAGE = 100;
const MAX_LIST = 1000;
/// 添付 1 つの大きさの上限
pub const MAX_FILE = 32 << 20;

pub const Box = struct {
    raw: []const u8,
    name: []const u8,
    role: lib.imap.Role,
    validity: u32 = 0,
    exists: u32 = 0,
    unseen: u32 = 0,
    synced: i64 = 0,
    msgs: []const Msg = &.{},
};
const Saved = struct { boxes: []const Box = &.{} };

pub const Job = union(enum) {
    sync: struct { box: []const u8, more: bool = false },
    open: struct { box: []const u8, uid: u32 },
    seen: struct { box: []const u8, uid: u32, on: bool },
    star: struct { box: []const u8, uid: u32, on: bool },
    move: struct { box: []const u8, uid: u32, to: lib.imap.Role },
    save: struct { box: []const u8, uid: u32, part: usize },
    search: struct { box: []const u8, words: []const u8 },
    send: send.Draft,
    quit,
};

/// 開いている本文
pub const Open = struct { acct: usize, box: []const u8, uid: u32, doc: ?lib.mail.Doc = null, err: []const u8 = "" };

pub const Acct = struct {
    hub: *Hub,
    ix: usize,
    acc: cl.Account,
    key: [16]u8,
    /// 箱と一覧(1 つの置き場。取り直すたびに丸ごと入れ替える)
    arena: std.heap.ArenaAllocator,
    boxes: []Box = &.{},
    busy: bool = false,
    online: bool = false,
    err: []const u8 = "",
    jobs: std.ArrayList(Job),
    /// 探した結果
    found: ?struct { box: []const u8, words: []const u8, msgs: []const Msg } = null,
    found_arena: std.heap.ArenaAllocator,
    pipe: [2]std.posix.fd_t = .{ -1, -1 },
    thread: ?std.Thread = null,

    pub fn box(s: *Acct, raw: []const u8) ?*Box {
        return for (s.boxes) |*b| {
            if (std.mem.eql(u8, b.raw, raw)) break b;
        } else null;
    }
    pub fn byRole(s: *Acct, role: lib.imap.Role) ?*Box {
        return for (s.boxes) |*b| {
            if (b.role == role) break b;
        } else null;
    }

    fn path(s: *Acct, a: A, comptime fmt: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(a, "{s}/{s}" ++ fmt, .{ s.hub.dir, &s.key } ++ args);
    }

    fn load(s: *Acct) void {
        const a = s.arena.allocator();
        const js = std.fs.cwd().readFileAlloc(a, s.path(a, ".json", .{}) catch return, 64 << 20) catch return;
        const v = std.json.parseFromSliceLeaky(Saved, a, js, .{ .ignore_unknown_fields = true }) catch return;
        s.boxes = @constCast(v.boxes);
    }

    /// 箱 1 つを新しい一覧に替える(lock を取って呼ぶ)。ほかの箱は写す
    fn replace(s: *Acct, folders: ?[]const cl.Folder, new: ?Box) !void {
        var fresh = std.heap.ArenaAllocator.init(s.hub.gpa);
        errdefer fresh.deinit();
        const a = fresh.allocator();
        var out = std.ArrayList(Box).init(a);
        if (folders) |fs| {
            for (fs) |f| {
                var b = if (s.box(f.raw)) |old| old.* else Box{ .raw = f.raw, .name = f.name, .role = f.role };
                b.role = f.role;
                try out.append(try copy(a, b));
            }
        } else for (s.boxes) |b| {
            try out.append(if (new != null and std.mem.eql(u8, new.?.raw, b.raw)) try copy(a, new.?) else try copy(a, b));
        }
        s.arena.deinit();
        s.arena = fresh;
        s.boxes = out.items;
    }

    fn write(s: *Acct, a: A) !void {
        try s.hub.put(try s.path(a, ".json", .{}), Saved{ .boxes = s.boxes });
    }

    fn body(s: *Acct, a: A, b: *const Box, uid: u32) ![]const u8 {
        return s.path(a, "/{x:0>8}-{d}-{d}.json", .{ @as(u32, @truncate(std.hash.Wyhash.hash(0, b.raw))), b.validity, uid });
    }

    /// 一覧から外れたメールの本文を消す
    fn prune(s: *Acct, a: A, b: *const Box) void {
        var d = std.fs.cwd().openDir(s.path(a, "", .{}) catch return, .{ .iterate = true }) catch return;
        defer d.close();
        const head = std.fmt.allocPrint(a, "{x:0>8}-", .{@as(u32, @truncate(std.hash.Wyhash.hash(0, b.raw)))}) catch return;
        var it = d.iterate();
        while (it.next() catch null) |e| {
            if (!std.mem.startsWith(u8, e.name, head)) continue;
            const keep = for (b.msgs) |m| {
                if (std.mem.eql(u8, e.name, std.fmt.allocPrint(a, "{s}{d}-{d}.json", .{ head, b.validity, m.uid }) catch return)) break true;
            } else false;
            if (!keep) d.deleteFile(e.name) catch {};
        }
    }

    // ---- 裏方 ----

    fn fail(s: *Acct, e: anyerror) void {
        s.hub.lock.lock();
        defer s.hub.lock.unlock();
        s.err = cl.reason(e);
        s.online = false;
    }

    fn work(s: *Acct) void {
        var client: ?cl.Client = null;
        defer if (client) |*c| c.close();
        var wait: i32 = 30_000; // つながらないとき、次に試すまで。だんだん延ばす
        var fresh = true;
        while (true) {
            var ar = std.heap.ArenaAllocator.init(s.hub.gpa);
            defer ar.deinit();
            const a = ar.allocator();
            const job: ?Job = s.take();
            if (job) |j| if (j == .quit) return;
            defer if (job) |j| drop(s.hub.gpa, j);
            if (client == null) {
                s.setBusy(true);
                if (s.connect(a)) |c| {
                    client = c;
                    wait = 30_000;
                    fresh = true;
                } else |e| {
                    s.fail(e);
                    if (job) |j| s.offline(a, j, e);
                    s.setBusy(false);
                    if (job == null) s.sleep(null, if (e == error.Denied or e == error.BadCert) -1 else wait) catch {};
                    wait = @min(wait * 2, 15 * 60_000);
                    continue;
                }
            }
            const c = &client.?;
            const done = if (job) |j| blk: {
                s.setBusy(true);
                break :blk s.run(a, c, j);
            } else if (fresh) blk: {
                s.setBusy(true);
                fresh = false;
                break :blk s.sync(a, c, "INBOX", false);
            } else blk: {
                s.setBusy(false);
                break :blk s.idle(a, c, &fresh);
            };
            done catch |e| switch (e) {
                // 頼みだけが通らなかった。つながりは生きている
                error.Refused, error.Gone, error.NoTrash, error.TooBig, error.BadText, error.NoFolder, error.AccessDenied => if (job) |j| s.hub.say(j, cl.reason(e)),
                else => {
                    c.close();
                    client = null;
                    // しばらく使わずに切られただけなら、もう 1 回だけつなぎ直して頼みを通す
                    if (job) |j| if (s.connect(a)) |c2| {
                        client = c2;
                        s.run(a, &client.?, j) catch |e2| s.offline(a, j, e2);
                        continue;
                    } else |_| {};
                    s.fail(e);
                    if (job) |j| s.offline(a, j, e);
                },
            };
            s.hub.wake();
        }
    }

    /// 1 回だけつないで受信箱を取り直す(ame-fumi sync)
    pub fn once(s: *Acct) void {
        var ar = std.heap.ArenaAllocator.init(s.hub.gpa);
        defer ar.deinit();
        const a = ar.allocator();
        var c = s.connect(a) catch |e| return s.fail(e);
        defer c.close();
        s.sync(a, &c, "INBOX", false) catch |e| s.fail(e);
    }

    /// 覚えたものを消す(つなぐのをやめたとき)
    pub fn forget(s: *Acct, a: A) void {
        std.fs.cwd().deleteTree(s.path(a, "", .{}) catch return) catch {};
        std.fs.cwd().deleteFile(s.path(a, ".json", .{}) catch return) catch {};
    }

    fn connect(s: *Acct, a: A) !cl.Client {
        var c = try cl.Client.open(s.hub.gpa, a, s.acc);
        errdefer c.close();
        const fs = try c.folders(a);
        s.hub.lock.lock();
        defer s.hub.lock.unlock();
        try s.replace(fs, null);
        s.err = "";
        s.online = true;
        return c;
    }

    fn setBusy(s: *Acct, on: bool) void {
        s.hub.lock.lock();
        const change = s.busy != on;
        s.busy = on;
        s.hub.lock.unlock();
        if (change) s.hub.wake();
    }

    fn take(s: *Acct) ?Job {
        s.hub.lock.lock();
        defer s.hub.lock.unlock();
        return if (s.jobs.items.len > 0) s.jobs.orderedRemove(0) else null;
    }

    /// 頼みか、サーバーからの知らせか、時間切れまで眠る
    fn sleep(s: *Acct, c: ?*cl.Client, ms: i32) !void {
        var fds = [2]std.posix.pollfd{ .{ .fd = s.pipe[0], .events = std.posix.POLL.IN, .revents = 0 }, .{ .fd = if (c) |x| x.w.c.fd else -1, .events = std.posix.POLL.IN, .revents = 0 } };
        _ = try std.posix.poll(&fds, ms);
        var b: [64]u8 = undefined;
        if (fds[0].revents != 0) _ = std.posix.read(s.pipe[0], &b) catch {};
    }

    fn idle(s: *Acct, a: A, c: *cl.Client, fresh: *bool) !void {
        if (!c.can_idle) {
            // 知らせの無いサーバー: 10 分ごとに見直す
            try s.sleep(null, 10 * 60_000);
            fresh.* = !s.waiting();
            return;
        }
        if (!std.mem.eql(u8, c.box, "INBOX")) try c.select(a, "INBOX");
        try c.idleStart(a);
        // 30 分で切るサーバーが多いので、その前に始め直す
        if (!c.waiting()) try s.sleep(c, 28 * 60_000);
        var fds = [1]std.posix.pollfd{.{ .fd = c.w.c.fd, .events = std.posix.POLL.IN, .revents = 0 }};
        if (c.waiting() or try std.posix.poll(&fds, 0) > 0) fresh.* = try c.idleRead(a);
        try c.idleEnd(a);
    }
    fn waiting(s: *Acct) bool {
        s.hub.lock.lock();
        defer s.hub.lock.unlock();
        return s.jobs.items.len > 0;
    }

    pub fn sync(s: *Acct, a: A, c: *cl.Client, raw: []const u8, more: bool) !void {
        try c.select(a, raw);
        s.hub.lock.lock();
        const old = if (s.box(raw)) |b| copy(a, b.*) catch null else null;
        s.hub.lock.unlock();
        var b = old orelse return error.NoFolder;
        if (b.validity != c.validity) b.msgs = &.{}; // 番号が付け直された
        const want: u32 = @intCast(@min(MAX_LIST, @max(PAGE, b.msgs.len) + @as(usize, if (more) PAGE else 0)));
        const got = try c.list(a, want, b.msgs);
        b.msgs = got[0..@min(got.len, want)];
        b.validity = c.validity;
        b.exists = c.exists;
        b.unseen = try c.unseen(a);
        b.synced = std.time.timestamp();
        s.hub.lock.lock();
        defer s.hub.lock.unlock();
        try s.replace(null, b);
        s.err = "";
        s.write(a) catch {};
        s.prune(a, &b);
        if (b.role == .inbox) s.hub.summary(a) catch {};
    }

    fn find(s: *Acct, a: A, raw: []const u8, uid: u32) !struct { Box, Msg } {
        s.hub.lock.lock();
        defer s.hub.lock.unlock();
        const b = s.box(raw) orelse return error.NoFolder;
        for (b.msgs) |m| if (m.uid == uid) return .{ try copy(a, b.*), try copy(a, m) };
        if (s.found) |f| if (std.mem.eql(u8, f.box, raw)) for (f.msgs) |m| if (m.uid == uid) return .{ try copy(a, b.*), try copy(a, m) };
        return error.Gone;
    }

    fn run(s: *Acct, a: A, c: *cl.Client, job: Job) !void {
        switch (job) {
            .sync => |j| try s.sync(a, c, j.box, j.more),
            .open => |j| {
                const b, const m = try s.find(a, j.box, j.uid);
                if (s.cached(a, &b, j.uid)) |d| s.hub.show(s.ix, j.box, j.uid, d, "") else {
                    try c.select(a, j.box);
                    if (c.validity != b.validity) return error.Gone;
                    const d = try c.body(a, m);
                    const p = try s.body(a, &b, j.uid);
                    s.hub.put(p, d) catch {};
                    s.hub.show(s.ix, j.box, j.uid, d, "");
                }
            },
            .seen => |j| {
                try c.select(a, j.box);
                try c.mark(a, j.uid, .Seen, j.on);
                // 画面が先に付けた印を、覚えておくものとダッシュボードにも
                s.hub.lock.lock();
                defer s.hub.lock.unlock();
                s.write(a) catch {};
                s.hub.summary(a) catch {};
            },
            .star => |j| {
                try c.select(a, j.box);
                try c.mark(a, j.uid, .Flagged, j.on);
            },
            .move => |j| {
                s.hub.lock.lock();
                const to = if (s.byRole(j.to)) |b| a.dupe(u8, b.raw) catch "" else "";
                s.hub.lock.unlock();
                if (to.len == 0) return error.NoTrash;
                try c.select(a, j.box);
                // 画面は先に一覧から外しているので、動かせなかったときも取り直して戻す
                const moved = c.move(a, j.uid, to);
                try s.sync(a, c, j.box, false);
                try moved;
            },
            .save => |j| {
                const b, const m = try s.find(a, j.box, j.uid);
                if (j.part >= m.parts.len) return error.Gone;
                const p = m.parts[j.part];
                if (p.size > MAX_FILE / 3 * 4 + 1000) return error.TooBig;
                try c.select(a, j.box);
                if (c.validity != b.validity) return error.Gone;
                const data = try c.part(a, j.uid, p, MAX_FILE / 3 * 4 + 1000);
                const where = try s.hub.download(a, p.name, data);
                const home = std.posix.getenv("HOME") orelse "";
                const short = home.len > 0 and std.mem.startsWith(u8, where, home);
                s.hub.say(job, try std.fmt.allocPrint(a, "{s}{s} に置きました", .{ if (short) "~" else "", if (short) where[home.len..] else where }));
            },
            .search => |j| {
                try c.select(a, j.box);
                const got = try c.search(a, j.words);
                s.hub.lock.lock();
                defer s.hub.lock.unlock();
                s.setFound(j.box, j.words, got);
            },
            .send => |d0| {
                var d = d0;
                d.files = try s.gather(a, c, d0) orelse return;
                // ここで失敗を返すと、つなぎ直してもう一度送ってしまう。送るのは必ず 1 回だけ
                const eml = send.deliver(s.hub.gpa, a, s.acc, d) catch |e| return s.hub.say(job, cl.reason(e));
                s.hub.say(job, "送りました");
                // 送った後の片付け。ここで失敗しても、送れたことは変わらない(もう一度送らない)
                s.after(a, c, d, eml) catch |e| s.hub.say(.quit, std.fmt.allocPrint(a, "送りましたが、控えを残せませんでした({s})", .{cl.reason(e)}) catch "送りましたが、控えを残せませんでした");
            },
            .quit => {},
        }
    }

    /// 付けるものの中身を読む(まだ何も送っていないので、ここでの失敗はやり直してよい)。null = わけを伝えてやめた
    fn gather(s: *Acct, a: A, c: *cl.Client, d: send.Draft) !?[]const send.File {
        const out = try a.dupe(send.File, d.files);
        var left: usize = send.MAX_FILES;
        for (out) |*f| {
            if (f.path.len > 0) {
                f.data = std.fs.cwd().readFileAlloc(a, f.path, left) catch |e| {
                    s.hub.say(.{ .send = d }, try std.fmt.allocPrint(a, "{s}: {s}", .{ clip(f.name, 60), if (e == error.FileTooBig) "添付が大きすぎます(合わせて 18MB まで)" else "読めません" }));
                    return null;
                };
            } else {
                const b, const m = try s.find(a, d.box, d.fwd);
                if (f.part >= m.parts.len) return error.Gone;
                try c.select(a, d.box);
                if (c.validity != b.validity) return error.Gone;
                const p = m.parts[f.part];
                const max = left / 3 * 4 + 1000;
                if (p.size > max) return error.TooBig; // 途中までの添付を送らない
                f.mime = p.mime;
                f.data = try c.part(a, d.fwd, p, max);
                if (f.data.len > left) return error.TooBig;
            }
            left -= f.data.len;
        }
        return out;
    }

    fn after(s: *Acct, a: A, c: *cl.Client, d: send.Draft, eml: []const u8) !void {
        // Gmail は、送ったものを自分で残す
        if (s.acc.kind != .google and !std.mem.startsWith(u8, s.acc.smtp, "smtp.gmail.com:")) {
            s.hub.lock.lock();
            const to = if (s.byRole(.sent)) |b| a.dupe(u8, b.raw) catch "" else "";
            s.hub.lock.unlock();
            if (to.len > 0) try c.append(a, to, eml);
        }
        if (d.answers != 0) {
            try c.select(a, d.box);
            try c.mark(a, d.answers, .Answered, true);
        }
    }

    /// lock を取って呼ぶ
    fn setFound(s: *Acct, raw: []const u8, words: []const u8, msgs: []const Msg) void {
        s.found = null;
        _ = s.found_arena.reset(.free_all);
        const a = s.found_arena.allocator();
        s.found = .{ .box = a.dupe(u8, raw) catch return, .words = a.dupe(u8, words) catch return, .msgs = copy(a, msgs) catch return };
    }

    fn cached(s: *Acct, a: A, b: *const Box, uid: u32) ?lib.mail.Doc {
        const js = std.fs.cwd().readFileAlloc(a, s.body(a, b, uid) catch return null, 16 << 20) catch return null;
        return std.json.parseFromSliceLeaky(lib.mail.Doc, a, js, .{ .ignore_unknown_fields = true }) catch null;
    }

    /// つながらないときの頼み: 覚えている本文なら見せる。ほかは、できなかったと伝える
    fn offline(s: *Acct, a: A, job: Job, e: anyerror) void {
        if (job == .open) {
            if (s.find(a, job.open.box, job.open.uid)) |f| {
                if (s.cached(a, &f[0], job.open.uid)) |d| return s.hub.show(s.ix, job.open.box, job.open.uid, d, "");
            } else |_| {}
            s.hub.show(s.ix, job.open.box, job.open.uid, null, cl.reason(e));
        } else if (job != .sync) s.hub.say(job, cl.reason(e));
    }
};

/// 頼みが持っていたものを手放す
fn drop(gpa: A, j: Job) void {
    switch (j) {
        .send => |d| if (d.mem) |m| {
            m.deinit();
            gpa.destroy(m);
        },
        .search => |x| gpa.free(x.words),
        else => {},
    }
}

pub const Hub = struct {
    gpa: A,
    lock: std.Thread.Mutex = .{},
    dir: []const u8,
    accts: []*Acct = &.{},
    /// 画面を起こす(裏方のスレッドから呼ばれる)
    waker: ?*const fn () void = null,
    open: ?Open = null,
    open_arena: std.heap.ArenaAllocator,
    /// 画面の端に出す知らせ(出した時刻つき)
    note: [240]u8 = undefined,
    note_len: usize = 0,
    note_at: i64 = 0,
    /// 送れた・送れなかった(書く画面を閉じるかどうか)
    sent: enum { none, ok, failed } = .none,

    pub fn init(gpa: A) !Hub {
        const base = if (std.posix.getenv("XDG_CACHE_HOME")) |x| (if (x.len > 0) x else null) else null;
        const dir = if (base) |b| try std.fmt.allocPrint(gpa, "{s}/ame-shell/mail", .{b}) else try std.fmt.allocPrint(gpa, "{s}/.cache/ame-shell/mail", .{std.posix.getenv("HOME") orelse return error.NoHome});
        try std.fs.cwd().makePath(dir);
        var d = try std.fs.cwd().openDir(dir, .{ .iterate = true });
        defer d.close();
        d.chmod(0o700) catch {};
        return .{ .gpa = gpa, .dir = dir, .open_arena = std.heap.ArenaAllocator.init(gpa) };
    }

    pub fn add(h: *Hub, accs: []const cl.Account) !void {
        h.accts = try h.gpa.alloc(*Acct, accs.len);
        for (accs, 0..) |acc, i| {
            const s = try h.gpa.create(Acct);
            s.* = .{ .hub = h, .ix = i, .acc = acc, .key = key(acc), .arena = std.heap.ArenaAllocator.init(h.gpa), .found_arena = std.heap.ArenaAllocator.init(h.gpa), .jobs = std.ArrayList(Job).init(h.gpa) };
            h.accts[i] = s;
            const p = try s.path(h.gpa, "", .{});
            defer h.gpa.free(p);
            std.fs.cwd().makePath(p) catch {};
            s.load();
        }
    }

    /// つなぎ先の番号(ファイルの名前にメールアドレスを出さない)
    fn key(acc: cl.Account) [16]u8 {
        var k: [16]u8 = undefined;
        var hs = std.hash.Wyhash.init(1);
        hs.update(acc.user);
        hs.update("\x00");
        hs.update(acc.imap);
        _ = std.fmt.bufPrint(&k, "{x:0>16}", .{hs.final()}) catch unreachable;
        return k;
    }

    pub fn start(h: *Hub) !void {
        for (h.accts) |s| {
            s.pipe = try std.posix.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
            s.thread = try std.Thread.spawn(.{ .stack_size = 2 << 20 }, Acct.work, .{s});
        }
    }

    /// lock を取らずに呼ぶ。箱の名前は、頼みが済むまで消えない所に置いておくこと(一覧の中の文字は、取り直すと消える)
    pub fn ask(h: *Hub, acct: usize, job: Job) void {
        const s = h.accts[acct];
        h.lock.lock();
        s.jobs.append(job) catch {};
        h.lock.unlock();
        _ = std.posix.write(s.pipe[1], "x") catch {};
    }

    pub fn wake(h: *Hub) void {
        if (h.waker) |f| f();
    }

    pub fn say(h: *Hub, job: Job, s: []const u8) void {
        h.lock.lock();
        defer h.lock.unlock();
        if (job == .send) h.sent = if (std.mem.eql(u8, s, "送りました")) .ok else .failed;
        var n = @min(s.len, h.note.len);
        while (n > 0 and n < s.len and s[n] & 0xC0 == 0x80) n -= 1;
        @memcpy(h.note[0..n], s[0..n]);
        h.note_len = n;
        h.note_at = std.time.milliTimestamp();
        h.wake();
    }

    fn show(h: *Hub, acct: usize, box: []const u8, uid: u32, doc: ?lib.mail.Doc, err: []const u8) void {
        h.lock.lock();
        defer h.lock.unlock();
        // 待っている間に別のメールを開いていたら、捨てる
        const o = &(h.open orelse return);
        if (o.acct != acct or o.uid != uid or !std.mem.eql(u8, o.box, box)) return;
        o.doc = if (doc) |d| copy(h.open_arena.allocator(), d) catch null else null;
        o.err = err;
        h.wake();
    }

    /// 開くメールを決める(lock を取って呼ぶ)
    pub fn setOpen(h: *Hub, acct: usize, box: []const u8, uid: u32) void {
        _ = h.open_arena.reset(.{ .retain_with_limit = 256 << 10 });
        h.open = .{ .acct = acct, .box = h.open_arena.allocator().dupe(u8, box) catch return, .uid = uid };
    }

    /// 本人だけが読めるファイルに、丸ごと書いてから置き換える
    fn put(h: *Hub, path: []const u8, v: anytype) !void {
        _ = h;
        var f = try std.fs.cwd().atomicFile(path, .{ .mode = 0o600 });
        defer f.deinit();
        var bw = std.io.bufferedWriter(f.file.writer());
        try std.json.stringify(v, .{}, bw.writer());
        try bw.flush();
        try f.finish();
    }

    const New = struct { a: []const u8, f: []const u8, s: []const u8, d: i64 };
    /// ダッシュボードに出すもの(lock を取って呼ぶ)
    pub fn summary(h: *Hub, a: A) !void {
        var unread: u32 = 0;
        var err: []const u8 = "";
        var synced: i64 = std.math.maxInt(i64);
        var new = std.ArrayList(New).init(a);
        for (h.accts) |s| {
            if (s.err.len > 0) err = s.err;
            const b = s.byRole(.inbox) orelse continue;
            unread += b.unseen;
            synced = @min(synced, b.synced);
            var n: usize = 0;
            for (b.msgs) |m| if (!m.seen and n < 5) {
                n += 1;
                const f = if (m.from.len > 0) m.from[0] else lib.imap.Addr{ .name = "", .addr = "" };
                try new.append(.{ .a = s.acc.user, .f = clip(if (f.name.len > 0) f.name else f.addr, 80), .s = clip(m.subject, 160), .d = m.date });
            };
        }
        std.mem.sort(New, new.items, {}, struct {
            fn lt(_: void, x: New, y: New) bool {
                return x.d > y.d;
            }
        }.lt);
        const p = try std.fmt.allocPrint(a, "{s}/../mail.json", .{h.dir});
        try h.put(p, .{ .synced = if (h.accts.len == 0 or synced == std.math.maxInt(i64)) 0 else synced, .accounts = h.accts.len, .@"error" = err, .unread = unread, .new = new.items[0..@min(5, new.items.len)] });
    }

    /// 添付を「ダウンロード」に置く。名前は送り主の言うままにせず、フォルダの区切りと隠しファイルの点を外し、上書きもしない
    pub fn download(h: *Hub, a: A, name0: []const u8, data: []const u8) ![]const u8 {
        _ = h;
        const dir = try downloads(a);
        try std.fs.cwd().makePath(dir);
        const name = try safeName(a, name0);
        const ext = std.fs.path.extension(name);
        for (1..1000) |i| {
            const p = if (i == 1) try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, name }) else try std.fmt.allocPrint(a, "{s}/{s} ({d}){s}", .{ dir, name[0 .. name.len - ext.len], i, ext });
            const f = std.fs.cwd().createFile(p, .{ .exclusive = true, .mode = 0o600 }) catch |e| if (e == error.PathAlreadyExists) continue else return error.AccessDenied;
            defer f.close();
            f.writeAll(data) catch {
                std.fs.cwd().deleteFile(p) catch {};
                return error.AccessDenied;
            };
            return p;
        }
        return error.AccessDenied;
    }
};

fn downloads(a: A) ![]const u8 {
    const home = std.posix.getenv("HOME") orelse return error.NoHome;
    const conf = if (std.posix.getenv("XDG_CONFIG_HOME")) |x| x else try std.fmt.allocPrint(a, "{s}/.config", .{home});
    const s = std.fs.cwd().readFileAlloc(a, try std.fmt.allocPrint(a, "{s}/user-dirs.dirs", .{conf}), 1 << 16) catch "";
    var it = std.mem.tokenizeScalar(u8, s, '\n');
    while (it.next()) |l| if (std.mem.startsWith(u8, l, "XDG_DOWNLOAD_DIR=\"$HOME/")) {
        const v = std.mem.trimRight(u8, l["XDG_DOWNLOAD_DIR=\"$HOME/".len..], "\" \r");
        if (v.len > 0 and std.mem.indexOfAny(u8, v, "\"\\$`") == null) return std.fmt.allocPrint(a, "{s}/{s}", .{ home, v });
    };
    return std.fmt.allocPrint(a, "{s}/Downloads", .{home});
}

pub fn safeName(a: A, s: []const u8) ![]const u8 {
    const o = try a.dupe(u8, clip(std.mem.trim(u8, s, " ."), 120));
    for (o) |*ch| if (ch.* == '/' or ch.* == '\\' or ch.* == ':' or ch.* < 0x20) {
        ch.* = '_';
    };
    return if (o.len == 0) "file" else o;
}

/// UTF-8 の途中で切らずに n バイトまで
pub fn clip(s: []const u8, n: usize) []const u8 {
    var e = @min(s.len, n);
    while (e > 0 and e < s.len and s[e] & 0xC0 == 0x80) e -= 1;
    return s[0..e];
}

/// 中の文字列や並びも含めて写す
pub fn copy(a: A, v: anytype) error{OutOfMemory}!@TypeOf(v) {
    const T = @TypeOf(v);
    switch (@typeInfo(T)) {
        .Struct => |i| {
            var o: T = undefined;
            inline for (i.fields) |f| @field(o, f.name) = try copy(a, @field(v, f.name));
            return o;
        },
        .Pointer => |p| {
            const o = try a.alloc(p.child, v.len);
            for (v, o) |x, *y| y.* = try copy(a, x);
            return o;
        },
        else => return v,
    }
}

test "添付の名前" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const e = std.testing.expectEqualStrings;
    try e("_.._etc_passwd", try safeName(ar.allocator(), "../../etc/passwd"));
    try e("bashrc", try safeName(ar.allocator(), ".bashrc"));
    try e("file", try safeName(ar.allocator(), ".."));
    try e("請求.pdf", try safeName(ar.allocator(), "請求.pdf"));
}

test "丸ごと写す" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const m = Msg{ .uid = 3, .subject = "題", .from = &.{.{ .name = "山", .addr = "y@x" }} };
    const n = try copy(ar.allocator(), m);
    try std.testing.expect(n.subject.ptr != m.subject.ptr and n.from[0].name.ptr != m.from[0].name.ptr);
    try std.testing.expectEqualStrings("y@x", n.from[0].addr);
}
