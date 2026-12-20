// 画面にも OS の作りにも依存しない部品(ame-shell と、src/cmd/ の小さな道具の両方が使う)。
// どこからも @import("ame_lib") で読む(build.zig が名前を付ける)
pub const lrc = @import("lrc.zig");
pub const ai = @import("ai.zig");
pub const mcp = @import("mcp.zig");
pub const agentfmt = @import("agentfmt.zig");
pub const appid = @import("appid.zig");
pub const config = @import("config.zig");
pub const weather = @import("weather.zig");
pub const aap = @import("aap.zig");
pub const secretstore = @import("secretstore.zig");
pub const paths = @import("paths.zig");
pub const pixels = @import("pixels.zig");
pub const dwindle = @import("dwindle.zig");
pub const stl = @import("stl.zig");
pub const id3 = @import("id3.zig");
pub const vmdcam = @import("vmdcam.zig");
pub const vmdik = @import("vmdik.zig");
pub const aup = @import("aup.zig");
pub const vmdset = @import("vmdset.zig");
pub const claudehooks = @import("claudehooks.zig");
pub const intel = @import("intel.zig");
pub const track = @import("track.zig");
pub const elect = @import("elect.zig");
pub const citydata = @import("citydata.zig");
pub const plateau = @import("plateau.zig");
pub const hazard = @import("hazard.zig");
pub const vuln = @import("vuln.zig");

test {
    _ = lrc;
    _ = ai;
    _ = mcp;
    _ = agentfmt;
    _ = appid;
    _ = config;
    _ = weather;
    _ = aap;
    _ = secretstore;
    _ = paths;
    _ = pixels;
    _ = dwindle;
    _ = stl;
    _ = id3;
    _ = vmdcam;
    _ = vmdik;
    _ = aup;
    _ = vmdset;
    _ = claudehooks;
    _ = intel;
    _ = track;
    _ = elect;
    _ = citydata;
    _ = plateau;
    _ = hazard;
    _ = vuln;
}
