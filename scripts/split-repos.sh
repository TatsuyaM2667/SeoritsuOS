#!/bin/sh
# 小さな道具(src/cmd/)を、それぞれ単独でビルドできるリポジトリとして切り出して push する。
# 正本は ame-shell(全部入り)。道具のリポジトリは ame-shell から生成するだけなので、直すときは ame-shell を直してから
# これを実行し直す(同期の commit には元の ame-shell の commit を書く)。
#
#   sh scripts/split-repos.sh [--dry-run] [道具の名前 ...]
#     --dry-run  作ってビルド・テストするだけ(push しない。作ったものは表示する場所に残る)
#   GitHub のリポジトリが無ければ gh で作る(公開)。要るもの: git, gh(ログイン済み), zig 0.13, odin
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
. "$ROOT/scripts/components.sh"
# Zig は 0.13(ame-shell と同じ)。ame-shell の install.sh が入れる場所にあればそれを使う
ZIG013=$HOME/.cache/ame-shell/toolchain/zig-linux-x86_64-0.13.0/zig
if [ -z "${ZIG:-}" ]; then
	if [ -x "$ZIG013" ]; then ZIG=$ZIG013; else ZIG=zig; fi
fi
DRY=0
if [ "${1:-}" = "--dry-run" ]; then DRY=1; shift; fi

REV=$(git -C "$ROOT" rev-parse --short HEAD)
if [ -n "$(git -C "$ROOT" status --porcelain -- src/cmd src/lib odin anim)" ]; then
	echo "src/cmd・src/lib・odin・anim に commit していない変更があります。先に commit してください" >&2
	exit 1
fi
WORK=$(mktemp -d "${TMPDIR:-/tmp}/ame-split.XXXXXX")
[ "$DRY" = 1 ] || trap 'rm -rf "${WORK:?}"' EXIT

gen_build() { # $1 = 名前 $2 = ほかに要るもの
	x_dep=""
	x_exe=""
	x_test=""
	case "$2" in
	dbus)
		x_exe='
    exe.linkSystemLibrary("dbus-1");'
		x_test='
    t_main.linkSystemLibrary("dbus-1");'
		;;
	ssl)
		x_exe='
    exe.linkSystemLibrary("ssl");
    exe.linkSystemLibrary("crypto");'
		x_test='
    t_main.linkSystemLibrary("ssl");
    t_main.linkSystemLibrary("crypto");'
		;;
	ame-hand)
		x_dep='
    const hand = b.dependency("ame_hand", .{ .target = target, .optimize = optimize });'
		x_exe='
    exe.root_module.addImport("ame-hand", hand.module("ame-hand"));'
		x_test='
    t_main.root_module.addImport("ame-hand", hand.module("ame-hand"));'
		;;
	esac
	cat <<EOF
// SeoritsuOS(https://github.com/$OWNER/SeoritsuOS)の src/cmd/$1.zig から生成。直すときは SeoritsuOS の方を直す
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // ほかの Zig のプロジェクトからは b.dependency("$1", …).module("$1") で読める
    const lib = b.addModule("$1", .{ .root_source_file = b.path("src/lib/lib.zig") });$x_dep

    const exe = b.addExecutable(.{ .name = "$1", .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize });
    exe.root_module.addImport("ame_lib", lib);
    exe.linkLibC();$x_exe
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    if (b.args) |a| run.addArgs(a);
    b.step("run", "$1 を実行する").dependOn(&run.step);

    const t_main = b.addTest(.{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize });
    t_main.root_module.addImport("ame_lib", lib);
    t_main.linkLibC();$x_test
    const t_lib = b.addTest(.{ .root_source_file = b.path("src/lib/lib.zig"), .target = target, .optimize = optimize });
    t_lib.linkLibC();
    const ts = b.step("test", "テスト");
    ts.dependOn(&b.addRunArtifact(t_main).step);
    ts.dependOn(&b.addRunArtifact(t_lib).step);
}
EOF
}

# copy_siblings <道具の .zig> <写し先>: 道具が import する src/cmd の共通のファイル(sysbus.zig・pam.zig など)を写す
copy_siblings() {
	for m in $(grep -o '@import("[a-z0-9_]*\.zig")' "$1" | sed 's/.*("\(.*\)")/\1/'); do
		if [ -f "$ROOT/src/cmd/$m" ] && [ ! -f "$2/$m" ]; then
			cp "$ROOT/src/cmd/$m" "$2/$m"
			copy_siblings "$ROOT/src/cmd/$m" "$2" # 共通のファイルが、さらに使うもの
		fi
	done
	return 0
}

