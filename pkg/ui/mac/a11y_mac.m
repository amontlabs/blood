// Native macOS accessibility cache (pkg/ui/mac/a11y_mac.m):
// Bridges incremental ui.engine.Access / TreeUpdate diffs (UiA11yNode) to persistent
// NSAccessibilityElement objects without touching mut App state during VoiceOver queries.
// Works headless when ns_view_or_null == NULL (zero display wakes or AppKit windows).
#if !__has_feature(objc_arc)
#error "pkg/ui/mac requires -fobjc-arc"
#endif
#import <Cocoa/Cocoa.h>
#include <limits.h>
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <xlocale.h>
#include "ui_abi.h"

typedef struct {
    int32_t x;
    int32_t y;
    int32_t w;
    int32_t h;
} UiCursorRect;
_Static_assert(sizeof(UiCursorRect) == 16, "UiCursorRect must have no padding");

#define A11Y_MAX_PARENT_DEPTH 128u

@class UiA11yStore;

// Standard macOS AXHeading role string (matches kAXHeadingRole / macOS 26+ NSAccessibilityHeadingRole
// while compiling cleanly against macOS 14/15 deployment targets without weak-symbol guards).
static NSAccessibilityRole const kUiAXHeadingRole = @"AXHeading";

static NSAccessibilityRole ns_role_for(uint8_t role) {
    switch (role) {
        case UI_A11Y_ROLE_GROUP:        return NSAccessibilityGroupRole;
        case UI_A11Y_ROLE_GRID:         return NSAccessibilityGridRole;
        case UI_A11Y_ROLE_SCROLL_VIEW:  return NSAccessibilityScrollAreaRole;
        case UI_A11Y_ROLE_LIST:         return NSAccessibilityTableRole;
        case UI_A11Y_ROLE_LIST_ITEM:    return NSAccessibilityRowRole;
        case UI_A11Y_ROLE_HEADING:      return kUiAXHeadingRole;
        case UI_A11Y_ROLE_LABEL:        return NSAccessibilityStaticTextRole;
        case UI_A11Y_ROLE_BUTTON:       return NSAccessibilityButtonRole;
        case UI_A11Y_ROLE_TEXT_FIELD:   return NSAccessibilityTextFieldRole;
        case UI_A11Y_ROLE_SWITCH:       return NSAccessibilityCheckBoxRole;
        case UI_A11Y_ROLE_DIALOG:       return NSAccessibilityGroupRole;
        case UI_A11Y_ROLE_EMBED:        return NSAccessibilityGroupRole;
        case UI_A11Y_ROLE_SLIDER:       return NSAccessibilitySliderRole;
        case UI_A11Y_ROLE_SPLITTER:     return NSAccessibilitySplitterRole;
        case UI_A11Y_ROLE_LINK:         return NSAccessibilityLinkRole;
        case UI_A11Y_ROLE_IMAGE:        return NSAccessibilityImageRole;
        case UI_A11Y_ROLE_CHECKBOX:     return NSAccessibilityCheckBoxRole;
        case UI_A11Y_ROLE_RADIO:        return NSAccessibilityRadioButtonRole;
        case UI_A11Y_ROLE_RADIO_GROUP:  return NSAccessibilityRadioGroupRole;
        case UI_A11Y_ROLE_MENU:         return NSAccessibilityMenuRole;
        case UI_A11Y_ROLE_MENU_ITEM:    return NSAccessibilityMenuItemRole;
        case UI_A11Y_ROLE_POPUP_BUTTON: return NSAccessibilityPopUpButtonRole;
        case UI_A11Y_ROLE_PROGRESS:     return NSAccessibilityProgressIndicatorRole;
        default:                        return NSAccessibilityGroupRole;
    }
}

static NSAccessibilitySubrole ns_landmark_subrole(uint32_t kind) {
    switch (kind) {
        case UI_A11Y_LANDMARK_REGION:        return @"AXLandmarkRegion";
        case UI_A11Y_LANDMARK_NAVIGATION:    return @"AXLandmarkNavigation";
        case UI_A11Y_LANDMARK_MAIN:          return @"AXLandmarkMain";
        case UI_A11Y_LANDMARK_SEARCH:        return @"AXLandmarkSearch";
        case UI_A11Y_LANDMARK_COMPLEMENTARY: return @"AXLandmarkComplementary";
        case UI_A11Y_LANDMARK_CONTENT_INFO:  return @"AXLandmarkContentInfo";
        case UI_A11Y_LANDMARK_BANNER:        return @"AXLandmarkBanner";
        default:                             return nil;
    }
}

static bool role_uses_title(uint8_t role) {
    switch (role) {
        case UI_A11Y_ROLE_BUTTON:
        case UI_A11Y_ROLE_SWITCH:
        case UI_A11Y_ROLE_CHECKBOX:
        case UI_A11Y_ROLE_RADIO:
        case UI_A11Y_ROLE_HEADING:
        case UI_A11Y_ROLE_LINK:
        case UI_A11Y_ROLE_MENU_ITEM:
        case UI_A11Y_ROLE_POPUP_BUTTON:
            return true;
        default:
            return false;
    }
}

static bool role_supports_text_ranges(uint8_t role) {
    return role == UI_A11Y_ROLE_TEXT_FIELD ||
           role == UI_A11Y_ROLE_LABEL ||
           role == UI_A11Y_ROLE_HEADING;
}

static NSRange snap_surrogate_range(NSString *text, NSUInteger loc, NSUInteger len) {
    NSUInteger total = text.length;
    if (len == 0u || loc >= total) return NSMakeRange(loc, 0u);
    NSUInteger end = loc + len;
    if (loc > 0u) {
        unichar at_loc = [text characterAtIndex:loc];
        unichar prev = [text characterAtIndex:loc - 1u];
        if (at_loc >= 0xDC00u && at_loc <= 0xDFFFu && prev >= 0xD800u && prev <= 0xDBFFu) {
            loc--;
        }
    }
    if (end > loc && end < total) {
        unichar prev_end = [text characterAtIndex:end - 1u];
        unichar at_end = [text characterAtIndex:end];
        if (prev_end >= 0xD800u && prev_end <= 0xDBFFu && at_end >= 0xDC00u && at_end <= 0xDFFFu) {
            end++;
        }
    }
    return NSMakeRange(loc, end - loc);
}

static NSNumber *parse_numeric_value(NSString *text) {
    if (!text || text.length == 0) return nil;
    const char *s = [text UTF8String];
    if (!s || !s[0]) return nil;
    const char *p = s;
    while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r' || *p == '\v' || *p == '\f') p++;
    if (*p == '+' || *p == '-') p++;
    if (p[0] == '0' && (p[1] == 'x' || p[1] == 'X')) return nil;
    char *end = NULL;
    double v = strtod_l(s, &end, NULL);
    if (!end || end == s || *end != '\0' || !isfinite(v)) return nil;
    return @(v);
}

static void apply_claimed_parent(NSView *sub, id owner) {
    if (!sub || !owner || ![NSThread isMainThread]) return;
    if ([sub accessibilityParent] != owner) {
        [sub setAccessibilityParent:owner];
    }
}

static void restore_claimed_parent(NSView *sub, id prevOwner) {
    if (!sub || !prevOwner) return;
    if ([NSThread isMainThread]) {
        if ([sub accessibilityParent] == prevOwner) {
            [sub setAccessibilityParent:NSAccessibilityUnignoredAncestor(sub.superview)];
        }
    } else {
        NSView *v = sub;
        id prev = prevOwner;
        dispatch_async(dispatch_get_main_queue(), ^{
            if ([v accessibilityParent] == prev) {
                [v setAccessibilityParent:NSAccessibilityUnignoredAncestor(v.superview)];
            }
        });
    }
}

static bool view_is_overlay_metal(NSView *v) {
    static Class ov_cls = Nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ ov_cls = NSClassFromString(@"UiOverlayMetalView"); });
    return ov_cls != Nil && [v isKindOfClass:ov_cls];
}

static bool view_is_hostable_for(NSView *host, NSView *sub) {
    if (!host || !sub || sub == host || sub.isHidden || view_is_overlay_metal(sub)) return false;
    if (sub.superview == host) return true;
    NSView *parent = host.superview;
    if (!parent || sub.superview != parent) return false;
    NSArray<NSView *> *subs = parent.subviews;
    NSUInteger host_ix = [subs indexOfObjectIdenticalTo:host];
    NSUInteger sub_ix = [subs indexOfObjectIdenticalTo:sub];
    return host_ix != NSNotFound && sub_ix != NSNotFound && sub_ix > host_ix;
}

static NSString *utf8_slice(const uint8_t *bytes, uint64_t total, uint32_t at, uint32_t len) {
    if (!bytes || len == 0u) return @"";
    uint64_t start = (uint64_t)at;
    uint64_t span = (uint64_t)len;
    if (start > total || span > total - start) return @"";
    NSString *s = [[NSString alloc] initWithBytes:bytes + start
                                           length:(NSUInteger)span
                                         encoding:NSUTF8StringEncoding];
    if (!s) {
        // Invalid UTF-8 bytes fall back to lossy ASCII '?' replacement rather than returning nil.
        NSMutableString *safe = [NSMutableString stringWithCapacity:(NSUInteger)span];
        for (uint64_t i = 0; i < span; i++) {
            uint8_t b = bytes[start + i];
            unichar ch = (b < 128u) ? (unichar)b : (unichar)'?';
            [safe appendFormat:@"%C", ch];
        }
        return safe;
    }
    return s;
}

