#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Who the log line is intended for.
typedef NS_ENUM(NSInteger, DTVLogLevel) {
    /// Concise status suitable for end users (shown in both modes).
    DTVLogLevelUser = 0,
    /// Detailed ops / pipeline diagnostics (developer mode only).
    DTVLogLevelDeveloper = 1,
};

/// Bottom console display mode.
typedef NS_ENUM(NSInteger, DTVLogMode) {
    DTVLogModeUser = 0,
    DTVLogModeDeveloper = 1,
};

static NSString * const kDTVLogModeDefaultsKey = @"DTVLogMode";

NS_ASSUME_NONNULL_END
