#import "TMDiagnosticsReporter.h"
#import "TMClient.h"
#import <UIKit/UIKit.h>
#import <sys/utsname.h>

NSNotificationName const TMDiagnosticsReporterDidUpdateNotification = @"TMDiagnosticsReporterDidUpdateNotification";

static NSString *const kReportDateKey = @"TMReportLastDate";
static NSString *const kReportReasonKey = @"TMReportLastReason";
static NSString *const kReportStatusKey = @"TMReportLastStatus";
static NSString *const kReportErrorKey = @"TMReportLastError";

static NSError *TMLogError(NSString *message) {
    return [NSError errorWithDomain:@"TendiesManagerLogErrorDomain"
                               code:1
                           userInfo:@{ NSLocalizedDescriptionKey: message }];
}

static NSString *TMDeviceModelIdentifier(void) {
    struct utsname info;
    if (uname(&info) == 0) {
        NSString *machine = [NSString stringWithUTF8String:info.machine];
        if (machine.length) return machine;
    }
    return @"?";
}

static NSString *TMLogicalScreenClass(void) {
    UIScreen *screen = UIScreen.mainScreen;
    CGRect bounds = screen.bounds;
    CGFloat width = MIN(bounds.size.width, bounds.size.height);
    CGFloat height = MAX(bounds.size.width, bounds.size.height);
    CGFloat scale = screen.scale;
    if (width <= 0 || height <= 0 || scale <= 0) return nil;
    NSString *suffix = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad ? @"ipad" : @"iphone";
    return [NSString stringWithFormat:@"%.0fw-%.0fh@%.0fx~%@", width, height, scale, suffix];
}

@interface TMDiagnosticsReporter ()
@property (nonatomic, copy, nullable) NSString *lastLogText;
@end

@implementation TMDiagnosticsReporter

+ (TMDiagnosticsReporter *)sharedReporter {
    static TMDiagnosticsReporter *reporter = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ reporter = [[self alloc] init]; });
    return reporter;
}

- (nullable NSDate *)lastReportDate {
    return [[NSUserDefaults standardUserDefaults] objectForKey:kReportDateKey];
}

- (nullable NSString *)lastReportReason {
    return [[NSUserDefaults standardUserDefaults] stringForKey:kReportReasonKey];
}

- (nullable NSString *)lastReportStatus {
    return [[NSUserDefaults standardUserDefaults] stringForKey:kReportStatusKey];
}

- (nullable NSString *)lastReportError {
    return [[NSUserDefaults standardUserDefaults] stringForKey:kReportErrorKey];
}

- (void)persistStateForReason:(NSString *)reason
                       status:(NSString *)status
                        error:(nullable NSString *)error
                      logText:(nullable NSString *)logText {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults setObject:[NSDate date] forKey:kReportDateKey];
    [defaults setObject:reason.length ? reason : @"manual" forKey:kReportReasonKey];
    [defaults setObject:status forKey:kReportStatusKey];
    if (error.length) [defaults setObject:error forKey:kReportErrorKey];
    else [defaults removeObjectForKey:kReportErrorKey];
    [defaults synchronize];
    self.lastLogText = logText;
    if (logText.length) {
        NSString *dir = [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject
                         stringByAppendingPathComponent:@"TendiesManager"];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        [logText writeToFile:[dir stringByAppendingPathComponent:@"last-log-bundle.txt"]
                  atomically:YES
                    encoding:NSUTF8StringEncoding
                       error:nil];
    }
    [[NSNotificationCenter defaultCenter] postNotificationName:TMDiagnosticsReporterDidUpdateNotification
                                                        object:self];
}

- (NSString *)storedLogText {
    if (self.lastLogText.length) return self.lastLogText;
    NSString *path = [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject
                      stringByAppendingPathComponent:@"TendiesManager/last-log-bundle.txt"];
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    self.lastLogText = text;
    return text;
}

- (void)collectLogsWithReason:(NSString *)reason
                   completion:(void (^)(NSString *_Nullable logText, NSError *_Nullable error))completion {
    NSString *cleanReason = reason.length ? reason : @"manual";
    NSBundle *bundle = NSBundle.mainBundle;
    NSString *version = [bundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"?";
    NSString *build = [bundle objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"?";
    UIDevice *device = UIDevice.currentDevice;
    CGRect bounds = UIScreen.mainScreen.bounds;
    NSString *screen = [NSString stringWithFormat:@"%.0fx%.0f@%.1fx",
                        bounds.size.width, bounds.size.height, UIScreen.mainScreen.scale];
    NSString *model = TMDeviceModelIdentifier();
    NSString *screenClass = TMLogicalScreenClass() ?: @"?";
    NSDictionary *request = @{
        @"op": @"collectlogs",
        @"reason": cleanReason,
        @"appVersion": version,
        @"appBuild": build,
        @"appiOS": device.systemVersion ?: @"?",
        @"appDevice": model,
        @"appScreen": screen,
        @"deviceModel": model,
        @"screenClass": screenClass
    };

    __weak typeof(self) weakSelf = self;
    [[TMClient sharedClient] sendRequestAsync:request completion:^(NSDictionary *resp, NSError *err) {
        TMDiagnosticsReporter *self_ = weakSelf;
        if (!self_) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (err || ![resp[@"ok"] boolValue]) {
                NSString *message = err ? err.localizedDescription
                    : ([resp[@"error"] isKindOfClass:NSString.class] ? resp[@"error"] : @"Unknown error.");
                [self_ persistStateForReason:cleanReason status:@"failed" error:message logText:nil];
                completion(nil, err ?: TMLogError(message));
                return;
            }
            NSString *text = [resp[@"text"] isKindOfClass:NSString.class] ? resp[@"text"] : nil;
            if (text.length == 0) {
                NSString *message = @"The daemon returned an empty log bundle.";
                [self_ persistStateForReason:cleanReason status:@"failed" error:message logText:nil];
                completion(nil, TMLogError(message));
                return;
            }
            [self_ persistStateForReason:cleanReason status:@"collected" error:nil logText:text];
            completion(text, nil);
        });
    }];
}

- (NSString *)statusSummary {
    NSString *status = self.lastReportStatus;
    if (status.length == 0) return @"Local log bundle: never collected";
    NSString *reason = self.lastReportReason ?: @"?";
    NSDate *date = self.lastReportDate;
    NSString *dateText = date ? [NSDateFormatter localizedStringFromDate:date
                                                              dateStyle:NSDateFormatterMediumStyle
                                                              timeStyle:NSDateFormatterMediumStyle] : @"?";
    NSMutableString *out = [NSMutableString stringWithFormat:@"Local log bundle: %@\nReason: %@\nTime: %@",
                            status, reason, dateText];
    if (self.lastReportError.length) [out appendFormat:@"\nError: %@", self.lastReportError];
    return out;
}

@end
