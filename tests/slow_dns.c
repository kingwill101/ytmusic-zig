// Linked only into the DNS regression test, never into the library.
#include <netdb.h>
#include <unistd.h>
#include <string.h>
#include <assert.h>

int getaddrinfo(const char *host, const char *service,
                const struct addrinfo *hints, struct addrinfo **out) {
    (void)service;
    (void)hints;
    (void)out;
    sleep(9);
    assert(strcmp(host, "slow.example") == 0);
    return EAI_AGAIN;
}
