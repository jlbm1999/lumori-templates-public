# lumori-templates

[![Security checks](https://github.com/jlbm1999/lumori-templates-public/actions/workflows/security-checks.yaml/badge.svg)](https://github.com/jlbm1999/lumori-templates-public/actions/workflows/security-checks.yaml)

AWS infrastructure for lumori.es. It deploys a static website with a contact form on S3 + CloudFront + Lambda + SES.

> [!NOTE]
> This is the public, sanitized copy of the latest version of a private repository, which will not be published. Account-specific values (such as the ACM certificate ID) have been replaced with placeholders, and the lumori.es site is no longer online. The original website is not included: `site/` holds a minimal placeholder page.

## Architecture

![Lumori AWS architecture](docs/img/aws-architecture.png)

| Stack | File | Region | Description |
|---|---|---|---|
| 1/3 | `01-waf-global.yaml` | us-east-1 | WAF WebACL for CloudFront (prod only) |
| 2/3 | `02-contact-api.yaml` | eu-west-1 | Lambda + API Gateway HTTP API |
| 3/3 | `03-hosting.yaml` | eu-west-1 | S3 + CloudFront |

## Structure

```
cloudformation/
  01-waf-global.yaml       # WAF — prod only
  02-contact-api.yaml      # Lambda + APIGW
  03-hosting.yaml          # S3 + CloudFront
src/
  bash/
    deploy.sh              # Deploys the whole infrastructure
    sync.sh                # Uploads only the website files (deploy.sh --website-only)
    destroy.sh             # Deletes all stg resources
  lambda/
    contact-form-lambda.py # Contact form handler
site/                      # Placeholder website (replace it, or set WEB_DIR)
```

## Prerequisites

- AWS CLI configured with sufficient permissions
- `zip` installed
- SES identity verified in `eu-west-1`:
  ```bash
  aws ses verify-email-identity --email-address contact@example.com --region eu-west-1
  ```
- SSM parameter holding the hCaptcha secret, at `/lumori/<env>/hcaptcha-secret`. In stg the script creates a placeholder automatically (captcha disabled); prod requires the real value:
  ```bash
  aws ssm put-parameter --name /lumori/prod/hcaptcha-secret --value "SECRET" --type SecureString --region eu-west-1
  ```
- `openssl`, used once per environment to generate the origin verification secret (`/lumori/<env>/origin-verify-secret`).
- The website files. `deploy.sh` uploads `site/` by default; to deploy another folder:
  ```bash
  WEB_DIR=/path/to/website ./deploy.sh stg
  ```

## Usage

```bash
cd src/bash

# Deploy staging (no WAF, no custom domain)
./deploy.sh stg

# Upload only the website files (without redeploying the infrastructure)
./sync.sh stg

# Delete all stg resources
./destroy.sh stg

# Deploy production (requires DOMAIN_NAME and ACM_CERT_ID in deploy.sh)
./deploy.sh prod

# Redeploy prod skipping the WAF (already deployed)
./deploy.sh prod --skip-waf

# Upload only the website to prod
./deploy.sh prod --website-only
```

## Production configuration

Before the first production deploy, edit `src/bash/deploy.sh`:

```bash
DOMAIN_NAME="lumori.es"
ACM_CERT_ID="<YOUR_ACM_CERTIFICATE_ID>"   # certificate in us-east-1; the ARN is built with the current account ID
```

Both values only apply to prod: stg always uses the `*.cloudfront.net` domain. Also set `SES_FROM` and `SES_TO` to your verified SES addresses.

## Environments

| | stg | prod |
|---|---|---|
| WAF | No | Yes |
| Domain | `*.cloudfront.net` | `lumori.es` |
| hCaptcha | Disabled (SSM placeholder) | Enabled, fails closed (`REQUIRE_CAPTCHA=true`) |
| S3 DeletionPolicy | Delete | Retain |
| Log retention | 14 days | 90 days |
| Estimated cost | ~$0 | ~$9–10/month |

## Security notes

- **Origin verification.** CloudFront adds an `X-Origin-Verify` header to `/contact` requests. Its value is a random secret stored in SSM, and the Lambda rejects any request without it (403). Calling the `execute-api` endpoint directly therefore cannot bypass the WAF or the security headers.
  - Known limitations: the secret is static (no automatic rotation), and since it is a `NoEcho` CloudFormation parameter it is stored in the CloudFront distribution configuration. To rotate it, change the value in SSM and run `deploy.sh` again (the Lambda code update recycles its execution environments).
- **Captcha fails closed in prod.** If the hCaptcha secret cannot be read from SSM, or is still the stg placeholder, the Lambda rejects the request instead of skipping verification.
- **Least-privilege IAM.** The Lambda can only call `ses:SendEmail` for the sender's identity, and `ssm:GetParameter` for its two parameters. While the account is in the SES sandbox, SES also checks recipient identities, so the policy assumes production SES access.
- **CI.** Every push and PR runs gitleaks, cfn-lint, Checkov (pinned to a commit SHA), Bandit and ShellCheck. The Checkov checks skipped on purpose are justified in [`cloudformation/.checkov.yaml`](cloudformation/.checkov.yaml).
