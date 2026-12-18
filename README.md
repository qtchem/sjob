# sjob

`sjob` runs the whole spart pipeline on DRAC clusters (Nibi, Fir, Narval) from one command. It takes a list of case directories and carries them through transfer, preparation, job submission and cleanup. It was built for millions of small single-core ORCA/spart cases.

```
batches  ->  transfer  ->  process   ->  submit    ->  (jobs run)  ->  collect   ->  report
split        Globus        zstd -d +     spart +        Slurm or        sort, pack,    counts
the list     *gbw*         orca_2mkl     sbatch         META-Farm       clean up
```

## Install

```bash
./install.sh                  # installs to ~/.local/bin/sjob
./install.sh /some/prefix     # or somewhere else
./install.sh --uninstall      # remove it again
```

Make sure the install directory's `bin` is on your `PATH`. The installer warns you if it isn't.

To update, pull the repo and run `./install.sh` again. It replaces the installed copy. Your config files are not touched.

## Quick start

Work in a fresh directory. `sjob` keeps all its files (batches, state, results) in the directory you run it from.

```bash
mkdir work && cd work
cp /path/to/sjob/etc/sjob.conf.example sjob.conf
$EDITOR sjob.conf                    # set the endpoints, DEST_ROOT and ENV_SETUP

sjob batches sources.txt --size 500  # sources.txt: one source directory per line
sjob run --all --collect             # transfer -> process -> submit, then collect finished batches
sjob status                          # progress per batch, plus the queue length
sjob collect --all                   # dry run: shows what would be archived
sjob collect --all --apply           # do it for real
sjob collect --all --apply --jobs 4  # collect four batches at a time
sjob report                          # summary of the results
```

`sjob run` can be stopped and started again at any time. Every stage skips work that is already done.

## Commands

| Command | What it does |
|---|---|
| `batches LIST --size N` | Splits a list of source directories into `batch_0001.txt`, `batch_0002.txt`, ... Each line is `<source> <DEST_ROOT>/<source>`. Numbering continues from existing batches. Unsafe paths and duplicates are rejected. |
| `transfer` | Starts a Globus transfer of the `*gbw*` files and waits for it. The task id is saved, so an interrupted run waits for the same task instead of starting a new one. |
| `process` | Runs `zstd -d` and `orca_2mkl` on every case, `NPROC` cases at a time. |
| `submit` | Renames the Molden files, runs `spart ... -j`, submits the jobs and records the job id in `<case>/.jobid`. |
| `collect` | Looks at finished cases and sorts them into DONE and FAILED (see below). |
| `report` | Summarises the results by state, failure reason and dataset. |
| `run` | Runs the stages above over many batches. The next batch's transfer overlaps with the current batch's processing. Options: `--collect`, `--max-batches N`, `--dry-run`. |
| `status` | Shows stage progress, DONE/FAILED counts and the current `squeue` length (or the worker queue with `BACKEND=local`). |
| `worker` | Only for `BACKEND=local`. Runs queued cases on every core of the node it runs on (see "Whole-node clusters"). |

Commands that work on batches take `--batch FILE` (repeatable) or `--all`. Run `sjob <command> --help` for the options of each command. `collect` is always a dry run unless you add `--apply`.

## How `collect` works

For each batch, once every case has finished:

1. **Still running?** If any case is pending or running in Slurm, the whole batch is skipped and checked again next time. Slurm is queried once per 500 job ids.
2. **DONE** means Slurm says `COMPLETED` and every pattern in `SUCCESS_FILES` matches a non-empty file.
3. **Anything else is FAILED**, with a reason. The reason is the Slurm state (`timeout`, `out_of_memory`, ...), or the first `FAIL_PATTERNS` match in the end of `slurm-*.out`, or `unknown_error`.
4. **Cases without a job id** (for example data made by the old scripts) are judged by their files. A case whose newest file is younger than `MIN_AGE_MIN` minutes counts as still running.

What happens to each group:

- DONE cases are packed into `results/<batch>.tar.zst`. The files in `DELETE_GLOBS` are removed afterwards.
- FAILED cases are listed in `failures/<batch>.tsv`. They are left exactly as they are, and nothing is retried.
- To run the failed cases again, use `sjob collect --batch FILE --make-retry` (a separate step, never part of `--apply`). It pools the FAILED cases of the selected, already collected batches into new `batch_NNNN_retry.txt` files and clears the markers that would make a backend skip them (for `BACKEND=local`: `.jobid`, `.exitcode`, `.started`). Then transfer, process and submit the new files as usual.

`--jobs N` (or `COLLECT_JOBS` in the config) collects N batches at the same time. `NPROC` and `ZSTD_THREADS` are split among them, and the messages of each batch are printed together when it ends. Each running batch asks `sacct` about its jobs, so keep N modest. The default is 1, which behaves as before. Run it inside a small Slurm job rather than on a login node.

`--jobs N` (or `COLLECT_JOBS` in the config) collects N batches at the same time. `NPROC` and `ZSTD_THREADS` are split among them, and the messages of each batch are printed together when it ends. Each running batch asks `sacct` about its jobs, so keep N modest. The default is 1, which behaves as before. Run it inside a small Slurm job rather than on a login node.

