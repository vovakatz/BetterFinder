// In-process test driver for BetterFinder. drive.sh compiles this to a dylib and
// injects it with DYLD_INSERT_LIBRARIES. It reads a script of steps, runs them
// strictly in order on the main thread, and writes results to <out>/driver.log.
//
// Working from inside the process is deliberate: synthetic NSEvents and snapshots
// of the app's own window need no Accessibility or Screen Recording permission.
// See SKILL.md for the step reference.
#import <Cocoa/Cocoa.h>
#import <objc/runtime.h>

@interface NSWindow (DriverPrivate)
// AppKit's own lookup of which view a drag at this location goes to.
- (id)_findDragTargetFrom:(id<NSDraggingInfo>)info;
@end

static NSString *outDir;
static NSFileHandle *logHandle;
static CFAbsoluteTime startTime;
static NSArray<NSString *> *steps;
static NSUInteger stepIndex;
static NSString *currentStep = @"(startup)";
static NSMenu *openMenu;

static void runNextStep(void);

static void logLine(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void logLine(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSString *line = [NSString stringWithFormat:@"[%7.3f] %@\n", CFAbsoluteTimeGetCurrent() - startTime, message];
    [logHandle writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
}

// dispatch_after coalesces timers and fires late, so use a strict one-shot source.
static void after(double seconds, dispatch_block_t block) {
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, DISPATCH_TIMER_STRICT, dispatch_get_main_queue());
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), DISPATCH_TIME_FOREVER, 0);
    dispatch_source_set_event_handler(timer, ^{
        dispatch_source_cancel(timer);
        block();
    });
    dispatch_resume(timer);
}

static NSWindow *targetWindow;

static NSWindow *mainWindow(void) {
    if (targetWindow.isVisible) return targetWindow;
    for (NSWindow *window in NSApp.windows) {
        if (window.isVisible && window.contentView && window.frame.size.width > 300) return window;
    }
    return nil;
}

static void quitNow(int code) {
    logLine(@"quit");
    [logHandle synchronizeFile];
    _exit(code);
}

// MARK: - Snapshots

static NSBitmapImageRep *captureView(NSView *view) {
    NSBitmapImageRep *rep = [view bitmapImageRepForCachingDisplayInRect:view.bounds];
    [view cacheDisplayInRect:view.bounds toBitmapImageRep:rep];
    return rep;
}

static NSBitmapImageRep *captureWindow(NSWindow *window) {
    return captureView(window.contentView);
}

static NSTableView *firstTable(NSView *view) {
    if ([view isKindOfClass:NSTableView.class]) return (NSTableView *)view;
    for (NSView *subview in view.subviews) {
        NSTableView *table = firstTable(subview);
        if (table) return table;
    }
    return nil;
}

// The capture has an alpha channel, and viewers show translucent pixels misleadingly
// (a 20% tint can look solid), so the saved PNG is flattened onto white.
static void snap(NSString *name, NSView *view) {
    NSBitmapImageRep *rep = captureView(view);
    NSInteger width = rep.pixelsWide, height = rep.pixelsHigh;
    NSBitmapImageRep *flat = [[NSBitmapImageRep alloc]
        initWithBitmapDataPlanes:NULL pixelsWide:width pixelsHigh:height bitsPerSample:8
                 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace
                     bytesPerRow:0 bitsPerPixel:0];
    NSRect rect = NSMakeRect(0, 0, width, height);
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:flat];
    [NSColor.whiteColor setFill];
    NSRectFill(rect);
    [rep drawInRect:rect fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:NO hints:nil];
    [NSGraphicsContext restoreGraphicsState];
    NSData *png = [flat representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    [png writeToFile:[outDir stringByAppendingPathComponent:[name stringByAppendingString:@".png"]] atomically:YES];
    logLine(@"snap %@.png (%ldx%ld px)", name, (long)width, (long)height);
}

// Logs unflattened RGBA, so "nothing drawn here" reads as alpha 0. getPixel returns
// premultiplied values, so undo that to make colors comparable with the source color.
static void pixel(CGFloat x, CGFloat y, NSString *label) {
    NSWindow *window = mainWindow();
    NSBitmapImageRep *rep = captureWindow(window);
    CGFloat scale = rep.pixelsWide / window.contentView.bounds.size.width;
    NSUInteger rgba[5] = {0, 0, 0, 255, 0};
    [rep getPixel:rgba atX:(NSInteger)(x * scale) y:(NSInteger)(y * scale)];
    NSUInteger alpha = rgba[3];
    for (int channel = 0; channel < 3 && alpha > 0; channel++) {
        rgba[channel] = MIN(255, (rgba[channel] * 255 + alpha / 2) / alpha);
    }
    logLine(@"pixel %@ (%.0f,%.0f) rgba=(%lu,%lu,%lu,%lu)", label, x, y,
            (unsigned long)rgba[0], (unsigned long)rgba[1], (unsigned long)rgba[2], (unsigned long)alpha);
}

// MARK: - Input

static NSEvent *mouseEvent(NSEventType type, NSPoint point, NSWindow *window, NSInteger clicks, NSEventModifierFlags flags) {
    BOOL down = type == NSEventTypeLeftMouseDown || type == NSEventTypeRightMouseDown;
    return [NSEvent mouseEventWithType:type location:point modifierFlags:flags
                             timestamp:NSProcessInfo.processInfo.systemUptime
                          windowNumber:window.windowNumber context:nil eventNumber:0
                            clickCount:clicks pressure:down ? 1.0 : 0.0];
}

