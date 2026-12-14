# Running in a container

You can run the tool steps of pastForward inside one Apptainer image instead of conda environments. Most users do not need this. For the easy path, run `./pastForward install`: it checks conda, creates the `pastforward` env with Snakemake if it is missing, and builds every tool env the config needs.

The container route needs Linux. On macOS, use conda.

There is no hosted image. You build your own from your checkout with a script that ships with pastForward. Snakemake itself and the `./pastForward` command still run on the host. Only the jobs run in the image.

## Why a build script

Plain `snakemake --containerize` leaves out the DeDup fork (post-deploy scripts are ignored, so the image would silently carry upstream DeDup 0.12.9). It also lists only the environments of the mappers the config selects. The script `workflow/scripts/container/build_image.sh` adds the DeDup fork (0.13.0), covers every mapper and every optional step, and builds one layer per environment.

## Requirements

- Linux, with Docker and Apptainer on your PATH.
- `snakemake` on your PATH (the `pastforward` env from `./pastForward install` has it).
- Network access during the build.
- About 30 GB of free disk space: the Docker image is about 25 GB, the `.sif` about 4 GB. A fresh build re-solves every environment, so allow roughly 20 minutes.

The script has no Apptainer-only path. Docker is required.

## 1. Build the image

From the repository root:

```bash
workflow/scripts/container/build_image.sh /path/to/image_folder
```

If Docker needs `sudo`, use `DOCKER="sudo docker" workflow/scripts/container/build_image.sh /path/to/image_folder`.

At the end the script prints the DeDup version in the image, the time, the size, the `sha256` and a `container_image:` line.

## 2. Tell the config about it

Put the printed line under `pipeline.global` in your `config.yaml`. Use an absolute path:

```yaml
pipeline:
  global:
    container_image: "/path/to/image_folder/pastforward.sif"
```

Without this key nothing changes: jobs run in conda envs. See [parameters.md](../config/parameters.md).

## 3. Run

```bash
./pastForward run --sdm conda apptainer --cores 8
```

`--sdm conda apptainer` means jobs use the image where a rule has a conda env, and Snakemake still falls back to conda for anything the image does not cover. Do a dry run first, as always.

## Data outside the project folder

Apptainer mounts only the project folder and your `$HOME`. A symlink in `<species>/input/` that points to another disk (for example `/mnt/data1/...`) fails with "No such file or directory". Mount that folder yourself:

```bash
./pastForward run --sdm conda apptainer --apptainer-args "--bind /mnt/data1" --cores 8
```

The same holds for `index_path` and any other path outside the project. Use the parent folder, not each file.

## What stays outside the image

- **Databases.** The Centrifuge index and the BUSCO lineages download into the project folder when first needed. They are not part of the image.
- **ECMSD and REVEAL from git.** `version_source: latest_release` and `dev` side-load code from GitHub into a conda env, so they work in conda mode only. The image holds the `conda` (bioconda) versions.
- **Network at start.** Several rules use a remote `wrapper:`, so Snakemake needs network access when a run starts, also in container mode.

## On a cluster

Container mode runs on Slurm. This was tested with the test project up to mapping. Compute nodes need Apptainer. Add `--sdm conda apptainer` and, for data outside the project folder, `--apptainer-args "--bind ..."` to your Slurm run, see [Running on Slurm](slurm.md).
