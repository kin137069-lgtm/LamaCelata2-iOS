// The on-screen pad (iPhone, iPad), for when no controller is connected.
//
// A transparent view over the game with the whole controller.
//  - Left side, wherever there is no button: the left stick. It appears under the thumb (or, with
//    "Fixed left stick" on, stays in one place). Three quick taps lock a run: the stick stays pushed
//    forward until the next three taps.
//  - Right side, wherever there is no button: the camera, by touch-drag. Dragging moves the camera by
//    the finger's movement (a swipe looks, holding still looks nowhere), not by how far the finger sits
//    from where it went down; the old spring-centred right stick is still there as "Camera: stick" in
//    the menu and the launcher. It is drawn as a dot under the finger, with a short line showing the
//    last drag (in stick mode, a line from where the finger went down, as before).
//  - Six buttons in the bottom-right: X and A along the bottom, LT Y B RT in a row above them. The very corner
//    is left empty, because the game's minimap is there. RT (the small one at the far right) toggles (sprint)
//    unless the launcher says otherwise.
//  - The D-pad is one button: hold it, a wheel opens under the finger, flick up, down, left or right.
//  - Select, Start and the menu button (the three dots) across the top.
//  - The menu: Edit, Mouse, L3 / R3 / LB / RB (press them there, or pin them onto the screen with the
//    plus), the fixed stick and camera trail switches, and Reset layout.
// Everything feeds shell_common.mm's virtual pad (g_virtual_buttons, g_virtual_axis), which the game
// reads as a controller.
//
// Mouse (in the menu) lets touches that are not on a button through to the game's own touch-as-mouse,
// for the menus. Edit (in the menu) opens the layout editor: drag a button to move it, tap one to resize it,
// and sliders for the overall size and opacity. Everything is kept in the user defaults (touchpad.*);
// the launcher has the same settings.
#import <GameController/GameController.h>
#import <UIKit/UIKit.h>

#include <algorithm>
#include <cmath>
#include <cstring>
#include <vector>

#include "scimitar/gamepad.h"
#include "shell_common.h"
#include "touchpad_ios.h"

