from pathlib import Path
p=Path('android/app/src/main/AndroidManifest.xml')
s=p.read_text(encoding='utf-8')
permission='    <uses-permission android:name="android.permission.CAMERA" />\n'
if 'android.permission.CAMERA' not in s:
    s=s.replace('<manifest xmlns:android="http://schemas.android.com/apk/res/android">','<manifest xmlns:android="http://schemas.android.com/apk/res/android">\n'+permission)
p.write_text(s,encoding='utf-8')
