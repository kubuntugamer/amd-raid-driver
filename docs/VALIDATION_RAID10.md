# RAID 10 Hardware Validation Runbook

This is the checklist that turns the RAID 10 row from **"Feature-complete —
validation pending"** into **"Baseline — stable."** Nothing here runs on a
development laptop: it is executed on the **array box** (the machine with the
`1022:B000` controller and a firmware-created RAID 10 array). The QEMU rig and
CI exercise the same paths on GitHub's runners, not locally.

Work top to bottom. Steps 1 and 2 are **destructive** — run them against a
scratch array or a scratch partition (`/dev/rcraid0pN`), never against a disk
holding anything you care about.

**Status 2026-12-03 — deferred.** The array box's array is a live RAID 0 with
real data on it, so it will not be re-created to obtain a firmware-written
RAID 10, and the destructive half of this runbook is not scheduled. Do not ask
for this run, or list it as the next step, to unblock a doc or issue: the
README/STATUS wording already reports RAID 10 as unvalidated on firmware
metadata and stays that way until someone runs this on a scratch array or spare
members. The read-only checks (step 0, and step 1 option (a) on an existing
array) remain free to run.

If you have a `1022:B000` box, a spare array and the time, this runbook is
written to be run by you: paste the full output of the steps you complete (and
the `PAIRING = …` line from step 1) into an issue and the results table gets
the rows. Nothing on this end is waiting to run it first.

## Status 2026-11-13 — what has run, and what has not

Two **driver-written** RAID 10 fixtures have exercised the data path on the
array box: `rcstamp --level raid10` over four members (it found the read-copy
bug, and after the fix the write/readback, reload, discard and mke2fs battery
passed) and a 2×2, 8 TB array created through this driver's lab CREATE ioctl,
which assembled `optimal` and read back 16 MiB. Neither is
firmware-created: the metadata came from this tree.

So **steps 0–1 are still unrun** — nobody has assembled RAID 10 metadata
written by firmware or the vendor driver, and the adjacent pair convention has
not been checked on this box's NVMe path. Steps 2–6 may use a driver-stamped
array, because they exercise the same dispatch, failover, rebuild and boot
paths. The results table below records each row's fixture explicitly: a row
run on driver-written metadata is marked **driver-stamped** and does not
count toward step 1 or toward promotion in step 7.

2026-11-14: the automated pass (`validate-raid10.sh --full`) ran against such a
driver-stamped 2×2 array and is recorded below. The run was stopped part-way
through the rebuild at the operator's request — the module was unloaded, the
members returned to `nvme`, and their metadata windows zeroed — so rows 3–6
are partial or unrun, and no promotion follows from any of it.

## Fast path — one command

Most of steps 0–4 (trust gate, geometry, cache-dropped reads, one-copy
failover, rebuild) is automated by `scripts/validate-raid10.sh`, run **on the
array box**:

```
sudo ./scripts/validate-raid10.sh                          # read-only dry pass
sudo ./scripts/validate-raid10.sh --full --yes             # destructive: writes + rebuild
sudo ./scripts/validate-raid10.sh --full --no-wipe --yes   # rebuild only, data preserved
```

`--no-wipe` skips `test_write_path.sh` and its write torture, but it is not
write-free: it runs `sync`, which can flush pending cached data to the array.
It then fails one copy, reads from the survivor, resets the member and waits
for the rebuild to write that member from its partner. Use it when you cannot
erase the array; quiesce it first. It still reads across the whole device and
exercises degraded failover. (The 2026-11-14 operator run in the
results table wrote 64 MiB at logical 2 GiB while watching the rebuild; that
write was a manual step, not part of the script.) The rebuild wait auto-sizes from the device
(≈3.5 h for 4 TB at a 300 MB/s floor); override with `--timeout N`. Paste the
full output for sign-off. The fatal whole-pair boundary, the rebuild-sourcing
proof, and steps 5–6 stay manual.

## Read-only smoke test on a RAID 0 array

