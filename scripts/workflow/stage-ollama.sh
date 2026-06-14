#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo_root=$(cd "$script_dir/../.." && pwd)
# shellcheck source=scripts/workflow/aws-common.sh
source "$script_dir/aws-common.sh"

[ "$#" -eq 1 ] || die "usage: stage-ollama.sh MODEL"
model=$1
[[ "$model" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*(:[A-Za-z0-9][A-Za-z0-9._-]*)?$ ]] || die "invalid Ollama model name"
[[ "$model" != *:cloud ]] || die "Ollama cloud models cannot be staged for offline use"
require_env AWS_ARTIFACT_BUCKET AWS_REGION SSH_PRIVATE_KEY

cleanup() {
  close_runner_ssh
  stop_ssh_agent
}
trap cleanup EXIT

discover_resources
ensure_instances_running
open_runner_ssh
start_ssh_agent
wait_for_ssh

printf -v remote_command 'sudo bash -s -- %q %q %q' "$model" "$AWS_ARTIFACT_BUCKET" "$AWS_REGION"
remote_output=$(ssh_stager "$remote_command" < "$repo_root/scripts/stager/stage-ollama.sh" 2>&1 | tee /dev/stderr)
s3_prefix=$(awk -F= '/^S3_PREFIX=/{print $2}' <<<"$remote_output" | tail -n 1)
[ -n "$s3_prefix" ] || die "stager did not return an S3 prefix"

printf -v install_command 'sudo /usr/local/sbin/offline-stage ollama %q %q' "$AWS_ARTIFACT_BUCKET" "$s3_prefix"
ssh_offline "$install_command"

echo "Offline Ollama inventory:"
ssh_stager "curl -fsS http://$OFFLINE_PRIVATE_IP:11434/api/tags"

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "## Ollama staged"
    echo
    echo "- Model: \`$model\`"
    echo "- S3 prefix: \`s3://$AWS_ARTIFACT_BUCKET/$s3_prefix/\`"
    echo "- Offline host: \`$OFFLINE_PRIVATE_IP:11434\`"
  } >> "$GITHUB_STEP_SUMMARY"
fi