The archive is written to a temporary file and tested first (`zstd -t`, entry count, every DONE case present). Only then is it moved into place, and only then is anything deleted. If `collect` crashes after that point, the next run just finishes the cleanup.

## Configuration

Settings are read from these places. Later ones win:

1. built-in defaults
2. `/etc/sjob.conf`
3. `~/.config/sjob/conf`
4. `./sjob.conf`
5. `--config FILE`
6. environment variables, so `NPROC=4 sjob process --all` always wins

Config files are plain shell assignments such as `NPROC=4`. Do not use the `: "${NPROC:=4}"` form. `etc/sjob.conf.example` lists every setting with comments.

The settings you will touch most often:

| Setting | Meaning |
|---|---|
| `SOURCE_ENDPOINT`, `DEST_ENDPOINT` | Globus endpoint ids. |
| `DEST_ROOT` | Where cases are copied to. It is required, and batch files only hold paths below it. |
| `ENV_SETUP` | Shell lines that load your Python environment and modules. |
| `NPROC` | Cases processed at once. |
| `MAX_QUEUED` | `run` waits while this many of your jobs are queued or running. |
| `SPART_ARGS` | Extra arguments for `spart`. |
| `BACKEND` | `sbatch` (default), `farm` or `local` (whole-node workers, see below). |
| `SUCCESS_FILES`, `DELETE_GLOBS`, `FAIL_PATTERNS` | What counts as success, what gets removed, and how failures are named. |

## Backends

- **`sbatch`** (default): one Slurm job per case, from the script that `spart -j` writes.
- **`local`** (`BACKEND=local`): no job per case; whole-node `sjob worker` jobs pull batches from a queue (see "Whole-node clusters").
- **`farm`** (`BACKEND=farm`): one META-Farm wave per batch, with one `spart` line per case in `table.dat`.
  - `ENV_SETUP` must include `module load meta-farm`.
  - Each case gets `.jobid = farm:spf_wave_<batch>`, and its log goes to `slurm-farm.out`. `collect` waits while the wave is queued.
  - Slurm has no per-case state here, so failures are judged from the files and the log only. This is the main drawback of `farm`.

## Whole-node clusters (`BACKEND=local`)

Some clusters, such as Trillium, only give out whole nodes (192 cores). One Slurm job per case would waste almost all of each node, so with `BACKEND=local` there is no job per case:

- `sjob submit` (and `sjob run`) only put a batch into a queue directory, `state/queue/`.
- `sjob worker` runs inside a Slurm job (or on any machine). It takes batches from the queue and runs `spart` on every core it was given, one case per core. A whole node is the usual choice, but any number of cores works, and workers of different sizes can run side by side. As soon as a core is free it starts the next case.
- You can start as many worker jobs as you like, at any time. They share the queue, and each batch is taken by exactly one of them.

```bash
# sjob.conf
BACKEND=local
LOCAL_WORKERS=190        # cases at once per node (leave a couple of cores for sjob run)

sjob run --all --collect                     # orchestrator: transfer -> process -> queue (2 cores are plenty)
sbatch /path/to/sjob/etc/sjob-worker.slurm   # one whole node; repeat for more nodes
sjob status                                  # shows batches waiting / taken / workers alive
```

`etc/sjob-worker.slurm` is a template job script. It can also start the orchestrator in the same job (`SJOB_ORCHESTRATE=1`), and it queues the next worker job when this one stops with work left.

Make the batch size a multiple of `LOCAL_WORKERS` (for example 190 cases per batch) so that a batch fills a node.

**The 24-hour limit.** A worker stops starting new cases when less than `LOCAL_STOP_MARGIN_MIN` minutes of walltime are left (set it above your longest case), waits for the running ones, hands any untouched batch back to the queue and exits with status 3. On SIGTERM it stops the running cases at once and gives them back. Cases that were interrupted simply run again in the next worker.

**If a worker dies without cleaning up** (a node failure, for example), its batch is put back in the queue by the next worker that notices, once the dead worker has been silent for `LOCAL_STALE_SEC` seconds. A case that has been started `LOCAL_MAX_ATTEMPTS` times without ever finishing is given up and shows up in `collect` as `node_fail`, so one bad case cannot take down every node forever.

**Per case**, a worker writes `.started` (number of starts), `slurm-local.out` (the log) and `.exitcode` when `spart` ends. `collect` uses these: exit code 0 plus the `SUCCESS_FILES` is DONE, anything else is FAILED with the usual reasons (`LOCAL_CASE_TIMEOUT_MIN` gives `timeout`). A case that has no `.exitcode` yet counts as still running, so `collect` waits.

`sjob worker` uses only bash features available in bash 3.2, but it is meant for the cluster: it needs GNU `stat`, `find` and (optionally) `timeout`.

## Where files go

Everything is relative to the directory you run `sjob` in:

| Path | Contents |
|---|---|
| `batch_*.txt` | The batches. |
| `state/` | Stage markers, the lock file, Globus task ids and, with `BACKEND=local`, the worker queue (`state/queue/`). |
| `results/` | One `.tar.zst` per collected batch. |
| `status/` | DONE/FAILED records, read by `report`. |
| `failures/` | One `.tsv` per batch listing the failed cases. |

Most of these locations can be changed in the config (`STATE_DIR`, `RESULTS_DIR`, `STATUS_DIR`, `FAILURES_DIR`, `BATCH_DIR`).
