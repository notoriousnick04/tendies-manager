#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSErrorDomain const TMClientErrorDomain;

@interface TMClient : NSObject

+ (instancetype)sharedClient;

/// Synchronous request to tendiesd. Do not call on the main thread.
- (nullable NSDictionary *)sendRequest:(NSDictionary *)request error:(NSError **)error;

/// Runs the request on a background queue and delivers the result on the main queue.
- (void)sendRequestAsync:(NSDictionary *)request
              completion:(void (^)(NSDictionary *_Nullable response, NSError *_Nullable error))completion;

@end

NS_ASSUME_NONNULL_END
