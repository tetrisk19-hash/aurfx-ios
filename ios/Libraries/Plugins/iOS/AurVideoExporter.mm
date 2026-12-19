// ============================================================================
//  AurVideoExporter.mm — on-device MP4 export (AVAssetWriter + CVPixelBuffer).
//
//  C# (AurFXiOSExport.cs) renders every frame, hands RGBA32 pixels (bottom-up,
//  as Unity's GetRawTextureData returns them) to `AurExpFrame`, then calls
//  `AurExpStop`. We flip rows vertically and convert RGBA -> BGRA (32BGRA
//  format is little-endian B,G,R,A — the format the hardware encoder accepts).
//
//  The video is written in parts. iOS stops the hardware encoder when the app
//  leaves the screen, which used to kill the whole export. Now the open part is
//  finished cleanly when the app is left (or every 240 frames), and the next
//  frame starts a new part. The finished parts are listed in a resume file, so
//  even after the app is closed, exporting the same project with the same
//  settings carries on from the last finished part (`AurExpResumeFrom`). At the
//  end the parts are joined, without re-encoding, into the requested file.
//
//  Compiled with ARC (-fobjc-arc in the Xcode project).
// ============================================================================

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreMedia/CoreMedia.h>

extern "C"
{
    int    AurExpStart(int w, int h, int fps, int hevc, long long bitrateBps, const char* outPath);
    void   AurExpFrame(const unsigned char* rgba, int len);
    int    AurExpBusy();
    void   AurExpStop(int cancel);
    int    AurExpState();
    int    AurExpResumeFrom(int totalFrames);
    int    AurExpPending(char* stem, int cap, float* frac);
    void   AurExpForceResume();
    const char* AurExpWhy();
    void   AurExpDiscard();
    void   AurExpLog(const char* fmt, ...);
}

static const int kIdle = 0, kRunning = 1, kDone = 2, kError = -1;
static const int kPartFrames = 240;   // a part is closed this often, so a crash loses at most this many frames
static const double kPartSecs = 12.0; // ...or after this long with at least kPartMin frames (slow exports: iOS can kill the app
static const int kPartMin = 15;       //    for memory without warning, and only finished parts survive that)

// Render preview (an output file named aurfx_rpreview*) keeps its parts in a folder of its own, so it never
// touches the parts of a real export that is paused or was left unfinished; it never resumes either.
static BOOL g_expPreview = NO;
// set by AurExpForceResume when the person tapped Resume: the next export picks up the saved parts even if the
// project file's fingerprint or the bitrate changed (opening the export screen saves the project again)
static BOOL g_expForce = NO;
static char g_expWhy[160] = "";
static BOOL g_expLastForce = NO;   // the running export came from a tapped Resume (only then is g_expWhy shown)

static NSString* AurExpDir()
{
    NSString* lib = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    NSString* d = [lib stringByAppendingPathComponent:g_expPreview ? @"AuraFXExport/Preview" : @"AuraFXExport"];
    [[NSFileManager defaultManager] createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:nil];
    return d;
}
static NSString* AurExpResumeFile() { return [AurExpDir() stringByAppendingPathComponent:@"resume.json"]; }

// "Untitled_7_20261215_100737.mp4" -> "Untitled_7": the same project exported again gets a new time stamp
static NSString* AurExpStem(NSString* outPath)
{
    NSString* n = outPath.lastPathComponent.stringByDeletingPathExtension;
    NSRegularExpression* re = [NSRegularExpression regularExpressionWithPattern:@"_\\d{8}_\\d{6}$" options:0 error:nil];
    return [re stringByReplacingMatchesInString:n options:0 range:NSMakeRange(0, n.length) withTemplate:@""];
}

// a fingerprint of the project file (Documents/**/<name>.json), so an edited project never reuses old frames
static NSString* AurExpProjectSig(NSString* stem)
{
    NSString* docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString* want = [stem stringByAppendingPathExtension:@"json"];
    NSDirectoryEnumerator* en = [[NSFileManager defaultManager] enumeratorAtPath:docs];
    NSString* found = nil; int seen = 0;
    for (NSString* rel in en)
    {
        if (++seen > 5000) break;
        if ([rel.lastPathComponent isEqualToString:want]) { found = rel; if ([rel.lowercaseString containsString:@"project"]) break; }
    }
    if (!found) return @"none";
    NSData* d = [NSData dataWithContentsOfFile:[docs stringByAppendingPathComponent:found]];
    uint64_t h = 1469598103934665603ULL; const uint8_t* b = (const uint8_t*)d.bytes;
    for (NSUInteger i = 0; i < d.length; i++) { h ^= b[i]; h *= 1099511628211ULL; }
    return [NSString stringWithFormat:@"%llx-%lu", h, (unsigned long)d.length];
}

