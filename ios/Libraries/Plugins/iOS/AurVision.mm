// AurVision.mm — on-device AI for the iPhone app:
//   · AurSegment: cuts people out of a picture (Vision person segmentation, iOS 15+)
//   · AurSpeak:   turns typed text into a voiceover file (AVSpeechSynthesizer)
#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <Vision/Vision.h>
#import <CoreVideo/CoreVideo.h>

extern "C" void UnitySendMessage(const char* obj, const char* method, const char* msg);

static VNSequenceRequestHandler* segHandler = nil;
static VNGeneratePersonSegmentationRequest* segReq = nil;
static CVPixelBufferRef segIn = NULL; static int segW = 0, segH = 0;

// rgba: w×h, rows bottom-up (as Unity reads them). mask: w×h bytes out, same order. 1 = done.
extern "C" int AurSegment(const unsigned char* rgba, int w, int h, unsigned char* mask, int quality)
{
    if (@available(iOS 15.0, *))
    {
        @autoreleasepool
        {
            if (!rgba || !mask || w < 8 || h < 8) return 0;
            if (segIn == NULL || segW != w || segH != h)
            {
                if (segIn) CVPixelBufferRelease(segIn);
                segIn = NULL;
                NSDictionary* att = @{ (id)kCVPixelBufferIOSurfacePropertiesKey: @{} };
                if (CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA, (__bridge CFDictionaryRef)att, &segIn) != kCVReturnSuccess) return 0;
                segW = w; segH = h;
            }
            CVPixelBufferLockBaseAddress(segIn, 0);
            unsigned char* base = (unsigned char*)CVPixelBufferGetBaseAddress(segIn); size_t bpr = CVPixelBufferGetBytesPerRow(segIn);
            for (int y = 0; y < h; y++)
            {
                const unsigned char* s = rgba + (size_t)(h - 1 - y) * w * 4; unsigned char* d = base + y * bpr;   // top row first
                for (int x = 0; x < w; x++, s += 4, d += 4) { d[0] = s[2]; d[1] = s[1]; d[2] = s[0]; d[3] = 255; }
            }
            CVPixelBufferUnlockBaseAddress(segIn, 0);
            if (!segReq) { segReq = [[VNGeneratePersonSegmentationRequest alloc] init]; segReq.outputPixelFormat = kCVPixelFormatType_OneComponent8; }
            segReq.qualityLevel = quality >= 2 ? VNGeneratePersonSegmentationRequestQualityLevelAccurate
                                : quality == 1 ? VNGeneratePersonSegmentationRequestQualityLevelBalanced : VNGeneratePersonSegmentationRequestQualityLevelFast;
            if (!segHandler) segHandler = [[VNSequenceRequestHandler alloc] init];
            NSError* err = nil;
            if (![segHandler performRequests:@[segReq] onCVPixelBuffer:segIn error:&err]) return 0;
            VNPixelBufferObservation* ob = (VNPixelBufferObservation*)segReq.results.firstObject;
            if (!ob) return 0;
            CVPixelBufferRef m = ob.pixelBuffer;
            CVPixelBufferLockBaseAddress(m, kCVPixelBufferLock_ReadOnly);
            const unsigned char* mb = (const unsigned char*)CVPixelBufferGetBaseAddress(m);
            size_t mw = CVPixelBufferGetWidth(m), mh = CVPixelBufferGetHeight(m), mr = CVPixelBufferGetBytesPerRow(m);
            for (int y = 0; y < h; y++)   // back to bottom-up, scaled to w×h (bilinear)
            {
                float fy = ((h - 1 - y) + 0.5f) * mh / (float)h - 0.5f; if (fy < 0) fy = 0; int y0 = (int)fy; int y1 = y0 + 1 < (int)mh ? y0 + 1 : y0; float ty = fy - y0;
                unsigned char* d = mask + (size_t)y * w;
                for (int x = 0; x < w; x++)
                {
                    float fx = (x + 0.5f) * mw / (float)w - 0.5f; if (fx < 0) fx = 0; int x0 = (int)fx; int x1 = x0 + 1 < (int)mw ? x0 + 1 : x0; float tx = fx - x0;
                    float a = mb[y0 * mr + x0] * (1 - tx) + mb[y0 * mr + x1] * tx, b = mb[y1 * mr + x0] * (1 - tx) + mb[y1 * mr + x1] * tx;
                    d[x] = (unsigned char)(a * (1 - ty) + b * ty);
                }
            }
            CVPixelBufferUnlockBaseAddress(m, kCVPixelBufferLock_ReadOnly);
            return 1;
        }
    }
    return 0;
}

