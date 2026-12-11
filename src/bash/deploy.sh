#!/bin/bash
# deploy.sh — Deploy Lumori infrastructure to AWS
#
# Usage:
#   ./deploy.sh [stg|prod]           # Deploy all stacks in order
#   ./deploy.sh prod --skip-waf      # Skip WAF re-deploy (prod only, already deployed)
#   ./deploy.sh prod --website-only  # Only sync S3 + invalidate CloudFront cache
#
# Deploy order:
#   stg:  02-contact-api → 03-hosting  (no WAF — saves ~$6/month during testing)
#   prod: 01-waf-global → 02-contact-api → 03-hosting
#
# Prerequisites:
#   - AWS CLI configured with sufficient permissions
#   - zip installed
#   - SES sender email/domain verified in eu-west-1:
#     aws ses verify-email-identity --email-address contact@example.com --region eu-west-1
#   - hCaptcha secret stored in SSM (prod only; stg gets a placeholder automatically):
#     aws ssm put-parameter --name /lumori/prod/hcaptcha-secret --value "SECRET" --type SecureString --region eu-west-1
#   - Website files: ../../site by default, or any folder via WEB_DIR:
#     WEB_DIR=/path/to/website ./deploy.sh stg

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CF_DIR="$SCRIPT_DIR/../../cloudformation"
LAMBDA_DIR="$SCRIPT_DIR/../lambda"
WEB_DIR="${WEB_DIR:-$SCRIPT_DIR/../../site}"   # override with WEB_DIR=/path/to/website

# ── Configuration — edit before first deploy ─────────────────────────────────
ENV="${1:-stg}"
PROJECT="lumori"
REGION="eu-west-1"
REGION_GLOBAL="us-east-1"   # WAF for CloudFront must live in us-east-1
HCAPTCHA_SSM_PATH="/lumori/${ENV}/hcaptcha-secret"
ORIGIN_VERIFY_SSM_PATH="/lumori/${ENV}/origin-verify-secret"

SES_FROM="contact@example.com"
SES_TO="contact@example.com"
# Custom domain and certificate apply to prod only; stg always uses the CloudFront domain.
DOMAIN_NAME="lumori.es"                  # leave empty to use the CloudFront domain in prod too
ACM_CERT_ID="<YOUR_ACM_CERTIFICATE_ID>"  # certificate ID in us-east-1 ACM (placeholder: replace before deploying prod)
if [[ "${ENV}" != "prod" ]]; then
  DOMAIN_NAME=""
  ACM_CERT_ID=""
fi
REQUIRE_CAPTCHA=$([[ "${ENV}" == "prod" ]] && echo true || echo false)

SKIP_WAF=false
WEBSITE_ONLY=false
for arg in "$@"; do
  [[ "$arg" == "--skip-waf" ]]      && SKIP_WAF=true
  [[ "$arg" == "--website-only" ]]  && WEBSITE_ONLY=true
done

# ── Helpers ──────────────────────────────────────────────────────────────────
log()  { echo -e "\n\033[1;36m▶ $*\033[0m"; }
ok()   { echo -e "\033[1;32m✓ $*\033[0m"; }
warn() { echo -e "\033[1;33m⚠ $*\033[0m"; }
die()  { echo -e "\033[1;31m✗ $*\033[0m" >&2; exit 1; }

stack_name() { echo "${ENV}-${PROJECT}-${1}"; }

deploy_stack() {
  local name="$1"
  local template="$2"
  local region="${3:-$REGION}"
  shift 3
  log "Deploying stack: $(stack_name "$name") in $region"
  aws cloudformation deploy \
    --stack-name "$(stack_name "$name")" \
    --template-file "$template" \
    --parameter-overrides \
        Environment="$ENV" \
        ProjectName="$PROJECT" \
        "$@" \
    --capabilities CAPABILITY_NAMED_IAM \
    --region "$region" \
    --tags \
        Environment="$ENV" \
        Project="$PROJECT" \
        ManagedBy=CloudFormation \
    --no-fail-on-empty-changeset
  ok "Stack $(stack_name "$name") deployed"
}

get_output() {
  local stack="$(stack_name "$1")"
  local key="$2"
  local region="${3:-$REGION}"
  local value
  value=$(aws cloudformation describe-stacks \
    --stack-name "$stack" \
    --region "$region" \
    --query "Stacks[0].Outputs[?OutputKey=='$key'].OutputValue" \
    --output text)
  [[ -z "$value" ]] && die "Output '$key' not found in stack '$stack' ($region)"
  echo "$value"
}

# ── Validate prerequisites ───────────────────────────────────────────────────
command -v aws  >/dev/null || die "AWS CLI not found"
command -v zip  >/dev/null || die "zip not found"
[[ -d "$WEB_DIR" ]] || die "Website directory not found: $WEB_DIR (set WEB_DIR=/path/to/website)"

