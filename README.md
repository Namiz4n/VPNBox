<div dir="rtl" lang="fa">

# VPNBox 2.1

نصب‌کننده و مدیر سادهٔ VPN روی سرور Debian/Ubuntu — بازنویسی کامل از صفر.
هفت پروتکل مدرن، یک منو، بدون پروتکل‌های قدیمی.

[English README](README.en.md)

## پروتکل‌ها

| پروتکل | پورت پیش‌فرض | مناسب برای |
|---|---|---|
| Hysteria2 | UDP 443 | شبکهٔ پراتلاف/کند، سرعت بالا (QUIC) |
| TUIC v5 | UDP 10443 | تأخیر کم روی UDP (با sing-box اجرا می‌شود) |
| WireGuard | UDP 51820 | تونل کامل، مصرف باتری کم |
| OpenVPN | UDP+TCP 1194 | سازگاری حداکثری، فال‌بک TCP |
| Cisco (ocserv) | TCP+UDP 8443 | Cisco Secure Client و OpenConnect |
| VLESS + REALITY | TCP 443 | وای‌فای محدود که فقط TCP/443 باز است |
| Shadowsocks 2022 | TCP+UDP 8388 | سبک و ساده، چندکاربره |

> «Cisco» یعنی سرور ocserv که پروتکل AnyConnect را صحبت می‌کند؛ نرم‌افزار
> اختصاصی سیسکو نیست، ولی Cisco Secure Client به آن وصل می‌شود.
> TUIC و VLESS و Shadowsocks با باینری رسمی و پین‌شدهٔ sing-box اجرا
> می‌شوند و Hysteria2 با باینری رسمی apernet/hysteria؛ هر دو هنگام نصب
> با SHA256 بررسی می‌شوند.

## پیش‌نیاز

- سرور Debian 12/13 یا Ubuntu 22.04/24.04/26.04 با دسترسی root
- باز بودن پورت‌های جدول بالا در فایروال ابری (پنل ارائه‌دهنده) — اسکریپت
  فایروال خود سرور (ufw/firewalld/iptables) را تنظیم می‌کند، ولی فایروال
  ابری دست شماست.
- (اختیاری ولی توصیه‌شده) یک دامنه که به IP سرور اشاره کند، برای
  گواهی معتبر Hysteria2/TUIC/Cisco. بدون دامنه گواهی self-signed ساخته
  می‌شود و کلاینت یک بار هشدار می‌دهد.

## شروع سریع

اول دانلود کنید، نگاه کنید، بعد اجرا کنید (هرگز مستقیم pipe به bash نکنید):

</div>

```bash
curl -fsSLO https://raw.githubusercontent.com/Namiz4n/VPNBox/main/dist/vpnbox.sh
less vpnbox.sh          # بررسی کنید چه چیزی اجرا می‌کنید
sudo bash vpnbox.sh     # منوی تعاملی
```

<div dir="rtl" lang="fa">

نصب خودکار همه یا چند پروتکل:

</div>

```bash
sudo bash vpnbox.sh all --auto --yes
sudo bash vpnbox.sh all --auto --protocols hysteria2,vless,wireguard \
  --public-ip 203.0.113.9 --domain vpn.example.com --yes
```

<div dir="rtl" lang="fa">

هر پروتکل اسکریپت مستقل هم دارد، مثلاً فقط WireGuard:

</div>

```bash
curl -fsSLO https://raw.githubusercontent.com/Namiz4n/VPNBox/main/dist/wireguard.sh
sudo bash wireguard.sh                 # نصب هدایت‌شده یا منوی مدیریت
sudo bash wireguard.sh add-client phone
sudo bash wireguard.sh show-qr phone
sudo bash wireguard.sh list-clients
sudo bash wireguard.sh remove-client phone
sudo bash wireguard.sh status
sudo bash wireguard.sh uninstall
```

<div dir="rtl" lang="fa">

