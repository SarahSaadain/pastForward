"""doctor: list the pipeline's conda environments and rebuild them."""

import shutil
import subprocess
import sys
from pathlib import Path

from .common import (
    CYAN,
    DIM,
    GREEN,
    RED,
    SDM_FLAG,
    YELLOW,
    _color,
    _die,
    _ensure_project_root,
    _live_tracked_pid,
    _load_config,
    _quip,
)
from .install import MIN_SNAKEMAKE, _dotted, _tool_version

MIN_FREE_GB = (
    50  # databases (Centrifuge index, ECMSD) plus intermediate files; warn below this
)


def _prereq_checks(config, free_bytes):
    """[(ok, text)] (ok True, False, or None for a warning) for the host prerequisites. config may be empty (no config/config.yaml)."""
    out = []
    found = _tool_version("snakemake")
    need = _dotted(MIN_SNAKEMAKE)
    out.append(
        (
            found is not None and found >= MIN_SNAKEMAKE,
            f"snakemake {_dotted(found) if found else 'not found'} (need >= {need})",
        )
    )
    free_gb = free_bytes / 1e9
    out.append(
        (
            free_gb >= MIN_FREE_GB,
            f"free disk here: {free_gb:.0f} GB (want >= {MIN_FREE_GB})",
        )
    )

    def get(*keys):
        node = config
        for k in keys:
            node = node.get(k) if isinstance(node, dict) else None
        return node

    tools = ("pipeline", "read_module", "taxonomic_screening", "tools")
    # (label, config keys, default location). A path the user set must exist (fail). An unset
    # one is downloaded or built on the first run, so a missing default only warns (None).
    for label, keys, default in (
        (
            "ECMSD database",
            tools + ("ecmsd", "settings", "database"),
            "resources/ecmsd_database",
        ),
        (
            "Centrifuge index",
            tools + ("centrifuge", "settings", "index"),
            "resources/centrifuge_index/p+h+v",
        ),
    ):
        path = get(*keys)
        p = Path(path or default)
        # The Centrifuge index is a file prefix (<index>.1.cf), the ECMSD database a folder.
        found = p.exists() or bool(list(p.parent.glob(p.name + ".*.cf")))
        if path:
            out.append((found, f"{label}: {path} ({'found' if found else 'missing'})"))
        elif not found:
            out.append(
                (
                    None,
                    f"{label}: {default} not present, will be downloaded or built on the first run",
                )
            )

    image = get("pipeline", "global", "container_image")
    if image:
        out.append(
            (
                shutil.which("apptainer") is not None,
                "apptainer on PATH (container_image is set)",
            )
        )
        if "://" not in image:
            out.append((Path(image).is_file(), f"container image file: {image}"))
    return out


def _known_env_names():
    # workflow/envs/<name>.yaml -> "<name>", e.g. "ecmsd", "reveal".
    return sorted(p.stem for p in Path("workflow/envs").glob("*.yaml"))


def _list_conda_envs():
    # --nolock: read-only, like check/preview - must not be blocked by, or block, a real run.
    proc = subprocess.run(
        [
            "snakemake",
            SDM_FLAG,
            "conda",
            "--list-conda-envs",
            "--cores",
            "1",
            "--nolock",
        ],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    if proc.returncode != 0:
        print(_color(RED, "snakemake --list-conda-envs failed:"), file=sys.stderr)
        print("\n".join(proc.stdout.splitlines()[-20:]), file=sys.stderr)
        sys.exit(proc.returncode)
    # The env table is the only tab-separated, 3-column output on the whole stream - everything
    # else is the usual startup logging (see initialize.smk), which never looks like that.
    # One row per rule, so an env shared by several rules is listed several times with the
    # same location. Deduplicate on location: the table would otherwise repeat it, and
    # --rebuild-envs would rmtree() the same directory twice and crash on the second try.
    envs = {}
    for line in proc.stdout.splitlines():
        parts = line.split("\t")
        if len(parts) == 3 and parts[0] != "environment":
            envs.setdefault(parts[2], {"env_file": parts[0], "location": parts[2]})
    return list(envs.values())


def cmd_doctor(argv):
    _ensure_project_root()
    rebuild = "--rebuild-envs" in argv
    names = [a for a in argv if a != "--rebuild-envs"]
    if not rebuild and names:
        _die(
            f"pastForward doctor: unknown argument(s): {' '.join(names)} (did you mean --rebuild-envs?)"
        )
    known = _known_env_names()
    unknown = [n for n in names if n not in known]
    if unknown:
        _die(
            f"pastForward doctor: unknown env name(s): {', '.join(unknown)}\nKnown envs: {', '.join(known)}"
        )

    config = _load_config([]) if Path("config/config.yaml").is_file() else {}
    checks = _prereq_checks(config, shutil.disk_usage(".").free)
    for ok, text in checks:
        tag = (
            _color(YELLOW, "warn")
            if ok is None
            else _color(GREEN, "ok  ")
            if ok
            else _color(RED, "FAIL")
        )
        print(f"{tag} {text}")
    print()
    if any(ok is False for ok, _ in checks):
        sys.exit(1)

    print(_color(DIM, "Resolving conda environments (snakemake --list-conda-envs)..."))
    envs = _list_conda_envs()
    if not envs:
        _die("pastForward doctor: no conda environments found for the current config.")

    targets = [e for e in envs if Path(e["env_file"]).stem in names] if names else envs

    print(f"{'ENV FILE':<28}{'STATUS':<10}LOCATION")
    for e in envs:
        built = Path(e["location"]).is_dir()
        # Pad the plain text first, then colorize - _color()'s ANSI codes would otherwise count
        # toward the width and throw off alignment.
        status = _color(
            GREEN if built else YELLOW, f"{'built' if built else 'missing':<10}"
        )
        marker = _color(CYAN, " (rebuilding)") if rebuild and e in targets else ""
        print(f"{Path(e['env_file']).name:<28}{status}{e['location']}{marker}")

    if not rebuild:
        print()
        print(
            _color(
                DIM,
                "Add --rebuild-envs [name ...] to force one or more of these to be recreated.",
            )
        )
        if all(Path(e["location"]).is_dir() for e in envs):
            _quip("doctor_ok")
        return

    pid = _live_tracked_pid()
    if pid is not None:
        _die(
            f"pastForward doctor: a run is active here (PID {pid}) and may be using these envs. "
            "Wait for it to finish or stop it with `./pastForward abort`, then retry."
        )

    print()
    removed = [e for e in targets if Path(e["location"]).is_dir()]
    for e in removed:
        shutil.rmtree(e["location"])
        print(_color(YELLOW, f"Removed {e['location']}"))
    if not removed:
        print(_color(DIM, "Nothing to remove - target environment(s) not yet built."))

    print()
    print(
        _color(
            DIM,
            f"Recreating via snakemake {SDM_FLAG} conda --conda-create-envs-only...",
        )
    )
    sys.exit(
        subprocess.call(
            ["snakemake", SDM_FLAG, "conda", "--conda-create-envs-only", "--cores", "1"]
        )
    )
