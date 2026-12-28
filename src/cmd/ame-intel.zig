// ame-intel: オペレーションスペースの情報を集め、JSON の行で標準出力へ流し続ける(ame-shell が起動して読む)。
//
//   ame-intel            ずっと動く。情報源ごとの間隔で取り直し、初めて見たものだけを書く
//   ame-intel --once     1 周だけ取って終わる(試すとき)
//
// 書く行:
//   {"k":"item","id","cat","src","sev","title","url","img","clip","t","geo","lat","lon","score","new"}
//     cat: cve / cyber / world / jp / it / market。sev: 0 平常 / 1 注意 / 2 警戒 / 3 緊急。
//     img・clip はキャッシュ(~/.cache/ame-shell/intel)に落とした画像・動画のパス(無ければ "")。
//     new: 起動して最初の 1 周で見つけたもの・6 時間より前のものは false(起動のたびに速報が出ないように)
//   {"k":"live","src","title","url","stream"}   今ライブ中の中継(stream は HLS の URL。数時間で切れるので 2 時間ごとに取り直す)
//   {"k":"quote","sym","name","price","chg","spark":[…]}
//   {"k":"front","name","src","rings":[緯度,経度,…],"ring_len":[…],"fill":[…],"units":[緯度,経度,大きさ,…],"arrows":[…]}
//   {"k":"attacks","srcs":[緯度,経度,件数,…],"cc":[国,…],"ports":[ポート,件数,…],"c2":[緯度,経度,…],"c2m":[名前,…]}
//
// 取るもの(どれも鍵は要らない):
//   ニュース: BBC(World・Business・Technology の RSS)・CNN(lite.cnn.com の見出し)を中心に、NHK・ITmedia、
//     BBC News・CNN の YouTube の新しい動画(yt-dlp で 360p・先頭 45 秒)、ニュース局の 24 時間のライブ中継
//   サイバー: The Hacker News・JPCERT/CC、NVD の CVE(CVSS が HIGH 以上)、CISA の KEV、
//     DShield(SANS ISC の観測網)の攻撃元と攻撃されたポート、Feodo Tracker のボットネットの C2(場所は ip-api.com)
//   戦線: DeepStateMap(ウクライナの占領地域・部隊・攻撃の方向)
//   相場: Yahoo Finance の spark(24 銘柄)
// 取るのは ame-yatagarasu。親が終わる(pipe が閉じる)と、待っている間でもすぐ終わる。
const std = @import("std");
const intel = @import("ame_lib").intel;

const UA = "Mozilla/5.0 (X11; Linux x86_64) ame-intel";

const Kind = enum { rss, youtube, cnn, live, nvd, kev, spark, front, attacks, bsky };
const Source = struct {
    kind: Kind,
    cat: []const u8,
    name: []const u8,
    url: []const u8 = "",
    /// 取り直す間隔(秒)
    every: i64,
    /// 記事ページの og:image を画像にする(RSS に画像が無い情報源)
    og: bool = false,
    /// 会社の脆弱性の勧告(いつも注意以上。Oracle の Security Alert・Critical Patch Update は緊急)
    vendor: bool = false,
    /// 信用度(0〜100)
    cred: u8 = 60,
    due: i64 = 0,
    first: bool = true,
};

