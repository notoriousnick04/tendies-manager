#import "TMCollectionsRefresh.h"
#import <dlfcn.h>
#import <string.h>

BOOL TMTriggerCollectionsRefresh(void) {
    Class settings = NSClassFromString(@"IPSettingsUtilities");
    if (!settings) {
        void *handle = dlopen("/System/Library/PrivateFrameworks/PosterBoard.framework/PosterBoard", RTLD_LAZY);
        if (handle) settings = NSClassFromString(@"IPSettingsUtilities");
    }
    if (!settings) return NO;
    SEL selector = NSSelectorFromString(@"setLanguage:");
    if (![settings respondsToSelector:selector]) return NO;
    NSArray<NSString *> *languages = [[NSUserDefaults standardUserDefaults] stringArrayForKey:@"AppleLanguages"];
    NSString *language = languages.firstObject.length ? languages.firstObject : @"en";
    NSMethodSignature *signature = [settings methodSignatureForSelector:selector];
    IMP implementation = [settings methodForSelector:selector];
    if (!signature || !implementation) return NO;
    if (signature.methodReturnType && strcmp(signature.methodReturnType, "v") == 0) {
        ((void (*)(id, SEL, id))implementation)((id)settings, selector, language);
        return YES;
    }
    id result = ((id (*)(id, SEL, id))implementation)((id)settings, selector, language);
    return result != nil;
}