gen_build_wayland() { # $1 = 名前 $2 = wayland / wayland-xkb $3 = プロトコルの XML("…", の並び)
	x_link='
    exe.linkSystemLibrary("wayland-client");'
	[ "$2" = wayland-xkb ] && x_link="$x_link
    exe.linkSystemLibrary(\"xkbcommon\");"
	exe=$1
	x_extra=""
	# ame-clip は ame-copy として入れ、同じものを ame-paste の名前でも入れる(呼ばれた名前で動きを変える)
	if [ "$1" = ame-clip ]; then
		exe=ame-copy
		x_extra='
            b.getInstallStep().dependOn(&b.addInstallBinFile(exe.getEmittedBin(), "ame-paste").step);'
	fi
	cat <<EOF
// SeoritsuOS(https://github.com/$OWNER/SeoritsuOS)の src/cmd/$1.zig から生成。直すときは SeoritsuOS の方を直す
const std = @import("std");

const protocols = [_][]const u8{$3 };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // プロトコルの XML から C のヘッダと glue を作り、1 つのフォルダに集める
    const gen = b.addWriteFiles();
    var proto_c = std.ArrayList(std.Build.LazyPath).init(b.allocator);
    for (protocols) |xml| {
        const base = std.fs.path.stem(xml);
        const hdr = b.addSystemCommand(&.{ "wayland-scanner", "client-header" });
        hdr.addFileArg(b.path(xml));
        _ = gen.addCopyFile(hdr.addOutputFileArg(b.fmt("{s}-client-protocol.h", .{base})), b.fmt("{s}-client-protocol.h", .{base}));
        const code = b.addSystemCommand(&.{ "wayland-scanner", "private-code" });
        code.addFileArg(b.path(xml));
        proto_c.append(code.addOutputFileArg(b.fmt("{s}-protocol.c", .{base}))) catch @panic("oom");
    }
    for ([_]bool{ false, true }) |is_test| {
        const exe = if (is_test)
            b.addTest(.{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize })
        else
            b.addExecutable(.{ .name = "$exe", .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize });
        exe.linkLibC();
        exe.addIncludePath(gen.getDirectory());
        for (proto_c.items) |f| exe.addCSourceFile(.{ .file = f, .flags = &.{"-std=c11"} });$x_link
        if (is_test) {
            b.step("test", "テスト").dependOn(&b.addRunArtifact(exe).step);
        } else {
            b.installArtifact(exe);$x_extra
        }
    }
}
EOF
}

gen_zon() { # $1 = 名前 $2 = ほかに要るもの
	deps=".{}"
	# 手の認識(ame-hand)は ame-shell と同じ版を使う
	if [ "$2" = ame-hand ]; then
		deps=".{
$(awk '/\.ame_hand = \.\{/,/\},/' "$ROOT/build.zig.zon")
    }"
	fi
	cat <<EOF
.{
    .name = "$1",
    .version = "0.1.0",
    .minimum_zig_version = "0.13.0",
    .dependencies = $deps,
    .paths = .{ "build.zig", "build.zig.zon", "src", "LICENSE", "README.md" },
}
EOF
}

gen_lib() { # $@ = 部品
	echo "// ame-shell の src/lib から、この道具が使う部品だけを持ってきたもの(生成。直すときは ame-shell の方を直す)"
	for m in "$@"; do echo "pub const $m = @import(\"$m.zig\");"; done
	echo
	echo "test {"
	for m in "$@"; do echo "    _ = $m;"; done
	echo "}"
}

gen_readme() { # $1 名前 $2 説明 $3 実行に要るもの $4 作るときに要るもの $5 元のファイル $6 使う部品(wayland はプロトコル)
	case "$4" in
	odin) build="sh build.sh"; tests="odin test ."; bin="./$1" ;;
	*) build="zig build -Doptimize=ReleaseSafe"; tests="zig build test"; bin="zig-out/bin/$1" ;;
	esac
	[ "$1" = ame-clip ] && bin="zig-out/bin/ame-copy・ame-paste"
	case "$4" in
	odin) tool="Odin dev-2026-11a 以降(libpulse などは実行時に読むので、開発用のパッケージは要らない)"; pkgs="" ;;
	*) tool="Zig 0.13" ;;
	esac
	case "$4" in
	dbus) pkgs="Debian・Ubuntu: libdbus-1-dev pkgconf / Fedora: dbus-devel / Alpine: dbus-dev pkgconf / FreeBSD: dbus pkgconf" ;;
	ssl) pkgs="Debian・Ubuntu: libssl-dev pkgconf / Fedora: openssl-devel / Alpine: openssl-dev pkgconf / FreeBSD: 要らない(ベースにある)" ;;
	wayland) pkgs="Debian・Ubuntu: libwayland-dev pkgconf / Fedora: wayland-devel / Alpine: wayland-dev pkgconf / FreeBSD: wayland pkgconf" ;;
	wayland-xkb) pkgs="Debian・Ubuntu: libwayland-dev libxkbcommon-dev pkgconf / Fedora: wayland-devel libxkbcommon-devel / Alpine: wayland-dev libxkbcommon-dev pkgconf / FreeBSD: wayland libxkbcommon pkgconf" ;;
	ame-hand) pkgs="要らない(手の認識の ame-hand は、初回に zig が取ってくる)" ;;
	*) pkgs="" ;;
	esac
	cat <<EOF
