#import "TMUtil.h"
#import <sys/sysctl.h>
#import <sys/types.h>
#import <signal.h>
#import <unistd.h>
#import <errno.h>
#import <fcntl.h>
#import <spawn.h>
#import <stdlib.h>
#import <string.h>
#import <sys/wait.h>

NSErrorDomain const TMErrorDomain = @"TendiesManagerDaemonErrorDomain";

NSError *TMError(NSInteger code, NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *msg = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    return [NSError errorWithDomain:TMErrorDomain
                               code:code
                           userInfo:@{ NSLocalizedDescriptionKey: msg }];
}

NSString *TMNewUUID(void) {
    return [[NSUUID UUID].UUIDString uppercaseString];
}

NSString *TMRandomIntegerString(int lo, int hi) {
    int span = hi - lo + 1;
    return [NSString stringWithFormat:@"%d", lo + (int)arc4random_uniform((uint32_t)span)];
}

id TMReadPlist(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return nil;
    NSError *err = nil;
    id obj = [NSPropertyListSerialization propertyListWithData:data
                                                       options:NSPropertyListImmutable
                                                        format:NULL
                                                         error:&err];
    return err ? nil : obj;
}

BOOL TMWriteBinaryPlist(id obj, NSString *path, NSError **error) {
    NSError *err = nil;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:obj
                                                              format:NSPropertyListBinaryFormat_v1_0
                                                             options:0
                                                               error:&err];
    if (!data) {
        if (error) *error = err;
        return NO;
    }
    BOOL ok = [data writeToFile:path options:NSDataWritingAtomic error:&err];
    if (!ok && error) *error = err;
    return ok;
}

int TMKillProcessesNamed(NSString *name) {
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 };
    size_t size = 0;
    if (sysctl(mib, 4, NULL, &size, NULL, 0) != 0 || size == 0) return 0;

    struct kinfo_proc *procs = calloc(1, size);
    if (!procs) return 0;
    if (sysctl(mib, 4, procs, &size, NULL, 0) != 0) {
        free(procs);
        return 0;
    }

    const char *target = name.UTF8String;
    size_t targetLen = strlen(target);
    const size_t commCap = sizeof(procs[0].kp_proc.p_comm);
    int count = (int)(size / sizeof(struct kinfo_proc));
    int killed = 0;
    pid_t self = getpid();
    for (int i = 0; i < count; i++) {
        pid_t pid = procs[i].kp_proc.p_pid;
        if (pid <= 1 || pid == self) continue;
        const char *comm = procs[i].kp_proc.p_comm;
        size_t commLen = strnlen(comm, commCap);
        if (commLen == 0) continue;
        // p_comm is capped at 16 bytes, so longer process names
        // (CollectionsPoster) arrive truncated; accept that prefix.
        BOOL match = NO;
        if (commLen == targetLen) {
            match = memcmp(comm, target, targetLen) == 0;
        } else if (commLen < targetLen && commLen >= commCap - 1) {
            match = memcmp(comm, target, commLen) == 0;
        }
        if (match && kill(pid, SIGKILL) == 0) killed++;
    }
    free(procs);
    return killed;
}

extern char **environ;

static BOOL TMSpawnAndWait(NSString *path, NSArray<NSString *> *args, NSTimeInterval timeout) {
    if (access(path.fileSystemRepresentation, X_OK) != 0) return NO;
    NSUInteger count = args.count;
    char **argv = calloc(count + 2, sizeof(char *));
    if (!argv) return NO;
    argv[0] = strdup(path.UTF8String);
    if (!argv[0]) { free(argv); return NO; }
    for (NSUInteger i = 0; i < count; i++) {
        argv[i + 1] = strdup(args[i].UTF8String);
        if (!argv[i + 1]) {
            for (NSUInteger j = 0; j <= i; j++) free(argv[j]);
            free(argv);
            return NO;
        }
    }

    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    pid_t pid = 0;
    int rc = posix_spawn(&pid, path.fileSystemRepresentation, &actions, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&actions);
    for (NSUInteger i = 0; i <= count; i++) free(argv[i]);
    free(argv);
    if (rc != 0) return NO;

    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    int status = 0;
    for (;;) {
        pid_t waited = waitpid(pid, &status, WNOHANG);
        if (waited == pid) {
            return WIFEXITED(status) && WEXITSTATUS(status) == 0;
        }
        if (waited < 0) {
            if (errno == EINTR) continue;
            return NO;
        }
        if ([deadline timeIntervalSinceNow] <= 0) {
            kill(pid, SIGKILL);
            waitpid(pid, &status, 0);
            return NO;
        }
        usleep(15000);
    }
}

int TMRespringSpringBoard(NSString **methodOut) {
    int killed = TMKillProcessesNamed(@"SpringBoard");
    if (killed > 0) {
        if (methodOut) *methodOut = @"signal";
        return killed;
    }
    // launchctl kickstart can block until SpringBoard finishes relaunching;
    // the direct signal above returns at once and launchd does the restart.
    NSArray<NSString *> *launchctlPaths = @[
        @"/var/jb/bin/launchctl",
        @"/var/jb/usr/bin/launchctl",
        @"/bin/launchctl",
        @"/usr/bin/launchctl"
    ];
    NSArray<NSArray<NSString *> *> *commands = @[
        @[ @"kickstart", @"-k", @"system/com.apple.SpringBoard" ],
        @[ @"kickstart", @"-k", @"user/501/com.apple.SpringBoard" ]
    ];
    for (NSString *path in launchctlPaths) {
        for (NSArray<NSString *> *arguments in commands) {
            if (TMSpawnAndWait(path, arguments, 1.5)) {
                if (methodOut) *methodOut = @"launchctl";
                return 1;
            }
        }
    }
    if (methodOut) *methodOut = @"none";
    return 0;
}

unsigned long long TMDirectorySize(NSString *path) {
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:path isDirectory:&isDir]) return 0;
    if (!isDir) {
        NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
        return [attrs[NSFileSize] unsignedLongLongValue];
    }
    unsigned long long total = 0;
    NSDirectoryEnumerator *en = [fm enumeratorAtPath:path];
    for (NSString *rel in en) {
        NSDictionary *attrs = [fm attributesOfItemAtPath:[path stringByAppendingPathComponent:rel] error:nil];
        if ([attrs[NSFileType] isEqualToString:NSFileTypeRegular]) {
            total += [attrs[NSFileSize] unsignedLongLongValue];
        }
    }
    return total;
}
