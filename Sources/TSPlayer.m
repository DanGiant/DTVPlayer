#import "TSPlayer.h"
#import "TSPATParser.h"
#import <unistd.h>

#include <libavformat/avformat.h>
#include <libavcodec/avcodec.h>
#include <libavutil/avutil.h>
#include <libavutil/imgutils.h>
#include <libavutil/opt.h>
#include <libavutil/error.h>
#include <libswscale/swscale.h>
#include <libswresample/swresample.h>
#include <AudioToolbox/AudioToolbox.h>

/* Weak-signal / high-BER tuning knobs */
static const int kAVIOTimeoutMs = 250;         /* live: short — long timeouts freeze demux for seconds */
static const int kAVIOMaxRetries = 3;
static const int kReadErrorSoftLimit = 40;      /* consecutive demux errors before brief backoff */
static const int kReadErrorHardLimit = 200;     /* then keep trying, but report status */
static const int kDecoderFlushEveryNErrors = 12;
static const int kMaxUnlockStreakBeforeStatus = 15;
enum { kMaxFilterPids = 16 };

typedef struct {
    DeviceManager * __unsafe_unretained mgr;
    volatile int *stopFlag;
    CFAbsoluteTime deadline; /* 0 = none; abort reads when reached */
    int probePhase;          /* 1 during open/find_stream_info — fail fast, no endless EAGAIN */
    int filterEnable;        /* only forward listed PIDs to FFmpeg */
    int nPids;
    uint16_t pids[kMaxFilterPids];
    /* leftover bytes after TS resync — must hold a nearly-full USB read */
    uint8_t carry[16384 + 188];
    int carryLen;
    int consecutiveIOErrors;
    int totalResyncs;
    uint64_t bytesFromUSB;
    uint64_t bytesToDemux;
    uint64_t usbTimeouts;
    uint64_t usbIOErrors;
    uint64_t bytesDroppedFilter;
    /* Rolling raw TS for live SDT name recovery (heap; not stack). */
    uint8_t *psiRing;
    int psiCap;
    int psiLen;
} AVIOOpaque;

static void psi_ring_append(AVIOOpaque *o, const uint8_t *data, int len) {
    if (!o || !o->psiRing || o->psiCap <= 0 || !data || len <= 0)
        return;
    if (len >= o->psiCap) {
        memcpy(o->psiRing, data + (len - o->psiCap), (size_t)o->psiCap);
        o->psiLen = o->psiCap;
        return;
    }
    if (o->psiLen + len > o->psiCap) {
        int drop = o->psiLen + len - o->psiCap;
        if (drop < o->psiLen) {
            memmove(o->psiRing, o->psiRing + drop, (size_t)(o->psiLen - drop));
            o->psiLen -= drop;
        } else {
            o->psiLen = 0;
        }
    }
    memcpy(o->psiRing + o->psiLen, data, (size_t)len);
    o->psiLen += len;
}

static int avio_pid_allowed(const AVIOOpaque *o, uint16_t pid) {
    if (!o || !o->filterEnable) return 1;
    if (pid == 0x1FFF) return 0;
    for (int i = 0; i < o->nPids; i++) {
        if (o->pids[i] == pid) return 1;
    }
    return 0;
}

static int playback_should_abort(const AVIOOpaque *o) {
    if (o && o->stopFlag && *o->stopFlag)
        return 1;
    if (o && o->deadline > 0 && CFAbsoluteTimeGetCurrent() >= o->deadline)
        return 1;
    return 0;
}

static int avio_interrupt_cb(void *opaque) {
    return playback_should_abort((const AVIOOpaque *)opaque);
}

@interface TSPlayer ()
@property (nonatomic, strong) DeviceManager *deviceManager;
@property (nonatomic, assign, readwrite, getter=isPlaying) BOOL playing;
@property (nonatomic, strong, readwrite, nullable) Channel *currentChannel;
@property (nonatomic, strong) dispatch_queue_t playQueue;
@property (nonatomic, assign) BOOL stopRequested;
@property (nonatomic, assign) NSTimeInterval playbackDeadline; /* 0 = unlimited */
@property (nonatomic, assign) BOOL skipTune; /* preview while already locked on freq */
@property (nonatomic, assign) BOOL abortRequested; /* sticky cancel for scan stop */
@end

@implementation TSPlayer {
    AudioQueueRef _audioQueue;
    SwrContext *_swr;
    int _audioSampleRate;
    int _audioChannels;
    NSMutableArray<NSData *> *_pcmQueue;
    NSLock *_pcmLock;
    int _stopFlag;
}

- (instancetype)initWithDeviceManager:(DeviceManager *)deviceManager {
    self = [super init];
    if (self) {
        _deviceManager = deviceManager;
        _playQueue = dispatch_queue_create("com.dcdtv.player", DISPATCH_QUEUE_SERIAL);
        _pcmQueue = [NSMutableArray array];
        _pcmLock = [[NSLock alloc] init];
#if LIBAVFORMAT_VERSION_MAJOR < 58
        av_register_all();
#endif
    }
    return self;
}

- (void)dealloc {
    [self stop];
}

#pragma mark - TS resync helpers

/** Score a stream for “looks like playable video” — codec-neutral (H264/HEVC/AVS/MPEG equal). */
static int ts_video_score(AVCodecParameters *cp) {
    if (!cp) return -1;
    enum AVCodecID id = cp->codec_id;
    if (cp->codec_type == AVMEDIA_TYPE_VIDEO) {
        if (id == AV_CODEC_ID_NONE) return 1; /* typed video, codec TBD */
        /* Prefer any real decoder equally — do NOT bias toward cavs */
        if (id == AV_CODEC_ID_H264 || id == AV_CODEC_ID_HEVC ||
            id == AV_CODEC_ID_MPEG2VIDEO || id == AV_CODEC_ID_MPEG1VIDEO ||
            id == AV_CODEC_ID_CAVS
#ifdef AV_CODEC_ID_AVS
            || id == AV_CODEC_ID_AVS
#endif
            )
            return 5;
        return 4;
    }
    /* Untyped but codec already probed */
    if (id == AV_CODEC_ID_H264 || id == AV_CODEC_ID_HEVC ||
        id == AV_CODEC_ID_MPEG2VIDEO || id == AV_CODEC_ID_CAVS)
        return 5;
    return -1;
}

/** Map MPEG-TS stream_type → AVCodecID hint (0 = unknown). */
static enum AVCodecID codec_id_from_stream_type(uint8_t st) {
    switch (st) {
        case 0x01: return AV_CODEC_ID_MPEG1VIDEO;
        case 0x02: return AV_CODEC_ID_MPEG2VIDEO;
        case 0x10: return AV_CODEC_ID_MPEG4;
        case 0x1B: return AV_CODEC_ID_H264;
        case 0x24: return AV_CODEC_ID_HEVC;
        case 0x42: /* AVS / AVS+ */
        case 0xD2:
            return AV_CODEC_ID_CAVS;
        default:
            return AV_CODEC_ID_NONE;
    }
}

/** Guess video codec from elementary / PES payload start codes. */
static enum AVCodecID probe_video_codec_from_es(const uint8_t *d, int sz) {
    if (!d || sz < 5) return AV_CODEC_ID_NONE;
    int limit = sz < 512 ? sz : 512;
    for (int i = 0; i + 4 < limit; i++) {
        /* AVS/AVS+ sequence header 00 00 01 B0 — most distinctive */
        if (d[i] == 0x00 && d[i + 1] == 0x00 && d[i + 2] == 0x01 && d[i + 3] == 0xB0)
            return AV_CODEC_ID_CAVS;

        /* Annex-B 4-byte start: H.264 / HEVC */
        if (i + 5 <= limit &&
            d[i] == 0x00 && d[i + 1] == 0x00 && d[i + 2] == 0x00 && d[i + 3] == 0x01) {
            uint8_t nal = d[i + 4] & 0x1F;
            if (nal == 1 || nal == 5 || nal == 7 || nal == 8 || nal == 9)
                return AV_CODEC_ID_H264;
            uint8_t h = (uint8_t)((d[i + 4] >> 1) & 0x3F);
            if (h == 19 || h == 20 || h == 32 || h == 33 || h == 34)
                return AV_CODEC_ID_HEVC;
        }

        /* 3-byte start + low NAL (avoid MPEG system codes 0xB0–0xB8) */
        if (d[i] == 0x00 && d[i + 1] == 0x00 && d[i + 2] == 0x01 && d[i + 3] < 0x80) {
            uint8_t nal = d[i + 3] & 0x1F;
            if (nal == 1 || nal == 5 || nal == 7 || nal == 8 || nal == 9)
                return AV_CODEC_ID_H264;
        }

        /* MPEG-2 sequence header (only if not already claimed as AVS via B0) */
        if (d[i] == 0x00 && d[i + 1] == 0x00 && d[i + 2] == 0x01 && d[i + 3] == 0xB3)
            return AV_CODEC_ID_MPEG2VIDEO;
    }
    return AV_CODEC_ID_NONE;
}

/** Open the right soft decoder for this stream; never assume cavs. */
static const AVCodec *find_video_decoder(enum AVCodecID cid, uint8_t pmtStreamType) {
    if (cid == AV_CODEC_ID_NONE)
        cid = codec_id_from_stream_type(pmtStreamType);
    if (cid == AV_CODEC_ID_NONE)
        return NULL;
    const AVCodec *vcodec = avcodec_find_decoder(cid);
    if (vcodec) return vcodec;
    /* Alternates some builds expose under different names */
    if (cid == AV_CODEC_ID_CAVS) {
        vcodec = avcodec_find_decoder_by_name("cavs");
        if (!vcodec) vcodec = avcodec_find_decoder_by_name("avs");
    } else if (cid == AV_CODEC_ID_H264) {
        vcodec = avcodec_find_decoder_by_name("h264");
    } else if (cid == AV_CODEC_ID_HEVC) {
        vcodec = avcodec_find_decoder_by_name("hevc");
    }
    return vcodec;
}

/** DTMB often leaves codec_id=NONE; try PMT type, then ES probe, then common codecs. */
static const AVCodec *find_video_decoder_probed(enum AVCodecID cid, uint8_t pmtStreamType,
                                                 const uint8_t *es, int esLen) {
    const AVCodec *vcodec = find_video_decoder(cid, pmtStreamType);
    if (vcodec) return vcodec;
    enum AVCodecID probed = probe_video_codec_from_es(es, esLen);
    vcodec = find_video_decoder(probed, 0);
    if (vcodec) return vcodec;
    /* Last resort for untyped Chinese DTMB ES */
    static const enum AVCodecID kFallbacks[] = {
        AV_CODEC_ID_H264, AV_CODEC_ID_CAVS, AV_CODEC_ID_HEVC, AV_CODEC_ID_MPEG2VIDEO
    };
    for (size_t i = 0; i < sizeof(kFallbacks) / sizeof(kFallbacks[0]); i++) {
        vcodec = find_video_decoder(kFallbacks[i], 0);
        if (vcodec) return vcodec;
    }
    return NULL;
}

/** Find MPEG-TS sync: prefer ≥2 consecutive 0x47 @ 188 spacing. */
static int find_ts_sync(const uint8_t *data, int len) {
    int best = -1;
    for (int i = 0; i + 188 <= len; i++) {
        if (data[i] != 0x47)
            continue;
        int hits = 1;
        if (i + 376 <= len && data[i + 188] == 0x47)
            hits++;
        if (i + 564 <= len && data[i + 376] == 0x47)
            hits++;
        if (hits >= 2)
            return i;
        if (best < 0 && hits >= 1)
            best = i;
    }
    return best;
}

/*
 * Align USB bytes to 188-byte TS for FFmpeg.
 * CRITICAL: must not silently drop the tail of a large USB read — that was
 * discarding ~75% of each 16KB read (tmp was only 4KB), starving demux
 * (USB MB/s high, demux包≈0, resync exploding).
 */
static int copy_aligned_ts(AVIOOpaque *o, uint8_t *out, int outSize,
                           const uint8_t *in, int inLen) {
    enum { kTmpMax = 16384 + 188 * 8 };
    uint8_t tmp[kTmpMax];
    int tmpLen = 0;
    int inOff = 0;

    if (o->carryLen > 0) {
        int c = o->carryLen;
        if (c > (int)sizeof(tmp))
            c = (int)sizeof(tmp);
        memcpy(tmp, o->carry, (size_t)c);
        tmpLen = c;
        o->carryLen = 0;
    }
    if (inLen > 0) {
        int room = (int)sizeof(tmp) - tmpLen;
        int n = inLen < room ? inLen : room;
        if (n > 0) {
            memcpy(tmp + tmpLen, in, (size_t)n);
            tmpLen += n;
            inOff = n;
        }
    }
    if (tmpLen <= 0)
        return 0;

    int sync = find_ts_sync(tmp, tmpLen);
    if (sync < 0) {
        int keep = tmpLen < 187 ? tmpLen : 187;
        memcpy(o->carry, tmp + tmpLen - keep, (size_t)keep);
        o->carryLen = keep;
        /* Preserve unread USB tail for next call */
        if (inOff < inLen) {
            int tail = inLen - inOff;
            int room = (int)sizeof(o->carry) - o->carryLen;
            if (tail > room) tail = room;
            if (tail > 0) {
                memcpy(o->carry + o->carryLen, in + inOff, (size_t)tail);
                o->carryLen += tail;
            }
        }
        return 0;
    }
    /* Count only ≥1 lost packet of phase error; sub-188 is normal USB
     * buffer alignment and was inflating mosaic "demux" verdicts. */
    if (sync >= 188)
        o->totalResyncs++;

    int usable = tmpLen - sync;
    int packets = usable / 188;
    int emit = packets * 188;
    if (emit <= 0) {
        int keep = usable < (int)sizeof(o->carry) ? usable : (int)sizeof(o->carry);
        memcpy(o->carry, tmp + sync, (size_t)keep);
        o->carryLen = keep;
        if (inOff < inLen) {
            int tail = inLen - inOff;
            int room = (int)sizeof(o->carry) - o->carryLen;
            if (tail > room) tail = room;
            if (tail > 0) {
                memcpy(o->carry + o->carryLen, in + inOff, (size_t)tail);
                o->carryLen += tail;
            }
        }
        return 0;
    }
    if (emit > outSize)
        emit = (outSize / 188) * 188;
    if (emit <= 0)
        return 0;

    int outLen = 0;
    for (int off = 0; off + 188 <= emit; off += 188) {
        const uint8_t *pkt = tmp + sync + off;
        uint16_t pid = (uint16_t)(((pkt[1] & 0x1F) << 8) | pkt[2]);
        if (!avio_pid_allowed(o, pid)) {
            o->bytesDroppedFilter += 188;
            continue;
        }
        if (outLen + 188 > outSize)
            break;
        memcpy(out + outLen, pkt, 188);
        outLen += 188;
    }

    /* Remainder of aligned window + any USB bytes that did not fit in tmp */
    int remain = usable - emit;
    o->carryLen = 0;
    if (remain > 0) {
        int keep = remain < (int)sizeof(o->carry) ? remain : (int)sizeof(o->carry);
        memcpy(o->carry, tmp + sync + emit, (size_t)keep);
        o->carryLen = keep;
    }
    if (inOff < inLen) {
        int tail = inLen - inOff;
        int room = (int)sizeof(o->carry) - o->carryLen;
        if (tail > room) {
            /* Drop oldest aligned leftover to keep newer USB bytes (continuity) */
            int need = tail - room;
            if (need > o->carryLen) need = o->carryLen;
            if (need > 0) {
                memmove(o->carry, o->carry + need, (size_t)(o->carryLen - need));
                o->carryLen -= need;
                room += need;
            }
            if (tail > room) tail = room;
        }
        if (tail > 0) {
            memcpy(o->carry + o->carryLen, in + inOff, (size_t)tail);
            o->carryLen += tail;
        }
    }
    return outLen;
}

