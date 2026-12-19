#include "Server.h"
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <pthread.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>

#define CLIENTS 24
#define BLOCK 65536
#define HEADER 32768
#define TOKEN_SIZE 32

struct BlurServer {
    int listener, root, overlay, wake[2], sockets[CLIENTS];
    pthread_t thread;
    pthread_mutex_t lock;
    pthread_cond_t empty;
    bool stopped, failed;
    uint16_t port;
    char cookie[64];
    char online_origin[270];
    BlurFailure failure;
};

typedef struct {
    BlurServer *server;
    int slot, fd;
} Client;

// One openat per component. No check-then-open race with symlink replacement.
static int child(int root, const char *name, struct stat *info) {
    if (!name || !*name || *name == '/' || strchr(name, '\\')) return -1;
    char *copy = strdup(name);
    if (!copy) return -1;
    int current = root;
    char *rest = copy, *part;
    while ((part = strsep(&rest, "/"))) {
        int next = -1;
        if (*part && strcmp(part, ".") && strcmp(part, "..")) {
            int flags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK;
            next = openat(current, part, flags | (rest ? O_DIRECTORY : 0));
        }
        if (current != root) close(current);
        current = next;
        if (next < 0) break;
    }
    free(copy);
    if (current >= 0 && (fstat(current, info) || !S_ISREG(info->st_mode))) {
        close(current);
        return -1;
    }
    return current;
}

