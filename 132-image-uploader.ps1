param(
    [switch]$SelfTest,
    [switch]$SmokeTest,
    [switch]$ReconcileAll
)

$ErrorActionPreference = "Stop"
Add-Type -AssemblyName System.Net.Http

$ProjectUrl = "https://tbozucbxbevwaylizwkq.supabase.co"
$BucketName = "ebook-images"

function Get-UploadPlan {
    param(
        [Parameter(Mandatory = $true)]
        [string]$FilePath
    )

    $file = [System.IO.FileInfo]::new($FilePath)
    $match = [regex]::Match($file.Name, "^(?<number>\d{3})")
    if (-not $match.Success) {
        throw "파일명이 3자리 번호로 시작하지 않습니다."
    }

    $numberText = $match.Groups["number"].Value
    $number = [int]$numberText
    if ($number -lt 1 -or $number -gt 143) {
        throw "현재 페이지 번호는 001부터 143까지입니다."
    }

    $extension = $file.Extension.ToUpperInvariant()
    if ($extension -eq ".JPEG") {
        $extension = ".JPG"
    }
    if ($extension -notin @(".JPG")) {
        throw "현재 사이트와 일치하는 JPG/JPEG 파일만 업로드할 수 있습니다."
    }

    # Preserve existing 132 storage objects after insertion of page 006.
    if ($number -eq 6) {
        $folder = "ebook1"
        $storageName = "006_inserted_20260831$extension"
    } else {
        $originalNumber = if ($number -lt 6) { $number } else { $number - 1 }
        $folder = if ($originalNumber -le 100) { "ebook1" } else { "ebook2" }
        $storageName = "{0:D3}{1}" -f $originalNumber, $extension
    }

    [pscustomobject]@{
        SourcePath  = $file.FullName
        OriginalName = $file.Name
        PageNumber = $number
        Folder      = $folder
        StorageName = $storageName
        StoragePath = "$folder/$storageName"
        ContentType = switch ($extension) {
            ".JPG"  { "image/jpeg" }
            ".PNG"  { "image/png" }
            ".WEBP" { "image/webp" }
        }
    }
}

function Invoke-StorageUpload {
    param(
        [Parameter(Mandatory = $true)]
        [pscustomobject]$Plan,
        [Parameter(Mandatory = $true)]
        [string]$AdminKey,
        [Parameter(Mandatory = $true)]
        [System.Net.Http.HttpClient]$HttpClient,
        [byte[]]$Bytes
    )

    $uri = "$ProjectUrl/storage/v1/object/$BucketName/$($Plan.StoragePath)"
    $request = [System.Net.Http.HttpRequestMessage]::new(
        [System.Net.Http.HttpMethod]::Post,
        $uri
    )

    $response = $null
    try {
        [void]$request.Headers.TryAddWithoutValidation("apikey", $AdminKey)
        if (-not $AdminKey.StartsWith("sb_secret_")) {
            [void]$request.Headers.TryAddWithoutValidation(
                "Authorization",
                "Bearer $AdminKey"
            )
        }
        [void]$request.Headers.TryAddWithoutValidation("x-upsert", "true")

        if ($null -eq $Bytes) { $Bytes = [System.IO.File]::ReadAllBytes($Plan.SourcePath) }
        [void]$request.Headers.TryAddWithoutValidation("cache-control", "max-age=60")
        $content = [System.Net.Http.ByteArrayContent]::new($bytes)
        $content.Headers.ContentType =
            [System.Net.Http.Headers.MediaTypeHeaderValue]::new($Plan.ContentType)
        $request.Content = $content

        $response = $HttpClient.SendAsync($request).GetAwaiter().GetResult()
        $responseText = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()

        if (-not $response.IsSuccessStatusCode) {
            $message = "HTTP $([int]$response.StatusCode)"
            throw $message
        }
    } finally {
        if ($null -ne $response) { $response.Dispose() }
        $request.Dispose()
    }
}

function Get-ImageHash {
    param([byte[]]$Bytes)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash($Bytes))).Replace('-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
}

