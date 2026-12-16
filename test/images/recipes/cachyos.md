# CachyOS golden (`cachyos-minimal`) — manual bake & refresh recipe

`test/images/golden/cachyos-minimal.qcow2` is the VM-lane golden for the
`cachyos-minimal` image in `test/matrix.yaml` (`type: manual-recipe`), used by
the `cachyos-desktop-dev`, `cachyos-server`, and `cachyos-gnome-wayland`
scenarios. It is a gitignored cache — never commit the disk.

`manual-recipe` means there is no url/sha to pin, so `images pull` and
`images bake` intentionally skip this image; only `images list`,
`doctor-host`, and the runner's golden lookup see it. It is manual because
CachyOS ships a Calamares GUI ISO with no unattended install path: the disk
is installed by hand once, then only refreshed.

ISO provenance is recorded per bake in `test/matrix.yaml` (`golden_from` +
the `sha256` pin, verified before the installer boots).

Host prerequisites (all reported by `./test/run.sh doctor-host`):
`qemu-system-x86_64`, `qemu-img`, `/dev/kvm`, and an OVMF pair. On this host
the firmware is `/usr/share/OVMF/OVMF_CODE_4M.fd` (read-only, pflash unit 0)
and the NVRAM template is `/usr/share/OVMF/OVMF_VARS_4M.fd`. Always boot with
a **copy** of the VARS template on pflash unit 1 — never point QEMU at the
system file directly.

The harness talks to VMs only over SSH, with `test/run/keys/id_ed25519`
(public key `test/run/keys/id_ed25519.pub`). The cloud-init seed is ignored
by this image (no cloud-init on it), which is why sshd, the `provision`
user, and the harness key live in the golden instead of arriving via seed.

## First bake (one-time, needs a GUI window)

> **CLI equivalents:** the whole bake is
> `./test/run.sh images install-interactive --recipe cachyos-minimal` — it
> verifies the sha256 pin, creates the disk + private vars copy, boots the
> installer GUI (steps 2-4), relaunches the installed system with the
> post-install media attached (steps 5-7 are then the 3-line mount/run/
> poweroff paste in the guest), verifies the fallback loader offline, and
> registers the golden + provenance (step 9) once the guest powers off.
> `./test/run.sh images register <disk> cachyos-minimal` remains the manual
> finish when the auto-register was refused. The full narrative below is
> the reference — the CLI reproduces it exactly.

1. Verify the ISO (adjust the path to wherever it lives):

   ```bash
   sha256sum /path/to/cachyos-desktop-linux-260809.iso
   # 959f6577f45e25ee9fd8c220fd221b08e4ea79412c7315c0f922dd6d86d5e33c
   ```

2. Create the workdir, the disk, and a private copy of the OVMF vars
   template:

   ```bash
   mkdir -p test/run/vm/cachyos-bake
   qemu-img create -f qcow2 test/run/vm/cachyos-bake/disk.qcow2 40G
   cp /usr/share/OVMF/OVMF_VARS_4M.fd test/run/vm/cachyos-bake/vars.fd
   ```

3. Boot the installer (opens a GUI window):

   ```
   qemu-system-x86_64 \
     -machine q35,accel=kvm -cpu host -smp 2 -m 4096 \
     -drive file=test/run/vm/cachyos-bake/disk.qcow2,if=virtio,format=qcow2 \
     -cdrom /path/to/cachyos-desktop-linux-260809.iso \
     -boot order=d \
     -device virtio-net-pci,netdev=n0 -netdev user,id=n0 \
     -display gtk \
     -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
     -drive if=pflash,format=raw,unit=1,file=test/run/vm/cachyos-bake/vars.fd
   ```

4. Calamares, in the GUI:

   - minimal package selection;
   - bootloader **GRUB**, not the Calamares default (Limine) — GRUB reliably
     installs the fallback loader path `EFI/boot/bootx64.efi`, which is what
     lets the golden boot across fresh OVMF vars copies;
   - create a normal admin user — this is only the bake operator; the
     harness account comes in step 6;
   - do **not** run chezmoi/bootstrap inside the golden. The post-install
     delta is small by design: everything else arrives via provisioning.

