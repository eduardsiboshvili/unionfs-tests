# Unionfs tests

Native FreeBSD regression tests for unionfs, nullfs aliases and stacked mounts.
The suite checks deferred copy-up, file contents and metadata, vnode lifetime,
write counts, mount dependencies, IPC, permissions and access from jails.
Shell runners create fixtures and compile the C helpers they use.

## Requirements

- Run filesystem tests as root on a disposable FreeBSD test host or VM.
- Make unionfs, nullfs and tmpfs available in the kernel or as modules.
- Install the FreeBSD C compiler and base utilities. Jail helpers link with
  libjail. No compiler is needed inside the test jails.
- Use a kernel with INVARIANTS and WITNESS to check locking and vnode invariants.
- Security tests need Capsicum support. The optional MAC policy needs MAC,
  matching kernel sources and the running kernel's build options.
- Jail workload tests need an extracted FreeBSD base and a non-root account,
  normally `nobody`. Two-jail tests need distinct, non-overlapping roots.
- ZFS snapshot/clone tests need an existing parent dataset.

Tests create and remove mounts, change test files and, in lifecycle tests,
stop dedicated test jails. Do not use production jail instances or datasets.
Some tests retain files and mounts on failure; inspect their output before
manual cleanup. Never recursively delete a directory containing live mounts.

## Commands

Run commands from the repository root:

```sh
sh test.sh list
sh test.sh help stress
sh test.sh run smoke
sh test.sh run stress --force-unmount 20 /var/tmp
sh test.sh run security tmpfs
```

`run` supplies `--run` to the selected runner when needed. Do not add it to
these commands. Other arguments are forwarded unchanged. `list` and `help`
work without root. An absolute path to `test.sh` can be used from another
working directory; relative arguments resolve from the caller's directory.

### Test registry

| Test | Arguments after the name | Coverage |
| --- | --- | --- |
| `smoke` | `[parent]` | Basic native/tmpfs copy-up and namespace checks |
| `stress` | `[--force-unmount] [rounds=20] [parent]` | Concurrent workloads and optional forced unmount |
| `repro-append` | `[parent]` | Deferred copy-up through a stock nullfs file mount |
| `aliases` | `[parent]` | File aliases, cache/nocache, writers, held FD and mmap |
| `writecount` | `[native\|tmpfs] [parent]` | Writecount propagation, executable exclusion and mmap baseline |
| `inherited` | `[native\|tmpfs]` | Inherited descriptors across copy-up |
| `stacked` | `[depth=3] [lower\|upper\|mixed] [operation=direct] [parent]` | Consecutive unionfs layers; operation choices in README |
| `interleaved` | `[depth=3] [lower\|upper\|mixed] [operation=direct] [cache\|nocache\|mixed] [parent]` | Alternating unionfs/nullfs layers |
| `overlap` | `[layers=3] [rounds] [cache\|nocache] [parent]` | Overlapping lower trees and hardlinks |
| `cut` | `[depth=3] [uN\|nN\|a\|b\|c] [normal\|force\|cascade] [idle\|held\|race\|mmap\|race-map] [lower\|upper\|mixed] [cache\|nocache\|mixed] [parent]` | Cut a mount stack with live resources |
| `cut-matrix` | `[depth=3] [rounds=1] [parent]` | Full mount-cut matrix |
| `alias-lifecycle` | `[rounds=20] [parent]` | Concurrent alias lifecycle stress |
| `basic-usage` | `[native\|tmpfs] [parent]` | Ordinary filesystem usage, remount and read-only |
| `readonly` | `[native\|tmpfs] [parent]` | Exact read-only mutation denials |
| `jail-usage` | `native\|tmpfs JAIL_NAME JAIL_ROOT` | Root workload in an existing jail |
| `jail-user` | `JAIL_NAME JAIL_ROOT [user=nobody]` | Non-root jail permissions, aliases, FD and mmap |
| `jail-lifecycle` | `JAIL_ROOT [user=nobody]` | Dedicated-jail lifecycle matrix |
| `ipc` | `native\|tmpfs [all\|fifo\|stream\|dgram\|rebind\|lower-rebind\|CASE] [parent]` | FIFO and UNIX socket host/rebind coverage |
| `jail-file` | `native\|tmpfs JAIL_NAME JAIL_ROOT [user=nobody]` | Host server and jailed client through a socket file mount |
| `jail-peer` | `native\|tmpfs SERVER_JAIL SERVER_ROOT CLIENT_JAIL CLIENT_ROOT [user=nobody]` | Jail-to-jail socket file mounts, restart and reconnect |
| `prepare-peer` | `SOURCE_JAIL_ROOT [peer-name=unionfs-peer] [parent]` | SETUP: copy a base and start a new persistent peer jail |
| `security` | `[tmpfs\|native] [parent]` | DAC, sticky permissions, Capsicum and read-only |
| `boundaries` | `[tmpfs\|native] [parent]` | Backing-root guards in a dedicated minimal jail and chroot |
| `mac` | `[tmpfs\|native] [module.ko]` | Targeted MAC hook-denial matrix; build mac-policy first |
| `legacy-aliases` | `[parent]` | Additional file-alias regression cases |
| `zfs-clone` | `EXISTING_PARENT_DATASET [temporary-directory]` | Supplementary ZFS snapshot/clone control, without unionfs |
| `full` | `SERVER_JAIL SERVER_ROOT CLIENT_JAIL CLIENT_ROOT [--plan] [options...]` | Full regression plan, explicit test-jail restarts, matrices and per-step logs |