bool blur_valid_html(const char *root, const char *relative) {
    int dir = open(root, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (dir < 0) return false;
    struct stat info;
    int fd = child(dir, relative, &info);
    close(dir);
    if (fd < 0) return false;
    unsigned char sample[4096];
    ssize_t n = read(fd, sample, sizeof sample);
    close(fd);
    if (n <= 0) return false;
    if (n > 2 && ((sample[0] == 255 && sample[1] == 254) ||
                  (sample[0] == 254 && sample[1] == 255))) return true;
    if (memchr(sample, 0, (size_t)n)) return false;
    for (ssize_t i = 0; i < n; ++i) if (sample[i] > 32) return true;
    return info.st_size > n;
}

static int hex(unsigned char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    return -1;
}

static bool decode(char *path) {
    char *out = path;
    for (char *p = path; *p; ++p) {
        unsigned char c = *p;
        if (c == '%') {
            int hi = hex(p[1]);
            if (hi < 0 || hex(p[2]) < 0) return false;
            c = hi * 16 + hex(p[2]);
            if (c == '/') return false;
            p += 2;
        }
        if (c < 32 || c == 127 || c == '\\') return false;
        *out++ = (char)c;
    }
    *out = 0;
    return true;
}

static const char *mime(char *name, const char **encoding) {
    static const struct { const char *suffix, *type; } types[] = {
        {"html","text/html"}, {"htm","text/html"}, {"css","text/css"},
        {"js","text/javascript"}, {"mjs","text/javascript"}, {"json","application/json"},
        {"wasm","application/wasm"}, {"zip","application/zip"}, {"png","image/png"},
        {"jpg","image/jpeg"}, {"jpeg","image/jpeg"}, {"webp","image/webp"},
        {"svg","image/svg+xml"}, {"gif","image/gif"}, {"ico","image/x-icon"},
        {"avif","image/avif"}, {"mp3","audio/mpeg"}, {"wav","audio/wav"},
        {"ogg","audio/ogg"}, {"m4a","audio/mp4"}, {"mp4","video/mp4"},
        {"webm","video/webm"}, {"ttf","font/ttf"}, {"otf","font/otf"},
        {"woff","font/woff"}, {"woff2","font/woff2"}, {"txt","text/plain"},
        {"xml","application/xml"}, {"webmanifest","application/manifest+json"}
    };
    char *dot = strrchr(name, '.');
    *encoding = "";
    if (dot && (!strcasecmp(dot, ".gz") || !strcasecmp(dot, ".br"))) {
        *encoding = !strcasecmp(dot, ".br") ? "Content-Encoding: br\r\n" : "Content-Encoding: gzip\r\n";
        *dot = 0;
        dot = strrchr(name, '.');
    } else if (dot && !strcasecmp(dot, ".unityweb")) {
        // Unity Decompression Fallback recognizes its own framing in these files.
        *dot = 0;
        dot = strrchr(name, '.');
    }
    if (dot) for (size_t i = 0; i < sizeof types / sizeof types[0]; ++i)
        if (!strcasecmp(dot + 1, types[i].suffix)) return types[i].type;
    return "application/octet-stream";
}

static bool number(const char **s, int64_t *result) {
    const char *start = *s;
    int64_t value = 0;
    while (**s >= '0' && **s <= '9') {
        int digit = *(*s)++ - '0';
        if (value > (INT64_MAX - digit) / 10) return false;
        value = value * 10 + digit;
    }
    *result = value;
    return *s != start;
}

// RFC 9110 permits ignoring multi-range requests and returning the full representation.
static int range(const char *s, int64_t size, int64_t *first, int64_t *last) {
    *first = 0;
    *last = size - 1;
    if (!s || strncasecmp(s,"bytes=",6) || strchr(s, ',')) return 200;
    s += 6;
    if (!size) return 416;
    if (*s == '-') {
        int64_t suffix;
        ++s;
        if (!number(&s, &suffix) || *s || !suffix) return 416;
        if (suffix < size) *first = size - suffix;
    } else {
        if (!number(&s, first) || *first >= size || *s != '-') return 416;
        s++;
        if (*s && (!number(&s, last) || *s || *last < *first)) return 416;
        if (*last >= size) *last = size - 1;
    }
    return 206;
}

static bool send_all(int fd, const char *p, size_t count) {
    while (count) {
#ifdef __APPLE__
        ssize_t sent = send(fd,p,count,0);
#else
        ssize_t sent = send(fd,p,count,MSG_NOSIGNAL);
#endif
        if (sent < 0 && errno == EINTR) continue;
        if (sent <= 0) return false;
        p += sent;
        count -= (size_t)sent;
    }
    return true;
}

static void error_reply(int fd, const char *status, const char *extra) {
    char b[512];
    int n = snprintf(b,sizeof b,"HTTP/1.1 %s\r\n%sCache-Control: no-store\r\n"
                     "Connection: close\r\nContent-Length: 0\r\n\r\n",status,extra);
    if (n > 0 && (size_t)n < sizeof b) send_all(fd,b,(size_t)n);
}

static bool has_cookie(char *value, const char *wanted) {
    char *c;
    while ((c = strsep(&value, ";"))) {
        c += strspn(c," \t");
        if (!strcmp(c,wanted)) return true;
    }
    return false;
}

static void serve(Client *client) {
    BlurServer *s = client->server;
    int fd = client->fd;
    char request[HEADER + 1];
    size_t used = 0;
    for (;;) {
        if (used == HEADER) return error_reply(fd,"431 Headers Too Large","");
        ssize_t n = recv(fd,request + used, HEADER - used,0);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0 || memchr(request + used,0,(size_t)n)) return;
        used += (size_t)n;
        request[used] = 0;
        if (strstr(request,"\r\n\r\n")) break;
    }
    char *line = request, *end = strstr(line,"\r\n");
    *end = 0;
    char *method = strsep(&line," "), *url = strsep(&line," ");
    if (!url || *url != '/' || !line || (strcmp(line,"HTTP/1.1") && strcmp(line,"HTTP/1.0")))
        return error_reply(fd,"400 Bad Request","");
    bool head = !strcmp(method,"HEAD");
    if (!head && strcmp(method,"GET")) return error_reply(fd,"405 Method Not Allowed","Allow: GET, HEAD\r\n");
    char *host = NULL, *bytes = NULL, *match = NULL, *if_range = NULL, *dest = NULL;
    bool allowed = false;
    for (line = end + 2; (end = strstr(line,"\r\n")) && line != end; line = end + 2) {
        *end = 0;
        char *value = strchr(line,':');
        if (!value) return error_reply(fd,"400 Bad Request","");
        *value++ = 0;
        value += strspn(value," \t");
        if (!strcasecmp(line,"Host")) {
            if (host) return error_reply(fd,"400 Bad Request","");
            host = value;
        } else if (!strcasecmp(line,"Range")) bytes = value;
        else if (!strcasecmp(line,"If-None-Match")) match = value;
        else if (!strcasecmp(line,"If-Range")) if_range = value;
        else if (!strcasecmp(line,"Sec-Fetch-Dest")) dest = value;
        else if (!strcasecmp(line,"Cookie")) allowed |= has_cookie(value,s->cookie);
    }
    char expected[64];
    snprintf(expected,sizeof expected,"127.0.0.1:%u",s->port);
    if (!host || strcmp(host,expected) || !allowed) return error_reply(fd,"403 Forbidden","");
    url++;
    url[strcspn(url,"?#")] = 0;
    if (!decode(url)) return error_reply(fd,"400 Bad Request","");
    char path[HEADER + 16];
    size_t length = strlen(url);
    snprintf(path,sizeof path,"%s%s",url,(!length || url[length-1] == '/') ? "index.html" : "");
    struct stat st;
    int file = s->overlay < 0 ? -1 : child(s->overlay,path,&st);
    if (file < 0) file = child(s->root,path,&st);
    if (file < 0) {
        error_reply(fd,"404 Not Found","");
        if (s->failure && dest && (!strcmp(dest,"script") || !strcmp(dest,"worker")))
            s->failure(s->port,404);
        return;
    }
    const char *encoding, *type = mime(path,&encoding);
#ifdef __APPLE__
    long nanos = st.st_mtimespec.tv_nsec;
#else
    long nanos = st.st_mtim.tv_nsec;
#endif
    char etag[180];
    snprintf(etag,sizeof etag,"\"%ju-%jd-%jd-%ld\"",(uintmax_t)st.st_ino,
             (intmax_t)st.st_size,(intmax_t)st.st_mtime,nanos);
    int64_t first, last, size = st.st_size;
    int status = range(if_range && strcmp(if_range,etag) ? NULL : bytes,size,&first,&last);
    char extra[200] = "";
    char policy[640];
    snprintf(policy,sizeof policy,
        "Content-Security-Policy: default-src 'self' data: blob: 'unsafe-inline' 'unsafe-eval'; "
        "connect-src 'self' blob: data:%s%s; form-action 'none'; frame-ancestors 'self'\r\n",
        s->online_origin[0] ? " " : "", s->online_origin);
    if (match && !strcmp(match,etag)) {
        char cached[1024];
        int n = snprintf(cached,sizeof cached,"HTTP/1.1 304 Not Modified\r\nETag: %s\r\n"
                         "Cache-Control: private, no-cache\r\n%sConnection: close\r\n\r\n",etag,policy);
        if (n > 0 && (size_t)n < sizeof cached) send_all(fd,cached,(size_t)n);
    } else if (status == 416) {
        snprintf(extra,sizeof extra,"Content-Range: bytes */%" PRId64 "\r\n",size);
        error_reply(fd,"416 Range Not Satisfiable",extra);
    } else {
        if (status == 206)
            snprintf(extra,sizeof extra,"Content-Range: bytes %" PRId64 "-%" PRId64 "/%" PRId64 "\r\n",first,last,size);
        char header[2048];
        int64_t remaining = last - first + 1;
        int n = snprintf(header,sizeof header,
            "HTTP/1.1 %s\r\nContent-Type: %s\r\n%s%sContent-Length: %" PRId64 "\r\n"
            "Accept-Ranges: bytes\r\nETag: %s\r\nCache-Control: private, no-cache\r\n"
            "Cross-Origin-Opener-Policy: same-origin\r\nCross-Origin-Embedder-Policy: require-corp\r\n"
            "Cross-Origin-Resource-Policy: same-origin\r\n"
            "%s"
            "Connection: close\r\n\r\n",
            status == 206 ? "206 Partial Content" : "200 OK",type,encoding,extra,remaining,etag,policy);
        if (n > 0 && (size_t)n < sizeof header && send_all(fd,header,(size_t)n) && !head && remaining) {
            char *block = malloc(BLOCK);
            while (block && remaining) {
                size_t len = remaining > BLOCK ? BLOCK : (size_t)remaining;
                ssize_t got = pread(file,block,len,(off_t)first);
                if (got < 0 && errno == EINTR) continue;
                if (got <= 0) {
                    if (s->failure) s->failure(s->port,500);
                    break;
                }
                if (!send_all(fd,block,(size_t)got)) break;
                first += got;
                remaining -= got;
            }
            free(block);
        }
    }
    close(file);
}