// Events must go through postEvent. sendEvent bypasses the queue, so NSTableView's
// mouse tracking loop never sees the mouse-up and the app hangs.
static void postClick(CGFloat x, CGFloat y, NSEventType downType, NSEventType upType, NSInteger clicks, NSEventModifierFlags flags) {
    NSWindow *window = mainWindow();
    NSPoint point = NSMakePoint(x, window.contentView.bounds.size.height - y);
    if (!window.isKeyWindow || !NSApp.isActive) {
        logLine(@"WARNING: window not key/active (key=%d active=%d); result may be invalid", window.isKeyWindow, NSApp.isActive);
    }
    // Hold each press like a real click does: .onTapGesture can miss a zero-length one.
    const double hold = 0.06;
    for (NSInteger count = 1; count <= clicks; count++) {
        double start = (count - 1) * 2 * hold;
        after(start, ^{ [NSApp postEvent:mouseEvent(downType, point, window, count, flags) atStart:NO]; });
        after(start + hold, ^{ [NSApp postEvent:mouseEvent(upType, point, window, count, flags) atStart:NO]; });
    }
}

// Press at one point, drag to another in small steps, and release, for SwiftUI
// DragGesture handles such as the panel dividers. Takes about half a second.
static void postMouseDrag(CGFloat x1, CGFloat y1, CGFloat x2, CGFloat y2) {
    NSWindow *window = mainWindow();
    CGFloat height = window.contentView.bounds.size.height;
    if (!window.isKeyWindow || !NSApp.isActive) {
        logLine(@"WARNING: window not key/active (key=%d active=%d); result may be invalid", window.isKeyWindow, NSApp.isActive);
    }
    const int steps = 10;
    const double interval = 0.03;
    after(0, ^{ [NSApp postEvent:mouseEvent(NSEventTypeLeftMouseDown, NSMakePoint(x1, height - y1), window, 1, 0) atStart:NO]; });
    for (int i = 1; i <= steps; i++) {
        NSPoint point = NSMakePoint(x1 + (x2 - x1) * i / steps, height - (y1 + (y2 - y1) * i / steps));
        after(i * interval, ^{ [NSApp postEvent:mouseEvent(NSEventTypeLeftMouseDragged, point, window, 1, 0) atStart:NO]; });
    }
    after((steps + 1) * interval, ^{ [NSApp postEvent:mouseEvent(NSEventTypeLeftMouseUp, NSMakePoint(x2, height - y2), window, 1, 0) atStart:NO]; });
}

// Tracking areas only react to the real cursor, so hand the views under the point
// the same callbacks they would get. The cursor itself doesn't move. List rows have
// their own hosting views inside the table, so the window's root view isn't enough.
static void moveMouse(CGFloat x, CGFloat y) {
    NSWindow *window = mainWindow();
    NSPoint point = NSMakePoint(x, window.contentView.bounds.size.height - y);
    NSEvent *event = mouseEvent(NSEventTypeMouseMoved, point, window, 0, 0);
    for (NSView *view = [window.contentView.superview hitTest:point]; view; view = view.superview) {
        if ([NSStringFromClass(view.class) containsString:@"Hosting"]) {
            [view mouseEntered:event];
            [view mouseMoved:event];
        }
        if (view == window.contentView) break;
    }
}

// Scrolls the scroll view under the point down by `points` (negative scrolls up). It
// moves the scroll view directly: a synthetic scroll-wheel event didn't move it.
static void scrollAt(CGFloat x, CGFloat y, CGFloat points) {
    NSWindow *window = mainWindow();
    NSPoint point = NSMakePoint(x, window.contentView.bounds.size.height - y);
    NSView *view = [window.contentView.superview hitTest:point];
    NSScrollView *scrollView = view.enclosingScrollView;
    if (!scrollView) { logLine(@"WARNING: scroll found no scroll view under (%.0f,%.0f)", x, y); return; }
    NSClipView *clip = scrollView.contentView;
    NSPoint origin = clip.bounds.origin;
    origin.y += clip.isFlipped ? points : -points;
    [clip scrollToPoint:[clip constrainBoundsRect:(NSRect){origin, clip.bounds.size}].origin];
    [scrollView reflectScrolledClipView:clip];
    logLine(@"scroll %@ to y=%.0f", NSStringFromClass(scrollView.class), clip.bounds.origin.y);
}

static NSEventModifierFlags parseModifiers(NSArray<NSString *> *names) {
    NSEventModifierFlags flags = 0;
    for (NSString *name in names) {
        if ([name isEqual:@"cmd"]) flags |= NSEventModifierFlagCommand;
        else if ([name isEqual:@"shift"]) flags |= NSEventModifierFlagShift;
        else if ([name isEqual:@"opt"]) flags |= NSEventModifierFlagOption;
        else if ([name isEqual:@"ctrl"]) flags |= NSEventModifierFlagControl;
    }
    return flags;
}

