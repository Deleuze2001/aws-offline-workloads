#!/usr/bin/env bash
set -euo pipefail

PROJECT_NAME=${PROJECT_NAME:-aws-offline-workloads}
SSH_USER=${SSH_USER:-ec2-user}

die() {
  echo "workflow: $*" >&2
  exit 1
}

require_env() {
  local name
  for name in "$@"; do
    [ -n "${!name:-}" ] || die "required environment variable $name is empty"
  done
}

discover_instance() {
  local role=$1
  local result
  local count

  result=$(aws ec2 describe-instances \
    --filters \
      "Name=tag:Project,Values=$PROJECT_NAME" \
      "Name=tag:Role,Values=$role" \
      "Name=instance-state-name,Values=pending,running,stopping,stopped" \
    --query 'Reservations[].Instances[]' \
    --output json)
  count=$(jq 'length' <<<"$result")
  [ "$count" -eq 1 ] || die "expected one $role instance for project $PROJECT_NAME, found $count"
  jq -c '.[0]' <<<"$result"
}

discover_resources() {
  local stager_json
  local offline_json
  local sg_ids

  stager_json=$(discover_instance stager)
  offline_json=$(discover_instance offline)

  STAGER_INSTANCE_ID=$(jq -r '.InstanceId' <<<"$stager_json")
  STAGER_STATE=$(jq -r '.State.Name' <<<"$stager_json")
  STAGER_PUBLIC_IP=$(jq -r '.PublicIpAddress // empty' <<<"$stager_json")
  OFFLINE_INSTANCE_ID=$(jq -r '.InstanceId' <<<"$offline_json")
  OFFLINE_STATE=$(jq -r '.State.Name' <<<"$offline_json")
  OFFLINE_PRIVATE_IP=$(jq -r '.PrivateIpAddress' <<<"$offline_json")

  sg_ids=$(aws ec2 describe-security-groups \
    --filters \
      "Name=tag:Project,Values=$PROJECT_NAME" \
      "Name=tag:Role,Values=github-runner-access" \
    --query 'SecurityGroups[].GroupId' \
    --output text)
  [ "$(wc -w <<<"$sg_ids")" -eq 1 ] || die "expected one GitHub runner security group"
  RUNNER_SECURITY_GROUP_ID=$sg_ids

  export STAGER_INSTANCE_ID STAGER_STATE STAGER_PUBLIC_IP
  export OFFLINE_INSTANCE_ID OFFLINE_STATE OFFLINE_PRIVATE_IP
  export RUNNER_SECURITY_GROUP_ID
}

wait_for_state() {
  local desired=$1
  shift
  [ "$#" -gt 0 ] || return 0
  aws ec2 wait "instance-$desired" --instance-ids "$@"
}

ensure_instances_running() {
  local id
  local state
  local start_ids=()

  for id in "$STAGER_INSTANCE_ID" "$OFFLINE_INSTANCE_ID"; do
    state=$(aws ec2 describe-instances \
      --instance-ids "$id" \
      --query 'Reservations[0].Instances[0].State.Name' \
      --output text)

    case "$state" in
      running) ;;
      pending) wait_for_state running "$id" ;;
      stopping)
        wait_for_state stopped "$id"
        start_ids+=("$id")
        ;;
      stopped) start_ids+=("$id") ;;
      *) die "cannot start instance $id from state $state" ;;
    esac
  done

  if [ "${#start_ids[@]}" -gt 0 ]; then
    aws ec2 start-instances --instance-ids "${start_ids[@]}" >/dev/null
    wait_for_state running "${start_ids[@]}"
  fi

  aws ec2 wait instance-status-ok --instance-ids "$STAGER_INSTANCE_ID" "$OFFLINE_INSTANCE_ID"
  discover_resources
  [ -n "$STAGER_PUBLIC_IP" ] || die "staging instance has no public IP"
}