static void *worker(void *arg) {
    Client *c = arg;
    BlurServer *s = c->server;
    serve(c);
    pthread_mutex_lock(&s->lock);
    close(c->fd);
    s->sockets[c->slot] = -1;
    pthread_cond_signal(&s->empty);
    pthread_mutex_unlock(&s->lock);
    free(c);
    return NULL;
}

static void *accept_loop(void *arg) {
    BlurServer *s = arg;
    struct pollfd fds[] = {{s->listener,POLLIN,0}, {s->wake[0],POLLIN,0}};
    for (;;) {
        int n = poll(fds,2,-1);
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 || fds[1].revents || !(fds[0].revents & POLLIN)) break;
        int fd = accept(s->listener,NULL,NULL);
        if (fd < 0) {
            if (errno == EINTR || errno == ECONNABORTED || errno == EAGAIN) continue;
            break;
        }
        fcntl(fd,F_SETFL,0);
#ifdef __APPLE__
        int one = 1;
        setsockopt(fd,SOL_SOCKET,SO_NOSIGPIPE,&one,sizeof one);
#endif
        struct timeval timeout = {15,0};
        setsockopt(fd,SOL_SOCKET,SO_RCVTIMEO,&timeout,sizeof timeout);
        setsockopt(fd,SOL_SOCKET,SO_SNDTIMEO,&timeout,sizeof timeout);
        pthread_mutex_lock(&s->lock);
        int i = 0;
        while (i < CLIENTS && s->sockets[i] != -1) i++;
        Client *c = i < CLIENTS && !s->stopped ? malloc(sizeof *c) : NULL;
        if (c) {
            *c = (Client){s,i,fd};
            s->sockets[i] = fd;
            pthread_t t;
            if (pthread_create(&t,NULL,worker,c) == 0) {
                pthread_detach(t);
                pthread_mutex_unlock(&s->lock);
                continue;
            }
            s->sockets[i] = -1;
            free(c);
        }
        pthread_mutex_unlock(&s->lock);
        error_reply(fd,"503 Service Unavailable","");
        close(fd);
    }
    pthread_mutex_lock(&s->lock);
    s->failed = true;
    if (!s->stopped && s->failure) s->failure(s->port,503);
    pthread_mutex_unlock(&s->lock);
    return NULL;
}

