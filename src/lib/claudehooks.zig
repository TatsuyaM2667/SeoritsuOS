// Claude Code の設定(~/.claude/settings.json)の "hooks" に、キャラクターのフックを足す(jq が無い環境のため)。
// 今あるフックは残し、前の版で足したもの(コマンドに "ame-ctl character ai" を含むもの)は入れ替える
const std = @import("std");
const Value = std.json.Value;

const MARK = "ame-ctl character ai";

/// settings(空なら {})に hooks(出来事 → フックの組の配列)を足した JSON を返す。a はアリーナを勧める
pub fn merge(a: std.mem.Allocator, settings: []const u8, hooks: []const u8) ![]u8 {
    const src = if (std.mem.trim(u8, settings, " \t\r\n").len == 0) "{}" else settings;
    var root = try std.json.parseFromSliceLeaky(Value, a, src, .{});
    const add = try std.json.parseFromSliceLeaky(Value, a, hooks, .{});
    if (root != .object or add != .object) return error.NotObject;
    const gop = try root.object.getOrPut("hooks");
    if (!gop.found_existing or gop.value_ptr.* != .object) gop.value_ptr.* = .{ .object = std.json.ObjectMap.init(a) };
    const hs = &gop.value_ptr.object;
    // 前の版のものを外す
    for (hs.values()) |*ev| if (ev.* == .array) {
        var keep = std.json.Array.init(a);
        for (ev.array.items) |grp| if (!ours(grp)) try keep.append(grp);
        ev.array = keep;
    };
    var it = add.object.iterator();
    while (it.next()) |e| {
        const g = try hs.getOrPut(e.key_ptr.*);
        if (!g.found_existing or g.value_ptr.* != .array) g.value_ptr.* = .{ .array = std.json.Array.init(a) };
        if (e.value_ptr.* == .array) try g.value_ptr.array.appendSlice(e.value_ptr.array.items);
    }
    return std.json.stringifyAlloc(a, root, .{ .whitespace = .indent_2 });
}

/// フックの組 { "hooks": [{ "command": … }] } が、ame の足したものか
fn ours(grp: Value) bool {
    if (grp != .object) return false;
    const list = grp.object.get("hooks") orelse return false;
    if (list != .array) return false;
    for (list.array.items) |h| if (h == .object) if (h.object.get("command")) |c| if (c == .string and std.mem.indexOf(u8, c.string, MARK) != null) return true;
    return false;
}

test "フックを足す: 今あるものは残し、前の版の ame のものは入れ替える。ほかの設定はそのまま" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old =
        \\{"model":"x","hooks":{"Stop":[{"hooks":[{"type":"command","command":"mine"}]},{"hooks":[{"type":"command","command":"ame-ctl character ai done || true"}]}]}}
    ;
    const add =
        \\{"Stop":[{"hooks":[{"type":"command","command":"ame-ctl character ai done >/dev/null 2>&1 || true"}]}],"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"ame-ctl character ai tool"}]}]}
    ;
    const out = try merge(a, old, add);
    const v = try std.json.parseFromSliceLeaky(Value, a, out, .{});
    try std.testing.expectEqualStrings("x", v.object.get("model").?.string);
    const stop = v.object.get("hooks").?.object.get("Stop").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), stop.len);
    try std.testing.expectEqualStrings("mine", stop[0].object.get("hooks").?.array.items[0].object.get("command").?.string);
    try std.testing.expect(std.mem.indexOf(u8, stop[1].object.get("hooks").?.array.items[0].object.get("command").?.string, ">/dev/null") != null);
    try std.testing.expectEqual(@as(usize, 1), v.object.get("hooks").?.object.get("PreToolUse").?.array.items.len);
    // 2 回足しても増えない
    const again = try merge(a, out, add);
    const v2 = try std.json.parseFromSliceLeaky(Value, a, again, .{});
    try std.testing.expectEqual(@as(usize, 2), v2.object.get("hooks").?.object.get("Stop").?.array.items.len);
    // 空のファイル
    _ = try merge(a, "", add);
    try std.testing.expectError(error.NotObject, merge(a, "[]", add));
}
