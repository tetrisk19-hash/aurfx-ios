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
