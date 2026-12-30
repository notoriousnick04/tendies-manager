#import <Foundation/Foundation.h>
#import <signal.h>
#import "TMServer.h"

int main(int argc, char *argv[]) {
    @autoreleasepool {
        signal(SIGPIPE, SIG_IGN);
        signal(SIGHUP, SIG_IGN);
        NSLog(@"[tendiesd] starting (root=%d)", getuid());
        [[TMServer sharedServer] run];
    }
    return 0;
}
