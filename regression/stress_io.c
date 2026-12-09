/*-
 * Copyright (c) 2026 Eduard Siboshvili
 *
 * SPDX-License-Identifier: BSD-2-Clause
 */

/* Unionfs native stress: verify data and report unexpected syscall errors. */
#define _POSIX_C_SOURCE 200809L
#include <sys/types.h>
#include <sys/stat.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define BLOCK 4096
#define RECORD 64
#define SLOTS 16
#define PAYLOAD (32 * BLOCK)
#define MAX_WORKERS 32
static const char seed[] = "seed\n";
static atomic_int failed, stop_workers;
static atomic_ulong renames, unlinks, reads, absent, held_reads, unmount_errors;
static pthread_barrier_t gate;
static const char *mode, *directory, *ready_path, *stop_path;
static int workers, iterations;
struct job {
	int id;
};

static void
failure(const char *operation, const char *path, int error)
{
	if (atomic_exchange(&failed, 1) == 0)
		fprintf(stderr, "FAIL: %s: %s: %s\n", operation, path,
		    strerror(error));

}

static void
path_for(char *buf, size_t capacity, const char *dir, const char *name)
{
	int n = snprintf(buf, capacity, "%s/%s", dir, name);

	if (n < 0 || (size_t)n >= capacity) {
		fprintf(stderr, "Path too long\n");
		exit(2);
	}

}

static int
number(const char *s, int low, int high)
{
	long v;
	char *end;

	errno = 0;
	v = strtol(s, &end, 10);
	if (errno || *s == '\0' || *end || v < low || v > high) {
		fprintf(stderr, "Invalid number: %s (%d..%d)\n", s, low, high);
		exit(2);
	}

	return ((int)v);

}

static int
full_write(int fd, const void *data, size_t size)
{
	const unsigned char *p = data;
	while (size) {
		ssize_t n = write(fd, p, size);

		if (n < 0 && errno == EINTR)
			continue;

		if (n <= 0)
			return (n < 0 ? errno : EIO);

		p += n;
		size -= (size_t)n;
	}

	return (0);

}

static void
make_record(unsigned char *buf, int id, int iteration)
{
	char head[32];
	int n;

	memset(buf, 'A' + id, RECORD);

	n = snprintf(head, sizeof(head), "%02d:%08d:", id, iteration);
	memcpy(buf, head, (size_t)n);
	buf[RECORD - 1] = '\n';
}

static unsigned char
payload_byte(size_t offset)
{
	return ((unsigned char)((offset * 17 + offset / 251) % 251));

}

/* Each file is fixed-size and immutable in the namespace test. */
static int
verify_payload(int fd, int allow_unmounted)
{
	unsigned char extra;
	ssize_t n;
	unsigned char buf[BLOCK];
	size_t offset = 0;
	while (offset < PAYLOAD) {
		ssize_t j;
		ssize_t n = pread(fd, buf, sizeof(buf), (off_t)offset);

		if (n < 0 && errno == EINTR)
			continue;

		if (n < 0) {
			int e = errno;

			if (allow_unmounted &&
			    (e == EIO || e == ENXIO || e == ENOENT ||
				e == ESTALE)) {
				atomic_fetch_add(&unmount_errors, 1);
				return (0);

			}

			return (e);

		}

		if (n == 0 || offset + (size_t)n > PAYLOAD)
			return (EILSEQ);

		for (j = 0; j < n; j++)
			if (buf[j] != payload_byte(offset + (size_t)j))
				return (EILSEQ);

		offset += (size_t)n;
	}

	do {
		n = pread(fd, &extra, 1, PAYLOAD);
	} while (n < 0 && errno == EINTR);

	if (n == 0)
		return (0);

	if (n < 0 && allow_unmounted &&
	    (errno == EIO || errno == ENXIO || errno == ENOENT ||
		errno == ESTALE)) {
		atomic_fetch_add(&unmount_errors, 1);
		return (0);

	}

	return (n < 0 ? errno : EILSEQ);

}

static void
append_job(int id)
{
	int i;
	char path[4096];
	unsigned char record[RECORD];

	path_for(path, sizeof(path), directory, "append");
	for (i = 0; i < iterations && !atomic_load(&failed); i++) {
		ssize_t n;
		int fd = open(path, O_WRONLY | O_APPEND);

		if (fd < 0) {
			failure("append open", path, errno);
			break;
		}

		make_record(record, id, i);
		/* A record is exactly one write: partial writes are failures
		 * here. */

		do {
			n = write(fd, record, sizeof(record));
		} while (n < 0 && errno == EINTR);

		if (n != RECORD)
			failure("append record", path, n < 0 ? errno : EIO);

		if (close(fd) != 0)
			failure("append close", path, errno);

	}

}

