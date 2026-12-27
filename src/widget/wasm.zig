// WASM ウィジェットの実行(wasm3)。
//
// wasm3 を選んだ理由(docs/decisions.md に詳細): 純 C で依存なし、musl でもそのままビルドでき、
// インタプリタでも十分速い(ウィジェットは1フレーム数十命令〜数千命令程度)。WAMR は JIT/AOT
// を使うと速いが、ビルド構成が大きく CMake 前提なので「zig build 一発」の方針に合わない。
//
// サンドボックス: ウィジェットに与える import は "ame.action" だけ。WASI は有効にしないので
// ファイル・ネットワーク・時計にも触れられない(時刻はホストがストアに書き込む)。
// ほかの人が作ったものも動かすので、中身は信じない: 読み込むときに wasm3 が検証し、メモリの量と 1 回の実行量に上限を付け、
// ウィジェットが返す番地は、使うたびにメモリの中かを確かめる。
const std = @import("std");
const c = @import("../c.zig");
const abi = @import("widget_abi.zig");

/// ウィジェット 1 つのメモリの上限(同梱のものは 1MiB で作っている)
const MEMORY_MAX = 4 << 20;
/// 1 回の呼び出しで実行できる量(同梱のものは多くて数万。無限ループなら、ここで止まる)
const GAS = 20_000_000;

pub const ActionFn = *const fn (ctx: *anyopaque, action: abi.Action, value: f32) void;

