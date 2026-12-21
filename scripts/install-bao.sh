#!/usr/bin/env bash
set -euo pipefail
umask 077

image='openbao/openbao@sha256:6e7c059d654591ae0bc342e9d86d7f8e8c63ecc3353d1b7ea9087da302969908'
directory="${HOME}/.local/share/openbao-pqc-tools"
docker_cmd=(docker)
if ! docker info --format '{{.ServerVersion}}' >/dev/null 2>&1; then
  docker_cmd=(sudo docker)
fi

mkdir -p "$directory"
temporary=$(mktemp "$directory/bao.XXXXXXXX")
container=''
cleanup() {
  if [[ -n "$container" ]]; then
    "${docker_cmd[@]}" rm -v "$container" >/dev/null
  fi
  rm -f -- "$temporary"
}
trap cleanup EXIT

"${docker_cmd[@]}" pull "$image"
container=$("${docker_cmd[@]}" create --network none --entrypoint /usr/bin/bao "$image")
"${docker_cmd[@]}" cp "$container:/usr/bin/bao" - | tar -xO > "$temporary"
chmod 700 "$temporary"
"$temporary" version | grep -E '^OpenBao v2\.7\.4([ (]|$)'
mv -- "$temporary" "$directory/bao-2.7.4"
printf 'BAO_BIN=%s\n' "$directory/bao-2.7.4"
