#import "TMDiagnosticsReporter.h"
#import "TMClient.h"
#import <UIKit/UIKit.h>
#import <sys/utsname.h>

NSNotificationName const TMDiagnosticsReporterDidUpdateNotification = @"TMDiagnosticsReporterDidUpdateNotification";

static NSString *const kTMPasteEndpoint = @"https://paste.rs/";
static NSString *const kTMDpasteEndpoint = @"https://dpaste.com/api/v2/";
static NSString *const kTMUserAgent = @"TendiesManager/1.4.13";

static NSString *const kReportURLKey = @"TMReportLastURL";
static NSString *const kReportIssueURLKey = @"TMReportLastIssueURL";
static NSString *const kReportDateKey = @"TMReportLastDate";
static NSString *const kReportReasonKey = @"TMReportLastReason";
static NSString *const kReportStatusKey = @"TMReportLastStatus";
static NSString *const kReportErrorKey = @"TMReportLastError";
static NSString *const kLaunchAttemptDateKey = @"TMReportLaunchAttemptDate";
static NSString *const kLaunchAttemptBuildKey = @"TMReportLaunchAttemptBuild";

static NSString *TMPercentEncode(NSString *string) {
    static NSCharacterSet *allowed = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        allowed = [NSCharacterSet characterSetWithCharactersInString:
                   @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"];
    });
    return [string stringByAddingPercentEncodingWithAllowedCharacters:allowed] ?: @"";
}

static NSError *TMReportError(NSString *message) {
    return [NSError errorWithDomain:@"TendiesManagerReportErrorDomain"
                               code:1
                           userInfo:@{ NSLocalizedDescriptionKey: message }];
}

static NSString *TMValidatedPasteURL(NSString *body, NSString *expectedHost) {
    NSString *trimmed = [body stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmed.length == 0 || trimmed.length > 4096) return nil;
    NSURLComponents *components = [NSURLComponents componentsWithString:trimmed];
    if (![components.scheme isEqualToString:@"https"]) return nil;
    if (![components.host isEqualToString:expectedHost]) return nil;
    if (components.path.length <= 1) return nil;
    return trimmed;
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
@property (nonatomic, assign) BOOL autoBusy;
@property (nonatomic, copy, nullable) NSString *pendingReason;
@end

@implementation TMDiagnosticsReporter

+ (TMDiagnosticsReporter *)sharedReporter {
    static TMDiagnosticsReporter *reporter = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ reporter = [[self alloc] init]; });
    return reporter;
}

- (nullable NSString *)lastReportURL {
    return [[NSUserDefaults standardUserDefaults] stringForKey:kReportURLKey];
}

- (nullable NSString *)lastIssueURL {
    return [[NSUserDefaults standardUserDefaults] stringForKey:kReportIssueURLKey];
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

- (void)persistStateWithURL:(nullable NSString *)url
                  issueURL:(nullable NSString *)issueURL
                    reason:(NSString *)reason
                    status:(NSString *)status
                     error:(nullable NSString *)error {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if (url.length) [defaults setObject:url forKey:kReportURLKey];
    else [defaults removeObjectForKey:kReportURLKey];
    if (issueURL.length) [defaults setObject:issueURL forKey:kReportIssueURLKey];
    else [defaults removeObjectForKey:kReportIssueURLKey];
    [defaults setObject:[NSDate date] forKey:kReportDateKey];
    [defaults setObject:reason.length ? reason : @"manual" forKey:kReportReasonKey];
    [defaults setObject:status forKey:kReportStatusKey];
    if (error.length) [defaults setObject:error forKey:kReportErrorKey];
    else [defaults removeObjectForKey:kReportErrorKey];
    [defaults synchronize];
    [[NSNotificationCenter defaultCenter] postNotificationName:TMDiagnosticsReporterDidUpdateNotification
                                                        object:self];
}

- (void)reportAutomaticallyWithReason:(NSString *)reason {
    NSString *cleanReason = reason.length ? reason : @"auto";
    if ([NSThread isMainThread]) {
        [self startAutomaticReportForReason:cleanReason];
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self startAutomaticReportForReason:cleanReason];
        });
    }
}

