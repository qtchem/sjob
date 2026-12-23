# collect.sh -- classify finished cases, archive the good ones, record failures.
#
# Per batch (only once EVERY case in it has finished; otherwise it is skipped
# and picked up on a later run):
#   DONE    -> SUCCESS_FILES packed into results/<batch>.tar.zst; archive
#              verified; only then DELETE_GLOBS removed from those cases.
#   FAILED  -> recorded in failures/<batch>.tsv. Nothing is retried and
#              NOTHING is removed from a failed case.
# status/<batch>.tsv lists every case; state/<batch>/collected marks a batch
# finished. Dry run unless --apply.

collect_usage() {
    cat >&2 <<'EOF'
Usage: sjob collect (--batch FILE ... | --all) [--apply] [--jobs N]
       sjob collect (--batch FILE ... | --all) --make-retry
  --apply        really archive and delete (default: dry run, changes nothing)
  --jobs N       collect N batches at the same time (default COLLECT_JOBS, 1).
                 NPROC and ZSTD_THREADS are shared among them. Each running
                 batch queries sacct, so keep N modest (4 to 8).
  --make-retry   pool the FAILED cases of the selected (already collected)
                 batches into new batch_NNNN_retry.txt file(s), sized like
                 the first selected batch, and clear each case's stale
                 .jobid so it can actually be resubmitted. A manual, separate
                 step -- never run as part of --apply.
  --verbose      (global -v) list every non-DONE case during a dry run
Settings: SUCCESS_FILES DELETE_GLOBS FAIL_PATTERNS RESULTS_DIR STATUS_DIR
          FAILURES_DIR MIN_AGE_MIN NPROC COLLECT_JOBS ... (see etc/sjob.conf.example)
EOF
}

# --------------------------------------------------------------------------
# Per-case helpers (run inside `sjob _worker collect ...`)
# --------------------------------------------------------------------------

# Print SUCCESS_FILES matches (relative to the case dir), one per line.
# Exit 0 only if every pattern matched a non-empty regular file.
collect_success_files_of() {
    (
        cd "$1" 2>/dev/null || exit 2   # $1 = the one case directory this call is checking
        shopt -s nullglob
        read -r -a pats <<<"$SUCCESS_FILES"
        ok=1
        for pat in "${pats[@]}"; do
            found=0
            for f in $pat; do
                if [[ -f $f && -s $f ]]; then printf '%s\n' "$f"; found=1; fi
            done
            ((found)) || ok=0
        done
        exit $((1 - ok))
    )
}

# Seconds since the newest file in the dir changed (huge if there is none).
collect_newest_age_sec() {
    local newest
    newest=$(find "$1" -maxdepth 1 -type f -printf '%T@\n' 2>/dev/null | sort -n | tail -n 1)   # $1 = the directory to check
    [[ -n $newest ]] || { echo 999999999; return; }
    echo $(($(date +%s) - ${newest%.*}))
}

# FAIL_PATTERNS lookup: prints the reason of the first matching entry.
collect_match_reason() {
    local entry pat reason
    for entry in "${FAIL_PATTERNS[@]}"; do
        pat="${entry%|*}"; reason="${entry##*|}"
        if grep -Eq -- "$pat" <<<"$1"; then printf '%s' "$reason"; return 0; fi   # $1 = the block of log text being searched
    done
    return 1
}

