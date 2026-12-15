#!/bin/bash
# One whole node that runs `sjob worker` (BACKEND=local). Submit it from your
# work directory (the one with sjob.conf and state/): sbatch /path/to/sjob-worker.slurm
# Submit several to use several nodes: they all pull from the same queue.
#SBATCH --account=def-YOURPI
#SBATCH --nodes=1
#SBATCH --ntasks-per-node=1
#SBATCH --cpus-per-task=192          # the whole node
#SBATCH --time=24:00:00
#SBATCH --job-name=sjob-worker

cd "$SLURM_SUBMIT_DIR" || exit 1

# Optional, in ONE of the worker jobs only: also run the orchestrator on a few
# cores (set LOCAL_WORKERS=190 and NPROC=2 in sjob.conf to leave them free).
if [[ ${SJOB_ORCHESTRATE:-0} == 1 ]]; then
    sjob run --all --collect &
fi

sjob worker
rc=$?

# rc 3: stopped early, work is left -> queue the next worker. 0: nothing left.
if ((rc == 3)); then
    sbatch --dependency=afterany:"$SLURM_JOB_ID" "$0"
fi
wait
exit 0
