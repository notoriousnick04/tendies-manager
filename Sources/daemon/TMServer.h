#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface TMServer : NSObject

+ (instancetype)sharedServer;

/// Binds the Unix socket and serves requests forever. Never returns.
- (void)run;

@end

NS_ASSUME_NONNULL_END
