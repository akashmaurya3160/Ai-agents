# Pauses the lab: stops the EC2 instance, scales ECS to 0 and stops the trail.
# While paused you pay only for the 8 GB disk (~$0.02/day) and the Secrets Manager secret (~$0.013/day).
param([string]$Region = "us-east-1", [string]$Stack = "aad-lab")
$ErrorActionPreference = "Continue"
$out = @{}
(aws cloudformation describe-stacks --region $Region --stack-name $Stack --query "Stacks[0].Outputs" | ConvertFrom-Json) |
    ForEach-Object { $out[$_.OutputKey] = $_.OutputValue }

aws ecs update-service --region $Region --cluster $out.Cluster --service $out.ServiceName --desired-count 0 `
    --query "service.[serviceName,desiredCount]" --output text
aws ec2 stop-instances --region $Region --instance-ids $out.InstanceId --query "StoppingInstances[0].CurrentState.Name" --output text
aws cloudtrail stop-logging --region $Region --name aad-test-trail
Write-Host "CloudTrail aad-test-trail: stopped"
foreach ($name in "aad-lab-auto-stop-vm", "aad-lab-auto-stop-ecs", "aad-lab-auto-stop-trail") {
    aws scheduler delete-schedule --region $Region --name $name 2>$null | Out-Null
}
Write-Host "Lab paused. Start again with .\scripts\start-lab.ps1"
