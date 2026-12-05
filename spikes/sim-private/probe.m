// Spike: drive a headless iOS simulator in a private device set through CoreSimulator,
// SimulatorKit's HID client and AccessibilityPlatformTranslation, as idb does.
// Usage: probe <set-path> <udid> <command> [args]
//   tree                    the frontmost app's accessibility tree, with frames (points)
//   at <x> <y>              the element at a point
//   tap <x> <y> [seconds]   a touch down and up at a point, held for seconds (long-press)
//   swipe <x1> <y1> <x2> <y2> [seconds] [steps] [holds]   (holds: 16 ms touch-downs at the end)
//   key <usage> [mods...]   a keyboard key by HID usage, with modifier usages held
//   text <string>           types a string as key presses (US layout, ASCII)
//   button <home|lock>      a hardware button
//   hwkbd <0|1>             the hardware keyboard connected or not (the soft keyboard shows when not)
//   press <x> <y>           AXPress on the element at a point
#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <mach/mach_time.h>
#import <mach/mach.h>

typedef struct { char opaque[0]; } IndigoMessage;
static IndigoMessage *(*ForMouse)(CGPoint *, CGPoint *, uint32_t target, NSEventType type, BOOL);
static IndigoMessage *(*ForKey)(uint32_t usage, uint32_t direction);
static IndigoMessage *(*ForButton)(uint32_t source, uint32_t direction, uint32_t target);

@interface Bridge : NSObject
@property id device;
@end
@implementation Bridge
- (id)accessibilityTranslationDelegateBridgeCallbackWithToken:(NSString *)token {
  return ^id(id request) {
    __block id response = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    ((void (*)(id, SEL, id, id, id))objc_msgSend)(self.device, sel_getUid("sendAccessibilityRequestAsync:completionQueue:completionHandler:"),
      request, dispatch_get_global_queue(0, 0), ^(id r) { response = r; dispatch_semaphore_signal(done); });
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC))) {
      fprintf(stderr, "accessibility request timed out\n");
      return [NSClassFromString(@"AXPTranslatorResponse") performSelector:sel_getUid("emptyResponse")];
    }
    return response;
  };
}
- (CGRect)accessibilityTranslationConvertPlatformFrameToSystem:(CGRect)rect withToken:(NSString *)token { return rect; }
- (id)accessibilityTranslationRootParentWithToken:(NSString *)token { return nil; }
@end

static void dump(id el, int depth, int maxDepth) {
  NSRect f = [el accessibilityFrame];
  NSString *role = [el accessibilityRole], *label = [el accessibilityLabel];
  id value = [el respondsToSelector:@selector(accessibilityValue)] ? [el accessibilityValue] : nil;
  id ident = [el respondsToSelector:@selector(accessibilityIdentifier)] ? [el accessibilityIdentifier] : nil;
  printf("%*s%s \"%s\"%s%s%s%s [%.0f,%.0f %.0fx%.0f]\n", depth * 2, "", role.UTF8String, label.UTF8String ?: "",
    value ? " value=" : "", value ? [[value description] UTF8String] : "", ident && [ident length] ? " id=" : "", ident && [ident length] ? [ident UTF8String] : "",
    f.origin.x, f.origin.y, f.size.width, f.size.height);
  if (depth >= maxDepth) return;
  for (id child in [el accessibilityChildren]) dump(child, depth + 1, maxDepth);
}

static id hid;
static void hidSend(IndigoMessage *m) {
  dispatch_semaphore_t done = dispatch_semaphore_create(0);
  __block NSError *failure = nil;
  ((void (*)(id, SEL, void *, BOOL, id, id))objc_msgSend)(hid, sel_getUid("sendWithMessage:freeWhenDone:completionQueue:completion:"),
    m, YES, dispatch_get_global_queue(0, 0), ^(NSError *e) { failure = e; dispatch_semaphore_signal(done); });
  dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
  if (failure) fprintf(stderr, "hid: %s\n", failure.description.UTF8String);
}