// ---- voiceover ----
@interface AurTalkDone : NSObject <AVSpeechSynthesizerDelegate>
@property (copy) void (^onDone)(void);
@end
@implementation AurTalkDone
- (void)speechSynthesizer:(AVSpeechSynthesizer*)s didFinishSpeechUtterance:(AVSpeechUtterance*)u { void (^d)(void) = self.onDone; if (d) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), d); }
- (void)speechSynthesizer:(AVSpeechSynthesizer*)s didCancelSpeechUtterance:(AVSpeechUtterance*)u { [self speechSynthesizer:s didFinishSpeechUtterance:u]; }
@end
static AVSpeechSynthesizer* talker = nil; static AurTalkDone* talkDone = nil;
extern "C" void AurSpeak(const char* goC, const char* textC, const char* langC, int male, float rate, const char* dstC)
{
    NSString* go = [NSString stringWithUTF8String:goC ?: ""], *text = [NSString stringWithUTF8String:textC ?: ""];
    NSString* lang = [NSString stringWithUTF8String:langC ?: "en-US"], *dst = [NSString stringWithUTF8String:dstC ?: ""];
    void (^Reply)(NSString*) = ^(NSString* s) { dispatch_async(dispatch_get_main_queue(), ^{ UnitySendMessage(go.UTF8String, "OnVoiceover", s.UTF8String); }); };
    if (text.length == 0 || dst.length == 0) { Reply(@"error:Type something to say"); return; }
    if (@available(iOS 13.0, *))
    {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!talker) { talker = [[AVSpeechSynthesizer alloc] init]; talkDone = [AurTalkDone new]; talker.delegate = talkDone; }
            AVSpeechUtterance* u = [AVSpeechUtterance speechUtteranceWithString:text];
            AVSpeechSynthesisVoice* pick = nil, *any = nil;
            for (AVSpeechSynthesisVoice* v in [AVSpeechSynthesisVoice speechVoices])
            {
                if (![v.language isEqualToString:lang]) continue;
                if (!any || v.quality > any.quality) any = v;
                BOOL isMale = v.gender == AVSpeechSynthesisVoiceGenderMale;
                if ((male != 0) == isMale && (!pick || v.quality > pick.quality)) pick = v;
            }
            u.voice = pick ?: any ?: [AVSpeechSynthesisVoice voiceWithLanguage:lang];
            u.rate = AVSpeechUtteranceDefaultSpeechRate * (rate > 0.1f ? rate : 1.0f);
            if (u.rate > AVSpeechUtteranceMaximumSpeechRate) u.rate = AVSpeechUtteranceMaximumSpeechRate;
            NSURL* url = [NSURL fileURLWithPath:dst];
            [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
            __block AVAudioFile* file = nil; __block BOOL failed = NO, done = NO, wrote = NO;
            void (^Finish)(void) = ^{
                if (done) return; done = YES; file = nil;
                Reply(failed || !wrote ? @"error:Couldn't make the voice" : [@"file://" stringByAppendingString:dst]);
            };
            talkDone.onDone = Finish;
            [talker writeUtterance:u toBufferCallback:^(AVAudioBuffer* buf) {
                if (done) return;
                AVAudioPCMBuffer* pcm = (AVAudioPCMBuffer*)buf;
                if (![pcm isKindOfClass:[AVAudioPCMBuffer class]] || pcm.frameLength == 0) { dispatch_async(dispatch_get_main_queue(), Finish); return; }
                NSError* e = nil;
                if (!file) file = [[AVAudioFile alloc] initForWriting:url settings:pcm.format.settings commonFormat:pcm.format.commonFormat interleaved:pcm.format.isInterleaved error:&e];
                if (!file || ![file writeFromBuffer:pcm error:&e]) failed = YES; else wrote = YES;
            }];
        });
        return;
    }
    Reply(@"error:Voiceovers need iOS 13 or newer");
}

