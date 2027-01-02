// macOS comes with libcurl, which still speaks FTP. Its functions take a variable number of arguments, which
// Swift can't call, so this wraps the few that are needed.
#ifndef CURL_SHIM_H
#define CURL_SHIM_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/// Keeps a connection to the server open between requests.
typedef struct ftp_session ftp_session;
ftp_session *ftp_open(void);
void ftp_close(ftp_session *session);

typedef struct {
    ftp_session *session;
    const char *url;
    const char *user;      // may be NULL
    const char *password;  // may be NULL
    const char *proxy;     // may be NULL
    int64_t from;          // where to start
    int64_t count;         // how many bytes, or -1 for everything
    int64_t size;          // how large the whole file has to be, or -1. Nothing is fetched of any other version
    int64_t modified;      // the same for its date
    bool only_look;        // find out the size and date, and fetch nothing
    bool skip_size;        // don't ask for the size, for servers that answer as if the file didn't exist
    int patience;          // seconds without any data before giving up

    /// Returns false to stop.
    bool (*receive)(const void *data, size_t count, void *context);
    /// Called about once a second, also when nothing arrives. Returns false to stop.
    bool (*go_on)(void *context);
    void *context;
} ftp_request;

typedef struct {
    int code;              // curl's own, 0 means everything went well
    long reply;            // the server's last answer, such as 550
    int64_t size;          // -1 if unknown
    int64_t modified;      // seconds since 1970, or -1
    bool has_changed;      // the server has another version than the one that was asked for
    char message[256];
    char refusal[512];     // what the server has said when it last turned something down
} ftp_result;

ftp_result ftp_fetch(const ftp_request *request);

extern const int FTP_STOPPED, FTP_LOGIN_DENIED, FTP_NO_SUCH_FILE, FTP_ACCESS_DENIED, FTP_NO_RESUME, FTP_NO_HOST, FTP_CANNOT_CONNECT, FTP_PARTIAL;

#endif
