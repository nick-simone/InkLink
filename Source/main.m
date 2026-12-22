#import <AppKit/AppKit.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/serial/IOSerialKeys.h>
#import <CoreGraphics/CoreGraphics.h>
#include <errno.h>
#include "link.h"

static id property(io_registry_entry_t o, CFStringRef k, BOOL parents) {
    return CFBridgingRelease(IORegistryEntrySearchCFProperty(o, kIOServicePlane, k,
        kCFAllocatorDefault, parents ? kIORegistryIterateRecursively | kIORegistryIterateParents : 0));
}

static BOOL bridge(io_registry_entry_t o, BOOL parents) {
    id vendor = property(o, CFSTR("idVendor"), parents);
    id product = property(o, CFSTR("idProduct"), parents);
    return [vendor isEqual:@(0x1a86)] && [product isEqual:@(0x7523)];
}

// Enumerate via IOKit. Never open arbitrary serial devices by name.
static NSArray<NSString *> *ports(BOOL *hasUSB) {
    NSMutableSet *paths = [NSMutableSet set];
    io_iterator_t it;
    io_object_t obj;
    *hasUSB = NO;
    if (IOServiceGetMatchingServices(kIOMainPortDefault,
        IOServiceMatching(kIOSerialBSDServiceValue), &it) == KERN_SUCCESS) {
        while ((obj = IOIteratorNext(it))) {
            if (bridge(obj, YES)) {
                *hasUSB = YES;
                id path = property(obj, CFSTR(kIOCalloutDeviceKey), NO);
                if ([path isKindOfClass:NSString.class] && [path hasPrefix:@"/dev/cu."] &&
                    [[path stringByDeletingLastPathComponent] isEqual:@"/dev"]) [paths addObject:path];
            }
            IOObjectRelease(obj);
        }
        IOObjectRelease(it);
    }
    if (!*hasUSB && IOServiceGetMatchingServices(kIOMainPortDefault,
        IOServiceMatching("IOUSBHostDevice"), &it) == KERN_SUCCESS) {
        while ((obj = IOIteratorNext(it))) {
            if (bridge(obj, NO)) *hasUSB = YES;
            IOObjectRelease(obj);
        }
        IOObjectRelease(it);
    }
    return [paths.allObjects sortedArrayUsingSelector:@selector(compare:)];
}

// Video can be mirrored or scaled. Screen names are used locally only.
static NSString *videoReport(BOOL *likely, int *external) {
    *likely = NO;
    *external = 0;
    for (NSScreen *screen in NSScreen.screens) {
        NSString *n = screen.localizedName.uppercaseString;
        if ([n containsString:@"DASUNG"] || [n containsString:@"PAPERLIKE"] ||
            [n containsString:@"13K"] || [n containsString:@"133K"]) *likely = YES;
    }
    CGDirectDisplayID ids[32];
    uint32_t count = 0;
    if (CGGetOnlineDisplayList(32, ids, &count) != kCGErrorSuccess) return @"Display list unavailable";
    for (uint32_t i = 0; i < count; ++i) {
        if (CGDisplayIsBuiltin(ids[i])) continue;
        (*external)++;
        CGDisplayModeRef mode = CGDisplayCopyDisplayMode(ids[i]);
        if (!mode) continue;
        size_t w = CGDisplayModeGetPixelWidth(mode), h = CGDisplayModeGetPixelHeight(mode);
        if ((w == 3200 && h == 2400) || (w == 2400 && h == 3200)) *likely = YES;
        CGDisplayModeRelease(mode);
    }
    if (*likely) return @"Likely 13K detected";
    if (!*external) return @"No external display detected";
    return [NSString stringWithFormat:@"%d external display%@ • 13K unconfirmed",
             *external, *external == 1 ? @"" : @"s"];
}

static NSString *byteText(int v) {
    return v < 0 ? @"—" : [NSString stringWithFormat:@"0x%02X", v];
}

typedef enum { Waiting, Ready, Working, Running, Silent, Other, Failed } Phase;

