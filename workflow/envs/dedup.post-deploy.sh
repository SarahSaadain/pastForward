#!/usr/bin/env python3
"""
Side-loads our DeDup fork (https://github.com/SarahSaadain/DeDup) into this
conda environment, since the fork isn't published on bioconda -- only
unmodified upstream DeDup is (as the `dedup` package/command).

Snakemake runs this once, automatically, right after creating the conda
environment from the neighboring dedup.yaml (see "Post-Deployment Scripts
for Conda Environments" in the Snakemake docs) -- no manual setup needed,
and the dedup rule keeps calling the plain `dedup` command.

The installed wrapper is adapted from bioconda's own dedup.py
(recipes/dedup/dedup.py in bioconda-recipes) so the CLI surface matches:
`-Xm*`/`-D*`/`-XX*` args are recognized as JVM options and the rest is
passed through to the jar, with `_JAVA_OPTIONS` honored as a fallback if no
`-Xm*` arg is given. That means if this fork's improvements are ever
released under the upstream `dedup` bioconda package, this env's dependency
can just go back to `- dedup` (bioconda) and this file can be deleted --
no rule changes needed either way.

Fork: https://github.com/SarahSaadain/DeDup
Benchmarks vs. upstream DeDup: https://github.com/SarahSaadain/DeDup_comparison_fork
"""

import hashlib
import os
import shutil
import urllib.request

DEDUP_VERSION = "0.13.0"
DEDUP_JAR_NAME = f"DeDup-{DEDUP_VERSION}.jar"
DEDUP_JAR_URL = f"https://github.com/SarahSaadain/DeDup/releases/download/{DEDUP_VERSION}/{DEDUP_JAR_NAME}"
# Pinned: bump together with DEDUP_VERSION (sha256sum of the release jar).
DEDUP_SHA256 = "625065370ef3f7653564aebda83ee1fd054bbc0ffc14b95f3b1e7bee52320053"

conda_prefix = os.environ["CONDA_PREFIX"]
dedup_bin = os.path.join(conda_prefix, "bin", "dedup")

if os.path.isfile(dedup_bin):
    raise SystemExit(0)


def _sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


print(f"Side-loading DeDup fork {DEDUP_VERSION} into {conda_prefix}")

jar_dir = os.path.join(conda_prefix, "share", f"dedup-{DEDUP_VERSION}")
os.makedirs(jar_dir, exist_ok=True)
jar_path = os.path.join(jar_dir, DEDUP_JAR_NAME)

tmp_path = jar_path + ".tmp"
with urllib.request.urlopen(DEDUP_JAR_URL, timeout=60) as response, open(tmp_path, "wb") as out:
    shutil.copyfileobj(response, out)
if _sha256(tmp_path) != DEDUP_SHA256:
    os.remove(tmp_path)
    raise RuntimeError(f"downloaded {DEDUP_JAR_URL} does not match expected sha256 {DEDUP_SHA256}")
os.rename(tmp_path, jar_path)

# Wrapper adapted from bioconda-recipes' recipes/dedup/dedup.py, pointed at
# our fork's jar.
wrapper = f'''#!/usr/bin/env python3
import os
import sys
import subprocess
from os import access, getenv, X_OK

jar_path = {jar_path!r}
default_jvm_mem_opts = ['-Xms512m', '-Xmx1g']


def java_executable():
    java_home = getenv('JAVA_HOME')
    java_bin = os.path.join('bin', 'java')
    if java_home and access(os.path.join(java_home, java_bin), X_OK):
        return os.path.join(java_home, java_bin)
    return 'java'


def jvm_opts(argv):
    mem_opts = []
    prop_opts = []
    pass_args = []
    for arg in argv:
        if arg.startswith('-D') or arg.startswith('-XX'):
            prop_opts.append(arg)
        elif arg.startswith('-Xm'):
            mem_opts.append(arg)
        else:
            pass_args.append(arg)
    if mem_opts == [] and getenv('_JAVA_OPTIONS') is None:
        mem_opts = default_jvm_mem_opts
    return (mem_opts, prop_opts, pass_args)


def main():
    java = java_executable()
    mem_opts, prop_opts, pass_args = jvm_opts(sys.argv[1:])
    java_args = [java] + mem_opts + prop_opts + ['-jar', jar_path] + pass_args
    if '--jar_dir' in sys.argv[1:]:
        print(os.path.dirname(jar_path))
    else:
        sys.exit(subprocess.call(java_args))


if __name__ == '__main__':
    main()
'''

with open(dedup_bin, "w") as f:
    f.write(wrapper)
os.chmod(dedup_bin, 0o755)

print(f"DeDup fork {DEDUP_VERSION} installed at {dedup_bin}")
