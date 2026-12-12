#import <UIKit/UIKit.h>
#import <WebKit/WKWebView.h>
#import <WebKit/WKWebViewConfiguration.h>
#import <WebKit/WKUserContentController.h>
#import <WebKit/WKScriptMessageHandler.h>
#import <WebKit/WKScriptMessage.h>
#import <WebKit/WKFrameInfo.h>
#import <PhotosUI/PhotosUI.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <ImageIO/ImageIO.h>

NSString *imageFormat(NSData *data);
NSData *stripMetadata(NSData *input, NSString *format, NSUInteger orientation, BOOL privacy,
                      NSMutableArray<NSString *> *removed, NSMutableOrderedSet<NSString *> *signals);

static const NSUInteger maxFileSize = 128*1024*1024;
static NSString *const errorDomain = @"app.pixelproof.devuntag";

static NSError *failure(NSString *description) {
    return [NSError errorWithDomain:errorDomain code:1 userInfo:@{NSLocalizedDescriptionKey:description}];
}

static NSURL *copyURL(NSURL *url, NSError **error) {
    NSFileManager *manager = NSFileManager.defaultManager;
    NSURL *parent = [manager.temporaryDirectory URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
    if (![manager createDirectoryAtURL:parent withIntermediateDirectories:YES attributes:nil error:error]) return nil;
    NSURL *copy = [parent URLByAppendingPathComponent:url.lastPathComponent];
    if (![manager copyItemAtURL:url toURL:copy error:error]) {
        [manager removeItemAtURL:parent error:nil];
        return nil;
    }
    return copy;
}

static void flatten(NSDictionary *values, NSString *prefix, NSMutableDictionary *tags, NSUInteger depth) {
    if (depth >= 8) return;
    for (id key in values) {
        if (tags.count >= 1500) break;
        NSString *name = prefix.length ? [NSString stringWithFormat:@"%@: %@",prefix,key] : [key description];
        id value = values[key];
        if ([value isKindOfClass:NSDictionary.class]) flatten(value,name,tags,depth+1);
        else {
            NSString *description = [value description];
            tags[name] = [description substringToIndex:MIN(description.length,1024)];
        }
    }
}

static NSDictionary *properties(CGImageSourceRef source) {
    if (!source) return nil;
    return CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source,0,NULL));
}

static NSUInteger orientationFor(NSDictionary *props) {
    return [props[(__bridge NSString *)kCGImagePropertyOrientation] unsignedIntegerValue] ?: 1;
}

static NSArray *dimensionsFor(NSDictionary *props) {
    return @[props[(__bridge NSString *)kCGImagePropertyPixelWidth] ?: @0,
             props[(__bridge NSString *)kCGImagePropertyPixelHeight] ?: @0];
}

