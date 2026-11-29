param(
  [string]$CmdFile = ''
)

$ErrorActionPreference = 'Continue'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

Add-Type -AssemblyName System.Runtime.WindowsRuntime
$null = [Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager, Windows.Media.Control, ContentType=WindowsRuntime]
$null = [Windows.Media.Control.GlobalSystemMediaTransportControlsSessionMediaProperties, Windows.Media.Control, ContentType=WindowsRuntime]
$null = [Windows.Storage.Streams.IRandomAccessStreamWithContentType, Windows.Storage.Streams, ContentType=WindowsRuntime]

$asTaskGeneric = @([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
  $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
})[0]

$asStreamForReadMethod = @([System.IO.WindowsRuntimeStreamExtensions].GetMethods() | Where-Object {
  $_.Name -eq 'AsStreamForRead' -and $_.GetParameters().Count -eq 1
})[0]

function Await-Op($WinRtTask, $ResultType) {
  if ($null -eq $WinRtTask) { return $null }
  try {
    $asTask = $asTaskGeneric.MakeGenericMethod($ResultType)
    $netTask = $asTask.Invoke($null, @($WinRtTask))
    $netTask.Wait(2000) | Out-Null
    if ($netTask.IsCompleted -and -not $netTask.IsFaulted) {
      return $netTask.Result
    }
  } catch {}
  return $null
}

function Emit-Json($obj) {
  $line = ($obj | ConvertTo-Json -Compress -Depth 4)
  [Console]::Out.WriteLine($line)
  [Console]::Out.Flush()
}

function Read-ThumbnailDataUrl($thumbRef) {
  if ($null -eq $thumbRef -or $null -eq $asStreamForReadMethod) { return $null }
  try {
    $rtStream = Await-Op ($thumbRef.OpenReadAsync()) ([Windows.Storage.Streams.IRandomAccessStreamWithContentType])
    if ($null -eq $rtStream) { return $null }
    $netStream = $asStreamForReadMethod.Invoke($null, @($rtStream))
    $ms = New-Object System.IO.MemoryStream
    $netStream.CopyTo($ms)
    $bytes = $ms.ToArray()
    $ms.Dispose()
    $netStream.Dispose()
    if ($bytes.Length -lt 16 -or $bytes.Length -gt 4194304) { return $null }
    # Sniff MIME type from image header magic bytes
    $mime = 'image/jpeg'
    if ($bytes[0] -eq 0x89 -and $bytes[1] -eq 0x50) { $mime = 'image/png' }
    elseif ($bytes[0] -eq 0x52 -and $bytes[1] -eq 0x49) { $mime = 'image/webp' }
    return "data:$mime;base64,$([Convert]::ToBase64String($bytes))"
  } catch {
    return $null
  }
}

function Select-BestSession($mgr) {
  try {
    $sessions = $mgr.GetSessions()
    if ($null -eq $sessions -or $sessions.Count -eq 0) { return $null }

    $applePlaying = $null
    $appleAny = $null
    $otherPlaying = $null

    foreach ($s in $sessions) {
      $id = [string]$s.SourceAppUserModelId
      $pb = $s.GetPlaybackInfo()
      $isPlaying = ($pb -and $pb.PlaybackStatus.ToString() -eq 'Playing')
      $isApple = ($id -match 'AppleMusic|AppleInc\.AppleMusic|iTunes')

      if ($isApple -and $isPlaying) { $applePlaying = $s; break }
      if ($isApple -and $null -eq $appleAny) { $appleAny = $s }
      if ($isPlaying -and $null -eq $otherPlaying) { $otherPlaying = $s }
    }

    if ($applePlaying) { return $applePlaying }
    if ($appleAny) { return $appleAny }
    if ($otherPlaying) { return $otherPlaying }
    return $mgr.GetCurrentSession()
  } catch {
    return $null
  }
}

$mgr = Await-Op ([Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager]::RequestAsync()) ([Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager])
if ($null -eq $mgr) {
  Emit-Json @{ error = 'SMTC_UNAVAILABLE' }
  exit 1
}

$lastTrackKey = ''
$cachedCover = $null
$lastEmitMs = 0
$lastSignature = ''

