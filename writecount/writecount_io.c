/*-
 * Copyright (c) 2026 Eduard Siboshvili
 *
 * SPDX-License-Identifier: BSD-2-Clause
 */

#define _POSIX_C_SOURCE 200809L
#include <sys/types.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
static pid_t sleeper = -1;
static void
cleanup(void)
{
	if (sleeper > 0) {
		kill(sleeper, SIGTERM);
		while (waitpid(sleeper, NULL, 0) < 0 && errno == EINTR) {
		}

		sleeper = -1;
	}

}

static void
fail(const char *what)
{
	perror(what);
	exit(1);
}

static void
check(int ok, const char *what)
{
	if (!ok) {
		fprintf(stderr, "FAIL: %s\n", what);
		exit(1);
	}

}

static int
exec_errno(const char *path)
{
	pid_t pid;
	int p[2], error = 0, status;
	ssize_t got;

	if (pipe(p))
		fail("pipe");

	if (fcntl(p[1], F_SETFD, FD_CLOEXEC) < 0)
		fail("fcntl CLOEXEC");

	pid = fork();
	if (pid < 0)
		fail("fork");

	if (!pid) {
		ssize_t ignored;

		close(p[0]);
		execl(path, path, "0", (char *)NULL);
		error = errno;
		ignored = write(p[1], &error, sizeof(error));
		(void)ignored;
		_exit(127);
	}

	close(p[1]);
	do {
		got = read(p[0], &error, sizeof(error));
	} while (got < 0 && errno == EINTR);

	close(p[0]);
	while (waitpid(pid, &status, 0) < 0)
		if (errno != EINTR)
			fail("waitpid");

	check(got == 0 || got == (ssize_t)sizeof(error), "exec result pipe");
	if (got == 0)
		error = 0;

	if (!error)
		check(WIFEXITED(status) && WEXITSTATUS(status) == 0,
		    "successful exec child status");

	return (error);

}

static void
exec_check(const char *path, int expected)
{
	int error = exec_errno(path);

	if (error != expected) {
		fprintf(stderr,
		    "FAIL: exec %s: expected errno %d, got %d (%s)\n", path,
		    expected, error, strerror(error));
		exit(1);
	}

}

static void
open_busy(const char *path)
{
	int fd = open(path, O_WRONLY);
	int error = errno;

	if (fd >= 0)
		close(fd);

	check(fd < 0 && error == ETXTBSY,
	    "writer open must fail ETXTBSY while executable runs");
}

int
main(int argc, char **argv)
{
	int i;
	int mmap_expected;
	int fd;
	void *map;
	const char *alias, *physical;
	int ready;
	int rc;

	atexit(cleanup);
	if (argc == 3 && !strcmp(argv[1], "copyup")) {
		int fd = open(argv[2], O_WRONLY);

		if (fd < 0)
			fail("copy-up open");

		if (close(fd))
			fail("copy-up close");

		puts(
		    "writecount: write-open copy-up without changing file bytes: PASS");
		return (0);

	}

	if (argc == 3 && !strcmp(argv[1], "probe-mmap")) {
		void *map;
		int error;
		int fd = open(argv[2], O_RDWR);

		if (fd < 0)
			fail("baseline writer open");

		map = mmap(NULL, 1, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
		if (map == MAP_FAILED)
			fail("baseline mmap");

		if (close(fd))
			fail("baseline writer close");

		error = exec_errno(argv[2]);
		check(error == 0 || error == ETXTBSY,
		    "baseline mmap exec must succeed or fail ETXTBSY");
		if (munmap(map, 1))
			fail("baseline munmap");

		exec_check(argv[2], 0);
		puts(error == 0 ? "mmap-allows-exec" : "mmap-blocks-exec");
		return (0);

	}

	if (argc != 3 && argc != 4) {
		fprintf(stderr,
		    "usage: %s ALIAS PHYSICAL [mmap-blocks-exec|mmap-allows-exec] | copyup ALIAS | probe-mmap PHYSICAL\n",
		    argv[0]);
		return (2);

	}

	mmap_expected = ETXTBSY;
	if (argc == 4) {
		if (!strcmp(argv[3], "mmap-allows-exec"))
			mmap_expected = 0;
		else if (strcmp(argv[3], "mmap-blocks-exec")) {
			fputs("Invalid mmap expectation\n", stderr);
			return (2);

		}

	}

	alias = argv[1];
	physical = argv[2];
	exec_check(alias, 0);
	exec_check(physical, 0);
	fd = open(alias, O_WRONLY);
	if (fd < 0)
		fail("writer open");

	exec_check(physical, ETXTBSY);
	exec_check(alias, ETXTBSY);
	if (close(fd))
		fail("writer close");

	exec_check(physical, 0);
	puts(
	    "writecount: alias writer blocks physical and alias exec; close releases the count: PASS");
	sleeper = fork();
	if (sleeper < 0)
		fail("fork sleeper");

	if (!sleeper) {
		int i;

		for (i = 0; i < 500; i++) {
			struct timespec delay;

			execl(physical, physical, "30", (char *)NULL);
			if (errno != ETXTBSY)
				_exit(127);

			delay = (struct timespec) { .tv_nsec = 1000000 };
			nanosleep(&delay, NULL);
		}

		_exit(127);
	}

	ready = 0;
	for (i = 0; i < 500; i++) {
		int error;
		int status;
		pid_t r;
		struct timespec delay;

		fd = open(physical, O_WRONLY);
		error = errno;
		if (fd >= 0)
			close(fd);

		if (fd < 0 && error == ETXTBSY) {
			ready = 1;
			break;
		}

		r = waitpid(sleeper, &status, WNOHANG);
		check(r == 0,
		    "executable child remains alive during synchronization");
		delay = (struct timespec) { .tv_nsec = 10000000 };
		nanosleep(&delay, NULL);
	}

	check(ready, "physical executable started");
	open_busy(alias);
	errno = 0;
	rc = truncate(alias, 0);
	check(rc < 0 && errno == ETXTBSY,
	    "truncate must fail ETXTBSY while executable runs");
	cleanup();
	exec_check(physical, 0);
	exec_check(alias, 0);
	puts(
	    "writecount: running physical executable blocks alias open/truncate; failed opens leak no counts: PASS");
	fd = open(alias, O_RDWR);
	if (fd < 0)
		fail("mmap writer open");

	map = mmap(NULL, 1, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	if (map == MAP_FAILED)
		fail("mmap");

	if (close(fd))
		fail("mmap writer close");

	exec_check(physical, mmap_expected);
	exec_check(alias, mmap_expected);
	if (munmap(map, 1))
		fail("munmap");

	exec_check(physical, 0);
	exec_check(alias, 0);
	if (mmap_expected == ETXTBSY)
		puts(
		    "writecount: writable mmap blocks physical and alias exec after FD close; munmap releases the count: PASS");
	else
		puts(
		    "writecount: writable mmap permits physical and alias exec, matching the measured physical tmpfs baseline: PASS");

	return (0);

}
