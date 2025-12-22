# LOG8415E-Final-Assignment
## Distributed MySQL Cluster with Gatekeeper and Proxy Patterns

This project deploys a distributed MySQL cluster on AWS and demonstrates the **Gatekeeper** and **Proxy** design patterns.  
The system includes automated infrastructure provisioning, MySQL replication, secure access control, request routing strategies, and performance benchmarking.

---

## Prerequisites

- AWS account with permissions to create EC2 instances
- Python 3.9+
- Bash
- SSH client
- `pip`
- An existing AWS EC2 key pair (`.pem` file)

---

## Setup Instructions

### 1. Create the `.env` file

At the **root of the project**, create a file named `.env` with the following content:

```bash
AWS_ACCESS_KEY_ID=""
AWS_SECRET_ACCESS_KEY=""
AWS_SESSION_TOKEN=""
AWS_DEFAULT_REGION="us-east-1"

KEY_NAME="final_assignment"
SSH_KEY_PATH=""

GATEKEEPER_TOKEN=""
```

### 2. Install Python dependencies

pip install -r requirements.txt

### 3. Add the SSH key

cp final_assignment.pem scripts/

chmod 400 scripts/final_assignment.pem


### 4. Start the SSH agent

eval "$(ssh-agent -s)"
ssh-add "$SSH_KEY_PATH"
ssh-add -l

### 5. Run the full deployment

bash scripts/run_demo.sh

### 6. Destroy all AWS resources

bash scripts/clean_demo.sh