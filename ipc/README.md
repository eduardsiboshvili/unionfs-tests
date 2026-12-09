# FIFO and pathname UNIX sockets through unionfs

Run on the FreeBSD HOST as root, keeping both files together:

```sh
sh run.sh --run tmpfs fifo
sh run.sh --run tmpfs stream
sh run.sh --run tmpfs dgram
```

Each invocation uses a fresh stack, stops at its first failing case, and
retains mounts/files on error. After individual groups pass:

```sh
sh run.sh --run tmpfs all
sh run.sh --run native all
```

The `native` upper uses the work directory's filesystem. Optional final
argument changes its parent, e.g. `--run native stream /var/tmp`. AF_UNIX
pathnames must fit `sockaddr_un.sun_path`; use a short parent path.

## Coverage

Every invocation first runs nine controls: anonymous pipe, stream/dgram
socketpair, blocking/nonblocking physical FIFO, physical pathname stream/
datagram sockets, and physical stream/datagram rebind. These controls do not
exercise unionfs. A full invocation runs 38 unionfs cases, for **47 total**.

| Case | Creation / access | Checks |
| --- | --- | --- |
| `fifo-u-nb` | Create FIFO through unionfs; both opens through unionfs | VFIFO type, ENXIO without reader, EAGAIN with writer but no data, poll, FIONREAD, bytes, EOF |
| `fifo-u-block` | New upper FIFO; blocking reader/writer in separate processes | Open rendezvous, transfer, EOF, close; no regular-file copy-up semantics |
| `fifo-u-cross` | Create through unionfs; reader via unionfs, writer via physical upper view | Same live FIFO across views |
| `fifo-l-nb` | Existing physical lower FIFO; both opens via unionfs | Nonblocking transfer; no upper copy |
| `fifo-l-block` | Existing lower FIFO; both blocking opens via unionfs | Reader/writer rendezvous through the same lower endpoint |
| `fifo-l-cross` | Reader via unionfs, writer through physical lower | Same lower FIFO identity; no upper copy |
| `fifo-alias-nb`, `fifo-alias-block` | Create/open through a nullfs directory alias over unionfs | Nonblocking/blocking FIFO behavior through a loopback view |
| `stream-upper`, `dgram-upper` | Bind through unionfs; connect through unionfs | VSOCK type, bidirectional bytes, readiness; stream accept/shutdown/EOF; datagram message length/reply |
| `stream-lower`, `dgram-lower` | Bind native lower endpoint first, then connect through unionfs while endpoint is live | Existing lower IPC identity; no upper copy; native client binding for lower datagram case |
| `stream-alias`, `dgram-alias` | Bind through nullfs directory alias; connect through unionfs | Socket identity across logical views |
| `stream-cross`, `dgram-cross` | Bind through unionfs; connect via physical upper view | Same native socket association across views |
| `stream-rebind*`, `dgram-rebind*` | Unlink/rebind while the old endpoint is live, then close the old endpoint and reconnect; close/unlink/recreate again | Six routes per socket type; see the rebind matrix below |

For sockets, the helper intentionally leaves closed socket nodes for the
host to inspect their layer and VSOCK type. Existing lower socket binding
happens directly on the lower filesystem before its first logical lookup;
the server stays alive while the client connects through unionfs. It is
not a copy of a live socket or an attempt to migrate a connection.

The host also checks that lower FIFO inode/type/mode/owner stay unchanged,
that no upper FIFO/socket copy is created for the lower endpoint, and that
ordinary alias/unionfs/view/tmpfs unmount succeeds after all workers close.
FIFO I/O timestamps are not compared: real IPC may update native metadata.

The ordinary runner is a host IPC suite. The separate jail-file runner
below covers jailed clients. Neither asserts FD passing via SCM_RIGHTS
or forced unmount with live IPC endpoints.
Lower replacement unlinks directly on the physical lower filesystem; it
does not require whiteouts in upper. The original logical unlink/rebind
cases use upper-only names.

## Combined unlink/rebind through nullfs

```sh
sh run.sh --run tmpfs rebind
sh run.sh --run native rebind
```

Each invocation runs **12 logical rebind cases + 9 controls = 21 cases**.
Both SOCK_STREAM and SOCK_DGRAM use each row below:

| Suffix after `stream-rebind` or `dgram-rebind` | Old bind | New bind | Connect / unlink |
| --- | --- | --- | --- |
| none | direct unionfs | same view | direct unionfs / direct unionfs |
| `-cache` | cached nullfs | same view | same cached view / same view |
| `-nocache` | nocache nullfs | same view | same nocache view / same view |
| `-cross` | cached nullfs | nocache nullfs | cached view / direct unionfs |
| `-chain` | three nullfs layers | same chain | same chain / same chain |
| `-chain-cross` | three nullfs layers | direct nocache alias | three-layer chain / first cached alias |

The chain is unionfs -> cached nullfs -> nocache nullfs -> cached nullfs.
Every path in a row names the same upper entry, not an unrelated endpoint.

The test verifies these steps in order:

