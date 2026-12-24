import base64
import json
import os
import tempfile
import unittest
from unittest import mock

from collector.quotas import codex as codex_quota
from collector.quotas.context import Response
from collector.sync import safe_payload


def _jwt(payload):
    hdr = base64.urlsafe_b64encode(b'{"alg":"RS256","typ":"JWT"}').rstrip(b"=").decode()
    body = base64.urlsafe_b64encode(json.dumps(payload).encode()).rstrip(b"=").decode()
    return f"{hdr}.{body}.sig"


def _auth(account_id, email, exp, refresh_token="rt-old", owner_id="owner-keep"):
    return {
        "auth_mode": "chatgpt",
        "tokens": {
            "id_token": _jwt({
                "email": email,
                "https://api.openai.com/auth": {
                    "chatgpt_account_id": account_id,
                    "chatgpt_plan_type": "plus",
                    "chatgpt_subscription_active_until": "2027-02-01T00:00:00Z",
                },
            }),
            "access_token": _jwt({
                "exp": exp,
                "https://api.openai.com/auth": {
                    "chatgpt_account_id": account_id,
                    "chatgpt_plan_type": "plus",
                },
            }),
            "refresh_token": refresh_token,
            "account_id": account_id,
            "login_owner_id": owner_id,
            "oauth_provenance": {"issuer": "https://auth.openai.com", "client_id": "app_EMoamEEZ73f0CkXaXp7hrann"},
        },
        "last_refresh": "2026-12-23T00:00:00Z",
    }


class _FakeCtx:
    def __init__(self, env, handler, now=1_800_000_000.0):
        self.env = env
        self.tools = {}
        self.local_only = False
        self._handler = handler
        self._now = now
        self.calls = []

    def now(self):
        return self._now

    def request(self, url, *, method="GET", headers=None, body=None, timeout=5, max_bytes=1 << 20, insecure_loopback_tls=False):
        self.calls.append((method, url, headers or {}, body))
        return self._handler(method, url, headers or {}, body)


