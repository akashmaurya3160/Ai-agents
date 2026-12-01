# Starts both agents and the trail, and schedules an automatic stop after -Hours (default 1).
#   .\scripts\start-lab.ps1          .\scripts\start-lab.ps1 -Hours 2
param([string]$Region = "us-east-1", [string]$Stack = "aad-lab", [double]$Hours = 1)
$ErrorActionPreference = "Continue"
$out = @{}
(aws cloudformation describe-stacks --region $Region --stack-name $Stack --query "Stacks[0].Outputs" | ConvertFrom-Json) |
    ForEach-Object { $out[$_.OutputKey] = $_.OutputValue }

aws cloudtrail start-logging --region $Region --name aad-test-trail
Write-Host "CloudTrail aad-test-trail: logging"
aws ec2 start-instances --region $Region --instance-ids $out.InstanceId --query "StartingInstances[0].CurrentState.Name" --output text
aws ecs update-service --region $Region --cluster $out.Cluster --service $out.ServiceName --desired-count 1 `
    --query "service.[serviceName,desiredCount]" --output text

$at = [DateTime]::UtcNow.AddHours($Hours).ToString("yyyy-MM-ddTHH:mm:ss")
$targets = @{
    "aad-lab-auto-stop-vm"    = @{ Arn = "arn:aws:scheduler:::aws-sdk:ec2:stopInstances"; Input = (@{ InstanceIds = @($out.InstanceId) } | ConvertTo-Json -Compress) }
    "aad-lab-auto-stop-ecs"   = @{ Arn = "arn:aws:scheduler:::aws-sdk:ecs:updateService"; Input = (@{ Cluster = $out.Cluster; Service = $out.ServiceName; DesiredCount = 0 } | ConvertTo-Json -Compress) }
    "aad-lab-auto-stop-trail" = @{ Arn = "arn:aws:scheduler:::aws-sdk:cloudtrail:stopLogging"; Input = '{"Name":"aad-test-trail"}' }
}
$ok = $true
foreach ($name in $targets.Keys) {
    aws scheduler delete-schedule --region $Region --name $name 2>$null | Out-Null
    $t = $targets[$name]; $t.RoleArn = $out.SchedulerRoleArn
    $tfile = Join-Path $env:TEMP "$name.json"; ($t | ConvertTo-Json -Compress) | Out-File -Encoding ascii $tfile
    aws scheduler create-schedule --region $Region --name $name --schedule-expression "at($at)" `
        --schedule-expression-timezone UTC --flexible-time-window Mode=OFF --target "file://$tfile" `
        --action-after-completion DELETE | Out-Null
    if ($LASTEXITCODE -ne 0) { $ok = $false }
}
if (-not $ok) { Write-Warning "auto-stop not fully scheduled - run stop-lab.ps1 when done!" }

aws ec2 wait instance-running --region $Region --instance-ids $out.InstanceId
Write-Host "Lab running. Auto-stop at $at UTC ($Hours h). Agents act every 2 minutes. Stop earlier: .\scripts\stop-lab.ps1"
