# Copy this file to infra/.env and edit the values before running the scripts.
# NEVER commit infra/.env, infra/.state.sh or any credentials.

export AWS_REGION="us-east-1"
# export AWS_PROFILE="admin"      # uncomment if your AWS CLI uses a named profile

export PROJECT="fraud"
export BUDGET_EMAIL="your-email@example.com"
export MONTHLY_BUDGET="50"
export ALERT_EMAIL="your-email@example.com"

# Your public IP /32 for the optional SSH rule on the Jump Server.
# Find it with: curl -s https://checkip.amazonaws.com
export MY_IP_CIDR="203.0.113.10/32"

# Initial console password for the five lab IAM users (they must change it at first login).
export USER_INITIAL_PASSWORD="FraudLab!2026#Temp"

# GitHub repo that will run the CI/CD workflow (used by 04-github-oidc.sh).
export GITHUB_ORG="your-github-username"
export GITHUB_REPO="ece4307-fraud-detection"

# Optional: custom domain already added to Cloudflare (Step 4 in the guide).
export DOMAIN_NAME=""
