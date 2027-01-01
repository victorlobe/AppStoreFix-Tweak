#import "ASFXLog.h"
#import "ASFXStoreCompatibility.h"
#import <fcntl.h>
#import <mach-o/dyld.h>
#import <pthread.h>
#import <sys/stat.h>
#import <sys/sysctl.h>
#import <sys/time.h>
#import <time.h>
#import <unistd.h>


static NSString *const ASFXLogDirectory = @"/var/mobile/Library/AppStoreFix";
static const off_t ASFXLogMaxSize = 2 * 1024 * 1024;

static volatile BOOL ASFXLogEnabled = NO;
static pthread_mutex_t ASFXLogLock = PTHREAD_MUTEX_INITIALIZER;


#pragma mark - Privacy

static NSString *ASFXReplace(NSString *text, NSString *pattern, NSString *replacement) {
    Class regexClass = NSClassFromString(@"NSRegularExpression");
    id regex = [regexClass regularExpressionWithPattern:pattern options:NSRegularExpressionCaseInsensitive error:NULL];
    if (regex == nil) return nil;
    return [regex stringByReplacingMatchesInString:text options:0 range:NSMakeRange(0, [text length]) withTemplate:replacement];
}

static NSString *ASFXHidePrivateData(NSString *text) {
    text = ASFXReplace(text,
        @"([?&;](?!(?:id|ids|mt|media|entity|cc|l|genreId|popId|submit|clientApplication|salableAdamId|appExtVrsId|productType|version)=)[^=&?;\\s\"]+=)[^&;\\s\"<>]*",
        @"$1***");
    return ASFXReplace(text, @"[A-Z0-9._%+-]+(?:@|%40)[A-Z0-9-]+(?:\\.[A-Z0-9-]+)+", @"<email>");
}


NSString *ASFXErrorSummary(NSError *error) {
    if (![error isKindOfClass:[NSError class]]) return @"unknown";
    return [NSString stringWithFormat:@"%@ %ld (%@)", [error domain], (long)[error code], [error localizedDescription]];
}

NSString *ASFXStoreErrorSummary(NSData *body) {
    if (![body isKindOfClass:[NSData class]] || [body length] == 0) return @"empty";

    id plist = [NSPropertyListSerialization propertyListWithData:body options:NSPropertyListImmutable format:NULL error:NULL];
    if (![plist isKindOfClass:[NSDictionary class]]) return [NSString stringWithFormat:@"no plist, %lu bytes", (unsigned long)[body length]];

    NSMutableArray *fields = [NSMutableArray array];
    for (NSString *key in [NSArray arrayWithObjects:@"failureType", @"customerMessage", nil]) {
        id value = [plist objectForKey:key];
        if (value != nil) [fields addObject:[NSString stringWithFormat:@"%@=%@", key, value]];
    }
    NSDictionary *dialog = [plist objectForKey:@"dialog"];
    if ([dialog isKindOfClass:[NSDictionary class]]) {
        [fields addObject:[NSString stringWithFormat:@"dialog=%@ | %@", [dialog objectForKey:@"message"], [dialog objectForKey:@"explanation"]]];
    }
    return [fields count] != 0 ? [fields componentsJoinedByString:@" "] : nil;
}


#pragma mark - File

static int ASFXOpenLog(NSString *directory, NSString *name) {
    mkdir([directory fileSystemRepresentation], 0755);

    NSString *path = [directory stringByAppendingPathComponent:name];
    int file = open([path fileSystemRepresentation], O_WRONLY | O_CREAT | O_APPEND, 0644);
    struct stat info;
    if (file < 0 || fstat(file, &info) != 0 || info.st_size < ASFXLogMaxSize) return file;

    close(file);
    NSString *old = [[path stringByDeletingPathExtension] stringByAppendingPathExtension:@"old.log"];
    rename([path fileSystemRepresentation], [old fileSystemRepresentation]);
    return open([path fileSystemRepresentation], O_WRONLY | O_CREAT | O_APPEND, 0644);
}

static void ASFXAppendToLog(NSString *message) {
    message = ASFXHidePrivateData(message);
    if (message == nil) return;

    struct timeval now;
    struct tm local;
    char date[32];
    gettimeofday(&now, NULL);
    localtime_r(&now.tv_sec, &local);
    strftime(date, sizeof(date), "%Y-%m-%d %H:%M:%S", &local);

    NSString *process = [[NSProcessInfo processInfo] processName];
    NSString *line = [NSString stringWithFormat:@"%s.%03d %@[%d] %@\n", date, (int)(now.tv_usec / 1000), process, getpid(), message];
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];

    static BOOL useContainer = NO;
    static BOOL reported = NO;
    pthread_mutex_lock(&ASFXLogLock);
    int file = useContainer ? -1 : ASFXOpenLog(ASFXLogDirectory, @"AppStoreFix.log");
    if (file < 0) {
        NSString *container = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/AppStoreFix"];
        file = ASFXOpenLog(container, [NSString stringWithFormat:@"AppStoreFix-%@.log", process]);
        useContainer = file >= 0;
    }
    if (file >= 0) {
        write(file, [data bytes], [data length]);
        close(file);
    } else if (!reported) {
        reported = YES;
        NSLog(@"[AppStoreFix] debug log could not be opened: errno=%d", errno);
    }
    pthread_mutex_unlock(&ASFXLogLock);
}

