# PS0 runs once for the whole input, unlike a per-simple-command DEBUG trap.
# Bash <4.4 has no equivalent hook; leave its history and prompts unchanged.
if (( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4) )); then
    _texo_bash_prompt() {
        local _texo_status=$?
        _texo_finished
        _texo_history_before=$HISTCMD
        printf '\033]133;D;%s\007\033]133;A\007' "$_texo_status"
        return $_texo_status
    }
    _texo_bash_preexec() {
        local _texo_command
        # Ignored/disabled history must never mislabel the previous command.
        if [[ $HISTCMD != $_texo_history_before ]]; then
            _texo_command=$(HISTTIMEFORMAT= builtin history 1)
            if [[ $_texo_command =~ ^[[:space:]]*[0-9]+[[:space:]][[:space:]](.*)$ ]]; then
                _texo_record_command "${BASH_REMATCH[1]}"
            fi
        fi
        printf '\033]133;C\007'
    }
    PROMPT_COMMAND=('_texo_bash_prompt' "${PROMPT_COMMAND[@]}")
    PS0='$(_texo_bash_preexec)'${PS0-}
    _texo_fill_command() {
        local _texo_fill_nonce _texo_fill_text
        _texo_read_fill_command || return 1
        READLINE_LINE=$_texo_fill_text
        READLINE_POINT=${#READLINE_LINE}
        _texo_fill_ack
    }
    bind -x '"\e[777~":_texo_fill_command'
    # Our callback functions are root-shell state, not child-process settings.
    export -n PROMPT_COMMAND
fi
