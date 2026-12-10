// ============================================================================
//  AurVideoExporter.mm — on-device MP4 export (AVAssetWriter + CVPixelBuffer).
//
//  C# (AurFXiOSExport.cs) renders every frame, hands RGBA32 pixels (bottom-up,
//  as Unity's GetRawTextureData returns them) to `AurExpFrame`, then calls
//  `AurExpStop`. We flip rows vertically and convert RGBA -> BGRA (32BGRA
//  format is little-endian B,G,R,A — the format the hardware encoder accepts).
//
//  Unity iOS plugin: put under Assets/Plugins/iOS, .meta set to iOS.
//  Uses AVFoundation / CoreVideo / CoreMedia (Unity already links them on iOS).
// ============================================================================

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreMedia/CoreMedia.h>

// works whether Unity's Xcode project compiles this file with ARC on or off
#if __has_feature(objc_arc)
  #define AUR_KEEP(x) (x)
  #define AUR_DROP(x) ((x) = nil)
#else
  #define AUR_KEEP(x) [(x) retain]
  #define AUR_DROP(x) do { [(x) release]; (x) = nil; } while (0)
#endif

extern "C"
{
    int    AurExpStart(int w, int h, int fps, int hevc, long long bitrateBps, const char* outPath);
    void   AurExpFrame(const unsigned char* rgba, int len);
    int    AurExpBusy();
    void   AurExpStop(int cancel);
    int    AurExpState();
}

namespace
{
    const int kIdle = 0, kRunning = 1, kDone = 2, kError = -1;

    class Exporter
    {
    public:
        Exporter(int w, int h, int fps, int hevc, long long bitrateBps, NSString* outPath)
            : _w(w), _h(h), _fps(fps > 0 ? fps : 30), _bitrate(bitrateBps)
        {
            NSURL* url = [NSURL fileURLWithPath:outPath];
            NSFileManager* fm = [NSFileManager defaultManager];
            [fm createDirectoryAtPath:url.URLByDeletingLastPathComponent.path
               withIntermediateDirectories:YES attributes:nil error:nil];
            [fm removeItemAtPath:outPath error:nil];

            NSError* err = nil;
            _writer = [[AVAssetWriter alloc] initWithURL:url fileType:AVFileTypeMPEG4 error:&err];
            if (!_writer) { _state = kError; return; }

            AVAssetWriterInput* vi = hevc ? MakeInput(AVVideoCodecTypeHEVC) : nil;
            if (!vi) vi = MakeInput(AVVideoCodecTypeH264);
            if (!vi) { _state = kError; return; }
            _videoInput = AUR_KEEP(vi);

            NSDictionary* pbAttrs = @{
                (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA),
                (id)kCVPixelBufferWidthKey           : @(_w),
                (id)kCVPixelBufferHeightKey          : @(_h)
            };
            // the adaptor has to exist before writing starts
            _adaptor = AUR_KEEP([AVAssetWriterInputPixelBufferAdaptor
                assetWriterInputPixelBufferAdaptorWithAssetWriterInput:vi
                sourcePixelBufferAttributes:pbAttrs]);
            if (!_adaptor) { _state = kError; return; }

            [_writer addInput:vi];
            if (![_writer startWriting]) { _state = kError; return; }
            [_writer startSessionAtSourceTime:kCMTimeZero];

            _state = kRunning;
        }

        ~Exporter() { AUR_DROP(_adaptor); AUR_DROP(_videoInput); AUR_DROP(_writer); }

        int  State() const       { return _state; }
        bool InputReady() const  { return _videoInput && _videoInput.isReadyForMoreMediaData; }

