/*-
 * Copyright (c) 2026 Eduard Siboshvili
 *
 * SPDX-License-Identifier: BSD-2-Clause
 */

#include <sys/param.h>
#include <sys/types.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static const char payload[] = "ipc-data\n", reply[] = "ipc-ack\n";
static volatile sig_atomic_t group_id, stopped;
static void
die(const char *s)
{
	perror(s);
	exit(1);
}

static void
check(int ok, const char *s)
{
	if (!ok) {
		fprintf(stderr, "FAIL: %s\n", s);
		exit(1);
	}

}

static void
stage(const char *s)
{
	fprintf(stderr, "STAGE: %s\n", s);
}

static void
closefd(int fd)
{
	if (close(fd))
		die("close");

}

static void
put(int fd, const char *data, size_t size)
{
	size_t done = 0;
	while (done < size) {
		ssize_t n = write(fd, data + done, size - done);

		if (n < 0 && errno == EINTR)
			continue;

		if (n < 0)
			die("write");

		check(n > 0, "short write");
		done += (size_t)n;
	}

}

static void
get(int fd, const char *data, size_t size)
{
	size_t done;
	char buf[128];

	check(size <= sizeof(buf), "message size");
	done = 0;
	while (done < size) {
		ssize_t n = read(fd, buf + done, size - done);

		if (n < 0 && errno == EINTR)
			continue;

		if (n < 0)
			die("read");

		check(n > 0, "unexpected EOF");
		done += (size_t)n;
	}

	check(!memcmp(buf, data, size), "message bytes");
}

static void
readable(int fd)
{
	struct pollfd p = { .fd = fd, .events = POLLIN };
	int n;

	do {
		n = poll(&p, 1, 5000);
	} while (n < 0 && errno == EINTR);

	if (n < 0)
		die("poll");

	check(n == 1 && (p.revents & POLLIN) && !(p.revents & POLLNVAL),
	    "read readiness");
}

static void
wait_ok(pid_t pid)
{
	int status;
	pid_t r;

	do {
		r = waitpid(pid, &status, 0);
	} while (r < 0 && errno == EINTR);

	if (r < 0)
		die("waitpid child");

	check(WIFEXITED(status) && WEXITSTATUS(status) == 0,
	    "IPC child exit status");
}

static void
control_pipe(void)
{
	char c;
	int p[2];

	if (pipe(p))
		die("pipe");

	put(p[1], payload, sizeof(payload) - 1);
	closefd(p[1]);
	readable(p[0]);
	get(p[0], payload, sizeof(payload) - 1);

	check(read(p[0], &c, 1) == 0, "anonymous pipe EOF");
	closefd(p[0]);
}

static void
control_pair(int type)
{
	int p[2];

	if (socketpair(AF_UNIX, type, 0, p))
		die("socketpair");

	put(p[0], payload, sizeof(payload) - 1);
	readable(p[1]);
	get(p[1], payload, sizeof(payload) - 1);
	put(p[1], reply, sizeof(reply) - 1);
	get(p[0], reply, sizeof(reply) - 1);
	closefd(p[0]);
	closefd(p[1]);
}