5. Reboot into the installed system: quit that QEMU instance and relaunch
   the same command with the `-cdrom` and `-boot order=d` lines removed. On
   the VM console, sanity-check the install:

   ```bash
   cat /etc/os-release                   # ID=cachyos
   ls /boot/efi/EFI/boot/bootx64.efi     # fallback loader (FAT is case-insensitive:
                                         # EFI/BOOT/BOOTX64.EFI is the same file)
   ```

   Then the one manual package plus services (git/curl/wget/openssh already
   ship with the distro):

   ```bash
   sudo pacman -Syu --needed qemu-guest-agent
   sudo systemctl enable --now sshd.service qemu-guest-agent.service
   sudo systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target
   # Port form, NOT `ufw allow sshd`: the app-profile form needs an
   # /etc/ufw/applications.d entry CachyOS may not ship, and a swallowed
   # failure leaves port 22 silently firewalled.
   sudo ufw allow 22/tcp
   ```

6. Create the `provision` user, NOPASSWD sudo, and the git rewrite (still on
   the VM console, as the admin user):

   ```bash
   sudo useradd -m -s /bin/bash -G wheel provision
   # no password is ever set for provision — useradd leaves it locked:
   # access is SSH key + NOPASSWD sudo only
   echo 'provision ALL=(ALL:ALL) NOPASSWD: ALL' | sudo tee /etc/sudoers.d/provision
   sudo chmod 440 /etc/sudoers.d/provision
   # the harness has no GitHub SSH key; rewrite git SSH URLs to anonymous https
   sudo git config --system url."https://github.com/".insteadOf git@github.com:
   ```

7. Transfer the harness public key. The host serves it; the guest fetches
   it over QEMU user networking (10.0.2.2 is the host):

   ```bash
   # host (Ctrl-C once the guest has fetched it)
   cd test/run/keys && python3 -m http.server 8000 --bind 127.0.0.1
   ```

   ```bash
   # guest
   sudo install -d -m 700 -o provision -g provision /home/provision/.ssh
   sudo curl -fsSL http://10.0.2.2:8000/id_ed25519.pub -o /home/provision/.ssh/authorized_keys
   sudo chown provision:provision /home/provision/.ssh/authorized_keys
   sudo chmod 600 /home/provision/.ssh/authorized_keys
   ```

   The `provision` account has **no password by design** — the harness key
   plus NOPASSWD sudo, nothing else.

8. Prove SSH from the host. Shut the guest down, then boot with an SSH
   forward:

   ```
   qemu-system-x86_64 \
     -machine q35,accel=kvm -cpu host -smp 2 -m 4096 \
     -drive file=test/run/vm/cachyos-bake/disk.qcow2,if=virtio,format=qcow2 \
     -device virtio-net-pci,netdev=n0 -netdev user,id=n0,hostfwd=tcp:127.0.0.1:2310-:22 \
     -display gtk \
     -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
     -drive if=pflash,format=raw,unit=1,file=test/run/vm/cachyos-bake/vars.fd
   ```

   ```bash
   ssh -p 2310 -o IdentitiesOnly=yes -i test/run/keys/id_ed25519 provision@127.0.0.1
   sudo -n true    # NOPASSWD sudo works over SSH
   ```

Port 2310 (used throughout this recipe) is an arbitrary free pick from the
harness's 2300-2399 pool — the 22xx range is reserved for personal VM
forwards (policy: AGENTS.md). Any unused 23xx port works
while no lane run is active.

9. Seal the golden. From the SSH session:

   ```bash
   sudo systemctl poweroff
   ```

   Then, on the host:

   ```bash
   mv test/run/vm/cachyos-bake/disk.qcow2 test/images/golden/cachyos-minimal.qcow2
   ```

   Promotion is a plain `mv` — the bake worked on its own disk, never an
   overlay of the golden, so the golden is never at risk mid-operation.

## Refresh (no installer, fully headless — the routine operation)

A full re-bake via the CLI is the occasional path; the refresh flow below is
the routine operation for keeping a golden current between re-bakes.
Deliberately **without** rsync — a bare golden
is the substrate; the lane's fresh-run tree sync is the tar-pipe (rsync's
installation is Home Manager's, validated by apply; `target_vm_sync` probes
the guest and upgrades to rsync only on kept `--reuse` trees).