- (void)startAutomaticReportForReason:(NSString *)reason {
    if ([reason isEqualToString:@"launch"]) {
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        NSString *build = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"?";
        NSString *lastBuild = [defaults stringForKey:kLaunchAttemptBuildKey];
        NSDate *lastAttempt = [defaults objectForKey:kLaunchAttemptDateKey];
        if ([lastBuild isEqualToString:build] && [lastAttempt isKindOfClass:NSDate.class] &&
            -[lastAttempt timeIntervalSinceNow] < 15 * 60) {
            return;
        }
        [defaults setObject:build forKey:kLaunchAttemptBuildKey];
        [defaults setObject:[NSDate date] forKey:kLaunchAttemptDateKey];
        [defaults synchronize];
    }
    if (self.autoBusy) {
        // A recent failure/report is more useful than the launch snapshot.
        if (![reason isEqualToString:@"launch"] || self.pendingReason.length == 0) {
            self.pendingReason = reason;
        }
        return;
    }
    self.autoBusy = YES;
    __weak typeof(self) weakSelf = self;
    [self collectAndUploadWithReason:reason completion:^(NSString *logText, NSString *urlString, NSError *error) {
        TMDiagnosticsReporter *self_ = weakSelf;
        if (!self_) return;
        self_.autoBusy = NO;
        NSString *pending = self_.pendingReason;
        self_.pendingReason = nil;
        if (pending.length) [self_ startAutomaticReportForReason:pending];
    }];
}

- (void)postLogBody:(NSData *)body
        contentType:(NSString *)contentType
              toURL:(NSURL *)url
       expectedHost:(NSString *)expectedHost
         completion:(void (^)(NSString *urlString, NSError *error))completion {
    NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    config.timeoutIntervalForRequest = 30;
    config.timeoutIntervalForResource = 60;
    config.HTTPAdditionalHeaders = @{ @"User-Agent": kTMUserAgent };
    NSURLSession *session = [NSURLSession sessionWithConfiguration:config];

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url
                                                           cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                       timeoutInterval:30];
    request.HTTPMethod = @"POST";
    request.HTTPBody = body;
    [request setValue:contentType forHTTPHeaderField:@"Content-Type"];

    NSURLSessionDataTask *task = [session dataTaskWithRequest:request
                                           completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        [session finishTasksAndInvalidate];
        if (error) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, error); });
            return;
        }
        NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class]
            ? [(NSHTTPURLResponse *)response statusCode] : 0;
        NSString *text = data.length ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
        if (status < 200 || status >= 300) {
            NSString *message = [NSString stringWithFormat:@"Upload server returned HTTP %ld.", (long)status];
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, TMReportError(message)); });
            return;
        }
        NSString *validated = TMValidatedPasteURL(text, expectedHost);
        if (!validated) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(nil, TMReportError(@"Upload server returned an unexpected response."));
            });
            return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{ completion(validated, nil); });
    }];
    [task resume];
}

- (void)uploadLogText:(NSString *)text completion:(void (^)(NSString *urlString, NSError *error))completion {
    NSData *pasteBody = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (!pasteBody) {
        completion(nil, TMReportError(@"Could not encode the log bundle."));
        return;
    }
    [self postLogBody:pasteBody
          contentType:@"text/plain; charset=utf-8"
                toURL:[NSURL URLWithString:kTMPasteEndpoint]
         expectedHost:@"paste.rs"
           completion:^(NSString *urlString, NSError *error) {
        if (urlString.length) {
            completion(urlString, nil);
            return;
        }
        NSString *encoded = [@"syntax=text&expiry_days=14&content=" stringByAppendingString:TMPercentEncode(text)];
        NSData *dpasteBody = [encoded dataUsingEncoding:NSUTF8StringEncoding];
        [self postLogBody:dpasteBody
              contentType:@"application/x-www-form-urlencoded; charset=utf-8"
                    toURL:[NSURL URLWithString:kTMDpasteEndpoint]
             expectedHost:@"dpaste.com"
               completion:completion];
    }];
}