static void
fifo_case(int create, const char *rd, const char *wr, int blocking)
{
	struct stat st;
	int ready[2], w;
	pid_t pid;

	if (create) {
		stage("mkfifo through unionfs");
		if (mkfifo(rd, 0600))
			die("mkfifo");

	}

	if (lstat(rd, &st))
		die("lstat FIFO");

	check(S_ISFIFO(st.st_mode), "node must be FIFO");
	if (!blocking) {
		int absent;
		int e;
		int r;
		int w;
		char c;
		ssize_t n;
		int available;

		stage("FIFO nonblocking writer without a reader");
		errno = 0;
		absent = open(wr, O_WRONLY | O_NONBLOCK);
		e = errno;
		if (absent >= 0)
			closefd(absent);

		check(absent < 0 && e == ENXIO,
		    "FIFO no-reader open must return ENXIO");
		r = open(rd, O_RDONLY | O_NONBLOCK);
		if (r < 0)
			die("FIFO reader open");

		w = open(wr, O_WRONLY | O_NONBLOCK);
		if (w < 0)
			die("FIFO writer open");

		errno = 0;
		n = read(r, &c, 1);
		e = errno;
		check(n < 0 && (e == EAGAIN || e == EWOULDBLOCK),
		    "empty FIFO with live writer must return EAGAIN");
		put(w, payload, sizeof(payload) - 1);
		readable(r);
		available = 0;
		if (ioctl(r, FIONREAD, &available))
			die("FIFO FIONREAD");

		check(available >= (int)sizeof(payload) - 1, "FIFO byte count");
		get(r, payload, sizeof(payload) - 1);
		closefd(w);
		check(read(r, &c, 1) == 0, "FIFO EOF after last writer closes");
		closefd(r);
		return;

	}

	if (pipe(ready))
		die("reader gate");

	pid = fork();
	if (pid < 0)
		die("fork FIFO reader");

	if (!pid) {
		int fd;
		char c;

		closefd(ready[0]);
		put(ready[1], "R", 1);
		closefd(ready[1]);
		stage("blocking FIFO reader open");
		fd = open(rd, O_RDONLY);
		if (fd < 0)
			die("blocking reader open");

		get(fd, payload, sizeof(payload) - 1);

		check(read(fd, &c, 1) == 0, "blocking FIFO EOF");
		closefd(fd);
		_exit(0);
	}

	closefd(ready[1]);
	get(ready[0], "R", 1);
	closefd(ready[0]);
	stage("blocking FIFO writer open; reader and writer must rendezvous");
	w = open(wr, O_WRONLY);
	if (w < 0)
		die("blocking writer open");

	put(w, payload, sizeof(payload) - 1);
	closefd(w);
	wait_ok(pid);
}

static socklen_t
address(struct sockaddr_un *sun, const char *path)
{
	socklen_t len;

	memset(sun, 0, sizeof(*sun));
	sun->sun_family = AF_UNIX;
	check(strlen(path) < sizeof(sun->sun_path),
	    "AF_UNIX path exceeds sun_path");
	memcpy(sun->sun_path, path, strlen(path) + 1);
	len = (socklen_t)(offsetof(struct sockaddr_un, sun_path) +
	    strlen(path) + 1);
	sun->sun_len = (unsigned char)len;
	return (len);

}

static int
bound_socket(int type, const char *path)
{
	struct sockaddr_un sun;
	socklen_t len;
	struct stat st;
	int fd = socket(AF_UNIX, type, 0);

	if (fd < 0)
		die("socket");

	len = address(&sun, path);
	stage("bind pathname UNIX socket");
	if (bind(fd, (struct sockaddr *)&sun, len))
		die("bind");

	if (lstat(path, &st))
		die("lstat socket");

	check(S_ISSOCK(st.st_mode), "node must be socket");
	return (fd);

}

static int
connect_socket(int type, const char *path)
{
	struct sockaddr_un sun;
	socklen_t len;
	int fd = socket(AF_UNIX, type, 0);

	if (fd < 0)
		die("client socket");

	len = address(&sun, path);
	stage("connect through selected view");
	if (connect(fd, (struct sockaddr *)&sun, len))
		die("connect");

	return (fd);

}

static int
accepted(int server)
{
	int fd;

	do {
		fd = accept(server, NULL, NULL);
	} while (fd < 0 && errno == EINTR);

	if (fd < 0)
		die("accept");

	return (fd);

}

static void
exchange(int client, int server)
{
	put(client, payload, sizeof(payload) - 1);
	readable(server);
	get(server, payload, sizeof(payload) - 1);
	put(server, reply, sizeof(reply) - 1);
	readable(client);
	get(client, reply, sizeof(reply) - 1);
}

