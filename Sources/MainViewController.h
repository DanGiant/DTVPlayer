#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

@interface MainViewController : NSViewController

/// Persist list width, log height, and table columns (call on quit).
- (void)persistLayoutPreferences;

@end

NS_ASSUME_NONNULL_END
