"""Load upstream routes unchanged and bind their Waitress server to loopback."""

import runpy

import waitress


module = runpy.run_path("/app/allure-docker-api/app.py", run_name="allure_backend")
waitress.serve(module["app"], host="127.0.0.1", port=5050, threads=7, url_scheme="https")