while ($true) {
  # Process any pending reverse control command from Node bridge cleanly (zero pipe blocking)
  if ($CmdFile -and (Test-Path $CmdFile)) {
    try {
      $cmds = Get-Content -Path $CmdFile -Encoding UTF8 -ErrorAction SilentlyContinue
      Remove-Item -Path $CmdFile -Force -ErrorAction SilentlyContinue
      foreach ($rawCmd in $cmds) {
        $cmd = [string]$rawCmd
        $cmd = $cmd.Trim()
        if ($cmd.Length -eq 0) { continue }
        $ctrlSession = Select-BestSession $mgr
        if ($ctrlSession) {
          if ($cmd -eq 'TOGGLE_PLAY') {
            $null = Await-Op ($ctrlSession.TryTogglePlayPauseAsync()) ([bool])
          } elseif ($cmd -eq 'NEXT') {
            $null = Await-Op ($ctrlSession.TrySkipNextAsync()) ([bool])
          } elseif ($cmd -eq 'PREV') {
            $null = Await-Op ($ctrlSession.TrySkipPreviousAsync()) ([bool])
          } elseif ($cmd.StartsWith('SEEK:')) {
            $sec = [double]$cmd.Substring(5)
            $ticks = [long]([Math]::Max(0, $sec) * 10000000.0)
            $null = Await-Op ($ctrlSession.TryChangePlaybackPositionAsync($ticks)) ([bool])
          }
          $lastSignature = ''
        }
      }
    } catch {}
  }

  $nowUtc = [DateTimeOffset]::UtcNow
  $nowMs = $nowUtc.ToUnixTimeMilliseconds()
  $session = Select-BestSession $mgr

  if ($null -eq $session) {
    if ($lastSignature -ne 'NONE') {
      $lastSignature = 'NONE'
      $lastTrackKey = ''
      $cachedCover = $null
      Emit-Json @{
        connected = $true
        hasSession = $false
        serverTimeMs = $nowMs
      }
    }
    Start-Sleep -Milliseconds 250
    continue
  }

  $appId = [string]$session.SourceAppUserModelId
  $isAppleMusic = ($appId -match 'AppleMusic|AppleInc\.AppleMusic|iTunes')
  $pb = $session.GetPlaybackInfo()
  $status = if ($pb) { $pb.PlaybackStatus.ToString() } else { 'Closed' }
  $isPlaying = ($status -eq 'Playing')

  $info = Await-Op ($session.TryGetMediaPropertiesAsync()) ([Windows.Media.Control.GlobalSystemMediaTransportControlsSessionMediaProperties])
  $tl = $session.GetTimelineProperties()

  $title = if ($info) { [string]$info.Title } else { '' }
  $artist = if ($info) { [string]$info.Artist } else { '' }
  $album = if ($info) { [string]$info.AlbumTitle } else { '' }

  $rawPos = if ($tl) { [double]$tl.Position.TotalSeconds } else { 0.0 }
  $dur = if ($tl) { [double]$tl.EndTime.TotalSeconds } else { 0.0 }
  $lastUpdatedUtc = if ($tl) { $tl.LastUpdatedTime } else { $nowUtc }
  $lastUpdatedMs = $lastUpdatedUtc.ToUnixTimeMilliseconds()

  $livePos = $rawPos
  if ($isPlaying -and $lastUpdatedMs -gt 0) {
    $elapsedSinceUpdate = ($nowMs - $lastUpdatedMs) / 1000.0
    if ($elapsedSinceUpdate -ge 0 -and $elapsedSinceUpdate -lt 3600) {
      $livePos = $rawPos + $elapsedSinceUpdate
    }
  }
  if ($dur -gt 0 -and $livePos -gt $dur) { $livePos = $dur }
  if ($livePos -lt 0) { $livePos = 0 }

  $trackKey = "$appId|$title|$artist|$album"
  $trackChanged = ($trackKey -ne $lastTrackKey)
  if ($trackChanged) {
    $lastTrackKey = $trackKey
    $cachedCover = if ($info -and $info.Thumbnail) { Read-ThumbnailDataUrl $info.Thumbnail } else { $null }
  }

  $sig = "$trackKey|$status|$([Math]::Round($rawPos, 2))|$([Math]::Round($dur, 1))|$lastUpdatedMs"
  $shouldEmit = $trackChanged -or ($sig -ne $lastSignature) -or ($isPlaying -and ($nowMs - $lastEmitMs -ge 450))

  if ($shouldEmit) {
    $lastSignature = $sig
    $lastEmitMs = $nowMs
    Emit-Json @{
      connected = $true
      hasSession = $true
      appId = $appId
      isAppleMusic = $isAppleMusic
      status = $status
      isPlaying = $isPlaying
      title = $title
      artist = $artist
      album = $album
      trackKey = $trackKey
      positionSec = [Math]::Round($livePos, 4)
      rawPositionSec = [Math]::Round($rawPos, 4)
      durationSec = [Math]::Round($dur, 3)
      lastUpdatedUtcMs = $lastUpdatedMs
      serverTimeMs = $nowMs
      coverChanged = $trackChanged
      coverDataUrl = if ($trackChanged) { $cachedCover } else { $null }
    }
  }

  Start-Sleep -Milliseconds 140
}
