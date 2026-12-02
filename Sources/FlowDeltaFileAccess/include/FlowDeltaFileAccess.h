#ifndef FLOWDELTA_FILE_ACCESS_H
#define FLOWDELTA_FILE_ACCESS_H

// These return an errno value on failure, or zero on success.
int flowdelta_clear_access_acl(int descriptor);
int flowdelta_copy_access_acl(int source, int destination);
int flowdelta_install_new_file(int staging, const char *name, int parent, const char *destination);

#endif
