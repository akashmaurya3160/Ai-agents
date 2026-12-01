# Removes everything aad-lab created (back to $0).
param([string]$Region = "us-east-1", [string]$Stack = "aad-lab")
$ErrorActionPreference = "Continue"
$acct = aws sts get-caller-identity --query Account --output text

aws cloudtrail stop-logging --region $Region --name aad-test-trail 2>$null
foreach ($name in "aad-lab-auto-stop-vm", "aad-lab-auto-stop-ecs", "aad-lab-auto-stop-trail") {
    aws scheduler delete-schedule --region $Region --name $name 2>$null | Out-Null
}
foreach ($b in "aad-lab-test-$acct", "aad-lab-trail-$acct") {
    aws s3 rm "s3://$b" --recursive --region $Region --quiet 2>$null
}
aws cloudformation delete-stack --region $Region --stack-name $Stack
aws cloudformation wait stack-delete-complete --region $Region --stack-name $Stack
if ($LASTEXITCODE -ne 0) {
    aws cloudformation describe-stack-events --region $Region --stack-name $Stack `
        --query "StackEvents[?ResourceStatus=='DELETE_FAILED'].[LogicalResourceId,ResourceStatusReason]" --output text
}
# Secrets Manager keeps a deleted secret for 7 days unless forced.
aws secretsmanager delete-secret --region $Region --secret-id aad-lab/nvidia-api-key --force-delete-without-recovery 2>$null | Out-Null
Write-Host "Left over (empty = clean):"
aws resourcegroupstaggingapi get-resources --region $Region --tag-filters "Key=project,Values=aad-lab" `
    --query "ResourceTagMappingList[].ResourceARN" --output text
