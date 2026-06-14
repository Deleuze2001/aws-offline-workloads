#!/bin/bash
set -euo pipefail

die() {
  echo "stage-ollama: $*" >&2
  exit 1
}

[ "$#" -eq 3 ] || die "usage: stage-ollama.sh MODEL BUCKET AWS_REGION"

model=$1
bucket=$2
region=$3

[[ "$model" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*(:[A-Za-z0-9][A-Za-z0-9._-]*)?$ ]] || die "invalid Ollama model name"
[[ "$model" != *:cloud ]] || die "cloud models do not contain weights that can run offline"
[[ "$bucket" =~ ^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$ ]] || die "invalid S3 bucket name"
[[ "$region" =~ ^[a-z]{2}(-gov)?-[a-z]+-[0-9]+$ ]] || die "invalid AWS region"

export AWS_DEFAULT_REGION=$region
export AWS_PAGER=""

stage_id=$(printf '%s' "$model" | sha256sum | awk '{print $1}')
prefix="staged/ollama/$stage_id"
work="/var/lib/offline-staging/ollama/$stage_id"
models="$work/models"
runtime="$work/runtime"

rm -rf "$work"
install -d -m 0750 -o ec2-user -g ec2-user "$models" "$runtime/bin" "$runtime/lib/ollama"

install_script="$work/install-ollama.sh"
curl -fsSL --retry 5 --retry-delay 2 https://ollama.com/install.sh -o "$install_script"
sh "$install_script"
systemctl stop ollama.service 2>/dev/null || true

ollama_bin=$(command -v ollama)
[ -x "$ollama_bin" ] || die "Ollama installer did not provide a binary"
cp "$ollama_bin" "$runtime/bin/ollama"

if [ -d /usr/lib/ollama ]; then
  cp -a /usr/lib/ollama/. "$runtime/lib/ollama/"
elif [ -d /usr/local/lib/ollama ]; then
  cp -a /usr/local/lib/ollama/. "$runtime/lib/ollama/"
else
  die "Ollama installer did not provide its runtime libraries"
fi

chown -R ec2-user:ec2-user "$work"

server_log="$work/ollama-serve.log"
# The root shell owns the staging log; sudo only changes the Ollama process user.
# shellcheck disable=SC2024
sudo -u ec2-user env \
  HOME="$work" \
  OLLAMA_HOST=127.0.0.1:11435 \
  OLLAMA_MODELS="$models" \
  LD_LIBRARY_PATH="$runtime/lib/ollama" \
  "$runtime/bin/ollama" serve >"$server_log" 2>&1 &
server_pid=$!

cleanup() {
  kill "$server_pid" 2>/dev/null || true
  wait "$server_pid" 2>/dev/null || true
}
trap cleanup EXIT

for attempt in $(seq 1 60); do
  if curl -fsS http://127.0.0.1:11435/api/tags >/dev/null; then
    break
  fi
  if ! kill -0 "$server_pid" 2>/dev/null; then
    cat "$server_log" >&2
    die "Ollama staging server exited"
  fi
  [ "$attempt" -lt 60 ] || die "Ollama staging server did not become ready"
  sleep 2
done

sudo -u ec2-user env \
  HOME="$work" \
  OLLAMA_HOST=127.0.0.1:11435 \
  OLLAMA_MODELS="$models" \
  LD_LIBRARY_PATH="$runtime/lib/ollama" \
  "$runtime/bin/ollama" pull "$model"

cleanup
trap - EXIT

ollama_version=$(LD_LIBRARY_PATH="$runtime/lib/ollama" "$runtime/bin/ollama" --version 2>&1 | tail -n 1)
cat > "$work/manifest.txt" <<EOF
model=$model
ollama_version=$ollama_version
staged_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
architecture=$(uname -m)
EOF

tar -cf "$work/runtime.tar" -C "$runtime" bin lib
aws s3 cp "$work/runtime.tar" "s3://$bucket/$prefix/runtime.tar" --only-show-errors
aws s3 cp "$work/manifest.txt" "s3://$bucket/$prefix/manifest.txt" --only-show-errors
aws s3 sync "$models/" "s3://$bucket/$prefix/models/" --only-show-errors

echo "Staged $model at s3://$bucket/$prefix/"
echo "S3_PREFIX=$prefix"
