#import "PadView.h"

void ps3_pad_set_touch(uint32_t buttons, uint8_t lx, uint8_t ly, uint8_t rx, uint8_t ry);   // ps3recomp, libs/input/cellPad.h

// CELL_PAD_CTRL_* (cellPad.h).
enum { SELECT = 1 << 0, START = 1 << 3, UP = 1 << 4, RIGHT = 1 << 5, DOWN = 1 << 6, LEFT = 1 << 7,
       L2 = 1 << 8, R2 = 1 << 9, L1 = 1 << 10, R1 = 1 << 11,
       TRIANGLE = 1 << 12, CIRCLE = 1 << 13, CROSS = 1 << 14, SQUARE = 1 << 15 };

@interface PadControl : NSObject
@property (nonatomic) uint32_t button;      // 0: a stick
@property (nonatomic) CGPoint centre;
@property (nonatomic) CGPoint origin;       // sticks: the middle while held, where the thumb came down
@property (nonatomic) CGSize size;
@property (nonatomic) CAShapeLayer *shape;
@property (nonatomic) CALayer *knob;        // sticks only
@property (nonatomic) CATextLayer *label;
@end
@implementation PadControl
@end

static const CGFloat kButton = 50, kStick = 124, kKnob = 54, kShoulderW = 72, kShoulderH = 40, kMargin = 14;

@implementation PadView {
    NSMutableArray<PadControl *> *_controls;
    PadControl *_left, *_right;
    CGFloat _scale;
    NSMapTable<UITouch *, PadControl *> *_touches;   // the control under each finger
}

- (instancetype)initWithFrame:(CGRect)frame
{
    if (!(self = [super initWithFrame:frame])) return nil;
    self.multipleTouchEnabled = YES;
    self.backgroundColor = nil;
    self.accessibilityElementsHidden = YES;   // a live game pad; a connected controller is the accessible way to play
    _scale = 1;
    _controls = [NSMutableArray array];
    _touches = [NSMapTable strongToStrongObjectsMapTable];
    const struct { uint32_t button; const char *text; } buttons[] = {
        { UP, "▲" }, { DOWN, "▼" }, { LEFT, "◀" }, { RIGHT, "▶" },
        { TRIANGLE, "△" }, { CIRCLE, "○" }, { CROSS, "✕" }, { SQUARE, "□" },
        { L1, "L1" }, { L2, "L2" }, { R1, "R1" }, { R2, "R2" }, { SELECT, "SELECT" }, { START, "START" },
    };
    for (size_t i = 0; i < sizeof buttons / sizeof buttons[0]; i++)
        [self add:buttons[i].button text:@(buttons[i].text)];
    _left = [self add:0 text:nil];
    _right = [self add:0 text:nil];
    return self;
}

- (PadControl *)add:(uint32_t)button text:(NSString *)text
{
    PadControl *c = [PadControl new];
    c.button = button;
    const BOOL shoulder = button & (L1 | L2 | R1 | R2), small = button & (SELECT | START);
    c.size = !button ? CGSizeMake(kStick, kStick) : shoulder ? CGSizeMake(kShoulderW, kShoulderH)
           : small ? CGSizeMake(72, 32) : CGSizeMake(kButton, kButton);
    const CGRect b = { CGPointZero, c.size };
    c.shape = [CAShapeLayer layer];
    c.shape.bounds = b;
    c.shape.path = [UIBezierPath bezierPathWithRoundedRect:b cornerRadius:c.size.height / 2].CGPath;
    c.shape.fillColor = [UIColor colorWithWhite:0 alpha:0.35].CGColor;
    c.shape.strokeColor = [UIColor colorWithWhite:1 alpha:0.6].CGColor;
    c.shape.lineWidth = 1.5;
    [self.layer addSublayer:c.shape];
    if (text) {
        const CGFloat size = small ? 12 : shoulder ? 16 : 22;
        c.label = [CATextLayer layer];
        c.label.string = text;
        c.label.font = (__bridge CFTypeRef)[UIFont systemFontOfSize:size weight:UIFontWeightSemibold];
        c.label.fontSize = size;
        c.label.alignmentMode = kCAAlignmentCenter;
        c.label.foregroundColor = UIColor.whiteColor.CGColor;
        c.label.contentsScale = 3;
        const CGFloat h = ceil(size * 1.25);
        c.label.frame = CGRectMake(0, (c.size.height - h) / 2, c.size.width, h);
        [c.shape addSublayer:c.label];
    } else {
        c.knob = [CALayer layer];
        c.knob.bounds = CGRectMake(0, 0, kKnob, kKnob);
        c.knob.cornerRadius = kKnob / 2;
        c.knob.backgroundColor = [UIColor colorWithWhite:1 alpha:0.45].CGColor;
        c.knob.position = CGPointMake(kStick / 2, kStick / 2);
        [c.shape addSublayer:c.knob];
    }
    [_controls addObject:c];
    return c;
}

