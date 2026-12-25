// メールに付けるファイルを選んでもらう(xdg-desktop-portal の FileChooser.OpenFile)。ame-fumi が別のスレッドで呼ぶ。
// 画面そのものはポータルのバックエンド(xdg-desktop-portal-gtk など)が出す。流れは desktop/portal.zig と同じ。
const std = @import("std");
const lib = @import("ame_lib");
const sysbus = @import("../cmd/sysbus.zig");
const c = sysbus.c;

const A = std.mem.Allocator;

/// 選び終わるまで待つ。取り消したら空。画面を出せなければ error
pub fn pick(a: A) ![]const []const u8 {
    var bus = sysbus.Bus.session() orelse return error.NoPortal;
    defer bus.close();
    // 返事の届く所は、自分のバス名と token で決まる(呼ぶ前に待ち受ける)
    const me = try a.dupe(u8, std.mem.sliceTo(c.dbus_bus_get_unique_name(bus.conn) orelse return error.NoPortal, 0));
    std.mem.replaceScalar(u8, me, '.', '_');
    const path = try std.fmt.allocPrint(a, "/org/freedesktop/portal/desktop/request/{s}/ame_fumi", .{me[1..]});
    c.dbus_bus_add_match(bus.conn, try std.fmt.allocPrintZ(a, "type='signal',interface='org.freedesktop.portal.Request',member='Response',path='{s}'", .{path}), null);

    const m = c.dbus_message_new_method_call("org.freedesktop.portal.Desktop", "/org/freedesktop/portal/desktop", "org.freedesktop.portal.FileChooser", "OpenFile") orelse return error.OutOfMemory;
    defer c.dbus_message_unref(m);
    var it: c.DBusMessageIter = undefined;
    c.dbus_message_iter_init_append(m, &it);
    text(&it, "");
    text(&it, "添付するファイル");
    var o: c.DBusMessageIter = undefined;
    _ = c.dbus_message_iter_open_container(&it, c.DBUS_TYPE_ARRAY, "{sv}", &o);
    for ([_]?[*:0]const u8{ "ame_fumi", null }) |token| {
        var e: c.DBusMessageIter = undefined;
        var v: c.DBusMessageIter = undefined;
        _ = c.dbus_message_iter_open_container(&o, c.DBUS_TYPE_DICT_ENTRY, null, &e);
        text(&e, if (token != null) "handle_token" else "multiple");
        _ = c.dbus_message_iter_open_container(&e, c.DBUS_TYPE_VARIANT, if (token != null) "s" else "b", &v);
        if (token) |t| text(&v, t) else {
            var yes: c.dbus_bool_t = 1;
            _ = c.dbus_message_iter_append_basic(&v, c.DBUS_TYPE_BOOLEAN, &yes);
        }
        _ = c.dbus_message_iter_close_container(&e, &v);
        _ = c.dbus_message_iter_close_container(&o, &e);
    }
    _ = c.dbus_message_iter_close_container(&it, &o);
    var serial: u32 = 0;
    if (c.dbus_connection_send(bus.conn, m, &serial) == 0) return error.NoPortal;

    while (c.dbus_connection_read_write(bus.conn, -1) != 0) {
        while (c.dbus_connection_pop_message(bus.conn)) |r| {
            defer c.dbus_message_unref(r);
            if (c.dbus_message_get_type(r) == c.DBUS_MESSAGE_TYPE_ERROR and c.dbus_message_get_reply_serial(r) == serial) return error.NoPortal;
            if (c.dbus_message_is_signal(r, "org.freedesktop.portal.Request", "Response") == 0) continue;
            if (!std.mem.eql(u8, std.mem.sliceTo(c.dbus_message_get_path(r) orelse continue, 0), path)) continue;
            return chosen(a, r);
        }
    }
    return error.NoPortal;
}

/// 返事(u, a{sv})の "uris"
fn chosen(a: A, r: *c.DBusMessage) ![]const []const u8 {
    var out = std.ArrayList([]const u8).init(a);
    var it: c.DBusMessageIter = undefined;
    if (c.dbus_message_iter_init(r, &it) == 0 or c.dbus_message_iter_next(&it) == 0 or kind(&it) != c.DBUS_TYPE_ARRAY) return &.{};
    var d: c.DBusMessageIter = undefined;
    c.dbus_message_iter_recurse(&it, &d);
    while (kind(&d) == c.DBUS_TYPE_DICT_ENTRY) : (_ = c.dbus_message_iter_next(&d)) {
        var e: c.DBusMessageIter = undefined;
        c.dbus_message_iter_recurse(&d, &e);
        if (!std.mem.eql(u8, str(&e) orelse continue, "uris") or c.dbus_message_iter_next(&e) == 0 or kind(&e) != c.DBUS_TYPE_VARIANT) continue;
        var v: c.DBusMessageIter = undefined;
        c.dbus_message_iter_recurse(&e, &v);
        if (kind(&v) != c.DBUS_TYPE_ARRAY) continue;
        var l: c.DBusMessageIter = undefined;
        c.dbus_message_iter_recurse(&v, &l);
        while (str(&l)) |u| : (_ = c.dbus_message_iter_next(&l)) {
            var b: [4096]u8 = undefined;
            if (lib.paths.uriToPath(u, &b)) |p| try out.append(try a.dupe(u8, p));
        }
    }
    return out.items;
}

fn kind(it: *c.DBusMessageIter) c_int {
    return c.dbus_message_iter_get_arg_type(it);
}
fn str(it: *c.DBusMessageIter) ?[]const u8 {
    if (kind(it) != c.DBUS_TYPE_STRING) return null;
    var p: [*c]const u8 = null;
    c.dbus_message_iter_get_basic(it, @ptrCast(&p));
    return std.mem.sliceTo(p orelse return null, 0);
}
fn text(it: *c.DBusMessageIter, s: [*:0]const u8) void {
    var p: [*c]const u8 = s;
    _ = c.dbus_message_iter_append_basic(it, c.DBUS_TYPE_STRING, @ptrCast(&p));
}
