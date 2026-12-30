#include "SealShim.h"
#include <Security/SecureTransport.h>
#include <networkext/ne_socket.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>

// Apple would rather have everybody use Network.framework, which does TLS only together with sockets of its own.
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

struct seal {
    SSLContextRef context;
    const uint8_t *in;
    size_t left;
    uint8_t *kept;
    uint8_t *out;
    size_t from, to, room;
    int error;
};

static OSStatus take(SSLConnectionRef me, void *bytes, size_t *count) {
    seal *s = (seal *)me;
    size_t n = *count < s->left ? *count : s->left;
    memcpy(bytes, s->in, n);
    s->in += n;
    s->left -= n;
    bool all = n == *count;
    *count = n;
    return all ? errSecSuccess : errSSLWouldBlock;
}

static OSStatus give(SSLConnectionRef me, const void *bytes, size_t *count) {
    seal *s = (seal *)me;
    if (s->to + *count > s->room) {
        size_t room = (s->to + *count) * 2;
        uint8_t *more = realloc(s->out, room);
        if (!more) { *count = 0; return errSecAllocate; }
        s->out = more;
        s->room = room;
    }
    memcpy(s->out + s->to, bytes, *count);
    s->to += *count;
    return errSecSuccess;
}

/// Only the best that TLS 1.2 has: a key that is made for this one connection and forgotten afterwards, and AES in the way that processors have
/// built in. A server that can't do any of these is left to URLSession.
static const SSLCipherSuite best[] = {
    TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256, TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256,
    TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384, TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384,
};

seal *seal_new(const char *host, const char *peer) {
    seal *s = calloc(1, sizeof *s);
    if (!s) return NULL;
    s->context = SSLCreateContext(NULL, kSSLClientSide, kSSLStreamType);
    CFStringRef name = CFSTR("http/1.1");
    CFArrayRef names = CFArrayCreate(NULL, (const void **)&name, 1, &kCFTypeArrayCallBacks);
    bool fine = s->context && names
        && SSLSetIOFuncs(s->context, take, give) == errSecSuccess
        && SSLSetConnection(s->context, s) == errSecSuccess
        && SSLSetPeerDomainName(s->context, host, strlen(host)) == errSecSuccess
        && SSLSetProtocolVersionMin(s->context, kTLSProtocol12) == errSecSuccess
        && SSLSetEnabledCiphers(s->context, best, sizeof best / sizeof *best) == errSecSuccess
        && SSLSetSessionOption(s->context, kSSLSessionOptionBreakOnServerAuth, true) == errSecSuccess
        && SSLSetPeerID(s->context, peer, strlen(peer)) == errSecSuccess
        && SSLSetALPNProtocols(s->context, names) == errSecSuccess;
    if (names) CFRelease(names);
    if (fine) return s;
    seal_free(s);
    return NULL;
}

void seal_free(seal *s) {
    if (!s) return;
    if (s->context) CFRelease(s->context);
    free(s->out);
    free(s->kept);
    free(s);
}

void seal_feed(seal *s, const void *bytes, size_t count) { s->in = bytes; s->left = count; }

int seal_shake(seal *s) {
    OSStatus e = SSLHandshake(s->context);
    // Judging a certificate can take a while, and nobody has to wait with the buffer that this came in.
    if (s->left > 0) {
        uint8_t *rest = malloc(s->left);
        if (!rest) { s->error = errSecAllocate; return SEAL_FAILED; }
        memcpy(rest, s->in, s->left);
        free(s->kept);
        s->in = s->kept = rest;
    }
    if (e == errSecSuccess) return SEAL_DONE;
    if (e == errSSLWouldBlock) return SEAL_MORE;
    if (e == errSSLServerAuthCompleted) return SEAL_JUDGE;
    s->error = (int)e;
    return SEAL_FAILED;
}

SecTrustRef seal_trust(seal *s) {
    SecTrustRef trust = NULL;
    return SSLCopyPeerTrust(s->context, &trust) == errSecSuccess ? trust : NULL;
}

int seal_open(seal *s, void *out, size_t room, size_t *made) {
    *made = 0;
    OSStatus e = SSLRead(s->context, out, room, made);
    if (*made > 0) return SEAL_DONE;
    if (e == errSSLWouldBlock || e == errSecSuccess) return SEAL_MORE;
    if (e == errSSLClosedGraceful || e == errSSLClosedNoNotify) return SEAL_OVER;
    s->error = (int)e;
    return SEAL_FAILED;
}

int seal_say(seal *s, const void *bytes, size_t count) {
    size_t done = 0;
    OSStatus e = SSLWrite(s->context, bytes, count, &done);
    if (e == errSecSuccess && done == count) return SEAL_DONE;
    s->error = (int)e;
    return SEAL_FAILED;
}

const void *seal_outgoing(seal *s, size_t *count) { *count = s->to - s->from; return s->out + s->from; }

void seal_sent(seal *s, size_t count) {
    s->from += count;
    if (s->from == s->to) s->from = s->to = 0;
}

int seal_error(seal *s) { return s->error; }

void socket_for(int socket, const char *host) {
    if (__builtin_available(macOS 12.0, *)) ne_socket_set_domains(socket, &host, 1);
}
