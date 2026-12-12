package app.pixelproof;

import android.app.*;
import android.content.*;
import android.database.Cursor;
import android.graphics.*;
import android.net.Uri;
import android.os.Bundle;
import android.provider.*;
import android.util.Base64;
import android.view.*;
import android.webkit.*;
import android.widget.FrameLayout;
import org.json.*;
import java.io.*;
import java.util.*;
import java.util.concurrent.*;

public class Main extends Activity {
    final ExecutorService jobs=Executors.newSingleThreadExecutor();
    final Map<String,Uri> inputs=new ConcurrentHashMap<>();
    final Map<String,Uri> outputs=new ConcurrentHashMap<>();
    volatile Uri folder;
    WebView web;
    int pending;
    byte[] prepared;
    JSONObject report;
    String mime, extension;

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        web=new WebView(this);
        web.setBackgroundColor(Color.rgb(16,18,26));
        FrameLayout root=new FrameLayout(this);
        root.setBackgroundColor(Color.rgb(19,21,30));
        root.addView(web);
        root.setOnApplyWindowInsetsListener((v,insets)->{
            v.setPadding(insets.getSystemWindowInsetLeft(),insets.getSystemWindowInsetTop(),
                insets.getSystemWindowInsetRight(),insets.getSystemWindowInsetBottom());
            return insets.consumeSystemWindowInsets();
        });
        web.getSettings().setJavaScriptEnabled(true);
        web.getSettings().setAllowFileAccess(false);
        web.getSettings().setAllowContentAccess(false);
        web.setWebChromeClient(new WebChromeClient());
        web.setWebViewClient(new WebViewClient(){
            @Override public boolean shouldOverrideUrlLoading(WebView view,WebResourceRequest r){return true;}
        });
        web.addJavascriptInterface(new Bridge(),"AndroidApp");
        web.setOnDragListener((view,event)->{
            if(event.getAction()==DragEvent.ACTION_DRAG_STARTED)
                return event.getClipDescription().hasMimeType("image/*");
            if(event.getAction()==DragEvent.ACTION_DROP) {
                requestDragAndDropPermissions(event);
                Intent dropped=new Intent();
                dropped.setClipData(event.getClipData());
                importImages(-1,dropped);
            }
            return true;
        });
        setContentView(root);
        web.loadUrl("file:///android_asset/index.html");
    }
    @Override protected void onDestroy(){
        jobs.shutdownNow();
        web.destroy();
        super.onDestroy();
    }
    void answer(int id,Object result,String error) {
        if(id==-1) {
            String script=error==null?"add(async()=>"+result+")":"notice("+JSONObject.quote(error)+")";
            runOnUiThread(()->{if(!isDestroyed()) web.evaluateJavascript(script,null);});
            return;
        }
        String js="complete("+id+","+(result==null?"null":result)+","+
            (error==null?"null":JSONObject.quote(error))+")";
        runOnUiThread(()->{if(!isDestroyed()) web.evaluateJavascript(js,null);});
    }
    interface Work {void run() throws Exception;}
    void perform(int id,Work action){
        jobs.execute(()->{
            try { action.run(); }
            catch(Exception | OutOfMemoryError e) {
                prepared=null;
                answer(id,null,e instanceof OutOfMemoryError?"Image exceeds available memory":
                    Objects.toString(e.getMessage(),"Unable to process this image"));
            }
        });
    }
    void picker(int id,int code,Intent intent) {
        runOnUiThread(()->{
            try {
                pending=id;
                startActivityForResult(intent,code);
            } catch(Exception e){answer(id,null,"System file picker unavailable");}
        });
    }
    class Bridge {
        @JavascriptInterface public void call(int id,String method,String args) {
            perform(id,()->{
                JSONArray a=new JSONArray(args);
                switch(method) {
                    case "pick":
                        Intent open=new Intent(Intent.ACTION_OPEN_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE)
                            .setType("image/*").putExtra(Intent.EXTRA_ALLOW_MULTIPLE,true)
                            .putExtra(Intent.EXTRA_MIME_TYPES,new String[]{"image/jpeg","image/png","image/webp"});
                        picker(id,1,open);
                        break;
                    case "destination": picker(id,2,new Intent(Intent.ACTION_OPEN_DOCUMENT_TREE)); break;
                    case "resetDestination": folder=null; answer(id,null,null); break;
                    case "inspect": case "clean":
                        process(id,inputs.get(a.getString(0)),method.equals("inspect"),a);
                        break;
                    case "reveal":
                        Uri uri=outputs.get(a.getString(0));
                        if(uri==null) throw new IOException("Image unavailable");
                        Intent view=new Intent(Intent.ACTION_VIEW).setDataAndType(uri,"image/*")
                            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
                        startActivity(Intent.createChooser(view,"Open or share image"));
                        answer(id,null,null);
                        break;
                    default: throw new IOException("Unsupported request");
                }
            });
        }
    }

    @Override protected void onActivityResult(int code,int result,Intent intent){
        super.onActivityResult(code,result,intent);
        int id=pending;
        if(result!=RESULT_OK || intent==null){
            if(code==3) prepared=null;
            answer(id,code==1?new JSONArray():null,null);
            return;
        }
        if(code==1) { importImages(id,intent); return; }
        perform(id,()->{
            Uri uri=intent.getData();
            if(code==2) {
                folder=uri;
                answer(id,JSONObject.quote(DocumentsContract.getTreeDocumentId(uri)),null);
            } else if(code==3) {
                if(inputs.containsValue(uri) || describe(uri).optLong("size")>0)
                    throw new IOException("Choose a new filename to protect existing files");
                save(id,uri,false);
            }
        });
    }
    void importImages(int id,Intent intent) {
        perform(id,()->{
                Uri uri=intent.getData();
                List<Uri> list=new ArrayList<>();
                ClipData clip=intent.getClipData();
                if(clip!=null) for(int i=0;i<clip.getItemCount();i++) list.add(clip.getItemAt(i).getUri());
                else list.add(uri);
                JSONArray items=new JSONArray();
                for(Uri u:list){
                    if(u==null || !"content".equals(u.getScheme())) continue;
                    String key=UUID.nameUUIDFromBytes(u.toString().getBytes("UTF-8")).toString();
                    inputs.put(key,u);
                    items.put(describe(u).put("id",key));
                }
                answer(id,items,null);
        });
    }
    JSONObject describe(Uri uri) throws Exception {
        JSONObject info=new JSONObject().put("name","Image").put("size",0);
        try(Cursor c=getContentResolver().query(uri,new String[]{OpenableColumns.DISPLAY_NAME,OpenableColumns.SIZE},null,null,null)){
            if(c!=null && c.moveToFirst()) {
                if(!c.isNull(0)) info.put("name",c.getString(0));
                info.put("size",c.getLong(1));
            }
        }
        return info;
    }
    byte[] read(Uri uri) throws IOException {
        try(InputStream in=getContentResolver().openInputStream(uri);
            ByteArrayOutputStream buf=new ByteArrayOutputStream()){
            if(in==null) throw new IOException("Unable to read file");
            byte[] part=new byte[65536];
            int n;
            while((n=in.read(part))!=-1) {
                if(buf.size()+n>Runtime.getRuntime().maxMemory()/8) throw new IOException("Image exceeds this device's memory budget");
                buf.write(part,0,n);
            }
            return buf.toByteArray();
        }
    }
    Bitmap decode(byte[] data,int sample) throws IOException {
        BitmapFactory.Options options=new BitmapFactory.Options();
        options.inSampleSize=sample;
        options.inPreferredConfig=Bitmap.Config.ARGB_8888;
        Bitmap bitmap=BitmapFactory.decodeByteArray(data,0,data.length,options);
        if(bitmap==null) throw new IOException("Cannot decode image");
        return bitmap;
    }
    void process(int id,Uri uri,boolean inspect,JSONArray args) throws Exception {
        byte[] original=read(uri);
        Cleaner cleaner=new Cleaner(original);
        byte[] result=cleaner.process(!inspect && "privacy".equals(args.optString(1)));
        BitmapFactory.Options bounds=new BitmapFactory.Options();
        bounds.inJustDecodeBounds=true;
        BitmapFactory.decodeByteArray(original,0,original.length,bounds);
        int w=bounds.outWidth,h=bounds.outHeight;
        if(w<=0 || h<=0) throw new IOException("Invalid dimensions");
        JSONObject info=describe(uri);
        if(inspect){
            int sample=1;
            while(Math.max(w,h)/sample>720) sample*=2;
            Bitmap bitmap=decode(original,sample);
            ByteArrayOutputStream preview=new ByteArrayOutputStream();
            bitmap.compress(Bitmap.CompressFormat.PNG,100,preview);
            bitmap.recycle();
            info.put("width",w).put("height",h).put("format",cleaner.format)
                .put("provenance",cleaner.credentials).put("tags",new JSONObject(cleaner.tags))
                .put("orientation",cleaner.orientation)
                .put("preview","data:image/png;base64,"+Base64.encodeToString(preview.toByteArray(),Base64.NO_WRAP));
            answer(id,info,null);
            return;
        }
        Cleaner after=new Cleaner(result);
        after.process(false);
        if(after.credentials) throw new IOException("Recognized source metadata remains. Export stopped.");
        if(after.orientation!=cleaner.orientation) throw new IOException("Orientation verification failed");
        Bitmap a=decode(original,1);
        try {
            Bitmap b=decode(result,1);
            try {
                if(!a.sameAs(b) || !Objects.equals(a.getColorSpace(),b.getColorSpace()))
                    throw new IOException("Pixel or color verification failed");
            } finally { b.recycle(); }
        } finally { a.recycle(); }
        prepared=result;
        extension=cleaner.ext;
        mime="image/"+cleaner.format.toLowerCase(Locale.ROOT);
        report=info.put("dimensions",new JSONArray().put(w).put(h))
            .put("inputBytes",original.length).put("outputBytes",result.length)
            .put("signals",new JSONArray(cleaner.signals))
            .put("removed",new JSONArray(cleaner.removed));
        if(args.optBoolean(2)) {
            picker(id,3,new Intent(Intent.ACTION_CREATE_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE)
                .setType(mime).putExtra(Intent.EXTRA_TITLE,"NoMeta."+extension));
        } else {
            Uri dir=folder;
            Uri target;
            if(dir!=null) {
                Uri parent=DocumentsContract.buildDocumentUriUsingTree(dir,DocumentsContract.getTreeDocumentId(dir));
                target=DocumentsContract.createDocument(getContentResolver(),parent,mime,"NoMeta."+extension);
            } else {
                ContentValues values=new ContentValues();
                values.put(MediaStore.Images.Media.DISPLAY_NAME,"NoMeta."+extension);
                values.put(MediaStore.Images.Media.MIME_TYPE,mime);
                values.put(MediaStore.Images.Media.RELATIVE_PATH,"Pictures/Pixelproof");
                values.put(MediaStore.Images.Media.IS_PENDING,1);
                target=getContentResolver().insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI,values);
            }
            if(target==null) throw new IOException("Cannot create image in this folder");
            save(id,target,dir==null);
        }
    }
    void save(int id,Uri uri,boolean media) throws Exception {
        ContentResolver resolver=getContentResolver();
        try {
            try(OutputStream stream=resolver.openOutputStream(uri,"wt")){
                if(stream==null) throw new IOException("Cannot write to this location");
                stream.write(prepared);
            }
            if(!Arrays.equals(read(uri),prepared)) throw new IOException("Saved copy did not match");
            String name=describe(uri).getString("name");
            String label=media?"Pictures/Pixelproof/"+name:
                DocumentsContract.isDocumentUri(this,uri)?DocumentsContract.getDocumentId(uri):name;
            if(!label.contains(name)) label+=" / "+name;
            if(media) {
                ContentValues publish=new ContentValues();
                publish.put(MediaStore.Images.Media.IS_PENDING,0);
                if(resolver.update(uri,publish,null,null)!=1) throw new IOException("Cannot publish image");
            }
            outputs.put(label,uri);
            answer(id,report.put("output",label),null);
        } catch(Exception e) {
            try {resolver.delete(uri,null,null);} catch(Exception ignored){}
            throw e;
        } finally { prepared=null; }
    }
}
