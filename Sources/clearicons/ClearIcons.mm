// Clear Icons — iOS 18 SpringBoard tweak.
// Gives every icon an iOS 26-style liquid-glass treatment: a live blurred
// backdrop under the icon tile, graded translucent artwork above it, and a
// specular bloom / glass rim overlay.
//
// Prefs (/var/jb/var/mobile/Library/Preferences/com.notoriousnick04.clearicons.plist):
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

static NSString *const kPrefsDomain = @"com.notoriousnick04.clearicons";
static NSString *const kPrefsChangedDarwin = @"com.notoriousnick04.clearicons.changed";
static NSString *const kLegacyPrefsDomain = @"com.killywilly.clearicons";

static const void *kOrigImageKey = &kOrigImageKey;
static const void *kProcessedKey = &kProcessedKey;
static const void *kGlassLayerKey = &kGlassLayerKey;
static const void *kGlassOverlayKey = &kGlassOverlayKey;
static const void *kGlassStyleKey = &kGlassStyleKey;

static BOOL gEnabled = YES;
static NSInteger gStyle = 0;
static CGFloat gAlpha = 0.62;

static NSMapTable *gCache = nil;
static NSHashTable *gIconViews = nil;
static CIContext *gCIContext = nil;
static CGColorSpaceRef gColorSpace = NULL;
static int gNotifyToken = 0;
static NSMutableDictionary *gOverlayCache = nil;

static void (*orig_setDisplayedImage)(id, SEL, UIImage *);
static void (*orig_updateImageContents)(id, SEL, UIImage *, id, BOOL, BOOL);
static void (*orig_traitChange)(id, SEL, UITraitCollection *);
static void (*orig_layoutSubviews)(id, SEL);
static void (*orig_folderLayoutSubviews)(id, SEL);
static void (*orig_didMoveToSuperview)(id, SEL);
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

static void MigrateLegacyPrefsIfNeeded(void) {
	CFStringRef domain = (__bridge CFStringRef)kPrefsDomain;
	CFStringRef legacy = (__bridge CFStringRef)kLegacyPrefsDomain;
	BOOL migrated = NO;
	for (NSString *key in @[ @"enabled", @"style", @"alpha" ]) {
		CFPropertyListRef existing = CFPreferencesCopyAppValue((__bridge CFStringRef)key, domain);
		if (existing) {
			CFRelease(existing);
			continue;
		}
		CFPropertyListRef v = CFPreferencesCopyAppValue((__bridge CFStringRef)key, legacy);
		if (!v) continue;
		CFPreferencesSetAppValue((__bridge CFStringRef)key, v, domain);
		CFRelease(v);
		migrated = YES;
	}
	if (migrated) {
		CFPreferencesAppSynchronize(domain);
		CILog(@"migrated preferences from %@ to %@", kLegacyPrefsDomain, kPrefsDomain);
	}
}