While the box still carries a firmware RAID 0, `scripts/hw-test-array.sh`
proves the read-only path end to end without mounting or writing anything:

```
sudo ./scripts/hw-test-array.sh --dry-run   # preconditions and metadata parse
sudo ./scripts/hw-test-array.sh             # binds read-only and compares stripes
```

It takes capacity, chunk size and element order from the committed LD record
and reads reference chunks from every member **before** unbinding `nvme`. It
then binds the members to `rcbottom` with writes disabled and checks that
logical stripe `i` equals member `i`'s bytes at its `UserDataOffset` for two
stripe rounds, reads the last 4 MiB, and proves a write is refused. A trap
restores the controllers on every exit path, then re-verifies both checksummed
metadata blocks with `scripts/qemu-test/verify-checksums.py`.

The script models **RAID 0 only** (one chunk per member per stripe round) and
refuses a record whose `FirstCount × SecondCount` is not `members × 1`. A
RAID 10 array interleaves logical stripes across mirror columns, so use
`validate-raid10.sh` there instead.

## Preconditions

- [ ] 4 (or any even number of) NVMe members in a **firmware-created RAID 10**.
- [ ] Members carry **no foreign RAID metadata** — drives previously used in a
      HighPoint / Intel / mdadm array must be initialized (RAIDXpert2
      "Initialize" or secure erase) before the AMD array is created. AMD cannot
      import foreign metadata, so going from another controller to AMD is a
      fresh, destructive create.
- [ ] OS running from a **non-array** drive (or a live USB) for the
      destructive phases.
- [ ] `make KERNELDIR=/lib/modules/$(uname -r)/build` builds clean, zero
      warnings.
- [ ] `fio` installed (`apt-get install fio` / `dnf install fio`).

## Operator surface

| What | How | Meaning |
|---|---|---|
| State | `cat /sys/block/rcraid0/rcraid/state` | `unassembled` / `failed` / `resyncing` / `degraded` / `optimal` |
| Members | `cat /sys/block/rcraid0/rcraid/members` | `N <bdf> live\|failed\|needs-resync\|resyncing`, one per slot |
| Rebuild | `cat /sys/block/rcraid0/rcraid/resync_progress` | `none`, or `memberN cur/tot pct%` |
| Fail a copy | `echo <slot> \| sudo tee /sys/block/rcraid0/rcraid/fail_member` | latch member `slot` failed (0-based) |
| Re-admit | `echo 1 \| sudo tee /sys/bus/pci/devices/<bdf>/rcraid/reset` | reset controller; member returns `needs-resync` |
| Detail | `/sys/kernel/debug/rcraid/volume` | geometry, per-member state, cursor |

`allow_degraded` is a load-time module parameter (`0444`): set it via
`modprobe rcraid allow_degraded=1` or a `modprobe.d` drop-in — it cannot be
changed at runtime.

## 0. Trust gate

- [ ] `dmesg | grep -i UNTRUSTED` is **empty**. If not, the parser vetoed the
      geometry — stop, capture the dmesg line, and treat it as a bug.

## 1. Geometry and the pair convention — do this FIRST

**Status: the pair convention is now settled.** PlaidPiper's 2026-10-07
cross-dump of an X399 SATA RAID10 (all four members read at the same
`UserDataOffset`; element 0 ≡ element 1, element 2 ≡ element 3, pairs
differ) confirms the driver's **adjacent** assumption (`{2c, 2c+1}`) on
real hardware — see [REVERSE_ENGINEERING.md](REVERSE_ENGINEERING.md)
"External corroboration: X399". Note what is reproducible: the fixtures
are metadata-only (LBA `0x5000`–`0x6000`, and they stop short of
`UserDataOffset`), so the metadata checks can be re-run from the repo,
while the pair-identity compare cannot — it rests on the reported `dd`
output.