1. Bind and exchange data through the selected views.
2. Unlink while the old connection/connected datagram peer remains alive;
   require the pathname to disappear in the connect view and the old pair
   to keep exchanging data.
3. Bind a replacement at the same name; require a different vnode identity
   when statted through the same connect view. New and old pairs both work.
4. Close the old endpoint, then exchange over the new pair and establish
   another fresh connection. Old detach must not clear the replacement.
5. Close the new endpoint while leaving its filesystem name. Require
   connect to fail ECONNREFUSED and bind without unlink to fail EADDRINUSE.
6. Unlink the stale name and create/connect a fresh endpoint again.

For datagrams, distinct bound client paths let the unconnected server send
replies to each sender; an existing connected client keeps its original
peer across server-name unlink/rebind. This does not resurrect closed
sockets/connections. Rebind creates a new endpoint; clients reconnect to it.

All original `stream-rebind*` / `dgram-rebind*` fixtures are upper-only. The native upper does not need
to hide a lower socket with a whiteout for these scenarios. Existing FIFO
and ordinary pathname socket cases remain included in `all`.

## Replacement of a physical lower socket

```sh
sh run.sh --run tmpfs lower-rebind
sh run.sh --run native lower-rebind
```

Each invocation runs **10 new cases + 9 controls = 19 cases**. For both
stream and datagram, the server binds/unlinks/rebinds directly in lower;
the client repeatedly resolves the same visible pathname:

| Suffix after `stream-lower-rebind` / `dgram-lower-rebind` | Client lookup |
| --- | --- |
| none | unionfs |
| `-cache` | cached nullfs directory alias |
| `-nocache` | nocache nullfs directory alias |
| `-chain` | three nullfs directory layers |
| `-file` | unionfs plus a separately mounted nullfs file alias |

Directory cases require the removed name to disappear, then resolve the
replacement lower vnode and exchange data without remounting any directory.
Old connected peers must remain usable while their server is live. Closing
the old server must not detach the new endpoint. A later close/unlink/bind
cycle must work again. The raw upper directory must contain neither a
socket at that name nor a whiteout. Datagram client names may be in upper;
only the server entry is required to remain lower-only.

The file-alias mountpoint is a closed bound socket (VSOCK), matching the
source type required by mount_nullfs. A regular file is not a valid socket
mountpoint.

The file-alias case intentionally has different expectations. The file
mount is established against the original unionfs socket vnode before
replacement. After raw lower unlink/rebind, connecting through that mount
must still reach the live old server. Once the old server closes, that
alias must return ECONNREFUSED, while the directory pathname reaches the
new server. An ordinary unmount/remount of the file alias must resolve the
replacement and allow exchange. The helper runs mount/umount inside its
supervised worker group; failure retains the file mount for diagnosis.

These lower replacement cases passed on both native and tmpfs upper,
including ordinary unmount. No kernel source changes are included. The lower is the work
parent's native filesystem in both upper modes.

## A socket mounted as an individual nullfs file inside jail

Use an **already running jail** and its matching base path. The runner
validates the name/root, never creates/removes the jail, and performs all
mounts from the host. Keep `jail-file.sh` and `ipc_io.c` together.

```sh
sh jail-file.sh --run tmpfs unionfs-test /jails/unionfs-test
sh jail-file.sh --run native unionfs-test /jails/unionfs-test
```

An optional final argument selects a non-root jail account (default nobody).
The test runs clients as both root and that account via `jexec -U`.

| Dimension | Values |
| --- | --- |
| Socket protocol | SOCK_STREAM, SOCK_DGRAM |
| Individual nullfs file mount | cache, nocache |
| Jail client identity | root, nobody (or chosen account) |
| Host server entry | Physical control without unionfs; lower socket through unionfs; new upper socket through unionfs |

Each upper mode runs **8 physical controls + 16 unionfs cases = 24 cases**.
The only socket exposure inside jail is an individual socket file mount;
the unionfs directory and its physical backings remain outside jail.
Mountpoints are closed bound VSOCK nodes, not regular files. Server sockets
have mode 0666 so the non-root client can exchange data. Datagram client
names are created in a directory owned by the selected non-root user;
the host replies through the corresponding host pathname. Host listener
FDs are close-on-exec and are not passed into the jailed client.

Each case checks:

1. Host binds a live socket, then mounts its unionfs vnode onto a socket
   node inside jail; a fresh jailed client exchanges exact request/reply bytes.
2. Host unlinks/rebinds the server name while the old server stays live.
   A fresh jailed client through the unchanged file mount reaches the old server.
3. Host closes the old server; the jailed alias must report ECONNREFUSED.
4. Host ordinarily unmounts/remounts only the file alias. A fresh jailed
   client now reaches the replacement server.
5. Close/recreate/remount repeats once more, checking detach and recovery.
6. Every file alias unmounts ordinarily. Lower server entries must remain
   lower-only, with no upper socket or whiteout; new upper entries stay upper-only.
   Finally the unionfs, raw upper view, and optional tmpfs unmount ordinarily.

