import hmac
import json
import logging
import os
import re
import time
import urllib.error
import urllib.request
import urllib.parse
import boto3
from botocore.exceptions import ClientError

logger = logging.getLogger()
logger.setLevel(logging.INFO)

ses = boto3.client("ses", region_name=os.environ["SES_REGION"])
ssm = boto3.client("ssm")

STG_CAPTCHA_PLACEHOLDER = "placeholder-stg"

# When true (prod), a missing or placeholder hCaptcha secret rejects the request
# instead of skipping verification: the captcha fails closed.
REQUIRE_CAPTCHA = os.environ.get("REQUIRE_CAPTCHA", "true").lower() == "true"


def _load_ssm_secret(env_var: str) -> str:
    path = os.environ.get(env_var, "")
    if not path:
        return ""
    try:
        return ssm.get_parameter(Name=path, WithDecryption=True)["Parameter"]["Value"]
    except Exception as exc:
        logger.error("Could not load secret from SSM (%s): %s", env_var, exc)
        return ""


HCAPTCHA_SECRET = _load_ssm_secret("HCAPTCHA_SECRET_SSM_PATH")

# Shared secret that CloudFront adds as the X-Origin-Verify header. Requests that
# reach API Gateway directly (bypassing CloudFront, its WAF and its security
# headers) do not carry it and are rejected.
ORIGIN_VERIFY_SECRET = _load_ssm_secret("ORIGIN_VERIFY_SSM_PATH")

EMAIL_REGEX = re.compile(r"^[a-zA-Z0-9._%+\-]+@[a-zA-Z0-9.\-]+\.[a-zA-Z]{2,}$")

CORS_HEADERS = {
    "Access-Control-Allow-Origin": os.environ.get("ALLOWED_ORIGIN", "*"),
    "Access-Control-Allow-Methods": "POST,OPTIONS",
    "Access-Control-Allow-Headers": "Content-Type",
    "Content-Type": "application/json",
}


def respond(status: int, body: dict) -> dict:
    return {"statusCode": status, "headers": CORS_HEADERS, "body": json.dumps(body)}


def is_from_cloudfront(event: dict) -> bool:
    if not ORIGIN_VERIFY_SECRET:
        logger.error("Origin verification secret not configured: rejecting request")
        return False  # Fail closed
    headers = {k.lower(): v for k, v in (event.get("headers") or {}).items()}
    received = headers.get("x-origin-verify", "")
    return hmac.compare_digest(received.encode(), ORIGIN_VERIFY_SECRET.encode())


def verify_hcaptcha(token: str) -> bool:
    secret = HCAPTCHA_SECRET
    if not secret or secret == STG_CAPTCHA_PLACEHOLDER:
        if REQUIRE_CAPTCHA:
            logger.error("hCaptcha secret missing or placeholder while REQUIRE_CAPTCHA is on")
            return False  # Fail closed
        return True  # stg only: captcha intentionally disabled
    data = urllib.parse.urlencode({"secret": secret, "response": token}).encode()
    req = urllib.request.Request("https://hcaptcha.com/siteverify", data=data)
    last_exc = None
    for attempt in range(2):
        try:
            with urllib.request.urlopen(req, timeout=5) as resp:
                result = json.loads(resp.read())
            if not result.get("success"):
                logger.warning("hCaptcha failed: %s", result.get("error-codes"))
            return result.get("success", False)
        except urllib.error.URLError as exc:
            last_exc = exc
            if attempt == 0:
                time.sleep(2)
    logger.error("hCaptcha unreachable after retries: %s", last_exc)
    return False


def lambda_handler(event, context):
    if not is_from_cloudfront(event):
        return respond(403, {"error": "Forbidden"})

    if event.get("requestContext", {}).get("http", {}).get("method") == "OPTIONS":
        return respond(200, {})

    try:
        body = json.loads(event.get("body") or "{}")
    except (json.JSONDecodeError, ValueError):
        return respond(400, {"error": "Invalid JSON"})

    # Honeypot — bots fill hidden fields, humans don't
    if body.get("website", "").strip():
        source_ip = event.get("requestContext", {}).get("http", {}).get("sourceIp", "unknown")
        logger.warning("Honeypot triggered from %s", source_ip)
        return respond(200, {"message": "ok"})

    name = body.get("name", "").strip()
    email = body.get("email", "").strip()
    message = body.get("message", "").strip()
    captcha_token = body.get("captchaToken", "")

    # Server-side validation
    if not name or len(name) < 2 or len(name) > 100:
        return respond(400, {"error": "Invalid name"})
    if not email or not EMAIL_REGEX.match(email) or len(email) > 254:
        return respond(400, {"error": "Invalid email"})
    if not message or len(message) < 10 or len(message) > 2000:
        return respond(400, {"error": "Invalid message"})

    if not verify_hcaptcha(captcha_token):
        return respond(400, {"error": "CAPTCHA verification failed"})

    ses_from = os.environ["SES_FROM"]
    ses_to = os.environ["SES_TO"]

    # Send both emails and collect any errors — report failure only if either fails.
    # This avoids duplicates: if the owner notification fails we don't send the user
    # confirmation either, so the user retries and we get a clean second attempt.
    errors = []

    try:
        ses.send_email(
            Source=f"Lumori <{ses_from}>",
            Destination={"ToAddresses": [ses_to]},
            Message={
                "Subject": {"Data": f"[Lumori] New contact from {name}"},
                "Body": {
                    "Text": {
                        "Data": (
                            f"Name: {name}\n"
                            f"Email: {email}\n\n"
                            f"Message:\n{message}"
                        )
                    }
                },
            },
        )
    except ClientError as exc:
        logger.error("SES error (owner notification): %s", exc.response["Error"])
        errors.append("owner")

    if not errors:
        try:
            ses.send_email(
                Source=f"Lumori <{ses_from}>",
                Destination={"ToAddresses": [email]},
                Message={
                    "Subject": {"Data": "Thank you for contacting Lumori"},
                    "Body": {
                        "Text": {
                            "Data": (
                                f"Hi {name},\n\n"
                                "We have received your message and will get back to you as soon as possible.\n\n"
                                "Best regards,\nThe Lumori team"
                            )
                        }
                    },
                },
            )
        except ClientError as exc:
            logger.error("SES error (user confirmation): %s", exc.response["Error"])
            errors.append("confirmation")

    if errors:
        return respond(500, {"error": "The message could not be sent. Please try again."})

    return respond(200, {"message": "Message sent successfully"})
