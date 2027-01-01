#import "ASFXLoginRelay.h"
#import "ASFXStoreCompatibility.h"
#import "ASFXLog.h"
#import <CFNetwork/CFNetwork.h>
#import <Security/SecureTransport.h>


static const NSUInteger ASFXLoginQuickTries = 3;
static const NSUInteger ASFXLoginMaxRedirects = 5;
static const NSUInteger ASFXLoginMaxBodyLength = 1024 * 1024;
static const NSTimeInterval ASFXLoginRetryDelay = 0.5;
static const NSTimeInterval ASFXLoginAlternateDelay = 8.0;
static const NSTimeInterval ASFXLoginAttemptTimeout = 20.0;
static const NSTimeInterval ASFXLoginTotalTimeout = 75.0;
static const NSTimeInterval ASFXLoginMinAttemptTime = 5.0;

static NSString *const ASFXLoginAddresses[] = {@"17.32.214.253", @"17.157.96.169"};
static const NSUInteger ASFXLoginAddressCount = sizeof(ASFXLoginAddresses) / sizeof(ASFXLoginAddresses[0]);
static NSUInteger ASFXLoginAddressIndex = 0;



static BOOL ASFXIsAuthenticateURL(NSURL *url) {
    return [[[url host] lowercaseString] hasSuffix:@"itunes.apple.com"] &&
           [[url path] hasSuffix:@"/WebObjects/MZFinance.woa/wa/authenticate"];
}

static BOOL ASFXIsNativeFastURL(NSURL *url) {
    return [[[url host] lowercaseString] isEqualToString:@"auth.itunes.apple.com"] &&
           [[url path] isEqualToString:@"/auth/v1/native/fast"];
}

static BOOL ASFXIsTrustedLoginURL(NSURL *url) {
    return [[[url scheme] lowercaseString] isEqualToString:@"https"] &&
           [[[url host] lowercaseString] hasSuffix:@".apple.com"];
}

static NSString *ASFXLoginName(NSURL *url) {
    return [NSString stringWithFormat:@"%@%@", [url host], [url path]];
}

static NSString *ASFXHeader(NSDictionary *headers, NSString *name) {
    for (NSString *key in headers) {
        if ([key caseInsensitiveCompare:name] == NSOrderedSame) return [headers objectForKey:key];
    }
    return nil;
}

static BOOL ASFXContains(NSData *data, const char *text) {
    NSData *needle = [NSData dataWithBytes:text length:strlen(text)];
    return [data rangeOfData:needle options:0 range:NSMakeRange(0, [data length])].location != NSNotFound;
}

static BOOL ASFXIsStoreAnswer(NSInteger status, NSData *body) {
    if (status == 429 || status >= 500 || [body length] == 0) return NO;

    id plist = [NSPropertyListSerialization propertyListWithData:body options:NSPropertyListImmutable format:NULL error:NULL];
      if ([plist isKindOfClass:[NSDictionary class]]) return [plist count] != 0;
    return ASFXContains(body, "<plist") && ASFXContains(body, "<key>");
}

static NSData *ASFXRequestBody(NSURLRequest *request) {
    if ([request HTTPBody] != nil) return [request HTTPBody];

    NSInputStream *stream = [request HTTPBodyStream];
    if (stream == nil) return nil;

    NSMutableData *body = [NSMutableData data];
    uint8_t buffer[4096];
    NSInteger count;
    [stream open];
    while ((count = [stream read:buffer maxLength:sizeof(buffer)]) > 0) {
        [body appendBytes:buffer length:count];
    }
    [stream close];
    return body;
}


#pragma mark - One attempt

@interface ASFXLoginAttempt : NSObject

@property(nonatomic, retain) NSMutableURLRequest *request;
@property(nonatomic, copy) void (^completion)(ASFXLoginAttempt *attempt);
@property(nonatomic, assign) NSInteger status;
@property(nonatomic, retain) NSDictionary *headers;
@property(nonatomic, retain) NSMutableData *body;
@property(nonatomic, retain) NSError *error;

