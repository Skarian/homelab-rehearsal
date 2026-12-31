#!/usr/bin/env bash
# Cut the network of the Proxmox host, restore it and record what happened.
# run.sh sources this file. Run these after the normal stages:
#   tests/full/run.sh netidle netblip netdeploy
#   NET_INSTALL=installer tests/full/run.sh prepare activate boot   lose it while the installer writes the disk
#   NET_INSTALL=firstboot tests/full/run.sh prepare activate boot   lose it during the first boot
# These stages observe. network.tsv holds what they saw, good or bad.

qmp() {
  python3 - "$work/vm/qmp" "$@" <<'PY'
import json, socket, sys
path, *commands = sys.argv[1:]
with socket.socket(socket.AF_UNIX) as qmp:
    qmp.settimeout(30)
    qmp.connect(path)
    stream = qmp.makefile("rw")
    stream.readline()
    for command in [{"execute": "qmp_capabilities"}, *map(json.loads, commands)]:
        print(json.dumps(command), file=stream, flush=True)
        while "return" not in (reply := json.loads(stream.readline())):
            if "error" in reply:
                sys.exit(str(reply))
PY
}
# Like pulling the cable of the host. The host sees the link go down.
cable() {
  qmp "{\"execute\": \"set_link\", \"arguments\": {\"name\": \"net\", \"up\": $1}}"
  note "network of the host $([[ $1 == true ]] && echo restored || echo cut)"
}
note() { printf '%s\t%s\n' "$(date -u +%T)" "$*" | tee -a "$work/network.tsv"; }
screen() { qmp "{\"execute\": \"screendump\", \"arguments\": {\"filename\": \"$work/vm/$1.png\", \"format\": \"png\"}}" || :; }
reachable() { onhost -o ConnectTimeout=5 true 2>/dev/null; }
back() {
  local from=$SECONDS
  await 900 'SSH to the host after the network returned' reachable
  note "SSH to the host works again after $((SECONDS - from)) seconds"
}
# Run a command that may fail and keep its exit status and last line.
observe() {
  local status=0
  homelab "$@" || status=$?
  note "homelab $* exited $status. $(show "$(latest)" 1)"
}
guests() { onhost "qm list; cat /proc/sys/kernel/random/boot_id; uptime -p"; }
beat() { onhost "qm guest exec 100 -- systemd-run --unit=beat sh -c 'while :; do date +%s >> /var/tmp/beat; sleep 5; done'" >/dev/null; }
beats() {
  onhost "qm guest exec 100 -- awk 'NR > 1 && \$1 - p > m {m = \$1 - p} {p = \$1} END {print NR, m}' /var/tmp/beat" |
    jq -r '."out-data"' | { read -r count gap; note "The experiments VM wrote $count heartbeats, longest gap $gap seconds"; }
}

netidle() {
  local before after
  say 'Lose the network for 18 minutes with every VM idle'
  before=$(guests); beat
  cable false
  sleep 60
  for command in 'vm list' "host inspect $host" status; do observe $command; done
  # The Worker calls a host offline after 15 minutes without a report.
  sleep 1000
  lab cron
  for command in status health 'alerts list' 'backup list'; do observe $command; done
  cable true
  back
  after=$(guests)
  printf 'Before\n%s\nAfter\n%s\n' "$before" "$after"
  if [[ $(grep -E '^[0-9a-f-]{36}$' <<<"$before") == $(grep -E '^[0-9a-f-]{36}$' <<<"$after") ]]; then note 'The host kept running'; else note 'The host REBOOTED'; fi
  beats
  local from=$SECONDS
  until lab cron >/dev/null; present; do
    (( SECONDS - from < 1200 )) || { note 'Offline alerts are still open 20 minutes after the network returned'; return 1; }
    sleep 15
  done
  note "Offline alerts cleared by themselves after $((SECONDS - from)) seconds"
  observe health
}

