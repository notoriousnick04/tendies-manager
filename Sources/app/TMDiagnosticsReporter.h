#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSNotificationName const TMDiagnosticsReporterDidUpdateNotification;

@interface TMDiagnosticsReporter : NSObject

@property (class, nonatomic, readonly) TMDiagnosticsReporter *sharedReporter;

@property (nonatomic, readonly, nullable) NSString *lastReportURL;
@property (nonatomic, readonly, nullable) NSString *lastIssueURL;
@property (nonatomic, readonly, nullable) NSDate *lastReportDate;
@property (nonatomic, readonly, nullable) NSString *lastReportReason;
@property (nonatomic, readonly, nullable) NSString *lastReportStatus;
@property (nonatomic, readonly, nullable) NSString *lastReportError;

/// Collects and uploads a diagnostic bundle automatically. Launch reports are
/// throttled per build; install/failure reports are queued behind any active
/// upload.
- (void)reportAutomaticallyWithReason:(NSString *)reason;

/// Collects and uploads a bundle now, updating the persisted last-report
/// state. Completion runs on the main queue.
- (void)collectAndUploadWithReason:(NSString *)reason
                        completion:(void (^)(NSString *_Nullable logText,
                                             NSString *_Nullable urlString,
                                             NSError *_Nullable error))completion;

- (NSURL *)githubIssueURLForLogURL:(NSString *)logURL reason:(NSString *)reason;
- (NSString *)statusSummary;

@end

NS_ASSUME_NONNULL_END