- (void)startWithTimeout:(NSTimeInterval)timeout;
- (void)cancel;

@end


@implementation ASFXLoginAttempt {
    CFReadStreamRef _stream;
    NSTimer *_timer;
    NSUInteger _redirects;
    NSMutableArray *_setCookies;
    NSString *_address;
}

- (void)dealloc {
    [self closeStream];
}

- (void)startWithTimeout:(NSTimeInterval)timeout {
    _setCookies = [NSMutableArray array];
    _timer = [NSTimer timerWithTimeInterval:timeout target:self selector:@selector(timedOut) userInfo:nil repeats:NO];
    [[NSRunLoop currentRunLoop] addTimer:_timer forMode:NSRunLoopCommonModes];
    [self open];
}

- (void)cancel {
    self.completion = nil;
    [_timer invalidate];
    _timer = nil;
    [self closeStream];
}

- (void)closeStream {
    if (_stream == NULL) return;
    CFReadStreamSetClient(_stream, kCFStreamEventNone, NULL, NULL);
    CFReadStreamClose(_stream);
    CFRelease(_stream);
    _stream = NULL;
}

- (void)finish {
    void (^completion)(ASFXLoginAttempt *) = self.completion;
    [self cancel];
    if (completion) completion(self);
}

- (void)failWithCode:(NSInteger)code {
    if (_address != nil) ASFXLoginAddressIndex++;
    self.status = 0;
    self.error = [NSError errorWithDomain:NSURLErrorDomain code:code userInfo:nil];
    [self finish];
}

- (void)timedOut {
    [self failWithCode:_address != nil ? NSURLErrorNetworkConnectionLost : NSURLErrorTimedOut];
}

- (BOOL)canUseAddressAfterError:(NSError *)error {
    return _address == nil && [error code] == errSSLPeerHandshakeFail && ASFXIsNativeFastURL([self.request URL]);
}

- (void)openWithAddress {
    [self closeStream];
    _address = ASFXLoginAddresses[ASFXLoginAddressIndex % ASFXLoginAddressCount];
    ASFXLog(@"login server refused the connection, using %@", _address);
    [self open];
}

static void ASFXConnectToAddress(CFReadStreamRef stream, NSString *host) {
    NSDictionary *settings = [NSDictionary dictionaryWithObject:host forKey:(__bridge NSString *)kCFStreamSSLPeerName];
    CFReadStreamSetProperty(stream, kCFStreamPropertySSLSettings, (__bridge CFDictionaryRef)settings);
}

static void ASFXLoginStreamEvent(CFReadStreamRef stream, CFStreamEventType event, void *info) {
    ASFXLoginAttempt *attempt = (__bridge ASFXLoginAttempt *)info;
    [attempt handleEvent:event];
}

- (NSString *)cookieHeader {
    NSString *header = [self.request valueForHTTPHeaderField:@"Cookie"];
    if (header != nil || ![self.request HTTPShouldHandleCookies]) return header;

    NSArray *cookies = [[NSHTTPCookieStorage sharedHTTPCookieStorage] cookiesForURL:[self.request URL]];
    return [[NSHTTPCookie requestHeaderFieldsWithCookies:cookies] objectForKey:@"Cookie"];
}