static bool secure_origin(const char *str) {
    if (!str || strncmp(str,"wss://",6) || strlen(str) >= 270) return false;
    const char *p = str+6;
    size_t label = 0, host = 0;
    for (; *p && *p!=':'; ++p, ++host) {
        char c = *p;
        if (c=='.') {
            if (!label || p[-1]=='-') return false;
            label = 0;
        } else {
            if (!((c>='a'&&c<='z') || (c>='0'&&c<='9') || (c=='-' && label))) return false;
            if (++label > 63) return false;
        }
    }
    if (!label || p[-1]=='-' || host > 253) return false;
    if (!*p) return true;
    unsigned port = 0, digits = 0;
    while (*++p) {
        if (*p<'0' || *p>'9' || ++digits>5) return false;
        port = port*10+(*p-'0');
    }
    return port > 0 && port <= 65535;
}

BlurServer *blur_start(const char *root, uint16_t port, const char *token, BlurFailure failure) {
    return blur_start_online(root, port, token, NULL, failure);
}

BlurServer *blur_start_online(const char *root, uint16_t port, const char *token, const char *origin, BlurFailure failure) {
    return blur_start_overlay(root, NULL, port, token, origin, failure);
}

BlurServer *blur_start_overlay(const char *root, const char *overlay, uint16_t port, const char *token, const char *origin, BlurFailure failure) {
    if ((origin && !secure_origin(origin)) || strlen(token) != TOKEN_SIZE) { errno = EINVAL; return NULL; }
    BlurServer *s = calloc(1,sizeof *s);
    if (!s) return NULL;
    s->failure = failure;
    if (origin) memcpy(s->online_origin,origin,strlen(origin)+1);
    snprintf(s->cookie,sizeof s->cookie,"blur_session=%s",token);
    for (int i = 0; i < CLIENTS; ++i) s->sockets[i] = -1;
    s->listener = -1;
    s->overlay = -1;
    s->wake[0] = s->wake[1] = -1;
    s->root = open(root,O_RDONLY | O_CLOEXEC | O_DIRECTORY);
    if (s->root < 0 || pipe(s->wake)) goto fail;
    if (overlay) {
        s->overlay = open(overlay,O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW);
        if (s->overlay < 0) goto fail;
    }
    s->listener = socket(AF_INET,SOCK_STREAM,0);
    if (s->listener < 0 || fcntl(s->listener,F_SETFL,O_NONBLOCK) < 0) goto fail;
    int one = 1;
    setsockopt(s->listener,SOL_SOCKET,SO_REUSEADDR,&one,sizeof one);
    struct sockaddr_in addr = {0};
#ifdef __APPLE__
    addr.sin_len = sizeof addr;
#endif
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = htons(port);
    socklen_t len = sizeof addr;
    if (bind(s->listener,(struct sockaddr *)&addr,len) || listen(s->listener,64) ||
        getsockname(s->listener,(struct sockaddr *)&addr,&len)) goto fail;
    s->port = ntohs(addr.sin_port);
    pthread_mutex_init(&s->lock,NULL);
    pthread_cond_init(&s->empty,NULL);
    int rc = pthread_create(&s->thread,NULL,accept_loop,s);
    if (!rc) return s;
    pthread_cond_destroy(&s->empty);
    pthread_mutex_destroy(&s->lock);
    errno = rc;
fail: {
        int saved = errno;
        if (s->root >= 0) close(s->root);
        if (s->overlay >= 0) close(s->overlay);
        if (s->listener >= 0) close(s->listener);
        if (s->wake[0] >= 0) close(s->wake[0]);
        if (s->wake[1] >= 0) close(s->wake[1]);
        free(s);
        errno = saved;
        return NULL;
    }
}