# One input line (tab separated, '-' = unknown):
#   rel  jobid  slurm_state  exit  elapsed  maxrss
# One output line:
#   rel  state  reason  slurm_state  exit  elapsed  maxrss  last_error_line
collect_classify_case() {
    local rel jobid sstate sexit selapsed smaxrss
    IFS=$'\t' read -r rel jobid sstate sexit selapsed smaxrss <<<"$1"   # $1 = one whole tab-separated input line, split into the 6 names above
    local dir="$CASE_ROOT/$rel" state reason="-" err="-" log_file="" tail_txt="" sc

    collect_emit() {
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$rel" "$state" "$reason" "$sstate" "$sexit" "$selapsed" "$smaxrss" "$err"
    }

    if [[ ! -d $dir ]]; then state=ACTIVE; reason=dir_missing; collect_emit; return; fi

    log_file=$(find "$dir" -maxdepth 1 -name 'slurm-*.out' -printf '%T@ %p\n' 2>/dev/null \
               | sort -n | tail -n 1 | cut -d' ' -f2-)   # newest slurm-*.out, if more than one exists

    # These Slurm states are all "finished, one way or another" -- fall through
    # to the success/failure check below. Anything else (PENDING, RUNNING, or
    # no Slurm record at all) is handled inside this case instead.
    case "$sstate" in
        COMPLETED|FAILED|TIMEOUT|OUT_OF_MEMORY|CANCELLED|NODE_FAIL|PREEMPTED|BOOT_FAIL|DEADLINE) : ;;
        -)  # Slurm knows nothing about it: judge by the files
            if [[ -z $log_file && ! -e $dir/.jobid ]] \
               && ! compgen -G "$dir/*part.sh" >/dev/null \
               && ! compgen -G "$dir/*.queued" >/dev/null; then
                state=ACTIVE; reason=not_submitted; collect_emit; return
            fi
            if (($(collect_newest_age_sec "$dir") < MIN_AGE_MIN * 60)); then
                state=ACTIVE; reason=recent_activity; collect_emit; return
            fi ;;
        LOCAL_PENDING|LOCAL_RUNNING)       # BACKEND=local: queued / being run by a worker
            state=ACTIVE; reason=$(tr 'A-Z' 'a-z' <<<"${sstate#LOCAL_}"); collect_emit; return ;;
        *)  state=ACTIVE; reason="slurm_$sstate"; collect_emit; return ;;   # PENDING, RUNNING, ...
    esac

    sc=0; collect_success_files_of "$dir" >/dev/null || sc=$?   # sc=0 only if every SUCCESS_FILES pattern was found
    if [[ $sstate == "-" || $sstate == COMPLETED ]] && ((sc == 0)); then
        state=DONE; collect_emit; return
    fi

    state=FAILED
    if [[ -n $log_file ]]; then tail_txt=$(tail -n 20 "$log_file" 2>/dev/null || true); fi
    if [[ -n $tail_txt ]]; then
        err=$(grep -v '^[[:space:]]*$' <<<"$tail_txt" | tail -n 1 | tr '\t\r' '  ' | cut -c1-200)
        [[ -n $err ]] || err="-"
    fi
    case "$sstate" in
        -|COMPLETED|FAILED)
            reason=$(collect_match_reason "$tail_txt") || reason=""
            if [[ -z $reason ]]; then
                if [[ $sstate == "-" && -z $log_file ]]; then reason=no_output
                elif [[ $sstate == COMPLETED ]]; then reason=missing_output
                else reason=unknown_error; fi
            fi ;;
        *)  reason=$(tr 'A-Z' 'a-z' <<<"$sstate") ;;   # timeout, out_of_memory, ...
    esac
    collect_emit
}

# Worker entry: arguments are classification input lines.
collect_classify_cases() {
    local line
    for line; do collect_classify_case "$line"; done   # "for line;" is short for "for line in "$@";" -- one argument (one input line) per loop turn
}

# --------------------------------------------------------------------------
# Batch-level helpers
# --------------------------------------------------------------------------

# $1 archive, $2 file of DONE rels, $3 optional expected entry count
collect_verify_archive() {
    local arch="$1" done_list="$2" expect="${3:-}" listing   # $1/$2/$3 captured into named variables right away; the rest of this function uses those names, not $1/$2/$3 directly
    listing=$(mktemp "$COLLECT_TMP/archive.XXXXXX") || return 1   # one per call: batches may run in parallel
    zstd -tq "$arch" || { rm -f "$listing"; return 1; }                              # the .zst compression itself isn't corrupt
    zstd -dcq "$arch" | tar -tf - >"$listing" || return 1      # and the tar inside it lists cleanly
    if [[ -n $expect && $(wc -l <"$listing") -ne $expect ]]; then
        info "  archive has $(wc -l <"$listing") entries, expected $expect"
        return 1
    fi
    [[ -z "$(LC_ALL=C comm -23 <(LC_ALL=C sort -u "$done_list") \
             <(sed 's|/[^/]*$||' "$listing" | LC_ALL=C sort -u))" ]]
}