`native` uses the work parent's filesystem as the physical upper. `tmpfs`
creates a temporary tmpfs upper. Defaults belong to the individual runners;
`sh test.sh help NAME` prints the registered argument order.

## Host workloads and mount stacks

```sh
sh test.sh run repro-append
sh test.sh run smoke
sh test.sh run aliases
sh test.sh run writecount native
sh test.sh run writecount tmpfs
sh test.sh run inherited tmpfs
sh test.sh run basic-usage tmpfs
sh test.sh run readonly native
sh test.sh run stress
sh test.sh run stress --force-unmount
```

The basic workload covers merged directories, upper precedence, append and
truncate, modes/ownership/timestamps, rename/unlink/rmdir, links, archive
roundtrips, execution, remount, read-only errors and unchanged lower data.
Alias tests cover cached/nocache file mounts, sibling aliases, inherited and
held descriptors, concurrent writers and writable shared mappings.

Stack examples:

```sh
sh test.sh run stacked 3 lower direct
sh test.sh run interleaved 3 mixed parallel mixed
sh test.sh run overlap 3 10 nocache
sh test.sh run cut 4 u1 cascade race-map lower mixed
sh test.sh run cut-matrix 3 1
```

| Family | Selectors |
| --- | --- |
| stacked | Topology: `lower`, `upper`, `mixed`. Operation: `append`, `direct`, `truncate`, `setattr`, `parallel`, `held-read`, `mmap`, `upper-preserved` |
| interleaved | Same topologies; bridge mode `cache`, `nocache`, `mixed`. Operation: `direct`, `bridge`, `middle`, `append`, `truncate`, `setattr`, `parallel`, `held-read`, `mmap`, `cascade`, `upper-preserved` |
| overlap | Depth/layers, repetition count and `cache` or `nocache` |
| cut | Depth 2–8; point `uN`, `nN`, `a`, `b`, `c`; mode `normal`, `force`, `cascade`; state `idle`, `held`, `race`, `mmap`, `race-map`; topology and bridge mode |

`upper-preserved` requires topology `lower`. Interleaved `cascade` means
copy-up through successive levels; cut `cascade` means recursive forced
unmount. Cut tests temporarily set `vfs.recursive_forced_unmount` and restore
its original value during cleanup.

Each cut checks the exact surviving mount graph, held FD/mmap behavior,
covered placeholders, surviving file contents and the lower hash. A racing
worker may get `EBUSY` from `open()` after an expected-success forced cut has
started: VFS can reject new vnodes on a mount being unmounted. The helper
reports that error only in this phase. It remains a failure before the cut,
for ordinary cuts, for expected-busy cuts and in survivor probes. Content
mismatches always fail; diagnostics include read length, hex prefix and FD
metadata. A successful diagnostic reread does not waive the original failure.

