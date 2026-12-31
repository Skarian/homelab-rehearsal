#!/usr/bin/env bash
# Prove single product fixes in a lab that already runs. run.sh sources this file.
#   ... dashboards vmbackup saved lostjob acmekeys   with `faults` before dashboards
#   ... guest fill monitoring alerting dashboards vmbackup overlap saved
#   ... dashboards management slowboot
#   ... dashboards vmbackup saved toobig
fact() { printf '%s\t%s\n' "$(date -u +%T)" "$*" | tee -a "$work/checks.tsv"; }
active() { inside homelab status --json | jq -r '.data.active[]'; }

# Bash ignores a failed `! command`, so say it in full.
absent() { if active | grep -E "$1"; then echo "Unexpected alert $1" >&2; return 1; fi; }

# A new lab must not report the weekly jobs. A job file lost later must raise an alert.
lostjob() {
  local file=/var/lib/proxmox-backup/jobstates/verificationjob-homelab.json
  say 'Lose the record of the weekly verification and look for the alert'
  report
  absent '/backup/(verify|gc)$' || { fact 'A new lab reports the weekly jobs'; return 1; }
  fact 'A new lab with a finished backup reports neither weekly job'
  inbackup "mv $file /root/lost.json"
  report
  active
  active | grep -q '/backup/verify$' || { fact 'The lost record raised NO alert'; return 1; }
  absent '/backup/gc$'
  fact 'The lost record raised the verification alert and only that one'
  inbackup "mv /root/lost.json $file"
  report
  if active | grep -q '/backup/verify$'; then fact 'The alert stays open after the unused record returns'; else fact 'The alert closed when the record returned'; fi
  inbackup 'proxmox-backup-manager verify-job run homelab' | tail -3
  report
  absent '/backup/verify$'
  fact 'The alert closed after a successful verification'
}

# Spoil one registration and one order in the Deploy that turns on dashboards.
faults() {
  lab fault refuse /sign-me-up
  lab fault drop /authZ/
}
faulted() {
  say 'Look for the spoiled certificate requests and the second tries'
  grep FAULT "$work/lab.log"
  (( $(grep -c FAULT "$work/lab.log") == 2 ))
  # A dropped read can also be retried inside Proxmox. Show whichever try passed.
  onhost "qm guest exec 9101 --timeout 60 -- bash -c 'grep -hE acme /var/log/proxmox-datacenter-manager/tasks/{index,active,archive} 2>/dev/null; ls -l /etc/proxmox-datacenter-manager/acme/accounts'" | jq -r '."out-data", ."err-data" // empty'
  fact 'Dashboards passed although one registration was refused and one order lost its connection'
}

# Register accounts with the product's own code until Proxmox makes a key that the server
# refuses, about once in 128. Look at what is left behind before the second try.
acmekeys() {
  local result
  say 'Register certificate accounts until a real key is refused'
  [[ $(lab field 'Proxmox backup console' password) =~ ^[A-Za-z0-9]{32}$ ]] || { fact 'The lab has no console password'; return 1; }
  { printf "cat > /root/keys.py <<'PY'\n"; cat <<'PY'
import base64, json, os, sys, time, types
sys.path.insert(0, "/usr/local/sbin")
request = json.load(open("/root/keys.json"))
product = types.ModuleType("certificates")
exec(compile(base64.b64decode(request["source"]), "certificates.py", "exec"), product.__dict__)
dashboard = product.Dashboard("backup")
os.environ["HOMELAB_CLIENT"] = "127.0.0.1"
dashboard.admin(request["password"])
folder = "/etc/proxmox-backup/acme/accounts"
seen = []
def sleep(seconds):
    if seconds == 5:
        # Only a refused try waits five seconds.
        listed = [a["name"] for a in dashboard.api("config/acme/account")]
        seen.append(product.PROFILE)
        print("REFUSED", product.PROFILE, "listed", product.PROFILE in listed, "file", product.PROFILE in os.listdir(folder), flush=True)
    time.sleep(min(seconds, 0.5) if seconds == 2 else seconds)
product.time = types.SimpleNamespace(time=time.time, monotonic=time.monotonic, sleep=sleep)
end, count = time.monotonic() + 1500, 0
while time.monotonic() < end and len(seen) < 2:
    count += 1
    product.PROFILE = f"probe{count}"
    before = len(seen)
    product.account(dashboard.api, product.DIRECTORY, "probe@example.test", request["terms"])
    if len(seen) > before:
        state = dashboard.api("config/acme/account/" + product.PROFILE)["account"]["status"]
        print("RECOVERED", product.PROFILE, state, flush=True)
print("registered", count, "refused", len(seen))
PY
    printf 'PY\n'
    printf "cat > /root/keys.json <<'JSON'\n%s\nJSON\n" "$(jq -n --arg source "$(base64 -w0 platform/certificates.py)" --arg password "$(lab field 'Proxmox backup console' password)" \
      '{$source, $password, terms: "https://letsencrypt.org/documents/LE-SA-v1.6-August-18-2025.pdf"}')"
    printf 'python3 -B /root/keys.py; code=$?; rm /root/keys.json; exit $code\n'
  } > "$work/keys.sh"
  onhost "qm guest exec 9102 --timeout 1700 --pass-stdin 1 -- bash" < "$work/keys.sh" > "$work/keys.json" || return 1
  rm "$work/keys.sh"
  result=$(jq -r '."out-data", ."err-data" // empty' "$work/keys.json")
  printf '%s\n' "$result" | tail -30
  jq -e '.exitcode == 0' "$work/keys.json" >/dev/null
  grep -q RECOVERED <<<"$result" || { fact 'No key was refused in this many tries, so this proves nothing'; return 1; }
  if grep -E 'REFUSED.*True' <<<"$result"; then fact 'A refused registration left an account behind'; return 1; fi
  fact "$(grep -E '^registered' <<<"$result"). Nothing was left of a refused account and the second try passed"
}

