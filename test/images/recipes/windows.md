# Windows 11 golden (`windows-11`) — bake & refresh recipe

`test/images/golden/windows-11.qcow2` is the Windows-lane golden for the
`windows-11` image in `test/matrix.yaml` (`type: windows-baked`), used by the
`win11-full` scenario. It is a gitignored cache — never commit the disk
(`DOTFILES_TEST_GOLDEN_DIR` relocates it when `/` is tight).

`windows-baked` means there is no url/sha to pin: the ISO is licensed and
user-supplied via `DOTFILES_TEST_WINDOWS_ISO`, so `images pull` skips this
image and the golden is produced by `./test/run.sh images bake windows-11` —
a fully unattended Windows Setup under headless QEMU followed by
`provision.ps1` on first logon. Re-bake is the same command. The golden
exists so the lane can run the real `bootstrap.ps1` → chezmoi → DSC/Ansible
flow against a realistic Windows 11 machine without replaying Setup on every
test run. Baking is expensive (~20–40+ min), so the golden carries only what
is hard or slow to obtain at test time; everything else is applied on top by
the normal provisioning flow (see "What is baked vs applied at runtime").

## Host prerequisites

All reported by `./test/run.sh doctor-host` (its "lane: vm / windows" and
"Windows bake inputs" sections); the bake re-checks them and aborts early:

- `qemu-system-x86_64`, `qemu-img`, `/dev/kvm`, and an OVMF firmware pair —
  Secure Boot is off for the bake, a plain code/vars pair is enough.
- `swtpm` — Windows 11 Setup wants a TPM; the bake runs one as TPM 2.0
  (`tpm-tis`), fully detached via `setsid`, with state/socket under the
  private temp root (default `/tmp/opencode`).
- `python3`, `iconv`, `base64` — render the answer file and probe over SSH.
- `sfdisk` + `mkfs.vfat` + `mcopy`/`mdir` (**mtools**) — assemble the
  unattended USB image without mounting it.
- Host sizing: the bake VM uses the `windows-11` entry from `test/matrix.yaml`
  (4 vCPU, 8192 MB RAM, 96G sparse disk).

## Inputs

Two inputs, never committed (licensing + secrets).

### `DOTFILES_TEST_WINDOWS_ISO`

A local, licensed Windows 11 ISO — licensing is why the harness never
auto-downloads it (env-based input, no `iso_url`, no sha pin). Point it
wherever the ISO lives:

```bash
export DOTFILES_TEST_WINDOWS_ISO=/mnt/ssd2/iso/Win11_25H2_BrazilianPortuguese_x64_v2.iso
```

(`images bake windows-11 --iso <path>` also works.) The harness does not
verify the ISO; since a failed bake costs most of an hour, optionally record
its sha256 yourself before starting:

```bash
sha256sum "$DOTFILES_TEST_WINDOWS_ISO"
```

The edition installed is chosen by image name — `Windows 11 Pro` by default
(override: `DOTFILES_TEST_WINDOWS_IMAGE_NAME`, or the matrix `image_name`).

### `DOTFILES_TEST_BECOME_FILE` — the test password

One password, needed twice, which is why it is a file rather than a flag:

1. **Bake**: `prepare-unattend.py` injects it into the *ignored build media*
   as the `provision` account password (the answer file's `LocalAccount` and
   `AutoLogon` entries). The tracked source answer file stays sanitized; only
   the rendered copy under `test/images/windows/build/<id>/` ever carries it.
2. **Verify**: the lane's verify stage reuses it — the blocking Windows
   Ansible roles become to the VM via `runas` with this password.

Create it without echoing the secret into your shell history:

```bash
read -rsp 'Windows test VM password: ' pw; printf '\n'
(umask 077; printf '%s\n' "$pw" > "$HOME/.config/dotfiles-test/windows-password")
unset pw
chmod 600 "$HOME/.config/dotfiles-test/windows-password"
export DOTFILES_TEST_BECOME_FILE="$HOME/.config/dotfiles-test/windows-password"
```

The bake enforces (aborting otherwise): the file holds one non-empty line; it
is owned by the current user with no group/other permission bits (mode 600 is
the canonical form and what `doctor-host` checks); and the password itself
must meet Windows local-account complexity requirements — Setup creates the
`provision` account with it, and a rejected password fails the whole
unattended install.

