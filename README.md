# SeoritsuOS

[River](https://isaacfreund.com/software/river/)(Wayland コンポジタ)の上で動く、アニメーション重視のガラス調デスクトップシェル。
旧名は ame-shell(雨)です。コマンド名(`ame-shell`・`ame-ctl`・`ame-*` の道具)は、入れてある環境を壊さないよう、そのままにしています。リポジトリは SeoritsuOS に変えました(古い ame-shell の URL は GitHub が転送します)。
caelestia-shell・end-4・ilyamiro の雰囲気を目指しつつ、Quickshell / QML / Qt / Python / C++ を使わず **Zig・Odin・C・WebAssembly** だけで書いています。
Chimera Linux(musl + dinit)向け。SDDM から選べるセッションつき。

![SeoritsuOS のデスクトップ](docs/screenshots/hero.webp)

| | |
|---|---|
| ![ダッシュボード](docs/screenshots/dashboard.webp) | ![メディアと同期歌詞](docs/screenshots/media.webp) |
| ![パフォーマンス](docs/screenshots/performance.webp) | ![ワークスペースとアプリ](docs/screenshots/workspaces.webp) |
| ![ランチャー](docs/screenshots/launcher.webp) | ![壁紙ピッカー](docs/screenshots/wallpaper-picker.webp) |
| ![壁紙から作る配色](docs/screenshots/theme-from-wallpaper.webp) | ![ロック画面](docs/screenshots/lock.webp) |

動いているところ(どれも実際に動かして録画したもの):

| 起動アニメ「映る波紋」 | ロックと解除(Super+L) |
|---|---|
| ![起動アニメ](docs/screenshots/anim-intro.webp) | ![ロックと解除](docs/screenshots/anim-lock.webp) |
| **終了「雨を巻き戻す」** | **作戦空間への裏返り(Super+O)** |
| ![終了のアニメ](docs/screenshots/anim-leave.webp) | ![作戦空間](docs/screenshots/anim-ops.webp) |

## 特徴

### 画面のふちから生えるドロワー(caelestia 風)
画面を細い枠が囲み、左に縦バー。枠の縁にカーソルを乗せると、そこからドロワーが「ニョキッ」と生えてきます(枠とドロワーは 1 つの SDF シェーダで smooth-min 融合しているので、付け根に丸みのある首ができる)。

| メディア | ランチャー |
|---|---|
| ![回るレコードと同期歌詞](docs/screenshots/anim-media.webp) | ![打つたびに並び替わる](docs/screenshots/anim-launcher.webp) |

- **上: ダッシュボード** — 4 つのタブ
  - ダッシュボード: 天気・機種/CPU/GPU 名・ユーザーの写真(クリックで選べる)・カレンダー・メディア・**予定**(Google・iCloud のカレンダーをまとめて。予定のある日に点が付き、日を押すとその日の予定が出る。「＋ 足す」で新しい予定、予定を押すと変える・消す)・**未読メール**(押すとメールアプリ `ame-fumi` が開く)
  - メディア: 回るレコードと、それを包む液体のスペクトラム(録音して ame-shell の中で FFT)、トーンアーム(再生中は針が盤面の溝に乗り、曲の進みに合わせて内側へ)、曲名・アーティスト・**アルバム名**、**同期歌詞**(今の行だけが 1 行ずつポンと出る。上・下をクリックで前・次の行へ、ホイールで前後の行を見る)
    - 歌詞の取り寄せ先: プレーヤー自身の歌詞ファイル → キャッシュ → music-tui の歌詞サーバ → LRCLIB → NetEase → 酷狗(Kugou)→ 曲名だけで LRCLIB。YouTube などの「【MV】アーティスト「曲名」」「〜 - Topic」といった書き方は、検索の前にアーティストと曲名へ整えます
    - プレーヤーが歌詞を持っている場合は `$XDG_RUNTIME_DIR/lyrics/<MPRIS のプレーヤー名>.lrc`(`[ti:]` `[ar:]` `[al:]` つきの LRC)に置くと、LRCLIB より優先して使います。曲が変わったら書き換えるか消してください
  - パフォーマンス: CPU / GPU / メモリ / ストレージの円グラフ(CPU・GPU は温度つき)
  - ワークスペース: 1〜9 と、それぞれで**開いているアプリのアイコンと名前**
- **下: ランチャー** — Super 単独・Super+D。ファジー検索、よく使う順、お気に入りの固定、全アイコンテーマ + SVG。`>` でアクション、`>壁紙` で壁紙
- **右: 音量・明るさ(OSD)/ 通知 / ユーティリティ / セッション / 通知センター**
- **上の中央: ダイナミックアイランド** — AI の目が常駐し、再生中の曲(乗せると操作)・通知・AI の作業中・録画中に合わせて伸び縮みする(`shell { island off }` で消せる)
- **右: AI チャット**(Super+C)— 通知センターと同じ場所から生えるパネルで、OpenAI・Claude・Gemini・Mistral・DeepSeek・OpenCode Zen・OpenRouter・Kimi・xAI・Groq・Qwen・GLM・Perplexity・Together・Cerebras・Ollama・OpenAI 互換のサーバと API で会話。返事は届いた分から表示、日本語入力(fcitx5)対応。**画像も送れる**(Ctrl+V でクリップボードの画像・入力欄の画像のボタンでファイル。4 枚まで、大きいものは縮めて送る。コーディング CLI にはファイルの場所を渡す)。API キーはパネルから保存(`~/.config/ame-shell/ai-keys`、0600)か環境変数。**Claude Code・Antigravity CLI(agy)などのコーディング CLI** も選べ、作業の様子(返事・ツールの実行・結果)をチャットに映す(作業フォルダを選び、Claude Code は過去の会話を読み込んで続きから)。**MCP サーバ**を選んで使える(`~/.config/ame-shell/mcp.json` と Claude Code の登録)。開いたままでも他の窓をクリックすればそちらに入力できる
- **縦バー** — タグ(液体のように伸びるインジケータ)・時計・音量・ネット・Bluetooth・電池。乗せると右にポップアウト
  - 音量のポップアウトで **出力先・入力先を切り替え**(再生中の音も移る)
  - ネット / Bluetooth をクリックすると **Wi-Fi・Bluetooth の設定パネル**(接続・切断・パスワード・スキャン・ごみ箱のボタンで Bluetooth の登録の削除(2 回押し)。外側をクリックで閉じる)。イヤホンは接続すると自動で音の出力先になる

### River 0.5 では本物のウィンドウアニメーション
River 0.5 は「描画は River、配置はウィンドウマネージャ」という分担です。ame-shell がそのウィンドウマネージャを兼ねます(`src/wm/`)。

![窓が開く・並び替わる・入れ替わる・閉じる](docs/screenshots/anim-windows.webp)

- Hyprland の **dwindle** 配置。ワークスペースごとに分け目の木を持ち、ワークスペースは 1〜9
  - 新しい窓は、カーソルの下の窓の場所を 2 つに分け、カーソルの反対側に入る。左半分の窓の上で開けば、左半分がさらに分かれる
- **フォーカスは常にカーソルの下の窓**。新しく開いた窓はフォーカスを取らない(ダイアログだけは取る)
- **開く**: 窓の真ん中から水の波紋が広がって現れる。`AME_OPEN_RIPPLE=0` にすると、中心から広がるふつうの開き方になる / **移動・並べ替え**: なめらかに動く / **ワークスペース切替**: 横にスライド / **閉じる**: 縮んでから閉じる(すべてスプリング)
- 動いているときだけ毎フレーム更新し、止まっていれば River との通信も 0
- ame-shell を再起動しても窓のワークスペースは保たれる
- **浮いた窓は紙のようにたわむ**: つかんで動かすと、つかんだ所だけがカーソルに付いて行き、遠い所ほど遅れて付いてくる(窓の絵を ext-image-copy-capture で撮り、16×12 の網目で描く)。離すとすーっと元の形に戻る

River 0.3 のセッションでも、シェル部分(ドロワー・壁紙・ランチャーなど)はそのまま使えます。

### 壁紙と配色

![壁紙ピッカーで選ぶと、配色も変わる](docs/screenshots/anim-wallpaper.webp)

- **ロゴと起動アニメ「映る波紋」**: ロゴは `data/logo/`(`seoritsu-logo.svg`・28px 以下用の `-small`・明るい背景用の `-light`)。ログインした直後(River 0.5 のセッションの最初の起動だけ)、黒の真ん中に一滴が落ち、白い点と地平線、地平線で上下に分かれた六角形の輪(下は水面に映った影)が生まれ、輪が波紋になって広がった所から星の海とデスクトップが見えてきます。枠と縦バーがばねで入り、ロゴは縦バーの左上へ縮んで収まります(約 2.7 秒。キーかクリックで飛ばせます。準備が遅いときは輪が呼吸するように明滅して待ちます)。ログイン画面(ame-greeter・SDDM)は、入れたら画面が真ん中のシアンの線へ畳まれて黒になり、そこへつながります。**終了のアニメ「雨を巻き戻す」**: ログアウト・再起動・電源オフでは、雨が下から昇って真ん中に集まり、ロゴを描いてから上へ消え、真っ黒になってから実行します(約 3.2 秒、`intro short` では半分。キーかクリックで飛ばせます)。**ロックのアニメ「一滴が落ちる」**: Super+L では、一滴が落ち、広がる六角形の波紋の内側がロック画面になります(約 1.8 秒。鍵は始まる前に掛かり、途中で打った文字はパスワードに入ります)。**解除のアニメ**: 起動アニメの短い版です。ロック画面の真ん中にロゴが開き、輪が広がった内側からデスクトップが見え、ロゴは縦バーの左上へ縮みます(約 1.4 秒。鍵は始まるときに外れ、その間も操作できます)。`shell { intro on|off|short; logo seoritsu|os; reduce-motion on }`(short は波紋から、reduce-motion は動きなし)。`AME_INTRO=1 AME_INTRO_AT=1.4` でその時刻の絵のまま止めて確かめられます
- **星の海(既定の世界)**: 空と海が地平線で出会う、シェーダで描く世界。時刻で朝・昼・夕・夜が移り(太陽と月が空を渡る)、海は空を映して波でゆらぎます。夜は星・天の川・オーロラ・流れ星と、海の中の光る粒。画面全体を水滴と光の粒がゆっくり昇っていきます。`ame-ctl wallpaper world`(`AME_WORLD_HOUR=18` で時刻を固定して試せます)
- **水滴の窓**: River 0.5 の内蔵 WM のとき、開いた窓の角が丸くなり、縁に水の表面のような光(左上から照らす)、外に柔らかい影が付きます。River は窓の角を透かせないので、上に重なる枠の面が角を後ろの壁紙(ぼかし)で塗って丸く見せます(ほかの窓に重なる角は四角いまま。全画面の窓は角を付けません)
- **ライブ壁紙**: シェーダで描くオーロラ / 雨、**GIF・MP4 などの動画**、画像。動画は libmpv(実行時に読み込み、ハードウェア復号)で再生し、libmpv が無い・再生できない・5 秒たっても映らないときは ffmpeg で再生します(VA-API で復号・縮小、使えなければ CPU。横 1280・30fps)。それでもだめなときは理由を通知します。`AME_VIDEO_BACKEND=ffmpeg` で ffmpeg に固定。透明な端末などから見えるよう、窓を開いていても動き続けます(全画面の窓があるときだけ止めて GPU を窓に回します)
- **壁紙ピッカー**(Super+Shift+W): 斜めのカードが並び、決定するとカードの位置から円・斜めワイプ・短冊で切り替わる
- **MMD のステージを壁紙に(3D)**: 壁紙ピッカーの「3D ステージを追加…」で zip・.pmx を選ぶ(または `ame-character stage <zip・フォルダ・.pmx>`)。キャラクターと同じカメラで描き、深度も残すので、キャラクターがその景色の中を地面の起伏に沿って奥まで歩き回り、遠くでは小さく、丘や木の後ろでは隠れます。雲・パーティクルはゆっくり動き、太陽など光る材質は滲んで光ります(止まっている所は 1 回だけ描き、毎コマ重ねるのは動く部分だけ)
- **3D のキャラクター**: MikuMikuDance の **PMX** モデルが、壁紙の上に常駐して人のように歩き回ります。窓はその上に並びます(`workspace 9` のように決めると、そのワークスペースだけにいます)
  - 選ぶ画面: ランチャーの「キャラクター」(`ame-ctl character pick`)。サムネイル付きのカードから選ぶ・「出さない」・「＋ 追加」(zip・rar・7z・.pmx・.vrm・.glb をファイル選択から)・性格の札で動き方を変える・選んだカードのごみ箱(D キー)で削除(もう一度 Enter か「削除する」で確定)
  - 性格: おっとり・元気・クール・上品・**静か**で、歩く速さ・歩幅・立ち止まる長さ・しぐさの好み・姿勢・首の動きが変わる(初めは名前から決まる)
  - 入れる・切り替える: `ame-character add ~/Downloads/xxx.zip`(zip・rar・7z・フォルダ・.pmx・.vrm・.glb。Shift_JIS・GBK のファイル名も読む。VRM(0.x・1.0)と glTF のバイナリは骨の名前を MMD の名前に直して読むので、同じ動き・ダンスになります。揺れ物は無し。.blend などは Blender で .glb に書き出してから)・`list`・`use <名前|番号>`・`next`・`remove`・`off`。`ame-ctl character <xxx.pmx>` で直接選ぶこともできます
  - 容量を減らす: `ame-pack`(調べるだけなら `ame-pack -n`)。絵を画面に出す最大の大きさ(キャラクター 2048・ステージ 4096)にそろえて可逆の WebP に、モデルの形を zstd にして、どのモデルも読まない絵をどけます。書いたものはその場で読み戻し、画面に出る中身が 1 バイトでも違えば元のまま残します。元のファイルは `~/.local/share/ame-shell/originals` に残るので、画面で確かめてから消してください(戻すときは `ame-pack restore`。縮めた .pmx を Blender や MMD で開くときも、元の方を)
  - 動き: 歩き出しはだんだん速く、着く手前でゆっくり止まる。向きを変える間は足踏み。肩と腰が逆にひねれ、一歩ごとに上下し、腰は体重を乗せる足の上へ。立っているときは、体重を乗せる足を替える・見回す・首をかしげる・遠くのカーソルへ体ごと向く(どれもランダムな間)。呼吸・まばたき・カーソルの方を見る。ときどき待機のしぐさ(指先を見つめる・胸に手・両手を前で重ねる・手を高く上げる・椅子にひざをそろえて腰かける・背を向けて遠くを眺め肩越しに振り返って微笑む・指先を頬に添える・くるりと回って宙に浮き、ひざを立てて後ろへもたれて漂う・二歩こちらへ寄り、手を後ろで組んで上体を傾け、首をかしげて覗き込む(画面の真ん中へ歩いてから。このときは画面のカメラも上半身へ寄る。1 分より長く離れて戻ってきたときも覗き込みます)・目を閉じて胸に手を当て、両手を前へ差し伸べて何かを感じ取る。`ame-ctl character gesture <名前>`)。指先を見つめるしぐさは、左手を肩の横に立てて手のひらに伴侶の蝶をとめ、蝶が飛び立つと目で追って手を胸に当てます(ゲームの待機の映像を見て写したもの)。手を上げるときも蝶が指先にとまります。ふだんは少し垂れた目と、かすかな微笑みの静かな表情(モデルに「垂れ目」「困る」「口角上げ」「笑い」などのモーフがあれば)
  - **秘書**: zsh で 1.5 秒より長く走るコマンドがあると、画面の右下(窓の手前・クリックは下へ通る)に出てきて、まわりの筒を指で操作し(指の骨の無いモデルでは立ったまま待ち)、頭の上のパネルに何をしているかと経過時間を出します。終わるとうなずき、緑(失敗は赤と終了コード)に光って通知し、壁紙へ戻ります。AI(`claude` など)が 1 つでも動いている間は手前に出ず、窓の後ろで作業して通知だけします(`ame-ctl character task begin <何を>` / `task end <終了コード>`。自分の `~/.zshrc` 用の数行はドキュメントサイトに。`AME_SECRETARY=0` でやめる)
    - 失敗したときは少し俯いてから知らせます。ビルドやテストの成否・長く続けての作業(50 分)・夜更けには、パネルに短い一言(ねぎらい・休憩のすすめ。種類ごとに間をあけて連発しない)
  - **浮いて滑る**(キャラクター固有): キャラクターのフォルダに `ame-character.conf` を置き `glide` の行を書くと、歩かずに浮いて滑るように動きます(足音の代わりに、潮の満ち引きのような加減速・体ごとゆっくり向きを変える・つま先は下へ)。夜は落ち着き、昼は少し活発に(気分で立ち止まる長さ・しぐさの間・速さが変わる)。足元にごく薄い水紋
  - **伴侶**: 光る小さな蝶がいつもそばを漂い、動くと少し遅れてついてきて、止まると肩のそばへ戻ります。長いコマンドの間は少しずつ速く明滅し、AI が確認を求めているときは、こちらへ飛んできてつつきます。踊っている間は視点の邪魔になるので出ません
  - **AI と連動**: zsh で `claude` `codex` `gemini` `aider` などを開いている間は、壁紙の上(窓の後ろ)に立ったまま、横に開いた端末にペンで書いて操作します(見出しに作業の経過時間)。Claude Code はフックをつなぐと、実行するコマンドや触るファイル(PreToolUse の中身)をそのまま端末に書き、考えている間だけ手を動かし(返事が届くと止める)、確認を求めているとこちらを見て知らせます(`ame-character claude-hooks` で設定を表示・`ame-character claude-hooks install` で `~/.claude/settings.json` に足す。`ame-ctl character ai begin|think|tool|ask|done|end`。前の版でフックを入れた人も、`install` をもう一度実行すると入れ替わります)
  - **OS の中を見せる筒**: 壁紙に居る間はずっと、キャラクターは宙に浮くガラスのソファにもたれ、足を組んで左手で頬杖をつき、まわりを 9 枚の曲がったパネルの筒が囲みます。パネルは足元の光る円環から 1 枚ずつ、回りながら巻き上がって開きます(しまうときは逆の順。ダンスのときは、しまい終えて立ってから踊り始めます)。**CPU**(コアごと)・**プロセス**(CPU を使っている順)・**メモリ**・**ファイル**(端末の今のフォルダ)・**ディスク**・**通信**・**ビルド**(走らせているコマンドと、動いているコンパイラ)・**シェル**・**カーネル**で、どれも本物の値です。キャラクターは右手だけで筒を払って回し、パネルを押し、めくって裏の詳しい面(60 秒のグラフ・長い一覧)を見て、光る鍵盤で OS の値を読むコマンドを打ちます。端末で `cd`・`ls`・`mv`・`cp`・`mkdir`・`rm` を打つと「ファイル」のパネルが正面に来て、フォルダをタップし、ファイルを指でつまんで行き先やごみ箱へ運びます。こちらを見ずに作業を続け、クリックしたときと AI が確認を求めているときだけこちらを向きます。目 → 頭 → 肩 → 手の順に動き、パネルが動くのは指が触れている間だけで、触れた所から波紋が広がります。作戦空間の配色のときは、朱と墨の四角いパネルになります。値は筒が見えている間だけ 1 秒ごとに読みます。すぐ出すには `ame-ctl character drum`(出ている間は `drum spin`・`press`・`flip`・`tap`・`type` でその操作)。筒の内側には使っているタグの数の**琴の糸**、背中からは CPU のコアごとの**光の道**が延び、タグの切り替え・窓の開閉・重いプロセス・高い負荷に、ひざの上で指をはじく・糸を引く・拍を振る・腕を広げるなどの右手の動きで応えます(試すには `ame-ctl character event tag 3`・`window Zed`・`spawn zig`・`load build`。`reduce-motion on` では光るだけ)。両腕と人差し指の骨があるモデルで使い、無いモデルでは下の窓とペンになります。FreeBSD ではディスク・通信・プロセスは読みません
  - **裏の操作卓**: `cd`・`rm`・`vim` などの操作の間(指の骨の無いモデルでは、見回りと AI の作業の間も)、キャラクターのまわりに近未来的なホログラムの窓が 3 枚浮かびます。手元の窓(いま操作しているもの)・**カーネル**(`/proc` から 1 秒ごとに読む文脈の切り替え・割り込み・fork の 1 秒あたりの数、負荷、メモリ、起動したプロセスと終わったプロセスの数)・**シェル**(端末で打ったコマンドと終了コード・かかった時間、AI が実行したもの)。止まって何もしていない間は、ときどき自分で OS を見回り、`cat /proc/loadavg`・`head -5 /proc/meminfo`・`cat /proc/pressure/cpu` などをペンで書いて、その場で読んだ本物の中身を下に出します(コマンドは実行せず、同じファイルを ame-shell が直接読みます。カーネルのログ(dmesg)は root でないと読めないので出しません)。窓が出ている間だけ読み、描くのはいつもの描画の中なので、待機中に増える仕事はありません。FreeBSD では `/proc` の代わりに sysctl を読み、見回りでは `sysctl -n hw.model` などを書きます(プロセスの出入りは出しません)
  - **打ち払う**: コマンドが失敗したとき・緊急の通知(電池切れ間近など)が来たとき・電源を切る/再起動するときは、画面の真ん中へ向き直り、振りかぶって一歩踏み込み、右手を突き出して伴侶の蝶を飛ばします(`ame-ctl character gesture strike`)。電源は、その動きを見せてから切ります(約 2.4 秒)
  - **OS がしていることを見せる**: 端末でファイルを扱うコマンドを打つと、キャラクターがフォルダ(本物のフォルダの中身)を引き出して開き、ペンを持った手を伸ばして、ページをめくって目当ての項目を探します(1 ページ 8 項目)。`cd` は行き先に触れてフォルダを閉じ、行き先のフォルダを引き出して開く。`ls` は最後のページまでめくって上から指でなぞる。`rm` は名前に線を引いて消し、`mv`/`cp` は項目を持ち上げて行き先へ運び、`mkdir`/`touch` は新しい名前をペンで書き込み、`git commit`/`push` はページが光ってフォルダごと送られる。vim などのエディタを開くと、そのファイルを紙に開いてペンで 1 行ずつ書き直し、閉じたら読み直して変わった行を光らせます。窓は終わって 8 秒たつか、端末・エディタ以外の窓へ移ると閉じます(自分の ~/.zshrc を使う端末では `source /usr/local/share/ame-shell/zsh/ame-hooks.zsh` を足す。zsh がコマンドの前後の `$PWD` を送る。`ame-ctl character act <フォルダ>\t<コマンド行>`)
  - **揺れ物**: モデルに入っている剛体のうち「物理」のもの(髪・ベール・スカート・リボン)は、動いたときに少し遅れてついてくるように揺れ、体・脚・腕の剛体から押し出されます(座る・脚を上げるときに服へ埋まらないように)。頭や胸が傾いても、髪とネクタイの先は真下へ垂れます。止まっていれば揺れません(風はありません)。遅れは骨 1 本につき約 9° まで(MMD のジョイントの角度の制限の代わり)。既定はオン(`sway off` で元の形のまま動かない)
  - **モーション(VMD)**: `ame-ctl character motion <xxx.vmd>` で MMD のモーションを繰り返し流します(`off` で止める)。骨の名前(Shift-JIS)は libc の iconv で直し、キーの間は VMD の補間の曲線で、足ＩＫ・つま先ＩＫ は IK(ひざは余弦定理、ほかは CCD)で解きます。表情は、VMD が動かす頂点モーフを(モデルにあるものは)全部使います。モデルで名前の違う代表的なもの(`ウィンク２右` と `ｳｨﾝｸ２右`、`ワ` と `▲` など)は別名でも合わせます。揺れ物の物理はそのまま。モーションのファイルは付けていません(配布の条件を確かめたものを使ってください)
  - **ダンス**: ランチャーの「ダンス」(`>ダンス`)に、いまのキャラクターだけのモーション(`characters/<名前>/motions`)・みんなのモーション(`~/.local/share/ame-shell/motions`、前の `dances` も読みます)・`~/Downloads` の中の VMD の入ったフォルダが並び、選ぶとフォルダの中の曲(mpv で鳴らし、実際に音の出た位置に踊りの時計を合わせます。mpv が無ければ pw-play・ffplay)といっしょに最後まで 1 回踊ります。先に画面の真ん中へ歩いてから踊り始め、横の動きは画面の中に収め、足元の「踊るのをやめる」ボタンで曲ごと止まります。一覧の「ダンスを追加」で VMD を選ぶと、同じフォルダの VMD(表情・カメラなども)・曲といっしょに motions へ写して踊ります。**分かれた VMD**: 表情・リップ・目線・動作補助が体のモーションと別のファイルでも、フォルダ(サブフォルダも)から見つけて重ねます。同じ表情の「モデル違い」がいくつもあれば、いまのモデルにいちばん合うものを 1 つ選びます。踊りを自分で選びたいときは `ame-dance.conf` に `motion <VMD のファイル名>` と書きます。曲の無いダンス(モーションだけ配られているもの)には「＜名前＞ に曲を付ける」の行が出て、持っている曲を選ぶといっしょに motions へ写して踊ります(`ame-ctl character motion <フォルダ>` でも同じ)。**カメラ**: フォルダにカメラの VMD もあれば、踊っている間の視点をそれに任せます(身長別にいくつかあればモデルに近いもの)。背景も同じカメラで動き、3D のステージは立体のまま、ほかの壁紙は遠くの景色として流れます。一覧の「カメラの動き」の行か `ame-ctl character camera on|off|toggle` でオン/オフできます(踊っている途中でも。選んだ方を覚えます。既定はオン)。踊っている間は横の窓を片付け、踊り終えたら戻します。曲が mp3 で ID3 タグがあれば、一覧には曲名・アーティスト・アルバムアートで並びます(曲名・アーティストでも絞り込めます)。**2 人で踊る**: フォルダに `ame-dance.conf` を置き `partner <相手の VMD のファイル名>` と書くと、選んだときに「一緒に踊る相手」の画面が出て、選んだキャラクターが右に並んで同じ時刻のフレームを踊ります(本人はいちばん大きい VMD。「ひとりで踊る」も選べます)。**PV キット**: 歌詞や飾りの動画を AviUtl のプロジェクト(`.aup`)で組んだ PV キットを、踊りに重ねられます。一覧をダンスの名前(か「PV」)で絞り込むと「＜名前＞ に PV キットを重ねる」の行が出るので、キットの `.aup` を選んでください。1 分ほどで 1 本の動画にまとまり(ダンスのフォルダの `ame-pv.mp4`。元のキットはそのまま)、次に踊るときから曲に合わせて手前に出ます。外すのも同じ行から。重なるのは動画・画像・画面いっぱいの塗りで、AviUtl のスクリプトの演出(画面の揺れ・色ずれ・粒子など)とテキストは入りません。ffmpeg と libmpv が要ります。キットは曲に合わせて作られているので、同じ曲のダンスに使い、配布元の利用条件に従ってください
  - **歩きのモーション**: `~/.local/share/ame-shell/walk`(そのキャラクターだけなら `characters/<名前>/walk`)に、その場で足踏みする歩きの VMD を置くと、どのキャラクターも移動するときにそれで歩きます(名前の順で最初のもの)。ファイル名の【-33】(100 フレームで進む距離)と脚の長さに合わせて進むので、足が滑りません。歩き出し・止まるときは自前の歩きとなめらかにつなぎ、首と頭は視線のために自前のまま
  - **奥行き**: ときどき画面の奥へ歩いていき、遠いほど小さく写ります(奥へ向かうときは背中を見せる)。ダンス・覗き込みの前には手前へ戻ります
  - **足音の波紋**: 歩く・踊るときに足が床に着くと、そこから水の波紋が広がって消えます(`ripple` の設定で切れます)
  - 壁紙の上の彼女をクリックすると軽く会釈し(12 秒に 1 回まで)、カーソルを置き続けると首をかしげます
  - 描き方: スキニングは GPU、輪郭線は材質の「縁」の指定に従います。テクスチャは PNG・JPG・BMP・TGA(Windows 流の道・大文字小文字の違いも探します)
  - 軽さ: いる間だけ描き、いなくなると描く先(MSAA のフレームバッファ)も解放します。描くのはキャラクターを囲む範囲だけで、止まった壁紙は描き直しません(入れ子の画面の実測で、6 万 7 千頂点のモデルが、歩いている間 CPU 4%・メモリ +20MB ほど)
  - **音楽のビジュアライザー**: 曲が鳴っている間、キャラクターのまわりが曲に合わせて光ります。種類は 8 つで、**光の幕**(体をぐるりと囲む、切れ目のない 1 枚の幕。上の縁が音の波形で、低い音の山と高い音の山が交互に並ぶ。初めはこれ)、**磁性流体**(幕を立体にしたもの。透明な液体の輪に、磁石で立つような円すいのとげが音の波形で伸び、粘りのある液体らしく揺れて戻る。先からしずくも飛ぶ)、**噴水**の 4 つ(足元から噴き上がって外へ弧を描いて落ちる**傘**、音の高さごとに伸び縮みする 56 本の**柱**、隣へ跳んで交差する**アーチ**、体のまわりを昇る**渦**。どれもしぶきと足元の波紋つき)、**水の輪**(足元に広がる光の粒。キックの波が外へ走る)、**光の環**(腰をめぐる粒の環と、頭の後ろの後光)。スネアで朱に染まります。ランチャーの「ビジュアライザー」(Enter で次の種類へ)か `ame-ctl character visualizer curtain|ferro|fountain|jets|arches|vortex|bloom|halo|off|next|default` で選びます。踊っている間は出ません。電池の間は粒と網目を半分にし、`reduce-motion` では動かしません。
  - 設定: `character { workspace all ; side center ; scale 0.75 ; walk on ; look on ; companion on ; ripple on ; visualizer curtain ; chatter on ; interact on ; ai on ; sway on }`(`side` は立つ所で `left`・`center`・`right`。機能ごとにオン/オフ。描画が重いとき(1 コマ 7ms 超)は伴侶と水紋を自動で省きます)
  - **未確認**: 実際のセッション(実画面の River)での動作、実際に配布されているモデルの zip の展開、Claude Code のフックを実際の Claude Code から受けること(入れ子のヘッドレス画面で `ame-ctl` から同じ合図を送って確かめただけです)
- **壁紙の置き場**: `~/Pictures/wallpapers`・`~/.config/ame-shell/wallpapers`・`~/.local/share/ame-shell/wallpapers`・`<prefix>/share/ame-shell/wallpapers`(同じ名前は 1 つにまとめる)。ame-update は、追加の壁紙を非公開リポジトリ(`AME_WALLPAPERS_REPO` で変更、空で無効)から取ってきます。GitHub にログインしていない場合は案内を出すだけです(`gh auth login && gh auth setup-git`)
- **配色は壁紙から自動**: 壁紙の一番鮮やかな色からアクセント、ガラス・文字色も合わせてなめらかに遷移。再生中はアルバムアートの色に。くすんだ緑や、エラーと紛らわしい赤は避ける
- **エラーは赤**: Wi-Fi の接続失敗などでは枠の縁が一瞬赤く光る
- **ガラス**: 壁紙を dual Kawase でぼかし、パネルは真後ろをサンプル(屈折・色収差・ハイライト)

### オペレーションスペース(Super+O)
ニュース・脆弱性・相場・戦況・サイバー攻撃を 1 枚で見る作戦室を、固定のワークスペースに用意しています(Super+O・縦バーの地球の印で出入り。もう一度押すと前のワークスペースへ。作戦空間を出したまま別の画面へフォーカスが移っていても、その画面を戻す)。見た目は「水鏡の裏側」: 作戦空間は星の海の水面に映った裏側の世界で、入ると窓が左へ退き、世界が地平線へたたまれて一本の線が朱に光り、その瞬間に配色「朱鏡」(墨・朱・金)へ入れ替わって裏側の世界(墨の空、地平線に並ぶ朱の灯、水面に揺れる映り込み)が開きます。枠の角が締まって四隅に朱の括弧、縦バーのタグは上から順に四角い札へ、ロゴは朱・金・白の版へ裏返り、時計は等幅に、パネルと地球儀は ◈ に近い順に下から浮かびます(1.4 秒。10 分以内に入り直すときは 0.6 秒の裏返りだけ)。出るときはパネルが消えて世界がたたまれ、線の瞬間に色が戻って星の海が開きます(0.6 秒)。どの段もキーかクリックで飛ばせ、`reduce-motion on` では色だけをすぐ切り替えます。作戦空間の間は壁紙・アルバムアートからの自動の配色を止め、River 0.5 で ame のカーソルを使っていればカーソルも朱の照準(テーマ `ame-ops`)になります。`AME_OPS_AT=0.4`(`AME_OPS_KIND=short|exit`)でその時刻の絵のまま止めて確かめられます。
- **地球儀**: 陸地は 0.5° ごとの細かい粒子(Natural Earth 50m)に海岸線と、白く光る国境(50m)。**ドラッグで回し、ホイールで寄る**(離すと惰性で回り、しばらく触らなければ自分で回る)。見出しに出た国・都市が光の輪と柱で光り、緊急の速報が来るとその場所へ回る。画像・動画のあるニュースは、地球儀から線を伸ばしたカードに出す(押すと記事を開き、地球儀もそこへ向く)
- **戦線**: ウクライナは DeepStateMap の占領地域(赤い粒子)と前線(光る線)。「戦線」の札で寄ると、部隊の駒(立体の箱)・攻撃の方向の矢印・砲撃が動く。ほかの地域は、ニュースの見出し(空爆・砲撃・missile など)から **交戦(推定)** の輪を出す
- **サイバー攻撃**: SANS ISC の DShield の攻撃元(上位 100、過去 24 時間)から世界の都市へ光が飛ぶ(件数が多いほど頻繁に。DShield は攻撃先を公開しないので、行き先は表示のためのもの)。Feodo Tracker のボットネットの C2 は赤い菱形。攻撃元の国と、前日に狙われたポートの上位を棒で
- **脆弱性**: NVD の新しい CVE(CVSS 7 以上)、CISA の KEV、Oracle・Microsoft(MSRC)・Cisco・CISA の勧告。点数で色が変わる(9 以上・KEV・Oracle の Security Alert / Critical Patch Update は赤く点滅)
- **報道**: BBC・CNN を中心に、国際は NHK・WSJ・NYT・FT・The Economist・DW・NPR・FRANCE 24・Al Jazeera、経済は日経・WSJ・Bloomberg・NYT・CNBC・MarketWatch、IT は日経クロステック・WSJ・Bloomberg・NYT・MIT Tech Review・Ars Technica・WIRED・The Verge・TechCrunch・The Register・PC Watch・ITmedia、サイバーは JPCERT/CC・Krebs on Security・BleepingComputer・The Hacker News(国際・経済・IT だけ。スポーツや芸能などの日常の話は出さない)。**情報源ごとの信用度**(公的機関・会社の勧告 95、公共放送・経済紙 90 前後、大手の報道・テック誌 75〜85、まとめ・SNS 50〜65)が高いものほど上に長く残る。IT 大手の経営者・技術者・研究者・セキュリティの専門家・テック報道の **Bluesky の投稿**も、重大な語と反応の多さで重要そうなものだけ(X は鍵なしで読めないので入れていない)
- **一覧**: ホイールでスクロールしてたくさん見られる。**ライブ・速報が先頭**。英語の記事は**日本語の要約**付き(鍵の要らない翻訳。`AME_INTEL_AI=1` にすると ame-ai で選んだ AI — Ollama ならこの PC の中だけ — に要約させる)。製品・言語・サービスの話には、そのロゴ(Simple Icons)をうっすら背景に
- **映像**: Sky News・Al Jazeera・DW・FRANCE 24・ABC News・Bloomberg(BBC・CNN は中継しているとき)の **24 時間のライブ中継**を音なしで流す(4 分ごとに局を替える。札を押すとその局)。中継が無ければ、BBC News・CNN の YouTube の新しい動画の先頭 45 秒。縦横比はそのまま(縦長のショートは落とさない)。yt-dlp と libmpv が要る
- **相場**: 指数・為替・暗号資産・米日の大型株 24 銘柄が、画面の下を電光掲示板のように横に流れる(WASM のウィジェット `ticker.wasm`。指を乗せると遅くなる)
- **MAGI の判定**: MELCHIOR(サイバー)・BALTHASAR(国際)・CASPER(市場)の警戒度を、平常(青)・注意(黄)・警戒(橙)・緊急(赤)で。見出しは極太の明朝(`fonts-noto-serif-cjk-otf` があれば)
- **速報**: 緊急のもの(KEV、Oracle の緊急の勧告、見出しの「速報」「地震」など、指数・為替が 3% 以上動いた)が届くと朱の帯と白い点滅で知らせ、**ほかのワークスペースにいても通知**を出す(押すとオペレーションスペースへ)。オペレーションスペースにいる間は、曲のカード(ホーム画面のウィジェット)は隠す
- **航空・船舶の地図**: 地球儀の上の「航空」「船舶」の札で切り替える(もう一度押す・「全体」でニュースの地図へ)。航空は夜の管制画面のような青い地球儀に、世界の約 6000 機(OpenSky Network。匿名で使える回数に合わせて 15 分ごとに受け取り、その間は向きと速さで今の位置へ進めて動かす)。寄ると便名が出て、見ている辺りは adsb.lol から 10 秒ごとに細かく(受信機の無い海の上などは出ない)。船舶は海図のような青緑の地球儀に、バルト海の船約 2000 隻(Fintraffic Digitraffic の AIS、1 分ごと)を種類の色(貨物・タンカー・旅客・漁船・作業船・高速 / 遊覧)と向きで、寄ると船名。鍵の要らない世界の船のデータは無いので、今はバルト海だけ。集めるのは `ame-track`(この地図を出している間だけ動く)
- **選挙(開票速報)**: 地球儀の上の「選挙」の札で、ニュースの開票速報のような画面に。**米国の中間選挙**は上院(改選されない議席を足した 100 議席と過半数 51 の線)・下院(435・過半数 218)・知事を切り替え、州を勝った(開票中は先行の)党の色で、差が大きいほど濃く・開票中は淡く塗る。右に接戦のレース(上位 2 人の得票率)と大統領の支持率(Wikipedia にまとまった各集計の平均)。数えは Call the Map(州・郡の選挙管理の公式の数え。CC BY 4.0)。**フランス大統領選**は 1 回目・決選投票を切り替え、県を首位の候補者の色で塗り、得票率の札と、2027 年の 1 回目の支持率(Wikipedia の世論調査の表、直近 6 件の平均)。結果は内務省が data.gouv.fr に出す県ごとの表で、2027 年の結果が出るまでは前回 2022 年を出す(内務省の速報のサイトは自動の取得を断るので、開票の夜のうちではなく翌朝の公表から)。集めるのは `ame-elect`(この画面の間だけ動く)。地図は Natural Earth の州・県の境界から `tools/regionmap.zig` で作った絵
- **災害**: 地球儀の上の「災害」の札で、世界の自然災害の地図に。日本の地震は **P2P地震情報の WebSocket**(気象庁の緊急地震速報・震度・津波を数秒で中継)につなぎっぱなしにして、届いたらすぐ出す。緊急地震速報は震源から P 波・S 波が今どこまで広がっているかの輪、地震は M の大きさの輪(1 時間以内は脈打つ)、台風・嵐は進路の線、火山・洪水・山火事・干ばつは印、警戒は橙・危険は赤。左に新しい順の一覧(現在地からの距離つき。押すとそこへ回る)、緊急地震速報・津波の注意報以上の間は上に赤い帯。**通知**: どのワークスペースにいても、緊急地震速報・震度 5 弱以上・津波の注意報以上・M7.5 以上・GDACS の赤は消えない緊急の通知、震度 4・M6.5 以上・GDACS の橙はふつうの通知(押すとこの地図へ)。現在地から 300km 以内なら小さなもの(震度 3・M4.5 以上)も知らせる。現在地は天気と同じ決め方(`weather-location`、無ければ IP アドレスから)。世界は USGS(M4.5 以上)・GDACS(国連と EU の世界災害警報)・NASA EONET。集めるのは `ame-hazard`(ame-shell と一緒にいつも動く)。読み方と通知の決まりは `src/lib/hazard.zig` に試験つき
- **日本(列島の 3D 地図)**: 「日本」の札で別のページに。国土地理院の標高タイルから起こした日本列島の立体の地形(黒と橙の夜景)から、今出ている出来事が立ち上がる。**警報**は出ている地域が色で光り(注意報・警報・危険警報・特別警報)、**地震**は地下の震源から光が昇って市区町村の震度が柱になり、**津波**は予報区の海岸に光の壁、**噴火**は噴煙、**噴火警報**の火山は ▲。カメラは重い順に、まだ見ていないものから 1 か所 14 秒ずつ巡り、出来事の合間には、監視カメラのある火山 49 か所・新しい火災や事故・台数の多い国道 12 か所を順に回る。**火山に近づくと気象庁の監視カメラの今の画像**(95 台、2 分ごとの静止画、配信は 10〜20 分遅れ)が窓に出て、押すと同じ山の次のカメラへ。画像はどこにも保存しない。**国道の交通量**は約 1,900 か所の光の柱(高いほど 5 分間の台数が多い。約 20 分遅れ、10 分ごとに更新)。交通量は国土交通省の交通量 API による参考値を加工したもので、内容は国土交通省が保証したものではなく、この画面の内容の責任は国土交通省ではなくこのソフトウェアの側にある。渋滞や通行止めは出ない。**火災・事故・事件**は、Google ニュースの見出し(直近 2 日、15 分ごと)から種類と市区町村だけを推定し、市区町村の位置に色の光を立てる(現場の位置ではない。誤りや漏れがある)。見出しの文・人の名前・番地は出さず、性犯罪と自殺に関わるもの、場所が 1 つに決まらないものは捨てる。PLATEAU の都市の近くでは「街へ降りる」で、その都市の 3D 地図へ移る。緊急地震速報・大津波警報と津波警報と津波注意報・特別警報・噴火速報・震度 5 弱以上は巡回に割り込む(自分で動かしている間は帯だけ)。警報の文は気象庁のまま出し、輪・柱・壁・噴煙は「イメージ」と断る。出典と「何時の時点か」をいつも出し、更新できないときは赤で知らせる。触るとその視点で止まり、15 秒触らないとまた巡る。左の札で行き先を選べる。取りに行くのはこの画面を出している間だけ(1 分ごと、鍵は要らない)。地形は初めて開いたときに 1 度だけ取り(約 5MB)、`~/.cache/ame-shell/nippon` に置く(全部で約 9MB)。動きを減らす設定では自分では動かず、電源の間は画面の更新に合わせて(60Hz なら 60 コマ)、電池の間は 1 秒 30 コマで描く。**この画面を避難の判断に使わないでください**(届くのが遅れることも、届かないこともある)
- **都市(PLATEAU の 3D 地図)**: 「都市」の札で別のページに。国土交通省 PLATEAU の 3D 都市モデル(全国 304 都市から選べる。開くと現在地にいちばん近い都市)の建物を CityGML の足元と高さから立ち上げ、いつも夜の、黒と橙の街に(昼夜は変わらない)。光る道路・線路(OpenStreetMap)の上を、都営地下鉄・都営バス(ODPT の公開 API。実況)、見ている辺りの航空機(adsb.lol。高さつき)が動き、ほかの鉄道・車・歩行者は時刻と国道の交通量(JARTIC の 5 分値)から推し量って動かす(「推定」と表示)。天気(Open-Meteo)が雨なら雨の筋が降り、低い場面では濡れた地面に街が映る(映り込みは電源につないでいる間だけ)。ドラッグで移動・右ドラッグで回転・ホイールで寄る(地面すれすれの 30 m まで)。15 秒触らないと**巡回**になり、近くの駅を 5 つ選んで、1 区域ごとに俯瞰(赤い縁で丸く切り取った街)→ 街路 → 幹線道路 → 高い建物の正面と、カメラが移っていく(触るとその視点のまま止まる)。画面には地名・方位・高度・速さ・巡回区域の進み(WAIT / SCAN / CLEAR)・建物の数・字幕だけを出し、一覧や事件の欄はポインタを動かしたときに出る。ふだんは**全国巡回**で、5 区域を終えると、まだ行っていない近い都市へ移る(左の札で切り替え)。電池の間は 1 秒 30 コマまで。駅には JR・東急・東京メトロなど会社の色の札とロゴ、名前のある建物(会社・ホテル・学校・役所…)には種類とロゴ(サイトのファビコン)、川には名前を出す(OpenStreetMap)。右の欄はハッカーの監視卓のように、その都市の**ライブカメラ**(YouTube の生配信を yt-dlp で探して映す)、**事件・事故**(Google ニュースの直近 2 日。見出しの地名から場所を当て、地図に光の柱を立てる。押すとそこへ寄って、火事は炎と煙、事故・事件は規制線と駆けつける緊急車両で再現する。「推定」)、**運行情報**(Yahoo!路線情報のこの地方の遅れ・運休)、**混雑**(国道の交通量からの推定)。建物は 1km 四方ごとに `~/.cache/ame-shell/plateau` に小さくして置く(初回は 1 つ数十秒)。集めるのは `ame-city`(この画面の間だけ)
- 集めるのは `ame-intel`(ame-shell が起動と一緒に動かす。鍵は要らない)。画像・動画・ロゴは `~/.cache/ame-shell/intel` に置き、2 日で消す。描くのはこのワークスペースにいる間だけ。地球儀の点の計算は Odin(`anim/geo.odin`)

### そのほか
- 通知サーバ内蔵(`org.freedesktop.Notifications`。他のデーモンが動いていれば譲る)。送り主の画像(Discord なら相手のアイコン)を丸く出し、右下にアプリのアイコン。**押すとそのアプリの窓があるワークスペースへ移る**(ロック画面では解除したあとに)
  - 電池の残量が少ないとき、充電器の抜き差し(満充電まであと何分・何時ごろ)、USB 機器・USB メモリ・SD カードの抜き差し(名前・容量・ラベル)も通知
- **録画**(ユーティリティの録画ボタン): 自前の `ame-rec` で `~/Videos` に保存。**PC で鳴っている音も一緒に**録る。画面は ext-image-copy-capture で変わったときだけ撮り、動画にするのは ffmpeg(GPU の VAAPI、使えなければ CPU)。River 0.5 のセッションで使える
- **スクリーンショット**: grim / slurp / wl-copy を使わず ame-shell が自分で撮る(ext-image-copy-capture、PNG は自前のエンコーダ、クリップボードは ext-data-control)
- **明るさ・音量・電源プロファイルを覚える**: 最後に変えた明るさ(`amaterasu`)・音量と消音(`ame-uzume`)・電源プロファイル(`ame-tajikara`)を、ログインのたびに戻す(カーネルは再起動のたびに明るさをファームウェアの値に戻し、音量は出力の機器ごとに別になるため)
- **スリープのあとに AirPods をつなぎ直す**: スリープの前につながっていたイヤホン・スピーカーを、戻るとすぐつなぎ直して音の出力先にも戻す(`airpods { reconnect-after-sleep off }` で止める)
- **AirPods をつないだときのカード**: iPhone / iPad のように画面の下からカードが上がり、左右とケースの電池の残りを見せる(`airpods { popup off }` で通知に戻す)
- **ヘッドホン・イヤホンの設定**(ダッシュボードの「ヘッドホン」タブ・Bluetooth の一覧の歯車・`ame-ctl headset`。Linux のみ): 真ん中にヘッドホンか AirPods の 3D の模型(ドラッグで回る。ノイズ制御や低遅延の状態で見た目が変わる)、左右に設定。「ハイレゾにする」を押すと、ヘッドホンの側の LDAC・PC の側の LDAC・96 kHz までを順に設定する(途中で音が 10 秒ほど切れるので 2 回押し。ダッシュボードを閉じても最後まで続ける)。通話用の音質(モノラル 8〜16 kHz)のままになっているときは「音楽用につなぎ直す」が出る。電池の残りと、いま本当に使っているコーデック・周波数も出る。設定できるもの: コーデックの切り替え(LDAC・aptX・AAC・SBC)、LDAC の音質(自動 / 990 / 660 / 330 kbps)と周波数(96 kHz まで)。Nothing / CMF(CMF Headphone Pro など)はノイズ制御・イコライザ・空間オーディオ(その機種にある種類だけ。CMF Headphone Pro はコンサートとシネマ)・ヘッドホンの側の LDAC・低遅延・2 台同時接続、AirPods はノイズ制御・会話の検知・音量の自動調整・片耳でのノイズキャンセリングも。変えたあとは読み直して、本当に変わったときだけ変わったと出す(機器が答えない項目は出ない)。「LDAC を使えるようにする」と周波数・音質の変更は `~/.config/wireplumber/wireplumber.conf.d/99-zz-ame-headset.conf` と `~/.config/pipewire/pipewire.conf.d/99-ame-headset.conf` に書く(元からある設定は変えない。「PC の音の設定を元に戻す」で消える)
- **AirPods の頭の動き**(ユーティリティの「AirPods 操作」・`ame-ctl airpods toggle`・設定 `airpods { enabled on }`。Linux のみ): 頭を左右に振って戻すとワークスペース、上を向いて戻すとランチャー、下を向いて戻すとダッシュボード。AirPods 本来の操作もそのまま使える。AirPods が頭の向きを送るには Bluetooth の DeviceID を Apple(`bluetooth:004C:0000:0000`)にする必要がある
- **ハンド操作**(ユーティリティの「ハンド操作」ボタン・`ame-ctl hand toggle`・設定 `hand { enabled on }`。既定はオフ): カメラに映った手の動きでカーソルと窓を操作します。クリック・ダブルクリック・右クリック・ドラッグ・スクロールまで手だけでできる。片手・両手のポーズをアプリの起動や操作に割り当てる設定画面つき(ランチャーの「ハンドのポーズ」)。自分で作ったポーズ(手の形そのもの)も登録できる。カーソルを使わず「ポーズでアプリ起動」だけにする「窓の操作」(クリックせず、つまんで窓を動かす・ワークスペース・メニュー)と「アプリ起動だけ」(ポーズでアプリを起動するだけ)の動き方もある(`hand { mode poses }`)
  - 指さすとカーソルが指先に付いて動き、窓のフォーカスも移る / **つまむ**と短くでクリック、つまんだまま動かすと窓をつかんで移動、**持ったまま手を近づける・遠ざけるとズーム** /
    **手を払う**と隣のワークスペース / **指の本数**を示して止めるとその番号へ / **開いた手を止める**と手のメニュー(ランチャー・ダッシュボード・全画面・浮かせる・大きく・小さく・スクショ・閉じる・ワークスペース 1〜9)/ **握りこぶし**で閉じる。操作のたびに水の波紋、カーソルの後ろには船の航跡のような V 字の波
  - 手の認識は MediaPipe の手のモデル(Apache-2.0、約 8MB。初めてオンにしたときに `~/.local/share/ame-shell/models` へ取ってくる)を、**Zig で書いた推論エンジン**(別のリポジトリ [ame-senju](https://github.com/TatsuyaM2667/ame-senju)(千手観音から)。ame-shell 側は River の操作につなぐ `src/hand/hand.zig`)で動かします。C++・Python・OpenCV は使いません
  - カメラと推論は別のプロセス `ame-handtrack` が受け持ち、ame-shell はその出力(1 行 1 つの JSON)を操作にするだけ。カメラは V4L2 を直接(FreeBSD は webcamd)。オンの間だけ CPU を 1 コアの 10〜20% ほど使い、オフにするとプロセスごとカメラ・モデルのメモリを返します
  - ame-shell が WM を兼ねるセッション(River 0.5。FreeBSD は常にこれ)では窓そのものをつかんで動かし・ズームします。River 0.3 のセッション(Chimera・Arch で内蔵 WM を使わないとき)では、ワークスペース・閉じる・全画面・浮かせる・大きく/小さく を riverctl と同じ命令で行い、つまんで動かすのは左ボタンのドラッグになります
- **充電のアニメーション**: 充電器をつなぐと、iPhone の MagSafe のように画面全体に光の輪と残り % のリングを出す。外したときは光の輪が吸い込まれ、リングの色が抜ける。このときは抜き差しの通知は出さない(ロック中も。`shell { charge-animation off }` で出さない)
- **ホーム画面の曲のウィジェット**: ロック画面と同じ曲のカードを、デスクトップの四隅のどこかに置く(同期歌詞つき)。ジャケットを押すと、ロック画面と同じく「再生中」を画面いっぱいに広げる(窓の下。ドラッグで近い隅へ動かせ、覚える。`ame-ctl widget music <隅>`、`music-widget { corner … }`)
- **ロック画面**(Super+L、ext-session-lock + PAM。iOS / iPadOS のロック画面のような作り、`src/lock/lockui.zig`):
  - 眺める画面: くっきりした壁紙(オーロラ・雨はロック中も動き続ける)の上に日付・特大の時計・電池、
    再生中の曲(右下の小さなカード。ジャケットを押すと、iPhone / iPad のように真ん中の大きなジャケットとその色の背景に広がる: 回るレコードと液体のビジュアライザー、進み具合(クリック・ドラッグで移動)、前・再生・次のボタン、音量のつまみ(ドラッグ・ホイール、スピーカーで消音)。音量・曲送りのキーもそのまま効く。歌詞はダッシュボードと同じ見せ方で上に浮かぶ。広げたときに歌詞のある曲なら下に歌詞のアイコン(吹き出し)が出て、押すと Mac のミュージックのようにジャケットと操作が左へ寄り、右に歌詞の全部の行が並ぶ: 今の行が明るく、歌うのに合わせて流れる。ホイールで前後の行を見られ、4 秒触らなければ今の行へ戻る。行を押すとその所へ飛ぶ。歌詞の無い曲ではアイコンを出さない)、
    通知(通知センターと同じ履歴。新しい順に重なり、押すと広がる)、光が流れる「解除するには…」とホームバー
  - キーかクリックで入力画面へ: 背景がぼけて時計が小さく上へ、写真・名前・ガラスの入力欄。Esc か 12 秒で戻る
  - 解除すると**起動アニメの短い版**が流れ、ロゴから広がる六角形の内側からデスクトップが見える(`intro off`・`reduce-motion on` では水の波紋。ロック画面の最後の絵を写したオーバーレイを出してからロックを外す)
  - **顔認証**(ランチャーの「顔を登録」か `ame-ctl face enroll` で、パスワードで本人を確かめてから登録): ロック画面を触った時だけ(パスワードと同じ)カメラで顔を確かめてロックを外す。ログイン画面(greetd)でも使える(自作の PAM モジュール `pam_ame_face.so`。Linux と FreeBSD)。パスワードはいつでも使える
    - 照合は厳しめ: 赤外線カメラのみ(`require_ir`)、登録した顔の近い 2 つとの平均が cos ≥ 0.6 で 3 コマ続けて一致、続けて 3 回失敗したらパスワードで外すまで使わない
    - 赤外線カメラ(GREY を出すもの)でだけ登録・照合する(スマホの画面は赤外線では真っ暗に写る)。赤外線では顔が照明で十分明るいことも確かめる
    - 顔の検出は MediaPipe の BlazeFace、顔の特徴は OpenCV Zoo の SFace(どちらも Apache-2.0。初めて登録するときに取ってきて SHA-256 を確かめる)。ONNX を読むところも推論も**自作**(別のリポジトリ [ame-kagami](https://github.com/TatsuyaM2667/ame-kagami)(八咫鏡から)、手の認識と同じエンジン)。C++・Python・OpenCV は使わない
    - 登録した特徴は `~/.local/share/ame-shell/face.bin`(本人だけが読める)。画像は残さない。顔認証はパスワードより弱い(赤外線で印刷した写真・双子)ので、要らなければ `face { enabled off }`
- **鍵束(`ame-keyring`)**: Zed などのアプリが API キー・パスワードをしまう `org.freedesktop.secrets` を自前で持つ(gnome-keyring は要らない)。中身は `~/.local/share/ame-shell/keyring` に XChaCha20-Poly1305 で暗号化。いつも開いている鍵束なので、このユーザーで動くプログラムからは読める
  - Flatpak のアプリ(Flatpak 版の Zed など)は、鍵束に直接ではなく、ポータルの Secret(`org.freedesktop.portal.Secret`)を使います。ame-keyring はそのバックエンド(`org.freedesktop.impl.portal.Secret`)も持ち、アプリごとの秘密(64 バイトの乱数)を鍵束にしまって渡します。インストーラが `/usr/share/xdg-desktop-portal/portals/ame.portal` を置き、`river-portals.conf` で選びます(全ユーザー用のインストールのとき。NixOS は flake のモジュールが入れます)
- WASM ウィジェット(保存すると状態を保ったままホットリロード)
- `ame-ctl` でシェルを操作(キーバインドやスクリプトから)

## インストール

```sh
git clone https://github.com/TatsuyaM2667/SeoritsuOS && cd SeoritsuOS
sh install.sh            # 全ユーザー用(/usr/local + SDDM のセッション)。root 権限は doas / sudo で自動的に
sh install.sh --user     # 自分だけ(~/.local)。root 不要。SDDM には出ないので TTY から ame-session --river5 で起動
sh install.sh --uninstall [--user]
```

`install.sh` が依存パッケージ(Chimera Linux は apk、Arch 系は pacman、Fedora 系は dnf で自動。他のディストリは足りないものを表示。NixOS は flake)、Zig 0.13、Odin、River(無ければ River 0.5 をソースから)、ame-shell のビルドとインストールまで行います。
どのユーザーが実行しても構いません。doas / sudo が使えない人は自動で `--user` になります。全ユーザー用では、自分でビルドした River 0.5(`~/.local/opt/river-0.5`)も `/usr/local/opt` にコピーされ、他のアカウントからも River 0.5 のセッションが使えます。
ファイルマネージャ・端末・コードエディタは ame のアプリ(ame-filemanager・kuraokami・seoritsu)を GitHub から取ってきてビルドし、`~/.local` に入れます(下の「ame のアプリ」)。

### Chimera Linux(新規インストールから)

Chimera のリポジトリには River 0.3 が無いので、`install.sh` が River 0.5 をソースからビルドし、ame-shell がウィンドウマネージャを兼ねるセッション(「SeoritsuOS」)だけを入れます。

1. 一般ユーザー(wheel グループ、doas が使える)でログインし、ソースを取ってくる
   ```sh
   doas apk add git
   git clone https://github.com/TatsuyaM2667/SeoritsuOS && cd SeoritsuOS
   ```
2. `sh install.sh` を実行する。次のことを順に行います
   - **パッケージ**(`doas apk add`): ビルドに要るもの(clang・llvm-devel・linux-headers・pkgconf・wayland / mesa / libdrm / xkbcommon / freetype / harfbuzz / fontconfig / dbus / linux-pam・openssl の -devel。openssl は入っている版(4 か 3)に合わせます)、
     River 0.5 のビルドに要るもの(wlroots0.20-devel など)、動かすのに要るもの(greetd・foot・mesa-dri・polkit・pipewire・wireplumber・libpulse・ffmpeg・sdl3・libarchive-progs・util-linux-rfkill・networkmanager・bluez・xdg-desktop-portal(-gtk・-wlr)・fonts-noto-sans-cjk-otf・fonts-nerd-jetbrains-mono・fonts-nerd-symbols-only・adwaita / hicolor のアイコンテーマ)。
     どれかが入らないとそこで止まります(足りないまま進めて、スクショや波形が動かないことが無いように)
   - Zig 0.13 と Odin、River 0.5 のビルド、**ame のアプリ**(ame-filemanager・kuraokami・seoritsu)のビルド、ame-shell のビルドとインストール
   - **インストール後の設定**(1 つずつ `[y/N]` で確認。`--yes` で全部、`--no-setup` で何もしない):
     video・input グループへの追加 / networkmanager・bluetoothd を次の起動から有効に / ログイン画面を ame-shell(greetd)に /
     wheel グループが NetworkManager を操作できる polkit のルール(`/etc/polkit-1/rules.d/50-networkmanager.rules`。無いと Wi-Fi パネルから接続できません)
   - **音のユーザーサービス**: pipewire・pipewire-pulse・wireplumber が有効か確かめ、確認してから `dinitctl --user enable` する
3. 最後の確認結果に `WARNING` が無いことを見て、再起動する。ame-shell のログイン画面(ロック画面と同じ見た目)が出ます

確認結果は、TTY(`TERM=linux`)では日本語が豆腐になるので英語で出します(`AME_ASCII=1` でも英語)。断った設定は最後に「あとで root で行うコマンド」として表示します。
インストールの中身だけを確かめるには `sh session/install-session.sh --dry-run`(何も書き込みません)。

**SDDM と、そのために入った KDE Plasma を消す**: ログイン画面は ame-shell(greetd)なので SDDM は要りません。Chimera の sddm は、既定のテーマ(plasma-desktop)とコンポジタ(kwin)のために KDE Plasma 一式(800 以上・約 2.5GB)を引き込んでいます。
ログイン画面を ame-shell にした後(`sh install.sh` の確認、または `doas sh scripts/greeter-setup.sh`)なら、次で消せます(Dolphin・Konsole・Okular・Kate なども消えます。ファイルマネージャ・端末・エディタは ame のアプリ):
```sh
# ame-shell が使うもの(KDE と一緒に入っていたもの)は残すよう明示する。'!sddm' は「sddm を入れない」の指定
doas apk add greetd greetd-dinit ffmpeg mpv-libs libpulse sdl3 libarchive-progs xwayland upower power-profiles-daemon '!sddm'
```
消す前に `apk add --simulate …`(同じ引数)で消えるものを確かめられます。SDDM をまた入れるときは `doas apk del '!sddm'` で指定を外してください。

### Arch Linux
`sh install.sh` が Arch(と EndeavourOS / Manjaro など Arch 系)を見つけると `scripts/install-arch.sh` を使います。River 0.5・Odin・wlroots 0.20 も公式リポジトリにあるので、pacman で入れて(AUR は使いません)、sddm・NetworkManager・bluetooth を有効にし(ほかのログイン画面が有効ならそのまま)、ame-shell をビルドしてインストールします。Zig だけは 0.13 が必要なので公式の配布物を `~/.cache` に取ってきます。

AUR からも入れられます(`packaging/aur/ame-shell-git` の PKGBUILD。依存は公式リポジトリのものだけ、Zig 0.13 は公式の配布物を SHA-256 で確かめて使います):
```sh
yay -S ame-shell-git        # または paru -S ame-shell-git
```
パッケージはファイルを置くだけなので、ログイン画面・サービス・グループは入れた後に表示される手順で設定します(`sudo sh /usr/share/ame-shell/greeter-setup.sh --prefix /usr --user "$USER"` など)。
Bluetooth のイヤホンの音には `pipewire-audio`、バーのアイコンには `ttf-nerd-fonts-symbols` が要ります(どちらもインストーラが入れます)。PipeWire のユーザーサービスは `systemctl --user` で確かめます。

### Fedora
`sh install.sh` が Fedora(と Fedora 系)を見つけると `scripts/install-fedora.sh` を使います。River 0.5 と wlroots 0.20 は公式リポジトリにあるので、dnf で入れます。そのあと NetworkManager と bluetooth を有効にし、ame-shell をビルドしてインストールします。
Odin は Fedora に無いので、clang と llvm-devel でソースからビルドします(数分)。Zig 0.13 は公式の配布物を `~/.cache` に取ってきます。
Fedora Workstation に入っている tuned-ppd は、power-profiles-daemon と同じ窓口を持っています。入っていればそれをそのまま使います。

### NixOS / Nix
`/usr` に入れる作りではないので、flake(`flake.nix`)で入れます。NixOS ではモジュールを読み、`programs.ame-shell.enable = true;` にします。ログイン画面も ame-shell にするなら `programs.ame-shell.greeter = true;` も書きます。くわしくは [docs/nixos.md](docs/nixos.md) にあります。
リポジトリの一番上の [`flake.nix`](flake.nix) が、パッケージ(`packages.<system>.default`)と NixOS のモジュール(`nixosModules.default`)を出します。使う nixpkgs と Zig 0.13 の版は `flake.lock` で決まっています。

試す・自分用に入れる(NixOS 以外の Nix でも):
```sh
nix build github:TatsuyaM2667/SeoritsuOS -L          # ./result にビルドするだけ
nix profile install github:TatsuyaM2667/SeoritsuOS   # 自分用に入れる
ame-session --river5                                # TTY から起動
```

NixOS(`/etc/nixos/flake.nix`):
```nix
{
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  inputs.ame-shell.url = "github:TatsuyaM2667/SeoritsuOS";

  outputs = { nixpkgs, ame-shell, ... }: {
    nixosConfigurations.myhost = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        ./configuration.nix
        ame-shell.nixosModules.default
        {
          programs.ame-shell.enable = true;   # ame-shell・River・PAM(ロック画面)・PipeWire・NetworkManager など
          programs.ame-shell.greeter = true;  # ログイン画面も ame-shell(greetd)に
        }
      ];
    };
  };
}
```
`sudo nixos-rebuild switch --flake /etc/nixos#myhost` で入ります。更新は `nix flake update ame-shell` してから、同じ `nixos-rebuild` をもう一度実行します(`ame-update` は NixOS では使いません)。
自分用に入れただけではロック画面の PAM が作られないので、NixOS では `security.pam.services.ame-shell = {};` を書いてください。

### 画面の拡大率・端末
- **拡大率は自動**(River 0.5 のセッション、`wlr-randr` を使用): 画素の細かさを作者の環境(14 インチ 1920x1200、拡大率 1)と比べて 0.25 刻みで決めます。ふつうの画面は 1 のまま、14 インチ 2880x1800 なら 1.5、13 インチ 4K なら 2。
  自分で決めるときは `~/.config/ame-shell/output-scale` に `1.5` や `eDP-1 1.5`(画面ごと)、`off` で自動設定なし。
- **端末(kuraokami)とシェル(zsh)**: Super+Return で `ame-terminal` が ame の端末 kuraokami を開きます。無ければ ghostty、foot の順。
  - ghostty は既定では入れません(`sh install.sh --ghostty` で、Chimera では公式のソースから Zig 0.17 でビルドします。GTK4・libadwaita の開発ファイルも入ります)
  - ghostty の設定: 自分の `~/.config/ghostty/config` が無ければ ame-shell のもの(`data/ghostty/config`: 夜空の紺に半透明、JetBrainsMono Nerd Font、ame の 16 色、タイトルバーなし、2 つ目からの窓はすぐ開く)
  - 端末の中のシェルは zsh(ログインシェルは変えません)。自分の `~/.zshrc` が無ければ ame-shell の設定(`data/zsh/.zshrc`): 2 行のプロンプト(場所・git のブランチと状態・かかった時間・終了コード・時刻)、矢印で選べる補完、↑↓ で入力中の文字から始まる履歴、灰色の候補(zsh-autosuggestions)、色分け(zsh-syntax-highlighting)、fzf(Ctrl+R)・zoxide(`z`)・eza(アイコン付きの `ls`)。足したい設定は `~/.config/ame-shell/zshrc.local` に
  - 開くと最初に `fastfetch` を表示します(`AME_FASTFETCH=0` で無効)
- **ブラウザのメモリ**(`ame-browser-tune`): Firefox 系(Zen・Firefox・LibreWolf・Floorp。Flatpak 版も)のプロファイルの `user.js` に、メモリを溜め込まないための設定を入れます。インストーラと `ame-update` が入れ、ブラウザを開き直すと効きます。
  - 入れる設定は、表示中のタブの速さを落とさないものだけです。
    - 裏のタブは、空きメモリが 20% を切ったとき(Zen なら、30 分使わないときも)外します。戻ると読み直します。
    - デコードした画像の置き場(既定はメモリの 1/4 まで)は 512MB まで、戻る用に取っておくページは 2 つまで、メモリのキャッシュは 128MB までにします。
  - `ame-browser-tune --check` で入っているかを見られ、`--undo` で入れたまとまりだけを外せます(自分の `user.js` の行には触りません)。
  FreeBSD では、インストーラと ame-update が `~/.config/foot/foot.ini` と `~/.config/fastfetch/config.jsonc`(いつもの大きいロゴ)をこの設定で上書きします(元のファイルは `*.ame-bak`)。
- **日本語入力(fcitx5 + Mozc)**: Chimera には Mozc のパッケージが無く、FreeBSD も quarterly に無いことがあるので、`sh install.sh --mozc` でソースからビルドして入れます(10〜20 分。`scripts/build-mozc.sh`)。Arch は pacman で入ります
- カーソルは未設定なら 24px(Adwaita)。
- **タッチパッド**: タップでクリック(設定 `shell { tap-to-click on|off }`、River 0.5 のセッション。変更はログインし直すと反映)。
  FreeBSD はインストーラが I2C(ig4・iichid・hmt)と PS/2(psm の Synaptics / Elantech)のドライバを設定します。後からは `doas sh scripts/freebsd-touchpad.sh`(再起動後に有効)、状態の確認は `sh scripts/freebsd-touchpad.sh --check`。
- **Bluetooth(FreeBSD)**: インストーラと ame-update が、内蔵アダプタのファームウェア(Realtek: rtlbt-firmware / Intel: iwmbt-firmware)・ng_ubt・hcsecd / sdpd / bthidd を設定します。後からは `doas sh scripts/freebsd-bluetooth.sh`、確認は `--check`。機器のペアリングは今のところ端末で `doas bluetooth-config scan`(マウス・キーボード)。
- **無線のブロック解除**: Linux ではセッションの開始時に `rfkill unblock all`(と `bluetoothctl power on`)。ログイン直後は `/dev/rfkill` の権限がまだ付いていないことがあるので、裏で数秒おきに試します。Bluetooth の電源を設定パネル・サイドバーから入れるときも、先にブロックを外します。
- **ログイン画面**: ame-shell 自身が描く(greetd + `ame-greeter`、`src/lock/greeter.zig`)。**ロック画面と同じ見た目と動き**で、SDDM は要りません。
  - greetd が greeter 用のユーザー(Chimera: `_greetd`)で River 0.5 + ame-shell をログイン画面のモードで起動し、パスワードが合うと greetd がセッション(既定は「SeoritsuOS」)を始めます
  - 写真の左右の ‹ › でユーザー、左下でセッションを切り替え、右下に再起動・電源オフ。最後にログインした人が最初に出ます
  - 背景と写真は、ユーザーごとの置き場 `/var/lib/ame-shell/greeter/<ユーザー>`(FreeBSD は `/var/db/…`)から。ame-shell が起動したとき・壁紙を変えたとき・ロックしたときに、壁紙(画像なら絵、オーロラ・雨なら種類だけ)・ぼかした背景・写真・アクセント色をそこへ書きます(root は要りません。この置き場は誰でも読めます)
  - 入れ方: `sh install.sh`(インストール後の設定で確認)、または `doas sh scripts/greeter-setup.sh`(`--dry-run` で内容だけ表示)。`/etc/greetd/config.toml` を書き換え(元は `.ame-bak`)、次の起動から sddm の代わりに greetd を使います
  - ログイン画面が出ないときは TTY(Ctrl+Alt+F2)でログインして `doas sh scripts/greeter-setup.sh --undo`(SDDM に戻す)。ログは `/var/lib/greetd/ame-greeter.log`
  - 試す: Debug ビルド(`zig build`)で `AME_GREETER=1 AME_GREETER_FAKE=1`(パスワード `ame` で成功したことにする)にすると、ネストした River の中に出せます(入れる版では効きません)
- **SDDM を使う場合**(FreeBSD など): ロック画面と同じ見た目の SDDM のテーマ(`data/sddm/ame`)も用意しています。
  - **背景・写真・アクセント色は ame-shell が書き出す**: インストーラがユーザーごとの置き場 `/var/lib/ame-shell/greeter/<ユーザー>`(FreeBSD は `/var/db/…`)を作り、ame-shell が起動したとき・壁紙を変えたとき・ロックしたときに、ぼかした壁紙(ロックしたときはロック画面の背景そのもの)・ユーザーの写真・アクセント色をそこへ書きます。root は要らず、次のログイン画面から反映されます。この置き場は誰でも読めます(ぼかした壁紙と写真が入るため)。
  - まだ書き出していないときは、壁紙の画像(動画なら 1 コマ目)をぼかしたもの、オーロラ・雨ならオーロラ風の背景。
  - **SDDM の設定を上書き**: `/etc/sddm.conf.d/zz-ame.conf`(既定と他の conf.d より後に読まれる)でテーマを ame に。`/etc/sddm.conf` にテーマなどの指定があれば、元を `.ame-bak` に残してその行を無効にします。
  - **軽いコンポジタ**: Chimera の既定ではログイン画面が kwin_wayland の上で動き重いので、weston があれば `weston --shell=kiosk` に替えます(キーボード配列は `~/.config/ame-shell/xkb-layout` → X11 の設定 → `localectl` の順に渡す)。
  - 入れ方: `sh install.sh`(インストール後の設定で確認)、または `doas sh scripts/sddm-theme.sh`(`--dry-run` で内容だけ表示、`--no-compositor` でコンポジタは変えない)。FreeBSD はインストーラと ame-update が入れます。元に戻すのは `sh install.sh --uninstall`。
  - ログイン画面が出なくなったときは、TTY(Ctrl+Alt+F2)でログインして `doas rm /etc/sddm.conf.d/zz-ame.conf` で元の設定に戻ります。
  - SDDM のテーマは QML でしか書けないため、ここだけ QML を使っています。

### アップデート(ame-update)

```sh
ame-update            # OS のパッケージ(FreeBSD は pkg、Chimera は apk)→ ame-shell(git pull → ビルド → インストール)→ 再起動
ame-update --check    # 更新があるかを見るだけ
ame-update --no-pkg   # ame-shell だけ(--no-self でパッケージだけ)
ame-update --no-apps  # ame のアプリ(ame-filemanager・kuraokami・seoritsu)は更新しない(既定では GitHub の最新にする。最新が入っていれば作り直さない)
```

ランチャーで `>` → 「アップデート」からも実行できます(端末が開きます)。root が必要な作業は doas → sudo → su の順に使える方で行います。
ソースに手元の変更があっても、新しい変更とぶつからなければそのまま更新します。ぶつかるときは止まって、変更のあるファイルを表示します。動いている ame-shell は新しい版で起動し直します(窓とワークスペースはそのまま)。

**`Not possible to fast-forward` や「手元のコミットと分岐しています」で止まるとき**: 2026-11-27 にリポジトリの履歴を書き直したため、それより前に入れた `ame-update` は自分では更新できません。1 度だけ次を実行してください(手元の変更は `git stash` に残ります)。次からは `ame-update` だけで更新できます。

```sh
cd "$(head -n 1 /usr/local/share/ame-shell/source)"   # git clone した場所
git stash; git fetch && git reset --hard '@{u}' && sh session/ame-update
```

### FreeBSD(14 / 15、amd64)

```sh
pkg install -y git && git clone https://github.com/TatsuyaM2667/SeoritsuOS && cd SeoritsuOS
sh install.sh            # = sh scripts/install-freebsd.sh(完全自動)
```

パッケージ(River・SDDM・Xorg・Wayland・フォント・日本語入力)、GPU ドライバ(amdgpu / i915kms / nvidia-drm を自動判別)、dbus / seatd / sddm の有効化、video グループ、
Zig 0.13(公式の配布物)と Odin(配布物が無いのでソースからビルド。数分)の用意、ame-shell のビルドとインストールまで行います。終わったら再起動すると SDDM に「SeoritsuOS」が出ます。
オプション: `--no-gpu`・`--no-ja`・`--no-super-tap`・`--jobs N`・`--yes`(`sh scripts/install-freebsd.sh --help`)。

FreeBSD での違い:
- FreeBSD の `river` パッケージは 0.4 以降なので、ame-shell がウィンドウマネージャを兼ねるセッション(ウィンドウアニメーションつき)だけになります
- 電池・CPU・メモリ・温度は sysctl、音量は PipeWire が無ければ `mixer(8)`、明るさは `backlight(8)`、機種名は SMBIOS(kenv)から
- ロック画面(Super+L)は Linux と同じ ame-shell のもの。FreeBSD の pam_unix は root でないとパスワードを照合できないので、照合だけを小さな setuid の補助 `ame-auth`(`/usr/local/libexec/ame-shell/ame-auth`、PAM のサービスは `/usr/local/etc/pam.d/ame-shell`)に任せます。インストーラ(root で `sh install.sh`)が入れます。`ame-auth` が無いときはロックせず、入れるよう知らせます(swaylock には頼りません)
- 音は PulseAudio(セッションの開始時に動いていなければ起動)。充電の残り時間は `acpiconf -i 0`、USB メモリ・SD カードの通知は devd から
- Wi-Fi のパネルは wpa_supplicant(`wpa_cli`)、Bluetooth は netgraph + hcsecd。Bluetooth の機器の追加は root の `bluetooth-config` なので端末で行います(BlueZ が無いため、Linux のようなパネルからのペアリングはできません)
- ログイン画面は SDDM(greetd が FreeBSD の quarterly に無いため。テーマはロック画面と同じ見た目)

### 手動でビルドする

必要: Zig 0.13、Odin、wayland-scanner、wayland / EGL / GLESv2 / xkbcommon / freetype / harfbuzz / fontconfig / dbus の開発ファイル(FreeBSD は加えて libepoll-shim・libinotify)。
ame の小さな道具(同梱)のために: OpenSSL の開発ファイル(`ame-yatagarasu` の通信の暗号)、libpulse(実行時に読む。`ame-uzume`・`ame-hamon`)。
実行時に使うもの: PipeWire(pipewire-pulse)と libpulse(音の道具が実行時に読む)・NetworkManager と BlueZ(コマンドは使わず D-Bus で直接)・logind / elogind(明るさ)・power-profiles-daemon・`rfkill`・`xdg-desktop-portal` と `-gtk`(ユーザーの写真を選ぶ画面)・`libmpv`(動画壁紙、任意)・`ffmpeg`(動画のサムネイルと録画、任意)。
フォント: 日本語(Noto Sans CJK)と Nerd Font のアイコン(JetBrainsMono Nerd Font か Symbols Nerd Font)。無いと起動時にログ(`session.log`)へ入れるパッケージ名を出します。
音を拾えない(PipeWire / PulseAudio が無い)ときはメディアの波形の場所に理由を表示します。cava・playerctl・grim・slurp・wl-clipboard・wf-recorder・swaylock・brightnessctl・powerprofilesctl・wpctl・curl・nmcli・bluetoothctl は使いません(ame-shell の中か、ame の小さな道具が行います)。もう要らないパッケージや KDE の古い設定は `sh scripts/cleanup-old.sh` で消せます。

```sh
zig build -Doptimize=ReleaseFast     # zig-out/bin/{ame-shell,ame-ctl,ame-auth}, zig-out/share/ame-shell/
zig build test
sh session/install-session.sh        # インストールだけ(--user / --dry-run / --destdir DIR も可)
# Linux から FreeBSD 向けに試しビルド: zig build -Dtarget=x86_64-freebsd --sysroot <FreeBSD の root> --libc <libc.txt>
```

### セッション

SDDM に追加されるセッション:

| セッション | 内容 |
|---|---|
| **SeoritsuOS (River 0.5)** | ame-shell がウィンドウマネージャを兼ねる。ウィンドウアニメーションあり。River 0.5(`/usr/local/opt/river-0.5`・`~/.local/opt/river-0.5`・PATH の River 0.4 以降)|
| **SeoritsuOS** | River 0.3 + ame-shell(River 0.3 が入っているときだけ)|

River 0.3 が無いシステム(Chimera Linux・FreeBSD など)では、River 0.5 のセッションだけが「SeoritsuOS」という名前で入ります。
セーフモード(River 0.3 + foot だけ)は廃止しました。以前の版で入れた「SeoritsuOS (Safe Mode)」は、入れ直すと消えます。
`ame-session` は、頼まれた River が無ければもう一方(0.3 ⇔ 0.5)で起動します。

入るものは `/usr/local/share/ame-shell/installed-files`(自分用は `~/.local/share/ame-shell/installed-files`)に記録され、`sh install.sh --uninstall` で元に戻せます。
ログは `~/.local/state/ame-shell/session.log`。

インストールせずに試す(今のセッションの中にウィンドウとして開く):
```sh
PATH=$PWD/zig-out/bin:$PATH AME_SESSION_NESTED=1 session/ame-session --river5
```

### Bluetooth イヤホン(AirPods など)が繋がらないとき
`br-connection-refused` で繋がらない・すぐ切れる場合は、`doas sh session/bt-airpods-fix.sh` で BlueZ を従来の Bluetooth(BR/EDR)接続に切り替えてから、ペアリングし直してください(`--undo` で元に戻せます)。

設定パネルからのペアリングは、ブロック解除(rfkill)→ 電源 → ペアリング可 → エージェント(`NoInputNoOutput`)つきのペアリング → 信頼 → 接続 → 音の出力先の切り替え、の順に行います(BlueZ を D-Bus で直接。bluetoothctl は使いません。`src/platform/netdbus.zig`)。認証に失敗したら一度ペアリングを消してやり直します。
つながったのに音が出ないときは、パネルに理由が出ます(`ame-uzume` が無い、PipeWire が動いていない、Bluetooth の音声のプラグインが無い: Arch は `pipewire-audio`)。

音が電話のようにガサガサになるのは、アプリがマイクを開いた瞬間に通話用(HFP、モノラル 16kHz)に切り替わるためです。設定パネルから接続すると、この自動切り替えを止めます(`wpctl settings --save bluetooth.autoswitch-to-headset-profile false`)。通話でイヤホンのマイクを使うときは、音量のポップアウトで入力をイヤホンに切り替えてください。それでも戻らないとき(つないだまま WirePlumber を再起動したあとなど)は、ダッシュボードの「ヘッドホン」タブの「音楽用につなぎ直す」を押すか、いちど切断してつなぎ直してください。

## キー操作(River 0.5 セッション)

| キー | 動作 |
|---|---|
| Super(単独で押して離す)/ Super+D | ランチャー |
| Super+Return / Super+T | 端末(kuraokami。無ければ ghostty、foot)|
| Super+A / Super+N / Super+U | ダッシュボード / 通知センター / ユーティリティ |
| Super+C | AI チャット(右から生えるパネル) |
| Super+Escape | セッション(ロック・ログアウト・再起動・電源オフ。危険な操作は 2 回押し)|
| Super+L | ロック |
| Super+Shift+W | 壁紙ピッカー |
| Super+E | ファイルマネージャ(ame-filemanager。無ければ Thunar、それも無ければフォルダを開く既定のアプリ)|
| Super+Q / Super+F / Super+Space | 閉じる / 全画面 / フロート |
| Super+M | 最小化(縦バーのワークスペース番号の下へ吸い込まれてアイコンになる。押すとそのワークスペースで元に戻る。アプリの最小化ボタン・縦バーのウィンドウ名のクリックでも) |
| Super+J・K / Super+Shift+J・K | フォーカス / 入れ替え(並び順)|
| Super+矢印 / Super+Shift+矢印 | その向きの窓へフォーカス / その向きの窓と入れ替え(Hyprland の movefocus・movewindow)|
| Super+Ctrl+H・L / Super+Ctrl+J | フォーカス中の窓のいる分け目の比率 / 分け目の向きを逆に(左右 ⇔ 上下)|
| Super+1〜9 / Super+Shift+1〜9 / Super+Alt+1〜9 | ワークスペース切替 / 窓を移動 / 窓を移動して自分も移る |
| Super+Ctrl+1〜9 | ワークスペースの表示を足す |
| Super+P / Super+Shift+P | スクラッチパッド |
| Super+O | オペレーションスペース(ニュース・脆弱性・相場の作戦室)。もう一度押すと前のワークスペースへ |
| Super+ドラッグ(左 / 右)/ Super+中クリック | 移動 / 大きさ変更(タイルの窓はタイルのまま、近い辺の分け目を動かす)/ フロート |
| Super+Alt+ドラッグ | タイルのまま移動(重ねたタイルと入れ替え・別の画面へ) |
| タイトルバーをドラッグ | 窓をタイルから外して浮かせる(ひと回り小さくなる)。浮いた窓は、つかんで動かすと紙のようにたわみ、離すとすーっと元の形に戻る(AME_WOBBLE=0 で無効)。浮いた窓は縁をドラッグで大きさを変更。縁(窓のすぐ外側)かタイトルバーのダブルクリック・画面の上の端へドラッグ・Super+Space でタイルに戻す |
| Print / Shift+Print / Super+Print | 範囲 / 全画面のスクリーンショット(~/Pictures/Screenshots + クリップボード)/ 全画面をクリップボードだけ。ame-shell が自前で撮る(止めた画面の上でドラッグ、Enter で全体、Esc でやめる)。ext-image-copy-capture の無い River 0.3 などでは grim・slurp・wl-copy を使う |
| Ctrl+Print / Ctrl+Shift+Print | 範囲を選んで録画 / 範囲を選んで GIF に(~/Videos。録画中にもう一度押すと止める。`ame-ctl record region|gif|toggle|stop`)|
| 音量・明るさ・メディアキー | OSD つき |
| Super+Shift+R | ame-shell を読み込み直す(更新を入れた後に。窓はそのまま)|
| Super+Shift+E | セッションを終了 |

River 0.3 セッションのキーは `session/ame-river-init`(追加設定は `~/.config/ame-shell/river-extra.sh`)。

## 設定

`~/.config/ame-shell/config.ame`(無ければ `share/ame-shell/config.ame`)。**保存した瞬間に反映**されます。

```
shell {
  layout caelestia              // caelestia | classic(上部の横バー)
  ui-scale 1.25
  intro on                      // 起動アニメ「映る波紋」: on | off | short(波紋から)
  logo seoritsu                 // 縦バーの左上: seoritsu | os(OS のロゴ)
  reduce-motion off             // on: 起動・終了・ロックのアニメを出さない
  super-launcher on
  weather-location "Sapporo"    // 省略すると IP アドレスから推定
}
theme {
  auto-color on                 // 壁紙から配色を作る
  media-accent on               // 再生中はアルバムアートの色に
  blur 3
}
wallpaper {
  mode aurora                   // aurora | rain | image
  // image "~/Videos/rain.mp4"  // 画像・GIF・動画
  transition random             // ripple | circle | slant | shards | random
  fps 30
  battery-fps 12
}
```
全項目は `data/config.ame` を参照。

### 環境変数と自動起動(`~/.config/ame-shell/environment`・`autostart`)

| ファイル | 読むもの・時期 | 例 |
|---|---|---|
| `~/.config/ame-shell/environment` | `ame-session` がログインのたびに sh の `.` で読む。`export` した変数は River・ame-shell・すべてのアプリと D-Bus から起動されるものに渡る | `share/ame-shell/examples/environment`(`data/examples/environment`)|
| `~/.config/ame-shell/autostart` | River の init がセッションの開始時に 1 回実行する(画面と D-Bus の準備の後)。実行権限が無ければ `sh` で | `share/ame-shell/examples/autostart`(`data/examples/autostart`)|

```sh
mkdir -p ~/.config/ame-shell
cp /usr/local/share/ame-shell/examples/environment ~/.config/ame-shell/environment   # 日本語入力の変数など
cp /usr/local/share/ame-shell/examples/autostart ~/.config/ame-shell/autostart       # fcitx5 -d --replace など
```

例の中身(日本語入力): `XMODIFIERS=@im=fcitx`、`QT_IM_MODULES="wayland;fcitx"`、autostart で `fcitx5 -d --replace`。変更は次のログインから有効です。
`river-extra.sh` / `river5-extra.sh`(River の init が `.` で読む)も引き続き使えますが、アプリ全体に渡したい変数は `environment` に書いてください。

**Flatpak**: `ame-session` が `XDG_DATA_DIRS` に `~/.local/share/flatpak/exports/share` と `/var/lib/flatpak/exports/share` を足すので、Flatpak のアプリもランチャーにアイコンつきで出ます。

**ポータル**(ファイルを開く画面・画面共有): `ame-session` が `XDG_CONFIG_DIRS` の先頭に置く `share/ame-shell/xdg` に `xdg-desktop-portal/river-portals.conf` を入れています(既定は gtk、Screenshot と ScreenCast は wlr)。自分の `~/.config/xdg-desktop-portal/river-portals.conf` があればそちらが優先されます。

**画面共有**(Meet・Discord・ExamGuard のような試験の監視など、ブラウザから画面を見せるもの): 見せる画面・窓は ame-shell が下から出す一覧で選びます(Esc で断る)。「画面全体」を求めるサイトでは、ブラウザで「画面全体」(Entire Screen)を選んでから、一覧で「画面全体を共有」を選びます。Chromium で小さい見本をクリックしても「共有」が押せないときは、Tab キーで見本を選んでください。仕組みは `xdg-desktop-portal-wlr` が `ame-ctl share-pick` を呼ぶもので、設定は `share/ame-shell/xdg/xdg-desktop-portal-wlr/config` です。自分の `~/.config/xdg-desktop-portal-wlr/` があればそちらが優先されます。
ユーザーの D-Bus はログアウトしても残るため、前のセッションのポータルが画面を出せないまま残ることがあります。River の init はセッションの開始時に自分のポータルを止めて、今の環境で起動し直します。

**ユーザーの写真**(ダッシュボード左上の丸): 押すと `~/Pictures` の画像が並びます。ほかの場所の写真は「ファイルから選ぶ…」(O キー、`ame-ctl avatar pick`)でファイル選択の画面から。`~/Pictures` に画像が無ければ、すぐにファイル選択の画面を開きます。

**カレンダー**(ダッシュボードの予定): 予定の札の「つなぐ」、または端末の `ame-cal login …` でつなぎます。iCloud と Google など、いくつでもつなげ、まとめて並びます。

- **Google を見るだけ(準備なし)**: `ame-cal login ics google`。Google カレンダーの設定にある「iCal 形式の非公開 URL」を貼り付けます。この URL を知っている人は誰でも予定を読めるので、ほかの人に渡さないでください。
- **`.ics` の URL・ファイル(見るだけ)**: `ame-cal login ics`。`https://` か `webcal://` の URL、または書き出した `.ics` ファイルの場所を入れます。
- **声かけ**: 予定の 10 分前(終日の予定は朝 8 時から)に、3D のキャラクターが手前に出てきて知らせ、通知も出ます。キャラクターがいないときと、AI を使っている間は、通知だけです。時間は `config.ame` の `calendar { remind 10 }` で変えられ、`off` でやめます。

- **足す・変える・消す**: 札の「＋ 足す」か、並んでいる予定を押します。日はカレンダーを押しても選べ、時刻は `10:00-11:30`・`9時半〜10時` のように打つか、欄の上のホイールで 15 分ずつ動かします。Tab で次の欄、Enter で保存、Esc でやめる。
- くり返しの予定は、変えるのは**その回だけ**、消すのはその回か全部かを選べます。くり返しの予定を新しく作る・全部の回をまとめて変えるのは、まだできません。
- 書き換えるのは変えた項目だけで、通知や説明などはそのまま残ります。ほかの端末で先に変わっていたら、上書きせずにやめて知らせます。参加者のいる予定は、相手に知らせが届くことがあります(サーバーが送ります)。
- 書き込めるのは、つながっているときだけです。

- **iCloud**: Apple Account のパスワードではなく、[account.apple.com](https://account.apple.com) の「アプリ用パスワード」で作ったものを入れます。
- **Google に書き込みもする**: 自分用の接続の ID が要ります。[Google Cloud](https://console.cloud.google.com) でプロジェクトを作り、「CalDAV API」を有効にし、OAuth 同意画面を設定して、種類が「デスクトップ アプリ」の OAuth クライアントを作ります。`ame-cal login google` にその ID とシークレットを入れると、ブラウザで許可を聞かれます。同意画面の公開ステータスが「テスト」のままだと、許可が 7 日で切れます(「本番環境」にする)。
- ほかの CalDAV(Nextcloud など): `ame-cal login caldav https://…`
- パスワードや許可は鍵束(`ame-keyring`)にだけ入れ、送る先はつないだサーバー(https)だけです。予定は `~/.cache/ame-shell/calendar.json`(自分だけが読める)に覚えるので、つながっていなくても見られます。やめるときは `ame-cal logout`(鍵束と、覚えた予定からも消えます)。
- 取り直すのは、ダッシュボードを開いたとき(前から 15 分以上たっていれば)と、右上の丸い矢印を押したとき。

**メール**(`ame-fumi`): 複数のメールをまとめて読む・送る、軽い独立したアプリです。ランチャーの「メール」か、ダッシュボードの未読の札から開きます。

- **つなぐ**: `ame-fumi login icloud`([アプリ用パスワード](https://account.apple.com))、`ame-fumi login gmail`([アプリ パスワード](https://myaccount.google.com/apppasswords)。2 段階認証が要ります)、`ame-fumi login google`(カレンダーの「Google に書き込みもする」と同じ、自分用の接続の ID で許可する)、ほかは `ame-fumi login imap imap.example.org:993 smtp.example.org:465`。いくつでもつなげ、「すべての受信箱」にまとめて並びます。
- **読む**: ↑↓(j / k)で選び、Enter で開く。新しいメールは待っている間に届きます。`/` で探す、r 返信、a 全員に返信、f 転送、e アーカイブ、Del ゴミ箱、u 未読に戻す、s ★、c 新しいメール(Ctrl+Enter で送る)。添付は押すと「ダウンロード」に置きます。書いている間は Ctrl+Z で取り消し、Ctrl+Shift+Z でやり直し。
- **安全**: 証明書を確かめられないサーバーとは話しません。HTML のメールは文字だけにし、外の画像やスクリプトは読みません(開いたことが相手に伝わらない)。リンクは、本当の行き先を見せてから開きます。差出人の名前に別のアドレスが書いてあるときと、見えている文字と行き先が違うときは、注意を出します。
- **送る**: 1 通は 1 回だけ送ります。途中で切れて送れたか分からないときは、送り直さずにそう知らせ、書いたものを残します。「添付」でファイルを付けられます(合わせて 18MB・20 個まで。押すと外れる)。転送では、元の添付も付きます。
- パスワードや許可は鍵束(`ame-keyring`)にだけ入れます。前に見たメールは `~/.cache/ame-shell/mail/`(自分だけが読める。暗号化はしていません)に覚えるので、つながっていなくても読めます。やめるときは `ame-fumi logout`(鍵束と、覚えたメールからも消えます)。
- まだできないこと: 文字の飾り、ファイルを引っぱってきて付ける。

## ame-ctl

```
ame-ctl launcher toggle|open [検索語]|close
ame-ctl dashboard toggle|open|close|dashboard|media|performance|workspaces|headset
ame-ctl network | bluetooth | wallpaper-picker | session | sidebar | utilities | close-all
ame-ctl volume up|down|mute|<0-100>      ame-ctl brightness up|down
ame-ctl wallpaper aurora|rain|<画像・GIF・動画のパス>
ame-ctl accent '#ff88aa'|reset           ame-ctl notify <テキスト>
ame-ctl workspace <1-9>                  ame-ctl window close|fullscreen|float|focus-next|…(River 0.5)
ame-ctl screenshot region|full|clip      ame-ctl avatar pick
ame-ctl media play-pause|next|previous    ame-ctl net wifi|saved|radio|ssid|bt|bt-devices
ame-ctl hand on|off|toggle|status        (ハンド操作)
ame-ctl airpods on|off|toggle|status     (AirPods の頭の動きで操作)
ame-ctl headset [番地]                   (ダッシュボードの「ヘッドホン」タブを開く)
ame-ctl face enroll|clear|status        (顔認証: 顔を登録・消す)
ame-ctl widget music <隅|on|off>       (ホーム画面の曲のウィジェット: top-left / top-right / bottom-left / bottom-right)
ame-ctl lock [now] | reload | widgets reload | stats | restart | quit
ame-ctl watch                            (出来事を 1 行 1 つの JSON で流し続ける: workspace・focus・window・notification・media・lock)
```

## WASM ウィジェットを書く

`widgets/*.zig` を参照。`widgets/ame.zig`(SDK)の `rect/grad/glass/text/arc/art` で描画命令を積み、`ame.store` から時刻・システム・メディアの値を読みます。`zig build` で `share/ame-shell/widgets/*.wasm` に出力され、`~/.config/ame-shell/widgets/` に同名の `.wasm` を置くとそちらが優先されます。保存すると状態を保ったまま差し替わります。

## 既知の問題

- River 0.3 系のセッション(「SeoritsuOS」の River 0.3 版)は Chimera Linux では使えない(リポジトリに river 0.3 が無い)。Chimera では River 0.5 のセッションだけが入る。FreeBSD も同じ(river パッケージが 0.4 以降)。
- ウィンドウの開閉アニメーションは River 0.5 セッションのみ(River 0.3 には外から窓を動かす手段が無い)。ウィンドウ越しのガラスは未対応。
- ユーザーの写真を選ぶ画面は xdg-desktop-portal の実装(xdg-desktop-portal-gtk)が出すので、見た目は GTK のもの。
- River 0.3 では、ワークスペースごとのアプリ名は推測(River 0.3 は窓とタグの対応を外に出さない)。
- ランチャーの日本語入力(IME)とトレイは未対応。
- FreeBSD: Bluetooth の機器の追加は端末(`doas bluetooth-config scan`)。ログイン画面は SDDM。
- 動画壁紙は再生中に CPU 約 5%(720p)・メモリ +130MB 程度を使う(透明な窓から見えるよう、窓を開いていても動き続ける。止まるのは全画面の窓があるときだけ)。
- 詳細は `docs/blockers.md`、計測値は `docs/perf.md`。

## ame のアプリ

ame-shell と同じ考え方(ツールキットを使わず GPU / ソフトウェアで直接描く・半透明・日本語)で作った、Odin のアプリです。それぞれ別のリポジトリで、`install.sh` が GitHub から取ってきてビルドし、`~/.local` に入れます(`scripts/install-apps.sh`。root は要りません)。

| アプリ | すること | ame-shell とのつながり | 置き換えたもの |
|---|---|---|---|
| [ame-filemanager](https://github.com/TatsuyaM2667/ame-Filemanager) | ファイルマネージャ(タブ・2 画面・ドラッグで変換・圧縮ファイル・プレビュー・ゴミ箱) | Super+E、フォルダを開く既定のアプリ | Thunar |
| [kuraokami](https://github.com/TatsuyaM2667/kuraokami) | 端末(日本語入力・全角・カラー絵文字・zsh の候補表示と色分けを内蔵) | Super+Return(`ame-terminal`) | ghostty・foot |
| [seoritsu](https://github.com/TatsuyaM2667/seoritsu) | コードエディタ(Zed の設定と拡張を読む・tree-sitter の色分け・プロジェクトのパネル) | 文字のファイルを開く既定のアプリ(未設定のとき) | — |

```sh
sh scripts/install-apps.sh                 # 3 つとも、ame-shell が決めた版(scripts/pins.sh)で入れる(名前を並べるとそれだけ)
sh scripts/install-apps.sh --latest        # 決めた版ではなく最新を入れる(ame-update はこちら。自分で入れたふつうのファイルも最新に入れ替える。開発中の置き場へのリンクは触らない)
sh scripts/install-apps.sh --uninstall     # この script が入れたものだけ外す
```

- 自分で入れたもの(同じ名前のコマンドが `~/.local/bin` にあり、この script が入れたのでないもの)は上書きしません。開発中の版はそのまま使えます。
- 取ってきたソースは `~/.cache/ame-shell/apps/`。seoritsu の tree-sitter の部分だけ Zig 0.17 を使い、無ければ取ってきます。
- どれかが作れなくても、ほかは続けます(端末は foot、フォルダは既定のアプリで代わりにします)。
- 窓のたわむアニメーションでは、3 つとも半透明の窓として扱います。

## 小さな道具(端末からも使える)

画面の要らない仕事は、1 つのことをする小さなコマンドに分けてあります(Unix の考え方)。ame-shell もこれを動かして出力を読むだけなので、端末やスクリプトから同じように使えます(標準入出力・テキスト / 1 行 1 つの JSON)。
名前の多くは、日本の神話と古い言葉から取りました(ame は「雨」と「天(あめ)」の両方)。言語は Zig、音の 2 つは Odin。

| 道具 | すること | 代わりにしたもの | 名前 |
|---|---|---|---|
| `amaterasu` | 画面の明るさを読む・変える・覚えて戻す(root なしで logind 経由) | brightnessctl | 天照大神 |
| `ame-tajikara` | 電源プロファイルを読む・変える・覚えて戻す | powerprofilesctl | 天手力男神 |
| `ame-uzume` | 音量を読む・変える・消音・見張る・覚えて戻す・出力先と入力先を選ぶ(Odin) | wpctl・pactl | 天宇受売命 |
| `ame-hamon` | 今鳴っている音のスペクトラムを 1 行ずつ流す(Odin) | cava | 波紋 |
| `ame-yatagarasu` | URL の中身を取ってくる(curl と同じオプション・`--compressed`。暗号は OpenSSL。転送で別の相手へ行ったら API キーなどのヘッダは送らない) | curl | 八咫烏 |
| `ame-rec` | 画面を動画・GIF に録る(範囲も。変換は ffmpeg) | wf-recorder | |
| `ame-pvkit` | AviUtl の PV キット(`.aup`)を、踊りに重ねる 1 本の動画にまとめる(変換は ffmpeg) | | |
| `ame-iwato` | 画面をロックする(単体。時計と電池つき。ame-shell が落ちてロックが残ったときにも) | swaylock | 天岩戸 |
| `ame-copy` / `ame-paste` | クリップボードに入れる・出す・見張る(履歴) | wl-copy・wl-paste | |
| `ame-weather` | 今の天気 | | |
| `ame-intel` | ニュース・脆弱性・相場・ライブ中継・戦線・サイバー攻撃・Bluesky の投稿を集めて JSON の行で流し続ける(オペレーションスペース用。`--once` で 1 周だけ。`AME_INTEL_AI=1` で要約を AI に) | | |
| `ame-elect` | 開票の数え(米国の中間選挙: Call the Map、フランス大統領選: 内務省の data.gouv.fr)と支持率(Wikipedia)を集めて JSON の行で流す(オペレーションスペースの選挙の画面用。鍵は要らない) | | |
| `ame-vuln` | ame-shell が使う言語・ライブラリ・道具(Zig・Odin・wasm3・stb_image・nanosvg・FreeType・HarfBuzz・Mesa・mpv・FFmpeg・OpenSSL・musl・Linux-PAM・yt-dlp など)の脆弱性を NVD で見張り、入っている版に当てはまるもの・名前で見つかった新しいものを通知する(起動したときと 6 時間ごと。`ame-vuln --report` で今の表。版の番号で判定し、配布元の修正は見ない) | | |
| `ame-hazard` | 世界の自然災害を集めて JSON の行で流す(P2P地震情報の WebSocket で緊急地震速報・震度・津波を即時に、USGS・GDACS・NASA EONET を数分ごとに。通知するものも決める。鍵は要らない) | | |
| `ame-cal` | Google・iCloud・ほかの CalDAV のカレンダーの予定を取ってくる・書き込む(`ame-cal login google\|icloud\|ics`、`ame-cal 7` で 7 日分、`sync`、`--json`、`logout`)。秘密は鍵束に | | |
| `ame-fumi` | メールを読む・送る(IMAP / SMTP)。引数なしで窓、`login icloud\|gmail\|google\|imap`、`list`、`sync`、`accounts`、`logout`。秘密は鍵束に | | |
| `ame-pack` | 入れたキャラクター・ステージを、見た目を変えずに小さくする(可逆の WebP と zstd。元は originals に残す。`-n` で調べるだけ、`restore` で戻す) | | |
| `ame-city` | PLATEAU の建物(CityGML)・OpenStreetMap の道と線路・川・駅・建物・都営の電車とバス(ODPT)・交通量(JARTIC)・航空機・天気・事件と事故(Google ニュース)・運行情報(Yahoo!路線情報)・ライブカメラ(YouTube、yt-dlp)を集めて JSON の行で流す(オペレーションスペースの都市の 3D 地図用。鍵は要らない) | | |
| `ame-nippon` | 日本列島の標高(国土地理院 標高タイル)と、予報区の境界・地名・津波予報区の海岸線(気象庁)を取って、地図用の小さなファイルにする。続けて、今出ている警報・地震・津波・噴火(気象庁)を 1 分ごとに 1 行の JSON で流す。国道の交通量(国土交通省 交通量 API)は 10 分ごと、火災・事故・事件の種類と市区町村(Google ニュースの見出しから)は 15 分ごと。`ame-nippon cam <番号>` は火山の監視カメラ 1 台の今の画像を標準出力へ(オペレーションスペースの「日本」用。標高は 1 度だけ、境界は 30 日ごと。鍵は要らない) | | |
| `ame-track` | 航空機(OpenSky・adsb.lol)・船(Digitraffic の AIS)の今の位置を集めて JSON の行で流す(`air` / `sea`。オペレーションスペースの航空・船舶の地図用。鍵は要らない) | | |
| `ame-lyrics` | 曲の同期歌詞(LRC)を探す | | |
| `ame-ai` / `ame-agent` | AI と話す / コーディング CLI の出力を共通の JSON の行に | | |
| `ame-keyring` | 鍵束(`org.freedesktop.secrets`) | gnome-keyring | |
| `ame-airpods` / `ame-handtrack` | AirPods の頭の動き / カメラに映った手 | | |
| `ame-headset` | ヘッドホン・イヤホンの設定(ノイズ制御・コーデック・LDAC の音質) | | |
| `ame-config` | 設定ファイルを確かめる | | |
| `ame-ctl` | ame-shell を操作する・出来事を流し続ける | | |

```sh
amaterasu set +5                                          # 明るさを 5% 上げる(amaterasu だけで今の値)
ame-uzume set 40; ame-uzume mute                          # 音量 40%・消音を切り替え(ame-uzume watch で変わるたびに 1 行)
ame-uzume list sinks; ame-uzume use sink bluez_output.XX   # 出力先の一覧(名前<TAB>説明<TAB>既定なら *)・切り替え(再生中の音も移る)
ame-tajikara set balanced                                 # 電源プロファイル(power-saver / balanced / performance)
ame-hamon -b 32 | head -3                                 # 棒 32 本のスペクトラム(cava の raw ascii と同じ形)
ame-yatagarasu -sSfL -o page.html https://example.com     # 取ってくる(-w '%{http_code}'・-K - なども curl と同じ)
ame-rec -f ~/Videos/a.mp4                               # 録画(Ctrl+C で保存して終わる。--no-audio・--cpu)
ame-rec -g "0,0 640x480" -f a.gif                        # 範囲を GIF に(音なし)
ame-iwato -f                                              # 画面をロック(-f でロックできたらすぐ戻る)
echo hi | ame-copy; ame-paste                              # クリップボード(-t image/png、ame-paste -l で種類の一覧)
ame-paste --watch                                          # コピーされた文字を JSON の 1 行ずつ(ランチャーの「>クリップ」の履歴はこれ)
ame-weather Sapporo                                     # 今の天気(--json で JSON)
ame-lyrics 'YOASOBI' 'アイドル' > idol.lrc               # 歌詞を探す(0 見つかった / 1 無い / 2 一時的な失敗)
echo 'Zig の comptime を一言で' | ame-ai -p anthropic       # AI に聞く(会社とモデルは省くとチャットで最後に選んだもの)
echo 'これは何?' | ame-ai -i photo.png                      # 画像を付けて聞く(-i は何枚でも、8 枚まで)
ame-ai models -p openai                                     # モデルの一覧
claude -p '直して' --output-format stream-json --verbose | ame-agent -C "$PWD"   # コーディング CLI の出力を共通の出来事に
ame-agent sessions ~/projects/foo                          # Claude Code の会話の一覧
ame-config check                                          # 設定ファイルを確かめる(間違いは「ファイル:行:」で出る)
ame-airpods head | jq -r 'select(.event=="gesture").gesture'     # AirPods の頭の動き(right / left / up / down)
ame-handtrack | jq -c '.hands[0].gesture'                 # カメラに映った手の形(カメラを使う)
ame-keyring list                                          # 鍵束にしまってあるものの名前と属性(秘密は出さない)
ame-ctl watch | jq -r 'select(.event=="workspace").workspace'   # 出来事を流し続ける(自分のバーやスクリプトから)
```

古い名前(ame-light・ame-power・ame-vol・ame-spectrum・ame-kuraokami・ame-emaki)は、しばらく新しい名前へのリンクとして入ります。
道具はそれぞれ単独でビルドできるリポジトリにもなっています(`scripts/split-repos.sh` が ame-shell から生成。正本は ame-shell)。ame-shell は要らず、ほかの Linux・FreeBSD・macOS(動く OS は各 README)でも 1 つだけ入れて使えます。Arch では AUR に `<名前>-git` があり(`yay -S ame-uzume-git` など。`scripts/aur-publish.sh` が送る)、Zig のプロジェクトからは `zig fetch --save git+https://github.com/TatsuyaM2667/<名前>` で依存に入れられます。通信をする道具(ame-ai・ame-lyrics・ame-weather・ame-handtrack)は、`ame-yatagarasu` が無ければ `curl` を使います:
[amaterasu](https://github.com/TatsuyaM2667/amaterasu)・[ame-tajikara](https://github.com/TatsuyaM2667/ame-tajikara)・[ame-uzume](https://github.com/TatsuyaM2667/ame-uzume)・[ame-hamon](https://github.com/TatsuyaM2667/ame-hamon)・[ame-yatagarasu](https://github.com/TatsuyaM2667/ame-yatagarasu)・[ame-rec](https://github.com/TatsuyaM2667/ame-rec)・[ame-iwato](https://github.com/TatsuyaM2667/ame-iwato)・[ame-clip](https://github.com/TatsuyaM2667/ame-clip)・[ame-weather](https://github.com/TatsuyaM2667/ame-weather)・[ame-lyrics](https://github.com/TatsuyaM2667/ame-lyrics)・[ame-ai](https://github.com/TatsuyaM2667/ame-ai)・[ame-agent](https://github.com/TatsuyaM2667/ame-agent)・[ame-keyring](https://github.com/TatsuyaM2667/ame-keyring)・[ame-airpods](https://github.com/TatsuyaM2667/ame-airpods)・[ame-handtrack](https://github.com/TatsuyaM2667/ame-handtrack)・[ame-config](https://github.com/TatsuyaM2667/ame-config)。
手の認識の [ame-senju](https://github.com/TatsuyaM2667/ame-senju)(千手観音)・顔認証の [ame-kagami](https://github.com/TatsuyaM2667/ame-kagami)(八咫鏡)・キャラクターの部品の [ame-character](https://github.com/TatsuyaM2667/ame-character)(PMX の読み込み・揺れ物のばね・回転の計算・コマンド行から演じる操作)も別のリポジトリです。

構成とソースの置き場は `docs/architecture.md` にあります。

## 安全のために

- **取ってくるものを確かめる**: `install.sh` が取ってくる Zig・ghostty は公式の SHA-256、Odin・River・zsh-autosuggestions・ame のアプリは決めたコミットと照らし、合わなければ使わずに止めます(`scripts/pins.sh` が 1 か所にまとめています)。
- **パスワードの照合**: ロック画面と `ame-iwato` は同じ照合のコード(`src/cmd/pam.zig`)を使い、照合できない構成ならロックしません。FreeBSD の照合の補助 `ame-auth` は、続けて 5 回まちがえると、しばらく(30 秒から倍々、最大 15 分)照合しません。
- **クリップボードの履歴**はメモリの中だけで、ファイルに書きません。パスワード管理のアプリが「秘密」の印を付けたものは覚えません。
- **通信**: `ame-yatagarasu` は、転送で別のサイトへ行ったら自分で付けたヘッダ(API キーなど)を送らず、改行などの入ったヘッダや URL を断ります。

## ドキュメントサイト

`site/` に、写真・動画・ブラウザで動くデモつきの詳しいドキュメント(docs・技術解説・ソースから自動生成する関数リファレンス・用語の Wiki・開発ブログ)があります。本文は Zig の WebAssembly(`site/src/main.zig`)が HTML にし、デモは ame-shell と同じ `anim/anim.odin` を WebAssembly にしたものを動かします。

```sh
zig build site                 # zig-out/site に作る(学ぶページは公開前なので入らない。手元で見るときは -Dlearn=true)
sh site/deploy.sh              # Cloudflare Pages に公開(curl だけ。CLOUDFLARE_API_TOKEN と CLOUDFLARE_ACCOUNT_ID が要る。--dry-run で送るものだけ表示)
```

## ドキュメント

`docs/architecture.md`(構成)・`docs/decisions.md`(設計判断と理由)・`docs/perf.md`(実測)・`docs/reference-analysis.md`(参考シェルの分析)・`docs/progress.md`(進捗)

## ライセンス

GPL-3.0(`LICENSE`)。同梱のサードパーティ: wasm3(MIT、`third_party/wasm3/LICENSE`)、stb_image(MIT / パブリックドメイン)、nanosvg(zlib)。`protocol/` の XML は各プロトコルのライセンスに従います。
スクリーンショットの壁紙はシェーダと ffmpeg で生成したもの、歌詞は説明用に書いたオリジナルです。