همین دستورها برای همهٔ ماژول‌ها کار می‌کند:
`install, add-client, remove-client, list-clients, usage, set-quota,
set-expiry, extend, reset-usage, enable, disable, show-client, show-qr,
status, restart, print-config, uninstall, --help` و فلگ‌های
`--auto --yes --public-ip --domain --port --obfs --sni --dns --email
--quota --days --expires --never`.

## کدام پروتکل برای وای‌فای محدود؟

- **فقط TCP/443 باز است** (هتل، دانشگاه، وای‌فای عمومی سخت‌گیر):
  اول **VLESS + REALITY** روی TCP 443؛ ترافیک شبیه HTTPS دیده می‌شود.
  بعد OpenVPN روی TCP 1194 یا Cisco روی 8443.
- **UDP باز است ولی شبکه پراتلاف/ناپایدار است**: **Hysteria2** (UDP 443)
  یا TUIC؛ هر دو روی QUIC و برای لینک بد ساخته شده‌اند.
- **QUIC/HTTP3 مسدود یا کند شده ولی UDP آزاد است**:
  Hysteria2 با `--obfs salamander`.
- **تونل کامل سیستم با باتری کم**: WireGuard.
- **کلاینت رسمی سیسکو لازم است**: Cisco (ocserv). اگر VLESS نصب نیست
  می‌توانید با `--port 443` آن را روی 443 ببرید.
- **سبک‌ترین گزینه**: Shadowsocks 2022.

## نکته‌های هر پروتکل

- **Hysteria2**: احراز هویت per-client (userpass)، masquerade به‌صورت
  پروکسی HTTP/3، با `--domain` گواهی ACME خودکار (TCP/80 باید آزاد و
  قابل‌دسترس باشد)، بدون دامنه self-signed و لینک کلاینت `insecure=1`.
  خروجی: لینک `hysteria2://` + قطعه YAML.
- **TUIC v5**: UUID+پسورد per-client، congestion control از نوع bbr،
  ALPN برابر h3. خروجی: لینک `tuic://` + outbound سینگ‌باکس.
- **WireGuard**: کلید و PSK جدا برای هر کلاینت، MTU 1420،
  PersistentKeepalive 25، افزودن کلاینت بدون قطع تونل‌های موجود
  (wg syncconf)، IPv6 اختیاری `fd42:42:42::/64`، خروجی QR.
- **OpenVPN**: PKI با openssl و کلید EC P-256، لغو کلاینت با CRL،
  tls-crypt، رمزهای AEAD، حداقل TLS 1.2، یک فایل `.ovpn` با هر دو
  ریموت UDP و TCP. تمدید گواهی سرور: `openvpn.sh renew-server-cert`.
- **Cisco (ocserv)**: نام‌کاربری/پسورد per-client، DTLS روی همان پورت
  UDP. با دامنه و certbot گواهی Let's Encrypt گرفته می‌شود؛ یا خودتان
  `fullchain.pem` و `privkey.pem` را در `/etc/vpnbox/cisco/` بگذارید و
  دوباره نصب کنید.
- **VLESS + REALITY**: بدون نیاز به دامنه/گواهی؛ dest/SNI پیش‌فرض
  `www.microsoft.com` است و با `--sni` عوض می‌شود. سایتی انتخاب کنید که
  TLS 1.3 و HTTP/2 داشته باشد و به سرور شما نزدیک باشد.
- **Shadowsocks 2022**: روش `2022-blake3-aes-256-gcm`، چندکاربره
  (پسورد کلاینت به شکل `serverPSK:userPSK` است).

## مدیریت کاربر: حجم و زمان (همهٔ پروتکل‌ها)

برای هر پروتکل، هر کاربر نام، سقف حجم و تاریخ انقضا دارد. هنگام نصب و
ساخت کاربر اول، اسکریپت نام/حجم/مدت را می‌پرسد؛ بعد از نصب هم از منوی
مدیریت همان پروتکل یا با دستور می‌توانید کاربر بسازید و مدیریت کنید:

</div>

