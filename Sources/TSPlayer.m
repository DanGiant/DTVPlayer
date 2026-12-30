#import "TSPlayer.h"
#import "TSPATParser.h"
#import "MediaQueues.h"
#import <unistd.h>
#import <math.h>
#import <errno.h>

#include <libavformat/avformat.h>
#include <libavcodec/avcodec.h>
#include <libavutil/avutil.h>
#include <libavutil/imgutils.h>
#include <libavutil/opt.h>
#include <libavutil/error.h>
#include <libswscale/swscale.h>
#include <libswresample/swresample.h>
#include <AudioToolbox/AudioToolbox.h>

/*
 * DTV_ALLOW_CORRUPT_VIDEO
 *   1 — 允许带 AV_PKT_FLAG_CORRUPT 的视频包送入解码器，并输出损坏帧
 *       （弱信号下更连贯，马赛克可能更多）
 *   0 — demux 后丢弃 CORRUPT 包，解码器不输出 corrupt 帧
 * 编译覆盖：make CFLAGS+='-DDTV_ALLOW_CORRUPT_VIDEO=0'
 */
#ifndef DTV_ALLOW_CORRUPT_VIDEO
#define DTV_ALLOW_CORRUPT_VIDEO 1
#endif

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
    TSPlayer * __unsafe_unretained player; /* for TS recording tap */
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

/* Defined later; needed by AudioQueue prebuffer / video-defer helpers. */
static UInt32 audio_fill_buffer(TSPlayer *selfRef, AudioQueueBufferRef buf);
static BOOL avs_es_has_rap(const uint8_t *data, int size);

@interface TSPlayer ()
@property (nonatomic, strong) DeviceManager *deviceManager;
@property (nonatomic, assign, readwrite, getter=isPlaying) BOOL playing;
@property (nonatomic, strong, readwrite, nullable) Channel *currentChannel;
@property (nonatomic, assign, readwrite, getter=isRecording) BOOL recording;
@property (nonatomic, strong, readwrite, nullable) NSString *recordingPath;
@property (nonatomic, strong) dispatch_queue_t playQueue; /* read + demux */
@property (nonatomic, strong) dispatch_queue_t videoDecodeQueue;
@property (nonatomic, strong) dispatch_queue_t audioDecodeQueue;
@property (nonatomic, assign) BOOL stopRequested;
@property (nonatomic, assign) NSTimeInterval playbackDeadline; /* 0 = unlimited */
@property (nonatomic, assign) BOOL skipTune; /* preview while already locked on freq */
@property (nonatomic, assign) BOOL abortRequested; /* sticky cancel for scan stop */
- (void)appendRecordingTS:(const uint8_t *)data length:(int)len;
- (void)noteRecordingKeyframe;
- (void)noteRecordingProgramPids;
@end

static const double kAudioPrebufferSecRadio = 0.20; /* 广播：200 ms PCM 后再开播 */
static const double kAudioPrebufferSecTV = 0.50;    /* 电视：500 ms PCM 后再开播 */
static const double kAudioWatermarkSec = 0.10;      /* steady-state low-water (runtime) */
static const double kAudioPrebufferTimeoutSlackSec = 1.5; /* force Start if still short */
static const int kAudioQueueBufferCount = 6;
static const NSUInteger kVideoPktQueueCap = 90;
static const NSUInteger kAudioPktQueueCap = 80;
/* Live DTMB jitter is often >80ms — prefer showing mild-late frames over gaps. */
static const double kAVSyncEarlySec = 0.06;   /* wait if video ahead of master */
static const double kAVSyncLateSec = 0.22;    /* drop only if far behind */
static const double kAVSyncMaxWaitSec = 0.02; /* cap decode-thread sleep per frame */

@implementation TSPlayer {
    AudioQueueRef _audioQueue;
    AudioQueueBufferRef _aqBuffers[8];
    int _aqBufferCount;
    BOOL _audioRunning;          /* AudioQueueStart issued */
    BOOL _audioOutputFailed;     /* AQ cannot start (e.g. InvalidDevice) — video-only */
    int _audioStartFailCount;
    double _audioPrebufferSec;   /* TV 0.5 / radio 0.2 */
    double _audioPrebufferTimeoutSec;
    int _audioPrebufferBytes;    /* bytes to gather before start */
    int _audioWatermarkBytes;    /* steady-state low-water mark */
    CFAbsoluteTime _audioSetupAt;
    SwrContext *_swr;
    int _audioSampleRate;
    int _audioChannels;
    NSMutableArray<NSData *> *_pcmQueue;
    NSLock *_pcmLock;
    NSMutableData *_pcmCarry; /* leftover when AQ buffer is smaller than a PCM chunk */
    int _stopFlag;
    /* Display aspect from bitstream (AVS/MPEG). 0 ⇒ unknown / use pixel ratio. */
    CGFloat _streamDar;
    int _streamDarCode;
    /* Audio path diagnostics (reset each playback). */
    uint64_t _audioSendFail;
    uint64_t _audioRecvFail;
    uint64_t _audioUnderruns;
    uint64_t _audioDropChunks;
    uint64_t _audioDeferVideo; /* video pkts skipped to protect PCM watermark */
    uint64_t _audioSyncSkips;  /* pkts dropped while waiting for MP2/ADTS sync */
    uint64_t _audioSyncRecover;/* times we resumed after sync */
    BOOL _audioSkipUntilSync;  /* after Invalid data: wait for frame sync */
    int _audioLastErr;
    int _audioPeakQueue;
    /* Multi-thread pipeline (read/demux on playQueue). */
    PacketQueue *_videoPktQ;
    PacketQueue *_audioPktQ;
    PlaybackClock *_avClock;
    AVRational _videoTimeBase;
    AVRational _audioTimeBase;
    BOOL _videoPipeActive;
    BOOL _audioPipeActive;
    int _framesPresented; /* updated on video decode thread */
    uint64_t _displayGen; /* coalesce main-thread presents (drop superseded) */
    /* Active program PIDs (for single-program TS recording). */
    uint16_t _playServiceId;
    uint16_t _playVideoPid;
    uint16_t _playAudioPid;
    uint16_t _playPmtPid;
    uint16_t _playPcrPid;
    /* MPEG-TS recording (demux-aligned packets). */
    NSLock *_recLock;
    FILE *_recFile;
    uint64_t _recBytes;
    BOOL _recWaitKey;              /* TV: buffer until video RAP/keyframe */
    NSMutableData *_recPending;    /* TS held before first keyframe */
    CFAbsoluteTime _recArmAt;      /* when startRecording armed */
    BOOL _recFilterEnable;         /* drop other programs' PIDs */
    int _recNPids;
    uint16_t _recPids[kMaxFilterPids];
    uint16_t _recTsId;             /* transport_stream_id for rewritten PAT */
    uint8_t _recPatCC;             /* continuity for synthetic PAT packets */
}