CachyOS rolls: refreshing is what keeps applies cheap and safe (see "When
to refresh").

1. Copy, never overlay-on-golden — a converted copy makes promotion a plain
   `mv` and leaves the golden untouched until then:

   ```bash
   qemu-img convert -O qcow2 test/images/golden/cachyos-minimal.qcow2 test/run/vm/cachyos-refresh.qcow2
   cp /usr/share/OVMF/OVMF_VARS_4M.fd test/run/vm/cachyos-refresh-vars.fd
   ```

2. Boot the copy headless — same QEMU line, with the SSH forward, no
   display, serial to a log, and the fresh vars copy on unit 1:

   ```
   qemu-system-x86_64 \
     -machine q35,accel=kvm -cpu host -smp 2 -m 4096 \
     -drive file=test/run/vm/cachyos-refresh.qcow2,if=virtio,format=qcow2 \
     -device virtio-net-pci,netdev=n0 -netdev user,id=n0,hostfwd=tcp:127.0.0.1:2310-:22 \
     -display none -serial file:test/run/vm/cachyos-refresh-serial.log \
     -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
     -drive if=pflash,format=raw,unit=1,file=test/run/vm/cachyos-refresh-vars.fd
   ```

3. Upgrade and power off:

   ```bash
   ssh -p 2310 -o IdentitiesOnly=yes -i test/run/keys/id_ed25519 provision@127.0.0.1
   sudo pacman -Syu    # if keyring churn aborts the first pass, run it once more
   sudo systemctl poweroff
   ```

   (No rsync here on purpose: the golden stays bare — the lane's tree sync
   probes the guest and uses the tar-pipe on fresh runs; rsync's install is
   Home Manager's, validated by apply.)

   The poweroff is what seals the fix: the on-disk kernel now matches the
   fresh userland, and the next boot (a test run) runs the new kernel.

4. Promote:

   ```bash
   mv test/run/vm/cachyos-refresh.qcow2 test/images/golden/cachyos-minimal.qcow2
   ```

5. Confirm with a real run. One lane at a time (AGENTS.md discipline): first
   check `pgrep -fa 'test/run.sh'` for stale runners, and only clear
   `test/run/ports/*.lock` when no live QEMU holds the port; then:

   ```bash
   ./test/run.sh run --scenario cachyos-desktop-dev --lane vm --stage apply,verify
   ```

## When to refresh (cadence)

Every fresh apply pays the `-Syu` delta: the simple-packages step runs
`pacman -Syu --needed` (Arch's no-partial-upgrade policy — correct as is,
never weaken it to `-Sy`), so golden age is paid in apply time and in the
risk of a mid-apply kernel upgrade leaving fresh userland running against
the old kernel (the failure below). Rule of thumb for this rolling distro:

- **monthly**, as routine hygiene;
- **immediately** when a cachyos apply log's "Starting full system upgrade"
  transaction includes a kernel or several hundred MiB;
- **always before a scenario campaign.**

## Failure signature: stale golden

Apply dies at `TASK [geerlingguy.docker : Ensure Docker is started and
enabled at boot.]` with `Job for docker.service failed` — AFTER a big
mid-apply `-Syu`. A large transaction can pull hundreds of packages
including **both kernels** while the VM is still running the golden's older
kernel; the freshly upgraded docker userland then fails to start against
it, and every fresh apply keeps failing with the same signature until the
golden is refreshed.

This symptom means **refresh the golden**, not "debug docker". The root
cause is golden staleness, not a repo regression; the fix is the refresh
procedure above, and the pacman command must not be weakened.

## Notes

- The golden and all bake/refresh workdirs are gitignored
  (`test/images/golden/`, `test/run/`, `test/logs/`) — never commit the disk.
- Boot works across fresh OVMF vars copies because the installed system
  boots via the fallback loader `EFI/boot/bootx64.efi` (FAT is
  case-insensitive: `EFI/BOOT/BOOTX64.EFI` is the same file). This is also
  why GRUB was chosen over Calamares' default Limine.
- The cloud-init seed is ignored by this image (no cloud-init installed) —
  the seed cannot deliver the user or the SSH key, which is why all of it
  lives in the golden.