namespace {

using B = scimitar::GamepadState;

// ---- settings (user defaults; the launcher writes the same keys) ----

NSString* const kMode = @"touchpad.mode";        // "auto" (no controller connected), "on", "off"
NSString* const kScale = @"touchpad.scale";      // overall size, 0.6 ... 1.6
NSString* const kOpacity = @"touchpad.opacity";  // 0.15 ... 1
NSString* const kHaptics = @"touchpad.haptics";  // a tap on a button
NSString* const kToggleRT = @"touchpad.toggleRT";  // RT (sprint) stays down after a tap, until the next tap
NSString* const kFixed = @"touchpad.fixedStick";   // the left stick stays in one place instead of under the thumb
NSString* const kTrail = @"touchpad.trail";        // the line and dot that follow the finger on the camera side
NSString* const kCameraMode = @"touchpad.cameraMode";  // "drag" (the finger's movement looks) or "stick" (the old
                                                        // spring-centred right stick: how far the finger sits
                                                        // from where it went down, held, keeps turning)
NSString* const kCameraSensitivity = @"touchpad.cameraSensitivity";  // drag look speed, 0.25 ... 3, 1 is normal
NSString* const kCameraInvertY = @"touchpad.cameraInvertY";  // dragging up looks down, and the stick's Y flips too
NSString* const kDragMode = @"touchpad.dragMode";  // "follow" (the camera turns exactly as far as the finger
                                                    // moves, and stops dead when it stops) or "hold" (the finger's
                                                    // displacement from where it went down holds the right stick,
                                                    // so the camera keeps turning while it is held displaced)
// Max-speed drag-look: the right stick caps at a full push, so the drag also drives the mouse-look,
// whose deltas the game reads unbounded through MacGetMouseState. The drag's points, already
// sensitivity-scaled, are multiplied by this before they are fed as mouse motion.
constexpr float kCameraMouseBoost = 3.0f;
// {control: {x, y (centre, fractions of the screen), s (its size), p (pinned: an optional button put on the screen)}}
NSString* const kLayout = @"touchpad.layout";
// Which default layout the saved settings were made for. When it is older than kLayoutVersion the saved layout, size
// and opacity are dropped once, so everyone starts from the current defaults (the same as "Reset layout").
NSString* const kLayoutVersion = @"touchpad.layoutVersion";
const NSInteger kCurrentLayoutVersion = 9;
const float kDefaultScale = 0.855f;
const float kDefaultOpacity = 0.68f;

void migrate_layout() {
    NSUserDefaults* d = NSUserDefaults.standardUserDefaults;
    if ([d integerForKey:kLayoutVersion] >= kCurrentLayoutVersion) return;
    [d removeObjectForKey:kLayout];
    [d removeObjectForKey:kScale];
    [d removeObjectForKey:kOpacity];
    [d setBool:NO forKey:kFixed];
    [d setInteger:kCurrentLayoutVersion forKey:kLayoutVersion];
}

float pref(NSString* key, float fallback) {
    id v = [NSUserDefaults.standardUserDefaults objectForKey:key];
    return [v isKindOfClass:NSNumber.class] ? [v floatValue] : fallback;
}

NSString* mode_pref() {
    NSString* m = [NSUserDefaults.standardUserDefaults stringForKey:kMode];
    return m.length ? m : @"auto";
}

float clamp(float v, float lo, float hi) { return std::min(std::max(v, lo), hi); }

// ---- the controls ----

enum Kind { kStick, kDPad, kRound };
enum Special { kNone, kMenu };
enum Icon { kNoIcon, kPause, kDots, kArrows, kFist, kEye, kHand, kRun, kBolt, kCamera, kTarget, kSword, kMap };
enum Place { kFrac, kCorner };

// Sizes are in "units": one unit is 1/100 of the screen's width (times the overall size setting).
struct Def {
    const char* name;   // the key in the saved layout
    Kind kind;
    const char* label;
    uint32_t bit;       // the pad button (B::...), 0 for none
    int trigger;        // shell::VLeftTrigger / VRightTrigger for a trigger, else -1
    Special special;
    bool optional;      // not on the screen until pinned in the menu
    Place place;        // kFrac: px, py are the centre as fractions of the screen
                        // kCorner: px, py are the centre's distance from the bottom-right corner, in units
    float px, py;
    float w;            // diameter in units at scale 1
    float fs;           // label size, percent of the diameter
    Icon icon;          // drawn instead of a label
    float r, g, b;      // colour
};

const std::vector<Def>& defs() {
    using namespace shell;
    static const std::vector<Def> d = {
        // name     kind    label     bit              trigger        special optional place    px     py     w     fs  icon     r    g    b
        {"lstick", kStick, "",       0,               -1,            kNone,  false, kFrac,   .198f, .713f, 16.5f,  0, kNoIcon, .75, .75, .75},
        {"dpad",   kDPad,  "",       0,               -1,            kNone,  false, kFrac,   .14f,  .296f, 8.0f,  0, kArrows, .75, .75, .75},
        // the brick: X A B along the bottom, LT Y RT in the gaps above
        {"x",      kRound, "X",      B::X,            -1,            kNone,  false, kCorner, 27.6f,  8.0f,  8.6f, 46, kFist,   .51, .71, 1.0},
        {"a",      kRound, "A",      B::A,            -1,            kNone,  false, kCorner, 17.8f,  8.0f,  9.6f, 50, kRun,    .49, .86, .55},
        {"b",      kRound, "B",      B::B,            -1,            kNone,  false, kCorner, 12.9f, 16.6f,  8.6f, 46, kHand,   1.0, .54, .50},
        {"lt",     kRound, "LT",     0,               VLeftTrigger,  kNone,  false, kCorner, 32.5f, 16.6f,  8.6f, 34, kCamera, 1.0, 1.0, 1.0},
        {"y",      kRound, "Y",      B::Y,            -1,            kNone,  false, kCorner, 22.7f, 16.6f,  8.6f, 46, kEye,    1.0, .83, .48},
        {"rt",     kRound, "RT",     0,               VRightTrigger, kNone,  false, kCorner,  4.2f, 17.1f,  7.6f, 34, kBolt,   1.0, 1.0, 1.0},
        // across the top
        {"back",   kRound, "Select", B::Back,         -1,            kNone,  false, kFrac,   .444f, .095f, 6.5f, 22, kMap,    1.0, 1.0, 1.0},
        {"start",  kRound, "",       B::Start,        -1,            kNone,  false, kFrac,   .520f, .095f, 6.5f,  0, kPause,  1.0, 1.0, 1.0},
        {"menu",   kRound, "",       0,               -1,            kMenu,  false, kFrac,   .596f, .095f, 6.5f,  0, kDots,   1.0, 1.0, 1.0},
        // optional: pinned onto the screen from the menu
        {"lb",     kRound, "LB",     B::LeftShoulder,  -1,           kNone,  true,  kFrac,   .09f,  .13f,  7.0f, 34, kTarget, 1.0, 1.0, 1.0},
        {"rb",     kRound, "RB",     B::RightShoulder, -1,           kNone,  true,  kFrac,   .91f,  .13f,  7.0f, 34, kSword,  1.0, 1.0, 1.0},
        {"l3",     kRound, "L3",     B::LeftThumb,     -1,           kNone,  true,  kFrac,   .28f,  .64f,  5.5f, 36, kNoIcon, 1.0, 1.0, 1.0},
        {"r3",     kRound, "R3",     B::RightThumb,    -1,           kNone,  true,  kFrac,   .66f,  .40f,  5.5f, 36, kNoIcon, 1.0, 1.0, 1.0},
    };
    return d;
}

CGPoint default_center(const Def& d, CGRect b, UIEdgeInsets inset, CGFloat unit, CGFloat scale) {
    if (d.place == kCorner)
        return CGPointMake(b.size.width - inset.right - d.px * scale * unit, b.size.height - inset.bottom - d.py * scale * unit);
    return CGPointMake(d.px * b.size.width, d.py * b.size.height);
}

CGPoint clamp_center(CGPoint c, CGSize size, CGRect b, UIEdgeInsets inset) {
    const CGFloat lo_x = inset.left + size.width / 2, hi_x = b.size.width - inset.right - size.width / 2;
    const CGFloat lo_y = inset.top + size.height / 2, hi_y = b.size.height - inset.bottom - size.height / 2;
    return CGPointMake(hi_x >= lo_x ? std::min(std::max(c.x, lo_x), hi_x) : b.size.width / 2,
                       hi_y >= lo_y ? std::min(std::max(c.y, lo_y), hi_y) : b.size.height / 2);
}

const uint32_t kDirBits[4] = {B::Up, B::Down, B::Left, B::Right};  // the D-pad wheel's arms

UIColor* white(CGFloat alpha) { return [UIColor colorWithWhite:1 alpha:alpha]; }
UIColor* amber(CGFloat alpha) { return [UIColor colorWithRed:1.0 green:0.83 blue:0.48 alpha:alpha]; }
UIColor* coral() { return [UIColor colorWithRed:1.0 green:0.54 blue:0.50 alpha:1]; }

bool physical_pad_present() {
    for (GCController* c in GCController.controllers)
        if (c.extendedGamepad) return true;
    return false;
}

// Button icons v4 — FILLED TRACES of raster icons the user supplied.
// The user got these 9 icons from another AI as a single 3x3 image
// and asked for THOSE exact shapes (not redrawn, not replaced).
//   Source image:
//   ~/workspace/user/files/C9C101B9-7CE6-4E0B-B214-D1D1DD7425A1-photo-2756D84C-9A70-44DD-ADD9-D4E90641C402.jpg
//   Traced 2026-11-25 from that image.
//
// HOW THEY WERE MADE: each icon was masked out of the image (white
// strokes on the dark blobs), cleaned of JPEG speckle (small holes
// < 300 px filled, stray specks dropped), and vector-traced with
// VTracer 0.6.12 (binary mode, spline curves, length_threshold 10).
// The traced paths are the OUTLINES of the stroke shapes themselves,
// so they are drawn FILLED — the same draw setup as the v1/v2 icons
// (fill the path, no stroke). NOT the stroke setup of v3.
// Holes (eye pupil, camera lens, map panels, finger gaps) are
// opposite-winding subpaths, so the non-zero fill rule cuts them
// out correctly — same technique as v1's pupil/lens holes.
//
// BUTTON COLOURS ARE UNCHANGED. Only the icon pictures change: this
// file replaces the kFist/kEye/kHand/kRun/kBolt/kCamera/kTarget/
// kSword/kMap cases in icon_path(). The per-button colours in
// defs() stay exactly as they are in the original IPA — do not
// touch them.
//
// Coordinates are in the 100x100 box; the existing `k` (= s/100)
// applies as before. Replace the 9 cases in icon_path() with the
// code below.

// The drawn icons, from a 100 x 100 box scaled to the button's diameter.
// Filled silhouettes only: the shape layer fills them with the button's ink,
// so every icon is one solid colour. y-down (0 is the top).
UIBezierPath* icon_path(Icon icon, CGFloat s) {
    UIBezierPath* p = [UIBezierPath bezierPath];
    const CGFloat k = s / 100;
    auto tri = [&](CGFloat ax, CGFloat ay, CGFloat bx, CGFloat by, CGFloat cx, CGFloat cy) {
        [p moveToPoint:CGPointMake(ax * k, ay * k)];
        [p addLineToPoint:CGPointMake(bx * k, by * k)];
        [p addLineToPoint:CGPointMake(cx * k, cy * k)];
        [p closePath];
    };
    // A filled rounded rect.
    auto rr = [&](CGFloat x, CGFloat y, CGFloat w, CGFloat h, CGFloat r) {
        [p appendPath:[UIBezierPath bezierPathWithRoundedRect:CGRectMake(x * k, y * k, w * k, h * k) cornerRadius:r * k]];
    };
    // A filled circle. cw=YES draws it clockwise (a solid disc); cw=NO draws it
    // counter-clockwise, which cuts a hole out of whatever it overlaps (non-zero fill).
    auto disc = [&](CGFloat cx, CGFloat cy, CGFloat r, BOOL cw = YES) {
        [p appendPath:[UIBezierPath bezierPathWithArcCenter:CGPointMake(cx * k, cy * k) radius:r * k startAngle:0 endAngle:2 * M_PI clockwise:cw]];
    };
    // A thick line from (x1,y1) to (x2,y2), width w, as a filled quad (flat ends).
    auto seg = [&](CGFloat x1, CGFloat y1, CGFloat x2, CGFloat y2, CGFloat w) {
        CGFloat dx = x2 - x1, dy = y2 - y1;
        CGFloat len = hypot(dx, dy);
        if (len < 0.01) return;
        CGFloat nx = -dy / len, ny = dx / len, h = w / 2;
        [p moveToPoint:CGPointMake((x1 + nx * h) * k, (y1 + ny * h) * k)];
        [p addLineToPoint:CGPointMake((x2 + nx * h) * k, (y2 + ny * h) * k)];
        [p addLineToPoint:CGPointMake((x2 - nx * h) * k, (y2 - ny * h) * k)];
        [p addLineToPoint:CGPointMake((x1 - nx * h) * k, (y1 - ny * h) * k)];
        [p closePath];
    };
    // An almond (eye) from x0 to x1, centred on ym; the top edge bulges to cTop and the
    // bottom edge to cBot (a quadratic curve's midpoint is halfway to its control point).
    // cw=YES draws it clockwise (a solid shape); cw=NO reverses it, cutting a hole.
    auto almond = [&](CGFloat x0, CGFloat x1, CGFloat ym, CGFloat cTop, CGFloat cBot, BOOL cw) {
        CGFloat cx = (x0 + x1) / 2;
        [p moveToPoint:CGPointMake(x0 * k, ym * k)];
        if (cw) {
            [p addQuadCurveToPoint:CGPointMake(x1 * k, ym * k) controlPoint:CGPointMake(cx * k, cTop * k)];
            [p addQuadCurveToPoint:CGPointMake(x0 * k, ym * k) controlPoint:CGPointMake(cx * k, cBot * k)];
        } else {
            [p addQuadCurveToPoint:CGPointMake(x1 * k, ym * k) controlPoint:CGPointMake(cx * k, cBot * k)];
            [p addQuadCurveToPoint:CGPointMake(x0 * k, ym * k) controlPoint:CGPointMake(cx * k, cTop * k)];
        }
        [p closePath];
    };
    switch (icon) {
        case kPause:
            [p appendPath:[UIBezierPath bezierPathWithRoundedRect:CGRectMake(30 * k, 27 * k, 13 * k, 46 * k) cornerRadius:4 * k]];
            [p appendPath:[UIBezierPath bezierPathWithRoundedRect:CGRectMake(57 * k, 27 * k, 13 * k, 46 * k) cornerRadius:4 * k]];
            break;
        case kDots:
            for (CGFloat cx : {24.0, 50.0, 76.0})
                [p appendPath:[UIBezierPath bezierPathWithArcCenter:CGPointMake(cx * k, 50 * k) radius:6.5 * k startAngle:0 endAngle:2 * M_PI clockwise:YES]];
            break;
        case kArrows:
            tri(50, 22, 58, 33, 42, 33);
            tri(50, 78, 58, 67, 42, 67);
            tri(22, 50, 33, 42, 33, 58);
            tri(78, 50, 67, 42, 67, 58);
            break;
        case kFist:
            // X fist — traced from the user's image (306 pts, 6 subpaths).
            [p moveToPoint:CGPointMake(54.26 * k, 12.21 * k)];
            [p addCurveToPoint:CGPointMake(58.49 * k, 15.68 * k) controlPoint1:CGPointMake(57.14 * k, 13.66 * k) controlPoint2:CGPointMake(57.14 * k, 13.66 * k)];
            [p addCurveToPoint:CGPointMake(69.17 * k, 17.50 * k) controlPoint1:CGPointMake(61.67 * k, 18.56 * k) controlPoint2:CGPointMake(64.98 * k, 17.60 * k)];
            [p addCurveToPoint:CGPointMake(76.39 * k, 24.24 * k) controlPoint1:CGPointMake(72.87 * k, 19.33 * k) controlPoint2:CGPointMake(74.56 * k, 20.54 * k)];
            [p addCurveToPoint:CGPointMake(83.60 * k, 25.20 * k) controlPoint1:CGPointMake(78.79 * k, 24.58 * k) controlPoint2:CGPointMake(81.20 * k, 24.91 * k)];
            [p addCurveToPoint:CGPointMake(88.89 * k, 30.49 * k) controlPoint1:CGPointMake(86.49 * k, 27.13 * k) controlPoint2:CGPointMake(86.49 * k, 27.13 * k)];
            [p addCurveToPoint:CGPointMake(82.64 * k, 59.36 * k) controlPoint1:CGPointMake(90.00 * k, 40.64 * k) controlPoint2:CGPointMake(87.55 * k, 50.51 * k)];
            [p addCurveToPoint:CGPointMake(80.72 * k, 63.49 * k) controlPoint1:CGPointMake(82.01 * k, 60.70 * k) controlPoint2:CGPointMake(81.39 * k, 62.10 * k)];
            [p addCurveToPoint:CGPointMake(72.68 * k, 73.55 * k) controlPoint1:CGPointMake(78.55 * k, 67.53 * k) controlPoint2:CGPointMake(76.00 * k, 70.42 * k)];
            [p addCurveToPoint:CGPointMake(70.71 * k, 81.68 * k) controlPoint1:CGPointMake(70.61 * k, 76.39 * k) controlPoint2:CGPointMake(70.71 * k, 78.21 * k)];
            [p addCurveToPoint:CGPointMake(69.65 * k, 88.22 * k) controlPoint1:CGPointMake(70.71 * k, 87.16 * k) controlPoint2:CGPointMake(70.71 * k, 87.16 * k)];
            [p addCurveToPoint:CGPointMake(60.66 * k, 88.36 * k) controlPoint1:CGPointMake(66.62 * k, 88.32 * k) controlPoint2:CGPointMake(63.64 * k, 88.36 * k)];
            [p addCurveToPoint:CGPointMake(57.91 * k, 88.36 * k) controlPoint1:CGPointMake(59.74 * k, 88.36 * k) controlPoint2:CGPointMake(58.83 * k, 88.36 * k)];
            [p addCurveToPoint:CGPointMake(52.14 * k, 88.36 * k) controlPoint1:CGPointMake(55.99 * k, 88.36 * k) controlPoint2:CGPointMake(54.06 * k, 88.36 * k)];
            [p addCurveToPoint:CGPointMake(43.34 * k, 88.41 * k) controlPoint1:CGPointMake(49.21 * k, 88.36 * k) controlPoint2:CGPointMake(46.27 * k, 88.36 * k)];
            [p addCurveToPoint:CGPointMake(37.76 * k, 88.41 * k) controlPoint1:CGPointMake(41.46 * k, 88.41 * k) controlPoint2:CGPointMake(39.63 * k, 88.41 * k)];
            [p addCurveToPoint:CGPointMake(35.06 * k, 88.41 * k) controlPoint1:CGPointMake(36.89 * k, 88.41 * k) controlPoint2:CGPointMake(35.98 * k, 88.41 * k)];
            [p addCurveToPoint:CGPointMake(28.76 * k, 88.22 * k) controlPoint1:CGPointMake(32.99 * k, 88.41 * k) controlPoint2:CGPointMake(30.88 * k, 88.32 * k)];
            [p addCurveToPoint:CGPointMake(27.75 * k, 81.44 * k) controlPoint1:CGPointMake(27.32 * k, 86.06 * k) controlPoint2:CGPointMake(27.75 * k, 84.03 * k)];
            [p addCurveToPoint:CGPointMake(25.25 * k, 72.73 * k) controlPoint1:CGPointMake(27.65 * k, 77.49 * k) controlPoint2:CGPointMake(27.56 * k, 76.10 * k)];
            [p addCurveToPoint:CGPointMake(22.99 * k, 70.90 * k) controlPoint1:CGPointMake(24.48 * k, 72.15 * k) controlPoint2:CGPointMake(23.76 * k, 71.53 * k)];
            [p addCurveToPoint:CGPointMake(21.06 * k, 68.98 * k) controlPoint1:CGPointMake(22.36 * k, 70.28 * k) controlPoint2:CGPointMake(21.74 * k, 69.65 * k)];
            [p addCurveToPoint:CGPointMake(21.06 * k, 68.02 * k) controlPoint1:CGPointMake(21.06 * k, 68.64 * k) controlPoint2:CGPointMake(21.06 * k, 68.35 * k)];
            [p addCurveToPoint:CGPointMake(20.10 * k, 68.02 * k) controlPoint1:CGPointMake(20.73 * k, 68.02 * k) controlPoint2:CGPointMake(20.44 * k, 68.02 * k)];
            [p addCurveToPoint:CGPointMake(16.73 * k, 64.17 * k) controlPoint1:CGPointMake(18.95 * k, 66.76 * k) controlPoint2:CGPointMake(17.84 * k, 65.47 * k)];
            [p addCurveToPoint:CGPointMake(14.23 * k, 61.33 * k) controlPoint1:CGPointMake(16.30 * k, 63.69 * k) controlPoint2:CGPointMake(16.30 * k, 63.69 * k)];
            [p addCurveToPoint:CGPointMake(10.00 * k, 49.74 * k) controlPoint1:CGPointMake(11.06 * k, 57.29 * k) controlPoint2:CGPointMake(10.00 * k, 54.88 * k)];
            [p addCurveToPoint:CGPointMake(16.73 * k, 37.23 * k) controlPoint1:CGPointMake(11.30 * k, 44.92 * k) controlPoint2:CGPointMake(13.94 * k, 41.32 * k)];
            [p addCurveToPoint:CGPointMake(24.29 * k, 22.22 * k) controlPoint1:CGPointMake(19.67 * k, 32.37 * k) controlPoint2:CGPointMake(22.03 * k, 27.41 * k)];
            [p addCurveToPoint:CGPointMake(30.69 * k, 15.58 * k) controlPoint1:CGPointMake(25.97 * k, 18.71 * k) controlPoint2:CGPointMake(27.27 * k, 17.55 * k)];
            [p addCurveToPoint:CGPointMake(39.34 * k, 16.54 * k) controlPoint1:CGPointMake(36.79 * k, 15.24 * k) controlPoint2:CGPointMake(36.79 * k, 15.24 * k)];
            [p addCurveToPoint:CGPointMake(41.75 * k, 16.54 * k) controlPoint1:CGPointMake(40.16 * k, 16.54 * k) controlPoint2:CGPointMake(40.93 * k, 16.54 * k)];
            [p addCurveToPoint:CGPointMake(45.12 * k, 13.17 * k) controlPoint1:CGPointMake(42.86 * k, 15.44 * k) controlPoint2:CGPointMake(43.96 * k, 14.33 * k)];
            [p addCurveToPoint:CGPointMake(54.26 * k, 12.21 * k) controlPoint1:CGPointMake(48.92 * k, 11.73 * k) controlPoint2:CGPointMake(50.41 * k, 11.59 * k)];
            [p closePath];
            [p moveToPoint:CGPointMake(45.12 * k, 18.95 * k)];
            [p addCurveToPoint:CGPointMake(43.67 * k, 26.16 * k) controlPoint1:CGPointMake(44.25 * k, 22.32 * k) controlPoint2:CGPointMake(44.25 * k, 22.32 * k)];
            [p addCurveToPoint:CGPointMake(43.10 * k, 29.68 * k) controlPoint1:CGPointMake(43.48 * k, 27.32 * k) controlPoint2:CGPointMake(43.29 * k, 28.47 * k)];
            [p addCurveToPoint:CGPointMake(42.71 * k, 37.71 * k) controlPoint1:CGPointMake(42.71 * k, 32.90 * k) controlPoint2:CGPointMake(42.71 * k, 32.90 * k)];
            [p addCurveToPoint:CGPointMake(46.46 * k, 38.86 * k) controlPoint1:CGPointMake(43.96 * k, 38.09 * k) controlPoint2:CGPointMake(45.21 * k, 38.48 * k)];
            [p addCurveToPoint:CGPointMake(51.85 * k, 41.08 * k) controlPoint1:CGPointMake(50.41 * k, 40.11 * k) controlPoint2:CGPointMake(50.41 * k, 40.11 * k)];
            [p addCurveToPoint:CGPointMake(54.74 * k, 41.08 * k) controlPoint1:CGPointMake(52.81 * k, 41.08 * k) controlPoint2:CGPointMake(53.78 * k, 41.08 * k)];
            [p addCurveToPoint:CGPointMake(55.94 * k, 33.19 * k) controlPoint1:CGPointMake(55.12 * k, 38.43 * k) controlPoint2:CGPointMake(55.56 * k, 35.78 * k)];
            [p addCurveToPoint:CGPointMake(56.61 * k, 28.71 * k) controlPoint1:CGPointMake(56.18 * k, 31.70 * k) controlPoint2:CGPointMake(56.37 * k, 30.25 * k)];
            [p addCurveToPoint:CGPointMake(55.70 * k, 17.99 * k) controlPoint1:CGPointMake(57.62 * k, 21.16 * k) controlPoint2:CGPointMake(57.62 * k, 21.16 * k)];
            [p addCurveToPoint:CGPointMake(52.81 * k, 16.06 * k) controlPoint1:CGPointMake(54.26 * k, 16.54 * k) controlPoint2:CGPointMake(54.26 * k, 16.54 * k)];
            [p addCurveToPoint:CGPointMake(45.12 * k, 18.95 * k) controlPoint1:CGPointMake(48.48 * k, 16.06 * k) controlPoint2:CGPointMake(48.48 * k, 16.06 * k)];
            [p closePath];
            [p moveToPoint:CGPointMake(29.72 * k, 20.87 * k)];
            [p addCurveToPoint:CGPointMake(25.87 * k, 28.57 * k) controlPoint1:CGPointMake(28.38 * k, 23.42 * k) controlPoint2:CGPointMake(27.08 * k, 25.97 * k)];
            [p addCurveToPoint:CGPointMake(24.91 * k, 30.49 * k) controlPoint1:CGPointMake(25.54 * k, 29.19 * k) controlPoint2:CGPointMake(25.25 * k, 29.82 * k)];
            [p addCurveToPoint:CGPointMake(24.91 * k, 32.90 * k) controlPoint1:CGPointMake(24.91 * k, 31.26 * k) controlPoint2:CGPointMake(24.91 * k, 32.08 * k)];
            [p addCurveToPoint:CGPointMake(30.01 * k, 34.34 * k) controlPoint1:CGPointMake(26.60 * k, 33.38 * k) controlPoint2:CGPointMake(28.33 * k, 33.86 * k)];
            [p addCurveToPoint:CGPointMake(32.90 * k, 35.16 * k) controlPoint1:CGPointMake(30.49 * k, 34.49 * k) controlPoint2:CGPointMake(30.49 * k, 34.49 * k)];
            [p addCurveToPoint:CGPointMake(38.38 * k, 35.78 * k) controlPoint1:CGPointMake(35.50 * k, 35.78 * k) controlPoint2:CGPointMake(35.50 * k, 35.78 * k)];
            [p addCurveToPoint:CGPointMake(39.83 * k, 22.32 * k) controlPoint1:CGPointMake(40.31 * k, 26.45 * k) controlPoint2:CGPointMake(40.31 * k, 26.45 * k)];
            [p addCurveToPoint:CGPointMake(29.72 * k, 20.87 * k) controlPoint1:CGPointMake(36.03 * k, 19.09 * k) controlPoint2:CGPointMake(34.15 * k, 18.23 * k)];
            [p closePath];
            [p moveToPoint:CGPointMake(61.47 * k, 23.28 * k)];
            [p addCurveToPoint:CGPointMake(59.26 * k, 34.25 * k) controlPoint1:CGPointMake(60.27 * k, 26.89 * k) controlPoint2:CGPointMake(59.79 * k, 30.44 * k)];
            [p addCurveToPoint:CGPointMake(58.59 * k, 38.62 * k) controlPoint1:CGPointMake(59.02 * k, 35.69 * k) controlPoint2:CGPointMake(58.83 * k, 37.13 * k)];
            [p addCurveToPoint:CGPointMake(58.11 * k, 46.85 * k) controlPoint1:CGPointMake(58.11 * k, 42.52 * k) controlPoint2:CGPointMake(58.11 * k, 42.52 * k)];
            [p addCurveToPoint:CGPointMake(63.64 * k, 50.60 * k) controlPoint1:CGPointMake(60.99 * k, 50.22 * k) controlPoint2:CGPointMake(60.99 * k, 50.22 * k)];
            [p addCurveToPoint:CGPointMake(69.17 * k, 47.81 * k) controlPoint1:CGPointMake(66.28 * k, 50.22 * k) controlPoint2:CGPointMake(66.28 * k, 50.22 * k)];
            [p addCurveToPoint:CGPointMake(71.09 * k, 37.71 * k) controlPoint1:CGPointMake(69.94 * k, 44.44 * k) controlPoint2:CGPointMake(70.57 * k, 41.12 * k)];
            [p addCurveToPoint:CGPointMake(71.96 * k, 32.95 * k) controlPoint1:CGPointMake(71.38 * k, 36.12 * k) controlPoint2:CGPointMake(71.67 * k, 34.53 * k)];
            [p addCurveToPoint:CGPointMake(70.61 * k, 22.80 * k) controlPoint1:CGPointMake(72.97 * k, 26.31 * k) controlPoint2:CGPointMake(72.97 * k, 26.31 * k)];
            [p addCurveToPoint:CGPointMake(61.47 * k, 23.28 * k) controlPoint1:CGPointMake(66.86 * k, 20.54 * k) controlPoint2:CGPointMake(65.03 * k, 20.92 * k)];
            [p closePath];
            [p moveToPoint:CGPointMake(75.90 * k, 30.49 * k)];
            [p addCurveToPoint:CGPointMake(74.56 * k, 37.18 * k) controlPoint1:CGPointMake(75.38 * k, 32.71 * k) controlPoint2:CGPointMake(74.94 * k, 34.92 * k)];
            [p addCurveToPoint:CGPointMake(73.98 * k, 40.84 * k) controlPoint1:CGPointMake(74.37 * k, 38.38 * k) controlPoint2:CGPointMake(74.17 * k, 39.59 * k)];
            [p addCurveToPoint:CGPointMake(73.50 * k, 50.70 * k) controlPoint1:CGPointMake(73.55 * k, 44.20 * k) controlPoint2:CGPointMake(73.26 * k, 47.33 * k)];
            [p addCurveToPoint:CGPointMake(75.42 * k, 52.62 * k) controlPoint1:CGPointMake(74.13 * k, 51.32 * k) controlPoint2:CGPointMake(74.75 * k, 51.95 * k)];
            [p addCurveToPoint:CGPointMake(80.23 * k, 52.62 * k) controlPoint1:CGPointMake(77.01 * k, 52.62 * k) controlPoint2:CGPointMake(78.60 * k, 52.62 * k)];
            [p addCurveToPoint:CGPointMake(85.24 * k, 34.39 * k) controlPoint1:CGPointMake(84.85 * k, 48.00 * k) controlPoint2:CGPointMake(84.85 * k, 40.69 * k)];
            [p addCurveToPoint:CGPointMake(83.12 * k, 29.53 * k) controlPoint1:CGPointMake(85.05 * k, 31.94 * k) controlPoint2:CGPointMake(85.05 * k, 31.94 * k)];
            [p addCurveToPoint:CGPointMake(75.90 * k, 30.49 * k) controlPoint1:CGPointMake(80.28 * k, 28.14 * k) controlPoint2:CGPointMake(78.21 * k, 28.76 * k)];
            [p closePath];
            [p moveToPoint:CGPointMake(20.78 * k, 38.72 * k)];
            [p addCurveToPoint:CGPointMake(14.33 * k, 53.58 * k) controlPoint1:CGPointMake(14.33 * k, 48.00 * k) controlPoint2:CGPointMake(14.33 * k, 48.00 * k)];
            [p addCurveToPoint:CGPointMake(19.67 * k, 61.18 * k) controlPoint1:CGPointMake(15.97 * k, 56.90 * k) controlPoint2:CGPointMake(17.17 * k, 58.59 * k)];
            [p addCurveToPoint:CGPointMake(21.59 * k, 63.16 * k) controlPoint1:CGPointMake(20.29 * k, 61.81 * k) controlPoint2:CGPointMake(20.92 * k, 62.48 * k)];
            [p addCurveToPoint:CGPointMake(23.47 * k, 65.13 * k) controlPoint1:CGPointMake(22.22 * k, 63.83 * k) controlPoint2:CGPointMake(22.84 * k, 64.46 * k)];
            [p addCurveToPoint:CGPointMake(32.13 * k, 84.37 * k) controlPoint1:CGPointMake(29.53 * k, 71.67 * k) controlPoint2:CGPointMake(31.60 * k, 75.28 * k)];
            [p addCurveToPoint:CGPointMake(46.70 * k, 84.42 * k) controlPoint1:CGPointMake(36.99 * k, 84.37 * k) controlPoint2:CGPointMake(41.85 * k, 84.37 * k)];
            [p addCurveToPoint:CGPointMake(51.66 * k, 84.42 * k) controlPoint1:CGPointMake(48.34 * k, 84.42 * k) controlPoint2:CGPointMake(50.02 * k, 84.42 * k)];
            [p addCurveToPoint:CGPointMake(58.78 * k, 84.42 * k) controlPoint1:CGPointMake(54.02 * k, 84.42 * k) controlPoint2:CGPointMake(56.37 * k, 84.42 * k)];
            [p addCurveToPoint:CGPointMake(63.11 * k, 84.42 * k) controlPoint1:CGPointMake(60.17 * k, 84.42 * k) controlPoint2:CGPointMake(61.62 * k, 84.42 * k)];
            [p addCurveToPoint:CGPointMake(66.76 * k, 83.89 * k) controlPoint1:CGPointMake(66.28 * k, 84.37 * k) controlPoint2:CGPointMake(66.28 * k, 84.37 * k)];
            [p addCurveToPoint:CGPointMake(66.76 * k, 79.37 * k) controlPoint1:CGPointMake(66.76 * k, 82.40 * k) controlPoint2:CGPointMake(66.76 * k, 80.91 * k)];
            [p addCurveToPoint:CGPointMake(71.58 * k, 68.98 * k) controlPoint1:CGPointMake(66.96 * k, 74.56 * k) controlPoint2:CGPointMake(68.06 * k, 72.39 * k)];
            [p addCurveToPoint:CGPointMake(77.83 * k, 56.95 * k) controlPoint1:CGPointMake(75.09 * k, 65.08 * k) controlPoint2:CGPointMake(77.25 * k, 62.34 * k)];
            [p addCurveToPoint:CGPointMake(75.52 * k, 56.37 * k) controlPoint1:CGPointMake(77.44 * k, 56.86 * k) controlPoint2:CGPointMake(77.44 * k, 56.86 * k)];
            [p addCurveToPoint:CGPointMake(71.09 * k, 53.58 * k) controlPoint1:CGPointMake(73.02 * k, 55.51 * k) controlPoint2:CGPointMake(73.02 * k, 55.51 * k)];
            [p addCurveToPoint:CGPointMake(65.80 * k, 54.06 * k) controlPoint1:CGPointMake(67.25 * k, 53.58 * k) controlPoint2:CGPointMake(67.25 * k, 53.58 * k)];
            [p addCurveToPoint:CGPointMake(57.62 * k, 52.14 * k) controlPoint1:CGPointMake(61.47 * k, 54.06 * k) controlPoint2:CGPointMake(61.47 * k, 54.06 * k)];
            [p addCurveToPoint:CGPointMake(56.66 * k, 51.18 * k) controlPoint1:CGPointMake(57.48 * k, 52.00 * k) controlPoint2:CGPointMake(57.48 * k, 52.00 * k)];
            [p addCurveToPoint:CGPointMake(54.26 * k, 51.18 * k) controlPoint1:CGPointMake(55.84 * k, 51.18 * k) controlPoint2:CGPointMake(55.08 * k, 51.18 * k)];
            [p addCurveToPoint:CGPointMake(52.33 * k, 54.06 * k) controlPoint1:CGPointMake(53.63 * k, 52.14 * k) controlPoint2:CGPointMake(53.01 * k, 53.10 * k)];
            [p addCurveToPoint:CGPointMake(31.65 * k, 54.06 * k) controlPoint1:CGPointMake(45.41 * k, 57.53 * k) controlPoint2:CGPointMake(38.86 * k, 55.89 * k)];
            [p addCurveToPoint:CGPointMake(29.72 * k, 53.58 * k) controlPoint1:CGPointMake(31.02 * k, 53.92 * k) controlPoint2:CGPointMake(30.40 * k, 53.73 * k)];
            [p addCurveToPoint:CGPointMake(30.69 * k, 50.70 * k) controlPoint1:CGPointMake(30.06 * k, 52.62 * k) controlPoint2:CGPointMake(30.35 * k, 51.66 * k)];
            [p addCurveToPoint:CGPointMake(38.57 * k, 51.95 * k) controlPoint1:CGPointMake(35.02 * k, 51.18 * k) controlPoint2:CGPointMake(35.02 * k, 51.18 * k)];
            [p addCurveToPoint:CGPointMake(49.45 * k, 51.18 * k) controlPoint1:CGPointMake(45.89 * k, 53.30 * k) controlPoint2:CGPointMake(45.89 * k, 53.30 * k)];
            [p addCurveToPoint:CGPointMake(50.89 * k, 45.41 * k) controlPoint1:CGPointMake(50.89 * k, 49.25 * k) controlPoint2:CGPointMake(50.89 * k, 49.25 * k)];
            [p addCurveToPoint:CGPointMake(38.05 * k, 39.97 * k) controlPoint1:CGPointMake(47.04 * k, 42.18 * k) controlPoint2:CGPointMake(42.81 * k, 41.27 * k)];
            [p addCurveToPoint:CGPointMake(35.30 * k, 39.15 * k) controlPoint1:CGPointMake(37.13 * k, 39.68 * k) controlPoint2:CGPointMake(36.22 * k, 39.44 * k)];
            [p addCurveToPoint:CGPointMake(20.78 * k, 38.72 * k) controlPoint1:CGPointMake(24.00 * k, 35.98 * k) controlPoint2:CGPointMake(24.00 * k, 35.98 * k)];
            [p closePath];
            break;

        case kEye:
            // Y eye — traced from the user's image (89 pts, 4 subpaths).
            [p moveToPoint:CGPointMake(83.04 * k, 43.51 * k)];
            [p addCurveToPoint:CGPointMake(90.00 * k, 51.08 * k) controlPoint1:CGPointMake(88.45 * k, 48.49 * k) controlPoint2:CGPointMake(88.45 * k, 48.49 * k)];
            [p addCurveToPoint:CGPointMake(73.65 * k, 66.81 * k) controlPoint1:CGPointMake(88.42 * k, 57.46 * k) controlPoint2:CGPointMake(78.83 * k, 63.49 * k)];
            [p addCurveToPoint:CGPointMake(39.37 * k, 72.34 * k) controlPoint1:CGPointMake(62.64 * k, 73.00 * k) controlPoint2:CGPointMake(51.78 * k, 74.77 * k)];
            [p addCurveToPoint:CGPointMake(15.41 * k, 58.04 * k) controlPoint1:CGPointMake(29.94 * k, 69.63 * k) controlPoint2:CGPointMake(22.44 * k, 64.80 * k)];
            [p addCurveToPoint:CGPointMake(13.90 * k, 56.65 * k) controlPoint1:CGPointMake(14.91 * k, 57.57 * k) controlPoint2:CGPointMake(14.44 * k, 57.11 * k)];
            [p addCurveToPoint:CGPointMake(10.00 * k, 52.63 * k) controlPoint1:CGPointMake(12.59 * k, 55.33 * k) controlPoint2:CGPointMake(11.28 * k, 53.98 * k)];
            [p addCurveToPoint:CGPointMake(13.48 * k, 46.83 * k) controlPoint1:CGPointMake(10.00 * k, 49.77 * k) controlPoint2:CGPointMake(11.51 * k, 48.88 * k)];
            [p addCurveToPoint:CGPointMake(15.72 * k, 44.51 * k) controlPoint1:CGPointMake(14.21 * k, 46.06 * k) controlPoint2:CGPointMake(14.95 * k, 45.32 * k)];
            [p addCurveToPoint:CGPointMake(83.04 * k, 43.51 * k) controlPoint1:CGPointMake(35.82 * k, 25.23 * k) controlPoint2:CGPointMake(62.25 * k, 25.34 * k)];
            [p closePath];
            [p moveToPoint:CGPointMake(16.26 * k, 48.49 * k)];
            [p addCurveToPoint:CGPointMake(14.64 * k, 52.63 * k) controlPoint1:CGPointMake(15.02 * k, 49.92 * k) controlPoint2:CGPointMake(15.02 * k, 49.92 * k)];
            [p addCurveToPoint:CGPointMake(45.17 * k, 70.02 * k) controlPoint1:CGPointMake(22.60 * k, 61.71 * k) controlPoint2:CGPointMake(33.23 * k, 68.05 * k)];
            [p addCurveToPoint:CGPointMake(79.18 * k, 58.43 * k) controlPoint1:CGPointMake(58.15 * k, 70.71 * k) controlPoint2:CGPointMake(69.25 * k, 67.08 * k)];
            [p addCurveToPoint:CGPointMake(85.36 * k, 52.63 * k) controlPoint1:CGPointMake(81.27 * k, 56.53 * k) controlPoint2:CGPointMake(83.35 * k, 54.64 * k)];
            [p addCurveToPoint:CGPointMake(81.88 * k, 46.83 * k) controlPoint1:CGPointMake(85.36 * k, 49.73 * k) controlPoint2:CGPointMake(83.89 * k, 48.88 * k)];
            [p addCurveToPoint:CGPointMake(16.26 * k, 48.49 * k) controlPoint1:CGPointMake(60.55 * k, 27.51 * k) controlPoint2:CGPointMake(37.01 * k, 29.90 * k)];
            [p closePath];
            [p moveToPoint:CGPointMake(55.99 * k, 39.50 * k)];
            [p addCurveToPoint:CGPointMake(63.33 * k, 49.93 * k) controlPoint1:CGPointMake(59.89 * k, 42.43 * k) controlPoint2:CGPointMake(62.33 * k, 44.99 * k)];
            [p addCurveToPoint:CGPointMake(58.43 * k, 61.84 * k) controlPoint1:CGPointMake(63.33 * k, 55.11 * k) controlPoint2:CGPointMake(62.14 * k, 58.05 * k)];
            [p addCurveToPoint:CGPointMake(47.10 * k, 64.62 * k) controlPoint1:CGPointMake(54.87 * k, 64.50 * k) controlPoint2:CGPointMake(51.51 * k, 64.97 * k)];
            [p addCurveToPoint:CGPointMake(37.83 * k, 57.20 * k) controlPoint1:CGPointMake(42.73 * k, 63.27 * k) controlPoint2:CGPointMake(40.11 * k, 61.14 * k)];
            [p addCurveToPoint:CGPointMake(37.83 * k, 45.68 * k) controlPoint1:CGPointMake(36.20 * k, 53.29 * k) controlPoint2:CGPointMake(36.36 * k, 49.58 * k)];
            [p addCurveToPoint:CGPointMake(55.99 * k, 39.50 * k) controlPoint1:CGPointMake(42.58 * k, 39.34 * k) controlPoint2:CGPointMake(48.14 * k, 36.41 * k)];
            [p closePath];
            [p moveToPoint:CGPointMake(42.54 * k, 44.83 * k)];
            [p addCurveToPoint:CGPointMake(40.14 * k, 53.80 * k) controlPoint1:CGPointMake(40.26 * k, 47.81 * k) controlPoint2:CGPointMake(39.87 * k, 50.16 * k)];
            [p addCurveToPoint:CGPointMake(47.10 * k, 61.14 * k) controlPoint1:CGPointMake(41.81 * k, 57.55 * k) controlPoint2:CGPointMake(43.28 * k, 59.59 * k)];
            [p addCurveToPoint:CGPointMake(55.99 * k, 59.59 * k) controlPoint1:CGPointMake(50.81 * k, 61.33 * k) controlPoint2:CGPointMake(52.51 * k, 61.14 * k)];
            [p addCurveToPoint:CGPointMake(59.86 * k, 53.41 * k) controlPoint1:CGPointMake(58.12 * k, 57.55 * k) controlPoint2:CGPointMake(58.77 * k, 56.27 * k)];
            [p addCurveToPoint:CGPointMake(56.80 * k, 44.17 * k) controlPoint1:CGPointMake(59.86 * k, 49.35 * k) controlPoint2:CGPointMake(59.70 * k, 47.07 * k)];
            [p addCurveToPoint:CGPointMake(42.54 * k, 44.83 * k) controlPoint1:CGPointMake(52.16 * k, 40.73 * k) controlPoint2:CGPointMake(46.75 * k, 40.62 * k)];
            [p closePath];
            break;

        case kHand:
            // B hand — traced from the user's image (328 pts, 2 subpaths).
            [p moveToPoint:CGPointMake(49.70 * k, 10.94 * k)];
            [p addCurveToPoint:CGPointMake(55.20 * k, 15.06 * k) controlPoint1:CGPointMake(53.37 * k, 12.77 * k) controlPoint2:CGPointMake(53.37 * k, 12.77 * k)];
            [p addCurveToPoint:CGPointMake(55.66 * k, 17.35 * k) controlPoint1:CGPointMake(55.29 * k, 15.43 * k) controlPoint2:CGPointMake(55.29 * k, 15.43 * k)];
            [p addCurveToPoint:CGPointMake(58.86 * k, 16.89 * k) controlPoint1:CGPointMake(56.20 * k, 17.26 * k) controlPoint2:CGPointMake(56.20 * k, 17.26 * k)];
            [p addCurveToPoint:CGPointMake(66.65 * k, 18.72 * k) controlPoint1:CGPointMake(62.98 * k, 16.89 * k) controlPoint2:CGPointMake(62.98 * k, 16.89 * k)];
            [p addCurveToPoint:CGPointMake(69.48 * k, 30.45 * k) controlPoint1:CGPointMake(69.67 * k, 22.48 * k) controlPoint2:CGPointMake(69.48 * k, 25.78 * k)];
            [p addCurveToPoint:CGPointMake(69.48 * k, 34.11 * k) controlPoint1:CGPointMake(69.48 * k, 31.04 * k) controlPoint2:CGPointMake(69.48 * k, 31.04 * k)];
            [p addCurveToPoint:CGPointMake(69.44 * k, 37.91 * k) controlPoint1:CGPointMake(69.48 * k, 34.75 * k) controlPoint2:CGPointMake(69.48 * k, 34.75 * k)];
            [p addCurveToPoint:CGPointMake(69.44 * k, 41.80 * k) controlPoint1:CGPointMake(69.44 * k, 39.19 * k) controlPoint2:CGPointMake(69.44 * k, 40.48 * k)];
            [p addCurveToPoint:CGPointMake(69.39 * k, 51.24 * k) controlPoint1:CGPointMake(69.44 * k, 44.92 * k) controlPoint2:CGPointMake(69.39 * k, 48.08 * k)];
            [p addCurveToPoint:CGPointMake(77.64 * k, 43.91 * k) controlPoint1:CGPointMake(73.38 * k, 49.91 * k) controlPoint2:CGPointMake(74.98 * k, 47.07 * k)];
            [p addCurveToPoint:CGPointMake(84.50 * k, 42.08 * k) controlPoint1:CGPointMake(80.84 * k, 42.08 * k) controlPoint2:CGPointMake(80.84 * k, 42.08 * k)];
            [p addCurveToPoint:CGPointMake(90.00 * k, 47.12 * k) controlPoint1:CGPointMake(87.12 * k, 43.41 * k) controlPoint2:CGPointMake(88.63 * k, 44.41 * k)];
            [p addCurveToPoint:CGPointMake(85.24 * k, 58.98 * k) controlPoint1:CGPointMake(90.00 * k, 52.29 * k) controlPoint2:CGPointMake(88.21 * k, 54.99 * k)];
            [p addCurveToPoint:CGPointMake(78.73 * k, 67.77 * k) controlPoint1:CGPointMake(83.04 * k, 61.86 * k) controlPoint2:CGPointMake(80.89 * k, 64.79 * k)];
            [p addCurveToPoint:CGPointMake(77.27 * k, 69.78 * k) controlPoint1:CGPointMake(78.28 * k, 68.41 * k) controlPoint2:CGPointMake(77.77 * k, 69.10 * k)];
            [p addCurveToPoint:CGPointMake(74.25 * k, 74.04 * k) controlPoint1:CGPointMake(76.26 * k, 71.20 * k) controlPoint2:CGPointMake(75.25 * k, 72.62 * k)];
            [p addCurveToPoint:CGPointMake(57.95 * k, 88.79 * k) controlPoint1:CGPointMake(65.46 * k, 86.27 * k) controlPoint2:CGPointMake(65.46 * k, 86.27 * k)];
            [p addCurveToPoint:CGPointMake(47.23 * k, 88.97 * k) controlPoint1:CGPointMake(54.37 * k, 89.06 * k) controlPoint2:CGPointMake(50.80 * k, 89.02 * k)];
            [p addCurveToPoint:CGPointMake(44.30 * k, 89.02 * k) controlPoint1:CGPointMake(46.77 * k, 88.97 * k) controlPoint2:CGPointMake(46.77 * k, 88.97 * k)];
            [p addCurveToPoint:CGPointMake(41.46 * k, 89.02 * k) controlPoint1:CGPointMake(43.38 * k, 89.02 * k) controlPoint2:CGPointMake(42.42 * k, 89.02 * k)];
            [p addCurveToPoint:CGPointMake(38.90 * k, 89.02 * k) controlPoint1:CGPointMake(41.05 * k, 89.02 * k) controlPoint2:CGPointMake(41.05 * k, 89.02 * k)];
            [p addCurveToPoint:CGPointMake(27.72 * k, 84.21 * k) controlPoint1:CGPointMake(34.22 * k, 88.60 * k) controlPoint2:CGPointMake(31.52 * k, 87.05 * k)];
            [p addCurveToPoint:CGPointMake(22.82 * k, 75.51 * k) controlPoint1:CGPointMake(25.66 * k, 81.46 * k) controlPoint2:CGPointMake(24.20 * k, 78.62 * k)];
            [p addCurveToPoint:CGPointMake(21.63 * k, 72.80 * k) controlPoint1:CGPointMake(22.64 * k, 75.05 * k) controlPoint2:CGPointMake(22.64 * k, 75.05 * k)];
            [p addCurveToPoint:CGPointMake(20.39 * k, 70.01 * k) controlPoint1:CGPointMake(21.22 * k, 71.89 * k) controlPoint2:CGPointMake(20.81 * k, 70.97 * k)];
            [p addCurveToPoint:CGPointMake(19.16 * k, 67.22 * k) controlPoint1:CGPointMake(19.98 * k, 69.10 * k) controlPoint2:CGPointMake(19.57 * k, 68.18 * k)];
            [p addCurveToPoint:CGPointMake(16.64 * k, 61.49 * k) controlPoint1:CGPointMake(18.33 * k, 65.29 * k) controlPoint2:CGPointMake(17.46 * k, 63.42 * k)];
            [p addCurveToPoint:CGPointMake(13.94 * k, 55.45 * k) controlPoint1:CGPointMake(15.77 * k, 59.48 * k) controlPoint2:CGPointMake(14.85 * k, 57.46 * k)];
            [p addCurveToPoint:CGPointMake(12.52 * k, 52.43 * k) controlPoint1:CGPointMake(13.48 * k, 54.49 * k) controlPoint2:CGPointMake(12.98 * k, 53.48 * k)];
            [p addCurveToPoint:CGPointMake(11.24 * k, 49.73 * k) controlPoint1:CGPointMake(12.11 * k, 51.56 * k) controlPoint2:CGPointMake(11.69 * k, 50.64 * k)];
            [p addCurveToPoint:CGPointMake(10.32 * k, 42.08 * k) controlPoint1:CGPointMake(10.27 * k, 46.93 * k) controlPoint2:CGPointMake(10.00 * k, 45.01 * k)];
            [p addCurveToPoint:CGPointMake(14.90 * k, 37.50 * k) controlPoint1:CGPointMake(12.15 * k, 39.33 * k) controlPoint2:CGPointMake(12.15 * k, 39.33 * k)];
            [p addCurveToPoint:CGPointMake(23.14 * k, 39.79 * k) controlPoint1:CGPointMake(18.88 * k, 37.09 * k) controlPoint2:CGPointMake(19.75 * k, 37.36 * k)];
            [p addCurveToPoint:CGPointMake(23.60 * k, 40.70 * k) controlPoint1:CGPointMake(23.23 * k, 39.93 * k) controlPoint2:CGPointMake(23.23 * k, 39.93 * k)];
            [p addCurveToPoint:CGPointMake(25.89 * k, 41.16 * k) controlPoint1:CGPointMake(24.33 * k, 40.84 * k) controlPoint2:CGPointMake(25.11 * k, 41.02 * k)];
            [p addCurveToPoint:CGPointMake(25.80 * k, 37.18 * k) controlPoint1:CGPointMake(25.84 * k, 39.83 * k) controlPoint2:CGPointMake(25.84 * k, 38.55 * k)];
            [p addCurveToPoint:CGPointMake(25.75 * k, 32.00 * k) controlPoint1:CGPointMake(25.80 * k, 35.44 * k) controlPoint2:CGPointMake(25.75 * k, 33.74 * k)];
            [p addCurveToPoint:CGPointMake(25.71 * k, 29.39 * k) controlPoint1:CGPointMake(25.71 * k, 31.13 * k) controlPoint2:CGPointMake(25.71 * k, 30.26 * k)];
            [p addCurveToPoint:CGPointMake(28.18 * k, 18.72 * k) controlPoint1:CGPointMake(25.66 * k, 24.86 * k) controlPoint2:CGPointMake(25.71 * k, 22.66 * k)];
            [p addCurveToPoint:CGPointMake(39.17 * k, 17.35 * k) controlPoint1:CGPointMake(32.35 * k, 16.66 * k) controlPoint2:CGPointMake(34.64 * k, 16.71 * k)];
            [p addCurveToPoint:CGPointMake(40.09 * k, 14.60 * k) controlPoint1:CGPointMake(39.49 * k, 16.43 * k) controlPoint2:CGPointMake(39.77 * k, 15.52 * k)];
            [p addCurveToPoint:CGPointMake(49.70 * k, 10.94 * k) controlPoint1:CGPointMake(43.52 * k, 11.17 * k) controlPoint2:CGPointMake(44.71 * k, 10.94 * k)];
            [p closePath];
            [p moveToPoint:CGPointMake(44.21 * k, 15.52 * k)];
            [p addCurveToPoint:CGPointMake(42.60 * k, 24.59 * k) controlPoint1:CGPointMake(42.33 * k, 18.63 * k) controlPoint2:CGPointMake(42.65 * k, 20.97 * k)];
            [p addCurveToPoint:CGPointMake(42.56 * k, 28.71 * k) controlPoint1:CGPointMake(42.60 * k, 25.96 * k) controlPoint2:CGPointMake(42.60 * k, 27.29 * k)];
            [p addCurveToPoint:CGPointMake(42.56 * k, 32.97 * k) controlPoint1:CGPointMake(42.56 * k, 30.08 * k) controlPoint2:CGPointMake(42.56 * k, 31.50 * k)];
            [p addCurveToPoint:CGPointMake(42.47 * k, 41.35 * k) controlPoint1:CGPointMake(42.51 * k, 35.76 * k) controlPoint2:CGPointMake(42.51 * k, 38.55 * k)];
            [p addCurveToPoint:CGPointMake(42.47 * k, 45.15 * k) controlPoint1:CGPointMake(42.47 * k, 41.99 * k) controlPoint2:CGPointMake(42.47 * k, 41.99 * k)];
            [p addCurveToPoint:CGPointMake(41.92 * k, 49.40 * k) controlPoint1:CGPointMake(42.38 * k, 48.03 * k) controlPoint2:CGPointMake(42.38 * k, 48.03 * k)];
            [p addCurveToPoint:CGPointMake(39.63 * k, 49.40 * k) controlPoint1:CGPointMake(41.14 * k, 49.40 * k) controlPoint2:CGPointMake(40.41 * k, 49.40 * k)];
            [p addCurveToPoint:CGPointMake(39.08 * k, 43.59 * k) controlPoint1:CGPointMake(38.57 * k, 48.35 * k) controlPoint2:CGPointMake(39.08 * k, 44.83 * k)];
            [p addCurveToPoint:CGPointMake(39.03 * k, 40.25 * k) controlPoint1:CGPointMake(39.08 * k, 42.49 * k) controlPoint2:CGPointMake(39.03 * k, 41.35 * k)];
            [p addCurveToPoint:CGPointMake(38.99 * k, 33.19 * k) controlPoint1:CGPointMake(39.03 * k, 37.86 * k) controlPoint2:CGPointMake(38.99 * k, 35.53 * k)];
            [p addCurveToPoint:CGPointMake(38.94 * k, 29.85 * k) controlPoint1:CGPointMake(38.94 * k, 32.10 * k) controlPoint2:CGPointMake(38.94 * k, 31.00 * k)];
            [p addCurveToPoint:CGPointMake(38.90 * k, 26.74 * k) controlPoint1:CGPointMake(38.94 * k, 29.35 * k) controlPoint2:CGPointMake(38.94 * k, 29.35 * k)];
            [p addCurveToPoint:CGPointMake(37.34 * k, 21.93 * k) controlPoint1:CGPointMake(38.71 * k, 24.22 * k) controlPoint2:CGPointMake(38.71 * k, 24.22 * k)];
            [p addCurveToPoint:CGPointMake(31.84 * k, 21.01 * k) controlPoint1:CGPointMake(35.05 * k, 20.56 * k) controlPoint2:CGPointMake(35.05 * k, 20.56 * k)];
            [p addCurveToPoint:CGPointMake(29.23 * k, 30.22 * k) controlPoint1:CGPointMake(28.73 * k, 24.13 * k) controlPoint2:CGPointMake(29.23 * k, 25.87 * k)];
            [p addCurveToPoint:CGPointMake(29.19 * k, 34.43 * k) controlPoint1:CGPointMake(29.23 * k, 31.64 * k) controlPoint2:CGPointMake(29.19 * k, 33.01 * k)];
            [p addCurveToPoint:CGPointMake(29.19 * k, 38.78 * k) controlPoint1:CGPointMake(29.19 * k, 35.85 * k) controlPoint2:CGPointMake(29.19 * k, 37.32 * k)];
            [p addCurveToPoint:CGPointMake(29.14 * k, 43.18 * k) controlPoint1:CGPointMake(29.19 * k, 40.25 * k) controlPoint2:CGPointMake(29.14 * k, 41.71 * k)];
            [p addCurveToPoint:CGPointMake(29.10 * k, 53.98 * k) controlPoint1:CGPointMake(29.14 * k, 46.79 * k) controlPoint2:CGPointMake(29.10 * k, 50.37 * k)];
            [p addCurveToPoint:CGPointMake(26.35 * k, 53.98 * k) controlPoint1:CGPointMake(28.18 * k, 53.98 * k) controlPoint2:CGPointMake(27.26 * k, 53.98 * k)];
            [p addCurveToPoint:CGPointMake(25.43 * k, 52.11 * k) controlPoint1:CGPointMake(26.03 * k, 53.34 * k) controlPoint2:CGPointMake(25.75 * k, 52.75 * k)];
            [p addCurveToPoint:CGPointMake(24.20 * k, 49.59 * k) controlPoint1:CGPointMake(25.02 * k, 51.28 * k) controlPoint2:CGPointMake(24.61 * k, 50.46 * k)];
            [p addCurveToPoint:CGPointMake(23.01 * k, 47.16 * k) controlPoint1:CGPointMake(23.78 * k, 48.81 * k) controlPoint2:CGPointMake(23.42 * k, 47.99 * k)];
            [p addCurveToPoint:CGPointMake(18.56 * k, 41.16 * k) controlPoint1:CGPointMake(20.30 * k, 42.03 * k) controlPoint2:CGPointMake(20.30 * k, 42.03 * k)];
            [p addCurveToPoint:CGPointMake(15.82 * k, 41.16 * k) controlPoint1:CGPointMake(17.65 * k, 41.16 * k) controlPoint2:CGPointMake(16.73 * k, 41.16 * k)];
            [p addCurveToPoint:CGPointMake(13.98 * k, 42.99 * k) controlPoint1:CGPointMake(15.22 * k, 41.76 * k) controlPoint2:CGPointMake(14.63 * k, 42.35 * k)];
            [p addCurveToPoint:CGPointMake(16.04 * k, 50.37 * k) controlPoint1:CGPointMake(13.98 * k, 46.11 * k) controlPoint2:CGPointMake(14.72 * k, 47.53 * k)];
            [p addCurveToPoint:CGPointMake(23.74 * k, 67.63 * k) controlPoint1:CGPointMake(18.75 * k, 56.04 * k) controlPoint2:CGPointMake(21.27 * k, 61.81 * k)];
            [p addCurveToPoint:CGPointMake(33.67 * k, 83.75 * k) controlPoint1:CGPointMake(29.28 * k, 80.59 * k) controlPoint2:CGPointMake(29.28 * k, 80.59 * k)];
            [p addCurveToPoint:CGPointMake(46.91 * k, 85.31 * k) controlPoint1:CGPointMake(38.21 * k, 85.26 * k) controlPoint2:CGPointMake(42.19 * k, 85.31 * k)];
            [p addCurveToPoint:CGPointMake(49.38 * k, 85.31 * k) controlPoint1:CGPointMake(47.32 * k, 85.31 * k) controlPoint2:CGPointMake(47.32 * k, 85.31 * k)];
            [p addCurveToPoint:CGPointMake(62.57 * k, 82.33 * k) controlPoint1:CGPointMake(58.63 * k, 85.31 * k) controlPoint2:CGPointMake(58.63 * k, 85.31 * k)];
            [p addCurveToPoint:CGPointMake(73.97 * k, 67.72 * k) controlPoint1:CGPointMake(66.92 * k, 77.93 * k) controlPoint2:CGPointMake(70.35 * k, 72.76 * k)];
            [p addCurveToPoint:CGPointMake(76.95 * k, 63.60 * k) controlPoint1:CGPointMake(74.98 * k, 66.35 * k) controlPoint2:CGPointMake(75.94 * k, 64.97 * k)];
            [p addCurveToPoint:CGPointMake(78.41 * k, 61.54 * k) controlPoint1:CGPointMake(77.18 * k, 63.28 * k) controlPoint2:CGPointMake(77.18 * k, 63.28 * k)];
            [p addCurveToPoint:CGPointMake(81.62 * k, 57.24 * k) controlPoint1:CGPointMake(79.47 * k, 60.12 * k) controlPoint2:CGPointMake(80.52 * k, 58.65 * k)];
            [p addCurveToPoint:CGPointMake(83.22 * k, 55.04 * k) controlPoint1:CGPointMake(82.17 * k, 56.50 * k) controlPoint2:CGPointMake(82.67 * k, 55.77 * k)];
            [p addCurveToPoint:CGPointMake(84.73 * k, 53.07 * k) controlPoint1:CGPointMake(83.73 * k, 54.40 * k) controlPoint2:CGPointMake(84.23 * k, 53.76 * k)];
            [p addCurveToPoint:CGPointMake(86.34 * k, 48.03 * k) controlPoint1:CGPointMake(85.88 * k, 51.24 * k) controlPoint2:CGPointMake(85.88 * k, 51.24 * k)];
            [p addCurveToPoint:CGPointMake(84.50 * k, 46.20 * k) controlPoint1:CGPointMake(85.74 * k, 47.44 * k) controlPoint2:CGPointMake(85.15 * k, 46.84 * k)];
            [p addCurveToPoint:CGPointMake(81.30 * k, 46.20 * k) controlPoint1:CGPointMake(83.45 * k, 46.20 * k) controlPoint2:CGPointMake(82.40 * k, 46.20 * k)];
            [p addCurveToPoint:CGPointMake(79.01 * k, 48.49 * k) controlPoint1:CGPointMake(80.52 * k, 46.98 * k) controlPoint2:CGPointMake(79.79 * k, 47.71 * k)];
            [p addCurveToPoint:CGPointMake(75.80 * k, 51.69 * k) controlPoint1:CGPointMake(77.96 * k, 49.54 * k) controlPoint2:CGPointMake(76.90 * k, 50.60 * k)];
            [p addCurveToPoint:CGPointMake(70.68 * k, 57.60 * k) controlPoint1:CGPointMake(74.06 * k, 53.66 * k) controlPoint2:CGPointMake(72.37 * k, 55.63 * k)];
            [p addCurveToPoint:CGPointMake(67.10 * k, 59.94 * k) controlPoint1:CGPointMake(68.94 * k, 59.48 * k) controlPoint2:CGPointMake(68.94 * k, 59.48 * k)];
            [p addCurveToPoint:CGPointMake(65.73 * k, 59.02 * k) controlPoint1:CGPointMake(66.87 * k, 59.80 * k) controlPoint2:CGPointMake(66.87 * k, 59.80 * k)];
            [p addCurveToPoint:CGPointMake(65.55 * k, 51.28 * k) controlPoint1:CGPointMake(65.59 * k, 56.46 * k) controlPoint2:CGPointMake(65.55 * k, 53.89 * k)];
            [p addCurveToPoint:CGPointMake(65.55 * k, 48.95 * k) controlPoint1:CGPointMake(65.55 * k, 50.50 * k) controlPoint2:CGPointMake(65.55 * k, 49.73 * k)];
            [p addCurveToPoint:CGPointMake(65.50 * k, 41.48 * k) controlPoint1:CGPointMake(65.50 * k, 46.47 * k) controlPoint2:CGPointMake(65.50 * k, 43.96 * k)];
            [p addCurveToPoint:CGPointMake(65.46 * k, 31.68 * k) controlPoint1:CGPointMake(65.50 * k, 38.19 * k) controlPoint2:CGPointMake(65.50 * k, 34.93 * k)];
            [p addCurveToPoint:CGPointMake(65.46 * k, 27.24 * k) controlPoint1:CGPointMake(65.46 * k, 30.22 * k) controlPoint2:CGPointMake(65.46 * k, 28.75 * k)];
            [p addCurveToPoint:CGPointMake(63.90 * k, 21.47 * k) controlPoint1:CGPointMake(65.27 * k, 23.76 * k) controlPoint2:CGPointMake(65.27 * k, 23.76 * k)];
            [p addCurveToPoint:CGPointMake(58.86 * k, 21.01 * k) controlPoint1:CGPointMake(62.07 * k, 20.56 * k) controlPoint2:CGPointMake(62.07 * k, 20.56 * k)];
            [p addCurveToPoint:CGPointMake(55.98 * k, 29.71 * k) controlPoint1:CGPointMake(55.66 * k, 24.22 * k) controlPoint2:CGPointMake(56.02 * k, 25.18 * k)];
            [p addCurveToPoint:CGPointMake(55.93 * k, 33.10 * k) controlPoint1:CGPointMake(55.93 * k, 30.81 * k) controlPoint2:CGPointMake(55.93 * k, 31.96 * k)];
            [p addCurveToPoint:CGPointMake(55.84 * k, 36.63 * k) controlPoint1:CGPointMake(55.88 * k, 34.25 * k) controlPoint2:CGPointMake(55.88 * k, 35.44 * k)];
            [p addCurveToPoint:CGPointMake(55.79 * k, 40.20 * k) controlPoint1:CGPointMake(55.84 * k, 37.22 * k) controlPoint2:CGPointMake(55.84 * k, 37.22 * k)];
            [p addCurveToPoint:CGPointMake(55.66 * k, 48.95 * k) controlPoint1:CGPointMake(55.75 * k, 43.13 * k) controlPoint2:CGPointMake(55.70 * k, 46.02 * k)];
            [p addCurveToPoint:CGPointMake(52.45 * k, 49.40 * k) controlPoint1:CGPointMake(53.37 * k, 49.40 * k) controlPoint2:CGPointMake(53.37 * k, 49.40 * k)];
            [p addCurveToPoint:CGPointMake(52.45 * k, 46.70 * k) controlPoint1:CGPointMake(52.45 * k, 48.49 * k) controlPoint2:CGPointMake(52.45 * k, 47.62 * k)];
            [p addCurveToPoint:CGPointMake(52.54 * k, 34.48 * k) controlPoint1:CGPointMake(52.50 * k, 42.63 * k) controlPoint2:CGPointMake(52.50 * k, 38.55 * k)];
            [p addCurveToPoint:CGPointMake(52.59 * k, 30.22 * k) controlPoint1:CGPointMake(52.54 * k, 33.06 * k) controlPoint2:CGPointMake(52.54 * k, 31.68 * k)];
            [p addCurveToPoint:CGPointMake(52.59 * k, 26.10 * k) controlPoint1:CGPointMake(52.59 * k, 28.84 * k) controlPoint2:CGPointMake(52.59 * k, 27.52 * k)];
            [p addCurveToPoint:CGPointMake(52.59 * k, 22.34 * k) controlPoint1:CGPointMake(52.59 * k, 24.86 * k) controlPoint2:CGPointMake(52.59 * k, 23.62 * k)];
            [p addCurveToPoint:CGPointMake(51.08 * k, 15.98 * k) controlPoint1:CGPointMake(52.45 * k, 19.18 * k) controlPoint2:CGPointMake(52.45 * k, 19.18 * k)];
            [p addCurveToPoint:CGPointMake(44.21 * k, 15.52 * k) controlPoint1:CGPointMake(48.37 * k, 14.37 * k) controlPoint2:CGPointMake(47.05 * k, 14.10 * k)];
            [p closePath];
            break;

        case kRun:
            // A run — traced from the user's image (375 pts, 3 subpaths).
            [p moveToPoint:CGPointMake(70.84 * k, 20.45 * k)];
            [p addCurveToPoint:CGPointMake(75.92 * k, 26.11 * k) controlPoint1:CGPointMake(73.47 * k, 21.80 * k) controlPoint2:CGPointMake(74.82 * k, 23.37 * k)];
            [p addCurveToPoint:CGPointMake(74.46 * k, 33.41 * k) controlPoint1:CGPointMake(76.10 * k, 29.28 * k) controlPoint2:CGPointMake(75.92 * k, 30.49 * k)];
            [p addCurveToPoint:CGPointMake(67.89 * k, 36.69 * k) controlPoint1:CGPointMake(72.38 * k, 35.45 * k) controlPoint2:CGPointMake(70.88 * k, 36.69 * k)];
            [p addCurveToPoint:CGPointMake(71.90 * k, 42.17 * k) controlPoint1:CGPointMake(68.73 * k, 39.29 * k) controlPoint2:CGPointMake(69.86 * k, 40.38 * k)];
            [p addCurveToPoint:CGPointMake(79.57 * k, 38.52 * k) controlPoint1:CGPointMake(75.15 * k, 42.17 * k) controlPoint2:CGPointMake(76.94 * k, 40.34 * k)];
            [p addCurveToPoint:CGPointMake(83.95 * k, 38.15 * k) controlPoint1:CGPointMake(80.30 * k, 38.15 * k) controlPoint2:CGPointMake(80.30 * k, 38.15 * k)];
            [p addCurveToPoint:CGPointMake(86.87 * k, 41.07 * k) controlPoint1:CGPointMake(86.50 * k, 40.34 * k) controlPoint2:CGPointMake(86.50 * k, 40.34 * k)];
            [p addCurveToPoint:CGPointMake(84.68 * k, 47.28 * k) controlPoint1:CGPointMake(86.87 * k, 44.73 * k) controlPoint2:CGPointMake(86.87 * k, 44.73 * k)];
            [p addCurveToPoint:CGPointMake(79.57 * k, 51.30 * k) controlPoint1:CGPointMake(83.00 * k, 48.63 * k) controlPoint2:CGPointMake(81.28 * k, 49.98 * k)];
            [p addCurveToPoint:CGPointMake(76.90 * k, 53.34 * k) controlPoint1:CGPointMake(78.69 * k, 51.99 * k) controlPoint2:CGPointMake(77.82 * k, 52.65 * k)];
            [p addCurveToPoint:CGPointMake(70.81 * k, 55.31 * k) controlPoint1:CGPointMake(74.35 * k, 55.31 * k) controlPoint2:CGPointMake(74.35 * k, 55.31 * k)];
            [p addCurveToPoint:CGPointMake(65.26 * k, 51.37 * k) controlPoint1:CGPointMake(68.80 * k, 54.18 * k) controlPoint2:CGPointMake(67.08 * k, 52.79 * k)];
            [p addCurveToPoint:CGPointMake(60.95 * k, 49.47 * k) controlPoint1:CGPointMake(63.14 * k, 49.84 * k) controlPoint2:CGPointMake(63.14 * k, 49.84 * k)];
            [p addCurveToPoint:CGPointMake(60.22 * k, 50.93 * k) controlPoint1:CGPointMake(60.81 * k, 49.73 * k) controlPoint2:CGPointMake(60.81 * k, 49.73 * k)];
            [p addCurveToPoint:CGPointMake(58.40 * k, 52.76 * k) controlPoint1:CGPointMake(59.60 * k, 51.55 * k) controlPoint2:CGPointMake(59.02 * k, 52.14 * k)];
            [p addCurveToPoint:CGPointMake(58.03 * k, 54.58 * k) controlPoint1:CGPointMake(58.25 * k, 53.38 * k) controlPoint2:CGPointMake(58.14 * k, 53.96 * k)];
            [p addCurveToPoint:CGPointMake(59.86 * k, 55.31 * k) controlPoint1:CGPointMake(58.62 * k, 54.84 * k) controlPoint2:CGPointMake(59.24 * k, 55.06 * k)];
            [p addCurveToPoint:CGPointMake(63.14 * k, 57.25 * k) controlPoint1:CGPointMake(60.95 * k, 55.93 * k) controlPoint2:CGPointMake(62.05 * k, 56.59 * k)];
            [p addCurveToPoint:CGPointMake(64.89 * k, 58.27 * k) controlPoint1:CGPointMake(63.73 * k, 57.57 * k) controlPoint2:CGPointMake(64.31 * k, 57.90 * k)];
            [p addCurveToPoint:CGPointMake(67.89 * k, 61.52 * k) controlPoint1:CGPointMake(66.43 * k, 59.33 * k) controlPoint2:CGPointMake(66.43 * k, 59.33 * k)];
            [p addCurveToPoint:CGPointMake(67.16 * k, 66.63 * k) controlPoint1:CGPointMake(68.25 * k, 64.44 * k) controlPoint2:CGPointMake(68.25 * k, 64.44 * k)];
            [p addCurveToPoint:CGPointMake(60.48 * k, 73.45 * k) controlPoint1:CGPointMake(65.00 * k, 69.00 * k) controlPoint2:CGPointMake(62.74 * k, 71.23 * k)];
            [p addCurveToPoint:CGPointMake(58.58 * k, 75.39 * k) controlPoint1:CGPointMake(59.86 * k, 74.11 * k) controlPoint2:CGPointMake(59.24 * k, 74.73 * k)];
            [p addCurveToPoint:CGPointMake(56.75 * k, 77.18 * k) controlPoint1:CGPointMake(57.99 * k, 75.97 * k) controlPoint2:CGPointMake(57.37 * k, 76.56 * k)];
            [p addCurveToPoint:CGPointMake(55.11 * k, 78.86 * k) controlPoint1:CGPointMake(56.21 * k, 77.72 * k) controlPoint2:CGPointMake(55.69 * k, 78.27 * k)];
            [p addCurveToPoint:CGPointMake(51.46 * k, 80.86 * k) controlPoint1:CGPointMake(53.65 * k, 80.13 * k) controlPoint2:CGPointMake(53.65 * k, 80.13 * k)];
            [p addCurveToPoint:CGPointMake(45.98 * k, 78.67 * k) controlPoint1:CGPointMake(48.17 * k, 80.50 * k) controlPoint2:CGPointMake(48.17 * k, 80.50 * k)];
            [p addCurveToPoint:CGPointMake(45.25 * k, 73.56 * k) controlPoint1:CGPointMake(45.25 * k, 77.21 * k) controlPoint2:CGPointMake(45.25 * k, 77.21 * k)];
            [p addCurveToPoint:CGPointMake(51.10 * k, 66.63 * k) controlPoint1:CGPointMake(46.93 * k, 71.01 * k) controlPoint2:CGPointMake(48.90 * k, 68.78 * k)];
            [p addCurveToPoint:CGPointMake(51.46 * k, 64.07 * k) controlPoint1:CGPointMake(51.20 * k, 65.79 * k) controlPoint2:CGPointMake(51.31 * k, 64.95 * k)];
            [p addCurveToPoint:CGPointMake(48.17 * k, 62.98 * k) controlPoint1:CGPointMake(50.37 * k, 63.71 * k) controlPoint2:CGPointMake(49.27 * k, 63.34 * k)];
            [p addCurveToPoint:CGPointMake(46.35 * k, 62.25 * k) controlPoint1:CGPointMake(47.55 * k, 62.72 * k) controlPoint2:CGPointMake(46.97 * k, 62.50 * k)];
            [p addCurveToPoint:CGPointMake(44.16 * k, 62.25 * k) controlPoint1:CGPointMake(45.62 * k, 62.25 * k) controlPoint2:CGPointMake(44.89 * k, 62.25 * k)];
            [p addCurveToPoint:CGPointMake(41.93 * k, 64.62 * k) controlPoint1:CGPointMake(43.43 * k, 63.01 * k) controlPoint2:CGPointMake(42.70 * k, 63.82 * k)];
            [p addCurveToPoint:CGPointMake(28.10 * k, 73.56 * k) controlPoint1:CGPointMake(38.03 * k, 68.71 * k) controlPoint2:CGPointMake(33.06 * k, 70.97 * k)];
            [p addCurveToPoint:CGPointMake(24.05 * k, 75.94 * k) controlPoint1:CGPointMake(26.75 * k, 74.37 * k) controlPoint2:CGPointMake(25.40 * k, 75.13 * k)];
            [p addCurveToPoint:CGPointMake(16.78 * k, 77.58 * k) controlPoint1:CGPointMake(20.98 * k, 77.47 * k) controlPoint2:CGPointMake(19.99 * k, 77.91 * k)];
            [p addCurveToPoint:CGPointMake(13.13 * k, 73.20 * k) controlPoint1:CGPointMake(14.59 * k, 76.12 * k) controlPoint2:CGPointMake(14.59 * k, 76.12 * k)];
            [p addCurveToPoint:CGPointMake(14.96 * k, 68.09 * k) controlPoint1:CGPointMake(13.50 * k, 70.28 * k) controlPoint2:CGPointMake(13.50 * k, 70.28 * k)];
            [p addCurveToPoint:CGPointMake(20.80 * k, 64.44 * k) controlPoint1:CGPointMake(16.85 * k, 66.81 * k) controlPoint2:CGPointMake(18.79 * k, 65.61 * k)];
            [p addCurveToPoint:CGPointMake(23.21 * k, 63.01 * k) controlPoint1:CGPointMake(21.60 * k, 63.96 * k) controlPoint2:CGPointMake(22.40 * k, 63.49 * k)];
            [p addCurveToPoint:CGPointMake(32.11 * k, 58.23 * k) controlPoint1:CGPointMake(29.96 * k, 59.11 * k) controlPoint2:CGPointMake(29.96 * k, 59.11 * k)];
            [p addCurveToPoint:CGPointMake(32.84 * k, 56.77 * k) controlPoint1:CGPointMake(32.33 * k, 57.76 * k) controlPoint2:CGPointMake(32.59 * k, 57.28 * k)];
            [p addCurveToPoint:CGPointMake(36.64 * k, 52.72 * k) controlPoint1:CGPointMake(34.08 * k, 55.42 * k) controlPoint2:CGPointMake(35.36 * k, 54.07 * k)];
            [p addCurveToPoint:CGPointMake(41.24 * k, 47.28 * k) controlPoint1:CGPointMake(38.25 * k, 50.97 * k) controlPoint2:CGPointMake(39.74 * k, 49.11 * k)];
            [p addCurveToPoint:CGPointMake(43.79 * k, 44.58 * k) controlPoint1:CGPointMake(42.08 * k, 46.37 * k) controlPoint2:CGPointMake(42.92 * k, 45.49 * k)];
            [p addCurveToPoint:CGPointMake(46.35 * k, 40.34 * k) controlPoint1:CGPointMake(45.98 * k, 42.17 * k) controlPoint2:CGPointMake(45.98 * k, 42.17 * k)];
            [p addCurveToPoint:CGPointMake(38.14 * k, 42.90 * k) controlPoint1:CGPointMake(43.03 * k, 40.42 * k) controlPoint2:CGPointMake(40.98 * k, 41.26 * k)];
            [p addCurveToPoint:CGPointMake(30.29 * k, 45.46 * k) controlPoint1:CGPointMake(33.68 * k, 45.46 * k) controlPoint2:CGPointMake(33.68 * k, 45.46 * k)];
            [p addCurveToPoint:CGPointMake(27.00 * k, 42.53 * k) controlPoint1:CGPointMake(28.10 * k, 44.00 * k) controlPoint2:CGPointMake(28.10 * k, 44.00 * k)];
            [p addCurveToPoint:CGPointMake(27.37 * k, 37.79 * k) controlPoint1:CGPointMake(26.64 * k, 39.61 * k) controlPoint2:CGPointMake(26.64 * k, 39.61 * k)];
            [p addCurveToPoint:CGPointMake(34.05 * k, 33.01 * k) controlPoint1:CGPointMake(29.41 * k, 35.71 * k) controlPoint2:CGPointMake(31.53 * k, 34.47 * k)];
            [p addCurveToPoint:CGPointMake(36.71 * k, 31.44 * k) controlPoint1:CGPointMake(34.92 * k, 32.50 * k) controlPoint2:CGPointMake(35.80 * k, 31.99 * k)];
            [p addCurveToPoint:CGPointMake(59.13 * k, 31.22 * k) controlPoint1:CGPointMake(43.65 * k, 27.53 * k) controlPoint2:CGPointMake(51.50 * k, 30.09 * k)];
            [p addCurveToPoint:CGPointMake(59.02 * k, 28.85 * k) controlPoint1:CGPointMake(59.09 * k, 30.45 * k) controlPoint2:CGPointMake(59.05 * k, 29.65 * k)];
            [p addCurveToPoint:CGPointMake(60.59 * k, 23.19 * k) controlPoint1:CGPointMake(59.13 * k, 26.11 * k) controlPoint2:CGPointMake(59.13 * k, 26.11 * k)];
            [p addCurveToPoint:CGPointMake(70.84 * k, 20.45 * k) controlPoint1:CGPointMake(63.98 * k, 20.27 * k) controlPoint2:CGPointMake(66.35 * k, 19.14 * k)];
            [p closePath];
            [p moveToPoint:CGPointMake(63.87 * k, 24.28 * k)];
            [p addCurveToPoint:CGPointMake(62.05 * k, 29.39 * k) controlPoint1:CGPointMake(62.41 * k, 26.11 * k) controlPoint2:CGPointMake(62.41 * k, 26.11 * k)];
            [p addCurveToPoint:CGPointMake(65.70 * k, 33.77 * k) controlPoint1:CGPointMake(63.51 * k, 32.31 * k) controlPoint2:CGPointMake(63.51 * k, 32.31 * k)];
            [p addCurveToPoint:CGPointMake(71.17 * k, 32.68 * k) controlPoint1:CGPointMake(68.98 * k, 33.77 * k) controlPoint2:CGPointMake(68.98 * k, 33.77 * k)];
            [p addCurveToPoint:CGPointMake(73.00 * k, 27.20 * k) controlPoint1:CGPointMake(72.63 * k, 30.49 * k) controlPoint2:CGPointMake(72.63 * k, 30.49 * k)];
            [p addCurveToPoint:CGPointMake(70.44 * k, 23.55 * k) controlPoint1:CGPointMake(71.90 * k, 25.01 * k) controlPoint2:CGPointMake(71.90 * k, 25.01 * k)];
            [p addCurveToPoint:CGPointMake(63.87 * k, 24.28 * k) controlPoint1:CGPointMake(67.89 * k, 22.71 * k) controlPoint2:CGPointMake(66.06 * k, 22.97 * k)];
            [p closePath];
            [p moveToPoint:CGPointMake(30.65 * k, 38.88 * k)];
            [p addCurveToPoint:CGPointMake(29.92 * k, 39.61 * k) controlPoint1:CGPointMake(30.40 * k, 39.14 * k) controlPoint2:CGPointMake(30.18 * k, 39.36 * k)];
            [p addCurveToPoint:CGPointMake(29.92 * k, 41.44 * k) controlPoint1:CGPointMake(29.92 * k, 40.24 * k) controlPoint2:CGPointMake(29.92 * k, 40.82 * k)];
            [p addCurveToPoint:CGPointMake(30.65 * k, 42.17 * k) controlPoint1:CGPointMake(30.14 * k, 41.70 * k) controlPoint2:CGPointMake(30.40 * k, 41.91 * k)];
            [p addCurveToPoint:CGPointMake(37.55 * k, 40.02 * k) controlPoint1:CGPointMake(33.61 * k, 42.17 * k) controlPoint2:CGPointMake(34.92 * k, 41.40 * k)];
            [p addCurveToPoint:CGPointMake(39.82 * k, 38.77 * k) controlPoint1:CGPointMake(38.28 * k, 39.61 * k) controlPoint2:CGPointMake(39.05 * k, 39.21 * k)];
            [p addCurveToPoint:CGPointMake(41.97 * k, 37.42 * k) controlPoint1:CGPointMake(41.60 * k, 37.79 * k) controlPoint2:CGPointMake(41.60 * k, 37.79 * k)];
            [p addCurveToPoint:CGPointMake(50.73 * k, 38.15 * k) controlPoint1:CGPointMake(44.96 * k, 37.42 * k) controlPoint2:CGPointMake(47.77 * k, 37.68 * k)];
            [p addCurveToPoint:CGPointMake(51.83 * k, 39.25 * k) controlPoint1:CGPointMake(51.10 * k, 38.52 * k) controlPoint2:CGPointMake(51.46 * k, 38.88 * k)];
            [p addCurveToPoint:CGPointMake(48.54 * k, 43.63 * k) controlPoint1:CGPointMake(51.10 * k, 41.07 * k) controlPoint2:CGPointMake(51.10 * k, 41.07 * k)];
            [p addCurveToPoint:CGPointMake(47.04 * k, 45.49 * k) controlPoint1:CGPointMake(48.03 * k, 44.25 * k) controlPoint2:CGPointMake(47.55 * k, 44.83 * k)];
            [p addCurveToPoint:CGPointMake(40.51 * k, 52.76 * k) controlPoint1:CGPointMake(44.96 * k, 48.01 * k) controlPoint2:CGPointMake(42.74 * k, 50.35 * k)];
            [p addCurveToPoint:CGPointMake(35.69 * k, 58.67 * k) controlPoint1:CGPointMake(38.87 * k, 54.73 * k) controlPoint2:CGPointMake(37.30 * k, 56.70 * k)];
            [p addCurveToPoint:CGPointMake(28.83 * k, 63.34 * k) controlPoint1:CGPointMake(33.57 * k, 60.75 * k) controlPoint2:CGPointMake(31.42 * k, 61.96 * k)];
            [p addCurveToPoint:CGPointMake(23.35 * k, 66.63 * k) controlPoint1:CGPointMake(27.00 * k, 64.44 * k) controlPoint2:CGPointMake(25.18 * k, 65.53 * k)];
            [p addCurveToPoint:CGPointMake(19.96 * k, 68.60 * k) controlPoint1:CGPointMake(22.22 * k, 67.28 * k) controlPoint2:CGPointMake(21.09 * k, 67.94 * k)];
            [p addCurveToPoint:CGPointMake(16.42 * k, 71.37 * k) controlPoint1:CGPointMake(17.15 * k, 70.28 * k) controlPoint2:CGPointMake(17.15 * k, 70.28 * k)];
            [p addCurveToPoint:CGPointMake(16.78 * k, 73.93 * k) controlPoint1:CGPointMake(16.53 * k, 72.21 * k) controlPoint2:CGPointMake(16.64 * k, 73.05 * k)];
            [p addCurveToPoint:CGPointMake(20.07 * k, 74.66 * k) controlPoint1:CGPointMake(17.88 * k, 74.66 * k) controlPoint2:CGPointMake(17.88 * k, 74.66 * k)];
            [p addCurveToPoint:CGPointMake(23.72 * k, 72.47 * k) controlPoint1:CGPointMake(21.31 * k, 73.97 * k) controlPoint2:CGPointMake(22.51 * k, 73.23 * k)];
            [p addCurveToPoint:CGPointMake(26.78 * k, 70.75 * k) controlPoint1:CGPointMake(24.74 * k, 71.92 * k) controlPoint2:CGPointMake(25.72 * k, 71.34 * k)];
            [p addCurveToPoint:CGPointMake(28.50 * k, 69.80 * k) controlPoint1:CGPointMake(27.37 * k, 70.42 * k) controlPoint2:CGPointMake(27.91 * k, 70.13 * k)];
            [p addCurveToPoint:CGPointMake(32.04 * k, 67.91 * k) controlPoint1:CGPointMake(29.67 * k, 69.15 * k) controlPoint2:CGPointMake(30.84 * k, 68.53 * k)];
            [p addCurveToPoint:CGPointMake(42.08 * k, 59.80 * k) controlPoint1:CGPointMake(36.06 * k, 65.72 * k) controlPoint2:CGPointMake(39.01 * k, 63.23 * k)];
            [p addCurveToPoint:CGPointMake(45.62 * k, 58.60 * k) controlPoint1:CGPointMake(43.43 * k, 58.60 * k) controlPoint2:CGPointMake(43.43 * k, 58.60 * k)];
            [p addCurveToPoint:CGPointMake(51.02 * k, 60.75 * k) controlPoint1:CGPointMake(47.44 * k, 59.29 * k) controlPoint2:CGPointMake(49.23 * k, 60.02 * k)];
            [p addCurveToPoint:CGPointMake(53.91 * k, 61.99 * k) controlPoint1:CGPointMake(51.97 * k, 61.15 * k) controlPoint2:CGPointMake(52.92 * k, 61.55 * k)];
            [p addCurveToPoint:CGPointMake(56.57 * k, 63.34 * k) controlPoint1:CGPointMake(56.21 * k, 62.98 * k) controlPoint2:CGPointMake(56.21 * k, 62.98 * k)];
            [p addCurveToPoint:CGPointMake(55.26 * k, 66.55 * k) controlPoint1:CGPointMake(56.57 * k, 65.17 * k) controlPoint2:CGPointMake(56.57 * k, 65.17 * k)];
            [p addCurveToPoint:CGPointMake(53.65 * k, 68.09 * k) controlPoint1:CGPointMake(54.71 * k, 67.07 * k) controlPoint2:CGPointMake(54.20 * k, 67.58 * k)];
            [p addCurveToPoint:CGPointMake(51.10 * k, 71.01 * k) controlPoint1:CGPointMake(52.77 * k, 69.04 * k) controlPoint2:CGPointMake(51.93 * k, 70.02 * k)];
            [p addCurveToPoint:CGPointMake(49.45 * k, 72.69 * k) controlPoint1:CGPointMake(50.55 * k, 71.56 * k) controlPoint2:CGPointMake(50.00 * k, 72.14 * k)];
            [p addCurveToPoint:CGPointMake(48.17 * k, 76.48 * k) controlPoint1:CGPointMake(48.17 * k, 74.29 * k) controlPoint2:CGPointMake(48.17 * k, 74.29 * k)];
            [p addCurveToPoint:CGPointMake(49.27 * k, 77.58 * k) controlPoint1:CGPointMake(48.54 * k, 76.85 * k) controlPoint2:CGPointMake(48.90 * k, 77.21 * k)];
            [p addCurveToPoint:CGPointMake(56.72 * k, 73.02 * k) controlPoint1:CGPointMake(52.99 * k, 77.58 * k) controlPoint2:CGPointMake(54.16 * k, 75.57 * k)];
            [p addCurveToPoint:CGPointMake(58.58 * k, 71.15 * k) controlPoint1:CGPointMake(57.34 * k, 72.43 * k) controlPoint2:CGPointMake(57.96 * k, 71.81 * k)];
            [p addCurveToPoint:CGPointMake(60.44 * k, 69.33 * k) controlPoint1:CGPointMake(58.87 * k, 70.86 * k) controlPoint2:CGPointMake(58.87 * k, 70.86 * k)];
            [p addCurveToPoint:CGPointMake(62.19 * k, 67.58 * k) controlPoint1:CGPointMake(61.02 * k, 68.74 * k) controlPoint2:CGPointMake(61.61 * k, 68.16 * k)];
            [p addCurveToPoint:CGPointMake(63.84 * k, 65.93 * k) controlPoint1:CGPointMake(62.74 * k, 67.03 * k) controlPoint2:CGPointMake(63.29 * k, 66.48 * k)];
            [p addCurveToPoint:CGPointMake(64.97 * k, 64.44 * k) controlPoint1:CGPointMake(64.02 * k, 65.68 * k) controlPoint2:CGPointMake(64.02 * k, 65.68 * k)];
            [p addCurveToPoint:CGPointMake(62.81 * k, 60.49 * k) controlPoint1:CGPointMake(64.60 * k, 61.88 * k) controlPoint2:CGPointMake(64.60 * k, 61.88 * k)];
            [p addCurveToPoint:CGPointMake(60.51 * k, 59.07 * k) controlPoint1:CGPointMake(62.05 * k, 60.02 * k) controlPoint2:CGPointMake(61.28 * k, 59.55 * k)];
            [p addCurveToPoint:CGPointMake(58.25 * k, 57.65 * k) controlPoint1:CGPointMake(59.75 * k, 58.60 * k) controlPoint2:CGPointMake(59.02 * k, 58.12 * k)];
            [p addCurveToPoint:CGPointMake(56.21 * k, 56.41 * k) controlPoint1:CGPointMake(57.56 * k, 57.25 * k) controlPoint2:CGPointMake(56.90 * k, 56.84 * k)];
            [p addCurveToPoint:CGPointMake(54.02 * k, 54.95 * k) controlPoint1:CGPointMake(55.48 * k, 55.93 * k) controlPoint2:CGPointMake(54.75 * k, 55.46 * k)];
            [p addCurveToPoint:CGPointMake(58.03 * k, 48.74 * k) controlPoint1:CGPointMake(54.02 * k, 52.03 * k) controlPoint2:CGPointMake(56.06 * k, 50.78 * k)];
            [p addCurveToPoint:CGPointMake(59.45 * k, 47.02 * k) controlPoint1:CGPointMake(58.25 * k, 48.45 * k) controlPoint2:CGPointMake(58.25 * k, 48.45 * k)];
            [p addCurveToPoint:CGPointMake(62.41 * k, 45.46 * k) controlPoint1:CGPointMake(60.59 * k, 45.82 * k) controlPoint2:CGPointMake(60.59 * k, 45.82 * k)];
            [p addCurveToPoint:CGPointMake(69.09 * k, 50.60 * k) controlPoint1:CGPointMake(64.71 * k, 47.06 * k) controlPoint2:CGPointMake(66.90 * k, 48.81 * k)];
            [p addCurveToPoint:CGPointMake(73.73 * k, 52.03 * k) controlPoint1:CGPointMake(71.17 * k, 52.03 * k) controlPoint2:CGPointMake(71.17 * k, 52.03 * k)];
            [p addCurveToPoint:CGPointMake(79.57 * k, 47.28 * k) controlPoint1:CGPointMake(75.74 * k, 50.49 * k) controlPoint2:CGPointMake(77.63 * k, 48.92 * k)];
            [p addCurveToPoint:CGPointMake(81.72 * k, 45.56 * k) controlPoint1:CGPointMake(80.26 * k, 46.73 * k) controlPoint2:CGPointMake(80.99 * k, 46.15 * k)];
            [p addCurveToPoint:CGPointMake(83.95 * k, 43.63 * k) controlPoint1:CGPointMake(83.22 * k, 44.36 * k) controlPoint2:CGPointMake(83.22 * k, 44.36 * k)];
            [p addCurveToPoint:CGPointMake(83.95 * k, 41.80 * k) controlPoint1:CGPointMake(83.95 * k, 43.01 * k) controlPoint2:CGPointMake(83.95 * k, 42.43 * k)];
            [p addCurveToPoint:CGPointMake(83.22 * k, 41.07 * k) controlPoint1:CGPointMake(83.80 * k, 41.70 * k) controlPoint2:CGPointMake(83.80 * k, 41.70 * k)];
            [p addCurveToPoint:CGPointMake(77.16 * k, 43.63 * k) controlPoint1:CGPointMake(80.41 * k, 41.07 * k) controlPoint2:CGPointMake(79.42 * k, 42.02 * k)];
            [p addCurveToPoint:CGPointMake(71.54 * k, 46.19 * k) controlPoint1:CGPointMake(73.55 * k, 46.19 * k) controlPoint2:CGPointMake(73.55 * k, 46.19 * k)];
            [p addCurveToPoint:CGPointMake(64.60 * k, 38.88 * k) controlPoint1:CGPointMake(69.06 * k, 43.89 * k) controlPoint2:CGPointMake(66.79 * k, 41.44 * k)];
            [p addCurveToPoint:CGPointMake(52.48 * k, 33.34 * k) controlPoint1:CGPointMake(60.66 * k, 34.83 * k) controlPoint2:CGPointMake(58.03 * k, 34.10 * k)];
            [p addCurveToPoint:CGPointMake(50.40 * k, 33.04 * k) controlPoint1:CGPointMake(51.79 * k, 33.23 * k) controlPoint2:CGPointMake(51.13 * k, 33.15 * k)];
            [p addCurveToPoint:CGPointMake(30.65 * k, 38.88 * k) controlPoint1:CGPointMake(41.86 * k, 31.80 * k) controlPoint2:CGPointMake(37.52 * k, 34.07 * k)];
            [p closePath];
            break;

        case kBolt:
            // RT bolt — traced from the user's image (268 pts, 2 subpaths).
            [p moveToPoint:CGPointMake(63.18 * k, 10.00 * k)];
            [p addCurveToPoint:CGPointMake(65.91 * k, 10.91 * k) controlPoint1:CGPointMake(65.45 * k, 10.45 * k) controlPoint2:CGPointMake(65.45 * k, 10.45 * k)];
            [p addCurveToPoint:CGPointMake(63.55 * k, 20.59 * k) controlPoint1:CGPointMake(65.50 * k, 14.59 * k) controlPoint2:CGPointMake(64.77 * k, 17.14 * k)];
            [p addCurveToPoint:CGPointMake(62.36 * k, 23.77 * k) controlPoint1:CGPointMake(63.14 * k, 21.64 * k) controlPoint2:CGPointMake(62.77 * k, 22.68 * k)];
            [p addCurveToPoint:CGPointMake(61.14 * k, 27.14 * k) controlPoint1:CGPointMake(61.95 * k, 24.91 * k) controlPoint2:CGPointMake(61.55 * k, 26.00 * k)];
            [p addCurveToPoint:CGPointMake(58.73 * k, 33.68 * k) controlPoint1:CGPointMake(60.32 * k, 29.32 * k) controlPoint2:CGPointMake(59.55 * k, 31.50 * k)];
            [p addCurveToPoint:CGPointMake(57.64 * k, 36.64 * k) controlPoint1:CGPointMake(58.55 * k, 34.18 * k) controlPoint2:CGPointMake(58.55 * k, 34.18 * k)];
            [p addCurveToPoint:CGPointMake(56.36 * k, 41.82 * k) controlPoint1:CGPointMake(56.82 * k, 39.09 * k) controlPoint2:CGPointMake(56.82 * k, 39.09 * k)];
            [p addCurveToPoint:CGPointMake(58.50 * k, 41.82 * k) controlPoint1:CGPointMake(57.09 * k, 41.82 * k) controlPoint2:CGPointMake(57.77 * k, 41.82 * k)];
            [p addCurveToPoint:CGPointMake(68.14 * k, 41.77 * k) controlPoint1:CGPointMake(61.73 * k, 41.77 * k) controlPoint2:CGPointMake(64.91 * k, 41.77 * k)];
            [p addCurveToPoint:CGPointMake(71.50 * k, 41.73 * k) controlPoint1:CGPointMake(69.23 * k, 41.77 * k) controlPoint2:CGPointMake(70.36 * k, 41.73 * k)];
            [p addCurveToPoint:CGPointMake(74.73 * k, 41.73 * k) controlPoint1:CGPointMake(72.59 * k, 41.73 * k) controlPoint2:CGPointMake(73.64 * k, 41.73 * k)];
            [p addCurveToPoint:CGPointMake(77.73 * k, 41.73 * k) controlPoint1:CGPointMake(75.23 * k, 41.73 * k) controlPoint2:CGPointMake(75.23 * k, 41.73 * k)];
            [p addCurveToPoint:CGPointMake(80.91 * k, 42.73 * k) controlPoint1:CGPointMake(80.00 * k, 41.82 * k) controlPoint2:CGPointMake(80.00 * k, 41.82 * k)];
            [p addCurveToPoint:CGPointMake(76.00 * k, 50.18 * k) controlPoint1:CGPointMake(80.91 * k, 46.32 * k) controlPoint2:CGPointMake(78.41 * k, 47.77 * k)];
            [p addCurveToPoint:CGPointMake(73.86 * k, 52.27 * k) controlPoint1:CGPointMake(75.68 * k, 50.55 * k) controlPoint2:CGPointMake(75.68 * k, 50.55 * k)];
            [p addCurveToPoint:CGPointMake(71.73 * k, 54.45 * k) controlPoint1:CGPointMake(73.18 * k, 53.00 * k) controlPoint2:CGPointMake(72.45 * k, 53.73 * k)];
            [p addCurveToPoint:CGPointMake(67.18 * k, 58.95 * k) controlPoint1:CGPointMake(70.18 * k, 55.95 * k) controlPoint2:CGPointMake(68.68 * k, 57.45 * k)];
            [p addCurveToPoint:CGPointMake(60.18 * k, 65.91 * k) controlPoint1:CGPointMake(64.82 * k, 61.27 * k) controlPoint2:CGPointMake(62.50 * k, 63.59 * k)];
            [p addCurveToPoint:CGPointMake(55.77 * k, 70.27 * k) controlPoint1:CGPointMake(58.73 * k, 67.36 * k) controlPoint2:CGPointMake(57.27 * k, 68.82 * k)];
            [p addCurveToPoint:CGPointMake(53.68 * k, 72.41 * k) controlPoint1:CGPointMake(55.09 * k, 71.00 * k) controlPoint2:CGPointMake(54.36 * k, 71.68 * k)];
            [p addCurveToPoint:CGPointMake(47.73 * k, 77.27 * k) controlPoint1:CGPointMake(48.73 * k, 77.27 * k) controlPoint2:CGPointMake(48.73 * k, 77.27 * k)];
            [p addCurveToPoint:CGPointMake(47.27 * k, 78.64 * k) controlPoint1:CGPointMake(47.59 * k, 77.73 * k) controlPoint2:CGPointMake(47.41 * k, 78.18 * k)];
            [p addCurveToPoint:CGPointMake(46.36 * k, 78.64 * k) controlPoint1:CGPointMake(46.95 * k, 78.64 * k) controlPoint2:CGPointMake(46.68 * k, 78.64 * k)];
            [p addCurveToPoint:CGPointMake(45.91 * k, 80.00 * k) controlPoint1:CGPointMake(46.23 * k, 79.09 * k) controlPoint2:CGPointMake(46.05 * k, 79.55 * k)];
            [p addCurveToPoint:CGPointMake(45.00 * k, 80.00 * k) controlPoint1:CGPointMake(45.59 * k, 80.00 * k) controlPoint2:CGPointMake(45.32 * k, 80.00 * k)];
            [p addCurveToPoint:CGPointMake(44.09 * k, 81.82 * k) controlPoint1:CGPointMake(44.68 * k, 80.59 * k) controlPoint2:CGPointMake(44.41 * k, 81.18 * k)];
            [p addCurveToPoint:CGPointMake(42.73 * k, 82.27 * k) controlPoint1:CGPointMake(43.64 * k, 81.95 * k) controlPoint2:CGPointMake(43.18 * k, 82.14 * k)];
            [p addCurveToPoint:CGPointMake(42.27 * k, 83.64 * k) controlPoint1:CGPointMake(42.59 * k, 82.73 * k) controlPoint2:CGPointMake(42.41 * k, 83.18 * k)];
            [p addCurveToPoint:CGPointMake(41.36 * k, 83.64 * k) controlPoint1:CGPointMake(41.95 * k, 83.64 * k) controlPoint2:CGPointMake(41.68 * k, 83.64 * k)];
            [p addCurveToPoint:CGPointMake(40.91 * k, 85.00 * k) controlPoint1:CGPointMake(41.23 * k, 84.09 * k) controlPoint2:CGPointMake(41.05 * k, 84.55 * k)];
            [p addCurveToPoint:CGPointMake(40.00 * k, 85.00 * k) controlPoint1:CGPointMake(40.59 * k, 85.00 * k) controlPoint2:CGPointMake(40.32 * k, 85.00 * k)];
            [p addCurveToPoint:CGPointMake(40.00 * k, 85.91 * k) controlPoint1:CGPointMake(40.00 * k, 85.32 * k) controlPoint2:CGPointMake(40.00 * k, 85.59 * k)];
            [p addCurveToPoint:CGPointMake(39.09 * k, 85.91 * k) controlPoint1:CGPointMake(39.68 * k, 85.91 * k) controlPoint2:CGPointMake(39.41 * k, 85.91 * k)];
            [p addCurveToPoint:CGPointMake(38.64 * k, 87.27 * k) controlPoint1:CGPointMake(38.95 * k, 86.36 * k) controlPoint2:CGPointMake(38.77 * k, 86.82 * k)];
            [p addCurveToPoint:CGPointMake(37.73 * k, 87.27 * k) controlPoint1:CGPointMake(38.32 * k, 87.27 * k) controlPoint2:CGPointMake(38.05 * k, 87.27 * k)];
            [p addCurveToPoint:CGPointMake(37.27 * k, 88.64 * k) controlPoint1:CGPointMake(37.59 * k, 87.73 * k) controlPoint2:CGPointMake(37.41 * k, 88.18 * k)];
            [p addCurveToPoint:CGPointMake(35.45 * k, 90.00 * k) controlPoint1:CGPointMake(36.68 * k, 89.09 * k) controlPoint2:CGPointMake(36.09 * k, 89.55 * k)];
            [p addCurveToPoint:CGPointMake(33.18 * k, 89.55 * k) controlPoint1:CGPointMake(34.73 * k, 89.86 * k) controlPoint2:CGPointMake(33.95 * k, 89.68 * k)];
            [p addCurveToPoint:CGPointMake(34.27 * k, 82.73 * k) controlPoint1:CGPointMake(32.59 * k, 86.68 * k) controlPoint2:CGPointMake(33.27 * k, 85.45 * k)];
            [p addCurveToPoint:CGPointMake(35.32 * k, 80.00 * k) controlPoint1:CGPointMake(34.64 * k, 81.82 * k) controlPoint2:CGPointMake(34.95 * k, 80.91 * k)];
            [p addCurveToPoint:CGPointMake(36.41 * k, 77.14 * k) controlPoint1:CGPointMake(35.68 * k, 79.05 * k) controlPoint2:CGPointMake(36.00 * k, 78.09 * k)];
            [p addCurveToPoint:CGPointMake(37.45 * k, 74.32 * k) controlPoint1:CGPointMake(36.73 * k, 76.23 * k) controlPoint2:CGPointMake(37.09 * k, 75.27 * k)];
            [p addCurveToPoint:CGPointMake(42.05 * k, 62.18 * k) controlPoint1:CGPointMake(38.95 * k, 70.27 * k) controlPoint2:CGPointMake(40.50 * k, 66.23 * k)];
            [p addCurveToPoint:CGPointMake(43.64 * k, 56.82 * k) controlPoint1:CGPointMake(43.18 * k, 59.09 * k) controlPoint2:CGPointMake(43.18 * k, 59.09 * k)];
            [p addCurveToPoint:CGPointMake(41.55 * k, 56.82 * k) controlPoint1:CGPointMake(43.27 * k, 56.82 * k) controlPoint2:CGPointMake(43.27 * k, 56.82 * k)];
            [p addCurveToPoint:CGPointMake(32.14 * k, 56.86 * k) controlPoint1:CGPointMake(38.41 * k, 56.86 * k) controlPoint2:CGPointMake(35.27 * k, 56.86 * k)];
            [p addCurveToPoint:CGPointMake(28.82 * k, 56.91 * k) controlPoint1:CGPointMake(31.59 * k, 56.86 * k) controlPoint2:CGPointMake(31.59 * k, 56.86 * k)];
            [p addCurveToPoint:CGPointMake(25.64 * k, 56.91 * k) controlPoint1:CGPointMake(27.77 * k, 56.91 * k) controlPoint2:CGPointMake(26.73 * k, 56.91 * k)];
            [p addCurveToPoint:CGPointMake(22.73 * k, 56.91 * k) controlPoint1:CGPointMake(25.18 * k, 56.91 * k) controlPoint2:CGPointMake(25.18 * k, 56.91 * k)];
            [p addCurveToPoint:CGPointMake(19.09 * k, 55.91 * k) controlPoint1:CGPointMake(20.45 * k, 56.82 * k) controlPoint2:CGPointMake(20.45 * k, 56.82 * k)];
            [p addCurveToPoint:CGPointMake(24.00 * k, 48.45 * k) controlPoint1:CGPointMake(19.09 * k, 52.32 * k) controlPoint2:CGPointMake(21.59 * k, 50.86 * k)];
            [p addCurveToPoint:CGPointMake(26.14 * k, 46.36 * k) controlPoint1:CGPointMake(24.68 * k, 47.77 * k) controlPoint2:CGPointMake(25.41 * k, 47.09 * k)];
            [p addCurveToPoint:CGPointMake(28.32 * k, 44.18 * k) controlPoint1:CGPointMake(26.82 * k, 45.64 * k) controlPoint2:CGPointMake(27.55 * k, 44.95 * k)];
            [p addCurveToPoint:CGPointMake(35.23 * k, 37.32 * k) controlPoint1:CGPointMake(30.59 * k, 41.91 * k) controlPoint2:CGPointMake(32.91 * k, 39.64 * k)];
            [p addCurveToPoint:CGPointMake(39.86 * k, 32.73 * k) controlPoint1:CGPointMake(36.77 * k, 35.77 * k) controlPoint2:CGPointMake(38.32 * k, 34.27 * k)];
            [p addCurveToPoint:CGPointMake(48.41 * k, 24.23 * k) controlPoint1:CGPointMake(42.73 * k, 29.86 * k) controlPoint2:CGPointMake(45.55 * k, 27.05 * k)];
            [p addCurveToPoint:CGPointMake(50.14 * k, 22.50 * k) controlPoint1:CGPointMake(48.68 * k, 23.95 * k) controlPoint2:CGPointMake(48.68 * k, 23.95 * k)];
            [p addCurveToPoint:CGPointMake(55.45 * k, 17.73 * k) controlPoint1:CGPointMake(51.86 * k, 20.86 * k) controlPoint2:CGPointMake(53.64 * k, 19.32 * k)];
            [p addCurveToPoint:CGPointMake(61.41 * k, 11.55 * k) controlPoint1:CGPointMake(57.45 * k, 15.68 * k) controlPoint2:CGPointMake(59.41 * k, 13.59 * k)];
            [p addCurveToPoint:CGPointMake(63.18 * k, 10.00 * k) controlPoint1:CGPointMake(62.00 * k, 11.05 * k) controlPoint2:CGPointMake(62.59 * k, 10.50 * k)];
            [p closePath];
            [p moveToPoint:CGPointMake(53.05 * k, 25.36 * k)];
            [p addCurveToPoint:CGPointMake(50.68 * k, 27.73 * k) controlPoint1:CGPointMake(52.27 * k, 26.14 * k) controlPoint2:CGPointMake(51.50 * k, 26.91 * k)];
            [p addCurveToPoint:CGPointMake(48.14 * k, 30.32 * k) controlPoint1:CGPointMake(49.82 * k, 28.59 * k) controlPoint2:CGPointMake(49.00 * k, 29.45 * k)];
            [p addCurveToPoint:CGPointMake(45.45 * k, 33.05 * k) controlPoint1:CGPointMake(47.23 * k, 31.23 * k) controlPoint2:CGPointMake(46.36 * k, 32.09 * k)];
            [p addCurveToPoint:CGPointMake(42.77 * k, 35.73 * k) controlPoint1:CGPointMake(44.59 * k, 33.91 * k) controlPoint2:CGPointMake(43.68 * k, 34.82 * k)];
            [p addCurveToPoint:CGPointMake(37.86 * k, 40.73 * k) controlPoint1:CGPointMake(41.14 * k, 37.41 * k) controlPoint2:CGPointMake(39.50 * k, 39.05 * k)];
            [p addCurveToPoint:CGPointMake(28.18 * k, 50.00 * k) controlPoint1:CGPointMake(34.73 * k, 43.91 * k) controlPoint2:CGPointMake(31.50 * k, 46.95 * k)];
            [p addCurveToPoint:CGPointMake(27.73 * k, 50.45 * k) controlPoint1:CGPointMake(28.09 * k, 50.09 * k) controlPoint2:CGPointMake(28.09 * k, 50.09 * k)];
            [p addCurveToPoint:CGPointMake(27.73 * k, 52.73 * k) controlPoint1:CGPointMake(27.73 * k, 51.23 * k) controlPoint2:CGPointMake(27.73 * k, 51.95 * k)];
            [p addCurveToPoint:CGPointMake(32.09 * k, 52.82 * k) controlPoint1:CGPointMake(28.45 * k, 52.73 * k) controlPoint2:CGPointMake(28.45 * k, 52.73 * k)];
            [p addCurveToPoint:CGPointMake(37.68 * k, 52.91 * k) controlPoint1:CGPointMake(33.95 * k, 52.86 * k) controlPoint2:CGPointMake(35.82 * k, 52.91 * k)];
            [p addCurveToPoint:CGPointMake(40.55 * k, 53.00 * k) controlPoint1:CGPointMake(38.64 * k, 52.95 * k) controlPoint2:CGPointMake(39.55 * k, 52.95 * k)];
            [p addCurveToPoint:CGPointMake(48.64 * k, 53.64 * k) controlPoint1:CGPointMake(47.64 * k, 53.14 * k) controlPoint2:CGPointMake(47.64 * k, 53.14 * k)];
            [p addCurveToPoint:CGPointMake(45.45 * k, 64.45 * k) controlPoint1:CGPointMake(48.09 * k, 57.50 * k) controlPoint2:CGPointMake(46.82 * k, 60.82 * k)];
            [p addCurveToPoint:CGPointMake(43.95 * k, 68.55 * k) controlPoint1:CGPointMake(44.95 * k, 65.82 * k) controlPoint2:CGPointMake(44.45 * k, 67.18 * k)];
            [p addCurveToPoint:CGPointMake(42.27 * k, 72.73 * k) controlPoint1:CGPointMake(42.73 * k, 71.82 * k) controlPoint2:CGPointMake(42.73 * k, 71.82 * k)];
            [p addCurveToPoint:CGPointMake(42.27 * k, 75.45 * k) controlPoint1:CGPointMake(42.27 * k, 73.64 * k) controlPoint2:CGPointMake(42.27 * k, 74.55 * k)];
            [p addCurveToPoint:CGPointMake(49.05 * k, 71.27 * k) controlPoint1:CGPointMake(45.59 * k, 75.45 * k) controlPoint2:CGPointMake(46.77 * k, 73.50 * k)];
            [p addCurveToPoint:CGPointMake(50.82 * k, 69.45 * k) controlPoint1:CGPointMake(49.64 * k, 70.68 * k) controlPoint2:CGPointMake(50.23 * k, 70.09 * k)];
            [p addCurveToPoint:CGPointMake(52.68 * k, 67.64 * k) controlPoint1:CGPointMake(51.45 * k, 68.86 * k) controlPoint2:CGPointMake(52.05 * k, 68.23 * k)];
            [p addCurveToPoint:CGPointMake(56.55 * k, 63.73 * k) controlPoint1:CGPointMake(54.00 * k, 66.32 * k) controlPoint2:CGPointMake(55.27 * k, 65.05 * k)];
            [p addCurveToPoint:CGPointMake(62.55 * k, 57.77 * k) controlPoint1:CGPointMake(58.55 * k, 61.73 * k) controlPoint2:CGPointMake(60.55 * k, 59.77 * k)];
            [p addCurveToPoint:CGPointMake(66.27 * k, 54.00 * k) controlPoint1:CGPointMake(63.77 * k, 56.55 * k) controlPoint2:CGPointMake(65.05 * k, 55.27 * k)];
            [p addCurveToPoint:CGPointMake(68.09 * k, 52.23 * k) controlPoint1:CGPointMake(66.91 * k, 53.41 * k) controlPoint2:CGPointMake(67.50 * k, 52.82 * k)];
            [p addCurveToPoint:CGPointMake(72.27 * k, 45.45 * k) controlPoint1:CGPointMake(72.27 * k, 48.00 * k) controlPoint2:CGPointMake(72.27 * k, 48.00 * k)];
            [p addCurveToPoint:CGPointMake(51.36 * k, 45.00 * k) controlPoint1:CGPointMake(65.36 * k, 45.32 * k) controlPoint2:CGPointMake(58.45 * k, 45.14 * k)];
            [p addCurveToPoint:CGPointMake(56.09 * k, 29.77 * k) controlPoint1:CGPointMake(52.05 * k, 39.64 * k) controlPoint2:CGPointMake(54.18 * k, 34.82 * k)];
            [p addCurveToPoint:CGPointMake(57.27 * k, 23.64 * k) controlPoint1:CGPointMake(57.27 * k, 26.36 * k) controlPoint2:CGPointMake(57.27 * k, 26.36 * k)];
            [p addCurveToPoint:CGPointMake(53.05 * k, 25.36 * k) controlPoint1:CGPointMake(55.00 * k, 23.64 * k) controlPoint2:CGPointMake(55.00 * k, 23.64 * k)];
            [p closePath];
            break;

        case kCamera:
            // LT camera — traced from the user's image (289 pts, 5 subpaths).
            [p moveToPoint:CGPointMake(50.27 * k, 23.31 * k)];
            [p addCurveToPoint:CGPointMake(53.29 * k, 23.27 * k) controlPoint1:CGPointMake(51.25 * k, 23.31 * k) controlPoint2:CGPointMake(52.27 * k, 23.27 * k)];
            [p addCurveToPoint:CGPointMake(56.18 * k, 23.27 * k) controlPoint1:CGPointMake(54.22 * k, 23.27 * k) controlPoint2:CGPointMake(55.20 * k, 23.27 * k)];
            [p addCurveToPoint:CGPointMake(58.84 * k, 23.23 * k) controlPoint1:CGPointMake(57.04 * k, 23.27 * k) controlPoint2:CGPointMake(57.94 * k, 23.27 * k)];
            [p addCurveToPoint:CGPointMake(64.27 * k, 24.99 * k) controlPoint1:CGPointMake(61.15 * k, 23.43 * k) controlPoint2:CGPointMake(61.15 * k, 23.43 * k)];
            [p addCurveToPoint:CGPointMake(69.36 * k, 32.03 * k) controlPoint1:CGPointMake(66.15 * k, 27.26 * k) controlPoint2:CGPointMake(67.75 * k, 29.57 * k)];
            [p addCurveToPoint:CGPointMake(77.69 * k, 32.62 * k) controlPoint1:CGPointMake(70.69 * k, 33.36 * k) controlPoint2:CGPointMake(75.85 * k, 32.58 * k)];
            [p addCurveToPoint:CGPointMake(86.57 * k, 36.72 * k) controlPoint1:CGPointMake(81.83 * k, 32.93 * k) controlPoint2:CGPointMake(83.59 * k, 33.75 * k)];
            [p addCurveToPoint:CGPointMake(87.90 * k, 46.54 * k) controlPoint1:CGPointMake(88.05 * k, 40.16 * k) controlPoint2:CGPointMake(87.90 * k, 42.78 * k)];
            [p addCurveToPoint:CGPointMake(87.93 * k, 48.61 * k) controlPoint1:CGPointMake(87.93 * k, 47.20 * k) controlPoint2:CGPointMake(87.93 * k, 47.91 * k)];
            [p addCurveToPoint:CGPointMake(87.93 * k, 52.99 * k) controlPoint1:CGPointMake(87.93 * k, 50.06 * k) controlPoint2:CGPointMake(87.93 * k, 51.54 * k)];
            [p addCurveToPoint:CGPointMake(87.93 * k, 59.68 * k) controlPoint1:CGPointMake(87.93 * k, 55.22 * k) controlPoint2:CGPointMake(87.93 * k, 57.45 * k)];
            [p addCurveToPoint:CGPointMake(87.93 * k, 63.94 * k) controlPoint1:CGPointMake(87.93 * k, 61.09 * k) controlPoint2:CGPointMake(87.93 * k, 62.49 * k)];
            [p addCurveToPoint:CGPointMake(87.93 * k, 67.85 * k) controlPoint1:CGPointMake(87.93 * k, 65.23 * k) controlPoint2:CGPointMake(87.93 * k, 66.52 * k)];
            [p addCurveToPoint:CGPointMake(86.17 * k, 75.05 * k) controlPoint1:CGPointMake(87.78 * k, 70.75 * k) controlPoint2:CGPointMake(87.62 * k, 72.55 * k)];
            [p addCurveToPoint:CGPointMake(75.22 * k, 78.29 * k) controlPoint1:CGPointMake(82.34 * k, 78.33 * k) controlPoint2:CGPointMake(80.15 * k, 78.29 * k)];
            [p addCurveToPoint:CGPointMake(71.55 * k, 78.29 * k) controlPoint1:CGPointMake(74.01 * k, 78.29 * k) controlPoint2:CGPointMake(72.80 * k, 78.29 * k)];
            [p addCurveToPoint:CGPointMake(67.52 * k, 78.29 * k) controlPoint1:CGPointMake(70.22 * k, 78.29 * k) controlPoint2:CGPointMake(68.85 * k, 78.29 * k)];
            [p addCurveToPoint:CGPointMake(63.41 * k, 78.29 * k) controlPoint1:CGPointMake(66.15 * k, 78.29 * k) controlPoint2:CGPointMake(64.78 * k, 78.29 * k)];
            [p addCurveToPoint:CGPointMake(54.85 * k, 78.29 * k) controlPoint1:CGPointMake(60.56 * k, 78.29 * k) controlPoint2:CGPointMake(57.70 * k, 78.29 * k)];
            [p addCurveToPoint:CGPointMake(43.82 * k, 78.33 * k) controlPoint1:CGPointMake(51.17 * k, 78.29 * k) controlPoint2:CGPointMake(47.50 * k, 78.29 * k)];
            [p addCurveToPoint:CGPointMake(35.33 * k, 78.33 * k) controlPoint1:CGPointMake(41.01 * k, 78.33 * k) controlPoint2:CGPointMake(38.19 * k, 78.33 * k)];
            [p addCurveToPoint:CGPointMake(31.27 * k, 78.33 * k) controlPoint1:CGPointMake(34.01 * k, 78.33 * k) controlPoint2:CGPointMake(32.64 * k, 78.33 * k)];
            [p addCurveToPoint:CGPointMake(25.60 * k, 78.33 * k) controlPoint1:CGPointMake(29.39 * k, 78.33 * k) controlPoint2:CGPointMake(27.51 * k, 78.33 * k)];
            [p addCurveToPoint:CGPointMake(22.35 * k, 78.33 * k) controlPoint1:CGPointMake(24.54 * k, 78.33 * k) controlPoint2:CGPointMake(23.45 * k, 78.33 * k)];
            [p addCurveToPoint:CGPointMake(15.00 * k, 75.44 * k) controlPoint1:CGPointMake(19.18 * k, 78.14 * k) controlPoint2:CGPointMake(17.46 * k, 77.43 * k)];
            [p addCurveToPoint:CGPointMake(12.97 * k, 58.00 * k) controlPoint1:CGPointMake(11.95 * k, 70.12 * k) controlPoint2:CGPointMake(12.97 * k, 63.98 * k)];
            [p addCurveToPoint:CGPointMake(12.93 * k, 51.43 * k) controlPoint1:CGPointMake(12.97 * k, 55.81 * k) controlPoint2:CGPointMake(12.93 * k, 53.62 * k)];
            [p addCurveToPoint:CGPointMake(12.93 * k, 47.24 * k) controlPoint1:CGPointMake(12.93 * k, 50.02 * k) controlPoint2:CGPointMake(12.93 * k, 48.65 * k)];
            [p addCurveToPoint:CGPointMake(12.93 * k, 43.41 * k) controlPoint1:CGPointMake(12.93 * k, 46.62 * k) controlPoint2:CGPointMake(12.93 * k, 46.62 * k)];
            [p addCurveToPoint:CGPointMake(16.95 * k, 33.99 * k) controlPoint1:CGPointMake(13.08 * k, 39.30 * k) controlPoint2:CGPointMake(14.02 * k, 36.84 * k)];
            [p addCurveToPoint:CGPointMake(25.68 * k, 33.01 * k) controlPoint1:CGPointMake(20.28 * k, 32.73 * k) controlPoint2:CGPointMake(22.16 * k, 32.85 * k)];
            [p addCurveToPoint:CGPointMake(33.14 * k, 30.90 * k) controlPoint1:CGPointMake(30.92 * k, 32.89 * k) controlPoint2:CGPointMake(30.92 * k, 32.89 * k)];
            [p addCurveToPoint:CGPointMake(35.26 * k, 27.06 * k) controlPoint1:CGPointMake(34.32 * k, 28.98 * k) controlPoint2:CGPointMake(34.32 * k, 28.98 * k)];
            [p addCurveToPoint:CGPointMake(50.27 * k, 23.31 * k) controlPoint1:CGPointMake(38.03 * k, 21.67 * k) controlPoint2:CGPointMake(45.19 * k, 23.31 * k)];
            [p closePath];
            [p moveToPoint:CGPointMake(38.46 * k, 27.73 * k)];
            [p addCurveToPoint:CGPointMake(36.08 * k, 31.29 * k) controlPoint1:CGPointMake(37.25 * k, 29.37 * k) controlPoint2:CGPointMake(37.25 * k, 29.37 * k)];
            [p addCurveToPoint:CGPointMake(32.21 * k, 35.55 * k) controlPoint1:CGPointMake(33.93 * k, 34.69 * k) controlPoint2:CGPointMake(33.93 * k, 34.69 * k)];
            [p addCurveToPoint:CGPointMake(24.54 * k, 35.78 * k) controlPoint1:CGPointMake(29.66 * k, 35.71 * k) controlPoint2:CGPointMake(27.12 * k, 35.75 * k)];
            [p addCurveToPoint:CGPointMake(18.52 * k, 37.11 * k) controlPoint1:CGPointMake(22.04 * k, 35.94 * k) controlPoint2:CGPointMake(22.04 * k, 35.94 * k)];
            [p addCurveToPoint:CGPointMake(16.48 * k, 46.77 * k) controlPoint1:CGPointMake(16.02 * k, 40.24 * k) controlPoint2:CGPointMake(16.48 * k, 42.86 * k)];
            [p addCurveToPoint:CGPointMake(16.45 * k, 48.89 * k) controlPoint1:CGPointMake(16.48 * k, 47.48 * k) controlPoint2:CGPointMake(16.48 * k, 48.18 * k)];
            [p addCurveToPoint:CGPointMake(16.45 * k, 53.30 * k) controlPoint1:CGPointMake(16.45 * k, 50.37 * k) controlPoint2:CGPointMake(16.45 * k, 51.86 * k)];
            [p addCurveToPoint:CGPointMake(16.41 * k, 60.11 * k) controlPoint1:CGPointMake(16.45 * k, 55.57 * k) controlPoint2:CGPointMake(16.45 * k, 57.84 * k)];
            [p addCurveToPoint:CGPointMake(16.41 * k, 64.41 * k) controlPoint1:CGPointMake(16.41 * k, 61.56 * k) controlPoint2:CGPointMake(16.41 * k, 62.96 * k)];
            [p addCurveToPoint:CGPointMake(16.37 * k, 66.44 * k) controlPoint1:CGPointMake(16.41 * k, 65.08 * k) controlPoint2:CGPointMake(16.41 * k, 65.74 * k)];
            [p addCurveToPoint:CGPointMake(18.13 * k, 73.88 * k) controlPoint1:CGPointMake(16.41 * k, 71.25 * k) controlPoint2:CGPointMake(16.41 * k, 71.25 * k)];
            [p addCurveToPoint:CGPointMake(26.18 * k, 75.20 * k) controlPoint1:CGPointMake(21.02 * k, 75.32 * k) controlPoint2:CGPointMake(22.94 * k, 75.20 * k)];
            [p addCurveToPoint:CGPointMake(29.78 * k, 75.24 * k) controlPoint1:CGPointMake(26.77 * k, 75.20 * k) controlPoint2:CGPointMake(26.77 * k, 75.20 * k)];
            [p addCurveToPoint:CGPointMake(33.69 * k, 75.20 * k) controlPoint1:CGPointMake(31.07 * k, 75.24 * k) controlPoint2:CGPointMake(32.36 * k, 75.20 * k)];
            [p addCurveToPoint:CGPointMake(37.68 * k, 75.24 * k) controlPoint1:CGPointMake(35.02 * k, 75.24 * k) controlPoint2:CGPointMake(36.35 * k, 75.24 * k)];
            [p addCurveToPoint:CGPointMake(46.05 * k, 75.24 * k) controlPoint1:CGPointMake(40.50 * k, 75.24 * k) controlPoint2:CGPointMake(43.27 * k, 75.24 * k)];
            [p addCurveToPoint:CGPointMake(56.80 * k, 75.24 * k) controlPoint1:CGPointMake(49.65 * k, 75.20 * k) controlPoint2:CGPointMake(53.25 * k, 75.24 * k)];
            [p addCurveToPoint:CGPointMake(65.06 * k, 75.24 * k) controlPoint1:CGPointMake(59.54 * k, 75.24 * k) controlPoint2:CGPointMake(62.32 * k, 75.24 * k)];
            [p addCurveToPoint:CGPointMake(70.92 * k, 75.24 * k) controlPoint1:CGPointMake(67.01 * k, 75.24 * k) controlPoint2:CGPointMake(68.97 * k, 75.24 * k)];
            [p addCurveToPoint:CGPointMake(74.56 * k, 75.24 * k) controlPoint1:CGPointMake(72.13 * k, 75.24 * k) controlPoint2:CGPointMake(73.31 * k, 75.24 * k)];
            [p addCurveToPoint:CGPointMake(77.73 * k, 75.24 * k) controlPoint1:CGPointMake(75.62 * k, 75.24 * k) controlPoint2:CGPointMake(76.63 * k, 75.24 * k)];
            [p addCurveToPoint:CGPointMake(83.05 * k, 73.48 * k) controlPoint1:CGPointMake(80.31 * k, 75.05 * k) controlPoint2:CGPointMake(80.31 * k, 75.05 * k)];
            [p addCurveToPoint:CGPointMake(84.38 * k, 64.41 * k) controlPoint1:CGPointMake(84.77 * k, 70.59 * k) controlPoint2:CGPointMake(84.38 * k, 67.66 * k)];
            [p addCurveToPoint:CGPointMake(84.38 * k, 62.26 * k) controlPoint1:CGPointMake(84.38 * k, 63.71 * k) controlPoint2:CGPointMake(84.38 * k, 63.00 * k)];
            [p addCurveToPoint:CGPointMake(84.38 * k, 57.80 * k) controlPoint1:CGPointMake(84.38 * k, 60.77 * k) controlPoint2:CGPointMake(84.38 * k, 59.29 * k)];
            [p addCurveToPoint:CGPointMake(84.38 * k, 50.96 * k) controlPoint1:CGPointMake(84.38 * k, 55.49 * k) controlPoint2:CGPointMake(84.38 * k, 53.23 * k)];
            [p addCurveToPoint:CGPointMake(84.38 * k, 46.62 * k) controlPoint1:CGPointMake(84.38 * k, 49.51 * k) controlPoint2:CGPointMake(84.38 * k, 48.06 * k)];
            [p addCurveToPoint:CGPointMake(84.38 * k, 44.54 * k) controlPoint1:CGPointMake(84.38 * k, 46.27 * k) controlPoint2:CGPointMake(84.38 * k, 46.27 * k)];
            [p addCurveToPoint:CGPointMake(83.05 * k, 37.51 * k) controlPoint1:CGPointMake(84.38 * k, 39.70 * k) controlPoint2:CGPointMake(84.38 * k, 39.70 * k)];
            [p addCurveToPoint:CGPointMake(72.25 * k, 35.98 * k) controlPoint1:CGPointMake(79.76 * k, 35.55 * k) controlPoint2:CGPointMake(76.01 * k, 35.94 * k)];
            [p addCurveToPoint:CGPointMake(67.40 * k, 34.77 * k) controlPoint1:CGPointMake(70.14 * k, 35.94 * k) controlPoint2:CGPointMake(70.14 * k, 35.94 * k)];
            [p addCurveToPoint:CGPointMake(63.65 * k, 29.57 * k) controlPoint1:CGPointMake(66.11 * k, 33.05 * k) controlPoint2:CGPointMake(64.86 * k, 31.33 * k)];
            [p addCurveToPoint:CGPointMake(60.36 * k, 26.56 * k) controlPoint1:CGPointMake(62.32 * k, 27.73 * k) controlPoint2:CGPointMake(62.32 * k, 27.73 * k)];
            [p addCurveToPoint:CGPointMake(55.98 * k, 26.40 * k) controlPoint1:CGPointMake(58.41 * k, 26.40 * k) controlPoint2:CGPointMake(58.41 * k, 26.40 * k)];
            [p addCurveToPoint:CGPointMake(53.36 * k, 26.40 * k) controlPoint1:CGPointMake(55.12 * k, 26.40 * k) controlPoint2:CGPointMake(54.26 * k, 26.40 * k)];
            [p addCurveToPoint:CGPointMake(50.63 * k, 26.40 * k) controlPoint1:CGPointMake(52.46 * k, 26.40 * k) controlPoint2:CGPointMake(51.56 * k, 26.40 * k)];
            [p addCurveToPoint:CGPointMake(47.89 * k, 26.40 * k) controlPoint1:CGPointMake(49.73 * k, 26.40 * k) controlPoint2:CGPointMake(48.83 * k, 26.40 * k)];
            [p addCurveToPoint:CGPointMake(45.27 * k, 26.40 * k) controlPoint1:CGPointMake(47.03 * k, 26.40 * k) controlPoint2:CGPointMake(46.13 * k, 26.40 * k)];
            [p addCurveToPoint:CGPointMake(42.84 * k, 26.40 * k) controlPoint1:CGPointMake(44.84 * k, 26.40 * k) controlPoint2:CGPointMake(44.84 * k, 26.40 * k)];
            [p addCurveToPoint:CGPointMake(38.46 * k, 27.73 * k) controlPoint1:CGPointMake(40.81 * k, 26.56 * k) controlPoint2:CGPointMake(40.81 * k, 26.56 * k)];
            [p closePath];
            [p moveToPoint:CGPointMake(61.54 * k, 41.81 * k)];
            [p addCurveToPoint:CGPointMake(67.53 * k, 54.76 * k) controlPoint1:CGPointMake(65.49 * k, 45.61 * k) controlPoint2:CGPointMake(67.29 * k, 49.32 * k)];
            [p addCurveToPoint:CGPointMake(60.76 * k, 68.40 * k) controlPoint1:CGPointMake(67.29 * k, 60.86 * k) controlPoint2:CGPointMake(65.06 * k, 64.10 * k)];
            [p addCurveToPoint:CGPointMake(45.19 * k, 70.91 * k) controlPoint1:CGPointMake(55.48 * k, 71.30 * k) controlPoint2:CGPointMake(51.14 * k, 72.32 * k)];
            [p addCurveToPoint:CGPointMake(34.99 * k, 62.19 * k) controlPoint1:CGPointMake(40.54 * k, 69.11 * k) controlPoint2:CGPointMake(37.53 * k, 66.49 * k)];
            [p addCurveToPoint:CGPointMake(34.40 * k, 49.01 * k) controlPoint1:CGPointMake(33.15 * k, 57.73 * k) controlPoint2:CGPointMake(33.07 * k, 53.70 * k)];
            [p addCurveToPoint:CGPointMake(44.41 * k, 38.92 * k) controlPoint1:CGPointMake(36.59 * k, 44.12 * k) controlPoint2:CGPointMake(39.52 * k, 41.15 * k)];
            [p addCurveToPoint:CGPointMake(61.54 * k, 41.81 * k) controlPoint1:CGPointMake(50.71 * k, 36.77 * k) controlPoint2:CGPointMake(56.22 * k, 38.21 * k)];
            [p closePath];
            [p moveToPoint:CGPointMake(39.64 * k, 46.50 * k)];
            [p addCurveToPoint:CGPointMake(36.90 * k, 57.06 * k) controlPoint1:CGPointMake(37.29 * k, 50.26 * k) controlPoint2:CGPointMake(36.67 * k, 52.72 * k)];
            [p addCurveToPoint:CGPointMake(43.94 * k, 66.84 * k) controlPoint1:CGPointMake(38.39 * k, 61.52 * k) controlPoint2:CGPointMake(39.95 * k, 64.26 * k)];
            [p addCurveToPoint:CGPointMake(56.85 * k, 66.84 * k) controlPoint1:CGPointMake(48.83 * k, 68.64 * k) controlPoint2:CGPointMake(51.96 * k, 68.60 * k)];
            [p addCurveToPoint:CGPointMake(64.28 * k, 55.97 * k) controlPoint1:CGPointMake(60.92 * k, 63.79 * k) controlPoint2:CGPointMake(63.38 * k, 61.13 * k)];
            [p addCurveToPoint:CGPointMake(59.98 * k, 44.94 * k) controlPoint1:CGPointMake(64.28 * k, 51.55 * k) controlPoint2:CGPointMake(63.03 * k, 48.15 * k)];
            [p addCurveToPoint:CGPointMake(39.64 * k, 46.50 * k) controlPoint1:CGPointMake(52.86 * k, 39.90 * k) controlPoint2:CGPointMake(45.82 * k, 40.17 * k)];
            [p closePath];
            [p moveToPoint:CGPointMake(78.36 * k, 39.86 * k)];
            [p addCurveToPoint:CGPointMake(80.70 * k, 41.81 * k) controlPoint1:CGPointMake(80.31 * k, 41.03 * k) controlPoint2:CGPointMake(80.31 * k, 41.03 * k)];
            [p addCurveToPoint:CGPointMake(80.70 * k, 44.94 * k) controlPoint1:CGPointMake(80.70 * k, 42.83 * k) controlPoint2:CGPointMake(80.70 * k, 43.88 * k)];
            [p addCurveToPoint:CGPointMake(76.40 * k, 47.29 * k) controlPoint1:CGPointMake(78.75 * k, 46.90 * k) controlPoint2:CGPointMake(78.75 * k, 46.90 * k)];
            [p addCurveToPoint:CGPointMake(73.66 * k, 45.33 * k) controlPoint1:CGPointMake(74.45 * k, 46.11 * k) controlPoint2:CGPointMake(74.45 * k, 46.11 * k)];
            [p addCurveToPoint:CGPointMake(74.45 * k, 40.64 * k) controlPoint1:CGPointMake(73.27 * k, 43.38 * k) controlPoint2:CGPointMake(73.27 * k, 43.38 * k)];
            [p addCurveToPoint:CGPointMake(78.36 * k, 39.86 * k) controlPoint1:CGPointMake(76.01 * k, 39.86 * k) controlPoint2:CGPointMake(76.01 * k, 39.86 * k)];
            [p closePath];
            break;

        case kTarget:
            // LB target — traced from the user's image (203 pts, 4 subpaths).
            [p moveToPoint:CGPointMake(48.94 * k, 10.85 * k)];
            [p addCurveToPoint:CGPointMake(51.06 * k, 10.85 * k) controlPoint1:CGPointMake(49.66 * k, 10.85 * k) controlPoint2:CGPointMake(50.34 * k, 10.85 * k)];
            [p addCurveToPoint:CGPointMake(51.90 * k, 19.31 * k) controlPoint1:CGPointMake(52.67 * k, 13.26 * k) controlPoint2:CGPointMake(51.95 * k, 16.52 * k)];
            [p addCurveToPoint:CGPointMake(54.28 * k, 19.40 * k) controlPoint1:CGPointMake(52.71 * k, 19.35 * k) controlPoint2:CGPointMake(53.47 * k, 19.35 * k)];
            [p addCurveToPoint:CGPointMake(71.80 * k, 27.35 * k) controlPoint1:CGPointMake(60.96 * k, 20.12 * k) controlPoint2:CGPointMake(66.72 * k, 23.04 * k)];
            [p addCurveToPoint:CGPointMake(71.80 * k, 28.20 * k) controlPoint1:CGPointMake(71.80 * k, 27.65 * k) controlPoint2:CGPointMake(71.80 * k, 27.90 * k)];
            [p addCurveToPoint:CGPointMake(73.49 * k, 29.05 * k) controlPoint1:CGPointMake(72.35 * k, 28.50 * k) controlPoint2:CGPointMake(72.90 * k, 28.75 * k)];
            [p addCurveToPoint:CGPointMake(81.11 * k, 48.10 * k) controlPoint1:CGPointMake(78.19 * k, 34.76 * k) controlPoint2:CGPointMake(81.11 * k, 40.65 * k)];
            [p addCurveToPoint:CGPointMake(84.84 * k, 48.01 * k) controlPoint1:CGPointMake(82.34 * k, 48.05 * k) controlPoint2:CGPointMake(83.57 * k, 48.05 * k)];
            [p addCurveToPoint:CGPointMake(90.00 * k, 49.37 * k) controlPoint1:CGPointMake(88.73 * k, 48.10 * k) controlPoint2:CGPointMake(88.73 * k, 48.10 * k)];
            [p addCurveToPoint:CGPointMake(89.58 * k, 51.48 * k) controlPoint1:CGPointMake(89.87 * k, 50.08 * k) controlPoint2:CGPointMake(89.70 * k, 50.76 * k)];
            [p addCurveToPoint:CGPointMake(81.11 * k, 51.90 * k) controlPoint1:CGPointMake(87.33 * k, 52.58 * k) controlPoint2:CGPointMake(83.57 * k, 51.90 * k)];
            [p addCurveToPoint:CGPointMake(81.11 * k, 55.29 * k) controlPoint1:CGPointMake(81.11 * k, 53.01 * k) controlPoint2:CGPointMake(81.11 * k, 54.15 * k)];
            [p addCurveToPoint:CGPointMake(67.74 * k, 75.69 * k) controlPoint1:CGPointMake(79.50 * k, 63.88 * k) controlPoint2:CGPointMake(74.63 * k, 70.49 * k)];
            [p addCurveToPoint:CGPointMake(51.90 * k, 80.69 * k) controlPoint1:CGPointMake(62.91 * k, 78.57 * k) controlPoint2:CGPointMake(57.58 * k, 80.69 * k)];
            [p addCurveToPoint:CGPointMake(51.99 * k, 84.20 * k) controlPoint1:CGPointMake(51.95 * k, 81.83 * k) controlPoint2:CGPointMake(51.95 * k, 83.02 * k)];
            [p addCurveToPoint:CGPointMake(50.63 * k, 89.15 * k) controlPoint1:CGPointMake(51.90 * k, 87.88 * k) controlPoint2:CGPointMake(51.90 * k, 87.88 * k)];
            [p addCurveToPoint:CGPointMake(48.52 * k, 88.73 * k) controlPoint1:CGPointMake(49.92 * k, 89.03 * k) controlPoint2:CGPointMake(49.24 * k, 88.86 * k)];
            [p addCurveToPoint:CGPointMake(48.10 * k, 80.69 * k) controlPoint1:CGPointMake(47.42 * k, 86.57 * k) controlPoint2:CGPointMake(48.10 * k, 83.06 * k)];
            [p addCurveToPoint:CGPointMake(46.19 * k, 80.60 * k) controlPoint1:CGPointMake(47.46 * k, 80.65 * k) controlPoint2:CGPointMake(46.83 * k, 80.65 * k)];
            [p addCurveToPoint:CGPointMake(24.81 * k, 68.84 * k) controlPoint1:CGPointMake(37.56 * k, 79.54 * k) controlPoint2:CGPointMake(30.32 * k, 75.61 * k)];
            [p addCurveToPoint:CGPointMake(18.89 * k, 51.90 * k) controlPoint1:CGPointMake(21.13 * k, 63.54 * k) controlPoint2:CGPointMake(18.89 * k, 58.42 * k)];
            [p addCurveToPoint:CGPointMake(15.16 * k, 51.95 * k) controlPoint1:CGPointMake(17.66 * k, 51.90 * k) controlPoint2:CGPointMake(16.43 * k, 51.95 * k)];
            [p addCurveToPoint:CGPointMake(10.00 * k, 51.06 * k) controlPoint1:CGPointMake(11.27 * k, 51.90 * k) controlPoint2:CGPointMake(11.27 * k, 51.90 * k)];
            [p addCurveToPoint:CGPointMake(10.00 * k, 48.94 * k) controlPoint1:CGPointMake(10.00 * k, 50.34 * k) controlPoint2:CGPointMake(10.00 * k, 49.66 * k)];
            [p addCurveToPoint:CGPointMake(18.47 * k, 47.67 * k) controlPoint1:CGPointMake(12.41 * k, 47.33 * k) controlPoint2:CGPointMake(15.63 * k, 47.80 * k)];
            [p addCurveToPoint:CGPointMake(18.89 * k, 44.54 * k) controlPoint1:CGPointMake(18.59 * k, 46.61 * k) controlPoint2:CGPointMake(18.76 * k, 45.60 * k)];
            [p addCurveToPoint:CGPointMake(32.26 * k, 24.14 * k) controlPoint1:CGPointMake(20.71 * k, 35.82 * k) controlPoint2:CGPointMake(24.98 * k, 29.22 * k)];
            [p addCurveToPoint:CGPointMake(48.10 * k, 19.31 * k) controlPoint1:CGPointMake(37.34 * k, 21.13 * k) controlPoint2:CGPointMake(42.13 * k, 19.31 * k)];
            [p addCurveToPoint:CGPointMake(48.05 * k, 15.54 * k) controlPoint1:CGPointMake(48.10 * k, 18.08 * k) controlPoint2:CGPointMake(48.05 * k, 16.81 * k)];
            [p addCurveToPoint:CGPointMake(48.94 * k, 10.85 * k) controlPoint1:CGPointMake(48.10 * k, 11.69 * k) controlPoint2:CGPointMake(48.10 * k, 11.69 * k)];
            [p closePath];
            [p moveToPoint:CGPointMake(29.05 * k, 31.59 * k)];
            [p addCurveToPoint:CGPointMake(22.28 * k, 48.10 * k) controlPoint1:CGPointMake(25.24 * k, 36.50 * k) controlPoint2:CGPointMake(22.28 * k, 41.75 * k)];
            [p addCurveToPoint:CGPointMake(31.16 * k, 48.52 * k) controlPoint1:CGPointMake(25.20 * k, 48.22 * k) controlPoint2:CGPointMake(28.16 * k, 48.39 * k)];
            [p addCurveToPoint:CGPointMake(32.01 * k, 50.21 * k) controlPoint1:CGPointMake(31.46 * k, 49.07 * k) controlPoint2:CGPointMake(31.71 * k, 49.62 * k)];
            [p addCurveToPoint:CGPointMake(22.70 * k, 51.90 * k) controlPoint1:CGPointMake(29.64 * k, 52.58 * k) controlPoint2:CGPointMake(25.87 * k, 51.78 * k)];
            [p addCurveToPoint:CGPointMake(30.06 * k, 69.22 * k) controlPoint1:CGPointMake(22.70 * k, 58.97 * k) controlPoint2:CGPointMake(25.41 * k, 63.97 * k)];
            [p addCurveToPoint:CGPointMake(48.10 * k, 76.88 * k) controlPoint1:CGPointMake(35.23 * k, 73.79 * k) controlPoint2:CGPointMake(41.11 * k, 76.88 * k)];
            [p addCurveToPoint:CGPointMake(48.26 * k, 72.90 * k) controlPoint1:CGPointMake(48.14 * k, 75.57 * k) controlPoint2:CGPointMake(48.22 * k, 74.25 * k)];
            [p addCurveToPoint:CGPointMake(48.94 * k, 68.41 * k) controlPoint1:CGPointMake(48.52 * k, 68.84 * k) controlPoint2:CGPointMake(48.52 * k, 68.84 * k)];
            [p addCurveToPoint:CGPointMake(51.06 * k, 68.41 * k) controlPoint1:CGPointMake(49.66 * k, 68.41 * k) controlPoint2:CGPointMake(50.34 * k, 68.41 * k)];
            [p addCurveToPoint:CGPointMake(51.90 * k, 76.88 * k) controlPoint1:CGPointMake(52.20 * k, 70.70 * k) controlPoint2:CGPointMake(51.78 * k, 74.34 * k)];
            [p addCurveToPoint:CGPointMake(69.17 * k, 69.77 * k) controlPoint1:CGPointMake(58.59 * k, 76.88 * k) controlPoint2:CGPointMake(64.14 * k, 73.96 * k)];
            [p addCurveToPoint:CGPointMake(77.30 * k, 55.71 * k) controlPoint1:CGPointMake(73.20 * k, 65.75 * k) controlPoint2:CGPointMake(75.90 * k, 61.30 * k)];
            [p addCurveToPoint:CGPointMake(77.30 * k, 51.90 * k) controlPoint1:CGPointMake(77.30 * k, 54.44 * k) controlPoint2:CGPointMake(77.30 * k, 53.22 * k)];
            [p addCurveToPoint:CGPointMake(69.68 * k, 51.48 * k) controlPoint1:CGPointMake(74.80 * k, 51.78 * k) controlPoint2:CGPointMake(72.26 * k, 51.61 * k)];
            [p addCurveToPoint:CGPointMake(68.84 * k, 49.79 * k) controlPoint1:CGPointMake(69.39 * k, 50.93 * k) controlPoint2:CGPointMake(69.13 * k, 50.38 * k)];
            [p addCurveToPoint:CGPointMake(69.68 * k, 48.52 * k) controlPoint1:CGPointMake(69.13 * k, 49.37 * k) controlPoint2:CGPointMake(69.39 * k, 48.94 * k)];
            [p addCurveToPoint:CGPointMake(77.30 * k, 48.10 * k) controlPoint1:CGPointMake(72.22 * k, 48.31 * k) controlPoint2:CGPointMake(74.76 * k, 48.18 * k)];
            [p addCurveToPoint:CGPointMake(69.77 * k, 30.61 * k) controlPoint1:CGPointMake(77.30 * k, 40.94 * k) controlPoint2:CGPointMake(74.47 * k, 35.82 * k)];
            [p addCurveToPoint:CGPointMake(51.90 * k, 23.12 * k) controlPoint1:CGPointMake(64.52 * k, 25.87 * k) controlPoint2:CGPointMake(59.02 * k, 23.12 * k)];
            [p addCurveToPoint:CGPointMake(51.48 * k, 31.16 * k) controlPoint1:CGPointMake(51.78 * k, 25.79 * k) controlPoint2:CGPointMake(51.61 * k, 28.41 * k)];
            [p addCurveToPoint:CGPointMake(48.52 * k, 32.01 * k) controlPoint1:CGPointMake(49.79 * k, 32.01 * k) controlPoint2:CGPointMake(49.79 * k, 32.01 * k)];
            [p addCurveToPoint:CGPointMake(48.10 * k, 23.12 * k) controlPoint1:CGPointMake(48.43 * k, 30.53 * k) controlPoint2:CGPointMake(48.43 * k, 30.53 * k)];
            [p addCurveToPoint:CGPointMake(29.05 * k, 31.59 * k) controlPoint1:CGPointMake(40.35 * k, 23.12 * k) controlPoint2:CGPointMake(34.63 * k, 26.42 * k)];
            [p closePath];
            [p moveToPoint:CGPointMake(55.71 * k, 40.48 * k)];
            [p addCurveToPoint:CGPointMake(61.22 * k, 47.67 * k) controlPoint1:CGPointMake(58.76 * k, 42.80 * k) controlPoint2:CGPointMake(59.61 * k, 44.03 * k)];
            [p addCurveToPoint:CGPointMake(57.83 * k, 58.68 * k) controlPoint1:CGPointMake(61.56 * k, 52.33 * k) controlPoint2:CGPointMake(60.79 * k, 54.95 * k)];
            [p addCurveToPoint:CGPointMake(47.67 * k, 61.22 * k) controlPoint1:CGPointMake(53.81 * k, 61.17 * k) controlPoint2:CGPointMake(52.37 * k, 61.43 * k)];
            [p addCurveToPoint:CGPointMake(39.63 * k, 54.02 * k) controlPoint1:CGPointMake(43.65 * k, 59.44 * k) controlPoint2:CGPointMake(41.62 * k, 58.00 * k)];
            [p addCurveToPoint:CGPointMake(40.48 * k, 45.13 * k) controlPoint1:CGPointMake(39.08 * k, 50.38 * k) controlPoint2:CGPointMake(39.25 * k, 48.77 * k)];
            [p addCurveToPoint:CGPointMake(55.71 * k, 40.48 * k) controlPoint1:CGPointMake(44.79 * k, 39.38 * k) controlPoint2:CGPointMake(48.81 * k, 38.19 * k)];
            [p closePath];
            [p moveToPoint:CGPointMake(45.13 * k, 44.71 * k)];
            [p addCurveToPoint:CGPointMake(43.02 * k, 52.33 * k) controlPoint1:CGPointMake(43.02 * k, 48.10 * k) controlPoint2:CGPointMake(43.02 * k, 48.10 * k)];
            [p addCurveToPoint:CGPointMake(47.67 * k, 57.41 * k) controlPoint1:CGPointMake(45.22 * k, 56.18 * k) controlPoint2:CGPointMake(45.22 * k, 56.18 * k)];
            [p addCurveToPoint:CGPointMake(55.71 * k, 55.71 * k) controlPoint1:CGPointMake(51.23 * k, 57.62 * k) controlPoint2:CGPointMake(52.54 * k, 57.53 * k)];
            [p addCurveToPoint:CGPointMake(57.41 * k, 47.67 * k) controlPoint1:CGPointMake(57.53 * k, 52.54 * k) controlPoint2:CGPointMake(57.70 * k, 51.23 * k)];
            [p addCurveToPoint:CGPointMake(52.33 * k, 43.02 * k) controlPoint1:CGPointMake(54.87 * k, 43.86 * k) controlPoint2:CGPointMake(54.87 * k, 43.86 * k)];
            [p addCurveToPoint:CGPointMake(45.13 * k, 44.71 * k) controlPoint1:CGPointMake(48.52 * k, 43.02 * k) controlPoint2:CGPointMake(48.52 * k, 43.02 * k)];
            [p closePath];
            break;

        case kSword:
            // RB sword — traced from the user's image (275 pts, 4 subpaths).
            [p moveToPoint:CGPointMake(80.79 * k, 18.57 * k)];
            [p addCurveToPoint:CGPointMake(80.00 * k, 25.50 * k) controlPoint1:CGPointMake(81.97 * k, 20.96 * k) controlPoint2:CGPointMake(80.75 * k, 23.03 * k)];
            [p addCurveToPoint:CGPointMake(79.11 * k, 28.53 * k) controlPoint1:CGPointMake(79.72 * k, 26.50 * k) controlPoint2:CGPointMake(79.43 * k, 27.50 * k)];
            [p addCurveToPoint:CGPointMake(72.57 * k, 37.14 * k) controlPoint1:CGPointMake(77.82 * k, 32.53 * k) controlPoint2:CGPointMake(75.68 * k, 34.32 * k)];
            [p addCurveToPoint:CGPointMake(68.15 * k, 41.61 * k) controlPoint1:CGPointMake(71.11 * k, 38.61 * k) controlPoint2:CGPointMake(69.61 * k, 40.11 * k)];
            [p addCurveToPoint:CGPointMake(64.97 * k, 44.79 * k) controlPoint1:CGPointMake(67.07 * k, 42.64 * k) controlPoint2:CGPointMake(66.00 * k, 43.71 * k)];
            [p addCurveToPoint:CGPointMake(63.36 * k, 46.39 * k) controlPoint1:CGPointMake(64.43 * k, 45.32 * k) controlPoint2:CGPointMake(63.89 * k, 45.86 * k)];
            [p addCurveToPoint:CGPointMake(61.79 * k, 47.96 * k) controlPoint1:CGPointMake(62.82 * k, 46.89 * k) controlPoint2:CGPointMake(62.32 * k, 47.43 * k)];
            [p addCurveToPoint:CGPointMake(60.39 * k, 49.39 * k) controlPoint1:CGPointMake(61.32 * k, 48.43 * k) controlPoint2:CGPointMake(60.86 * k, 48.89 * k)];
            [p addCurveToPoint:CGPointMake(56.14 * k, 53.21 * k) controlPoint1:CGPointMake(59.00 * k, 50.71 * k) controlPoint2:CGPointMake(57.57 * k, 51.96 * k)];
            [p addCurveToPoint:CGPointMake(51.32 * k, 57.89 * k) controlPoint1:CGPointMake(54.54 * k, 54.75 * k) controlPoint2:CGPointMake(52.93 * k, 56.32 * k)];
            [p addCurveToPoint:CGPointMake(48.79 * k, 60.36 * k) controlPoint1:CGPointMake(50.50 * k, 58.68 * k) controlPoint2:CGPointMake(49.64 * k, 59.50 * k)];
            [p addCurveToPoint:CGPointMake(46.86 * k, 64.64 * k) controlPoint1:CGPointMake(46.86 * k, 62.50 * k) controlPoint2:CGPointMake(46.86 * k, 62.50 * k)];
            [p addCurveToPoint:CGPointMake(51.50 * k, 69.29 * k) controlPoint1:CGPointMake(48.36 * k, 66.25 * k) controlPoint2:CGPointMake(49.89 * k, 67.79 * k)];
            [p addCurveToPoint:CGPointMake(52.57 * k, 70.36 * k) controlPoint1:CGPointMake(51.86 * k, 69.65 * k) controlPoint2:CGPointMake(52.21 * k, 70.00 * k)];
            [p addCurveToPoint:CGPointMake(51.86 * k, 72.50 * k) controlPoint1:CGPointMake(52.21 * k, 72.15 * k) controlPoint2:CGPointMake(52.21 * k, 72.15 * k)];
            [p addCurveToPoint:CGPointMake(48.71 * k, 71.25 * k) controlPoint1:CGPointMake(50.07 * k, 72.50 * k) controlPoint2:CGPointMake(50.07 * k, 72.50 * k)];
            [p addCurveToPoint:CGPointMake(45.75 * k, 68.04 * k) controlPoint1:CGPointMake(47.75 * k, 70.18 * k) controlPoint2:CGPointMake(46.75 * k, 69.11 * k)];
            [p addCurveToPoint:CGPointMake(42.21 * k, 66.79 * k) controlPoint1:CGPointMake(44.36 * k, 66.79 * k) controlPoint2:CGPointMake(44.36 * k, 66.79 * k)];
            [p addCurveToPoint:CGPointMake(39.39 * k, 69.50 * k) controlPoint1:CGPointMake(40.86 * k, 67.97 * k) controlPoint2:CGPointMake(40.86 * k, 67.97 * k)];
            [p addCurveToPoint:CGPointMake(34.96 * k, 73.82 * k) controlPoint1:CGPointMake(37.96 * k, 71.00 * k) controlPoint2:CGPointMake(36.53 * k, 72.47 * k)];
            [p addCurveToPoint:CGPointMake(30.78 * k, 78.93 * k) controlPoint1:CGPointMake(33.25 * k, 75.36 * k) controlPoint2:CGPointMake(32.07 * k, 77.00 * k)];
            [p addCurveToPoint:CGPointMake(24.00 * k, 81.43 * k) controlPoint1:CGPointMake(28.28 * k, 81.00 * k) controlPoint2:CGPointMake(27.25 * k, 81.43 * k)];
            [p addCurveToPoint:CGPointMake(18.64 * k, 77.50 * k) controlPoint1:CGPointMake(21.17 * k, 80.36 * k) controlPoint2:CGPointMake(20.39 * k, 79.79 * k)];
            [p addCurveToPoint:CGPointMake(18.28 * k, 72.15 * k) controlPoint1:CGPointMake(18.03 * k, 75.72 * k) controlPoint2:CGPointMake(18.17 * k, 74.00 * k)];
            [p addCurveToPoint:CGPointMake(23.64 * k, 67.15 * k) controlPoint1:CGPointMake(19.78 * k, 69.54 * k) controlPoint2:CGPointMake(20.85 * k, 68.25 * k)];
            [p addCurveToPoint:CGPointMake(26.14 * k, 66.79 * k) controlPoint1:CGPointMake(24.46 * k, 67.04 * k) controlPoint2:CGPointMake(25.28 * k, 66.89 * k)];
            [p addCurveToPoint:CGPointMake(30.21 * k, 62.93 * k) controlPoint1:CGPointMake(28.10 * k, 65.11 * k) controlPoint2:CGPointMake(28.10 * k, 65.11 * k)];
            [p addCurveToPoint:CGPointMake(32.35 * k, 60.82 * k) controlPoint1:CGPointMake(30.93 * k, 62.25 * k) controlPoint2:CGPointMake(31.64 * k, 61.54 * k)];
            [p addCurveToPoint:CGPointMake(34.00 * k, 57.14 * k) controlPoint1:CGPointMake(34.00 * k, 58.93 * k) controlPoint2:CGPointMake(34.00 * k, 58.93 * k)];
            [p addCurveToPoint:CGPointMake(29.21 * k, 52.54 * k) controlPoint1:CGPointMake(32.46 * k, 55.54 * k) controlPoint2:CGPointMake(30.85 * k, 54.04 * k)];
            [p addCurveToPoint:CGPointMake(27.93 * k, 51.07 * k) controlPoint1:CGPointMake(28.78 * k, 52.07 * k) controlPoint2:CGPointMake(28.35 * k, 51.57 * k)];
            [p addCurveToPoint:CGPointMake(28.28 * k, 48.93 * k) controlPoint1:CGPointMake(28.03 * k, 50.36 * k) controlPoint2:CGPointMake(28.18 * k, 49.64 * k)];
            [p addCurveToPoint:CGPointMake(30.07 * k, 48.57 * k) controlPoint1:CGPointMake(28.57 * k, 48.86 * k) controlPoint2:CGPointMake(28.57 * k, 48.86 * k)];
            [p addCurveToPoint:CGPointMake(34.36 * k, 52.50 * k) controlPoint1:CGPointMake(31.60 * k, 49.79 * k) controlPoint2:CGPointMake(32.96 * k, 51.11 * k)];
            [p addCurveToPoint:CGPointMake(36.86 * k, 52.50 * k) controlPoint1:CGPointMake(35.18 * k, 52.50 * k) controlPoint2:CGPointMake(36.00 * k, 52.50 * k)];
            [p addCurveToPoint:CGPointMake(37.57 * k, 51.07 * k) controlPoint1:CGPointMake(37.11 * k, 52.04 * k) controlPoint2:CGPointMake(37.32 * k, 51.57 * k)];
            [p addCurveToPoint:CGPointMake(39.36 * k, 49.64 * k) controlPoint1:CGPointMake(38.18 * k, 50.61 * k) controlPoint2:CGPointMake(38.75 * k, 50.14 * k)];
            [p addCurveToPoint:CGPointMake(40.78 * k, 47.86 * k) controlPoint1:CGPointMake(39.82 * k, 49.04 * k) controlPoint2:CGPointMake(40.28 * k, 48.46 * k)];
            [p addCurveToPoint:CGPointMake(42.00 * k, 46.82 * k) controlPoint1:CGPointMake(41.18 * k, 47.50 * k) controlPoint2:CGPointMake(41.57 * k, 47.18 * k)];
            [p addCurveToPoint:CGPointMake(48.71 * k, 40.11 * k) controlPoint1:CGPointMake(44.36 * k, 44.71 * k) controlPoint2:CGPointMake(46.54 * k, 42.39 * k)];
            [p addCurveToPoint:CGPointMake(53.36 * k, 35.39 * k) controlPoint1:CGPointMake(50.25 * k, 38.53 * k) controlPoint2:CGPointMake(51.82 * k, 36.96 * k)];
            [p addCurveToPoint:CGPointMake(56.50 * k, 32.10 * k) controlPoint1:CGPointMake(54.39 * k, 34.28 * k) controlPoint2:CGPointMake(55.46 * k, 33.21 * k)];
            [p addCurveToPoint:CGPointMake(61.11 * k, 27.39 * k) controlPoint1:CGPointMake(58.04 * k, 30.53 * k) controlPoint2:CGPointMake(59.57 * k, 28.96 * k)];
            [p addCurveToPoint:CGPointMake(62.50 * k, 25.89 * k) controlPoint1:CGPointMake(61.57 * k, 26.89 * k) controlPoint2:CGPointMake(62.04 * k, 26.39 * k)];
            [p addCurveToPoint:CGPointMake(74.72 * k, 19.64 * k) controlPoint1:CGPointMake(66.18 * k, 22.21 * k) controlPoint2:CGPointMake(69.72 * k, 20.85 * k)];
            [p addCurveToPoint:CGPointMake(76.79 * k, 19.03 * k) controlPoint1:CGPointMake(75.07 * k, 19.53 * k) controlPoint2:CGPointMake(75.07 * k, 19.53 * k)];
            [p addCurveToPoint:CGPointMake(80.79 * k, 18.57 * k) controlPoint1:CGPointMake(78.65 * k, 18.57 * k) controlPoint2:CGPointMake(78.65 * k, 18.57 * k)];
            [p closePath];
            [p moveToPoint:CGPointMake(63.32 * k, 29.43 * k)];
            [p addCurveToPoint:CGPointMake(61.39 * k, 31.39 * k) controlPoint1:CGPointMake(63.00 * k, 29.75 * k) controlPoint2:CGPointMake(63.00 * k, 29.75 * k)];
            [p addCurveToPoint:CGPointMake(59.39 * k, 33.43 * k) controlPoint1:CGPointMake(60.75 * k, 32.07 * k) controlPoint2:CGPointMake(60.07 * k, 32.71 * k)];
            [p addCurveToPoint:CGPointMake(55.21 * k, 37.64 * k) controlPoint1:CGPointMake(58.00 * k, 34.82 * k) controlPoint2:CGPointMake(56.61 * k, 36.25 * k)];
            [p addCurveToPoint:CGPointMake(48.79 * k, 44.14 * k) controlPoint1:CGPointMake(53.07 * k, 39.82 * k) controlPoint2:CGPointMake(50.93 * k, 42.00 * k)];
            [p addCurveToPoint:CGPointMake(44.71 * k, 48.25 * k) controlPoint1:CGPointMake(47.43 * k, 45.50 * k) controlPoint2:CGPointMake(46.07 * k, 46.89 * k)];
            [p addCurveToPoint:CGPointMake(42.75 * k, 50.21 * k) controlPoint1:CGPointMake(44.07 * k, 48.89 * k) controlPoint2:CGPointMake(43.43 * k, 49.54 * k)];
            [p addCurveToPoint:CGPointMake(40.96 * k, 52.04 * k) controlPoint1:CGPointMake(42.18 * k, 50.82 * k) controlPoint2:CGPointMake(41.57 * k, 51.43 * k)];
            [p addCurveToPoint:CGPointMake(39.39 * k, 53.64 * k) controlPoint1:CGPointMake(40.46 * k, 52.57 * k) controlPoint2:CGPointMake(39.93 * k, 53.11 * k)];
            [p addCurveToPoint:CGPointMake(38.28 * k, 56.79 * k) controlPoint1:CGPointMake(38.28 * k, 55.00 * k) controlPoint2:CGPointMake(38.28 * k, 55.00 * k)];
            [p addCurveToPoint:CGPointMake(41.86 * k, 60.36 * k) controlPoint1:CGPointMake(39.93 * k, 58.68 * k) controlPoint2:CGPointMake(39.93 * k, 58.68 * k)];
            [p addCurveToPoint:CGPointMake(48.64 * k, 56.43 * k) controlPoint1:CGPointMake(45.36 * k, 60.36 * k) controlPoint2:CGPointMake(46.21 * k, 58.86 * k)];
            [p addCurveToPoint:CGPointMake(50.61 * k, 54.50 * k) controlPoint1:CGPointMake(49.29 * k, 55.79 * k) controlPoint2:CGPointMake(49.93 * k, 55.18 * k)];
            [p addCurveToPoint:CGPointMake(52.57 * k, 52.54 * k) controlPoint1:CGPointMake(51.25 * k, 53.86 * k) controlPoint2:CGPointMake(51.89 * k, 53.21 * k)];
            [p addCurveToPoint:CGPointMake(54.71 * k, 50.36 * k) controlPoint1:CGPointMake(52.93 * k, 52.18 * k) controlPoint2:CGPointMake(52.93 * k, 52.18 * k)];
            [p addCurveToPoint:CGPointMake(56.93 * k, 48.14 * k) controlPoint1:CGPointMake(55.07 * k, 50.00 * k) controlPoint2:CGPointMake(55.07 * k, 50.00 * k)];
            [p addCurveToPoint:CGPointMake(61.36 * k, 43.71 * k) controlPoint1:CGPointMake(58.43 * k, 46.64 * k) controlPoint2:CGPointMake(59.89 * k, 45.18 * k)];
            [p addCurveToPoint:CGPointMake(63.32 * k, 41.71 * k) controlPoint1:CGPointMake(62.00 * k, 43.03 * k) controlPoint2:CGPointMake(62.64 * k, 42.39 * k)];
            [p addCurveToPoint:CGPointMake(67.93 * k, 37.50 * k) controlPoint1:CGPointMake(64.82 * k, 40.25 * k) controlPoint2:CGPointMake(66.32 * k, 38.86 * k)];
            [p addCurveToPoint:CGPointMake(71.25 * k, 34.21 * k) controlPoint1:CGPointMake(69.04 * k, 36.39 * k) controlPoint2:CGPointMake(70.15 * k, 35.32 * k)];
            [p addCurveToPoint:CGPointMake(72.97 * k, 32.50 * k) controlPoint1:CGPointMake(71.54 * k, 33.93 * k) controlPoint2:CGPointMake(71.54 * k, 33.93 * k)];
            [p addCurveToPoint:CGPointMake(74.36 * k, 31.07 * k) controlPoint1:CGPointMake(73.43 * k, 32.03 * k) controlPoint2:CGPointMake(73.90 * k, 31.57 * k)];
            [p addCurveToPoint:CGPointMake(75.43 * k, 30.00 * k) controlPoint1:CGPointMake(74.72 * k, 30.71 * k) controlPoint2:CGPointMake(75.07 * k, 30.35 * k)];
            [p addCurveToPoint:CGPointMake(76.86 * k, 22.85 * k) controlPoint1:CGPointMake(76.32 * k, 27.46 * k) controlPoint2:CGPointMake(76.86 * k, 25.53 * k)];
            [p addCurveToPoint:CGPointMake(63.32 * k, 29.43 * k) controlPoint1:CGPointMake(70.75 * k, 22.85 * k) controlPoint2:CGPointMake(67.54 * k, 25.25 * k)];
            [p closePath];
            [p moveToPoint:CGPointMake(36.50 * k, 60.72 * k)];
            [p addCurveToPoint:CGPointMake(34.71 * k, 62.86 * k) controlPoint1:CGPointMake(35.89 * k, 61.43 * k) controlPoint2:CGPointMake(35.32 * k, 62.14 * k)];
            [p addCurveToPoint:CGPointMake(32.57 * k, 64.64 * k) controlPoint1:CGPointMake(34.00 * k, 63.47 * k) controlPoint2:CGPointMake(33.28 * k, 64.04 * k)];
            [p addCurveToPoint:CGPointMake(32.57 * k, 65.36 * k) controlPoint1:CGPointMake(32.57 * k, 64.89 * k) controlPoint2:CGPointMake(32.57 * k, 65.11 * k)];
            [p addCurveToPoint:CGPointMake(31.14 * k, 66.07 * k) controlPoint1:CGPointMake(32.32 * k, 65.47 * k) controlPoint2:CGPointMake(32.32 * k, 65.47 * k)];
            [p addCurveToPoint:CGPointMake(30.07 * k, 67.15 * k) controlPoint1:CGPointMake(30.78 * k, 66.43 * k) controlPoint2:CGPointMake(30.43 * k, 66.79 * k)];
            [p addCurveToPoint:CGPointMake(31.50 * k, 70.72 * k) controlPoint1:CGPointMake(30.07 * k, 68.93 * k) controlPoint2:CGPointMake(30.07 * k, 68.93 * k)];
            [p addCurveToPoint:CGPointMake(36.78 * k, 67.90 * k) controlPoint1:CGPointMake(34.32 * k, 70.72 * k) controlPoint2:CGPointMake(34.82 * k, 69.82 * k)];
            [p addCurveToPoint:CGPointMake(38.43 * k, 66.29 * k) controlPoint1:CGPointMake(37.07 * k, 67.61 * k) controlPoint2:CGPointMake(37.07 * k, 67.61 * k)];
            [p addCurveToPoint:CGPointMake(40.07 * k, 64.64 * k) controlPoint1:CGPointMake(39.71 * k, 65.00 * k) controlPoint2:CGPointMake(39.71 * k, 65.00 * k)];
            [p addCurveToPoint:CGPointMake(40.07 * k, 62.50 * k) controlPoint1:CGPointMake(40.07 * k, 63.93 * k) controlPoint2:CGPointMake(40.07 * k, 63.22 * k)];
            [p addCurveToPoint:CGPointMake(38.28 * k, 60.72 * k) controlPoint1:CGPointMake(39.46 * k, 61.89 * k) controlPoint2:CGPointMake(38.89 * k, 61.32 * k)];
            [p addCurveToPoint:CGPointMake(36.50 * k, 60.72 * k) controlPoint1:CGPointMake(37.68 * k, 60.72 * k) controlPoint2:CGPointMake(37.11 * k, 60.72 * k)];
            [p closePath];
            [p moveToPoint:CGPointMake(21.85 * k, 71.79 * k)];
            [p addCurveToPoint:CGPointMake(21.14 * k, 75.36 * k) controlPoint1:CGPointMake(21.14 * k, 73.22 * k) controlPoint2:CGPointMake(21.14 * k, 73.22 * k)];
            [p addCurveToPoint:CGPointMake(24.00 * k, 78.22 * k) controlPoint1:CGPointMake(22.57 * k, 77.50 * k) controlPoint2:CGPointMake(22.57 * k, 77.50 * k)];
            [p addCurveToPoint:CGPointMake(29.00 * k, 76.43 * k) controlPoint1:CGPointMake(26.85 * k, 78.22 * k) controlPoint2:CGPointMake(26.85 * k, 78.22 * k)];
            [p addCurveToPoint:CGPointMake(29.35 * k, 72.86 * k) controlPoint1:CGPointMake(29.35 * k, 75.72 * k) controlPoint2:CGPointMake(29.35 * k, 75.72 * k)];
            [p addCurveToPoint:CGPointMake(27.21 * k, 70.36 * k) controlPoint1:CGPointMake(28.28 * k, 71.07 * k) controlPoint2:CGPointMake(28.28 * k, 71.07 * k)];
            [p addCurveToPoint:CGPointMake(21.85 * k, 71.79 * k) controlPoint1:CGPointMake(23.64 * k, 70.36 * k) controlPoint2:CGPointMake(23.64 * k, 70.36 * k)];
            [p closePath];
            break;

        case kMap:
            // Select map — traced from the user's image (287 pts, 4 subpaths).
            [p moveToPoint:CGPointMake(40.28 * k, 21.95 * k)];
            [p addCurveToPoint:CGPointMake(45.89 * k, 24.94 * k) controlPoint1:CGPointMake(42.15 * k, 22.92 * k) controlPoint2:CGPointMake(44.02 * k, 23.93 * k)];
            [p addCurveToPoint:CGPointMake(51.87 * k, 27.93 * k) controlPoint1:CGPointMake(47.87 * k, 25.95 * k) controlPoint2:CGPointMake(49.89 * k, 26.92 * k)];
            [p addCurveToPoint:CGPointMake(53.81 * k, 28.94 * k) controlPoint1:CGPointMake(52.50 * k, 28.27 * k) controlPoint2:CGPointMake(53.14 * k, 28.60 * k)];
            [p addCurveToPoint:CGPointMake(55.83 * k, 29.99 * k) controlPoint1:CGPointMake(54.48 * k, 29.28 * k) controlPoint2:CGPointMake(55.12 * k, 29.65 * k)];
            [p addCurveToPoint:CGPointMake(57.66 * k, 30.96 * k) controlPoint1:CGPointMake(56.43 * k, 30.32 * k) controlPoint2:CGPointMake(57.03 * k, 30.62 * k)];
            [p addCurveToPoint:CGPointMake(61.96 * k, 31.67 * k) controlPoint1:CGPointMake(59.34 * k, 31.67 * k) controlPoint2:CGPointMake(59.34 * k, 31.67 * k)];
            [p addCurveToPoint:CGPointMake(66.56 * k, 29.35 * k) controlPoint1:CGPointMake(63.53 * k, 30.96 * k) controlPoint2:CGPointMake(65.06 * k, 30.17 * k)];
            [p addCurveToPoint:CGPointMake(69.25 * k, 27.93 * k) controlPoint1:CGPointMake(67.45 * k, 28.87 * k) controlPoint2:CGPointMake(68.35 * k, 28.42 * k)];
            [p addCurveToPoint:CGPointMake(72.05 * k, 26.44 * k) controlPoint1:CGPointMake(69.73 * k, 27.67 * k) controlPoint2:CGPointMake(69.73 * k, 27.67 * k)];
            [p addCurveToPoint:CGPointMake(77.43 * k, 23.67 * k) controlPoint1:CGPointMake(73.84 * k, 25.50 * k) controlPoint2:CGPointMake(75.64 * k, 24.57 * k)];
            [p addCurveToPoint:CGPointMake(79.82 * k, 22.44 * k) controlPoint1:CGPointMake(77.80 * k, 23.45 * k) controlPoint2:CGPointMake(77.80 * k, 23.45 * k)];
            [p addCurveToPoint:CGPointMake(83.63 * k, 21.95 * k) controlPoint1:CGPointMake(81.77 * k, 21.58 * k) controlPoint2:CGPointMake(81.77 * k, 21.58 * k)];
            [p addCurveToPoint:CGPointMake(84.49 * k, 26.81 * k) controlPoint1:CGPointMake(84.94 * k, 23.26 * k) controlPoint2:CGPointMake(84.49 * k, 25.05 * k)];
            [p addCurveToPoint:CGPointMake(84.53 * k, 29.46 * k) controlPoint1:CGPointMake(84.49 * k, 27.67 * k) controlPoint2:CGPointMake(84.49 * k, 28.57 * k)];
            [p addCurveToPoint:CGPointMake(84.53 * k, 32.38 * k) controlPoint1:CGPointMake(84.53 * k, 30.44 * k) controlPoint2:CGPointMake(84.53 * k, 31.37 * k)];
            [p addCurveToPoint:CGPointMake(84.53 * k, 35.33 * k) controlPoint1:CGPointMake(84.53 * k, 33.35 * k) controlPoint2:CGPointMake(84.53 * k, 34.32 * k)];
            [p addCurveToPoint:CGPointMake(84.53 * k, 41.50 * k) controlPoint1:CGPointMake(84.53 * k, 37.39 * k) controlPoint2:CGPointMake(84.53 * k, 39.44 * k)];
            [p addCurveToPoint:CGPointMake(84.57 * k, 51.03 * k) controlPoint1:CGPointMake(84.53 * k, 44.67 * k) controlPoint2:CGPointMake(84.57 * k, 47.85 * k)];
            [p addCurveToPoint:CGPointMake(84.61 * k, 57.04 * k) controlPoint1:CGPointMake(84.57 * k, 53.05 * k) controlPoint2:CGPointMake(84.61 * k, 55.03 * k)];
            [p addCurveToPoint:CGPointMake(84.61 * k, 59.92 * k) controlPoint1:CGPointMake(84.61 * k, 57.98 * k) controlPoint2:CGPointMake(84.61 * k, 58.95 * k)];
            [p addCurveToPoint:CGPointMake(84.61 * k, 62.58 * k) controlPoint1:CGPointMake(84.61 * k, 60.82 * k) controlPoint2:CGPointMake(84.61 * k, 61.68 * k)];
            [p addCurveToPoint:CGPointMake(84.61 * k, 64.97 * k) controlPoint1:CGPointMake(84.61 * k, 63.36 * k) controlPoint2:CGPointMake(84.61 * k, 64.15 * k)];
            [p addCurveToPoint:CGPointMake(82.51 * k, 68.29 * k) controlPoint1:CGPointMake(84.38 * k, 66.80 * k) controlPoint2:CGPointMake(84.38 * k, 66.80 * k)];
            [p addCurveToPoint:CGPointMake(78.48 * k, 70.24 * k) controlPoint1:CGPointMake(81.17 * k, 68.97 * k) controlPoint2:CGPointMake(79.82 * k, 69.64 * k)];
            [p addCurveToPoint:CGPointMake(70.78 * k, 73.97 * k) controlPoint1:CGPointMake(75.90 * k, 71.47 * k) controlPoint2:CGPointMake(73.32 * k, 72.70 * k)];
            [p addCurveToPoint:CGPointMake(67.94 * k, 75.39 * k) controlPoint1:CGPointMake(70.33 * k, 74.20 * k) controlPoint2:CGPointMake(70.33 * k, 74.20 * k)];
            [p addCurveToPoint:CGPointMake(66.26 * k, 76.25 * k) controlPoint1:CGPointMake(67.38 * k, 75.69 * k) controlPoint2:CGPointMake(66.82 * k, 75.95 * k)];
            [p addCurveToPoint:CGPointMake(58.97 * k, 78.01 * k) controlPoint1:CGPointMake(61.88 * k, 78.42 * k) controlPoint2:CGPointMake(61.88 * k, 78.42 * k)];
            [p addCurveToPoint:CGPointMake(55.12 * k, 76.14 * k) controlPoint1:CGPointMake(57.66 * k, 77.41 * k) controlPoint2:CGPointMake(56.39 * k, 76.78 * k)];
            [p addCurveToPoint:CGPointMake(52.88 * k, 74.98 * k) controlPoint1:CGPointMake(54.37 * k, 75.77 * k) controlPoint2:CGPointMake(53.63 * k, 75.36 * k)];
            [p addCurveToPoint:CGPointMake(50.52 * k, 73.75 * k) controlPoint1:CGPointMake(52.50 * k, 74.76 * k) controlPoint2:CGPointMake(52.50 * k, 74.76 * k)];
            [p addCurveToPoint:CGPointMake(48.21 * k, 72.55 * k) controlPoint1:CGPointMake(49.78 * k, 73.38 * k) controlPoint2:CGPointMake(48.99 * k, 72.97 * k)];
            [p addCurveToPoint:CGPointMake(43.91 * k, 70.31 * k) controlPoint1:CGPointMake(46.79 * k, 71.81 * k) controlPoint2:CGPointMake(45.33 * k, 71.06 * k)];
            [p addCurveToPoint:CGPointMake(36.92 * k, 68.67 * k) controlPoint1:CGPointMake(39.98 * k, 68.29 * k) controlPoint2:CGPointMake(39.98 * k, 68.29 * k)];
            [p addCurveToPoint:CGPointMake(32.02 * k, 71.06 * k) controlPoint1:CGPointMake(35.28 * k, 69.41 * k) controlPoint2:CGPointMake(33.63 * k, 70.24 * k)];
            [p addCurveToPoint:CGPointMake(21.82 * k, 76.10 * k) controlPoint1:CGPointMake(28.62 * k, 72.82 * k) controlPoint2:CGPointMake(25.26 * k, 74.50 * k)];
            [p addCurveToPoint:CGPointMake(19.84 * k, 77.00 * k) controlPoint1:CGPointMake(21.15 * k, 76.40 * k) controlPoint2:CGPointMake(20.51 * k, 76.70 * k)];
            [p addCurveToPoint:CGPointMake(16.37 * k, 77.64 * k) controlPoint1:CGPointMake(18.23 * k, 77.64 * k) controlPoint2:CGPointMake(18.23 * k, 77.64 * k)];
            [p addCurveToPoint:CGPointMake(15.51 * k, 72.85 * k) controlPoint1:CGPointMake(15.06 * k, 76.33 * k) controlPoint2:CGPointMake(15.51 * k, 74.61 * k)];
            [p addCurveToPoint:CGPointMake(15.51 * k, 70.24 * k) controlPoint1:CGPointMake(15.51 * k, 71.99 * k) controlPoint2:CGPointMake(15.51 * k, 71.13 * k)];
            [p addCurveToPoint:CGPointMake(15.51 * k, 67.40 * k) controlPoint1:CGPointMake(15.51 * k, 69.30 * k) controlPoint2:CGPointMake(15.51 * k, 68.37 * k)];
            [p addCurveToPoint:CGPointMake(15.47 * k, 64.48 * k) controlPoint1:CGPointMake(15.51 * k, 66.42 * k) controlPoint2:CGPointMake(15.51 * k, 65.45 * k)];
            [p addCurveToPoint:CGPointMake(15.47 * k, 58.39 * k) controlPoint1:CGPointMake(15.47 * k, 62.46 * k) controlPoint2:CGPointMake(15.47 * k, 60.41 * k)];
            [p addCurveToPoint:CGPointMake(15.47 * k, 49.05 * k) controlPoint1:CGPointMake(15.47 * k, 55.29 * k) controlPoint2:CGPointMake(15.47 * k, 52.15 * k)];
            [p addCurveToPoint:CGPointMake(15.43 * k, 43.14 * k) controlPoint1:CGPointMake(15.43 * k, 47.07 * k) controlPoint2:CGPointMake(15.43 * k, 45.12 * k)];
            [p addCurveToPoint:CGPointMake(15.43 * k, 40.30 * k) controlPoint1:CGPointMake(15.43 * k, 42.21 * k) controlPoint2:CGPointMake(15.43 * k, 41.27 * k)];
            [p addCurveToPoint:CGPointMake(15.43 * k, 37.69 * k) controlPoint1:CGPointMake(15.43 * k, 39.44 * k) controlPoint2:CGPointMake(15.43 * k, 38.58 * k)];
            [p addCurveToPoint:CGPointMake(15.43 * k, 35.37 * k) controlPoint1:CGPointMake(15.43 * k, 36.90 * k) controlPoint2:CGPointMake(15.43 * k, 36.15 * k)];
            [p addCurveToPoint:CGPointMake(17.11 * k, 32.04 * k) controlPoint1:CGPointMake(15.62 * k, 33.54 * k) controlPoint2:CGPointMake(15.62 * k, 33.54 * k)];
            [p addCurveToPoint:CGPointMake(21.75 * k, 29.84 * k) controlPoint1:CGPointMake(18.64 * k, 31.30 * k) controlPoint2:CGPointMake(20.18 * k, 30.55 * k)];
            [p addCurveToPoint:CGPointMake(31.76 * k, 24.87 * k) controlPoint1:CGPointMake(25.11 * k, 28.31 * k) controlPoint2:CGPointMake(28.44 * k, 26.59 * k)];
            [p addCurveToPoint:CGPointMake(34.19 * k, 23.60 * k) controlPoint1:CGPointMake(32.14 * k, 24.64 * k) controlPoint2:CGPointMake(32.14 * k, 24.64 * k)];
            [p addCurveToPoint:CGPointMake(36.47 * k, 22.40 * k) controlPoint1:CGPointMake(34.94 * k, 23.22 * k) controlPoint2:CGPointMake(35.69 * k, 22.81 * k)];
            [p addCurveToPoint:CGPointMake(40.28 * k, 21.95 * k) controlPoint1:CGPointMake(38.41 * k, 21.58 * k) controlPoint2:CGPointMake(38.41 * k, 21.58 * k)];
            [p closePath];
            [p moveToPoint:CGPointMake(73.17 * k, 29.43 * k)];
            [p addCurveToPoint:CGPointMake(68.65 * k, 31.78 * k) controlPoint1:CGPointMake(71.68 * k, 30.21 * k) controlPoint2:CGPointMake(70.14 * k, 31.00 * k)];
            [p addCurveToPoint:CGPointMake(66.48 * k, 32.94 * k) controlPoint1:CGPointMake(68.27 * k, 31.97 * k) controlPoint2:CGPointMake(68.27 * k, 31.97 * k)];
            [p addCurveToPoint:CGPointMake(62.33 * k, 35.03 * k) controlPoint1:CGPointMake(65.10 * k, 33.65 * k) controlPoint2:CGPointMake(63.72 * k, 34.36 * k)];
            [p addCurveToPoint:CGPointMake(62.33 * k, 73.53 * k) controlPoint1:CGPointMake(62.33 * k, 47.74 * k) controlPoint2:CGPointMake(62.33 * k, 60.45 * k)];
            [p addCurveToPoint:CGPointMake(69.02 * k, 71.13 * k) controlPoint1:CGPointMake(64.95 * k, 73.15 * k) controlPoint2:CGPointMake(66.71 * k, 72.33 * k)];
            [p addCurveToPoint:CGPointMake(79.00 * k, 66.31 * k) controlPoint1:CGPointMake(72.31 * k, 69.45 * k) controlPoint2:CGPointMake(75.64 * k, 67.88 * k)];
            [p addCurveToPoint:CGPointMake(81.39 * k, 64.93 * k) controlPoint1:CGPointMake(81.02 * k, 65.30 * k) controlPoint2:CGPointMake(81.02 * k, 65.30 * k)];
            [p addCurveToPoint:CGPointMake(81.43 * k, 56.48 * k) controlPoint1:CGPointMake(81.43 * k, 62.13 * k) controlPoint2:CGPointMake(81.43 * k, 59.29 * k)];
            [p addCurveToPoint:CGPointMake(81.43 * k, 53.87 * k) controlPoint1:CGPointMake(81.43 * k, 55.62 * k) controlPoint2:CGPointMake(81.43 * k, 54.76 * k)];
            [p addCurveToPoint:CGPointMake(81.43 * k, 45.65 * k) controlPoint1:CGPointMake(81.43 * k, 51.14 * k) controlPoint2:CGPointMake(81.43 * k, 48.41 * k)];
            [p addCurveToPoint:CGPointMake(81.39 * k, 40.12 * k) controlPoint1:CGPointMake(81.43 * k, 43.81 * k) controlPoint2:CGPointMake(81.43 * k, 41.95 * k)];
            [p addCurveToPoint:CGPointMake(81.39 * k, 26.44 * k) controlPoint1:CGPointMake(81.39 * k, 35.56 * k) controlPoint2:CGPointMake(81.39 * k, 31.00 * k)];
            [p addCurveToPoint:CGPointMake(73.17 * k, 29.43 * k) controlPoint1:CGPointMake(78.22 * k, 26.44 * k) controlPoint2:CGPointMake(75.94 * k, 27.97 * k)];
            [p closePath];
            [p moveToPoint:CGPointMake(31.46 * k, 28.64 * k)];
            [p addCurveToPoint:CGPointMake(29.18 * k, 29.76 * k) controlPoint1:CGPointMake(30.72 * k, 29.02 * k) controlPoint2:CGPointMake(29.97 * k, 29.39 * k)];
            [p addCurveToPoint:CGPointMake(26.83 * k, 30.92 * k) controlPoint1:CGPointMake(28.77 * k, 29.95 * k) controlPoint2:CGPointMake(28.77 * k, 29.95 * k)];
            [p addCurveToPoint:CGPointMake(24.62 * k, 32.01 * k) controlPoint1:CGPointMake(26.12 * k, 31.30 * k) controlPoint2:CGPointMake(25.37 * k, 31.63 * k)];
            [p addCurveToPoint:CGPointMake(18.61 * k, 35.41 * k) controlPoint1:CGPointMake(19.47 * k, 34.55 * k) controlPoint2:CGPointMake(19.47 * k, 34.55 * k)];
            [p addCurveToPoint:CGPointMake(18.53 * k, 43.74 * k) controlPoint1:CGPointMake(18.53 * k, 38.17 * k) controlPoint2:CGPointMake(18.53 * k, 40.94 * k)];
            [p addCurveToPoint:CGPointMake(18.53 * k, 46.28 * k) controlPoint1:CGPointMake(18.53 * k, 44.56 * k) controlPoint2:CGPointMake(18.53 * k, 45.42 * k)];
            [p addCurveToPoint:CGPointMake(18.57 * k, 54.32 * k) controlPoint1:CGPointMake(18.53 * k, 48.97 * k) controlPoint2:CGPointMake(18.53 * k, 51.63 * k)];
            [p addCurveToPoint:CGPointMake(18.57 * k, 59.77 * k) controlPoint1:CGPointMake(18.57 * k, 56.15 * k) controlPoint2:CGPointMake(18.57 * k, 57.94 * k)];
            [p addCurveToPoint:CGPointMake(18.61 * k, 73.15 * k) controlPoint1:CGPointMake(18.57 * k, 64.22 * k) controlPoint2:CGPointMake(18.61 * k, 68.70 * k)];
            [p addCurveToPoint:CGPointMake(24.81 * k, 71.13 * k) controlPoint1:CGPointMake(21.11 * k, 72.78 * k) controlPoint2:CGPointMake(22.57 * k, 72.22 * k)];
            [p addCurveToPoint:CGPointMake(26.87 * k, 70.12 * k) controlPoint1:CGPointMake(25.48 * k, 70.80 * k) controlPoint2:CGPointMake(26.16 * k, 70.46 * k)];
            [p addCurveToPoint:CGPointMake(29.00 * k, 69.04 * k) controlPoint1:CGPointMake(27.58 * k, 69.75 * k) controlPoint2:CGPointMake(28.29 * k, 69.41 * k)];
            [p addCurveToPoint:CGPointMake(31.16 * k, 67.96 * k) controlPoint1:CGPointMake(29.71 * k, 68.70 * k) controlPoint2:CGPointMake(30.42 * k, 68.33 * k)];
            [p addCurveToPoint:CGPointMake(37.29 * k, 64.93 * k) controlPoint1:CGPointMake(33.22 * k, 66.95 * k) controlPoint2:CGPointMake(35.24 * k, 65.94 * k)];
            [p addCurveToPoint:CGPointMake(37.29 * k, 26.81 * k) controlPoint1:CGPointMake(37.29 * k, 52.34 * k) controlPoint2:CGPointMake(37.29 * k, 39.78 * k)];
            [p addCurveToPoint:CGPointMake(31.46 * k, 28.64 * k) controlPoint1:CGPointMake(34.94 * k, 26.81 * k) controlPoint2:CGPointMake(33.59 * k, 27.60 * k)];
            [p closePath];
            [p moveToPoint:CGPointMake(40.66 * k, 26.81 * k)];
            [p addCurveToPoint:CGPointMake(40.66 * k, 64.93 * k) controlPoint1:CGPointMake(40.66 * k, 39.41 * k) controlPoint2:CGPointMake(40.66 * k, 51.96 * k)];
            [p addCurveToPoint:CGPointMake(49.25 * k, 69.41 * k) controlPoint1:CGPointMake(43.50 * k, 66.42 * k) controlPoint2:CGPointMake(46.34 * k, 67.88 * k)];
            [p addCurveToPoint:CGPointMake(52.47 * k, 71.13 * k) controlPoint1:CGPointMake(50.30 * k, 69.98 * k) controlPoint2:CGPointMake(51.38 * k, 70.57 * k)];
            [p addCurveToPoint:CGPointMake(58.97 * k, 73.15 * k) controlPoint1:CGPointMake(56.28 * k, 73.15 * k) controlPoint2:CGPointMake(56.28 * k, 73.15 * k)];
            [p addCurveToPoint:CGPointMake(58.97 * k, 35.41 * k) controlPoint1:CGPointMake(58.97 * k, 60.71 * k) controlPoint2:CGPointMake(58.97 * k, 48.22 * k)];
            [p addCurveToPoint:CGPointMake(50.75 * k, 30.92 * k) controlPoint1:CGPointMake(56.24 * k, 33.91 * k) controlPoint2:CGPointMake(53.55 * k, 32.45 * k)];
            [p addCurveToPoint:CGPointMake(48.32 * k, 29.58 * k) controlPoint1:CGPointMake(49.93 * k, 30.47 * k) controlPoint2:CGPointMake(49.14 * k, 30.02 * k)];
            [p addCurveToPoint:CGPointMake(46.45 * k, 28.60 * k) controlPoint1:CGPointMake(47.68 * k, 29.24 * k) controlPoint2:CGPointMake(47.08 * k, 28.94 * k)];
            [p addCurveToPoint:CGPointMake(44.54 * k, 27.56 * k) controlPoint1:CGPointMake(45.81 * k, 28.23 * k) controlPoint2:CGPointMake(45.18 * k, 27.89 * k)];
            [p addCurveToPoint:CGPointMake(40.66 * k, 26.81 * k) controlPoint1:CGPointMake(42.90 * k, 26.81 * k) controlPoint2:CGPointMake(42.90 * k, 26.81 * k)];
            [p closePath];
            break;
        default:
            break;
    }
    return p;
}

// The menu's buttons: a pill (or a small round one for the pins), white outline, filled white when "on".
void style_button(UIButton* b, NSString* title, CGFloat size, BOOL on, UIColor* accent, BOOL round) {
    UIButtonConfiguration* cfg = [UIButtonConfiguration plainButtonConfiguration];
    cfg.contentInsets = round ? NSDirectionalEdgeInsetsZero : NSDirectionalEdgeInsetsMake(5, 11, 5, 11);
    UIColor* base = accent ?: UIColor.whiteColor;
    cfg.titleLineBreakMode = NSLineBreakByTruncatingTail;  // one line, never wrapped
    cfg.attributedTitle = [[NSAttributedString alloc]
        initWithString:title
            attributes:@{
                NSFontAttributeName : [UIFont systemFontOfSize:size weight:UIFontWeightBold],
                NSForegroundColorAttributeName : on ? UIColor.blackColor : base
            }];
    b.configuration = cfg;
    b.backgroundColor = on ? base : white(0.14);
    b.layer.cornerRadius = round ? 13 : 15;
    b.layer.borderWidth = 1.5;
    b.layer.borderColor = (accent ?: white(0.6)).CGColor;
}

}  // namespace

