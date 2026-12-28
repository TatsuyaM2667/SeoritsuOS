# components.sh: 単独のリポジトリに切り出す道具の表。POSIX sh。
# scripts/split-repos.sh(GitHub)と scripts/aur-publish.sh(AUR)が「. components.sh」で読む。
OWNER=TatsuyaM2667

# 名前|使う部品(src/lib のファイル名。wayland はプロトコル)|実行に要るもの|作るときに要るもの|説明
#   作るときに要るもの: dbus = libdbus / ssl = OpenSSL / ame-hand = 手の認識 / wayland・wayland-xkb = Wayland(と xkbcommon)
COMPONENTS='ame-lyrics|lrc http run|curl||曲の同期歌詞(LRC)を探す小さなコマンド(LRCLIB・NetEase・Kugou、キャッシュつき)
ame-ai|ai mcp paths http|curl||いろいろな会社の AI と標準入出力で話す小さなコマンド(MCP のツール呼び出しつき)
ame-agent|agentfmt|||コーディング CLI(Claude Code・Gemini・Codex・OpenCode・Kimi)の出力を共通の JSON の行に直すフィルタ
ame-config|config beat claudehooks|||ame-shell の設定ファイル(config.ame)の文法と値を確かめる小さなコマンド
ame-weather|weather http run|curl||今の天気を wttr.in から取ってくる小さなコマンド(文字 / JSON)
ame-airpods|aap run|bluetoothctl||AirPods の頭の動き・電池を Bluetooth(AAP)で読む小さなコマンド(Linux)
ame-handtrack|http|curl|ame-hand|カメラに映った手の形と位置・関節 21 点を JSON の行で流し続ける小さなコマンド(Linux)
ame-keyring|secretstore||dbus|鍵束(org.freedesktop.secrets)。アプリが API キー・パスワードをしまう Secret Service(gnome-keyring の代わり)
amaterasu|paths||dbus|画面の明るさを読む・変える・覚えて戻す小さなコマンド(brightnessctl の代わり。root なしで logind 経由)
ame-tajikara|paths||dbus|電源プロファイル(省電力・バランス・高性能)を読む・変える小さなコマンド(powerprofilesctl の代わり)
ame-uzume||libpulse||音量を読む・変える・消音・見張る・出力先を選ぶ小さなコマンド(Odin。wpctl・pactl の代わり)
ame-hamon|fft|libpulse-simple||今鳴っている音のスペクトラムを 1 行ずつ流す小さなコマンド(Odin。cava の代わり)
ame-yatagarasu|||ssl|URL の中身を取ってくる小さなコマンド(curl の代わり。curl と同じオプションを読む。暗号は OpenSSL)
ame-clip|ext-data-control-v1||wayland|Wayland のクリップボードに入れる・出す小さなコマンド ame-copy / ame-paste(wl-copy・wl-paste の代わり)
ame-rec|ext-foreign-toplevel-list-v1 ext-image-capture-source-v1 ext-image-copy-capture-v1|ffmpeg|wayland|画面を動画に録る小さなコマンド(wf-recorder の代わり)
ame-iwato|ext-session-lock-v1|libpam|wayland-xkb|画面をロックする小さなコマンド(swaylock の代わり。名前は天岩戸から)
ame-headset|nothing soundcore btaudio aap run|pipewire wireplumber bluetoothctl||ヘッドホン・イヤホンの設定(ノイズ制御・イコライザ・LDAC などのコーデック・電池)を読む・変える小さなコマンド(Nothing / CMF・Soundcore Liberty 4 NC・AirPods。Linux)
ame-smooth|run|pipewire rtkit|dbus|動いている PipeWire を、音が途切れにくいように整える小さなコマンド(優先処理・処理の長さの下限。再起動しない。Linux)
ame-portal|portal|||今の回線が、ブラウザでのログインを求めているか(フリー Wi-Fi など)を確かめる小さなコマンド
ame-cal|ical http|curl|dbus|カレンダー(CalDAV。Google・iCloud・Nextcloud・ics)の予定を取ってくる・書き込む小さなコマンド
ame-hazard|hazard weather run|ame-yatagarasu||世界の自然災害(緊急地震速報・地震・津波・噴火など)を JSON の行で流し続ける小さなコマンド
ame-track|track http run|curl||航空機と船の今の位置を JSON の行で流し続ける小さなコマンド'

# 英語の説明(AUR の pkgdesc と README の 1 行目)
en_desc() {
	case "$1" in
	ame-lyrics) echo "Find time-synced lyrics (LRC) from LRCLIB, NetEase and Kugou, with a cache" ;;
	ame-ai) echo "Talk to AI providers over stdin/stdout, with MCP tool calls" ;;
	ame-agent) echo "Filter that turns the output of coding CLIs into one common JSON-lines format" ;;
	ame-config) echo "Checker for ame-shell configuration files (config.ame)" ;;
	ame-weather) echo "Print the current weather from wttr.in as text or JSON" ;;
	ame-airpods) echo "Read AirPods head gestures and battery level over Bluetooth as JSON lines" ;;
	ame-handtrack) echo "Stream hand gestures and 21 hand landmarks from a camera as JSON lines" ;;
	ame-keyring) echo "Small Secret Service (org.freedesktop.secrets) provider" ;;
	amaterasu) echo "Read, set, save and restore screen brightness without root (via logind)" ;;
	ame-tajikara) echo "Read and set the power profile from the command line" ;;
	ame-uzume) echo "Read, set, mute and watch the volume, and choose audio outputs (PulseAudio/PipeWire)" ;;
	ame-hamon) echo "Stream the spectrum of the playing audio, one line per frame" ;;
	ame-yatagarasu) echo "Small curl-compatible URL fetcher that uses OpenSSL" ;;
	ame-clip) echo "Wayland clipboard commands: ame-copy and ame-paste" ;;
	ame-rec) echo "Wayland screen recorder to video or GIF (ext-image-copy-capture-v1)" ;;
	ame-iwato) echo "Small Wayland screen locker (ext-session-lock-v1)" ;;
	ame-headset) echo "Read and change headphone settings: ANC, EQ, LDAC and codecs, battery (Nothing/CMF, AirPods)" ;;
	ame-smooth) echo "Reduce audio dropouts by tuning a running PipeWire (realtime priority, minimum quantum)" ;;
	ame-portal) echo "Detect captive portals (public Wi-Fi login pages) and print or open the login URL" ;;
	ame-cal) echo "CalDAV calendar client for the command line (Google, iCloud, Nextcloud, ics)" ;;
	ame-hazard) echo "Stream natural disasters as JSON lines (Japanese early warnings, USGS, GDACS, EONET)" ;;
	ame-track) echo "Stream live aircraft and ship positions as JSON lines" ;;
	esac
}

# 動く OS(README に書く)
runs_on() {
	case "$1" in
	ame-lyrics | ame-ai | ame-agent | ame-config | ame-weather | ame-yatagarasu | ame-portal | ame-hazard | ame-track) echo "Linux(glibc / musl)・FreeBSD・macOS" ;;
	ame-keyring | ame-cal) echo "D-Bus のある Linux(glibc / musl)・FreeBSD" ;;
	ame-uzume | ame-hamon) echo "PulseAudio か PipeWire(pipewire-pulse)のある Linux・FreeBSD" ;;
	ame-clip | ame-rec | ame-iwato) echo "Linux・FreeBSD の Wayland。要るプロトコル: $2" ;;
	*) echo "Linux(glibc / musl)" ;;
	esac
}
