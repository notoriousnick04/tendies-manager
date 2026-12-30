#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSErrorDomain const TMErrorDomain;

NSError *TMError(NSInteger code, NSString *format, ...) NS_FORMAT_FUNCTION(2, 3);

NSString *TMNewUUID(void);
NSString *TMRandomIntegerString(int lo, int hi);

id _Nullable TMReadPlist(NSString *path);
BOOL TMWriteBinaryPlist(id obj, NSString *path, NSError * _Nullable * _Nullable error);

/// Signals every process whose short name matches. Returns the number signalled.
int TMKillProcessesNamed(NSString *name);

/// Restarts SpringBoard: tries launchctl kickstart first, then SIGKILL fallback.
/// Returns non-zero on success; methodOut receives "launchctl" or "signal".
int TMRespringSpringBoard(NSString * _Nullable * _Nullable methodOut);

/// Recursively sums regular file sizes. Missing paths return 0.
unsigned long long TMDirectorySize(NSString *path);

NS_ASSUME_NONNULL_END
