$ErrorActionPreference = 'Stop'

$repo = (Get-Location).Path
$indexPath = Join-Path $repo 'index.html'
if (-not (Test-Path -LiteralPath $indexPath)) {
  throw "index.html not found. Run this script from E:\BashaHisab-git."
}

$content = [System.IO.File]::ReadAllText($indexPath, [System.Text.Encoding]::UTF8)
if ($content.Contains('const deleteHouse=async()=>')) {
  throw 'Permanent Delete UI patch already appears to be installed. No changes made.'
}

$codeAnchor = ';function RF(S){'
$uiAnchor = 'children:P("বাসা পুনরুদ্ধার","Restore household")}),sn&&Be.name&&E.jsx(Pe,{onClick:()=>Ge("rename",{name:Be.name}),children:P("নাম বদলান","Rename")})'
$codeCount = ([regex]::Matches($content, [regex]::Escape($codeAnchor))).Count
$uiCount = ([regex]::Matches($content, [regex]::Escape($uiAnchor))).Count
if ($codeCount -ne 1 -or $uiCount -ne 1) {
  throw "Unexpected index.html structure. Code anchor count=$codeCount, UI anchor count=$uiCount. No changes made."
}

$handler = @'
;const deleteHouse=async()=>{
if(!houseAdmin)throw Error("শুধু Admin বাসা স্থায়ীভাবে মুছতে পারবেন।");
if(!Be.archivedAt)throw Error("শুধু Archived বাসা স্থায়ীভাবে মুছতে পারবেন।");
if(H&&(!he||t.current!==he))throw Error("আবার লগইন করুন।");
if(H&&!navigator.onLine)throw Error("Cloud household মুছতে ইন্টারনেট প্রয়োজন।");
const typed=window.prompt(P("স্থায়ীভাবে মুছতে বাসার নাম হুবহু লিখুন: ","Type the exact household name to permanently delete: ")+Be.name);
if(typed===null)return;
if(typed!==Be.name)throw Error("বাসার নাম মেলেনি। Delete বাতিল করা হয়েছে।");
if(!confirm(H?P("সতর্কতা: এই বাসার সব সদস্য, লেনদেন, ফান্ড, ইতিহাস ও Receipt স্থায়ীভাবে মুছে যাবে। Archive করার আগেই সব সদস্যের সব ডিভাইসের Sync শেষ হয়েছিল কি না নিশ্চিত করুন। Archive-এর পর Offline changes আর Cloud-এ merge নাও হতে পারে। এই কাজ ফেরানো যাবে না। এগোবেন?","Warning: This permanently deletes this household, all members, transactions, fund data, history and receipts. Confirm that every member device finished syncing BEFORE the household was archived. Offline changes may not be mergeable after archive. This cannot be undone. Continue?"):P("এই কাজ শুধু এই Browser-এর Local Mode copy মুছবে। Cloud-এর বাসা বা অন্য Device-এর তথ্য মুছবে না। এগোবেন?","This removes only this browser's Local Mode copy. It does not delete the Cloud household or data on other devices. Continue?")))return;
if(H){const queuedIds=await jr($l(he))||[],queuedRecord=await jr(Ya(he,Be.id));if(queuedIds.includes(Be.id)||queuedRecord)throw Error("এই বাসার Offline changes সিঙ্ক বাকি আছে। আগে ইন্টারনেটে গিয়ে Sync সম্পন্ন করুন।");const{data,error}=await _n.functions.invoke("delete-household",{body:{houseId:Be.id,confirmName:Be.name}});if(error){let detail=error.message||"Cloud deletion failed";try{const payload=await error.context?.json();detail=payload?.error||detail}catch{}throw Error(detail)}if(!data?.ok)throw Error(data?.error||"Cloud deletion did not complete");const fresh=await jl().catch(()=>null);if(!fresh){window.location.reload();return}await oa(Js(he),fresh).catch(()=>{});const merged=await gl(he,fresh).catch(()=>null);Nt(merged||fresh)}else{const homes=(p.homes||[]).filter(h=>h.id!==Be.id),nextCurrent=homes.some(h=>h.id===p.current)?p.current:(homes.find(h=>!h.archivedAt)?.id||homes[0]?.id||"");const fresh=await Ec({current:nextCurrent,version:(p.version||0)+1,homes});Nt(fresh)}
try{localStorage.removeItem("bh-me-"+Be.id);localStorage.removeItem("bh-ui-"+Si)}catch{}
Ge();In(H?P("বাসাটি স্থায়ীভাবে মুছে ফেলা হয়েছে","Household permanently deleted"):P("এই Device থেকে বাসাটি মুছে ফেলা হয়েছে","Household removed from this device"))
};function RF(S){
'@

$newContent = $content.Replace($codeAnchor, $handler)
$uiReplacement = 'children:P("বাসা পুনরুদ্ধার","Restore household")}),houseAdmin&&Be.name&&Be.archivedAt&&E.jsx(Pe,{look:"soft",onClick:()=>Qt(()=>deleteHouse()),children:P(H?"স্থায়ীভাবে মুছুন":"এই ডিভাইস থেকে মুছুন",H?"Permanently delete":"Remove from this device")}),sn&&Be.name&&E.jsx(Pe,{onClick:()=>Ge("rename",{name:Be.name}),children:P("নাম বদলান","Rename")})'
$newContent = $newContent.Replace($uiAnchor, $uiReplacement)

$backupRoot = 'E:\BashaHisab-Private-Backups'
$backupDir = Join-Path $backupRoot ('BashaHisab-before-permanent-delete-ui-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
New-Item -ItemType Directory -Path $backupDir -Force | Out-Null
Copy-Item -LiteralPath $indexPath -Destination (Join-Path $backupDir 'index.html') -Force

$tmp = Join-Path $env:TEMP ('bashahisab-delete-check-' + [guid]::NewGuid().ToString('N') + '.js')
try {
  $scriptMatch = [regex]::Match($newContent, '<script type="module">([\s\S]*?)</script>', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
  if (-not $scriptMatch.Success) { throw 'Inline application script not found; no patch written.' }
  [System.IO.File]::WriteAllText($tmp, $scriptMatch.Groups[1].Value, (New-Object System.Text.UTF8Encoding($false)))
  & node --check $tmp
  if ($LASTEXITCODE -ne 0) { throw 'Node syntax check failed; original index.html was not changed.' }
} finally {
  if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }
}

[System.IO.File]::WriteAllText($indexPath, $newContent, (New-Object System.Text.UTF8Encoding($false)))
Write-Host 'NODE_SYNTAX_CHECK: PASSED'
Write-Host 'LOCAL_MODE_DELETE: INDEXEDDB HOUSEHOLD ONLY'
Write-Host 'CLOUD_MODE_DELETE: SUPABASE EDGE FUNCTION ONLY'
Write-Host 'DELETE_UI: ARCHIVED HOUSEHOLD ADMIN ONLY'
Write-Host 'OFFLINE_QUEUE_GUARD: ENABLED FOR CURRENT DEVICE'
Write-Host 'BACKUP:' (Join-Path $backupDir 'index.html')
Write-Host 'PERMANENT_DELETE_UI_PATCH: APPLIED'
Write-Host 'IMPORTANT: Apply the SQL migration and deploy the Edge Function before using Cloud Delete.'