function Get-StorageBytes {
    param($Plan, [string]$AdminKey, [System.Net.Http.HttpClient]$HttpClient)
    # Use the authenticated download API; never try public access to private files.
    $nonce = [Guid]::NewGuid().ToString('N')
    $uri = "$ProjectUrl/storage/v1/object/authenticated/$BucketName/$($Plan.StoragePath)?cacheNonce=$nonce"
    $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, $uri)
    $response = $null
    try {
        [void]$request.Headers.TryAddWithoutValidation('apikey', $AdminKey)
        if (-not $AdminKey.StartsWith('sb_secret_')) {
            [void]$request.Headers.TryAddWithoutValidation('Authorization', "Bearer $AdminKey")
        }
        [void]$request.Headers.TryAddWithoutValidation('Cache-Control', 'no-cache')
        $response = $HttpClient.SendAsync($request).GetAwaiter().GetResult()
        if ($response.IsSuccessStatusCode) {
            $bytes = $response.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
            return [pscustomobject]@{ Exists = $true; Bytes = $bytes; Hash = (Get-ImageHash $bytes) }
        }
        $status = [int]$response.StatusCode
        $missing = $status -eq 404
        if ($status -eq 400) {
            try {
                $body = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json
                $missing = ($body.statusCode -eq '404' -or $body.code -eq 'NoSuchKey')
            } catch { $missing = $false }
        }
        if ($missing) { return [pscustomobject]@{ Exists = $false; Bytes = $null; Hash = '' } }
        throw "다운로드 HTTP $status - 권한 또는 연결을 확인하세요. 복구 완료로 처리하지 않았습니다."
    } finally {
        if ($null -ne $response) { $response.Dispose() }
        $request.Dispose()
    }
}

function Invoke-VerifiedImageSync {
    param($Plan, [string]$AdminKey, [System.Net.Http.HttpClient]$HttpClient, [string]$BackupRoot)
    # Read once so a file changed during an upload cannot pass the wrong comparison.
    $localBytes = [System.IO.File]::ReadAllBytes($Plan.SourcePath)
    $expectedHash = Get-ImageHash $localBytes
    $remote = Get-StorageBytes $Plan $AdminKey $HttpClient
    if ($remote.Exists -and $remote.Hash -eq $expectedHash) {
        return [pscustomobject]@{ Status = '일치 (변경 없음)'; Changed = $false; ExpectedHash = $expectedHash; BeforeHash = $remote.Hash; AfterHash = $remote.Hash }
    }
    if ($remote.Exists) {
        $backupPath = Join-Path $BackupRoot $Plan.StoragePath.Replace('/', [IO.Path]::DirectorySeparatorChar)
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($backupPath))
        if (Test-Path -LiteralPath $backupPath) { throw '백업 파일이 이미 있어 덮어쓰기를 중단했습니다.' }
        [IO.File]::WriteAllBytes($backupPath, $remote.Bytes)
    }
    Invoke-StorageUpload -Plan $Plan -AdminKey $AdminKey -HttpClient $HttpClient -Bytes $localBytes
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        $after = Get-StorageBytes $Plan $AdminKey $HttpClient
        if ($after.Exists -and $after.Hash -eq $expectedHash) {
            $status = if ($remote.Exists) { '복구 · 내용 일치 확인' } else { '추가 · 내용 일치 확인' }
            return [pscustomobject]@{ Status = $status; Changed = $true; ExpectedHash = $expectedHash; BeforeHash = $remote.Hash; AfterHash = $after.Hash }
        }
        if ($attempt -lt 3) { Start-Sleep -Milliseconds 750 }
    }
    throw '업로드 응답은 성공했지만 재다운로드한 내용이 다릅니다. 완료 처리하지 않았습니다. 잠시 후 다시 대조하세요.'
}

