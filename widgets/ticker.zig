// 株価の帯: 証券取引所の電光掲示板のように、銘柄・値・前日比を右から左へ流し続ける(オペレーションスペースの下)。
// 銘柄の表はホストが ame_ticker() の場所(abi.Ticker)へ書く。文字の幅は測れないので、バイト数から見積もる。
const ame = @import("ame.zig");
const abi = @import("abi");

pub var ticker: abi.Ticker = .{};

fn ame_ticker() callconv(.C) u32 {
    return @intFromPtr(&ticker);
}
comptime {
    @export(ame_ticker, .{ .name = "ame_ticker" });
}

pub const W = struct {
    pub var state: extern struct {
        /// 流れた量(px)
        off: f32 = 0,
        /// 指が乗っている間はゆっくり
        hover: u32 = 0,
        speed: ame.Spring = ame.Spring.init(1, 0.5, 1),
    } = .{};

    pub fn height(_: f32) f32 {
        return 40;
    }

    /// 文字列のおおよその幅(ASCII は 0.58 文字、日本語は 1 文字分)
    fn approxW(s: []const u8, size: f32) f32 {
        var w: f32 = 0;
        for (s) |b| {
            if (b < 0x80) w += 0.58 else if (b >= 0xc0) w += 1.0;
        }
        return w * size;
    }

    fn cellW(q: *const abi.TickQuote, size: f32) f32 {
        return approxW(q.name[0..@min(q.name_len, 40)], size) + approxW("00000.00", size * 1.1) + approxW("▲0.00%", size) + 3.2 * size;
    }

    pub fn frame(dt: f32, w: f32, h: f32) bool {
        const st = &state;
        // usize にする: @min は型を u6 に狭め、n * 3 があふれる(リリースでは折り返して 8 銘柄で止まった)
        const n: usize = @min(ticker.n, 32);
        const size = h * 0.42;
        // 地と上下の線
        ame.rect(0, 0, w, h, 0, 0x0a0502e6);
        ame.rect(0, 0, w, 1.5, 0, 0xffb340b0);
        ame.rect(0, h - 1.5, w, 1.5, 0, 0xffb34060);
        if (n == 0) {
            ame.text(w / 2, h * 0.66, size, 0xb08a70ff, "相場の受信待ち…", false, .center, 0, 0);
            return false;
        }
        var total: f32 = 0;
        for (ticker.q[0..n]) |*q| total += cellW(q, size);
        st.speed.target = if (st.hover != 0) 0.15 else 1;
        _ = st.speed.step(dt);
        st.off += dt * 70 * st.speed.x;
        if (st.off >= total) st.off -= total;
        // 左端から並べ、はみ出したら 2 周目を足す
        ame.clip(0, 0, w, h);
        var x = -st.off;
        var k: usize = 0;
        while (x < w and k < n * 3) : (k += 1) {
            const q = &ticker.q[k % n];
            const cw = cellW(q, size);
            if (x + cw > 0) {
                const up = q.chg >= 0;
                const col: u32 = if (up) 0x3dffa0ff else 0xff2a36ff;
                const base = h * 0.68;
                const name = q.name[0..@min(q.name_len, 40)];
                ame.text(x + size * 0.6, base, size, 0xffb340ff, name, true, .left, 0, 0);
                const px = x + size * 0.6 + approxW(name, size) + size * 0.7;
                const price = if (q.price >= 1000) ame.fmt("{d:.0}", .{q.price}) else ame.fmt("{d:.2}", .{q.price});
                ame.text(px, base, size * 1.1, 0xffe9d6ff, price, true, .left, 0, 0);
                const cx = px + approxW("00000.00", size * 1.1) + size * 0.4;
                const a = if (q.chg < 0) -q.chg else q.chg;
                ame.text(cx, base, size, col, ame.fmt("{s}{d:.2}%", .{ if (up) "▲" else "▼", a }), true, .left, 0, if (a >= 2) 6 else 0);
                // 区切り
                ame.rect(x + cw - 1, h * 0.25, 1, h * 0.5, 0, 0xff7a1a50);
            }
            x += cw;
        }
        return true;
    }

    pub fn pointer(kind: ame.PointerKind, _: f32, _: f32) bool {
        state.hover = @intFromBool(kind == .motion);
        return false;
    }
};

comptime {
    ame.exportWidget(W);
}
