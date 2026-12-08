# FEXA Automated CI/CD Setup Guide (GitHub Actions + AWS SSM)

This guide documents every manual AWS and GitHub setting required to enable zero-open-SSH automated deployments from GitHub (`main`) to `FEXA-SERVER` (`ap-south-1`).

---

## Cost & Service Summary

- **AWS Systems Manager (SSM) Run Command (`AWS-RunShellScript`)**: **Free** (Standard EC2 tier, \$0).
- **AWS IAM OIDC Identity Provider & Roles**: **Free** (\$0).
- **GitHub Actions**: Free tier (2,000 minutes/month on private repos, unlimited on public repos).
- **No additional paid AWS services** (no CodeDeploy, Load Balancer, NAT Gateway, or ECS required).

---

## 1. AWS Setup (One-Time, Preserves S3 & `Fexa-EC2-Production-Role`)

### A. Enable SSM on Existing EC2 Role (`Fexa-EC2-Production-Role`)
1. Open **AWS Console → IAM → Roles**.
2. Click **`Fexa-EC2-Production-Role`**.
3. Keep all existing S3 permissions (`fexa-media-production`) untouched.
4. Click **Add permissions → Attach policies**, search for **`AmazonSSMManagedInstanceCore`**, and attach it.
5. Wait 1–2 minutes, then verify in **AWS Systems Manager → Fleet Manager** (`ap-south-1`) that **`FEXA-SERVER`** shows as **Online / Ping status: Online**.
   *(Ubuntu 22.04/24.04 EC2 AMIs include `amazon-ssm-agent` pre-installed via snap. If offline, check via SSH: `sudo snap status amazon-ssm-agent` or `sudo snap start amazon-ssm-agent`.)*

### B. Create GitHub OIDC Identity Provider in AWS IAM
1. Open **AWS Console → IAM → Identity providers → Add provider**.
2. Select **OpenID Connect**.
3. **Provider URL**: `https://token.actions.githubusercontent.com`
4. **Audience**: `sts.amazonaws.com`
5. Click **Add provider**.

### C. Create Least-Privilege Deploy Role for GitHub Actions (`GitHubActions-FEXA-Deploy-Role`)
1. Open **IAM → Policies → Create policy (JSON)** named **`Fexa-GitHubActions-SSM-Deploy-Policy`**:
   *(Replace `<AWS_ACCOUNT_ID>` with your 12-digit AWS Account ID; `i-026ba9a60d9a4f0bb` is already filled in for `FEXA-SERVER`.)*

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "AllowSSMSendCommandToFexaServer",
      "Effect": "Allow",
      "Action": "ssm:SendCommand",
      "Resource": [
        "arn:aws:ec2:ap-south-1:<AWS_ACCOUNT_ID>:instance/i-026ba9a60d9a4f0bb",
        "arn:aws:ssm:ap-south-1::document/AWS-RunShellScript"
      ]
    },
    {
      "Sid": "AllowSSMReadCommandStatus",
      "Effect": "Allow",
      "Action": "ssm:GetCommandInvocation",
      "Resource": "*"
    }
  ]
}
```

> **Note on `ssm:GetCommandInvocation` Resource Scope**: Per the AWS Service Authorization Reference, `ssm:GetCommandInvocation` does not support resource-level ARN restrictions and requires `"Resource": "*"`. `ssm:SendCommand` remains strictly scoped to `FEXA-SERVER` (`i-026ba9a60d9a4f0bb`) and `AWS-RunShellScript`.

2. Open **IAM → Roles → Create role**:
   - Trusted entity type: **Web identity**
   - Identity provider: `token.actions.githubusercontent.com`
   - Audience: `sts.amazonaws.com`
   - GitHub organization / username: `Al-Aman-2006`
   - GitHub repository: `fexa`
   - GitHub branch: `main`
3. Attach **`Fexa-GitHubActions-SSM-Deploy-Policy`**.
4. Name the role **`GitHubActions-FEXA-Deploy-Role`**.
5. Edit the role's **Trust relationships** tab and ensure the `sub` condition matches the `production` environment used in `.github/workflows/deploy.yml` (because GitHub Actions jobs with `environment: production` send `environment:production` as the OIDC subject instead of `ref:refs/heads/main`):

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": {
        "Federated": "arn:aws:iam::<AWS_ACCOUNT_ID>:oidc-provider/token.actions.githubusercontent.com"
      },
      "Action": "sts:AssumeRoleWithWebIdentity",
      "Condition": {
        "StringEquals": {
          "token.actions.githubusercontent.com:aud": "sts.amazonaws.com",
          "token.actions.githubusercontent.com:sub": "repo:Al-Aman-2006/fexa:environment:production"
        }
      }
    }
  ]
}
```

6. Copy the **Role ARN** (`arn:aws:iam::<AWS_ACCOUNT_ID>:role/GitHubActions-FEXA-Deploy-Role`).

### D. Security Group Verification (`FEXA-SERVER`)
- **Port 22 (SSH)**: Keep restricted strictly to **My IP** (never open to `0.0.0.0/0` — GitHub Actions uses AWS SSM instead of SSH!).
- **Port 80 (HTTP)** and **Port 443 (HTTPS)**: Open to `0.0.0.0/0` (and `::/0` if IPv6 enabled).
- **Port 5000 (Backend)** & **Port 5173 (Old Vite preview)**: **NOT open publicly**.

---

## 2. EC2 One-Time Preparation (`FEXA-SERVER`)

Connect to `FEXA-SERVER` via SSH once and execute the following steps:

