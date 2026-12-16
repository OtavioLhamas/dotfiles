# Pop!_OS 26 golden — manual bake recipe

`test/images/golden/pop-26.qcow2` (planned) is the VM-lane golden for a
future `pop-26` image in `test/matrix.yaml` (`type: manual-recipe`). Same
model as the CachyOS golden: Pop!_OS ships a GUI installer with no unattended
path, so the disk is installed by hand once and only refreshed afterwards.

No scenarios are wired yet — the matrix entry below is registered at first
bake; `setup-Pop!_OS.yaml` role variants already exist (e.g. rsync), so the
golden is worth having before the scenarios.

The CLI flow is the same as CachyOS (`test/images/recipes/cachyos.md` stays
the reference narrative):

```bash
# 1. add the matrix image entry (below), then — one command runs the whole
#    bake: installer GUI, relaunch with the post-install media attached,
#    loader verification, and registration once the guest powers off:
./test/run.sh images install-interactive --recipe pop-26
#    ...the only manual steps are inside the GUI (installer, then in the
#    guest terminal):
#      sudo mount -t iso9660 /dev/sr0 /mnt
#      sudo bash /mnt/post-install.sh "$(cat /mnt/id_ed25519.pub)"
#      sudo systemctl poweroff
# 2. (only if the auto-register was refused — e.g. a missing fallback
#    loader you then fixed by hand:)
./test/run.sh images register <workdir>/disk.qcow2 pop-26
```

## Matrix entry (add at first bake)

```yaml
  pop-26:
    type: manual-recipe
    os: linux
    distro: pop
    lane: vm
    smp: 2
    memory: 6144
    disk: 40G
    iso_env: DOTFILES_TEST_POP_ISO
    # Pin the exact build at bake time: the URL carries a build number that
    # moves (8 at the time of writing). Generic vs NVIDIA below.
    iso_url: https://iso.pop-os.org/26.04/amd64/generic/8/pop-os_26.04_amd64_generic_8.iso
    sha256: 3588f8339cd8f7ffa7e96dc00ddea8084f0145508a040d7f96f5f5acdf59dd97
```

The harness never auto-downloads; the URL is provenance so the sha256 can be
re-checked. Verify the sum against the official download page at bake time —
do not trust this file's copy blindly.

## ISO variant (pick per test host)

| image | when | published sha256 (26.04 build 8, at writing time) |
|---|---|---|
| generic (`.../generic/8/pop-os_26.04_amd64_generic_8.iso`) | Intel/AMD graphics, or NVIDIA GTX 10 series and older | `3588f8339cd8f7ffa7e96dc00ddea8084f0145508a040d7f96f5f5acdf59dd97` |
| NVIDIA (`.../nvidia/8/pop-os_26.04_amd64_nvidia_8.iso`) | NVIDIA GTX 16 series or newer | `ebbaf2d323c8fe49298d326840630ae58f4b52fe2b4d89fc6a94620b6c9f2171` |

For a headless QEMU test host, the **generic** image is almost always right
(virtio-gpu; no proprietary driver needed). ARM variants exist but are out
of scope for the x86_64 lane.

## Installer steps (the GUI window)

Pop's installer (not Calamares):

1. **Clean Install** (erases the target disk — the fresh qcow2).
2. Language / locale / keyboard as usual.
3. **Do not enable disk encryption** — the golden must boot unattended.
4. Default partitioning.
5. Create a normal admin user — only the bake operator; the harness
   `provision` account comes from `post-install.sh`.
6. Do **not** run chezmoi/bootstrap inside the golden — everything else
   arrives via provisioning.

## Post-install (from the guest console)

`test/images/recipes/post-install.sh` is distro-aware (pacman on CachyOS,
apt on Pop). On Pop it installs `qemu-guest-agent openssh-server git
build-essential`, enables sshd + the guest agent, masks sleep targets,
creates the key-only `provision` account with NOPASSWD sudo, sets the
git SSH→https rewrite, and installs the harness public key.

`install-interactive` attaches the post-install media (a data ISO with the
script + the harness key) to the relaunched system — the guest-side steps
are the 3-line mount/run/poweroff paste from the CLI block above. Delivery
cannot ride the network: a fresh install has no sshd, ufw hole, harness
key, or NOPASSWD until the script itself creates them.

`ufw` does not ship enabled-by-default the way the CachyOS recipe assumes;
the script guards that — sshd is reachable either way in user-mode QEMU
networking.

## Before registering — fallback-loader check

The lane boots every run with a **fresh OVMF vars copy**, which requires the
installed ESP to carry the UEFI fallback loader path. Check before
registering:

```bash
ls /boot/efi/EFI/boot/bootx64.efi   # FAT is case-insensitive: EFI/BOOT/BOOTX64.EFI is the same file
```

If Pop's installer did not create it, copy the bootloader binary there
first (the CachyOS recipe records why: without the fallback path, a fresh
vars copy cannot find the boot entry and the golden will not boot
headlessly). Verify with one headless boot + SSH forward before promoting.

## Register + refresh

Identical to CachyOS:

- `./test/run.sh images register <disk> pop-26 --from-iso pop-os_26.04_amd64_generic_8.iso`
  promotes the disk and records the provenance in `matrix.yaml`.
- Refresh is headless: boot a converted copy, `sudo apt full-upgrade`, power
  off, promote. Same cadence rule of thumb (monthly, before campaigns).

## Notes

- Never commit the disk or the ISO (both gitignored locations:
  `test/images/golden/`, `test/run/`).
- One lane run at a time; pick an arbitrary free 23xx port for interactive
  sessions (22xx belongs to the user's personal VM forwards).