/// cred は情報源の信用度(0〜100)。並べるとき高いものほど上に長く残る。目安: 公的機関・会社の勧告 95、
/// 編集と訂正の体制がある大手(公共放送・通信系・経済紙)90 前後、大手の報道・テック専門誌 75〜85、まとめ・個人 50〜65
var sources = [_]Source{
    // ライブ中継を最初に(いちばん新しい)
    .{ .kind = .live, .cat = "world", .name = "LIVE", .every = 7200, .cred = 85 },
    // 国際
    .{ .kind = .rss, .cat = "world", .name = "BBC", .url = "https://feeds.bbci.co.uk/news/world/rss.xml", .every = 300, .cred = 90 },
    .{ .kind = .cnn, .cat = "world", .name = "CNN", .url = "https://lite.cnn.com/", .every = 300, .og = true, .cred = 80 },
    .{ .kind = .rss, .cat = "world", .name = "NHK 国際", .url = "https://www.nhk.or.jp/rss/news/cat6.xml", .every = 600, .og = true, .cred = 90 },
    .{ .kind = .rss, .cat = "world", .name = "WSJ", .url = "https://feeds.content.dowjones.io/public/rss/RSSWorldNews", .every = 600, .og = true, .cred = 90 },
    .{ .kind = .rss, .cat = "world", .name = "NYT", .url = "https://rss.nytimes.com/services/xml/rss/nyt/World.xml", .every = 600, .cred = 87 },
    .{ .kind = .rss, .cat = "world", .name = "FT", .url = "https://www.ft.com/world?format=rss", .every = 900, .og = true, .cred = 90 },
    .{ .kind = .rss, .cat = "world", .name = "The Economist", .url = "https://www.economist.com/international/rss.xml", .every = 1800, .og = true, .cred = 88 },
    .{ .kind = .rss, .cat = "world", .name = "DW", .url = "https://rss.dw.com/rdf/rss-en-world", .every = 900, .og = true, .cred = 85 },
    .{ .kind = .rss, .cat = "world", .name = "NPR", .url = "https://feeds.npr.org/1004/rss.xml", .every = 900, .og = true, .cred = 85 },
    .{ .kind = .rss, .cat = "world", .name = "FRANCE 24", .url = "https://www.france24.com/en/rss", .every = 900, .cred = 80 },
    .{ .kind = .rss, .cat = "world", .name = "Al Jazeera", .url = "https://www.aljazeera.com/xml/rss/all.xml", .every = 900, .og = true, .cred = 75 },
    .{ .kind = .youtube, .cat = "world", .name = "BBC News", .url = "UC16niRr50-MSBwiO3YDb3RA", .every = 600, .cred = 90 },
    .{ .kind = .youtube, .cat = "world", .name = "CNN", .url = "UCupvZG-5ko_eiXAupbDfxWw", .every = 600, .cred = 80 },
    // 経済・市場
    .{ .kind = .rss, .cat = "market", .name = "日経", .url = "https://assets.wor.jp/rss/rdf/nikkei/news.rdf", .every = 600, .og = true, .cred = 90 },
    .{ .kind = .rss, .cat = "market", .name = "NHK 経済", .url = "https://www.nhk.or.jp/rss/news/cat5.xml", .every = 600, .og = true, .cred = 90 },
    .{ .kind = .rss, .cat = "market", .name = "WSJ Markets", .url = "https://feeds.content.dowjones.io/public/rss/RSSMarketsMain", .every = 600, .og = true, .cred = 90 },
    .{ .kind = .rss, .cat = "market", .name = "Bloomberg", .url = "https://feeds.bloomberg.com/markets/news.rss", .every = 600, .cred = 90 },
    .{ .kind = .rss, .cat = "market", .name = "BBC Business", .url = "https://feeds.bbci.co.uk/news/business/rss.xml", .every = 600, .cred = 90 },
    .{ .kind = .rss, .cat = "market", .name = "NYT Business", .url = "https://rss.nytimes.com/services/xml/rss/nyt/Business.xml", .every = 900, .cred = 87 },
    .{ .kind = .rss, .cat = "market", .name = "CNBC", .url = "https://www.cnbc.com/id/100003114/device/rss/rss.html", .every = 900, .og = true, .cred = 80 },
    .{ .kind = .rss, .cat = "market", .name = "MarketWatch", .url = "https://feeds.content.dowjones.io/public/rss/mw_topstories", .every = 900, .cred = 78 },
    // IT
    .{ .kind = .rss, .cat = "it", .name = "日経クロステック", .url = "https://xtech.nikkei.com/rss/index.rdf", .every = 900, .og = true, .cred = 85 },
    .{ .kind = .rss, .cat = "it", .name = "BBC Tech", .url = "https://feeds.bbci.co.uk/news/technology/rss.xml", .every = 600, .cred = 90 },
    .{ .kind = .rss, .cat = "it", .name = "WSJ Tech", .url = "https://feeds.content.dowjones.io/public/rss/RSSWSJD", .every = 900, .og = true, .cred = 90 },
    .{ .kind = .rss, .cat = "it", .name = "Bloomberg Tech", .url = "https://feeds.bloomberg.com/technology/news.rss", .every = 900, .cred = 90 },
    .{ .kind = .rss, .cat = "it", .name = "NYT Tech", .url = "https://rss.nytimes.com/services/xml/rss/nyt/Technology.xml", .every = 900, .cred = 87 },
    .{ .kind = .rss, .cat = "it", .name = "MIT Tech Review", .url = "https://www.technologyreview.com/feed/", .every = 1800, .og = true, .cred = 82 },
    .{ .kind = .rss, .cat = "it", .name = "Ars Technica", .url = "https://feeds.arstechnica.com/arstechnica/index", .every = 900, .og = true, .cred = 82 },
    .{ .kind = .rss, .cat = "it", .name = "WIRED", .url = "https://www.wired.com/feed/rss", .every = 900, .cred = 78 },
    .{ .kind = .rss, .cat = "it", .name = "The Verge", .url = "https://www.theverge.com/rss/index.xml", .every = 900, .og = true, .cred = 75 },
    .{ .kind = .rss, .cat = "it", .name = "TechCrunch", .url = "https://techcrunch.com/feed/", .every = 900, .og = true, .cred = 75 },
    .{ .kind = .rss, .cat = "it", .name = "The Register", .url = "https://www.theregister.com/headlines.atom", .every = 900, .og = true, .cred = 75 },
    .{ .kind = .rss, .cat = "it", .name = "PC Watch", .url = "https://pc.watch.impress.co.jp/data/rss/1.0/pcw/feed.rdf", .every = 1800, .og = true, .cred = 75 },
    .{ .kind = .rss, .cat = "it", .name = "ITmedia", .url = "https://rss.itmedia.co.jp/rss/2.0/news_bursts.xml", .every = 900, .og = true, .cred = 75 },
    // サイバー
    .{ .kind = .rss, .cat = "cyber", .name = "JPCERT/CC", .url = "https://www.jpcert.or.jp/rss/jpcert.rdf", .every = 900, .cred = 95 },
    .{ .kind = .rss, .cat = "cyber", .name = "Krebs on Security", .url = "https://krebsonsecurity.com/feed/", .every = 1800, .og = true, .cred = 85 },
    .{ .kind = .rss, .cat = "cyber", .name = "BleepingComputer", .url = "https://www.bleepingcomputer.com/feed/", .every = 900, .og = true, .cred = 80 },
    .{ .kind = .rss, .cat = "cyber", .name = "The Hacker News", .url = "https://feeds.feedburner.com/TheHackersNews", .every = 900, .cred = 65 },
    // 脆弱性
    .{ .kind = .rss, .cat = "cve", .name = "Oracle", .url = "https://www.oracle.com/ocom/groups/public/@otn/documents/webcontent/rss-otn-sec.xml", .every = 3600, .vendor = true, .cred = 95 },
    .{ .kind = .rss, .cat = "cve", .name = "Microsoft", .url = "https://api.msrc.microsoft.com/update-guide/rss", .every = 1800, .vendor = true, .cred = 95 },
    .{ .kind = .rss, .cat = "cve", .name = "Cisco", .url = "https://sec.cloudapps.cisco.com/security/center/psirtrss20/CiscoSecurityAdvisory.xml", .every = 1800, .vendor = true, .cred = 95 },
    .{ .kind = .rss, .cat = "cve", .name = "CISA", .url = "https://www.cisa.gov/cybersecurity-advisories/all.xml", .every = 1800, .vendor = true, .cred = 95 },
    .{ .kind = .nvd, .cat = "cve", .name = "NVD", .url = "CRITICAL", .every = 1200, .cred = 95 },
    .{ .kind = .nvd, .cat = "cve", .name = "NVD", .url = "HIGH", .every = 1200, .cred = 95 },
    .{ .kind = .kev, .cat = "cve", .name = "CISA KEV", .url = "https://www.cisa.gov/sites/default/files/feeds/known_exploited_vulnerabilities.json", .every = 3600, .cred = 95 },
    // 数値・地図
    .{ .kind = .spark, .cat = "market", .name = "Yahoo Finance", .every = 300, .cred = 80 },
    .{ .kind = .front, .cat = "world", .name = "DeepStateMap", .url = "https://deepstatemap.live/api/history/last", .every = 3600, .cred = 70 },
    .{ .kind = .attacks, .cat = "cyber", .name = "DShield", .every = 1800, .cred = 80 },
    .{ .kind = .bsky, .cat = "it", .name = "Bluesky", .every = 300, .cred = 50 },
};

/// IT 大手の経営者・技術者・研究者・セキュリティの専門家・テック報道の Bluesky(公開 API は鍵なしで読める)。
/// X(旧 Twitter)は鍵なしで読む方法が無いので入れていない
const bsky_accounts = [_][2][]const u8{
    .{ "jay.bsky.team", "it" },                .{ "pfrazee.com", "it" },                   .{ "simonwillison.net", "it" },
    .{ "karpathy.bsky.social", "it" },         .{ "garymarcus.bsky.social", "it" },        .{ "swyx.io", "it" },
    .{ "kelseyhightower.com", "it" },          .{ "gergely.pragmaticengineer.com", "it" }, .{ "mcuban.bsky.social", "market" },
    .{ "meredithmeredith.bsky.social", "it" }, .{ "signal.org", "it" },                    .{ "github.com", "it" },
    .{ "theverge.com", "it" },                 .{ "techcrunch.com", "it" },                .{ "arstechnica.com", "it" },
    .{ "wired.com", "it" },                    .{ "404media.co", "it" },                   .{ "troyhunt.com", "cyber" },
    .{ "doublepulsar.com", "cyber" },          .{ "mikko.bsky.social", "cyber" },          .{ "hacks4pancakes.com", "cyber" },
    .{ "kimzetter.bsky.social", "cyber" },     .{ "dangoodin.bsky.social", "cyber" },      .{ "mattblaze.org", "cyber" },
    .{ "mattjay.com", "cyber" },
};

