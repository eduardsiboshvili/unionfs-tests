/*-
 * Copyright (c) 2026 Eduard Siboshvili
 *
 * SPDX-License-Identifier: BSD-2-Clause
 */

/* FreeBSD default feature visibility is needed for unmount/jail interfaces. */
#include <sys/param.h>
#include <sys/types.h>
#include <sys/jail.h>
#include <sys/mount.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <jail.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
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

static int
revoked(int e)
{
	return (
	    e == EBADF || e == EIO || e == ENOENT || e == ENXIO || e == ESTALE);

}

static void
token_write(int fd, char token)
{
	ssize_t n;

	do {
		n = write(fd, &token, 1);
	} while (n < 0 && errno == EINTR);

	check(n == 1, "control pipe write");
}

static char
token_read(int fd)
{
	char token;
	ssize_t n;

	do {
		n = read(fd, &token, 1);
	} while (n < 0 && errno == EINTR);

	check(n == 1, "worker/control pipe closed before completion");
	return (token);

}

static void
close_fd(int fd, int allow_revoked)
{
	if (close(fd) && !(allow_revoked && revoked(errno)))
		die("close held FD");

}

static void
check_fd(int fd, const char *expected, int allow_revoked)
{
	ssize_t w;
	char data[9];
	ssize_t n;

	do {
		n = pread(fd, data, 9, 0);
	} while (n < 0 && errno == EINTR);

	if (n < 0 && allow_revoked && revoked(errno)) {
		fprintf(stderr, "HELD FD: revoked (%s)\n", strerror(errno));
		return;

	}

	if (n < 0)
		die("held pread");

	check(n == 9 && !memcmp(data, expected, 9), "held FD changed bytes");

	do {
		w = pwrite(fd, expected, 1, 0);
	} while (w < 0 && errno == EINTR);

	if (w < 0 && allow_revoked && revoked(errno)) {
		fprintf(stderr, "HELD FD: write revoked (%s)\n",
		    strerror(errno));
		return;

	}

	if (w < 0)
		die("held pwrite");

	check(w == 1, "held pwrite length");
	fprintf(stderr, "HELD FD: original backing remains usable\n");
}

static void
bus_handler(int sig)
{
	const char message[] =
	    "FAIL: SIGBUS while the physical backing filesystem remains mounted\n";
	ssize_t ignored = write(STDERR_FILENO, message, sizeof(message) - 1);

	(void)ignored;
	_exit(128 + sig);
}

static int
worker(const char *path, const char *state, const char *mode)
{
	int fd;
	char *map;
	const char *expected;
	int allow_revoked;

	check(geteuid() != 0, "worker must be a non-root jail user");
	fd = open(path, O_RDWR);
	if (fd < 0)
		die("worker open");

	check_fd(fd, "original\n", 0);
	map = MAP_FAILED;
	expected = "original\n";
	if (strcmp(state, "fd")) {
		struct sigaction sa;

		memset(&sa, 0, sizeof(sa));
		sa.sa_handler = bus_handler;
		sigemptyset(&sa.sa_mask);
		if (sigaction(SIGBUS, &sa, NULL))
			die("sigaction");

		map = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, fd,
		    0);
		if (map == MAP_FAILED)
			die("worker mmap");

		check(!memcmp(map, "original\n", 9), "initial mapped bytes");
		map[0] = 'O';
		if (msync(map, 4096, MS_SYNC))
			die("initial msync");

		expected = "Original\n";
		if (!strcmp(state, "map")) {
			close_fd(fd, 0);
			fd = -1;
		}

	}

	fprintf(stderr, "WORKER READY: uid=%u state=%s; copy-up complete\n",
	    (unsigned)geteuid(), state);
	token_write(STDOUT_FILENO, 'R');
	check(token_read(STDIN_FILENO) == 'C', "check command");
	allow_revoked = !strcmp(mode, "force");
	if (fd >= 0)
		check_fd(fd, expected, allow_revoked);

	if (map != MAP_FAILED) {
		check(!memcmp(map, expected, 9),
		    "mapped contents after logical unmount");
		map[0] = expected[0];
		if (msync(map, 4096, MS_SYNC))
			die("msync after logical unmount");

		fprintf(stderr,
		    "HELD MMAP: native backing remains usable after logical unmount\n");
	}

	token_write(STDOUT_FILENO, 'C');
	check(token_read(STDIN_FILENO) == 'X', "release command");
	if (map != MAP_FAILED && munmap(map, 4096))
		die("worker munmap");

	if (fd >= 0)
		close_fd(fd, allow_revoked);

	token_write(STDOUT_FILENO, 'D');
	return (0);

}

