import AppKit

extension SettingsWindowController {
    func generalSections() -> [NSView] {
        let startupSection = makeSection(title: L10n.text("시작 및 실행"), rows: [
            makePreferenceRow(
                title: L10n.text("macOS 시작 시 자동 실행"),
                description: L10n.text("사용자 로그인 후 Rearview를 자동으로 실행합니다."),
                control: launchAtLogin
            ),
            makePreferenceRow(
                title: L10n.text("표시 언어"),
                description: L10n.text("앱의 메뉴, 설정 및 번역 UI에 사용할 언어를 선택합니다."),
                control: displayLanguagePopup
            ),
        ])
#if LST_EXCLUDE_DEBUG_FEATURES
        let updateSettingsSection = makeSection(title: L10n.text("업데이트"), rows: [
            makePreferenceRow(
                title: L10n.text("업데이트 자동 확인"),
                description: L10n.text("새 업데이트를 백그라운드에서 자동으로 확인합니다. 확인 주기는 하루에 한 번입니다."),
                control: automaticChecks
            ),
            makePreferenceRow(
                title: L10n.text("업데이트 자동 다운로드 및 설치"),
                description: L10n.text("업데이트를 백그라운드에서 다운로드하고 다음 앱 종료 시 설치합니다."),
                control: automaticDownloads,
                verticalInset: SettingsLayoutMetrics.compoundRowVerticalInset
            ),
        ])
#endif
        let settingsManagementSection = makeSection(title: L10n.text("설정 관리"), rows: [
            makePreferenceRow(
                title: L10n.text("모든 설정 초기화"),
                description: L10n.text("단축키, 표시 방식, 캡처, 모든 OCR 엔진 및 업데이트 설정을 기본값으로 되돌립니다. macOS 시스템 권한은 변경하지 않습니다."),
                control: resetButton
            ),
        ])

        let files = makeSection(title: L10n.text("이미지 저장"), rows: [
            makePreferenceRow(title: L10n.text("이미지 저장 폴더"), description: L10n.text("이미지를 저장할 폴더를 선택합니다."), control: makeImageSaveDirectoryControl()),
            makePreferenceRow(title: L10n.text("이미지 파일명 규칙"), description: L10n.text("{yyyy}, {MM}, {dd}, {HH}, {mm}, {ss}, {counter} 토큰을 사용할 수 있습니다."), control: imageSaveFilenameField),
        ])
        var generalSections: [NSView] = [startupSection, files]
#if LST_EXCLUDE_DEBUG_FEATURES
        generalSections.append(updateSettingsSection)
#endif
        generalSections.append(settingsManagementSection)

        return generalSections
    }

    func displaySections() -> [NSView] {
        let displayModeSection = makeSection(title: L10n.text("표시 방식"), rows: [
            makePreferenceRow(
                title: L10n.text("번역 표시 모드"),
                description: L10n.text("별도 미러창 또는 선택 영역 위 오버레이에 번역 결과를 표시합니다."),
                control: displayModeControl
            ),
            makePreferenceRow(title: L10n.text("번역 결과 표시"), description: L10n.text("미러 창과 오버레이 모두에 적용됩니다. 점진 표시는 기존 번역을 유지하며 준비된 결과부터 보여줍니다."), control: mirrorUpdateStylePopup),
        ])
        let mirrorDisplaySection = makeSection(title: L10n.text("미러 창"), rows: [
            makePreferenceRow(title: L10n.text("항상 위"), description: L10n.text("미러창을 다른 창 위에 유지합니다. 설정값은 미러 모드에 적용됩니다."), control: mirrorAlwaysOnTop),
            makePreferenceRow(title: L10n.text("번역 배경 불투명도"), description: L10n.text("번역 배경의 불투명도를 조절합니다. 설정값은 미러 모드에 적용됩니다."), control: makeNumberControl(field: mirrorBackgroundOpacityField, stepper: mirrorBackgroundOpacityStepper, unit: "%")),
            makePreferenceRow(title: L10n.text("선택 영역 크기 연동"), description: L10n.text("영역 크기가 바뀌면 현재 확대 비율을 유지하여 미러창 크기를 맞춥니다. 설정값은 미러 모드에 적용됩니다."), control: mirrorFollowSize),
        ])
        let overlayDisplaySection = makeSection(title: L10n.text("오버레이"), rows: [
            makePreferenceRow(title: L10n.text("번역 표시 영역 불투명도"), description: L10n.text("캡처 이미지와 번역 결과가 표시되는 영역 전체의 불투명도입니다."), control: makeNumberControl(field: overlayOpacityField, stepper: overlayOpacityStepper, unit: "%")),
            makePreferenceRow(title: L10n.text("비활성 컨트롤 바 불투명도"), description: L10n.text("Rearview가 비활성이고 마우스가 컨트롤 바 밖에 있을 때의 불투명도입니다."), control: makeNumberControl(field: overlayControlBarOpacityField, stepper: overlayControlBarOpacityStepper, unit: "%")),
            makePreferenceRow(title: L10n.text("활성 컨트롤 바 불투명도"), description: L10n.text("Rearview가 활성 상태이거나 비활성 컨트롤 바에 마우스를 올렸을 때의 불투명도입니다."), control: makeNumberControl(field: activeOverlayControlBarOpacityField, stepper: activeOverlayControlBarOpacityStepper, unit: "%")),
        ])
        return [displayModeSection, mirrorDisplaySection, overlayDisplaySection]
    }

