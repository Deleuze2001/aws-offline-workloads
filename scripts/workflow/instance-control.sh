#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=scripts/workflow/aws-common.sh
source "$script_dir/aws-common.sh"

[ "$#" -eq 1 ] || die "usage: instance-control.sh {status|start|stop|restart}"
action=$1
[[ "$action" =~ ^(status|start|stop|restart)$ ]] || die "invalid instance action: $action"

discover_resources
ids=("$STAGER_INSTANCE_ID" "$OFFLINE_INSTANCE_ID")

start_all() {
  local id
  local state
  local start_ids=()

  for id in "${ids[@]}"; do
    state=$(aws ec2 describe-instances --instance-ids "$id" --query 'Reservations[0].Instances[0].State.Name' --output text)
    case "$state" in
      running) ;;
      pending) wait_for_state running "$id" ;;
      stopping)
        wait_for_state stopped "$id"
        start_ids+=("$id")
        ;;
      stopped) start_ids+=("$id") ;;
      *) die "cannot start $id from state $state" ;;
    esac
  done

  if [ "${#start_ids[@]}" -gt 0 ]; then
    aws ec2 start-instances --instance-ids "${start_ids[@]}" >/dev/null
    wait_for_state running "${start_ids[@]}"
  fi
  aws ec2 wait instance-status-ok --instance-ids "${ids[@]}"
}

stop_all() {
  local id
  local state
  local stop_ids=()

  for id in "${ids[@]}"; do
    state=$(aws ec2 describe-instances --instance-ids "$id" --query 'Reservations[0].Instances[0].State.Name' --output text)
    case "$state" in
      stopped) ;;
      stopping) wait_for_state stopped "$id" ;;
      pending)
        wait_for_state running "$id"
        stop_ids+=("$id")
        ;;
      running) stop_ids+=("$id") ;;
      *) die "cannot stop $id from state $state" ;;
    esac
  done

  if [ "${#stop_ids[@]}" -gt 0 ]; then
    aws ec2 stop-instances --instance-ids "${stop_ids[@]}" >/dev/null
    wait_for_state stopped "${stop_ids[@]}"
  fi
}

restart_all() {
  local id
  local state
  local reboot_ids=()

  for id in "${ids[@]}"; do
    state=$(aws ec2 describe-instances --instance-ids "$id" --query 'Reservations[0].Instances[0].State.Name' --output text)
    case "$state" in
      running) reboot_ids+=("$id") ;;
      pending)
        wait_for_state running "$id"
        reboot_ids+=("$id")
        ;;
      stopping)
        wait_for_state stopped "$id"
        aws ec2 start-instances --instance-ids "$id" >/dev/null
        wait_for_state running "$id"
        ;;
      stopped)
        aws ec2 start-instances --instance-ids "$id" >/dev/null
        wait_for_state running "$id"
        ;;
      *) die "cannot restart $id from state $state" ;;
    esac
  done

  if [ "${#reboot_ids[@]}" -gt 0 ]; then
    aws ec2 reboot-instances --instance-ids "${reboot_ids[@]}"
    sleep 20
  fi
  aws ec2 wait instance-status-ok --instance-ids "${ids[@]}"
}

case "$action" in
  status) ;;
  start) start_all ;;
  stop) stop_all ;;
  restart) restart_all ;;
esac

# The backticks belong to the AWS CLI JMESPath expression.
# shellcheck disable=SC2016
instances_json=$(aws ec2 describe-instances \
  --instance-ids "${ids[@]}" \
  --query 'Reservations[].Instances[].{Role:Tags[?Key==`Role`]|[0].Value,InstanceId:InstanceId,State:State.Name,PrivateIp:PrivateIpAddress,PublicIp:PublicIpAddress}' \
  --output json)

checks_json=$(aws ec2 describe-instance-status \
  --include-all-instances \
  --instance-ids "${ids[@]}" \
  --query 'InstanceStatuses[].{InstanceId:InstanceId,SystemStatus:SystemStatus.Status,InstanceStatus:InstanceStatus.Status}' \
  --output json)

status_json=$(jq -n \
  --argjson instances "$instances_json" \
  --argjson checks "$checks_json" \
  '$instances | map(. as $instance | (first($checks[] | select(.InstanceId == $instance.InstanceId)) // {}) as $check | $instance + {SystemStatus: ($check.SystemStatus // "not-applicable"), InstanceStatus: ($check.InstanceStatus // "not-applicable")})')

echo "$status_json" | jq -r '.[] | "\(.Role): \(.InstanceId) state=\(.State) system=\(.SystemStatus) instance=\(.InstanceStatus) private=\(.PrivateIp) public=\(.PublicIp // "-")"'

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "## Instance status"
    echo
    echo '| Role | Instance | State | System check | Instance check | Private IP | Public IP |'
    echo '|---|---|---|---|---|---|---|'
    echo "$status_json" | jq -r '.[] | "| \(.Role) | `\(.InstanceId)` | \(.State) | \(.SystemStatus) | \(.InstanceStatus) | \(.PrivateIp) | \(.PublicIp // "-") |"'
  } >> "$GITHUB_STEP_SUMMARY"
fi