static CGImageRef thumbnail(CGImageSourceRef source, NSUInteger maxSide) {
    return CGImageSourceCreateThumbnailAtIndex(source,0,(__bridge CFDictionaryRef)@{
        (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways:@YES,
        (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform:@YES,
        (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize:@(maxSide)
    });
}

static NSData *pngFromImage(CGImageRef image) {
    if (!image) return nil;
    NSMutableData *data = [NSMutableData data];
    CGImageDestinationRef destination = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data,
                                      (__bridge CFStringRef)UTTypePNG.identifier,1,NULL);
    if (!destination) return nil;
    CGImageDestinationAddImage(destination,image,NULL);
    BOOL ok = CGImageDestinationFinalize(destination);
    CFRelease(destination);
    return ok ? data : nil;
}

@interface Workspace : UIViewController <WKScriptMessageHandler, UIDocumentPickerDelegate, PHPickerViewControllerDelegate>
@property (strong, nonatomic) WKWebView *web;
@property (strong, nonatomic) NSMutableDictionary<NSString *,NSURL *> *inputs;
@property (strong, nonatomic) NSMutableDictionary<NSString *,NSURL *> *outputs;
@property (strong, nonatomic) NSOperationQueue *jobs;
@property (strong, nonatomic) NSURL *folder;
@property (strong, nonatomic) NSNumber *pickerID;
@property (copy, nonatomic) NSString *pickerMode;
@property (strong, nonatomic) NSURL *pendingOutput;
@property (strong, nonatomic) NSMutableDictionary *pendingReport;
@end

@interface WeakBridge : NSObject <WKScriptMessageHandler>
@property (weak) Workspace *workspace;
@end

@implementation WeakBridge
- (void)userContentController:(WKUserContentController *)controller didReceiveScriptMessage:(WKScriptMessage *)message {
    [self.workspace userContentController:controller didReceiveScriptMessage:message];
}
@end

@implementation Workspace
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:19/255.0 green:21/255.0 blue:30/255.0 alpha:1];
    self.inputs = [NSMutableDictionary dictionary];
    self.outputs = [NSMutableDictionary dictionary];
    self.jobs = [[NSOperationQueue alloc] init];
    self.jobs.maxConcurrentOperationCount = 1;
    self.jobs.qualityOfService = NSQualityOfServiceUserInitiated;
    WKWebViewConfiguration *configuration = [[WKWebViewConfiguration alloc] init];
    WeakBridge *bridge = [[WeakBridge alloc] init];
    bridge.workspace = self;
    [configuration.userContentController addScriptMessageHandler:bridge name:@"devuntag"];
    self.web = [[WKWebView alloc] initWithFrame:CGRectZero configuration:configuration];
    self.web.opaque = NO;
    self.web.backgroundColor = [UIColor colorWithRed:16/255.0 green:18/255.0 blue:26/255.0 alpha:1];
    self.web.scrollView.backgroundColor = self.web.backgroundColor;
    self.web.scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    self.web.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.web];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.web.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [self.web.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [self.web.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [self.web.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor]
    ]];
    NSURL *page = [NSBundle.mainBundle URLForResource:@"index" withExtension:@"html" subdirectory:@"Web"];
    [self.web loadFileURL:page allowingReadAccessToURL:page.URLByDeletingLastPathComponent];
}

- (UIStatusBarStyle)preferredStatusBarStyle { return UIStatusBarStyleLightContent; }

- (void)reply:(NSNumber *)request result:(id)result error:(NSError *)error {
    if (!request) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSArray *arguments = @[request,result ?: NSNull.null,error.localizedDescription ?: NSNull.null];
        NSData *data = [NSJSONSerialization dataWithJSONObject:arguments options:0 error:nil];
        NSString *json = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        [self.web evaluateJavaScript:[NSString stringWithFormat:@"complete.apply(null,%@)",json]
                   completionHandler:nil];
    });
}