@interface UiA11yElement : NSAccessibilityElement
@property (nonatomic, weak)   UiA11yStore *store;
@property (nonatomic, assign) uint64_t     nodeId;
@property (nonatomic, assign) uint64_t     parentId;
@property (nonatomic, assign) uint8_t      roleRaw;
@property (nonatomic, assign) uint8_t      flagsRaw;
@property (nonatomic, assign) float        relX;
@property (nonatomic, assign) float        relY;
@property (nonatomic, assign) float        relW;
@property (nonatomic, assign) float        relH;
@property (nonatomic, assign) uint32_t     posInSet;
@property (nonatomic, assign) uint32_t     setSize;
@property (nonatomic, copy)   NSString    *labelText;
@property (nonatomic, copy)   NSString    *valueText;
@property (nonatomic, copy)   NSString    *explicitIdentifier;
@property (nonatomic, assign) NSUInteger   orderIndex;
@property (nonatomic, assign) uint64_t     seenSeq;
@property (nonatomic, assign) uint64_t     addedSeq;
@property (nonatomic, assign) uint8_t      visitState;
@property (nonatomic, strong) NSMutableArray<UiA11yElement *> *childList;
- (void)invalidateElement;
@end

@interface UiA11yStore : NSObject
@property (nonatomic, weak)   NSView *hostView;
@property (nonatomic, assign) uint64_t shellHandle;
@property (nonatomic, assign) UiA11yActionCb actionCb;
@property (nonatomic, assign) void *actionCtx;
@property (nonatomic, assign) float uiScale;
@property (nonatomic, assign) uint64_t focusId;
@property (nonatomic, assign) uint64_t updateSeq;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, UiA11yElement *> *byId;
@property (nonatomic, strong) NSMutableArray<UiA11yElement *> *order;
@property (nonatomic, strong) NSMutableArray<UiA11yElement *> *roots;
@property (nonatomic, strong) NSMutableSet<UiA11yElement *> *textFields;
@property (nonatomic, strong) NSMutableSet<UiA11yElement *> *embeds;
@property (nonatomic, strong) NSMapTable<NSView *, UiA11yElement *> *claimedOwners;
- (uint64_t)resolvedShellHandle;
- (NSRect)viewFrameForElement:(UiA11yElement *)el;
- (NSRect)screenFrameForElement:(UiA11yElement *)el;
- (UiA11yElement *)owningEmbedForView:(NSView *)sub;
- (NSArray<NSView *> *)hostedViewsForEmbed:(UiA11yElement *)embed;
- (bool)claimsHostedView:(NSView *)sub;
- (void)reconcileClaimedViews;
- (void)releaseAllClaimedViews;
- (void)emitAction:(uint32_t)action nodeId:(uint64_t)nodeId;
- (void)rebuildLinks;
@end

@implementation UiA11yElement

- (instancetype)initWithNodeId:(uint64_t)nid store:(UiA11yStore *)store {
    self = [super init];
    if (self) {
        _nodeId = nid;
        _store = store;
        _labelText = @"";
        _valueText = @"";
        _explicitIdentifier = @"";
        _childList = [NSMutableArray array];
    }
    return self;
}

- (BOOL)isAccessibilityElement {
    // Prune unlabeled, non-interactive AXGroup layout wrappers so VoiceOver sees a clean tree
    // while AppKit splices their children upward via NSAccessibilityUnignoredChildren.
    if (self.roleRaw == UI_A11Y_ROLE_GROUP) {
        BOOL hasSemanticFlags = (self.flagsRaw & (UI_A11Y_FLAG_CHECKED |
                                                  UI_A11Y_FLAG_EXPANDED |
                                                  UI_A11Y_FLAG_SELECTED |
                                                  UI_A11Y_FLAG_SELECTABLE)) != 0u;
        BOOL isLandmark = (self.setSize == 0u && ns_landmark_subrole(self.posInSet) != nil);
        if (self.labelText.length == 0 &&
            self.valueText.length == 0 &&
            self.explicitIdentifier.length == 0 &&
            !hasSemanticFlags &&
            !isLandmark &&
            !self.isAccessibilityFocused) {
            return NO;
        }
    }
    return YES;
}

// Explicit View.identify/View.landmark identifier when provided; otherwise `ui.Id.bits` in
// lowercase hex so UI tests can target any control deterministically across runs.
- (NSString *)accessibilityIdentifier {
    if (self.explicitIdentifier.length > 0) return self.explicitIdentifier;
    if (self.nodeId == 0uLL) return nil;
    return [NSString stringWithFormat:@"%016llx", (unsigned long long)self.nodeId];
}

- (NSAccessibilityRole)accessibilityRole {
    return ns_role_for(self.roleRaw);
}

- (NSAccessibilitySubrole)accessibilitySubrole {
    if (self.roleRaw == UI_A11Y_ROLE_LIST_ITEM) return NSAccessibilityTableRowSubrole;
    if (self.roleRaw == UI_A11Y_ROLE_SWITCH) return NSAccessibilitySwitchSubrole;
    if (self.roleRaw == UI_A11Y_ROLE_DIALOG) return NSAccessibilityDialogSubrole;
    if (self.roleRaw == UI_A11Y_ROLE_GROUP && self.setSize == 0u) {
        return ns_landmark_subrole(self.posInSet);
    }
    return nil;
}

- (NSString *)accessibilityRoleDescription {
    if (self.roleRaw == UI_A11Y_ROLE_DIALOG) return @"dialog";
    return NSAccessibilityRoleDescription(self.accessibilityRole, self.accessibilitySubrole);
}

// Avoid duplicate VoiceOver speech: title-bearing controls speak via accessibilityTitle,
// static text speaks via accessibilityValue when valueText is empty, and matching
// labelText/valueText pairs are exposed only once.
- (NSString *)accessibilityLabel {
    if (self.labelText.length == 0) return nil;
    if (role_uses_title(self.roleRaw)) return nil;
    if (self.roleRaw == UI_A11Y_ROLE_LABEL && self.valueText.length == 0) {
        return nil;
    }
    if (self.roleRaw != UI_A11Y_ROLE_TEXT_FIELD &&
        self.valueText.length > 0 && [self.labelText isEqualToString:self.valueText]) {
        return nil;
    }
    return self.labelText;
}

- (NSString *)accessibilityTitle {
    if (role_uses_title(self.roleRaw) && self.labelText.length > 0) {
        return self.labelText;
    }
    return nil;
}

- (BOOL)isEditableTextField {
    if (self.roleRaw != UI_A11Y_ROLE_TEXT_FIELD ||
        (self.flagsRaw & (UI_A11Y_FLAG_READ_ONLY | UI_A11Y_FLAG_DISABLED)) != 0u ||
        !self.store || self.nodeId == 0uLL) {
        return NO;
    }
    uint64_t handle = [self.store resolvedShellHandle];
    if (handle == 0uLL) return NO;
    return ui_mac_shell_a11y_can_edit_node(handle, self.nodeId) ? YES : NO;
}

- (NSString *)liveTextContextString {
    if (self.roleRaw != UI_A11Y_ROLE_TEXT_FIELD) return nil;
    UiA11yStore *st = self.store;
    if (!st || self.nodeId == 0uLL) return nil;
    uint64_t handle = [st resolvedShellHandle];
    if (handle == 0uLL) return nil;
    void *cf = ui_mac_shell_a11y_copy_text(handle, self.nodeId);
    return cf ? (NSString *)CFBridgingRelease(cf) : nil;
}

- (NSString *)a11yTextContent {
    if (!role_supports_text_ranges(self.roleRaw) || !self.store) return nil;
    if (self.roleRaw == UI_A11Y_ROLE_TEXT_FIELD) {
        NSString *live = [self liveTextContextString];
        if (live) return live;
        return self.valueText ?: @"";
    }
    if (self.roleRaw == UI_A11Y_ROLE_LABEL) {
        return self.valueText.length > 0 ? self.valueText : (self.labelText ?: @"");
    }
    return self.labelText ?: @"";
}

- (id)accessibilityValue {
    // Live focused text field reflects TextContext (including optimistic edits / active preedit).
    if (self.roleRaw == UI_A11Y_ROLE_TEXT_FIELD) {
        NSString *live = [self liveTextContextString];
        if (live) return live;
        return self.valueText.length > 0 ? self.valueText : nil;
    }
    // Headings expose their 1-based outline level as an NSNumber for VoiceOver's Headings rotor.
    if (self.roleRaw == UI_A11Y_ROLE_HEADING) {
        return (self.setSize == 0u && self.posInSet > 0u) ? @(self.posInSet) : nil;
    }
    // Switches and checkboxes expose an explicit NSNumber: 0 = off, 1 = on, 2 = mixed.
    if (self.roleRaw == UI_A11Y_ROLE_SWITCH || self.roleRaw == UI_A11Y_ROLE_CHECKBOX) {
        if ((self.flagsRaw & UI_A11Y_FLAG_CHECKED) != 0u) return @1;
        if ([self.valueText isEqualToString:@"mixed"]) return @2;
        return @0;
    }
    // Radio buttons expose @1 when selected or checked, @0 otherwise.
    if (self.roleRaw == UI_A11Y_ROLE_RADIO) {
        return ((self.flagsRaw & (UI_A11Y_FLAG_SELECTED | UI_A11Y_FLAG_CHECKED)) != 0u) ? @1 : @0;
    }
    if (self.valueText.length > 0) {
        if (role_uses_title(self.roleRaw) && [self.valueText isEqualToString:self.labelText]) {
            return (self.flagsRaw & UI_A11Y_FLAG_CHECKED) != 0u ? @1 : nil;
        }
        if (self.roleRaw == UI_A11Y_ROLE_PROGRESS || self.roleRaw == UI_A11Y_ROLE_SLIDER) {
            NSNumber *num = parse_numeric_value(self.valueText);
            if (num) return num;
        }
        return self.valueText;
    }
    if (self.roleRaw == UI_A11Y_ROLE_LABEL) {
        return self.labelText.length > 0 ? self.labelText : nil;
    }
    if ((self.flagsRaw & UI_A11Y_FLAG_CHECKED) != 0u) return @1;
    return nil;
}

// The OS may retain a removed object across a later reuse of the same id.
- (void)invalidateElement {
    self.store = nil;
    self.flagsRaw = UI_A11Y_FLAG_DISABLED;
    self.explicitIdentifier = @"";
    [self.childList removeAllObjects];
}

- (BOOL)isAccessibilityEnabled {
    return (self.flagsRaw & UI_A11Y_FLAG_DISABLED) == 0u;
}