- (void)setLow:(BOOL)low
{
    if (low != _low) _area = CGRectNull;   // place everything again
    _low = low;
}

- (void)setArea:(CGRect)area
{
    if (CGRectEqualToRect(area, _area)) return;
    _area = area;
    [self releaseAll];
    const CGFloat diamond = kButton * 3.04;   // four buttons, across
    const BOOL wide = area.size.width >= 2 * (kStick + diamond) + 4 * kMargin + 48;
    // A short area shrinks everything rather than let the sticks and the buttons overlap.
    const CGFloat need = kShoulderH + 12 + diamond + (wide ? 0 : 8 + kStick) + 2 * kMargin;
    const CGFloat k = _scale = fmax(0.7, fmin(1, area.size.height / need));
    const CGFloat l = CGRectGetMinX(area) + kMargin, r = CGRectGetMaxX(area) - kMargin;
    const CGFloat t = CGRectGetMinY(area) + kMargin * k, mid = CGRectGetMidX(area);
    const BOOL under = !wide && area.size.height >= need + 44;   // room for SELECT and START under the sticks
    const CGFloat b = CGRectGetMaxY(area) - kMargin * k - (under ? 44 : 0);
    const CGFloat half = diamond / 2 * k, stick = kStick / 2 * k, reach = kButton * 1.02 * k;
    const CGPoint face = CGPointMake(r - half, wide ? b - half : t + (kShoulderH + 12) * k + half);
    if (wide) {   // the sticks and the face buttons where the thumbs rest, the d-pad beside the left stick
        _left.centre = CGPointMake(l + stick + 8, b - stick - 8);
        _right.centre = CGPointMake(face.x - half - 24 - stick, b - stick - 8);
        [self place:UP | DOWN | LEFT | RIGHT at:CGPointMake(l + 2 * stick + 24 + half, b - half) reach:reach];
    } else {      // a phone upright: the sticks under the buttons
        _left.centre = CGPointMake(l + half, b - stick);
        _right.centre = CGPointMake(r - half, b - stick);
        [self place:UP | DOWN | LEFT | RIGHT at:CGPointMake(l + half, face.y) reach:reach];
    }
    [self place:TRIANGLE | CIRCLE | CROSS | SQUARE at:face reach:reach];
    const BOOL low = wide && _low;
    const CGFloat sw = kShoulderW * k, sy = low ? b - 2 * half - 12 - kShoulderH / 2 : t + kShoulderH / 2 * k;
    // SELECT and START go between the d-pad and the right stick if they fit there, else between the shoulders.
    const CGFloat gap = (_right.centre.x - stick) - (l + 2 * stick + 24 + 2 * half);
    const CGFloat my = low && gap >= 170 ? b - 20 : sy;
    for (PadControl *c in _controls) {
        switch (c.button) {
        case L1: c.centre = CGPointMake(l + sw / 2, low ? sy - kShoulderH - 8 : sy); break;
        case L2: c.centre = low ? CGPointMake(l + sw / 2, sy) : CGPointMake(l + sw * 1.5 + 10, sy); break;
        case R1: c.centre = CGPointMake(r - sw / 2, low ? sy - kShoulderH - 8 : sy); break;
        case R2: c.centre = low ? CGPointMake(r - sw / 2, sy) : CGPointMake(r - sw * 1.5 - 10, sy); break;
        case SELECT: c.centre = under ? CGPointMake(mid - 42, b + 28) : wide ? CGPointMake(mid - 42, my) : CGPointMake(mid, b - stick - 22); break;
        case START:  c.centre = under ? CGPointMake(mid + 42, b + 28) : wide ? CGPointMake(mid + 42, my) : CGPointMake(mid, b - stick + 22); break;
        }
    }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (PadControl *c in _controls) {
        c.shape.position = c.centre;
        c.shape.affineTransform = CGAffineTransformMakeScale(k, k);
    }
    [CATransaction commit];
}

- (void)place:(uint32_t)group at:(CGPoint)p reach:(CGFloat)d
{
    for (PadControl *c in _controls) {
        if (!(c.button & group)) continue;
        const CGFloat dx = c.button & (RIGHT | CIRCLE) ? d : c.button & (LEFT | SQUARE) ? -d : 0;
        const CGFloat dy = c.button & (DOWN | CROSS) ? d : c.button & (UP | TRIANGLE) ? -d : 0;
        c.centre = CGPointMake(p.x + dx, p.y + dy);
    }
}

// How far a point is outside a control's edge.
- (CGFloat)from:(CGPoint)p to:(PadControl *)c
{
    const CGFloat w = c.size.width * _scale / 2, h = c.size.height * _scale / 2;
    const CGFloat dx = fabs(p.x - c.centre.x), dy = fabs(p.y - c.centre.y);
    return c.size.width == c.size.height ? fmax(0, hypot(dx, dy) - w) : hypot(fmax(0, dx - w), fmax(0, dy - h));
}

