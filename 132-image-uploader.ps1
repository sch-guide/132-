param(
    [switch]$SelfTest,
    [switch]$SmokeTest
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
    if ($extension -notin @(".JPG", ".PNG", ".WEBP")) {
        throw "JPG, JPEG, PNG, WEBP 파일만 업로드할 수 있습니다."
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
        [System.Net.Http.HttpClient]$HttpClient
    )

    $uri = "$ProjectUrl/storage/v1/object/$BucketName/$($Plan.StoragePath)"
    $request = [System.Net.Http.HttpRequestMessage]::new(
        [System.Net.Http.HttpMethod]::Post,
        $uri
    )

    try {
        [void]$request.Headers.TryAddWithoutValidation("apikey", $AdminKey)
        if (-not $AdminKey.StartsWith("sb_secret_")) {
            [void]$request.Headers.TryAddWithoutValidation(
                "Authorization",
                "Bearer $AdminKey"
            )
        }
        [void]$request.Headers.TryAddWithoutValidation("x-upsert", "true")

        $bytes = [System.IO.File]::ReadAllBytes($Plan.SourcePath)
        $content = [System.Net.Http.ByteArrayContent]::new($bytes)
        $content.Headers.ContentType =
            [System.Net.Http.Headers.MediaTypeHeaderValue]::new($Plan.ContentType)
        $request.Content = $content

        $response = $HttpClient.SendAsync($request).GetAwaiter().GetResult()
        $responseText = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()

        if (-not $response.IsSuccessStatusCode) {
            $message = "HTTP $([int]$response.StatusCode)"
            if ($responseText) {
                try {
                    $json = $responseText | ConvertFrom-Json
                    if ($json.message) {
                        $message = "$message - $($json.message)"
                    } elseif ($json.error) {
                        $message = "$message - $($json.error)"
                    }
                } catch {
                    $message = "$message - $responseText"
                }
            }
            throw $message
        }
    } finally {
        $request.Dispose()
    }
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
$form.Text = "132병동 이미지 업로드 - 2026-08-31 번호 수정본"
$form.StartPosition = "CenterScreen"
$form.Size = [System.Drawing.Size]::new(860, 690)
$form.MinimumSize = [System.Drawing.Size]::new(760, 620)
$form.BackColor = [System.Drawing.Color]::FromArgb(247, 248, 250)
$form.Font = [System.Drawing.Font]::new("맑은 고딕", 9)

$title = [System.Windows.Forms.Label]::new()
$title.Text = "교육자료 이미지 일괄 업로드"
$title.Font = [System.Drawing.Font]::new("맑은 고딕", 18, [System.Drawing.FontStyle]::Bold)
$title.ForeColor = [System.Drawing.Color]::FromArgb(27, 42, 74)
$title.AutoSize = $true
$title.Location = [System.Drawing.Point]::new(24, 18)
$form.Controls.Add($title)

$description = [System.Windows.Forms.Label]::new()
$description.Text = "132병동 전용 (ebook-images) · 번호 수정 후 파일만 선택하세요."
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
$selectionLabel.Location = [System.Drawing.Point]::new(193, 169)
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
$uploadButton.Text = "일괄 업로드"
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
$notice.Text = "001~100 → ebook1  |  101 이상 → ebook2  |  같은 번호는 새 이미지로 덮어씁니다."
$notice.AutoSize = $true
$notice.ForeColor = [System.Drawing.Color]::FromArgb(80, 88, 105)
$notice.Location = [System.Drawing.Point]::new(27, 617)
$notice.Anchor = "Bottom,Left"
$form.Controls.Add($notice)

$script:selectedPlans = @()

$selectButton.Add_Click({
    $dialog = [System.Windows.Forms.OpenFileDialog]::new()
    $dialog.Title = "업로드할 교육자료 이미지를 선택하세요"
    $dialog.Filter = "이미지 파일|*.jpg;*.jpeg;*.png;*.webp|모든 파일|*.*"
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
    $summary.Text = "관리자 키를 입력한 뒤 일괄 업로드를 누르세요."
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

    $selectButton.Enabled = $false
    $uploadButton.Enabled = $false
    $keyBox.Enabled = $false
    $showKey.Enabled = $false
    $progress.Minimum = 0
    $progress.Maximum = $script:selectedPlans.Count
    $progress.Value = 0

    $successCount = 0
    $failureCount = 0
    $client = [System.Net.Http.HttpClient]::new()
    $client.Timeout = [TimeSpan]::FromMinutes(5)

    try {
        foreach ($item in $list.Items) {
            if (-not $item.Tag) {
                continue
            }

            $plan = $item.Tag
            $item.SubItems[2].Text = "업로드 중..."
            $item.ForeColor = [System.Drawing.Color]::FromArgb(27, 42, 74)
            $item.EnsureVisible()
            [System.Windows.Forms.Application]::DoEvents()

            try {
                Invoke-StorageUpload `
                    -Plan $plan `
                    -AdminKey $adminKey `
                    -HttpClient $client
                $item.SubItems[2].Text = "성공"
                $item.ForeColor = [System.Drawing.Color]::ForestGreen
                $successCount++
            } catch {
                $item.SubItems[2].Text = "실패: $($_.Exception.Message)"
                $item.ForeColor = [System.Drawing.Color]::Firebrick
                $failureCount++
            }

            $progress.Value = [Math]::Min(
                $progress.Maximum,
                $successCount + $failureCount
            )
            $summary.Text = "진행: 성공 $successCount개 / 실패 $failureCount개"
            [System.Windows.Forms.Application]::DoEvents()
        }
    } finally {
        $client.Dispose()
        $adminKey = $null
        $keyBox.Clear()
        $selectButton.Enabled = $true
        $uploadButton.Enabled = $true
        $keyBox.Enabled = $true
        $showKey.Enabled = $true
    }

    $summary.Text = "완료: 성공 $successCount개 / 실패 $failureCount개"
    if ($failureCount -eq 0) {
        [System.Windows.Forms.MessageBox]::Show(
            "모든 이미지가 정상적으로 업로드되었습니다.",
            "업로드 완료",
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

if ($SmokeTest) {
    Write-Output "GUI_SMOKE_TEST_OK"
    $form.Dispose()
    exit 0
}

[void]$form.ShowDialog()