@interface AurSegExporter : NSObject
@property (nonatomic) int state;
@end

@implementation AurSegExporter
{
    int _w, _h, _fps, _hevc; long long _bitrate;
    NSString* _outPath; NSString* _key; NSString* _stem;
    double _partT0;
    NSMutableArray<NSDictionary*>* _parts;     // finished parts: @{ @"file": name, @"frames": n }
    int _total;                                 // frames in the whole export (from C#), 0 until known
    NSArray<NSDictionary*>* _offer; int _offerTotal;   // parts left by an export of the same project
    AVAssetWriter* _writer; AVAssetWriterInput* _input; AVAssetWriterInputPixelBufferAdaptor* _adaptor;
    NSString* _partFile; int _partFrames;
    BOOL _force;
    int _nextPart;
    id _obs1, _obs2;
}

- (instancetype)initW:(int)w h:(int)h fps:(int)fps hevc:(int)hevc bitrate:(long long)br out:(NSString*)outPath
{
    if (!(self = [super init])) return nil;
    _w = w; _h = h; _fps = fps > 0 ? fps : 30; _hevc = hevc; _bitrate = br; _outPath = outPath;
    NSString* stem = AurExpStem(outPath);
    _stem = stem;
    _key = [NSString stringWithFormat:@"%@|%d|%d|%d|%d|%lld", stem, w, h, _fps, hevc, br];
    _parts = [NSMutableArray new];
    NSFileManager* fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:outPath.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
    [fm removeItemAtPath:outPath error:nil];

    // an unfinished export of the same project with the same settings: offer its parts
    NSDictionary* r = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:AurExpResumeFile()] ?: [NSData data] options:0 error:nil];
    BOOL keep = NO;
    BOOL force = g_expForce && !g_expPreview;   // a render preview leaves the request for the real export
    if (!g_expPreview) g_expForce = NO;
    _force = force;
    if (!g_expPreview) { g_expLastForce = force; g_expWhy[0] = 0; }
    // (the project fingerprint is the one saved with the parts, refreshed while it ran: the app's own autosave
    //  during the export doesn't count as an edit)
    if (!g_expPreview && [r isKindOfClass:[NSDictionary class]] && [r[@"parts"] isKindOfClass:[NSArray class]])
    {
        NSString* rk = [r[@"key"] isKindOfClass:[NSString class]] ? r[@"key"] : @"";
        // the key without its bitrate: stem|w|h|fps|hevc
        NSString* mine = [_key substringToIndex:[_key rangeOfString:@"|" options:NSBackwardsSearch].location];
        NSRange bar = [rk rangeOfString:@"|" options:NSBackwardsSearch];
        NSString* theirs = bar.location != NSNotFound ? [rk substringToIndex:bar.location] : rk;
        BOOL sameKey = force ? [theirs isEqualToString:mine] : [rk isEqualToString:_key];
        BOOL sameSig = force || [r[@"sig"] isEqual:AurExpProjectSig(stem)];
        if (!sameKey) snprintf(g_expWhy, sizeof g_expWhy, "export settings differ (%s vs %s)", rk.UTF8String ?: "", _key.UTF8String ?: "");
        else if (!sameSig) snprintf(g_expWhy, sizeof g_expWhy, "the project was changed");
        keep = sameKey && sameSig;
        if (keep)
            for (NSDictionary* p in r[@"parts"])
                if (![p isKindOfClass:[NSDictionary class]] || ![fm fileExistsAtPath:[AurExpDir() stringByAppendingPathComponent:p[@"file"] ?: @"-"]])
                { keep = NO; snprintf(g_expWhy, sizeof g_expWhy, "a saved part is missing"); break; }
        if (keep) { _offer = r[@"parts"]; _offerTotal = [r[@"total"] intValue]; }
        AurExpLog("R offer check: force=%d key=%d sig=%d keep=%d (%s | %s)\n", force, sameKey, sameSig, keep, rk.UTF8String ?: "", _key.UTF8String ?: "");
    }
    else if (force) snprintf(g_expWhy, sizeof g_expWhy, "no saved parts were found");
    if (!keep) [self dropOldParts];
    for (NSDictionary* p in _offer) _nextPart = MAX(_nextPart, [p[@"n"] intValue] + 1);

    __weak AurSegExporter* me = self;
    void (^leave)(NSNotification*) = ^(NSNotification* n) { [me leaving]; };
    _obs1 = [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:leave];
    _obs2 = [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:leave];
    _state = kRunning;
    // the first part is opened right away, so a broken encoder setup shows up as a failed start
    if (![self openPart]) _state = kError;
    return self;
}

