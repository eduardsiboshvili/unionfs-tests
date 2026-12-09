/*-
 * Copyright (c) 2026 Eduard Siboshvili
 *
 * SPDX-License-Identifier: BSD-2-Clause
 */

#include <sys/param.h>
#include <sys/types.h>
#include <sys/jail.h>
#include <sys/capsicum.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <signal.h>
#include <stdint.h>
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
expected(int rc, int error, const char *s)
{
	int e = errno;

	if ((error == 0 && rc < 0) || (error != 0 && (rc >= 0 || e != error))) {
		fprintf(stderr,
		    "FAIL: %s: result=%d errno=%d (%s), expected errno=%d\n", s,
		    rc, e, strerror(e), error);
		exit(1);
	}

}

static void
path(char *out, const char *base, const char *tail)
{
	check(snprintf(out, PATH_MAX, "%s/%s", base, tail) < PATH_MAX,
	    "path length");
}

static void
drop(uid_t uid, gid_t gid)
{
	if (setgroups(0, NULL) || setgid(gid) || setuid(uid))
		die("drop identity");

	check(getuid() == uid && geteuid() == uid, "effective identity");
}

static void
wait_ok(pid_t pid)
{
	int status, r;

	do {
		r = waitpid(pid, &status, 0);
	} while (r < 0 && errno == EINTR);

	if (r < 0)
		die("waitpid");

	check(WIFEXITED(status) && WEXITSTATUS(status) == 0, "child status");
}

static void
exact_open(const char *p, int flags, int error)
{
	int fd;

	errno = 0;
	fd = open(p, flags, 0600);
	expected(fd, error, p);
	if (fd >= 0 && close(fd))
		die("close");

}

static void
stat_error(const char *p, int error)
{
	struct stat st;

	errno = 0;
	expected(stat(p, &st), error, p);
}

static void
same(const char *a, const char *b)
{
	struct stat x, y;

	if (stat(a, &x) || stat(b, &y))
		die("stat identity");

	check(x.st_dev == y.st_dev && x.st_ino == y.st_ino,
	    "directory identity");
}

static void
permissions(const char *root, const char *physical, uid_t uid, gid_t gid)
{
	pid_t pid = fork();

	if (pid < 0)
		die("fork permissions");

	if (!pid) {
		size_t i;
		const char *denied[] = { "denied/hidden", "denied/.",
			"denied/..", "denied/../outside" };
		int rc, native_error;
		char cwd[PATH_MAX];
		char p[PATH_MAX], q[PATH_MAX];
		struct stat st;

		drop(uid, gid);
		path(p, root, "secret");
		exact_open(p, O_RDONLY, EACCES);
		exact_open(p, O_WRONLY | O_TRUNC, EACCES);
		for (i = 0; i < nitems(denied); i++) {
			path(p, root, denied[i]);
			stat_error(p, EACCES);
		}

		path(p, root, "owned");
		errno = 0;
		expected(chown(p, 0, 0), EPERM, "non-root chown");
		if (chmod(p, 0600))
			die("owner chmod");

		path(p, physical, "sticky/root-file");
		errno = 0;
		rc = unlink(p);
		native_error = errno;
		check(rc < 0 &&
			(native_error == EPERM || native_error == EACCES),
		    "physical sticky unlink baseline");
		path(p, root, "sticky/root-file");
		errno = 0;
		expected(unlink(p), native_error, "unionfs sticky unlink");
		path(q, root, "sticky/moved");
		errno = 0;
		rc = rename(p, q);
		check(rc < 0 && (errno == EPERM || errno == EACCES),
		    "sticky rename denied");
		path(p, root, "ordinary/..");
		same(p, root);
		path(p, root, "ordinary/.");
		path(q, root, "ordinary");
		same(p, q);
		if (chdir(q))
			die("chdir ordinary");

		if (!getcwd(cwd, sizeof(cwd)))
			die("getcwd ordinary");

		if (!realpath("..", cwd))
			die("realpath parent");

		if (stat("..", &st))
			die("stat ordinary parent");

		puts(
		    "PASS: DAC, dot/dotdot, owner chmod, chown denial, sticky unlink/rename, getcwd/realpath");
		exit(0);
	}

	wait_ok(pid);
}