**Scope of that confirmation: 2×2 only.** The corroborated set is
`FirstCount=2, SecondCount=2`. `rc_ld_level_from()` admits any
`FirstCount >= 2` with `SecondCount == 2` as RAID10 (`SecondCount > 2` is
rejected), and `rc_volume_phys_for_member` then pairs `{0,1}`, `{2,3}`,
`{4,5}`, … — so a 6-member 3×2 array would be assembled on the same
**unverified** adjacent assumption. No 3×2 (or 2×3) firmware creation has
been cross-dumped; the same 1 MiB per-member compare below is what would
settle it. Until then, treat a non-2×2 RAID10 as read-only/scratch. What that experiment did not cover is
this box's NVMe path, so keep the falsification below as a cheap sanity
check before trusting writes: a wrong pairing does not crash — it
mirrors to the wrong partner and reads across non-partners, i.e. silent
corruption.

- [ ] Confirm geometry: `members` count is even, `cols = members/2`, and the
      debugfs `volume` line agrees with the firmware (`FirstCount × SecondCount`).
- [ ] Falsify the pairing, either:
  - **(a) pre-existing data** — if the array already holds firmware-written
    filesystem data, read a checksummed range through `/dev/rcraid0`. A wrong
    pair map returns interleaved garbage, so a clean read is strong evidence; or
  - **(b) raw compare** — from a state where the members are **not** bound to
    `rcbottom` (live USB before load, or Windows), read a small region past each
    member's `UserDataOffset` and record which two match byte-for-byte.
- [ ] Record the observed pairing here: `PAIRING = ______________`.
      Adjacent expected → proceed. Strided → **STOP**; only the
      copy→member mapping in `rc_volume_phys_for_member` changes (`{c, c+cols}`),
      fix, rebuild, re-run from step 0.
      (Strided would contradict the X399 cross-dump — if that is what you see,
      it means SATA and NVMe firmware use different conventions; re-check
      element order vs. port order before changing anything.)

## 2. Data path

- [ ] `sudo ./test_write_path.sh --yes <target>` (destructive) passes all
      four phases on the operator-selected scratch target, for example a
      scratch partition `/dev/rcraid0pN`: fragmented buffered writes +
      `fsync`, stripe-unaligned direct writes, `mkfs.ext4` + `e2fsck -fn`,
      and a clean dmesg tripwire. The install test in step 6 needs a
      disposable whole array.
- [ ] `fsync`, FUA and `fstrim` behave (no "rejected" / "failed SC/SCT" lines).
- [ ] Reads round-robin across each pair; writes/discards reach **both** copies.

## 3. Degraded failover (per column)

- [ ] Before failing any copy, unmount every **mounted** target on the array
      and close its users. List the mounted targets with
      `lsblk -nrpo NAME,MOUNTPOINT /dev/rcraid0`, then unmount each non-empty
      mountpoint with `sudo umount <mountpoint>`. Stop if any unmount fails:
      filesystem shutdown can flush cached data and make the degraded copies
      diverge.
- [ ] If the array carries active swap (`swapon --show` lists it), disable
      it with `sudo swapoff <device>` and stop if `swapoff` fails. Then check
      every array device (`/dev/rcraid0` and each partition
      `/dev/rcraid0pN`) with `sudo fuser -vm <device>`. Clear a device only
      when it reports no processes and no `kernel` entries (verbose mode
      reports active swap as a kernel entry); any error output means stop.
      An open block device also holds the `rcraid` module and prevents unload
      recovery.
- [ ] Fail one copy of one pair:
      `echo 0 | sudo tee /sys/block/rcraid0/rcraid/fail_member`
- [ ] `state` → `degraded`; I/O keeps flowing from the survivor; `members`
      shows slot 0 `failed`.
- [ ] Fatal boundary: fail **both** copies of a pair. `state` → `failed` and
      new I/O fast-fails (the volume is unserviceable, not silently wrong).
