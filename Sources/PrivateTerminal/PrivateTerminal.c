#include "PrivateTerminal.h"
#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <termios.h>
#include <unistd.h>

static pthread_mutex_t input_lock = PTHREAD_MUTEX_INITIALIZER;
static struct termios original;

int xyz_has_private_terminal(void) {
    struct stat input, output;
    struct termios mode;
    return !getenv("SSH_CONNECTION") && !getenv("SSH_TTY") &&
           isatty(STDIN_FILENO) && isatty(STDERR_FILENO) &&
           fstat(STDIN_FILENO, &input) == 0 && fstat(STDERR_FILENO, &output) == 0 &&
           input.st_rdev == output.st_rdev && tcgetpgrp(STDIN_FILENO) == getpgrp() &&
           tcgetattr(STDIN_FILENO, &mode) == 0 && (mode.c_lflag & ICANON);
}

static void restore_on_signal(int sig) {
    // Swift unwinding does not run on terminal signals. Use only async-signal-safe calls here.
    tcsetattr(STDIN_FILENO, TCSAFLUSH, &original);
    (void)write(STDERR_FILENO, "\n", 1);
    _exit(128 + sig);
}

static int write_prompt(const char *prompt) {
    size_t remaining = strlen(prompt);
    while (remaining > 0) {
        ssize_t count = write(STDERR_FILENO, prompt, remaining);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) return 0;
        prompt += count;
        remaining -= (size_t)count;
    }
    return 1;
}

ssize_t xyz_read_secret(const char *prompt, char *buffer, size_t capacity) {
    const int signals[] = { SIGINT, SIGQUIT, SIGHUP, SIGTERM, SIGTSTP };
    struct sigaction previous[sizeof signals / sizeof *signals];
    struct sigaction action = {0};
    size_t installed = 0;
    ssize_t result = -1;

    pthread_mutex_lock(&input_lock);
    if (!xyz_has_private_terminal() || tcgetattr(STDIN_FILENO, &original) != 0) goto done;
    sigfillset(&action.sa_mask);
    action.sa_handler = restore_on_signal;
    for (; installed < sizeof signals / sizeof *signals; ++installed) {
        if (sigaction(signals[installed], &action, &previous[installed]) != 0) goto done;
    }

    struct termios hidden = original;
    hidden.c_lflag &= ~(ECHO | ECHONL);
    hidden.c_lflag |= ISIG;
    if (tcsetattr(STDIN_FILENO, TCSAFLUSH, &hidden) != 0) goto done;
    struct termios applied;
    if (tcgetattr(STDIN_FILENO, &applied) == 0 && !(applied.c_lflag & (ECHO | ECHONL)) &&
        write_prompt(prompt)) {
        ssize_t count;
        do { count = read(STDIN_FILENO, buffer, capacity); } while (count < 0 && errno == EINTR);
        if (count > 0 && buffer[count - 1] == '\n') result = count - 1;
    }
    int restored;
    do { restored = tcsetattr(STDIN_FILENO, TCSAFLUSH, &original); } while (restored < 0 && errno == EINTR);
    if (restored != 0) result = -1;
    (void)write(STDERR_FILENO, "\n", 1);

done:
    while (installed > 0) {
        --installed;
        sigaction(signals[installed], &previous[installed], NULL);
    }
    pthread_mutex_unlock(&input_lock);
    return result;
}