static void postKey(NSString *name, NSEventModifierFlags flags) {
    NSDictionary<NSString *, NSArray *> *named = @{
        @"return": @[@"\r", @36], @"escape": @[@"\x1b", @53], @"space": @[@" ", @49], @"tab": @[@"\t", @48], @"delete": @[@"\x7f", @51],
        @"left": @[[NSString stringWithFormat:@"%C", (unichar)NSLeftArrowFunctionKey], @123],
        @"right": @[[NSString stringWithFormat:@"%C", (unichar)NSRightArrowFunctionKey], @124],
        @"down": @[[NSString stringWithFormat:@"%C", (unichar)NSDownArrowFunctionKey], @125],
        @"up": @[[NSString stringWithFormat:@"%C", (unichar)NSUpArrowFunctionKey], @126],
    };
    NSString *characters = named[name] ? named[name][0] : name;
    unsigned short keyCode = named[name] ? [named[name][1] unsignedShortValue] : 0;
    NSWindow *window = mainWindow();
    // Menu shortcuts only recognise some keys in an event made from the key code,
    // which also has the character that the keyboard would send with Shift.
    NSDictionary<NSString *, NSNumber *> *codes = @{@"[": @33, @"]": @30, @".": @47, @"1": @18, @"2": @19,
                                                 @"n": @45, @"f": @3, @"s": @1, @"z": @6};
    if (flags & NSEventModifierFlagCommand && codes[name]) keyCode = codes[name].unsignedShortValue;
    BOOL isArrow = [@[@"up", @"down", @"left", @"right"] containsObject:name];
    if (isArrow) flags |= NSEventModifierFlagFunction | NSEventModifierFlagNumericPad;
    if ([name isEqual:@"delete"] || (flags & NSEventModifierFlagCommand && (isArrow || codes[name]))) {
        for (NSNumber *down in @[@YES, @NO]) {
            CGEventRef event = CGEventCreateKeyboardEvent(NULL, keyCode, down.boolValue);
            CGEventSetFlags(event, (CGEventFlags)flags);
            [NSApp postEvent:[NSEvent eventWithCGEvent:event] atStart:NO];
            CFRelease(event);
        }
        return;
    }
    for (NSNumber *type in @[@(NSEventTypeKeyDown), @(NSEventTypeKeyUp)]) {
        [NSApp postEvent:[NSEvent keyEventWithType:type.unsignedIntegerValue location:NSZeroPoint modifierFlags:flags
                                         timestamp:NSProcessInfo.processInfo.systemUptime
                                      windowNumber:window.windowNumber context:nil characters:characters
                       charactersIgnoringModifiers:characters isARepeat:NO keyCode:keyCode] atStart:NO];
    }
}

// MARK: - Drag and drop

// A real drag needs the window server, so this stands in for its session. Everything
// after that is real: AppKit picks the destination view, and SwiftUI handles the drop.
@interface DriverDrag : NSObject <NSDraggingInfo>
@property (nonatomic) NSPoint location;
@property (nonatomic, strong) NSPasteboard *pasteboard;
@property (nonatomic, weak) NSWindow *window;
@end

@implementation DriverDrag
@synthesize draggingFormation, animatesToDestination, numberOfValidItemsForDrop, springLoadingHighlight;
- (NSWindow *)draggingDestinationWindow { return self.window; }
- (NSDragOperation)draggingSourceOperationMask { return NSDragOperationCopy | NSDragOperationMove | NSDragOperationGeneric; }
- (NSPoint)draggingLocation { return self.location; }
- (NSPoint)draggedImageLocation { return self.location; }
- (NSImage *)draggedImage { return nil; }
- (NSPasteboard *)draggingPasteboard { return self.pasteboard; }
- (id)draggingSource { return nil; }
- (NSInteger)draggingSequenceNumber { return 1; }
- (void)slideDraggedImageTo:(NSPoint)screenPoint {}
- (NSArray<NSString *> *)namesOfPromisedFilesDroppedAtDestination:(NSURL *)dropDestination { return nil; }
- (void)enumerateDraggingItemsWithOptions:(NSDraggingItemEnumerationOptions)options forView:(NSView *)view
                                  classes:(NSArray<Class> *)classArray searchOptions:(NSDictionary *)searchOptions
                               usingBlock:(void (^)(NSDraggingItem *, NSInteger, BOOL *))block {}
- (void)resetSpringLoading {}
@end

static DriverDrag *activeDrag;
static id dragTarget;
static NSEventModifierFlags dragModifiers;

// The app reads Cmd from +[NSEvent modifierFlags], which reports the real keyboard.
static NSEventModifierFlags driverModifierFlags(id self, SEL _cmd) { return dragModifiers; }

static void overrideModifierFlags(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        method_setImplementation(class_getClassMethod(NSEvent.class, @selector(modifierFlags)), (IMP)driverModifierFlags);
    });
}

static NSString *operationName(NSDragOperation operation) {
    if (operation == NSDragOperationNone) return @"none";
    NSMutableArray *names = [NSMutableArray array];
    if (operation & NSDragOperationCopy) [names addObject:@"copy"];
    if (operation & NSDragOperationMove) [names addObject:@"move"];
    if (operation & NSDragOperationGeneric) [names addObject:@"generic"];
    return names.count ? [names componentsJoinedByString:@"+"] : [NSString stringWithFormat:@"0x%lx", (unsigned long)operation];
}

