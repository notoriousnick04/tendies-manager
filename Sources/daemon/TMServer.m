#import "TMServer.h"
#import "TMStore.h"
#import "TMUtil.h"
#import <sys/socket.h>
#import <sys/un.h>
#import <sys/stat.h>
#import <sys/time.h>
#import <unistd.h>
#import <pthread.h>
#import <errno.h>
#import <string.h>

static const NSUInteger kMaxRequestLineBytes = 2 * 1024 * 1024;

static BOOL TMSendAll(int fd, const void *buf, size_t len) {
    const uint8_t *bytes = buf;
    while (len > 0) {
        ssize_t n = send(fd, bytes, len, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            return NO;
        }
        bytes += n;
        len -= (size_t)n;
    }
    return YES;
}

static void TMSendResponse(int fd, NSDictionary *resp) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:resp options:0 error:nil];
    if (!data) {
        data = [@"{\"ok\":false,\"error\":\"Response serialisation failed\"}\n" dataUsingEncoding:NSUTF8StringEncoding];
    }
    NSMutableData *out = [data mutableCopy];
    [out appendBytes:"\n" length:1];
    TMSendAll(fd, out.bytes, out.length);
}

static void TMHandleLine(int fd, NSData *lineData) {
    NSError *jsonError = nil;
    id obj = [NSJSONSerialization JSONObjectWithData:lineData options:0 error:&jsonError];
    if (![obj isKindOfClass:NSDictionary.class]) {
        TMSendResponse(fd, @{ @"ok": @NO, @"error": @"Malformed request JSON." });
        return;
    }
    NSDictionary *resp = [[TMStore sharedStore] handleRequest:obj];
    TMSendResponse(fd, resp);
}

static void *TMConnectionThread(void *arg) {
    int fd = (int)(intptr_t)arg;
    @autoreleasepool {
        struct timeval rcv = { .tv_sec = 30, .tv_usec = 0 };
        struct timeval snd = { .tv_sec = 120, .tv_usec = 0 };
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &rcv, sizeof(rcv));
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &snd, sizeof(snd));

        NSMutableData *buffer = [NSMutableData data];
        uint8_t chunk[8192];
        BOOL overflow = NO;
        for (;;) {
            ssize_t n = recv(fd, chunk, sizeof(chunk), 0);
            if (n <= 0) {
                if (n < 0 && errno == EINTR) continue;
                break;
            }
            [buffer appendBytes:chunk length:(NSUInteger)n];
            for (;;) {
                const uint8_t *bytes = buffer.bytes;
                uint8_t *newline = memchr(bytes, '\n', buffer.length);
                if (!newline) break;
                NSUInteger lineLen = (NSUInteger)(newline - bytes);
                NSData *line = [buffer subdataWithRange:NSMakeRange(0, lineLen)];
                [buffer replaceBytesInRange:NSMakeRange(0, lineLen + 1) withBytes:NULL length:0];
                if (lineLen == 0) continue;
                @autoreleasepool {
                    TMHandleLine(fd, line);
                }
            }
            if (buffer.length > kMaxRequestLineBytes) {
                overflow = YES;
                break;
            }
        }
        if (overflow) {
            TMSendResponse(fd, @{ @"ok": @NO, @"error": @"Request is too large." });
        }
        close(fd);
    }
    return NULL;
}

@implementation TMServer

+ (instancetype)sharedServer {
    static TMServer *server = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ server = [[self alloc] init]; });
    return server;
}

- (void)run {
    NSString *socketPath = TMSocketPath;
    NSString *socketDir = socketPath.stringByDeletingLastPathComponent;
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:socketDir withIntermediateDirectories:YES attributes:nil error:nil];
    chmod(socketDir.fileSystemRepresentation, 0755);
    unlink(socketPath.fileSystemRepresentation);

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        NSLog(@"[tendiesd] socket() failed: %s", strerror(errno));
        exit(1);
    }
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    const char *path = socketPath.fileSystemRepresentation;
    if (strlen(path) >= sizeof(addr.sun_path)) {
        NSLog(@"[tendiesd] socket path too long");
        exit(1);
    }
    strlcpy(addr.sun_path, path, sizeof(addr.sun_path));

    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        NSLog(@"[tendiesd] bind() failed: %s", strerror(errno));
        close(fd);
        exit(1);
    }
    // Any local (mobile) client may talk to the daemon.
    chmod(socketPath.fileSystemRepresentation, 0666);

    if (listen(fd, 16) != 0) {
        NSLog(@"[tendiesd] listen() failed: %s", strerror(errno));
        close(fd);
        exit(1);
    }

    NSLog(@"[tendiesd] listening on %@ (v%@)", socketPath, TMDaemonVersion);

    for (;;) {
        int client = accept(fd, NULL, NULL);
        if (client < 0) {
            if (errno == EINTR) continue;
            NSLog(@"[tendiesd] accept() failed: %s", strerror(errno));
            usleep(200 * 1000);
            continue;
        }
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
        pthread_t thread;
        pthread_attr_t attr;
        pthread_attr_init(&attr);
        pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
        int rc = pthread_create(&thread, &attr, TMConnectionThread, (void *)(intptr_t)client);
        pthread_attr_destroy(&attr);
        if (rc != 0) {
            NSLog(@"[tendiesd] pthread_create failed: %d", rc);
            close(client);
        }
    }
}

@end
