#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import <Security/SecureTransport.h>
#import <substrate.h>
#import "ASFXBootstrapBridge.h"
#import "ASFXLog.h"
#import "ASFXLoginRelay.h"
#import "ASFXStoreCompatibility.h"


static OSStatus (*ASFXOriginalSSLHandshake)(SSLContextRef context);

static OSStatus ASFXSSLHandshake(SSLContextRef context) {
    OSStatus minStatus = SSLSetProtocolVersionMin(context, kTLSProtocol1);
    OSStatus maxStatus = SSLSetProtocolVersionMax(context, kTLSProtocol12);
    OSStatus handshakeStatus = ASFXOriginalSSLHandshake(context);
	
	
    if (handshakeStatus == errSSLWouldBlock ||
        handshakeStatus == errSSLServerAuthCompleted ||
        (handshakeStatus == noErr && !ASFXDebugLogEnabled())) {
        return handshakeStatus;
    }

    SSLProtocol negotiatedProtocol = kSSLProtocolUnknown;
    OSStatus negotiatedStatus =
        SSLGetNegotiatedProtocolVersion(context, &negotiatedProtocol);

    char peer[256] = {0};
    size_t peerLength = sizeof(peer) - 1;
    if (SSLGetPeerDomainName(context, peer, &peerLength) != noErr) {
        peerLength = 0;
    }
    peer[peerLength] = '\0';

    if (handshakeStatus == noErr) {
        ASFXDebugLog(@"SecureTransport connected host=%s negotiated=%d", peer, (int)negotiatedProtocol);
        return handshakeStatus;
    }

    ASFXLog(@"SecureTransport failed host=%s min=%d max=%d handshake=%d negotiated=%d read=%d",
          peer,
          (int)minStatus,
          (int)maxStatus,
          (int)handshakeStatus,
          (int)negotiatedProtocol,
          (int)negotiatedStatus);

    return handshakeStatus;
}

// Redeem and login changes from Pod's PR #9. Thank you Pod
static NSURLRequest *ASFXFinalRewrite(NSURLRequest *request) {
    NSString *absolute = [[request URL] absoluteString];
    if ([absolute hasPrefix:@"https://buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/freeProductCodeWizard"]) {
        NSMutableURLRequest *newReq = [request mutableCopy];
        [newReq setValue:@"iTunes/12.6.2 (Macintosh; OS X 10.9.5) AppleWebKit/625.2.8.11.9.1" forHTTPHeaderField:@"User-Agent"];
        ASFXLog(@"User-Agent set for freeProductCodeWizard");
        return newReq;
    }
    if ([[[request URL] path] rangeOfString:@"/WebObjects/MZFinance.woa/wa/authenticate"].location == NSNotFound) return request;
    return ASFXRewriteAuthenticateRequest([request mutableCopy]);
}

@interface ISOperation : NSOperation
@end

@interface ISURLOperation : ISOperation
@end

@interface SUWebViewDelegate : NSObject
@end

@interface SUWebViewManager : NSObject
@end

@interface ISDialog : NSObject
- (NSString *)title;
- (NSString *)message;
@end

%ctor {
    [ASFXBootstrapBridge install];
    [ASFXLoginRelay install];
    ASFXInstallDebugLog();
    MSHookFunction((void *)SSLHandshake,
                   (void *)ASFXSSLHandshake,
                   (void **)&ASFXOriginalSSLHandshake);
    ASFXLog(@"Store compatibility loaded");
}

// Bag patch for the login URL taken from Pod's NewerStoreLoginFix. Thank you Pod
// https://github.com/Epixx512/NewerStoreLoginFix
%hook ISURLBag

- (id)valueForKey:(NSString *)key {
	id value = %orig;
	if (ASFXDefaultStoreFront() == nil) {
		ASFXRememberBagStoreFront([key isEqualToString:@"storeFrontId"] ? value : %orig(@"storeFrontId"));
	}
	if ([key isEqualToString:@"authenticateAccount"] && [value isKindOfClass:[NSString class]] && ![value hasSuffix:@"/"]) {
		return [value stringByAppendingString:@"/"];
	}
	return value;
}