- (void)openDocumentPicker:(UIDocumentPickerViewController *)picker request:(NSNumber *)request mode:(NSString *)mode {
    self.pickerID = request;
    self.pickerMode = mode;
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)chooseSource:(NSNumber *)request {
    self.pickerID = request;
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"Add images" message:nil
                                                          preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Photos" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        PHPickerConfiguration *configuration = [[PHPickerConfiguration alloc] init];
        configuration.filter = PHPickerFilter.imagesFilter;
        configuration.selectionLimit = 0;
        configuration.preferredAssetRepresentationMode = PHPickerConfigurationAssetRepresentationModeCurrent;
        PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:configuration];
        picker.delegate = self;
        [self dismissViewControllerAnimated:YES completion:^{
            [self presentViewController:picker animated:YES completion:nil];
        }];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Files" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
                  initForOpeningContentTypes:@[UTTypeImage] asCopy:YES];
        picker.allowsMultipleSelection = YES;
        [self dismissViewControllerAnimated:YES completion:^{
            [self openDocumentPicker:picker request:request mode:@"import"];
        }];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:^(UIAlertAction *action) {
        self.pickerID = nil;
        [self reply:request result:@[] error:nil];
    }]];
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds),60,1,1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)importURLs:(NSArray<NSURL *> *)urls request:(NSNumber *)request error:(NSError *)error {
    NSMutableArray *items = [NSMutableArray array];
    for (NSURL *url in urls) {
        NSNumber *bytes = nil;
        [url getResourceValue:&bytes forKey:NSURLFileSizeKey error:nil];
        NSString *key = NSUUID.UUID.UUIDString;
        self.inputs[key] = url;
        [items addObject:@{@"id":key,@"name":url.lastPathComponent,@"size":bytes ?: @0}];
    }
    [self reply:request result:items error:items.count ? nil : error];
}

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
    NSNumber *request = self.pickerID;
    self.pickerID = nil;
    [picker dismissViewControllerAnimated:YES completion:nil];
    dispatch_group_t group = dispatch_group_create();
    NSMutableDictionary<NSNumber *,NSURL *> *files = [NSMutableDictionary dictionary];
    __block NSError *firstError;
    [results enumerateObjectsUsingBlock:^(PHPickerResult *result, NSUInteger index, BOOL *stop) {
        NSItemProvider *provider = result.itemProvider;
        NSString *identifier = UTTypeImage.identifier;
        for (NSString *candidate in provider.registeredTypeIdentifiers) {
            UTType *type = [UTType typeWithIdentifier:candidate];
            if ([type conformsToType:UTTypeImage] && ![type isEqual:UTTypeImage]) {
                identifier = candidate;
                break;
            }
        }
        dispatch_group_enter(group);
        [provider loadFileRepresentationForTypeIdentifier:identifier completionHandler:^(NSURL *url, NSError *error) {
            NSError *copyError = error;
            NSURL *copy = url ? copyURL(url,&copyError) : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (copy) files[@(index)] = copy;
                else if (!firstError) firstError = copyError ?: failure(@"Unable to import an image from Photos.");
                dispatch_group_leave(group);
            });
        }];
    }];
    dispatch_group_notify(group,dispatch_get_main_queue(), ^{
        NSMutableArray *ordered = [NSMutableArray array];
        for (NSNumber *index in [files.allKeys sortedArrayUsingSelector:@selector(compare:)]) [ordered addObject:files[index]];
        [self importURLs:ordered request:request error:firstError];
    });
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    if ([self.pickerMode isEqual:@"export"] && self.pendingOutput) {
        [NSFileManager.defaultManager removeItemAtURL:self.pendingOutput.URLByDeletingLastPathComponent error:nil];
    }
    [self reply:self.pickerID result:[self.pickerMode isEqual:@"import"] ? @[] : nil error:nil];
    self.pickerID = nil;
    self.pendingOutput = nil;
    self.pendingReport = nil;
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSNumber *request = self.pickerID;
    self.pickerID = nil;
    NSURL *url = urls.firstObject;
    if ([self.pickerMode isEqual:@"import"]) {
        [self importURLs:urls request:request error:nil];
    } else if ([self.pickerMode isEqual:@"folder"]) {
        self.folder = url;
        [self reply:request result:url.lastPathComponent error:nil];
    } else if ([self.pickerMode isEqual:@"export"]) {
        if (url) {
            NSString *label = [NSString stringWithFormat:@"Files / %@",url.lastPathComponent];
            if (self.outputs[label]) label = [label stringByAppendingFormat:@" · %@",self.pendingOutput.URLByDeletingLastPathComponent.lastPathComponent];
            self.pendingReport[@"output"] = label;
            self.outputs[label] = self.pendingOutput;
            [self reply:request result:self.pendingReport error:nil];
        } else {
            [self reply:request result:nil error:nil];
        }
        self.pendingOutput = nil;
        self.pendingReport = nil;
    }
}

