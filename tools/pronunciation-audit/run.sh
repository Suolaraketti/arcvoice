#!/bin/sh
# Runs the audit with its own Python (in .cache/venv). See README.md.
set -e
here="$(cd "$(dirname "$0")" && pwd)"
export HF_HUB_OFFLINE=1
# Shares the Mac politely: low priority and at most three threads.
export OMP_NUM_THREADS=3 MKL_NUM_THREADS=3 VECLIB_MAXIMUM_THREADS=3 RAYON_NUM_THREADS=3
exec nice -n 10 "$here/.cache/venv/bin/python" "$here/audit.py" "$@"
