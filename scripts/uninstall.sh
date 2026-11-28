#!/bin/zsh
set -euo pipefail
umask 077
# App-owned state only. No sudo, system-wide TCC reset, or user export deletion.
MODE=release APP_PATH='' LANGUAGE=auto DRY_RUN=0 KEEP_APP=0 KEEP_PERMISSIONS=0 INCLUDE_SHARED=0 ASSUME_YES=0 HELP=0
FAILURES=0
MUTATIONS_STARTED=0
ARG_ERROR='' ARG_KIND=''
typeset -a FAILURE_DETAILS
FAILURE_DETAILS=()
SCRIPT_DIR="${0:A:h}"

# Isolated fixtures replace OS effects only; filesystem behavior remains real.
# Never point this at a real user's home. Production has no external backend.
TEST_ROOT="${REARVIEW_UNINSTALL_TEST_ROOT:-}"
USER_HOME="$HOME"
SYSTEM_APPS=/Applications
if [[ -n "$TEST_ROOT" ]]; then
  TEST_ROOT="${TEST_ROOT:A}"
  [[ "$TEST_ROOT" != / && -f "$TEST_ROOT/.rearview-uninstall-fixture" && -x "$TEST_ROOT/backend" ]] || exit 2
  [[ "$(<"$TEST_ROOT/.rearview-uninstall-fixture")" == RearviewUninstallFixture ]] || exit 2
  USER_HOME="$TEST_ROOT/home"
  SYSTEM_APPS="$TEST_ROOT/Applications"
fi

backend() {
  local action="$1"; shift
  if [[ -n "$TEST_ROOT" ]]; then "$TEST_ROOT/backend" "$action" "$BUNDLE_ID" "$@"; return; fi
  case "$action" in
    language|running-paths|processes|terminate)
      /usr/bin/osascript -l JavaScript - "$action" "$BUNDLE_ID" <<'JXA'
ObjC.import('AppKit'); ObjC.import('Foundation');
function run(argv) {
  const action=argv[0], bundle=argv[1];
  if(action==='language') {
    const languages=ObjC.deepUnwrap($.NSUserDefaults.standardUserDefaults.objectForKey('AppleLanguages')) || [];
    for(const language of languages) {const code=language.split(/[-_]/)[0]; if(['ko','en','ja'].indexOf(code)>=0) return code;}
    return 'en';
  }
  function apps() {
    const list=$.NSRunningApplication.runningApplicationsWithBundleIdentifier($(bundle)), result=[];
    for(let i=0;i<list.count;i++) {const app=list.objectAtIndex(i); if(!app.terminated) result.push(app);}
    return result;
  }
  if(action==='running-paths') {
    return apps().map(app=>ObjC.unwrap(app.bundleURL.path)).filter(path=>{
      if(!path || /[\r\n]/.test(path)) throw Error('Unsupported application path'); return true;
    }).join('\n');
  }
  if(action==='processes') return JSON.stringify(apps().map(app=>({pid:app.processIdentifier,path:ObjC.unwrap(app.bundleURL.path)})));
  if(action==='terminate') {
    for(const app of apps()) if(!app.terminate) throw Error('Application refused to quit');
    const deadline=Date.now()+10000;
    while(apps().length) {
      if(Date.now()>deadline) throw Error('Application is still running; close it and retry');
      $.NSRunLoop.currentRunLoop.runUntilDate($.NSDate.dateWithTimeIntervalSinceNow(0.2));
    }
  }
}
JXA
      ;;
    has-defaults) /usr/bin/defaults read "$BUNDLE_ID" >/dev/null 2>&1 ;;
    export-defaults) /usr/bin/defaults export "$BUNDLE_ID" "$1" ;;
    delete-defaults) /usr/bin/defaults delete "$BUNDLE_ID" ;;
    permissions) /usr/bin/tccutil reset All "$BUNDLE_ID" ;;
    unregister)
      [[ -n "$1" ]] || return 1
      local protocol
      protocol="$(/usr/libexec/PlistBuddy -c 'Print :RearviewUninstallProtocol' "$1/Contents/Info.plist" 2>/dev/null || true)"
      [[ "$protocol" == 1 && -x "$1/Contents/MacOS/Rearview" ]] || return 1
      /usr/bin/codesign --verify --deep --strict "$1" || return 1
      "$1/Contents/MacOS/Rearview" --unregister-login-item >/dev/null
      ;;
    open-login-settings) /usr/bin/open 'x-apple.systempreferences:com.apple.LoginItems-Settings.extension' ;;
  esac
}

