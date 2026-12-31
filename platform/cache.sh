#!/usr/bin/env bash
# Prepare only the dedicated blank cache device in the backup appliance.
set -euo pipefail
[[ $(hostname -s) == backup && $(systemd-detect-virt --vm) =~ ^(kvm|qemu)$ ]]
disk=/dev/disk/by-id/virtio-homelab-cache
cache=/srv/homelabcache
[[ -b $disk ]]
device=$(readlink -f "$disk")
[[ $device =~ ^/dev/vd[a-z]+$ && $(blockdev --getsize64 "$device") == 68719476736 ]]
[[ $(lsblk -nro TYPE "$device") == disk && $(lsblk -nro SERIAL "$device") == homelab-cache ]]
if mountpoint -q "$cache"; then
  [[ $(findmnt -nr -o MAJ:MIN "$cache") == "$(lsblk -nro MAJ:MIN "$device")" ]]
  [[ $(blkid -s LABEL -o value "$device") == homelab-cache ]]
  exit 0
fi
[[ -z $(lsblk -nro MOUNTPOINTS "$device") && -z $(ls -A "/sys/class/block/${device##*/}/holders") ]]
if [[ -d $cache ]]; then [[ -z $(ls -A "$cache") ]]; fi
signatures=$(wipefs -n --noheadings --output TYPE "$device" | xargs)
if [[ -z $signatures ]]; then
  counters() {
    cat "/sys/class/block/${device##*/}/diskseq"
    awk '{print $5, $7, $12, $14}' "/sys/class/block/${device##*/}/stat"
  }
  before=$(counters)
  exec 2>&1
  q=/sys/block/${device##*/}/queue
  echo "read_ahead $(cat $q/read_ahead_kb) max_sectors $(cat $q/max_sectors_kb) cpus $(nproc)"
  TIMEFORMAT=%Rs; g=1073741824
  direct() { dd if="$device" bs="$1" skip=$(($2 * g)) count=$(($3 * g)) iflag=direct,skip_bytes,count_bytes status=none | cmp -n $(($3 * g)) - /dev/zero; }
  for round in 0 1; do
    o=$((round * 20 + 1))
    echo "TIMING cmp 2G"; time cmp -i $((o * g)):0 -n $((2 * g)) "$device" /dev/zero
    echo "TIMING dd 1M 2G"; time direct 1M $((o + 2)) 2
    echo "TIMING dd 16M 2G"; time direct 16M $((o + 4)) 2
    echo "TIMING two dd 4M 4G"; time { direct 4M $((o + 6)) 2 & a=$!; direct 4M $((o + 8)) 2; wait $a; }
    echo 4096 > $q/read_ahead_kb
    echo "TIMING cmp 4M readahead 2G"; time cmp -i $(((o + 10) * g)):0 -n $((2 * g)) "$device" /dev/zero
    echo 128 > $q/read_ahead_kb
  done
  echo TIMING end
  exit 9
  [[ $(readlink -f "$disk") == "$device" && $(counters) == "$before" ]]
  mkfs.ext4 -q -L homelab-cache "$device"
  echo "Initialized the blank PBS cache"
else
  [[ $signatures == ext4 && $(blkid -s LABEL -o value "$device") == homelab-cache ]]
fi