/// 24 時間のライブ中継をしている局(YouTube のチャンネル)。BBC・CNN は中継しているときだけ出る
const live_channels = [_][3][]const u8{
    .{ "BBC News", "UC16niRr50-MSBwiO3YDb3RA", "world" },
    .{ "CNN", "UCupvZG-5ko_eiXAupbDfxWw", "world" },
    .{ "Sky News", "UCoMdktPbSTixAyNGwb-UYkQ", "world" },
    .{ "Al Jazeera", "UCNye-wNBqNL5ZzHSJj3l8Bg", "world" },
    .{ "DW News", "UCknLrEdhRCp1aegoMqRaCZg", "world" },
    .{ "FRANCE 24", "UCQfwfsi5VrQ8yKZ-UWmAEFg", "world" },
    .{ "ABC News", "UCBi2mrWuNuyYy4gbM6fU18Q", "world" },
    .{ "Bloomberg", "UCIALMKvObZNtJ6AmdCLP7Lg", "market" },
};

/// 相場(spark は 1 回 20 銘柄まで: 12 ずつ 2 回)。最初の 6 つは下の表、全部は横に流れる帯に出る
const symbols = [_][2][]const u8{
    .{ "^N225", "日経平均" }, .{ "^GSPC", "S&P 500" },     .{ "^IXIC", "NASDAQ" },               .{ "JPY=X", "ドル円" },
    .{ "BTC-USD", "BTC" },        .{ "CL=F", "原油 WTI" },   .{ "^DJI", "ダウ" },                .{ "^FTSE", "FTSE 100" },
    .{ "^GDAXI", "DAX" },         .{ "^HSI", "ハンセン" }, .{ "EURJPY=X", "ユーロ円" },      .{ "GC=F", "金" },
    .{ "ETH-USD", "ETH" },        .{ "AAPL", "Apple" },        .{ "MSFT", "Microsoft" },             .{ "NVDA", "NVIDIA" },
    .{ "GOOGL", "Alphabet" },     .{ "AMZN", "Amazon" },       .{ "META", "Meta" },                  .{ "TSLA", "Tesla" },
    .{ "7203.T", "トヨタ" },   .{ "6758.T", "ソニーG" }, .{ "9984.T", "ソフトバンクG" }, .{ "8306.T", "三菱UFJ" },
};

var seen: std.AutoHashMap(u64, void) = undefined;
var cache_dir: []const u8 = "";
var have_ytdlp = true;
/// yt-dlp の場所。pipx・pip --user で入れたものは ~/.local/bin にあり、セッションの PATH に入っていないことがある
var ytdlp: []const u8 = "yt-dlp";
var now: i64 = 0;

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    const g = gpa.allocator();
    seen = std.AutoHashMap(u64, void).init(g);
    const args = try std.process.argsAlloc(g);
    const once = args.len > 1 and std.mem.eql(u8, args[1], "--once");

    var cb: [512]u8 = undefined;
    cache_dir = if (std.posix.getenv("XDG_CACHE_HOME")) |x| try std.fmt.bufPrint(&cb, "{s}/ame-shell/intel", .{x}) else try std.fmt.bufPrint(&cb, "{s}/.cache/ame-shell/intel", .{std.posix.getenv("HOME") orelse "/tmp"});
    try std.fs.cwd().makePath(cache_dir);
    prune();
    var yb: [512]u8 = undefined;
    if (std.posix.getenv("HOME")) |h| if (std.fmt.bufPrint(&yb, "{s}/.local/bin/yt-dlp", .{h})) |p| {
        if (std.fs.cwd().access(p, .{})) |_| {
            ytdlp = p;
        } else |_| {}
    } else |_| {};

    if (std.posix.getenv("AME_INTEL_AI")) |v| have_ai = std.mem.eql(u8, v, "1");
    var arena = std.heap.ArenaAllocator.init(g);
    while (true) {
        now = std.time.timestamp();
        var next: i64 = now + 3600;
        for (&sources) |*s| {
            if (s.due <= now) {
                run(arena.allocator(), s) catch |e| std.log.warn("{s}: {s}", .{ s.name, @errorName(e) });
                _ = arena.reset(.{ .retain_with_limit = 256 << 10 }); // 次まで待つ間に抱えない
                s.first = false;
                s.due = std.time.timestamp() + s.every;
            }
            next = @min(next, s.due);
        }
        if (once) return;
        // 次の取り直しまで待つ。親が終わって pipe が閉じたら(POLLERR / POLLHUP)すぐ終わる
        const wait_ms = std.math.clamp(next - std.time.timestamp(), 1, 3600) * 1000;
        var pf = [_]std.posix.pollfd{.{ .fd = 1, .events = 0, .revents = 0 }};
        if ((std.posix.poll(&pf, @intCast(wait_ms)) catch 0) > 0) return;
    }
}

/// 書く前の 1 件(情報源ごとに集め、要約をまとめて頼んでから書く)
const Pend = struct { cat: []const u8, id: []const u8, sev: u8, title: []const u8, desc: []const u8, url: []const u8, img: []const u8, clip: []const u8, t: i64, geo: ?intel.Geo, score: f32 };