// A control on screen, with what its finger is doing.
@interface TPControl : NSObject
@property(nonatomic) NSInteger index;        // into defs()
@property(nonatomic) float scale;            // its own size, times the overall one
@property(nonatomic) CGPoint fraction;       // its centre as fractions of the screen; x < 0: the default place
@property(nonatomic) BOOL pinned;            // an optional button that is on the screen
@property(nonatomic) BOOL hasOverride;       // the floating left stick: centred where the finger went down
@property(nonatomic) CGPoint touchCentre;
@property(nonatomic, strong) UIView* view;
@property(nonatomic, strong) UIView* thumb;  // a stick's
@property(nonatomic, strong) UILabel* lockLabel;  // the left stick's "run locked"
@property(nonatomic, strong) UILabel* label;
@property(nonatomic, strong) CAShapeLayer* icon;
@property(nonatomic, strong) CAGradientLayer* sheen;  // the brick's soft highlight, top left
@property(nonatomic, strong) UITouch* touch;
@property(nonatomic) BOOL pressed;
@property(nonatomic) BOOL latched;         // a toggling button (RT) held down by a tap
@property(nonatomic) uint32_t dirs;          // D-pad directions held
@property(nonatomic) CGPoint anchor;         // where the finger went down (the D-pad's flick starts there)
@property(nonatomic) CGPoint vec;            // stick position, -1 ... 1, +y up
@end
@implementation TPControl
@end