static void
socket_case(int type, const char *bindpath, const char *connectpath,
    const char *clientpath)
{
	int server = bound_socket(type, bindpath);
	int client, peer = -1;

	if (type == SOCK_STREAM) {
		char c;

		if (listen(server, 4))
			die("listen");

		client = connect_socket(type, connectpath);
		peer = accepted(server);
		exchange(client, peer);
		if (shutdown(client, SHUT_WR))
			die("shutdown");

		check(read(peer, &c, 1) == 0, "stream EOF after shutdown");
		closefd(peer);
	} else {
		struct sockaddr_un sun;
		socklen_t len;
		char buf[128];
		struct sockaddr_un from;
		socklen_t fromlen;
		ssize_t n;

		client = bound_socket(type, clientpath);

		len = address(&sun, connectpath);
		if (connect(client, (struct sockaddr *)&sun, len))
			die("dgram client connect");

		put(client, payload, sizeof(payload) - 1);
		readable(server);

		fromlen = sizeof(from);
		n = recvfrom(server, buf, sizeof(buf), 0,
		    (struct sockaddr *)&from, &fromlen);
		if (n < 0)
			die("recvfrom");

		check(n == (ssize_t)sizeof(payload) - 1 &&
			!memcmp(buf, payload, (size_t)n),
		    "datagram boundary and bytes");
		if (sendto(server, reply, sizeof(reply) - 1, 0,
			(struct sockaddr *)&from,
			fromlen) != (ssize_t)sizeof(reply) - 1)
			die("sendto reply");

		readable(client);
		get(client, reply, sizeof(reply) - 1);
	}

	closefd(client);
	closefd(server);
	/* Socket nodes deliberately remain, so the host can inspect the layer.
	 */
}

static void
rebind_exchange(int type, int client, int peer)
{
	char data[128];
	struct sockaddr_un from;
	socklen_t len;
	ssize_t n;

	if (type == SOCK_STREAM) {
		exchange(client, peer);
		return;

	}

	put(client, payload, sizeof(payload) - 1);
	readable(peer);

	len = sizeof(from);
	n = recvfrom(peer, data, sizeof(data), 0, (struct sockaddr *)&from,
	    &len);
	if (n < 0)
		die("rebind recvfrom");

	check(n == (ssize_t)sizeof(payload) - 1 &&
		!memcmp(data, payload, (size_t)n),
	    "rebind datagram bytes");
	if (sendto(peer, reply, sizeof(reply) - 1, 0, (struct sockaddr *)&from,
		len) != (ssize_t)sizeof(reply) - 1)
		die("rebind sendto");

	readable(client);
	get(client, reply, sizeof(reply) - 1);
}

static int
rebind_listener(int type, const char *path)
{
	int fd = bound_socket(type, path);

	if (type == SOCK_STREAM && listen(fd, 4))
		die("rebind listen");

	return (fd);

}

static int
rebind_client(int type, int server, const char *path, unsigned number,
    int *peer)
{
	char name[PATH_MAX];
	struct sockaddr_un sun;
	socklen_t len;
	int fd;

	if (type == SOCK_STREAM) {
		fd = connect_socket(type, path);
		*peer = accepted(server);
		return (fd);

	}

	check(snprintf(name, sizeof(name), "%s.c%u", path, number) <
		(int)sizeof(name),
	    "client pathname length");
	fd = bound_socket(type, name);

	len = address(&sun, path);
	if (connect(fd, (struct sockaddr *)&sun, len))
		die("rebind datagram connect");

	*peer = server;
	return (fd);

}

/* Mount commands run inside the supervised worker group. On error leave
 * the mount in place for diagnosis, just like the shell runner. */
static void
file_alias_mount(const char *source, const char *target)
{
	pid_t pid = fork();

	if (pid < 0)
		die("file alias fork");

	if (!pid) {
		execl("/sbin/mount", "mount", "-t", "nullfs", source, target,
		    (char *)NULL);
		_exit(127);
	}

	wait_ok(pid);
}

static void
file_alias_unmount(const char *target)
{
	pid_t pid = fork();

	if (pid < 0)
		die("file alias unmount fork");

	if (!pid) {
		execl("/sbin/umount", "umount", target, (char *)NULL);
		_exit(127);
	}

	wait_ok(pid);
}

static void
refused(int type, const char *path)
{
	struct sockaddr_un sun;
	socklen_t len;
	int result, error;
	int fd = socket(AF_UNIX, type, 0);

	if (fd < 0)
		die("refused probe socket");

	len = address(&sun, path);
	errno = 0;
	result = connect(fd, (struct sockaddr *)&sun, len);
	error = errno;
	check(result < 0 && error == ECONNREFUSED,
	    "detached old file alias must return ECONNREFUSED");
	closefd(fd);
}

