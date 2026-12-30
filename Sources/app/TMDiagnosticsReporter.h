#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSNotificationName const TMDiagnosticsReporterDidUpdateNotification;

/// Local-only log bundle collector. Nothing is uploaded automatically; every
/// bundle stays on the device until the user copies or shares it.
@interface TMDiagnosticsReporter : NSObject

@property (class, nonatomic, readonly) TMDiagnosticsReporter *sharedReporter;

@property (nonatomic, readonly, nullable) NSDate *lastReportDate;
@property (nonatomic, readonly, nullable) NSString *lastReportReason;
@property (nonatomic, readonly, nullable) NSString *lastReportStatus;
@property (nonatomic, readonly, nullable) NSString *lastReportError;
@property (nonatomic, readonly, nullable) NSString *lastLogText;

/// Asks the daemon for a full diagnostic bundle and stores it locally.
/// Completion runs on the main queue.
- (void)collectLogsWithReason:(NSString *)reason
                   completion:(void (^)(NSString *_Nullable logText,
                                        NSError *_Nullable error))completion;

- (nullable NSString *)storedLogText;
- (NSString *)statusSummary;

@end

NS_ASSUME_NONNULL_END
