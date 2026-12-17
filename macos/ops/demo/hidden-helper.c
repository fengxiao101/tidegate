// hidden-helper — the demo's stand-in for malware. Harmless: it opens one
// connection to example.com, holds it 3 s, and exits. launchd starts it
// every 15 s, the way real malware "checks in" with its server.
//
// Unsigned on purpose: like most malware, nobody Apple can hold to account
// vouches for it, so Tidegate never offers to allow it.
//
//   cc -O2 -o hidden-helper hidden-helper.c

#include <netdb.h>
#include <stdio.h>
#include <sys/socket.h>
#include <unistd.h>

int main(void) {
    struct addrinfo hints = {.ai_family = AF_INET, .ai_socktype = SOCK_STREAM};
    struct addrinfo *server = NULL;
    if (getaddrinfo("example.com", "443", &hints, &server) != 0) {
        puts("could not look up example.com");
        return 1;
    }
    int connection = socket(server->ai_family, server->ai_socktype, 0);
    // Give up after 8 s: a refused connection is never answered, it just
    // waits, and launchd will not start the next try while this one runs.
    struct timeval limit = {.tv_sec = 8};
    setsockopt(connection, SOL_SOCKET, SO_SNDTIMEO, &limit, sizeof limit);
    if (connect(connection, server->ai_addr, server->ai_addrlen) != 0) {
        puts("blocked: could not reach example.com");
        return 1;
    }
    // Held open so Tidegate can see who owns it (it looks once a second).
    sleep(3);
    puts("reached example.com");
    close(connection);
    return 0;
}
