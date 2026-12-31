#!/usr/bin/env bash
# One continuous lab on a Linux machine with KVM and Docker: the packaged CLI,
# the enrollment Worker, the USB installer, Proxmox and the deployment
# workflows. Only outside providers are local stand-ins (lab.mjs, Headscale for
# the Tailscale control server and Pebble for Let's Encrypt).
#   tests/full/run.sh            start over and run every stage
#   tests/full/run.sh STAGE...   continue the saved lab with these stages
#   tests/full/run.sh logs DIR   copy the logs without credentials
#   tests/full/run.sh stop       stop everything and remove host network changes
# With 16 GB of memory and 90 GB of disk, FULL_PLATFORM=1 also places the real
# management and backup VMs through the CLI. With 6 GB, a PBS container and
# tests/full/platform.py take their place.
# Commit first. The workflows run the committed revision, like GitHub.
set -Eeuo pipefail
cd "$(dirname "$0")/../.."
engine=$PWD
export FULL_WORK=${FULL_WORK:-$HOME/work/full/lab}
work=$FULL_WORK cache=$FULL_WORK-cache
: "${FULL_TERRAFORM:=$(command -v terraform)}"
export FULL_TERRAFORM
domain=example.test host=node01 lan=10.99.0
export FULL_PLATFORM=${FULL_PLATFORM:+1}
NET_INSTALL=${NET_INSTALL:-}
export FULL_NAMES='api.github.com api.cloudflare.com api.tailscale.com tailscale.com controlplane.tailscale.com acme-v02.api.letsencrypt.org www.googleapis.com oauth2.googleapis.com'
trap 'echo "FAILED line $LINENO: $BASH_COMMAND" >&2' ERR

say() { printf '\n== %s %s\n' "$(date -u +%T)" "$*"; usage; }
# The machine's memory with swap, and the disk that holds the lab, in MiB.
measure() { echo "$(free -m | awk '/^Mem/ {m=$3} /^Swap/ {print m, $3}') $(df -m --output=used,avail "$work" | tail -1)"; }
load() {
  # The second pass of top measures the last five seconds.
  local busy='cat /proc/loadavg; top -bcn2 -d5 -w200 | awk "/^top/ {n++} n == 2" | sed -n "3p;7,15p"'
  printf '\n== %s\n' "$(date -u +%T)"; bash -c "$busy"
  timeout 60 bash -c 'onhost -n "$0"' "$busy" || :
}
usage() {
  [[ -s $work/usage ]] || return 0
  measure | awk '{printf "   memory %d MiB, swap %d MiB, disk %d MiB used and %d MiB free.", $1, $2, $3, $4}'
  sort -n "$work/usage" | awk '{if ($1 > m) m = $1; if ($2 > s) s = $2; if ($3 > d) d = $3; if (!f || $4 < f) f = $4}
    END {printf " Peak memory %d, swap %d, disk %d, least free %d\n", m, s, d, f}'
}
daemon() {
  local name=$1; shift
  setsid "$@" > "$work/$name.log" 2>&1 < /dev/null &
  echo $! > "$work/$name.pid"
}
lab() { FULL_SOCKET=$work/tools.sock "$work/bin/provider" "$@"; }
# The private hosts file, resolver and CA bundle exist only in this mount namespace.
inside() {
  sudo nsenter -t "$(cat "$work/ns.pid")" -m setpriv --reuid "$(id -u)" --regid "$(id -g)" --init-groups \
    env -i -C "$work/owner" HOME="$work/owner" PATH="$work/owner/bin:$work/global/bin:/usr/local/bin:/usr/bin:/bin" \
    TERM=xterm LANG=C.UTF-8 NO_COLOR=1 SSH_AUTH_SOCK="$work/agent.sock" NODE_EXTRA_CA_CERTS="$work/trust.pem" "$@"
}
# Repeat a command until it succeeds: await SECONDS 'what it waits for' command ...
await() {
  local end=$((SECONDS+$1)) what=$2; shift 2
  until "$@"; do
    (( SECONDS < end )) || { echo "Gave up waiting for $what" >&2; return 1; }
    sleep 2
  done
}
# Keep whole terminal sessions in cli/. Show the end of each.
show() { LC_ALL=C.UTF-8 sed -E 's/\x1b\[[0-9;?]*[a-zA-Z]//g; s/\r+$//; s/.*\r//; /[◒◐◓◑] /d' "$1" | grep -v '^$' | tail -n "${2:-15}"; }
homelab() {
  local log status=0
  log=$work/cli/$(date -u +%H%M%S)-$(tr -c 'a-z0-9\n' - <<<"$1${2:+-$2}").txt
  printf '$ homelab %s\n' "$*" > "$log"
  inside timeout 900 homelab "$@" >> "$log" 2>&1 || status=$?
  [[ $status != 124 ]] || echo "Gave up after 15 minutes: homelab $*" >&2
  show "$log" 40
  printf '%s\t%s\n' "$status" "$*" >> "$work/results.tsv"
  return "$status"
}
expect() { local want=$1 status=0; shift; homelab "$@" || status=$?; [[ $status == "$want" ]] || { echo "Exit $status, expected $want" >&2; return 1; }; }
# Answer prompts like the owner would: owner 'command' 'Prompt' answer ...
owner() {
  local log status=0
  log=$work/cli/$(date -u +%H%M%S)-$(tr -c 'a-z0-9\n' - <<<"$1" | cut -c1-40).txt
  printf '$ homelab %s\n' "$1" > "$log"
  inside node "$engine/tests/full/owner.mjs" "$@" >> "$log" 2>&1 || status=$?
  show "$log"
  printf '%s\t%s\n' "$status" "$1" >> "$work/results.tsv"
  return "$status"
}
reads=('Check GitHub, Cloudflare and Tailscale?' y 'Check 1Password vaults and credentials?' y)
follow() {
  local id=$1 state want=${2:-success} deadline=$((SECONDS+${3:-2700}))
  while state=$(lab run "$id" | jq -r '.status + " " + (.conclusion // "")') && [[ $state != completed* ]]; do
    (( SECONDS < deadline )) || { echo "Gave up waiting for run $id, which is $state" >&2; lab run "$id" | jq -c '.jobs[] | [.name, .status, .conclusion]'; return 1; }
    sleep 5
  done
  echo "Run $id $state"
  [[ $state == "completed $want" ]] || { lab run "$id" | jq -r '.jobs[] | .name, (.steps[] | select(.conclusion == "failure") | "  failed: " + .name)'; return 1; }
}
commit() {
  # Merge a reviewed change to the lab's configuration repository.
  local before
  before=$(git -C "$work/config" rev-parse HEAD)
  git -C "$work/config" add -A
  git -C "$work/config" commit -qm "$1"
  git -C "$work/config" push -q origin main
  run=$(lab push "$before")
  echo "Run $run started for: $1"
}