# Random data makes the first backup last through the next Deploy.
fill() {
  say 'Write 4 GiB of random data in the experiments VM'
  onhost "qm guest exec 100 --timeout 900 -- dd if=/dev/urandom of=/var/tmp/fill bs=1M count=4096 conv=fsync" | jq -e '.exitcode == 0'
}
overlap() {
  local from=0 attached
  say 'Deploy while the first backup runs, and record what PBS lists'
  # /proc/locks shows the holder without taking the lock.
  onhost "cat > /root/watch.sh" <<'SH'
export PBS_PASSWORD_FILE=/etc/pve/priv/storage/homelab-pbs.pw
PBS_REPOSITORY="$(pvesh get /storage/homelab-pbs --output-format json | jq -r '.username + "@" + .server + ":" + ((.port // 8007) | tostring) + ":" + .datastore' 2>/dev/null || true)"
[[ $PBS_REPOSITORY == *homelab ]] || PBS_REPOSITORY="root@pam!$(hostname -s)@backup.$1:443:homelab"
export PBS_REPOSITORY
for _ in $(seq 1 400); do
  inode=$(stat -c %i /run/homelab-vm-backup.lock 2>/dev/null)
  held=free; grep -q ":$inode " /proc/locks && held=held
  printf '%s\t%s\t%s\n' "$(date -u +%T)" "$held" "$(timeout 20 proxmox-backup-client snapshot list --ns "$(hostname -s)" --output-format json 2>&1 | tr '\n' ' ')"
  sleep 4
done
SH
  onhost "systemd-run --unit=watch-backup sh -c 'bash /root/watch.sh $domain > /root/watch.tsv'"
  sleep 10; onhost "tail -1 /root/watch.tsv"
  # A background shell still stops at its first error.
  feature power '' '' &
  wait $! || from=$?
  onhost "systemctl stop watch-backup; cat /root/watch.tsv" > "$work/watch.log"
  echo 'Distinct lists while the lock was held, and after'
  cut -f2,3 "$work/watch.log" | uniq -c | cut -c1-900
  grep -hE ' run [0-9]+ .*(Register the fleet|completed)' "$work/lab.log" | tail -3
  attached=$(grep -hE ' run [0-9]+ success Register the fleet' "$work/lab.log" | tail -1 | cut -c12-19)
  awk -F'\t' -v t="$attached" '$1 <= t {line=$0} END {print "Last sample before registration ended at " t ": " line}' "$work/watch.log" | cut -c1-900
  if awk -F'\t' -v t="$attached" '$1 <= t {held=$2} END {exit held != "held"}' "$work/watch.log"; then fact "Deploy passed registration at $attached while the backup lock was held"; else
    fact 'The backup had already ended at registration, so this proves nothing'; return 1; fi
  return $from
}

