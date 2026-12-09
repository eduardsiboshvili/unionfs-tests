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
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static void
die(const char *what)
{
	perror(what);
	exit(1);
}

static void
append(const char *path)
{
	int fd;

	fd = open(path, O_WRONLY | O_APPEND);
	if (fd < 0)
		die("open append");

	if (write(fd, "changed\n", 8) != 8)
		die("write");

	if (close(fd) != 0)
		die("close");

}

int
main(int argc, char **argv)
{
	pid_t children[8];
	char token, *mapping;
	int fd, gate[2], i, j, status, failed;

	if (argc != 3 && !(argc == 4 && strcmp(argv[1], "parallel") == 0)) {
		fprintf(stderr,
		    "usage: %s parallel|held-read|mmap PATH [SECOND_PARALLEL_PATH]\n",
		    argv[0]);
		return (2);

	}

	if (strcmp(argv[1], "parallel") == 0) {
		if (pipe(gate) != 0)
			die("pipe");

		for (i = 0; i < 8; i++) {
			children[i] = fork();
			if (children[i] < 0)
				die("fork");

			if (children[i] != 0)
				continue;

			close(gate[1]);
			/* Parent closes the gate only after all workers exist.
			 */
			if (read(gate[0], &token, 1) != 0)
				die("gate");

			close(gate[0]);
			for (j = 0; j < 128; j++)
				append(argc == 4 && (i & 1) != 0 ? argv[3] :
								   argv[2]);

			_exit(0);
		}

		close(gate[0]);
		close(gate[1]);
		failed = 0;
		for (i = 0; i < 8; i++) {
			if (waitpid(children[i], &status, 0) != children[i])
				die("waitpid");

			if (!WIFEXITED(status) || WEXITSTATUS(status) != 0)
				failed = 1;

		}

		return (failed);

	}

	if (strcmp(argv[1], "held-read") == 0) {
		fd = open(argv[2], O_RDONLY);
		if (fd < 0)
			die("open reader");

		if (read(fd, &token, 1) != 1 || token != 'o')
			return (1);

		append(argv[2]);
		/* Exercise the original reader and close path after copy-up. */
		if (pread(fd, &token, 1, 0) != 1 || token != 'o')
			return (1);

		if (close(fd) != 0)
			die("close reader");

		return (0);

	}

	if (strcmp(argv[1], "mmap") == 0) {
		fd = open(argv[2], O_RDWR);
		if (fd < 0)
			die("open mmap");

		mapping = mmap(NULL, 9, PROT_READ | PROT_WRITE, MAP_SHARED, fd,
		    0);
		if (mapping == MAP_FAILED)
			die("mmap");

		mapping[0] = 'O';
		if (msync(mapping, 9, MS_SYNC) != 0)
			die("msync");

		if (munmap(mapping, 9) != 0 || close(fd) != 0)
			die("close mmap");

		return (0);

	}

	fprintf(stderr, "unknown mode: %s\n", argv[1]);
	return (2);

}