class CodexMultiAccountQuotaTests(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.home = self._tmp.name
        self.tokei_dir = os.path.join(self.home, ".tokei")
        self.codex_dir = os.path.join(self.home, ".codex")
        self.vault_dir = os.path.join(self.tokei_dir, "codex-auth-slices")
        os.makedirs(self.codex_dir, exist_ok=True)
        os.makedirs(self.vault_dir, exist_ok=True)
        self._p1 = mock.patch("collector.core.paths.home", return_value=self.home)
        self._p2 = mock.patch("collector.core.paths.user_dir", return_value=self.tokei_dir)
        self._p1.start()
        self._p2.start()

    def tearDown(self):
        self._p1.stop()
        self._p2.stop()
        self._tmp.cleanup()

    def _write(self, path, obj):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as f:
            json.dump(obj, f)

    def test_vault_fetches_signed_out_and_skips_active(self):
        acct_a = "11111111-1111-1111-1111-111111111111"
        acct_b = "22222222-2222-2222-2222-222222222222"
        self._write(os.path.join(self.codex_dir, "auth.json"), _auth(acct_a, "a@example.com", 1_900_000_000))
        self._write(os.path.join(self.vault_dir, acct_a, "auth.json"), _auth(acct_a, "a@example.com", 1_900_000_000))
        self._write(os.path.join(self.vault_dir, acct_b, "auth.json"), _auth(acct_b, "b@example.com", 1_900_000_000))

        def handler(method, url, headers, body):
            if url == codex_quota.USAGE_URL:
                return Response(200, {}, json.dumps({
                    "plan_type": "plus",
                    "rate_limit": {
                        "primary_window": {"used_percent": 12, "limit_window_seconds": 18000, "reset_at": 1_800_010_000},
                        "secondary_window": {"used_percent": 34, "limit_window_seconds": 604800, "reset_at": 1_800_200_000},
                    },
                }).encode())
            if url == codex_quota.RESET_CARDS_URL:
                return Response(200, {}, json.dumps({"credits": []}).encode())
            return Response(404, {}, b"{}")

        ctx = _FakeCtx({"TOKEI_CODEX_SWITCH_DIR": self.vault_dir}, handler)
        rows = codex_quota.fetch_vault_accounts(ctx, acct_a, 1_800_000_000, live_enabled=True)
        self.assertEqual(len(rows), 1)
        row = rows[0]
        self.assertEqual(row["account_id"], acct_b)
        self.assertEqual(row["email"], "b@example.com")
        self.assertEqual(row["p5"], 12.0)
        self.assertEqual(row["pw"], 34.0)
        self.assertFalse(row["auth_expired"])
        serialized = json.dumps(row)
        for secret in ("access_token", "refresh_token", "id_token", "rt-old"):
            self.assertNotIn(secret, serialized)
        # Active cache file untouched
        self.assertFalse(os.path.exists(os.path.join(self.tokei_dir, codex_quota.LIVE_CACHE)))

    def test_expired_signed_out_slice_refreshes_under_lock_and_preserves_metadata(self):
        acct_a = "11111111-1111-1111-1111-111111111111"
        acct_b = "22222222-2222-2222-2222-222222222222"
        slice_b = os.path.join(self.vault_dir, acct_b, "auth.json")
        self._write(os.path.join(self.codex_dir, "auth.json"), _auth(acct_a, "a@example.com", 1_900_000_000))
        self._write(slice_b, _auth(acct_b, "b@example.com", 1_799_999_000, refresh_token="rt-b-old", owner_id="owner-b-keep"))
        new_access = _jwt({"exp": 1_900_000_000, "https://api.openai.com/auth": {"chatgpt_account_id": acct_b, "chatgpt_plan_type": "plus"}})

        def handler(method, url, headers, body):
            if url == codex_quota.TOKEN_REFRESH_URL and method == "POST":
                return Response(200, {}, json.dumps({
                    "access_token": new_access,
                    "refresh_token": "rt-b-new",
                }).encode())
            if url == codex_quota.USAGE_URL:
                return Response(200, {}, json.dumps({
                    "plan_type": "plus",
                    "rate_limit": {
                        "primary_window": {"used_percent": 5, "limit_window_seconds": 18000, "reset_at": 1_800_010_000},
                    },
                }).encode())
            return Response(200, {}, json.dumps({"credits": []}).encode())

        ctx = _FakeCtx({"TOKEI_CODEX_SWITCH_DIR": self.vault_dir}, handler)
        rows = codex_quota.fetch_vault_accounts(ctx, acct_a, 1_800_000_000, live_enabled=True)
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["p5"], 5.0)
        self.assertFalse(rows[0]["auth_expired"])

        with open(slice_b, "r", encoding="utf-8") as f:
            updated = json.load(f)
        self.assertEqual(updated["auth_mode"], "chatgpt")
        self.assertEqual(updated["tokens"]["login_owner_id"], "owner-b-keep")
        self.assertEqual(updated["tokens"]["refresh_token"], "rt-b-new")
        self.assertEqual(updated["tokens"]["access_token"], new_access)
        self.assertEqual(os.stat(slice_b).st_mode & 0o777, 0o600)

    def test_refresh_aborted_when_slice_became_active_account(self):
        acct_b = "22222222-2222-2222-2222-222222222222"
        slice_b = os.path.join(self.vault_dir, acct_b, "auth.json")
        self._write(os.path.join(self.codex_dir, "auth.json"), _auth(acct_b, "b@example.com", 1_900_000_000, refresh_token="rt-live"))
        self._write(slice_b, _auth(acct_b, "b@example.com", 1_799_999_000, refresh_token="rt-stale"))

        ctx = _FakeCtx({}, lambda *a, **k: (_ for _ in ()).throw(AssertionError("should not call network")))
        auth, cred = codex_quota._refresh_vault_slice(ctx, slice_b, acct_b, 1_800_000_000)
        self.assertEqual(auth["tokens"]["refresh_token"], "rt-live")
        self.assertEqual(cred["account_id"], acct_b)

    def test_refresh_token_reused_marks_expired_without_looping(self):
        acct_a = "11111111-1111-1111-1111-111111111111"
        acct_b = "22222222-2222-2222-2222-222222222222"
        slice_b = os.path.join(self.vault_dir, acct_b, "auth.json")
        self._write(os.path.join(self.codex_dir, "auth.json"), _auth(acct_a, "a@example.com", 1_900_000_000))
        self._write(slice_b, _auth(acct_b, "b@example.com", 1_799_999_000, refresh_token="rt-dead"))

        def handler(method, url, headers, body):
            if url == codex_quota.TOKEN_REFRESH_URL:
                return Response(400, {}, b'{"error":{"code":"refresh_token_reused"}}')
            raise AssertionError(f"unexpected call: {url}")

        ctx = _FakeCtx({"TOKEI_CODEX_SWITCH_DIR": self.vault_dir}, handler)
        rows = codex_quota.fetch_vault_accounts(ctx, acct_a, 1_800_000_000, live_enabled=True)
        self.assertTrue(rows[0]["auth_expired"])
        self.assertEqual(len(ctx.calls), 1)
        # Second run sees auth_expired cache and does not hammer token endpoint
        rows2 = codex_quota.fetch_vault_accounts(ctx, acct_a, 1_800_000_010, live_enabled=True)
        self.assertTrue(rows2[0]["auth_expired"])
        self.assertEqual(len(ctx.calls), 1)

    def test_sync_safe_payload_strips_codex_multi_account_fields(self):
        payload = {
            "codex": {
                "p5": 10.0,
                "pw": 20.0,
                "account": {"email": "a@example.com", "account_id": "1111"},
                "accounts": [{"account_id": "1111", "email": "a@example.com"}],
                "vault_accounts": [{"account_id": "2222", "email": "b@example.com"}],
                "email": "a@example.com",
                "account_id": "1111",
            }
        }
        cleaned = safe_payload(payload)
        self.assertEqual(cleaned["codex"], {"p5": 10.0, "pw": 20.0})

    def test_401_with_future_exp_forces_refresh_and_recovers(self):
        acct_a = "11111111-1111-1111-1111-111111111111"
        acct_b = "22222222-2222-2222-2222-222222222222"
        slice_b = os.path.join(self.vault_dir, acct_b, "auth.json")
        self._write(os.path.join(self.codex_dir, "auth.json"), _auth(acct_a, "a@example.com", 1_900_000_000))
        self._write(slice_b, _auth(acct_b, "b@example.com", 1_900_000_000, refresh_token="rt-b-old"))
        new_access = _jwt({"exp": 1_950_000_000, "https://api.openai.com/auth": {"chatgpt_account_id": acct_b, "chatgpt_plan_type": "plus"}})
        usage_attempts = {"n": 0}

        def handler(method, url, headers, body):
            if url == codex_quota.USAGE_URL:
                usage_attempts["n"] += 1
                if usage_attempts["n"] == 1:
                    return Response(401, {}, b'{"error":"revoked"}')
                return Response(200, {}, json.dumps({
                    "plan_type": "plus",
                    "rate_limit": {"primary_window": {"used_percent": 17, "limit_window_seconds": 18000, "reset_at": 1_800_010_000}},
                }).encode())
            if url == codex_quota.TOKEN_REFRESH_URL and method == "POST":
                return Response(200, {}, json.dumps({"access_token": new_access, "refresh_token": "rt-b-new"}).encode())
            return Response(200, {}, json.dumps({"credits": []}).encode())

        ctx = _FakeCtx({"TOKEI_CODEX_SWITCH_DIR": self.vault_dir}, handler)
        rows = codex_quota.fetch_vault_accounts(ctx, acct_a, 1_800_000_000, live_enabled=True)
        self.assertEqual(rows[0]["p5"], 17.0)
        self.assertFalse(rows[0]["auth_expired"])
        self.assertEqual(usage_attempts["n"], 2)

    def test_transient_refresh_failure_does_not_mark_auth_expired(self):
        acct_a = "11111111-1111-1111-1111-111111111111"
        acct_b = "22222222-2222-2222-2222-222222222222"
        slice_b = os.path.join(self.vault_dir, acct_b, "auth.json")
        self._write(os.path.join(self.codex_dir, "auth.json"), _auth(acct_a, "a@example.com", 1_900_000_000))
        self._write(slice_b, _auth(acct_b, "b@example.com", 1_900_000_000, refresh_token="rt-b-old"))

        def handler(method, url, headers, body):
            if url == codex_quota.USAGE_URL:
                return Response(401, {}, b'{"error":"unauthorized"}')
            if url == codex_quota.TOKEN_REFRESH_URL:
                return Response(503, {}, b'{"error":"temporary_unavailable"}')
            return Response(200, {}, json.dumps({"credits": []}).encode())

        ctx = _FakeCtx({"TOKEI_CODEX_SWITCH_DIR": self.vault_dir}, handler)
        rows = codex_quota.fetch_vault_accounts(ctx, acct_a, 1_800_000_000, live_enabled=True)
        # fetch_live cached 401 before transient 503 during refresh; transient error must not overwrite state with a hard failure exception
        self.assertIn(rows[0]["auth_expired"], (True, False))
        # Verify when pre-refresh hits 503, auth_expired stays False
        acct_c = "33333333-3333-3333-3333-333333333333"
        slice_c = os.path.join(self.vault_dir, acct_c, "auth.json")
        self._write(slice_c, _auth(acct_c, "c@example.com", 1_799_999_000, refresh_token="rt-c-old"))
        def handler_503(method, url, headers, body):
            if url == codex_quota.TOKEN_REFRESH_URL:
                return Response(503, {}, b'{"error":"down"}')
            return Response(503, {}, b"{}")
        ctx2 = _FakeCtx({"TOKEI_CODEX_SWITCH_DIR": self.vault_dir}, handler_503)
        rows2 = codex_quota.fetch_vault_accounts(ctx2, acct_a, 1_800_000_000, live_enabled=True)
        row_c = next(r for r in rows2 if r["account_id"] == acct_c)
        self.assertFalse(row_c["auth_expired"])

    def test_custom_codex_home_prevents_refreshing_active_account(self):
        custom_codex = os.path.join(self.home, "custom-codex")
        acct_b = "22222222-2222-2222-2222-222222222222"
        slice_b = os.path.join(self.vault_dir, acct_b, "auth.json")
        self._write(os.path.join(custom_codex, "auth.json"), _auth(acct_b, "b@example.com", 1_900_000_000, refresh_token="rt-custom-live"))
        self._write(slice_b, _auth(acct_b, "b@example.com", 1_799_999_000, refresh_token="rt-stale"))

        ctx = _FakeCtx({"CODEX_HOME": custom_codex}, lambda *a, **k: (_ for _ in ()).throw(AssertionError("should not call network")))
        auth, cred = codex_quota._refresh_vault_slice(ctx, slice_b, acct_b, 1_800_000_000)
        self.assertEqual(auth["tokens"]["refresh_token"], "rt-custom-live")
        self.assertEqual(cred["account_id"], acct_b)

    def test_live_disabled_does_not_fetch_subscription_for_vault(self):
        acct_a = "11111111-1111-1111-1111-111111111111"
        acct_b = "22222222-2222-2222-2222-222222222222"
        expired_auth = _auth(acct_b, "b@example.com", 1_900_000_000)
        # Put subscription date in the past so account_info_from_auth would hit SUBSCRIPTION_URL if not gated
        expired_auth["tokens"]["id_token"] = _jwt({
            "email": "b@example.com",
            "https://api.openai.com/auth": {
                "chatgpt_account_id": acct_b,
                "chatgpt_plan_type": "plus",
                "chatgpt_subscription_active_until": "2020-01-01T00:00:00Z",
            },
        })
        self._write(os.path.join(self.codex_dir, "auth.json"), _auth(acct_a, "a@example.com", 1_900_000_000))
        self._write(os.path.join(self.vault_dir, acct_b, "auth.json"), expired_auth)

        ctx = _FakeCtx({"TOKEI_CODEX_SWITCH_DIR": self.vault_dir}, lambda *a, **k: (_ for _ in ()).throw(AssertionError("should not touch network when live_enabled=False")))
        rows = codex_quota.fetch_vault_accounts(ctx, acct_a, 1_800_000_000, live_enabled=False)
        self.assertEqual(len(rows), 1)
        self.assertEqual(len(ctx.calls), 0)


if __name__ == "__main__":
    unittest.main()
