// AurPhone.mm — iPhone side of AurFX: pick media, decode sound to WAV, add sound to an export, save to Photos.
// Compiled with ARC (AurFXiOSBuild sets -fobjc-arc). C# side: AurFXPhone.cs
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <Photos/Photos.h>
#import <PhotosUI/PhotosUI.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

extern "C" void UnitySendMessage(const char* obj, const char* method, const char* msg);

static NSString* Str(const char* s) { return s ? [NSString stringWithUTF8String:s] : @""; }

static void Send(NSString* go, NSString* method, NSString* msg)
{
    NSString* m = msg ?: @"";
    dispatch_async(dispatch_get_main_queue(), ^{ UnitySendMessage(go.UTF8String, method.UTF8String, m.UTF8String); });
}

static void SendJson(NSString* go, NSString* method, NSDictionary* d)
{
    NSData* j = [NSJSONSerialization dataWithJSONObject:d options:0 error:nil];
    Send(go, method, j ? [[NSString alloc] initWithData:j encoding:NSUTF8StringEncoding] : @"{}");
}

// projects hold file:// addresses, sample clips plain paths
static NSURL* FileUrl(NSString* s)
{
    if ([s hasPrefix:@"file://"])
    {
        NSURL* u = [NSURL URLWithString:s];
        return u ?: [NSURL fileURLWithPath:[s substringFromIndex:7]];
    }
    return [NSURL fileURLWithPath:s];
}