- (NSURL *)urlForKey:(NSString *)key {
	if ([key isEqualToString:@"authenticateAccount"]) {
		id value = [(id)self valueForKey:key];
		return [value isKindOfClass:[NSString class]] ? [NSURL URLWithString:value] : nil;
	}
	return %orig;
}

%end

%hook ISURLOperation

- (id)newRequestWithURL:(NSURL *)url {
    NSURL *rewritten = ASFXStoreURLForRequest(url);
    return %orig(rewritten);
}

- (BOOL)_runRequestWithURL:(NSURL *)url {
    NSURL *rewritten = ASFXStoreURLForRequest(url);
    return %orig(rewritten);
}

- (BOOL)_isTrustExtendedValidation:(SecTrustRef)trust {
    if (!trust) {
        return NO;
    }

    SecTrustResultType result = kSecTrustResultInvalid;
    OSStatus status = SecTrustEvaluate(trust, &result);
    BOOL accepted = NO;
    if (status == errSecSuccess) {
        accepted = result == kSecTrustResultProceed || result == kSecTrustResultUnspecified;
    }
    if (!accepted) {
        ASFXLog(@"trust evaluation rejected status=%d result=%d", (int)status, (int)result);
    }
    return accepted;
}

- (void)connection:(NSURLConnection *)connection didReceiveResponse:(NSURLResponse *)response {
    NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]] ? [(NSHTTPURLResponse *)response statusCode] : 0;
    ASFXDebugLog(@"response %ld %@ %lld bytes %@", (long)status, [response MIMEType], [response expectedContentLength], [response URL]);
    %orig;
}

- (void)connection:(NSURLConnection *)connection didFailWithError:(NSError *)error {
    ASFXDebugLog(@"%@ connection failed: %@", [self class], ASFXErrorSummary(error));
    %orig;
}

%end

%hook ISOperation

- (void)setError:(NSError *)error {
    if (error != nil) ASFXDebugLog(@"%@ error: %@", [self class], ASFXErrorSummary(error));
    %orig;
}

%end

%hook ISDialog

- (id)initWithDialogDictionary:(NSDictionary *)dictionary {
    id dialog = %orig;
    ASFXDebugLog(@"dialog: %@ | %@", [dialog title], [dialog message]);
    return dialog;
}

- (id)initWithError:(NSError *)error {
    id dialog = %orig;
    ASFXDebugLog(@"dialog for %@: %@ | %@", ASFXErrorSummary(error), [dialog title], [dialog message]);
    return dialog;
}

- (id)initWithTitle:(NSString *)title message:(NSString *)message {
    ASFXDebugLog(@"dialog: %@ | %@", title, message);
    return %orig;
}

%end

%hook ISPropertyListProvider

- (BOOL)parseData:(NSData *)data returningError:(NSError **)error {
    if (ASFXDebugLogEnabled()) {
        NSString *summary = ASFXStoreErrorSummary(data);
        if (summary != nil) ASFXDebugLog(@"Store answer: %@", summary);
    }
    return %orig;
}

%end

%hook SUPurchaseManager

- (void)purchaseRequest:(id)request purchaseDidFail:(id)purchase withError:(NSError *)error {
    ASFXDebugLog(@"purchase failed: %@", ASFXErrorSummary(error));
    %orig;
}

%end

static void ASFXLogPageResponse(NSURLResponse *response) {
    if (!ASFXDebugLogEnabled()) return;

    NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]] ? [(NSHTTPURLResponse *)response statusCode] : 0;
    if (status < 400 && [[response MIMEType] hasPrefix:@"image/"]) return;
    ASFXDebugLog(@"page response %ld %@ %@", (long)status, [response MIMEType], [response URL]);
}

%group WebPagesIOS5

%hook SUWebViewDelegate

- (void)webView:(id)webView resource:(id)resource didReceiveResponse:(NSURLResponse *)response fromDataSource:(id)source {
    ASFXLogPageResponse(response);
    %orig;
}

- (void)webView:(id)webView resource:(id)resource didFailLoadingWithError:(NSError *)error fromDataSource:(id)source {
    ASFXDebugLog(@"page resource failed: %@", ASFXErrorSummary(error));
    %orig;
}