collect_cleanup_done_cases() {
    local rel dir pat g nfiles=0 ndirs=0 list dirs
    local -a pats
    read -r -a pats <<<"$DELETE_GLOBS"
    list=$(mktemp "$COLLECT_TMP/cleanup.XXXXXX") || return 1    # files to delete, NUL-separated
    dirs=$(mktemp "$COLLECT_TMP/cleandirs.XXXXXX") || return 1  # case dirs, one per line
    while IFS= read -r rel; do
        dir="$CASE_ROOT/$rel"
        [[ -d $dir ]] || continue
        for pat in "${pats[@]}"; do
            (cd "$dir" && shopt -s nullglob && for g in $pat; do
                 if [[ -f $g || -L $g ]]; then printf '%s\0' "$dir/$g"; fi
             done) >>"$list"
        done
        printf '%s\n' "$dir" >>"$dirs"
    done <"$1"   # $1 = path to the file listing DONE cases, one "rel" path per line
    nfiles=$(tr -cd '\0' <"$list" | wc -c | tr -d ' ')
    xargs -0 -r rm -f -- <"$list"      # one rm per few thousand files, not one per file
    if [[ ${RMDIR_EMPTY:-1} == 1 ]]; then
        while IFS= read -r dir; do
            if rmdir "$dir" 2>/dev/null; then ndirs=$((ndirs + 1)); fi
        done <"$dirs"
    fi
    rm -f "$list" "$dirs"
    info "  cleanup: removed $nfiles files, $ndirs empty case dirs"
}

