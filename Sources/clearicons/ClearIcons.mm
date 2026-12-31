// Clear Icons — iOS 18 SpringBoard tweak.
// Gives every icon an iOS 26-style liquid-glass treatment: a live blurred
// backdrop under the icon tile, graded translucent artwork above it, and a
// specular bloom / glass rim overlay.
//
// Prefs (/var/mobile/Library/Preferences/com.killywilly.clearicons.plist):
//   enabled  BOOL  default YES
//   style    int   0 = light clear, 1 = dark clear, 2 = auto (follow UI style)
//   alpha    float default 0.62, clamped 0.25..1.0 (tile opacity)

#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreImage/CoreImage.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <notify.h>
#import <math.h>
#import <stdarg.h>

static NSString *const kPrefsDomain = @"com.killywilly.clearicons";
static NSString *const kPrefsChangedDarwin = @"com.killywilly.clearicons.changed";

static const void *kOrigImageKey = &kOrigImageKey;
static const void *kProcessedKey = &kProcessedKey;
static const void *kGlassViewKey = &kGlassViewKey;
static const void *kGlassOverlayKey = &kGlassOverlayKey;
static const void *kGlassStyleKey = &kGlassStyleKey;
static const void *kMiniOrigKey = &kMiniOrigKey;
static const void *kMiniOutKey = &kMiniOutKey;
static const void *kMiniSigKey = &kMiniSigKey;
static const void *kMiniPendingKey = &kMiniPendingKey;

static BOOL gEnabled = YES;
static NSInteger gStyle = 0;
static CGFloat gAlpha = 0.62;

static NSMapTable *gCache = nil;
static NSHashTable *gIconViews = nil;
static CIContext *gCIContext = nil;
static CGColorSpaceRef gColorSpace = NULL;
static int gNotifyToken = 0;

static void (*orig_setDisplayedImage)(id, SEL, UIImage *);
static void (*orig_updateImageContents)(id, SEL, UIImage *, id, BOOL, BOOL);
static void (*orig_traitChange)(id, SEL, UITraitCollection *);
static void (*orig_layoutSubviews)(id, SEL);
static void (*orig_folderLayoutSubviews)(id, SEL);
static void (*orig_didMoveToSuperview)(id, SEL);
static void (*orig_configureGridMiniLayer)(id, SEL, id);
static void (*orig_fulfillGridLayer)(id, SEL, id);
static void (*orig_folderCacheUpdate)(id, SEL, id, id, id);
static id (*orig_cacheImageForPage)(id, SEL, NSUInteger, id, id);

static void CILog(NSString *fmt, ...) {
	va_list args;
	va_start(args, fmt);
	NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
	va_end(args);
	NSLog(@"[ClearIcons] %@", msg);
	static NSString *const kLogPath = @"/var/mobile/clearicons.log";
	FILE *f = fopen([kLogPath fileSystemRepresentation], "a");
	if (f) {
		fprintf(f, "%s\n", [msg UTF8String]);
		fclose(f);
	}
}

static void ReloadPrefs(void) {
	CFStringRef domain = (__bridge CFStringRef)kPrefsDomain;
	CFPreferencesAppSynchronize(domain);

	BOOL enabled = YES;
	CFPropertyListRef v = CFPreferencesCopyAppValue(CFSTR("enabled"), domain);
	if (v) {
		if (CFGetTypeID(v) == CFBooleanGetTypeID()) {
			enabled = CFBooleanGetValue((CFBooleanRef)v);
		}
		CFRelease(v);
	}

	NSInteger style = 0;
	v = CFPreferencesCopyAppValue(CFSTR("style"), domain);
	if (v) {
		if (CFGetTypeID(v) == CFNumberGetTypeID()) {
			int s = 0;
			if (CFNumberGetValue((CFNumberRef)v, kCFNumberIntType, &s) && s >= 0 && s <= 2) {
				style = s;
			}
		}
		CFRelease(v);
	}

	CGFloat alpha = 0.62;
	v = CFPreferencesCopyAppValue(CFSTR("alpha"), domain);
	if (v) {
		if (CFGetTypeID(v) == CFNumberGetTypeID()) {
			double a = 0.62;
			if (CFNumberGetValue((CFNumberRef)v, kCFNumberDoubleType, &a)) {
				if (a < 0.25) a = 0.25;
				if (a > 1.0) a = 1.0;
				alpha = (CGFloat)a;
			}
		}
		CFRelease(v);
	}

	gEnabled = enabled;
	gStyle = style;
	gAlpha = alpha;
}

static NSInteger ResolveStyle(UITraitCollection *tc) {
	if (gStyle != 2) return gStyle;
	return (tc.userInterfaceStyle == UIUserInterfaceStyleDark) ? 1 : 0;
}

static CGImageRef RenderFiltered(CGImageRef cg, NSInteger style) {
	CIImage *in = [CIImage imageWithCGImage:cg];
	if (!in) return NULL;
	CIFilter *f = [CIFilter filterWithName:@"CIColorControls"];
	if (!f) return NULL;
	[f setValue:in forKey:kCIInputImageKey];
	[f setValue:@(style == 1 ? 0.42 : 0.55) forKey:kCIInputSaturationKey];
	[f setValue:@(style == 1 ? -0.02 : 0.02) forKey:kCIInputBrightnessKey];
	[f setValue:@1.05 forKey:kCIInputContrastKey];
	CIImage *out = f.outputImage;
	if (!out) return NULL;
	return [gCIContext createCGImage:out fromRect:out.extent];
}

