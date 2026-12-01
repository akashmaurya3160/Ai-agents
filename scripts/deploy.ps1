# Deploys aad-lab end to end:
#   stack (infra) -> NVIDIA key into Secrets Manager -> CodeBuild builds aad-lab-agent:lab-v2
#   -> EC2 support reviewer + ECS Fargate inventory planner -> 1-hour auto-stop.
# Usage: .\scripts\deploy.ps1            (NVIDIA key from $env:NVIDIA_API_KEY, else the existing aad-lab/nvidia-api-key secret)
param([string]$Region = "us-east-1", [string]$Stack = "aad-lab", [double]$Hours = 1)
$ErrorActionPreference = "Continue"   # PS 5.1 turns native stderr into terminating errors under "Stop"
$root = Split-Path $PSScriptRoot -Parent
function Invoke-Checked { param([scriptblock]$b) & $b; if ($LASTEXITCODE -ne 0) { throw "failed: $b" } }
function Get-Outputs {
    $o = @{}
    (aws cloudformation describe-stacks --region $Region --stack-name $Stack --query "Stacks[0].Outputs" | ConvertFrom-Json) |
        ForEach-Object { $o[$_.OutputKey] = $_.OutputValue }
    $o
}
function Deploy-Stack([string]$compute) {
    Invoke-Checked { aws cloudformation deploy --region $Region --stack-name $Stack `
        --template-file "$root\infra\stack.yaml" --capabilities CAPABILITY_NAMED_IAM `
        --parameter-overrides "DeployCompute=$compute" "EcsDesiredCount=1" "TrailLogging=true" `
        --tags "project=aad-lab" --no-fail-on-empty-changeset }
}

$key = $env:NVIDIA_API_KEY
if (-not $key) {
    $key = aws secretsmanager get-secret-value --region $Region --secret-id aad-lab/nvidia-api-key --query SecretString --output text 2>$null
}
if (-not $key) { throw "Set `$env:NVIDIA_API_KEY first" }

aws ecr describe-images --region $Region --repository-name aad-lab-agent --image-ids imageTag=lab-v2 2>$null | Out-Null
$imageExists = ($LASTEXITCODE -eq 0)

Write-Host "== 1/5 CloudFormation (infra; compute=$imageExists)"
Deploy-Stack ($imageExists.ToString().ToLower())
$out = Get-Outputs

Write-Host "== 2/5 NVIDIA key -> Secrets Manager aad-lab/nvidia-api-key"
$kfile = Join-Path $env:TEMP "aad-lab-key.txt"
[IO.File]::WriteAllText($kfile, $key.Trim())   # no BOM, no newline: the secret is the raw key
Invoke-Checked { aws secretsmanager put-secret-value --region $Region --secret-id $out.SecretArn `
    --secret-string "file://$kfile" | Out-Null }
Remove-Item $kfile

Write-Host "== 3/5 Upload build source (agent.py, models.py, Dockerfile, buildspec.yml at zip root)"
$zip = Join-Path $env:TEMP "aws-agent-lab.zip"
if (Test-Path $zip) { Remove-Item $zip }
Invoke-Checked { python -c "import zipfile,sys,os; z=zipfile.ZipFile(sys.argv[2],'w',zipfile.ZIP_DEFLATED); [z.write(os.path.join(sys.argv[1],f),f) for f in ('agent.py','models.py','Dockerfile','buildspec.yml')]; z.close()" "$root\app" $zip }
Invoke-Checked { aws s3 cp $zip "s3://$($out.Bucket)/build/aws-agent-lab.zip" --region $Region --only-show-errors }

Write-Host "== 4/5 CodeBuild -> ECR aad-lab-agent:lab-v2"
$buildId = aws codebuild start-build --region $Region --project-name $out.BuildProject --query "build.id" --output text
if (-not $buildId) { throw "could not start build" }
for ($i = 0; $i -lt 60; $i++) {
    Start-Sleep 15
    $st = aws codebuild batch-get-builds --region $Region --ids $buildId --query "builds[0].buildStatus" --output text
    Write-Host "   build: $st"
    if ($st -ne "IN_PROGRESS") { break }
}
if ($st -ne "SUCCEEDED") { throw "CodeBuild $st - see log group /aws/codebuild/aad-lab-agent-build" }

Write-Host "== 5/5 Launch EC2 support reviewer + ECS Fargate inventory planner"
Deploy-Stack "true"
$out = Get-Outputs
if ($imageExists) {
    Invoke-Checked { aws ecs update-service --region $Region --cluster $out.Cluster --service $out.ServiceName `
        --force-new-deployment | Out-Null }
    Write-Warning "EC2 runs the image it pulled at first launch. To roll out new code there, replace the instance (see README)."
}
aws ecs wait services-stable --region $Region --cluster $out.Cluster --services $out.ServiceName
aws ecs describe-services --region $Region --cluster $out.Cluster --services $out.ServiceName `
    --query "services[0].[serviceName,status,runningCount,desiredCount]" --output text

& "$PSScriptRoot\start-lab.ps1" -Region $Region -Stack $Stack -Hours $Hours
Write-Host "`nDone. First results appear within ~3 minutes. Check them with: .\scripts\verify.ps1"