// Every request gets its own connection like GSAPort. Thank you Pod
- (void)open {
    NSURL *url = [self.request URL];
    NSString *host = [url host];
    BOOL useAddress = _address != nil && ASFXIsNativeFastURL(url);
    if (useAddress) url = [[NSURL alloc] initWithScheme:[url scheme] host:_address path:[url path]];
    NSData *body = [self.request HTTPBody];
    self.body = [NSMutableData data];

    CFHTTPMessageRef message = CFHTTPMessageCreateRequest(kCFAllocatorDefault, (__bridge CFStringRef)[self.request HTTPMethod],(__bridge CFURLRef)url, kCFHTTPVersion1_1);
    NSSet *skipped = [NSSet setWithObjects:@"host", @"connection", @"proxy-connection", @"content-length", @"transfer-encoding", @"accept-encoding", @"cookie", nil];
    
    NSDictionary *headers = [self.request allHTTPHeaderFields];
    
    for (NSString *name in headers) {
        if ([skipped containsObject:[name lowercaseString]]) continue;
        CFHTTPMessageSetHeaderFieldValue(message, (__bridge CFStringRef)name, (__bridge CFStringRef)[headers objectForKey:name]);
    }
    if (useAddress) CFHTTPMessageSetHeaderFieldValue(message, CFSTR("Host"), (__bridge CFStringRef)host);
    CFHTTPMessageSetHeaderFieldValue(message, CFSTR("Accept-Encoding"), CFSTR("identity"));
    NSString *cookies = [self cookieHeader];
    if ([cookies length] != 0) {
        CFHTTPMessageSetHeaderFieldValue(message, CFSTR("Cookie"), (__bridge CFStringRef)cookies);
    }
    
    if (body != nil) {
        NSString *length = [NSString stringWithFormat:@"%lu", (unsigned long)[body length]];
        CFHTTPMessageSetHeaderFieldValue(message, CFSTR("Content-Length"), (__bridge CFStringRef)length);
        CFHTTPMessageSetBody(message, (__bridge CFDataRef)body);
    }

    _stream = CFReadStreamCreateForHTTPRequest(kCFAllocatorDefault, message);
    CFRelease(message);
    if (_stream == NULL) {
        [self failWithCode:NSURLErrorCannotConnectToHost];
        return;
    }

    if (useAddress) ASFXConnectToAddress(_stream, host);
    CFReadStreamSetProperty(_stream, kCFStreamPropertyHTTPAttemptPersistentConnection, kCFBooleanFalse);
    CFReadStreamSetProperty(_stream, kCFStreamPropertyHTTPShouldAutoredirect, kCFBooleanFalse);
    CFDictionaryRef proxy = CFNetworkCopySystemProxySettings();
    if (proxy != NULL) {
        CFReadStreamSetProperty(_stream, kCFStreamPropertyHTTPProxy, proxy);
        CFRelease(proxy);
    }

    CFStreamClientContext context = {0, (__bridge void *)self, NULL, NULL, NULL};
    CFReadStreamSetClient(_stream, kCFStreamEventHasBytesAvailable | kCFStreamEventEndEncountered | kCFStreamEventErrorOccurred, ASFXLoginStreamEvent, &context);
    CFReadStreamScheduleWithRunLoop(_stream, CFRunLoopGetCurrent(), kCFRunLoopCommonModes);
    if (!CFReadStreamOpen(_stream)) {
        [self failWithCode:NSURLErrorCannotConnectToHost];
    }
}

- (void)handleEvent:(CFStreamEventType)event {
    if (event == kCFStreamEventHasBytesAvailable) {
        UInt8 buffer[4096];
        CFIndex count = CFReadStreamRead(_stream, buffer, sizeof(buffer));
        if (count > 0) [self.body appendBytes:buffer length:count];
        if ([self.body length] > ASFXLoginMaxBodyLength) [self failWithCode:NSURLErrorDataLengthExceedsMaximum];
        return;
    }

    if (event == kCFStreamEventErrorOccurred) {
        NSError *error = CFBridgingRelease(CFReadStreamCopyError(_stream));
        ASFXLog(@"login connection failed: %@ %ld", [error domain], (long)[error code]);
        if ([self canUseAddressAfterError:error]) {
            [self openWithAddress];
            return;
        }
        [self failWithCode:NSURLErrorNetworkConnectionLost];
        return;
    }

    CFHTTPMessageRef response =
        (CFHTTPMessageRef)CFReadStreamCopyProperty(_stream, kCFStreamPropertyHTTPResponseHeader);
    if (response == NULL) {
        [self failWithCode:NSURLErrorBadServerResponse];
        return;
    }
    self.status = CFHTTPMessageGetResponseStatusCode(response);
    self.headers = CFBridgingRelease(CFHTTPMessageCopyAllHeaderFields(response));
    CFRelease(response);
    [self closeStream];

    NSArray *cookies = [self takeCookies];
    if (self.status >= 301 && self.status <= 308 && self.status != 304 && ASFXHeader(self.headers, @"Location")) {
        [self followRedirectWithCookies:cookies];
        return;
    }
    [self finish];
}