- (BOOL)isAccessibilitySelected {
    return (self.flagsRaw & UI_A11Y_FLAG_SELECTED) != 0u;
}

- (BOOL)isAccessibilityExpanded {
    return (self.flagsRaw & UI_A11Y_FLAG_EXPANDED) != 0u;
}

- (BOOL)isAccessibilityFocused {
    UiA11yStore *st = self.store;
    return st != nil && st.focusId == self.nodeId && self.nodeId != 0uLL;
}

- (NSInteger)accessibilityNumberOfCharacters {
    NSString *text = [self a11yTextContent];
    return text ? (NSInteger)text.length : 0;
}

- (NSRange)accessibilityVisibleCharacterRange {
    NSString *text = [self a11yTextContent];
    if (!text) return NSMakeRange(NSNotFound, 0u);
    return NSMakeRange(0u, text.length);
}

- (NSString *)accessibilityStringForRange:(NSRange)range {
    NSString *text = [self a11yTextContent];
    if (!text) return nil;
    NSUInteger total = text.length;
    if (range.location == NSNotFound || range.location > total) return nil;
    NSUInteger avail = total - range.location;
    NSUInteger len = range.length < avail ? range.length : avail;
    if (len == 0u) return @"";
    NSRange snapped = snap_surrogate_range(text, range.location, len);
    return [text substringWithRange:snapped];
}

- (NSRect)accessibilityFrameForRange:(NSRange)range {
    if (!role_supports_text_ranges(self.roleRaw) || !self.store) return NSZeroRect;
    if (range.location == NSNotFound) return NSZeroRect;
    UiA11yStore *st = self.store;
    NSRect vf = [st viewFrameForElement:self];
    if (!isfinite(vf.origin.x) || !isfinite(vf.origin.y) ||
        !isfinite(vf.size.width) || !isfinite(vf.size.height) ||
        !(vf.size.width > 0.0 && vf.size.height > 0.0)) {
        return NSZeroRect;
    }
    if (self.roleRaw == UI_A11Y_ROLE_TEXT_FIELD && self.nodeId != 0uLL) {
        uint64_t handle = [st resolvedShellHandle];
        if (handle != 0uLL) {
            double out[4] = { 0.0, 0.0, 0.0, 0.0 };
            if (ui_mac_shell_a11y_frame_for_range(
                handle, self.nodeId, (size_t)range.location, (size_t)range.length,
                (double)vf.origin.x, (double)vf.origin.y, (double)vf.size.width, (double)vf.size.height,
                out
            )) {
                return NSMakeRect((CGFloat)out[0], (CGFloat)out[1], (CGFloat)out[2], (CGFloat)out[3]);
            }
        }
    }
    NSString *text = [self a11yTextContent];
    NSUInteger total = text ? text.length : 0u;
    if (range.location > total) return NSZeroRect;
    NSRect frame = [st screenFrameForElement:self];
    if (!isfinite(frame.origin.x) || !isfinite(frame.origin.y) ||
        !isfinite(frame.size.width) || !isfinite(frame.size.height) ||
        !(frame.size.width > 0.0 && frame.size.height > 0.0)) {
        return NSZeroRect;
    }
    return frame;
}

- (NSRange)accessibilitySelectedTextRange {
    if (!role_supports_text_ranges(self.roleRaw) || !self.store) return NSMakeRange(NSNotFound, 0u);
    if (self.roleRaw == UI_A11Y_ROLE_TEXT_FIELD && self.nodeId != 0uLL) {
        BOOL focused = self.isAccessibilityFocused;
        uint64_t handle = [self.store resolvedShellHandle];
        if (handle != 0uLL) {
            size_t loc = 0u, len = 0u;
            bool from_ime = false;
            if (ui_mac_shell_a11y_get_selection(handle, self.nodeId, focused ? true : false, &loc, &len, NULL, &from_ime)) {
                if (from_ime) {
                    NSUInteger total = self.valueText.length;
                    if (loc > total) return NSMakeRange(NSNotFound, 0u);
                    return NSMakeRange((NSUInteger)loc, MIN((NSUInteger)len, total - (NSUInteger)loc));
                }
                return NSMakeRange((NSUInteger)loc, (NSUInteger)len);
            }
        }
        if (focused) return NSMakeRange(NSNotFound, 0u);
    }
    return NSMakeRange(0u, 0u);
}

- (NSString *)accessibilitySelectedText {
    if (!role_supports_text_ranges(self.roleRaw) || !self.store) return nil;
    if (self.roleRaw == UI_A11Y_ROLE_TEXT_FIELD && self.nodeId != 0uLL) {
        BOOL focused = self.isAccessibilityFocused;
        uint64_t handle = [self.store resolvedShellHandle];
        if (handle != 0uLL) {
            size_t loc = 0u, len = 0u;
            void *cf = NULL;
            bool from_ime = false;
            if (ui_mac_shell_a11y_get_selection(handle, self.nodeId, focused ? true : false, &loc, &len, &cf, &from_ime)) {
                if (cf) return (NSString *)CFBridgingRelease(cf);
                if (from_ime) {
                    NSUInteger total = self.valueText.length;
                    if (loc > total) return nil;
                    NSUInteger clamped = MIN((NSUInteger)len, total - (NSUInteger)loc);
                    return clamped == 0u ? @"" : [self.valueText substringWithRange:snap_surrogate_range(self.valueText, (NSUInteger)loc, clamped)];
                }
                return @"";
            }
        }
        if (focused) return nil;
    }
    return @"";
}

- (NSRange)accessibilityRangeForLine:(NSInteger)line {
    NSString *text = [self a11yTextContent];
    if (!text || line < 0) return NSMakeRange(NSNotFound, 0u);
    NSUInteger total = text.length;
    NSInteger cur = 0;
    NSUInteger start = 0u;
    for (NSUInteger i = 0u; i < total; i++) {
        if ([text characterAtIndex:i] == (unichar)'\n') {
            if (cur == line) return NSMakeRange(start, (i + 1u) - start);
            cur++;
            start = i + 1u;
        }
    }
    if (cur == line) return NSMakeRange(start, total - start);
    return NSMakeRange(NSNotFound, 0u);
}

- (NSInteger)accessibilityLineForIndex:(NSInteger)index {
    NSString *text = [self a11yTextContent];
    if (!text || index < 0) return NSNotFound;
    NSUInteger total = text.length;
    NSUInteger idx = (NSUInteger)index;
    if (idx > total) return NSNotFound;
    NSInteger line = 0;
    for (NSUInteger i = 0u; i < idx; i++) {
        if ([text characterAtIndex:i] == (unichar)'\n') line++;
    }
    return line;
}

- (void)setAccessibilitySelectedTextRange:(NSRange)range {
    if (![self isEditableTextField]) return;
    if (range.location == NSNotFound) return;
    uint64_t handle = [self.store resolvedShellHandle];
    if (handle == 0uLL) return;
    (void)ui_mac_shell_a11y_set_selected_range(
        handle, self.nodeId, (size_t)range.location, (size_t)range.length
    );
}

- (void)setAccessibilitySelectedText:(NSString *)string {
    if (![self isEditableTextField]) return;
    if (![string isKindOfClass:[NSString class]]) return;
    uint64_t handle = [self.store resolvedShellHandle];
    if (handle == 0uLL) return;
    (void)ui_mac_shell_a11y_replace_text(handle, self.nodeId, (__bridge void *)string, false);
}

- (void)setAccessibilityValue:(id)value {
    if (![self isEditableTextField]) return;
    if (![value isKindOfClass:[NSString class]]) return;
    uint64_t handle = [self.store resolvedShellHandle];
    if (handle == 0uLL) return;
    (void)ui_mac_shell_a11y_replace_text(handle, self.nodeId, (__bridge void *)value, true);
}

- (void)setAccessibilityFocused:(BOOL)focused {
    if (!focused) return;
    UiA11yStore *st = self.store;
    if (st) {
        // Emit UI_A11Y_ACT_VOICE ahead of UI_A11Y_ACT_FOCUS so virtualized list rows remain
        // pinned in Blood's Access tree when VoiceOver targets them.
        [st emitAction:UI_A11Y_ACT_VOICE nodeId:self.nodeId];
        [st emitAction:UI_A11Y_ACT_FOCUS nodeId:self.nodeId];
    }
}

- (NSInteger)accessibilityIndex {
    if (self.posInSet > 0u) return (NSInteger)(self.posInSet - 1u);
    UiA11yStore *st = self.store;
    if (st && self.parentId != 0uLL) {
        UiA11yElement *p = st.byId[@(self.parentId)];
        if (p) {
            NSInteger rowIdx = 0;
            for (UiA11yElement *sib in p.childList) {
                if (sib == self) return rowIdx;
                if (sib.roleRaw == UI_A11Y_ROLE_LIST_ITEM) rowIdx++;
            }
        }
    }
    return 0;
}

- (NSInteger)accessibilityRowCount {
    if ((self.roleRaw == UI_A11Y_ROLE_LIST || self.roleRaw == UI_A11Y_ROLE_GRID) &&
        self.childList.count > 0) {
        NSInteger rowCount = 0;
        for (UiA11yElement *child in self.childList) {
            if (child.roleRaw != UI_A11Y_ROLE_LIST_ITEM) continue;
            if (child.setSize > 0u) return (NSInteger)child.setSize;
            rowCount++;
        }
        return rowCount;
    }
    return 0;
}

- (NSArray *)accessibilityRows {
    if (self.roleRaw != UI_A11Y_ROLE_LIST && self.roleRaw != UI_A11Y_ROLE_GRID) return nil;
    NSMutableArray<UiA11yElement *> *rows = [NSMutableArray arrayWithCapacity:self.childList.count];
    for (UiA11yElement *child in self.childList) {
        if (child.roleRaw == UI_A11Y_ROLE_LIST_ITEM) [rows addObject:child];
    }
    return rows;
}

- (NSArray *)accessibilityVisibleRows {
    return [self accessibilityRows];
}