static int avio_read_packet(void *opaque, uint8_t *buf, int buf_size) {
    AVIOOpaque *o = opaque;
    if (!o || !o->mgr)
        return AVERROR(EIO);
    if (playback_should_abort(o))
        return AVERROR_EOF;

    /* Prefer returning previously aligned leftovers first */
    if (o->carryLen >= 188) {
        int emit = copy_aligned_ts(o, buf, buf_size, NULL, 0);
        if (emit > 0)
            return emit;
    }

    /* Larger reads keep FX2 bulk FIFO draining; tiny reads + pauses stall the pipe. */
    uint8_t raw[16384];
    int attempt = 0;
    int probing = o->probePhase;
    int maxRetries = probing ? 8 : kAVIOMaxRetries;
    uint32_t timeoutMs = probing ? 400 : (uint32_t)kAVIOTimeoutMs;
    while (attempt < maxRetries) {
        if (playback_should_abort(o))
            return AVERROR_EOF;

        int n = [o->mgr readTS:raw length:sizeof(raw) timeoutMs:timeoutMs];
        if (n > 0) {
            o->consecutiveIOErrors = 0;
            o->bytesFromUSB += (uint64_t)n;
            /* Tap raw USB for SDT — before PID filter / demux consume. */
            psi_ring_append(o, raw, n);
            int emit = copy_aligned_ts(o, buf, buf_size, raw, n);
            if (emit > 0) {
                o->bytesToDemux += (uint64_t)emit;
                return emit;
            }
            /* got data but no full packet yet — try again */
            attempt++;
            continue;
        }
        if (n == 0) {
            /* timeout / no data: soft error for live USB */
            o->usbTimeouts++;
            attempt++;
            usleep(2000);
            continue;
        }
        /* n < 0 hardware/IO error */
        o->consecutiveIOErrors++;
        o->usbIOErrors++;
        attempt++;
        usleep(5000 * (unsigned)attempt);
    }

    /*
     * Probe phase: prefer EAGAIN while deadline remains so FFmpeg keeps
     * polling (continuous bulk reads). EOF only when deadline/abort hits —
     * early EOF stopped the pipe and RF often dropped right after.
     */
    if (probing) {
        if (playback_should_abort(o))
            return AVERROR_EOF;
        return AVERROR(EAGAIN);
    }

    /* Keep demuxer alive under weak signal: EAGAIN rather than fatal EIO */
    if (o->consecutiveIOErrors < 20)
        return AVERROR(EAGAIN);
    return AVERROR(EIO);
}

#pragma mark - Status / audio

- (void)emitLog:(NSString *)msg level:(DTVLogLevel)level {
    if (msg.length == 0) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([self.delegate respondsToSelector:@selector(player:didAppendLog:level:)]) {
            [self.delegate player:self didAppendLog:msg level:level];
        }
    });
}

- (void)emitDevLog:(NSString *)msg {
    [self emitLog:msg level:DTVLogLevelDeveloper];
}

- (void)emitUserLog:(NSString *)msg {
    [self emitLog:msg level:DTVLogLevelUser];
}

- (void)emitStatus:(NSString *)msg {
    [self emitUserLog:msg];
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([self.delegate respondsToSelector:@selector(player:statusMessage:)]) {
            [self.delegate player:self statusMessage:msg];
        }
    });
}

- (void)emitFail:(NSString *)msg code:(int)code {
    [self emitUserLog:[NSString stringWithFormat:@"错误: %@", msg]];
    NSError *err = [NSError errorWithDomain:@"DTVPlayer" code:code
                                   userInfo:@{NSLocalizedDescriptionKey: msg}];
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([self.delegate respondsToSelector:@selector(player:didFail:)]) {
            [self.delegate player:self didFail:err];
        }
    });
}

- (void)setupAudioQueueRate:(int)rate channels:(int)channels {
    if (_audioQueue) {
        AudioQueueStop(_audioQueue, true);
        AudioQueueDispose(_audioQueue, true);
        _audioQueue = NULL;
    }
    [_pcmLock lock];
    [_pcmQueue removeAllObjects];
    [_pcmLock unlock];
    _audioSampleRate = rate;
    _audioChannels = channels;

    AudioStreamBasicDescription desc = {0};
    desc.mSampleRate = rate;
    desc.mFormatID = kAudioFormatLinearPCM;
    desc.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked;
    desc.mBitsPerChannel = 16;
    desc.mChannelsPerFrame = (UInt32)channels;
    desc.mBytesPerFrame = (UInt32)(2 * channels);
    desc.mFramesPerPacket = 1;
    desc.mBytesPerPacket = desc.mBytesPerFrame;

    OSStatus st = AudioQueueNewOutput(&desc, audioQueueCallback, (__bridge void *)self,
                                      NULL, kCFRunLoopCommonModes, 0, &_audioQueue);
    if (st != noErr) {
        [self emitStatus:[NSString stringWithFormat:@"AudioQueue 创建失败: %d", (int)st]];
        return;
    }
    UInt32 bufSize = 4096 * (UInt32)channels;
    for (int i = 0; i < 4; i++) {
        AudioQueueBufferRef b = NULL;
        AudioQueueAllocateBuffer(_audioQueue, bufSize, &b);
        memset(b->mAudioData, 0, b->mAudioDataBytesCapacity);
        b->mAudioDataByteSize = bufSize / 4;
        AudioQueueEnqueueBuffer(_audioQueue, b, 0, NULL);
    }
    AudioQueueStart(_audioQueue, NULL);
}

static void audioQueueCallback(void *user, AudioQueueRef q, AudioQueueBufferRef buf) {
    TSPlayer *selfRef = (__bridge TSPlayer *)user;
    NSData *pcm = nil;
    [selfRef->_pcmLock lock];
    if (selfRef->_pcmQueue.count > 0) {
        pcm = selfRef->_pcmQueue.firstObject;
        [selfRef->_pcmQueue removeObjectAtIndex:0];
    }
    [selfRef->_pcmLock unlock];

    if (pcm.length > 0 && pcm.length <= buf->mAudioDataBytesCapacity) {
        memcpy(buf->mAudioData, pcm.bytes, pcm.length);
        buf->mAudioDataByteSize = (UInt32)pcm.length;
    } else {
        memset(buf->mAudioData, 0, buf->mAudioDataBytesCapacity);
        buf->mAudioDataByteSize = buf->mAudioDataBytesCapacity / 8;
    }
    AudioQueueEnqueueBuffer(q, buf, 0, NULL);
}

- (void)enqueuePCM:(const uint8_t *)data size:(int)size {
    if (!_audioQueue || size <= 0) return;
    NSData *pcm = [NSData dataWithBytes:data length:(NSUInteger)size];
    [_pcmLock lock];
    /* Drop oldest under backlog to avoid latency blow-up when BER causes bursty decode */
    while (_pcmQueue.count > 48)
        [_pcmQueue removeObjectAtIndex:0];
    [_pcmQueue addObject:pcm];
    [_pcmLock unlock];
}

- (void)teardownAudio {
    if (_audioQueue) {
        AudioQueueStop(_audioQueue, true);
        AudioQueueDispose(_audioQueue, true);
        _audioQueue = NULL;
    }
    if (_swr) {
        swr_free(&_swr);
        _swr = NULL;
    }
    [_pcmLock lock];
    [_pcmQueue removeAllObjects];
    [_pcmLock unlock];
}

#pragma mark - Public

- (void)beginPlaybackSession:(Channel *)channel {
    self.stopRequested = NO;
    _stopFlag = 0;
    self.currentChannel = channel;
    self.playing = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([self.delegate respondsToSelector:@selector(player:didChangePlaying:)]) {
            [self.delegate player:self didChangePlaying:YES];
        }
    });
}

- (void)endPlaybackSession {
    self.playing = NO;
    self.playbackDeadline = 0;
    self.skipTune = NO;
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([self.delegate respondsToSelector:@selector(player:didChangePlaying:)]) {
            [self.delegate player:self didChangePlaying:NO];
        }
    });
}

- (void)playChannel:(Channel *)channel {
    [self stop];
    self.abortRequested = NO;
    self.playbackDeadline = 0;
    self.skipTune = NO;
    [self beginPlaybackSession:channel];

    Channel *ch = [channel copy];
    dispatch_async(self.playQueue, ^{
        [self runPlaybackForChannel:ch];
        [self endPlaybackSession];
    });
}

- (void)previewChannel:(Channel *)channel
              duration:(NSTimeInterval)seconds
          alreadyTuned:(BOOL)alreadyTuned {
    /* Soft-stop any prior session without clearing the last video frame. */
    self.stopRequested = YES;
    _stopFlag = 1;
    dispatch_sync(self.playQueue, ^{});

    if (self.abortRequested) {
        self.abortRequested = NO;
        return;
    }

    self.playbackDeadline = (seconds > 0) ? (CFAbsoluteTimeGetCurrent() + seconds) : 0;
    self.skipTune = alreadyTuned;
    [self beginPlaybackSession:channel];

    Channel *ch = [channel copy];
    NSTimeInterval dur = seconds;
    dispatch_sync(self.playQueue, ^{
        if (self.abortRequested) return;
        if (dur > 0)
            self.playbackDeadline = CFAbsoluteTimeGetCurrent() + dur;
        [self runPlaybackForChannel:ch];
    });
    [self endPlaybackSession];
}

- (void)requestStop {
    self.abortRequested = YES;
    self.stopRequested = YES;
    _stopFlag = 1;
}

- (void)stop {
    [self requestStop];
    dispatch_sync(self.playQueue, ^{});
    self.abortRequested = NO;
    [self.videoView clearFrame];
}

#pragma mark - Decode helpers

- (void)configureCodecForResilience:(AVCodecContext *)ctx {
    if (!ctx) return;
    /* Show frames even if damaged; ignore many bitstream errors */
    ctx->flags |= AV_CODEC_FLAG_OUTPUT_CORRUPT;
    ctx->flags2 |= AV_CODEC_FLAG2_SHOW_ALL;
    ctx->err_recognition = 0; /* do not explode on bitstream errors */

    BOOL noThread = YES;
    if (ctx->codec) {
        unsigned cap = (unsigned)ctx->codec->capabilities;
        if ((cap & AV_CODEC_CAP_FRAME_THREADS) || (cap & AV_CODEC_CAP_SLICE_THREADS))
            noThread = NO;
    }
    /* cavs/avs advertise "Threading capabilities: none" — thread_count>1 yields
       silent no-output (packets accepted, never a frame). */
    if (noThread || ctx->codec_id == AV_CODEC_ID_CAVS
#ifdef AV_CODEC_ID_AVS
        || ctx->codec_id == AV_CODEC_ID_AVS
#endif
        ) {
        ctx->thread_count = 1;
        ctx->thread_type = 0;
        ctx->skip_loop_filter = AVDISCARD_DEFAULT;
    } else {
        ctx->thread_count = 2;
        ctx->skip_loop_filter = AVDISCARD_NONKEY;
    }
    ctx->skip_frame = AVDISCARD_DEFAULT;
    ctx->skip_idct = AVDISCARD_DEFAULT;
}

