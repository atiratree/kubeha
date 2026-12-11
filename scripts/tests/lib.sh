# Common functions of the kubeha tests, sourced by the test scripts.
# kubectl uses the cluster from the environment (KUBECONFIG or ~/.kube/config).
# shellcheck shell=bash

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$(dirname "$TESTS_DIR")"
REPO_DIR="$(dirname "$SCRIPTS_DIR")"
LIBVIRT_URI="${LIBVIRT_URI:-qemu:///system}"
SSH_KEY="${REPO_DIR}/auth/id_rsa"

failures=0
log() { echo "[$(date +%H:%M:%S)] $*"; }
fail() {
  log "FAIL: $*"
  failures=$((failures + 1))
}
virsh() { command virsh -c "$LIBVIRT_URI" "$@"; }

# runs a command on a host over ssh as root with the kubeha key
# -n: does not read stdin, so it can be used in while read loops
# usage: host_ssh <IP> <command>
host_ssh() {
  ssh -n -i "$SSH_KEY" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5 \
    "root@$1" "$2"
}

# prints the hosts of a group in the hosts file
# usage: inventory_hosts <group>
inventory_hosts() {
  ansible -i "${REPO_DIR}/hosts" "$1" --list-hosts 2>/dev/null | awk 'NR > 1 { print $1 }'
}

# prints the ansible_host (IP) of a host in the hosts file
# usage: inventory_host_ip <host>
inventory_host_ip() {
  ansible-inventory -i "${REPO_DIR}/hosts" --host "$1" 2>/dev/null | python3 -c 'import json, sys; print(json.load(sys.stdin).get("ansible_host", ""))'
}

# usage: wait_for <timeout seconds> <description> <command...>
wait_for() {
  local timeout="$1" description="$2"
  shift 2
  local start=$SECONDS
  until "$@" >/dev/null 2>&1; do
    if ((SECONDS - start > timeout)); then
      fail "timed out after ${timeout}s waiting for: ${description}"
      return 1
    fi
    sleep 5
  done
  log "${description} after $((SECONDS - start))s"
}

# prints the result of the test and exits with a non-zero code when there were failures
# usage: finish <test name> <log directory>
finish() {
  echo
  if [[ "$failures" -eq 0 ]]; then
    log "$1 OK (logs in $2)"
  else
    log "$1 failed: ${failures} failure(s) (logs in $2)"
    exit 1
  fi
}