## Jails

Use existing dedicated test jails, or create minimal persistent instances
from extracted base trees:

```sh
jail -c name=unionfs-test path=/jails/unionfs-test \
    host.hostname=unionfs-test persist

sh test.sh run jail-usage tmpfs unionfs-test /jails/unionfs-test
sh test.sh run jail-user unionfs-test /jails/unionfs-test
sh test.sh run jail-lifecycle /jails/unionfs-test
```

The host performs mounts and verification. Jailed workers perform ordinary
file I/O. Mount privileges, devfs and network interfaces inside the jail are
not required. `jail-user` checks non-root access, exact permission denials,
sibling aliases, held FDs and mmap. `jail-lifecycle` creates a dedicated jail
for each of 27 route/resource/action combinations; it does not remove the
existing jail named above. Do not run lifecycle instances concurrently on
the same base root.

Create a peer base and jail from an existing base:

```sh
sh test.sh run prepare-peer /jails/unionfs-test unionfs-peer /var/tmp
```

Use the actual root printed by that command in subsequent commands. The
peer root is allocated with `mktemp`; a name ending in literal `XXXXXXXX`
is not a usable placeholder path.

See [jail user tests](jail-user/README.md), [jail lifecycle](jail-lifecycle/README.md)
and [basic workloads](basic-usage/README.md) for fixture and cleanup details.

## FIFO and UNIX sockets

```sh
sh test.sh run ipc tmpfs all
sh test.sh run ipc native lower-rebind
sh test.sh run jail-file tmpfs unionfs-test /jails/unionfs-test
sh test.sh run jail-peer tmpfs \
    unionfs-test /jails/unionfs-test \
    unionfs-peer /jails/unionfs-peer
```

Host IPC controls cover anonymous pipes, socketpair and physical FIFO/socket
behavior. Unionfs cases cover blocking and nonblocking FIFO I/O, stream and
datagram sockets, unlink/rebind, physical-lower replacement and recovery
through directory aliases and individual socket file mounts.

Jail socket tests cover a host or jailed server and a jailed client, root
and non-root identities, cached/nocache aliases and server restart. A file
mount remains attached to the original socket vnode after pathname
replacement; ordinary unmount/remount must reach the replacement server.
Datagrams use an explicit reverse directory mount for replies between jails.
Use short work-directory paths: AF_UNIX paths must fit `sockaddr_un.sun_path`.
`IPC_TIMEOUT` sets the per-case watchdog. See [IPC tests](ipc/README.md).

## Security and MAC

```sh
sh test.sh run security tmpfs
sh test.sh run boundaries tmpfs
sh test.sh build mac-policy
sh test.sh run mac tmpfs
```

DAC tests cover private lower files, no-search directories, sticky-bit
unlink/rename, ownership restrictions, read-only errors and Capsicum.
Boundary tests exercise dot/dotdot through chroot and dedicated minimal
jails, including a logical unionfs child backed by the process root.

The test MAC module targets one directory and UID, checks lower open and
readdir hooks, and records exact allow/deny counters. The MAC group has
40 route/identity/action combinations. The runner loads and unloads its
own built policy; the build command does neither. Policy load/unload
messages are expected. Do not install this test module for ordinary use.

For a custom kernel build directory:

```sh
sh test.sh build mac-policy \
    KERNBUILDDIR=/usr/obj/usr/src/amd64.amd64/sys/GENERIC
```

See [security tests](security/README.md) for build requirements, policy
configuration and the detailed coverage matrix.

## Full run

```sh
sh test.sh run full \
    jail-server /jails/jail-server \
    jail-client /jails/jail-client
```

Or run the same suite directly from the test directory:

```sh
sh full.sh --run \
    jail-server /jails/jail-server \
    jail-client /jails/jail-client
```

Both named jails are restarted at the start and immediately before jail
workloads. The driver verifies their roots and rejects retained mounts
beneath them. It builds the MAC test policy, runs host matrices, exercises
both jail roots and both peer directions, then runs the ZFS control when
an appropriate parent dataset is available.