# $1

$(en_desc "$1").

$2。

- 動くところ: $(runs_on "$1" "$6")
- 1 つのことだけをして、標準入出力でやりとりします(Unix の考え方)。どのデスクトップ・スクリプト・バーからも使えます。[SeoritsuOS](https://github.com/$OWNER/SeoritsuOS)(旧名 ame-shell)から切り出したもので、SeoritsuOS は要りません。

## 使い方

\`\`\`text
$(sed -n '/^\/\//!q; s|^// \{0,1\}||p' "$5")
\`\`\`

## 入れ方

Arch Linux(AUR):

\`\`\`sh
yay -S $1-git
\`\`\`

ほかの OS(ソースから):

\`\`\`sh
git clone https://github.com/$OWNER/$1.git && cd $1
$build   # $bin
$tests
EOF
	if [ "$4" = odin ]; then
		echo "install -Dm755 $1 ~/.local/bin/$1   # FreeBSD では install -m755"
	else
		echo "zig build -Doptimize=ReleaseSafe --prefix ~/.local   # ~/.local/bin に入れる"
	fi
	cat <<EOF
\`\`\`

- 作るのに要るもの: $tool
EOF
	[ -z "$pkgs" ] || echo "- 開発用のパッケージ: $pkgs"
	case "$3" in
	"") ;;
	curl) echo "- 実行に要るもの: \`curl\`(または [ame-yatagarasu](https://github.com/$OWNER/ame-yatagarasu)。両方あれば ame-yatagarasu を使う)" ;;
	bluetoothctl) echo "- 実行に要るもの: \`bluetoothctl\`(BlueZ)" ;;
	ame-yatagarasu) echo "- 実行に要るもの: [ame-yatagarasu](https://github.com/$OWNER/ame-yatagarasu)(WebSocket を使うので、curl では代われない)" ;;
	*) echo "- 実行に要るもの: \`$(echo "$3" | sed 's/ /`・`/g')\`" ;;
	esac
	if [ "$4" != odin ]; then
		cat <<EOF

## 部品として組み込む

コマンドとして呼ぶほかに、Zig 0.13 のプロジェクトの依存に入れて、一緒に作れます。

\`\`\`sh
zig fetch --save git+https://github.com/$OWNER/$1
\`\`\`

\`\`\`zig
const dep = b.dependency("$1", .{ .target = target, .optimize = optimize });
b.installArtifact(dep.artifact("$([ "$1" = ame-clip ] && echo ame-copy || echo "$1")")); // コマンドを自分のものと一緒に入れる
EOF
		case "$4" in
		wayland*) ;;
		*) [ -z "$6" ] || echo "exe.root_module.addImport(\"$1\", dep.module(\"$1\")); // 中の部品($(echo "$6" | sed 's/ /・/g'))を @import(\"$1\") で使う" ;;
		esac
		echo '```'
	fi
	cat <<EOF

## このリポジトリについて

正本は SeoritsuOS の \`${5#"$ROOT"/}\` です。このリポジトリは \`scripts/split-repos.sh\` が生成して同期しています。直したいところがあれば SeoritsuOS の方へお願いします。

ライセンス: GPL-3.0(SeoritsuOS と同じ)
EOF
}

echo "$COMPONENTS" | while IFS='|' read -r name mods needs extra desc; do
	if [ $# -gt 0 ]; then
		want=0
		for x in "$@"; do [ "$x" = "$name" ] && want=1; done
		[ "$want" = 1 ] || continue
	fi
	echo "== $name"
	dir="$WORK/$name"
	url="https://github.com/$OWNER/$name.git"
	exists=0
	if gh repo view "$OWNER/$name" >/dev/null 2>&1; then exists=1; fi
	if [ "$exists" = 1 ]; then
		git clone -q "$url" "$dir"
		# 生成するものは全部作り直す(.git 以外を消す)
		find "$dir" -mindepth 1 -maxdepth 1 ! -name .git -exec rm -rf {} +
	else
		mkdir -p "$dir"
		git -C "$dir" init -q -b master
	fi
	if [ -d "$ROOT/odin/$name" ]; then
		# Odin の道具(odin/<名前>/)。使う部品(fft など)は anim/ から anim/ へ写し、import の場所を直す
		cp "$ROOT/odin/$name"/*.odin "$dir/"
		if [ -n "$mods" ]; then
			mkdir -p "$dir/anim"
			for m in $mods; do cp "$ROOT/anim/$m.odin" "$dir/anim/$m.odin"; done
			sed 's|import anim "../../anim"|import anim "anim"|' "$dir/main.odin" > "$dir/main.odin.tmp" && mv "$dir/main.odin.tmp" "$dir/main.odin"
		fi
		printf '#!/bin/sh\n# %s をビルドする(POSIX sh。Odin dev-2026-11a 以降)\nset -eu\ncd "$(dirname "$0")"\nexec odin build . -out:%s -o:speed "$@"\n' "$name" "$name" > "$dir/build.sh"
		chmod +x "$dir/build.sh"
		gen_readme "$name" "$desc" "$needs" odin "$ROOT/odin/$name/main.odin" "$mods" > "$dir/README.md"
		printf '%s\n' "$name" > "$dir/.gitignore"
		check="sh build.sh && odin test . -define:ODIN_TEST_LOG_LEVEL=warning"
		clean="$name"
	elif [ "$extra" = wayland ] || [ "$extra" = wayland-xkb ]; then
		# Wayland の道具: 使うプロトコルの XML を写し、ビルドのときに wayland-scanner で C にする(部品の欄 = プロトコル)
		src="$ROOT/src/cmd/$name.zig"
		[ "$name" = ame-clip ] || [ -f "$src" ] || { echo "$name: $src がありません" >&2; exit 1; }
		mkdir -p "$dir/src" "$dir/protocol"
		cp "$src" "$dir/src/main.zig"
		copy_siblings "$src" "$dir/src"
		plist=""
		for m in $mods; do cp "$ROOT/protocol/$m.xml" "$dir/protocol/$m.xml"; plist="$plist \"protocol/$m.xml\","; done
		gen_build_wayland "$name" "$extra" "$plist" > "$dir/build.zig"
		gen_zon "$name" "" > "$dir/build.zig.zon"
		sed 's/"build.zig", "build.zig.zon", "src",/"build.zig", "build.zig.zon", "src", "protocol",/' "$dir/build.zig.zon" > "$dir/zon.tmp" && mv "$dir/zon.tmp" "$dir/build.zig.zon"
		gen_readme "$name" "$desc" "$needs" "$extra" "$src" "$mods" > "$dir/README.md"
		printf '.zig-cache/\nzig-out/\n' > "$dir/.gitignore"
		check='"$ZIG" build && "$ZIG" build test'
		clean=".zig-cache zig-out"
	else
		mkdir -p "$dir/src/lib"
		cp "$ROOT/src/cmd/$name.zig" "$dir/src/main.zig"
		copy_siblings "$ROOT/src/cmd/$name.zig" "$dir/src"
		# shellcheck disable=SC2086
		for m in $mods; do cp "$ROOT/src/lib/$m.zig" "$dir/src/lib/$m.zig"; done
		# shellcheck disable=SC2086
		gen_lib $mods > "$dir/src/lib/lib.zig"
		gen_build "$name" "$extra" > "$dir/build.zig"
		gen_zon "$name" "$extra" > "$dir/build.zig.zon"
		gen_readme "$name" "$desc" "$needs" "$extra" "$ROOT/src/cmd/$name.zig" "$mods" > "$dir/README.md"
		printf '.zig-cache/\nzig-out/\n' > "$dir/.gitignore"
		check='"$ZIG" build && "$ZIG" build test'
		clean=".zig-cache zig-out"
	fi
	cp "$ROOT/LICENSE" "$dir/LICENSE"

	# 単独でビルド・テストできることを確かめてから
	(cd "$dir" && eval "$check") || { echo "$name: ビルドかテストに失敗しました" >&2; exit 1; }
	for x in $clean; do rm -rf "${dir:?}/$x"; done

	git -C "$dir" add -A
	if git -C "$dir" diff --cached --quiet; then
		echo "$name: 変更なし"
		continue
	fi
	git -C "$dir" commit -q -m "ame-shell $REV と同期"
	if [ "$DRY" = 1 ]; then
		echo "$name: $dir に作りました(--dry-run なので push しません)"
		continue
	fi
	if [ "$exists" = 0 ]; then
		gh repo create "$OWNER/$name" --public --description "$desc(SeoritsuOS から切り出し)" --source "$dir" --push
	else
		git -C "$dir" push -q origin HEAD:master
	fi
	echo "$name: https://github.com/$OWNER/$name"
done
