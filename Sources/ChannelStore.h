#import <Foundation/Foundation.h>
#import "Channel.h"
#import "FrequencyMux.h"

NS_ASSUME_NONNULL_BEGIN

@interface ChannelStore : NSObject

/// Hierarchical scan results: frequency → channels.
@property (nonatomic, copy, readonly) NSArray<FrequencyMux *> *muxes;
/// Flattened channel list (all services across muxes).
@property (nonatomic, copy, readonly) NSArray<Channel *> *allChannels;

- (void)replaceAllMuxes:(NSArray<FrequencyMux *> *)muxes;
- (void)addOrUpdateMux:(FrequencyMux *)mux;
- (BOOL)save;
- (BOOL)load;
- (NSURL *)storeURL;

@end

NS_ASSUME_NONNULL_END
