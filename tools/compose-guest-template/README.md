# Compose guest golden template

Builds `papita-compose-guest-<version>.tar.zst` from a Debian 13 vztmpl. The
archive holds Docker, Compose, PyYAML, and the pinned reconcile script. It holds
no secrets.

This recipe lives outside `deploy/` so it can be reviewed without a node change.
Building or uploading the archive is a separate approved action.

```bash
# Print the steps only.
./tools/compose-guest-template/build.sh --dry-run --version 0.1.0

# Build on a PVE node after approval. BASE_VZTMPL is a local vztmpl path.
BASE_VZTMPL=/var/lib/vz/template/cache/debian-13-standard_13.6-1_amd64.tar.zst \
  ./tools/compose-guest-template/build.sh --version 0.1.0
```

Pins default to the Debian 13 packages proven on the 2026-12-26 spike guest.
Override with `DOCKER_IO_VERSION`, `DOCKER_COMPOSE_VERSION`, and
`PYTHON3_YAML_VERSION`. Point `RECONCILE_SRC` at
`papita-compose-reconcile.sh` from the framework repo.

The build CT rootfs defaults to `local-lvm:8` because `local` cannot hold
container directories. Override with `ROOTFS`. The recipe writes the same
pretty-printed `/etc/docker/daemon.json` as the Ansible baseline. If the node
vzdump tmpdir (`VZDUMP_TMPDIR`, default `/var/tmp/vzdump`) is not searchable,
the script grants `a+rx` for the dump and restores the original mode.
