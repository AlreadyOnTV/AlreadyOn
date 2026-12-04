#!/usr/bin/env bash
# Local Windows 11 VM for native Windows server iteration (see docs/WINDOWS.md).
# Linux host requirements: libvirt/QEMU (KVM), swtpm, edk2-ovmf, virt-install,
# xorriso and OpenSSH. Generated credentials and media stay in ignored
# .private/windows-vm/<name>/; the VM uses libvirt's host-only NAT network.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
TEMPLATES="$ROOT/scripts/windows/dev-vm"
CONNECT=qemu:///system
BOOT_DIR=/var/lib/libvirt/boot
IMAGE_DIR=/var/lib/libvirt/images
NAME=alreadyon-win11
GUEST_USER=aodev

usage() {
	cat <<'EOF'
Usage: scripts/windows/dev-vm.sh COMMAND [options]

  create --iso PATH [--cpus N] [--ram-gb N] [--disk-gb N] [--edition NAME]
                    Unattended Windows 11 install (defaults: 4 vCPU, 16 GB,
                    50 GB, "Windows 11 Home").
  wait-ready        Wait for first-logon provisioning, then detach install media.
  ip                Print the guest address on libvirt's NAT network.
  ssh [COMMAND]     Key-only SSH (PowerShell) as the guest administrator.
  deploy [--payload DIR]
                    Copy a staged payload (default dist/windows/AlreadyOn from
                    scripts/package-windows.py stage) to C:\AlreadyOn and start it.
  start | stop      Start or stop the dev server's scheduled task.
  logs [N]          Show the last N lines (default 100) of the dev server log.
  seed              Generate a small synthetic library in Public Videos\AlreadyOn.
  console           Open the graphical console (virt-viewer).
  status            Show the libvirt domain state.

Common option: --name NAME (default alreadyon-win11; also the Windows hostname).
EOF
}

# Use the libvirt group when this login has it; otherwise fall back to sudo.
if virsh -c "$CONNECT" uri >/dev/null 2>&1; then
	PRIV=()
else
	PRIV=(sudo)
fi
lv() { "${PRIV[@]}" virsh -c "$CONNECT" "$@"; }

state_dir() { printf '%s/.private/windows-vm/%s' "$ROOT" "$NAME"; }

guest_ip() {
	lv domifaddr "$NAME" --source lease 2>/dev/null |
		awk '$3 == "ipv4" { sub(/\/.*/, "", $4); print $4; exit }'
}

ssh_guest() {
	local ip state
	ip=$(guest_ip)
	state=$(state_dir)
	[[ -n "$ip" ]] || { echo "no DHCP lease for $NAME yet" >&2; return 1; }
	ssh -i "$state/id_ed25519" -o IdentitiesOnly=yes -o BatchMode=yes \
		-o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new \
		-o UserKnownHostsFile="$state/known_hosts" "$GUEST_USER@$ip" "$@"
}

scp_guest() {
	local state
	state=$(state_dir)
	scp -q -i "$state/id_ed25519" -o IdentitiesOnly=yes -o BatchMode=yes \
		-o UserKnownHostsFile="$state/known_hosts" "$1" "$GUEST_USER@$(guest_ip):$2"
}

# Guest-side steps live in dev-vm/dev-server.ps1, copied before each use so
# the host and guest scripts never drift.
dev_server() {
	scp_guest "$TEMPLATES/dev-server.ps1" 'C:/Windows/Temp/alreadyon-dev-server.ps1'
	ssh_guest "powershell -NoProfile -ExecutionPolicy Bypass -File C:\\Windows\\Temp\\alreadyon-dev-server.ps1 $*"
}

deploy() {
	local payload="$ROOT/dist/windows/AlreadyOn" archive
	while (($#)); do
		case "$1" in
		--payload) payload=$2; shift 2 ;;
		*) echo "unknown deploy option $1" >&2; exit 2 ;;
		esac
	done
	[[ -f "$payload/alreadyon-server.exe" ]] || { echo "missing $payload; run scripts/package-windows.py stage" >&2; exit 1; }
	archive=$(mktemp --suffix=.tar.gz)
	tar -C "$payload" -czf "$archive" .
	scp_guest "$archive" 'C:/Windows/Temp/alreadyon-dev.tar.gz'
	rm -f "$archive"
	dev_server -Action install -Archive 'C:\Windows\Temp\alreadyon-dev.tar.gz'
	echo "Open https://$(guest_ip):19900 in the host browser."
}

# Windows' product keys below are Microsoft's public generic installation keys:
# they select an edition and leave Windows unactivated.
generic_key() {
	case "$1" in
	"Windows 11 Home") echo YTMG3-N6DKC-DKB77-7M9GH-8HVX7 ;;
	"Windows 11 Pro") echo VK7JG-NPHTM-C97JM-9MPGT-3V66T ;;
	*) echo "unsupported edition: $1" >&2; return 1 ;;
	esac
}

