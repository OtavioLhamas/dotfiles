#!/usr/bin/env bash
# post-install.sh — guest-side post-install for manual-recipe goldens
# (CachyOS = pacman, Pop!_OS = apt). Automates the steps after the GUI
# install so the disk becomes a lane golden: services (it enables sshd and
# opens ufw itself), the harness account, the git rewrite, and the harness
# public key.
#
# PRIMARY: delivered on the post-install media built by
# `./test/run.sh images install-interactive --recipe <key>`. After Calamares,
# the runner relaunches the installed system with the ISO attached; in the
# guest, log into the desktop and paste (NO arguments — the script finds and
# validates the key on the media itself):
#
#   sudo mount -t iso9660 "$(findfs LABEL=POSTINSTALL)" /mnt
#   sudo bash /mnt/post-install.sh
#   sudo systemctl poweroff
#
# (no network, no ssh password, no pre-enabled sshd/ufw — the script creates
# every automation channel itself; when the guest powers off, the runner
# verifies the loader and registers the golden).
#
# Re-runs over SSH are for ALREADY-provisioned disks only (e.g. after a
# golden refresh, where provision + NOPASSWD exist):
#
#   ssh -p <port> provision@127.0.0.1 'sudo bash /mnt/post-install.sh' \
#       < /dev/null    # (the script lives on the media, mounted or copied)
#
# Idempotent: safe to re-run. Reference narrative:
# test/images/recipes/<distro>.md ("First bake", steps 5-7).
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
    echo "post-install.sh must run as root: sudo bash $0" >&2
    exit 1
fi
PUBKEY_FILE="${1:-}"
# The harness public key comes from a FILE, never from an argument: the
# post-install media carries id_ed25519.pub right next to this script.
# (Passing the key CONTENT as $1 is fragile — one quoting slip word-splits
# it and authorized_keys ends up as just "ssh-ed25519".) Auto-detect:
# script's own directory, then common mounts.
if [ -z "$PUBKEY_FILE" ]; then
    for cand in "$(cd "$(dirname "$0")" && pwd)/id_ed25519.pub" /mnt/id_ed25519.pub /run/media/*/id_ed25519.pub; do
        if [ -f "$cand" ]; then PUBKEY_FILE="$cand"; break; fi
    done
fi
if [ -z "$PUBKEY_FILE" ] || [ ! -f "$PUBKEY_FILE" ]; then
    echo "post-install.sh: harness public key file not found (pass its path, or mount the post-install media)" >&2
    exit 1
fi
ssh-keygen -lf "$PUBKEY_FILE" >/dev/null 2>&1 || {
    echo "post-install.sh: $PUBKEY_FILE is not a valid public key file — refusing to install it" >&2
    exit 1
}
PUBKEY="$(cat "$PUBKEY_FILE")"

echo "--- detect package manager ---"
if command -v pacman >/dev/null 2>&1; then
    PKG="pacman"
    echo "package manager: pacman (Arch-family)"
elif command -v apt-get >/dev/null 2>&1; then
    PKG="apt"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    echo "package manager: apt (Debian-family)"
else
    echo "unsupported distro: need pacman or apt" >&2
    exit 1
fi

echo "--- one manual package set + services ---"
if [ "$PKG" = "pacman" ]; then
    pacman -S --needed --noconfirm qemu-guest-agent base-devel
    systemctl enable --now sshd.service
else
    apt-get install -y qemu-guest-agent openssh-server git build-essential
    systemctl enable --now ssh.service
fi
# The guest agent is device-dependent (virtio-serial port org.qemu.guest_agent.0):
# enable it, but do NOT `--now` — the bake VM may not provide the channel and
# a timed-out start would abort the script under `set -e`. It starts at lane
# boot when the channel exists, or times out harmlessly there (nothing in
# the lane consumes the agent).
systemctl enable qemu-guest-agent.service
# The golden never sleeps (headless test runs); restore with
# `systemctl unmask` if you repurpose the machine.
systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target
# (Pop ships no ufw-by-default; CachyOS does. Guarded either way — user-mode
# QEMU networking reaches sshd regardless, but keep the firewall rule where
# the firewall exists. Port form, NOT the app-profile form: `ufw allow sshd`
# needs an /etc/ufw/applications.d profile that CachyOS may not ship, and the
# `|| true` would swallow the failure into a silently firewalled port 22.)
if command -v ufw >/dev/null 2>&1; then ufw allow 22/tcp || true; fi

echo "--- harness account: provision (no password; SSH key + NOPASSWD sudo) ---"
if ! id provision >/dev/null 2>&1; then
    useradd -m -s /bin/bash provision
    if [ "$PKG" = "apt" ]; then usermod -aG sudo provision; else usermod -aG wheel provision; fi
fi
# The account stays password-locked; access is key + NOPASSWD only.
install -d -m 440 /etc/sudoers.d
printf 'provision ALL=(ALL:ALL) NOPASSWD: ALL\n' > /etc/sudoers.d/provision
chmod 440 /etc/sudoers.d/provision

echo "--- git SSH->https rewrite (the harness has no GitHub SSH key) ---"
git config --system url."https://github.com/".insteadOf git@github.com:

echo "--- harness public key ---"
install -d -m 700 -o provision -g provision /home/provision/.ssh
printf '%s\n' "$PUBKEY" > /home/provision/.ssh/authorized_keys
chown provision:provision /home/provision/.ssh/authorized_keys
chmod 600 /home/provision/.ssh/authorized_keys

echo "--- sanity ---"
getent passwd provision
if command -v sshd >/dev/null 2>&1; then sshd -t; fi
echo "post-install OK — power off with 'systemctl poweroff'."
echo "The install-interactive runner then verifies the loader and registers the golden;"
echo "manual finish (only if auto-register was refused): ./test/run.sh images register <disk.qcow2> <image-key>"

