/*-
 * Copyright (c) 2026 Eduard Siboshvili
 *
 * SPDX-License-Identifier: BSD-2-Clause
 */

/*
 * Test-only MAC policy: disabled at load; targets one native directory/UID.
 */
#ifndef MAC
#error Build with KERNBUILDDIR pointing to the matching MAC-enabled kernel build
#endif
#include <sys/param.h>
#include <sys/systm.h>
#include <sys/kernel.h>
#include <sys/lock.h>
#include <sys/mutex.h>
#include <sys/module.h>
#include <sys/proc.h>
#include <sys/sysctl.h>
#include <sys/vnode.h>
#include <security/mac/mac_policy.h>

static struct mtx gate;
MTX_SYSINIT(ureg_gate, &gate, "unionfs MAC test", MTX_DEF);
enum { ENABLED, FSID, FILEID, UID, DENY_OPEN, DENY_READDIR, NFIELDS };
enum { OPENS, FULL_OPENS, OPEN_DENIALS, READDIRS, READDIR_DENIALS, NSTATS };
static uint64_t config[NFIELDS], stats[NSTATS], generation;
SYSCTL_DECL(_security_mac);
SYSCTL_NODE(_security_mac, OID_AUTO, unionfs_regress, CTLFLAG_RW, 0,
    "Temporary unionfs regression policy");

static int
setting(SYSCTL_HANDLER_ARGS)
{
	uint64_t value;
	int error;

	mtx_lock(&gate);
	value = config[arg2];
	mtx_unlock(&gate);
	error = sysctl_handle_64(oidp, &value, 0, req);
	if (error != 0 || req->newptr == NULL)
		return (error);

	if (((arg2 == ENABLED || arg2 == DENY_OPEN || arg2 == DENY_READDIR) &&
		value > 1) ||
	    (arg2 == UID && value > UINT_MAX))
		return (EINVAL);

	mtx_lock(&gate);
	if (arg2 != ENABLED && config[ENABLED] != 0)
		error = EBUSY;
	else if (arg2 == ENABLED && value != 0 && config[FILEID] == 0)
		error = EINVAL;
	else {
		config[arg2] = value;
		generation++;
	}

	mtx_unlock(&gate);
	return (error);

}

static int
counter(SYSCTL_HANDLER_ARGS)
{
	uint64_t value;

	mtx_lock(&gate);
	value = stats[arg2];
	mtx_unlock(&gate);
	return (sysctl_handle_64(oidp, &value, 0, req));

}

#define SETTING(name, index)                                                 \
	SYSCTL_PROC(_security_mac_unionfs_regress, OID_AUTO, name,           \
	    CTLTYPE_U64 | CTLFLAG_RW | CTLFLAG_MPSAFE, NULL, index, setting, \
	    "QU", #name)
#define COUNTER(name, index)                                                 \
	SYSCTL_PROC(_security_mac_unionfs_regress, OID_AUTO, name,           \
	    CTLTYPE_U64 | CTLFLAG_RD | CTLFLAG_MPSAFE, NULL, index, counter, \
	    "QU", #name)
SETTING(enabled, ENABLED);
SETTING(fsid, FSID);
SETTING(fileid, FILEID);
SETTING(uid, UID);
SETTING(deny_open, DENY_OPEN);
SETTING(deny_readdir, DENY_READDIR);
COUNTER(opens, OPENS);
COUNTER(full_opens, FULL_OPENS);
COUNTER(open_denials, OPEN_DENIALS);
COUNTER(readdirs, READDIRS);
COUNTER(readdir_denials, READDIR_DENIALS);

static int
check_directory(struct ucred *cred, struct vnode *vp, bool opening,
    accmode_t mode)
{
	struct vattr va;
	uint64_t snapshot[NFIELDS], epoch;
	int error = 0;

	mtx_lock(&gate);
	bcopy(config, snapshot, sizeof(snapshot));
	epoch = generation;
	mtx_unlock(&gate);
	if (snapshot[ENABLED] == 0 || vp->v_type != VDIR ||
	    cred->cr_uid != snapshot[UID])
		return (0);

	ASSERT_VOP_LOCKED(vp, __func__);
	/* As in stock mac_bsdextended: no policy mutex across VOP_GETATTR. */
	if (VOP_GETATTR(vp, &va, cred) != 0)
		return (0);

	if ((uint64_t)va.va_fsid != snapshot[FSID] ||
	    (uint64_t)va.va_fileid != snapshot[FILEID])
		return (0);

	mtx_lock(&gate);
	if (generation == epoch && config[ENABLED] != 0) {
		if (opening) {
			stats[OPENS]++;
			if ((mode & (VREAD | VEXEC)) == (VREAD | VEXEC))
				stats[FULL_OPENS]++;

			if (snapshot[DENY_OPEN] != 0) {
				stats[OPEN_DENIALS]++;
				error = EACCES;
			}

		} else {
			stats[READDIRS]++;
			if (snapshot[DENY_READDIR] != 0) {
				stats[READDIR_DENIALS]++;
				error = EACCES;
			}

		}

	}

	mtx_unlock(&gate);
	return (error);

}

static int
check_open(struct ucred *cred, struct vnode *vp, struct label *label __unused,
    accmode_t mode)
{
	return (check_directory(cred, vp, true, mode));

}

static int
check_readdir(struct ucred *cred, struct vnode *vp,
    struct label *label __unused)
{
	return (check_directory(cred, vp, false, 0));

}

static struct mac_policy_ops ops = {
	.mpo_vnode_check_open = check_open,
	.mpo_vnode_check_readdir = check_readdir,
};
MAC_POLICY_SET(&ops, mac_unionfs_regress, "Unionfs regression (test only)",
    MPC_LOADTIME_FLAG_UNLOADOK, NULL);
MODULE_VERSION(mac_unionfs_regress, 1);
