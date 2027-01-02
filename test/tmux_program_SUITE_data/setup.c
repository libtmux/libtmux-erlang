#define _DEFAULT_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

static void hold_pipe(int fd)
{
    char byte;
    ssize_t count;
    do {
        count = read(fd, &byte, sizeof byte);
    } while (count < 0 && errno == EINTR);
    _exit(count < 0 ? 71 : 70);
}

static void hold_setup(const char *socket)
{
    const char *ready = getenv("LIBTMUX_TEST_PROGRAM_READY");
    int gate[2];
    if (ready == NULL || socket == NULL || pipe(gate) < 0 ||
        signal(SIGTERM, SIG_IGN) == SIG_ERR || signal(SIGHUP, SIG_IGN) == SIG_ERR)
        _exit(68);
    pid_t child = fork();
    if (child < 0)
        _exit(68);
    if (child == 0)
        hold_pipe(gate[0]);
    int fd = open(ready, O_WRONLY);
    if (fd < 0 || dprintf(fd, "%ld\t%ld\t%ld\t%s\n",
            (long)getpid(), (long)child, (long)getpgrp(), socket) < 0 || close(fd) < 0)
        _exit(69);
    hold_pipe(gate[0]);
}

/* Report that the first client is about to run, then wait until the test resumes
 * it. Later clients find no pipe and run at once. */
static void pause_client(void)
{
    const char *ready = getenv("LIBTMUX_TEST_PROGRAM_READY");
    const char *resume = getenv("LIBTMUX_TEST_PROGRAM_RESUME");
    char byte;
    if (ready != NULL && access(ready, F_OK) < 0 && errno == ENOENT)
        return;
    int fd = ready == NULL || resume == NULL ? -1 : open(ready, O_WRONLY);
    if (fd < 0 || unlink(ready) < 0 || dprintf(fd, "paused\n") < 0 || close(fd) < 0)
        _exit(67);
    fd = open(resume, O_RDONLY);
    if (fd < 0 || read(fd, &byte, sizeof byte) != 1 || close(fd) < 0)
        _exit(67);
}

/* Keep a start from finishing: hold tmux's start lock or drop its ready line. */
static void cut_start(const char *cut, const char *socket)
{
    char path[256];
    int fd;
    if (strcmp(cut, "lock") == 0) {
        int size = snprintf(path, sizeof path, "%s.lock", socket);
        if (size < 0 || (size_t)size >= sizeof path)
            _exit(64);
        fd = open(path, O_WRONLY | O_CREAT, 0600);
        if (fd < 0 || flock(fd, LOCK_EX) < 0)
            _exit(64);
    } else {
        fd = open("/dev/null", O_WRONLY);
        if (fd < 0 || dup2(fd, STDOUT_FILENO) < 0 || close(fd) < 0)
            _exit(64);
    }
}

int main(int argc, char **argv)
{
    const char *version = getenv("LIBTMUX_TEST_PROGRAM_VERSION");
    if (argc == 2 && strcmp(argv[1], "-V") == 0 && version != NULL)
        return puts(version) < 0 ? 65 : 0;
    const char *socket = NULL;
    const char *blocked = getenv("LIBTMUX_TEST_PROGRAM_BLOCK");
    const char *slow = getenv("LIBTMUX_TEST_PROGRAM_SLOW");
    const char *paused = getenv("LIBTMUX_TEST_PROGRAM_PAUSE");
    const char *cut = getenv("LIBTMUX_TEST_PROGRAM_CUT");
    const char *daemon = getenv("LIBTMUX_TEST_PROGRAM_DAEMON");
    static char probe[64];
    if (blocked == NULL && slow == NULL && paused == NULL && cut == NULL && daemon == NULL)
        blocked = "new-session";
    for (int index = 1; index < argc; index++) {
        if (paused != NULL && strcmp(argv[index], paused) == 0) {
            pause_client();
            break;
        }
        if (cut != NULL && socket != NULL && strcmp(argv[index], "start-server") == 0) {
            cut_start(cut, socket);
            break;
        }
        if (daemon != NULL && strcmp(argv[index], "#{pid}\t#{version}") == 0) {
            /* Report another release for the daemon. */
            int size = snprintf(probe, sizeof probe, "#{pid}\t%s", daemon);
            if (size < 0 || (size_t)size >= sizeof probe)
                return 64;
            argv[index] = probe;
        } else if (slow != NULL && strcmp(argv[index], slow) == 0) {
            /* Outlast a sub-second bound on one setup step. */
            struct timespec delay = {.tv_sec = 1, .tv_nsec = 200000000};
            while (nanosleep(&delay, &delay) < 0 && errno == EINTR)
                ;
        } else if (strcmp(argv[index], "-S") == 0 && index + 1 < argc)
            socket = argv[++index];
        else if (blocked != NULL && strcmp(argv[index], blocked) == 0) {
            const char *marker = getenv("LIBTMUX_TEST_PROGRAM_MARKER");
            if (marker != NULL) {
                FILE *file = fopen(marker, "wx");
                return file != NULL && fclose(file) == 0 ? 66 : 65;
            }
            hold_setup(socket == NULL ? "-" : socket);
        }
    }
    const char *tmux = getenv("LIBTMUX_TEST_PROGRAM_REAL");
    if (tmux == NULL)
        return 68;
    execv(tmux, argv);
    return 68;
}
