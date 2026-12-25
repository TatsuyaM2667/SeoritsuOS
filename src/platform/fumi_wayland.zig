// ame-fumi の窓(Linux / FreeBSD の Wayland): xdg-shell の窓、shm への描画、キー・ポインタ・日本語入力・クリップボード。
//
// 何も起きない間は poll で眠り、描くのは変わったときだけ(wl_surface.frame に合わせる)。GPU は使わない。
const std = @import("std");
const canvas = @import("../fumi/canvas.zig");
const c = @cImport({
    @cInclude("wayland-client.h");
    @cInclude("xdg-shell-client-protocol.h");
    @cInclude("viewporter-client-protocol.h");
    @cInclude("fractional-scale-v1-client-protocol.h");
    @cInclude("cursor-shape-v1-client-protocol.h");
    @cInclude("text-input-unstable-v3-client-protocol.h");
    @cInclude("xkbcommon/xkbcommon.h");
});

extern "c" fn memfd_create(name: [*:0]const u8, flags: c_uint) c_int;

/// 添付するファイルを選んでもらう(選び終わるまで返らないので、別のスレッドで)
pub const pickFiles = @import("fumi_files.zig").pick;

pub const Key = enum { char, enter, back, del, left, right, up, down, home, end, pgup, pgdn, tab, esc };
pub const Event = union(enum) {
    /// Ctrl を押したままの字も .char で来る(小文字)
    key: struct { k: Key, ch: u21 = 0, ctrl: bool = false, shift: bool = false },
    text: []const u8,
    preedit: []const u8,
    motion: [2]f32,
    press: [2]f32,
    release,
    leave,
    scroll: f32,
    /// 窓を閉じたい
    close,
    /// ほかのスレッドから起こされた・頼んだ時刻が来た
    wake,
};
pub const Cursor = enum { arrow, hand, text };
pub const App = struct {
    event: *const fn (Event) void,
    draw: *const fn (*canvas.Canvas) void,
    /// 次に自分で起きたい時刻(ms、nowMs と同じ時計)。null = 無い
    next: *const fn () ?i64,
};

const Buf = struct { map: []align(std.mem.page_size) u8 = &.{}, wl: ?*c.struct_wl_buffer = null, busy: bool = false, w: u32 = 0, h: u32 = 0 };

var app: App = undefined;
var gpa: std.mem.Allocator = undefined;
var font: *canvas.Font = undefined;
var dpy: *c.struct_wl_display = undefined;
var compositor: ?*c.struct_wl_compositor = null;
var shm: ?*c.struct_wl_shm = null;
var seat: ?*c.struct_wl_seat = null;
var wm_base: ?*c.struct_xdg_wm_base = null;
var viewporter: ?*c.struct_wp_viewporter = null;
var frac_mgr: ?*c.struct_wp_fractional_scale_manager_v1 = null;
var shape_mgr: ?*c.struct_wp_cursor_shape_manager_v1 = null;
var ti_mgr: ?*c.struct_zwp_text_input_manager_v3 = null;
var ddm: ?*c.struct_wl_data_device_manager = null;

var surf: ?*c.struct_wl_surface = null;
var toplevel: ?*c.struct_xdg_toplevel = null;
var viewport: ?*c.struct_wp_viewport = null;
var bufs = [2]Buf{ .{}, .{} };
var win_w: u32 = 1080;
var win_h: u32 = 720;
/// 倍率 × 120
var scale120: u32 = 120;
var configured = false;
var dirty = true;
var frame_cb: ?*c.struct_wl_callback = null;
var running = true;
var wake_fd: [2]std.posix.fd_t = .{ -1, -1 };

pub fn nowMs() i64 {
    return @intCast(@divFloor(std.time.nanoTimestamp(), 1_000_000));
}
pub fn redraw() void {
    dirty = true;
}
pub fn quit() void {
    running = false;
}
/// どのスレッドから呼んでもよい
pub fn wake() void {
    _ = std.posix.write(wake_fd[1], "x") catch {};
}

