#import "MediaQueues.h"
#include <libavcodec/avcodec.h>
#include <math.h>

@implementation PacketBox {
    AVPacket *_pkt;
}
- (instancetype)initWithPacket:(AVPacket *)pkt {
    self = [super init];
    if (self) _pkt = pkt;
    return self;
}
- (void)dealloc {
    if (_pkt) av_packet_free(&_pkt);
}
- (AVPacket *)packet { return _pkt; }
- (AVPacket *)takePacket {
    AVPacket *p = _pkt;
    _pkt = NULL;
    return p;
}
@end

@implementation PacketQueue {
    NSMutableArray<PacketBox *> *_items;
    NSCondition *_cond;
    NSUInteger _capacity;
    NSString *_name;
    uint64_t _dropped;
    BOOL _closed;
}
- (instancetype)initWithCapacity:(NSUInteger)capacity name:(NSString *)name {
    self = [super init];
    if (self) {
        _capacity = capacity > 0 ? capacity : 32;
        _name = [name copy] ?: @"pkt";
        _items = [NSMutableArray array];
        _cond = [[NSCondition alloc] init];
    }
    return self;
}
- (NSUInteger)count {
    [_cond lock];
    NSUInteger n = _items.count;
    [_cond unlock];
    return n;
}
- (uint64_t)dropped { return _dropped; }
- (BOOL)isClosed {
    [_cond lock];
    BOOL c = _closed;
    [_cond unlock];
    return c;
}
- (BOOL)pushOwnedPacket:(AVPacket *)pkt {
    if (!pkt) return NO;
    [_cond lock];
    if (_closed) {
        [_cond unlock];
        av_packet_free(&pkt);
        return NO;
    }
    while (_items.count >= _capacity) {
        PacketBox *old = _items.firstObject;
        [_items removeObjectAtIndex:0];
        _dropped++;
        (void)old; /* dealloc frees packet */
    }
    [_items addObject:[[PacketBox alloc] initWithPacket:pkt]];
    [_cond signal];
    [_cond unlock];
    return YES;
}
- (PacketBox *)popTimeoutMs:(int)timeoutMs {
    [_cond lock];
    NSDate *deadline = (timeoutMs < 0) ? [NSDate distantFuture]
        : [NSDate dateWithTimeIntervalSinceNow:timeoutMs / 1000.0];
    while (_items.count == 0 && !_closed) {
        if (![_cond waitUntilDate:deadline])
            break;
    }
    PacketBox *box = nil;
    if (_items.count > 0) {
        box = _items.firstObject;
        [_items removeObjectAtIndex:0];
    }
    [_cond unlock];
    return box;
}
- (void)close {
    [_cond lock];
    _closed = YES;
    [_items removeAllObjects];
    [_cond broadcast];
    [_cond unlock];
}
@end

@implementation VideoFrameItem
@end

@implementation FrameQueue {
    NSMutableArray<VideoFrameItem *> *_items;
    NSLock *_lock;
    NSUInteger _capacity;
    BOOL _closed;
}
- (instancetype)initWithCapacity:(NSUInteger)capacity {
    self = [super init];
    if (self) {
        _capacity = capacity > 0 ? capacity : 4;
        _items = [NSMutableArray array];
        _lock = [[NSLock alloc] init];
    }
    return self;
}
- (NSUInteger)count {
    [_lock lock];
    NSUInteger n = _items.count;
    [_lock unlock];
    return n;
}
- (void)pushFrame:(VideoFrameItem *)frame {
    if (!frame) return;
    [_lock lock];
    if (!_closed) {
        while (_items.count >= _capacity)
            [_items removeObjectAtIndex:0];
        [_items addObject:frame];
    }
    [_lock unlock];
}
- (VideoFrameItem *)popLatest {
    [_lock lock];
    VideoFrameItem *item = nil;
    if (_items.count > 0) {
        item = _items.lastObject;
        [_items removeAllObjects];
    }
    [_lock unlock];
    return item;
}
- (void)close {
    [_lock lock];
    _closed = YES;
    [_items removeAllObjects];
    [_lock unlock];
}
@end

@implementation PlaybackClock {
    NSLock *_lock;
    BOOL _hasAudio;
    double _audioSec;
    CFAbsoluteTime _audioHost; /* host time when _audioSec was sampled */
    BOOL _hasAnchor;
    double _anchorMediaSec;
    CFAbsoluteTime _anchorHost;
}
- (instancetype)init {
    self = [super init];
    if (self) {
        _lock = [[NSLock alloc] init];
        _audioSec = NAN;
        _anchorMediaSec = NAN;
    }
    return self;
}
- (void)reset {
    [_lock lock];
    _hasAudio = NO;
    _audioSec = NAN;
    _audioHost = 0;
    _hasAnchor = NO;
    _anchorMediaSec = NAN;
    _anchorHost = 0;
    [_lock unlock];
}
- (void)updateAudioClockSec:(double)sec {
    if (isnan(sec) || isinf(sec)) return;
    [_lock lock];
    _hasAudio = YES;
    _audioSec = sec;
    _audioHost = CFAbsoluteTimeGetCurrent();
    [_lock unlock];
}
- (void)anchorSystemClockAtMediaSec:(double)sec {
    if (isnan(sec) || isinf(sec)) return;
    [_lock lock];
    if (!_hasAnchor) {
        _hasAnchor = YES;
        _anchorMediaSec = sec;
        _anchorHost = CFAbsoluteTimeGetCurrent();
    }
    [_lock unlock];
}
- (BOOL)hasAudioClock {
    [_lock lock];
    BOOL v = _hasAudio;
    [_lock unlock];
    return v;
}
- (BOOL)hasSystemAnchor {
    [_lock lock];
    BOOL v = _hasAnchor;
    [_lock unlock];
    return v;
}
- (double)masterClockSec {
    [_lock lock];
    double out = NAN;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (_hasAudio && !isnan(_audioSec)) {
        /* Interpolate between audio PTS updates — frozen clock caused
         * video to look early then suddenly late → mass frame drops. */
        out = _audioSec + (now - _audioHost);
    } else if (_hasAnchor && !isnan(_anchorMediaSec)) {
        out = _anchorMediaSec + (now - _anchorHost);
    }
    [_lock unlock];
    return out;
}
@end
