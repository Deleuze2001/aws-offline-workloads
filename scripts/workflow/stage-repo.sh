#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=scripts/workflow/aws-common.sh
source "$script_dir/aws-common.sh"

[ "$#" -eq 2 ] || die "usage: stage-repo.sh SOURCE_DIRECTORY REPOSITORY"
source_directory=$1
repository=$2

[[ "$repository" =~ ^[A-Za-z0-9_.-]+$ ]] || die "repository must be a name from the workflow repository owner"
[ -d "$source_directory/.git" ] || die "$source_directory is not a Git checkout"
require_env AWS_ARTIFACT_BUCKET AWS_REGION SSH_PRIVATE_KEY

commit=$(git -C "$source_directory" rev-parse HEAD)
[[ "$commit" =~ ^[0-9a-fA-F]{40,64}$ ]] || die "unexpected Git commit ID"
key="staged/repos/$repository/$commit.tar.gz"
archive="${RUNNER_TEMP:-/tmp}/$repository-$commit.tar.gz"
remote_archive="/var/lib/offline-staging/$repository-$commit.tar.gz"

tar --exclude=.git -czf "$archive" -C "$source_directory" .

cleanup() {
  close_runner_ssh
  stop_ssh_agent
  rm -f "$archive"
}
trap cleanup EXIT

discover_resources
ensure_instances_running
open_runner_ssh
start_ssh_agent
wait_for_ssh

scp_to_stager "$archive" "$remote_archive"
printf -v upload_command 'aws s3 cp %q %q --only-show-errors && rm -f %q' \
  "$remote_archive" "s3://$AWS_ARTIFACT_BUCKET/$key" "$remote_archive"
ssh_stager "$upload_command"

printf -v install_command 'sudo /usr/local/sbin/offline-stage repo %q %q %q %q' \
  "$AWS_ARTIFACT_BUCKET" "$key" "$repository" "$commit"
ssh_offline "$install_command"

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "## Repository staged"
    echo
    echo "- Repository: \`${GITHUB_REPOSITORY_OWNER:-owner}/$repository\`"
    echo "- Commit: \`$commit\`"
    echo "- Offline path: \`/srv/repos/$repository/current\`"
    echo "- S3 object: \`s3://$AWS_ARTIFACT_BUCKET/$key\`"
  } >> "$GITHUB_STEP_SUMMARY"
fi
