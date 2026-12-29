#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

struct AVPacket;

/** Owns an AVPacket* (freed in dealloc / take). */
@interface PacketBox : NSObject
- (instancetype)initWithPacket:(struct AVPacket *)pkt; /* takes ownership */
- (struct AVPacket *)takePacket; /* transfers ownership; box becomes empty */
@property (nonatomic, readonly) struct AVPacket *packet;
@end

/**
 * Bounded packet queue for cross-thread demux → decode.
 * Full ⇒ drop oldest. close wakes waiters; further push fails.
 */
@interface PacketQueue : NSObject
- (instancetype)initWithCapacity:(NSUInteger)capacity name:(NSString *)name;
- (BOOL)pushOwnedPacket:(struct AVPacket *)pkt; /* takes ownership; NO if closed */
- (nullable PacketBox *)popTimeoutMs:(int)timeoutMs; /* nil on timeout; nil+closed after close */
- (void)close;
@property (nonatomic, readonly) NSUInteger count;
@property (nonatomic, readonly) uint64_t dropped;
@property (nonatomic, readonly, getter=isClosed) BOOL closed;
@end

@interface VideoFrameItem : NSObject
@property (nonatomic, strong) NSData *rgb;
@property (nonatomic, assign) int width;
@property (nonatomic, assign) int height;
@property (nonatomic, assign) CGFloat displayWidth;
@property (nonatomic, assign) CGFloat displayHeight;
@property (nonatomic, assign) double ptsSec; /* NAN if unknown */
@end

/** Small frame queue; push drops oldest. popLatest keeps only the newest. */
@interface FrameQueue : NSObject
- (instancetype)initWithCapacity:(NSUInteger)capacity;
- (void)pushFrame:(VideoFrameItem *)frame;
- (nullable VideoFrameItem *)popLatest;
- (void)close;
@property (nonatomic, readonly) NSUInteger count;
@end

/**
 * A/V master clock: audio PTS when audio present, else host-time anchored media clock.
 */
@interface PlaybackClock : NSObject
- (void)reset;
- (void)updateAudioClockSec:(double)sec;
- (void)anchorSystemClockAtMediaSec:(double)sec;
@property (nonatomic, readonly) BOOL hasAudioClock;
@property (nonatomic, readonly) BOOL hasSystemAnchor;
/** NAN if no clock yet. */
- (double)masterClockSec;
@end

NS_ASSUME_NONNULL_END
