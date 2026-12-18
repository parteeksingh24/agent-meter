#!/bin/zsh
set -euo pipefail
project_root="${0:A:h:h}"
cd "$project_root"

extra_args=()
if [[ -n "${CI:-}" ]]; then
  has_parallel_flag=false
  for arg in "$@"; do
    if [[ "$arg" == "--parallel" || "$arg" == "--no-parallel" ]]; then
      has_parallel_flag=true
      break
    fi
  done
  if [[ "$has_parallel_flag" == false ]]; then
    extra_args+=(--no-parallel)
  fi
fi

swift test "${extra_args[@]}" "$@"