static void dragTo(CGFloat x, CGFloat y) {
    NSWindow *window = mainWindow();
    activeDrag.location = NSMakePoint(x, window.contentView.bounds.size.height - y);
    id target = [window _findDragTargetFrom:activeDrag];
    NSDragOperation operation = NSDragOperationNone;
    if (target != dragTarget) {
        if ([dragTarget respondsToSelector:@selector(draggingExited:)]) [dragTarget draggingExited:activeDrag];
        dragTarget = target;
        if ([target respondsToSelector:@selector(draggingEntered:)]) operation = [target draggingEntered:activeDrag];
    }
    if ([target respondsToSelector:@selector(draggingUpdated:)]) operation = [target draggingUpdated:activeDrag];
    logLine(@"drag (%.0f,%.0f) target=%@ operation=%@", x, y, target ? NSStringFromClass([target class]) : @"(none)", operationName(operation));
}

// Paths are relative to the fixtures folder, so a drag can't pick up anything else.
static void startDrag(NSString *paths, NSEventModifierFlags flags) {
    NSString *fixtures = [NSString stringWithUTF8String:getenv("DRIVER_FIXTURES")];
    NSMutableArray *urls = [NSMutableArray array];
    for (NSString *path in [paths componentsSeparatedByString:@","]) {
        [urls addObject:[NSURL fileURLWithPath:[fixtures stringByAppendingPathComponent:path]]];
    }
    overrideModifierFlags();
    dragModifiers = flags;
    activeDrag = [DriverDrag new];
    activeDrag.window = mainWindow();
    activeDrag.pasteboard = [NSPasteboard pasteboardWithUniqueName];
    [activeDrag.pasteboard clearContents];
    [activeDrag.pasteboard writeObjects:urls];
    dragTarget = nil;
}

static void cancelDrag(void) {
    if ([dragTarget respondsToSelector:@selector(draggingExited:)]) [dragTarget draggingExited:activeDrag];
    activeDrag = nil;
    dragTarget = nil;
}

static void finishDrop(void) {
    id target = dragTarget;
    BOOL prepared = ![target respondsToSelector:@selector(prepareForDragOperation:)] || [target prepareForDragOperation:activeDrag];
    BOOL performed = prepared && [target respondsToSelector:@selector(performDragOperation:)] && [target performDragOperation:activeDrag];
    if ([target respondsToSelector:@selector(concludeDragOperation:)]) [target concludeDragOperation:activeDrag];
    logLine(@"drop target=%@ prepared=%d performed=%d", target ? NSStringFromClass([target class]) : @"(none)", prepared, performed);
    activeDrag = nil;
    dragTarget = nil;
}

// MARK: - Inspecting views

// Rows live in AppKit tables, and the sidebar doesn't appear in snapshots, so this is
// how to find a sidebar row's coordinates.
static void logTables(NSView *view, NSView *root) {
    if ([view isKindOfClass:NSTableView.class]) {
        NSTableView *table = (NSTableView *)view;
        NSRect frame = [table convertRect:table.bounds toView:nil];
        logLine(@"table x=%.0f width=%.0f rows=%ld selected=%lu", frame.origin.x, frame.size.width, (long)table.numberOfRows,
                (unsigned long)table.selectedRowIndexes.count);
        CGFloat height = root.bounds.size.height;
        // A big folder would flood the log, and its rows are all the same height anyway.
        for (NSInteger row = 0; row < MIN(table.numberOfRows, 40); row++) {
            NSRect rect = [table convertRect:[table rectOfRow:row] toView:nil];
            logLine(@"  row %ld y=%.0f..%.0f", (long)row, height - NSMaxY(rect), height - NSMinY(rect));
        }
    }
    for (NSView *subview in view.subviews) logTables(subview, root);
}

static void collectControls(NSView *view, NSMutableArray *texts, NSMutableArray<NSButton *> *buttons) {
    if ([view isKindOfClass:NSButton.class]) [buttons addObject:(NSButton *)view];
    else if ([view isKindOfClass:NSTextField.class]) [texts addObject:((NSTextField *)view).stringValue];
    for (NSView *subview in view.subviews) collectControls(subview, texts, buttons);
}

static NSWindow *openSheet(void) {
    for (NSWindow *window in NSApp.windows) {
        if (window.isVisible && window.isSheet) return window;
    }
    return nil;
}

static void logAlert(void) {
    NSWindow *sheet = openSheet();
    if (!sheet) { logLine(@"alert: none open"); return; }
    NSMutableArray *texts = [NSMutableArray array];
    NSMutableArray<NSButton *> *buttons = [NSMutableArray array];
    collectControls(sheet.contentView, texts, buttons);
    NSMutableArray *titles = [NSMutableArray array];
    for (NSButton *button in buttons) [titles addObject:button.title];
    logLine(@"alert: %@ [%@]", [texts componentsJoinedByString:@" / "], [titles componentsJoinedByString:@" | "]);
}

static void pressButton(NSString *title) {
    NSWindow *sheet = openSheet();
    NSMutableArray *texts = [NSMutableArray array];
    NSMutableArray<NSButton *> *buttons = [NSMutableArray array];
    if (sheet) collectControls(sheet.contentView, texts, buttons);
    for (NSButton *button in buttons) {
        if ([button.title isEqual:title]) {
            [button performClick:nil];
            logLine(@"button: %@", title);
            return;
        }
    }
    logLine(@"WARNING: no alert button titled \"%@\"", title);
}

