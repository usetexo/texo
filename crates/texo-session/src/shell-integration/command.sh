# Encode control delimiters using shell builtins; no subprocess per command.
_texo_escape_command() {
    _texo_escaped=$1
    _texo_escaped=${_texo_escaped//\\/\\\\}
    _texo_escaped=${_texo_escaped//;/\\x3b}
    _texo_escaped=${_texo_escaped//$'\n'/\\x0a}
    _texo_escaped=${_texo_escaped//$'\r'/\\x0d}
    _texo_escaped=${_texo_escaped//$'\e'/\\x1b}
    _texo_escaped=${_texo_escaped//$'\a'/\\x07}
}
_texo_record_command() {
    local _texo_escaped _texo_line _texo_dir
    # Oversized input is omitted, never silently shortened into a different command.
    [[ ${#1} -le 8192 && ${#PWD} -le 4096 ]] || return 0
    if [[ -n ${_texo_active-} ]]; then
        if [[ -s $_texo_active.agent ]]; then : >| "$_texo_active.agent" || :; fi
        builtin printf '%s\0%s\0%s\0' "$_texo_created" "$PWD" "$1" >| "$_texo_active" || :
    fi
    _texo_escape_command "$1"; _texo_line=$_texo_escaped
    _texo_escape_command "$PWD"; _texo_dir=$_texo_escaped
    printf '\033]7502;%s;%s\007' "$_texo_line" "$_texo_dir"
}

# The editor reads source from a private file. Source bytes never enter the PTY's
# input stream, even if a process transition races with the host's prompt check.
_texo_read_fill_command() {
    [[ -n ${TEXO_SHELL_FILL_FILE-} && -f $TEXO_SHELL_FILL_FILE && ! -L $TEXO_SHELL_FILL_FILE ]] || return 1
    { IFS= read -r _texo_fill_nonce; IFS= read -r -d '' _texo_fill_text || [[ -n $_texo_fill_text ]]; } < "$TEXO_SHELL_FILL_FILE" || return 1
    case $_texo_fill_nonce in ''|*[!0-9a-f]*) return 1;; esac
}
_texo_fill_ack() { printf '\033]7503;%s;1\007' "$_texo_fill_nonce"; }

# Only the interactive shell can arm recovery. PTY/OSC output is display data.
_texo_finished() {
    # The next interruption may precede the host's periodic cwd sample.
    if [[ -n ${_texo_active-} ]]; then
        builtin printf '%s\0%s\0\0' "$_texo_created" "$PWD" >| "$_texo_active" || :
    fi
}

# Consume the host's argument vector once, before starting the foreground job.
# Neither the command text nor its arguments are ever parsed as shell source.
_texo_resume() {
    local _texo_dir _texo_line _texo_arg _texo_status
    local -a _texo_args
    _texo_args=()
    {
        IFS= read -r _texo_dir || return 0
        IFS= read -r _texo_line || return 0
        while IFS= read -r _texo_arg; do _texo_args+=("$_texo_arg"); done
    } < "$1"
    : >| "$1" || return 0
    (( ${#_texo_args[@]} )) || return 0
    builtin cd -- "$_texo_dir" || return 0
    _texo_record_command "$_texo_line"
    printf '\033]133;C\007'
    "${_texo_args[@]}"
    _texo_status=$?
    _texo_finished
    printf '\033]133;D;%s\007' "$_texo_status"
    return 0
}
