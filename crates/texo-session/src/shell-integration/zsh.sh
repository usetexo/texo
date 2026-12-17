_texo_preexec() {
    _texo_record_command "$1"
    printf '\033]133;C\007'
}
_texo_precmd() {
    local _texo_status=$?
    _texo_finished
    printf '\033]133;D;%s\007\033]133;A\007' "$_texo_status"
    return $_texo_status
}
autoload -Uz add-zsh-hook
add-zsh-hook preexec _texo_preexec
add-zsh-hook precmd _texo_precmd

_texo_fill_command() {
    local _texo_fill_nonce _texo_fill_text
    _texo_read_fill_command || return 1
    BUFFER=$_texo_fill_text
    CURSOR=${#BUFFER}
    _texo_fill_ack
    zle redisplay
}
zle -N _texo_fill_command
bindkey '\e[777~' _texo_fill_command