// MARK: - Context menus

// "Tags > Red" names an item in a submenu, which SwiftUI fills in when it opens.
static NSMenuItem *findMenuItem(NSString *path) {
    NSMenu *menu = openMenu;
    NSMenuItem *item = nil;
    for (NSString *title in [path componentsSeparatedByString:@" > "]) {
        if (item) {
            menu = item.submenu;
            if ([menu.delegate respondsToSelector:@selector(menuNeedsUpdate:)]) [menu.delegate menuNeedsUpdate:menu];
            if ([menu.delegate respondsToSelector:@selector(menuWillOpen:)]) [menu.delegate menuWillOpen:menu];
            [menu update];
        }
        item = [menu itemWithTitle:title];
        if (!item) return nil;
    }
    return item;
}

static void logMenu(NSString *path) {
    if (!openMenu) { logLine(@"menu: no context menu is open"); return; }
    NSMenu *menu = openMenu;
    if (path.length) {
        // Finding something inside it fills it in.
        findMenuItem([path stringByAppendingString:@" > "]);
        menu = findMenuItem(path).submenu;
    }
    NSMutableArray *titles = [NSMutableArray array];
    for (NSMenuItem *item in menu.itemArray) {
        if (item.isSeparatorItem) continue;
        [titles addObject:item.isEnabled ? item.title : [item.title stringByAppendingString:@" (disabled)"]];
    }
    logLine(@"menu: %@", [titles componentsJoinedByString:@" | "]);
}

static void pickMenuItem(NSString *title) {
    NSMenuItem *item = findMenuItem(title);
    if (!item) { logLine(@"pick: no open menu item titled \"%@\"", title); return; }
    // Same order as a real selection: the menu closes first, then the action fires.
    [openMenu cancelTrackingWithoutAnimation];
    after(0.1, ^{
        [NSApp sendAction:item.action to:item.target from:item];
        logLine(@"pick: %@", title);
    });
}

// Runs a menu bar item the way choosing it would, for shortcuts that synthetic keys
// don't reach. Cmd+Delete is one.
static BOOL chooseMenuItem(NSMenu *menu, NSString *title) {
    [menu update];
    for (NSMenuItem *item in menu.itemArray) {
        if ([item.title isEqual:title]) {
            if (!item.isEnabled) { logLine(@"WARNING: menu item \"%@\" is disabled", title); return YES; }
            [menu performActionForItemAtIndex:[menu indexOfItem:item]];
            logLine(@"mainmenu: %@", title);
            return YES;
        }
        if (item.submenu && chooseMenuItem(item.submenu, title)) return YES;
    }
    return NO;
}

// MARK: - Measurement

// A 2ms heartbeat on the main queue: the longest gap between ticks is the longest
// main-thread stall. It runs alongside later steps, so it has to start before the
// action it measures: a click's work is already over by the time the next step runs.
static void measureStall(double seconds) {
    __block CFAbsoluteTime last = CFAbsoluteTimeGetCurrent();
    CFAbsoluteTime begin = last;
    __block double longest = 0;
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, DISPATCH_TIMER_STRICT, dispatch_get_main_queue());
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, 2 * NSEC_PER_MSEC, 0);
    dispatch_source_set_event_handler(timer, ^{
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        longest = MAX(longest, now - last);
        last = now;
        if (now - begin >= seconds) {
            dispatch_source_cancel(timer);
            logLine(@"stall: longest %.1f ms", longest * 1000);
        }
    });
    dispatch_resume(timer);
}

// MARK: - Opening files

// A real drag would follow the user's mouse, so this only logs what it would carry.
static NSDraggingSession *driverBeginDrag(NSView *self, SEL _cmd, NSArray<NSDraggingItem *> *items, NSEvent *event, id source) {
    logLine(@"drag begins with %lu item(s)", items.count);
    for (NSDraggingItem *item in items) {
        id writer = item.item;
        NSPasteboard *pasteboard = [NSPasteboard pasteboardWithUniqueName];
        [pasteboard writeObjects:@[writer]];
        logLine(@"  %@", [NSURL URLFromPasteboard:pasteboard].path ?: [writer description]);
        [pasteboard releaseGlobally];
    }
    return [NSDraggingSession new];
}

// Logs what the app hands to macOS instead of opening it, so a run shows what would
// have opened without launching Preview or Finder and losing focus to them.
static BOOL isTerminal(NSView *view) {
    return [view conformsToProtocol:@protocol(NSTextInputClient)] && [NSStringFromClass(view.class) containsString:@"TerminalView"];
}

static NSView *firstTerminal(NSView *view) {
    if (isTerminal(view)) return view;
    for (NSView *subview in view.subviews) {
        NSView *found = firstTerminal(subview);
        if (found) return found;
    }
    return nil;
}

static NSPasteboard *stand_in;
static NSPasteboard *driverGeneralPasteboard(id self, SEL _cmd) { return stand_in; }