The rendered answer file and USB image contain this password. The build dir
(`test/images/windows/build/`) is gitignored **and wiped on every exit path,
including signals** — `build.sh`'s EXIT/INT/TERM traps plus the bake's own
RETURN-trap cleanup — so password-bearing media never survive a completed or
failed bake.

## The bake

```bash
./test/run.sh images bake windows-11
# 2333 held by a kept lane VM? move the bake (must stay in 2300-2399):
DOTFILES_TEST_WINDOWS_PORT=2340 ./test/run.sh images bake windows-11
```

One lane at a time (AGENTS.md discipline): check `pgrep -fa 'test/run.sh'`
for stale runners first. End to end:

1. **Render** — `prepare-unattend.py` reads the tracked, sanitized
   `test/images/windows/autounattend/autounattend.xml` (adapted from the
   operator's unattended XML: pt-BR locale, Win11 hardware-requirement-check
   bypass registry keys) and the `provision.ps1` template, then writes the
   real ones into the ignored build media: wipe disk 0, EFI 300 MB + MSR
   16 MB + one NTFS primary as `C:`, edition by image name, OOBE screens
   hidden, local `provision` Administrators account, `AutoLogon
   LogonCount=9999`, a `FirstLogonCommands` entry that finds the media by
   volume label (`DOTFILES`) and runs `provision.ps1`, and the harness
   public key spliced into `provision.ps1`. The renderer has a regression
   test (`test/test_windows_unattend.py`, part of the lint stage).

2. **Unattended USB assembly** — Windows Setup only mounts *partitioned
   removable* media. The builder creates a 64M image with an MBR and one
   FAT32 partition at 1 MiB (`sfdisk` + `dd`), labels it `DOTFILES`
   (`mkfs.vfat -F 32`), and `mcopy`s `autounattend.xml` + `provision.ps1`
   into it (verified with `mdir`). A bare FAT filesystem ("superfloppy")
   would appear as an unpartitioned disk and the answer file would never be
   seen.

3. **Headless QEMU install** — `pc`/KVM machine, IDE disk + `e1000` NIC
   (WinPE ships native drivers for both — no virtio-win needed), TPM 2.0 via
   `swtpm` (`tpm-tis`), OVMF with Secure Boot off, the licensed ISO as IDE
   CD-ROM, and the USB attached as `usb-storage,removable=on` (Setup only
   auto-searches removable media for `autounattend.xml`). SSH is forwarded
   on the lane port. A `sendkey spc` through the QEMU monitor answers Setup's
   "Press any key to boot from CD/DVD" prompt, and the guest screen is
   captured every two minutes (Setup draws to the display, not the serial
   port). Unattended Setup takes ~20–40+ min; each harness wait is capped at
   90 min (`WINDOWS_BAKE_TIMEOUT`, default 5400 s).

4. **First-logon `provision.ps1`** (retries transient winget/Store hiccups
   up to 5×, 20 s apart):

   - OpenSSH client + server capabilities; `administrators_authorized_keys`
     written with the harness key and locked-down ACLs (Administrators +
     SYSTEM only); `sshd_config` seeded from the shipped `sshd_config_default`
     when the capability installs binaries without a config; sshd on
     **Automatic** and started; the inbound firewall rule forced to **all
     profiles** (the capability may install it Private-only while QEMU's
     user-mode network is classified Public — local self-connections bypass
     the profile check, so sshd looks healthy while the host cannot
     connect).
   - `winget configure --enable` — retained provisionally; VALIDATION.md
     tracks the pending decision to drop it at a future dedicated bake.
   - PowerShell DSC v3 (`dsc` CLI) from the Store package
     `DesiredStateConfiguration` (`9NVTPZWRC6KQ`) — mirroring the production
     prerequisite hook.
   - Python 3.12 (winget, machine scope).
   - PowerShell 7 (`pwsh` 7.6.8) from the official pinned GitHub zip —
     winget's `Microsoft.PowerShell` fails on this image (`0x80070002`) and
     chezmoi's `read-source-state` hook runs through `pwsh`.
   - LocalMachine execution policy Unrestricted, and Windows Update services
     (`wuauserv`, `UsoSvc`) disabled — golden-stability knobs (best-effort:
     `UsoSvc` is protected on some builds).
   - `C:\provision-done` on success. On any failure the transcript
     (`C:\provision.log`) plus `C:\provision-failed.txt` are written and the
     guest powers off immediately, so a broken bake fails in minutes instead
     of waiting out the SSH timeout.