static void
rebind_case(int type, const char *oldbind, const char *newbind,
    const char *connectpath, const char *unlinkpath, const char *filealias)
{
	int p1, p2, p3, p4;
	int c1;
	int second;
	int c2;
	int c3;
	int stale;
	struct sockaddr_un sun;
	socklen_t len;
	int result, error;
	int duplicate;
	int third;
	int c4;
	struct stat before, after;
	int first = rebind_listener(type, oldbind);

	if (lstat(connectpath, &before))
		die("old endpoint stat through connect view");

	c1 = rebind_client(type, first, connectpath, 1, &p1);
	rebind_exchange(type, c1, p1);
	if (filealias) {
		int placeholder;
		int peer, client;

		stage(
		    "create socket mountpoint and mount alias to the original lower socket");
		/* mount_nullfs requires matching vnode types at source and
		 * target. A closed bound socket leaves a VSOCK node without a
		 * live endpoint. */
		placeholder = bound_socket(type, filealias);
		closefd(placeholder);
		file_alias_mount(connectpath, filealias);
		client = rebind_client(type, first, filealias, 10, &peer);
		rebind_exchange(type, client, peer);
		closefd(client);
		if (type == SOCK_STREAM)
			closefd(peer);

	}

	stage(
	    "unlink through selected view while the old endpoint remains active");
	if (unlink(unlinkpath))
		die("unlink live socket");

	errno = 0;
	check(lstat(connectpath, &after) < 0 && errno == ENOENT,
	    "socket pathname removed in connect view");
	rebind_exchange(type, c1, p1);
	second = rebind_listener(type, newbind);
	if (lstat(connectpath, &after))
		die("new endpoint stat through connect view");

	check(before.st_dev != after.st_dev || before.st_ino != after.st_ino,
	    "rebind must publish a new socket node");
	c2 = rebind_client(type, second, connectpath, 2, &p2);
	rebind_exchange(type, c2, p2);
	rebind_exchange(type, c1, p1);
	if (filealias) {
		int peer, client;

		stage("pinned file alias still reaches the live old endpoint");
		client = rebind_client(type, first, filealias, 11, &peer);
		rebind_exchange(type, client, peer);
		closefd(client);
		if (type == SOCK_STREAM)
			closefd(peer);

	}

	stage("close old endpoint; the replacement binding must remain intact");
	closefd(c1);
	if (type == SOCK_STREAM)
		closefd(p1);

	closefd(first);
	rebind_exchange(type, c2, p2);
	c3 = rebind_client(type, second, connectpath, 3, &p3);
	rebind_exchange(type, c3, p3);
	closefd(c3);
	if (type == SOCK_STREAM)
		closefd(p3);

	if (filealias) {
		int peer, client;

		stage(
		    "old file alias is stale after detach; remount resolves replacement");
		refused(type, filealias);
		file_alias_unmount(filealias);
		file_alias_mount(connectpath, filealias);
		client = rebind_client(type, second, filealias, 12, &peer);
		rebind_exchange(type, client, peer);
		closefd(client);
		if (type == SOCK_STREAM)
			closefd(peer);

		file_alias_unmount(filealias);
	}

	closefd(c2);
	if (type == SOCK_STREAM)
		closefd(p2);

	closefd(second);
	stage("closed socket keeps its pathname until explicit unlink");
	stale = socket(AF_UNIX, type, 0);
	if (stale < 0)
		die("stale endpoint probe socket");

	len = address(&sun, connectpath);
	errno = 0;
	result = connect(stale, (struct sockaddr *)&sun, len);
	error = errno;
	check(result < 0 && error == ECONNREFUSED,
	    "closed socket connect must return ECONNREFUSED");
	closefd(stale);
	duplicate = socket(AF_UNIX, type, 0);
	if (duplicate < 0)
		die("duplicate bind socket");

	len = address(&sun, newbind);
	errno = 0;
	result = bind(duplicate, (struct sockaddr *)&sun, len);
	error = errno;
	check(result < 0 && error == EADDRINUSE,
	    "bind without unlink must return EADDRINUSE");
	closefd(duplicate);
	stage("unlink stale pathname and bind again through the selected view");
	if (unlink(unlinkpath))
		die("unlink stale socket");

	third = rebind_listener(type, newbind);
	c4 = rebind_client(type, third, connectpath, 4, &p4);
	rebind_exchange(type, c4, p4);
	closefd(c4);
	if (type == SOCK_STREAM)
		closefd(p4);

	closefd(third);
}