- (instancetype)initWithDeviceManager:(DeviceManager *)deviceManager {
    self = [super init];
    if (self) {
        _deviceManager = deviceManager;
        _playQueue = dispatch_queue_create("com.dcdtv.read", DISPATCH_QUEUE_SERIAL);
        _videoDecodeQueue = dispatch_queue_create("com.dcdtv.video", DISPATCH_QUEUE_SERIAL);
        _audioDecodeQueue = dispatch_queue_create("com.dcdtv.audio", DISPATCH_QUEUE_SERIAL);
        _pcmQueue = [NSMutableArray array];
        _pcmLock = [[NSLock alloc] init];
        _pcmCarry = [NSMutableData data];
        _avClock = [[PlaybackClock alloc] init];
        _recLock = [[NSLock alloc] init];
        _volume = 1.f;
        _videoTimeBase = (AVRational){1, 90000};
        _audioTimeBase = (AVRational){1, 90000};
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

static void avio_tap_record(AVIOOpaque *o, const uint8_t *data, int len) {
    if (!o || !o->player || o->probePhase || !data || len <= 0)
        return;
    [o->player appendRecordingTS:data length:len];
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
        if (emit > 0) {
            avio_tap_record(o, buf, emit);
            return emit;
        }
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
                avio_tap_record(o, buf, emit);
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

- (NSUInteger)pcmQueuedBytes {
    [_pcmLock lock];
    NSUInteger n = _pcmCarry.length;
    for (NSData *d in _pcmQueue)
        n += d.length;
    [_pcmLock unlock];
    return n;
}

/** YES when we must not block picture on audio (device dead / timed out). */
- (BOOL)audioGateReleased {
    if (_audioOutputFailed) return YES;
    if (_audioRunning) return YES;
    if (_audioSetupAt > 0 && _audioPrebufferTimeoutSec > 0 &&
        (CFAbsoluteTimeGetCurrent() - _audioSetupAt) >= _audioPrebufferTimeoutSec)
        return YES;
    return NO;
}

/** Skip cavs work while prebuffering / below watermark (keep RAP so video can recover). */
- (BOOL)shouldDeferVideoPacket:(AVPacket *)pkt {
    if (!_audioQueue || !_swr) return NO;
    if (_audioOutputFailed) return NO;
    NSUInteger have = [self pcmQueuedBytes];
    if (!_audioRunning) {
        /* Hold until AQ starts — but never forever if device/start fails. */
        if ([self audioGateReleased]) return NO;
        return YES;
    }
    if (_audioWatermarkBytes <= 0 || have >= (NSUInteger)_audioWatermarkBytes)
        return NO;
    if (pkt && pkt->data && pkt->size > 0 &&
        ((pkt->flags & AV_PKT_FLAG_KEY) || avs_es_has_rap(pkt->data, pkt->size)))
        return NO;
    return YES;
}

- (void)markAudioOutputFailed:(OSStatus)st {
    if (_audioOutputFailed) return;
    _audioOutputFailed = YES;
    NSString *why = (st == kAudioQueueErr_InvalidDevice)
        ? @"系统音频输出设备无效/不可用"
        : [NSString stringWithFormat:@"AudioQueue 无法启动 (st=%d)", (int)st];
    [self emitUserLog:[NSString stringWithFormat:@"%@，改为无声播放画面", why]];
    [self emitDevLog:[NSString stringWithFormat:
                      @"audio output failed st=%d — release video gate (video-only)",
                      (int)st]];
}

- (void)startAudioQueueIfReady:(BOOL)force {
    if (_audioRunning || _audioOutputFailed || !_audioQueue || _aqBufferCount <= 0)
        return;
    NSUInteger have = [self pcmQueuedBytes];
    if (!force && have < (NSUInteger)_audioPrebufferBytes)
        return;
    if (have == 0 && !force)
        return;

    /* Reset queue state before priming — leftover enqueues after a failed Start
     * leave buffers "in queue" and cause BufferInQueue / InvalidDevice loops. */
    AudioQueueReset(_audioQueue);

    for (int i = 0; i < _aqBufferCount; i++) {
        AudioQueueBufferRef b = _aqBuffers[i];
        if (!b) continue;
        UInt32 filled = audio_fill_buffer(self, b);
        if (filled == 0) {
            /* Still dry — prime a short silence so Start does not fail empty. */
            int ch = _audioChannels > 0 ? _audioChannels : 1;
            UInt32 bpf = (UInt32)(2 * ch);
            UInt32 pad = b->mAudioDataBytesCapacity / 4;
            if (bpf) pad -= (pad % bpf);
            if (pad < bpf) pad = bpf;
            memset(b->mAudioData, 0, pad);
            filled = pad;
        }
        b->mAudioDataByteSize = filled;
        AudioQueueEnqueueBuffer(_audioQueue, b, 0, NULL);
    }
    AudioQueueSetParameter(_audioQueue, kAudioQueueParam_Volume, _volume);
    OSStatus st = AudioQueueStart(_audioQueue, NULL);
    _audioRunning = (st == noErr);
    double ms = (_audioSampleRate > 0 && _audioChannels > 0)
        ? (1000.0 * (double)have / (double)(_audioSampleRate * _audioChannels * 2))
        : 0;
    if (_audioRunning) {
        _audioStartFailCount = 0;
        [self emitDevLog:[NSString stringWithFormat:
                          @"AudioQueue Start ok (PCM≈%.0f ms, force=%d)",
                          ms, force ? 1 : 0]];
        return;
    }
    _audioStartFailCount++;
    [self emitDevLog:[NSString stringWithFormat:
                      @"AudioQueue Start fail (PCM≈%.0f ms, force=%d, st=%d, n=%d)",
                      ms, force ? 1 : 0, (int)st, _audioStartFailCount]];
    /* InvalidDevice: no usable default output on this Mac — unblock video. */
    if (st == kAudioQueueErr_InvalidDevice ||
        st == kAudioQueueErr_CannotStart ||
        _audioStartFailCount >= 3) {
        [self markAudioOutputFailed:st];
    }
}

- (void)setupAudioQueueRate:(int)rate
                   channels:(int)channels
               prebufferSec:(double)prebufferSec {
    if (_audioQueue) {
        AudioQueueStop(_audioQueue, true);
        AudioQueueDispose(_audioQueue, true);
        _audioQueue = NULL;
    }
    _aqBufferCount = 0;
    _audioRunning = NO;
    _audioOutputFailed = NO;
    _audioStartFailCount = 0;
    [_pcmLock lock];
    [_pcmQueue removeAllObjects];
    [_pcmCarry setLength:0];
    [_pcmLock unlock];
    _audioSampleRate = rate;
    _audioChannels = channels;
    if (prebufferSec < 0.05) prebufferSec = 0.05;
    _audioPrebufferSec = prebufferSec;
    _audioPrebufferTimeoutSec = prebufferSec + kAudioPrebufferTimeoutSlackSec;
    _audioPrebufferBytes = (int)(rate * channels * 2 * prebufferSec);
    _audioWatermarkBytes = (int)(rate * channels * 2 * kAudioWatermarkSec);
    if (_audioPrebufferBytes < 8192) _audioPrebufferBytes = 8192;
    if (_audioWatermarkBytes < 4096) _audioWatermarkBytes = 4096;
    _audioSetupAt = CFAbsoluteTimeGetCurrent();
    _audioSendFail = _audioRecvFail = _audioUnderruns = _audioDropChunks = 0;
    _audioDeferVideo = 0;
    _audioSyncSkips = _audioSyncRecover = 0;
    _audioSkipUntilSync = NO;
    _audioLastErr = 0;
    _audioPeakQueue = 0;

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
    /* ~43 ms @ 48 kHz stereo — large enough for one MP2/AAC frame after resample. */
    UInt32 frames = 2048;
    UInt32 bufSize = frames * (UInt32)channels * 2;
    _aqBufferCount = 0;
    for (int i = 0; i < kAudioQueueBufferCount; i++) {
        AudioQueueBufferRef b = NULL;
        if (AudioQueueAllocateBuffer(_audioQueue, bufSize, &b) != noErr || !b)
            break;
        _aqBuffers[i] = b;
        _aqBufferCount++;
    }
    /* Do not Start yet — wait for PCM prebuffer (or timeout). */
    [self emitDevLog:[NSString stringWithFormat:
                      @"AudioQueue ready %d Hz ch=%d buf=%u B ×%d (prebuffer %.0f ms, watermark %.0f ms)",
                      rate, channels, (unsigned)bufSize, _aqBufferCount,
                      _audioPrebufferSec * 1000.0, kAudioWatermarkSec * 1000.0]];
}

/** Fill one AQ buffer from carry + queued PCM chunks (may split oversized chunks). */
static UInt32 audio_fill_buffer(TSPlayer *selfRef, AudioQueueBufferRef buf) {
    UInt32 cap = buf->mAudioDataBytesCapacity;
    UInt32 bpf = 4; /* fallback stereo S16 */
    if (selfRef->_audioChannels > 0)
        bpf = (UInt32)(2 * selfRef->_audioChannels);
    /* Keep splits on sample-frame boundaries to avoid clicks. */
    if (bpf > 0 && cap >= bpf)
        cap -= (cap % bpf);
    UInt32 filled = 0;
    uint8_t *dst = (uint8_t *)buf->mAudioData;

    [selfRef->_pcmLock lock];
    /* Drain leftover from previous oversized chunk first */
    if (selfRef->_pcmCarry.length > 0) {
        if (selfRef->_pcmCarry.length < bpf) {
            /* Misaligned crumb — drop rather than stuck-carry forever. */
            [selfRef->_pcmCarry setLength:0];
        } else {
            NSUInteger n = MIN((NSUInteger)cap, selfRef->_pcmCarry.length);
            n -= (n % bpf);
            if (n > 0) {
                memcpy(dst, selfRef->_pcmCarry.bytes, n);
                filled = (UInt32)n;
            }
            if (n < selfRef->_pcmCarry.length) {
                NSData *rest = [selfRef->_pcmCarry subdataWithRange:NSMakeRange(n, selfRef->_pcmCarry.length - n)];
                [selfRef->_pcmCarry setData:rest];
            } else {
                [selfRef->_pcmCarry setLength:0];
            }
        }
    }
    while (filled < cap && selfRef->_pcmQueue.count > 0) {
        NSData *pcm = selfRef->_pcmQueue.firstObject;
        [selfRef->_pcmQueue removeObjectAtIndex:0];
        NSUInteger need = (NSUInteger)(cap - filled);
        need -= (need % bpf);
        if (need == 0) {
            /* Capacity left is < 1 frame — put chunk back and stop. */
            [selfRef->_pcmQueue insertObject:pcm atIndex:0];
            break;
        }
        if (pcm.length <= need) {
            memcpy(dst + filled, pcm.bytes, pcm.length);
            filled += (UInt32)pcm.length;
        } else {
            /* Take a frame-aligned prefix; carry the remainder. */
            NSUInteger take = need;
            memcpy(dst + filled, pcm.bytes, take);
            filled += (UInt32)take;
            [selfRef->_pcmCarry setData:[pcm subdataWithRange:NSMakeRange(take, pcm.length - take)]];
        }
    }
    int qDepth = (int)selfRef->_pcmQueue.count;
    if (qDepth > selfRef->_audioPeakQueue)
        selfRef->_audioPeakQueue = qDepth;
    [selfRef->_pcmLock unlock];

    if (filled == 0) {
        selfRef->_audioUnderruns++;
        memset(dst, 0, buf->mAudioDataBytesCapacity);
        /* Short silence pad — keeps AQ alive without a long mute burst */
        UInt32 pad = buf->mAudioDataBytesCapacity / 4;
        pad -= (pad % bpf);
        return pad > 0 ? pad : bpf;
    }
    return filled;
}

static void audioQueueCallback(void *user, AudioQueueRef q, AudioQueueBufferRef buf) {
    TSPlayer *selfRef = (__bridge TSPlayer *)user;
    buf->mAudioDataByteSize = audio_fill_buffer(selfRef, buf);
    AudioQueueEnqueueBuffer(q, buf, 0, NULL);
}

- (void)enqueuePCM:(const uint8_t *)data size:(int)size {
    if (!_audioQueue || size <= 0) return;
    NSData *pcm = [NSData dataWithBytes:data length:(NSUInteger)size];
    [_pcmLock lock];
    /* Drop oldest under backlog to avoid latency blow-up when BER causes bursty decode */
    while (_pcmQueue.count > 64) {
        [_pcmQueue removeObjectAtIndex:0];
        _audioDropChunks++;
    }
    [_pcmQueue addObject:pcm];
    if ((int)_pcmQueue.count > _audioPeakQueue)
        _audioPeakQueue = (int)_pcmQueue.count;
    [_pcmLock unlock];
    if (!_audioRunning)
        [self startAudioQueueIfReady:NO];
}

- (void)setVolume:(float)volume {
    if (volume < 0.f) volume = 0.f;
    if (volume > 1.f) volume = 1.f;
    _volume = volume;
    if (_audioQueue)
        AudioQueueSetParameter(_audioQueue, kAudioQueueParam_Volume, _volume);
}

- (void)teardownAudio {
    if (_audioQueue) {
        AudioQueueStop(_audioQueue, true);
        AudioQueueDispose(_audioQueue, true);
        _audioQueue = NULL;
    }
    _aqBufferCount = 0;
    _audioRunning = NO;
    _audioOutputFailed = NO;
    _audioStartFailCount = 0;
    if (_swr) {
        swr_free(&_swr);
        _swr = NULL;
    }
    [_pcmLock lock];
    [_pcmQueue removeAllObjects];
    [_pcmCarry setLength:0];
    [_pcmLock unlock];
}

#pragma mark - Public

- (void)setVideoControlsEnabledOnMain:(BOOL)enabled {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.videoView.videoControlsEnabled = enabled;
    });
}

- (void)beginPlaybackSession:(Channel *)channel {
    self.stopRequested = NO;
    _stopFlag = 0;
    self.currentChannel = channel;
    self.playing = YES;
    _playServiceId = channel.serviceId;
    _playVideoPid = channel.videoPid;
    _playAudioPid = channel.audioPid;
    _playPmtPid = channel.pmtPid;
    _playPcrPid = 0;
    /* Radio: disable fullscreen / aspect until a TV session. */
    [self setVideoControlsEnabledOnMain:!channel.isRadio];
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
    [self stopRecording];
    _playServiceId = 0;
    _playVideoPid = 0;
    _playAudioPid = 0;
    _playPmtPid = 0;
    _playPcrPid = 0;
    [self setVideoControlsEnabledOnMain:NO];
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
    [self closePacketQueues]; /* wake decode threads blocked on pop */
}

- (void)stop {
    [self requestStop];
    dispatch_sync(self.playQueue, ^{});
    /* Decode threads are joined at end of runPlaybackForChannel on playQueue. */
    self.abortRequested = NO;
    [self stopRecording];
    [self.videoView clearFrame];
    self.videoView.videoControlsEnabled = NO;
}

#pragma mark - TS recording

+ (NSString *)defaultRecordingDirectory {
    NSString *home = NSHomeDirectory();
    return [home stringByAppendingPathComponent:@"Downloads/DTVPlayer"];
}

+ (NSString *)sanitizeFilename:(NSString *)name {
    if (name.length == 0) return @"channel";
    NSCharacterSet *bad = [NSCharacterSet characterSetWithCharactersInString:@"/\\?%*|\"<>:"];
    NSArray *parts = [name componentsSeparatedByCharactersInSet:bad];
    NSString *s = [parts componentsJoinedByString:@"_"];
    s = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (s.length == 0) s = @"channel";
    if (s.length > 80) s = [s substringToIndex:80];
    return s;
}

static const NSUInteger kRecPendingMaxBytes = 3 * 1024 * 1024; /* ~3 MB pre-key buffer */
static const CFTimeInterval kRecKeyTimeoutSec = 8.0;

static uint32_t rec_crc32_mpeg(const uint8_t *data, size_t len) {
    uint32_t crc = 0xFFFFFFFF;
    for (size_t i = 0; i < len; i++) {
        crc ^= ((uint32_t)data[i]) << 24;
        for (int b = 0; b < 8; b++) {
            if (crc & 0x80000000)
                crc = (crc << 1) ^ 0x04C11DB7;
            else
                crc <<= 1;
        }
    }
    return crc;
}

/** One 188-byte TS packet: PAT listing only (serviceId → pmtPid). */
static void rec_build_single_pat(uint8_t out[188], uint16_t tsId,
                                 uint16_t serviceId, uint16_t pmtPid, uint8_t cc) {
    memset(out, 0xFF, 188);
    out[0] = 0x47;
    out[1] = 0x40; /* PUSI, PID=0 */
    out[2] = 0x00;
    out[3] = (uint8_t)(0x10 | (cc & 0x0F)); /* payload only */
    out[4] = 0x00; /* pointer_field */

    uint8_t *s = out + 5;
    s[0] = 0x00; /* table_id = PAT */
    s[1] = 0xB0; /* SSI=1, section_length high */
    s[2] = 0x0D; /* section_length = 13 (ts_id..CRC) */
    s[3] = (uint8_t)((tsId >> 8) & 0xFF);
    s[4] = (uint8_t)(tsId & 0xFF);
    s[5] = 0xC1; /* version=0, current_next=1 */
    s[6] = 0x00; /* section_number */
    s[7] = 0x00; /* last_section_number */
    s[8] = (uint8_t)((serviceId >> 8) & 0xFF);
    s[9] = (uint8_t)(serviceId & 0xFF);
    s[10] = (uint8_t)(0xE0 | ((pmtPid >> 8) & 0x1F));
    s[11] = (uint8_t)(pmtPid & 0xFF);
    uint32_t crc = rec_crc32_mpeg(s, 12);
    s[12] = (uint8_t)((crc >> 24) & 0xFF);
    s[13] = (uint8_t)((crc >> 16) & 0xFF);
    s[14] = (uint8_t)((crc >> 8) & 0xFF);
    s[15] = (uint8_t)(crc & 0xFF);
}

/** Peek transport_stream_id from an original PAT packet (best effort). */
static uint16_t rec_peek_pat_ts_id(const uint8_t *pkt) {
    if (!pkt || pkt[0] != 0x47) return 0;
    if ((pkt[1] & 0x40) == 0) return 0; /* need PUSI */
    int afc = (pkt[3] >> 4) & 0x3;
    int idx = 4;
    if (afc == 2 || afc == 3) {
        int afl = pkt[idx];
        idx += 1 + afl;
        if (idx >= 188) return 0;
    }
    if (afc == 0 || afc == 2) return 0; /* no payload */
    if (idx >= 188) return 0;
    int pointer = pkt[idx++];
    idx += pointer;
    if (idx + 5 >= 188) return 0;
    if (pkt[idx] != 0x00) return 0; /* not PAT */
    return (uint16_t)((pkt[idx + 3] << 8) | pkt[idx + 4]);
}

- (void)recAddPidLocked:(uint16_t)pid {
    if (pid == 0 || pid == 0x1FFF) return;
    if (_recNPids >= kMaxFilterPids) return;
    for (int i = 0; i < _recNPids; i++) {
        if (_recPids[i] == pid) return;
    }
    _recPids[_recNPids++] = pid;
}

- (void)recRebuildAllowlistLocked {
    _recNPids = 0;
    memset(_recPids, 0, sizeof(_recPids));
    /* Always keep PAT (pid 0) via recPidAllowed; list program ES + PMT (+ PCR). */
    [self recAddPidLocked:_playPmtPid];
    [self recAddPidLocked:_playVideoPid];
    [self recAddPidLocked:_playAudioPid];
    [self recAddPidLocked:_playPcrPid];
    Channel *ch = self.currentChannel;
    if (ch) {
        if (ch.serviceId > 0) _playServiceId = ch.serviceId;
        [self recAddPidLocked:ch.pmtPid];
        [self recAddPidLocked:ch.videoPid];
        [self recAddPidLocked:ch.audioPid];
    }
    _recFilterEnable = (_recNPids > 0);
}

- (BOOL)recPidAllowedLocked:(uint16_t)pid {
    if (!_recFilterEnable) return YES;
    if (pid == 0) return YES;       /* PAT — rewritten to single program */
    if (pid == 0x1FFF) return NO;   /* null */
    for (int i = 0; i < _recNPids; i++) {
        if (_recPids[i] == pid) return YES;
    }
    return NO;
}

/**
 * Keep only current program PMT/V/A(/PCR).
 * PID 0 (PAT): replace with a single-program PAT (drops other mux entries).
 */
- (int)recFilterPackets:(const uint8_t *)data length:(int)len
                    out:(uint8_t *)out outCap:(int)outCap {
    if (!data || !out || len < 188 || outCap < 188) return 0;
    uint16_t sid = _playServiceId;
    uint16_t pmt = _playPmtPid;
    if (sid == 0 && self.currentChannel.serviceId > 0)
        sid = self.currentChannel.serviceId;
    if (pmt == 0 && self.currentChannel.pmtPid > 0)
        pmt = self.currentChannel.pmtPid;
    BOOL rewritePat = (sid > 0 && pmt > 0);

    int outLen = 0;
    for (int off = 0; off + 188 <= len; off += 188) {
        if (data[off] != 0x47) continue;
        uint16_t pid = (uint16_t)(((data[off + 1] & 0x1F) << 8) | data[off + 2]);
        if (pid == 0) {
            if (!rewritePat) continue; /* no SID/PMT yet — omit multi-program PAT */
            /* Only on PUSI: one synthetic PAT; drop old multi-section tails. */
            if ((data[off + 1] & 0x40) == 0) continue;
            if (_recTsId == 0) {
                uint16_t peeked = rec_peek_pat_ts_id(data + off);
                if (peeked > 0) _recTsId = peeked;
            }
            if (outLen + 188 > outCap) break;
            rec_build_single_pat(out + outLen,
                                 _recTsId ? _recTsId : (uint16_t)1,
                                 sid, pmt, _recPatCC);
            _recPatCC = (uint8_t)((_recPatCC + 1) & 0x0F);
            outLen += 188;
            continue;
        }
        if (![self recPidAllowedLocked:pid]) continue;
        if (outLen + 188 > outCap) break;
        memcpy(out + outLen, data + off, 188);
        outLen += 188;
    }
    return outLen;
}

- (void)recFlushPendingLocked {
    if (!_recFile || _recPending.length == 0) return;
    size_t n = fwrite(_recPending.bytes, 1, _recPending.length, _recFile);
    _recBytes += (uint64_t)n;
    [_recPending setLength:0];
}

- (void)appendRecordingTS:(const uint8_t *)data length:(int)len {
    if (!data || len <= 0) return;
    [_recLock lock];
    if (!_recFile) {
        [_recLock unlock];
        return;
    }

    /* Filter to current program before buffer/write (stack ≤ one AVIO emit). */
    uint8_t filtered[16384];
    int flen = len;
    const uint8_t *src = data;
    if (_recFilterEnable) {
        int cap = (int)sizeof(filtered);
        if (cap > len) cap = len;
        cap -= (cap % 188);
        flen = [self recFilterPackets:data length:len out:filtered outCap:cap];
        src = filtered;
        if (flen <= 0) {
            [_recLock unlock];
            return;
        }
    }

    if (_recWaitKey) {
        if (!_recPending)
            _recPending = [NSMutableData data];
        [_recPending appendBytes:src length:(NSUInteger)flen];
        /* Cap buffer; drop oldest 188-aligned prefix so PAT/PMT stay recent. */
        while (_recPending.length > kRecPendingMaxBytes) {
            NSUInteger drop = 188 * 64;
            if (drop > _recPending.length) drop = _recPending.length;
            drop -= (drop % 188);
            if (drop == 0) break;
            [_recPending replaceBytesInRange:NSMakeRange(0, drop) withBytes:NULL length:0];
        }
        /* Timeout: start without key so radio-like / stuck video still records. */
        if (_recArmAt > 0 &&
            (CFAbsoluteTimeGetCurrent() - _recArmAt) >= kRecKeyTimeoutSec) {
            _recWaitKey = NO;
            [self recFlushPendingLocked];
            [_recLock unlock];
            [self emitUserLog:@"录像等待关键帧超时，已开始写入"];
            return;
        }
        [_recLock unlock];
        return;
    }
    size_t n = fwrite(src, 1, (size_t)flen, _recFile);
    _recBytes += (uint64_t)n;
    [_recLock unlock];
}

/** Demux/play thread: refresh allowlist when V/A/PMT/PCR resolve. */
- (void)noteRecordingProgramPids {
    [_recLock lock];
    if (_recFile)
        [self recRebuildAllowlistLocked];
    [_recLock unlock];
}

/** Demux thread: first video key/RAP unlocks TS writing (pending PSI kept). */
- (void)noteRecordingKeyframe {
    [_recLock lock];
    if (!_recFile || !_recWaitKey) {
        [_recLock unlock];
        return;
    }
    _recWaitKey = NO;
    [self recFlushPendingLocked];
    uint64_t bytes = _recBytes;
    [_recLock unlock];
    [self emitUserLog:@"录像已从关键帧开始写入"];
    [self emitDevLog:[NSString stringWithFormat:
                      @"recording keyframe unlock, flushed %llu B pending+live",
                      (unsigned long long)bytes]];
}

- (BOOL)startRecording:(NSError **)error {
    if (!self.isPlaying) {
        if (error) {
            *error = [NSError errorWithDomain:@"DTVPlayer"
                                         code:1
                                     userInfo:@{NSLocalizedDescriptionKey: @"请先开始播放再录像"}];
        }
        return NO;
    }
    [_recLock lock];
    if (_recFile) {
        [_recLock unlock];
        if (error) {
            *error = [NSError errorWithDomain:@"DTVPlayer"
                                         code:2
                                     userInfo:@{NSLocalizedDescriptionKey: @"已在录像中"}];
        }
        return NO;
    }

    NSString *dir = [[self class] defaultRecordingDirectory];
    NSError *dirErr = nil;
    if (![[NSFileManager defaultManager] createDirectoryAtPath:dir
                                   withIntermediateDirectories:YES
                                                    attributes:nil
                                                         error:&dirErr]) {
        [_recLock unlock];
        if (error) *error = dirErr;
        return NO;
    }

    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    fmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    fmt.dateFormat = @"yyyyMMdd_HHmmss";
    NSString *stamp = [fmt stringFromDate:[NSDate date]];
    NSString *base = [[self class] sanitizeFilename:self.currentChannel.name ?: @"channel"];
    NSString *freq = self.currentChannel.frequencyMHzString ?: @"";
    NSString *file = [NSString stringWithFormat:@"%@_%@_%@.ts", base, freq, stamp];
    file = [file stringByReplacingOccurrencesOfString:@" " withString:@""];
    NSString *path = [dir stringByAppendingPathComponent:file];

    FILE *fp = fopen(path.fileSystemRepresentation, "wb");
    if (!fp) {
        [_recLock unlock];
        if (error) {
            *error = [NSError errorWithDomain:NSPOSIXErrorDomain
                                         code:errno
                                     userInfo:@{NSLocalizedDescriptionKey:
                                                    [NSString stringWithFormat:@"无法创建文件: %@", path]}];
        }
        return NO;
    }
    _recFile = fp;
    _recBytes = 0;
    _recPending = [NSMutableData data];
    /* TV waits for RAP; radio / audio-only starts immediately. */
    _recWaitKey = !self.currentChannel.isRadio;
    _recArmAt = CFAbsoluteTimeGetCurrent();
    _recPatCC = 0;
    _recTsId = 0;
    if (_playServiceId == 0 && self.currentChannel.serviceId > 0)
        _playServiceId = self.currentChannel.serviceId;
    [self recRebuildAllowlistLocked];
    self.recording = YES;
    self.recordingPath = path;
    BOOL waitKey = _recWaitKey;
    int nPids = _recNPids;
    uint16_t sid = _playServiceId ?: self.currentChannel.serviceId;
    uint16_t vPid = _playVideoPid ?: self.currentChannel.videoPid;
    uint16_t aPid = _playAudioPid ?: self.currentChannel.audioPid;
    uint16_t pmt = _playPmtPid ?: self.currentChannel.pmtPid;
    [_recLock unlock];

    if (waitKey) {
        [self emitUserLog:[NSString stringWithFormat:@"开始录像（等待关键帧）→ %@", path]];
    } else {
        [self emitUserLog:[NSString stringWithFormat:@"开始录像（当前节目 TS）→ %@", path]];
    }
    [self emitDevLog:[NSString stringWithFormat:
                      @"recording armed path=%@ waitKey=%d filter=%d SID=%u V=%u A=%u PMT=%u (PAT rewrite)",
                      path, waitKey ? 1 : 0, nPids, sid, vPid, aPid, pmt]];
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([self.delegate respondsToSelector:@selector(player:didChangeRecording:path:)]) {
            [self.delegate player:self didChangeRecording:YES path:path];
        }
    });
    return YES;
}