create() {
	local iso="" cpus=4 ram_gb=16 disk_gb=50 edition="Windows 11 Home"
	while (($#)); do
		case "$1" in
		--iso) iso=$2; shift 2 ;;
		--cpus) cpus=$2; shift 2 ;;
		--ram-gb) ram_gb=$2; shift 2 ;;
		--disk-gb) disk_gb=$2; shift 2 ;;
		--edition) edition=$2; shift 2 ;;
		*) usage >&2; exit 2 ;;
		esac
	done
	[[ -f "$iso" ]] || { echo "Windows ISO not found: $iso" >&2; exit 1; }
	if lv dominfo "$NAME" >/dev/null 2>&1; then
		echo "VM $NAME already exists; refusing to replace it" >&2
		exit 1
	fi
	local key state media host_address
	key=$(generic_key "$edition")
	state=$(state_dir)
	install -d -m 0700 "$state"
	if [[ ! -s "$state/password" ]]; then
		# Alphanumeric plus a fixed suffix: XML-safe and meets complexity rules.
		(umask 077; printf '%s-Ao1\n' "$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | head -c 20)" >"$state/password")
	fi
	[[ -f "$state/id_ed25519" ]] || ssh-keygen -q -t ed25519 -N '' -C "alreadyon-dev-vm-$NAME" -f "$state/id_ed25519"
	host_address=$(lv net-dumpxml default | sed -n "s/.*<ip address='\([0-9.]*\)'.*/\1/p" | head -1)
	[[ -n "$host_address" ]] || { echo "libvirt default network has no IPv4 address" >&2; exit 1; }

	media=$(mktemp -d)
	local substitutions=(
		-e "s|@@USER@@|$GUEST_USER|g"
		-e "s|@@PASSWORD@@|$(cat "$state/password")|g"
		-e "s|@@HOSTNAME@@|$NAME|g"
		-e "s|@@EDITION@@|$edition|g"
		-e "s|@@PRODUCT_KEY@@|$key|g"
		-e "s|@@HOST_ADDRESS@@|$host_address|g"
	)
	sed "${substitutions[@]}" "$TEMPLATES/autounattend.xml" >"$media/autounattend.xml"
	sed "${substitutions[@]}" "$TEMPLATES/setup.ps1" >"$media/alreadyon-dev-vm-setup.ps1"
	cp "$state/id_ed25519.pub" "$media/authorized_keys"
	(umask 077; xorriso -as mkisofs -quiet -J -R -V UNATTEND -o "$state/unattend.iso" "$media")
	rm -rf "$media"

	# Reflinks make the installer copy free on btrfs/XFS; libvirt cannot
	# read media from a private home directory.
	sudo install -d -m 0711 "$BOOT_DIR"
	sudo cp --reflink=auto "$iso" "$BOOT_DIR/$NAME-windows.iso"
	sudo install -m 0600 "$state/unattend.iso" "$BOOT_DIR/$NAME-unattend.iso"

	"${PRIV[@]}" virt-install --connect "$CONNECT" --name "$NAME" --osinfo win11 \
		--vcpus "$cpus" --cpu host-passthrough --memory $((ram_gb * 1024)) \
		--boot uefi,firmware.feature0.name=secure-boot,firmware.feature0.enabled=yes,firmware.feature1.name=enrolled-keys,firmware.feature1.enabled=yes \
		--tpm backend.type=emulator,backend.version=2.0,model=tpm-crb \
		--disk "path=$IMAGE_DIR/$NAME.qcow2,size=$disk_gb,format=qcow2,bus=sata" \
		--cdrom "$BOOT_DIR/$NAME-windows.iso" \
		--disk "path=$BOOT_DIR/$NAME-unattend.iso,device=cdrom,bus=sata" \
		--network network=default,model=e1000e \
		--graphics spice --noautoconsole --wait 0

	# Windows media waits for "Press any key to boot from CD" under UEFI.
	for _ in $(seq 30); do
		lv send-key "$NAME" KEY_ENTER >/dev/null 2>&1 || true
		sleep 1
	done
	echo "Installing Windows in $NAME. Watch with: $0 console --name $NAME"
	echo "Then run: $0 wait-ready --name $NAME"
}

wait_ready() {
	local deadline=$((SECONDS + 5400))
	until ssh_guest 'Test-Path C:\Windows\Temp\alreadyon-dev-vm-ready.txt' 2>/dev/null | grep -q True; do
		((SECONDS < deadline)) || { echo "timed out waiting for $NAME provisioning" >&2; exit 1; }
		# virt-install's install phase powers off on Setup's first reboot;
		# the persistent definition then boots from the new disk.
		if [[ "$(lv domstate "$NAME" 2>/dev/null)" == "shut off" ]]; then
			lv start "$NAME" >/dev/null
		fi
		sleep 30
	done
	# Detach installer media so later reboots cannot restart Windows Setup.
	local target
	for target in $(lv domblklist "$NAME" --details | awk '$2 == "cdrom" { print $3 }'); do
		lv change-media "$NAME" "$target" --eject --config --live >/dev/null 2>&1 || true
	done
	sudo rm -f "$BOOT_DIR/$NAME-unattend.iso" "$BOOT_DIR/$NAME-windows.iso"
	rm -f "$(state_dir)/unattend.iso"
	echo "$NAME is ready at $(guest_ip)"
}

command=${1:-}
[[ -n "$command" ]] && shift
args=()
while (($#)); do
	case "$1" in
	--name) NAME=$2; shift 2 ;;
	*) args+=("$1"); shift ;;
	esac
done
set -- "${args[@]+"${args[@]}"}"

case "$command" in
create) create "$@" ;;
wait-ready) wait_ready ;;
ip) guest_ip ;;
ssh) ssh_guest "$@" ;;
deploy) deploy "$@" ;;
start | stop) dev_server -Action "$command" ;;
logs) dev_server -Action logs -Tail "${1:-100}" ;;
seed) dev_server -Action seed ;;
console) exec "${PRIV[@]}" virt-viewer --connect "$CONNECT" "$NAME" ;;
status) lv domstate "$NAME" ;;
*) usage; [[ -z "$command" || "$command" == -h || "$command" == --help ]] ;;
esac