while (( $# )); do
  case "$1" in
    dev) MODE=dev; shift ;;
    --app-path|--lang)
      (( $# >= 2 )) || { ARG_ERROR="$1"; ARG_KIND=missing-value; break; }
      if [[ "$1" == --lang ]]; then LANGUAGE="$2"; else APP_PATH="$2"; fi
      shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --keep-app) KEEP_APP=1; shift ;;
    --keep-permissions) KEEP_PERMISSIONS=1; shift ;;
    --include-shared) INCLUDE_SHARED=1; shift ;;
    --yes|-f) ASSUME_YES=1; shift ;;
    --help|-h) HELP=1; shift ;;
    *) ARG_ERROR="$1"; ARG_KIND=unknown-option; shift ;;
  esac
done
BUNDLE_ID=io.github.bloodybear.rearview APP_NAME=Rearview.app TARGET_NAME=Rearview
if [[ "$MODE" == dev ]]; then BUNDLE_ID+=.dev; APP_NAME=Rearview-dev.app; fi
[[ "$LANGUAGE" == auto || "$LANGUAGE" == ko || "$LANGUAGE" == en || "$LANGUAGE" == ja ]] || { print -u2 -- 'Invalid --lang (auto|ko|en|ja)'; exit 2; }
if [[ "$LANGUAGE" == auto ]]; then LANGUAGE="$(backend language 2>/dev/null || print en)"; fi
[[ "$LANGUAGE" == ko || "$LANGUAGE" == ja ]] || LANGUAGE=en
if [[ "$MODE" == dev ]]; then
  case "$LANGUAGE" in ko) TARGET_NAME='Rearview 개발 버전';; ja) TARGET_NAME='Rearview 開発版';; *) TARGET_NAME='Rearview development build';; esac
fi

