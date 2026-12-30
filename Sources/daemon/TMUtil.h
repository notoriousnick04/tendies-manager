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

/// Restarts SpringBoard: SIGKILLs it so launchd relaunches it immediately,
/// falling back to launchctl kickstart only if no SpringBoard process is found.
/// Returns non-zero on success; methodOut receives "signal" or "launchctl".
int TMRespringSpringBoard(NSString * _Nullable * _Nullable methodOut);

/// Recursively sums regular file sizes. Missing paths return 0.
unsigned long long TMDirectorySize(NSString *path);

NS_ASSUME_NONNULL_END