- [ ] Recover from the fatal boundary: reload the driver **with writes
      enabled** to reassemble the array `optimal`. Stop the procedure if
      `sudo rmmod rcraid` fails: a user still holds the array. The write
      option must be
      set on the load that first inserts the module: `rcraid-bind` runs
      `modprobe rcraid` itself, so a later `sudo insmod ./rcraid.ko
      enable_writes=1` fails with the module already loaded. Either load the
      module with the option before binding (`sudo rmmod rcraid;
      sudo insmod ./rcraid.ko enable_writes=1
      safe_subsys_vendor=<vendor>`, then bind the members), or install a
      persistent option first (`echo 'options rcraid enable_writes=1' | sudo
      tee /etc/modprobe.d/rcraid-writes.conf`, `sudo rmmod rcraid`, `sudo
      modprobe rcraid`, then bind or confirm the members). `insmod` ignores
      `/etc/modprobe.d`, so pass the array's `safe_subsys_vendor` (the value
      recorded in `/etc/modprobe.d/rcraid.conf`) explicitly; without it the
      filter stays at 0 and an unrelated `1022:B000` controller can be
      probed, so keep non-member controllers bound to `nvme`. If the array's
      members have different subsystem vendors, no single nonzero filter
      matches them all (`safe_subsys_vendor` rejects members whose vendor
      differs), so pass `safe_subsys_vendor=0` instead, but only after
      confirming that every non-member `1022:B000` controller is bound to
      `nvme`; keep the vendor filter when all members share a vendor. The explicit
      `modprobe` after `rmmod` is needed because the members keep
      `driver_override=rcbottom` but lose their NVMe namespace, so
      `rcraid-bind` exits at its namespace check and never reaches its own
      `modprobe`. A module loaded without the option leaves
      `enable_writes=0`: the volume stays read-only and the rebuild scheduler
      will not start a RAID 10 rebuild. Resetting one copy is not enough: it
      parks `needs-resync` while its partner is still `failed`, so no rebuild
      source exists.
      ⚠️ Reload reassembles both copies as `optimal` **without resyncing
      them**: writes made while a copy was failed reached only the survivor,
      so the stale copy can still serve reads. Use reload recovery only on a
      disposable array, or when **no writes** (including discard) occurred
      while any copy was failed. On a retained array, reload is not safe
      recovery after degraded writes.

## 4. Rebuild / resync

Start with only the target copy failed and its pair partner live; after the
fatal whole-pair test above, reload the driver first with `enable_writes=1`
(see step 3) — only on a disposable array or when no writes occurred while a
copy was failed.

- [ ] After the reload, fail exactly one copy of one pair:
      `echo <slot> | sudo tee /sys/block/rcraid0/rcraid/fail_member`
- [ ] `state` → `degraded`; `members` shows `<slot>` `failed`.
- [ ] Reset a failed copy:
      `echo 1 | sudo tee /sys/bus/pci/devices/<bdf>/rcraid/reset`
