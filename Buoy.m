// Copyright (C) 2026 wan9chi
// SPDX-License-Identifier: GPL-3.0-or-later

// Keeps every other app at normal volume while a call app (WeChat, FaceTime, Zoom...) ducks them.
//
// macOS voice processing scales every other process on the call's output device by -15 dB, but
// exempts processes that are themselves "duckers". So, per output device used by a call:
//   1. tap everything playing on that device except the call app and ourselves, muting the originals
//   2. replay it 1:1 from this process, which registers as a ducker with a negligible level
//
// A muting tap receives audio from before ducking, so no gain is needed and nothing can jump in
// volume when the call ends. If this process quits, the taps vanish and apps play directly again.
//
// A menu bar item shows who is in a call and who is playing. "In a call" = a process running audio input and output at the same time.
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#import <Sparkle/Sparkle.h>
#import <dlfcn.h>
#import <libproc.h>
#import <stdatomic.h>
#import <sys/file.h>
#import "PFMoveApplication.h"

typedef OSStatus (*DuckFn)(AudioDeviceID, Float32, const AudioTimeStamp *, Float32);
static DuckFn gDuck;
static pid_t gCallPid, gMeasurePid;   // testing: --call-pid N, --measure-pid N
static NSString *const kEnabled = @"enabled";   // user default, on unless switched off in the menu
static BOOL gProven;                  // a tap has delivered real audio, so permission is granted

static void say(NSString *f, ...) {
    va_list a; va_start(a, f);
    NSString *s = [[NSString alloc] initWithFormat:f arguments:a]; va_end(a);
    static NSDateFormatter *df; static dispatch_once_t once;
    dispatch_once(&once, ^{ df = [NSDateFormatter new]; df.dateFormat = @"MM-dd HH:mm:ss.SSS"; });
    printf("%s %s\n", [df stringFromDate:NSDate.date].UTF8String, s.UTF8String); fflush(stdout);
}

// ---- CoreAudio property helpers ----
static UInt32 getU32(AudioObjectID o, AudioObjectPropertySelector s) {
    AudioObjectPropertyAddress a = {s, kAudioObjectPropertyScopeGlobal, 0};
    UInt32 v = 0, n = 4; return AudioObjectGetPropertyData(o, &a, 0, NULL, &n, &v) ? 0 : v;
}
static double getRate(AudioObjectID o) {
    AudioObjectPropertyAddress a = {kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, 0};
    double v = 0; UInt32 n = sizeof v; return AudioObjectGetPropertyData(o, &a, 0, NULL, &n, &v) ? 0 : v;
}
static NSString *getStr(AudioObjectID o, AudioObjectPropertySelector s) {
    AudioObjectPropertyAddress a = {s, kAudioObjectPropertyScopeGlobal, 0};
    CFStringRef v = NULL; UInt32 n = sizeof v;
    if (AudioObjectGetPropertyData(o, &a, 0, NULL, &n, &v) || !v) return @"";
    return CFBridgingRelease(v);
}
static NSArray<NSNumber *> *getIDs(AudioObjectID o, AudioObjectPropertySelector s, AudioObjectPropertyScope scope) {
    AudioObjectPropertyAddress a = {s, scope, 0}; UInt32 n = 0;
    if (AudioObjectGetPropertyDataSize(o, &a, 0, NULL, &n) || !n) return @[];
    NSMutableData *d = [NSMutableData dataWithLength:n];
    if (AudioObjectGetPropertyData(o, &a, 0, NULL, &n, d.mutableBytes)) return @[];
    NSMutableArray *r = [NSMutableArray array]; AudioObjectID *p = d.mutableBytes;
    for (UInt32 i = 0; i < n / 4; i++) [r addObject:@(p[i])];
    return r;
}

// ---- one tap + replay per output device ----
typedef struct { _Atomic float peak; _Atomic bool pass; } IOState;

