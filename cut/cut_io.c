/*-
 * Copyright (c) 2026 Eduard Siboshvili
 *
 * SPDX-License-Identifier: BSD-2-Clause
 */

/* Keep FreeBSD's default visibility for mount(2) and sysctl interfaces. */
#include <sys/types.h>
#include <sys/mount.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <limits.h>
#include <setjmp.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static sigjmp_buf map_env;
static volatile sig_atomic_t map_bus_ok;

static void
die(const char *what)
{
	perror(what);
	exit(1);
}

static void
delay_ms(long ms)
{
	struct timespec ts = { ms / 1000, (ms % 1000) * 1000000 };

	while (nanosleep(&ts, &ts) != 0 && errno == EINTR)
		;

}

static int
revoked(int error)
{
	return (error == EBADF || error == EIO || error == ENOENT ||
	    error == ENXIO || error == ESTALE || error == ENOTDIR);

}

static int
mounted(const char *path)
{
	struct statfs *list;
	int n, i;

	n = getmntinfo(&list, MNT_NOWAIT);
	if (n == 0) {
		perror("getmntinfo");
		exit(2); /* Distinguish inventory failure from an absent mount.
			  */
	}

	for (i = 0; i < n; i++)
		if (strcmp(path, list[i].f_mntonname) == 0)
			return (1);

	return (0);

}

static void
close_fd(int fd, int allow_revoked)
{
	if (close(fd) != 0 && !(allow_revoked && revoked(errno)))
		die("close");

}

static void
probe_fd(int fd, int allow_revoked)
{
	char prefix[9];
	ssize_t n;

	do {
		n = pread(fd, prefix, sizeof(prefix), 0);
	} while (n < 0 && errno == EINTR);

	if (n < 0 && allow_revoked && revoked(errno)) {
		printf("HELD: descriptor revoked: %s\n", strerror(errno));
		return;

	}

	if (n < 0)
		die("held pread");

	if (n != 9 || memcmp(prefix, "original\n", 9) != 0) {
		fprintf(stderr,
		    "held descriptor returned unexpected contents\n");
		exit(1);
	}

	puts("HELD: descriptor still reads its original file");
}

static void
probe_path(const char *path)
{
	int fd;

	fd = open(path, O_RDONLY | O_CLOEXEC);
	if (fd < 0)
		die("probe open");

	probe_fd(fd, 0);
	close_fd(fd, 0);
}

static void
probe_write(int fd, int allow_revoked)
{
	ssize_t n;

	do {
		n = pwrite(fd, "o", 1, 0);
	} while (n < 0 && errno == EINTR);

	if (n == 1) {
		puts("HELD: writable descriptor retained");
		return;

	}

	if (n < 0 && allow_revoked && revoked(errno)) {
		printf("HELD: write revoked: %s\n", strerror(errno));
		return;

	}

	die("held pwrite");
}

static void
bus_handler(int sig)
{
	if (map_bus_ok)
		siglongjmp(map_env, 1);

	_exit(128 + sig);
}

static void
probe_map(char *mapping, int allow_revoked)
{
	struct sigaction sa;
	volatile char byte;

	memset(&sa, 0, sizeof(sa));
	sa.sa_handler = bus_handler;
	sigemptyset(&sa.sa_mask);
	if (sigaction(SIGBUS, &sa, NULL) != 0)
		die("sigaction");

	if (sigsetjmp(map_env, 1) == 0) {
		map_bus_ok = allow_revoked;
		byte = *(volatile char *)mapping;
		if (byte != 'o') {
			fprintf(stderr, "mapping returned unexpected byte\n");
			exit(1);
		}

		*(volatile char *)mapping = byte;
		map_bus_ok = 0;
		puts("HELD: writable mapping retained");
	} else {
		map_bus_ok = 0;
		puts("HELD: mapping revoked with SIGBUS");
	}

	if (munmap(mapping, 9) != 0)
		die("munmap");

}

static void
dump_race_read(const char *label, const char *path, ssize_t n,
    const char *prefix, int error)
{
	ssize_t i;

	fprintf(stderr, "RACE READ: %s path=%s n=%jd errno=%d hex=", label,
	    path, (intmax_t)n, error);
	for (i = 0; i < n && i < 9; i++)
		fprintf(stderr, "%02x", (unsigned char)prefix[i]);

	fputc('\n', stderr);
}

