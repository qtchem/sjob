# config.sh -- layered configuration.
#
# Precedence, lowest to highest:
#   built-in defaults < /etc/sjob.conf < ~/.config/sjob/conf
#   < ./sjob.conf < --config FILE < environment variables < flags
#
# Config files are plain bash with plain assignments (VAR=value). Environment
# variables win over every file, so  NPROC=4 sjob process --all  works.

SJ_VARS=(
    SOURCE_ENDPOINT DEST_ENDPOINT DEST_ROOT CASE_ROOT BATCH_DIR STATE_DIR
    ENV_SETUP ZSTD ORCA_2MKL NPROC MAX_QUEUED POLL_SECONDS SPART_ARGS BACKEND
    SUCCESS_FILES DELETE_GLOBS RMDIR_EMPTY RESULTS_DIR STATUS_DIR FAILURES_DIR
    ZSTD_LEVEL ZSTD_THREADS MIN_AGE_MIN SACCT_SINCE SACCT_CHUNK COLLECT_JOBS
    FARM_ROOT FARM_NJOBS FARM_ACCOUNT FARM_MEM FARM_TIME
    LOCAL_WORKERS LOCAL_CLAIM_FREE LOCAL_MAX_PENDING LOCAL_POLL_SECONDS
    LOCAL_STOP_MARGIN_MIN LOCAL_STALE_SEC LOCAL_IDLE_MIN LOCAL_CASE_TIMEOUT_MIN
    LOCAL_MAX_ATTEMPTS
)

sj_set_defaults() {
    SOURCE_ENDPOINT=""          # Globus endpoint UUIDs (required by `transfer`)
    DEST_ENDPOINT=""
    DEST_ROOT=""                # where batch_*.txt destinations live on the cluster
    CASE_ROOT=""                # where those dirs are NOW (default: DEST_ROOT)
    BATCH_DIR="."
    STATE_DIR="state"
    ENV_SETUP=""                # shell lines run once: pyenv activate, module load ...
    ZSTD="zstd"
    ORCA_2MKL=""                # default: $EBROOTORCA/orca_2mkl
    NPROC="${SLURM_CPUS_PER_TASK:-$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 1)}"
    MAX_QUEUED=800
    POLL_SECONDS=600
    SPART_ARGS="-s mbis avh-b -a 100:590"
    BACKEND="sbatch"            # sbatch | farm | local

    SUCCESS_FILES="data_denspart.json last_iteration_coeffs_*.npz"
    DELETE_GLOBS="*.molden.input *part.sh slurm-*.out .jobid .started .exitcode *.queued data_denspart.json last_iteration_coeffs_*.npz"
    RMDIR_EMPTY=1
    FAIL_PATTERNS=(
        'Integration error of dipole moment|dipole_integration'
        'molden or mkl file .* contains errors|molden_load_error'
        'MemoryError|python_memory_error'
    )
    RESULTS_DIR="results"
    STATUS_DIR="status"
    FAILURES_DIR="failures"
    ZSTD_LEVEL=10
    ZSTD_THREADS=0
    MIN_AGE_MIN=30
    COLLECT_JOBS=1
    SACCT_SINCE="now-30days"
    SACCT_CHUNK=500

    FARM_ROOT="metafarm"
    FARM_NJOBS=7
    FARM_ACCOUNT=""
    FARM_MEM="8G"
    FARM_TIME="10:00:00"

    # BACKEND=local: `sjob worker` jobs (one per whole node) pull batches from a queue.
    LOCAL_WORKERS="${SLURM_CPUS_ON_NODE:-$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 1)}"
    LOCAL_CLAIM_FREE=""         # free slots needed before taking the next batch (default: workers/4)
    LOCAL_MAX_PENDING=4         # `run`/`submit` wait while this many batches sit unclaimed
    LOCAL_POLL_SECONDS=30
    LOCAL_STOP_MARGIN_MIN=30    # no new case starts when less walltime than this is left
    LOCAL_STALE_SEC=600         # a worker silent for this long is dead; its batch is re-queued
    LOCAL_IDLE_MIN=30           # a worker leaves after this long with nothing to do
    LOCAL_CASE_TIMEOUT_MIN=0    # 0 = no per-case limit
    LOCAL_MAX_ATTEMPTS=3        # starts of one case (interrupted ones count) before giving up
}

# sj_load_config [EXPLICIT_FILE]
sj_load_config() {
    local explicit="${1:-}" v f tmp   # $1 = the optional EXPLICIT_FILE from --config FILE, if any was given
    local snapped=""    # names of variables set in the environment (bash 3.2: no associative arrays)
    # Before loading any config file, remember which SJ_VARS the environment
    # already set (e.g. `NPROC=4 sjob ...`), so they can win again at the end.
    for v in "${SJ_VARS[@]}"; do
        if [[ -n "${!v+x}" ]]; then printf -v "__sj_env_$v" '%s' "${!v}"; snapped+=" $v"; fi   # ${!v+x} = "is $v set at all?"
    done

    sj_set_defaults
    SJ_CONFIG_LOADED=()
    # The 3 files checked below, in order: system-wide, per-user, then the
    # directory sjob is run from. Each one found is sourced, so later = wins.
    SJ_CONFIG_SEARCHED=(/etc/sjob.conf "${XDG_CONFIG_HOME:-$HOME/.config}/sjob/conf" "$PWD/sjob.conf")
    for f in "${SJ_CONFIG_SEARCHED[@]}"; do
        if [[ -f $f ]]; then
            # shellcheck disable=SC1090
            source "$f"; SJ_CONFIG_LOADED+=("$f")
        fi
    done
    if [[ -n $explicit ]]; then
        [[ -f $explicit ]] || { printf 'ERROR: config not found: %s\n' "$explicit" >&2; exit 1; }
        # shellcheck disable=SC1090
        source "$explicit"; SJ_CONFIG_LOADED+=("$explicit")
    fi

    for v in $snapped; do tmp="__sj_env_$v"; printf -v "$v" '%s' "${!tmp}"; done   # restore the stashed env values, overriding the config files
    [[ -n $CASE_ROOT ]] || CASE_ROOT="$DEST_ROOT"
    DEST_ROOT="${DEST_ROOT%/}"
    CASE_ROOT="${CASE_ROOT%/}"
    export "${SJ_VARS[@]}"
}

# sj_config_note -- print which config files are in effect (to stderr).
sj_config_note() {
    local f
    printf '\nConfig files in use (later ones win):\n' >&2
    if ((${#SJ_CONFIG_LOADED[@]})); then
        for f in "${SJ_CONFIG_LOADED[@]}"; do printf '  %s\n' "$f" >&2; done
    else
        printf '  none found (using built-in defaults)\n  searched: %s\n' "${SJ_CONFIG_SEARCHED[*]}" >&2
    fi
    return 0
}