msg() {
  case "$LANGUAGE:$1" in
    ko:unknown-option) print -- '알 수 없는 옵션';; ja:unknown-option) print -- '不明なオプション';; en:unknown-option) print -- 'Unknown option';;
    ko:missing-value) print -- '옵션 값이 필요합니다';; ja:missing-value) print -- 'オプションの値が必要です';; en:missing-value) print -- 'Missing option value';;
    ko:permissions-failed) print -- '권한 초기화 실패: 시스템 설정의 개인정보 보호 및 보안에서 대상 앱의 권한을 확인하세요.';; ja:permissions-failed) print -- '権限の初期化に失敗：システム設定のプライバシーとセキュリティで対象アプリの権限を確認してください。';; en:permissions-failed) print -- 'Permission reset failed: review the target app in System Settings → Privacy & Security.';;
    ko:reopened) print -- '작업 중 앱이 다시 실행됐거나 종료 상태를 확인할 수 없습니다. 일부 정리만 완료했고 앱 번들은 보존했습니다.';; ja:reopened) print -- '処理中にアプリが再起動したか、終了を確認できません。一部のみ完了し、アプリ本体は保持しました。';; en:reopened) print -- 'The app relaunched or its exit state cannot be verified. Cleanup is partial; the app bundle was preserved.';;
    ko:title) print -- 'Rearview 삭제 및 상태 초기화';; ja:title) print -- 'Rearview の削除と状態の初期化';; en:title) print -- 'Rearview removal and state reset';;
    ko:plan) print -- '실행 예정 작업';; ja:plan) print -- '実行予定の操作';; en:plan) print -- 'Planned actions';;
    ko:confirm) print -- '위 작업을 실행할까요?';; ja:confirm) print -- '上記の操作を実行しますか？';; en:confirm) print -- 'Proceed with these actions?';;
    ko:cancel) print -- '취소했습니다.';; ja:cancel) print -- 'キャンセルしました。';; en:cancel) print -- 'Cancelled.';;
    ko:quit) print -- '대상 앱만 종료하고 종료 완료를 기다립니다.';; ja:quit) print -- '対象アプリのみ終了し、終了完了を待ちます。';; en:quit) print -- 'Quit only the target application and wait for it to exit.';;
    ko:login) print -- '대상 앱의 로그인 항목 등록을 해제합니다.';; ja:login) print -- '対象アプリのログイン項目を解除します。';; en:login) print -- 'Unregister the target application login item.';;
    ko:preferences) print -- '설정을 백업한 뒤 전체 UserDefaults를 초기화합니다.';; ja:preferences) print -- '設定をバックアップしてから UserDefaults を初期化します。';; en:preferences) print -- 'Back up preferences, then reset the entire UserDefaults domain.';;
    ko:permissions) print -- '대상 앱의 macOS 권한 전체를 초기화합니다. 다시 허용해야 합니다.';; ja:permissions) print -- '対象アプリの macOS 権限を初期化します。再許可が必要です。';; en:permissions) print -- 'Reset all macOS permissions for this app. Permission must be granted again.';;
    ko:keep-permissions) print -- 'macOS 권한은 보존합니다.';; ja:keep-permissions) print -- 'macOS 権限は保持します。';; en:keep-permissions) print -- 'Preserve macOS permissions.';;
    ko:keep-app) print -- '앱 번들은 보존합니다.';; ja:keep-app) print -- 'アプリ本体は保持します。';; en:keep-app) print -- 'Keep the application bundle.';;
    ko:trash) print -- '아래 파일을 휴지통으로 이동합니다.';; ja:trash) print -- '以下のファイルをゴミ箱に移動します。';; en:trash) print -- 'Move the following files to the Trash.';;
    ko:preserved) print -- '저장 이미지·사용자 내보내기 파일·시스템 언어팩·인증서·키체인·다른 계정의 설정과 데이터는 정리하지 않습니다. 휴지통을 비울 필요는 없습니다.';; ja:preserved) print -- '保存画像・書き出しファイル・システム言語パック・証明書・キーチェーン・他のユーザの設定とデータは削除しません。ゴミ箱を空にする必要はありません。';; en:preserved) print -- 'Preserve saved images, user exports, system language packs, certificates, Keychain, and other users’ settings and data. Emptying the Trash is not required.';;
    ko:shared) print -- '공유 진단 파일도 정리합니다. 다른 Rearview 빌드의 진단 파일이 포함될 수 있습니다.';; ja:shared) print -- '共有診断ファイルも削除します。他の Rearview ビルドのファイルも含まれます。';; en:shared) print -- 'Also remove shared diagnostics, including files from other Rearview builds.';;
    ko:keep-shared) print -- '공유 진단 파일은 보존합니다 (--include-shared로 선택 정리).';; ja:keep-shared) print -- '共有診断ファイルは保持します (--include-shared で削除)。';; en:keep-shared) print -- 'Preserve shared diagnostics (opt in with --include-shared).';;
    ko:dry) print -- '미리보기 완료: 변경하지 않았습니다.';; ja:dry) print -- 'プレビュー完了：変更していません。';; en:dry) print -- 'Dry run complete: no changes made.';;
    ko:missing) print -- '없음';; ja:missing) print -- 'なし';; en:missing) print -- 'not found';;
    ko:identity) print -- '앱 경로 또는 Bundle ID가 대상과 다릅니다. 변경하지 않았습니다.';; ja:identity) print -- 'アプリのパスまたは Bundle ID が対象と異なります。変更していません。';; en:identity) print -- 'Application path or Bundle ID does not match the target. No changes made.';;
    ko:multiple) print -- '앱이 여러 위치에 있습니다. --app-path로 하나를 지정하세요.';; ja:multiple) print -- '複数のアプリが見つかりました。--app-path で指定してください。';; en:multiple) print -- 'Multiple application copies found. Specify one with --app-path.';;
    ko:root) print -- 'sudo 없이 로그인한 사용자로 실행하세요.';; ja:root) print -- 'sudo を使わずログイン中のユーザで実行してください。';; en:root) print -- 'Run as the logged-in user, without sudo.';;
    ko:interactive) print -- '확인 입력이 필요합니다. 자동 실행에는 --yes를 명시하세요.';; ja:interactive) print -- '確認入力が必要です。自動実行には --yes を指定してください。';; en:interactive) print -- 'Confirmation requires a terminal. Use --yes explicitly for automation.';;
    ko:manual-login) print -- '로그인 항목을 자동으로 확인·해제할 수 없습니다. 시스템 설정 → 일반 → 로그인 항목에서 대상 앱을 제거하세요.';; ja:manual-login) print -- 'ログイン項目を自動解除できません。システム設定 → 一般 → ログイン項目で対象アプリを削除してください。';; en:manual-login) print -- 'Cannot verify/unregister the login item automatically. Remove the target app in System Settings → General → Login Items.';;
    ko:manual-confirm) print -- '대상 앱의 로그인 항목을 제거했거나 없음을 확인했나요?';; ja:manual-confirm) print -- '対象アプリのログイン項目を削除したか、項目がないことを確認しましたか？';; en:manual-confirm) print -- 'Have you removed the target login item or confirmed it is absent?';;
    ko:stop-failed) print -- '앱이 종료되지 않았습니다. 앱을 닫고 다시 실행하세요. 파일과 설정은 보존했습니다.';; ja:stop-failed) print -- 'アプリが終了していません。終了後に再実行してください。ファイルと設定は保持しました。';; en:stop-failed) print -- 'The app is still running. Close it and retry. Files and preferences were preserved.';;
    ko:backup-failed) print -- '설정 백업에 실패했습니다. 설정과 앱을 삭제하지 않습니다.';; ja:backup-failed) print -- '設定のバックアップに失敗しました。設定とアプリは削除しません。';; en:backup-failed) print -- 'Preference backup failed. Preferences and app will not be removed.';;
    ko:backup) print -- '설정 백업 및 휴지통 이동 위치';; ja:backup) print -- '設定バックアップと移動先';; en:backup) print -- 'Preference backup and Trash destination';;
    ko:failed) print -- '실패 또는 수동 작업 필요';; ja:failed) print -- '失敗または手動操作が必要';; en:failed) print -- 'Failed or requires manual action';;
    ko:done) print -- '완료했습니다. 다음 실행 시 설정과 권한을 다시 확인합니다.';; ja:done) print -- '完了しました。次回起動時に設定と権限を再確認します。';; en:done) print -- 'Completed. Settings and permissions are checked again on the next launch.';;
  esac
}
help_text() {
  print -- 'usage: uninstall.sh [dev] [--app-path PATH] [--lang auto|ko|en|ja]'
  print -- '                    [--dry-run] [--keep-app] [--keep-permissions]'
  print -- '                    [--include-shared] [--yes|-f] [--help|-h]'
  case "$LANGUAGE" in
    ko) print -- '기본 대상: Rearview. dev: Rearview 개발 버전. 기본 실행은 확인 후 앱과 앱 상태를 정리합니다.