static void ReloadPrefs(void) {
	CFStringRef domain = (__bridge CFStringRef)kPrefsDomain;
	CFPreferencesAppSynchronize(domain);
	MigrateLegacyPrefsIfNeeded();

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

static void DrawGlassOverlay(CGContextRef ctx, CGRect rect, CGFloat radius,
                             NSInteger style, CGFloat scale) {
	CGFloat w = rect.size.width;
	CGFloat h = rect.size.height;
	CGFloat minSide = MIN(w, h);
	if (minSide <= 0.0 || scale <= 0.0) return;
	CGContextSaveGState(ctx);
	UIBezierPath *clip = [UIBezierPath bezierPathWithRoundedRect:rect cornerRadius:radius];
	CGContextAddPath(ctx, clip.CGPath);
	CGContextClip(ctx);

	CGFloat bloomStartX = w * 0.28;
	CGFloat bloomStartY = h * 0.24;
	CGFloat bloomEndX = w * 0.86;
	CGFloat bloomEndY = h * 0.82;
	CGFloat bx = bloomEndX - bloomStartX;
	CGFloat by = bloomEndY - bloomStartY;
	CGFloat bloomRadius = sqrt(bx * bx + by * by);
	CGFloat bloomA = style == 1 ? 0.16 : 0.30;
	CGFloat bloomColors[8] = {1, 1, 1, bloomA, 1, 1, 1, 0.0};
	CGFloat locs[2] = {0.0, 1.0};
	CGGradientRef bloom = CGGradientCreateWithColorComponents(gColorSpace, bloomColors, locs, 2);
	if (bloom) {
		CGContextDrawRadialGradient(ctx, bloom,
		                            CGPointMake(bloomStartX, bloomStartY), 0.0,
		                            CGPointMake(bloomEndX, bloomEndY), bloomRadius,
		                            (CGGradientDrawingOptions)(kCGGradientDrawsBeforeStartLocation |
		                                                        kCGGradientDrawsAfterEndLocation));
		CGGradientRelease(bloom);
	}

	if (style != 1) {
		CGFloat sheenEnd = h * 0.46;
		CGFloat sheenColors[8] = {1, 1, 1, 0.22, 1, 1, 1, 0.0};
		CGGradientRef sheen = CGGradientCreateWithColorComponents(gColorSpace, sheenColors, locs, 2);
		if (sheen) {
			CGContextDrawLinearGradient(ctx, sheen,
			                            CGPointMake(0.0, 0.0),
			                            CGPointMake(0.0, sheenEnd),
			                            (CGGradientDrawingOptions)(kCGGradientDrawsBeforeStartLocation |
			                                                        kCGGradientDrawsAfterEndLocation));
			CGGradientRelease(sheen);
		}
	}

	CGFloat minSidePt = minSide / scale;
	CGFloat line = MAX(1.0, minSidePt * 0.015) * scale;
	CGFloat inset = line * 0.5 + minSidePt * 0.008 * scale;
	UIBezierPath *rim = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(rect, inset, inset)
	                                              cornerRadius:MAX(0.0, radius - inset)];
	CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:1.0
	                                                         alpha:(style == 1 ? 0.36 : 0.60)].CGColor);
	CGContextSetLineWidth(ctx, line);
	CGContextAddPath(ctx, rim.CGPath);
	CGContextStrokePath(ctx);

	CGFloat iInset = inset + line * 1.25;
	UIBezierPath *inner = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(rect, iInset, iInset)
	                                                  cornerRadius:MAX(0.0, radius - iInset)];
	CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:0.0
	                                                         alpha:(style == 1 ? 0.28 : 0.14)].CGColor);
	CGContextSetLineWidth(ctx, MAX(1.0, line * 0.65));
	CGContextAddPath(ctx, inner.CGPath);
	CGContextStrokePath(ctx);
	CGContextRestoreGState(ctx);
}

static UIImage *GlassOverlayImage(NSUInteger pw, NSUInteger ph, CGFloat radius,
                                  NSInteger style, CGFloat scale) {
	NSString *key = [NSString stringWithFormat:@"ov-%ld-%lux%lu-%.2f-%.2f",
	                 (long)style, (unsigned long)pw, (unsigned long)ph, radius, scale];
	@synchronized (gOverlayCache) {
		UIImage *cached = gOverlayCache[key];
		if (cached) return cached;
	}
	if (!gColorSpace) {
		gColorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
		if (!gColorSpace) return nil;
	}
	CGContextRef ctx = CGBitmapContextCreate(NULL, pw, ph, 8, 0, gColorSpace,
	                                         kCGImageAlphaPremultipliedLast);
	if (!ctx) return nil;
	CGRect rect = CGRectMake(0, 0, (CGFloat)pw, (CGFloat)ph);
	CGContextTranslateCTM(ctx, 0.0, (CGFloat)ph);
	CGContextScaleCTM(ctx, 1.0, -1.0);
	DrawGlassOverlay(ctx, rect, radius, style, scale);
	CGImageRef cg = CGBitmapContextCreateImage(ctx);
	CGContextRelease(ctx);
	if (!cg) return nil;
	UIImage *img = [UIImage imageWithCGImage:cg scale:scale orientation:UIImageOrientationUp];
	CGImageRelease(cg);
	@synchronized (gOverlayCache) {
		if (gOverlayCache.count > 32) [gOverlayCache removeAllObjects];
		gOverlayCache[key] = img;
	}
	return img;
}