AWS_ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text) \
  || die "Could not resolve AWS account ID — check your AWS credentials"
[[ "$ACM_CERT_ID" == "<YOUR_ACM_CERTIFICATE_ID>" ]] \
  && die "Set ACM_CERT_ID in the configuration block (or leave it empty to use the CloudFront domain)"
ACM_CERT_ARN=""
[[ -n "$ACM_CERT_ID" ]] && ACM_CERT_ARN="arn:aws:acm:us-east-1:${AWS_ACCOUNT_ID}:certificate/${ACM_CERT_ID}"

# Confirm before touching production
if [[ "$ENV" == "prod" ]]; then
  warn "You are about to deploy to PRODUCTION."
  read -r -p "Type 'yes' to confirm: " confirm
  [[ "$confirm" == "yes" ]] || die "Deployment cancelled"
fi

# Validate ACM cert ARN points to us-east-1 (CloudFront requirement)
if [[ -n "$ACM_CERT_ARN" ]]; then
  [[ "$ACM_CERT_ARN" =~ ^arn:aws:acm:us-east-1: ]] \
    || die "ACM certificate must be in us-east-1 (got: $ACM_CERT_ARN)"
fi

# Verify SSM parameter — auto-create placeholder for stg, require real value for prod
log "Checking SSM parameter $HCAPTCHA_SSM_PATH"
if aws ssm get-parameter --name "$HCAPTCHA_SSM_PATH" --region "$REGION" \
     --query 'Parameter.Name' --output text >/dev/null 2>&1; then
  ok "SSM parameter found"
elif [[ "$ENV" == "stg" ]]; then
  warn "SSM parameter not found — creating placeholder for stg (hCaptcha disabled)"
  aws ssm put-parameter --name "$HCAPTCHA_SSM_PATH" --value "placeholder-stg" \
    --type SecureString --region "$REGION" >/dev/null
  ok "Placeholder SSM parameter created"
else
  die "SSM parameter '$HCAPTCHA_SSM_PATH' not found in $REGION. Create it first:
  aws ssm put-parameter --name '$HCAPTCHA_SSM_PATH' --value 'SECRET' --type SecureString --region $REGION"
fi

# Origin verification secret — shared by CloudFront (header) and the Lambda (check).
# Created once per environment with a random value and reused on later deploys.
log "Checking SSM parameter $ORIGIN_VERIFY_SSM_PATH"
if ! aws ssm get-parameter --name "$ORIGIN_VERIFY_SSM_PATH" --region "$REGION" \
     --query 'Parameter.Name' --output text >/dev/null 2>&1; then
  command -v openssl >/dev/null || die "openssl not found (needed to generate the origin secret)"
  aws ssm put-parameter --name "$ORIGIN_VERIFY_SSM_PATH" --value "$(openssl rand -hex 32)" \
    --type SecureString --region "$REGION" >/dev/null
  ok "Origin verification secret created"
else
  ok "SSM parameter found"
fi
ORIGIN_VERIFY_SECRET=$(aws ssm get-parameter --name "$ORIGIN_VERIFY_SSM_PATH" --with-decryption \
  --region "$REGION" --query 'Parameter.Value' --output text)

# ── Website-only shortcut ────────────────────────────────────────────────────
if [[ "$WEBSITE_ONLY" == "true" ]]; then
  BUCKET=$(get_output "03-hosting" "BucketName")
  CF_ID=$(get_output "03-hosting" "CloudFrontDistributionId")
  log "Syncing website to s3://$BUCKET"
  aws s3 sync "$WEB_DIR/" "s3://$BUCKET" \
    --delete \
    --exclude ".git/*" \
    --exclude ".claude/*" \
    --region "$REGION"
  log "Invalidating CloudFront cache"
  aws cloudfront create-invalidation \
    --distribution-id "$CF_ID" \
    --paths "/*" \
    --query 'Invalidation.Id' \
    --output text
  ok "Website deployed"
  exit 0
fi

# ── 01: WAF for CloudFront — prod only (stg skips to save costs) ─────────────
WAF_ACL_ARN=""
if [[ "$ENV" == "prod" ]]; then
  if [[ "$SKIP_WAF" == "false" ]]; then
    deploy_stack "01-waf-global" "$CF_DIR/01-waf-global.yaml" "$REGION_GLOBAL"
  fi
  WAF_ACL_ARN=$(get_output "01-waf-global" "WebACLArn" "$REGION_GLOBAL")
  ok "WAF WebACL ARN: $WAF_ACL_ARN"
else
  warn "WAF skipped for $ENV — deploy prod to enable WAF protection"
fi

# ── 02: Contact API (Lambda + API Gateway) ────────────────────────────────────
log "Packaging Lambda function"
LAMBDA_ZIP="/tmp/${PROJECT}-contact-lambda.zip"
rm -f "$LAMBDA_ZIP"
(cd "$LAMBDA_DIR" && zip -j "$LAMBDA_ZIP" contact-form-lambda.py)
ok "Lambda packaged"

