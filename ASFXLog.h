#import <Foundation/Foundation.h>

FOUNDATION_EXPORT void ASFXLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);

#define ASFXDebugLog(...) do { if (ASFXDebugLogEnabled()) ASFXWriteDebugLog(__VA_ARGS__); } while (0)

FOUNDATION_EXPORT NSString *ASFXErrorSummary(NSError *error);
FOUNDATION_EXPORT NSString *ASFXStoreErrorSummary(NSData *body);

FOUNDATION_EXPORT void ASFXInstallDebugLog(void);
FOUNDATION_EXPORT BOOL ASFXDebugLogEnabled(void);
FOUNDATION_EXPORT void ASFXWriteDebugLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
