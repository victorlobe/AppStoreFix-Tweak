#import <Foundation/Foundation.h>

// Pod found out that the trailing slash alone isnt reliable anymore and came up,with the retries and the fallback. Thank you Pod
@interface ASFXLoginRelay : NSURLProtocol

+ (void)install;

@end