### A. Verify `.env` Files (Never Overwrite!)
1. Confirm `/home/ubuntu/fexa/backend/.env` exists and includes:
   - `NODE_ENV`, `PORT`, `MONGO_URI`, `JWT_SECRET`, `CLIENT_URL`, `FRONTEND_URL`, `GOOGLE_CLIENT_ID`, `RAZORPAY_KEY_ID`, `RAZORPAY_KEY_SECRET`, `RAZORPAY_WEBHOOK_SECRET`, `AWS_REGION`, `AWS_S3_BUCKET`, `CLOUDINARY_*`, `EMAIL_USER`, `EMAIL_PASS`.
   - **Cookie Note**: Express sets `Secure; SameSite=None` cookies whenever `NODE_ENV=production`. Make sure HTTPS is configured (Section 4) before using `NODE_ENV=production` in Admin Login.
2. Confirm `/home/ubuntu/fexa/frontend/.env` (or `.env.production`) exists and sets:
   - `VITE_API_BASE_URL` = your root URL **without `/api`** (e.g., `https://yourdomain.com` or `http://<EC2_PUBLIC_IP>`).
   - `VITE_GOOGLE_CLIENT_ID`
   - `VITE_RAZORPAY_KEY_ID`

### B. Prepare Web Root & Scoped Sudoers for Automated Deploy
```bash
# 1. Install rsync if missing and create Nginx static root
sudo apt-get update && sudo apt-get install -y rsync
sudo mkdir -p /var/www/fexa
sudo chown -R www-data:www-data /var/www/fexa

# 2. Grant ubuntu passwordless sudo ONLY for the exact deploy and rollback commands (least privilege; includes Ubuntu /usr/bin & /bin paths)
sudo tee /etc/sudoers.d/fexa-deploy > /dev/null <<'EOF'
ubuntu ALL=(root) NOPASSWD: /usr/bin/mkdir -p /var/www/fexa, /bin/mkdir -p /var/www/fexa, /usr/bin/mkdir -p /var/www/.fexa-prev, /bin/mkdir -p /var/www/.fexa-prev, /usr/bin/rsync -a --delete /var/www/fexa/ /var/www/.fexa-prev/, /usr/bin/rsync -a --delete /home/ubuntu/fexa/frontend/dist/ /var/www/fexa/, /usr/bin/rsync -a --delete /var/www/.fexa-prev/ /var/www/fexa/, /usr/bin/chown -R www-data\:www-data /var/www/fexa, /bin/chown -R www-data\:www-data /var/www/fexa, /usr/sbin/nginx -t, /usr/bin/systemctl reload nginx, /bin/systemctl reload nginx
EOF
sudo chmod 0440 /etc/sudoers.d/fexa-deploy
sudo visudo -c
```

### C. Sync Repository & Configure Nginx
```bash
# Inspect EC2 git state first (ensure no dirty tracked files)
cd /home/ubuntu/fexa
git status
git pull --ff-only origin main

# Install Nginx server block
sudo cp /home/ubuntu/fexa/deploy/nginx-fexa.conf /etc/nginx/sites-available/fexa
sudo ln -sf /etc/nginx/sites-available/fexa /etc/nginx/sites-enabled/fexa
sudo rm -f /etc/nginx/sites-enabled/default
sudo nginx -t
sudo systemctl reload nginx
```

### D. Retiring Legacy Vite Preview PM2 Process (Once Nginx Is Verified)
Once Nginx serves the frontend cleanly on port 80, the temporary `fexa-frontend` Vite preview process (port 5173) is no longer needed:
```bash
pm2 stop fexa-frontend
pm2 delete fexa-frontend
pm2 save
```

> **Rollback Scope Notice**: Automated rollback in `deploy/deploy.sh` restores **only the frontend static bundle** in `/var/www/fexa` (from `/var/www/.fexa-prev`) if deployment or health checks fail after frontend sync. It does **not** roll back backend Git commits, `backend/node_modules`, or PM2 backend code. To revert a backend code issue, revert the commit on `main` or check out the previous commit on `FEXA-SERVER`.

---

## 3. GitHub Repository Settings

Go to **GitHub → `Al-Aman-2006/fexa` → Settings**:

1. **Environments → New environment**: Create **`production`** (this matches `environment: production` in `.github/workflows/deploy.yml`).
2. **Secrets and variables → Actions → Repository secrets** (or `production` environment secrets):
   - `AWS_DEPLOY_ROLE_ARN` = `arn:aws:iam::<AWS_ACCOUNT_ID>:role/GitHubActions-FEXA-Deploy-Role`
   - `EC2_INSTANCE_ID` = `i-026ba9a60d9a4f0bb` (Instance ID of `FEXA-SERVER` in `ap-south-1`)

*(Notice: Zero AWS access keys, zero SSH private keys, and zero `.env` secrets need to be stored in GitHub!)*

---

## 4. Domain & HTTPS (Recommended Before Production Admin Login)

1. Point your domain's DNS `A` records (`yourdomain.com`, `www.yourdomain.com`) to `FEXA-SERVER`'s Elastic IP.
2. Update `server_name yourdomain.com www.yourdomain.com;` in `/etc/nginx/sites-available/fexa`.
3. Run Certbot:
   ```bash
   sudo apt-get install -y certbot python3-certbot-nginx
   sudo certbot --nginx -d yourdomain.com -d www.yourdomain.com
   ```
4. Update `CLIENT_URL`, `FRONTEND_URL`, and `VITE_API_BASE_URL` on EC2 to `https://yourdomain.com`, add `https://yourdomain.com` to Google OAuth Authorized Origins, and set Razorpay Webhook URL to `https://yourdomain.com/api/orders/razorpay/webhook`.
