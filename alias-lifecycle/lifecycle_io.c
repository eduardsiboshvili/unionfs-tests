/*-
 * Copyright (c) 2026 Eduard Siboshvili
 *
 * SPDX-License-Identifier: BSD-2-Clause
 */

/* Keep FreeBSD's default BSD visibility for sys/mount.h and nmount(). */
#if !defined(__FreeBSD__) && !defined(NULLFS_HOST_SYNTAX_CHECK)
#error This test uses FreeBSD nmount/unmount interfaces.
#endif
#include <sys/types.h>
#include <sys/uio.h>
#include <sys/mount.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <setjmp.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static sigjmp_buf bus_env;
static volatile sig_atomic_t bus_expected;

static void
die(const char *what)
{
	perror(what);
	exit(1);
}

static int
revoked(int error)
{
	return (error == EBADF || error == EIO || error == ENOENT ||
	    error == ENXIO || error == ESTALE);

}

static void
close_checked(int fd)
{
	if (close(fd) != 0 && !revoked(errno))
		die("close");

}

static void
pause_briefly(void)
{
	struct timespec ts = { 0, 1000000 };

	while (nanosleep(&ts, &ts) != 0 && errno == EINTR)
		;

}

static void
mount_null(const char *source, const char *target)
{
	struct iovec iov[8];
	char errmsg[256] = { 0 };
	const char *args[] = { "fstype", "nullfs", "fspath", target, "target",
		source, "errmsg", errmsg };
	size_t i;
	int error;

	for (i = 0; i < 8; i++) {
		iov[i].iov_base = (void *)args[i];
		iov[i].iov_len = i == 7 ? sizeof(errmsg) : strlen(args[i]) + 1;
	}

	if (nmount(iov, 8, 0) != 0) {
		error = errno;
		fprintf(stderr, "nmount %s -> %s: %s\n", source, target,
		    errmsg);
		errno = error;
		die("nmount");
	}

}

static void
bus_handler(int signo)
{
	if (bus_expected)
		siglongjmp(bus_env, 1);

	_exit(128 + signo);
}

static void
held(const char *path, int with_map)
{
	struct sigaction action;
	char *volatile mapping = MAP_FAILED;
	char byte;
	int fd;

	fd = open(path, O_RDWR | O_CLOEXEC);
	if (fd < 0)
		die("open held descriptor");

	if (with_map) {
		mapping = mmap(NULL, 9, PROT_READ | PROT_WRITE, MAP_SHARED, fd,
		    0);
		if (mapping == MAP_FAILED)
			die("mmap");

		mapping[0] = 'O';
		if (msync(mapping, 9, MS_SYNC) != 0)
			die("msync before forced unmount");

	}

	/* Prove that the open descriptor makes an ordinary unmount busy. */
	if (unmount(path, 0) == 0) {
		fprintf(stderr,
		    "ordinary unmount unexpectedly ignored the open fd\n");
		exit(1);
	}

	if (errno != EBUSY)
		die("ordinary unmount: expected EBUSY");

	if (unmount(path, MNT_FORCE) != 0)
		die("forced unmount");

	/* Revoked I/O may fail.  A retained lower mapping may remain usable. */
	if (pread(fd, &byte, 1, 0) < 0 && !revoked(errno))
		die("pread after forced unmount");

	byte = with_map ? 'O' : 'o';
	if (pwrite(fd, &byte, 1, 0) < 0 && !revoked(errno))
		die("pwrite after forced unmount");

	if (with_map) {
		memset(&action, 0, sizeof(action));
		action.sa_handler = bus_handler;
		sigemptyset(&action.sa_mask);
		if (sigaction(SIGBUS, &action, NULL) != 0)
			die("sigaction");

		if (sigsetjmp(bus_env, 1) == 0) {
			bus_expected = 1;
			byte = *(volatile char *)mapping;
			*(volatile char *)mapping = byte;
			bus_expected = 0;
			printf("mapping retained after forced unmount\n");
		} else {
			bus_expected = 0;
			printf(
			    "mapping revoked with SIGBUS after forced unmount\n");
		}

		if (munmap(mapping, 9) != 0)
			die("munmap");

	}

	close_checked(fd);
}