/* jexec clients stay in the host worker's supervised process group. */
static void
jail_socket_client(int type, const char *path, const char *clientpath,
    int expect_refused)
{
	int fd;

	if (expect_refused) {
		refused(type, path);
		return;

	}

	if (type == SOCK_STREAM)
		fd = connect_socket(type, path);
	else {
		struct sockaddr_un sun;
		socklen_t len;

		fd = bound_socket(type, clientpath);
		if (chmod(clientpath, 0666))
			die("jail client socket permissions");

		len = address(&sun, path);
		if (connect(fd, (struct sockaddr *)&sun, len))
			die("jail datagram connect");

	}

	put(fd, payload, sizeof(payload) - 1);
	readable(fd);
	get(fd, reply, sizeof(reply) - 1);
	closefd(fd);
	if (type == SOCK_DGRAM && unlink(clientpath))
		die("unlink jail datagram client");

}

static void
jail_request(int type, int server, const char *jail, const char *user,
    const char *inside_helper, const char *inside_alias,
    const char *inside_client, const char *host_client, int expect_refused)
{
	pid_t pid = fork();

	if (pid < 0)
		die("jexec client fork");

	if (!pid) {
		execl("/usr/sbin/jexec", "jexec", "-U", user, jail,
		    inside_helper, "jail-client",
		    type == SOCK_STREAM ? "stream" : "dgram", inside_alias,
		    inside_client, expect_refused ? "refused" : "exchange",
		    (char *)NULL);
		_exit(127);
	}

	if (!expect_refused) {
		if (type == SOCK_STREAM) {
			int peer;

			readable(server);
			peer = accepted(server);
			readable(peer);
			get(peer, payload, sizeof(payload) - 1);
			put(peer, reply, sizeof(reply) - 1);
			closefd(peer);
		} else {
			ssize_t n;
			struct sockaddr_un sun;
			socklen_t len;
			char data[128];

			readable(server);
			n = recv(server, data, sizeof(data), 0);
			if (n < 0)
				die("host datagram receive");

			check(n == (ssize_t)sizeof(payload) - 1 &&
				!memcmp(data, payload, (size_t)n),
			    "jail datagram request bytes");
			/* recvfrom would return a jail-relative name. Resolve
			 * its known host counterpart explicitly; the host does
			 * not share the jail's root. */

			len = address(&sun, host_client);
			if (sendto(server, reply, sizeof(reply) - 1, 0,
				(struct sockaddr *)&sun,
				len) != (ssize_t)sizeof(reply) - 1)
				die("host reply to jail datagram client");

		}

	}

	wait_ok(pid);
}

static void
jail_file_mount(const char *source, const char *target, int nocache)
{
	pid_t pid = fork();

	if (pid < 0)
		die("jail file mount fork");

	if (!pid) {
		if (nocache)
			execl("/sbin/mount", "mount", "-t", "nullfs", "-o",
			    "nocache", source, target, (char *)NULL);
		else
			execl("/sbin/mount", "mount", "-t", "nullfs", source,
			    target, (char *)NULL);

		_exit(127);
	}

	wait_ok(pid);
}

static void
server_cloexec(int fd)
{
	if (fcntl(fd, F_SETFD, FD_CLOEXEC) < 0)
		die("server close-on-exec");

}