@interface ScimitarTouchPad : UIView
- (void)updateVisibility;
@end

@implementation ScimitarTouchPad {
    NSArray<TPControl*>* _controls;
    TPControl* _lstick;
    // the camera: a dot under the finger, and a line showing the drag (drag mode) or from where the
    // finger went down (stick mode)
    UIView* _camTrail;
    UIView* _camDot;
    UITouch* _rightTouch;
    CGPoint _rightOrigin;
    CGPoint _rightPrev;  // drag mode: where the finger was on the last move
    CGPoint _rightVec;
    BOOL _cameraDrag;       // the camera is a drag-look, not the spring-centred stick
    float _cameraSensitivity;
    BOOL _cameraInvertY;
    BOOL _dragModeHold;     // drag mode: "hold" (the displacement holds the stick) instead of "follow"
                            // (the camera turns exactly as far as the finger moves)
    // the left stick
    UITouch* _leftTouch;
    CGPoint _leftBegin;
    NSTimeInterval _leftBeginTime;
    NSMutableArray<NSNumber*>* _taps;  // times of the last short taps, for the run lock
    BOOL _locked;
    // the D-pad's wheel
    UIView* _wheel;
    NSArray<UILabel*>* _wheelArrows;
    BOOL _editing, _mouseMode, _haptics, _toggleRT, _fixed, _trail;
    float _scale, _opacity;
    TPControl* _selected;
    TPControl* _dragging;
    UITouch* _dragTouch;
    CGPoint _dragOffset;
    // the menu (the three dots)
    UIView* _drawer;
    UIButton *_mouseButton, *_fixedButton, *_trailButton, *_resetButton, *_cameraButton, *_dragModeButton, *_invertButton;
    UIButton* _panelReset;  // the editor's Reset: only for the selected button
    NSArray<UIButton*>* _pinButtons;
    BOOL _resetArmed;
    NSUInteger _resetGeneration;
    // the editor
    UIView* _panel;
    UISlider *_sizeSlider, *_opacitySlider, *_selectedSlider;
    UILabel* _selectedLabel;
    UIImpactFeedbackGenerator* _haptic;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.multipleTouchEnabled = YES;
    self.backgroundColor = UIColor.clearColor;
    migrate_layout();
    _scale = clamp(pref(kScale, kDefaultScale), 0.6f, 1.6f);
    _opacity = clamp(pref(kOpacity, kDefaultOpacity), 0.15f, 1.0f);
    _haptics = pref(kHaptics, 1) != 0;
    _toggleRT = pref(kToggleRT, 1) != 0;
    _fixed = pref(kFixed, 0) != 0;
    _trail = pref(kTrail, 1) != 0;
    _cameraDrag = ![[NSUserDefaults.standardUserDefaults stringForKey:kCameraMode] isEqualToString:@"stick"];
    _cameraSensitivity = clamp(pref(kCameraSensitivity, 1), 0.25f, 3.0f);
    _cameraInvertY = pref(kCameraInvertY, 0) != 0;
    _dragModeHold = [[NSUserDefaults.standardUserDefaults stringForKey:kDragMode] isEqualToString:@"hold"];
    _taps = [NSMutableArray array];
    _haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];

    NSDictionary* saved = [NSUserDefaults.standardUserDefaults dictionaryForKey:kLayout];
    NSMutableArray<TPControl*>* all = [NSMutableArray array];
    for (size_t i = 0; i < defs().size(); i++) {
        TPControl* c = [TPControl new];
        c.index = (NSInteger)i;
        c.scale = 1;
        c.fraction = CGPointMake(-1, -1);
        NSDictionary* s = saved[@(defs()[i].name)];
        if ([s isKindOfClass:NSDictionary.class]) {
            if (s[@"x"] && s[@"y"]) c.fraction = CGPointMake(clamp([s[@"x"] floatValue], 0, 1), clamp([s[@"y"] floatValue], 0, 1));
            if (s[@"s"]) c.scale = clamp([s[@"s"] floatValue], 0.5f, 2.0f);
            if (s[@"p"]) c.pinned = [s[@"p"] boolValue];
        }
        [self buildViews:c];
        [all addObject:c];
        if (defs()[i].kind == kStick) _lstick = c;
    }
    _controls = all;

    _camTrail = [UIView new];
    _camTrail.userInteractionEnabled = NO;
    _camTrail.hidden = YES;
    _camTrail.backgroundColor = white(0.45);
    _camTrail.layer.anchorPoint = CGPointMake(0, 0.5);
    [self addSubview:_camTrail];
    _camDot = [UIView new];
    _camDot.userInteractionEnabled = NO;
    _camDot.hidden = YES;
    _camDot.backgroundColor = white(0.7);
    [self addSubview:_camDot];

    [self buildWheel];
    [self buildDrawer];
    [self buildPanel];
    return self;
}