- (NSArray *)takeCookies {
    NSString *setCookie = ASFXHeader(self.headers, @"Set-Cookie");
    if (setCookie == nil) return nil;

    [_setCookies addObject:setCookie];
    NSURL *url = [self.request URL];
    NSArray *cookies = [NSHTTPCookie cookiesWithResponseHeaderFields:@{@"Set-Cookie": setCookie} forURL:url];
    if ([self.request HTTPShouldHandleCookies]) {
        [[NSHTTPCookieStorage sharedHTTPCookieStorage] setCookies:cookies forURL:url mainDocumentURL:nil];
    }
    return cookies;
}

- (void)addCookies:(NSArray *)cookies {
    NSString *header = [self.request valueForHTTPHeaderField:@"Cookie"];
    if ([cookies count] == 0 || (header == nil && [self.request HTTPShouldHandleCookies])) return;

    NSMutableArray *pairs = [NSMutableArray array];
    NSMutableSet *replaced = [NSMutableSet set];
    for (NSHTTPCookie *cookie in cookies) {
        [replaced addObject:[cookie name]];
        [pairs addObject:[NSString stringWithFormat:@"%@=%@", [cookie name], [cookie value]]];
    }
    for (NSString *pair in [header componentsSeparatedByString:@"; "]) {
        NSString *name = [[pair componentsSeparatedByString:@"="] objectAtIndex:0];
        if (![replaced containsObject:name]) [pairs addObject:pair];
    }
    [self.request setValue:[pairs componentsJoinedByString:@"; "] forHTTPHeaderField:@"Cookie"];
}

- (void)followRedirectWithCookies:(NSArray *)cookies {
    NSURL *target = [[NSURL URLWithString:ASFXHeader(self.headers, @"Location")
                            relativeToURL:[self.request URL]] absoluteURL];
    if (!ASFXIsTrustedLoginURL(target) || ++_redirects > ASFXLoginMaxRedirects) {
        ASFXLog(@"login redirect to %@ refused", [target host]);
        [self failWithCode:NSURLErrorHTTPTooManyRedirects];
        return;
    }

    [self addCookies:cookies];
    ASFXLog(@"login redirected to %@", ASFXLoginName(target));
    [self.request setURL:target];
    [self open];
}

- (NSHTTPURLResponse *)response {
    NSMutableDictionary *headers = [NSMutableDictionary dictionary];
    for (NSString *name in self.headers) {
        NSString *lower = [name lowercaseString];
        if ([lower isEqualToString:@"content-length"] || [lower isEqualToString:@"transfer-encoding"] ||
            [lower isEqualToString:@"set-cookie"]) continue;
        [headers setObject:[self.headers objectForKey:name] forKey:name];
    }
    if ([_setCookies count] != 0) {
        [headers setObject:[_setCookies componentsJoinedByString:@", "] forKey:@"Set-Cookie"];
    }
    [headers setObject:[NSString stringWithFormat:@"%lu", (unsigned long)[self.body length]] forKey:@"Content-Length"];

    return [[NSHTTPURLResponse alloc] initWithURL:[self.request URL]
                                       statusCode:self.status
                                      HTTPVersion:@"HTTP/1.1"
                                     headerFields:headers];
}

@end


#pragma mark - Endpoint

@interface ASFXLoginEndpoint : NSObject

@property(nonatomic, retain) NSURLRequest *request;
@property(nonatomic, assign) NSUInteger quickTries;
@property(nonatomic, assign) NSUInteger failures;
@property(nonatomic, assign) CFAbsoluteTime notBefore;
@property(nonatomic, assign) BOOL dropped;

