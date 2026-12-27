#include "CPostAccess.h"
#include <errno.h>
#if defined(__APPLE__)
#include <sys/acl.h>
#include <unistd.h>
int post_acl_mutation(int fd) {
    acl_t acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED);
    if (!acl) {
        int saved = errno;
        /* ENOENT on a live descriptor means no ACL only on an ACL-capable volume. */
        if (saved == ENOENT) {
            long supported = fpathconf(fd, _PC_EXTENDED_SECURITY_NP);
            if (supported == 1) return 0;
            if (supported == 0) errno = EOPNOTSUPP;
            return -1;
        }
        errno = saved;
        return -1;
    }
    acl_entry_t entry;
    int next = ACL_FIRST_ENTRY, result;
    while ((result = acl_get_entry(acl, next, &entry)) == 0) {
        next = ACL_NEXT_ENTRY;
        acl_tag_t tag;
        acl_permset_t perms;
        if (acl_get_tag_type(entry, &tag) || acl_get_permset(entry, &perms)) {
            acl_free(acl); return -1;
        }
        if (tag != ACL_EXTENDED_ALLOW) continue;
        acl_perm_t writes[] = { ACL_WRITE_DATA, ACL_APPEND_DATA, ACL_DELETE,
            ACL_DELETE_CHILD, ACL_WRITE_ATTRIBUTES, ACL_WRITE_EXTATTRIBUTES,
            ACL_WRITE_SECURITY, ACL_CHANGE_OWNER };
        for (unsigned i = 0; i < sizeof(writes) / sizeof(writes[0]); ++i) {
            int granted = acl_get_perm_np(perms, writes[i]);
            if (granted != 0) { acl_free(acl); return granted < 0 ? -1 : 1; }
        }
    }
    int saved = errno;
    acl_free(acl);
    /* Darwin uses EINVAL to signal the end of the entry list. */
    if (result < 0 && saved != EINVAL) { errno = saved; return -1; }
    return 0;
}
#elif defined(__linux__)
#include <sys/xattr.h>
int post_acl_mutation(int fd) {
    /* Conservatively refuse extended POSIX ACLs, including inheritable ones. */
    const char *names[] = { "system.posix_acl_access", "system.posix_acl_default" };
    for (unsigned i = 0; i < 2; ++i) {
        ssize_t size = fgetxattr(fd, names[i], 0, 0);
        if (size >= 0) return 1;
        if (errno != ENODATA) return -1;
    }
    return 0;
}
#else
int post_acl_mutation(int fd) { (void)fd; errno = ENOTSUP; return -1; }
#endif
