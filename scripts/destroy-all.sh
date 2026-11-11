#!/usr/bin/env bash
# Tears down everything SquatScope runs in AWS, so it can be rebuilt by hand.
#
#   scripts/destroy-all.sh --dry-run   shows what would be deleted, deletes nothing
#   scripts/destroy-all.sh             deletes it (asks you to type a phrase first)
#
# What goes:   the app (envs/dev): website, login, API, tables, scan queue,
#              Lambdas, alerts, daily schedule.
#              The CI plumbing (global): GitHub OIDC login, plan/deploy roles,
#              ECR repo and its images.
# What stays:  the Terraform state bucket (bootstrap). It costs ~nothing, holds
#              no app data, and is needed later to put everything back with
#              terraform apply.
#
# Order matters: the app reads the ECR repo, so the app goes first.
set -euo pipefail

export PATH="$HOME/.local/bin:$PATH"
export AWS_DEFAULT_REGION=us-east-1
cd "$(dirname "$0")/.."
ROOT=$(pwd)

DRY_RUN=false
[[ "${1:-}" == "--dry-run" ]] && DRY_RUN=true

ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
SITE_BUCKET="squatscope-dev-site-$ACCOUNT"
ECR_REPO="squatscope-scorer"
# Destroy doesn't use these values, but Terraform insists they're set
DEV_VARS=(-var "scorer_image_tag=destroy" -var "alert_email=destroy@example.com")

say() { printf '\n== %s\n' "$*"; }

say "Account $ACCOUNT, region $AWS_DEFAULT_REGION"

if $DRY_RUN; then
  say "DRY RUN: app (envs/dev) resources that would be destroyed"
  (cd envs/dev && terraform init -input=false >/dev/null &&
    terraform plan -destroy -input=false -no-color "${DEV_VARS[@]}" | grep -E "will be destroyed|^Plan:")
  say "DRY RUN: CI plumbing (global) resources that would be destroyed"
  (cd global && terraform init -input=false >/dev/null &&
    terraform plan -destroy -input=false -no-color | grep -E "will be destroyed|^Plan:")
  say "Also: every object in s3://$SITE_BUCKET and every image in ECR $ECR_REPO"
  say "Kept: state bucket squatscope-tfstate-$ACCOUNT"
  exit 0
fi

echo
echo "This deletes the live SquatScope site, login users, all findings and brands,"
echo "the GitHub deploy roles and the ECR images. It cannot be undone."
read -r -p "Type 'destroy squatscope' to continue: " answer
[[ "$answer" == "destroy squatscope" ]] || { echo "Cancelled."; exit 1; }

# Terraform can't delete a bucket that still has files in it
say "1/4 Emptying website bucket"
if aws s3api head-bucket --bucket "$SITE_BUCKET" 2>/dev/null; then
  aws s3 rm "s3://$SITE_BUCKET" --recursive --only-show-errors
else
  echo "already gone"
fi

# CloudFront is the slow part: it has to be disabled everywhere first (~5-15 min)
say "2/4 Destroying the app (envs/dev). CloudFront takes a while"
(cd envs/dev && terraform init -input=false >/dev/null &&
  terraform destroy -input=false -auto-approve "${DEV_VARS[@]}")

# Same as the bucket: the repo must be empty before Terraform can delete it
say "3/4 Deleting ECR images"
if aws ecr describe-repositories --repository-names "$ECR_REPO" >/dev/null 2>&1; then
  ids=$(aws ecr list-images --repository-name "$ECR_REPO" --query 'imageIds[*]' --output json)
  if [[ "$ids" != "[]" ]]; then
    aws ecr batch-delete-image --repository-name "$ECR_REPO" --image-ids "$ids" >/dev/null
  fi
else
  echo "already gone"
fi

say "4/4 Destroying the CI plumbing (global)"
(cd global && terraform init -input=false >/dev/null &&
  terraform destroy -input=false -auto-approve)

# Anything still tagged as ours, or log groups AWS made on its own, would show up here
say "Leftover check"
left=$(aws resourcegroupstaggingapi get-resources --tag-filters Key=Project,Values=squatscope \
  --query 'ResourceTagMappingList[].ResourceARN' --output text | tr '\t' '\n' | grep -v "squatscope-tfstate" || true)
logs=$(aws logs describe-log-groups --query "logGroups[?contains(logGroupName,'squatscope')].logGroupName" --output text)
if [[ -z "$left" && -z "$logs" ]]; then
  echo "Nothing left except the state bucket."
else
  echo "Still present (the tag list can lag a few minutes behind):"
  printf '%s\n' $left $logs
fi

say "Done. Before you start the hand-build: don't merge anything to main (CI would rebuild it)."
