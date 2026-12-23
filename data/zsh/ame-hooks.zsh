# ame-shell のキャラクターに、端末で打ったコマンドを知らせる(cd・mv・rm などで筒の「ファイル」のパネルを指で操作する・長いコマンドの間は手前で作業する)。
# 自分の ~/.zshrc を使う端末(kuraokami など)では、~/.zshrc に次の 1 行を足す:
#   [[ -r /usr/local/share/ame-shell/zsh/ame-hooks.zsh ]] && source /usr/local/share/ame-shell/zsh/ame-hooks.zsh
(( ${+_ame_hooks} )) && return  # 2 回読んでも 1 回だけ
typeset -g _ame_hooks=1
autoload -Uz add-zsh-hook

# 秘書(SeoritsuOS のキャラクター): 長く走るコマンドの間、窓の手前で作業してくれて、終わったら知らせてくれる。
# 始まりと終わりを ame-ctl で送るだけ(1.5 秒より短いコマンドでは、キャラクターは出てこない)。
# 画面を使う道具(エディタ・ページャ・ssh など)は「作業」ではないので送らない。AME_SECRETARY=0 でやめる
typeset -g _ame_task_on=0
_ame_secretary_begin() {
    [[ "${AME_SECRETARY:-1}" == 0 || -z "$WAYLAND_DISPLAY" ]] && return
    local w=${${(z)1}[1]}
    case "${w:t}" in
        # エディタ: キャラクターが横の窓にそのファイルを開き、ペンで書き直す。閉じたら読み直して変わった行を光らせる
        vi|vim|nvim|nano|emacs|hx|micro|kak)
            _ame_task_on=3
            ame-ctl character act "$PWD"$'\t'"${1[1,200]}" >/dev/null 2>&1 &!
            return ;;
        less|more|man|ssh|mosh|htop|btop|top|seoritsu|kuraokami|tmux|screen|zellij|fzf|ranger|lf|yazi|watch|tail|journalctl|ame-ctl|python|python3|node|irb|ghci|sqlite3|psql) return ;;
        # AI のエージェント: 開いている間は AI の作業(Claude Code はフックがあれば、考えている間だけ)
        claude|codex|gemini|aider|opencode|goose|crush|amp|cursor-agent)
            _ame_task_on=2
            local n=${w:t}; [[ $n == claude ]] && n="Claude Code"
            ame-ctl character ai begin "$n" >/dev/null 2>&1 &!
            return ;;
    esac
    _ame_task_on=1
    # 前に今のフォルダ(タブで区切る): キャラクターが横の窓でそのフォルダを開いて操作する
    ame-ctl character task begin "$PWD"$'\t'"${1[1,200]}" >/dev/null 2>&1 &!
}
_ame_secretary_end() {
    local s=$?
    (( _ame_task_on )) || return
    if (( _ame_task_on == 3 )); then
        ame-ctl character act-end "$PWD" >/dev/null 2>&1 &!
    elif (( _ame_task_on == 2 )); then
        ame-ctl character ai end >/dev/null 2>&1 &!
    else
        # 後のフォルダ(cd の行き先)も送る
        ame-ctl character task end "$s"$'\t'"$PWD" >/dev/null 2>&1 &!
    fi
    _ame_task_on=0
}
if (( $+commands[ame-ctl] )); then
    add-zsh-hook preexec _ame_secretary_begin
    # 終了コード($?)をそのまま受け取れるのは、最初に呼ばれる precmd だけなので先頭に置く
    precmd_functions=(_ame_secretary_end $precmd_functions)
fi