static void
jail_file_case(int type, const char *bindpath, const char *source,
    const char *target, const char *jail, const char *user,
    const char *inside_helper, const char *inside_alias,
    const char *inside_client, const char *host_client, int nocache)
{
	int first;
	int placeholder;
	int second;
	int third;

	stage("host binds original socket; file mount exposes it inside jail");
	first = rebind_listener(type, bindpath);
	server_cloexec(first);
	if (chmod(bindpath, 0666))
		die("socket permissions");

	placeholder = bound_socket(type, target);
	closefd(placeholder);
	jail_file_mount(source, target, nocache);
	jail_request(type, first, jail, user, inside_helper, inside_alias,
	    inside_client, host_client, 0);
	stage(
	    "replace server name; jailed file alias still reaches the old endpoint");
	if (unlink(bindpath))
		die("unlink host socket");

	second = rebind_listener(type, bindpath);
	server_cloexec(second);
	if (chmod(bindpath, 0666))
		die("replacement permissions");

	jail_request(type, first, jail, user, inside_helper, inside_alias,
	    inside_client, host_client, 0);
	stage("close original server; jail alias must return ECONNREFUSED");
	closefd(first);
	jail_request(type, -1, jail, user, inside_helper, inside_alias,
	    inside_client, host_client, 1);
	stage("ordinary file remount exposes replacement to jail client");
	file_alias_unmount(target);
	jail_file_mount(source, target, nocache);
	jail_request(type, second, jail, user, inside_helper, inside_alias,
	    inside_client, host_client, 0);
	stage(
	    "close replacement; jail observes detach, then another remount recovers");
	closefd(second);
	jail_request(type, -1, jail, user, inside_helper, inside_alias,
	    inside_client, host_client, 1);
	if (unlink(bindpath))
		die("unlink detached host socket");

	third = rebind_listener(type, bindpath);
	server_cloexec(third);
	if (chmod(bindpath, 0666))
		die("third socket permissions");

	file_alias_unmount(target);
	jail_file_mount(source, target, nocache);
	jail_request(type, third, jail, user, inside_helper, inside_alias,
	    inside_client, host_client, 0);
	file_alias_unmount(target);
	closefd(third);
}

struct jail_server {
	pid_t pid;
	int command, result;
};
static void
jail_server_loop(int type, const char *path, const char *replypath)
{
	int server = rebind_listener(type, path);

	if (chmod(path, 0666))
		die("jailed server permissions");

	put(STDOUT_FILENO, "R", 1);
	for (;;) {
		char command;
		ssize_t n;

		do {
			n = read(STDIN_FILENO, &command, 1);
		} while (n < 0 && errno == EINTR);

		check(n == 1, "jailed server command channel");
		if (command == 'Q') {
			closefd(server);
			put(STDOUT_FILENO, "Q", 1);
			return;

		}

		check(command == 'E', "jailed server exchange command");
		readable(server);
		if (type == SOCK_STREAM) {
			int peer = accepted(server);

			readable(peer);
			get(peer, payload, sizeof(payload) - 1);
			put(peer, reply, sizeof(reply) - 1);
			closefd(peer);
		} else {
			struct sockaddr_un sun;
			socklen_t len;
			char data[128];
			ssize_t size = recv(server, data, sizeof(data), 0);

			if (size < 0)
				die("jailed server recv");

			check(size == (ssize_t)sizeof(payload) - 1 &&
				!memcmp(data, payload, (size_t)size),
			    "jail-to-jail datagram bytes");

			len = address(&sun, replypath);
			if (sendto(server, reply, sizeof(reply) - 1, 0,
				(struct sockaddr *)&sun,
				len) != (ssize_t)sizeof(reply) - 1)
				die("jailed server reply via reverse nullfs directory");

		}

		put(STDOUT_FILENO, "D", 1);
	}

}

static struct jail_server
jail_server_start(int type, const char *jail, const char *user,
    const char *helper, const char *path, const char *replypath)
{
	pid_t pid;
	int command[2], result[2];

	if (pipe2(command, O_CLOEXEC) || pipe2(result, O_CLOEXEC))
		die("jailed server control pipes");

	pid = fork();
	if (pid < 0)
		die("jailed server fork");

	if (!pid) {
		if (dup2(command[0], STDIN_FILENO) < 0 ||
		    dup2(result[1], STDOUT_FILENO) < 0)
			_exit(126);

		execl("/usr/sbin/jexec", "jexec", "-U", user, jail, helper,
		    "jail-server", type == SOCK_STREAM ? "stream" : "dgram",
		    path, replypath, (char *)NULL);
		_exit(127);
	}

	closefd(command[0]);
	closefd(result[1]);
	get(result[0], "R", 1);
	return ((struct jail_server) { .pid = pid,
	    .command = command[1],
	    .result = result[0] });

}

static void
jail_server_stop(struct jail_server *server)
{
	put(server->command, "Q", 1);
	get(server->result, "Q", 1);
	wait_ok(server->pid);
	closefd(server->command);
	closefd(server->result);
}

static void
peer_request(int type, struct jail_server *server, const char *jail,
    const char *user, const char *helper, const char *alias, const char *client)
{
	pid_t pid;

	if (server)
		put(server->command, "E", 1);

	pid = fork();
	if (pid < 0)
		die("peer client fork");

	if (!pid) {
		execl("/usr/sbin/jexec", "jexec", "-U", user, jail, helper,
		    "jail-client", type == SOCK_STREAM ? "stream" : "dgram",
		    alias, client, server ? "exchange" : "refused",
		    (char *)NULL);
		_exit(127);
	}

	wait_ok(pid);
	if (server)
		get(server->result, "D", 1);

}