- (void)dealloc
{
    if (_obs1) [[NSNotificationCenter defaultCenter] removeObserver:_obs1];
    if (_obs2) [[NSNotificationCenter defaultCenter] removeObserver:_obs2];
}

// every part file in the folder, except the ones listed in `keep`
- (void)dropOldParts
{
    NSFileManager* fm = [NSFileManager defaultManager];
    for (NSString* f in [fm contentsOfDirectoryAtPath:AurExpDir() error:nil])
        if ([f hasPrefix:@"part_"]) [fm removeItemAtPath:[AurExpDir() stringByAppendingPathComponent:f] error:nil];
    [fm removeItemAtPath:AurExpResumeFile() error:nil];
}

- (void)saveResume
{
    NSDictionary* r = @{ @"key": _key, @"total": @(_total), @"parts": _parts, @"out": _outPath, @"stem": _stem ?: @"", @"sig": AurExpProjectSig(_stem) };
    NSData* d = [NSJSONSerialization dataWithJSONObject:r options:0 error:nil];
    [d writeToFile:AurExpResumeFile() atomically:YES];
}

- (int)resumeFrom:(int)total
{
    @synchronized (self)
    {
        _total = total;
        int done = 0;
        // a tapped Resume also takes a different length (the frames already written start at the same place)
        if (_offer && (_offerTotal == total || _force) && _parts.count == 0 && _partFrames == 0)
        {
            for (NSDictionary* p in _offer) done += [p[@"frames"] intValue];
            if (done > 0 && done < total) { [_parts addObjectsFromArray:_offer]; AurExpLog("R resume at frame %d of %d (%d parts)\n", done, total, (int)_parts.count); }
            else { snprintf(g_expWhy, sizeof g_expWhy, "%d frames saved of %d", done, total); done = 0; }
        }
        else if (_offer)
            snprintf(g_expWhy, sizeof g_expWhy, _partFrames ? "frames were sent before resuming" : "the export length changed (%d vs %d frames)", _offerTotal, total);
        if (done == 0 && _offer)
        {
            // not the same export after all: throw its parts away (not the open one)
            NSFileManager* fm = [NSFileManager defaultManager];
            for (NSDictionary* p in _offer) [fm removeItemAtPath:[AurExpDir() stringByAppendingPathComponent:p[@"file"]] error:nil];
        }
        _offer = nil;
        [self saveResume];
        return done;
    }
}

- (BOOL)openPart
{
    NSString* name = [NSString stringWithFormat:@"part_%03d.mp4", _nextPart];
    NSString* path = [AurExpDir() stringByAppendingPathComponent:name];
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    NSError* err = nil;
    AVAssetWriter* wr = [[AVAssetWriter alloc] initWithURL:[NSURL fileURLWithPath:path] fileType:AVFileTypeMPEG4 error:&err];
    if (!wr) return NO;
    AVAssetWriterInput* vi = _hevc ? [self makeInput:AVVideoCodecTypeHEVC writer:wr] : nil;
    if (!vi) vi = [self makeInput:AVVideoCodecTypeH264 writer:wr];
    if (!vi) return NO;
    NSDictionary* pb = @{ (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA), (id)kCVPixelBufferWidthKey: @(_w), (id)kCVPixelBufferHeightKey: @(_h) };
    AVAssetWriterInputPixelBufferAdaptor* ad = [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:vi sourcePixelBufferAttributes:pb];
    if (!ad) return NO;
    [wr addInput:vi];
    if (![wr startWriting]) return NO;
    [wr startSessionAtSourceTime:kCMTimeZero];
    _writer = wr; _input = vi; _adaptor = ad; _partFile = name; _partFrames = 0; _nextPart++;
    _partT0 = CACurrentMediaTime();
    return YES;
}