static UIViewController* TopController()
{
    UIWindow* win = nil;
    for (UIScene* sc in [UIApplication sharedApplication].connectedScenes)
    {
        if (![sc isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow* w in ((UIWindowScene*)sc).windows) if (w.isKeyWindow || !win) win = w;
    }
    UIViewController* vc = win.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    return vc;
}

// ---------------------------------------------------------------- one exact frame of a clip, newest request first
@interface AurStill : NSObject
@property (atomic) int done, w, h;
@property (atomic) BOOL closed;
@property (atomic, strong) NSData* px;
- (instancetype)initWithUrl:(NSURL*)u side:(int)side;
- (void)ask:(double)t no:(int)no;
@end
@implementation AurStill
{
    AVAssetImageGenerator* gen; dispatch_queue_t q; double want; int wantNo; BOOL busy;
}
- (instancetype)initWithUrl:(NSURL*)u side:(int)side
{
    if ((self = [super init]))
    {
        gen = [AVAssetImageGenerator assetImageGeneratorWithAsset:[AVURLAsset URLAssetWithURL:u options:@{ AVURLAssetPreferPreciseDurationAndTimingKey: @YES }]];
        gen.appliesPreferredTrackTransform = YES;
        gen.maximumSize = CGSizeMake(side, side);
        q = dispatch_queue_create("aurfx.still", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    }
    return self;
}
- (void)ask:(double)t no:(int)no
{
    @synchronized (self)
    {
        want = t; wantNo = no;
        if (busy) return;
        busy = YES;
    }
    dispatch_async(q, ^{ [self work]; });
}
- (void)work
{
    int last = 0;
    while (true)
    {
        @autoreleasepool
        {
            double t; int no;
            @synchronized (self)
            {
                if (self.closed || wantNo == last) { busy = NO; return; }
                t = want; no = wantNo;
            }
            last = no;
            CMTime at = CMTimeMakeWithSeconds(t, 60000);
            gen.requestedTimeToleranceBefore = kCMTimeZero; gen.requestedTimeToleranceAfter = kCMTimeZero;
            CGImageRef img = [gen copyCGImageAtTime:at actualTime:NULL error:NULL];
            if (!img)   // past the last frame: take the nearest one
            {
                gen.requestedTimeToleranceBefore = CMTimeMakeWithSeconds(0.5, 600);
                img = [gen copyCGImageAtTime:at actualTime:NULL error:NULL];
            }
            [self keep:img no:no];
            if (img) CGImageRelease(img);
        }
    }
}
// raw RGBA, bottom row first (the way Unity stores pictures), colours untouched
- (void)keep:(CGImageRef)img no:(int)no
{
    NSMutableData* d = nil; int iw = 0, ih = 0;
    if (img)
    {
        iw = (int)CGImageGetWidth(img); ih = (int)CGImageGetHeight(img);
        d = [NSMutableData dataWithLength:(NSUInteger)iw * ih * 4];
        const CGBitmapInfo fmt = (CGBitmapInfo)kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big;
        CGColorSpaceRef own = CGImageGetColorSpace(img), srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef c = own && CGColorSpaceGetModel(own) == kCGColorSpaceModelRGB ? CGBitmapContextCreate(d.mutableBytes, iw, ih, 8, iw * 4, own, fmt) : NULL;
        if (!c) c = CGBitmapContextCreate(d.mutableBytes, iw, ih, 8, iw * 4, srgb, fmt);
        if (c)
        {
            CGContextTranslateCTM(c, 0, ih); CGContextScaleCTM(c, 1, -1);
            CGContextDrawImage(c, CGRectMake(0, 0, iw, ih), img);
            CGContextRelease(c);
        }
        else d = nil;
        CGColorSpaceRelease(srgb);
    }
    @synchronized (self)
    {
        if (d) { self.px = d; self.w = iw; self.h = ih; }
        self.done = d ? no : -no;
    }
}
@end
static NSMutableDictionary<NSNumber*, AurStill*>* gStills;

// ---------------------------------------------------------------- picking
@interface AurPicker : NSObject <PHPickerViewControllerDelegate, UIDocumentPickerDelegate>
@property (nonatomic, copy) NSString* go;
@property (nonatomic, copy) NSString* dir;
@end

@implementation AurPicker

- (NSURL*)slot:(NSString*)ext
{
    NSString* key = [[[NSUUID UUID].UUIDString stringByReplacingOccurrencesOfString:@"-" withString:@""] lowercaseString];
    [[NSFileManager defaultManager] createDirectoryAtPath:self.dir withIntermediateDirectories:YES attributes:nil error:nil];
    return [NSURL fileURLWithPath:[self.dir stringByAppendingPathComponent:[key stringByAppendingPathExtension:ext.length ? ext.lowercaseString : @"dat"]]];
}

- (void)fail:(NSString*)why { Send(self.go, @"OnPhonePick", why); }

// photos are redrawn upright as JPEG (iPhone photos are HEIC with a rotation tag, which Unity can't read)
- (void)take:(NSURL*)src name:(NSString*)name image:(BOOL)image
{
    NSString* ext = src.pathExtension.lowercaseString;
    NSURL* dst = nil;
    NSError* err = nil;
    if (image && ![ext isEqualToString:@"png"])
    {
        UIImage* im = [UIImage imageWithContentsOfFile:src.path];
        if (!im) { [self fail:@"Couldn't read that photo"]; return; }
        CGSize sz = CGSizeMake(im.size.width * im.scale, im.size.height * im.scale);
        CGFloat big = MAX(sz.width, sz.height);
        if (big > 4096) sz = CGSizeMake(round(sz.width * 4096 / big), round(sz.height * 4096 / big));
        UIGraphicsImageRendererFormat* f = [UIGraphicsImageRendererFormat preferredFormat];
        f.scale = 1; f.opaque = YES; f.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
        UIGraphicsImageRenderer* r = [[UIGraphicsImageRenderer alloc] initWithSize:sz format:f];
        NSData* jpg = [r JPEGDataWithCompressionQuality:0.95 actions:^(UIGraphicsImageRendererContext* c) { [im drawInRect:CGRectMake(0, 0, sz.width, sz.height)]; }];
        dst = [self slot:@"jpg"]; ext = @"jpg";
        if (![jpg writeToURL:dst options:NSDataWritingAtomic error:&err]) dst = nil;
    }
    else
    {
        dst = [self slot:ext];
        if (![[NSFileManager defaultManager] copyItemAtURL:src toURL:dst error:&err]) dst = nil;
    }
    if (!dst) { [self fail:[@"Couldn't copy that file: " stringByAppendingString:err.localizedDescription ?: @"unknown"]]; return; }

    UTType* t = [UTType typeWithFilenameExtension:ext];
    NSString* kind = image ? @"image/" : [t conformsToType:UTTypeMovie] ? @"video/" : [t conformsToType:UTTypeAudio] ? @"audio/" : @"";
    NSString* base = name.length ? name.stringByDeletingPathExtension : @"Clip";
    SendJson(self.go, @"OnWebFilePicked", @{ @"url": [@"file://" stringByAppendingString:dst.path], @"name": [base stringByAppendingPathExtension:ext] ?: base, @"type": kind, @"size": @0 });
}

- (void)picker:(PHPickerViewController*)picker didFinishPicking:(NSArray<PHPickerResult*>*)results
{
    [picker dismissViewControllerAnimated:YES completion:nil];
    if (results.count == 0) return;
    NSItemProvider* p = results.firstObject.itemProvider;
    BOOL movie = [p hasItemConformingToTypeIdentifier:UTTypeMovie.identifier];
    NSString* name = p.suggestedName;
    Send(self.go, @"OnPhonePick", @"Getting it from Photos…");
    [p loadFileRepresentationForTypeIdentifier:(movie ? UTTypeMovie : UTTypeImage).identifier completionHandler:^(NSURL* url, NSError* e)
    {
        // the file is only there until this block returns
        if (!url) { [self fail:[@"Couldn't get it from Photos: " stringByAppendingString:e.localizedDescription ?: @"unknown"]]; return; }
        @autoreleasepool { [self take:url name:name image:!movie]; }
    }];
}

- (void)documentPicker:(UIDocumentPickerViewController*)c didPickDocumentsAtURLs:(NSArray<NSURL*>*)urls
{
    NSURL* u = urls.firstObject; if (!u) return;
    BOOL img = [[UTType typeWithFilenameExtension:u.pathExtension] conformsToType:UTTypeImage];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ @autoreleasepool { [self take:u name:u.lastPathComponent image:img]; } });
}
@end