- (BOOL)presentVideoFrame:(AVFrame *)frame
                      sws:(struct SwsContext **)swsIO
                   rgbBuf:(uint8_t **)rgbBufIO
                  rgbSize:(int *)rgbSizeIO {
    if (frame->width <= 0 || frame->height <= 0 || !frame->data[0])
        return NO;
    if (frame->format < 0 || frame->format == AV_PIX_FMT_NONE)
        return NO;

    struct SwsContext *sws = *swsIO;
    int needRGB = av_image_get_buffer_size(AV_PIX_FMT_RGB24, frame->width, frame->height, 1);
    enum AVPixelFormat srcFmt = (enum AVPixelFormat)frame->format;
    if (!sws || needRGB != *rgbSizeIO) {
        if (sws) {
            sws_freeContext(sws);
            *swsIO = NULL;
        }
        if (*rgbBufIO) {
            av_free(*rgbBufIO);
            *rgbBufIO = NULL;
        }
        sws = sws_getContext(frame->width, frame->height, srcFmt,
                             frame->width, frame->height, AV_PIX_FMT_RGB24,
                             SWS_BILINEAR, NULL, NULL, NULL);
        if (!sws) {
            [self emitDevLog:[NSString stringWithFormat:
                              @"sws_getContext failed %dx%d fmt=%d",
                              frame->width, frame->height, (int)srcFmt]];
            return NO;
        }
        *swsIO = sws;
        *rgbSizeIO = needRGB;
        *rgbBufIO = av_malloc((size_t)needRGB);
        [self emitDevLog:[NSString stringWithFormat:
                          @"视频帧就绪 %dx%d pix_fmt=%d",
                          frame->width, frame->height, (int)srcFmt]];
    }
    if (!*swsIO || !*rgbBufIO) return NO;

    uint8_t *dst[4] = { *rgbBufIO, NULL, NULL, NULL };
    int dstStride[4] = { frame->width * 3, 0, 0, 0 };
    int scaled = sws_scale(*swsIO, (const uint8_t * const *)frame->data, frame->linesize,
                           0, frame->height, dst, dstStride);
    if (scaled <= 0) return NO;

    NSData *rgb = [NSData dataWithBytes:*rgbBufIO length:(NSUInteger)(*rgbSizeIO)];
    /* Preserve original display aspect (pixel size × sample_aspect_ratio). */
    AVRational sar = frame->sample_aspect_ratio;
    if (sar.num <= 0 || sar.den <= 0)
        sar = (AVRational){1, 1};
    CGFloat dispW = (CGFloat)frame->width * (CGFloat)sar.num / (CGFloat)sar.den;
    CGFloat dispH = (CGFloat)frame->height;
    if (dispW < 1) dispW = (CGFloat)frame->width;
    [self.videoView displayRGBFrame:rgb
                              width:frame->width
                             height:frame->height
                       displayWidth:dispW
                      displayHeight:dispH];
    return YES;
}

/** Per-second / cumulative counters to separate demux damage from decode damage. */
typedef struct {
    uint64_t vPktIn;          /* video packets fed to decoder */
    uint64_t vPktCorrupt;     /* AV_PKT_FLAG_CORRUPT */
    uint64_t vPktKey;         /* AV_PKT_FLAG_KEY */
    uint64_t vBytes;          /* sum of video pkt sizes */
    uint64_t avsB0;           /* sequence header */
    uint64_t avsB3;           /* I picture */
    uint64_t avsB6;           /* P/B picture */
    uint64_t ptsJump;         /* |ΔPTS| > 1s (90kHz) */
    int64_t  lastPts;         /* last video PTS or AV_NOPTS_VALUE */
    uint64_t sendOk;
    uint64_t sendFail;        /* send_packet hard errors */
    uint64_t sendEagainGiveup;
    uint64_t recvFail;        /* receive_frame hard errors */
    uint64_t frameOk;         /* presented frames */
    uint64_t frameCorrupt;    /* AV_FRAME_FLAG_CORRUPT presented */
    uint64_t frameErrFlags;   /* decode_error_flags != 0 */
    int      lastSendErr;
    int      lastRecvErr;
} MosaicDiag;

static void mosaic_scan_avs_start_codes(MosaicDiag *d, const uint8_t *data, int size) {
    if (!d || !data || size < 4) return;
    int lim = size < 512 ? size : 512;
    for (int i = 0; i + 3 < lim; i++) {
        if (data[i] != 0x00 || data[i + 1] != 0x00 || data[i + 2] != 0x01)
            continue;
        uint8_t sc = data[i + 3];
        if (sc == 0xB0) d->avsB0++;
        else if (sc == 0xB3) d->avsB3++;
        else if (sc == 0xB6) d->avsB6++;
    }
}

static NSString *mosaic_verdict(const MosaicDiag *d, uint64_t dResync, uint64_t dReadErr,
                                int dFrames) {
    /* Heuristic for the 1Hz line — demux vs decode vs mixed. */
    BOOL demuxBad = (dResync >= 8) || (d->vPktCorrupt > 0 && d->vPktIn > 0 &&
                     d->vPktCorrupt * 10 >= d->vPktIn) || (dReadErr >= 10) ||
                    (d->ptsJump >= 3);
    /* Live join often sees only B6 until the next RAP — not a demux fault. */
    BOOL waitingRap = (d->vPktIn >= 20 && d->vPktKey == 0 && d->avsB0 == 0 &&
                       d->avsB3 == 0 && dFrames == 0);
    BOOL decodeBad = (d->sendFail + d->recvFail >= 3) ||
                     (d->frameOk > 0 && d->frameCorrupt * 4 >= d->frameOk) ||
                     (d->frameOk > 0 && d->frameErrFlags * 4 >= d->frameOk) ||
                     (d->vPktIn >= 25 && dFrames == 0 && d->sendOk > 0 && !waitingRap);
    if (demuxBad && decodeBad) return @"混合(demux+decode)";
    if (demuxBad) return @"偏demux(丢包/resync)";
    if (waitingRap) return @"等待关键帧/序列头";
    if (decodeBad) return @"偏decode(送包/坏帧)";
    if (d->frameOk > 0 && d->frameCorrupt == 0 && d->vPktCorrupt == 0 && dResync < 3)
        return @"链路尚可(马赛克或来自码流/弱信号)";
    return @"观察中";
}

/** AVS/AVS+ random-access: sequence header B0 or I-picture B3. */
static BOOL avs_es_has_rap(const uint8_t *data, int size) {
    if (!data || size < 4) return NO;
    int lim = size < 256 ? size : 256;
    for (int i = 0; i + 3 < lim; i++) {
        if (data[i] == 0x00 && data[i + 1] == 0x00 && data[i + 2] == 0x01 &&
            (data[i + 3] == 0xB0 || data[i + 3] == 0xB3))
            return YES;
    }
    return NO;
}

- (int)drainVideoFrames:(AVCodecContext *)vctx
                  frame:(AVFrame *)frame
                    sws:(struct SwsContext **)swsIO
                 rgbBuf:(uint8_t **)rgbBufIO
                rgbSize:(int *)rgbSizeIO
           decodeErrors:(int *)decodeErrors
                  diag:(MosaicDiag *)diag {
    int gotCount = 0;
    while (1) {
        int rret = avcodec_receive_frame(vctx, frame);
        if (rret == AVERROR(EAGAIN) || rret == AVERROR_EOF)
            break;
        if (rret < 0) {
            (*decodeErrors)++;
            if (diag) {
                diag->recvFail++;
                diag->lastRecvErr = rret;
            }
            break;
        }
        BOOL corrupt = (frame->flags & AV_FRAME_FLAG_CORRUPT) != 0;
        BOOL errFlags = frame->decode_error_flags != 0;
        if (diag) {
            if (corrupt) diag->frameCorrupt++;
            if (errFlags) diag->frameErrFlags++;
        }
        if ([self presentVideoFrame:frame sws:swsIO rgbBuf:rgbBufIO rgbSize:rgbSizeIO]) {
            gotCount++;
            if (diag) diag->frameOk++;
            *decodeErrors = 0;
        }
    }
    return gotCount;
}

- (BOOL)decodeVideoPacket:(AVPacket *)pkt
                    vctx:(AVCodecContext *)vctx
                   frame:(AVFrame *)frame
                     sws:(struct SwsContext **)swsIO
                  rgbBuf:(uint8_t **)rgbBufIO
                 rgbSize:(int *)rgbSizeIO
            decodeErrors:(int *)decodeErrors
                    diag:(MosaicDiag *)diag {
    /* Correct send/receive: on EAGAIN, drain output first then retry send.
       Dropping the packet here was a common cause of cavs "demux OK, 0 frames". */
    int got = 0;
    for (int attempt = 0; attempt < 4; attempt++) {
        int sret = avcodec_send_packet(vctx, pkt);
        if (sret == 0) {
            if (diag) diag->sendOk++;
            got += [self drainVideoFrames:vctx frame:frame sws:swsIO
                                   rgbBuf:rgbBufIO rgbSize:rgbSizeIO
                              decodeErrors:decodeErrors diag:diag];
            return got > 0;
        }
        if (sret == AVERROR(EAGAIN)) {
            int drained = [self drainVideoFrames:vctx frame:frame sws:swsIO
                                          rgbBuf:rgbBufIO rgbSize:rgbSizeIO
                                     decodeErrors:decodeErrors diag:diag];
            got += drained;
            if (drained == 0) {
                if (diag) diag->sendEagainGiveup++;
                break;
            }
            continue; /* retry send with same packet */
        }
        if (sret == AVERROR_EOF)
            break;
        (*decodeErrors)++;
        if (diag) {
            diag->sendFail++;
            diag->lastSendErr = sret;
        }
        if ((*decodeErrors % kDecoderFlushEveryNErrors) == 0)
            avcodec_flush_buffers(vctx);
        break;
    }
    return got > 0;
}

- (void)decodeAudioPacket:(AVPacket *)pkt
                    actx:(AVCodecContext *)actx
                  aframe:(AVFrame *)aframe
            decodeErrors:(int *)decodeErrors {
    if (!actx || !_swr) return;
    int sret = avcodec_send_packet(actx, pkt);
    if (sret < 0) {
        if (sret != AVERROR(EAGAIN) && sret != AVERROR_EOF) {
            (*decodeErrors)++;
            if ((*decodeErrors % kDecoderFlushEveryNErrors) == 0)
                avcodec_flush_buffers(actx);
        }
        return;
    }
    while (1) {
        int rret = avcodec_receive_frame(actx, aframe);
        if (rret == AVERROR(EAGAIN) || rret == AVERROR_EOF)
            break;
        if (rret < 0) {
            (*decodeErrors)++;
            break;
        }
        uint8_t *outBuf = NULL;
        int outSamples = (int)av_rescale_rnd(swr_get_delay(_swr, actx->sample_rate) + aframe->nb_samples,
                                             _audioSampleRate, actx->sample_rate, AV_ROUND_UP);
        if (outSamples <= 0)
            continue;
        int outLinesize = 0;
        if (av_samples_alloc(&outBuf, &outLinesize, _audioChannels, outSamples, AV_SAMPLE_FMT_S16, 0) < 0)
            continue;
        int converted = swr_convert(_swr, &outBuf, outSamples,
                                    (const uint8_t **)aframe->data, aframe->nb_samples);
        if (converted > 0) {
            int bytes = converted * _audioChannels * 2;
            [self enqueuePCM:outBuf size:bytes];
        }
        av_freep(&outBuf);
    }
}

#pragma mark - Playback