BOOL ASFXDebugLogEnabled(void) {
    return ASFXLogEnabled;
}

void ASFXWriteDebugLog(NSString *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);
    ASFXAppendToLog(message);
}

void ASFXLog(NSString *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);

    NSLog(@"[AppStoreFix] %@", message);
    if (ASFXLogEnabled) ASFXAppendToLog(message);
}


#pragma mark - Requests

@interface ASFXRequestLogger : NSURLProtocol
@end

@implementation ASFXRequestLogger

+ (BOOL)canInitWithRequest:(NSURLRequest *)request {
    if (!ASFXLogEnabled) return NO;

    NSURL *url = [request URL];
    NSString *type = [[[url path] pathExtension] lowercaseString];
    if ([[NSArray arrayWithObjects:@"png", @"jpg", @"jpeg", @"gif", nil] containsObject:type]) return NO;

    static NSString *lastRequest = nil;
    static CFAbsoluteTime lastTime = 0;
    NSString *line = [NSString stringWithFormat:@"%@ %@", [request HTTPMethod], [url absoluteString]];
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    @synchronized([ASFXRequestLogger class]) {
        if (now - lastTime < 1.0 && [line isEqualToString:lastRequest]) return NO;
        lastRequest = line;
        lastTime = now;
    }

    ASFXWriteDebugLog(@"request %@ storefront=%@ agent=%@", line,
                      [request valueForHTTPHeaderField:@"X-Apple-Store-Front"], [request valueForHTTPHeaderField:@"User-Agent"]);
    return NO;
}

@end


#pragma mark - Setup

static void ASFXLogLoadedTweaks(void) {
    NSMutableArray *names = [NSMutableArray array];
    for (uint32_t index = 0; index < _dyld_image_count(); index++) {
        const char *path = _dyld_get_image_name(index);
        if (path != NULL && strstr(path, "MobileSubstrate/DynamicLibraries/") != NULL) {
            [names addObject:[[NSString stringWithUTF8String:path] lastPathComponent]];
        }
    }
    ASFXDebugLog(@"loaded tweaks: %@", [names componentsJoinedByString:@", "]);
}

static void ASFXLogDevice(void) {
    char model[64] = {0};
    size_t length = sizeof(model) - 1;
    sysctlbyname("hw.machine", model, &length, NULL, 0);
    NSDictionary *system = [NSDictionary dictionaryWithContentsOfFile:@"/System/Library/CoreServices/SystemVersion.plist"];

    ASFXDebugLog(@"---- AppStoreFix %s, %s, iOS %@ (%@), time zone %@ ----", ASFX_VERSION, model,
                 [system objectForKey:@"ProductVersion"], [system objectForKey:@"ProductBuildVersion"],
                 [[NSTimeZone localTimeZone] name]);
    ASFXDebugLog(@"settings: HideGeniusTab=%d", ASFXPreferenceEnabled(@"HideGeniusTab"));

    NSString *hosts = [NSString stringWithContentsOfFile:@"/etc/hosts" encoding:NSUTF8StringEncoding error:NULL];
    for (NSString *line in [hosts componentsSeparatedByString:@"\n"]) {
        if ([line rangeOfString:@"apple.com"].location != NSNotFound) ASFXDebugLog(@"hosts: %@", line);
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_global_queue(0, 0), ^{
        ASFXLogLoadedTweaks();
    });
}

static void ASFXReloadLogSetting(void) {
    BOOL enabled = ASFXPreferenceEnabled(@"DebugLogging");
    if (enabled == ASFXLogEnabled) return;

    if (!enabled) ASFXDebugLog(@"debug logging turned off");
    ASFXLogEnabled = enabled;
    if (enabled) ASFXLogDevice();
}

static void ASFXLogSettingChanged(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    @autoreleasepool {
        ASFXReloadLogSetting();
    }
}

void ASFXInstallDebugLog(void) {
    ASFXReloadLogSetting();
    [NSURLProtocol registerClass:[ASFXRequestLogger class]];
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, ASFXLogSettingChanged,
                                    CFSTR("com.victorlobe.appstorefix/debuglogging"), NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);
}
