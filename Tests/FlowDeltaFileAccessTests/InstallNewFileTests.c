#define _GNU_SOURCE

#include "FlowDeltaFileAccess.h"

#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdint.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

static int parent;
static const char *destination;
static int rename_calls;

// Linked only into this executable. Exercise the actual linkat fallback on a filesystem without depending on
// which filesystems the runner supports, and inspect the words received by libc's variadic interface.
long __wrap_syscall(long number, ...) {
    assert(number == SYS_renameat2);
    va_list arguments;
    va_start(arguments, number);
    assert(va_arg(arguments, long) == AT_FDCWD);
    assert(strcmp((const char *) (intptr_t) va_arg(arguments, long), "staged") == 0);
    assert(va_arg(arguments, long) == parent);
    assert(strcmp((const char *) (intptr_t) va_arg(arguments, long), destination) == 0);
    assert(va_arg(arguments, long) == 1L); // RENAME_NOREPLACE
    assert(va_arg(arguments, long) == 0L);
    va_end(arguments);
    rename_calls++;
    errno = ENOSYS;
    return -1;
}

static void create_file(const char *name, char contents) {
    int file = open(name, O_WRONLY | O_CREAT | O_EXCL, 0600);
    assert(file >= 0);
    assert(write(file, &contents, 1) == 1);
    assert(close(file) == 0);
}

int main(int argc, char *argv[]) {
    assert(argc == 2);
    assert(chdir(argv[1]) == 0);
    parent = open(".", O_RDONLY | O_DIRECTORY);
    assert(parent >= 0);
    create_file("staged", 's');

    destination = "created";
    assert(flowdelta_install_new_file(AT_FDCWD, "staged", parent, destination) == 0);
    struct stat staged;
    struct stat created;
    assert(stat("staged", &staged) == 0);
    assert(stat(destination, &created) == 0);
    assert(staged.st_dev == created.st_dev && staged.st_ino == created.st_ino);

    destination = "occupied";
    create_file(destination, 'o');
    assert(flowdelta_install_new_file(AT_FDCWD, "staged", parent, destination) == EEXIST);
    int occupied = open(destination, O_RDONLY);
    char sentinel;
    assert(occupied >= 0);
    assert(read(occupied, &sentinel, 1) == 1 && sentinel == 'o');
    assert(close(occupied) == 0);
    assert(close(parent) == 0);
    assert(rename_calls == 2);
    return 0;
}