# Sets sacct.tsv (jobid state exit elapsed maxrss) for the jobs listed in $1
# (jobs.tsv: rel<TAB>jobid). Real Slurm job ids go through sacct in chunks;
# "farm:<jobname>" ids (META-Farm waves) are looked up once per name in squeue;
# "local:<case>" ids (BACKEND=local) are read from the case's .exitcode/.started.
#
# Note on the awk '...' scripts below: inside those quoted programs, $1, $2,
# $3... are AWK's OWN field variables -- "column 1 of the current input line",
# "column 2", and so on. They have nothing to do with this function's own
# $1/$2 (its bash arguments); awk is a separate little language here, with
# its own, unrelated set of $N variables.
collect_lookup_jobs() {
    local jobs="$1" out="$2" ids name rel jid rc st   # $1 = path to jobs.tsv (rel<TAB>jobid), $2 = path to write sacct.tsv to
    : >"$out"
    while IFS=$'\t' read -r rel jid; do
        if [[ -r $CASE_ROOT/$rel/.exitcode ]]; then
            rc=""; IFS= read -r rc <"$CASE_ROOT/$rel/.exitcode" || true
            rc="${rc//[[:space:]]/}"
            case "$rc" in
                0)           st=COMPLETED ;;
                124)         st=TIMEOUT ;;
                interrupted) st=NODE_FAIL; rc=- ;;
                *)           st=FAILED ;;
            esac
            [[ $rc == - ]] || rc="$rc:0"
            printf '%s\t%s\t%s\t-\t-\n' "$jid" "$st" "$rc" >>"$out"
        elif [[ -e $CASE_ROOT/$rel/.started ]]; then
            printf '%s\tLOCAL_RUNNING\t-\t-\t-\n' "$jid" >>"$out"
        else
            printf '%s\tLOCAL_PENDING\t-\t-\t-\n' "$jid" >>"$out"
        fi
    done < <(awk -F'\t' '$2 ~ /^local:/' "$jobs")
    if command -v sacct >/dev/null && awk -F'\t' '$2!="-" && $2 !~ /^(farm|local):/' "$jobs" | grep -q .; then
        while IFS= read -r ids; do
            # sacct prints one line per real Slurm job, plus a second ".batch"
            # line per job (which is where MaxRSS actually shows up). split($1, a, ".")
            # splits awk's column 1 ("12345" or "12345.batch") on the dot, so
            # a[1] is always the plain job id, used as the lookup key below.
            sacct -n -P -S "$SACCT_SINCE" -j "$ids" -o JobID,State,ExitCode,Elapsed,MaxRSS 2>/dev/null \
            | awk -F'|' -v OFS='\t' '
                { split($1, a, ".")
                  if ($1 !~ /\./) { st = $2; sub(/ .*/, "", st); S[a[1]] = st; E[a[1]] = $3; T[a[1]] = $4 }
                  else if ($1 ~ /\.batch$/ && $5 != "") M[a[1]] = $5 }
                END { for (i in S) print i, S[i], E[i], T[i], (M[i] == "" ? "-" : M[i]) }' \
            >>"$out" || true
        done < <(awk -F'\t' -v n="$SACCT_CHUNK" '$2!="-" && $2 !~ /^(farm|local):/ {
                    ids = ids (c++ % n ? "," : (ids == "" ? "" : "\n")) $2 }
                 END { print ids }' "$jobs" | grep .)
    fi
    if awk -F'\t' '$2 ~ /^farm:/' "$jobs" | grep -q . && command -v squeue >/dev/null; then
        while IFS= read -r name; do
            if [[ -n "$(squeue -u "${USER:-$(id -un)}" -h -n "${name#farm:}" -o %i 2>/dev/null)" ]]; then
                printf '%s\tRUNNING\t-\t-\t-\n' "$name" >>"$out"
            fi
        done < <(awk -F'\t' '$2 ~ /^farm:/ {print $2}' "$jobs" | sort -u)
    fi
}

collect_process_batch() {
    local bf="$1" name tmp statusf failf arch p rel nrel jid   # $1 = batch file path
    name=$(batch_name "$bf")
    statusf="$STATUS_DIR/$name.tsv"
    failf="$FAILURES_DIR/$name.tsv"
    arch="$RESULTS_DIR/$name.tar.zst"

    if stage_done "$name" collected; then info "[$name] already collected, skipping"; return 0; fi
    tmp="$COLLECT_TMP/$name"; mkdir -p "$tmp"

    # Resume: archive + status exist, only cleanup remains.
    if [[ -f $arch && -f $statusf ]]; then
        awk -F'\t' '!/^#/ && $2=="DONE" {print $1}' "$statusf" | LC_ALL=C sort >"$tmp/done.lst"
        info "[$name] resuming: archive and status exist, only cleanup remains"
        if ((COLLECT_APPLY)); then
            collect_verify_archive "$arch" "$tmp/done.lst" \
                || { info "[$name] archive failed verification, NOT deleting anything"; return 1; }
            collect_cleanup_done_cases "$tmp/done.lst"
            stage_mark "$name" collected
        else
            info "  (dry run) would clean up $(wc -l <"$tmp/done.lst") DONE cases"
        fi
        return 0
    fi

    local -a rels=()
    while IFS= read -r p; do rels+=("$(dest_rel "$p")"); done < <(batch_cases "$bf" | cut -f2)
    nrel=${#rels[@]}
    ((nrel > 0)) || { info "[$name] no cases listed, skipping"; return 0; }

    : >"$tmp/jobs.tsv"
    for rel in "${rels[@]}"; do
        jid="-"
        if [[ -r $CASE_ROOT/$rel/.jobid ]]; then
            jid=""; IFS= read -r jid <"$CASE_ROOT/$rel/.jobid" || true
            jid="${jid//[[:space:]]/}"; [[ -n $jid ]] || jid="-"
        fi
        printf '%s\t%s\n' "$rel" "$jid" >>"$tmp/jobs.tsv"
    done
    collect_lookup_jobs "$tmp/jobs.tsv" "$tmp/sacct.tsv"

    # This awk program reads sacct.tsv first (building a lookup table keyed
    # by job id), then jobs.tsv (printing one combined line per case). It
    # checks FILENAME instead of the usual "NR==FNR" trick, because if
    # sacct.tsv happens to be completely empty, NR==FNR would wrongly also be
    # true on jobs.tsv's very first line, mixing the two files up.
    awk -F'\t' -v OFS='\t' '
        FILENAME == ARGV[1] { s[$1] = $2 OFS $3 OFS $4 OFS $5; next }
        { if ($2 in s) print $1, $2, s[$2]; else print $1, $2, "-", "-", "-", "-" }
    ' "$tmp/sacct.tsv" "$tmp/jobs.tsv" >"$tmp/cases.tsv"

    parallel_workers collect collect_classify_cases <"$tmp/cases.tsv" >"$tmp/status.raw"
    LC_ALL=C sort -t $'\t' -k1,1 "$tmp/status.raw" >"$tmp/status.tsv"

    local n_done n_fail n_active
    n_done=$(awk -F'\t' '$2=="DONE"' "$tmp/status.tsv" | wc -l)
    n_fail=$(awk -F'\t' '$2=="FAILED"' "$tmp/status.tsv" | wc -l)
    n_active=$(awk -F'\t' '$2=="ACTIVE"' "$tmp/status.tsv" | wc -l)
    if ((n_done + n_fail + n_active != nrel)); then
        info "[$name] classification returned $((n_done + n_fail + n_active)) of $nrel cases; aborting this batch"
        return 1
    fi

    if ((n_active > 0)); then
        info "[$name] $n_active of $nrel cases not finished ($(awk -F'\t' '$2=="ACTIVE" {c[$3]++} END {for (r in c) printf "%s=%d ", r, c[r]}' "$tmp/status.tsv")); skipping this batch for now"
        return 0
    fi

    info "[$name] $nrel cases: $n_done DONE, $n_fail FAILED"
    if ((n_fail > 0)); then
        awk -F'\t' '$2=="FAILED" {c[$3]++} END {for (r in c) printf "    %-24s %d\n", r, c[r]}' "$tmp/status.tsv" >&2
    fi

    if ((!COLLECT_APPLY)); then
        if ((SJ_VERBOSE)); then awk -F'\t' '$2!="DONE" {print "    " $1 "\t" $3 "\t" $8}' "$tmp/status.tsv" >&2; fi
        info "  (dry run) would archive $n_done cases to $arch, record $n_fail failures, then delete: $DELETE_GLOBS"
        return 0
    fi

    mkdir -p "$STATUS_DIR" "$FAILURES_DIR" "$RESULTS_DIR" || return 1

    awk -F'\t' '$2=="DONE" {print $1}' "$tmp/status.tsv" >"$tmp/done.lst"
    local nfiles=0 f
    if ((n_done > 0)); then
        : >"$tmp/files.lst"
        while IFS= read -r rel; do
            while IFS= read -r f; do
                printf '%s/%s\n' "$rel" "$f" >>"$tmp/files.lst"
                nfiles=$((nfiles + 1))
            done < <(collect_success_files_of "$CASE_ROOT/$rel")
        done <"$tmp/done.lst"

        rm -f "$arch.tmp"
        if ! tar -C "$CASE_ROOT" -cf - -T "$tmp/files.lst" \
             | zstd -q -f -"$ZSTD_LEVEL" -T"$ZSTD_THREADS" -o "$arch.tmp"; then
            rm -f "$arch.tmp"; info "[$name] packing failed, nothing deleted"; return 1
        fi
        if ! collect_verify_archive "$arch.tmp" "$tmp/done.lst" "$nfiles"; then
            rm -f "$arch.tmp"; info "[$name] archive verification failed, nothing deleted"; return 1
        fi
    fi

    # status + failures first, archive last (its presence is the resume signal)
    {
        printf '#case\tstate\treason\tslurm_state\texit_code\telapsed\tmax_rss\tlast_error_line\n'
        cat "$tmp/status.tsv"
    } >"$statusf.tmp" && mv -f "$statusf.tmp" "$statusf" || return 1
    {
        printf '#case\tstate\treason\tslurm_state\texit_code\telapsed\tmax_rss\tlast_error_line\n'
        awk -F'\t' '$2=="FAILED"' "$tmp/status.tsv"
    } >"$failf.tmp" && mv -f "$failf.tmp" "$failf" || return 1
    if ((n_done > 0)); then
        mv -f "$arch.tmp" "$arch" || return 1
        info "  archived $n_done cases ($nfiles files) -> $arch ($(du -h "$arch" | cut -f1))"
        collect_cleanup_done_cases "$tmp/done.lst"
    fi
    stage_mark "$name" collected
    info "  recorded: $statusf, $failf"
}

collect_check_config() {
    require_var DEST_ROOT
    require_cmd zstd tar
    [[ -n "${SUCCESS_FILES// }" ]] || die "SUCCESS_FILES is empty"
    local pat; local -a all_pats
    read -r -a all_pats <<<"$SUCCESS_FILES $DELETE_GLOBS"      # no glob expansion here
    for pat in "${all_pats[@]}"; do
        [[ $pat != */* ]] || die "patterns must not contain '/': $pat"
    done
}

# collect_run_parallel N FILE...  -- run collect_process_batch for up to N
# batches at a time (background subshells). Each batch writes its messages to
# its own log, which is printed in one piece when the batch ends, so lines from
# different batches never mix. Returns 1 if any batch failed.
# NPROC and ZSTD_THREADS are split among the N batches.
collect_run_parallel() {
    local n="$1"; shift
    local inner=$(((NPROC + n - 1) / n)) zt="$ZSTD_THREADS"
    ((inner >= 1)) || inner=1
    if [[ $zt =~ ^[0-9]+$ ]]; then
        if ((zt == 0)); then zt=$inner; elif ((zt > 1)); then zt=$(((zt + n - 1) / n)); fi   # 0 = "all cores" for zstd
    fi
    local -a pids=() logs=()
    local bf name i=0 total=0 left=0 running r rc=0
    trap 'kill $(jobs -rp) 2>/dev/null; wait; rm -rf "$COLLECT_TMP"; exit 130' INT TERM

    collect_reap() {   # print the log of every finished batch (uses the caller's variables)
        local k
        running=" $(jobs -rp | tr '\n' ' ') "
        for ((k = 0; k < total; k++)); do
            [[ -n ${pids[$k]} && $running != *" ${pids[$k]} "* ]] || continue
            wait "${pids[$k]}"; r=$?
            cat "${logs[$k]}" >&2
            ((r == 0)) || rc=1
            pids[$k]=""; left=$((left - 1))
        done
    }

    for bf; do
        while :; do
            collect_reap
            (($(jobs -rp | wc -l) < n)) && break
            sleep 0.3
        done
        name=$(batch_name "$bf")
        logs[$total]="$COLLECT_TMP/$name.log"
        ( NPROC=$inner; ZSTD_THREADS=$zt; collect_process_batch "$bf" ) >"${logs[$total]}" 2>&1 &
        pids[$total]=$!; total=$((total + 1)); left=$((left + 1))
    done
    while ((left > 0)); do collect_reap; sleep 0.3; done
    trap - INT TERM
    return "$rc"
}

# collect_run_batches FILE...  -- uses COLLECT_APPLY and COLLECT_JOBS; the caller holds the lock.
collect_run_batches() {
    local rc=0 bf jobs_n="${COLLECT_JOBS:-1}"
    [[ $jobs_n =~ ^[1-9][0-9]*$ ]] || jobs_n=1
    COLLECT_TMP=$(mktemp -d "${TMPDIR:-/tmp}/sjob.XXXXXX") || die "cannot create temp dir"
    if (($# <= 1 || jobs_n <= 1)); then
        for bf; do collect_process_batch "$bf" || rc=1; done   # "for bf;" is short for "for bf in "$@";" -- one batch file per loop turn
    else
        collect_run_parallel "$jobs_n" "$@" || rc=1
    fi
    rm -rf "$COLLECT_TMP"
    return "$rc"
}

# collect_make_retry FILE...  -- pool the FAILED cases of already-collected
# batches and re-chunk them into new batch_NNNN<suffix>.txt files, sized like
# the FIRST FILE given (not tied to which original batch each case came
# from). Also clears each failed case's stale .jobid (and the farm backend's
# .queued marker) so the new files can actually be resubmitted -- otherwise
# the backend would see the old marker and just skip them again.
collect_make_retry() {
    local -a bfs=("$@")   # "$@" = the batch files selected via --batch/--all, in selection order
    ((${#bfs[@]})) || die "no batches selected"
    require_var DEST_ROOT

    local bf name failf gen max_gen=0
    for bf in "${bfs[@]}"; do
        name=$(batch_name "$bf")
        failf="$FAILURES_DIR/$name.tsv"
        [[ -f $failf ]] || die "[$name] no failures file yet ($failf) -- run 'sjob collect --apply' on it first"
        # A plain batch_NNNN has no suffix (generation 0); "_retry" is
        # generation 1, "_retry2" is generation 2, and so on. New files get
        # the highest generation among the selected batches, plus one.
        if [[ $name =~ _retry([0-9]*)$ ]]; then gen="${BASH_REMATCH[1]:-1}"; else gen=0; fi
        ((gen > max_gen)) && max_gen=$gen
    done
    local out_gen=$((max_gen + 1)) suffix="_retry"
    ((out_gen > 1)) && suffix="_retry${out_gen}"

    local size
    size=$(batch_cases "${bfs[0]}" | wc -l)   # chunk size = the case count of the FIRST selected batch
    ((size > 0)) || die "${bfs[0]} has no cases"

    mkdir -p "$BATCH_DIR" || die "cannot create $BATCH_DIR"

    local tmp; tmp=$(mktemp -d "${TMPDIR:-/tmp}/sjob-retry.XXXXXX") || die "mktemp failed"
    local pool="$tmp/pool.tsv"; : >"$pool"
    local src dest rel dir n=0

    for bf in "${bfs[@]}"; do
        name=$(batch_name "$bf")
        failf="$FAILURES_DIR/$name.tsv"
        # "<rel>\t<src>\t<dest>" for every case in this batch, so it can be
        # joined against failf's FAILED rels right below.
        : >"$tmp/cases.tsv"
        while IFS=$'\t' read -r src dest; do
            rel=$(dest_rel "$dest")
            printf '%s\t%s\t%s\n' "$rel" "$src" "$dest" >>"$tmp/cases.tsv"
        done < <(batch_cases "$bf")

        # failf always has at least its header line, so (unlike sacct.tsv in
        # collect_lookup_jobs) NR==FNR is safe here to tell these two files apart.
        while IFS=$'\t' read -r rel src dest; do
            printf '%s\t%s\n' "$src" "$dest" >>"$pool"
            dir=$(dest_to_case_dir "$dest")
            rm -f "$dir/.jobid"
            if [[ $BACKEND == farm ]]; then
                shopt -s nullglob
                rm -f "$dir"/*.molden.input.queued
                shopt -u nullglob
            elif [[ $BACKEND == local ]]; then
                # a worker skips any case that has .exitcode, and .started holds the attempt count
                rm -f "$dir/.exitcode" "$dir/.started"
            fi
            n=$((n + 1))
        done < <(awk -F'\t' '
            NR==FNR { if (!/^#/ && $2=="FAILED") want[$1]=1; next }
            ($1 in want) { print }
        ' "$failf" "$tmp/cases.tsv")
    done

    if ((n == 0)); then
        rm -rf "$tmp"
        info "no FAILED cases in the selected batch(es)"
        return 0
    fi

    # Continue numbering after the highest existing batch_NNNN<suffix>.txt,
    # the same way cmd_batches numbers plain batch_NNNN.txt files.
    local start
    start=$(
        shopt -s nullglob
        max=0
        for f in "$BATCH_DIR"/batch_*"$suffix".txt; do
            b=$(basename "$f" .txt); b="${b%$suffix}"; b="${b#batch_}"
            m=$((10#${b:-0}))   # 10#... forces base 10, so "0010" isn't read as octal
            ((m > max)) && max=$m
        done
        echo $((max + 1))
    )

    local i=0 num=$start file nfiles=0
    while IFS= read -r line; do
        if ((i % size == 0)); then
            file=$(printf '%s/batch_%04d%s.txt' "$BATCH_DIR" "$num" "$suffix")
            : >"$file"
            num=$((num + 1)); nfiles=$((nfiles + 1))
        fi
        printf '%s\n' "$line" >>"$file"
        i=$((i + 1))
    done <"$pool"

    rm -rf "$tmp"
    info "pooled $n FAILED case(s) from ${#bfs[@]} batch(es) into $nfiles file(s) in $BATCH_DIR: batch_$(printf '%04d' "$start")${suffix}.txt .. batch_$(printf '%04d' $((num - 1)))${suffix}.txt (size $size)"
    if [[ $BACKEND == farm ]]; then
        info "  cleared .jobid and .molden.input.queued markers for those $n case(s)"
    elif [[ $BACKEND == local ]]; then
        info "  cleared .jobid, .exitcode and .started for those $n case(s)"
    else
        info "  cleared .jobid markers for those $n case(s)"
    fi
}

cmd_collect() {
    COLLECT_APPLY=0
    SEL_FILES=(); SEL_ALL=0
    local used make_retry=0
    while (($#)); do                            # $# = args still unread
        case "$1" in                            # $1 = next arg to check
            --apply) COLLECT_APPLY=1; shift ;;
            --make-retry) make_retry=1; shift ;;
            --jobs) [[ ${2:-} =~ ^[1-9][0-9]*$ ]] || die "--jobs needs a positive number"; COLLECT_JOBS="$2"; shift 2 ;;
            -h|--help) collect_usage; return 0 ;;
            *) sel_opt "$@"; used=$?             # "$@" = everything from $1 onward; sel_opt looks at $1 (and $2 for --batch) and reports how many it used
               ((used)) || { collect_usage; die "unknown option: $1"; }
               shift "$used" ;;                  # drop however many args sel_opt just consumed (1 for --all, 2 for --batch FILE)
        esac
    done
    select_batches

    if ((make_retry)); then
        acquire_lock
        collect_make_retry "${SEL_BATCHES[@]}"
        return $?
    fi

    collect_check_config
    if ((COLLECT_APPLY)); then acquire_lock; fi
    local rc=0
    collect_run_batches "${SEL_BATCHES[@]}" || rc=1
    ((COLLECT_APPLY)) || info "(dry run: nothing was changed; pass --apply to act)"
    return "$rc"
}