5. **Post-bake checks over SSH** — `C:\provision-done` exists, `net session`
   proves the SSH token is elevated, sshd is `Auto`, Python 3.12 and `pwsh`
   are present, and the firewall rule covers all profiles. Then a clean
   `Stop-Computer -Force`, and the installed disk is promoted:
   `qemu-img convert` → `test/images/golden/windows-11.qcow2` (mode 600).
   Promotion works on the bake's own overlay — an existing golden is never
   modified mid-bake; a failed bake keeps the VM state (disk with
   `C:\provision-failed.txt`/`C:\provision.log`, OVMF vars, swtpm logs) under
   `test/run/vm/bake-windows-11-<id>/` for inspection.

## What is baked vs applied at runtime

**What the golden ships** (all from `provision.ps1`):

- Windows 11 Pro 25H2, unattended-installed from your licensed ISO with the
  adapted answer file — nothing private is committed, rendered media stays in
  the gitignored build directory and is wiped on exit.
- **Automatic logon** for the `provision` administrator account
  (`LogonCount=9999`): every boot of the golden lands on an attached
  interactive console session — this is what gives AppXSVC a user session to
  register Store-MSIX packages against. Autologon does **not** make SSH
  sessions interactive (`SESSIONNAME` stays empty over SSH).
- OpenSSH Server (Windows capability) with the harness key installed, sshd on
  Automatic, and an all-profiles inbound firewall rule.
- PowerShell DSC v3 (`dsc` CLI, Store package `DesiredStateConfiguration`)
  and Python 3.12 (winget, machine scope).
- PowerShell 7 (`pwsh` 7.6.8) seeded from the official GitHub release zip —
  pinned, no Store involvement.
- Windows Update services disabled and LocalMachine execution policy
  Unrestricted (golden stability knobs).

**What is deliberately NOT baked: Store/MSIX apps.** Any winget package whose
installer type is `msix` fails to deploy from a headless or SSH session with
`0x80073d19` ("user was disconnected"): AppXSVC performs per-user
registration and needs an attached interactive user session — elevation does
not help, and SSH sessions never count as interactive. The golden therefore
ships no Store app content beyond what Windows itself includes, and Store-MSIX
packages are applied like everything else: through the normal provisioning
flow on the running machine. Terminal, for example, is a Windows-inbox
Store app on 25H2 — it was never `provision.ps1`-installed.

