# transfer.sh -- Globus transfer of the *gbw* files of a batch.
#
# Split into start/finish so `run` can overlap the next batch's transfer with
# the current batch's processing. The Globus task id is stored in
# state/<batch>/transfer_task, so an interrupted run waits for the SAME task
# instead of submitting a duplicate.

transfer_usage() {
    cat >&2 <<'EOF'
Usage: sjob transfer (--batch FILE ... | --all) [--no-wait]
  --no-wait   only submit the Globus task(s); a later run waits for them
Needs SOURCE_ENDPOINT, DEST_ENDPOINT, DEST_ROOT.
EOF
}

# transfer_quote PATH -- PATH in single quotes, for one line of a Globus --batch file.
transfer_quote() {
    printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

# transfer_start BATCH_FILE -- idempotent: no-op if already transferred or a
# usable task already exists. Prints nothing; the task id lands in the state dir.
transfer_start() {
    local bf="$1" name task_file listing src dest status   # $1 = BATCH_FILE, the batch file path named in the function's own header comment above
    name=$(batch_name "$bf")
    task_file="$STATE_DIR/$name/transfer_task"
    if stage_done "$name" transferred; then return 0; fi

    if [[ -s $task_file ]]; then
        status=$(globus task show "$(<"$task_file")" --jmespath status --format unix 2>/dev/null || echo UNKNOWN)
        case "$status" in
            ACTIVE|INACTIVE|SUCCEEDED) vlog "[$name] reusing Globus task $(<"$task_file") ($status)"; return 0 ;;
            *) info "[$name] previous Globus task is $status; submitting a new one" ;;
        esac
    fi

    mkdir -p "$STATE_DIR/$name"
    listing=$(mktemp "${TMPDIR:-/tmp}/sjob-transfer.XXXXXX") || die "mktemp failed"
    while IFS=$'\t' read -r src dest; do
        validate_src "$src"
        dest_rel "$dest" >/dev/null          # also checks it is inside DEST_ROOT
        # Paths are single-quoted: the Globus CLI splits each line like a shell, so an
        # unquoted '#' would start a comment and drop the rest of the line (the destination).
        printf '%s %s --recursive\n' "$(transfer_quote "$src")" "$(transfer_quote "$dest")" >>"$listing"   # --recursive per line, not as a --batch option
    done < <(batch_cases "$bf")
    [[ -s $listing ]] || { rm -f "$listing"; info "[$name] nothing to transfer"; return 0; }

    info "[$name] submitting Globus transfer..."
    local task_id errf rc errmsg detail attempt
    # Globus's own API/endpoint occasionally hiccups for a few seconds (a 502,
    # a login timeout) that a plain retry clears right up -- so a submission
    # failure gets 3 tries, a short wait apart, before this gives up for real.
    local -a backoff=(5 15)   # seconds to wait before attempt 2 and attempt 3
    for attempt in 1 2 3; do
        errf=$(mktemp "${TMPDIR:-/tmp}/sjob-transfer-err.XXXXXX") || die "mktemp failed"
        # --include/--exclude filters to just the *gbw* files; --jmespath/--format
        # unix trims Globus's JSON reply down to the bare task id string on
        # success. On failure Globus doesn't always use stderr for its error text
        # -- --format unix can print it on stdout instead -- so both streams are
        # captured and shown; otherwise a stdout-only error would be silently
        # thrown away along with the empty $task_id.
        task_id=$(globus transfer "$SOURCE_ENDPOINT:" "$DEST_ENDPOINT:" \
                      --include "*gbw*" --exclude "*" --batch "$listing" \
                      --label "sjob $name" --jmespath task_id --format unix 2>"$errf")
        rc=$?
        ((rc == 0)) && [[ -n $task_id ]] && break

        errmsg=$(<"$errf"); rm -f "$errf"
        detail=""
        [[ -n $errmsg ]] && detail+="stderr: $errmsg"
        [[ -n $task_id ]] && detail+="${detail:+; }stdout: $task_id"
        if ((attempt < 3)); then
            warn "[$name] Globus transfer submission failed (attempt $attempt/3, exit $rc)${detail:+: $detail}; retrying in ${backoff[attempt - 1]}s"
            sleep "${backoff[attempt - 1]}"
        fi
    done
    rm -f "$listing"
    if ((rc != 0)) || [[ -z $task_id ]]; then
        if [[ -n $detail ]]; then
            die "[$name] Globus returned no task id (exit $rc): $detail"
        else
            die "[$name] Globus returned no task id (exit $rc, no output on stdout or stderr)"
        fi
    fi
    printf '%s\n' "$task_id" >"$task_file"
    info "[$name] Globus task $task_id"
}

# transfer_finish BATCH_FILE -- wait for the batch's task, verify, mark done.
transfer_finish() {
    local bf="$1" name task_file task_id status   # $1 = BATCH_FILE, same batch file path as transfer_start got
    name=$(batch_name "$bf")
    task_file="$STATE_DIR/$name/transfer_task"
    if stage_done "$name" transferred; then return 0; fi
    if [[ ! -s $task_file ]]; then stage_mark "$name" transferred; return 0; fi   # nothing was transferred

    task_id=$(<"$task_file")
    info "[$name] waiting for Globus task $task_id..."
    globus task wait "$task_id" || true
    status=$(globus task show "$task_id" --jmespath status --format unix) || status=UNKNOWN
    if [[ $status != SUCCEEDED ]]; then
        rm -f "$task_file"          # next run submits a fresh task
        die "[$name] Globus task $task_id ended as $status; not processing this batch"
    fi
    stage_mark "$name" transferred
    info "[$name] transfer succeeded"
}

cmd_transfer() {
    SEL_FILES=(); SEL_ALL=0
    local nowait=0 used bf
    while (($#)); do                            # $# = args still unread
        case "$1" in                            # $1 = next arg to check
            --no-wait) nowait=1; shift ;;
            -h|--help) transfer_usage; return 0 ;;
            *) sel_opt "$@"; used=$?             # "$@" = everything from $1 onward; sel_opt handles --all/--batch and reports how many args it used
               ((used)) || { transfer_usage; die "unknown option: $1"; }
               shift "$used" ;;                  # drop however many args sel_opt just consumed
        esac
    done
    select_batches
    require_var SOURCE_ENDPOINT DEST_ENDPOINT DEST_ROOT
    require_cmd globus
    acquire_lock
    for bf in "${SEL_BATCHES[@]}"; do
        transfer_start "$bf"
        ((nowait)) || transfer_finish "$bf"
    done
}