@interface InkApp : NSObject <NSApplicationDelegate> {
    NSStatusItem *item;
    NSWindow *panel;
    NSTextField *usbLine, *videoLine, *hint;
    NSButton *connectButton, *copyButton;
    NSString *report, *candidate;
    Phase phase;
    dispatch_queue_t worker;
    dispatch_source_t timer;
    // Worker queue only
    Link serial;
    NSString *current, *approved;
    Phase state;
    int ioError, retries;
    BOOL suspended;
    id activity;
}
@end

@implementation InkApp
- (NSTextField *)label:(NSString *)title x:(CGFloat)x y:(CGFloat)y width:(CGFloat)width
                height:(CGFloat)height size:(CGFloat)size bold:(BOOL)bold {
    NSTextField *field = [NSTextField wrappingLabelWithString:title];
    field.frame = NSMakeRect(x,y,width,height);
    field.font = [NSFont systemFontOfSize:size weight:bold ? NSFontWeightSemibold : NSFontWeightRegular];
    field.textColor = bold ? NSColor.labelColor : NSColor.secondaryLabelColor;
    [panel.contentView addSubview:field];
    return field;
}

- (NSButton *)button:(NSString *)title action:(SEL)action x:(CGFloat)x width:(CGFloat)w {
    NSButton *button = [NSButton buttonWithTitle:title target:self action:action];
    button.frame = NSMakeRect(x,15,w,32);
    [panel.contentView addSubview:button];
    return button;
}

- (void)show:(id)sender {
    [NSApp activateIgnoringOtherApps:YES];
    [panel makeKeyAndOrderFront:nil];
}
- (void)quit:(id)sender { [NSApp terminate:nil]; }
- (void)copyReport:(id)sender {
    if (!report) return;
    [NSPasteboard.generalPasteboard clearContents];
    [NSPasteboard.generalPasteboard setString:report forType:NSPasteboardTypeString];
    copyButton.title = @"Copied";
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2*NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        self->copyButton.title = @"Copy report";
    });
}
- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    item = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    item.button.title = @"13K";
    item.button.target = self;
    item.button.action = @selector(show:);
    panel = [[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,454,284)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
        backing:NSBackingStoreBuffered defer:NO];
    panel.releasedWhenClosed = NO;
    panel.title = @"InkLink";
    [panel center];
    [self label:@"Paperlike 13K" x:24 y:216 width:400 height:38 size:24 bold:YES];
    [self label:@"USB control" x:25 y:184 width:100 height:22 size:13 bold:NO];
    [self label:@"Mac video" x:25 y:157 width:100 height:22 size:13 bold:NO];
    usbLine = [self label:@"Checking…" x:128 y:184 width:306 height:22 size:13 bold:YES];
    videoLine = [self label:@"Checking…" x:128 y:157 width:306 height:22 size:13 bold:YES];
    NSBox *line = [[NSBox alloc] initWithFrame:NSMakeRect(25,145,404,1)];
    line.boxType = NSBoxSeparator;
    [panel.contentView addSubview:line];
    hint = [self label:@"" x:25 y:58 width:404 height:73 size:13 bold:NO];
    [self button:@"Quit" action:@selector(quit:) x:18 width:68];
    copyButton = [self button:@"Copy report" action:@selector(copyReport:) x:89 width:120];
    connectButton = [self button:@"Connect" action:@selector(connect:) x:275 width:160];
    connectButton.enabled = NO;
    copyButton.enabled = NO;
    serial = LINK_INIT;
    approved = [NSUserDefaults.standardUserDefaults stringForKey:@"ConfirmedPort"];
    worker = dispatch_queue_create("local.inklink.usb", DISPATCH_QUEUE_SERIAL);
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, worker);
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, 2*NSEC_PER_SEC, 100*NSEC_PER_MSEC);
    dispatch_source_set_event_handler(timer, ^{ @autoreleasepool { [self check:nil wake:NO]; } });
    NSNotificationCenter *nc = NSWorkspace.sharedWorkspace.notificationCenter;
    [nc addObserver:self selector:@selector(sleep:) name:NSWorkspaceWillSleepNotification object:nil];
    [nc addObserver:self selector:@selector(wake:) name:NSWorkspaceDidWakeNotification object:nil];
    dispatch_resume(timer);
    [self show:nil];
}
- (BOOL)applicationShouldHandleReopen:(NSApplication *)app hasVisibleWindows:(BOOL)flag {
    [self show:nil];
    return YES;
}
- (void)maintainTiming:(BOOL)active {
    if (active && !activity) {
        activity = [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityUserInitiatedAllowingIdleSystemSleep
            reason:@"Keep the connected e-ink panel active"];
    } else if (!active && activity) {
        [NSProcessInfo.processInfo endActivity:activity];
        activity = nil;
    }
}
- (void)sleep:(NSNotification *)note {
    dispatch_async(worker, ^{
        [self maintainTiming:NO]; self->suspended = YES;
        link_stop(&self->serial);
        self->current = nil;
    });
}
- (void)wake:(NSNotification *)note {
    dispatch_async(worker, ^{
        self->suspended = NO;
        [self check:nil wake:NO];
    });
}
- (void)applicationWillTerminate:(NSNotification *)notification {
    dispatch_source_cancel(timer);
    dispatch_sync(worker, ^{ [self maintainTiming:NO]; self->suspended = YES; link_stop(&self->serial); });
}
- (void)connect:(id)sender {
    if (phase == Running) { [panel orderOut:nil]; return; }
    NSString *path = candidate;
    BOOL wake = phase == Silent;
    if (!path || phase == Working) return;
    if (wake) {
        NSAlert *alert = [NSAlert new];
        alert.messageText = @"Try waking the 13K first?";
        alert.informativeText = @"The controller didn’t identify itself. Only continue if the 13K is your only USB serial device. InkLink will send the wake command before asking for its model.";
        [alert addButtonWithTitle:@"Cancel"];
        [alert addButtonWithTitle:@"Try wake"];
        if ([alert runModal] != NSAlertSecondButtonReturn) return;
    }
    connectButton.enabled = NO;
    dispatch_async(worker, ^{ [self check:path wake:wake]; });
}

