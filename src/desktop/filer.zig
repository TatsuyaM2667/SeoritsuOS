// 小さなファイルマネージャーの絵: 端末で cd・mv・mkdir などを打つと、筒の「ファイル」のパネルが正面に来て、
// キャラクターが指でタップ・ドラッグして操作する。ふだんは今いるフォルダを映す。
// 段取りと指の時間割りは lib/filer.zig、面に貼るのと手は drum.zig、フォルダの中身は stage.zig
const std = @import("std");
const gfx = @import("../gfx/gfx.zig");
const theme = @import("../gfx/theme.zig");
const App = @import("../core/app.zig").App;
const Color = @import("../gfx/anim.zig").Color;
const stage = @import("stage.zig");
const lib = @import("ame_lib").filer;
const ease = @import("ame_lib").drum.ease;

const GREEN = Color.hex(0x5ee6a0);
const RED = Color.hex(0xff6b6b);

/// finger: いまの指の位置(絵の座標)。つかんでいるものは指についていく
pub fn draw(app: *App, cv: *gfx.Canvas, m: stage.Mini, finger: ?[2]f32) void {
    const p = m.plan;
    const f = lib.frame(p, m.d);
    const acc = theme.accent(app);
    const fg = theme.text(app);
    const failed = m.e >= 0 and !m.ok;
    const e: f32 = if (m.e >= 0) m.e else 0;
    // cd: 押したフォルダが広がって、行き先の中身に替わる
    const into: f32 = if (p.op == .open and m.ok and m.e >= 0) ease(e / 0.45) else 0;
    const dir = if (into > 0.5) m.next else m.cwd;
    const hot = std.meta.activeTag(p.a) == .path or (p.drag and std.meta.activeTag(p.b) == .path and m.d > lib.releaseAt(p) - 0.2);
    head(cv, dir, if (failed) "できませんでした" else m.label, fg, acc, if (failed) RED else acc, if (hot and m.d > lib.GRAB) 0.35 else 0.12);

    var nbuf: [lib.SLOTS]lib.Item = undefined;
    if (into < 0.5) {
        cv.save();
        defer cv.restore();
        cv.opacity(1 - into * 2);
        const c0 = lib.pos(p.a);
        cv.scaleAbout(c0[0], c0[1], 1 + into * 1.2);
        grid(cv, p, f, m, e, fg, acc);
    } else {
        cv.save();
        defer cv.restore();
        cv.opacity(into * 2 - 1);
        cv.scaleAbout(lib.W / 2, 112, 0.7 + 0.3 * into);
        const items = stage.miniNext(&nbuf);
        for (items, 0..) |*x, i| item(cv, x, lib.pos(.{ .slot = i }), 1, fg, acc, 1);
        if (items.len == 0) _ = cv.text(lib.W / 2, 116, 16, fg.alpha(0.6), "(空のフォルダ)", .{ .alignment = .center });
    }

    const bin: f32 = if (p.op == .discard) ease((f.k - 0.6) / 0.3) * (1 - ease((e - 0.5) / 0.3)) else 0;
    var b: [128]u8 = undefined;
    foot(cv, caption(p, &b), fg, acc, .{
        .text = if (failed) RED else fg.alpha(0.75),
        .plus = if (p.op == .create and m.d > lib.GRAB) 0.5 else 0.18,
        .trash = if (p.op == .discard and f.k > 0.7 and !failed) RED else fg.alpha(0.7),
        .lid = bin,
        .full = p.op == .discard and m.d > lib.releaseAt(p) and !failed,
    });

    // 運んでいるもの
    if (p.drag and p.op != .list and m.d >= lib.GRAB) {
        const to = lib.pos(p.b);
        var at = if (f.held) finger orelse f.at else to;
        var k: f32 = 1.12;
        var al: f32 = 1;
        var nm = if (p.op == .copy or p.src == null) (if (p.to.len > 0 and p.b == .slot and p.to.len > 0 and !f.held) p.to else p.held) else p.held;
        var col = fg;
        if (failed) {
            // うまくいかなかった: 元の所へ戻る
            const back = ease(e / 0.45);
            const from = lib.pos(p.a);
            at = .{ to[0] + (from[0] - to[0]) * back, to[1] + (from[1] - to[1]) * back };
            al = if (p.src != null and p.op != .copy) 1 else 1 - back;
            col = RED;
            k = 1;
            nm = p.held;
        } else if (!f.held) {
            const lands = p.b == .slot and p.b.slot == p.n; // 空いている所に置く
            if (lands) {
                k = 1.12 - 0.12 * ease(e / 0.2);
                if (m.e >= 0) col = GREEN;
            } else if (m.e >= 0) {
                k = 1.12 * (1 - 0.85 * ease(e / 0.35)); // 中へ吸い込まれる
                al = 1 - ease((e - 0.15) / 0.25);
            } else k = 1 + 0.06 * @sin(m.d * 9); // コマンドが終わるのを待っている
        }
        item(cv, &nm, at, k, col, if (failed) RED else acc, al);
        if (p.more > 0 and al > 0.05) {
            cv.rect(at[0] + 8, at[1] - 26, 30, 18, 9, RED.alpha(al));
            var nb: [16]u8 = undefined;
            _ = cv.text(at[0] + 23, at[1] - 12, 13, Color.hex(0xffffff).alpha(al), std.fmt.bufPrint(&nb, "+{d}", .{p.more}) catch "", .{ .alignment = .center, .bold = true });
        }
    }
}

