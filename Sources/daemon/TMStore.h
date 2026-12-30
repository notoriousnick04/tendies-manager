#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString *const TMDaemonVersion;
FOUNDATION_EXPORT NSString *const TMSocketPath;

/// Handles every daemon operation. All filesystem work against PosterBoard
/// happens here; the server layer only moves JSON over the Unix socket.
@interface TMStore : NSObject

+ (instancetype)sharedStore;

/// Thread-safe. Always returns a JSON-serialisable dictionary with an "ok" key.
- (NSDictionary *)handleRequest:(NSDictionary *)request;

@end

NS_ASSUME_NONNULL_END
