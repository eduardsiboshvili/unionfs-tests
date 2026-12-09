# Standard unionfs usage and jail workloads

Host and jail workloads for unionfs on FreeBSD. Run as host root with
WITNESS and INVARIANTS enabled. The host compiles usage_check.c when needed.

## 1. Host baseline

Keep all scripts in the same directory:

```sh
sh basic-usage.sh --run native
sh basic-usage.sh --run tmpfs
```

An optional third argument sets the temporary-directory parent. Native uses
its existing filesystem as upper; tmpfs mounts a separate temporary upper.
Each run creates a fresh test tree and performs:

* lower reads, upper precedence, merged nested directories;
* mount/read without regular-file copy-up;
* append/truncate, chmod/chown and timestamps;
* temporary-file replacement with mv, lower-file rename and unlink;
* lower empty-directory removal and whiteout persistence;
* new directories and upper-created directory rename;
* hardlinks and symlinks, including a lower-backed symlink;
* executing a lower-backed shell program;
* find, du and tar extraction followed by a recursive content comparison;
* ordinary unmount, direct physical-upper data checks, remount and read-back;
* read-only unionfs with rejected create/append/chmod/unlink;
* lower content, names, ownership, permissions, sizes, link counts and mtime
  comparison before and after. Access time is intentionally not compared.

## 2. Existing running FreeBSD jail

After the host baseline succeeds, use an existing test jail with a normal
FreeBSD base userland, a writable /tmp and its own separate root directory:

```sh
sh jail-usage.sh --run native JAIL_NAME /absolute/path/to/jail/root
sh jail-usage.sh --run tmpfs JAIL_NAME /absolute/path/to/jail/root
```

Run these commands on the host. The script verifies that the supplied name
and root path identify the same running jail. All mounts and unmounts are
performed by the host. The workload runs as jail root through jexec; the
jail does not need permission to mount filesystems. Existing jail settings
and mounts are not modified. Only fresh test directories are created.

The lower tree is outside the jail root. The unionfs mountpoint and results
are inside a new /tmp directory in the jail. The host checks the physical
upper and unchanged lower after jailed operations, then remounts for jailed
verification and read-only checks. Non-root, alias and lifecycle cases
are provided by the jail-user and jail-lifecycle groups.

## Results and cleanup

Each script reports its work directories and stage. On any failure it exits
and retains mounts/files for diagnosis, without forced unmount or retries.
On success it ordinarily unmounts every test filesystem and keeps the test
files/logs. With tmpfs upper the temporary upper data disappears when tmpfs
is finally unmounted; it is verified before that unmount. Do not delete a
failed test directory while it still contains mounts.

Inspect the kernel console as well: these scripts do not parse WITNESS or
panic output, and a shell PASS does not assert that the kernel log is clean.

## Read-only checks and whiteout capabilities

Run the focused upper-only read-only checks on either upper filesystem:

```sh
sh readonly-only.sh --run native
sh readonly-only.sh --run tmpfs
```

The checker requires statfs to identify a read-only unionfs, then requires
exact EROFS for create, append-open, truncate, chmod, chown, unlink, mkdir,
rmdir, hardlink, symlink, rename and mkfifo. The physical upper's content
and metadata must remain unchanged after ordinary unmount.

The full host and jail suites first probe whiteout creation/deletion on
the physical upper using mknod(S_IFWHT) and undelete. If the upper does not
support whiteouts (as in the reviewed ZFS implementation), they stop with
UNSUPPORTED and status 77 before mounting unionfs; this is not a passed full
suite. Use a whiteout-capable upper, such as tmpfs, for full namespace tests.
The focused read-only tests need no whiteouts and can still run on that
native filesystem. No test silently skips required whiteout behavior.