static OSStatus io(AudioObjectID dev, const AudioTimeStamp *now, const AudioBufferList *in,
                   const AudioTimeStamp *it, AudioBufferList *out, const AudioTimeStamp *ot, void *ctx) {
    IOState *st = ctx;
    for (UInt32 b = 0; b < out->mNumberBuffers; b++) if (out->mBuffers[b].mData) memset(out->mBuffers[b].mData, 0, out->mBuffers[b].mDataByteSize);
    if (!in->mNumberBuffers) return 0;
    const AudioBuffer *src = &in->mBuffers[in->mNumberBuffers - 1];   // the tap is the last input stream
    if (!src->mData || !src->mNumberChannels) return 0;
    const float *s = src->mData; UInt32 sc = src->mNumberChannels, frames = src->mDataByteSize / 4 / sc;
    float peak = atomic_load_explicit(&st->peak, memory_order_relaxed);
    for (UInt32 i = 0; i < frames * sc; i++) peak = MAX(peak, fabsf(s[i]));
    atomic_store_explicit(&st->peak, peak, memory_order_relaxed);
    if (!atomic_load_explicit(&st->pass, memory_order_relaxed) || !out->mNumberBuffers || !out->mBuffers[0].mData) return 0;
    float *o = out->mBuffers[0].mData; UInt32 oc = out->mBuffers[0].mNumberChannels, ch = MIN(sc, oc);
    frames = MIN(frames, out->mBuffers[0].mDataByteSize / 4 / oc);
    for (UInt32 f = 0; f < frames; f++) for (UInt32 c = 0; c < ch; c++) o[f * oc + c] = s[f * sc + c];
    return 0;
}

@interface Session : NSObject {
@public
    AudioObjectID dev, tap, agg; AudioDeviceIOProcID proc; IOState *st;
    NSString *name, *config; BOOL replaying; int idle, backoff, ticks;
}
@end
@implementation Session
- (instancetype)init { if ((self = [super init])) st = calloc(1, sizeof *st); return self; }
- (void)dealloc { [self stop]; free(st); }

- (void)stop {
    atomic_store(&st->pass, false);
    if (proc) { AudioDeviceStop(agg, proc); AudioDeviceDestroyIOProcID(agg, proc); proc = NULL; }
    if (agg) { AudioHardwareDestroyAggregateDevice(agg); agg = 0; }
    if (tap) { AudioHardwareDestroyProcessTap(tap); tap = 0; }
    if (replaying) gDuck(dev, 1.0f, NULL, 0);
    replaying = NO; atomic_store(&st->peak, 0);
}

- (BOOL)fail:(NSString *)what code:(OSStatus)e {
    say(@"%@: %@ failed (%d); leaving audio untouched, retrying", name, what, (int)e);
    [self stop]; config = nil; backoff = 10; return NO;
}

- (BOOL)start:(CATapDescription *)d replay:(BOOL)replay {
    [self stop]; ticks = 0;
    d.name = @"Buoy"; d.privateTap = YES;
    d.muteBehavior = replay ? CATapMutedWhenTapped : CATapUnmuted;
    OSStatus e = AudioHardwareCreateProcessTap(d, &tap);
    if (e) return [self fail:@"create tap" code:e];
    NSString *uid = getStr(dev, kAudioDevicePropertyDeviceUID);
    NSDictionary *desc = @{
        @kAudioAggregateDeviceNameKey: @"Buoy",
        @kAudioAggregateDeviceUIDKey: NSUUID.UUID.UUIDString,
        @kAudioAggregateDeviceMainSubDeviceKey: uid,
        @kAudioAggregateDeviceIsPrivateKey: @YES,
        @kAudioAggregateDeviceTapAutoStartKey: @YES,
        @kAudioAggregateDeviceSubDeviceListKey: @[@{@kAudioSubDeviceUIDKey: uid}],
        @kAudioAggregateDeviceTapListKey: @[@{@kAudioSubTapUIDKey: d.UUID.UUIDString, @kAudioSubTapDriftCompensationKey: @YES}],
    };
    if ((e = AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)desc, &agg))) return [self fail:@"create device" code:e];
    // Never mute the originals unless there is somewhere to replay them.
    if (!getIDs(agg, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput).count) return [self fail:@"find output stream" code:0];
    if ((e = AudioDeviceCreateIOProcID(agg, io, st, &proc))) return [self fail:@"create IO" code:e];
    // A headset's own microphone would be an input stream too: switch off all inputs but the tap.
    UInt32 streams = (UInt32)getIDs(agg, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput).count;
    if (streams > 1) {
        UInt32 size = offsetof(AudioHardwareIOProcStreamUsage, mStreamIsOn) + 4 * streams;
        AudioHardwareIOProcStreamUsage *u = calloc(1, size);
        u->mIOProc = (void *)proc; u->mNumberStreams = streams; u->mStreamIsOn[streams - 1] = 1;
        AudioObjectPropertyAddress a = {kAudioDevicePropertyIOProcStreamUsage, kAudioObjectPropertyScopeInput, 0};
        e = AudioObjectSetPropertyData(agg, &a, 0, NULL, size, u); free(u);
        if (e) return [self fail:@"disable microphone stream" code:e];
    }
    if (replay) {
        if ((e = gDuck(dev, 0.99f, NULL, 0))) return [self fail:@"register as ducker" code:e];
        replaying = YES; atomic_store(&st->pass, true);
    }
    if ((e = AudioDeviceStart(agg, proc))) return [self fail:@"start" code:e];
    return YES;
}
@end

