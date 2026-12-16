import Foundation

enum AppDisplayLanguage: String, CaseIterable, Sendable {
    case korean = "ko"
    case japanese = "ja"
    case english = "en"

    static let defaultsKey = "app.displayLanguage"
    static let defaultValue = AppDefaults.displayLanguage

    static func load(
        from defaults: UserDefaults = .standard,
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> Self {
        if let storedValue = defaults.string(forKey: defaultsKey),
           let storedLanguage = Self(rawValue: storedValue) {
            return storedLanguage
        }
        return preferredLanguage(from: preferredLanguages) ?? defaultValue
    }

    static func preferredLanguage(from identifiers: [String]) -> Self? {
        for identifier in identifiers {
            let normalized = identifier
                .replacingOccurrences(of: "_", with: "-")
                .split(separator: "-", maxSplits: 1)
                .first?
                .lowercased()
            switch normalized {
            case Self.korean.rawValue: return .korean
            case Self.japanese.rawValue: return .japanese
            case Self.english.rawValue: return .english
            default: continue
            }
        }
        return nil
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.defaultsKey)
    }

    var nativeTitle: String {
        switch self {
        case .korean: "한국어"
        case .japanese: "日本語"
        case .english: "English"
        }
    }
}

enum L10n {
    static func text(
        _ korean: String,
        language: AppDisplayLanguage? = nil
    ) -> String {
        let resolvedLanguage = language ?? currentLanguage
        guard resolvedLanguage != .korean,
              let row = translations[korean]
        else { return korean }
        return resolvedLanguage == .japanese ? row.japanese : row.english
    }

    static func format(
        _ koreanFormat: String, _ arguments: CVarArg...,
        language: AppDisplayLanguage? = nil
    ) -> String {
        String(format: text(koreanFormat, language: language), arguments: arguments)
    }

    static func hasTranslation(
        for korean: String, language: AppDisplayLanguage
    ) -> Bool {
        language == .korean || translations[korean] != nil
    }

    private struct Translation {
        let english: String
        let japanese: String
    }

    private static var currentLanguage: AppDisplayLanguage {
        CommandLine.arguments.contains("--self-test") ? .korean : .load()
    }

    private static let translations: [String: Translation] = {
        var result: [String: Translation] = [:]
        for line in catalog.split(separator: "\n", omittingEmptySubsequences: true) {
            let columns = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard columns.count == 3 else { continue }
            result[String(columns[0])] = Translation(
                english: String(columns[1]).replacingOccurrences(of: "\\n", with: "\n"),
                japanese: String(columns[2]).replacingOccurrences(of: "\\n", with: "\n")
            )
        }
        return result
    }()

