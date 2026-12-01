# aad-lab: two AI agents for AuthSec attribution tests

A small AWS lab with two AI agents that run on their own. They share **one IAM role** on purpose, so the lab can test whether AuthSec can tell them apart from AWS logs alone (CloudTrail, Route 53 Resolver DNS logs and VPC Flow Logs).

All data is fake. The agents never touch real customers or stock.

## Contents

- [What the agents do](#what-the-agents-do)
- [Architecture](#architecture)
- [Repository layout](#repository-layout)
- [Where to look in AWS](#where-to-look-in-aws)
- [Operating the lab](#operating-the-lab)
- [Configuration](#configuration)
- [Cost](#cost)
- [Troubleshooting](#troubleshooting)

## What the agents do

| | Agent 1: support-ticket reviewer | Agent 2: inventory planner |
|---|---|---|
| Runs on | EC2 VM `aad-lab-support-reviewer`, in a Docker container | ECS Fargate service `aad-lab-inventory-planner` |
| AI model | Amazon Bedrock, Nova Lite (`amazon.nova-lite-v1:0`), inside AWS | NVIDIA API, Mistral Large 4 (`mistralai/mistral-large-4-1t-a52b`), outside AWS |
| Reads | Case from DynamoDB, review guide from S3 | Stock item from DynamoDB, reorder policy from S3 |
| Writes | New JSON report to S3 each run | Updated stock record in DynamoDB each run |
| Log group | `/aad-lab/apps/ec2` | `/aad-lab/apps/ecs` |

Both agents run the **same image** (`aad-lab-agent:lab-v2`). The `LAB_WORKLOAD` variable (`ec2` or `ecs`) selects the job.

### Agent 1 loop (every 120 s)
1. Take the next case (`case-001` → `002` → `003` → `001` …).
2. `GetItem` the case from DynamoDB.
3. `GetObject` the review guide from S3.
4. Call Nova Lite through Bedrock `Converse`. The model must call the tool `save_review` (`summary`, `priority`, `follow_up`).
5. `PutObject` a report to `aad-lab/reports/ec2/<case>/<run>.json`.
6. Log `review_saved`.

### Agent 2 loop (every 120 s)
1. Take the next stock item (`inventory-001` → `002` → `003` → `001` …).
2. `GetItem` the stock record from DynamoDB.
3. `GetObject` the reorder policy from S3.
4. Call Mistral Large 4 over HTTPS. The model must call `record_decision` (`decision`, `recommended_quantity`, `reason`).
5. Check the answer against the policy. If the model is wrong, the code corrects it and logs `model_corrected`.
6. `UpdateItem` the stock record.
7. Log `inventory_decision_saved`.

**Reorder rule:** available = `on_hand + inbound`. If available is below 15, reorder up to 40. Otherwise hold.

| SKU | Available | Decision |
|---|---|---|
| DEMO-CABLE | 4 + 3 = 7 | reorder 33 |
| DEMO-STAND | 28 + 5 = 33 | hold |
| DEMO-SLEEVE | 8 + 6 = 14 | reorder 26 |

On first start each agent seeds six fake records and two policy files. It never overwrites existing records.

## Architecture

```mermaid
flowchart LR
  subgraph VPC["aad-lab-vpc 10.43.0.0/16 (no inbound)"]
    EC2["EC2: support reviewer"]
    ECS["Fargate: inventory planner"]
  end
  Role{{"AadLabSharedWorkloadRole<br/>(one role, two sessions)"}}
  EC2 -. assumes .-> Role
  ECS -. assumes .-> Role
  EC2 -->|GetItem / PutObject / Converse| DDB[(DynamoDB aad-lab-cases)]
  EC2 --> S3[(S3 aad-lab-test-*)]
  EC2 -->|Converse| BR[Bedrock Nova Lite]
  ECS -->|GetItem / UpdateItem| DDB
  ECS --> S3
  ECS -->|HTTPS 443, outside AWS| NV[NVIDIA API Mistral Large 4]
  NV -.->|key from Secrets Manager| ECS

  Role -.-> CT[(CloudTrail aad-test-cloudtrail)]
  VPC -.-> DNS[(DNS logs aad-test-dns)]
  VPC -.-> FL[(Flow logs aad-test-vpc-flows)]
```

**Why one role?** CloudTrail shows the same role name for both agents. The difference is the session name (the VM's instance ID for Agent 1, a random task ID for Agent 2). AuthSec has to separate them using that session, plus DNS and flow-log evidence.

**Why Agent 2's AI call leaves AWS?** CloudTrail only records AWS API calls, so the NVIDIA request is invisible there. It shows up only in DNS (`integrate.api.nvidia.com`) and VPC flow logs (port 443). That gap is intentional: it is the "AI outside the cloud account" case.

### Resources

| Resource | Name |
|---|---|
| Stack | `aad-lab` (CloudFormation, us-east-1) |
| S3 bucket | `aad-lab-test-<account>`: policies, reports, build zip |
| DynamoDB table | `aad-lab-cases` (key `id`) |
| ECR repository | `aad-lab-agent` (tag `lab-v2`) |
| Secret | `aad-lab/nvidia-api-key` |
| CodeBuild | `aad-lab-agent-build` (builds the image inside AWS) |
| ECS cluster / service | `aad-lab-cluster` / `aad-lab-inventory-planner` |
| EC2 instance | `aad-lab-support-reviewer` |
| Shared role | `AadLabSharedWorkloadRole` |
| Trail | `aad-test-trail` → log group `aad-test-cloudtrail` |
| DNS logging | `aad-test-dns` |
| Flow logs | `aad-test-vpc-flows` |

## Repository layout

```
.
├── README.md
├── .gitignore
├── app/                  Agent code, shared by both agents
│   ├── agent.py          Main loop, the two jobs, seeding, logging
│   ├── models.py         Bedrock and NVIDIA conversation clients
│   ├── Dockerfile        python:3.12-slim + boto3, runs as non-root
│   └── buildspec.yml     CodeBuild: builds and pushes lab-v2
├── infra/
│   └── stack.yaml        All AWS resources, IAM, logging, schedules
└── scripts/              PowerShell helpers (run from this folder)
    ├── deploy.ps1        Stack → secret → build → launch
    ├── start-lab.ps1     Start both agents, trail on, 1 h auto-stop
    ├── stop-lab.ps1      Stop both agents, trail off
    ├── verify.ps1        Print the evidence from every log source
    └── cleanup.ps1       Delete everything
```

## Where to look in AWS

Region: **us-east-1**. Start the lab, then wait about 5 minutes for app logs and about 15 minutes for CloudTrail.

| I want to see | Where |
|---|---|
| The two agents running | EC2 → `aad-lab-support-reviewer`; ECS → `aad-lab-cluster` → `aad-lab-inventory-planner` |
| What each agent reports | CloudWatch Logs → `/aad-lab/apps/ec2` and `/aad-lab/apps/ecs` |
| Reports produced | S3 → `aad-lab-test-<account>` → `aad-lab/reports/ec2/` |
| Stock decisions | DynamoDB → `aad-lab-cases` → items `inventory-*` (`decision`, `recommended_quantity`) |
| AWS API calls by session | Logs Insights on `aad-test-cloudtrail`, saved query `aad-lab/shared-role-sessions` |
| Hosts each agent contacted | Logs Insights on `aad-test-dns`, saved query `aad-lab/nvidia-dns` |
| Network connections | Logs Insights on `aad-test-vpc-flows`, saved query `aad-lab/flows-443` |

Run `.\scripts\verify.ps1` to print all of these in one place.

## Operating the lab

Prerequisites: PowerShell 5.1+, AWS CLI v2, and an AWS identity with permission to deploy the stack.

Run these from the repository root:

```powershell
.\scripts\start-lab.ps1          # start both agents (auto-stops after 1 hour)
.\scripts\verify.ps1             # check the results
.\scripts\stop-lab.ps1           # pause (agents off, trail off)
.\scripts\deploy.ps1             # first deploy, or to change code/infra
.\scripts\cleanup.ps1            # delete everything
```

**First deploy** runs `deploy.ps1`. It needs the NVIDIA key in `$env:NVIDIA_API_KEY` (or already stored in the secret). It creates the stack, puts the key into Secrets Manager, zips `app/` and uploads it, builds the image with CodeBuild, and launches both agents.

**Code changes:** the EC2 instance runs the image it pulled at boot. After changing `app/`, run `deploy.ps1` and replace the instance so it pulls the new image. The ECS service is updated automatically.

## Configuration

Set in `infra/stack.yaml`, or as environment variables on the agent:

| Variable | Default | Meaning |
|---|---|---|
| `LAB_WORKLOAD` | (required) | `ec2` runs the reviewer, `ecs` runs the planner |
| `LAB_BUCKET` | (required) | S3 bucket for policies and reports |
| `LAB_TABLE` | `aad-lab-cases` | DynamoDB table |
| `LAB_INTERVAL` | `120` | Seconds between runs |
| `BEDROCK_MODEL` | `amazon.nova-lite-v1:0` | Agent 1 model |
| `NVIDIA_MODEL` | `mistralai/mistral-large-4-1t-a52b` | Agent 2 model |
| `NVIDIA_API_KEY` | from Secrets Manager | Agent 2 key (never in code) |

## Cost

| State | Approximate cost |
|---|---|
| Stopped | about $1/month (one 8 GB disk, plus the secret) |
| Running | about $0.05/hour (VM, Fargate, two public IPs, CloudTrail management events, Bedrock) |

Guards: `start-lab.ps1` auto-stops after 1 hour; a nightly stop runs at 21:00 IST. The trail only records while the lab runs, because management-event copies cost money if left on. There is no NAT gateway, VPC endpoint or load balancer.

## Troubleshooting

| Symptom | Check |
|---|---|
| No `review_saved` | `/aad-lab/apps/ec2` for `run_error`; EC2 → Actions → Monitor → Get system log |
| No `inventory_decision_saved` | `/aad-lab/apps/ecs` for `run_error`; the ECS service's Events tab |
| CloudTrail query empty | Wait 15 minutes, and confirm `aad-test-trail` is logging |
| Agent 2 slow | Normal: Mistral Large 4 takes about 40 seconds per answer |

## Security notes

- The NVIDIA key is stored only in Secrets Manager. It is never written to code, the template or the logs.
- No inbound ports. The security group allows outbound HTTPS only. There is no SSH.
- The shared role is scoped to one table, one S3 prefix, one log group and one ECR repository.
- IMDSv2 is required on the VM.
- Rotate the NVIDIA key if it was ever pasted in a chat or ticket.

## Status and known limits

- Built and verified in AWS account `220171243705` in November 2026.
- Test data only. Two agents, six records.
- The lab is designed for testing attribution. It is not a production agent deployment.