/// 操作していない間: 今いるフォルダ。all: めくった裏(名前だけをたくさん)
pub fn rest(app: *App, cv: *gfx.Canvas, all: bool) void {
    const acc = theme.accent(app);
    const fg = theme.text(app);
    var buf: [24]lib.Item = undefined;
    const path = stage.folderPath();
    const items = stage.folderItems(&buf);
    var b: [32]u8 = undefined;
    head(cv, path, "ファイル", fg, acc, acc, 0.12);
    if (all) {
        for (items, 0..) |*x, i| {
            const y = 58 + 15 * @as(f32, @floatFromInt(i % 12));
            const cx: f32 = if (i < 12) 14 else 166;
            cv.rect(cx, y - 9, 8, 8, 2, if (x.dir) acc else fg.alpha(0.5));
            _ = cv.text(cx + 14, y, 13, fg.alpha(0.85), x.name(), .{ .max_w = 128 });
        }
        return;
    }
    const n = @min(items.len, lib.SLOTS);
    for (items[0..n], 0..) |*x, i| item(cv, x, lib.pos(.{ .slot = i }), 1, fg, acc, 1);
    if (n == 0) _ = cv.text(lib.W / 2, 116, 16, fg.alpha(0.6), "(空のフォルダ)", .{ .alignment = .center });
    foot(cv, std.fmt.bufPrint(&b, "{d}{s} 項目", .{ items.len, if (items.len == buf.len) "+" else "" }) catch "", fg, acc, .{ .text = fg.alpha(0.75), .trash = fg.alpha(0.7) });
}

/// 上の段: フォルダの名前と、していること
fn head(cv: *gfx.Canvas, dir: []const u8, right: []const u8, fg: Color, acc: Color, col: Color, hot: f32) void {
    cv.rect(10, 8, lib.W - 20, 28, if (theme.opsOn()) 0 else 7, acc.alpha(hot));
    icon(cv, 27, 23, 0.5, true, acc);
    _ = cv.text(44, 28, 17, fg, if (dir.len > 1) lib.base(dir) else "/", .{ .bold = true, .max_w = 150 });
    _ = cv.text(lib.W - 20, 28, 16, col, right, .{ .bold = true, .alignment = .right });
}

/// 下の段: 「＋」・していること・ごみ箱
fn foot(cv: *gfx.Canvas, txt: []const u8, fg: Color, acc: Color, o: struct { text: Color, plus: f32 = 0.18, trash: Color, lid: f32 = 0, full: bool = false }) void {
    cv.rect(14, 190, lib.W - 28, 1, 0, acc.alpha(0.3));
    const p = lib.pos(.plus);
    cv.rect(p[0] - 15, p[1] - 13, 30, 26, if (theme.opsOn()) 0 else 8, acc.alpha(o.plus));
    cv.rect(p[0] - 7, p[1] - 1.25, 14, 2.5, 1, fg);
    cv.rect(p[0] - 1.25, p[1] - 7, 2.5, 14, 1, fg);
    trash(cv, lib.pos(.trash), o.trash, o.lid, o.full);
    _ = cv.text(lib.W / 2, 219, 14, o.text, txt, .{ .alignment = .center, .max_w = 180 });
}

