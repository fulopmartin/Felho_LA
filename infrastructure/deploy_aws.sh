#!/usr/bin/env bash
set -euo pipefail

action=${1:-apply}
case "$action" in
  package|plan|apply|destroy) ;;
  *)
    printf 'Használat: bash infrastructure/deploy_aws.sh [package|plan|apply|destroy] [Terraform argumentumok]\n' >&2
    exit 2
    ;;
esac
if (( $# )); then
  shift
fi

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
root_dir=$(cd -- "$script_dir/.." && pwd)
build_dir="$script_dir/.build"
python_bin=${PYTHON_BIN:-python3.11}

require() {
  if ! command -v "$1" >/dev/null; then
    printf 'Hiányzó parancs: %s\n' "$1" >&2
    exit 1
  fi
}

if [[ "$action" != package ]]; then
  require aws
  require terraform
  export AWS_DEFAULT_REGION=eu-central-1
  export AWS_PAGER=''
  aws sts get-caller-identity
fi

if [[ "$action" != destroy ]]; then
  require "$python_bin"
  "$python_bin" -c 'import sys; sys.exit(0 if sys.version_info[:2] == (3, 11) else "Python 3.11 szükséges")'
  mkdir -p "$build_dir"
  work_dir=$(mktemp -d)
  trap '"$python_bin" -c "import shutil, sys; shutil.rmtree(sys.argv[1])" "$work_dir"' EXIT
  "$python_bin" -m pip install \
    --disable-pip-version-check --no-compile --platform manylinux2014_x86_64 \
    --implementation cp --python-version 3.11 --only-binary=:all: \
    --target "$work_dir" -r "$root_dir/lambda_worker/requirements.txt"
  cp "$root_dir/lambda_worker/lambda_function.py" "$work_dir/"

  "$python_bin" - "$root_dir" "$work_dir" "$build_dir" <<'PY'
import sys
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

root, worker, build = map(Path, sys.argv[1:])
app_files = (
    "docker-compose.yml",
    "backend/Dockerfile",
    "backend/requirements.txt",
    "backend/database.py",
    "backend/s3_service.py",
    "backend/main.py",
    "frontend/.dockerignore",
    "frontend/Dockerfile",
    "frontend/nginx.conf",
    "frontend/package.json",
    "frontend/package-lock.json",
    "frontend/index.html",
    "frontend/tsconfig.json",
    "frontend/vite.config.ts",
)

def package(filename, directory, paths):
    destination = build / filename
    temporary = destination.with_suffix(".tmp")
    with ZipFile(temporary, "w", compression=ZIP_DEFLATED) as archive:
        for path in sorted(paths):
            info = ZipInfo(path.relative_to(directory).as_posix())
            info.external_attr = 0o100644 << 16
            archive.writestr(info, path.read_bytes(), compress_type=ZIP_DEFLATED)
    temporary.replace(destination)

frontend_assets = (
    path for folder in ("src", "public") for path in (root / "frontend" / folder).rglob("*")
    if path.is_file()
)
package("application.zip", root, [*(root / name for name in app_files), *frontend_assets])
package("lambda.zip", worker, (path for path in worker.rglob("*") if path.is_file()))
PY
  printf 'Elkészültek a telepítési csomagok: %s\n' "$build_dir"
fi

if [[ "$action" == package ]]; then
  exit 0
fi

terraform -chdir="$script_dir" init
terraform -chdir="$script_dir" validate
terraform -chdir="$script_dir" "$action" "$@"

if [[ "$action" == apply ]]; then
  terraform -chdir="$script_dir" output
fi