network() {
  if [[ ! -d /sys/class/net/lab0 ]]; then
    sudo ip link add lab0 type bridge
    sudo ip address add $lan.1/24 dev lab0
    sudo ip link set lab0 up
    sudo ip tuntap add lab-tap mode tap user "$(id -un)"
    sudo ip link set lab-tap master lab0 up
    sudo sysctl -qw net.ipv4.ip_forward=1
    sudo iptables -t nat -A POSTROUTING -s $lan.0/24 ! -d $lan.0/24 -j MASQUERADE
    # Docker can drop all other forwarded traffic.
    sudo iptables -I FORWARD -i lab0 -j ACCEPT
    sudo iptables -I FORWARD -o lab0 -j ACCEPT
  fi
  [[ $(ip address show dev lab0) == *" $lan.2/"* ]] || sudo ip address add $lan.2/24 dev lab0
  [[ -f $work/names ]] || : > "$work/names"
  if ! sudo pkill -0 -F "$work/dnsmasq.pid" 2>/dev/null; then
    sudo dnsmasq --user=root --pid-file="$work/dnsmasq.pid" --interface=lab0 --bind-interfaces --except-interface=lo --no-hosts --filter-AAAA \
      --addn-hosts="$work/names" --no-resolv --server="$(awk '/^nameserver/ {print $2; exit}' /etc/resolv.conf)" \
      --address=/r2.cloudflarestorage.com/$lan.1 --address=/log.tailscale.com/ --local=/$domain/ --dhcp-leasefile="$work/leases" \
      --dhcp-range=$lan.50,$lan.99,12h --dhcp-host=52:54:00:99:00:01,$lan.50 --dhcp-option=option:dns-server,$lan.1
  fi
}
serve() {
  local log=$work/server.log
  if [[ -f $work/ns.pid ]] && sudo kill -0 "$(cat "$work/ns.pid")" 2>/dev/null; then sudo kill "$(cat "$work/ns.pid")"; sleep 2; fi
  rm -f "$work/tools.sock"
  [[ -S $work/agent.sock ]] && SSH_AUTH_SOCK=$work/agent.sock ssh-add -l >/dev/null 2>&1 || {
    rm -f "$work/agent.sock"; ssh-agent -a "$work/agent.sock" >/dev/null; SSH_AUTH_SOCK=$work/agent.sock ssh-add -q "$work/runner-key"; }
  # shellcheck disable=SC2024 # This user owns the log.
  sudo env W="$work" ME="$(id -u)" MY="$(id -g)" NODE="$(command -v node)" SERVER="$engine/tests/full/lab.mjs" HOME="$HOME" \
    FULL_WORK="$work" FULL_TERRAFORM="$FULL_TERRAFORM" FULL_TRACE="${FULL_TRACE:-}" FULL_PLATFORM="$FULL_PLATFORM" FULL_NAMES="$FULL_NAMES" PATH="$PATH" TMPDIR="$work/tmp" \
    setsid unshare -m --propagation private bash -c '
      mount --bind "$W/hosts" /etc/hosts
      mount --bind "$W/resolv.conf" /etc/resolv.conf
      mount --bind "$W/bundle.pem" /etc/ssl/certs/ca-certificates.crt
      # OpenSSH ignores HOME. Give the owner a separate ~/.ssh.
      mkdir -p "$HOME/.ssh" && mount --bind "$W/owner/.ssh" "$HOME/.ssh"
      echo $$ > "$W/ns.pid"
      exec setpriv --reuid "$ME" --regid "$MY" --init-groups --inh-caps=+net_bind_service --ambient-caps=+net_bind_service "$NODE" "$SERVER"' \
    >> "$log" 2>&1 < /dev/null &
  local deadline=$((SECONDS+60))
  until lab get worker >/dev/null 2>&1; do sleep 1; (( SECONDS < deadline )) && sudo kill -0 "$(cat "$work/ns.pid" 2>/dev/null)" 2>/dev/null || { tail "$log"; return 1; }; done
  # Never let a rehearsal reach a real provider.
  for name in $FULL_NAMES x.r2.cloudflarestorage.com; do
    [[ $(inside getent ahostsv4 $name | awk 'NR == 1 {print $1}') == "$lan.1" ]] || { echo "$name is not local" >&2; return 1; }
  done
}
fetch() {
  local file=$cache/$1
  [[ -f $file ]] || curl -fsSL --retry 3 -o "$file" "$3"
  echo "$2  $file" | sha256sum -c --quiet
}
services() {
  say 'Start the certificate authority and the tailnet control server'
  mkdir -p "$cache/bin"
  fetch bin/headscale b40becb5d94675a05fa7ec11a5ccd0c5c92ecaf03aee80afd3b0c05ef1cfe746 \
    https://github.com/juanfont/headscale/releases/download/v0.29.9/headscale_0.29.9_linux_amd64
  fetch pebble.tgz 7e33cf3e426b67e9e647c44e8cc91683caa8ab331f7a99e5e27fcee291c4c7e2 \
    https://github.com/letsencrypt/pebble/releases/download/v2.10.3/pebble-linux-amd64.tar.gz
  fetch challtestsrv.tgz 00b2c5ef525cd8ad56cda898a7cac6169a10b0fd3f2a7456fe0cec92e7b36cb6 \
    https://github.com/letsencrypt/pebble/releases/download/v2.10.3/pebble-challtestsrv-linux-amd64.tar.gz
  fetch tailscale.tgz c5913f5e0ffe507759df6bdc318c6668b808dd798dd48ccdb085403c3b702eb7 \
    https://pkgs.tailscale.com/stable/tailscale_1.106.6_amd64.tgz
  chmod +x "$cache/bin/headscale"
  local archive member
  while read -r archive member; do
    tar -xzOf "$cache/$archive.tgz" "$member" > "$cache/bin/${member##*/}"
    chmod +x "$cache/bin/${member##*/}"
  done <<'LIST'
pebble pebble-linux-amd64/linux/amd64/pebble
challtestsrv pebble-challtestsrv-linux-amd64/linux/amd64/pebble-challtestsrv
tailscale tailscale_1.106.6_amd64/tailscale
tailscale tailscale_1.106.6_amd64/tailscaled
LIST
  curl -fsSL -o "$work/install.sh" https://tailscale.com/install.sh
  cat > "$work/pebble.json" <<JSON
{"pebble": {"listenAddress": "127.0.0.1:14000", "managementListenAddress": "127.0.0.1:15000", "httpPort": 80, "tlsPort": 443,
  "certificate": "$work/tls.pem", "privateKey": "$work/tls.key"}}
JSON
  # The gateway proxies to Headscale, so clients use the normal control server name.
  cat > "$work/headscale.yaml" <<YAML
server_url: https://controlplane.tailscale.com
listen_addr: 127.0.0.1:18080
metrics_listen_addr: 127.0.0.1:19090
grpc_listen_addr: 127.0.0.1:15443
noise: {private_key_path: $work/headscale/noise.key}
prefixes: {v4: 100.64.0.0/10, allocation: sequential}
derp:
  server: {enabled: true, region_id: 999, region_code: lab, region_name: lab, stun_listen_addr: "$lan.1:3478", ipv4: $lan.1,
    private_key_path: $work/headscale/derp.key, automatically_add_embedded_derp_region: true}
  urls: []
  auto_update_enabled: false
disable_check_updates: true
database: {type: sqlite, sqlite: {path: $work/headscale/db.sqlite}}
policy: {mode: database}
dns: {magic_dns: true, base_domain: lab.ts.net, override_local_dns: false, nameservers: {global: []}}
unix_socket: $work/headscale/socket
YAML
  mkdir -p "$work/headscale"
  daemon headscale "$cache/bin/headscale" -c "$work/headscale.yaml" serve
  daemon challtestsrv "$cache/bin/pebble-challtestsrv" -http01 '' -https01 '' -tlsalpn01 '' -doh '' -dnsserver 127.0.0.1:8053 -management 127.0.0.1:8055
  daemon pebble env PEBBLE_VA_NOSLEEP=1 PEBBLE_WFE_NONCEREJECT=0 "$cache/bin/pebble" -config "$work/pebble.json" -dnsserver 127.0.0.1:8053
  local deadline=$((SECONDS+30))
  until curl -fsSk -o "$work/acme.pem" https://127.0.0.1:15000/roots/0 2>/dev/null && [[ -S $work/headscale/socket ]]; do
    (( SECONDS < deadline )) || { tail "$work"/{headscale,pebble,challtestsrv}.log; return 1; }
    sleep 1
  done
  cat "$work/ca.pem" "$work/acme.pem" > "$work/trust.pem"
  cat /etc/ssl/certs/ca-certificates.crt "$work/trust.pem" > "$work/bundle.pem"
  for name in ca acme; do
    printf "cat > /usr/local/share/ca-certificates/rehearsal-%s.crt <<'CA'\n%s\nCA\n" $name "$(cat "$work/$name.pem")"
  done > "$work/trust.sh"
  echo 'update-ca-certificates >/dev/null' >> "$work/trust.sh"
}
# This machine is both the owner's laptop and the GitHub runner on the tailnet.
join() {
  local key client=(inside sudo "$cache/bin/tailscale" --socket="$work/tailscaled.sock")
  key=$("$cache/bin/headscale" -c "$work/headscale.yaml" -o json preauthkeys create --tags tag:ci | jq -r .key)
  # shellcheck disable=SC2024 # This user owns the log.
  sudo nsenter -t "$(cat "$work/ns.pid")" -m setsid "$cache/bin/tailscaled" --tun=lab-ts --no-logs-no-support --port=41642 \
    --state="$work/tailscaled.state" --socket="$work/tailscaled.sock" > "$work/tailscaled.log" 2>&1 < /dev/null &
  await 60 'the Tailscale client' sudo test -S "$work/tailscaled.sock"
  "${client[@]}" up --timeout=60s --auth-key="$key" --hostname=runner --accept-dns=false --netfilter-mode=off
  "${client[@]}" status
}
stop() {
  sudo pkill -f "^$cache/bin/tailscaled " 2>/dev/null || :
  for name in headscale pebble challtestsrv monitor load; do pkill -F "$work/$name.pid" 2>/dev/null || :; done
  if [[ -f $work/vm/pid ]]; then kill "$(cat "$work/vm/pid")" 2>/dev/null || :; fi
  docker rm -f full-pbs >/dev/null 2>&1 || :
  if [[ -f $work/ns.pid ]]; then sudo kill "$(cat "$work/ns.pid")" 2>/dev/null || :; fi
  if [[ -S $work/agent.sock ]]; then pkill -f "ssh-agent -a $work/agent.sock" || :; fi
  sudo pkill -F "$work/dnsmasq.pid" 2>/dev/null || :
  sudo iptables -D FORWARD -i lab0 -j ACCEPT 2>/dev/null || :
  sudo iptables -D FORWARD -o lab0 -j ACCEPT 2>/dev/null || :
  sudo iptables -t nat -D POSTROUTING -s $lan.0/24 ! -d $lan.0/24 -j MASQUERADE 2>/dev/null || :
  sudo ip link del lab-tap 2>/dev/null || :
  sudo ip link del lab0 2>/dev/null || :
  if [[ -f $work/swap ]]; then sudo swapoff "$work/swap" 2>/dev/null || :; fi
}