- (void)stopRecording {
    NSString *path = nil;
    uint64_t bytes = 0;
    [_recLock lock];
    if (_recFile) {
        /* If still waiting for key, flush whatever we buffered (best effort). */
        if (_recWaitKey)
            [self recFlushPendingLocked];
        fflush(_recFile);
        fclose(_recFile);
        _recFile = NULL;
        path = self.recordingPath;
        bytes = _recBytes;
    }
    _recWaitKey = NO;
    _recPending = nil;
    _recArmAt = 0;
    _recFilterEnable = NO;
    _recNPids = 0;
    _recTsId = 0;
    _recPatCC = 0;
    BOOL was = self.isRecording;
    self.recording = NO;
    [_recLock unlock];
    if (!was) return;

    [self emitUserLog:[NSString stringWithFormat:@"停止录像（%.1f MB）%@",
                       bytes / (1024.0 * 1024.0), path ?: @""]];
    [self emitDevLog:[NSString stringWithFormat:@"recording stop bytes=%llu path=%@",
                      (unsigned long long)bytes, path ?: @""]];
    NSString *p = path;
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([self.delegate respondsToSelector:@selector(player:didChangeRecording:path:)]) {
            [self.delegate player:self didChangeRecording:NO path:p];
        }
    });
    self.recordingPath = nil;
}