The existing 30-second per-case supervisor includes jexec clients in its
worker group. Override it with `IPC_TIMEOUT=120` when needed. On failure,
workers are terminated and mounts/files retained for diagnosis. The runner
does not retry or force-unmount. It does not inspect console WITNESS output.

## Jail-to-jail through unionfs and an individual socket file mount

Use two running jails with **disjoint root directories**. To copy the
existing test base and start a second persistent jail:

```sh
sh prepare-peer.sh /jails/unionfs-test unionfs-peer
```

The command prints the newly allocated peer root. Substitute that exact
path in the examples below. It rejects nested mounts in the
source and an already existing peer jail. It preserves base metadata,
omits temporary/runtime contents under tmp and var/run, explicitly restores
tmp with mode 1777 and the var/run directory, and retains files
on a copying/startup failure. It does not stop the original jail. Use a
quiet test base: this is a file copy, not an atomic filesystem snapshot.

```sh
sh jail-peer.sh --run tmpfs \
    unionfs-test /jails/unionfs-test \
    unionfs-peer /jails/unionfs-peer
sh jail-peer.sh --run native \
    unionfs-test /jails/unionfs-test \
    unionfs-peer /jails/unionfs-peer
```

All mounts are performed by host root. Neither jail needs mount privileges.
The host mounts unionfs outside both jail roots. For upper socket cases,
the server in jail A binds through a nullfs directory view of that unionfs.
The host then mounts that individual unionfs socket vnode onto a VSOCK
mountpoint inside jail B. The client in jail B accesses that file alias;
the unionfs directory is not exposed to jail B. Lower socket cases bind
through a separate lower directory view in jail A; the outgoing file
mount source remains the merged unionfs socket. Physical controls use a
native directory/file view without unionfs.

Each upper mode runs **16 physical controls + 32 unionfs cases = 48 cases**:
stream/datagram × cached/nocache file mount × root/nobody server ×
root/nobody client, repeated for control, lower, upper. An optional final
argument selects the non-root account; it must exist in both jails.

Each case exchanges exact bytes, unlinks/rebinds in the server's filesystem
namespace, verifies the unchanged client file mount still reaches the old
live server, then checks ECONNREFUSED after that server exits. An ordinary
file unmount/remount must connect to the replacement server. A second
restart/remount cycle checks recovery again. Host verification checks
lower-only and upper-only server placement. All test mounts ordinarily
unmount on success; both persistent jails remain running.

Datagram servers need a pathname route back to the client's bound socket.
The host therefore additionally mounts the fresh client-socket directory
from jail B into jail A as `replies`. Servers reply through that route;
this is an explicit reverse mapping, not an assumption that an absolute
pathname from one jail resolves inside the other. Client sockets have mode
0666 and the fresh client directory mode 0777 so mixed root/nobody pairs
can reply. Stream replies use the accepted connection and need no reverse
pathname. The test does not claim that the reverse datagram directory is
an individual-file exposure.

The supervisor includes both jexec servers and clients in its worker group.
Control pipes carry readiness/commands; application data always crosses the
AF_UNIX sockets. It waits for explicit bind readiness and server exit, with
no sleeps or retry loop. `IPC_TIMEOUT` applies per case. Failures retain
mounts/fixtures. Inspect the console for WITNESS/panic when running it.

After tests and ordinary unmounts, the separately created peer can be stopped:

```sh
jail -r unionfs-peer
```

The copied base is retained. The script never removes an existing base or
jail. Do not recursively delete retained trees while they contain mounts.

## Selecting a failing case

The selector can be `all`, `fifo`, `stream`, `dgram`, `rebind`, `lower-rebind`, or any exact case name:

```sh
sh run.sh --run tmpfs fifo-u-block
sh run.sh --run tmpfs stream-lower
sh run.sh --run tmpfs stream-rebind
sh run.sh --run tmpfs rebind
```

Nine physical controls still run before the selected unionfs case. The
runner prints BEGIN and the helper prints STAGE before operations that may
block, including FIFO opens and socket bind/connect. Inspect the kernel
console for WITNESS/INVARIANTS output as well as userspace failures.

## Watchdog and diagnosis

Each helper invocation runs its IPC case in a dedicated process group under
a supervisor. A 30-second watchdog kills only that group's test workers on
a timeout. It also cleans up remaining group members on a case failure.
The supervisor keeps the leader unreaped until group cleanup to avoid PID
reuse. A kernel thread stuck in an uninterruptible operation can still
require kernel diagnosis; the watchdog is not a kernel deadlock repair.

To allow more time, for example around an intentional DDB stop:

```sh
IPC_TIMEOUT=120 sh run.sh --run tmpfs fifo-u-block
```

Accepted range is 1–3600 seconds. For unattended functional runs use the
usual WITNESS output with `kdb=0`; `kdb=1` can intentionally stop the whole
machine long enough for an IPC deadline to expire after continuing.

On failure send the BEGIN/STAGE, errno or timeout, work directory and kernel
trace. The script does not force-unmount or retry a failed operation. Do
not delete a retained tree while it contains mounts. On success all test
mounts are ordinarily detached; fixtures remain (tmpfs contents disappear
only after their final verification and unmount).