# Copy the logs for a public artifact. All credentials here are fixtures, but
# leave their values and every private key out anyway.
logs() {
  # The journals explain what a retry hides.
  local id
  onhost -o ConnectTimeout=10 'timeout 60 journalctl -b -p notice --no-pager -n 3000' > "$work/journal-$host.log" 2>/dev/null || :
  onhost -o ConnectTimeout=10 'timeout 60 journalctl -u homelab-report --no-pager -n 400' > "$work/journal-report.log" 2>/dev/null || :
  for id in 9101 9102; do
    onhost -o ConnectTimeout=10 "timeout 90 qm guest exec $id --timeout 60 -- journalctl -b --no-pager -n 3000" 2>/dev/null |
      jq -r '."out-data" // empty' > "$work/journal-$id.log" || :
  done
  openings > "$work/alerts.log" 2>&1 || :
  python3 - "$work" "$1" <<'PY'
import json, pathlib, re, sys
work, out = map(pathlib.Path, sys.argv[1:])
state = json.loads((work / "state.json").read_text()) if (work / "state.json").exists() else {}
values = set(state.get("masks", []))
for rows in state.get("items", {}).values():
    for item in rows.values():
        values.update(f["value"] for f in item.get("fields", []) if f.get("type") == "CONCEALED" and len(str(f.get("value", ""))) > 7)
wanted = [*work.glob("*.log"), *work.glob("cli/*"), *work.glob("runs/**/*"), *work.glob("vm/serial"), *work.glob("vm/*.log"),
          # The full output of a failed Deploy is only in the private bucket.
          *work.glob("r2/homelab-recovery/diagnostics/**/*"),
          *(work / n for n in ("results.tsv", "network.tsv", "checks.tsv", "usage", "revision", "names"))]
for path in wanted:
    if not path.is_file():
        continue
    text = path.read_text(errors="replace")
    for value in sorted(values, key=len, reverse=True):
        text = text.replace(value, "***")
    text = re.sub(r"-----BEGIN [A-Z ]*PRIVATE KEY-----.*?-----END [A-Z ]*PRIVATE KEY-----", "[private key]", text, flags=re.S)
    text = re.sub(r"hskey-auth-[\w-]+|NEVER_ECHO\w*|ops_\w+", "***", text)
    target = out / path.relative_to(work)
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(text)
for path in work.glob("vm/*.png"):
    (out / "vm").mkdir(parents=True, exist_ok=True)
    (out / "vm" / path.name).write_bytes(path.read_bytes())
PY
}
package() {
  say 'Package and install the CLI'
  npm run --prefix cli build >/dev/null
  rm -f "$work"/*.tgz
  (cd cli && npm pack --silent --pack-destination "$work" >/dev/null)
  npm install --silent --global --prefix "$work/global" "$work"/*.tgz
  git rev-parse HEAD > "$work/revision"
}
# Move the running lab to the committed revision, like homelab update and its pull request.
upgrade() {
  package
  repin
  serve
  commit 'Update homelab'
  follow "$run"
}
prepare() {
  [[ -z $(git status --porcelain) ]] || { echo 'Commit the changes to rehearse first.' >&2; return 1; }
  [[ $work == */full/* ]]
  stop
  sudo rm -rf "$work"
  mkdir -p "$cache"/{pip,npm,terraform} "$work"/{bin,cli,tmp,owner/{bin,.ssh,.config/gh},r2/{homelab-state,homelab-recovery}}
  if (( $(free -m | awk '/^Swap/ {print $2}') < 2000 )); then
    sudo fallocate -l 2G "$work/swap"; sudo chmod 600 "$work/swap"; sudo mkswap -q "$work/swap"; sudo swapon "$work/swap"
  fi
  # Sample the whole run, also while a stage waits.
  export -f measure; export work
  daemon monitor bash -c 'while :; do measure >> "$work/usage"; sleep 10; done'
  # Show what uses the processors, here and on the Proxmox host.
  export -f load onhost inside; export domain host
  daemon load bash -c 'while :; do load; sleep 300; done'
  package
  say 'Create the test CA, keys and tools'
  account=$(printf 'a%.0s' {1..32})
  openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj '/CN=full rehearsal CA' \
    -addext keyUsage=critical,keyCertSign,cRLSign -keyout "$work/ca.key" -out "$work/ca.pem" 2>/dev/null
  ln -s "$cache" "$work/cache"
  openssl req -newkey rsa:2048 -nodes -subj /CN=rehearsal -keyout "$work/tls.key" -out "$work/tls.csr" 2>/dev/null
  openssl x509 -req -in "$work/tls.csr" -CA "$work/ca.pem" -CAkey "$work/ca.key" -days 30 -out "$work/tls.pem" 2>/dev/null -extfile <(
    printf 'authorityKeyIdentifier=keyid\nsubjectAltName=DNS:enroll.%s,DNS:backup.%s,DNS:%s,DNS:%s.r2.cloudflarestorage.com,DNS:*.%s.r2.cloudflarestorage.com' \
      $domain $domain "${FULL_NAMES// /,DNS:}" "$account" "$account")
  echo "nameserver $lan.1" > "$work/resolv.conf"
  cp /etc/hosts "$work/hosts.base"; cp /etc/hosts "$work/hosts"
  ssh-keygen -q -t ed25519 -N '' -C runner -f "$work/runner-key"
  ssh-keygen -q -t ed25519 -N '' -C '' -f "$work/recovery-key"
  ssh-keygen -q -t ed25519 -N '' -C '' -f "$work/owner/.ssh/id_ed25519"
  install -m 755 tests/full/provider.mjs "$work/bin/provider"
  for tool in op cf tailscale; do ln -s ../../bin/provider "$work/owner/bin/$tool"; done
  printf 'github.com:\n    oauth_token: fixture-gh\n    user: owner\n' > "$work/owner/.config/gh/hosts.yml"
  chmod 600 "$work/owner/.config/gh/hosts.yml"
  git init -q --bare -b main "$work/origin.git"
  git clone -q "$work/origin.git" "$work/config" 2>/dev/null
  git -C "$work/config" config user.name owner
  git -C "$work/config" config user.email owner@lab.test
  repin
  git -C "$work/config" add -A; git -C "$work/config" commit -qm 'Start homelab configuration'; git -C "$work/config" push -q origin HEAD:main
  network
  services
  serve
  say 'Save what homelab init leaves behind'
  lab seed | tail -5
  join
  mkdir -p "$work/owner/.config/homelab"
  echo '{"repo":"owner/homelab","id":172}' > "$work/owner/.config/homelab/repository.json"
}
# Write the starter files, or only the caller workflows of an existing lab.
repin() {
  node -e 'const {files} = JSON.parse(require("fs").readFileSync(process.argv[1])), fs = require("fs"), path = require("path")
    for (const [name, content] of Object.entries(files)) {
      const file = path.join(process.argv[2], name)
      if (fs.existsSync(file) && !name.startsWith(".github/")) continue
      fs.mkdirSync(path.dirname(file), {recursive: true}); fs.writeFileSync(file, content)
    }' "$work/global/lib/node_modules/@skarian/homelab/dist/starter.json" "$work/config"
}

activate() {
  say 'Add the first host, collect the preflight receipts and activate'
  owner "host add $host" 'Check GitHub for this host?' y 'Open this pull request on GitHub?' y
  follow "$(lab merge 1)" skipped
  git -C "$work/config" pull -q
  owner preflight "${reads[@]}" 'Do you have access on both devices' y
  owner activate "${reads[@]}" 'Publish the service and enable deployments once verified?' y
  homelab enrollment status --allow-providers --allow-vaults
}

qemu() {
  local cpu=host
  # Guests of an Intel VM on Hyper-V with a kernel after 6.12 can stop when their timer
  # interrupt never arrives: https://github.com/NixOS/nixpkgs/issues/571838
  if grep -q GenuineIntel /proc/cpuinfo && [[ $(systemd-detect-virt || :) == microsoft ]]; then cpu+=${FULL_CPU-,-kvmclock,-tsc-deadline}; fi
  echo "Host CPU: $cpu"; grep -m2 -E '^(model name|flags)' /proc/cpuinfo
  # Deployment itself refuses to overcommit the host. The restored copies need a vCPU each.
  qemu-system-x86_64 -machine q35,accel=kvm,smm=on -cpu "$cpu" -display none \
    -smp "${FULL_CPUS:-$((2 + ${#FULL_PLATFORM} * 4))}" -m "${FULL_MEMORY:-$((4608 + ${#FULL_PLATFORM} * 7680))M}" \
    -global driver=cfi.pflash01,property=secure,value=on \
    -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.ms.fd \
    -drive if=pflash,format=raw,file="$work/vm/vars.fd" \
    -drive if=virtio,format=raw,discard=unmap,detect-zeroes=unmap,cache=unsafe,file="$work/vm/os.raw" \
    -device qemu-xhci -drive if=none,id=usb,format=raw,readonly=on,file="$iso" -device usb-storage,drive=usb \
    -netdev tap,id=net,ifname=lab-tap,script=no,downscript=no -device virtio-net-pci,netdev=net,mac=52:54:00:99:00:01,romfile= \
    -serial file:"$work/vm/serial" -qmp unix:"$work/vm/qmp",server,nowait > "$work/vm/qemu.log" 2>&1 &
  echo $! > "$work/vm/pid"
}
boot() {
  source tests/installer/qemu.sh
  iso=$work/installer.iso
  say 'Build the USB image with the test CA'
  prepare_test_installer
  cp "$work/ca.pem" "$work/build/src/test-ca.pem"
  (umask 077; "$work/build/build-iso.sh" "$iso" --fixture) > "$work/iso.log" 2>&1
  sudo setfacl -m "u:$(id -u):rw" /dev/kvm
  if [[ -f $work/vm/pid ]]; then kill "$(cat "$work/vm/pid")" 2>/dev/null || :; sleep 2; fi
  rm -rf "$work/vm"; mkdir "$work/vm"
  : > "$work/vm/serial"
  truncate -s "$((120 + ${#FULL_PLATFORM} * 200))G" "$work/vm/os.raw"
  cp /usr/share/OVMF/OVMF_VARS_4M.ms.fd "$work/vm/vars.fd"
  say 'Boot the installer'
  qemu
  enter_address vm $domain enroll.$domain 'Waiting for enrollment authorization'
  owner 'enrollment open' 'Check GitHub repository settings?' y 'Check 1Password and enrollment status' y 'and open enrollment?' y
  console_wait "$work/vm" 'Installer code'
  # shellcheck disable=SC2034 # enter_code reads it.
  seed=$(lab field installer otp | sed 's/.*secret=//; s/&.*//')
  enter_code vm
  grep -aF 'iso-test:Host ' "$work/vm/serial" | tail -1
  send_keys vm erase Authorized
  joined
}
status() { inside homelab enrollment status --allow-providers --allow-vaults --json | jq -c --arg h $host '.data.hosts[] | select(.name == $h)'; }
joined() {
  local current previous='' deadline=$((SECONDS+1500))
  say 'Follow the installation in homelab enrollment status'
  while (( SECONDS < deadline )); do
    kill -0 "$(cat "$work/vm/pid")"
    current=$(status)
    disturb "$current"
    if [[ $(jq -c 'del(.lastSeen)' <<<"$current") != "$previous" ]]; then
      previous=$(jq -c 'del(.lastSeen)' <<<"$current"); echo "$(date -u +%T) $previous"
    fi
    if [[ -z ${NET_INSTALL:-} ]] && (( $(jq -r '.retries.count // 0' <<<"$current") > 2 )); then homelab logs --lab --allow-providers --allow-vaults; return 1; fi
    run=$(jq -r '.run // empty' <<<"$current")
    if [[ -n $run ]]; then
      # Unplug the USB drive. Its image needs the disk space of this machine.
      python3 - "$work/vm/qmp" <<'PY'
import json, socket, sys
with socket.socket(socket.AF_UNIX) as qmp:
    qmp.connect(sys.argv[1])
    stream = qmp.makefile("rw")
    stream.readline()
    for command in ({"execute": "qmp_capabilities"},
                    {"execute": "human-monitor-command", "arguments": {"command-line": "drive_del usb"}}):
        print(json.dumps(command), file=stream, flush=True)
        while "return" not in json.loads(stream.readline()): pass
PY
      rm -f "$work/installer.iso"
      follow "$run"
      return
    fi
    sleep $((${#NET_INSTALL} ? 2 : 10))
  done
  screen never-joined
  echo 'The host never joined' >&2; return 1
}

inventory() {
  say 'Read the verified host through the packaged CLI'
  homelab enrollment status --allow-providers --allow-vaults
  homelab host list
  homelab host inspect $host
  homelab host capacity
  homelab host capacity $host
  homelab host devices $host
  say 'Run the USB command that host devices prints'
  local usb
  onhost true
  usb=$(grep -o "ssh root@.*hardware/usb" "$(latest)")
  inside bash -c "$usb"
  inside bash -c "$usb --output-format json" | jq -e 'type == "array"'
  homelab vm list
  homelab logs
  homelab logs --lab --allow-providers --allow-vaults
  homelab doctor --providers --allow-providers
  homelab credentials status --allow-providers --allow-vaults
  homelab feature list
  homelab backup list
  homelab alerts list || :
  homelab status
  homelab health
}

latest() { find "$work/cli" -name '*.txt' -printf '%T@ %p\n' | sort -n | tail -1 | cut -d' ' -f2; }
# The owner's own Tailscale SSH session on the host.
onhost() { inside timeout 1800 ssh -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=15 -o ServerAliveCountMax=8 root@$host.$domain "$@"; }
answers() { await "${2:-600}" "the guest agent of VM $1" onhost "qm guest cmd $1 ping 2>/dev/null"; }
vm() {
  say 'Add the VM from images/README.md and deploy it'
  mkdir -p "$work/config/terraform/hosts"
  sed -n '/^```hcl$/,/^```$/ {/^```/d; p}' images/README.md |
    sed "s|ssh-ed25519 REPLACE_WITH_OWNER_PUBLIC_KEY|$(cut -d' ' -f1,2 "$work/owner/.ssh/id_ed25519.pub")|" > "$work/config/terraform/hosts/$host.tf"
  commit 'Add the experiments VM'
  follow "$run" || { frozen 100; return 1; }
}
# Show why a guest does not answer: halted with a lost timer, or busy.
frozen() {
  say "VM $1 stopped answering: its CPU state, three times"
  onhost "cat /sys/devices/system/clocksource/clocksource0/current_clocksource; grep -H . /sys/module/kvm_intel/parameters/{preemption_timer,enable_apicv} 2>/dev/null
    qm status $1 --verbose | grep -E '^(cpu|mem|status|uptime)'
    for _ in 1 2 3; do printf 'info registers\ninfo lapic\n' | timeout 20 qm monitor $1 | grep -aE 'RIP|HLT|LVTT|Timer|IRR|ISR|CPU#'; top -bn1 | grep -E 'kvm|Cpu' | head -4; sleep 5; done" || :
}
# A guest can answer at first and freeze minutes later.
steady() {
  local end=$((SECONDS + 420)) misses=0
  say 'Ask the guest agent every five seconds for seven minutes'
  while (( SECONDS < end )); do
    if onhost "timeout 30 qm guest cmd 100 ping" >/dev/null 2>&1; then misses=0; else misses=$((misses + 1)); fi
    (( misses < 4 )) || { frozen 100; return 1; }
    sleep 5
  done
  echo 'The guest kept answering'
}
guest() {
  local ip id
  homelab vm list
  homelab vm inspect experiments
  homelab host inspect $host
  homelab host capacity $host
  say 'Verify the first connection, then use vm ssh'
  read -r _ id ip < <(onhost homelab-ip experiments --with-id | tr '\t' ' ')
  echo "VM $id at $ip"
  if ! onhost timeout 1200 qm guest exec "$id" --timeout 900 -- cloud-init status --wait --long > "$work/cloud-init"; then
    frozen "$id"
    return 1
  fi
  jq -r '."out-data"' "$work/cloud-init" | head -3
  inside ssh-keyscan -t ed25519 "$ip" 2>/dev/null > "$work/guest-key"
  [[ $(onhost qm guest exec "$id" -- ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub | jq -r '."out-data"' | cut -d' ' -f2) == "$(ssh-keygen -lf "$work/guest-key" | cut -d' ' -f2)" ]]
  cat "$work/guest-key" >> "$work/owner/.ssh/known_hosts"
  printf 'Host experiments\n  HostName %s\n  User debian\n  IdentityFile %s\n' "$ip" "$work/owner/.ssh/id_ed25519" > "$work/owner/.ssh/config"
  owner 'vm ssh experiments' 'debian@experiments' 'id -un; sudo -n true && echo sudo" "works\r' 'sudo works' 'exit\r'
}

monitoring() {
  say 'Turn on monitoring and read the first host report'
  owner 'feature enable monitoring' 'Check 1Password and your hosts?' y 'Make these changes now?' y
}
alerting() {
  lab cron
  homelab status
  # A new installation has security updates pending, so it needs attention.
  expect 4 health
  homelab alerts list
  owner 'alerts resume' 'Resume' y
  owner 'alerts mute' 'Pause alert emails' y
}
variable() {
  # Same as gh variable set.
  local url=https://api.github.com/repos/owner/homelab/actions/variables data="{\"name\":\"$1\",\"value\":\"$2\"}"
  local send=(inside curl -fsS -o /dev/null -H 'Authorization: Bearer fixture-gh' -H 'Content-Type: application/json' -d "$data")
  "${send[@]}" "$url" 2>/dev/null || "${send[@]}" -X PATCH "$url/$1"
}
platform() {
  local dir=$work/platform
  [[ -x $cache/ansible/bin/ansible-playbook ]] || {
    python3 -m venv "$cache/ansible"; "$cache/ansible/bin/pip" install -q -r deploy/requirements.txt; }
  rm -rf "$dir"; mkdir -p "$dir/nodes/$host"
  homelab host list --json >/dev/null
  curl -fsS --cacert "$work/ca.pem" --resolve "enroll.$domain:443:$lan.1" -H "Authorization: Bearer $(lab field deploy-token password)" \
    "https://enroll.$domain/hosts" > "$dir/records.json"
  jq -r '.hosts[] | [.name, .address] | @tsv' "$dir/records.json" > "$dir/hosts.tsv"
  printf 'Host %s\n  HostName %s\n  User root\n  HostKeyAlias %s\n  UserKnownHostsFile %s\n' $host "$(cut -f2 "$dir/hosts.tsv")" $host.$domain \
    "$work/owner/.ssh/known_hosts" > "$dir/nodes/$host/ssh_config"
  printf '[proxmox]\n%s ansible_user=root\n' $host > "$dir/nodes/$host/inventory.ini"
  echo '{}' > "$dir/nodes/$host/platform.json"
  inside env DOMAIN=$domain RECOVERY_VAULT_ID="$(lab get envs | jq -r .production.variables.RECOVERY_VAULT_ID)" \
    OP_SERVICE_ACCOUNT_TOKEN="$(lab get secrets | jq -r .OP_SERVICE_ACCOUNT_TOKEN)" DEPLOY_TOKEN="$(lab field deploy-token password)" \
    PATH="$cache/ansible/bin:$work/owner/bin:/usr/local/bin:/usr/bin:/bin" python3 -B "$engine/tests/full/platform.py" "$1" "$dir"
}
# Preview, copy the confirmation like an owner, then send and follow the run.
approve() {
  local confirm
  # Callers may handle a failure, so do not rely on errexit here.
  homelab "$@" --dry-run && confirm=$(tail -n 3 "$(latest)" | grep -o -- '--confirm .*') &&
    homelab "$@" $confirm && follow "$(last_run)"
}
# What Proxmox and the guest logged about the last request to stop or reboot a VM.
powerlog() {
  onhost "for f in \$(find /var/log/pve/tasks -type f -name 'UPID:*:qm*:$1:*' -printf '%T@ %p\n' | sort -n | tail -${2:-3} | cut -d' ' -f2-); do echo \"\$f\"; cat \"\$f\"; echo; done
    journalctl --no-pager --since -20min | grep -E 'VM $1 |:$1:' | grep -v 'end task\|starting task' | tail -12" || :
  onhost "timeout 700 qm guest exec $1 --timeout 600 -- bash -c 'journalctl --list-boots --no-pager | tail -4; for b in -1 0; do echo boot \$b; journalctl -b \$b --no-pager -o short-precise | grep -iE \"Linux version|power key|logind.*(watching|new seat|system is)|qemu-ga|guest agent|Startup finished|Reached target (shutdown|multi)\" | grep -v guest-ping | tail -25; done'" |
    jq -r '."out-data", ."err-data" // empty' || :
}
power() {
  say 'Turn on power commands without a management VM and use them'
  expect 1 vm stop experiments --dry-run
  platform power
  for name in LAB_DASHBOARDS LAB_PLATFORM LAB_POWER; do variable $name true; done
  approve vm stop experiments
}
restart() {
  owner 'vm ssh experiments' && return 1
  expect 1 vm stop experiments --dry-run
  approve vm start experiments
  # The guest is still booting. The request has to wait for it.
  approve vm reboot experiments || { answers 100 1500; powerlog 100; return 1; }
  answers 100
  homelab vm list
}
reboot() {
  local previous before now deadline=$((SECONDS+1500))
  say 'Reboot the host and wait for it and every VM to return'
  previous=$(onhost cat /proc/sys/kernel/random/boot_id)
  before=$(running)
  approve host reboot $host
  until [[ $(onhost -o ConnectTimeout=5 cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo "$previous") != "$previous" ]]; do
    (( SECONDS < deadline )) || { echo 'The host did not reboot' >&2; return 1; }
    sleep 5
  done
  until now=$(running) && [[ $now == "$before" ]]; do
    (( SECONDS < deadline )) || { printf 'Running before\n%s\nand now\n%s\n' "$before" "$now"; return 1; }
    sleep 5
  done
  homelab host inspect $host
}
running() { inside homelab vm list --json | jq -r '.data.vms[] | select(.status == "running") | .name' | sort; }
# The offline alert of a platform VM opens only after 15 minutes. Read what the last report said.
present() {
  [[ -n ${FULL_PLATFORM:-} ]] || return 0
  inside homelab status --json | jq -e '[.data.active[] | select(endswith("/offline"))] == [] and ([.data.hosts[].report.appliances // {} | .[]] | length > 0 and all(.[]; .ready == true))' >/dev/null
}
report() {
  # A platform VM can still be starting its services.
  local deadline=$((SECONDS+900))
  until onhost systemctl start homelab-report.service && lab cron >/dev/null &&
    present; do
    (( SECONDS < deadline )) || { echo 'Gave up waiting for a report with every platform VM ready' >&2; return 1; }
    sleep 10
  done
}
updates() {
  local command
  say 'Install security updates with the command from homelab health'
  expect 4 health
  command=$(grep -o "ssh root@.*dist-upgrade'" "$(latest)")
  inside timeout 1800 bash -c "${command/dist-upgrade/dist-upgrade -y}" > "$work/upgrade.log" 2>&1 < /dev/null || { tail -40 "$work/upgrade.log"; return 1; }
  tail -4 "$work/upgrade.log"
  reboot
  report
  homelab status
  if [[ -n $FULL_PLATFORM ]]; then appliances; fi
  healthy
}
# A new lab must end up healthy. If only the weekly backup jobs are reported as
# failed, record that, run them once as docs/monitoring.md says and go on, so
# that the later stages are still tested. `verdict` then fails the whole run.
healthy() {
  local status=0 active
  homelab health || status=$?
  (( status )) || return 0
  active=$(inside homelab status --json | jq -r '.data.active[]')
  printf 'Active alerts\n%s\n' "$active"
  [[ -n $FULL_PLATFORM && -n $active ]] && ! grep -qvE '/backup/(verify|gc)$' <<<"$active" || return "$status"
  jobs
  echo 'FAILED CHECK: a new lab reports weekly backup jobs as failed'
  printf 'failed\thealth reports %s in a new lab\n' "$(paste -sd' ' <<<"$active")" >> "$work/results.tsv"
  inbackup 'proxmox-backup-manager verify-job run homelab; proxmox-backup-manager garbage-collection start homelab' | tail -20
  jobs
  report
  homelab health
}
verdict() {
  say 'Look for checks that failed along the way'
  ! grep '^failed' "$work/results.tsv"
}
# homelab health names a command for hosts only. Record the platform VMs with
# pending updates as a failed check, then install the updates by hand so that
# the later stages still run.
appliances() {
  local state name role id
  state=$(inside homelab status --json | jq -r '.data.active[] | select(test("/(management|backup)/security$"))')
  [[ -n $state ]] || { echo 'No platform VM has pending security updates'; return; }
  homelab health || :
  while IFS=/ read -r name role _; do
    if ! grep -E 'apt-get|ssh ' "$(latest)" | grep -q "$role"; then
      echo "PRODUCT GAP: homelab health reports security updates for the $role VM and gives no command for them"
      printf 'gap\t%s\n' "health gives no update command for the $role VM" >> "$work/results.tsv"
    fi
    id=$([[ $role == management ]] && echo 9101 || echo 9102)
    echo "Install the Debian security updates in VM $id by hand"
    onhost qm guest exec "$id" --timeout 1500 --pass-stdin 1 -- bash > "$work/upgrade-$role.json" <<'SCRIPT'
set -e
export DEBIAN_FRONTEND=noninteractive
apt-get -q update
# A full upgrade would also move the Proxmox packages that Deploy pins.
apt-get -s dist-upgrade | awk '/^Inst / && /Debian-Security/ {print $2}' | sort -u > /tmp/security
xargs -r -a /tmp/security apt-get -q -y -o Dpkg::Options::=--force-confold install --only-upgrade
wc -l /tmp/security
SCRIPT
    jq -r '."out-data", ."err-data" // empty' "$work/upgrade-$role.json" | tail -5
    jq -e '.exitcode == 0' "$work/upgrade-$role.json" >/dev/null
  done <<<"$state"
  report
}

trusted() {
  local id=$1 role=$2
  # A new platform VM gets its first certificate during the Deploy that creates it.
  answers "$id" 1500
  echo "Trust the test certificate authorities in the $role VM"
  # The guest agent can answer once and then restart with the VM.
  await 900 "the $role VM to accept the certificate authorities" trust "$id"
}
trust() { onhost qm guest exec "$1" --timeout 300 --pass-stdin 1 -- bash < "$work/trust.sh" | jq -e '.exitcode == 0'; }
# Place a VM through the CLI's pull request, then run the same command again.
feature() {
  local name=$1 id=$2 role=$3 trust
  say "Turn on $name"
  if [[ -n $role ]]; then
    owner "feature enable $name" 'Check 1Password and your hosts?' y 'Open this pull request on GitHub?' y
    trusted "$id" "$role" & trust=$!
    follow "$(lab merge "$(lab get pulls | jq length)")" success 5400
    wait $trust
    git -C "$work/config" pull -q
  fi
  owner "feature enable $name" 'Check 1Password and your hosts?' y 'Make these changes now?' y
  homelab feature list
}
page() {
  say "Open https://$1.$domain from the tailnet"
  inside curl -fsS --retry 5 --retry-all-errors "https://$1.$domain/" -o "$work/$1.html"
  grep -io '<title>.*Proxmox.*</title>' "$work/$1.html"
}
dashboards() {
  feature dashboards 9101 management
  page home
}
vmbackup() {
  feature vm-backup 9102 backup
  page backup
}
management() {
  feature power '' ''
  homelab status --live
  approve vm stop experiments
}
repeat() {
  local id
  say 'Deploy again without a change'
  inside curl -fsS -H 'Authorization: Bearer fixture-gh' -H 'Content-Type: application/json' -d '{"ref":"main","inputs":{}}' \
    https://api.github.com/repos/owner/homelab/actions/workflows/deploy.yml/dispatches
  id=$(last_run)
  follow "$id"
  grep -rhE 'No changes|changed=[0-9]+|Apply complete|Plan:' "$work/runs/$id" | sort | uniq -c
  if grep -rhE 'changed=[1-9]|Plan:' "$work/runs/$id"; then echo 'A repeated deployment changed something' >&2; return 1; fi
}

last_run() { lab runs | tail -1 | cut -f1; }
pbs() {
  say 'Start Proxmox Backup Server'
  onhost fstrim -a
  network
  docker build -q -t full-pbs-base tests/backup >/dev/null
  docker build -q -t full-pbs -f tests/full/pbs.Dockerfile tests/full >/dev/null
  docker rm -fv full-pbs >/dev/null 2>&1 || :
  docker run -d --name full-pbs --hostname backup -p $lan.2:443:8007 -v "$engine/tests/full/pbs.sh:/pbs.sh:ro" \
    -v "$engine/platform/dashboard.py:/usr/local/sbin/dashboard.py:ro" \
    -v "$work/tls.pem:/tls.pem:ro" -v "$work/tls.key:/tls.key:ro" full-pbs >/dev/null
  local deadline=$((SECONDS+90))
  until docker exec full-pbs test -e /run/ready 2>/dev/null; do
    (( SECONDS < deadline )) || { docker logs full-pbs 2>&1 | tail -20; return 1; }
    sleep 2
  done
}
backup() {
  say 'Commission encrypted backups through deploy/commission.py'
  # A deployment marks the host as backed up before commissioning. Edit the VM
  # in place, because a full Deploy stops without a running backup VM.
  variable LAB_VM_BACKUP true
  sed -i 's/^  name      = "experiments"$/&\n  description = "Rehearsal workload"/' "$work/config/terraform/hosts/$host.tf"
  commit 'Describe the experiments VM'
  follow "$run"
}
writer() {
  platform backup
}
saved() {
  say 'Wait for the first backup, then list it'
  # On a slow EPYC 9V74 it was still uploading new chunks every minute after 20 minutes.
  local deadline=$((SECONDS+3600))
  until [[ $(inside homelab backup list --json | jq '.data.points | length') != 0 ]]; do
    if onhost systemctl is-failed -q homelab-vm-backup.service; then onhost journalctl -u homelab-vm-backup --no-pager | tail -30; return 1; fi
    (( SECONDS < deadline )) || { echo 'Gave up waiting for the first backup' >&2; return 1; }
    sleep 10
  done
  homelab backup list
  homelab backup history
  homelab status
  jobs
}
# The scheduler records behind the backup alerts, and what the reporter made of them.
jobs() {
  echo 'Scheduled job records in the backup VM'
  inbackup 'date +%s; cd /var/lib/proxmox-backup/jobstates; ls -l; tail -n +1 *homelab*.json; cd /etc/proxmox-backup; grep -nE "^[a-z0-9-]+: " verification.cfg datastore.cfg | cat -A' || :
  onhost journalctl -u homelab-report --no-pager -n 25 || :
}
inbackup() {
  onhost "qm guest exec 9102 --timeout 900 --pass-stdin 1 -- bash" <<<"$1" > "$work/inbackup.json" || return 1
  jq -r '."out-data", ."err-data" // empty' "$work/inbackup.json"
  jq -e '.exitcode == 0' "$work/inbackup.json" >/dev/null
}
restore() {
  say 'Restore the VM as an isolated copy, directly and through a prepared request'
  local options=(--to "$host" --storage local-lvm) snapshot request
  snapshot=$(inside homelab backup list --json | jq -r '.data.points[0].snapshot')
  homelab backup restore experiments --source $host --snapshot "$snapshot" "${options[@]}" --id 402 --dry-run
  homelab backup restore experiments --source $host --snapshot "$snapshot" "${options[@]}" --id 402 --prepare --yes
  request=$(grep -oE '[a-f0-9]{32}$' "$(latest)")
  owner "backup approve $request" 'Approve and start this isolated restore now?' y
  follow "$(last_run)"
  homelab vm inspect 402
  onhost 'blkdiscard -f /dev/pve/vm-402-disk-0; qm destroy 402 --purge'
  owner "backup restore experiments --source $host --snapshot $snapshot ${options[*]} --id 403" 'Start this isolated restore now?' y
  follow "$(last_run)"
  homelab vm list
  homelab backup history
}
retire() {
  say 'Remove the VM from Terraform. Deploy must take a final backup first'
  rm "$work/config/terraform/hosts/$host.tf"
  commit 'Retire the experiments VM'
  follow "$run"
  homelab vm list
  homelab backup list
  homelab backup history
}

others() {
  local deployed
  deployed=$(lab runs | awk -F'\t' '$4 == "deploy.yml" && $3 == "success" {id=$1} END {print id}')
  say 'Run the remaining commands that need no outside service'
  homelab version
  homelab completion bash >/dev/null
  homelab connect owner/homelab --dry-run --allow-providers
  homelab logs --run "$deployed" --r2 --allow-providers | tail -n 3
  homelab host shutdown $host --dry-run
  # A small host cannot hold the management VM. The CLI must say so and change nothing.
  expect $((1 - ${#FULL_PLATFORM})) feature enable power --dry-run --allow-vaults
  homelab staging status || :
  owner 'enrollment close' 'Check GitHub repository settings?' y 'Check 1Password and enrollment status' y 'Close enrollment now?' y
  homelab enrollment status --allow-providers --allow-vaults
}

source tests/full/network.sh
source tests/full/checks.sh
stages='prepare activate boot inventory vm guest monitoring alerting power restart updates pbs backup writer saved restore retire others'
if [[ -n $FULL_PLATFORM ]]; then
  stages='prepare activate boot inventory vm guest monitoring alerting dashboards vmbackup saved management restart updates restore repeat retire others verdict'
fi
if [[ ${1:-} == logs ]]; then logs "$2"; exit; fi
for stage in "${@:-$stages}"; do for step in $stage; do "$step"; done; done
usage