static void
jail_peer_case(int type, const char *hostpath, const char *source,
    const char *target, const char *serverjail, const char *serveruser,
    const char *serverhelper, const char *serverpath, const char *serverreply,
    const char *clientjail, const char *clientuser, const char *clienthelper,
    const char *clientalias, const char *clientpath, int nocache)
{
	struct jail_server first;
	int placeholder;
	struct jail_server second;
	struct jail_server third;

	stage("server binds inside jail A; host exposes socket file to jail B");
	first = jail_server_start(type, serverjail, serveruser, serverhelper,
	    serverpath, serverreply);
	placeholder = bound_socket(type, target);
	closefd(placeholder);
	jail_file_mount(source, target, nocache);
	peer_request(type, &first, clientjail, clientuser, clienthelper,
	    clientalias, clientpath);
	stage(
	    "replace server in jail A; file alias in jail B still reaches old server");
	if (unlink(hostpath))
		die("host unlinks jailed server name");

	second = jail_server_start(type, serverjail, serveruser, serverhelper,
	    serverpath, serverreply);
	peer_request(type, &first, clientjail, clientuser, clienthelper,
	    clientalias, clientpath);
	stage("stop original server in jail A; jail B observes ECONNREFUSED");
	jail_server_stop(&first);
	peer_request(type, NULL, clientjail, clientuser, clienthelper,
	    clientalias, clientpath);
	stage(
	    "ordinary remount connects jail B to replacement server in jail A");
	file_alias_unmount(target);
	jail_file_mount(source, target, nocache);
	peer_request(type, &second, clientjail, clientuser, clienthelper,
	    clientalias, clientpath);
	jail_server_stop(&second);
	peer_request(type, NULL, clientjail, clientuser, clienthelper,
	    clientalias, clientpath);
	stage("repeat server restart and file remount across distinct jails");
	if (unlink(hostpath))
		die("unlink stopped jailed server");

	third = jail_server_start(type, serverjail, serveruser, serverhelper,
	    serverpath, serverreply);
	file_alias_unmount(target);
	jail_file_mount(source, target, nocache);
	peer_request(type, &third, clientjail, clientuser, clienthelper,
	    clientalias, clientpath);
	file_alias_unmount(target);
	jail_server_stop(&third);
}

static void
watchdog(int sig)
{
	const char message[] =
	    "FAIL: IPC case timed out or was interrupted; terminating its own worker group\n";
	ssize_t ignored;

	stopped = sig;

	ignored = write(STDERR_FILENO, message, sizeof(message) - 1);
	(void)ignored;
	if (group_id > 0)
		kill(-(pid_t)group_id, SIGKILL);

}