- (NSArray *)accessibilitySelectedRows {
    if (self.roleRaw != UI_A11Y_ROLE_LIST && self.roleRaw != UI_A11Y_ROLE_GRID) return nil;
    NSMutableArray<UiA11yElement *> *selected = [NSMutableArray array];
    for (UiA11yElement *child in self.childList) {
        if (child.roleRaw == UI_A11Y_ROLE_LIST_ITEM && [child isAccessibilitySelected]) {
            [selected addObject:child];
        }
    }
    return selected;
}

- (id)accessibilityParent {
    UiA11yStore *st = self.store;
    if (!st) return nil;
    if (self.parentId != 0uLL) {
        UiA11yElement *p = st.byId[@(self.parentId)];
        if (p && p != self) return p;
    }
    return st.hostView;
}

- (NSArray *)accessibilityChildren {
    if (self.roleRaw == UI_A11Y_ROLE_EMBED) {
        UiA11yStore *st = self.store;
        NSArray<NSView *> *hosted = st ? [st hostedViewsForEmbed:self] : nil;
        if (hosted.count > 0) {
            if (self.childList.count == 0) return hosted;
            NSMutableArray *combined = [NSMutableArray arrayWithCapacity:self.childList.count + hosted.count];
            [combined addObjectsFromArray:self.childList];
            [combined addObjectsFromArray:hosted];
            return combined;
        }
    }
    return [self.childList copy];
}

- (NSRect)accessibilityFrame {
    UiA11yStore *st = self.store;
    return st ? [st screenFrameForElement:self] : NSZeroRect;
}

- (BOOL)accessibilityPerformPress {
    if ((self.flagsRaw & UI_A11Y_FLAG_DISABLED) != 0u) return NO;
    UiA11yStore *st = self.store;
    if (!st) return NO;
    [st emitAction:UI_A11Y_ACT_PRESS nodeId:self.nodeId];
    return YES;
}

- (BOOL)accessibilityPerformCancel {
    if (self.roleRaw != UI_A11Y_ROLE_DIALOG) return NO;
    if ((self.flagsRaw & UI_A11Y_FLAG_DISABLED) != 0u) return NO;
    UiA11yStore *st = self.store;
    if (!st) return NO;
    [st emitAction:UI_A11Y_ACT_CANCEL nodeId:self.nodeId];
    return YES;
}

- (BOOL)isAccessibilitySelectorAllowed:(SEL)selector {
    if (selector == @selector(accessibilityPerformCancel)) {
        return self.roleRaw == UI_A11Y_ROLE_DIALOG &&
               (self.flagsRaw & UI_A11Y_FLAG_DISABLED) == 0u &&
               self.store != nil;
    }
    if (selector == @selector(accessibilityNumberOfCharacters) ||
        selector == @selector(accessibilityVisibleCharacterRange) ||
        selector == @selector(accessibilityStringForRange:) ||
        selector == @selector(accessibilityFrameForRange:) ||
        selector == @selector(accessibilitySelectedTextRange) ||
        selector == @selector(accessibilitySelectedText) ||
        selector == @selector(accessibilityRangeForLine:) ||
        selector == @selector(accessibilityLineForIndex:)) {
        return role_supports_text_ranges(self.roleRaw) && self.store != nil;
    }
    if (selector == @selector(setAccessibilityValue:) ||
        selector == @selector(setAccessibilitySelectedTextRange:) ||
        selector == @selector(setAccessibilitySelectedText:)) {
        return [self isEditableTextField];
    }
    if (selector == @selector(accessibilityRows) ||
        selector == @selector(accessibilityVisibleRows) ||
        selector == @selector(accessibilitySelectedRows) ||
        selector == @selector(accessibilityRowCount)) {
        return self.roleRaw == UI_A11Y_ROLE_LIST || self.roleRaw == UI_A11Y_ROLE_GRID;
    }
    if (selector == @selector(accessibilityIndex)) {
        return self.roleRaw == UI_A11Y_ROLE_LIST_ITEM;
    }
    return [super isAccessibilitySelectorAllowed:selector];
}

- (id)accessibilityHitTest:(NSPoint)point {
    if (self.roleRaw == UI_A11Y_ROLE_EMBED) {
        UiA11yStore *st = self.store;
        NSArray<NSView *> *hosted = st ? [st hostedViewsForEmbed:self] : nil;
        NSView *host = st.hostView;
        for (NSInteger i = (NSInteger)hosted.count - 1; i >= 0; i--) {
            NSView *sub = hosted[(NSUInteger)i];
            if (host.window) {
                NSRect subScreen = [host.window convertRectToScreen:[sub convertRect:sub.bounds toView:nil]];
                if (!NSPointInRect(point, subScreen)) continue;
                id hit = [sub accessibilityHitTest:point];
                if (hit) return hit;
            } else if (host) {
                NSRect sr = [host convertRect:sub.bounds fromView:sub];
                if (NSPointInRect(point, sr)) return NSAccessibilityUnignoredDescendant(sub) ?: sub;
            }
        }
    }
    NSArray<UiA11yElement *> *kids = self.childList;
    for (NSInteger i = (NSInteger)kids.count - 1; i >= 0; i--) {
        UiA11yElement *child = kids[(NSUInteger)i];
        id hit = [child accessibilityHitTest:point];
        if (hit) return hit;
    }
    if (![self isAccessibilityElement]) return nil;
    return NSPointInRect(point, [self accessibilityFrame]) ? self : nil;
}

@end

static uint64_t next_update_seq(UiA11yStore *st) {
    st.updateSeq += 1uLL;
    if (st.updateSeq == 0uLL) {
        for (UiA11yElement *el in st.byId.allValues) {
            el.seenSeq = 0uLL;
            el.addedSeq = 0uLL;
        }
        st.updateSeq = 1uLL;
    }
    return st.updateSeq;
}

@implementation UiA11yStore

- (instancetype)initWithView:(NSView *)view cb:(UiA11yActionCb)cb ctx:(void *)ctx {
    self = [super init];
    if (self) {
        _hostView = view;
        _actionCb = cb;
        _actionCtx = ctx;
        _uiScale = 1.0f;
        _focusId = 0uLL;
        _updateSeq = 0uLL;
        _byId = [NSMutableDictionary dictionary];
        _order = [NSMutableArray array];
        _roots = [NSMutableArray array];
        _textFields = [NSMutableSet set];
        _embeds = [NSMutableSet set];
        _claimedOwners = [NSMapTable weakToStrongObjectsMapTable];
    }
    return self;
}

// Single deterministic Embed owner selection shared by hostedViewsForEmbed: and claimsHostedView:.
// Matches when the hosted view intersects the embed rect and either its midpoint lies within
// NSInsetRect(er, -2, -2) or overlap exceeds 50% of its visible area (so scroll-clipped embeds
// stay claimed), breaking ties by smallest embed area then highest orderIndex (topmost).
- (UiA11yElement *)owningEmbedForView:(NSView *)sub {
    NSView *host = self.hostView;
    if (self.embeds.count == 0 || !view_is_hostable_for(host, sub)) return nil;
    NSRect sr = [host convertRect:sub.bounds fromView:sub];
    if (!(sr.size.width > 0.0 && sr.size.height > 0.0)) return nil;
    double subArea = (double)sr.size.width * (double)sr.size.height;
    NSPoint mid = NSMakePoint(NSMidX(sr), NSMidY(sr));
    NSRect hostBounds = host.bounds;
    NSRect visSub = NSIsEmptyRect(hostBounds) ? sr : NSIntersectionRect(sr, hostBounds);
    double visArea = (!NSIsEmptyRect(visSub) && visSub.size.width > 0.0 && visSub.size.height > 0.0)
        ? ((double)visSub.size.width * (double)visSub.size.height)
        : subArea;
    UiA11yElement *best = nil;
    double bestArea = 0.0;
    NSUInteger bestOrder = 0;
    for (UiA11yElement *embed in self.embeds) {
        NSRect er = [self viewFrameForElement:embed];
        if (!(er.size.width > 0.0 && er.size.height > 0.0)) continue;
        NSRect tol = NSInsetRect(er, -2.0, -2.0);
        NSRect inter = NSIntersectionRect(tol, sr);
        if (NSIsEmptyRect(inter) || !(inter.size.width > 0.0 && inter.size.height > 0.0)) continue;
        double interArea = (double)inter.size.width * (double)inter.size.height;
        bool midInside = NSPointInRect(mid, tol) && (interArea >= 0.25 * subArea);
        bool majorityOverlap = (interArea > 0.5 * visArea) || (interArea > 0.5 * subArea);
        if (!midInside && !majorityOverlap) continue;
        double erArea = (double)er.size.width * (double)er.size.height;
        if (!best || erArea < bestArea || (erArea == bestArea && embed.orderIndex > bestOrder)) {
            best = embed;
            bestArea = erArea;
            bestOrder = embed.orderIndex;
        }
    }
    return best;
}

- (void)syncOwnerForView:(NSView *)sub owner:(UiA11yElement *)owner {
    UiA11yElement *prev = [self.claimedOwners objectForKey:sub];
    if (owner) {
        if (prev != owner) {
            [self.claimedOwners setObject:owner forKey:sub];
        }
        apply_claimed_parent(sub, owner);
    } else if (prev) {
        [self.claimedOwners removeObjectForKey:sub];
        restore_claimed_parent(sub, prev);
    }
}

- (void)reconcileClaimedViews {
    NSArray<NSView *> *prevViews = [self.claimedOwners.keyEnumerator allObjects];
    if (![NSThread isMainThread]) {
        for (NSView *v in prevViews) {
            UiA11yElement *prev = [self.claimedOwners objectForKey:v];
            if (prev && ![self.embeds containsObject:prev]) {
                [self.claimedOwners removeObjectForKey:v];
                restore_claimed_parent(v, prev);
            }
        }
        return;
    }
    NSView *host = self.hostView;
    NSMutableSet<NSView *> *seen = nil;
    if (host && self.embeds.count > 0) {
        seen = [NSMutableSet set];
        for (NSView *sub in host.subviews) {
            UiA11yElement *owner = [self owningEmbedForView:sub];
            if (owner) {
                [seen addObject:sub];
                [self syncOwnerForView:sub owner:owner];
            }
        }
        NSView *parent = host.superview;
        if (parent) {
            NSArray<NSView *> *subs = parent.subviews;
            NSUInteger host_ix = [subs indexOfObjectIdenticalTo:host];
            if (host_ix != NSNotFound) {
                for (NSUInteger i = host_ix + 1; i < subs.count; i++) {
                    NSView *sub = subs[i];
                    UiA11yElement *owner = [self owningEmbedForView:sub];
                    if (owner) {
                        [seen addObject:sub];
                        [self syncOwnerForView:sub owner:owner];
                    }
                }
            }
        }
    }
    for (NSView *v in prevViews) {
        if (!seen || ![seen containsObject:v]) {
            [self syncOwnerForView:v owner:nil];
        }
    }
}