static void
boundary(const char *mode, const char *token, const char *view, uid_t uid,
    gid_t gid)
{
	pid_t pid = fork();

	if (pid < 0)
		die("fork boundary");

	if (!pid) {
		char p[PATH_MAX], q[PATH_MAX];
		char cwd[PATH_MAX];

		if (!strcmp(mode, "jail")) {
			if (jail_attach(atoi(token)))
				die("jail_attach");

		} else if (!strcmp(mode, "chroot")) {
			if (chroot(token))
				die("chroot");

		} else
			check(0, "boundary mode");

		if (chdir("/"))
			die("boundary chdir");

		drop(uid, gid);

		same("/", "/..");
		same("/", "/../../..");
		exact_open("/inside", O_RDONLY, 0);
		exact_open("/../inside", O_RDONLY, 0);
		stat_error("/outside", ENOENT);
		stat_error("/../../outside", ENOENT);
		path(p, view, "ordinary/..");
		same(p, view);
		path(p, view, "ordinary");
		if (chdir(p))
			die("boundary ordinary chdir");

		if (!getcwd(cwd, sizeof(cwd)))
			die("boundary getcwd");

		if (!realpath("..", cwd))
			die("boundary realpath");

		if (chdir("/"))
			die("boundary restore cwd");

		/* This logical child is backed by the actual jail/chroot root.
		 * Its unionfs parent is distinct: generic logical-root checks
		 * alone cannot replace the restored backing-root guard. */
		path(p, view, "jr/..");
		stat_error(p, ENOENT);
		path(p, view, "jr/../outside");
		stat_error(p, ENOENT);
		path(q, view, "jr");
		if (chdir(q))
			die("boundary backing-root child chdir");

		stat_error("..", ENOENT);
		puts(
		    "PASS: root clamp, backing-root dotdot denial and ordinary parent traversal");
		exit(0);
	}

	wait_ok(pid);
}

static void
capability(const char *root, uid_t uid, gid_t gid)
{
	pid_t pid = fork();

	if (pid < 0)
		die("fork capability test");

	if (!pid) {
		int dir;
		cap_rights_t rights;
		int fd;

		drop(uid, gid);
		dir = open(root, O_RDONLY | O_DIRECTORY);
		if (dir < 0)
			die("capability directory open");

		cap_rights_init(&rights, CAP_LOOKUP, CAP_READ, CAP_FSTAT);
		if (cap_rights_limit(dir, &rights))
			die("cap_rights_limit");

		if (cap_enter())
			die("cap_enter (kernel needs CAPABILITIES/CAPABILITY_MODE)");

		fd = openat(dir, "ordinary/ok", O_RDONLY);
		if (fd < 0)
			die("confined ordinary lookup");

		if (close(fd))
			die("capability file close");

		errno = 0;
		expected(openat(dir, "../outside", O_RDONLY), ENOTCAPABLE,
		    "capability parent escape");
		errno = 0;
		expected(open("/etc/passwd", O_RDONLY), ECAPMODE,
		    "absolute open in capability mode");
		if (close(dir))
			die("capability directory close");

		puts(
		    "PASS: Capsicum ordinary openat, parent escape denied, absolute path denied");
		exit(0);
	}

	wait_ok(pid);
}

static uint64_t
ctl(const char *field, uint64_t *write_value)
{
	char name[128];
	uint64_t value = 0;
	size_t size = sizeof(value);

	check(snprintf(name, sizeof(name), "security.mac.unionfs_regress.%s",
		  field) < (int)sizeof(name),
	    "sysctl name");
	if (sysctlbyname(name, &value, &size, write_value,
		write_value ? sizeof(*write_value) : 0))
		die(name);

	check(size == sizeof(value), "MAC sysctl width");
	return (value);

}

static void
set(const char *field, uint64_t value)
{
	(void)ctl(field, &value);
}