- (CGFloat)unit {
    return self.bounds.size.width / 100;
}

- (TPControl*)controlNamed:(const char*)name {
    for (TPControl* c in _controls)
        if (!strcmp(defs()[c.index].name, name)) return c;
    return nil;
}

// ---- building ----

- (void)buildViews:(TPControl*)c {
    const Def& d = defs()[c.index];
    UIView* v = [UIView new];
    v.userInteractionEnabled = NO;
    c.view = v;
    [self addSubview:v];
    if (d.place == kCorner) {
        // a soft highlight at 34% / 28% that fades out by about 62% of the way to the far corner
        CAGradientLayer* g = [CAGradientLayer layer];
        g.type = kCAGradientLayerRadial;
        g.startPoint = CGPointMake(0.34, 0.28);
        g.endPoint = CGPointMake(1.32, 1.26);
        g.colors = @[ (id)white(0.30).CGColor, (id)white(0.07).CGColor ];
        g.locations = @[ @0, @0.62 ];
        g.masksToBounds = YES;
        g.actions = @{@"bounds" : NSNull.null, @"position" : NSNull.null, @"cornerRadius" : NSNull.null};
        [v.layer insertSublayer:g atIndex:0];
        c.sheen = g;
    }
    if (d.kind == kStick) {
        UIView* t = [UIView new];
        t.userInteractionEnabled = NO;
        [v addSubview:t];
        c.thumb = t;
        UILabel* l = [UILabel new];
        l.text = @"run locked";
        l.textAlignment = NSTextAlignmentCenter;
        l.textColor = amber(1);
        l.hidden = YES;
        [v addSubview:l];
        c.lockLabel = l;
    } else if (d.icon != kNoIcon) {
        CAShapeLayer* s = [CAShapeLayer layer];
        [v.layer addSublayer:s];
        c.icon = s;
    } else {
        UILabel* l = [UILabel new];
        l.text = @(d.label);
        l.textAlignment = NSTextAlignmentCenter;
        l.adjustsFontSizeToFitWidth = YES;
        l.minimumScaleFactor = 0.6;
        [v addSubview:l];
        c.label = l;
    }
}