- (void)releaseAllClaimedViews {
    NSArray<NSView *> *prevViews = [self.claimedOwners.keyEnumerator allObjects];
    for (NSView *v in prevViews) {
        UiA11yElement *prev = [self.claimedOwners objectForKey:v];
        [self.claimedOwners removeObjectForKey:v];
        if (prev) restore_claimed_parent(v, prev);
    }
}

- (NSArray<NSView *> *)hostedViewsForEmbed:(UiA11yElement *)embed {
    NSView *host = self.hostView;
    if (!host || !embed || ![self.embeds containsObject:embed]) return nil;
    NSMutableArray<NSView *> *found = nil;
    for (NSView *sub in host.subviews) {
        if ([self owningEmbedForView:sub] == embed) {
            [self syncOwnerForView:sub owner:embed];
            if (!found) found = [NSMutableArray array];
            [found addObject:sub];
        }
    }
    NSView *parent = host.superview;
    if (parent) {
        NSArray<NSView *> *subs = parent.subviews;
        NSUInteger host_ix = [subs indexOfObjectIdenticalTo:host];
        if (host_ix != NSNotFound) {
            for (NSUInteger i = host_ix + 1; i < subs.count; i++) {
                NSView *sub = subs[i];
                if ([self owningEmbedForView:sub] == embed) {
                    [self syncOwnerForView:sub owner:embed];
                    if (!found) found = [NSMutableArray array];
                    [found addObject:sub];
                }
            }
        }
    }
    return found;
}

- (bool)claimsHostedView:(NSView *)sub {
    UiA11yElement *owner = [self owningEmbedForView:sub];
    [self syncOwnerForView:sub owner:owner];
    return owner != nil;
}

- (uint64_t)resolvedShellHandle {
    if (self.shellHandle != 0uLL) return self.shellHandle;
    NSView *v = self.hostView;
    return v ? ui_mac_shell_handle_for_view((__bridge void *)v) : 0uLL;
}

- (NSRect)viewFrameForElement:(UiA11yElement *)el {
    double ax = isfinite(el.relX) ? (double)el.relX : 0.0;
    double ay = isfinite(el.relY) ? (double)el.relY : 0.0;
    uint64_t pid = el.parentId;
    uint32_t depth = 0u;
    while (pid != 0uLL && depth < A11Y_MAX_PARENT_DEPTH) {
        UiA11yElement *p = self.byId[@(pid)];
        if (!p || p == el) break;
        if (isfinite(p.relX)) ax += (double)p.relX;
        if (isfinite(p.relY)) ay += (double)p.relY;
        pid = p.parentId;
        depth++;
    }
    double rw = (isfinite(el.relW) && el.relW > 0.0f) ? (double)el.relW : 0.0;
    double rh = (isfinite(el.relH) && el.relH > 0.0f) ? (double)el.relH : 0.0;
    double sc = (isfinite(self.uiScale) && self.uiScale > 0.0f) ? (double)self.uiScale : 1.0;
    return NSMakeRect(ax * sc, ay * sc, rw * sc, rh * sc);
}

- (NSRect)screenFrameForElement:(UiA11yElement *)el {
    NSRect vr = [self viewFrameForElement:el];
    NSView *view = self.hostView;
    if (!view || !view.window) return vr;
    NSRect wr = [view convertRect:vr toView:nil];
    return [view.window convertRectToScreen:wr];
}

- (void)emitAction:(uint32_t)action nodeId:(uint64_t)nodeId {
    if (self.actionCb && nodeId != 0uLL) {
        self.actionCb(self.actionCtx, action, nodeId);
    }
}

// Blood normally sends a forest in declaration order. A parent on the active path
// must precede its child, which proves acyclicity without a second walk. The order
// array retains every element while we replace child lists. A partial update may
// legitimately put a parent later (or omit it); rebuild from scratch in that case.
- (BOOL)linkPreorder {
    UiA11yElement *path[A11Y_MAX_PARENT_DEPTH];
    NSUInteger depth = 0;
    [self.roots removeAllObjects];
    for (UiA11yElement *el in self.order) {
        uint64_t parent = el.parentId;
        if (!parent) {
            depth = 0;
        } else {
            while (depth && path[depth - 1].nodeId != parent) depth--;
            if (!depth) return NO;
        }
        if (depth == A11Y_MAX_PARENT_DEPTH) return NO;
        [el.childList removeAllObjects];
        if (depth) [path[depth - 1].childList addObject:el];
        else [self.roots addObject:el];
        path[depth++] = el;
    }
    return YES;
}

- (void)rebuildLinks {
    if ([self linkPreorder]) return;
    [self.roots removeAllObjects];
    for (UiA11yElement *el in self.order) {
        [el.childList removeAllObjects];
        el.visitState = 0u;
    }
    // O(N) 3-color parent-chain cycle detection (0 = unvisited, 1 = active path, 2 = acyclic).
    // Clears parentId on the broken edge so accessibilityParent and screenFrameForElement: never loop,
    // while leaving unresolved (not-yet-inserted) parentIds intact for future incremental updates.
    NSMutableArray<UiA11yElement *> *path = [NSMutableArray array];
    for (UiA11yElement *start in self.order) {
        UiA11yElement *cur = start;
        if (cur.visitState == 2u) continue;
        [path removeAllObjects];
        while (cur && cur.visitState == 0u) {
            cur.visitState = 1u;
            [path addObject:cur];
            cur = (cur.parentId != 0uLL) ? self.byId[@(cur.parentId)] : nil;
        }
        if (cur && cur.visitState == 1u) {
            cur.parentId = 0uLL;
        }
        for (UiA11yElement *visited in path) {
            visited.visitState = 2u;
        }
    }
    // Link children in strict declaration order (never hash-sorted by nodeId).
    for (UiA11yElement *el in self.order) {
        UiA11yElement *p = (el.parentId != 0uLL) ? self.byId[@(el.parentId)] : nil;
        if (p && p != el) {
            [p.childList addObject:el];
        } else {
            [self.roots addObject:el];
        }
    }
}

@end

struct UiMacA11y {
    // Retained UiA11yStore via CFBridgingRetain so no ARC strong pointers sit inside calloc memory.
    void         *store_ref;
    atomic_bool   cursor_override;
    bool          cursor_scale_dirty;
    UiCursorRect *cursor_rects;
    size_t        cursor_rect_count;
    size_t        cursor_rect_cap;
#ifdef UI_METAL_TEST
    uint64_t      layout_notifications;
    uint64_t      selected_rows_notifications;
    uint64_t      selected_text_notifications;
#endif
};

static inline UiA11yStore *store_of(UiMacA11y *a) {
    return (a && a->store_ref) ? (__bridge UiA11yStore *)a->store_ref : nil;
}

static inline int32_t clamp_round_pt(double v) {
    if (!isfinite(v)) return 0;
    if (v <= -1.0e9) return -1000000000;
    if (v >= 1.0e9) return 1000000000;
    return (int32_t)llround(v);
}

static bool quantize_cursor_rect(NSRect rect, NSRect visible, UiCursorRect *out) {
    NSRect inter = NSIntersectionRect(rect, visible);
    if (NSIsEmptyRect(inter)) return false;
    double r_left = (double)inter.origin.x;
    double r_top = (double)inter.origin.y;
    double r_right = r_left + (double)inter.size.width;
    double r_bottom = r_top + (double)inter.size.height;
    if (!isfinite(r_left) || !isfinite(r_top) || !isfinite(r_right) || !isfinite(r_bottom)) return false;
    int32_t q_left = clamp_round_pt(r_left);
    int32_t q_top = clamp_round_pt(r_top);
    int32_t q_right = clamp_round_pt(r_right);
    int32_t q_bottom = clamp_round_pt(r_bottom);
    if (q_right <= q_left || q_bottom <= q_top) return false;
    out->x = q_left;
    out->y = q_top;
    out->w = q_right - q_left;
    out->h = q_bottom - q_top;
    return true;
}

static int cmp_cursor_rect(const void *pa, const void *pb) {
    const UiCursorRect *ra = (const UiCursorRect *)pa;
    const UiCursorRect *rb = (const UiCursorRect *)pb;
    if (ra->y != rb->y) return ra->y < rb->y ? -1 : 1;
    if (ra->x != rb->x) return ra->x < rb->x ? -1 : 1;
    if (ra->h != rb->h) return ra->h < rb->h ? -1 : 1;
    if (ra->w != rb->w) return ra->w < rb->w ? -1 : 1;
    return 0;
}