static void
dispatch(int argc, char **argv)
{
	if (argc == 17 && !strcmp(argv[1], "jail-peer")) {
		jail_peer_case(!strcmp(argv[2], "stream") ? SOCK_STREAM :
							    SOCK_DGRAM,
		    argv[3], argv[4], argv[5], argv[6], argv[7], argv[8],
		    argv[9], argv[10], argv[11], argv[12], argv[13], argv[14],
		    argv[15], !strcmp(argv[16], "nocache"));
		return;

	}

	if (argc == 13 && !strcmp(argv[1], "jail-file")) {
		jail_file_case(!strcmp(argv[2], "stream") ? SOCK_STREAM :
							    SOCK_DGRAM,
		    argv[3], argv[4], argv[5], argv[6], argv[7], argv[8],
		    argv[9], argv[10], argv[11], !strcmp(argv[12], "nocache"));
		return;

	}

	if (argc == 2 && !strcmp(argv[1], "pipe")) {
		control_pipe();
		return;

	}

	if (argc == 3 && !strcmp(argv[1], "pair")) {
		control_pair(
		    !strcmp(argv[2], "stream") ? SOCK_STREAM : SOCK_DGRAM);
		return;

	}

	if (argc == 6 && !strcmp(argv[1], "fifo")) {
		fifo_case(!strcmp(argv[2], "create"), argv[3], argv[4],
		    !strcmp(argv[5], "blocking"));
		return;

	}

	if (argc == 6 && !strcmp(argv[1], "socket")) {
		socket_case(!strcmp(argv[2], "stream") ? SOCK_STREAM :
							 SOCK_DGRAM,
		    argv[3], argv[4], argv[5]);
		return;

	}

	if (argc == 3 && !strcmp(argv[1], "rebind")) {
		rebind_case(SOCK_STREAM, argv[2], argv[2], argv[2], argv[2],
		    NULL);
		return;

	}

	if (argc == 6 && !strcmp(argv[1], "rebind")) {
		rebind_case(SOCK_STREAM, argv[2], argv[3], argv[4], argv[5],
		    NULL);
		return;

	}

	if (argc == 7 && !strcmp(argv[1], "rebind")) {
		rebind_case(!strcmp(argv[2], "stream") ? SOCK_STREAM :
							 SOCK_DGRAM,
		    argv[3], argv[4], argv[5], argv[6], NULL);
		return;

	}

	if (argc == 8 && !strcmp(argv[1], "rebind-file")) {
		rebind_case(!strcmp(argv[2], "stream") ? SOCK_STREAM :
							 SOCK_DGRAM,
		    argv[3], argv[4], argv[5], argv[6], argv[7]);
		return;

	}

	fputs("Invalid IPC helper arguments\n", stderr);
	exit(2);
}

int
main(int argc, char **argv)
{
	unsigned seconds;
	const char *setting;
	pid_t pid;
	struct sigaction sa;
	siginfo_t info;
	int r;
	int status;

	if (argc == 5 && !strcmp(argv[1], "jail-server")) {
		signal(SIGPIPE, SIG_IGN);
		jail_server_loop(!strcmp(argv[2], "stream") ? SOCK_STREAM :
							      SOCK_DGRAM,
		    argv[3], argv[4]);
		return (0);

	}

	/* Do not create another process group under jexec: the outer supervisor
	 * must retain ownership of the client for timeout/error cleanup. */
	if (argc == 6 && !strcmp(argv[1], "jail-client")) {
		signal(SIGPIPE, SIG_IGN);
		jail_socket_client(!strcmp(argv[2], "stream") ? SOCK_STREAM :
								SOCK_DGRAM,
		    argv[3], argv[4], !strcmp(argv[5], "refused"));
		return (0);

	}

	setvbuf(stdout, NULL, _IOLBF, 0);
	seconds = 30;
	setting = getenv("IPC_TIMEOUT");
	if (setting) {
		char *end;
		unsigned long n = strtoul(setting, &end, 10);

		check(*setting && !*end && n >= 1 && n <= 3600,
		    "IPC_TIMEOUT must be 1..3600");
		seconds = (unsigned)n;
	}

	pid = fork();
	if (pid < 0)
		die("supervisor fork");

	if (!pid) {
		if (setpgid(0, 0))
			die("worker process group");

		signal(SIGPIPE, SIG_IGN);
		dispatch(argc, argv);
		exit(0);
	}

	if (setpgid(pid, pid) && errno != EACCES && errno != ESRCH)
		die("setpgid");

	group_id = pid;

	memset(&sa, 0, sizeof(sa));
	sa.sa_handler = watchdog;
	sigemptyset(&sa.sa_mask);
	if (sigaction(SIGALRM, &sa, NULL) || sigaction(SIGINT, &sa, NULL) ||
	    sigaction(SIGTERM, &sa, NULL))
		die("watchdog setup");

	alarm(seconds);

	do {
		r = waitid(P_PID, (id_t)pid, &info, WEXITED | WNOWAIT);
	} while (r < 0 && errno == EINTR);

	if (r < 0)
		die("waitid");

	alarm(0);
	/* Keep the leader unreaped until its process group is cleaned up. */
	if (kill(-pid, SIGKILL) && errno != ESRCH)
		die("worker group cleanup");

	do {
		r = waitpid(pid, &status, 0);
	} while (r < 0 && errno == EINTR);

	if (r < 0)
		die("waitpid supervisor");

	check(!stopped && WIFEXITED(status) && WEXITSTATUS(status) == 0,
	    "IPC worker completed successfully");
	puts("PASS: IPC case");
	return (0);

}
