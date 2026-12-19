package com.personal.blurlauncher;
import android.net.Uri;
import android.webkit.*;
import java.util.*;
import java.io.*;
import java.nio.file.Files;
import java.nio.charset.StandardCharsets;
import org.json.JSONObject;

class GameClient extends WebViewClient {
    static final String ORIGIN="https://appassets.androidplatform.net";
    final File root;
    final String injection,policy;
    GameClient(File root,String endpoint){
        this.root=root;
        String origin=endpoint.substring(0,endpoint.indexOf('/',6));
        policy="default-src 'self' data: blob: 'unsafe-inline' 'unsafe-eval'; connect-src 'self' blob: data: "+origin+"; object-src 'none'; form-action 'none'; frame-ancestors 'self'";
        injection="<script>(()=>{const target="+JSONObject.quote(endpoint)+";"+
           "Object.defineProperty(window,'GC_BLUR_NET',{get:()=>false,set:()=>{}});"+
           "class GameSocket extends window.WebSocket{constructor(u,p){super(target,p)}}"+
           "Object.defineProperty(window,'WebSocket',{value:GameSocket,writable:false,configurable:false});"+
           "const page=new URL(location.href);page.searchParams.set('netsrv',target);history.replaceState(history.state,'',page.href);"+
           "for(const [s,k] of [[sessionStorage,'blur.net'],[localStorage,'blur.net.resume']]){try{const old=JSON.parse(s.getItem(k)||'null');if(old&&old.url!==target)s.removeItem(k)}catch(e){}}"+
           "})();</script>";
    }
    boolean local(Uri u){return ORIGIN.equals(u.getScheme()+"://"+u.getAuthority());}
    @Override public boolean shouldOverrideUrlLoading(WebView w,WebResourceRequest r){return !local(r.getUrl());}
    static WebResourceResponse error(int code){
        return new WebResourceResponse("text/plain","utf-8",code,"Unavailable",Collections.emptyMap(),new ByteArrayInputStream(new byte[0]));
    }
    @Override public WebResourceResponse shouldInterceptRequest(WebView w,WebResourceRequest r){
        try{
            Uri u=r.getUrl();
            if(!local(u))return error(403);
            String path=u.getPath();
            if(path==null||path.equals("/"))path="/index.html";
            File f=new File(root,path.substring(1)).getCanonicalFile();
            if(!f.getPath().startsWith(root.getCanonicalPath()+"/")||!f.isFile()||path.endsWith("/sw.js"))return error(404);
            Map<String,String> headers=new HashMap<>();
            headers.put("Content-Security-Policy",policy);
            headers.put("Cache-Control","no-store");
            headers.put("Cross-Origin-Opener-Policy","same-origin");
            headers.put("Cross-Origin-Embedder-Policy","require-corp");
            headers.put("Cross-Origin-Resource-Policy","same-origin");
            String ext=path.substring(path.lastIndexOf('.')+1).toLowerCase(Locale.ROOT);
            String type=MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext);
            if(type==null)type="application/octet-stream";
            switch(ext){
                case "js":type="application/javascript";break;
                case "json":type="application/json";break;
                case "css":type="text/css";break;
                case "woff2":type="font/woff2";break;
                case "m4a":type="audio/mp4";break;
                case "html":
                    String html=new String(Files.readAllBytes(f.toPath()),StandardCharsets.UTF_8);
                    byte[] data=html.replace("<head>","<head>"+injection).getBytes(StandardCharsets.UTF_8);
                    return new WebResourceResponse("text/html","UTF-8",200,"OK",headers,new ByteArrayInputStream(data));
            }
            long start=0,end=f.length()-1;
            String range=null;
            for(Map.Entry<String,String> h:r.getRequestHeaders().entrySet())if("Range".equalsIgnoreCase(h.getKey()))range=h.getValue();
            boolean partial=range!=null&&range.matches("bytes=[0-9]*-[0-9]*");
            if(partial){
                String[] pair=range.substring(6).split("-",-1);
                if(pair[0].isEmpty())start=Math.max(0,f.length()-Long.parseLong(pair[1]));
                else{
                    start=Long.parseLong(pair[0]);
                    if(!pair[1].isEmpty())end=Math.min(end,Long.parseLong(pair[1]));
                }
                if(start>end)return error(416);
                headers.put("Content-Range","bytes "+start+"-"+end+"/"+f.length());
            }
            headers.put("Content-Length",Long.toString(end-start+1));
            headers.put("Accept-Ranges","bytes");
            FileInputStream stream=new FileInputStream(f);
            stream.getChannel().position(start);
            final long size=end-start+1;
            InputStream body=new FilterInputStream(stream){
                long left=size;
                public int read(byte[] b,int off,int len)throws IOException{
                    if(left==0)return -1;
                    int n=in.read(b,off,(int)Math.min(left,len));if(n>0)left-=n;return n;
                }
                public int read()throws IOException{if(left==0)return -1;int n=in.read();if(n>=0)left--;return n;}
                public long skip(long n)throws IOException{long k=in.skip(Math.min(left,n));left-=k;return k;}
            };
            return new WebResourceResponse(type,null,partial?206:200,partial?"Partial Content":"OK",headers,body);
        }catch(Exception e){return error(404);}
    }
}