@end

@implementation ASFXLoginEndpoint

+ (id)endpointWithRequest:(NSURLRequest *)request quickTries:(NSUInteger)quickTries {
    ASFXLoginEndpoint *endpoint = [[self alloc] init];
    endpoint.request = request;
    endpoint.quickTries = quickTries;
    return endpoint;
}

@end


#pragma mark - Relay

@implementation ASFXLoginRelay {
    NSMutableArray *_endpoints;
    ASFXLoginEndpoint *_endpoint;
    ASFXLoginAttempt *_attempt;
    ASFXLoginAttempt *_lastAnswer;
    NSTimer *_retryTimer;
    CFAbsoluteTime _deadline;
}

+ (void)install {
    static BOOL installed = NO;
    if (installed) return;

    installed = YES;
    [NSURLProtocol registerClass:self];
}

+ (BOOL)canInitWithRequest:(NSURLRequest *)request {
    NSURL *url = [request URL];
    return ASFXIsTrustedLoginURL(url) && (ASFXIsAuthenticateURL(url) || ASFXIsNativeFastURL(url));
}

+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request {
    return request;
}

- (void)startLoading {
    NSMutableURLRequest *request = [self.request mutableCopy];
    [request setHTTPBody:ASFXRequestBody(self.request)];

    _endpoints = [NSMutableArray array];
    [_endpoints addObject:[ASFXLoginEndpoint endpointWithRequest:request quickTries:ASFXLoginQuickTries]];
    if (ASFXIsNativeFastURL([request URL])) {
        NSURLRequest *original = ASFXOriginalAuthenticateRequest(request);
        if (original != nil) {
            [_endpoints addObject:[ASFXLoginEndpoint endpointWithRequest:original quickTries:1]];
        }
    } else {
        NSURLRequest *fallback = ASFXNativeFastRequest([request mutableCopy]);
        [_endpoints addObject:[ASFXLoginEndpoint endpointWithRequest:fallback quickTries:ASFXLoginQuickTries]];
    }

    ASFXLog(@"login started");
    _deadline = CFAbsoluteTimeGetCurrent() + ASFXLoginTotalTimeout;
    _endpoint = [_endpoints objectAtIndex:0];
    [self startAttempt];
}

- (void)stopLoading {
    if (_attempt != nil || _retryTimer != nil) ASFXLog(@"login cancelled by the Store");
    [_retryTimer invalidate];
    _retryTimer = nil;
    [_attempt cancel];
    _attempt = nil;
    _lastAnswer = nil;
    _endpoints = nil;
    _endpoint = nil;
}

- (NSTimeInterval)timeLeft {
    return _deadline - CFAbsoluteTimeGetCurrent();
}

- (void)startAttempt {
    _retryTimer = nil;

    __weak ASFXLoginRelay *weakSelf = self;
    _attempt = [[ASFXLoginAttempt alloc] init];
    _attempt.request = [_endpoint.request mutableCopy];
    _attempt.completion = ^(ASFXLoginAttempt *attempt) {
        [weakSelf attemptDidFinish:attempt];
    };
#ifdef DEBUG
    if ([self simulateFailure:_attempt]) return;
#endif
    [_attempt startWithTimeout:MIN(ASFXLoginAttemptTimeout, MAX([self timeLeft], 1.0))];
}