// Recomputes the canonical quantized set of visible enabled text-field cursor rects in view
// coordinates. Returns true when the set changed relative to the last stored snapshot.
static bool store_cursor_rects(UiMacA11y *a, UiA11yStore *st, NSView *view, bool apply_to_view) {
    NSUInteger max_n = st.textFields.count;
    UiCursorRect stack_buf[16];
    UiCursorRect *heap_buf = NULL;
    UiCursorRect *buf = stack_buf;
    if (max_n > 16u) {
        if ((size_t)max_n > SIZE_MAX / sizeof(UiCursorRect)) return false;
        heap_buf = malloc((size_t)max_n * sizeof(UiCursorRect));
        if (!heap_buf) return false;
        buf = heap_buf;
    }
    size_t count = 0u;
    NSRect visible = view.visibleRect;
    if (max_n > 0u && !NSIsEmptyRect(visible)) {
        for (UiA11yElement *el in st.textFields) {
            if (el.roleRaw != UI_A11Y_ROLE_TEXT_FIELD || !el.isAccessibilityEnabled) continue;
            UiCursorRect q;
            if (quantize_cursor_rect([st viewFrameForElement:el], visible, &q)) {
                buf[count++] = q;
            }
        }
    }
    if (count > 1u) {
        qsort(buf, count, sizeof(UiCursorRect), cmp_cursor_rect);
        size_t uniq = 1u;
        for (size_t i = 1u; i < count; i++) {
            if (memcmp(&buf[uniq - 1u], &buf[i], sizeof(UiCursorRect)) != 0) {
                buf[uniq++] = buf[i];
            }
        }
        count = uniq;
    }
    bool changed = (count != a->cursor_rect_count) ||
        (count > 0u && memcmp(buf, a->cursor_rects, count * sizeof(UiCursorRect)) != 0);
    if (changed) {
        if (count > a->cursor_rect_cap) {
            UiCursorRect *grown = realloc(a->cursor_rects, count * sizeof(UiCursorRect));
            if (grown) {
                a->cursor_rects = grown;
                a->cursor_rect_cap = count;
            } else {
                a->cursor_rect_count = 0u;
            }
        }
        if (count <= a->cursor_rect_cap) {
            if (count > 0u) memcpy(a->cursor_rects, buf, count * sizeof(UiCursorRect));
            a->cursor_rect_count = count;
        }
    }
    a->cursor_scale_dirty = false;
    if (apply_to_view) {
        for (size_t i = 0u; i < count; i++) {
            NSRect r = NSMakeRect((CGFloat)buf[i].x, (CGFloat)buf[i].y, (CGFloat)buf[i].w, (CGFloat)buf[i].h);
            [view addCursorRect:r cursor:NSCursor.IBeamCursor];
        }
    }
    free(heap_buf);
    return changed;
}

UiMacA11y *ui_mac_a11y_create(void *ns_view_or_null, UiA11yActionCb cb, void *ctx) {
    UiMacA11y *a = calloc(1, sizeof(UiMacA11y));
    if (!a) return NULL;
    @autoreleasepool {
        NSView *view = ns_view_or_null ? (__bridge NSView *)ns_view_or_null : nil;
        UiA11yStore *st = [[UiA11yStore alloc] initWithView:view cb:cb ctx:ctx];
        a->store_ref = (void *)CFBridgingRetain(st);
    }
    return a;
}

void ui_mac_a11y_set_shell_handle(UiMacA11y *a, uint64_t host) {
    UiA11yStore *st = store_of(a);
    if (st) st.shellHandle = host;
}

void ui_mac_a11y_set_ui_scale(UiMacA11y *a, float ui_scale) {
    UiA11yStore *st = store_of(a);
    if (!st || !isfinite(ui_scale) || !(ui_scale > 0.0f)) return;
    if (st.uiScale != ui_scale) {
        st.uiScale = ui_scale;
        a->cursor_scale_dirty = true;
    }
}