#pragma mark - Decode helpers

- (void)configureCodecForResilience:(AVCodecContext *)ctx {
    if (!ctx) return;
    if (ctx->codec_type == AVMEDIA_TYPE_VIDEO) {
#if DTV_ALLOW_CORRUPT_VIDEO
        /* Show frames even if damaged; ignore many bitstream errors */
        ctx->flags |= AV_CODEC_FLAG_OUTPUT_CORRUPT;
        ctx->flags2 |= AV_CODEC_FLAG2_SHOW_ALL;
        ctx->err_recognition = 0;
#else
        ctx->flags &= ~AV_CODEC_FLAG_OUTPUT_CORRUPT;
        ctx->flags2 &= ~AV_CODEC_FLAG2_SHOW_ALL;
        ctx->err_recognition = AV_EF_CRCCHECK | AV_EF_BITSTREAM | AV_EF_BUFFER;
#endif
    } else {
        /* Audio: always tolerate BER — separate from the video macro. */
        ctx->flags |= AV_CODEC_FLAG_OUTPUT_CORRUPT;
        ctx->flags2 |= AV_CODEC_FLAG2_SHOW_ALL;
        ctx->err_recognition = 0;
    }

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

/**
 * AVS/AVS+ (and MPEG-2-compatible) aspect_ratio codes → display aspect (DAR).
 * Code 1 = square samples (DAR = width/height); 2=4:3, 3=16:9, 4=2.21:1.
 * FFmpeg cavs reads this field but never exports sample_aspect_ratio.
 */
static CGFloat dar_from_aspect_code(int code, int width, int height) {
    if (width <= 0 || height <= 0) return 0;
    switch (code) {
        case 1: return (CGFloat)width / (CGFloat)height;
        case 2: return 4.0 / 3.0;
        case 3: return 16.0 / 9.0;
        case 4: return 2.21;
        default: return 0;
    }
}

/** Human label for AVS/MPEG aspect_ratio code (no raw code / float). */
static NSString *dar_label_from_aspect_code(int code, int width, int height) {
    switch (code) {
        case 1: /* square samples → DAR = storage aspect */
            if (width > 0 && height > 0)
                return [NSString stringWithFormat:@"%d:%d", width, height];
            return @"正方形像素";
        case 2: return @"4:3";
        case 3: return @"16:9";
        case 4: return @"2.21:1";
        default: return @"未知";
    }
}

/** Parse AVS sequence header (00 00 01 B0) for aspect_ratio + size. Returns YES if found. */
static BOOL parse_avs_seq_header_dar(const uint8_t *data, int size,
                                     int *outCode, int *outW, int *outH) {
    if (!data || size < 12) return NO;
    int lim = size < 512 ? size : 512;
    for (int i = 0; i + 8 < lim; i++) {
        if (!(data[i] == 0x00 && data[i + 1] == 0x00 && data[i + 2] == 0x01 &&
              data[i + 3] == 0xB0))
            continue;
        /* Bitstream after start code — no EPB stripping needed for these fields. */
        const uint8_t *p = data + i + 4;
        int left = size - (i + 4);
        if (left < 8) return NO;
        /* profile(8) level(8) progressive(1) hsize(14) vsize(14)
         * chroma(2) sample_precision(3) aspect_ratio(4) … */
        /* Bit layout: profile(8) level(8) progressive(1) hsize(14) vsize(14)
         * chroma(2) sample_precision(3) aspect_ratio(4) … */
        int width = (int)(((p[2] & 0x7F) << 7) | (p[3] >> 1));
        int height = (int)(((p[3] & 0x01) << 13) | (p[4] << 5) | (p[5] >> 3));
        /* aspect starts at bit 50 → p[6] bits 5..2 */
        int aspect = (p[6] >> 2) & 0x0F;
        if (width <= 0 || height <= 0 || width > 4096 || height > 4096)
            return NO;
        if (outCode) *outCode = aspect;
        if (outW) *outW = width;
        if (outH) *outH = height;
        return YES;
    }
    return NO;
}

- (void)noteStreamDarFromPacket:(const uint8_t *)data size:(int)size {
    int code = 0, w = 0, h = 0;
    if (!parse_avs_seq_header_dar(data, size, &code, &w, &h))
        return;
    CGFloat dar = dar_from_aspect_code(code, w, h);
    if (dar < 0.1) return;
    if (_streamDarCode == code && _streamDar >= 0.1) {
        CGFloat delta = dar - _streamDar;
        if (delta < 0) delta = -delta;
        if (delta < 0.01) return;
    }
    _streamDar = dar;
    _streamDarCode = code;
    NSString *label = dar_label_from_aspect_code(code, w, h);
    [self emitDevLog:[NSString stringWithFormat:
                      @"码流显示比例 %@（%dx%d）", label, w, h]];
    [self emitUserLog:[NSString stringWithFormat:@"画面比例 %@", label]];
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
                          @"视频帧就绪 %dx%d pix_fmt=%d SAR=%d/%d streamDAR=%.3f",
                          frame->width, frame->height, (int)srcFmt,
                          frame->sample_aspect_ratio.num, frame->sample_aspect_ratio.den,
                          _streamDar]];
    }
    if (!*swsIO || !*rgbBufIO) return NO;

    uint8_t *dst[4] = { *rgbBufIO, NULL, NULL, NULL };
    int dstStride[4] = { frame->width * 3, 0, 0, 0 };
    int scaled = sws_scale(*swsIO, (const uint8_t * const *)frame->data, frame->linesize,
                           0, frame->height, dst, dstStride);
    if (scaled <= 0) return NO;

    NSData *rgb = [NSData dataWithBytes:*rgbBufIO length:(NSUInteger)(*rgbSizeIO)];

    /*
     * Display size: prefer bitstream DAR (AVS aspect_ratio — cavs does not
     * export SAR). Else frame/stream sample_aspect_ratio. Else pixel ratio.
     */
    CGFloat dispW = (CGFloat)frame->width;
    CGFloat dispH = (CGFloat)frame->height;
    AVRational sar = frame->sample_aspect_ratio;
    if (_streamDar >= 0.1) {
        dispH = (CGFloat)frame->height;
        dispW = _streamDar * dispH;
    } else if (sar.num > 0 && sar.den > 0 && !(sar.num == 1 && sar.den == 1)) {
        dispW = (CGFloat)frame->width * (CGFloat)sar.num / (CGFloat)sar.den;
        dispH = (CGFloat)frame->height;
    }
    if (dispW < 1) dispW = (CGFloat)frame->width;
    if (dispH < 1) dispH = (CGFloat)frame->height;

    double ptsSec = NAN;
    int64_t ts = frame->best_effort_timestamp;
    if (ts == AV_NOPTS_VALUE) ts = frame->pts;
    if (ts != AV_NOPTS_VALUE)
        ptsSec = ts * av_q2d(_videoTimeBase);

    [self syncAndDisplayRGB:rgb
                      width:frame->width
                     height:frame->height
               displayWidth:dispW
              displayHeight:dispH
                     ptsSec:ptsSec];
    return YES;
}

