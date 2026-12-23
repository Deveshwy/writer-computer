// macOS glue for Writer: Finder opens, menus, file events, atomic saves, pictures, word tagging.
#import <AppKit/AppKit.h>
#import <CoreServices/CoreServices.h>
#import <CoreText/CoreText.h>
#import <NaturalLanguage/NaturalLanguage.h>
#import <objc/runtime.h>

#include <copyfile.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <fts.h>
#include <limits.h>
#include <pthread.h>
#include <sys/attr.h>
#include <sys/stat.h>
#include <unistd.h>

// ---- Event queue: written on any thread, read by the app loop through a pipe.
static pthread_mutex_t g_mu = PTHREAD_MUTEX_INITIALIZER;
static NSMutableArray<NSData *> *g_queue;
static int g_pipe[2] = { -1, -1 };

static void ensure_queue(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        g_queue = [NSMutableArray new];
        if (pipe(g_pipe) == 0) {
            for (int i = 0; i < 2; i++) {
                fcntl(g_pipe[i], F_SETFL, O_NONBLOCK);
                fcntl(g_pipe[i], F_SETFD, FD_CLOEXEC);
            }
        }
    });
}

static void push_event(char kind, NSString *payload) {
    ensure_queue();
    NSMutableData *d = [NSMutableData dataWithBytes:&kind length:1];
    if (payload) [d appendData:[payload dataUsingEncoding:NSUTF8StringEncoding]];
    pthread_mutex_lock(&g_mu);
    if (![g_queue.lastObject isEqualToData:d]) [g_queue addObject:d];
    pthread_mutex_unlock(&g_mu);
    char b = 1;
    (void)!write(g_pipe[1], &b, 1);
}

int32_t wr_events_fd(void) { ensure_queue(); return g_pipe[0]; }

uint64_t wr_next_event(uint8_t *out, size_t cap) {
    @autoreleasepool {
        ensure_queue();
        pthread_mutex_lock(&g_mu);
        NSData *d = g_queue.firstObject;
        if (d) [g_queue removeObjectAtIndex:0];
        else { char sink[64]; while (read(g_pipe[0], sink, sizeof sink) > 0) {} }
        pthread_mutex_unlock(&g_mu);
        if (!d || d.length > cap) return 0;
        memcpy(out, d.bytes, d.length);
        return d.length;
    }
}