static void
race_contents_error(int fd, const char *path, ssize_t n, const char *prefix)
{
	struct stat st;
	char again[9];
	ssize_t next;
	int error;

	fprintf(stderr, "unexpected race contents: %s\n", path);
	dump_race_read("first", path, n, prefix, 0);
	if (fstat(fd, &st) == 0) {
		fprintf(stderr, "RACE FD: dev=%ju ino=%ju size=%jd mode=%jo\n",
		    (uintmax_t)st.st_dev, (uintmax_t)st.st_ino,
		    (intmax_t)st.st_size, (uintmax_t)st.st_mode);
	} else {
		error = errno;
		fprintf(stderr, "RACE FD: fstat errno=%d (%s)\n", error,
		    strerror(error));
	}

	/* Diagnostic only: even a successful reread cannot turn FAIL into PASS.
	 */
	next = pread(fd, again, sizeof(again), 0);
	error = next < 0 ? errno : 0;
	dump_race_read("same-fd-reread", path, next, again, error);
	exit(1);
}

/* Workers never create files and never write through a covered placeholder. */
static void
worker(const char *path, int stopfd, int readyfd, atomic_int *cut_active)
{
	char token, prefix[9];
	ssize_t n;
	int fd, error, first = 1, reported_busy = 0;

	if (fcntl(stopfd, F_SETFL, O_NONBLOCK) < 0)
		die("stop pipe nonblock");

	for (;;) {
		n = read(stopfd, &token, 1);
		if (n >= 0)
			break;

		if (errno != EAGAIN && errno != EINTR)
			die("stop pipe");

		fd = open(path, O_RDWR | O_APPEND | O_CLOEXEC);
		if (fd < 0) {
			error = errno;
			if (error == EBUSY && atomic_load(cut_active) != 0) {
				if (!reported_busy) {
					printf(
					    "RACE: open EBUSY during forced unmount: %s\n",
					    path);
					reported_busy = 1;
				}

			} else if (!revoked(error) && error != EINTR) {
				errno = error;
				die("race open");
			}

		} else {
			n = pread(fd, prefix, sizeof(prefix), 0);
			if (n < 0) {
				if (!revoked(errno) && errno != EINTR)
					die("race pread");

			} else if (n == 9 &&
			    memcmp(prefix, "original\n", 9) == 0) {
				n = write(fd, "x", 1);
				if (n != 1 &&
				    !(n < 0 &&
					(revoked(errno) || errno == EINTR)))
					die("race append");

			} else if (!(n == 9 &&
				       memcmp(prefix, "covered!\n", 9) == 0)) {
				race_contents_error(fd, path, n, prefix);
			}

			close_fd(fd, 1);
		}

		if (first) {
			if (write(readyfd, "R", 1) != 1)
				die("ready pipe");

			close(readyfd);
			first = 0;
		}

		delay_ms(1);
	}

	close(stopfd);
	_exit(0);
}

