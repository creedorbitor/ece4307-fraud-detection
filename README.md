# FraudShield — Real-Time Credit Card Fraud Detection Engine

ECE4307 Cloud Computing — Final Project, **Case Study #2**  
Team: **Ahmed Ayman (221005238)** · **Waleed Amgad (221005961)**  
Instructor: Dr. Khaled Soliman · TA: Eng. Sameh

A production-style, event-driven fraud-scoring platform designed for **15,000 transactions/sec
with a < 50 ms decision path**, plus a complete AWS lab prototype that demonstrates IAM least
privilege, mock client/server/database applications with a Jump Server, GitHub Actions CI/CD,
Cloudflare Zero-Trust protections, monitoring, failure recovery and clean-up.

## Repository layout

```
app/                         FastAPI scoring service (mock Server) + Dockerfile + tests
client/index.html            Static dashboard (mock Client) deployed to S3
lambda/alert_worker.py       SQS -> DynamoDB alert + card freeze + SNS Lambda
scripts/seed_data.py         Seed DynamoDB fraud-customers profiles
scripts/simulate_transactions.py  Safe/fraud test traffic + <50 ms latency check
infra/env.example.sh         Copy to infra/.env and edit
infra/01-iam.sh              Step 1: IAM groups/users/policies + budget alert
infra/02-network-data.sh     Step 2a: VPC, S3, DynamoDB, SQS/SNS, log group, Lambda
infra/03-compute.sh          Step 2b: ECR, Jump Server, ALB + ASG, S3 frontend, smoke test
infra/04-github-oidc.sh      Step 3: GitHub OIDC provider + deploy role (no static keys)
infra/04-lock-origin.sh      Step 4: restrict ALB security group to Cloudflare IPs
infra/05-monitoring.sh       Step 5: CloudWatch metric filters, alarms and fraud-shield dashboard
infra/cleanup.sh             Step 5: delete all AWS resources and verify
infra/cloudflare-setup.md    Step 4: WAF, DDoS, Tunnel, WARP, rate limiting
.github/workflows/ci-cd.yml  Step 3: test on push/PR, build + deploy on main
```

## 1. Local demo (no AWS account needed)

```bash
python3 -m venv .venv && source .venv/bin/activate
pip install -r app/requirements.txt
cd app && FRAUD_OFFLINE=1 python -m uvicorn main:app --host 0.0.0.0 --port 8000
# open client/index.html in a browser (defaults to http://localhost:8000)
# or run the automated checks:
python -m pytest -q app/tests
python scripts/simulate_transactions.py --url http://localhost:8000 --count 12
```

Demo card tokens (seeded in DynamoDB by `scripts/seed_data.py`):

| Card token | Profile | Typical scenario |
|---|---|---|
| `tok_visa_4242` | US, low, avg $45, limit $500 | $25 grocery POS → **approve** |
| `tok_mc_5555` | US, medium, avg $120, limit $800 | $500 crypto online → **challenge** |
| `tok_amex_9001` | GB, low, avg £200, limit £1500 | foreign/GBP testing |
| `tok_highrisk_7777` | US, high, avg $30, limit $300 | $1,800 gift cards NG → **decline + alert** |
| `tok_unknown_0000` | not found | **decline** `UNKNOWN_CARD_TOKEN` |

Scoring: `< 0.45` approve · `0.45–0.69` challenge · `≥ 0.70` decline. Every decline is
enqueued to SQS; the Lambda worker writes `fraud-alerts`, freezes the card in
`fraud-customers`, and publishes an SNS notification.

## 2. AWS lab deployment

Prerequisites: AWS CLI v2 configured with an admin profile, Python 3.10+, Git, a GitHub repo,
and (Step 4) a Cloudflare-managed domain.

```bash
cp infra/env.example.sh infra/.env    # edit email, IP, GitHub repo, password
chmod +x infra/*.sh
./infra/01-iam.sh                     # Step 1 (screenshots 1.1-1.6)
./infra/02-network-data.sh            # Step 2a
./infra/03-compute.sh                 # Step 2b (waits for ALB target healthy, ~3-5 min)
./infra/04-github-oidc.sh             # prints GitHub repository variables
```

After Step 4 (Cloudflare), create monitoring with `./infra/05-monitoring.sh`; see the
Implementation Guide §6 for log/metric evidence, failure-recovery testing and cleanup.

Push the repo to GitHub, add the five repository **Variables** printed by
`04-github-oidc.sh`, then open a PR (tests run) and merge to `main` (image built to ECR
and rolled out via SSM). Follow `infra/cloudflare-setup.md` for Step 4, and use
`scripts/simulate_transactions.py --url https://api.<your-domain> --count 100` for Step 5.

### Failure-recovery test (Design for Failure evidence)

```bash
APP_ID=$(aws ec2 describe-instances \
  --filters "Name=tag:Project,Values=fraud" "Name=tag:Tier,Values=App" "Name=instance-state-name,Values=running" \
  --query 'Reservations[0].Instances[0].InstanceId' --output text)
aws ec2 terminate-instances --instance-ids "$APP_ID"
TG_ARN=$(grep '^export TG_ARN=' infra/.state.sh | cut -d"'" -f2)
watch -n 10 "aws elbv2 describe-target-health --target-group-arn $TG_ARN --query 'TargetHealthDescriptions[].TargetHealth.State' --output text"
```

The Auto Scaling group replaces the failed instance in the other AZ, the new instance boots
from the launch template, passes `/health`, and the ALB resumes serving traffic.

## 3. Clean-up (required evidence)

```bash
./infra/cleanup.sh
```

The script removes the ASG, ALB, target group, launch template, EC2 instances, Lambda,
SQS/SNS, DynamoDB tables, ECR repository, log groups, budget, VPC endpoints/NAT/EIP/SGs/
subnets/IGW/VPC, S3 buckets, IAM users/groups/policies/roles and the GitHub OIDC provider,
then prints a verification block. Delete Cloudflare DNS records / Tunnel / WARP devices
manually and confirm the **Budgets** and **Billing → Cost Explorer** screenshots for the guide.
