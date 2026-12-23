// The Quick Look extension: reads the file, has Blood render it, and hands Finder one HTML page.
#import <Foundation/Foundation.h>
#import <QuickLookUI/QuickLookUI.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

uint64_t wr_page_make(const uint8_t *src, size_t src_len, const uint8_t *name, size_t name_len, const uint8_t *css, size_t css_len);
uint64_t wr_page_len(uint64_t page);
uint64_t wr_page_take(uint64_t page, uint8_t *out, size_t cap);
bool wr_page_free(uint64_t page);

static NSData *read_text(NSURL *url, NSError **error) {
    NSData *d = [NSData dataWithContentsOfURL:url options:NSDataReadingMappedIfSafe error:error];
    if (d.length < 2) return d;
    const uint8_t *b = d.bytes;
    if ((b[0] == 0xFF && b[1] == 0xFE) || (b[0] == 0xFE && b[1] == 0xFF)) {
        NSString *s = [[NSString alloc] initWithData:d encoding:NSUTF16StringEncoding];
        return [s dataUsingEncoding:NSUTF8StringEncoding] ?: d;
    }
    if (d.length > 2 && b[0] == 0xEF && b[1] == 0xBB && b[2] == 0xBF) return [d subdataWithRange:NSMakeRange(3, d.length - 3)];
    return d;
}

static NSData *render(NSData *src, NSString *name, NSData *css) {
    NSData *n = [name dataUsingEncoding:NSUTF8StringEncoding];
    uint64_t page = wr_page_make(src.bytes, src.length, n.bytes, n.length, css.bytes, css.length);
    NSMutableData *out = [NSMutableData dataWithLength:wr_page_len(page)];
    wr_page_take(page, out.mutableBytes, out.length);
    wr_page_free(page);
    return out;
}

// Pictures beside the note go along as attachments. Pictures on the web are left out: a preview
// should not tell a server that you looked at a file.
static NSData *attach_pictures(NSData *html, NSURL *note, NSMutableDictionary<NSString *, QLPreviewReplyAttachment *> *out) {
    NSString *s = [[NSString alloc] initWithData:html encoding:NSUTF8StringEncoding];
    if (!s || [s rangeOfString:@"<img "].location == NSNotFound) return html;
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"(<img src=\")([^\"]+)\"" options:0 error:nil];
    NSMutableString *t = [NSMutableString new];
    __block NSUInteger from = 0, bytes = 0;
    [re enumerateMatchesInString:s options:0 range:NSMakeRange(0, s.length) usingBlock:^(NSTextCheckingResult *m, NSMatchingFlags flags, BOOL *stop) {
        NSRange r = [m rangeAtIndex:2];
        NSString *src = [[s substringWithRange:r] stringByReplacingOccurrencesOfString:@"&amp;" withString:@"&"];
        if ([src rangeOfString:@"://"].location != NSNotFound || [src hasPrefix:@"data:"]) return;
        NSString *path = src.stringByRemovingPercentEncoding ?: src;
        NSURL *file = [path hasPrefix:@"/"] ? [NSURL fileURLWithPath:path] : [NSURL fileURLWithPath:path relativeToURL:note.URLByDeletingLastPathComponent];
        UTType *type = [UTType typeWithFilenameExtension:file.pathExtension];
        if (![type conformsToType:UTTypeImage]) return;
        NSData *d = [NSData dataWithContentsOfURL:file options:NSDataReadingMappedIfSafe error:nil];
        if (!d || (bytes += d.length) > 40u << 20) return;
        NSString *key = [NSString stringWithFormat:@"p%lu", (unsigned long)out.count];
        out[key] = [[QLPreviewReplyAttachment alloc] initWithData:d contentType:type];
        [t appendString:[s substringWithRange:NSMakeRange(from, r.location - from)]];
        [t appendFormat:@"cid:%@", key];
        from = NSMaxRange(r);
    }];
    [t appendString:[s substringFromIndex:from]];
    return [t dataUsingEncoding:NSUTF8StringEncoding];
}

@interface WriterPreview : QLPreviewProvider <QLPreviewingController>
@end

@implementation WriterPreview
- (void)providePreviewForFileRequest:(QLFilePreviewRequest *)request completionHandler:(void (^)(QLPreviewReply *, NSError *))done {
    NSURL *url = request.fileURL;
    NSError *error = nil;
    NSData *src = read_text(url, &error);
    if (!src) { done(nil, error); return; }
    NSData *css = [NSData dataWithContentsOfURL:[[NSBundle bundleForClass:self.class] URLForResource:@"page" withExtension:@"css"]];
    QLPreviewReply *reply = [[QLPreviewReply alloc] initWithDataOfContentType:UTTypeHTML contentSize:CGSizeMake(820, 960)
                                                           dataCreationBlock:^NSData *(QLPreviewReply *r, NSError **e) {
        NSMutableDictionary *pictures = [NSMutableDictionary new];
        NSData *page = attach_pictures(render(src, url.lastPathComponent.stringByDeletingPathExtension, css), url, pictures);
        r.attachments = pictures;
        return page;
    }];
    reply.stringEncoding = NSUTF8StringEncoding;
    reply.title = url.lastPathComponent;
    done(reply, nil);
}
@end

#ifdef WR_TOOL
// Renders one file to a page on stdout, for tests and pictures: preview FILE CSS
int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 3) return 2;
        NSURL *url = [NSURL fileURLWithPath:@(argv[1])];
        NSData *src = read_text(url, nil);
        if (!src) return 1;
        NSData *page = render(src, url.lastPathComponent.stringByDeletingPathExtension, [NSData dataWithContentsOfFile:@(argv[2])]);
        fwrite(page.bytes, 1, page.length, stdout);
    }
    return 0;
}
#endif