static AurPicker* gPicker;   // the system pickers don't keep their delegate alive

// ---------------------------------------------------------------- sound → WAV
static NSString* WriteWav(NSURL* src, NSURL* dst)   // nil when it worked, else what went wrong
{
    AVURLAsset* a = [AVURLAsset URLAssetWithURL:src options:nil];
    AVAssetTrack* tr = [a tracksWithMediaType:AVMediaTypeAudio].firstObject;
    if (!tr) return @"no audio track";
    NSError* err = nil;
    AVAssetReader* rd = [AVAssetReader assetReaderWithAsset:a error:&err];
    if (!rd) return err.localizedDescription ?: @"can't read it";
    const uint32_t rate = 44100; const uint16_t ch = 2;
    AVAssetReaderTrackOutput* o = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:tr outputSettings:@{
        AVFormatIDKey: @(kAudioFormatLinearPCM), AVSampleRateKey: @(rate), AVNumberOfChannelsKey: @(ch),
        AVLinearPCMBitDepthKey: @16, AVLinearPCMIsFloatKey: @NO, AVLinearPCMIsBigEndianKey: @NO, AVLinearPCMIsNonInterleaved: @NO }];
    if (![rd canAddOutput:o]) return @"can't decode it";
    [rd addOutput:o];
    if (![rd startReading]) return rd.error.localizedDescription ?: @"can't decode it";

    [[NSFileManager defaultManager] createDirectoryAtURL:dst.URLByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
    FILE* f = fopen(dst.path.UTF8String, "wb");
    if (!f) return @"no space";
    unsigned char head[44] = { 0 };
    fwrite(head, 1, 44, f);
    uint32_t total = 0; bool ok = true;
    while (ok)
    {
        @autoreleasepool
        {
            CMSampleBufferRef sb = [o copyNextSampleBuffer];
            if (!sb) break;
            CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb);
            size_t n = bb ? CMBlockBufferGetDataLength(bb) : 0;
            if (n)
            {
                NSMutableData* d = [NSMutableData dataWithLength:n];
                CMBlockBufferCopyDataBytes(bb, 0, n, d.mutableBytes);
                if (fwrite(d.bytes, 1, n, f) != n) ok = false;
                total += (uint32_t)n;
            }
            CFRelease(sb);
        }
    }
    uint32_t riff = 36 + total, sixteen = 16, bps = rate * ch * 2; uint16_t pcm = 1, align = ch * 2, bits = 16;
    memcpy(head, "RIFF", 4); memcpy(head + 4, &riff, 4); memcpy(head + 8, "WAVEfmt ", 8); memcpy(head + 16, &sixteen, 4);
    memcpy(head + 20, &pcm, 2); memcpy(head + 22, &ch, 2); memcpy(head + 24, &rate, 4); memcpy(head + 28, &bps, 4);
    memcpy(head + 32, &align, 2); memcpy(head + 34, &bits, 2); memcpy(head + 36, "data", 4); memcpy(head + 40, &total, 4);
    fseek(f, 0, SEEK_SET); fwrite(head, 1, 44, f); fclose(f);
    if (ok && total > 0 && rd.status == AVAssetReaderStatusCompleted) return nil;
    [[NSFileManager defaultManager] removeItemAtURL:dst error:nil];
    return !ok ? @"no space" : rd.error.localizedDescription ?: @"it has no sound";
}

// ---------------------------------------------------------------- sound into the finished video
static volatile int gMux = 0;   // 1 working · 2 done · 3 nothing to add · -1 failed

