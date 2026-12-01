# Shows the evidence from spec section 5 for the last -Minutes (default 60):
# app logs, S3 reports, DynamoDB decisions, CloudTrail sessions, DNS lookups, VPC flows, and each workload's IP/ENI.
param([string]$Region = "us-east-1", [string]$Stack = "aad-lab", [int]$Minutes = 60)
$ErrorActionPreference = "Continue"
$out = @{}
(aws cloudformation describe-stacks --region $Region --stack-name $Stack --query "Stacks[0].Outputs" | ConvertFrom-Json) |
    ForEach-Object { $out[$_.OutputKey] = $_.OutputValue }
$end = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
$start = $end - $Minutes * 60

function Invoke-Insights([string]$group, [string]$query) {
    $qfile = Join-Path $env:TEMP "aad-lab-query.txt"
    [IO.File]::WriteAllText($qfile, $query)
    $id = aws logs start-query --region $Region --log-group-name $group --start-time $start --end-time $end `
        --query-string "file://$qfile" --query queryId --output text
    if (-not $id) { return }
    for ($i = 0; $i -lt 30; $i++) {
        Start-Sleep 2
        $r = aws logs get-query-results --region $Region --query-id $id | ConvertFrom-Json
        if ($r.status -in "Complete", "Failed", "Cancelled") { break }
    }
    $r.results | ForEach-Object {
        $row = [ordered]@{}
        $_ | Where-Object { $_.field -ne "@ptr" } | ForEach-Object { $row[$_.field] = $_.value }
        [pscustomobject]$row
    }
}

Write-Host "== Workload identities (match these to DNS srcaddr and flow-log ENI)" -ForegroundColor Cyan
aws ec2 describe-instances --region $Region --instance-ids $out.InstanceId `
    --query "Reservations[0].Instances[0].{workload:'ec2',state:State.Name,private_ip:PrivateIpAddress,eni:NetworkInterfaces[0].NetworkInterfaceId}" --output table
$task = aws ecs list-tasks --region $Region --cluster $out.Cluster --service-name $out.ServiceName --query "taskArns[0]" --output text
if ($task -and $task -ne "None") {
    aws ecs describe-tasks --region $Region --cluster $out.Cluster --tasks $task `
        --query "tasks[0].{workload:'ecs',status:lastStatus,private_ip:containers[0].networkInterfaces[0].privateIpv4Address,eni:attachments[0].details[?name=='networkInterfaceId']|[0].value}" --output table
} else { Write-Host "ECS: no running task" }

Write-Host "`n== App logs: /aad-lab/apps/ec2 and /aad-lab/apps/ecs" -ForegroundColor Cyan
foreach ($g in "/aad-lab/apps/ec2", "/aad-lab/apps/ecs") {
    Write-Host "-- $g"
    Invoke-Insights $g 'fields @timestamp, event, run_id, case_id, object_key, sku, decision, recommended_quantity, error
| filter event in ["review_saved", "inventory_decision_saved", "model_corrected", "run_error"]
| sort @timestamp desc | limit 6' | Format-Table -AutoSize | Out-String -Width 250 | Write-Host
}

Write-Host "== S3 reports (EC2 agent output)" -ForegroundColor Cyan
aws s3 ls "s3://$($out.Bucket)/aad-lab/reports/ec2/" --recursive --region $Region | Select-Object -Last 5

Write-Host "`n== DynamoDB inventory decisions (ECS agent output)" -ForegroundColor Cyan
foreach ($id in "inventory-001", "inventory-002", "inventory-003") {
    $kf = Join-Path $env:TEMP "aad-lab-key.json"; ('{"id":{"S":"' + $id + '"}}') | Out-File -Encoding ascii $kf
    aws dynamodb get-item --region $Region --table-name $out.Table --key "file://$kf" `
        --query "Item.[id.S,sku.S,available.N,decision.S,recommended_quantity.N,decision_run_id.S]" --output text
}

Write-Host "`n== CloudTrail aad-test-cloudtrail: calls per assumed-role session (delivery lags ~5-15 min)" -ForegroundColor Cyan
Invoke-Insights "aad-test-cloudtrail" 'fields @timestamp, eventName, userIdentity.arn, sourceIPAddress
| filter userIdentity.sessionContext.sessionIssuer.userName = "AadLabSharedWorkloadRole"
| filter eventName in ["Converse", "InvokeModel", "GetItem", "GetObject", "PutObject", "UpdateItem"]
| stats count(*) as calls by userIdentity.arn, eventName
| sort userIdentity.arn asc' | Format-Table -AutoSize | Out-String -Width 250 | Write-Host

Write-Host "== DNS aad-test-dns: model / AWS endpoint lookups by source IP" -ForegroundColor Cyan
Invoke-Insights "aad-test-dns" 'filter query_name like /nvidia|bedrock|dynamodb|s3\./
| stats count(*) as lookups by query_name, srcaddr | sort srcaddr, lookups desc' | Format-Table -AutoSize | Out-String -Width 250 | Write-Host

Write-Host "== VPC flows aad-test-vpc-flows: ACCEPT on port 443 by ENI" -ForegroundColor Cyan
Invoke-Insights "aad-test-vpc-flows" 'filter dstPort = 443 and action = "ACCEPT"
| stats count(*) as flows, sum(bytes) as total_bytes by interfaceId, srcAddr | sort flows desc' | Format-Table -AutoSize | Out-String -Width 250 | Write-Host