static void
namespace_job(int id)
{
	int i;
	char a[4096], b[4096], name[32];

	for (i = 0; i < iterations && !atomic_load(&failed); i++) {
		int slot = (i + id) % SLOTS;

		snprintf(name, sizeof(name), "a-%02d", slot);
		path_for(a, sizeof(a), directory, name);
		snprintf(name, sizeof(name), "b-%02d", slot);
		path_for(b, sizeof(b), directory, name);
		if (id % 3 == 0) {
			const char *src = i % 2 ? b : a, *dst = i % 2 ? a : b;

			if (rename(src, dst) == 0)
				atomic_fetch_add(&renames, 1);
			else if (errno == ENOENT)
				atomic_fetch_add(&absent, 1);
			else
				failure("rename", src, errno);

		} else if (id % 3 == 1) {
			const char *src = i % 2 ? a : b;

			if (unlink(src) == 0)
				atomic_fetch_add(&unlinks, 1);
			else if (errno == ENOENT)
				atomic_fetch_add(&absent, 1);
			else
				failure("unlink", src, errno);

		} else {
			int e;
			const char *src = i % 2 ? b : a;
			int fd = open(src, O_RDONLY);

			if (fd < 0) {
				if (errno == ENOENT)
					atomic_fetch_add(&absent, 1);
				else
					failure("namespace open", src, errno);

				continue;
			}

			e = verify_payload(fd, 0);
			if (e)
				failure("namespace contents", src, e);
			else
				atomic_fetch_add(&reads, 1);

			if (close(fd) != 0)
				failure("namespace close", src, errno);

		}

	}

}

static void *
worker(void *arg)
{
	int id = ((struct job *)arg)->id;
	int held = -1;
	char path[4096];

	if (strcmp(mode, "forced") == 0 || strcmp(mode, "lookup") == 0) {
		path_for(path, sizeof(path), directory, "held");
		held = open(path, O_RDONLY);
		if (held < 0)
			failure("initial held open", path, errno);
		else {
			int e = verify_payload(held, 0);

			if (e)
				failure("initial held contents", path, e);

		}

	}

	pthread_barrier_wait(&gate);
	if (strcmp(mode, "append") == 0)
		append_job(id);
	else if (strcmp(mode, "namespace") == 0)
		namespace_job(id);
	else if (strcmp(mode, "lookup") == 0) {
		int i;

		for (i = 0; i < iterations && !atomic_load(&failed); i++) {
			int e;
			int fd = open(path, O_RDONLY);

			if (fd < 0) {
				failure("repeated lower open", path, errno);
				break;
			}

			e = verify_payload(fd, 0);
			if (e)
				failure("repeated lower contents", path, e);
			else
				atomic_fetch_add(&reads, 1);

			if (close(fd) != 0)
				failure("repeated lower close", path, errno);

		}

		if (held >= 0 && close(held) != 0)
			failure("initial lower close", path, errno);

	} else {
		while (!atomic_load(&stop_workers) && !atomic_load(&failed)) {
			int fd;
			int e = verify_payload(held, 1);

			if (e) {
				failure("held contents after unmount", path, e);
				break;
			}

			atomic_fetch_add(&held_reads, 1);
			fd = open(path, O_RDONLY);
			if (fd < 0) {
				if (errno != ENOENT && errno != EIO &&
				    errno != ENXIO && errno != ESTALE)
					failure("open during unmount", path,
					    errno);

			} else {
				e = verify_payload(fd, 1);
				if (e)
					failure("reopened contents", path, e);

				if (close(fd) != 0)
					failure("reopened close", path, errno);

			}

		}

		if (held >= 0 && close(held) != 0)
			failure("held close", path, errno);

	}

	return (NULL);

}

static int
create_payload(const char *path)
{
	size_t offset;
	unsigned char buf[BLOCK];
	int fd = open(path, O_WRONLY | O_CREAT | O_EXCL, 0600);

	if (fd < 0) {
		perror(path);
		return (1);

	}

	for (offset = 0; offset < PAYLOAD; offset += BLOCK) {
		size_t j;
		int e;

		for (j = 0; j < BLOCK; j++)
			buf[j] = payload_byte(offset + j);

		e = full_write(fd, buf, sizeof(buf));
		if (e) {
			failure("seed payload", path, e);
			close(fd);
			return (1);

		}

	}

	if (close(fd) != 0) {
		perror("seed close");
		return (1);

	}

	return (0);

}

