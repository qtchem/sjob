# local backend: no Slurm job per case. `submit` only puts the batch into a
# queue directory; `sjob worker` jobs (one per whole node, started by you)
# pull batches from it and run `spart` on every core of their node.
#
#   $STATE_DIR/queue/pending/<batch>.list          waiting for a worker
#   $STATE_DIR/queue/claimed/<batch>@<worker>.list taken by a worker
#   $STATE_DIR/queue/workers/<worker>              heartbeat file (mtime)
#
# A queue file has one case per line: "<case dir>\t<molden basename>".
# Claiming is a rename, which is atomic, so two workers never get one batch.
#
# Per case, the worker writes <case>/.started (number of starts), the log
# <case>/slurm-local.out and, when spart ends, <case>/.exitcode. `collect` reads
# these. <case>/.jobid is "local:<case path relative to CASE_ROOT>".

# local_queue_init -- creates the queue dirs and sets LOCAL_Q (absolute).
local_queue_init() {
    mkdir -p "$STATE_DIR/queue/pending" "$STATE_DIR/queue/claimed" \
             "$STATE_DIR/queue/workers" "$STATE_DIR/queue/tmp" || die "cannot create $STATE_DIR/queue"
    LOCAL_Q="$(cd "$STATE_DIR/queue" && pwd)"
}

backend_local_prepare() { local_queue_init; }

# $1 batch file, $2 list of "<case dir>\t<molden basename>"
backend_local_submit_batch() {
    local bf="$1" list="$2" name dir molden tmp
    name=$(batch_name "$bf")
    local_queue_init
    while IFS=$'\t' read -r dir molden; do
        printf 'local:%s\n' "${dir#"$CASE_ROOT"/}" >"$dir/.jobid" || return 1
    done <"$list"
    if [[ -e $LOCAL_Q/pending/$name.list ]] || compgen -G "$LOCAL_Q/claimed/$name@*.list" >/dev/null; then
        info "  [$name] already in the queue"
        return 0
    fi
    tmp="$LOCAL_Q/tmp/$name.$$"
    cp "$list" "$tmp" && mv "$tmp" "$LOCAL_Q/pending/$name.list" || return 1
    info "  [$name] queued for workers ($(wc -l <"$list") cases)"
}

# Block while LOCAL_MAX_PENDING or more batches wait for a worker.
local_wait_for_queue() {
    local n
    local_queue_init
    while true; do
        n=$(find "$LOCAL_Q/pending" -maxdepth 1 -name '*.list' | wc -l)
        if ((n < LOCAL_MAX_PENDING)); then return 0; fi
        info "$(date '+%F %T') $n batches wait for a worker (limit $LOCAL_MAX_PENDING). Waiting ${LOCAL_POLL_SECONDS}s..."
        sleep "$LOCAL_POLL_SECONDS"
    done
}
