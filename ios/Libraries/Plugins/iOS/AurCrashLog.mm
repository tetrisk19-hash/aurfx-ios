// AuraFX crash + memory log.
// - Keeps the last 80 "crumbs" (menu actions, toasts, sheets, imports, memory warnings, hitches).
// - Every 2 s writes state.txt: memory footprint, open video players, layers, playing/exporting, crumbs.
// - On a crash signal / uncaught Objective-C exception writes crash.txt (addresses + image base, crumbs).
// - A session that ends while the app was on screen (crash, or iOS closing it for memory = jetsam, or a
//   watchdog kill after a freeze) is noticed at the next launch: the app offers to share the report.
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#include <mach/mach.h>
#include <mach-o/dyld.h>
#include <dlfcn.h>
#include <execinfo.h>
#include <signal.h>
#include <fcntl.h>
#include <unistd.h>
#include <string.h>
#include <stdio.h>
#include <atomic>
#include <os/lock.h>
#include <sys/time.h>

namespace {
enum { kCrumbs = 80, kCrumbLen = 176 };
char g_crumb[kCrumbs][kCrumbLen];
std::atomic<int> g_crumbN(0);          // total written (ring index = n % kCrumbs)
os_unfair_lock g_lock = OS_UNFAIR_LOCK_INIT;
char g_dir[512] = "";
char g_crashPath[600] = "", g_statePath[600] = "", g_runPath[600] = "", g_reportPath[600] = "";
int g_crashFd = -1;
double g_t0 = 0.0;
volatile double g_mainTick = 0.0;  // last display-link tick on the main thread
volatile int g_videos = 0, g_layers = 0, g_playing = 0, g_exporting = 0;
volatile int g_txAwake = 0, g_txTotal = 0;
volatile double g_peakMB = 0.0;
volatile int g_onScreen = 1;
struct sigaction g_old[32];
NSUncaughtExceptionHandler* g_oldEx = NULL;
dispatch_source_t g_timer;
bool g_haveReport = false;
char g_device[160] = "";

double Now() { struct timeval tv; gettimeofday(&tv, NULL); return tv.tv_sec + tv.tv_usec * 1e-6; }
double MemMB()
{
    task_vm_info_data_t info; mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &n) != KERN_SUCCESS) return 0.0;
    return info.phys_footprint / (1024.0 * 1024.0);
}
void Crumb(const char* s)
{
    if (s == NULL) return;
    os_unfair_lock_lock(&g_lock);
    int i = g_crumbN.load() % kCrumbs;
    snprintf(g_crumb[i], kCrumbLen, "%7.1f %5.0fMB %s", Now() - g_t0, MemMB(), s);
    g_crumbN.fetch_add(1);
    os_unfair_lock_unlock(&g_lock);
}
// signal-safe helpers
void W(int fd, const char* s) { if (fd >= 0 && s) write(fd, s, strlen(s)); }
void WHex(int fd, uintptr_t v)
{
    char b[24]; int i = 23; b[i] = 0;
    do { int d = (int)(v & 15); b[--i] = (char)(d < 10 ? '0' + d : 'a' + d - 10); v >>= 4; } while (v && i > 2);
    b[--i] = 'x'; b[--i] = '0';
    W(fd, b + i);
}
void WInt(int fd, long v)
{
    char b[24]; int i = 23; b[i] = 0; bool neg = v < 0; unsigned long u = neg ? -v : v;
    do { b[--i] = (char)('0' + u % 10); u /= 10; } while (u && i > 1);
    if (neg) b[--i] = '-';
    W(fd, b + i);
}
void WCrumbs(int fd)
{
    int n = g_crumbN.load(), from = n > kCrumbs ? n - kCrumbs : 0;
    W(fd, "--- last actions (seconds since launch, memory, what) ---\n");
    for (int k = from; k < n; k++) { W(fd, g_crumb[k % kCrumbs]); W(fd, "\n"); }
}
void WImages(int fd)
{
    uint32_t c = _dyld_image_count();
    for (uint32_t i = 0; i < c; i++)
    {
        const char* name = _dyld_get_image_name(i);
        if (name == NULL) continue;
        if (strstr(name, "UnityFramework") || strstr(name, ".app/"))
        {
            W(fd, "image "); WHex(fd, (uintptr_t)_dyld_get_image_header(i)); W(fd, " slide "); WHex(fd, (uintptr_t)_dyld_get_image_vmaddr_slide(i));
            W(fd, " "); W(fd, name); W(fd, "\n");
        }
    }
}
void WriteState(const char* why)
{
    if (!g_statePath[0]) return;
    char tmp[620]; snprintf(tmp, sizeof tmp, "%s.tmp", g_statePath);
    FILE* f = fopen(tmp, "w");
    if (!f) return;
    double mem = MemMB(); if (mem > g_peakMB) g_peakMB = mem;
    double hang = g_mainTick > 0 ? Now() - g_mainTick : 0;
    fprintf(f, "AuraFX state (%s)\nuptime %.1f s  memory %.0f MB (peak %.0f MB)  thermal %ld\n",
            why, Now() - g_t0, mem, g_peakMB, (long)[NSProcessInfo processInfo].thermalState);
    fprintf(f, "video players %d  layers %d  playing %d  exporting %d  on screen %d  main thread last tick %.1f s ago\n",
            g_videos, g_layers, g_playing, g_exporting, g_onScreen, hang);
    fprintf(f, "text layers drawn %d of %d (the rest are asleep, holding no textures)\n", g_txAwake, g_txTotal);
    fprintf(f, "%s  RAM %.0f MB\n", g_device, [NSProcessInfo processInfo].physicalMemory / 1048576.0);
    os_unfair_lock_lock(&g_lock);
    int n = g_crumbN.load(), from = n > kCrumbs ? n - kCrumbs : 0;
    fprintf(f, "--- last actions (seconds since launch, memory, what) ---\n");
    for (int k = from; k < n; k++) fprintf(f, "%s\n", g_crumb[k % kCrumbs]);
    os_unfair_lock_unlock(&g_lock);
    fclose(f);
    rename(tmp, g_statePath);
}
void OnSignal(int sig, siginfo_t* info, void* ctx)
{
    int fd = g_crashFd;
    if (fd >= 0)
    {
        ftruncate(fd, 0); lseek(fd, 0, SEEK_SET);
        W(fd, "AuraFX CRASH signal "); WInt(fd, sig); W(fd, " (");
        W(fd, sig == SIGSEGV ? "SIGSEGV bad memory" : sig == SIGBUS ? "SIGBUS" : sig == SIGABRT ? "SIGABRT abort" : sig == SIGILL ? "SIGILL" : sig == SIGFPE ? "SIGFPE" : sig == SIGTRAP ? "SIGTRAP" : "?");
        W(fd, ") address "); WHex(fd, info ? (uintptr_t)info->si_addr : 0);
        W(fd, " at "); WInt(fd, (long)(Now() - g_t0)); W(fd, " s, memory MB "); WInt(fd, (long)MemMB()); W(fd, "\n");
        WImages(fd);
        void* bt[64]; int n = backtrace(bt, 64);
        W(fd, "--- backtrace ---\n");
        backtrace_symbols_fd(bt, n, fd);
        WCrumbs(fd);
        fsync(fd);
    }
    // hand on to the previous handler (Unity's), or the default one
    if (sig > 0 && sig < 32)
    {
        sigaction(sig, &g_old[sig], NULL);
        if (!(g_old[sig].sa_flags & SA_SIGINFO) && (g_old[sig].sa_handler == SIG_DFL || g_old[sig].sa_handler == SIG_IGN)) { signal(sig, SIG_DFL); }
    }
    raise(sig);
}
void OnException(NSException* e)
{
    int fd = g_crashFd;
    if (fd >= 0)
    {
        ftruncate(fd, 0); lseek(fd, 0, SEEK_SET);
        W(fd, "AuraFX CRASH Objective-C exception: "); W(fd, [[e name] UTF8String]); W(fd, " - "); W(fd, [[e reason] UTF8String] ?: ""); W(fd, "\n");
        WImages(fd);
        for (NSString* s in [e callStackSymbols]) { W(fd, [s UTF8String]); W(fd, "\n"); }
        WCrumbs(fd);
        fsync(fd);
    }
    if (g_oldEx) g_oldEx(e);
}
NSString* Read(const char* p) { NSString* s = [NSString stringWithContentsOfFile:@(p) encoding:NSUTF8StringEncoding error:nil]; return s ?: @""; }
}

