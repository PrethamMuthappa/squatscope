#!/usr/bin/env bash
# Builds everything SquatScope runs in AWS, from nothing, in one go.
# It's the opposite of destroy-all.sh, and does what CI does on a merge to main.
#
#   scripts/create-all.sh --dry-run   shows what would be built, builds nothing
#   scripts/create-all.sh             builds it
#
# Needs: aws CLI (logged in to the account), terraform, docker, git.
# Needs two emails (kept out of the public repo), as env vars or typed when asked:
#   ALERT_EMAIL   where DLQ / missed-scan / high-risk alerts go
#   LOGIN_EMAIL   the website login user (defaults to ALERT_EMAIL)
#
# Order:
#   1. bootstrap    Terraform state bucket (skipped if it already exists)
#   2. global       GitHub OIDC login, plan/deploy roles, ECR repo
#   3. image        build the scorer image and push it to ECR
#   4. envs/dev     the app: website, login, API, tables, scan queue,
#                   Lambdas, alerts, daily schedule
#   5. site         write config.js, upload the website, clear the CDN cache
#   6. login user   create the Cognito user (Cognito emails a temp password)
#
# Safe to run again: anything that already exists is left as it is.
set -euo pipefail

export PATH="$HOME/.local/bin:$PATH"
export AWS_DEFAULT_REGION=us-east-1
cd "$(dirname "$0")/.."
ROOT=$(pwd)

DRY_RUN=false
[[ "${1:-}" == "--dry-run" ]] && DRY_RUN=true

say() { printf '\n== %s\n' "$*"; }

for tool in aws terraform docker git; do
  command -v "$tool" >/dev/null || { echo "Missing: $tool"; exit 1; }
done

ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
STATE_BUCKET="squatscope-tfstate-$ACCOUNT"
ECR_REPO="squatscope-scorer"
REGISTRY="$ACCOUNT.dkr.ecr.$AWS_DEFAULT_REGION.amazonaws.com"
# Same tag rule as CI: git hash of the scorer folder, so same code = same tag
IMAGE_TAG=$(git rev-parse HEAD:app/scorer)

if [[ -z "${ALERT_EMAIL:-}" ]]; then read -r -p "Alert email: " ALERT_EMAIL; fi
if [[ -z "${LOGIN_EMAIL:-}" ]]; then LOGIN_EMAIL="$ALERT_EMAIL"; fi
[[ -n "$ALERT_EMAIL" ]] || { echo "An alert email is needed."; exit 1; }
DEV_VARS=(-var "scorer_image_tag=$IMAGE_TAG" -var "alert_email=$ALERT_EMAIL")

say "Account $ACCOUNT, region $AWS_DEFAULT_REGION, scorer image tag $IMAGE_TAG"

state_bucket_exists() { aws s3api head-bucket --bucket "$STATE_BUCKET" >/dev/null 2>&1; }
image_exists() {
  aws ecr describe-images --repository-name "$ECR_REPO" --image-ids imageTag="$IMAGE_TAG" >/dev/null 2>&1
}

if $DRY_RUN; then
  if state_bucket_exists; then
    say "DRY RUN: state bucket $STATE_BUCKET already exists, would skip"
  else
    say "DRY RUN: would create state bucket $STATE_BUCKET (bootstrap)"
    echo "Nothing after this can be planned until the state bucket exists."
    exit 0
  fi
  say "DRY RUN: CI plumbing (global)"
  (cd global && terraform init -input=false >/dev/null &&
    terraform plan -input=false -no-color | grep -E "will be created|must be replaced|will be updated|^Plan:|No changes")
  say "DRY RUN: scorer image"
  if image_exists; then echo "Image $IMAGE_TAG already in ECR, would skip the build"
  else echo "Would build and push $ECR_REPO:$IMAGE_TAG"; fi
  say "DRY RUN: app (envs/dev)"
  echo "(If global or the image don't exist yet, this plan errors on the missing ECR repo. That's expected.)"
  (cd envs/dev && terraform init -input=false >/dev/null &&
    terraform plan -input=false -no-color "${DEV_VARS[@]}" | grep -E "will be created|must be replaced|will be updated|^Plan:|No changes|Error") || true
  say "DRY RUN: would then upload the website and create login user $LOGIN_EMAIL"
  exit 0
fi

# 1. The bucket where Terraform keeps its records. Everything else needs it first.
say "1/6 State bucket (bootstrap)"
if state_bucket_exists; then
  echo "already exists, skipping"
else
  (cd bootstrap && terraform init -input=false >/dev/null &&
    terraform apply -input=false -auto-approve)
fi

# 2. The app reads the ECR repo, so the CI plumbing has to come first
say "2/6 CI plumbing (global): GitHub login, plan/deploy roles, ECR repo"
(cd global && terraform init -input=false >/dev/null &&
  terraform apply -input=false -auto-approve)

# 3. The Lambdas need their image in ECR before they can be created
say "3/6 Scorer image"
if image_exists; then
  echo "Image $IMAGE_TAG already in ECR, skipping build"
else
  aws ecr get-login-password | docker login --username AWS --password-stdin "$REGISTRY"
  # Lambda needs a plain image manifest, not a provenance attestation index
  docker build --provenance=false -t "$REGISTRY/$ECR_REPO:$IMAGE_TAG" app/scorer
  docker push "$REGISTRY/$ECR_REPO:$IMAGE_TAG"
fi

# CloudFront is the slow part (~5-15 min)
say "4/6 The app (envs/dev). CloudFront takes a while"
(cd envs/dev && terraform init -input=false >/dev/null &&
  terraform apply -input=false -auto-approve "${DEV_VARS[@]}")

# The API URL and login settings come from Terraform, so they're never hard-coded
say "5/6 Website"
cd envs/dev
terraform output -raw site_config_js > "$ROOT/site/config.js"
aws s3 sync "$ROOT/site" "s3://$(terraform output -raw site_bucket)" --delete --only-show-errors
aws cloudfront create-invalidation --distribution-id "$(terraform output -raw distribution_id)" \
  --paths "/*" --query 'Invalidation.Id' --output text >/dev/null
POOL_ID=$(terraform output -raw user_pool_id)
SITE_URL=$(terraform output -raw site_url)
cd "$ROOT"

# Sign-up is turned off, so the only way in is a user made by an admin
say "6/6 Login user $LOGIN_EMAIL"
if aws cognito-idp admin-get-user --user-pool-id "$POOL_ID" --username "$LOGIN_EMAIL" >/dev/null 2>&1; then
  echo "already exists, skipping"
else
  aws cognito-idp admin-create-user --user-pool-id "$POOL_ID" --username "$LOGIN_EMAIL" \
    --user-attributes Name=email,Value="$LOGIN_EMAIL" Name=email_verified,Value=true >/dev/null
  echo "Created. Cognito has emailed a temporary password."
fi

say "Done. Site: $SITE_URL"
cat <<EOF
Still to do by hand:
  - Confirm the "AWS Notification - Subscription Confirmation" email sent to the alert
    address, or no alerts arrive.
  - Log in at the site: temporary password from the email, then a new password, then
    set up the authenticator app (MFA).
  - Add brands on the site. The daily 06:00 UTC (11:30 IST) scan only scans brands you add.
  - The GitHub repo variables AWS_PLAN_ROLE_ARN / AWS_DEPLOY_ROLE_ARN stay valid
    (same role names, same ARNs). Check them if CI fails to log in:
      $(cd global && terraform output -raw plan_role_arn)
      $(cd global && terraform output -raw deploy_role_arn)
EOF