static NSString *str(const uint8_t *p, size_t n) {
    return [[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding] ?: @"";
}

// ---- Files opened from Finder. The UI package's delegate has no open handler, so one is added
// to its class before the app object asks what it responds to.
static void open_urls(id self, SEL cmd, NSApplication *app, NSArray<NSURL *> *urls) {
    for (NSURL *u in urls) if (u.isFileURL) push_event('o', u.path);
}

static BOOL no_untitled(id self, SEL cmd, NSApplication *app) { return NO; }

// ---- Accents picked from the press-and-hold popup replace the letter before the caret, a range the UI
// package drops. The app gets those as an event. `UI_HERE` marks a caret that is the editor's.
#define UI_HERE (1u << 30)
static void (*g_insert)(id, SEL, id, NSRange);

static void insert_text(id<NSTextInputClient> self, SEL cmd, id what, NSRange over) {
    NSRange here = [self selectedRange];
    if (over.location != NSNotFound && over.length && here.location >= UI_HERE && here.location != NSNotFound && ![self hasMarkedText]) {
        NSString *s = [what isKindOfClass:NSAttributedString.class] ? [what string] : what;
        push_event('i', [NSString stringWithFormat:@"%lu %@", (unsigned long)over.length, s]);
        return;
    }
    g_insert(self, cmd, what, over);
}

__attribute__((constructor)) static void add_open_handler(void) {
    // The app keeps its own session. With saved window state and no restorer, AppKit holds the
    // first window back until its 5 second restoration timeout.
    // No password suggestions in notes either: they start a Safari helper at every launch, which
    // costs as much processor time as the whole app does.
    @autoreleasepool {
        [NSUserDefaults.standardUserDefaults registerDefaults:@{ @"ApplePersistenceIgnoreState" : @YES, @"NSQuitAlwaysKeepsWindows" : @NO, @"NSAutoFillHeuristicsEnabled" : @NO }];
    }
    Method m = class_getInstanceMethod(objc_getClass("UiMetalView"), @selector(insertText:replacementRange:));
    if (m) g_insert = (void (*)(id, SEL, id, NSRange))method_setImplementation(m, (IMP)insert_text);
    Class c = objc_getClass("UiAppDelegate");
    if (!c) return;
    class_addMethod(c, @selector(application:openURLs:), (IMP)open_urls, "v@:@@");
    class_addMethod(c, @selector(applicationShouldOpenUntitledFile:), (IMP)no_untitled, "c@:@");
}

// ---- Menus. Each item posts its tag; the app maps it to a message.
@interface WrMenuTarget : NSObject
- (void)pick:(NSMenuItem *)item;
- (void)choose:(NSMenuItem *)item;
- (void)stroke:(NSMenuItem *)item;
@end
@implementation WrMenuTarget
- (void)pick:(NSMenuItem *)item { push_event('m', (NSString *)item.representedObject); }
// From a context menu, so it acts on what was under the pointer.
- (void)choose:(NSMenuItem *)item { push_event('p', (NSString *)item.representedObject); }
// Undo, Cut, Copy and the rest act on whatever has the cursor, so the menu types their shortcut.
// The UI package never sends Command keys to the Edit menu, so this cannot come back here.
- (void)stroke:(NSMenuItem *)item {
    NSDictionary<NSString *, NSNumber *> *codes = @{ @"z": @6, @"x": @7, @"c": @8, @"v": @9, @"a": @0 };
    NSString *k = item.keyEquivalent.lowercaseString;
    NSWindow *w = NSApp.keyWindow ?: NSApp.mainWindow ?: NSApp.orderedWindows.firstObject;
    if (!codes[k] || !w) return;
    for (int up = 0; up < 2; up++) {
        [NSApp postEvent:[NSEvent keyEventWithType:up ? NSEventTypeKeyUp : NSEventTypeKeyDown location:NSZeroPoint modifierFlags:item.keyEquivalentModifierMask
                                         timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:w.windowNumber context:nil
                                        characters:k charactersIgnoringModifiers:k isARepeat:NO keyCode:codes[k].unsignedShortValue] atStart:NO];
    }
}
@end

static WrMenuTarget *g_target;

static void add_item(NSMenu *m, NSString *title, NSString *tag, NSString *key, NSEventModifierFlags mods) {
    NSMenuItem *i = [[NSMenuItem alloc] initWithTitle:title action:@selector(pick:) keyEquivalent:key];
    i.keyEquivalentModifierMask = mods;
    i.target = g_target;
    i.representedObject = tag;
    [m addItem:i];
}

// A second shortcut for a command; the menu shows the first.
static void add_key(NSMenu *m, NSString *tag, NSString *key, NSEventModifierFlags mods) {
    add_item(m, @"", tag, key, mods);
    m.itemArray.lastObject.hidden = YES;
    m.itemArray.lastObject.allowsKeyEquivalentWhenHidden = YES;
}

static NSMenu *add_menu(NSString *title, NSInteger at) {
    NSMenuItem *top = [NSMenuItem new];
    NSMenu *m = [[NSMenu alloc] initWithTitle:title];
    top.submenu = m;
    [NSApp.mainMenu insertItem:top atIndex:at];
    return m;
}

int32_t wr_menus(void) {
    @autoreleasepool {
        if (g_target || !NSApp.mainMenu) return 0;
        g_target = [WrMenuTarget new];
        const NSEventModifierFlags C = NSEventModifierFlagCommand, S = NSEventModifierFlagShift,
                                   O = NSEventModifierFlagOption, X = NSEventModifierFlagControl;
        NSMenu *app = NSApp.mainMenu.itemArray[0].submenu;
        // The UI package names these after the first window.
        for (NSMenuItem *it in app.itemArray) {
            if (it.action == @selector(hide:)) it.title = @"Hide Writer";
            else if ([it.title hasPrefix:@"Quit "]) it.title = @"Quit Writer";
        }
        [app insertItemWithTitle:@"About Writer" action:@selector(orderFrontStandardAboutPanel:) keyEquivalent:@"" atIndex:0];
        [app insertItem:[NSMenuItem separatorItem] atIndex:1];
        NSMenuItem *set = [[NSMenuItem alloc] initWithTitle:@"Settings…" action:@selector(pick:) keyEquivalent:@","];
        set.target = g_target;
        set.representedObject = @"settings";
        [app insertItem:set atIndex:2];
        [app insertItem:[NSMenuItem separatorItem] atIndex:3];

        NSMenu *f = add_menu(@"File", 1);
        add_item(f, @"New Note", @"new", @"n", C);
        add_item(f, @"New Tab", @"tab", @"t", C);
        add_item(f, @"New Folder", @"newfolder", @"", 0);
        add_item(f, @"Open…", @"open", @"o", C | S);
        add_item(f, @"Open Folder…", @"folder", @"o", C | O);
        add_item(f, @"Go to File…", @"palette", @"p", C);
        add_key(f, @"palette", @"o", C);
        add_item(f, @"Command Palette…", @"commands", @"p", C | S);
        [f addItem:[NSMenuItem separatorItem]];
        add_item(f, @"Save", @"save", @"s", C);
        add_item(f, @"Rename…", @"rename", @"", 0);
        add_item(f, @"Duplicate", @"duplicate", @"", 0);
        add_item(f, @"Move to Trash", @"trash", @"", 0);
        [f addItem:[NSMenuItem separatorItem]];
        add_item(f, @"Show in Finder", @"reveal", @"", 0);
        add_item(f, @"Copy Path", @"copypath", @"", 0);
        add_item(f, @"Copy as HTML", @"html", @"c", C | S);
        [f addItem:[NSMenuItem separatorItem]];
        add_item(f, @"Close Tab", @"close", @"w", C);

        NSMenu *t = add_menu(@"Format", 3);
        add_item(t, @"Bold", @"bold", @"b", C);
        add_item(t, @"Italic", @"italic", @"i", C);
        add_item(t, @"Strikethrough", @"strike", @"x", C | S);
        add_item(t, @"Code", @"code", @"e", C);
        add_item(t, @"Link", @"link", @"k", C);
        [t addItem:[NSMenuItem separatorItem]];
        for (int i = 1; i <= 6; i++)
            add_item(t, [NSString stringWithFormat:@"Heading %d", i], [NSString stringWithFormat:@"h%d", i],
                     [NSString stringWithFormat:@"%d", i], C | O);
        add_item(t, @"Paragraph", @"h0", @"0", C | O);
        [t addItem:[NSMenuItem separatorItem]];
        add_item(t, @"Bullet List", @"bullet", @"8", C | S);
        add_item(t, @"Numbered List", @"number", @"7", C | S);
        add_item(t, @"Task List", @"task", @"9", C | S);
        add_item(t, @"Quote", @"quote", @".", C | S);

        NSMenu *v = NSApp.mainMenu.itemArray[4].submenu;
        add_item(v, @"Sidebar", @"sidebar", @"\\", C);
        add_item(v, @"Focus Mode", @"focus", @"d", C | X);
        add_item(v, @"Typewriter Scrolling", @"typewriter", @"t", C | X);
        add_item(v, @"Syntax Highlight", @"speech", @"y", C | X);
        add_item(v, @"Style Check", @"check", @"k", C | X);
        [v addItem:[NSMenuItem separatorItem]];
        add_item(v, @"Zoom In", @"zoomin", @"=", C);
        add_item(v, @"Zoom Out", @"zoomout", @"-", C);
        add_item(v, @"Actual Size", @"zoom0", @"0", C);

        const unichar left = NSLeftArrowFunctionKey, right = NSRightArrowFunctionKey;
        NSMenu *g = add_menu(@"Go", 5);
        add_item(g, @"Back", @"back", [NSString stringWithCharacters:&left length:1], C | X);
        add_item(g, @"Forward", @"fwd", [NSString stringWithCharacters:&right length:1], C | X);
        [g addItem:[NSMenuItem separatorItem]];
        add_item(g, @"Go to Heading…", @"outline", @"j", C | S);
        // Find goes where every Mac app has it: in Edit, under Select All.
        NSMenu *e = NSApp.mainMenu.itemArray[2].submenu, *found = [NSMenu new];
        add_item(found, @"Find…", @"find", @"f", C);
        add_item(found, @"Find Next", @"next", @"g", C);
        add_item(found, @"Find Previous", @"prev", @"g", C | S);
        for (NSMenuItem *i in e.itemArray) {
            if (i.action == @selector(undo:) || i.action == @selector(redo:) || i.action == @selector(cut:) || i.action == @selector(copy:) || i.action == @selector(paste:) || i.action == @selector(selectAll:)) i.target = g_target;
        }
        NSInteger at = [e indexOfItemWithTarget:g_target andAction:@selector(selectAll:)] + 1;
        for (NSMenuItem *i in e.itemArray) {
            if (i.target == g_target) i.action = @selector(stroke:);
        }
        if (at < 1) at = e.numberOfItems;
        for (NSMenuItem *i in found.itemArray.reverseObjectEnumerator.allObjects) {
            [found removeItem:i];
            [e insertItem:i atIndex:at];
        }
        [e insertItem:NSMenuItem.separatorItem atIndex:at];

        [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskRightMouseDown handler:^NSEvent *(NSEvent *e) {
            NSView *c = e.window.contentView;
            if (c) {
                NSPoint p = [c convertPoint:e.locationInWindow fromView:nil];
                double y = c.isFlipped ? p.y : c.bounds.size.height - p.y;
                push_event('r', [NSString stringWithFormat:@"%d %d", (int)MAX(0, p.x), (int)MAX(0, y)]);
            }
            return e;
        }];
        [NSDistributedNotificationCenter.defaultCenter
            addObserverForName:@"AppleInterfaceThemeChangedNotification" object:nil queue:nil
                    usingBlock:^(NSNotification *n) { push_event('a', nil); }];
        return 1;
    }
}

int32_t wr_popup(const uint8_t *items, size_t n) {
    @autoreleasepool {
        if (!g_target) return 0;
        NSMenu *m = [NSMenu new], *top = m;
        for (NSString *line in [str(items, n) componentsSeparatedByString:@"\n"]) {
            NSArray *p = [line componentsSeparatedByString:@"\t"];
            if (p.count < 2) { [m addItem:[NSMenuItem separatorItem]]; continue; }
            if ([p[1] isEqualToString:@"<"]) { m = top; continue; }
            add_item(m, p[0], p[1], @"", 0);
            NSMenuItem *i = m.itemArray.lastObject;
            i.action = @selector(choose:);
            if (p.count > 2) i.state = NSControlStateValueOn;
            if ([p[1] isEqualToString:@">"]) m = i.submenu = [NSMenu new];
        }
        // Shown from the run loop, so the app is not mid-update while the menu tracks.
        NSPoint at = NSEvent.mouseLocation;
        dispatch_async(dispatch_get_main_queue(), ^{ [top popUpMenuPositioningItem:nil atLocation:at inView:nil]; });
        return 1;
    }
}

int32_t wr_has_font(const uint8_t *p, size_t n) {
    @autoreleasepool {
        // Matching one name avoids loading the whole font list at launch.
        CTFontDescriptorRef want = CTFontDescriptorCreateWithAttributes((__bridge CFDictionaryRef)@{ (id)kCTFontFamilyNameAttribute : str(p, n) });
        CTFontDescriptorRef got = CTFontDescriptorCreateMatchingFontDescriptor(want, (__bridge CFSetRef)[NSSet setWithObject:(id)kCTFontFamilyNameAttribute]);
        CFRelease(want);
        if (got) CFRelease(got);
        return got != NULL;
    }
}

// ---- The window, set up as the original's: no toolbar, so its corners stay tight, the traffic
// lights in the middle of the tab bar, and the "hudWindow" material behind the sidebar.
static const CGFloat kBar = 56, kLightsX = 20;

static void place_lights(NSWindow *w) {
    if (w.styleMask & NSWindowStyleMaskFullScreen) return;
    NSButton *b[3] = { [w standardWindowButton:NSWindowCloseButton], [w standardWindowButton:NSWindowMiniaturizeButton], [w standardWindowButton:NSWindowZoomButton] };
    NSView *bar = b[0].superview.superview;
    if (!b[0] || !b[1] || !b[2] || !bar) return;
    CGFloat step = NSMinX(b[1].frame) - NSMinX(b[0].frame);
    NSRect f = bar.frame;
    f.size.height = kBar;
    f.origin.y = NSHeight(w.frame) - kBar;
    if (!NSEqualRects(f, bar.frame)) bar.frame = f;
    for (int i = 0; i < 3; i++) {
        NSPoint at = NSMakePoint(kLightsX + i * step, round((kBar - NSHeight(b[i].frame)) / 2));
        if (!NSEqualPoints(at, b[i].frame.origin)) [b[i] setFrameOrigin:at];
    }
}

int32_t wr_dress(void) {
    @autoreleasepool {
        int32_t n = 0;
        for (NSWindow *w in NSApp.windows) {
            if (!(w.styleMask & NSWindowStyleMaskTitled) || !w.toolbar) continue;
            NSRect f = w.frame;
            w.toolbar = nil;
            [w setFrame:f display:NO];
            for (NSView *v in w.contentView.subviews) {
                if ([v isKindOfClass:NSVisualEffectView.class]) ((NSVisualEffectView *)v).material = NSVisualEffectMaterialHUDWindow;
            }
            place_lights(w);
            // AppKit puts the lights back whenever it lays the title bar out.
            for (NSNotificationName name in @[ NSWindowDidResizeNotification, NSWindowDidExitFullScreenNotification, NSWindowDidBecomeKeyNotification, NSWindowDidResignKeyNotification, NSWindowDidUpdateNotification ]) {
                [NSNotificationCenter.defaultCenter addObserverForName:name object:w queue:nil usingBlock:^(NSNotification *e) { place_lights(e.object); }];
            }
            n++;
        }
        return n;
    }
}

int32_t wr_is_dark(void) {
    @autoreleasepool {
        NSString *s = [NSUserDefaults.standardUserDefaults stringForKey:@"AppleInterfaceStyle"];
        return [s isEqualToString:@"Dark"] ? 1 : 0;
    }
}

/// The user asked for solid surfaces in place of see-through ones.
int32_t wr_is_solid(void) {
    @autoreleasepool { return NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceTransparency ? 1 : 0; }
}

static int64_t mtime_of(const struct stat *st) {
    return (int64_t)st->st_mtimespec.tv_sec * 1000000000LL + st->st_mtimespec.tv_nsec;
}

// ---- Folder changes.
static FSEventStreamRef g_stream;
// The watched folder as the app names it, and as events do.
static NSString *g_root, *g_real;

static void on_fs(ConstFSEventStreamRef s, void *info, size_t n, void *paths,
                  const FSEventStreamEventFlags *flags, const FSEventStreamEventId *ids) {
    @autoreleasepool {
        char **p = paths;
        bool tree = false, dirs = false;
        NSString *root, *real;
        pthread_mutex_lock(&g_mu);
        root = g_root;
        real = g_real;
        pthread_mutex_unlock(&g_mu);
        for (size_t i = 0; i < n; i++) {
            if (flags[i] & (kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved |
                            kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagMustScanSubDirs)) tree = true;
            if (flags[i] & kFSEventStreamEventFlagItemIsFile) {
                NSString *at = @(p[i]);
                if (real.length && [at hasPrefix:real]) at = [root stringByAppendingString:[at substringFromIndex:real.length]];
                if (at) push_event('c', at);
            } else dirs = true;
        }
        if (tree) push_event('t', dirs ? @"d" : nil);
    }
}

int32_t wr_watch(const uint8_t *root, size_t n) {
    @autoreleasepool {
        if (g_stream) {
            FSEventStreamStop(g_stream);
            FSEventStreamInvalidate(g_stream);
            FSEventStreamRelease(g_stream);
            g_stream = NULL;
        }
        if (!n) return 0;
        NSArray *paths = @[ str(root, n) ];
        char real[PATH_MAX];
        const char *at = realpath([paths[0] fileSystemRepresentation], real);
        pthread_mutex_lock(&g_mu);
        g_root = paths[0];
        g_real = at ? @(at) : g_root;
        pthread_mutex_unlock(&g_mu);
        g_stream = FSEventStreamCreate(NULL, on_fs, NULL, (__bridge CFArrayRef)paths, kFSEventStreamEventIdSinceNow,
                                       0.25, kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer);
        if (!g_stream) return 0;
        FSEventStreamSetDispatchQueue(g_stream, dispatch_queue_create("writer.watch", DISPATCH_QUEUE_SERIAL));
        return FSEventStreamStart(g_stream) ? 1 : 0;
    }
}

// ---- The notes changed last, found by walking the folder away from the app loop. Posts 'n' with the
// number of notes, then a path on each line, newest first. Skips what tree.blood skips.
#define NEWEST 40
static int g_scans; // Under `g_mu`: scans asked for since the running one began, counting it.

static bool noteworthy(const char *name) {
    const char *dot = strrchr(name, '.');
    return dot && dot != name && (!strcasecmp(dot, ".md") || !strcasecmp(dot, ".markdown") || !strcasecmp(dot, ".mdx") || !strcasecmp(dot, ".txt"));
}

static void scan(NSString *root) {
    @autoreleasepool {
        char *at[] = { (char *)root.fileSystemRepresentation, NULL };
        FTS *f = fts_open(at, FTS_PHYSICAL | FTS_NOCHDIR, NULL);
        if (!f) return;
        struct { int64_t time; char *path; } top[NEWEST];
        int k = 0;
        uint64_t n = 0;
        for (FTSENT *e; (e = fts_read(f));) {
            if (e->fts_level > 0 && (e->fts_name[0] == '.' || (e->fts_info == FTS_D &&
                (!strcmp(e->fts_name, "node_modules") || !strcmp(e->fts_name, "target") || !strcmp(e->fts_name, "dist"))))) {
                if (e->fts_info == FTS_D) fts_set(f, e, FTS_SKIP);
                continue;
            }
            if (e->fts_info != FTS_F || !noteworthy(e->fts_name) || strchr(e->fts_path, '\n')) continue;
            n++;
            int64_t t = mtime_of(e->fts_statp);
            if (k == NEWEST && t <= top[k - 1].time) continue;
            char *own = strdup(e->fts_path);
            if (!own) continue;
            if (k == NEWEST) free(top[--k].path);
            int i = k++;
            for (; i > 0 && top[i - 1].time < t; i--) top[i] = top[i - 1];
            top[i].time = t;
            top[i].path = own;
        }
        fts_close(f);
        NSMutableString *s = [NSMutableString stringWithFormat:@"%llu", (unsigned long long)n];
        for (int i = 0; i < k; i++) {
            NSString *p = @(top[i].path);
            // One event has to fit the app's buffer.
            if (p && [s lengthOfBytesUsingEncoding:NSUTF8StringEncoding] + [p lengthOfBytesUsingEncoding:NSUTF8StringEncoding] < 7000) [s appendFormat:@"\n%@", p];
            free(top[i].path);
        }
        push_event('n', [NSString stringWithFormat:@"%@\n%@", root, s]);
    }
}

int32_t wr_scan(const uint8_t *root, size_t n) {
    @autoreleasepool {
        static NSString *want; // Under `g_mu`.
        static dispatch_queue_t q;
        if (!n) return 0;
        if (!q) q = dispatch_queue_create("writer.scan", dispatch_queue_attr_make_with_qos_class(NULL, QOS_CLASS_UTILITY, 0));
        ensure_queue();
        pthread_mutex_lock(&g_mu);
        want = str(root, n);
        bool busy = g_scans++ > 0;
        pthread_mutex_unlock(&g_mu);
        if (busy) return 1;
        dispatch_async(q, ^{
            for (;;) {
                pthread_mutex_lock(&g_mu);
                NSString *r = want;
                g_scans = 1;
                pthread_mutex_unlock(&g_mu);
                scan(r);
                pthread_mutex_lock(&g_mu);
                bool again = g_scans > 1;
                if (!again) g_scans = 0;
                pthread_mutex_unlock(&g_mu);
                if (!again) return;
            }
        });
        return 1;
    }
}

// The start of a file. Files kept in the cloud are not fetched for it.
uint64_t wr_head(const uint8_t *p, size_t n, uint8_t *out, size_t cap) {
    @autoreleasepool {
        NSString *path = str(p, n);
        struct stat st;
        if (!path.length || stat(path.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode) || st.st_flags & SF_DATALESS) return 0;
        int fd = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
        if (fd < 0) return 0;
        ssize_t k = read(fd, out, cap);
        close(fd);
        return k > 0 ? (uint64_t)k : 0;
    }
}

// ---- Files.
static bool write_all(int fd, const uint8_t *p, size_t n) {
    while (n) {
        ssize_t k = write(fd, p, MIN(n, (size_t)1 << 30));
        if (k < 0 && errno == EINTR) continue;
        if (k <= 0) return false;
        p += k;
        n -= (size_t)k;
    }
    return true;
}

// The file a path leads to, through links whose last target may not exist yet.
static bool follow_links(const char *path, char out[PATH_MAX]) {
    if (strlcpy(out, path, PATH_MAX) >= PATH_MAX) return false;
    for (int i = 0; i < 32; i++) {
        struct stat st;
        if (lstat(out, &st) != 0 || !S_ISLNK(st.st_mode)) return true;
        char to[PATH_MAX];
        ssize_t n = readlink(out, to, sizeof to - 1);
        if (n < 0) return false;
        to[n] = 0;
        char *slash = strrchr(out, '/');
        if (to[0] == '/' || !slash) {
            if (strlcpy(out, to, PATH_MAX) >= PATH_MAX) return false;
        } else {
            slash[1] = 0;
            if (strlcat(out, to, PATH_MAX) >= PATH_MAX) return false;
        }
    }
    errno = ELOOP;
    return false;
}

// For a file in a folder that takes no new files. The old text is put back when writing fails.
static int64_t save_in_place(const char *path, const uint8_t *data, size_t n) {
    NSData *old = [NSData dataWithContentsOfFile:@(path)];
    int fd = open(path, O_WRONLY | O_CLOEXEC);
    if (fd < 0 || !old) { int e = errno; if (fd >= 0) close(fd); return -(int64_t)(e ?: EIO); }
    struct stat st;
    bool ok = write_all(fd, data, n) && ftruncate(fd, (off_t)n) == 0 && fsync(fd) == 0 && fstat(fd, &st) == 0;
    int e = errno;
    if (!ok && lseek(fd, 0, SEEK_SET) == 0 && write_all(fd, old.bytes, old.length)) (void)ftruncate(fd, (off_t)old.length);
    close(fd);
    return ok ? mtime_of(&st) : -(int64_t)(e ?: EIO);
}

// Writes beside the file, then swaps the name over, so a crash leaves the old text or the new one,
// never half. Returns the modification time, or minus the error.
int64_t wr_save(const uint8_t *path, size_t pn, const uint8_t *data, size_t dn, int32_t fresh) {
    @autoreleasepool {
        char to[PATH_MAX], tmp[PATH_MAX];
        NSString *given = str(path, pn);
        if (!given.length) return -ENOENT;
        if (!follow_links(given.fileSystemRepresentation, to)) return -(int64_t)errno;
        struct stat st;
        bool had = stat(to, &st) == 0;
        if (had && fresh) return -EEXIST;
        if (had && !S_ISREG(st.st_mode)) return -EISDIR;
        // Swapping the name would get past a locked or read-only file.
        if (had && access(to, W_OK) != 0) return -(int64_t)errno;
        const char *slash = strrchr(to, '/');
        if (!slash) return -EINVAL;
        uint32_t h = 2166136261u;
        for (const char *c = slash; *c; c++) h = (h ^ (uint8_t)*c) * 16777619u;
        if (snprintf(tmp, sizeof tmp, "%.*s/.writer-%08x.tmp", (int)(slash - to), to, h) >= (int)sizeof tmp) return -ENAMETOOLONG;
        unlink(tmp); // left by a crash
        int fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0666);
        if (fd < 0) {
            int e = errno;
            if (had && (e == EACCES || e == EPERM)) return save_in_place(to, data, dn);
            return -(int64_t)e;
        }
        bool ok = write_all(fd, data, dn);
        if (ok && had) {
            // Tags, comments, access lists, permissions and the creation date stay with the note.
            int old = open(to, O_RDONLY | O_CLOEXEC);
            if (old >= 0) {
                (void)fcopyfile(old, fd, NULL, COPYFILE_ACL | COPYFILE_XATTR);
                close(old);
            }
            if (st.st_uid != geteuid() || st.st_gid != getegid()) (void)fchown(fd, st.st_uid, st.st_gid);
            ok = fchmod(fd, st.st_mode & 07777) == 0;
            struct attrlist want = { .bitmapcount = ATTR_BIT_MAP_COUNT, .commonattr = ATTR_CMN_CRTIME };
            struct timespec born = st.st_birthtimespec;
            (void)fsetattrlist(fd, &want, &born, sizeof born, 0);
            if (st.st_flags & UF_HIDDEN) (void)fchflags(fd, st.st_flags & UF_HIDDEN);
        }
        // The text reaches the disk before the name does.
        if (ok && fcntl(fd, F_BARRIERFSYNC) != 0) ok = fsync(fd) == 0;
        struct stat now;
        ok = ok && fstat(fd, &now) == 0;
        int e = ok ? 0 : errno;
        if (close(fd) != 0 && ok) { ok = false; e = errno; }
        if (ok) {
            ok = (fresh ? renamex_np(tmp, to, RENAME_EXCL) : rename(tmp, to)) == 0;
            // Some shared volumes cannot refuse an existing name in one step.
            if (!ok && fresh && errno == ENOTSUP) ok = access(to, F_OK) != 0 && rename(tmp, to) == 0;
            if (!ok) e = errno;
        }
        if (!ok) {
            unlink(tmp);
            return -(int64_t)(e ?: EIO);
        }
        return mtime_of(&now);
    }
}