# Boot the guest slowly, as a busy or weak host does, then ask for a reboot. The first
# request must get lost and a later one must work.
powerstep() { cat "$work/runs/$(last_run)"/*/*'request power once.txt'; }
slowboot() {
  local limit=0.3 asked result=0
  say "Reboot the VM soon after a start with $limit of one CPU"
  if [[ $(onhost qm status 100) != *stopped ]]; then approve vm stop experiments; fi
  onhost "qm set 100 --cpulimit $limit"
  approve vm start experiments
  approve vm reboot experiments || result=$?
  powerstep | tail -n 20
  asked=$(powerstep | grep -c 'Asking again' || :)
  onhost "qm status 100 --verbose | grep -E '^(status|uptime|pid)'"
  # Give the CPU back so that the guest can finish booting and show its journal.
  onhost "qm set 100 --delete cpulimit"
  answers 100 900
  powerlog 100 $((asked + 2))
  (( result == 0 )) || { fact "limit $limit: the reboot FAILED after $asked repeated requests"; return 1; }
  (( asked > 0 )) || { fact "limit $limit: the first request already worked, so this proves nothing"; return 1; }
  fact "limit $limit: the reboot passed after $asked repeated requests"
}
# A guest without an agent that ignores the power button.
deafvm() {
  local before after result=0
  say 'Reboot a VM that never reacts'
  onhost "qm guest exec 100 --timeout 60 -- sh -c 'mkdir -p /etc/systemd/logind.conf.d; printf \"[Login]\\nHandlePowerKey=ignore\\n\" > /etc/systemd/logind.conf.d/deaf.conf; cat /etc/systemd/logind.conf.d/deaf.conf; systemctl restart systemd-logind; systemd-run sh -c \"sleep 5; systemctl stop qemu-guest-agent\"'"
  sleep 15
  if onhost 'qm guest cmd 100 ping' 2>/dev/null; then echo 'The guest agent still answers' >&2; return 1; fi
  before=$(onhost cat /var/run/qemu-server/100.pid)
  approve vm reboot experiments || result=$?
  powerstep | tail -n 25
  after=$(onhost cat /var/run/qemu-server/100.pid)
  onhost "qm status 100 --verbose | grep -E '^(status|uptime|pid)'"
  onhost "journalctl --no-pager --since -15min | grep -E 'requesting reboot of VM 100'"
  (( result != 0 )) || { fact 'A VM that ignores requests was reported as rebooted'; return 1; }
  [[ $before == "$after" ]] || { fact "The VM has another process ($before, then $after)"; return 1; }
  powerstep | grep -F 'Power request failed' | grep -F 'The VM ignored 6 reboot requests and is still running.' || { fact 'The public message is not the expected one'; return 1; }
  fact "A VM that never reacts kept running as process $after and got the plain message"
}

# Ask for a restore that the host must refuse, and look at everything it leaves behind.
#   refusal ID 'public message'
refusal() {
  local id=$1 message=$2 number request public left
  homelab backup restore experiments --source $host --snapshot "$snapshot" --to $host --storage local-lvm --id "$id" --prepare --yes
  request=$(grep -oE '[a-f0-9]{32}$' "$(latest)")
  owner "backup approve $request" 'Approve and start this isolated restore now?' y
  number=$(last_run)
  follow "$number" failure
  # The lab also prints the private reason. The line for the public starts with the action.
  public=$(cat "$work/runs/$number"/*/*'recover a disconnected copy'*.txt | grep '^Recover VM failed')
  echo "Public message: $public"
  grep -qF "$message" <<<"$public"
  if grep -E 'Short by|vCPU\(s\)|bytes' <<<"$public"; then echo 'The public message shows the size of the shortage' >&2; return 1; fi
  homelab backup history
  awk -v run="$number" '$NF == run && / restore / && / refused / {found = 1} END {exit !found}' "$(latest)" || { fact "History does not show run $number as refused"; return 1; }
  # Expect no storage, credential or disk of this request, and no VM 402. Seeing
  # the normal storage and VM shows that the lists work.
  left=$(onhost "pvesm status; ls /etc/pve/priv/storage; qm list; lvs --noheadings -o lv_name pve")
  grep -q homelab-pbs <<<"$left"; grep -q vm-100- <<<"$left"
  left=$(grep -E 'recover-|^ *402 |vm-402-' <<<"$left" || :)
  [[ -z $left ]] || { printf 'Left behind\n%s\n' "$left"; fact 'A refused restore left something behind'; return 1; }
  fact "Restore to ID $id was refused: public message, history and cleanup are right"
}
toobig() {
  local snapshot request
  snapshot=$(inside homelab backup list --json | jq -r '.data.points[0].snapshot')
  say 'Fill the host with the CPU count of an empty VM, then ask for a restore'
  onhost 'qm create 900 --name full --memory 64 --cores "$(nproc)"'
  refusal 402 'Nothing was created. The destination host does not have enough free CPU, memory or storage for this VM.'
  say 'Ask for a restore to an ID that is in use'
  refusal 900 'Nothing was created. The destination host refused this backup or VM ID.'
  onhost 'qm config 900 | grep -x "name: full" && qm destroy 900'
  say 'Make room and ask again'
  homelab backup restore experiments --source $host --snapshot "$snapshot" --to $host --storage local-lvm --id 402 --prepare --yes
  request=$(grep -oE '[a-f0-9]{32}$' "$(latest)")
  owner "backup approve $request" 'Approve and start this isolated restore now?' y
  follow "$(last_run)"
  homelab vm inspect 402
  homelab backup history
  awk -v run="$(last_run)" '$NF == run && / isolated / {found = 1} END {exit !found}' "$(latest)"
  fact 'A new request passed after the host had room'
}