// The terminal only gives out its text by copying it. This keeps the copy off
// the developer's clipboard.
static void logTerminal(NSView *root) {
    NSView *terminal = firstTerminal(root);
    if (!terminal) {
        logLine(@"terminal: none is showing");
        return;
    }
    stand_in = [NSPasteboard pasteboardWithUniqueName];
    Method general = class_getClassMethod(NSPasteboard.class, @selector(generalPasteboard));
    IMP original = method_setImplementation(general, (IMP)driverGeneralPasteboard);
    [terminal performSelector:@selector(selectAll:) withObject:nil];
    [terminal performSelector:@selector(copy:) withObject:nil];
    method_setImplementation(general, original);
    NSString *text = [stand_in stringForType:NSPasteboardTypeString] ?: @"";
    [stand_in releaseGlobally];
    NSMutableArray *lines = [NSMutableArray array];
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        [lines addObject:[line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet]];
    }
    while (lines.count && [lines.lastObject length] == 0) [lines removeLastObject];
    logLine(@"terminal: %lu lines", (unsigned long)lines.count);
    for (NSString *line in lines) logLine(@"  | %@", line);
}

static BOOL driverOpenURL(id self, SEL _cmd, NSURL *url) {
    logLine(@"workspace open: %@", url.isFileURL ? url.path : url.absoluteString);
    return YES;
}

static void driverOpenURLsWithApp(id self, SEL _cmd, NSArray<NSURL *> *urls, NSURL *app, id configuration, id completion) {
    logLine(@"open with %@: %@", app.lastPathComponent, [[urls valueForKey:@"lastPathComponent"] componentsJoinedByString:@", "]);
}

// MARK: - Script runner