```bash
sudo bash vpnbox.sh wireguard add-client ali --quota 50 --days 30
sudo bash vpnbox.sh vless add-client sara --quota 0.5 --expires 2027-01-01
sudo bash vpnbox.sh wireguard list-clients   # مصرف/حجم/مانده/انقضا/وضعیت
sudo bash vpnbox.sh wireguard usage ali
sudo bash vpnbox.sh wireguard extend ali 30
sudo bash vpnbox.sh wireguard set-quota ali 100
sudo bash vpnbox.sh wireguard set-expiry ali --never
sudo bash vpnbox.sh wireguard disable ali    # دستی؛ خودکار فعال نمی‌شود
sudo bash vpnbox.sh wireguard enable ali     # همان کانفیگ قبلی کار می‌کند
sudo bash vpnbox.sh wireguard reset-usage ali
```

<div dir="rtl" lang="fa">

- حجم **0 = نامحدود** و مدت **0 = بدون انقضا** است.
  **1 GB دقیقاً 1024³ بایت** حساب می‌شود (GiB) و عدد اعشاری هم قبول است.
- یک تایمر systemd به نام `vpnbox-quota.timer` هر **۱ دقیقه** مصرف را
  جمع می‌کند و کاربری که به سقف حجم رسیده یا منقضی شده را خودکار
  غیرفعال می‌کند (کانفیگ و رمزهایش پاک نمی‌شود). با تمدید یا افزایش
  حجم، کاربرِ خودکارغیرفعال‌شده دوباره فعال می‌شود؛ غیرفعال‌سازی دستی
  هیچ‌وقت خودکار برنمی‌گردد. اگر ربات تلگرام نصب باشد، رویدادها به
  ادمین‌ها پیام داده می‌شود.
- دقت حسابداری هر پروتکل: WireGuard و Hysteria2 شمارندهٔ تجمعی دقیق
  دارند؛ OpenVPN از فایل وضعیت (هر ۱۰ ثانیه) خوانده می‌شود؛
  TUIC/VLESS/Shadowsocks (از clash_api سینگ‌باکس) و Cisco (از occtl)
  فقط اتصال‌های زنده را گزارش می‌کنند، پس چک‌کننده در هر دقیقه حدود
  ۵۰ ثانیه نمونه‌برداری می‌کند، ولی اتصال خیلی کوتاهی که بین دو نمونه
  باز و بسته شود ممکن است شمرده نشود و چند ثانیهٔ پایانی هر اتصال
  ممکن است جا بیفتد. برای فروش حجمی دقیق، این محدودیت را در نظر بگیرید.
- کاربران ساخته‌شده با نسخهٔ ۲.۰ (بدون رکورد حجم/زمان) در اولین مدیریت
  با «نامحدود/بدون انقضا» پذیرفته می‌شوند.

## ربات مدیریت تلگرام

از داخل تلگرام می‌توانید وضعیت را ببینید، کاربر بسازید/حذف/تمدید کنید،
حجم تنظیم کنید، کاربر را فعال/غیرفعال کنید، کانفیگش را بگیرید و سرویس
را ری‌استارت یا پروتکل را نصب/حذف کنید.

1. در تلگرام با **@BotFather** یک ربات بسازید (`/newbot`) و توکن را بگیرید.
2. آیدی عددی خودتان را بگیرید (مثلاً با **@userinfobot**).
3. روی سرور اجرا کنید و توکن را فقط همان‌جا با ورودی مخفی وارد کنید
   (توکن را هرگز در چت، گیت‌هاب یا اسکرین‌شات نفرستید):

</div>

```bash
sudo bash vpnbox.sh telegram install
sudo bash vpnbox.sh telegram status
sudo bash vpnbox.sh telegram test-message
sudo bash vpnbox.sh telegram change-admins --admins 111,222
sudo bash vpnbox.sh telegram uninstall
```

<div dir="rtl" lang="fa">

4. ربات را در تلگرام باز کنید و `/start` بفرستید؛ منوی دکمه‌ای می‌آید.
   دستورهای متنی هم کار می‌کند، مثلاً
   `/add wireguard ali 50 30` یا `/users vless` یا `/usage vless ali`
   یا `/extend vless ali 30` یا `/config vless ali` (راهنمای کامل: `/help`).