// ─────────────────────────────────────────────────────────────────────────────
// AurZoomAsk / AurZoomGot: which way Auto Twitch / Auto Aesthetic should zoom on a clip, from the camera's own motion
// (Apple's built-in optical flow, nothing downloaded). Settings were tuned on Big Buck Bunny, Blender films and two anime
// scenepacks: 32 frames over the first 1.6 s of the clip at 392x224, a zoom / rotation / pan fitted to the flow between
// each pair of frames, then
//   1. a clear camera zoom: total zoom > 5 % and the fit is good (> 0.2), before the first cut in the window;
//   2. a steady slow push: per-frame zooms (frames with a big change or a jump left out) mostly one way (90 %) and
//      adding up to > 1 %;
//   otherwise unsure ('N'), and Auto keeps its alternating zoom there.
// Runs one clip at a time on a background queue. AurZoomGot: 0 = not yet, 'I' / 'O' / 'N', -1 = couldn't read the clip.
#include <vector>
#include <algorithm>
#include <cmath>
#include <string>

static const int kAzW = 392, kAzH = 224, kAzN = 32;
static volatile int g_azRes[1024];
static volatile int g_azNext = 0, g_azGen = 0;
static double g_azK = 0.0;   // flow -> zoom factor (sign and size), found once from a picture zoomed by a known amount

