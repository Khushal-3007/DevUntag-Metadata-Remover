#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <zlib.h>

static uint32_t number(const uint8_t *p, BOOL little) {
    if (little) return (uint32_t)p[0] | (uint32_t)p[1]<<8 | (uint32_t)p[2]<<16 | (uint32_t)p[3]<<24;
    return (uint32_t)p[0]<<24 | (uint32_t)p[1]<<16 | (uint32_t)p[2]<<8 | p[3];
}

static void writeNumber(NSMutableData *out, uint32_t value, BOOL little) {
    uint8_t bytes[4];
    for (int i=0; i<4; i++) bytes[little ? i : 3-i] = value >> (8*i);
    [out appendBytes:bytes length:4];
}

static BOOL starts(const uint8_t *p, NSUInteger n, const char *prefix) {
    size_t count = strlen(prefix);
    return count <= n && memcmp(p, prefix, count) == 0;
}

NSString *imageFormat(NSData *data) {
    const uint8_t *p = data.bytes;
    if (data.length >= 2 && p[0] == 255 && p[1] == 216) return @"JPEG";
    if (data.length >= 8 && !memcmp(p, "\211PNG\r\n\032\n", 8)) return @"PNG";
    if (data.length >= 12 && starts(p, 4, "RIFF") && starts(p+8, 4, "WEBP")) return @"WebP";
    return nil;
}

static void rotation(NSMutableData *out, NSString *format, NSUInteger orientation) {
    uint8_t tiff[] = {73,73,42,0,8,0,0,0,1,0,18,1,3,0,1,0,0,0,(uint8_t)orientation,0,0,0,0,0,0,0};
    if ([format isEqual:@"JPEG"]) {
        uint8_t header[] = {255,225,0,34,'E','x','i','f',0,0};
        [out appendBytes:header length:sizeof(header)];
    } else if ([format isEqual:@"PNG"]) {
        writeNumber(out, sizeof(tiff), NO);
        [out appendBytes:"eXIf" length:4];
    } else {
        [out appendBytes:"EXIF" length:4];
        writeNumber(out, sizeof(tiff), YES);
    }
    [out appendBytes:tiff length:sizeof(tiff)];
    if ([format isEqual:@"PNG"]) {
        uLong crc = crc32(0, (const Bytef *)"eXIf", 4);
        writeNumber(out, (uint32_t)crc32(crc, tiff, sizeof(tiff)), NO);
    }
}

static NSData *inflateText(const uint8_t *p, NSUInteger n) {
    z_stream stream = {0};
    if (!n || n > UINT_MAX || inflateInit(&stream) != Z_OK) return nil;
    stream.next_in = (Bytef *)p;
    stream.avail_in = (uInt)n;
    NSMutableData *decoded = [NSMutableData data];
    uint8_t buffer[8192];
    int status;
    do {
        stream.next_out = buffer;
        stream.avail_out = sizeof(buffer);
        status = inflate(&stream, Z_NO_FLUSH);
        [decoded appendBytes:buffer length:sizeof(buffer) - stream.avail_out];
    } while (status == Z_OK && decoded.length <= 8*1024*1024);
    inflateEnd(&stream);
    return status == Z_STREAM_END && decoded.length <= 8*1024*1024 ? decoded : nil;
}