- (AVAssetWriterInput*)makeInput:(NSString*)codec writer:(AVAssetWriter*)wr
{
    NSDictionary* vs = @{
        AVVideoCodecKey: codec, AVVideoWidthKey: @(_w), AVVideoHeightKey: @(_h),
        AVVideoColorPropertiesKey: @{ AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                                      AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                      AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2 },
        AVVideoCompressionPropertiesKey: @{ AVVideoAverageBitRateKey: @(_bitrate), AVVideoMaxKeyFrameIntervalKey: @(_fps * 2) }
    };
    AVAssetWriterInput* vi = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:vs];
    vi.expectsMediaDataInRealTime = NO;
    return [wr canAddInput:vi] ? vi : nil;
}

// finish the open part; a part with frames goes on the list (and into the resume file)
- (BOOL)closePart
{
    if (!_writer) return YES;
    AVAssetWriter* wr = _writer; NSString* file = _partFile; int n = _partFrames;
    _writer = nil; _input = nil; _adaptor = nil; _partFile = nil; _partFrames = 0;
    NSString* path = [AurExpDir() stringByAppendingPathComponent:file];
    if (n == 0 || wr.status != AVAssetWriterStatusWriting)
    {
        [wr cancelWriting];
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        AurExpLog("C part %s dropped (%d frames, status %d)\n", file.UTF8String, n, (int)wr.status);
        return n == 0;
    }
    [wr.inputs.firstObject markAsFinished];
    [wr endSessionAtSourceTime:CMTimeMake(n, _fps)];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [wr finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(sem); }];
    long late = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_SEC)));
    BOOL ok = late == 0 && wr.status == AVAssetWriterStatusCompleted;
    AurExpLog("C part %s closed: %d frames, ok=%d\n", file.UTF8String, n, ok);
    if (!ok) { [[NSFileManager defaultManager] removeItemAtPath:path error:nil]; return NO; }
    [_parts addObject:@{ @"file": file, @"frames": @(n), @"n": @(_nextPart - 1) }];
    [self saveResume];
    return YES;
}

// the app is leaving the screen: finish the open part while the encoder still runs
- (void)leaving
{
    @synchronized (self)
    {
        if (_state != kRunning || !_writer) return;
        UIApplication* app = [UIApplication sharedApplication];
        __block UIBackgroundTaskIdentifier bg = [app beginBackgroundTaskWithExpirationHandler:^{ [app endBackgroundTask:bg]; bg = UIBackgroundTaskInvalid; }];
        if (![self closePart]) _state = kError;   // frames already sent were lost: the export can't be whole
        if (_state == kRunning && _parts.count > 0)
        {
            // the app may save the project as it leaves: take the fingerprint again once that's done
            __weak AurSegExporter* me = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                AurSegExporter* s = me;
                if (s) @synchronized (s) { if (s.state == kRunning && !g_expPreview) [s saveResume]; }
                if (bg != UIBackgroundTaskInvalid) { [app endBackgroundTask:bg]; bg = UIBackgroundTaskInvalid; }
            });
            return;
        }
        if (bg != UIBackgroundTaskInvalid) [app endBackgroundTask:bg];
    }
}

- (int)framesDone
{
    int n = _partFrames;
    for (NSDictionary* p in _parts) n += [p[@"frames"] intValue];
    return n;
}

- (BOOL)inputReady { @synchronized (self) { return !_input || _input.isReadyForMoreMediaData; } }