static CGImageRef CreateClearCGImage(CGImageRef cg, NSInteger style, CGFloat alpha) {
	if (!cg) return NULL;
	size_t w = CGImageGetWidth(cg);
	size_t h = CGImageGetHeight(cg);
	if (w < 24 || h < 24 || w > 4096 || h > 4096) return NULL;

	if (!gColorSpace) {
		gColorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
		if (!gColorSpace) return NULL;
	}

	CGImageRef filtered = RenderFiltered(cg, style);
	CGImageRef base = filtered ? filtered : CGImageRetain(cg);

	CGContextRef ctx = CGBitmapContextCreate(NULL, w, h, 8, 0, gColorSpace,
	                                         kCGImageAlphaPremultipliedLast);
	if (!ctx) {
		CGImageRelease(base);
		return NULL;
	}
	CGRect rect = CGRectMake(0, 0, (CGFloat)w, (CGFloat)h);
	CGContextDrawImage(ctx, rect, base);
	CGImageRelease(base);

	CGFloat r = (CGFloat)w * 0.2237;
	UIBezierPath *clip = [UIBezierPath bezierPathWithRoundedRect:rect cornerRadius:r];
	CGContextSaveGState(ctx);
	CGContextAddPath(ctx, clip.CGPath);
	CGContextClip(ctx);

	// The underlay supplies the blurred wallpaper. This tint only gives the
	// tile its own glass body so an icon does not look like a bare cutout.
	CGFloat lightWash[8] = {1, 1, 1, 0.16, 1, 1, 1, 0.02};
	CGFloat darkWash[8] = {0, 0, 0, 0.24, 0, 0, 0, 0.08};
	CGFloat locs[2] = {0.0, 1.0};
	CGGradientRef wash = CGGradientCreateWithColorComponents(
		gColorSpace, style == 1 ? darkWash : lightWash, locs, 2);
	if (wash) {
		CGContextDrawLinearGradient(ctx, wash,
		                            CGPointMake(0, (CGFloat)h),
		                            CGPointMake((CGFloat)w, 0),
		                            (CGGradientDrawingOptions)0);
		CGGradientRelease(wash);
	}
	CGContextRestoreGState(ctx);

	CGImageRef opaque = CGBitmapContextCreateImage(ctx);
	CGContextRelease(ctx);
	if (!opaque) return NULL;

	CGContextRef outCtx = CGBitmapContextCreate(NULL, w, h, 8, 0, gColorSpace,
	                                            kCGImageAlphaPremultipliedLast);
	if (!outCtx) {
		CGImageRelease(opaque);
		return NULL;
	}
	CGContextSetAlpha(outCtx, alpha);
	CGContextDrawImage(outCtx, rect, opaque);
	CGImageRelease(opaque);
	CGImageRef clear = CGBitmapContextCreateImage(outCtx);
	CGContextRelease(outCtx);
	return clear;
}

static UIImage *RenderClearIcon(UIImage *src, NSInteger style, CGFloat alpha) {
	if (!src) return nil;
	CGImageRef clear = CreateClearCGImage(src.CGImage, style, alpha);
	if (!clear) return nil;
	UIImage *result = [UIImage imageWithCGImage:clear scale:src.scale orientation:UIImageOrientationUp];
	CGImageRelease(clear);
	return result;
}