// A name for the file itself that stays the same when it is renamed or moved.
uint64_t wr_file_id(const uint8_t *p, size_t n, uint8_t *out, size_t cap) {
    @autoreleasepool {
        NSString *path = str(p, n);
        struct stat st;
        if (!path.length || stat(path.fileSystemRepresentation, &st) != 0) return 0;
        int k = snprintf((char *)out, cap, "/.vol/%d/%llu", st.st_dev, (unsigned long long)st.st_ino);
        return k > 0 && (size_t)k < cap ? (uint64_t)k : 0;
    }
}

// Where the file named by `wr_file_id` is now; 0 when it is gone or in the Trash.
uint64_t wr_where_is(const uint8_t *id, size_t n, uint8_t *out, size_t cap) {
    @autoreleasepool {
        if (!n) return 0;
        int fd = open(str(id, n).fileSystemRepresentation, O_EVTONLY | O_CLOEXEC);
        if (fd < 0) return 0;
        char at[PATH_MAX];
        struct stat st;
        bool ok = fcntl(fd, F_GETPATH, at) == 0 && fstat(fd, &st) == 0 && st.st_nlink > 0;
        close(fd);
        size_t k = ok ? strlen(at) : 0;
        if (!k || k > cap || strstr(at, "/.Trash/") || strstr(at, "/.Trashes/")) return 0;
        memcpy(out, at, k);
        return k;
    }
}