--app-path PATH      대상 앱 경로 직접 지정
--lang LANGUAGE      안내 언어 (기본 auto: macOS 선호 언어, 미지원 시 영어)
--dry-run            예정 작업만 표시; 변경 없음
--keep-app           앱을 남기고 설정·캐시·권한·로그인 항목 초기화
--keep-permissions   macOS 권한 보존
--include-shared     공유 진단·프로파일·임시 파일도 정리
--yes, -f            확인 생략; 수동 처리가 필요하면 실패로 종료
--help, -h           도움말
종료 코드: 0 완료/미리보기, 1 실패/부분 완료, 2 옵션/사전 검증 오류, 130 취소.' ;;
    ja) print -- '既定の対象：Rearview。dev：Rearview 開発版。確認後にアプリとアプリの状態を削除します。
--app-path PATH      対象アプリのパス
--lang LANGUAGE      表示言語（既定 auto：macOS の優先言語、未対応時は英語）
--dry-run            操作のプレビューのみ
--keep-app           アプリを保持し、設定・キャッシュ・権限・ログイン項目を初期化
--keep-permissions   macOS 権限を保持
--include-shared     共有診断・プロファイル・一時ファイルも削除
--yes, -f            確認を省略。手動操作が必要な場合は失敗として終了
--help, -h           ヘルプ
終了コード：0 完了/プレビュー、1 失敗/部分完了、2 引数/事前検証エラー、130 キャンセル。' ;;
    *) print -- 'Default target: Rearview. dev: Rearview development build. Confirm before removing app and app-owned state.