- (void)buildWheel {
    _wheel = [UIView new];
    _wheel.userInteractionEnabled = NO;
    _wheel.hidden = YES;
    _wheel.backgroundColor = [UIColor colorWithWhite:0 alpha:0.4];
    _wheel.layer.borderWidth = 1.5;
    _wheel.layer.borderColor = white(0.5).CGColor;
    NSMutableArray<UILabel*>* arrows = [NSMutableArray array];
    for (NSString* a in @[ @"▲", @"▼", @"◀", @"▶" ]) {  // the order of kDirBits
        UILabel* l = [UILabel new];
        l.text = a;
        l.textAlignment = NSTextAlignmentCenter;
        l.textColor = white(0.55);
        [_wheel addSubview:l];
        [arrows addObject:l];
    }
    _wheelArrows = arrows;
    [self addSubview:_wheel];
}

- (void)updateWheel:(uint32_t)dirs {
    for (int k = 0; k < 4; k++) _wheelArrows[k].textColor = (dirs & kDirBits[k]) ? amber(1) : white(0.55);
}

- (void)showWheelAround:(TPControl*)c {
    const CGFloat d = 21 * [self unit] * _scale, a = 4 * [self unit] * _scale;
    _wheel.bounds = CGRectMake(0, 0, d, d);
    _wheel.layer.cornerRadius = d / 2;
    _wheel.center = c.view.center;
    const CGPoint at[4] = {CGPointMake(d / 2, d * 0.07 + a / 2), CGPointMake(d / 2, d * 0.93 - a / 2),
                           CGPointMake(d * 0.09 + a / 2, d / 2), CGPointMake(d * 0.91 - a / 2, d / 2)};
    for (int k = 0; k < 4; k++) {
        _wheelArrows[k].bounds = CGRectMake(0, 0, a, a);
        _wheelArrows[k].center = at[k];
        _wheelArrows[k].font = [UIFont systemFontOfSize:3 * [self unit] * _scale];
    }
    [self updateWheel:0];
    _wheel.hidden = NO;
}