uint16_t blur_port(const BlurServer *s) { return s->port; }

bool blur_ready(BlurServer *s) {
    pthread_mutex_lock(&s->lock);
    // listen() has succeeded before publication. Check the bound endpoint
    // and accept loop state without relying on Darwin's SO_ACCEPTCONN.
    struct sockaddr_in bound = {0};
    socklen_t len = sizeof bound;
    bool ok = !s->stopped && !s->failed &&
        getsockname(s->listener, (struct sockaddr *)&bound, &len) == 0 &&
        bound.sin_family == AF_INET && bound.sin_port == htons(s->port) &&
        bound.sin_addr.s_addr == htonl(INADDR_LOOPBACK);
    pthread_mutex_unlock(&s->lock);
    return ok;
}

// Only the owner calls stop, after the last ready/port query.
void blur_stop(BlurServer *s) {
    pthread_mutex_lock(&s->lock);
    s->stopped = true;
    for (int i = 0; i < CLIENTS; ++i)
        if (s->sockets[i] >= 0) shutdown(s->sockets[i],SHUT_RDWR);
    pthread_mutex_unlock(&s->lock);
    close(s->wake[1]);
    pthread_join(s->thread,NULL);
    pthread_mutex_lock(&s->lock);
    for (int i = 0; i < CLIENTS; ++i)
        while (s->sockets[i] >= 0) pthread_cond_wait(&s->empty,&s->lock);
    pthread_mutex_unlock(&s->lock);
    pthread_cond_destroy(&s->empty);
    pthread_mutex_destroy(&s->lock);
    close(s->wake[0]);
    close(s->listener);
    close(s->root);
    if (s->overlay >= 0) close(s->overlay);
    free(s);
}