bool ui_mac_a11y_update(
    UiMacA11y *a,
    const UiA11yNode *nodes, uint64_t node_count,
    const uint64_t *removed, uint64_t removed_count,
    const uint8_t *text_bytes, uint64_t text_len,
    uint64_t focus_id, bool focus_changed
) {
    UiA11yStore *st = store_of(a);
    if (!st) return false;
    if (node_count > 0 && !nodes) return false;
    if (removed_count > 0 && !removed) return false;
    @autoreleasepool {
        uint64_t prev_focus = st.focusId;
        UiA11yElement *prev_focus_el = (prev_focus != 0uLL) ? st.byId[@(prev_focus)] : nil;
        bool structure_changed = false;
        bool bounds_changed = false;
        bool field_bounds_changed = false;
        bool ancestor_geometry_changed = false;
        bool embeds_dirty = false;
        NSMutableSet<NSNumber *> *selected_row_parents = nil;
        NSMutableIndexSet *deleted = nil;
        for (uint64_t i = 0; i < removed_count; i++) {
            NSNumber *key = @(removed[i]);
            UiA11yElement *el = st.byId[key];
            if (el) {
                if (el.roleRaw == UI_A11Y_ROLE_TEXT_FIELD) {
                    field_bounds_changed = true;
                    [st.textFields removeObject:el];
                } else {
                    ancestor_geometry_changed = true;
                }
                if (el.roleRaw == UI_A11Y_ROLE_EMBED) {
                    embeds_dirty = true;
                    [st.embeds removeObject:el];
                }
                if (el.roleRaw == UI_A11Y_ROLE_LIST_ITEM &&
                    (el.flagsRaw & UI_A11Y_FLAG_SELECTED) != 0u &&
                    el.parentId != 0uLL) {
                    if (!selected_row_parents) selected_row_parents = [NSMutableSet set];
                    [selected_row_parents addObject:@(el.parentId)];
                }
                if (!deleted) deleted = [NSMutableIndexSet indexSet];
                [deleted addIndex:el.orderIndex];
                [el invalidateElement];
                [st.byId removeObjectForKey:key];
                structure_changed = true;
            }
            if (st.focusId == removed[i]) st.focusId = 0uLL;
        }
        if (deleted) {
            NSMutableArray<UiA11yElement *> *order = st.order;
            [order removeObjectsAtIndexes:deleted];
            for (NSUInteger i = deleted.firstIndex; i < order.count; i++) order[i].orderIndex = i;
        }

        NSView *view = st.hostView;
        NSMutableArray<UiA11yElement *> *title_changed_els = nil;
        NSMutableArray<UiA11yElement *> *value_changed_els = nil;
        uint64_t seq = next_update_seq(st);
        NSUInteger distinct_count = 0;
        bool has_new = false;
        bool existing_reordered = false;
        bool full_reordered = false;
        NSUInteger prev_existing_idx = 0;
        bool have_prev_existing = false;
        NSUInteger prev_any_idx = 0;
        bool have_prev_any = false;

        for (uint64_t i = 0; i < node_count; i++) {
            const UiA11yNode *n = &nodes[i];
            if (n->id == 0uLL) continue;
            NSNumber *key = @(n->id);
            UiA11yElement *el = st.byId[key];
            bool is_new = (el == nil);
            if (is_new) {
                has_new = true;
                el = [[UiA11yElement alloc] initWithNodeId:n->id store:st];
                el.orderIndex = st.order.count;
                el.addedSeq = seq;
                st.byId[key] = el;
                [st.order addObject:el];
                structure_changed = true;
            } else if (el.parentId != n->parent) {
                structure_changed = true;
            }
            if (el.seenSeq != seq) {
                el.seenSeq = seq;
                distinct_count++;
                NSUInteger idx = el.orderIndex;
                if (!is_new) {
                    if (have_prev_existing && idx < prev_existing_idx) existing_reordered = true;
                    prev_existing_idx = idx;
                    have_prev_existing = true;
                }
                if (have_prev_any && idx < prev_any_idx) full_reordered = true;
                prev_any_idx = idx;
                have_prev_any = true;
            }
            NSString *next_label = utf8_slice(text_bytes, text_len, n->label_at, n->label_len);
            NSString *next_value = utf8_slice(text_bytes, text_len, n->value_at, n->value_len);
            NSString *next_id = utf8_slice(text_bytes, text_len, n->id_at, (uint32_t)n->id_len);
            if (!is_new) {
                bool was_exposed = [el isAccessibilityElement];
                if (el.relX != n->x || el.relY != n->y || el.relW != n->w || el.relH != n->h ||
                    el.roleRaw != n->role || ![el.explicitIdentifier isEqualToString:next_id]) {
                    bounds_changed = true;
                }
                if (el.roleRaw == UI_A11Y_ROLE_GROUP && n->role == UI_A11Y_ROLE_GROUP) {
                    bool next_has_sem = (n->flags & (UI_A11Y_FLAG_CHECKED | UI_A11Y_FLAG_EXPANDED |
                                                     UI_A11Y_FLAG_SELECTED | UI_A11Y_FLAG_SELECTABLE)) != 0u;
                    bool next_landmark = (n->set_size == 0u && ns_landmark_subrole(n->pos_in_set) != nil);
                    bool next_exposed = next_label.length > 0 || next_value.length > 0 ||
                                        next_id.length > 0 || next_has_sem || next_landmark || el.isAccessibilityFocused;
                    if (was_exposed != next_exposed ||
                        el.posInSet != n->pos_in_set ||
                        (el.setSize == 0u) != (n->set_size == 0u)) {
                        bounds_changed = true;
                    }
                }
                if (view) {
                    bool label_diff = ![el.labelText isEqualToString:next_label];
                    bool value_diff = ![el.valueText isEqualToString:next_value];
                    bool checked_diff = ((el.flagsRaw ^ n->flags) & UI_A11Y_FLAG_CHECKED) != 0u;
                    bool radio_sel_diff = (n->role == UI_A11Y_ROLE_RADIO) &&
                                          (((el.flagsRaw ^ n->flags) & UI_A11Y_FLAG_SELECTED) != 0u);
                    uint32_t old_h_lvl = (el.roleRaw == UI_A11Y_ROLE_HEADING && el.setSize == 0u) ? el.posInSet : 0u;
                    uint32_t new_h_lvl = (n->role == UI_A11Y_ROLE_HEADING && n->set_size == 0u) ? n->pos_in_set : 0u;
                    bool heading_level_diff = (n->role == UI_A11Y_ROLE_HEADING) && (old_h_lvl != new_h_lvl);
                    if (role_uses_title(n->role) && label_diff) {
                        if (!title_changed_els) title_changed_els = [NSMutableArray array];
                        [title_changed_els addObject:el];
                    }
                    bool static_text_diff = (n->role == UI_A11Y_ROLE_LABEL) &&
                                            label_diff && next_value.length == 0;
                    if (value_diff || checked_diff || radio_sel_diff || heading_level_diff || static_text_diff) {
                        if (!value_changed_els) value_changed_els = [NSMutableArray array];
                        [value_changed_els addObject:el];
                    }
                }
            }
            bool was_sel_row = !is_new && (el.roleRaw == UI_A11Y_ROLE_LIST_ITEM) &&
                               ((el.flagsRaw & UI_A11Y_FLAG_SELECTED) != 0u);
            bool is_sel_row = (n->role == UI_A11Y_ROLE_LIST_ITEM) &&
                              ((n->flags & UI_A11Y_FLAG_SELECTED) != 0u);
            if (was_sel_row != is_sel_row || (was_sel_row && is_sel_row && el.parentId != n->parent)) {
                if (was_sel_row && el.parentId != 0uLL) {
                    if (!selected_row_parents) selected_row_parents = [NSMutableSet set];
                    [selected_row_parents addObject:@(el.parentId)];
                }
                if (is_sel_row && n->parent != 0uLL) {
                    if (!selected_row_parents) selected_row_parents = [NSMutableSet set];
                    [selected_row_parents addObject:@(n->parent)];
                }
            }
            bool was_embed = !is_new && (el.roleRaw == UI_A11Y_ROLE_EMBED);
            bool is_embed = (n->role == UI_A11Y_ROLE_EMBED);
            if (was_embed || is_embed) {
                bool embed_geom_diff = is_new || el.parentId != n->parent ||
                    el.relX != n->x || el.relY != n->y || el.relW != n->w || el.relH != n->h;
                if (was_embed != is_embed || embed_geom_diff) embeds_dirty = true;
                if (is_embed && !was_embed) [st.embeds addObject:el];
                else if (!is_embed && was_embed) [st.embeds removeObject:el];
            }
            bool was_field = !is_new && (el.roleRaw == UI_A11Y_ROLE_TEXT_FIELD);
            bool is_field = (n->role == UI_A11Y_ROLE_TEXT_FIELD);
            if (was_field || is_field) {
                bool disabled_diff = !is_new && (((el.flagsRaw ^ n->flags) & UI_A11Y_FLAG_DISABLED) != 0u);
                bool geom_diff = is_new || el.parentId != n->parent ||
                    el.relX != n->x || el.relY != n->y || el.relW != n->w || el.relH != n->h;
                if (was_field != is_field || disabled_diff || geom_diff) {
                    field_bounds_changed = true;
                }
                if (is_field && !was_field) [st.textFields addObject:el];
                else if (!is_field && was_field) [st.textFields removeObject:el];
            } else if (is_new || el.parentId != n->parent || el.relX != n->x || el.relY != n->y) {
                ancestor_geometry_changed = true;
            }
            el.parentId = n->parent;
            el.roleRaw = n->role;
            el.flagsRaw = n->flags;
            el.relX = n->x;
            el.relY = n->y;
            el.relW = n->w;
            el.relH = n->h;
            el.posInSet = n->pos_in_set;
            el.setSize = n->set_size;
            el.labelText = next_label;
            el.valueText = next_value;
            el.explicitIdentifier = next_id;
        }

        if (distinct_count == st.order.count && full_reordered) {
            uint64_t rseq = next_update_seq(st);
            NSMutableArray<UiA11yElement *> *rebuilt = [NSMutableArray arrayWithCapacity:st.order.count];
            for (uint64_t i = 0; i < node_count; i++) {
                if (nodes[i].id == 0uLL) continue;
                NSNumber *k = @(nodes[i].id);
                UiA11yElement *el = st.byId[k];
                if (!el || el.seenSeq == rseq) continue;
                el.seenSeq = rseq;
                el.orderIndex = rebuilt.count;
                [rebuilt addObject:el];
            }
            st.order = rebuilt;
            structure_changed = true;
        } else if (existing_reordered || full_reordered) {
            if (existing_reordered) {
                NSMutableArray<NSNumber *> *slots = [NSMutableArray array];
                for (NSUInteger idx = 0; idx < st.order.count; idx++) {
                    UiA11yElement *el = st.order[idx];
                    if (el && el.seenSeq == seq && el.addedSeq != seq) {
                        [slots addObject:@(idx)];
                    }
                }
                uint64_t eseq = next_update_seq(st);
                NSUInteger out_pos = 0;
                for (uint64_t i = 0; i < node_count && out_pos < slots.count; i++) {
                    if (nodes[i].id == 0uLL) continue;
                    NSNumber *k = @(nodes[i].id);
                    UiA11yElement *el = st.byId[k];
                    if (!el || el.addedSeq == seq || el.seenSeq == eseq) continue;
                    el.seenSeq = eseq;
                    NSUInteger slot = slots[out_pos++].unsignedIntegerValue;
                    st.order[slot] = el;
                    el.orderIndex = slot;
                }
            }
            if (has_new && full_reordered) {
                uint64_t nseq = next_update_seq(st);
                NSMutableDictionary<NSNumber *, NSMutableArray<UiA11yElement *> *> *before = [NSMutableDictionary dictionary];
                NSMutableArray<UiA11yElement *> *pending_new = [NSMutableArray array];
                for (uint64_t i = 0; i < node_count; i++) {
                    if (nodes[i].id == 0uLL) continue;
                    NSNumber *k = @(nodes[i].id);
                    UiA11yElement *el = st.byId[k];
                    if (!el || el.seenSeq == nseq) continue;
                    el.seenSeq = nseq;
                    if (el.addedSeq == seq) {
                        [pending_new addObject:el];
                    } else if (pending_new.count > 0) {
                        before[k] = pending_new;
                        pending_new = [NSMutableArray array];
                    }
                }
                NSMutableArray<UiA11yElement *> *rebuilt = [NSMutableArray arrayWithCapacity:st.order.count];
                for (UiA11yElement *el in st.order) {
                    if (el.addedSeq == seq) continue;
                    for (UiA11yElement *added in before[@(el.nodeId)]) {
                        added.orderIndex = rebuilt.count;
                        [rebuilt addObject:added];
                    }
                    el.orderIndex = rebuilt.count;
                    [rebuilt addObject:el];
                }
                for (UiA11yElement *added in pending_new) {
                    added.orderIndex = rebuilt.count;
                    [rebuilt addObject:added];
                }
                st.order = rebuilt;
            }
            structure_changed = true;
        }

        if (structure_changed) [st rebuildLinks];
        if (embeds_dirty || ((ancestor_geometry_changed || structure_changed) &&
                             (st.embeds.count > 0u || st.claimedOwners.count > 0u))) {
            [st reconcileClaimedViews];
        }
        if (!view || !view.window) {
            a->cursor_rect_count = 0u;
        } else if (!atomic_load_explicit(&a->cursor_override, memory_order_acquire) &&
                   (field_bounds_changed || a->cursor_scale_dirty ||
                    (ancestor_geometry_changed && st.textFields.count > 0u))) {
            if (store_cursor_rects(a, st, view, false)) {
                [view.window invalidateCursorRectsForView:view];
            }
        }

        uint64_t next_focus = st.focusId;
        if (focus_changed) {
            next_focus = (focus_id != 0uLL && st.byId[@(focus_id)] != nil) ? focus_id : 0uLL;
        }
        UiA11yElement *next_focus_el = (next_focus != 0uLL) ? st.byId[@(next_focus)] : nil;
        bool prev_live = (prev_focus_el != nil && st.byId[@(prev_focus)] == prev_focus_el);
        bool prev_was_exposed = prev_live && [prev_focus_el isAccessibilityElement];
        bool next_was_exposed = (next_focus_el != nil) && [next_focus_el isAccessibilityElement];
        st.focusId = next_focus;
        bool prev_now_exposed = prev_live && [prev_focus_el isAccessibilityElement];
        bool next_now_exposed = (next_focus_el != nil) && [next_focus_el isAccessibilityElement];
        if (prev_was_exposed != prev_now_exposed || next_was_exposed != next_now_exposed) {
            bounds_changed = true;
        }
        bool did_focus_change = (next_focus != prev_focus) || (next_focus_el != prev_focus_el);

        if (view) {
            if (structure_changed || bounds_changed) {
#ifdef UI_METAL_TEST
                a->layout_notifications++;
#endif
                NSAccessibilityPostNotification(view, NSAccessibilityLayoutChangedNotification);
            }
            for (UiA11yElement *tel in title_changed_els) {
                NSAccessibilityPostNotification(tel, NSAccessibilityTitleChangedNotification);
            }
            for (UiA11yElement *vel in value_changed_els) {
                NSAccessibilityPostNotification(vel, NSAccessibilityValueChangedNotification);
            }
            for (NSNumber *pid in selected_row_parents) {
                UiA11yElement *tbl = st.byId[pid];
                if (tbl && (tbl.roleRaw == UI_A11Y_ROLE_LIST || tbl.roleRaw == UI_A11Y_ROLE_GRID)) {
#ifdef UI_METAL_TEST
                    a->selected_rows_notifications++;
#endif
                    NSAccessibilityPostNotification(tbl, NSAccessibilitySelectedRowsChangedNotification);
                }
            }
            if (did_focus_change) {
                id target = next_focus_el ? (id)next_focus_el : (id)view;
                NSAccessibilityPostNotification(target, NSAccessibilityFocusedUIElementChangedNotification);
            }
        }
    }
    return true;
}

bool ui_mac_a11y_announce(UiMacA11y *a, const uint8_t *text, uint64_t text_len, bool polite) {
    UiA11yStore *st = store_of(a);
    if (!st || !text || text_len == 0u) return false;
    bool posted = false;
    @autoreleasepool {
        uint32_t clamped = text_len > UINT32_MAX ? UINT32_MAX : (uint32_t)text_len;
        NSString *msg = utf8_slice(text, text_len, 0u, clamped);
        if (msg.length == 0) return false;
        NSView *view = st.hostView;
        if (view && view.window) {
            NSAccessibilityPriorityLevel prio = polite
                ? NSAccessibilityPriorityMedium
                : NSAccessibilityPriorityHigh;
            NSDictionary *info = @{
                NSAccessibilityAnnouncementKey: msg,
                NSAccessibilityPriorityKey: @(prio),
            };
            NSAccessibilityPostNotificationWithUserInfo(
                view.window,
                NSAccessibilityAnnouncementRequestedNotification,
                info
            );
            posted = true;
        }
    }
    return posted;
}