function Get-AllLocalPlans {
    param([string]$Root)
    $plans = @()
    foreach ($folder in @('ebook1', 'ebook2')) {
        $directory = Join-Path $Root $folder
        if (-not (Test-Path -LiteralPath $directory -PathType Container)) { throw "폴더가 없습니다: $directory" }
        foreach ($file in Get-ChildItem -LiteralPath $directory -File) {
            if ($file.Extension -match '^\.(jpg|jpeg)$') { $plans += Get-UploadPlan $file.FullName }
        }
    }
    if ($plans.Count -ne 143) { throw "132 원본은 143개여야 합니다. 현재 $($plans.Count)개입니다." }
    $plans = @($plans | Sort-Object PageNumber)
    for ($i = 0; $i -lt 143; $i++) {
        if ($plans[$i].PageNumber -ne $i + 1) { throw '누락 또는 중복 번호가 있습니다. 전체 복구를 시작하지 않았습니다.' }
    }
    return $plans
}


if ($SelfTest) {
    $cases = @(
        @{ Name = "005_약조제시간.JPG"; Expected = "ebook1/005.JPG" },
        @{ Name = "006.JPG"; Expected = "ebook1/006_inserted_20260831.JPG" },
        @{ Name = "007_퇴원체크리스트.JPG"; Expected = "ebook1/006.JPG" },
        @{ Name = "032_SVIP.jpg"; Expected = "ebook1/031.JPG" },
        @{ Name = "100.JPG"; Expected = "ebook1/099.JPG" },
        @{ Name = "101.JPG"; Expected = "ebook1/100.JPG" },
        @{ Name = "102_경장영양.JPG"; Expected = "ebook2/101.JPG" },
        @{ Name = "143.JPG"; Expected = "ebook2/142.JPG" }
    )

    foreach ($case in $cases) {
        $plan = Get-UploadPlan -FilePath (
            Join-Path $PSScriptRoot $case.Name
        )
        if ($plan.StoragePath -ne $case.Expected) {
            throw "$($case.Name): $($plan.StoragePath) != $($case.Expected)"
        }
    }

    try {
        Get-UploadPlan -FilePath (Join-Path $PSScriptRoot "혈액투석.JPG")
        throw "잘못된 파일명이 거부되지 않았습니다."
    } catch {
        if ($_.Exception.Message -eq "잘못된 파일명이 거부되지 않았습니다.") {
            throw
        }
    }

    Write-Output "SELF_TEST_OK"
    exit 0
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$form = [System.Windows.Forms.Form]::new()
$form.Text = "132병동 이미지 대조·복구 - 2026-08-31 내용 검증본"
$form.StartPosition = "CenterScreen"
$form.Size = [System.Drawing.Size]::new(860, 690)
$form.MinimumSize = [System.Drawing.Size]::new(760, 620)
$form.BackColor = [System.Drawing.Color]::FromArgb(247, 248, 250)
$form.Font = [System.Drawing.Font]::new("맑은 고딕", 9)

$title = [System.Windows.Forms.Label]::new()
$title.Text = "132 이미지 내용 대조·복구"
$title.Font = [System.Drawing.Font]::new("맑은 고딕", 18, [System.Drawing.FontStyle]::Bold)
$title.ForeColor = [System.Drawing.Color]::FromArgb(27, 42, 74)
$title.AutoSize = $true
$title.Location = [System.Drawing.Point]::new(24, 18)
$form.Controls.Add($title)

$description = [System.Windows.Forms.Label]::new()
$description.Text = "USB 원본과 실제 서버 파일을 대조합니다. 다른 파일만 백업 후 복구합니다."
$description.AutoSize = $true
$description.ForeColor = [System.Drawing.Color]::FromArgb(80, 88, 105)
$description.Location = [System.Drawing.Point]::new(27, 57)
$form.Controls.Add($description)

$keyLabel = [System.Windows.Forms.Label]::new()
$keyLabel.Text = "Supabase 관리자 키"
$keyLabel.AutoSize = $true
$keyLabel.Font = [System.Drawing.Font]::new("맑은 고딕", 9, [System.Drawing.FontStyle]::Bold)
$keyLabel.Location = [System.Drawing.Point]::new(27, 91)
$form.Controls.Add($keyLabel)

$keyBox = [System.Windows.Forms.TextBox]::new()
$keyBox.Location = [System.Drawing.Point]::new(27, 114)
$keyBox.Size = [System.Drawing.Size]::new(665, 27)
$keyBox.Anchor = "Top,Left,Right"
$keyBox.UseSystemPasswordChar = $true
$form.Controls.Add($keyBox)

$showKey = [System.Windows.Forms.CheckBox]::new()
$showKey.Text = "표시"
$showKey.AutoSize = $true
$showKey.Location = [System.Drawing.Point]::new(706, 116)
$showKey.Anchor = "Top,Right"
$showKey.Add_CheckedChanged({
    $keyBox.UseSystemPasswordChar = -not $showKey.Checked
})
$form.Controls.Add($showKey)

$selectButton = [System.Windows.Forms.Button]::new()
$selectButton.Text = "이미지 파일 선택"
$selectButton.Location = [System.Drawing.Point]::new(27, 158)
$selectButton.Size = [System.Drawing.Size]::new(150, 38)
$selectButton.BackColor = [System.Drawing.Color]::FromArgb(27, 42, 74)
$selectButton.ForeColor = [System.Drawing.Color]::White
$selectButton.FlatStyle = "Flat"
$selectButton.FlatAppearance.BorderSize = 0
$form.Controls.Add($selectButton)

$selectionLabel = [System.Windows.Forms.Label]::new()
$selectionLabel.Text = "선택된 파일 없음"
$selectionLabel.AutoSize = $true
$selectionLabel.ForeColor = [System.Drawing.Color]::FromArgb(80, 88, 105)
$selectionLabel.Location = [System.Drawing.Point]::new(397, 169)
$form.Controls.Add($selectionLabel)

$list = [System.Windows.Forms.ListView]::new()
$list.Location = [System.Drawing.Point]::new(27, 211)
$list.Size = [System.Drawing.Size]::new(790, 310)
$list.Anchor = "Top,Bottom,Left,Right"
$list.View = "Details"
$list.FullRowSelect = $true
$list.GridLines = $true
$list.HideSelection = $false
[void]$list.Columns.Add("원본 파일명", 360)
[void]$list.Columns.Add("저장 위치", 210)
[void]$list.Columns.Add("상태", 190)
$form.Controls.Add($list)

$progress = [System.Windows.Forms.ProgressBar]::new()
$progress.Location = [System.Drawing.Point]::new(27, 535)
$progress.Size = [System.Drawing.Size]::new(790, 20)
$progress.Anchor = "Bottom,Left,Right"
$form.Controls.Add($progress)

$summary = [System.Windows.Forms.Label]::new()
$summary.Text = "파일을 선택해 주세요."
$summary.AutoSize = $true
$summary.Location = [System.Drawing.Point]::new(27, 567)
$summary.Anchor = "Bottom,Left"
$form.Controls.Add($summary)

$uploadButton = [System.Windows.Forms.Button]::new()
$uploadButton.Text = "대조·복구 시작"
$uploadButton.Location = [System.Drawing.Point]::new(667, 560)
$uploadButton.Size = [System.Drawing.Size]::new(150, 42)
$uploadButton.Anchor = "Bottom,Right"
$uploadButton.BackColor = [System.Drawing.Color]::FromArgb(200, 155, 92)
$uploadButton.ForeColor = [System.Drawing.Color]::FromArgb(15, 27, 48)
$uploadButton.FlatStyle = "Flat"
$uploadButton.FlatAppearance.BorderSize = 0
$uploadButton.Font = [System.Drawing.Font]::new(
    "맑은 고딕",
    10,
    [System.Drawing.FontStyle]::Bold
)
$form.Controls.Add($uploadButton)

$notice = [System.Windows.Forms.Label]::new()
$notice.Text = "132 전용 · 기존 저장 주소 자동 연결 · 재다운로드 SHA-256 일치 확인 후에만 성공 표시"
$notice.AutoSize = $true
$notice.ForeColor = [System.Drawing.Color]::FromArgb(80, 88, 105)
$notice.Location = [System.Drawing.Point]::new(27, 617)
$notice.Anchor = "Bottom,Left"
$form.Controls.Add($notice)

$script:selectedPlans = @()

$allButton = [System.Windows.Forms.Button]::new()
$allButton.Text = "USB 143장 자동 선택"
$allButton.Location = [System.Drawing.Point]::new(187, 158)
$allButton.Size = [System.Drawing.Size]::new(195, 38)
$form.Controls.Add($allButton)
$allButton.Add_Click({
    try {
        $allPlans = @(Get-AllLocalPlans -Root $PSScriptRoot)
        $list.Items.Clear()
        $script:selectedPlans = $allPlans
        foreach ($plan in $allPlans) {
            $item = [System.Windows.Forms.ListViewItem]::new($plan.OriginalName)
            [void]$item.SubItems.Add($plan.StoragePath)
            [void]$item.SubItems.Add("대조 대기")
            $item.Tag = $plan
            [void]$list.Items.Add($item)
        }
        $selectionLabel.Text = "132 원본 143개 선택"
        $summary.Text = "관리자 키 입력 후 대조·복구 시작을 누르세요."
        $progress.Value = 0
    } catch {
        [void][System.Windows.Forms.MessageBox]::Show($_.Exception.Message, "원본 확인 필요", "OK", "Warning")
    }
})

$selectButton.Add_Click({
    $dialog = [System.Windows.Forms.OpenFileDialog]::new()
    $dialog.Title = "업로드할 교육자료 이미지를 선택하세요"
    $dialog.Filter = "JPG 이미지|*.jpg;*.jpeg"
    $dialog.Multiselect = $true

    if ($dialog.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) {
        return
    }

    $list.Items.Clear()
    $script:selectedPlans = @()

    foreach ($path in $dialog.FileNames) {
        try {
            $plan = Get-UploadPlan -FilePath $path
            $script:selectedPlans += $plan
            $item = [System.Windows.Forms.ListViewItem]::new($plan.OriginalName)
            [void]$item.SubItems.Add($plan.StoragePath)
            [void]$item.SubItems.Add("대기")
            $item.Tag = $plan
            [void]$list.Items.Add($item)
        } catch {
            $fileName = [System.IO.Path]::GetFileName($path)
            $item = [System.Windows.Forms.ListViewItem]::new($fileName)
            [void]$item.SubItems.Add("-")
            [void]$item.SubItems.Add("실패: $($_.Exception.Message)")
            $item.ForeColor = [System.Drawing.Color]::Firebrick
            [void]$list.Items.Add($item)
        }
    }

    $selectionLabel.Text = "$($dialog.FileNames.Count)개 선택 / 업로드 가능 $($script:selectedPlans.Count)개"
    $summary.Text = "관리자 키를 입력한 뒤 대조·복구 시작을 누르세요."
    $progress.Value = 0
})

$uploadButton.Add_Click({
    $adminKey = $keyBox.Text.Trim()
    if (-not $adminKey) {
        [System.Windows.Forms.MessageBox]::Show(
            "Supabase 관리자 키를 입력해 주세요.",
            "관리자 키 필요",
            "OK",
            "Warning"
        )
        return
    }

    if ($script:selectedPlans.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show(
            "업로드할 이미지 파일을 먼저 선택해 주세요.",
            "파일 선택 필요",
            "OK",
            "Warning"
        )
        return
    }

    $duplicates = @($script:selectedPlans | Group-Object StoragePath | Where-Object Count -gt 1)
    if ($duplicates.Count -gt 0) {
        [void][System.Windows.Forms.MessageBox]::Show("같은 페이지 번호가 중복 선택되었습니다. 파일을 다시 선택하세요.", "중복 번호", "OK", "Warning")
        return
    }
    try {
        $backupRoot = Join-Path $PSScriptRoot ("_132-image-repair-backups/" + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [Guid]::NewGuid().ToString('N').Substring(0,8))
        [void][IO.Directory]::CreateDirectory($backupRoot)
    } catch {
        [void][System.Windows.Forms.MessageBox]::Show("USB에 백업 폴더를 만들 수 없어 시작하지 않았습니다.", "백업 위치 확인", "OK", "Warning")
        return
    }
    $records = [System.Collections.Generic.List[object]]::new()
    $allButton.Enabled = $false
    $form.ControlBox = $false
    $selectButton.Enabled = $false
    $uploadButton.Enabled = $false
    $keyBox.Enabled = $false
    $showKey.Enabled = $false
    $progress.Minimum = 0
    $progress.Maximum = $script:selectedPlans.Count
    $progress.Value = 0

    $successCount = 0
    $failureCount = 0
    $changedCount = 0
    $client = [System.Net.Http.HttpClient]::new()
    $client.Timeout = [TimeSpan]::FromSeconds(60)

    try {
        foreach ($item in $list.Items) {
            if (-not $item.Tag) {
                continue
            }

            $plan = $item.Tag
            $item.SubItems[2].Text = "실제 이미지 대조 중..."
            $item.ForeColor = [System.Drawing.Color]::FromArgb(27, 42, 74)
            $item.EnsureVisible()
            [System.Windows.Forms.Application]::DoEvents()

            try {
                $result = Invoke-VerifiedImageSync -Plan $plan -AdminKey $adminKey -HttpClient $client -BackupRoot $backupRoot
                $item.SubItems[2].Text = $result.Status
                if ($result.Changed) { $changedCount++ }
                $records.Add([pscustomobject]@{ Page = $plan.PageNumber; File = $plan.OriginalName; StoragePath = $plan.StoragePath; Status = $result.Status; ExpectedSHA256 = $result.ExpectedHash; BeforeSHA256 = $result.BeforeHash; AfterSHA256 = $result.AfterHash })
                $item.ForeColor = [System.Drawing.Color]::ForestGreen
                $successCount++
            } catch {
                $item.SubItems[2].Text = "실패: $($_.Exception.Message)"
                $item.ForeColor = [System.Drawing.Color]::Firebrick
                $failureCount++
                $records.Add([pscustomobject]@{ Page = $plan.PageNumber; File = $plan.OriginalName; StoragePath = $plan.StoragePath; Status = $_.Exception.Message; ExpectedSHA256 = ''; BeforeSHA256 = ''; AfterSHA256 = '' })
                if ($_.Exception.Message -match 'HTTP (401|403)') { break }
            }

            $progress.Value = [Math]::Min(
                $progress.Maximum,
                $successCount + $failureCount
            )
            $summary.Text = "진행: 성공 $successCount개 / 실패 $failureCount개"
            [System.Windows.Forms.Application]::DoEvents()
        }
    } finally {
        try { $records | Export-Csv -LiteralPath (Join-Path $backupRoot 'comparison.csv') -NoTypeInformation -Encoding UTF8 }
        catch { [void][System.Windows.Forms.MessageBox]::Show("결과 보고서를 저장하지 못했습니다. 화면의 실패 항목을 확인하세요.", "보고서 저장 실패") }
        $client.Dispose()
        $adminKey = $null
        $keyBox.Clear()
        $allButton.Enabled = $true
        $form.ControlBox = $true
        $selectButton.Enabled = $true
        $uploadButton.Enabled = $true
        $keyBox.Enabled = $true
        $showKey.Enabled = $true
    }

    $summary.Text = "대조 $successCount/$($script:selectedPlans.Count) · 복구 $changedCount · 실패 $failureCount"
    if ($failureCount -eq 0 -and $successCount -eq $script:selectedPlans.Count) {
        [System.Windows.Forms.MessageBox]::Show(
            "선택한 $successCount개 모두 USB 원본과 서버 파일의 내용이 일치합니다. 복구 $changedCount개. 창을 닫은 뒤 ebook을 새로고침하세요.",
            "실제 이미지 내용 검증 완료",
            "OK",
            "Information"
        )
    } else {
        [System.Windows.Forms.MessageBox]::Show(
            "성공 $successCount개, 실패 $failureCount개입니다.`n실패한 파일은 목록의 상태 열에서 확인하세요.",
            "업로드 결과",
            "OK",
            "Warning"
        )
    }
})

if ($ReconcileAll) { $form.Add_Shown({ $allButton.PerformClick() }) }

if ($SmokeTest) {
    Write-Output "GUI_SMOKE_TEST_OK"
    $form.Dispose()
    exit 0
}

[void]$form.ShowDialog()