static NSMutableDictionary<NSNumber *, Session *> *gSessions;   // keyed by output device; engine queue only
static dispatch_queue_t gEngine;                                // all audio work; may block on the permission prompt

// ---- what the menu shows ----
@interface AppRow : NSObject { @public NSString *name, *path, *detail; pid_t pid; }
@end
@implementation AppRow
@end

@interface Status : NSObject { @public NSString *title, *detail; BOOL enabled, inCall, attention; NSArray<AppRow *> *calls, *playing; }
@end
@implementation Status
- (NSString *)description {
    NSMutableString *s = [NSMutableString stringWithFormat:@"%@%@ (%@)", enabled ? @"" : @"OFF, ", title, detail];
    for (AppRow *r in calls) [s appendFormat:@" | call: %@ [%@]", r->name, r->detail];
    for (AppRow *r in playing) [s appendFormat:@" | playing: %@ [%@]", r->name, r->detail];
    return s;
}
@end

// The app a person would recognise: audio often comes from a helper process of the real app.
static AppRow *appFor(AudioObjectID o) {
    static pid_t (*responsible)(pid_t); static dispatch_once_t once;
    dispatch_once(&once, ^{ responsible = (pid_t (*)(pid_t))dlsym(RTLD_DEFAULT, "responsibility_get_pid_responsible_for_pid"); });
    AppRow *r = [AppRow new]; pid_t pid = (pid_t)getU32(o, kAudioProcessPropertyPID);
    char buf[PROC_PIDPATHINFO_MAXSIZE] = ""; proc_pidpath(pid, buf, sizeof buf);
    NSString *exe = @(buf).lastPathComponent;
    if ([exe isEqual:@"avconferenced"]) { r->name = @"FaceTime"; r->path = @"/System/Applications/FaceTime.app"; return r; }
    if ([exe isEqual:@"systemsoundserverd"]) { r->name = @"System Sounds"; return r; }
    pid_t owner = responsible ? responsible(pid) : pid; if (owner <= 0) owner = pid;
    NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:owner];
    if ([app.bundleURL.pathExtension isEqual:@"app"] && app.localizedName.length) { r->name = app.localizedName; r->path = app.bundleURL.path; r->pid = owner; return r; }
    proc_pidpath(owner, buf, sizeof buf);
    NSRange a = [@(buf) rangeOfString:@".app/"];
    if (a.length) { r->path = [@(buf) substringToIndex:a.location + 4]; r->name = r->path.lastPathComponent.stringByDeletingPathExtension; }
    else r->name = exe.length ? exe : [NSString stringWithFormat:@"Process %d", pid];
    return r;
}
static void addRow(NSMutableArray<AppRow *> *rows, AppRow *r) {
    for (AppRow *x in rows) if ([x->name isEqual:r->name] && [x->detail isEqual:r->detail]) return;
    [rows addObject:r];
}
static NSString *deviceNames(NSArray<NSNumber *> *devs) {
    NSMutableArray *n = [NSMutableArray array];
    for (NSNumber *d in devs) [n addObject:getStr(d.unsignedIntValue, kAudioObjectPropertyName)];
    return [n componentsJoinedByString:@", "];
}