static void
wait_worker(pid_t pid, int killed)
{
	int status;
	pid_t r;

	do {
		r = waitpid(pid, &status, 0);
	} while (r < 0 && errno == EINTR);

	if (r < 0)
		die("waitpid");

	if (killed)
		check(WIFSIGNALED(status) && WTERMSIG(status) == SIGKILL,
		    "jail removal must terminate the ready worker with SIGKILL");
	else
		check(WIFEXITED(status) && WEXITSTATUS(status) == 0,
		    "worker successful exit");

}

static int
run_case(char **args)
{
	const char *jname, *user, *helper, *file;
	const char *cut, *state, *mode;
	int jid;
	int commands[2], replies[2];
	pid_t pid;
	int flags;
	int r, e;
	int busy;

	/* jail, user, inside-helper, inside-file, host-cut, state, mode */
	check(geteuid() == 0, "controller must run as host root");
	jname = args[0];
	user = args[1];
	helper = args[2];
	file = args[3];
	cut = args[4];
	state = args[5];
	mode = args[6];
	check(!strcmp(state, "fd") || !strcmp(state, "map") ||
		!strcmp(state, "both"),
	    "state argument");
	check(!strcmp(mode, "normal") || !strcmp(mode, "force") ||
		!strcmp(mode, "remove"),
	    "mode argument");
	check(!strncmp(jname, "ufs-life-", 9),
	    "only a dedicated ufs-life-* jail may be used");
	jid = jail_getid(jname);
	if (jid < 0)
		die("jail_getid");

	if (signal(SIGPIPE, SIG_IGN) == SIG_ERR)
		die("signal SIGPIPE");

	if (pipe(commands) || pipe(replies))
		die("pipe");

	pid = fork();
	if (pid < 0)
		die("fork jexec");

	if (!pid) {
		if (dup2(commands[0], STDIN_FILENO) < 0 ||
		    dup2(replies[1], STDOUT_FILENO) < 0)
			die("dup2");

		close(commands[0]);
		close(commands[1]);
		close(replies[0]);
		close(replies[1]);
		execl("/usr/sbin/jexec", "jexec", "-U", user, jname, helper,
		    "worker", file, state, mode, (char *)NULL);
		die("exec jexec");
	}

	close(commands[0]);
	close(replies[1]);
	check(token_read(replies[0]) == 'R', "worker readiness");
	printf("READY: jail=%s mode=%s state=%s cut=%s\n", jname, mode, state,
	    cut);
	if (!strcmp(mode, "remove")) {
		puts("BEGIN: remove dedicated jail with live worker FD/mmap");
		if (jail_remove(jid))
			die("jail_remove");

		wait_worker(pid, 1);
		close(commands[1]);
		close(replies[0]);
		puts(
		    "PASS: jail removal terminated the worker; unmounting after process exit");
		if (unmount(cut, 0))
			die("ordinary unmount after jail removal");

		return (0);

	}

	flags = !strcmp(mode, "force") ? MNT_FORCE : 0;
	printf("BEGIN: %s unmount while worker holds %s\n", mode, state);
	r = unmount(cut, flags);
	e = r < 0 ? errno : 0;
	printf("UNMOUNT RESULT: result=%d errno=%d (%s)\n", r, e,
	    e ? strerror(e) : "success");
	busy = r < 0 && e == EBUSY;
	if (flags)
		check(r == 0, "forced logical unmount must succeed");
	else if (strcmp(state, "map"))
		check(busy,
		    "ordinary unmount with a held vnode FD must return EBUSY");
	else
		check(r == 0 || busy,
		    "mapping-only ordinary unmount must succeed or return EBUSY");

	token_write(commands[1], 'C');
	check(token_read(replies[0]) == 'C', "worker post-unmount checks");
	token_write(commands[1], 'X');
	check(token_read(replies[0]) == 'D', "worker released resources");
	close(commands[1]);
	close(replies[0]);
	wait_worker(pid, 0);
	if (busy) {
		puts("BEGIN: ordinary unmount after worker close/munmap");
		if (unmount(cut, 0))
			die("ordinary unmount after release");

	}

	puts("PASS: active-resource checks and logical unmount");
	return (0);

}

int
main(int argc, char **argv)
{
	setvbuf(stdout, NULL, _IOLBF, 0);
	if (argc == 5 && !strcmp(argv[1], "worker"))
		return (worker(argv[2], argv[3], argv[4]));

	if (argc == 9 && !strcmp(argv[1], "case"))
		return (run_case(argv + 2));

	fprintf(stderr,
	    "Usage: %s case JAIL USER INSIDE_HELPER INSIDE_FILE HOST_CUT fd|map|both normal|force|remove\n",
	    argv[0]);
	return (2);

}
