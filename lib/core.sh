# core.sh -- logging, stage markers, locking, environment, queue throttle.
# Sourced by bin/sjob. Needs config.sh to have been loaded for most helpers.

SJ_VERSION="0.1.0"
SJ_VERBOSE="${SJ_VERBOSE:-0}"

# "$*" below = every argument the caller gave, joined into one string with
# spaces (e.g. info "a" "b" prints "a b"); that's why calls like die "x: $y"
# just work even though die technically takes any number of arguments.
info()  { printf '%s\n' "$*" >&2; }
warn()  { printf 'WARNING: %s\n' "$*" >&2; }
die()   { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
vlog()  { if ((SJ_VERBOSE)); then printf '%s\n' "$*" >&2; fi; return 0; }

# require_var NAME...  -- die unless each config variable is non-empty.
# ("${!v}" below means: look up the variable whose NAME is in $v, e.g. v=DEST_ROOT -> ${!v} is $DEST_ROOT)
require_var() {
    local v
    for v in "$@"; do   # "$@" = every variable name the caller listed, e.g. require_var DEST_ROOT CASE_ROOT
        [[ -n "${!v:-}" ]] || die "config variable $v is not set.
  Config files read: ${SJ_CONFIG_LOADED[*]:-(none)}
  Looked for: ${SJ_CONFIG_SEARCHED[*]:-?} and --config FILE
  etc/sjob.conf.example is only a template: copy it to ./sjob.conf in the
  directory you run sjob from (or pass --config FILE) and set $v there."
    done
}

require_cmd() {
    local c
    for c in "$@"; do   # "$@" = every command name the caller listed, e.g. require_cmd globus zstd
        command -v "$c" >/dev/null 2>&1 || die "required command not found on PATH: $c"
    done
}

# --------------------------------------------------------------------------
# Environment (pyenv / modules). Only commands that run spart/orca need it.
# --------------------------------------------------------------------------
load_env() {
    [[ -z "${SJ_ENV_LOADED:-}" ]] || return 0
    if [[ -n "${ENV_SETUP//[[:space:]]/}" ]]; then
        set +u                      # pyenv/modulefiles reference unset variables
        eval "$ENV_SETUP" || { set -u; die "ENV_SETUP failed"; }
        set -u
    fi
    if [[ -z "${ORCA_2MKL:-}" ]]; then
        if [[ -n "${EBROOTORCA:-}" ]]; then ORCA_2MKL="$EBROOTORCA/orca_2mkl"; else ORCA_2MKL="orca_2mkl"; fi
    fi
    export ORCA_2MKL ZSTD SJ_ENV_LOADED=1
}

# --------------------------------------------------------------------------
# Stage markers: $STATE_DIR/<batch>/<stage>   (transferred processed submitted collected)
# Every caller passes the same two things: $1 = batch name (e.g. "batch_0001"),
# $2 = stage name (e.g. "transferred"). The function just checks/touches/removes
# the one file state/<batch>/<stage> that represents "this stage is done".
# --------------------------------------------------------------------------
stage_done()   { [[ -f "$STATE_DIR/$1/$2" ]]; }
stage_mark()   { mkdir -p "$STATE_DIR/$1" && touch "$STATE_DIR/$1/$2"; }
stage_unmark() { rm -f "$STATE_DIR/$1/$2"; }

# One mutating sjob per work directory.
acquire_lock() {
    command -v flock >/dev/null 2>&1 || { warn "flock not available; running without a lock"; return 0; }
    mkdir -p "$STATE_DIR" || die "cannot create $STATE_DIR"
    exec {SJ_LOCK_FD}>"$STATE_DIR/lock" || die "cannot open lock file"   # open/create the lock file on a fresh file descriptor
    flock -n "$SJ_LOCK_FD" || die "another sjob is already running in this directory ($STATE_DIR/lock)"   # -n: fail instead of waiting
}

# --------------------------------------------------------------------------
# Queue throttle: block until fewer than MAX_QUEUED of my jobs are queued/running.
# --------------------------------------------------------------------------
queue_length() {
    # -r expands job arrays (each task counts toward the submit limit).
    local out
    out=$(squeue -u "${USER:-$(id -un)}" -h -r -o '%i' 2>/dev/null) || return 1
    if [[ -z $out ]]; then echo 0; else wc -l <<<"$out"; fi
}

wait_for_queue() {
    local n
    if [[ ${BACKEND:-sbatch} == local ]]; then local_wait_for_queue; return; fi
    while true; do
        # A transient squeue failure must not be mistaken for "0 jobs".
        if ! n=$(queue_length); then
            info "squeue failed, retrying in ${POLL_SECONDS}s..."
            sleep "$POLL_SECONDS"
            continue
        fi
        if ((n < MAX_QUEUED)); then
            vlog "Queue has $n jobs (< $MAX_QUEUED). Continuing."
            return 0
        fi
        info "$(date '+%F %T') Queue has $n jobs (need < $MAX_QUEUED). Waiting ${POLL_SECONDS}s..."
        sleep "$POLL_SECONDS"
    done
}

# Run FUNCTION over many arguments in parallel, by re-running `sjob _worker
# CMDFILE FUNC ...` once per batch of lines (see the "_worker" block in
# bin/sjob) -- that's needed because a plain subshell started by xargs can't
# see any function we've already defined in this shell.
# Usage: parallel_workers CMDFILE FUNC < args-one-per-line
parallel_workers() {
    # $1 = CMDFILE (e.g. "process"), $2 = FUNC (e.g. "process_case"), both
    # passed straight through to each `sjob _worker` call. Up to NPROC of
    # those calls run at once, each one getting up to 20 lines from stdin.
    xargs -r -d '\n' -P "$NPROC" -n 20 "$SJ_BIN" _worker "$1" "$2"
}