// Timer and button events are serialized. A port must match the user's choice,
// remain the only candidate and return a supported response before keepalives.
- (void)check:(NSString *)manual wake:(BOOL)wake {
    if (suspended) return;
    BOOL usb;
    NSArray *list = ports(&usb);
    NSString *path = list.count == 1 ? list.firstObject : nil;
    if (!path || ![path isEqual:current]) {
        link_stop(&serial);
        serial = LINK_INIT;
        current = path;
        retries = ioError = 0;
        state = path ? Ready : Waiting;
    }
    BOOL chosen = path && [path isEqual:manual];
    BOOL autoStart = path && [path isEqual:approved] && (state == Ready ||
        ((state == Failed || state == Silent) && retries < 3));
    if (chosen || autoStart) {
        state = Working;
        ioError = 0;
        [self publish:usb count:list.count];
        if (chosen) retries = 0;
        retries++;
        LinkResult result = link_start(&serial, path.fileSystemRepresentation, chosen && wake);
        switch (result) {
            case LinkActive:
                state = Running;
                retries = 0;
                if (serial.model == 1 || serial.model == 2) {
                    approved = path;
                    [NSUserDefaults.standardUserDefaults setObject:path forKey:@"ConfirmedPort"];
                }
                break;
            case LinkSilent: state = Silent; break;
            case LinkOther: state = Other; break;
            case LinkError: ioError = errno; state = Failed; break;
        }
    } else if (state == Running && !link_tick(&serial)) {
        ioError = errno;
        link_stop(&serial);
        state = Failed;
    }
    [self publish:usb count:list.count];
}

