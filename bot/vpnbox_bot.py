#!/usr/bin/env python3
# VPNBox Telegram management bot (Python 3 standard library only).
#
# Long-polling Bot API client. Only allowlisted admin Telegram user
# IDs in private chats are processed; everyone else is silently
# ignored. The bot never runs a shell: it calls the installed VPNBox
# bundle with an argv list and strictly validated protocol/username
# values. Destructive actions require an inline-button confirmation.
#
# Config: /etc/vpnbox/bot.conf (0600, key=value: token, admins)
#   VPNBOX_BOT_CONF   config path override (tests)
#   VPNBOX_BUNDLE     bundle path (default /usr/local/lib/vpnbox/vpnbox.sh)
#   VPNBOX_TG_API_BASE  Bot API base (default https://api.telegram.org)
#   VPNBOX_BOT_STATE  getUpdates offset file
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.request
import uuid

PROTOCOLS = [
    ("hysteria2", "Hysteria2"),
    ("tuic", "TUIC v5"),
    ("wireguard", "WireGuard"),
    ("openvpn", "OpenVPN"),
    ("cisco", "Cisco (ocserv)"),
    ("vless", "VLESS + REALITY"),
    ("shadowsocks", "Shadowsocks 2022"),
]
PROTOCOL_NAMES = [name for name, _ in PROTOCOLS]
PROTOCOL_TITLES = dict(PROTOCOLS)
NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_-]{0,31}$")
QUOTA_RE = re.compile(r"^[0-9]+(\.[0-9]+)?$")
DAYS_RE = re.compile(r"^[0-9]+$")

HELP_TEXT = (
    "🤖 ربات مدیریت VPNBox\n\n"
    "دستورها:\n"
    "/status — وضعیت همهٔ پروتکل‌ها\n"
    "/users <protocol> — لیست کاربران با حجم و زمان\n"
    "/add <protocol> <name> <quotaGB> <days> — افزودن کاربر\n"
    "   (حجم 0 = نامحدود، روز 0 = بدون انقضا؛ 1GB = 1024³ بایت)\n"
    "/remove <protocol> <name> — حذف کاربر\n"
    "/usage <protocol> <name> — مصرف و ماندهٔ کاربر\n"
    "/extend <protocol> <name> <days> — تمدید\n"
    "/setquota <protocol> <name> <quotaGB> — تنظیم حجم\n"
    "/enable <protocol> <name> — فعال‌سازی\n"
    "/disable <protocol> <name> — غیرفعال‌سازی\n"
    "/config <protocol> <name> — ارسال کانفیگ کاربر (حاوی رمز است!)\n"
    "/restart <protocol> — ری‌استارت سرویس\n"
    "/install <protocol> — نصب پروتکل با تنظیمات پیش‌فرض\n"
    "/uninstall <protocol> — حذف کامل پروتکل\n\n"
    "پروتکل‌ها: " + ", ".join(PROTOCOL_NAMES)
)


def load_config(path):
    config = {}
    with open(path, encoding="utf-8") as handle:
        for line in handle:
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, value = line.split("=", 1)
            config[key.strip()] = value.strip()
    return config


