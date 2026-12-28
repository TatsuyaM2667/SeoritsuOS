// 既定のアプリ(mimeapps.list)とポータルの設定(*-portals.conf)の読み書き。どちらも「[節] の下に キー=値;値;」の形。
// ファイルには触れない(読むのも書くのも desktop/defaults.zig)
const std = @import("std");

pub const SECTION = "Default Applications";

/// 既定のアプリを選べる用途
pub const Use = enum {
    browser,
    mail,
    files,
    music,
    video,
    image,
    pdf,
    text,
    archive,

    pub fn label(u: Use) []const u8 {
        return switch (u) {
            .browser => "ブラウザ",
            .mail => "メール",
            .files => "ファイルマネージャー",
            .music => "音楽",
            .video => "動画",
            .image => "画像",
            .pdf => "PDF",
            .text => "テキスト",
            .archive => "圧縮ファイル",
        };
    }

    /// これを開けるアプリを候補にし、いまの既定もこれで見る
    pub fn main(u: Use) []const u8 {
        return switch (u) {
            .browser => "x-scheme-handler/https",
            .mail => "x-scheme-handler/mailto",
            .files => "inode/directory",
            .music => "audio/mpeg",
            .video => "video/mp4",
            .image => "image/png",
            .pdf => "application/pdf",
            .text => "text/plain",
            .archive => "application/zip",
        };
    }

    /// 選んだとき、この種類もいっしょに変えるか(アプリが開けると言っているものだけ)
    fn takes(u: Use, mime: []const u8) bool {
        const any = struct {
            fn f(list: []const []const u8, m: []const u8) bool {
                for (list) |x| if (std.mem.eql(u8, x, m)) return true;
                return false;
            }
        }.f;
        const starts = std.mem.startsWith;
        if (std.mem.eql(u8, mime, u.main())) return true;
        return switch (u) {
            .browser => any(&.{ "x-scheme-handler/http", "text/html", "application/xhtml+xml" }, mime),
            .mail, .files, .pdf => false,
            .music => starts(u8, mime, "audio/"),
            .video => starts(u8, mime, "video/"),
            .image => starts(u8, mime, "image/"),
            .text => (starts(u8, mime, "text/") and !any(&.{ "text/html", "text/calendar", "text/vcard", "text/x-vcard", "text/directory" }, mime)) or
                any(&.{ "application/json", "application/toml", "application/yaml", "application/x-shellscript" }, mime),
            .archive => any(&.{
                "application/x-tar",                  "application/x-7z-compressed",       "application/vnd.rar",             "application/x-rar",
                "application/gzip",                   "application/x-gzip",                "application/x-xz",                "application/x-bzip2",
                "application/zstd",                   "application/x-compressed-tar",      "application/x-xz-compressed-tar", "application/x-bzip-compressed-tar",
                "application/x-bzip2-compressed-tar", "application/x-zstd-compressed-tar",
            }, mime),
        };
    }

    /// アプリが開けると言っているもの(.desktop の MimeType)のうち、この用途に入るもの
    pub fn mimes(u: Use, a: std.mem.Allocator, declared: []const u8) ![]const []const u8 {
        var out = std.ArrayList([]const u8).init(a);
        var it = std.mem.tokenizeScalar(u8, declared, ';');
        next: while (it.next()) |raw| {
            const m = std.mem.trim(u8, raw, " ");
            if (!u.takes(m)) continue;
            for (out.items) |o| if (std.mem.eql(u8, o, m)) continue :next;
            try out.append(m);
        }
        return out.toOwnedSlice();
    }
};

/// 「a;b;」の中に item があるか
pub fn has(list: []const u8, item: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, list, ';');
    while (it.next()) |x| if (std.mem.eql(u8, std.mem.trim(u8, x, " "), item)) return true;
    return false;
}

fn sectionName(line: []const u8) ?[]const u8 {
    return if (line.len >= 2 and line[0] == '[' and line[line.len - 1] == ']') line[1 .. line.len - 1] else null;
}

fn keyOf(line: []const u8) ?[]const u8 {
    if (line.len == 0 or line[0] == '#') return null;
    return std.mem.trim(u8, line[0 .. std.mem.indexOfScalar(u8, line, '=') orelse return null], " ");
}