static void runStep(NSString *line) {
    NSArray<NSString *> *parts = [line componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    NSString *command = parts[0];
    NSArray<NSString *> *args = [parts subarrayWithRange:NSMakeRange(1, parts.count - 1)];
    NSString *rest = [args componentsJoinedByString:@" "];

    if ([command isEqual:@"wait"]) {
        after(args[0].doubleValue, ^{ runNextStep(); });
        return;
    }

    if ([command isEqual:@"stall"]) {
        measureStall(args[0].doubleValue);
    } else if ([command isEqual:@"move"]) {
        moveMouse(args[0].doubleValue, args[1].doubleValue);
        logLine(@"%@", line);
    } else if ([command isEqual:@"click"] || [command isEqual:@"dclick"]) {
        NSEventModifierFlags flags = parseModifiers([args subarrayWithRange:NSMakeRange(2, args.count - 2)]);
        NSInteger clicks = [command isEqual:@"dclick"] ? 2 : 1;
        postClick(args[0].doubleValue, args[1].doubleValue, NSEventTypeLeftMouseDown, NSEventTypeLeftMouseUp, clicks, flags);
        logLine(@"%@", line);
    } else if ([command isEqual:@"mdrag"]) {
        postMouseDrag(args[0].doubleValue, args[1].doubleValue, args[2].doubleValue, args[3].doubleValue);
        logLine(@"%@", line);
    } else if ([command isEqual:@"rclick"]) {
        // SwiftUI ignores a synthetic right mouse-down; Ctrl+click opens the real menu.
        postClick(args[0].doubleValue, args[1].doubleValue, NSEventTypeLeftMouseDown, NSEventTypeLeftMouseUp, 1, NSEventModifierFlagControl);
        logLine(@"%@", line);
    } else if ([command isEqual:@"key"]) {
        postKey(args[0], parseModifiers([args subarrayWithRange:NSMakeRange(1, args.count - 1)]));
        logLine(@"%@", line);
    } else if ([command isEqual:@"type"]) {
        // insertText: "succeeds" on plenty of non-text responders, so check focus first.
        NSResponder *responder = mainWindow().firstResponder;
        if ([responder isKindOfClass:NSTextView.class]) {
            [(NSTextView *)responder insertText:rest replacementRange:((NSTextView *)responder).selectedRange];
            logLine(@"type \"%@\"", rest);
        } else if ([responder isKindOfClass:NSView.class] && isTerminal((NSView *)responder)) {
            [(id<NSTextInputClient>)responder insertText:rest replacementRange:NSMakeRange(NSNotFound, 0)];
            logLine(@"type \"%@\" in the terminal", rest);
        } else {
            logLine(@"WARNING: type dropped \"%@\", focus is on %@", rest, NSStringFromClass(responder.class));
        }
    } else if ([command isEqual:@"terminal"]) {
        logTerminal(mainWindow().contentView);
    } else if ([command isEqual:@"drag"]) {
        if (!getenv("DRIVER_FAVORITES")) {
            logLine(@"ERROR: drag refused, the sidebar shows real favorites; pass --favorites to run");
            quitNow(2);
        }
        if (args.count > 2) startDrag(args[2], parseModifiers([args subarrayWithRange:NSMakeRange(3, args.count - 3)]));
        if (!activeDrag) { logLine(@"ERROR: drag has no active drag; name the files first"); quitNow(2); }
        dragTo(args[0].doubleValue, args[1].doubleValue);
    } else if ([command isEqual:@"drop"]) {
        if (!activeDrag) { logLine(@"ERROR: drop has no active drag"); quitNow(2); }
        finishDrop();
    } else if ([command isEqual:@"dragcancel"]) {
        cancelDrag();
        logLine(@"dragcancel");
    } else if ([command isEqual:@"tables"]) {
        logTables(mainWindow().contentView, mainWindow().contentView);
    } else if ([command isEqual:@"alert"]) {
        logAlert();
    } else if ([command isEqual:@"button"]) {
        pressButton(rest);
    } else if ([command isEqual:@"activate"]) {
        // Takes focus back from an app that grabbed it. Activation is asynchronous.
        [NSApp activateIgnoringOtherApps:YES];
        [mainWindow() makeKeyAndOrderFront:nil];
        logLine(@"activate");
    } else if ([command isEqual:@"scroll"]) {
        scrollAt(args[0].doubleValue, args[1].doubleValue, args[2].doubleValue);
    } else if ([command isEqual:@"appearance"]) {
        NSApp.appearance = [NSAppearance appearanceNamed:[rest isEqual:@"dark"] ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua];
        logLine(@"%@", line);
    } else if ([command isEqual:@"menubar"]) {
        NSMenu *menu = nil;
        for (NSMenuItem *item in NSApp.mainMenu.itemArray) if ([item.submenu.title isEqual:rest]) menu = item.submenu;
        // What opening it does to titles and check marks. Really opening it takes
        // the focus away from the app. View's items from macOS, such as Enter
        // Full Screen, may be missing here.
        if ([menu.delegate respondsToSelector:@selector(menuNeedsUpdate:)]) [menu.delegate menuNeedsUpdate:menu];
        if ([menu.delegate respondsToSelector:@selector(menuWillOpen:)]) [menu.delegate menuWillOpen:menu];
        [menu update];
        for (NSMenuItem *item in menu.itemArray) {
            if (!item.isSeparatorItem && !item.isHidden) logLine(@"menubar: %@%@%@ [%@]", item.state == NSControlStateValueOn ? @"✓ " : @"", item.title, item.isEnabled ? @"" : @" (disabled)", item.keyEquivalent);
        }
        if ([menu.delegate respondsToSelector:@selector(menuDidClose:)]) [menu.delegate menuDidClose:menu];
    } else if ([command isEqual:@"mainmenu"]) {
        if (!chooseMenuItem(NSApp.mainMenu, rest)) logLine(@"WARNING: no menu bar item titled \"%@\"", rest);
    } else if ([command isEqual:@"usewindow"]) {
        // Later steps act on the window with this title. "main" goes back.
        targetWindow = nil;
        // "#2" names the second app window in the order they opened, since
        // browser windows all have the same empty title.
        NSInteger index = [rest hasPrefix:@"#"] ? [rest substringFromIndex:1].integerValue : 0;
        NSInteger seen = 0;
        for (NSWindow *window in NSApp.windows) {
            if (!window.isVisible) continue;
            if (index > 0) {
                if (window.contentView && window.frame.size.width > 300 && ++seen == index) targetWindow = window;
                continue;
            }
            // Sheets have no title, so "sheet" names the open one.
            if ([rest isEqual:@"sheet"]) {
                if (window.isSheet) targetWindow = window;
                continue;
            }
            // Popovers have no title, so "popover" names the open one.
            BOOL isPopover = [NSStringFromClass(window.class) containsString:@"Popover"];
            if ([rest isEqual:@"popover"] ? isPopover : [window.title isEqual:rest]) targetWindow = window;
        }
        if (![rest isEqual:@"main"] && !targetWindow) logLine(@"WARNING: no visible window titled \"%@\"", rest);
        [mainWindow() makeKeyAndOrderFront:nil];
        logLine(@"usewindow %@ (%.0fx%.0f)", rest, mainWindow().contentView.bounds.size.width, mainWindow().contentView.bounds.size.height);
    } else if ([command isEqual:@"default"]) {
        logLine(@"default %@ = %@", rest, [NSUserDefaults.standardUserDefaults objectForKey:rest]);
    } else if ([command isEqual:@"menu"]) {
        logMenu(rest);
    } else if ([command isEqual:@"pick"]) {
        pickMenuItem(rest);
    } else if ([command isEqual:@"windows"]) {
        for (NSWindow *window in NSApp.windows) {
            logLine(@"window %@ \"%@\" visible=%d level=%ld %.0fx%.0f", NSStringFromClass(window.class), window.title, window.isVisible,
                    (long)window.level, window.frame.size.width, window.frame.size.height);
        }
        logLine(@"runloop mode: %@", NSRunLoop.currentRunLoop.currentMode);
    } else if ([command isEqual:@"snap"]) {
        snap(args[0], mainWindow().contentView);
    } else if ([command isEqual:@"snaptoolbar"]) {
        // `snap` captures the content view, which leaves the toolbar blank. The
        // window's frame view holds the titlebar and toolbar too.
        snap(args[0], mainWindow().contentView.superview);
    } else if ([command isEqual:@"snappopover"]) {
        NSWindow *popover = nil;
        for (NSWindow *window in NSApp.windows) {
            if (window.isVisible && [NSStringFromClass(window.class) containsString:@"Popover"]) popover = window;
        }
        // The content view only: the frame view's glass background captures as noise.
        if (popover) snap(args[0], popover.contentView);
        else logLine(@"snappopover: no popover is open");
    } else if ([command isEqual:@"snapsidebar"]) {
        // The window capture leaves the sidebar blank, but its table renders alone.
        snap(args[0], firstTable(mainWindow().contentView));
    } else if ([command isEqual:@"pixel"]) {
        pixel(args[0].doubleValue, args[1].doubleValue, args.count > 2 ? args[2] : @"-");
    } else if ([command isEqual:@"touch"]) {
        // The only step that writes directly, so it's confined to generated fixtures.
        NSString *folder = [NSString stringWithUTF8String:getenv("DRIVER_FOLDER")];
        NSString *fixtures = [NSString stringWithUTF8String:getenv("DRIVER_FIXTURES")];
        if (![folder hasPrefix:fixtures]) {
            logLine(@"ERROR: touch refused, %@ is not a fixture folder", folder);
            quitNow(2);
        }
        [NSFileManager.defaultManager createFileAtPath:[folder stringByAppendingPathComponent:rest] contents:NSData.data attributes:nil];
        logLine(@"touch %@", rest);
    } else if ([command isEqual:@"quit"]) {
        quitNow(0);
    } else {
        logLine(@"ERROR: unknown step: %@", line);
        quitNow(2);
    }
    runNextStep();
}

static void runNextStep(void) {
    // Hop through the queue so events posted by the previous step get delivered.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (stepIndex >= steps.count) quitNow(0);
        currentStep = steps[stepIndex++];
        runStep(currentStep);
    });
}

