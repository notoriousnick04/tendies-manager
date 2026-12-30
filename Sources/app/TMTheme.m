#import "TMTheme.h"

static UIColor *TMHexColor(uint32_t rgb) {
    return [UIColor colorWithRed:((rgb >> 16) & 0xFF) / 255.0
                           green:((rgb >> 8) & 0xFF) / 255.0
                            blue:(rgb & 0xFF) / 255.0
                           alpha:1.0];
}

@interface TMPillLabel : UILabel
@property (nonatomic, assign) UIEdgeInsets contentInsets;
@end

@implementation TMPillLabel

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _contentInsets = UIEdgeInsetsMake(4, 9, 4, 9);
        self.layer.cornerCurve = kCACornerCurveContinuous;
        self.clipsToBounds = YES;
    }
    return self;
}

- (CGSize)intrinsicContentSize {
    CGSize base = [super intrinsicContentSize];
    return CGSizeMake(base.width + self.contentInsets.left + self.contentInsets.right,
                      base.height + self.contentInsets.top + self.contentInsets.bottom);
}

- (CGSize)sizeThatFits:(CGSize)size {
    CGSize base = [super sizeThatFits:size];
    return CGSizeMake(base.width + self.contentInsets.left + self.contentInsets.right,
                      base.height + self.contentInsets.top + self.contentInsets.bottom);
}

- (void)drawTextInRect:(CGRect)rect {
    [super drawTextInRect:UIEdgeInsetsInsetRect(rect, self.contentInsets)];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    self.layer.cornerRadius = MIN(self.bounds.size.height, self.bounds.size.width) / 2.0;
}

@end

@implementation TMTheme

+ (UIColor *)accentColor { return TMHexColor(0x665CFF); }
+ (UIColor *)accentSecondaryColor { return TMHexColor(0xB25CFF); }
+ (UIColor *)successColor { return TMHexColor(0x2FBF71); }
+ (UIColor *)warningColor { return TMHexColor(0xFFB020); }

+ (NSArray<UIColor *> *)accentGradientColors {
    return @[ [self accentColor], [self accentSecondaryColor] ];
}

+ (UIColor *)cardColor {
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *trait) {
        return trait.userInterfaceStyle == UIUserInterfaceStyleDark
            ? [UIColor colorWithRed:0.118 green:0.118 blue:0.137 alpha:1.0]
            : UIColor.whiteColor;
    }];
}

+ (UIColor *)cardStrokeColor {
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *trait) {
        return trait.userInterfaceStyle == UIUserInterfaceStyleDark
            ? [UIColor colorWithWhite:1.0 alpha:0.08]
            : [UIColor colorWithWhite:0.0 alpha:0.06];
    }];
}

+ (UIColor *)mutedFillColor {
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *trait) {
        return trait.userInterfaceStyle == UIUserInterfaceStyleDark
            ? [UIColor colorWithWhite:1.0 alpha:0.10]
            : [UIColor colorWithWhite:0.0 alpha:0.05];
    }];
}

+ (UIFont *)roundedFontOfSize:(CGFloat)size weight:(UIFontWeight)weight {
    UIFont *base = [UIFont systemFontOfSize:size weight:weight];
    UIFontDescriptor *descriptor = [base.fontDescriptor fontDescriptorWithDesign:UIFontDescriptorSystemDesignRounded];
    return descriptor ? [UIFont fontWithDescriptor:descriptor size:size] : base;
}

+ (UIFont *)roundedTitleFont {
    UIFont *scaled = [UIFontMetrics.defaultMetrics scaledFontForFont:[self roundedFontOfSize:24 weight:UIFontWeightBold]];
    return scaled;
}

+ (UIFont *)roundedHeadlineFont {
    UIFont *scaled = [UIFontMetrics.defaultMetrics scaledFontForFont:[self roundedFontOfSize:16 weight:UIFontWeightSemibold]];
    return scaled;
}

+ (UIFont *)monoFontOfSize:(CGFloat)size weight:(UIFontWeight)weight {
    return [UIFont monospacedSystemFontOfSize:size weight:weight];
}

+ (void)applyAccentGradientToLayer:(CAGradientLayer *)layer {
    layer.colors = @[ (id)[self accentColor].CGColor, (id)[self accentSecondaryColor].CGColor ];
    layer.startPoint = CGPointMake(0.0, 0.0);
    layer.endPoint = CGPointMake(1.0, 1.0);
}