/// 1 件の記事を集める(画像・動画を落としてから)。ogs・clips は情報源ごとの数(重いものを数件に絞る)
fn article(a: std.mem.Allocator, pend: *std.ArrayList(Pend), s: *const Source, cat: []const u8, it: intel.Item, t_in: i64, ogs: *usize, clips: *usize) !void {
    var lb: [1024]u8 = undefined;
    const link = intel.clean(it.link, &lb);
    const id = if (it.video.len > 0) it.video else link;
    if (!fresh(id)) return;
    // 国際・経済・IT に絞る(全部入りの配信からスポーツ・芸能・暮らしを除く)
    if (intel.offTopic(link)) return;
    var tb: [600]u8 = undefined;
    const title = intel.clean(it.title, &tb);
    if (title.len == 0) return;
    var sev = intel.textLevel(title);
    // JPCERT の注意喚起は、それだけで警戒
    if (std.mem.eql(u8, s.name, "JPCERT/CC") and std.mem.indexOf(u8, title, "注意喚起") != null) sev = @max(sev, 2);
    if (s.vendor) {
        sev = @max(sev, 1);
        if (std.mem.indexOf(u8, title, "Security Alert") != null or std.mem.indexOf(u8, title, "Critical Patch Update") != null) sev = 3;
    }
    // 画像: RSS のもの → 無ければ記事ページの og:image(新しい 6 件と、警戒以上・ライブ・速報だけ。ページは重い)
    var ib: [1024]u8 = undefined;
    var img_url = intel.clean(it.image, &ib);
    var thn: [1024]u8 = undefined;
    // The Hacker News の画像は 1600px: 小さいものを頼む
    if (std.mem.indexOf(u8, img_url, "/s1600/")) |k| img_url = std.fmt.bufPrint(&thn, "{s}/s640/{s}", .{ img_url[0..k], img_url[k + 7 ..] }) catch img_url;
    if (img_url.len == 0 and s.og and (ogs.* < 6 or sev >= 2 or intel.isLive(title))) {
        ogs.* += 1;
        // og:image は頭のほうにある。長いページは 1MB で切る
        if (get(a, link, 1 << 20, true)) |html| {
            if (intel.ogImage(html)) |u| img_url = intel.clean(u, &ib);
        } else |_| {}
    }
    var pb: [600]u8 = undefined;
    const img = if (img_url.len > 0) download(img_url, ".jpg", &pb) else "";
    // 動画: 各チャンネルの新しいものだけ(最初の 1 周は 2 本、その後は 3 本まで。24 時間より前のものは落とさない)
    var vb: [600]u8 = undefined;
    // 縦長の動画(ショート)は yt-dlp が飛ばすので、取れた数で数える(試すのは 8 本まで。YouTube は og を使わないので ogs で数える)
    const clip = if (it.video.len > 0 and clips.* < @as(usize, if (s.first) 2 else 3) and ogs.* < 8 and t_in > now - 86400) blk: {
        ogs.* += 1;
        const p = ytClip(it.video, &vb);
        if (p.len > 0) clips.* += 1;
        break :blk p;
    } else "";
    var db: [700]u8 = undefined;
    const desc = intel.clean(it.desc, &db);
    try pend.append(.{ .cat = cat, .id = try a.dupe(u8, id), .sev = sev, .title = try a.dupe(u8, title), .desc = try a.dupe(u8, desc[0..@min(desc.len, 600)]), .url = try a.dupe(u8, link), .img = try a.dupe(u8, img), .clip = try a.dupe(u8, clip), .t = t_in, .geo = intel.locate(title), .score = 0 });
}

/// AI(ame-ai)に要約を頼むのは AME_INTEL_AI=1 のときだけ。ふだんは鍵の要らない翻訳で日本語にする
var have_ai = false;
const SUM_PROMPT = "次の各行はニュースまたは脆弱性情報の見出しと本文です。各行を日本語の 1 文(60〜100 字)に要約し、「番号: 要約」の形で 1 行ずつ返してください。" ++
    "前置き・説明・空行は書かないでください。製品名・会社名・CVE 番号はそのまま。何が起きたか・誰に影響するかを優先。";

/// 本文の最初の 1 文(長すぎれば切る)
fn firstSentence(s: []const u8, n: usize) []const u8 {
    var e: usize = 0;
    while (e < s.len) : (e += 1) {
        if (s[e] == '.' and (e + 1 == s.len or s[e + 1] == ' ')) return cut(s[0 .. e + 1], n);
        if (std.mem.startsWith(u8, s[e..], "。")) return cut(s[0 .. e + 3], n);
    }
    return cut(s, n);
}

/// 鍵の要らない翻訳(translate.googleapis.com の gtx)で、見出しと本文の最初の 1 文を日本語にする。
/// 1 行に 1 件、まとめて 3500 バイトずつ頼む(改行は訳でも残る)。送るのは公開されている見出し・本文だけ
fn translate(a: std.mem.Allocator, ps: []const Pend, out: [][]const u8) void {
    var i: usize = 0;
    while (i < ps.len) {
        var src = std.ArrayList(u8).init(a);
        var idx = std.ArrayList(usize).init(a);
        while (i < ps.len and src.items.len < 3500) : (i += 1) {
            const p = ps[i];
            if (out[i].len > 0 or isJa(p.title)) continue;
            const one = std.fmt.allocPrint(a, "{s}{s}{s}", .{ p.title, if (p.desc.len > 0) " — " else "", firstSentence(p.desc, 220) }) catch return;
            // 改行は 1 件の区切りに使う
            for (one) |*ch| if (ch.* == '\n') {
                ch.* = ' ';
            };
            src.appendSlice(one) catch return;
            src.append('\n') catch return;
            idx.append(i) catch return;
        }
        if (idx.items.len == 0) continue;
        const q = intel.pctEncode(a, src.items) catch return;
        const url = std.fmt.allocPrint(a, "https://translate.googleapis.com/translate_a/single?client=gtx&sl=auto&tl=ja&dt=t&q={s}", .{q}) catch return;
        const js = fetch(a, url, 1 << 20) catch return;
        const txt = intel.gtxText(a, js) catch return;
        var lines = std.mem.splitScalar(u8, txt, '\n');
        for (idx.items) |k| {
            const l = std.mem.trim(u8, lines.next() orelse break, " ");
            if (l.len > 0) out[k] = l;
        }
    }
}

/// 集めた分の日本語の要約: 日本語の本文はそのまま、ほかは翻訳。AME_INTEL_AI=1 なら ame-ai
/// (ame-shell の AI チャットで選んだ会社・モデル。Ollama ならこの PC の中だけ)に要約を頼む
fn summarize(a: std.mem.Allocator, ps: []const Pend) []const []const u8 {
    const out = a.alloc([]const u8, ps.len) catch return &.{};
    for (ps, out) |p, *o| o.* = if (isJa(p.desc)) cut(p.desc, 300) else "";
    if (ps.len == 0) return out;
    if (!have_ai) {
        translate(a, ps, out);
        return out;
    }
    var in = std.ArrayList(u8).init(a);
    for (ps, 1..) |p, i| {
        in.writer().print("{d}. {s}", .{ i, p.title }) catch return out;
        if (p.desc.len > 0) in.writer().print(" — {s}", .{cut(p.desc, 400)}) catch return out;
        in.append('\n') catch return out;
    }
    // 止まったままにならないように 2 分で切る(timeout は chimerautils・coreutils・FreeBSD のどれにもある)
    var ch = std.process.Child.init(&.{ "timeout", "120", "ame-ai", "-s", SUM_PROMPT }, a);
    ch.stdin_behavior = .Pipe;
    ch.stdout_behavior = .Pipe;
    ch.stderr_behavior = .Ignore;
    ch.spawn() catch return out;
    ch.stdin.?.writeAll(in.items) catch {};
    ch.stdin.?.close();
    ch.stdin = null;
    const txt = ch.stdout.?.reader().readAllAlloc(a, 512 << 10) catch "";
    const term = ch.wait() catch return out;
    // 失敗した(ame-ai が無い・鍵やモデルが使えない): 今回は翻訳で。127(無い)ならこの先も翻訳
    if (term != .Exited or term.Exited != 0) {
        if (term == .Exited and term.Exited == 127) have_ai = false;
        translate(a, ps, out);
        return out;
    }
    var lines = std.mem.splitScalar(u8, txt, '\n');
    while (lines.next()) |l0| {
        const l = std.mem.trim(u8, l0, " \t\r*");
        var k: usize = 0;
        while (k < l.len and std.ascii.isDigit(l[k])) k += 1;
        if (k == 0 or k >= l.len) continue;
        const n = std.fmt.parseInt(usize, l[0..k], 10) catch continue;
        if (n == 0 or n > ps.len) continue;
        const rest = std.mem.trim(u8, l[k..], " .:：)、");
        if (rest.len > 0) out[n - 1] = rest;
    }
    return out;
}