class TelegramApi:
    """Minimal Bot API client over urllib (no third-party deps)."""

    def __init__(self, token, base="https://api.telegram.org"):
        self.token = token
        self.base = base.rstrip("/")

    def call(self, method, payload=None, timeout=35):
        url = "%s/bot%s/%s" % (self.base, self.token, method)
        data = json.dumps(payload or {}).encode("utf-8")
        request = urllib.request.Request(
            url, data=data,
            headers={"Content-Type": "application/json"})
        with urllib.request.urlopen(request, timeout=timeout) as response:
            result = json.loads(response.read().decode("utf-8"))
        if not result.get("ok"):
            raise RuntimeError("Telegram API error in %s" % method)
        return result.get("result")

    def send_message(self, chat_id, text, reply_markup=None):
        payload = {"chat_id": chat_id, "text": text[:4096]}
        if reply_markup:
            payload["reply_markup"] = reply_markup
        return self.call("sendMessage", payload, timeout=15)

    def answer_callback(self, callback_id, text=""):
        try:
            self.call("answerCallbackQuery",
                      {"callback_query_id": callback_id, "text": text},
                      timeout=10)
        except Exception:
            pass

    def send_document(self, chat_id, filename, content, caption=""):
        boundary = "vpnbox-" + uuid.uuid4().hex
        body = b""
        for field, value in (("chat_id", str(chat_id)),
                             ("caption", caption)):
            body += ("--%s\r\nContent-Disposition: form-data; "
                     "name=\"%s\"\r\n\r\n%s\r\n"
                     % (boundary, field, value)).encode("utf-8")
        body += ("--%s\r\nContent-Disposition: form-data; "
                 "name=\"document\"; filename=\"%s\"\r\n"
                 "Content-Type: text/plain\r\n\r\n"
                 % (boundary, filename)).encode("utf-8")
        body += content.encode("utf-8") + b"\r\n"
        body += ("--%s--\r\n" % boundary).encode("utf-8")
        url = "%s/bot%s/sendDocument" % (self.base, self.token)
        request = urllib.request.Request(
            url, data=body,
            headers={"Content-Type":
                     "multipart/form-data; boundary=%s" % boundary})
        with urllib.request.urlopen(request, timeout=30) as response:
            result = json.loads(response.read().decode("utf-8"))
        if not result.get("ok"):
            raise RuntimeError("Telegram API error in sendDocument")
        return result.get("result")


class BundleRunner:
    """Runs the installed VPNBox bundle with an argv list, no shell."""

    def __init__(self, bundle):
        self.bundle = bundle

    def run(self, args, timeout=120):
        try:
            proc = subprocess.run(
                ["bash", self.bundle] + list(args),
                capture_output=True, text=True, timeout=timeout)
        except subprocess.TimeoutExpired:
            return False, "⏱ دستور طول کشید و متوقف شد."
        output = (proc.stdout or "").strip()
        if proc.returncode != 0:
            error = (proc.stderr or "").strip().splitlines()
            tail = "\n".join(error[-5:]) if error else output
            return False, "❌ خطا:\n" + tail[-3000:]
        return True, output


def keyboard(rows):
    return {"inline_keyboard": [
        [{"text": text, "callback_data": data} for text, data in row]
        for row in rows]}