static UIImage *RenderClearIcon(UIImage *src, NSInteger style, CGFloat alpha) {
	if (!src) return nil;
	CGImageRef clear = CreateClearCGImage(src.CGImage, style, alpha);
	if (!clear) return nil;
	size_t w = CGImageGetWidth(clear);
	size_t h = CGImageGetHeight(clear);
	if (!gColorSpace) {
		gColorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
		if (!gColorSpace) {
			CGImageRelease(clear);
			return nil;
		}
	}
	CGContextRef ctx = CGBitmapContextCreate(NULL, w, h, 8, 0, gColorSpace,
	                                         kCGImageAlphaPremultipliedLast);
	if (!ctx) {
		CGImageRelease(clear);
		return nil;
	}
	CGRect rect = CGRectMake(0, 0, (CGFloat)w, (CGFloat)h);
	CGContextDrawImage(ctx, rect, clear);
	CGImageRelease(clear);

	CGContextSaveGState(ctx);
	// Match CALayer's top-left coordinate space for the glass bloom, sheen, and rim.
	CGContextTranslateCTM(ctx, 0.0, (CGFloat)h);
	CGContextScaleCTM(ctx, 1.0, -1.0);
	CGFloat minSide = MIN((CGFloat)w, (CGFloat)h);
	CGFloat radius = minSide * 0.2237;
	CGFloat scale = src.scale > 0.0 ? src.scale : 1.0;
	DrawGlassOverlay(ctx, rect, radius, style, scale);
	CGContextRestoreGState(ctx);

	CGImageRef baked = CGBitmapContextCreateImage(ctx);
	CGContextRelease(ctx);
	if (!baked) return nil;
	UIImage *result = [UIImage imageWithCGImage:baked scale:src.scale orientation:UIImageOrientationUp];
	CGImageRelease(baked);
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

static id CACreateFilter(NSString *name) {
	Class cls = NSClassFromString(@"CAFilter");
	if (!cls) return nil;
	SEL sel = sel_registerName("filterWithName:");
	if (![(id)cls respondsToSelector:sel]) return nil;
	IMP imp = [(id)cls methodForSelector:sel];
	id (*fn)(id, SEL, NSString *) = (id (*)(id, SEL, NSString *))imp;
	return fn((id)cls, sel, name);
}

static CALayer *CreateGlassLayer(NSInteger style, CGFloat minSide) {
	Class backdropClass = NSClassFromString(@"CABackdropLayer");
	CALayer *layer = backdropClass ? [(CALayer *)[(id)backdropClass alloc] init] : [CALayer layer];
	layer.name = @"clearicons.backdrop";
	layer.masksToBounds = YES;
	layer.cornerCurve = kCACornerCurveContinuous;
	if (backdropClass) {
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
		if (filters.count > 0) layer.filters = filters;
		layer.backgroundColor = style == 1
			? [UIColor colorWithWhite:0.0 alpha:0.18].CGColor
			: [UIColor colorWithWhite:1.0 alpha:0.10].CGColor;
	} else {
		layer.backgroundColor = style == 1
			? [UIColor colorWithWhite:0.0 alpha:0.42].CGColor
			: [UIColor colorWithWhite:1.0 alpha:0.32].CGColor;
	}
	return layer;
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
	CALayer *glass = objc_getAssociatedObject(view, kGlassLayerKey);
	if ([glass isKindOfClass:[CALayer class]]) glass.hidden = YES;
	CALayer *overlay = objc_getAssociatedObject(view, kGlassOverlayKey);
	if ([overlay isKindOfClass:[CALayer class]]) overlay.hidden = YES;
	SetFolderMaterialHidden(view, NO);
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

static CALayer *BadgeLayerForView(UIView *view) {
	for (UIView *sub in view.subviews) {
		if ([NSStringFromClass([sub class]) containsString:@"Badge"]) return sub.layer;
		CALayer *nested = BadgeLayerForView(sub);
		if (nested) return nested;
	}
	return nil;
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
		CALayer *existing = objc_getAssociatedObject(view, kGlassLayerKey);
		if ([existing isKindOfClass:[CALayer class]]) existing.hidden = YES;
		CALayer *existingOverlay = objc_getAssociatedObject(view, kGlassOverlayKey);
		if ([existingOverlay isKindOfClass:[CALayer class]]) existingOverlay.hidden = YES;
		return;
	}

	CALayer *glass = objc_getAssociatedObject(view, kGlassLayerKey);
	if (!glass) {
		glass = CreateGlassLayer(style, minSide);
		objc_setAssociatedObject(view, kGlassLayerKey, glass, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
		objc_setAssociatedObject(view, kGlassStyleKey, @(style), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
		[gIconViews addObject:view];
	} else {
		NSNumber *prevStyle = objc_getAssociatedObject(view, kGlassStyleKey);
		if (prevStyle.integerValue != style) {
			CALayer *replacement = CreateGlassLayer(style, minSide);
			[glass removeFromSuperlayer];
			glass = replacement;
			objc_setAssociatedObject(view, kGlassLayerKey, glass, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
			objc_setAssociatedObject(view, kGlassStyleKey, @(style), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
		}
	}

	CALayer *hostLayer = host.layer;
	if (glass.superlayer != hostLayer) {
		[glass removeFromSuperlayer];
		[hostLayer insertSublayer:glass below:view.layer];
	} else {
		NSArray *subs = hostLayer.sublayers;
		NSUInteger gi = [subs indexOfObjectIdenticalTo:glass];
		NSUInteger vi = [subs indexOfObjectIdenticalTo:view.layer];
		if (gi != NSNotFound && vi != NSNotFound && gi > vi) {
			[glass removeFromSuperlayer];
			[hostLayer insertSublayer:glass below:view.layer];
		}
	}

	if (!CGRectEqualToRect(glass.frame, view.frame)) {
		glass.frame = view.frame;
	}
	CGFloat radius = CornerRadiusOf(view);
	if (glass.cornerRadius != radius) {
		glass.cornerRadius = radius;
	}
	if (glass.hidden == visible) glass.hidden = !visible;

	if (IsFolderIconView(view)) {
		SetFolderMaterialHidden(view, YES);
		CALayer *overlay = objc_getAssociatedObject(view, kGlassOverlayKey);
		if (!overlay) {
			overlay = [CALayer layer];
			overlay.name = @"clearicons.folderOverlay";
			overlay.masksToBounds = NO;
			objc_setAssociatedObject(view, kGlassOverlayKey, overlay, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
		}
		CGFloat scale = [UIScreen mainScreen].scale;
		if (scale <= 0.0) scale = 2.0;
		NSUInteger pw = (NSUInteger)llround(bounds.size.width * scale);
		NSUInteger ph = (NSUInteger)llround(bounds.size.height * scale);
		UIImage *ovImg = GlassOverlayImage(pw, ph, radius * scale, style, scale);
		if (ovImg) {
			if (overlay.contents != (__bridge id)ovImg.CGImage) {
				overlay.contents = (__bridge id)ovImg.CGImage;
			}
			overlay.contentsScale = scale;
			if (!CGRectEqualToRect(overlay.frame, bounds)) overlay.frame = bounds;
			if (overlay.hidden != !visible) overlay.hidden = !visible;
			CALayer *viewLayer = view.layer;
			CALayer *badge = BadgeLayerForView(view);
			NSArray *subs = viewLayer.sublayers;
			NSUInteger oi = [subs indexOfObjectIdenticalTo:overlay];
			NSUInteger bi = (badge && badge.superlayer == viewLayer)
				? [subs indexOfObjectIdenticalTo:badge] : NSNotFound;
			BOOL ok;
			if (bi != NSNotFound) {
				ok = (oi != NSNotFound && oi == bi - 1);
			} else {
				ok = (oi != NSNotFound && oi == subs.count - 1);
			}
			if (!ok) {
				[overlay removeFromSuperlayer];
				if (bi != NSNotFound) [viewLayer insertSublayer:overlay below:badge];
				else [viewLayer addSublayer:overlay];
			}
		}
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
		return;
	}
	EnsureGlass(self, ResolveStyle([(UIView *)self traitCollection]), YES);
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
		if (gEnabled) {
			EnsureGlass(view, style, YES);
			if (orig && orig_setDisplayedImage) {
				UIImage *processed = ClearVariantImage(orig, style, gAlpha);
				if (processed) orig_setDisplayedImage(view, @selector(setDisplayedImage:), processed);
			}
		} else {
			HideGlass(view);
			if (orig && orig_setDisplayedImage) {
				orig_setDisplayedImage(view, @selector(setDisplayedImage:), orig);
			}
		}
	}
}

__attribute__((constructor)) static void ClearIconsInit(void) {
	@autoreleasepool {
		gCache = [NSMapTable weakToStrongObjectsMapTable];
		gOverlayCache = [NSMutableDictionary dictionary];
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