static Status *makeStatus(NSArray<NSNumber *> *callers, NSArray<NSNumber *> *playing) {
    Status *st = [Status new]; NSMutableArray *calls = [NSMutableArray array], *plays = [NSMutableArray array];
    st->enabled = [NSUserDefaults.standardUserDefaults boolForKey:kEnabled]; NSMutableSet *callDevs = [NSMutableSet set];
    st->inCall = callers.count > 0; BOOL allReplaying = YES, failing = NO, unheard = NO;
    for (NSNumber *p in callers) {
        AppRow *r = appFor(p.unsignedIntValue);
        NSArray *devs = getIDs(p.unsignedIntValue, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput);
        [callDevs addObjectsFromArray:devs]; r->detail = deviceNames(devs); addRow(calls, r);
    }
    for (Session *s in gSessions.allValues) { allReplaying &= s->replaying; failing |= s->backoff > 0; }
    for (NSNumber *p in playing) {
        AppRow *r = appFor(p.unsignedIntValue); NSArray *devs = getIDs(p.unsignedIntValue, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput);
        Session *s = nil; for (NSNumber *d in devs) if (gSessions[d]) s = gSessions[d];
        r->detail = !st->inCall || !devs.count ? deviceNames(devs) : ![callDevs intersectsSet:[NSSet setWithArray:devs]] ? [deviceNames(devs) stringByAppendingString:@", not affected"]
                  : s && s->replaying ? @"Kept at normal volume" : @"Lowered by the call";
        if (s && !s->replaying && s->ticks >= 20) unheard = YES;
        addRow(plays, r);
    }
    NSSortDescriptor *byName = [NSSortDescriptor sortDescriptorWithKey:@"name" ascending:YES selector:@selector(localizedStandardCompare:)];
    st->calls = [calls sortedArrayUsingDescriptors:@[byName]]; st->playing = [plays sortedArrayUsingDescriptors:@[byName]];
    st->attention = st->inCall && (failing || unheard);
    st->title = st->inCall ? @"Call in progress" : @"No call in progress";
    st->detail = !st->enabled ? @"Turned off" : !st->inCall ? @"Ready for your next call" : failing ? @"Couldn’t adjust the audio, retrying" : unheard ? @"Can’t hear other apps yet"
               : allReplaying ? @"Keeping other apps at normal volume" : @"Waiting for other apps to play";
    return st;
}

// ---- menu bar ----
static void tick(void);
// Drawn here because NSSwitch can look grey in a menu even when on, and its large size isn't available everywhere.
@interface BigSwitch : NSControl { CALayer *knob; }
@property (nonatomic) BOOL on;
@end
@implementation BigSwitch
- (instancetype)initWithFrame:(NSRect)f {
    if (!(self = [super initWithFrame:f])) return nil;
    self.wantsLayer = YES; knob = [CALayer layer]; knob.backgroundColor = NSColor.whiteColor.CGColor; [self.layer addSublayer:knob];
    self.accessibilityElement = YES; self.accessibilityRole = NSAccessibilityCheckBoxRole; self.accessibilitySubrole = NSAccessibilitySwitchSubrole;
    return self;
}
- (NSSize)intrinsicContentSize { return NSMakeSize(56, 30); }
- (BOOL)wantsUpdateLayer { return YES; }
- (void)updateLayer {
    CGFloat w = NSWidth(self.bounds), h = NSHeight(self.bounds), d = h - 6;
    self.layer.cornerRadius = h / 2; self.layer.backgroundColor = (_on ? NSColor.controlAccentColor : NSColor.tertiaryLabelColor).CGColor;
    knob.cornerRadius = d / 2; knob.frame = CGRectMake(_on ? w - d - 3 : 3, 3, d, d);   // slides: layers animate by default
}
- (void)setOn:(BOOL)on { if (on == _on) return; _on = on; self.needsDisplay = YES; NSAccessibilityPostNotification(self, NSAccessibilityValueChangedNotification); }
- (void)flip { self.on = !_on; [self sendAction:self.action to:self.target]; }
- (id)accessibilityValue { return @(_on); }
- (BOOL)accessibilityPerformPress { [self flip]; return YES; }
@end

// The menu's top row. A click anywhere in it flips the switch.
@interface HeaderRow : NSStackView { @public BigSwitch *onOff; }
@end
@implementation HeaderRow
- (NSView *)hitTest:(NSPoint)p { return NSPointInRect(p, self.frame) ? self : nil; }   // not the labels or the switch inside
- (void)mouseDown:(NSEvent *)e {}
- (void)mouseUp:(NSEvent *)e { if (NSPointInRect([self convertPoint:e.locationInWindow fromView:nil], self.bounds)) [onOff flip]; }
@end