--app-path PATH      Explicit application path
--lang LANGUAGE      Message language (auto: macOS preferred languages, otherwise English)
--dry-run            Preview only; no changes
--keep-app           Keep app; reset settings, caches, permissions and login item
--keep-permissions   Preserve macOS permissions
--include-shared     Also remove shared diagnostics, profiles and temporary files
--yes, -f            Skip confirmation; fail if manual action is needed
--help, -h           Help
Exit codes: 0 complete/dry run, 1 failed/partial, 2 arguments/preflight, 130 cancelled.' ;;
  esac
}
if [[ -n "$ARG_ERROR" ]]; then print -u2 -- "$(msg "$ARG_KIND"): $ARG_ERROR"; exit 2; fi
if (( HELP )); then help_text; exit 0; fi
if (( EUID == 0 )) && [[ -z "$TEST_ROOT" ]]; then msg root >&2; exit 2; fi
[[ "$APP_PATH" != *$'\n'* && "$APP_PATH" != *$'\r'* ]] || { msg identity >&2; exit 2; }
if [[ -z "$APP_PATH" ]]; then
  typeset -a candidates
  candidates=()
  for p in "$SYSTEM_APPS/$APP_NAME" "$USER_HOME/Applications/$APP_NAME"; do
    [[ -d "$p" ]] && candidates+=("${p:A}")
  done
  running_paths="$(backend running-paths)" || { msg failed >&2; exit 2; }
  for p in "${(@f)running_paths}"; do [[ -n "$p" && -d "$p" ]] && candidates+=("${p:A}"); done
  candidates=("${(@u)candidates}")
  if (( ${#candidates} > 1 )); then msg multiple >&2; printf '  %s\n' "${candidates[@]}" >&2; exit 2; fi
  if (( ${#candidates} == 1 )); then APP_PATH="$candidates[1]"; fi
fi
if [[ -n "$APP_PATH" ]]; then
  APP_PATH="${APP_PATH:A}"
  actual_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP_PATH/Contents/Info.plist" 2>/dev/null || true)"
  [[ -d "$APP_PATH" && "$APP_PATH" == *.app && "$actual_id" == "$BUNDLE_ID" ]] || { msg identity >&2; exit 2; }
fi

typeset -a STATE_PATHS SHARED_PATHS
STATE_PATHS=("$USER_HOME/Library/Preferences/$BUNDLE_ID.plist"
 "$USER_HOME/Library/Saved Application State/$BUNDLE_ID.savedState"
 "$USER_HOME/Library/Application Support/$BUNDLE_ID" "$USER_HOME/Library/Caches/$BUNDLE_ID" "$USER_HOME/Library/HTTPStorages/$BUNDLE_ID")
SHARED_PATHS=("$USER_HOME/Library/Application Support/Rearview/ProfilingReports" "$USER_HOME/Library/Application Support/Rearview/DebugCaptureTranscripts")
if [[ -n "$TEST_ROOT" ]]; then
  TEMP_ROOT="$TEST_ROOT/tmp"
else
  TEMP_ROOT="${TMPDIR:-/tmp}"
fi
SHARED_PATHS+=("$TEMP_ROOT/RearviewDiagnosticExports" "$TEMP_ROOT/RearviewPresentationTrace")
# Collect only known app-owned review directories; never the whole temporary directory.
for p in "$TEMP_ROOT"/RearviewDiagnosticReview-*(N/); do SHARED_PATHS+=("$p"); done
if [[ -n "$TEST_ROOT" ]]; then
  # Fixture-mode filesystem mutations may not escape the isolated root,
  # including through symlinks or an accidentally supplied real app path.
  for p in "$USER_HOME" "$USER_HOME/.Trash" "$SYSTEM_APPS" "$APP_PATH" "${STATE_PATHS[@]}" "${SHARED_PATHS[@]}"; do
    [[ -z "$p" ]] && continue
    [[ "${p:A}" == "$TEST_ROOT"/* ]] || { msg identity >&2; exit 2; }
  done
fi
PROCESSES="$(backend processes)" || { msg failed >&2; exit 2; }
print -- "$(msg title): $TARGET_NAME ($BUNDLE_ID)"
print -- "${APP_PATH:-$(msg missing)}"
print -- "$PROCESSES"
msg plan; msg login; msg quit; msg preferences
if (( KEEP_PERMISSIONS )); then msg keep-permissions; else msg permissions; fi
if (( KEEP_APP )); then msg keep-app; fi
msg trash
if (( !KEEP_APP )) && [[ -n "$APP_PATH" ]]; then print -r -- "  $APP_PATH"; fi
printf '  %s\n' "${STATE_PATHS[@]}"
if (( INCLUDE_SHARED )); then msg shared; printf '  %s\n' "${SHARED_PATHS[@]}"; else msg keep-shared; fi
msg preserved
if (( DRY_RUN )); then msg dry; exit 0; fi
confirm() { local answer=''; read -r "answer?$(msg "$1") [y/N] " || true; [[ "$answer" == y || "$answer" == Y ]]; }
interrupted() {
  msg cancel >&2
  if (( MUTATIONS_STARTED )); then msg failed >&2; fi
  if [[ -n "${BACKUP_ROOT:-}" ]]; then print -u2 -- "$(msg backup): $BACKUP_ROOT"; fi
  exit 130
}
trap interrupted INT TERM
if (( !ASSUME_YES )); then
  [[ -t 0 ]] || { msg interactive >&2; exit 2; }
  confirm confirm || { msg cancel; exit 130; }
fi
MUTATIONS_STARTED=1
if ! backend unregister "$APP_PATH"; then
  msg manual-login >&2
  if (( ASSUME_YES )); then exit 1; fi
  backend open-login-settings || true
  confirm manual-confirm || { msg failed >&2; exit 1; }
fi
if ! backend terminate; then msg stop-failed >&2; exit 1; fi
BACKUP_ROOT="$(/usr/bin/mktemp -d "$USER_HOME/.Trash/Rearview-uninstall.XXXXXXXX" 2>/dev/null || true)"
if [[ -z "$BACKUP_ROOT" ]]; then
  /bin/mkdir -p "$USER_HOME/.Trash"
  BACKUP_ROOT="$(/usr/bin/mktemp -d "$USER_HOME/.Trash/Rearview-uninstall.XXXXXXXX")" || { msg failed >&2; exit 1; }
fi
/bin/chmod 700 "$BACKUP_ROOT"
HAS_DEFAULTS=0
if backend has-defaults; then HAS_DEFAULTS=1; fi
if (( HAS_DEFAULTS )); then
  if ! backend export-defaults "$BACKUP_ROOT/preferences.plist" || [[ ! -s "$BACKUP_ROOT/preferences.plist" ]] || ! /usr/bin/plutil -lint "$BACKUP_ROOT/preferences.plist" >/dev/null; then
    msg backup-failed >&2; exit 1
  fi
elif [[ -e "${STATE_PATHS[1]}" ]]; then
  msg backup-failed >&2; exit 1
fi
if (( HAS_DEFAULTS )); then
  if ! backend delete-defaults; then msg failed >&2; exit 1; fi
fi
print -- "$(msg backup): $BACKUP_ROOT"
move_to_trash() {
  local source="$1" destination="$BACKUP_ROOT/${1:t}" suffix=0
  [[ -e "$source" || -L "$source" ]] || return 0
  while [[ -e "$destination" || -L "$destination" ]]; do (( suffix += 1 )); destination="$BACKUP_ROOT/${source:t}.$suffix"; done
  if /bin/mv -- "$source" "$destination"; then
    print -r -- "$source → $destination"
    print -r -- "${(q)source} → ${(q)destination}" >> "$BACKUP_ROOT/manifest.txt"
  else msg failed >&2; FAILURE_DETAILS+=("$source"); FAILURES=$((FAILURES+1)); fi
}
for p in "${STATE_PATHS[@]}"; do move_to_trash "$p"; done
if (( !KEEP_PERMISSIONS )); then
  if ! backend permissions; then msg permissions-failed >&2; FAILURE_DETAILS+=("$(msg permissions-failed) ($BUNDLE_ID)"); FAILURES=$((FAILURES+1)); fi
fi
if (( INCLUDE_SHARED )); then for p in "${SHARED_PATHS[@]}"; do move_to_trash "$p"; done; fi
# A second guard catches relaunches before the bundle is moved.
final_processes="$(backend processes)" || final_processes=unknown
if [[ "$final_processes" != '[]' ]]; then
  msg reopened >&2; FAILURE_DETAILS+=("$(msg reopened)"); FAILURES=$((FAILURES+1)); KEEP_APP=1
fi
if (( !KEEP_APP )) && [[ -n "$APP_PATH" ]]; then move_to_trash "$APP_PATH"; fi
if (( FAILURES )); then msg failed >&2; printf '  %s\n' "${FAILURE_DETAILS[@]}" >&2; exit 1; fi
msg done