- (NSURL *)documentsFolder {
    return [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
}

- (void)save:(NSData *)data report:(NSMutableDictionary *)report extension:(NSString *)extension
        name:(NSString *)name request:(NSNumber *)request folder:(NSURL *)folder saveAs:(BOOL)saveAs {
    NSFileManager *manager = NSFileManager.defaultManager;
    NSString *stem = name.stringByDeletingPathExtension;
    if (stem.length > 60) stem = [stem substringToIndex:[stem rangeOfComposedCharacterSequencesForRange:NSMakeRange(0,60)].length];
    NSString *filename = [NSString stringWithFormat:@"%@-cleaned-%@.%@",stem,
                          [NSUUID.UUID.UUIDString substringToIndex:8].lowercaseString,extension];
    NSError *error = nil;
    NSURL *stage = [manager.temporaryDirectory URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
    if (![manager createDirectoryAtURL:stage withIntermediateDirectories:YES attributes:nil error:&error]) {
        [self reply:request result:nil error:error];
        return;
    }
    NSURL *local = [stage URLByAppendingPathComponent:filename];
    BOOL ok = [data writeToURL:local options:NSDataWritingAtomic error:&error];
    NSData *readback = ok ? [NSData dataWithContentsOfURL:local options:NSDataReadingMappedIfSafe error:&error] : nil;
    if (![readback isEqualToData:data]) {
        [manager removeItemAtURL:stage error:nil];
        [self reply:request result:nil error:error ?: failure(@"The saved file did not match the cleaned image.")];
        return;
    }
    if (saveAs) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self.pendingOutput = local;
            self.pendingReport = report;
            UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
                           initForExportingURLs:@[local] asCopy:YES];
            [self openDocumentPicker:picker request:request mode:@"export"];
        });
        return;
    }

    NSURL *destination = folder ?: self.documentsFolder;
    BOOL access = [folder startAccessingSecurityScopedResource];
    NSURL *target = [destination URLByAppendingPathComponent:filename];
    NSFileCoordinator *coordinator = [[NSFileCoordinator alloc] initWithFilePresenter:nil];
    __block NSError *fileError = nil;
    [coordinator coordinateWritingItemAtURL:target options:0 error:&error byAccessor:^(NSURL *writeURL) {
        if (![manager copyItemAtURL:local toURL:writeURL error:&fileError]) return;
        NSData *saved = [NSData dataWithContentsOfURL:writeURL options:NSDataReadingMappedIfSafe error:&fileError];
        if (![saved isEqualToData:data]) {
            [manager removeItemAtURL:writeURL error:nil];
            if (!fileError) fileError = failure(@"The saved file did not match the cleaned image.");
        }
    }];
    if (access) [folder stopAccessingSecurityScopedResource];
    if (error || fileError) {
        [manager removeItemAtURL:stage error:nil];
        [self reply:request result:nil error:error ?: fileError];
        return;
    }
    NSString *label = [NSString stringWithFormat:@"%@ / %@",folder ? folder.lastPathComponent : @"DevUntag",filename];
    if (!folder) [manager removeItemAtURL:stage error:nil];
    dispatch_async(dispatch_get_main_queue(), ^{
        report[@"output"] = label;
        self.outputs[label] = folder ? local : target;
        [self reply:request result:report error:nil];
    });
}