static bool Export(AVAssetExportSession* s, NSURL* to, AVFileType type)
{
    if (!s) return false;
    [[NSFileManager defaultManager] removeItemAtURL:to error:nil];
    s.outputURL = to; s.outputFileType = type;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [s exportAsynchronouslyWithCompletionHandler:^{ dispatch_semaphore_signal(sem); }];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    if (s.status != AVAssetExportSessionStatusCompleted) NSLog(@"[AurFX] sound: %@", s.error);
    return s.status == AVAssetExportSessionStatusCompleted;
}

static CMTime Sec(double s) { return CMTimeMakeWithSeconds(s, 44100); }

static int Mux(NSURL* video, NSDictionary* mix, NSURL* out)
{
    double total = [mix[@"dur"] doubleValue];
    AVMutableComposition* snd = [AVMutableComposition composition];
    NSMutableArray* params = [NSMutableArray array];
    for (NSDictionary* m in mix[@"src"])
    {
        double start = [m[@"start"] doubleValue], off = [m[@"offset"] doubleValue], dur = [m[@"dur"] doubleValue];
        double vol = [m[@"vol"] doubleValue], rate = [m[@"rate"] doubleValue];
        if (rate <= 0.01) rate = 1;
        if (start < 0) { off -= start * rate; dur += start; start = 0; }
        if (off < 0) off = 0;
        dur = MIN(dur, total - start);
        if (dur <= 0.01) continue;
        AVURLAsset* a = [AVURLAsset URLAssetWithURL:FileUrl(m[@"url"]) options:@{ AVURLAssetPreferPreciseDurationAndTimingKey: @YES }];
        AVAssetTrack* tr = [a tracksWithMediaType:AVMediaTypeAudio].firstObject;
        if (!tr) continue;
        double take = MIN(dur * rate, CMTimeGetSeconds(tr.timeRange.duration) - off);
        if (take <= 0.01) continue;
        AVMutableCompositionTrack* t = [snd addMutableTrackWithMediaType:AVMediaTypeAudio preferredTrackID:kCMPersistentTrackID_Invalid];
        NSError* err = nil;
        CMTimeRange part = CMTimeRangeMake(CMTimeAdd(tr.timeRange.start, Sec(off)), Sec(take));
        if (![t insertTimeRange:part ofTrack:tr atTime:Sec(start) error:&err]) { NSLog(@"[AurFX] sound: %@", err); [snd removeTrack:t]; continue; }
        if (fabs(rate - 1) > 0.001) [t scaleTimeRange:CMTimeRangeMake(Sec(start), Sec(take)) toDuration:Sec(take / rate)];
        AVMutableAudioMixInputParameters* p = [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:t];
        [p setVolume:(float)vol atTime:kCMTimeZero];
        p.audioTimePitchAlgorithm = AVAudioTimePitchAlgorithmVarispeed;   // sped-up sound goes higher, like After Effects
        [params addObject:p];
    }
    if (params.count == 0) return 3;

    NSURL* m4a = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:@"aurfx_sound.m4a"]];
    AVMutableAudioMix* am = [AVMutableAudioMix audioMix]; am.inputParameters = params;
    AVAssetExportSession* s1 = [AVAssetExportSession exportSessionWithAsset:snd presetName:AVAssetExportPresetAppleM4A];
    s1.audioMix = am;
    if (!Export(s1, m4a, AVFileTypeAppleM4A)) return -1;

    AVURLAsset* va = [AVURLAsset URLAssetWithURL:video options:nil];
    AVURLAsset* sa = [AVURLAsset URLAssetWithURL:m4a options:@{ AVURLAssetPreferPreciseDurationAndTimingKey: @YES }];
    AVAssetTrack* vt = [va tracksWithMediaType:AVMediaTypeVideo].firstObject;
    AVAssetTrack* st = [sa tracksWithMediaType:AVMediaTypeAudio].firstObject;
    if (!vt || !st) return -1;
    AVMutableComposition* all = [AVMutableComposition composition];
    AVMutableCompositionTrack* cv = [all addMutableTrackWithMediaType:AVMediaTypeVideo preferredTrackID:kCMPersistentTrackID_Invalid];
    AVMutableCompositionTrack* cs = [all addMutableTrackWithMediaType:AVMediaTypeAudio preferredTrackID:kCMPersistentTrackID_Invalid];
    if (![cv insertTimeRange:vt.timeRange ofTrack:vt atTime:kCMTimeZero error:nil]) return -1;
    CMTime len = CMTimeMinimum(vt.timeRange.duration, st.timeRange.duration);
    if (![cs insertTimeRange:CMTimeRangeMake(st.timeRange.start, len) ofTrack:st atTime:kCMTimeZero error:nil]) return -1;
    bool ok = Export([AVAssetExportSession exportSessionWithAsset:all presetName:AVAssetExportPresetPassthrough], out, AVFileTypeMPEG4);
    [[NSFileManager defaultManager] removeItemAtURL:m4a error:nil];
    return ok ? 2 : -1;
}