// The nearest control a finger comes down on. A little outside a button still counts, and more outside a stick.
- (PadControl *)controlAt:(CGPoint)p
{
    PadControl *best = nil;
    CGFloat nearest = 14;
    for (PadControl *c in _controls) {
        const CGFloat d = [self from:p to:c];
        if (d < nearest) { nearest = d; best = c; }
    }
    if (best) return best;
    nearest = 40;
    for (PadControl *c in @[ _left, _right ]) {
        const CGFloat d = [self from:p to:c];
        if (d < nearest) { nearest = d; best = c; }
    }
    return best;
}

// A thumb may slide to another button of the same cluster, once it is clearly nearer to that one.
- (PadControl *)slide:(PadControl *)from to:(CGPoint)p
{
    const uint32_t clusters[] = { UP | DOWN | LEFT | RIGHT, TRIANGLE | CIRCLE | CROSS | SQUARE, L1 | L2, R1 | R2 };
    uint32_t cluster = 0;
    for (int i = 0; i < 4; i++) if (from.button & clusters[i]) cluster = clusters[i];
    PadControl *best = from;
    CGFloat nearest = fmin(14, [self from:p to:from] - 6);
    for (PadControl *c in _controls) {
        if (c == from || !(c.button & cluster)) continue;
        const CGFloat d = [self from:p to:c];
        if (d < nearest) { nearest = d; best = c; }
    }
    return best;
}

// The furthest a stick moves, in points.
- (CGFloat)range { return 44 * _scale; }

// A stick's middle, kept far enough from the edges of the screen to push it every way.
- (CGPoint)originAt:(CGPoint)p
{
    const CGRect b = CGRectInset(self.bounds, [self range], [self range]);
    return CGPointMake(fmin(fmax(p.x, CGRectGetMinX(b)), CGRectGetMaxX(b)), fmin(fmax(p.y, CGRectGetMinY(b)), CGRectGetMaxY(b)));
}

- (void)update
{
    uint32_t buttons = 0;
    uint8_t axis[4] = { 128, 128, 128, 128 };
    NSMutableSet<PadControl *> *held = [NSMutableSet set];
    for (UITouch *touch in _touches.keyEnumerator.allObjects) {
        PadControl *c = [_touches objectForKey:touch];
        const CGPoint p = [touch locationInView:self];
        if (c.button) {
            c = [self slide:c to:p];
            [_touches setObject:c forKey:touch];
            buttons |= c.button;
            [held addObject:c];
            continue;
        }
        [held addObject:c];
        const CGFloat range = [self range], still = 0.08;   // a resting thumb trembles
        CGFloat x = p.x - c.origin.x, y = p.y - c.origin.y, n = hypot(x, y);
        if (n > range) {   // the stick follows a thumb past its rim, so turning back answers at once
            c.origin = [self originAt:CGPointMake(p.x - x / n * range, p.y - y / n * range)];
            x = p.x - c.origin.x; y = p.y - c.origin.y; n = hypot(x, y);
        }
        const CGFloat push = fmax(0, fmin(1, n / range) - still) / (1 - still);
        const int at = c == _left ? 0 : 2;
        axis[at] = (uint8_t)lround(128 + (n > 0 ? x / n * push : 0) * 127);
        axis[at + 1] = (uint8_t)lround(128 + (n > 0 ? y / n * push : 0) * 127);
    }
    ps3_pad_set_touch(buttons, axis[0], axis[1], axis[2], axis[3]);
    for (PadControl *c in _controls) {
        const BOOL on = [held containsObject:c];
        [CATransaction begin];
        [CATransaction setDisableActions:c.button || on];   // only a stick let go glides back
        [CATransaction setAnimationDuration:0.1];
        if (c.knob) {
            const int at = c == _left ? 0 : 2;
            const CGFloat travel = (kStick - kKnob) / 2;
            c.shape.position = on ? c.origin : c.centre;
            c.knob.position = CGPointMake(kStick / 2 + (axis[at] - 128) / 127.0 * travel,
                                          kStick / 2 + (axis[at + 1] - 128) / 127.0 * travel);
        } else {
            c.shape.fillColor = [UIColor colorWithWhite:on ? 1 : 0 alpha:on ? 0.5 : 0.35].CGColor;
        }
        [CATransaction commit];
    }
}

- (void)releaseAll
{
    [_touches removeAllObjects];
    [self update];
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event
{
    for (UITouch *t in touches) {
        const CGPoint p = [t locationInView:self];
        PadControl *c = [self controlAt:p];
        if (!c) continue;
        if (!c.button) {
            if ([_touches.objectEnumerator.allObjects containsObject:c]) continue;   // one thumb to a stick
            c.origin = [self originAt:p];
        }
        [_touches setObject:c forKey:t];
    }
    [self update];
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { [self update]; }
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event
{
    for (UITouch *t in touches) [_touches removeObjectForKey:t];
    [self update];
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { [self touchesEnded:touches withEvent:event]; }

@end