static CGSize screenPoints;  // the device's screen in points
static void touch(CGPoint p, NSEventType type) {
  CGPoint ratio = CGPointMake(p.x / screenPoints.width, p.y / screenPoints.height);
  // idb's layout (FBSimulatorIndigoHID): the mouse message's touch, repacked as a touch event
  // (type 2) of two payloads, the second marked 1, 2. A 32-byte header, then 144-byte payloads
  // whose event starts 16 bytes in; a touch's x and y ratios are doubles 12 and 20 bytes into it.
  enum { header = 0x20, payload = 144, event = 0x10, touchSize = 116 };
  char *base = (char *)ForMouse(&ratio, NULL, 0x32, type, NO);
  char *m = calloc(1, header + 2 * payload);
  *(uint32_t *)(m + 0x18) = payload;
  *(uint8_t *)(m + 0x1c) = 2;
  *(uint32_t *)(m + header) = 0x0b;
  uint64_t now = mach_absolute_time(); memcpy(m + header + 4, &now, 8);
  memcpy(m + header + event, base + header + event, touchSize);
  memcpy(m + header + event + 12, &ratio.x, 8); memcpy(m + header + event + 20, &ratio.y, 8);
  memcpy(m + header + payload, m + header, payload);
  *(uint32_t *)(m + header + payload + event) = 1;
  *(uint32_t *)(m + header + payload + event + 4) = 2;
  free(base);
  hidSend((IndigoMessage *)m);
}

