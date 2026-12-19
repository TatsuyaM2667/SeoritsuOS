// PLATEAU の建物のある都市の一覧(都市の番号・県・名前・中心の緯度経度)を作る。
// データカタログ(https://api.plateau.reearth.io/datacatalog/plateau-datasets)を落としたものを読み、
// 都市ごとに建物の 3D Tiles の tileset.json を 1 つ取って、根の範囲(region、ラジアン)の真ん中を中心にする。
//   zig run tools/platcities.zig -- catalog.json src/desktop/plateau_cities.tsv
// 出力は 1 行 1 都市: 番号<TAB>県<TAB>都市<TAB>緯度<TAB>経度
const std = @import("std");

pub fn main() !void {
    var ar = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const a = ar.allocator();
    const args = try std.process.argsAlloc(a);
    const src = try std.fs.cwd().readFileAlloc(a, args[1], 64 << 20);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, src, .{});
    var seen = std.StringHashMap(void).init(a);
    var out = std.ArrayList(u8).init(a);
    for (v.object.get("datasets").?.array.items) |d| {
        const ty = d.object.get("type_en") orelse continue;
        const code = d.object.get("city_code") orelse continue;
        const url = d.object.get("url") orelse continue;
        if (ty != .string or code != .string or url != .string or !std.mem.eql(u8, ty.string, "bldg")) continue;
        if (seen.contains(code.string)) continue;
        const r = std.process.Child.run(.{ .allocator = a, .argv = &.{ "curl", "-s", "-f", "--max-time", "30", url.string }, .max_output_bytes = 32 << 20 }) catch continue;
        const ts = std.json.parseFromSliceLeaky(std.json.Value, a, r.stdout, .{}) catch continue;
        const reg = ts.object.get("root").?.object.get("boundingVolume").?.object.get("region") orelse continue;
        const n = struct {
            fn f(x: std.json.Value) f64 {
                return switch (x) {
                    .float => |y| y,
                    .integer => |i| @floatFromInt(i),
                    else => 0,
                };
            }
        }.f;
        const lon = (n(reg.array.items[0]) + n(reg.array.items[2])) / 2 * 180 / std.math.pi;
        const lat = (n(reg.array.items[1]) + n(reg.array.items[3])) / 2 * 180 / std.math.pi;
        try seen.put(code.string, {});
        const pref = d.object.get("pref").?.string;
        const city = d.object.get("city").?.string;
        try out.writer().print("{s}\t{s}\t{s}\t{d:.4}\t{d:.4}\n", .{ code.string, pref, city, lat, lon });
        std.debug.print("{s} {s} {d:.4} {d:.4}\n", .{ code.string, city, lat, lon });
    }
    try std.fs.cwd().writeFile(.{ .sub_path = args[2], .data = out.items });
}