**How the apply flow treats installers that need special contexts.** All of
the former "fragile" packages (Discord, Bitwarden, Spotify, PowerToys, VS
Community, Windows Terminal) install cleanly from the headless elevated SSH
token since the autologon golden (VM-proven package by package) — they are
plain default-path wrappers now. The one exception is Spotify,
whose manifest is `elevationProhibited`: winget refuses ANY admin context,
permanently. Its entry carries `console: <reason>` and renders LAST: the
wrapper delegates to a one-shot scheduled task (Interactive logon type,
Limited run level) that runs winget **unelevated in the console session**
(the golden's autologon session; on a real machine, the logged-on user),
waits, and unregisters. A failed delegation never blocks the rest of the
document (`dsc config set` aborts at the first failing resource, so console
entries render last by construction).

## Where the evidence lands

- `test/logs/bake-windows-11-<id>/` — `bake.log` (full harness output),
  `serial.log`, and `screens/` (a guest screenshot every two minutes, up to
  45; a `screen-timeout` capture when a wait fails).
- The golden at `test/images/golden/windows-11.qcow2` — gitignored;
  `DOTFILES_TEST_GOLDEN_DIR` overrides the location.
- Bake VM state (overlay + OVMF vars + swtpm logs) under
  `test/run/vm/bake-windows-11-<id>/` (`DOTFILES_TEST_VM_DIR` overrides) —
  kept after a failed bake, removed after a successful promotion.

## Verifying the golden

A bake is only proven by a lane run (`doctor-host` merely reports inputs).
One lane at a time; then:

```bash
./test/run.sh run --scenario win11-full --stage doctor   # fast
./test/run.sh run --scenario win11-full --stage all      # heavy
```

`doctor` boots the golden and checks over SSH that sshd is running with
Automatic startup, `dsc` answers, and winget is functional (chezmoi itself is
expected to be "not installed yet" on a fresh golden) — a green doctor run
proves the golden is lane-usable within minutes. `--stage all` is the full
proof: the real `bootstrap.ps1` → chezmoi → DSC documents → blocking Windows
Ansible roles (`runas` with the become password).

## Refresh cadence & key rotation

Re-bake with the same command when:

- a **major Windows 11 bump** should be reflected in the lane (supply the
  new licensed ISO; Setup does the rest);
- the **recipe changes** — answer-file renderer, `provision.ps1`, or bake
  tooling changes that belong in the golden;
- the **harness keypair rotates or is deleted**: the golden bakes the harness
  public key in (`test/run/keys/id_ed25519.pub`). Keep the same key under
  `test/run/keys/` or re-bake the golden — otherwise the lane reaches the
  golden but key auth fails.

The next dedicated re-bake is also the moment to settle the pending
`winget configure --enable` drop (VALIDATION.md tracks it): remove it from
`provision.ps1` then, and record the bake log.

## Troubleshooting

- **`provision.ps1` failed** → the guest wrote `C:\provision-failed.txt` (the
  error) and `C:\provision.log` (full transcript) and powered off fast; both
  files are on the kept disk under `test/run/vm/bake-windows-11-<id>/`.
- **Setup stalled or timed out** → Setup draws to the display, not the serial
  port: look at `test/logs/bake-windows-11-<id>/screens/` and the
  `screen-timeout` capture to see the exact dialog it stopped on. On "Windows
  could not complete the installation", `Shift+F10` on the VM console opens a
  prompt — `C:\Windows\Panther\UnattendGC\setuperr.log` names the offending
  setting and its pass; `C:\Windows\Panther\unattend.xml` is the cached copy
  Setup actually applied.
- **Recurring bake gotchas** (each one-liner below cost a full failed bake
  to find):
  - `removable=on` on the USB device — QEMU's `usb-storage` defaults to a
    fixed disk and Setup only auto-searches removable media, so the answer
    file was silently ignored and Setup stalled on its language page forever.
  - partition table on the USB image — a bare FAT "superfloppy" is never
    mounted as a volume; the builder writes an MBR + one FAT32 partition.
  - `FirstLogonCommands` must not use `WillReboot` — that element belongs to
    `RunSynchronousCommand`; including it made `oobeldr.exe` reject the
    answer file and OOBE fail with "could not complete the installation".
  - `sshd_config` seeding — the OpenSSH capability can install binaries
    without a ProgramData config, and sshd then never starts; it is seeded
    from `sshd_config_default` (which carries the active
    `Match Group administrators` block).
  - Private-vs-Public firewall rule — the capability can scope the rule to
    the Private profile while QEMU user networking is Public, and local
    self-connections bypass the profile check (sshd looked healthy while the
    host could not connect); the rule is forced to all profiles and
    re-verified.
  - autologon `LogonCount` — `LogonCount=1` was consumed by the OOBE first
    logon during the bake, leaving every later boot with zero interactive
    sessions (the root cause of the Store-MSIX `0x80073d19` class); the
    renderer writes `9999` and its regression test asserts `Enabled=true` +
    `LogonCount>1`.

## CI note (planned)

On the self-hosted GitHub Actions runner (planned, not yet
implemented), the multi-GB and secret state lives in **persistent host paths
outside the checkout**, wired through the same env vars:
`DOTFILES_TEST_GOLDEN_DIR`, `DOTFILES_TEST_VM_DIR`,
`DOTFILES_TEST_WINDOWS_ISO`, `DOTFILES_TEST_BECOME_FILE` (example layout
`/var/lib/dotfiles-test/...`). The runner's checkout is wiped per job, so the
golden must live in the persistent golden dir, and the harness-keypair
question (a persistent key dir vs re-baking under the runner's key) is an
explicit open item. Windows tiers are `workflow_dispatch`-only on
`[self-hosted, qemu-host]`.