pub fn run(alloc: std.mem.Allocator, title: [:0]const u8, f: *canvas.Font, a: App) !void {
    gpa = alloc;
    app = a;
    font = f;
    dpy = c.wl_display_connect(null) orelse return error.NoDisplay;
    defer c.wl_display_disconnect(dpy);
    const reg = c.wl_display_get_registry(dpy);
    _ = c.wl_registry_add_listener(reg, &reg_listener, null);
    _ = c.wl_display_roundtrip(dpy);
    if (compositor == null or shm == null or wm_base == null) return error.NoDisplay;
    xkb_ctx = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS);
    _ = c.xdg_wm_base_add_listener(wm_base, &wm_listener, null);
    if (seat) |s| {
        if (ddm) |m| {
            dev = c.wl_data_device_manager_get_data_device(m, s);
            _ = c.wl_data_device_add_listener(dev, &dev_listener, null);
        }
        if (ti_mgr) |m| {
            ti = c.zwp_text_input_manager_v3_get_text_input(m, s);
            _ = c.zwp_text_input_v3_add_listener(ti, &ti_listener, null);
        }
    }
    wake_fd = try std.posix.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });

    surf = c.wl_compositor_create_surface(compositor);
    if (viewporter) |v| {
        viewport = c.wp_viewporter_get_viewport(v, surf);
        if (frac_mgr) |m| {
            const fs = c.wp_fractional_scale_manager_v1_get_fractional_scale(m, surf);
            _ = c.wp_fractional_scale_v1_add_listener(fs, &frac_listener, null);
        }
    }
    const xs = c.xdg_wm_base_get_xdg_surface(wm_base, surf);
    _ = c.xdg_surface_add_listener(xs, &xs_listener, null);
    toplevel = c.xdg_surface_get_toplevel(xs);
    _ = c.xdg_toplevel_add_listener(toplevel, &top_listener, null);
    c.xdg_toplevel_set_title(toplevel, title.ptr);
    c.xdg_toplevel_set_app_id(toplevel, "ame-fumi");
    c.xdg_toplevel_set_min_size(toplevel, 480, 360);
    c.wl_surface_commit(surf);

    while (running) {
        while (c.wl_display_prepare_read(dpy) != 0) _ = c.wl_display_dispatch_pending(dpy);
        if (dirty and configured and frame_cb == null) paint();
        if (c.wl_display_flush(dpy) < 0 and std.posix.errno(-1) != .AGAIN) {
            c.wl_display_cancel_read(dpy);
            return error.NoDisplay;
        }
        // 描いている間に来たものは、次の回で読む
        var until: ?i64 = app.next();
        if (rep_at) |t| until = if (until) |u| @min(u, t) else t;
        const ms: i32 = if (until) |u| @intCast(std.math.clamp(u - nowMs(), 0, 3_600_000)) else -1;
        var fds = [2]std.posix.pollfd{ .{ .fd = c.wl_display_get_fd(dpy), .events = std.posix.POLL.IN, .revents = 0 }, .{ .fd = wake_fd[0], .events = std.posix.POLL.IN, .revents = 0 } };
        const n = std.posix.poll(&fds, ms) catch 0;
        if (fds[0].revents != 0) {
            if (c.wl_display_read_events(dpy) < 0) return error.NoDisplay;
        } else c.wl_display_cancel_read(dpy);
        if (c.wl_display_dispatch_pending(dpy) < 0) return error.NoDisplay;
        if (fds[1].revents != 0) {
            var b: [64]u8 = undefined;
            _ = std.posix.read(wake_fd[0], &b) catch {};
            app.event(.wake);
        }
        if (n == 0) if (app.next()) |t| if (nowMs() >= t) app.event(.wake);
        if (rep_at) |t| if (nowMs() >= t) {
            rep_at = nowMs() + rep_ms;
            press(rep_key);
        };
        updateIme();
    }
}

// ---------------- 描く ----------------

