#import "TMClient.h"
#import <sys/socket.h>
#import <sys/un.h>
#import <sys/time.h>
#import <unistd.h>
#import <errno.h>
#import <string.h>

NSErrorDomain const TMClientErrorDomain = @"TendiesManagerClientErrorDomain";

static NSString *const kSocketPath = @"/var/jb/var/run/tendiesd.sock";
static const NSUInteger kMaxResponseBytes = 32 * 1024 * 1024;

static NSError *TMClientError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:TMClientErrorDomain
                               code:code
                           userInfo:@{ NSLocalizedDescriptionKey: message }];
}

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

@implementation TMClient

+ (instancetype)sharedClient {
    static TMClient *client = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ client = [[self alloc] init]; });
    return client;
}

- (NSDictionary *)sendRequest:(NSDictionary *)request error:(NSError **)error {
    NSError *jsonError = nil;
    NSData *json = [NSJSONSerialization dataWithJSONObject:request options:0 error:&jsonError];
    if (!json) {
        if (error) *error = jsonError ?: TMClientError(1, @"Could not encode the request.");
        return nil;
    }

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        if (error) *error = TMClientError(2, @"Could not open a socket to tendiesd.");
        return nil;
    }
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    struct timeval sndTimeout = { .tv_sec = 30, .tv_usec = 0 };
    struct timeval rcvTimeout = { .tv_sec = 180, .tv_usec = 0 };
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sndTimeout, sizeof(sndTimeout));
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &rcvTimeout, sizeof(rcvTimeout));

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    const char *path = kSocketPath.UTF8String;
    if (strlen(path) >= sizeof(addr.sun_path)) {
        close(fd);
        if (error) *error = TMClientError(2, @"Invalid daemon socket path.");
        return nil;
    }
    strlcpy(addr.sun_path, path, sizeof(addr.sun_path));

    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        if (error) *error = TMClientError(3, @"Tendies daemon is not reachable. Reinstall the package or respring, then try again.");
        return nil;
    }

    NSMutableData *payload = [json mutableCopy];
    [payload appendBytes:"\n" length:1];
    if (!TMSendAll(fd, payload.bytes, payload.length)) {
        close(fd);
        if (error) *error = TMClientError(4, @"Could not send the request to tendiesd.");
        return nil;
    }

    NSMutableData *response = [NSMutableData data];
    uint8_t chunk[8192];
    BOOL foundNewline = NO;
    while (!foundNewline) {
        ssize_t n = recv(fd, chunk, sizeof(chunk), 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            close(fd);
            if (error) {
                *error = (errno == EAGAIN || errno == EWOULDBLOCK)
                    ? TMClientError(5, @"Timed out waiting for tendiesd to finish.")
                    : TMClientError(4, @"Connection to tendiesd failed.");
            }
            return nil;
        }
        if (n == 0) break;
        [response appendBytes:chunk length:(NSUInteger)n];
        if (response.length > kMaxResponseBytes) {
            close(fd);
            if (error) *error = TMClientError(6, @"tendiesd sent an oversized response.");
            return nil;
        }
        if (memchr(chunk, '\n', (size_t)n) != NULL) foundNewline = YES;
    }
    close(fd);

    if (response.length == 0) {
        if (error) *error = TMClientError(4, @"tendiesd closed the connection without answering.");
        return nil;
    }
    const uint8_t *bytes = response.bytes;
    uint8_t *newline = memchr(bytes, '\n', response.length);
    NSUInteger lineLen = newline ? (NSUInteger)(newline - bytes) : response.length;
    NSData *line = [response subdataWithRange:NSMakeRange(0, lineLen)];
    id obj = [NSJSONSerialization JSONObjectWithData:line options:0 error:nil];
    if (![obj isKindOfClass:NSDictionary.class]) {
        if (error) *error = TMClientError(7, @"tendiesd returned a malformed response.");
        return nil;
    }
    return obj;
}

- (void)sendRequestAsync:(NSDictionary *)request
              completion:(void (^)(NSDictionary *_Nullable, NSError *_Nullable))completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *err = nil;
        NSDictionary *resp = [self sendRequest:request error:&err];
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(resp, err);
        });
    });
}

@end
