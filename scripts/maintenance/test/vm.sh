#!/usr/bin/env bash
# A throw-away Ubuntu 26.04 virtual machine (libvirt) to test server-care.sh. The real server is not touched.
#   vm.sh up      download the image (850 MB), create the machine, install the previous Docker version, run scenarios.sh
#   vm.sh down    delete the machine, its disks and the image
set -euo pipefail
W="$HOME/.cache/server-care-vm"; N=server-care-test; V="virsh -c qemu:///system"; HERE=$(dirname "$(readlink -f "$0")")
IMAGE=ubuntu-26.04-server-cloudimg-amd64.img; URL=https://cloud-images.ubuntu.com/releases/resolute/release
if [ "${1:-}" = down ]; then
  $V destroy $N 2>/dev/null || true; $V undefine $N || true
  for x in $N.qcow2 $N-seed.iso; do $V vol-delete --pool default "$x" || true; done; rm -rf "$W"; echo deleted; exit; fi
[ "${1:-}" = up ] || { sed -n 2,4p "$0"; exit 2; }
mkdir -p "$W"; cd "$W"
[ -f $IMAGE ] || { curl -fsSLO "$URL/$IMAGE"; curl -fsSL "$URL/SHA256SUMS" | grep " \*\?$IMAGE" | sha256sum -c -; }
[ -f key ] || ssh-keygen -q -t ed25519 -N '' -f key -C vm-test
cat > user-data <<Y
#cloud-config
hostname: care-test
users:
  - {name: tester, uid: "1000", groups: [sudo, adm], shell: /bin/bash, sudo: "ALL=(ALL) NOPASSWD:ALL", ssh_authorized_keys: ["$(cat key.pub)"]}
runcmd:
  - [systemctl, disable, --now, apt-daily.timer, apt-daily-upgrade.timer]
  - [loginctl, enable-linger, tester]
Y
echo "instance-id: $(date +%s)" > meta-data
xorriso -as mkisofs -quiet -o seed.iso -V cidata -J -r user-data meta-data
$V vol-create-as default $N.qcow2 4G --format qcow2 >/dev/null; $V vol-upload --pool default $N.qcow2 $IMAGE; $V vol-resize --pool default $N.qcow2 20G
$V vol-create-as default $N-seed.iso "$(stat -c %s seed.iso)" --format raw >/dev/null; $V vol-upload --pool default $N-seed.iso seed.iso
virt-install --connect qemu:///system --name $N --memory 4096 --vcpus 2 --osinfo detect=off,require=off --import --disk vol=default/$N.qcow2,bus=virtio \
  --disk vol=default/$N-seed.iso,device=cdrom --network network=default,model=virtio --graphics none --noautoconsole >/dev/null
IP=; for _ in $(seq 40); do IP=$($V domifaddr $N | awk '/ipv4/{sub("/.*","",$4); print $4; exit}' || true); [ -z "$IP" ] || break; sleep 2; done
printf '#!/bin/bash\nexec ssh -q -i %s/key -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null tester@%s "$@"\n' "$W" "$IP" > ssh.sh; chmod +x ssh.sh
until ./ssh.sh true 2>/dev/null; do sleep 2; done; ./ssh.sh 'cloud-init status --wait >/dev/null' || true
./ssh.sh 'sudo bash -s' <<'Y'
set -e; export DEBIAN_FRONTEND=noninteractive
curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
printf 'Types: deb\nURIs: https://download.docker.com/linux/ubuntu\nSuites: resolute\nComponents: stable\nArchitectures: amd64\nSigned-By: /etc/apt/keyrings/docker.asc\n' >/etc/apt/sources.list.d/docker.sources
apt-get -qq update; D=$(apt-cache madison docker-ce | awk '{print $3}' | sed -n 2p)      # one version behind, so that there is something to update
apt-get -qq -y install docker-ce=$D docker-ce-cli=$D containerd.io docker-compose-plugin docker-buildx-plugin >/dev/null; usermod -aG docker tester
Y
./ssh.sh 'cat > server-care.sh' < "$HERE/../server-care.sh"; ./ssh.sh 'cat > scenarios.sh' < "$HERE/scenarios.sh"
./ssh.sh 'bash scenarios.sh'