void ui_mac_a11y_notify_selected_text_changed(UiMacA11y *a, uint64_t node_id) {
    UiA11yStore *st = store_of(a);
    if (!st || node_id == 0uLL) return;
    @autoreleasepool {
        NSView *view = st.hostView;
        if (!view) return;
        UiA11yElement *el = st.byId[@(node_id)];
        if (!el) return;
#ifdef UI_METAL_TEST
        a->selected_text_notifications++;
#endif
        NSAccessibilityPostNotification(el, NSAccessibilitySelectedTextChangedNotification);
    }
}

// Cursor rects follow the same committed bounds as accessibility hit testing.
// No global NSCursor changes, even during a modal tracking loop.
void ui_mac_a11y_reset_cursor_rects(UiMacA11y *a) {
    UiA11yStore *st = store_of(a);
    NSView *view = st.hostView;
    if (!view || !view.window) return;
    (void)store_cursor_rects(a, st, view, true);
}

void ui_mac_a11y_set_cursor_override(UiMacA11y *a, bool active) {
    if (!a) return;
    atomic_store_explicit(&a->cursor_override, active, memory_order_release);
}

void ui_mac_a11y_sync_cursor_rects(UiMacA11y *a) {
    UiA11yStore *st = store_of(a);
    if (!st) return;
    NSView *view = st.hostView;
    if (!view || !view.window) {
        a->cursor_rect_count = 0u;
        return;
    }
    (void)store_cursor_rects(a, st, view, false);
}

void *ui_mac_a11y_root_children(UiMacA11y *a) {
    UiA11yStore *st = store_of(a);
    if (!st) return NULL;
    return (__bridge void *)st.roots;
}

void *ui_mac_a11y_focused_element(UiMacA11y *a) {
    UiA11yStore *st = store_of(a);
    if (!st || st.focusId == 0uLL) return NULL;
    UiA11yElement *el = st.byId[@(st.focusId)];
    return el ? (__bridge void *)el : NULL;
}

void *ui_mac_a11y_hit_test(UiMacA11y *a, float screen_x, float screen_y) {
    UiA11yStore *st = store_of(a);
    if (!st) return NULL;
    NSPoint pt = NSMakePoint((CGFloat)screen_x, (CGFloat)screen_y);
    NSArray<UiA11yElement *> *roots = st.roots;
    for (NSInteger i = (NSInteger)roots.count - 1; i >= 0; i--) {
        UiA11yElement *r = roots[(NSUInteger)i];
        id hit = [r accessibilityHitTest:pt];
        if (hit) return (void *)CFAutorelease(CFBridgingRetain(hit));
    }
    return NULL;
}

bool ui_mac_a11y_claims_view(UiMacA11y *a, void *ns_view) {
    UiA11yStore *st = store_of(a);
    if (!st || !ns_view) return false;
    NSView *sub = (__bridge NSView *)ns_view;
    return [st claimsHostedView:sub];
}

// Walks the a11y tree in reverse paint order in view-point coordinates, tracking enclosing
// ScrollView/List viewport clips so candidate frames reflect their visible clipped bounds.
// When `has_overlay` is true (`overlay_bounds` is the topmost blocking overlay rect covering
// `view_pt`, already expanded by tolerance), any candidate element whose visible frame is not
// contained within `overlay_bounds` is skipped so partially-covered base controls behind a
// popover never intercept or block clicks meant for popover controls (base nodes 100%-covered
// by a blocking backdrop are already pruned from the a11y tree by Blood's `a11y_covered_by_backdrop`).
static UiA11yElement *a11y_view_hit_element(
    UiA11yStore *st, UiA11yElement *el, NSPoint view_pt,
    bool has_clip, NSRect clip_rect,
    bool has_overlay, NSRect overlay_bounds,
    uint32_t depth
) {
    if (!el || depth >= A11Y_MAX_PARENT_DEPTH) return nil;
    bool child_has_clip = has_clip;
    NSRect child_clip = clip_rect;
    if (el.roleRaw == UI_A11Y_ROLE_SCROLL_VIEW || el.roleRaw == UI_A11Y_ROLE_LIST) {
        NSRect vp = [st viewFrameForElement:el];
        child_clip = child_has_clip ? NSIntersectionRect(child_clip, vp) : vp;
        child_has_clip = true;
        if (NSIsEmptyRect(child_clip) || !NSPointInRect(view_pt, child_clip)) {
            return nil;
        }
    }
    // Always recurse into children before checking `el` against `overlay_bounds` so overlay
    // subtrees nested inside a base container remain reachable.
    NSArray<UiA11yElement *> *kids = el.childList;
    for (NSInteger i = (NSInteger)kids.count - 1; i >= 0; i--) {
        UiA11yElement *hit = a11y_view_hit_element(
            st, kids[(NSUInteger)i], view_pt,
            child_has_clip, child_clip,
            has_overlay, overlay_bounds,
            depth + 1u);
        if (hit) return hit;
    }
    // Let static text labels (such as inline shortcut hints drawn over a field) fall through,
    // except selectable text, which takes clicks itself.
    bool selectable = (el.flagsRaw & UI_A11Y_FLAG_SELECTABLE_TEXT) != 0u;
    if (el.roleRaw == UI_A11Y_ROLE_LABEL && !selectable) return nil;
    if (![el isAccessibilityElement] && el.roleRaw != UI_A11Y_ROLE_TEXT_FIELD && !selectable) return nil;
    NSRect visible = [st viewFrameForElement:el];
    if (has_clip) {
        visible = NSIntersectionRect(visible, clip_rect);
        if (NSIsEmptyRect(visible)) return nil;
    }
    if (!NSPointInRect(view_pt, visible)) return nil;
    if (has_overlay && !NSContainsRect(overlay_bounds, visible)) return nil;
    return el;
}

bool ui_mac_a11y_text_at(
    UiMacA11y *a, float view_x, float view_y,
    const float *covering_overlay_xywh,
    UiMacTextHit *out
) {
    if (!out) return false;
    *out = (UiMacTextHit){ 0 };
    UiA11yStore *st = store_of(a);
    if (!st || !isfinite(view_x) || !isfinite(view_y)) return false;
    bool has_overlay = false;
    NSRect overlay_bounds = NSZeroRect;
    if (covering_overlay_xywh
        && isfinite(covering_overlay_xywh[0]) && isfinite(covering_overlay_xywh[1])
        && isfinite(covering_overlay_xywh[2]) && isfinite(covering_overlay_xywh[3])
        && covering_overlay_xywh[2] > 0.0f && covering_overlay_xywh[3] > 0.0f) {
        has_overlay = true;
        overlay_bounds = NSMakeRect(
            (CGFloat)covering_overlay_xywh[0], (CGFloat)covering_overlay_xywh[1],
            (CGFloat)covering_overlay_xywh[2], (CGFloat)covering_overlay_xywh[3]);
    }
    NSPoint pt = NSMakePoint((CGFloat)view_x, (CGFloat)view_y);
    NSArray<UiA11yElement *> *roots = st.roots;
    UiA11yElement *hit = nil;
    for (NSInteger i = (NSInteger)roots.count - 1; i >= 0; i--) {
        hit = a11y_view_hit_element(
            st, roots[(NSUInteger)i], pt,
            false, NSZeroRect,
            has_overlay, overlay_bounds,
            0u);
        if (hit) break;
    }
    if (!hit) return false;
    bool selectable = (hit.flagsRaw & UI_A11Y_FLAG_SELECTABLE_TEXT) != 0u;
    if (hit.roleRaw != UI_A11Y_ROLE_TEXT_FIELD && !selectable) return false;
    if ((hit.flagsRaw & UI_A11Y_FLAG_DISABLED) != 0u) return false;
    *out = (UiMacTextHit){
        .node_id = hit.nodeId,
        .focused = st.focusId != 0uLL && st.focusId == hit.nodeId,
        .read_only = (hit.flagsRaw & UI_A11Y_FLAG_READ_ONLY) != 0u,
        .selectable = selectable,
        .has_text = hit.labelText.length > 0,
    };
    return true;
}

uint64_t ui_mac_a11y_node_count(UiMacA11y *a) {
    UiA11yStore *st = store_of(a);
    return st ? (uint64_t)st.byId.count : 0uLL;
}

void ui_mac_a11y_detach(UiMacA11y *a) {
    UiA11yStore *st = store_of(a);
    if (!st) return;
    [st releaseAllClaimedViews];
    st.hostView = nil;
    st.shellHandle = 0uLL;
    st.actionCb = NULL;
    st.actionCtx = NULL;
    a->cursor_rect_count = 0u;
}

void ui_mac_a11y_destroy(UiMacA11y *a) {
    if (!a) return;
    @autoreleasepool {
        if (a->store_ref) {
            UiA11yStore *st = (UiA11yStore *)CFBridgingRelease(a->store_ref);
            a->store_ref = NULL;
            [st releaseAllClaimedViews];
            st.hostView = nil;
            st.shellHandle = 0uLL;
            st.actionCb = NULL;
            st.actionCtx = NULL;
            for (UiA11yElement *el in st.order) {
                [el invalidateElement];
            }
            [st.textFields removeAllObjects];
            [st.embeds removeAllObjects];
            [st.roots removeAllObjects];
            [st.order removeAllObjects];
            [st.byId removeAllObjects];
        }
    }
    free(a->cursor_rects);
    free(a);
}

#ifdef UI_METAL_TEST
uint64_t ui_mac_a11y_test_layout_notifications(UiMacA11y *a) {
    return a ? a->layout_notifications : 0uLL;
}

uint64_t ui_mac_a11y_test_selected_rows_notifications(UiMacA11y *a) {
    return a ? a->selected_rows_notifications : 0uLL;
}

uint64_t ui_mac_a11y_test_selected_text_notifications(UiMacA11y *a) {
    return a ? a->selected_text_notifications : 0uLL;
}
#endif
