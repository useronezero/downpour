// TLS for bytes that somebody else fetches and sends. Nothing in here touches a socket, so whoever has the socket decides when to look, and
// can take in a lot at once.
#ifndef SEAL_SHIM_H
#define SEAL_SHIM_H

#include <CoreFoundation/CoreFoundation.h>
#include <Security/Security.h>
#include <stddef.h>
#include <stdint.h>

typedef struct seal seal;

enum {
    SEAL_DONE = 0,    // it is done, or there may be more to read
    SEAL_MORE = 1,    // all that was handed over has been used
    SEAL_JUDGE = 2,   // somebody has to look at the certificate, see seal_trust
    SEAL_OVER = 3,    // the other side has said goodbye
    SEAL_FAILED = -1, // see seal_error
};

/// - host: whose certificate it has to be.
/// - peer: which connections may go on where another one has left off, without all the arithmetic at the beginning.
seal *seal_new(const char *host, const char *peer);
void seal_free(seal *s);

/// Hands over what has arrived. It has to stay where it is until SEAL_MORE has been said, or anything of seal_shake.
void seal_feed(seal *s, const void *bytes, size_t count);
/// The beginning. After SEAL_JUDGE, calling it again means that the certificate is fine.
int seal_shake(seal *s);
/// The certificate, together with the rules for this host. To be released by whoever asks.
SecTrustRef seal_trust(seal *s);

/// Decrypts. SEAL_DONE if `made` is more than nothing.
int seal_open(seal *s, void *out, size_t room, size_t *made);
/// Encrypts. What comes of it is in seal_outgoing.
int seal_say(seal *s, const void *bytes, size_t count);

/// What has to be sent, if anything. seal_sent says how much of it is gone.
const void *seal_outgoing(seal *s, size_t *count);
void seal_sent(seal *s, size_t count);

int seal_error(seal *s);

/// Tells filters and firewalls which server a socket is for. They only see its number otherwise.
void socket_for(int socket, const char *host);

#endif