static void
arm(const char *raw, uid_t uid, int denyopen, int denyread)
{
	struct stat st;

	if (stat(raw, &st))
		die("native MAC target stat");

	check(S_ISDIR(st.st_mode), "native MAC target directory");
	set("enabled", 0);
	set("fsid", (uint64_t)st.st_dev);
	set("fileid", (uint64_t)st.st_ino);
	set("uid", uid);
	set("deny_open", denyopen);
	set("deny_readdir", denyread);
	set("enabled", 1);
}

static void
child_operation(const char *what, const char *p, uid_t uid, gid_t gid,
    int error)
{
	pid_t pid = fork();

	if (pid < 0)
		die("fork operation");

	if (!pid) {
		drop(uid, gid);
		errno = 0;
		if (!strcmp(what, "rmdir"))
			expected(rmdir(p), error, p);
		else if (!strcmp(what, "open"))
			exact_open(p, O_RDONLY | O_DIRECTORY, error);
		else if (!strcmp(what, "access"))
			expected(access(p, R_OK | X_OK), error, p);
		else if (!strcmp(what, "readdir")) {
			char buf[4096];
			off_t off;
			int fd = open(p, O_RDONLY | O_DIRECTORY);

			if (fd < 0)
				die("open readdir control");

			off = 0;
			errno = 0;
			expected((int)getdirentries(fd, buf, sizeof(buf), &off),
			    error, p);
			if (close(fd))
				die("close readdir control");

		} else
			check(0, "operation");

		exit(0);
	}

	wait_ok(pid);
}

static void
mac_case(const char *raw, const char *visible, uid_t uid, gid_t gid,
    const char *action)
{
	int opening, reading;
	int opaque, nonempty;
	uint64_t a, o, r;
	uint64_t od, rd;
	struct stat before, after;

	if (stat(raw, &before))
		die("MAC lower before");

	opening = !strcmp(action, "deny-open");
	reading = !strcmp(action, "deny-readdir");
	opaque = !strcmp(action, "opaque");
	nonempty = !strcmp(action, "nonempty");
	arm(raw, uid, opening || opaque, reading);
	child_operation("access", raw, uid, gid, 0);
	/* Calibrate policy matching against the raw vnode before testing
	 * unionfs. */
	if (opening || opaque) {
		uint64_t n = ctl("open_denials", NULL);

		child_operation("open", raw, uid, gid, EACCES);
		check(ctl("open_denials", NULL) > n,
		    "raw MAC open calibration");
	} else if (reading) {
		uint64_t n = ctl("readdir_denials", NULL);

		child_operation("readdir", raw, uid, gid, EACCES);
		check(ctl("readdir_denials", NULL) > n,
		    "raw MAC readdir calibration");
	} else
		child_operation("open", raw, uid, gid, 0);

	a = ctl("opens", NULL);
	o = ctl("full_opens", NULL);
	r = ctl("readdirs", NULL);
	od = ctl("open_denials", NULL);
	rd = ctl("readdir_denials", NULL);
	child_operation("rmdir", visible, uid, gid,
	    (opening || reading) ? EACCES :
		nonempty	 ? ENOTEMPTY :
				   0);
	if (opaque) {
		check(ctl("opens", NULL) == a && ctl("full_opens", NULL) == o &&
			ctl("readdirs", NULL) == r &&
			ctl("open_denials", NULL) == od,
		    "opaque upper does not open/read lower");
	} else {
		check(ctl("full_opens", NULL) > o,
		    "lower open hook saw VREAD|VEXEC during rmdir");
		if (opening) {
			check(ctl("open_denials", NULL) > od,
			    "targeted lower open denial during rmdir");
			check(ctl("readdirs", NULL) == r,
			    "denied open prevents lower readdir");
		} else
			check(ctl("readdirs", NULL) > r,
			    "targeted lower readdir during rmdir");

		if (reading)
			check(ctl("readdir_denials", NULL) > rd,
			    "targeted lower readdir denial");

	}

	set("enabled", 0);
	if (stat(raw, &after))
		die("lower directory preserved");

	check(before.st_dev == after.st_dev && before.st_ino == after.st_ino &&
		before.st_mode == after.st_mode &&
		before.st_uid == after.st_uid &&
		before.st_gid == after.st_gid &&
		before.st_mtim.tv_sec == after.st_mtim.tv_sec &&
		before.st_mtim.tv_nsec == after.st_mtim.tv_nsec,
	    "lower directory identity/permissions/mtime unchanged");
	if (opening || reading)
		child_operation("rmdir", visible, uid, gid, 0);

	printf(
	    "PASS: MAC %s; hook counters, exact errno, lower preservation and recovery\n",
	    action);
}