Inspect the command plan without running it:

```sh
sh test.sh run full \
    jail-server /jails/jail-server \
    jail-client /jails/jail-client --plan
```

| Option | Default |
| --- | --- |
| `--depths '2 3 ...'` | `2 3 4 5 6 7 8` |
| `--parent PATH` | `/var/tmp` |
| `--zfs-parent DATASET` | Detect the selected work parent's ZFS dataset |
| `--kernel-build PATH` | Running kernel's amd64 object directory |
| `--stress-rounds N` | 20 |
| `--alias-rounds N` | 20 |
| `--overlap-rounds N` | 10 |
| `--cut-rounds N` | 1 |

### Default coverage

| Group | Cases or selections |
| --- | --- |
| Host basics | Repro, smoke, both alias suites, alias lifecycle, ordinary/forced stress |
| Native and tmpfs | Writecount, inherited FD, basic usage, read-only, security, boundaries, IPC and MAC |
| Stacked | 154 fresh stacks across depths 2–8 |
| Interleaved | 651 fresh stacks across depths 2–8 |
| Overlap | Two cache modes at each depth, 10 rounds per variant |
| Cut | 12,285 cases across all points, topologies, modes, states and bridge modes |
| Jails | Both roots: root/non-root workloads, 27-case lifecycle and socket file mounts |
| Jail peers | Both directions and upper modes: four 48-case groups |
| ZFS | Snapshot/clone control in an isolated child dataset |

The default plan has 9,061 top-level steps with the ZFS control, or 9,060
without it. `cut-matrix` groups mixed-bridge cases inside one step per depth;
cache/nocache cuts are separate steps. Internal assertions and repetitions
are therefore not counted one-for-one by the top-level step number.

### Logs and completion

The driver prints a fresh `unionfs-full.*` directory containing:

- `summary.tsv`: step, status, exit code and log path;
- per-step `.command.txt`, `.log` and `.status` files;
- kernel/module/jail configuration, mount inventories and dmesg snapshots.

The full run stops at the first failure. After PASS or UNSUPPORTED it checks
that the mount inventory matches the baseline. It does not force-unmount
retained fixtures to continue. Exit 77 at final completion means at least
one capability was unsupported or an optional group was not run; inspect
`summary.tsv` for the distinction.

## Filesystem capabilities and diagnostics

Lower-only unlink/rmdir/rename need a whiteout-capable upper. Namespace and
MAC runners probe physical whiteout creation/deletion before testing unionfs
and return 77 when unsupported. Use tmpfs for this coverage when the native
upper cannot create whiteouts. Focused read-only and DAC checks do not need
whiteouts.

`writecount tmpfs` measures the physical filesystem's writable-mmap/exec
behavior first and requires aliases to match it. Writer-FD and running
executable exclusion checks remain strict.

Review console/dmesg output independently of userspace PASS. To enable
WITNESS reporting where supported:

```sh
sysctl debug.witness.watch=1
sysctl debug.witness.trace=2
sysctl debug.witness.output_channel=console
sysctl debug.witness.kdb=0
```

`kdb=1` requests debugger entry on a report. Plain-nullfs controls in the
alias/writecount suites help separate underlying filesystem behavior from
unionfs behavior. Do not discard new kernel diagnostics because userspace
checks passed.

## Exit status and cleanup

| Status | Meaning |
| --- | --- |
| 0 | Userspace checks passed; inspect kernel output separately |
| 77 | Unsupported prerequisite/capability, or incomplete optional coverage |
| Other nonzero | Failure or invalid invocation |

Cleanup differs by runner. Some retain mounts and files after failure;
others attempt to remove their test mounts first. Preserve the reported
work directory and logs. For a failure report, include the exact command,
last CASE/BEGIN/STAGE, first error, relevant kernel messages, kernel/module
revision, backing filesystems and mount inventory.

## License

BSD-2-Clause. Copyright (c) 2026 Eduard Siboshvili. See [LICENSE](LICENSE).
