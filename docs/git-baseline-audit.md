# Git Baseline Audit — T1 (2026-12-17)

## 1. State at the start of T1

| Item | Value |
|---|---|
| Working directory | `G:/Dev/ProxmoxWifiEdition` (Windows NTFS, Git Bash/MSYS; visible in WSL as `/mnt/g/Dev/ProxmoxWifiEdition`) |
| Remote | `origin` → `https://github.com/MrTech59/proxmox-wifi-edition.git` |
| Checked-out branch | `helix-tw-1d1c26-t6` |
| HEAD | `2c8c65d165ee7ee84bf5f800a2a9efe68af039e3` (`Add QEMU Mac mini 2014 test VM script and verification test`) |
| Tracked files | 45, **all deleted in the working tree** (unstaged `D`, index clean) |
| Untracked / ignored files | none |
| Stashes / tags | none / none |
| Commit count (all refs) | 20 |
| Working-tree config | global `core.autocrlf=true`, `core.filemode=false` |

The deletions were not user edits: `git status --porcelain=v2` showed every entry as `1 .D N...` with identical HEAD and index OIDs, and there were no modified or untracked files. History was intact, so no work needed to be recovered from elsewhere.

### Branches and refs before T1

| Ref | Commit | Content |
|---|---|---|
| `main` / `origin/main` | `18725e7` | Initial README, LF policy, read-only Mac mini hardware audit script |
| `origin/research/proxmox-9.3-compatibility` | `f67329a` | Compatibility audit, kernel/driver analysis, installer/networking design, risk register, stale 2026-12-16 environment audit |
| `helix-tw-1d1c26-t3` | `350fc5d` | Prior run driver work: `driver/broadcom-wl` build/package/patches, `iso/inject-wl-installer.sh`, `docs/wl-driver.md` |
| `helix-tw-1d1c26-t4` | `dd50159` | Prior run installer Wi-Fi stage (`installer/wifi`) |
| `helix-tw-1d1c26-t5` | `e659d18` | Prior run persistent host networking (`host-net`) |
| `helix-tw-1d1c26-t6` (HEAD) | `2c8c65d` | Merged prior work, guest-net, simplified Wi-Fi UI, stale QEMU PowerShell test scripts |

Worktree metadata for `helix-tw-1d1c26-t3`/`t4`/`t5` referenced missing `.helix-worktrees/` directories (prunable); the branch refs themselves are intact.

## 2. Non-destructive recovery and baseline actions

No history or branch was destroyed. Specifically, no `git reset --hard`, no branch deletion, no force push, no stash manipulation and no removal of WSL scratch data was performed.

1. Confirmed all 45 working-tree deletions matched HEAD blobs, then restored them with `git restore --worktree -- .` (worktree-only; no reset).
2. Created a new branch from the existing HEAD for the restart baseline: `git switch -c restart/t1-baseline`. The previous branch and all remote refs remain unchanged.
3. Moved `driver/broadcom-wl` → `drivers/broadcom-wl` (`git mv`) and updated path references in `docs/wl-driver.md`, `host-net/README.md` and `drivers/broadcom-wl/package-deb.sh`.
4. Removed the two stale run-specific PowerShell scripts from the baseline working tree (`git rm`; they remain in history at `2c8c65d`) — see §4.
5. Brought the five research design documents from `f67329a` into `docs/` via `git restore --source=f67329a --worktree` (no branch merge; research branch untouched).
6. Added the environment audit, bootstrap/check tooling, version locks, `.gitignore`, `.gitattributes`, directory READMEs and the component test runner.
7. Fixed checkout hygiene:
   - `.gitattributes` now uses `* text=auto eol=lf`. The Windows checkout had 20 CRLF working-tree files (LF blobs) because the old attributes only covered `*.sh` and `host-net/**`; this caused the guest-net test's `^auto vmbr100$` assertion to fail with CRLF templates. All working files were normalized to LF.
   - 45 tracked files were mode `100644`; executable helpers are now marked `100755` in the index (18 files: build/check scripts, component `bin/` scripts, test scripts, driver build/package scripts, hardware audit, inject helper, dhclient hook template).
8. Committed the baseline changes on `restart/t1-baseline` (parent `2c8c65d`; 63 tracked files, 18 executable). No ISO payloads, `.deb`, `.ko`, logs or build directories are tracked; `.gitignore` excludes them.

## 3. Reusable versus discarded historical artifacts

