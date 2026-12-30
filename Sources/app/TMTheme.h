#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Shared visual language for the Tendies Manager screens: violet accent
/// gradient, rounded display type, adaptive card surfaces, and small helpers
/// for tiles, pills, and gradient buttons.
@interface TMTheme : NSObject

+ (UIColor *)accentColor;
+ (UIColor *)accentSecondaryColor;
+ (UIColor *)successColor;
+ (UIColor *)warningColor;
+ (UIColor *)cardColor;
+ (UIColor *)cardStrokeColor;
+ (UIColor *)mutedFillColor;
+ (NSArray<UIColor *> *)accentGradientColors;

+ (UIFont *)roundedFontOfSize:(CGFloat)size weight:(UIFontWeight)weight;
+ (UIFont *)roundedTitleFont;
+ (UIFont *)roundedHeadlineFont;
+ (UIFont *)monoFontOfSize:(CGFloat)size weight:(UIFontWeight)weight;

+ (void)applyAccentGradientToLayer:(CAGradientLayer *)layer;
+ (UIImage *)iconTileWithSymbol:(NSString *)symbol
                           size:(CGFloat)size
                         colors:(NSArray<UIColor *> *)colors
                   cornerRadius:(CGFloat)cornerRadius;
+ (UIImage *)placeholderPosterImageWithSize:(CGSize)size;
+ (UILabel *)pillLabelWithText:(NSString *)text
                        symbol:(nullable NSString *)symbol
                     textColor:(UIColor *)textColor
               backgroundColor:(UIColor *)backgroundColor;
+ (void)applyCardShadowToLayer:(CALayer *)layer;

@end

/// Filled gradient call-to-action button. Keeps the gradient, icon, and title
/// in sync across enabled/highlighted/disabled states.
@interface TMGradientButton : UIButton

@property (nonatomic, assign) CGFloat cornerRadius;
@property (nonatomic, assign) CGFloat disabledOpacity;
@property (nonatomic, copy, readonly) NSArray<UIColor *> *gradientColors;

- (instancetype)initWithTitle:(NSString *)title symbol:(nullable NSString *)symbolName;
- (void)setGradientColors:(NSArray<UIColor *> *)colors;
- (void)setButtonTitle:(NSString *)title symbol:(nullable NSString *)symbolName;

@end

NS_ASSUME_NONNULL_END