pub const Widget = struct {
    alloc: std.mem.Allocator,
    name: [32]u8 = undefined,
    name_len: usize = 0,
    path: [512]u8 = undefined,
    path_len: usize = 0,
    bytes: []u8 = &.{},
    env: c.IM3Environment = null,
    rt: c.IM3Runtime = null,
    mod: c.IM3Module = null,
    f_frame: c.IM3Function = null,
    f_height: c.IM3Function = null,
    f_pointer: c.IM3Function = null,
    f_state: c.IM3Function = null,
    f_state_size: c.IM3Function = null,
    store_off: u32 = 0,
    cmds_off: u32 = 0,
    host_ctx: *anyopaque,
    host_action: ActionFn,
    failed: bool = false,

    pub fn nameStr(self: *const Widget) []const u8 {
        return self.name[0..self.name_len];
    }

    pub fn load(alloc: std.mem.Allocator, path: []const u8, name: []const u8, ctx: *anyopaque, action: ActionFn) !*Widget {
        const self = try alloc.create(Widget);
        self.* = .{ .alloc = alloc, .host_ctx = ctx, .host_action = action };
        self.name_len = @min(name.len, self.name.len);
        @memcpy(self.name[0..self.name_len], name[0..self.name_len]);
        self.path_len = @min(path.len, self.path.len);
        @memcpy(self.path[0..self.path_len], path[0..self.path_len]);
        self.instantiate() catch |e| {
            alloc.destroy(self);
            return e;
        };
        return self;
    }

    fn check(r: c.M3Result, what: []const u8) !void {
        if (r != null) {
            std.log.err("wasm: {s}: {s}", .{ what, std.mem.sliceTo(r, 0) });
            return error.Wasm;
        }
    }

    fn instantiate(self: *Widget) !void {
        self.bytes = try std.fs.cwd().readFileAlloc(self.alloc, self.path[0..self.path_len], 4 << 20);
        errdefer self.alloc.free(self.bytes);
        self.env = c.m3_NewEnvironment() orelse return error.Wasm;
        errdefer c.m3_FreeEnvironment(self.env);
        // スタック 64KiB。userdata に自分を入れて import 関数から引けるようにする。
        self.rt = c.m3_NewRuntime(self.env, 64 * 1024, self) orelse return error.Wasm;
        errdefer c.m3_FreeRuntime(self.rt);
        try check(c.m3_SetResourceLimit(self.rt, c.c_m3Limit_MemoryBytes, MEMORY_MAX), "memory limit");
        try check(c.m3_SetResourceLimit(self.rt, c.c_m3Limit_GasUnits, GAS), "gas limit");
        var module: c.IM3Module = null;
        try check(c.m3_ParseModule(self.env, &module, self.bytes.ptr, @intCast(self.bytes.len)), "parse");
        try check(c.m3_LoadModule(self.rt, module), "load"); // 失敗しても、module は rt のもの
        self.mod = module;
        // import が無いウィジェットもあるので「見つからない」は無視する
        const r = c.m3_LinkRawFunction(module, "ame", "action", "v(if)", hostAction);
        if (r != null and r != c.m3Err_functionLookupFailed) try check(r, "link action");

        const F32 = c.c_m3Type_f32;
        const I32 = c.c_m3Type_i32;
        self.f_frame = try self.find("ame_frame", &.{ F32, F32, F32 }, I32);
        self.f_height = try self.find("ame_height", &.{F32}, F32);
        self.f_pointer = try self.find("ame_pointer", &.{ I32, F32, F32 }, I32);
        self.f_state = try self.find("ame_state", &.{}, I32);
        self.f_state_size = try self.find("ame_state_size", &.{}, I32);
        self.store_off = try self.call0(try self.find("ame_store", &.{}, I32));
        self.cmds_off = try self.call0(try self.find("ame_cmds", &.{}, I32));
        if (self.slice(self.store_off, @sizeOf(abi.Store)) == null or self.slice(self.cmds_off, 1) == null) return error.WasmBadLayout;
        self.failed = false;
    }

    fn release(self: *Widget) void {
        if (self.rt != null) c.m3_FreeRuntime(self.rt);
        if (self.env != null) c.m3_FreeEnvironment(self.env);
        if (self.bytes.len > 0) self.alloc.free(self.bytes);
        self.rt = null;
        self.mod = null;
        self.env = null;
        self.bytes = &.{};
    }

    pub fn destroy(self: *Widget) void {
        self.release();
        self.alloc.destroy(self);
    }

    /// ホットリロード: state を退避 → 作り直し → サイズが同じなら state を戻す。
    pub fn reload(self: *Widget) void {
        var saved: [4096]u8 = undefined;
        var saved_len: usize = 0;
        if (!self.failed) {
            if (self.stateSlice()) |st| if (st.len <= saved.len) {
                @memcpy(saved[0..st.len], st);
                saved_len = st.len;
            };
        }
        self.release();
        self.instantiate() catch {
            std.log.err("wasm: {s} の再読込に失敗(前の版は破棄済み。修正して保存し直せば再試行します)", .{self.nameStr()});
            self.failed = true;
            return;
        };
        if (self.stateSlice()) |st| {
            if (st.len == saved_len) {
                @memcpy(st, saved[0..saved_len]);
                std.log.info("wasm: {s} を再読込(状態を引き継ぎ)", .{self.nameStr()});
            } else std.log.info("wasm: {s} を再読込(状態の形が変わったので初期化)", .{self.nameStr()});
        }
    }

    fn stateSlice(self: *Widget) ?[]u8 {
        const off = self.call0(self.f_state) catch return null;
        const size = self.call0(self.f_state_size) catch return null;
        return self.slice(off, size);
    }

    /// メモリの [off, off + len)。はみ出すなら null(off はウィジェットが決めた値なので、足し算があふれない形で比べる)
    fn slice(self: *Widget, off: u32, len: usize) ?[]u8 {
        var size: usize = 0;
        const p = c.m3_GetMemory(self.mod orelse return null, &size, 0) orelse return null;
        if (off > size or len > size - off) return null;
        return p[off..][0..len];
    }

    /// 関数を探し、引数と戻り値の型まで確かめる。型が違うものを呼ぶと、wasm3 がこちらの変数の外まで読み書きする
    fn find(self: *Widget, name: [*:0]const u8, args: []const c.M3ValueType, ret: c.M3ValueType) !c.IM3Function {
        var f: c.IM3Function = null;
        if (c.m3_FindFunction(&f, self.rt, name) != null) return error.WasmNoFunction;
        if (c.m3_GetArgCount(f) != args.len or c.m3_GetRetCount(f) != 1 or c.m3_GetRetType(f, 0) != ret) return error.WasmBadType;
        for (args, 0..) |t, i| if (c.m3_GetArgType(f, @intCast(i)) != t) return error.WasmBadType;
        return f;
    }

    /// 呼ぶ(実行できる量は、毎回いっぱいに戻す)
    fn call(self: *Widget, f: c.IM3Function, args: []const ?*const anyopaque) c.M3Result {
        _ = c.m3_SetResourceLimit(self.rt, c.c_m3Limit_GasUnits, GAS);
        return c.m3_Call(f, @intCast(args.len), if (args.len > 0) @ptrCast(@constCast(args.ptr)) else null);
    }

    fn call0(self: *Widget, f: c.IM3Function) !u32 {
        if (self.call(f, &.{}) != null) return error.Wasm;
        var ret: u32 = 0;
        const rets = [_]?*const anyopaque{&ret};
        if (c.m3_GetResults(f, 1, @ptrCast(@constCast(&rets))) != null) return error.Wasm;
        return ret;
    }

    /// ホストのデータをウィジェットのメモリへ直接書く(コピー1回、シリアライズ無し)
    pub fn writeStore(self: *Widget, s: *const abi.Store) void {
        if (self.failed) return;
        const dst = self.slice(self.store_off, @sizeOf(abi.Store)) orelse return;
        @memcpy(dst, std.mem.asBytes(s));
    }

    pub fn height(self: *Widget, w: f32) f32 {
        if (self.failed) return 40;
        var arg = w;
        const args = [_]?*const anyopaque{&arg};
        if (self.call(self.f_height, &args) != null) return 40;
        var out: f32 = 40;
        const rets = [_]?*const anyopaque{&out};
        _ = c.m3_GetResults(self.f_height, 1, @ptrCast(@constCast(&rets)));
        return if (std.math.isFinite(out)) std.math.clamp(out, 0, 4000) else 40;
    }

    pub const FrameResult = struct { cmds: []align(1) const abi.Cmd, animating: bool };

    pub fn frame(self: *Widget, dt: f32, w: f32, h: f32) FrameResult {
        if (self.failed) return .{ .cmds = &.{}, .animating = false };
        var a0 = dt;
        var a1 = w;
        var a2 = h;
        const args = [_]?*const anyopaque{ &a0, &a1, &a2 };
        if (self.call(self.f_frame, &args)) |err| {
            std.log.err("wasm: {s}.frame がトラップ: {s}(このウィジェットを停止)", .{ self.nameStr(), std.mem.sliceTo(err, 0) });
            self.failed = true;
            return .{ .cmds = &.{}, .animating = false };
        }
        var ret: u32 = 0;
        const rets = [_]?*const anyopaque{&ret};
        _ = c.m3_GetResults(self.f_frame, 1, @ptrCast(@constCast(&rets)));
        const n = ret >> 1;
        // ウィジェットのメモリ上のコマンド配列をそのまま参照する(ゼロコピー)
        const mem = self.slice(self.cmds_off, @as(usize, n) * @sizeOf(abi.Cmd)) orelse return .{ .cmds = &.{}, .animating = false };
        const ptr: [*]align(1) const abi.Cmd = @ptrCast(mem.ptr);
        return .{ .cmds = ptr[0..n], .animating = (ret & 1) != 0 };
    }

    /// ウィジェットが追加で持つ表(ame_ticker など、引数なしで u32 のアドレスを返す関数)を size バイト分だけ取る。
    /// 無い・メモリの外を指すときは null
    pub fn exportSlice(self: *Widget, name: [*:0]const u8, size: usize) ?[]u8 {
        if (self.failed) return null;
        const f = self.find(name, &.{}, c.c_m3Type_i32) catch return null;
        return self.slice(self.call0(f) catch return null, size);
    }

    /// コマンドが指す文字列を、ウィジェットのメモリから境界チェック付きで取り出す
    pub fn str(self: *Widget, ptr: u32, len: u32) []const u8 {
        return self.slice(ptr, len) orelse "";
    }

    pub fn pointer(self: *Widget, kind: abi.PointerKind, x: f32, y: f32) bool {
        if (self.failed) return false;
        var k: u32 = @intFromEnum(kind);
        var a1 = x;
        var a2 = y;
        const args = [_]?*const anyopaque{ &k, &a1, &a2 };
        if (self.call(self.f_pointer, &args) != null) return false;
        var ret: u32 = 0;
        const rets = [_]?*const anyopaque{&ret};
        _ = c.m3_GetResults(self.f_pointer, 1, @ptrCast(@constCast(&rets)));
        return ret != 0;
    }
};

/// import "ame.action"(i32, f32) -> void
fn hostAction(rt: c.IM3Runtime, _: c.IM3ImportContext, sp: [*c]u64, _: ?*anyopaque) callconv(.C) ?*const anyopaque {
    const w: *Widget = @ptrCast(@alignCast(c.m3_GetUserData(rt) orelse return null));
    const id: u32 = @truncate(sp[0]);
    const v: f32 = @bitCast(@as(u32, @truncate(sp[1])));
    if (std.math.isFinite(v)) w.host_action(w.host_ctx, @enumFromInt(id), v);
    return null;
}
