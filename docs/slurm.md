# Running on Slurm

A short how-to for running pastForward on a Slurm cluster. It was tested with the synthetic test project. For the general Snakemake options see [Running with Snakemake](snakemake.md).

Run every command from the repository root unless it says otherwise. Replace the `<...>` parts
with your own paths and names.

## 1. Set up on the login node

Compute nodes often have no internet access, so build everything on the login node first. Put
the repository, the conda environments and the conda package cache on a scratch filesystem that
the compute nodes can also see, not in your home folder.

```bash
P=/path/to/scratch/<project>
mkdir -p $P/{envs,conda-pkgs,pf_conda}

module load Conda
export CONDA_PKGS_DIRS=$P/conda-pkgs
export PF_CONDA_PREFIX=$P/pf_conda

conda create -y -p $P/envs/snakemake -c conda-forge -c bioconda \
  snakemake snakemake-executor-plugin-slurm
conda activate $P/envs/snakemake

cd $P
git clone https://github.com/SarahSaadain/pastForward.git
cd pastForward
git checkout develop
```

Build the conda environments for the test project. This needs internet, so do it now:

```bash
tests/integration/run_synthetic.sh --conda-create-envs-only
```

Set `CONDA_PKGS_DIRS` and `PF_CONDA_PREFIX` again in every new shell before you run anything.
`module load Conda` also has to come before them.

## 2. Write a cluster profile

Keep the profile outside the repository, in your home folder. Settings for your cluster go here,
not in the shipped profile.

```yaml
# ~/my_slurm_profile/config.yaml
executor: slurm
jobs: 20
latency-wait: 60
printshellcmds: true
```

If your cluster has no required account or partition, your default account is used. Otherwise add
`default-resources` with `slurm_account` and `slurm_partition`, as shown in
[Running with Snakemake](snakemake.md#running-on-an-hpc-cluster).

## 3. Dry run

A dry run checks that the profile loads and that Snakemake builds the job list. It submits nothing:

```bash
tests/integration/run_synthetic.sh --profile ~/my_slurm_profile -n
```

## 4. Submit the run

Snakemake runs on the cluster as a job, not on the login node. Write this driver script in your
scratch folder:

```bash
#!/bin/bash
# $P/run_synthetic.sbatch
#SBATCH --job-name=pf_synth
#SBATCH --cpus-per-task=1
#SBATCH --mem=1G
#SBATCH --time=2-00:00:00
#SBATCH --output=pf_synth.out
#SBATCH --error=pf_synth.err

P=/path/to/scratch/<project>
module unload snakemake 2>/dev/null
module load Conda
export CONDA_PKGS_DIRS=$P/conda-pkgs PF_CONDA_PREFIX=$P/pf_conda
conda activate $P/envs/snakemake
cd $P/pastForward
tests/integration/run_synthetic.sh --profile ~/my_slurm_profile --jobs 20 "$@"
```

Submit it from `$P`, so the logs land there:

```bash
cd $P
sbatch run_synthetic.sbatch
```

Extra arguments go to Snakemake. After a failed or killed run, fix the cause and continue with
`sbatch run_synthetic.sbatch --rerun-incomplete`; finished steps are not repeated.

The driver job asks for 1 GB and two days. Each pipeline step is submitted as its own job, with
the memory and time requests from the shipped profile (`workflow/profiles/default/profile.yaml`).

## 5. Check the status

```bash
squeue --me                          # PENDING, RUNNING, or gone
sacct -j <jobid> --format=JobID,JobName,ReqMem,MaxRSS,State,ExitCode,Elapsed
seff <jobid>                         # CPU and memory use, once the job has finished
tail -f $P/pf_synth.err              # Snakemake progress: "N of M steps (X%) done"
```

Snakemake's own log is in `pastForward/tests/integration/synthetic_project/.snakemake/log/`.

## 6. Check the results

When the run has finished without errors, run the known-answer checks from the repository root:

```bash
python3 -m unittest tests/integration/test_synthetic_run.py -v
```

## Troubleshooting

- **`OUT_OF_MEMORY` on small rules**. Check
  the requested and used memory with `sacct` (see step 5). Raise the memory for
  the failed rule with `--set-resources <rule>:mem_mb=1000` in the profile, or with the same flag
  on the command line.
- **`Directory cannot be locked`** after a killed run: run
  `tests/integration/run_synthetic.sh --unlock`, then submit again.
- **A job is rejected at submission** (account or partition): add the value to
  `default-resources` in your profile, as described in step 2.
- **A rule needs internet on a compute node**: its conda env was not built. Run
  `tests/integration/run_synthetic.sh --conda-create-envs-only` on the login node, then resubmit.