// Says what went wrong, once the app is back in its run loop.
int32_t wr_alert(const uint8_t *p, size_t n, int64_t err) {
    @autoreleasepool {
        NSString *title = str(p, n), *why = err ? @(strerror((int)err)) : @"";
        dispatch_async(dispatch_get_main_queue(), ^{
            NSAlert *a = [NSAlert new];
            a.messageText = title;
            a.informativeText = why;
            NSWindow *w = NSApp.keyWindow ?: NSApp.mainWindow ?: NSApp.orderedWindows.firstObject;
            if (w) [a beginSheetModalForWindow:w completionHandler:nil]; else [a runModal];
        });
        return 1;
    }
}

int32_t wr_rename(const uint8_t *a, size_t an, const uint8_t *b, size_t bn) {
    @autoreleasepool {
        NSString *from = str(a, an), *to = str(b, bn);
        struct stat x, y;
        if (!from.length || !to.length) return 0;
        // The same file under both names: only the case differs.
        if (lstat(from.fileSystemRepresentation, &x) == 0 && lstat(to.fileSystemRepresentation, &y) == 0 && x.st_ino == y.st_ino && x.st_dev == y.st_dev
            && [from caseInsensitiveCompare:to] == NSOrderedSame) return rename(from.fileSystemRepresentation, to.fileSystemRepresentation) == 0;
        // moveItem refuses to replace an existing file.
        return [NSFileManager.defaultManager moveItemAtPath:from toPath:to error:nil] ? 1 : 0;
    }
}

