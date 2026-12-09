/*-
 * Copyright (c) 2026 Eduard Siboshvili
 *
 * SPDX-License-Identifier: BSD-2-Clause
 */

#define _POSIX_C_SOURCE 200809L
#include <sys/types.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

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
closefd(int fd)
{
	if (close(fd))
		die("close");

}

static void
contents(int fd, const char *expected)
{
	char data[128];
	ssize_t n = pread(fd, data, sizeof(data), 0);

	if (n < 0)
		die("pread");

	check(n == (ssize_t)strlen(expected) &&
		!memcmp(data, expected, (size_t)n),
	    "FD contents differ");
}

static void
path_contents(const char *p, const char *expected)
{
	int fd = open(p, O_RDONLY);

	if (fd < 0)
		die("open read alias");

	contents(fd, expected);
	closefd(fd);
}

#define DENIED(label, expression, expected)                                \
	do {                                                               \
		errno = 0;                                                 \
		int r = (expression);                                      \
		int e = errno;                                             \
		if (r != -1 || e != (expected)) {                          \
			fprintf(stderr,                                    \
			    "FAIL: %s: result=%d errno=%d, expected %d\n", \
			    label, r, e, expected);                        \
			exit(1);                                           \
		}                                                          \
	} while (0)
int
main(int argc, char **argv)
{
	check(geteuid() != 0, "helper must run as a non-root jail user");
	if (argc == 5 && !strcmp(argv[1], "permissions")) {
		int i;

		for (i = 2; i <= 3; i++) {
			DENIED("read root-private file",
			    open(argv[i], O_RDONLY), EACCES);
			DENIED("write root-private file",
			    open(argv[i], O_WRONLY), EACCES);
			DENIED("truncate root-private file",
			    truncate(argv[i], 0), EACCES);
		}

		DENIED("chown own file to root", chown(argv[4], 0, 0), EPERM);
		puts(
		    "PASS: exact access/ownership denials through unionfs and a file alias");
		return (0);

	}

	if (argc != 4) {
		fprintf(stderr,
		    "Usage: %s held|mmap READ_ALIAS WRITE_ALIAS | permissions PRIVATE_ALIAS PRIVATE_DIRECT OWN_FILE\n",
		    argv[0]);
		return (2);

	}

	if (!strcmp(argv[1], "held")) {
		pid_t pid;
		int status;
		int reader = open(argv[2], O_RDONLY);

		if (reader < 0)
			die("open held reader");

		contents(reader, "original\n");
		pid = fork();
		if (pid < 0)
			die("fork writer");

		if (!pid) {
			int writer;

			closefd(reader);
			writer = open(argv[3], O_WRONLY | O_APPEND);
			if (writer < 0)
				die("open copy-up writer");

			check(write(writer, "changed\n", 8) == 8,
			    "append through sibling alias");
			closefd(writer);
			_exit(0);
		}

		while (waitpid(pid, &status, 0) < 0)
			if (errno != EINTR)
				die("waitpid");

		check(WIFEXITED(status) && WEXITSTATUS(status) == 0,
		    "copy-up writer child");
		contents(reader, "original\nchanged\n");
		closefd(reader);
		path_contents(argv[2], "original\nchanged\n");
		path_contents(argv[3], "original\nchanged\n");
		puts(
		    "PASS: reader FD held across copy-up by another process through a sibling file alias");
		return (0);

	}

	if (!strcmp(argv[1], "mmap")) {
		char *map;
		int fd = open(argv[3], O_RDWR);

		if (fd < 0)
			die("open mmap writer");

		map = mmap(NULL, 9, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
		if (map == MAP_FAILED)
			die("mmap");

		closefd(fd);
		check(!memcmp(map, "original\n", 9), "initial mapped bytes");
		map[0] = 'O';
		if (msync(map, 9, MS_SYNC))
			die("msync");

		path_contents(argv[2], "Original\n");
		path_contents(argv[3], "Original\n");
		if (munmap(map, 9))
			die("munmap");

		puts(
		    "PASS: writable shared mmap survives FD close and is visible through sibling aliases");
		return (0);

	}

	return (2);

}