- (BOOL)addFrame:(const unsigned char*)rgba len:(int)len
{
    @synchronized (self)
    {
        if (_state != kRunning) return NO;
        if (len < _w * _h * 4) { _state = kError; return NO; }
        if (!_writer && ![self openPart]) { _state = kError; return NO; }

        int guard = 0;
        while (!_input.isReadyForMoreMediaData && _writer.status == AVAssetWriterStatusWriting && guard++ < 4000)
            [NSThread sleepForTimeInterval:0.0005];
        if (!_input.isReadyForMoreMediaData || _writer.status != AVAssetWriterStatusWriting)
        {
            AurExpLog("X encoder not ready (status %d, %s)\n", (int)_writer.status, _writer.error.localizedDescription.UTF8String ?: "");
            _state = kError; return NO;
        }

        CVPixelBufferRef pb = NULL;
        if (_adaptor.pixelBufferPool) CVPixelBufferPoolCreatePixelBuffer(NULL, _adaptor.pixelBufferPool, &pb);
        if (!pb) CVPixelBufferCreate(NULL, _w, _h, kCVPixelFormatType_32BGRA, NULL, &pb);
        if (!pb) { _state = kError; return NO; }
        CVPixelBufferLockBaseAddress(pb, 0);
        unsigned char* base = (unsigned char*)CVPixelBufferGetBaseAddress(pb);
        if (!base) { CVPixelBufferUnlockBaseAddress(pb, 0); CVPixelBufferRelease(pb); _state = kError; return NO; }
        size_t dstRow = CVPixelBufferGetBytesPerRow(pb), srcRow = (size_t)_w * 4;
        for (int y = 0; y < _h; y++)
        {
            const uint32_t* s = (const uint32_t*)(rgba + (size_t)y * srcRow);
            uint32_t* d = (uint32_t*)(base + (size_t)(_h - 1 - y) * dstRow);
            for (int x = 0; x < _w; x++)
            {
                uint32_t v = s[x];   // bytes R,G,B,A -> B,G,R,A: swap the R and B bytes
                d[x] = (v & 0xFF00FF00u) | ((v & 0x000000FFu) << 16) | ((v & 0x00FF0000u) >> 16);
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, 0);
        BOOL ok = [_adaptor appendPixelBuffer:pb withPresentationTime:CMTimeMake(_partFrames, _fps)];
        CVPixelBufferRelease(pb);
        if (!ok)
        {
            AurExpLog("X append failed (status %d, %s)\n", (int)_writer.status, _writer.error.localizedDescription.UTF8String ?: "");
            _state = kError; return NO;
        }
        _partFrames++;
        BOOL full = _partFrames >= kPartFrames || (_partFrames >= kPartMin && CACurrentMediaTime() - _partT0 >= kPartSecs);
        if (full && ![self closePart]) { _state = kError; return NO; }
        return YES;
    }
}

// join the parts into the output file, without re-encoding
- (BOOL)join
{
    NSFileManager* fm = [NSFileManager defaultManager];
    [fm removeItemAtPath:_outPath error:nil];
    if (_parts.count == 0) return NO;
    if (_parts.count == 1)
        return [fm moveItemAtPath:[AurExpDir() stringByAppendingPathComponent:_parts[0][@"file"]] toPath:_outPath error:nil];

    AVMutableComposition* comp = [AVMutableComposition composition];
    AVMutableCompositionTrack* ct = [comp addMutableTrackWithMediaType:AVMediaTypeVideo preferredTrackID:kCMPersistentTrackID_Invalid];
    CMTime at = kCMTimeZero;
    for (NSDictionary* p in _parts)
    {
        AVURLAsset* a = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:[AurExpDir() stringByAppendingPathComponent:p[@"file"]]]
                                            options:@{ AVURLAssetPreferPreciseDurationAndTimingKey: @YES }];
        AVAssetTrack* t = [a tracksWithMediaType:AVMediaTypeVideo].firstObject;
        if (!t) return NO;
        CMTime len = CMTimeMake([p[@"frames"] intValue], _fps);
        if (CMTIME_COMPARE_INLINE(len, >, a.duration)) len = a.duration;
        if (![ct insertTimeRange:CMTimeRangeMake(kCMTimeZero, len) ofTrack:t atTime:at error:nil]) return NO;
        at = CMTimeAdd(at, len);
    }
    AVAssetExportSession* ex = [[AVAssetExportSession alloc] initWithAsset:comp presetName:AVAssetExportPresetPassthrough];
    if (!ex) return NO;
    ex.outputURL = [NSURL fileURLWithPath:_outPath];
    ex.outputFileType = AVFileTypeMPEG4;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [ex exportAsynchronouslyWithCompletionHandler:^{ dispatch_semaphore_signal(sem); }];
    long late = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(120 * NSEC_PER_SEC)));
    BOOL ok = late == 0 && ex.status == AVAssetExportSessionStatusCompleted;
    AurExpLog("J joined %d parts: ok=%d %s\n", (int)_parts.count, ok, ex.error.localizedDescription.UTF8String ?: "");
    return ok;
}

