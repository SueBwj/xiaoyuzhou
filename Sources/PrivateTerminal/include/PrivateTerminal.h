#ifndef PRIVATE_TERMINAL_H
#define PRIVATE_TERMINAL_H

#include <stddef.h>
#include <sys/types.h>

int xyz_has_private_terminal(void);
ssize_t xyz_read_secret(const char *prompt, char *buffer, size_t capacity);

#endif