// The menu behind the three dots. It sits at the top centre and closes before the editor opens.
- (void)buildDrawer {
    _drawer = [UIView new];
    _drawer.backgroundColor = [UIColor colorWithWhite:0 alpha:0.62];
    _drawer.layer.cornerRadius = 14;
    _drawer.hidden = YES;

    UIButton* edit = [self menuButton:@"Edit" size:13 tag:-1];
    [edit addTarget:self action:@selector(editTapped) forControlEvents:UIControlEventTouchUpInside];
    _mouseButton = [self menuButton:@"Mouse" size:13 tag:-1];
    [_mouseButton addTarget:self action:@selector(mouseTapped) forControlEvents:UIControlEventTouchUpInside];

    // L3 R3 LB RB: press them here, or pin them onto the screen with the plus
    NSMutableArray<UIView*>* chips = [NSMutableArray array];
    NSMutableArray<UIButton*>* pins = [NSMutableArray array];
    for (const char* name : {"l3", "r3", "lb", "rb"}) {
        TPControl* c = [self controlNamed:name];
        const Def& d = defs()[c.index];
        UIButton* hold = [self menuButton:@(d.label) size:13 tag:c.index];
        [hold.widthAnchor constraintGreaterThanOrEqualToConstant:40].active = YES;
        [hold addTarget:self action:@selector(holdDown:) forControlEvents:UIControlEventTouchDown];
        [hold addTarget:self action:@selector(holdUp:)
            forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
        UIButton* pin = [UIButton buttonWithType:UIButtonTypeCustom];
        pin.tag = c.index;
        [pin.widthAnchor constraintEqualToConstant:26].active = YES;
        [pin.heightAnchor constraintEqualToConstant:26].active = YES;
        [pin addTarget:self action:@selector(pinTapped:) forControlEvents:UIControlEventTouchUpInside];
        style_button(pin, c.pinned ? @"✓" : @"+", 12, c.pinned, nil, YES);
        pin.accessibilityLabel = [NSString stringWithFormat:@"Put %s on the screen", d.label];
        [pins addObject:pin];
        UIStackView* chip = [self rowOf:@[ hold, pin ] spacing:4];
        [chips addObject:chip];
    }
    _pinButtons = pins;

    _fixedButton = [self menuButton:@"" size:12 tag:-1];
    [_fixedButton addTarget:self action:@selector(fixedTapped) forControlEvents:UIControlEventTouchUpInside];
    _trailButton = [self menuButton:@"" size:12 tag:-1];
    [_trailButton addTarget:self action:@selector(trailTapped) forControlEvents:UIControlEventTouchUpInside];
    _cameraButton = [self menuButton:@"" size:12 tag:-1];
    [_cameraButton addTarget:self action:@selector(cameraTapped) forControlEvents:UIControlEventTouchUpInside];
    _dragModeButton = [self menuButton:@"" size:12 tag:-1];
    [_dragModeButton addTarget:self action:@selector(dragModeTapped) forControlEvents:UIControlEventTouchUpInside];
    _invertButton = [self menuButton:@"" size:12 tag:-1];
    [_invertButton addTarget:self action:@selector(invertTapped) forControlEvents:UIControlEventTouchUpInside];
    _resetButton = [self menuButton:@"" size:12 tag:-1];
    [_resetButton addTarget:self action:@selector(resetMenuTapped) forControlEvents:UIControlEventTouchUpInside];
    [self syncDrawer];

    // Two wide rows keep the menu short: Edit, Mouse and the two switches along the top; L3 R3 LB RB and
    // Reset layout (which takes the room that is left) along the bottom; the camera's own row under them.
    UIStackView* rowTop = [self rowOf:@[ edit, _mouseButton, _fixedButton, _trailButton ] spacing:8];
    NSMutableArray<UIView*>* bottom = [chips mutableCopy];
    [bottom addObject:_resetButton];
    for (UIView* chip in chips) [chip setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [_resetButton setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    UIStackView* rowBottom = [self rowOf:bottom spacing:8];
    UIStackView* rowCamera = [self rowOf:@[ _cameraButton, _dragModeButton, _invertButton ] spacing:8];
    UIStackView* stack = [[UIStackView alloc] initWithArrangedSubviews:@[ rowTop, rowBottom, rowCamera ]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentFill;
    stack.spacing = 6;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [_drawer addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:_drawer.topAnchor constant:8],
        [stack.bottomAnchor constraintEqualToAnchor:_drawer.bottomAnchor constant:-8],
        [stack.leadingAnchor constraintEqualToAnchor:_drawer.leadingAnchor constant:10],
        [stack.trailingAnchor constraintEqualToAnchor:_drawer.trailingAnchor constant:-10],
    ]];
    [self addSubview:_drawer];
}

- (UIButton*)menuButton:(NSString*)title size:(CGFloat)size tag:(NSInteger)tag {
    UIButton* b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.tag = tag;
    style_button(b, title, size, NO, nil, NO);
    [b.heightAnchor constraintGreaterThanOrEqualToConstant:30].active = YES;
    // The menu is sized to fit its widest row (the compressed size), which squeezed these down to their padding
    // and cut the labels off: a button now always keeps the width of its text.
    [b setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [b setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];
    return b;
}

- (UIStackView*)rowOf:(NSArray<UIView*>*)views spacing:(CGFloat)spacing {
    UIStackView* row = [[UIStackView alloc] initWithArrangedSubviews:views];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = spacing;
    return row;
}

// The menu's switches and pins, from the current state.
- (void)syncDrawer {
    style_button(_mouseButton, @"Mouse", 13, _mouseMode, nil, NO);
    style_button(_fixedButton, _fixed ? @"Fixed left stick: on" : @"Fixed left stick: off", 12, _fixed, nil, NO);
    style_button(_trailButton, _trail ? @"Camera trail: on" : @"Camera trail: off", 12, _trail, nil, NO);
    style_button(_cameraButton, _cameraDrag ? @"Camera: drag" : @"Camera: stick", 12, _cameraDrag, nil, NO);
    style_button(_dragModeButton, _dragModeHold ? @"Hold to turn" : @"Follow finger", 12, _dragModeHold, nil, NO);
    style_button(_invertButton, _cameraInvertY ? @"Invert Y: on" : @"Invert Y: off", 12, _cameraInvertY, nil, NO);
    style_button(_resetButton, _resetArmed ? @"Tap again to reset" : @"Reset layout", 12, _resetArmed, coral(), NO);
    for (UIButton* pin in _pinButtons) {
        const BOOL on = _controls[pin.tag].pinned;
        style_button(pin, on ? @"✓" : @"+", 12, on, nil, YES);
    }
    [self setNeedsLayout];
}

- (UILabel*)panelLabel:(NSString*)text {
    UILabel* l = [UILabel new];
    l.text = text;
    l.textColor = UIColor.whiteColor;
    l.font = [UIFont systemFontOfSize:11];
    l.adjustsFontSizeToFitWidth = YES;
    l.minimumScaleFactor = 0.7;
    return l;
}

- (UIStackView*)panelColumn:(UILabel*)label slider:(UISlider*)s {
    UIStackView* col = [[UIStackView alloc] initWithArrangedSubviews:@[ label, s ]];
    col.axis = UILayoutConstraintAxisVertical;
    col.spacing = 2;
    return col;
}

// The editor's panel is small and sits at the top centre, under the top row of buttons, so the buttons being
// moved (the brick, the sticks, the D-pad) are all free to touch while it is open.
- (void)buildPanel {
    _panel = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 400, 88)];
    _panel.backgroundColor = [UIColor colorWithWhite:0 alpha:0.62];  // the same as the menu's
    _panel.layer.cornerRadius = 14;
    _panel.hidden = YES;

    UILabel* title = [UILabel new];
    title.text = @"Edit controls";
    title.textColor = UIColor.whiteColor;
    title.font = [UIFont systemFontOfSize:13 weight:UIFontWeightBold];
    UILabel* hint = [UILabel new];
    hint.text = @"Drag a button to move it. Tap one to resize it.";
    hint.textColor = white(0.65);
    hint.font = [UIFont systemFontOfSize:10];
    hint.adjustsFontSizeToFitWidth = YES;
    hint.minimumScaleFactor = 0.7;
    UIStackView* titles = [[UIStackView alloc] initWithArrangedSubviews:@[ title, hint ]];
    titles.axis = UILayoutConstraintAxisVertical;
    titles.spacing = 1;

    UIButton* reset = [UIButton buttonWithType:UIButtonTypeCustom];
    style_button(reset, @"Reset button", 12, NO, coral(), NO);
    [reset addTarget:self action:@selector(resetTapped) forControlEvents:UIControlEventTouchUpInside];
    _panelReset = reset;
    UIButton* done = [UIButton buttonWithType:UIButtonTypeCustom];
    style_button(done, @"Done", 12, YES, nil, NO);  // filled white
    [done addTarget:self action:@selector(doneTapped) forControlEvents:UIControlEventTouchUpInside];
    for (UIButton* b in @[ reset, done ]) {
        [b.heightAnchor constraintEqualToConstant:26].active = YES;
        [b.widthAnchor constraintGreaterThanOrEqualToConstant:58].active = YES;
        [b setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    }
    UIStackView* buttons = [[UIStackView alloc] initWithArrangedSubviews:@[ reset, done ]];
    buttons.axis = UILayoutConstraintAxisHorizontal;
    buttons.spacing = 8;
    [buttons setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    UIStackView* header = [[UIStackView alloc] initWithArrangedSubviews:@[ titles, buttons ]];
    header.axis = UILayoutConstraintAxisHorizontal;
    header.alignment = UIStackViewAlignmentCenter;
    header.spacing = 12;

    _sizeSlider = [UISlider new];
    _sizeSlider.minimumValue = 0.6;
    _sizeSlider.maximumValue = 1.6;
    [_sizeSlider addTarget:self action:@selector(sizeChanged:) forControlEvents:UIControlEventValueChanged];
    _opacitySlider = [UISlider new];
    _opacitySlider.minimumValue = 0.15;
    _opacitySlider.maximumValue = 1.0;
    [_opacitySlider addTarget:self action:@selector(opacityChanged:) forControlEvents:UIControlEventValueChanged];
    _selectedSlider = [UISlider new];
    _selectedSlider.minimumValue = 0.5;
    _selectedSlider.maximumValue = 2.0;
    [_selectedSlider addTarget:self action:@selector(selectedChanged:) forControlEvents:UIControlEventValueChanged];
    for (UISlider* sl in @[ _sizeSlider, _opacitySlider, _selectedSlider ]) {
        sl.minimumTrackTintColor = UIColor.whiteColor;
        sl.maximumTrackTintColor = white(0.3);
        sl.thumbTintColor = UIColor.whiteColor;
    }
    _selectedLabel = [self panelLabel:@"Selected"];

    UIStackView* sliders = [[UIStackView alloc] initWithArrangedSubviews:@[
        [self panelColumn:[self panelLabel:@"Overall size"] slider:_sizeSlider],
        [self panelColumn:[self panelLabel:@"Opacity"] slider:_opacitySlider],
        [self panelColumn:_selectedLabel slider:_selectedSlider]
    ]];
    sliders.axis = UILayoutConstraintAxisHorizontal;
    sliders.distribution = UIStackViewDistributionFillEqually;
    sliders.spacing = 12;

    UIStackView* stack = [[UIStackView alloc] initWithArrangedSubviews:@[ header, sliders ]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 4;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [_panel addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:_panel.topAnchor constant:8],
        [stack.leadingAnchor constraintEqualToAnchor:_panel.leadingAnchor constant:12],
        [stack.trailingAnchor constraintEqualToAnchor:_panel.trailingAnchor constant:-12],
        [stack.bottomAnchor constraintEqualToAnchor:_panel.bottomAnchor constant:-8],
    ]];
    [self addSubview:_panel];
}

// ---- layout and looks ----

- (void)layoutSubviews {
    [super layoutSubviews];
    for (TPControl* c in _controls) [self placeControl:c];
    // the editor's panel and the menu: top centre, just under the top row of buttons
    const CGFloat panelW = std::min<CGFloat>(400, self.bounds.size.width - 24);
    const CGSize panelFit = [_panel systemLayoutSizeFittingSize:CGSizeMake(panelW, UILayoutFittingCompressedSize.height)
                                  withHorizontalFittingPriority:UILayoutPriorityRequired
                                        verticalFittingPriority:UILayoutPriorityFittingSizeLevel];
    _panel.frame = CGRectMake((self.bounds.size.width - panelW) / 2, self.bounds.size.height * 0.15, panelW, panelFit.height);
    const CGSize fit = [_drawer systemLayoutSizeFittingSize:UILayoutFittingCompressedSize];
    _drawer.frame = CGRectMake((self.bounds.size.width - std::min<CGFloat>(fit.width, self.bounds.size.width - 24)) / 2, self.bounds.size.height * 0.15, std::min<CGFloat>(fit.width, self.bounds.size.width - 24), fit.height);
}

- (CGSize)sizeOf:(TPControl*)c {
    const CGFloat side = defs()[c.index].w * [self unit] * _scale * c.scale;
    return CGSizeMake(side, side);
}

- (BOOL)shouldHide:(TPControl*)c {
    const Def& d = defs()[c.index];
    if (d.optional && !c.pinned) return YES;
    // the left stick is drawn only under a finger, when it is fixed, or while a run is locked
    if (d.kind == kStick) return !(c.pressed || _fixed || _locked);
    return NO;
}

- (void)placeControl:(TPControl*)c {
    const Def& d = defs()[c.index];
    const CGFloat unit = [self unit];
    const CGSize size = [self sizeOf:c];
    const CGRect b = self.bounds;
    const UIEdgeInsets inset = self.safeAreaInsets;
    CGPoint centre;
    if (c.hasOverride) {
        centre = c.touchCentre;  // under the finger: not moved to fit
    } else {
        centre = c.fraction.x >= 0 ? CGPointMake(c.fraction.x * b.size.width, c.fraction.y * b.size.height)
                                   : default_center(d, b, inset, unit, _scale);
        centre = clamp_center(centre, size, b, inset);
    }
    c.view.hidden = [self shouldHide:c];
    c.view.bounds = CGRectMake(0, 0, size.width, size.height);
    c.view.center = centre;
    c.view.alpha = _editing ? std::max(_opacity, 0.75f) : _opacity;
    c.view.layer.cornerRadius = size.width / 2;
    if (c.sheen) {
        c.sheen.frame = c.view.bounds;
        c.sheen.cornerRadius = size.width / 2;
    }
    if (d.kind == kStick) {
        const CGFloat h = unit * 2.2;
        c.lockLabel.font = [UIFont systemFontOfSize:unit * 1.5 weight:UIFontWeightSemibold];
        c.lockLabel.frame = CGRectMake(-size.width / 2, -h - unit * 0.4, size.width * 2, h);
    } else if (c.icon) {
        c.icon.frame = c.view.bounds;
        c.icon.path = icon_path(d.icon, size.width).CGPath;
    } else {
        c.label.frame = CGRectInset(c.view.bounds, size.width * 0.09, 0);
        c.label.font = [UIFont systemFontOfSize:size.width * d.fs / 100 weight:UIFontWeightBold];
    }
    [self refresh:c];
}

- (void)refresh:(TPControl*)c {
    const Def& d = defs()[c.index];
    const BOOL selected = _editing && c == _selected;
    const BOOL on = c.pressed || c.latched;
    const CGFloat unit = [self unit];
    const CGFloat border = std::max<CGFloat>(1.5, unit * 0.32);
    UIColor* tint = [UIColor colorWithRed:d.r green:d.g blue:d.b alpha:1];
    UIColor* red = [UIColor colorWithRed:0.9 green:0.2 blue:0.2 alpha:1];
    if (d.kind == kStick) {
        const CGFloat w = c.view.bounds.size.width, t = w * 0.46, travel = (w - t) / 2;
        c.view.backgroundColor = white(0.10);
        c.thumb.bounds = CGRectMake(0, 0, t, t);
        c.thumb.layer.cornerRadius = t / 2;
        c.thumb.center = CGPointMake(w / 2 + c.vec.x * travel, w / 2 - c.vec.y * travel);
        c.thumb.backgroundColor = white(0.55);
        c.lockLabel.hidden = !_locked;
        c.view.layer.borderWidth = selected ? 3 : border;
        c.view.layer.borderColor = (selected ? red : _locked ? amber(1) : white(0.6)).CGColor;
        return;
    }
    const BOOL cluster = d.place == kCorner;
    const BOOL amberLatch = c.latched;
    UIColor* fill;
    UIColor* ink;
    if (on) {
        fill = amberLatch ? amber(0.55) : cluster ? [tint colorWithAlphaComponent:0.55] : white(0.55);
        ink = amberLatch ? [UIColor colorWithRed:0.10 green:0.11 blue:0.14 alpha:1] : UIColor.whiteColor;
    } else {
        fill = cluster ? [UIColor colorWithRed:0.04 green:0.05 blue:0.07 alpha:0.28] : white(0.14);
        ink = cluster ? [tint colorWithAlphaComponent:(d.r == d.g && d.g == d.b ? 0.9 : 1.0)] : UIColor.whiteColor;
    }
    c.view.backgroundColor = fill;
    c.sheen.hidden = on;
    c.view.layer.borderWidth = selected ? 3 : border;
    c.view.layer.borderColor = (selected ? red : cluster ? [tint colorWithAlphaComponent:0.9] : white(0.6)).CGColor;
    c.view.transform = on ? CGAffineTransformMakeScale(0.93, 0.93) : CGAffineTransformIdentity;
    c.label.textColor = ink;
    c.icon.fillColor = ink.CGColor;
    if (d.special == kMenu && !_drawer.hidden) c.view.backgroundColor = white(0.55);
}

- (void)relayoutAll {
    for (TPControl* c in _controls) [self placeControl:c];
}

// ---- showing and hiding ----

- (void)updateVisibility {
    // The launcher's settings are changed after this pad is made, so re-read the camera's
    // settings here (this runs when the game starts): otherwise a sensitivity picked in the
    // launcher would not take effect until the app is relaunched.
    _cameraDrag = ![[NSUserDefaults.standardUserDefaults stringForKey:kCameraMode] isEqualToString:@"stick"];
    _cameraSensitivity = clamp(pref(kCameraSensitivity, 1), 0.25f, 3.0f);
    _cameraInvertY = pref(kCameraInvertY, 0) != 0;
    _dragModeHold = [[NSUserDefaults.standardUserDefaults stringForKey:kDragMode] isEqualToString:@"hold"];
    NSString* mode = mode_pref();
    const BOOL want = [mode isEqualToString:@"on"] || ([mode isEqualToString:@"auto"] && !physical_pad_present());
    if (want == !self.hidden) return;
    self.hidden = !want;
    if (!want) {
        if (_editing) [self setEditing:NO];
        [self releaseAll];
    }
    [self publish];
}

- (void)releaseAll {
    for (TPControl* c in _controls) {
        c.touch = nil;
        c.pressed = NO;
        c.latched = NO;
        c.dirs = 0;
        c.vec = CGPointZero;
        c.hasOverride = NO;
        [self placeControl:c];
    }
    _rightTouch = nil;
    _rightVec = CGPointZero;
    _rightPrev = CGPointZero;
    shell::clear_camera_hold();  // no stale hold deflection turns the camera when the pad comes back
    _leftTouch = nil;
    _locked = NO;
    [_taps removeAllObjects];
    _camDot.hidden = _camTrail.hidden = YES;
    _wheel.hidden = YES;
    _drawer.hidden = YES;
    [self disarmReset];
    [self relayoutAll];
}

// ---- to the game ----

- (void)publish {
    uint32_t buttons = 0;
    float lx = 0, ly = 0, lt = 0, rt = 0, rx = 0, ry = 0;
    if (!_editing && !self.hidden) {
        for (TPControl* c in _controls) {
            const Def& d = defs()[c.index];
            if (c.pressed || c.latched) {
                buttons |= d.bit;
                if (d.trigger == shell::VLeftTrigger) lt = 1;
                if (d.trigger == shell::VRightTrigger) rt = 1;
            }
            if (d.kind == kDPad) buttons |= c.dirs;
            if (d.kind == kStick) lx = (float)c.vec.x, ly = (float)c.vec.y;
        }
        rx = (float)_rightVec.x, ry = (float)_rightVec.y;
    }
    shell::g_virtual_buttons.store(buttons);
    shell::g_virtual_axis[shell::VLeftX].store(lx);
    shell::g_virtual_axis[shell::VLeftY].store(ly);
    shell::g_virtual_axis[shell::VRightX].store(rx);
    shell::g_virtual_axis[shell::VRightY].store(ry);
    shell::g_virtual_axis[shell::VLeftTrigger].store(lt);
    shell::g_virtual_axis[shell::VRightTrigger].store(rt);
}

// ---- touches ----

- (TPControl*)controlAt:(CGPoint)p {
    TPControl* best = nil;
    CGFloat bestDistance = CGFLOAT_MAX;
    for (TPControl* c in _controls) {
        if (c.view.hidden) continue;
        const Def& d = defs()[c.index];
        if (d.kind == kStick && !_editing) continue;  // the left stick is the whole left side, see beginLeft
        const CGFloat grow = d.kind == kStick ? -18 : -10;
        if (!CGRectContainsPoint(CGRectInset(c.view.frame, grow, grow), p)) continue;
        const CGFloat distance = hypot(p.x - c.view.center.x, p.y - c.view.center.y);
        if (distance < bestDistance) best = c, bestDistance = distance;
    }
    return best;
}

- (UIView*)hitTest:(CGPoint)p withEvent:(UIEvent*)event {
    if (self.hidden || !self.userInteractionEnabled) return nil;
    if (_editing && !_panel.hidden && CGRectContainsPoint(_panel.frame, p)) {
        UIView* v = [_panel hitTest:[self convertPoint:p toView:_panel] withEvent:event];
        return v ?: _panel;
    }
    if (!_editing && !_drawer.hidden && CGRectContainsPoint(_drawer.frame, p)) {
        UIView* v = [_drawer hitTest:[self convertPoint:p toView:_drawer] withEvent:event];
        return v ?: _drawer;
    }
    if (_editing || !_mouseMode) return self;  // the pad takes the whole screen (the sides are sticks)
    return [self controlAt:p] ? self : nil;    // mouse: only the buttons, the rest is the game's touch
}

- (void)tick {
    if (_haptics) [_haptic impactOccurred];
}

- (BOOL)inLeftZone:(CGPoint)p {
    return p.x < self.bounds.size.width * 0.46 && p.y > self.bounds.size.height * 0.16;
}

- (BOOL)inRightZone:(CGPoint)p {
    return p.x >= self.bounds.size.width * 0.46 && p.y > self.bounds.size.height * 0.16;
}

- (void)start:(TPControl*)c at:(CGPoint)p {
    const Def& d = defs()[c.index];
    if (_toggleRT && d.trigger == shell::VRightTrigger) {  // sprint: a tap holds it, the next tap lets go
        c.latched = !c.latched;
        [self tick];
        [self refresh:c];
        return;
    }
    c.pressed = YES;
    if (d.kind == kDPad) {  // hold, then flick: the wheel opens under the finger
        c.anchor = p;
        [self showWheelAround:c];
    }
    [self tick];
    [self refresh:c];
}

- (void)move:(TPControl*)c to:(CGPoint)p {
    const Def& d = defs()[c.index];
    if (d.kind == kStick) {
        const CGPoint centre = c.view.center;
        const CGFloat r = c.view.bounds.size.width / 2;
        CGFloat x = (p.x - centre.x) / r, y = -(p.y - centre.y) / r;
        const CGFloat len = hypot(x, y);
        if (len > 1) x /= len, y /= len;
        // a locked run stays pushed forward until the thumb really steers
        c.vec = (_locked && std::min<CGFloat>(len, 1) < 0.25) ? CGPointMake(0, 1) : CGPointMake(x, y);
    } else if (d.kind == kDPad) {
        const CGFloat dx = p.x - c.anchor.x, dy = p.y - c.anchor.y;
        uint32_t dirs = 0;
        if (hypot(dx, dy) > self.bounds.size.width * 0.012) {  // a small flick is enough; one direction at a time
            if (fabs(dx) > fabs(dy)) dirs = dx > 0 ? B::Right : B::Left;
            else dirs = dy > 0 ? B::Down : B::Up;
        }
        if (dirs != c.dirs && dirs) [self tick];
        c.dirs = dirs;
        [self updateWheel:dirs];
    }
    [self refresh:c];
}

- (void)finish:(TPControl*)c at:(CGPoint)p cancelled:(BOOL)cancelled {
    const Def& d = defs()[c.index];
    c.pressed = NO;
    c.dirs = 0;
    c.vec = CGPointZero;
    if (d.kind == kDPad) _wheel.hidden = YES;
    const BOOL inside = CGRectContainsPoint(CGRectInset(c.view.frame, -10, -10), p);
    if (!cancelled && inside && d.special == kMenu) [self toggleDrawer];
    [self refresh:c];
}

// the left stick

- (void)beginLeft:(UITouch*)t at:(CGPoint)p {
    if (_fixed && hypot(p.x - _lstick.view.center.x, p.y - _lstick.view.center.y) > _lstick.view.bounds.size.width * 0.9) return;
    _leftTouch = t;
    _leftBegin = p;
    _leftBeginTime = t.timestamp;
    _lstick.pressed = YES;
    _lstick.hasOverride = !_fixed;
    _lstick.touchCentre = p;
    _lstick.vec = _locked ? CGPointMake(0, 1) : CGPointZero;
    [self placeControl:_lstick];
}

// Back to rest: gone (or in its fixed place), pushed forward if a run is locked.
- (void)idleLeft {
    _lstick.pressed = NO;
    _lstick.hasOverride = NO;
    _lstick.vec = _locked ? CGPointMake(0, 1) : CGPointZero;
    [self placeControl:_lstick];
}

- (void)endLeft:(UITouch*)t at:(CGPoint)p cancelled:(BOOL)cancelled {
    _leftTouch = nil;
    // three quick taps in a row (each a short press that barely moves) toggle the run lock
    if (!cancelled && t.timestamp - _leftBeginTime < 0.25 && hypot(p.x - _leftBegin.x, p.y - _leftBegin.y) < 14) {
        [_taps addObject:@(t.timestamp)];
        if (_taps.count > 3) [_taps removeObjectAtIndex:0];
        if (_taps.count == 3 && t.timestamp - _taps[0].doubleValue < 0.7) {
            [_taps removeAllObjects];
            _locked = !_locked;
            [self tick];
        }
    } else {
        [_taps removeAllObjects];
    }
    [self idleLeft];
}

// the camera

- (void)beginRight:(UITouch*)t at:(CGPoint)p {
    _rightTouch = t;
    _rightOrigin = p;
    _rightPrev = p;
    _rightVec = CGPointZero;
    const CGFloat dot = 3 * [self unit];
    _camDot.bounds = CGRectMake(0, 0, dot, dot);
    _camDot.layer.cornerRadius = dot / 2;
    _camDot.center = p;
    _camTrail.bounds = CGRectMake(0, 0, 0, std::max<CGFloat>(2, 0.35 * [self unit]));
    _camTrail.layer.position = p;
    _camTrail.transform = CGAffineTransformIdentity;
    _camDot.alpha = _camTrail.alpha = _opacity;
    _camDot.hidden = _camTrail.hidden = !_trail;
}

- (void)moveRight:(CGPoint)p {
    if (_cameraDrag) {
        // Two drag modes (the "Drag mode" switch in the menu and the launcher):
        // "Follow finger" (the default): the camera turns exactly as far as the finger moves.
        // Every move's delta goes straight to the mouse-look, with no gate and no accumulation,
        // so a slow, careful correction registers and a still finger adds nothing: the next
        // MacGetMouseState reads no motion and the camera stops dead. Lifting adds nothing
        // either, so the view stays where the finger left it.
        // "Hold to turn": the finger's displacement from where it went down holds the right
        // stick (full at 140 pt, sensitivity-scaled), so the camera keeps turning while the
        // finger is held displaced and stops when it lifts. The mouse-look stays out of it in
        // this mode, or the same finger movement would drive both and the speed double-counts.
        // The sustained right stick stays at rest in both: publish() sends _rightVec, zero here.
        const CGFloat dx = p.x - _rightPrev.x, dy = -(p.y - _rightPrev.y);  // +y up, the stick's sign
        if (_dragModeHold) {
            const CGFloat hx = (p.x - _rightOrigin.x) * _cameraSensitivity / shell::kCameraDragHoldFullTiltPoints;
            CGFloat hy = -(p.y - _rightOrigin.y) * _cameraSensitivity / shell::kCameraDragHoldFullTiltPoints;
            if (_cameraInvertY) hy = -hy;
            shell::set_camera_hold(clamp(hx, -1.0f, 1.0f), clamp(hy, -1.0f, 1.0f));
        } else {
            const CGFloat sx = dx * _cameraSensitivity, sy = (_cameraInvertY ? -dy : dy) * _cameraSensitivity;
            shell::mouse_motion((float)(sx * kCameraMouseBoost), (float)(sy * kCameraMouseBoost), 0);
        }
        const CGPoint prev = _rightPrev;
        _rightPrev = p;
        _rightVec = CGPointZero;
        // The trail is the last drag, a short line from where the finger was to where it is.
        _camDot.center = p;
        _camTrail.bounds = CGRectMake(0, 0, hypot(dx, dy), _camTrail.bounds.size.height);
        _camTrail.layer.position = prev;
        _camTrail.transform = CGAffineTransformMakeRotation(atan2(p.y - prev.y, dx));
        return;
    }
    const CGFloat r = self.bounds.size.width * 0.09;
    const CGFloat dx = p.x - _rightOrigin.x, dy = p.y - _rightOrigin.y;
    CGFloat x = dx / r, y = -dy / r;
    if (_cameraInvertY) y = -y;
    const CGFloat len = hypot(x, y);
    if (len > 1) x /= len, y /= len;
    _rightVec = CGPointMake(x, y);
    _camDot.center = p;
    _camTrail.bounds = CGRectMake(0, 0, hypot(dx, dy), _camTrail.bounds.size.height);
    _camTrail.transform = CGAffineTransformMakeRotation(atan2(dy, dx));
}

- (void)touchesBegan:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    for (UITouch* t in touches) {
        if (t.view != self) continue;  // the menu and the editor's panel handle their own
        const CGPoint p = [t locationInView:self];
        TPControl* c = [self controlAt:p];
        if (_editing) {
            [self select:c];
            if (c && !_dragTouch) {
                _dragTouch = t;
                _dragging = c;
                _dragOffset = CGPointMake(p.x - c.view.center.x, p.y - c.view.center.y);
            }
            continue;
        }
        if (c && !c.touch) {
            c.touch = t;
            [self start:c at:p];
        } else if (!c && !_mouseMode) {
            if (!_leftTouch && [self inLeftZone:p]) [self beginLeft:t at:p];
            else if (!_rightTouch && [self inRightZone:p]) [self beginRight:t at:p];
        }
    }
    [self publish];
}

- (void)touchesMoved:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    for (UITouch* t in touches) {
        if (t.view != self) continue;
        const CGPoint p = [t locationInView:self];
        if (_editing) {
            if (t == _dragTouch && _dragging) {
                const CGPoint centre = clamp_center(CGPointMake(p.x - _dragOffset.x, p.y - _dragOffset.y), [self sizeOf:_dragging],
                                                    self.bounds, self.safeAreaInsets);
                _dragging.fraction = CGPointMake(centre.x / self.bounds.size.width, centre.y / self.bounds.size.height);
                [self placeControl:_dragging];
            }
            continue;
        }
        if (t == _leftTouch) {
            [self move:_lstick to:p];
            continue;
        }
        if (t == _rightTouch) {
            [self moveRight:p];
            continue;
        }
        for (TPControl* c in _controls)
            if (c.touch == t) [self move:c to:p];
    }
    [self publish];
}