#ifdef DEBUG
- (BOOL)simulateFailure:(ASFXLoginAttempt *)attempt {
    NSString *name = [NSString stringWithContentsOfFile:@"/var/mobile/Library/Preferences/com.victorlobe.appstorefix.logintest"
                                               encoding:NSUTF8StringEncoding
                                                  error:NULL];
    name = [name stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (![[[attempt.request URL] lastPathComponent] isEqualToString:name]) return NO;

    ASFXLog(@"login TEST: simulated failure, nothing sent");
    attempt.status = 503;
    [self attemptDidFinish:attempt];
    return YES;
}
#endif

- (void)attemptDidFinish:(ASFXLoginAttempt *)attempt {
    BOOL accepted = attempt.status != 0 && ASFXIsStoreAnswer(attempt.status, attempt.body);
    ASFXLog(@"login %@ try %lu: status=%ld error=%ld bytes=%lu%@",
          ASFXLoginName([attempt.request URL]), (unsigned long)_endpoint.failures + 1, (long)attempt.status,
          (long)[attempt.error code], (unsigned long)[attempt.body length], accepted ? @" accepted" : @"");
    if (attempt.status != 0) ASFXDebugLog(@"login answer: %@", ASFXStoreErrorSummary(attempt.body) ?: @"no error");
    _attempt = nil;

    if (accepted) {
        [self deliver:attempt];
        return;
    }
    if (attempt.status != 0) _lastAnswer = attempt;
    [self retryAfterAttempt:attempt];
}

- (void)retryAfterAttempt:(ASFXLoginAttempt *)attempt {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    _endpoint.failures++;
    if ([attempt.error code] == NSURLErrorTimedOut || attempt.status == 404) _endpoint.dropped = YES;
    if (attempt.status == 429) {
        NSTimeInterval retryAfter = [ASFXHeader(attempt.headers, @"Retry-After") doubleValue];
        ASFXLog(@"login rate limited for %.0fs, %.0fs left", retryAfter, [self timeLeft]);
        _endpoint.notBefore = now + retryAfter + ASFXLoginRetryDelay;
    }

    CFAbsoluteTime start = now;
    ASFXLoginEndpoint *next = [self nextEndpointFrom:now start:&start];
    if (next == nil || start + ASFXLoginMinAttemptTime > _deadline) {
        [self giveUpAfterAttempt:attempt];
        return;
    }

    _endpoint = next;
    ASFXLog(@"login continues with %@ in %.1fs", ASFXLoginName([next.request URL]), start - now);
    _retryTimer = [NSTimer timerWithTimeInterval:start - now target:self selector:@selector(startAttempt) userInfo:nil repeats:NO];
    [[NSRunLoop currentRunLoop] addTimer:_retryTimer forMode:NSRunLoopCommonModes];
}

- (ASFXLoginEndpoint *)nextEndpointFrom:(CFAbsoluteTime)now start:(CFAbsoluteTime *)start {
    if (!_endpoint.dropped && _endpoint.failures < _endpoint.quickTries) {
        *start = MAX(now + ASFXLoginRetryDelay * _endpoint.failures, _endpoint.notBefore);
        if (*start - now <= ASFXLoginAlternateDelay) return _endpoint;
    }

    for (ASFXLoginEndpoint *endpoint in _endpoints) {
        if (endpoint.failures == 0) {
            *start = now;
            return endpoint;
        }
    }

    if (_lastAnswer == nil) return nil;

    ASFXLoginEndpoint *next = nil;
    for (ASFXLoginEndpoint *endpoint in _endpoints) {
        if (endpoint.dropped) continue;
        CFAbsoluteTime candidate = MAX(now + ASFXLoginAlternateDelay, endpoint.notBefore);
        if (next == nil || candidate < *start || (candidate == *start && next == _endpoint)) {
            next = endpoint;
            *start = candidate;
        }
    }
    return next;
}

- (void)giveUpAfterAttempt:(ASFXLoginAttempt *)attempt {
    ASFXLog(@"login failed on every endpoint. We're fucked.");
    if (_lastAnswer != nil) {
        [self deliver:_lastAnswer];
        return;
    }
    [[self client] URLProtocol:self didFailWithError:attempt.error];
}

- (void)deliver:(ASFXLoginAttempt *)attempt {
    id<NSURLProtocolClient> client = [self client];
    [client URLProtocol:self didReceiveResponse:[attempt response] cacheStoragePolicy:NSURLCacheStorageNotAllowed];
    [client URLProtocol:self didLoadData:attempt.body];
    [client URLProtocolDidFinishLoading:self];
}

@end