static CVPixelBufferRef AzBuf()
{
    CVPixelBufferRef b = NULL;
    NSDictionary* att = @{ (id)kCVPixelBufferIOSurfacePropertiesKey: @{} };
    CVPixelBufferCreate(kCFAllocatorDefault, kAzW, kAzH, kCVPixelFormatType_32BGRA, (__bridge CFDictionaryRef)att, &b);
    return b;
}
// draws img stretched to kAzW x kAzH (zoomed by z about the centre) into b; gray (0-255) out, top row first
static bool AzDraw(CGImageRef img, double z, CVPixelBufferRef b, std::vector<float>* gray)
{
    if (img == NULL || b == NULL) return false;
    CVPixelBufferLockBaseAddress(b, 0);
    unsigned char* base = (unsigned char*)CVPixelBufferGetBaseAddress(b); size_t bpr = CVPixelBufferGetBytesPerRow(b);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(base, kAzW, kAzH, 8, bpr, cs, kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(cs);
    if (ctx == NULL) { CVPixelBufferUnlockBaseAddress(b, 0); return false; }
    CGContextSetInterpolationQuality(ctx, kCGInterpolationMedium);
    double w = kAzW * z, h = kAzH * z;
    CGContextDrawImage(ctx, CGRectMake((kAzW - w) / 2, (kAzH - h) / 2, w, h), img);
    CGContextRelease(ctx);
    if (gray != NULL)
    {
        gray->resize((size_t)kAzW * kAzH);
        for (int y = 0; y < kAzH; y++)
        {
            const unsigned char* p = base + y * bpr; float* g = gray->data() + (size_t)y * kAzW;
            for (int x = 0; x < kAzW; x++, p += 4) g[x] = 0.114f * p[0] + 0.587f * p[1] + 0.299f * p[2];
        }
    }
    CVPixelBufferUnlockBaseAddress(b, 0);
    return true;
}
// optical flow from a to b, fitted with u = s x - r y + tx, v = s y + r x + ty (x, y from the centre).
// s out (in the flow's own units; g_azK turns it into zoom per frame), fit = 1 - median |residual| / median |flow|.
static bool AzFlow(CVPixelBufferRef a, CVPixelBufferRef b, double* s, double* fit) API_AVAILABLE(ios(14.0))
{
    @autoreleasepool
    {
        VNGenerateOpticalFlowRequest* req = [[VNGenerateOpticalFlowRequest alloc] initWithTargetedCVPixelBuffer:b options:@{}];
        req.computationAccuracy = VNGenerateOpticalFlowRequestComputationAccuracyMedium;
        req.outputPixelFormat = kCVPixelFormatType_TwoComponent32Float;
        VNImageRequestHandler* h = [[VNImageRequestHandler alloc] initWithCVPixelBuffer:a options:@{}];
        NSError* err = nil;
        if (![h performRequests:@[req] error:&err]) return false;
        VNPixelBufferObservation* o = (VNPixelBufferObservation*)req.results.firstObject;
        if (o == nil || o.pixelBuffer == NULL) return false;
        CVPixelBufferRef f = o.pixelBuffer;
        if (CVPixelBufferGetPixelFormatType(f) != kCVPixelFormatType_TwoComponent32Float) return false;
        CVPixelBufferLockBaseAddress(f, kCVPixelBufferLock_ReadOnly);
        int W = (int)CVPixelBufferGetWidth(f), H = (int)CVPixelBufferGetHeight(f); size_t bpr = CVPixelBufferGetBytesPerRow(f);
        const unsigned char* base = (const unsigned char*)CVPixelBufferGetBaseAddress(f);
        int st = W > 200 ? 2 : 1;
        // the middle of the sampled grid, so x and y average to zero and the zoom doesn't pick up the pan
        double cx = ((W - 1) / st) * st / 2.0, cy = ((H - 1) / st) * st / 2.0;
        double sxu = 0, syv = 0, sxv = 0, syu = 0, sxx = 0, su = 0, sv = 0; long n = 0;
        for (int y = 0; y < H; y += st)
        {
            const float* p = (const float*)(base + y * bpr);
            double yy = y - cy;
            for (int x = 0; x < W; x += st)
            {
                double xx = x - cx, u = p[2 * x], v = p[2 * x + 1];
                if (!std::isfinite(u) || !std::isfinite(v)) continue;
                sxu += xx * u; syv += yy * v; sxv += xx * v; syu += yy * u; sxx += xx * xx + yy * yy; su += u; sv += v; n++;
            }
        }
        if (n < 100 || sxx <= 0) { CVPixelBufferUnlockBaseAddress(f, kCVPixelBufferLock_ReadOnly); return false; }
        double tx = su / n, ty = sv / n;
        // the grid is centred, so the zoom and rotation separate from the pan
        double ss = (sxu + syv) / sxx, rr = (sxv - syu) / sxx;
        std::vector<float> res, mag; res.reserve(2 * n); mag.reserve(2 * n);
        for (int y = 0; y < H; y += st)
        {
            const float* p = (const float*)(base + y * bpr);
            double yy = y - cy;
            for (int x = 0; x < W; x += st)
            {
                double xx = x - cx, u = p[2 * x], v = p[2 * x + 1];
                if (!std::isfinite(u) || !std::isfinite(v)) continue;
                res.push_back((float)fabs(u - (ss * xx - rr * yy + tx))); res.push_back((float)fabs(v - (ss * yy + rr * xx + ty)));
                mag.push_back((float)fabs(u)); mag.push_back((float)fabs(v));
            }
        }
        CVPixelBufferUnlockBaseAddress(f, kCVPixelBufferLock_ReadOnly);
        std::nth_element(res.begin(), res.begin() + res.size() / 2, res.end());
        std::nth_element(mag.begin(), mag.begin() + mag.size() / 2, mag.end());
        double mr = res[res.size() / 2], mm = mag[mag.size() / 2];
        *s = ss; *fit = 1.0 - mr / std::max(mm, 1e-3);
        return true;
    }
}
// once: zoom a busy test picture by 4 % and see what the flow says, so the sign and size of s don't depend on
// which way round Vision reports the flow or at what resolution
static bool AzCalibrate() API_AVAILABLE(ios(14.0))
{
    if (g_azK != 0.0) return true;
    const int w = 256, h = 160;
    std::vector<unsigned char> px((size_t)w * h * 4);
    unsigned int r = 12345;
    for (int by = 0; by < h; by += 8) for (int bx = 0; bx < w; bx += 8)
    {
        r = r * 1103515245u + 12345u; unsigned char c0 = (unsigned char)(r >> 16), c1 = (unsigned char)(r >> 8), c2 = (unsigned char)(r >> 24);
        for (int y = by; y < by + 8 && y < h; y++) for (int x = bx; x < bx + 8 && x < w; x++) { unsigned char* q = &px[((size_t)y * w + x) * 4]; q[0] = c0; q[1] = c1; q[2] = c2; q[3] = 255; }
    }
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(px.data(), w, h, 8, w * 4, cs, kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(cs);
    if (ctx == NULL) return false;
    CGImageRef img = CGBitmapContextCreateImage(ctx); CGContextRelease(ctx);
    CVPixelBufferRef a = AzBuf(), b = AzBuf();
    bool ok = AzDraw(img, 1.10, a, NULL) && AzDraw(img, 1.10 * 1.04, b, NULL);
    double s = 0, fit = 0;
    if (ok) ok = AzFlow(a, b, &s, &fit);
    CGImageRelease(img); if (a) CVPixelBufferRelease(a); if (b) CVPixelBufferRelease(b);
    if (!ok || fabs(s) < 0.004) return false;
    g_azK = 0.04 / s;
    NSLog(@"[AurZoom] calibration: s %.4f for a 4%% zoom (fit %.2f)", s, fit);
    return true;
}
static int AzDecide(NSString* url, double t0, double t1) API_AVAILABLE(ios(14.0))
{
    static NSString* s_url = nil; static AVURLAsset* s_asset = nil;
    if (s_asset == nil || ![s_url isEqualToString:url])
    {
        NSURL* u = [url hasPrefix:@"file://"] ? [NSURL URLWithString:url] : [NSURL fileURLWithPath:url];
        if (u == nil) return -1;
        s_asset = [AVURLAsset URLAssetWithURL:u options:nil]; s_url = [url copy];
    }
    AVURLAsset* asset = s_asset;
    double dur = CMTimeGetSeconds(asset.duration);
    if (!std::isfinite(dur) || dur <= 0 || [asset tracksWithMediaType:AVMediaTypeVideo].firstObject == nil) return -1;
    // two frames in (a cut on the first frame), then up to 1.6 s
    double a0 = t0 + 0.08, a1 = std::min(t1 - 0.04, a0 + 1.6);
    if (a1 > dur) a1 = dur;
    if (a0 < 0) a0 = 0;
    if (a1 - a0 < 0.3) return 'N';
    if (!AzCalibrate()) return -1;
    NSMutableArray* times = [NSMutableArray array];
    for (int i = 0; i < kAzN; i++) [times addObject:[NSValue valueWithCMTime:CMTimeMakeWithSeconds(a0 + (a1 - a0) * i / kAzN, 600)]];
    AVAssetImageGenerator* g = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
    g.appliesPreferredTrackTransform = YES;
    g.maximumSize = CGSizeMake(kAzW * 2, kAzW * 2);
    g.requestedTimeToleranceBefore = kCMTimeZero; g.requestedTimeToleranceAfter = kCMTimeZero;
    __block std::vector<CGImageRef> imgs(kAzN, (CGImageRef)NULL);
    __block int left = kAzN;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    NSObject* lock = [NSObject new];
    [g generateCGImagesAsynchronouslyForTimes:times completionHandler:^(CMTime req, CGImageRef im, CMTime act, AVAssetImageGeneratorResult r, NSError* e) {
        @synchronized (lock)
        {
            if (r == AVAssetImageGeneratorSucceeded && im != NULL)
            {
                double t = CMTimeGetSeconds(req); int k = (int)lround((t - a0) / (a1 - a0) * kAzN);
                if (k >= 0 && k < kAzN && imgs[k] == NULL) imgs[k] = CGImageRetain(im);
            }
            if (--left == 0) dispatch_semaphore_signal(done);
        }
    }];
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_SEC))) != 0) { [g cancelAllCGImageGeneration]; dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC))); }
    std::vector<CVPixelBufferRef> bufs; std::vector<std::vector<float>> grays;
    @synchronized (lock)
    {
        for (int i = 0; i < kAzN; i++)
        {
            if (imgs[i] == NULL) continue;
            CVPixelBufferRef b = AzBuf(); std::vector<float> gr;
            if (b && AzDraw(imgs[i], 1.0, b, &gr)) { bufs.push_back(b); grays.push_back(std::move(gr)); } else if (b) CVPixelBufferRelease(b);
            CGImageRelease(imgs[i]); imgs[i] = NULL;
        }
    }
    int nf = (int)bufs.size(), res = 'N';
    if (nf < 12) res = -1;
    else
    {
        std::vector<double> s(nf - 1, 0.0), fit(nf - 1, 0.0), d(nf - 1, 0.0); std::vector<bool> got(nf - 1, false);
        for (int t = 1; t < nf; t++)
        {
            double sum = 0; const float* p = grays[t - 1].data(); const float* q = grays[t].data();
            for (size_t i = 0; i < grays[t].size(); i++) sum += fabs(q[i] - p[i]);
            d[t - 1] = sum / grays[t].size();
            double ss = 0, ff = 0;
            if (AzFlow(bufs[t - 1], bufs[t], &ss, &ff)) { s[t - 1] = ss * g_azK; fit[t - 1] = ff; got[t - 1] = true; }
        }
        // 1. camera zoom, up to the first cut
        int n = nf;
        for (int t = 1; t < nf; t++) if (d[t - 1] > 40) { n = t; break; }
        if (n >= 8)
        {
            double tot = 0; std::vector<double> fs; bool all = true;
            for (int t = 0; t < n - 1; t++) { if (!got[t]) { all = false; break; } tot += log(std::max(1e-3, 1.0 + s[t])); fs.push_back(fit[t]); }
            if (all && !fs.empty())
            {
                std::nth_element(fs.begin(), fs.begin() + fs.size() / 2, fs.end());
                double mf = fs[fs.size() / 2];
                if (fabs(tot) > 0.05 && mf > 0.2) res = tot > 0 ? 'I' : 'O';
                NSLog(@"[AurZoom] %.2f-%.2f camera zoom %.3f fit %.2f (%d frames)", a0, a1, tot, mf, n);
            }
        }
        // 2. steady push
        if (res == 'N')
        {
            std::vector<double> k;
            for (int t = 0; t < nf - 1; t++) if (got[t] && d[t] < 15 && fabs(s[t]) < 0.01) k.push_back(s[t]);
            if (k.size() >= 10)
            {
                std::vector<double> m = k; std::nth_element(m.begin(), m.begin() + m.size() / 2, m.end());
                double med = m[m.size() / 2];
                if (m.size() % 2 == 0) { double lo = *std::max_element(m.begin(), m.begin() + m.size() / 2); med = 0.5 * (med + lo); }
                double tot = med * 31; int big = 0, same = 0;
                for (double v : k) if (fabs(v) > 2e-4) { big++; if ((v > 0) == (med > 0)) same++; }
                double steady = big > 0 ? (double)same / big : 0;
                if (fabs(tot) > 0.01 && steady >= 0.9) res = tot > 0 ? 'I' : 'O';
                NSLog(@"[AurZoom] steady push %.4f steadiness %.2f (%d frames)", tot, steady, (int)k.size());
            }
        }
    }
    for (CVPixelBufferRef b : bufs) CVPixelBufferRelease(b);
    return res;
}
extern "C" int AurZoomAsk(const char* url, double t0, double t1)
{
    if (url == NULL || !*url) return 0;
    if (@available(iOS 14.0, *)) {} else return 0;
    int id = __sync_add_and_fetch(&g_azNext, 1);
    if (id <= 0) return 0;
    g_azRes[id & 1023] = 0;
    int gen = g_azGen;
    NSString* s = [NSString stringWithUTF8String:url];
    if (s == nil) return 0;
    static dispatch_queue_t q = dispatch_queue_create("aur.zoomdir", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    dispatch_async(q, ^{
        @autoreleasepool
        {
            int r = -1;
            if (gen == g_azGen) { if (@available(iOS 14.0, *)) r = AzDecide(s, t0, t1); }
            g_azRes[id & 1023] = r == 0 ? -1 : r;
        }
    });
    return id;
}
extern "C" int AurZoomGot(int id) { return id > 0 ? g_azRes[id & 1023] : -1; }
extern "C" void AurZoomDrop(void) { __sync_add_and_fetch(&g_azGen, 1); }