- (void)publish:(BOOL)usb count:(NSUInteger)count {
    [self maintainTiming:state == Running];
    Phase status = state;
    NSString *path = current;
    NSString *chip = byteText(serial.mcu), *modelID = byteText(serial.model);
    unsigned sent = serial.sent, frames = serial.frames;
    BOOL ack = serial.acknowledged;
    int problem = ioError;
    dispatch_async(dispatch_get_main_queue(), ^{
        self->phase = status;
        self->candidate = path;
        BOOL likely;
        int external;
        NSString *video = videoReport(&likely, &external);
        NSString *summary = @"Waiting for USB", *tip = @"", *button = @"Connect";
        switch (status) {
            case Waiting:
                if (count > 1) {
                    summary = @"Multiple USB serial adapters";
                    tip = @"Disconnect the other CH340 adapters so only the Paperlike remains. InkLink won’t choose between them.";
                } else if (usb) {
                    summary = @"USB detected, no serial port";
                    tip = @"Unlock the Mac and allow the accessory if prompted. Try reconnecting directly to another USB-C port. macOS hasn’t provided a serial port yet.";
                } else {
                    summary = @"13K USB adapter not found";
                    tip = @"Connect the powered 13K directly with a USB-C cable that supports video and data. Unlock your Mac and allow the accessory if prompted.";
                }
                break;
            case Ready:
                summary = @"USB serial adapter found";
                tip = @"If the 13K is your only USB serial device, click Connect. InkLink will check the model and remember this port for automatic reconnection.";
                break;
            case Working:
                summary = @"Checking the controller…";
                tip = @"Waiting for the monitor’s firmware and model replies.";
                break;
            case Running:
                summary = [NSString stringWithFormat:@"Keepalive %@", ack ? @"acknowledged" : @"sent"];
                button = @"Hide";
                if (likely) tip = @"macOS sees a likely 13K display. Check the picture on the panel. Hide keeps InkLink running in the menu bar. Quit stops the keepalive.";
                else if (!external) tip = @"The controller replied, but macOS sees no external video. Check power and the video-capable USB-C cable. In Displays, hold Option and click Detect Displays.";
                else tip = @"The controller replied. Check System Settings → Displays to see whether the 13K appears. Hide keeps the connection running.";
                break;
            case Silent:
                summary = @"No identification reply";
                tip = @"Quit the DASUNG client and check the cable. If you’re sure this is the 13K, try sending the wake command before identification.";
                button = @"Try wake…";
                break;
            case Other:
                summary = [@"Unexpected model " stringByAppendingString:modelID];
                tip = @"InkLink expected model 0x01 or 0x02. It stopped sending commands. Copy the report to check compatibility.";
                button = @"Retry";
                break;
            case Failed:
                summary = [NSString stringWithFormat:@"Serial error %d", problem];
                tip = [NSString stringWithFormat:@"%s. Quit any other monitor utility, reconnect the cable and try again.", strerror(problem)];
                button = @"Retry";
                break;
        }
        self->usbLine.stringValue = summary;
        self->videoLine.stringValue = video;
        self->hint.stringValue = tip;
        self->connectButton.title = button;
        self->connectButton.enabled = (path != nil && status != Working);
        self->copyButton.enabled = YES;
        self->item.button.toolTip = [NSString stringWithFormat:@"%@\n%@", summary, video];
        self->report = [NSString stringWithFormat:
            @"InkLink 1.0 • %@\nUSB 1A86:7523 %@, %lu callout port(s)\n%@\nMCU %@, model %@\n%u frames received, %u wake messages sent, ACK %@\n%@ (%d external)",
            NSProcessInfo.processInfo.operatingSystemVersionString, usb ? @"present" : @"absent",
            (unsigned long)count, summary, chip, modelID, frames, sent, ack ? @"yes" : @"no", video, external];
    });
}
@end

int main(void) {
    @autoreleasepool {
        NSApplication *app = NSApplication.sharedApplication;
        __attribute__((objc_precise_lifetime)) InkApp *delegate = [InkApp new];
        app.delegate = delegate;
        [app run];
    }
    return 0;
}
