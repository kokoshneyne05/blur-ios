package com.personal.blurlauncher;
import android.app.*;
import android.content.*;
import android.graphics.*;
import android.graphics.drawable.*;
import android.net.Uri;
import android.os.*;
import android.view.*;
import android.webkit.*;
import android.widget.*;
import java.io.*;
import java.nio.charset.StandardCharsets;

public class Main extends Activity {
    FrameLayout root;
    Installer task;
    WebView game;
    String endpoint;
    final int mint=0xff5effc7, ink=0xff061118;
    int dp(int n){return Math.round(getResources().getDisplayMetrics().density*n);}
    FrameLayout.LayoutParams frame(int w,int h,int g){return new FrameLayout.LayoutParams(dp(w),dp(h),g);}
    void fullscreen(){
        getWindow().getDecorView().setSystemUiVisibility(5894);
    }
    @Override public void onWindowFocusChanged(boolean focus){super.onWindowFocusChanged(focus);if(focus)fullscreen();}
    @Override protected void onCreate(Bundle b){
        super.onCreate(b);fullscreen();
        root=new FrameLayout(this);setContentView(root);
        try(InputStream in=getAssets().open("online")){
            ByteArrayOutputStream data=new ByteArrayOutputStream();
            int v;while((v=in.read())!=-1)data.write(v);
            endpoint=new String(data.toByteArray(),StandardCharsets.UTF_8);
        }catch(Exception e){finish();return;}
        home();
    }
    GradientDrawable shape(int color,int radius,boolean border){
        GradientDrawable bg=new GradientDrawable();bg.setColor(color);bg.setCornerRadius(dp(radius));
        if(border)bg.setStroke(dp(1),0x51ffffff);return bg;
    }
    TextView label(String name,int size,int color){
        TextView t=new TextView(this);t.setText(name);t.setTextSize(size);t.setTextColor(color);t.setGravity(Gravity.CENTER);
        t.setTypeface(Typeface.create("sans-serif-medium",Typeface.NORMAL));return t;
    }
    Button button(String text,int size,boolean primary,View.OnClickListener action){
        Button b=new Button(this);b.setAllCaps(false);b.setText(text);b.setTextSize(size);
        b.setGravity(Gravity.CENTER);b.setTextColor(primary?ink:Color.WHITE);b.setPadding(dp(6),0,dp(6),0);
        b.setTypeface(Typeface.create("sans-serif-medium",primary?Typeface.BOLD:Typeface.NORMAL));
        b.setBackground(new RippleDrawable(android.content.res.ColorStateList.valueOf(0x44aaaaaa),shape(primary?mint:0xef061118,40,!primary),null));
        b.setElevation(dp(6));b.setOnClickListener(action);return b;
    }
    void background(){
        root.removeAllViews();
        ImageView photo=new ImageView(this);photo.setScaleType(ImageView.ScaleType.CENTER_CROP);
        photo.setImageResource(R.drawable.cover);photo.setColorFilter(0x57030a17);
        root.addView(photo,new FrameLayout.LayoutParams(-1,-1));
    }
    void home(){
        background();getWindow().clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        boolean ready=new Installer(getFilesDir(),null).ready();
        Button tg=button("➤   Telegram  @Blur2027",15,false,v->{
            try{startActivity(new Intent(Intent.ACTION_VIEW,Uri.parse("https://t.me/Blur2027")));}
            catch(ActivityNotFoundException e){Toast.makeText(this,"Откройте @Blur2027 в Telegram",Toast.LENGTH_LONG).show();}
        });
        FrameLayout.LayoutParams top=frame(221,46,Gravity.END|Gravity.TOP);
        top.setMargins(0,dp(12),dp(26),0);root.addView(tg,top);
        LinearLayout actions=new LinearLayout(this);actions.setOrientation(LinearLayout.VERTICAL);
        actions.addView(button(ready?"▶   Открыть BLUR":"↓   Скачать BLUR",20,true,v->transfer(true)),new LinearLayout.LayoutParams(-1,dp(60)));
        if(ready){
            LinearLayout.LayoutParams check=new LinearLayout.LayoutParams(-1,dp(50));check.topMargin=dp(12);
            actions.addView(button("↻   Проверить и обновить",16,false,v->transfer(false)),check);
        }
        root.addView(actions,new FrameLayout.LayoutParams(dp(296),-2,Gravity.CENTER));
    }
    void transfer(boolean launch){
        if(task!=null)return;
        background();getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        LinearLayout panel=new LinearLayout(this);panel.setOrientation(LinearLayout.VERTICAL);panel.setGravity(Gravity.CENTER);
        panel.setBackground(shape(0xf0061118,24,true));panel.setPadding(dp(24),dp(18),dp(24),dp(18));
        TextView title=label("Проверка обновлений",20,Color.WHITE);
        TextView file=label("Подключение к GitHub…",14,0xffd0dedf);
        file.setMaxLines(2);file.setEllipsize(android.text.TextUtils.TruncateAt.MIDDLE);
        ProgressBar bar=new ProgressBar(this,null,android.R.attr.progressBarStyleHorizontal);
        bar.setMax(1000);bar.setProgressTintList(android.content.res.ColorStateList.valueOf(mint));
        panel.addView(title,-1,dp(36));panel.addView(file,-1,dp(50));panel.addView(bar,-1,dp(28));
        Button pause=button("Приостановить",15,false,v->{if(task!=null)task.pause();v.setEnabled(false);});
        panel.addView(pause,dp(210),dp(46));
        root.addView(panel,new FrameLayout.LayoutParams(Math.min(dp(420),getResources().getDisplayMetrics().widthPixels-dp(40)),-2,Gravity.CENTER));
        Installer job=new Installer(getFilesDir(),(a,b,p)->runOnUiThread(()->{
            title.setText(a+"  ·  "+p/10+"%");file.setText(b);bar.setProgress(p);
        }));
        task=job;
        new Thread(()->{
            int count=0;Exception problem=null;
            try{count=job.install(launch);}catch(Exception e){problem=e;}
            final Exception error=problem;final int changed=count;
            runOnUiThread(()->{
                if(isDestroyed()||isFinishing())return;
                task=null;home();
                if(job.cancelled)return;
                if(error!=null){
                    new AlertDialog.Builder(this).setTitle("Не удалось обновить BLUR")
                    .setMessage("Проверьте интернет и свободное место. Для установки нужно около 5 ГБ.\n\n"+error.getMessage())
                    .setPositiveButton("Повторить",(d,i)->transfer(launch)).setNegativeButton("Закрыть",null).show();
                }else if(launch)play(job.game);
                else new AlertDialog.Builder(this).setTitle("Проверка завершена")
                    .setMessage(changed==0?"Все файлы в порядке.":"Обновлено файлов — "+changed)
                    .setPositiveButton("Открыть BLUR",(d,i)->transfer(true)).setNegativeButton("Закрыть",null).show();
            });
        },"BLUR download").start();
    }
    void play(File dir){
        root.removeAllViews();getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        game=new WebView(this);game.setBackgroundColor(Color.BLACK);
        WebSettings settings=game.getSettings();settings.setJavaScriptEnabled(true);settings.setDomStorageEnabled(true);
        settings.setAllowFileAccess(false);settings.setAllowContentAccess(false);settings.setMediaPlaybackRequiresUserGesture(false);
        settings.setCacheMode(WebSettings.LOAD_NO_CACHE);settings.setMixedContentMode(WebSettings.MIXED_CONTENT_NEVER_ALLOW);
        game.setWebChromeClient(new WebChromeClient());
        game.setWebViewClient(new GameClient(dir,endpoint){
            @Override public boolean onRenderProcessGone(WebView view,RenderProcessGoneDetail detail){
                if(game==view){exitGame();Toast.makeText(Main.this,"Игра остановлена. Попробуйте открыть ещё раз.",Toast.LENGTH_LONG).show();}
                return true;
            }
        });
        root.addView(game,new FrameLayout.LayoutParams(-1,-1));
        FrameLayout.LayoutParams corner=frame(48,44,Gravity.TOP|Gravity.END);
        corner.setMargins(0,dp(6),dp(10),0);
        Button back=button("⌂",24,false,v->confirm());back.setContentDescription("В лаунчер");
        root.addView(back,corner);
        game.loadUrl(GameClient.ORIGIN+"/index.html");
    }
    void confirm(){
        new AlertDialog.Builder(this).setTitle("Вернуться в лаунчер?").setMessage("Несохранённый прогресс может потеряться.")
            .setPositiveButton("В лаунчер",(d,i)->exitGame()).setNegativeButton("Продолжить игру",null).show();
    }
    void exitGame(){destroyGame();home();}
    void destroyGame(){if(game!=null){root.removeView(game);game.destroy();game=null;}}
    @Override public void onBackPressed(){if(task!=null)task.pause();else if(game!=null)confirm();else super.onBackPressed();}
    @Override protected void onPause(){if(game!=null)game.onPause();super.onPause();}
    @Override protected void onResume(){super.onResume();if(game!=null)game.onResume();}
    @Override protected void onDestroy(){if(task!=null)task.pause();destroyGame();super.onDestroy();}
}