/// 日本語(かな・漢字の UTF-8 の頭のバイト)を含むか
fn isJa(s: []const u8) bool {
    for (s) |b| if (b >= 0xe3 and b <= 0xe9) return true;
    return false;
}

/// UTF-8 の文字の途中で切らない
fn cut(s: []const u8, n: usize) []const u8 {
    if (s.len <= n) return s;
    var k = n;
    while (k > 0 and (s[k] & 0xc0) == 0x80) k -= 1;
    return s[0..k];
}

/// 集めた分を書く(要約・ロゴを付けて)
fn flush(a: std.mem.Allocator, s: *const Source, ps: []const Pend) !void {
    const sums = summarize(a, ps);
    for (ps, 0..) |p, i| {
        var lb: [600]u8 = undefined;
        const lg = if (intel.logo(p.title) orelse intel.logo(p.desc)) |slug| logoFile(slug, &lb) else "";
        try emitItem(a, s, .{ .cat = p.cat, .id = p.id, .sev = p.sev, .title = p.title, .url = p.url, .img = p.img, .clip = p.clip, .t = p.t, .geo = p.geo, .score = p.score, .sum = if (i < sums.len) sums[i] else "", .logo = lg });
    }
}

/// ロゴ(Simple Icons、CC0)を落とす。黒一色なので、暗い背景で見えるよう白で塗る形に書き換えて置く
fn logoFile(slug: []const u8, buf: []u8) []const u8 {
    const p = std.fmt.bufPrint(buf, "{s}/logo-{s}.svg", .{ cache_dir, slug }) catch return "";
    std.fs.cwd().access(p, .{}) catch {
        var ub: [160]u8 = undefined;
        const url = std.fmt.bufPrint(&ub, "https://cdn.jsdelivr.net/npm/simple-icons@15/icons/{s}.svg", .{slug}) catch return "";
        const svg = fetch(std.heap.page_allocator, url, 256 << 10) catch return "";
        defer std.heap.page_allocator.free(svg);
        const k = std.mem.indexOf(u8, svg, "<svg ") orelse return "";
        var tb: [620]u8 = undefined;
        const tmp = std.fmt.bufPrint(&tb, "{s}.part", .{p}) catch return "";
        {
            const f = std.fs.cwd().createFile(tmp, .{}) catch return "";
            defer f.close();
            f.writeAll(svg[0 .. k + 5]) catch return "";
            f.writeAll("fill=\"#ffffff\" ") catch return "";
            f.writeAll(svg[k + 5 ..]) catch return "";
        }
        std.fs.cwd().rename(tmp, p) catch return "";
    };
    return p;
}

fn newestFirst(_: void, x: intel.Item, y: intel.Item) bool {
    return x.date > y.date;
}

