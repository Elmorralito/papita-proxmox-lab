#!/usr/bin/env bash
# Build a versioned Compose guest LXC template. Does not upload or create guests
# unless --dry-run is omitted. Upload stays a separate approved action.
set -euo pipefail

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
version=""
dry_run=0
out_dir="${OUT_DIR:-${here}/dist}"
base_vztmpl="${BASE_VZTMPL:-}"
reconcile_src="${RECONCILE_SRC:-}"
docker_io_version="${DOCKER_IO_VERSION:-26.1.5+dfsg1-9+deb13u1+b1}"
docker_compose_version="${DOCKER_COMPOSE_VERSION:-2.26.1-4}"
python3_yaml_version="${PYTHON3_YAML_VERSION:-6.0.2-1+b2}"
build_vmid="${BUILD_VMID:-899}"

usage() {
  echo "usage: $0 --version <semver> [--dry-run]" >&2
  exit 2
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version)
      version="${2:-}"
      shift 2
      ;;
    --dry-run)
      dry_run=1
      shift
      ;;
    *)
      usage
      ;;
  esac
done

[[ -n "$version" ]] || usage
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "version must be MAJOR.MINOR.PATCH" >&2
  exit 2
}

archive="papita-compose-guest-${version}.tar.zst"
manifest="${out_dir}/papita-compose-guest-${version}.MANIFEST"
sha_file="${out_dir}/${archive}.sha256"

echo "template: ${archive}"
echo "docker.io=${docker_io_version}"
echo "docker-compose=${docker_compose_version}"
echo "python3-yaml=${python3_yaml_version}"
echo "reconcile=${reconcile_src:-"(required at build)"}"
echo "base=${base_vztmpl:-"(required at build)"}"
echo "out=${out_dir}"

if [[ "$dry_run" -eq 1 ]]; then
  echo "dry-run: would create a throwaway CT, install pins, write the archive, then destroy the CT"
  exit 0
fi

[[ -n "$base_vztmpl" ]] || {
  echo "BASE_VZTMPL must be a Debian 13 vztmpl path or volume id" >&2
  exit 1
}
if [[ "$base_vztmpl" == /* && ! -f "$base_vztmpl" ]]; then
  echo "BASE_VZTMPL file does not exist" >&2
  exit 1
fi
[[ -n "$reconcile_src" && -f "$reconcile_src" ]] || {
  echo "RECONCILE_SRC must point at papita-compose-reconcile.sh" >&2
  exit 1
}
command -v pct >/dev/null
command -v vzdump >/dev/null
command -v zstd >/dev/null
command -v sha256sum >/dev/null

mkdir -p "$out_dir"

cleanup() {
  pct stop "$build_vmid" >/dev/null 2>&1 || true
  pct destroy "$build_vmid" --purge >/dev/null 2>&1 || true
}
trap cleanup EXIT

if pct status "$build_vmid" >/dev/null 2>&1; then
  echo "build VMID ${build_vmid} is already in use" >&2
  exit 1
fi

pct create "$build_vmid" "$base_vztmpl" \
  --hostname "papita-compose-template" \
  --unprivileged 1 \
  --features nesting=1 \
  --memory 1024 \
  --cores 1 \
  --net0 name=eth0,bridge=vmbr0,ip=dhcp \
  --ostype debian
pct start "$build_vmid"
pct exec "$build_vmid" -- bash -lc "export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq \
    docker.io=${docker_io_version} \
    docker-compose=${docker_compose_version} \
    python3-yaml=${python3_yaml_version} \
    ca-certificates
  mkdir -p /etc/docker /usr/local/lib/docker/cli-plugins /usr/local/sbin /etc/papita
  cat >/etc/docker/daemon.json <<'EOF'
{
  \"userland-proxy\": false,
  \"log-driver\": \"json-file\",
  \"log-opts\": { \"max-size\": \"10m\", \"max-file\": \"3\" }
}
EOF
  ln -sfn /usr/bin/docker-compose /usr/local/lib/docker/cli-plugins/docker-compose
  systemctl enable docker
"
pct push "$build_vmid" "$reconcile_src" /usr/local/sbin/papita-compose-reconcile.sh
pct exec "$build_vmid" -- chmod 0755 /usr/local/sbin/papita-compose-reconcile.sh
pct stop "$build_vmid"

# vzdump of a stopped CT is the vztmpl source; keep the archive name immutable.
tmpdir="$(mktemp -d)"
vzdump "$build_vmid" --dumpdir "$tmpdir" --mode stop --compress zstd
built="$(find "$tmpdir" -name 'vzdump-lxc-*.tar.zst' | head -n 1)"
[[ -n "$built" ]] || {
  echo "vzdump did not produce an archive" >&2
  exit 1
}
cp "$built" "${out_dir}/${archive}"
sha256sum "${out_dir}/${archive}" >"$sha_file"
{
  echo "name=${archive}"
  echo "version=${version}"
  echo "docker.io=${docker_io_version}"
  echo "docker-compose=${docker_compose_version}"
  echo "python3-yaml=${python3_yaml_version}"
  echo "reconcile_sha256=$(sha256sum "$reconcile_src" | awk '{print $1}')"
} >"$manifest"

echo "wrote ${out_dir}/${archive}"
echo "upload is a separate approved action"
