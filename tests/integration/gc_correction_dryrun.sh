#!/usr/bin/env bash
# Dry-runs reveal_module.sequence_overview.settings.gc_correction on the synthetic project:
#   1. with the shipped SCG FASTA there is no candidate BAM: warn, no fit_gc_model, no --gc-model-in,
#   2. with the SCG selector picking the SCGs, fit_gc_model must run per sample and bam2so
#      must get --gc-model-in.
# No conda envs are built, so it needs only Snakemake on PATH.
#
# Usage: tests/integration/gc_correction_dryrun.sh
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$HERE/../.." && pwd)"
SRC="$HERE/synthetic_project"
source "$HERE/use_snakemake_env.sh"
P="$(mktemp -d -t pf_gc_correction.XXXXXX)"
trap 'rm -rf "$P"' EXIT
mkdir -p "$P/Dmel"
cp -r "$SRC/config" "$SRC/resources" "$P/"
cp -r "$SRC/Dmel/input" "$P/Dmel/"
ln -s "$REPO_ROOT/workflow" "$P/workflow"
FAILS=0

printf 'pipeline:\n  reveal_module:\n    sequence_overview:\n      settings:\n        gc_correction: true\n' >"$P/config/gc.yaml"
if ! (cd "$P" && snakemake --cores 2 --dryrun -p --configfile config/gc.yaml >log1 2>&1); then
  echo "FAIL  user SCGs: dry run failed"; tail -5 "$P/log1"; FAILS=$((FAILS + 1))
elif ! grep -q "REVEAL runs without GC correction" "$P/log1"; then
  echo "FAIL  user SCGs: no warning"; FAILS=$((FAILS + 1))
elif grep -q -e "REVEAL gcmodel" -e "--gc-model-in" "$P/log1"; then
  echo "FAIL  user SCGs: GC model planned without a candidate BAM"; FAILS=$((FAILS + 1))
else
  echo "PASS  user SCGs: warned, runs uncorrected"
fi

rm "$P"/Dmel/input/reveal_module/scg/*
printf 'species:\n  Dmel:\n    lineage: diptera_odb10\n' >>"$P/config/gc.yaml"
if ! (cd "$P" && snakemake --cores 2 --dryrun -p --configfile config/gc.yaml >log2 2>&1); then
  echo "FAIL  selector SCGs: dry run failed"; tail -5 "$P/log2"; FAILS=$((FAILS + 1))
else
  bad=""
  for ind in HistA ModB; do
    grep -q "REVEAL gcmodel .*${ind}_scg_library.sorted.bam" "$P/log2" || bad="$bad no-gcmodel-$ind"
    grep -q -- "--gc-model-in \"Dmel/processed/reveal_module/scg/gc_model/${ind}_gcmodel.tsv\"" "$P/log2" || bad="$bad no-gc-model-in-$ind"
  done
  if [ -n "$bad" ]; then echo "FAIL  selector SCGs:$bad"; FAILS=$((FAILS + 1)); else echo "PASS  selector SCGs: fit_gc_model feeds bam2so"; fi
fi
exit $((FAILS > 0))