        bool AddFrame(const unsigned char* rgba, int len)
        {
            if (_state != kRunning) return false;
            if (len < _w * _h * 4) { _state = kError; return false; }

            int guard = 0;
            while (!_videoInput.isReadyForMoreMediaData && guard++ < 2000)
                [NSThread sleepForTimeInterval:0.0005];
            if (!_videoInput.isReadyForMoreMediaData) { _state = kError; return false; }

            CVPixelBufferRef pb = NULL;
            // the adaptor's pool recycles buffers the encoder can read directly
            if (_adaptor.pixelBufferPool) CVPixelBufferPoolCreatePixelBuffer(NULL, _adaptor.pixelBufferPool, &pb);
            if (!pb) CVPixelBufferCreate(NULL, _w, _h, kCVPixelFormatType_32BGRA, NULL, &pb);
            if (!pb) { _state = kError; return false; }

            CVPixelBufferLockBaseAddress(pb, 0);   // the address is only valid while locked
            unsigned char* base = (unsigned char*)CVPixelBufferGetBaseAddress(pb);
            if (!base) { CVPixelBufferUnlockBaseAddress(pb, 0); CVPixelBufferRelease(pb); _state = kError; return false; }

            size_t dstRow = CVPixelBufferGetBytesPerRow(pb);
            size_t srcRow = (size_t)_w * 4;
            for (int y = 0; y < _h; y++)
            {
                const unsigned char* s = rgba + (size_t)y * srcRow;
                unsigned char* d = base + (size_t)(_h - 1 - y) * dstRow;
                for (int x = 0; x < _w; x++)
                {
                    d[x*4+0] = s[x*4+2];   // B
                    d[x*4+1] = s[x*4+1];   // G
                    d[x*4+2] = s[x*4+0];   // R
                    d[x*4+3] = s[x*4+3];   // A
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, 0);

            CMTime t = CMTimeMake(_frame, _fps);
            bool ok = [_adaptor appendPixelBuffer:pb withPresentationTime:t];
            CVPixelBufferRelease(pb);
            if (!ok) _state = kError;
            _frame++;
            return ok;
        }

        int Finish(bool cancel)
        {
            if (_state != kRunning) return _state;
            if (!cancel)
            {
                [_videoInput markAsFinished];
                dispatch_semaphore_t sem = dispatch_semaphore_create(0);
                [_writer finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(sem); }];
                long late = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(30 * NSEC_PER_SEC)));
                _state = (late == 0 && _writer.status == AVAssetWriterStatusCompleted) ? kDone : kError;
            }
            else
            {
                [_writer cancelWriting];
                _state = kDone;
            }
            return _state;
        }

    private:
        AVAssetWriterInput* MakeInput(NSString* codec)
        {
            NSDictionary* vs = @{
                (id)AVVideoCodecKey       : codec,
                (id)AVVideoWidthKey       : @( _w ),
                (id)AVVideoHeightKey      : @( _h ),
                (id)AVVideoColorPropertiesKey : @{
                    AVVideoColorPrimariesKey   : AVVideoColorPrimaries_ITU_R_709_2,
                    AVVideoTransferFunctionKey : AVVideoTransferFunction_ITU_R_709_2,
                    AVVideoYCbCrMatrixKey      : AVVideoYCbCrMatrix_ITU_R_709_2
                },
                (id)AVVideoCompressionPropertiesKey : @{
                    (id)AVVideoAverageBitRateKey    : @( _bitrate ),
                    (id)AVVideoMaxKeyFrameIntervalKey : @( _fps * 2 )
                }
            };
            AVAssetWriterInput* vi =
                [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:vs];
            vi.expectsMediaDataInRealTime = NO;
            if (![_writer canAddInput:vi]) return nil;
            return vi;
        }

        int   _w, _h, _fps;
        long long _bitrate;
        AVAssetWriter*              _writer   = nil;
        AVAssetWriterInput*         _videoInput = nil;
        AVAssetWriterInputPixelBufferAdaptor* _adaptor = nil;
        int   _state = kIdle;
        long long _frame = 0;
    };

    Exporter* g = nullptr;
}

extern "C"
{
    int AurExpStart(int w, int h, int fps, int hevc, long long bitrateBps, const char* outPath)
    {
        if (g) { delete g; g = nullptr; }
        if (!outPath) return -1;
        NSString* path = [NSString stringWithUTF8String:outPath];
        if (!path) return -1;
        g = new Exporter(w & ~1, h & ~1, fps, hevc, bitrateBps, path);
        return (g->State() == kRunning) ? 0 : -1;
    }

    void AurExpFrame(const unsigned char* rgba, int len)
    {
        if (g) { @autoreleasepool { g->AddFrame(rgba, len); } }
    }

    int AurExpBusy()
    {
        // a dead exporter is never "busy" — the caller checks AurExpState and stops
        if (!g || g->State() != kRunning) return 0;
        return g->InputReady() ? 0 : 1;
    }

    void AurExpStop(int cancel)
    {
        if (g) g->Finish((bool)cancel);
    }

    int AurExpState()
    {
        return g ? g->State() : kIdle;
    }
}
