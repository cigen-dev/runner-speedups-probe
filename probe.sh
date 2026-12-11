#!/usr/bin/env bash
# Each speedup on and off in the same job, on the same VM, in the order $ORDER (on-first or off-first).
set -euo pipefail
out="$RUNNER_TEMP/results.tsv"
row() { printf '%s\t%s\t%s\t%s\t%s\n' "$RUNNER_ARCH" "$ORDER" "$1" "$2" "$3" | tee -a "$out"; }
t() { local s e; s=$(date +%s.%N); "$@" > /dev/null 2>&1; e=$(date +%s.%N); awk -v s="$s" -v e="$e" 'BEGIN{printf "%.2f", e-s}'; }
drop() { sync; echo 3 | sudo tee /proc/sys/vm/drop_caches > /dev/null; }
case "$ORDER" in on-first) modes="on off" ;; *) modes="off on" ;; esac

echo "cpu: $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2) / $(nproc) cpus"
echo "root mount: $(findmnt -no OPTIONS /)"

# What the speedup step itself costs (nodiscard + git + apt; then the docker restart).
apt_conf='Acquire{Languages "none";PDiffs "false";IndexTargets::deb{DEP-11::DefaultEnabled "false";DEP-11-icons::DefaultEnabled "false";DEP-11-icons-small::DefaultEnabled "false";DEP-11-icons-hidpi::DefaultEnabled "false";CNF::DefaultEnabled "false";};};'
step() {
  sudo mount -o remount,nodiscard /
  sudo git config --system checkout.workers 0
  echo "$apt_conf" | sudo tee /etc/apt/apt.conf.d/99cigen > /dev/null
}
undo() {
  sudo mount -o remount,discard /
  sudo git config --system --unset checkout.workers || true
  sudo rm -f /etc/apt/apt.conf.d/99cigen
}
row step-cost on "$(t step)"
undo
restart_metacopy() {
  sudo systemctl stop docker.socket docker containerd
  sudo modprobe overlay
  echo "$1" | sudo tee /sys/module/overlay/parameters/metacopy > /dev/null
  sudo systemctl start containerd docker
}
row docker-restart-cost on "$(t restart_metacopy Y)"
restart_metacopy N

# Deletes: 100,000 files of 8 KB, then sync.
del() {
  mkdir -p "$HOME/del"; ( cd "$HOME/del" && seq 1 100000 | xargs -P4 -n1000 sh -c 'for i; do head -c 8192 /dev/zero > "f$i"; done' _ ); sync
  t sh -c "rm -rf '$HOME/del' && sync"
}
for m in $modes; do
  if [ "$m" = on ]; then sudo mount -o remount,nodiscard /; else sudo mount -o remount,discard /; fi
  row delete-100k "$m" "$(del)"
done
sudo mount -o remount,discard /

# Checkout: writing the Linux kernel's files (depth 1), page cache dropped each time.
git clone -q --depth 1 --no-checkout https://github.com/torvalds/linux "$HOME/linux"
for m in $modes; do
  workers=1; [ "$m" = on ] && workers=0
  ( cd "$HOME/linux" && find . -mindepth 1 -maxdepth 1 ! -name .git -exec rm -rf {} + ; drop
    row checkout-linux "$m" "$(t git -c checkout.workers=$workers checkout -f HEAD)" )
done

# apt-get update from an empty package list.
for m in $modes; do
  if [ "$m" = on ]; then echo "$apt_conf" | sudo tee /etc/apt/apt.conf.d/99cigen > /dev/null; else sudo rm -f /etc/apt/apt.conf.d/99cigen; fi
  sudo rm -rf /var/lib/apt/lists/*
  row apt-update "$m" "$(t sudo apt-get update)"
done
sudo rm -f /etc/apt/apt.conf.d/99cigen

# Docker: a layer that runs chown -R and chmod -R over node:24's files.
docker pull -q node:24 > /dev/null
printf 'FROM node:24\nRUN chown -R 1000:1000 /usr /opt && chmod -R g+w /usr /opt\n' > "$RUNNER_TEMP/Dockerfile"
for m in $modes; do
  if [ "$m" = on ]; then restart_metacopy Y; else restart_metacopy N; fi
  echo "metacopy: $(cat /sys/module/overlay/parameters/metacopy)"
  row docker-chown "$m" "$(t docker build --no-cache -q -t chown-$m -f "$RUNNER_TEMP/Dockerfile" "$RUNNER_TEMP")"
done