- (void)webView:(id)webView runJavaScriptAlertPanelWithMessage:(NSString *)message initiatedByFrame:(id)frame {
    ASFXDebugLog(@"page alert: %@", message);
    %orig;
}

%end

%hook SUWebViewController

- (void)webView:(id)webView didFailLoadWithError:(NSError *)error {
    ASFXDebugLog(@"page failed: %@", ASFXErrorSummary(error));
    %orig;
}

- (void)webViewDidFinishLoad:(id)webView {
    ASFXDebugLog(@"page finished");
    %orig;
}

%end

%end

%group WebPagesIOS6

%hook SUWebViewManager

- (void)webView:(id)webView resource:(id)resource didReceiveResponse:(NSURLResponse *)response fromDataSource:(id)source {
    ASFXLogPageResponse(response);
    %orig;
}

- (void)uiWebView:(id)webView resource:(id)resource didFailLoadingWithError:(NSError *)error fromDataSource:(id)source {
    ASFXDebugLog(@"page resource failed: %@", ASFXErrorSummary(error));
    %orig;
}

- (void)webView:(id)webView runJavaScriptAlertPanelWithMessage:(NSString *)message initiatedByFrame:(id)frame {
    ASFXDebugLog(@"page alert: %@", message);
    %orig;
}

- (void)webView:(id)webView didFailLoadWithError:(NSError *)error {
    ASFXDebugLog(@"page failed: %@", ASFXErrorSummary(error));
    %orig;
}

- (void)webViewDidFinishLoad:(id)webView {
    ASFXDebugLog(@"page finished");
    %orig;
}

%end

%end

%ctor {
    %init;
    if ([%c(SUWebViewManager) instancesRespondToSelector:@selector(uiWebView:resource:didFailLoadingWithError:fromDataSource:)]) {
        %init(WebPagesIOS6);
    } else if (%c(SUWebViewDelegate) != nil) {
        %init(WebPagesIOS5);
    }
}

%hook ISStoreURLOperation

- (id)newRequestWithURL:(NSURL *)url {
    return ASFXPrepareStoreRequest(%orig(url));
}

%end

%hook ISCertificate

- (BOOL)checkData:(id)data againstSignature:(id)signature {
    if (ASFXLooksLikeStoreURLBagData(data)) {
        ASFXLog(@"accepted Store URL bag signature");
        return YES;
    }

    BOOL valid = %orig;
    ASFXDebugLog(@"signature check: %@", valid ? @"valid" : @"invalid");
    return valid;
}

%end

%hook SUSectionsResponse

- (id)_newSectionsFromDictionary:(NSDictionary *)dictionary {
    return %orig(ASFXPrepareStoreSectionsDictionary(dictionary));
}

%end

%hook SSAccount

- (NSString *)storeFrontIdentifier {
    NSString *storeFront = %orig;
    return ASFXRepairStoreFront(storeFront);
}

- (void)setStoreFrontIdentifier:(NSString *)storeFront {
    %orig(ASFXRepairStoreFront(storeFront));
}

%end

%hook SSDevice

- (NSString *)storeFrontIdentifier {
    NSString *storeFront = %orig;
    if (storeFront == nil) {
        storeFront = ASFXDefaultStoreFront();
    }
    return ASFXRepairStoreFront(storeFront);
}

%end

%hook NSMutableURLRequest

- (void)setValue:(NSString *)value forHTTPHeaderField:(NSString *)field {
    if ([field caseInsensitiveCompare:@"X-Apple-Store-Front"] == NSOrderedSame) {
        value = ASFXRepairStoreFront(value);
    }
    %orig(value, field);
}

- (void)addValue:(NSString *)value forHTTPHeaderField:(NSString *)field {
    if ([field caseInsensitiveCompare:@"X-Apple-Store-Front"] == NSOrderedSame) {
        value = ASFXRepairStoreFront(value);
    }
    %orig(value, field);
}

%end

%hook NSURLConnection

- (id)initWithRequest:(NSURLRequest *)request delegate:(id)delegate startImmediately:(BOOL)start {
    return %orig(ASFXFinalRewrite(request), delegate, start);
}

- (id)initWithRequest:(NSURLRequest *)request delegate:(id)delegate {
    return %orig(ASFXFinalRewrite(request), delegate);
}

%end