fn paint() void {
    const w = (win_w * scale120 + 60) / 120;
    const h = (win_h * scale120 + 60) / 120;
    const b = for (&bufs) |*x| {
        if (!x.busy) break x;
    } else return; // どちらも画面が使っている。返ってきたら描く
    if (b.w != w or b.h != h) {
        drop(b);
        make(b, w, h) catch return;
    }
    dirty = false;
    const px = @as([*]u32, @ptrCast(b.map.ptr))[0 .. @as(usize, w) * h];
    var cv = canvas.Canvas.init(px, w, h, @as(f32, @floatFromInt(scale120)) / 120, font);
    app.draw(&cv);
    font.trim();
    if (viewport) |v| c.wp_viewport_set_destination(v, @intCast(win_w), @intCast(win_h));
    b.busy = true;
    frame_cb = c.wl_surface_frame(surf);
    _ = c.wl_callback_add_listener(frame_cb, &frame_listener, null);
    c.wl_surface_attach(surf, b.wl, 0, 0);
    c.wl_surface_damage_buffer(surf, 0, 0, @intCast(w), @intCast(h));
    c.wl_surface_commit(surf);
}

fn make(b: *Buf, w: u32, h: u32) !void {
    const size = @as(usize, w) * h * 4;
    const fd = memfd_create("ame-fumi", 1);
    if (fd < 0) return error.NoMemory;
    defer std.posix.close(fd);
    try std.posix.ftruncate(fd, size);
    const map = try std.posix.mmap(null, size, std.posix.PROT.READ | std.posix.PROT.WRITE, .{ .TYPE = .SHARED }, fd, 0);
    const pool = c.wl_shm_create_pool(shm, fd, @intCast(size));
    defer c.wl_shm_pool_destroy(pool);
    b.* = .{ .map = map, .w = w, .h = h, .wl = c.wl_shm_pool_create_buffer(pool, 0, @intCast(w), @intCast(h), @intCast(w * 4), c.WL_SHM_FORMAT_XRGB8888) };
    _ = c.wl_buffer_add_listener(b.wl, &buf_listener, b);
}
fn drop(b: *Buf) void {
    if (b.wl) |x| c.wl_buffer_destroy(x);
    if (b.map.len > 0) std.posix.munmap(b.map);
    b.* = .{};
}

fn bufRelease(d: ?*anyopaque, _: ?*c.struct_wl_buffer) callconv(.C) void {
    @as(*Buf, @ptrCast(@alignCast(d.?))).busy = false;
}
const buf_listener = c.struct_wl_buffer_listener{ .release = bufRelease };
fn frameDone(_: ?*anyopaque, cb: ?*c.struct_wl_callback, _: u32) callconv(.C) void {
    c.wl_callback_destroy(cb);
    frame_cb = null;
}
const frame_listener = c.struct_wl_callback_listener{ .done = frameDone };

fn wmPing(_: ?*anyopaque, b: ?*c.struct_xdg_wm_base, serial: u32) callconv(.C) void {
    c.xdg_wm_base_pong(b, serial);
}
const wm_listener = c.struct_xdg_wm_base_listener{ .ping = wmPing };
fn xsConfigure(_: ?*anyopaque, xs: ?*c.struct_xdg_surface, serial: u32) callconv(.C) void {
    c.xdg_surface_ack_configure(xs, serial);
    configured = true;
    dirty = true;
}
const xs_listener = c.struct_xdg_surface_listener{ .configure = xsConfigure };
fn topConfigure(_: ?*anyopaque, _: ?*c.struct_xdg_toplevel, w: i32, h: i32, _: [*c]c.struct_wl_array) callconv(.C) void {
    if (w > 0) win_w = @intCast(std.math.clamp(w, 200, 16384));
    if (h > 0) win_h = @intCast(std.math.clamp(h, 200, 16384));
}
fn topClose(_: ?*anyopaque, _: ?*c.struct_xdg_toplevel) callconv(.C) void {
    app.event(.close);
}
fn topBounds(_: ?*anyopaque, _: ?*c.struct_xdg_toplevel, _: i32, _: i32) callconv(.C) void {}
fn topCaps(_: ?*anyopaque, _: ?*c.struct_xdg_toplevel, _: [*c]c.struct_wl_array) callconv(.C) void {}
const top_listener = c.struct_xdg_toplevel_listener{ .configure = topConfigure, .close = topClose, .configure_bounds = topBounds, .wm_capabilities = topCaps };
fn fracScale(_: ?*anyopaque, _: ?*c.struct_wp_fractional_scale_v1, s: u32) callconv(.C) void {
    scale120 = std.math.clamp(s, 60, 600);
    dirty = true;
}
const frac_listener = c.struct_wp_fractional_scale_v1_listener{ .preferred_scale = fracScale };