# Show why a retirement failed, and whether a plain rerun of its Deploy recovers.
retiring() {
  local failed result=0
  onhost 'cat > /root/confwatch.sh' <<'SH'
conf=/etc/pve/qemu-server/100.conf last= node=$(hostname -s)
while :; do
  now="$(sha1sum < $conf 2>/dev/null | cut -c1-40) $(cat /var/run/qemu-server/100.pid 2>/dev/null)"
  if [[ $now != "$last" ]]; then
    last=$now
    printf '\n==== %s file and process: %s\n' "$(date -u +%T.%N | cut -c1-12)" "$now"
    grep -v cipassword $conf
    echo "-- status $(qm status 100)"
    echo "-- digest $(pvesh get /nodes/$node/qemu/100/config --output-format json | grep -oE '"digest":"[a-f0-9]+"')"
    echo '-- pending'; qm pending 100 | grep -v cipassword
    echo "-- read until $(date -u +%T)"
  fi
  sleep 0.2
done
SH
  onhost 'systemd-run --unit=confwatch sh -c "bash /root/confwatch.sh > /root/confwatch.log 2>&1"; sleep 6'
  # Bash ignores a failed step inside a tested function, so ask for the result itself.
  retire || :
  [[ $(lab run "$run" | jq -r .conclusion) == success ]] || result=1
  onhost 'sleep 5; systemctl stop confwatch; cat /root/confwatch.log' | tee "$work/confwatch.log"
  if (( result == 0 )); then fact 'The retirement passed'; return; fi
  failed=$run
  fact "The retirement in run $failed FAILED"
  tail -n 80 "$work"/r2/homelab-recovery/diagnostics/"$failed"-*/nodes.log || :
  onhost 'qm status 100 --verbose | grep -E "^(status|qmpstatus|uptime|lock)"; pvesh get /nodes/$(hostname)/tasks --vmid 100 --source all --limit 5 --output-format json | grep -oE "UPID:[^\"]+" | while read -r id; do echo "== $id"; pvenode task log "$id" | tail -n 40; done' || :
  say 'Run the same Deploy again'
  inside curl -fsS -H 'Authorization: Bearer fixture-gh' -H 'Content-Type: application/json' -d '{"ref":"main","inputs":{}}' \
    https://api.github.com/repos/owner/homelab/actions/workflows/deploy.yml/dispatches
  if follow "$(last_run)"; then fact 'A plain rerun finished the retirement'; else
    fact 'A plain rerun FAILED too'
    tail -n 80 "$work"/r2/homelab-recovery/diagnostics/"$(last_run)"-*/nodes.log || :
  fi
  homelab vm list
  homelab backup history
  return 1
}