static int
check_append(const char *path)
{
	unsigned char actual[RECORD], expected[RECORD];
	size_t count;
	unsigned char *seen;
	size_t got;
	FILE *fp = fopen(path, "rb");

	if (!fp) {
		perror(path);
		return (1);

	}

	if (fread(actual, 1, sizeof(seed) - 1, fp) != sizeof(seed) - 1 ||
	    memcmp(actual, seed, sizeof(seed) - 1)) {
		fprintf(stderr, "FAIL: append seed\n");
		fclose(fp);
		return (1);

	}

	count = (size_t)workers * (size_t)iterations;
	seen = calloc(count, 1);
	if (!seen) {
		fclose(fp);
		return (1);

	}

	got = 0;
	while (!feof(fp) && !ferror(fp)) {
		int id, iteration;
		char header[13];
		size_t index;
		size_t n = fread(actual, 1, RECORD, fp);

		if (!n)
			break;

		id = -1;
		iteration = -1;

		memcpy(header, actual, 12);
		header[12] = '\0';
		if (n != RECORD ||
		    sscanf(header, "%2d:%8d:", &id, &iteration) != 2 ||
		    id < 0 || id >= workers || iteration < 0 ||
		    iteration >= iterations) {
			failure("record format", path, EILSEQ);
			break;
		}

		make_record(expected, id, iteration);
		index = (size_t)id * (size_t)iterations + (size_t)iteration;
		if (memcmp(actual, expected, RECORD) || seen[index]) {
			failure("record bytes/duplicate", path, EILSEQ);
			break;
		}

		seen[index] = 1;
		got++;
	}

	if (got != count || ferror(fp))
		failure("missing append records", path, EILSEQ);

	free(seen);
	if (fclose(fp) != 0)
		failure("append check close", path, errno);

	return (atomic_load(&failed));

}

int
main(int argc, char **argv)
{
	int i;
	pthread_t threads[MAX_WORKERS];
	struct job jobs[MAX_WORKERS];
	int e;

	if (argc == 3 && strcmp(argv[1], "seed") == 0)
		return (create_payload(argv[2]));

	if (argc < 5) {
		fprintf(stderr,
		    "Usage: stress_io append|namespace|lookup|check-append DIR WORKERS ITERATIONS\n       stress_io forced DIR WORKERS ITERATIONS READY STOP\n       stress_io seed FILE\n");
		return (2);

	}

	mode = argv[1];
	directory = argv[2];
	workers = number(argv[3], 3, MAX_WORKERS);
	iterations = number(argv[4], 1, 1000000);
	if (strcmp(mode, "check-append") == 0) {
		char path[4096];

		path_for(path, sizeof(path), directory, "append");
		return (check_append(path));

	}

	if (strcmp(mode, "append") && strcmp(mode, "namespace") &&
	    strcmp(mode, "lookup") && strcmp(mode, "forced"))
		return (2);

	if (strcmp(mode, "forced") == 0) {
		if (argc != 7)
			return (2);

		ready_path = argv[5];
		stop_path = argv[6];
	}

	e = pthread_barrier_init(&gate, NULL, (unsigned)workers + 1);
	if (e) {
		failure("barrier init", directory, e);
		return (1);

	}

	for (i = 0; i < workers; i++) {
		jobs[i].id = i;
		e = pthread_create(&threads[i], NULL, worker, &jobs[i]);
		if (e) {
			failure("thread create", directory, e);
			exit(1);
		}

	}

	pthread_barrier_wait(&gate);
	if (strcmp(mode, "forced") == 0 && !atomic_load(&failed)) {
		struct timespec delay;
		int fd = open(ready_path, O_WRONLY | O_CREAT | O_EXCL, 0600);

		if (fd < 0)
			failure("ready marker", ready_path, errno);
		else if (close(fd))
			failure("ready marker close", ready_path, errno);

		delay = (struct timespec) { 0, 10000000 };
		while (!atomic_load(&failed)) {
			struct stat st;

			if (stat(stop_path, &st) == 0)
				break;

			if (errno != ENOENT) {
				failure("stop marker", stop_path, errno);
				break;
			}

			nanosleep(&delay, NULL);
		}

	}

	atomic_store(&stop_workers, 1);
	for (i = 0; i < workers; i++) {
		e = pthread_join(threads[i], NULL);
		if (e)
			failure("thread join", directory, e);

	}

	pthread_barrier_destroy(&gate);
	if (strcmp(mode, "lookup") == 0) {
		unsigned long n = atomic_load(&reads);

		if (n != (unsigned long)workers * (unsigned long)iterations)
			failure("missing repeated lower reads", directory, EIO);

		printf("lower lookup: verified reopens=%lu\n", n);
	}

	if (strcmp(mode, "namespace") == 0)
		printf(
		    "namespace: rename=%lu unlink=%lu verified-read=%lu ENOENT=%lu\n",
		    atomic_load(&renames), atomic_load(&unlinks),
		    atomic_load(&reads), atomic_load(&absent));

	if (strcmp(mode, "forced") == 0)
		printf(
		    "held descriptor checks=%lu accepted-unmount-read-errors=%lu\n",
		    atomic_load(&held_reads), atomic_load(&unmount_errors));

	return (atomic_load(&failed) ? 1 : 0);

}
