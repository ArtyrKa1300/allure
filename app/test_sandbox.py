import unittest

from sandbox.runtime import settings_from_env


class SettingsTests(unittest.TestCase):
    def env(self, **overrides):
        return {
            "PORT": "8080", "ALLURE_ORIGIN": "https://reports.example.com",
            "ALLURE_BASIC_AUTH_USER": "allure", "ALLURE_BASIC_AUTH_PASSWORD": "dummy-local-password",
        } | overrides

    def test_valid_settings(self):
        result = settings_from_env(self.env(ALLURE_ORIGIN="https://reports.example.com/"))
        self.assertEqual(result["origin"], "https://reports.example.com")
        self.assertEqual(result["port"], 8080)

    def test_rejects_missing_credentials(self):
        for key in ("ALLURE_BASIC_AUTH_USER", "ALLURE_BASIC_AUTH_PASSWORD"):
            with self.subTest(key=key), self.assertRaises(ValueError):
                settings_from_env(self.env(**{key: ""}))

    def test_rejects_non_https_or_non_origin_urls(self):
        for origin in ("http://reports.example.com", "https://user:pass@example.com", "https://example.com/path",
                       "https://example.com?query", "https://example.com#fragment", "https://example.com\nheader",
                       "https://example.com:invalid", "https://example.com:0"):
            with self.subTest(origin=origin), self.assertRaises(ValueError):
                settings_from_env(self.env(ALLURE_ORIGIN=origin))

    def test_rejects_invalid_ports(self):
        for port in ("0", "65536", "abc", "5050"):
            with self.subTest(port=port), self.assertRaises(ValueError):
                settings_from_env(self.env(PORT=port))

    def test_rejects_auth_file_injection(self):
        for username in ("bad:name", "line\nbreak", "", "a" * 65):
            with self.subTest(username=username), self.assertRaises(ValueError):
                settings_from_env(self.env(ALLURE_BASIC_AUTH_USER=username))
        with self.assertRaises(ValueError):
            settings_from_env(self.env(ALLURE_BASIC_AUTH_PASSWORD="line\nbreak"))


if __name__ == "__main__":
    unittest.main()
