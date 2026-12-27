#ifndef CPOSTACCESS_H
#define CPOSTACCESS_H
/* 0: no ACL mutation grants, 1: a grant exists, -1: inspection failed (errno). */
int post_acl_mutation(int fd);
#endif
