# Non-root jail access and file aliases

The existing jail must be running and have a normal FreeBSD base userland.
The default jail user is nobody; another existing non-root user may be passed
as the optional final argument. No users or jail settings are changed.

Run on the FreeBSD HOST as root:

```sh
sh jail-user.sh --run unionfs-test /jails/unionfs-test
```

Or select a different existing jail account:

```sh
sh jail-user.sh --run unionfs-test /jails/unionfs-test USERNAME
```

The host verifies the jail name/root pair and resolves the user's numeric
UID/GID through jexec -U. The C helper refuses to run with effective UID 0.
The host compiles both helpers; no compiler is required inside the jail.

## Scenarios

* Direct unionfs access as the non-root jail user: read, append copy-up,
  truncate, chmod copy-up, create, temporary-file replacement, rename,
  unlink/whiteout, directories, hardlinks and symlinks.
* Root-owned 0600 lower file: reads, write-opens and truncation must return
  EACCES, both through unionfs and through a file nullfs alias. Attempted
  chown of a user-owned file to root must return EPERM. The protected lower
  file must not be copied up as a side effect of the denied operations.
* Cached file aliases: a reader FD remains open while a separate child
  appends through a sibling alias, causing deferred copy-up. The held FD
  and both names must then read the current upper bytes.
* Nocache file aliases: repeat the same held-FD check on a fresh file.
* Cached and nocache aliases on separate fresh files: open for write to
  trigger copy-up, create a writable shared mmap, close the FD, change the
  mapping, msync, and read the same bytes through both sibling aliases.
* Host checks physical upper contents and copy-up ownership, compares the
  lower content/metadata manifest before and after, ordinarily unmounts all
  file aliases and unionfs, and checks upper data again before removing the
  temporary view and tmpfs mount.

The tmpfs upper supports the native whiteouts required for the full suite.
The lower tree and physical upper view remain outside the jail root. All
mount/unmount operations are done by the host. Only ordinary file I/O is
performed inside the jail; allow.mount and devfs are not needed.

Each test uses fresh directories. Existing jail files/configuration are not
modified beyond creating a new test directory under its /tmp. File mounts
are a single nullfs layer over unionfs, so they do not intentionally exercise
the separate stock nullfs-to-nullfs duplicate-interlock warning.

## Diagnosis

The runner stops at the first error and retains mounts/files. Send the last
BEGIN line, failure output, and any new kernel messages. No forced unmount,
automatic retry, or error-tolerant fallback is used. On success all test
mounts are ordinarily unmounted; logs and host lower fixtures remain. The
physical tmpfs data is checked before its final unmount.

These are filesystem behavior tests, not a jail escape test. They do not
remove the jail or force-unmount an alias while a FD/mapping remains active;
those would be separate lifecycle scenarios. A shell PASS does not inspect
WITNESS output; also check the kernel console.