int32_t wr_trash(const uint8_t *p, size_t n) {
    @autoreleasepool {
        return [NSFileManager.defaultManager trashItemAtURL:[NSURL fileURLWithPath:str(p, n)] resultingItemURL:nil error:nil] ? 1 : 0;
    }
}

int64_t wr_mtime_ns(const uint8_t *p, size_t n) {
    @autoreleasepool {
        NSString *path = str(p, n);
        struct stat st;
        // Foundation throws on an empty path.
        if (!path.length || stat(path.fileSystemRepresentation, &st) != 0) return 0;
        return mtime_of(&st);
    }
}

int64_t wr_born_ns(const uint8_t *p, size_t n) {
    @autoreleasepool {
        NSString *path = str(p, n);
        struct stat st;
        if (!path.length || stat(path.fileSystemRepresentation, &st) != 0) return 0;
        return (int64_t)st.st_birthtimespec.tv_sec * 1000000000LL + st.st_birthtimespec.tv_nsec;
    }
}

int32_t wr_is_dir(const uint8_t *p, size_t n) {
    @autoreleasepool {
        BOOL dir = NO;
        return [NSFileManager.defaultManager fileExistsAtPath:str(p, n) isDirectory:&dir] && dir ? 1 : 0;
    }
}

static uint64_t copy_out(NSString *s, uint8_t *out, size_t cap) {
    NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
    if (!d || d.length > cap) return 0;
    memcpy(out, d.bytes, d.length);
    return d.length;
}

uint64_t wr_support_dir(uint8_t *out, size_t cap) {
    @autoreleasepool {
        NSString *home = NSProcessInfo.processInfo.environment[@"CFFIXED_USER_HOME"] ?: NSHomeDirectory();
        NSString *d = [home stringByAppendingPathComponent:@"Library/Application Support/writer-blood"];
        [NSFileManager.defaultManager createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:nil];
        return copy_out(d, out, cap);
    }
}

uint64_t wr_resource_dir(uint8_t *out, size_t cap) {
    @autoreleasepool { return copy_out(NSBundle.mainBundle.resourcePath ?: @"", out, cap); }
}

int32_t wr_copy_html(const uint8_t *h, size_t hn, const uint8_t *t, size_t tn) {
    @autoreleasepool {
        NSPasteboard *pb = NSPasteboard.generalPasteboard;
        [pb clearContents];
        [pb setString:str(h, hn) forType:NSPasteboardTypeHTML];
        return [pb setString:str(t, tn) forType:NSPasteboardTypeString] ? 1 : 0;
    }
}

int32_t wr_open_path(const uint8_t *p, size_t n) {
    @autoreleasepool {
        NSString *path = str(p, n);
        BOOL dir = NO;
        NSFileManager *fm = NSFileManager.defaultManager;
        if (![fm fileExistsAtPath:path isDirectory:&dir]) return 0;
        NSURL *u = [NSURL fileURLWithPath:path];
        NSWorkspace *ws = NSWorkspace.sharedWorkspace;
        // A link in a note must not start a program.
        BOOL runs = dir ? [ws isFilePackageAtPath:path] : [fm isExecutableFileAtPath:path];
        NSArray *scripts = @[ @"command", @"sh", @"tool", @"scpt", @"applescript", @"workflow", @"terminal", @"pkg", @"dmg", @"jar", @"webloc", @"inetloc", @"fileloc" ];
        if (runs || [scripts containsObject:path.pathExtension.lowercaseString]) [ws activateFileViewerSelectingURLs:@[ u ]];
        else [ws openURL:u];
        return 1;
    }
}

// ---- Pictures from the clipboard, and files dropped on the window.
static NSData *g_clip;

