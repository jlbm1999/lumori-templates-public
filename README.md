# lumori-templates

AWS infrastructure for lumori.es. It deploys a static website with a contact form on S3 + CloudFront + Lambda + SES.

> [!NOTE]
> This is the public, sanitized copy of a private repository. Account-specific values (such as the ACM certificate ID) have been replaced with placeholders, and the lumori.es site is no longer online.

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
    sync.sh                # Uploads only the website files to S3
    destroy.sh             # Deletes all stg resources
  lambda/
    contact-form-lambda.py # Contact form handler
```

## Prerequisites

- AWS CLI configured with sufficient permissions
- `zip` installed
- SES identity verified in `eu-west-1`:
  ```bash
  aws ses verify-email-identity --email-address contact@example.com --region eu-west-1
  ```
- SSM parameter holding the hCaptcha secret (the script creates a placeholder automatically in stg):
  ```bash
  aws ssm put-parameter --name /route/hcaptcha-secret --value "SECRET" --type SecureString --region eu-west-1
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

## Environments

| | stg | prod |
|---|---|---|
| WAF | No | Yes |
| Domain | `*.cloudfront.net` | `lumori.es` |
| hCaptcha | Disabled (SSM placeholder) | Enabled |
| S3 DeletionPolicy | Delete | Retain |
| Log retention | 14 days | 90 days |
| Estimated cost | ~$0 | ~$9–10/month |