# Silence the guest agent for 30 seconds right before four requests of the next Deploy:
# cloud-init, the address, the host key and the key install. A wrapper around qm on the
# host does it.
silentagent() {
  local number status=0 found
  say 'Deploy while the guest agent of the management VM stops before four requests'
  onhost "cat > /root/qm.silent" <<'SH'
#!/bin/bash
if [[ "$1 $2 $3" == 'guest exec 9101' ]]; then
  for kind in cloud-init route ssh_host_ed25519_key.pub ssh_deletekeys; do
    if [[ "$*" == *$kind* && ! -e /run/silent/$kind ]]; then
      touch "/run/silent/$kind"
      /root/qm.real guest exec 9101 -- systemd-run --collect sh -c 'systemctl stop qemu-guest-agent; sleep 30; systemctl start qemu-guest-agent' < /dev/null > /dev/null
      sleep 3
      echo "$(date -u +%T) stopped the agent before $kind" >> /run/silent/log
    fi
  done
  /root/qm.real "$@"; code=$?
  (( code == 0 )) || echo "$(date -u +%T) exit $code from: ${*:1:7}" | head -n 1 >> /run/silent/log
  exit $code
fi
exec /root/qm.real "$@"
SH
  onhost 'mkdir -p /run/silent && cp -p /usr/sbin/qm /root/qm.real && chmod 755 /root/qm.silent && mount --bind /root/qm.silent /usr/sbin/qm && qm status 9101'
  inside curl -fsS -H 'Authorization: Bearer fixture-gh' -H 'Content-Type: application/json' -d '{"ref":"main","inputs":{}}' \
    https://api.github.com/repos/owner/homelab/actions/workflows/deploy.yml/dispatches
  number=$(last_run)
  follow "$number" || status=$?
  onhost 'umount /usr/sbin/qm; cat /run/silent/log'
  echo 'Lines of the Deploy about the agent'
  # The step log is public. The rest of the output can be in the private log only.
  found=$(grep -rhE 'guest agent on management' "$work/runs/$number" "$work"/r2/homelab-recovery/diagnostics/"$number"-* || :)
  printf '%s\n' "$found" | uniq -c
  tail -n 40 "$work"/r2/homelab-recovery/diagnostics/"$number"-*/nodes.log || :
  (( status == 0 )) || { fact 'The Deploy FAILED when the agent was silent for 30 seconds'; return 1; }
  [[ $(onhost 'grep -c "stopped the agent" /run/silent/log') == 4 && $(onhost 'grep -c exit /run/silent/log') -ge 4 ]] ||
    { fact 'The agent was not silent at all four requests, so this proves nothing'; return 1; }
  fact "The Deploy passed although the agent was silent at four requests. It logged $(grep -c 'Trying again' <<<"$found") retries"
}

# Drop port 22 to the host for 40 seconds while a Deploy configures the host reports.
dropssh() {
  local number address packets status=0 rule deadline
  say 'Deploy while SSH to the host is lost for 40 seconds'
  address=$(inside getent ahostsv4 $host.$domain | awk 'NR == 1 {print $1}')
  [[ $address == 100.64.* ]]
  rule=(OUTPUT -d "$address" -p tcp --dport 22)
  inside curl -fsS -H 'Authorization: Bearer fixture-gh' -H 'Content-Type: application/json' -d '{"ref":"main","inputs":{}}' \
    https://api.github.com/repos/owner/homelab/actions/workflows/deploy.yml/dispatches
  number=$(last_run)
  deadline=$((SECONDS+1500))
  until grep -rqs 'Configuring host reports' "$work/runs/$number"; do
    (( SECONDS < deadline )) || { echo 'Gave up waiting for the Deploy to configure host reports' >&2; return 1; }
    sleep 0.2
  done
  # The first rule counts new connections. The second drops the open ones too.
  sudo iptables -I "${rule[@]}" -j DROP
  sudo iptables -I "${rule[@]}" --syn -j DROP
  echo "$(date -u +%T) port 22 on $address dropped"
  sleep 40
  sudo iptables -nvxL OUTPUT | grep 'dpt:22'
  packets=$(sudo iptables -nvxL OUTPUT | awk '/dpt:22/ && /flags/ {print $1; exit}')
  sudo iptables -D "${rule[@]}" --syn -j DROP
  sudo iptables -D "${rule[@]}" -j DROP
  echo "$(date -u +%T) port 22 open again. $packets connection requests were dropped"
  follow "$number" || status=$?
  grep -rhE 'Configuring host reports|UNREACHABLE|timed out|unreachable=' "$work/runs/$number" | tail -n 12
  tail -n 12 "$work/tailscaled.log"
  (( status == 0 )) || { fact 'The Deploy FAILED after SSH was lost for 40 seconds'; return 1; }
  (( packets > 0 )) || { fact 'No new connection was tried during the loss, so this proves nothing'; return 1; }
  fact "The Deploy passed although SSH was lost for 40 seconds and $packets connection requests were dropped"
}