fn run(a: std.mem.Allocator, s: *Source) !void {
    switch (s.kind) {
        .rss, .youtube => {
            var ub: [160]u8 = undefined;
            const url = if (s.kind == .youtube) try std.fmt.bufPrint(&ub, "https://www.youtube.com/feeds/videos.xml?channel_id={s}", .{s.url}) else s.url;
            const xml = try fetch(a, url, 8 << 20);
            var items: [200]intel.Item = undefined;
            const n = intel.feedItems(xml, &items);
            std.mem.sort(intel.Item, items[0..n], {}, newestFirst);
            var clips: usize = 0;
            var ogs: usize = 0;
            var pend = std.ArrayList(Pend).init(a);
            // スクロールでたくさん見られるように、1 回に 40 件まで
            for (items[0..@min(n, 40)]) |it| try article(a, &pend, s, s.cat, it, if (it.date != 0) it.date else now, &ogs, &clips);
            try flush(a, s, pend.items);
        },
        .cnn => {
            const html = try fetch(a, s.url, 4 << 20);
            var items: [100]intel.Item = undefined;
            const lb = try a.alloc(u8, 32 << 10);
            const n = intel.cnnLite(html, &items, lb);
            var clips: usize = 0;
            var ogs: usize = 0;
            var pend = std.ArrayList(Pend).init(a);
            // 上ほど新しい。URL には日付しか無いので、最初の 1 周は並び順で時刻を付け、その後に初めて見たものは「今」
            const today = @divFloor(now, 86400) * 86400;
            for (items[0..@min(n, 60)], 0..) |it, i| {
                const t: i64 = if (!s.first) now else if (it.date >= today) now - @as(i64, @intCast(i)) * 300 else it.date + 12 * 3600;
                // 国際・経済・IT だけ(スポーツ・芸能などの日常のものは出さない)
                const cat = intel.cnnCat(it.link) orelse continue;
                try article(a, &pend, s, cat, it, t, &ogs, &clips);
            }
            try flush(a, s, pend.items);
        },
        .live => for (live_channels) |ch| {
            if (!have_ytdlp) return;
            var ub: [128]u8 = undefined;
            const url = try std.fmt.bufPrint(&ub, "https://www.youtube.com/channel/{s}/live", .{ch[1]});
            // 中継していなければ yt-dlp は失敗する(飛ばす)
            const r = @import("ame_lib").run.run(.{ .allocator = a, .argv = &.{ ytdlp, "-q", "--no-warnings", "--no-playlist", "--socket-timeout", "15", "--match-filter", "is_live", "-f", "b[height<=360]/bv*[height<=360]/w", "--print", "title", "--print", "webpage_url", "--print", "urls", url }, .max_output_bytes = 64 << 10 }) catch |e| {
                if (e == error.FileNotFound) have_ytdlp = false;
                continue;
            };
            if (r.term != .Exited or r.term.Exited != 0) continue;
            var lines = std.mem.splitScalar(u8, std.mem.trim(u8, r.stdout, "\n"), '\n');
            const title = lines.next() orelse continue;
            const page = lines.next() orelse continue;
            const stream = lines.next() orelse continue;
            if (!std.mem.startsWith(u8, stream, "https://")) continue;
            try line(a, .{ .k = "live", .src = ch[0], .cat = ch[2], .title = title, .url = page, .stream = stream });
        },
        .nvd => {
            var ub: [256]u8 = undefined;
            var d0: [32]u8 = undefined;
            var d1: [32]u8 = undefined;
            const url = try std.fmt.bufPrint(&ub, "https://services.nvd.nist.gov/rest/json/cves/2.0/?pubStartDate={s}&pubEndDate={s}&cvssV3Severity={s}", .{ iso(now - 86400, &d0), iso(now, &d1), s.url });
            const json = try fetch(a, url, 16 << 20);
            const cves = try intel.parseNvd(a, json);
            std.mem.sort(intel.Cve, cves, {}, struct {
                fn f(_: void, x: intel.Cve, y: intel.Cve) bool {
                    return x.published > y.published;
                }
            }.f);
            var pend = std.ArrayList(Pend).init(a);
            for (cves[0..@min(cves.len, 80)]) |cv| {
                if (!fresh(cv.id)) continue;
                var tb: [400]u8 = undefined;
                const link = try std.fmt.allocPrint(a, "https://nvd.nist.gov/vuln/detail/{s}", .{cv.id});
                const d = try a.dupe(u8, intel.clean(cv.desc, &tb));
                try pend.append(.{ .cat = s.cat, .id = cv.id, .sev = intel.cvssLevel(cv.score), .title = d, .desc = "", .url = link, .img = "", .clip = "", .t = cv.published, .geo = null, .score = cv.score });
            }
            try flush(a, s, pend.items);
        },
        .kev => {
            const json = try fetch(a, s.url, 16 << 20);
            const ks = try intel.parseKev(a, json, now - 14 * 86400);
            var pend = std.ArrayList(Pend).init(a);
            for (ks) |k| {
                const id = try std.fmt.allocPrint(a, "kev:{s}", .{k.id});
                if (!fresh(id)) continue;
                const title = try std.fmt.allocPrint(a, "悪用を確認: {s}", .{k.name});
                const desc = try std.fmt.allocPrint(a, "{s} {s} {s}", .{ k.vendor, k.product, k.id });
                const link = try std.fmt.allocPrint(a, "https://nvd.nist.gov/vuln/detail/{s}", .{k.id});
                // KEV に入るのは「もう攻撃に使われている」もの: いつも緊急。足された日は 0 時なので、2 日以内の分は今とする
                try pend.append(.{ .cat = s.cat, .id = id, .sev = 3, .title = title, .desc = desc, .url = link, .img = "", .clip = "", .t = if (k.added >= now - 2 * 86400) now else k.added, .geo = null, .score = 0 });
            }
            try flush(a, s, pend.items);
        },
        .spark => {
            var k: usize = 0;
            while (k < symbols.len) : (k += 12) {
                var qb: [512]u8 = undefined;
                var ql: usize = 0;
                for (symbols[k..@min(k + 12, symbols.len)], 0..) |sym, i| {
                    var eb: [32]u8 = undefined;
                    const e = urlEnc(sym[0], &eb);
                    ql += (std.fmt.bufPrint(qb[ql..], "{s}{s}", .{ if (i > 0) "," else "", e }) catch break).len;
                }
                var ub: [700]u8 = undefined;
                const url = try std.fmt.bufPrint(&ub, "https://query1.finance.yahoo.com/v8/finance/spark?symbols={s}&range=1d&interval=15m", .{qb[0..ql]});
                const json = fetch(a, url, 2 << 20) catch continue;
                const qs = intel.parseSpark(a, json) catch continue;
                // 表の順に書く(帯の並びがいつも同じになるように)
                for (symbols[k..@min(k + 12, symbols.len)]) |sym| for (qs) |q| if (std.mem.eql(u8, q.sym, sym[0])) {
                    try quote(a, s, sym, q);
                    break;
                };
            }
        },
        .front => {
            const json = try fetch(a, s.url, 16 << 20);
            const f = try intel.parseFront(a, json);
            // ame-shell の箱の大きさに合わせて切る(1 行が大きくなりすぎないように)
            var rl: usize = 0;
            var pts: usize = 0;
            while (rl < f.ring_len.len and pts + f.ring_len[rl] <= 6000) : (rl += 1) pts += f.ring_len[rl];
            try line(a, .{ .k = "front", .name = "ウクライナ", .src = "DeepStateMap", .rings = f.rings[0 .. pts * 2], .ring_len = f.ring_len[0..rl], .fill = f.fill[0..@min(f.fill.len, 4000)], .units = f.units[0..@min(f.units.len, 3 * 400)], .arrows = f.arrows[0..@min(f.arrows.len, 4 * 100)] });
        },
        .attacks => try attacks(a),
        .bsky => try bsky(a, s),
    }
}

/// Bluesky の投稿: 返信・再投稿は除き、重要そうなもの(重大な語・反応の多さ。intel.postLevel)だけ
fn bsky(a: std.mem.Allocator, s: *const Source) !void {
    const V = std.json.Value;
    var pend = std.ArrayList(Pend).init(a);
    for (bsky_accounts) |acc| {
        const url = try std.fmt.allocPrint(a, "https://public.api.bsky.app/xrpc/app.bsky.feed.getAuthorFeed?actor={s}&limit=12&filter=posts_no_replies", .{acc[0]});
        const js = fetch(a, url, 2 << 20) catch continue;
        const v = std.json.parseFromSliceLeaky(V, a, js, .{}) catch continue;
        const feed = (if (v == .object) v.object.get("feed") else null) orelse continue;
        if (feed != .array) continue;
        for (feed.array.items) |fi| {
            if (fi != .object or fi.object.get("reason") != null) continue; // 再投稿
            const post = fi.object.get("post") orelse continue;
            if (post != .object) continue;
            const rec = post.object.get("record") orelse continue;
            if (rec != .object) continue;
            const text = str(rec.object.get("text")) orelse continue;
            const t = intel.parseDate(str(rec.object.get("createdAt")) orelse "") orelse continue;
            if (t < now - 48 * 3600 or text.len < 20) continue;
            const likes = int(post.object.get("likeCount"));
            const reposts = int(post.object.get("repostCount"));
            const lv = intel.postLevel(text, likes, reposts);
            if (lv == 0) continue;
            const uri = str(post.object.get("uri")) orelse continue;
            if (!fresh(uri)) continue;
            const rkey = uri[(std.mem.lastIndexOfScalar(u8, uri, '/') orelse continue) + 1 ..];
            const author = post.object.get("author");
            const name = if (author) |au| (if (au == .object) str(au.object.get("displayName")) else null) else null;
            const link = try std.fmt.allocPrint(a, "https://bsky.app/profile/{s}/post/{s}", .{ acc[0], rkey });
            // 画像: 貼られた画像・動画の縮小画像・リンクカードの画像
            var img_url: []const u8 = "";
            if (post.object.get("embed")) |em| if (em == .object) {
                const media = if (em.object.get("media")) |m| m else em;
                if (media == .object) {
                    if (media.object.get("images")) |ims| if (ims == .array and ims.array.items.len > 0 and ims.array.items[0] == .object) {
                        img_url = str(ims.array.items[0].object.get("thumb")) orelse "";
                    };
                    if (img_url.len == 0) img_url = str(media.object.get("thumbnail")) orelse "";
                    if (img_url.len == 0) if (media.object.get("external")) |ex| if (ex == .object) {
                        img_url = str(ex.object.get("thumb")) orelse "";
                    };
                }
            };
            var pb: [600]u8 = undefined;
            const img = if (img_url.len > 0) try a.dupe(u8, download(img_url, ".jpg", &pb)) else "";
            const who = try std.fmt.allocPrint(a, "{s}: {s}", .{ name orelse acc[0], cut(text, 360) });
            try pend.append(.{ .cat = acc[1], .id = uri, .sev = lv, .title = who, .desc = "", .url = link, .img = img, .clip = "", .t = t, .geo = intel.locate(text), .score = 0 });
        }
    }
    try flush(a, s, pend.items);
}