    // Korean source strings remain the stable lookup keys. Tabs separate
    // Korean, English, and Japanese so all three catalogs stay in lockstep.
    private static let catalog = """
클립보드 번역	Translate Clipboard	クリップボードを翻訳
클립보드의 이미지나 텍스트를 별도 창에서 한 번 번역합니다.	Translates an image or text from the clipboard once in a separate window.	クリップボードの画像またはテキストを別のウインドウで一度だけ翻訳します。
지정 배율로 시작	Start at specified zoom	指定した倍率で開始
창에 맞추기	Fit to window	ウインドウに合わせる
창을 닫을 때까지 유지	Keep until window closes	ウインドウを閉じるまで保持
마지막 배율 기억	Remember last zoom	前回の倍率を記憶
내용에 맞추기	Fit to content	内容に合わせる
마지막 창 크기 기억	Remember last window size	前回のウインドウサイズを記憶
클립보드 번역창에서 바꾼 설정도 여기에 저장됩니다.	Changes in the clipboard window are saved here as well.	クリップボード翻訳ウインドウでの変更もここに保存されます。
영어 중심 문장을 현재 목표 언어로 번역합니다.	Translate English sentences into the current target language.	英語が中心の文を現在の翻訳先言語に翻訳します。
원문 언어 이외의 텍스트와 숫자를 그대로 유지합니다.	Keep numbers and text in other languages unchanged.	数字と原文言語以外のテキストをそのまま残します。
완료된 번역부터 표시하거나 모든 번역이 끝난 뒤 한 번에 표시합니다.	Show translations as they finish or wait for the full result.	翻訳が終わった部分から順に表示するか、すべて完了してからまとめて表示します。
자동으로 설정하면 이미지에는 96%, 텍스트에는 100%를 적용합니다.	Auto uses 96% for images and 100% for text.	自動では画像に96%、テキストに100%を適用します。
지정 배율	Zoom percentage	指定倍率
원본 크기는 100%입니다. 5%에서 1,600%까지 설정할 수 있습니다.	100% is the original size. Choose a value from 5% to 1,600%.	100%が原寸です。5%から1,600%まで設定できます。
창 표시	Window display	ウインドウ表示
시작 배율	Initial zoom	開始時の倍率
다음 실행부터 적용합니다. 창에 맞추면 내용 전체가 보이도록 배율이 바뀝니다.	Applies on the next run. Fit to window adjusts the zoom to show all content.	次回の実行時に適用します。「ウインドウに合わせる」では内容全体が見えるように倍率を調整します。
창 크기	Window size	ウインドウサイズ
직접 조절한 창 크기를 유지할 수 있습니다. 처음에는 내용에 맞춰 열립니다.	Keep the size you set by resizing the window. The first time, it fits the content.	手動で調整したサイズを保持できます。初回は内容に合わせて開きます。
이미지 인식	Image recognition	画像認識
복사한 이미지에만 사용합니다. 텍스트는 인식 과정 없이 바로 번역합니다.	Only copied images use OCR. Copied text is translated directly.	コピーした画像にのみ使います。テキストはそのまま翻訳します。
인식 신뢰도가 이 값보다 낮은 줄을 제외합니다. 원문 언어가 포함된 줄은 유지합니다.	Exclude lines below this confidence level unless they contain the source language.	認識の信頼度がこの値より低い行を除外します。原文言語を含む行は残します。
보정 기준	Refinement threshold	補正のしきい値
번역할 줄의 인식 신뢰도가 이 값보다 낮으면 보정 인식을 실행합니다.	Refine the result if a line to translate falls below this confidence level.	翻訳する行の認識の信頼度がこの値より低い場合に補正します。
인식 신뢰도와 관계없이 보정 인식을 실행합니다.	Run refinement regardless of recognition confidence.	認識の信頼度にかかわらず補正します。
첫 인식 결과를 처리한 뒤 보정 인식을 시작하기까지 기다리는 시간입니다.	Wait this long after processing the first result before running refinement.	最初の認識結果を処理してから補正を開始するまでの待ち時間です。
클립보드가 비어 있습니다.	The clipboard is empty.	クリップボードが空です。
이미지나 텍스트를 복사한 후 다시 시도하세요.	Copy an image or text and try again.	画像またはテキストをコピーしてから、もう一度お試しください。
내용이 너무 큽니다. 일부만 복사한 후 다시 시도하세요.	The content is too large. Copy a smaller portion and try again.	内容が大きすぎます。一部だけをコピーしてから、もう一度お試しください。
클립보드 내용을 읽을 수 없습니다.	Could not read the clipboard.	クリップボードの内容を読み取れません。
번역을 완료하지 못했습니다.	Could not complete the translation.	翻訳を完了できませんでした。
현재 번역 방향에 해당하는 텍스트가 없습니다.	No text matches the current translation direction.	現在の翻訳方向に該当するテキストがありません。
인식된 텍스트가 없습니다.	No text was recognized.	テキストが認識されませんでした。
다시 시도	Retry	再試行
번역문 보기	Show Translation	翻訳を表示
번역 글자 크기 보정	Translation font size correction	翻訳文字サイズの補正
선택한 OCR 엔진의 번역 글자 크기를 조절합니다. 100%는 보정 없음입니다.	Adjust translation font size for the selected OCR engine. 100% means no correction.	選択したOCRエンジンの翻訳文字サイズを調整します。100%は補正なしです。
선택한 엔진의 자동 OCR 시작 간격입니다. AX 갱신과 수동 실행에는 적용되지 않습니다. 범위는 100–2000ms입니다.	Minimum interval for automatic OCR with this engine. Does not apply to AX refresh or manual runs. Range: 100–2000 ms.	選択したエンジンの自動OCR開始間隔です。AX更新と手動実行には適用しません。範囲は100～2000msです。
단축키, 표시 방식, 캡처, 모든 OCR 엔진 및 업데이트 설정을 기본값으로 되돌립니다. macOS 시스템 권한은 변경하지 않습니다.	Reset shortcuts, display, capture, all OCR engines and update settings. macOS permissions are unchanged.	ショートカット、表示、キャプチャ、すべてのOCRエンジン、更新設定を初期化します。macOSの権限は変更しません。
OCR 엔진	OCR Engine	OCRエンジン
인식에 사용할 OCR 엔진을 선택합니다.	Choose the engine used for OCR.	文字認識に使用するOCRエンジンを選択します。
화면 번역	Screen Translation	画面翻訳
미러 도킹	Mirror Docking	ミラードッキング
미러 도킹: %@	Mirror docking: %@	ミラードッキング：%@
미도킹	Undocked	ドッキング解除
위쪽에 도킹	Dock Above	上にドッキング
아래쪽에 도킹	Dock Below	下にドッキング
왼쪽에 도킹	Dock Left	左にドッキング
오른쪽에 도킹	Dock Right	右にドッキング
도킹할 공간이 부족합니다	Not enough space to dock	ドッキングするスペースが足りません
미러 창을 선택 영역의 위쪽 변에 도킹하거나 같은 방향에서 해제합니다.	Dock the mirror above the selection, or press again to undock it.	ミラーを選択範囲の上辺にドッキングし、同じ方向でもう一度押すと解除します。
미러 창을 선택 영역의 아래쪽 변에 도킹하거나 같은 방향에서 해제합니다.	Dock the mirror below the selection, or press again to undock it.	ミラーを選択範囲の下辺にドッキングし、同じ方向でもう一度押すと解除します。
미러 창을 선택 영역의 왼쪽 변에 도킹하거나 같은 방향에서 해제합니다.	Dock the mirror to the left of the selection, or press again to undock it.	ミラーを選択範囲の左辺にドッキングし、同じ方向でもう一度押すと解除します。
미러 창을 선택 영역의 오른쪽 변에 도킹하거나 같은 방향에서 해제합니다.	Dock the mirror to the right of the selection, or press again to undock it.	ミラーを選択範囲の右辺にドッキングし、同じ方向でもう一度押すと解除します。
세그먼트 캐시 적중률: %@%%, 진행 중 요청 합류: %d	Segment cache hit rate: %@%%, in-flight joins: %d	セグメントキャッシュヒット率: %@%%、処理中リクエストへの合流: %d
영역 선택…	Select Area…	範囲を選択…
선택…	Choose…	選択…
설정…	Settings…	設定…
닫기	Close	閉じる
이전	Previous	前へ
다음	Next	次へ
Rearview %@의 새로운 기능	What’s New in Rearview %@	Rearview %@の新機能
새로운 기능 보기	See What’s New	新機能を見る
새로운 기능 미리보기	Preview What’s New	新機能をプレビュー
release-draft/whats-new.json을 준비하고 개발 앱을 다시 빌드하세요.	Add release-draft/whats-new.json and rebuild the development app.	release-draft/whats-new.jsonを用意して開発版を再ビルドしてください。
업데이트 확인…	Check for Updates…	アップデートを確認…
새 업데이트 있음…	New Update Available…	新しいアップデートがあります…
업데이트 다운로드 중…	Downloading Update…	アップデートをダウンロード中…
업데이트 설치 대기 중…	Update Ready to Install…	アップデートのインストール待ち…
Rearview 업데이트	Rearview Update	Rearviewアップデート
새 버전 %@을 사용할 수 있습니다.	Version %@ is available.	バージョン%@を利用できます。
업데이트가 설치되지 않았습니다. 버전 %@을 확인하세요.	The update has not been installed. Check version %@.	アップデートがまだインストールされていません。バージョン%@を確認してください。
Rearview 정보…	About Rearview…	Rearviewについて…
버전 %@	Version %@	バージョン%@
종료	Quit	終了
프로파일링 시작	Start Profiling	プロファイリングを開始
프로파일링 종료 및 결과 보기	Stop Profiling and View Results	プロファイリングを終了して結果を表示
최근 프로파일 결과 보기	View Latest Profile	最新のプロファイル結果を表示
내장 벤치마크 실행 (60초)	Run Built-in Benchmark (60 sec)	内蔵ベンチマークを実行（60秒）
설정	Settings	設定
Rearview 설정	Rearview Settings	Rearview設定
일반	General	一般
단축키	Shortcuts	ショートカット
화면 표시	Display	画面表示
AX/OCR 모드 전환	Toggle AX/OCR mode	AX/OCRモードを切り替え
현재 대상과 관계없이 공용 AX/OCR 모드를 전환합니다.	Switch the shared AX/OCR mode regardless of the current target.	現在の対象にかかわらず共通のAX/OCRモードを切り替えます。
캡처 및 인식	Capture & Recognition	キャプチャと認識
추출 방식	Text extraction	テキスト抽出
AX/OCR 모드	AX/OCR mode	AX/OCRモード
AX는 Notion 단일 앱에서 지원합니다. 다른 앱 또는 모든 앱 대상에서는 OCR을 사용합니다.	AX supports Notion as a single-app target. Other apps and All Apps use OCR.	AXはNotion単独の指定に対応しています。他のアプリやすべてのアプリではOCRを使用します。
OCR 모드 · 클릭하여 AX로 전환	OCR mode · Click to switch to AX	OCRモード · クリックでAXに切り替え
AX 모드 · 클릭하여 OCR로 전환	AX mode · Click to switch to OCR	AXモード · クリックでOCRに切り替え
AX 선택 · 모든 앱 대상에서는 OCR 사용 · 클릭하여 OCR로 전환	AX selected · All Apps uses OCR · Click to switch to OCR	AX選択中 · すべてのアプリではOCRを使用 · クリックでOCRに切り替え
AX 선택 · 현재 앱은 미지원하여 OCR 사용 · 클릭하여 OCR로 전환	AX selected · This app uses OCR because AX is unsupported · Click to switch to OCR	AX選択中 · このアプリは未対応のためOCRを使用 · クリックでOCRに切り替え
손쉬운 사용 권한이 없어 AX 수집을 시작할 수 없습니다.	AX collection cannot start without Accessibility permission.	アクセシビリティの権限がないためAX収集を開始できません。
화면 기록 권한이 없어 화면을 캡처할 수 없습니다.	Screen capture requires Screen Recording permission.	画面収録の権限がないため画面をキャプチャできません。
화면 캡처에 실패했습니다.	Screen capture failed.	画面のキャプチャに失敗しました。
화면의 글자 인식에 실패했습니다.	Screen text recognition failed.	画面の文字認識に失敗しました。
번역에 실패했습니다.	Translation failed.	翻訳に失敗しました。
대상 앱 또는 창이 종료되어 AX 수집에 실패했습니다.	AX collection failed because the target app or window closed.	対象のアプリまたはウインドウが終了したためAX収集に失敗しました。
대상 창을 확인할 수 없어 AX 수집에 실패했습니다.	AX collection failed because the target window could not be identified.	対象のウインドウを確認できないためAX収集に失敗しました。
앱의 텍스트를 가져오는 AX 수집에 실패했습니다.	AX could not retrieve text from the app.	AXでアプリのテキストを取得できませんでした。
권한 설정 열기	Open Permission Settings	権限設定を開く
손쉬운 사용	Accessibility	アクセシビリティ
화면 기록	Screen Recording	画面収録
시스템 설정 → 개인정보 보호 및 보안 → %@에서 권한을 허용하세요.	Allow access in System Settings → Privacy & Security → %@.	システム設定 → プライバシーとセキュリティ → %@で権限を許可してください。
캡처 및 OCR	Capture & OCR	キャプチャとOCR
개발자	Developer	開発者
시작 및 실행	Startup & Operation	起動と動作
macOS 시작 시 자동 실행	Launch at Login	ログイン時に起動
사용자 로그인 후 Rearview를 자동으로 실행합니다.	Automatically launches Rearview after you log in.	ログイン後にRearviewを自動的に起動します。
업데이트	Updates	アップデート
업데이트 자동 확인	Check for Updates Automatically	アップデートを自動的に確認
새 업데이트를 백그라운드에서 자동으로 확인합니다. 확인 주기는 하루에 한 번입니다.	Automatically checks for new updates in the background. Checks run once a day.	新しいアップデートをバックグラウンドで自動的に確認します。確認は1日1回行われます。
업데이트 자동 다운로드 및 설치	Automatically Download and Install Updates	アップデートを自動的にダウンロードしてインストール
업데이트를 백그라운드에서 다운로드하고 다음 앱 종료 시 설치합니다.	Downloads updates in the background and installs them the next time the app quits.	アップデートをバックグラウンドでダウンロードし、次回アプリ終了時にインストールします。
언어 및 번역	Language & Translation	言語と翻訳
표시 언어	Display Language	表示言語
앱의 메뉴, 설정 및 번역 UI에 사용할 언어를 선택합니다.	Choose the language used for app menus, settings, and translation UI.	アプリのメニュー、設定、翻訳UIで使用する言語を選択します。
번역 방향	Translation Direction	翻訳方向
화면에서 번역할 소스 언어와 결과 언어를 선택합니다.	Choose the source and output languages to translate on screen.	画面上で翻訳する原文言語と出力言語を選択します。
영어 번역을 준비하지 못했습니다. 언어팩 설치 상태를 확인하고 영어 번역을 다시 켜세요.	Could not prepare English translation. Check the language pack and turn English translation off and on again.	英語翻訳を準備できませんでした。言語パックを確認し、英語翻訳をオフにしてから再びオンにしてください。
영어 문장도 번역	Translate English Sentences Too	英語の文も翻訳
영어 중심 문장을 현재 목표 언어로 번역합니다. 원문 외 텍스트 보호가 켜져 있어도 적용하며, 코드 블록의 보호 정책은 유지합니다.	Translate predominantly English sentences into the current target language even when non-source text protection is on. Code block protection is preserved.	英語が中心の文を原文以外のテキスト保護がオンでも現在の翻訳先言語に翻訳します。コードブロックの保護は維持されます。
원문 외 텍스트 보호	Protect Non-Source Text	原文以外のテキストを保護
활성화하면 원문 언어 이외의 텍스트(영어·반대 언어·숫자)를 번역 대상에서 제외하고 원문 그대로 유지합니다. 번역은 분리된 텍스트 단위로 처리되므로 전체 문맥이 나뉠 수 있습니다. 비활성화하면 혼합된 텍스트 전체를 하나의 번역 단위로 처리해 문맥을 반영할 수 있지만, 영어·반대 언어·숫자도 번역되거나 변경될 수 있습니다.	When enabled, text outside the source language (English, the opposite language, and numbers) is excluded from translation and kept unchanged. Translation is performed in separate text units, so the overall context may be split. When disabled, the full mixed text is processed as one translation unit to preserve context, but English, the opposite language, and numbers may also be translated or changed.	有効にすると、原文言語以外のテキスト（英語・反対言語・数字）を翻訳対象から除外し、そのまま保持します。翻訳は分離されたテキスト単位で処理されるため、文全体の文脈が分かれる場合があります。無効にすると、混在したテキスト全体を1つの翻訳単位として処理し、文脈を反映しやすくなりますが、英語・反対言語・数字も翻訳または変更される場合があります。
설정 관리	Settings Management	設定管理
모든 설정 초기화	Reset All Settings	すべての設定をリセット
단축키, 표시 방식, 캡처 및 OCR 설정을 기본값으로 되돌립니다. macOS 시스템 권한은 변경하지 않습니다.	Restores shortcuts, display, capture, and OCR settings to defaults. macOS permissions are not changed.	ショートカット、表示、キャプチャ、OCR設定を初期値に戻します。macOSの権限は変更しません。
단축키, 표시 방식, 캡처, OCR 및 업데이트 설정을 기본값으로 되돌립니다. macOS 시스템 권한은 변경하지 않습니다.	Restores shortcuts, display, capture, OCR, and update settings to defaults. macOS permissions are not changed.	ショートカット、表示、キャプチャ、OCR、アップデート設定を初期値に戻します。macOSの権限は変更しません。
기본값으로 초기화…	Reset to Defaults…	初期値に戻す…
전역	Global	グローバル
전역 단축키	Global Shortcuts	グローバルショートカット
앱 단축키	App Shortcuts	アプリのショートカット
%@ 명령을 실행합니다.	Runs the %@ command.	%@コマンドを実行します。
앱 설정을 엽니다.	Opens the app settings.	アプリの設定を開きます。
현재 번역 세션과 화면 캡처를 종료합니다.	Ends the current translation session and screen capture.	現在の翻訳セッションと画面キャプチャを終了します。
현재 영역에서 캡처할 앱을 선택합니다.	Chooses the app to capture in the current area.	現在の範囲でキャプチャするアプリを選択します。
일→한과 한→일 번역 방향을 전환합니다.	Switches between Japanese-to-Korean and Korean-to-Japanese translation.	日本語→韓国語と韓国語→日本語の翻訳方向を切り替えます。
영어·반대 언어·숫자를 번역에서 제외하거나 혼합 문맥을 유지하도록 전환합니다.	Toggles whether English, the opposite language, and numbers are excluded from translation or kept in the mixed context.	英語・反対言語・数字を翻訳から除外するか、混在した文脈のまま翻訳するかを切り替えます。
번역 결과를 별도 미러 창에 표시하거나 원래 영역 위에 오버레이로 표시합니다.	Shows translation results in a separate mirror window or as an overlay over the original area.	翻訳結果を別のミラーウィンドウに表示するか、元の範囲上にオーバーレイ表示します。
화면 변화를 감지해 자동으로 갱신하거나, 사용자가 직접 번역을 실행하는 방식으로 전환합니다.	Switches between automatic updates when the screen changes and user-triggered translation.	画面の変化を検知して自動更新するか、ユーザーが手動で翻訳を実行するかを切り替えます。
자동 갱신 모드에서는 번역을 일시정지하거나 재생하고, 수동 갱신 모드에서는 현재 영역을 즉시 번역합니다. 보조 키 없이 단일 키로 동작합니다.	In automatic refresh mode, pauses or resumes translation; in manual refresh mode, translates the current area immediately. Works as a single key without modifier keys.	自動更新モードでは翻訳を一時停止または再開し、手動更新モードでは現在の範囲をすぐに翻訳します。修飾キーなしの単一キーで動作します。
현재 인식된 텍스트와 번역문을 모두 선택합니다.	Selects all recognized text and translations.	認識されたテキストと翻訳文をすべて選択します。
선택한 텍스트를 클립보드에 복사합니다.	Copies the selected text to the clipboard.	選択したテキストをクリップボードにコピーします。
선택한 텍스트를 복사한 뒤 선택을 해제합니다.	Copies the selected text, then clears the selection.	選択したテキストをコピーしてから選択を解除します。
현재 결과의 텍스트와 번역문을 읽기 순서대로 모두 복사합니다.	Copies all current text and translations in reading order.	現在の結果のテキストと翻訳文を読み順にすべてコピーします。
현재 번역 영역의 이미지를 클립보드에 복사합니다.	Copies an image of the current translation area to the clipboard.	現在の翻訳範囲の画像をクリップボードにコピーします。
현재 인식된 텍스트와 번역문을 검색합니다.	Searches the currently recognized text and translations.	現在認識されているテキストと翻訳文を検索します。
번역 화면에서 인식된 텍스트를 선택할 수 있도록 선택 모드를 켜거나 끕니다.	Turns text selection mode on or off for recognized text in the translation display.	翻訳画面で認識されたテキストを選択できるよう、選択モードをオンまたはオフにします。
미러 창의 표시 배율을 낮춥니다.	Decreases the mirror window's display scale.	ミラーウィンドウの表示倍率を下げます。
미러 창의 표시 배율을 원본 크기 100%로 되돌립니다.	Restores the mirror window's display scale to 100% of the original size.	ミラーウィンドウの表示倍率を元のサイズの100%に戻します。
미러 창의 표시 배율을 높입니다.	Increases the mirror window's display scale.	ミラーウィンドウの表示倍率を上げます。
이미지 표시 크기는 유지한 채 미러 창의 남는 여백을 제거합니다.	Removes excess space from the mirror window while preserving the displayed image size.	表示画像のサイズを保ったまま、ミラーウィンドウの余白を取り除きます。
미러 창의 크기를 캡처 선택 영역의 크기에 맞춰 연동하거나 해제합니다.	Links or unlinks the mirror window size to the capture selection size.	ミラーウィンドウのサイズをキャプチャ範囲のサイズに連動または解除します。
OCR 인식 영역과 처리 상태를 화면에 표시하거나 숨깁니다.	Shows or hides OCR regions and processing status on screen.	OCR認識範囲と処理状態を画面に表示または非表示にします。
설정 열기	Open Settings	設定を開く
캡처 대상 선택	Choose Capture Target	キャプチャ対象を選択
표시 및 캡처	Display & Capture	表示とキャプチャ
번역 세션 제어	Translation Session Controls	翻訳セッションの操作
모드별 화면 동작 전환	Toggle Mode-Specific Display Action	モード別画面動作を切り替え
미러 모드에서는 항상 위를, 오버레이 모드에서는 선택 영역의 마우스 입력 통과/무시를 전환합니다.	In Mirror mode, toggles always-on-top; in Overlay mode, toggles passing or ignoring mouse input for the selected area.	ミラーモードでは常に手前に表示する設定を、オーバーレイモードでは選択範囲のマウス入力の通過／無視を切り替えます。
선택 복사	Copy Selection	選択範囲をコピー
복사 후 선택 해제	Copy and Deselect	コピーして選択解除
영역 선택	Select Area	範囲選択
새 번역 영역을 선택합니다.	Selects a new translation area.	新しい翻訳範囲を選択します。
즉시 번역	Translate Now	今すぐ翻訳
현재 영역을 즉시 캡처하고 번역합니다.	Immediately captures and translates the current area.	現在の範囲をすぐにキャプチャして翻訳します。
번역 표시 활성화	Activate Translation Display	翻訳表示をアクティブにする
현재 번역 표시를 활성화하고 조작 대상으로 만듭니다.	Activates the current translation display and makes it ready for interaction.	現在の翻訳表示をアクティブにして操作できるようにします。
제거	Remove	削除
단축키 제거	Remove Shortcut	ショートカットを削除
사용 안 함	Disabled	無効
새 단축키 입력…	Press New Shortcut…	新しいショートカットを入力…
사용 중 — 다시 입력	Already Used — Try Again	使用中 — もう一度入力
누른 뒤 새 키 조합을 입력합니다. Esc를 누르면 취소합니다.	Click, then press a new key combination. Press Esc to cancel.	クリックして新しいキーの組み合わせを入力します。Escでキャンセルします。
표시 방식	Display Mode	表示方式
번역 표시 모드	Translation Display Mode	翻訳表示モード
별도 미러창 또는 선택 영역 위 오버레이에 번역 결과를 표시합니다.	Show translations in a separate mirror window or as an overlay on the selected area.	翻訳結果を別のミラーウインドウまたは選択範囲上のオーバーレイに表示します。
미러	Mirror	ミラー
오버레이	Overlay	オーバーレイ
미러 창	Mirror Window	ミラーウインドウ
항상 위	Always on Top	常に手前に表示
항상 위 켜기	Enable Always on Top	常に手前に表示をオン
항상 위 끄기	Disable Always on Top	常に手前に表示をオフ
미러창을 항상 위에 두기	Keep Mirror Window on Top	ミラーウインドウを常に手前に表示
미러창을 항상 위에 두지 않기	Stop Keeping Mirror Window on Top	ミラーウインドウの常に手前表示を解除
미러창을 다른 창 위에 유지합니다. 설정값은 미러 모드에 적용됩니다.	Keeps the mirror window above other windows. This setting applies in mirror mode.	ミラーウインドウをほかのウインドウより手前に保ちます。この設定値はミラーモードに適用されます。
번역 배경 불투명도	Translation Background Opacity	翻訳背景の不透明度
번역 배경의 불투명도를 조절합니다. 설정값은 미러 모드에 적용됩니다.	Adjusts the translation background opacity. This setting applies in mirror mode.	翻訳背景の不透明度を調整します。この設定値はミラーモードに適用されます。
선택 영역 크기 연동	Follow Selection Size	選択範囲のサイズに追従
선택 영역 크기 연동 켜기	Enable Follow Selection Size	選択範囲のサイズ追従をオン
선택 영역 크기 연동 끄기	Disable Follow Selection Size	選択範囲のサイズ追従をオフ
영역 크기가 바뀌면 현재 확대 비율을 유지하여 미러창 크기를 맞춥니다. 설정값은 미러 모드에 적용됩니다.	Resizes the mirror window while preserving the current zoom when the selection changes. This setting applies in mirror mode.	選択範囲のサイズが変わると、現在の拡大率を保ったままミラーウインドウを調整します。この設定値はミラーモードに適用されます。
번역 표시 영역 불투명도	Translation Display Area Opacity	翻訳表示領域の不透明度
컨트롤 바 불투명도	Control Bar Opacity	コントロールバーの不透明度
컨트롤 바 배경의 불투명도를 조절합니다. 설정값은 오버레이 모드에 적용됩니다.	Adjusts the control bar background opacity. This setting applies in overlay mode.	コントロールバー背景の不透明度を調整します。この設定値はオーバーレイモードに適用されます。
비활성 번역 표시 영역 불투명도	Inactive Translation Display Area Opacity	非アクティブ時の翻訳表示領域の不透明度
활성 번역 표시 영역 불투명도	Active Translation Display Area Opacity	アクティブ時の翻訳表示領域の不透明度
비활성 컨트롤 바 불투명도	Inactive Control Bar Opacity	非アクティブ時のコントロールバーの不透明度
활성 컨트롤 바 불투명도	Active Control Bar Opacity	アクティブ時のコントロールバーの不透明度
Rearview가 비활성 상태일 때 캡처 이미지와 번역 결과가 표시되는 영역 전체의 불투명도입니다.	The opacity of the entire area displaying the captured image and translation results while Rearview is inactive.	Rearviewが非アクティブなときに、キャプチャ画像と翻訳結果が表示される領域全体の不透明度です。
Rearview가 활성 상태일 때 캡처 이미지와 번역 결과가 표시되는 영역 전체의 불투명도입니다.	The opacity of the entire area displaying the captured image and translation results while Rearview is active.	Rearviewがアクティブなときに、キャプチャ画像と翻訳結果が表示される領域全体の不透明度です。
Rearview가 비활성이고 마우스가 컨트롤 바 밖에 있을 때의 불투명도입니다.	The control bar opacity while Rearview is inactive and the pointer is outside the control bar.	Rearviewが非アクティブで、ポインタがコントロールバーの外にあるときの不透明度です。
Rearview가 활성 상태이거나 비활성 컨트롤 바에 마우스를 올렸을 때의 불투명도입니다.	The control bar opacity while Rearview is active or the pointer is over the inactive control bar.	Rearviewがアクティブなとき、または非アクティブなコントロールバーにポインタを重ねたときの不透明度です。
선택 영역 마우스 이벤트 무시	Ignore Mouse Events in Selection	選択範囲のマウスイベントを無視
평소에는 아래 앱으로 입력을 전달하며, 지정 기능키를 누르면 번역 영역을 조작할 수 있습니다.	Passes input to the app below. Hold the configured modifiers to interact with the translation area.	通常は下のアプリへ入力を渡します。設定した修飾キーを押すと翻訳領域を操作できます。
선택 영역	Selection Area	選択範囲
영역 조작 방식	Area Interaction	範囲の操作方法
항상 활성화	Always Enabled	常に有効
기능키를 누를 때만	While Holding Modifiers	修飾キーを押している間のみ
기능키 방식에서는 선택한 키를 모두 누른 채 테두리나 이동 탭을 드래그하세요.	In modifier mode, hold all selected keys to drag the border or move tab.	修飾キーモードでは、選択したキーをすべて押しながら枠線や移動タブをドラッグします。
영역 테두리 불투명도	Area Border Opacity	範囲枠線の不透明度
선택 영역 테두리와 이동 탭의 투명도를 조절합니다.	Adjusts the transparency of the selection border and move tab.	選択範囲の枠線と移動タブの透明度を調整します。
캡처	Capture	キャプチャ
번역 결과 표시	Translation updates	翻訳結果の表示
미러 창과 오버레이 모두에 적용됩니다. 점진 표시는 기존 번역을 유지하며 준비된 결과부터 보여줍니다.	Applies to both the mirror and overlay. Progressive display keeps existing translations and shows new results as they become ready.	ミラーとオーバーレイの両方に適用されます。段階表示では既存の翻訳を保持し、準備できた結果から表示します。
테두리와 이동 탭을 조작할 때 적용됩니다. Rearview가 활성 상태이면 항상 조작할 수 있습니다.	Controls the border and move tab. Both are always available while Rearview is active.	枠と移動タブの操作に適用されます。Rearview がアクティブな間は常に操作できます。
원래 앱으로 마우스 입력 전달	Pass mouse input to the underlying app	背面のアプリにマウス入力を渡す
오버레이를 클릭하거나 스크롤하면 아래 앱이 동작합니다. 조작 기능키를 누르면 번역문을 선택할 수 있습니다.	Clicks and scrolling pass through the overlay. Hold the modifier keys to select translated text.	クリックやスクロールは背面のアプリに届きます。修飾キーを押すと翻訳文を選択できます。
조작 기능키	Interaction modifiers	操作用の修飾キー
테두리 조작과 오버레이 입력 전환에 함께 사용합니다. 항상 활성화에서도 입력 전달이 켜져 있으면 사용할 수 있습니다.	Use these keys for the border and overlay. Even with the border always active, these keys override mouse pass-through.	枠とオーバーレイで共通のキーです。枠が常に有効でもマウス入力の転送を一時解除できます。
번역 및 인식	Translation & Recognition	翻訳と認識
영역 및 조작	Region & Input	範囲と操作
갱신 및 성능	Refresh & Performance	更新とパフォーマンス
영어와 숫자 등 원문 언어 밖의 내용을 그대로 유지합니다. 문맥이 나뉘어 번역될 수 있습니다.	Preserve content outside the source language, including English and numbers. This may split the context.	英語や数字など原文の言語以外の部分を保持します。文脈が分かれることがあります。
하이브리드 · 선행	Hybrid · Preview	ハイブリッド・先行
Yomi로 먼저 표시하는 번역에 적용됩니다.	Applies to translations shown early using Yomi.	Yomi による先行表示の翻訳に適用します。
선행 인식에서 신뢰도가 낮은 줄을 제외합니다.	Exclude low-confidence lines from the preview.	先行認識で信頼度の低い行を除外します。
인식 필터	Recognition filter	認識フィルタ
Yomi로 먼저 인식하고 Vision으로 확인합니다. 아래 글자 크기와 언어는 확인 및 수동 갱신용입니다. 선행 인식은 고급 OCR에서 조정하세요.	Yomi runs first and Vision confirms. Size and language below apply to confirmation and manual refresh. Adjust the preview in Advanced OCR.	Yomi で先に認識し、Vision で確認します。以下の文字サイズと言語は確認と手動更新用です。先行認識は詳細 OCR で設定できます。
사용자 지정 복원	Restore Custom	カスタムに戻す
캡처 속도와 AX, Vision, Yomi, 하이브리드의 갱신 간격을 함께 바꿉니다.	Adjust the capture rate and refresh intervals for AX, Vision, Yomi and Hybrid together.	キャプチャ速度と AX、Vision、Yomi、ハイブリッドの更新間隔をまとめて調整します。
화면 변화	Screen changes	画面の変化
화면 공유 중 너무 자주 갱신되면 낮추고, 작은 글자 변화를 놓치면 높이세요. 성능 설정과 독립적으로 적용됩니다.	Lower sensitivity if screen sharing triggers frequent updates. Raise it for small text edits. This is independent of the preset.	画面共有で更新が多い場合は下げ、小さな編集を見逃す場合は上げてください。プリセットとは独立しています。
고급 갱신 설정	Advanced refresh settings	更新の詳細設定
성능 기본값 복원	Restore Performance Defaults	パフォーマンスを初期化
갱신 간격, 민감도와 갱신 최적화를 초기화합니다. 마지막 사용자 지정 간격은 보관합니다.	Reset intervals, sensitivity and refresh optimizations. Keep the last custom intervals.	間隔、感度、更新の最適化を初期化します。前回のカスタム間隔は保持します。
최소 갱신 간격	Minimum refresh intervals	最小更新間隔
초당 화면을 확인하는 횟수입니다. 실제 번역 속도는 문서와 인식 방식에 따라 달라집니다.	How often to check the screen. Translation speed depends on the document and recognition mode.	毎秒画面を確認する回数です。翻訳速度は文書と認識方式によって異なります。
간격은 작업을 다시 시작하기까지의 최소 시간입니다. 부분 갱신을 끄면 스크롤 재사용도 중지됩니다.	Intervals limit how soon work can restart. Disabling partial updates also disables scroll reuse.	間隔は処理を再開するまでの最短時間です。部分更新をオフにするとスクロール時の再利用も停止します。
화면이 멈춘 뒤	After motion stops	画面が静止した後
AX 안정 갱신 대기	AX final refresh delay	AX 最終更新の待ち時間
화면 변화가 멈춘 뒤 최종 갱신까지 기다리는 시간입니다.	How long to wait before the final refresh when the screen stops changing.	画面の変化が止まってから最終更新までの待ち時間です。
Vision 보정 대기	Vision refinement delay	Vision 補正の待ち時間
Vision 단독 모드에서 보정 인식을 시작하기 전 대기 시간입니다.	Delay before refinement in standalone Vision mode.	Vision 単独モードで補正認識を開始するまでの待ち時間です。
하이브리드 세부 설정	Hybrid settings	ハイブリッドの詳細設定
선행 인식 최소 간격	Minimum preview interval	先行認識の最小間隔
Yomi 선행 인식은 위 표의 간격과 이 값 중 더 긴 시간을 적용합니다.	Yomi previews use the longer of this interval and the interval in the table.	Yomi の先行認識にはこの値と表の間隔の長い方を適用します。
작은 변화 확인 대기	Small change delay	小さな変化の待ち時間
연속 편집이나 작은 스크롤 뒤 Vision 확인을 기다리는 시간입니다.	Delay before Vision checks repeated edits or small scrolls.	連続編集や小さなスクロールの後、Vision で確認するまでの待ち時間です。
큰 변화 확인 대기	Large change delay	大きな変化の待ち時間
화면이 계속 크게 바뀔 때 Vision 확인을 기다리는 시간입니다.	Delay before Vision checks large, continuous changes.	大きな変化が続くときに Vision で確認するまでの待ち時間です。
전체 (ms)	Full (ms)	全体 (ms)
부분 (ms)	Partial (ms)	部分 (ms)
스크롤 재사용	Scroll reuse	スクロール再利用
부분 갱신	Partial updates	部分更新
인식 방식	Recognition mode	認識方式
하이브리드 · 확인	Hybrid · Confirm	ハイブリッド・確認
화면 공유나 영상에서 CPU 사용량을 줄입니다.	Reduce CPU use during screen sharing or video playback.	画面共有や動画再生中の CPU 使用率を抑えます。
일반 문서에 권장합니다. 반응 속도와 CPU 사용량의 균형을 맞춥니다.	Recommended for reading. Balances responsiveness and CPU use.	一般的な文書におすすめです。応答速度と CPU 使用率のバランスを取ります。
스크롤과 편집을 빠르게 따라갑니다. CPU 사용량이 늘 수 있습니다.	Follow scrolling and edits quickly. CPU use may increase.	スクロールや編集に素早く追従します。CPU 使用率が上がることがあります。
사용자 지정 간격을 사용 중입니다.	Using custom intervals.	カスタム間隔を使用しています。
모드마다 설정을 따로 저장합니다. 갱신 간격은 갱신 및 성능에서 조절하세요.	Each mode saves its own settings. Adjust intervals in Refresh & Performance.	設定はモード別に保存されます。更新間隔は「更新とパフォーマンス」で調整してください。
갱신 성능	Refresh Performance	更新パフォーマンス
CPU 절약	Reduce CPU Usage	CPU使用量を抑える
균형	Balanced	バランス
반응 속도 우선	Responsive	応答速度を優先
사용자 지정	Custom	カスタム
변화 감지 민감도	Change Sensitivity	変化検出の感度
낮음	Low	低
보통	Normal	標準
높음	High	高
낮추면 화면 공유 중 잦은 갱신을 줄이지만 작은 글자 변화를 놓칠 수 있습니다. 높이면 작은 편집에 더 빠르게 반응하며 CPU 사용량이 늘 수 있습니다.	Lower sensitivity reduces updates during screen sharing but may miss small text changes. Higher sensitivity picks up smaller edits and may use more CPU.	感度を下げると画面共有中の更新は減りますが、小さな文字の変化を見逃すことがあります。上げると細かな編集を検出しやすくなり、CPU使用量が増える場合があります。
화면 캡처 속도	Capture Frame Rate	画面キャプチャ速度
화면 변화를 확인할 초당 프레임 수입니다. 설정 범위는 1–30fps입니다.	Frames per second used to check for screen changes. Range: 1–30 fps.	画面の変化を確認する1秒あたりのフレーム数です。範囲は1～30fpsです。
창 추적 대기 중	Waiting for window tracking	ウィンドウ追跡待機中
타겟 앱 창 추적	Track Target App Window	対象アプリのウィンドウを追跡
대상 창이 이동하거나 크기가 바뀌면 선택 영역도 창의 네 변과 같은 간격을 유지합니다.	Keeps the selection at the same distance from each edge as the target window moves or resizes.	対象ウィンドウの移動やサイズ変更に合わせて、選択範囲とウィンドウの各辺との間隔を保ちます。
갱신	Refresh	更新
진단 자료 범위	Diagnostic export scope	診断データの範囲
최근 로그 포함	Include Recent Logs	最近のログを含める
현재 화면만	Current Screen Only	現在の画面のみ
최근 로그 포함은 최근 처리 기록과 보관된 프레임을 저장합니다. 현재 화면만은 표시 중인 화면을 만드는 데 쓰인 자료와 관련 프레임 로그를 저장합니다.	Include Recent Logs saves recent activity and retained frames. Current Screen Only saves the data used to produce the displayed screen and related frame logs.	「最近のログを含める」は最近の処理記録と保持されたフレームを保存します。「現在の画面のみ」は表示中の画面の生成に使われたデータと関連フレームのログを保存します。
AX 좌표 보정	AX Coordinate Correction	AX座標補正
현재 화면의 텍스트 위치를 확인하여 AX 본문 좌표를 보정합니다.	Aligns AX body coordinates using text positions in the current capture.	現在の画面内のテキスト位置を確認してAX本文座標を補正します。
AX 안정 갱신 간격	AX Settling Interval	AX安定待ち時間
화면 변화가 멈춘 뒤 최종 갱신까지 기다리는 시간입니다. 설정 범위는 0–2000ms입니다.	Time to wait after screen changes stop before the final refresh. Range: 0–2000 ms.	画面の変化が止まってから最終更新まで待つ時間です。範囲は0～2000msです。
전체 AX 갱신의 최소 시작 간격입니다. 부분 갱신을 끄면 모든 자동 AX 갱신에 적용합니다. 범위는 100–2000ms입니다.	Minimum interval for full AX updates. Applies to all automatic AX updates when partial updates are off. Range: 100–2000 ms.	AX全体更新の最小開始間隔です。部分更新がオフの場合はすべての自動AX更新に適用します。範囲は100～2000msです。
전체 AX 최소 간격	Minimum Full AX Interval	AX全体更新の最小間隔
부분 AX 최소 간격	Minimum Partial AX Interval	AX部分更新の最小間隔
변경된 영역의 AX 정보를 다시 수집하고 나머지는 재사용합니다.	Recollect AX information in changed areas and reuse the rest.	変更領域のAX情報を再収集し、残りを再利用します。
부분 AX 갱신의 최소 시작 간격입니다. 0ms: 추가 대기 없음. 범위는 0–2000ms입니다.	Minimum interval between partial AX updates. 0 ms: no additional wait. Range: 0–2000 ms.	AX部分更新の最小開始間隔です。0msは追加待機なし。範囲は0～2000msです。
AX 최소 간격	Minimum AX Interval	AXの最小間隔
AX 모드에서 자동 갱신을 시작하는 최소 간격입니다. 설정 범위는 100–2000ms입니다.	Minimum time between automatic updates in AX mode. Range: 100–2000 ms.	AXモードでの自動更新の最小間隔です。範囲は100～2000msです。
OCR 최소 간격	Minimum OCR Interval	OCRの最小間隔
전체 OCR 최소 간격	Minimum Full OCR Interval	全体OCRの最小間隔
부분 OCR 최소 간격	Minimum Partial OCR Interval	部分OCRの最小間隔
전체 OCR의 최소 시작 간격입니다. 정기 실행 주기가 아닙니다. 부분 갱신을 끄면 모든 자동 OCR에 적용합니다. 범위는 100–2000ms입니다.	Minimum interval between full OCR starts, not a periodic timer. Applies to all automatic OCR when partial updates are off. Range: 100–2000ms.	全体OCRの最小開始間隔です。定期実行の周期ではありません。部分更新がオフの場合はすべての自動OCRに適用します。範囲は100–2000msです。
선택한 엔진의 부분 갱신 시작 간격입니다. 0ms: 추가 대기 없음. 처리 중에는 최신 화면으로 합칩니다. 범위는 0–2000ms입니다.	Minimum interval for partial updates with the selected engine. 0ms: no extra delay. While processing, only the latest frame is kept. Range: 0–2000ms.	選択したエンジンの部分更新の開始間隔です。0msは追加待機なしです。処理中は最新の画面だけを保持します。範囲は0–2000msです。
화면이 변해도 이 시간이 지난 뒤 다음 OCR을 시작합니다. 설정 범위는 100–2000ms입니다.	Waits this long before starting the next OCR after a screen change. Range: 100–2000 ms.	画面が変化しても、この時間が経過してから次のOCRを開始します。範囲は100～2000msです。
한 번에	All at Once	まとめて
점진 표시	Progressive	順次表示
하이브리드 (Yomi + Vision)	Hybrid (Yomi + Vision)	ハイブリッド (Yomi + Vision)
OCR 실행 방식	OCR Execution	OCR実行方式
본문의 세로 이동을 확인하면 새로 드러나거나 변경된 영역만 수집합니다.	Collect only newly exposed or changed areas after identifying vertical body scrolling.	本文の縦スクロールを確認すると、新しく表示された領域や変更された領域だけを収集します。
스크롤 시 기존 결과 재사용	Reuse Results While Scrolling	スクロール時に既存の結果を再利用
본문의 세로 이동을 확인하면 새로 드러나거나 변경된 영역만 인식합니다.	Recognizes only newly exposed or changed regions after confirming vertical body movement.	本文の縦移動を確認すると、新しく表示された領域や変更領域のみ認識します。
변경 영역만 갱신	Update Changed Regions Only	変更領域のみ更新
자동 모드	Automatic Mode	自動モード
수동 모드	Manual Mode	手動モード
자동 갱신에서 사용할 OCR 실행 흐름을 선택합니다.	Choose the OCR workflow for automatic refresh.	自動更新で使用するOCRの実行フローを選択します。
수동 실행에서 사용할 OCR 실행 흐름을 선택합니다.	Choose the OCR workflow for manual execution.	手動実行で使用するOCRの実行フローを選択します。
즉시 Refinement OCR	Refinement OCR Immediately	すぐにRefinement OCR
즉시 Realtime OCR	Realtime OCR Immediately	すぐにRealtime OCR
Refinement 실행 조건	Refinement Conditions	Refinement実行条件
항상 실행	Always Run	常に実行
일본어 줄의 신뢰도와 관계없이 보정 OCR을 실행합니다.	Run refinement OCR regardless of Japanese-line confidence.	日本語行の信頼度に関係なく補正OCRを実行します。
일본어 줄 신뢰도 <	Japanese Line Confidence <	日本語行の信頼度 <
일본어 줄이 이 값보다 낮은 경우 보정 OCR을 실행합니다.	Run refinement OCR when a Japanese line is below this value.	日本語行がこの値を下回る場合に補正OCRを実行します。
대기 시간	Wait Time	待機時間
화면 움직임이 멈춘 뒤 보정 OCR을 시작하기 전 대기 시간입니다.	Delay before refinement OCR starts after screen motion stops.	画面の動きが止まってから補正OCRを開始するまでの待機時間です。
OCR 언어 및 필터	OCR Language & Filtering	OCR言語とフィルター
인식 언어	Recognition Languages	認識言語
Vision OCR에 전달할 지원 언어 순서를 선택합니다.	Choose the supported language order passed to Vision OCR.	Vision OCRに渡す対応言語の順序を選択します。
일본어 → 한국어 → 영어	Japanese → Korean → English	日本語 → 韓国語 → 英語
한국어 → 일본어 → 영어	Korean → Japanese → English	韓国語 → 日本語 → 英語
설정 안 함	Not Set	設定しない
저신뢰도 라인 필터	Low-Confidence Line Filter	低信頼度行フィルター
일본어가 포함되지 않은 OCR 라인을 버릴 최소 confidence입니다. 0.00–1.00 범위이며 일본어 라인은 보호됩니다.	Minimum confidence for discarding OCR lines without Japanese. Range: 0.00–1.00; Japanese lines are preserved.	日本語を含まないOCR行を破棄する最小信頼度です。範囲は0.00～1.00で、日本語行は保護されます。
고급 OCR	Advanced OCR	詳細OCR
배율 1.0–3.0	Scale 1.0–3.0	倍率1.0～3.0
OCR 입력 이미지 확대 배율 (1.0–3.0배)	OCR input image scale (1.0–3.0×)	OCR入力画像の拡大倍率（1.0～3.0倍）
화면 움직임이 멈춘 뒤 refinement OCR을 시작할 때까지의 시간	Delay before refinement OCR starts after screen motion stops	画面の動きが止まってからrefinement OCRを開始するまでの時間
Text OCR · Accurate · Current. 실시간 입력 배율과 언어 보정 설정입니다.	Text OCR · Accurate · Current. Realtime input scale and language-correction settings.	Text OCR・Accurate・Current。リアルタイム入力倍率と言語補正の設定です。
Text OCR · Accurate · Current. 보정 입력 배율과 언어 보정 설정입니다.	Text OCR · Accurate · Current. Refinement input scale and language-correction settings.	Text OCR・Accurate・Current。補正入力倍率と言語補正の設定です。
진단 기능	Diagnostics	診断機能
디버그 기능	Debug Features	デバッグ機能
툴바에 OCR 디버그 오버레이와 갱신 추적 버튼을 표시합니다.	Show the OCR Debug Overlay and Refresh Trace buttons in the toolbar.	ツールバーにOCRデバッグオーバーレイと更新トレースのボタンを表示します。
갱신 추적 저장 폴더	Refresh Trace Save Folder	更新トレースの保存先フォルダ
갱신 추적을 저장할 폴더를 선택합니다.	Choose where to save refresh traces.	更新トレースを保存するフォルダを選択します。
추적 폴더명 규칙	Trace Folder Name Format	トレースのフォルダ名書式
갱신 추적	Refresh Trace	更新トレース
갱신 추적을 시작하거나 종료합니다.	Start or stop a refresh trace.	更新トレースを開始または停止します。
갱신 추적 시작	Start Refresh Trace	更新トレースを開始
갱신 추적 종료	Stop Refresh Trace	更新トレースを停止
갱신 추적 저장 중…	Saving Refresh Trace…	更新トレースを保存中…
갱신 추적 중 · %@	Tracing Refreshes · %@	更新をトレース中 · %@
갱신 추적 시작 실패	Unable to Start Refresh Trace	更新トレースを開始できませんでした
갱신 추적 저장 실패	Unable to Save Refresh Trace	更新トレースを保存できませんでした
갱신 추적 종료 · %@	Refresh Trace Ended · %@	更新トレースを終了 · %@
세션 종료	Session ended	セッション終了
디버그 기능 꺼짐	Debug features turned off	デバッグ機能がオフになりました
저장 대기 메모리 제한	Write queue memory limit	書き込み待ちのメモリ上限
저장 오류 또는 용량 제한	Storage error or size limit	保存エラーまたは容量上限
시간 제한	Time limit	時間制限
사용자 종료	Stopped by user	ユーザーによる停止
Finder에서 폴더 보기	Show Folder in Finder	Finderでフォルダを表示
프로파일링·벤치마크 메뉴와 OCR Debug Overlay 버튼을 표시합니다.	Show profiling and benchmark menus and the OCR Debug Overlay button.	プロファイリングとベンチマークのメニュー、およびOCR Debug Overlayボタンを表示します。
설정을 초기화할까요?	Reset settings?	設定をリセットしますか？
단축키, 표시 방식, 캡처, OCR 및 업데이트 설정이 모두 기본값으로 돌아갑니다.	All shortcuts, display, capture, OCR, and update settings will return to defaults.	ショートカット、表示、キャプチャ、OCR、アップデート設定がすべて初期値に戻ります。
초기화	Reset	リセット
취소	Cancel	キャンセル
일→한	JA→KO	日→韓
한→일	KO→JA	韓→日
번역 방향 전환	Switch Translation Direction	翻訳方向を切り替え
원문 외 텍스트 보호 전환	Toggle Non-Source Text Protection	原文以外のテキスト保護を切り替え
미러/오버레이 모드 전환	Switch Mirror/Overlay Mode	ミラー／オーバーレイモードを切り替え
자동/수동 갱신 전환	Switch Automatic/Manual Refresh	自動／手動更新を切り替え
일시정지/재생/즉시 번역	Pause/Resume/Translate Now	一時停止／再開／今すぐ翻訳
전체 복사	Copy All	すべてコピー
이미지 복사	Copy Image	画像をコピー
선택 모드 전환	Toggle Selection Mode	選択モードを切り替え
마우스 통과/무시 전환	Toggle Mouse Pass-Through	マウス透過を切り替え
항상 위 전환	Toggle Always on Top	常に手前を切り替え
축소	Zoom Out	縮小
실제 크기	Actual Size	実際のサイズ
확대	Zoom In	拡大
여백 제거	Trim Empty Space	余白を削除
OCR 디버그 오버레이	OCR Debug Overlay	OCRデバッグオーバーレイ
번역 종료	Stop Translation	翻訳を終了
자동 실행 설정 실패	Could Not Change Launch Setting	自動起動設定を変更できませんでした
번역 영역을 사용한 뒤 메뉴에서 프로파일링을 종료하세요.	Use the translation area, then stop profiling from the menu.	翻訳範囲を使用した後、メニューからプロファイリングを終了してください。
활성 프로파일링 세션이 없습니다.	There is no active profiling session.	アクティブなプロファイリングセッションがありません。
아직 생성된 프로파일 결과가 없습니다.	No profile results have been created yet.	プロファイル結果はまだ作成されていません。
벤치마크 실행 중	Benchmark Running	ベンチマーク実行中
정적 화면, 스크롤, 장면 전환을 60초 동안 측정합니다.	Measuring static screens, scrolling, and scene changes for 60 seconds.	静止画面、スクロール、シーン切り替えを60秒間測定します。
실시간 번역을 시작할 수 없습니다	Could Not Start Live Translation	リアルタイム翻訳を開始できませんでした
화면 기록 권한이 필요합니다	Screen Recording Permission Required	画面収録の権限が必要です
Rearview는 선택한 화면 영역의 텍스트를 인식하고 번역합니다. 계속하려면 화면 기록 권한이 필요합니다.	Rearview recognizes and translates text in the selected screen area. Screen Recording permission is required to continue.	Rearviewは選択した画面範囲のテキストを認識して翻訳します。続けるには画面収録の権限が必要です。
계속	Continue	続ける
손쉬운 사용 권한	Accessibility Permission	アクセシビリティの権限
Notion에서 AX 모드를 사용하려면 시스템 설정에서 Rearview의 손쉬운 사용 권한을 켜 주세요.	To use AX mode in Notion, allow Rearview in Accessibility in System Settings.	NotionでAXモードを使うには、システム設定のアクセシビリティでRearviewを許可してください。
건너뛰기	Skip	スキップ
다시 확인	Check Again	もう一度確認
시스템 설정에서 Rearview의 화면 기록 권한을 켜 주세요.	Enable Screen Recording for Rearview in System Settings.	システム設定でRearviewの画面収録を有効にしてください。
시스템 설정 열기	Open System Settings	システム設定を開く
화면 기록 권한이 확인되었습니다	Screen Recording Access Confirmed	画面収録の権限を確認しました
%@을 눌러 번역할 화면 영역을 선택하세요. 메뉴바의 Rearview 아이콘에서 ‘영역 선택…’을 선택해 시작할 수도 있습니다.	Press %@ to select an area to translate. You can also choose “Select Area…” from the Rearview icon in the menu bar.	%@を押して、翻訳する画面範囲を選択してください。メニューバーのRearviewアイコンから「範囲を選択…」を選ぶこともできます。
메뉴바의 Rearview 아이콘에서 ‘영역 선택…’을 선택해 시작하세요.	Choose “Select Area…” from the Rearview icon in the menu bar to get started.	メニューバーのRearviewアイコンから「範囲を選択…」を選んで開始してください。
확인	OK	確認
BenchmarkFixture 실행 파일을 찾을 수 없습니다. 앱 번들을 다시 패키징하세요.	The BenchmarkFixture executable was not found. Package the app again.	BenchmarkFixture実行ファイルが見つかりません。アプリを再パッケージしてください。
드래그/창 선택 전환	Switch Drag/Window Selection	ドラッグ選択／ウインドウ選択を切り替え
영역 선택 화면에서 드래그 선택과 창 선택을 전환합니다.	Switch between drag and window selection on the area selection screen.	範囲選択画面でドラッグ選択とウインドウ選択を切り替えます。
클릭하여 창 선택  ·  Esc로 취소	Click to select a window  ·  Esc to cancel	クリックしてウインドウを選択・Escでキャンセル
창 선택으로 전환	Switch to window selection	ウインドウ選択に切り替え
드래그 선택으로 전환	Switch to drag selection	ドラッグ選択に切り替え
드래그하여 영역 선택  ·  Esc로 취소	Drag to select an area  ·  Esc to cancel	ドラッグして範囲を選択・Escでキャンセル
화면 기록 권한이 필요합니다.	Screen Recording permission is required.	画面収録の権限が必要です。
캡처할 디스플레이를 찾을 수 없습니다.	No display is available to capture.	キャプチャするディスプレイが見つかりません。
캡처할 앱 ‘%@’을 찾을 수 없습니다. 앱이 실행 중인지 확인하세요.	The app “%@” is unavailable for capture. Make sure it is running.	キャプチャするアプリ「%@」が見つかりません。アプリが起動していることを確認してください。
일본어·한국어 번역 언어팩을 설치해야 합니다.	Install the Japanese–Korean translation language pack.	日本語・韓国語の翻訳言語パックをインストールしてください。
로컬 번역 세션을 준비하는 중입니다. 잠시 후 다시 시도하세요.	The local translation session is being prepared. Try again shortly.	ローカル翻訳セッションを準備しています。しばらくしてからもう一度お試しください。
한 모니터 안에서 충분한 크기의 영역을 선택하세요.	Select a sufficiently large area within one display.	1台のディスプレイ内で十分な大きさの範囲を選択してください。
벤치마크 성능 결과	Benchmark Performance Results	ベンチマーク性能結果
성능 프로파일 결과	Performance Profile Results	性能プロファイル結果
JSON 다른 이름으로 저장…	Save JSON As…	JSONを別名で保存…
CSV 다른 이름으로 저장…	Save CSV As…	CSVを別名で保存…
보고서 폴더 열기	Open Report Folder	レポートフォルダを開く
번역 준비 중	Preparing Translation	翻訳の準備中
텍스트 인식 중	Recognizing Text	テキスト認識中
번역 중 %d/%d	Translating %d/%d	翻訳中 %d/%d
미리 읽기 %d/%d	Reading ahead %d/%d	先読み %d/%d
완료	Completed	完了
완료 · %d줄 실패	Completed · %d Lines Failed	完了・%d行失敗
번역 %d건 실패	%d Translation Failures	翻訳%d件失敗
이미지 처리 %d건 실패	%d Image Processing Failures	画像処理%d件失敗
AX 추출 미완료	AX Extraction Incomplete	AX抽出未完了
텍스트 인식 실패	Text Recognition Failed	テキスト認識に失敗
일시정지	Paused	一時停止
원본 보기	Show Original	原文を表示
오버레이 재개	Resume Overlay	オーバーレイを再開
원본 보기 / 번역문 보기	Show Original / Show Translation	原文を表示／翻訳を表示
오버레이와 클립보드 번역창에서 원본과 번역문을 전환합니다.	Switches between the original and translation in the overlay or clipboard window.	オーバーレイとクリップボード翻訳ウインドウで原文と翻訳を切り替えます。
자동 갱신 일시정지	Pause Automatic Refresh	自動更新を一時停止
대소문자	Case	大小文字
미러 텍스트 검색	Search Mirror Text	ミラーテキストを検索
검색 닫기	Close Search	検索を閉じる
텍스트 검색	Search Text	テキストを検索
번역 영역 이동	Move Translation Area	翻訳範囲を移動
캡처할 앱 선택	Choose Capture App	キャプチャするアプリを選択
미러 모드로 전환	Switch to Mirror Mode	ミラーモードに切り替え
오버레이 모드로 전환	Switch to Overlay Mode	オーバーレイモードに切り替え
갱신 모드 전환	Switch Refresh Mode	更新モードを切り替え
현재 영역 즉시 번역	Translate Current Area Now	現在の範囲を今すぐ翻訳
원문 외 텍스트 보호 켜기	Turn On Non-Source Text Protection	原文以外のテキスト保護をオン
원문 외 텍스트 보호 끄기	Turn Off Non-Source Text Protection	原文以外のテキスト保護をオフ
번역 영역 이미지 복사	Copy Translation Area Image	翻訳範囲の画像をコピー
텍스트 선택 모드	Text Selection Mode	テキスト選択モード
선택 영역 마우스 무시 안 하기	Accept Mouse Events in Selection	選択範囲でマウス操作を受け付ける
불투명도 조절	Adjust Opacity	不透明度を調整
모든 컨트롤	All Controls	すべてのコントロール
번역 방향: %@ (클릭하여 전환)	Translation Direction: %@ (Click to Switch)	翻訳方向：%@（クリックして切り替え）
번역 방향: %@	Translation Direction: %@	翻訳方向：%@
미러 모드	Mirror Mode	ミラーモード
오버레이 모드	Overlay Mode	オーバーレイモード
현재 오버레이 모드 · 미러로 전환	Overlay Mode · Switch to Mirror	現在オーバーレイモード・ミラーに切り替え
현재 미러 모드 · 오버레이로 전환	Mirror Mode · Switch to Overlay	現在ミラーモード・オーバーレイに切り替え
자동 갱신	Automatic Refresh	自動更新
수동 갱신	Manual Refresh	手動更新
자동	Auto	自動
수동	Manual	手動
자동 갱신 · 클릭하여 수동으로 전환	Automatic Refresh · Click for Manual	自動更新・クリックして手動に切り替え
수동 갱신 · 클릭하여 자동으로 전환	Manual Refresh · Click for Automatic	手動更新・クリックして自動に切り替え
자동 갱신 재개	Resume Automatic Refresh	自動更新を再開
텍스트 선택 모드 끄기	Turn Off Text Selection	テキスト選択モードをオフ
텍스트 선택 모드 켜기	Turn On Text Selection	テキスト選択モードをオン
마우스 무시 안 함 · 클릭하여 무시	Accepting Mouse Input · Click to Ignore	マウス操作を受付中・クリックして無視
마우스 무시 중 · 클릭하여 무시 안 함	Ignoring Mouse Input · Click to Accept	マウス操作を無視中・クリックして受け付ける
마우스 무시 중 · 지정 기능키로 일시 조작 · 클릭하여 무시 안 함	Mouse pass-through · Hold configured modifiers to interact · Click to disable pass-through	マウス透過中 · 設定した修飾キーで一時操作 · クリックで透過を解除
마우스 무시 안 하기 켜짐	Mouse Input Enabled	マウス操作の受付オン
마우스 무시 안 하기 꺼짐	Mouse Input Disabled	マウス操作の受付オフ
마우스 무시 안 하기	Accept Mouse Input	マウス操作を受け付ける
모든 앱	All Apps	すべてのアプリ
오버레이 컨트롤	Overlay Controls	オーバーレイコントロール
캡처 앱	Capture App	キャプチャアプリ
갱신 모드	Refresh Mode	更新モード
재개	Resume	再開
불투명도 조절…	Adjust Opacity…	不透明度を調整…
불투명도	Opacity	不透明度
번역 배경	Translation Background	翻訳背景
컨트롤 바	Control Bar	コントロールバー
비활성 번역 표시 영역	Inactive Translation Display Area	非アクティブ時の翻訳表示領域
활성 번역 표시 영역	Active Translation Display Area	アクティブ時の翻訳表示領域
비활성 컨트롤 바	Inactive Control Bar	非アクティブ時のコントロールバー
활성 컨트롤 바	Active Control Bar	アクティブ時のコントロールバー
선택 영역 테두리	Selection Border	選択範囲の枠線
복사됨	Copied	コピーしました
이미지 복사됨	Image Copied	画像をコピーしました
이미지 저장	Save Image	画像を保存
이미지 저장 실패	Image Save Failed	画像の保存に失敗しました
이미지 저장 폴더	Image Save Folder	画像の保存フォルダ
이미지를 저장할 폴더를 선택합니다.	Selects the folder for saved images.	画像を保存するフォルダを選びます。
이미지 파일명 규칙	Image Filename Template	画像ファイル名テンプレート
{yyyy}, {MM}, {dd}, {HH}, {mm}, {ss}, {counter} 토큰을 사용할 수 있습니다.	You can use the {yyyy}, {MM}, {dd}, {HH}, {mm}, {ss}, and {counter} tokens.	{yyyy}、{MM}、{dd}、{HH}、{mm}、{ss}、{counter}トークンを使用できます。
저장됨 · %@	Saved · %@	保存済み · %@
Finder에서 파일 보기	Show File in Finder	Finderでファイルを表示
이미지를 PNG로 변환할 수 없습니다.	Could not convert the image to PNG.	画像をPNGに変換できません。
저장 폴더를 만들 수 없습니다: %@	Could not create the save folder: %@	保存フォルダを作成できません：%@
파일명 규칙이 비어 있습니다.	The filename template is empty.	ファイル名テンプレートが空です。
번역 미러	Translation Mirror	翻訳ミラー
%d개	%d	%d件
번역 실행	Translation Actions	翻訳操作
결과	Results	結果
크기	Size	サイズ
표시 모드	Display Mode	表示モード
캡처 대상	Capture Target	キャプチャ対象
타깃 앱 캡처	Capture Target App	対象アプリをキャプチャ
미러 축소	Zoom Mirror Out	ミラーを縮小
미러를 원본 크기 100%로 복원	Restore Mirror to 100% Original Size	ミラーを元のサイズ100%に戻す
미러 확대	Zoom Mirror In	ミラーを拡大
현재 이미지 크기는 유지하고 창의 남는 여백 제거	Trim empty window space while keeping the current image size	現在の画像サイズを保ったままウインドウの余白を削除
현재 영역을 즉시 캡처하고 번역	Immediately capture and translate the current area	現在の範囲をすぐにキャプチャして翻訳
번역문과 OCR 원문 전체를 화면 순서대로 복사	Copy all translations and OCR source text in screen order	翻訳文とOCR原文を画面順にすべてコピー
번역 영역 이미지를 클립보드에 복사	Copy the translation area image to the clipboard	翻訳範囲の画像をクリップボードにコピー
번역 표시 영역 불투명도 조절	Adjust Translation Display Area Opacity	翻訳表示領域の不透明度を調整
현재 표시 모드의 불투명도 조절	Adjust opacity for the current display mode	現在の表示モードの不透明度を調整
OCR Debug Overlay 표시	Show OCR Debug Overlay	OCR Debug Overlayを表示
명령 구분	Command Separator	コマンド区切り
일시정지 · 최신 화면 갱신 재개	Paused · Resume Latest Screen Refresh	一時停止・最新画面の更新を再開
번역 방향: %@ · 클릭하여 전환	Translation Direction: %@ · Click to Switch	翻訳方向：%@・クリックして切り替え
현재 자동 갱신 · 수동으로 전환	Automatic Refresh · Switch to Manual	現在自動更新・手動に切り替え
현재 수동 갱신 · 자동으로 전환	Manual Refresh · Switch to Automatic	現在手動更新・自動に切り替え
영역에 보이는 앱이 없습니다	No Apps Visible in Area	範囲内に表示されているアプリはありません
영역에 보이는 앱 중 캡처 대상 선택	Choose a visible app in the area to capture	範囲内に表示されているアプリからキャプチャ対象を選択
항상 위 켜짐	Always on Top On	常に手前オン
항상 위 꺼짐	Always on Top Off	常に手前オフ
항상 위 켜짐 · 클릭하여 끄기	Always on Top On · Click to Turn Off	常に手前オン・クリックしてオフ
항상 위 꺼짐 · 클릭하여 켜기	Always on Top Off · Click to Turn On	常に手前オフ・クリックしてオン
선택 영역 크기 연동 켜짐	Follow Selection Size On	選択範囲サイズ追従オン
선택 영역 크기 연동 꺼짐	Follow Selection Size Off	選択範囲サイズ追従オフ
OCR Debug Overlay 켜짐	OCR Debug Overlay On	OCR Debug Overlayオン
OCR Debug Overlay 꺼짐	OCR Debug Overlay Off	OCR Debug Overlayオフ
선택 모드 켜짐	Selection Mode On	選択モードオン
선택 모드 꺼짐	Selection Mode Off	選択モードオフ
선택 모드 켜짐 · 클릭하여 끄기	Selection Mode On · Click to Turn Off	選択モードオン・クリックしてオフ
선택 모드 켜기	Turn On Selection Mode	選択モードをオン
선택 모드	Selection Mode	選択モード
미러 텍스트	Mirror Text	ミラーテキスト
전체 선택	Select All	すべて選択
복사	Copy	コピー
선택 해제	Clear Selection	選択を解除
인식 텍스트	Recognized Text	認識テキスト
최소 높이	Min Height	最小高さ
배율	Scale	倍率
언어 보정	Correction	言語補正
언어 자동 판별	Auto Language	言語を自動判定
후보 없음	No Candidate	候補なし
낮은 신뢰도	Low Confidence	低信頼度
비일본어	Non-Japanese	日本語以外
번역 대기 중	Translation Pending	翻訳待機中
번역 실패	Translation Failed	翻訳失敗
성공	Success	成功
상태              %@	Status              %@	状態                %@
원문              %@	Raw Text            %@	原文                %@
신뢰도            %@	Confidence          %@	信頼度              %@
후보              %@	Candidate           %@	候補                %@
언어              %@	Language            %@	言語                %@
Vision 인식 언어  %@	Vision Languages    %@	Vision認識言語      %@
번역              %@	Translation         %@	翻訳                %@
번역문            %@	Translated Text     %@	翻訳文              %@
측정 시간: %@초	Duration: %@ sec	測定時間：%@秒
선택 영역: %d × %d px	Selection: %d × %d px	選択範囲：%d × %d px
단계                         count    p50       p95       max       total	Stage                         count    p50       p95       max       total	ステージ                     count    p50       p95       max       total
프레임 수신: %d, 손실/교체: %d	Frames Received: %d, Dropped/Replaced: %d	受信フレーム：%d、損失／置換：%d
번역 캐시 적중률: %@%%	Translation Cache Hit Rate: %@%%	翻訳キャッシュヒット率：%@%%
단일 앱	Single App	単一アプリ
선택 영역 전체	Entire Selection	選択範囲全体
캡처 필터: %@	Capture Filter: %@	キャプチャフィルター：%@
개선 제안	Recommendations	改善提案
내장 벤치마크 보고서에는 고정 공개 샘플의 OCR 원문이 포함됩니다. 번역문과 캡처 이미지는 포함되지 않습니다.	Built-in benchmark reports include OCR source text from fixed public samples. Translations and captured images are not included.	内蔵ベンチマークレポートには固定公開サンプルのOCR原文が含まれます。翻訳文とキャプチャ画像は含まれません。
보고서에는 OCR 원문, 번역문 또는 캡처 이미지가 포함되지 않습니다.	The report does not include OCR source text, translations, or captured images.	レポートにはOCR原文、翻訳文、キャプチャ画像は含まれません。
화면 이미지 변환	Screen Image Conversion	画面画像変換
실시간 OCR	Realtime OCR	リアルタイムOCR
보정 OCR	Refinement OCR	補正OCR
일본어 판별	Japanese Detection	日本語判定
번역 큐 대기	Translation Queue Wait	翻訳キュー待機
번역 모델	Translation Model	翻訳モデル
미러 프레임 교체	Mirror Frame Replacement	ミラーフレーム更新
미러 텍스트 뷰 조정	Mirror Text View Reconcile	ミラーテキストビュー調整
미러 텍스트 배치	Mirror Text Layout	ミラーテキスト配置
미러 그리기	Mirror Drawing	ミラー描画
화면 변화→표시	Screen Change→Display	画面変化→表示
OCR이 가장 큰 비중을 차지합니다. 미러의 프레임 일관성을 유지하면서 OCR 주기와 번역 캐시 적중률을 조정하세요.	OCR is the largest cost. Adjust the OCR interval and translation-cache hit rate while preserving mirror frame consistency.	OCRが最大の負荷です。ミラーのフレーム整合性を保ちながら、OCR間隔と翻訳キャッシュのヒット率を調整してください。
번역 큐 대기가 큽니다. 원자적 미러 배치를 유지하면서 문장·segment 캐시 적중률을 확인하세요.	Translation queue wait is high. Check sentence and segment cache hit rates while preserving atomic mirror updates.	翻訳キューの待機が大きくなっています。ミラーの一括更新を保ちながら、文とsegmentキャッシュのヒット率を確認してください。
보정 OCR 비중이 높습니다. 안정 화면당 1회 제한과 저신뢰 ROI 조건을 확인하세요.	Refinement OCR cost is high. Check the once-per-stable-screen limit and low-confidence ROI conditions.	補正OCRの比率が高くなっています。安定画面ごとの1回制限と低信頼度ROI条件を確認してください。
화면 이미지 변환 비용이 높습니다. CVPixelBuffer 직접 처리와 저해상도 추적 버퍼를 검토하세요.	Screen-image conversion is expensive. Consider direct CVPixelBuffer processing and a low-resolution tracking buffer.	画面画像の変換コストが高くなっています。CVPixelBufferの直接処理と低解像度追跡バッファを検討してください。
미러 그리기가 프레임 예산을 넘습니다. 이미지 합성과 창 크기를 줄이는 것을 검토하세요.	Mirror drawing exceeds the frame budget. Consider reducing image composition work and window size.	ミラー描画がフレーム予算を超えています。画像合成処理とウインドウサイズの縮小を検討してください。
미러 텍스트 배치가 4ms를 넘습니다. 레이아웃 캐시와 충돌 후보 수를 확인하세요.	Mirror text layout exceeds 4 ms. Check the layout cache and number of collision candidates.	ミラーテキスト配置が4msを超えています。レイアウトキャッシュと衝突候補数を確認してください。
프레임 손실률이 15%를 넘습니다. 최신 프레임 처리량보다 캡처 해상도·빈도가 높습니다.	Frame loss exceeds 15%. Capture resolution or frequency is higher than the latest-frame processing capacity.	フレーム損失率が15%を超えています。キャプチャ解像度または頻度が最新フレームの処理能力を上回っています。
단일 지배 병목이 없습니다. end-to-end p95가 큰 세션을 더 길게 측정하세요.	There is no single dominant bottleneck. Measure longer sessions with high end-to-end p95.	単一の支配的なボトルネックはありません。end-to-end p95が高いセッションをより長く測定してください。
미러 도킹 해제	Undock Mirror	ミラーのドッキングを解除
선택	Choose	選択
개발자 도구	Developer Tools	開発者ツール
텍스트 및 선택	Text & Selection	テキストと選択
단일키	Single Key	単一キー
미러 크기	Mirror Size	ミラーサイズ
텍스트 전체 복사	Copy All Text	テキストをすべてコピー
번역 영역 이미지 저장	Save Translation Area Image	翻訳範囲の画像を保存
이미지 저장 실패: %@	Image save failed: %@	画像の保存に失敗しました：%@
미러 확대 비율 %d%%	Mirror zoom %d%%	ミラーの拡大率%d%%
미러 네이티브 합성	Mirror Native Composition	ミラーのネイティブ合成
영역 선택 화면에서 미러/오버레이 모드를 전환합니다.	Switches between mirror and overlay mode on the area-selection screen.	範囲選択画面でミラー／オーバーレイモードを切り替えます。
영역 선택 화면에서 미러 도킹 방향을 지정합니다.	Sets the mirror docking direction on the area-selection screen.	範囲選択画面でミラーのドッキング方向を指定します。
현재 번역 영역의 이미지를 PNG 파일로 저장합니다.	Saves an image of the current translation area as a PNG file.	現在の翻訳範囲の画像をPNGファイルとして保存します。
미러 네이티브 합성이 프레임 예산을 넘습니다. artwork 캐시 적중률과 캡처 pixel 크기를 확인하세요.	Mirror native composition exceeds the frame budget. Check the artwork cache hit rate and capture pixel size.	ミラーのネイティブ合成がフレーム予算を超えています。artworkキャッシュのヒット率とキャプチャのピクセルサイズを確認してください。
번역 표시 영역	Translation Area	翻訳表示領域
활성 테두리 불투명도	Active Border Opacity	操作可能な枠線の不透明度
비활성 테두리 불투명도	Inactive Border Opacity	操作不可の枠線の不透明度
활성 테두리	Active Border	操作可能な枠線
비활성 테두리	Inactive Border	操作不可の枠線
영역 조작	Area Interaction	範囲の操作
테두리가 마우스 입력을 통과시킬 때의 불투명도입니다.	Opacity while the border passes mouse input through.	枠線がマウス入力を透過するときの不透明度です。
테두리와 이동 탭을 드래그할 수 있을 때의 불투명도입니다.	Opacity while the border and move tab can be dragged.	枠線と移動タブをドラッグできるときの不透明度です。
캡처 이미지와 번역 결과가 표시되는 영역 전체의 불투명도입니다.	Opacity of the entire area showing the captured image and translation.	キャプチャ画像と翻訳結果を表示する領域全体の不透明度です。
앱 종료	Quit App	アプリを終了
창 추적과 AX 텍스트 수집을 위해 손쉬운 사용 권한이 필요합니다. 시스템 설정에서 Rearview의 권한을 켜 주세요.	Accessibility permission is required for window tracking and AX text collection. Enable Rearview in System Settings.	ウインドウ追跡とAXテキスト収集にはアクセシビリティ権限が必要です。システム設定でRearviewを許可してください。
"""
}
