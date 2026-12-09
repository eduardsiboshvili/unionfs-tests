/*-
 * Copyright (c) 2026 Eduard Siboshvili
 *
 * SPDX-License-Identifier: BSD-2-Clause
 */

#define _POSIX_C_SOURCE 200809L
#include <sys/types.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static void
fail(const char *s)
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

static int
call_fsync(int fd)
{
	if (fsync(fd) == 0)
		return (0);

	return (errno);

}

static int
call_ioctl(int fd)
{
	if (ioctl(fd, _IO('U', 127), NULL) == 0)
		return (0);

	return (errno);

}

static void
compare(int actual, int expected, const char *s)
{
	if (actual != expected) {
		fprintf(stderr, "FAIL: %s: got %d, physical baseline %d\n", s,
		    actual, expected);
		exit(1);
	}

}

int
main(int argc, char **argv)
{
	int fd;
	int p[2];
	pid_t child;
	int status;

	if (argc != 4 ||
	    (strcmp(argv[3], "existing") && strcmp(argv[3], "copyup"))) {
		fprintf(stderr, "Usage: %s ALIAS PHYSICAL existing|copyup\n",
		    argv[0]);
		return (2);

	}

	fd = open(argv[1], O_RDONLY);
	if (fd < 0)
		fail("open inherited descriptor");

	if (pipe(p))
		fail("pipe");

	child = fork();
	if (child < 0)
		fail("fork");

	if (child == 0) {
		char token;
		ssize_t n;
		int native;
		struct pollfd pf[2];
		char a[64], b[64];
		ssize_t na, nb;

		close(p[1]);

		do {
			n = read(p[0], &token, 1);
		} while (n < 0 && errno == EINTR);

		check(n == 1, "parent completed copy-up");
		close(p[0]);
		native = open(argv[2], O_RDONLY);
		if (native < 0)
			fail("open physical baseline");

		compare(call_fsync(fd), call_fsync(native),
		    "inherited FD fsync");
		compare(call_ioctl(fd), call_ioctl(native),
		    "inherited FD ioctl");

		pf[0] = (struct pollfd) { .fd = fd, .events = POLLIN };
		pf[1] = (struct pollfd) { .fd = native, .events = POLLIN };
		if (poll(pf, 2, 0) < 0)
			fail("poll");

		compare(pf[0].revents, pf[1].revents,
		    "inherited FD poll events");

		na = read(fd, a, sizeof(a));
		nb = read(native, b, sizeof(b));
		check(na >= 0 && nb >= 0, "read aliases");
		check(na == nb && !memcmp(a, b, (size_t)na),
		    "inherited FD read follows current backing");
		if (close(native) || close(fd))
			fail("child close");

		puts(
		    "PASS: child inherited FD fsync/ioctl/poll/read match current physical backing");
		fflush(stdout);
		_exit(0);
	}

	close(p[0]);
	if (!strcmp(argv[3], "copyup")) {
		int writer = open(argv[1], O_WRONLY | O_APPEND);

		if (writer < 0)
			fail("copy-up writer open");

		check(write(writer, "changed\n", 8) == 8,
		    "copy-up writer append");
		if (close(writer))
			fail("copy-up writer close");

	}

	check(write(p[1], "x", 1) == 1, "signal child");
	close(p[1]);
	if (close(fd))
		fail("parent close");

	while (waitpid(child, &status, 0) < 0)
		if (errno != EINTR)
			fail("waitpid");

	check(WIFEXITED(status) && WEXITSTATUS(status) == 0,
	    "inherited FD child status");
	return (0);

}