    func regionSections() -> [NSView] {
        let keys = makeRegionInteractionControl()
        let controls = makeSection(title: L10n.text("영역 조작"), rows: [
            makePreferenceRow(title: L10n.text("영역 조작 방식"), description: L10n.text("테두리와 이동 탭을 조작할 때 적용됩니다. Rearview가 활성 상태이면 항상 조작할 수 있습니다."), control: regionInteractionMode),
            makePreferenceRow(title: L10n.text("원래 앱으로 마우스 입력 전달"), description: L10n.text("오버레이를 클릭하거나 스크롤하면 아래 앱이 동작합니다. 조작 기능키를 누르면 번역문을 선택할 수 있습니다."), control: overlayIgnoresMouseEvents),
            makePreferenceRow(title: L10n.text("조작 기능키"), description: L10n.text("테두리 조작과 오버레이 입력 전환에 함께 사용합니다. 항상 활성화에서도 입력 전달이 켜져 있으면 사용할 수 있습니다."), control: keys),
            makePreferenceRow(title: L10n.text("타겟 앱 창 추적"), description: L10n.text("대상 창이 이동하거나 크기가 바뀌면 선택 영역도 창의 네 변과 같은 간격을 유지합니다."), control: targetApplicationTracking),
        ])
        let selectionDisplaySection = makeSection(title: L10n.text("선택 영역"), rows: [
            makePreferenceRow(title: L10n.text("활성 테두리 불투명도"), description: L10n.text("테두리와 이동 탭을 드래그할 수 있을 때의 불투명도입니다."), control: makeNumberControl(field: regionBorderOpacityField, stepper: regionBorderOpacityStepper, unit: "%")),
            makePreferenceRow(title: L10n.text("비활성 테두리 불투명도"), description: L10n.text("테두리가 마우스 입력을 통과시킬 때의 불투명도입니다."), control: makeNumberControl(field: inactiveRegionBorderOpacityField, stepper: inactiveRegionBorderOpacityStepper, unit: "%")),
        ])
        return [controls, selectionDisplaySection]
    }

    func shortcutSections() -> [NSView] {
        let globalShortcutSection = makeSection(title: L10n.text("전역 단축키"), rows: [
            makePreferenceRow(
                title: L10n.text("영역 선택"),
                description: L10n.text("새 번역 영역을 선택합니다."),
                control: makeHotKeyControl(selectionHotKeyButton, remove: selectionHotKeyRemoveButton)
            ),
            makePreferenceRow(
                title: L10n.text("즉시 번역"),
                description: L10n.text("현재 영역을 즉시 캡처하고 번역합니다."),
                control: makeHotKeyControl(immediateTranslationHotKeyButton, remove: immediateTranslationHotKeyRemoveButton)
            ),
            makePreferenceRow(
                title: L10n.text("클립보드 번역"),
                description: L10n.text("클립보드의 이미지나 텍스트를 별도 창에서 한 번 번역합니다."),
                control: makeHotKeyControl(clipboardTranslationHotKeyButton, remove: clipboardTranslationHotKeyRemoveButton)
            ),
            makePreferenceRow(
                title: L10n.text("번역 표시 활성화"),
                description: L10n.text("현재 번역 표시를 활성화하고 조작 대상으로 만듭니다."),
                control: makeHotKeyControl(mirrorActivationHotKeyButton, remove: mirrorActivationHotKeyRemoveButton)
            ),
        ])
        let generalShortcutSection = makeSection(title: L10n.text("일반"), rows:
            makeToolbarShortcutRows(for: [.openSettings, .stopTranslation])
        )
        let sessionControlShortcutSection = makeSection(title: L10n.text("번역 세션 제어"), rows:
            makeToolbarShortcutRows(for: [
                .applicationCapture, .extractionMode, .displayMode, .translationDirection,
                .translateEnglish, .protectNonSourceText,
                .refreshMode, .modeSpecificDisplayControl, .sessionControlSingleKey, .overlayOriginalView,
            ])
        )
        let textSelectionShortcutSection = makeSection(title: L10n.text("텍스트 및 선택"), rows:
            makeToolbarShortcutRows(for: [
                .selectAll, .copySelection, .copyAndClearSelection,
                .copyAll, .copyImage, .saveImage, .search, .selectionMode,
            ])
        )
        let mirrorSizeShortcutSection = makeSection(title: L10n.text("미러 크기"), rows:
            makeToolbarShortcutRows(for: [
                .zoomOut, .zoomActual, .zoomIn, .fitWindowToContent, .followSelectionSize,
                .dockTop, .dockBottom, .dockLeft, .dockRight,
            ])
        )
        let selectionShortcutSection = makeSection(
            title: L10n.text("영역 선택"),
            rows: makeSelectionShortcutRows()
        )
        var shortcutSections = [
            globalShortcutSection,
            generalShortcutSection,
            sessionControlShortcutSection,
            textSelectionShortcutSection,
            mirrorSizeShortcutSection,
            selectionShortcutSection,
        ]
        if ToolbarShortcutAction.configurableActions.contains(.debugOverlay) {
            shortcutSections.append(makeSection(title: L10n.text("개발자 도구"), rows:
                makeToolbarShortcutRows(for: [.debugOverlay, .refreshTrace])
            ))
        }
        return shortcutSections
    }
}
