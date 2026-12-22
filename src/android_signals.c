// Zig 0.16 uses the Linux sigaction layout, which differs from Bionic's.
// Only supply missing wake handlers. Never replace a host handler or SIG_IGN.
#include <signal.h>
#include <stddef.h>

static void wake(int signo) { (void)signo; }

static int install_if_default(int signo) {
    struct sigaction previous;
    if (sigaction(signo, NULL, &previous) != 0) return -1;
    if (previous.sa_handler != SIG_DFL) return 0;
    struct sigaction action = {.sa_handler = wake};
    sigemptyset(&action.sa_mask);
    return sigaction(signo, &action, NULL);
}

int ytm_android_prepare_signals(void) {
    if (install_if_default(SIGPIPE) != 0) return -1;
    return install_if_default(SIGIO);
}