extern "C"
{
    // photos: 1 = the Photos picker, 0 = Files
    void AurPhonePick(const char* go, const char* dir, int photos)
    {
        NSString* g = Str(go); NSString* d = Str(dir);
        dispatch_async(dispatch_get_main_queue(), ^{
            gPicker = [AurPicker new]; gPicker.go = g; gPicker.dir = d;
            UIViewController* top = TopController();
            if (!top) { [gPicker fail:@"Couldn't open the picker"]; return; }
            if (photos)
            {
                PHPickerConfiguration* c = [[PHPickerConfiguration alloc] init];
                c.selectionLimit = 1;
                c.filter = [PHPickerFilter anyFilterMatchingSubfilters:@[[PHPickerFilter videosFilter], [PHPickerFilter imagesFilter]]];
                c.preferredAssetRepresentationMode = PHPickerConfigurationAssetRepresentationModeCompatible;   // HDR clips arrive as normal video
                PHPickerViewController* vc = [[PHPickerViewController alloc] initWithConfiguration:c];
                vc.delegate = gPicker;
                [top presentViewController:vc animated:YES completion:nil];
            }
            else
            {
                UIDocumentPickerViewController* vc = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeItem] asCopy:YES];
                vc.delegate = gPicker;
                [top presentViewController:vc animated:YES completion:nil];
            }
        });
    }

    void AurPhoneWav(const char* go, const char* url, const char* dst, const char* tag)
    {
        NSString* g = Str(go); NSURL* u = FileUrl(Str(url)); NSURL* d = [NSURL fileURLWithPath:Str(dst)]; NSString* t = Str(tag);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSString* err = WriteWav(u, d);
            SendJson(g, @"OnAudioProcessed", @{ @"tag": t, @"url": err ? @"" : [@"file://" stringByAppendingString:d.path], @"error": err ?: @"" });
        });
    }

    void AurPhoneMux(const char* video, const char* mixJson, const char* dst)
    {
        NSURL* v = [NSURL fileURLWithPath:Str(video)]; NSURL* o = [NSURL fileURLWithPath:Str(dst)];
        NSDictionary* mix = [NSJSONSerialization JSONObjectWithData:[Str(mixJson) dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
        gMux = 1;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ @autoreleasepool { gMux = [mix isKindOfClass:[NSDictionary class]] ? Mux(v, mix, o) : -1; } });
    }
    int AurPhoneMuxState() { return gMux; }

    // ---- the frame under the playhead (VideoLayerSource.Scrub)
    void AurStillAsk(int ident, const char* url, double t, int longSide, int no)
    {
        if (!gStills) gStills = [NSMutableDictionary new];
        AurStill* s = gStills[@(ident)];
        if (!s) { s = [[AurStill alloc] initWithUrl:FileUrl(Str(url)) side:longSide]; gStills[@(ident)] = s; }
        [s ask:t no:no];
    }
    int AurStillDone(int ident) { AurStill* s = gStills[@(ident)]; if (!s) return 0; @synchronized (s) { return s.done; } }
    int AurStillSize(int ident) { AurStill* s = gStills[@(ident)]; if (!s) return 0; @synchronized (s) { return (s.w << 16) | s.h; } }
    int AurStillCopy(int ident, unsigned char* dst, int len)
    {
        AurStill* s = gStills[@(ident)]; if (!s) return 0;
        @synchronized (s)
        {
            if (s.done <= 0 || !s.px || (int)s.px.length != len) return 0;
            memcpy(dst, s.px.bytes, len); return s.done;
        }
    }
    void AurStillClose(int ident) { AurStill* s = gStills[@(ident)]; if (s) { s.closed = YES; [gStills removeObjectForKey:@(ident)]; } }

    // adding only: the app never reads the photo library
    void AurPhoneSave(const char* go, const char* video)
    {
        NSString* g = Str(go); NSURL* u = [NSURL fileURLWithPath:Str(video)];
        [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly handler:^(PHAuthorizationStatus st)
        {
            if (st != PHAuthorizationStatusAuthorized && st != PHAuthorizationStatusLimited) { Send(g, @"OnPhoneSaved", @"denied"); return; }
            [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{ [PHAssetChangeRequest creationRequestForAssetFromVideoAtFileURL:u]; }
                completionHandler:^(BOOL ok, NSError* e) { Send(g, @"OnPhoneSaved", ok ? @"ok" : (e.localizedDescription ?: @"unknown error")); }];
        }];
    }
}
