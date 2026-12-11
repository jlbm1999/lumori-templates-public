#!/bin/bash
# sync.sh — Upload only the website files and invalidate the CloudFront cache.
#
# Usage:
#   ./sync.sh [stg|prod]                         # uses ../../site
#   WEB_DIR=/path/to/website ./sync.sh stg
#
# Shortcut for: ./deploy.sh <env> --website-only

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec "$SCRIPT_DIR/deploy.sh" "${1:-stg}" --website-only