static void
dispatch(int argc, char **argv)
{
	if (argc == 5 && !strcmp(argv[1], "capsicum")) {
		capability(argv[2], (uid_t)strtoul(argv[3], NULL, 10),
		    (gid_t)strtoul(argv[4], NULL, 10));
		return;

	}

	if (argc == 6 && !strcmp(argv[1], "permissions")) {
		permissions(argv[2], argv[3], (uid_t)strtoul(argv[4], NULL, 10),
		    (gid_t)strtoul(argv[5], NULL, 10));
		return;

	}

	if (argc == 7 && !strcmp(argv[1], "boundary")) {
		boundary(argv[2], argv[3], argv[4],
		    (uid_t)strtoul(argv[5], NULL, 10),
		    (gid_t)strtoul(argv[6], NULL, 10));
		return;

	}

	if (argc == 7 && !strcmp(argv[1], "mac")) {
		mac_case(argv[2], argv[3], (uid_t)strtoul(argv[4], NULL, 10),
		    (gid_t)strtoul(argv[5], NULL, 10), argv[6]);
		return;

	}

	if (argc == 3 && !strcmp(argv[1], "readonly-parent")) {
		char p[PATH_MAX];

		path(p, argv[2], "onlydir/../blocked");
		exact_open(p, O_WRONLY | O_CREAT, EROFS);
		path(p, argv[2], "onlydir/..");
		same(p, argv[2]);
		return;

	}

	fputs("Invalid security helper arguments\n", stderr);
	exit(2);
}

static volatile sig_atomic_t worker_group, timed_out;
static void
stop(int sig)
{
	timed_out = sig;
	if (worker_group > 0)
		kill(-(pid_t)worker_group, SIGKILL);

}

int
main(int argc, char **argv)
{
	pid_t pid;
	struct sigaction sa;
	siginfo_t info;
	int rc;
	int status;
	unsigned timeout = 30;
	const char *s = getenv("SECURITY_TIMEOUT");

	if (s) {
		char *end;
		unsigned long n = strtoul(s, &end, 10);

		check(*s && !*end && n >= 1 && n <= 3600,
		    "SECURITY_TIMEOUT range");
		timeout = (unsigned)n;
	}

	pid = fork();
	if (pid < 0)
		die("supervisor fork");

	if (!pid) {
		if (setpgid(0, 0))
			die("worker group");

		dispatch(argc, argv);
		exit(0);
	}

	if (setpgid(pid, pid) && errno != EACCES && errno != ESRCH)
		die("setpgid");

	worker_group = pid;

	memset(&sa, 0, sizeof(sa));
	sa.sa_handler = stop;
	sigemptyset(&sa.sa_mask);
	if (sigaction(SIGALRM, &sa, NULL) || sigaction(SIGINT, &sa, NULL) ||
	    sigaction(SIGTERM, &sa, NULL))
		die("signal setup");

	alarm(timeout);

	do {
		rc = waitid(P_PID, (id_t)pid, &info, WEXITED | WNOWAIT);
	} while (rc < 0 && errno == EINTR);

	if (rc < 0)
		die("waitid");

	alarm(0);
	if (kill(-pid, SIGKILL) && errno != ESRCH)
		die("group cleanup");

	do {
		rc = waitpid(pid, &status, 0);
	} while (rc < 0 && errno == EINTR);

	if (rc < 0)
		die("waitpid");

	check(!timed_out && WIFEXITED(status) && WEXITSTATUS(status) == 0,
	    "security worker status or timeout");
	return (0);

}