open_runner_ssh() {
  local runner_ip
  local description
  local stale_rule
  local stale_rules

  runner_ip=$(curl -fsS --retry 5 https://checkip.amazonaws.com | tr -d '[:space:]')
  [[ "$runner_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "could not determine runner public IPv4 address"
  description="github-actions-${GITHUB_RUN_ID:-manual}-${GITHUB_RUN_ATTEMPT:-1}"

  stale_rules=$(aws ec2 describe-security-group-rules \
    --filters \
      "Name=group-id,Values=$RUNNER_SECURITY_GROUP_ID" \
      "Name=is-egress,Values=false" \
    --query 'SecurityGroupRules[].SecurityGroupRuleId' \
    --output text)
  for stale_rule in $stale_rules; do
    [ "$stale_rule" = "None" ] && continue
    aws ec2 revoke-security-group-ingress \
      --group-id "$RUNNER_SECURITY_GROUP_ID" \
      --security-group-rule-ids "$stale_rule" >/dev/null
  done

  RUNNER_SECURITY_GROUP_RULE_ID=$(aws ec2 authorize-security-group-ingress \
    --group-id "$RUNNER_SECURITY_GROUP_ID" \
    --ip-permissions "IpProtocol=tcp,FromPort=22,ToPort=22,IpRanges=[{CidrIp=$runner_ip/32,Description=$description}]" \
    --query 'SecurityGroupRules[0].SecurityGroupRuleId' \
    --output text)
  export RUNNER_SECURITY_GROUP_RULE_ID
  echo "Opened temporary SSH access for $runner_ip/32"
}

close_runner_ssh() {
  if [ -n "${RUNNER_SECURITY_GROUP_RULE_ID:-}" ]; then
    aws ec2 revoke-security-group-ingress \
      --group-id "$RUNNER_SECURITY_GROUP_ID" \
      --security-group-rule-ids "$RUNNER_SECURITY_GROUP_RULE_ID" >/dev/null || true
    echo "Revoked temporary SSH access"
    RUNNER_SECURITY_GROUP_RULE_ID=""
  fi
}

start_ssh_agent() {
  require_env SSH_PRIVATE_KEY
  eval "$(ssh-agent -s)" >/dev/null
  printf '%s\n' "$SSH_PRIVATE_KEY" | tr -d '\r' | ssh-add - >/dev/null

  KNOWN_HOSTS_FILE="${RUNNER_TEMP:-/tmp}/offline-workloads-known-hosts"
  : > "$KNOWN_HOSTS_FILE"
  SSH_OPTIONS=(
    -o BatchMode=yes
    -o ConnectTimeout=15
    -o ServerAliveInterval=30
    -o ServerAliveCountMax=10
    -o StrictHostKeyChecking=accept-new
    -o "UserKnownHostsFile=$KNOWN_HOSTS_FILE"
  )
}

stop_ssh_agent() {
  if [ -n "${SSH_AGENT_PID:-}" ]; then
    ssh-agent -k >/dev/null 2>&1 || true
  fi
}

ssh_stager() {
  # Arguments are intentionally assembled as the remote command by callers.
  # shellcheck disable=SC2029
  ssh "${SSH_OPTIONS[@]}" "$SSH_USER@$STAGER_PUBLIC_IP" "$@"
}

ssh_offline() {
  ssh "${SSH_OPTIONS[@]}" \
    -J "$SSH_USER@$STAGER_PUBLIC_IP" \
    "$SSH_USER@$OFFLINE_PRIVATE_IP" "$@"
}

scp_to_stager() {
  scp "${SSH_OPTIONS[@]}" "$1" "$SSH_USER@$STAGER_PUBLIC_IP:$2"
}

wait_for_ssh() {
  local attempt
  for ((attempt = 1; attempt <= 30; attempt++)); do
    if ssh_stager true >/dev/null 2>&1 && ssh_offline true >/dev/null 2>&1; then
      ssh_stager "sudo cloud-init status --wait" >/dev/null
      ssh_offline "sudo cloud-init status --wait" >/dev/null
      return 0
    fi
    sleep 5
  done
  die "SSH did not become ready on the staging host"
}