class Bot:
    def __init__(self, api, runner, admins):
        self.api = api
        self.runner = runner
        self.admins = set(admins)
        self.flows = {}  # chat_id -> dict(step=..., protocol=..., ...)

    # -- helpers ------------------------------------------------------
    def reply(self, chat_id, text, markup=None):
        self.api.send_message(chat_id, text, markup)

    def main_menu(self, chat_id):
        rows = [[("📊 وضعیت", "menu:status"),
                 ("➕ افزودن کاربر", "menu:add")]]
        for name, title in PROTOCOLS:
            rows.append([(title, "proto:%s" % name)])
        rows.append([("ℹ️ راهنما", "menu:help")])
        self.reply(chat_id, "🤖 مدیریت VPNBox — یک گزینه را انتخاب کنید:",
                   keyboard(rows))

    def protocol_menu(self, chat_id, proto):
        title = PROTOCOL_TITLES[proto]
        rows = [
            [("👥 کاربران", "users:%s" % proto),
             ("➕ افزودن کاربر", "add:%s" % proto)],
            [("📊 وضعیت", "pstatus:%s" % proto),
             ("🔄 ری‌استارت", "confirm:restart:%s" % proto)],
            [("⬅️ بازگشت", "menu:main")],
        ]
        self.reply(chat_id, "پروتکل %s (%s):" % (title, proto),
                   keyboard(rows))

    def run_and_reply(self, chat_id, args, timeout=120, prefix=""):
        ok, output = self.runner.run(args, timeout=timeout)
        text = (prefix + output).strip() or "✅ انجام شد."
        self.reply(chat_id, text[:4000])
        return ok, output

    def user_names(self, proto):
        ok, output = self.runner.run([proto, "list-clients"])
        if not ok:
            return None, output
        names = []
        for line in output.splitlines():
            parts = line.split()
            if not parts or parts[0] in ("NAME",):
                continue
            if NAME_RE.match(parts[0]):
                names.append(parts[0])
        return names, output

    # -- update dispatch ----------------------------------------------
    def handle_update(self, update):
        if "callback_query" in update:
            self.handle_callback(update["callback_query"])
        elif "message" in update:
            self.handle_message(update["message"])

    def authorized(self, user_id, chat):
        if user_id not in self.admins:
            # Silently ignore; log the ID only, never message content.
            print("ignored update from non-admin id %s" % user_id,
                  file=sys.stderr)
            return False
        if chat.get("type") != "private":
            print("ignored non-private chat from admin id %s" % user_id,
                  file=sys.stderr)
            return False
        return True

    def handle_message(self, message):
        user_id = (message.get("from") or {}).get("id")
        chat = message.get("chat") or {}
        chat_id = chat.get("id")
        if not self.authorized(user_id, chat):
            return
        text = (message.get("text") or "").strip()
        if not text:
            return
        if text.startswith("/"):
            self.flows.pop(chat_id, None)
            self.handle_command(chat_id, text)
        elif chat_id in self.flows:
            self.handle_flow_text(chat_id, text)
        else:
            self.main_menu(chat_id)

    def handle_callback(self, query):
        user_id = (query.get("from") or {}).get("id")
        message = query.get("message") or {}
        chat = message.get("chat") or {}
        chat_id = chat.get("id")
        if not self.authorized(user_id, chat):
            return
        self.api.answer_callback(query.get("id", ""))
        data = query.get("data") or ""
        parts = data.split(":")
        action = parts[0] if parts else ""
        if action == "menu":
            what = parts[1] if len(parts) > 1 else "main"
            if what == "status":
                self.cmd_status(chat_id)
            elif what == "help":
                self.reply(chat_id, HELP_TEXT)
            elif what == "add":
                rows = [[(title, "add:%s" % name)]
                        for name, title in PROTOCOLS]
                self.reply(chat_id, "کاربر برای کدام پروتکل؟",
                           keyboard(rows))
            else:
                self.main_menu(chat_id)
        elif action == "proto" and len(parts) == 2 \
                and parts[1] in PROTOCOL_NAMES:
            self.protocol_menu(chat_id, parts[1])
        elif action == "users" and len(parts) == 2 \
                and parts[1] in PROTOCOL_NAMES:
            self.cmd_users(chat_id, parts[1], buttons=True)
        elif action == "pstatus" and len(parts) == 2 \
                and parts[1] in PROTOCOL_NAMES:
            self.run_and_reply(chat_id, [parts[1], "status"])
        elif action == "add" and len(parts) == 2 \
                and parts[1] in PROTOCOL_NAMES:
            self.flows[chat_id] = {"step": "name", "protocol": parts[1]}
            self.reply(chat_id,
                       "نام کاربری را بفرستید (حروف/عدد/-/_، حداکثر ۳۲):")
        elif action == "user" and len(parts) == 3 \
                and parts[1] in PROTOCOL_NAMES and NAME_RE.match(parts[2]):
            self.user_menu(chat_id, parts[1], parts[2])
        elif action == "uact" and len(parts) == 4:
            self.user_action(chat_id, parts[1], parts[2], parts[3])
        elif action == "confirm":
            self.ask_confirmation(chat_id, parts[1:])
        elif action == "do":
            self.do_confirmed(chat_id, parts[1:])
        elif action == "cancel":
            self.reply(chat_id, "لغو شد.")
            self.main_menu(chat_id)

    def user_menu(self, chat_id, proto, name):
        ok, output = self.runner.run([proto, "usage", name])
        rows = [
            [("📄 کانفیگ", "uact:config:%s:%s" % (proto, name)),
             ("➕ تمدید ۳۰ روز", "uact:extend30:%s:%s" % (proto, name))],
            [("✅ فعال‌سازی", "uact:enable:%s:%s" % (proto, name)),
             ("⛔ غیرفعال‌سازی",
              "confirm:disable:%s:%s" % (proto, name))],
            [("🗑 حذف کاربر", "confirm:remove:%s:%s" % (proto, name))],
            [("⬅️ بازگشت", "users:%s" % proto)],
        ]
        self.reply(chat_id, output if ok else "❌ کاربر پیدا نشد.",
                   keyboard(rows))

    def user_action(self, chat_id, action, proto, name):
        if proto not in PROTOCOL_NAMES or not NAME_RE.match(name):
            self.reply(chat_id, "❌ ورودی نامعتبر.")
            return
        if action == "config":
            self.cmd_config(chat_id, proto, name)
        elif action == "extend30":
            self.run_and_reply(chat_id, [proto, "extend", name, "30"])
        elif action == "enable":
            self.run_and_reply(chat_id, [proto, "enable", name])
        else:
            self.reply(chat_id, "❌ دستور نامعتبر.")

    def ask_confirmation(self, chat_id, parts):
        # parts: [action, protocol] or [action, protocol, name]
        if len(parts) < 2 or parts[1] not in PROTOCOL_NAMES:
            self.reply(chat_id, "❌ ورودی نامعتبر.")
            return
        action, proto = parts[0], parts[1]
        name = parts[2] if len(parts) > 2 else ""
        if name and not NAME_RE.match(name):
            self.reply(chat_id, "❌ نام کاربری نامعتبر.")
            return
        labels = {
            "remove": "حذف کاربر %s از %s؟" % (name, proto),
            "disable": "غیرفعال‌سازی کاربر %s در %s؟" % (name, proto),
            "restart": "ری‌استارت سرویس %s؟" % proto,
            "install": "نصب %s با تنظیمات پیش‌فرض (پورت پیش‌فرض، "
                       "کاربر اول client1 بدون محدودیت)؟" % proto,
            "uninstall": "حذف کامل پروتکل %s و همهٔ کاربرانش؟" % proto,
        }
        if action not in labels:
            self.reply(chat_id, "❌ دستور نامعتبر.")
            return
        target = ":".join(parts)
        rows = [[("✅ بله، انجام بده", "do:%s" % target),
                 ("❌ لغو", "cancel")]]
        self.reply(chat_id, "⚠️ " + labels[action], keyboard(rows))

    def do_confirmed(self, chat_id, parts):
        if len(parts) < 2 or parts[1] not in PROTOCOL_NAMES:
            self.reply(chat_id, "❌ ورودی نامعتبر.")
            return
        action, proto = parts[0], parts[1]
        name = parts[2] if len(parts) > 2 else ""
        if name and not NAME_RE.match(name):
            self.reply(chat_id, "❌ نام کاربری نامعتبر.")
            return
        if action == "remove" and name:
            self.run_and_reply(chat_id,
                               [proto, "remove-client", name, "--yes"])
        elif action == "disable" and name:
            self.run_and_reply(chat_id, [proto, "disable", name])
        elif action == "restart":
            self.run_and_reply(chat_id, [proto, "restart"])
        elif action == "install":
            self.reply(chat_id, "⏳ در حال نصب %s ..." % proto)
            self.run_and_reply(
                chat_id, [proto, "install", "--auto", "--yes"],
                timeout=600)
        elif action == "uninstall":
            self.run_and_reply(chat_id,
                               [proto, "uninstall", "--yes"], timeout=300)
        else:
            self.reply(chat_id, "❌ دستور نامعتبر.")

    # -- add-user conversation flow ------------------------------------
    def handle_flow_text(self, chat_id, text):
        flow = self.flows[chat_id]
        step = flow["step"]
        if step == "name":
            if not NAME_RE.match(text):
                self.reply(chat_id,
                           "❌ نام نامعتبر است. دوباره بفرستید:")
                return
            flow["name"] = text
            flow["step"] = "quota"
            self.reply(chat_id,
                       "حجم به گیگابایت؟ (0 = نامحدود، مثال: 50 یا 0.5)")
        elif step == "quota":
            if not QUOTA_RE.match(text):
                self.reply(chat_id, "❌ عدد نامعتبر. دوباره بفرستید:")
                return
            flow["quota"] = text
            flow["step"] = "days"
            self.reply(chat_id,
                       "مدت به روز؟ (0 = بدون انقضا، مثال: 30)")
        elif step == "days":
            if not DAYS_RE.match(text):
                self.reply(chat_id, "❌ عدد نامعتبر. دوباره بفرستید:")
                return
            proto, name, quota = flow["protocol"], flow["name"], flow["quota"]
            self.flows.pop(chat_id, None)
            ok, output = self.runner.run(
                [proto, "add-client", name,
                 "--quota", quota, "--days", text])
            if ok:
                self.reply(
                    chat_id,
                    "✅ کاربر %s در %s ساخته شد (حجم %s GB، مدت %s روز).\n"
                    "کانفیگ با دکمهٔ زیر قابل دریافت است."
                    % (name, proto, quota, text),
                    keyboard([[("📄 دریافت کانفیگ",
                                "uact:config:%s:%s" % (proto, name))]]))
            else:
                self.reply(chat_id, output)

    # -- commands -------------------------------------------------------
    def cmd_status(self, chat_id):
        ok, output = self.runner.run(["status"])
        extra = ""
        if ok:
            extra = "\n\n🤖 ربات: فعال\n⏱ بررسی حجم/انقضا: هر ۱ دقیقه"
        self.reply(chat_id, (output + extra)[:4000])

    def cmd_users(self, chat_id, proto, buttons=False):
        names, output = self.user_names(proto)
        if names is None:
            self.reply(chat_id, output)
            return
        markup = None
        if buttons and names:
            rows = [[(name, "user:%s:%s" % (proto, name))]
                    for name in names[:50]]
            rows.append([("⬅️ بازگشت", "proto:%s" % proto)])
            markup = keyboard(rows)
        self.reply(chat_id,
                   "👥 کاربران %s:\n%s" % (proto, output), markup)

    def cmd_config(self, chat_id, proto, name):
        ok, output = self.runner.run([proto, "show-client", name])
        if not ok:
            self.reply(chat_id, output)
            return
        try:
            self.api.send_document(
                chat_id, "%s-%s.txt" % (proto, name), output,
                caption="⚠️ کانفیگ %s/%s — حاوی رمز است، "
                        "با کسی به اشتراک نگذارید." % (proto, name))
        except Exception:
            self.reply(chat_id,
                       "⚠️ کانفیگ %s/%s (حاوی رمز):\n%s"
                       % (proto, name, output[:3500]))

    def valid_proto_name(self, chat_id, proto, name=None):
        if proto not in PROTOCOL_NAMES:
            self.reply(chat_id,
                       "❌ پروتکل نامعتبر. یکی از: "
                       + ", ".join(PROTOCOL_NAMES))
            return False
        if name is not None and not NAME_RE.match(name):
            self.reply(chat_id, "❌ نام کاربری نامعتبر.")
            return False
        return True

    def handle_command(self, chat_id, text):
        parts = text.split()
        command = parts[0].split("@")[0].lower()
        args = parts[1:]
        if command in ("/start", "/menu"):
            self.main_menu(chat_id)
        elif command == "/help":
            self.reply(chat_id, HELP_TEXT)
        elif command == "/status":
            self.cmd_status(chat_id)
        elif command == "/users" and len(args) == 1:
            if self.valid_proto_name(chat_id, args[0]):
                self.cmd_users(chat_id, args[0], buttons=True)
        elif command == "/add" and len(args) == 4:
            proto, name, quota, days = args
            if not self.valid_proto_name(chat_id, proto, name):
                return
            if not QUOTA_RE.match(quota) or not DAYS_RE.match(days):
                self.reply(chat_id,
                           "❌ حجم/روز نامعتبر. مثال: "
                           "/add wireguard ali 50 30")
                return
            ok, output = self.runner.run(
                [proto, "add-client", name,
                 "--quota", quota, "--days", days])
            if ok:
                self.reply(
                    chat_id,
                    "✅ کاربر %s در %s ساخته شد (حجم %s GB، مدت %s روز)."
                    % (name, proto, quota, days),
                    keyboard([[("📄 دریافت کانفیگ",
                                "uact:config:%s:%s" % (proto, name))]]))
            else:
                self.reply(chat_id, output)
        elif command == "/remove" and len(args) == 2:
            if self.valid_proto_name(chat_id, args[0], args[1]):
                self.ask_confirmation(
                    chat_id, ["remove", args[0], args[1]])
        elif command == "/usage" and len(args) == 2:
            if self.valid_proto_name(chat_id, args[0], args[1]):
                self.run_and_reply(
                    chat_id, [args[0], "usage", args[1]])
        elif command == "/extend" and len(args) == 3:
            if self.valid_proto_name(chat_id, args[0], args[1]):
                if not DAYS_RE.match(args[2]):
                    self.reply(chat_id, "❌ تعداد روز نامعتبر.")
                    return
                self.run_and_reply(
                    chat_id, [args[0], "extend", args[1], args[2]])
        elif command == "/setquota" and len(args) == 3:
            if self.valid_proto_name(chat_id, args[0], args[1]):
                if not QUOTA_RE.match(args[2]):
                    self.reply(chat_id, "❌ حجم نامعتبر.")
                    return
                self.run_and_reply(
                    chat_id, [args[0], "set-quota", args[1], args[2]])
        elif command == "/enable" and len(args) == 2:
            if self.valid_proto_name(chat_id, args[0], args[1]):
                self.run_and_reply(
                    chat_id, [args[0], "enable", args[1]])
        elif command == "/disable" and len(args) == 2:
            if self.valid_proto_name(chat_id, args[0], args[1]):
                self.ask_confirmation(
                    chat_id, ["disable", args[0], args[1]])
        elif command == "/config" and len(args) == 2:
            if self.valid_proto_name(chat_id, args[0], args[1]):
                self.cmd_config(chat_id, args[0], args[1])
        elif command == "/restart" and len(args) == 1:
            if self.valid_proto_name(chat_id, args[0]):
                self.ask_confirmation(chat_id, ["restart", args[0]])
        elif command == "/install" and len(args) == 1:
            if self.valid_proto_name(chat_id, args[0]):
                self.ask_confirmation(chat_id, ["install", args[0]])
        elif command == "/uninstall" and len(args) == 1:
            if self.valid_proto_name(chat_id, args[0]):
                self.ask_confirmation(chat_id, ["uninstall", args[0]])
        else:
            self.reply(chat_id, "❓ دستور شناخته نشد.\n\n" + HELP_TEXT)