امنیت ربات: فقط آیدی‌های ادمینِ تعریف‌شده در چت خصوصی پردازش می‌شوند و
بقیه بی‌صدا نادیده گرفته می‌شوند؛ توکن در فایل
`/etc/vpnbox/bot.conf` با دسترسی 0600 است و هیچ‌جا چاپ نمی‌شود؛ ربات
هیچ‌وقت shell اجرا نمی‌کند و فقط باندل VPNBox را با ورودی‌های
اعتبارسنجی‌شده صدا می‌زند؛ حذف/غیرفعال‌سازی/نصب/حذف پروتکل تأیید
دکمه‌ای می‌خواهد. کانفیگ کاربر حاوی رمز است؛ ربات هنگام ارسال هشدار
می‌دهد. نصب پروتکل از ربات با تنظیمات پیش‌فرض انجام می‌شود (پورت
پیش‌فرض، کاربر اول `client1` نامحدود).

## امنیت

- اسکریپت‌ها قبل از تغییر فایل‌های سیستمی بکاپ می‌گیرند، نصب ناموفق
  همان ماژول را rollback می‌کند، و حذف هر ماژول کامل است.
- رازها با دسترسی 0600 ذخیره می‌شوند و فقط در `show-client`/`show-qr`
  چاپ می‌شوند. `print-config` رازها را مخفی می‌کند.
- باینری‌های دانلودی پین‌شده و SHA256-بررسی‌شده‌اند؛ در صورت عدم تطابق
  نصب متوقف می‌شود.
- پورت‌ها در یک رجیستری ثبت می‌شوند تا دو پروتکل روی یک پورت نیفتند.
- بعد از نصب، SSH را با کلید امن کنید و آپدیت‌های امنیتی را فعال نگه
  دارید. این ابزار جای سخت‌سازی سرور را نمی‌گیرد.

## مهاجرت از نسخهٔ ۱

پروتکل‌های قدیمی (L2TP/IPsec، MTProto، WARP، PPTP، GRE) در نسخهٔ ۲ حذف
شده‌اند و دیگر نصب نمی‌شوند. اگر از نسخهٔ ۱ چیزی نصب دارید، اول با
همان نسخه حذفش کنید، بعد نسخهٔ ۲ را نصب کنید. کانفیگ کلاینت‌های
WireGuard/OpenVPN قدیمی منتقل نمی‌شود؛ کلاینت تازه بسازید.

## وضعیت و محدودیت‌ها

- تست‌شده: تست‌های خودکار sandbox (نصب هر ۷ پروتکل، ساخت کانفیگ،
  مدیریت کاربر با حجم/انقضا و حسابداری با آمار شبیه‌سازی‌شده، ربات
  تلگرام با API شبیه‌سازی‌شده، rollback، uninstall)، ShellCheck،
  اعتبارسنجی کانفیگ‌های sing-box با `sing-box check` و بوت Hysteria2
  با کانفیگ تولیدشده و API آمار ترافیکش.
- هنوز روی VPS واقعی تست نشده: رفتار فایروال/NAT روی ارائه‌دهنده‌های
  مختلف، ACME روی دامنهٔ واقعی، اتصال Cisco Secure Client واقعی و
  پایداری بلندمدت. اولین نصب را روی سرور آزمایشی انجام دهید.
- فقط IPv4 عمومی برای اتصال کلاینت فرض شده (داخل تونل WireGuard
  IPv6 اختیاری است).

## توسعه

ساختار: `src/lib/` هستهٔ مشترک، `src/modules/` هر پروتکل یک فایل،
`bot/vpnbox_bot.py` برنامهٔ ربات (داخل باندل embed می‌شود)،
`build.sh` باندل‌های `dist/` را می‌سازد (کامیت می‌شوند و CI همگام
بودنشان را چک می‌کند)، `tests/` تست‌های bash. جزئیات در
[CLAUDE.md](CLAUDE.md) و منابع آپ‌استریم در
[docs/SOURCES.md](docs/SOURCES.md).

مجوز: MIT — [LICENSE](LICENSE)

</div>
