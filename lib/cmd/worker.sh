# worker.sh -- `sjob worker`: run queued cases on the cores of THIS machine/allocation.
# See lib/backend/local.sh for the queue layout.

worker_usage() {
    cat >&2 <<'EOF'
Usage: sjob worker [--workers N] [--once]
  --workers N  cases to run at once (default LOCAL_WORKERS = the cores you were
               given on this node: SLURM_CPUS_ON_NODE, else nproc)
  --once       leave as soon as the queue is empty and nothing is running
               (default: wait up to LOCAL_IDLE_MIN minutes in case new batches are coming)
Run it from your work directory, inside any allocation that has some cores: a
whole node, part of a node, an interactive job, or a plain machine. You can
start as many workers as you like, of any size. Workers started from the same
directory share one queue (state/queue) and never take the same batch.
Settings: LOCAL_WORKERS LOCAL_CLAIM_FREE LOCAL_STOP_MARGIN_MIN LOCAL_STALE_SEC
          LOCAL_IDLE_MIN LOCAL_CASE_TIMEOUT_MIN LOCAL_MAX_ATTEMPTS SPART_ARGS
EOF
}

# Seconds left in this Slurm job (fails if unknown). SJOB_DEADLINE_EPOCH overrides.
worker_deadline() {
    local t d=0 h=0 m=0 s=0 a b c
    if [[ -n ${SJOB_DEADLINE_EPOCH:-} ]]; then echo "$SJOB_DEADLINE_EPOCH"; return 0; fi
    [[ -n ${SLURM_JOB_ID:-} ]] && command -v squeue >/dev/null 2>&1 || return 1
    t=$(squeue -h -j "$SLURM_JOB_ID" -o %L 2>/dev/null) || return 1
    t="${t//[[:space:]]/}"
    case "$t" in ""|UNLIMITED|NOT_SET|INVALID) return 1 ;; esac
    if [[ $t == *-* ]]; then d=${t%%-*}; t=${t#*-}; fi
    IFS=: read -r a b c <<<"$t"
    if [[ -n $c ]]; then h=$a; m=$b; s=$c; elif [[ -n $b ]]; then m=$a; s=$b; else s=$a; fi
    echo $(($(date +%s) + 10#$d * 86400 + 10#$h * 3600 + 10#$m * 60 + 10#$s))
}

# One case, in a background subshell. Never records an exit code when the
# worker itself stops it (then the case simply runs again later).
worker_run_case() {
    local dir="$1" molden="$2" n=0 pid rc
    local -a args=() to=()
    cd "$dir" || exit 0
    [[ -e .exitcode ]] && exit 0
    if [[ -r .started ]]; then n=$(<.started); fi
    [[ $n =~ ^[0-9]+$ ]] || n=0
    local prev=$n
    n=$((n + 1))
    if ((n > LOCAL_MAX_ATTEMPTS)); then
        echo "sjob: giving up after $prev interrupted attempts" >>slurm-local.out
        echo interrupted >.exitcode
        exit 0
    fi
    echo "$n" >.started
    read -r -a args <<<"$SPART_ARGS"
    if ((LOCAL_CASE_TIMEOUT_MIN > 0)); then to=(timeout "${LOCAL_CASE_TIMEOUT_MIN}m"); fi
    export OMP_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1 MKL_NUM_THREADS=1
    pid=""
    # A stop requested by the worker is not the case's fault: give the attempt back.
    trap '[[ -n $pid ]] && { pkill -TERM -P "$pid" 2>/dev/null; kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; }; echo "$prev" >.started; exit 143' TERM INT
    ${to[@]+"${to[@]}"} spart part "$molden" ${args[@]+"${args[@]}"} >slurm-local.out 2>&1 &
    pid=$!
    wait "$pid"; rc=$?
    trap - TERM INT
    echo "$rc" >.exitcode.tmp && mv -f .exitcode.tmp .exitcode
}

# worker_unfinished FILE -- 0 if some case of the queue file has not ended.
worker_unfinished() {
    local d m
    while IFS=$'\t' read -r d m; do
        if [[ -d $d && ! -e $d/.exitcode ]]; then return 0; fi
    done <"$1"
    return 1
}

# Drop my claims whose cases have all ended.
worker_finish_claims() {
    local f keep=()
    ((${#W_CLAIMS[@]})) || return 0
    for f in "${W_CLAIMS[@]}"; do
        if worker_unfinished "$f"; then keep+=("$f"); else rm -f "$f"; vlog "[worker] finished ${f##*/}"; fi
    done
    W_CLAIMS=(); ((${#keep[@]})) && W_CLAIMS=("${keep[@]}")
    return 0
}

# Put claims of dead workers (no recent heartbeat) back into pending.
worker_reap_stale() {
    local f base batch wid hb now age
    now=$(date +%s)
    for f in "$LOCAL_Q"/claimed/*.list; do
        [[ -e $f ]] || continue
        base="${f##*/}"; base="${base%.list}"; batch="${base%@*}"; wid="${base#*@}"
        hb="$LOCAL_Q/workers/$wid"
        age=$((LOCAL_STALE_SEC + 1))
        if [[ -e $hb ]]; then age=$((now - $(stat -c %Y "$hb" 2>/dev/null || echo 0))); fi
        if ((age > LOCAL_STALE_SEC)); then
            if mv "$f" "$LOCAL_Q/pending/$batch.list" 2>/dev/null; then
                info "[worker] worker $wid is gone: $batch is back in the queue"
            fi
        fi
    done
    for hb in "$LOCAL_Q"/workers/*; do
        [[ -f $hb && $hb != "$W_HB" ]] || continue
        age=$((now - $(stat -c %Y "$hb" 2>/dev/null || echo $now)))
        if ((age > LOCAL_STALE_SEC)) && ! compgen -G "$LOCAL_Q/claimed/*@${hb##*/}.list" >/dev/null; then rm -f "$hb"; fi
    done
}

# Take the oldest pending batch into W_INHAND. Returns 1 if there is none.
worker_claim_next() {
    local f b c line
    while IFS= read -r f; do
        [[ -n $f ]] || continue
        b="${f##*/}"; b="${b%.list}"
        c="$LOCAL_Q/claimed/$b@$W_ID.list"
        if mv "$f" "$c" 2>/dev/null; then
            W_INHAND=(); W_IH_I=0
            while IFS= read -r line; do [[ -n $line ]] && W_INHAND+=("$line"); done <"$c"
            W_CLAIMS+=("$c"); W_CUR="$c"
            info "$(date '+%F %T') [worker $W_ID] took $b (${#W_INHAND[@]} cases)"
            return 0
        fi
    done < <(find "$LOCAL_Q/pending" -maxdepth 1 -name '*.list' | LC_ALL=C sort)
    return 1
}

# Give back whatever is unfinished; sets W_LEFT=1 if work was returned.
worker_release() {
    local f b
    if ((${#W_CLAIMS[@]})); then
        for f in "${W_CLAIMS[@]}"; do
            b="${f##*/}"; b="${b%@*}"
            if worker_unfinished "$f"; then mv "$f" "$LOCAL_Q/pending/$b.list" 2>/dev/null && W_LEFT=1
            else rm -f "$f"; fi
        done
    fi
    W_CLAIMS=()
    rm -f "$W_HB"
}

cmd_worker() {
    local once=0 workers="$LOCAL_WORKERS"
    while (($#)); do
        case "$1" in
            --workers) [[ ${2:-} =~ ^[1-9][0-9]*$ ]] || die "--workers needs a positive number"; workers="$2"; shift 2 ;;
            --once) once=1; shift ;;
            -h|--help) worker_usage; return 0 ;;
            *) worker_usage; die "unknown option: $1" ;;
        esac
    done
    [[ $workers =~ ^[1-9][0-9]*$ ]] || die "LOCAL_WORKERS must be a positive number"
    load_env
    require_cmd spart
    local_queue_init

    if [[ $BACKEND != local ]]; then
        warn "BACKEND is '$BACKEND', not 'local': 'sjob submit' and 'sjob run' will not queue anything for a worker (set BACKEND=local in the config)"
    fi
    if [[ -z ${SLURM_JOB_ID:-} ]]; then
        warn "not inside a Slurm job: this would run $workers cases at once on THIS machine (a login node?). Use --workers N to choose."
    fi

    W_ID="${SLURM_JOB_ID:-nojob}-${HOSTNAME%%.*}-$$"
    W_HB="$LOCAL_Q/workers/$W_ID"
    W_CLAIMS=(); W_INHAND=(); W_IH_I=0; W_CUR=""; W_STOP=""; W_LEFT=0; local ever=0
    touch "$W_HB" || die "cannot create $W_HB"
    trap 'W_STOP=term' TERM INT

    local claim_free="${LOCAL_CLAIM_FREE:-$((workers / 4))}"
    ((claim_free >= 1)) || claim_free=1
    local deadline=0 stop_at=0 now last_hb=0 last_reap=-60 last_msg=0 idle_since=0
    local running free line dir molden busy
    if deadline=$(worker_deadline); then
        stop_at=$((deadline - LOCAL_STOP_MARGIN_MIN * 60))
        info "[worker $W_ID] $workers cases at a time; no new case after $(date -d "@$stop_at" '+%F %T' 2>/dev/null || echo "epoch $stop_at")"
    else
        deadline=0
        info "[worker $W_ID] $workers cases at a time; walltime unknown, no early stop"
    fi

    while :; do
        now=$SECONDS
        if ((now - last_hb >= 30)); then touch "$W_HB"; worker_finish_claims; last_hb=$now; fi
        if ((now - last_reap >= 60)); then worker_reap_stale; last_reap=$now; fi
        [[ -z $W_STOP ]] || break
        if ((stop_at > 0)) && (($(date +%s) >= stop_at)); then W_STOP=deadline; break; fi

        running=$(jobs -rp | wc -l)
        free=$((workers - running))
        busy=$running

        # The batch in hand must still be mine (a slow heartbeat may have lost it).
        if ((W_IH_I < ${#W_INHAND[@]})) && [[ ! -e $W_CUR ]]; then
            warn "lost the claim on ${W_CUR##*/}; dropping its undispatched cases"
            W_IH_I=${#W_INHAND[@]}
        fi
        if ((W_IH_I >= ${#W_INHAND[@]} && free >= claim_free)); then
            if worker_claim_next; then idle_since=0; ever=1; fi
        fi
        while ((free > 0 && W_IH_I < ${#W_INHAND[@]})); do
            line="${W_INHAND[$W_IH_I]}"; W_IH_I=$((W_IH_I + 1))
            IFS=$'\t' read -r dir molden <<<"$line"
            if [[ -d $dir && ! -e $dir/.exitcode ]]; then
                worker_run_case "$dir" "$molden" &
                free=$((free - 1)); busy=$((busy + 1))
            fi
        done

        if ((now - last_msg >= 600)); then
            info "$(date '+%F %T') [worker $W_ID] $busy running, $((${#W_INHAND[@]} - W_IH_I)) waiting in hand"
            last_msg=$now
        fi
        if ((busy == 0 && W_IH_I >= ${#W_INHAND[@]})); then      # nothing to do right now
            if ((once)); then
                if ((!ever)); then info "[worker $W_ID] nothing to do: $LOCAL_Q/pending has no batches. Queue them with 'sjob submit' or 'sjob run' (BACKEND=local) from this directory."; fi
                break
            fi
            if ((idle_since == 0)); then idle_since=$now; fi
            if ((now - idle_since >= LOCAL_IDLE_MIN * 60)); then
                info "[worker $W_ID] queue empty for $LOCAL_IDLE_MIN minutes, leaving"; break
            fi
            sleep 5
        else
            idle_since=0
            sleep 1
        fi
    done

    # Stopping: no new cases. On the walltime stop let the running ones finish
    # (a SIGTERM from Slurm cuts this short); on SIGTERM stop them now.
    if [[ -n $W_STOP ]]; then info "[worker $W_ID] stopping ($W_STOP)"; fi
    while (($(jobs -rp | wc -l) > 0)); do
        if [[ $W_STOP == term ]]; then kill $(jobs -rp) 2>/dev/null; wait; break; fi
        sleep 2
    done
    worker_finish_claims
    worker_release
    if [[ -z $W_STOP ]] && ! find "$LOCAL_Q/pending" -maxdepth 1 -name '*.list' | grep -q .; then W_LEFT=0; fi
    if [[ -n $W_STOP ]] && find "$LOCAL_Q/pending" -maxdepth 1 -name '*.list' | grep -q .; then W_LEFT=1; fi
    if ((W_LEFT)) && [[ -n $W_STOP ]]; then return 3; fi
    return 0
}