static UIImage *ClearVariantImage(UIImage *src, NSInteger style, CGFloat alpha) {
	if (!src) return nil;
	if (objc_getAssociatedObject(src, kProcessedKey)) return src;

	NSString *key = [NSString stringWithFormat:@"%ld-%.3f", (long)style, alpha];
	@synchronized (gCache) {
		UIImage *cached = [[gCache objectForKey:src] objectForKey:key];
		if (cached) return cached;
	}

	UIImage *out = RenderClearIcon(src, style, alpha);
	if (!out) return src;
	objc_setAssociatedObject(out, kProcessedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

	@synchronized (gCache) {
		if ([gCache count] > 400) [gCache removeAllObjects];
		NSMutableDictionary *perImage = [gCache objectForKey:src];
		if (!perImage) {
			perImage = [NSMutableDictionary dictionary];
			[gCache setObject:perImage forKey:src];
		}
		perImage[key] = out;
	}
	return out;
}

#pragma mark - Live glass underlay

static CGFloat CornerRadiusOf(UIView *view) {
	CGSize size = view.bounds.size;
	CGFloat fallback = MIN(size.width, size.height) * 0.2237;
	SEL sel = sel_registerName("continuousCornerRadius");
	if (![view respondsToSelector:sel]) return fallback;
	IMP imp = [view methodForSelector:sel];
	CGFloat r = ((CGFloat (*)(id, SEL))imp)(view, sel);
	if (r > 0.0 && r < MIN(size.width, size.height)) return r;
	return fallback;
}

static UIBlurEffectStyle BlurStyleFor(NSInteger style) {
	return style == 1 ? UIBlurEffectStyleSystemUltraThinMaterialDark
	                  : UIBlurEffectStyleSystemUltraThinMaterialLight;
}

static id CACreateFilter(NSString *name) {
	Class cls = NSClassFromString(@"CAFilter");
	if (!cls) return nil;
	SEL sel = sel_registerName("filterWithName:");
	if (![(id)cls respondsToSelector:sel]) return nil;
	IMP imp = [(id)cls methodForSelector:sel];
	id (*fn)(id, SEL, NSString *) = (id (*)(id, SEL, NSString *))imp;
	return fn((id)cls, sel, name);
}

static void InstallGlassBackground(UIView *glass, NSInteger style, CGFloat minSide) {
	for (CALayer *old in [glass.layer.sublayers copy]) {
		[old removeFromSuperlayer];
	}
	Class backdropClass = NSClassFromString(@"CABackdropLayer");
	if (backdropClass) {
		CALayer *backdrop = [(CALayer *)[(id)backdropClass alloc] init];
		backdrop.frame = glass.bounds;
		backdrop.name = @"clearicons.backdrop";
		backdrop.masksToBounds = YES;
		NSMutableArray *filters = [NSMutableArray array];
		id blur = CACreateFilter(@"gaussianBlur");
		if (blur) {
			[blur setValue:@(MAX(4.0, minSide * 0.18)) forKey:@"inputRadius"];
			[filters addObject:blur];
		}
		id sat = CACreateFilter(@"colorSaturate");
		if (sat) {
			[sat setValue:@(style == 1 ? 1.35 : 1.55) forKey:@"inputAmount"];
			[filters addObject:sat];
		}
		if (filters.count > 0) backdrop.filters = filters;
		[glass.layer addSublayer:backdrop];
		glass.backgroundColor = style == 1
			? [UIColor colorWithWhite:0.0 alpha:0.18]
			: [UIColor colorWithWhite:1.0 alpha:0.10];
		return;
	}
	UIVisualEffectView *fallback =
		[[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:BlurStyleFor(style)]];
	fallback.userInteractionEnabled = NO;
	fallback.opaque = NO;
	fallback.backgroundColor = [UIColor clearColor];
	fallback.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
	fallback.frame = glass.bounds;
	[glass addSubview:fallback];
}

static BOOL IsFolderIconView(id view) {
	Class cls = objc_getClass("SBFolderIconImageView");
	return cls && [view isKindOfClass:cls];
}

static void SetFolderMaterialHidden(UIView *view, BOOL hidden) {
	if (!IsFolderIconView(view)) return;
	for (UIView *sub in view.subviews) {
		NSString *cls = NSStringFromClass([sub class]);
		if ([cls hasPrefix:@"MTMaterialView"] || [cls containsString:@"MaterialView"]) {
			sub.hidden = hidden;
		}
	}
}

static void HideGlass(UIView *view) {
	UIView *glass = objc_getAssociatedObject(view, kGlassViewKey);
	if ([glass isKindOfClass:[UIView class]]) glass.hidden = YES;
	CALayer *overlay = objc_getAssociatedObject(view, kGlassOverlayKey);
	overlay.hidden = YES;
	SetFolderMaterialHidden(view, NO);
}

static CALayer *BadgeLayerForView(UIView *view) {
	for (UIView *sub in view.subviews) {
		if ([NSStringFromClass([sub class]) containsString:@"Badge"]) return sub.layer;
		CALayer *nested = BadgeLayerForView(sub);
		if (nested) return nested;
	}
	return nil;
}

static BOOL FolderContentPresent(UIView *view) {
	for (UIView *sub in view.subviews) {
		NSString *cls = NSStringFromClass([sub class]);
		if ([cls containsString:@"SBFloatyFolder"] || [cls containsString:@"SBFolderBackground"] ||
		    [cls containsString:@"SBFolderScrollView"]) return YES;
		if (FolderContentPresent(sub)) return YES;
	}
	return NO;
}

static void EnsureGlass(UIView *view, NSInteger style, BOOL visible) {
	if (!gEnabled) {
		HideGlass(view);
		return;
	}
	CGRect bounds = view.bounds;
	CGFloat minSide = MIN(bounds.size.width, bounds.size.height);
	if (minSide < 16.0 || minSide > 4096.0) return;

	UIView *host = view.superview;
	if (!host) {
		HideGlass(view);
		return;
	}

	if (IsFolderIconView(view) && FolderContentPresent(view)) {
		UIView *existingGlass = objc_getAssociatedObject(view, kGlassViewKey);
		if ([existingGlass isKindOfClass:[UIView class]]) existingGlass.hidden = YES;
		CALayer *existingOverlay = objc_getAssociatedObject(view, kGlassOverlayKey);
		existingOverlay.hidden = YES;
		return;
	}

	UIView *glass = objc_getAssociatedObject(view, kGlassViewKey);
	if (!glass) {
		glass = [[UIView alloc] initWithFrame:view.bounds];
		glass.userInteractionEnabled = NO;
		glass.opaque = NO;
		glass.backgroundColor = [UIColor clearColor];
		glass.clipsToBounds = YES;
		glass.translatesAutoresizingMaskIntoConstraints = NO;
		glass.layer.cornerCurve = kCACornerCurveContinuous;
		glass.layer.masksToBounds = YES;
		[host insertSubview:glass belowSubview:view];
		[NSLayoutConstraint activateConstraints:@[
			[glass.leadingAnchor constraintEqualToAnchor:view.leadingAnchor],
			[glass.trailingAnchor constraintEqualToAnchor:view.trailingAnchor],
			[glass.topAnchor constraintEqualToAnchor:view.topAnchor],
			[glass.bottomAnchor constraintEqualToAnchor:view.bottomAnchor],
		]];
		InstallGlassBackground(glass, style, minSide);
		objc_setAssociatedObject(view, kGlassViewKey, glass, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
		objc_setAssociatedObject(view, kGlassStyleKey, @(style), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
		[gIconViews addObject:view];
	} else {
		NSNumber *prevStyle = objc_getAssociatedObject(view, kGlassStyleKey);
		if (prevStyle.integerValue != style) {
			InstallGlassBackground(glass, style, minSide);
			objc_setAssociatedObject(view, kGlassStyleKey, @(style), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
		}
		if (glass.superview != host) {
			[glass removeFromSuperview];
			glass.translatesAutoresizingMaskIntoConstraints = NO;
			[host insertSubview:glass belowSubview:view];
			[NSLayoutConstraint activateConstraints:@[
				[glass.leadingAnchor constraintEqualToAnchor:view.leadingAnchor],
				[glass.trailingAnchor constraintEqualToAnchor:view.trailingAnchor],
				[glass.topAnchor constraintEqualToAnchor:view.topAnchor],
				[glass.bottomAnchor constraintEqualToAnchor:view.bottomAnchor],
			]];
		}
	}

	CALayer *overlay = objc_getAssociatedObject(view, kGlassOverlayKey);
	if (!overlay) {
		overlay = [CALayer layer];
		overlay.cornerCurve = kCACornerCurveContinuous;
		overlay.masksToBounds = YES;
		overlay.name = @"clearicons.glassOverlay";

		CAGradientLayer *bloom = [CAGradientLayer layer];
		bloom.name = @"clearicons.bloom";
		bloom.type = kCAGradientLayerRadial;
		bloom.startPoint = CGPointMake(0.28, 0.24);
		bloom.endPoint = CGPointMake(0.86, 0.82);
		bloom.locations = @[@0.0, @1.0];
		[overlay addSublayer:bloom];

		CAGradientLayer *sheen = [CAGradientLayer layer];
		sheen.name = @"clearicons.sheen";
		sheen.startPoint = CGPointMake(0.5, 0.0);
		sheen.endPoint = CGPointMake(0.5, 1.0);
		sheen.locations = @[@0.0, @1.0];
		[overlay addSublayer:sheen];

		CAShapeLayer *rim = [CAShapeLayer layer];
		rim.name = @"clearicons.rim";
		rim.fillColor = [UIColor clearColor].CGColor;
		[overlay addSublayer:rim];

		CAShapeLayer *inner = [CAShapeLayer layer];
		inner.name = @"clearicons.inner";
		inner.fillColor = [UIColor clearColor].CGColor;
		[overlay addSublayer:inner];

		objc_setAssociatedObject(view, kGlassOverlayKey, overlay, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	}
	{
		CALayer *badge = BadgeLayerForView(view);
		NSArray *subs = view.layer.sublayers;
		NSUInteger oi = [subs indexOfObjectIdenticalTo:overlay];
		NSUInteger bi = (badge && badge.superlayer == view.layer)
			? [subs indexOfObjectIdenticalTo:badge] : NSNotFound;
		BOOL ok;
		if (bi != NSNotFound) {
			ok = (oi != NSNotFound && oi == bi - 1);
		} else {
			ok = (oi != NSNotFound && oi == subs.count - 1);
		}
		if (!ok) {
			[overlay removeFromSuperlayer];
			if (bi != NSNotFound) [view.layer insertSublayer:overlay below:badge];
			else [view.layer addSublayer:overlay];
		}
	}
	if (IsFolderIconView(view)) {
		SetFolderMaterialHidden(view, YES);
	}

	CGFloat radius = CornerRadiusOf(view);
	glass.layer.cornerRadius = radius;
	for (CALayer *sub in glass.layer.sublayers) {
		if ([sub.name isEqualToString:@"clearicons.backdrop"]) sub.frame = glass.bounds;
	}
	glass.hidden = !visible;

	overlay.frame = bounds;
	overlay.cornerRadius = radius;
	overlay.hidden = !visible;

	CAGradientLayer *bloom = nil;
	CAGradientLayer *sheen = nil;
	CAShapeLayer *rim = nil;
	CAShapeLayer *inner = nil;
	for (CALayer *sub in overlay.sublayers) {
		if ([sub isKindOfClass:[CAGradientLayer class]]) {
			CAGradientLayer *g = (CAGradientLayer *)sub;
			if ([g.name isEqualToString:@"clearicons.bloom"]) bloom = g;
			else if ([g.name isEqualToString:@"clearicons.sheen"]) sheen = g;
		} else if ([sub isKindOfClass:[CAShapeLayer class]]) {
			CAShapeLayer *shape = (CAShapeLayer *)sub;
			if ([shape.name isEqualToString:@"clearicons.rim"]) rim = shape;
			else if ([shape.name isEqualToString:@"clearicons.inner"]) inner = shape;
		}
	}

	if (bloom) {
		bloom.frame = bounds;
		CGFloat a = style == 1 ? 0.16 : 0.30;
		bloom.colors = @[(id)[UIColor colorWithWhite:1.0 alpha:a].CGColor,
		                 (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor];
	}
	if (sheen) {
		sheen.frame = CGRectMake(0.0, 0.0, bounds.size.width, bounds.size.height * 0.46);
		sheen.hidden = (style == 1);
		sheen.colors = @[(id)[UIColor colorWithWhite:1.0 alpha:0.22].CGColor,
		                 (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor];
	}

	CGFloat line = MAX(1.0, minSide * 0.015);
	CGFloat inset = line * 0.5 + minSide * 0.008;
	if (rim) {
		CGRect r = CGRectInset(bounds, inset, inset);
		rim.frame = bounds;
		rim.path = [UIBezierPath bezierPathWithRoundedRect:r
		                                      cornerRadius:MAX(0.0, radius - inset)].CGPath;
		rim.lineWidth = line;
		rim.strokeColor = [UIColor colorWithWhite:1.0
		                                    alpha:(style == 1 ? 0.36 : 0.60)].CGColor;
	}
	if (inner) {
		CGFloat iInset = inset + line * 1.25;
		CGRect r = CGRectInset(bounds, iInset, iInset);
		inner.frame = bounds;
		inner.path = [UIBezierPath bezierPathWithRoundedRect:r
		                                        cornerRadius:MAX(0.0, radius - iInset)].CGPath;
		inner.lineWidth = MAX(1.0, line * 0.65);
		inner.strokeColor = [UIColor colorWithWhite:0.0
		                                    alpha:(style == 1 ? 0.28 : 0.14)].CGColor;
	}
}

#pragma mark - Folder preview mini icons

static CGImageRef CreateMiniClearCGImage(CGImageRef cg, NSInteger style, CGFloat alpha);

static BOOL CellHasVisiblePixels(CGImageRef cell) {
	if (!cell) return NO;
	size_t cw = CGImageGetWidth(cell);
	size_t ch = CGImageGetHeight(cell);
	if (cw == 0 || ch == 0) return NO;
	CGContextRef tmp = CGBitmapContextCreate(NULL, cw, ch, 8, 0, gColorSpace,
	                                         kCGImageAlphaPremultipliedLast);
	if (!tmp) return YES;
	CGRect rect = CGRectMake(0, 0, (CGFloat)cw, (CGFloat)ch);
	CGContextDrawImage(tmp, rect, cell);
	unsigned char *data = (unsigned char *)CGBitmapContextGetData(tmp);
	size_t bpr = CGBitmapContextGetBytesPerRow(tmp);
	BOOL has = NO;
	for (size_t y = 0; y < ch && !has; y++) {
		unsigned char *row = data + y * bpr;
		for (size_t x = 0; x < cw; x++) {
			if (row[x * 4 + 3] > 8) { has = YES; break; }
		}
	}
	CGContextRelease(tmp);
	return has;
}

static id ProcessedMiniGridImage(id srcObj, NSInteger style, CGFloat alpha) {
	Class gridClass = NSClassFromString(@"SBIconGridImage");
	if (!srcObj || !gridClass || ![srcObj isKindOfClass:gridClass]) return srcObj;
	NSString *key = [NSString stringWithFormat:@"minigrid-%ld-%.3f", (long)style, alpha];
	@synchronized (gCache) {
		NSDictionary *per = [gCache objectForKey:srcObj];
		id cached = per[key];
		if (cached) return cached;
	}
	SEL sCells = sel_registerName("numberOfCells");
	SEL sIconAt = sel_registerName("iconImageAtIndex:");
	SEL sPatch = sel_registerName("gridImageByPatchingCellAtIndex:cellImageProviderBlock:");
	if (![srcObj respondsToSelector:sCells] || ![srcObj respondsToSelector:sIconAt] ||
	    ![srcObj respondsToSelector:sPatch]) return srcObj;
	NSUInteger (*fnCells)(id, SEL) = (NSUInteger (*)(id, SEL))[srcObj methodForSelector:sCells];
	id (*fnIconAt)(id, SEL, NSUInteger) = (id (*)(id, SEL, NSUInteger))[srcObj methodForSelector:sIconAt];
	id (*fnPatch)(id, SEL, NSUInteger, id) = (id (*)(id, SEL, NSUInteger, id))[srcObj methodForSelector:sPatch];
	NSUInteger count = fnCells(srcObj, sCells);
	id cur = srcObj;
	SEL sTreated = sel_registerName("isIconImageTreatedAtIndex:");
	SEL sLoading = sel_registerName("isIconImageLoadingAtIndex:");
	BOOL (*fnTreated)(id, SEL, NSUInteger) = [srcObj respondsToSelector:sTreated]
		? (BOOL (*)(id, SEL, NSUInteger))[srcObj methodForSelector:sTreated] : NULL;
	BOOL (*fnLoading)(id, SEL, NSUInteger) = [srcObj respondsToSelector:sLoading]
		? (BOOL (*)(id, SEL, NSUInteger))[srcObj methodForSelector:sLoading] : NULL;
	for (NSUInteger i = 0; i < count; i++) {
		UIImage *cell = fnIconAt(srcObj, sIconAt, i);
		if (![cell isKindOfClass:[UIImage class]] || !cell.CGImage) continue;
		if (!CellHasVisiblePixels(cell.CGImage)) continue;
		CGImageRef processed = CreateMiniClearCGImage(cell.CGImage, style, alpha);
		if (!processed) continue;
		UIImage *out = [UIImage imageWithCGImage:processed scale:cell.scale
		                             orientation:cell.imageOrientation];
		CGImageRelease(processed);
		NSUInteger origFlags = 0;
		if (fnTreated && fnTreated(srcObj, sTreated, i)) origFlags |= 1;
		if (fnLoading && fnLoading(srcObj, sLoading, i)) origFlags |= 2;
		BOOL (^provider)(NSUInteger, CGRect, CGContextRef, NSUInteger *) =
			^BOOL(NSUInteger idx, CGRect rect, CGContextRef ctx, NSUInteger *flags) {
				(void)idx;
				if (flags) *flags = origFlags;
				if (ctx && out) {
					UIGraphicsPushContext(ctx);
					[out drawInRect:rect];
					UIGraphicsPopContext();
				}
				return YES;
			};
		id next = fnPatch(cur, sPatch, i, (id)provider);
		if (next) cur = next;
	}
	@synchronized (gCache) {
		if ([gCache count] > 400) [gCache removeAllObjects];
		NSMutableDictionary *per = [gCache objectForKey:srcObj];
		if (!per) {
			per = [NSMutableDictionary dictionary];
			[gCache setObject:per forKey:srcObj];
		}
		per[key] = cur;
	}
	return cur;
}

static CGImageRef CreateMiniClearCGImage(CGImageRef cg, NSInteger style, CGFloat alpha) {
	CGImageRef clear = CreateClearCGImage(cg, style, alpha);
	if (!clear) return NULL;
	size_t w = CGImageGetWidth(clear);
	size_t h = CGImageGetHeight(clear);
	if (!gColorSpace) {
		gColorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
		if (!gColorSpace) {
			CGImageRelease(clear);
			return NULL;
		}
	}
	CGContextRef ctx = CGBitmapContextCreate(NULL, w, h, 8, 0, gColorSpace,
	                                         kCGImageAlphaPremultipliedLast);
	if (!ctx) {
		CGImageRelease(clear);
		return NULL;
	}
	CGRect rect = CGRectMake(0, 0, (CGFloat)w, (CGFloat)h);
	CGContextDrawImage(ctx, rect, clear);
	CGImageRelease(clear);

	CGFloat r = (CGFloat)w * 0.2237;
	UIBezierPath *clip = [UIBezierPath bezierPathWithRoundedRect:rect cornerRadius:r];
	CGContextSaveGState(ctx);
	CGContextAddPath(ctx, clip.CGPath);
	CGContextClip(ctx);
	if (style != 1) {
		CGFloat sheen[8] = {1, 1, 1, 0.20, 1, 1, 1, 0.0};
		CGFloat locs[2] = {0.0, 1.0};
		CGGradientRef g = CGGradientCreateWithColorComponents(gColorSpace, sheen, locs, 2);
		if (g) {
			CGContextDrawLinearGradient(ctx, g,
			                            CGPointMake(0, (CGFloat)h),
			                            CGPointMake(0, (CGFloat)h * 0.50),
			                            (CGGradientDrawingOptions)0);
			CGGradientRelease(g);
		}
	}
	CGContextRestoreGState(ctx);

	CGFloat line = MAX(1.0, (CGFloat)w * 0.030);
	CGFloat inset = line * 0.5 + (CGFloat)w * 0.01;
	UIBezierPath *rim = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(rect, inset, inset)
	                                               cornerRadius:MAX(0.0, r - inset)];
	CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:1.0
	                                                         alpha:(style == 1 ? 0.36 : 0.60)].CGColor);
	CGContextSetLineWidth(ctx, line);
	CGContextAddPath(ctx, rim.CGPath);
	CGContextStrokePath(ctx);

	CGFloat iInset = inset + line * 1.1;
	UIBezierPath *inner = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(rect, iInset, iInset)
	                                                  cornerRadius:MAX(0.0, r - iInset)];
	CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:0.0
	                                                         alpha:(style == 1 ? 0.28 : 0.14)].CGColor);
	CGContextSetLineWidth(ctx, MAX(1.0, line * 0.65));
	CGContextAddPath(ctx, inner.CGPath);
	CGContextStrokePath(ctx);

	CGImageRef out = CGBitmapContextCreateImage(ctx);
	CGContextRelease(ctx);
	return out;
}

static NSArray *FolderMiniLayers(id folderView) {
	SEL sel = sel_registerName("currentPageIconLayers");
	if (![folderView respondsToSelector:sel]) return nil;
	IMP imp = [folderView methodForSelector:sel];
	id (*fn)(id, SEL) = (id (*)(id, SEL))imp;
	id result = fn(folderView, sel);
	return [result isKindOfClass:[NSArray class]] ? (NSArray *)result : nil;
}

static void ApplyMiniLayerGlass(CALayer *layer, NSInteger style) {
	if (!layer) return;
	CGImageRef current = (__bridge CGImageRef)layer.contents;
	if (!current || CFGetTypeID(current) != CGImageGetTypeID()) return;

	UIImage *origHolder = objc_getAssociatedObject(layer, kMiniOrigKey);
	UIImage *outHolder = objc_getAssociatedObject(layer, kMiniOutKey);
	if (!origHolder || (outHolder && current != outHolder.CGImage)) {
		origHolder = [UIImage imageWithCGImage:current];
		objc_setAssociatedObject(layer, kMiniOrigKey, origHolder, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
		objc_setAssociatedObject(layer, kMiniOutKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
		objc_setAssociatedObject(layer, kMiniSigKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
		outHolder = nil;
	}

	NSString *sig = [NSString stringWithFormat:@"%ld-%.3f", (long)style, gAlpha];
	NSString *prev = objc_getAssociatedObject(layer, kMiniSigKey);
	if (outHolder && [prev isEqualToString:sig]) {
		if (current != outHolder.CGImage) layer.contents = (__bridge id)outHolder.CGImage;
		return;
	}

	CGImageRef processed = CreateMiniClearCGImage(origHolder.CGImage, style, gAlpha);
	if (!processed) return;
	UIImage *newOut = [UIImage imageWithCGImage:processed];
	CGImageRelease(processed);
	objc_setAssociatedObject(layer, kMiniOutKey, newOut, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	objc_setAssociatedObject(layer, kMiniSigKey, sig, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	layer.contents = (__bridge id)newOut.CGImage;
}

static void RestoreMiniLayerGlass(CALayer *layer) {
	if (!layer) return;
	UIImage *origHolder = objc_getAssociatedObject(layer, kMiniOrigKey);
	if (origHolder && (__bridge CGImageRef)layer.contents != origHolder.CGImage) {
		layer.contents = (__bridge id)origHolder.CGImage;
	}
	objc_setAssociatedObject(layer, kMiniOutKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	objc_setAssociatedObject(layer, kMiniSigKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void ApplyMiniGlassToFolder(id folderView, NSInteger style) {
	NSArray *layers = FolderMiniLayers(folderView);
	for (CALayer *layer in layers) ApplyMiniLayerGlass(layer, style);
}

static void RestoreMiniGlassFromFolder(id folderView) {
	NSArray *layers = FolderMiniLayers(folderView);
	for (CALayer *layer in layers) RestoreMiniLayerGlass(layer);
}

static void ScheduleMiniGlassRefresh(id folderView) {
	if (objc_getAssociatedObject(folderView, kMiniPendingKey)) return;
	objc_setAssociatedObject(folderView, kMiniPendingKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	__weak id weakSelf = folderView;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
	               dispatch_get_main_queue(), ^{
		id strong = weakSelf;
		if (!strong) return;
		objc_setAssociatedObject(strong, kMiniPendingKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
		if (!gEnabled) return;
		ApplyMiniGlassToFolder(strong, ResolveStyle([(UIView *)strong traitCollection]));
	});
}

static void ApplyToView(id view, UIImage *image, void (*orig)(id, SEL, UIImage *), SEL sel) {
	if (!orig) return;
	if (!gEnabled) {
		HideGlass(view);
		orig(view, sel, image);
		return;
	}
	if (!image || image.size.width <= 0.0) {
		HideGlass(view);
		orig(view, sel, image);
		return;
	}

	NSInteger style = ResolveStyle([view traitCollection]);
	UIImage *processed = image;
	if (!objc_getAssociatedObject(image, kProcessedKey)) {
		objc_setAssociatedObject(view, kOrigImageKey, image, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
		UIImage *out = ClearVariantImage(image, style, gAlpha);
		if (out) processed = out;
	}
	EnsureGlass(view, style, YES);
	orig(view, sel, processed);
}

static void hooked_iconSetDisplayedImage(id self, SEL _cmd, UIImage *image) {
	ApplyToView(self, image, orig_setDisplayedImage, _cmd);
}

static void hooked_iconUpdateImageContents(id self, SEL _cmd, UIImage *image,
                                           id appearance, BOOL isReal,
                                           BOOL animated) {
	UIImage *out = image;
	if (gEnabled && image && image.size.width > 0.0 &&
	    !objc_getAssociatedObject(image, kProcessedKey)) {
		objc_setAssociatedObject(self, kOrigImageKey, image, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
		UIImage *processed = ClearVariantImage(image, ResolveStyle([self traitCollection]), gAlpha);
		if (processed) out = processed;
	}
	orig_updateImageContents(self, _cmd, out, appearance, isReal, animated);
	if (gEnabled && objc_getAssociatedObject(self, kOrigImageKey)) {
		EnsureGlass(self, ResolveStyle([self traitCollection]), YES);
	}
}

static void SwizzleInstanceMethod(Class cls, SEL sel, IMP replacement, IMP *original) {
	if (!cls || !replacement) return;
	Method m = class_getInstanceMethod(cls, sel);
	if (!m) return;
	IMP prev = method_setImplementation(m, replacement);
	if (original) *original = prev;
}

static void hooked_traitChange(id self, SEL _cmd, UITraitCollection *previous) {
	orig_traitChange(self, _cmd, previous);
	if (!gEnabled || gStyle != 2) return;
	UIImage *orig = objc_getAssociatedObject(self, kOrigImageKey);
	NSInteger style = ResolveStyle([self traitCollection]);
	EnsureGlass(self, style, orig != nil);
	if (!orig) return;
	UIImage *processed = ClearVariantImage(orig, style, gAlpha);
	if (processed && orig_setDisplayedImage) {
		orig_setDisplayedImage(self, @selector(setDisplayedImage:), processed);
	}
}

static void hooked_layoutSubviews(id self, SEL _cmd) {
	orig_layoutSubviews(self, _cmd);
	if (!gEnabled) return;
	if (objc_getAssociatedObject(self, kOrigImageKey)) {
		EnsureGlass(self, ResolveStyle([self traitCollection]), YES);
	}
}

static void hooked_folderLayoutSubviews(id self, SEL _cmd) {
	orig_folderLayoutSubviews(self, _cmd);
	if (!gEnabled) {
		HideGlass(self);
		RestoreMiniGlassFromFolder(self);
		return;
	}
	NSInteger style = ResolveStyle([(UIView *)self traitCollection]);
	EnsureGlass(self, style, YES);
	ApplyMiniGlassToFolder(self, style);
	ScheduleMiniGlassRefresh(self);
}

static void hooked_configureGridMiniLayer(id self, SEL _cmd, id layer) {
	orig_configureGridMiniLayer(self, _cmd, layer);
	if (!gEnabled) return;
	NSInteger style = ResolveStyle([(UIView *)self traitCollection]);
	if ([layer isKindOfClass:[CALayer class]]) ApplyMiniLayerGlass((CALayer *)layer, style);
	ApplyMiniGlassToFolder(self, style);
}

static void hooked_fulfillGridLayer(id self, SEL _cmd, id element) {
	orig_fulfillGridLayer(self, _cmd, element);
	if (!gEnabled) return;
	NSInteger style = ResolveStyle([(UIView *)self traitCollection]);
	if ([element isKindOfClass:[CALayer class]]) ApplyMiniLayerGlass((CALayer *)element, style);
	ApplyMiniGlassToFolder(self, style);
}

static id hooked_cacheImageForPage(id self, SEL _cmd, NSUInteger index, id folderIcon, id appearance) {
	id r = orig_cacheImageForPage(self, _cmd, index, folderIcon, appearance);
	if (r && gEnabled) {
		NSInteger style = gStyle;
		if (style == 2) {
			style = ([folderIcon isKindOfClass:[UIView class]] &&
			         ((UIView *)folderIcon).traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark) ? 1 : 0;
		}
		r = ProcessedMiniGridImage(r, style, gAlpha);
	}
	return r;
}

static void hooked_folderCacheUpdate(id self, SEL _cmd, id cache, id folderIcon, id appearance) {
	orig_folderCacheUpdate(self, _cmd, cache, folderIcon, appearance);
	if (!gEnabled) return;
	ApplyMiniGlassToFolder(self, ResolveStyle([(UIView *)self traitCollection]));
}


static void hooked_didMoveToSuperview(id self, SEL _cmd) {
	orig_didMoveToSuperview(self, _cmd);
	if (!gEnabled) return;
	if (objc_getAssociatedObject(self, kOrigImageKey)) {
		EnsureGlass(self, ResolveStyle([self traitCollection]), YES);
	}
}

static void ReapplyAllIcons(void) {
	for (UIView *view in gIconViews.allObjects) {
		UIImage *orig = objc_getAssociatedObject(view, kOrigImageKey);
		NSInteger style = ResolveStyle(view.traitCollection);
		BOOL isFolder = IsFolderIconView(view);
		if (gEnabled) {
			EnsureGlass(view, style, YES);
			if (isFolder) {
				ApplyMiniGlassToFolder(view, style);
			} else if (orig) {
				UIImage *processed = ClearVariantImage(orig, style, gAlpha);
				if (processed && orig_setDisplayedImage) {
					orig_setDisplayedImage(view, @selector(setDisplayedImage:), processed);
				}
			}
		} else {
			HideGlass(view);
			if (isFolder) {
				RestoreMiniGlassFromFolder(view);
			} else if (orig && orig_setDisplayedImage) {
				orig_setDisplayedImage(view, @selector(setDisplayedImage:), orig);
			}
		}
	}
}

__attribute__((constructor)) static void ClearIconsInit(void) {
	@autoreleasepool {
		gCache = [NSMapTable weakToStrongObjectsMapTable];
		gIconViews = [NSHashTable weakObjectsHashTable];
		gCIContext = [CIContext contextWithOptions:nil];
		ReloadPrefs();

		Class iconImageView = objc_getClass("SBIconImageView");
		if (iconImageView) {
			SwizzleInstanceMethod(iconImageView, sel_registerName("setDisplayedImage:"),
			                      (IMP)hooked_iconSetDisplayedImage,
			                      (IMP *)&orig_setDisplayedImage);
			SwizzleInstanceMethod(iconImageView,
			                      sel_registerName("updateImageContentsWithImage:imageAppearance:isRealContentsImage:animated:"),
			                      (IMP)hooked_iconUpdateImageContents,
			                      (IMP *)&orig_updateImageContents);
			SwizzleInstanceMethod(iconImageView, @selector(traitCollectionDidChange:),
			                      (IMP)hooked_traitChange, (IMP *)&orig_traitChange);
			SwizzleInstanceMethod(iconImageView, @selector(layoutSubviews),
			                      (IMP)hooked_layoutSubviews, (IMP *)&orig_layoutSubviews);
			SwizzleInstanceMethod(iconImageView, @selector(didMoveToSuperview),
			                      (IMP)hooked_didMoveToSuperview, (IMP *)&orig_didMoveToSuperview);
		}
		Class folderImageView = objc_getClass("SBFolderIconImageView");
		if (folderImageView) {
			SwizzleInstanceMethod(folderImageView, @selector(layoutSubviews),
			                      (IMP)hooked_folderLayoutSubviews,
			                      (IMP *)&orig_folderLayoutSubviews);
			SwizzleInstanceMethod(folderImageView, sel_registerName("configureGridMiniLayer:"),
			                      (IMP)hooked_configureGridMiniLayer,
			                      (IMP *)&orig_configureGridMiniLayer);
			SwizzleInstanceMethod(folderImageView, sel_registerName("fulfillGridLayerForPageElement:"),
			                      (IMP)hooked_fulfillGridLayer,
			                      (IMP *)&orig_fulfillGridLayer);
			SwizzleInstanceMethod(folderImageView,
			                      sel_registerName("folderIconImageCache:didUpdateImagesForFolderIcon:imageAppearance:"),
			                      (IMP)hooked_folderCacheUpdate,
			                      (IMP *)&orig_folderCacheUpdate);
		}

		CILog(@"loaded SBIconImageView=%s setDisplayed=%s update=%s trait=%s layout=%s move=%s folderLayout=%s enabled=%d style=%ld alpha=%.2f",
		      iconImageView ? "yes" : "no",
		      orig_setDisplayedImage ? "yes" : "no",
		      orig_updateImageContents ? "yes" : "no",
		      orig_traitChange ? "yes" : "no",
		      orig_layoutSubviews ? "yes" : "no",
		      orig_didMoveToSuperview ? "yes" : "no",
		      orig_folderLayoutSubviews ? "yes" : "no",
		      (int)gEnabled, (long)gStyle, (double)gAlpha);

		Class folderCache = objc_getClass("SBFolderIconImageCache");
		if (folderCache) {
			SwizzleInstanceMethod(folderCache,
			                      sel_registerName("imageForPageAtIndex:inFolderIcon:imageAppearance:"),
			                      (IMP)hooked_cacheImageForPage,
			                      (IMP *)&orig_cacheImageForPage);
		}

		notify_register_dispatch([kPrefsChangedDarwin UTF8String], &gNotifyToken, dispatch_get_main_queue(),
		                         ^(int token) {
			(void)token;
			ReloadPrefs();
			@synchronized (gCache) {
				[gCache removeAllObjects];
			}
			ReapplyAllIcons();
			CILog(@"prefs reloaded enabled=%d style=%ld alpha=%.2f",
			      (int)gEnabled, (long)gStyle, (double)gAlpha);
		});
	}
}