- (void)process:(NSURL *)url request:(NSNumber *)request inspect:(BOOL)inspect
        privacy:(BOOL)privacy saveAs:(BOOL)saveAs folder:(NSURL *)folder {
    NSError *error = nil;
    NSNumber *bytes;
    if (![url getResourceValue:&bytes forKey:NSURLFileSizeKey error:&error] || !bytes.unsignedLongLongValue ||
        bytes.unsignedLongLongValue > maxFileSize) {
        [self reply:request result:nil error:error ?: failure(@"Choose an image smaller than 128 MB.")];
        return;
    }
    NSData *data = [NSData dataWithContentsOfURL:url options:NSDataReadingMappedIfSafe error:&error];
    CGImageSourceRef source = data ? CGImageSourceCreateWithData((__bridge CFDataRef)data,NULL) : NULL;
    NSDictionary *props = properties(source);
    NSArray *dimensions = dimensionsFor(props);
    NSUInteger width = [dimensions[0] unsignedIntegerValue], height = [dimensions[1] unsignedIntegerValue];
    NSUInteger orientation = orientationFor(props);
    NSString *format = imageFormat(data);
    NSString *sourceType = source ? (__bridge NSString *)CGImageSourceGetType(source) : nil;
    BOOL heic = [@[@"public.heic",@"public.heif"] containsObject:sourceType ?: @""];
    if (!source || !width || !height || orientation > 8 || (!format && !heic)
        || CGImageSourceGetStatus(source) != kCGImageStatusComplete) {
        if (source) CFRelease(source);
        [self reply:request result:nil error:error ?: failure(@"Choose a valid JPEG, PNG, WebP, or HEIC image.")];
        return;
    }
    NSMutableArray *removed = [NSMutableArray array];
    NSMutableOrderedSet *signals = [NSMutableOrderedSet orderedSet];
    NSData *clean = nil;
    if (format) {
        clean = stripMetadata(data,format,orientation,!inspect && privacy,removed,signals);
    } else if (inspect) {
        clean = data;
        format = @"HEIC";
    } else if (!privacy) {
        CFRelease(source);
        [self reply:request result:nil error:failure(@"Choose All removable metadata to export HEIC as PNG.")];
        return;
    } else if (width > 60000000/height || CGImageSourceGetCount(source) != 1) {
        CFRelease(source);
        [self reply:request result:nil error:failure(@"This HEIC image is too large or contains multiple images.")];
        return;
    } else {
        CGImageRef image = thumbnail(source,MAX(width,height));
        NSData *png = pngFromImage(image);
        if (image) CGImageRelease(image);
        format = @"PNG";
        [removed addObject:@"HEIC metadata"];
        clean = png ? stripMetadata(png,format,1,YES,removed,signals) : nil;
    }

    NSString *name = url.lastPathComponent;
    if (clean && inspect) {
        CGImageRef image = thumbnail(source,640);
        NSData *preview = pngFromImage(image);
        if (image) CGImageRelease(image);
        CFRelease(source);
        NSMutableDictionary *tags = [NSMutableDictionary dictionary];
        flatten(props,@"",tags,0);
        for (NSString *signal in signals) tags[[@"Provenance: " stringByAppendingString:signal]] = @"Detected";
        NSString *previewURL = preview ? [@"data:image/png;base64," stringByAppendingString:[preview base64EncodedStringWithOptions:0]] : @"";
        [self reply:request result:@{@"name":name,@"format":format,@"width":@(width),@"height":@(height),
            @"orientation":@(orientation),@"tags":tags,@"preview":previewURL,@"provenance":@(signals.count>0)} error:nil];
        return;
    }
    NSUInteger count = CGImageSourceGetCount(source);
    CFRelease(source);

    CGImageSourceRef output = clean ? CGImageSourceCreateWithData((__bridge CFDataRef)clean,NULL) : NULL;
    NSDictionary *after = properties(output);
    NSString *profileKey = (__bridge NSString *)kCGImagePropertyProfileName;
    NSString *profile = props[profileKey];
    NSArray *expected = heic && orientation >= 5 ? @[dimensions[1],dimensions[0]] : dimensions;
    NSMutableOrderedSet *remaining = [NSMutableOrderedSet orderedSet];
    NSUInteger expectedOrientation = heic ? 1 : orientation;
    BOOL verified = output && CGImageSourceGetStatus(output) == kCGImageStatusComplete &&
        CGImageSourceGetCount(output) == (heic ? 1 : count) &&
        [dimensionsFor(after) isEqual:expected] && orientationFor(after) == expectedOrientation &&
        (heic || !profile || [profile isEqual:after[profileKey]]) &&
        stripMetadata(clean,format,expectedOrientation,NO,[NSMutableArray array],remaining) && !remaining.count;
    if (output) CFRelease(output);
    if (!verified) {
        [self reply:request result:nil error:failure(@"Unable to verify this image. The original was left in place.")];
        return;
    }

    NSMutableDictionary *report = [@{@"name":name,@"dimensions":expected,@"inputBytes":@(data.length),
        @"outputBytes":@(clean.length),@"signals":signals.array,@"removed":removed,@"converted":@(heic)} mutableCopy];
    NSString *extension = [format isEqual:@"JPEG"] ? @"jpg" : format.lowercaseString;
    [self save:clean report:report extension:extension name:name request:request folder:folder saveAs:saveAs];
}