| Artifact | Decision | Evidence / reason |
|---|---|---|
| `README.md`, `.gitattributes`, `scripts/detect-macmini-hardware.sh` (`main`) | **Reuse** | Read-only hardware audit; syntax-checked by the component runner. Hardware execution on the Mac mini remains for the physical test milestone. |
| Research design docs on `f67329a` (`compatibility-audit`, `kernel-driver-analysis`, `installer-integration-design`, `networking-design`, `risk-register`) | **Reuse as reference docs** | Authoritative prior ISO/driver analysis; carried into `docs/`. Claims are re-verified against the selected official ISO in the ISO investigation milestone. |
| `drivers/broadcom-wl/` build/package scripts and three kernel patches; `docs/wl-driver.md`; `iso/inject-wl-installer.sh` | **Reuse (static evidence from prior run)** | Prior run built `wl.ko` against PVE 9.3-1 kernel `7.0.14-30-pve` headers and packaged `pve-broadcom-sta-wl_6.30.223.271-1_amd64.deb` (SHA-256 recorded in `docs/wl-driver.md`); no Mac mini module-load evidence yet. Re-verify against the selected ISO in driver integration. |
| `installer/wifi/` (CLI/backend/UI templates + Proxmox patches) | **Reuse** | Mocked test suite passes in WSL Debian: **21 passed, 0 failed**. GUI integration against the real PVE installer is exercised by ISO/QEMU/hardware testing. |
| `host-net/` (persistent host config, firstboot, repair, DNS hook) | **Reuse** | Mocked test suite passes in WSL Debian: **68 passed, 0 failed**. |
| `guest-net/` (routed/NAT guest bridge, nft/iptables fallback, dnsmasq template) | **Reuse** | Mocked test suite passes in WSL Debian: **82 passed, 0 failed** after LF normalization (see §2.7; pre-normalization it was 81/1 solely due to CRLF template checkout). |
| `scripts/run-qemu-macmini2014-vm.ps1`, `tests/verify-qemu-macmini2014-vm.ps1` | **Discard from baseline** | Hard-coded to a previous run's artifacts (`C:\Users\Connor\AppData\Local\Temp\helix-teamwork\0aaae48d-...`), obsolete ISO path `ISO3\proxmox-wifi-iso3.iso` and its SHA-256 `47350983...`; not generic or reproducible. Retained in Git history at `2c8c65d`; the testing milestone creates a fresh QEMU/OVMF harness. |
| `docs/environment-audit-2026-12-16.md` (`f67329a`) | **Superseded** | Stale host audit that predates this restart; replaced by `docs/environment.md` and not carried into the baseline. Still available on `origin/research/proxmox-9.3-compatibility`. |
| Prior generated ISOs, manifests, logs and extracted trees under WSL Ubuntu `/home/conno/pve-build` (`proxmox-ve-wifi.iso`, `proxmox-wifi-iso2.iso`, `proxmox-wifi-iso3.iso`, `*.manifest.txt`, `*.log`, `base-sqfs`, `installer-sqfs`, `initrd`, `iso`, `proxmox-ve_9.3-1.iso.badchecksum`) | **Do not reuse as build outputs; left untouched outside repo** | Non-reproducible scratch from the earlier run; no files were deleted. The official `proxmox-ve_9.3-1.iso` file in that directory is kept on disk for the ISO investigation milestone to checksum-verify and parse; it is untracked. |
| Prior built `wl.ko` / `.deb` under WSL Ubuntu `/home/conno/pkg`, `/home/conno/pve-build/wifi`, `/home/conno/wlbuild` | **Do not track; not reused until re-verified** | Proprietary Broadcom binary artifacts. They must not be committed or redistributed without license review (`docs/risk-register.md`); regeneration from patches/scripts is the reproducible path. |

Task labels such as “T3/T4/T5/T6/T10” inside carried-forward component docs/comments refer to the earlier implementation run. Component mapping: prior-T3 → `drivers/broadcom-wl` + `iso/inject-wl-installer.sh`; prior-T4/T10 → `installer/wifi`; prior-T5 → `host-net`; prior-T6 → `guest-net`. Current restart tasks are numbered separately on the teamwork board.

## 4. Repository layout after T1

```text
.
├── build/                  # env bootstrap/check, pinned versions, ISO build pipeline home
│   ├── versions/           # debian-13.5.tsv, ubuntu-24.04.tsv
│   ├── bootstrap-build-env.sh
│   └── check-build-env.sh
├── drivers/broadcom-wl/    # wl build/package scripts + kernel patches
├── installer/wifi/         # Wi-Fi installer stage + Proxmox frontend patches
├── host-net/               # persistent host wireless networking
├── guest-net/              # routed/NAT guest networking
├── iso/                    # inject-wl-installer.sh + repackaging home
├── scripts/                # detect-macmini-hardware.sh
├── tests/                  # run-component-tests.sh
└── docs/                   # environment, audit, design/research, driver, risk docs
```

`.gitignore` excludes `*.iso`, `*.iso.sha256`, `*.manifest.*`, extracted/build directories (`proxmox-iso/`, `iso-work/`, `work/`, `out/`, `dist/`, `artifacts/`), `*.deb`, `*.ko`, `*.o`, `*.qcow2`, `*.log` and `.helix-worktrees/`. A repository scan confirms no ISO payloads, binaries or build artifacts are tracked. The only non-trivial historical blobs carried forward are the shell/Perl/patch sources listed above (largest under 19 KiB).

## 5. Verification commands run after the baseline edits

```bash
# Git hygiene
git status --short
git ls-files | grep -Ei '\.(iso|deb|ko|qcow2)$'   # expect no output
git ls-files --eol | grep -E 'w/crlf|i/crlf'      # expect no output

# On WSL Debian 13 (verified environment)
wsl.exe -d Debian -- bash -lc 'cd /mnt/g/Dev/ProxmoxWifiEdition && bash build/check-build-env.sh'
wsl.exe -d Debian -- bash -lc 'cd /mnt/g/Dev/ProxmoxWifiEdition && bash tests/run-component-tests.sh'
```

Results: `check-build-env.sh` → 94 passed / 0 failed; component suites → wifi 21/0, host-net 68/0, guest-net 82/0, all shell scripts pass `bash -n`; bootstrap re-run on Debian → “All 50 locked packages are already satisfied” exit 0.