/** Hold/drop video vs master clock (audio PTS, else host-anchored media time). */
- (void)syncAndDisplayRGB:(NSData *)rgb
                    width:(int)width
                   height:(int)height
             displayWidth:(CGFloat)dispW
            displayHeight:(CGFloat)dispH
                   ptsSec:(double)ptsSec {
    if (!rgb || self.stopRequested) return;
    /* Hold picture briefly for audio prebuffer — never if AQ device is dead. */
    if (_audioQueue && !_audioRunning && ![self audioGateReleased])
        return;
    if (!isnan(ptsSec)) {
        if (!_avClock.hasAudioClock && !_avClock.hasSystemAnchor)
            [_avClock anchorSystemClockAtMediaSec:ptsSec];
        /* At most ~20ms wait — longer sleeps starved the cavs queue and caused drops. */
        CFAbsoluteTime waitDeadline = CFAbsoluteTimeGetCurrent() + kAVSyncMaxWaitSec;
        for (;;) {
            if (self.stopRequested) return;
            double master = [_avClock masterClockSec];
            if (isnan(master)) break;
            double delta = ptsSec - master;
            if (delta < -kAVSyncLateSec)
                return; /* far behind — drop to catch up */
            if (delta <= kAVSyncEarlySec)
                break; /* in window — show */
            if (CFAbsoluteTimeGetCurrent() >= waitDeadline)
                break; /* still early but don't block decode */
            double sleepSec = delta;
            if (sleepSec > 0.008) sleepSec = 0.008;
            if (sleepSec < 0.001) sleepSec = 0.001;
            usleep((useconds_t)(sleepSec * 1e6));
        }
    }
    VideoView *vv = self.videoView;
    uint64_t gen = ++_displayGen;
    CGFloat dw = dispW, dh = dispH;
    int w = width, h = height;
    NSData *rgbCopy = rgb;
    dispatch_async(dispatch_get_main_queue(), ^{
        /* Skip if a newer frame was already queued — keeps UI fluid under load. */
        if (gen != self->_displayGen) return;
        [vv displayRGBFrame:rgbCopy
                      width:w
                     height:h
               displayWidth:dw
              displayHeight:dh];
    });
    _framesPresented++;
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

/**
 * Find MPEG-1/2 Layer I/II/III frame sync (0xFFE..). Returns byte offset or -1.
 * Used after Invalid data so we do not flush/spam the decoder until a clean header.
 */
static int mpeg_audio_sync_offset(const uint8_t *data, int size) {
    if (!data || size < 4) return -1;
    int lim = size - 3;
    if (lim > 512) lim = 512;
    for (int i = 0; i < lim; i++) {
        if (data[i] != 0xFF) continue;
        if ((data[i + 1] & 0xE0) != 0xE0) continue;          /* 11-bit sync */
        int layer = (data[i + 1] >> 1) & 0x03;
        if (layer == 0) continue;                             /* reserved */
        int br = (data[i + 2] >> 4) & 0x0F;
        if (br == 0x0F) continue;                             /* bad bitrate */
        int sr = (data[i + 2] >> 2) & 0x03;
        if (sr == 0x03) continue;                             /* bad sample rate */
        return i;
    }
    return -1;
}

/** ADTS AAC sync (12-bit 0xFFF, layer bits 00). */
static int aac_adts_sync_offset(const uint8_t *data, int size) {
    if (!data || size < 7) return -1;
    int lim = size - 6;
    if (lim > 512) lim = 512;
    for (int i = 0; i < lim; i++) {
        if (data[i] != 0xFF) continue;
        if ((data[i + 1] & 0xF6) != 0xF0) continue; /* sync + layer=0 */
        return i;
    }
    return -1;
}

static int audio_es_sync_offset(enum AVCodecID codecId, const uint8_t *data, int size) {
    switch (codecId) {
        case AV_CODEC_ID_MP1:
        case AV_CODEC_ID_MP2:
        case AV_CODEC_ID_MP3:
            return mpeg_audio_sync_offset(data, size);
        case AV_CODEC_ID_AAC:
            return aac_adts_sync_offset(data, size);
        default:
            /* Unknown / LATM / PCM — assume PES already frame-aligned. */
            return (data && size > 0) ? 0 : -1;
    }
}

- (void)drainAudioFrames:(AVCodecContext *)actx
                  aframe:(AVFrame *)aframe
            decodeErrors:(int *)decodeErrors {
    if (!actx || !_swr) return;
    while (1) {
        int rret = avcodec_receive_frame(actx, aframe);
        if (rret == AVERROR(EAGAIN) || rret == AVERROR_EOF)
            break;
        if (rret < 0) {
            (*decodeErrors)++;
            _audioRecvFail++;
            _audioLastErr = rret;
            if (rret == AVERROR_INVALIDDATA)
                _audioSkipUntilSync = YES; /* resync on next clean header */
            if ((_audioRecvFail % 20) == 1) {
                char errbuf[64];
                av_strerror(rret, errbuf, sizeof(errbuf));
                [self emitDevLog:[NSString stringWithFormat:
                                  @"[audio] recvFail #%llu: %s",
                                  (unsigned long long)_audioRecvFail, errbuf]];
            }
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
            *decodeErrors = 0;
            /* Master clock ≈ audio playhead after this frame reaches AQ. */
            double sec = NAN;
            int64_t ts = aframe->best_effort_timestamp;
            if (ts == AV_NOPTS_VALUE) ts = aframe->pts;
            if (ts != AV_NOPTS_VALUE) {
                sec = ts * av_q2d(_audioTimeBase);
                if (aframe->sample_rate > 0)
                    sec += (double)aframe->nb_samples / (double)aframe->sample_rate;
            } else if (_audioSampleRate > 0 && _avClock.hasAudioClock) {
                double cur = [_avClock masterClockSec];
                if (!isnan(cur) && converted > 0)
                    sec = cur + (double)converted / (double)_audioSampleRate;
            }
            if (!isnan(sec))
                [_avClock updateAudioClockSec:sec];
        }
        av_freep(&outBuf);
    }
}

- (void)decodeAudioPacket:(AVPacket *)pkt
                    actx:(AVCodecContext *)actx
                  aframe:(AVFrame *)aframe
            decodeErrors:(int *)decodeErrors {
    if (!actx || !_swr || !pkt) return;

    /*
     * After Invalid data: do not keep flushing (destroys MP2 state / widens gaps).
     * Drop packets until a frame sync word appears, then flush once and resume.
     */
    AVPacket *sendPkt = pkt;
    AVPacket *trimmed = NULL;
    if (_audioSkipUntilSync) {
        int off = audio_es_sync_offset(actx->codec_id, pkt->data, pkt->size);
        if (off < 0) {
            _audioSyncSkips++;
            return;
        }
        avcodec_flush_buffers(actx);
        _audioSkipUntilSync = NO;
        _audioSyncRecover++;
        if ((_audioSyncRecover % 10) == 1) {
            [self emitDevLog:[NSString stringWithFormat:
                              @"[audio] sync recover #%llu off=%d skips=%llu codec=%d",
                              (unsigned long long)_audioSyncRecover, off,
                              (unsigned long long)_audioSyncSkips,
                              (int)actx->codec_id]];
        }
        if (off > 0) {
            trimmed = av_packet_clone(pkt);
            if (!trimmed) return;
            trimmed->data += off;
            trimmed->size -= off;
            sendPkt = trimmed;
        }
    }

    for (int attempt = 0; attempt < 4; attempt++) {
        int sret = avcodec_send_packet(actx, sendPkt);
        if (sret == 0) {
            [self drainAudioFrames:actx aframe:aframe decodeErrors:decodeErrors];
            if (trimmed) av_packet_free(&trimmed);
            return;
        }
        if (sret == AVERROR(EAGAIN)) {
            [self drainAudioFrames:actx aframe:aframe decodeErrors:decodeErrors];
            continue;
        }
        if (sret == AVERROR_EOF) {
            if (trimmed) av_packet_free(&trimmed);
            return;
        }
        (*decodeErrors)++;
        _audioSendFail++;
        _audioLastErr = sret;
        if ((_audioSendFail % 20) == 1) {
            char errbuf[64];
            av_strerror(sret, errbuf, sizeof(errbuf));
            [self emitDevLog:[NSString stringWithFormat:
                              @"[audio] sendFail #%llu: %s size=%d",
                              (unsigned long long)_audioSendFail, errbuf, sendPkt->size]];
        }
        if (sret == AVERROR_INVALIDDATA) {
            /* Soft recovery: wait for next sync; flush only then (above). */
            _audioSkipUntilSync = YES;
        } else if ((*decodeErrors % (kDecoderFlushEveryNErrors * 2)) == 0) {
            /* Non-INVALIDDATA: rare flush only. */
            avcodec_flush_buffers(actx);
        }
        if (trimmed) av_packet_free(&trimmed);
        return;
    }
    _audioSendFail++;
    if ((_audioSendFail % 20) == 1) {
        [self emitDevLog:[NSString stringWithFormat:
                          @"[audio] send EAGAIN give-up size=%d",
                          sendPkt->size]];
    }
    if (trimmed) av_packet_free(&trimmed);
}

#pragma mark - Decode threads

- (void)closePacketQueues {
    [_videoPktQ close];
    [_audioPktQ close];
}

- (void)joinDecodeThreads {
    if (_videoPipeActive) {
        dispatch_sync(self.videoDecodeQueue, ^{});
        _videoPipeActive = NO;
    }
    if (_audioPipeActive) {
        dispatch_sync(self.audioDecodeQueue, ^{});
        _audioPipeActive = NO;
    }
}

/**
 * Audio decode thread: pop compressed packets → MP2/AAC decode → PCM / AudioQueue.
 * Uses actx/_swr exclusively after start (demux must not touch them until join).
 */
- (void)runAudioDecodeLoopWithContext:(AVCodecContext *)actx {
    if (!actx) return;
    AVFrame *aframe = av_frame_alloc();
    int decodeErrors = 0;
    [self emitDevLog:@"音频解码线程启动"];
    while (!self.stopRequested && !_audioPktQ.isClosed) {
        PacketBox *box = [_audioPktQ popTimeoutMs:50];
        if (!box) continue;
        AVPacket *pkt = [box takePacket];
        if (!pkt) continue;
        [self decodeAudioPacket:pkt actx:actx aframe:aframe decodeErrors:&decodeErrors];
        if (!_audioRunning)
            [self startAudioQueueIfReady:NO];
        av_packet_free(&pkt);
    }
    av_frame_free(&aframe);
    [self emitDevLog:@"音频解码线程退出"];
}

/**
 * Video decode thread: pop packets → cavs decode → A/V sync → main-thread display.
 */
- (void)runVideoDecodeLoopWithContext:(AVCodecContext *)vctx diag:(MosaicDiag *)diag {
    if (!vctx) return;
    AVFrame *frame = av_frame_alloc();
    struct SwsContext *sws = NULL;
    uint8_t *rgbBuf = NULL;
    int rgbSize = 0;
    int decodeErrors = 0;
    BOOL skipUntilRap = NO;
    int invalidStreak = 0;
    int framesLocal = 0;
    [self emitDevLog:@"视频解码线程启动"];
    while (!self.stopRequested && !_videoPktQ.isClosed) {
        PacketBox *box = [_videoPktQ popTimeoutMs:50];
        if (!box) continue;
        AVPacket *pkt = [box takePacket];
        if (!pkt) continue;

        if (pkt->data && pkt->size > 0)
            [self noteStreamDarFromPacket:pkt->data size:pkt->size];

        if (skipUntilRap && framesLocal > 0) {
            BOOL isRap = (pkt->flags & AV_PKT_FLAG_KEY) ||
                         avs_es_has_rap(pkt->data, pkt->size);
            if (!isRap) {
                av_packet_free(&pkt);
                continue;
            }
            skipUntilRap = NO;
            invalidStreak = 0;
            avcodec_flush_buffers(vctx);
            [self emitDevLog:@"Invalid data 后等到 RAP，恢复送解"];
        }

        uint64_t failBefore = diag ? diag->sendFail : 0;
        BOOL ok = [self decodeVideoPacket:pkt vctx:vctx frame:frame sws:&sws
                                   rgbBuf:&rgbBuf rgbSize:&rgbSize
                             decodeErrors:&decodeErrors
                                     diag:diag];
        /*
         * Soft Invalid-data recovery: one bad packet is common on DTMB; flushing
         * immediately tears down cavs reference frames and widens freezes.
         * Wait for a short streak, then skip to next RAP (single flush there).
         */
        if (!ok && framesLocal > 0 && diag && diag->sendFail > failBefore &&
            diag->lastSendErr == AVERROR_INVALIDDATA) {
            invalidStreak++;
            if (invalidStreak >= 3 && !skipUntilRap) {
                skipUntilRap = YES;
                [self emitDevLog:@"连续 Invalid data，等待下一关键帧再恢复"];
            }
        } else if (ok) {
            invalidStreak = 0;
        }
        if (ok) {
            skipUntilRap = NO;
            framesLocal++;
            if (framesLocal == 1) {
                [self emitStatus:[NSString stringWithFormat:
                                  @"首帧已出（容错软解）"]];
                [self emitDevLog:[NSString stringWithFormat:
                    @"首帧诊断: sendFail=%llu recvFail=%llu corrupt帧=%llu",
                    diag ? (unsigned long long)diag->sendFail : 0ULL,
                    diag ? (unsigned long long)diag->recvFail : 0ULL,
                    diag ? (unsigned long long)diag->frameCorrupt : 0ULL]];
            }
        }
        av_packet_free(&pkt);
    }
    if (sws) sws_freeContext(sws);
    if (rgbBuf) av_free(rgbBuf);
    av_frame_free(&frame);
    [self emitDevLog:@"视频解码线程退出"];
}

- (void)startAudioPipeWithContext:(AVCodecContext *)actx
                         timeBase:(AVRational)tb {
    if (!actx || _audioPipeActive) return;
    _audioTimeBase = tb;
    _audioPktQ = [[PacketQueue alloc] initWithCapacity:kAudioPktQueueCap name:@"audio"];
    _audioPipeActive = YES;
    AVCodecContext *ctx = actx;
    dispatch_async(self.audioDecodeQueue, ^{
        [self runAudioDecodeLoopWithContext:ctx];
    });
}

- (void)startVideoPipeWithContext:(AVCodecContext *)vctx
                         timeBase:(AVRational)tb
                             diag:(MosaicDiag *)diag {
    if (!vctx || _videoPipeActive) return;
    _videoTimeBase = tb;
    _videoPktQ = [[PacketQueue alloc] initWithCapacity:kVideoPktQueueCap name:@"video"];
    _videoPipeActive = YES;
    AVCodecContext *ctx = vctx;
    MosaicDiag *diagPtr = diag;
    dispatch_async(self.videoDecodeQueue, ^{
        [self runVideoDecodeLoopWithContext:ctx diag:diagPtr];
    });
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
            if (pcr > 0) _playPcrPid = pcr;
        } else {
            [self emitDevLog:[NSString stringWithFormat:
                              @"PMT重解析失败（pid=%u，采样 %lu B），继续用已存 PID 打开",
                              pmtPid, (unsigned long)sample.length]];
        }
        _playVideoPid = resolvedVideoPid;
        _playAudioPid = resolvedAudioPid;
        _playPmtPid = pmtPid;
        [self noteRecordingProgramPids];
        /* Drain a little so open sees fresh locked TS */
        uint8_t sink[8192];
        for (int i = 0; i < 4; i++)
            (void)[self.deviceManager readTS:sink length:sizeof(sink) timeoutMs:50];
    }

    AVIOOpaque opaque;
    memset(&opaque, 0, sizeof(opaque));
    opaque.mgr = self.deviceManager;
    opaque.player = self;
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
    [self setVideoControlsEnabledOnMain:!forbidVideo];

    /* Snapshot program PIDs for single-program recording filter. */
    if (channel.serviceId > 0) _playServiceId = channel.serviceId;
    if (resolvedVideoPid > 0) _playVideoPid = resolvedVideoPid;
    if (resolvedAudioPid > 0) _playAudioPid = resolvedAudioPid;
    if (pmtPid > 0) _playPmtPid = pmtPid;
    if (matchedProg) {
        if (matchedProg->program_num > 0)
            _playServiceId = (uint16_t)matchedProg->program_num;
        if (matchedProg->pmt_pid > 0)
            _playPmtPid = (uint16_t)matchedProg->pmt_pid;
        if (matchedProg->pcr_pid > 0 && matchedProg->pcr_pid != 0x1FFF)
            _playPcrPid = (uint16_t)matchedProg->pcr_pid;
    }
    if (vindex >= 0)
        _playVideoPid = (uint16_t)(fmt->streams[vindex]->id & 0x1FFF);
    if (aindex >= 0)
        _playAudioPid = (uint16_t)(fmt->streams[aindex]->id & 0x1FFF);
    [self noteRecordingProgramPids];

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
                    double prebuf = forbidVideo ? kAudioPrebufferSecRadio
                                               : kAudioPrebufferSecTV;
                    [self setupAudioQueueRate:outRate channels:outCh prebufferSec:prebuf];
                }
            } else {
                avcodec_free_context(&actx);
                actx = NULL;
            }
        }
    }

    AVPacket *pkt = av_packet_alloc();

    int consecutiveReadErrors = 0;
    int videoDecodeErrors = 0; /* demux-side unused; decode stats live in mosaic */
    int audioDecodeErrors = 0;
    int unlockStreak = 0;
    uint64_t demuxPackets = 0;
    uint64_t videoPackets = 0;
    uint64_t audioPackets = 0;
    uint64_t packetsOnCurrentVideo = 0;
    [candPkts removeAllObjects];
    [candBytes removeAllObjects];
    int sawSeqHeader = 0; /* AVS 0xB0 seen on current stream */
    _streamDar = 0;
    _streamDarCode = 0;
    _framesPresented = 0;
    _displayGen = 0;
    _videoPipeActive = NO;
    _audioPipeActive = NO;
    [_avClock reset];
    MosaicDiag mosaic = {0};
    mosaic.lastPts = AV_NOPTS_VALUE;
    MosaicDiag mosaicMark = {0}; /* snapshot for 1Hz deltas */
    CFAbsoluteTime lastSDTCheck = 0;
    BOOL sdtNamesPublished = NO;
    BOOL didPinStreamsAfterFrame = NO;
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

    /* Hand codecs to dedicated decode threads (AVFormat stays on this read thread). */
    if (actx && _swr) {
        AVRational tb = (aindex >= 0) ? fmt->streams[aindex]->time_base : (AVRational){1, 90000};
        [self startAudioPipeWithContext:actx timeBase:tb];
        [self emitDevLog:@"管线：读线程 + 音频解码线程"];
    }
    if (vctx && !forbidVideo) {
        AVRational tb = (vindex >= 0) ? fmt->streams[vindex]->time_base : (AVRational){1, 90000};
        [self startVideoPipeWithContext:vctx timeBase:tb diag:&mosaic];
        [self emitDevLog:@"管线：+ 视频解码线程"];
    } else if (forbidVideo) {
        [self emitDevLog:@"管线：广播模式（无视频解码线程）"];
    }

    [self emitDevLog:[NSString stringWithFormat:@"开始处理 %@%@ | 视频候选数=%lu",
                      channelTag, preview ? @" [预览]" : @"",
                      (unsigned long)videoCandidates.count]];
    [self emitDevLog:[NSString stringWithFormat:
                      @"DTV_ALLOW_CORRUPT_VIDEO=%d（%s将 CORRUPT 视频包装入解码器）",
                      DTV_ALLOW_CORRUPT_VIDEO,
                      DTV_ALLOW_CORRUPT_VIDEO ? "允许" : "禁止"]];
    [self emitDevLog:@"马赛克诊断：1Hz 分行 demux|decode|判定（CORRUPT包/坏帧/B0·B3·B6/PTS跳/resync）"];

    while (!self.stopRequested) {
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (self.playbackDeadline > 0 && now >= self.playbackDeadline) {
            [self emitUserLog:[NSString stringWithFormat:@"预览结束：%@", channelTag]];
            [self emitDevLog:[NSString stringWithFormat:@"预览时间到，结束 %@", channelTag]];
            break;
        }
        /* Don't block forever if audio never fills the prebuffer. */
        if (!_audioRunning && _audioQueue && _audioSetupAt > 0 &&
            _audioPrebufferTimeoutSec > 0 &&
            (now - _audioSetupAt) >= _audioPrebufferTimeoutSec) {
            [self startAudioQueueIfReady:YES];
        }

        /* USB/TS flowing but FFmpeg never emits a packet — typical after a failed
         * probe (programs=0) when mpegts_resync spins on non-seekable AVIO. */
        if (demuxPackets == 0 && _framesPresented == 0 &&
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
                int framesShown = _framesPresented;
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
                {
                    int qDepth = 0;
                    [_pcmLock lock];
                    qDepth = (int)_pcmQueue.count + (_pcmCarry.length > 0 ? 1 : 0);
                    [_pcmLock unlock];
                    char aerr[48] = "-";
                    if (_audioLastErr)
                        av_strerror(_audioLastErr, aerr, sizeof(aerr));
                    NSUInteger pcmBytes = [self pcmQueuedBytes];
                    double pcmMs = (_audioSampleRate > 0 && _audioChannels > 0)
                        ? (1000.0 * (double)pcmBytes /
                           (double)(_audioSampleRate * _audioChannels * 2))
                        : 0;
                    if (!_audioRunning && _audioQueue &&
                        _audioPrebufferTimeoutSec > 0 &&
                        (now - _audioSetupAt) >= _audioPrebufferTimeoutSec) {
                        [self startAudioQueueIfReady:YES];
                    }
                    [self emitDevLog:[NSString stringWithFormat:
                        @"[audio] run=%d q=%d peak=%d pcm=%.0fms underrun=%llu drop=%llu "
                        @"sendFail=%llu recvFail=%llu "
                        @"syncSkip=%llu syncOK=%llu waitSync=%d "
                        @"aPktQ=%lu vPktQ=%lu aErr=%d last=%s",
                        _audioRunning ? 1 : 0, qDepth, _audioPeakQueue, pcmMs,
                        (unsigned long long)_audioUnderruns,
                        (unsigned long long)_audioDropChunks,
                        (unsigned long long)_audioSendFail,
                        (unsigned long long)_audioRecvFail,
                        (unsigned long long)_audioSyncSkips,
                        (unsigned long long)_audioSyncRecover,
                        _audioSkipUntilSync ? 1 : 0,
                        (unsigned long)_audioPktQ.count,
                        (unsigned long)_videoPktQ.count,
                        audioDecodeErrors, aerr]];
                }
                lastStatusAt = now;
                lastUSBBytes = opaque.bytesFromUSB;
                lastDemuxBytes = opaque.bytesToDemux;
                lastFramesShown = _framesPresented;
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
                /* Audio: prefer sync-wait over repeated flush (MP2 bit-reservoir). */
                if (actx) {
                    if (ret == AVERROR_INVALIDDATA || ret == AVERROR(EINVAL))
                        _audioSkipUntilSync = YES;
                    else if ((consecutiveReadErrors % (kDecoderFlushEveryNErrors * 2)) == 0)
                        avcodec_flush_buffers(actx);
                }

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
        if (!forbidVideo && _framesPresented == 0 && pkt->stream_index >= 0 &&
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
        if (!forbidVideo && !vctx && !pinVideoPid && _framesPresented == 0 &&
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
                        if (!_videoPipeActive) {
                            AVRational tb = fmt->streams[vindex]->time_base;
                            [self startVideoPipeWithContext:vctx timeBase:tb diag:&mosaic];
                        }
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
        if (!forbidVideo && !pinVideoPid && !isCurrentVideo && _framesPresented == 0 &&
            !_videoPipeActive && vctx &&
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
            {
                uint16_t curV = (uint16_t)(fmt->streams[pkt->stream_index]->id & 0x1FFF);
                if (curV > 0 && curV != _playVideoPid) {
                    _playVideoPid = curV;
                    [self noteRecordingProgramPids];
                }
            }
            /* Unlock TS recording at first keyframe / AVS RAP (B0/B3). */
            if ((pkt->flags & AV_PKT_FLAG_KEY) ||
                avs_es_has_rap(pkt->data, pkt->size))
                [self noteRecordingKeyframe];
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
                [self noteStreamDarFromPacket:d size:sz];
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
                    (_framesPresented > 0 && (packetsOnCurrentVideo % 120) == 0)) {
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

            /* Ensure video pipe is running once we have a decoder. */
            if (!_videoPipeActive) {
                AVRational tb = (vindex >= 0) ? fmt->streams[vindex]->time_base
                                              : (AVRational){1, 90000};
                [self startVideoPipeWithContext:vctx timeBase:tb diag:&mosaic];
            }

            /* Demux → video decode thread (clone; original freed below). */
            if (_videoPktQ) {
#if !DTV_ALLOW_CORRUPT_VIDEO
                if (pkt->flags & AV_PKT_FLAG_CORRUPT) {
                    /* Drop before decode — counted above in mosaic.vPktCorrupt. */
                } else
#endif
                {
                    AVPacket *clone = av_packet_clone(pkt);
                    if (clone)
                        [_videoPktQ pushOwnedPacket:clone];
                }
            }

            if (!didPinStreamsAfterFrame && _framesPresented > 0) {
                didPinStreamsAfterFrame = YES;
                for (unsigned i = 0; i < fmt->nb_streams; i++) {
                    if ((int)i == vindex || (int)i == aindex)
                        fmt->streams[i]->discard = AVDISCARD_DEFAULT;
                    else
                        fmt->streams[i]->discard = AVDISCARD_ALL;
                }
                [self emitDevLog:[NSString stringWithFormat:
                                  @"首帧后钉流 V=#%d A=#%d resync=%d",
                                  vindex, aindex, opaque.totalResyncs]];
            } else if (_framesPresented == 0 && packetsOnCurrentVideo > 0 &&
                       (packetsOnCurrentVideo % 80) == 0) {
                /* Hot-switch only before video pipe owns vctx. */
                if (!_videoPipeActive && !pinVideoPid) {
                    int bestIdx = -1;
                    uint64_t bestBytes = 0;
                    for (NSNumber *k in candBytes) {
                        uint64_t b = candBytes[k].unsignedLongLongValue;
                        int si = k.intValue;
                        if (si == vindex) continue;
                        if (b > bestBytes) { bestBytes = b; bestIdx = si; }
                    }
                    uint64_t curBytes = candBytes[@(vindex)].unsignedLongLongValue;
                    if (bestIdx >= 0 && bestBytes > curBytes * 3 + 50000 &&
                        (unsigned)bestIdx < fmt->nb_streams) {
                        enum AVCodecID cid = fmt->streams[bestIdx]->codecpar->codec_id;
                        const AVCodec *vcodec = find_video_decoder_probed(cid, resolvedVideoStreamType,
                                                                          pkt->data, pkt->size);
                        if (vcodec) {
                            AVCodecContext *nv = avcodec_alloc_context3(vcodec);
                            if (cid != AV_CODEC_ID_NONE)
                                avcodec_parameters_to_context(nv, fmt->streams[bestIdx]->codecpar);
                            else {
                                nv->codec_id = vcodec->id;
                                nv->codec_type = AVMEDIA_TYPE_VIDEO;
                            }
                            [self configureCodecForResilience:nv];
                            if (avcodec_open2(nv, vcodec, NULL) == 0) {
                                avcodec_free_context(&vctx);
                                vctx = nv;
                                vindex = bestIdx;
                                packetsOnCurrentVideo = 0;
                                sawSeqHeader = 0;
                                [self emitStatus:[NSString stringWithFormat:
                                    @"切换视频 pid=%d codec=%s（%llu B vs %llu B）",
                                    fmt->streams[bestIdx]->id & 0x1FFF, vcodec->name,
                                    (unsigned long long)bestBytes,
                                    (unsigned long long)curBytes]];
                            } else {
                                avcodec_free_context(&nv);
                            }
                        }
                    }
                }
                [self emitStatus:[NSString stringWithFormat:
                                  @"已收 %llu 个视频包仍未出帧%@，等待关键帧…",
                                  (unsigned long long)videoPackets,
                                  sawSeqHeader ? @"" : @"（未见 AVS 序列头 B0）"]];
            }
        } else if (isAltVideo && _framesPresented == 0 && !_videoPipeActive &&
                   packetsOnCurrentVideo >= 20) {
            /* Jump to a PID that is actually carrying data (before pipe starts). */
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
                        [self emitStatus:[NSString stringWithFormat:
                            @"跟包切换视频 pid=%d codec=%s（%llu B）",
                            fmt->streams[alt]->id & 0x1FFF, vcodec->name,
                            (unsigned long long)altB]];
                        AVRational tb = fmt->streams[vindex]->time_base;
                        [self startVideoPipeWithContext:vctx timeBase:tb diag:&mosaic];
                        AVPacket *clone = av_packet_clone(pkt);
                        if (clone && _videoPktQ)
                            [_videoPktQ pushOwnedPacket:clone];
                        videoPackets++;
                        packetsOnCurrentVideo++;
                    } else {
                        avcodec_free_context(&nv);
                    }
                }
            }
        } else if (aindex >= 0 && pkt->stream_index == aindex && actx) {
            audioPackets++;
            if (!_audioPipeActive && _swr) {
                AVRational tb = fmt->streams[aindex]->time_base;
                [self startAudioPipeWithContext:actx timeBase:tb];
            }
            if (_audioPktQ) {
                AVPacket *clone = av_packet_clone(pkt);
                if (clone)
                    [_audioPktQ pushOwnedPacket:clone];
            }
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

    /* Stop decode threads before freeing codecs / format. */
    [self closePacketQueues];
    [self joinDecodeThreads];

    [self emitDevLog:[NSString stringWithFormat:
                      @"停止处理 %@ | 总帧=%d demux包=%llu USB=%llu KB TS对齐=%llu KB resync=%d "
                      @"vQdrop=%llu aQdrop=%llu",
                      channelTag, _framesPresented,
                      (unsigned long long)demuxPackets,
                      (unsigned long long)(opaque.bytesFromUSB / 1024),
                      (unsigned long long)(opaque.bytesToDemux / 1024),
                      opaque.totalResyncs,
                      (unsigned long long)_videoPktQ.dropped,
                      (unsigned long long)_audioPktQ.dropped]];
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

    av_packet_free(&pkt);

cleanup_codecs:
    [self closePacketQueues];
    [self joinDecodeThreads];
    if (vctx) avcodec_free_context(&vctx);
    if (actx) avcodec_free_context(&actx);
    [self teardownAudio];
    _videoPktQ = nil;
    _audioPktQ = nil;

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