- (void)touchesEnded:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    [self endTouches:touches cancelled:NO];
}

- (void)touchesCancelled:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    [self endTouches:touches cancelled:YES];
}

- (void)endTouches:(NSSet<UITouch*>*)touches cancelled:(BOOL)cancelled {
    for (UITouch* t in touches) {
        if (t.view != self) continue;
        const CGPoint p = [t locationInView:self];
        if (t == _dragTouch) {
            _dragTouch = nil;
            _dragging = nil;
            [self saveLayout];
            continue;
        }
        if (t == _leftTouch) {
            [self endLeft:t at:p cancelled:cancelled];
            continue;
        }
        if (t == _rightTouch) {
            _rightTouch = nil;
            _rightVec = CGPointZero;
            _rightPrev = CGPointZero;
            // Follow finger: every move already published its delta, so lifting adds nothing and the
            // view stays where the finger left it. Hold to turn: zero the held deflection, so the
            // camera stops turning the moment the finger lifts.
            if (_dragModeHold) shell::clear_camera_hold();
            _camDot.hidden = _camTrail.hidden = YES;
        }
        for (TPControl* c in _controls)
            if (c.touch == t) {
                c.touch = nil;
                [self finish:c at:p cancelled:cancelled];
            }
    }
    [self publish];
}

// ---- the menu ----

- (void)toggleDrawer {
    _drawer.hidden = !_drawer.hidden;
    if (_drawer.hidden) [self disarmReset];
    [self syncDrawer];
    [self setNeedsLayout];
    [self layoutIfNeeded];
    [self refresh:[self controlNamed:"menu"]];
}

- (void)editTapped {
    [self setEditing:YES];  // closes the menu, so the editor's panel never sits on top of it
}

- (void)mouseTapped {
    _mouseMode = !_mouseMode;
    [self syncDrawer];
}

// L3 R3 LB RB pressed from the menu
- (void)holdDown:(UIButton*)b {
    TPControl* c = _controls[b.tag];
    c.pressed = YES;
    [self tick];
    [self publish];
}

- (void)holdUp:(UIButton*)b {
    TPControl* c = _controls[b.tag];
    c.pressed = NO;
    [self publish];
}

- (void)pinTapped:(UIButton*)b {
    TPControl* c = _controls[b.tag];
    c.pinned = !c.pinned;
    [self placeControl:c];
    [self saveLayout];
    [self syncDrawer];
}

- (void)fixedTapped {
    _fixed = !_fixed;
    [NSUserDefaults.standardUserDefaults setBool:_fixed forKey:kFixed];
    if (!_leftTouch) [self idleLeft];
    [self syncDrawer];
}

- (void)trailTapped {
    _trail = !_trail;
    [NSUserDefaults.standardUserDefaults setBool:_trail forKey:kTrail];
    if (!_trail) _camDot.hidden = _camTrail.hidden = YES;  // only the drawing: the camera works the same
    [self syncDrawer];
}

// Drag-look or the old spring-centred stick, live (the launcher has the same choice, and the speed).
- (void)cameraTapped {
    _cameraDrag = !_cameraDrag;
    [NSUserDefaults.standardUserDefaults setObject:_cameraDrag ? @"drag" : @"stick" forKey:kCameraMode];
    shell::clear_camera_hold();
    // A finger already down keeps its place: the stick measures from here, the drag from its next move.
    _rightOrigin = _rightPrev;
    _rightVec = CGPointZero;
    [self syncDrawer];
}

// Follow finger or hold to turn, live: which of the two drag modes the drag uses.
- (void)dragModeTapped {
    _dragModeHold = !_dragModeHold;
    [NSUserDefaults.standardUserDefaults setObject:_dragModeHold ? @"hold" : @"follow" forKey:kDragMode];
    shell::clear_camera_hold();
    // A finger already down keeps its place: the hold measures from here, so switching mid-drag
    // does not jump the camera.
    _rightOrigin = _rightPrev;
    [self syncDrawer];
}

- (void)invertTapped {
    _cameraInvertY = !_cameraInvertY;
    [NSUserDefaults.standardUserDefaults setBool:_cameraInvertY forKey:kCameraInvertY];
    [self syncDrawer];
}

// Reset layout asks twice, so it can't be hit by accident: the first tap arms it for three seconds.
- (void)resetMenuTapped {
    if (!_resetArmed) {
        _resetArmed = YES;
        const NSUInteger generation = ++_resetGeneration;
        [self syncDrawer];
        __weak ScimitarTouchPad* weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            ScimitarTouchPad* me = weakSelf;
            if (me && me->_resetArmed && me->_resetGeneration == generation) [me disarmReset];
        });
        return;
    }
    [self disarmReset];
    [self resetLayout];
}

- (void)disarmReset {
    if (!_resetArmed) return;
    _resetArmed = NO;
    _resetGeneration++;
    [self syncDrawer];
}

// Back to the default layout: every button in its place and size, the optional ones off the screen,
// the left stick floating again, the overall size and opacity as they start. The camera trail setting is
// a preference, not layout, and stays.
- (void)resetLayout {
    _scale = kDefaultScale;
    _opacity = kDefaultOpacity;
    _fixed = NO;
    NSUserDefaults* defaults = NSUserDefaults.standardUserDefaults;
    [defaults setFloat:_scale forKey:kScale];
    [defaults setFloat:_opacity forKey:kOpacity];
    [defaults setBool:NO forKey:kFixed];
    [defaults removeObjectForKey:kLayout];
    for (TPControl* c in _controls) {
        c.fraction = CGPointMake(-1, -1);
        c.scale = 1;
        c.pinned = NO;
    }
    if (!_leftTouch) [self idleLeft];
    [self select:nil];
    [self relayoutAll];
    [self syncPanel];
    [self syncDrawer];
}

// ---- the editor ----

- (void)setEditing:(BOOL)editing {
    _editing = editing;
    _panel.hidden = !editing;
    [self setNeedsLayout];
    [self releaseAll];  // also closes the menu: the menu and the panel are never on screen together
    [self select:nil];
    [self syncPanel];
    [self relayoutAll];
    [self publish];
}

- (void)select:(TPControl*)c {
    _selected = c;
    [self syncPanel];
    for (TPControl* x in _controls) [self refresh:x];
}

- (void)syncPanel {
    _sizeSlider.value = _scale;
    _opacitySlider.value = _opacity;
    _selectedSlider.enabled = _selected != nil;
    _selectedSlider.value = _selected ? _selected.scale : 1;
    if (_selected) {
        const Def& d = defs()[_selected.index];
        NSString* name = d.kind == kStick ? @"left stick" : d.kind == kDPad ? @"D-pad" : d.label[0] ? @(d.label) : @(d.name);
        _selectedLabel.text = [NSString stringWithFormat:@"Size: %@", name];
    } else {
        _selectedLabel.text = @"Selected";
    }
    _selectedLabel.alpha = _selected ? 1 : 0.5;
    _panelReset.enabled = _selected != nil;  // nothing selected, nothing to reset
    _panelReset.alpha = _selected ? 1 : 0.4;
}

- (void)sizeChanged:(UISlider*)s {
    _scale = s.value;
    [NSUserDefaults.standardUserDefaults setFloat:_scale forKey:kScale];
    [self relayoutAll];
}

- (void)opacityChanged:(UISlider*)s {
    _opacity = s.value;
    [NSUserDefaults.standardUserDefaults setFloat:_opacity forKey:kOpacity];
    [self relayoutAll];
}

- (void)selectedChanged:(UISlider*)s {
    if (!_selected) return;
    _selected.scale = s.value;
    [self placeControl:_selected];
    [self saveLayout];
}

- (void)doneTapped {
    [self saveLayout];
    [self setEditing:NO];
}

// The editor's own Reset: the same as the menu's Reset layout, without asking twice.
// The editor's Reset: only the selected button goes back to its own place and size (an optional button stays on
// the screen if it was pinned). The whole layout is reset from the menu's "Reset layout".
- (void)resetTapped {
    if (!_selected) return;
    _selected.fraction = CGPointMake(-1, -1);
    _selected.scale = 1;
    [self placeControl:_selected];
    [self saveLayout];
    [self syncPanel];
}

- (void)saveLayout {
    NSMutableDictionary* out = [NSMutableDictionary dictionary];
    for (TPControl* c in _controls) {
        NSMutableDictionary* e = [NSMutableDictionary dictionary];
        if (c.fraction.x >= 0) e[@"x"] = @(c.fraction.x), e[@"y"] = @(c.fraction.y);
        if (c.scale != 1) e[@"s"] = @(c.scale);
        if (c.pinned) e[@"p"] = @YES;
        if (e.count) out[@(defs()[c.index].name)] = e;
    }
    [NSUserDefaults.standardUserDefaults setObject:out forKey:kLayout];
}

@end

namespace {
ScimitarTouchPad* g_touchpad;
}

namespace shell {

UIView* make_touchpad(void) {
    if (!g_touchpad) {
        // The game looks for pads once, at its start: tell it there is one unless the setting is off.
        g_virtual_pad_present = ![mode_pref() isEqualToString:@"off"];
        g_touchpad = [[ScimitarTouchPad alloc] initWithFrame:CGRectZero];
        g_touchpad.hidden = YES;
    }
    return g_touchpad;
}

void touchpad_refresh(void) { [g_touchpad updateVisibility]; }

}  // namespace shell