publish_log() { cat "$work/runs/$run"/*/*'Publish enrollment and deploy.txt' 2>/dev/null; }
creating() { publish_log | grep "[.]$1: Still creating" >/dev/null; }
creating_or_over() { creating "$1" || [[ $(lab run "$run" | jq -r .status) == completed ]]; }
# Create a VM and cut the network while Terraform waits for it.
lose_deploy() {
  local name=$1 seconds=$2 from locks state
  sed -n '/^resource/,/^}/p' "$work/config/terraform/hosts/$host.tf" | awk '/^resource/ {n++} n == 1' |
    sed "s/experiments/$name/g; s/dedicated = 1024/dedicated = 512/" > "$work/$name.tf"
  { echo; cat "$work/$name.tf"; } >> "$work/config/terraform/hosts/$host.tf"
  commit "Add $name"
  await 900 "Terraform to start creating $name" creating_or_over "$name"
  creating "$name" || { echo "Deploy $run ended before it created $name"; publish_log | tail -30; return 1; }
  cable false
  from=$SECONDS
  while state=$(lab run "$run" | jq -r .status) && [[ $state != completed ]] && (( SECONDS - from < seconds )); do sleep 5; done
  note "The Deploy was $state $((SECONDS - from)) seconds after the cut"
  cable true
  back
  follow "$run" success 3600 && note "Deploy $run passed" || note "Deploy $run FAILED"
  publish_log | grep -v 'Still creating' | tail -40
  observe logs --run "$run" --allow-providers
  guests
  leftovers "$name"
  if [[ $(lab run "$run" | jq -r .conclusion) != success ]]; then again "$name"; fi
}
leftovers() {
  local locks
  locks=$(find "$work/r2/homelab-state" -name '*.tflock')
  if [[ -n $locks ]]; then note "Terraform state lock LEFT BEHIND: $(xargs cat <<<"$locks")"; else note 'No Terraform state lock left behind'; fi
  note "VMs named $1 on the host: $(onhost "qm list" | awk -v n="$1" '$2 == n {print $1, $3}' | paste -sd,)"
  note "Terraform state holds $(jq -r --arg n "$1" '[.resources[] | select(.name == $n) | .instances[].attributes.vm_id] | join(" ")' "$work/r2/homelab-state/production/$host/terraform.tfstate" || :) for $1"
}
again() {
  say 'Run Deploy again without a change'
  inside curl -fsS -H 'Authorization: Bearer fixture-gh' -H 'Content-Type: application/json' -d '{"ref":"main","inputs":{}}' \
    https://api.github.com/repos/owner/homelab/actions/workflows/deploy.yml/dispatches
  run=$(last_run)
  if follow "$run" success 5400; then note "A plain new Deploy $run recovered it"; else
    note "A plain new Deploy $run did NOT recover it"
    publish_log | grep -v 'Still creating' | tail -60
    observe logs --run "$run" --allow-providers
  fi
  leftovers "$1"
}
netblip() { say 'Lose the network for one minute during a Deploy that creates a VM'; lose_deploy netblip 60; }
netdeploy() { say 'Lose the network during a Deploy that creates a VM until the Deploy ends'; lose_deploy netlong 2700; }

# Cut the network at an exact point of a VM creation, read from the config on the host:
#   clone   Proxmox still copies the template and holds the clone lock
#   copied  the copy is complete, but Terraform has not seen that yet, so its state lacks the VM
#   setup   Terraform has recorded the new VM and changes it before its first start
# The host closes its API port itself at that moment, because the cable follows a second later.
cut_create() {
  local name=$1 phase=$2 id=101 waiter state from=$SECONDS want
  onhost "test ! -e /etc/pve/qemu-server/$id.conf" || { echo "VM $id already exists" >&2; return 1; }
  case $phase in
    clone) want='[[ $c == *"lock: clone"* ]]' ;;
    copied) want='[[ -n $c && $c != *"lock:"* ]]' ;;
    setup) want='[[ $c != *"lock:"* && $c == *"memory: 512"* ]]' ;;
  esac
  onhost "for ((i = 0; i < 9000; i++)); do c=\$(cat /etc/pve/qemu-server/$id.conf 2>/dev/null); if $want; then iptables -I INPUT -p tcp --dport 8006 -j DROP; exit 0; fi; sleep 0.1; done; exit 1" < /dev/null & waiter=$!
  sed -n '/^resource/,/^}/p' "$work/config/terraform/hosts/$host.tf" | awk '/^resource/ {n++} n == 1' |
    sed "s/experiments/$name/g; s/dedicated = 1024/dedicated = 512/" > "$work/$name.tf"
  { echo; cat "$work/$name.tf"; } >> "$work/config/terraform/hosts/$host.tf"
  commit "Add $name"
  wait $waiter || { note "VM $id never reached the $phase phase within 15 minutes"; publish_log | tail -30; return 1; }
  cable false
  from=$SECONDS
  while state=$(lab run "$run" | jq -r .status) && [[ $state != completed ]] && (( SECONDS - from < 2700 )); do sleep 5; done
  note "The Deploy was $state $((SECONDS - from)) seconds after the cut in the $phase phase"
  cable true
  back
  onhost 'iptables -D INPUT -p tcp --dport 8006 -j DROP'
  if follow "$run"; then note "Deploy $run passed in spite of the cut, so this proves nothing"; return 1; fi
  note "Deploy $run failed, as expected"
  publish_log | grep -v 'Still creating' | tail -12
  private "$run"
  machine $id
  leftovers "$name"
}
private() { grep -hE -A6 '^Error|Error:|taint|Nothing was deleted|did not finish creating|unfinished' "$work"/r2/homelab-recovery/diagnostics/"$1"-*/deploy.log | tail -n 40 || :; }
machine() {
  echo "What Proxmox holds for VM $1"
  onhost "qm config $1 | grep -v cipassword; qm status $1; pvesh get /nodes/\$(hostname)/tasks --vmid $1 --source all --output-format json-pretty; echo 'Clone tasks belong to the template'; pvesh get /nodes/\$(hostname)/tasks --source all --limit 25 --output-format json | grep -oE 'UPID:[^\"]+'" || :
}
settled() { [[ $(onhost "qm list" | awk -v n="$1" '$2 == n {print $1, $3}') == "$2" && $(jq -r --arg n "$1" '[.resources[] | select(.name == $n) | .instances[].attributes.vm_id] | join(" ")' "$work/r2/homelab-state/production/$host/terraform.tfstate") == "${2% *}" ]]; }
netsetup() {
  say 'Lose the network while a new VM is set up, then run one plain Deploy'
  cut_create netsetup setup
  again netsetup
  publish_log | grep -E 'never finished or started|partly created' || :
  machine 101
  settled netsetup '101 running' || { fact 'One plain Deploy did NOT leave one running VM 101 that matches the state'; return 1; }
  fact 'One plain Deploy recovered a VM that was cut off during its setup'
}
nethand() {
  say 'Lose the network while a new VM is set up, start that VM by hand, then run Deploy'
  cut_create nethand setup
  onhost 'qm start 101; sleep 5; qm status 101'
  again nethand
  private "$run"
  machine 101
  [[ $(lab run "$run" | jq -r .conclusion) == failure ]] || { fact 'Deploy went on although the VM had been started'; return 1; }
  [[ $(onhost 'qm list' | awk '$2 == "nethand" {print $1, $3}') == '101 running' ]] || { fact 'The VM that was started by hand was NOT kept'; return 1; }
  private "$run" | grep -q 'It is running' || { fact 'The VM was kept, but Deploy stopped for another reason'; return 1; }
  fact 'Deploy stopped and kept a VM that was started by hand'
}
# These two only observe.
netcopied() {
  say 'Lose the network when the copy is complete but not yet in the Terraform state'
  cut_create netcopied copied
  again netcopied
  private "$run"
  machine 101
  onhost 'qm list'
  fact "After a cut before Terraform recorded the VM, the plain Deploy ended as $(lab run "$run" | jq -r .conclusion)"
}
netclone() {
  say 'Lose the network while Proxmox still clones the template'
  cut_create netclone clone
  again netclone
  private "$run"
  machine 101
  onhost 'qm list'
  fact "After a cut during the clone, the plain Deploy ended as $(lab run "$run" | jq -r .conclusion)"
}

# joined calls this with the enrollment status of the host.
disturb() {
  local phase
  [[ -n ${NET_INSTALL:-} && ! -e $work/vm/disturbed ]] || return 0
  phase=$(jq -r '.state + " " + (.phase // "")' <<<"$1")
  case "$NET_INSTALL $phase" in
    'installer answered installer') ;;
    'firstboot '*' register' | 'firstboot '*' download' | 'firstboot '*' install') ;;
    *) return 0 ;;
  esac
  : > "$work/vm/disturbed"
  note "Host is at: $1"
  screen before
  cable false
  for part in 1 2 3 4 5; do sleep 60; screen "cut-$part"; done
  note "Status during the cut: $(status)"
  observe enrollment status --allow-providers --allow-vaults
  cable true
}