/// [section] の key の最初の値(「a;b;」なら a)
pub fn get(data: []const u8, section: []const u8, key: []const u8) ?[]const u8 {
    var it = std.mem.tokenizeAny(u8, values(data, section, key) orelse return null, "; ");
    return it.next();
}

/// [section] の key の値をそのまま(「a;b;」)。同じ節が何度あっても、先に書いてある方。空なら次を見る
pub fn values(data: []const u8, section: []const u8, key: []const u8) ?[]const u8 {
    var in = false;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (sectionName(line)) |s| {
            in = std.mem.eql(u8, s, section);
            continue;
        }
        if (!in) continue;
        const k = keyOf(line) orelse continue;
        if (!std.mem.eql(u8, k, key)) continue;
        const v = std.mem.trim(u8, line[std.mem.indexOfScalar(u8, line, '=').? + 1 ..], " ;");
        if (v.len > 0) return v;
    }
    return null;
}

/// [section] の keys をどれも value にした、新しい中身。ほかの行(コメント・ほかの節)はそのまま
pub fn set(a: std.mem.Allocator, data: []const u8, section: []const u8, keys: []const []const u8, value: []const u8) ![]u8 {
    var out = std.ArrayList(u8).init(a);
    errdefer out.deinit();
    const w = out.writer();
    var in = false;
    var done = false;
    var lines = std.mem.splitScalar(u8, std.mem.trimRight(u8, data, "\n"), '\n');
    if (data.len > 0) next: while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (sectionName(line)) |s| {
            in = std.mem.eql(u8, s, section);
            try w.print("{s}\n", .{raw});
            if (in and !done) {
                for (keys) |k| try w.print("{s}={s}\n", .{ k, value });
                done = true;
            }
            continue;
        }
        if (in) if (keyOf(line)) |k| for (keys) |x| if (std.mem.eql(u8, x, k)) continue :next;
        try w.print("{s}\n", .{raw});
    };
    if (!done) {
        if (out.items.len > 0) try w.writeByte('\n');
        try w.print("[{s}]\n", .{section});
        for (keys) |k| try w.print("{s}={s}\n", .{ k, value });
    }
    return out.toOwnedSlice();
}

test "既定のアプリを読む・書き換える(ほかの行は残す)" {
    const t = std.testing;
    const src =
        \\# 自分のメモ
        \\[Default Applications]
        \\video/mp4=firefox.desktop
        \\inode/directory = thunar.desktop;nemo.desktop;
        \\
        \\[Added Associations]
        \\video/mp4=firefox.desktop;
        \\
    ;
    try t.expectEqualStrings("thunar.desktop", get(src, SECTION, "inode/directory").?);
    try t.expect(get(src, SECTION, "audio/mpeg") == null);
    const out = try set(t.allocator, src, SECTION, &.{ "video/mp4", "video/webm" }, "mpv.desktop");
    defer t.allocator.free(out);
    try t.expectEqualStrings(
        \\# 自分のメモ
        \\[Default Applications]
        \\video/mp4=mpv.desktop
        \\video/webm=mpv.desktop
        \\inode/directory = thunar.desktop;nemo.desktop;
        \\
        \\[Added Associations]
        \\video/mp4=firefox.desktop;
        \\
    , out);
}

test "節やファイルが無ければ作る" {
    const t = std.testing;
    const a = try set(t.allocator, "", "preferred", &.{"x"}, "amefm");
    defer t.allocator.free(a);
    try t.expectEqualStrings("[preferred]\nx=amefm\n", a);
    const b = try set(t.allocator, "[Added Associations]\na=b\n", SECTION, &.{"x"}, "y");
    defer t.allocator.free(b);
    try t.expectEqualStrings("[Added Associations]\na=b\n\n[Default Applications]\nx=y\n", b);
}

test "アプリが開けると言っているものだけを、用途ごとに" {
    const t = std.testing;
    const d = "text/html;video/mp4;audio/mpeg;audio/flac;audio/flac;text/plain;x-scheme-handler/https;";
    const m = try Use.music.mimes(t.allocator, d);
    defer t.allocator.free(m);
    try t.expectEqual(@as(usize, 2), m.len);
    const x = try Use.text.mimes(t.allocator, d);
    defer t.allocator.free(x);
    try t.expectEqual(@as(usize, 1), x.len); // text/html はブラウザのもの
    try t.expect(has(d, "video/mp4") and !has(d, "video/webm"));
}
