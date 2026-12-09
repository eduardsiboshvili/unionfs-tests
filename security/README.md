# Unionfs security tests

Native FreeBSD host-root tests for access checks, Capsicum, process-root
boundaries and lower-directory MAC hooks. The mac_policy directory contains
a test-only loadable policy that targets a configured directory and UID.

## Start with ordinary permission and boundary checks

Run on the FreeBSD host:

```sh
sh run.sh --run tmpfs
sh boundaries.sh --run tmpfs
sh run.sh --run native
sh boundaries.sh --run native
```

The optional third argument changes the work parent (default /var/tmp).
`native` upper uses that parent's filesystem; `tmpfs` uses a fresh 64 MiB
mount. The lower remains native in either mode. The host's nobody account
must exist and be non-root. Boundary tests create their own empty persistent
jail and enter it using jail_attach() in a forked helper. They require no
base archive, second jail, binaries inside the jail, devfs or mount privileges
inside jail. They do not reuse/remove unionfs-test or unionfs-peer.

| Runner | Scope | Assertions |
| --- | --- | --- |
| run.sh | Direct unionfs, cached nullfs directory, nocache directory, three nullfs layers | Non-root read/write/truncate denial on root-private lower file; no copy-up after denied open; no-search directory blocks child, dot, dotdot and parent traversal; owner chmod succeeds; chown to root fails EPERM; sticky unlink and rename fail; ordinary dot/dotdot identity, getcwd and realpath succeed |
| run.sh | Same four routes after ordinary unmount and a fresh read-only mount | Twelve namespace/content/metadata mutations return exact EROFS through every route; create using lower-only-dir/../name returns EROFS; ordinary lower-only-dir/.. lookup still works; authoritative unionfs statfs reports read-only; physical upper unchanged during RO phase |
| run.sh | Same four routes in Capsicum mode | Readable relative openat succeeds; openat escaping above the directory FD returns ENOTCAPABLE; absolute open returns ECAPMODE. The test does not change lookup_cap_dotdot settings |
| boundaries.sh | chroot and jail, cached/nocache/three-layer nullfs, root and nobody: 12 cases | /.. and repeated parents stay at process root; ordinary parent traversal/getcwd/realpath work; traversal through a unionfs child backed by the actual jail/chroot root returns ENOENT, including after chdir into that child |
| mac.sh | Four routes x root/nobody x five actions: 40 cases | Exact lower-open/readdir MAC denial, hook counters, allow and ENOTEMPTY controls, opaque bypass, recovery and ordinary unmount |

All successful runners compare lower file hashes and metadata (excluding
atime) and ordinarily unmount their test mounts. The permission runner also
compares the raw upper before/after read-only checks. Sticky unlink is
calibrated on the physical upper first (EPERM or EACCES); unionfs must
return the same errno. Sticky rename must fail with a permission errno.
Host Capsicum checks require CAPABILITIES/CAPABILITY_MODE in the running
kernel. Failure to enter capability mode is a diagnostic, not a PASS.

## What the boundary fixture proves

The boundary runner makes a fresh lower tree with a child named jr, uses
that physical child as the chroot/jail root, and exposes the merged unionfs
through nullfs directory mounts inside it. The logical unionfs jr vnode is
different from the physical process root. Its lower backing vnode equals
the process root, which exercises the unionfs backing-root
check rather than relying only on generic checks against the logical vnode.

Within this controlled view, view/jr/.. must return ENOENT; view/ordinary/..
must still reach the unionfs root. The controlled `outside` fixture is
intentionally published through the unionfs view, but must not be reachable
via the blocked jr/../outside path or by /../../outside at the jail root.
No real host-private files are used. This fixture is a regression assertion,
not a general jail-escape test.

## Build and run the MAC group

The running kernel must have `options MAC`. Check:

```sh
sysctl security.mac.version
```

Build the module against the **same source/options as the running kernel**.
For the usual amd64 object tree:

```sh
kernel_build="/usr/obj/usr/src/amd64.amd64/sys/$(sysctl -n kern.ident)"
test -f "$kernel_build/opt_global.h" && \
    make -C mac_policy SYSDIR=/usr/src/sys KERNBUILDDIR="$kernel_build"
```

If your kernel uses another object directory, set kernel_build to its actual
build directory and repeat the make command. The module deliberately refuses
to build without MAC in the supplied kernel options. No module is built,
installed or loaded merely by extracting this archive or running the ordinary
runners. The MAC runner loads the built module only after explicit --run:

```sh
sh mac.sh --run tmpfs
```

An optional third argument supplies the exact module path if it was built
outside mac_policy. Example selection of a whiteout-capable native upper:

```sh
sh mac.sh --run native
```

The rmdir MAC cases need native whiteouts. A physical upper preflight returns
UNSUPPORTED (77) if the backing filesystem cannot create whiteouts (e.g.
some ZFS versions). This is not a MAC PASS; use tmpfs for this group. Lack
of kernel MAC support also returns 77. Ordinary permission/boundary runners
do not require whiteouts and can still run on a native upper without them.

### Targeted policy, controls and counters

The policy is disabled at load. It targets exactly one native directory
by fsid/fileid and one UID; no labels, existing policies, global enforcement
switches or WITNESS settings are changed. Configuration writes are rejected
while armed. Kernel hooks snapshot configuration under a mutex, release it
before VOP_GETATTR, then verify the configuration generation before counting
or denying. No sleepable backing VOP runs under the policy mutex.

Before a unionfs assertion, the helper calibrates the same policy against
the physical lower vnode. A failing calibration is a FAIL, not a fallback.
The test then checks the rmdir result plus policy counters:

| Action | Expected result and evidence |
| --- | --- |
| deny-open | Physical open fails EACCES, native DAC R_OK/X_OK succeeds, unionfs rmdir fails EACCES; lower open hook sees VREAD|VEXEC and denial counter increases; lower readdir is never reached |
| deny-readdir | Physical getdirentries fails EACCES, rmdir fails EACCES; both the lower VREAD|VEXEC open and readdir-denial counters increase |
| allow | Empty merged directory is removed; VREAD|VEXEC open and lower readdir counters increase |
| opaque | Upper directory is opaque and empty, lower contains a payload; rmdir succeeds with zero additional lower open/read/denial counts, despite a calibrated lower-open deny rule |
| nonempty | Visible lower payload prevents rmdir with ENOTEMPTY; lower open and readdir hooks are observed |

After each denied rmdir, the policy is disabled and the same operation must
succeed, exercising the error cleanup path. Lower identity, owner, mode and
mtime are checked. All lower contents/metadata are compared again at the
end, after ordinary unionfs/nullfs unmount. The policy is disabled/unloaded
on both success and failure by the invocation that loaded it. An already
loaded test policy is never reused or silently reconfigured: the runner
refuses and asks you to inspect it. Existing enforcing policies can make
controls fail; the tests never disable them to get a PASS.

These targeted checks cover the restored open hook and the existing lower
readdir hook. They do not claim complete coverage of Biba/MLS/LOMAC labels,
ACL inheritance/copy-up, every MAC hook, or all concurrent namespace races.
Include smoke, stress, stacked, jail and IPC tests in a full run.

## Timeout, retained fixtures and console

Each security helper runs a supervised worker process group. The default
30-second deadline kills only its own descendants, including the child that
entered a jail. Override with SECURITY_TIMEOUT=120 if needed. The leader is
kept unreaped until group cleanup to avoid PID-reuse races. A kernel thread
stuck uninterruptibly may still require kernel diagnosis.

On a failure, mounts and (for boundaries) the dedicated ufs-bound-* jail are
retained for diagnosis. MAC test policy cleanup still runs. No automatic
forced unmount, retries or recursive deletion are performed. Use the printed
stage, exact errno, retained path and console trace to diagnose a failure.
The policy prints its normal load/unload announcement; these messages are
expected. Check the console/dmesg separately for WITNESS/INVARIANTS/panic;
userspace PASS lines do not inspect kernel diagnostic output.
