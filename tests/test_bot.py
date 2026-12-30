#!/usr/bin/env python3
"""Bot unit tests: mocked Telegram API + mocked bundle runner.

No network, no real Telegram, no real bundle execution.
Run: python3 -m unittest tests/test_bot.py  (from repo root)
"""
import importlib.util
import os
import sys
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
spec = importlib.util.spec_from_file_location(
    "vpnbox_bot", os.path.join(ROOT, "bot", "vpnbox_bot.py"))
bot_module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bot_module)

ADMIN = 111222333


class FakeApi:
    def __init__(self):
        self.messages = []
        self.documents = []
        self.callbacks = []

    def send_message(self, chat_id, text, reply_markup=None):
        self.messages.append((chat_id, text, reply_markup))
        return {"message_id": len(self.messages)}

    def send_document(self, chat_id, filename, content, caption=""):
        self.documents.append((chat_id, filename, content, caption))
        return {"message_id": 99}

    def answer_callback(self, callback_id, text=""):
        self.callbacks.append(callback_id)


class FakeRunner:
    def __init__(self):
        self.calls = []

    def run(self, args, timeout=120):
        self.calls.append(list(args))
        if args[-1:] == ["list-clients"]:
            return True, ("NAME USED QUOTA REMAINING EXPIRES DAYS STATUS\n"
                          "ali 1.00GiB 50.00GiB 49.00GiB 2027-01-01 30 enabled")
        if "show-client" in args:
            return True, "hysteria2://ali:secret@example:443/"
        if args == ["status"]:
            return True, "Hysteria2: installed"
        return True, "done: " + " ".join(args)


def message(text, user_id=ADMIN, chat_type="private"):
    return {"message": {
        "from": {"id": user_id},
        "chat": {"id": user_id, "type": chat_type},
        "text": text}}


def callback(data, user_id=ADMIN):
    return {"callback_query": {
        "id": "cb1", "from": {"id": user_id},
        "message": {"chat": {"id": user_id, "type": "private"}},
        "data": data}}


class BotTest(unittest.TestCase):
    def setUp(self):
        self.api = FakeApi()
        self.runner = FakeRunner()
        self.bot = bot_module.Bot(self.api, self.runner, [ADMIN])

    def test_non_admin_ignored(self):
        self.bot.handle_update(message("/status", user_id=999))
        self.bot.handle_update(callback("menu:status", user_id=999))
        self.assertEqual(self.api.messages, [])
        self.assertEqual(self.runner.calls, [])

    def test_group_chat_ignored(self):
        self.bot.handle_update(message("/status", chat_type="group"))
        self.assertEqual(self.api.messages, [])

    def test_start_menu_and_status(self):
        self.bot.handle_update(message("/start"))
        self.assertIn("مدیریت VPNBox", self.api.messages[-1][1])
        self.assertIsNotNone(self.api.messages[-1][2])
        self.bot.handle_update(message("/status"))
        self.assertIn("Hysteria2: installed", self.api.messages[-1][1])
        self.assertEqual(self.runner.calls[-1], ["status"])

    def test_one_line_add(self):
        self.bot.handle_update(message("/add wireguard ali 50 30"))
        self.assertEqual(
            self.runner.calls[-1],
            ["wireguard", "add-client", "ali",
             "--quota", "50", "--days", "30"])
        self.assertIn("ساخته شد", self.api.messages[-1][1])

    def test_add_rejects_bad_input_without_running(self):
        for text in ("/add wireguard ../etc 50 30",
                     "/add nope ali 50 30",
                     "/add wireguard ali 50;rm 30",
                     "/add wireguard ali -5 30"):
            self.bot.handle_update(message(text))
        self.assertEqual(self.runner.calls, [])

    def test_inline_add_flow(self):
        self.bot.handle_update(callback("add:vless"))
        self.bot.handle_update(message("sara"))
        self.bot.handle_update(message("0.5"))
        self.bot.handle_update(message("7"))
        self.assertEqual(
            self.runner.calls[-1],
            ["vless", "add-client", "sara",
             "--quota", "0.5", "--days", "7"])
        self.assertIn("ساخته شد", self.api.messages[-1][1])

    def test_inline_add_flow_validates(self):
        self.bot.handle_update(callback("add:vless"))
        self.bot.handle_update(message("bad name!"))
        self.assertIn("نام نامعتبر", self.api.messages[-1][1])
        self.assertEqual(self.runner.calls, [])

    def test_remove_requires_confirmation(self):
        self.bot.handle_update(message("/remove wireguard ali"))
        # Nothing ran yet; a confirmation keyboard was offered.
        self.assertEqual(self.runner.calls, [])
        markup = self.api.messages[-1][2]
        self.assertIn("do:remove:wireguard:ali", str(markup))
        self.bot.handle_update(callback("do:remove:wireguard:ali"))
        self.assertEqual(
            self.runner.calls[-1],
            ["wireguard", "remove-client", "ali", "--yes"])

    def test_config_sent_as_document(self):
        self.bot.handle_update(message("/config hysteria2 ali"))
        self.assertEqual(len(self.api.documents), 1)
        chat_id, filename, content, caption = self.api.documents[0]
        self.assertEqual(filename, "hysteria2-ali.txt")
        self.assertIn("hysteria2://", content)
        self.assertIn("حاوی رمز", caption)

    def test_users_list_with_buttons(self):
        self.bot.handle_update(message("/users wireguard"))
        self.assertIn("ali", self.api.messages[-1][1])
        self.assertIn("user:wireguard:ali",
                      str(self.api.messages[-1][2]))

    def test_extend_setquota_enable(self):
        self.bot.handle_update(message("/extend tuic ali 30"))
        self.assertEqual(self.runner.calls[-1],
                         ["tuic", "extend", "ali", "30"])
        self.bot.handle_update(message("/setquota tuic ali 100"))
        self.assertEqual(self.runner.calls[-1],
                         ["tuic", "set-quota", "ali", "100"])
        self.bot.handle_update(message("/enable tuic ali"))
        self.assertEqual(self.runner.calls[-1],
                         ["tuic", "enable", "ali"])

    def test_install_uninstall_confirmation_and_defaults(self):
        self.bot.handle_update(message("/install vless"))
        self.assertEqual(self.runner.calls, [])
        self.bot.handle_update(callback("do:install:vless"))
        self.assertEqual(self.runner.calls[-1],
                         ["vless", "install", "--auto", "--yes"])
        self.bot.handle_update(message("/uninstall vless"))
        self.bot.handle_update(callback("do:uninstall:vless"))
        self.assertEqual(self.runner.calls[-1],
                         ["vless", "uninstall", "--yes"])

    def test_unknown_command_shows_help(self):
        self.bot.handle_update(message("/frobnicate"))
        self.assertIn("/add", self.api.messages[-1][1])
        self.assertEqual(self.runner.calls, [])

    def test_runner_uses_argv_no_shell(self):
        runner = bot_module.BundleRunner("/nonexistent/vpnbox.sh")
        ok, _ = runner.run(["status; rm -rf /"])
        self.assertFalse(ok)  # bundle missing -> error, no shell ran


if __name__ == "__main__":
    unittest.main()