fn str(v: ?std.json.Value) ?[]const u8 {
    const x = v orelse return null;
    return if (x == .string) x.string else null;
}

fn int(v: ?std.json.Value) u32 {
    const x = v orelse return 0;
    return if (x == .integer and x.integer > 0) @intCast(@min(x.integer, std.math.maxInt(u32))) else 0;
}

fn quote(a: std.mem.Allocator, s: *const Source, sym: [2][]const u8, q: intel.Quote) !void {
    // 点は 48 個まで(間引く)
    var sp: [48]f32 = undefined;
    const m = @min(q.spark.len, sp.len);
    for (0..m) |i| sp[i] = q.spark[i * q.spark.len / @max(m, 1)];
    try line(a, .{ .k = "quote", .sym = sym[0], .name = sym[1], .price = q.price, .chg = q.change_pct, .spark = sp[0..m] });
    // 大きく動いたら知らせる(その日・その段階で 1 回)。指数・為替・暗号資産だけ(個別株は動きが大きいので帯だけ)
    if (std.mem.indexOfScalar(u8, "^=-", sym[0][0]) == null and std.mem.indexOfAny(u8, sym[0], "=-") == null) return;
    const lv = intel.moveLevel(q.change_pct);
    if (lv < 2) return;
    var ib: [64]u8 = undefined;
    const id = try std.fmt.bufPrint(&ib, "mv:{s}:{d}:{d}", .{ sym[0], @divFloor(now, 86400), lv });
    if (!fresh(id)) return;
    var tb: [160]u8 = undefined;
    const title = try std.fmt.bufPrint(&tb, "{s} {d:.2}% {s}({d:.2})", .{ sym[1], @abs(q.change_pct), if (q.change_pct < 0) "下落" else "上昇", q.price });
    var eb: [32]u8 = undefined;
    var lb: [128]u8 = undefined;
    const link = try std.fmt.bufPrint(&lb, "https://finance.yahoo.com/quote/{s}", .{urlEnc(sym[0], &eb)});
    try emitItem(a, s, .{ .cat = "market", .id = id, .sev = lv, .title = title, .url = link, .t = now });
}

/// サイバー攻撃: DShield の攻撃元(上位 100)と前日の攻撃されたポート、Feodo Tracker の C2。場所は ip-api.com でまとめて引く
fn attacks(a: std.mem.Allocator) !void {
    const Src = struct { ip: []const u8, attacks: f32 = 0 };
    const C2 = struct { ip_address: []const u8, malware: []const u8 = "", last_online: ?[]const u8 = null };
    const srcs: []const Src = blk: {
        const js = fetch(a, "https://isc.sans.edu/api/sources/attacks/100?json", 2 << 20) catch break :blk &.{};
        break :blk std.json.parseFromSliceLeaky([]const Src, a, js, .{ .ignore_unknown_fields = true }) catch &.{};
    };
    const c2s: []const C2 = blk: {
        const js = fetch(a, "https://feodotracker.abuse.ch/downloads/ipblocklist.json", 2 << 20) catch break :blk &.{};
        break :blk std.json.parseFromSliceLeaky([]const C2, a, js, .{ .ignore_unknown_fields = true }) catch &.{};
    };
    var d: [32]u8 = undefined;
    var pu: [96]u8 = undefined;
    const ports: []const [2]u32 = blk: {
        const day = iso(now - 86400, &d)[0..10];
        const js = fetch(a, std.fmt.bufPrint(&pu, "https://isc.sans.edu/api/topports/records/10/{s}?json", .{day}) catch break :blk &.{}, 1 << 20) catch break :blk &.{};
        break :blk intel.parsePorts(a, js) catch &.{};
    };
    if (srcs.len == 0 and c2s.len == 0) return error.NoData;
    // ip-api.com の batch(100 件まで、HTTP のみ)。送るのは攻撃元・C2 の公開された IP だけ
    var ips = std.ArrayList([]const u8).init(a);
    for (srcs) |x| try ips.append(x.ip);
    for (c2s) |x| if (ips.items.len < 100) try ips.append(x.ip_address);
    const body = try std.json.stringifyAlloc(a, ips.items[0..@min(ips.items.len, 100)], .{});
    const r = try @import("ame_lib").run.run(.{ .allocator = a, .argv = &.{ "ame-yatagarasu", "-s", "-f", "--max-time", "30", "-A", UA, "-X", "POST", "-d", body, "http://ip-api.com/batch?fields=status,countryCode,lat,lon,query" }, .max_output_bytes = 1 << 20 });
    if (r.term != .Exited or r.term.Exited != 0) return error.FetchFailed;
    const Geo = struct { status: []const u8 = "", countryCode: []const u8 = "", lat: f32 = 0, lon: f32 = 0, query: []const u8 = "" };
    const geos = try std.json.parseFromSliceLeaky([]const Geo, a, r.stdout, .{ .ignore_unknown_fields = true });
    var sl = std.ArrayList(f32).init(a);
    var cc = std.ArrayList([]const u8).init(a);
    var c2l = std.ArrayList(f32).init(a);
    var c2m = std.ArrayList([]const u8).init(a);
    for (geos) |gq| {
        if (!std.mem.eql(u8, gq.status, "success")) continue;
        for (srcs) |x| if (std.mem.eql(u8, x.ip, gq.query)) {
            try sl.appendSlice(&.{ gq.lat, gq.lon, x.attacks });
            try cc.append(gq.countryCode);
            break;
        };
        for (c2s) |x| if (std.mem.eql(u8, x.ip_address, gq.query)) {
            try c2l.appendSlice(&.{ gq.lat, gq.lon });
            try c2m.append(x.malware);
            break;
        };
    }
    var pl = std.ArrayList(u32).init(a);
    for (ports) |p| try pl.appendSlice(&p);
    try line(a, .{ .k = "attacks", .srcs = sl.items, .cc = cc.items, .ports = pl.items, .c2 = c2l.items, .c2m = c2m.items });
}