- (void)runPlaybackForChannel:(Channel *)channel {
    NSString *channelTag = [NSString stringWithFormat:@"%@ @ %@",
                            channel.name ?: @"频道", channel.frequencyMHzString];
    BOOL preview = (self.playbackDeadline > 0);
    BOOL skipTune = self.skipTune;
    NSMutableArray<NSNumber *> *videoCandidates = [NSMutableArray array];
    NSMutableDictionary<NSNumber *, NSNumber *> *candPkts = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSNumber *, NSNumber *> *candBytes = [NSMutableDictionary dictionary];
    NSError *err = nil;
    if (![self.deviceManager ensureReady:&err]) {
        [self emitFail:err.localizedDescription ?: @"设备未就绪" code:1];
        return;
    }

    if (!skipTune) {
        [self emitStatus:[NSString stringWithFormat:@"调谐 %@ …", channel.frequencyMHzString]];
        uint32_t bw = channel.bandwidthHz ?: 8000000;
        /* Drain stale USB before retune — leftover bulk traffic after a hung demux
         * (macOS 12 log: demux包=0 while USB tens of MB) otherwise blocks CA lock. */
        {
            uint8_t sink[8192];
            for (int i = 0; i < 6; i++) {
                int n = [self.deviceManager readTS:sink length:sizeof(sink) timeoutMs:80];
                if (n <= 0) break;
            }
            usleep(150000);
        }
        int trc = [self.deviceManager tuneFrequencyHz:channel.frequencyHz bandwidthHz:bw];
        for (int attempt = 0; trc != 0 && attempt < 2; attempt++) {
            [self emitDevLog:[NSString stringWithFormat:@"tune rc=%d (%s), retry %d…",
                              trc, dcdtv330_strerror(trc), attempt + 1]];
            uint8_t sink[8192];
            for (int i = 0; i < 4; i++)
                (void)[self.deviceManager readTS:sink length:sizeof(sink) timeoutMs:100];
            usleep(500000 + (unsigned)attempt * 300000);
            trc = [self.deviceManager tuneFrequencyHz:channel.frequencyHz bandwidthHz:bw];
        }
        if (trc != 0) {
            /* If RF still reports lock, continue into demux instead of hard-failing. */
            BOOL lockedSoft = NO;
            dcdtv330_status st0 = {0};
            if ([self.deviceManager readStatus:&st0] && st0.lock)
                lockedSoft = YES;
            if (!lockedSoft) {
                [self emitFail:[NSString stringWithFormat:@"调谐失败: %s", dcdtv330_strerror(trc)]
                          code:trc];
                return;
            }
            [self emitStatus:@"调谐 TS 探测偏弱，但已锁定 — 继续尝试播放…"];
            [self emitDevLog:[NSString stringWithFormat:@"tune soft-continue after %s",
                              dcdtv330_strerror(trc)]];
        }

        BOOL locked = NO;
        for (int i = 0; i < 40 && !self.stopRequested; i++) {
            dcdtv330_status st = {0};
            if ([self.deviceManager readStatus:&st] && st.lock) {
                locked = YES;
                break;
            }
            usleep(100000);
        }
        if (!locked) {
            [self emitStatus:@"信号偏弱/未锁定，进入容错播放模式"];
        } else {
            [self emitStatus:@"已锁定，FFmpeg 容错软解码启动…"];
        }
    } else {
        [self emitStatus:[NSString stringWithFormat:
                          @"搜台预览 %@（约 %.0f 秒）…", channelTag,
                          MAX(1.0, self.playbackDeadline - CFAbsoluteTimeGetCurrent())]];
    }

    if (self.stopRequested) return;
    /* Preview of programs with no known ES is useless and often hangs demux probe */
    if (preview && channel.videoPid == 0 && channel.audioPid == 0) {
        [self emitUserLog:[NSString stringWithFormat:@"跳过预览 %@（尚无音视频 PID）", channelTag]];
        return;
    }

    /* Let TS settle after tune before FFmpeg hammers the bulk pipe. */
    if (!skipTune) {
        usleep(250000);
        uint8_t flush[16384];
        int got = 0;
        for (int i = 0; i < 12 && !self.stopRequested; i++) {
            int n = [self.deviceManager readTS:flush length:sizeof(flush) timeoutMs:200];
            if (n > 0) got += n;
        }
        dcdtv330_status stSettle = {0};
        BOOL stillLocked = [self.deviceManager readStatus:&stSettle] && stSettle.lock;
        [self emitDevLog:[NSString stringWithFormat:
                          @"开播前排空 %d B，RF %@ SNR %u",
                          got, stillLocked ? @"锁定" : @"未锁", stSettle.snr]];
        if (!stillLocked && !preview) {
            [self emitStatus:@"开播前失锁，重新调谐…"];
            int trc2 = [self.deviceManager tuneFrequencyHz:channel.frequencyHz
                                            bandwidthHz:channel.bandwidthHz ?: 8000000];
            if (trc2 != 0) {
                [self emitFail:[NSString stringWithFormat:@"重新调谐失败: %s",
                                dcdtv330_strerror(trc2)] code:trc2];
                return;
            }
            usleep(200000);
        }
    }

    /* Re-parse PMT only when video PID unknown or legacy PCR bug (vPID=8000). */
    uint16_t resolvedVideoPid = channel.videoPid;
    uint16_t resolvedAudioPid = channel.audioPid;
    uint16_t pmtPid = channel.pmtPid;
    uint8_t resolvedVideoStreamType = 0; /* MPEG-TS stream_type; drives decoder choice */
    /* Radio / audio-only: never latch onto another program's video on the same mux. */
    BOOL audioOnly = channel.isRadio;
    if (resolvedVideoPid == 8000) {
        [self emitDevLog:[NSString stringWithFormat:
                          @"忽略旧版错误 vPID=8000（PCR 误存），将从 PMT 重解析 SID=%u",
                          channel.serviceId]];
        resolvedVideoPid = 0;
    }
    if (audioOnly) {
        resolvedVideoPid = 0;
        [self emitDevLog:[NSString stringWithFormat:
                          @"广播/纯音频节目 SID=%u A=%u — 禁用视频选流",
                          channel.serviceId, resolvedAudioPid]];
        dispatch_async(dispatch_get_main_queue(), ^{
            [self.videoView clearFrame];
        });
    }
    if (!preview && !audioOnly && resolvedVideoPid == 0 && pmtPid > 0) {
        NSMutableData *sample = [NSMutableData dataWithCapacity:1024 * 1024];
        uint8_t chunk[32768];
        for (int i = 0; i < 40 && !self.stopRequested; i++) {
            int n = [self.deviceManager readTS:chunk length:sizeof(chunk) timeoutMs:200];
            if (n > 0) [sample appendBytes:chunk length:(NSUInteger)n];
            if (sample.length >= 512 * 1024) break;
        }
        if (channel.serviceId > 0) {
            uint16_t fromPat = [TSPATParser pmtPidFromTS:sample programNumber:channel.serviceId];
            if (fromPat > 0) {
                if (fromPat != pmtPid)
                    [self emitDevLog:[NSString stringWithFormat:
                                      @"PAT 校正 PMT PID %u → %u (SID=%u)",
                                      pmtPid, fromPat, channel.serviceId]];
                pmtPid = fromPat;
            }
        }
        [self emitDevLog:[TSPATParser diagnosePidInTS:sample pid:pmtPid]];
        NSData *pmt = (pmtPid > 0) ? [TSPATParser pmtSectionFromTS:sample pmtPid:pmtPid] : nil;
        if (pmt) {
            uint16_t v = 0, a = 0, pcr = 0;
            uint8_t vst = 0;
            [TSPATParser parsePMT:pmt videoPid:&v audioPid:&a pcrPid:&pcr videoStreamType:&vst];
            [self emitDevLog:[TSPATParser describePMT:pmt]];
            if (a > 0) resolvedAudioPid = a;
            if (v > 0) {
                resolvedVideoPid = v;
                resolvedVideoStreamType = vst;
            } else if (a > 0) {
                /* PMT confirms audio-only — treat as radio for this session */
                audioOnly = YES;
                resolvedVideoPid = 0;
                [self emitDevLog:@"PMT 无视频 ES，按广播模式播放（不抢同频电视画面）"];
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self.videoView clearFrame];
                });
            }
            [self emitDevLog:[NSString stringWithFormat:
                              @"PMT重解析 → V=%u A=%u type=0x%02x%@",
                              v, a, vst, audioOnly ? @" [广播]" : @""]];
        } else {
            [self emitDevLog:[NSString stringWithFormat:
                              @"PMT重解析失败（pid=%u，采样 %lu B），继续用已存 PID 打开",
                              pmtPid, (unsigned long)sample.length]];
        }
        /* Drain a little so open sees fresh locked TS */
        uint8_t sink[8192];
        for (int i = 0; i < 4; i++)
            (void)[self.deviceManager readTS:sink length:sizeof(sink) timeoutMs:50];
    }

    AVIOOpaque opaque;
    memset(&opaque, 0, sizeof(opaque));
    opaque.mgr = self.deviceManager;
    opaque.stopFlag = &_stopFlag;
    /*
     * Known V/A PIDs: short probe. Long open+analyze used to stop bulk reads
     * (EOF) and the stick would drop RF lock → USB 0.
     */
    BOOL needDeepProbe = (!preview && !audioOnly && resolvedVideoPid == 0);
    CFAbsoluteTime probeSeconds = preview ? 2.0 : (needDeepProbe ? 4.0 : 2.5);
    opaque.deadline = CFAbsoluteTimeGetCurrent() + probeSeconds;
    opaque.probePhase = 1;
    /* Do NOT PID-filter at AVIO: dropping 90%+ of the mux starves demux and can
       stall the USB bulk pipe (USB rate → 0). Selection is done via AVDISCARD. */
    opaque.filterEnable = 0;
    /* Live SDT recovery — keep ~1.5s of TS at ~2MB/s for sparse SDT. */
    if (!preview) {
        opaque.psiCap = 1536 * 1024;
        opaque.psiRing = (uint8_t *)malloc((size_t)opaque.psiCap);
        opaque.psiLen = 0;
        if (!opaque.psiRing)
            opaque.psiCap = 0;
    }

    /* Larger AVIO buffer helps absorb USB jitter under weak signal */
    uint8_t *iobuf = av_malloc(188 * 128);
    if (!iobuf) {
        free(opaque.psiRing);
        opaque.psiRing = NULL;
        return;
    }

    AVIOContext *avio = avio_alloc_context(iobuf, 188 * 128, 0, &opaque, avio_read_packet, NULL, NULL);
    if (!avio) {
        av_free(iobuf);
        return;
    }

    AVFormatContext *fmt = avformat_alloc_context();
    fmt->pb = avio;
    fmt->flags |= AVFMT_FLAG_CUSTOM_IO;
    fmt->interrupt_callback.callback = avio_interrupt_cb;
    fmt->interrupt_callback.opaque = &opaque;
    /* Keep a little buffering for live TS with errors; still relatively low latency */
    fmt->flags &= ~(unsigned)AVFMT_FLAG_NOBUFFER;
    fmt->flags |= AVFMT_FLAG_IGNDTS;
    fmt->probesize = preview ? (256 * 1024)
                             : (needDeepProbe ? (1536 * 1024) : (512 * 1024));
    fmt->max_analyze_duration = preview ? (AV_TIME_BASE / 2)
                                        : (needDeepProbe ? (3 * AV_TIME_BASE) : (AV_TIME_BASE));
    fmt->fps_probe_size = preview ? 5 : (needDeepProbe ? 12 : 6);

    AVDictionary *opts = NULL;
    /* discardcorrupt: drop bad packets; genpts: rebuild timestamps after loss */
    av_dict_set(&opts, "fflags", "+discardcorrupt+genpts+igndts", 0);
    av_dict_set(&opts, "err_detect", "ignore_err", 0);
    av_dict_set(&opts, "analyzeduration",
                preview ? "400000" : (needDeepProbe ? "2500000" : "800000"), 0);
    /* Always scan PMTs — needed for AVProgram matching and untyped AVS/H264 ES */
    av_dict_set(&opts, "scan_all_pmts", "1", 0);
    /* Small resync window: on non-seekable USB AVIO, FFmpeg's mpegts_resync can
     * otherwise chew tens of MB without ever returning a packet (demux包=0). */
    av_dict_set(&opts, "resync_size", "1880", 0);

    [self emitStatus:@"正在打开 MPEG-TS…"];
    const AVInputFormat *mpegts = av_find_input_format("mpegts");
    [self emitDevLog:[NSString stringWithFormat:@"avformat_open_input mpegts=%@ probe≤%.1fs probesize=%lld V=%u A=%u",
                      mpegts ? @"yes" : @"NO",
                      probeSeconds, (long long)fmt->probesize,
                      resolvedVideoPid, resolvedAudioPid]];
    /* Explicit mpegts + custom AVIO — do not let FFmpeg treat "mpegts" as a filename */
    int ret = avformat_open_input(&fmt, "dtv://usb", mpegts, &opts);
    av_dict_free(&opts);
    if (ret < 0) {
        char err1[64];
        av_strerror(ret, err1, sizeof(err1));
        [self emitDevLog:[NSString stringWithFormat:@"open_input 首次失败: %s (%d)", err1, ret]];
        int retryN = preview ? 2 : 4;
        [self emitStatus:@"打开 TS 未完成，短时重试…"];
        for (int i = 0; i < retryN && !self.stopRequested; i++) {
            uint8_t sink[8192];
            (void)[self.deviceManager readTS:sink length:sizeof(sink) timeoutMs:200];
            usleep(40000);
        }
        if (self.stopRequested) {
            [self emitUserLog:@"播放已中止（打开 TS）"];
            goto cleanup_avio_only;
        }
        /* Reset AVIO state; keep same custom pb */
        opaque.deadline = CFAbsoluteTimeGetCurrent() + (preview ? 2.0 : 4.0);
        opaque.probePhase = 1;
        opaque.carryLen = 0;
        opaque.consecutiveIOErrors = 0;
        if (fmt->pb) {
            fmt->pb->eof_reached = 0;
            fmt->pb->error = 0;
            fmt->pb->pos = 0;
        }
        opts = NULL;
        av_dict_set(&opts, "fflags", "+discardcorrupt+genpts+igndts", 0);
        av_dict_set(&opts, "err_detect", "ignore_err", 0);
        av_dict_set(&opts, "analyzeduration", preview ? "500000" : "1500000", 0);
        ret = avformat_open_input(&fmt, "dtv://usb", mpegts, &opts);
        av_dict_free(&opts);
        if (ret < 0) {
            char errbuf[128];
            av_strerror(ret, errbuf, sizeof(errbuf));
            if (preview)
                [self emitUserLog:[NSString stringWithFormat:@"预览打开失败: %s", errbuf]];
            else
                [self emitFail:[NSString stringWithFormat:@"打开 TS 失败: %s", errbuf] code:ret];
            goto cleanup_avio_only;
        }
    }

    if (self.stopRequested) {
        [self emitUserLog:@"播放已中止"];
        goto cleanup;
    }

    [self emitStatus:@"正在分析音视频流…"];
    opaque.deadline = CFAbsoluteTimeGetCurrent() +
        (preview ? 1.5 : (needDeepProbe ? 4.0 : 2.0));
    ret = avformat_find_stream_info(fmt, NULL);

    /* End probe phase — live loop may wait on USB without aborting */
    opaque.probePhase = 0;
    opaque.deadline = self.playbackDeadline;
    /* Interrupt during analyze leaves eof stuck — clear so demux can proceed. */
    if (fmt->pb) {
        fmt->pb->eof_reached = 0;
        fmt->pb->error = 0;
    }
    opaque.carryLen = 0;

    {
        int64_t psz = 0;
        if (fmt->priv_data)
            av_opt_get_int(fmt->priv_data, "raw_packet_size", 0, &psz);
        [self emitDevLog:[NSString stringWithFormat:
                          @"find_stream_info rc=%d nb_streams=%u programs=%u raw_packet_size=%lld USB=%llu KB TS=%llu KB",
                          ret, fmt->nb_streams, fmt->nb_programs, (long long)psz,
                          (unsigned long long)(opaque.bytesFromUSB / 1024),
                          (unsigned long long)(opaque.bytesToDemux / 1024)]];
        /* Live USB + wrong FEC/DVHS size → permanent sync loss → demux包=0 */
        if (psz > 0 && psz != 188) {
            [self emitDevLog:[NSString stringWithFormat:
                              @"警告: mpegts 包长=%lld（期望 188），易导致 demux 饿死",
                              (long long)psz]];
        }
    }

    if (ret < 0) {
        if (preview) {
            [self emitUserLog:@"预览：流信息不足，跳过"];
            goto cleanup;
        }
        [self emitStatus:@"流信息分析不完整，继续尝试播放"];
        /* Do not abort — streams may appear after more data */
    } else {
        [self emitStatus:[NSString stringWithFormat:@"流分析完成（%u 路），开始解码…", fmt->nb_streams]];
    }

    /* Probe found nothing but scan already knows V/A PIDs — reopen once with a
     * longer window (macOS 12: programs=0 then demux hung with USB flowing). */
    if (!preview && resolvedVideoPid > 0 &&
        fmt->nb_programs == 0 && fmt->nb_streams == 0 &&
        !self.stopRequested) {
        [self emitStatus:@"未发现节目表，加长探测后重开 TS…"];
        /* CUSTOM_IO: close_input does not free our AVIO — free then rebuild. */
        if (fmt) {
            fmt->pb = NULL;
            avformat_close_input(&fmt);
        }
        if (avio) {
            av_freep(&avio->buffer);
            avio_context_free(&avio);
        }
        iobuf = av_malloc(188 * 128);
        if (!iobuf) return;
        avio = avio_alloc_context(iobuf, 188 * 128, 0, &opaque, avio_read_packet, NULL, NULL);
        if (!avio) { av_free(iobuf); return; }
        fmt = avformat_alloc_context();
        fmt->pb = avio;
        fmt->flags |= AVFMT_FLAG_CUSTOM_IO | AVFMT_FLAG_IGNDTS;
        fmt->interrupt_callback.callback = avio_interrupt_cb;
        fmt->interrupt_callback.opaque = &opaque;
        fmt->probesize = 1536 * 1024;
        fmt->max_analyze_duration = 3 * AV_TIME_BASE;
        fmt->fps_probe_size = 12;
        opaque.carryLen = 0;
        opaque.consecutiveIOErrors = 0;
        opaque.probePhase = 1;
        opaque.deadline = CFAbsoluteTimeGetCurrent() + 4.0;
        {
            uint8_t sink[8192];
            for (int i = 0; i < 8; i++)
                (void)[self.deviceManager readTS:sink length:sizeof(sink) timeoutMs:120];
        }
        opts = NULL;
        av_dict_set(&opts, "fflags", "+discardcorrupt+genpts+igndts", 0);
        av_dict_set(&opts, "err_detect", "ignore_err", 0);
        av_dict_set(&opts, "analyzeduration", "2500000", 0);
        av_dict_set(&opts, "scan_all_pmts", "1", 0);
        av_dict_set(&opts, "resync_size", "1880", 0);
        ret = avformat_open_input(&fmt, "dtv://usb", mpegts, &opts);
        av_dict_free(&opts);
        if (ret < 0) {
            char errbuf[128];
            av_strerror(ret, errbuf, sizeof(errbuf));
            [self emitFail:[NSString stringWithFormat:@"重开 TS 失败: %s", errbuf] code:ret];
            goto cleanup_avio_only;
        }
        opaque.deadline = CFAbsoluteTimeGetCurrent() + 4.0;
        (void)avformat_find_stream_info(fmt, NULL);
        opaque.probePhase = 0;
        opaque.deadline = self.playbackDeadline;
        if (fmt->pb) {
            fmt->pb->eof_reached = 0;
            fmt->pb->error = 0;
        }
        [self emitDevLog:[NSString stringWithFormat:
                          @"重开后 nb_streams=%u programs=%u",
                          fmt->nb_streams, fmt->nb_programs]];
        if (fmt->nb_streams == 0)
            [self emitStatus:@"重开后仍无流表，demux 中继续等待…"];
        else
            [self emitStatus:[NSString stringWithFormat:@"重开后发现 %u 路流", fmt->nb_streams]];
    }

    int vindex = -1, aindex = -1;
    [videoCandidates removeAllObjects];

    /* Dev: list video-like streams + programs */
    {
        NSMutableString *vs = [NSMutableString stringWithString:@"视频候选:"];
        int listed = 0;
        for (unsigned i = 0; i < fmt->nb_streams && listed < 12; i++) {
            AVCodecParameters *cp = fmt->streams[i]->codecpar;
            if (ts_video_score(cp) <= 0) continue;
            [vs appendFormat:@" [#%u pid=%d codec=%d]",
             i, fmt->streams[i]->id & 0x1FFF, cp->codec_id];
            listed++;
        }
        if (listed == 0) [vs appendString:@" (无)"];
        [self emitDevLog:[NSString stringWithFormat:@"%@ | want V=%u A=%u SID=%u programs=%u",
                          vs, resolvedVideoPid, resolvedAudioPid, channel.serviceId,
                          fmt->nb_programs]];
    }

    /* 1) Exact PID match for known audio / video (after PMT re-parse) */
    if (resolvedAudioPid > 0) {
        for (unsigned i = 0; i < fmt->nb_streams; i++) {
            AVStream *st = fmt->streams[i];
            if ((st->id & 0x1FFF) != (int)resolvedAudioPid) continue;
            if (st->codecpar->codec_type == AVMEDIA_TYPE_AUDIO) { aindex = (int)i; break; }
            if (aindex < 0) aindex = (int)i;
        }
    }
    if (resolvedVideoPid > 0) {
        for (unsigned i = 0; i < fmt->nb_streams; i++) {
            AVStream *st = fmt->streams[i];
            if ((st->id & 0x1FFF) != (int)resolvedVideoPid) continue;
            if (st->codecpar->codec_type == AVMEDIA_TYPE_VIDEO) { vindex = (int)i; break; }
            if (vindex < 0) vindex = (int)i;
        }
        if (vindex < 0) {
            /* PID known from PMT/PCR but FFmpeg has not created the stream yet */
            [self emitDevLog:[NSString stringWithFormat:
                              @"PMT 视频 PID=%u 尚未出现在 demux 流表，等待中",
                              resolvedVideoPid]];
        }
    }

    /* 2) Prefer video from the SAME program as SID or as the chosen audio.
       Multiplex has many cavs PIDs — picking global #0 discards the real ES. */
    AVProgram *matchedProg = NULL;
    if (channel.serviceId > 0) {
        for (unsigned p = 0; p < fmt->nb_programs; p++) {
            if (fmt->programs[p] && fmt->programs[p]->program_num == channel.serviceId) {
                matchedProg = fmt->programs[p];
                break;
            }
        }
    }
    if (!matchedProg && aindex >= 0) {
        for (unsigned p = 0; p < fmt->nb_programs; p++) {
            AVProgram *prog = fmt->programs[p];
            if (!prog) continue;
            for (unsigned j = 0; j < prog->nb_stream_indexes; j++) {
                if ((int)prog->stream_index[j] == aindex) {
                    matchedProg = prog;
                    break;
                }
            }
            if (matchedProg) break;
        }
    }

    if (matchedProg) {
        NSMutableString *plist = [NSMutableString stringWithFormat:
                                  @"节目 SID=%d 流:", matchedProg->program_num];
        int bestInProg = -1, bestInScore = -1;
        int progAudio = -1;
        for (unsigned j = 0; j < matchedProg->nb_stream_indexes; j++) {
            unsigned si = matchedProg->stream_index[j];
            if (si >= fmt->nb_streams) continue;
            AVCodecParameters *cp = fmt->streams[si]->codecpar;
            [plist appendFormat:@" [#%u pid=%d type=%d codec=%d]",
             si, fmt->streams[si]->id & 0x1FFF, cp->codec_type, cp->codec_id];
            if (cp->codec_type == AVMEDIA_TYPE_AUDIO && progAudio < 0)
                progAudio = (int)si;
            if (!audioOnly) {
                int sc = ts_video_score(cp);
                if (sc > 0)
                    [videoCandidates addObject:@(si)];
                if (sc > bestInScore) {
                    bestInScore = sc;
                    bestInProg = (int)si;
                }
            }
        }
        [self emitDevLog:plist];
        if (aindex < 0 && progAudio >= 0) aindex = progAudio;
        if (!audioOnly && vindex < 0 && bestInProg >= 0) vindex = bestInProg;
        /* If program has no typed video yet, keep first non-audio ES as placeholder.
         * Never do this for radio — that placeholder becomes another TV's ES. */
        if (!audioOnly && vindex < 0) {
            for (unsigned j = 0; j < matchedProg->nb_stream_indexes; j++) {
                unsigned si = matchedProg->stream_index[j];
                if (si >= fmt->nb_streams) continue;
                AVCodecParameters *cp = fmt->streams[si]->codecpar;
                if (cp->codec_type != AVMEDIA_TYPE_AUDIO &&
                    cp->codec_type != AVMEDIA_TYPE_SUBTITLE) {
                    vindex = (int)si;
                    break;
                }
            }
        }
    } else {
        [self emitDevLog:[NSString stringWithFormat:
                          @"未匹配到 AVProgram（SID=%u aindex=%d）",
                          channel.serviceId, aindex]];
    }

    /* 3) Global video candidates — never for radio (would steal other SIDs' video). */
    if (!audioOnly && videoCandidates.count == 0) {
        for (unsigned i = 0; i < fmt->nb_streams; i++) {
            if (ts_video_score(fmt->streams[i]->codecpar) > 0)
                [videoCandidates addObject:@(i)];
        }
    }
    if (audioOnly) {
        vindex = -1;
        [videoCandidates removeAllObjects];
    }
    /* Dump every program so we can see where video actually lives */
    {
        int maxP = (int)MIN(fmt->nb_programs, 24u);
        for (int p = 0; p < maxP; p++) {
            AVProgram *prog = fmt->programs[p];
            if (!prog) continue;
            NSMutableString *line = [NSMutableString stringWithFormat:@"PRG[%d] sid=%d:", p, prog->program_num];
            for (unsigned j = 0; j < prog->nb_stream_indexes && j < 12; j++) {
                unsigned si = prog->stream_index[j];
                if (si >= fmt->nb_streams) continue;
                AVStream *st = fmt->streams[si];
                [line appendFormat:@" #%u:pid=%d/t=%d/c=%d",
                 si, st->id & 0x1FFF, st->codecpar->codec_type, st->codecpar->codec_id];
            }
            [self emitDevLog:line];
        }
    }

    /*
     * Do NOT pick a random global cavs when PMT has no video — those are often
     * mis-probed sparse PIDs (only B6, never B0). Wait for bitrate ranking in demux,
     * or for late PMT-resolved PID.
     */
    if (aindex < 0) {
        int r = av_find_best_stream(fmt, AVMEDIA_TYPE_AUDIO, -1, vindex >= 0 ? vindex : -1, NULL, 0);
        if (r >= 0) aindex = r;
    }
    if (!audioOnly && vindex < 0 && resolvedVideoPid == 0 && videoCandidates.count > 0) {
        [self emitDevLog:@"PMT 无视频 PID：先测各路码率再锁定（不预选 #0）"];
        /* Keep vindex=-1; demux will hot-pick the fattest candidate once stats exist */
    }
    if (audioOnly) {
        [self emitStatus:[NSString stringWithFormat:@"广播播放中（仅音频）A=%u",
                          resolvedAudioPid]];
        [self emitDevLog:@"广播模式：跳过视频解码与同频码率选流"];
    }

    /* When scan already gave a video PID, never hot-switch to another program's ES.
     * audioOnly also "pins" to no-video so demux never steals a TV picture. */
    const BOOL pinVideoPid = (resolvedVideoPid > 0);
    const BOOL forbidVideo = audioOnly;

    /*
     * Pinned V/A: discard other PIDs early (less demux noise). When video PID
     * is still unknown, keep every stream until the first frame — discarding
     * untyped ES used to starve demux (USB flowing, demux包≈0).
     */
    {
        BOOL pinEarly = (pinVideoPid || audioOnly) &&
                        (vindex >= 0 || audioOnly) && aindex >= 0;
        if (pinEarly) {
            for (unsigned i = 0; i < fmt->nb_streams; i++) {
                if ((int)i == vindex || (int)i == aindex)
                    fmt->streams[i]->discard = AVDISCARD_DEFAULT;
                else
                    fmt->streams[i]->discard = AVDISCARD_ALL;
            }
            [self emitDevLog:[NSString stringWithFormat:
                              @"已钉 V/A，提前丢弃其余流（保留 #%d/#%d）",
                              vindex, aindex]];
        } else {
            for (unsigned i = 0; i < fmt->nb_streams; i++)
                fmt->streams[i]->discard = AVDISCARD_DEFAULT;
            if (vindex < 0 && aindex < 0)
                [self emitDevLog:@"未选中音视频流，保留全部流以免 demux 卡死"];
            else
                [self emitDevLog:[NSString stringWithFormat:
                                  @"选流后出帧前保留全部 %u 路（视频候选 %lu）",
                                  fmt->nb_streams, (unsigned long)videoCandidates.count]];
        }
    }

    if (vindex >= 0) {
        AVStream *vs = fmt->streams[vindex];
        [self emitDevLog:[NSString stringWithFormat:
                          @"选中视频流 #%d PID=%d codec=%d nb_streams=%u",
                          vindex, vs->id & 0x1FFF, vs->codecpar->codec_id, fmt->nb_streams]];
    } else {
        [self emitDevLog:@"仍无视频流可打开（将在 demux 中延迟发现）"];
    }
    if (aindex >= 0) {
        AVStream *as = fmt->streams[aindex];
        [self emitDevLog:[NSString stringWithFormat:
                          @"选中音频流 #%d PID=%d codec=%d",
                          aindex, as->id & 0x1FFF, as->codecpar->codec_id]];
    }

    AVCodecContext *vctx = NULL;
    AVCodecContext *actx = NULL;
    struct SwsContext *sws = NULL;
    uint8_t *rgbBuf = NULL;
    int rgbSize = 0;

    if (preview && vindex < 0 && aindex < 0) {
        [self emitUserLog:[NSString stringWithFormat:@"预览跳过 %@（未发现音视频流）", channelTag]];
        goto cleanup;
    }

    if (!forbidVideo && vindex >= 0) {
        enum AVCodecID cid = fmt->streams[vindex]->codecpar->codec_id;
        /* Without ES bytes, only open if FFmpeg/PMT already named a codec */
        const AVCodec *vcodec = find_video_decoder(cid, resolvedVideoStreamType);
        /* DTMB: typed codec often missing (codec=0) but PID is reliable — open cavs now
         * so we do not latch onto another program's ES (e.g. 513 instead of 519). */
        if (!vcodec && pinVideoPid) {
            vcodec = find_video_decoder(AV_CODEC_ID_CAVS, 0x42);
            if (!vcodec)
                vcodec = avcodec_find_decoder_by_name("cavs");
            if (vcodec) {
                /* Tag the stream so mpegts demux keeps assembling PES for this PID. */
                AVCodecParameters *cp = fmt->streams[vindex]->codecpar;
                if (cp->codec_id == AV_CODEC_ID_NONE) {
                    cp->codec_type = AVMEDIA_TYPE_VIDEO;
                    cp->codec_id = AV_CODEC_ID_CAVS;
                }
                [self emitDevLog:[NSString stringWithFormat:
                                  @"PMT PID=%u codec 未识别，预开 %s 解码器",
                                  resolvedVideoPid, vcodec->name]];
            }
        }
        if (!vcodec) {
            [self emitDevLog:[NSString stringWithFormat:
                              @"视频流 #%d PID=%d codec=%d type=0x%02x 等待 ES 探测后打开",
                              vindex, fmt->streams[vindex]->id & 0x1FFF,
                              (int)cid, resolvedVideoStreamType]];
            if (preview) {
                [self emitUserLog:@"预览：视频编解码器未就绪，跳过"];
                goto cleanup;
            }
        } else {
            vctx = avcodec_alloc_context3(vcodec);
            if (cid != AV_CODEC_ID_NONE)
                avcodec_parameters_to_context(vctx, fmt->streams[vindex]->codecpar);
            else {
                vctx->codec_id = vcodec->id;
                vctx->codec_type = AVMEDIA_TYPE_VIDEO;
            }
            [self configureCodecForResilience:vctx];
            if (avcodec_open2(vctx, vcodec, NULL) < 0) {
                avcodec_free_context(&vctx);
                vctx = NULL;
                [self emitDevLog:[NSString stringWithFormat:
                                  @"打开 %s 失败，demux 中按 ES 再试", vcodec->name]];
                if (preview) {
                    [self emitUserLog:@"预览：打开视频解码器失败，跳过"];
                    goto cleanup_codecs;
                }
            } else {
                [self emitStatus:[NSString stringWithFormat:@"视频软解: %s PID=%d (按实际流)",
                                  vcodec->name, fmt->streams[vindex]->id & 0x1FFF]];
                if (vctx->codec_id == AV_CODEC_ID_CAVS)
                    [self emitDevLog:@"AVS/CAVS：单线程解码"];
            }
        }
    } else if (!preview && !forbidVideo) {
        [self emitStatus:@"暂未找到视频流，继续按码率/PMT 识别…"];
    }

    if (aindex >= 0) {
        const AVCodec *acodec = avcodec_find_decoder(fmt->streams[aindex]->codecpar->codec_id);
        if (acodec) {
            actx = avcodec_alloc_context3(acodec);
            avcodec_parameters_to_context(actx, fmt->streams[aindex]->codecpar);
            [self configureCodecForResilience:actx];
            if (avcodec_open2(actx, acodec, NULL) == 0) {
                int outRate = actx->sample_rate > 0 ? actx->sample_rate : 48000;
                int outCh = actx->ch_layout.nb_channels > 0 ? actx->ch_layout.nb_channels : 2;
                if (outCh > 2) outCh = 2;
#if LIBAVUTIL_VERSION_MAJOR >= 57
                AVChannelLayout outLayout;
                av_channel_layout_default(&outLayout, outCh);
                swr_alloc_set_opts2(&_swr, &outLayout, AV_SAMPLE_FMT_S16, outRate,
                                    &actx->ch_layout, actx->sample_fmt, actx->sample_rate, 0, NULL);
#else
                _swr = swr_alloc_set_opts(NULL, av_get_default_channel_layout(outCh),
                                          AV_SAMPLE_FMT_S16, outRate,
                                          actx->channel_layout ?
                                            actx->channel_layout :
                                            av_get_default_channel_layout(actx->channels),
                                          actx->sample_fmt, actx->sample_rate, 0, NULL);
#endif
                if (_swr && swr_init(_swr) >= 0) {
                    [self setupAudioQueueRate:outRate channels:outCh];
                }
            } else {
                avcodec_free_context(&actx);
                actx = NULL;
            }
        }
    }

    AVPacket *pkt = av_packet_alloc();
    AVFrame *frame = av_frame_alloc();
    AVFrame *aframe = av_frame_alloc();

    int consecutiveReadErrors = 0;
    int videoDecodeErrors = 0;
    int audioDecodeErrors = 0;
    int unlockStreak = 0;
    int framesShown = 0;
    uint64_t demuxPackets = 0;
    uint64_t videoPackets = 0;
    uint64_t audioPackets = 0;
    uint64_t packetsOnCurrentVideo = 0;
    [candPkts removeAllObjects];
    [candBytes removeAllObjects];
    int sawSeqHeader = 0; /* AVS 0xB0 seen on current stream */
    BOOL skipUntilRap = NO; /* after Invalid data: drop P/B until B0/B3 */
    MosaicDiag mosaic = {0};
    mosaic.lastPts = AV_NOPTS_VALUE;
    MosaicDiag mosaicMark = {0}; /* snapshot for 1Hz deltas */
    CFAbsoluteTime lastSDTCheck = 0;
    BOOL sdtNamesPublished = NO;
    mosaicMark.lastPts = AV_NOPTS_VALUE;
    int lastResyncMark = 0;
    CFAbsoluteTime lastStatusAt = CFAbsoluteTimeGetCurrent();
    CFAbsoluteTime lastSignalCheck = 0;
    CFAbsoluteTime playStart = CFAbsoluteTimeGetCurrent();
    uint64_t lastUSBBytes = 0;
    uint64_t lastDemuxBytes = 0;
    int lastFramesShown = 0;
    uint64_t usbSeen = 0;
    CFAbsoluteTime lastUsbProgressAt = CFAbsoluteTimeGetCurrent();
    [self emitDevLog:[NSString stringWithFormat:@"开始处理 %@%@ | 视频候选数=%lu",
                      channelTag, preview ? @" [预览]" : @"",
                      (unsigned long)videoCandidates.count]];
    [self emitDevLog:@"马赛克诊断：1Hz 分行 demux|decode|判定（CORRUPT包/坏帧/B0·B3·B6/PTS跳/resync）"];

    while (!self.stopRequested) {
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (self.playbackDeadline > 0 && now >= self.playbackDeadline) {
            [self emitUserLog:[NSString stringWithFormat:@"预览结束：%@", channelTag]];
            [self emitDevLog:[NSString stringWithFormat:@"预览时间到，结束 %@", channelTag]];
            break;
        }

        /* USB/TS flowing but FFmpeg never emits a packet — typical after a failed
         * probe (programs=0) when mpegts_resync spins on non-seekable AVIO. */
        if (demuxPackets == 0 && framesShown == 0 &&
            opaque.bytesToDemux > 400 * 1024 &&
            (now - playStart) >= 2.5) {
            [self emitDevLog:[NSString stringWithFormat:
                              @"demux 饿死：TS=%llu KB 仍 0 包（resync=%d），结束本轮以便重试",
                              (unsigned long long)(opaque.bytesToDemux / 1024),
                              opaque.totalResyncs]];
            [self emitStatus:@"解复用无输出，请再点一次该频道（或换台后重试）"];
            break;
        }

        if (opaque.bytesFromUSB > usbSeen) {
            usbSeen = opaque.bytesFromUSB;
            lastUsbProgressAt = now;
        } else if (demuxPackets > 20 && (now - lastUsbProgressAt) > 2.0) {
            opaque.carryLen = 0;
            if (fmt->pb) {
                fmt->pb->eof_reached = 0;
                fmt->pb->error = 0;
            }
            uint8_t sink[8192];
            int drained = 0;
            for (int i = 0; i < 8; i++) {
                int n = [self.deviceManager readTS:sink length:sizeof(sink) timeoutMs:150];
                if (n > 0) {
                    opaque.bytesFromUSB += (uint64_t)n;
                    drained += n;
                } else break;
            }
            if (vctx) avcodec_flush_buffers(vctx);
            if (actx) avcodec_flush_buffers(actx);
            lastUsbProgressAt = now;
            usbSeen = opaque.bytesFromUSB;
            [self emitStatus:[NSString stringWithFormat:
                              @"USB 停流，已排空 %d 字节并恢复 demux…", drained]];
        }

        /* Periodic RF status — do NOT stall demux on unlock (that caused multi-second freezes) */
        if (now - lastSignalCheck > 1.0) {
            lastSignalCheck = now;
            dcdtv330_status st = {0};
            BOOL haveRF = [self.deviceManager readStatus:&st];
            if (haveRF) {
                if (!st.lock) {
                    unlockStreak++;
                    if (unlockStreak == kMaxUnlockStreakBeforeStatus) {
                        unsigned pct = (unsigned)((st.strength * 100u) / 65535u);
                        [self emitStatus:[NSString stringWithFormat:
                                          @"信号丢失/偏弱（强度 %u%% SNR %u），继续解码…",
                                          pct, st.snr]];
                    }
                    /* USB often dies after RF unlock — retune once to restart TS. */
                    if (!preview && unlockStreak == 3) {
                        [self emitStatus:@"RF 失锁，自动重新调谐…"];
                        int rrc = [self.deviceManager tuneFrequencyHz:channel.frequencyHz
                                                       bandwidthHz:channel.bandwidthHz ?: 8000000];
                        [self emitDevLog:[NSString stringWithFormat:@"auto-retune rc=%d (%s)",
                                          rrc, dcdtv330_strerror(rrc)]];
                        opaque.carryLen = 0;
                        if (fmt->pb) {
                            fmt->pb->eof_reached = 0;
                            fmt->pb->error = 0;
                        }
                        if (vctx) avcodec_flush_buffers(vctx);
                        if (actx) avcodec_flush_buffers(actx);
                    }
                } else {
                    if (unlockStreak >= kMaxUnlockStreakBeforeStatus)
                        [self emitStatus:@"信号恢复，继续播放"];
                    unlockStreak = 0;
                }
            }

            /* ~1Hz pipeline status log for the bottom console */
            double dt = now - lastStatusAt;
            if (dt >= 1.0) {
                uint64_t dUSB = opaque.bytesFromUSB - lastUSBBytes;
                uint64_t dDemux = opaque.bytesToDemux - lastDemuxBytes;
                int dFrames = framesShown - lastFramesShown;
                double usbKBps = dt > 0 ? (dUSB / 1024.0) / dt : 0;
                double demuxKBps = dt > 0 ? (dDemux / 1024.0) / dt : 0;
                unsigned pct = haveRF ? (unsigned)((st.strength * 100u) / 65535u) : 0;
                uint64_t dResync = (uint64_t)MAX(0, opaque.totalResyncs - lastResyncMark);
                uint64_t dReadErrBucket = (uint64_t)MAX(0, consecutiveReadErrors);
                MosaicDiag dlt = {0};
                dlt.vPktIn = mosaic.vPktIn - mosaicMark.vPktIn;
                dlt.vPktCorrupt = mosaic.vPktCorrupt - mosaicMark.vPktCorrupt;
                dlt.vPktKey = mosaic.vPktKey - mosaicMark.vPktKey;
                dlt.vBytes = mosaic.vBytes - mosaicMark.vBytes;
                dlt.avsB0 = mosaic.avsB0 - mosaicMark.avsB0;
                dlt.avsB3 = mosaic.avsB3 - mosaicMark.avsB3;
                dlt.avsB6 = mosaic.avsB6 - mosaicMark.avsB6;
                dlt.ptsJump = mosaic.ptsJump - mosaicMark.ptsJump;
                dlt.sendOk = mosaic.sendOk - mosaicMark.sendOk;
                dlt.sendFail = mosaic.sendFail - mosaicMark.sendFail;
                dlt.sendEagainGiveup = mosaic.sendEagainGiveup - mosaicMark.sendEagainGiveup;
                dlt.recvFail = mosaic.recvFail - mosaicMark.recvFail;
                dlt.frameOk = mosaic.frameOk - mosaicMark.frameOk;
                dlt.frameCorrupt = mosaic.frameCorrupt - mosaicMark.frameCorrupt;
                dlt.frameErrFlags = mosaic.frameErrFlags - mosaicMark.frameErrFlags;
                double vKBps = dt > 0 ? (dlt.vBytes / 1024.0) / dt : 0;
                NSString *verdict = mosaic_verdict(&dlt, dResync, dReadErrBucket, dFrames);
                NSString *line = [NSString stringWithFormat:
                    @"[%@] USB %.1f KB/s → TS对齐 %.1f KB/s | demux包=%llu (V=%llu A=%llu) | "
                    @"出帧=%d (+%d/s) | resync=%d(+%llu) vErr=%d aErr=%d readErr=%d | "
                    @"RF %@ 信号%u%% SNR %u | USB超时=%llu IO错=%llu | 已播 %.0fs",
                    channelTag,
                    usbKBps, demuxKBps,
                    (unsigned long long)demuxPackets,
                    (unsigned long long)videoPackets,
                    (unsigned long long)audioPackets,
                    framesShown, dFrames,
                    opaque.totalResyncs, (unsigned long long)dResync,
                    videoDecodeErrors, audioDecodeErrors, consecutiveReadErrors,
                    (haveRF && st.lock) ? @"锁定" : @"未锁",
                    pct, haveRF ? st.snr : 0,
                    (unsigned long long)opaque.usbTimeouts,
                    (unsigned long long)opaque.usbIOErrors,
                    now - playStart];
                [self emitDevLog:line];
                [self emitDevLog:[NSString stringWithFormat:
                    @"[demux] V包 +%llu (key=%llu corrupt=%llu) %.1f KB/s | "
                    @"AVS B0=%llu B3=%llu B6=%llu | PTS跳 +%llu | resync +%llu",
                    (unsigned long long)dlt.vPktIn,
                    (unsigned long long)dlt.vPktKey,
                    (unsigned long long)dlt.vPktCorrupt,
                    vKBps,
                    (unsigned long long)dlt.avsB0,
                    (unsigned long long)dlt.avsB3,
                    (unsigned long long)dlt.avsB6,
                    (unsigned long long)dlt.ptsJump,
                    (unsigned long long)dResync]];
                char sendErr[48] = "-";
                char recvErr[48] = "-";
                if (mosaic.lastSendErr)
                    av_strerror(mosaic.lastSendErr, sendErr, sizeof(sendErr));
                if (mosaic.lastRecvErr)
                    av_strerror(mosaic.lastRecvErr, recvErr, sizeof(recvErr));
                [self emitDevLog:[NSString stringWithFormat:
                    @"[decode] send ok=+%llu fail=+%llu eagain弃=+%llu | "
                    @"recvFail=+%llu | 出帧=+%llu corrupt帧=+%llu errFlags帧=+%llu | "
                    @"末次 send=%s recv=%s",
                    (unsigned long long)dlt.sendOk,
                    (unsigned long long)dlt.sendFail,
                    (unsigned long long)dlt.sendEagainGiveup,
                    (unsigned long long)dlt.recvFail,
                    (unsigned long long)dlt.frameOk,
                    (unsigned long long)dlt.frameCorrupt,
                    (unsigned long long)dlt.frameErrFlags,
                    sendErr, recvErr]];
                [self emitDevLog:[NSString stringWithFormat:@"[判定] %@", verdict]];
                lastStatusAt = now;
                lastUSBBytes = opaque.bytesFromUSB;
                lastDemuxBytes = opaque.bytesToDemux;
                lastFramesShown = framesShown;
                lastResyncMark = opaque.totalResyncs;
                mosaicMark = mosaic;

                /* Live SDT: fix placeholder / wrong scan names from the mux. */
                if (!preview && opaque.psiRing && opaque.psiLen >= 188 * 64 &&
                    (now - lastSDTCheck) >= 2.0 &&
                    (!sdtNamesPublished || (now - playStart) < 30.0)) {
                    lastSDTCheck = now;
                    NSData *psi = [NSData dataWithBytes:opaque.psiRing
                                                 length:(NSUInteger)opaque.psiLen];
                    NSDictionary *sdt = [TSPATParser serviceInfoFromSDT:psi];
                    if (sdt.count > 0) {
                        BOOL useful = NO;
                        for (NSNumber *sid in sdt) {
                            NSString *nm = sdt[sid][@"name"];
                            if (nm.length > 0) { useful = YES; break; }
                        }
                        if (useful) {
                            sdtNamesPublished = YES;
                            uint32_t freq = channel.frequencyHz;
                            [self emitDevLog:[NSString stringWithFormat:
                                              @"播放中 SDT 解析到 %lu 个台名，回写搜台结果",
                                              (unsigned long)sdt.count]];
                            dispatch_async(dispatch_get_main_queue(), ^{
                                if ([self.delegate respondsToSelector:
                                     @selector(player:didUpdateServiceInfo:frequencyHz:)]) {
                                    [self.delegate player:self
                                    didUpdateServiceInfo:sdt
                                             frequencyHz:freq];
                                }
                            });
                            NSString *mine = sdt[@(channel.serviceId)][@"name"];
                            if (mine.length > 0 &&
                                ([TSPATParser isPlaceholderChannelName:channel.name] ||
                                 ![channel.name isEqualToString:mine])) {
                                channel.name = mine;
                                self.currentChannel = channel;
                                [self emitUserLog:[NSString stringWithFormat:
                                                   @"台名已更新：%@", mine]];
                            }
                        }
                    }
                }
            }
        }

        /* Do NOT set a short deadline around every av_read_frame — that aborts PES
           assembly (~1 pkt / 2s) and makes cavs never see a full frame. */
        ret = av_read_frame(fmt, pkt);
        if (ret == AVERROR(EAGAIN)) {
            consecutiveReadErrors++;
            if (fmt->pb) {
                fmt->pb->eof_reached = 0;
                fmt->pb->error = 0;
            }
            usleep(2000);
            continue;
        }
        if (ret < 0) {
            consecutiveReadErrors++;
            /* Critical: clear EOF so custom AVIO keeps being polled on live USB */
            if (fmt->pb) {
                fmt->pb->eof_reached = 0;
                fmt->pb->error = 0;
            }
            opaque.carryLen = 0;
            /* Live USB: treat most errors as recoverable */
            if (ret == AVERROR_EOF || ret == AVERROR(EIO) || ret == AVERROR(EPIPE) ||
                ret == AVERROR_INVALIDDATA || ret == AVERROR(EINVAL)) {
                if (vctx && (consecutiveReadErrors % kDecoderFlushEveryNErrors) == 0)
                    avcodec_flush_buffers(vctx);
                if (actx && (consecutiveReadErrors % kDecoderFlushEveryNErrors) == 0)
                    avcodec_flush_buffers(actx);

                if (consecutiveReadErrors == kReadErrorSoftLimit ||
                    consecutiveReadErrors == kReadErrorHardLimit) {
                    char errbuf[64];
                    av_strerror(ret, errbuf, sizeof(errbuf));
                    [self emitStatus:[NSString stringWithFormat:
                                      @"TS 误码/断流（%s），resync=%d，继续…",
                                      errbuf, opaque.totalResyncs]];
                }
                usleep(consecutiveReadErrors > kReadErrorSoftLimit ? 20000 : 5000);
                /* Never exit the loop solely due to demux errors on live RF */
                continue;
            }
            /* Unknown fatal — still try to continue a bit */
            usleep(10000);
            continue;
        }

        consecutiveReadErrors = 0;
        demuxPackets++;
        if (fmt->pb) {
            fmt->pb->eof_reached = 0;
            fmt->pb->error = 0;
        }

        /* Track traffic on every video-like PID (for hot-switch) — not for radio. */
        if (!forbidVideo && framesShown == 0 && pkt->stream_index >= 0 &&
            (unsigned)pkt->stream_index < fmt->nb_streams &&
            (ts_video_score(fmt->streams[pkt->stream_index]->codecpar) > 0 ||
             (resolvedVideoPid > 0 &&
              (fmt->streams[pkt->stream_index]->id & 0x1FFF) == (int)resolvedVideoPid))) {
            NSNumber *key = @(pkt->stream_index);
            candPkts[key] = @([candPkts[key] unsignedLongLongValue] + 1);
            candBytes[key] = @([candBytes[key] unsignedLongLongValue] + (uint64_t)MAX(pkt->size, 0));
        }

        /* No video selected yet: after ~1.2s lock onto the fattest video PID.
         * Skip when PMT/scan already pinned a PID — bitrate pick caused SID 308
         * to decode SID 302's pid=513 (B6 only, never B0) on macOS 12.
         * Also skip for radio: fattest PID on the mux is someone else's TV. */
        if (!forbidVideo && !vctx && !pinVideoPid && framesShown == 0 &&
            (now - playStart) >= 1.2 && candBytes.count > 0) {
            int bestSi = -1;
            uint64_t bestB = 0;
            for (NSNumber *k in candBytes) {
                uint64_t b = k ? candBytes[k].unsignedLongLongValue : 0;
                if (b > bestB) { bestB = b; bestSi = k.intValue; }
            }
            if (bestSi >= 0 && bestB >= 20000 && (unsigned)bestSi < fmt->nb_streams) {
                enum AVCodecID cid = fmt->streams[bestSi]->codecpar->codec_id;
                const AVCodec *vcodec = find_video_decoder_probed(cid, resolvedVideoStreamType,
                                                                  NULL, 0);
                if (vcodec) {
                    vctx = avcodec_alloc_context3(vcodec);
                    if (cid != AV_CODEC_ID_NONE)
                        avcodec_parameters_to_context(vctx, fmt->streams[bestSi]->codecpar);
                    else {
                        vctx->codec_id = vcodec->id;
                        vctx->codec_type = AVMEDIA_TYPE_VIDEO;
                    }
                    [self configureCodecForResilience:vctx];
                    if (avcodec_open2(vctx, vcodec, NULL) == 0) {
                        vindex = bestSi;
                        packetsOnCurrentVideo = 0;
                        sawSeqHeader = 0;
                        [self emitStatus:[NSString stringWithFormat:
                            @"按码率锁定视频 pid=%d codec=%s（%llu B）",
                            fmt->streams[bestSi]->id & 0x1FFF, vcodec->name,
                            (unsigned long long)bestB]];
                        if (vcodec->id == AV_CODEC_ID_CAVS) {
                            const AVCodec *cavs = avcodec_find_decoder_by_name("cavs");
                            BOOL hasP16 = cavs && cavs->long_name &&
                                          strstr(cavs->long_name, "P16") != NULL;
                            if (cavs && cavs->long_name && !hasP16)
                                [self emitDevLog:@"注意：本机 cavs 仅 JiZhun；AVS+ 需更新 FFmpeg"];
                        }
                    } else {
                        avcodec_free_context(&vctx);
                        vctx = NULL;
                    }
                }
            }
        }

        /* Late-discovered / PMT-resolved video — only on the pinned PID when known */
        if (!forbidVideo && !vctx && pkt->stream_index >= 0 &&
            (unsigned)pkt->stream_index < fmt->nb_streams) {
            AVCodecParameters *cp = fmt->streams[pkt->stream_index]->codecpar;
            int pktPid = fmt->streams[pkt->stream_index]->id & 0x1FFF;
            BOOL pidWanted = (resolvedVideoPid > 0 && pktPid == (int)resolvedVideoPid);
            BOOL looksVideo = (cp->codec_type == AVMEDIA_TYPE_VIDEO) ||
                              (ts_video_score(cp) > 0);
            BOOL preferCurrent = (vindex == pkt->stream_index);
            /* With a known PMT/scan video PID, ignore other programs' cavs ES */
            BOOL allowOpen = pinVideoPid ? pidWanted
                                         : (looksVideo || preferCurrent);
            if (allowOpen) {
                int cand = pkt->stream_index;
                enum AVCodecID cid = cp->codec_id;
                const AVCodec *vcodec = find_video_decoder_probed(cid, resolvedVideoStreamType,
                                                                  pkt->data, pkt->size);
                if (!vcodec && pidWanted)
                    vcodec = avcodec_find_decoder_by_name("cavs");
                if (vcodec) {
                    vctx = avcodec_alloc_context3(vcodec);
                    if (cp->codec_id != AV_CODEC_ID_NONE)
                        avcodec_parameters_to_context(vctx, cp);
                    else {
                        vctx->codec_id = vcodec->id;
                        vctx->codec_type = AVMEDIA_TYPE_VIDEO;
                    }
                    [self configureCodecForResilience:vctx];
                    if (avcodec_open2(vctx, vcodec, NULL) < 0) {
                        avcodec_free_context(&vctx);
                        vctx = NULL;
                    } else {
                        vindex = cand;
                        packetsOnCurrentVideo = 0;
                        sawSeqHeader = 0;
                        enum AVCodecID probed = probe_video_codec_from_es(pkt->data, pkt->size);
                        [self emitStatus:[NSString stringWithFormat:
                                          @"延迟发现视频: %s (pid=%d)%@%@",
                                          vcodec->name, pktPid,
                                          pidWanted ? @" [PMT]" : @"",
                                          probed != AV_CODEC_ID_NONE ? @" [ES探测]" : @""]];
                    }
                }
            }
        }

        /* Current video: by stream index, or by PMT-pinned PID (mpegts may remap). */
        BOOL isCurrentVideo = NO;
        if (vctx && pkt->stream_index >= 0 &&
            (unsigned)pkt->stream_index < fmt->nb_streams) {
            if (pinVideoPid) {
                int pktPid = fmt->streams[pkt->stream_index]->id & 0x1FFF;
                if (pktPid == (int)resolvedVideoPid) {
                    isCurrentVideo = YES;
                    if (pkt->stream_index != vindex)
                        vindex = pkt->stream_index;
                }
            } else {
                isCurrentVideo = (pkt->stream_index == vindex);
            }
        }
        /* Before first frame: also accept packets from other video candidates */
        BOOL isAltVideo = NO;
        if (!forbidVideo && !pinVideoPid && !isCurrentVideo && framesShown == 0 && vctx &&
            pkt->stream_index >= 0 && (unsigned)pkt->stream_index < fmt->nb_streams &&
            ts_video_score(fmt->streams[pkt->stream_index]->codecpar) > 0) {
            isAltVideo = YES;
        }

        if (isCurrentVideo) {
            videoPackets++;
            packetsOnCurrentVideo++;
            mosaic.vPktIn++;
            mosaic.vBytes += (uint64_t)MAX(pkt->size, 0);
            if (pkt->flags & AV_PKT_FLAG_KEY) mosaic.vPktKey++;
            if (pkt->flags & AV_PKT_FLAG_CORRUPT) {
                mosaic.vPktCorrupt++;
                if (mosaic.vPktCorrupt <= 5 || (mosaic.vPktCorrupt % 50) == 0) {
                    [self emitDevLog:[NSString stringWithFormat:
                        @"[demux] CORRUPT 视频包 #%llu size=%d pts=%lld",
                        (unsigned long long)mosaic.vPktCorrupt, pkt->size,
                        (long long)pkt->pts]];
                }
            }
            if (pkt->pts != AV_NOPTS_VALUE) {
                if (mosaic.lastPts != AV_NOPTS_VALUE) {
                    int64_t dpts = pkt->pts - mosaic.lastPts;
                    if (dpts < 0) dpts = -dpts;
                    /* 90 kHz clock: >1s gap ⇒ discontinuity / heavy loss */
                    if (dpts > 90000)
                        mosaic.ptsJump++;
                }
                mosaic.lastPts = pkt->pts;
            }

            if (pkt->size >= 4 && pkt->data) {
                const uint8_t *d = pkt->data;
                int sz = pkt->size;
                mosaic_scan_avs_start_codes(&mosaic, d, sz);
                /* Scan for AVS sequence header 00 00 01 B0 [profile] */
                for (int hi = 0; hi + 4 < sz && hi < 128; hi++) {
                    if (d[hi] == 0x00 && d[hi + 1] == 0x00 && d[hi + 2] == 0x01 &&
                        d[hi + 3] == 0xB0) {
                        uint8_t profile = d[hi + 4];
                        sawSeqHeader++;
                        if (sawSeqHeader == 1) {
                            [self emitDevLog:[NSString stringWithFormat:
                                @"AVS 序列头 B0 profile=0x%02x (pid=%d)",
                                profile, fmt->streams[vindex]->id & 0x1FFF]];
                            if (profile == 0x48) {
                                const AVCodec *cavs = avcodec_find_decoder_by_name("cavs");
                                BOOL hasP16 = cavs && cavs->long_name &&
                                              strstr(cavs->long_name, "P16") != NULL;
                                if (hasP16) {
                                    [self emitStatus:
                                     @"检测到 AVS+ (profile 0x48 / AVS1-P16)，使用本机 cavs 解码"];
                                } else {
                                    [self emitStatus:
                                     @"检测到 AVS+ (profile 0x48)。本机 FFmpeg cavs 仅支持 JiZhun，"
                                     @"需升级到含 AVS1-P16 的 FFmpeg 才能出画"];
                                }
                            } else if (profile != 0x20) {
                                [self emitStatus:[NSString stringWithFormat:
                                    @"AVS profile=0x%02x 可能不受本机 cavs 支持", profile]];
                            }
                        }
                        break;
                    }
                }
                if (packetsOnCurrentVideo <= 3 ||
                    (packetsOnCurrentVideo <= 60 && (packetsOnCurrentVideo % 20) == 0) ||
                    (framesShown > 0 && (packetsOnCurrentVideo % 120) == 0)) {
                    [self emitDevLog:[NSString stringWithFormat:
                        @"V pkt#%llu pid=%d size=%d key=%d corrupt=%d pts=%lld "
                        @"head=%02x%02x%02x%02x %02x%02x%02x%02x B0=%llu B3=%llu B6=%llu",
                        (unsigned long long)packetsOnCurrentVideo,
                        fmt->streams[vindex]->id & 0x1FFF, pkt->size,
                        (pkt->flags & AV_PKT_FLAG_KEY) ? 1 : 0,
                        (pkt->flags & AV_PKT_FLAG_CORRUPT) ? 1 : 0,
                        (long long)pkt->pts,
                        d[0], d[1], d[2], d[3], d[4], d[5], d[6], d[7],
                        (unsigned long long)mosaic.avsB0,
                        (unsigned long long)mosaic.avsB3,
                        (unsigned long long)mosaic.avsB6]];
                }
            }

            /* After Invalid data: skip P/B until RAP so cavs does not keep failing. */
            if (skipUntilRap && framesShown > 0) {
                BOOL isRap = (pkt->flags & AV_PKT_FLAG_KEY) ||
                             avs_es_has_rap(pkt->data, pkt->size);
                if (!isRap)
                    continue;
                skipUntilRap = NO;
                avcodec_flush_buffers(vctx);
                [self emitDevLog:@"Invalid data 后等到 RAP，恢复送解"];
            }

            uint64_t failBefore = mosaic.sendFail;
            BOOL ok = [self decodeVideoPacket:pkt vctx:vctx frame:frame sws:&sws
                                       rgbBuf:&rgbBuf rgbSize:&rgbSize
                                 decodeErrors:&videoDecodeErrors
                                         diag:&mosaic];
            if (!ok && framesShown > 0 && mosaic.sendFail > failBefore &&
                mosaic.lastSendErr == AVERROR_INVALIDDATA) {
                skipUntilRap = YES;
                avcodec_flush_buffers(vctx);
            }
            if (ok) {
                skipUntilRap = NO;
                framesShown++;
                if (framesShown == 1) {
                    for (unsigned i = 0; i < fmt->nb_streams; i++) {
                        if ((int)i == vindex || (int)i == aindex)
                            fmt->streams[i]->discard = AVDISCARD_DEFAULT;
                        else
                            fmt->streams[i]->discard = AVDISCARD_ALL;
                    }
                    [self emitStatus:[NSString stringWithFormat:
                                      @"首帧已出（容错软解）pid=%d resync=%d",
                                      fmt->streams[vindex]->id & 0x1FFF,
                                      opaque.totalResyncs]];
                    [self emitDevLog:[NSString stringWithFormat:
                        @"首帧诊断: V包=%llu corrupt包=%llu B0=%llu B3=%llu B6=%llu "
                        @"sendFail=%llu recvFail=%llu corrupt帧=%llu resync=%d",
                        (unsigned long long)mosaic.vPktIn,
                        (unsigned long long)mosaic.vPktCorrupt,
                        (unsigned long long)mosaic.avsB0,
                        (unsigned long long)mosaic.avsB3,
                        (unsigned long long)mosaic.avsB6,
                        (unsigned long long)mosaic.sendFail,
                        (unsigned long long)mosaic.recvFail,
                        (unsigned long long)mosaic.frameCorrupt,
                        opaque.totalResyncs]];
                } else if ((framesShown % 60) == 0) {
                    /* Occasional note when decoder marks frames damaged */
                    if (mosaic.frameCorrupt > 0 || mosaic.frameErrFlags > 0) {
                        [self emitDevLog:[NSString stringWithFormat:
                            @"出帧#%d 累计 corrupt帧=%llu errFlags帧=%llu "
                            @"(若 demux CORRUPT/resync 低而此项高 → 偏 decode)",
                            framesShown,
                            (unsigned long long)mosaic.frameCorrupt,
                            (unsigned long long)mosaic.frameErrFlags]];
                    }
                }
            } else if (framesShown == 0 && packetsOnCurrentVideo > 0 &&
                       (packetsOnCurrentVideo % 80) == 0) {
                avcodec_flush_buffers(vctx);

                /* Prefer the candidate with the most demuxed bytes (real video is fat).
                 * Never leave a PMT-pinned PID — that was the macOS 12 no-picture bug. */
                int bestIdx = -1;
                uint64_t bestBytes = 0;
                int next = -1;
                if (!pinVideoPid) {
                    for (NSNumber *k in candBytes) {
                        uint64_t b = candBytes[k].unsignedLongLongValue;
                        int si = k.intValue;
                        if (si == vindex) continue;
                        if (b > bestBytes) { bestBytes = b; bestIdx = si; }
                    }
                    uint64_t curBytes = candBytes[@(vindex)].unsignedLongLongValue;
                    if (bestIdx >= 0 && bestBytes > curBytes * 3 + 50000)
                        next = bestIdx;
                }

                if (next >= 0 && next != vindex && (unsigned)next < fmt->nb_streams) {
                    uint64_t curBytes = candBytes[@(vindex)].unsignedLongLongValue;
                    enum AVCodecID cid = fmt->streams[next]->codecpar->codec_id;
                    const AVCodec *vcodec = find_video_decoder_probed(cid, resolvedVideoStreamType,
                                                                      pkt->data, pkt->size);
                    if (vcodec) {
                        AVCodecContext *nv = avcodec_alloc_context3(vcodec);
                        if (cid != AV_CODEC_ID_NONE)
                            avcodec_parameters_to_context(nv, fmt->streams[next]->codecpar);
                        else {
                            nv->codec_id = vcodec->id;
                            nv->codec_type = AVMEDIA_TYPE_VIDEO;
                        }
                        [self configureCodecForResilience:nv];
                        if (avcodec_open2(nv, vcodec, NULL) == 0) {
                            avcodec_free_context(&vctx);
                            vctx = nv;
                            vindex = next;
                            packetsOnCurrentVideo = 0;
                            sawSeqHeader = 0;
                            if (sws) { sws_freeContext(sws); sws = NULL; }
                            [self emitStatus:[NSString stringWithFormat:
                                @"切换视频 pid=%d codec=%s（%llu B vs %llu B）",
                                fmt->streams[next]->id & 0x1FFF, vcodec->name,
                                (unsigned long long)bestBytes,
                                (unsigned long long)curBytes]];
                        } else {
                            avcodec_free_context(&nv);
                        }
                    }
                } else if ((packetsOnCurrentVideo % 80) == 0) {
                    [self emitStatus:[NSString stringWithFormat:
                                      @"已收 %llu 个视频包仍未出帧%@，等待关键帧…",
                                      (unsigned long long)videoPackets,
                                      sawSeqHeader ? @"" : @"（未见 AVS 序列头 B0）"]];
                }
            }
        } else if (isAltVideo && framesShown == 0 &&
                   packetsOnCurrentVideo >= 20) {
            /* Jump to a PID that is actually carrying data */
            int alt = pkt->stream_index;
            uint64_t altB = candBytes[@(alt)].unsignedLongLongValue;
            uint64_t curB = candBytes[@(vindex)].unsignedLongLongValue;
            if (alt != vindex && altB > curB * 2 + 4000) {
                enum AVCodecID cid = fmt->streams[alt]->codecpar->codec_id;
                const AVCodec *vcodec = find_video_decoder_probed(cid, resolvedVideoStreamType,
                                                                  pkt->data, pkt->size);
                if (vcodec) {
                    AVCodecContext *nv = avcodec_alloc_context3(vcodec);
                    if (cid != AV_CODEC_ID_NONE)
                        avcodec_parameters_to_context(nv, fmt->streams[alt]->codecpar);
                    else {
                        nv->codec_id = vcodec->id;
                        nv->codec_type = AVMEDIA_TYPE_VIDEO;
                    }
                    [self configureCodecForResilience:nv];
                    if (avcodec_open2(nv, vcodec, NULL) == 0) {
                        avcodec_free_context(&vctx);
                        vctx = nv;
                        vindex = alt;
                        packetsOnCurrentVideo = 0;
                        sawSeqHeader = 0;
                        if (sws) { sws_freeContext(sws); sws = NULL; }
                        [self emitStatus:[NSString stringWithFormat:
                            @"跟包切换视频 pid=%d codec=%s（%llu B）",
                            fmt->streams[alt]->id & 0x1FFF, vcodec->name,
                            (unsigned long long)altB]];
                        videoPackets++;
                        packetsOnCurrentVideo++;
                        BOOL ok = [self decodeVideoPacket:pkt vctx:vctx frame:frame sws:&sws
                                                   rgbBuf:&rgbBuf rgbSize:&rgbSize
                                             decodeErrors:&videoDecodeErrors
                                                     diag:&mosaic];
                        if (ok) {
                            framesShown++;
                            for (unsigned i = 0; i < fmt->nb_streams; i++) {
                                if ((int)i == vindex || (int)i == aindex)
                                    fmt->streams[i]->discard = AVDISCARD_DEFAULT;
                                else
                                    fmt->streams[i]->discard = AVDISCARD_ALL;
                            }
                            [self emitStatus:[NSString stringWithFormat:
                                              @"首帧已出（容错软解）pid=%d resync=%d",
                                              fmt->streams[vindex]->id & 0x1FFF,
                                              opaque.totalResyncs]];
                        }
                    } else {
                        avcodec_free_context(&nv);
                    }
                }
            }
        } else if (aindex >= 0 && pkt->stream_index == aindex && actx) {
            audioPackets++;
            [self decodeAudioPacket:pkt actx:actx aframe:aframe decodeErrors:&audioDecodeErrors];
            /* Radio: after audio starts, drop foreign video PIDs so demux stays light. */
            if (forbidVideo && audioPackets == 1) {
                for (unsigned i = 0; i < fmt->nb_streams; i++) {
                    if ((int)i == aindex)
                        fmt->streams[i]->discard = AVDISCARD_DEFAULT;
                    else
                        fmt->streams[i]->discard = AVDISCARD_ALL;
                }
                [self emitDevLog:[NSString stringWithFormat:
                                  @"广播：已锁定音频流 #%d，丢弃其余 %u 路",
                                  aindex, fmt->nb_streams]];
            }
        }

        av_packet_unref(pkt);
    }

    [self emitDevLog:[NSString stringWithFormat:
                      @"停止处理 %@ | 总帧=%d demux包=%llu USB=%llu KB TS对齐=%llu KB resync=%d",
                      channelTag, framesShown,
                      (unsigned long long)demuxPackets,
                      (unsigned long long)(opaque.bytesFromUSB / 1024),
                      (unsigned long long)(opaque.bytesToDemux / 1024),
                      opaque.totalResyncs]];
    [self emitDevLog:[NSString stringWithFormat:
        @"停止诊断 [demux] V包=%llu key=%llu corrupt=%llu B0=%llu B3=%llu B6=%llu PTSjump=%llu | "
        @"[decode] sendOk=%llu sendFail=%llu recvFail=%llu 出帧=%llu corrupt帧=%llu errFlags帧=%llu",
        (unsigned long long)mosaic.vPktIn,
        (unsigned long long)mosaic.vPktKey,
        (unsigned long long)mosaic.vPktCorrupt,
        (unsigned long long)mosaic.avsB0,
        (unsigned long long)mosaic.avsB3,
        (unsigned long long)mosaic.avsB6,
        (unsigned long long)mosaic.ptsJump,
        (unsigned long long)mosaic.sendOk,
        (unsigned long long)mosaic.sendFail,
        (unsigned long long)mosaic.recvFail,
        (unsigned long long)mosaic.frameOk,
        (unsigned long long)mosaic.frameCorrupt,
        (unsigned long long)mosaic.frameErrFlags]];

    av_frame_free(&frame);
    av_frame_free(&aframe);
    av_packet_free(&pkt);
    if (sws) sws_freeContext(sws);
    if (rgbBuf) av_free(rgbBuf);

cleanup_codecs:
    if (vctx) avcodec_free_context(&vctx);
    if (actx) avcodec_free_context(&actx);
    [self teardownAudio];

cleanup:
    avformat_close_input(&fmt);
    free(opaque.psiRing);
    opaque.psiRing = NULL;
    return;

cleanup_avio_only:
    if (avio) {
        av_freep(&avio->buffer);
        avio_context_free(&avio);
    }
    if (fmt) avformat_free_context(fmt);
    free(opaque.psiRing);
    opaque.psiRing = NULL;
}

@end
