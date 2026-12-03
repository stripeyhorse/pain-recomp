// On-screen controls: two sticks, the d-pad, the face buttons, the shoulders, START and SELECT.
#import <UIKit/UIKit.h>

@interface PadView : UIView
/// Where the controls go, in this view's coordinates, already inside the safe area.
@property (nonatomic) CGRect area;
/// The shoulder buttons stacked over the sticks instead of in the top corners.
@property (nonatomic) BOOL low;
- (void)releaseAll;
@end