- (void)collectAndUploadWithReason:(NSString *)reason
                        completion:(void (^)(NSString *logText, NSString *urlString, NSError *error))completion {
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
        if (err || ![resp[@"ok"] boolValue]) {
            NSString *message = err ? err.localizedDescription
                : ([resp[@"error"] isKindOfClass:NSString.class] ? resp[@"error"] : @"Unknown error.");
            NSError *reportError = err ?: TMReportError(message);
            [self_ persistStateWithURL:nil issueURL:nil reason:cleanReason status:@"failed" error:message];
            completion(nil, nil, reportError);
            return;
        }
        NSString *text = [resp[@"text"] isKindOfClass:NSString.class] ? resp[@"text"] : nil;
        if (text.length == 0) {
            NSString *message = @"The daemon returned an empty log bundle.";
            [self_ persistStateWithURL:nil issueURL:nil reason:cleanReason status:@"failed" error:message];
            completion(nil, nil, TMReportError(message));
            return;
        }
        [self_ uploadLogText:text completion:^(NSString *urlString, NSError *uploadError) {
            if (urlString.length == 0) {
                NSString *message = uploadError.localizedDescription ?: @"The log upload failed.";
                [self_ persistStateWithURL:nil issueURL:nil reason:cleanReason status:@"failed" error:message];
                completion(text, nil, uploadError ?: TMReportError(message));
                return;
            }
            NSURL *issueURL = [self_ githubIssueURLForLogURL:urlString reason:cleanReason];
            [self_ persistStateWithURL:urlString
                              issueURL:issueURL.absoluteString
                                reason:cleanReason
                                status:@"uploaded"
                                 error:nil];
            completion(text, urlString, nil);
        }];
    }];
}

- (NSURL *)githubIssueURLForLogURL:(NSString *)logURL reason:(NSString *)reason {
    NSBundle *bundle = NSBundle.mainBundle;
    NSString *version = [bundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"?";
    NSString *build = [bundle objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"?";
    NSString *ios = UIDevice.currentDevice.systemVersion ?: @"?";
    NSString *device = TMDeviceModelIdentifier();
    NSString *cleanReason = reason.length ? reason : @"manual";
    NSString *title = [NSString stringWithFormat:@"Auto log %@ (%@) — %@ iOS %@ — %@",
                       version, build, device, ios, cleanReason];
    NSString *body = [NSString stringWithFormat:
        @"Log bundle: %@\n\nApp: %@ (%@)\niOS: %@\nDevice: %@\nReport reason: %@\n\nWhat I did:\n- \n\nWhat happened:\n- \n",
        logURL, version, build, ios, device, cleanReason];
    NSString *issue = [NSString stringWithFormat:
        @"https://github.com/notoriousnick04/tendies-manager/issues/new?title=%@&body=%@",
        TMPercentEncode(title), TMPercentEncode(body)];
    return [NSURL URLWithString:issue];
}

- (NSString *)statusSummary {
    NSString *status = self.lastReportStatus;
    if (status.length == 0) return @"Auto report: never sent";
    NSString *reason = self.lastReportReason ?: @"?";
    NSDate *date = self.lastReportDate;
    NSString *dateText = date ? [NSDateFormatter localizedStringFromDate:date
                                                              dateStyle:NSDateFormatterMediumStyle
                                                              timeStyle:NSDateFormatterMediumStyle] : @"?";
    NSMutableString *out = [NSMutableString stringWithFormat:@"Auto report: %@\nReason: %@\nTime: %@",
                            status, reason, dateText];
    if (self.lastReportURL.length) [out appendFormat:@"\nURL: %@", self.lastReportURL];
    if (self.lastReportError.length) [out appendFormat:@"\nError: %@", self.lastReportError];
    if (self.lastIssueURL.length) [out appendString:@"\nPrefilled GitHub issue is available."];
    return out;
}

@end
