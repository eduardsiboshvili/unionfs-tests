# Jail lifecycle with active FD/mmap over unionfs and file nullfs

Run on the FreeBSD host as root. The host compiles the helper; keep the
source and scripts together.

```sh
sh jail-lifecycle.sh --run /jails/unionfs-test
```

An optional third argument selects another existing non-root account in the
base tree; the default is nobody. The host compiles the helper with -ljail.
No compiler is needed inside the jail.

## Isolation

The script creates a fresh persistent `ufs-life-*` jail for EACH case, using
the existing extracted base root. It does not remove, stop, or change the
existing unionfs-test jail. No network or mount privileges are configured.
The base /tmp receives one fresh test directory. No account/config changes
are made. Each worker is attached with jexec -U and refuses effective UID 0.

Do not run two copies of this runner against the same root concurrently.
All mounts and unmounts are host operations. The root directory itself and
its filesystem are never unmounted. Physical tmpfs is unmounted only after
its worker has exited and all logical mounts/view references are removed.
No recursive-unmount sysctl setting is changed.

## Matrix: 27 independent cases

Routes:

* direct unionfs file, cutting the unionfs mount;
* one cached nullfs file alias over unionfs, cutting that alias;
* one nocache nullfs file alias over unionfs, cutting that alias.

Resources held by the non-root jail worker:

* read/write FD;
* writable shared mmap after closing its originating FD;
* both FD and mmap.

Lifecycle actions:

* normal unmount: require EBUSY with a held FD; for mapping-only state accept
  success or EBUSY because a native VM object can outlive its logical mount.
  Retained resources must remain fully usable. Close/munmap, then ordinarily
  unmount if the initial attempt was busy. There are no delayed retries.
* forced logical unmount while the worker is alive: require unmount success.
  A retained FD may keep working or return a recognized revocation errno.
  The mmap must remain valid, because its native tmpfs stays mounted and
  referenced. Unexpected contents, errors, or SIGBUS fail the case.
* remove the dedicated jail while the ready worker holds its resources:
  require jail_remove success and worker termination with SIGKILL. Then
  require ordinary logical unmount after the worker has exited.

Readiness and post-unmount checks use inherited pipes, without sleeps or
filesystem polling. The worker opens for write to trigger copy-up before
signalling readiness, writes/syncs its mmap marker before the lifecycle
operation, and performs no pathname opens after the cut. Thus a revoked
alias cannot accidentally redirect its writes to a covered placeholder.

After every case, compare the physical upper's complete file bytes and
owner, compare the lower content/metadata manifest, verify the original
covered placeholder for file aliases, and ordinarily unmount the remaining
unionfs/view/tmpfs mounts. The file is one page long so the mapped data
remains backed by an existing physical file throughout logical unmount.

## Output and diagnosis

Each case prints route/state/action before execution. Detailed controller
and worker output is saved under the printed host directory, for example
`case-1/controller.log` and `case-1/worker.log`, and printed after the case.
If a case blocks, inspect those logs from another terminal; the controller
log records the exact lifecycle operation before entering it.

On error the script stops and retains mounts, data and any remaining fresh
jail. It prints the dedicated jail name. There is no automatic forced
cleanup, retry loop or timeout. Capture kernel traces before manual cleanup.
On success all 27 dedicated jails and all test mounts have been removed;
files/logs remain, but tmpfs contents were verified before final unmount.

Also inspect the console for WITNESS/panic: the script does not parse kernel
logs. This tests filesystem resource lifetime inside a jail, not a jail
escape. Nested nullfs-on-nullfs and forced physical-filesystem unmounts are
not part of this matrix.