# Every alert that opened or closed so far, next to the stages that ran.
openings() {
  echo 'Alerts opened and closed (UTC)'
  inside homelab alerts list --json | jq -r '.data | (.history[] | [(.at / 1000 | strftime("%T")), (if .open then "opened" else "closed" end), .id] | @tsv), "active now: \(.active | join(" "))"'
}
# Report every 15 seconds, so that a short gap during a Deploy is seen too. The normal
# timer hits such a gap only by chance.
oftenreport() {
  onhost "systemd-run --unit=often-report sh -c 'while :; do systemctl start homelab-report.service; sleep 15; done'"
}
normalreport() { onhost 'systemctl stop often-report'; }

# A stopped backup VM must open its offline alert, but only after 15 minutes. The first bad
# report and the one that opens the alert can each be up to five minutes late.
stoppedvm() {
  local id=node01/backup/offline since opened deadline
  say 'Stop the backup VM until its offline alert opens'
  active | grep . && echo 'These alerts were already active' || echo 'No alert was active'
  if active | grep -qx "$id"; then fact 'The offline alert was open before the VM stopped'; return 1; fi
  onhost 'qm shutdown 9102 --timeout 180 && qm status 9102' || return 1
  since=$(date +%s) deadline=$((SECONDS + 1740))
  echo "$(date -u +%T) the backup VM is off"
  until active | grep -qx "$id"; do
    (( SECONDS < deadline )) || { openings; fact 'No offline alert opened within 29 minutes'; return 1; }
    sleep 20
  done
  opened=$(inside homelab alerts list --json | jq -r --arg id "$id" '[.data.history[] | select(.id == $id and .open)] | last.at / 1000 | floor')
  echo "$(date -u +%T) the alert is open"
  openings
  (( opened - since >= 900 )) || { fact "The offline alert opened only $((opened - since)) seconds after the VM stopped"; return 1; }
  fact "The offline alert opened $(((opened - since) / 60)) minutes after the backup VM stopped"
  onhost 'qm start 9102' || return 1
  deadline=$((SECONDS + 900))
  while active | grep -qx "$id"; do
    (( SECONDS < deadline )) || { openings; fact 'The offline alert stayed open 15 minutes after the VM started'; return 1; }
    sleep 20
  done
  openings
  fact 'The offline alert closed after the backup VM started again'
}

# A restore that starts right after a host reboot cannot reach the backup VM yet. Run it
# after `updates`, when health is good.
earlyrestore() {
  local snapshot request watcher deadline
  snapshot=$(inside homelab backup list --json | jq -r '.data.points[0].snapshot')
  homelab health
  reboot
  say 'Ask for a restore while the backup VM is still starting'
  while :; do
    onhost systemctl start homelab-report.service || :
    echo "$(date -u +%T) $(inside homelab health --json | jq -c '[.data.healthy, .data.hosts[0].status, .data.hosts[0].unready]')"
    sleep 5
  done > "$work/health.log" 2>&1 & watcher=$!
  refusal 402 'Nothing was created. The destination host could not reach the backup VM.'
  say 'Wait until homelab health is good, then ask again'
  deadline=$((SECONDS + 900))
  until inside homelab health > "$work/health.txt" 2>&1; do
    (( SECONDS < deadline )) || { kill $watcher; cat "$work/health.txt" "$work/health.log"; fact 'homelab health was still not good 15 minutes after the refusal'; return 1; }
    sleep 5
  done
  kill $watcher
  cat "$work/health.log"
  homelab health
  if grep -q '"starting",\[.*"backup"' "$work/health.log"; then fact 'homelab health called the host starting and named the backup VM'; else
    fact 'homelab health never said that the backup VM was starting'; return 1; fi
  homelab backup restore experiments --source $host --snapshot "$snapshot" --to $host --storage local-lvm --id 402 --prepare --yes
  request=$(grep -oE '[a-f0-9]{32}$' "$(latest)")
  owner "backup approve $request" 'Approve and start this isolated restore now?' y
  follow "$(last_run)"
  homelab vm inspect 402
  fact 'A second request passed once homelab health was good'
}

