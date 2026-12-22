// Link against the Android shared library. Run once with no arguments to
// check embedding and once with a video ID for an optional live DNS/TLS test.
#include <assert.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>

extern void *ytm_anonymous_create(void);
extern void ytm_destroy(void *);
extern char *ytm_best_audio(void *, const char *);
extern void ytm_free_str(char *);

static void host_handler(int signo) { (void)signo; }

int main(int argc, char **argv) {
    if (argc == 1) {
        struct sigaction action = {.sa_handler = host_handler};
        sigemptyset(&action.sa_mask);
        assert(sigaction(SIGIO, &action, NULL) == 0);
        action.sa_handler = SIG_IGN;
        assert(sigaction(SIGPIPE, &action, NULL) == 0);
    }
    void *client = ytm_anonymous_create();
    assert(client != NULL);
    if (argc == 1) {
        struct sigaction current;
        assert(sigaction(SIGIO, NULL, &current) == 0);
        assert(current.sa_handler == host_handler);
        assert(sigaction(SIGPIPE, NULL, &current) == 0);
        assert(current.sa_handler == SIG_IGN);
        puts("host signal handlers preserved");
    } else {
        char *audio = ytm_best_audio(client, argv[1]);
        assert(audio && strstr(audio, "\"from_client\"") && strstr(audio, "\"url\""));
        ytm_free_str(audio);
        puts("native resolution with renewal identity passed");
    }
    ytm_destroy(client);
}