@interface AurCrashLog : NSObject
@end
@implementation AurCrashLog
+ (void)tick:(CADisplayLink*)dl
{
    double t = Now();
    double prev = g_mainTick;
    g_mainTick = t;
    if (prev > 0 && g_onScreen && t - prev > 0.35)
    {
        char b[64]; snprintf(b, sizeof b, "hitch: the screen froze %.0f ms", (t - prev) * 1000.0); Crumb(b);
    }
}
+ (void)offerReport
{
    if (!g_haveReport) return;
    g_haveReport = false;
    UIViewController* root = nil;
    for (UIScene* sc in [UIApplication sharedApplication].connectedScenes)
        if ([sc isKindOfClass:[UIWindowScene class]])
            for (UIWindow* w in ((UIWindowScene*)sc).windows) if (w.isKeyWindow || root == nil) root = w.rootViewController;
    while (root.presentedViewController) root = root.presentedViewController;
    if (root == nil) return;
    UIAlertController* a = [UIAlertController alertControllerWithTitle:@"AuraFX closed unexpectedly"
        message:@"Last time the app closed while you were using it (a crash, or iOS closing it for using too much memory). Share the report so it can be fixed?"
        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"Not now" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"Share report" style:UIAlertActionStyleDefault handler:^(UIAlertAction*) {
        NSURL* u = [NSURL fileURLWithPath:@(g_reportPath)];
        UIActivityViewController* av = [[UIActivityViewController alloc] initWithActivityItems:@[u] applicationActivities:nil];
        av.popoverPresentationController.sourceView = root.view;
        av.popoverPresentationController.sourceRect = CGRectMake(root.view.bounds.size.width / 2, root.view.bounds.size.height / 2, 1, 1);
        [root presentViewController:av animated:YES completion:nil];
    }]];
    [root presentViewController:a animated:YES completion:nil];
}
+ (void)load
{
    g_t0 = Now();
    NSString* dir = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject stringByAppendingPathComponent:@"CrashLogs"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    snprintf(g_dir, sizeof g_dir, "%s", [dir fileSystemRepresentation]);
    snprintf(g_crashPath, sizeof g_crashPath, "%s/crash.txt", g_dir);
    snprintf(g_statePath, sizeof g_statePath, "%s/state.txt", g_dir);
    snprintf(g_runPath, sizeof g_runPath, "%s/running", g_dir);
    snprintf(g_reportPath, sizeof g_reportPath, "%s/AuraFX crash report.txt", g_dir);

    // the last session: did it end while the app was on screen?
    bool wasRunning = access(g_runPath, F_OK) == 0;
    NSString* crash = Read(g_crashPath);
    if (wasRunning || crash.length > 0)
    {
        NSString* kind = crash.length > 0 ? @"The app crashed." : @"No crash was recorded: iOS most likely closed the app for using too much memory (or after a long freeze). The memory numbers below show how close it was.";
        NSString* rep = [NSString stringWithFormat:@"AuraFX report\n%@\n\n%@\n\nState just before:\n%@\n", kind, crash, Read(g_statePath)];
        [rep writeToFile:@(g_reportPath) atomically:YES encoding:NSUTF8StringEncoding error:nil];
        g_haveReport = true;
    }
    unlink(g_crashPath);
    g_crashFd = open(g_crashPath, O_RDWR | O_CREAT, 0644);   // kept open: the crash handler only writes
    int rf = open(g_runPath, O_WRONLY | O_CREAT, 0644); if (rf >= 0) close(rf);

    // crash handlers, chained in front of Unity's
    int sigs[] = { SIGSEGV, SIGBUS, SIGABRT, SIGILL, SIGFPE, SIGTRAP };
    for (int s : sigs)
    {
        struct sigaction sa; memset(&sa, 0, sizeof sa);
        sa.sa_sigaction = OnSignal; sa.sa_flags = SA_SIGINFO | SA_ONSTACK; sigemptyset(&sa.sa_mask);
        sigaction(s, &sa, &g_old[s]);
    }
    g_oldEx = NSGetUncaughtExceptionHandler();
    NSSetUncaughtExceptionHandler(&OnException);
    Crumb("launch");

    dispatch_async(dispatch_get_main_queue(), ^{
        snprintf(g_device, sizeof g_device, "device %s  iOS %s", [[UIDevice currentDevice].model UTF8String] ?: "?", [[UIDevice currentDevice].systemVersion UTF8String] ?: "?");
        NSNotificationCenter* nc = [NSNotificationCenter defaultCenter];
        [nc addObserverForName:UIApplicationDidReceiveMemoryWarningNotification object:nil queue:nil usingBlock:^(NSNotification*) {
            char b[64]; snprintf(b, sizeof b, "MEMORY WARNING from iOS (%.0f MB)", MemMB()); Crumb(b); WriteState("memory warning");
        }];
        [nc addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil usingBlock:^(NSNotification*) {
            g_onScreen = 0; Crumb("went to the background"); WriteState("background"); unlink(g_runPath);
        }];
        [nc addObserverForName:UIApplicationWillEnterForegroundNotification object:nil queue:nil usingBlock:^(NSNotification*) {
            g_onScreen = 1; g_mainTick = 0; Crumb("back on screen"); int f = open(g_runPath, O_WRONLY | O_CREAT, 0644); if (f >= 0) close(f);
        }];
        [nc addObserverForName:UIApplicationWillTerminateNotification object:nil queue:nil usingBlock:^(NSNotification*) {
            unlink(g_runPath);
        }];
        [nc addObserverForName:NSProcessInfoThermalStateDidChangeNotification object:nil queue:nil usingBlock:^(NSNotification*) {
            char b[48]; snprintf(b, sizeof b, "thermal state %ld", (long)[NSProcessInfo processInfo].thermalState); Crumb(b);
        }];
        CADisplayLink* dl = [CADisplayLink displayLinkWithTarget:[AurCrashLog class] selector:@selector(tick:)];
        dl.preferredFramesPerSecond = 10;
        [dl addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
        // ask about the last session once the editor is up
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [AurCrashLog offerReport]; });
    });

    // heartbeat on its own queue: still runs while the main thread is frozen
    g_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    dispatch_source_set_timer(g_timer, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), 2 * NSEC_PER_SEC, NSEC_PER_SEC / 4);
    dispatch_source_set_event_handler(g_timer, ^{
        static bool s_hangNoted = false;
        double hang = g_mainTick > 0 ? Now() - g_mainTick : 0;
        if (g_onScreen && hang > 3.0) { if (!s_hangNoted) { char b[64]; snprintf(b, sizeof b, "FREEZE: main thread stuck for %.0f s", hang); Crumb(b); s_hangNoted = true; } }
        else s_hangNoted = false;
        WriteState("heartbeat");
    });
    dispatch_resume(g_timer);
}
@end

// called from the app's code (Assembly-CSharp__*.cpp)
extern "C" void AurCrumb(const char* s) { Crumb(s); }
extern "C" void AurCrumb2(const char* a, const char* b) { char t[kCrumbLen]; snprintf(t, sizeof t, "%s%s", a ? a : "", b ? b : ""); Crumb(t); }
extern "C" void AurCrashStat2(int textAwake, int textTotal) { g_txAwake = textAwake; g_txTotal = textTotal; }
extern "C" void AurCrashStat(int videos, int layers, int playing, int exporting)
{
    g_videos = videos; g_layers = layers; g_playing = playing; g_exporting = exporting;
    static int s_v = -1, s_p = -1, s_e = -1;
    if (playing != s_p) { Crumb(playing ? "play" : "pause"); s_p = playing; }
    if (exporting != s_e) { Crumb(exporting ? "export started" : "export ended"); s_e = exporting; }
    if (videos != s_v) { char b[48]; snprintf(b, sizeof b, "video players open: %d", videos); Crumb(b); s_v = videos; }
}
