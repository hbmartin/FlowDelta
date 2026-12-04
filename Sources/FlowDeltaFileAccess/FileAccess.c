#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif

#include "FlowDeltaFileAccess.h"

#include <errno.h>
#include <stddef.h>
#include <stdio.h>
#include <unistd.h>

#if defined(__APPLE__)
#include <sys/acl.h>

static int set_access_acl(int descriptor, acl_t acl) {
    int result = acl_set_fd_np(descriptor, acl, ACL_TYPE_EXTENDED) == 0 ? 0 : errno;
    acl_free(acl);
    return result;
}

int flowdelta_clear_access_acl(int descriptor) {
    acl_t existing = acl_get_fd_np(descriptor, ACL_TYPE_EXTENDED);
    if (existing == NULL) {
        return errno == ENOENT || errno == ENOTSUP ? 0 : errno;
    }
    acl_free(existing);
    acl_t empty = acl_init(0);
    return empty == NULL ? errno : set_access_acl(descriptor, empty);
}

int flowdelta_copy_access_acl(int source, int destination) {
    acl_t acl = acl_get_fd_np(source, ACL_TYPE_EXTENDED);
    if (acl == NULL) {
        return errno == ENOENT || errno == ENOTSUP ? 0 : errno;
    }
    return set_access_acl(destination, acl);
}

#elif defined(__linux__)
#include <stdint.h>
#include <stdlib.h>
#include <sys/syscall.h>
#include <sys/xattr.h>

// musl declares no renameat2 wrapper, so call the system call directly. It behaves the same with glibc.
#ifndef RENAME_NOREPLACE
#define RENAME_NOREPLACE (1 << 0)
#endif

static int rename_no_replace(int staging, const char *name, int parent, const char *destination) {
#if defined(SYS_renameat2)
    // The libc syscall wrapper consumes six machine words, even though renameat2 uses five.
    return (int) syscall(SYS_renameat2, (long) staging, (long) (intptr_t) name,
                         (long) parent, (long) (intptr_t) destination, (long) RENAME_NOREPLACE, 0L);
#else
    errno = ENOSYS;
    return -1;
#endif
}

static const char *const access_acl = "system.posix_acl_access";
static const char *const remote_acls[] = {
    "system.nfs4_acl", "system.nfs4_dacl", "system.cifs_acl", "system.smb3_acl"
};

static int check_remote_acl(int descriptor) {
    for (size_t index = 0; index < sizeof(remote_acls) / sizeof(remote_acls[0]); index++) {
        if (fgetxattr(descriptor, remote_acls[index], NULL, 0) >= 0) {
            return ENOTSUP;
        }
        if (errno != ENODATA && errno != ENOTSUP) {
            return errno;
        }
    }
    return 0;
}

int flowdelta_clear_access_acl(int descriptor) {
    int result = check_remote_acl(descriptor);
    if (result != 0) {
        return result;
    }
    if (fremovexattr(descriptor, access_acl) == 0) {
        return 0;
    }
    return errno == ENODATA || errno == ENOTSUP ? 0 : errno;
}

int flowdelta_copy_access_acl(int source, int destination) {
    int remote = check_remote_acl(source);
    if (remote != 0) {
        return remote;
    }
    ssize_t size = fgetxattr(source, access_acl, NULL, 0);
    if (size < 0) {
        return errno == ENODATA || errno == ENOTSUP ? 0 : errno;
    }
    if (size == 0) {
        return 0;
    }
    void *value = malloc((size_t) size);
    if (value == NULL) {
        return ENOMEM;
    }
    ssize_t length = fgetxattr(source, access_acl, value, (size_t) size);
    int result = 0;
    if (length < 0) {
        result = errno;
    } else if (fsetxattr(destination, access_acl, value, (size_t) length, 0) != 0) {
        result = errno;
    }
    free(value);
    return result;
}
#endif

int flowdelta_install_new_file(int staging, const char *name, int parent, const char *destination) {
#if defined(__APPLE__)
    if (renameatx_np(staging, name, parent, destination, RENAME_EXCL) == 0) {
        return 0;
    }
#elif defined(__linux__)
    if (rename_no_replace(staging, name, parent, destination) == 0) {
        return 0;
    }
#endif
    if (errno != ENOSYS && errno != ENOTSUP && errno != EINVAL) {
        return errno;
    }
    return linkat(staging, name, parent, destination, 0) == 0 ? 0 : errno;
}