+ (UIImage *)iconTileWithSymbol:(NSString *)symbol
                           size:(CGFloat)size
                         colors:(NSArray<UIColor *> *)colors
                   cornerRadius:(CGFloat)cornerRadius {
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.opaque = NO;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(size, size) format:format];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGRect rect = CGRectMake(0, 0, size, size);
        UIBezierPath *clip = [UIBezierPath bezierPathWithRoundedRect:rect cornerRadius:cornerRadius];
        [clip addClip];

        CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
        NSArray *cgColors = @[
            (id)(colors.firstObject ?: [TMTheme accentColor]).CGColor,
            (id)(colors.lastObject ?: colors.firstObject ?: [TMTheme accentSecondaryColor]).CGColor
        ];
        CGFloat locations[2] = { 0.0, 1.0 };
        CGGradientRef gradient = CGGradientCreateWithColors(space, (__bridge CFArrayRef)cgColors, locations);
        if (gradient) {
            CGContextDrawLinearGradient(ctx.CGContext, gradient, CGPointMake(0, 0), CGPointMake(size, size), 0);
            CGGradientRelease(gradient);
        }
        CGColorSpaceRelease(space);

        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:size * 0.44
                                                                                         weight:UIImageSymbolWeightSemibold];
        UIImage *glyph = symbol.length ? [UIImage systemImageNamed:symbol withConfiguration:cfg] : nil;
        if (glyph) {
            glyph = [glyph imageWithTintColor:UIColor.whiteColor renderingMode:UIImageRenderingModeAlwaysOriginal];
            CGSize gs = glyph.size;
            [glyph drawInRect:CGRectMake((size - gs.width) / 2.0, (size - gs.height) / 2.0, gs.width, gs.height)];
        }
    }];
}

+ (UIImage *)placeholderPosterImageWithSize:(CGSize)size {
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.opaque = YES;
    format.scale = 1.0;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
        NSArray *cgColors = @[
            (id)TMHexColor(0x23233A).CGColor,
            (id)TMHexColor(0x14141F).CGColor
        ];
        CGFloat locations[2] = { 0.0, 1.0 };
        CGGradientRef gradient = CGGradientCreateWithColors(space, (__bridge CFArrayRef)cgColors, locations);
        if (gradient) {
            CGContextDrawLinearGradient(ctx.CGContext, gradient, CGPointMake(0, 0), CGPointMake(size.width, size.height), 0);
            CGGradientRelease(gradient);
        }
        CGColorSpaceRelease(space);

        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:MIN(size.width, size.height) * 0.22
                                                                                         weight:UIImageSymbolWeightRegular];
        UIImage *glyph = [UIImage systemImageNamed:@"photo.on.rectangle.angled" withConfiguration:cfg];
        glyph = [glyph imageWithTintColor:[UIColor colorWithWhite:1.0 alpha:0.16] renderingMode:UIImageRenderingModeAlwaysOriginal];
        if (glyph) {
            CGFloat x = (size.width - glyph.size.width) / 2.0;
            CGFloat y = (size.height - glyph.size.height) / 2.0;
            [glyph drawInRect:CGRectMake(x, y, glyph.size.width, glyph.size.height)];
        }
    }];
}

