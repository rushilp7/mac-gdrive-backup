// Tiny launcher for ~/.mac-backup/mac-backup.sh.
//
// macOS only lets a background job read protected folders (Desktop, Documents,
// Mail, Messages, ...) if the process launchd started has Full Disk Access.
// Granting that to this single binary is much narrower than granting it to
// /bin/bash. It stays alive as the parent so the access applies to the script
// and to rclone underneath it.
#include <errno.h>
#include <pwd.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

int main(int argc, char *argv[]) {
    const char *home = getenv("HOME");
    if (!home || !*home) {
        struct passwd *pw = getpwuid(getuid());
        if (!pw) return 1;
        home = pw->pw_dir;
    }
    char script[2048];
    snprintf(script, sizeof script, "%s/.mac-backup/mac-backup.sh", home);

    char **args = calloc((size_t)argc + 2, sizeof(char *));
    if (!args) return 1;
    args[0] = "/bin/bash";
    args[1] = script;
    for (int i = 1; i < argc; i++) args[i + 1] = argv[i];

    pid_t pid;
    int rc = posix_spawn(&pid, "/bin/bash", NULL, NULL, args, environ);
    if (rc != 0) {
        fprintf(stderr, "mac-backup: cannot start script: %s\n", strerror(rc));
        return 1;
    }
    int status;
    while (waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) return 1;
    }
    return WIFEXITED(status) ? WEXITSTATUS(status) : 1;
}
