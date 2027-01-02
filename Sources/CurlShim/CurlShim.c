#include "CurlShim.h"
#include <curl/curl.h>
#include <pthread.h>
#include <string.h>

const int FTP_STOPPED = CURLE_WRITE_ERROR, FTP_LOGIN_DENIED = CURLE_LOGIN_DENIED, FTP_NO_SUCH_FILE = CURLE_REMOTE_FILE_NOT_FOUND,
          FTP_ACCESS_DENIED = CURLE_REMOTE_ACCESS_DENIED, FTP_NO_RESUME = CURLE_FTP_COULDNT_USE_REST, FTP_NO_HOST = CURLE_COULDNT_RESOLVE_HOST,
          FTP_CANNOT_CONNECT = CURLE_COULDNT_CONNECT, FTP_PARTIAL = CURLE_PARTIAL_FILE;

static pthread_once_t once = PTHREAD_ONCE_INIT;
static void start(void) { curl_global_init(CURL_GLOBAL_DEFAULT); }

/// What goes on during one request. `size` is that of the whole file.
typedef struct { CURL *c; const ftp_request *r; ftp_result *result; curl_off_t size; bool has_begun; } transfer;

/// Whether the server has another version of the file than the one that somebody wants. What it doesn't say can't be compared.
static bool is_another(const transfer *t) {
    curl_off_t date = -1;
    curl_easy_getinfo(t->c, CURLINFO_FILETIME_T, &date);
    return (t->r->size >= 0 && t->size >= 0 && t->r->size != t->size) || (t->r->modified > 0 && date > 0 && t->r->modified != date);
}
static size_t receive(char *data, size_t size, size_t count, void *p) {
    transfer *t = p;
    if (!t->has_begun && is_another(t)) { t->result->has_changed = true; return 0; }
    t->has_begun = true;
    return t->r->receive(data, size * count, t->r->context) ? size * count : 0;
}
/// Gets every line that the server says, and keeps what it has said since it last agreed to something.
static size_t hear(char *data, size_t size, size_t count, void *p) {
    transfer *t = p;
    size_t n = size * count, had = strlen(t->result->refusal);
    if (n && data[0] >= '1' && data[0] <= '3') t->result->refusal[0] = 0;
    else snprintf(t->result->refusal + had, sizeof t->result->refusal - had, "%.*s", (int)n, data);
    // As soon as something arrives, curl only knows the size of the range.
    curl_off_t whole = -1;
    if (!t->has_begun && curl_easy_getinfo(t->c, CURLINFO_CONTENT_LENGTH_DOWNLOAD_T, &whole) == CURLE_OK && whole >= 0) t->size = whole;
    return n;
}
/// Directory listings are of no interest.
static size_t ignore(char *data, size_t size, size_t count, void *p) { (void)data; (void)p; return size * count; }
static int progress(void *p, curl_off_t a, curl_off_t b, curl_off_t c, curl_off_t d) {
    (void)a; (void)b; (void)c; (void)d;
    const ftp_request *r = p;
    return r->go_on(r->context) ? 0 : 1;
}

ftp_session *ftp_open(void) {
    pthread_once(&once, start);
    return (ftp_session *)curl_easy_init();
}
void ftp_close(ftp_session *session) { if (session) curl_easy_cleanup((CURL *)session); }

ftp_result ftp_fetch(const ftp_request *r) {
    ftp_result result = { .code = CURLE_FAILED_INIT, .size = -1, .modified = -1 };
    CURL *c = (CURL *)r->session;
    if (!c) return result;
    transfer t = { .c = c, .r = r, .result = &result, .size = -1 };
    curl_easy_reset(c); // forgets the options, but not the connection
    curl_easy_setopt(c, CURLOPT_URL, r->url);
    curl_easy_setopt(c, CURLOPT_PROTOCOLS_STR, "ftp,ftps");
    curl_easy_setopt(c, CURLOPT_NOSIGNAL, 1L);
    curl_easy_setopt(c, CURLOPT_ERRORBUFFER, result.message);
    curl_easy_setopt(c, CURLOPT_CONNECTTIMEOUT, 15L);
    curl_easy_setopt(c, CURLOPT_FTP_RESPONSE_TIMEOUT, (long)r->patience);
    curl_easy_setopt(c, CURLOPT_LOW_SPEED_LIMIT, 1L);
    curl_easy_setopt(c, CURLOPT_LOW_SPEED_TIME, (long)r->patience);
    curl_easy_setopt(c, CURLOPT_FTP_FILEMETHOD, CURLFTPMETHOD_SINGLECWD);
    curl_easy_setopt(c, CURLOPT_FILETIME, 1L);
    if (r->skip_size) curl_easy_setopt(c, CURLOPT_IGNORE_CONTENT_LENGTH, 1L);
    if (r->user) curl_easy_setopt(c, CURLOPT_USERNAME, r->user);
    if (r->password) curl_easy_setopt(c, CURLOPT_PASSWORD, r->password);
    if (r->proxy) {
        curl_easy_setopt(c, CURLOPT_PROXY, r->proxy);
        // Otherwise a web proxy would be asked to fetch the file itself, and an error page of its would be saved.
        curl_easy_setopt(c, CURLOPT_HTTPPROXYTUNNEL, 1L);
    }
    curl_easy_setopt(c, CURLOPT_HEADERFUNCTION, hear);
    curl_easy_setopt(c, CURLOPT_HEADERDATA, &t);
    curl_easy_setopt(c, CURLOPT_NOPROGRESS, 0L);
    curl_easy_setopt(c, CURLOPT_XFERINFOFUNCTION, progress);
    curl_easy_setopt(c, CURLOPT_XFERINFODATA, r);
    char range[64];
    if (r->only_look) {
        curl_easy_setopt(c, CURLOPT_NOBODY, 1L);
        curl_easy_setopt(c, CURLOPT_WRITEFUNCTION, ignore);
    } else {
        curl_easy_setopt(c, CURLOPT_WRITEFUNCTION, receive);
        curl_easy_setopt(c, CURLOPT_WRITEDATA, &t);
        if (r->count >= 0) {
            snprintf(range, sizeof range, "%lld-%lld", (long long)r->from, (long long)(r->from + r->count - 1));
            curl_easy_setopt(c, CURLOPT_RANGE, range);
        }
    }
    result.code = curl_easy_perform(c);
    curl_off_t n = -1, date = -1;
    curl_easy_getinfo(c, CURLINFO_CONTENT_LENGTH_DOWNLOAD_T, &n);
    curl_easy_getinfo(c, CURLINFO_FILETIME_T, &date);
    curl_easy_getinfo(c, CURLINFO_RESPONSE_CODE, &result.reply);
    result.size = n;
    result.modified = date;
    // Nothing comes of a file that ends before the place that was asked for.
    if (!t.has_begun && (result.code == CURLE_OK || result.code == CURLE_BAD_DOWNLOAD_RESUME)) { t.size = n; result.has_changed = is_another(&t); }
    if (!result.message[0]) strlcpy(result.message, curl_easy_strerror(result.code), sizeof result.message);
    // All of these are about to go out of scope.
    curl_easy_setopt(c, CURLOPT_ERRORBUFFER, NULL);
    curl_easy_setopt(c, CURLOPT_HEADERFUNCTION, ignore);
    curl_easy_setopt(c, CURLOPT_NOPROGRESS, 1L);
    return result;
}
