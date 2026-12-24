// 鍵束(org.freedesktop.secrets。ame-keyring や gnome-keyring)へ、秘密をしまう・取り出す・消す。
// 受け渡しは "plain"(同じ利用者のセッションの D-Bus の中だけ)。
const std = @import("std");
const sysbus = @import("sysbus.zig");
const c = sysbus.c;
const Iter = c.DBusMessageIter;

const DEST = "org.freedesktop.secrets";
const ROOT = "/org/freedesktop/secrets";

pub const Attr = struct { []const u8, []const u8 };
pub const Item = struct { path: [:0]const u8, attrs: []Attr, secret: []const u8 };

pub const Keyring = struct {
    a: std.mem.Allocator,
    bus: sysbus.Bus,
    session: [:0]const u8,

    pub fn open(a: std.mem.Allocator) !Keyring {
        var self = Keyring{ .a = a, .bus = sysbus.Bus.session() orelse return error.NoSessionBus, .session = "" };
        const m = call(ROOT, "org.freedesktop.Secret.Service", "OpenSession") orelse return error.OutOfMemory;
        var w: Iter = undefined;
        c.dbus_message_iter_init_append(m, &w);
        self.str(&w, "plain");
        self.variantStr(&w, "");
        const r = self.bus.send(m) orelse return error.NoKeyring;
        defer c.dbus_message_unref(r);
        var it: Iter = undefined;
        if (c.dbus_message_iter_init(r, &it) == 0 or c.dbus_message_iter_next(&it) == 0) return error.NoKeyring;
        self.session = try a.dupeZ(u8, get(&it) orelse return error.NoKeyring);
        return self;
    }

    pub fn close(self: *Keyring) void {
        self.bus.close();
    }

    /// 属性がすべて合うもの
    pub fn search(self: *Keyring, attrs: []const Attr) ![]Item {
        const m = call(ROOT, "org.freedesktop.Secret.Service", "SearchItems") orelse return error.OutOfMemory;
        var w: Iter = undefined;
        c.dbus_message_iter_init_append(m, &w);
        self.dict(&w, attrs);
        const r = self.bus.send(m) orelse return error.Keyring;
        defer c.dbus_message_unref(r);
        var out = std.ArrayList(Item).init(self.a);
        var it: Iter = undefined;
        if (c.dbus_message_iter_init(r, &it) == 0) return out.items;
        var arr: Iter = undefined;
        c.dbus_message_iter_recurse(&it, &arr);
        while (get(&arr)) |p| : (_ = c.dbus_message_iter_next(&arr)) {
            const path = try self.a.dupeZ(u8, p);
            try out.append(.{ .path = path, .attrs = try self.attributes(path), .secret = try self.secret(path) });
        }
        return out.items;
    }

    fn attributes(self: *Keyring, path: [:0]const u8) ![]Attr {
        const m = call(path, "org.freedesktop.DBus.Properties", "Get") orelse return error.OutOfMemory;
        var w: Iter = undefined;
        c.dbus_message_iter_init_append(m, &w);
        self.str(&w, "org.freedesktop.Secret.Item");
        self.str(&w, "Attributes");
        const r = self.bus.send(m) orelse return error.Keyring;
        defer c.dbus_message_unref(r);
        var out = std.ArrayList(Attr).init(self.a);
        var it: Iter = undefined;
        var v: Iter = undefined;
        var arr: Iter = undefined;
        if (c.dbus_message_iter_init(r, &it) == 0 or c.dbus_message_iter_get_arg_type(&it) != c.DBUS_TYPE_VARIANT) return out.items;
        c.dbus_message_iter_recurse(&it, &v);
        if (c.dbus_message_iter_get_arg_type(&v) != c.DBUS_TYPE_ARRAY) return out.items;
        c.dbus_message_iter_recurse(&v, &arr);
        while (c.dbus_message_iter_get_arg_type(&arr) == c.DBUS_TYPE_DICT_ENTRY) : (_ = c.dbus_message_iter_next(&arr)) {
            var e: Iter = undefined;
            c.dbus_message_iter_recurse(&arr, &e);
            const k = try self.a.dupe(u8, get(&e) orelse continue);
            _ = c.dbus_message_iter_next(&e);
            try out.append(.{ k, try self.a.dupe(u8, get(&e) orelse continue) });
        }
        return out.items;
    }

    fn secret(self: *Keyring, path: [:0]const u8) ![]const u8 {
        const m = call(path, "org.freedesktop.Secret.Item", "GetSecret") orelse return error.OutOfMemory;
        var w: Iter = undefined;
        c.dbus_message_iter_init_append(m, &w);
        self.objPath(&w, self.session);
        const r = self.bus.send(m) orelse return error.Keyring;
        defer c.dbus_message_unref(r);
        var it: Iter = undefined;
        var s: Iter = undefined;
        if (c.dbus_message_iter_init(r, &it) == 0 or c.dbus_message_iter_get_arg_type(&it) != c.DBUS_TYPE_STRUCT) return error.Keyring;
        c.dbus_message_iter_recurse(&it, &s);
        _ = c.dbus_message_iter_next(&s); // セッション
        _ = c.dbus_message_iter_next(&s); // 受け渡しの設定(plain では空)
        if (c.dbus_message_iter_get_arg_type(&s) != c.DBUS_TYPE_ARRAY) return error.Keyring;
        var b: Iter = undefined;
        c.dbus_message_iter_recurse(&s, &b);
        var p: [*c]const u8 = null;
        var n: c_int = 0;
        if (c.dbus_message_iter_get_arg_type(&b) != c.DBUS_TYPE_BYTE) return "";
        c.dbus_message_iter_get_fixed_array(&b, @ptrCast(&p), &n);
        return self.a.dupe(u8, p[0..@intCast(n)]);
    }

    /// 同じ属性のものがあれば置き換える
    pub fn put(self: *Keyring, label: []const u8, attrs: []const Attr, value: []const u8) !void {
        const m = call(ROOT ++ "/aliases/default", "org.freedesktop.Secret.Collection", "CreateItem") orelse return error.OutOfMemory;
        var w: Iter = undefined;
        c.dbus_message_iter_init_append(m, &w);
        var arr: Iter = undefined;
        var e: Iter = undefined;
        var v: Iter = undefined;
        _ = c.dbus_message_iter_open_container(&w, c.DBUS_TYPE_ARRAY, "{sv}", &arr);
        _ = c.dbus_message_iter_open_container(&arr, c.DBUS_TYPE_DICT_ENTRY, null, &e);
        self.str(&e, "org.freedesktop.Secret.Item.Label");
        self.variantStr(&e, label);
        _ = c.dbus_message_iter_close_container(&arr, &e);
        _ = c.dbus_message_iter_open_container(&arr, c.DBUS_TYPE_DICT_ENTRY, null, &e);
        self.str(&e, "org.freedesktop.Secret.Item.Attributes");
        _ = c.dbus_message_iter_open_container(&e, c.DBUS_TYPE_VARIANT, "a{ss}", &v);
        self.dict(&v, attrs);
        _ = c.dbus_message_iter_close_container(&e, &v);
        _ = c.dbus_message_iter_close_container(&arr, &e);
        _ = c.dbus_message_iter_close_container(&w, &arr);
        var s: Iter = undefined;
        _ = c.dbus_message_iter_open_container(&w, c.DBUS_TYPE_STRUCT, null, &s);
        self.objPath(&s, self.session);
        bytes(&s, "");
        bytes(&s, value);
        self.str(&s, "text/plain");
        _ = c.dbus_message_iter_close_container(&w, &s);
        var yes: c.dbus_bool_t = 1;
        _ = c.dbus_message_iter_append_basic(&w, c.DBUS_TYPE_BOOLEAN, &yes);
        const r = self.bus.send(m) orelse return error.Keyring;
        defer c.dbus_message_unref(r);
        // 2 つ目の返事が "/" でなければ、画面での確認(解錠)が要る。ame-keyring では起きない
        var it: Iter = undefined;
        if (c.dbus_message_iter_init(r, &it) == 0) return error.Keyring;
        if (std.mem.eql(u8, get(&it) orelse "/", "/")) return error.KeyringLocked;
    }

    pub fn delete(self: *Keyring, path: [:0]const u8) !void {
        const r = self.bus.send(call(path, "org.freedesktop.Secret.Item", "Delete") orelse return error.OutOfMemory) orelse return error.Keyring;
        c.dbus_message_unref(r);
    }

    fn str(self: *Keyring, w: *Iter, s: []const u8) void {
        const z = self.a.dupeZ(u8, s) catch return;
        var p: [*c]const u8 = z.ptr;
        _ = c.dbus_message_iter_append_basic(w, c.DBUS_TYPE_STRING, @ptrCast(&p));
    }
    fn objPath(_: *Keyring, w: *Iter, s: [:0]const u8) void {
        var p: [*c]const u8 = s.ptr;
        _ = c.dbus_message_iter_append_basic(w, c.DBUS_TYPE_OBJECT_PATH, @ptrCast(&p));
    }
    fn variantStr(self: *Keyring, w: *Iter, s: []const u8) void {
        var v: Iter = undefined;
        _ = c.dbus_message_iter_open_container(w, c.DBUS_TYPE_VARIANT, "s", &v);
        self.str(&v, s);
        _ = c.dbus_message_iter_close_container(w, &v);
    }
    fn dict(self: *Keyring, w: *Iter, attrs: []const Attr) void {
        var arr: Iter = undefined;
        _ = c.dbus_message_iter_open_container(w, c.DBUS_TYPE_ARRAY, "{ss}", &arr);
        for (attrs) |at| {
            var e: Iter = undefined;
            _ = c.dbus_message_iter_open_container(&arr, c.DBUS_TYPE_DICT_ENTRY, null, &e);
            self.str(&e, at[0]);
            self.str(&e, at[1]);
            _ = c.dbus_message_iter_close_container(&arr, &e);
        }
        _ = c.dbus_message_iter_close_container(w, &arr);
    }
};

fn call(path: [*:0]const u8, iface: [*:0]const u8, method: [*:0]const u8) ?*c.DBusMessage {
    return c.dbus_message_new_method_call(DEST, path, iface, method);
}

fn bytes(w: *Iter, s: []const u8) void {
    var arr: Iter = undefined;
    _ = c.dbus_message_iter_open_container(w, c.DBUS_TYPE_ARRAY, "y", &arr);
    var p: [*c]const u8 = s.ptr;
    if (s.len > 0) _ = c.dbus_message_iter_append_fixed_array(&arr, c.DBUS_TYPE_BYTE, @ptrCast(&p), @intCast(s.len));
    _ = c.dbus_message_iter_close_container(w, &arr);
}

/// 文字列かオブジェクトの道(メッセージを手放すまで有効)
fn get(it: *Iter) ?[]const u8 {
    const t = c.dbus_message_iter_get_arg_type(it);
    if (t != c.DBUS_TYPE_STRING and t != c.DBUS_TYPE_OBJECT_PATH) return null;
    var p: [*c]const u8 = null;
    c.dbus_message_iter_get_basic(it, @ptrCast(&p));
    return std.mem.sliceTo(p orelse return null, 0);
}
