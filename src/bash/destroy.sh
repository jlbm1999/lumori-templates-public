#!/bin/bash
# destroy.sh — Tear down all Lumori stg resources completely
#
# Usage:
#   ./destroy.sh stg
#
# ONLY works for stg. Will NOT run on prod.
# Empties the S3 bucket (including versioned objects) before deleting stacks,
# so DeletionPolicy: Delete can succeed even if the bucket has content.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

ENV="${1:-stg}"
PROJECT="lumori"
REGION="eu-west-1"
HCAPTCHA_SSM_PATH="/lumori/${ENV}/hcaptcha-secret"
ORIGIN_VERIFY_SSM_PATH="/lumori/${ENV}/origin-verify-secret"

# ── Safety guard ─────────────────────────────────────────────────────────────
[[ "$ENV" == "prod" ]] && { echo -e "\033[1;31m✗ destroy.sh refuses to run on prod\033[0m" >&2; exit 1; }

log()  { echo -e "\n\033[1;36m▶ $*\033[0m"; }
ok()   { echo -e "\033[1;32m✓ $*\033[0m"; }
warn() { echo -e "\033[1;33m⚠ $*\033[0m"; }
die()  { echo -e "\033[1;31m✗ $*\033[0m" >&2; exit 1; }

stack_name() { echo "${ENV}-${PROJECT}-${1}"; }

command -v aws >/dev/null || die "AWS CLI not found"

warn "This will permanently delete ALL $ENV resources for project $PROJECT."
read -r -p "Type '$ENV' to confirm: " confirm
[[ "$confirm" == "$ENV" ]] || die "Destruction cancelled"

# ── Helper: empty a versioned S3 bucket ──────────────────────────────────────
empty_bucket() {
  local bucket="$1"
  log "Emptying bucket: $bucket"

  # Remove current objects
  aws s3 rm "s3://$bucket" --recursive --region "$REGION" 2>/dev/null || true

  # Remove all non-current versions
  while true; do
    local payload
    payload=$(aws s3api list-object-versions --bucket "$bucket" --region "$REGION" \
      --max-items 500 \
      --query '{Objects: Versions[].{Key:Key,VersionId:VersionId}, Quiet: `true`}' \
      --output json 2>/dev/null || echo '{"Objects":null}')
    echo "$payload" | grep -q '"Key"' || break
    aws s3api delete-objects --bucket "$bucket" --delete "$payload" \
      --region "$REGION" >/dev/null
  done

  # Remove all delete markers
  while true; do
    local payload
    payload=$(aws s3api list-object-versions --bucket "$bucket" --region "$REGION" \
      --max-items 500 \
      --query '{Objects: DeleteMarkers[].{Key:Key,VersionId:VersionId}, Quiet: `true`}' \
      --output json 2>/dev/null || echo '{"Objects":null}')
    echo "$payload" | grep -q '"Key"' || break
    aws s3api delete-objects --bucket "$bucket" --delete "$payload" \
      --region "$REGION" >/dev/null
  done

  ok "Bucket empty"
}

# ── Helper: delete a CloudFormation stack (no-op if it doesn't exist) ────────
delete_stack() {
  local name="$1"
  local region="${2:-$REGION}"
  local full_name
  full_name="$(stack_name "$name")"

  aws cloudformation describe-stacks --stack-name "$full_name" --region "$region" \
    >/dev/null 2>&1 || { warn "Stack $full_name not found — skipping"; return 0; }

  log "Deleting stack: $full_name"
  aws cloudformation delete-stack --stack-name "$full_name" --region "$region"
  aws cloudformation wait stack-delete-complete --stack-name "$full_name" --region "$region"
  ok "Stack $full_name deleted"
}

# ── Step 1: empty S3 bucket before deleting hosting stack ────────────────────
HOSTING_STACK="$(stack_name "03-hosting")"
if aws cloudformation describe-stacks --stack-name "$HOSTING_STACK" --region "$REGION" \
     >/dev/null 2>&1; then
  BUCKET=$(aws cloudformation describe-stacks \
    --stack-name "$HOSTING_STACK" \
    --region "$REGION" \
    --query "Stacks[0].Outputs[?OutputKey=='BucketName'].OutputValue" \
    --output text 2>/dev/null || true)
  [[ -n "$BUCKET" ]] && empty_bucket "$BUCKET"
fi

# ── Step 2: delete stacks in reverse deploy order ────────────────────────────
delete_stack "03-hosting"
delete_stack "02-contact-api"
# 01-waf-global is not deployed in stg — skip

# ── Step 3: delete SSM parameters created by deploy.sh for stg ──────────────
for param in "$HCAPTCHA_SSM_PATH" "$ORIGIN_VERIFY_SSM_PATH"; do
  log "Removing SSM parameter $param"
  aws ssm delete-parameter --name "$param" --region "$REGION" \
    >/dev/null 2>&1 && ok "SSM parameter deleted" || warn "SSM parameter not found — already deleted?"
done

# ── Done ─────────────────────────────────────────────────────────────────────
echo ""
echo "════════════════════════════════════════════════════════════════"
ok "All $ENV resources destroyed"
echo "════════════════════════════════════════════════════════════════"
