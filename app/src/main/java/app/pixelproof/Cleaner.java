package app.pixelproof;

import java.io.*;
import java.util.*;
import java.nio.charset.StandardCharsets;
import java.util.zip.CRC32;
import com.drew.imaging.ImageMetadataReader;
import com.drew.metadata.*;
import com.drew.metadata.exif.ExifIFD0Directory;

final class Cleaner {
    final byte[] data;
    final String format, ext;
    final List<String> removed = new ArrayList<>();
    final Set<String> signals = new LinkedHashSet<>();
    final Map<String,String> tags = new LinkedHashMap<>();
    final ByteArrayOutputStream out = new ByteArrayOutputStream();
    int orientation = 1;
    boolean credentials, wroteRotation;

    Cleaner(byte[] bytes) throws Exception {
        data = bytes;
        if (bytes.length < 12) throw new IOException("Incomplete image");
        if (u(0)==255 && u(1)==216) format = "JPEG";
        else if (text(1,3).equals("PNG")) format = "PNG";
        else if (text(0,4).equals("RIFF") && text(8,4).equals("WEBP")) format = "WebP";
        else throw new IOException("Choose a JPEG, PNG or WebP image");
        ext = format.equals("JPEG") ? "jpg" : format.toLowerCase(Locale.ROOT);
        Metadata meta = ImageMetadataReader.readMetadata(new ByteArrayInputStream(data));
        ExifIFD0Directory dir = meta.getFirstDirectoryOfType(ExifIFD0Directory.class);
        if (dir != null && dir.containsTag(274)) orientation = dir.getInt(274);
        if (orientation < 1 || orientation > 8) throw new IOException("Invalid orientation");
        for (Directory d : meta.getDirectoriesOfType(Directory.class)) {
            for (Tag t : d.getTags()) {
                String value = t.getDescription();
                if (value != null && tags.size()<1500)
                    tags.put(d.getName()+": "+t.getTagName(),value.substring(0,Math.min(value.length(),1024)));
            }
        }
    }
    int u(int i) { return data[i]&255; }
    String text(int start,int length) { return new String(data,start,length,StandardCharsets.ISO_8859_1); }
    int number(int p, boolean little) {
        int value=0;
        for(int i=0;i<4;i++) value=(value<<8)|u(p+(little?3-i:i));
        return value;
    }
    void check(boolean valid) throws IOException {
        if(!valid) throw new IOException("Damaged or unsupported image structure");
    }
    void copy(int start,int end) { out.write(data,start,end-start); }
    void writeInt(int value,boolean little) {
        for(int i=0;i<4;i++) out.write(value >>> (8*(little?i:3-i)));
    }
    void rotation() throws IOException {
        if(orientation==1 || wroteRotation) return;
        wroteRotation=true;
        byte[] tiff={73,73,42,0,8,0,0,0,1,0,18,1,3,0,1,0,0,0,(byte)orientation,0,0,0,0,0,0,0};
        if(format.equals("JPEG")) {
            out.write(new byte[]{-1,-31,0,34,69,120,105,102,0,0});
            out.write(tiff);
        } else if(format.equals("PNG")) {
            writeInt(tiff.length,false);
            byte[] type={101,88,73,102};
            out.write(type);
            out.write(tiff);
            CRC32 crc=new CRC32();
            crc.update(type);
            crc.update(tiff);
            writeInt((int)crc.getValue(),false);
        } else {
            out.write(new byte[]{69,88,73,70});
            writeInt(tiff.length,true);
            out.write(tiff);
        }
    }
    boolean remove(String label, boolean privacy, boolean credential) {
        if(credential) {
            credentials=true;
            tags.put("Provenance: "+label,"Embedded content credentials or digital source information");
        }
        if(!privacy && !credential) return false;
        removed.add(label);
        return true;
    }
    boolean sourceTag(int p,int n,String type) throws IOException {
        String s=text(p,n).toLowerCase(Locale.ROOT);
        int split=s.indexOf(0);
        String key=split<0?"":s.substring(0,split);
        if(split>=0 && (type.equals("zTXt") ||
            (type.equals("iTXt") && split+1<n && u(p+split+1)==1))) {
            int offset=split+2;
            if(type.equals("iTXt")) {
                offset++;
                for(int i=0;i<2;i++) {
                    while(offset<n && u(p+offset)!=0) offset++;
                    offset++;
                }
            }
            check(offset<n);
            try(InputStream input=new java.util.zip.InflaterInputStream(
                    new ByteArrayInputStream(data,p+offset,n-offset));
                ByteArrayOutputStream decoded=new ByteArrayOutputStream()) {
                byte[] buf=new byte[8192];
                int count;
                while((count=input.read(buf))!=-1) {
                    if(decoded.size()+count>8388608) throw new IOException("Compressed metadata too large to verify");
                    decoded.write(buf,0,count);
                }
                s=key+" "+decoded.toString("UTF-8").toLowerCase(Locale.ROOT);
            }
        }
        s=s.replace("\u0000","");
        boolean found=false;
        if(s.contains("c2pa") || s.contains("digitalsourcetype") || s.contains("trainedalgorithmicmedia")) {
            signals.add("digital source metadata");
            found=true;
        }
        if(Arrays.asList("parameters","prompt","negative prompt","workflow","generation data").contains(key)
                || s.contains("negative prompt:") || s.contains("cfg scale:")) {
            signals.add("generation settings");
            found=true;
        }
        for(String marker:new String[]{"openai","gpt-image","chatgpt","midjourney","stable diffusion",
                "comfyui","dall-e","dall·e","adobe firefly","automatic1111","ai generated","ai-generated"}) {
            if(s.contains(marker)) {
                signals.add("AI software markers");
                found=true;
                break;
            }
        }
        return found;
    }
    void jpeg(boolean privacy) throws Exception {
        copy(0,2);
        int p=2;
        while(p<data.length) {
            int start=p;
            check(u(p)==255);
            while(p<data.length && u(p)==255) p++;
            check(p<data.length);
            int marker=u(p++);
            if(marker==217) {
                copy(start,p);
                check(p==data.length);
                return;
            }
            check(p+2<=data.length);
            int len=256*u(p)+u(p+1);
            check(len>=2 && len<=data.length-p);
            int payload=p+2;
            String prefix=text(payload,Math.min(48,len-2));
            if(prefix.startsWith("MPF")) throw new IOException("Multi-picture JPEG is unsupported");
            boolean exif=marker==225 && prefix.startsWith("Exif");
            boolean skip=false;
            if(marker==254) skip=remove("Comment",privacy,sourceTag(payload,len-2,"Comment"));
            if(marker>=224 && marker<=239 && marker!=238 &&
               !(marker==224 && prefix.startsWith("JFIF")) && !prefix.startsWith("ICC_PROFILE")) {
                boolean jumbf=marker==235 && prefix.startsWith("JP");
                boolean xmp=marker==225 && prefix.startsWith("http");
                String label=exif?"EXIF":jumbf?"JUMBF":xmp?"XMP":marker==237?"IPTC":"APP"+(marker-224);
                if(jumbf) signals.add("JUMBF credentials");
                skip=remove(label,privacy,jumbf || sourceTag(payload,len-2,label));
            }
            p+=len;
            if(skip && exif) rotation();
            if(!skip) copy(start,p);
            if(marker==218) {
                int scan=p;
                while(p+1<data.length) {
                    if(u(p)!=255) { p++; continue; }
                    int next=u(p+1);
                    if(next==0 || (next>=208 && next<=215)) p+=2;
                    else break;
                }
                copy(scan,p);
            }
        }
        throw new IOException("Missing JPEG end marker");
    }
    void chunks(boolean privacy) throws Exception {
        boolean web=format.equals("WebP");
        int p=web?12:8;
        copy(0,p);
        boolean ended=false;
        while(p<data.length) {
            check(data.length-p>=(web?8:12));
            int n=number(p+(web?4:0),web);
            String type=text(p+(web?0:4),4);
            check(n>=0 && n<=data.length-p-8);
            int end=p+8+n+(web?n%2:4);
            check(end<=data.length);
            boolean exif=type.equals(web?"EXIF":"eXIf");
            boolean info=web?type.equals("XMP "):Arrays.asList("iTXt","tEXt","zTXt").contains(type);
            boolean jumbf=type.equals("caBX") || type.equals("C2PA") || type.equals("JUMB");
            if(jumbf) signals.add("C2PA credentials");
            boolean extra=!web && Arrays.asList("tIME","dSIG","iDOT").contains(type);
            boolean skip=(exif || info || jumbf || extra) &&
                remove(exif?"EXIF":jumbf?"C2PA":type.trim(),privacy,jumbf || sourceTag(p+8,n,type));
            if(skip && exif) rotation();
            if(!skip && web && type.equals("VP8X") && privacy) {
                check(n==10);
                copy(p,p+8);
                out.write(u(p+8) & (orientation==1 ? ~12 : ~4));
                copy(p+9,end);
            } else if(!skip) copy(p,end);
            p=end;
            if(type.equals("IEND")) { ended=true; break; }
        }
        check(p==data.length && (web || ended));
    }
    byte[] process(boolean privacy) throws Exception {
        if(format.equals("JPEG")) jpeg(privacy);
        else chunks(privacy);
        byte[] result=out.toByteArray();
        if(format.equals("WebP")) {
            for(int i=0;i<4;i++) result[4+i]=(byte)((result.length-8) >>> (8*i));
            if(removed.contains("XMP")) {
                for(int p=12;p+18<=result.length;) {
                    if(text(p,4).equals("VP8X")) {result[p+8]&=~4; break;}
                    int n=number(p+4,true);
                    p+=8+n+n%2;
                }
            }
        }
        return result;
    }
}