/// 今のフォルダの項目
fn grid(cv: *gfx.Canvas, p: *const lib.Plan, f: lib.Frame, m: stage.Mini, e: f32, fg: Color, acc: Color) void {
    // ls: 指で上へ送ると、下の段が出てくる
    const rows = (p.n + lib.COLS - 1) / lib.COLS;
    const scroll: f32 = if (p.op == .list and rows > 2) f.k * 76 * @as(f32, @floatFromInt(@min(rows - 2, 1))) else 0;
    const keep = cv.clip;
    defer cv.clip = keep;
    cv.clipWithin(4, 40, lib.W - 8, 149);
    if (p.n == 0 and p.op != .create) _ = cv.text(lib.W / 2, 116, 16, fg.alpha(0.6), "(空のフォルダ)", .{ .alignment = .center });
    const lifted = p.drag and p.op != .list and m.d >= lib.GRAB;
    for (p.items[0..p.n], 0..) |*x, i| {
        var at = lib.pos(.{ .slot = i });
        at[1] -= scroll;
        if (at[1] < 20 or at[1] > 230) continue;
        var al: f32 = 1;
        var k: f32 = 1;
        var col = fg;
        if (p.src) |si| if (si == i) {
            if (lifted and p.op != .copy) al = if (m.e >= 0 and m.ok) 0.22 * (1 - ease(e / 0.3)) else 0.22;
            if (p.rename and m.d >= lib.GRAB) {
                // 名前を書き替える
                cv.rect(at[0] - 38, at[1] + 18, 76, 20, 5, acc.alpha(0.3));
                if (m.e >= 0 and m.ok) {
                    const nm = p.to.name();
                    var n: usize = @intFromFloat(@as(f32, @floatFromInt(nm.len)) * ease(e / 0.6));
                    while (n > 0 and n < nm.len and (nm[n] & 0xC0) == 0x80) n -= 1;
                    item(cv, &lib.Item.init(nm[0..n], x.dir), at, 1, GREEN, acc, 1);
                    continue;
                }
                if (m.e >= 0) col = RED;
            }
        };
        const target = (p.drag and p.op != .list and p.b == .slot and p.b.slot == i);
        const tapped = p.op == .open and p.a == .slot and p.a.slot == i;
        if (target) k = 1 + 0.18 * ease((f.k - 0.6) / 0.3) * (1 - ease((e - 0.3) / 0.3)); // 上に来たフォルダがふくらむ
        if (tapped and m.d >= lib.GRAB) k = 1 - 0.12 * @max(0, 1 - (m.d - lib.GRAB) / 0.25);
        if ((target and f.k > 0.6) or (tapped and m.d >= lib.GRAB)) cv.rect(at[0] - 37, at[1] - 28, 74, 68, if (theme.opsOn()) 0 else 9, acc.alpha(0.22));
        item(cv, x, at, k, col, if (col.r == RED.r and col.g == RED.g) RED else acc, al);
    }
}

/// 1 つの項目: 絵と、その下の名前。at は絵の真ん中
fn item(cv: *gfx.Canvas, x: *const lib.Item, at: [2]f32, k: f32, col: Color, acc: Color, al: f32) void {
    if (al <= 0.02 or k <= 0.05) return;
    icon(cv, at[0], at[1], k, x.dir, (if (x.dir) acc else col).alpha(al));
    _ = cv.text(at[0], at[1] + 33 * k, 14 * k, col.alpha(al), x.name(), .{ .alignment = .center, .max_w = 74 * k });
}

fn icon(cv: *gfx.Canvas, x: f32, y: f32, k: f32, dir: bool, col: Color) void {
    if (dir) {
        cv.rect(x - 20 * k, y - 16 * k, 18 * k, 8 * k, 3 * k, col);
        cv.rect(x - 20 * k, y - 12 * k, 40 * k, 28 * k, 4 * k, col.alpha(col.a * 0.8));
        cv.rect(x - 20 * k, y - 6 * k, 40 * k, 22 * k, 4 * k, col);
    } else {
        cv.rect(x - 13 * k, y - 17 * k, 26 * k, 34 * k, 4 * k, col.alpha(col.a * 0.85));
        for (0..3) |i| cv.rect(x - 8 * k, y + (-8 + 7 * @as(f32, @floatFromInt(i))) * k, @as(f32, if (i == 2) 10 else 16) * k, 2 * k, k, Color.hex(0x0a1222).alpha(col.a * 0.6));
    }
}

/// ごみ箱。lid: ふたの開き(0 … 1)
fn trash(cv: *gfx.Canvas, at: [2]f32, col: Color, lid: f32, full: bool) void {
    cv.rect(at[0] - 9, at[1] - 6, 18, 18, 3, col);
    if (full) cv.rect(at[0] - 6, at[1] - 9, 12, 4, 1, col);
    cv.rect(at[0] - 12, at[1] - 11 - 7 * lid, 24, 3, 1.5, col);
    cv.rect(at[0] - 4, at[1] - 14 - 7 * lid, 8, 3, 1.5, col);
}

fn caption(p: *const lib.Plan, b: []u8) []const u8 {
    const h = p.held.name();
    return switch (p.op) {
        .open => if (h.len == 0) "~" else h,
        .list => std.fmt.bufPrint(b, "{d} 項目", .{p.n}) catch "",
        .discard => std.fmt.bufPrint(b, "{s} を捨てる", .{h}) catch h,
        .create => std.fmt.bufPrint(b, "{s} を作る", .{h}) catch h,
        .move, .copy => std.fmt.bufPrint(b, "{s} → {s}", .{ h, switch (p.b) {
            .slot => |i| if (p.rename or i == p.n) p.to.name() else p.items[i].name(),
            else => if (p.rename) p.to.name() else "ほかの場所",
        } }) catch h,
    };
}