static void
worker(const char *path, int stopfd)
{
	char prefix[9], token;
	ssize_t count;
	int fd;

	if (fcntl(stopfd, F_SETFL, O_NONBLOCK) < 0)
		die("nonblocking stop pipe");

	for (;;) {
		count = read(stopfd, &token, 1);
		if (count >= 0)
			break;

		if (errno != EAGAIN && errno != EINTR)
			die("stop pipe");

		fd = open(path, O_RDWR | O_APPEND | O_CLOEXEC);
		if (fd < 0) {
			if (!revoked(errno))
				die("race open");

		} else {
			count = pread(fd, prefix, sizeof(prefix), 0);
			if (count < 0) {
				if (!revoked(errno))
					die("race pread");

			} else if (count == 9 &&
			    memcmp(prefix, "original\n", 9) == 0) {
				if (write(fd, "x", 1) < 0 && !revoked(errno))
					die("race write");

			} else if (!(count == 9 &&
				       memcmp(prefix, "covered!\n", 9) == 0)) {
				fprintf(stderr,
				    "unexpected prefix while racing %s\n",
				    path);
				exit(1);
			}

			close_checked(fd);
		}

		pause_briefly();
	}

	close(stopfd);
	_exit(0);
}

static void
race(const char *source, const char *a, const char *b, int cycles)
{
	pid_t children[5];
	int stop[2], i, j, fd, status, failed;

	if (pipe(stop) != 0)
		die("pipe");

	for (i = 0; i < 5; i++) {
		children[i] = fork();
		if (children[i] < 0)
			die("fork");

		if (children[i] == 0) {
			close(stop[1]);
			worker(i == 0 ? source : (i % 2 == 0 ? a : b), stop[0]);
		}

	}

	close(stop[0]);
	for (j = 0; j < cycles; j++) {
		mount_null(source, a);
		mount_null(source, b);
		pause_briefly();
		fd = open(a, O_RDWR | O_CLOEXEC);
		if (fd < 0)
			die("open keeper");

		if (unmount(a, 0) == 0) {
			fprintf(stderr, "ordinary unmount ignored keeper fd\n");
			exit(1);
		}

		if (errno != EBUSY)
			die("unmount a: expected EBUSY");

		if (unmount(a, MNT_FORCE) != 0)
			die("force a");

		close_checked(fd);
		if (unmount(b, 0) != 0) {
			if (errno != EBUSY)
				die("unmount b");

			if (unmount(b, MNT_FORCE) != 0)
				die("force b");

		}

	}

	close(stop[1]);
	failed = 0;
	for (i = 0; i < 5; i++) {
		if (waitpid(children[i], &status, 0) != children[i])
			die("waitpid");

		if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) {
			if (WIFSIGNALED(status))
				fprintf(stderr,
				    "race worker %d received signal %d\n", i,
				    WTERMSIG(status));
			else
				fprintf(stderr, "race worker %d failed\n", i);

			failed = 1;
		}

	}

	if (failed)
		exit(1);

}

int
main(int argc, char **argv)
{
	struct statfs *mounts;
	char *end;
	long cycles;
	int count, i;

	if (argc == 3 && strcmp(argv[1], "mounted") == 0) {
		count = getmntinfo(&mounts, MNT_NOWAIT);
		if (count == 0) {
			perror("getmntinfo");
			return (2);

		}

		for (i = 0; i < count; i++)
			if (strcmp(mounts[i].f_mntonname, argv[2]) == 0)
				return (0);

		return (1);

	}

	if (argc == 3 && strcmp(argv[1], "held-fd") == 0) {
		held(argv[2], 0);
		return (0);

	}

	if (argc == 3 && strcmp(argv[1], "held-map") == 0) {
		held(argv[2], 1);
		return (0);

	}

	if (argc == 6 && strcmp(argv[1], "race") == 0) {
		errno = 0;
		cycles = strtol(argv[5], &end, 10);
		if (errno || *end || cycles < 1 || cycles > 10000)
			return (2);

		race(argv[2], argv[3], argv[4], (int)cycles);
		return (0);

	}

	fprintf(stderr,
	    "usage: %s held-fd|held-map|mounted PATH\n"
	    "       %s race SOURCE ALIAS_A ALIAS_B CYCLES\n",
	    argv[0], argv[0]);
	return (2);

}