static NSString *lowerText(const uint8_t *p, NSUInteger n) {
    NSString *s = [[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding]
        ?: [[NSString alloc] initWithBytes:p length:n encoding:NSISOLatin1StringEncoding];
    return [s.lowercaseString stringByReplacingOccurrencesOfString:[NSString stringWithFormat:@"%C",(unichar)0] withString:@""];
}

static BOOL sourceTags(const uint8_t *p, NSUInteger n, NSString *type, NSMutableOrderedSet *signals) {
    NSUInteger keyLength = 0;
    while (keyLength < n && p[keyLength]) keyLength++;
    BOOL pngText = [@[@"tEXt", @"iTXt", @"zTXt"] containsObject:type];
    NSString *key = pngText && keyLength < n ? lowerText(p, keyLength) : @"";
    NSString *s;
    BOOL compressed = [type isEqual:@"zTXt"] ||
        ([type isEqual:@"iTXt"] && keyLength+1 < n && p[keyLength+1] == 1);
    if (compressed) {
        NSUInteger offset = keyLength+2;
        if ([type isEqual:@"iTXt"]) {
            offset++;
            for (int i=0; i<2 && offset<n; i++) {
                while (offset<n && p[offset]) offset++;
                offset++;
            }
        }
        NSData *decoded = offset < n ? inflateText(p+offset, n-offset) : nil;
        if (!decoded) {
            [signals addObject:@"unreadable compressed text"];
            return YES;
        }
        s = [key stringByAppendingString:lowerText(decoded.bytes, decoded.length)];
    } else {
        s = lowerText(p, n);
    }
    BOOL found = NO;
    for (NSString *marker in @[@"c2pa", @"digitalsourcetype", @"trainedalgorithmicmedia"]) {
        if ([s containsString:marker]) {
            [signals addObject:@"digital source metadata"];
            found = YES;
            break;
        }
    }
    if ([@[@"parameters", @"prompt", @"negative prompt", @"workflow", @"generation data"] containsObject:key]
        || [s containsString:@"negative prompt:"] || [s containsString:@"cfg scale:"]) {
        [signals addObject:@"generation settings"];
        found = YES;
    }
    for (NSString *marker in @[@"openai", @"gpt-image", @"chatgpt", @"midjourney", @"stable diffusion",
        @"comfyui", @"dall-e", @"dall·e", @"adobe firefly", @"automatic1111", @"ai generated", @"ai-generated"]) {
        if ([s containsString:marker]) {
            [signals addObject:@"AI software markers"];
            found = YES;
            break;
        }
    }
    return found;
}

NSData *stripMetadata(NSData *input, NSString *format, NSUInteger orientation, BOOL privacy,
                      NSMutableArray<NSString *> *removed, NSMutableOrderedSet<NSString *> *signals) {
    const uint8_t *p = input.bytes;
    NSUInteger length = input.length;
    BOOL jpeg = [format isEqual:@"JPEG"], webp = [format isEqual:@"WebP"];
    NSUInteger pos = jpeg ? 2 : webp ? 12 : 8;
    if (length < pos || (webp && (length > UINT32_MAX || number(p+4, YES) != length-8))) return nil;
    NSMutableData *output = [NSMutableData dataWithCapacity:length];
    [output appendBytes:p length:pos];
    BOOL ended = NO, wroteRotation = NO, removedXMP = NO, removedEXIF = NO, keptEXIF = NO, keptXMP = NO;
    NSUInteger flagsOffset = NSNotFound;

    while (pos < length) {
        NSUInteger begin = pos, size, end, payload;
        NSString *label = nil;
        NSString *scanType = nil;
        BOOL exif = NO, credential = NO, xmp = NO;
        unsigned marker = 0;
        if (jpeg) {
            if (p[pos++] != 255) return nil;
            while (pos < length && p[pos] == 255) pos++;
            if (pos == length) return nil;
            marker = p[pos++];
            if (marker == 217) {
                [output appendBytes:p+begin length:pos-begin];
                ended = YES;
                break;
            }
            if (length-pos < 2) return nil;
            NSUInteger span = ((NSUInteger)p[pos]<<8) | p[pos+1];
            if (span < 2 || span > length-pos) return nil;
            end = pos+span;
            size = span-2;
            payload = pos+2;
            if (marker == 254) label = @"Comment";
            if (marker >= 224 && marker <= 239) {
                const uint8_t *bytes = p+payload;
                if (marker == 226 && starts(bytes,size,"MPF")) return nil;
                if (marker == 224 && size >= 14 && starts(bytes,size,"JFIF")) {
                    if (privacy && (size > 14 || bytes[12] || bytes[13])) {
                        uint8_t jfif[18] = {255,224,0,16};
                        memcpy(jfif+4, bytes, 12);
                        [output appendBytes:jfif length:sizeof(jfif)];
                        [removed addObject:@"JFIF thumbnail"];
                        pos = end;
                        continue;
                    }
                } else if (!(marker == 238 && starts(bytes,size,"Adobe")) &&
                           !(marker == 226 && starts(bytes,size,"ICC_PROFILE"))) {
                    exif = marker == 225 && starts(bytes,size,"Exif");
                    xmp = marker == 225 && starts(bytes,size,"http");
                    credential = marker == 235 && starts(bytes,size,"JP");
                    label = exif ? @"EXIF" : xmp ? @"XMP" : credential ? @"JUMBF" :
                        marker == 237 ? @"IPTC" : [NSString stringWithFormat:@"APP%u", marker-224];
                }
            }
        } else {
            if (length-pos < (webp ? 8 : 12)) return nil;
            size = number(p+pos+(webp ? 4 : 0), webp);
            NSUInteger overhead = webp ? 8 + size%2 : 12;
            if (overhead > length-pos || size > length-pos-overhead) return nil;
            end = pos+overhead+size;
            payload = pos+8;
            NSString *type = [[NSString alloc] initWithBytes:p+pos+(webp ? 0 : 4)
                                                       length:4 encoding:NSASCIIStringEncoding];
            if (!type) return nil;
            if (!webp) {
                uLong crc = crc32(0, p+pos+4, 4);
                if (number(p+payload+size, NO) != (uint32_t)crc32(crc, p+payload, (uInt)size)) return nil;
            }
            exif = [type isEqual:webp ? @"EXIF" : @"eXIf"];
            xmp = webp && [type isEqual:@"XMP "];
            credential = [@[@"caBX", @"C2PA", @"JUMB"] containsObject:type];
            if (!webp && [@[@"iTXt", @"tEXt", @"zTXt"] containsObject:type]) scanType = type;
            if (exif || xmp || credential || scanType) label = exif ? @"EXIF" : xmp ? @"XMP" : credential ? @"C2PA" : type;
            if (webp && [type isEqual:@"VP8X"]) {
                if (size != 10 || flagsOffset != NSNotFound) return nil;
                flagsOffset = output.length+8;
            }
            if (!webp && [type isEqual:@"IEND"]) {
                if (size) return nil;
                ended = YES;
            }
            if (!label && !webp && (p[pos+4] & 32) &&
                ![@[@"cHRM", @"gAMA", @"iCCP", @"sBIT", @"sRGB", @"bKGD", @"hIST", @"tRNS",
                    @"pHYs", @"sPLT", @"acTL", @"fcTL", @"fdAT", @"cICP", @"mDCV", @"cLLI"] containsObject:type]) label = type;
            if (!label && webp && ![@[@"VP8X", @"VP8 ", @"VP8L", @"ALPH", @"ANIM", @"ANMF", @"ICCP"] containsObject:type]) label = type;
        }
        if (credential) [signals addObject:@"content credentials"];
        if (label && !credential) credential = sourceTags(p+payload, size, scanType ?: label, signals);
        if (label && (privacy || credential)) {
            [removed addObject:label];
            removedEXIF |= exif;
            removedXMP |= xmp;
            if (exif && orientation > 1 && !wroteRotation) {
                rotation(output, format, orientation);
                wroteRotation = YES;
            }
        } else {
            [output appendBytes:p+begin length:end-begin];
            keptEXIF |= exif;
            keptXMP |= xmp;
        }
        pos = end;
        if (ended) break;
        if (jpeg && marker == 218) {
            NSUInteger scan = pos;
            while (pos+1 < length) {
                if (p[pos] != 255) { pos++; continue; }
                unsigned next = p[pos+1];
                if (next == 0 || (next >= 208 && next <= 215)) pos+=2;
                else break;
            }
            [output appendBytes:p+scan length:pos-scan];
        }
    }

    if (pos != length || (!webp && !ended)) return nil;
    if (webp) {
        uint8_t *bytes = output.mutableBytes;
        uint32_t riffSize = (uint32_t)output.length-8;
        for (int i=0; i<4; i++) bytes[4+i] = riffSize >> (8*i);
        if (flagsOffset != NSNotFound) {
            if (removedXMP && !keptXMP) bytes[flagsOffset] &= ~4;
            if (removedEXIF && !keptEXIF && !wroteRotation) bytes[flagsOffset] &= ~8;
        }
    }
    return output;
}