int main(int argc, const char **argv) {
  @autoreleasepool {
    if (argc < 4) { fprintf(stderr, "usage: probe <set> <udid> <command> ...\n"); return 64; }
    dlopen("/Library/Developer/PrivateFrameworks/CoreSimulator.framework/CoreSimulator", RTLD_NOW);
    void *sk = dlopen("/Applications/Xcode.app/Contents/SharedFrameworks/SimulatorKit.framework/SimulatorKit", RTLD_NOW);
    dlopen("/System/Library/PrivateFrameworks/AccessibilityPlatformTranslation.framework/AccessibilityPlatformTranslation", RTLD_NOW);
    ForMouse = dlsym(sk, "IndigoHIDMessageForMouseNSEvent");
    ForKey = dlsym(sk, "IndigoHIDMessageForKeyboardArbitrary");
    ForButton = dlsym(sk, "IndigoHIDMessageForButton");
    NSError *error = nil;
    id context = ((id (*)(id, SEL, id, NSError **))objc_msgSend)(NSClassFromString(@"SimServiceContext"), sel_getUid("sharedServiceContextForDeveloperDir:error:"), @"/Applications/Xcode.app/Contents/Developer", &error);
    id set = ((id (*)(id, SEL, id, NSError **))objc_msgSend)(context, sel_getUid("deviceSetWithPath:error:"), @(argv[1]), &error);
    id device = [[set performSelector:sel_getUid("devicesByUDID")] objectForKey:[[NSUUID alloc] initWithUUIDString:@(argv[2])]];
    if (!device) { fprintf(stderr, "no device %s in %s (%s)\n", argv[2], argv[1], error.description.UTF8String); return 1; }
    NSString *command = @(argv[3]);
    NSDate *start = [NSDate date];

    // The screen's size in points: the device type's main screen size / scale.
    id type = [device performSelector:sel_getUid("deviceType")];
    CGSize pixels = ((CGSize (*)(id, SEL))objc_msgSend)(type, sel_getUid("mainScreenSize"));
    float scale = ((float (*)(id, SEL))objc_msgSend)(type, sel_getUid("mainScreenScale"));
    screenPoints = CGSizeMake(pixels.width / scale, pixels.height / scale);

    if ([@[@"tree", @"at", @"press", @"app"] containsObject:command]) {
      id translator = [NSClassFromString(@"AXPTranslator") performSelector:sel_getUid("sharedInstance")];
      Bridge *bridge = [Bridge new]; bridge.device = device;
      [translator performSelector:sel_getUid("setBridgeTokenDelegate:") withObject:bridge];
      [translator performSelector:sel_getUid("setAccessibilityEnabled:") withObject:@YES];
      NSString *token = [NSUUID UUID].UUIDString;
      id obj;
      if ([command isEqual:@"tree"] || [command isEqual:@"app"]) {
        obj = ((id (*)(id, SEL, uint32_t, id))objc_msgSend)(translator, sel_getUid("frontmostApplicationWithDisplayId:bridgeDelegateToken:"), 0, token);
      } else {
        CGPoint p = CGPointMake(atof(argv[4]), atof(argv[5]));
        obj = ((id (*)(id, SEL, CGPoint, uint32_t, id))objc_msgSend)(translator, sel_getUid("objectAtPoint:displayId:bridgeDelegateToken:"), p, 0, token);
      }
      if (!obj) { fprintf(stderr, "no translation object\n"); return 1; }
      [obj performSelector:sel_getUid("setBridgeDelegateToken:") withObject:token];
      id el = [translator performSelector:sel_getUid("macPlatformElementFromTranslation:") withObject:obj];
      [[el performSelector:sel_getUid("translation")] performSelector:sel_getUid("setBridgeDelegateToken:") withObject:token];
      if ([command isEqual:@"press"]) { printf("press: %d\n", [el accessibilityPerformPress]); }
      else if ([command isEqual:@"app"] || (argc > 6 && [@(argv[6]) isEqual:@"attrs"])) {
        for (NSString *name in [el accessibilityAttributeNames]) {
          id v = [el accessibilityAttributeValue:name];
          printf("%s = %s\n", name.UTF8String, [[[v description] substringToIndex:MIN(120, [[v description] length])] UTF8String] ?: "nil");
        }
        printf("actions: %s\n", [[el accessibilityActionNames] description].UTF8String);
      }
      else if (argc > 6 && [@(argv[6]) isEqual:@"parent"]) { id p = [el accessibilityParent]; printf("parent: %s\n", [[p description] UTF8String] ?: "nil"); if (p) dump(p, 0, 0); }
      else if (argc > 6 && [@(argv[6]) isEqual:@"scrollto"]) { [el accessibilityPerformAction:@"AXScrollToVisible"]; printf("scrolled\n"); }
      else dump(el, 0, [command isEqual:@"tree"] ? 40 : 0);
    } else {
      hid = ((id (*)(id, SEL, id, NSError **))objc_msgSend)([NSClassFromString(@"SimulatorKit.SimDeviceLegacyHIDClient") alloc], sel_getUid("initWithDevice:error:"), device, &error);
      if (!hid) { fprintf(stderr, "no HID client: %s\n", error.description.UTF8String); return 1; }
      if ([command isEqual:@"tapratio"]) {
        // A tap by the fraction of the portrait screen, to learn how touches map once rotated.
        CGPoint p = CGPointMake(atof(argv[4]) * screenPoints.width, atof(argv[5]) * screenPoints.height);
        touch(p, NSEventTypeLeftMouseDown); usleep(50000); touch(p, NSEventTypeLeftMouseUp);
      } else if ([command isEqual:@"tap"]) {
        CGPoint p = CGPointMake(atof(argv[4]), atof(argv[5]));
        touch(p, NSEventTypeLeftMouseDown);
        usleep((argc > 6 ? atof(argv[6]) : 0.05) * 1e6);
        touch(p, NSEventTypeLeftMouseUp);
      } else if ([command isEqual:@"swipe"]) {
        CGPoint a = CGPointMake(atof(argv[4]), atof(argv[5])), b = CGPointMake(atof(argv[6]), atof(argv[7]));
        double seconds = argc > 8 ? atof(argv[8]) : 0.3; int steps = argc > 9 ? atoi(argv[9]) : 20; int holds = argc > 10 ? atoi(argv[10]) : 0;
        touch(a, NSEventTypeLeftMouseDown);
        for (int i = 1; i <= steps; i++) {
          touch(CGPointMake(a.x + (b.x - a.x) * i / steps, a.y + (b.y - a.y) * i / steps), NSEventTypeLeftMouseDown);
          usleep(seconds / steps * 1e6);
        }
        for (int i = 0; i < holds; i++) { touch(b, NSEventTypeLeftMouseDown); usleep(16000); }
        touch(b, NSEventTypeLeftMouseUp);
      } else if ([command isEqual:@"key"]) {
        for (int i = 5; i < argc; i++) hidSend(ForKey(atoi(argv[i]), 1));
        hidSend(ForKey(atoi(argv[4]), 1)); hidSend(ForKey(atoi(argv[4]), 2));
        for (int i = argc - 1; i >= 5; i--) hidSend(ForKey(atoi(argv[i]), 2));
      } else if ([command isEqual:@"text"]) {
        // US layout: a-z 4-29, 1-9 30-38, 0 39, space 44, shift 225.
        for (const char *c = argv[4]; *c; c++) {
          uint32_t u = 0; BOOL shift = NO; char ch = *c;
          if (ch >= 'a' && ch <= 'z') u = 4 + ch - 'a';
          else if (ch >= 'A' && ch <= 'Z') { u = 4 + ch - 'A'; shift = YES; }
          else if (ch >= '1' && ch <= '9') u = 30 + ch - '1';
          else if (ch == '0') u = 39; else if (ch == ' ') u = 44; else continue;
          if (shift) hidSend(ForKey(225, 1));
          hidSend(ForKey(u, 1)); hidSend(ForKey(u, 2));
          if (shift) hidSend(ForKey(225, 2));
        }
      } else if ([command isEqual:@"button"]) {
        uint32_t source = [@(argv[4]) isEqual:@"home"] ? 0 : 1;
        hidSend(ForButton(source, 1, 0x33)); hidSend(ForButton(source, 2, 0x33));
      } else if ([command isEqual:@"rotate"]) {
        // A GraphicsServices event, kGSEventDeviceOrientationChanged (50), whose data is the
        // orientation (1 portrait, 2 upside down, 3 landscape right, 4 landscape left), sent to
        // the device's PurpleWorkspacePort. GSEventRecord on 64-bit: type, subtype, location and
        // windowLocation (CGPoints), windowContextId, timestamp, window, flags, senderPID,
        // infoSize (CFIndex), then the data.
        mach_port_t port = ((mach_port_t (*)(id, SEL, id, NSError **))objc_msgSend)(device, sel_getUid("lookup:error:"), @"PurpleWorkspacePort", &error);
        if (!port) { fprintf(stderr, "no PurpleWorkspacePort: %s\n", error.description.UTF8String); return 1; }
        // The record's layout, as idb's FBSimulatorPurpleHID has it: the type (with the host
        // flag, 0x20000) right after the header, the data's size at 0x48 and the data at 0x4c.
        uint32_t layout = argc > 5 ? atoi(argv[5]) : 0;
        size_t size = layout ? 108 : 0x50;
        char *buffer = calloc(1, 128);
        mach_msg_header_t *header = (mach_msg_header_t *)buffer;
        header->msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, 0);
        header->msgh_size = (mach_msg_size_t)size;
        header->msgh_remote_port = port;
        header->msgh_id = 0x7b;
        *(uint32_t *)(buffer + 0x18) = 50 | 0x20000;
        uint64_t now = mach_absolute_time();
        if (layout) { memcpy(buffer + 72, &now, 8); *(int64_t *)(buffer + 96) = 4; *(uint32_t *)(buffer + 104) = atoi(argv[4]); }
        else { *(uint32_t *)(buffer + 0x48) = 4; *(uint32_t *)(buffer + 0x4c) = atoi(argv[4]); }
        kern_return_t kr = mach_msg(header, MACH_SEND_MSG, (mach_msg_size_t)size, 0, MACH_PORT_NULL, MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);
        free(buffer);
        mach_msg_size_t msize = (mach_msg_size_t)size;
        printf("rotate: kr=%d size=%u\n", kr, msize);
      } else if ([command isEqual:@"hwkbd"]) {
        BOOL ok = ((BOOL (*)(id, SEL, BOOL, uint8_t, NSError **))objc_msgSend)(device, sel_getUid("setHardwareKeyboardEnabled:keyboardType:error:"), atoi(argv[4]), 0, &error);
        printf("hwkbd: %d %s\n", ok, error.description.UTF8String ?: "");
      }
    }
    fprintf(stderr, "%s took %.3f s (screen %.0fx%.0f pt)\n", command.UTF8String, -start.timeIntervalSinceNow, screenPoints.width, screenPoints.height);
  }
  return 0;
}