def main():
    conf_path = os.environ.get("VPNBOX_BOT_CONF", "/etc/vpnbox/bot.conf")
    bundle = os.environ.get(
        "VPNBOX_BUNDLE", "/usr/local/lib/vpnbox/vpnbox.sh")
    api_base = os.environ.get(
        "VPNBOX_TG_API_BASE", "https://api.telegram.org")
    state_path = os.environ.get(
        "VPNBOX_BOT_STATE", "/var/lib/vpnbox/bot-offset")
    config = load_config(conf_path)
    token = config.get("token", "")
    admins = [int(item) for item in config.get("admins", "").split(",")
              if item.strip().isdigit()]
    if not token or not admins:
        print("bot.conf is missing token/admins", file=sys.stderr)
        return 1
    api = TelegramApi(token, api_base)
    bot = Bot(api, BundleRunner(bundle), admins)
    offset = 0
    try:
        with open(state_path, encoding="utf-8") as handle:
            offset = int(handle.read().strip() or 0)
    except (OSError, ValueError):
        offset = 0
    print("VPNBox bot started for %d admin(s)" % len(admins),
          file=sys.stderr)
    while True:
        try:
            updates = api.call(
                "getUpdates",
                {"offset": offset, "timeout": 30,
                 "allowed_updates": ["message", "callback_query"]},
                timeout=40)
        except Exception as error:  # network hiccup: back off, retry
            print("getUpdates failed: %s" % type(error).__name__,
                  file=sys.stderr)
            time.sleep(5)
            continue
        for update in updates or []:
            offset = max(offset, int(update.get("update_id", 0)) + 1)
            try:
                bot.handle_update(update)
            except Exception as error:
                print("update handling failed: %s"
                      % type(error).__name__, file=sys.stderr)
        try:
            os.makedirs(os.path.dirname(state_path), exist_ok=True)
            with open(state_path, "w", encoding="utf-8") as handle:
                handle.write(str(offset))
            os.chmod(state_path, 0o600)
        except OSError:
            pass


if __name__ == "__main__":
    sys.exit(main())