/// 初めて見る ID か(覚える)
fn fresh(id: []const u8) bool {
    const r = seen.getOrPut(std.hash.Wyhash.hash(0, id)) catch return false;
    return !r.found_existing;
}

const Out = struct { cat: []const u8, id: []const u8, sev: u8, title: []const u8, url: []const u8, img: []const u8 = "", clip: []const u8 = "", t: i64, geo: ?intel.Geo = null, score: f32 = 0, sum: []const u8 = "", logo: []const u8 = "" };

fn emitItem(a: std.mem.Allocator, s: *const Source, o: Out) !void {
    const is_new = !s.first and o.t > now - 6 * 3600;
    try line(a, .{ .k = "item", .id = o.id, .cat = o.cat, .src = s.name, .sev = o.sev, .title = o.title, .url = o.url, .img = o.img, .clip = o.clip, .t = o.t, .geo = o.geo != null, .lat = if (o.geo) |p| p.lat else 0, .lon = if (o.geo) |p| p.lon else 0, .score = o.score, .cred = s.cred, .new = is_new, .live = intel.isLive(o.title), .sum = o.sum, .logo = o.logo });
}

fn line(a: std.mem.Allocator, v: anytype) !void {
    var out = std.ArrayList(u8).init(a);
    try std.json.stringify(v, .{}, out.writer());
    try out.append('\n');
    // 親がいなくなっていたら終わる
    std.io.getStdOut().writeAll(out.items) catch std.process.exit(0);
}

fn fetch(a: std.mem.Allocator, url: []const u8, max: usize) ![]u8 {
    return get(a, url, max, false);
}

/// cut = 長すぎたら、失敗にせず max までを返す
fn get(a: std.mem.Allocator, url: []const u8, max: usize, cut_long: bool) ![]u8 {
    if (!@import("ame_lib").http.ok(url)) return error.BadUrl;
    const r = try @import("ame_lib").run.run(.{ .allocator = a, .argv = &.{ "ame-yatagarasu", "-s", "-L", "-f", "--compressed", "--max-time", "40", "-A", UA, url }, .max_output_bytes = max, .cut = cut_long });
    a.free(r.stderr);
    errdefer a.free(r.stdout);
    if (r.term != .Exited or r.term.Exited != 0) return error.FetchFailed;
    return r.stdout;
}

/// キャッシュの名前(URL のハッシュ + 拡張子)
fn cachePath(key: []const u8, ext: []const u8, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "{s}/{x:0>16}{s}", .{ cache_dir, std.hash.Wyhash.hash(0, key), ext }) catch "";
}

/// 画像をキャッシュへ落とす(もうあればそれ)。取れなければ ""。途中のファイルを読まれないよう、落としてから名前を変える
fn download(url: []const u8, ext: []const u8, buf: []u8) []const u8 {
    if (!@import("ame_lib").http.ok(url)) return "";
    const p = cachePath(url, ext, buf);
    if (p.len == 0) return "";
    std.fs.cwd().access(p, .{}) catch {
        var tb: [620]u8 = undefined;
        const tmp = std.fmt.bufPrint(&tb, "{s}.part", .{p}) catch return "";
        var ar = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer ar.deinit();
        const r = @import("ame_lib").run.run(.{ .allocator = ar.allocator(), .argv = &.{ "ame-yatagarasu", "-s", "-L", "-f", "--max-time", "20", "--max-filesize", "4000000", "-A", UA, "-o", tmp, url } }) catch return "";
        if (r.term != .Exited or r.term.Exited != 0) {
            std.fs.cwd().deleteFile(tmp) catch {};
            return "";
        }
        std.fs.cwd().rename(tmp, p) catch return "";
    };
    return p;
}

/// YouTube の動画の先頭 45 秒を 360p 以下で落とす(映像だけ。生配信は飛ばす)。yt-dlp が無ければ ""
fn ytClip(vid: []const u8, buf: []u8) []const u8 {
    if (!have_ytdlp) return "";
    const p = cachePath(vid, ".mp4", buf);
    if (p.len == 0) return "";
    std.fs.cwd().access(p, .{}) catch {
        var tb: [620]u8 = undefined;
        const tmp = std.fmt.bufPrint(&tb, "{s}.dl.mp4", .{p[0 .. p.len - 4]}) catch return "";
        var ub: [96]u8 = undefined;
        const url = std.fmt.bufPrint(&ub, "https://www.youtube.com/watch?v={s}", .{vid}) catch return "";
        var ar = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer ar.deinit();
        const r = @import("ame_lib").run.run(.{ .allocator = ar.allocator(), .argv = &.{ ytdlp, "-q", "--no-warnings", "--no-playlist", "--no-part", "--socket-timeout", "15", "--match-filter", "!is_live & aspect_ratio>1", "-f", "bv*[height<=360][ext=mp4]/b[height<=360]/wv*", "--download-sections", "*0-45", "-o", tmp, url } }) catch |e| {
            if (e == error.FileNotFound) have_ytdlp = false;
            return "";
        };
        if (r.term != .Exited or r.term.Exited != 0) {
            std.fs.cwd().deleteFile(tmp) catch {};
            return "";
        }
        // 生配信で飛ばしたときは何もできない
        std.fs.cwd().rename(tmp, p) catch return "";
    };
    return p;
}

/// 2 日より前に落としたものを消す(起動のとき)
fn prune() void {
    var d = std.fs.cwd().openDir(cache_dir, .{ .iterate = true }) catch return;
    defer d.close();
    var it = d.iterate();
    const limit: i128 = (std.time.timestamp() - 2 * 86400) * std.time.ns_per_s;
    while (it.next() catch null) |e| {
        if (e.kind != .file) continue;
        const st = d.statFile(e.name) catch continue;
        if (st.mtime < limit) d.deleteFile(e.name) catch {};
    }
}

fn iso(t: i64, buf: []u8) []const u8 {
    const es = std.time.epoch.EpochSeconds{ .secs = @intCast(t) };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.000Z", .{ yd.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute() }) catch "";
}

fn urlEnc(s: []const u8, buf: []u8) []const u8 {
    var n: usize = 0;
    for (s) |ch| {
        if (n + 3 > buf.len) break;
        if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '.' or ch == '_') {
            buf[n] = ch;
            n += 1;
        } else {
            _ = std.fmt.bufPrint(buf[n..], "%{X:0>2}", .{ch}) catch break;
            n += 3;
        }
    }
    return buf[0..n];
}
