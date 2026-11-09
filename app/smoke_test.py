"""Exercise the local HTTPS deployment; only writes uniquely named smoke projects."""

import base64
from html.parser import HTMLParser
import json
import os
from pathlib import Path
import ssl
import time
import unittest
import urllib.error
import urllib.parse
import urllib.request
import uuid


ROOT = Path(__file__).resolve().parent


class UIAssets(HTMLParser):
    def __init__(self):
        super().__init__()
        self.base = None
        self.scripts = []

    def handle_starttag(self, tag, attributes):
        attributes = dict(attributes)
        if tag == "base":
            self.base = attributes.get("href")
        if tag == "script" and attributes.get("src"):
            self.scripts.append(attributes["src"])


class AllureSmokeTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        settings_file = Path(os.environ.get("SMOKE_SETTINGS_FILE", ROOT.parent / ".env"))
        settings = dict(
            line.split("=", 1)
            for line in settings_file.read_text().splitlines()
            if "=" in line and not line.startswith("#")
        )
        cls.origin = os.environ.get("SMOKE_ORIGIN", settings["ALLURE_ORIGIN"])
        cls.auth = "Basic " + base64.b64encode(
            (settings["ALLURE_BASIC_AUTH_USER"] + ":" + settings["ALLURE_BASIC_AUTH_PASSWORD"]).encode()
        ).decode()
        local = urllib.parse.urlsplit(cls.origin).hostname in ("localhost", "127.0.0.1")
        cls.context = ssl.create_default_context(cafile=str(ROOT / "data/tls/cert.pem") if local else None)

    def request(self, path, body=None, content_type=None, auth=True):
        headers = {"Authorization": self.auth} if auth else {}
        if content_type:
            headers["Content-Type"] = content_type
        request = urllib.request.Request(self.origin + path, data=body, headers=headers)
        with urllib.request.urlopen(request, context=self.context, timeout=180) as response:
            return response.read(), response.headers

    def api(self, endpoint, project=None, **params):
        if project:
            params["project_id"] = project
        path = "/allure-docker-service/" + endpoint
        if params:
            path += "?" + urllib.parse.urlencode(params)
        body, _ = self.request(path)
        return json.loads(body)

    def upload(self, project, files):
        boundary = "smoke-" + uuid.uuid4().hex
        body = bytearray()
        for name, content in files.items():
            body.extend((f"--{boundary}\r\nContent-Disposition: form-data; name=\"files[]\"; "
                         f"filename=\"{name}\"\r\nContent-Type: application/octet-stream\r\n\r\n").encode())
            body.extend(content)
            body.extend(b"\r\n")
        body.extend(f"--{boundary}--\r\n".encode())
        path = "/allure-docker-service/send-results?" + urllib.parse.urlencode({
            "project_id": project, "force_project_creation": "true",
        })
        self.request(path, bytes(body), "multipart/form-data; boundary=" + boundary)

    def assert_protected(self, path):
        with self.assertRaises(urllib.error.HTTPError) as error:
            self.request(path, auth=False)
        self.assertEqual(error.exception.code, 401)
        self.assertIn("Basic", error.exception.headers["WWW-Authenticate"])

    def test_local_service(self):
        api_path = "/allure-docker-service/"
        ui_path = "/allure-docker-service-ui/"
        for path in (api_path + "version", ui_path, ui_path + "config"):
            self.assert_protected(path)
        good_auth = self.auth
        self.auth = "Basic " + base64.b64encode(b"invalid:invalid").decode()
        try:
            with self.assertRaises(urllib.error.HTTPError) as error:
                self.request(api_path + "version")
            self.assertEqual(error.exception.code, 401)
        finally:
            self.auth = good_auth

        version = self.api("version")["data"]["version"]
        self.assertTrue(version.startswith("2."), version)
        print("Allure version:", version)
        html, _ = self.request(ui_path)
        self.assertIn(b"<html", html.lower())
        assets = UIAssets()
        assets.feed(html.decode())
        self.assertIsNotNone(assets.base)
        self.assertTrue(assets.scripts)
        base_url = urllib.parse.urljoin(self.origin + ui_path, assets.base)
        for source in assets.scripts:
            url = urllib.parse.urljoin(base_url, source)
            self.assertTrue(url.startswith(self.origin + "/"), url)
            script, headers = self.request(url.removeprefix(self.origin))
            self.assertIn("javascript", headers["Content-Type"], url)
            self.assertNotIn(b"<html", script[:100].lower(), url)
        config = json.loads(self.request(ui_path + "config")[0])["data"]
        self.assertIn(self.origin, json.dumps(config))
        self.assertNotIn("http://", json.dumps(config))
        static_config = json.loads(self.request(ui_path + "config.json")[0])
        self.assertTrue(static_config["version"])
        self.assertEqual(static_config["full_allure_docker_api_url"], self.origin + api_path.rstrip("/"))
        print("UI serves HTML and uses the HTTPS public origin")

        prefix = "smoke-" + uuid.uuid4().hex[:12]
        api_project, ui_project = prefix + "-api", prefix + "-web-ui"
        previous_reports = []
        # PNG plus enough payload to exceed Nginx's default 1 MiB upload limit.
        attachment = base64.b64decode(
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII="
        )
        large_attachment = b"attachment data\n" * 100000
        for run in (1, 2):
            if run == 2:
                self.api("clean-results", api_project)
                for report in previous_reports:
                    self.request(report)
            result = {
                "uuid": uuid.uuid4().hex, "historyId": "stable-api-case", "name": "API smoke case",
                "fullName": "smoke.api.case", "status": "passed", "stage": "finished",
                "start": int(time.time() * 1000), "stop": int(time.time() * 1000) + 10,
                "attachments": [{"name": "Screenshot", "source": "screenshot.png", "type": "image/png"},
                                {"name": "Large log", "source": "large-log.txt", "type": "text/plain"}],
            }
            self.upload(api_project, {
                "case-result.json": json.dumps(result).encode(),
                "screenshot.png": attachment, "large-log.txt": large_attachment,
            })
            # A separate multipart batch proves the endpoint appends to the current results.
            self.upload(api_project, {"environment.properties": b"suite=api\n"})
            report_url = self.api("generate-report", api_project, execution_name=f"Local API run {run}")["data"]["report_url"]
            self.assertTrue(report_url.startswith(self.origin + api_path), report_url)
            report_path = report_url.removeprefix(self.origin)
            previous_reports.append(report_path)
            self.request(report_path)
            self.assert_protected(report_path)
            self.assert_protected(report_path.replace("index.html", "widgets/summary.json"))
            summary = json.loads(self.request(report_path.replace("index.html", "widgets/summary.json"))[0])
            self.assertEqual(summary["statistic"]["total"], 1)
            cases = json.loads(self.request(report_path.replace("index.html", "data/suites.json"))[0])
            case_uid = cases["children"][0]["uid"]
            case = json.loads(self.request(report_path.replace("index.html", f"data/test-cases/{case_uid}.json"))[0])
            attachments = case["testStage"]["attachments"]
            self.assertEqual(len(attachments), 2)
            for item in attachments:
                stored = self.request(report_path.replace("index.html", "data/attachments/" + item["source"]))[0]
                self.assertIn(stored, (attachment, large_attachment))
            trend = json.loads(self.request(report_path.replace("index.html", "history/history-trend.json"))[0])
            self.assertEqual(len(trend), run)
            print(f"API report {run}: {report_url}; attachments and history OK")

        self.upload(ui_project, {"ui-result.json": json.dumps({
            "uuid": uuid.uuid4().hex, "historyId": "ui-case", "name": "UI smoke case",
            "status": "failed", "stage": "finished",
        }).encode()})
        ui_url = self.api("generate-report", ui_project)["data"]["report_url"]
        ui_report = ui_url.removeprefix(self.origin)
        ui_summary = json.loads(self.request(ui_report.replace("index.html", "widgets/summary.json"))[0])
        self.assertEqual(ui_summary["statistic"]["total"], 1)
        self.assertEqual(ui_summary["statistic"]["failed"], 1)
        self.api("clean-results", api_project)
        for report in previous_reports + [ui_report]:
            self.request(report)
        print("Separate API/UI projects and archived reports after clean-results OK")
        print("Smoke projects retained for browser review:", api_project, ui_project)


if __name__ == "__main__":
    unittest.main(verbosity=2)