# The first scheduled backup after the host updates. The new Proxmox version adds fields to
# the VM's meta line during it. Run this after `updates`, with a first backup before them.
latebackup() {
  local old new points since
  say 'Run the scheduled backup right after the host updates'
  old=$(onhost 'grep ^meta: /etc/pve/qemu-server/100.conf')
  echo "Before $old"
  if [[ $old == *rtime=* ]]; then fact 'Proxmox had already changed the meta line, so this proves nothing'; return 1; fi
  points=$(inside homelab backup list --json | jq '.data.points | length')
  since=$(date +%s)
  # A oneshot service: systemctl waits for the whole backup and returns its result.
  if ! onhost 'timeout 1500 systemctl start homelab-vm-backup.service'; then
    onhost 'journalctl -u homelab-vm-backup --no-pager | tail -n 40'
    fact 'The scheduled backup after the updates FAILED'; return 1
  fi
  onhost 'journalctl -u homelab-vm-backup --no-pager | tail -n 15'
  new=$(onhost 'grep ^meta: /etc/pve/qemu-server/100.conf')
  echo "After $new"
  if [[ $new != *rtime=* ]]; then fact 'The backup did not change the meta line, so this proves nothing'; return 1; fi
  if (( $(inside homelab backup list --json | jq '.data.points | length') <= points )); then fact 'The backup is not in homelab backup list'; return 1; fi
  report
  openings
  if inside homelab alerts list --json | jq -e --argjson since "$since" '[.data.history[] | select(.open and .at / 1000 >= $since)] | length > 0' >/dev/null; then
    fact 'An alert opened after the backup'; return 1; fi
  absent /backup-
  homelab backup list
  homelab health
  fact 'The scheduled backup right after the updates passed, the meta line changed and no alert opened'
}