+ (UILabel *)pillLabelWithText:(NSString *)text
                        symbol:(nullable NSString *)symbol
                     textColor:(UIColor *)textColor
               backgroundColor:(UIColor *)backgroundColor {
    UIFont *font = [self roundedFontOfSize:11 weight:UIFontWeightBold];
    NSMutableAttributedString *attr = [[NSMutableAttributedString alloc] init];
    if (symbol.length) {
        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:9.5
                                                                                         weight:UIImageSymbolWeightBold];
        UIImage *img = [UIImage systemImageNamed:symbol withConfiguration:cfg];
        img = [img imageWithTintColor:textColor renderingMode:UIImageRenderingModeAlwaysOriginal];
        if (img) {
            NSTextAttachment *att = [[NSTextAttachment alloc] init];
            att.image = img;
            att.bounds = CGRectMake(0, -1.0, img.size.width, img.size.height);
            [attr appendAttributedString:[NSAttributedString attributedStringWithAttachment:att]];
            [attr appendAttributedString:[[NSAttributedString alloc] initWithString:@" "
                                                                          attributes:@{ NSFontAttributeName: font }]];
        }
    }
    [attr appendAttributedString:[[NSAttributedString alloc] initWithString:text
                                                                  attributes:@{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: textColor
    }]];
    TMPillLabel *label = [[TMPillLabel alloc] initWithFrame:CGRectZero];
    label.attributedText = attr;
    label.backgroundColor = backgroundColor;
    label.textAlignment = NSTextAlignmentCenter;
    [label setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [label setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    return label;
}

+ (void)applyCardShadowToLayer:(CALayer *)layer {
    layer.shadowColor = UIColor.blackColor.CGColor;
    layer.shadowOpacity = 0.10;
    layer.shadowRadius = 14.0;
    layer.shadowOffset = CGSizeMake(0.0, 6.0);
}

@end

@interface TMGradientButton ()
@property (nonatomic, strong) CAGradientLayer *gradientLayer;
@property (nonatomic, strong) CALayer *highlightLayer;
@property (nonatomic, copy) NSArray<UIColor *> *configuredColors;
@end

@implementation TMGradientButton

- (instancetype)initWithTitle:(NSString *)title symbol:(nullable NSString *)symbolName {
    self = [super initWithFrame:CGRectZero];
    if (self) {
        _cornerRadius = 16.0;
        _disabledOpacity = 0.55;
        _gradientLayer = [[CAGradientLayer alloc] init];
        _highlightLayer = [[CALayer alloc] init];
        _highlightLayer.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.14].CGColor;
        _highlightLayer.opacity = 0.0f;
        [self.layer insertSublayer:_gradientLayer atIndex:0];
        [self.layer insertSublayer:_highlightLayer above:_gradientLayer];
        self.layer.masksToBounds = YES;
        self.layer.cornerCurve = kCACornerCurveContinuous;
        self.layer.cornerRadius = _cornerRadius;
        self.tintColor = UIColor.whiteColor;
        [self setGradientColors:[TMTheme accentGradientColors]];
        [self setButtonTitle:title symbol:symbolName];
    }
    return self;
}

- (NSArray<UIColor *> *)gradientColors {
    return self.configuredColors ?: [TMTheme accentGradientColors];
}

- (void)setCornerRadius:(CGFloat)cornerRadius {
    _cornerRadius = cornerRadius;
    self.layer.cornerRadius = cornerRadius;
    [self setNeedsLayout];
}

- (void)setGradientColors:(NSArray<UIColor *> *)colors {
    if (colors.count == 0) colors = [TMTheme accentGradientColors];
    self.configuredColors = colors;
    UIColor *first = colors.firstObject;
    UIColor *last = colors.lastObject ?: first;
    self.gradientLayer.colors = @[ (id)first.CGColor, (id)last.CGColor ];
    self.gradientLayer.startPoint = CGPointMake(0.0, 0.0);
    self.gradientLayer.endPoint = CGPointMake(1.0, 1.0);
    [self updateOpacity];
}

- (void)setButtonTitle:(NSString *)title symbol:(nullable NSString *)symbolName {
    UIButtonConfiguration *config = [UIButtonConfiguration plainButtonConfiguration];
    config.title = title;
    if (symbolName.length) {
        UIImageSymbolConfiguration *symCfg = [UIImageSymbolConfiguration configurationWithPointSize:16.0
                                                                                             weight:UIImageSymbolWeightSemibold];
        config.image = [UIImage systemImageNamed:symbolName withConfiguration:symCfg];
        config.imagePadding = 8.0;
        config.imagePlacement = NSDirectionalRectEdgeLeading;
    }
    config.baseForegroundColor = UIColor.whiteColor;
    config.contentInsets = NSDirectionalEdgeInsetsMake(0, 12, 0, 12);
    config.titleLineBreakMode = NSLineBreakByTruncatingMiddle;
    config.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *incoming) {
        NSMutableDictionary<NSAttributedStringKey, id> *out = [incoming mutableCopy];
        out[NSFontAttributeName] = [TMTheme roundedFontOfSize:17 weight:UIFontWeightSemibold];
        return out;
    };
    self.configuration = config;
}

- (void)setEnabled:(BOOL)enabled {
    [super setEnabled:enabled];
    [self updateOpacity];
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    [CATransaction begin];
    [CATransaction setAnimationDuration:0.15];
    self.highlightLayer.opacity = highlighted ? 1.0f : 0.0f;
    [CATransaction commit];
}

- (void)setDisabledOpacity:(CGFloat)disabledOpacity {
    _disabledOpacity = disabledOpacity;
    [self updateOpacity];
}

- (void)updateOpacity {
    self.gradientLayer.opacity = self.enabled ? 1.0f : (float)self.disabledOpacity;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    self.layer.cornerRadius = self.cornerRadius;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.gradientLayer.frame = self.bounds;
    self.highlightLayer.frame = self.bounds;
    [CATransaction commit];
}

@end