// ---------------- キーボード ----------------

var xkb_ctx: ?*c.struct_xkb_context = null;
var xkb_map: ?*c.struct_xkb_keymap = null;
var xkb_state: ?*c.struct_xkb_state = null;
var serial_last: u32 = 0;
var rep_rate: i32 = 25;
var rep_delay: i32 = 600;
var rep_ms: i64 = 40;
var rep_key: u32 = 0;
var rep_at: ?i64 = null;

fn kbKeymap(_: ?*anyopaque, _: ?*c.struct_wl_keyboard, fmt: u32, fd: i32, size: u32) callconv(.C) void {
    defer std.posix.close(fd);
    if (fmt != c.WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1) return;
    const map = std.posix.mmap(null, size, std.posix.PROT.READ, .{ .TYPE = .PRIVATE }, fd, 0) catch return;
    defer std.posix.munmap(map);
    const km = c.xkb_keymap_new_from_string(xkb_ctx, @ptrCast(map.ptr), c.XKB_KEYMAP_FORMAT_TEXT_V1, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return;
    if (xkb_state) |s| c.xkb_state_unref(s);
    if (xkb_map) |m| c.xkb_keymap_unref(m);
    xkb_map = km;
    xkb_state = c.xkb_state_new(km);
}
fn kbEnter(_: ?*anyopaque, _: ?*c.struct_wl_keyboard, serial: u32, _: ?*c.struct_wl_surface, _: [*c]c.struct_wl_array) callconv(.C) void {
    serial_last = serial;
}
fn kbLeave(_: ?*anyopaque, _: ?*c.struct_wl_keyboard, _: u32, _: ?*c.struct_wl_surface) callconv(.C) void {
    rep_at = null;
}
fn kbModifiers(_: ?*anyopaque, _: ?*c.struct_wl_keyboard, _: u32, dep: u32, lat: u32, lk: u32, group: u32) callconv(.C) void {
    if (xkb_state) |s| _ = c.xkb_state_update_mask(s, dep, lat, lk, 0, 0, group);
}
fn kbRepeat(_: ?*anyopaque, _: ?*c.struct_wl_keyboard, rate: i32, delay: i32) callconv(.C) void {
    rep_rate = rate;
    rep_delay = delay;
    if (rate > 0) rep_ms = @max(10, @divTrunc(1000, rate));
}
fn kbKey(_: ?*anyopaque, _: ?*c.struct_wl_keyboard, serial: u32, _: u32, key: u32, st: u32) callconv(.C) void {
    serial_last = serial;
    if (st != c.WL_KEYBOARD_KEY_STATE_PRESSED) {
        if (key == rep_key) rep_at = null;
        return;
    }
    if (rep_rate > 0 and xkb_map != null and c.xkb_keymap_key_repeats(xkb_map, key + 8) != 0) {
        rep_key = key;
        rep_at = nowMs() + rep_delay;
    }
    press(key);
}
const kb_listener = c.struct_wl_keyboard_listener{ .keymap = kbKeymap, .enter = kbEnter, .leave = kbLeave, .key = kbKey, .modifiers = kbModifiers, .repeat_info = kbRepeat };

fn press(key: u32) void {
    const s = xkb_state orelse return;
    const on = struct {
        fn on(st: *c.struct_xkb_state, name: [*:0]const u8) bool {
            return c.xkb_state_mod_name_is_active(st, name, c.XKB_STATE_MODS_EFFECTIVE) > 0;
        }
    }.on;
    const ctrl = on(s, c.XKB_MOD_NAME_CTRL);
    const shift = on(s, c.XKB_MOD_NAME_SHIFT);
    if (on(s, c.XKB_MOD_NAME_ALT) or on(s, c.XKB_MOD_NAME_LOGO)) return;
    const sym = c.xkb_state_key_get_one_sym(s, key + 8);
    const k: Key = switch (sym) {
        c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => .enter,
        c.XKB_KEY_BackSpace => .back,
        c.XKB_KEY_Delete => .del,
        c.XKB_KEY_Left => .left,
        c.XKB_KEY_Right => .right,
        c.XKB_KEY_Up => .up,
        c.XKB_KEY_Down => .down,
        c.XKB_KEY_Home => .home,
        c.XKB_KEY_End => .end,
        c.XKB_KEY_Page_Up => .pgup,
        c.XKB_KEY_Page_Down => .pgdn,
        c.XKB_KEY_Tab, c.XKB_KEY_ISO_Left_Tab => .tab,
        c.XKB_KEY_Escape => .esc,
        else => {
            const u = c.xkb_keysym_to_utf32(sym);
            if (u < 0x20 or u == 0x7f or u > 0x10ffff) return;
            return app.event(.{ .key = .{ .k = .char, .ch = if (ctrl and u < 0x80) std.ascii.toLower(@intCast(u)) else @intCast(u), .ctrl = ctrl, .shift = shift } });
        },
    };
    app.event(.{ .key = .{ .k = k, .ctrl = ctrl, .shift = shift } });
}

// ---------------- ポインタ ----------------

var pointer: ?*c.struct_wl_pointer = null;
var shaper: ?*c.struct_wp_cursor_shape_device_v1 = null;
var pt_serial: u32 = 0;
var pos: [2]f32 = .{ 0, 0 };
var cursor: Cursor = .arrow;

pub fn setCursor(k: Cursor) void {
    if (k == cursor) return;
    cursor = k;
    sendCursor();
}
fn sendCursor() void {
    if (shaper) |s| c.wp_cursor_shape_device_v1_set_shape(s, pt_serial, switch (cursor) {
        .arrow => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_DEFAULT,
        .hand => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_POINTER,
        .text => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_TEXT,
    });
}
fn ptEnter(_: ?*anyopaque, _: ?*c.struct_wl_pointer, serial: u32, _: ?*c.struct_wl_surface, x: c.wl_fixed_t, y: c.wl_fixed_t) callconv(.C) void {
    pt_serial = serial;
    sendCursor();
    ptMotion(null, null, 0, x, y);
}
fn ptLeave(_: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, _: ?*c.struct_wl_surface) callconv(.C) void {
    app.event(.leave);
}
fn ptMotion(_: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, x: c.wl_fixed_t, y: c.wl_fixed_t) callconv(.C) void {
    pos = .{ @floatCast(c.wl_fixed_to_double(x)), @floatCast(c.wl_fixed_to_double(y)) };
    app.event(.{ .motion = pos });
}
fn ptButton(_: ?*anyopaque, _: ?*c.struct_wl_pointer, serial: u32, _: u32, button: u32, st: u32) callconv(.C) void {
    serial_last = serial;
    if (button != 0x110) return; // 左
    app.event(if (st == c.WL_POINTER_BUTTON_STATE_PRESSED) .{ .press = pos } else .release);
}
fn ptAxis(_: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, axis: u32, v: c.wl_fixed_t) callconv(.C) void {
    if (axis == c.WL_POINTER_AXIS_VERTICAL_SCROLL) app.event(.{ .scroll = @floatCast(c.wl_fixed_to_double(v)) });
}
fn ptFrame(_: ?*anyopaque, _: ?*c.struct_wl_pointer) callconv(.C) void {}
fn ptSource(_: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32) callconv(.C) void {}
fn ptStop(_: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, _: u32) callconv(.C) void {}
fn ptDiscrete(_: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, _: i32) callconv(.C) void {}
const pt_listener = c.struct_wl_pointer_listener{ .enter = ptEnter, .leave = ptLeave, .motion = ptMotion, .button = ptButton, .axis = ptAxis, .frame = ptFrame, .axis_source = ptSource, .axis_stop = ptStop, .axis_discrete = ptDiscrete };

fn seatCaps(_: ?*anyopaque, s: ?*c.struct_wl_seat, caps: u32) callconv(.C) void {
    if (caps & c.WL_SEAT_CAPABILITY_KEYBOARD != 0 and keyboard == null) {
        keyboard = c.wl_seat_get_keyboard(s);
        _ = c.wl_keyboard_add_listener(keyboard, &kb_listener, null);
    } else if (caps & c.WL_SEAT_CAPABILITY_KEYBOARD == 0) if (keyboard) |k| {
        c.wl_keyboard_release(k);
        keyboard = null;
        rep_at = null;
    };
    if (caps & c.WL_SEAT_CAPABILITY_POINTER != 0 and pointer == null) {
        pointer = c.wl_seat_get_pointer(s);
        _ = c.wl_pointer_add_listener(pointer, &pt_listener, null);
        if (shape_mgr) |m| shaper = c.wp_cursor_shape_manager_v1_get_pointer(m, pointer);
    } else if (caps & c.WL_SEAT_CAPABILITY_POINTER == 0) if (pointer) |p| {
        if (shaper) |x| c.wp_cursor_shape_device_v1_destroy(x);
        shaper = null;
        c.wl_pointer_release(p);
        pointer = null;
    };
}
var keyboard: ?*c.struct_wl_keyboard = null;
fn seatName(_: ?*anyopaque, _: ?*c.struct_wl_seat, _: [*c]const u8) callconv(.C) void {}
const seat_listener = c.struct_wl_seat_listener{ .capabilities = seatCaps, .name = seatName };

// ---------------- 日本語入力(text-input-v3) ----------------

var ti: ?*c.struct_zwp_text_input_v3 = null;
var ti_here = false;
var ti_on = false;
var caret: ?[4]i32 = null; // 文字を入れる欄のカーソル(null = 入れる欄が無い)
var caret_sent: ?[4]i32 = null;
var ti_commit: [4096]u8 = undefined;
var ti_commit_n: usize = 0;
var ti_pre: [512]u8 = undefined;
var ti_pre_n: usize = 0;

/// 描くたびに伝える
pub fn setCaret(r: ?canvas.Rect) void {
    caret = if (r) |x| .{ @intFromFloat(x.x), @intFromFloat(x.y), @intFromFloat(@max(1, x.w)), @intFromFloat(x.h) } else null;
}
fn updateIme() void {
    const t = ti orelse return;
    const want = ti_here and caret != null;
    if (want == ti_on and (!want or std.meta.eql(caret, caret_sent))) return;
    if (want) {
        if (!ti_on) {
            c.zwp_text_input_v3_enable(t);
            c.zwp_text_input_v3_set_content_type(t, c.ZWP_TEXT_INPUT_V3_CONTENT_HINT_NONE, c.ZWP_TEXT_INPUT_V3_CONTENT_PURPOSE_NORMAL);
        }
        const r = caret.?;
        c.zwp_text_input_v3_set_cursor_rectangle(t, r[0], r[1], r[2], r[3]);
        caret_sent = caret;
    } else {
        c.zwp_text_input_v3_disable(t);
        app.event(.{ .preedit = "" });
    }
    ti_on = want;
    c.zwp_text_input_v3_commit(t);
}
fn tiEnter(_: ?*anyopaque, _: ?*c.struct_zwp_text_input_v3, _: ?*c.struct_wl_surface) callconv(.C) void {
    ti_here = true;
    ti_on = false;
}
fn tiLeave(_: ?*anyopaque, _: ?*c.struct_zwp_text_input_v3, _: ?*c.struct_wl_surface) callconv(.C) void {
    ti_here = false;
}
fn take(dst: []u8, n0: usize, text: [*c]const u8) usize {
    const s: []const u8 = if (text != null) std.mem.span(text) else "";
    var n = @min(s.len, dst.len - n0);
    while (n > 0 and n < s.len and s[n] & 0xC0 == 0x80) n -= 1;
    @memcpy(dst[n0..][0..n], s[0..n]);
    return n0 + n;
}
fn tiPreedit(_: ?*anyopaque, _: ?*c.struct_zwp_text_input_v3, text: [*c]const u8, _: i32, _: i32) callconv(.C) void {
    ti_pre_n = take(&ti_pre, 0, text);
}
fn tiCommit(_: ?*anyopaque, _: ?*c.struct_zwp_text_input_v3, text: [*c]const u8) callconv(.C) void {
    ti_commit_n = take(&ti_commit, ti_commit_n, text);
}
fn tiDelete(_: ?*anyopaque, _: ?*c.struct_zwp_text_input_v3, _: u32, _: u32) callconv(.C) void {}
fn tiDone(_: ?*anyopaque, _: ?*c.struct_zwp_text_input_v3, _: u32) callconv(.C) void {
    if (ti_commit_n > 0) app.event(.{ .text = ti_commit[0..ti_commit_n] });
    app.event(.{ .preedit = ti_pre[0..ti_pre_n] });
    ti_commit_n = 0;
    ti_pre_n = 0;
}
const ti_listener = c.struct_zwp_text_input_v3_listener{ .enter = tiEnter, .leave = tiLeave, .preedit_string = tiPreedit, .commit_string = tiCommit, .delete_surrounding_text = tiDelete, .done = tiDone };

// ---------------- クリップボード ----------------

const MIMES = [_][:0]const u8{ "text/plain;charset=utf-8", "UTF8_STRING", "text/plain" };
const Offer = struct { o: *c.struct_wl_data_offer, mime: ?usize = null };
var dev: ?*c.struct_wl_data_device = null;
var pending: ?Offer = null;
var selection: ?Offer = null;
var source: ?*c.struct_wl_data_source = null;
var own: []u8 = &.{};

pub fn copy(s: []const u8) void {
    const m = ddm orelse return;
    const d = dev orelse return;
    const new = gpa.dupe(u8, s) catch return;
    if (source) |x| c.wl_data_source_destroy(x);
    gpa.free(own);
    own = new;
    source = c.wl_data_device_manager_create_data_source(m);
    _ = c.wl_data_source_add_listener(source, &src_listener, null);
    for (MIMES) |t| c.wl_data_source_offer(source, t.ptr);
    c.wl_data_device_set_selection(d, source, serial_last);
}

/// 貼り付ける文字。返り値は gpa のもの
pub fn paste() ?[]u8 {
    if (source != null) return gpa.dupe(u8, own) catch null;
    const s = selection orelse return null;
    const p = std.posix.pipe2(.{ .CLOEXEC = true }) catch return null;
    defer std.posix.close(p[0]);
    c.wl_data_offer_receive(s.o, MIMES[
        s.mime orelse {
            std.posix.close(p[1]);
            return null;
        }
    ].ptr, p[1]);
    std.posix.close(p[1]);
    _ = c.wl_display_flush(dpy);
    var out = std.ArrayList(u8).init(gpa);
    // 渡す側が止まっていても、画面が固まり続けないように
    const limit = nowMs() + 1500;
    var b: [16384]u8 = undefined;
    while (out.items.len < 4 << 20) {
        var fds = [1]std.posix.pollfd{.{ .fd = p[0], .events = std.posix.POLL.IN, .revents = 0 }};
        const left = limit - nowMs();
        if (left <= 0 or (std.posix.poll(&fds, @intCast(left)) catch 0) == 0) break;
        const n = std.posix.read(p[0], &b) catch break;
        if (n == 0) break;
        out.appendSlice(b[0..n]) catch break;
    }
    if (!std.unicode.utf8ValidateSlice(out.items)) {
        out.deinit();
        return null;
    }
    return out.toOwnedSlice() catch null;
}

fn offerMime(_: ?*anyopaque, o: ?*c.struct_wl_data_offer, mime: [*c]const u8) callconv(.C) void {
    const p = &(pending orelse return);
    if (p.o != o) return;
    for (MIMES, 0..) |t, i| if (std.mem.eql(u8, t, std.mem.span(mime)) and (p.mime == null or i < p.mime.?)) {
        p.mime = i;
    };
}
fn offerActions(_: ?*anyopaque, _: ?*c.struct_wl_data_offer, _: u32) callconv(.C) void {}
const offer_listener = c.struct_wl_data_offer_listener{ .offer = offerMime, .source_actions = offerActions, .action = offerActions };
fn devOffer(_: ?*anyopaque, _: ?*c.struct_wl_data_device, o: ?*c.struct_wl_data_offer) callconv(.C) void {
    if (pending) |p| c.wl_data_offer_destroy(p.o);
    pending = .{ .o = o orelse return };
    _ = c.wl_data_offer_add_listener(o, &offer_listener, null);
}
fn devSelection(_: ?*anyopaque, _: ?*c.struct_wl_data_device, o: ?*c.struct_wl_data_offer) callconv(.C) void {
    if (selection) |s| c.wl_data_offer_destroy(s.o);
    selection = null;
    if (o != null) if (pending) |p| if (p.o == o) {
        selection = p;
        pending = null;
    };
}
// 窓の外から引きずってくるものは受け取らない
fn devEnter(_: ?*anyopaque, _: ?*c.struct_wl_data_device, _: u32, _: ?*c.struct_wl_surface, _: c.wl_fixed_t, _: c.wl_fixed_t, _: ?*c.struct_wl_data_offer) callconv(.C) void {}
fn devLeave(_: ?*anyopaque, _: ?*c.struct_wl_data_device) callconv(.C) void {}
fn devMotion(_: ?*anyopaque, _: ?*c.struct_wl_data_device, _: u32, _: c.wl_fixed_t, _: c.wl_fixed_t) callconv(.C) void {}
const dev_listener = c.struct_wl_data_device_listener{ .data_offer = devOffer, .enter = devEnter, .leave = devLeave, .motion = devMotion, .drop = devLeave, .selection = devSelection };

fn srcTarget(_: ?*anyopaque, _: ?*c.struct_wl_data_source, _: [*c]const u8) callconv(.C) void {}
fn srcSend(_: ?*anyopaque, _: ?*c.struct_wl_data_source, _: [*c]const u8, fd: i32) callconv(.C) void {
    defer std.posix.close(fd);
    const limit = nowMs() + 1500;
    var r: []const u8 = own;
    while (r.len > 0) {
        var fds = [1]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.OUT, .revents = 0 }};
        const left = limit - nowMs();
        if (left <= 0 or (std.posix.poll(&fds, @intCast(left)) catch 0) == 0) return;
        // PIPE_BUF までなら、書けると言われたときは止まらない
        r = r[std.posix.write(fd, r[0..@min(r.len, 4096)]) catch return ..];
    }
}
fn srcCancelled(_: ?*anyopaque, s: ?*c.struct_wl_data_source) callconv(.C) void {
    c.wl_data_source_destroy(s);
    if (source == s) source = null;
}
fn srcNone(_: ?*anyopaque, _: ?*c.struct_wl_data_source) callconv(.C) void {}
fn srcAction(_: ?*anyopaque, _: ?*c.struct_wl_data_source, _: u32) callconv(.C) void {}
const src_listener = c.struct_wl_data_source_listener{ .target = srcTarget, .send = srcSend, .cancelled = srcCancelled, .dnd_drop_performed = srcNone, .dnd_finished = srcNone, .action = srcAction };