- (int)finish:(BOOL)cancel
{
    @synchronized (self)
    {
        if (_state != kRunning)
        {
            if (cancel) { [_writer cancelWriting]; _writer = nil; [self dropOldParts]; }
            return _state;
        }
        if (cancel)
        {
            // cancelled on purpose: nothing to carry on from (only a closed or killed app resumes)
            if (_writer) [_writer cancelWriting];
            _writer = nil; _input = nil; _adaptor = nil; _partFrames = 0;
            [self dropOldParts];
            _state = kDone;
            return _state;
        }
        BOOL ok = [self closePart] && [self join];
        if (ok) [self dropOldParts];
        _state = ok ? kDone : kError;
        return _state;
    }
}
@end

static AurSegExporter* g = nil;

extern "C"
{
    int AurExpStart(int w, int h, int fps, int hevc, long long bitrateBps, const char* outPath)
    {
        if (g) { [g finish:YES]; g = nil; }
        if (!outPath) return -1;
        NSString* path = [NSString stringWithUTF8String:outPath];
        if (!path) return -1;
        g_expPreview = [path.lastPathComponent hasPrefix:@"aurfx_rpreview"];
        @autoreleasepool { g = [[AurSegExporter alloc] initW:(w & ~1) h:(h & ~1) fps:fps hevc:hevc bitrate:bitrateBps out:path]; }
        return g.state == kRunning ? 0 : -1;
    }

    // frames an earlier, unfinished export of this project already wrote (0 = start at the beginning)
    int AurExpResumeFrom(int totalFrames) { return g ? [g resumeFrom:totalFrames] : 0; }

    // the person tapped Resume: the next AurExpStart takes the saved parts of the same project and size
    void AurExpForceResume() { g_expForce = YES; g_expWhy[0] = 0; }

    // why the last resume didn't pick up the saved parts ("" if it did or nothing was asked)
    const char* AurExpWhy() { return g_expLastForce ? g_expWhy : ""; }

    void AurExpFrame(const unsigned char* rgba, int len)
    {
        if (g) { @autoreleasepool { [g addFrame:rgba len:len]; } }
    }

    int AurExpBusy()
    {
        // a dead exporter is never "busy" — the caller checks AurExpState and stops
        if (!g || g.state != kRunning) return 0;
        return [g inputReady] ? 0 : 1;
    }

    void AurExpStop(int cancel)
    {
        if (g) @autoreleasepool { [g finish:(BOOL)cancel]; }
    }

    int AurExpState()
    {
        return g ? g.state : kIdle;
    }

    // an export that was left unfinished (the app was closed or killed): 1 and its project name and progress
    int AurExpPending(char* stem, int cap, float* frac)
    {
        if (g && g.state == kRunning) return 0;
        BOOL prev = g_expPreview; g_expPreview = NO;
        NSDictionary* r = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:AurExpResumeFile()] ?: [NSData data] options:0 error:nil];
        int ok = 0;
        if ([r isKindOfClass:[NSDictionary class]] && [r[@"parts"] isKindOfClass:[NSArray class]] && [r[@"stem"] isKindOfClass:[NSString class]] && [r[@"stem"] length] > 0)
        {
            int done = 0, total = [r[@"total"] intValue]; BOOL files = YES;
            for (NSDictionary* p in r[@"parts"])
            {
                if (![p isKindOfClass:[NSDictionary class]] || ![[NSFileManager defaultManager] fileExistsAtPath:[AurExpDir() stringByAppendingPathComponent:p[@"file"] ?: @"-"]]) { files = NO; break; }
                done += [p[@"frames"] intValue];
            }
            if (files && done > 0 && total > done)
            {
                ok = 1;
                if (stem && cap > 0) snprintf(stem, cap, "%s", [r[@"stem"] UTF8String] ?: "");
                if (frac) *frac = (float)done / (float)total;
                if (![r[@"sig"] isEqual:AurExpProjectSig(r[@"stem"])]) ok = 2;   // the project was changed since
            }
        }
        g_expPreview = prev;
        return ok;
    }

    // throws away an unfinished export's parts
    void AurExpDiscard()
    {
        if (g && g.state == kRunning) return;
        BOOL prev = g_expPreview; g_expPreview = NO;
        NSFileManager* fm = [NSFileManager defaultManager];
        for (NSString* f in [fm contentsOfDirectoryAtPath:AurExpDir() error:nil])
            if ([f hasPrefix:@"part_"]) [fm removeItemAtPath:[AurExpDir() stringByAppendingPathComponent:f] error:nil];
        [fm removeItemAtPath:AurExpResumeFile() error:nil];
        g_expPreview = prev;
    }
}
