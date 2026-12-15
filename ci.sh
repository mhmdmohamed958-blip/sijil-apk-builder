#!/usr/bin/env bash
# يشتغل جوه GitHub Actions: يسحب طلبات الـAPK المعلّقة، يبني كل محل بـGradle، يرفع الناتج.
set -uo pipefail
URL="https://sijil-pro.yaqeen-studio.workers.dev"
BT="${BUILD_TOKEN:?BUILD_TOKEN missing}"
KSP="${KS_PASS:?KS_PASS missing}"
KS="$RUNNER_TEMP/ks.jks"
W=$(mktemp -d)
VERJSON=$(curl -sS --max-time 10 "$URL/api/app/version")
VC=$(printf '%s' "$VERJSON" | sed -n 's/.*"buildVersionCode":\([0-9]*\).*/\1/p')
[ -z "$VC" ] && VC=$(printf '%s' "$VERJSON" | sed -n 's/.*"versionCode":\([0-9]*\).*/\1/p')
VC=${VC:-2}

if [ -n "${JAVA_HOME:-}" ] && "$JAVA_HOME/bin/java" -version 2>&1 | grep -q '"17'; then
  :
else
  for j in /usr/lib/jvm/*17* /usr/lib/jvm/*-17-*; do
    if [ -x "$j/bin/java" ]; then export JAVA_HOME="$j"; break; fi
  done
fi
[ -n "${JAVA_HOME:-}" ] && export PATH="$JAVA_HOME/bin:$PATH"
echo "versionCode: $VC"
echo "java: $(java -version 2>&1 | head -1)"

# ---------- Android SDK (بنستخدم SDK اللي على الـrunner، ولو مش موجود ننزّله) ----------
SDK="${ANDROID_SDK_ROOT:-${ANDROID_HOME:-}}"
if [ -z "$SDK" ] || [ ! -d "$SDK/platforms/android-34" ]; then
  SDK="$HOME/android/sdk"
fi
if [ ! -d "$SDK/platforms/android-34" ] || [ ! -d "$SDK/build-tools/34.0.0" ]; then
  echo "installing android sdk into $SDK"
  mkdir -p "$SDK/cmdline-tools"
  curl -sSL -o "$W/clt.zip" https://dl.google.com/android/repository/commandlinetools-linux-11076708_latest.zip || { echo "sdk tools download failed"; exit 1; }
  unzip -q -o "$W/clt.zip" -d "$SDK/cmdline-tools"
  [ -d "$SDK/cmdline-tools/cmdline-tools" ] && mv "$SDK/cmdline-tools/cmdline-tools" "$SDK/cmdline-tools/latest"
  export ANDROID_HOME="$SDK"; export ANDROID_SDK_ROOT="$SDK"
  yes | "$SDK/cmdline-tools/latest/bin/sdkmanager" --licenses >/dev/null 2>&1 || true
  "$SDK/cmdline-tools/latest/bin/sdkmanager" "platform-tools" "platforms;android-34" "build-tools;34.0.0" >/dev/null || { echo "sdk install failed"; exit 1; }
fi
export ANDROID_HOME="$SDK"; export ANDROID_SDK_ROOT="$SDK"
echo "android sdk: $SDK"

# ---------- Gradle ----------
GRADLE_DIR="$HOME/.sijil-gradle/gradle-8.7"
if [ ! -x "$GRADLE_DIR/bin/gradle" ]; then
  mkdir -p "$HOME/.sijil-gradle"
  curl -sSL -o "$HOME/.sijil-gradle/gradle.zip" https://services.gradle.org/distributions/gradle-8.7-bin.zip || { echo "gradle download failed"; exit 1; }
  unzip -q -o "$HOME/.sijil-gradle/gradle.zip" -d "$HOME/.sijil-gradle" || { echo "gradle unzip failed"; exit 1; }
fi
GRADLE="$GRADLE_DIR/bin/gradle"
echo "gradle: $("$GRADLE" --version 2>/dev/null | sed -n 's/^Gradle //p' | head -1)"

fail_job() {
  python3 -c "import json,sys; print(json.dumps({'status':'failed','note':sys.argv[1]}))" "$1" > "$W/fail.json"
  curl -sS -X POST -H "x-build-token: $BT" -H 'content-type: application/json' --data-binary @"$W/fail.json" "$URL/api/build/jobs/$2" >/dev/null
}

JOBS=$(curl -sS -H "x-build-token: $BT" "$URL/api/build/jobs")
COUNT=$(printf '%s' "$JOBS" | jq -r '.jobs | length // 0')
echo "pending jobs: $COUNT"
[ "$COUNT" = "0" ] && exit 0

printf '%s' "$JOBS" | jq -c '.jobs[]' > "$W/jobs.jsonl"

while IFS= read -r job; do
  ID=$(printf '%s' "$job" | jq -r '.userId')
  PKG=$(printf '%s' "$job" | jq -r '.package')
  NAME=$(printf '%s' "$job" | jq -r '.shopName')
  echo "== building $NAME ($PKG)"
  P="$W/$ID"
  A="$P/app/src/main"
  mkdir -p "$A/java/pro/sijil/app" "$A/res/values" "$A/res/mipmap-hdpi" "$A/res/mipmap-xxxhdpi"

  cat > "$A/java/pro/sijil/app/MainActivity.java" <<'JAVA'
package PKGNAME;

import android.Manifest;
import android.annotation.SuppressLint;
import android.app.Activity;
import android.content.ContentResolver;
import android.content.ContentValues;
import android.content.Intent;
import android.content.pm.PackageInfo;
import android.content.pm.PackageManager;
import android.graphics.Color;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Environment;
import android.provider.MediaStore;
import android.view.Gravity;
import android.view.KeyEvent;
import android.view.View;
import android.view.Window;
import android.view.WindowManager;
import android.util.Base64;
import android.webkit.CookieManager;
import android.webkit.JavascriptInterface;
import android.webkit.ValueCallback;
import android.webkit.WebChromeClient;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.widget.FrameLayout;
import android.widget.TextView;
import android.widget.Toast;

import java.io.File;
import java.io.FileOutputStream;
import java.io.OutputStream;
import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.URL;

public class MainActivity extends Activity {
    private static final String URL = "APPURL";
    private static final int REQ_FILE = 1001;
    private static final int REQ_PERM = 1002;
    private static final int REQ_NOTIF = 1003;

    private WebView wv;
    private TextView updateBar;
    private ValueCallback<Uri[]> filePathCallback;
    private Uri cameraUri;
    private volatile boolean updateAvailable = false;

    @SuppressLint("SetJavaScriptEnabled")
    @Override
    protected void onCreate(Bundle b) {
        super.onCreate(b);
        requestWindowFeature(Window.FEATURE_NO_TITLE);
        getWindow().setFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON, WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);

        wv = new WebView(this);
        WebSettings s = wv.getSettings();
        s.setJavaScriptEnabled(true);
        s.setDomStorageEnabled(true);
        s.setDatabaseEnabled(true);
        s.setUseWideViewPort(true);
        s.setLoadWithOverviewMode(true);
        s.setSupportZoom(false);
        s.setBuiltInZoomControls(false);
        s.setDisplayZoomControls(false);
        s.setMixedContentMode(WebSettings.MIXED_CONTENT_NEVER_ALLOW);
        s.setUserAgentString(s.getUserAgentString() + " SijilApp/APPVER PKGNAME");
        CookieManager.getInstance().setAcceptCookie(true);
        CookieManager.getInstance().setAcceptThirdPartyCookies(wv, true);

        wv.setWebViewClient(new WebViewClient() {
            @Override
            public boolean shouldOverrideUrlLoading(WebView v, String u) {
                if (u.startsWith("http")) return false;
                try { startActivity(new Intent(Intent.ACTION_VIEW, Uri.parse(u))); } catch (Exception e) {}
                return true;
            }
        });
        wv.setWebChromeClient(new WebChromeClient() {
            @Override
            public boolean onShowFileChooser(WebView view, ValueCallback<Uri[]> callback, FileChooserParams params) {
                if (filePathCallback != null) filePathCallback.onReceiveValue(null);
                filePathCallback = callback;
                if (!hasMediaPermission()) { requestPermissions(neededPermissions(), REQ_PERM); return true; }
                openChooser();
                return true;
            }
        });
        wv.addJavascriptInterface(new Bridge(), "SijilAndroid");

        wv.setDownloadListener(new android.webkit.DownloadListener() {
            @Override
            public void onDownloadStart(String url, String userAgent, String contentDisposition, String mimetype, long contentLength) {
                try {
                    if (url == null || !(url.startsWith("http://") || url.startsWith("https://"))) return;
                    android.app.DownloadManager.Request r = new android.app.DownloadManager.Request(Uri.parse(url));
                    String ck = CookieManager.getInstance().getCookie(url);
                    if (ck != null) r.addRequestHeader("Cookie", ck);
                    r.setNotificationVisibility(android.app.DownloadManager.Request.VISIBILITY_VISIBLE_NOTIFY_COMPLETED);
                    r.setDestinationInExternalPublicDir(Environment.DIRECTORY_DOWNLOADS,
                            android.webkit.URLUtil.guessFileName(url, contentDisposition, mimetype));
                    android.app.DownloadManager dm = (android.app.DownloadManager) getSystemService(DOWNLOAD_SERVICE);
                    if (dm != null) dm.enqueue(r);
                } catch (Exception e) {}
            }
        });

        FrameLayout root = new FrameLayout(this);
        root.addView(wv, new FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT));
        updateBar = new TextView(this);
        updateBar.setText("فيه تحديث جديد للتطبيق — دوس هنا للتحديث");
        updateBar.setTextColor(Color.WHITE);
        updateBar.setTextSize(15);
        updateBar.setGravity(Gravity.CENTER);
        updateBar.setBackgroundColor(0xFF6C63FF);
        updateBar.setPadding(20, 26, 20, 26);
        updateBar.setVisibility(View.GONE);
        FrameLayout.LayoutParams lp = new FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.WRAP_CONTENT);
        lp.gravity = Gravity.TOP;
        root.addView(updateBar, lp);
        updateBar.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) { downloadAndInstallUpdate(); }
        });
        setContentView(root);
        wv.loadUrl(URL);
        CookieManager.getInstance().flush();
        handleDeepLink(getIntent());
        checkForUpdate();
        askNotifPermission();
        initPush();
    }

    @Override
    protected void onPause() {
        super.onPause();
        try { CookieManager.getInstance().flush(); } catch (Exception e) {}
    }

    @Override
    protected void onDestroy() {
        try { CookieManager.getInstance().flush(); } catch (Exception e) {}
        super.onDestroy();
    }

    private void askNotifPermission() {
        try {
            if (Build.VERSION.SDK_INT >= 33 && checkSelfPermission("android.permission.POST_NOTIFICATIONS") != PackageManager.PERMISSION_GRANTED) {
                requestPermissions(new String[]{"android.permission.POST_NOTIFICATIONS"}, REQ_NOTIF);
            }
        } catch (Throwable t) {}
    }

    private void initPush() {
        try {
            com.google.firebase.messaging.FirebaseMessaging.getInstance().getToken()
                .addOnSuccessListener(new com.google.android.gms.tasks.OnSuccessListener<String>() {
                    @Override public void onSuccess(final String t) {
                        try { SijilFcmService.saveToken(MainActivity.this, t); } catch (Throwable e) {}
                        try {
                            wv.post(new Runnable() {
                                @Override public void run() {
                                    try { wv.evaluateJavascript("window.onPushToken&&window.onPushToken('" + t + "')", null); } catch (Throwable e) {}
                                }
                            });
                        } catch (Throwable e) {}
                    }
                });
        } catch (Throwable t) {}
    }

    private String[] neededPermissions() {
        if (Build.VERSION.SDK_INT >= 33) {
            return new String[]{Manifest.permission.CAMERA, "android.permission.READ_MEDIA_IMAGES"};
        }
        return new String[]{Manifest.permission.CAMERA, Manifest.permission.READ_EXTERNAL_STORAGE};
    }

    private boolean hasMediaPermission() {
        if (checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) return false;
        String media = Build.VERSION.SDK_INT >= 33 ? "android.permission.READ_MEDIA_IMAGES" : Manifest.permission.READ_EXTERNAL_STORAGE;
        return checkSelfPermission(media) == PackageManager.PERMISSION_GRANTED;
    }

    @Override
    public void onRequestPermissionsResult(int code, String[] perms, int[] results) {
        if (code == REQ_PERM) {
            if (hasMediaPermission()) openChooser();
            else if (filePathCallback != null) { filePathCallback.onReceiveValue(null); filePathCallback = null; }
        } else {
            super.onRequestPermissionsResult(code, perms, results);
        }
    }

    private void openChooser() {
        try {
            Intent gallery = new Intent(Intent.ACTION_GET_CONTENT);
            gallery.setType("image/*");
            gallery.addCategory(Intent.CATEGORY_OPENABLE);
            Intent camera = new Intent(MediaStore.ACTION_IMAGE_CAPTURE);
            ContentValues cv = new ContentValues();
            cv.put(MediaStore.Images.Media.DISPLAY_NAME, "sijil-" + System.currentTimeMillis() + ".jpg");
            cv.put(MediaStore.Images.Media.MIME_TYPE, "image/jpeg");
            cameraUri = getContentResolver().insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, cv);
            camera.putExtra(MediaStore.EXTRA_OUTPUT, cameraUri);
            camera.addFlags(Intent.FLAG_GRANT_WRITE_URI_PERMISSION | Intent.FLAG_GRANT_READ_URI_PERMISSION);
            Intent chooser = Intent.createChooser(gallery, "اختار صورة");
            chooser.putExtra(Intent.EXTRA_INITIAL_INTENTS, new Intent[]{camera});
            startActivityForResult(chooser, REQ_FILE);
        } catch (Exception e) {
            if (filePathCallback != null) { filePathCallback.onReceiveValue(null); filePathCallback = null; }
        }
    }

    @Override
    protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        if (requestCode == REQ_FILE) {
            Uri[] out = null;
            if (resultCode == RESULT_OK) {
                if (data != null && data.getData() != null) out = new Uri[]{data.getData()};
                else if (cameraUri != null) out = new Uri[]{cameraUri};
            }
            if (filePathCallback != null) { filePathCallback.onReceiveValue(out); filePathCallback = null; }
            cameraUri = null;
            return;
        }
        super.onActivityResult(requestCode, resultCode, data);
    }

    private int installedVersionCode() {
        try {
            PackageInfo pi = getPackageManager().getPackageInfo(getPackageName(), 0);
            return Build.VERSION.SDK_INT >= 28 ? (int) pi.getLongVersionCode() : pi.versionCode;
        } catch (Exception e) {
            return 0;
        }
    }

    private void checkForUpdate() {
        new Thread(new Runnable() {
            @Override
            public void run() {
                try {
                    HttpURLConnection c = (HttpURLConnection) new URL(URL + "/api/app/version?pkg=" + getPackageName()).openConnection();
                    c.setConnectTimeout(8000);
                    c.setReadTimeout(8000);
                    InputStream in = c.getInputStream();
                    StringBuilder sb = new StringBuilder();
                    int ch;
                    while ((ch = in.read()) != -1) sb.append((char) ch);
                    in.close();
                    String body = sb.toString();
                    int pk = body.indexOf("\"package\"");
                    if (pk >= 0) {
                        int ps = body.indexOf('"', body.indexOf(':', pk) + 1);
                        int pe = body.indexOf('"', ps + 1);
                        if (ps > 0 && pe > ps) {
                            String served = body.substring(ps + 1, pe);
                            if (!served.equals(getPackageName())) return;
                        }
                    }
                    int idx = body.indexOf("\"versionCode\"");
                    if (idx < 0) return;
                    int start = body.indexOf(':', idx) + 1;
                    int end = start;
                    while (end < body.length() && (Character.isDigit(body.charAt(end)) || body.charAt(end) == ' ')) end++;
                    final int server = Integer.parseInt(body.substring(start, end).trim());
                    if (server > installedVersionCode()) {
                        runOnUiThread(new Runnable() {
                            @Override
                            public void run() {
                                updateAvailable = true;
                                if (updateBar != null) updateBar.setVisibility(View.VISIBLE);
                            }
                        });
                    }
                } catch (Exception e) {
                }
            }
        }).start();
    }

    private void downloadAndInstallUpdate() {
        if (updateBar != null) updateBar.setText("بنزّل التحديث...");
        new Thread(new Runnable() {
            @Override
            public void run() {
                try {
                    HttpURLConnection c = (HttpURLConnection) new URL(URL + "/api/me/apk?pkg=" + getPackageName()).openConnection();
                    String cookie = CookieManager.getInstance().getCookie(URL);
                    if (cookie != null) c.setRequestProperty("Cookie", cookie);
                    c.setConnectTimeout(15000);
                    c.setReadTimeout(60000);
                    if (c.getResponseCode() != 200) throw new Exception("http");
                    File out = ApkProvider.fileFor(MainActivity.this);
                    FileOutputStream fos = new FileOutputStream(out);
                    InputStream in = c.getInputStream();
                    byte[] buf = new byte[8192];
                    int n;
                    while ((n = in.read(buf)) > 0) fos.write(buf, 0, n);
                    fos.close();
                    in.close();
                    runOnUiThread(new Runnable() {
                        @Override
                        public void run() {
                            if (updateBar != null) updateBar.setText("دوس على المثبّت ووافق");
                            installApk();
                        }
                    });
                } catch (Exception e) {
                    runOnUiThread(new Runnable() {
                        @Override
                        public void run() {
                            if (updateBar != null) updateBar.setText("مقدرناش ننزّل التحديث — جرب تاني");
                        }
                    });
                }
            }
        }).start();
    }

    private void installApk() {
        try {
            Uri apkUri = ApkProvider.uriFor(this);
            Intent i = new Intent(Intent.ACTION_VIEW);
            i.setDataAndType(apkUri, "application/vnd.android.package-archive");
            i.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION | Intent.FLAG_ACTIVITY_NEW_TASK);
            startActivity(i);
        } catch (Exception e) {
        }
    }

    private void handleDeepLink(Intent intent) {
        if (intent == null || intent.getData() == null) return;
        Uri data = intent.getData();
        if (!"sijilpro".equals(data.getScheme())) return;
        final String code = data.getQueryParameter("code");
        if (code == null || code.length() < 4) return;
        final String js = "(function(){var c='" + code.replaceAll("[^0-9]", "") + "';if(window.applyHandoffCode){window.applyHandoffCode(c);}else{var i=document.getElementById('handoffCode');if(i){i.value=c;}}})()";
        wv.postDelayed(new Runnable() {
            @Override
            public void run() {
                try { wv.evaluateJavascript(js, null); } catch (Exception e) {}
            }
        }, 900);
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        handleDeepLink(intent);
    }

    private void toastMsg(final String msg) {
        runOnUiThread(new Runnable() {
            @Override
            public void run() {
                try { Toast.makeText(MainActivity.this, msg, Toast.LENGTH_SHORT).show(); } catch (Exception e) {}
            }
        });
    }

    private boolean writePublicFile(byte[] data, String filename, String mime, boolean toPictures) {
        if (data == null || data.length == 0) return false;
        try {
            if (Build.VERSION.SDK_INT >= 29) {
                ContentValues cv = new ContentValues();
                cv.put(MediaStore.MediaColumns.DISPLAY_NAME, filename);
                cv.put(MediaStore.MediaColumns.MIME_TYPE, mime);
                if (toPictures) {
                    cv.put(MediaStore.MediaColumns.RELATIVE_PATH, Environment.DIRECTORY_PICTURES + "/Sijil");
                } else {
                    cv.put(MediaStore.MediaColumns.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS);
                }
                Uri collection = toPictures ? MediaStore.Images.Media.EXTERNAL_CONTENT_URI : MediaStore.Downloads.EXTERNAL_CONTENT_URI;
                ContentResolver cr = getContentResolver();
                Uri uri = cr.insert(collection, cv);
                if (uri == null) return false;
                OutputStream os = cr.openOutputStream(uri);
                if (os == null) return false;
                os.write(data);
                os.flush();
                os.close();
                return true;
            }
            File dir;
            if (toPictures) {
                dir = new File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_PICTURES), "Sijil");
            } else {
                dir = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS);
            }
            if (!dir.exists()) dir.mkdirs();
            File f = new File(dir, filename);
            FileOutputStream fos = new FileOutputStream(f);
            fos.write(data);
            fos.flush();
            fos.close();
            return true;
        } catch (Exception e) {
            return false;
        }
    }

    private static byte[] decodeB64(String b64) {
        if (b64 == null) return null;
        int i = b64.indexOf(',');
        String clean = i >= 0 ? b64.substring(i + 1) : b64;
        try { return Base64.decode(clean, Base64.DEFAULT); } catch (Exception e) { return null; }
    }

    public class Bridge {
        @JavascriptInterface
        public boolean canSave() { return true; }

        @JavascriptInterface
        public String pushToken() {
            try { return SijilFcmService.getToken(MainActivity.this); } catch (Throwable t) { return ""; }
        }

        @JavascriptInterface
        public boolean pushReady() { return pushToken().length() > 0; }

        @JavascriptInterface
        public boolean saveImage(String base64, String filename) {
            try {
                byte[] data = decodeB64(base64);
                String name = (filename == null || filename.length() == 0) ? ("sijil-" + System.currentTimeMillis() + ".png") : filename;
                boolean ok = writePublicFile(data, name, "image/png", true);
                toastMsg(ok ? "تم حفظ الصورة في استوديو الموبايل" : "مقدرناش نحفظ الصورة، جرب تاني");
                return ok;
            } catch (Exception e) {
                toastMsg("مقدرناش نحفظ الصورة، جرب تاني");
                return false;
            }
        }

        @JavascriptInterface
        public boolean saveFile(String base64, String filename, String mime) {
            try {
                byte[] data = decodeB64(base64);
                String name = (filename == null || filename.length() == 0) ? ("sijil-" + System.currentTimeMillis()) : filename;
                String type = (mime == null || mime.length() == 0) ? "application/octet-stream" : mime;
                boolean ok = writePublicFile(data, name, type, false);
                toastMsg(ok ? "تم حفظ الملف في مجلد التنزيلات" : "مقدرناش نحفظ الملف، جرب تاني");
                return ok;
            } catch (Exception e) {
                toastMsg("مقدرناش نحفظ الملف، جرب تاني");
                return false;
            }
        }

        @JavascriptInterface
        public void openBrowser(final String url) {
            runOnUiThread(new Runnable() {
                @Override
                public void run() {
                    try {
                        Intent i = new Intent(Intent.ACTION_VIEW, Uri.parse(url));
                        i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                        startActivity(i);
                    } catch (Exception e) {}
                }
            });
        }

        @JavascriptInterface
        public boolean hasUpdate() { return updateAvailable; }

        @JavascriptInterface
        public void installUpdate() {
            runOnUiThread(new Runnable() {
                @Override
                public void run() { downloadAndInstallUpdate(); }
            });
        }

        @JavascriptInterface
        public void openUrl(final String url) {
            runOnUiThread(new Runnable() {
                @Override
                public void run() {
                    try {
                        Intent i = new Intent(Intent.ACTION_VIEW, Uri.parse(url));
                        i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                        startActivity(i);
                    } catch (Exception e) {}
                }
            });
        }
    }

    @Override
    public boolean onKeyDown(int k, KeyEvent e) {
        if (k == KeyEvent.KEYCODE_BACK && wv != null && wv.canGoBack()) { wv.goBack(); return true; }
        return super.onKeyDown(k, e);
    }

    @Override
    protected void onResume() {
        super.onResume();
        if (wv != null) wv.onResume();
    }
}
JAVA
  cat > "$A/java/pro/sijil/app/SijilFcmService.java" <<'JAVAF'
package PKGNAME;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.graphics.Color;
import android.os.Build;

import com.google.firebase.messaging.FirebaseMessagingService;
import com.google.firebase.messaging.RemoteMessage;

public class SijilFcmService extends FirebaseMessagingService {
    static final String CHANNEL_ID = "sijil_alerts";
    static final String PREFS = "sijil_push";

    static void saveToken(Context c, String t) {
        try { c.getSharedPreferences(PREFS, 0).edit().putString("token", t == null ? "" : t).apply(); } catch (Throwable e) {}
    }

    static String getToken(Context c) {
        try { SharedPreferences p = c.getSharedPreferences(PREFS, 0); return p.getString("token", ""); } catch (Throwable e) { return ""; }
    }

    @Override
    public void onNewToken(String token) {
        saveToken(this, token);
    }

    @Override
    public void onMessageReceived(RemoteMessage msg) {
        String title = "سجل الصيانة";
        String body = "";
        try {
            if (msg.getData() != null) {
                if (msg.getData().get("title") != null) title = msg.getData().get("title");
                if (msg.getData().get("body") != null) body = msg.getData().get("body");
            }
            if (msg.getNotification() != null) {
                if (msg.getNotification().getTitle() != null) title = msg.getNotification().getTitle();
                if (msg.getNotification().getBody() != null) body = msg.getNotification().getBody();
            }
        } catch (Throwable e) {}
        show(title, body);
    }

    private void show(String title, String body) {
        try {
            NotificationManager nm = (NotificationManager) getSystemService(NOTIFICATION_SERVICE);
            if (nm == null) return;
            if (Build.VERSION.SDK_INT >= 26) {
                NotificationChannel ch = new NotificationChannel(CHANNEL_ID, "إشعارات المحل", NotificationManager.IMPORTANCE_HIGH);
                ch.enableVibration(true);
                nm.createNotificationChannel(ch);
            }
            Intent i = new Intent(this, MainActivity.class);
            i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_CLEAR_TOP);
            int flags = PendingIntent.FLAG_UPDATE_CURRENT;
            if (Build.VERSION.SDK_INT >= 23) flags |= PendingIntent.FLAG_IMMUTABLE;
            PendingIntent pi = PendingIntent.getActivity(this, 0, i, flags);
            Notification.Builder b = Build.VERSION.SDK_INT >= 26 ? new Notification.Builder(this, CHANNEL_ID) : new Notification.Builder(this);
            b.setContentTitle(title).setContentText(body).setSmallIcon(getApplicationInfo().icon)
             .setAutoCancel(true).setContentIntent(pi).setColor(Color.parseColor("#6C63FF"));
            if (Build.VERSION.SDK_INT >= 21) b.setStyle(new Notification.BigTextStyle().bigText(body));
            nm.notify((int) (System.currentTimeMillis() % 100000), b.build());
        } catch (Throwable t) {}
    }
}
JAVAF



  cat > "$A/java/pro/sijil/app/ApkProvider.java" <<'JAVAP'
package PKGNAME;

import android.content.ContentProvider;
import android.content.ContentValues;
import android.content.Context;
import android.database.Cursor;
import android.database.MatrixCursor;
import android.net.Uri;
import android.os.ParcelFileDescriptor;
import android.provider.OpenableColumns;

import java.io.File;
import java.io.FileNotFoundException;

public class ApkProvider extends ContentProvider {
    public static final String AUTHORITY_SUFFIX = ".apk";
    private static final String FILE_NAME = "update.apk";

    public static Uri uriFor(Context ctx) {
        return Uri.parse("content://" + ctx.getPackageName() + AUTHORITY_SUFFIX + "/" + FILE_NAME);
    }

    public static File fileFor(Context ctx) {
        return new File(ctx.getCacheDir(), FILE_NAME);
    }

    @Override
    public boolean onCreate() {
        return true;
    }

    @Override
    public Cursor query(Uri uri, String[] projection, String selection, String[] selectionArgs, String sortOrder) {
        String[] cols = projection != null ? projection : new String[]{OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE};
        MatrixCursor c = new MatrixCursor(cols, 1);
        Object[] row = new Object[cols.length];
        for (int i = 0; i < cols.length; i++) {
            if (OpenableColumns.DISPLAY_NAME.equals(cols[i])) row[i] = FILE_NAME;
            else if (OpenableColumns.SIZE.equals(cols[i])) row[i] = fileFor(getContext()).length();
            else row[i] = null;
        }
        c.addRow(row);
        return c;
    }

    @Override
    public String getType(Uri uri) {
        return "application/vnd.android.package-archive";
    }

    @Override
    public Uri insert(Uri uri, ContentValues values) { return null; }

    @Override
    public int delete(Uri uri, String selection, String[] selectionArgs) { return 0; }

    @Override
    public int update(Uri uri, ContentValues values, String selection, String[] selectionArgs) { return 0; }

    @Override
    public ParcelFileDescriptor openFile(Uri uri, String mode) throws FileNotFoundException {
        return ParcelFileDescriptor.open(fileFor(getContext()), ParcelFileDescriptor.MODE_READ_ONLY);
    }
}
JAVAP

  if ! VC="$VC" python3 - "$A/java/pro/sijil/app/MainActivity.java" "$A/java/pro/sijil/app/ApkProvider.java" "$A/java/pro/sijil/app/SijilFcmService.java" "$PKG" "$URL" <<'PYPATCH'
import sys, os
for f in sys.argv[1:4]:
    s = open(f).read().replace('PKGNAME', sys.argv[4]).replace('APPURL', sys.argv[5]).replace('APPVER', os.environ.get('VC', '0'))
    open(f, 'w').write(s)
PYPATCH
  then
    fail_job "فشل تجهيز ملفات الكود" "$ID"
    continue
  fi
  cat > "$P/settings.gradle" <<'GRL'
dependencyResolutionManagement {
    repositories { google(); mavenCentral() }
}
rootProject.name = 'sijil'
include ':app'
GRL

  cat > "$P/build.gradle" <<'GRL'
buildscript {
    repositories { google(); mavenCentral() }
    dependencies {
        classpath 'com.android.tools.build:gradle:8.5.2'
        classpath 'com.google.gms:google-services:4.4.2'
    }
}
GRL

  cat > "$P/gradle.properties" <<'GRL'
android.useAndroidX=true
android.enableJetifier=false
android.nonTransitiveRClass=true
org.gradle.jvmargs=-Xmx2048m -Dfile.encoding=UTF-8
org.gradle.daemon=false
GRL

  # إعدادات فايربيز: بتتحمّل من السيرفر لو موجودة، ولو مش موجودة البناء بيكمل عادي من غير Push
  GSC=$(curl -sS -o "$P/app/google-services.json" -w '%{http_code}' -H "x-build-token: $BT" "$URL/api/build/asset/google-services.json" || echo 000)
  if [ "$GSC" != "200" ] || ! grep -q '"project_info"' "$P/app/google-services.json" 2>/dev/null; then
    rm -f "$P/app/google-services.json"
    echo "no google-services.json — building without firebase config"
  else
    echo "google-services.json: present"
  fi

  cat > "$P/app/build.gradle" <<GRL
apply plugin: 'com.android.application'
if (file('google-services.json').exists()) { apply plugin: 'com.google.gms.google-services' }

android {
    namespace 'pro.sijil.app'
    compileSdk 34
    defaultConfig {
        applicationId "$PKG"
        minSdk 21
        targetSdk 34
        versionCode $VC
        versionName "1.0"
        resValue "string", "app_name", "$NAME"
        manifestPlaceholders = [apkAuthority: "$PKG.apk"]
    }
    signingConfigs {
        release {
            storeFile file(System.getenv("KS_PATH"))
            storePassword System.getenv("KS_PASS")
            keyAlias "sijil"
            keyPassword System.getenv("KS_PASS")
        }
    }
    buildTypes {
        release { minifyEnabled false; signingConfig signingConfigs.release }
        debug { signingConfig signingConfigs.release }
    }
    compileOptions { sourceCompatibility JavaVersion.VERSION_1_8; targetCompatibility JavaVersion.VERSION_1_8 }
    lint { abortOnError false; checkReleaseBuilds false }
}

dependencies {
    implementation 'com.google.firebase:firebase-messaging:24.0.1'
}
GRL

  cat > "$A/AndroidManifest.xml" <<'XML'
<?xml version="1.0" encoding="utf-8"?>
<manifest xmlns:android="http://schemas.android.com/apk/res/android">
  <uses-sdk android:minSdkVersion="21" android:targetSdkVersion="34" />
  <uses-permission android:name="android.permission.INTERNET" />
  <uses-permission android:name="android.permission.ACCESS_NETWORK_STATE" />
  <uses-permission android:name="android.permission.CAMERA" />
  <uses-permission android:name="android.permission.REQUEST_INSTALL_PACKAGES" />
  <uses-permission android:name="android.permission.READ_MEDIA_IMAGES" />
  <uses-permission android:name="android.permission.READ_EXTERNAL_STORAGE" android:maxSdkVersion="32" />
  <uses-permission android:name="android.permission.WRITE_EXTERNAL_STORAGE" android:maxSdkVersion="28" />
  <uses-permission android:name="android.permission.POST_NOTIFICATIONS" />
  <uses-permission android:name="android.permission.WAKE_LOCK" />
  <uses-feature android:name="android.hardware.camera" android:required="false" />
  <application android:label="@string/app_name" android:icon="@mipmap/ic_launcher" android:theme="@android:style/Theme.NoTitleBar" android:usesCleartextTraffic="false" android:allowBackup="true" android:supportsRtl="true">
    <activity android:name=".MainActivity" android:exported="true" android:configChanges="orientation|screenSize|keyboardHidden" android:windowSoftInputMode="adjustResize">
      <intent-filter><action android:name="android.intent.action.MAIN" /><category android:name="android.intent.category.LAUNCHER" /></intent-filter>
      <intent-filter><action android:name="android.intent.action.VIEW" /><category android:name="android.intent.category.DEFAULT" /><category android:name="android.intent.category.BROWSABLE" /><data android:scheme="sijilpro" android:host="auth" /></intent-filter>
    </activity>
    <provider android:name=".ApkProvider" android:authorities="${apkAuthority}" android:exported="false" android:grantUriPermissions="true" />
    <service android:name=".SijilFcmService" android:exported="false">
      <intent-filter><action android:name="com.google.firebase.MESSAGING_EVENT" /></intent-filter>
    </service>
    <meta-data android:name="com.google.firebase.messaging.default_notification_channel_id" android:value="sijil_alerts" />
  </application>
</manifest>
XML

  curl -sSL -o "$A/res/mipmap-hdpi/ic_launcher.png" "$URL/icons/icon-192.png"
  curl -sSL -o "$A/res/mipmap-xxxhdpi/ic_launcher.png" "$URL/icons/icon-512.png"

  if ! KS_PATH="$KS" KS_PASS="$KSP" "$GRADLE" -p "$P" :app:assembleRelease --no-daemon --console=plain > "$P/build.log" 2>&1; then
    tail -25 "$P/build.log"
    NOTE=$(grep -m1 -i "what went wrong\|error:" "$P/build.log" | cut -c1-180)
    fail_job "فشل بناء التطبيق: ${NOTE:-خطأ غير معروف}" "$ID"
    continue
  fi

  APK="$P/app/build/outputs/apk/release/app-release.apk"
  if [ ! -s "$APK" ]; then
    fail_job "البناء خلص من غير ملف APK" "$ID"
    continue
  fi

  VC="$VC" python3 -c "
import base64, json
b = base64.b64encode(open('$APK','rb').read()).decode()
import os
print(json.dumps({'status': 'ready', 'b64': b, 'vc': int(os.environ.get('VC', '0') or 0)}))
" > "$W/payload.json"
  curl -sS -X POST -H "x-build-token: $BT" -H 'content-type: application/json' --data-binary @"$W/payload.json" "$URL/api/build/jobs/$ID" | head -c 120
  echo " <- uploaded $ID"
done < "$W/jobs.jsonl"