# Every VM must get the longer device timeout from the template it was cloned from.
devicetimeout() {
  local id=$1 image=$2 value
  value=$(onhost "qm guest exec $id -- systemctl show -p DefaultDeviceTimeoutUSec --value" | jq -r '."out-data"' | tr -d '\n')
  [[ $value == 15min ]] || { fact "VM $id from $image has the device timeout '$value', not 15min"; return 1; }
  fact "VM $id from $image has a device timeout of 15 minutes"
}
timeouts() {
  say 'Add an Ubuntu VM and read the device timeout in both workload images'
  devicetimeout 100 'template 9001 (Debian 12)'
  sed -n '/^resource/,/^}/p' "$work/config/terraform/hosts/$host.tf" | awk '/^resource/ {n++} n == 1' |
    sed 's/experiments/noble/g; s/9001/9002/' > "$work/noble.tf"
  { echo; cat "$work/noble.tf"; } >> "$work/config/terraform/hosts/$host.tf"
  commit 'Add an Ubuntu VM'
  follow "$run"
  homelab vm list
  answers 101 900
  onhost 'qm guest exec 101 --timeout 900 -- cloud-init status --wait --long' | jq -r '."out-data"' | head -3
  onhost 'qm guest exec 101 -- grep PRETTY_NAME /etc/os-release' | jq -r '."out-data"'
  devicetimeout 101 'template 9002 (Ubuntu 24.04)'
}
# Change the finished Debian 13 template: udev holds back a device on the next boot of its
# clones. The delay must stay below udev's own limit of 180 seconds for one event.
#   latedevices EFI-SECONDS AGENT-PORT-SECONDS [old]
latedevices() {
  onhost "bash -s -- $1 $2 ${3:-new}" <<'SH2'
set -euo pipefail
lv=/dev/pve/base-9003-disk-0 root=/mnt/template
lvchange -ay -K $lv; lvchange -prw $lv || :
loop=$(losetup -fP --show $lv); mkdir -p $root; mount "${loop}p1" $root
cat > $root/usr/local/sbin/late <<'EOF'
#!/bin/sh
# Hold back one device once per boot.
[ ! -e "/run/late-$1" ] || exit 0
: > "/run/late-$1"
sleep "$2"
EOF
chmod 755 $root/usr/local/sbin/late
{
  echo "ACTION==\"add\", SUBSYSTEM==\"block\", ENV{PARTN}==\"15\", PROGRAM=\"/usr/local/sbin/late efi $1\""
  if [ "$2" != 0 ]; then echo "ACTION==\"add\", SUBSYSTEM==\"virtio-ports\", PROGRAM=\"/usr/local/sbin/late agent-port $2\""; fi
} > $root/etc/udev/rules.d/00-late.rules
if [ "$3" = old ]; then rm $root/etc/systemd/system.conf.d/homelab.conf; fi
cat $root/etc/fstab $root/etc/udev/rules.d/00-late.rules; ls $root/etc/systemd/system.conf.d
umount $root; losetup -d "$loop"; sync; lvchange -pr $lv
SH2
}
# The guest agent logs every command it runs, so this search would find its own words.
bootlog() {
  onhost "qm guest exec 9102 --timeout 60 -- journalctl --no-pager -o short-monotonic -g 'emergency|boot-efi.mount|Timed out waiting|Reached target (basic|local-fs)|cloud-(config|final).service|Startup finished|Queued start job'" |
    jq -r '."out-data"' | grep -v 'guest-exec called' | cut -c1-200 | tee "$work/bootlog"
}
# Seconds from the start of the first boot's jobs until the EFI partition was mounted. A
# message from inside udev does not reach the journal, so use the journal's own times.
lateness() {
  tr -d '[]' < "$work/bootlog" | awk '/Queued start job for default target graphical/ && !from {from = $1}
    /Mounting boot-efi.mount/ && from {printf "%d", $1 - from; exit}'
}
lateboot() {
  local late
  say 'Hold back the EFI partition for 150 seconds on the first boot of the backup VM'
  devicetimeout 9101 'template 9003 (Debian 13)'
  latedevices 150 0
  vmbackup
  bootlog
  devicetimeout 9102 'template 9003 (Debian 13)'
  late=$(lateness)
  (( late > 90 )) || { fact "The EFI partition was mounted after ${late:-no} seconds, so this proves nothing"; return 1; }
  ! grep -qi 'emergency' "$work/bootlog" || { fact 'The first boot fell into emergency mode'; return 1; }
  fact "A backup VM that could mount its EFI partition only $late seconds into its first boot finished it, and Deploy passed"
}
# The old 90 second timeout, a late EFI partition and an even later guest agent port, as on
# the overloaded machine. The first boot stops halfway and cloud-init never finishes.
stuckboot() {
  local trust text="$host failed at the first boot of backup (VM 9102), which did not finish in 30 minutes. Reboot that VM in Proxmox, then deploy again"
  say 'Force a first boot that never finishes'
  latedevices 125 170 old
  owner 'feature enable vm-backup' 'Check 1Password and your hosts?' y 'Open this pull request on GitHub?' y
  trusted 9102 backup & trust=$!
  run=$(lab merge "$(lab get pulls | jq length)")
  if follow "$run" success 7200; then bootlog; fact 'Deploy passed, so the first boot was not stuck and this proves nothing'; return 1; fi
  wait $trust || :
  git -C "$work/config" pull -q
  bootlog
  onhost 'qm guest exec 9102 --timeout 60 -- cloud-init status --long' | jq -r '."out-data"' || :
  cat "$work/runs/$run"/*/*'Publish enrollment and deploy.txt' | grep -F "$host failed at" || :
  cat "$work/runs/$run"/*/*'Publish enrollment and deploy.txt' | grep -qF "$text" || { fact 'The public error does NOT name the first boot and the reboot'; return 1; }
  fact 'The public error names the backup VM, its first boot and the reboot'
  # The machine is no longer overloaded, so its devices come in time again.
  onhost 'qm guest exec 9102 -- rm /etc/udev/rules.d/00-late.rules' >/dev/null
  say 'Follow the advice: reboot the VM in Proxmox, then deploy again'
  onhost 'timeout 600 qm reboot 9102 --timeout 300; qm status 9102'
  inside curl -fsS -H 'Authorization: Bearer fixture-gh' -H 'Content-Type: application/json' -d '{"ref":"main","inputs":{}}' \
    https://api.github.com/repos/owner/homelab/actions/workflows/deploy.yml/dispatches
  run=$(last_run)
  if ! follow "$run" success 5400; then
    bootlog
    onhost 'qm guest exec 9102 --timeout 60 -- cloud-init status --long' | jq -r '."out-data"' || :
    tail -n 60 "$work"/r2/homelab-recovery/diagnostics/"$run"-*/deploy.log | cut -c1-400
    fact 'After the reboot, the next Deploy still FAILED'; return 1
  fi
  bootlog
  onhost 'qm guest exec 9102 --timeout 60 -- cloud-init status --long' | jq -r '."out-data"'
  fact 'After a reboot in Proxmox, cloud-init finished and the next Deploy passed'
  owner 'feature enable vm-backup' 'Check 1Password and your hosts?' y 'Make these changes now?' y
  page backup
}