/* Exit 10 denotes an expected EBUSY; all post-operation I/O still ran. */
static int
exercise(char **a)
{
	const char *cut = a[0], *mode = a[1], *state = a[2];
	const char *paths[4] = { a[4], a[5], a[6], a[7] };
	pid_t children[4];
	atomic_int *cut_active = MAP_FAILED;
	char *mapping = MAP_FAILED, token;
	int stop[2], ready[2], fds[2] = { -1, -1 };
	int i, status, failed = 0, result, saved_errno;
	int expect_busy = atoi(a[3]), is_busy, allow;
	int affected[2] = { atoi(a[8]), atoi(a[9]) };
	int racing = strcmp(state, "race") == 0 ||
	    strcmp(state, "race-map") == 0;
	int with_map = strcmp(state, "mmap") == 0 ||
	    strcmp(state, "race-map") == 0;

	if (strcmp(state, "idle") != 0) {
		fds[0] = open(paths[0],
		    (with_map || strcmp(state, "held") == 0 ? O_RDWR :
							      O_RDONLY) |
			O_CLOEXEC);
		fds[1] = open(paths[1], O_RDONLY | O_CLOEXEC);
		if (fds[0] < 0 || fds[1] < 0)
			die("open held descriptors");

		probe_fd(fds[0], 0);
		probe_fd(fds[1], 0);
	}

	if (with_map) {
		mapping = mmap(NULL, 9, PROT_READ | PROT_WRITE, MAP_SHARED,
		    fds[0], 0);
		if (mapping == MAP_FAILED)
			die("mmap");

		mapping[0] = 'o';
		if (msync(mapping, 9, MS_SYNC) != 0)
			die("msync before cut");

	}

	if (racing) {
		cut_active = mmap(NULL, sizeof(*cut_active),
		    PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANON, -1, 0);
		if (cut_active == MAP_FAILED)
			die("mmap cut phase");

		atomic_init(cut_active, 0);
		if (pipe(stop) != 0 || pipe(ready) != 0)
			die("pipe");

		for (i = 0; i < 4; i++) {
			children[i] = fork();
			if (children[i] < 0)
				die("fork");

			if (children[i] == 0) {
				close(stop[1]);
				close(ready[0]);
				if (fds[0] >= 0)
					close(fds[0]);

				if (fds[1] >= 0)
					close(fds[1]);

				if (mapping != MAP_FAILED)
					munmap(mapping, 9);

				worker(paths[i], stop[0], ready[1], cut_active);
			}

		}

		close(stop[0]);
		close(ready[1]);
		for (i = 0; i < 4; i++) {
			ssize_t n;

			do {
				n = read(ready[0], &token, 1);
			} while (n < 0 && errno == EINTR);

			if (n != 1)
				die("worker failed before ready");

		}

		close(ready[0]);
	}

	printf("UNMOUNT BEGIN: mode=%s state=%s path=%s expected=%s\n", mode,
	    state, cut, expect_busy ? "EBUSY" : "success");
	/* insmntque1 may reject new vnodes once forced unmount begins. */
	if (racing && strcmp(mode, "normal") != 0 && !expect_busy)
		atomic_store(cut_active, 1);

	result = unmount(cut, strcmp(mode, "normal") == 0 ? 0 : MNT_FORCE);
	saved_errno = result < 0 ? errno : 0;
	if (racing && result != 0)
		atomic_store(cut_active, 0);

	is_busy = result < 0 && saved_errno == EBUSY;
	printf("UNMOUNT END: result=%d errno=%d (%s)\n", result, saved_errno,
	    saved_errno ? strerror(saved_errno) : "success");
	if ((expect_busy && !is_busy) || (!expect_busy && result != 0))
		failed = 1;

	if (racing) {
		/* Keep I/O racing briefly after unmount returns as well. */
		delay_ms(10);
		close(stop[1]);
		for (i = 0; i < 4; i++) {
			pid_t p;

			do {
				p = waitpid(children[i], &status, 0);
			} while (p < 0 && errno == EINTR);

			if (p < 0)
				die("waitpid");

			if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) {
				fprintf(stderr, "worker %d failed, status=%d\n",
				    i, status);
				if (WIFEXITED(status))
					fprintf(stderr,
					    "worker %d exit=%d path=%s\n", i,
					    WEXITSTATUS(status), paths[i]);
				else if (WIFSIGNALED(status))
					fprintf(stderr,
					    "worker %d signal=%d path=%s\n", i,
					    WTERMSIG(status), paths[i]);

				failed = 1;
			}

		}

		if (munmap(cut_active, sizeof(*cut_active)) != 0)
			die("munmap cut phase");

	}

	if (with_map) {
		allow = result == 0 && affected[0];
		probe_map(mapping, allow);
	}

	for (i = 0; i < 2; i++) {
		if (fds[i] < 0)
			continue;

		allow = result == 0 && affected[i];
		probe_fd(fds[i], allow);
		if (i == 0 && (with_map || strcmp(state, "held") == 0))
			probe_write(fds[i], allow);

		close_fd(fds[i], allow);
	}

	return (failed ? 1 : (is_busy ? 10 : 0));

}

static int
settle(const char *filename)
{
	struct view {
		char label[32], path[1024];
		int gone;
	} views[64];
	FILE *f;
	int n = 0, i, attempt, ok;

	f = fopen(filename, "r");
	if (f == NULL)
		die("open expected mount table");
	while (n < 64 &&
	    fscanf(f, "%31s %1023s %d", views[n].label, views[n].path,
		&views[n].gone) == 3)
		n++;

	if (!feof(f) || n == 0) {
		fprintf(stderr, "invalid expected mount table\n");
		exit(1);
	}

	fclose(f);
	for (attempt = 0; attempt < 200; attempt++) {
		ok = 1;
		for (i = 0; i < n; i++)
			if (mounted(views[i].path) != !views[i].gone)
				ok = 0;

		if (ok)
			break;

		delay_ms(50);
	}

	for (i = 0; i < n; i++)
		printf("MOUNTSTATE: %s present=%d expected=%d %s\n",
		    views[i].label, mounted(views[i].path), !views[i].gone,
		    views[i].path);

	return (!ok);

}

int
main(int argc, char **argv)
{
	setvbuf(stdout, NULL, _IOLBF, 0);
	if (argc == 3 && strcmp(argv[1], "mounted") == 0)
		return (mounted(argv[2]) ? 0 : 1);

	if (argc == 3 && strcmp(argv[1], "probe") == 0) {
		probe_path(argv[2]);
		return (0);

	}

	if (argc == 3 && strcmp(argv[1], "settle") == 0)
		return (settle(argv[2]));

	if (argc == 12 && strcmp(argv[1], "exercise") == 0)
		return (exercise(argv + 2));

	fprintf(stderr,
	    "usage: %s mounted|probe|settle PATH\n"
	    "       %s exercise CUT MODE STATE EXPECT_BUSY TOP_C TOP_B LOW_FILE MID_FILE AFFECT_C AFFECT_B\n",
	    argv[0], argv[0]);
	return (2);

}