- (void)userContentController:(WKUserContentController *)controller didReceiveScriptMessage:(WKScriptMessage *)message {
    if (!message.frameInfo.mainFrame || ![message.body isKindOfClass:NSDictionary.class]) return;
    NSDictionary *body = message.body;
    NSNumber *request = body[@"id"];
    NSString *method = body[@"name"];
    NSArray *args = body[@"args"];
    if (![request isKindOfClass:NSNumber.class] || ![method isKindOfClass:NSString.class] ||
        ![args isKindOfClass:NSArray.class]) return;
    if ([method isEqual:@"pick"] || [method isEqual:@"destination"] || [method isEqual:@"reveal"]) {
        if (self.presentedViewController || self.pickerID) {
            [self reply:request result:nil error:failure(@"Close the current picker first.")];
            return;
        }
    }
    if ([method isEqual:@"pick"]) {
        [self chooseSource:request];
    } else if ([method isEqual:@"destination"]) {
        UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
                     initForOpeningContentTypes:@[UTTypeFolder] asCopy:NO];
        [self openDocumentPicker:picker request:request mode:@"folder"];
    } else if ([method isEqual:@"resetDestination"]) {
        self.folder = nil;
        [self reply:request result:nil error:nil];
    } else if ([method isEqual:@"inspect"] || [method isEqual:@"clean"]) {
        NSString *key = args.count && [args[0] isKindOfClass:NSString.class] ? args[0] : @"";
        NSURL *url = self.inputs[key];
        if (!url) {
            [self reply:request result:nil error:failure(@"Image unavailable. Add it again.")];
            return;
        }
        BOOL inspect = [method isEqual:@"inspect"];
        BOOL privacy = args.count > 1 && [args[1] isEqual:@"privacy"];
        BOOL saveAs = args.count > 2 && [args[2] isKindOfClass:NSNumber.class] && [args[2] boolValue];
        NSURL *folder = self.folder;
        [self.jobs addOperationWithBlock:^{
            @autoreleasepool { [self process:url request:request inspect:inspect privacy:privacy saveAs:saveAs folder:folder]; }
        }];
    } else if ([method isEqual:@"reveal"]) {
        NSString *key = args.count && [args[0] isKindOfClass:NSString.class] ? args[0] : @"";
        NSURL *url = self.outputs[key];
        if (!url || ![NSFileManager.defaultManager fileExistsAtPath:url.path]) {
            [self reply:request result:nil error:failure(@"The exported image is unavailable.")];
            return;
        }
        UIActivityViewController *sheet = [[UIActivityViewController alloc] initWithActivityItems:@[url] applicationActivities:nil];
        sheet.popoverPresentationController.sourceView = self.view;
        sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds),CGRectGetMidY(self.view.bounds),1,1);
        [self presentViewController:sheet animated:YES completion:nil];
        [self reply:request result:nil error:nil];
    } else {
        [self reply:request result:nil error:failure(@"Unsupported request.")];
    }
}
@end

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property (strong, nonatomic) UIWindow *window;
@end

@implementation AppDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options {
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.window.rootViewController = [[Workspace alloc] init];
    [self.window makeKeyAndVisible];
    return YES;
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool { return UIApplicationMain(argc,argv,nil,NSStringFromClass(AppDelegate.class)); }
}