deploy_stack "02-contact-api" "$CF_DIR/02-contact-api.yaml" "$REGION" \
  "SesFromEmail=$SES_FROM" \
  "SesToEmail=$SES_TO" \
  "HcaptchaSecretSsmPath=$HCAPTCHA_SSM_PATH" \
  "OriginVerifySsmPath=$ORIGIN_VERIFY_SSM_PATH"

LAMBDA_NAME=$(get_output "02-contact-api" "LambdaFunctionName")
APIGW_DOMAIN=$(get_output "02-contact-api" "ApiGatewayDomain")

log "Updating Lambda function code"
aws lambda update-function-code \
  --function-name "$LAMBDA_NAME" \
  --zip-file "fileb://$LAMBDA_ZIP" \
  --region "$REGION" \
  --query 'FunctionName' \
  --output text
ok "Lambda code updated"

# ── 03: Hosting (S3 + CloudFront with APIGW origin) ──────────────────────────
HOSTING_PARAMS=("ApiGatewayDomain=$APIGW_DOMAIN" "OriginVerifySecret=$ORIGIN_VERIFY_SECRET")
[[ -n "$WAF_ACL_ARN" ]]  && HOSTING_PARAMS+=("CloudFrontWafWebAclArn=$WAF_ACL_ARN")
[[ -n "$DOMAIN_NAME" ]]  && HOSTING_PARAMS+=("DomainName=$DOMAIN_NAME")
[[ -n "$ACM_CERT_ARN" ]] && HOSTING_PARAMS+=("AcmCertificateArn=$ACM_CERT_ARN")

deploy_stack "03-hosting" "$CF_DIR/03-hosting.yaml" "$REGION" "${HOSTING_PARAMS[@]}"

BUCKET=$(get_output "03-hosting" "BucketName")
CF_ID=$(get_output "03-hosting" "CloudFrontDistributionId")
CF_DOMAIN=$(get_output "03-hosting" "CloudFrontDomain")
CONTACT_URL=$(get_output "03-hosting" "ContactFormApiUrl")

# Update Lambda ALLOWED_ORIGIN to the actual CloudFront domain (tightens CORS)
FINAL_ORIGIN="${DOMAIN_NAME:+https://$DOMAIN_NAME}"
FINAL_ORIGIN="${FINAL_ORIGIN:-https://$CF_DOMAIN}"
log "Updating Lambda ALLOWED_ORIGIN to $FINAL_ORIGIN"
aws lambda update-function-configuration \
  --function-name "$LAMBDA_NAME" \
  --environment "Variables={
    SES_FROM=$SES_FROM,
    SES_TO=$SES_TO,
    SES_REGION=$REGION,
    ALLOWED_ORIGIN=$FINAL_ORIGIN,
    HCAPTCHA_SECRET_SSM_PATH=$HCAPTCHA_SSM_PATH,
    ORIGIN_VERIFY_SSM_PATH=$ORIGIN_VERIFY_SSM_PATH,
    REQUIRE_CAPTCHA=$REQUIRE_CAPTCHA
  }" \
  --region "$REGION" \
  --query 'FunctionName' \
  --output text 2>/dev/null || warn "Could not update ALLOWED_ORIGIN — update manually in Lambda console"

# ── Sync website files ────────────────────────────────────────────────────────
log "Syncing website to s3://$BUCKET"
aws s3 sync "$WEB_DIR/" "s3://$BUCKET" \
  --delete \
  --exclude ".git/*" \
  --exclude ".claude/*" \
  --region "$REGION"

log "Invalidating CloudFront cache"
aws cloudfront create-invalidation \
  --distribution-id "$CF_ID" \
  --paths "/*" \
  --query 'Invalidation.Id' \
  --output text

# ── Summary ──────────────────────────────────────────────────────────────────
echo ""
echo "════════════════════════════════════════════════════════════════"
ok "Lumori deployed to $ENV"
echo ""
echo "  Website URL:    https://${DOMAIN_NAME:-$CF_DOMAIN}"
echo "  S3 Bucket:      $BUCKET"
echo "  CloudFront ID:  $CF_ID"
echo ""
warn "ACTION REQUIRED — Set the contact form endpoint in your website JavaScript:"
echo "  const CONTACT_API_URL = \"$CONTACT_URL\";"
echo ""
warn "ACTION REQUIRED — Verify your SES sender ($SES_FROM) in eu-west-1 if not done:"
echo "  aws ses verify-email-identity --email-address $SES_FROM --region $REGION"
echo ""
warn "ACTION REQUIRED — Configure hCaptcha site key in index.html:"
echo "  const HCAPTCHA_SITE_KEY = 'your-site-key-here';"
echo "════════════════════════════════════════════════════════════════"
