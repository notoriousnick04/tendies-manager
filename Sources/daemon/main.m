#import <Foundation/Foundation.h>
#import <errno.h>
#import <signal.h>
#import <stdint.h>
#import "TMServer.h"

// launchd gives unclassified LaunchDaemons a 6 MB fatal per-process jetsam
// limit. Parsing a large wallpaper CAML document can exceed that, so raise our
// own task limit to something a full install fits in before serving requests.
#define TM_DAEMON_MEMORY_LIMIT_MB 128

extern int memorystatus_control(uint32_t command, int32_t pid, uint32_t flags, void *buffer, size_t buffersize);

static void TMEnsureDaemonMemoryLimit(void) {
    int result = memorystatus_control(6, getpid(), TM_DAEMON_MEMORY_LIMIT_MB, NULL, 0);
    if (result != 0) {
        NSLog(@"[tendiesd] memory limit boost failed errno=%d", errno);
    }
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        signal(SIGPIPE, SIG_IGN);
        signal(SIGHUP, SIG_IGN);
        TMEnsureDaemonMemoryLimit();
        NSLog(@"[tendiesd] starting (root=%d)", getuid());
        [[TMServer sharedServer] run];
    }
    return 0;
}