- [ ] It returns `needs-resync`; the engine rebuilds it **from its pair
      partner** (the only member holding the same column's stripes).
- [ ] Watch `resync_progress` advance while running **concurrent writes** to
      the operator-selected scratch target (`<target>`, e.g. a scratch
      partition `/dev/rcraid0pN`), never the whole retained array.
- [ ] When it reaches `optimal`, prove the sourcing: fail the *partner* and read
      back data written to `<target>` during the rebuild — it must be present
      and correct.

## 5. Boot-degraded assembly

- [ ] With `allow_degraded=1`, make one copy of one pair absent, reboot: the
      array assembles `degraded` and rebuilds the missing copy when it returns.
- [ ] Make **both** copies of a pair absent, reboot: assembly **refuses** (no
      `/dev/rcraid0`) rather than exposing an unreadable volume.

## 6. Install and reboot

- [ ] Install Kubuntu onto `/dev/rcraid0`, reboot.
- [ ] `scripts/verify-boot-safety.sh` (module + initramfs present for every
      kernel), then `bench.sh` and `test_driver.sh`.

## 7. Promote — only after every box above is checked

- [ ] `README.md`: RAID 10 row → `✅ **Baseline — stable**`; drop the
      "pending real-hardware validation" wording from the warning and bullet.
- [ ] `docs/STATUS.md`: dated `## <date> — RAID10 hardware validation` entry;
      move RAID10 out of "Not yet".
- [ ] `docs/IMPLEMENTATION.MD`: update the Phase 0 row and any RAID10 item in
      the roadmap, and link the validation evidence there.
- [ ] CI: add `raid10`, `raid10-degraded`, `raid10-degraded-boot` to the
      `qemu-rig` matrix.

## Run environment (2026-11-14)

Array box: 4 × Sabrent Rocket Q 3.6 TB behind `1022:B000`, kernel
`7.3.0-9-generic`, root on `/dev/sda2` (non-array), 2×2 RAID 10 stamped by
this tree (`rcstamp --level raid10`, 256 KiB chunks), `enable_writes=1`.

One incident worth recording, because it affects how step 6 is run: this
**installed** system also carries the live-ISO packages — `casper`,
`calamares`, `calamares-settings-kubuntu` and `kubuntu-installer-prompt` — and
its SDDM state preselected `/usr/share/wayland-sessions/kubuntu-live-environment.desktop`.
Every login therefore started `/usr/libexec/start-kubuntu-live-env`, which runs
`kwin_wayland … kubuntu-installer-prompt` (the "Try or Install Kubuntu"
dialog) and then `startplasma-wayland`; `XDG_SESSION_DESKTOP` is forced to
`KDE`, so the session looks like Plasma. The prompt was silenced by pointing
the remembered session at `plasma.desktop`; the packages remain installed.

That makes Calamares resident in the session used for these steps, but it is
**not** the supported live-ISO session, and no installer run has yet been made
against `/dev/rcraid0` (see row 6).

## Results

All rows below were executed against **driver-stamped** metadata, not a
firmware-created array.

| # | Check | Result | Notes |
|---|---|---|---|
| 0 | Trust gate | PASS (driver-stamped) | 4 members, `rcstamp --level raid10`, 256 KiB chunk; `RC_MetaData`/`RC_ConfigCommit` checksums re-verified in place on all four members (`verify-checksums.py`: 4/4 MATCH); **no** `UNTRUSTED` line; volume `optimal`, `live_mask 0xf`, capacity 15,625,935,872 sectors (8 TB). |
| 1 | Pair convention | NOT RUN on this box — deferred | The adjacent convention rests on PlaidPiper's X399 cross-dump (2026-10-07) only. No firmware-created RAID 10 exists on this box, and creating one means destroying the live array; deferred until a scratch array is available. |
| 2 | Write path | PASS | `test_write_path.sh` on the full volume: fragmented 512 B–4 K buffered writes + cache-dropped on-media CRC verify, stripe-unaligned 1 MiB direct writes + verify, `mkfs.ext4` + `e2fsck -fn` clean, dmesg tripwire clean (no `rejected` / `failed SC/SCT` / I/O error lines). |
| 3 | Degraded + fatal boundary | PARTIAL | Fail one copy (`fail_member 0`) → `state=degraded`, `members` showed slot 0 failed, reads still served by the survivor. Fatal whole-pair boundary and the fast-fail check were not reached. |
| 4 | Rebuild + concurrent writes | PARTIAL | Reset slot 0 → `needs-resync`; resync advanced to 43% of 7,812,967,936 sectors at ≈1.4 GB/s while a 64 MiB `O_DIRECT` write at logical 2 GiB completed during the rebuild. Completion to `optimal` and the partner-fail sourcing proof were **not** reached — the run was stopped, the module unloaded, member state discarded. |
| 5 | Boot-degraded + whole-pair refusal | NOT RUN | Requires a reboot with a member (then both copies of a pair) absent. |
| 6 | Install / reboot / boot-safety | NOT RUN | Calamares is resident in the session (see "Run environment") but was not run against this RAID 10 `/dev/rcraid0`; the live-session install onto `rcraid0` on 2026-11-14 was a RAID 0 array (README quick start). `VALIDATION_OSINSTALL.md` is explicitly payload-only, not a Calamares run. `verify-boot-safety.sh` / `bench.sh` / `test_driver.sh` not run in this pass. |
