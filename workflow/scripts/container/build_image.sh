#!/usr/bin/env bash
# Build a pastForward container image (.sif) from this checkout. Nothing is downloaded from or
# pushed to a registry. Needs snakemake, docker and apptainer on PATH, network access, about
# 10 GB of disk and about 20 min.
#
# Why not plain `snakemake --containerize`: it leaves out the DeDup fork (post-deploy scripts are
# ignored, so the image would carry upstream DeDup 0.12.9), writes COPY paths outside the build
# context, puts all envs in one layer, and lists only the envs of the mappers the config selects.
# This script runs it once per mapper, merges the env lists, adds the fork and builds one layer per env.
#
# Usage:  workflow/scripts/container/build_image.sh [OUTDIR]     (default: ./pastforward_image)
#         DOCKER="sudo docker" workflow/scripts/container/build_image.sh   (docker needs sudo)
# Then put the printed `container_image:` line under pipeline.global in your config and run with
#   ./pastForward run --sdm conda apptainer --apptainer-args "--bind <data folder>"
set -euo pipefail
export LC_ALL=C
DOCKER=${DOCKER:-docker}
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
OUT=$(mkdir -p "${1:-pastforward_image}" && cd "${1:-pastforward_image}" && pwd)
MAX_LAYER_GB=8
for tool in snakemake apptainer ${DOCKER%% *}; do
    command -v "$tool" >/dev/null || { echo "ERROR: $tool not on PATH" >&2; exit 2; }
done

cd "$OUT"
for d in context gen; do
    [ -e "$d" ] && [ ! -e "$d/.pastforward-build" ] && { echo "ERROR: $OUT/$d exists and is not from this script; use an empty OUTDIR" >&2; exit 2; }
done
rm -rf context gen && mkdir -p context/envs gen && touch context/.pastforward-build gen/.pastforward-build

# 1. One --containerize pass per mapper. The synthetic test project switches every step on
#    (mapDamage, DeDup, REVEAL, both screening tools); version_source stays at its default, conda.
for f in "$REPO"/workflow/rules/reference_module/processing/mappers/*.smk; do
    m=$(basename "$f" .smk); m=${m//_/-}
    cat > "gen/$m.yaml" <<EOT
pipeline:
  reference_module: {mapping: {settings: {mapper: "$m"}}}
  reveal_module:
    mapping: {settings: {mapper: "$m"}}
    scg_selector: {settings: {mapper: "$m"}}
EOT
    echo "containerize: $m"
    snakemake -s "$REPO/workflow/Snakefile" --directory "$REPO/.test" --configfile "$REPO/.test/config/config.yaml" "$OUT/gen/$m.yaml" \
        --containerize --cores 1 > "gen/$m.Dockerfile"
done

# 2. Merge: every env once, COPY sources from a small build context, one RUN per env, DeDup fork last.
python3 - "$REPO" <<'EOT'
import glob, os, re, shutil, sys
repo = sys.argv[1]
blocks = {}                                   # prefix -> block text, first seen wins
for path in sorted(glob.glob("gen/*.Dockerfile")):
    text = open(path).read()
    head, *chunks = re.split(r"(?m)^(?=# Conda environment:)", text)
    chunks[-1] = re.split(r"(?m)^RUN conda env create", chunks[-1])[0]   # drop the one-layer RUN chain
    for c in chunks:
        blocks.setdefault(re.search(r"RUN mkdir -p (/conda-envs/\w+)", c).group(1), c)
out = ["FROM condaforge/miniforge3:latest", 'LABEL io.github.snakemake.containerized="true"']
dedup = None
for prefix, c in blocks.items():
    m = re.search(r"^COPY (\S+) ", c, re.M)
    if m:                                     # local env file: copy it into the build context
        name = os.path.basename(m.group(1))
        shutil.copy(os.path.join(repo, "workflow/envs", name), "context/envs/" + name)
        c = c.replace(m.group(1), "envs/" + name)
        if name == "dedup.yaml":
            dedup = prefix
    out.append(c.rstrip("\n"))
out += [f"RUN conda env create --prefix {p} --file {p}/environment.yaml && conda clean --all -y" for p in blocks]
assert dedup, "dedup.yaml not among the envs"
shutil.copy(os.path.join(repo, "workflow/envs/dedup.post-deploy.sh"), "context/dedup.post-deploy.sh")
out += ["COPY dedup.post-deploy.sh /tmp/dedup.post-deploy.sh",
        f"RUN CONDA_PREFIX={dedup} {dedup}/bin/python3 /tmp/dedup.post-deploy.sh"]
open("context/Dockerfile", "w").write("\n".join(out) + "\n")
open("dedup_prefix.txt", "w").write(dedup)
print(f"envs in image: {len(blocks)}")
EOT
grep -o 'envs/[A-Za-z0-9_]*\.yaml\|snakemake-wrappers/[^ ]*' context/Dockerfile | sort -u > env_list.txt

# 3. Docker build, layer check, .sif.
TAG=pastforward-image:$(date +%Y%m%d)
start=$(date +%s)
$DOCKER build -t "$TAG" context
$DOCKER history --human=false --format '{{.Size}}' "$TAG" \
    | awk -v m=$MAX_LAYER_GB '$1>m*1e9 {print "LAYER OVER " m " GB: " $1; bad=1} END{exit bad}'
echo "DeDup in image: $($DOCKER run --rm "$TAG" grep -o 'DeDup-[0-9.]*jar' "$(cat dedup_prefix.txt)/bin/dedup")"
SIF=$OUT/pastforward.sif
export APPTAINER_TMPDIR=$OUT/tmp APPTAINER_CACHEDIR=$OUT/cache; mkdir -p "$APPTAINER_TMPDIR" "$APPTAINER_CACHEDIR"
if [ "$DOCKER" = docker ]; then
    apptainer build -F "$SIF" "docker-daemon://$TAG"
else   # apptainer cannot reach the daemon through sudo: go through an archive (about 25 GB, removed again)
    $DOCKER save "$TAG" > "$OUT/image.tar"   # redirect, so the archive is owned by you, not root
    apptainer build -F "$SIF" "docker-archive://$OUT/image.tar"
    rm -f "$OUT/image.tar"
fi
rm -rf "$APPTAINER_TMPDIR"

echo
echo "built in $(( $(date +%s) - start )) s, $(du -h "$SIF" | cut -f1); sha256 $(sha256sum "$SIF" | cut -d' ' -f1)"
echo "Put this under pipeline.global in your config:"
echo "    container_image: \"$SIF\""
