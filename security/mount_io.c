/*-
 * Copyright (c) 2026 Eduard Siboshvili
 *
 * SPDX-License-Identifier: BSD-2-Clause
 */

#include <sys/param.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static char paths[8][PATH_MAX];
static const char *
path(unsigned i, const char *dir, const char *name)
{
	if (snprintf(paths[i], sizeof(paths[i]), "%s/%s", dir, name) >=
	    (int)sizeof(paths[i])) {
		fputs("FAIL: test path too long\n", stderr);
		exit(1);
	}

	return (paths[i]);

}

#define EXPECT_RO(label, expr)                                                     \
	do {                                                                       \
		int result, error;                                                 \
		errno = 0;                                                         \
		result = (expr);                                                   \
		error = errno;                                                     \
		if (result != -1 || error != EROFS) {                              \
			fprintf(stderr,                                            \
			    "FAIL: %s: expected EROFS, result=%d errno=%d (%s)\n", \
			    label, result, error, strerror(error));                \
			exit(1);                                                   \
		}                                                                  \
	} while (0)
int
main(int argc, char **argv)
{
	struct statfs fs;
	int alias;
	const char *append;
	const char *permissions;
	const char *existing;
	const char *fresh;
	const char *emptydir;

	if (argc != 3) {
		fprintf(stderr,
		    "Usage: %s whiteout|readonly|readonly-alias DIRECTORY\n",
		    argv[0]);
		return (2);

	}

	if (statfs(argv[2], &fs)) {
		perror("statfs");
		return (1);

	}

	printf("Filesystem: %s; mount is %s\n", fs.f_fstypename,
	    (fs.f_flags & MNT_RDONLY) ? "read-only" : "read-write");
	fflush(stdout);
	if (!strcmp(argv[1], "whiteout")) {
		const char *probe = path(0, argv[2], ".unionfs-whiteout-probe");
		struct stat st;

		errno = 0;
		if (lstat(probe, &st) == 0 || errno != ENOENT) {
			fputs("FAIL: whiteout probe name is not fresh\n",
			    stderr);
			return (1);

		}

		if (mknod(probe, S_IFWHT, 0)) {
			int error = errno;

			if (error == EOPNOTSUPP) {
				fprintf(stderr,
				    "UNSUPPORTED: physical %s upper cannot create native whiteouts; full lower-only unlink/rmdir/rename coverage requires a whiteout-capable upper\n",
				    fs.f_fstypename);
				return (77);

			}

			errno = error;
			perror("whiteout creation probe");
			return (1);

		}

		if (undelete(probe)) {
			perror("whiteout probe cleanup");
			return (1);

		}

		puts(
		    "PASS: physical upper supports whiteout creation and deletion");
		return (0);

	}

	alias = !strcmp(argv[1], "readonly-alias");
	if (strcmp(argv[1], "readonly") && !alias)
		return (2);

	if (!alias &&
	    (strcmp(fs.f_fstypename, "unionfs") ||
		!(fs.f_flags & MNT_RDONLY))) {
		fputs(
		    "FAIL: test mount is not a read-only unionfs; mutation checks not attempted\n",
		    stderr);
		return (1);

	}

	append = path(0, argv[2], "append");
	permissions = path(1, argv[2], "permissions");
	existing = path(2, argv[2], "upper-only");
	fresh = path(3, argv[2], "readonly-new");
	emptydir = path(4, argv[2], "upper-empty");
	EXPECT_RO("create", open(fresh, O_WRONLY | O_CREAT | O_EXCL, 0600));
	EXPECT_RO("append open", open(append, O_WRONLY | O_APPEND));
	EXPECT_RO("truncate", truncate(append, 0));
	EXPECT_RO("chmod", chmod(permissions, 0644));
	EXPECT_RO("chown", chown(permissions, 0, 0));
	EXPECT_RO("unlink", unlink(existing));
	EXPECT_RO("mkdir", mkdir(fresh, 0700));
	EXPECT_RO("rmdir", rmdir(emptydir));
	EXPECT_RO("hardlink", link(existing, fresh));
	EXPECT_RO("symlink", symlink("upper-only", fresh));
	EXPECT_RO("rename", rename(existing, fresh));
	EXPECT_RO("mkfifo", mkfifo(fresh, 0600));
	puts(
	    "PASS: read-only unionfs returns EROFS for all namespace, content and metadata mutation checks");
	return (0);

}
