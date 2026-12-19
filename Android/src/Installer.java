package com.personal.blurlauncher;
import java.io.*;
import java.net.*;
import java.nio.file.*;
import java.security.*;
import java.util.*;
import java.util.zip.*;
import org.json.*;
import static java.nio.charset.StandardCharsets.UTF_8;

class Installer {
    static final String INDEX="https://raw.githubusercontent.com/kokoshneyne05/blur-game-files/main/catalog.json";
    static final String RELEASE="https://github.com/kokoshneyne05/blur-game-files/releases/download/";
    interface Status { void show(String title,String detail,int progress); }
    final File base,game,stage,receipt,checkpoint;
    final Status status;
    final byte[] buffer=new byte[128*1024];
    volatile boolean cancelled;
    volatile HttpURLConnection current;
    Installer(File base,Status status){
        this.base=base;this.status=status;
        game=new File(base,"BLUR");stage=new File(base,"staging");
        receipt=new File(base,"verified"); checkpoint=new File(base,"progress");
    }
    boolean ready(){return new File(game,"index.html").isFile() && new File(game,"menu.html").isFile() && new File(game,"play.html").isFile();}
    void pause(){cancelled=true;HttpURLConnection c=current;if(c!=null)new Thread(c::disconnect).start();}
    void check() throws IOException{if(cancelled)throw new InterruptedIOException();}
    static void require(boolean valid)throws IOException{if(!valid)throw new IOException("Повреждены данные обновления");}
    static String hex(byte[] data){
        StringBuilder out=new StringBuilder();
        for(byte b:data)out.append(Integer.toHexString((b&255)+256).substring(1));
        return out.toString();
    }
    static MessageDigest sha()throws Exception{return MessageDigest.getInstance("SHA-256");}
    String hash(File f)throws Exception{
        MessageDigest d=sha();
        try(InputStream in=new FileInputStream(f)){
            int n;while((n=in.read(buffer))!=-1){check();d.update(buffer,0,n);}
        }
        return hex(d.digest());
    }
    static String read(File f)throws IOException{return f.exists()?new String(Files.readAllBytes(f.toPath()),UTF_8):"";}
    static void save(File f,String text)throws IOException{
        File tmp=new File(f.getParentFile(),f.getName()+".tmp");
        Files.write(tmp.toPath(),text.getBytes(UTF_8));
        move(tmp,f);
    }
    static void move(File a,File b)throws IOException{
        b.getParentFile().mkdirs();
        Files.move(a.toPath(),b.toPath(),StandardCopyOption.ATOMIC_MOVE,StandardCopyOption.REPLACE_EXISTING);
    }
    static void clear(File f)throws IOException{
        File[] children=f.listFiles();if(children!=null)for(File c:children)clear(c);
        Files.deleteIfExists(f.toPath());
    }
    void fetch(String url,File dest,long limit,String label,int pos,int count)throws Exception{
        for(int attempt=0;;attempt++){
            check();
            HttpURLConnection c=(HttpURLConnection)new URL(url).openConnection();
            current=c;
            try{
                c.setUseCaches(false);c.setConnectTimeout(15000);c.setReadTimeout(30000);
                c.setRequestProperty("Accept-Encoding","identity");
                int code=c.getResponseCode();
                if(code!=200 || !c.getURL().getProtocol().equals("https"))throw new IOException("GitHub · HTTP "+code);
                long total=c.getContentLengthLong(),start=System.nanoTime(),last=0,bytes=0;
                try(InputStream in=c.getInputStream();OutputStream out=new FileOutputStream(dest)){
                    int n;while((n=in.read(buffer))!=-1){
                        check();bytes+=n;require(bytes<=limit);out.write(buffer,0,n);
                        long now=System.nanoTime();
                        if(now-last>250000000L){
                            double fraction=total>0?(double)bytes/total:0;
                            status.show(label,url.substring(url.lastIndexOf('/')+1)+String.format(Locale.US,"  ·  %.1f МБ  ·  %.1f МБ/с",bytes/1048576.,bytes*1e9/Math.max(1,now-start)/1048576.),(int)(1000*(pos+fraction)/count));
                            last=now;
                        }
                    }
                }
                require(total<0||bytes==total);return;
            }catch(IOException e){check();if(attempt>=2)throw e;Thread.sleep(750L*(attempt+1));}
            finally{current=null;c.disconnect();}
        }
    }
    byte[] metadata(String url)throws Exception{
        File f=new File(base,"metadata");fetch(url,f,8<<20,"Проверка обновлений",0,1);
        return Files.readAllBytes(f.toPath());
    }
    int install(boolean quick)throws Exception{
        byte[] raw=metadata(INDEX);
        String id=hex(sha().digest(raw));
        if(quick && ready() && id.equals(read(receipt)))return 0;
        JSONObject catalog=new JSONObject(new String(raw,UTF_8));
        String tag=catalog.getString("tag");require(tag.matches("game-v[0-9]+"));
        String url=RELEASE+tag+"/";
        byte[] manifest=metadata(url+"manifest.json");
        require(hex(sha().digest(manifest)).equals(catalog.getString("manifestHash")));
        JSONObject json=new JSONObject(new String(manifest,UTF_8)),files=catalog.getJSONObject("files");
        JSONArray parts=json.getJSONArray("parts");
        require(json.getInt("version")==1 && parts.length()<=999 && files.has("index.html") && files.has("menu.html") && files.has("play.html"));
        TreeMap<String,Long> sizes=new TreeMap<>();
        for(int i=0;i<parts.length();i++){
            JSONArray records=parts.getJSONObject(i).getJSONArray("records");
            long sum=0;
            for(int j=0;j<records.length();j++){
                JSONObject r=records.getJSONObject(j);String name=r.getString("path");
                for(String s:name.split("/",-1))require(!s.isEmpty()&&!s.startsWith(".")&&!s.contains("\\")&&s.indexOf(0)<0);
                long off=r.getLong("offset");int len=r.getInt("length");
                require(len>=0 && (sum+=len)<=(32L<<20) && files.has(name) && off==sizes.getOrDefault(name,0L));
                sizes.put(name,off+len);
            }
        }
        require(sizes.size()==files.length());
        Files.deleteIfExists(receipt.toPath());
        SortedSet<String> needed=new TreeSet<>();
        int index=0;long last=0;
        for(String name:sizes.keySet()){
            check();File f=new File(game,name);
            if(System.nanoTime()-last>200000000L){
                status.show("Проверка файлов",name,index*1000/sizes.size());last=System.nanoTime();
            }
            if(!f.isFile()||f.length()!=sizes.get(name)||!hash(f).equals(files.getString(name)))needed.add(name);
            index++;
        }
        if(needed.isEmpty()){save(receipt,id);return 0;}
        ArrayList<Integer> selected=new ArrayList<>();
        for(int i=0;i<parts.length();i++){
            JSONArray rs=parts.getJSONObject(i).getJSONArray("records");
            for(int j=0;j<rs.length();j++)if(needed.contains(rs.getJSONObject(j).getString("path"))){selected.add(i);break;}
        }
        String key=id+hex(sha().digest(String.join("\n",needed).getBytes(UTF_8)))+" ";
        String marker=read(checkpoint);int start=0;
        if(stage.isDirectory()&&marker.startsWith(key))start=Integer.parseInt(marker.substring(key.length()));
        if(start==0)clear(stage);
        File tmp=new File(base,"part.z");
        for(int n=start;n<selected.size();n++){
            check();int i=selected.get(n);JSONObject part=parts.getJSONObject(i);
            String filename=String.format(Locale.US,"part-%04d.z",i);
            int size=part.getInt("size");require(size>0&&size<=(33<<20));
            fetch(url+filename,tmp,size,"Загрузка · "+(n+1)+" из "+selected.size(),n,selected.size());
            require(tmp.length()==size&&hash(tmp).equals(part.getString("sha256")));
            JSONArray rs=part.getJSONArray("records");
            try(InputStream in=new InflaterInputStream(new BufferedInputStream(new FileInputStream(tmp)),new Inflater(),65536)){
                for(int j=0;j<rs.length();j++){
                    JSONObject r=rs.getJSONObject(j);String name=r.getString("path");
                    File file=new File(stage,name);
                    boolean keep=needed.contains(name);
                    if(keep)file.getParentFile().mkdirs();
                    if(keep && System.nanoTime()-last>200000000L){status.show("Распаковка",name,(n+1)*1000/selected.size());last=System.nanoTime();}
                    try(RandomAccessFile out=keep?new RandomAccessFile(file,"rw"):null){
                        if(keep){long offset=r.getLong("offset");out.setLength(offset);out.seek(offset);}
                        int remaining=r.getInt("length");
                        while(remaining>0){
                            check();int got=in.read(buffer,0,Math.min(buffer.length,remaining));require(got>0);
                            if(keep)out.write(buffer,0,got);remaining-=got;
                        }
                    }
                }
                require(in.read()==-1);
            }
            save(checkpoint,key+(n+1));
        }
        Files.deleteIfExists(tmp.toPath());
        index=0;
        for(String name:needed){
            check();
            if(System.nanoTime()-last>200000000L){status.show("Проверка загрузки",name,index*1000/needed.size());last=System.nanoTime();}
            File f=new File(stage,name);
            if(!f.isFile()||!hash(f).equals(files.getString(name))){Files.deleteIfExists(checkpoint.toPath());require(false);}
            index++;
        }
        check();
        if(!game.exists())move(stage,game);
        else for(String name:needed)move(new File(stage,name),new File(game,name));
        clear(stage);Files.deleteIfExists(checkpoint.toPath());save(receipt,id);
        return needed.size();
    }
}