@interface UI : NSObject <NSApplicationDelegate, SPUUpdaterDelegate, SPUStandardUserDriverDelegate> {
    @public NSStatusItem *item; NSMenu *menu; NSTextField *subtitle; BigSwitch *onOff; NSString *shownRows; NSInteger footer;
    SPUStandardUpdaterController *updater; NSMenuItem *updateItem; BOOL inCall; void (^install)(void);   // install: an update waiting for a call to end
}
- (void)show:(Status *)st;
@end
@implementation UI
- (instancetype)init {
    if (!(self = [super init])) return nil;
    menu = [NSMenu new]; menu.autoenablesItems = NO;
    item = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength]; item.menu = menu;
    [self add:@"Buoy" detail:nil action:NULL key:@""].view = [self header];
    [menu addItem:NSMenuItem.separatorItem];
    [self add:@"Check Audio Permission…" detail:nil action:@selector(openPermission:) key:@""];
    if ([NSBundle.mainBundle.infoDictionary[@"CFBundleVersion"] intValue]) {   // 0 = a local build, to which every release would look new
        updater = [[SPUStandardUpdaterController alloc] initWithStartingUpdater:NO updaterDelegate:self userDriverDelegate:self];
        updateItem = [self add:@"" detail:nil action:@selector(checkForUpdates:) key:@""]; [self showUpdate:nil];
    }
    [self add:@"Quit Buoy" detail:nil action:@selector(terminate:) key:@"q"];
    footer = menu.numberOfItems - 2;   // from now on, new items go above these
    return self;
}
// Like the Wi-Fi menu: name, status and a big switch in one row. A view, because clicking an ordinary item closes the menu.
- (NSView *)header {
    NSTextField *title = [NSTextField labelWithString:@"Buoy"]; title.font = [NSFont systemFontOfSize:15 weight:NSFontWeightSemibold];
    subtitle = [NSTextField labelWithString:@""]; subtitle.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    NSStackView *text = [NSStackView stackViewWithViews:@[title, subtitle]];
    text.orientation = NSUserInterfaceLayoutOrientationVertical; text.alignment = NSLayoutAttributeLeading; text.spacing = 1;
    onOff = [BigSwitch new]; onOff.accessibilityLabel = @"Keep other apps at normal volume"; onOff.target = self; onOff.action = @selector(toggle:);
    HeaderRow *row = [HeaderRow new]; row->onOff = onOff; row.edgeInsets = NSEdgeInsetsMake(0, 16, 0, 16);
    [row addView:text inGravity:NSStackViewGravityLeading]; [row addView:onOff inGravity:NSStackViewGravityTrailing];
    row.translatesAutoresizingMaskIntoConstraints = YES; row.autoresizingMask = NSViewWidthSizable; row.frameSize = NSMakeSize(300, 48);
    return row;
}
- (void)insert:(NSMenuItem *)m { [menu insertItem:m atIndex:menu.numberOfItems - footer]; }
- (NSMenuItem *)add:(NSString *)title detail:(NSString *)detail action:(SEL)action key:(NSString *)key {
    NSMenuItem *m = [[NSMenuItem alloc] initWithTitle:title action:action keyEquivalent:key];
    m.target = action == @selector(terminate:) ? (id)NSApp : self; m.subtitle = detail; m.enabled = action != NULL;
    [self insert:m]; return m;
}
- (void)addSection:(NSString *)title rows:(NSArray<AppRow *> *)rows {
    if (!rows.count) return;
    [self insert:[NSMenuItem sectionHeaderWithTitle:title]];
    for (AppRow *r in rows) {
        NSMenuItem *m = [self add:r->name detail:r->detail action:@selector(activate:) key:@""];
        NSImage *icon = r->path ? [NSWorkspace.sharedWorkspace iconForFile:r->path] : [NSImage imageWithSystemSymbolName:@"speaker.wave.2" accessibilityDescription:nil];
        icon = [icon copy]; if (r->path) icon.size = NSMakeSize(24, 24);
        m.image = icon;
        if (@available(macOS 27.0, *)) m.preferredImageVisibility = NSMenuItemImageVisibilityVisible;   // hidden by default there
        m.representedObject = @(r->pid);
    }
}
- (void)show:(Status *)st {
    if (st->inCall != inCall) { inCall = st->inCall; [self installAfterCall]; }
    NSImage *img = st->attention ? nil : [NSImage imageNamed:st->inCall ? @"MenuActive" : @"MenuIdle"];
    if (!img) img = [NSImage imageWithSystemSymbolName:@"speaker.badge.exclamationmark" accessibilityDescription:nil];
    img.template = YES; img.accessibilityDescription = st->title;
    item.button.image = img; item.button.toolTip = [NSString stringWithFormat:@"%@: %@", st->title, st->detail];
    subtitle.stringValue = st->attention ? [@"⚠️ " stringByAppendingString:st->detail] : st->detail;
    subtitle.textColor = st->attention ? NSColor.labelColor : NSColor.secondaryLabelColor;
    onOff.on = [NSUserDefaults.standardUserDefaults boolForKey:kEnabled];   // not st: it may predate a click
    item.button.appearsDisabled = !st->enabled;
    // Replace the app rows only if they changed. Rebuilding an open menu for nothing can leave it too tall (macOS 27.3).
    NSMutableString *rows = [NSMutableString string];
    for (NSArray<AppRow *> *list in @[st->calls, st->playing]) {
        for (AppRow *r in list) [rows appendFormat:@"%@\t%@\t%@\t%d\n", r->name, r->detail, r->path, r->pid];
        [rows appendString:@"\n"];
    }
    if ([rows isEqual:shownRows]) return;
    shownRows = rows;
    while (menu.numberOfItems > 2 + footer) [menu removeItemAtIndex:2];   // all but the header and its separator, and the footer
    [self addSection:@"In a Call" rows:st->calls];
    [self addSection:@"Playing" rows:st->playing];
    if (st->calls.count + st->playing.count) [self insert:NSMenuItem.separatorItem];
}
- (void)activate:(NSMenuItem *)m { [[NSRunningApplication runningApplicationWithProcessIdentifier:[m.representedObject intValue]] activateWithOptions:0]; }
- (void)toggle:(BigSwitch *)s {
    [NSUserDefaults.standardUserDefaults setBool:s.on forKey:kEnabled];
    dispatch_async(gEngine, ^{ tick(); });   // apply now rather than at the next poll
}
- (void)openPermission:(id)x { [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AudioCapture"]]; }
- (void)openMenu {
    if (item && !subtitle.stringValue.length) [self openMenuSoon];   // first status not in yet
    else {
        [item.button performClick:nil];                     // returns when the menu closes
        [updater startUpdater];                             // not before: it may ask whether to check automatically. Later calls do nothing.
    }
}
// Goes through the run loop: a menu opened from a main queue block would hold up that queue, freezing its own updates.
- (void)openMenuSoon { [self performSelector:@selector(openMenu) withObject:nil afterDelay:0.2]; }
- (void)applicationDidFinishLaunching:(NSNotification *)n {
    // Via the engine queue, so that the menu waits for a permission prompt instead of covering it.
    dispatch_async(gEngine, ^{ dispatch_async(dispatch_get_main_queue(), ^{ [self openMenuSoon]; }); });
}
- (BOOL)applicationShouldHandleReopen:(NSApplication *)app hasVisibleWindows:(BOOL)visible { [self openMenuSoon]; return NO; }
// Updates. Sparkle does the work, but it only speaks up when asked: an update it finds on its own just renames the menu item.
- (void)showUpdate:(SUAppcastItem *)u {
    updateItem.title = u ? [NSString stringWithFormat:@"Update to Buoy %@…", u.displayVersionString] : @"Check for Updates…";
    updateItem.subtitle = install ? @"Installs after your call" : [@"You have version " stringByAppendingString:NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"]];
    updateItem.enabled = !install;
}
- (void)checkForUpdates:(id)x { [updater startUpdater]; [updater checkForUpdates:nil]; }   // or brings up the update already found
- (BOOL)supportsGentleScheduledUpdateReminders { return YES; }
- (BOOL)standardUserDriverShouldHandleShowingScheduledUpdate:(SUAppcastItem *)u andInImmediateFocus:(BOOL)focus { return NO; }
- (void)standardUserDriverWillHandleShowingUpdate:(BOOL)handled forUpdate:(SUAppcastItem *)u state:(SPUUserUpdateState *)s { [self showUpdate:u]; }
- (void)standardUserDriverWillFinishUpdateSession { if (!install) [self showUpdate:nil]; }
// Restarting would drop the call back to ducked audio for a moment, so wait. Quitting Buoy meanwhile installs the update too.
- (BOOL)updater:(SPUUpdater *)u shouldPostponeRelaunchForUpdate:(SUAppcastItem *)update untilInvokingBlock:(void (^)(void))block {
    if (!inCall) return NO;
    install = block; [self showUpdate:update];
    // Sparkle's window would stay open with a dead button. Close it, but not from within that button's own handler.
    dispatch_async(dispatch_get_main_queue(), ^{ [self->updater.userDriver dismissUpdateInstallation]; });
    return YES;
}
// A call can seem over for a moment while it switches devices, so wait until it has stayed that way.
- (void)installAfterCall {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(installNow) object:nil];
    if (!inCall) [self performSelector:@selector(installNow) withObject:nil afterDelay:10];
}
- (void)installNow { void (^go)(void) = install; if (!go) return; install = nil; [self showUpdate:nil]; go(); }
- (void)applicationWillTerminate:(NSNotification *)n {
    // Give the original audio back. Don't hang if the engine is stuck behind a permission prompt: exiting also removes the taps.
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(gEngine, ^{ [gSessions removeAllObjects]; dispatch_semaphore_signal(done); });
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
    say(@"quit");
}
@end
static UI *gUI;

static void publish(NSArray *callers, NSArray *playing) {
    static NSString *last; Status *st = makeStatus(callers, playing);
    if ([st.description isEqual:last]) return;
    last = st.description; say(@"status: %@", st);
    dispatch_async(dispatch_get_main_queue(), ^{ [gUI show:st]; });
}

static void tick(void) {
    // Who is in a call, on which output device? Who else is playing? And which processes are us?
    NSMutableDictionary<NSNumber *, NSMutableArray *> *calls = [NSMutableDictionary dictionary];
    NSMutableArray *own = [NSMutableArray array], *callers = [NSMutableArray array], *playing = [NSMutableArray array]; BOOL foundSelf = NO;
    for (NSNumber *p in getIDs(kAudioObjectSystemObject, kAudioHardwarePropertyProcessObjectList, kAudioObjectPropertyScopeGlobal)) {
        AudioObjectID o = p.unsignedIntValue; pid_t pid = (pid_t)getU32(o, kAudioProcessPropertyPID);
        if (pid == getpid()) foundSelf = YES;
        if (pid == getpid() || [getStr(o, kAudioProcessPropertyBundleID) isEqual:NSBundle.mainBundle.bundleIdentifier]) { [own addObject:p]; continue; }
        if (!getU32(o, kAudioProcessPropertyIsRunningOutput)) continue;
        if (gCallPid ? pid != gCallPid : !getU32(o, kAudioProcessPropertyIsRunningInput)) { [playing addObject:p]; continue; }
        [callers addObject:p];
        for (NSNumber *d in getIDs(o, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput)) {
            if (!calls[d]) calls[d] = [NSMutableArray array];
            [calls[d] addObject:p];
        }
    }
    if (![NSUserDefaults.standardUserDefaults boolForKey:kEnabled]) {
        if (gSessions.count) say(@"turned off, apps play directly again");
        [gSessions removeAllObjects]; publish(callers, playing); return;
    }
    if (!foundSelf) return;   // can't exclude ourselves from the tap -> would feed back

    for (NSNumber *d in calls) if (!gSessions[d]) {
        Session *s = [Session new]; s->dev = d.unsignedIntValue; s->name = getStr(s->dev, kAudioObjectPropertyName); gSessions[d] = s;
    }
    if (!gProven) publish(callers, playing);   // the first tap can block on the permission prompt
    for (NSNumber *d in gSessions.allKeys) {
        Session *s = gSessions[d]; NSArray *onDevice = calls[d];
        if (!onDevice) {
            if (++s->idle >= 3) { say(@"%@: call ended, apps play directly again", s->name); [s stop]; [gSessions removeObjectForKey:d]; }
            continue;
        }
        s->idle = 0;
        if (s->backoff > 0) { s->backoff--; continue; }
        NSArray *exclude = [[own arrayByAddingObjectsFromArray:onDevice] sortedArrayUsingSelector:@selector(compare:)];
        NSString *config = [NSString stringWithFormat:@"%.0f %@", getRate(s->dev), [exclude componentsJoinedByString:@","]];
        float peak = atomic_exchange(&s->st->peak, 0);
        BOOL changed = ![config isEqual:s->config];
        if (!s->replaying && peak > 0) gProven = YES;
        if (changed || (gProven && !s->replaying)) {
            CATapDescription *t = [[CATapDescription alloc] initExcludingProcesses:exclude andDeviceUID:getStr(s->dev, kAudioDevicePropertyDeviceUID) withStream:0];
            if (![s start:t replay:gProven]) continue;
            s->config = config;
            say(@"%@: %@", s->name, gProven ? @"replaying other apps at normal volume" : @"listening for other audio (not muting yet)");
        } else if (++s->ticks % 4 == 0 && s->ticks <= 20) say(@"%@: %@, peak %.6f", s->name, s->replaying ? @"replaying" : @"waiting", peak);
    }
    publish(callers, playing);
}

// --measure-pid: report the level a process sends out, without affecting it.
static void measureTick(void) {
    static Session *s;
    if (!s) {
        for (NSNumber *p in getIDs(kAudioObjectSystemObject, kAudioHardwarePropertyProcessObjectList, kAudioObjectPropertyScopeGlobal))
            if ((pid_t)getU32(p.unsignedIntValue, kAudioProcessPropertyPID) == gMeasurePid) {
                s = [Session new]; s->name = @"measure"; s->dev = getU32(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultOutputDevice);
                if (![s start:[[CATapDescription alloc] initStereoMixdownOfProcesses:@[p]] replay:NO]) s = nil;
            }
        return;
    }
    say(@"pid %d level %.6f", gMeasurePid, atomic_exchange(&s->st->peak, 0));
}

int main(int argc, const char **argv) { @autoreleasepool {
    for (int i = 1; i + 1 < argc; i++) {
        if (!strcmp(argv[i], "--call-pid")) gCallPid = atoi(argv[i + 1]);
        if (!strcmp(argv[i], "--measure-pid")) gMeasurePid = atoi(argv[i + 1]);
    }
    gDuck = (DuckFn)dlsym(RTLD_DEFAULT, "AudioDeviceDuck");
    if (!gDuck) { say(@"AudioDeviceDuck missing on this macOS; giving up"); return 1; }
    BOOL testing = gCallPid || gMeasurePid;
    if (!testing) {   // two copies would replay each other
        int fd = open([NSTemporaryDirectory() stringByAppendingPathComponent:@"com.wan9chi.buoy.lock"].fileSystemRepresentation, O_CREAT | O_RDWR | O_CLOEXEC, 0600);
        if (fd < 0 || flock(fd, LOCK_EX | LOCK_NB)) { say(@"already running"); return 0; }
    }
    [NSUserDefaults.standardUserDefaults registerDefaults:@{kEnabled: @YES}];
    gSessions = [NSMutableDictionary dictionary];
    gEngine = dispatch_queue_create("engine", DISPATCH_QUEUE_SERIAL);
    [NSApplication sharedApplication]; [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    gUI = testing ? [UI alloc] : [[UI alloc] init];   // tests get quit handling but no menu bar item
    NSApp.delegate = gUI;
    static dispatch_source_t src[2], timer; int sigs[2] = {SIGTERM, SIGINT};
    for (int i = 0; i < 2; i++) {
        signal(sigs[i], SIG_IGN);
        src[i] = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, sigs[i], 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(src[i], ^{ [NSApp terminate:nil]; });
        dispatch_resume(src[i]);
    }
    say(@"started, pid %d", getpid());
#if !DEBUG   // or Xcode's builds would move out of their build folder
    if (!testing) PFMoveToApplicationsFolderIfNecessary();   // before the timer, whose first tick can bring up the audio permission prompt
#endif
    // Why poll instead of listening for changes? Considered and rejected (measured on macOS 27.3):
    // - Little to gain: polling adds at most 0.5 s. Switching to or from AirPods mid-call takes about 5 s,
    //   nearly all of it the call app and macOS. CPU is about 0.75% of one core, with or without a call.
    // - It corrects itself: every tick rereads the real state, so a messy device switch can't leave us stuck.
    // - Listeners are easy to get wrong: kAudioProcessPropertyIsRunningOutput, which tick() reads, sent no
    //   notification when a test process started and stopped. kAudioProcessPropertyDevices did, in 6-18 ms.
    //   The input side and macOS 14.4 are untested.
    // - Timers would still be needed: to retry failed starts, to confirm a call has ended, to wait for the first
    //   sound (gProven), and as a slow backup check for missed notifications.
    // Worth revisiting if wakeups matter, e.g. for battery life if this is widely distributed.
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gEngine);
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, NSEC_PER_SEC / 2, NSEC_PER_SEC / 10);
    dispatch_source_set_event_handler(timer, ^{ @autoreleasepool { gMeasurePid ? measureTick() : tick(); } });
    dispatch_resume(timer);
    [NSApp run];
} return 0; }