uint64_t wr_clip_from(NSPasteboard *pb) {
    g_clip = nil;
    // Tables and rich text bring a picture of themselves along; what is wanted there is the text. A
    // picture copied from a web page brings its address.
    NSString *s = [pb stringForType:NSPasteboardTypeString];
    if (s.length && !([s hasPrefix:@"http"] && [s rangeOfCharacterFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].location == NSNotFound)) return 0;
    uint64_t kind = 1;
    NSData *d = [pb dataForType:NSPasteboardTypePNG];
    if (!d && (d = [pb dataForType:@"public.jpeg"])) kind = 2;
    if (!d && (d = [pb dataForType:@"org.webmproject.webp"])) kind = 3;
    if (!d) {
        NSData *t = [pb dataForType:NSPasteboardTypeTIFF] ?: [pb dataForType:@"public.heic"];
        if (t) d = [[NSBitmapImageRep imageRepWithData:t] representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        kind = 1;
    }
    if (!d.length) return 0;
    g_clip = d;
    return (kind << 56) | (uint64_t)d.length;
}

uint64_t wr_clip_picture(void) {
    @autoreleasepool { return wr_clip_from(NSPasteboard.generalPasteboard); }
}

int32_t wr_clip_take(uint8_t *out, size_t cap) {
    NSData *d = g_clip;
    g_clip = nil;
    if (!d || d.length > cap) return 0;
    memcpy(out, d.bytes, d.length);
    return 1;
}

uint64_t wr_stamp(uint8_t *out, size_t cap) {
    time_t t = time(NULL);
    struct tm m;
    gmtime_r(&t, &m);
    char b[40];
    int n = snprintf(b, sizeof b, "%04d%02d%02d-%02d%02d%02d-%04x", m.tm_year + 1900, m.tm_mon + 1, m.tm_mday, m.tm_hour, m.tm_min, m.tm_sec, (unsigned)(arc4random() & 0xFFFF));
    if (n < 0 || (size_t)n > cap) return 0;
    memcpy(out, b, n);
    return n;
}

static NSArray<NSURL *> *dropped_files(id<NSDraggingInfo> info) {
    return [[info draggingPasteboard] readObjectsForClasses:@[ NSURL.class ] options:@{ NSPasteboardURLReadingFileURLsOnlyKey : @YES }];
}

static NSDragOperation drop_over(NSView *self, SEL cmd, id<NSDraggingInfo> info) {
    return [[info draggingPasteboard] canReadObjectForClasses:@[ NSURL.class ] options:@{ NSPasteboardURLReadingFileURLsOnlyKey : @YES }] ? NSDragOperationCopy : NSDragOperationNone;
}

static BOOL drop_done(NSView *self, SEL cmd, id<NSDraggingInfo> info) {
    NSArray<NSURL *> *urls = dropped_files(info);
    if (!urls.count) return NO;
    NSPoint p = [self convertPoint:[info draggingLocation] fromView:nil];
    double y = self.isFlipped ? p.y : self.bounds.size.height - p.y;
    // An event holds 8 KB; what does not fit is sent on its own.
    NSString *head = [NSString stringWithFormat:@"%d %d", (int)MAX(0, p.x), (int)MAX(0, y)];
    NSMutableString *all = [head mutableCopy];
    for (NSURL *u in urls) {
        if ([all lengthOfBytesUsingEncoding:NSUTF8StringEncoding] + [u.path lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 7000) {
            push_event('d', all);
            all = [head mutableCopy];
        }
        [all appendFormat:@"\n%@", u.path];
    }
    push_event('d', all);
    return YES;
}

int32_t wr_take_drops(void) {
    @autoreleasepool {
        Class c = objc_getClass("UiMetalView");
        if (!c || !NSApp) return 0;
        NSString *types = [NSString stringWithFormat:@"%s@:@", @encode(NSDragOperation)];
        class_addMethod(c, @selector(draggingEntered:), (IMP)drop_over, types.UTF8String);
        class_addMethod(c, @selector(draggingUpdated:), (IMP)drop_over, types.UTF8String);
        class_addMethod(c, @selector(performDragOperation:), (IMP)drop_done, "c@:@");
        int32_t n = 0;
        for (NSWindow *w in NSApp.windows) {
            NSMutableArray<NSView *> *todo = [NSMutableArray new];
            if (w.contentView) [todo addObject:w.contentView];
            while (todo.count) {
                NSView *v = todo.lastObject;
                [todo removeLastObject];
                if ([v isKindOfClass:c]) { [v registerForDraggedTypes:@[ NSPasteboardTypeFileURL ]]; n++; }
                [todo addObjectsFromArray:v.subviews];
            }
        }
        return n;
    }
}

// ---- Parts of speech, one ink per byte (see prose.blood).
int32_t wr_speech(const uint8_t *text, size_t n, uint8_t *inks, size_t cap) {
    @autoreleasepool {
        static NLTagger *tagger;
        if (!tagger) tagger = [[NLTagger alloc] initWithTagSchemes:@[ NLTagSchemeLexicalClass ]];
        NSString *s = str(text, n);
        if (!s.length) return 0;
        tagger.string = s;
        __block NSUInteger at = 0, byte = 0;
        [tagger enumerateTagsInRange:NSMakeRange(0, s.length) unit:NLTokenUnitWord scheme:NLTagSchemeLexicalClass
                             options:NLTaggerOmitWhitespace | NLTaggerOmitPunctuation
                          usingBlock:^(NLTag tag, NSRange r, BOOL *stop) {
            uint8_t ink = 0;
            if ([tag isEqualToString:NLTagNoun] || [tag isEqualToString:NLTagPersonalName]) ink = 20;
            else if ([tag isEqualToString:NLTagVerb]) ink = 21;
            else if ([tag isEqualToString:NLTagAdjective]) ink = 22;
            else if ([tag isEqualToString:NLTagAdverb]) ink = 23;
            else if ([tag isEqualToString:NLTagConjunction]) ink = 24;
            byte += [[s substringWithRange:NSMakeRange(at, r.location - at)] lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
            NSUInteger len = [[s substringWithRange:r] lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
            if (ink) for (NSUInteger k = byte; k < byte + len && k < cap; k++) inks[k] = ink;
            at = NSMaxRange(r);
            byte += len;
        }];
        return 1;
    }
}

// ---- Pictures, vector ones included.
static NSImage *g_picture;  // Read by the size call, drawn and let go by the one after it.

uint64_t wr_picture_size(const uint8_t *path, size_t pn, uint64_t max_px) {
    @autoreleasepool {
        NSImage *img = g_picture = [[NSImage alloc] initWithContentsOfFile:str(path, pn)];
        if (!img || img.size.width < 1 || img.size.height < 1) { g_picture = nil; return 0; }
        NSInteger pw = 0, ph = 0;
        for (NSImageRep *r in img.representations) if (r.pixelsWide > pw) { pw = r.pixelsWide; ph = r.pixelsHigh; }
        if (pw <= 0 || ph <= 0) { pw = img.size.width * 2; ph = img.size.height * 2; }
        double k = 1.0;
        if (pw > (NSInteger)max_px) k = (double)max_px / pw;
        if (ph * k > 4096) k = 4096.0 / ph;
        size_t w = MAX(1, (size_t)(pw * k)), h = MAX(1, (size_t)(ph * k));
        return ((uint64_t)w << 32) | h;
    }
}

int32_t wr_picture(uint64_t w, uint64_t h, uint8_t *out, size_t cap) {
    @autoreleasepool {
        NSImage *img = g_picture;
        g_picture = nil;
        if (!img || w * h * 4 > cap) return 0;
        memset(out, 0, w * h * 4);
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef c = CGBitmapContextCreate(out, w, h, 8, w * 4, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
        CGColorSpaceRelease(cs);
        if (!c) return 0;
        [NSGraphicsContext saveGraphicsState];
        NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:c flipped:NO];
        [img drawInRect:NSMakeRect(0, 0, w, h)];
        [NSGraphicsContext restoreGraphicsState];
        CGContextRelease(c);
        // The UI package wants the color of a see-through pixel at full strength.
        for (uint8_t *q = out, *end = out + w * h * 4; q < end; q += 4) {
            uint32_t a = q[3];
            if (a == 0 || a == 255) continue;
            for (int k = 0; k < 3; k++) { uint32_t x = (q[k] * 255u + a / 2) / a; q[k] = x > 255 ? 255 : (uint8_t)x; }
        }
        return 1;
    }
}

// ---- Math. Formulas are drawn by glyph number, which the UI package cannot do: it draws text. So
// the math font is registered as a copy whose character map puts glyph n at U+E000 + n, and at
// U+2800 + n - 6400 past the end of that range.
#define MATH_FONT @"/System/Library/Fonts/Supplemental/STIXTwoMath.otf"
#define MATH_PUA 6400

static uint32_t be32(const uint8_t *p) { return (uint32_t)p[0] << 24 | p[1] << 16 | p[2] << 8 | p[3]; }
static uint32_t be16(const uint8_t *p) { return (uint32_t)p[0] << 8 | p[1]; }
static void put32(NSMutableData *d, uint32_t v) { v = CFSwapInt32HostToBig(v); [d appendBytes:&v length:4]; }

/// Table `tag` of an OpenType file, or nil.
static NSData *sfnt_table(NSData *f, const char *tag) {
    const uint8_t *b = f.bytes;
    if (f.length < 12) return nil;
    for (uint32_t i = 0, n = be16(b + 4); i < n && 28 + 16 * i <= f.length; i++) {
        const uint8_t *r = b + 12 + 16 * i;
        if (memcmp(r, tag, 4) || (uint64_t)be32(r + 8) + be32(r + 12) > f.length) continue;
        return [f subdataWithRange:NSMakeRange(be32(r + 8), be32(r + 12))];
    }
    return nil;
}

static CTFontDescriptorRef glyph_font(NSString *path) CF_RETURNS_RETAINED {
    NSData *f = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
    NSData *maxp = f ? sfnt_table(f, "maxp") : nil;
    if (maxp.length < 6) return NULL;
    uint32_t n = be16((const uint8_t *)maxp.bytes + 4), low = MIN(n, MATH_PUA);
    // One format 12 subtable of two runs, sorted by character.
    NSMutableData *cmap = [NSMutableData new];
    put32(cmap, 1);
    put32(cmap, 3 << 16 | 10);
    put32(cmap, 12);
    put32(cmap, 12 << 16);
    put32(cmap, 16 + 24);
    put32(cmap, 0);
    put32(cmap, 2);
    put32(cmap, 0x2800); put32(cmap, 0x2800 + (n > low ? n - low - 1 : 0)); put32(cmap, n > low ? low : 0);
    put32(cmap, 0xE000); put32(cmap, 0xE000 + low - 1); put32(cmap, 0);
    // Tables in tag order; layout features are left out, so no glyph is ever swapped for another.
    const char *keep[] = { "CFF ", "OS/2", "cmap", "head", "hhea", "hmtx", "maxp", "name", "post" };
    const uint32_t k = sizeof keep / sizeof *keep;
    NSMutableData *head = [NSMutableData new], *body = [NSMutableData new];
    put32(head, 0x4F54544F);
    put32(head, k << 16 | 128);
    put32(head, 3 << 16 | (k * 16 - 128));
    for (uint32_t i = 0; i < k; i++) {
        NSData *t = strcmp(keep[i], "cmap") ? sfnt_table(f, keep[i]) : cmap;
        if (!t) return NULL;
        [head appendBytes:keep[i] length:4];
        put32(head, 0);
        put32(head, 12 + 16 * k + (uint32_t)body.length);
        put32(head, (uint32_t)t.length);
        [body appendData:t];
        [body increaseLengthBy:(4 - body.length % 4) % 4];
    }
    [head appendData:body];
    return CTFontManagerCreateFontDescriptorFromData((__bridge CFDataRef)head);
}

static CTFontRef g_math;

/// Opens the math font and copies its MATH table. Returns the size, 0 without the font.
uint64_t wr_math_table(uint8_t *out, size_t cap) {
    @autoreleasepool {
        if (!g_math) {
            CTFontDescriptorRef d = NULL;
            NSArray *all = CFBridgingRelease(CTFontManagerCreateFontDescriptorsFromURL((__bridge CFURLRef)[NSURL fileURLWithPath:MATH_FONT]));
            if (all.count) d = (__bridge CTFontDescriptorRef)all[0];
            if (d) g_math = CTFontCreateWithFontDescriptor(d, 1000, NULL);
        }
        if (!g_math) return 0;
        NSData *t = CFBridgingRelease(CTFontCopyTable(g_math, kCTFontTableMATH, kCTFontTableOptionNoOptions));
        if (!t || t.length > cap) return 0;
        memcpy(out, t.bytes, t.length);
        return t.length;
    }
}

/// The glyph of a character, 0 when the font has none.
uint32_t wr_math_glyph(uint32_t cp) {
    UniChar u[2] = { (UniChar)cp, 0 };
    CGGlyph g[2] = { 0, 0 };
    CFIndex n = 1;
    if (cp > 0xFFFF) {
        u[0] = (UniChar)(0xD800 + ((cp - 0x10000) >> 10));
        u[1] = (UniChar)(0xDC00 + ((cp - 0x10000) & 0x3FF));
        n = 2;
    }
    return g_math && CTFontGetGlyphsForCharacters(g_math, u, g, n) ? g[0] : 0;
}

/// Advance, left, bottom, right and top of a glyph in thousandths of its size.
int32_t wr_math_box(uint32_t glyph, float *out, size_t cap) {
    if (!g_math || cap < 5 || glyph >= (uint32_t)CTFontGetGlyphCount(g_math)) return 0;
    CGGlyph g = (CGGlyph)glyph;
    CGRect r = CTFontGetBoundingRectsForGlyphs(g_math, kCTFontOrientationHorizontal, &g, NULL, 1);
    out[0] = (float)CTFontGetAdvancesForGlyphs(g_math, kCTFontOrientationHorizontal, &g, NULL, 1);
    out[1] = out[2] = out[3] = out[4] = 0;
    if (!CGRectIsNull(r) && r.size.width > 0) {
        out[1] = (float)CGRectGetMinX(r);
        out[2] = (float)CGRectGetMinY(r);
        out[3] = (float)CGRectGetMaxX(r);
        out[4] = (float)CGRectGetMaxY(r);
    }
    return 1;
}

// ---- Diagrams. The app lays a diagram out and hands over a flat list of path, paint and text steps;
// this turns it into pixels. Codes match draw.blood.
static CTFontRef ui_font(double size, int weight) CF_RETURNS_RETAINED {
    NSFontWeight w = weight >= 2 ? NSFontWeightSemibold : weight == 1 ? NSFontWeightMedium : NSFontWeightRegular;
    return (CTFontRef)CFBridgingRetain(weight < 0 ? [NSFont monospacedSystemFontOfSize:size weight:NSFontWeightRegular] : [NSFont systemFontOfSize:size weight:w]);
}

/// Advance of each Latin-1 character in ems: regular, then medium, semibold and mono.
uint64_t wr_text_table(float *out, size_t cap) {
    if (cap < 1024) return 0;
    @autoreleasepool {
        for (int k = 0; k < 4; k++) {
            CTFontRef f = ui_font(13, k == 3 ? -1 : k);
            for (int c = 0; c < 256; c++) {
                UniChar u = (UniChar)c;
                CGGlyph g = 0;
                double a = 0;
                if (c >= 32 && CTFontGetGlyphsForCharacters(f, &u, &g, 1)) a = CTFontGetAdvancesForGlyphs(f, kCTFontOrientationHorizontal, &g, NULL, 1);
                out[k * 256 + c] = (float)(a / 13.0);
            }
            CFRelease(f);
        }
    }
    return 1024;
}

static void set_ink(CGContextRef c, CGColorSpaceRef cs, float rgb, float a, bool stroke) {
    uint32_t v = (uint32_t)rgb;
    CGFloat q[4] = { (v >> 16 & 255) / 255.0, (v >> 8 & 255) / 255.0, (v & 255) / 255.0, a };
    CGColorRef k = CGColorCreate(cs, q);
    if (stroke) CGContextSetStrokeColorWithColor(c, k); else CGContextSetFillColorWithColor(c, k);
    CGColorRelease(k);
}

/// Draws the steps `op` over a plain background into `out`, RGBA, `w` by `h` pixels. 1 when done.
int32_t wr_draw(const float *op, size_t n, const uint8_t *text, size_t tn, uint64_t w, uint64_t h, float scale, uint32_t bg, uint8_t *out, size_t cap) {
    if (!w || !h || w > 8192 || h > 8192 || w * h * 4 > cap) return 0;
    @autoreleasepool {
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef c = CGBitmapContextCreate(out, w, h, 8, w * 4, cs, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
        if (!c) { CGColorSpaceRelease(cs); return 0; }
        set_ink(c, cs, bg, 1, false);
        CGContextFillRect(c, CGRectMake(0, 0, w, h));
        CGContextTranslateCTM(c, 0, h);
        CGContextScaleCTM(c, scale, -scale);
        CGContextSetTextMatrix(c, CGAffineTransformMakeScale(1, -1));
        CGContextSetShouldSmoothFonts(c, false);
        CGContextSetShouldSubpixelPositionFonts(c, true);
        CGContextSetLineJoin(c, kCGLineJoinRound);
        static const uint8_t args[16] = { 0, 2, 2, 6, 0, 5, 4, 5, 2, 6, 2, 0, 9, 0, 0, 0 };
        bool ok = true;
        for (size_t i = 0; i < n;) {
            unsigned k = (unsigned)op[i++];
            if (k == 0 || k > 12 || i + args[k] > n) { ok = false; break; }
            const float *a = op + i;
            i += args[k];
            switch (k) {
            case 1: CGContextMoveToPoint(c, a[0], a[1]); break;
            case 2: CGContextAddLineToPoint(c, a[0], a[1]); break;
            case 3: CGContextAddCurveToPoint(c, a[0], a[1], a[2], a[3], a[4], a[5]); break;
            case 4: CGContextClosePath(c); break;
            case 5: {
                CGFloat r = MAX(0, MIN(a[4], MIN(a[2], a[3]) / 2));
                CGPathRef p = CGPathCreateWithRoundedRect(CGRectMake(a[0], a[1], MAX(a[2], 0.01), MAX(a[3], 0.01)), r, r, NULL);
                CGContextAddPath(c, p);
                CGPathRelease(p);
                break;
            }
            case 6: CGContextAddEllipseInRect(c, CGRectMake(a[0], a[1], a[2], a[3])); break;
            case 7: CGContextAddArc(c, a[0], a[1], a[2], a[3], a[4], 0); break;
            case 8: set_ink(c, cs, a[0], a[1], false); CGContextFillPath(c); break;
            case 9: {
                set_ink(c, cs, a[0], a[1], true);
                CGContextSetLineWidth(c, a[2]);
                CGFloat d[2] = { a[3], a[4] };
                CGContextSetLineDash(c, 0, d, a[3] > 0 ? 2 : 0);
                CGContextSetLineCap(c, a[5] > 0 ? kCGLineCapRound : kCGLineCapButt);
                CGContextStrokePath(c);
                break;
            }
            case 10: {
                // Fill and keep the path for the outline that follows.
                CGPathRef p = CGContextCopyPath(c);
                set_ink(c, cs, a[0], a[1], false);
                CGContextFillPath(c);
                if (p) { CGContextAddPath(c, p); CGPathRelease(p); }
                break;
            }
            case 11: CGContextBeginPath(c); break;
            case 12: {
                // x, baseline, size, weight, align (0 left, 1 center, 2 right), color, alpha, offset, length
                size_t at = (size_t)a[7], len = (size_t)a[8];
                if (at + len > tn) { ok = false; break; }
                NSString *s = [[NSString alloc] initWithBytes:text + at length:len encoding:NSUTF8StringEncoding];
                if (!s.length) break;
                CTFontRef f = ui_font(a[2], (int)a[3]);
                set_ink(c, cs, a[5], a[6], false);
                NSDictionary *d = @{ (id)kCTFontAttributeName: (__bridge id)f, (id)kCTForegroundColorFromContextAttributeName: @YES };
                CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)[[NSAttributedString alloc] initWithString:s attributes:d]);
                double tw = CTLineGetTypographicBounds(line, NULL, NULL, NULL);
                CGContextSetTextPosition(c, a[0] - tw * a[4] / 2, a[1]);
                CTLineDraw(line, c);
                CFRelease(line);
                CFRelease(f);
                break;
            }
            }
        }
        CGContextRelease(c);
        CGColorSpaceRelease(cs);
        if (ok) for (size_t i = 3; i < w * h * 4; i += 4) out[i] = 255;
        return ok;
    }
}

// ---- Fonts. The UI package takes the first face of a font file, which for Apple's variable fonts
// is the thinnest. This stands in front of the CoreText call it uses, so a path can name its face:
// "/System/Library/Fonts/SFNSItalic.ttf#.SFNS-RegularItalic".
CFArrayRef CTFontManagerCreateFontDescriptorsFromURL(CFURLRef url) {
    static CFArrayRef (*real)(CFURLRef);
    if (!real) real = dlsym(RTLD_NEXT, "CTFontManagerCreateFontDescriptorsFromURL");
    NSString *path = ((__bridge NSURL *)url).path;
    NSRange hash = [path rangeOfString:@"#" options:NSBackwardsSearch];
    if (hash.location == NSNotFound) return real(url);
    NSString *face = [path substringFromIndex:hash.location + 1];
    if ([face isEqualToString:@"glyphs"]) {
        CTFontDescriptorRef d = glyph_font([path substringToIndex:hash.location]);
        return d ? CFBridgingRetain(@[ CFBridgingRelease(d) ]) : NULL;
    }
    NSArray *all = CFBridgingRelease(real((__bridge CFURLRef)[NSURL fileURLWithPath:[path substringToIndex:hash.location]]));
    for (id d in all) {
        NSString *name = CFBridgingRelease(CTFontDescriptorCopyAttribute((__bridge CTFontDescriptorRef)d, kCTFontNameAttribute));
        if ([name isEqualToString:face]) return CFBridgingRetain(@[ d ]);
    }
    return all.count ? CFBridgingRetain(all) : NULL;
}

// ---- Shaped lines. Measuring a line and drawing it both ask CoreText to shape the same text, and
// asking for the x of n places walks the line n times. These stand in front of the two CoreText
// calls `pkg/ui` makes, keep the lines shaped last, and answer places from one walk.
#define LINE_SETS 128u
#define LINE_WAYS 2u
#define LINE_MAX_UNITS 4096

typedef struct {
    CTLineRef line;
    CTFontRef font;   // Retained, so its address stays unique.
    UniChar *text;
    double *at;       // x before each unit and after the last; NULL until asked for.
    uint64_t hash;
    uint32_t len, used;
    bool walked;
} ShapedLine;

static ShapedLine g_lines[LINE_SETS][LINE_WAYS];
static ShapedLine *g_last_line;
static uint32_t g_line_clock;

static bool plain_units(const UniChar *t, CFIndex n) {
    // One unit, one glyph, one caret stop: Latin letters and common punctuation.
    for (CFIndex i = 0; i < n; i++) {
        UniChar c = t[i];
        if (c < 0x20 || (c >= 0x7F && c < 0xA0) || c == 0xAD || (c >= 0x250 && (c < 0x2010 || c > 0x2027))) return false;
    }
    return true;
}

static void walk_line(ShapedLine *e) {
    e->walked = true;
    if (!plain_units(e->text, e->len)) return;
    double *at = malloc((e->len + 1) * sizeof *at);
    if (!at) return;
    CFArrayRef runs = CTLineGetGlyphRuns(e->line);
    static CFIndex ix[LINE_MAX_UNITS];
    static CGSize adv[LINE_MAX_UNITS], nat[LINE_MAX_UNITS];
    static CGGlyph gl[LINE_MAX_UNITS];
    CFIndex n = 0;
    double x = 0;
    for (CFIndex r = 0, rn = CFArrayGetCount(runs); r < rn; r++) {
        CTRunRef run = CFArrayGetValueAtIndex(runs, r);
        CFIndex gn = CTRunGetGlyphCount(run);
        CFRange range = CTRunGetStringRange(run);
        if (CTRunGetStatus(run) != kCTRunStatusNoStatus || range.location != n || range.length != gn || n + gn > e->len) goto odd;
        CTRunGetStringIndices(run, CFRangeMake(0, 0), ix);
        CTRunGetAdvances(run, CFRangeMake(0, 0), adv);
        CTRunGetGlyphs(run, CFRangeMake(0, 0), gl);
        CTFontRef font = CFDictionaryGetValue(CTRunGetAttributes(run), kCTFontAttributeName);
        CTFontGetAdvancesForGlyphs(font, kCTFontOrientationHorizontal, gl, nat, gn);
        for (CFIndex i = 0; i < gn; i++) {
            if (ix[i] != n) goto odd;
            if (!n) at[0] = 0;
            at[++n] = x + (adv[i].width + nat[i].width) / 2;  // CoreText splits a kern down the middle.
            x += adv[i].width;
        }
    }
    if (n != e->len) goto odd;
    e->at = at;
    return;
odd:
    free(at);
}

CTLineRef CTLineCreateWithAttributedString(CFAttributedStringRef s) {
    static CTLineRef (*real)(CFAttributedStringRef);
    if (!real) real = dlsym(RTLD_NEXT, "CTLineCreateWithAttributedString");
    CFStringRef str = CFAttributedStringGetString(s);
    CFIndex n = CFStringGetLength(str);
    if (!pthread_main_np() || n <= 0 || n > LINE_MAX_UNITS) return real(s);
    CFRange whole = { 0, 0 };
    CFDictionaryRef attrs = CFAttributedStringGetAttributes(s, 0, &whole);
    CTFontRef font = CFDictionaryGetCount(attrs) == 1 && whole.length == n ? CFDictionaryGetValue(attrs, kCTFontAttributeName) : NULL;
    if (!font) return real(s);
    UniChar text[LINE_MAX_UNITS];
    CFStringGetCharacters(str, CFRangeMake(0, n), text);
    uint64_t h = (uintptr_t)font ^ ((uint64_t)n << 48);
    for (CFIndex i = 0; i < n; i++) h = (h ^ text[i]) * 1099511628211uLL;
    h ^= h >> 32;
    ShapedLine *set = g_lines[h & (LINE_SETS - 1)], *e = set;
    for (uint32_t i = 0; i < LINE_WAYS; i++) {
        ShapedLine *k = &set[i];
        if (k->line && k->hash == h && k->len == n && k->font == font && !memcmp(k->text, text, n * sizeof *text)) {
            k->used = ++g_line_clock;
            g_last_line = k;
            return CFRetain(k->line);
        }
        if (!k->line || (e->line && k->used < e->used)) e = k;
    }
    // The caller may lend its characters only for the call, so the kept line owns a copy.
    CFStringRef own = CFStringCreateWithCharacters(NULL, text, n);
    CFAttributedStringRef copy = own ? CFAttributedStringCreate(NULL, own, attrs) : NULL;
    CTLineRef line = copy ? real(copy) : NULL;
    if (copy) CFRelease(copy);
    if (own) CFRelease(own);
    if (!line) return real(s);
    UniChar *kept = realloc(e->text, n * sizeof *text);
    if (!kept) return line;
    memcpy(kept, text, n * sizeof *text);
    if (e->line) CFRelease(e->line);
    if (e->font) CFRelease(e->font);
    free(e->at);
    *e = (ShapedLine){ .line = CFRetain(line), .font = CFRetain(font), .text = kept, .hash = h, .len = (uint32_t)n, .used = ++g_line_clock };
    g_last_line = e;
    return line;
}

CGFloat CTLineGetOffsetForStringIndex(CTLineRef line, CFIndex i, CGFloat *second) {
    static CGFloat (*real)(CTLineRef, CFIndex, CGFloat *);
    if (!real) real = dlsym(RTLD_NEXT, "CTLineGetOffsetForStringIndex");
    ShapedLine *e = g_last_line;
    if (second || !pthread_main_np() || !e || e->line != line || i < 0 || i > e->len) return real(line, i, second);
    if (!e->walked) walk_line(e);
    return e->at ? e->at[i] : real(line, i, second);
}