// Activation is asynchronous and can lose a race with whatever app had focus, so
// keep asking. Failing here only warns: drive.sh then reports the run as invalid.
static void activateThenStart(NSWindow *window, int attempts) {
    [NSApp activateIgnoringOtherApps:YES];
    [window makeKeyAndOrderFront:nil];
    if ((NSApp.isActive && window.isKeyWindow) || attempts == 0) {
        logLine(@"window ready: %.0fx%.0f points", window.contentView.bounds.size.width, window.contentView.bounds.size.height);
        if (!NSApp.isActive || !window.isKeyWindow) logLine(@"WARNING: could not take focus");
        runNextStep();
    } else {
        after(0.1, ^{ activateThenStart(window, attempts - 1); });
    }
}

static void waitForWindowThenStart(int attempts) {
    NSWindow *window = mainWindow();
    if (window) {
        activateThenStart(window, 50);
    } else if (attempts > 0) {
        after(0.1, ^{ waitForWindowThenStart(attempts - 1); });
    } else {
        logLine(@"ERROR: no window appeared");
        quitNow(3);
    }
}

__attribute__((constructor)) static void start(void) {
    const char *script = getenv("DRIVER_SCRIPT"), *out = getenv("DRIVER_OUT"), *timeout = getenv("DRIVER_TIMEOUT");
    if (!script || !out) return;
    unsetenv("DYLD_INSERT_LIBRARIES");

    outDir = [NSString stringWithUTF8String:out];
    NSString *logPath = [outDir stringByAppendingPathComponent:@"driver.log"];
    [NSFileManager.defaultManager createFileAtPath:logPath contents:nil attributes:nil];
    logHandle = [NSFileHandle fileHandleForWritingAtPath:logPath];
    startTime = CFAbsoluteTimeGetCurrent();

    NSString *text = [NSString stringWithContentsOfFile:[NSString stringWithUTF8String:script] encoding:NSUTF8StringEncoding error:nil];
    NSMutableArray *lines = [NSMutableArray array];
    for (NSString *raw in [text componentsSeparatedByString:@"\n"]) {
        NSString *line = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (line.length && ![line hasPrefix:@"#"]) [lines addObject:line];
    }
    steps = lines;

    method_setImplementation(class_getInstanceMethod(NSWorkspace.class, @selector(openURL:)), (IMP)driverOpenURL);
    method_setImplementation(class_getInstanceMethod(NSWorkspace.class, @selector(openURLs:withApplicationAtURL:configuration:completionHandler:)), (IMP)driverOpenURLsWithApp);
    method_setImplementation(class_getInstanceMethod(NSView.class, @selector(beginDraggingSessionWithItems:event:source:)), (IMP)driverBeginDrag);

    [NSNotificationCenter.defaultCenter addObserverForName:NSMenuDidBeginTrackingNotification object:nil queue:nil
                                                usingBlock:^(NSNotification *note) { openMenu = note.object; }];
    [NSNotificationCenter.defaultCenter addObserverForName:NSMenuDidEndTrackingNotification object:nil queue:nil
                                                usingBlock:^(NSNotification *note) { openMenu = nil; }];

    // Says who took focus, which explains an invalid run.
    [NSWorkspace.sharedWorkspace.notificationCenter addObserverForName:NSWorkspaceDidActivateApplicationNotification object:nil queue:nil
        usingBlock:^(NSNotification *note) {
            NSRunningApplication *app = note.userInfo[NSWorkspaceApplicationKey];
            logLine(@"focus: %@ became active", app.localizedName);
        }];

    // Runs off the main thread, so it still fires when a step wedges the app.
    double limit = timeout ? atof(timeout) : 60;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(limit * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        logLine(@"WATCHDOG: exceeded %.0fs, stuck at step: %@", limit, currentStep);
        [logHandle synchronizeFile];
        _exit(124);
    });

    dispatch_async(dispatch_get_main_queue(), ^{ waitForWindowThenStart(150); });
}