// ---------------- つなぐ ----------------

fn onGlobal(_: ?*anyopaque, reg: ?*c.struct_wl_registry, id: u32, iface: [*c]const u8, ver: u32) callconv(.C) void {
    const s = std.mem.span(iface);
    inline for (.{
        .{ "wl_compositor", &compositor, &c.wl_compositor_interface, 4 },
        .{ "wl_shm", &shm, &c.wl_shm_interface, 1 },
        .{ "xdg_wm_base", &wm_base, &c.xdg_wm_base_interface, 5 },
        .{ "wp_viewporter", &viewporter, &c.wp_viewporter_interface, 1 },
        .{ "wp_fractional_scale_manager_v1", &frac_mgr, &c.wp_fractional_scale_manager_v1_interface, 1 },
        .{ "wp_cursor_shape_manager_v1", &shape_mgr, &c.wp_cursor_shape_manager_v1_interface, 1 },
        .{ "zwp_text_input_manager_v3", &ti_mgr, &c.zwp_text_input_manager_v3_interface, 1 },
        .{ "wl_data_device_manager", &ddm, &c.wl_data_device_manager_interface, 3 },
    }) |g| if (std.mem.eql(u8, s, g[0]) and g[1].* == null) {
        g[1].* = @ptrCast(c.wl_registry_bind(reg, id, g[2], @min(ver, g[3])));
    };
    if (std.mem.eql(u8, s, "wl_seat") and seat == null) {
        seat = @ptrCast(c.wl_registry_bind(reg, id, &c.wl_seat_interface, @min(ver, 5)));
        _ = c.wl_seat_add_listener(seat, &seat_listener, null);
    }
}
fn onRemove(_: ?*anyopaque, _: ?*c.struct_wl_registry, _: u32) callconv(.C) void {}
const reg_listener = c.struct_wl_registry_listener{ .global = onGlobal, .global_remove = onRemove };
